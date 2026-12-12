import AppKit
import Network
import ServiceManagement
import SQLite3
import UserNotifications

// MARK: - Config

enum Config {
    static let defaults = UserDefaults.standard
    /// Persisted summary period (HistoryStore.Span raw value).
    static let historyRangeKey = "historyRange"
    /// Persisted burn-spike alert toggle.
    static let spikeAlertsKey = "spikeAlerts"
    static let defaultBaseURL = "http://litellm-aiswe.query.prod.telnyx.io:4000"
    /// Non-nil when an explicit `baseURL` override is malformed (no http/https scheme or
    /// no host): the override is ignored and this text is shown in the menu until fixed.
    static var baseURLWarning: String? {
        let s = (defaults.string(forKey: "baseURL") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        guard let comps = URLComponents(string: s), let scheme = comps.scheme?.lowercased(),
              scheme == "http" || scheme == "https", !(comps.host ?? "").isEmpty
        else { return "baseURL override \"\(s)\" is not http/https — using default proxy" }
        return nil
    }
    static var baseURL: String {
        let s = (defaults.string(forKey: "baseURL") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let base = s.isEmpty ? defaultBaseURL : s
        // Constrain the scheme: a tampered defaults entry must not redirect requests to
        // file:// or custom-scheme handlers that could replay the Bearer key.
        var trimmed = base
        while trimmed.hasSuffix("/") { trimmed.removeLast() }   // "//spend/logs/ui" would 404
        let comps = URLComponents(string: trimmed)
        let ok = (comps?.scheme?.lowercased() == "http" || comps?.scheme?.lowercased() == "https")
                 && !(comps?.host ?? "").isEmpty
        return ok ? trimmed : defaultBaseURL
    }

    /// Validates a user-entered base URL. Returns the canonical string to store
    /// (whitespace trimmed, trailing slashes stripped), or nil plus a human-readable
    /// reason. Empty input is valid and canonicalizes to "" — Config.baseURL then
    /// applies the built-in default. Rejects interior whitespace and control
    /// characters; requires http/https and a non-empty host. Never logs the value.
    static func validateBaseURL(_ raw: String) -> (url: String?, reason: String?) {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return ("", nil) }
        if s.unicodeScalars.contains(where: { $0.properties.isWhitespace || $0.value < 0x20 || $0.value == 0x7F }) {
            return (nil, "Base URL contains whitespace or control characters")
        }
        while s.hasSuffix("/") { s.removeLast() }   // canonical: never a trailing slash
        guard let comps = URLComponents(string: s),
              let scheme = comps.scheme?.lowercased(), scheme == "http" || scheme == "https",
              !(comps.host ?? "").isEmpty else {
            return (nil, "Base URL must be an http:// or https:// URL with a host")
        }
        return (s, nil)
    }
    /// Reads a single `KEY=VALUE` entry from an env file, tolerating a UTF-8 BOM,
    /// `export ` prefixes, surrounding quotes (single or double), surrounding
    /// whitespace, and comment lines. Missing, unreadable, oversized (>8 MB), and
    /// empty-value cases yield nil. The value is only ever returned in memory — this
    /// helper never prints, logs, or stores it.
    static func keyFromFile(_ path: String) -> String? {
        // Never slurp an absurd file just to look for a key.
        if let attrs = try? FileManager.default.attributesOfItem(atPath: path),
           let n = (attrs[.size] as? NSNumber)?.intValue, n > 8_000_000 { return nil }
        guard var text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        if text.hasPrefix("\u{FEFF}") { text = String(text.dropFirst()) }   // UTF-8 BOM breaks hasPrefix
        for raw in text.split(separator: "\n") {
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("export ") || line.hasPrefix("export\t") {
                line = String(line.dropFirst("export ".count)).trimmingCharacters(in: .whitespaces)
            }
            guard let eq = line.firstIndex(of: "=") else { continue }
            let name = line[..<eq].trimmingCharacters(in: .whitespaces)
            guard name == "LITELLM_API_KEY" else { continue }
            var v = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            if let q = v.first, q == "\"" || q == "'" {
                v.removeFirst()
                if let end = v.firstIndex(of: q) { v = String(v[..<end]) }   // keep only the quoted span
            } else if let c = v.range(of: " #") {   // unquoted trailing comment
                v = String(v[..<c.lowerBound]).trimmingCharacters(in: .whitespaces)
            }
            return v.isEmpty ? nil : v
        }
        return nil
    }

    /// File holding LITELLM_API_KEY=... (the key is read at runtime, never stored by this app).
    static var envFile: String {
        let s = defaults.string(forKey: "envFile") ?? ""
        return s.isEmpty ? NSHomeDirectory() + "/.hermes/.env"
                         : (s as NSString).expandingTildeInPath
    }

    /// True when the env file at `path` contains a usable (non-empty) `keyName` entry.
    /// Presence only — the key value never leaves this function.
    static func envFileHasAPIKey(_ path: String) -> Bool {
        return keyFromFile(path) != nil
    }
    static let pollInterval: TimeInterval = 1       // LiteLLM fast poll cadence
    static let historyFetchInterval: TimeInterval = 300  // daily-aggregate refresh (single request)
    static let rateWindow: TimeInterval = 60      // headline tokens/sec window
    static let logLag: TimeInterval = 5           // LiteLLM writes logs a few seconds after a request ends
    /// Lag below this reads as fresh; above it the headline span stretches (tokens ÷ real
    /// span) and the bar prefixes "~" so a lagging rate is never mistaken for an instant one.
    static let graceLag: TimeInterval = 15
    static let maxLogAge: TimeInterval = 600
    static let wakeGrace: TimeInterval = 30
    static let streamBarFloor: Double = 0.5       // bar shows ⚡ above this output tok/s
    /// Fast-poll window. NOTE: /spend/logs/ui filters on startTime (verified), so a request
    /// still streaming that started before this window is invisible until the deep sweep;
    /// 420s covers streams up to ~7 min long.
    static let lookback: TimeInterval = 420
    static let deepLookback: TimeInterval = 3600  // periodic sweep deep enough for long-running requests
    static let deepEvery: TimeInterval = 120
    /// Max pages per deep sweep; user-tunable via `defaults write TokenBurn pageCap N`,
    /// clamped to 1...300 so a tampered value can't fan out thousands of requests.
    /// Re-read on every use (not cached at launch) so a preference change applies to
    /// the next deep sweep without relaunching.
    static var pageCap: Int {
        let v = UserDefaults.standard.integer(forKey: "pageCap")
        return (1...300).contains(v) ? v : 60
    }
    /// Fast poll fans out to page 2 only when page 1 is full (total_pages > 1), so the
    /// steady state stays 1 request/s; >100 req/min bursts heal the 60s rate window in
    /// one tick instead of waiting for the next deep sweep (≤120s).
    static let fastPageCap = 2
    static let retain: TimeInterval = 3600

    // Burn-spike notification thresholds (L5). A spike is an uncached burn rate (tok/s)
    // that exceeds BOTH an absolute floor and a multiple of the trailing 5-min average,
    // sustained across consecutive 1s ticks; at most one notification per cool-down.
    static let spikeFloorTokPerSec: Double = 200   // absolute floor; ignores small bursts
    static let spikeMultiplier: Double = 3         // and > 3x the trailing 5-min average
    static let spikeTicks = 2                      // sustained: 2 consecutive ticks
    static let spikeCooldown: TimeInterval = 30 * 60   // re-arm window between alerts
    static let notifWarmup: TimeInterval = 60      // no alerts during launch/wake warmup

    // --- Self-heal (lane L2) ---
    /// Cadence of the active reachability probe while the poll ladder is climbing:
    /// GET /health/liveliness (no auth header) with a GET /v1/models (Bearer) fallback
    /// — a cheap reachability check that escalates to a full retry the moment the
    /// proxy answers, instead of waiting out the whole backoff step.
    static let probeInterval: TimeInterval = 20
    /// Ceiling for the jittered error backoff ladder (exponential, 2s base, ±20%
    /// jitter per step). Long outages stop hammering the proxy every ~30s; the
    /// reachability probe still recovers within probeInterval of the proxy's return.
    static let maxBackoff: TimeInterval = 120
    /// Consecutive successful fast polls required to declare recovery after an outage —
    /// one lucky 200 right after a maintenance window must not flip the bar back on.
    static let recoverStreakNeeded = 3
    /// How long the "Reconnected ✓" note stays in the menu after recovery confirms
    /// before the normal live line returns.
    static let recoveryNote: TimeInterval = 20

    /// Per-day per-source history cap: the top-N sources by tokens are stored per day;
    /// anything smaller folds into a single "Other" entry (HistoryStore.capBySource).
    /// 12 (up from 8 in v1.9.0) keeps Antigravity plus a busy day's proxy sources
    /// named instead of folding the biggest local source into "Other" whenever a
    /// ninth source appears. Bounded: ≤ 12 named + 1 "Other" ≈ 13 entries/day.
    static let maxSourcesPerDay = 12

    /// Decode-time hard cap on per-day per-source entries (defense-in-depth against a
    /// hand-edited or oversized history.json; the ingest cap is maxSourcesPerDay).
    static let maxSourcesDecodedPerDay = 64

    /// Longest per-source label stored (aliases/UA products can be long; the menu truncates).
    static let maxSourceLabelChars = 64

    private static var cachedKey: (value: String?, mtime: Date, size: Int)?

    /// Force the next apiKey() call to re-read the env file even if its mtime looks unchanged
    /// (mtime granularity is coarse on some filesystems, and the file may be swapped
    /// atomically with a preserved timestamp). Called when the server rejects the key.
    ///
    /// Thread-safe: the 401/403 handlers run on URLSession completion queues, while
    /// apiKey() reads/writes cachedKey on the main thread. The cache is main-confined,
    /// so off-main callers hop to the main queue; a main-thread caller (Preferences)
    /// clears synchronously so a follow-up forcePoll in the same call re-reads at once.
    static func invalidateKeyCache() {
        if Thread.isMainThread {
            cachedKey = nil
        } else {
            DispatchQueue.main.async { cachedKey = nil }
        }
    }

    static func apiKey() -> String? {
        // Re-read only when the env file changes (mtime+size cache); used every second.
        // Shares keyFromFile() with Preferences validation, so a file the connection test
        // accepts (export prefix, quotes, comments) is the same file the poller reads.
        if let attrs = try? FileManager.default.attributesOfItem(atPath: envFile),
           let mtime = attrs[.modificationDate] as? Date {
            let size = (attrs[.size] as? NSNumber)?.intValue ?? -1
            if let cached = cachedKey, cached.mtime == mtime, cached.size == size { return cached.value }
            let resolved = keyFromFile(envFile)
                ?? ProcessInfo.processInfo.environment["LITELLM_API_KEY"]
                ?? ProcessInfo.processInfo.environment["OPENAI_API_KEY"]
            cachedKey = (resolved, mtime, size)
            return resolved
        }
        return ProcessInfo.processInfo.environment["LITELLM_API_KEY"]
            ?? ProcessInfo.processInfo.environment["OPENAI_API_KEY"]
    }

    /// Human label for a (key alias, User-Agent) pair. The shared key
    /// `hermes-…` carries both Factory Droid (factory-cli UA) and local Hermes gateway
    /// (OpenAI/Python UA) traffic, so the UA is what separates them.
    static func sourceLabel(alias: String, ua: String) -> String {
        let a = alias.isEmpty ? "unknown key" : alias
        let u = ua.lowercased()
        if u.contains("factory") { return "Factory Droid" }
        if u.contains("openai") && a.hasPrefix("hermes") { return "Hermes (local)" }
        if !ua.isEmpty { return a + " · " + uaProduct(ua) }
        return a
    }

    /// "OpenAI/Python 2.24.0" -> "OpenAI/Python"; "node" -> "node".
    static func uaProduct(_ ua: String) -> String {
        let marker = "user-agent: "
        let s = ua.lowercased().hasPrefix(marker) ? String(ua.dropFirst(marker.count)) : ua
        let cut = s.firstIndex(of: "/") ?? s.firstIndex(of: " ") ?? s.endIndex
        return String(s[..<cut])
    }
}

func bigFmt(_ n: Double) -> String {
    // Thresholds sit just below the rounding boundary of the next unit so a value
    // never renders as "1000.0k" right before switching to "1.0M".
    switch n {
    case 950_000_000...: return String(format: "%.2fB", n / 1_000_000_000)
    case 999_950...: return String(format: "%.1fM", n / 1_000_000)
    case 999.5...: return String(format: "%.1fk", n / 1_000)
    default: return String(format: "%.0f", n)
    }
}

// MARK: - Model

struct Req: Equatable {
    let start: Date
    let end: Date
    let genStart: Date   // completionStartTime: when the first output token arrived
    let prompt: Double
    let completion: Double
    let cached: Double
    let spend: Double
    let source: String
    let model: String
    var total: Double { prompt + completion }
    var fresh: Double { max(prompt - cached, 0) + completion }  // uncached in + out

    func fractions(from: Date, to: Date) -> (f: Double, fo: Double)? {
        let upper = min(end, to)
        let overlap = upper.timeIntervalSince(max(start, from))
        guard overlap > 0 else { return nil }
        let generationOverlap = max(0, upper.timeIntervalSince(max(genStart, from)))
        return (overlap / end.timeIntervalSince(start), generationOverlap / end.timeIntervalSince(genStart))
    }
}

struct Totals {
    var tokens = 0.0, fresh = 0.0, completion = 0.0, cached = 0.0, spend = 0.0, requests = 0.0
    var rowCount = 0  // distinct overlapping log rows, not the weighted request count

    /// Component-wise addition — the merge point when usage arrives from more than one
    /// source (LiteLLM proxy + the Antigravity local collector).
    mutating func add(_ other: Totals) {
        tokens += other.tokens
        fresh += other.fresh
        completion += other.completion
        cached += other.cached
        spend += other.spend
        requests += other.requests
        rowCount += other.rowCount
    }
}

func fmt(_ n: Double) -> String {
    // Thresholds sit just below the rounding boundary of the next unit.
    switch n {
    case 999_950_000...: return String(format: "%.2fB", n / 1_000_000_000)
    case 995_000...: return String(format: "%.1fM", n / 1_000_000)
    case 9_950...: return String(format: "%.0fk", n / 1000)
    case 995...: return String(format: "%.1fk", n / 1000)
    case 9.95...: return String(format: "%.0f", n)
    case 0.1...: return String(format: "%.1f", n)
    case 0.05...: return String(format: "%.2f", n)
    default: return "0"
    }
}

/// Adaptive money: "$1.23" at/above half a cent; below that, enough decimals to keep
/// one significant digit (min 3, max 6 — sub-micro-dollar rates floor there). Zero
/// renders "$0.00". Examples: $0.19/hr · $0.0043/hr · $0.0012.
func money(_ v: Double) -> String {
    guard v > 0 else { return "$0.00" }
    if v >= 0.005 { return String(format: "$%.2f", v) }
    let d = max(3, min(6, Int(ceil(-log10(v))) + 1))
    return "$" + String(format: "%.\(d)f", v)
}

/// CSV field escaping per RFC-4180: quote a field containing a comma, double-quote,
/// CR or LF, and double any embedded quotes. Source labels and model names come from
/// user-influenced data (key alias, User-Agent product), so every text field passes
/// through this before joining a CSV row.
func csvField(_ s: String) -> String {
    if s.contains(",") || s.contains("\"") || s.contains("\n") || s.contains("\r") {
        return "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
    return s
}

// MARK: - Startup trace (TOKENBURN_TRACE=1)

/// Lightweight launch-phase timing. Set TOKENBURN_TRACE=1 to print one line per
/// phase to stderr: monotonic since-process-start (t=) and delta since the
/// previous mark (d=). Idle cost when unset is a single bool compare. Marks are
/// thread-safe: the history decode completes off-main, everything else is main.
/// Implemented as file-scope state + free function (not enum statics): enum static
/// initializers with call-based values trap on this toolchain.
import Darwin

let traceEnabled = ProcessInfo.processInfo.environment["TOKENBURN_TRACE"] == "1"
private let traceT0 = mach_absolute_time()
private var traceLastMark: UInt64 = 0
private let traceLock = NSLock()

func traceMark(_ label: String) {
    guard traceEnabled else { return }
    traceLock.lock()
    let now = mach_absolute_time()
    let delta = Double(now - (traceLastMark == 0 ? traceT0 : traceLastMark)) / 1_000_000
    traceLastMark = now
    traceLock.unlock()
    let d = String(format: "%7.1f", delta)
    fputs("[trace] d=\(d)ms  \(label)\n", stderr)
}

// MARK: - LiteLLM source (real usage)

final class LiteLLMSource {
    private(set) var reqs: [String: Req] = [:]
    private(set) var lastError: String?
    /// Problem with the deep sweep only (truncation / partial pages) — older data may be
    /// missing while the live fast poll stays healthy.
    private(set) var deepIssue: String?
    private(set) var lastSuccess: Date?
    private(set) var truncated = false
    /// Newest endTime accepted into the cache.
    private(set) var newestEnd: Date?
    func newestCompleted(at now: Date) -> Date? {
        guard let newestEnd, newestEnd > now else { return newestEnd }
        // A backwards wall-clock adjustment can put already-cached rows in the future.
        return reqs.values.lazy.map(\.end).filter { $0 <= now }.max()
    }
    private var lastDeepAttempt = Date.distantPast
    private var fastBusy = false
    private var deepBusy = false
    private var fastErrorStreak = 0
    private var nextFastAttempt = Date.distantPast
    private var lastEvict = Date.distantPast
    /// Serial queue for the off-main eviction walk/sort (retention never races itself).
    private let evictQueue = DispatchQueue(label: "tokenburn.evict", qos: .utility)
    private var fastTasks: [URLSessionTask] = []   // in-flight fast-page tasks (Refresh Now)
    /// Generation of the current fast poll. Every launch (pollFast, including the one
    /// forcePoll triggers) bumps it; the completion closure captures the generation it
    /// launched under and skips its cleanup when a newer poll has superseded it, so a
    /// late completion can never clear the newer poll's fastBusy/fastTasks.
    private var fastGen = 0
    /// Startup ordering: let the first fast poll complete before the first deep sweep,
    /// so the hour-long page burst doesn't queue the freshness request behind itself on
    /// the proxy (LiteLLM serves DB queries back-to-back under load).
    private var firstFastDone = false
    private var firstFastTraced = false   // TOKENBURN_TRACE one-shot mark
    private var deepSweepTraced = false   // TOKENBURN_TRACE one-shot mark
    // --- Self-heal state (lane L2) ---
    /// Consecutive failed poll cycles since the ladder engaged — informational counter
    /// for diagnostics; the backoff step itself derives from fastErrorStreak.
    private var reconnectAttempts = 0
    /// True while the self-heal ladder is active (streak >= 2): gates the reachability
    /// probe cadence and the menu's "Reconnecting" banner. Cleared only by recovery
    /// confirmation, so a single lucky 200 can't flicker the state back and forth.
    private(set) var reconnecting = false
    /// Last time the reachability probe ran (gates one probe per Config.probeInterval).
    private var lastProbeAt = Date.distantPast
    /// Consecutive successful fast polls toward recovery confirmation.
    private(set) var recoverStreak = 0
    /// When recovery was confirmed; the menu shows "Reconnected ✓" briefly after this.
    private(set) var recoveredAt: Date?
    /// Whole seconds until the next fast attempt (0 once a poll may run) — feeds the
    /// "Reconnecting · next try Ns" menu banner.
    func secondsToNextAttempt(at now: Date) -> Int {
        max(0, Int(nextFastAttempt.timeIntervalSince(now).rounded(.up)))
    }
    /// Set by AppDelegate: forwards each first-seen request (and positive re-snapshot
    /// deltas) to HistoryStore for the per-source daily rollup. Always called on main
    /// (ingest runs on main), matching HistoryStore's main-thread confinement. The
    /// trailing Bool marks the richer-re-snapshot delta path (already-tracked row,
    /// cumulative growth only) so HistoryStore can credit it without the relaunch
    /// watermark gate.
    var onCredit: ((Req, Double, Double, Bool) -> Void)?
    private let query: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()
    private let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 60     // deep-sweep pages (per-request override below for fast)
        c.requestCachePolicy = .reloadIgnoringLocalCacheData  // live usage: never serve a cached GET
        c.httpMaximumConnectionsPerHost = 4  // gentler burst on the shared proxy
        return URLSession(configuration: c)
    }()
    // Dedicated fast-path session so a 1s freshness poll never queues behind deep-sweep
    // pages saturating the shared pool (headline freshness beats sweep throughput).
    // Timeout 20s: under proxy load a 100-row page can take >10s, and a timeout that is
    // shorter than the slow path means the fast poll would never succeed while loaded.
    private let fastSession: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 20
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.httpMaximumConnectionsPerHost = 2
        return URLSession(configuration: c)
    }()

    private func date(_ any: Any?) -> Date? {
        guard let s = any as? String else {
            if let n = any as? NSNumber {
                guard CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
                let v = n.doubleValue
                let epoch = abs(v) > 1e11 ? v / 1000 : v
                guard (-62_135_596_800.0...253_402_300_799.0).contains(epoch) else { return nil }
                return Date(timeIntervalSince1970: epoch)
            }
            return nil
        }
        // The older Foundation formatters truncate fractional timestamps to milliseconds.
        // Keep distinct first-token/end times even when both fall in the same millisecond.
        let text = s.trimmingCharacters(in: .whitespacesAndNewlines)
        let time = text.dropFirst(10)  // after YYYY-MM-DD, so "-" can only be an offset
        let zoned = time.contains { $0 == "+" || $0 == "-" || $0 == "Z" || $0 == "z" }
        let stamp = zoned ? text : text + "Z"  // naïve LiteLLM timestamps are UTC
        let style = Date.ISO8601FormatStyle(dateTimeSeparator: time.first == " " ? .space : .standard,
                                           includingFractionalSeconds: time.contains("."))
        guard let match = try? style.consuming(stamp, startingAt: stamp.startIndex,
                                               in: stamp.startIndex..<stamp.endIndex),
              match.upperBound == stamp.endIndex else { return nil }
        return match.output
    }

    func poll() {
        pollFast()
        // Self-heal: while the ladder is climbing, run a cheap reachability probe every
        // probeInterval instead of waiting blind for the next backoff step — a 200 from
        // the liveness endpoint (or the /v1/models fallback) escalates to an immediate
        // full retry, so recovery lands within seconds of the proxy coming back.
        if reconnecting, Date().timeIntervalSince(lastProbeAt) > Config.probeInterval {
            probeReachability()
        }
        // Cap the idle-empty steady state: keep the instant one-deep-sweep-after-wake,
        // but don't deep-sweep every second just because the cache is empty.
        // Startup: wait for the first fast poll to complete before the first deep sweep.
        if firstFastDone,
           (Date().timeIntervalSince(lastDeepAttempt) > Config.deepEvery
            || (reqs.isEmpty && Date().timeIntervalSince(lastDeepAttempt) > 5)) {
            pollDeep()
        }
    }

    /// Active reachability probe, used only while self-healing (reconnecting).
    /// Stage 1: GET /health/liveliness with NO auth header — LiteLLM's liveness route
    /// must answer unauthenticated, and the key gains nothing riding along on an
    /// endpoint whose shape this app does not control. 200 OK means the proxy process
    /// is up: escalate to a full authenticated retry immediately rather than waiting
    /// out the remaining backoff step. Stage 2 (fallback): if the liveness route is
    /// inconclusive (non-200, incl. 404 behind a path-rewriting reverse proxy), GET
    /// /v1/models with the regular Bearer key — the same auth the real poll uses, so a
    /// key problem stays distinguishable from a dead proxy. Either success escalates;
    /// both failures just leave the ladder alone, and the next probe fires after
    /// probeInterval. Recovery is thus cheap: at most one unauthenticated GET (plus at
    /// most one authenticated one) per probe window before spending real requests.
    private func probeReachability() {
        lastProbeAt = Date()
        guard let url = URLComponents(string: Config.baseURL + "/health/liveliness")?.url else { return }
        var r = URLRequest(url: url)
        r.timeoutInterval = 8
        // No Authorization header by design (see doc comment).
        session.dataTask(with: r) { [weak self] _, resp, err in
            DispatchQueue.main.async {
                guard let self else { return }
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if err == nil, code == 200 { self.escalateProbe(); return }
                self.probeModelsFallback()
            }
        }.resume()
    }

    /// Stage-2 probe fallback: GET /v1/models under the real Bearer key.
    private func probeModelsFallback() {
        guard let key = Config.apiKey(),
              let url = URLComponents(string: Config.baseURL + "/v1/models")?.url else { return }
        var r = URLRequest(url: url)
        r.timeoutInterval = 8
        r.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        session.dataTask(with: r) { [weak self] _, resp, err in
            DispatchQueue.main.async {
                guard let self else { return }
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if err == nil, code == 200 { self.escalateProbe() }
            }
        }.resume()
    }

    /// The probe answered: clear the pending backoff wait so the very next 1s tick runs
    /// a real authenticated poll. Ladder state itself is untouched — recovery
    /// confirmation (recoverStreak) still decides when the banner and lastError clear.
    private func escalateProbe() {
        guard reconnecting else { return }
        nextFastAttempt = .distantPast
    }

    /// Manual refresh: clears error backoff and re-polls immediately (fast + deep),
    /// so the bar resumes tracking even if the previous cycle stalled.
    func forcePoll() {
        fastErrorStreak = 0
        nextFastAttempt = .distantPast
        // A wedged in-flight fetch (up to 10s fast / 60s deep request timeout) made Refresh
        // Now a no-op for the fast path; cancel it so the next tick starts a fresh poll
        // immediately. The cancelled completion is neutral (see fetchOne): no error/backoff.
        for t in fastTasks { t.cancel() }
        fastTasks = []
        fastBusy = false   // superseded completion is fastGen-guarded: no late clear of the new cycle
        pollFast()
        pollDeep()
    }

    private func authKey() -> String? {
        if let key = Config.apiKey() { return key }
        lastError = "No LITELLM_API_KEY in \(Config.envFile)"
        return nil
    }

    /// Fast poll: keeps the recent window fresh with a single small page. The page is
    /// sorted newest-first, so one fetch covers the newest ~100 requests.
    func pollFast() {
        guard !fastBusy, Date() >= nextFastAttempt, let key = authKey() else { return }
        fastBusy = true
        fastGen += 1
        let gen = fastGen
        let now = Date()
        fetchPages(from: now.addingTimeInterval(-Config.lookback), to: now.addingTimeInterval(300),
                    key: key, maxPages: Config.fastPageCap, fast: true) { [weak self] err in
            guard let self, self.fastGen == gen else { return }  // superseded poll: skip cleanup
            self.fastBusy = false
            self.fastTasks = []
            // Evict on a 60s cadence (plus a size trigger) so a full-dictionary filter isn't
            // allocating and scanning per second; still rides the fast poll, so retention
            // keeps not depending on deep-sweep health. Expired entries overlap no queried
            // window, so a <=60s eviction delay is unobservable. The count trigger bounds
            // worst-case RSS under a log flood (20k entries ≈ 10 MB). The expired-id walk
            // and the 20k sort run off main on a serial queue; main only removes the ids
            // that are still unchanged since the snapshot, so rows added or enriched
            // there in between always survive.
            if Date().timeIntervalSince(lastEvict) > 60 || self.reqs.count > 20_000 {
                lastEvict = Date()
                let cutoff = Date().addingTimeInterval(-(Config.retain + Config.logLag))
                let snapshot = self.reqs
                evictQueue.async { [weak self] in
                    let expired = snapshot.filter { $0.value.end <= cutoff }.map(\.key)
                    var overCap: Set<String>?
                    if snapshot.count - expired.count > 20_000 {
                        overCap = Set(snapshot.filter { $0.value.end > cutoff }
                            .sorted { $0.value.end > $1.value.end }.prefix(20_000).map(\.key))
                    }
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        for id in expired where snapshot[id] == self.reqs[id] {
                            self.reqs.removeValue(forKey: id)   // unchanged since snapshot: still expired
                        }
                        if let keep = overCap {
                            let doomed = self.reqs.filter { snapshot[$0.key] == $0.value && !keep.contains($0.key) }.map(\.key)
                            for id in doomed { self.reqs.removeValue(forKey: id) }
                        }
                    }
                }
            }
            if let err {
                self.lastError = err
                self.fastErrorStreak = min(self.fastErrorStreak + 1, 8)
                // One quick retry after the first failure (transient blip): a single 500
                // should not blank the bar for a full backoff step. Auth errors are never
                // quick-retried (a bad key won't heal in 1s). Past that the self-heal
                // ladder doubles (2s base) up to Config.maxBackoff with ±20% jitter per
                // step, so many simultaneous clients never re-sync in lockstep against a
                // loaded proxy; the reachability probe can escalate a step early once
                // the proxy starts answering again.
                let authErr = err.contains("auth rejected")
                self.recoverStreak = 0
                if self.fastErrorStreak >= 2 {
                    self.reconnecting = true
                    self.recoveredAt = nil
                }
                self.reconnectAttempts += 1
                let step: TimeInterval = (self.fastErrorStreak == 1 && !authErr)
                    ? 1
                    : min(Config.maxBackoff, pow(2.0, Double(self.fastErrorStreak - 1)))
                self.nextFastAttempt = Date().addingTimeInterval(step * (0.8 + Double.random(in: 0...0.4)))
                if self.fastErrorStreak >= 3 {
                    // Proxy looks unhealthy (repeated fast failures): hold deep sweeps until
                    // the fast path recovers, so a maintenance window is polled calmly
                    // (1 request/backoff step instead of 60-page bursts every 2 min).
                    self.lastDeepAttempt = Date()
                }
            } else {
                // Recovery confirmation: after an outage, one lucky 200 (a proxy that
                // answers once then stalls again) must not flip every derived state back
                // — require recoverStreakNeeded consecutive wins before declaring healthy.
                // While confirmation is pending the error text stays up and the menu keeps
                // the Reconnecting banner; confirmation clears it and stamps recoveredAt.
                if self.reconnecting {
                    self.recoverStreak += 1
                    if self.recoverStreak >= Config.recoverStreakNeeded {
                        self.reconnecting = false
                        self.recoverStreak = 0
                        self.reconnectAttempts = 0
                        self.lastError = nil
                        self.recoveredAt = Date()
                    }
                } else {
                    self.lastError = nil
                }
                self.lastSuccess = Date()
                self.fastErrorStreak = 0
                self.nextFastAttempt = .distantPast
            }
            if !self.firstFastTraced {
                self.firstFastTraced = true
                traceMark("first fast poll complete")
            }
            self.firstFastDone = true
        }
    }

    /// Deep sweep: catches requests that started before the fast window (long-running ones)
    /// and keeps the hour view complete. Runs concurrently with fast polls.
    func pollDeep() {
        guard !deepBusy, let key = authKey() else { return }
        deepBusy = true
        lastDeepAttempt = Date()
        if !deepSweepTraced { traceMark("first deep sweep started") }
        let now = Date()
        fetchPages(from: now.addingTimeInterval(-Config.deepLookback), to: now.addingTimeInterval(300),
                    key: key, maxPages: Config.pageCap, fast: false) { [weak self] err in
            guard let self else { return }
            self.deepBusy = false
            if !self.deepSweepTraced {
                self.deepSweepTraced = true
                traceMark("first deep sweep complete")
            }
            if let err {
                self.deepIssue = err
            } else if self.truncated {
                self.deepIssue = "Log fetch truncated (\(Config.pageCap) pages)"
            } else {
                self.deepIssue = nil
                self.lastSuccess = Date()
            }
        }
    }

    /// Fetches page 1 (which also carries the newest rows, sorted descending), then the
    /// remaining pages concurrently so freshness doesn't depend on sequential round-trips.
    /// `maxPages` bounds the fan-out (2 for fast polls — fastPageCap; Config.pageCap for
    /// deep sweeps).
    private func fetchPages(from: Date, to: Date, key: String, maxPages: Int, fast: Bool,
                            done: @escaping (String?) -> Void) {
        let first = fetchOne(page: 1, from: from, to: to, key: key, timeout: fast ? 20 : 60, useFastSession: fast) { [weak self] res in
            DispatchQueue.main.async {
                guard let self else { return }
                switch res {
                case .failure(let e):
                    done(e.message)
                case .success(let (obj, rows)):
                    self.ingest(rows)
                    // Harden total_pages parsing: fractional JSON numbers (NSNumber<Double>)
                    // fail an `as? Int`, silently skipping pages 2+; NaN/±inf (parseable
                    // from strings like "NaN") would trap Int() — clamp to a finite range.
                    let tpRaw = obj["total_pages"]
                    let tpVal = (tpRaw as? NSNumber)?.doubleValue
                        ?? (tpRaw as? String).flatMap(Double.init) ?? 1
                    let totalPages = max(1, Int(min(max(tpVal.isFinite ? tpVal : 0, 0), 10_000)))
                    if !fast { self.truncated = totalPages > Config.pageCap }
                    let cap = min(totalPages, maxPages)
                    guard cap > 1 else { done(nil); return }
                    let group = DispatchGroup()
                    let lock = NSLock()
                    var firstError: String?
                    var failedPages = 0
                    for p in 2...cap {
                        group.enter()
                        // Track page-2+ tasks in fastTasks too, so Refresh Now's sweep
                        // (⌘R) cancels the whole in-flight fan-out, not just page 1;
                        // each entry is removed again when its own completion runs.
                        var cont: URLSessionTask?
                        cont = self.fetchOne(page: p, from: from, to: to, key: key, timeout: 60, useFastSession: fast) { r in
                            DispatchQueue.main.async {
                                if fast, let cont { self.fastTasks.removeAll { $0 === cont } }
                                switch r {
                                case .success(let (_, rows2)): self.ingest(rows2)
                                case .failure(let e):
                                    lock.lock()
                                    failedPages += 1
                                    if firstError == nil { firstError = e.message }
                                    lock.unlock()
                                }
                                group.leave()
                            }
                        }
                        if fast, let cont { self.fastTasks.append(cont) }
                    }
                    group.notify(queue: .main) {
                        if failedPages > 0 {
                            done("\(failedPages) of \(cap - 1) pages failed (\(firstError ?? "error")) — partial data")
                        } else {
                            done(nil)
                        }
                    }
                }
            }
        }

        // Track the in-flight page-1 task so Refresh Now (⌘R) can cancel a wedged fetch.
        if fast, let first { fastTasks.append(first) }
    }

    private struct FetchFailure: Error { let message: String }

    @discardableResult
    private func fetchOne(page: Int, from: Date, to: Date, key: String, timeout: TimeInterval, useFastSession: Bool = false,
                          done: @escaping (Result<(obj: [String: Any], rows: [[String: Any]]), FetchFailure>) -> Void) -> URLSessionTask? {
        var comps = URLComponents(string: Config.baseURL + "/spend/logs/ui")
        comps?.queryItems = [
            URLQueryItem(name: "start_date", value: query.string(from: from)),
            URLQueryItem(name: "end_date", value: query.string(from: to)),
            URLQueryItem(name: "page", value: String(page)),
            URLQueryItem(name: "page_size", value: "100"),
        ]
        guard let url = comps?.url else { done(.failure(FetchFailure(message: "Bad base URL"))); return nil }
        var r = URLRequest(url: url)
        r.timeoutInterval = timeout          // fast: 20s (matches the fast session); deep pages: 60s
        r.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        let s = useFastSession ? fastSession : session
        let task = s.dataTask(with: r) { data, resp, err in
            // Refresh Now cancels a wedged fetch to unstick the fast path; that is
            // neutral, not an error — recording it would trip the backoff ladder.
            if let e = err as NSError?, e.domain == NSURLErrorDomain, e.code == NSURLErrorCancelled {
                done(.success((obj: [:], rows: [])))
                return
            }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard err == nil, code == 200, let data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rows = obj["data"] as? [[String: Any]] else {
                let detail: String
                if let err { detail = err.localizedDescription }
                else if code == 401 || code == 403 {
                    detail = "auth rejected (HTTP \(code)) — check LITELLM_API_KEY in \(Config.envFile)"
                    Config.invalidateKeyCache()   // re-read the file next poll; a fixed key recovers in ≤1s
                }
                else if code == 404 { detail = "endpoint not found (HTTP 404) — check baseURL" }
                else if code == 200 { detail = (data?.isEmpty == false) ? "unparseable response (HTTP 200, body not JSON)" : "empty response body (HTTP 200)" }
                else { detail = "LiteLLM returned HTTP \(code)" }
                done(.failure(FetchFailure(message: detail)))
                return
            }
            done(.success((obj, rows)))
        }
        task.resume()
        return task
    }

    private func num(_ any: Any?) -> Double {
        let v: Double
        if let n = any as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { v = n.doubleValue }
        else if let s = any as? String { v = Double(s) ?? 0 }
        else { return 0 }
        return v.isFinite ? v : 0
    }

    /// Extracts the first "User-Agent: …" entry from the top-level request_tags array.
    private func userAgent(_ row: [String: Any]) -> String {
        guard let tags = row["request_tags"] as? [Any] else { return "" }
        for t in tags {
            if let s = t as? String, s.lowercased().hasPrefix("user-agent:") {
                return s
            }
        }
        return ""
    }

    private func ingest(_ rows: [[String: Any]], now: Date = Date()) {
        for row in rows {
            guard let id = row["request_id"] as? String, !id.isEmpty,
                  let start = date(row["startTime"]) else { continue }
            let prompt = max(0, num(row["prompt_tokens"]))
            let completion = max(0, num(row["completion_tokens"]))
            let spend = num(row["spend"])
            // Auth failures with no usage shouldn't count as requests.
            if (row["status"] as? String) == "failure", prompt == 0, completion == 0, spend == 0 {
                continue
            }
            let end: Date
            if let reportedEnd = date(row["endTime"]), reportedEnd > start {
                end = reportedEnd
            } else {
                end = start.addingTimeInterval(0.5)
            }
            guard end <= now else { continue }  // not completed at this clock reading
            // A missing or invalid first-token timestamp cannot erase actual output.
            // Fall back to the full request; keep valid short generation phases intact.
            let firstToken = date(row["completionStartTime"]) ?? start
            let genStart = firstToken >= start && firstToken < end ? firstToken : start
            let meta = row["metadata"] as? [String: Any] ?? [:]
            let usage = meta["usage_object"] as? [String: Any] ?? [:]
            let details = usage["prompt_tokens_details"] as? [String: Any] ?? [:]
            let alias = (meta["user_api_key_alias"] as? String) ?? ""
            let source = Config.sourceLabel(alias: alias, ua: userAgent(row))
            let group = (row["model_group"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            // Model grouping label: model_group when present, else the row's model; an
            // empty/missing value lands in the shared "unknown" bucket so the Models
            // section and the daily per-model history never show a blank row label.
            let modelName = group
                ?? (row["model"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? "unknown"
            let incoming = Req(
                start: start, end: end, genStart: genStart,
                prompt: prompt, completion: completion,
                cached: max(0, num(details["cached_tokens"])), spend: spend,
                source: source, model: modelName)
            // Pages race: a slow deep page can carry a copy of a row the fast poll already
            // recorded. Copies are identical today, but last-writer-wins would regress
            // tokens for up to one deep-sweep cycle (~120s) if LiteLLM ever rewrites a
            // row mid-flight. Keep the richer snapshot: a later endTime or more tokens
            // wins; an older/smaller copy of the same request never does.
            if let old = reqs[id], old.end >= incoming.end, old.total >= incoming.total {
                // stale or equal copy — keep what we already have
            } else if let old = reqs[id] {
                // Richer re-snapshot of a row LiteLLM rewrote mid-flight: store it, and
                // credit only the growth so bySource tracks the authoritative totals.
                reqs[id] = incoming
                if old.end == newestEnd, incoming.end < old.end {
                    newestEnd = reqs.values.lazy.map(\.end).max()
                }
                onCredit?(incoming, max(incoming.total - old.total, 0), max(incoming.spend - old.spend, 0), true)
            } else {
                reqs[id] = incoming
                onCredit?(incoming, incoming.total, incoming.spend, false)
            }
            if end > (newestEnd ?? .distantPast) { newestEnd = end }
        }
    }

    /// Sums usage over [from, to]. Total/input/cached/spend spread evenly across each request's
    /// full duration; output tokens spread across the reported generation phase (first token → last).
    /// `by` groups by source; `also` adds a second grouping (model) in the SAME sweep — the
    /// per-request overlap math and spread increments are computed once and added to every
    /// bucket, so an extra grouping costs one dictionary insert per request, never a second
    /// full-dict pass. Unused groupings cost nothing (their dicts stay empty).
    func totals(from: Date, to: Date, by keyPath: KeyPath<Req, String>? = nil,
                also alsoKeyPath: KeyPath<Req, String>? = nil, completedBy: Date = .distantFuture)
        -> (all: Totals, groups: [String: Totals], groups2: [String: Totals]) {
        var all = Totals()
        var groups: [String: Totals] = [:]
        var groups2: [String: Totals] = [:]
        for r in reqs.values {
            guard r.end <= completedBy, let (f, fo) = r.fractions(from: from, to: to) else { continue }
            // Spread increments computed once; identical values added to every bucket.
            let dTokens = r.total * f
            let dCached = r.cached * f
            let dCompletion = r.completion * fo
            let dFresh = max(r.prompt - r.cached, 0) * f + r.completion * fo
            let dSpend = r.spend * f
            func bump(_ t: inout Totals) {
                t.tokens += dTokens
                t.cached += dCached
                t.completion += dCompletion
                t.fresh += dFresh
                t.spend += dSpend
                t.requests += f
                t.rowCount += 1
            }
            bump(&all)
            if let keyPath { bump(&groups[r[keyPath: keyPath], default: Totals()]) }
            if let alsoKeyPath { bump(&groups2[r[keyPath: alsoKeyPath], default: Totals()]) }
        }
        return (all, groups, groups2)
    }

    /// One dict walk that yields the live-window totals (with the same optional
    /// groupings as totals()), the 5-minute-window totals, and — when `extraFrom` is
    /// set — the totals over [extraFrom, to] (a generic extra window; the tick no
    /// longer sets it, but the headline fixture still pins its parity with totals()).
    /// Replaces
    /// the two or three separate totals() sweeps per tick with a single walk over the
    /// request cache: each window's per-request arithmetic is exactly totals()' formula,
    /// each accumulator only ever receives the same increments in the same order, and
    /// requests overlapping no window are dropped by cheap overlap checks before any
    /// spread math — so every output is bit-identical to separate totals() calls over
    /// the same windows.
    func totalsLive(from: Date, to: Date,
                    by keyPath: KeyPath<Req, String>? = nil,
                    also alsoKeyPath: KeyPath<Req, String>? = nil,
                    extraFrom: Date? = nil, completedBy: Date = .distantFuture)
        -> (all: Totals, groups: [String: Totals], groups2: [String: Totals], five: Totals, extra: Totals) {
        let fiveFrom = to.addingTimeInterval(-300)
        var all = Totals(), groups: [String: Totals] = [:], groups2: [String: Totals] = [:]
        var five = Totals(), extra = Totals()
        func bump(_ t: inout Totals, _ f: Double, _ fo: Double, _ r: Req) {
            t.tokens += r.total * f
            t.cached += r.cached * f
            t.completion += r.completion * fo
            t.fresh += max(r.prompt - r.cached, 0) * f + r.completion * fo
            t.spend += r.spend * f
            t.requests += f
            t.rowCount += 1
        }
        for r in reqs.values where r.end <= completedBy {
            let w5 = r.fractions(from: fiveFrom, to: to)
            let wL = r.fractions(from: from, to: to)
            let wX = extraFrom.flatMap { r.fractions(from: $0, to: to) }
            guard w5 != nil || wL != nil || wX != nil else { continue }
            if let w = w5 { bump(&five, w.f, w.fo, r) }
            if let w = wL {
                bump(&all, w.f, w.fo, r)
                if let keyPath { bump(&groups[r[keyPath: keyPath], default: Totals()], w.f, w.fo, r) }
                if let alsoKeyPath { bump(&groups2[r[keyPath: alsoKeyPath], default: Totals()], w.f, w.fo, r) }
            }
            if let w = wX { bump(&extra, w.f, w.fo, r) }
        }
        return (all, groups, groups2, five, extra)
    }
}

// MARK: - Antigravity source (direct Google traffic)

/// Antigravity (the IDE) calls Google models DIRECTLY — its traffic never passes
/// through the LiteLLM proxy, so it is invisible to LiteLLMSource. This collector
/// reads Antigravity's own local telemetry instead: one SQLite database per
/// conversation under ~/.gemini/antigravity/conversations, whose `steps.metadata`
/// protobuf blobs carry per-step token usage. Only the shapes verified against live
/// databases are decoded — a hand-rolled wire walk, no protobuf dependency:
///   steps.metadata:   field 1 { field 1: start epoch secs }
///                     field 6 { field 1: end epoch secs (when present) }
///                     field 9 { f1: model enum, f2: fresh input, f3: output, f5: cache-read }
///                     field 20 { field 3: gen_metadata idx }
///   gen_metadata.data: field 1 { f3: model enum, f19: model name }
/// Read-only and never blocking: every scan runs on a dedicated serial utility queue
/// with a 100 ms busy timeout; any open/query failure skips that DB for this scan
/// (a failed DB is never marked clean, so the (mtime, size) cache can't pin it
/// unreadable forever). Totals are published back on the main queue, matching
/// HistoryStore's confinement. A per-DB max-idx watermark persists across launches,
/// so a relaunch never re-credits a step; the in-memory `seen` set the watermark
/// replaces is unnecessary because `steps.idx` is assigned monotonically with insert
/// time (f2+f3+f5 > 0 marks a real LLM step; tool/UI rows carry no usage and are
/// skipped at parse time).
final class AntigravitySource {
    static let sourceName = "Antigravity"
    private static let dir = NSHomeDirectory() + "/.gemini/antigravity/conversations"
    private static let scanWindow: TimeInterval = 30 * 86400   // only recent steps are credited
    private static let sqliteChunk = 400                        // idx placeholders per gen_metadata query

    private(set) var reqs: [Req] = []                // credited steps (main-confined)
    private(set) var lastScan: Date?
    private(set) var lastIssue: String?
    private(set) var stepCount = 0                   // LLM steps credited since launch
    private(set) var newestEnd: Date?
    /// Same shape as LiteLLMSource.onCredit; always called on main. `resnapshot` is
    /// always false — steps are append-only and watermark-gated, so each is credited
    /// exactly once. spend is 0: direct calls are not billed through the proxy. The
    /// consumer routes this to HistoryStore.creditLocal: the proxy's per-day credit
    /// watermark must not gate this stream (the per-DB step-idx watermark below is
    /// the dedup mechanism). That watermark is persisted once per scan batch (at the
    /// end of scan()'s main-queue delivery), so a crash between a fold and that
    /// persist re-credits the batch on the next launch — accepted (one duplicate
    /// batch) over losing history.
    var onCredit: ((Req, Double, Double, Bool) -> Void)?

    /// Queue-confined: dbFileName -> max step idx credited (or decided-skipped).
    private var watermark: [String: Int64] = [:]
    /// Queue-confined: DBs whose (mtime, size) have not changed since their last clean scan.
    private var clean: [String: (mtime: Date, size: Int)] = [:]
    private let queue = DispatchQueue(label: "tokenburn.antigravity", qos: .utility)
    /// CLI modes must not persist state: an uncredited scan that advanced the on-disk
    /// watermark would hide real usage from the live app.
    private let passive = CommandLine.arguments.contains("--once")
        || CommandLine.arguments.contains("--export-csv")
    private var watermarkURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TokenBurn/antigravity-seen.json")
    }

    init() {
        if let data = try? Data(contentsOf: watermarkURL),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: NSNumber] {
            watermark = obj.mapValues { $0.int64Value }
        }
    }

    /// Kick a scan (never blocks the caller). Runs at launch, on the 60s history timer,
    /// after wake, and on Refresh Now.
    func scanIfNeeded() {
        queue.async { [weak self] in self?.scan() }
    }

    /// Synchronous variant for --once diagnostics (no UI to block).
    func scanNow() {
        queue.sync { scan() }
    }

    func newestCompleted(at now: Date) -> Date? {
        guard let newestEnd, newestEnd > now else { return newestEnd }
        return reqs.lazy.map(\.end).filter { $0 <= now }.max()
    }

    /// Sums usage over [from, to] with the same spread arithmetic as
    /// LiteLLMSource.totals (tokens/spend spread over the request; output over the
    /// generation phase). Runs on main, like every other consumer of `reqs`.
    func totals(from: Date, to: Date) -> (all: Totals, groups: [String: Totals], groups2: [String: Totals]) {
        var all = Totals()
        var groups: [String: Totals] = [:]
        var groups2: [String: Totals] = [:]
        func bump(_ t: inout Totals, _ r: Req, _ f: Double, _ fo: Double) {
            t.tokens += r.total * f
            t.cached += r.cached * f
            t.completion += r.completion * fo
            t.fresh += max(r.prompt - r.cached, 0) * f + r.completion * fo
            t.spend += r.spend * f
            t.requests += f
            t.rowCount += 1
        }
        for r in reqs {
            guard let (f, fo) = r.fractions(from: from, to: to) else { continue }
            bump(&all, r, f, fo)
            bump(&groups[Self.sourceName, default: Totals()], r, f, fo)
            bump(&groups2[r.model, default: Totals()], r, f, fo)
        }
        return (all, groups, groups2)
    }

    private func scan() {   // queue-confined
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: Self.dir)
            .filter({ $0.hasSuffix(".db") }) else { return }
        var freshReqs: [Req] = []
        var newClean: [String: (mtime: Date, size: Int)] = [:]
        var failed = 0
        for name in names.sorted() {
            let path = Self.dir + "/" + name
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                  let mtime = attrs[.modificationDate] as? Date,
                  let size = (attrs[.size] as? NSNumber)?.intValue else { continue }
            if let c = clean[name], c.mtime == mtime, c.size == size { continue }
            switch scanOne(name, path) {
            case .ok(let steps, let maxIdx):
                freshReqs.append(contentsOf: steps)
                if let maxIdx { watermark[name] = max(maxIdx, watermark[name] ?? 0) }
                newClean[name] = (mtime: mtime, size: size)
                clean[name] = (mtime: mtime, size: size)   // queue-confined like the reader below
            case .dirty:
                failed += 1   // leave out of `clean`: retry next scan regardless of mtime
            }
        }
        guard !freshReqs.isEmpty || !newClean.isEmpty || failed > 0 else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            for r in freshReqs {
                self.reqs.append(r)
                self.stepCount += 1
                if r.end > (self.newestEnd ?? .distantPast) { self.newestEnd = r.end }
                self.onCredit?(r, r.total, 0, false)
            }
            self.lastScan = Date()
            self.lastIssue = failed > 0 ? "\(failed) conversation DB(s) unreadable this scan" : nil
            self.prune()
            self.persistWatermark()
        }
    }

    private enum ScanOutcome {
        case ok(reqs: [Req], maxIdx: Int64?)
        case dirty
    }

    private func scanOne(_ name: String, _ path: String) -> ScanOutcome {
        let from = watermark[name] ?? 0
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            let rc = sqlite3_errcode(db)
            sqlite3_close(db)
            if rc == SQLITE_READONLY || rc == SQLITE_BUSY || rc == SQLITE_CANTOPEN { initShm(path) }
            return .dirty
        }
        sqlite3_busy_timeout(db, 100)
        defer { sqlite3_close(db) }
        // steps (new rows only), parsed in one pass; `idx` is assigned monotonically
        // with insert time, so a max-idx watermark only skips rows already decided.
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT idx, metadata FROM steps WHERE idx > ? AND metadata IS NOT NULL", -1, &stmt, nil) == SQLITE_OK else {
            sqlite3_finalize(stmt)
            let rc = sqlite3_errcode(db)
            if rc == SQLITE_READONLY || rc == SQLITE_BUSY || rc == SQLITE_CANTOPEN { initShm(path) }
            return .dirty
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, from)
        let cutoff = Date().addingTimeInterval(-Self.scanWindow).timeIntervalSince1970
        // Tolerate small clock skew in the step's own start stamp: a step claimed to
        // start slightly ahead of this wall clock is still credited (its watermark has
        // already advanced), only absurd future stamps are dropped.
        let nowEpoch = Date().timeIntervalSince1970 + 120
        var maxIdx: Int64?
        var genIdxNeeded = Set<Int64>()
        struct ParsedStep {
            var start: TimeInterval
            var end: TimeInterval      // resolved: start + max(0.5, field6 - field1)
            var prompt: Double         // fresh input + cache-read
            var cached: Double         // cache-read
            var completion: Double
            var modelEnum: UInt64
            var genIdx: UInt64?
        }
        var parsed: [ParsedStep] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                let idx = sqlite3_column_int64(stmt, 0)
                maxIdx = max(idx, maxIdx ?? 0)
                guard let blob = sqlite3_column_blob(stmt, 1) else { continue }
                let data = Data(bytes: blob, count: Int(sqlite3_column_bytes(stmt, 1)))
                guard let step = Self.step(data) else { continue }
                guard step.start >= cutoff, step.start <= nowEpoch else { continue }
                if let gi = step.genIdx, gi > 0 { genIdxNeeded.insert(Int64(gi)) }
                let end = step.start + (step.end.map { max(0.5, $0 - step.start) } ?? 0.5)
                parsed.append(ParsedStep(start: step.start, end: end,
                                         prompt: Double(step.freshIn &+ step.cacheRead),
                                         cached: Double(step.cacheRead),
                                         completion: Double(step.output),
                                         modelEnum: step.modelEnum, genIdx: step.genIdx))
            } else if rc == SQLITE_DONE {
                break
            } else {
                // Partial read: discard everything from this DB and retry next scan.
                let err = sqlite3_errcode(db)
                if err == SQLITE_BUSY || err == SQLITE_READONLY { initShm(path) }
                return .dirty
            }
        }
        // gen_metadata names for exactly the steps being credited now
        var names: [Int64: String] = [:]
        if !genIdxNeeded.isEmpty {
            let sorted = genIdxNeeded.sorted()
            for start in stride(from: 0, to: sorted.count, by: Self.sqliteChunk) {
                let chunk = Array(sorted[start..<min(start + Self.sqliteChunk, sorted.count)])
                let marks = String(repeating: "?,", count: chunk.count).dropLast()
                var gstmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, "SELECT idx, data FROM gen_metadata WHERE idx IN (\(marks))", -1, &gstmt, nil) == SQLITE_OK else {
                    sqlite3_finalize(gstmt)
                    return .dirty
                }
                for (i, idx) in chunk.enumerated() { sqlite3_bind_int64(gstmt, Int32(i + 1), idx) }
                while true {
                    let rc = sqlite3_step(gstmt)
                    if rc == SQLITE_ROW {
                        let idx = sqlite3_column_int64(gstmt, 0)
                        if let blob = sqlite3_column_blob(gstmt, 1) {
                            let data = Data(bytes: blob, count: Int(sqlite3_column_bytes(gstmt, 1)))
                            if let n = Self.genModelName(data) { names[idx] = n }
                        }
                    } else if rc == SQLITE_DONE {
                        break
                    } else {
                        sqlite3_finalize(gstmt)
                        return .dirty
                    }
                }
                sqlite3_finalize(gstmt)
            }
        }
        let reqs = parsed.map { s -> Req in
            let model = s.genIdx.flatMap { names[Int64($0)] } ?? Self.fallbackModel(s.modelEnum)
            let start = Date(timeIntervalSince1970: s.start)
            return Req(start: start, end: start.addingTimeInterval(s.end - s.start), genStart: start,
                       prompt: s.prompt, completion: s.completion, cached: s.cached, spend: 0,
                       source: Self.sourceName, model: model)
        }
        return .ok(reqs: reqs, maxIdx: maxIdx)
    }

    /// One cheap READWRITE pass lets SQLite (re)build the shared-memory WAL index: a
    /// clean WAL database keeps journal_mode=wal in its header forever, and after the
    /// IDE closes a conversation the -shm file is gone — a READONLY connection cannot
    /// initialize it and reports SQLITE_READONLY. This writes no frames into the
    /// database; afterwards plain READONLY access works again.
    private func initShm(_ path: String) {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db else {
            sqlite3_close(db)
            return
        }
        sqlite3_busy_timeout(db, 100)
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT 1 FROM steps LIMIT 1", -1, &stmt, nil) == SQLITE_OK {
            _ = sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
        sqlite3_close(db)
    }

    func persistWatermark() {   // queue-confined
        guard !passive else { return }
        let payload = Dictionary(uniqueKeysWithValues: watermark.map { ($0.key, NSNumber(value: $0.value)) })
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else { return }
        let dir = watermarkURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: watermarkURL, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: watermarkURL.path)
    }

    private func prune() {   // main-confined
        let cutoff = Date().addingTimeInterval(-Self.scanWindow)
        guard reqs.contains(where: { $0.end < cutoff }) else { return }
        reqs = reqs.filter { $0.end >= cutoff }
    }

    // --- protobuf wire decoding ---------------------------------------------------

    private struct AgStep {
        var start: Double
        var end: Double?
        var modelEnum: UInt64
        var freshIn: UInt64
        var output: UInt64
        var cacheRead: UInt64
        var genIdx: UInt64?
    }

    private static func fallbackModel(_ modelEnum: UInt64) -> String {
        modelEnum != 0 ? "antigravity-model-\(modelEnum)" : "antigravity-model-unknown"
    }

    /// steps.metadata → usage fields (nil for tool/UI rows: f2+f3+f5 all zero).
    private static func step(_ d: Data) -> AgStep? {
        // Epoch-seconds sanity: 0..2100 — anything else is a malformed blob; the
        // 30-day window check downstream bounds what is credited anyway.
        guard let f1 = Pb.embedded(d, field: 1), let s = Pb.varint(f1, field: 1),
              s > 0, s <= UInt64(4_107_753_600) else { return nil }
        let end = Pb.embedded(d, field: 6).flatMap { Pb.varint($0, field: 1) }
        guard let f9 = Pb.embedded(d, field: 9) else { return nil }
        let model = Pb.varint(f9, field: 1) ?? 0
        let fresh = Pb.varint(f9, field: 2) ?? 0
        let out = Pb.varint(f9, field: 3) ?? 0
        let cache = Pb.varint(f9, field: 5) ?? 0
        guard fresh &+ out &+ cache > 0 else { return nil }
        let genIdx = Pb.embedded(d, field: 20).flatMap { Pb.varint($0, field: 3) }
        return AgStep(start: Double(s), end: end.map(Double.init), modelEnum: model,
                      freshIn: fresh, output: out, cacheRead: cache, genIdx: genIdx)
    }

    /// gen_metadata.data → the model name (field 1.19) when present.
    private static func genModelName(_ d: Data) -> String? {
        guard let f1 = Pb.embedded(d, field: 1), let name = Pb.text(f1, field: 19), !name.isEmpty else { return nil }
        return name
    }
}

/// Minimal protobuf wire-format reader for the two Antigravity blobs (steps.metadata,
/// gen_metadata.data). Handles the shapes those files use: varints, length-delimited
/// embedded messages/strings, and fixed 32/64-bit fields (skipped). Wire types 3/4
/// (groups) abort the walk — absent in these files.
private enum Pb {
    static func readVarint(_ data: Data, _ i: Int, _ end: Int) -> (UInt64, Int)? {
        var v: UInt64 = 0
        var shift: UInt64 = 0
        var j = i
        while j < end {
            let b = data[data.startIndex + j]
            j += 1
            v |= UInt64(b & 0x7F) << shift
            if b & 0x80 == 0 { return (v, j) }
            shift += 7
            if shift >= 64 { return nil }   // >64-bit varint: malformed for our shapes
        }
        return nil   // truncated
    }

    static func skip(_ data: Data, _ i: Int, _ end: Int, _ wireType: Int) -> Int? {
        switch wireType {
        case 0:
            return readVarint(data, i, end).map { $0.1 }
        case 1:
            return i + 8 <= end ? i + 8 : nil
        case 2:
            guard let (len, j) = readVarint(data, i, end), len <= UInt64(Int32.max), j + Int(len) <= end else { return nil }
            return j + Int(len)
        case 5:
            return i + 4 <= end ? i + 4 : nil
        default:
            return nil
        }
    }

    /// First wire-type-0 (varint) value of `field` in `data`; nil when absent/malformed.
    static func varint(_ data: Data, field: Int) -> UInt64? {
        var i = 0
        let end = data.count
        while i < end {
            guard let (kv, next) = readVarint(data, i, end) else { return nil }
            let fieldNo = Int(kv >> 3), wireType = Int(kv & 7)
            i = next
            if fieldNo == field && wireType == 0 {
                guard let (v, _) = readVarint(data, i, end) else { return nil }
                return v
            }
            guard let after = skip(data, i, end, wireType) else { return nil }
            i = after
        }
        return nil
    }

    /// First length-delimited payload of `field` in `data`.
    static func embedded(_ data: Data, field: Int) -> Data? {
        var i = 0
        let end = data.count
        while i < end {
            guard let (kv, next) = readVarint(data, i, end) else { return nil }
            let fieldNo = Int(kv >> 3), wireType = Int(kv & 7)
            i = next
            if fieldNo == field && wireType == 2 {
                guard let (len, j) = readVarint(data, i, end), len <= UInt64(Int32.max), j + Int(len) <= end else { return nil }
                return data.subdata(in: (data.startIndex + j)..<(data.startIndex + j + Int(len)))
            }
            guard let after = skip(data, i, end, wireType) else { return nil }
            i = after
        }
        return nil
    }

    static func text(_ data: Data, field: Int) -> String? {
        embedded(data, field: field).map { String(decoding: $0, as: UTF8.self) }
    }
}

// MARK: - History (persisted daily burn)

/// Per-source daily rollup stored inside a DayRec ("bySource" field, history v2,
/// additive). Bounded: top Config.maxSourcesPerDay sources by tokens, the rest folded
/// into "Other" before anything is written.
struct SourceTotals: Codable {
    var t: Double = 0   // tokens (prompt + completion)
    var s: Double = 0   // spend ($)

    init() {}

    init(t: Double, s: Double) {
        self.t = t
        self.s = s
    }

    // Lenient decode: missing or malformed fields zero out instead of failing the day.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        t = (try? c.decodeIfPresent(Double.self, forKey: .t)) ?? 0
        s = (try? c.decodeIfPresent(Double.self, forKey: .s)) ?? 0
    }

    /// Keep the largest `limit` entries by tokens (decode-time bound; ingest caps at
    /// maxSourcesPerDay + "Other" before anything is written).
    static func capped(_ d: [String: SourceTotals],
                       limit: Int = Config.maxSourcesDecodedPerDay) -> [String: SourceTotals] {
        guard d.count > limit else { return d }
        var out: [String: SourceTotals] = [:]
        for (name, st) in d.sorted(by: { $0.value.t > $1.value.t }).prefix(limit) {
            out[name] = st
        }
        return out
    }
}

struct DayRec: Codable {
    /// One model bucket for a day, persisted as a positional JSON array
    /// ["name", spend, tokens] — compact, and fully decode-lenient (wrong shapes
    /// decode to defaults rather than failing the file).
    struct ModelRec: Codable {
        var name: String
        var spend: Double
        var tokens: Double

        init(name: String, spend: Double, tokens: Double) {
            self.name = name
            self.spend = spend
            self.tokens = tokens
        }

        init(from decoder: Decoder) throws {
            var c = try decoder.unkeyedContainer()
            name = (try? c.decode(String.self)) ?? "unknown"
            spend = (try? c.decode(Double.self)) ?? 0
            tokens = (try? c.decode(Double.self)) ?? 0
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.unkeyedContainer()
            try c.encode(name)
            try c.encode(spend)
            try c.encode(tokens)
        }
    }

    var tokens: Double = 0      // LiteLLM tokens for the day
    var completion: Double = 0
    var spend: Double = 0
    var requests: Double = 0
    var grokTokens: Double = 0  // legacy estimated field, retained on disk for compatibility
    /// Tokens from sources that bypass the proxy (Antigravity): strictly additive with
    /// the server aggregates. Never folded into `tokens`/`spend`/`requests`, so the
    /// server-authoritative daily-refresh overwrites (applyResults, fetchDay) cannot
    /// lose or corrupt it by construction. Every headline surface sums it with
    /// `tokens` (chart, totals, CSV); spend and requests stay proxy-only because
    /// direct calls are not billed through the proxy.
    var localTokens: Double = 0
    var models: [ModelRec] = [] // per-model daily accrual (accrueModels); optional key "models"
    /// Per-source daily rollup (history format v2, additive): present only once this
    /// build has run during that day; nil/absent = no per-source data (old files).
    /// Synthesized encode uses encodeIfPresent, so nil days serialize exactly as v1.
    var bySource: [String: SourceTotals]?
    /// Per-day bySource credit watermark: the max record startTime folded into this
    /// day's per-source rollup (canonical UTC ISO with fractional seconds). `reqs` is
    /// in-memory only, so every relaunch re-ingests the deep-sweep window as
    /// first-seen; records at or before this watermark were already credited in a
    /// previous run and must not fold again. Optional so older files decode unchanged;
    /// nil = nothing credited for this day yet.
    var creditedWatermark: String?

    init() {}

    init(tokens: Double, completion: Double, spend: Double, requests: Double) {
        self.tokens = tokens
        self.completion = completion
        self.spend = spend
        self.requests = requests
    }

    // Lenient decode: fields added in a future version default instead of failing the
    // whole file (synthesized Codable ignores the property defaults when decoding).
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        tokens = try c.decodeIfPresent(Double.self, forKey: .tokens) ?? 0
        completion = try c.decodeIfPresent(Double.self, forKey: .completion) ?? 0
        spend = try c.decodeIfPresent(Double.self, forKey: .spend) ?? 0
        requests = try c.decodeIfPresent(Double.self, forKey: .requests) ?? 0
        grokTokens = try c.decodeIfPresent(Double.self, forKey: .grokTokens) ?? 0
        localTokens = try c.decodeIfPresent(Double.self, forKey: .localTokens) ?? 0
        models = (try? c.decodeIfPresent([ModelRec].self, forKey: .models)) ?? []
        // Per-source map decodes leniently too: a malformed "bySource" value nils out
        // instead of failing the day (mirrors the salvage branch below).
        if let raw = try? c.decodeIfPresent([String: SourceTotals].self, forKey: .bySource) {
            bySource = SourceTotals.capped(raw)
        }
        creditedWatermark = (try? c.decodeIfPresent(String.self, forKey: .creditedWatermark)) ?? nil
    }
}

final class HistoryStore {
    enum Span: String {
        case day = "1 Day"
        case week = "1 Week", month = "1 Month", year = "1 Year", all = "All Time"
        var spanDays: Int {
            switch self {
            case .day: return 1
            case .week: return 7
            case .month: return 30
            case .year: return 365
            case .all: return 0   // bounded by earliest known day
            }
        }
        /// Summary-block cycle order (1 Day → 1 Week → 1 Month → 1 Year → back). A stored
        /// value outside this set (3 Months / All Time from the old range picker) falls
        /// back to 1 Week for the summary.
        static let cycleOrder: [Span] = [.day, .week, .month, .year]
    }

    private(set) var days: [String: DayRec] = [:]
    private(set) var lastFetched: Date?
    private(set) var lastError: String?
    /// Non-nil when the history file was present but unreadable/undecodable at launch:
    /// its bytes were copied to history.corrupt-<stamp>.json and saves hold off until a
    /// successful read (next launch) or a successful history fetch clears it.
    private(set) var lastReadError: String?
    /// Bumped on every days mutation (credit, accrueModels, applyResults, fetchDay,
    /// applyLoaded merge, prune). Memoized firstDay/chart recompute only when
    /// this changes — the chart additionally keys on the UTC day, which anchors its
    /// bucket range — so repeated menu rebuilds over unchanged history are O(1) instead
    /// of a full-dict scan plus DateFormatter round-trips every tick.
    private var daysRevision = 0
    /// Revision value of the last successful on-disk save; save() skips when the
    /// in-memory revision hasn't moved (a no-op poll writes nothing).
    private var lastSavedRevision = -1
    private var firstDayCache: (rev: Int, day: Date?)?
    /// Read-only view of daysRevision for the menu signature gate: unchanged history is
    /// recognized without rescanning the dict.
    var historyRevision: Int { daysRevision }
    private var busy = false
    /// Set once the background decode's days have been merged (synchronously in --once).
    /// While false: fetchIfNeeded()/save() are deferred — fetch must not run against a
    /// partially-loaded store (it would misread `days.isEmpty` and trigger the one-time
    /// full walk), and save() must never write pre-merge days over history.json.
    // Internal (not private) so the QA fixture can re-run the launch merge directly;
    // a single-file program has no other module to leak to.
    var mergeDone = false
    /// True while the background history decode is still merging; the menu shows
    /// "loading…" instead of a misleading "no data yet".
    var loadPending: Bool { !mergeDone }
    private let onceMode = CommandLine.arguments.contains("--once") || CommandLine.arguments.contains("--export-csv")   // QA/export runs never persist
    private var saveTimer: Timer?
    /// Serial queue for the off-main JSON encode + file write in save(); keeps save
    /// ordering while the main queue stays free for menu work.
    private let saveQueue = DispatchQueue(label: "tokenburn.history.save", qos: .utility)
    private var verifyCursor: [Date] = []     // rotating re-verification of stored days
    private var zeroVotes: [String: Int] = [:] // consecutive zero responses per day
    private var firstRunPaged = false   // the one-time full history walk has completed
    private let fileURL: URL
    /// The persisted history file, for the menu's "Open History File" action.
    var historyFileURL: URL { fileURL }
    private let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 60
        c.requestCachePolicy = .reloadIgnoringLocalCacheData  // daily activity must always be fresh
        return URLSession(configuration: c)
    }()

    static let dayKey: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()
    // Display labels follow the user's local calendar (keys stay UTC to match the server's
    // UTC-bucketed daily aggregates — verified consistent; only labels localize).
    static let dayLabel: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone.current
        f.dateFormat = "MMM d"
        return f
    }()

    /// Label a UTC day bucket with the date the user perceives: shifting by +12h labels the
    /// bucket by its local noon (07:00–14:00 local for typical offsets), which reads as the
    /// intuitive local date for both morning and evening traffic.
    static func labelDay(_ d: Date) -> String {
        dayLabel.string(from: d.addingTimeInterval(12 * 3600))
    }

    /// Canonical stamp for DayRec.creditedWatermark: UTC ISO with fractional seconds.
    /// Compared as Dates, never lexicographically — ISO strings of differing fractional
    /// precision do not order correctly as plain strings.
    private static let watermarkFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSSSS'Z'"
        return f
    }()

    private static func watermarkDate(_ stamp: String) -> Date? {
        watermarkFmt.date(from: stamp)
    }

    init(fileURL: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("TokenBurn/history.json")) {
        self.fileURL = fileURL
        if onceMode {
            let decoded = decodeFromDisk()
            applyLoaded(decoded.days, decodeError: decoded.error, readFailed: decoded.readFailed)
            traceMark("history decode complete (sync, --once)")
        } else {
            traceMark("history decode queued (background)")
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let store = self else { return }
                let decoded = store.decodeFromDisk()
                DispatchQueue.main.async {
                    store.applyLoaded(decoded.days, decodeError: decoded.error, readFailed: decoded.readFailed)
                }
            }
        }
    }

    /// Read + decode history.json. Runs off-main on a normal launch; synchronously in
    /// --once. File quarantine (copy of an unreadable file) happens here on the decode
    /// queue — safe because save() is gated on mergeDone, so nothing on main touches
    /// that path until the merge has run. `lastError` is returned and applied on the
    /// main queue so no cross-thread state is written.
    /// `readFailed` distinguishes "file missing" (legit first run) from "file present
    /// but unreadable/undecodable": on the latter the store must not save over the
    /// damaged file until a successful read or a successful history fetch clears it.
    private func decodeFromDisk() -> (days: [String: DayRec], error: String?, readFailed: Bool) {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return ([:], nil, false) }
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch {
            let name = Self.quarantineUnreadable(fileURL) ?? "(quarantine failed)"
            return ([:], "history file unreadable; copied to \(name)", true)
        }
        traceMark("history file read (\(data.count) B)")
        do {
            return (try JSONDecoder().decode([String: DayRec].self, from: data), nil, false)
        } catch {
            // Lenient salvage: keep every day entry that still parses instead of
            // discarding all history over one bad record. Fields zeroed here are
            // self-healing — the next daily refresh overwrites them from the server.
            var salvaged: [String: DayRec] = [:]
            if let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                for (key, value) in raw {
                    guard let f = value as? [String: Any] else { continue }
                    var rec = DayRec()
                    rec.tokens = Self.num(f["tokens"])
                    rec.completion = Self.num(f["completion"])
                    rec.spend = Self.num(f["spend"])
                    rec.requests = Self.num(f["requests"])
                    rec.grokTokens = Self.num(f["grokTokens"])
                    rec.localTokens = Self.num(f["localTokens"])
                    rec.models = Self.modelRecs(f["models"])
                    rec.bySource = SourceTotals.capped(Self.parseBySource(f["bySource"]))
                    rec.creditedWatermark = f["creditedWatermark"] as? String
                    salvaged[key] = rec
                }
            }
            // Quarantine FIRST (copy — the damaged original stays in place until saves
            // are unblocked, and these bytes are the only surviving record of whatever
            // the salvage could not parse).
            let name = Self.quarantineUnreadable(fileURL) ?? "(quarantine failed)"
            if !salvaged.isEmpty {
                return (salvaged, "history file had unreadable entries; salvage-loaded \(salvaged.count) days; copied to \(name)", true)
            }
            return ([:], "history file unreadable; copied to \(name)", true)
        }
    }

    /// Copy a damaged history file to history.corrupt-<stamp>.json — unique, timestamped
    /// name (never clobbers a previous quarantine), 0600 perms, original left in place.
    private static func quarantineUnreadable(_ fileURL: URL) -> String? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = f.string(from: Date())
        let bak = fileURL
            .deletingPathExtension()
            .appendingPathExtension("corrupt-\(stamp)")
            .appendingPathExtension("json")   // history.corrupt-20260101-120000.json
        do {
            try FileManager.default.copyItem(at: fileURL, to: bak)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: bak.path)
            return bak.lastPathComponent
        } catch {
            return nil
        }
    }

    /// Merge disk-loaded days into the live store — main queue only, like every other
    /// `days` writer (fetch paths, fetchDay, credit, accrueModels) and reader
    /// (bar, menu). No lock is needed: the invariant is "one queue, one owner".
    /// Aggregate fields (tokens/completion/spend/requests) mirror applyResults(): bulk
    /// data may only revise upward — a stale disk snapshot must never lower a value a
    /// fetch applied since launch. Additive fields merge by population, which is
    /// disjoint at merge time because fetches are gated on mergeDone:
    ///   - grokTokens: legacy estimates are read from disk and never increased.
    ///   - bySource: file holds pre-launch credits; in-memory holds only post-launch
    ///     credit() deltas -> sum per source.
    ///   - models: only accrueModels writes it, and its first fold is post-merge, so
    ///     whichever side is non-empty is the complete value.
    // Internal (not private) for the same reason as mergeDone above.
    func applyLoaded(_ loadedDays: [String: DayRec], decodeError: String? = nil, readFailed: Bool = false) {
        guard !mergeDone else { return }
        mergeDone = true
        for (key, rec) in loadedDays {
            guard let cur = days[key] else { days[key] = rec; continue }
            var merged = cur
            merged.tokens = max(cur.tokens, rec.tokens)
            merged.completion = max(cur.completion, rec.completion)
            merged.spend = max(cur.spend, rec.spend)
            merged.requests = max(cur.requests, rec.requests)
            // localTokens merges like the aggregates: the disk snapshot can only hold
            // pre-launch folds and nothing writes the field before the merge gate
            // (creditLocal queues instead), so the two sides are never disjoint.
            merged.localTokens = max(cur.localTokens, rec.localTokens)
            merged.grokTokens = rec.grokTokens
            if rec.bySource != nil || cur.bySource != nil {
                var by = rec.bySource ?? [:]
                for (name, st) in cur.bySource ?? [:] {
                    let c = by[name] ?? SourceTotals()
                    by[name] = SourceTotals(t: c.t + st.t, s: c.s + st.s)
                }
                merged.bySource = SourceTotals.capped(by)
            }   // else: both nil — merged keeps cur's (nil)
            // No in-run credit has run yet (mergeDone gates every post-merge writer),
            // so the disk-loaded watermark is the survivor whenever it exists.
            merged.creditedWatermark = cur.creditedWatermark ?? rec.creditedWatermark
            merged.models = cur.models.isEmpty ? rec.models : cur.models
            days[key] = merged
        }
        daysRevision += 1
        if let e = decodeError { lastError = e }
        lastReadError = readFailed ? decodeError : nil
        traceMark("history decode merged (\(loadedDays.count) days)")
        // Drain credits that arrived before the merge (see credit()): each one now
        // meets the real day record, so the watermark gate applies as designed.
        let pending = pendingCredits
        pendingCredits = []
        for p in pending {
            if p.local { creditLocalNow(p.r, p.tokens) }
            else { creditNow(p.r, p.tokens, p.spend, resnapshot: p.resnapshot) }
        }
        fetchIfNeeded()   // launch poll()'s history fetch was deferred until now
    }

    func fetchIfNeeded() {
        guard mergeDone else { return }   // applyLoaded() re-issues it after the merge
        guard Date().timeIntervalSince(lastFetched ?? .distantPast) > Config.historyFetchInterval else { return }
        fetch()
    }

    /// One-time cap for the first-launch walk: rows arrive in ~50-hour chunks (~2-4 days
    /// per page), so 18-35 pages cover the ~70-day server retention (the proxy prunes logs
    /// older than that); 40 leaves headroom for a smaller page size (~55KB each).
    private let maxFirstRunPages = 40

    func fetch() {
        guard !busy, let key = Config.apiKey() else { return }
        busy = true
        let firstRun = days.isEmpty && !firstRunPaged
        fetchHistoryPage(1, key: key) { [weak self] res in
            DispatchQueue.main.async {
                guard let self else { return }
                switch res {
                case .failure(let msg):
                    self.busy = false
                    self.lastError = msg.message
                case .success(let (obj, results, unchanged)):
                    if !unchanged { self.applyResults(results, todayKey: Self.dayKey.string(from: Date())) }
                    self.lastError = nil
                    self.lastReadError = nil   // a good fetch re-establishes the store; saves may resume
                    self.lastFetched = Date()
                    if firstRun {
                        self.firstRunPaged = true   // walk once; later refreshes stay single-page
                        // /user/daily/activity paginates via obj["metadata"] (metadata.total_pages
                        // int, metadata.has_more bool); the top-level total_pages is always null
                        // on this endpoint, so it must not gate the walk. Parse defensively:
                        // metadata absent/odd -> the walk stays on page 1 (bounded, never spins).
                        let meta = obj["metadata"] as? [String: Any] ?? [:]
                        // Harden total_pages parsing: fractional JSON numbers (NSNumber<Double>)
                        // fail an `as? Int`, silently skipping pages 2+; NaN/±inf would trap
                        // Int() — clamp to a finite range.
                        let tpRaw = meta["total_pages"]
                        let tpVal = (tpRaw as? NSNumber)?.doubleValue
                            ?? (tpRaw as? String).flatMap(Double.init) ?? 1
                        let totalPages = max(1, Int(min(max(tpVal.isFinite ? tpVal : 0, 0), 10_000)))
                        let cap = min(totalPages, self.maxFirstRunPages)
                        if cap > 1 { self.walkHistoryPages(2, cap, key: key); return }
                    }
                    self.finishHistoryFetch()
                }
            }
        }
    }

    private func finishHistoryFetch() {
        busy = false
        save()
        backfillGaps()
    }

    /// Sequential one-time walk (page 2...cap) so a fresh install sees its full retention
    /// window instead of only the newest ~2 days (rows arrive in ~50-hour chunks). A failed
    /// page is recorded but the walk continues; the next 5-min cycle self-heals via the
    /// per-day backfill.
    ///
    /// Belt-and-braces loop safety: each page's metadata.has_more (bool) is authoritative,
    /// and a page carrying no rows stops the walk — with has_more false/absent AND no new
    /// rows the walk terminates, and cap alone bounds it if metadata is absent/odd.
    private func walkHistoryPages(_ page: Int, _ cap: Int, key: String) {
        guard page <= cap else { finishHistoryFetch(); return }
        fetchHistoryPage(page, key: key) { [weak self] res in
            DispatchQueue.main.async {
                guard let self else { return }
                var stopWalk = false
                if case .success(let (obj, results, unchanged)) = res {
                    if !unchanged { self.applyResults(results, todayKey: Self.dayKey.string(from: Date())) }
                    let meta = obj["metadata"] as? [String: Any] ?? [:]
                    if let more = meta["has_more"] as? Bool, !more { stopWalk = true }
                    if results.isEmpty { stopWalk = true }
                } else if case .failure(let msg) = res {
                    self.lastError = msg.message   // cleared by the next successful fetch
                }
                if stopWalk { self.finishHistoryFetch(); return }
                self.walkHistoryPages(page + 1, cap, key: key)
            }
        }
    }

    private struct HistoryFailure: Error { let message: String }

    /// Last byte-identical daily-activity response (URL → raw body + prior parse). The
    /// 5-min poller re-fetches the same page all day; when the body is unchanged the
    /// prior parse is reused and the merge is skipped (only one history fetch is ever
    /// in flight — busy() gates the poll, the walk is sequential — so this state is
    /// single-writer on the session completion queue).
    private var lastHistoryBody: (url: String, data: Data, obj: [String: Any], results: [[String: Any]])?

    private func fetchHistoryPage(_ page: Int, key: String,
                                  done: @escaping (Result<(obj: [String: Any], results: [[String: Any]], unchanged: Bool), HistoryFailure>) -> Void) {
        var comps = URLComponents(string: Config.baseURL + "/user/daily/activity")
        comps?.queryItems = [
            URLQueryItem(name: "start_date", value: Self.dayKey.string(from: Date().addingTimeInterval(-800 * 86400))),
            URLQueryItem(name: "end_date", value: Self.dayKey.string(from: Date().addingTimeInterval(86400))),
            URLQueryItem(name: "page", value: String(page)),
        ]
        guard let url = comps?.url else { done(.failure(HistoryFailure(message: "bad history URL"))); return }
        var r = URLRequest(url: url)
        r.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        session.dataTask(with: r) { [weak self] data, resp, err in
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 401 || code == 403 { Config.invalidateKeyCache() }
            guard err == nil, code == 200, let data else {
                done(.failure(HistoryFailure(message: err?.localizedDescription ?? "history HTTP \(code)")))
                return
            }
            // Byte-identical page: skip the re-decode AND the re-merge; the caller still
            // refreshes lastFetched/verification from the cached parse.
            if let last = self?.lastHistoryBody, last.url == url.absoluteString, last.data == data {
                done(.success((last.obj, last.results, unchanged: true)))
                return
            }
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let results = obj["results"] as? [[String: Any]] else {
                done(.failure(HistoryFailure(message: "history HTTP \(code)")))
                return
            }
            self?.lastHistoryBody = (url.absoluteString, data, obj, results)
            done(.success((obj, results, unchanged: false)))
        }.resume()
    }

    private func applyResults(_ results: [[String: Any]], todayKey: String) {
        for res in results {
            guard let ds = res["date"] as? String else { continue }
            let m = res["metrics"] as? [String: Any] ?? [:]
            var rec = self.days[ds] ?? DayRec()
            let inc = DayRec(tokens: Self.num(m["total_tokens"]),
                             completion: Self.num(m["completion_tokens"]),
                             spend: Self.num(m["spend"]),
                             requests: Self.num(m["api_requests"]))
            if ds == todayKey {
                // Today is still filling; the server's running total is authoritative.
                rec.tokens = inc.tokens
                rec.completion = inc.completion
                rec.spend = inc.spend
                rec.requests = inc.requests
                self.days[ds] = rec
                daysRevision += 1
                continue
            }
            // Paged bulk responses can carry partial-window rows for a completed day
            // (QA batch-1: a relaunch overwrote Nov 16 from 777M down to 97M, −$1.48,
            // because a non-zero partial number passed the zero-row guard). For past
            // days the bulk path may only revise upward — late logs arriving legitimately
            // add. Downward revisions land only through the trusted per-day channel
            // (fetchDay, zero-vote protected), which the rotation verify pass runs.
            rec.tokens = max(rec.tokens, inc.tokens)
            rec.completion = max(rec.completion, inc.completion)
            rec.spend = max(rec.spend, inc.spend)
            rec.requests = max(rec.requests, inc.requests)
            self.days[ds] = rec
            daysRevision += 1
        }
    }

    /// Missing days never come back on their own (page 1 only carries the newest days), so
    /// gaps are refetched individually. The scan walks from the earliest stored day over the
    /// server's ~70-day retention (the proxy prunes logs older than that) so a mid-history
    /// hole (crash mid-write, salvage) refills too — not just days after the newest one.
    /// The per-cycle request cap keeps a pass cheap; anything past it self-heals on the
    /// next 5-min cycle.
    private func backfillGaps() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let today = cal.startOfDay(for: Date())
        guard let earliest = firstDay, earliest < today else { return }
        let horizon = max(earliest, cal.date(byAdding: .day, value: -72, to: today)!)
        var fetched = 0
        var d = horizon
        var delay: TimeInterval = 0
        while d < today && fetched < 30 {
            if days[Self.dayKey.string(from: d)] == nil {
                // Pace the catch-up: one request every 500 ms (30 max) instead of 30
                // simultaneous GETs racing the deep sweep on the shared proxy.
                let day = Self.dayKey.string(from: d)
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.fetchDay(day) }
                delay += 0.5
                fetched += 1
            }
            d = cal.date(byAdding: .day, value: 1, to: d)!
        }
        // No gaps left: rotate a verification pass over stored retention days so the
        // server's downward revisions can actually land (fetchDay is the only path
        // that trusts zeros, after 2 consecutive confirmations). 2 days per 5-min cycle
        // ⇒ the whole ~70-day window re-checks roughly every 3 hours, and a spurious
        // zero self-heals.
        if fetched == 0 {
            let stored = days.keys
                .compactMap { Self.dayKey.date(from: $0) }
                .filter { $0 < today && $0 >= horizon }
                .sorted()
            guard !stored.isEmpty else { return }
            if verifyCursor.isEmpty { verifyCursor = stored }
            for date in verifyCursor.prefix(2) {
                fetchDay(Self.dayKey.string(from: date), allowZeroOverwrite: true)
            }
            verifyCursor.removeFirst(min(2, verifyCursor.count))
        }
    }

    private func fetchDay(_ day: String, allowZeroOverwrite: Bool = false) {
        guard let key = Config.apiKey() else { return }
        var comps = URLComponents(string: Config.baseURL + "/user/daily/activity")
        comps?.queryItems = [
            URLQueryItem(name: "start_date", value: day),
            URLQueryItem(name: "end_date", value: day),
        ]
        guard let url = comps?.url else { return }
        var r = URLRequest(url: url)
        r.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        session.dataTask(with: r) { data, resp, err in
            DispatchQueue.main.async {
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                guard err == nil, code == 200, let data,
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let results = obj["results"] as? [[String: Any]] else { return }
                if !results.contains(where: { ($0["date"] as? String) == day }) {
                    // 200 with no row: nothing logged that day. Record a zero day so the
                    // gap scan stops re-requesting it every cycle.
                    if self.days[day] == nil { self.days[day] = DayRec(); self.daysRevision += 1 }
                    self.saveSoon()
                    return
                }
                for res in results {
                    guard let ds = res["date"] as? String, ds == day else { continue }
                    let m = res["metrics"] as? [String: Any] ?? [:]
                    var rec = self.days[ds] ?? DayRec()
                    let inc = DayRec(tokens: Self.num(m["total_tokens"]),
                                     completion: Self.num(m["completion_tokens"]),
                                     spend: Self.num(m["spend"]),
                                     requests: Self.num(m["api_requests"]))
                    let todayKey = Self.dayKey.string(from: Date())
                    var changed = rec.tokens != inc.tokens || rec.completion != inc.completion
                        || rec.spend != inc.spend || rec.requests != inc.requests
                    if rec.tokens > 0, inc.tokens == 0, ds != todayKey {
                        // Per-day queries can't hit page boundaries, so a zero is a real
                        // server answer — but only trust it after 2 consecutive responses.
                        guard allowZeroOverwrite else { continue }
                        let votes = (self.zeroVotes[day] ?? 0) + 1
                        if votes < 2 { self.zeroVotes[day] = votes; continue }
                        self.zeroVotes[day] = 0
                        changed = true
                        // Confirmed server-side zero: drop this day's per-source rollup too,
                        // so by-source parts can never outlive the authoritative total.
                        rec.bySource = nil
                    } else if inc.tokens > 0 {
                        self.zeroVotes[day] = 0
                    }
                    // Identical server answer: leave the day (and the revision) untouched.
                    guard changed else { continue }
                    rec.tokens = inc.tokens
                    rec.completion = inc.completion
                    rec.spend = inc.spend
                    rec.requests = inc.requests
                    self.days[ds] = rec
                    self.daysRevision += 1
                }
                self.saveSoon()
            }
        }.resume()
    }

    private static func num(_ any: Any?) -> Double {
        let v: Double
        if let n = any as? NSNumber { v = n.doubleValue }
        else if let s = any as? String { v = Double(s) ?? 0 }
        else { return 0 }
        return v.isFinite ? v : 0
    }

    /// Salvage-decode the optional "models" entries: [["name", spend, tokens], ...].
    /// Malformed rows are skipped, never fatal (same salvage philosophy as the scalars).
    private static func modelRecs(_ any: Any?) -> [DayRec.ModelRec] {
        guard let rows = any as? [[Any]] else { return [] }
        var out: [DayRec.ModelRec] = []
        for row in rows {
            guard row.count >= 3, let name = row[0] as? String, !name.isEmpty else { continue }
            out.append(DayRec.ModelRec(name: name, spend: num(row[1]), tokens: num(row[2])))
        }
        return out
    }

    /// Cursor for per-model daily accrual. In-memory only: a relaunch resumes at the
    /// current minute (never re-folding pre-relaunch time), so per-model buckets
    /// undercount by the app's downtime instead of double counting.
    private var lastModelFold: Date?

    /// Folds per-model spend/tokens from the live cache into the UTC day buckets using
    /// the same f = overlap/duration spread as every other rate in the app. Runs on the
    /// 60s history timer; spans are folded once each (disjoint [cursor, upto] windows),
    /// ending ≥12s in the past so LiteLLM's ~5s log lag has landed. Rows logged later
    /// than that (deep-sweep stragglers) miss their minute — accepted drift; the day's
    /// authoritative totals remain the server's daily aggregates, and "models" is a
    /// breakdown of them.
    func accrueModels(from litellm: LiteLLMSource, and antigravity: AntigravitySource) {
        guard !onceMode else { return }
        let upto = Date().addingTimeInterval(-(Config.logLag + 7))
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let cursor: Date
        if let l = lastModelFold {
            cursor = l
        } else {
            // First run: anchor at the current minute, but remember it even if this
            // window is too short to fold — otherwise a launch whose tick phase leaves
            // <45s to the fold horizon would re-truncate the cursor every tick and
            // never accrue (the guard below runs before any fold).
            cursor = cal.date(from: cal.dateComponents([.year, .month, .day, .hour, .minute], from: upto)) ?? upto
            lastModelFold = cursor
        }
        guard upto.timeIntervalSince(cursor) >= 45 else { return }
        var segStart = cursor
        var folded = false
        while segStart < upto {
            let dayStart = cal.startOfDay(for: segStart)
            let segEnd = min(cal.date(byAdding: .day, value: 1, to: dayStart) ?? segStart, upto)
            guard segEnd > segStart else { break }
            var groups = litellm.totals(from: segStart, to: segEnd, by: \.model).groups
            // Antigravity never routed through the proxy, so its per-model usage is
            // additive here rather than an overlap with LiteLLM's models.
            for (name, g) in antigravity.totals(from: segStart, to: segEnd).groups2 {
                var cur = groups[name] ?? Totals()
                cur.add(g)
                groups[name] = cur
            }
            if !groups.isEmpty {
                let key = Self.dayKey.string(from: segStart)
                var rec = days[key] ?? DayRec()
                for (name, g) in groups {
                    let label = name.isEmpty ? "unknown" : name
                    if let i = rec.models.firstIndex(where: { $0.name == label }) {
                        rec.models[i].spend += g.spend
                        rec.models[i].tokens += g.tokens
                    } else {
                        rec.models.append(DayRec.ModelRec(name: label, spend: g.spend, tokens: g.tokens))
                    }
                }
                days[key] = rec
                daysRevision += 1
                folded = true
            }
            segStart = segEnd
        }
        lastModelFold = upto
        if folded { saveSoon() }
    }

    /// Buckets one request's tokens+spend into the per-source rollup of its START day
    /// (UTC — matches the server's daily-aggregate bucketing). Called only for unique
    /// request ids (or positive re-snapshot deltas) via LiteLLMSource.onCredit, so the
    /// day's `tokens` (aggregate, authoritative) and `bySource` (per-request, additive)
    /// never double count: bySource ⊆ tokens, and the residual shows as "other".
    /// Coverage is intentionally partial: only traffic the app saw while running is
    /// attributed; hours before launch (or logs aged out of the 1h window) stay in
    /// "other" — past days cannot be reconstructed retroactively.
    ///
    /// `resnapshot` marks the richer-re-snapshot delta path: the row is already tracked
    /// in the live cache and only its growth is credited, so it can never double count
    /// and always passes. First-seen folds are gated on the day's credit watermark:
    /// a relaunch re-ingests the deep-sweep window as first-seen, and records at or
    /// before the watermark were folded in a previous run. Every fold advances the
    /// watermark to the record's startTime (never lowers it), so the same row cannot
    /// re-credit across a relaunch.
    /// Credits queued before the launch decode merged (see credit()); the decode takes
    /// well under a second, so the queue only ever holds the first polls' entries.
    /// `local` routes the entry to the non-proxy credit path (creditLocal()).
    private var pendingCredits: [(r: Req, tokens: Double, spend: Double, resnapshot: Bool, local: Bool)] = []

    func credit(_ r: Req, _ tokens: Double, _ spend: Double, resnapshot: Bool = false) {
        guard mergeDone else {
            // A poll can complete before the background decode merges history.json:
            // `days` is still empty, so crediting now would sum the same rows into the
            // on-disk bySource at merge time (applyLoaded adds the two sides) and yank
            // the watermark backward, re-crediting older rows later. Queue instead —
            // applyLoaded() drains this after the merge, where the watermark gate
            // decides what this run may still credit.
            pendingCredits.append((r, tokens, spend, resnapshot, false))
            return
        }
        creditNow(r, tokens, spend, resnapshot: resnapshot)
    }

    /// Non-proxy credit path (Antigravity): folds tokens into the day's bySource
    /// rollup AND the additive `localTokens` field, but never consults or advances
    /// the day's `creditedWatermark` — that mark belongs to the proxy stream (LiteLLM
    /// rows are first-seen-gated by it), so it must not block or be moved by local
    /// credits. AntigravitySource's own per-DB step-idx watermark (persisted once per
    /// scan batch, in antigravity-seen.json) is that stream's dedup mechanism instead.
    /// Accepted: a crash between an onCredit fold and its batch's persistWatermark()
    /// re-credits that scan's steps on the next launch (duplicate bySource/localTokens
    /// for at most one batch) — losing history once is worse than double-counting it
    /// once. spend is 0 on this path: direct calls are not billed through the proxy.
    func creditLocal(_ r: Req, _ tokens: Double) {
        guard mergeDone else {
            pendingCredits.append((r, tokens, 0, false, true))
            return
        }
        creditLocalNow(r, tokens)
    }

    /// Shared bySource fold for both credit paths: length-capped label, additive
    /// SourceTotals, top-8 cap re-applied.
    private func foldSource(_ r: Req, _ tokens: Double, _ spend: Double, into rec: inout DayRec) {
        var by = rec.bySource ?? [:]
        let name = String(r.source.prefix(Config.maxSourceLabelChars))
        let cur = by[name] ?? SourceTotals()
        by[name] = SourceTotals(t: cur.t + max(tokens, 0), s: cur.s + max(spend, 0))
        rec.bySource = Self.capBySource(by)
    }

    private func creditNow(_ r: Req, _ tokens: Double, _ spend: Double, resnapshot: Bool) {
        guard tokens.isFinite, spend.isFinite, tokens > 0 || spend > 0 else { return }
        let key = Self.dayKey.string(from: r.start)
        var rec = days[key] ?? DayRec()
        if let mark = rec.creditedWatermark.flatMap(Self.watermarkDate), r.start <= mark, !resnapshot {
            return   // already credited in a previous run
        }
        foldSource(r, tokens, spend, into: &rec)
        if let mark = rec.creditedWatermark.flatMap(Self.watermarkDate), mark > r.start {
            // keep the later watermark; this fold must not lower it
        } else {
            rec.creditedWatermark = Self.watermarkFmt.string(from: r.start)
        }
        days[key] = rec
        daysRevision += 1
        saveSoon()
    }

    private func creditLocalNow(_ r: Req, _ tokens: Double) {
        guard tokens.isFinite, tokens > 0 else { return }
        let key = Self.dayKey.string(from: r.start)
        var rec = days[key] ?? DayRec()
        foldSource(r, tokens, 0, into: &rec)
        rec.localTokens += max(tokens, 0)
        days[key] = rec
        daysRevision += 1
        saveSoon()
    }

    /// Folds the smallest sources into "Other" so a stored day never carries more than
    /// maxSourcesPerDay named entries. Sum-preserving: folded tokens/spend move into
    /// Other, never drop. A source that later re-enters the top-8 restarts its own
    /// bucket (its earlier tokens stay in Other) — parts still sum to the same total.
    private static func capBySource(_ by: [String: SourceTotals]) -> [String: SourceTotals] {
        guard by.count > Config.maxSourcesPerDay else { return by }
        var other = by["Other"] ?? SourceTotals()
        let named = by.filter { $0.key != "Other" }.sorted { $0.value.t > $1.value.t }
        var out: [String: SourceTotals] = [:]
        for (i, entry) in named.enumerated() {
            if i < Config.maxSourcesPerDay { out[entry.key] = entry.value }
            else { other.t += entry.value.t; other.s += entry.value.s }
        }
        if other.t > 0 || other.s > 0 { out["Other"] = other }
        return out
    }

    /// Lenient parse of a raw "bySource" map (salvage path): {name: {t, s}}; malformed
    /// entries are skipped; names are length-capped; output is count-capped.
    static func parseBySource(_ any: Any?) -> [String: SourceTotals] {
        guard let d = any as? [String: Any] else { return [:] }
        var out: [String: SourceTotals] = [:]
        for (name, v) in d {
            guard let e = v as? [String: Any] else { continue }
            let t = Self.num(e["t"]), s = Self.num(e["s"])
            guard t != 0 || s != 0 else { continue }
            out[String(name.prefix(Config.maxSourceLabelChars))] = SourceTotals(t: t, s: s)
        }
        return SourceTotals.capped(out)
    }

    struct SourceLine {
        let name: String
        let tokens: Double
        let spend: Double
    }

    /// Top-5 per-source lines for a span, plus a single "other" line combining the
    /// stored "Other" fold and the unattributed residual (tokens the aggregates count
    /// but this app never saw logged). Never returns more than 6 lines.
    func sourceLines(_ r: Span) -> [SourceLine] {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let today = cal.startOfDay(for: Date())
        guard let earliest = firstDay else { return [] }
        let end = r == .all ? max(today, days.keys.compactMap { Self.dayKey.date(from: $0) }.max() ?? today) : today
        let first = r == .all ? earliest : cal.date(byAdding: .day, value: -(r.spanDays - 1), to: end)!
        var named: [String: SourceTotals] = [:]
        var totalTokens = 0.0, totalSpend = 0.0
        for (key, rec) in days {
            guard let d = Self.dayKey.date(from: key) else { continue }
            guard d >= first, d <= end else { continue }
            totalTokens += rec.tokens + rec.localTokens
            totalSpend += rec.spend
            guard let by = rec.bySource else { continue }
            for (name, st) in by {
                let cur = named[name] ?? SourceTotals()
                named[name] = SourceTotals(t: cur.t + st.t, s: cur.s + st.s)
            }
        }
        guard !named.isEmpty else { return [] }
        let attributedTok = named.values.reduce(0) { $0 + $1.t }
        let attributedSpend = named.values.reduce(0) { $0 + $1.s }
        var lines = named.filter { $0.key != "Other" }.sorted { $0.value.t > $1.value.t }.prefix(5)
            .map { SourceLine(name: $0.key, tokens: $0.value.t, spend: $0.value.s) }
        let otherTok = max(totalTokens - attributedTok, 0) + (named["Other"]?.t ?? 0)
        let otherSpend = max(totalSpend - attributedSpend, 0) + (named["Other"]?.s ?? 0)
        if otherTok > 0 || otherSpend > 0 {
            lines.append(SourceLine(name: "other", tokens: otherTok, spend: otherSpend))
        }
        return lines
    }

    /// One aggregated model bucket for a span: the day-level accruals in DayRec.models
    /// summed across the span's UTC day window. The legacy grokTokens estimate is not
    /// part of models, so it can never leak into these totals.
    struct ModelTotal: Equatable {
        var name: String
        var tokens: Double
        var spend: Double
    }

    /// Per-model totals across the span's UTC day window, sorted by tokens descending
    /// with a spend tie-breaker, capped at `limit`. The single top-models calculation
    /// shared by the menu's Top Models block (limit 5) and the dashboard's per-range
    /// model rollup (limit .max, which ranks nothing differently).
    func topModels(_ r: Span, limit: Int = 5) -> [ModelTotal] {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let end = cal.startOfDay(for: Date())
        let first = cal.date(byAdding: .day, value: -(r.spanDays - 1), to: end) ?? end
        var byModel: [String: (tokens: Double, spend: Double)] = [:]
        var day = first
        while day <= end {
            if let rec = days[Self.dayKey.string(from: day)] {
                for m in rec.models {
                    var agg = byModel[m.name] ?? (0, 0)
                    agg.tokens += m.tokens
                    agg.spend += m.spend
                    byModel[m.name] = agg
                }
            }
            guard let next = cal.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
        }
        let totals = byModel.map { ModelTotal(name: $0.key, tokens: $0.value.tokens, spend: $0.value.spend) }
            .sorted { a, b in
                if a.tokens != b.tokens { return a.tokens > b.tokens }
                return a.spend > b.spend
            }
        return Array(totals.prefix(limit))
    }

    private func saveSoon() {
        // Schedule once so continuous updates cannot starve the save.
        guard !onceMode, saveTimer == nil else { return }
        let t = Timer.scheduledTimer(withTimeInterval: 5, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.saveTimer = nil
            self.save()
        }
        RunLoop.main.add(t, forMode: .common)   // also fires while the menu is held open
        saveTimer = t
    }

    /// Zero-information days (no tokens, no spend) past this age are dead weight:
    /// gap-markers and pre-first-traffic days. Drop them; non-zero history stays forever
    /// (~150 B/day — a decade is well under 1 MB).
    private func pruneOldZeroDays() {
        let cutoff = Date().addingTimeInterval(-40 * 86400)
        let before = days.count
        days = days.filter { key, rec in
            if rec.tokens != 0 || rec.grokTokens != 0 || rec.spend != 0 || rec.requests != 0 || rec.localTokens != 0 || !rec.models.isEmpty { return true }
            if let by = rec.bySource, !by.isEmpty { return true }   // per-source data implies real traffic even if aggregates lagged
            guard let d = Self.dayKey.date(from: key) else { return false }
            return d >= cutoff
        }
        if days.count != before { daysRevision += 1 }
    }

    /// Shared save primitive: encode + atomic write + 0600 perms. Returns the error
    /// text, or nil on success. Both sync and async save paths use this.
    private static func writePayload(_ payload: [String: DayRec], to fileURL: URL) -> String? {
        do {
            let data = try JSONEncoder().encode(payload)
            try data.write(to: fileURL, options: [.atomic])   // temp+rename: no torn file on crash
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            return nil
        } catch {
            return "history save failed: \(error.localizedDescription)"
        }
    }

    func save(synchronous: Bool = false) {
        guard !onceMode else { return }   // --once must not race the live app's history.json
        guard mergeDone else { saveSoon(); return }   // re-scheduled; merge completes in ms
        // A failed read holds saves off: the unreadable/undecodable file must not be
        // overwritten until a successful read (next launch) or a successful history
        // fetch re-establishes the in-memory store (its bytes survive in the quarantine).
        guard lastReadError == nil else { return }
        pruneOldZeroDays()
        // Skip no-op saves: a fetch that found nothing new leaves the revision (and the
        // file) untouched, so the next poll doesn't rewrite identical bytes.
        guard daysRevision != lastSavedRevision else { return }
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Persist at most the day's top-8 models by spend (the on-disk cap; the
        // in-memory accumulator keeps everything so intra-day merges stay additive).
        var payload = days
        for (key, rec) in payload where rec.models.count > 8 {
            payload[key]?.models = Array(rec.models.sorted { $0.spend > $1.spend }.prefix(8))
        }
        if synchronous {
            if let err = Self.writePayload(payload, to: fileURL) { lastError = err }
            else { lastSavedRevision = daysRevision }
            return
        }
        // Encode + write off main on a dedicated serial queue: saves stay ordered, the
        // payload snapshot is taken on main, and only the error report hops back.
        let rev = daysRevision
        saveQueue.async { [weak self, fileURL] in
            let err = Self.writePayload(payload, to: fileURL)
            DispatchQueue.main.async { [weak self] in
                guard let err else { self?.lastSavedRevision = rev; return }
                self?.lastError = err
            }
        }
    }

    var totalTokens: Double { days.values.reduce(0) { $0 + $1.tokens + $1.localTokens } }
    var totalSpend: Double { days.values.reduce(0) { $0 + $1.spend } }
    /// Memoized earliest stored day — a pure function of the days dict, so the cache
    /// holds until the revision counter changes. Every menu rebuild (chart, sourceLines,
    /// the History scope line) and backfillGaps call used to re-scan all keys and
    /// re-parse each with a DateFormatter (~1 ms per year of history).
    var firstDay: Date? {
        if let c = firstDayCache, c.rev == daysRevision { return c.day }
        let day = days.keys.compactMap { Self.dayKey.date(from: $0) }.min()
        firstDayCache = (daysRevision, day)
        return day
    }

    struct Chart {
        var bars = ""
        var summary = ""
        var peak = ""
        var caption = ""     // "min X · avg Y · max Z /day" under the bars
        var peakIdx = -1     // index of the peak cell in `bars` (-1 = none)
        // Range totals, so the condensed top-level History row and the live updater
        // can quote the picker's range without recomputing the bucket math.
        var rangeTok = 0.0
        var rangeSpend = 0.0
        var rangeReqs = 0.0
    }

    /// Memoized chart. The bucket range anchors to the current UTC day, so the cache
    /// also keys on the UTC day index: a midnight rollover invalidates the memo even
    /// when no day data changed. Output identical to the always-recompute version.
    private var chartCache: [Span: (rev: Int, day: Int, chart: Chart)] = [:]
    func chart(_ r: Span) -> Chart {
        let utcDay = Int(Date().timeIntervalSince1970 / 86400)
        if let c = chartCache[r], c.rev == daysRevision, c.day == utcDay { return c.chart }
        let chart = computeChart(r)
        chartCache[r] = (daysRevision, utcDay, chart)
        return chart
    }

    private func computeChart(_ r: Span) -> Chart {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let today = cal.startOfDay(for: Date())
        // The menu header already shows "no data yet" when days is empty; an empty Chart
        // avoids printing a second, near-duplicate line on first launch.
        guard let earliest = firstDay else { return Chart() }
        // `.all` covers every stored day even under clock skew (future-dated buckets);
        // fixed spans anchor to today as before.
        let end = r == .all ? max(today, days.keys.compactMap { Self.dayKey.date(from: $0) }.max() ?? today) : today
        let first = r == .all ? earliest : cal.date(byAdding: .day, value: -(r.spanDays - 1), to: end)!
        var span = (cal.dateComponents([.day], from: first, to: end).day ?? 0) + 1
        if span < 1 { span = 1 }
        // Equal-width buckets via integer division: for span ≤ 30 each day is its own
        // bucket; above that widths differ by ≤ 1 day.
        let count = min(30, max(1, span))
        var tok = [Double](repeating: 0, count: count)
        var spent = [Double](repeating: 0, count: count)
        var reqs = [Double](repeating: 0, count: count)
        for (key, rec) in days {
            guard let d = Self.dayKey.date(from: key) else { continue }
            let off = cal.dateComponents([.day], from: first, to: d).day ?? -1
            guard off >= 0, off < span else { continue }
            let idx = min(off * count / span, count - 1)
            tok[idx] += rec.tokens + rec.localTokens
            spent[idx] += rec.spend
            reqs[idx] += rec.requests
        }
        let maxV = tok.max() ?? 0
        let levels = Array("▁▂▃▄▅▆▇█")
        let bars = tok.map { v -> String in
            guard maxV > 0, v > 0 else { return "·" }
            let lvl = min(8, max(1, Int((v / maxV * 8).rounded())))
            return String(levels[lvl - 1])
        }.joined()
        let rangeTok = tok.reduce(0, +)
        let rangeSpend = spent.reduce(0, +)
        // Caption: per-day min/avg/max across the range. Buckets wider than one day
        // (3 Months/1 Year/All) are divided by their exact day-width (same ceil math as
        // the peak label), so "/day" stays truthful on coarse buckets. Gaps count as 0.
        var caption = "min \(fmt(0.0)) · avg \(fmt(rangeTok / Double(span))) · max \(fmt(0.0)) /day"
        do {
            var lo = Double.greatestFiniteMagnitude, hi = 0.0
            for i in 0..<count {
                let s = (i * span + count - 1) / count
                let e = min(((i + 1) * span + count - 1) / count - 1, span - 1)
                let w = Double(max(1, e - s + 1))
                let d = tok[i] / w
                lo = min(lo, d)
                hi = max(hi, d)
            }
            caption = "min \(fmt(lo)) · avg \(fmt(rangeTok / Double(span))) · max \(fmt(hi)) /day"
        }
        // Range end uses the same +12h bucket-label convention, so a peak on the active
        // (in-progress) UTC day can never display a date after the range end.
        let endLabel = Self.labelDay(cal.date(byAdding: .day, value: span - 1, to: first) ?? today)
        var summary = "\(Self.labelDay(first)) → \(endLabel) · \(bigFmt(rangeTok)) tok"
        if rangeSpend > 0 { summary += " · " + money(rangeSpend) }
        var peak = ""
        var peakIdx = -1
        if maxV > 0, let maxIdx = tok.firstIndex(of: maxV) {
            let s = (maxIdx * span + count - 1) / count                        // first day of bucket (ceil)
            let e = min(((maxIdx + 1) * span + count - 1) / count - 1, span - 1)
            let fromD = cal.date(byAdding: .day, value: s, to: first) ?? first
            let toD = cal.date(byAdding: .day, value: e, to: first) ?? fromD
            let range = s == e ? Self.labelDay(fromD)
                               : "\(Self.labelDay(fromD))–\(Self.labelDay(toD))"
            peak = "Peak: \(range) · \(bigFmt(maxV)) tok"
            peakIdx = maxIdx
        }
        return Chart(bars: bars, summary: summary, peak: peak, caption: caption, peakIdx: peakIdx,
                     rangeTok: rangeTok, rangeSpend: rangeSpend, rangeReqs: reqs.reduce(0, +))
    }

    // MARK: - CSV export (L6/L20)

    /// All-time daily history as CSV text, for `--export-csv <path>` and the
    /// "Export CSV…" menu item. UTF-8 with a leading BOM (so Excel auto-detects
    /// UTF-8), RFC-4180 escaping (csvField), CRLF row endings. The first two lines
    /// are "#" comment rows documenting the dynamic column set: fixed daily
    /// aggregates first (date, tokens, completion, spend, requests), then a
    /// local_tokens column ONLY when at least one day holds non-proxy usage
    /// (additive with `tokens`: sum the two for the day's total tokens), then one
    /// "<model> spend" column per distinct model ONLY when at least one day has
    /// per-model data (union of names, capped at the top 8 by all-time spend, then
    /// sorted by name for stable column order). The data model has no per-day
    /// cached/uncached split, so no such columns exist. Rows are ordered
    /// oldest → newest (keys are yyyy-MM-dd, so lexical sort is chronological).
    /// Reads only; writes nothing.
    func csvDocument() -> String {
        var modelSpend: [String: Double] = [:]
        for rec in days.values {
            for m in rec.models { modelSpend[m.name, default: 0] += m.spend }
        }
        let modelCols = modelSpend.isEmpty ? [String]() :
            Array(modelSpend.sorted { $0.value > $1.value }.prefix(8).map(\.key).sorted())
        let hasLocal = days.values.contains { $0.localTokens > 0 }
        var header = "date,tokens,completion,spend,requests" + (hasLocal ? ",local_tokens" : "")
        for m in modelCols { header += "," + csvField(m + " spend") }
        var lines = [
            "# TokenBurn daily history CSV. UTF-8 with BOM; RFC-4180 quoting; one row per UTC day, oldest first.",
            "# Columns: " + header
                + (hasLocal ? " (local_tokens holds non-proxy usage; add it to tokens for the day's total)" : "")
                + (modelCols.isEmpty ? "" : " (per-model columns appear only when this history has per-model data)"),
        ]
        lines.append(header)
        for key in days.keys.sorted() {
            guard let rec = days[key] else { continue }
            var row = [key,
                       String(format: "%.1f", rec.tokens),
                       String(format: "%.1f", rec.completion),
                       String(format: "%.6f", rec.spend),
                       String(format: "%.0f", rec.requests)]
            if hasLocal { row.append(String(format: "%.1f", rec.localTokens)) }
            if !modelCols.isEmpty {
                var byModel: [String: Double] = [:]
                for m in rec.models { byModel[m.name, default: 0] += m.spend }
                for m in modelCols { row.append(byModel[m].map { String(format: "%.6f", $0) } ?? "") }
            }
            lines.append(row.map(csvField).joined(separator: ","))
        }
        return "\u{FEFF}" + lines.joined(separator: "\r\n") + "\r\n"
    }
}

// MARK: - Burn-spike local notifications (L5)

/// UNUserNotificationCenter plumbing for burn-spike alerts. Empirical constraints
/// (verified on macOS 27 for this ad-hoc-signed LSUIElement app):
/// - Authorization is keyed to the CFBundleIdentifier; the app must be
///   LaunchServices-registered or requestAuthorization fails instantly (Code=1). The
///   --once diagnostic runs the bare binary, so every notification call is skipped there.
/// - The authorization prompt is a ONE-SHOT window (~46s); once dismissed it is never
///   re-prompted. Recovery is manual: System Settings > Notifications (the deep-link
///   menu item went away with the menu condensing).
/// - While a prompt is pending, getNotificationSettings reports .denied — that is not
///   treated as final; `denied` is only set after the request handler completes.
final class SpikeNotifier: NSObject, UNUserNotificationCenterDelegate {
    /// --once QA runs execute the inner binary directly (never registered with
    /// LaunchServices), so notifications are fully disabled there (same guard as
    /// HistoryStore.onceMode).
    private let onceMode = CommandLine.arguments.contains("--once")

    /// Granted for real (authorized/provisional/ephemeral). Stays false while a prompt
    /// is pending, so nothing posts until the user has answered.
    private(set) var authorized = false
    /// Final denial (prompt answered No, or missed/dismissed). NOT set while a prompt
    /// is still pending; alerts resume once the user re-enables TokenBurn in System
    /// Settings (checked once a minute by refreshAuthorizationIfDenied).
    private(set) var denied = false
    private var askedOnce = false
    private var spikeStreak = 0
    private var lastSpike: Date?
    private var lastAuthCheck: Date?

    /// Call once during launch. Sets the delegate before the app finishes launching so
    /// cold-launch clicks deliver didReceive; does NOT prompt (that happens on the first
    /// successful poll, so a dead setup never triggers the one-shot window).
    func setup() {
        guard !onceMode else { return }
        UNUserNotificationCenter.current().delegate = self
    }

    /// Called each tick while a poll has succeeded. Prompts when the status is still
    /// .notDetermined; otherwise just syncs the granted/denied flags. Idempotent.
    func requestIfNeeded() {
        guard !onceMode, !askedOnce else { return }
        askedOnce = true
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { [weak self] s in
            DispatchQueue.main.async {
                guard let self else { return }
                switch s.authorizationStatus {
                case .authorized, .provisional:
                    self.authorized = true
                case .notDetermined:
                    // One-shot prompt. (.provisional would auto-grant silently but
                    // delivers to Notification Center only — no banner, no sound. The
                    // full [.alert, .sound] set is the useful mode; the recovery menu
                    // item covers a decline.)
                    center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
                        DispatchQueue.main.async {
                            self.authorized = granted
                            self.denied = !granted
                        }
                    }
                default:
                    self.denied = true
                }
            }
        }
    }

    /// While denied, re-check once a minute (cheap): if the user enables TokenBurn in
    /// System Settings, alerts resume without a relaunch.
    func refreshAuthorizationIfDenied(now: Date) {
        guard !onceMode, denied else { return }
        if let t = lastAuthCheck, now.timeIntervalSince(t) <= 60 { return }
        lastAuthCheck = now
        UNUserNotificationCenter.current().getNotificationSettings { [weak self] s in
            DispatchQueue.main.async {
                guard let self else { return }
                let granted = s.authorizationStatus == .authorized
                    || s.authorizationStatus == .provisional
                self.authorized = granted
                self.denied = !granted
            }
        }
    }

    /// Called each 1s tick from refresh() with the live burn + trailing 5-min average.
    /// Maintains the 2-tick sustain and the 30-min cool-down; mutates state on main only.
    func spikeTick(burn: Double, fiveBurn: Double, perHour: Double, warmup: Bool, offline: Bool) {
        guard !onceMode else { return }
        // Menu toggle (default ON).
        guard UserDefaults.standard.object(forKey: Config.spikeAlertsKey) == nil
                || UserDefaults.standard.bool(forKey: Config.spikeAlertsKey) else {
            spikeStreak = 0
            return
        }
        // Skip reconnect noise and the launch/wake warmup.
        guard authorized, !warmup, !offline, burn.isFinite, fiveBurn.isFinite else {
            spikeStreak = 0
            return
        }
        let isSpike = burn > Config.spikeFloorTokPerSec
            && burn > fiveBurn * Config.spikeMultiplier
        guard isSpike else {
            spikeStreak = 0
            return
        }
        spikeStreak += 1
        guard spikeStreak >= Config.spikeTicks else { return }
        spikeStreak = 0
        let now = Date()
        if let last = lastSpike, now.timeIntervalSince(last) < Config.spikeCooldown { return }
        lastSpike = now
        post(burn: burn, perHour: perHour)
    }

    private func post(burn: Double, perHour: Double) {
        let content = UNMutableNotificationContent()
        content.title = "Token burn spike"
        content.body = "\(fmt(burn)) tok/s uncached — ~\(money(perHour))/hr"
        content.sound = .default
        let req = UNNotificationRequest(identifier: "burn-spike", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req) { err in
            if let err { NSLog("TokenBurn spike notification failed: \(err)") }
        }
    }

    // Banners appear even while the app is active; without willPresent the system
    // swallows the presentation for foreground apps.
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    // A click on the notification (default action) opens the TokenBurn menu: activate
    // the app, then synthesize a click on the status item (verified working).
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            (NSApp.delegate as? AppDelegate)?.showMenuFromNotification()
        }
        completionHandler()
    }
}

// MARK: - Keep-open menu views

/// The tokens-burned summary line + period sparkline, drawn by one custom view set as
/// an NSMenuItem.view. A view item's mouseDown never triggers the menu's auto-dismiss
/// (the standard keep-open pattern), so cycling the period — the menu's primary
/// interaction — cannot close the menu. Content is fed by the AppDelegate on menu
/// open, on every 1s tick, and after each cycle click.
final class SummaryBlockView: NSView {
    var onCycle: (() -> Void)?
    /// The exact attributed rows the view draws. Exposed for QA: the muted label run and
    /// the systemOrange value run on the summary line, the amber-peak tint on the bars,
    /// and the muted period-detail line under the bars.
    private(set) var summaryAttr = NSAttributedString()
    private(set) var barsAttr = NSAttributedString()
    private(set) var detailAttr = NSAttributedString()

    private static let side: CGFloat = 10
    private static let pad: CGFloat = 5
    private static let gap: CGFloat = 2

    override var isFlipped: Bool { true }

    /// Refresh the drawn content. The frame only ever grows within one open session:
    /// the menu does not reflow while visible, so growing text must not be clipped by
    /// a stale (smaller) frame. A nil (or empty) detail renders no third line.
    func configure(summary: NSAttributedString, bars: NSAttributedString, detail: NSAttributedString? = nil) {
        let detail = detail ?? NSAttributedString()
        if summary.isEqual(summaryAttr) && bars.isEqual(barsAttr) && detail.isEqual(detailAttr) { return }
        summaryAttr = summary
        barsAttr = bars
        detailAttr = detail
        let width = max(summary.size().width, max(bars.size().width, detail.size().width)) + 2 * Self.side
        let height = Self.pad + ceil(summary.size().height) + Self.gap + ceil(bars.size().height)
                    + (detail.length > 0 ? Self.gap + ceil(detail.size().height) : 0) + Self.pad
        if frame.size.width < width || frame.size.height < height {
            frame.size = NSSize(width: max(frame.size.width, width), height: max(frame.size.height, height))
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        summaryAttr.draw(at: NSPoint(x: Self.side, y: Self.pad))
        let barsY = Self.pad + ceil(summaryAttr.size().height) + Self.gap
        barsAttr.draw(at: NSPoint(x: Self.side, y: barsY))
        if detailAttr.length > 0 {
            detailAttr.draw(at: NSPoint(x: Self.side, y: barsY + ceil(barsAttr.size().height) + Self.gap))
        }
    }

    override func mouseDown(with event: NSEvent) {
        onCycle?()
    }

    // VoiceOver: the block reads as one static text element carrying the full summary
    // ("Tokens burned · 1 Week: 13.42B tok" plus the period details), not a pair of
    // shape glyphs.
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
    override func accessibilityLabel() -> String? { "Tokens burned" }
    override func accessibilityValue() -> Any? {
        detailAttr.length > 0 ? summaryAttr.string + " " + detailAttr.string : summaryAttr.string
    }
}

/// The Refresh Now row as a custom view: the click routes to the same refresh path as
/// the retained ⌘R key equivalent, without the menu's auto-dismiss, and the row
/// briefly shows a "refreshing…" state as acknowledgment.
final class RefreshRowView: NSView {
    var onRefresh: (() -> Void)?
    private(set) var refreshing = false
    private(set) var normalAttr = NSAttributedString()
    private(set) var refreshingAttr = NSAttributedString()

    private static let side: CGFloat = 10
    private static let pad: CGFloat = 4

    override var isFlipped: Bool { true }

    func configure(normal: NSAttributedString, refreshing: NSAttributedString) {
        normalAttr = normal
        refreshingAttr = refreshing
        let width = max(normal.size().width, refreshing.size().width) + 2 * Self.side
        let height = Self.pad + ceil(max(normal.size().height, refreshing.size().height)) + Self.pad
        if frame.size.width < width || frame.size.height < height {
            frame.size = NSSize(width: max(frame.size.width, width), height: max(frame.size.height, height))
        }
        needsDisplay = true
    }

    /// Brief visual acknowledgment of a refresh click; the status row updates in place
    /// on the next tick as well. Reverts after ~1s even if no tick follows.
    func flashRefreshing() {
        refreshing = true
        needsDisplay = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
            self?.refreshing = false
            self?.needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        refreshing ? refreshingAttr.draw(at: NSPoint(x: Self.side, y: Self.pad))
                   : normalAttr.draw(at: NSPoint(x: Self.side, y: Self.pad))
    }

    override func mouseDown(with event: NSEvent) {
        onRefresh?()
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityLabel() -> String? { refreshing ? "Refreshing" : "Refresh Now" }
}

/// The Top 5 most-used models for the summary period, drawn by one custom view set as
/// an NSMenuItem.view right above the actions separator. Like the summary block, a view
/// item's mouseDown never triggers the menu's auto-dismiss, and content is fed in place
/// by the AppDelegate (menu open, 1s tick, cycle click) — the menu's item structure
/// never changes while open, so cycling between periods with 2 vs 5 models cannot
/// add/remove rows. With no model usage in the period the view collapses to zero
/// height, so the menu carries no empty row.
final class TopModelsView: NSView {
    /// The exact attributed rows the view draws. Exposed for QA: the muted "Top models"
    /// header run and the monospaced per-model rows.
    private(set) var headerAttr = NSAttributedString()
    private(set) var rowAttrs: [NSAttributedString] = []

    private static let side: CGFloat = 10
    private static let pad: CGFloat = 4
    private static let gap: CGFloat = 2

    override var isFlipped: Bool { true }

    /// Refresh the drawn content. The frame only ever grows within one open session
    /// (the menu does not reflow while visible — same constraint as SummaryBlockView),
    /// so a period cycling into fewer rows leaves the extra height blank until the
    /// next open. A nil header with no rows hides the view (zero height on first build).
    func configure(header: NSAttributedString?, rows: [NSAttributedString]) {
        let header = header ?? NSAttributedString()
        let same = header.isEqual(headerAttr) && rows.elementsEqual(rowAttrs) { $0.isEqual($1) }
        headerAttr = header
        rowAttrs = rows
        isHidden = header.length == 0 && rows.isEmpty
        guard !same else { return }
        if !isHidden {
            let width = max(headerAttr.size().width, rows.map { $0.size().width }.max() ?? 0) + 2 * Self.side
            let height = Self.pad + ceil(headerAttr.size().height) + Self.gap
                        + rows.reduce(0) { $0 + ceil($1.size().height) }
                        + CGFloat(max(0, rows.count - 1)) * Self.gap + Self.pad
            if frame.size.width < width || frame.size.height < height {
                frame.size = NSSize(width: max(frame.size.width, width), height: max(frame.size.height, height))
            }
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        var y = Self.pad
        if headerAttr.length > 0 {
            headerAttr.draw(at: NSPoint(x: Self.side, y: y))
            y += ceil(headerAttr.size().height) + Self.gap
        }
        for row in rowAttrs {
            row.draw(at: NSPoint(x: Self.side, y: y))
            y += ceil(row.size().height) + Self.gap
        }
    }

    // VoiceOver: the block reads as one static text element listing the period's most
    // used models, not a set of loose rows.
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
    override func accessibilityLabel() -> String? { "Top models" }
    override func accessibilityValue() -> Any? {
        rowAttrs.map { $0.string }.joined(separator: "\n")
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    struct RateWindow {
        let now: Date
        let end: Date
        let span: TimeInterval
        let logAge: TimeInterval?
        let hasRecentLogs: Bool
        let warmingUp: Bool

        var delayed: Bool { (logAge ?? 0) > Config.graceLag }
    }

    struct LiveRates {
        let window: RateWindow
        let totals: (all: Totals, groups: [String: Totals], groups2: [String: Totals])
        let five: Totals
        var output: Double { totals.all.completion / window.span }
        /// Live burn cost: the same window-spend rate shown in the pill, the spike
        /// notification and the copy snapshot — one source of truth for $/hr.
        var perHour: Double { totals.all.spend / window.span * 3600 }
        /// The 300s window's $/hr — the basis of the .average pill, whose tok/s figure
        /// is the same window's average, so its money rate must come from it too.
        var fivePerHour: Double { five.spend / 300 * 3600 }
        var summary: String {
            guard window.hasRecentLogs else { return "TokenBurn: waiting for recent LiteLLM logs" }
            let t = totals.all
            return "TokenBurn: \(fmt(output)) tok/s out · \(fmt(t.fresh / window.span)) tok/s burn · \(money(perHour))/hr"
        }
    }

    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let menu = NSMenu()
    let litellm = LiteLLMSource()
    let antigravity = AntigravitySource()
    let history: HistoryStore
    let notifications = SpikeNotifier()
    var peak = 0.0
    var headlineEMA = 0.0
    private var lastRateTick: TimeInterval?
    let started = Date()
    var uiTimer: DispatchSourceTimer?
    /// NSWorkspace wake-observer registration token, kept so the observer can be torn
    /// down cleanly at terminate instead of leaking the registration.
    private var wakeObserver: NSObjectProtocol?
    private enum BarState { case offline, waiting, streaming, average, idle }
    private var barState: BarState = .idle
    private var pendingState: BarState?
    private var pendingSince = 0.0
    /// Last formatted status-item title; refresh() rewrites the button only when it
    /// changes, so an unchanged second cannot churn the pill every tick.
    private var lastStatusTitle: String?
    var wokeAt: Date?
    /// Last time a status-item click kicked a forced poll (2s re-click guard).
    var lastClickPoll = Date.distantPast
    /// Summary block's period — the in-memory mirror of the persisted "historyRange"
    /// (cycled in place; see cycleSummarySpan). Clamped to the cycle subset: a legacy
    /// stored 3 Months / All Time reads as 1 Week.
    private(set) var summarySpan: HistoryStore.Span = {
        let stored = HistoryStore.Span(rawValue: UserDefaults.standard.string(forKey: Config.historyRangeKey) ?? "") ?? .week
        return HistoryStore.Span.cycleOrder.contains(stored) ? stored : .week
    }()
    /// The open menu's keep-open rows (nil whenever the menu is closed — items are
    /// rebuilt on every open).
    private weak var summaryViewRef: SummaryBlockView?
    private weak var topModelsRef: TopModelsView?
    private weak var refreshRowRef: RefreshRowView?
    /// Built-in local dashboard: a loopback-only HTTP server serving the live snapshot.
    /// The stats closure hops to the main queue — the dashboard queue never touches
    /// app state directly.
    private lazy var dashboard: DashboardServer = DashboardServer(statsProvider: { [weak self] done in
        DispatchQueue.main.async {
            guard let self else { return done("{}") }
            done(self.dashboardStatsJSON())
        }
    })

    init(history: HistoryStore = HistoryStore()) {
        self.history = history
        super.init()
    }

    private func isOffline(at now: Date) -> Bool {
        if let s = litellm.lastSuccess { return now.timeIntervalSince(s) > 10 }
        return true  // never succeeded
    }

    /// The proxy reports usage but zero spend for every recent day — a self-hosted /
    /// zero-cost deployment; say so instead of a misleading "$0.00". Heuristic: ≥7 UTC
    /// days of fetched history with zero spend and >1M tokens (tokens prove the proxy IS
    /// serving traffic; a stale or empty store must not read as "free").
    var proxyBillsNothing: Bool {
        guard let fetched = history.lastFetched,
              Date().timeIntervalSince(fetched) < 2 * Config.historyFetchInterval,
              history.lastError == nil else { return false }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let weekAgo = cal.date(byAdding: .day, value: -6, to: cal.startOfDay(for: Date()))!
        var tok = 0.0, spent = 0.0, days = 0
        for (key, rec) in history.days {
            guard let d = HistoryStore.dayKey.date(from: key), d >= weekAgo else { continue }
            tok += rec.tokens
            spent += rec.spend
            days += 1
        }
        return days >= 7 && spent == 0 && tok > 1_000_000
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        traceMark("applicationDidFinishLaunching begin")
        // Guard against a second instance racing on history.json (last writer would win).
        if !CommandLine.arguments.contains("--once") {
            let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("TokenBurn")
            let pidPath = dir.appendingPathComponent("tokenburn.pid").path
            let me = ProcessInfo.processInfo.processIdentifier
            // signal 0 checks liveness only (never delivered); require a sane positive pid
            // and guard the Int32 conversion (a corrupt pidfile must not trap at launch).
            func alive(_ p: Int) -> Bool {
                guard p > 0, let p32 = Int32(exactly: p), p32 != me else { return false }
                return kill(p32, 0) == 0
            }
            // A recycled pid can belong to an unrelated process: treat liveness without
            // a TokenBurn name as a stale pidfile and replace it instead of refusing to
            // start. NSRunningApplication returns nil for live non-app processes.
            func sameApp(_ p: Int) -> Bool {
                guard alive(p), let p32 = Int32(exactly: p) else { return false }
                return NSRunningApplication(processIdentifier: p32)?.localizedName == "TokenBurn"
            }
            if let data = try? Data(contentsOf: URL(fileURLWithPath: pidPath)),
               let pid = Int(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)),
               sameApp(pid) {
                let already = NSAlert()
                already.messageText = "TokenBurn is already running"
                already.runModal()
                exit(0)
            }
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            // O_EXCL create (0600, world-unreadable like history.json) closes the
            // two-instances-launch-simultaneously race: only one create wins; the loser
            // re-checks and either exits or clears a stale pidfile and retries once.
            let data = Data("\(me)\n".utf8)
            func writePid(_ fd: Int32) {
                data.withUnsafeBytes { buf in
                    if let base = buf.baseAddress { _ = write(fd, base, buf.count) }
                }
                close(fd)
            }
            let fd = pidPath.withCString { open($0, O_CREAT | O_EXCL | O_WRONLY, 0o600) }
            var created = false
            if fd >= 0 {
                writePid(fd)
                created = true
            } else if errno == EEXIST {
                if let d = try? Data(contentsOf: URL(fileURLWithPath: pidPath)),
                   let pid = Int(String(decoding: d, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)),
                   sameApp(pid) {
                    let already = NSAlert()
                    already.messageText = "TokenBurn is already running"
                    already.runModal()
                    exit(0)
                }
                try? FileManager.default.removeItem(atPath: pidPath)
                let fd2 = pidPath.withCString { open($0, O_CREAT | O_EXCL | O_WRONLY, 0o600) }
                if fd2 >= 0 {
                    writePid(fd2)
                    created = true
                }
            } else {
                try? "\(me)\n".write(toFile: pidPath, atomically: true, encoding: .utf8)
            }
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: pidPath)
            // Ownership re-check (create→write race): between the O_EXCL create and our
            // write(), a second instance can read the still-empty file, judge it stale,
            // remove it, and write its own PID — leaving two live instances. Re-read for
            // a short window (~300 ms): if the content is not our PID, the other instance
            // won; exit gracefully and let it keep the pidfile. (Skipped when we never
            // created the file — there was no window to lose.)
            if created {
                let windowStart = Date()
                var ours = false
                while Date().timeIntervalSince(windowStart) < 0.3 {
                    if let d = try? Data(contentsOf: URL(fileURLWithPath: pidPath)),
                       let pid = Int(String(decoding: d, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)),
                       pid == Int(me) {
                        ours = true
                        break
                    }
                    Thread.sleep(forTimeInterval: 0.05)
                }
                if !ours {
                    let already = NSAlert()
                    already.messageText = "TokenBurn is already running"
                    already.runModal()
                    exit(0)
                }
            }
        }
        menu.delegate = self
        // Informational rows (rates, history, platforms) have no click action; with the
        // default autoenablesItems=true AppKit marks them "disabled" and dims their text
        // hard — most of the menu then reads as greyed out. Turning auto-validation off
        // renders every row at full label color; actionable items keep their targets and
        // are never disabled anyway.
        menu.autoenablesItems = false
        item.menu = menu
        // Per-source history: every first-seen log row (and positive re-snapshot deltas)
        // buckets into history by its request's start day. Runs on main (ingest is main).
        litellm.onCredit = { [weak history] req, tokens, spend, resnapshot in
            history?.credit(req, tokens, spend, resnapshot: resnapshot)
        }
        // Antigravity's direct Google traffic (never routed through the proxy) joins the
        // same per-source daily rollup and the additive day total (DayRec.localTokens).
        // The two sources are disjoint by construction — Antigravity requests never
        // appear in the proxy's logs — so there is no dedup between them beyond the
        // per-DB step watermark in AntigravitySource. The proxy's per-day credited-
        // watermark must not gate this stream: every recent day already has one from
        // LiteLLM, and historical Antigravity steps sit at or before it. creditLocal
        // skips the watermark entirely; AntigravitySource's own per-DB step-idx
        // watermark (antigravity-seen.json) is this stream's dedup mechanism.
        antigravity.onCredit = { [weak history] req, tokens, _, _ in
            history?.creditLocal(req, tokens)
        }
        // Burn-spike notifications: the delegate must be set before the app finishes
        // launching (verified-safe) so cold-launch clicks reach didReceive. setup()
        // itself is a no-op under --once (bare binary -> requestAuthorization Code=1).
        notifications.setup()
        item.button?.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .medium)
        // Click-to-refresh: with .menu set the click still opens the menu natively; the
        // button action fires IN ADDITION (verified-safe pattern on macOS 26/27). Kicking
        // the refresh on click means fresh numbers land by the time the user reads the
        // open menu, instead of waiting for the next poll cycle.
        item.button?.target = self
        item.button?.action = #selector(statusClicked)
        traceMark("status item + menu ready; firing first poll")
        poll()
        antigravity.scanIfNeeded()
        let t1 = Timer.scheduledTimer(withTimeInterval: Config.pollInterval, repeats: true) { _ in self.litellm.poll() }
        RunLoop.main.add(t1, forMode: .common)   // keep polling while the menu is open (tracking mode)
        let t3 = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in
            self.history.fetchIfNeeded()
            self.history.accrueModels(from: self.litellm, and: self.antigravity)
            self.antigravity.scanIfNeeded()
        }
        RunLoop.main.add(t3, forMode: .common)
        // 1-second display updates: a dispatch timer with no leeway resists run-loop
        // coalescing. Each tick brackets its work with a user-initiated activity
        // assertion so the app can nap between ticks instead of holding the assertion
        // (and never napping) for its whole lifetime.
        let src = DispatchSource.makeTimerSource(queue: .main)
        src.schedule(deadline: .now(), repeating: 1.0, leeway: .seconds(0))
        src.setEventHandler { [weak self] in
            guard let self else { return }
            let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "TokenBurn 1s updates")
            self.refresh()
            ProcessInfo.processInfo.endActivity(activity)
        }
        src.resume()
        uiTimer = src
        // Wake-from-sleep: zero the EMA (a pre-sleep rate must never replay as "live"),
        // force a poll so fresh data lands ASAP, and hold the calm idle state until fresh
        // logs arrive (the 30s waking window covers slow proxy reconnects). The returned
        // token is kept and removed at terminate.
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.handleWake()
        }
        // Built-in dashboard: loopback-only HTTP server for the local web view.
        // Never started in CLI modes (--once diagnostics, --export-csv export).
        let cliModes = CommandLine.arguments.contains("--once")
            || CommandLine.arguments.contains("--export-csv")
        if !cliModes { dashboard.start() }
        traceMark("timers armed; first refresh")
        refresh()
    }

    func applicationWillTerminate(_ notification: Notification) {
        dashboard.stop()
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        history.save(synchronous: true)   // terminate-time save must not race process exit
    }

    func poll() {
        litellm.poll()
        history.fetchIfNeeded()
    }

    /// Summary block click: advance the period (1 Day → 1 Week → 1 Month → 1 Year →
    /// back), persist the choice on the shared "historyRange" key, and redraw the block
    /// in place. The view-item click never dismisses the menu.
    func cycleSummarySpan() {
        let order = HistoryStore.Span.cycleOrder
        let idx = order.firstIndex(of: summarySpan) ?? order.firstIndex(of: .week)!
        summarySpan = order[(idx + 1) % order.count]
        UserDefaults.standard.set(summarySpan.rawValue, forKey: Config.historyRangeKey)
        feedSummaryView()
    }

    /// Attributed summary line — the QA-pinned styling contract: muted label run
    /// ("Tokens burned · 1 Week: ") and a systemOrange semibold value run ("13.42B tok").
    func summaryAttributed(span: HistoryStore.Span, tokens: String) -> NSAttributedString {
        attrRow([
            styledRun("Tokens burned · \(span.rawValue): ", .secondaryLabelColor),
            styledRun(tokens, .systemOrange, semibold: true),
        ])
    }

    /// Feed the summary block its current content: the tokens-burned line for the cycled
    /// period, that period's daily-bars sparkline, and a compact muted detail line
    /// (spend · requests · top app). Called on menu open (rebuild), on every 1s tick
    /// while the menu is open (updateLiveMenuItems), and after each cycle click — so an
    /// open menu always shows fresh history numbers. The Top Models block rides the
    /// same call sites via feedTopModelsView().
    func feedSummaryView() {
        guard let view = summaryViewRef else { return }
        let histPending = history.loadPending
        let chart = histPending ? HistoryStore.Chart() : history.chart(summarySpan)
        let tokens = histPending ? "…" : bigFmt(chart.rangeTok) + " tok"
        let detail = histPending ? "" : summaryDetailLine(chart)
        view.configure(summary: summaryAttributed(span: summarySpan, tokens: tokens),
                       bars: attributedBars(chart.bars, peakIdx: chart.peakIdx, prefix: "  "),
                       detail: detail.isEmpty ? nil : detailRow(detail))
        feedTopModelsView()
    }

    /// The open menu's Top Models block — the same (revision, period) memoization as the
    /// summary detail line, so unchanged history is recognized without rescanning the
    /// day dict on every 1s tick.
    private var topModelsCache: (rev: Int, span: HistoryStore.Span, list: [HistoryStore.ModelTotal])?

    /// Feed the Top Models block: a muted "Top models" header plus up to five compact
    /// monospaced rows — name · tokens · spend — for the current summary period, or
    /// nothing when the period has no per-model usage (the view hides, keeping the menu
    /// compact). Consumes the same shared HistoryStore.topModels calculation as the
    /// dashboard's per-range rollup, so the two surfaces can never drift.
    func feedTopModelsView() {
        guard let view = topModelsRef else { return }
        if history.loadPending {
            view.configure(header: nil, rows: [])
            return
        }
        let models: [HistoryStore.ModelTotal]
        if let c = topModelsCache, c.rev == history.historyRevision, c.span == summarySpan {
            models = c.list
        } else {
            models = history.topModels(summarySpan)
            topModelsCache = (history.historyRevision, summarySpan, models)
        }
        guard !models.isEmpty else {
            view.configure(header: nil, rows: [])
            return
        }
        let width = min(models.map { Self.shortModelName($0.name).count }.max() ?? 0, 24)
        view.configure(header: styledRun("  Top models", .secondaryLabelColor),
                       rows: models.map { topModelRow($0, nameWidth: width) })
    }

    /// One compact menu row for a top model: display name padded to the block's shared
    /// column, then tokens and — when the model billed anything — its spend.
    private func topModelRow(_ m: HistoryStore.ModelTotal, nameWidth: Int) -> NSAttributedString {
        var text = "  " + Self.shortModelName(m.name)
            .padding(toLength: max(nameWidth, 1), withPad: " ", startingAt: 0) + "   "
        text += bigFmt(m.tokens) + " tok"
        if m.spend > 0 { text += " · " + money(m.spend) }
        return styledRun(text, .labelColor)
    }

    /// Menu display name for a model: strip the common provider prefixes
    /// ("anthropic/claude-…" → "claude-…") and cap the length for the compact row.
    private static func shortModelName(_ name: String) -> String {
        let prefixes = ["anthropic/", "openai/", "google/", "meta-llama/", "mistralai/",
                        "deepseek-ai/", "x-ai/", "qwen/", "moonshotai/", "bedrock/", "azure/", "amazon/"]
        let stripped = prefixes.first(where: { name.hasPrefix($0) })
            .map { String(name.dropFirst($0.count)) } ?? name
        return stripped.count > 24 ? String(stripped.prefix(23)) + "…" : stripped
    }

    /// Compact period details under the sparkline: "$12.40 burned · 4.2k reqs · top:
    /// Cursor". Spend is omitted when zero (or when the proxy demonstrably bills
    /// nothing), requests when zero, and the top app when none is attributed — an all-
    /// empty period renders no line at all. Memoized on the history revision + period:
    /// unchanged history is recognized without rescanning days on every 1s tick.
    private var summaryDetailCache: (rev: Int, span: HistoryStore.Span, text: String)?
    private func summaryDetailLine(_ chart: HistoryStore.Chart) -> String {
        if let c = summaryDetailCache, c.rev == history.historyRevision, c.span == summarySpan {
            return c.text
        }
        var parts: [String] = []
        if chart.rangeSpend > 0 && !proxyBillsNothing {
            parts.append("\(money(chart.rangeSpend)) burned")
        }
        if chart.rangeReqs > 0 {
            parts.append("\(bigFmt(chart.rangeReqs)) reqs")
        }
        if let top = history.sourceLines(summarySpan).first(where: { $0.name != "other" }) {
            parts.append("top: \(top.name)")
        }
        let text = parts.joined(separator: " · ")
        summaryDetailCache = (history.historyRevision, summarySpan, text)
        return text
    }

    /// The detail line's styling — muted, indented to align under the sparkline.
    private func detailRow(_ text: String) -> NSAttributedString {
        NSAttributedString(string: "  " + text, attributes: [
            .font: Self.rowFont,
            .foregroundColor: NSColor.secondaryLabelColor,
        ])
    }

    /// End at the newest completed log (LiteLLM or Antigravity), even if the last
    /// successful poll was later.
    func windowSpan(now: Date = Date()) -> RateWindow {
        let newest = [litellm.newestCompleted(at: now), antigravity.newestCompleted(at: now)]
            .compactMap { $0 }.max()
        let age = newest.map { now.timeIntervalSince($0) }
        // Grace changes the label, not which logs count. Never revive the pre-wake
        // window just because its 30-second "waking" label expired.
        let wake = wokeAt.flatMap { $0 <= now ? $0 : nil }
        let awaitingPostWakeLog = wake.map { (newest ?? .distantPast) < $0 } ?? false
        let warmingUp = awaitingPostWakeLog && wake.map { now.timeIntervalSince($0) < Config.wakeGrace } == true
        let recent = !awaitingPostWakeLog && age.map { $0 < Config.maxLogAge } == true
        let end = recent ? (newest ?? now) : now
        let span = recent ? min(Config.rateWindow + max(0, (age ?? 0) - Config.graceLag), 300)
                          : Config.rateWindow
        return RateWindow(now: now, end: end, span: span, logAge: age,
                          hasRecentLogs: recent, warmingUp: warmingUp)
    }

    private func liveRates(window: RateWindow) -> LiveRates {
        guard window.hasRecentLogs else {
            return LiveRates(window: window, totals: (Totals(), [:], [:]), five: Totals())
        }
        let result = litellm.totalsLive(from: window.end.addingTimeInterval(-window.span), to: window.end,
                                        by: \.source, also: \.model,
                                        completedBy: window.end)
        // Antigravity's direct traffic rides the same windows as the proxy: merge its
        // live-window and 5-minute totals into the LiteLLM result (sum all; merge the
        // per-source and per-model groupings) so every rate surface sees one number.
        var all = result.all
        var groups = result.groups
        var groups2 = result.groups2
        let ag = antigravity.totals(from: window.end.addingTimeInterval(-window.span), to: window.end)
        all.add(ag.all)
        groups = merged(groups, ag.groups)
        groups2 = merged(groups2, ag.groups2)
        var five = result.five
        five.add(antigravity.totals(from: window.end.addingTimeInterval(-300), to: window.end).all)
        return LiveRates(window: window, totals: (all, groups, groups2), five: five)
    }

    /// Adds `extra` into `base` by key (Totals component-wise) — the grouped-view merge
    /// used when a second usage source feeds the same grouping.
    private func merged(_ base: [String: Totals], _ extra: [String: Totals]) -> [String: Totals] {
        guard !extra.isEmpty else { return base }
        var out = base
        for (key, value) in extra {
            out[key, default: Totals()].add(value)
        }
        return out
    }

    /// Wake-from-sleep: zero the EMA (a pre-sleep rate must never replay as "live"),
    /// force a poll, and wait for post-wake logs before showing a rate again.
    func handleWake() {
        wokeAt = Date()
        headlineEMA = 0
        lastRateTick = nil
        barState = .idle
        pendingState = nil
        litellm.forcePoll()
        antigravity.scanIfNeeded()   // pick up steps written while the Mac slept
        refresh()
    }

    @discardableResult
    func refresh(window: RateWindow? = nil, uptime: TimeInterval = ProcessInfo.processInfo.systemUptime,
                 openingMenu: Bool = false) -> LiveRates {
        let window = window ?? windowSpan()
        let now = window.now
        let span = window.span
        let rates = liveRates(window: window)
        // First-run authorization: ask only once the proxy has answered at least once,
        // so the one-shot prompt is never spent on a dead setup. No-op under --once.
        if litellm.lastSuccess != nil { notifications.requestIfNeeded() }
        // If the user fixed authorization in System Settings, pick it up without a relaunch.
        notifications.refreshAuthorizationIfDenied(now: now)
        let t = rates.totals.all
        let out = rates.output
        let five = rates.five
        let avg5 = five.completion / 300
        if out > peak { peak = out }
        // Use elapsed monotonic time: opening the menu or clicking Refresh twice
        // must not advance smoothing by two seconds.
        let elapsed = max(0, uptime - (lastRateTick ?? uptime))
        lastRateTick = uptime
        if !window.hasRecentLogs {
            headlineEMA = 0
        } else if out >= 0.05 {
            let keep = pow(0.55, elapsed)
            headlineEMA = headlineEMA == 0 ? out : headlineEMA * keep + out * (1 - keep)
        } else {
            headlineEMA *= pow(0.25, elapsed)
        }

        let offline = isOffline(at: now)
        let candidate: BarState
        if window.warmingUp { candidate = .waiting }
        else if offline && headlineEMA < Config.streamBarFloor { candidate = .offline }
        else if !window.hasRecentLogs { candidate = .waiting }
        else if headlineEMA >= Config.streamBarFloor { candidate = .streaming }
        else if avg5 >= Config.streamBarFloor { candidate = .average }
        else { candidate = .idle }
        if candidate == barState {
            pendingState = nil
        } else if candidate == .streaming || candidate == .offline || candidate == .waiting
                    || barState == .offline || barState == .waiting {
            barState = candidate; pendingState = nil
        } else if candidate == pendingState {
            if uptime - pendingSince >= 0.9 { barState = candidate; pendingState = nil }
        } else {
            pendingState = candidate; pendingSince = uptime
        }

        // Burn-spike alert (L5): one local notification when uncached burn far exceeds
        // the trailing 5-min average. Guards (toggle, authorization, warmup, offline)
        // and the sustain/cool-down state live in SpikeNotifier, main-thread only.
        if !openingMenu {
            notifications.spikeTick(burn: t.fresh / span,
                                    fiveBurn: five.fresh / 300,
                                    perHour: rates.perHour,
                                    warmup: now.timeIntervalSince(started) < Config.notifWarmup
                                        || (wokeAt.map { now.timeIntervalSince($0) < Config.notifWarmup } ?? false),
                                    offline: offline || !window.hasRecentLogs)
        }

        // VS15 (U+FE0E) forces text presentation — bare U+26A1 renders as a colored
        // emoji glyph (Apple Color Emoji) regardless of menu-bar tint.
        let warn = "\u{26A0}\u{FE0E}"
        let bolt = "\u{26A1}\u{FE0E}"
        let staleMark = window.delayed ? "~" : ""
        // Live $/hr mirrors the spike notification and copy snapshot (money(rates.perHour));
        // the .average pill instead bills the 300s window it actually displays, via
        // rates.fivePerHour. Zero window spend is indistinguishable from "not billing"
        // (the v1.3 Cost row's proxyBillsNothing split), so the segment is omitted rather
        // than padded with "$0.00/hr"; it rides only on the rate-bearing pill states.
        let useFiveWindow = barState == .average
        let perHour = useFiveWindow ? rates.fivePerHour : rates.perHour
        let spendKnown = window.hasRecentLogs && !proxyBillsNothing
            && (barState == .streaming || barState == .average)
            && (useFiveWindow ? rates.five.spend > 0 : t.spend > 0)
        let costText = spendKnown ? "\(money(perHour))/hr" : ""
        let costSep = spendKnown ? " · " : ""
        let costPart = costSep + costText
        let spokenCost = spendKnown ? ", \(money(perHour)) per hour" : ""
        let glyph: String
        let valuePart: String
        let spoken: String
        switch barState {
        case .offline:
            glyph = warn
            valuePart = "--"
            spoken = "offline, no recent output rate"
        case .waiting:
            glyph = ""
            valuePart = window.warmingUp ? "waking" : "waiting"
            spoken = "waiting for recent LiteLLM logs"
        case .streaming:
            glyph = offline ? warn : bolt
            valuePart = staleMark + fmt(headlineEMA) + " tok/s"
            spoken = "\(fmt(headlineEMA)) tokens per second output" + spokenCost
        case .average:
            glyph = offline ? warn + "·" : "·"
            valuePart = staleMark + fmt(avg5) + " tok/s avg"
            spoken = "five-minute average \(fmt(avg5)) tokens per second output" + spokenCost
        case .idle:
            glyph = offline ? warn : ""
            valuePart = staleMark + "idle"
            spoken = "idle"
        }
        let body = valuePart + costPart
        // Mock parity: amber bolt, monospaced semibold value inside a dark translucent
        // pill. The value and separator runs carry NO explicit color so they inherit the
        // status bar's adaptive ink — readable on light and dark menu bars; only the bolt
        // and the $/hr run are tinted ($/hr by burn tier: orange $1–$5/hr, red ≥ $5/hr).
        // title stays the plain string for AX/fallback.
        // The button is only rewritten when the formatted string differs: an unchanged
        // second must not churn the title, pill, or layer every tick.
        let full = glyph.isEmpty ? body : glyph + " " + body
        if full != lastStatusTitle {
            lastStatusTitle = full
            item.button?.title = full
            var glyphAttrs: [NSAttributedString.Key: Any] = [.font: Self.statusFont]
            if glyph == bolt { glyphAttrs[.foregroundColor] = NSColor.systemOrange }
            let costTier: NSColor? = perHour >= 5.0 ? .systemRed : (perHour >= 1.0 ? .systemOrange : nil)
            let pill = NSMutableAttributedString()
            if !glyph.isEmpty {
                pill.append(NSAttributedString(string: glyph + " ", attributes: glyphAttrs))
            }
            pill.append(NSAttributedString(string: valuePart, attributes: [.font: Self.statusFontSemibold]))
            if !costPart.isEmpty {
                pill.append(NSAttributedString(string: costSep, attributes: [.font: Self.statusFontSemibold]))
                var costAttrs: [NSAttributedString.Key: Any] = [.font: Self.statusFontSemibold]
                if let costTier = costTier { costAttrs[.foregroundColor] = costTier }
                pill.append(NSAttributedString(string: costText, attributes: costAttrs))
            }
            item.button?.attributedTitle = pill
            // Pill background on the button's layer; if layer backing is unavailable the
            // text above still renders with the system status-bar tint (graceful fallback).
            item.button?.wantsLayer = true
            if let layer = item.button?.layer {
                layer.cornerRadius = layer.bounds.height > 0 ? layer.bounds.height / 2 : 10
                layer.backgroundColor = NSColor.black.withAlphaComponent(0.25).cgColor
            }
        }
        let logRecency = window.logAge.map { "newest log \(Int($0))s ago" } ?? "no completed logs yet"
        let averageSpan = barState == .average ? 300 : Int(span.rounded())
        let basis = window.hasRecentLogs ? " · \(averageSpan)s window" : ""
        item.button?.toolTip = "TokenBurn · LiteLLM output tok/s\(basis)\(costPart) · \(logRecency)"
        item.button?.setAccessibilityLabel("TokenBurn")
        let connection = offline && barState != .offline ? ", proxy offline" : ""
        item.button?.setAccessibilityValue(spoken + connection + (window.delayed ? ", \(logRecency)" : ""))
        // While the menu is open, live-number titles update IN PLACE each tick
        // (updateLiveMenuItems): the menu's structure stays frozen from menuWillOpen —
        // no add/remove/reorder while visible — and rebuild() runs only on open/close.
        // Same gate the full rebuild used: while an item is highlighted (user hovering
        // or keyboard-navigating) nothing changes under the cursor; skipped values catch
        // up on the next idle tick.
        if menuOpen, !openingMenu, menu.highlightedItem == nil {
            updateLiveMenuItems(rates)
        }
        return rates
    }

    var menuOpen = false
    private var menuBuiltOnce = false   // TOKENBURN_TRACE one-shot mark
    func menuWillOpen(_ menu: NSMenu) {
        let rates = refresh(openingMenu: true)
        menuOpen = true
        rebuild(rates: rates)
    }
    func menuDidClose(_ menu: NSMenu) { menuOpen = false }

    // MARK: - Live in-place menu updates

    /// Tags (stored in NSMenuItem.representedObject by line(live:)) for items whose text
    /// carries live numbers. updateLiveMenuItems() matches them on the 1s tick while the
    /// menu is open. Items with actions (controls) are never tagged, so nothing
    /// clickable ever changes under the cursor.
    private enum MenuLive {
        static let status = "status.proxy"   // connection status, independent of log age
    }

    /// In-place refresh of the visible menu's live content. Runs on the 1s tick while
    /// the menu is open AND nothing is highlighted (refresh() holds the gate — the same
    /// one the per-tick full rebuild used). Structure is frozen from menuWillOpen: this
    /// never adds, removes, or reorders items. The live surfaces are the status row and
    /// the summary block view (fed via feedSummaryView, which also feeds the Top Models
    /// block); the warning rows are static.
    func updateLiveMenuItems(_ rates: LiveRates) {
        for item in menu.items {
            guard let tag = item.representedObject as? String, tag == MenuLive.status else { continue }
            let styled = statusRow(rates.window)
            // Styled rows come from the same shared helper rebuild() uses, so attributes
            // always match a fresh build; skip only when both views agree.
            if styled.string == item.title, item.attributedTitle?.string == styled.string { continue }
            item.title = styled.string
            item.attributedTitle = styled
        }
        feedSummaryView()
    }

    /// Status row as a single secondary-colored run — the shared attributed builder for
    /// rebuild() and updateLiveMenuItems() so both paths apply identical styling.
    private func statusRow(_ window: RateWindow) -> NSAttributedString {
        styledRun(proxyStatus(window), .secondaryLabelColor)
    }

    private func proxyStatus(_ window: RateWindow) -> String {
        if window.warmingUp { return "Waking up · waiting for fresh logs" }
        let error = litellm.lastError
        if litellm.reconnecting, error?.contains("auth rejected") != true {
            if litellm.recoverStreak > 0 {
                return "Reconnecting · confirming recovery \(litellm.recoverStreak)/\(Config.recoverStreakNeeded)"
            }
            return "Reconnecting · next try \(litellm.secondsToNextAttempt(at: window.now))s"
        }
        let pollAge = litellm.lastSuccess.map { max(0, Int(window.now.timeIntervalSince($0))) }
        if let error {
            return "⚠︎ \(error)" + (pollAge.map { " · last good poll \($0)s ago" } ?? "")
        }
        if let recovered = litellm.recoveredAt, window.now.timeIntervalSince(recovered) < Config.recoveryNote {
            return "Reconnected ✓"
        }
        guard let pollAge else { return "Connecting to LiteLLM…" }
        if isOffline(at: window.now) { return "⚠︎ waiting for proxy · last good poll \(pollAge)s ago" }
        let host = URLComponents(string: Config.baseURL)?.host ?? "?"
        return "LiteLLM · \(host) · polled \(pollAge)s ago"
    }

    /// One styled run for attributed menu rows: monospaced-digit row font (regular or
    /// semibold) with an explicit color. Every live row is composed through this, so
    /// rebuild() and the 1s in-place updater (updateLiveMenuItems) can never drift.
    private func styledRun(_ text: String, _ color: NSColor, semibold: Bool = false) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [
            .font: semibold ? Self.rowFontSemibold : Self.rowFont,
            .foregroundColor: color,
        ])
    }

    private func attrRow(_ runs: [NSAttributedString]) -> NSAttributedString {
        let out = NSMutableAttributedString()
        runs.forEach { out.append($0) }
        return out
    }

    /// Single-run form for static informational rows (the conditional warnings).
    private func plainRow(_ text: String) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [.font: Self.rowFont,
                                                      .foregroundColor: NSColor.labelColor])
    }

    /// Attributed rows arrive pre-styled from the shared helpers (statusRow,
    /// summaryAttributed) — the exact NSAttributedString the 1s updater regenerates, so
    /// rebuild and live updates render identically. The plain title stays as the
    /// accessibility/fallback view of the same text.
    func line(_ attr: NSAttributedString, live: String? = nil) {
        let i = NSMenuItem(title: attr.string, action: nil, keyEquivalent: "")
        i.attributedTitle = attr
        if let live { i.representedObject = live }
        menu.addItem(i)
    }

    /// Attributed runs for the sparkline: peak cell orange, gap cells dimmed, an optional
    /// plain prefix (the menu's two-space indent) kept in labelColor. Consumed by the
    /// summary block view (rebuild/feedSummaryView) — the only sparkline surface left.
    private func attributedBars(_ bars: String, peakIdx: Int, prefix: String = "") -> NSAttributedString {
        let a = NSMutableAttributedString()
        if !prefix.isEmpty {
            a.append(NSAttributedString(string: prefix,
                                       attributes: [.font: Self.rowFont, .foregroundColor: NSColor.labelColor]))
        }
        for (idx, ch) in bars.enumerated() {
            var color = NSColor.labelColor
            if idx == peakIdx {
                color = .systemOrange
            } else if ch == "·" {
                color = .secondaryLabelColor
            }
            a.append(NSAttributedString(string: String(ch),
                                       attributes: [.font: Self.rowFont, .foregroundColor: color]))
        }
        return a
    }
    private static let rowFont = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)
    private static let rowFontSemibold = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
    // Status item: bolt run keeps the button's existing medium font; the value run is
    // semibold like the mock's 600-weight headline. No explicit ink color — runs without
    // .foregroundColor inherit the status bar's adaptive tint, so they stay readable on
    // light and dark menu bars (NSStatusBarButton's appearance does not track the bar's
    // wallpaper-driven darkening, which is exactly why dynamic label colors are unsafe here).
    private static let statusFont = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .medium)
    private static let statusFontSemibold = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .semibold)

    func rebuild(rates: LiveRates? = nil) {
        menu.removeAllItems()
        if !menuBuiltOnce {
            menuBuiltOnce = true
            traceMark("first menu build")
        }
        let rates = rates ?? liveRates(window: windowSpan())
        let window = rates.window

        // Summary block: ONE view item carrying the tokens-burned line and the period
        // sparkline. Set as item.view, its mouseDown cycles the period without the
        // menu's auto-dismiss (the keep-open pattern). Built only on menu open
        // (menuWillOpen -> rebuild()), so chart computation stays off the launch path;
        // while the background history decode is still merging, the value shows "…".
        let block = SummaryBlockView()
        block.onCycle = { [weak self] in self?.cycleSummarySpan() }
        block.toolTip = "Tokens burned for the selected range. Click to cycle day/week/month/year."
        let blockItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        blockItem.view = block
        menu.addItem(blockItem)
        summaryViewRef = block
        feedSummaryView()

        // Static hint under the block. Disabled so a stray click neither cycles nor
        // dismisses the menu. Title matches the attributed string (AppKit syncs it).
        let hint = NSMenuItem(title: "  click to cycle · day/week/month/year", action: nil, keyEquivalent: "")
        hint.attributedTitle = styledRun("  click to cycle · day/week/month/year", .secondaryLabelColor)
        hint.isEnabled = false
        menu.addItem(hint)

        line(statusRow(window), live: MenuLive.status)
        if let e = litellm.deepIssue { line(plainRow("⚠︎ \(e)")) }
        if let w = Config.baseURLWarning { line(plainRow("⚠︎ \(w)")) }

        // Top 5 models for the selected period: one keep-open view item sitting right
        // above the actions separator (above Open Dashboard… / Refresh Now). Fed in
        // place by feedSummaryView — menu open, 1s tick, each cycle click — so cycling
        // between periods with 2 vs 5 models never mutates menu.items while open.
        let topView = TopModelsView()
        topView.toolTip = "Most-used models for the selected range."
        let topItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        topItem.view = topView
        menu.addItem(topItem)
        topModelsRef = topView
        feedTopModelsView()
        menu.addItem(.separator())

        // Open Dashboard… — the built-in local dashboard in the default browser; the
        // loopback server starts on demand if it has not bound a port yet.
        let dashItem = NSMenuItem(title: "Open Dashboard…", action: #selector(openDashboard), keyEquivalent: "d")
        dashItem.target = self
        dashItem.toolTip = "Open the built-in TokenBurn dashboard in your browser (local only)."
        menu.addItem(dashItem)

        // Refresh Now: custom view row — clicks run the refresh path without dismissing
        // the menu (and flash a "refreshing…" state); the item keeps ⌘R for the keyboard.
        let row = RefreshRowView()
        row.onRefresh = { [weak self] in self?.refreshNow() }
        row.configure(normal: attrRow([
                          styledRun("  Refresh Now", .labelColor),
                          styledRun("      ⌘R", .secondaryLabelColor),
                      ]),
                      refreshing: styledRun("  refreshing…", .secondaryLabelColor))
        let refreshItem = NSMenuItem(title: "Refresh Now", action: #selector(refreshNow), keyEquivalent: "r")
        refreshItem.target = self
        refreshItem.view = row
        menu.addItem(refreshItem)
        refreshRowRef = row

        // Controls.
        let copyItem = NSMenuItem(title: "Copy Summary", action: #selector(copySummary), keyEquivalent: "c")
        copyItem.target = self
        copyItem.toolTip = "Copy the one-line snapshot: output tok/s · burn tok/s · $/hr."
        menu.addItem(copyItem)
        let exportItem = NSMenuItem(title: "Export CSV…", action: #selector(exportCSV), keyEquivalent: "")
        exportItem.target = self
        menu.addItem(exportItem)
        let openHistoryItem = NSMenuItem(title: "Open History File", action: #selector(openHistoryFile), keyEquivalent: "")
        openHistoryItem.target = self
        menu.addItem(openHistoryItem)
        let prefs = NSMenuItem(title: "Preferences…", action: #selector(editConfig), keyEquivalent: ",")
        prefs.target = self
        menu.addItem(prefs)
        let notifItem = NSMenuItem(title: "Notification Settings…", action: #selector(openNotificationSettings), keyEquivalent: "")
        notifItem.target = self
        menu.addItem(notifItem)
        let spikeAlertsOn = UserDefaults.standard.object(forKey: Config.spikeAlertsKey) == nil
            || UserDefaults.standard.bool(forKey: Config.spikeAlertsKey)
        let spikeItem = NSMenuItem(title: "Burn-spike alerts", action: #selector(toggleSpikeAlerts), keyEquivalent: "")
        spikeItem.target = self
        spikeItem.state = spikeAlertsOn ? NSControl.StateValue.on : .off
        menu.addItem(spikeItem)
        let login = NSMenuItem(title: "Launch at Login", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        let quit = NSMenuItem(title: "Quit TokenBurn", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
    }

    @objc func refreshNow() {
        refreshRowRef?.flashRefreshing()
        litellm.forcePoll()
        antigravity.scanIfNeeded()
        history.fetch()
        refresh()
    }

    /// "Open Dashboard…" — opens the built-in local dashboard in the default browser,
    /// starting the loopback server first if it has not bound a port yet.
    @objc func openDashboard() {
        if let url = dashboard.url {
            NSWorkspace.shared.open(url)
            return
        }
        dashboard.start(onReady: { url in NSWorkspace.shared.open(url) })
        // If nothing binds within 2s, surface it instead of a silent no-op.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.dashboard.url == nil else { return }
            let a = NSAlert()
            a.messageText = "Dashboard did not start"
            a.informativeText = "TokenBurn could not bind a local port for the dashboard."
            a.runModal()
        }
    }

    /// Status-item click: when the visible data is stale, kick a forced poll BEFORE the
    /// menu opens (the action fires on mouseDown; the menu still presents natively), so
    /// fresh numbers land by the time the user reads the open menu. Staleness mirrors
    /// refresh()'s recency check — newest log row past Config.graceLag — plus a "no
    /// successful poll in a few seconds" clause for error backoff / wedged fetches.
    /// Rapid re-clicks are guarded to one forced poll per 2s; --once runs never see
    /// clicks (they exit after one cycle), so QA contracts are untouched.
    @objc func statusClicked() {
        let now = Date()
        let lag = windowSpan(now: now).logAge ?? .infinity
        let lastPoll = litellm.lastSuccess.map { now.timeIntervalSince($0) } ?? 999
        guard lag > Config.graceLag || lastPoll > 3, now.timeIntervalSince(lastClickPoll) > 2 else { return }
        lastClickPoll = now
        litellm.forcePoll()
    }

    /// One-click paste-ready snapshot of the on-screen numbers.
    @objc func copySummary() {
        let rates = liveRates(window: windowSpan())
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(rates.summary, forType: .string)
    }

    /// Preferences are edited by PrefsEditor (reached from the menu's "Preferences…"
    /// item, which targets editConfig): staged values, live validation, env-file
    /// picker, and a Test Connection probe. Nothing applies until Save.
    @objc func editConfig() {
        let editor = PrefsEditor()
        editor.onApply = { [weak self] in
            self?.litellm.forcePoll()
        }
        editor.run()
    }

    /// "Export CSV…" — NSSavePanel-driven export of the all-time daily history in the
    /// same format as --export-csv (BOM, UTF-8, RFC-4180, dynamic per-model columns).
    /// The save panel is modal (like Preferences); the write itself is instant (a small
    /// file), and on success the containing folder is revealed. Nothing is written
    /// until the user confirms a destination.
    @objc func exportCSV() {
        let panel = NSSavePanel()
        panel.title = "Export TokenBurn History CSV"
        panel.nameFieldStringValue = "TokenBurn-history.csv"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try history.csvDocument().write(to: url, atomically: true, encoding: .utf8)
        } catch {
            let a = NSAlert()
            a.messageText = "Export CSV failed"
            a.informativeText = error.localizedDescription
            a.runModal()
            return
        }
        NSWorkspace.shared.open(url.deletingLastPathComponent())
    }

    /// "Open History File" — opens the persisted history.json with the default editor
    /// so the local history stays inspectable and easy to back up.
    @objc func openHistoryFile() {
        NSWorkspace.shared.open(history.historyFileURL)
    }

    /// "Notification Settings…" — deep-links to this app's pane in macOS notification
    /// settings (the ?id= query needs macOS 13+, this bundle's minimum); the plain
    /// notifications pane is the fallback when the deep link does not open.
    @objc func openNotificationSettings() {
        let pane = "x-apple.systempreferences:com.apple.Notifications-Settings.extension"
        if let deep = URL(string: pane + "?id=local.tokenburn"), NSWorkspace.shared.open(deep) { return }
        if let url = URL(string: pane) { NSWorkspace.shared.open(url) }
    }

    @objc func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            let a = NSAlert()
            a.messageText = "Could not change Launch at Login"
            a.informativeText = error.localizedDescription
            a.runModal()
        }
    }

    /// Burn-spike alert toggle (default ON), persisted in UserDefaults as "spikeAlerts".
    @objc func toggleSpikeAlerts() {
        let on = UserDefaults.standard.object(forKey: Config.spikeAlertsKey) == nil
            ? true : UserDefaults.standard.bool(forKey: Config.spikeAlertsKey)
        UserDefaults.standard.set(!on, forKey: Config.spikeAlertsKey)
        rebuild()
    }

    /// Notification click (default action): activate the app, then open the TokenBurn
    /// menu by synthesizing a click on the status item.
    func showMenuFromNotification() {
        item.button?.performClick(nil)
    }
}

// MARK: - Preferences editor (staged; nothing applies until Save)

/// Modal preferences editor behind the menu's "Preferences…" item. Keeps STAGED copies
/// of every setting: nothing is written to UserDefaults until Save, and Save stays
/// disabled while the staged base URL fails Config.validateBaseURL. The staged env
/// file is checked for a LITELLM_API_KEY entry, and "Test Connection" probes the
/// staged base URL with one authenticated GET before anything is saved. Any feedback
/// that could otherwise echo the key renders only "sk-***" — the key is never
/// displayed, logged, or stored by this editor.
final class PrefsEditor: NSObject, NSTextFieldDelegate {
    /// Called on the main thread after a successful Save.
    var onApply: (() -> Void)?

    private var baseURLField: NSTextField!
    private var envFileField: NSTextField!
    private var statusField: NSTextField!
    private var saveButton: NSButton!
    private var testButton: NSButton!
    private var probing = false
    private lazy var probeSession: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 8
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: c)
    }()
    deinit { probeSession.finishTasksAndInvalidate() }

    func run() {
        let a = NSAlert()
        a.messageText = "TokenBurn Preferences"
        a.informativeText = "Edits apply only when you click Save. Leave a field empty to use the default."
        baseURLField = NSTextField(string: Config.defaults.string(forKey: "baseURL") ?? "")
        baseURLField.placeholderString = "LiteLLM base URL (default: \(Config.defaultBaseURL))"
        baseURLField.widthAnchor.constraint(equalToConstant: 360).isActive = true
        baseURLField.delegate = self
        envFileField = NSTextField(string: Config.defaults.string(forKey: "envFile") ?? "")
        envFileField.placeholderString = "Env file with LITELLM_API_KEY (default: ~/.hermes/.env)"
        envFileField.widthAnchor.constraint(equalToConstant: 250).isActive = true
        envFileField.delegate = self
        let choose = NSButton(title: "Choose…", target: self, action: #selector(chooseEnvFile))
        choose.bezelStyle = .rounded
        let envRow = NSStackView(views: [envFileField, choose])
        envRow.orientation = .horizontal
        envRow.spacing = 6
        testButton = NSButton(title: "Test Connection", target: self, action: #selector(testConnection))
        testButton.bezelStyle = .rounded
        let revert = NSButton(title: "Revert", target: self, action: #selector(revertStaged))
        revert.bezelStyle = .rounded
        let buttonRow = NSStackView(views: [testButton, revert])
        buttonRow.orientation = .horizontal
        buttonRow.spacing = 6
        statusField = NSTextField(labelWithString: "")
        statusField.usesSingleLineMode = false
        statusField.lineBreakMode = .byWordWrapping
        statusField.textColor = .secondaryLabelColor
        statusField.widthAnchor.constraint(equalToConstant: 360).isActive = true
        let stack = NSStackView(views: [baseURLField, envRow, buttonRow, statusField])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        a.accessoryView = stack
        a.addButton(withTitle: "Save")
        a.addButton(withTitle: "Cancel")
        saveButton = a.buttons[0]
        a.window.initialFirstResponder = baseURLField
        refreshStatus()
        if a.runModal() == .alertFirstButtonReturn { apply() }
    }

    // MARK: staged state

    /// The staged env-file path, tilde-expanded; an empty field means the live/default file.
    private var stagedEnvPath: String {
        let s = envFileField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? Config.envFile : (s as NSString).expandingTildeInPath
    }

    /// Key resolution mirroring Config.apiKey(): staged file first, then the live
    /// (default) file, then the process environment. The value never reaches any
    /// displayed string — it only rides in the Authorization header.
    private func stagedKey() -> String? {
        let path = envFileField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !path.isEmpty, let k = Config.keyFromFile((path as NSString).expandingTildeInPath) { return k }
        return Config.keyFromFile(Config.envFile)
            ?? ProcessInfo.processInfo.environment["LITELLM_API_KEY"]
            ?? ProcessInfo.processInfo.environment["OPENAI_API_KEY"]
    }

    /// Full check of the staged values: save gate + human-readable status.
    private func refreshStatus() {
        let (url, reason) = Config.validateBaseURL(baseURLField.stringValue)
        saveButton?.isEnabled = (url != nil)
        var parts: [String] = []
        if let r = reason { parts.append(r) }
        if !FileManager.default.fileExists(atPath: stagedEnvPath) {
            parts.append("Env file not found — the key can still come from the environment.")
        } else if !Config.envFileHasAPIKey(stagedEnvPath) {
            parts.append("No LITELLM_API_KEY entry in that file (key may come from the environment).")
        }
        if parts.isEmpty { parts.append("Ready — Save applies the staged values.") }
        statusField.stringValue = parts.joined(separator: " ")
    }

    // MARK: field feedback

    func controlTextDidChange(_ obj: Notification) {
        guard (obj.object as? NSTextField) === baseURLField else { return }
        // Cheap path while typing: validate the URL only, no file reads.
        let (url, reason) = Config.validateBaseURL(baseURLField.stringValue)
        saveButton?.isEnabled = (url != nil)
        statusField.stringValue = reason ?? "Ready — Save applies the staged values."
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        refreshStatus()
    }

    // MARK: actions

    /// Restores the staged values from the live config.
    @objc private func revertStaged() {
        baseURLField.stringValue = Config.defaults.string(forKey: "baseURL") ?? ""
        envFileField.stringValue = Config.defaults.string(forKey: "envFile") ?? ""
        refreshStatus()
    }

    @objc private func chooseEnvFile() {
        let p = NSOpenPanel()
        p.canChooseDirectories = false
        p.canChooseFiles = true
        p.allowsMultipleSelection = false
        p.showsHiddenFiles = true
        p.directoryURL = URL(fileURLWithPath: stagedEnvPath).deletingLastPathComponent()
        if p.runModal() == .OK, let picked = p.urls.first {
            envFileField.stringValue = picked.path
            refreshStatus()
        }
    }

    /// Lightweight authenticated probe of the STAGED base URL + key (page_size=1).
    @objc private func testConnection() {
        guard !probing else { return }
        let (url, reason) = Config.validateBaseURL(baseURLField.stringValue)
        // An empty field means "use the default" (the placeholder says so), so probe the
        // default proxy instead of refusing.
        let staged = baseURLField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let base = staged.isEmpty ? Config.defaultBaseURL : url, !base.isEmpty else {
            statusField.stringValue = reason ?? "Fix the base URL before testing."
            return
        }
        guard let key = stagedKey() else {
            statusField.stringValue = "No LITELLM_API_KEY found (file or environment) — nothing to test."
            return
        }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let now = Date()
        var comps = URLComponents(string: base + "/spend/logs/ui")
        comps?.queryItems = [
            URLQueryItem(name: "start_date", value: f.string(from: now.addingTimeInterval(-3600))),
            URLQueryItem(name: "end_date", value: f.string(from: now)),
            URLQueryItem(name: "page", value: "1"),
            URLQueryItem(name: "page_size", value: "1"),
        ]
        guard let u = comps?.url else {
            statusField.stringValue = "Test skipped: the base URL cannot form a request URL."
            return
        }
        var r = URLRequest(url: u)
        r.timeoutInterval = 8
        r.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        probing = true
        testButton.isEnabled = false
        statusField.stringValue = "Testing \(URLComponents(string: base)?.host ?? base)…"
        probeSession.dataTask(with: r) { [weak self] data, resp, err in
            DispatchQueue.main.async { self?.probeFinished(data: data, resp: resp, err: err) }
        }.resume()
    }

    private func probeFinished(data: Data?, resp: URLResponse?, err: Error?) {
        probing = false
        testButton.isEnabled = true
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if let err {
            statusField.stringValue = "Test failed: \(err.localizedDescription)"
        } else if code == 401 || code == 403 {
            statusField.stringValue = "Auth rejected (HTTP \(code)) — the key was not accepted (sk-***)"
        } else if code == 404 {
            statusField.stringValue = "Endpoint not found (HTTP 404) — check the base URL."
        } else if code == 200 {
            let rows = ((try? JSONSerialization.jsonObject(with: data ?? Data())) as? [String: Any])
                .flatMap { $0["data"] as? [[String: Any]] }?.count ?? 0
            statusField.stringValue = "Connected — HTTP 200, \(rows) log row(s) visible."
        } else {
            statusField.stringValue = "Test failed: HTTP \(code)"
        }
    }

    // MARK: apply

    /// Save: writes the staged values (base URL in canonical form) and notifies the host.
    private func apply() {
        let (url, reason) = Config.validateBaseURL(baseURLField.stringValue)
        guard let canonical = url else {
            statusField.stringValue = reason ?? "Fix the base URL before saving."
            return
        }
        Config.defaults.set(canonical, forKey: "baseURL")
        Config.defaults.set(envFileField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "envFile")
        Config.invalidateKeyCache()   // new file → re-read immediately
        onApply?()
    }
}

// MARK: - Built-in local dashboard (loopback-only HTTP server)

/// The built-in web dashboard: a minimal HTTP/1.1 GET server bound strictly to the
/// loopback interface (never 0.0.0.0), preferring port 48321 and falling back to an
/// ephemeral port when that is taken. Serves one self-contained page (zero CDN, no
/// external fonts) and a JSON snapshot; anything else 404s. Responses close the
/// connection after send (Connection: close), so each poll costs one fresh loopback
/// connection — simple, robust, and stateless.
final class DashboardServer {
    /// Preferred fixed port; when taken, the server falls back to an ephemeral port.
    static let preferredPort: UInt16 = 48321

    /// Builds a /api/stats body and hands it back asynchronously. Implementations hop
    /// to the main queue themselves — the server queue never touches app state.
    typealias StatsProvider = (@escaping (String) -> Void) -> Void

    private let statsProvider: StatsProvider
    private let queue = DispatchQueue(label: "tokenburn.dashboard", qos: .userInitiated)
    private var listener: NWListener?
    private var pendingReady: ((URL) -> Void)?
    private var conns: [ObjectIdentifier: Conn] = [:]
    private(set) var url: URL?

    init(statsProvider: @escaping StatsProvider) {
        self.statsProvider = statsProvider
    }

    /// Bind loopback-only and publish `url` once ready. Safe to call repeatedly: an
    /// already-bound server reports its URL immediately; a pending bind adopts the
    /// latest `onReady`.
    func start(onReady: ((URL) -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else { return }
            if let url = self.url {
                onReady?(url)
                return
            }
            self.pendingReady = onReady
            guard self.listener == nil else { return }   // a bind attempt is in flight
            self.bind(port: Self.preferredPort, allowFallback: true)
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.listener?.cancel()
            self.listener = nil
            self.pendingReady = nil
            self.conns.values.forEach { $0.close() }
            self.conns.removeAll()
            self.url = nil
        }
    }

    private func bind(port: UInt16, allowFallback: Bool) {
        let params = NWParameters.tcp
        // Loopback-only: the dashboard must never listen on an external interface.
        let bound = NWEndpoint.Port(rawValue: port) ?? .any
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: bound)
        let listener: NWListener
        do {
            listener = try NWListener(using: params, on: bound)
        } catch {
            retryEphemeral(allowFallback)
            return
        }
        self.listener = listener
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener else { return }
            switch state {
            case .ready:
                let p = listener.port?.rawValue ?? port
                self.url = URL(string: "http://127.0.0.1:\(p)/")
                let ready = self.pendingReady
                self.pendingReady = nil
                if let url = self.url { ready?(url) }
            case .waiting(let error):
                // The preferred port is taken: stop waiting on it and fall back to an
                // ephemeral port instead of retrying in the background forever.
                guard Self.addressInUse(error) else { break }
                listener.cancel()
                self.listener = nil
                retryEphemeral(allowFallback)
            case .failed:
                listener.cancel()
                self.listener = nil
                self.url = nil
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        listener.start(queue: queue)
    }

    private func retryEphemeral(_ allowFallback: Bool) {
        if allowFallback { bind(port: 0, allowFallback: false) }
    }

    private static func addressInUse(_ error: Error?) -> Bool {
        guard let nwError = error as? NWError else { return false }
        if case .posix(POSIXErrorCode.EADDRINUSE) = nwError { return true }
        return false
    }

    private func accept(_ connection: NWConnection) {
        let conn = Conn(connection, queue: queue) { [weak self] conn, path in
            self?.route(conn, path: path)
        } onClose: { [weak self] conn in
            self?.conns.removeValue(forKey: ObjectIdentifier(conn))
        }
        conns[ObjectIdentifier(conn)] = conn
    }

    private func route(_ conn: Conn, path raw: String) {
        let path = raw.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
            .first.map(String.init) ?? raw
        switch path {
        case "/", "/index.html":
            conn.send(Data(Self.dashboardHTML.utf8), contentType: "text/html; charset=utf-8",
                      status: "200 OK", cacheControl: nil)
        case "/api/stats":
            statsProvider { [weak self, weak conn] json in
                // The stats provider gathers state on the main queue; route the reply
                // back onto the server queue so the connection is only ever touched
                // from the queue it was started on.
                self?.queue.async { [weak conn] in
                    conn?.send(Data(json.utf8), contentType: "application/json; charset=utf-8",
                               status: "200 OK", cacheControl: "no-store")
                }
            }
        default:
            conn.send(Data("Not Found\n".utf8), contentType: "text/plain; charset=utf-8",
                      status: "404 Not Found", cacheControl: nil)
        }
    }

    /// One accepted connection: buffers the request head, routes the target, replies,
    /// closes. All callbacks run on the server queue.
    private final class Conn {
        enum Head { case incomplete, reject, target(String) }

        private let connection: NWConnection
        private let onRequest: (Conn, String) -> Void
        private let onClose: (Conn) -> Void
        private var buffer = Data()
        private var closed = false

        init(_ connection: NWConnection, queue: DispatchQueue,
             onRequest: @escaping (Conn, String) -> Void, onClose: @escaping (Conn) -> Void) {
            self.connection = connection
            self.onRequest = onRequest
            self.onClose = onClose
            connection.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready: self.receive()
                case .failed, .cancelled: self.close()
                default: break
                }
            }
            connection.start(queue: queue)
        }

        private func receive() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
                guard let self, !self.closed else { return }
                if let data, !data.isEmpty { self.buffer.append(data) }
                // Browsers may FIN their side right after sending the request, so a
                // complete request head must still be answered even when the read
                // ended (isComplete) or errored; only close when no head parsed.
                switch Self.head(in: self.buffer) {
                case .target(let path):
                    self.onRequest(self, path)
                case .incomplete:
                    guard error == nil, !isComplete else { self.close(); return }
                    guard self.buffer.count <= 65_536 else { self.close(); return }
                    self.receive()
                case .reject:
                    self.close()
                }
            }
        }

        private static func head(in data: Data) -> Head {
            guard let end = data.range(of: Data("\r\n\r\n".utf8)) else { return .incomplete }
            let headText = String(decoding: data[..<end.lowerBound], as: UTF8.self)
            let line = headText.components(separatedBy: "\r\n").first ?? ""
            let parts = line.split(separator: " ")
            guard parts.count >= 2, parts[0] == "GET", parts[1].hasPrefix("/") else { return .reject }
            return .target(String(parts[1]))
        }

        func send(_ body: Data, contentType: String, status: String, cacheControl: String?) {
            guard !closed else { return }
            var head = "HTTP/1.1 \(status)\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n"
            if let cacheControl { head += "Cache-Control: \(cacheControl)\r\n" }
            head += "\r\n"
            connection.send(content: Data(head.utf8) + body, isComplete: true,
                            completion: .contentProcessed { [weak self] _ in self?.close() })
        }

        func close() {
            guard !closed else { return }
            closed = true
            connection.cancel()
            onClose(self)
        }
    }

    /// Deterministic direct-provider retail estimate: blended uncached $/1M rates over
    /// normalized model-name substrings, floored at the actual proxy spend so a
    /// heavily output-skewed bill never reads as a negative saving versus retail.
    /// Rates are ordered specific-first: each new rule must precede any broader rule
    /// whose substring it contains (e.g. gpt-4o-mini before gpt-4o, gemini-4-hydrogen
    /// before the generic gemini checks). Newer entries beyond the original Claude /
    /// OpenAI / Gemini list are documented estimates, not pinned provider prices.
    static func estimateDirectPrice(model: String, tokens: Double, actualSpend: Double) -> Double {
        let name = model.lowercased()
        let ratePerM: Double
        if name.contains("opus") {
            ratePerM = 30.0
        } else if name.contains("sonnet") {
            ratePerM = 6.0
        } else if name.contains("haiku") {
            ratePerM = 1.5
        } else if name.contains("gpt-4o-mini") {
            ratePerM = 0.30
        } else if name.contains("gpt-4o") {
            ratePerM = 5.0
        } else if name.contains("gpt-5") {
            ratePerM = 10.0
        } else if name.contains("o1") || name.contains("o3") {
            ratePerM = 15.0
        } else if name.contains("gemini-4-hydrogen") {
            ratePerM = 2.0    // estimate: Antigravity's Gemini 4 Hydrogen tier
        } else if name.contains("gemini-4-neon") {
            ratePerM = 1.5    // estimate: Antigravity's Gemini 4 Neon tier
        } else if name.contains("gemini") && name.contains("pro") {
            ratePerM = 3.5
        } else if name.contains("gemini") && name.contains("flash") {
            ratePerM = 0.30
        } else if name.contains("grok") {
            ratePerM = 3.0    // estimate: xAI blended retail
        } else if name.contains("gpt-4.1") {
            ratePerM = 4.0    // estimate: GPT-4.1 blended retail
        } else if name.contains("o4") {
            ratePerM = 8.0    // estimate: o4 reasoning tier
        } else if name.contains("glm") {
            ratePerM = 2.5    // estimate: Zhipu GLM blended retail
        } else if name.contains("qwen") {
            ratePerM = 1.0    // estimate: Qwen blended retail
        } else if name.contains("deepseek") {
            ratePerM = 0.80
        } else {
            ratePerM = 3.0
        }
        let estimated = tokens / 1_000_000.0 * ratePerM
        return actualSpend > 0 ? max(estimated, actualSpend) : estimated
    }

    /// Self-contained dashboard page: dark-amber obsidian theme, inline CSS and JS,
    /// zero CDN — it polls /api/stats every 3s and renders everything client-side.
    /// Kept as a raw string so JavaScript's backslashes and template syntax survive
    /// verbatim (no Swift interpolation rules apply).
    static let dashboardHTML: String = #"""
    <!DOCTYPE html>
    <html lang="en">
    <head>
    <meta charset="utf-8"/>
    <meta name="viewport" content="width=device-width, initial-scale=1"/>
    <title>TokenBurn</title>
    <style>
    :root {
      --bg:#0d0c0b; --panel:#171310; --line:#2c241a; --ink:#f2e9d8; --muted:#a4947c;
      --amber:#ffb340; --amber-dim:#c98a2e; --hot:#ff6b4a; --ok:#63c98b;
    }
    * { box-sizing: border-box; }
    html, body { margin: 0; padding: 0; }
    body {
      background: var(--bg); color: var(--ink); max-width: 1080px; margin: 0 auto;
      font: 14px/1.5 -apple-system, BlinkMacSystemFont, "Helvetica Neue", Arial, sans-serif;
      padding: 22px 26px 48px;
    }
    header { display: flex; align-items: center; gap: 14px; flex-wrap: wrap; margin-bottom: 18px; }
    .brand { display: flex; align-items: baseline; gap: 9px; }
    .brand h1 { font-size: 19px; font-weight: 700; margin: 0; letter-spacing: .2px; }
    .brand .sub { color: var(--muted); font-size: 12px; }
    .brand svg { width: 20px; height: 20px; }
    .pill {
      border: 1px solid var(--line); background: var(--panel); border-radius: 999px;
      padding: 5px 14px; font-weight: 600; font-size: 12.5px; white-space: nowrap;
      font-variant-numeric: tabular-nums; font-family: ui-monospace, "SF Mono", Menlo, monospace;
    }
    .pill.t-low { color: var(--amber); }
    .pill.t-mid { color: #ff9f2e; }
    .pill.t-hot { color: var(--hot); }
    .pill.t-off { color: #c0563f; }
    #refreshinfo { margin-left: auto; color: var(--muted); font-size: 12px; }
    nav.periods { display: flex; gap: 6px; margin-bottom: 16px; }
    nav.periods button {
      border: 1px solid var(--line); background: transparent; color: var(--muted);
      padding: 5px 14px; border-radius: 999px; font-size: 13px; font-weight: 600; cursor: pointer;
    }
    nav.periods button.on { background: var(--amber); border-color: var(--amber); color: #241703; }
    section.kpis { display: grid; grid-template-columns: repeat(auto-fit, minmax(168px, 1fr)); gap: 12px; margin-bottom: 16px; }
    .kpi { background: var(--panel); border: 1px solid var(--line); border-radius: 12px; padding: 14px 16px; }
    .kpi .label { color: var(--muted); font-size: 11.5px; text-transform: uppercase; letter-spacing: .08em; }
    .kpi .value { font-size: 23px; font-weight: 700; margin-top: 5px; font-variant-numeric: tabular-nums; }
    .kpi .note { color: var(--muted); font-size: 11.5px; margin-top: 2px; }
    section.card { background: var(--panel); border: 1px solid var(--line); border-radius: 12px; padding: 16px 18px; margin-bottom: 16px; }
    section.card h2 { font-size: 13px; text-transform: uppercase; letter-spacing: .08em; color: var(--muted); margin: 0 0 12px; font-weight: 700; }
    table { width: 100%; border-collapse: collapse; font-variant-numeric: tabular-nums; }
    th { text-align: left; color: var(--muted); font-size: 11.5px; text-transform: uppercase; letter-spacing: .06em; font-weight: 600; padding: 6px 8px; border-bottom: 1px solid var(--line); }
    th.num, td.num { text-align: right; }
    td { padding: 7px 8px; border-bottom: 1px solid rgba(44,36,26,.55); font-size: 13px; vertical-align: middle; }
    tr:last-child td { border-bottom: none; }
    .badge { font-size: 10px; font-weight: 700; padding: 2px 7px; border-radius: 999px; background: rgba(99,201,139,.16); color: var(--ok); margin-left: 8px; }
    .sharewrap { display: flex; align-items: center; gap: 10px; }
    .sharewrap .pct { color: var(--muted); font-size: 12px; min-width: 46px; text-align: right; }
    .bar { position: relative; height: 7px; background: #241d15; border-radius: 999px; overflow: hidden; min-width: 70px; flex: 1; }
    .bar i { position: absolute; inset: 0 auto 0 0; background: linear-gradient(90deg, var(--amber-dim), var(--amber)); border-radius: 999px; }
    td.sav-pos { color: var(--ok); font-weight: 600; }
    #chart svg { display: block; width: 100%; height: auto; }
    .empty { color: var(--muted); padding: 26px 0; text-align: center; font-size: 13px; }
    #tooltip {
      position: fixed; display: none; pointer-events: none; z-index: 10;
      background: #241d15; border: 1px solid var(--line); border-radius: 8px; padding: 8px 11px;
      font-size: 12px; color: var(--ink); box-shadow: 0 6px 24px rgba(0,0,0,.45); white-space: nowrap;
    }
    #tooltip b { color: var(--amber); }
    footer { color: var(--muted); font-size: 12px; line-height: 1.55; border-top: 1px solid var(--line); padding-top: 14px; margin-top: 6px; }
    </style>
    </head>
    <body>
    <header>
      <div class="brand">
        <svg viewBox="0 0 24 24" aria-hidden="true"><path d="M13 2 4.5 13.5H10L9 22l9-11.5h-5.6L13 2z" fill="#ffb340"/></svg>
        <h1>TokenBurn</h1>
        <span class="sub">LiteLLM burn monitor</span>
      </div>
      <div id="pill" class="pill t-low">connecting…</div>
      <div id="refreshinfo">live · refreshes every 3s</div>
    </header>
    <nav class="periods" id="periods">
      <button data-p="1 Day">1 Day</button>
      <button data-p="1 Week" class="on">1 Week</button>
      <button data-p="1 Month">1 Month</button>
      <button data-p="1 Year">1 Year</button>
    </nav>
    <section class="kpis" id="kpis"></section>
    <section class="card">
      <h2>Daily Usage & Spend</h2>
      <div id="chart"></div>
    </section>
    <section class="card">
      <h2>Applications You Were Using</h2>
      <div id="apps"></div>
    </section>
    <section class="card">
      <h2>Direct API Price vs. Actual Burned (By Model)</h2>
      <div id="models"></div>
    </section>
    <footer>
      <b>Direct API List Price</b> is an estimate based on standard uncached provider retail rates ($ per 1M
      tokens) for the models you used; <b>Actual Burned</b> is what your LiteLLM proxy billed.
      Savings = estimate − actual. Served locally from TokenBurn — nothing leaves this machine.
    </footer>
    <div id="tooltip"></div>
    <script>
    (function () {
      'use strict';
      var $ = function (id) { return document.getElementById(id); };
      var esc = function (s) {
        return String(s).replace(/[&<>"']/g, function (c) {
          return { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c];
        });
      };
      var fmtTok = function (n) {
        if (!isFinite(n)) return '0';
        if (n >= 999.95e6) return (n / 1e9).toFixed(2) + 'B';
        if (n >= 999.95e3) return (n / 1e6).toFixed(1) + 'M';
        if (n >= 999.5) return (n / 1e3).toFixed(1) + 'k';
        return String(Math.round(n));
      };
      var money = function (v) {
        if (!isFinite(v) || v <= 0) return '$0.00';
        if (v >= 0.005) return '$' + v.toFixed(2);
        return '$' + v.toFixed(Math.min(6, Math.max(3, Math.ceil(-Math.log10(v)) + 1)));
      };
      var fmtRate = function (n) {
        if (!isFinite(n)) return '0';
        if (n >= 1000) return (n / 1000).toFixed(1) + 'k';
        return n < 10 ? n.toFixed(1) : String(Math.round(n));
      };
      var dayLabel = function (iso) {
        return new Date(iso + 'T00:00:00Z').toLocaleDateString('en-US', { month: 'short', day: 'numeric', timeZone: 'UTC' });
      };
      var data = null;
      var period = '1 Week';
      function render() {
        if (!data || !data.ranges) return;
        var live = data.live || {};
        var rng = data.ranges[period] || { tokens: 0, completion: 0, spend: 0, requests: 0, directListPrice: 0, savings: 0, savingsPct: 0, apps: [], models: [], daily: [] };
        renderPill(live);
        renderKpis(rng);
        renderChart(rng.daily);
        renderApps(rng, liveAppsByName());
        renderModels(rng);
      }
      function liveAppsByName() {
        var set = {};
        (data.liveApps || []).forEach(function (a) { if (a.name) set[a.name] = true; });
        return set;
      }
      function renderPill(live) {
        var pill = $('pill');
        if (live.offline) {
          pill.className = 'pill t-off';
          pill.textContent = 'offline';
          pill.title = live.statusText || '';
          return;
        }
        var rate = live.perHour || 0;
        pill.className = 'pill ' + (rate >= 5 ? 't-hot' : rate >= 1 ? 't-mid' : 't-low');
        pill.textContent = '⚡︎ ' + fmtRate(live.tokPerSec) + ' tok/s' + (rate > 0 ? ' · ' + money(rate) + '/hr' : '');
        pill.title = live.statusText || '';
      }
      var savingsNote = function (rng) {
        var bits = [];
        if ((rng.directListPrice || 0) > 0) bits.push((rng.savingsPct || 0).toFixed(1) + '% vs list');
        if (typeof rng.coveragePct === 'number' && rng.coveragePct > 0 && rng.coveragePct < 99.95)
          bits.push(Math.round(rng.coveragePct) + '% of spend attributed');
        return bits.join(' · ') || '—';
      };
      function renderKpis(rng) {
        var cards = [
          { label: 'Tokens Burned', value: fmtTok(rng.tokens), note: fmtTok(rng.completion) + ' output' },
          { label: 'Actual Burned', value: money(rng.spend), note: 'billed by LiteLLM' },
          { label: 'Direct API List Price', value: money(rng.directListPrice), note: 'uncached retail estimate' },
          { label: 'Savings', value: money(rng.savings), note: savingsNote(rng) },
          { label: 'Requests', value: fmtTok(rng.requests), note: 'proxy requests' }
        ];
        $('kpis').innerHTML = cards.map(function (c) {
          return '<div class="kpi"><div class="label">' + esc(c.label) + '</div><div class="value">' +
            c.value + '</div><div class="note">' + esc(c.note) + '</div></div>';
        }).join('');
      }
      function renderChart(daily) {
        var box = $('chart');
        if (!daily || !daily.length) { box.innerHTML = '<div class="empty">No daily data yet</div>'; return; }
        var W = Math.max(320, box.clientWidth || 320), H = 250;
        var padL = 54, padR = 10, padT = 16, padB = 30;
        var iw = W - padL - padR, ih = H - padT - padB;
        var n = daily.length, slot = iw / n;
        var maxTok = Math.max.apply(null, daily.map(function (d) { return d.tokens; }).concat([0.0001]));
        var maxSpend = Math.max.apply(null, daily.map(function (d) { return d.spend; }).concat([0]));
        var bw = Math.max(2, Math.min(30, slot * 0.56));
        var spendW = Math.max(1.5, Math.min(12, bw * 0.32));
        var s = ['<svg viewBox="0 0 ' + W + ' ' + H + '" role="img" aria-label="Daily tokens and spend">'];
        for (var g = 0; g <= 3; g++) {
          var y = padT + ih * (1 - g / 3);
          s.push('<line x1="' + padL + '" y1="' + y + '" x2="' + (W - padR) + '" y2="' + y + '" stroke="#2c241a" stroke-width="1"/>');
          s.push('<text x="' + (padL - 8) + '" y="' + (y + 4) + '" fill="#a4947c" font-size="10.5" text-anchor="end">' + fmtTok(maxTok * g / 3) + '</text>');
        }
        daily.forEach(function (d, i) {
          var x0 = padL + i * slot + (slot - bw - (maxSpend > 0 ? spendW : 0)) / 2;
          var hTok = d.tokens > 0 ? Math.max(1, d.tokens / maxTok * ih) : 0;
          if (hTok > 0) {
            s.push('<rect class="tokbar" data-i="' + i + '" x="' + x0 + '" y="' + (padT + ih - hTok) +
              '" width="' + bw + '" height="' + hTok + '" rx="2" fill="#ffb340" opacity="0.92"/>');
          }
          if (maxSpend > 0 && d.spend > 0) {
            var hS = Math.max(1, d.spend / maxSpend * ih);
            s.push('<rect class="spendbar" data-i="' + i + '" x="' + (x0 + bw + 1) + '" y="' + (padT + ih - hS) +
              '" width="' + spendW + '" height="' + hS + '" rx="1.5" fill="#b06a1f" opacity="0.85"/>');
          }
        });
        var step = Math.max(1, Math.ceil(n / 7));
        daily.forEach(function (d, i) {
          if (i % step === 0 || i === n - 1) {
            s.push('<text x="' + (padL + i * slot + slot / 2) + '" y="' + (H - 8) +
              '" fill="#a4947c" font-size="10.5" text-anchor="middle">' + esc(dayLabel(d.date)) + '</text>');
          }
        });
        s.push('</svg>');
        box.innerHTML = s.join('');
      }
      function renderApps(rng, liveNames) {
        var rows = rng.apps || [];
        if (!rows.length) { $('apps').innerHTML = '<div class="empty">No per-app data yet</div>'; return; }
        var html = '<table><thead><tr><th>Application</th><th class="num">Usage</th><th class="num">Actual Burned</th><th style="width:38%">Share</th></tr></thead><tbody>';
        rows.forEach(function (a) {
          var pct = Math.max(0, Math.min(100, a.sharePct || 0));
          var live = liveNames[a.name] ? ' <span class="badge">live now</span>' : '';
          html += '<tr><td>' + esc(a.name) + live + '</td><td class="num">' + fmtTok(a.tokens) +
            '</td><td class="num">' + money(a.spend) + '</td><td><div class="sharewrap"><div class="bar"><i style="width:' +
            Math.max(1.5, pct).toFixed(1) + '%"></i></div><span class="pct">' + pct.toFixed(1) + '%</span></div></td></tr>';
        });
        $('apps').innerHTML = html + '</tbody></table>';
      }
      function renderModels(rng) {
        var rows = rng.models || [];
        if (!rows.length) { $('models').innerHTML = '<div class="empty">No per-model data yet</div>'; return; }
        var html = '<table><thead><tr><th>Model</th><th class="num">Tokens</th><th class="num">Direct List Price</th><th class="num">Actual Burned</th><th class="num">Savings</th></tr></thead><tbody>';
        rows.forEach(function (m) {
          var sav = m.savings || 0;
          html += '<tr><td>' + esc(m.name) + '</td><td class="num">' + fmtTok(m.tokens) + '</td><td class="num">' +
            money(m.directEstimate) + '</td><td class="num">' + money(m.spend) + '</td><td class="num' +
            (sav > 0 ? ' sav-pos' : '') + '">' + money(sav) + '</td></tr>';
        });
        $('models').innerHTML = html + '</tbody></table>';
      }
      var tip = $('tooltip');
      var chartBox = $('chart');
      chartBox.addEventListener('mousemove', function (ev) {
        var bar = ev.target.closest('[data-i]');
        if (!bar || !data) { tip.style.display = 'none'; return; }
        var daily = ((data.ranges[period] || {}).daily) || [];
        var d = daily[Number(bar.getAttribute('data-i'))];
        if (!d) { tip.style.display = 'none'; return; }
        tip.innerHTML = '<b>' + esc(dayLabel(d.date)) + '</b><br>' + fmtTok(d.tokens) + ' tok · ' + money(d.spend) +
          '<br>' + Math.round(d.requests) + ' reqs';
        tip.style.display = 'block';
        tip.style.left = Math.min(window.innerWidth - 170, ev.clientX + 14) + 'px';
        tip.style.top = Math.max(8, ev.clientY - 54) + 'px';
      });
      chartBox.addEventListener('mouseleave', function () { tip.style.display = 'none'; });
      $('periods').addEventListener('click', function (ev) {
        var btn = ev.target.closest('button[data-p]');
        if (!btn) return;
        period = btn.getAttribute('data-p');
        document.querySelectorAll('#periods button').forEach(function (b) { b.classList.toggle('on', b === btn); });
        if (data) render(); else poll();
      });
      function poll() {
        fetch('/api/stats', { cache: 'no-store' }).then(function (r) {
          if (!r.ok) throw new Error('HTTP ' + r.status);
          return r.json();
        }).then(function (json) {
          data = json;
          render();
          $('refreshinfo').textContent = 'live · updated ' + new Date().toLocaleTimeString() + ' · refreshes every 3s';
        }).catch(function () {
          $('pill').className = 'pill t-off';
          $('pill').textContent = 'offline';
          $('refreshinfo').textContent = 'reconnecting · refreshes every 3s';
        });
      }
      poll();
      setInterval(poll, 3000);
    })();
    </script>
    </body>
    </html>
    """#
}

// MARK: - Dashboard snapshot (JSON for the built-in server)

extension AppDelegate {
    /// JSON snapshot for the built-in dashboard. Live rates come from the shared
    /// 60–300s window; per-range rollups come from the persisted daily history.
    /// The legacy estimated field (grokTokens) is never included in any total, chart
    /// or cost figure — the dashboard reports measured usage only.
    func dashboardStatsJSON() -> String {
        let window = windowSpan()
        let rates = liveRates(window: window)
        let live: [String: Any] = [
            "tokPerSec": rates.totals.all.tokens / window.span,
            "fiveMinTokPerSec": rates.five.tokens / 300,
            "perHour": window.hasRecentLogs ? rates.perHour : 0,
            "fivePerHour": window.hasRecentLogs ? rates.fivePerHour : 0,
            "offline": !window.hasRecentLogs || isOffline(at: window.now),
            "statusText": proxyStatus(window),
        ]
        let liveApps: [[String: Any]] = rates.totals.groups
            .map { (name: $0.key, totals: $0.value) }
            .sorted { $0.totals.tokens > $1.totals.tokens }
            .map { ["name": $0.name, "tokens": $0.totals.tokens, "spend": $0.totals.spend,
                    "tokPerSec": $0.totals.tokens / window.span] }
        var ranges: [String: Any] = [:]
        for span in HistoryStore.Span.cycleOrder {
            ranges[span.rawValue] = dashboardRangeStats(span)
        }
        let payload: [String: Any] = ["live": live, "liveApps": liveApps, "ranges": ranges]
        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }

    /// One period's rollup: range totals, per-app share, per-model direct-vs-actual
    /// pricing, and a zero-filled chronological daily series for charting.
    private func dashboardRangeStats(_ span: HistoryStore.Span) -> [String: Any] {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let end = cal.startOfDay(for: Date())
        let first = cal.date(byAdding: .day, value: -(span.spanDays - 1), to: end) ?? end
        var tokens = 0.0, completion = 0.0, spend = 0.0, requests = 0.0
        var daily: [[String: Any]] = []
        var day = first
        while day <= end {
            let key = HistoryStore.dayKey.string(from: day)
            let rec = history.days[key]
            tokens += (rec?.tokens ?? 0) + (rec?.localTokens ?? 0)
            completion += rec?.completion ?? 0
            spend += rec?.spend ?? 0
            requests += rec?.requests ?? 0
            daily.append(["date": key, "tokens": (rec?.tokens ?? 0) + (rec?.localTokens ?? 0),
                          "spend": rec?.spend ?? 0, "requests": rec?.requests ?? 0])
            guard let next = cal.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
        }
        let apps: [[String: Any]] = history.sourceLines(span).map {
            ["name": $0.name, "tokens": $0.tokens, "spend": $0.spend,
             "sharePct": tokens > 0 ? $0.tokens / tokens * 100 : 0]
        }
        // Same aggregation, ordering and cap the menu's Top Models block uses — one
        // shared calculation on HistoryStore, so the two surfaces can never drift.
        let modelList = history.topModels(span, limit: Int.max)
        var models: [[String: Any]] = []
        for m in modelList {
            let estimate = DashboardServer.estimateDirectPrice(model: m.name, tokens: m.tokens, actualSpend: m.spend)
            let sharePct: Double
            if m.tokens > 0, tokens > 0 {
                sharePct = m.tokens / tokens * 100
            } else if m.spend > 0, spend > 0 {
                sharePct = m.spend / spend * 100
            } else {
                sharePct = 0
            }
            // Built key-by-key: a mixed-type literal here overflows the type-checker's
            // expression budget inside this builder.
            var entry: [String: Any] = [:]
            entry["name"] = m.name
            entry["tokens"] = m.tokens
            entry["spend"] = m.spend
            entry["directEstimate"] = estimate
            entry["savings"] = max(0, estimate - m.spend)
            entry["sharePct"] = sharePct
            models.append(entry)
        }
        let directListPrice = models.reduce(0.0) { $0 + ($1["directEstimate"] as? Double ?? 0) }
        // Per-model attribution is partial (only what this app saw logged); savings must
        // compare like with like, so it nets the list estimate against the attributed
        // spend rather than the full-day total, and coverage says how much of the day's
        // spend the model rollup actually explains.
        let attributedSpend = models.reduce(0.0) { $0 + ($1["spend"] as? Double ?? 0) }
        let savings = max(0, directListPrice - attributedSpend)
        let coveragePct = spend > 0 ? attributedSpend / spend * 100 : (attributedSpend > 0 ? 100 : 0)
        return [
            "tokens": tokens, "completion": completion, "spend": spend, "requests": requests,
            "directListPrice": directListPrice, "savings": savings,
            "savingsPct": directListPrice > 0 ? savings / directListPrice * 100 : 0,
            "coveragePct": coveragePct,
            "apps": apps, "models": models, "daily": daily,
        ]
    }
}

// --export-csv <path>: headless CSV export of the all-time daily history. Reads
// history.json directly without starting pollers or timers, then exits,
// so it works while the menu-bar app is live and never races its writer. Output is
// UTF-8 with a leading BOM; see HistoryStore.csvDocument() for the column contract.
if let csvIdx = CommandLine.arguments.firstIndex(of: "--export-csv") {
    let args = CommandLine.arguments
    guard csvIdx + 1 < args.count else {
        FileHandle.standardError.write(Data("--export-csv requires a path argument\n".utf8))
        exit(2)
    }
    let store = HistoryStore()
    if let readErr = store.lastReadError {
        FileHandle.standardError.write(Data("--export-csv: \(readErr)\n".utf8))
        exit(1)
    }
    do {
        try store.csvDocument().write(toFile: args[csvIdx + 1], atomically: true, encoding: .utf8)
    } catch {
        FileHandle.standardError.write(Data("--export-csv failed: \(error.localizedDescription)\n".utf8))
        exit(1)
    }
    exit(0)
}

traceMark("process start")
let app = NSApplication.shared
let delegate = AppDelegate()
traceMark("AppDelegate init complete (status item + sources)")
app.delegate = delegate
app.setActivationPolicy(.accessory)

if CommandLine.arguments.contains("--once") {
    // Diagnostic mode: poll for a few seconds, print the numbers, exit.
    // (Output format is parsed by tests/ab_check.py — keep these lines stable.)
    if let readErr = delegate.history.lastReadError {
        FileHandle.standardError.write(Data("TokenBurn --once: \(readErr)\n".utf8))
        exit(1)
    }
    delegate.poll()
    delegate.antigravity.scanNow()
    for t in stride(from: 1.0, through: 14.0, by: 1.0) {
        DispatchQueue.main.asyncAfter(deadline: .now() + t) { delegate.poll() }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 15) {
        let rates = delegate.refresh()
        let window = rates.window
        let w = Config.rateWindow
        let r = window.span == w ? rates.totals
            : delegate.litellm.totals(from: window.end.addingTimeInterval(-w), to: window.end,
                                     by: \.source, also: \.model, completedBy: window.end)
        print("requests tracked: \(delegate.litellm.reqs.count)  error: \(delegate.litellm.lastError ?? "none")")
        let agWindow = delegate.antigravity.totals(from: window.end.addingTimeInterval(-w), to: window.end).all
        print("antigravity: \(delegate.antigravity.stepCount) steps / \(bigFmt(delegate.antigravity.reqs.reduce(0) { $0 + $1.total })) tok (last \(Int(w))s: \(bigFmt(agWindow.tokens)) tok)\(delegate.antigravity.lastIssue.map { " — \($0)" } ?? "")")
        print("output (last \(Int(w))s): \(r.all.completion / w) tok/s  new: \(r.all.fresh / w)  total: \(r.all.tokens / w)")
        for (k, v) in r.groups.sorted(by: { $0.value.completion > $1.value.completion }) { print("  \(k): \(v.completion / w) tok/s out (total \(v.tokens / w))") }
        for (k, v) in r.groups2.sorted(by: { $0.value.completion > $1.value.completion }).prefix(5) { print("  model \(k): \(v.completion / w) tok/s out (total \(v.tokens / w))") }
        print("models (last \(Int(w))s): \(r.groups2.count) distinct · top \(r.groups2.values.max(by: { $0.completion < $1.completion }).map { $0.completion / w } ?? 0) tok/s")
        let five = rates.five
        print("5 min: \(five.completion / 300) tok/s out avg")
        print("burn headline (uncached in + out): \(r.all.fresh / w) tok/s")
        print("spend (last \(Int(w))s): \(r.all.spend / w) $/s  5-min: \(five.spend / 300) $/s")
        if let age = window.logAge { print("log lag: \(Int(age))s") }
        if window.hasRecentLogs {
            print("live window: end \(window.end.timeIntervalSince1970) span \(window.span)s")
            print("live output: \(rates.output) tok/s")
            print("live rows: \(rates.totals.all.rowCount)")
        } else {
            print("live window: no recent logs")
        }
        print("menu bar: \(delegate.item.button?.title ?? "(unavailable)")")
        print("history: \(delegate.history.days.count) days tracked · all time \(bigFmt(delegate.history.totalTokens)) tok · $\(String(format: "%.2f", delegate.history.totalSpend))")
        let hchart = delegate.history.chart(delegate.summarySpan)
        if !hchart.bars.isEmpty { print("  [\(delegate.summarySpan.rawValue)] \(hchart.bars)") }
        if !hchart.caption.isEmpty { print("  \(hchart.caption)") }
        if !hchart.summary.isEmpty { print("  \(hchart.summary) | \(hchart.peak)") }
        let hsrc = delegate.history.sourceLines(delegate.summarySpan)
        if !hsrc.isEmpty {
            print("by source (\(delegate.summarySpan.rawValue)):")
            for s in hsrc {
                print("  \(s.name): \(bigFmt(s.tokens)) tok · \(money(s.spend))")
            }
        } else if !r.groups.isEmpty {
            print("by source (last \(Int(w))s):")
            for (k, v) in r.groups.sorted(by: { $0.value.tokens > $1.value.tokens }).prefix(3) {
                print("  \(k): \(bigFmt(v.tokens)) tok · \(money(v.spend))")
            }
        }
        if !delegate.history.days.isEmpty {
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = TimeZone(identifier: "UTC")!
            let key = HistoryStore.dayKey.string(from: cal.startOfDay(for: window.now))
            if let rec = delegate.history.days[key], rec.tokens != 0 || rec.spend != 0 || rec.requests != 0 || rec.localTokens != 0 {
                print("day: \(bigFmt(rec.tokens + rec.localTokens)) tok · $\(String(format: "%.2f", rec.spend)) · \(Int(rec.requests)) reqs")
                if let by = rec.bySource, !by.isEmpty {
                    for (name, st) in by.sorted(by: { $0.value.t > $1.value.t }).prefix(5) {
                        print("  day source \(name): \(bigFmt(st.t)) tok · \(money(st.s))")
                    }
                }
                if !rec.models.isEmpty {
                    for m in rec.models.sorted(by: { $0.spend > $1.spend }).prefix(5) {
                        print("  day model \(m.name): \(bigFmt(m.tokens)) tok · \(money(m.spend))")
                    }
                }
            }
        }
        exit(0)
    }
}
app.run()
