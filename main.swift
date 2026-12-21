import AppKit
import IOKit
import CryptoKit
import ImageIO
import UniformTypeIdentifiers
import WebKit
import ServiceManagement
import SQLite3
import UserNotifications

// MARK: - Config

enum Config {
    static let isCLIMode: Bool = CommandLine.arguments.contains("--once")
        || CommandLine.arguments.contains("--once-fast")
        || CommandLine.arguments.contains("--export-csv")

    static var homeDir: String {
        let env = ProcessInfo.processInfo.environment["TOKENBURN_HOME"] ?? ""
        return env.isEmpty ? NSHomeDirectory() : env
    }
    static func expandPath(_ raw: String) -> String {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s == "~" { return homeDir }
        if s.hasPrefix("~/") { return homeDir + String(s.dropFirst(1)) }
        return (s as NSString).expandingTildeInPath
    }
    static var appSupportDir: URL {
        if let env = ProcessInfo.processInfo.environment["TOKENBURN_HOME"], !env.isEmpty {
            return URL(fileURLWithPath: env, isDirectory: true)
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    }
    static let defaults: UserDefaults = {
        if let suite = ProcessInfo.processInfo.environment["TOKENBURN_DEFAULTS_SUITE"], !suite.isEmpty,
           let ud = UserDefaults(suiteName: suite) {
            return ud
        }
        return UserDefaults.standard
    }()
    /// Persisted summary period (HistoryStore.Span raw value).
    static let historyRangeKey = "historyRange"
    /// Persisted burn-spike alert toggle.
    static let spikeAlertsKey = "spikeAlerts"
    /// Persisted popover theme (TBTheme raw value; default litellm-light).
    static let themeKey = "theme"
    /// User-toggleable privacy presentation mode (masked aliases/models/gateways/projects).
    static let privacyKey = "privacyMode"
    /// v2.4 prototype: LiteLLM-style double-ring card chrome + flow chip (default on; env TOKENBURN_ENHANCED=0|1 overrides).
    static let enhancedKey = "enhancedChrome"
    /// v2.4 prototype: opt-in Dynamic Island / notch pill (default off).
    static let notchKey = "notchIsland"
    /// Persisted proxy query scope ("all" default, or "mine" to filter by /key/info user_id).
    static let scopeKey = "proxyScope"
    enum ProxyScope: String, CaseIterable {
        case all, mine
        var displayName: String {
            self == .all ? "All accessible logs (default)" : "Mine only (/key/info user_id)"
        }
        static var stored: ProxyScope {
            ProxyScope(rawValue: Config.defaults.string(forKey: Config.scopeKey) ?? "") ?? .all
        }
    }
    private static let userIDLock = NSLock()
    private static var _resolvedUserID: String?
    static var resolvedUserID: String? {
        get { userIDLock.lock(); defer { userIDLock.unlock() }; return _resolvedUserID }
        set { userIDLock.lock(); _resolvedUserID = newValue; userIDLock.unlock() }
    }
    private static var _resolvedKeyAlias: String?
    static var resolvedKeyAlias: String? {
        get { userIDLock.lock(); defer { userIDLock.unlock() }; return _resolvedKeyAlias }
        set { userIDLock.lock(); _resolvedKeyAlias = newValue; userIDLock.unlock() }
    }
    private static var _keyInfoResolved = false
    static var keyInfoResolved: Bool {
        get { userIDLock.lock(); defer { userIDLock.unlock() }; return _keyInfoResolved }
        set { userIDLock.lock(); _keyInfoResolved = newValue; userIDLock.unlock() }
    }
    static func resetResolvedIdentity() {
        userIDLock.lock()
        _resolvedUserID = nil
        _resolvedKeyAlias = nil
        _keyInfoResolved = false
        userIDLock.unlock()
    }
    static var scopedKeyAlias: String? {
        guard ProxyScope.stored == .mine, let a = resolvedKeyAlias, !a.isEmpty else { return nil }
        return a
    }
    /// Active user_id filter when ProxyScope is .mine and /key/info provided a user_id.
    static var scopedUserID: String? {
        guard ProxyScope.stored == .mine, let uid = resolvedUserID, !uid.isEmpty else { return nil }
        return uid
    }
    static let defaultBaseURL = "http://localhost:4000"
    /// True when a parsed base URL is acceptable: http/https with a host, and no
    /// credentials (user:pass@host), query string, or fragment. Credentials would leak
    /// into logs and error surfaces, and a query/fragment would corrupt the paths and
    /// query items every fetch appends to this base.
    static func isCleanBaseURL(_ comps: URLComponents) -> Bool {
        guard let scheme = comps.scheme?.lowercased(), scheme == "http" || scheme == "https",
              !(comps.host ?? "").isEmpty else { return false }
        return comps.user == nil && comps.password == nil
            && comps.query == nil && comps.fragment == nil
    }
    /// Non-nil when an explicit `baseURL` override is malformed (no http/https scheme,
    /// no host, or credentials/query/fragment present): the override is ignored and this
    /// text is shown in the menu until fixed.
    static var baseURLWarning: String? {
        let s = (defaults.string(forKey: "baseURL") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        guard let comps = URLComponents(string: s), isCleanBaseURL(comps)
        else { return "baseURL override \"\(s)\" is not a clean http/https URL — using default proxy" }
        return nil
    }
    /// Durable 429 deadline shared by every LiteLLM surface (fast poll, deep sweep,
    /// forced refresh, key-info, history). Any 429 stamps it; every surface gates on it
    /// until it elapses, and a forced refresh never clears it — a manual refresh cannot
    /// outrun a server-issued rate limit. Read/written on the main queue only.
    static var litellm429Until = Date.distantPast
    /// Parses an HTTP Retry-After value: delta-seconds ("30") or an HTTP-date
    /// ("Wed, 21 Oct 2026 07:28:00 GMT"). Returns the wait in seconds from `now`, or
    /// nil when absent, unparseable, non-numeric-negative, or already in the past —
    /// callers apply their own fallback and clamp.
    static func parseRetryAfter(_ value: String?, now: Date) -> TimeInterval? {
        guard let v = value?.trimmingCharacters(in: .whitespaces), !v.isEmpty else { return nil }
        if let s = Double(v), s.isFinite, s >= 0 { return s }
        if let d = retryAfterHTTPDate.date(from: v), d > now {
            return ceil(d.timeIntervalSince(now))
        }
        return nil
    }
    private static let retryAfterHTTPDate: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return f
    }()
    /// Records a 429 in the shared durable deadline and returns the wait applied
    /// (Retry-After delta/HTTP-date, else `fallback`, clamped to [2, 120]).
    @discardableResult
    static func note429(_ resp: URLResponse?, fallback: TimeInterval = 10) -> TimeInterval {
        let http = resp as? HTTPURLResponse
        let now = Date()
        let wait = min(120, max(2, parseRetryAfter(http?.value(forHTTPHeaderField: "Retry-After"), now: now) ?? fallback))
        let until = now.addingTimeInterval(wait)
        if Thread.isMainThread {
            if until > litellm429Until { litellm429Until = until }
        } else {
            DispatchQueue.main.async { [until] in
                if until > litellm429Until { litellm429Until = until }
            }
        }
        return wait
    }
    private static let directProviderHosts: Set<String> = [
        "api.openai.com", "api.anthropic.com", "generativelanguage.googleapis.com",
        "api.x.ai", "openrouter.ai", "api.deepseek.com", "api.groq.com",
        "api.together.xyz", "api.fireworks.ai", "api.mistral.ai", "api.perplexity.ai",
        "api.cerebras.ai", "api.cohere.ai", "opencode.ai"
    ]
    private static let nonLiteLLMLocalPorts: Set<Int> = [11434, 1234] // Ollama, LM Studio
    private static func isDirectProviderHost(_ host: String) -> Bool {
        if directProviderHosts.contains(host) { return true }
        if host.hasSuffix(".openai.azure.com") || host.hasSuffix(".services.ai.azure.com")
            || host.hasSuffix(".amazonaws.com") { return true }
        return false
    }
    static func stripProxyEndpointSuffixes(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") { s.removeLast() }
        for suffix in ["/v1/chat/completions", "/chat/completions", "/v1/messages", "/messages", "/v1/responses", "/v1"] {
            if s.lowercased().hasSuffix(suffix) {
                s = String(s.dropLast(suffix.count))
                break
            }
        }
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }
    static func isSameProxyEndpoint(_ rawURL: String, as proxyBase: String = Config.baseURL) -> Bool {
        let aStr = stripProxyEndpointSuffixes(rawURL)
        let bStr = stripProxyEndpointSuffixes(proxyBase)
        guard let a = URLComponents(string: aStr), let b = URLComponents(string: bStr),
              let ahRaw = a.host?.lowercased(), let bhRaw = b.host?.lowercased() else { return false }
        func normHost(_ h: String) -> String {
            (h == "localhost" || h == "127.0.0.1" || h == "::1" || h == "[::1]") ? "loopback" : h
        }
        func effPort(_ c: URLComponents) -> Int {
            if let p = c.port { return p }
            return (c.scheme?.lowercased() == "https") ? 443 : 80
        }
        return normHost(ahRaw) == normHost(bhRaw) && effPort(a) == effPort(b)
    }
    private static func normalizeProxyCandidate(_ raw: String) -> String? {
        let s = stripProxyEndpointSuffixes(raw)
        guard !s.isEmpty,
              let comps = URLComponents(string: s),
              let scheme = comps.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = comps.host?.lowercased(), !host.isEmpty,
              !isDirectProviderHost(host) else { return nil }
        if (host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "[::1]"),
           let port = comps.port, nonLiteLLMLocalPorts.contains(port) {
            return nil
        }
        return s
    }

    struct ProxyDiscovery {
        let baseURL: String?
        let apiKey: String?
        let origin: String?
        let hasExplicitLiteLLMKey: Bool
    }

    private static let baseURLLock = NSLock()
    private static var _localDefaultAlive = false
    static var localDefaultAlive: Bool {
        get { baseURLLock.lock(); defer { baseURLLock.unlock() }; return _localDefaultAlive }
        set {
            baseURLLock.lock()
            let changed = (_localDefaultAlive != newValue)
            _localDefaultAlive = newValue
            if changed { cachedDiscovery = nil }
            baseURLLock.unlock()
        }
    }
    private static var cachedDiscovery: (result: ProxyDiscovery, checkedAt: TimeInterval, home: String, explicitURL: String, explicitEnv: String)?

    private static var dotenvCandidates: [String] {
        let home = homeDir
        return [
            home + "/.config/tokenburn/.env",
            home + "/.litellm/.env",
            home + "/.config/litellm/.env",
            home + "/litellm/.env",
            home + "/.env",
            home + "/.hermes/.env"
        ]
    }

    private static var shellProfileCandidates: [String] {
        let home = homeDir
        return [
            home + "/.zshrc",
            home + "/.zprofile",
            home + "/.bashrc",
            home + "/.bash_profile"
        ]
    }

    /// Resolves a raw token/key value from a harness config file, expanding `$VAR` or `${VAR}`
    /// references against process env, `.env` files, and static shell profile exports without
    /// executing a shell. Rejects unexpanded `$...` placeholders.
    private static func resolveKeyCandidate(_ raw: String?, files: [String]) -> String? {
        guard var s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        if (s.hasPrefix("\"") && s.hasSuffix("\"")) || (s.hasPrefix("'") && s.hasSuffix("'")), s.count >= 2 {
            s = String(s.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !s.isEmpty else { return nil }
        if s.hasPrefix("$") {
            var varName = String(s.dropFirst())
            if varName.hasPrefix("{") && varName.hasSuffix("}") && varName.count >= 2 {
                varName = String(varName.dropFirst().dropLast())
            }
            let validName = !varName.isEmpty && varName.unicodeScalars.allSatisfy {
                ($0.value >= 0x30 && $0.value <= 0x39) || ($0.value >= 0x41 && $0.value <= 0x5A)
                || ($0.value >= 0x61 && $0.value <= 0x7A) || $0.value == 0x5F
            }
            guard validName else { return nil }
            if let envVal = ProcessInfo.processInfo.environment[varName]?.trimmingCharacters(in: .whitespacesAndNewlines), !envVal.isEmpty {
                return envVal
            }
            for f in files {
                if let val = envValue([varName], from: f) { return val }
            }
            return nil
        }
        return s
    }

    private static func discoverFromClaude(home: String, lookupFiles: [String]) -> (url: String, key: String?, origin: String)? {
        let path = home + "/.claude/settings.json"
        guard let data = FileManager.default.contents(atPath: path),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let env = obj["env"] as? [String: Any],
              let rawBase = env["ANTHROPIC_BASE_URL"] as? String,
              let url = normalizeProxyCandidate(rawBase) else { return nil }
        let rawKey = (env["ANTHROPIC_AUTH_TOKEN"] as? String) ?? (env["ANTHROPIC_API_KEY"] as? String)
        return (url, resolveKeyCandidate(rawKey, files: lookupFiles), "~/.claude/settings.json")
    }

    private static func discoverFromFactory(home: String, lookupFiles: [String]) -> (url: String, key: String?, origin: String)? {
        for rel in ["/.factory/settings.json", "/.factory/config.json"] {
            let path = home + rel
            guard let data = FileManager.default.contents(atPath: path),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let models = obj["customModels"] as? [[String: Any]] else { continue }
            for m in models {
                let rawBase = (m["baseUrl"] as? String) ?? (m["base_url"] as? String) ?? ""
                guard let url = normalizeProxyCandidate(rawBase) else { continue }
                let rawKey = (m["apiKey"] as? String) ?? (m["api_key"] as? String)
                return (url, resolveKeyCandidate(rawKey, files: lookupFiles), "~" + rel)
            }
        }
        return nil
    }

    private static func discoverFromHermes(home: String, lookupFiles: [String]) -> (url: String, key: String?, origin: String)? {
        let path = home + "/.hermes/config.yaml"
        if let attrs = try? FileManager.default.attributesOfItem(atPath: path),
           let n = (attrs[.size] as? NSNumber)?.intValue, n > 2_000_000 { return nil }
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        var pendingURL: String?
        var pendingKey: String?
        func parseYAMLVal(_ line: String, after key: String) -> String? {
            guard line.hasPrefix(key) else { return nil }
            var rest = String(line.dropFirst(key.count)).trimmingCharacters(in: .whitespaces)
            guard rest.hasPrefix(":") else { return nil }
            rest = String(rest.dropFirst()).trimmingCharacters(in: .whitespaces)
            if let q = rest.first, q == "\"" || q == "'" {
                rest.removeFirst()
                if let end = rest.firstIndex(of: q) { rest = String(rest[..<end]) }
            } else if let c = rest.range(of: " #") ?? rest.range(of: "\t#") {
                rest = String(rest[..<c.lowerBound]).trimmingCharacters(in: .whitespaces)
            }
            return rest.isEmpty ? nil : rest
        }
        for raw in text.components(separatedBy: .newlines) {
            var line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("- ") { line = String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces) }
            if let u = parseYAMLVal(line, after: "base_url") ?? parseYAMLVal(line, after: "api_base") {
                if let prev = pendingURL, let pk = pendingKey {
                    return (prev, pk, "~/.hermes/config.yaml")
                }
                pendingURL = normalizeProxyCandidate(u)
                if let valid = pendingURL, let pk = pendingKey {
                    return (valid, pk, "~/.hermes/config.yaml")
                }
            } else if let k = parseYAMLVal(line, after: "api_key") {
                let resolved = resolveKeyCandidate(k, files: lookupFiles)
                if let valid = pendingURL, resolved != nil {
                    return (valid, resolved, "~/.hermes/config.yaml")
                }
                pendingKey = resolved
            }
        }
        if let valid = pendingURL { return (valid, pendingKey, "~/.hermes/config.yaml") }
        return nil
    }

    private static func discoverFromCodex(home: String, lookupFiles: [String]) -> (url: String, key: String?, origin: String)? {
        let path = home + "/.codex/config.toml"
        if let attrs = try? FileManager.default.attributesOfItem(atPath: path),
           let n = (attrs[.size] as? NSNumber)?.intValue, n > 1_000_000 { return nil }
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        var secURL: String?
        var secKey: String?
        var secEnvKey: String?
        func finalizeSection() -> (url: String, key: String?, origin: String)? {
            guard let u = secURL else { return nil }
            let k = secKey ?? secEnvKey.flatMap { resolveKeyCandidate("$" + $0, files: lookupFiles) }
            return (u, k, "~/.codex/config.toml")
        }
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("[") && line.hasSuffix("]") {
                if let hit = finalizeSection() { return hit }
                secURL = nil; secKey = nil; secEnvKey = nil
                continue
            }
            guard let eq = line.firstIndex(of: "=") else { continue }
            let lhs = line[..<eq].trimmingCharacters(in: .whitespaces)
            var rhs = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            if let q = rhs.first, q == "\"" || q == "'" {
                rhs.removeFirst()
                if let end = rhs.firstIndex(of: q) { rhs = String(rhs[..<end]) }
            } else if let c = rhs.range(of: " #") ?? rhs.range(of: "\t#") {
                rhs = String(rhs[..<c.lowerBound]).trimmingCharacters(in: .whitespaces)
            }
            if lhs == "base_url" { secURL = normalizeProxyCandidate(rhs) }
            else if lhs == "api_key" { secKey = resolveKeyCandidate(rhs, files: lookupFiles) }
            else if lhs == "env_key" && !rhs.isEmpty { secEnvKey = rhs }
        }
        return finalizeSection()
    }

    private static func discoverFromOtherHarnesses(home: String, lookupFiles: [String]) -> (url: String, key: String?, origin: String)? {
        // OpenCode (~/.config/opencode/opencode.json)
        let ocPath = home + "/.config/opencode/opencode.json"
        if let data = FileManager.default.contents(atPath: ocPath),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let providers = obj["provider"] as? [String: Any] {
            for (_, val) in providers {
                guard let p = val as? [String: Any],
                      let opts = p["options"] as? [String: Any],
                      let rawBase = (opts["baseURL"] as? String) ?? (opts["baseUrl"] as? String),
                      let url = normalizeProxyCandidate(rawBase) else { continue }
                let key = resolveKeyCandidate(opts["apiKey"] as? String, files: lookupFiles)
                return (url, key, "~/.config/opencode/opencode.json")
            }
        }
        // Continue (~/.continue/config.json)
        let contPath = home + "/.continue/config.json"
        if let data = FileManager.default.contents(atPath: contPath),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let models = obj["models"] as? [[String: Any]] {
            for m in models {
                guard let rawBase = (m["apiBase"] as? String) ?? (m["baseUrl"] as? String),
                      let url = normalizeProxyCandidate(rawBase) else { continue }
                let key = resolveKeyCandidate(m["apiKey"] as? String, files: lookupFiles)
                return (url, key, "~/.continue/config.json")
            }
        }
        // Aider (~/.aider.conf.yml)
        let aiderPath = home + "/.aider.conf.yml"
        if let rawBase = envValue(["openai-api-base"], from: aiderPath) ?? yamlSimpleValue("openai-api-base", from: aiderPath),
           let url = normalizeProxyCandidate(rawBase) {
            let rawKey = envValue(["openai-api-key"], from: aiderPath) ?? yamlSimpleValue("openai-api-key", from: aiderPath)
            return (url, resolveKeyCandidate(rawKey, files: lookupFiles), "~/.aider.conf.yml")
        }
        return nil
    }

    private static func yamlSimpleValue(_ key: String, from path: String) -> String? {
        if let attrs = try? FileManager.default.attributesOfItem(atPath: path),
           let n = (attrs[.size] as? NSNumber)?.intValue, n > 1_000_000 { return nil }
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.hasPrefix(key) else { continue }
            var rest = String(line.dropFirst(key.count)).trimmingCharacters(in: .whitespaces)
            guard rest.hasPrefix(":") else { continue }
            rest = String(rest.dropFirst()).trimmingCharacters(in: .whitespaces)
            if let q = rest.first, q == "\"" || q == "'" {
                rest.removeFirst()
                if let end = rest.firstIndex(of: q) { rest = String(rest[..<end]) }
            }
            if !rest.isEmpty { return rest }
        }
        return nil
    }

    static func proxyDiscovery() -> ProxyDiscovery {
        let now = ProcessInfo.processInfo.systemUptime
        let home = homeDir
        let explicitURL = (defaults.string(forKey: "baseURL") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let explicitEnv = (defaults.string(forKey: "envFile") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        baseURLLock.lock()
        if let c = cachedDiscovery,
           c.home == home, c.explicitURL == explicitURL, c.explicitEnv == explicitEnv,
           (now - c.checkedAt) < 2.0 {
            let res = c.result
            baseURLLock.unlock()
            return res
        }
        baseURLLock.unlock()

        let procEnv = ProcessInfo.processInfo.environment
        let dotenvs = explicitEnv.isEmpty ? dotenvCandidates : [expandPath(explicitEnv)] + dotenvCandidates
        let shells = shellProfileCandidates
        let allLookupFiles = dotenvs + shells

        func firstEnv(_ names: Set<String>, in files: [String]) -> (val: String, file: String)? {
            for f in files {
                if let v = envValue(names, from: f) { return (v, f) }
            }
            return nil
        }

        // 1. Explicit LiteLLM key (from explicit envFile, process env, .env files, or shell profiles)
        var explicitLiteLLMKey: String?
        if !explicitEnv.isEmpty {
            explicitLiteLLMKey = keyFromFile(expandPath(explicitEnv))
                ?? procEnv["LITELLM_API_KEY"]
                ?? procEnv["LITELLM_MASTER_KEY"]
        } else {
            explicitLiteLLMKey = procEnv["LITELLM_API_KEY"]
                ?? procEnv["LITELLM_MASTER_KEY"]
                ?? firstEnv(["LITELLM_API_KEY", "LITELLM_MASTER_KEY"], in: dotenvs)?.val
                ?? firstEnv(["LITELLM_API_KEY", "LITELLM_MASTER_KEY"], in: shells)?.val
        }

        // 2. Discover proxy baseURL + paired key across env, .env, AI harnesses, and shell profiles
        var foundURL: String?
        var pairedKey: String?
        var foundOrigin: String?

        // 2a. Explicit LITELLM_BASE_URL / LITELLM_PROXY_URL in process env or .env files
        let rawLiteURL = procEnv["LITELLM_BASE_URL"]
            ?? procEnv["LITELLM_PROXY_URL"]
            ?? firstEnv(["LITELLM_BASE_URL", "LITELLM_PROXY_URL"], in: dotenvs)?.val
        if let raw = rawLiteURL?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            let trimmed = stripProxyEndpointSuffixes(raw)
            if let comps = URLComponents(string: trimmed),
               let sc = comps.scheme?.lowercased(), (sc == "http" || sc == "https"),
               !(comps.host ?? "").isEmpty {
                foundURL = trimmed
                foundOrigin = "LITELLM_BASE_URL"
            }
        }

        // 2b. Non-direct OPENAI_BASE_URL / ANTHROPIC_BASE_URL in process env or .env files
        if foundURL == nil {
            let envOpenAI = procEnv["OPENAI_BASE_URL"] ?? firstEnv(["OPENAI_BASE_URL"], in: dotenvs)?.val
            if let raw = envOpenAI, let norm = normalizeProxyCandidate(raw) {
                foundURL = norm
                pairedKey = procEnv["OPENAI_API_KEY"] ?? firstEnv(["OPENAI_API_KEY"], in: dotenvs)?.val
                foundOrigin = "OPENAI_BASE_URL"
            }
        }
        if foundURL == nil {
            let envAnth = procEnv["ANTHROPIC_BASE_URL"] ?? firstEnv(["ANTHROPIC_BASE_URL"], in: dotenvs)?.val
            if let raw = envAnth, let norm = normalizeProxyCandidate(raw) {
                foundURL = norm
                pairedKey = procEnv["ANTHROPIC_AUTH_TOKEN"] ?? procEnv["ANTHROPIC_API_KEY"]
                    ?? firstEnv(["ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_API_KEY"], in: dotenvs)?.val
                foundOrigin = "ANTHROPIC_BASE_URL"
            }
        }

        // 2c. AI Harnesses: Claude Code, Factory Droid, Hermes, Codex, OpenCode, Continue, Aider
        let harnessDiscoveries: [() -> (url: String, key: String?, origin: String)?] = [
            { discoverFromClaude(home: home, lookupFiles: allLookupFiles) },
            { discoverFromFactory(home: home, lookupFiles: allLookupFiles) },
            { discoverFromHermes(home: home, lookupFiles: allLookupFiles) },
            { discoverFromCodex(home: home, lookupFiles: allLookupFiles) },
            { discoverFromOtherHarnesses(home: home, lookupFiles: allLookupFiles) }
        ]
        if foundURL == nil {
            for probe in harnessDiscoveries {
                if let hit = probe() {
                    foundURL = hit.url
                    pairedKey = hit.key
                    foundOrigin = hit.origin
                    break
                }
            }
        } else if explicitLiteLLMKey == nil && pairedKey == nil {
            // URL was set via LITELLM_BASE_URL without a .env key: borrow matching harness key if pointing at same proxy!
            for probe in harnessDiscoveries {
                if let hit = probe(), let k = hit.key, let u = foundURL, isSameProxyEndpoint(hit.url, as: u) {
                    pairedKey = k
                    break
                }
            }
        }

        // 2d. macOS Shell Profiles (~/.zshrc, ~/.zprofile, ~/.bashrc, ~/.bash_profile) for GUI launches
        if foundURL == nil {
            if let raw = firstEnv(["LITELLM_BASE_URL", "LITELLM_PROXY_URL"], in: shells)?.val {
                let trimmed = stripProxyEndpointSuffixes(raw)
                if let comps = URLComponents(string: trimmed),
                   let sc = comps.scheme?.lowercased(), (sc == "http" || sc == "https"),
                   !(comps.host ?? "").isEmpty {
                    foundURL = trimmed
                    foundOrigin = "shell profile"
                }
            }
        }
        if foundURL == nil {
            if let hit = firstEnv(["OPENAI_BASE_URL"], in: shells), let norm = normalizeProxyCandidate(hit.val) {
                foundURL = norm
                pairedKey = firstEnv(["OPENAI_API_KEY"], in: shells)?.val
                foundOrigin = (hit.file as NSString).lastPathComponent
            }
        }
        if foundURL == nil {
            if let hit = firstEnv(["ANTHROPIC_BASE_URL"], in: shells), let norm = normalizeProxyCandidate(hit.val) {
                foundURL = norm
                pairedKey = firstEnv(["ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_API_KEY"], in: shells)?.val
                foundOrigin = (hit.file as NSString).lastPathComponent
            }
        }

        // 3. Final key selection: never send a bare direct OPENAI_API_KEY to unconfigured localhost:4000!
        let proxyIntended = !explicitURL.isEmpty || foundURL != nil || explicitLiteLLMKey != nil
        let finalKey: String?
        if !explicitEnv.isEmpty {
            finalKey = explicitLiteLLMKey
                ?? (proxyIntended ? (pairedKey ?? procEnv["OPENAI_API_KEY"] ?? envValue(["OPENAI_API_KEY", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_API_KEY"], from: expandPath(explicitEnv))) : nil)
        } else if let lk = explicitLiteLLMKey {
            finalKey = lk
        } else if let pk = pairedKey {
            finalKey = pk
        } else if proxyIntended {
            finalKey = procEnv["OPENAI_API_KEY"]
                ?? procEnv["ANTHROPIC_AUTH_TOKEN"]
                ?? procEnv["ANTHROPIC_API_KEY"]
                ?? firstEnv(["OPENAI_API_KEY", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_API_KEY"], in: allLookupFiles)?.val
        } else {
            finalKey = nil
        }

        let res = ProxyDiscovery(
            baseURL: foundURL,
            apiKey: finalKey,
            origin: foundOrigin,
            hasExplicitLiteLLMKey: explicitLiteLLMKey != nil
        )
        baseURLLock.lock()
        cachedDiscovery = (res, now, home, explicitURL, explicitEnv)
        baseURLLock.unlock()
        return res
    }

    /// True when the user configured a LiteLLM proxy OR TokenBurn auto-discovered one from
    /// any AI harness / env / shell profile (or detected a live local LiteLLM on :4000).
    /// When false, TokenBurn runs in zero-error Local-Only Mode tracking local AI harnesses.
    static var hasConfiguredProxy: Bool {
        let explicit = (defaults.string(forKey: "baseURL") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !explicit.isEmpty { return true }
        let d = proxyDiscovery()
        return d.baseURL != nil || d.hasExplicitLiteLLMKey || localDefaultAlive
    }

    static var discoveredOrigin: String? {
        proxyDiscovery().origin
    }

    static var autoDetectedBaseURL: String {
        proxyDiscovery().baseURL ?? defaultBaseURL
    }

    static var baseURL: String {
        let explicit = (defaults.string(forKey: "baseURL") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !explicit.isEmpty {
            let trimmed = stripProxyEndpointSuffixes(explicit)
            guard let comps = URLComponents(string: trimmed), isCleanBaseURL(comps) else {
                return defaultBaseURL
            }
            return trimmed
        }
        return autoDetectedBaseURL
    }

    /// Validates a user-entered base URL. Returns the canonical string to store
    /// (whitespace trimmed, trailing slashes and /v1 endpoint suffixes stripped), or nil plus a human-readable
    /// reason. Empty input is valid and canonicalizes to "" — Config.baseURL then
    /// applies auto-discovery / built-in default. Rejects interior whitespace and control
    /// characters; requires http/https with a non-empty host; rejects credentials
    /// (user:pass@host), query strings and fragments — they would leak secrets to log
    /// surfaces or corrupt the request paths built from this base. Never logs the value.
    static func validateBaseURL(_ raw: String) -> (url: String?, reason: String?) {
        let trimmedInput = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedInput.isEmpty { return ("", nil) }
        if trimmedInput.unicodeScalars.contains(where: { $0.properties.isWhitespace || $0.value < 0x20 || $0.value == 0x7F }) {
            return (nil, "Base URL contains whitespace or control characters")
        }
        let s = stripProxyEndpointSuffixes(trimmedInput)
        guard let comps = URLComponents(string: s) else {
            return (nil, "Base URL must be an http:// or https:// URL with a host")
        }
        guard let scheme = comps.scheme?.lowercased(), scheme == "http" || scheme == "https",
              !(comps.host ?? "").isEmpty else {
            return (nil, "Base URL must be an http:// or https:// URL with a host")
        }
        if comps.user != nil || comps.password != nil {
            return (nil, "Base URL must not include user:password credentials")
        }
        if comps.query != nil {
            return (nil, "Base URL must not include a query string (?…)")
        }
        if comps.fragment != nil {
            return (nil, "Base URL must not include a fragment (#…)")
        }
        return (s, nil)
    }
    /// Reads a single `KEY=VALUE` entry from an env file, tolerating a UTF-8 BOM,
    /// `export ` prefixes, surrounding quotes (single or double), surrounding
    /// whitespace, and comment lines. Missing, unreadable, oversized (>8 MB), and
    /// empty-value cases yield nil. The value is only ever returned in memory — this
    /// helper never prints, logs, or stores it.
    static func keyFromFile(_ path: String) -> String? {
        return envValue(["LITELLM_API_KEY"], from: path)
            ?? envValue(["LITELLM_MASTER_KEY"], from: path)
    }

    /// Reads the first matching `KEY=VALUE` entry from an env file, tolerating UTF-8 BOM,
    /// `export ` prefixes, surrounding quotes, whitespace, and comments.
    static func envValue(_ names: Set<String>, from path: String) -> String? {
        if let attrs = try? FileManager.default.attributesOfItem(atPath: path),
           let n = (attrs[.size] as? NSNumber)?.intValue, n > 8_000_000 { return nil }
        guard var text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        if text.hasPrefix("\u{FEFF}") { text = String(text.dropFirst()) }   // UTF-8 BOM breaks hasPrefix
        for raw in text.components(separatedBy: .newlines) {
            var line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("export ") || line.hasPrefix("export\t") {
                line = String(line.dropFirst("export ".count)).trimmingCharacters(in: .whitespaces)
            }
            guard let eq = line.firstIndex(of: "=") else { continue }
            let name = line[..<eq].trimmingCharacters(in: .whitespaces)
            guard names.contains(name) else { continue }
            var v = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if let q = v.first, q == "\"" || q == "'" {
                v.removeFirst()
                if let end = v.firstIndex(of: q) { v = String(v[..<end]) }   // keep only the quoted span
            } else if let c = v.range(of: " #") ?? v.range(of: "\t#") {   // unquoted trailing comment
                v = String(v[..<c.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if !v.isEmpty { return v }
        }
        return nil
    }

    /// Writes or updates `LITELLM_API_KEY` inside `~/.config/tokenburn/.env` with 0700/0600 permissions,
    /// preserving any other existing lines in that file. Returns the written file path.
    @discardableResult
    static func writeAPIKeyToUserEnv(_ rawKey: String) throws -> String {
        let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let dir = homeDir + "/.config/tokenburn"
        let path = dir + "/.env"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var kept: [String] = []
        if let existing = try? String(contentsOfFile: path, encoding: .utf8) {
            for raw in existing.components(separatedBy: .newlines) {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                var check = trimmed
                if check.hasPrefix("export ") || check.hasPrefix("export\t") {
                    check = String(check.dropFirst("export ".count)).trimmingCharacters(in: .whitespaces)
                }
                if let eq = check.firstIndex(of: "=") {
                    let name = check[..<eq].trimmingCharacters(in: .whitespaces)
                    if name == "LITELLM_API_KEY" { continue }
                }
                kept.append(raw)
            }
            while kept.last?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true {
                kept.removeLast()
            }
        }
        let escaped = key.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        kept.append("LITELLM_API_KEY=\"\(escaped)\"")
        let out = kept.joined(separator: "\n") + "\n"
        try Data(out.utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        invalidateKeyCache()
        return path
    }

    /// File holding LITELLM_API_KEY=... (the key is read at runtime, never stored by this app).
    static var envFile: String {
        let s = defaults.string(forKey: "envFile") ?? ""
        if !s.isEmpty { return expandPath(s) }
        let home = homeDir
        let candidates = [
            home + "/.config/tokenburn/.env",
            home + "/.litellm/.env",
            home + "/.config/litellm/.env",
            home + "/litellm/.env",
            home + "/.env",
            home + "/.hermes/.env"
        ]
        if let withKey = candidates.first(where: { envFileHasAPIKey($0) }) { return withKey }
        if let existing = candidates.first(where: { FileManager.default.fileExists(atPath: $0) }) { return existing }
        return home + "/.env"
    }

    /// True when the env file at `path` contains a usable (non-empty) `keyName` entry.
    /// Presence only — the key value never leaves this function.
    static func envFileHasAPIKey(_ path: String) -> Bool {
        return keyFromFile(path) != nil
    }
    static let pollInterval: TimeInterval = 1       // LiteLLM active fast-poll cadence
    static let idlePollInterval: TimeInterval = 5   // Jittered cadence when idle & popover closed
    static let historyFetchInterval: TimeInterval = 300  // daily-aggregate refresh (single request)
    static let rateWindow: TimeInterval = 60      // headline tokens/sec window
    static let logLag: TimeInterval = 5           // LiteLLM writes logs a few seconds after a request ends
    /// Lag below this reads as fresh; above it the headline span stretches (tokens ÷ real
    /// span) and the bar prefixes "~" so a lagging rate is never mistaken for an instant one.
    static let graceLag: TimeInterval = 15
    static let maxLogAge: TimeInterval = 600
    static let wakeGrace: TimeInterval = 30
    static let streamBarFloor: Double = 0.5       // bar shows ⚡ above this output tok/s
    /// Fast-poll window (120s covers the 60s live rate window + lag with 2x headroom;
    /// long-running streams started earlier are picked up by the 3600s deep sweep).
    static let lookback: TimeInterval = 120
    static let deepLookback: TimeInterval = 3600  // periodic sweep deep enough for long-running requests
    static let deepEvery: TimeInterval = 120
    /// Max pages per deep sweep; user-tunable via `defaults write TokenBurn pageCap N`,
    /// clamped to 1...300 so a tampered value can't fan out thousands of requests.
    /// Re-read on every use (not cached at launch) so a preference change applies to
    /// the next deep sweep without relaunching.
    static var pageCap: Int {
        let v = Config.defaults.integer(forKey: "pageCap")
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
    /// Hourly-cost trigger: alerts when the live (or trailing 5-min) burn reaches this
    /// $/hr rate even while tok/s sits under the floor — a steady-state loop outlasting
    /// the rate heuristics still bills real money, so the money rate is its own trigger.
    static let spikeHourlyDollars: Double = 5.0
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

    static func invalidateKeyCache() {
        baseURLLock.lock()
        cachedDiscovery = nil
        baseURLLock.unlock()
    }

    static func apiKey() -> String? {
        return proxyDiscovery().apiKey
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

// MARK: - Lightweight Launch Auto-Updater

enum AutoUpdater {
    private static let defaultManifestURL = "https://tokenburn.neural-forge.io/downloads/version.json"
    private static let githubManifestURL = "https://github.com/TJCurnutte/tokenburn/releases/latest/download/version.json"
    private static let allowedHosts: Set<String> = [
        "tokenburn.neural-forge.io",
        "github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com",
        "raw.githubusercontent.com"
    ]
    private static let lock = NSLock()
    private static var isUpdating = false
    private static var dismissedBuild: Int = 0
    private static var periodicTimer: Timer?

    static func cacheBustedManifestURL(_ base: URL) -> URL {
        guard var comps = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return base }
        var items = comps.queryItems ?? []
        items.append(URLQueryItem(name: "t", value: String(Int(Date().timeIntervalSince1970))))
        comps.queryItems = items
        return comps.url ?? base
    }

    static func isAllowedDownloadURL(_ url: URL) -> Bool {
        if let testOverride = ProcessInfo.processInfo.environment["TOKENBURN_UPDATE_MANIFEST_URL"],
           !testOverride.isEmpty,
           let testHost = URL(string: testOverride)?.host?.lowercased(),
           (testHost == "127.0.0.1" || testHost == "localhost"),
           url.host?.lowercased() == testHost {
            return true
        }
        guard url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil, url.port == nil,
              let host = url.host?.lowercased(),
              allowedHosts.contains(host) else { return false }
        return true
    }

    static func isValidSHA256(_ raw: String) -> Bool {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard s.count == 64 else { return false }
        return s.unicodeScalars.allSatisfy { ($0.value >= 0x30 && $0.value <= 0x39) || ($0.value >= 0x61 && $0.value <= 0x66) }
    }

    private static var canWriteBundleInPlace: Bool {
        let bundlePath = Bundle.main.bundlePath
        let fm = FileManager.default
        let isSymlink = ((try? fm.attributesOfItem(atPath: bundlePath))?[.type] as? FileAttributeType) == .typeSymbolicLink
        return bundlePath.hasSuffix(".app")
            && !bundlePath.contains("/AppTranslocation/")
            && !isSymlink
            && fm.isWritableFile(atPath: (bundlePath as NSString).deletingLastPathComponent)
    }

    static func checkOnLaunchIfNeeded() {
        let env = ProcessInfo.processInfo.environment
        let testManifest = env["TOKENBURN_UPDATE_MANIFEST_URL"] ?? ""
        if env["TOKENBURN_NO_AUTOUPDATE"] == "1" { return }
        if testManifest.isEmpty && (env["TOKENBURN_HOME"] != nil || Config.isCLIMode) { return }
        let bundlePath = Bundle.main.bundlePath
        guard bundlePath.hasSuffix(".app") else { return }

        performCheck(bundlePath: bundlePath, delay: 1.5, interactive: false)
        if periodicTimer == nil, testManifest.isEmpty {
            let t = Timer.scheduledTimer(withTimeInterval: 12 * 3600, repeats: true) { _ in
                performCheck(bundlePath: bundlePath, delay: 0, interactive: false)
            }
            RunLoop.main.add(t, forMode: .common)
            periodicTimer = t
        }
    }

    static func checkManually() {
        let bundlePath = Bundle.main.bundlePath
        performCheck(bundlePath: bundlePath, delay: 0, interactive: true)
    }

    private static func showAlert(title: String, body: String) {
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            let a = NSAlert()
            a.messageText = title
            a.informativeText = body
            a.runModal()
        }
    }

    private static func performCheck(bundlePath: String, delay: TimeInterval, interactive: Bool) {
        let env = ProcessInfo.processInfo.environment
        let custom = env["TOKENBURN_UPDATE_MANIFEST_URL"] ?? ""
        let candidates: [URL] = !custom.isEmpty
            ? [URL(string: custom)].compactMap { $0 }
            : [URL(string: githubManifestURL), URL(string: defaultManifestURL)].compactMap { $0 }
        let validCandidates = candidates.filter { isAllowedDownloadURL($0) }
        guard !validCandidates.isEmpty else { return }
        let curVer = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0"
        let curBuild = Int((Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "0") ?? 0

        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) {
            lock.lock()
            if isUpdating {
                lock.unlock()
                if interactive { showAlert(title: "Update check in progress", body: "TokenBurn is already checking for or installing an update.") }
                return
            }
            isUpdating = true
            lock.unlock()
            fetchManifest(from: validCandidates, index: 0, curVer: curVer, curBuild: curBuild, bundlePath: bundlePath, interactive: interactive)
        }
    }

    private static func fetchManifest(from urls: [URL], index: Int, curVer: String, curBuild: Int, bundlePath: String, interactive: Bool) {
        guard index < urls.count else {
            lock.lock(); isUpdating = false; lock.unlock()
            if interactive { showAlert(title: "Update check failed", body: "Could not reach GitHub Releases. Check your connection and try again.") }
            return
        }
        let reqURL = cacheBustedManifestURL(urls[index])
        var req = URLRequest(url: reqURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 6)
        req.setValue("TokenBurn/\(curVer)", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200,
                  let finalManifestURL = http.url, isAllowedDownloadURL(finalManifestURL),
                  let data,
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let remoteSHA = obj["sha256"] as? String, isValidSHA256(remoteSHA),
                  let urlStr = obj["url"] as? String,
                  let zipURL = URL(string: urlStr), isAllowedDownloadURL(zipURL) else {
                if index + 1 < urls.count {
                    fetchManifest(from: urls, index: index + 1, curVer: curVer, curBuild: curBuild, bundlePath: bundlePath, interactive: interactive)
                } else {
                    lock.lock(); isUpdating = false; lock.unlock()
                    if interactive { showAlert(title: "Update check failed", body: "Could not reach GitHub Releases. Check your connection and try again.") }
                }
                return
            }
            let remoteBuild = (obj["build"] as? Int) ?? (obj["build"] as? String).flatMap(Int.init) ?? 0
            let remoteVer = (obj["version"] as? String) ?? ""
            let newerBuild = remoteBuild > curBuild
            let newerSemverSameBuild = (remoteBuild == curBuild && remoteBuild > 0
                && !remoteVer.isEmpty && remoteVer.compare(curVer, options: .numeric) == .orderedDescending)
            guard newerBuild || newerSemverSameBuild else {
                lock.lock(); isUpdating = false; lock.unlock()
                if interactive { showAlert(title: "TokenBurn is up to date", body: "You're running TokenBurn v\(curVer) (build \(curBuild)).") }
                return
            }
            // Headless automated self-upgrade test hook skips modal alert.
            if ProcessInfo.processInfo.environment["TOKENBURN_NO_RELAUNCH_OPEN"] == "1" {
                self.downloadAndInstall(zipURL: zipURL, expectedSHA: remoteSHA.lowercased(), bundlePath: bundlePath, interactive: interactive)
                return
            }
            lock.lock()
            let alreadyDismissed = (!interactive && remoteBuild > 0 && dismissedBuild == remoteBuild)
            lock.unlock()
            if alreadyDismissed {
                lock.lock(); isUpdating = false; lock.unlock()
                return
            }
            let displayVer = remoteVer.isEmpty ? "build \(remoteBuild)" : "v\(remoteVer)"
            DispatchQueue.main.async {
                NSApp.activate(ignoringOtherApps: true)
                let a = NSAlert()
                a.messageText = "TokenBurn \(displayVer) is available"
                a.informativeText = "You're currently running v\(curVer). Download and relaunch into \(displayVer) now?"
                a.addButton(withTitle: "Update & Relaunch")
                a.addButton(withTitle: "Later")
                if a.runModal() == .alertFirstButtonReturn {
                    let targetBundle: String
                    if canWriteBundleInPlace {
                        targetBundle = bundlePath
                    } else {
                        let userApps = Config.homeDir + "/Applications"
                        try? FileManager.default.createDirectory(atPath: userApps, withIntermediateDirectories: true)
                        targetBundle = userApps + "/TokenBurn.app"
                    }
                    DispatchQueue.global(qos: .userInitiated).async {
                        self.downloadAndInstall(zipURL: zipURL, expectedSHA: remoteSHA.lowercased(), bundlePath: targetBundle, interactive: true)
                    }
                } else {
                    self.lock.lock()
                    if remoteBuild > 0 { self.dismissedBuild = remoteBuild }
                    self.isUpdating = false
                    self.lock.unlock()
                }
            }
        }.resume()
    }

    private static func downloadAndInstall(zipURL: URL, expectedSHA: String, bundlePath: String, interactive: Bool = false) {
        let req = URLRequest(url: zipURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        URLSession.shared.downloadTask(with: req) { tmpFile, resp, _ in
            var relaunching = false
            defer {
                if !relaunching {
                    lock.lock(); isUpdating = false; lock.unlock()
                }
            }
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200,
                  let finalURL = http.url, isAllowedDownloadURL(finalURL),
                  let tmpFile else {
                if interactive { showAlert(title: "Update download failed", body: "Could not download the latest TokenBurn release from GitHub. Try again or run the 1-line installer in Terminal.") }
                return
            }
            let fm = FileManager.default
            let workDir = fm.temporaryDirectory.appendingPathComponent("tokenburn-update-\(UUID().uuidString)", isDirectory: true)
            defer { try? fm.removeItem(at: workDir) }
            do {
                try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
                let localZip = workDir.appendingPathComponent("TokenBurn.zip")
                try fm.moveItem(at: tmpFile, to: localZip)

                let zipData = try Data(contentsOf: localZip, options: .mappedIfSafe)
                let actualSHA = SHA256.hash(data: zipData).map { String(format: "%02x", $0) }.joined()
                guard actualSHA == expectedSHA else {
                    if interactive { showAlert(title: "Update Failed", body: "Downloaded update failed SHA-256 verification.") }
                    return
                }

                let unzipProc = Process()
                unzipProc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
                unzipProc.arguments = ["-xk", localZip.path, workDir.path]
                try unzipProc.run(); unzipProc.waitUntilExit()
                guard unzipProc.terminationStatus == 0 else {
                    if interactive { showAlert(title: "Update Failed", body: "Could not extract the downloaded update archive.") }
                    return
                }

                let newApp = workDir.appendingPathComponent("TokenBurn.app")
                let newPlistPath = newApp.appendingPathComponent("Contents/Info.plist").path
                guard fm.fileExists(atPath: newApp.path),
                      let plistData = fm.contents(atPath: newPlistPath),
                      let plist = (try? PropertyListSerialization.propertyList(from: plistData, format: nil)) as? [String: Any],
                      (plist["CFBundleIdentifier"] as? String) == "local.tokenburn" else {
                    if interactive { showAlert(title: "Update Failed", body: "Downloaded bundle is missing a valid TokenBurn Info.plist.") }
                    return
                }

                let xattrProc = Process()
                xattrProc.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
                xattrProc.arguments = ["-dr", "com.apple.quarantine", newApp.path]
                try? xattrProc.run(); xattrProc.waitUntilExit()

                let csProc = Process()
                csProc.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
                csProc.arguments = ["--verify", "--deep", "--strict", newApp.path]
                try csProc.run(); csProc.waitUntilExit()
                guard csProc.terminationStatus == 0 else {
                    if interactive { showAlert(title: "Update Failed", body: "Code signature verification failed on the downloaded update.") }
                    return
                }

                let bakPath = bundlePath + ".bak"
                if fm.fileExists(atPath: bakPath) {
                    try fm.removeItem(atPath: bakPath)
                }
                let hadExisting = fm.fileExists(atPath: bundlePath)
                if hadExisting {
                    try fm.moveItem(atPath: bundlePath, toPath: bakPath)
                }
                do {
                    try fm.moveItem(atPath: newApp.path, toPath: bundlePath)
                    if hadExisting { try? fm.removeItem(atPath: bakPath) }
                } catch {
                    if hadExisting { try? fm.moveItem(atPath: bakPath, toPath: bundlePath) }
                    if interactive { showAlert(title: "Update install failed", body: "Could not replace TokenBurn.app: \(error.localizedDescription)") }
                    return
                }
                try? fm.removeItem(at: workDir)

                relaunching = true
                let skipRelaunchOpen = ProcessInfo.processInfo.environment["TOKENBURN_NO_RELAUNCH_OPEN"] == "1"
                let oldPID = String(ProcessInfo.processInfo.processIdentifier)
                DispatchQueue.main.async {
                    (NSApp.delegate as? AppDelegate)?.prepareForRelaunch()
                    if !skipRelaunchOpen {
                        let relaunch = Process()
                        relaunch.executableURL = URL(fileURLWithPath: "/bin/sh")
                        relaunch.arguments = [
                            "-c",
                            "n=0; while kill -0 \"$1\" 2>/dev/null && [ \"$n\" -lt 60 ]; do sleep 0.05; n=$((n+1)); done; /usr/bin/open \"$2\"",
                            "--",
                            oldPID,
                            bundlePath
                        ]
                        try? relaunch.run()
                    }
                    exit(0)
                }
            } catch {
                if interactive { showAlert(title: "Update Failed", body: error.localizedDescription) }
                return
            }
        }.resume()
    }
}

func bigFmt(_ n: Double) -> String {
    // Thresholds sit just below the rounding boundary of the next unit so a value
    // never renders as "1000.0k" right before switching to "1.0M" (or "1000.00B" -> "1.00T").
    switch n {
    case 999_995_000_000_000...: return String(format: "%.2fP", n / 1_000_000_000_000_000)
    case 999_995_000_000...: return String(format: "%.2fT", n / 1_000_000_000_000)
    case 950_000_000...: return String(format: "%.2fB", n / 1_000_000_000)
    case 999_950...: return String(format: "%.1fM", n / 1_000_000)
    case 999.5...: return String(format: "%.1fk", n / 1_000)
    default: return String(format: "%.0f", n)
    }
}

// MARK: - Model

/// Explicit billing/cost provenance for usage records and aggregates.
enum CostSource: String, Codable, Hashable, CaseIterable {
    case billed
    case local
    case subscription
    case unknown
    case estimated
    case mixed

    static func combine(_ sources: Set<CostSource>) -> CostSource {
        if sources.isEmpty { return .unknown }
        if sources.count == 1, let only = sources.first { return only }
        return .mixed
    }
}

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
    /// Opaque session/task identifier from proxy metadata, if present. Populated only
    /// by the LiteLLM ingest; always a hashed digest, never a raw value, so a field
    /// that carries a secret can never reach the UI, history, or exports.
    var session: String = ""
    var id: String = ""
    var costSource: CostSource = .unknown
    var spendKnown: Bool = false
    var gateway: String = "primary"
    var sourceRequestId: String? = nil
    var total: Double { prompt + completion }
    var fresh: Double { max(prompt - cached, 0) + completion }  // uncached in + out

    func fractions(from: Date, to: Date) -> (f: Double, fo: Double)? {
        let upper = min(end, to)
        let overlap = upper.timeIntervalSince(max(start, from))
        let dur = end.timeIntervalSince(start)
        guard overlap > 0, dur > 0 else { return nil }
        let generationOverlap = max(0, upper.timeIntervalSince(max(genStart, from)))
        let genDur = end.timeIntervalSince(genStart)
        let fo = genDur > 0 ? (generationOverlap / genDur) : (overlap / dur)
        return (overlap / dur, fo)
    }
}

struct KeyBudgetInfo: Equatable {
    var spend: Double = 0
    var maxBudget: Double? = nil
    var budgetDuration: String? = nil
    var budgetResetAt: Date? = nil
    var rpmLimit: Int? = nil
    var tpmLimit: Int? = nil
    var userId: String? = nil
    var keyAlias: String? = nil
    var teamId: String? = nil
    var teamSpend: Double? = nil
    var teamMaxBudget: Double? = nil
    var teamRpmLimit: Int? = nil
    var teamTpmLimit: Int? = nil
    var modelSpend: [String: Double] = [:]
    var modelMaxBudget: [String: Double] = [:]

    var hasDisplayableQuota: Bool {
        (maxBudget ?? 0) > 0 || (rpmLimit ?? 0) > 0 || (tpmLimit ?? 0) > 0
            || (teamMaxBudget ?? 0) > 0 || !modelMaxBudget.isEmpty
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

// MARK: - Durable Privacy-Safe Unified Usage Ledger

struct LedgerEvent: Equatable {
    let id: String
    let channel: String          // "proxy", "antigravity", "factory_direct", "codex", "claude_code"
    let gateway: String          // "primary", "local", or secondary gateway name
    let scopeKey: String         // "all" or "mine:<hash>"
    let source: String           // sanitized display source label
    let model: String            // sanitized model label
    let start: Date
    let end: Date
    let genStart: Date
    let prompt: Double
    let completion: Double
    let cached: Double
    let spend: Double?           // nil when spend is unknown / unbilled; non-nil when billed spend is known
    let costSource: CostSource
    let sourceRequestId: String? // optional exact upstream request ID for conservative cross-source dedup

    var total: Double { prompt + completion }
    var dayUTC: String { HistoryStore.dayKey.string(from: start) }
}

struct DayLedgerAgg: Equatable {
    var proxyTokens: Double = 0
    var proxyCompletion: Double = 0
    var proxySpend: Double = 0
    var proxyBilledRows: Int = 0
    var proxyRequests: Double = 0
    var localTokens: Double = 0
    var localCompletion: Double = 0
    var localRequests: Double = 0
    var costSources: Set<CostSource> = []
}

struct BucketLedgerAgg: Equatable {
    var tokens: Double = 0
    var prompt: Double = 0
    var completion: Double = 0
    var cached: Double = 0
    var billedSpend: Double = 0
    var hasBilled: Bool = false
    var requests: Int = 0
    var ttftSum: Double = 0
    var ttftCount: Int = 0
    var costSources: Set<CostSource> = []

    var costSource: CostSource { CostSource.combine(costSources) }
}

/// Durable, privacy-safe SQLite unified usage ledger.
/// Stores only sanitized accounting metadata (stable IDs, timestamps, token counts,
/// optional billed spend, costSource, gateway, hashed scope). Never stores prompts,
/// completions, raw file paths, API keys, or raw user IDs.
final class UsageLedger {
    enum UpsertResult: Equatable {
        case inserted(LedgerEvent)
        case updated(old: LedgerEvent, new: LedgerEvent)
        case superseded(by: String)
        case unchanged
    }

    private let lock = NSLock()
    private var db: OpaquePointer?
    let fileURL: URL
    private let inMemory: Bool

    init(fileURL: URL = Config.appSupportDir.appendingPathComponent("TokenBurn/usage-ledger.sqlite"),
         allowPersist: Bool = false) {
        self.fileURL = fileURL
        self.inMemory = !allowPersist && Config.isCLIMode
        openAndInit()
    }

    deinit {
        lock.lock()
        if let db { sqlite3_close(db) }
        db = nil
        lock.unlock()
    }

    static func stableHash(_ raw: String) -> String {
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// Redaction patterns compiled once: sanitizeLabel runs per ledger event on up to
    /// three labels each, and per-call NSRegularExpression compilation showed up as
    /// main-thread cost on burst ingests and backfill reconciles.
    private static let labelRedactions: [NSRegularExpression] = [
        "(?i)Bearer\\s+[A-Za-z0-9._\\-]+",
        "sk-[A-Za-z0-9._\\-]{6,}",
        "(?i)(api_key|key|token)=[^&\\s]+",
    ].compactMap { try? NSRegularExpression(pattern: $0) }

    static func sanitizeLabel(_ raw: String, maxChars: Int = 64) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for rx in labelRedactions {
            s = rx.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "***")
        }
        s = s.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
        if s.count > maxChars { s = String(s.prefix(maxChars)) }
        return s.isEmpty ? "unknown" : s
    }

    static func sanitizeRequestId(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return String(trimmed.prefix(128))
    }

    private func openAndInit() {
        lock.lock()
        defer { lock.unlock() }
        let path: String
        if inMemory {
            path = ":memory:"
        } else {
            let dir = fileURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            path = fileURL.path
        }
        var conn: OpaquePointer?
        guard sqlite3_open_v2(path, &conn, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK,
              let conn else {
            if let conn { sqlite3_close(conn) }
            return
        }
        db = conn
        if !inMemory {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        }
        execLocked("""
        PRAGMA journal_mode=WAL;
        PRAGMA synchronous=NORMAL;
        PRAGMA busy_timeout=1500;
        CREATE TABLE IF NOT EXISTS usage_events (
            id TEXT PRIMARY KEY,
            channel TEXT NOT NULL,
            gateway TEXT NOT NULL,
            scope_key TEXT NOT NULL,
            source TEXT NOT NULL,
            model TEXT NOT NULL,
            start_ts REAL NOT NULL,
            end_ts REAL NOT NULL,
            gen_start_ts REAL NOT NULL,
            day_utc TEXT NOT NULL,
            prompt_tokens REAL NOT NULL,
            completion_tokens REAL NOT NULL,
            cached_tokens REAL NOT NULL,
            total_tokens REAL NOT NULL,
            spend REAL,
            cost_source TEXT NOT NULL,
            source_request_id TEXT,
            superseded_by TEXT,
            updated_at REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_events_day ON usage_events(day_utc, gateway, superseded_by);
        CREATE INDEX IF NOT EXISTS idx_events_end ON usage_events(end_ts DESC);
        CREATE INDEX IF NOT EXISTS idx_events_src_req ON usage_events(source_request_id) WHERE source_request_id IS NOT NULL;
        CREATE INDEX IF NOT EXISTS idx_events_source ON usage_events(source, day_utc);
        CREATE INDEX IF NOT EXISTS idx_events_model ON usage_events(model, day_utc);
        CREATE TABLE IF NOT EXISTS reconciled_days (
            day_utc TEXT NOT NULL,
            gateway TEXT NOT NULL,
            scope_key TEXT NOT NULL,
            auth_tokens REAL NOT NULL DEFAULT 0,
            auth_completion REAL NOT NULL DEFAULT 0,
            auth_spend REAL NOT NULL DEFAULT 0,
            auth_requests REAL NOT NULL DEFAULT 0,
            backfilled_at REAL,
            backfill_complete INTEGER NOT NULL DEFAULT 0,
            updated_at REAL NOT NULL,
            PRIMARY KEY (day_utc, gateway, scope_key)
        );
        """)
        if !inMemory {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path + "-wal")
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path + "-shm")
        }
    }

    private func execLocked(_ sql: String) {
        guard let db else { return }
        sqlite3_exec(db, sql, nil, nil, nil)
    }

    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func bindText(_ stmt: OpaquePointer?, _ idx: Int32, _ value: String?) {
        if let value {
            sqlite3_bind_text(stmt, idx, value, -1, Self.sqliteTransient)
        } else {
            sqlite3_bind_null(stmt, idx)
        }
    }

    private func colText(_ stmt: OpaquePointer?, _ idx: Int32) -> String? {
        guard sqlite3_column_type(stmt, idx) != SQLITE_NULL,
              let ptr = sqlite3_column_text(stmt, idx) else { return nil }
        return String(cString: ptr)
    }

    private func colOptDouble(_ stmt: OpaquePointer?, _ idx: Int32) -> Double? {
        guard sqlite3_column_type(stmt, idx) != SQLITE_NULL else { return nil }
        let v = sqlite3_column_double(stmt, idx)
        return v.isFinite ? v : nil
    }

    private func readEventRow(_ stmt: OpaquePointer?) -> LedgerEvent {
        let id = colText(stmt, 0) ?? ""
        let channel = colText(stmt, 1) ?? "proxy"
        let gateway = colText(stmt, 2) ?? "primary"
        let scopeKey = colText(stmt, 3) ?? "all"
        let source = colText(stmt, 4) ?? "unknown"
        let model = colText(stmt, 5) ?? "unknown"
        let start = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 6))
        let end = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 7))
        let genStart = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 8))
        let prompt = sqlite3_column_double(stmt, 9)
        let completion = sqlite3_column_double(stmt, 10)
        let cached = sqlite3_column_double(stmt, 11)
        let spend = colOptDouble(stmt, 12)
        let cs = CostSource(rawValue: colText(stmt, 13) ?? "") ?? .unknown
        let srcReqId = colText(stmt, 14)
        return LedgerEvent(id: id, channel: channel, gateway: gateway, scopeKey: scopeKey,
                           source: source, model: model, start: start, end: end, genStart: genStart,
                           prompt: prompt, completion: completion, cached: cached,
                           spend: spend, costSource: cs, sourceRequestId: srcReqId)
    }

    private func fetchEventLocked(id: String) -> LedgerEvent? {
        guard let db else { return nil }
        var stmt: OpaquePointer?
        let sql = """
        SELECT id, channel, gateway, scope_key, source, model, start_ts, end_ts, gen_start_ts,
               prompt_tokens, completion_tokens, cached_tokens, spend, cost_source, source_request_id
        FROM usage_events WHERE id = ? LIMIT 1
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, id)
        if sqlite3_step(stmt) == SQLITE_ROW {
            return readEventRow(stmt)
        }
        return nil
    }

    private func findProxyIdBySourceRequestIdLocked(_ reqId: String) -> String? {
        guard let db else { return nil }
        var stmt: OpaquePointer?
        let sql = "SELECT id FROM usage_events WHERE channel = 'proxy' AND source_request_id = ? LIMIT 1"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, reqId)
        if sqlite3_step(stmt) == SQLITE_ROW {
            return colText(stmt, 0)
        }
        return nil
    }

    private func markLocalSupersededByProxyLocked(sourceRequestId: String, proxyId: String) {
        guard let db else { return }
        var stmt: OpaquePointer?
        let sql = "UPDATE usage_events SET superseded_by = ?, updated_at = ? WHERE channel != 'proxy' AND source_request_id = ? AND superseded_by IS NULL"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, proxyId)
        sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
        bindText(stmt, 3, sourceRequestId)
        sqlite3_step(stmt)
    }

    @discardableResult
    func upsert(_ rawEvent: LedgerEvent) -> UpsertResult {
        guard !rawEvent.id.isEmpty else { return .unchanged }
        let cleanSpend: Double? = rawEvent.spend.flatMap { $0.isFinite ? $0 : nil }
        let event = LedgerEvent(
            id: String(rawEvent.id.prefix(192)),
            channel: rawEvent.channel,
            gateway: Self.sanitizeLabel(rawEvent.gateway, maxChars: 64),
            scopeKey: String(rawEvent.scopeKey.prefix(64)),
            source: Self.sanitizeLabel(rawEvent.source, maxChars: Config.maxSourceLabelChars),
            model: Self.sanitizeLabel(rawEvent.model, maxChars: 128),
            start: rawEvent.start,
            end: rawEvent.end,
            genStart: rawEvent.genStart,
            prompt: max(0, rawEvent.prompt.isFinite ? rawEvent.prompt : 0),
            completion: max(0, rawEvent.completion.isFinite ? rawEvent.completion : 0),
            cached: max(0, rawEvent.cached.isFinite ? rawEvent.cached : 0),
            spend: cleanSpend,
            costSource: rawEvent.costSource,
            sourceRequestId: Self.sanitizeRequestId(rawEvent.sourceRequestId)
        )

        lock.lock()
        defer { lock.unlock() }
        guard let db else { return .unchanged }

        let nowTs = Date().timeIntervalSince1970
        if let existing = fetchEventLocked(id: event.id) {
            let endDelta = event.end.timeIntervalSince(existing.end)
            if event.channel == "proxy" {
                let isStale = endDelta < -1e-3 && event.total < existing.total
                if isStale { return .unchanged }
                let spendChanged: Bool = {
                    switch (existing.spend, event.spend) {
                    case (nil, nil): return false
                    case (let a?, let b?): return abs(a - b) > 1e-12
                    default: return true
                    }
                }()
                let richer = endDelta > 1e-3 || event.total > existing.total
                let correction = endDelta >= -1e-3 && event.total >= existing.total
                    && (spendChanged || event.costSource != existing.costSource)
                guard richer || correction else { return .unchanged }
                var stmt: OpaquePointer?
                let sql = """
                UPDATE usage_events SET
                    source = ?, model = ?, start_ts = ?, end_ts = ?, gen_start_ts = ?, day_utc = ?,
                    prompt_tokens = ?, completion_tokens = ?, cached_tokens = ?, total_tokens = ?,
                    spend = ?, cost_source = ?, source_request_id = COALESCE(?, source_request_id), updated_at = ?
                WHERE id = ?
                """
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return .unchanged }
                defer { sqlite3_finalize(stmt) }
                bindText(stmt, 1, event.source)
                bindText(stmt, 2, event.model)
                sqlite3_bind_double(stmt, 3, event.start.timeIntervalSince1970)
                sqlite3_bind_double(stmt, 4, event.end.timeIntervalSince1970)
                sqlite3_bind_double(stmt, 5, event.genStart.timeIntervalSince1970)
                bindText(stmt, 6, event.dayUTC)
                sqlite3_bind_double(stmt, 7, event.prompt)
                sqlite3_bind_double(stmt, 8, event.completion)
                sqlite3_bind_double(stmt, 9, event.cached)
                sqlite3_bind_double(stmt, 10, event.total)
                if let sp = event.spend { sqlite3_bind_double(stmt, 11, sp) } else { sqlite3_bind_null(stmt, 11) }
                bindText(stmt, 12, event.costSource.rawValue)
                bindText(stmt, 13, event.sourceRequestId)
                sqlite3_bind_double(stmt, 14, nowTs)
                bindText(stmt, 15, event.id)
                guard sqlite3_step(stmt) == SQLITE_DONE else { return .unchanged }
                if let reqId = event.sourceRequestId {
                    markLocalSupersededByProxyLocked(sourceRequestId: reqId, proxyId: event.id)
                }
                return .updated(old: existing, new: event)
            } else {
                // Non-proxy duplicate ID: only upgrade if richer snapshot (e.g., streaming message growth).
                guard event.total > existing.total || endDelta > 1e-3 else { return .unchanged }
                var stmt: OpaquePointer?
                let sql = """
                UPDATE usage_events SET
                    end_ts = ?, prompt_tokens = ?, completion_tokens = ?, cached_tokens = ?,
                    total_tokens = ?, updated_at = ?
                WHERE id = ?
                """
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return .unchanged }
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_double(stmt, 1, max(existing.end.timeIntervalSince1970, event.end.timeIntervalSince1970))
                sqlite3_bind_double(stmt, 2, max(existing.prompt, event.prompt))
                sqlite3_bind_double(stmt, 3, max(existing.completion, event.completion))
                sqlite3_bind_double(stmt, 4, max(existing.cached, event.cached))
                sqlite3_bind_double(stmt, 5, max(existing.total, event.total))
                sqlite3_bind_double(stmt, 6, nowTs)
                bindText(stmt, 7, event.id)
                guard sqlite3_step(stmt) == SQLITE_DONE else { return .unchanged }
                return .updated(old: existing, new: event)
            }
        }

        // Conservative cross-source dedup: ONLY on exact non-empty sourceRequestId match.
        var supersededBy: String? = nil
        if event.channel != "proxy", let reqId = event.sourceRequestId,
           let proxyId = findProxyIdBySourceRequestIdLocked(reqId) {
            supersededBy = proxyId
        }

        var stmt: OpaquePointer?
        let sql = """
        INSERT INTO usage_events (
            id, channel, gateway, scope_key, source, model, start_ts, end_ts, gen_start_ts, day_utc,
            prompt_tokens, completion_tokens, cached_tokens, total_tokens, spend, cost_source,
            source_request_id, superseded_by, updated_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return .unchanged }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, event.id)
        bindText(stmt, 2, event.channel)
        bindText(stmt, 3, event.gateway)
        bindText(stmt, 4, event.scopeKey)
        bindText(stmt, 5, event.source)
        bindText(stmt, 6, event.model)
        sqlite3_bind_double(stmt, 7, event.start.timeIntervalSince1970)
        sqlite3_bind_double(stmt, 8, event.end.timeIntervalSince1970)
        sqlite3_bind_double(stmt, 9, event.genStart.timeIntervalSince1970)
        bindText(stmt, 10, event.dayUTC)
        sqlite3_bind_double(stmt, 11, event.prompt)
        sqlite3_bind_double(stmt, 12, event.completion)
        sqlite3_bind_double(stmt, 13, event.cached)
        sqlite3_bind_double(stmt, 14, event.total)
        if let sp = event.spend { sqlite3_bind_double(stmt, 15, sp) } else { sqlite3_bind_null(stmt, 15) }
        bindText(stmt, 16, event.costSource.rawValue)
        bindText(stmt, 17, event.sourceRequestId)
        bindText(stmt, 18, supersededBy)
        sqlite3_bind_double(stmt, 19, nowTs)
        guard sqlite3_step(stmt) == SQLITE_DONE else { return .unchanged }

        if event.channel == "proxy", let reqId = event.sourceRequestId {
            markLocalSupersededByProxyLocked(sourceRequestId: reqId, proxyId: event.id)
        }
        if let sup = supersededBy {
            return .superseded(by: sup)
        }
        return .inserted(event)
    }

    func recordReconciledDay(dayUTC: String, gateway: String = "primary", scopeKey: String,
                             authTokens: Double, authCompletion: Double, authSpend: Double, authRequests: Double,
                             backfilledAt: Date? = nil, backfillComplete: Bool? = nil) {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return }
        var stmt: OpaquePointer?
        let sql = """
        INSERT INTO reconciled_days (
            day_utc, gateway, scope_key, auth_tokens, auth_completion, auth_spend, auth_requests,
            backfilled_at, backfill_complete, updated_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(day_utc, gateway, scope_key) DO UPDATE SET
            auth_tokens = MAX(auth_tokens, excluded.auth_tokens),
            auth_completion = MAX(auth_completion, excluded.auth_completion),
            auth_spend = MAX(auth_spend, excluded.auth_spend),
            auth_requests = MAX(auth_requests, excluded.auth_requests),
            backfilled_at = COALESCE(excluded.backfilled_at, backfilled_at),
            backfill_complete = CASE WHEN excluded.backfilled_at IS NOT NULL THEN excluded.backfill_complete ELSE backfill_complete END,
            updated_at = excluded.updated_at
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, dayUTC)
        bindText(stmt, 2, gateway)
        bindText(stmt, 3, scopeKey)
        sqlite3_bind_double(stmt, 4, max(0, authTokens))
        sqlite3_bind_double(stmt, 5, max(0, authCompletion))
        sqlite3_bind_double(stmt, 6, max(0, authSpend))
        sqlite3_bind_double(stmt, 7, max(0, authRequests))
        if let bf = backfilledAt { sqlite3_bind_double(stmt, 8, bf.timeIntervalSince1970) } else { sqlite3_bind_null(stmt, 8) }
        sqlite3_bind_int(stmt, 9, (backfillComplete ?? false) ? 1 : 0)
        sqlite3_bind_double(stmt, 10, Date().timeIntervalSince1970)
        sqlite3_step(stmt)
    }

    func markDayBackfilled(dayUTC: String, gateway: String = "primary", scopeKey: String, complete: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return }
        var stmt: OpaquePointer?
        let sql = """
        INSERT INTO reconciled_days (day_utc, gateway, scope_key, backfilled_at, backfill_complete, updated_at)
        VALUES (?, ?, ?, ?, ?, ?)
        ON CONFLICT(day_utc, gateway, scope_key) DO UPDATE SET
            backfilled_at = excluded.backfilled_at,
            backfill_complete = MAX(backfill_complete, excluded.backfill_complete),
            updated_at = excluded.updated_at
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, dayUTC)
        bindText(stmt, 2, gateway)
        bindText(stmt, 3, scopeKey)
        let now = Date().timeIntervalSince1970
        sqlite3_bind_double(stmt, 4, now)
        sqlite3_bind_int(stmt, 5, complete ? 1 : 0)
        sqlite3_bind_double(stmt, 6, now)
        sqlite3_step(stmt)
    }

    func isDayBackfillComplete(dayUTC: String, gateway: String = "primary", scopeKey: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return false }
        var stmt: OpaquePointer?
        let sql = "SELECT backfill_complete FROM reconciled_days WHERE day_utc = ? AND gateway = ? AND scope_key = ? LIMIT 1"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, dayUTC)
        bindText(stmt, 2, gateway)
        bindText(stmt, 3, scopeKey)
        if sqlite3_step(stmt) == SQLITE_ROW {
            return sqlite3_column_int(stmt, 0) != 0
        }
        return false
    }

    func event(byId id: String) -> LedgerEvent? {
        lock.lock()
        defer { lock.unlock() }
        return fetchEventLocked(id: id)
    }

    func eventCount(gateway: String? = nil, includeSuperseded: Bool = false) -> Int {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return 0 }
        var sql = "SELECT COUNT(*) FROM usage_events WHERE 1=1"
        if !includeSuperseded { sql += " AND superseded_by IS NULL" }
        if gateway != nil { sql += " AND gateway = ?" }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        if let gateway { bindText(stmt, 1, gateway) }
        if sqlite3_step(stmt) == SQLITE_ROW {
            return Int(sqlite3_column_int64(stmt, 0))
        }
        return 0
    }

    /// Aggregates active (non-superseded) events by UTC day for a range.
    /// Includes proxy rows matching `gateway` (+ optional `scopeKey`) and local rows (`channel != 'proxy'`) when `includeLocal` is true.
    func dayAggregates(from firstDay: String, to lastDay: String,
                       gateway: String = "primary", scopeKey: String? = nil,
                       includeLocal: Bool = true) -> [String: DayLedgerAgg] {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return [:] }
        var out: [String: DayLedgerAgg] = [:]
        var stmt: OpaquePointer?
        let sql = """
        SELECT day_utc, channel, gateway, scope_key, total_tokens, completion_tokens, spend, cost_source
        FROM usage_events
        WHERE superseded_by IS NULL AND day_utc >= ? AND day_utc <= ?
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [:] }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, firstDay)
        bindText(stmt, 2, lastDay)
        while sqlite3_step(stmt) == SQLITE_ROW {
            let day = colText(stmt, 0) ?? ""
            let channel = colText(stmt, 1) ?? ""
            let gw = colText(stmt, 2) ?? ""
            let sc = colText(stmt, 3) ?? "all"
            let tot = sqlite3_column_double(stmt, 4)
            let comp = sqlite3_column_double(stmt, 5)
            let spend = colOptDouble(stmt, 6)
            let cs = CostSource(rawValue: colText(stmt, 7) ?? "") ?? .unknown
            if channel == "proxy" {
                guard gw == gateway else { continue }
                if let scopeKey, sc != scopeKey { continue }
                var agg = out[day] ?? DayLedgerAgg()
                agg.proxyTokens += tot
                agg.proxyCompletion += comp
                if let spend {
                    agg.proxySpend += spend
                    agg.proxyBilledRows += 1
                }
                agg.proxyRequests += 1
                agg.costSources.insert(cs)
                out[day] = agg
            } else if includeLocal {
                var agg = out[day] ?? DayLedgerAgg()
                agg.localTokens += tot
                agg.localCompletion += comp
                agg.localRequests += 1
                agg.costSources.insert(cs)
                out[day] = agg
            }
        }
        return out
    }

    /// Queries active events in [firstDay, lastDay] filtered by gateway/scope/local inclusion.
    func events(from firstDay: String, to lastDay: String,
                gateway: String = "primary", scopeKey: String? = nil,
                includeLocal: Bool = true) -> [LedgerEvent] {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return [] }
        var out: [LedgerEvent] = []
        var stmt: OpaquePointer?
        let sql = """
        SELECT id, channel, gateway, scope_key, source, model, start_ts, end_ts, gen_start_ts,
               prompt_tokens, completion_tokens, cached_tokens, spend, cost_source, source_request_id
        FROM usage_events
        WHERE superseded_by IS NULL AND day_utc >= ? AND day_utc <= ?
        ORDER BY end_ts DESC
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, firstDay)
        bindText(stmt, 2, lastDay)
        while sqlite3_step(stmt) == SQLITE_ROW {
            let ev = readEventRow(stmt)
            if ev.channel == "proxy" {
                guard ev.gateway == gateway else { continue }
                if let scopeKey, ev.scopeKey != scopeKey { continue }
                out.append(ev)
            } else if includeLocal {
                out.append(ev)
            }
        }
        return out
    }

    /// Recent active events for detail drawers (newest first), optionally scoped by gateway, source matcher, or model matcher.
    func recentEvents(gateway: String? = nil, scopeKey: String? = nil,
                      includeLocal: Bool = true,
                      sourceMatch: ((String) -> Bool)? = nil,
                      modelMatch: ((String) -> Bool)? = nil,
                      limit: Int = 250) -> [LedgerEvent] {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return [] }
        var out: [LedgerEvent] = []
        var stmt: OpaquePointer?
        let sql = """
        SELECT id, channel, gateway, scope_key, source, model, start_ts, end_ts, gen_start_ts,
               prompt_tokens, completion_tokens, cached_tokens, spend, cost_source, source_request_id
        FROM usage_events
        WHERE superseded_by IS NULL
        ORDER BY end_ts DESC
        LIMIT ?
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(max(limit * 8, 1000)))
        while sqlite3_step(stmt) == SQLITE_ROW {
            let ev = readEventRow(stmt)
            if ev.channel == "proxy" {
                if let gateway, ev.gateway != gateway { continue }
                if let scopeKey, ev.scopeKey != scopeKey { continue }
            } else if !includeLocal {
                continue
            }
            if let sourceMatch, !sourceMatch(ev.source) { continue }
            if let modelMatch, !modelMatch(ev.model) { continue }
            out.append(ev)
            if out.count >= limit { break }
        }
        return out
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

/// Adaptive money: "$1.23" at/above one cent; below that, enough decimals to keep
/// two significant digits (min 3, max 6; positive values below $0.0000005 render
/// "<$0.000001" instead of rounding to zero). Zero renders "$0.00"; negatives
/// preserve their sign. Examples: $0.19/hr · $0.0085 · $0.0043/hr · <$0.000001.
func money(_ v: Double) -> String {
    guard v.isFinite else { return "—" }
    if v < 0 { return "-" + money(-v) }
    guard v > 0 else { return "$0.00" }
    if v >= 0.01 { return String(format: "$%.2f", v) }
    if v < 0.000_000_5 { return "<$0.000001" }
    let d = max(3, min(6, Int(ceil(-log10(v))) + 1))
    return "$" + String(format: "%.\(d)f", v)
}

/// Compact spend formatter for fixed-width table cells (prevents clipping at $10k+).
func compactMoney(_ v: Double) -> String {
    guard v.isFinite else { return "—" }
    if v < 0 { return "-" + compactMoney(-v) }
    switch v {
    case 999_995_000...: return String(format: "$%.2fB", v / 1_000_000_000)
    case 999_950...: return String(format: "$%.2fM", v / 1_000_000)
    case 10_000...: return String(format: "$%.1fk", v / 1_000)
    default: return money(v)
    }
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
    /// First-party LiteLLM virtual-key budget, rate limits & user_id from GET /key/info.
    private(set) var keyInfo: KeyBudgetInfo?
    private var lastKeyInfoAttempt = Date.distantPast
    private var keyInfoBusy = false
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
    /// Bumped whenever the proxy endpoint/identity changes (resetForConfigChange).
    /// Page completions capture it at fetch start and drop their rows when it has moved
    /// on, so a sweep from the previous gateway can never land in the new gateway's
    /// cache, history, or ledger (cross-gateway/identity isolation across a config
    /// switch; deep pages are not cancelled and fast completions can already be queued
    /// on main when the reset runs, so cancellation alone cannot close the race).
    private(set) var ingestEpoch = 0
    /// Startup ordering: let the first fast poll complete before the first deep sweep,
    /// so the hour-long page burst doesn't queue the freshness request behind itself on
    /// the proxy (LiteLLM serves DB queries back-to-back under load).
    private var firstFastDone = false
    private var firstFastTraced = false   // TOKENBURN_TRACE one-shot mark
    private var deepSweepTraced = false   // TOKENBURN_TRACE one-shot mark
    private var dbMissing = false         // True when proxy responds with "no connected db"
    var onKeyInfoResolved: (() -> Void)?
    /// True while the popover is open; keeps fast polling at 1 Hz instead of idle 5s cadence.
    var isInteractive = false

    func wakeFastPoll() {
        if fastErrorStreak == 0 { nextFastAttempt = .distantPast }
    }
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
    var isFastPollInFlight: Bool { fastBusy }
    var isDeepSweepInFlight: Bool { deepBusy }
    var isKeyInfoInFlight: Bool { keyInfoBusy }
    private var lastUnconfiguredLocalProbe = Date.distantPast
    /// Whole seconds until the next fast attempt (0 once a poll may run) — feeds the
    /// "Reconnecting · retry in Ns" menu banner. Folds in the shared 429 deadline so a
    /// forced refresh that clears the fast ladder still shows the server-issued wait.
    func secondsToNextAttempt(at now: Date) -> Int {
        max(0, Int(max(nextFastAttempt, Config.litellm429Until).timeIntervalSince(now).rounded(.up)))
    }
    /// Set by AppDelegate: forwards each first-seen request (and positive re-snapshot
    /// deltas) to HistoryStore for the per-source daily rollup. Always called on main
    /// (ingest runs on main), matching HistoryStore's main-thread confinement. The
    /// trailing Bool marks the richer-re-snapshot delta path (already-tracked row,
    /// cumulative growth only) so HistoryStore can credit it without the relaunch
    /// watermark gate.
    var onCredit: ((Req, Double, Double, Bool) -> Void)?
    /// Forwards every accepted proxy request (and spend correction) into UsageLedger.
    var onLedgerEvent: ((LedgerEvent) -> Void)?
    private var backfillBusy = false
    /// Per-UTC-day backfill attempt counts. A day whose pagination exceeds
    /// maxBackfillPagesPerDay can never complete, so without a cap it would re-fetch the
    /// same bounded page window every cycle forever and pin a schedule slot (starving the
    /// days behind it). After the budget is spent the day stays marked incomplete and
    /// simply stops being scheduled.
    private(set) var backfillDayAttempts: [String: Int] = [:]
    static let maxBackfillDays = 30
    static let maxBackfillDaysPerCycle = 2
    static let maxBackfillPagesPerDay = 10
    static let maxBackfillAttemptsPerDay = 3

    static var activeScopeKey: String {
        guard Config.ProxyScope.stored == .mine else { return "all" }
        if let uid = Config.scopedUserID, !uid.isEmpty {
            return "mine:u:" + UsageLedger.stableHash(uid)
        }
        if let alias = Config.scopedKeyAlias, !alias.isEmpty {
            return "mine:a:" + UsageLedger.stableHash(alias)
        }
        return "mine:unresolved"
    }

    static func canPollProxyLogs(scope: Config.ProxyScope = Config.ProxyScope.stored,
                                 keyInfoResolved: Bool = Config.keyInfoResolved,
                                 scopedUserID: String? = Config.scopedUserID,
                                 scopedKeyAlias: String? = Config.scopedKeyAlias) -> Bool {
        if scope == .all { return true }
        return keyInfoResolved && (scopedUserID != nil || scopedKeyAlias != nil)
    }

    static func canPollDailyActivity(scope: Config.ProxyScope = Config.ProxyScope.stored,
                                     keyInfoResolved: Bool = Config.keyInfoResolved,
                                     scopedUserID: String? = Config.scopedUserID) -> Bool {
        if scope == .all { return true }
        return keyInfoResolved && scopedUserID != nil
    }

    static func rowAllowedInScope(_ row: [String: Any],
                                  scope: Config.ProxyScope = Config.ProxyScope.stored,
                                  scopedUserID: String? = Config.scopedUserID,
                                  scopedKeyAlias: String? = Config.scopedKeyAlias) -> Bool {
        if scope == .all { return true }
        if let uid = scopedUserID, !uid.isEmpty {
            let rowUser = (row["user"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return rowUser == uid
        }
        if let reqAlias = scopedKeyAlias, !reqAlias.isEmpty {
            let meta = row["metadata"] as? [String: Any] ?? [:]
            let rowAlias = (meta["user_api_key_alias"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return rowAlias == reqAlias
        }
        return false
    }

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

    /// Silent background probe when no LiteLLM proxy is configured anywhere: if a user
    /// starts `litellm --port 4000` locally on localhost:4000, auto-detect it with zero errors.
    private func probeUnconfiguredLocalhostIfNeeded(force: Bool = false) {
        if Config.isCLIMode || ProcessInfo.processInfo.environment["TOKENBURN_HOME"] != nil { return }
        let now = Date()
        guard force || now.timeIntervalSince(lastUnconfiguredLocalProbe) > 60 else { return }
        lastUnconfiguredLocalProbe = now
        guard let url = URL(string: Config.defaultBaseURL + "/health/liveliness") else { return }
        var r = URLRequest(url: url)
        r.timeoutInterval = 1.5
        session.dataTask(with: r) { _, resp, err in
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if err == nil && code == 200 {
                DispatchQueue.main.async { Config.localDefaultAlive = true }
            }
        }.resume()
    }

    func poll() {
        if !Config.hasConfiguredProxy {
            lastError = nil
            reconnecting = false
            recoverStreak = 0
            probeUnconfiguredLocalhostIfNeeded()
            return
        }
        // Fail closed when ProxyScope is .mine: never poll /spend/logs/ui until /key/info
        // has resolved a user_id or key_alias.
        if Config.ProxyScope.stored == .mine && !Self.canPollProxyLogs() {
            if !Config.keyInfoResolved || Date().timeIntervalSince(lastKeyInfoAttempt) > 60 {
                pollKeyInfo()
            }
            if Config.keyInfoResolved {
                deepIssue = "Mine-only scope blocked (fail-closed: /key/info has no user_id or key_alias)"
            }
            return
        }
        pollFast()
        if Date().timeIntervalSince(lastKeyInfoAttempt) > 60 {
            pollKeyInfo()
        }
        // Self-heal: while the ladder is climbing, run a cheap reachability probe every
        // probeInterval instead of waiting blind for the next backoff step — a 200 from
        // the liveness endpoint (or the /v1/models fallback) escalates to an immediate
        // full retry, so recovery lands within seconds of the proxy coming back.
        // Skip escalation when the proxy is up without a database (dbMissing).
        if reconnecting, !dbMissing, Date().timeIntervalSince(lastProbeAt) > Config.probeInterval {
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

    func resetForConfigChange() {
        for t in fastTasks { t.cancel() }
        fastTasks = []
        fastBusy = false
        keyInfoBusy = false
        fastErrorStreak = 0
        dbMissing = false
        nextFastAttempt = .distantPast
        // A baseURL/key switch points every surface at a different gateway; the old
        // endpoint's 429 window must not hold the new one hostage.
        Config.litellm429Until = .distantPast
        reqs.removeAll()
        newestEnd = nil
        deepIssue = nil
        keyInfo = nil
        backfillDayAttempts = [:]
        // Invalidate every in-flight fetch: pages still in the air under the old
        // endpoint/identity must not land in the new gateway's cache, history, or
        // ledger (the ingestEpoch guard in the completion paths does the filtering).
        ingestEpoch += 1
    }

    /// Manual refresh: clears error backoff and re-polls immediately (fast + deep),
    /// so the bar resumes tracking even if the previous cycle stalled. The shared 429
    /// Retry-After deadline is deliberately NOT cleared: a forced refresh cannot
    /// outrun a server-issued rate limit, so pollFast/pollDeep/pollKeyInfo simply
    /// return until the deadline lapses.
    func forcePoll() {
        fastErrorStreak = 0
        dbMissing = false
        nextFastAttempt = .distantPast
        // A wedged in-flight fetch (up to 10s fast / 60s deep request timeout) made Refresh
        // Now a no-op for the fast path; cancel it so the next tick starts a fresh poll
        // immediately. The cancelled completion is neutral (see fetchOne): no error/backoff.
        for t in fastTasks { t.cancel() }
        fastTasks = []
        fastBusy = false   // superseded completion is fastGen-guarded: no late clear of the new cycle
        if !Config.hasConfiguredProxy {
            lastError = nil
            reconnecting = false
            recoverStreak = 0
            probeUnconfiguredLocalhostIfNeeded(force: true)
            return
        }
        if Config.ProxyScope.stored == .mine && !Self.canPollProxyLogs() {
            pollKeyInfo(force: true)
            return
        }
        pollFast()
        pollDeep()
        pollKeyInfo(force: true)
    }

    /// First-party LiteLLM virtual-key metadata: budget burn-down, reset timestamp,
    /// RPM/TPM headroom, and user_id (used when ProxyScope is .mine). Fails silently
    /// on older or non-LiteLLM gateways so core log polling is never affected.
    func pollKeyInfo(force: Bool = false) {
        if !force && keyInfoBusy { return }
        // Same durable 429 window as the log polls: a rate-limited proxy means no
        // /key/info chatter either, and an already-in-flight keyInfo call is unaffected.
        guard Date() >= Config.litellm429Until else { return }
        guard let key = Config.apiKey(),
              let url = URLComponents(string: Config.baseURL + "/key/info")?.url else {
            if Config.ProxyScope.stored == .mine { Config.keyInfoResolved = true }
            return
        }
        keyInfoBusy = true
        lastKeyInfoAttempt = Date()
        let wasResolved = Config.keyInfoResolved
        let epoch = ingestEpoch
        var r = URLRequest(url: url)
        r.timeoutInterval = 8
        r.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        session.dataTask(with: r) { [weak self] data, resp, err in
            DispatchQueue.main.async {
                guard let self else { return }
                self.keyInfoBusy = false
                // A /key/info response from a superseded endpoint/identity must not
                // re-resolve the old identity's user_id/alias after a config switch.
                guard epoch == self.ingestEpoch else { return }
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if code == 401 || code == 403 {
                    Config.invalidateKeyCache()
                }
                if code == 429 {
                    Config.note429(resp)
                }
                if err == nil, code == 200, let data,
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    self.applyKeyInfoJSON(obj)
                } else if code == 401 || code == 403 || code == 404 {
                    Config.keyInfoResolved = true
                }
                if Config.ProxyScope.stored == .mine && !Self.canPollProxyLogs() {
                    self.deepIssue = "Mine-only scope blocked (fail-closed: /key/info has no user_id or key_alias)"
                } else if !wasResolved && Config.ProxyScope.stored == .mine && Self.canPollProxyLogs() {
                    self.deepIssue = nil
                    self.pollFast()
                    self.onKeyInfoResolved?()
                }
            }
        }.resume()
    }

    func applyKeyInfoJSON(_ obj: [String: Any]) {
        let info = (obj["info"] as? [String: Any]) ?? obj
        let spend = num(info["spend"])
        let maxB = num(info["max_budget"])
        let rpm = Int(num(info["rpm_limit"]))
        let tpm = Int(num(info["tpm_limit"]))
        let uid = (info["user_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let alias = (info["key_alias"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let dur = (info["budget_duration"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let teamId = (info["team_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let teamSpendVal = info["team_spend"] != nil ? num(info["team_spend"]) : nil
        let teamMaxB = num(info["team_max_budget"])
        let teamRpm = Int(num(info["team_rpm_limit"]))
        let teamTpm = Int(num(info["team_tpm_limit"]))
        var mSpend: [String: Double] = [:]
        if let dict = info["model_spend"] as? [String: Any] {
            for (k, v) in dict { let n = num(v); if n > 0 { mSpend[k] = n } }
        }
        var mMax: [String: Double] = [:]
        if let dict = info["model_max_budget"] as? [String: Any] {
            for (k, v) in dict { let n = num(v); if n > 0 { mMax[k] = n } }
        }
        if let uid, !uid.isEmpty { Config.resolvedUserID = uid }
        if let alias, !alias.isEmpty { Config.resolvedKeyAlias = alias }
        Config.keyInfoResolved = true
        keyInfo = KeyBudgetInfo(
            spend: spend,
            maxBudget: maxB > 0 ? maxB : nil,
            budgetDuration: (dur?.isEmpty == false) ? dur : nil,
            budgetResetAt: date(info["budget_reset_at"]),
            rpmLimit: rpm > 0 ? rpm : nil,
            tpmLimit: tpm > 0 ? tpm : nil,
            userId: (uid?.isEmpty == false) ? uid : nil,
            keyAlias: (alias?.isEmpty == false) ? alias : nil,
            teamId: (teamId?.isEmpty == false) ? teamId : nil,
            teamSpend: teamSpendVal,
            teamMaxBudget: teamMaxB > 0 ? teamMaxB : nil,
            teamRpmLimit: teamRpm > 0 ? teamRpm : nil,
            teamTpmLimit: teamTpm > 0 ? teamTpm : nil,
            modelSpend: mSpend,
            modelMaxBudget: mMax
        )
    }

    private func authKey() -> String? {
        if let key = Config.apiKey() { return key }
        lastError = FileManager.default.fileExists(atPath: Config.envFile)
            ? "No LITELLM_API_KEY in \(Config.envFile)"
            : "Set proxy URL & LITELLM_API_KEY in Prefs… (⌘,)"
        return nil
    }

    /// Fast poll: keeps the recent window fresh with a single small page. The page is
    /// sorted newest-first, so one fetch covers the newest ~100 requests. Gated by both
    /// the fast backoff ladder and the shared 429 Retry-After deadline.
    func pollFast() {
        guard !fastBusy, Date() >= nextFastAttempt, Date() >= Config.litellm429Until, let key = authKey() else { return }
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
                let authErr = err.contains("auth rejected") || err.contains("permission denied")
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
                let activeNow = self.isInteractive
                    || CommandLine.arguments.contains("--once")
                    || self.reqs.values.contains { now.timeIntervalSince($0.end) < Config.rateWindow }
                if activeNow {
                    self.nextFastAttempt = .distantPast
                } else {
                    self.nextFastAttempt = Date().addingTimeInterval(
                        Config.idlePollInterval * (0.85 + Double.random(in: 0...0.30)))
                }
            }
            if !self.firstFastTraced {
                self.firstFastTraced = true
                traceMark("first fast poll complete")
            }
            self.firstFastDone = true
        }
    }

    /// Deep sweep: catches requests that started before the fast window (long-running ones)
    /// and keeps the hour view complete. Runs concurrently with fast polls, but a 429
    /// anywhere in LiteLLM holds the sweep off the proxy exactly as long as the fast poll.
    func pollDeep() {
        guard !deepBusy, Date() >= Config.litellm429Until, let key = authKey() else { return }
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
        let reqTimeout: TimeInterval = fast ? (lastSuccess == nil ? 6 : 20) : 60
        let epoch = ingestEpoch
        let first = fetchOne(page: 1, from: from, to: to, key: key, timeout: reqTimeout, useFastSession: fast) { [weak self] res in
            DispatchQueue.main.async {
                guard let self else { return }
                // A page fetched under a superseded endpoint/identity is neutral: no
                // error into the new cycle's ladder and no rows into its cache/ledger.
                guard epoch == self.ingestEpoch else { done(nil); return }
                switch res {
                case .failure(let e):
                    done(e.message)
                case .success(let (obj, rows)):
                    self.ingest(rows, epoch: epoch)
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
                                // Superseded page: drop silently — it belongs to a
                                // gateway/identity this source no longer owns.
                                guard epoch == self.ingestEpoch else { group.leave(); return }
                                switch r {
                                case .success(let (_, rows2)): self.ingest(rows2, epoch: epoch)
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
        var items = [
            URLQueryItem(name: "start_date", value: query.string(from: from)),
            URLQueryItem(name: "end_date", value: query.string(from: to)),
            URLQueryItem(name: "page", value: String(page)),
            URLQueryItem(name: "page_size", value: "100"),
        ]
        if let uid = Config.scopedUserID {
            items.append(URLQueryItem(name: "user_id", value: uid))
        }
        comps?.queryItems = items
        guard let url = comps?.url else { done(.failure(FetchFailure(message: "Bad base URL"))); return nil }
        var r = URLRequest(url: url)
        r.timeoutInterval = timeout          // fast: 20s (matches the fast session); deep pages: 60s
        r.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        let s = useFastSession ? fastSession : session
        let task = s.dataTask(with: r) { [weak self] data, resp, err in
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
                let bodyLower = data.flatMap { String(data: $0, encoding: .utf8)?.lowercased() } ?? ""
                let noDB = (code == 400 || code == 500) && (bodyLower.contains("no connected db") || bodyLower.contains("prisma") || bodyLower.contains("database_url"))
                let detail: String
                if let err { detail = err.localizedDescription }
                else if code == 401 {
                    detail = "auth rejected (HTTP 401) — check LITELLM_API_KEY in \(Config.envFile)"
                    Config.invalidateKeyCache()   // re-read the file next poll; a fixed key recovers in ≤1s
                }
                else if code == 403 {
                    detail = "permission denied (HTTP 403) — virtual key needs get_spend_routes permission"
                    Config.invalidateKeyCache()
                }
                else if noDB {
                    detail = "LiteLLM running without DB — set DATABASE_URL for proxy logs (local agents tracked)"
                    DispatchQueue.main.async { [weak self] in self?.dbMissing = true }
                }
                else if code == 429 {
                    // Durable shared deadline: fast, deep, forced, key-info and history
                    // all quiet down until the Retry-After window lapses (Config.note429).
                    let wait = Config.note429(resp)
                    detail = "rate limited (HTTP 429) — backing off \(Int(wait))s"
                }
                else if code == 404 { detail = "endpoint not found (HTTP 404) — check baseURL" }
                else if code == 200 { detail = (data?.isEmpty == false) ? "unparseable response (HTTP 200, body not JSON)" : "empty response body (HTTP 200)" }
                else { detail = "LiteLLM returned HTTP \(code)" }
                done(.failure(FetchFailure(message: detail)))
                return
            }
            DispatchQueue.main.async { [weak self] in self?.dbMissing = false }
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

    /// Extracts User-Agent from request_tags (`User-Agent: ...`), falling back to `metadata.user_agent` or `metadata.headers["user-agent"]`.
    private func userAgent(_ row: [String: Any]) -> String {
        if let tags = row["request_tags"] as? [Any] {
            for t in tags {
                if let s = t as? String, s.lowercased().hasPrefix("user-agent:") {
                    return s
                }
            }
        }
        if let meta = row["metadata"] as? [String: Any] {
            if let ua = meta["user_agent"] as? String, !ua.isEmpty { return ua }
            if let headers = meta["headers"] as? [String: Any] {
                if let ua = (headers["user-agent"] as? String) ?? (headers["User-Agent"] as? String), !ua.isEmpty {
                    return ua
                }
            }
        }
        return ""
    }

    /// Session/task identifier candidates in LiteLLM proxy metadata, matched case-insensitively.
    private static let sessionIDKeys: Set<String> = [
        "session_id", "sessionid", "litellm_session_id", "task_id", "taskid", "x-session-id"
    ]

    /// Captures a safe opaque session/task identifier from proxy metadata if present.
    /// Lookup order: metadata keys, then `metadata.headers`, then `request_tags`
    /// entries of the shape `key: value` / `key=value`. Values are validated
    /// (≤128 chars, no whitespace/control characters) and hashed before storage, so
    /// a misused field is recorded as a digest — a raw secret can never leak into
    /// the operations stats or the detail drawer.
    private func sessionID(from row: [String: Any], metadata: [String: Any]) -> String {
        func accepted(_ raw: Any?) -> String? {
            var s: String?
            if let str = raw as? String { s = str }
            else if let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { s = n.stringValue }
            guard let t = s.map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }),
                  !t.isEmpty, t.count <= 128,
                  !t.unicodeScalars.contains(where: { $0.properties.isWhitespace || $0.value < 0x20 || $0.value == 0x7F }) else { return nil }
            return t
        }
        var raw: String?
        lookup: for key in Self.sessionIDKeys {
            if let v = accepted(metadata[key]) { raw = v; break }
            if let headers = metadata["headers"] as? [String: Any],
               let hit = headers.first(where: { $0.key.lowercased() == key }),
               let v = accepted(hit.value) { raw = v; break lookup }
        }
        if raw == nil, let tags = row["request_tags"] as? [Any] {
            for tag in tags {
                guard let s = tag as? String,
                      let cut = s.firstIndex(where: { $0 == ":" || $0 == "=" }),
                      Self.sessionIDKeys.contains(s[..<cut].trimmingCharacters(in: .whitespaces).lowercased()),
                      let v = accepted(String(s[s.index(after: cut)...])) else { continue }
                raw = v
                break
            }
        }
        guard let value = raw else { return "" }
        let digest = SHA256.hash(data: Data(value.utf8)).prefix(8)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func parseSpend(_ any: Any?) -> (value: Double, known: Bool) {
        guard let any, !(any is NSNull) else { return (0, false) }
        if let n = any as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() {
            let v = n.doubleValue
            return v.isFinite ? (v, true) : (0, false)
        }
        if let s = any as? String, let v = Double(s.trimmingCharacters(in: .whitespacesAndNewlines)),
           v.isFinite {
            return (v, true)
        }
        return (0, false)
    }

    func parseRow(_ row: [String: Any], now: Date = Date(), gateway: String = "primary",
                  scope: Config.ProxyScope = Config.ProxyScope.stored,
                  scopedUserID: String? = Config.scopedUserID,
                  scopedKeyAlias: String? = Config.scopedKeyAlias) -> (id: String, req: Req)? {
        guard Self.rowAllowedInScope(row, scope: scope, scopedUserID: scopedUserID, scopedKeyAlias: scopedKeyAlias) else {
            return nil
        }
        guard let id = row["request_id"] as? String, !id.isEmpty,
              let start = date(row["startTime"]) else { return nil }
        let prompt = max(0, num(row["prompt_tokens"]))
        let completion = max(0, num(row["completion_tokens"]))
        let parsedSpend = parseSpend(row["spend"])
        let spend = parsedSpend.value
        if (row["status"] as? String) == "failure", prompt == 0, completion == 0, spend == 0 {
            return nil
        }
        let end: Date
        if let reportedEnd = date(row["endTime"]), reportedEnd > start {
            end = reportedEnd
        } else {
            end = start.addingTimeInterval(0.5)
        }
        guard end <= now else { return nil }
        let firstToken = date(row["completionStartTime"]) ?? start
        let genStart = firstToken >= start && firstToken < end ? firstToken : start
        let meta = row["metadata"] as? [String: Any] ?? [:]
        let usage = meta["usage_object"] as? [String: Any] ?? [:]
        let details = usage["prompt_tokens_details"] as? [String: Any] ?? [:]
        let alias = (meta["user_api_key_alias"] as? String) ?? ""
        let source = Config.sourceLabel(alias: alias, ua: userAgent(row))
        let group = (row["model_group"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let modelName = group
            ?? (row["model"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? "unknown"
        let stableId = "proxy:\(gateway):\(id)"
        let req = Req(
            start: start, end: end, genStart: genStart,
            prompt: prompt, completion: completion,
            cached: max(0, num(details["cached_tokens"])), spend: spend,
            source: source, model: modelName,
            session: sessionID(from: row, metadata: meta),
            id: stableId,
            costSource: parsedSpend.known ? .billed : .unknown,
            spendKnown: parsedSpend.known,
            gateway: gateway,
            sourceRequestId: id)
        return (id, req)
    }

    private func makeLedgerEvent(from req: Req, scopeKey: String = LiteLLMSource.activeScopeKey) -> LedgerEvent {
        LedgerEvent(
            id: req.id,
            channel: "proxy",
            gateway: req.gateway,
            scopeKey: scopeKey,
            source: req.source,
            model: req.model,
            start: req.start,
            end: req.end,
            genStart: req.genStart,
            prompt: req.prompt,
            completion: req.completion,
            cached: req.cached,
            spend: req.spendKnown ? req.spend : nil,
            costSource: req.costSource,
            sourceRequestId: req.sourceRequestId
        )
    }

    private func ingest(_ rows: [[String: Any]], now: Date = Date(), epoch: Int? = nil) {
        // Snapshot-scope race: a page fetched under a superseded endpoint/identity
        // (ingestEpoch already bumped by resetForConfigChange) must never credit the
        // new gateway's cache, history, or ledger.
        guard epoch == nil || epoch == ingestEpoch else { return }
        for row in rows {
            guard let parsed = parseRow(row, now: now, gateway: "primary") else { continue }
            let id = parsed.id
            let incoming = parsed.req
            // Pages race: keep richer snapshots, and ALWAYS apply proxy spend corrections
            // (both upward and downward) when spend or spendKnown changes on a non-stale row.
            if let old = reqs[id] {
                let isStale = incoming.end < old.end && incoming.total < old.total
                if isStale { continue }
                let spendChanged = abs(incoming.spend - old.spend) > 1e-12
                    || incoming.spendKnown != old.spendKnown
                    || incoming.costSource != old.costSource
                let richer = incoming.end > old.end || incoming.total > old.total
                let spendCorrection = incoming.end >= old.end && incoming.total >= old.total && spendChanged
                if richer || spendCorrection {
                    reqs[id] = incoming
                    if old.end == newestEnd, incoming.end < old.end {
                        newestEnd = reqs.values.lazy.map(\.end).max()
                    }
                    let dTokens = max(incoming.total - old.total, 0)
                    let dSpend = incoming.spend - old.spend
                    onCredit?(incoming, dTokens, dSpend, true)
                    onLedgerEvent?(makeLedgerEvent(from: incoming))
                }
            } else {
                reqs[id] = incoming
                onCredit?(incoming, incoming.total, incoming.spend, false)
                onLedgerEvent?(makeLedgerEvent(from: incoming))
            }
            if incoming.end > (newestEnd ?? .distantPast) { newestEnd = incoming.end }
        }
    }

    /// Reconciles a batch of historical scoped spend log rows for a single UTC day into UsageLedger.
    /// Bounded, idempotent (no double credits), preserves existing HistoryStore totals, and fails closed in .mine.
    @discardableResult
    func reconcileBackfillRows(_ rows: [[String: Any]], dayUTC: String, totalPages: Int,
                               maxPages: Int = LiteLLMSource.maxBackfillPagesPerDay,
                               failedPages: Int = 0,
                               ledger: UsageLedger,
                               gateway: String = "primary",
                               scope: Config.ProxyScope = Config.ProxyScope.stored,
                               keyInfoResolved: Bool = Config.keyInfoResolved,
                               scopedUserID: String? = Config.scopedUserID,
                               scopedKeyAlias: String? = Config.scopedKeyAlias,
                               now: Date = Date()) -> Int {
        guard Self.canPollProxyLogs(scope: scope, keyInfoResolved: keyInfoResolved,
                                    scopedUserID: scopedUserID, scopedKeyAlias: scopedKeyAlias) else {
            return 0
        }
        let scopeKey: String = {
            guard scope == .mine else { return "all" }
            if let uid = scopedUserID, !uid.isEmpty { return "mine:u:" + UsageLedger.stableHash(uid) }
            if let alias = scopedKeyAlias, !alias.isEmpty { return "mine:a:" + UsageLedger.stableHash(alias) }
            return "mine:unresolved"
        }()
        var applied = 0
        for row in rows {
            guard let parsed = parseRow(row, now: now, gateway: gateway,
                                        scope: scope, scopedUserID: scopedUserID, scopedKeyAlias: scopedKeyAlias) else { continue }
            let ev = makeLedgerEvent(from: parsed.req, scopeKey: scopeKey)
            switch ledger.upsert(ev) {
            case .inserted, .updated: applied += 1
            case .superseded, .unchanged: break
            }
        }
        let complete = (failedPages == 0 && totalPages <= maxPages)
        ledger.markDayBackfilled(dayUTC: dayUTC, gateway: gateway, scopeKey: scopeKey, complete: complete)
        return applied
    }

    /// Bounded historical spend-log backfill for past UTC days (at most maxBackfillDays back,
    /// maxBackfillDaysPerCycle per 60s tick, maxBackfillPagesPerDay per day). Fail-closed in .mine.
    func backfillHistoryIfNeeded(ledger: UsageLedger, history: HistoryStore, now: Date = Date()) {
        guard !Config.isCLIMode, Config.hasConfiguredProxy, !backfillBusy,
              Date() >= Config.litellm429Until,
              Self.canPollProxyLogs(),
              let key = Config.apiKey() else { return }
        let candidates = backfillCandidates(history: history, ledger: ledger,
                                            scopeKey: Self.activeScopeKey, now: now)
        guard !candidates.isEmpty else { return }
        backfillBusy = true
        backfillDayQueue(candidates, index: 0, key: key, ledger: ledger)
    }

    /// Days (newest first) eligible for historical backfill this cycle: the day carries
    /// credited history, the ledger day is not fully reconciled, and the per-day retry
    /// budget is not spent. The retry budget keeps a day whose pagination exceeds
    /// maxBackfillPagesPerDay — which can never complete — from re-fetching the same
    /// bounded page window every cycle forever, or from pinning both schedule slots and
    /// starving the older days behind it.
    func backfillCandidates(history: HistoryStore, ledger: UsageLedger, scopeKey: String, now: Date) -> [String] {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let today = cal.startOfDay(for: now)
        var candidates: [String] = []
        for offset in 1...Self.maxBackfillDays {
            guard let dayDate = cal.date(byAdding: .day, value: -offset, to: today) else { continue }
            let dayStr = HistoryStore.dayKey.string(from: dayDate)
            if let rec = history.days[dayStr], (rec.tokens > 0 || rec.spend > 0),
               (backfillDayAttempts[dayStr] ?? 0) < Self.maxBackfillAttemptsPerDay,
               !ledger.isDayBackfillComplete(dayUTC: dayStr, gateway: "primary", scopeKey: scopeKey) {
                candidates.append(dayStr)
                if candidates.count >= Self.maxBackfillDaysPerCycle { break }
            }
        }
        return candidates
    }

    private func backfillDayQueue(_ days: [String], index: Int, key: String, ledger: UsageLedger) {
        guard index < days.count else { backfillBusy = false; return }
        let dayStr = days[index]
        backfillDayAttempts[dayStr, default: 0] += 1
        guard let startDate = HistoryStore.dayKey.date(from: dayStr) else {
            backfillDayQueue(days, index: index + 1, key: key, ledger: ledger)
            return
        }
        // Full UTC day: rows landing in the final second must reach the ledger; an
        // overlap with the next day's pass is harmless (stable-ID dedup in the ledger).
        let endDate = startDate.addingTimeInterval(86400)
        let epoch = ingestEpoch
        fetchOne(page: 1, from: startDate, to: endDate, key: key, timeout: 45, useFastSession: false) { [weak self] res in
            DispatchQueue.main.async {
                guard let self else { return }
                switch res {
                case .failure:
                    self.backfillBusy = false
                case .success(let (obj, rows1)):
                    // Superseded mid-queue by a config switch: drop this day entirely
                    // (the next tick reschedules it under the new endpoint/identity —
                    // reconciling would otherwise write the old gateway's rows into the
                    // new gateway's ledger scope).
                    guard epoch == self.ingestEpoch else { self.backfillBusy = false; return }
                    let tpRaw = obj["total_pages"]
                    let tpVal = (tpRaw as? NSNumber)?.doubleValue
                        ?? (tpRaw as? String).flatMap(Double.init) ?? 1
                    let totalPages = max(1, Int(min(max(tpVal.isFinite ? tpVal : 0, 0), 10_000)))
                    let cap = min(totalPages, Self.maxBackfillPagesPerDay)
                    if cap <= 1 {
                        self.reconcileBackfillRows(rows1, dayUTC: dayStr, totalPages: totalPages,
                                                   maxPages: Self.maxBackfillPagesPerDay, failedPages: 0,
                                                   ledger: ledger)
                        self.backfillDayQueue(days, index: index + 1, key: key, ledger: ledger)
                        return
                    }
                    var allRows = rows1
                    var failed = 0
                    let group = DispatchGroup()
                    let lock = NSLock()
                    for p in 2...cap {
                        group.enter()
                        self.fetchOne(page: p, from: startDate, to: endDate, key: key, timeout: 45, useFastSession: false) { r in
                            lock.lock()
                            switch r {
                            case .success(let (_, r2)): allRows.append(contentsOf: r2)
                            case .failure: failed += 1
                            }
                            lock.unlock()
                            group.leave()
                        }
                    }
                    group.notify(queue: .main) {
                        guard epoch == self.ingestEpoch else { self.backfillBusy = false; return }
                        self.reconcileBackfillRows(allRows, dayUTC: dayStr, totalPages: totalPages,
                                                   maxPages: Self.maxBackfillPagesPerDay, failedPages: failed,
                                                   ledger: ledger)
                        self.backfillDayQueue(days, index: index + 1, key: key, ledger: ledger)
                    }
                }
            }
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

// MARK: - SQLite WAL-shm recovery helper

/// One cheap READWRITE pass lets SQLite (re)build a WAL database's shared-memory
/// index: a clean WAL database keeps journal_mode=wal in its header forever, and
/// after the owning process exits the -shm file is gone — a READONLY connection
/// cannot initialize it and reports SQLITE_READONLY. This writes no frames into the
/// database; afterwards plain READONLY access works again.
private enum SQLiteProbe {
    static func initShm(_ path: String) {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db else {
            sqlite3_close(db)
            return
        }
        sqlite3_busy_timeout(db, 100)
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT 1 FROM sqlite_master LIMIT 1", -1, &stmt, nil) == SQLITE_OK {
            _ = sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
        sqlite3_close(db)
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
///   gen_metadata.data: field 1 { f3: model enum, f19: model id, f21: display label }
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
    private static var dir: String { Config.homeDir + "/.gemini/antigravity/conversations" }
    private static let scanWindow: TimeInterval = 365 * 86400   // retain a full year of history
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
    var onLedgerEvent: ((LedgerEvent) -> Void)?

    /// Queue-confined: dbFileName -> max step idx credited (or decided-skipped).
    private var watermark: [String: Int64] = [:]
    /// Queue-confined: DBs whose (max(dbMtime, walMtime), dbSize + walSize) have not changed since their last clean scan.
    private var clean: [String: (mtime: Date, size: Int)] = [:]
    /// Queue-confined: true once the initial startup live-window seed pass has run.
    private var didSeedLiveWindow = false
    /// Queue-confined: model enum -> resolved model id. Seeded with the enums verified
    /// against live Antigravity telemetry; gen_metadata rows carrying both the enum
    /// (f1.f3) and a name (f1.f19 / normalized f1.f21) extend it at scan time. The
    /// getter stays internal so the QA fixture can pin the seed without touching the
    /// queue-confined writer.
    private(set) var enumModels: [UInt64: String] = AntigravitySource.seedEnums
    /// Model enums verified against live Antigravity telemetry (steps.metadata f9.f1,
    /// cross-checked with gen_metadata f1.f19 / f1.f21 display labels).
    private static let seedEnums: [UInt64: String] = [
        1198: "gemini-3.5-flash-lite",
        1403: "claude-sonnet-5-5-low",
        1437: "gemini-4-carbon", 1438: "gemini-4-carbon",
        1466: "gemini-4-neon", 1467: "gemini-4-neon", 1532: "gemini-4-neon",
        1533: "gemini-4-neon", 1534: "gemini-4-neon",
        1526: "gemini-4-hydrogen", 1527: "gemini-4-hydrogen",
        1530: "gemini-4-hydrogen-tiered-high", 1531: "gemini-4-hydrogen-tiered-xhigh",
    ]
    private let queue = DispatchQueue(label: "tokenburn.antigravity", qos: .utility)
    /// CLI modes must not persist state: an uncredited scan that advanced the on-disk
    /// watermark would hide real usage from the live app.
    private let passive = CommandLine.arguments.contains("--once")
        || CommandLine.arguments.contains("--once-fast")
        || CommandLine.arguments.contains("--export-csv")
    private var watermarkURL: URL {
        Config.appSupportDir.appendingPathComponent("TokenBurn/antigravity-seen.json")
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
            .filter({ $0.hasSuffix(".db") }) else {
            DispatchQueue.main.async { [weak self] in self?.lastScan = Date() }
            return
        }
        let seedLive = !didSeedLiveWindow
        didSeedLiveWindow = true
        let now = Date()
        var freshReqs: [Req] = []
        var seededReqs: [Req] = []
        var newClean: [String: (mtime: Date, size: Int)] = [:]
        var failed = 0
        for name in names.sorted() {
            let path = Self.dir + "/" + name
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                  let dbMtime = attrs[.modificationDate] as? Date,
                  let dbSize = (attrs[.size] as? NSNumber)?.intValue else { continue }
            let walAttrs = try? FileManager.default.attributesOfItem(atPath: path + "-wal")
            let walMtime = (walAttrs?[.modificationDate] as? Date) ?? .distantPast
            let walSize = (walAttrs?[.size] as? NSNumber)?.intValue ?? 0
            let mtime = max(dbMtime, walMtime)
            let size = dbSize + walSize
            if let c = clean[name], c.mtime == mtime, c.size == size { continue }
            switch scanOne(name, path, seedRecent: seedLive && now.timeIntervalSince(mtime) < Config.maxLogAge) {
            case .ok(let steps, let seeded, let maxIdx):
                freshReqs.append(contentsOf: steps)
                seededReqs.append(contentsOf: seeded)
                if let maxIdx { watermark[name] = max(maxIdx, watermark[name] ?? 0) }
                newClean[name] = (mtime: mtime, size: size)
                clean[name] = (mtime: mtime, size: size)   // queue-confined like the reader below
            case .dirty:
                failed += 1   // leave out of `clean`: retry next scan regardless of mtime
            }
        }
        let shouldPersist = !freshReqs.isEmpty || !newClean.isEmpty
        guard !freshReqs.isEmpty || !seededReqs.isEmpty || !newClean.isEmpty || failed > 0 || seedLive else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            defer {
                if shouldPersist {
                    self.queue.async { [weak self] in self?.persistWatermark() }
                }
            }
            let makeEvent: (Req) -> LedgerEvent = { r in
                LedgerEvent(id: r.id, channel: "antigravity", gateway: "local", scopeKey: "all",
                            source: r.source, model: r.model, start: r.start, end: r.end, genStart: r.genStart,
                            prompt: r.prompt, completion: r.completion, cached: r.cached,
                            spend: nil, costSource: .local, sourceRequestId: r.sourceRequestId)
            }
            for r in seededReqs {
                self.reqs.append(r)
                if r.end > (self.newestEnd ?? .distantPast) { self.newestEnd = r.end }
                self.onLedgerEvent?(makeEvent(r))
            }
            for r in freshReqs {
                self.reqs.append(r)
                self.stepCount += 1
                if r.end > (self.newestEnd ?? .distantPast) { self.newestEnd = r.end }
                self.onCredit?(r, r.total, 0, false)
                self.onLedgerEvent?(makeEvent(r))
            }
            self.lastScan = Date()
            self.lastIssue = failed > 0 ? "\(failed) conversation DB(s) unreadable this scan" : nil
            self.prune()
        }
    }

    private enum ScanOutcome {
        case ok(reqs: [Req], seeded: [Req], maxIdx: Int64?)
        case dirty
    }

    private func scanOne(_ name: String, _ path: String, seedRecent: Bool = false) -> ScanOutcome {
        let from = watermark[name] ?? 0
        let queryFrom: Int64 = (seedRecent && from > 0) ? max(0, from - 64) : from
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            let rc = sqlite3_errcode(db)
            sqlite3_close(db)
            if rc == SQLITE_READONLY || rc == SQLITE_CANTOPEN { initShm(path) }
            return .dirty
        }
        sqlite3_busy_timeout(db, 500)
        defer { sqlite3_close(db) }
        // steps (new rows only, plus a small already-watermarked tail on startup to seed
        // the 10-min live window without re-crediting HistoryStore).
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT idx, metadata FROM steps WHERE idx > ? AND metadata IS NOT NULL", -1, &stmt, nil) == SQLITE_OK else {
            sqlite3_finalize(stmt)
            let rc = sqlite3_errcode(db)
            if rc == SQLITE_READONLY || rc == SQLITE_CANTOPEN { initShm(path) }
            return .dirty
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, queryFrom)
        let cutoff = Date().addingTimeInterval(-Self.scanWindow).timeIntervalSince1970
        let liveSeedCutoff = Date().addingTimeInterval(-Config.maxLogAge).timeIntervalSince1970
        // Tolerate small clock skew in the step's own start stamp: a step claimed to
        // start slightly ahead of this wall clock is still credited (its watermark has
        // already advanced), only absurd future stamps are dropped.
        let nowEpoch = Date().timeIntervalSince1970 + 120
        var maxIdx: Int64?
        var genIdxNeeded = Set<Int64>()
        struct ParsedStep {
            var idx: Int64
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
                let minCutoff = idx <= from ? liveSeedCutoff : cutoff
                guard step.start >= minCutoff, step.start <= nowEpoch else { continue }
                if let gi = step.genIdx, gi > 0 { genIdxNeeded.insert(Int64(gi)) }
                let end = step.start + (step.end.map { max(0.5, $0 - step.start) } ?? 0.5)
                parsed.append(ParsedStep(idx: idx, start: step.start, end: end,
                                         prompt: Double(step.freshIn &+ step.cacheRead),
                                         cached: Double(step.cacheRead),
                                         completion: Double(step.output),
                                         modelEnum: step.modelEnum, genIdx: step.genIdx))
            } else if rc == SQLITE_DONE {
                break
            } else {
                // Partial read: discard everything from this DB and retry next scan.
                let err = sqlite3_errcode(db)
                if err == SQLITE_READONLY { initShm(path) }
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
                            let info = Self.genModelInfo(data)
                            if let n = info.name { names[idx] = n }
                            if let n = info.name, let en = info.modelEnum, en != 0 { enumModels[en] = n }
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
        var freshReqs: [Req] = []
        var seededReqs: [Req] = []
        for s in parsed {
            let model = s.genIdx.flatMap { names[Int64($0)] }
                ?? enumModels[s.modelEnum]
                ?? Self.fallbackModel(s.modelEnum)
            let start = Date(timeIntervalSince1970: s.start)
            let req = Req(start: start, end: start.addingTimeInterval(s.end - s.start), genStart: start,
                          prompt: s.prompt, completion: s.completion, cached: s.cached, spend: 0,
                          source: Self.sourceName, model: model,
                          id: "antigravity:\(UsageLedger.stableHash(name)):\(s.idx)",
                          costSource: .local, spendKnown: false, gateway: "local")
            if s.idx <= from { seededReqs.append(req) } else { freshReqs.append(req) }
        }
        return .ok(reqs: freshReqs, seeded: seededReqs, maxIdx: maxIdx)
    }

    /// One cheap READWRITE pass lets SQLite (re)build the shared-memory WAL index —
    /// shared with LocalAgentsSource via SQLiteProbe.initShm.
    private func initShm(_ path: String) {
        SQLiteProbe.initShm(path)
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

    /// gen_metadata.data → (model name, model enum). The name prefers field 1.19 (the
    /// model id); when it is empty or missing, the display label in field 1.21 is
    /// normalized ("Gemini 4 Hydrogen (High)" -> "gemini-4-hydrogen"). The enum
    /// (field 1.3) rides along so scanOne can record enum → name for later steps.
    static func genModelInfo(_ d: Data) -> (name: String?, modelEnum: UInt64?) {
        guard let f1 = Pb.embedded(d, field: 1) else { return (nil, nil) }
        let id = Pb.text(f1, field: 19)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name: String?
        if !id.isEmpty {
            name = id
        } else {
            let label = Pb.text(f1, field: 21)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let normalized = normalizeModelLabel(label)
            name = normalized.isEmpty ? nil : normalized
        }
        return (name, Pb.varint(f1, field: 3))
    }

    /// gen_metadata.data → the model name (field 1.19, falling back to a normalized
    /// field 1.21 display label) when present.
    static func genModelName(_ d: Data) -> String? {
        genModelInfo(d).name
    }

    /// Display label → canonical proxy-style model id: lowercased, words dash-joined.
    /// Trailing parenthesized tier tags follow each provider's real naming: dropped on
    /// Google-style ids ("Gemini 4 Hydrogen (High)" -> "gemini-4-hydrogen") and kept
    /// lowercased on Anthropic-style ids ("Claude Sonnet 5.5 (Low)" ->
    /// "claude-sonnet-5-5-low", where version dots become dashes too, matching ids
    /// like claude-sonnet-4-5). Version dots stay on Gemini ids ("Gemini 3.5 Flash
    /// Lite" -> "gemini-3.5-flash-lite").
    static func normalizeModelLabel(_ raw: String) -> String {
        var outside = ""
        var tags: [String] = []
        var depth = 0
        var current = ""
        for ch in raw {
            if ch == "(" {
                depth += 1
            } else if ch == ")" {
                if depth > 0 {
                    depth -= 1
                    if depth == 0 {
                        tags.append(current)
                        current = ""
                    }
                }
            } else if depth > 0 {
                current.append(ch)
            } else {
                outside.append(ch)
            }
        }
        var id = outside.lowercased()
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: "-")
        if id.hasPrefix("claude") {
            if let tag = tags.last {
                let suffix = tag.lowercased()
                    .components(separatedBy: .whitespacesAndNewlines)
                    .filter { !$0.isEmpty }
                    .joined(separator: "-")
                if !suffix.isEmpty { id += "-" + suffix }
            }
            id = id.replacingOccurrences(of: ".", with: "-")
        }
        return id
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

// MARK: - Local direct sources (Factory sessions, Codex, Claude Code)

/// Tracks usage written locally by AI tools that never route through the LiteLLM
/// proxy: Factory CLI sessions (cumulative tokenUsage counters in each session's
/// .settings.json), Codex's local threads SQLite store, and Claude Code's JSONL
/// transcripts (only when Claude Code is NOT pointed at this proxy — the host check
/// below keeps LiteLLM-routed Claude Code traffic zero-double-count). Every source
/// is scanned incrementally with (mtime, size) file caching and a persisted
/// watermark, so idle ticks are near-free and relaunches never re-credit. Tokens are
/// credited through HistoryStore.creditLocal — spend is always 0, since none of
/// these paths is billed through the proxy — exactly like AntigravitySource.
/// Read-only and never blocking: scans run on a dedicated serial utility queue; any
/// open/query failure skips that source for this scan (a failed file is never marked
/// clean, so the (mtime, size) cache can't pin it unreadable forever). Totals are
/// published back on the main queue, matching HistoryStore's confinement.
final class LocalAgentsSource {
    static let factorySourceName = "Factory (Direct)"
    static let codexSourceName = "Codex"
    static let claudeSourceName = "Claude Code"
    /// Same retention horizon as AntigravitySource: one full year.
    private static let retain: TimeInterval = 365 * 86400

    private(set) var reqs: [Req] = []                // credited requests (main-confined)
    private(set) var lastScan: Date?
    private(set) var lastIssue: String?
    private(set) var stepCount = 0                   // requests credited since launch
    private(set) var newestEnd: Date?
    /// Same shape as AntigravitySource.onCredit; always called on main. spend is 0
    /// (local usage is not billed through the proxy) and resnapshot is always false —
    /// the persisted watermark below is this stream's dedup mechanism.
    var onCredit: ((Req, Double, Double, Bool) -> Void)?
    var onLedgerEvent: ((LedgerEvent) -> Void)?

    /// CLI modes must not persist state: an uncredited scan that advanced the on-disk
    /// watermark would hide real usage from the live app.
    private let passive: Bool
    private let queue = DispatchQueue(label: "tokenburn.localagents", qos: .utility)

    // Injectable paths (defaults are the real user homes; QA points them at a temp dir).
    private let factorySettingsPath: String
    private let factorySessionsDir: String
    private let codexDBPath: String
    private let claudeSettingsPath: String
    private let claudeProjectsDir: String
    private let watermarkURL: URL

    /// Queue-confined: paths whose (mtime, size) have not changed since their last clean scan.
    private var clean: [String: (mtime: Date, size: Int)] = [:]
    /// Queue-confined dedup state, persisted as one flat JSON object:
    /// "factory:<dir>/<file>:<modelKey>" -> [prompt, cached, completion] cumulative
    /// counters, "codex:<threadId>" -> cumulative tokens_used,
    /// "claude:<relPath>" -> byte offset.
    private var watermark: [String: Any] = [:]
    private var watermarkDirty = false
    /// Queue-confined Factory custom-model state derived from settings.json:
    /// proxyModelIds are NEVER credited (LiteLLM-routed traffic the proxy already
    /// counts — zero double-counting), customModelNames maps id -> display model.
    private var proxyModelIds: Set<String> = []
    private var customModelNames: [String: String] = [:]
    private var factorySettingsClean: (mtime: Date, size: Int)?

    init(factorySettingsPath: String = Config.homeDir + "/.factory/settings.json",
         factorySessionsDir: String = Config.homeDir + "/.factory/sessions",
         codexDBPath: String? = nil,
         claudeSettingsPath: String = Config.homeDir + "/.claude/settings.json",
         claudeProjectsDir: String = Config.homeDir + "/.claude/projects",
         watermarkURL: URL? = nil,
         allowPersist: Bool = false) {
        self.factorySettingsPath = factorySettingsPath
        self.factorySessionsDir = factorySessionsDir
        self.codexDBPath = codexDBPath ?? Self.discoverCodexDB(in: Config.homeDir + "/.codex")
        self.claudeSettingsPath = claudeSettingsPath
        self.claudeProjectsDir = claudeProjectsDir
        self.watermarkURL = watermarkURL
            ?? Config.appSupportDir.appendingPathComponent("TokenBurn/local-agents-seen.json")
        self.passive = allowPersist ? false
            : (CommandLine.arguments.contains("--once") || CommandLine.arguments.contains("--once-fast") || CommandLine.arguments.contains("--export-csv"))
        if let data = try? Data(contentsOf: self.watermarkURL),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            watermark = obj
        }
    }

    /// Kick a scan (never blocks the caller). Runs at launch, on the 10s fast timer,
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
    /// LiteLLMSource.totals and AntigravitySource.totals. Runs on main.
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
            bump(&groups[r.source, default: Totals()], r, f, fo)
            bump(&groups2[r.model, default: Totals()], r, f, fo)
        }
        return (all, groups, groups2)
    }

    private struct ScanBatch {
        var reqs: [Req] = []
        var failed = 0
    }

    private func scan() {   // queue-confined
        refreshFactorySettings()
        var freshReqs = scanFactorySessions()
        let codex = scanCodex()
        freshReqs.append(contentsOf: codex.reqs)
        let claude = scanClaudeCode()
        freshReqs.append(contentsOf: claude.reqs)
        let failed = codex.failed + claude.failed
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            defer { self.queue.async { [weak self] in self?.persistWatermark() } }
            for r in freshReqs {
                self.reqs.append(r)
                self.stepCount += 1
                if r.end > (self.newestEnd ?? .distantPast) { self.newestEnd = r.end }
                self.onCredit?(r, r.total, 0, false)
                let channel: String = {
                    if r.source == Self.factorySourceName { return "factory_direct" }
                    if r.source == Self.codexSourceName { return "codex" }
                    return "claude_code"
                }()
                self.onLedgerEvent?(LedgerEvent(
                    id: r.id, channel: channel, gateway: "local", scopeKey: "all",
                    source: r.source, model: r.model, start: r.start, end: r.end, genStart: r.genStart,
                    prompt: r.prompt, completion: r.completion, cached: r.cached,
                    spend: nil, costSource: .local, sourceRequestId: r.sourceRequestId))
            }
            self.lastScan = Date()
            self.lastIssue = failed > 0 ? "\(failed) local source file(s) unreadable this scan" : nil
            self.prune()
        }
    }

    // --- Factory Direct ----------------------------------------------------------

    private func refreshFactorySettings() {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: factorySettingsPath),
              let mtime = attrs[.modificationDate] as? Date,
              let size = (attrs[.size] as? NSNumber)?.intValue else { return }
        if let c = factorySettingsClean, c.mtime == mtime, c.size == size { return }
        factorySettingsClean = (mtime: mtime, size: size)
        proxyModelIds = []
        customModelNames = [:]
        guard let data = FileManager.default.contents(atPath: factorySettingsPath),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let models = obj["customModels"] as? [[String: Any]] else { return }
        let proxyBase = Config.baseURL
        for m in models {
            guard let id = m["id"] as? String, !id.isEmpty else { continue }
            let name = (m["model"] as? String) ?? ""
            if !name.isEmpty { customModelNames[id] = name }
            if let base = m["baseUrl"] as? String, Config.isSameProxyEndpoint(base, as: proxyBase) {
                proxyModelIds.insert(id)
                if !name.isEmpty { proxyModelIds.insert(name) }
            }
        }
    }

    private func scanFactorySessions() -> [Req] {
        var fresh: [Req] = []
        guard let dirs = try? FileManager.default.contentsOfDirectory(atPath: factorySessionsDir) else { return fresh }
        for dirName in dirs.sorted() {
            let dirPath = factorySessionsDir + "/" + dirName
            guard let files = try? FileManager.default.contentsOfDirectory(atPath: dirPath) else { continue }
            for file in files.sorted() where file.hasSuffix(".settings.json") {
                let path = dirPath + "/" + file
                guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                      let mtime = attrs[.modificationDate] as? Date,
                      let size = (attrs[.size] as? NSNumber)?.intValue else { continue }
                if let c = clean[path], c.mtime == mtime, c.size == size { continue }
                guard let data = FileManager.default.contents(atPath: path),
                      let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                      let usage = obj["tokenUsage"] as? [String: Any] else { continue }
                var byModel = (usage["byModel"] as? [String: Any]) ?? [:]
                if byModel.isEmpty,
                   usage.keys.contains(where: { $0 == "inputTokens" || $0 == "outputTokens" }) {
                    let topModel = (obj["model"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "factory"
                    byModel = [topModel: usage]
                }
                guard !byModel.isEmpty else { continue }
                clean[path] = (mtime: mtime, size: size)
                let now = Date()
                for (modelKey, raw) in byModel {
                    guard let stats = raw as? [String: Any] else { continue }
                    guard !proxyModelIds.contains(modelKey) else { continue }
                    let inp = Self.num(stats["inputTokens"])
                    let out = Self.num(stats["outputTokens"])
                    let think = Self.num(stats["thinkingTokens"])
                    let cr = Self.num(stats["cacheReadTokens"])
                    let cc = Self.num(stats["cacheCreationTokens"])
                    let totalPrompt = inp + cr + cc
                    let totalComp = out + think
                    // Keyed by the session file's path (not just the filename) so two
                    // sessions with same-named files never share a watermark.
                    let key = "factory:\(dirName)/\(file):\(modelKey)"
                    let isInitial = watermark[key] == nil
                    let prev = triple(key)
                    let dp = max(0, totalPrompt - prev[0])
                    let dc = min(dp, max(0, cr - prev[1]))
                    let dcomp = max(0, totalComp - prev[2])
                    watermark[key] = [totalPrompt, cr, totalComp]
                    watermarkDirty = true
                    guard dp + dcomp > 0 else { continue }
                    guard now.timeIntervalSince(mtime) <= Self.retain else { continue }
                    let end = min(mtime, now)
                    // Initial backfill of a multi-minute/hour session spreads across its
                    // file lifetime [ctime, end] (clamped to 6h) so an existing session
                    // doesn't emit a bogus 1-second spike into the live rate pill; freshly
                    // written files (ctime ≈ mtime) and live incremental deltas keep 1s.
                    let ctime = (attrs[.creationDate] as? Date) ?? end
                    let span = isInitial && end.timeIntervalSince(ctime) > 60
                        ? min(6 * 3600, end.timeIntervalSince(ctime)) : 1
                    let start = end.addingTimeInterval(-span)
                    let prevTotal = Int64((prev[0] + prev[2]).rounded())
                    let curTotal = Int64((totalPrompt + totalComp).rounded())
                    let stableId = "factory:\(UsageLedger.stableHash(dirName + "/" + file)):\(UsageLedger.stableHash(modelKey)):\(prevTotal):\(curTotal)"
                    fresh.append(Req(start: start, end: end, genStart: start,
                                     prompt: dp, completion: dcomp, cached: dc, spend: 0,
                                     source: Self.factorySourceName,
                                     model: customModelNames[modelKey] ?? modelKey,
                                     id: stableId, costSource: .local, spendKnown: false, gateway: "local"))
                }
            }
        }
        return fresh
    }

    // --- Codex (local threads SQLite + rollout_path token_count) -----------------

    private static func discoverCodexDB(in dir: String) -> String {
        if let files = try? FileManager.default.contentsOfDirectory(atPath: dir) {
            var best: (ver: Int, path: String)?
            for f in files where f.hasPrefix("state_") && f.hasSuffix(".sqlite") {
                let mid = String(f.dropFirst("state_".count).dropLast(".sqlite".count))
                if let v = Int(mid) {
                    let p = dir + "/" + f
                    if best == nil || v > best!.ver { best = (v, p) }
                }
            }
            if let b = best { return b.path }
        }
        return dir + "/state_5.sqlite"
    }

    /// Reads the latest `token_count` `total_token_usage` from the tail (256 KB) of a Codex rollout JSONL.
    private static func readCodexRolloutUsage(at path: String) -> (prompt: Double, cached: Double, completion: Double)? {
        guard !path.isEmpty, let fh = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? fh.close() }
        let fileSize = fh.seekToEndOfFile()
        let tailBytes: UInt64 = 262_144
        if fileSize > tailBytes { fh.seek(toFileOffset: fileSize - tailBytes) }
        else { fh.seek(toFileOffset: 0) }
        let data = fh.readDataToEndOfFile()
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        for rawLine in text.components(separatedBy: .newlines).reversed() {
            guard rawLine.contains("token_count"),
                  let lineData = rawLine.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any],
                  let payload = obj["payload"] as? [String: Any],
                  (payload["type"] as? String) == "token_count",
                  let info = payload["info"] as? [String: Any],
                  let total = info["total_token_usage"] as? [String: Any] else { continue }
            let inp = Self.num(total["input_tokens"])
            let cached = Self.num(total["cached_input_tokens"])
            let cw = Self.num(total["cache_write_input_tokens"])
            let out = Self.num(total["output_tokens"]) + Self.num(total["reasoning_output_tokens"])
            let prompt = inp + cached + cw
            if prompt + out > 0 { return (prompt, cached, out) }
        }
        return nil
    }

    private func codexUsesProxy() -> Bool {
        let proxyBase = Config.baseURL
        if let envURL = ProcessInfo.processInfo.environment["OPENAI_BASE_URL"],
           Config.isSameProxyEndpoint(envURL, as: proxyBase) { return true }
        if let dotenvURL = Config.envValue(["OPENAI_BASE_URL"], from: Config.envFile),
           Config.isSameProxyEndpoint(dotenvURL, as: proxyBase) { return true }
        let codexDir = (codexDBPath as NSString).deletingLastPathComponent
        let tomlPath = codexDir + "/config.toml"
        if let toml = try? String(contentsOfFile: tomlPath, encoding: .utf8) {
            for raw in toml.components(separatedBy: .newlines) {
                let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if line.hasPrefix("#") || !line.contains("base_url") { continue }
                guard let eq = line.firstIndex(of: "=") else { continue }
                let lhs = line[..<eq].trimmingCharacters(in: .whitespaces)
                guard lhs == "base_url" else { continue }
                var rhs = line[line.index(after: eq)...].trimmingCharacters(in: .whitespacesAndNewlines)
                if let q = rhs.first, (q == "\"" || q == "'") {
                    rhs.removeFirst()
                    if let end = rhs.firstIndex(of: q) { rhs = String(rhs[..<end]) }
                }
                if Config.isSameProxyEndpoint(rhs, as: proxyBase) { return true }
            }
        }
        return false
    }

    private func scanCodex() -> ScanBatch {
        var batch = ScanBatch()
        if codexUsesProxy() { return batch }
        let walPath = codexDBPath + "-wal"
        guard let dbAttrs = try? FileManager.default.attributesOfItem(atPath: codexDBPath),
              let dbMtime = dbAttrs[.modificationDate] as? Date,
              let dbSize = (dbAttrs[.size] as? NSNumber)?.intValue else { return batch }
        let walAttrs = try? FileManager.default.attributesOfItem(atPath: walPath)
        let walMtime = (walAttrs?[.modificationDate] as? Date) ?? .distantPast
        let walSize = (walAttrs?[.size] as? NSNumber)?.intValue ?? 0
        let stamp = (mtime: max(dbMtime, walMtime), size: dbSize + walSize)
        if let c = clean["codex-db"], c.mtime == stamp.mtime, c.size == stamp.size { return batch }
        var db: OpaquePointer?
        guard sqlite3_open_v2(codexDBPath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            let rc = sqlite3_errcode(db)
            sqlite3_close(db)
            if rc == SQLITE_BUSY { return batch }
            if rc == SQLITE_READONLY || rc == SQLITE_CANTOPEN { SQLiteProbe.initShm(codexDBPath) }
            batch.failed += 1
            return batch
        }
        sqlite3_busy_timeout(db, 500)
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        var hasRollout = true
        if sqlite3_prepare_v2(db, "SELECT id, model, tokens_used, updated_at, created_at, rollout_path FROM threads WHERE tokens_used > 0", -1, &stmt, nil) != SQLITE_OK {
            sqlite3_finalize(stmt)
            stmt = nil
            hasRollout = false
            guard sqlite3_prepare_v2(db, "SELECT id, model, tokens_used, updated_at, created_at FROM threads WHERE tokens_used > 0", -1, &stmt, nil) == SQLITE_OK else {
                sqlite3_finalize(stmt)
                let rc = sqlite3_errcode(db)
                if rc == SQLITE_BUSY { return batch }
                if rc == SQLITE_READONLY || rc == SQLITE_CANTOPEN { SQLiteProbe.initShm(codexDBPath) }
                batch.failed += 1
                return batch
            }
        }
        defer { sqlite3_finalize(stmt) }
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                guard let id = Self.columnText(stmt, 0), !id.isEmpty else { continue }
                let model = Self.columnText(stmt, 1) ?? ""
                let tokens = sqlite3_column_double(stmt, 2)
                let key = "codex:\(id)"
                let rKey = "codex-io:\(id)"
                let isInitial = watermark[key] == nil
                let prev = scalar(key)
                if tokens < prev { watermark.removeValue(forKey: rKey) }
                watermark[key] = tokens
                watermarkDirty = true
                guard tokens.isFinite, tokens > prev else { continue }
                guard let updated = Self.columnEpoch(stmt, 3) else { continue }
                let now = Date()
                guard now.timeIntervalSince(updated) <= Self.retain else { continue }
                let delta = tokens - prev
                let end = min(updated, now)
                let created = Self.columnEpoch(stmt, 4) ?? end
                let span = isInitial && end.timeIntervalSince(created) > 60
                    ? min(6 * 3600, end.timeIntervalSince(created)) : 1
                let start = end.addingTimeInterval(-span)

                let rolloutPath = hasRollout ? (Self.columnText(stmt, 5) ?? "") : ""
                let promptTok: Double
                let cachedTok: Double
                let compTok: Double
                if let ru = Self.readCodexRolloutUsage(at: rolloutPath) {
                    let prevIO = triple(rKey)
                    var dp = max(0, ru.prompt - prevIO[0])
                    var dc = min(dp, max(0, ru.cached - prevIO[1]))
                    var dcomp = max(0, ru.completion - prevIO[2])
                    // Guard against double-counting if a prior turn fell back to 92%/8% without updating codex-io
                    if !isInitial, dp + dcomp > delta * 1.15, dp + dcomp > 0 {
                        let scale = delta / (dp + dcomp)
                        dp *= scale; dc = min(dp, dc * scale); dcomp *= scale
                    }
                    watermark[rKey] = [ru.prompt, ru.cached, ru.completion]
                    if dp + dcomp > 0 {
                        promptTok = dp; cachedTok = dc; compTok = dcomp
                    } else {
                        promptTok = delta * 0.92; cachedTok = 0; compTok = delta * 0.08
                    }
                } else {
                    let prevIO = triple(rKey)
                    promptTok = delta * 0.92; cachedTok = 0; compTok = delta * 0.08
                    if prevIO[0] + prevIO[2] > 0 {
                        watermark[rKey] = [prevIO[0] + promptTok, prevIO[1], prevIO[2] + compTok]
                    }
                }
                let codexStableId = "codex:\(UsageLedger.stableHash(id)):\(Int64(prev.rounded())):\(Int64(tokens.rounded()))"
                batch.reqs.append(Req(start: start, end: end, genStart: start,
                                      prompt: promptTok, completion: compTok, cached: cachedTok, spend: 0,
                                      source: Self.codexSourceName,
                                      model: model.isEmpty ? "codex" : model,
                                      id: codexStableId, costSource: .local, spendKnown: false, gateway: "local"))
            } else if rc == SQLITE_DONE {
                break
            } else {
                let err = sqlite3_errcode(db)
                if err == SQLITE_BUSY { return batch }
                if err == SQLITE_READONLY { SQLiteProbe.initShm(codexDBPath) }
                batch.failed += 1
                return batch
            }
        }
        clean["codex-db"] = stamp   // only a fully scanned DB is marked clean
        return batch
    }

    // --- Claude Code direct JSONL transcripts -------------------------------------

    /// True when Claude Code's configured ANTHROPIC_BASE_URL points at this proxy:
    /// its traffic already lands in LiteLLMSource, so its local transcripts must stay
    /// out of the local stream (zero double-counting).
    private func claudeUsesProxy() -> Bool {
        let proxyBase = Config.baseURL
        if let data = FileManager.default.contents(atPath: claudeSettingsPath),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let env = obj["env"] as? [String: Any],
           let base = env["ANTHROPIC_BASE_URL"] as? String, !base.isEmpty,
           Config.isSameProxyEndpoint(base, as: proxyBase) {
            return true
        }
        if let envBase = ProcessInfo.processInfo.environment["ANTHROPIC_BASE_URL"], !envBase.isEmpty,
           Config.isSameProxyEndpoint(envBase, as: proxyBase) {
            return true
        }
        if let dotenvBase = Config.envValue(["ANTHROPIC_BASE_URL"], from: Config.envFile), !dotenvBase.isEmpty,
           Config.isSameProxyEndpoint(dotenvBase, as: proxyBase) {
            return true
        }
        return false
    }

    private func scanClaudeCode() -> ScanBatch {
        var batch = ScanBatch()
        if claudeUsesProxy() { return batch }
        let baseURL = URL(fileURLWithPath: claudeProjectsDir, isDirectory: true)
        guard let enumerator = FileManager.default.enumerator(
            at: baseURL,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return batch }
        let now = Date()
        let basePrefix = baseURL.path.hasSuffix("/") ? baseURL.path : baseURL.path + "/"
        var jsonlPaths: [(rel: String, path: String)] = []
        while let fileURL = enumerator.nextObject() as? URL {
            if enumerator.level > 4 { enumerator.skipDescendants(); continue }
            guard fileURL.pathExtension == "jsonl" else { continue }
            let full = fileURL.path
            let rel = full.hasPrefix(basePrefix) ? String(full.dropFirst(basePrefix.count)) : fileURL.lastPathComponent
            jsonlPaths.append((rel, full))
        }
        for (rel, path) in jsonlPaths.sorted(by: { $0.rel < $1.rel }) {
            autoreleasepool {
                guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                      let mtime = attrs[.modificationDate] as? Date,
                      let size = (attrs[.size] as? NSNumber)?.intValue else { return }
                if let c = clean[path], c.mtime == mtime, c.size == size { return }
                let key = "claude:\(rel)"
                let offset = Int64(scalar(key))
                if offset >= size {
                    watermark[key] = Double(size)
                    watermarkDirty = true
                    clean[path] = (mtime: mtime, size: size)
                    return
                }
                guard let fh = FileHandle(forReadingAtPath: path) else { batch.failed += 1; return }
                defer { try? fh.close(); clean[path] = (mtime: mtime, size: size) }
                if offset > 0 { fh.seek(toFileOffset: UInt64(offset)) }
                var carry = Data()
                var consumed: Int64 = 0
                while let chunk = try? fh.read(upToCount: 262_144), !chunk.isEmpty {
                    carry.append(chunk)
                    var startIdx = carry.startIndex
                    while let nl = carry[startIdx...].firstIndex(of: 0x0A) {
                        let lineData = Data(carry[startIdx..<nl])
                        consumed += Int64(nl - startIdx + 1)
                        startIdx = carry.index(after: nl)
                        creditClaudeLine(lineData, relPath: rel, lineEndOffset: offset + consumed, mtime: mtime, now: now, into: &batch)
                    }
                    if startIdx > carry.startIndex {
                        carry.removeSubrange(carry.startIndex..<startIdx)
                    }
                }
                watermark[key] = Double(offset + consumed)
                watermarkDirty = true
            }
        }
        return batch
    }

    private func creditClaudeLine(_ lineData: Data, relPath: String = "", lineEndOffset: Int64 = 0,
                                  mtime: Date, now: Date, into batch: inout ScanBatch) {
        guard let obj = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any],
              (obj["type"] as? String) == "assistant",
              let msg = obj["message"] as? [String: Any],
              let usage = msg["usage"] as? [String: Any] else { return }
        let inp = Self.num(usage["input_tokens"])
        let out = Self.num(usage["output_tokens"])
        let cr = Self.num(usage["cache_read_input_tokens"])
        let cc = Self.num(usage["cache_creation_input_tokens"])
        let prompt = inp + cr + cc
        guard prompt + out > 0 else { return }
        let model = (msg["model"] as? String) ?? ""
        let end: Date
        if let ts = obj["timestamp"] as? String, let d = Self.parseISO(ts) {
            end = min(d, now)
        } else {
            end = min(mtime, now)
        }
        guard now.timeIntervalSince(end) <= Self.retain else { return }
        let start = end.addingTimeInterval(-1)
        let reqId = (obj["requestId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let msgId = (msg["id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let stableId = msgId.map { "claude:msg:\($0)" }
            ?? "claude:\(UsageLedger.stableHash(relPath)):\(lineEndOffset)"
        batch.reqs.append(Req(start: start, end: end, genStart: start,
                              prompt: prompt, completion: out, cached: cr, spend: 0,
                              source: Self.claudeSourceName,
                              model: model.isEmpty ? "claude" : model,
                              id: stableId, costSource: .local, spendKnown: false, gateway: "local",
                              sourceRequestId: reqId ?? msgId))
    }

    // --- shared helpers ----------------------------------------------------------

    private func triple(_ key: String) -> [Double] {
        (watermark[key] as? [Double]) ?? [0, 0, 0]
    }

    private func scalar(_ key: String) -> Double {
        (watermark[key] as? Double) ?? 0
    }

    private func prune() {   // main-confined
        let cutoff = Date().addingTimeInterval(-Self.retain)
        guard reqs.contains(where: { $0.end < cutoff }) else { return }
        reqs = reqs.filter { $0.end >= cutoff }
    }

    func persistWatermark() {   // queue-confined
        guard !passive, watermarkDirty else { return }
        watermarkDirty = false
        guard let data = try? JSONSerialization.data(withJSONObject: watermark, options: [.sortedKeys]) else { return }
        let dir = watermarkURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: watermarkURL, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: watermarkURL.path)
    }

    private static func num(_ any: Any?) -> Double {
        let v: Double
        if let n = any as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { v = n.doubleValue }
        else if let s = any as? String { v = Double(s) ?? 0 }
        else { return 0 }
        return v.isFinite ? v : 0
    }

    private static func columnText(_ stmt: OpaquePointer?, _ i: Int32) -> String? {
        guard let c = sqlite3_column_text(stmt, i) else { return nil }
        return String(cString: c)
    }

    /// SQLite timestamps arrive as epoch seconds, epoch millis, or ISO text — the
    /// shapes local tool databases actually store. Nil when nothing parses.
    private static func columnEpoch(_ stmt: OpaquePointer?, _ i: Int32) -> Date? {
        if sqlite3_column_type(stmt, i) != SQLITE_NULL {
            let v = sqlite3_column_double(stmt, i)
            if v.isFinite, v > 0 {
                let secs = v > 1e11 ? v / 1000 : v
                if secs <= 4_107_753_600 { return Date(timeIntervalSince1970: secs) }
            }
        }
        guard let text = columnText(stmt, i)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        if let v = Double(text), v.isFinite, v > 0 {
            let secs = v > 1e11 ? v / 1000 : v
            if secs <= 4_107_753_600 { return Date(timeIntervalSince1970: secs) }
        }
        if let d = parseISO(text) { return d }
        return nil
    }

    private static func parseISO(_ raw: String) -> Date? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let style = Date.ISO8601FormatStyle(includingFractionalSeconds: text.contains("."))
        if let d = try? style.parse(text) { return d }
        if let d = try? Date.ISO8601FormatStyle(dateTimeSeparator: .space,
                                                includingFractionalSeconds: text.contains(".")).parse(text) { return d }
        return nil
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
    private let onceMode = Config.isCLIMode   // QA/export runs never persist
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

    init(fileURL: URL = Config.appSupportDir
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
        if !LiteLLMSource.canPollDailyActivity() { return }
        guard Date().timeIntervalSince(lastFetched ?? .distantPast) > Config.historyFetchInterval else { return }
        fetch()
    }

    func resetCacheForScopeChange() {
        lastHistoryBody = nil
        lastFetched = nil
    }

    /// One-time cap for the first-launch walk: rows arrive in ~50-hour chunks (~2-4 days
    /// per page), so 18-35 pages cover the ~70-day server retention (the proxy prunes logs
    /// older than that); 40 leaves headroom for a smaller page size (~55KB each).
    private let maxFirstRunPages = 40

    func fetch() {
        // Durable 429 deadline: a rate-limited proxy also holds the daily-history
        // surface (the 5-min poller and forced refreshes alike) until the window lapses.
        guard Config.hasConfiguredProxy, LiteLLMSource.canPollDailyActivity(), Date() >= Config.litellm429Until, !busy, let key = Config.apiKey() else { return }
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
        var items = [
            URLQueryItem(name: "start_date", value: Self.dayKey.string(from: Date().addingTimeInterval(-800 * 86400))),
            URLQueryItem(name: "end_date", value: Self.dayKey.string(from: Date().addingTimeInterval(86400))),
            URLQueryItem(name: "page", value: String(page)),
        ]
        if let uid = Config.scopedUserID {
            items.append(URLQueryItem(name: "user_id", value: uid))
        }
        comps?.queryItems = items
        guard let url = comps?.url else { done(.failure(HistoryFailure(message: "bad history URL"))); return }
        var r = URLRequest(url: url)
        r.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        session.dataTask(with: r) { [weak self] data, resp, err in
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 401 || code == 403 { Config.invalidateKeyCache() }
            if code == 429 { Config.note429(resp) }
            guard err == nil, code == 200, let data else {
                let message: String
                if code == 429, err == nil {
                    let wait = min(120, max(2, Config.parseRetryAfter(
                        (resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After"),
                        now: Date()) ?? 10))
                    message = "rate limited (HTTP 429) — backing off \(Int(wait))s"
                } else {
                    message = err?.localizedDescription ?? "history HTTP \(code)"
                }
                done(.failure(HistoryFailure(message: message)))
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
        // Backfill/verify bursts can be up to 30 requests per cycle — exactly the pattern
        // that must stop when the proxy answers 429. Gate on the shared deadline and
        // stamp it here too so a day-429 renews every surface's quiet period.
        guard LiteLLMSource.canPollDailyActivity(), let key = Config.apiKey(), Date() >= Config.litellm429Until else { return }
        var comps = URLComponents(string: Config.baseURL + "/user/daily/activity")
        var items = [
            URLQueryItem(name: "start_date", value: day),
            URLQueryItem(name: "end_date", value: day),
        ]
        if let uid = Config.scopedUserID {
            items.append(URLQueryItem(name: "user_id", value: uid))
        }
        comps?.queryItems = items
        guard let url = comps?.url else { return }
        var r = URLRequest(url: url)
        r.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        session.dataTask(with: r) { data, resp, err in
            DispatchQueue.main.async {
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if code == 429 { Config.note429(resp) }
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
    /// Shared per-model fold for accrueModels and creditLocalNow: keyed by display
    /// name ("unknown" when blank), spend and tokens both additive.
    private func foldModel(name: String, spend: Double, tokens: Double, into rec: inout DayRec) {
        let label = name.isEmpty ? "unknown" : name
        if let i = rec.models.firstIndex(where: { $0.name == label }) {
            rec.models[i].spend += spend
            rec.models[i].tokens += tokens
        } else {
            rec.models.append(DayRec.ModelRec(name: label, spend: spend, tokens: tokens))
        }
    }

    /// Folds per-model spend/tokens from the live cache into the UTC day buckets using
    /// the same f = overlap/duration spread as every other rate in the app. Runs on the
    /// 60s history timer; spans are folded once each (disjoint [cursor, upto] windows),
    /// ending ≥12s in the past so LiteLLM's ~5s log lag has landed. Rows logged later
    /// than that (deep-sweep stragglers) miss their minute — accepted drift; the day's
    /// authoritative totals remain the server's daily aggregates, and "models" is a
    /// breakdown of them.
    ///
    /// Local (non-proxy) usage is intentionally NOT folded here: every local credit
    /// (Antigravity steps, Factory Direct sessions, Codex threads, Claude Code
    /// transcripts) is folded into `models` exactly once, at ingest time, by
    /// creditLocalNow — folding it here again would double-count.
    func accrueModels(from litellm: LiteLLMSource, now: Date = Date(), allowOnce: Bool = false) {
        guard !onceMode || allowOnce else { return }
        let upto = now.addingTimeInterval(-(Config.logLag + 7))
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
            let groups = litellm.totals(from: segStart, to: segEnd, by: \.model).groups
            if !groups.isEmpty {
                let key = Self.dayKey.string(from: segStart)
                var rec = days[key] ?? DayRec()
                for (name, g) in groups {
                    foldModel(name: name, spend: g.spend, tokens: g.tokens, into: &rec)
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
    private func foldSource(_ r: Req, _ tokens: Double, _ spend: Double, into rec: inout DayRec, allowNegativeSpend: Bool = false) {
        var by = rec.bySource ?? [:]
        let name = String(r.source.prefix(Config.maxSourceLabelChars))
        let cur = by[name] ?? SourceTotals()
        let nextSpend = allowNegativeSpend ? max(0, cur.s + spend) : (cur.s + max(spend, 0))
        by[name] = SourceTotals(t: cur.t + max(tokens, 0), s: nextSpend)
        rec.bySource = Self.capBySource(by)
    }

    private func creditNow(_ r: Req, _ tokens: Double, _ spend: Double, resnapshot: Bool) {
        guard tokens.isFinite, spend.isFinite, tokens > 0 || (resnapshot ? abs(spend) > 1e-12 : spend > 0) else { return }
        let key = Self.dayKey.string(from: r.start)
        var rec = days[key] ?? DayRec()
        if let mark = rec.creditedWatermark.flatMap(Self.watermarkDate), r.start <= mark, !resnapshot {
            return   // already credited in a previous run
        }
        foldSource(r, tokens, spend, into: &rec, allowNegativeSpend: resnapshot)
        if resnapshot && spend < 0 {
            if let idx = rec.models.firstIndex(where: { $0.name == (r.model.isEmpty ? "unknown" : r.model) }) {
                rec.models[idx].spend = max(0, rec.models[idx].spend + spend)
            }
            if rec.spend > 0 {
                rec.spend = max(0, rec.spend + spend)
            }
        }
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
        // The model is folded here — once, at ingest — so every local source's models
        // accrue even when the 60s accrueModels window has already passed. accrueModels
        // deliberately does NOT re-fold local sources (that would double-count).
        foldModel(name: r.model, spend: 0, tokens: max(tokens, 0), into: &rec)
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

    /// Top per-source lines for a span (default 5, plus a single "other" line
    /// combining the stored "Other" fold and the unattributed residual). The dashboard
    /// passes `limit: Int.max` so every attributed app is listed instead of collapsing
    /// the tail into "other"; the menu keeps the compact top-5.
    func sourceLines(_ r: Span, limit: Int = 5) -> [SourceLine] {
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
        var lines = named.filter { $0.key != "Other" }.sorted { $0.value.t > $1.value.t }.prefix(limit)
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

    /// Calendar-month (UTC) rollup for optional personal subscription & monthly budget tracking.
    func currentCalendarMonthSpend(now: Date = Date()) -> (apiSpend: Double, totalTokens: Double, localTokens: Double, daysElapsed: Int, daysInMonth: Int, nextResetDate: Date) {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let comps = cal.dateComponents([.year, .month, .day], from: now)
        let firstOfMonth = cal.date(from: DateComponents(year: comps.year, month: comps.month, day: 1)) ?? cal.startOfDay(for: now)
        let nextResetDate = cal.date(byAdding: .month, value: 1, to: firstOfMonth) ?? firstOfMonth.addingTimeInterval(30 * 86400)
        let daysInMonth = cal.range(of: .day, in: .month, for: firstOfMonth)?.count ?? 30
        let daysElapsed = max(1, min(daysInMonth, comps.day ?? 1))
        let today = cal.startOfDay(for: now)
        var apiSpend = 0.0
        var totalTokens = 0.0
        var localTokens = 0.0
        var day = firstOfMonth
        while day <= today && day < nextResetDate {
            if let rec = days[Self.dayKey.string(from: day)] {
                apiSpend += max(0, rec.spend)
                totalTokens += max(0, rec.tokens) + max(0, rec.localTokens)
                localTokens += max(0, rec.localTokens)
            }
            guard let next = cal.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
        }
        return (apiSpend, totalTokens, localTokens, daysElapsed, daysInMonth, nextResetDate)
    }

    /// Per-model totals across the span's UTC day window, sorted by tokens descending
    /// with a spend tie-breaker, capped at `limit`. The single top-models calculation
    /// shared by the menu's Top Models block (limit 5) and the dashboard's per-range
    /// model rollup (limit .max, which ranks nothing differently). `.all` covers every
    /// stored day — anchored at the earliest known day and, like `chart(.all)`,
    /// tolerant of future-dated buckets under clock skew.
    func topModels(_ r: Span, limit: Int = 5) -> [ModelTotal] {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let today = cal.startOfDay(for: Date())
        let end: Date
        let first: Date
        if r == .all {
            guard let firstStored = firstDay else { return [] }
            first = firstStored
            end = max(today, days.keys.compactMap { Self.dayKey.date(from: $0) }.max() ?? today)
        } else {
            end = today
            first = cal.date(byAdding: .day, value: -(r.spanDays - 1), to: end) ?? end
        }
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

    /// The on-disk per-day model cap: at most 64 entries, ranked tokens-first with a
    /// spend tie-breaker. Internal so the QA fixture can pin the ranking without
    /// writing history files (save() itself is a no-op under --once).
    static func cappedModels(_ models: [DayRec.ModelRec]) -> [DayRec.ModelRec] {
        guard models.count > 64 else { return models }
        return Array(models.sorted { ($0.tokens, $0.spend) > ($1.tokens, $1.spend) }.prefix(64))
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
        // Persist at most the day's top-64 models (the on-disk cap; the in-memory
        // accumulator keeps everything so intra-day merges stay additive). Ranking is
        // tokens-first so high-token zero-spend local models (Antigravity, Factory
        // Direct, Codex) are never dropped in favor of low-token paid proxy rows.
        var payload = days
        for (key, rec) in payload where rec.models.count > 64 {
            payload[key]?.models = Self.cappedModels(rec.models)
        }
        if synchronous {
            let err = saveQueue.sync { Self.writePayload(payload, to: fileURL) }
            if let err { lastError = err }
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
        // Per-bucket proxy/local token split, bucketed identically to `bars` (tokens
        // excludes the legacy grokTokens estimate by construction). The popover's
        // CoreGraphics bar chart draws these two series stacked; empty for the
        // empty-history Chart().
        var proxyBuckets: [Double] = []
        var localBuckets: [Double] = []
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
        var tokProxy = [Double](repeating: 0, count: count)
        var tokLocal = [Double](repeating: 0, count: count)
        var spent = [Double](repeating: 0, count: count)
        var reqs = [Double](repeating: 0, count: count)
        for (key, rec) in days {
            guard let d = Self.dayKey.date(from: key) else { continue }
            let off = cal.dateComponents([.day], from: first, to: d).day ?? -1
            guard off >= 0, off < span else { continue }
            let idx = min(off * count / span, count - 1)
            tok[idx] += rec.tokens + rec.localTokens
            tokProxy[idx] += rec.tokens
            tokLocal[idx] += rec.localTokens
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
                     rangeTok: rangeTok, rangeSpend: rangeSpend, rangeReqs: reqs.reduce(0, +),
                     proxyBuckets: tokProxy, localBuckets: tokLocal)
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
        // Privacy mode: header/comment labels mask, but per-column values stay keyed by
        // the real model names so the numbers still line up with the history store.
        let headerCols = Privacy.enabled ? modelCols.map { Privacy.label(.model, $0) } : modelCols
        let hasLocal = days.values.contains { $0.localTokens > 0 }
        var header = "date,tokens,completion,spend,requests" + (hasLocal ? ",local_tokens" : "")
        for m in headerCols { header += "," + csvField(m + " spend") }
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

/// The spike decision and notification copy, kept free of UNUserNotificationCenter so
/// the --once QA fixture can pin them directly (the fixture binary runs with --once,
/// which disables the notifier itself).
enum SpikeRules {
    /// A spike is either a burn-rate outlier (uncached tok/s over an absolute floor AND
    /// far above the trailing 5-min average) or a steady money burn: the live (or
    /// trailing 5-min) $/hr rate reaching Config.spikeHourlyDollars even while tok/s
    /// never crosses the rate floor — a cheap-but-billed loop outlasting the rate
    /// heuristics still bills real money.
    static func isSpike(burn: Double, fiveBurn: Double, perHour: Double, fivePerHour: Double) -> Bool {
        let rateSpike = burn > Config.spikeFloorTokPerSec
            && burn > fiveBurn * Config.spikeMultiplier
        let hourlySpike = (perHour.isFinite && perHour >= Config.spikeHourlyDollars)
            || (fivePerHour.isFinite && fivePerHour >= Config.spikeHourlyDollars)
        return rateSpike || hourlySpike
    }

    /// Notification body: "culprit — N tok/s uncached · ~$X/hr". The culprit (top live
    /// source · top model) leads when present; the money segment is omitted at/below
    /// zero so a spend-free stream never reads "~$0.00/hr".
    static func bodyText(burn: Double, perHour: Double, culprit: String?) -> String {
        var text = ""
        let name = culprit?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !name.isEmpty { text += name + " — " }
        text += "\(fmt(burn)) tok/s uncached"
        if perHour > 0 { text += " · ~\(money(perHour))/hr" }
        return text
    }
}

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
    private let onceMode = Config.isCLIMode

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
    /// The sustained check covers both trigger paths: a steady-state $/hr loop must hold
    /// across the same consecutive ticks a rate spike needs, so a one-tick accounting
    /// blip can never fire the alert.
    func spikeTick(burn: Double, fiveBurn: Double, perHour: Double, fivePerHour: Double,
                   culprit: String?, warmup: Bool, offline: Bool) {
        guard !onceMode else { return }
        // Popover toggle (default ON).
        guard Config.defaults.object(forKey: Config.spikeAlertsKey) == nil
                || Config.defaults.bool(forKey: Config.spikeAlertsKey) else {
            spikeStreak = 0
            return
        }
        // Skip reconnect noise and the launch/wake warmup.
        guard authorized, !warmup, !offline, burn.isFinite, fiveBurn.isFinite else {
            spikeStreak = 0
            return
        }
        guard SpikeRules.isSpike(burn: burn, fiveBurn: fiveBurn,
                                 perHour: perHour, fivePerHour: fivePerHour) else {
            spikeStreak = 0
            return
        }
        spikeStreak += 1
        guard spikeStreak >= Config.spikeTicks else { return }
        spikeStreak = 0
        let now = Date()
        if let last = lastSpike, now.timeIntervalSince(last) < Config.spikeCooldown { return }
        lastSpike = now
        post(burn: burn, perHour: perHour, culprit: culprit)
    }

    private func post(burn: Double, perHour: Double, culprit: String?) {
        let content = UNMutableNotificationContent()
        content.title = "Token burn spike"
        content.body = SpikeRules.bodyText(burn: burn, perHour: perHour, culprit: culprit)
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

    // A click on the notification (default action) opens the TokenBurn popover:
    // activate the app, then show it against the status item.
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            (NSApp.delegate as? AppDelegate)?.showPopoverFromNotification()
        }
        completionHandler()
    }
}

// MARK: - Popover UI (dark obsidian redesign, v2.0)

/// Popover color themes. `ember` is the original dark-obsidian + amber look;
/// `litellm` ("LiteLLM Dark") and `litellmLight` ("LiteLLM Light") pair LiteLLM Blue
/// (#0117BE) with shadcn/ui dark-slate or white surfaces and a table-first data layout.
/// Persisted under Config.themeKey.
enum TBTheme: String, CaseIterable {
    case litellmLight = "litellm-light"
    case litellm
    case ember

    var displayName: String {
        switch self {
        case .litellmLight: return "LiteLLM Light (default)"
        case .litellm: return "LiteLLM Dark"
        case .ember: return "Ember"
        }
    }
    static var stored: TBTheme {
        if let env = ProcessInfo.processInfo.environment["TOKENBURN_THEME"], let t = TBTheme(rawValue: env) { return t }
        return TBTheme(rawValue: Config.defaults.string(forKey: Config.themeKey) ?? "") ?? .litellmLight
    }
}

/// Design tokens for the popover. Ember mirrors the dashboard's dark obsidian theme
/// (#09090b/#111114/#17171c surfaces, #ffb340 amber, #34d399 emerald, #fb7185 rose);
/// LiteLLM Dark uses neutral dark slate (#090b10/#111420) and LiteLLM Light uses clean
/// white/slate (#f1f5f9/#ffffff) with LiteLLM Blue (#0117BE). Honors macOS Increase
/// Contrast and Reduce Transparency accessibility flags.
private enum TB {
    static var theme: TBTheme = TBTheme.stored
    static var isLiteLLM: Bool { theme == .litellm || theme == .litellmLight }
    static var enhanced: Bool {
        if let e = ProcessInfo.processInfo.environment["TOKENBURN_ENHANCED"] { return e != "0" }
        return Config.defaults.object(forKey: Config.enhancedKey) == nil || Config.defaults.bool(forKey: Config.enhancedKey)
    }
    static var isLight: Bool { theme == .litellmLight }
    static var highContrast: Bool { NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast }
    static var reduceTransparency: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency }

    static func hex(_ v: UInt32, _ a: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat((v >> 16) & 0xff) / 255, green: CGFloat((v >> 8) & 0xff) / 255,
                blue: CGFloat(v & 0xff) / 255, alpha: a)
    }
    static var face: NSColor {
        switch theme {
        case .ember: return hex(0x1a1311)
        case .litellm: return hex(0x101219)
        case .litellmLight: return hex(0xffffff)
        }
    }
    static var wash: NSColor {
        switch theme {
        case .ember: return hex(0x2e211d)
        case .litellm: return hex(0x1c2030)
        case .litellmLight: return hex(0xf1f4fa)
        }
    }
    static var panel: NSColor {
        switch theme {
        case .ember: return hex(0x111114)
        case .litellm: return hex(0x090b10)
        case .litellmLight: return hex(0xf1f5f9)
        }
    }
    static var card: NSColor {
        switch theme {
        case .ember: return hex(0x17171c)
        case .litellm: return hex(0x111420)
        case .litellmLight: return hex(0xffffff)
        }
    }
    static var line: NSColor {
        if highContrast {
            return isLight ? hex(0x0f172a, 0.28) : NSColor.white.withAlphaComponent(0.26)
        }
        switch theme {
        case .ember: return NSColor.white.withAlphaComponent(0.08)
        case .litellm: return hex(0x94a3b8, 0.16)
        case .litellmLight: return hex(0x0f172a, 0.12)
        }
    }
    static var ink: NSColor {
        switch theme {
        case .ember: return hex(0xf4f4f5)
        case .litellm: return hex(0xf8fafc)
        case .litellmLight: return hex(0x080809)
        }
    }
    static var muted: NSColor {
        if highContrast {
            return isLight ? hex(0x334155) : hex(0xcbd5e1)
        }
        switch theme {
        case .ember: return hex(0x8f8f98)
        case .litellm: return hex(0x94a3b8)
        case .litellmLight: return hex(0x475569)
        }
    }
    // Semantic colors (dark-on-light variants keep WCAG AA contrast in LiteLLM Light).
    static var amber: NSColor { isLight ? hex(0xb45309) : NSColor(srgbRed: 1.0, green: 0xb3/255.0, blue: 0x40/255.0, alpha: 1) }
    static var emerald: NSColor { isLight ? hex(0x059669) : NSColor(srgbRed: 0x34/255.0, green: 0xd3/255.0, blue: 0x99/255.0, alpha: 1) }
    static var rose: NSColor { isLight ? hex(0xdc2626) : NSColor(srgbRed: 0xfb/255.0, green: 0x71/255.0, blue: 0x85/255.0, alpha: 1) }
    // Brand accent: filled controls (accent/accentInk/hover/press) and accent-colored
    // text/marks on surfaces (accentText clears WCAG AA on both dark and light cards).
    static var accent: NSColor { isLiteLLM ? hex(0x0117be) : amber }
    static var accentInk: NSColor { isLiteLLM ? hex(0xffffff) : hex(0x241703) }
    static var accentHover: NSColor { isLiteLLM ? hex(0x1a32e0) : hex(0xffc262) }
    static var accentPress: NSColor { isLiteLLM ? hex(0x0010a0) : hex(0xe69c2c) }
    static var accentBorder: NSColor {
        switch theme {
        case .ember: return line
        case .litellm: return hex(0x4d63ff, 0.42)
        case .litellmLight: return hex(0x0117be)
        }
    }
    static var accentText: NSColor {
        switch theme {
        case .ember: return amber
        case .litellm: return hex(0x8594ff)
        case .litellmLight: return hex(0x0117be)
        }
    }
    /// Second chart series (local / direct traffic).
    static var localSeries: NSColor {
        switch theme {
        case .ember: return emerald
        case .litellm: return hex(0x38bdf8)
        case .litellmLight: return hex(0x0284c7)
        }
    }
    static var overlay: NSColor {
        let aEmber: CGFloat = reduceTransparency ? 1.0 : 0.86
        let aLite: CGFloat = reduceTransparency ? 1.0 : 0.94
        switch theme {
        case .ember: return hex(0x111114, aEmber)
        case .litellm: return hex(0x090b10, aLite)
        case .litellmLight: return hex(0xf8fafc, reduceTransparency ? 1.0 : 0.96)
        }
    }
    static var idleDot: NSColor {
        if isLight { return hex(0x64748b) }
        if isLiteLLM || highContrast { return NSColor.white.withAlphaComponent(0.48) }
        return NSColor.white.withAlphaComponent(0.25)
    }
    static var hoverFill: NSColor {
        switch theme {
        case .ember: return NSColor.white.withAlphaComponent(0.07)
        case .litellm: return hex(0x8594ff, 0.12)
        case .litellmLight: return hex(0x0117be, 0.08)
        }
    }
    static var pressedFill: NSColor {
        switch theme {
        case .ember: return NSColor.white.withAlphaComponent(0.12)
        case .litellm: return hex(0x8594ff, 0.20)
        case .litellmLight: return hex(0x0117be, 0.15)
        }
    }
    static func mono(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont {
        NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
    }
    static func sans(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont {
        NSFont.systemFont(ofSize: size, weight: weight)
    }
    /// "TOKENS BURNED · 1 WEEK" -> "Tokens burned · 1 week" (LiteLLM card-title style).
    static func sentenceCase(_ s: String) -> String {
        let lower = s.lowercased()
        let out = lower.prefix(1).uppercased() + lower.dropFirst()
        return out.replacingOccurrences(of: "· last ", with: "· Last ")
    }
    static func activateWindow(_ window: NSWindow?) {
        window?.collectionBehavior.insert(.moveToActiveSpace)
        if #available(macOS 14.0, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
        window?.orderFrontRegardless()
        window?.makeKeyAndOrderFront(nil)
        DispatchQueue.main.async { [weak window] in
            guard let window, window.isVisible, !window.isMiniaturized else { return }
            if #available(macOS 14.0, *) { NSApp.activate() }
            window.makeKeyAndOrderFront(nil)
        }
    }
    static func micro(_ text: String) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.translatesAutoresizingMaskIntoConstraints = false
        l.font = sans(9.5, .semibold)
        l.textColor = muted
        return l
    }
    static func label(_ text: String, size: CGFloat, color: NSColor,
                      weight: NSFont.Weight = .regular, mono: Bool = false) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.translatesAutoresizingMaskIntoConstraints = false
        l.font = mono ? Self.mono(size, weight) : sans(size, weight)
        l.textColor = color
        return l
    }
    static func spacer() -> NSView {
        let v = NSView()
        v.setContentHuggingPriority(.init(1), for: .horizontal)
        v.setContentHuggingPriority(.init(1), for: .vertical)
        v.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        v.setContentCompressionResistancePriority(.init(1), for: .vertical)
        return v
    }
}

/// Small drawn amber bolt (the dashboard brand mark) or 3D glass bolt in LiteLLM themes.
final class BoltView: NSView {
    private static var glassBolt: NSImage? = {
        let candidates: [URL?] = [
            Bundle.main.url(forResource: "tokenburn", withExtension: "png", subdirectory: "icons"),
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath + "/icons/tokenburn.png"),
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath + "/site/tokenburn-glass.png"),
        ]
        for u in candidates.compactMap({ $0 }) {
            if let img = NSImage(contentsOf: u) { return img }
        }
        return nil
    }()

    init(size: CGFloat) {
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: size),
            heightAnchor.constraint(equalToConstant: size),
        ])
    }
    required init?(coder: NSCoder) { fatalError("unsupported") }
    override func draw(_ dirtyRect: NSRect) {
        if TB.isLiteLLM, let img = Self.glassBolt {
            img.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1.0)
            return
        }
        let s = bounds.width
        // The dashboard's bolt path (24x24 SVG box), y flipped for AppKit coordinates.
        func pt(_ x: CGFloat, _ y: CGFloat) -> NSPoint {
            NSPoint(x: x / 24 * s, y: (24 - y) / 24 * s)
        }
        let p = NSBezierPath()
        p.move(to: pt(13, 2))
        p.line(to: pt(4.5, 13.5))
        p.line(to: pt(10, 13.5))
        p.line(to: pt(9, 22))
        p.line(to: pt(18, 10.5))
        p.line(to: pt(12.4, 10.5))
        p.close()
        TB.accentText.setFill()
        p.fill()
    }
}

/// Compatibility qualifier pill ("for LiteLLM") shown in LiteLLM themes: outlined
/// tinted badge (never an official logo lockup) with an explicit staticText AX role.
final class LiteLLMBadgeView: NSView {
    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.borderWidth = 1
        layer?.borderColor = TB.accentText.withAlphaComponent(0.38).cgColor
        layer?.backgroundColor = TB.accent.withAlphaComponent(TB.isLight ? 0.10 : 0.22).cgColor
        let l = TB.label("for LiteLLM", size: 10, color: TB.accentText, weight: .semibold)
        addSubview(l)
        NSLayoutConstraint.activate([
            l.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            l.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            l.centerYAnchor.constraint(equalTo: centerYAnchor),
            heightAnchor.constraint(equalToConstant: 17),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel("Compatible with LiteLLM")
        toolTip = "Independent companion compatible with the LiteLLM proxy"
    }
    required init?(coder: NSCoder) { fatalError("unsupported") }
}

/// A custom clickable pill used for every interactive element in the popover: rounded
/// obsidian surface, hover highlight, pressed dimming, optional checkmark (toggles) and
/// an optional trailing key hint. VoiceOver sees a real button (accessibilityRole +
/// accessibilityPerformPress), so the custom chrome stays fully accessible.
final class PillButton: NSView {
    var onPress: (() -> Void)?
    private(set) var title = ""
    private(set) var keyHint = ""
    private(set) var isChecked = false
    private var axLabel = ""

    private let label = NSTextField(labelWithString: "")
    private let check = NSTextField(labelWithString: " ")
    private var fill: NSColor
    private var hoverFill: NSColor
    private var pressedFill: NSColor
    private var inkColor: NSColor
    private var hintColor: NSColor
    private let hoverInkColor: NSColor?
    private let showsCheck: Bool
    private var hover = false { didSet { syncLayer() } }
    private var pressed = false { didSet { syncLayer() } }
    private var tracking: NSTrackingArea?
    private let checkWidth: NSLayoutConstraint
    private let iconView = NSImageView()
    /// SF Symbol name when this pill is an icon button (label hidden); nil for text pills.
    private(set) var symbolName: String?
    var displayTitle: String? = nil { didSet { syncDisplayMode(); renderTitle() } }
    var showKeyHint: Bool = true { didSet { renderTitle() } }

    init(title: String,
         fill: NSColor,
         ink: NSColor,
         hoverFill: NSColor,
         pressedFill: NSColor? = nil,
         corner: CGFloat = 7,
         height: CGFloat = 26,
         keyHint: String = "",
         hintColor: NSColor? = nil,
         showsCheck: Bool = false,
         hoverInk: NSColor? = nil,
         symbol: String? = nil,
         iconWidth: CGFloat? = nil,
         axLabel: String? = nil) {
        self.fill = fill
        self.hoverFill = hoverFill
        self.pressedFill = pressedFill ?? hoverFill
        self.inkColor = ink
        self.hintColor = hintColor ?? TB.muted
        self.hoverInkColor = hoverInk
        self.showsCheck = showsCheck
        self.checkWidth = check.widthAnchor.constraint(equalToConstant: showsCheck ? 13 : 0)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = corner
        layer?.borderWidth = 1
        layer?.borderColor = TB.line.cgColor
        translatesAutoresizingMaskIntoConstraints = false
        check.translatesAutoresizingMaskIntoConstraints = false
        check.font = TB.sans(10.5, .bold)
        check.textColor = TB.accentText
        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = TB.sans(12)
        label.textColor = ink
        label.usesSingleLineMode = true
        label.maximumNumberOfLines = 1
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        let row = NSStackView(views: showsCheck ? [check, label] : [label])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 2
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.centerXAnchor.constraint(equalTo: centerXAnchor),
            row.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 9),
            row.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -9),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            heightAnchor.constraint(equalToConstant: height),
            checkWidth,
        ])
        setTitle(title, hint: keyHint)
        self.axLabel = axLabel ?? title
        if let symbol {
            label.isHidden = true
            iconView.translatesAutoresizingMaskIntoConstraints = false
            iconView.imageScaling = .scaleProportionallyDown
            addSubview(iconView)
            NSLayoutConstraint.activate([
                iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
                iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
                iconView.widthAnchor.constraint(equalToConstant: 16),
                iconView.heightAnchor.constraint(equalToConstant: 16),
            ])
            if let iconWidth { widthAnchor.constraint(equalToConstant: iconWidth).isActive = true }
            setSymbol(symbol)
        }
        syncLayer()
    }

    func setSymbol(_ name: String) {
        symbolName = name
        let cfg = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        iconView.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
        renderTitle()
    }

    required init?(coder: NSCoder) { fatalError("unsupported") }

    func setTitle(_ text: String, hint: String? = nil) {
        title = text
        if let hint { keyHint = hint }
        renderTitle()
    }

    func setFont(_ font: NSFont) {
        label.font = font
        renderTitle()
    }

    private func syncDisplayMode() {
        if displayTitle != nil {
            label.isHidden = false
            iconView.isHidden = true
        } else if symbolName != nil {
            label.isHidden = true
            iconView.isHidden = false
        }
    }

    func setInk(_ color: NSColor) {
        inkColor = color
        renderTitle()
    }

    func setColors(fill: NSColor, hoverFill: NSColor, pressedFill: NSColor, ink: NSColor) {
        self.fill = fill
        self.hoverFill = hoverFill
        self.pressedFill = pressedFill
        self.inkColor = ink
        syncLayer()
    }

    func setChecked(_ on: Bool) {
        isChecked = on
        check.stringValue = on ? "✓" : " "
    }

    private func syncLayer() {
        layer?.backgroundColor = (pressed ? pressedFill : hover ? hoverFill : fill).cgColor
        renderTitle()
    }

    private func renderTitle() {
        let ink = hoverInkColor != nil && (hover || pressed) ? hoverInkColor! : inkColor
        if let dt = displayTitle {
            let t = NSMutableAttributedString(string: dt, attributes: [
                .font: label.font ?? TB.sans(12),
                .foregroundColor: ink,
            ])
            if showKeyHint && !keyHint.isEmpty {
                t.append(NSAttributedString(string: "  " + keyHint, attributes: [
                    .font: TB.sans(11),
                    .foregroundColor: hintColor,
                ]))
            }
            label.attributedStringValue = t
            return
        }
        if symbolName != nil { iconView.contentTintColor = ink; return }
        let t = NSMutableAttributedString(string: title, attributes: [
            .font: label.font ?? TB.sans(12),
            .foregroundColor: ink,
        ])
        if showKeyHint && !keyHint.isEmpty {
            t.append(NSAttributedString(string: "  " + keyHint, attributes: [
                .font: TB.sans(11),
                .foregroundColor: hintColor,
            ]))
        }
        label.attributedStringValue = t
    }

    var isEnabled: Bool = true {
        didSet {
            alphaValue = isEnabled ? 1.0 : 0.45
            if !isEnabled { hover = false; pressed = false }
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = tracking { removeTrackingArea(existing) }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { if isEnabled { hover = true } }
    override func mouseExited(with event: NSEvent) { hover = false; pressed = false }

    override func mouseDown(with event: NSEvent) { if isEnabled { pressed = true } }

    override func mouseUp(with event: NSEvent) {
        let inside = NSPointInRect(convert(event.locationInWindow, from: nil), bounds)
        pressed = false
        if isEnabled && inside { onPress?() }
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityLabel() -> String? { axLabel }
    override func accessibilityValue() -> Any? { showsCheck ? (isChecked ? "on" : "off") : nil }
    override func accessibilityPerformPress() -> Bool { guard isEnabled else { return false }; onPress?(); return true }
}

/// The 1D/1W/1M/1Y period selector: four equal segments, the active one amber-filled
/// with dark ink. Selecting a segment reports through onSelect without closing the
/// popover.
final class SegmentedPeriodBar: NSView {
    var onSelect: ((HistoryStore.Span) -> Void)?
    private(set) var buttons: [PillButton] = []
    private(set) var selected: HistoryStore.Span = .week
    private let order: [HistoryStore.Span] = HistoryStore.Span.cycleOrder
    private static let labels: [HistoryStore.Span: String] = [.day: "1D", .week: "1W", .month: "1M", .year: "1Y"]

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.backgroundColor = (TB.isLiteLLM ? TB.wash : (TB.isLight ? NSColor.black.withAlphaComponent(0.04) : NSColor.white.withAlphaComponent(0.05))).cgColor
        layer?.borderWidth = TB.isLiteLLM ? 0 : 1
        layer?.borderColor = TB.line.cgColor
        let row = NSStackView()
        row.orientation = .horizontal
        row.distribution = .fillEqually
        row.spacing = 3
        row.translatesAutoresizingMaskIntoConstraints = false
        for span in order {
            let b = PillButton(title: Self.labels[span] ?? "?",
                               fill: .clear,
                               ink: TB.muted,
                               hoverFill: TB.hoverFill,
                               pressedFill: TB.pressedFill,
                               corner: 8,
                               height: 25)
            b.layer?.borderWidth = 0
            b.onPress = { [weak self] in self?.select(span) }
            buttons.append(b)
            row.addArrangedSubview(b)
        }
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            row.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
        ])
        renderSelection()
    }
    required init?(coder: NSCoder) { fatalError("unsupported") }

    /// Programmatic/keyboard selection path; fires onSelect like a click does.
    func select(_ span: HistoryStore.Span) {
        selected = span
        renderSelection()
        onSelect?(span)
    }

    /// State-only refresh (no onSelect side effects); used when redrawing content.
    func setSelected(_ span: HistoryStore.Span) {
        selected = span
        renderSelection()
    }

    private func renderSelection() {
        for (i, b) in buttons.enumerated() {
            let active = order[i] == selected
            if active {
                if TB.isLiteLLM {
                    b.setColors(fill: TB.isLight ? .white : TB.hex(0x282f46), hoverFill: TB.isLight ? .white : TB.hex(0x282f46), pressedFill: TB.pressedFill, ink: TB.accentText)
                    b.layer?.borderWidth = 0
                } else {
                    b.setColors(fill: TB.accent, hoverFill: TB.accentHover, pressedFill: TB.accentPress, ink: TB.accentInk)
                    b.layer?.borderWidth = 0
                }
            } else {
                b.setColors(fill: .clear, hoverFill: TB.hoverFill, pressedFill: TB.pressedFill, ink: TB.muted)
                b.layer?.borderWidth = 0
            }
        }
    }
}

/// Rounded obsidian container for popover sections.
class CardView: NSView {
    let stack: NSStackView

    init(edge: CGFloat = 10, spacing: CGFloat = 8) {
        stack = NSStackView()
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = TB.isLiteLLM ? 12 : 10
        layer?.borderWidth = 1
        layer?.borderColor = TB.line.cgColor
        layer?.backgroundColor = TB.card.cgColor
        translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .width
        stack.spacing = spacing
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: edge),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -edge),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: edge),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -edge),
        ])
    }

    required init?(coder: NSCoder) { fatalError("unsupported") }

    private let outerRing = CALayer()
    override func layout() {
        super.layout()
        if (layer?.borderWidth ?? 0) == 0 {
            layer?.masksToBounds = false
            outerRing.removeFromSuperlayer()
            layer?.shadowOpacity = 0
            return
        }
        guard TB.enhanced, let l = layer else { outerRing.removeFromSuperlayer(); layer?.shadowOpacity = 0; return }
        // Crisp unblurred outer ring + tight elevation shadow (matching tokenburn.neural-forge.io .kpi-card).
        let halo = TB.isLiteLLM ? TB.accentText : TB.amber
        l.masksToBounds = false
        l.shadowColor = (TB.isLiteLLM ? TB.hex(0x0a0f32) : halo).cgColor
        l.shadowOpacity = TB.isLight ? 0.06 : 0.28
        l.shadowRadius = 2
        l.shadowOffset = CGSize(width: 0, height: -1)
        outerRing.frame = bounds.insetBy(dx: -2.5, dy: -2.5)
        outerRing.cornerRadius = l.cornerRadius + 2.5
        outerRing.borderWidth = 1
        outerRing.borderColor = halo.withAlphaComponent(TB.isLight ? 0.13 : 0.24).cgColor
        if outerRing.superlayer == nil { l.insertSublayer(outerRing, at: 0) }
    }
}

/// The upper trace includes local tokens. The lower trace represents the proxy.
final class SparkChartView: NSView {
    struct Model: Equatable {
        var proxy: [Double] = []
        var local: [Double] = []
        var peakIdx = -1
    }
    private(set) var chartModel = Model()
    private var pointerX: CGFloat?
    private var region: NSTrackingArea?
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let region { removeTrackingArea(region) }
        let area = NSTrackingArea(rect:.zero,options:[.inVisibleRect,.mouseMoved,.mouseEnteredAndExited,.activeAlways],owner:self,userInfo:nil)
        region = area
        addTrackingArea(area)
    }
    override func mouseMoved(with event: NSEvent) {
        pointerX = convert(event.locationInWindow,from:nil).x
        needsDisplay = true
    }
    override func mouseExited(with event: NSEvent) { pointerX = nil; needsDisplay = true }


    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 86).isActive = true
    }
    required init?(coder: NSCoder) { fatalError("unsupported") }

    func configure(proxy: [Double], local: [Double], peakIdx: Int) {
        chartModel = Model(proxy: proxy, local: local, peakIdx: peakIdx)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let proxy = chartModel.proxy
        let local = chartModel.local
        let count = max(proxy.count, local.count)
        if !TB.isLiteLLM {
            let baseline = NSBezierPath(rect: NSRect(x: 0, y: 0, width: bounds.width, height: 1))
            TB.line.setFill()
            baseline.fill()
        }
        guard count > 0 else { return }
        let drawH = bounds.height - (TB.isLiteLLM ? 14 : 4)
        // Subtle dashed reference gridlines
        let fracs: [CGFloat] = TB.isLiteLLM ? [0.0, 0.45, 0.88] : [0.5, 1.0]
        for frac in fracs {
            let gy = floor((TB.isLiteLLM ? 2 : 1) + drawH * frac) + 0.5
            let g = NSBezierPath()
            g.move(to: NSPoint(x: TB.isLiteLLM ? 4 : 0, y: gy))
            g.line(to: NSPoint(x: TB.isLiteLLM ? bounds.width - 4 : bounds.width, y: gy))
            g.lineWidth = TB.isLiteLLM ? 0.75 : 0.5
            g.setLineDash(TB.isLiteLLM ? [2, 4] : [2, 3], count: 2, phase: 0)
            TB.line.setStroke()
            g.stroke()
        }
        let totals = (0..<count).map { i in
            (i < proxy.count ? proxy[i] : 0) + (i < local.count ? local[i] : 0)
        }
        guard let maximum = totals.max(), maximum.isFinite, maximum > 0 else { return }
        if TB.isLiteLLM {
            let color = TB.accentText
            let x0: CGFloat = 4
            let x1: CGFloat = max(x0 + 4, bounds.width - 4)
            let path = NSBezierPath()
            var lastPt = NSPoint(x: x1, y: 4 + drawH * 0.62)
            if count == 1 {
                let y0 = 4 + drawH * 0.62
                path.move(to: NSPoint(x: x0, y: y0))
                path.line(to: NSPoint(x: x1, y: y0))
                lastPt = NSPoint(x: x1, y: y0)
            } else {
                var prev = NSPoint.zero
                for (i, value) in totals.enumerated() {
                    let x = x0 + (x1 - x0) * CGFloat(i) / CGFloat(count - 1)
                    let pt = NSPoint(x: x, y: 4 + CGFloat(value / maximum) * drawH)
                    if i == 0 { path.move(to: pt) }
                    else {
                        let mid = (prev.x + x) / 2
                        path.curve(to: pt, controlPoint1: NSPoint(x: mid, y: prev.y), controlPoint2: NSPoint(x: mid, y: pt.y))
                    }
                    prev = pt
                }
                lastPt = prev
            }
            let fillPath = path.copy() as! NSBezierPath
            fillPath.line(to: NSPoint(x: lastPt.x, y: 2))
            fillPath.line(to: NSPoint(x: x0, y: 2))
            fillPath.close()
            if let grad = NSGradient(starting: color.withAlphaComponent(TB.isLight ? 0.25 : 0.30),
                                     ending: color.withAlphaComponent(0.01)) {
                NSGraphicsContext.saveGraphicsState()
                fillPath.addClip()
                grad.draw(in: NSRect(x: x0, y: 2, width: x1 - x0, height: bounds.height - 2), angle: 270)
                NSGraphicsContext.restoreGraphicsState()
            }
            path.lineWidth = 2.25
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            color.setStroke()
            path.stroke()
            color.setFill()
            NSBezierPath(ovalIn: NSRect(x: lastPt.x - 3.75, y: lastPt.y - 3.75, width: 7.5, height: 7.5)).fill()
            if let x = pointerX {
                let i = min(count - 1, max(0, Int((x / max(bounds.width, 1) * CGFloat(count - 1)).rounded())))
                let label = (bigFmt(totals[i]) + " tokens") as NSString
                let attributes: [NSAttributedString.Key: Any] = [.font: TB.mono(10.5, .semibold), .foregroundColor: NSColor.white]
                let w = label.size(withAttributes: attributes).width + 14
                let r = NSRect(x: max(0, min(x - w / 2, max(0, bounds.width - w))), y: bounds.height - 20, width: w, height: 20)
                TB.muted.setFill()
                NSRect(x: x, y: 0, width: 0.75, height: bounds.height).fill()
                TB.hex(0x0a0f32).setFill()
                NSBezierPath(roundedRect: r, xRadius: 6, yRadius: 6).fill()
                label.draw(at: NSPoint(x: r.minX + 7, y: r.minY + 3), withAttributes: attributes)
            }
            return
        }
        func trace(_ series:[Double], _ color:NSColor) {
            guard !series.isEmpty else { return }
            let path = NSBezierPath()
            var prev = NSPoint.zero
            for (i,value) in series.enumerated() {
                let x = 2 + (bounds.width - 4) * CGFloat(i) / CGFloat(max(1,count - 1))
                let point = NSPoint(x:x,y:2+CGFloat(value/maximum)*drawH)
                if i == 0 { path.move(to:point) }
                else {
                    let mid = (prev.x+x)/2
                    path.curve(to:point,controlPoint1:NSPoint(x:mid,y:prev.y),controlPoint2:NSPoint(x:mid,y:point.y))
                }
                prev = point
            }
            path.lineWidth = 1.8
            color.setStroke()
            path.stroke()
            color.setFill()
            NSBezierPath(ovalIn:NSRect(x:prev.x-2,y:prev.y-2,width:4,height:4)).fill()
            path.line(to:NSPoint(x:prev.x,y:1))
            path.line(to:NSPoint(x:2,y:1))
            path.close()
            color.withAlphaComponent(0.11).setFill()
            path.fill()
        }
        if local.contains(where:{$0 > 0}) { trace(totals,TB.localSeries) }
        trace(proxy,TB.accentText)
        if let x = pointerX {
            let i = min(count-1,max(0,Int((x / max(bounds.width,1) * CGFloat(count-1)).rounded())))
            let label = (bigFmt(totals[i]) + " tok") as NSString
            let attributes: [NSAttributedString.Key:Any] = [.font:TB.mono(10.5,.semibold),.foregroundColor:NSColor.white]
            let w = label.size(withAttributes:attributes).width+14
            let r = NSRect(x:max(0,min(x-w/2,max(0,bounds.width-w))),y:bounds.height-20,width:w,height:20)
            TB.muted.setFill()
            NSRect(x:x,y:0,width:0.75,height:bounds.height).fill()
            TB.hex(0x0a0f32).setFill()
            NSBezierPath(roundedRect:r,xRadius:6,yRadius:6).fill()
            label.draw(at:NSPoint(x:r.minX+7,y:r.minY+3),withAttributes:attributes)
        }
    }
}

/// CoreGraphics progress bar inside BudgetStripView so the fill width always tracks
/// the live bounds width without depending on subview layout pass ordering.
final class BudgetProgressBarView: NSView {
    var fraction: Double = 0 { didSet { needsDisplay = true } }
    var barColor: NSColor = TB.accentText { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.height / 2
        let track = TB.isLiteLLM
            ? (TB.isLight ? TB.hex(0x0117be, 0.08) : NSColor.white.withAlphaComponent(0.10))
            : TB.line
        track.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: r, yRadius: r).fill()
        guard fraction > 0, bounds.width > 0 else { return }
        let fillW = min(bounds.width, max(bounds.height, bounds.width * CGFloat(fraction)))
        let fillRect = NSRect(x: 0, y: 0, width: fillW, height: bounds.height)
        if TB.isLiteLLM && barColor == TB.accentText,
           let grad = NSGradient(starting: TB.accent, ending: TB.hex(0x3b82f6)) {
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(roundedRect: fillRect, xRadius: r, yRadius: r).addClip()
            grad.draw(in: fillRect, angle: 0)
            NSGraphicsContext.restoreGraphicsState()
        } else {
            barColor.setFill()
            NSBezierPath(roundedRect: fillRect, xRadius: r, yRadius: r).fill()
        }
    }
}

/// 28x28 CoreGraphics conic progress ring for BudgetStripView.
final class BudgetRingView: NSView {
    var fraction: Double = 0 { didSet { needsDisplay = true } }
    var ringColor: NSColor = TB.accentText { didSet { needsDisplay = true } }
    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 28, height: 28))
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 28).isActive = true
        heightAnchor.constraint(equalToConstant: 28).isActive = true
    }
    required init?(coder: NSCoder) { fatalError("unsupported") }
    override func draw(_ dirtyRect: NSRect) {
        let c = NSPoint(x: bounds.midX, y: bounds.midY)
        let r: CGFloat = 11.5
        let track = NSBezierPath()
        track.appendArc(withCenter: c, radius: r, startAngle: 0, endAngle: 360)
        track.lineWidth = 3.2
        TB.line.setStroke()
        track.stroke()
        let clamped = min(1.0, max(0.0, fraction))
        if clamped > 0 {
            let arc = NSBezierPath()
            arc.appendArc(withCenter: c, radius: r, startAngle: 90, endAngle: 90 - CGFloat(clamped * 360.0), clockwise: true)
            arc.lineWidth = 3.2
            arc.lineCapStyle = .round
            ringColor.setStroke()
            arc.stroke()
        }
    }
}

/// Collapsible virtual-key budget burn-down & RPM/TPM headroom strip inside SummaryCardView.
/// Hidden when the active key exposes neither `max_budget` nor rate limits, so unconstrained
/// keys and default fixtures keep zero extra height.
final class BudgetStripView: NSView {
    private(set) var leftLabel: NSTextField!
    private(set) var rightLabel: NSTextField!
    private(set) var subNoteLabel: NSTextField!
    private(set) var fraction: Double = 0
    var onPress: (() -> Void)?
    private let divider = NSView()
    private let ring = BudgetRingView()
    private let bar = BudgetProgressBarView()
    private var barHeight: NSLayoutConstraint!
    private let washCard = NSView()
    private let pillTitleLabel = TB.label("", size: 12.5, color: TB.ink, weight: .semibold)
    private let pillSubLabel = TB.label("", size: 11.5, color: TB.muted, mono: true)
    private let pillRightLabel = TB.label("", size: 12.5, color: TB.ink, weight: .semibold, mono: true)
    private let legacyRow = NSStackView()
    private var hover = false { didSet { syncWashFill() } }
    private var tracking: NSTrackingArea?

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        divider.wantsLayer = true
        divider.layer?.backgroundColor = TB.line.cgColor
        divider.translatesAutoresizingMaskIntoConstraints = false
        divider.heightAnchor.constraint(equalToConstant: 1).isActive = true

        leftLabel = TB.label("", size: 10.5, color: TB.ink, weight: .semibold, mono: true)
        leftLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        rightLabel = TB.label("", size: 10, color: TB.muted, mono: true)
        rightLabel.alignment = .right
        rightLabel.lineBreakMode = .byTruncatingTail
        rightLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        legacyRow.orientation = .horizontal
        legacyRow.alignment = .centerY
        legacyRow.spacing = 8

        bar.translatesAutoresizingMaskIntoConstraints = false
        barHeight = bar.heightAnchor.constraint(equalToConstant: 5)
        barHeight.isActive = true

        subNoteLabel = TB.label("", size: 10, color: TB.muted, mono: true)
        subNoteLabel.lineBreakMode = .byTruncatingTail
        subNoteLabel.isHidden = true

        if TB.isLiteLLM {
            washCard.wantsLayer = true
            washCard.layer?.cornerRadius = 14
            washCard.layer?.backgroundColor = TB.wash.cgColor
            washCard.translatesAutoresizingMaskIntoConstraints = false

            let midCol = NSStackView(views: [pillTitleLabel, pillSubLabel])
            midCol.orientation = .vertical
            midCol.alignment = .leading
            midCol.spacing = 1
            pillRightLabel.alignment = .right
            pillRightLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

            let pillRow = NSStackView(views: [ring, midCol, TB.spacer(), pillRightLabel])
            pillRow.orientation = .horizontal
            pillRow.alignment = .centerY
            pillRow.spacing = 10
            pillRow.translatesAutoresizingMaskIntoConstraints = false
            washCard.addSubview(pillRow)
            NSLayoutConstraint.activate([
                pillRow.leadingAnchor.constraint(equalTo: washCard.leadingAnchor, constant: 12),
                pillRow.trailingAnchor.constraint(equalTo: washCard.trailingAnchor, constant: -12),
                pillRow.topAnchor.constraint(equalTo: washCard.topAnchor, constant: 10),
                pillRow.bottomAnchor.constraint(equalTo: washCard.bottomAnchor, constant: -10),
            ])

            // Keep legacy views in a zero-height hidden container so test assertions on
            // leftLabel / rightLabel / subNoteLabel keep exact string parity.
            legacyRow.addArrangedSubview(leftLabel)
            legacyRow.addArrangedSubview(rightLabel)
            legacyRow.isHidden = true
            divider.isHidden = true
            bar.isHidden = true

            let outer = NSStackView(views: [washCard, subNoteLabel, legacyRow])
            outer.orientation = .vertical
            outer.alignment = .leading
            outer.spacing = 5
            outer.translatesAutoresizingMaskIntoConstraints = false
            addSubview(outer)
            NSLayoutConstraint.activate([
                washCard.widthAnchor.constraint(equalTo: outer.widthAnchor),
                subNoteLabel.widthAnchor.constraint(equalTo: outer.widthAnchor),
                outer.leadingAnchor.constraint(equalTo: leadingAnchor),
                outer.trailingAnchor.constraint(equalTo: trailingAnchor),
                outer.topAnchor.constraint(equalTo: topAnchor, constant: 2),
                outer.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
        } else {
            legacyRow.addArrangedSubview(ring)
            legacyRow.addArrangedSubview(leftLabel)
            legacyRow.addArrangedSubview(TB.spacer())
            legacyRow.addArrangedSubview(rightLabel)

            let outer = NSStackView(views: [divider, legacyRow, bar, subNoteLabel])
            outer.orientation = .vertical
            outer.alignment = .leading
            outer.spacing = 6
            outer.translatesAutoresizingMaskIntoConstraints = false
            addSubview(outer)
            NSLayoutConstraint.activate([
                divider.widthAnchor.constraint(equalTo: outer.widthAnchor),
                legacyRow.widthAnchor.constraint(equalTo: outer.widthAnchor),
                bar.widthAnchor.constraint(equalTo: outer.widthAnchor),
                subNoteLabel.widthAnchor.constraint(equalTo: outer.widthAnchor),
                outer.leadingAnchor.constraint(equalTo: leadingAnchor),
                outer.trailingAnchor.constraint(equalTo: trailingAnchor),
                outer.topAnchor.constraint(equalTo: topAnchor, constant: 2),
                outer.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
        }
        isHidden = true
    }
    required init?(coder: NSCoder) { fatalError("unsupported") }

    private func syncWashFill() {
        guard TB.isLiteLLM else { return }
        washCard.layer?.backgroundColor = (hover ? TB.hoverFill : TB.wash).cgColor
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = tracking { removeTrackingArea(t) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }
    override func mouseEntered(with event: NSEvent) { if onPress != nil { hover = true } }
    override func mouseExited(with event: NSEvent) { hover = false }
    override func mouseUp(with event: NSEvent) {
        let inside = NSPointInRect(convert(event.locationInWindow, from: nil), bounds)
        if inside { onPress?() }
    }
    override func resetCursorRects() {
        super.resetCursorRects()
        if onPress != nil { addCursorRect(bounds, cursor: .pointingHand) }
    }

    func configure(budget: KeyBudgetInfo?, liveRPM: Double, liveTPM: Double,
                   subscription: SubscriptionPopoverSummary? = nil, now: Date = Date()) {
        let hasProxyQuota = budget?.hasDisplayableQuota == true
        guard hasProxyQuota || subscription != nil else {
            isHidden = true
            subNoteLabel.isHidden = true
            return
        }
        isHidden = false
        if !hasProxyQuota, let sub = subscription {
            subNoteLabel.isHidden = true
            if let cap = sub.monthlyCapUSD, cap > 0 {
                let prefix = TB.isLiteLLM ? "Monthly budget" : "MONTHLY BUDGET"
                leftLabel.stringValue = "\(prefix) \(compactMoney(sub.mtdTotalUSD)) / \(compactMoney(cap))"
                fraction = min(1.0, max(0.0, sub.mtdTotalUSD / cap))
                bar.fraction = fraction
                bar.barColor = fraction >= 0.90 ? TB.rose : (fraction >= 0.75 ? TB.amber : TB.accentText)
                ring.fraction = fraction
                ring.ringColor = bar.barColor
                bar.isHidden = TB.isLiteLLM ? true : false
                barHeight.constant = TB.isLiteLLM ? 0 : 5
                pillTitleLabel.stringValue = "Monthly budget"
                pillSubLabel.stringValue = "\(compactMoney(sub.mtdTotalUSD)) of \(compactMoney(cap))"
                let rem = max(0, cap - sub.mtdTotalUSD)
                pillRightLabel.stringValue = "\(compactMoney(rem)) left  ›"
            } else {
                let prefix = TB.isLiteLLM ? "Monthly AI spend" : "MONTHLY AI SPEND"
                leftLabel.stringValue = "\(prefix) \(compactMoney(sub.mtdTotalUSD))"
                fraction = 0
                bar.fraction = 0
                ring.fraction = 0
                bar.isHidden = true
                barHeight.constant = 0
                pillTitleLabel.stringValue = "Monthly AI spend"
                pillSubLabel.stringValue = "\(compactMoney(sub.monthlySubsUSD)) subs + \(compactMoney(sub.mtdAPISpendUSD)) API"
                pillRightLabel.stringValue = "\(compactMoney(sub.mtdTotalUSD))  ›"
            }
            rightLabel.stringValue = "\(compactMoney(sub.monthlySubsUSD)) subs + \(compactMoney(sub.mtdAPISpendUSD)) API"
            rightLabel.isHidden = false
            return
        }

        let b = budget!
        if let maxB = b.maxBudget, maxB > 0 {
            let durTag = b.budgetDuration.map { " (\($0))" } ?? ""
            let prefix = TB.isLiteLLM ? "Budget\(durTag)" : "BUDGET\(durTag.uppercased())"
            leftLabel.stringValue = "\(prefix) \(compactMoney(b.spend)) / \(compactMoney(maxB))"
            fraction = min(1.0, max(0.0, b.spend / maxB))
            bar.fraction = fraction
            bar.barColor = fraction >= 0.90 ? TB.rose : (fraction >= 0.75 ? TB.amber : TB.accentText)
            ring.fraction = fraction
            ring.ringColor = bar.barColor
            bar.isHidden = TB.isLiteLLM ? true : false
            barHeight.constant = TB.isLiteLLM ? 0 : 5
            let durTitle: String = {
                switch b.budgetDuration?.lowercased() {
                case "1d", "24h": return "Daily budget"
                case "7d", "1w": return "Weekly budget"
                case "30d", "1m": return "Monthly budget"
                default: return "Key budget"
                }
            }()
            pillTitleLabel.stringValue = durTitle
            pillSubLabel.stringValue = "\(compactMoney(b.spend)) of \(compactMoney(maxB))"
            let rem = max(0, maxB - b.spend)
            pillRightLabel.stringValue = "\(compactMoney(rem)) left  ›"
        } else {
            leftLabel.stringValue = TB.isLiteLLM ? "Key limits" : "KEY LIMITS"
            fraction = 0
            bar.fraction = 0
            ring.fraction = 0
            bar.isHidden = true
            barHeight.constant = 0
            pillTitleLabel.stringValue = "Key limits"
            pillSubLabel.stringValue = "Active rate limits"
            pillRightLabel.stringValue = "Details  ›"
        }
        var rightParts: [String] = []
        if let reset = b.budgetResetAt {
            let rem = max(0, Int(reset.timeIntervalSince(now)))
            if rem >= 86400 {
                rightParts.append("\(rem / 86400)d \((rem % 86400) / 3600)h")
            } else if rem >= 3600 {
                rightParts.append("\(rem / 3600)h \((rem % 3600) / 60)m")
            } else if rem > 0 {
                rightParts.append("\(max(1, rem / 60))m")
            }
        }
        if let rpm = b.rpmLimit, rpm > 0 {
            rightParts.append("\(Int(liveRPM.rounded()))/\(rpm) RPM")
        }
        if let tpm = b.tpmLimit, tpm > 0 {
            let cur = fmt(liveTPM).replacingOccurrences(of: ".0", with: "")
            let lim = fmt(Double(tpm)).replacingOccurrences(of: ".0", with: "")
            rightParts.append("\(cur)/\(lim) TPM")
        }
        rightLabel.stringValue = rightParts.joined(separator: " · ")
        rightLabel.isHidden = rightParts.isEmpty

        if let sub = subscription {
            let capStr = sub.monthlyCapUSD.map { " / \(compactMoney($0))" } ?? ""
            subNoteLabel.stringValue = "Monthly total: \(compactMoney(sub.mtdTotalUSD))\(capStr) (\(compactMoney(sub.monthlySubsUSD)) subs + \(compactMoney(sub.mtdAPISpendUSD)) API)"
            subNoteLabel.isHidden = false
        } else {
            subNoteLabel.isHidden = true
        }
    }
}

/// The burn summary card: period micro-label, hero token total, right-aligned compact
/// metrics (spend · requests · local), the CoreGraphics bar chart, and a bottom row
/// (date range + peak/top detail), plus an optional virtual-key budget strip.
final class SummaryCardView: CardView {
    let chart = SparkChartView()
    let budgetStrip = BudgetStripView()
    private(set) var micro: NSTextField!
    private(set) var hero: NSTextField!
    private(set) var metricLabels: [NSTextField] = []
    private(set) var rangeLabel: NSTextField!
    private(set) var detailLabel: NSTextField!
    private let costRow = NSStackView()
    private let metricsCol = NSStackView()
    private let localTopLabel = TB.label("", size: 12, color: TB.muted, weight: .regular, mono: true)
    private let axisRow = NSStackView()
    private let bottomRow = NSStackView()
    private let proxySpendVal = TB.label("$0.00", size: 16, color: TB.ink, weight: .bold, mono: true)
    private let directEstVal = TB.label("$0.00", size: 16, color: TB.ink, weight: .bold, mono: true)
    private let savingsVal = TB.label("$0.00", size: 16, color: TB.emerald, weight: .bold, mono: true)

    init() {
        super.init(edge: TB.isLiteLLM ? 0 : 12, spacing: 8)
        if TB.isLiteLLM {
            layer?.borderWidth = 0
            layer?.backgroundColor = NSColor.clear.cgColor
        }
        micro = TB.isLiteLLM ? TB.label("", size: 12, color: TB.muted, weight: .regular) : TB.micro("")
        hero = TB.label("", size: TB.isLiteLLM ? 32 : 27, color: TB.isLiteLLM ? TB.ink : TB.amber, weight: .bold)
        hero.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        rangeLabel = TB.label("", size: 10.5, color: TB.muted, mono: true)
        detailLabel = TB.label("", size: 10.5, color: TB.muted, mono: true)
        detailLabel.alignment = .right
        detailLabel.lineBreakMode = .byTruncatingTail
        detailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let leftCol = NSStackView(views: [micro, hero])
        leftCol.orientation = .vertical
        leftCol.alignment = .leading
        leftCol.spacing = 2
        metricsCol.orientation = .vertical
        metricsCol.alignment = .trailing
        metricsCol.spacing = 1
        for _ in 0..<3 {
            let l = TB.label("", size: 11, color: TB.muted, mono: true)
            l.alignment = .right
            metricLabels.append(l)
            metricsCol.addArrangedSubview(l)
        }
        metricsCol.isHidden = TB.isLiteLLM
        localTopLabel.alignment = .right
        localTopLabel.isHidden = true
        let rightCol = NSStackView(views: [metricsCol, localTopLabel])
        rightCol.orientation = .vertical
        rightCol.alignment = .trailing
        rightCol.spacing = 2
        let topRow = NSStackView(views: [leftCol, TB.spacer(), rightCol])
        topRow.orientation = .horizontal
        topRow.alignment = .top
        topRow.spacing = 8
        axisRow.orientation = .horizontal
        axisRow.distribution = .equalSpacing
        axisRow.alignment = .centerY
        axisRow.isHidden = !TB.isLiteLLM
        bottomRow.setViews([rangeLabel, TB.spacer(), detailLabel], in: .leading)
        bottomRow.orientation = .horizontal
        bottomRow.alignment = .centerY
        bottomRow.spacing = 8
        bottomRow.isHidden = TB.isLiteLLM

        func costCol(_ title: String, _ val: NSTextField) -> NSView {
            let l = TB.label(title, size: 11.5, color: TB.muted, weight: .regular)
            let s = NSStackView(views: [l, val])
            s.orientation = .vertical
            s.alignment = .leading
            s.spacing = 3
            return s
        }
        func vDiv() -> NSView {
            let v = NSView()
            v.wantsLayer = true
            v.layer?.backgroundColor = TB.line.cgColor
            v.translatesAutoresizingMaskIntoConstraints = false
            v.widthAnchor.constraint(equalToConstant: 1).isActive = true
            v.heightAnchor.constraint(equalToConstant: 32).isActive = true
            return v
        }
        costRow.orientation = .horizontal
        costRow.alignment = .centerY
        costRow.distribution = .fill
        costRow.spacing = 12
        let c1 = costCol("Proxy spend", proxySpendVal)
        let c2 = costCol("Direct API est.", directEstVal)
        let c3 = costCol("Est. savings", savingsVal)
        costRow.addArrangedSubview(c1)
        costRow.addArrangedSubview(vDiv())
        costRow.addArrangedSubview(c2)
        costRow.addArrangedSubview(vDiv())
        costRow.addArrangedSubview(c3)
        NSLayoutConstraint.activate([
            c2.widthAnchor.constraint(equalTo: c1.widthAnchor),
            c3.widthAnchor.constraint(equalTo: c1.widthAnchor),
        ])
        costRow.isHidden = true

        stack.alignment = .leading
        for sub in [topRow, chart, axisRow, bottomRow, costRow, budgetStrip] {
            sub.translatesAutoresizingMaskIntoConstraints = false
            stack.addArrangedSubview(sub)
            sub.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
    }

    required init?(coder: NSCoder) { fatalError("unsupported") }

    private static func axisLabels(for period: HistoryStore.Span, now: Date = Date()) -> [String] {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let fmt = DateFormatter()
        fmt.calendar = cal
        fmt.timeZone = cal.timeZone
        fmt.locale = Locale(identifier: "en_US_POSIX")
        switch period {
        case .day:
            return ["00:00", "06:00", "12:00", "18:00", "Now"]
        case .week:
            fmt.dateFormat = "MMM d"
            return (0..<7).reversed().map { off in
                fmt.string(from: cal.date(byAdding: .day, value: -off, to: now) ?? now)
            }
        case .month:
            fmt.dateFormat = "MMM d"
            return [28, 21, 14, 7, 0].map { off in
                fmt.string(from: cal.date(byAdding: .day, value: -off, to: now) ?? now)
            }
        case .year, .all:
            fmt.dateFormat = "MMM"
            return [9, 6, 3, 1, 0].map { off in
                fmt.string(from: cal.date(byAdding: .month, value: -off, to: now) ?? now)
            }
        }
    }

    func update(microText: String, heroText: String, metrics: [(String, NSColor?)],
                chart: HistoryStore.Chart, rangeText: String, detailText: String,
                keyBudget: KeyBudgetInfo? = nil, liveRPM: Double = 0, liveTPM: Double = 0,
                subscriptionBudget: SubscriptionPopoverSummary? = nil,
                directEstUSD: Double = 0, estSavingsUSD: Double = 0,
                period: HistoryStore.Span = .week) {
        micro.stringValue = TB.isLiteLLM ? TB.sentenceCase(microText) : microText
        hero.stringValue = heroText
        for (i, l) in metricLabels.enumerated() {
            if i < metrics.count, !metrics[i].0.isEmpty {
                l.stringValue = metrics[i].0
                l.textColor = metrics[i].1 ?? TB.muted
                l.isHidden = false
            } else {
                l.isHidden = true
            }
        }
        let localTot = chart.localBuckets.reduce(0, +)
        if TB.isLiteLLM && localTot > 0 {
            localTopLabel.stringValue = "\(bigFmt(localTot)) local"
            localTopLabel.isHidden = false
        } else {
            localTopLabel.isHidden = true
        }
        self.chart.configure(proxy: chart.proxyBuckets, local: chart.localBuckets, peakIdx: chart.peakIdx)
        if TB.isLiteLLM {
            let ticks = Self.axisLabels(for: period)
            if axisRow.arrangedSubviews.count != ticks.count {
                for v in axisRow.arrangedSubviews { axisRow.removeArrangedSubview(v); v.removeFromSuperview() }
                for t in ticks {
                    axisRow.addArrangedSubview(TB.label(t, size: 11.5, color: TB.muted))
                }
            } else {
                for (v, t) in zip(axisRow.arrangedSubviews, ticks) {
                    (v as? NSTextField)?.stringValue = t
                }
            }
            axisRow.isHidden = chart.proxyBuckets.isEmpty && chart.localBuckets.isEmpty
        }
        rangeLabel.stringValue = rangeText
        detailLabel.stringValue = detailText
        detailLabel.isHidden = detailText.isEmpty
        if TB.isLiteLLM && (chart.rangeTok > 0 || chart.rangeSpend > 0 || directEstUSD > 0) {
            proxySpendVal.stringValue = compactMoney(chart.rangeSpend)
            directEstVal.stringValue = compactMoney(directEstUSD)
            savingsVal.stringValue = compactMoney(estSavingsUSD)
            costRow.isHidden = false
        } else {
            costRow.isHidden = true
        }
        budgetStrip.configure(budget: keyBudget, liveRPM: liveRPM, liveTPM: liveTPM, subscription: subscriptionBudget)
    }
}

/// One open-app circular logo badge (28×28): bundled PNG icon or centered monogram
/// inside a crisp ring (pulsing emerald when streaming, neutral when open, faint when idle).
/// Preserves `nameText`, `readoutText`, `dotColor`, and `toolTip` for test parity.
final class AppChipView: NSView {
    private(set) var nameText = ""
    private(set) var readoutText = ""
    private(set) var dotColor: NSColor = TB.idleDot
    private(set) var isStreaming = false
    private(set) var isActiveToday = false
    private var isOverflow = false
    private let avatar = NSView()
    private let iconView = NSImageView()
    private let monogram = NSTextField(labelWithString: "")
    private let ringLayer = CAShapeLayer()
    private let liveDot = NSView()
    private lazy var widthPin: NSLayoutConstraint = widthAnchor.constraint(equalToConstant: 28)

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        avatar.translatesAutoresizingMaskIntoConstraints = false
        avatar.wantsLayer = true
        avatar.layer?.cornerRadius = 12
        avatar.layer?.masksToBounds = true
        avatar.layer?.backgroundColor = (TB.isLight ? NSColor.white : TB.hex(0x1a1d28)).cgColor

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyUpOrDown
        monogram.translatesAutoresizingMaskIntoConstraints = false
        monogram.font = TB.sans(10.5, .bold)
        monogram.textColor = TB.ink
        monogram.alignment = .center

        avatar.addSubview(iconView)
        avatar.addSubview(monogram)

        liveDot.translatesAutoresizingMaskIntoConstraints = false
        liveDot.wantsLayer = true
        liveDot.layer?.cornerRadius = 3.5
        liveDot.layer?.borderWidth = 1.2
        liveDot.layer?.borderColor = TB.card.cgColor
        liveDot.isHidden = true

        addSubview(avatar)
        addSubview(liveDot)
        layer?.addSublayer(ringLayer)

        NSLayoutConstraint.activate([
            widthPin,
            heightAnchor.constraint(equalToConstant: 28),
            avatar.centerXAnchor.constraint(equalTo: centerXAnchor),
            avatar.centerYAnchor.constraint(equalTo: centerYAnchor),
            avatar.widthAnchor.constraint(equalToConstant: 24),
            avatar.heightAnchor.constraint(equalToConstant: 24),
            iconView.leadingAnchor.constraint(equalTo: avatar.leadingAnchor, constant: 2),
            iconView.trailingAnchor.constraint(equalTo: avatar.trailingAnchor, constant: -2),
            iconView.topAnchor.constraint(equalTo: avatar.topAnchor, constant: 2),
            iconView.bottomAnchor.constraint(equalTo: avatar.bottomAnchor, constant: -2),
            monogram.centerXAnchor.constraint(equalTo: avatar.centerXAnchor),
            monogram.centerYAnchor.constraint(equalTo: avatar.centerYAnchor),
            liveDot.widthAnchor.constraint(equalToConstant: 7),
            liveDot.heightAnchor.constraint(equalToConstant: 7),
            liveDot.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -1),
            liveDot.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -1),
        ])
    }
    required init?(coder: NSCoder) { fatalError("unsupported") }

    override func layout() {
        super.layout()
        let ringRect = NSRect(x: 1, y: 1, width: bounds.width - 2, height: bounds.height - 2)
        ringLayer.frame = bounds
        ringLayer.path = CGPath(roundedRect: ringRect, cornerWidth: ringRect.height / 2, cornerHeight: ringRect.height / 2, transform: nil)
    }

    func configure(_ app: [String: Any]) {
        isOverflow = false
        nameText = app["name"] as? String ?? ""
        let bundleID = app["bundleID"] as? String
        let streaming = app["streaming"] as? Bool ?? false
        let running = app["running"] as? Bool ?? false
        let todayTokens = app["todayTokens"] as? Double ?? 0
        let todaySpend = app["todaySpend"] as? Double ?? 0
        let tokPerSec = app["tokPerSec"] as? Double ?? 0
        let mode = app["trackingMode"] as? String ?? "proxy"
        isStreaming = streaming
        isActiveToday = todayTokens > 0
        if streaming {
            readoutText = fmt(tokPerSec) + "/s"
        } else if todayTokens > 0 {
            readoutText = bigFmt(todayTokens)
        } else {
            readoutText = ""
        }
        dotColor = streaming ? TB.emerald : (running || todayTokens > 0 ? TB.accentText : TB.idleDot)

        let resolved = AppIconLibrary.shared.resolve(name: nameText, bundleID: bundleID)
        if let img = resolved.image {
            iconView.image = img
            iconView.isHidden = false
            monogram.isHidden = true
        } else {
            iconView.isHidden = true
            monogram.isHidden = false
            monogram.stringValue = resolved.monogram
            monogram.font = TB.sans(10, .bold)
            monogram.textColor = TB.hex(0x0A0F32)
        }

        avatar.alphaValue = (streaming || running || TB.highContrast) ? 1.0 : 0.72
        avatar.layer?.backgroundColor = NSColor.white.cgColor
        ringLayer.fillColor = NSColor.clear.cgColor
        if streaming {
            ringLayer.strokeColor = TB.emerald.cgColor
            ringLayer.lineWidth = TB.highContrast ? 2.1 : 1.75
            liveDot.layer?.backgroundColor = TB.emerald.cgColor
            liveDot.isHidden = false
            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                ringLayer.removeAnimation(forKey: "pulse")
            } else if ringLayer.animation(forKey: "pulse") == nil {
                let anim = CABasicAnimation(keyPath: "opacity")
                anim.fromValue = 0.56
                anim.toValue = 1.0
                anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                anim.duration = 0.95
                anim.timeOffset = AppIconLibrary.pulseTimeOffset(for: bundleID ?? nameText)
                anim.autoreverses = true
                anim.repeatCount = .infinity
                ringLayer.add(anim, forKey: "pulse")
            }
        } else {
            ringLayer.removeAnimation(forKey: "pulse")
            let runAlpha: CGFloat = TB.highContrast ? 0.80 : 0.38
            ringLayer.strokeColor = (running ? TB.accentText.withAlphaComponent(runAlpha) : TB.line).cgColor
            ringLayer.lineWidth = running ? (TB.highContrast ? 1.6 : 1.35) : 1.0
            liveDot.isHidden = true
        }

        var tip = nameText
        if streaming && tokPerSec > 0 { tip += " · \(fmt(tokPerSec)) tok/s" }
        if todayTokens > 0 { tip += " · \(bigFmt(todayTokens)) tok today" }
        if todaySpend > 0 { tip += " · \(money(todaySpend))" }
        if !streaming && running && todayTokens == 0 { tip += " · open" }
        tip += " · tracking: \(mode)"
        toolTip = tip
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel(tip)
        widthPin.constant = 28
    }

    var desiredWidth: CGFloat { isOverflow ? 32 : 28 }

    /// The trailing "+N" badge: the apps that did not fit on the single row, listed in the tooltip.
    func configureOverflow(count: Int, names: [String]) {
        isOverflow = true
        nameText = "+\(count)"
        readoutText = ""
        isStreaming = false
        isActiveToday = false
        iconView.isHidden = true
        monogram.isHidden = false
        monogram.stringValue = nameText
        monogram.font = TB.mono(10.5, .semibold)
        monogram.textColor = TB.muted
        avatar.alphaValue = 1.0
        avatar.layer?.backgroundColor = TB.card.cgColor
        ringLayer.removeAnimation(forKey: "pulse")
        ringLayer.fillColor = NSColor.clear.cgColor
        ringLayer.strokeColor = TB.line.cgColor
        ringLayer.lineWidth = 1.0
        liveDot.isHidden = true
        toolTip = names.isEmpty ? nil : "Also open: " + names.joined(separator: ", ")
        widthPin.constant = 32
    }
}

/// One full-width Live activity app row (26x26 circular badge + name + tok/s or Idle + $/hr).
final class LiveAppRowView: NSView {
    private let badge = LogoBadgePreviewView(diameter: 26)
    private let nameLabel = TB.label("", size: 13.5, color: TB.ink, weight: .semibold)
    private let rateLabel = TB.label("", size: 12.5, color: TB.muted, weight: .regular, mono: true)
    private let costLabel = TB.label("", size: 13, color: TB.ink, weight: .bold, mono: true)
    private var appName: String = ""
    var onSelect: ((String) -> Void)?

    override func mouseUp(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if bounds.contains(p), !appName.isEmpty {
            onSelect?(appName)
        }
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 36).isActive = true
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        rateLabel.alignment = .right
        rateLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        costLabel.alignment = .right
        costLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        costLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 66).isActive = true

        let row = NSStackView(views: [badge, nameLabel, TB.spacer(), rateLabel, costLabel])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError("unsupported") }

    func configure(_ app: [String: Any]) {
        let rawName = app["name"] as? String ?? ""
        self.appName = rawName
        let dispName = rawName == "Factory" ? "Factory Droid" : rawName
        let bundleID = app["bundleID"] as? String
        let streaming = app["streaming"] as? Bool ?? false
        let running = app["running"] as? Bool ?? false
        let tokPerSec = app["tokPerSec"] as? Double ?? 0
        let perHour = app["perHour"] as? Double ?? 0
        let todayTokens = app["todayTokens"] as? Double ?? 0
        let mode = app["trackingMode"] as? String ?? "proxy"

        let resolved = AppIconLibrary.shared.resolve(name: rawName, bundleID: bundleID)
        badge.image = resolved.image
        badge.monogram = resolved.monogram
        badge.ringState = streaming ? .streaming : (running ? .running : .idle)

        nameLabel.stringValue = dispName
        rateLabel.stringValue = (streaming && tokPerSec > 0) ? "\(fmt(tokPerSec)) tok/s" : "Idle"
        costLabel.stringValue = "\(money(perHour))/hr"

        var tip = dispName
        if streaming && tokPerSec > 0 { tip += " · \(fmt(tokPerSec)) tok/s" }
        if todayTokens > 0 { tip += " · \(bigFmt(todayTokens)) tok today" }
        if !streaming && running && todayTokens == 0 { tip += " · open" }
        tip += " · tracking: \(mode)"
        toolTip = tip
    }
}

/// The open & live apps strip: a vertical stack of Auto-Layout chip rows fed by
/// openAppsSnapshot. Chips are reused in place (identity is stable across ticks)
/// and the strip collapses cleanly when nothing is open, streaming, or active today.
final class OpenAppsView: NSView {
    private(set) var chips: [AppChipView] = []
    private(set) var header: NSTextField!
    private let rowsStack = NSStackView()
    private let listRowsStack = NSStackView()
    private var listRows: [LiveAppRowView] = []
    private var rowStacks: [NSStackView] = []
    var onSelectApp: ((String) -> Void)?
    private var lastWidth: CGFloat = 408
    private var lastLayoutSig = ""
    private static let gap: CGFloat = 8
    var useListRows: Bool = false {
        didSet {
            header.isHidden = useListRows
            rowsStack.isHidden = useListRows
            listRowsStack.isHidden = !useListRows
        }
    }

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        header = TB.isLiteLLM ? TB.label("Open & live", size: 12, color: TB.ink, weight: .semibold)
                              : TB.micro("OPEN & LIVE")
        rowsStack.orientation = .vertical
        rowsStack.alignment = .leading
        rowsStack.spacing = Self.gap
        rowsStack.translatesAutoresizingMaskIntoConstraints = false
        listRowsStack.orientation = .vertical
        listRowsStack.alignment = .width
        listRowsStack.spacing = 2
        listRowsStack.translatesAutoresizingMaskIntoConstraints = false
        listRowsStack.isHidden = true
        let outer = NSStackView(views: [header, rowsStack, listRowsStack])
        outer.orientation = .vertical
        outer.alignment = .leading
        outer.spacing = 7
        outer.translatesAutoresizingMaskIntoConstraints = false
        addSubview(outer)
        NSLayoutConstraint.activate([
            listRowsStack.widthAnchor.constraint(equalTo: outer.widthAnchor),
            outer.leadingAnchor.constraint(equalTo: leadingAnchor),
            outer.trailingAnchor.constraint(equalTo: trailingAnchor),
            outer.topAnchor.constraint(equalTo: topAnchor),
            outer.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        isHidden = true
    }
    required init?(coder: NSCoder) { fatalError("unsupported") }

    var isEmpty: Bool { chips.isEmpty }
    /// Rows currently laid out (the strip is single-row by design).
    var rowCount: Int { rowStacks.count }
    /// The "+N" chip text when chips were folded away, else nil.
    var overflowText: String? { overflowChip.superview == nil ? nil : overflowChip.nameText }

    func update(_ apps: [[String: Any]]) {
        var visible = apps.filter {
            ($0["running"] as? Bool == true) || ($0["streaming"] as? Bool == true)
                || (($0["todayTokens"] as? Double ?? 0) > 0)
        }
        visible.sort {
            let rank: ([String: Any]) -> Int = {
                $0["streaming"] as? Bool == true ? 4 : ($0["running"] as? Bool == true ? 2 : 0)
            }
            let r0 = rank($0), r1 = rank($1)
            if r0 != r1 { return r0 > r1 }
            return ($0["todayTokens"] as? Double ?? 0) > ($1["todayTokens"] as? Double ?? 0)
        }
        while chips.count > visible.count { chips.removeLast().removeFromSuperview() }
        while chips.count < visible.count { chips.append(AppChipView()) }
        for (i, app) in visible.enumerated() { chips[i].configure(app) }
        let topList = Array(visible.prefix(5))
        while listRows.count > topList.count { listRows.removeLast().removeFromSuperview() }
        while listRows.count < topList.count {
            let r = LiveAppRowView()
            r.onSelect = { [weak self] name in self?.onSelectApp?(name) }
            listRows.append(r)
            listRowsStack.addArrangedSubview(r)
            r.widthAnchor.constraint(equalTo: listRowsStack.widthAnchor).isActive = true
        }
        for (i, app) in topList.enumerated() { listRows[i].configure(app) }
        isHidden = visible.isEmpty
        relayout(width: lastWidth)
    }

    func prepare(width: CGFloat) {
        guard width > 0 else { return }
        lastWidth = width
        relayout(width: width)
    }

    private static let maxInlineBadges = 7
    private let overflowChip = AppChipView()

    /// One row only: as many chips as fit (up to 7 circular badges), then a "+N" chip for
    /// the rest (their names live in its tooltip). No orphan second row, no popover height jumping.
    private func relayout(width: CGFloat) {
        guard width > 0 else { return }
        let sig = "\(Int(width))|r\(AppIconLibrary.shared.revision)|" + chips.map { $0.nameText }.joined(separator: ",")
        guard sig != lastLayoutSig else { return }
        lastLayoutSig = sig
        for row in rowStacks {
            for v in row.arrangedSubviews { row.removeArrangedSubview(v) }
            rowsStack.removeArrangedSubview(row)
            row.removeFromSuperview()
        }
        rowStacks.removeAll()
        for c in chips { c.removeFromSuperview() }
        overflowChip.removeFromSuperview()
        guard !chips.isEmpty else { return }
        let widths = chips.map { min($0.desiredWidth, width) }
        func total(_ k: Int) -> CGFloat {
            var t = widths.prefix(k).reduce(0, +) + Self.gap * CGFloat(max(0, k - 1))
            if k < chips.count {
                overflowChip.configureOverflow(count: chips.count - k, names: [])
                t += Self.gap + overflowChip.desiredWidth
            }
            return t
        }
        var k = min(chips.count, Self.maxInlineBadges)
        while k > 1 && total(k) > width { k -= 1 }
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = Self.gap
        rowsStack.addArrangedSubview(row)
        rowStacks.append(row)
        for c in chips.prefix(k) { row.addArrangedSubview(c) }
        if k < chips.count {
            overflowChip.configureOverflow(count: chips.count - k, names: chips.suffix(from: k).map { $0.nameText })
            row.addArrangedSubview(overflowChip)
        }
    }
}

/// One model row: subtle proportional amber fill behind a truncated short name, with
/// strictly right-aligned tokens and spend/local columns.
final class ModelBarRowView: NSView {
    private(set) var nameLabel: NSTextField!
    private(set) var tokenLabel: NSTextField!
    private(set) var spendLabel: NSTextField!
    private(set) var fillFraction: Double = 0
    private(set) var isLocal = false
    private let track = NSView()
    private let fill = NSView()
    private let fillGrad = CAGradientLayer()
    private let divider = NSView()
    var showDivider = true { didSet { divider.isHidden = !showDivider || !TB.isLiteLLM } }

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: TB.isLiteLLM ? 29 : 22).isActive = true
        track.wantsLayer = true
        track.layer?.cornerRadius = 1.75
        track.layer?.backgroundColor = (TB.isLight ? TB.hex(0x0117be, 0.08) : NSColor.white.withAlphaComponent(0.08)).cgColor
        track.isHidden = !TB.isLiteLLM
        addSubview(track)

        fill.wantsLayer = true
        fill.layer?.backgroundColor = TB.accentText.withAlphaComponent(TB.isLiteLLM ? 1.0 : 0.10).cgColor
        fill.layer?.cornerRadius = TB.isLiteLLM ? 1.75 : 4
        if TB.isLiteLLM {
            fillGrad.colors = [(TB.isLight ? TB.accent : TB.hex(0x3144ee)).cgColor, TB.hex(0x588aff).cgColor]
            fillGrad.startPoint = CGPoint(x: 0, y: 0.5)
            fillGrad.endPoint = CGPoint(x: 1, y: 0.5)
            fillGrad.cornerRadius = 1.75
            fill.layer?.addSublayer(fillGrad)
            divider.wantsLayer = true
            divider.layer?.backgroundColor = TB.line.cgColor
            addSubview(divider)
        }
        addSubview(fill)
        nameLabel = TB.label("", size: 13, color: TB.ink)
        nameLabel.usesSingleLineMode = true
        nameLabel.maximumNumberOfLines = 1
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        tokenLabel = TB.label("", size: 12, color: TB.ink, mono: true)
        tokenLabel.usesSingleLineMode = true
        tokenLabel.alignment = .right
        spendLabel = TB.label("", size: 11.5, color: TB.muted, mono: true)
        spendLabel.usesSingleLineMode = true
        spendLabel.alignment = .right
        addSubview(nameLabel)
        addSubview(tokenLabel)
        addSubview(spendLabel)
        let yOffset: CGFloat = TB.isLiteLLM ? -3.0 : 0
        let tokW: CGFloat = TB.isLiteLLM ? 60 : 58
        let spendW: CGFloat = TB.isLiteLLM ? 64 : 62
        NSLayoutConstraint.activate([
            nameLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            nameLabel.centerYAnchor.constraint(equalTo: centerYAnchor, constant: yOffset),
            nameLabel.trailingAnchor.constraint(lessThanOrEqualTo: tokenLabel.leadingAnchor, constant: -8),
            tokenLabel.widthAnchor.constraint(equalToConstant: tokW),
            tokenLabel.trailingAnchor.constraint(equalTo: spendLabel.leadingAnchor, constant: -10),
            tokenLabel.centerYAnchor.constraint(equalTo: centerYAnchor, constant: yOffset),
            spendLabel.widthAnchor.constraint(equalToConstant: spendW),
            spendLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            spendLabel.centerYAnchor.constraint(equalTo: centerYAnchor, constant: yOffset),
        ])
    }
    required init?(coder: NSCoder) { fatalError("unsupported") }

    func update(name: String, tokens: String, spend: String, local: Bool, fill fraction: Double, showDivider: Bool = true) {
        nameLabel.stringValue = name
        tokenLabel.stringValue = tokens
        spendLabel.stringValue = spend
        isLocal = local
        spendLabel.textColor = local ? TB.localSeries.withAlphaComponent(0.90) : TB.ink
        fillFraction = fraction
        self.showDivider = showDivider
        fillGrad.isHidden = local || !TB.isLiteLLM
        fill.layer?.backgroundColor = (local ? TB.localSeries.withAlphaComponent(0.60) : TB.accentText.withAlphaComponent(TB.isLiteLLM ? 1.0 : 0.10)).cgColor
        needsDisplay = true
        needsLayout = true
    }

    override func layout() {
        super.layout()
        if TB.isLiteLLM {
            let trackW = max(0, bounds.width - 20 - 144)   // name column only (tokens 60 + spend 64 + gaps)
            track.frame = NSRect(x: 10, y: 3, width: trackW, height: 3.5)
            fill.frame = NSRect(x: 10, y: 3, width: max(3.5, trackW * CGFloat(fillFraction)), height: 3.5)
            fillGrad.frame = fill.bounds
            divider.isHidden = !showDivider
            divider.frame = NSRect(x: 10, y: 0, width: max(0, bounds.width - 20), height: 0.5)
            return
        }
        fill.frame = NSRect(x: 0, y: 0, width: max(0, bounds.width * CGFloat(fillFraction)), height: bounds.height)
    }
}

/// Top-5 models for the period. Rows are reused in place; with no models in the period
/// the card hides so the popover reflows with zero dead space.
final class ModelsCardView: CardView {
    private(set) var rows: [ModelBarRowView] = []
    private(set) var headerLabel: NSTextField!
    private(set) var columnLabel: NSTextField!

    init() {
        super.init(edge: TB.isLiteLLM ? 0 : 10, spacing: 6)
        if TB.isLiteLLM {
            layer?.borderWidth = 0
            layer?.backgroundColor = NSColor.clear.cgColor
        }
        headerLabel = TB.micro("TOP MODELS")
        columnLabel = TB.micro("TOKENS · SPEND")
        columnLabel.alignment = .right
        if TB.isLiteLLM {
            // Table header with columns aligned to ModelBarRowView (60pt tokens, 64pt spend).
            headerLabel.stringValue = "Model"
            headerLabel.font = TB.sans(10.5, .medium)
            columnLabel.isHidden = true
            let tok = TB.label("Tokens", size: 10.5, color: TB.muted, weight: .medium); tok.alignment = .right
            let spend = TB.label("Spend", size: 10.5, color: TB.muted, weight: .medium); spend.alignment = .right
            let cols = NSStackView(views: [headerLabel, TB.spacer(), tok, spend])
            cols.orientation = .horizontal
            cols.alignment = .centerY
            cols.spacing = 10
            cols.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 10)
            NSLayoutConstraint.activate([
                tok.widthAnchor.constraint(equalToConstant: 60),
                spend.widthAnchor.constraint(equalToConstant: 64),
            ])
            stack.addArrangedSubview(cols)
            cols.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            let hdrRule = NSView()
            hdrRule.wantsLayer = true
            hdrRule.layer?.backgroundColor = TB.line.cgColor
            hdrRule.translatesAutoresizingMaskIntoConstraints = false
            hdrRule.heightAnchor.constraint(equalToConstant: 1).isActive = true
            stack.addArrangedSubview(hdrRule)
            hdrRule.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -20).isActive = true
            stack.spacing = 4
            return
        }
        let headerRow = NSStackView(views: [headerLabel, TB.spacer(), columnLabel])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 8
        stack.addArrangedSubview(headerRow)
        headerRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }
    required init?(coder: NSCoder) { fatalError("unsupported") }

    func update(_ models: [HistoryStore.ModelTotal]) {
        while rows.count > models.count { rows.removeLast().removeFromSuperview() }
        while rows.count < models.count {
            let r = ModelBarRowView()
            rows.append(r)
            stack.addArrangedSubview(r)
            r.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        let maxTokens = models.map { $0.tokens }.max() ?? 0
        for (i, m) in models.enumerated() {
            rows[i].update(name: AppDelegate.shortModelName(m.name), tokens: bigFmt(m.tokens),
                           spend: m.spend > 0 ? compactMoney(m.spend) : "local",
                           local: m.spend <= 0,
                           fill: maxTokens > 0 ? m.tokens / maxTokens : 0,
                           showDivider: i < models.count - 1)
        }
        isHidden = models.isEmpty
    }
}

/// The connection status strip: colored dot + text (no hostname — that lives in the
/// tooltip) plus the full connection details on hover.
/// v2.6.3: tinted LiteLLM gateway route pill (`App → [⚡] → Model`).
final class FlowChipView: NSView {
    var app = "" { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }
    var model = "" { didSet { invalidateIntrinsicContentSize(); needsDisplay = true } }
    override var isFlipped: Bool { true }
    private func a(_ s: String, _ w: NSFont.Weight, _ c: NSColor) -> NSAttributedString {
        NSAttributedString(string: s, attributes: [.font: TB.mono(10, w), .foregroundColor: c])
    }
    override var intrinsicContentSize: NSSize {
        let w = a(app, .medium, TB.muted).size().width + a(model, .semibold, TB.ink).size().width + 44
        return NSSize(width: min(176, w), height: 20)
    }
    override func draw(_ dirty: NSRect) {
        let pill = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 10, yRadius: 10)
        TB.accentText.withAlphaComponent(TB.isLight ? 0.07 : 0.12).setFill()
        pill.fill()
        TB.accentText.withAlphaComponent(0.22).setStroke()
        pill.lineWidth = 1
        pill.stroke()

        let at = a(app, .medium, TB.muted)
        let mt = a(model, .semibold, TB.isLiteLLM ? TB.accentText : TB.ink)
        let y = bounds.midY
        let pad: CGFloat = 7
        // Bound each label independently so a long route never overprints its peer.
        let usable = max(0, bounds.width - 2 * pad - 12)
        let left = min(at.size().width, max(usable * 0.42, usable - mt.size().width))
        let right = min(mt.size().width, usable - left)
        at.draw(with: NSRect(x: pad, y: y - at.size().height / 2, width: left, height: at.size().height),
                options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        let x0 = pad + left + 5
        let x1 = bounds.width - pad - right - 5
        if x1 - x0 > 14 {
            let mid = (x0 + x1) / 2
            let line = NSBezierPath()
            line.move(to: NSPoint(x: x0, y: y))
            line.line(to: NSPoint(x: x1 - 3, y: y))
            TB.accentText.withAlphaComponent(0.65).setStroke()
            line.lineWidth = 1.2
            line.stroke()

            // Center LiteLLM hub badge
            let hub = NSRect(x: mid - 4.5, y: y - 4.5, width: 9, height: 9)
            TB.accent.setFill()
            NSBezierPath(roundedRect: hub, xRadius: 2.5, yRadius: 2.5).fill()
            TB.emerald.setFill()
            NSBezierPath(ovalIn: NSRect(x: mid - 1.5, y: y - 1.5, width: 3, height: 3)).fill()

            // Directional arrowhead into model
            let arr = NSBezierPath()
            arr.move(to: NSPoint(x: x1 - 4, y: y - 2.5))
            arr.line(to: NSPoint(x: x1, y: y))
            arr.line(to: NSPoint(x: x1 - 4, y: y + 2.5))
            arr.close()
            TB.accentText.setFill()
            arr.fill()
        }
        mt.draw(with: NSRect(x: bounds.width - pad - right, y: y - mt.size().height / 2, width: right, height: mt.size().height),
                options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }
}

final class StatusStripView: NSView {
    private let flow = FlowChipView()
    private var trailingAccessory: NSView?
    func setFlow(app: String?, model: String?) {
        guard TB.enhanced, let app, let model, !app.isEmpty else { flow.isHidden = true; return }
        let short = AppDelegate.shortModelName(model)
        flow.app = app; flow.model = short.count > 15 ? String(short.prefix(14)) + "…" : short; flow.isHidden = false
    }
    enum State { case healthy, reconnecting, attention }
    private(set) var label: NSTextField!
    private(set) var state: State = .healthy
    private let dot = NSView()
    var onAttentionClick: (() -> Void)?
    private lazy var heightC: NSLayoutConstraint = heightAnchor.constraint(equalToConstant: 24)

    /// Pins a small accessory (the Refresh icon) to the trailing edge of the status line.
    func attachTrailing(_ v: NSView) {
        v.translatesAutoresizingMaskIntoConstraints = false
        addSubview(v)
        heightC.constant = 32
        trailingAccessory = v
        NSLayoutConstraint.activate([
            flow.trailingAnchor.constraint(equalTo: v.leadingAnchor, constant: -6),
            v.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            v.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.trailingAnchor.constraint(lessThanOrEqualTo: v.leadingAnchor, constant: -8),
        ])
    }

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = TB.isLiteLLM ? 8 : 7
        layer?.backgroundColor = TB.card.cgColor
        layer?.borderWidth = TB.isLiteLLM ? 0 : 1
        layer?.borderColor = TB.line.cgColor
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3.5
        label = TB.label("", size: 11, color: TB.muted, mono: true)
        label.usesSingleLineMode = true
        label.maximumNumberOfLines = 1
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addSubview(dot)
        addSubview(label)
        flow.translatesAutoresizingMaskIntoConstraints = false
        flow.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        flow.isHidden = true
        addSubview(flow)
        NSLayoutConstraint.activate([
            flow.centerYAnchor.constraint(equalTo: centerYAnchor),
            flow.leadingAnchor.constraint(greaterThanOrEqualTo: label.trailingAnchor, constant: 8),
            dot.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            dot.centerYAnchor.constraint(equalTo: centerYAnchor),
            dot.widthAnchor.constraint(equalToConstant: 7),
            dot.heightAnchor.constraint(equalToConstant: 7),
            label.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 7),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -10),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            heightC,
        ])
    }
    required init?(coder: NSCoder) { fatalError("unsupported") }

    private var isInteractiveLink: Bool {
        (state != .healthy || label.stringValue.contains("Prefs")) && onAttentionClick != nil
    }

    func update(text: String, state: State, tooltip: String) {
        self.state = state
        label.stringValue = text
        label.textColor = state == .attention ? TB.rose : TB.muted
        dot.layer?.backgroundColor = (state == .healthy ? TB.emerald
                                      : state == .reconnecting ? TB.amber : TB.rose).cgColor
        toolTip = (state != .healthy || text.contains("Prefs")) ? (tooltip + " — Click to open Preferences") : tooltip
        window?.invalidateCursorRects(for: self)
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if isInteractiveLink {
            let hitWidth = max(0, bounds.width - (trailingAccessory?.frame.width ?? 0) - 8)
            addCursorRect(NSRect(x: 0, y: 0, width: hitWidth, height: bounds.height), cursor: .pointingHand)
        }
    }

    override func mouseDown(with event: NSEvent) {
        if isInteractiveLink, let action = onAttentionClick {
            let pt = convert(event.locationInWindow, from: nil)
            if let acc = trailingAccessory, acc.frame.contains(pt) {
                super.mouseDown(with: event)
                return
            }
            action()
            return
        }
        super.mouseDown(with: event)
    }
}

/// Conditional warning banner (deep-sweep issue: amber; malformed baseURL override: rose).
final class WarningBannerView: NSView {
    private let icon = TB.label("⚠︎", size: 11, color: TB.amber, weight: .bold)
    private let label = NSTextField(labelWithString: "")

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.borderWidth = 1
        translatesAutoresizingMaskIntoConstraints = false
        icon.translatesAutoresizingMaskIntoConstraints = false
        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = TB.sans(11)
        label.usesSingleLineMode = true
        label.maximumNumberOfLines = 1
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addSubview(icon)
        addSubview(label)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 5),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            heightAnchor.constraint(equalToConstant: 20),
        ])
        isHidden = true
    }
    required init?(coder: NSCoder) { fatalError("unsupported") }

    func update(_ text: String, rose: Bool) {
        let tint = rose ? TB.rose : TB.amber
        label.stringValue = text
        label.textColor = tint
        icon.textColor = tint
        layer?.backgroundColor = tint.withAlphaComponent(0.12).cgColor
        layer?.borderColor = tint.withAlphaComponent(0.35).cgColor
        isHidden = text.isEmpty
    }
}

/// One immutable snapshot of everything the popover renders. Built by the AppDelegate
/// on the 1s tick and on open; a pure value over app state, so tests can construct and
/// feed it directly.
struct SubscriptionPopoverSummary: Equatable {
    var monthlySubsUSD: Double
    var mtdAPISpendUSD: Double
    var monthlyCapUSD: Double? = nil
    var nextResetAt: Date = Date()
    var activeCount: Int = 0
    var mtdTotalUSD: Double { monthlySubsUSD + mtdAPISpendUSD }
}

struct PopoverDisplay {
    var flowApp: String? = nil
    var flowModel: String? = nil
    var rateText: String = ""
    var rateTooltip: String = ""
    var period: HistoryStore.Span = .week
    var microText: String = ""
    var heroText: String = ""
    var metrics: [(String, NSColor?)] = []
    var chart: HistoryStore.Chart = HistoryStore.Chart()
    var rangeText: String = ""
    var detailText: String = ""
    var models: [HistoryStore.ModelTotal] = []
    var openApps: [[String: Any]] = []
    var statusText: String = ""
    var statusState: StatusStripView.State = .healthy
    var statusTooltip: String = ""
    var spikeAlertsOn: Bool = true
    var launchAtLogin: Bool = false
    var warningDeep: String? = nil
    var warningBase: String? = nil
    var keyBudget: KeyBudgetInfo? = nil
    var liveRPM: Double = 0
    var liveTPM: Double = 0
    var subscriptionBudget: SubscriptionPopoverSummary? = nil
    var directEstUSD: Double = 0
    var estSavingsUSD: Double = 0
}

/// Target object for closure-backed NSMenu items (the popover's "more" menu).
final class MenuItemAction: NSObject {
    private let run: () -> Void
    init(_ run: @escaping () -> Void) { self.run = run }
    @objc func fire() { run() }
}

/// Content of the TokenBurn status popover: a fixed-width (384pt) dark obsidian panel
/// with a live summary card, open-apps strip, top-models card, status strip and
/// controls. Self-sizing: every update recomputes preferredContentSize so the popover
/// hugs its content with no dead space.
final class PopoverViewController: NSViewController {
    static let width: CGFloat = 432
    private static var margin: CGFloat { TB.isLiteLLM ? 17 : 12 }

    private(set) var stack: NSStackView!
    private(set) var brandLabel: NSTextField!
    private(set) var ratePill: NSTextField!
    private(set) var periodBar: SegmentedPeriodBar!
    private(set) var summaryCard: SummaryCardView!
    private(set) var activityTab: Int = 0
    private var activityHeaderRow: NSView!
    private var appsTabBtn: PillButton!
    private var modelsTabBtn: PillButton!
    private var lastHasApps = false
    private var lastHasModels = false
    private(set) var openApps: OpenAppsView!
    private var modelsContainer = NSView()
    private(set) var modelsCard: ModelsCardView!
    private(set) var statusStrip: StatusStripView!
    private var spikeAlertsButton: PillButton!
    private(set) var deepWarning: WarningBannerView!
    private(set) var baseWarning: WarningBannerView!
    private(set) var dashboardButton: PillButton!
    private(set) var plansButton: PillButton!
    private(set) var refreshButton: PillButton!
    private(set) var copyButton: PillButton!
    private(set) var islandButton: PillButton!
    private(set) var prefsButton: PillButton!
    private(set) var moreButton: PillButton!
    private var menuActions: [MenuItemAction] = []

    var onPeriod: ((HistoryStore.Span) -> Void)?
    var onDashboard: (() -> Void)?
    var onSelectApp: ((String) -> Void)?
    var onRefresh: (() -> Void)?
    var onCopy: (() -> Void)?
    var onExport: (() -> Void)?
    var onCheckUpdates: (() -> Void)?
    var onToggleIsland: (() -> Void)?
    var onPrefs: (() -> Void)?
    var onPlans: (() -> Void)?
    var onQuit: (() -> Void)?

    var onSizeChange: ((NSSize) -> Void)?

    private var contentWidth: CGFloat { Self.width - 2 * Self.margin }

    override func loadView() {
        view = makeRootView()
    }

    func update(_ display: PopoverDisplay) {
        _ = self.view
        setRateText(display.rateText)
        ratePill.toolTip = display.rateTooltip
        periodBar.setSelected(display.period)
        summaryCard.update(microText: display.microText,
                           heroText: display.heroText,
                           metrics: display.metrics,
                           chart: display.chart,
                           rangeText: display.rangeText,
                           detailText: display.detailText,
                           keyBudget: display.keyBudget,
                           liveRPM: display.liveRPM,
                           liveTPM: display.liveTPM,
                           subscriptionBudget: display.subscriptionBudget,
                           directEstUSD: display.directEstUSD,
                           estSavingsUSD: display.estSavingsUSD,
                           period: display.period)
        openApps.update(display.openApps)
        modelsCard.update(display.models)
        lastHasApps = !openApps.isEmpty
        lastHasModels = !display.models.isEmpty
        syncActivityTab()
        spikeAlertsButton?.setTitle(display.spikeAlertsOn ? "Spike alerts ✓" : "Spike alerts off")
        islandButton?.layer?.borderColor = (Config.defaults.bool(forKey: Config.notchKey) ? TB.accentBorder : TB.line).cgColor
        statusStrip.update(text: display.statusText,
                           state: display.statusState,
                           tooltip: display.statusTooltip)
        statusStrip.setFlow(app: TB.isLiteLLM ? nil : display.flowApp, model: TB.isLiteLLM ? nil : display.flowModel)
        deepWarning.update(display.warningDeep ?? "", rose: false)
        baseWarning.update(display.warningBase ?? "", rose: true)
        relayout()
    }

    private func syncActivityTab() {
        guard TB.isLiteLLM else { return }
        activityHeaderRow?.isHidden = !(lastHasApps || lastHasModels)
        if let appsTabBtn, let modelsTabBtn {
            let activeFill = TB.isLight ? NSColor.white : TB.hex(0x282f46)
            appsTabBtn.setColors(fill: activityTab == 0 ? activeFill : .clear,
                                 hoverFill: activityTab == 0 ? activeFill : TB.hoverFill,
                                 pressedFill: TB.pressedFill,
                                 ink: activityTab == 0 ? TB.accentText : TB.muted)
            modelsTabBtn.setColors(fill: activityTab == 1 ? activeFill : .clear,
                                   hoverFill: activityTab == 1 ? activeFill : TB.hoverFill,
                                   pressedFill: TB.pressedFill,
                                   ink: activityTab == 1 ? TB.accentText : TB.muted)
        }
        if activityTab == 0 && lastHasApps {
            openApps.isHidden = false
            modelsContainer.isHidden = true
        } else {
            openApps.isHidden = true
            modelsContainer.isHidden = !lastHasModels
        }
    }

    func flashRefreshing() {
        flashSymbol(refreshButton, to: "hourglass", back: "arrow.clockwise")
    }

    func flashCopied() {
        flashSymbol(copyButton, to: "checkmark", back: "doc.on.doc")
    }

    /// Identity signature of the rendered structure: card containers plus model rows.
    /// Stable across in-place ticks (no rebuilds), so QA can pin "structure frozen".
    func structureIDs() -> [ObjectIdentifier] {
        var ids = [ObjectIdentifier(summaryCard), ObjectIdentifier(openApps),
                   ObjectIdentifier(modelsCard), ObjectIdentifier(statusStrip)]
        ids += modelsCard.rows.map { ObjectIdentifier($0) }
        return ids
    }

    private func flashSymbol(_ button: PillButton, to: String, back: String) {
        button.setSymbol(to)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak button] in
            button?.setSymbol(back)
        }
    }

    private func relayout() {
        openApps.prepare(width: contentWidth)
        let height = ceil(stack.fittingSize.height) + 2 * Self.margin
        let size = NSSize(width: Self.width, height: max(height, 120))
        if preferredContentSize != size {
            preferredContentSize = size
            onSizeChange?(size)
        }
    }

    private func setRateText(_ text: String) {
        let bolt = "\u{26A1}\u{FE0E}"
        let warn = "\u{26A0}\u{FE0E}"
        let dot = "·"
        let pill = NSMutableAttributedString()
        let valueFont = TB.mono(11, .semibold)
        func run(_ s: String, _ color: NSColor) {
            pill.append(NSAttributedString(string: s, attributes: [.font: valueFont, .foregroundColor: color]))
        }
        if text.hasPrefix(bolt) {
            run(bolt, TB.accentText)
            run(String(text.dropFirst(bolt.count)), TB.ink)
        } else if text.hasPrefix(dot) {
            run(dot, TB.accentText)
            run(String(text.dropFirst(dot.count)), TB.ink)
        } else if text.hasPrefix(warn) {
            run(warn, TB.rose)
            run(String(text.dropFirst(warn.count)), TB.ink)
        } else {
            run(text, TB.muted)
        }
        ratePill.attributedStringValue = pill
    }

    private func makeRootView() -> NSVisualEffectView {
        let effect = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: Self.width, height: 120))
        effect.material = TB.isLight ? .popover : .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.appearance = NSAppearance(named: TB.isLight ? .aqua : .darkAqua)

        let overlay = NSView()
        overlay.wantsLayer = true
        overlay.translatesAutoresizingMaskIntoConstraints = false
        overlay.layer?.backgroundColor = (TB.isLiteLLM ? TB.face : TB.overlay).cgColor
        overlay.layer?.cornerRadius = TB.isLiteLLM ? 18 : 10
        overlay.layer?.borderWidth = 1
        overlay.layer?.borderColor = TB.line.cgColor
        effect.addSubview(overlay)
        NSLayoutConstraint.activate([
            overlay.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            overlay.topAnchor.constraint(equalTo: effect.topAnchor),
            overlay.bottomAnchor.constraint(equalTo: effect.bottomAnchor),
        ])

        stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .width
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: Self.margin),
            stack.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -Self.margin),
            stack.topAnchor.constraint(equalTo: effect.topAnchor, constant: Self.margin),
            stack.bottomAnchor.constraint(equalTo: effect.bottomAnchor, constant: -Self.margin),
            effect.widthAnchor.constraint(equalToConstant: Self.width),
        ])

        buildHeader()
        buildCards()
        buildStatus()
        buildFooter()
        for child in stack.arrangedSubviews {
            child.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        return effect
    }

    private func buildHeader() {
        let bolt = BoltView(size: TB.isLiteLLM ? 23 : 13)
        brandLabel = TB.label("TokenBurn", size: 17, color: TB.ink, weight: .bold)
        ratePill = TB.label("", size: 11, color: TB.ink, weight: .semibold, mono: true)
        ratePill.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        periodBar = SegmentedPeriodBar()
        periodBar.onSelect = { [weak self] span in self?.onPeriod?(span) }
        if TB.isLiteLLM {
            periodBar.widthAnchor.constraint(equalToConstant: 156).isActive = true
            let header = NSStackView(views: [bolt, brandLabel, TB.spacer(), periodBar])
            header.orientation = .horizontal
            header.alignment = .centerY
            header.spacing = 7
            stack.addArrangedSubview(header)
        } else {
            let header = NSStackView(views: [bolt, brandLabel, TB.spacer(), ratePill])
            header.orientation = .horizontal
            header.alignment = .centerY
            header.spacing = 7
            stack.addArrangedSubview(header)
            stack.addArrangedSubview(periodBar)
        }
    }

    private func buildCards() {
        summaryCard = SummaryCardView()
        summaryCard.budgetStrip.onPress = { [weak self] in self?.onPlans?() }
        stack.addArrangedSubview(summaryCard)

        let actTitle = TB.label("Live activity", size: 13.5, color: TB.ink, weight: .bold)
        let segWrap = NSView()
        segWrap.wantsLayer = true
        segWrap.layer?.cornerRadius = 10
        segWrap.layer?.backgroundColor = TB.wash.cgColor
        segWrap.translatesAutoresizingMaskIntoConstraints = false
        appsTabBtn = PillButton(title: "Apps", fill: .clear, ink: TB.accentText, hoverFill: TB.hoverFill, pressedFill: TB.pressedFill, corner: 8, height: 24)
        appsTabBtn.layer?.borderWidth = 0
        appsTabBtn.onPress = { [weak self] in self?.activityTab = 0; self?.syncActivityTab(); self?.relayout() }
        modelsTabBtn = PillButton(title: "Models", fill: .clear, ink: TB.muted, hoverFill: TB.hoverFill, pressedFill: TB.pressedFill, corner: 8, height: 24)
        modelsTabBtn.layer?.borderWidth = 0
        modelsTabBtn.onPress = { [weak self] in self?.activityTab = 1; self?.syncActivityTab(); self?.relayout() }
        let segStack = NSStackView(views: [appsTabBtn, modelsTabBtn])
        segStack.orientation = .horizontal
        segStack.distribution = .fillEqually
        segStack.spacing = 2
        segStack.translatesAutoresizingMaskIntoConstraints = false
        segWrap.addSubview(segStack)
        NSLayoutConstraint.activate([
            segStack.leadingAnchor.constraint(equalTo: segWrap.leadingAnchor, constant: 2),
            segStack.trailingAnchor.constraint(equalTo: segWrap.trailingAnchor, constant: -2),
            segStack.topAnchor.constraint(equalTo: segWrap.topAnchor, constant: 2),
            segStack.bottomAnchor.constraint(equalTo: segWrap.bottomAnchor, constant: -2),
            segWrap.widthAnchor.constraint(equalToConstant: 120),
        ])
        let actRow = NSStackView(views: [actTitle, TB.spacer(), segWrap])
        actRow.orientation = .horizontal
        actRow.alignment = .centerY
        actRow.isHidden = !TB.isLiteLLM
        activityHeaderRow = actRow
        stack.addArrangedSubview(actRow)

        openApps = OpenAppsView()
        openApps.onSelectApp = { [weak self] name in self?.onSelectApp?(name) }
        openApps.useListRows = TB.isLiteLLM
        stack.addArrangedSubview(openApps)
        modelsCard = ModelsCardView()
        if TB.isLiteLLM {
            modelsContainer.translatesAutoresizingMaskIntoConstraints = false
            modelsContainer.addSubview(modelsCard)
            NSLayoutConstraint.activate([
                modelsCard.leadingAnchor.constraint(equalTo: modelsContainer.leadingAnchor),
                modelsCard.trailingAnchor.constraint(equalTo: modelsContainer.trailingAnchor),
                modelsCard.topAnchor.constraint(equalTo: modelsContainer.topAnchor),
                modelsCard.bottomAnchor.constraint(equalTo: modelsContainer.bottomAnchor),
            ])
            stack.addArrangedSubview(modelsContainer)
        } else {
            stack.addArrangedSubview(modelsCard)
        }
    }

    private func buildStatus() {
        statusStrip = StatusStripView()
        statusStrip.onAttentionClick = { [weak self] in self?.onPrefs?() }
        refreshButton = PillButton(title: "Refresh", fill: .clear, ink: TB.muted,
                                   hoverFill: TB.hoverFill, pressedFill: TB.pressedFill,
                                   corner: 6, height: 22, hoverInk: TB.ink,
                                   symbol: "arrow.clockwise", iconWidth: 26,
                                   axLabel: "Refresh Now")
        refreshButton.layer?.borderWidth = 0
        refreshButton.toolTip = "Refresh now  ⌘R"
        refreshButton.onPress = { [weak self] in self?.onRefresh?() }
        statusStrip.attachTrailing(refreshButton)
        if !TB.isLiteLLM { stack.addArrangedSubview(statusStrip) }
        deepWarning = WarningBannerView()
        stack.addArrangedSubview(deepWarning)
        baseWarning = WarningBannerView()
        stack.addArrangedSubview(baseWarning)
    }

    private func buildFooter() {
        let c: CGFloat = TB.isLiteLLM ? 10 : 8
        let btnH: CGFloat = TB.isLiteLLM ? 34 : 32
        dashboardButton = PillButton(title: "Expand Dashboard",
                                     fill: TB.accent, ink: TB.accentInk,
                                     hoverFill: TB.accentHover, pressedFill: TB.accentPress,
                                     corner: c, height: btnH,
                                     keyHint: "⌘D",
                                     hintColor: TB.accentInk.withAlphaComponent(0.86),
                                     axLabel: "Open Dashboard…")
        if TB.isLiteLLM {
            dashboardButton.displayTitle = "Open dashboard  ↗"
            dashboardButton.showKeyHint = false
            dashboardButton.setFont(TB.sans(12.5, .semibold))
        }
        dashboardButton.layer?.borderColor = TB.accentBorder.cgColor
        dashboardButton.setContentHuggingPriority(.init(1), for: .horizontal)
        dashboardButton.toolTip = "Open Dashboard  ⌘D"
        dashboardButton.onPress = { [weak self] in self?.onDashboard?() }
        plansButton = PillButton(title: "Plans", fill: TB.isLiteLLM ? TB.wash : TB.card, ink: TB.ink,
                                 hoverFill: TB.hoverFill, pressedFill: TB.pressedFill,
                                 corner: c, height: btnH, axLabel: "Subscriptions & Plans")
        if TB.isLiteLLM { plansButton.layer?.borderWidth = 0; plansButton.setFont(TB.sans(12.5, .semibold)) }
        plansButton.toolTip = "Subscriptions & Budget"
        plansButton.onPress = { [weak self] in self?.onPlans?() }
        copyButton = PillButton(title: "Copy", fill: TB.isLiteLLM ? TB.wash : TB.card, ink: TB.ink,
                                hoverFill: TB.hoverFill, pressedFill: TB.pressedFill,
                                corner: c, height: btnH, symbol: "doc.on.doc", iconWidth: 34,
                                axLabel: "Copy Summary")
        copyButton.toolTip = "Copy usage summary  ⌘C"
        copyButton.onPress = { [weak self] in self?.onCopy?() }
        islandButton = PillButton(title: "Island", fill: TB.isLiteLLM ? TB.wash : TB.card, ink: TB.ink,
                                  hoverFill: TB.hoverFill, pressedFill: TB.pressedFill,
                                  corner: c, height: btnH, symbol: "rectangle.topthird.inset.filled", iconWidth: TB.isLiteLLM ? nil : 34,
                                  axLabel: "Toggle Dynamic Island")
        if TB.isLiteLLM {
            islandButton.displayTitle = "Island"
            islandButton.layer?.borderWidth = 0
            islandButton.setFont(TB.sans(12.5, .semibold))
        }
        islandButton.toolTip = "Toggle Dynamic Island"
        islandButton.onPress = { [weak self] in self?.onToggleIsland?() }
        prefsButton = PillButton(title: "Prefs…", fill: TB.isLiteLLM ? TB.wash : TB.card, ink: TB.ink,
                                 hoverFill: TB.hoverFill, pressedFill: TB.pressedFill,
                                 corner: c, height: btnH, symbol: "gearshape", iconWidth: TB.isLiteLLM ? nil : 34,
                                 axLabel: "Preferences…")
        if TB.isLiteLLM {
            prefsButton.displayTitle = "Settings"
            prefsButton.layer?.borderWidth = 0
            prefsButton.setFont(TB.sans(12.5, .semibold))
        }
        prefsButton.toolTip = "Preferences…  ⌘,"
        prefsButton.onPress = { [weak self] in self?.onPrefs?() }
        moreButton = PillButton(title: "More", fill: TB.isLiteLLM ? .clear : TB.card, ink: TB.muted,
                                hoverFill: TB.hoverFill, pressedFill: TB.pressedFill,
                                corner: TB.isLiteLLM ? 6 : c, height: TB.isLiteLLM ? 22 : btnH,
                                symbol: "ellipsis", iconWidth: TB.isLiteLLM ? 24 : 34,
                                axLabel: "More actions")
        if TB.isLiteLLM { moreButton.layer?.borderWidth = 0 }
        moreButton.toolTip = "More actions"
        moreButton.onPress = { [weak self] in self?.showMoreMenu() }
        let bar = NSStackView(views: TB.isLiteLLM
                              ? [dashboardButton, plansButton, islandButton, prefsButton]
                              : [dashboardButton, copyButton, islandButton, prefsButton, moreButton])
        bar.orientation = .horizontal
        bar.alignment = .centerY
        bar.distribution = .fill
        bar.spacing = 6
        if TB.isLiteLLM {
            spikeAlertsButton = PillButton(title: "Spike alerts ✓", fill: .clear, ink: TB.muted,
                                           hoverFill: TB.hoverFill, pressedFill: TB.pressedFill,
                                           corner: 6, height: 22, hoverInk: TB.ink,
                                           axLabel: "Toggle spike alerts")
            spikeAlertsButton.layer?.borderWidth = 0
            spikeAlertsButton.setFont(TB.sans(11.5, .medium))
            spikeAlertsButton.onPress = { [weak self] in
                let cur = Config.defaults.object(forKey: Config.spikeAlertsKey) == nil || Config.defaults.bool(forKey: Config.spikeAlertsKey)
                Config.defaults.set(!cur, forKey: Config.spikeAlertsKey)
                self?.spikeAlertsButton.setTitle(!cur ? "Spike alerts ✓" : "Spike alerts off")
            }
            let statusRow = NSStackView(views: [statusStrip, TB.spacer(), spikeAlertsButton, moreButton])
            statusRow.orientation = .horizontal
            statusRow.alignment = .centerY
            statusRow.spacing = 4
            let footerDiv = NSView()
            footerDiv.wantsLayer = true
            footerDiv.layer?.backgroundColor = TB.line.cgColor
            footerDiv.translatesAutoresizingMaskIntoConstraints = false
            footerDiv.heightAnchor.constraint(equalToConstant: 1).isActive = true
            for row in [statusRow as NSView, footerDiv, bar] {
                stack.addArrangedSubview(row)
            }
        } else {
            stack.addArrangedSubview(bar)
        }
    }

    /// The "⋯" overflow menu: Export CSV… and Quit (⌘Q still works from the keyboard).
    /// History file, Notifications, Spike alerts and Launch at login live in Prefs…
    func makeMoreMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menuActions.removeAll()
        func add(_ title: String, key: String = "", _ run: @escaping () -> Void) {
            let action = MenuItemAction(run)
            menuActions.append(action)
            let item = NSMenuItem(title: title, action: #selector(MenuItemAction.fire), keyEquivalent: key)
            item.target = action
            menu.addItem(item)
        }
        add("Check for Updates…") { [weak self] in self?.onCheckUpdates?() }
        add("Export CSV…") { [weak self] in self?.onExport?() }
        menu.addItem(.separator())
        add("Quit TokenBurn", key: "q") { [weak self] in self?.onQuit?() }
        return menu
    }

    private func showMoreMenu() {
        let menu = makeMoreMenu()
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: moreButton.bounds.height + 4), in: moreButton)
    }
}

/// Owns the NSPopover shown from the status item: dark, transient, animated, with a
/// global click-outside dismissal (needed because .accessory apps are not always
/// active) and local keyboard shortcuts while open (Esc, 1-4, Left/Right, ⌘D/⌘R/⌘C/
/// ⌘,/⌘Q). Monitors are installed on show and removed on close/terminate.
final class PopoverController: NSObject, NSPopoverDelegate {
    let popover: NSPopover = {
        let p = NSPopover()
        p.behavior = .transient
        p.animates = true
        p.appearance = NSAppearance(named: TB.isLight ? .aqua : .darkAqua)
        return p
    }()
    private(set) var content = PopoverViewController()
    weak var app: AppDelegate?
    var isOpen: Bool { popover.isShown }

    /// Theme switch: views read TB tokens at build time, so swap in a freshly built
    /// content controller (actions and size callback re-wired).
    func rebuildContent() {
        let wasOpen = popover.isShown
        popover.appearance = NSAppearance(named: TB.isLight ? .aqua : .darkAqua)
        content = PopoverViewController()
        popover.contentViewController = content
        wireActions()
        content.onSizeChange = { [weak self] size in self?.popover.contentSize = size }
        if let app {
            content.update(app.popoverDisplay(app.liveRates(window: app.windowSpan())))
        }
        if !wasOpen { return }
        popover.contentSize = content.preferredContentSize
    }

    private var clickMonitor: Any?
    private var keyMonitor: Any?

    init(app: AppDelegate) {
        self.app = app
        super.init()
        popover.contentViewController = content
        popover.delegate = self
        wireActions()
        content.onSizeChange = { [weak self] size in
            self?.popover.contentSize = size
        }
    }

    func toggle(from button: NSStatusBarButton?) {
        if isOpen { close() } else { show(from: button) }
    }

    func show(from button: NSStatusBarButton?) {
        guard let button, button.window != nil else { return }   // headless-safe (tests)
        show(anchorView: button, edge: .maxY)
    }

    func show(anchorView: NSView, edge: NSRectEdge) {
        guard anchorView.window != nil else { return }
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: anchorView.bounds, of: anchorView, preferredEdge: edge)
        content.view.window?.makeKey()
    }

    func close() {
        if popover.isShown {
            popover.close()   // popoverDidClose runs the cleanup
        } else {
            handleClosed()
        }
    }

    func closeImmediately() {
        if popover.isShown {
            let prev = popover.animates
            popover.animates = false
            popover.close()
            popover.animates = prev
        } else {
            handleClosed()
        }
    }

    func teardown() {
        close()
        removeMonitors()
    }

    func popoverWillShow(_ notification: Notification) {
        app?.popoverOpen = true
        installMonitors()
        app?.updateUITimerLeeway()
    }

    func popoverDidClose(_ notification: Notification) {
        handleClosed()
    }

    private func handleClosed() {
        app?.popoverOpen = false
        removeMonitors()
        app?.updateUITimerLeeway()
        app?.island.resumeFromExclusiveSurface()   // popover gone → island (if enabled) returns
    }

    private func installMonitors() {
        guard clickMonitor == nil, keyMonitor == nil else { return }
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard let self, self.popover.isShown else { return }
            // Clicks on our own status button are handled by the button action (toggle);
            // a global close here would close-then-instantly-reopen.
            if let button = self.app?.item.button,
               let window = button.window,
               NSPointInRect(NSEvent.mouseLocation, window.convertToScreen(button.bounds)) {
                return
            }
            self.close()
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.handleKey(event) ?? event
        }
    }

    private func removeMonitors() {
        if let m = clickMonitor { NSEvent.removeMonitor(m); clickMonitor = nil }
        if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil }
    }

    private func handleKey(_ event: NSEvent) -> NSEvent? {
        guard popover.isShown else { return event }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let bare = flags.isEmpty
        let chars = event.charactersIgnoringModifiers ?? ""
        switch event.keyCode {
        case 53:                                   // Esc
            close()
            return nil
        case 123 where bare:                       // Left arrow
            cycle(-1)
            return nil
        case 124 where bare:                       // Right arrow
            cycle(1)
            return nil
        default:
            break
        }
        if bare, chars.count == 1, let digit = chars.first,
           let idx = digit.wholeNumberValue, (1...4).contains(idx) {
            content.periodBar.select(HistoryStore.Span.cycleOrder[idx - 1])
            return nil
        }
        if flags == .command {
            switch chars.lowercased() {
            case "d": app?.openDashboard(); return nil
            case "r": app?.refreshNow(); return nil
            case "c": app?.copySummary(); return nil
            case ",": app?.editConfig(); return nil
            case "w": close(); return nil
            case "q": NSApp.terminate(nil); return nil
            default: break
            }
        }
        return event
    }

    private func cycle(_ direction: Int) {
        let order = HistoryStore.Span.cycleOrder
        let idx = order.firstIndex(of: app?.summarySpan ?? .week) ?? 0
        content.periodBar.select(order[(idx + direction + order.count) % order.count])
    }

    private func wireActions() {
        content.onPeriod = { [weak self] span in self?.app?.setSummarySpan(span) }
        content.onDashboard = { [weak self] in self?.app?.openDashboard() }
        content.onSelectApp = { [weak self] name in self?.app?.openDashboardDetail(kind: "app", name: name) }
        content.onRefresh = { [weak self] in self?.app?.refreshNow() }
        content.onCopy = { [weak self] in self?.app?.copySummary() }
        content.onExport = { [weak self] in self?.closeImmediately(); self?.app?.exportCSV() }
        content.onCheckUpdates = { [weak self] in self?.close(); AutoUpdater.checkManually() }
        content.onToggleIsland = { [weak self] in self?.app?.toggleNotchIsland() }
        content.onPrefs = { [weak self] in self?.app?.openPreferences(initialTab: 0) }
        content.onPlans = { [weak self] in self?.app?.openPreferences(initialTab: 2) }
        content.onQuit = { NSApp.terminate(nil) }
    }
}
// MARK: - App

// MARK: - Local insights and opt-in workspace snapshots
struct InsightOptions: Decodable {
    struct Gateway: Decodable { let name, url, keyVariable: String }
    struct Plan: Decodable {
        let source: String
        let equivalentPerMillion: Double
        let alternativeMonthlyUSD: Double?
        let category: String?
    }
    let projects: [String:String]?
    let repositories: [String:String]?
    let localRates: [String:Double]?
    let plans: [String:Plan]?
    let gateways: [Gateway]?
    let reports: Bool?
    let sharedFolder: String?
    let device: String?
}

struct UsageSnapshot: Codable {
    let device, month: String
    let updated: Date
    let apiUSD, subscriptionsUSD, tokens: Double
}

struct TeamPolicy: Codable {
    let devices: [String]
    let budgetUSD: Double
}

final class WorkspaceInsights {
    private(set) var options: InsightOptions?
    static var root: URL { SubscriptionLedger.supportDirURL }
    struct GatewaySnapshot {
        let name: String
        let url: String
        var status: String
        var spend: Double?
        var maxBudget: Double?
        var ok: Bool
    }
    var gateways: [String:String] = [:]
    var gatewaySnapshots: [String:GatewaySnapshot] = [:]
    var team: [String:String] = [:]
    var status = ""
    private var lastRun = Date.distantPast
    private let worker = DispatchQueue(label:"TokenBurn.reports", qos:.utility)
    private var busy = false
    private var samples: [String:[(Date,Double)]] = [:]
    private(set) var warnings: [String] = []
    private var sampled = Date.distantPast

    // Rolling per-source baseline excludes the last thirty seconds.
    func observe(_ rates: [String:Double], now: Date) {
        guard now.timeIntervalSince(sampled) >= 5 else { return }
        sampled = now
        warnings = []
        for name in Set(samples.keys).union(rates.keys) {
            var series = (samples[name] ?? []).filter { now.timeIntervalSince($0.0) < 300 }
            let baseline = series.filter { now.timeIntervalSince($0.0) >= 30 }
            series.append((now,rates[name] ?? 0))
            if baseline.count >= 12, let first = series.suffix(5).first,
               now.timeIntervalSince(first.0) <= 35 {
                let avg = baseline.reduce(0.0) { $0 + $1.1 } / Double(baseline.count)
                if avg > 0, series.suffix(5).allSatisfy({$0.1 > max(50,avg * 4)}) {
                    warnings.append(name + " · sustained over 4× baseline")
                }
            }
            samples[name] = series.contains(where:{$0.1 > 0}) ? series : nil
        }
    }

    func load() {
        let url = Self.root.appendingPathComponent("insights.json")
        guard FileManager.default.fileExists(atPath:url.path) else { return }
        do { options = try JSONDecoder().decode(InsightOptions.self,from:Data(contentsOf:url)) }
        catch { status = "Could not read insights.json. Check the configuration." }
    }

    func refresh(history: HistoryStore, online: Bool, now: Date) {
        guard let opt = options, !busy, now.timeIntervalSince(lastRun) >= 300, !history.loadPending, history.lastReadError == nil else { return }
        busy = true
        lastRun = now
        gateways = [:]
        gatewaySnapshots = [:]
        if online {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 8
            let session = URLSession(configuration: cfg, delegate: NoGatewayRedirect(), delegateQueue: nil)
            func numVal(_ v: Any?) -> Double? {
                if let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { return n.doubleValue }
                if let s = v as? String { return Double(s.trimmingCharacters(in: .whitespacesAndNewlines)) }
                return nil
            }
            for gate in (opt.gateways ?? []).prefix(12) {
                if gateways[gate.name] == nil { gateways[gate.name] = "Checking…" }
                gatewaySnapshots[gate.name] = GatewaySnapshot(name: gate.name, url: gate.url, status: "Checking…", spend: nil, maxBudget: nil, ok: false)
                // Gateway credential isolation: ONLY read the gateway's own TOKENBURN_GATEWAY_*
                // variable from environment or .env — never fall back to the primary LITELLM_API_KEY.
                let gateKey = gate.keyVariable.hasPrefix("TOKENBURN_GATEWAY_")
                    ? (ProcessInfo.processInfo.environment[gate.keyVariable] ?? Config.envValue([gate.keyVariable], from: Config.envFile))
                    : nil
                guard let address = URL(string:gate.url), address.host != nil, address.user == nil,
                      address.password == nil, address.query == nil, address.fragment == nil,
                      address.scheme == "https" || (address.scheme == "http" && (address.host == "127.0.0.1" || address.host == "localhost")),
                      let key = gateKey, !key.isEmpty else {
                    gateways[gate.name] = "Unavailable · check URL and key variable"
                    gatewaySnapshots[gate.name] = GatewaySnapshot(name: gate.name, url: gate.url, status: "Unavailable · check URL and key variable", spend: nil, maxBudget: nil, ok: false)
                    continue
                }
                var req = URLRequest(url:address.appendingPathComponent("key/info"))
                req.timeoutInterval = 8
                req.setValue("Bearer " + key, forHTTPHeaderField:"Authorization")
                session.dataTask(with:req) { data,response,_ in
                    guard (response as? HTTPURLResponse)?.statusCode == 200, let data,
                          let json = try? JSONSerialization.jsonObject(with:data) as? [String:Any] else {
                        DispatchQueue.main.async {
                            self.gateways[gate.name] = "Unavailable · check URL and key variable"
                            self.gatewaySnapshots[gate.name] = GatewaySnapshot(name: gate.name, url: gate.url, status: "Unavailable · check URL and key variable", spend: nil, maxBudget: nil, ok: false)
                        }
                        return
                    }
                    let info = json["info"] as? [String:Any] ?? json
                    guard let amount = numVal(info["spend"]) else { return }
                    let maxB = numVal(info["max_budget"])
                    let label = String(format:"$%.2f", amount) + (maxB.map { String(format:" of $%.2f", $0) } ?? "")
                    DispatchQueue.main.async {
                        self.gateways[gate.name] = label
                        self.gatewaySnapshots[gate.name] = GatewaySnapshot(name: gate.name, url: gate.url, status: label, spend: amount, maxBudget: maxB, ok: true)
                    }
                }.resume()
            }
            session.finishTasksAndInvalidate()
        }
        let month = String(HistoryStore.dayKey.string(from:now).prefix(7))
        let totals = history.currentCalendarMonthSpend(now:now)
        let dailyReport = HistoryStore.dayKey.string(from:now)
        let snapshot = UsageSnapshot(device:opt.device ?? "local", month:month,updated:now,
            apiUSD:totals.apiSpend,
            subscriptionsUSD:SubscriptionLedger.shared.activeMonthlySubscriptionsUSD,
            tokens:totals.totalTokens)
        worker.async {
            var summary: [String:String] = [:]
            var note = ""
            do {
                let encoded = try JSONEncoder().encode(snapshot)
                if opt.reports == true {
                    let dir = Self.root.appendingPathComponent("Reports")
                    try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
                    try encoded.write(to:dir.appendingPathComponent(month+".json"),options:.atomic)
                    let daily = dir.appendingPathComponent(dailyReport+".json")
                    try encoded.write(to:daily,options:.atomic)
                    note = "Daily and monthly snapshots saved in TokenBurn/Reports"
                }
                if let path = opt.sharedFolder {
                    guard path.hasPrefix("/"), let device = opt.device, Self.valid(device) else { throw CocoaError(.fileReadInvalidFileName) }
                    let folder = URL(fileURLWithPath:path,isDirectory:true)
                    let policy = try JSONDecoder().decode(TeamPolicy.self,from:Data(contentsOf:folder.appendingPathComponent("team.json")))
                    guard policy.devices.contains(device), policy.devices.count <= 64, policy.budgetUSD >= 0 else { throw CocoaError(.fileReadCorruptFile) }
                    try encoded.write(to:folder.appendingPathComponent("usage-"+device+".json"),options:.atomic)
                    var total = 0.0
                    for id in Set(policy.devices) where Self.valid(id) {
                        let url = folder.appendingPathComponent("usage-"+id+".json")
                        guard let bytes = try? Data(contentsOf:url), let peer = try? JSONDecoder().decode(UsageSnapshot.self,from:bytes),
                              peer.month == month, peer.device == id,peer.apiUSD >= 0,peer.subscriptionsUSD >= 0 else {
                            summary[id] = "No current report"; continue
                        }
                        let cost = peer.apiUSD + peer.subscriptionsUSD
                        total += cost
                        summary[id] = String(format:"$%.2f",cost) + (now.timeIntervalSince(peer.updated)>900 ? " · stale" : "")
                    }
                    summary["Reported total"] = String(format:"$%.2f of $%.2f",total,policy.budgetUSD)
                }
            } catch { note = "Report unavailable · check folder permissions and team.json" }
            let result = summary, message = note
            DispatchQueue.main.async { self.team = result; self.status = message; self.busy = false }
        }
    }
    static func valid(_ name:String) -> Bool {
        name.range(of:"^[A-Za-z0-9_-]{1,40}$",options:.regularExpression) != nil
    }
}
private final class NoGatewayRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let insights = WorkspaceInsights()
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
    let litellm = LiteLLMSource()
    let antigravity = AntigravitySource()
    let localAgents = LocalAgentsSource()
    let history: HistoryStore
    let ledger: UsageLedger
    let notifications = SpikeNotifier()
    /// Dark obsidian popover shown from the status item (v2.0 — replaces the v1 NSMenu).
    lazy var popoverController = PopoverController(app: self)
    lazy var island = NotchIslandController(app: self)
    lazy var dashboardWindow = DashboardWindowController()
    /// True while the popover is open — the 1s tick refreshes its content in place.
    var popoverOpen = false {
        didSet {
            litellm.isInteractive = popoverOpen
            if popoverOpen { litellm.wakeFastPoll() }
        }
    }
    /// True from the moment a dashboard open/refocus is requested until its window is
    /// actually on screen (or the 2s bind timeout gives up). While set, a late
    /// popover-close callback (async NSPopover close animation) must not hand the screen
    /// back to the island that the incoming dashboard is about to own.
    var dashboardOpenPending = false
    private var lastToolTip = ""
    private var lastAXValue = ""
    /// Convenience accessor for QA fixtures.
    var popoverContent: PopoverViewController? { popoverController.content }
    /// Non-modal preferences window; retained while open, cleared on close.
    private var prefsEditor: PrefsEditor?
    var peak = 0.0
    var headlineEMA = 0.0
    private var lastRateTick: TimeInterval?
    let started = Date()
    var uiTimer: DispatchSourceTimer?
    private var pollTimer: Timer?
    private var historyScanTimer: Timer?
    private var localAgentsTimer: Timer?
    private var instanceLockFD: Int32 = -1
    private var reopenObserver: NSObjectProtocol?
    private var screenObserver: NSObjectProtocol?
    /// NSWorkspace wake-observer registration token, kept so the observer can be torn
    /// down cleanly at terminate instead of leaking the registration.
    private var wakeObserver: NSObjectProtocol?
    private var a11yObserver: NSObjectProtocol?
    private var iconObserver: NSObjectProtocol?
    private var subscriptionObserver: NSObjectProtocol?
    private enum BarState { case offline, waiting, streaming, average, idle }
    private var barState: BarState = .idle
    private var pendingState: BarState?
    private var pendingSince = 0.0
    /// Last formatted status-item title; refresh() rewrites the button only when it
    /// changes, so an unchanged second cannot churn the pill every tick.
    var lastStatusTitle: String?
    var wokeAt: Date?
    /// Last time a status-item click kicked a forced poll (2s re-click guard).
    var lastClickPoll = Date.distantPast
    /// Summary block's period — the in-memory mirror of the persisted "historyRange"
    /// (cycled in place; see cycleSummarySpan). Clamped to the cycle subset: a legacy
    /// stored 3 Months / All Time reads as 1 Week.
    private(set) var summarySpan: HistoryStore.Span = {
        let stored = HistoryStore.Span(rawValue: Config.defaults.string(forKey: Config.historyRangeKey) ?? "") ?? .week
        return HistoryStore.Span.cycleOrder.contains(stored) ? stored : .week
    }()
    /// Built-in local dashboard: a loopback-only HTTP server serving the live snapshot.
    /// The stats closure hops to the main queue — the dashboard queue never touches
    /// app state directly.
    private lazy var dashboard: DashboardServer = DashboardServer(statsProvider: { [weak self] done in
        DispatchQueue.main.async {
            guard let self else { return done("{}") }
            done(self.dashboardStatsJSON())
        }
    }, csvProvider: { [weak self] done in
        DispatchQueue.main.async {
            guard let self else { return done("") }
            done(self.history.csvDocument())
        }
    })

    init(history: HistoryStore = HistoryStore(), ledger: UsageLedger = UsageLedger()) {
        self.history = history
        self.ledger = ledger
        super.init()
        litellm.onLedgerEvent = { [weak ledger] ev in ledger?.upsert(ev) }
        antigravity.onLedgerEvent = { [weak ledger] ev in ledger?.upsert(ev) }
        localAgents.onLedgerEvent = { [weak ledger] ev in ledger?.upsert(ev) }
        if Config.isCLIMode {
            item.isVisible = false
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    private var isLocalOnlyMode: Bool {
        !Config.hasConfiguredProxy && litellm.lastSuccess == nil
    }

    private func isOffline(at now: Date) -> Bool {
        if isLocalOnlyMode { return false }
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

    private static let reopenNotification = Notification.Name("local.tokenburn.reopen")

    /// Installs a standard AppKit mainMenu so ⌘V/⌘C/⌘X/⌘A/⌘Z/⌘W/⌘,/⌘D/⌘Q work in
    /// Preferences text fields and WKWebView search inputs even under LSUIElement (.accessory).
    private func installMainMenu() {
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        let dashItem = NSMenuItem(title: "Open Dashboard", action: #selector(openDashboard), keyEquivalent: "d")
        dashItem.target = self
        appMenu.addItem(dashItem)
        let prefsItem = NSMenuItem(title: "Preferences…", action: #selector(editConfig), keyEquivalent: ",")
        prefsItem.target = self
        appMenu.addItem(prefsItem)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit TokenBurn", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        let fileItem = NSMenuItem()
        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileItem.submenu = fileMenu
        mainMenu.addItem(fileItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redo)
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        NSApp.mainMenu = mainMenu
    }

    func surfaceUIOnReopen() {
        NSApp.activate(ignoringOtherApps: true)
        if let existing = prefsEditor {
            existing.bringToFront()
            return
        }
        // Reentry: a Dock click or relaunch while the dashboard is open (e.g. it was
        // minimized) must restore that dashboard, not spawn the island or popover over it.
        if dashboardWindow.isOpen {
            dashboardWindow.restoreFromDock()
            return
        }
        if island.enabled {
            island.expandAndHighlight()
        } else if let btn = item.button, btn.window != nil {
            openPopover()
        } else {
            editConfig()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        surfaceUIOnReopen()
        return true
    }

    func prepareForRelaunch() {
        pollTimer?.invalidate(); pollTimer = nil
        historyScanTimer?.invalidate(); historyScanTimer = nil
        localAgentsTimer?.invalidate(); localAgentsTimer = nil
        uiTimer?.cancel(); uiTimer = nil
        popoverController.teardown()
        dashboard.stop()
        history.save(synchronous: true)
        if instanceLockFD >= 0 {
            _ = flock(instanceLockFD, LOCK_UN)
            Darwin.close(instanceLockFD)
            instanceLockFD = -1
        }
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        traceMark("applicationDidFinishLaunching begin")
        installMainMenu()
        // Advisory kernel flock single-instance guard (skipped in CLI modes --once / --once-fast / --export-csv).
        // Unlike a PID file, flock is atomic, immune to PID reuse, releases immediately on crash/exit,
        // and lets a manual second Finder launch surface the running UI instead of popping an error modal.
        if !Config.isCLIMode {
            let dir = Config.appSupportDir.appendingPathComponent("TokenBurn", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let lockPath = dir.appendingPathComponent("tokenburn.lock").path
            let fd = lockPath.withCString { open($0, O_CREAT | O_RDWR, 0o600) }
            if fd >= 0 {
                if flock(fd, LOCK_EX | LOCK_NB) != 0 {
                    Darwin.close(fd)
                    DistributedNotificationCenter.default().postNotificationName(
                        Self.reopenNotification, object: nil, userInfo: nil, deliverImmediately: true)
                    exit(0)
                }
                let pidData = Data("\(ProcessInfo.processInfo.processIdentifier)\n".utf8)
                _ = ftruncate(fd, 0)
                _ = lseek(fd, 0, SEEK_SET)
                pidData.withUnsafeBytes { buf in
                    if let base = buf.baseAddress { _ = write(fd, base, buf.count) }
                }
                instanceLockFD = fd
            }
            reopenObserver = DistributedNotificationCenter.default().addObserver(
                forName: Self.reopenNotification, object: nil, queue: .main
            ) { [weak self] _ in
                self?.surfaceUIOnReopen()
            }
        }
        if !Config.isCLIMode { insights.load() }
        litellm.onKeyInfoResolved = { [weak self] in
            self?.history.fetchIfNeeded()
        }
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
        // Factory Direct sessions, Codex threads and Claude Code transcripts (the same
        // non-proxy credit path as Antigravity: additive localTokens/bySource, spend 0,
        // deduped by LocalAgentsSource's own persisted watermark).
        localAgents.onCredit = { [weak history] req, tokens, _, _ in
            history?.creditLocal(req, tokens)
        }
        // Burn-spike notifications: the delegate must be set before the app finishes
        // launching (verified-safe) so cold-launch clicks reach didReceive. setup()
        // itself is a no-op under --once (bare binary -> requestAuthorization Code=1).
        notifications.setup()
        AutoUpdater.checkOnLaunchIfNeeded()
        item.button?.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .medium)
        // Click toggles the popover; a stale-data click still kicks a forced poll first
        // (see togglePopover), so fresh numbers land by the time the popover is readable.
        item.button?.target = self
        item.button?.action = #selector(togglePopover(_:))
        traceMark("status item + menu ready; firing first poll")
        dashboard.modeHandler = { [weak self] mode in
            DispatchQueue.main.async { self?.setUIMode(mode) }
        }
        dashboard.themeHandler = { [weak self] t in
            DispatchQueue.main.async {
                TB.theme = t
                Config.defaults.set(t.rawValue, forKey: Config.themeKey)
                self?.lastStatusTitle = ""
                self?.popoverController.rebuildContent()
                self?.island.refreshDisplay()
                self?.dashboardWindow.updateAppearance()
                self?.refresh()
            }
        }
        dashboard.prefsHandler = { [weak self] tab in
            DispatchQueue.main.async { self?.openPreferences(initialTab: tab) }
        }
        dashboard.privacyHandler = { [weak self] on in
            DispatchQueue.main.async {
                Privacy.set(on)
                // Re-mask every live native surface; the dashboard page picks the new
                // state up on its next 3s poll (its own toggle blurs stale labels
                // meanwhile so no real name ever flashes).
                self?.lastStatusTitle = ""
                self?.popoverController.rebuildContent()
                self?.island.sync()
                self?.dashboardWindow.reloadIfOpen()
                self?.refresh()
            }
        }
        dashboard.detailProvider = { [weak self] kind, name, reply in
            DispatchQueue.main.async {
                reply(self?.dashboardDetailJSON(kind: kind, name: name) ?? "{}")
            }
        }
        dashboardWindow.onExportCSV = { [weak self] in
            DispatchQueue.main.async { self?.exportCSV() }
        }
        dashboardWindow.onClose = { [weak self] in
            guard let self else { return }
            self.resumeSurfacesAfterDashboardGone()
        }
        dashboardWindow.onMinimize = { [weak self] in
            DispatchQueue.main.async { self?.resumeSurfacesAfterDashboardGone() }
        }
        dashboardWindow.onRestore = { [weak self] in
            DispatchQueue.main.async {
                guard let self else { return }
                self.closePopover()
                self.island.suspendForExclusiveSurface()
                self.syncStatusItemVisibility()
            }
        }
        island.sync()
        poll()
        antigravity.scanIfNeeded()
        localAgents.scanIfNeeded()
        let t1 = Timer.scheduledTimer(withTimeInterval: Config.pollInterval, repeats: true) { [weak self] _ in self?.litellm.poll() }
        RunLoop.main.add(t1, forMode: .common)   // keep polling while the popover is open
        pollTimer = t1
        let t3 = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.history.fetchIfNeeded()
            self.history.accrueModels(from: self.litellm)
            self.litellm.backfillHistoryIfNeeded(ledger: self.ledger, history: self.history)
            self.antigravity.scanIfNeeded()
        }
        RunLoop.main.add(t3, forMode: .common)
        historyScanTimer = t3
        // 3s local-scan cadence: WAL-aware (mtime, size) caching keeps idle ticks near-free,
        // so active local tools (Antigravity, Factory sessions, Codex threads, Claude Code)
        // surface in the live pill within ~3s of their usage.
        let t4 = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            self?.antigravity.scanIfNeeded()
            self?.localAgents.scanIfNeeded()
        }
        RunLoop.main.add(t4, forMode: .common)
        localAgentsTimer = t4
        // 1-second display updates: a dispatch timer with a small leeway while the
        // popover is closed lets macOS coalesce wakeups on battery instead of forcing
        // an exact fire every second; it tightens to zero leeway while the popover is
        // open (live numbers under the user's eyes). Each tick brackets its work with a
        // user-initiated activity assertion so the app can nap between ticks instead of
        // holding the assertion (and never napping) for its whole lifetime.
        let src = DispatchSource.makeTimerSource(queue: .main)
        src.schedule(deadline: .now(), repeating: 1.0, leeway: .milliseconds(200))
        src.setEventHandler { [weak self] in
            guard let self else { return }
            if self.popoverOpen {
                let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "TokenBurn open-popover updates")
                self.refresh()
                ProcessInfo.processInfo.endActivity(activity)
            } else {
                self.refresh()
            }
        }
        src.resume()
        uiTimer = src
        item.button?.setAccessibilityLabel("TokenBurn")
        // Wake-from-sleep: zero the EMA (a pre-sleep rate must never replay as "live"),
        // force a poll so fresh data lands ASAP, and hold the calm idle state until fresh
        // logs arrive (the 30s waking window covers slow proxy reconnects). The returned
        // token is kept and removed at terminate.
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.handleWake()
        }
        a11yObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.popoverController.rebuildContent()
            self.popoverController.content.update(self.popoverDisplay(self.liveRates(window: self.windowSpan())))
        }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.island.handleScreenChange()
        }
        iconObserver = NotificationCenter.default.addObserver(
            forName: .tokenBurnIconsDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            let rates = self.liveRates(window: self.windowSpan())
            if self.popoverOpen {
                self.popoverController.content.update(self.popoverDisplay(rates))
            }
            self.island.refreshDisplay()
            self.dashboardWindow.reloadIfOpen()
        }
        subscriptionObserver = NotificationCenter.default.addObserver(
            forName: .tokenBurnSubscriptionsDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            let rates = self.liveRates(window: self.windowSpan())
            if self.popoverOpen {
                self.popoverController.content.update(self.popoverDisplay(rates))
            }
            self.island.refreshDisplay()
            self.dashboardWindow.reloadIfOpen()
        }
        // Built-in dashboard: loopback-only HTTP server for the local web view.
        // Never started in CLI modes (--once, --once-fast, --export-csv).
        if !Config.isCLIMode { dashboard.start() }
        traceMark("timers armed; first refresh")
        refresh()
        // First-launch onboarding: if unconfigured on very first launch, pop open the UI
        // automatically so an LSUIElement download never feels invisible.
        if !Config.isCLIMode && ProcessInfo.processInfo.environment["TOKENBURN_HOME"] == nil {
            if !Config.defaults.bool(forKey: "hasLaunchedBefore") {
                Config.defaults.set(true, forKey: "hasLaunchedBefore")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                    self?.surfaceUIOnReopen()
                }
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        pollTimer?.invalidate(); pollTimer = nil
        historyScanTimer?.invalidate(); historyScanTimer = nil
        localAgentsTimer?.invalidate(); localAgentsTimer = nil
        uiTimer?.cancel(); uiTimer = nil
        popoverController.teardown()
        dashboard.stop()
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        if let a11yObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(a11yObserver)
            self.a11yObserver = nil
        }
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
            self.screenObserver = nil
        }
        if let iconObserver {
            NotificationCenter.default.removeObserver(iconObserver)
            self.iconObserver = nil
        }
        if let subscriptionObserver {
            NotificationCenter.default.removeObserver(subscriptionObserver)
            self.subscriptionObserver = nil
        }
        if let reopenObserver {
            DistributedNotificationCenter.default().removeObserver(reopenObserver)
            self.reopenObserver = nil
        }
        history.save(synchronous: true)   // terminate-time save must not race process exit
        if instanceLockFD >= 0 {
            _ = flock(instanceLockFD, LOCK_UN)
            Darwin.close(instanceLockFD)
            instanceLockFD = -1
        }
    }

    /// Retune the 1s display timer's leeway: zero while the popover is open (live
    /// numbers under the user's eyes), 200ms otherwise so macOS can coalesce the
    /// wakeups on battery instead of forcing a precise tick every second.
    func updateUITimerLeeway() {
        guard let uiTimer else { return }
        uiTimer.schedule(deadline: .now(), repeating: 1.0,
                         leeway: popoverOpen ? .seconds(0) : .milliseconds(200))
    }

    func poll() {
        litellm.poll()
        history.fetchIfNeeded()
    }

    /// Period selection (segment click or keyboard 1-4): switch the summary period,
    /// persist the choice on the shared "historyRange" key, and refresh the open
    /// popover in place without closing it.
    func setSummarySpan(_ span: HistoryStore.Span) {
        summarySpan = span
        Config.defaults.set(span.rawValue, forKey: Config.historyRangeKey)
        let rates = refresh(openingPopover: true)
        popoverController.content.update(popoverDisplay(rates))
    }

    /// Period cycle (programmatic path and the Left/Right keyboard route):
    /// 1 Day → 1 Week → 1 Month → 1 Year → back.
    func cycleSummarySpan() {
        let order = HistoryStore.Span.cycleOrder
        let idx = order.firstIndex(of: summarySpan) ?? order.firstIndex(of: .week)!
        setSummarySpan(order[(idx + 1) % order.count])
    }

    /// Everything the popover renders, as one immutable snapshot: the header rate pill,
    /// the period summary (hero + metrics + CoreGraphics chart buckets), the open-app
    /// chips, the status strip and any warnings. Pure function of app state; consumed
    /// by PopoverViewController.update and by the QA fixture.
    func popoverDisplay(_ rates: LiveRates) -> PopoverDisplay {
        let window = rates.window
        let histPending = history.loadPending
        let chart = histPending ? HistoryStore.Chart() : history.chart(summarySpan)
        let models: [HistoryStore.ModelTotal]
        if histPending {
            models = []
        } else if let c = topModelsCache, c.rev == history.historyRevision, c.span == summarySpan {
            models = c.list
        } else {
            models = history.topModels(summarySpan)
            topModelsCache = (history.historyRevision, summarySpan, models)
        }
        let detail = summaryDetailLine(chart)
        var rightParts: [String] = []
        if !chart.peak.isEmpty { rightParts.append(chart.peak) }
        if let top = detail.components(separatedBy: " · ").first(where: { $0.hasPrefix("top:") }) {
            rightParts.append(top)
        }
        let rangeLocal = chart.localBuckets.reduce(0, +)
        var metrics: [(String, NSColor?)] = []
        if chart.rangeSpend > 0 && !proxyBillsNothing {
            metrics.append(("\(money(chart.rangeSpend)) burned", TB.isLiteLLM ? TB.accentText : nil))
        }
        if chart.rangeReqs > 0 {
            metrics.append(("\(bigFmt(chart.rangeReqs)) reqs", nil))
        }
        if rangeLocal > 0 {
            metrics.append(("\(bigFmt(rangeLocal)) local", TB.localSeries))
        }
        let openSnap = openAppsSnapshot(window: window, rates: rates)
        let liveApp = openSnap.first(where: { ($0["streaming"] as? Bool) == true })?["name"] as? String
        let subSummary: SubscriptionPopoverSummary? = {
            guard SubscriptionLedger.shared.hasActiveDisplay else { return nil }
            let mtd = history.currentCalendarMonthSpend(now: window.now)
            let st = SubscriptionLedger.shared.state
            return SubscriptionPopoverSummary(
                monthlySubsUSD: SubscriptionLedger.shared.activeMonthlySubscriptionsUSD,
                mtdAPISpendUSD: mtd.apiSpend,
                monthlyCapUSD: st.monthlyCapUSD,
                nextResetAt: mtd.nextResetDate,
                activeCount: SubscriptionLedger.shared.activeEntries().count
            )
        }()
        let directEst = models.reduce(0.0) { acc, m in
            acc + DashboardServer.estimateDirectPrice(model: m.name, tokens: m.tokens, actualSpend: m.spend)
        }
        // Privacy mode: display names mask after pricing math (which needs the real
        // model id), so the estimate stays exact while every shown label is generic.
        let shownModels: [HistoryStore.ModelTotal] = Privacy.enabled
            ? models.map { HistoryStore.ModelTotal(name: Privacy.label(.model, $0.name), tokens: $0.tokens, spend: $0.spend) }
            : models
        let estSavings = max(0.0, directEst - chart.rangeSpend)
        return PopoverDisplay(
            flowApp: liveApp, flowModel: liveApp == nil ? nil : shownModels.first?.name,
            rateText: ratePillText(rates),
            rateTooltip: "TokenBurn · LiteLLM output tok/s",
            period: summarySpan,
            microText: "TOKENS BURNED · \(summarySpan.rawValue.uppercased())",
            heroText: histPending ? "…" : bigFmt(chart.rangeTok) + " tok",
            metrics: metrics,
            chart: chart,
            rangeText: chart.summary.components(separatedBy: " · ").first ?? chart.summary,
            detailText: Privacy.redact(rightParts.joined(separator: " · ")),
            models: shownModels,
            openApps: openSnap,
            statusText: Privacy.redact(statusStripText(window)),
            statusState: statusState(window),
            statusTooltip: statusTooltip(window, rates),
            spikeAlertsOn: Config.defaults.object(forKey: Config.spikeAlertsKey) == nil
                || Config.defaults.bool(forKey: Config.spikeAlertsKey),
            launchAtLogin: SMAppService.mainApp.status == .enabled,
            warningDeep: litellm.deepIssue.map { Privacy.redact($0) },
            warningBase: Config.baseURLWarning.map { Privacy.redact($0) },
            keyBudget: litellm.keyInfo.map { info in
                guard Privacy.enabled else { return info }
                var kb = info
                kb.teamId = kb.teamId.map { Privacy.label(.team, $0) }
                kb.modelSpend = Dictionary(uniqueKeysWithValues: kb.modelSpend.map { (Privacy.label(.model, $0.key), $0.value) })
                kb.modelMaxBudget = Dictionary(uniqueKeysWithValues: kb.modelMaxBudget.map { (Privacy.label(.model, $0.key), $0.value) })
                return kb
            },
            liveRPM: rates.totals.all.requests / window.span * 60,
            liveTPM: rates.totals.all.tokens / window.span * 60,
            subscriptionBudget: subSummary,
            directEstUSD: max(chart.rangeSpend, directEst),
            estSavingsUSD: estSavings)
    }

    /// The popover period's Top-Models rollup — the same (revision, period) memoization
    /// the menu used, so unchanged history is recognized without rescanning the day
    /// dict on every 1s tick.
    private var topModelsCache: (rev: Int, span: HistoryStore.Span, list: [HistoryStore.ModelTotal])?

    /// Compact period details under the chart: "$12.40 burned · 4.2k reqs · top:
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
            // Registering first lets detailText's redact swap any cached occurrence.
            parts.append("top: \(Privacy.label(.app, top.name))")
        }
        let text = parts.joined(separator: " · ")
        summaryDetailCache = (history.historyRevision, summarySpan, text)
        return text
    }

    /// Compact display name for a model: strip the common provider prefixes
    /// ("anthropic/claude-…" → "claude-…") and cap the length for the model rows.
    static func shortModelName(_ name: String) -> String {
        let prefixes = ["anthropic/", "openai/", "google/", "meta-llama/", "mistralai/",
                        "deepseek-ai/", "x-ai/", "qwen/", "moonshotai/", "bedrock/", "azure/", "amazon/"]
        let stripped = prefixes.first(where: { name.hasPrefix($0) })
            .map { String(name.dropFirst($0.count)) } ?? name
        return stripped.count > 24 ? String(stripped.prefix(23)) + "…" : stripped
    }

    /// End at the newest completed log (LiteLLM, Antigravity or any local agent
    /// source), even if the last successful poll was later.
    func windowSpan(now: Date = Date()) -> RateWindow {
        let newest = [litellm.newestCompleted(at: now), antigravity.newestCompleted(at: now),
                      localAgents.newestCompleted(at: now)]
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

    func liveRates(window: RateWindow) -> LiveRates {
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
        let la = localAgents.totals(from: window.end.addingTimeInterval(-window.span), to: window.end)
        all.add(la.all)
        groups = merged(groups, la.groups)
        groups2 = merged(groups2, la.groups2)
        var five = result.five
        five.add(antigravity.totals(from: window.end.addingTimeInterval(-300), to: window.end).all)
        five.add(localAgents.totals(from: window.end.addingTimeInterval(-300), to: window.end).all)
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

    struct OpenAppSpec {
        let bundleID: String
        let name: String
        let linked: [String]
        let mode: String
    }

    /// Known local AI apps, in dashboard order. `linked` names the TokenBurn sources
    /// whose live-window and daily-history numbers this app drives; `mode` says how its
    /// usage is tracked ("local-db": local telemetry DBs; "proxy+local": both proxy and
    /// direct/local streams; "proxy": usage only visible through the LiteLLM proxy;
    /// "cloud-only": usage never surfaces locally; "local": on-device inference).
        private static let defaultOpenAppSpecs: [OpenAppSpec] = [
        .init(bundleID: "com.google.antigravity", name: "Antigravity", linked: ["Antigravity"], mode: "local-db"),
        .init(bundleID: "com.electron.factory", name: "Factory", linked: ["Factory Droid", "Factory (Direct)"], mode: "proxy+local"),
        .init(bundleID: "com.anysphere.sand", name: "Grok Bot", linked: [], mode: "cloud-only"),
        .init(bundleID: "io.neural-forge.command-deck", name: "Vilya", linked: [], mode: "proxy"),
        .init(bundleID: "com.todesktop.230313mzl4w4u92", name: "Cursor", linked: ["Cursor"], mode: "proxy"),
        .init(bundleID: "com.openai.codex", name: "Codex", linked: ["Codex"], mode: "local-db"),
        .init(bundleID: "com.anthropic.claudefordesktop", name: "Claude", linked: ["Claude Code", "Claude"], mode: "proxy+local"),
        .init(bundleID: "com.nousresearch.hermes", name: "Hermes", linked: ["Hermes (local)"], mode: "proxy"),
        .init(bundleID: "com.google.GeminiMacOS", name: "Gemini", linked: [], mode: "cloud-only"),
        .init(bundleID: "com.ollama.ollama", name: "Ollama", linked: ["Ollama"], mode: "local"),
    ]
    private static var userAppsCache: (path: String, mtime: Date?, specs: [OpenAppSpec])?

    /// Resolves built-in watched apps merged with optional user JSON overrides at
    /// `~/Library/Application Support/TokenBurn/apps.json` or `~/.config/tokenburn/apps.json`.
    /// Entries with matching `bundleID` replace built-in entries; `"disabled": true` hides one.
    static var openAppSpecs: [OpenAppSpec] {
        let candidates = [
            Config.appSupportDir.appendingPathComponent("TokenBurn/apps.json").path,
            Config.homeDir + "/.config/tokenburn/apps.json",
        ]
        guard let path = candidates.first(where: { FileManager.default.fileExists(atPath: $0) }) else {
            return defaultOpenAppSpecs
        }
        let mtime = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
        if let c = userAppsCache, c.path == path, c.mtime == mtime { return c.specs }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return defaultOpenAppSpecs
        }
        var merged = defaultOpenAppSpecs
        for item in arr {
            guard let bid = item["bundleID"] as? String, !bid.isEmpty else { continue }
            if item["disabled"] as? Bool == true {
                merged.removeAll { $0.bundleID == bid }
                continue
            }
            guard let name = item["name"] as? String, !name.isEmpty else { continue }
            let linked = item["linked"] as? [String] ?? []
            let mode = item["mode"] as? String ?? "proxy"
            let spec = OpenAppSpec(bundleID: bid, name: name, linked: linked, mode: mode)
            if let idx = merged.firstIndex(where: { $0.bundleID == bid }) {
                merged[idx] = spec
            } else {
                merged.append(spec)
            }
        }
        userAppsCache = (path, mtime, merged)
        return merged
    }

    /// Which AI apps are open on this Mac and what each is burning. Pure reads of
    /// NSWorkspace state, the live window and the persisted day record — no
    /// subprocesses, no scanning.
    func openAppsSnapshot(window: RateWindow, rates: LiveRates) -> [[String: Any]] {
        let day = HistoryStore.dayKey.string(from: window.now)
        let rec = history.days[day]
        var linked = Set<String>()
        var out: [[String: Any]] = []
        let running = NSWorkspace.shared.runningApplications
        for spec in Self.openAppSpecs {
            let isRunning = running.contains { $0.bundleIdentifier == spec.bundleID }
            var liveTokens = 0.0, liveOut = 0.0, liveSpend = 0.0, todayTokens = 0.0, todaySpend = 0.0
            for name in spec.linked {
                if let t = rates.totals.groups[name] { liveTokens += t.tokens; liveOut += t.completion; liveSpend += t.spend }
                if let st = rec?.bySource?[name] { todayTokens += st.t; todaySpend += st.s }
            }
            out.append(["name": Privacy.label(.app, spec.name),
                        "bundleID": spec.bundleID,
                        "running": isRunning,
                        "streaming": liveTokens / window.span > 0,
                        "tokPerSec": liveOut / window.span,
                        "perHour": liveSpend / window.span * 3600,
                        "todayTokens": todayTokens,
                        "todaySpend": todaySpend,
                        "trackingMode": spec.mode,
                        "linked": spec.linked.map { Privacy.label(.app, $0) }])
            linked.formUnion(spec.linked)
        }
        // Streaming sources with no dedicated app row (local gateways, CLI clients):
        // surface them so nothing live is invisible on the dashboard.
        for (name, totals) in rates.totals.groups.sorted(by: { $0.value.tokens > $1.value.tokens }) {
            guard totals.tokens > 0, !linked.contains(name) else { continue }
            let st = rec?.bySource?[name]
            out.append(["name": Privacy.label(.app, name),
                        "running": false,
                        "streaming": true,
                        "tokPerSec": totals.completion / window.span,
                        "perHour": totals.spend / window.span * 3600,
                        "todayTokens": st?.t ?? 0,
                        "todaySpend": st?.s ?? 0,
                        "trackingMode": "proxy",
                        "linked": [Privacy.label(.app, name)]])
            linked.insert(name)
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
        localAgents.scanIfNeeded()   // same for Factory sessions / Codex / Claude Code
        refresh()
    }

    @discardableResult
    func refresh(window: RateWindow? = nil, uptime: TimeInterval = ProcessInfo.processInfo.systemUptime,
                 openingPopover: Bool = false) -> LiveRates {
        let window = window ?? windowSpan()
        let now = window.now
        let span = window.span
        let rates = liveRates(window: window)
        if !Config.isCLIMode {
            insights.observe(rates.totals.groups.mapValues { $0.completion / max(span,1) },now:now)
            insights.refresh(history:history,online:!isLocalOnlyMode,now:now)
        }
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
        let hasPolled = isLocalOnlyMode
            ? (antigravity.lastScan != nil || localAgents.lastScan != nil)
            : (litellm.lastSuccess != nil)
        let candidate: BarState
        if window.warmingUp { candidate = .waiting }
        else if offline && headlineEMA < Config.streamBarFloor { candidate = .offline }
        else if !window.hasRecentLogs { candidate = hasPolled ? .idle : .waiting }
        else if headlineEMA >= Config.streamBarFloor { candidate = .streaming }
        else if avg5 >= Config.streamBarFloor { candidate = .average }
        else { candidate = .idle }
        if candidate == barState {
            pendingState = nil
        } else if candidate == .streaming || candidate == .offline || candidate == .waiting
                    || barState == .offline || barState == .waiting || !window.hasRecentLogs {
            barState = candidate; pendingState = nil
        } else if candidate == pendingState {
            if uptime - pendingSince >= 0.9 { barState = candidate; pendingState = nil }
        } else {
            pendingState = candidate; pendingSince = uptime
        }

        // Burn-spike alert (L5): one local notification when uncached burn far exceeds
        // the trailing 5-min average, or when the live (or 5-min) burn rate reaches the
        // hourly-cost floor — a steady-state loop outlasting the rate heuristics still
        // bills money. Guards (toggle, authorization, warmup, offline), the sustain
        // state and the cool-down live in SpikeNotifier, main-thread only.
        if !openingPopover {
            notifications.spikeTick(burn: t.fresh / span,
                                    fiveBurn: five.fresh / 300,
                                    perHour: rates.perHour,
                                    fivePerHour: rates.fivePerHour,
                                    culprit: spikeCulprit(rates),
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
            if glyph == bolt { glyphAttrs[.foregroundColor] = TB.isLiteLLM ? NSColor.systemBlue : NSColor.systemOrange }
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
        let tip = "TokenBurn · LiteLLM output tok/s\(basis)\(costPart) · \(logRecency)"
        if tip != lastToolTip {
            lastToolTip = tip
            item.button?.toolTip = tip
        }
        let connection = offline && barState != .offline ? ", proxy offline" : ""
        let axVal = spoken + connection + (window.delayed ? ", \(logRecency)" : "")
        if axVal != lastAXValue {
            lastAXValue = axVal
            item.button?.setAccessibilityValue(axVal)
        }
        // While the popover is open, its content updates IN PLACE each tick: the card
        // structures are built once and re-fed (no add/remove/reorder), so the popover
        // can reflow height only when a period switch changes what is visible.
        if popoverOpen, !openingPopover {
            popoverController.content.update(popoverDisplay(rates))
        }
        return rates
    }

    // MARK: - Status + popover snapshots

    /// Shared connection-status builder. `withHost` inserts the proxy hostname into the
    /// ready line (the dashboard snapshot shows it); the popover strip keeps the
    /// hostname out of the visible text and surfaces it in the status tooltip instead.
    private func statusLine(_ window: RateWindow, withHost: Bool) -> String {
        if window.warmingUp { return "Waking up · waiting for fresh logs" }
        if isLocalOnlyMode { return "Local harnesses · Add LiteLLM in Prefs… (⌘,)" }
        let error = litellm.lastError
        if litellm.reconnecting, error?.contains("auth rejected") != true, error?.contains("permission denied") != true {
            if litellm.recoverStreak > 0 {
                return "Reconnecting · confirming recovery \(litellm.recoverStreak)/\(Config.recoverStreakNeeded)"
            }
            let host = URLComponents(string: Config.baseURL)?.host ?? Config.baseURL
            let secs = litellm.secondsToNextAttempt(at: window.now)
            if litellm.isFastPollInFlight || secs <= 0 {
                return "Reconnecting to \(Privacy.host(host))…"
            }
            return "Reconnecting to \(Privacy.host(host)) · retry in \(secs)s"
        }
        let pollAge = litellm.lastSuccess.map { max(0, Int(window.now.timeIntervalSince($0))) }
        if let error {
            return "⚠︎ \(Privacy.errorText(error))" + (pollAge.map { " · last good poll \($0)s ago" } ?? "")
        }
        if let recovered = litellm.recoveredAt, window.now.timeIntervalSince(recovered) < Config.recoveryNote {
            return "Reconnected ✓"
        }
        guard let pollAge else { return "Connecting to LiteLLM…" }
        if isOffline(at: window.now) { return "⚠︎ waiting for proxy · last good poll \(pollAge)s ago" }
        if withHost {
            let host = URLComponents(string: Config.baseURL)?.host ?? "?"
            return "LiteLLM · \(Privacy.host(host)) · polled \(pollAge)s ago"
        }
        return "LiteLLM · polled \(pollAge)s ago"
    }

    private func proxyStatus(_ window: RateWindow) -> String {
        statusLine(window, withHost: true)
    }

    /// Popover status line: connection state without the proxy hostname (that lives in
    /// the status strip's tooltip, together with the local source summary).
    func statusStripText(_ window: RateWindow) -> String {
        statusLine(window, withHost: false)
    }

    /// Status strip dot state: healthy (proxy answering or local-only mode), reconnecting
    /// (self-heal, waking or never connected), attention (error / waiting on the proxy).
    func statusState(_ window: RateWindow) -> StatusStripView.State {
        if isLocalOnlyMode { return .healthy }
        if litellm.lastError != nil { return .attention }
        if window.warmingUp || litellm.reconnecting || litellm.lastSuccess == nil { return .reconnecting }
        return .healthy
    }

    /// Full connection details for the status line's tooltip: the configured base URL
    /// plus any local (non-proxy) sources streaming in the live window.
    private func statusTooltip(_ window: RateWindow, _ rates: LiveRates) -> String {
        let localNames = Set([AntigravitySource.sourceName, LocalAgentsSource.factorySourceName,
                              LocalAgentsSource.codexSourceName, LocalAgentsSource.claudeSourceName])
        let locals = rates.totals.groups.keys.filter { localNames.contains($0) }.sorted()
        if isLocalOnlyMode {
            var text = "Local-only mode (Antigravity, Claude Code, Codex, Factory)"
            if !locals.isEmpty { text += " · streaming: " + locals.map { Privacy.label(.app, $0) }.joined(separator: ", ") }
            return text
        }
        var text = "LiteLLM · \(Privacy.redact(Config.baseURL))"
        if let err = litellm.lastError { text += " (\(Privacy.errorText(err)))" }
        if !locals.isEmpty {
            text += " · local: " + locals.map { Privacy.label(.app, $0) }.joined(separator: ", ")
        }
        return text
    }

    /// Header rate pill text: mirrors the menu-bar pill for the same window
    /// ("⚡︎ 352 tok/s · $0.16/hr", or idle/waiting/offline).
    private func ratePillText(_ rates: LiveRates) -> String {
        let window = rates.window
        let t = rates.totals.all
        let avg5 = rates.five.completion / 300
        let useFiveWindow = barState == .average
        let perHour = useFiveWindow ? rates.fivePerHour : rates.perHour
        let spendKnown = window.hasRecentLogs && !proxyBillsNothing
            && (barState == .streaming || barState == .average)
            && (useFiveWindow ? rates.five.spend > 0 : t.spend > 0)
        let cost = spendKnown ? " · \(money(perHour))/hr" : ""
        let staleMark = window.delayed ? "~" : ""
        let bolt = "\u{26A1}\u{FE0E}"
        switch barState {
        case .offline: return "⚠︎ offline"
        case .waiting: return window.warmingUp ? "waking" : "waiting"
        case .streaming: return bolt + " " + staleMark + fmt(headlineEMA) + " tok/s" + cost
        case .average: return "· " + staleMark + fmt(avg5) + " tok/s avg" + cost
        case .idle: return staleMark + "idle"
        }
    }

    /// Notification culprit: the top live-window source and model (spend first, tokens
    /// as tie-break), joined for the spike notification, e.g.
    /// "Factory Droid · claude-opus-5-5". Nil when nothing burned in the window.
    private func spikeCulprit(_ rates: LiveRates) -> String? {
        func top(_ groups: [String: Totals]) -> (String, Totals)? {
            groups
                .filter { $0.value.tokens > 0 || $0.value.spend > 0 }
                .max { ($0.value.spend, $0.value.tokens) < ($1.value.spend, $1.value.tokens) }
        }
        guard let source = top(rates.totals.groups) else { return nil }
        guard let model = top(rates.totals.groups2), model.0 != source.0 else { return source.0 }
        return "\(source.0) · \(model.0)"
    }

    // Status item: bolt run keeps the button's existing medium font; the value run is
    // semibold like the mock's 600-weight headline. No explicit ink color — runs without
    // .foregroundColor inherit the status bar's adaptive tint, so they stay readable on
    // light and dark menu bars (NSStatusBarButton's appearance does not track the bar's
    // wallpaper-driven darkening, which is exactly why dynamic label colors are unsafe here).
    private static let statusFont = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .medium)
    private static let statusFontSemibold = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .semibold)


    @objc func refreshNow() {
        popoverController.content.flashRefreshing()
        litellm.forcePoll()
        antigravity.scanIfNeeded()
        localAgents.scanIfNeeded()
        history.fetch()
        refresh()
    }

    /// "Open Dashboard…" — opens the built-in local dashboard in the default browser,
    /// starting the loopback server first if it has not bound a port yet.
    @objc func openDashboard() {
        openDashboardDetail(kind: nil, name: nil)
    }

    func openDashboardDetail(kind focusKind: String?, name focusName: String?) {
        // Hand off exclusively: from this moment a late popover-close callback must not
        // resurface the island that the dashboard is about to own.
        dashboardOpenPending = true
        closePopover()
        island.suspendForExclusiveSurface()
        // The dashboard owns the screen: the pill stands down until it closes or
        // minimizes (see syncStatusItemVisibility).
        syncStatusItemVisibility()
        let showTarget: (URL) -> Void = { [weak self] baseURL in
            guard let self else { return }
            self.dashboardOpenPending = false
            self.dashboardWindow.show(url: DashboardServer.focusURL(base: baseURL, focusKind: focusKind, focusName: focusName))
        }
        if let url = dashboard.url {
            showTarget(url)
            return
        }
        dashboard.start(onReady: { url in showTarget(url) })
        // If nothing binds within 2s, surface it instead of a silent no-op — and hand the
        // screen back to the pill/island, which the start just suspended.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.dashboard.url == nil else { return }
            let a = NSAlert()
            a.messageText = "Dashboard did not start"
            a.informativeText = "TokenBurn could not bind a local port for the dashboard."
            a.runModal()
            // The server may have bound while the alert was up (main-queue onReady runs
            // during the modal loop); never yank surfaces from under a live dashboard.
            guard self.dashboard.url == nil else { return }
            self.dashboardOpenPending = false
            self.resumeSurfacesAfterDashboardGone()
        }
    }

    /// Reconciles status-item visibility with the current exclusive owner: an on-screen
    /// dashboard window or a visible Dynamic Island hides the pill; anything else
    /// (closed/minimized dashboard, disabled island) brings it back.
    func syncStatusItemVisibility() {
        item.isVisible = !dashboardWindow.isOnScreen && !island.isVisible
    }

    /// The dashboard window went away on its own (user X, minimize, failed start): the
    /// pill returns immediately and the island — when enabled — resurfaces, since
    /// nothing else is showing.
    func resumeSurfacesAfterDashboardGone() {
        syncStatusItemVisibility()
        island.resumeFromExclusiveSurface()
    }

    /// Status-item click: toggles the popover. When opening with stale data, kicks a
    /// forced poll (plus the local scans) first, so fresh numbers land by the time the
    /// popover is readable. Staleness mirrors refresh()'s recency check — newest log
    /// row past Config.graceLag — plus a "no successful poll in a few seconds" clause
    /// for error backoff / wedged fetches. Rapid re-clicks are guarded to one forced
    /// poll per 2s; --once runs never see clicks, so QA contracts are untouched.
    @objc func togglePopover(_ sender: Any?) {
        if popoverController.isOpen || popoverOpen {
            closePopover()
            return
        }
        let now = Date()
        let lag = windowSpan(now: now).logAge ?? .infinity
        let lastPoll = litellm.lastSuccess.map { now.timeIntervalSince($0) } ?? 999
        if lag > Config.graceLag || lastPoll > 3, now.timeIntervalSince(lastClickPoll) > 2 {
            lastClickPoll = now
            litellm.forcePoll()
            antigravity.scanIfNeeded()
            localAgents.scanIfNeeded()
        }
        openPopover()
    }

    /// Open the popover, building and feeding the display snapshot first (headless-safe:
    /// even when there is no status-bar window to anchor to, the content is live).
    func openPopover(_ rates: LiveRates? = nil) {
        // Mutual exclusivity: never let NSApp.activate resurface a previously open Dashboard
        // or show the popover while the Dynamic Island is active. The island's enabled
        // preference is preserved; it resurfaces when the popover closes (handleClosed).
        dashboardWindow.close()
        island.suspendForExclusiveSurface()
        let current = rates ?? refresh(openingPopover: true)
        popoverController.content.update(popoverDisplay(current))
        popoverController.show(from: item.button)
        if popoverController.isOpen {
            popoverOpen = true
        } else {
            // Nothing was anchored (headless-safe path) — hand the screen straight back.
            island.resumeFromExclusiveSurface()
        }
    }

    func closePopover() {
        popoverController.close()   // state cleanup + monitor teardown live in the controller
    }

    /// One-click paste-ready snapshot of the on-screen numbers.
    @objc func copySummary() {
        popoverController.content.flashCopied()
        let rates = liveRates(window: windowSpan())
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(rates.summary, forType: .string)
    }

    /// Preferences are edited by PrefsEditor (reached from the popover's "Prefs…"
    /// button, which targets editConfig): staged values, live validation, env-file
    /// picker, and a Test Connection probe. Nothing applies until Save. The editor is
    /// retained by the AppDelegate while its window is open and non-modal, so it stays
    /// live after the popover that opened it is dismissed.
    func setUIMode(_ mode: String) {
        if mode == "browser" {
            if let url = dashboard.url { NSWorkspace.shared.open(url) }
            return
        }
        let on = (mode == "island")
        Config.defaults.set(on, forKey: Config.notchKey)
        dashboardWindow.close()
        closePopover()
        island.sync()
        syncStatusItemVisibility()
        popoverController.content.islandButton?.layer?.borderColor = (on ? TB.accentBorder : TB.line).cgColor
    }

    @objc func toggleNotchIsland() {
        let on = !Config.defaults.bool(forKey: Config.notchKey)
        Config.defaults.set(on, forKey: Config.notchKey)
        if on {
            dashboardWindow.close()
            closePopover()
        }
        island.sync()
        syncStatusItemVisibility()
        popoverController.content.islandButton?.layer?.borderColor = (on ? TB.accentBorder : TB.line).cgColor
    }

    @objc func editConfig() {
        openPreferences(initialTab: 0)
    }

    func openPreferences(initialTab: Int = 0) {
        popoverController.closeImmediately()
        island.collapse()
        if let existing = prefsEditor {
            existing.selectTab(initialTab)
            existing.bringToFront()
            return
        }
        let prevBase = Config.baseURL
        let prevEnv = Config.envFile
        let prevScope = Config.ProxyScope.stored
        let editor = PrefsEditor()
        editor.meteredSpendProvider = { [weak self] in
            self?.history.currentCalendarMonthSpend().apiSpend ?? 0
        }
        editor.onApply = { [weak self] in
            guard let self else { return }
            let newTheme = TBTheme.stored
            let themeChanged = (newTheme != TB.theme)
            TB.theme = newTheme
            self.lastStatusTitle = ""   // force status-bar bolt color to refresh on next tick
            self.popoverController.rebuildContent()
            self.island.sync()
            if themeChanged { self.dashboardWindow.reloadIfOpen() }
            if Config.baseURL != prevBase || Config.envFile != prevEnv || Config.ProxyScope.stored != prevScope {
                Config.resetResolvedIdentity()
                self.litellm.resetForConfigChange()
                self.history.resetCacheForScopeChange()
            }
            _ = self.refresh()
            self.popoverController.content.update(self.popoverDisplay(self.liveRates(window: self.windowSpan())))
            if themeChanged && !Config.defaults.bool(forKey: Config.notchKey) {
                DispatchQueue.main.async { [weak self] in
                    guard let self, !self.popoverController.isOpen else { return }
                    self.togglePopover(nil)
                }
            }
            self.litellm.forcePoll()
            self.history.fetchIfNeeded()
        }
        editor.onClose = { [weak self] in self?.prefsEditor = nil }
        editor.onLaunchAtLogin = { [weak self] on in self?.setLaunchAtLogin(on) }
        editor.onOpenNotifications = { [weak self] in self?.openNotificationSettings() }
        editor.onRevealHistory = { [weak self] in self?.openHistoryFile() }
        prefsEditor = editor
        editor.run(initialTab: initialTab)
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

    /// Prefs → "Launch at login": registers / unregisters the login item (idempotent).
    func setLaunchAtLogin(_ on: Bool) {
        do {
            if on, SMAppService.mainApp.status != .enabled {
                try SMAppService.mainApp.register()
            } else if !on, SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            let a = NSAlert()
            a.messageText = "Could not change Launch at Login"
            a.informativeText = error.localizedDescription
            a.runModal()
        }
    }

    /// Notification click (default action): activate the app, then open the popover.
    func showPopoverFromNotification() {
        NSApp.activate(ignoringOtherApps: true)
        openPopover()
    }
}

// MARK: - Shared Local Icon Library & Safe Custom Importer

extension Notification.Name {
    static let tokenBurnIconsDidChange = Notification.Name("TokenBurnIconsDidChange")
    static let tokenBurnSubscriptionsDidChange = Notification.Name("TokenBurnSubscriptionsDidChange")
}

// MARK: - Optional Subscriptions & Monthly Budget Ledger

final class SubscriptionLedger {
    static let shared = SubscriptionLedger()

    struct TierPreset: Equatable {
        let label: String
        let monthlyUSD: Double
    }

    struct CatalogApp {
        let id: String
        let displayName: String
        let iconID: String
        let bundleIDs: [String]
        let localPaths: [String]
        let presets: [TierPreset]
    }

    struct Entry: Equatable {
        var id: String
        var name: String
        var tierLabel: String
        var monthlyUSD: Double
        var isCustomApp: Bool
    }

    struct ConfigState: Equatable {
        var enabled: Bool = false
        var monthlyCapUSD: Double? = nil
        var entries: [Entry] = []
    }

    static let catalogApps: [CatalogApp] = [
        CatalogApp(id: "claude", displayName: "Claude / Claude Code", iconID: "claude",
                   bundleIDs: ["com.anthropic.claudefordesktop"], localPaths: ["/.claude"],
                   presets: [
                       TierPreset(label: "Off / Work-paid ($0)", monthlyUSD: 0),
                       TierPreset(label: "Pro ($20)", monthlyUSD: 20),
                       TierPreset(label: "Team ($30)", monthlyUSD: 30),
                       TierPreset(label: "Max 5× ($100)", monthlyUSD: 100),
                       TierPreset(label: "Max 20× ($200)", monthlyUSD: 200),
                   ]),
        CatalogApp(id: "codex", displayName: "ChatGPT / Codex", iconID: "codex",
                   bundleIDs: ["com.openai.codex", "com.openai.chat"], localPaths: ["/.codex"],
                   presets: [
                       TierPreset(label: "Off / Work-paid ($0)", monthlyUSD: 0),
                       TierPreset(label: "Plus ($20)", monthlyUSD: 20),
                       TierPreset(label: "Team ($30)", monthlyUSD: 30),
                       TierPreset(label: "Pro ($200)", monthlyUSD: 200),
                   ]),
        CatalogApp(id: "antigravity", displayName: "Google AI / Antigravity", iconID: "antigravity",
                   bundleIDs: ["com.google.antigravity", "com.google.GeminiMacOS"], localPaths: ["/.gemini/antigravity"],
                   presets: [
                       TierPreset(label: "Off / Work-paid ($0)", monthlyUSD: 0),
                       TierPreset(label: "AI Pro ($20)", monthlyUSD: 20),
                       TierPreset(label: "AI Ultra ($250)", monthlyUSD: 250),
                   ]),
        CatalogApp(id: "cursor", displayName: "Cursor", iconID: "cursor",
                   bundleIDs: ["com.todesktop.230313mzl4w4u92"], localPaths: ["/.cursor"],
                   presets: [
                       TierPreset(label: "Off / Work-paid ($0)", monthlyUSD: 0),
                       TierPreset(label: "Pro ($20)", monthlyUSD: 20),
                       TierPreset(label: "Business ($40)", monthlyUSD: 40),
                       TierPreset(label: "Ultra ($200)", monthlyUSD: 200),
                   ]),
        CatalogApp(id: "factory", displayName: "Factory", iconID: "factory",
                   bundleIDs: ["com.electron.factory"], localPaths: ["/.factory"],
                   presets: [
                       TierPreset(label: "Off / BYOK ($0)", monthlyUSD: 0),
                       TierPreset(label: "Pro ($20)", monthlyUSD: 20),
                       TierPreset(label: "Max ($200)", monthlyUSD: 200),
                   ]),
        CatalogApp(id: "grokbot", displayName: "SuperGrok / Grok Bot", iconID: "grokbot",
                   bundleIDs: ["com.anysphere.sand"], localPaths: [],
                   presets: [
                       TierPreset(label: "Off / Work-paid ($0)", monthlyUSD: 0),
                       TierPreset(label: "SuperGrok ($30)", monthlyUSD: 30),
                       TierPreset(label: "SuperGrok Heavy ($300)", monthlyUSD: 300),
                   ]),
        CatalogApp(id: "github-copilot", displayName: "GitHub Copilot", iconID: "github-copilot",
                   bundleIDs: [], localPaths: ["/.config/github-copilot"],
                   presets: [
                       TierPreset(label: "Off / Work-paid ($0)", monthlyUSD: 0),
                       TierPreset(label: "Pro ($10)", monthlyUSD: 10),
                       TierPreset(label: "Pro+ ($39)", monthlyUSD: 39),
                   ]),
        CatalogApp(id: "windsurf", displayName: "Windsurf", iconID: "windsurf",
                   bundleIDs: ["com.exafunction.windsurf", "com.codeium.windsurf"], localPaths: ["/.codeium/windsurf"],
                   presets: [
                       TierPreset(label: "Off / Work-paid ($0)", monthlyUSD: 0),
                       TierPreset(label: "Pro ($15)", monthlyUSD: 15),
                       TierPreset(label: "Teams ($30)", monthlyUSD: 30),
                   ]),
        CatalogApp(id: "perplexity", displayName: "Perplexity", iconID: "perplexity",
                   bundleIDs: ["ai.perplexity.mac"], localPaths: [],
                   presets: [
                       TierPreset(label: "Off ($0)", monthlyUSD: 0),
                       TierPreset(label: "Pro ($20)", monthlyUSD: 20),
                       TierPreset(label: "Max ($200)", monthlyUSD: 200),
                   ]),
    ]

    private let lock = NSLock()
    private var loadedSupportPath = ""
    private var loadedHomePath = ""
    private var _state = ConfigState()
    private var detectionCache: [String: Bool] = [:]

    private init() {
        lock.lock()
        ensureLoadedLocked()
        lock.unlock()
    }

    static var supportDirURL: URL {
        Config.appSupportDir.appendingPathComponent("TokenBurn", isDirectory: true)
    }

    static var fileURL: URL {
        supportDirURL.appendingPathComponent("subscriptions.json", isDirectory: false)
    }

    var state: ConfigState {
        lock.lock()
        defer { lock.unlock() }
        ensureLoadedLocked()
        return _state
    }

    var activeMonthlySubscriptionsUSD: Double {
        lock.lock()
        defer { lock.unlock() }
        ensureLoadedLocked()
        guard _state.enabled else { return 0 }
        let sum = _state.entries.reduce(0.0) { $0 + max(0, $1.monthlyUSD) }
        return min(100_000, max(0, sum))
    }

    var hasActiveDisplay: Bool {
        lock.lock()
        defer { lock.unlock() }
        ensureLoadedLocked()
        guard _state.enabled else { return false }
        let subs = _state.entries.reduce(0.0) { $0 + max(0, $1.monthlyUSD) }
        return subs > 0 || (_state.monthlyCapUSD ?? 0) > 0
    }

    func activeEntries() -> [Entry] {
        lock.lock()
        defer { lock.unlock() }
        ensureLoadedLocked()
        guard _state.enabled else { return [] }
        return _state.entries.filter { $0.monthlyUSD > 0 }
    }

    func entry(forCatalogID id: String) -> Entry? {
        lock.lock()
        defer { lock.unlock() }
        ensureLoadedLocked()
        return _state.entries.first { $0.id == id }
    }

    func isDetectedOnMac(_ app: CatalogApp) -> Bool {
        lock.lock()
        ensureLoadedLocked()
        if let hit = detectionCache[app.id] {
            lock.unlock()
            return hit
        }
        lock.unlock()

        var detected = false
        let fm = FileManager.default
        let home = Config.homeDir
        for rel in app.localPaths {
            if fm.fileExists(atPath: home + rel) {
                detected = true
                break
            }
        }
        if !detected && ProcessInfo.processInfo.environment["TOKENBURN_DISABLE_WORKSPACE_ICONS"] != "1" {
            for bid in app.bundleIDs {
                if NSWorkspace.shared.urlForApplication(withBundleIdentifier: bid) != nil {
                    detected = true
                    break
                }
            }
        }

        lock.lock()
        detectionCache[app.id] = detected
        lock.unlock()
        return detected
    }

    func setEnabled(_ on: Bool) {
        lock.lock()
        ensureLoadedLocked()
        guard _state.enabled != on else { lock.unlock(); return }
        _state.enabled = on
        try? persistLocked()
        lock.unlock()
        postDidChange()
    }

    func setMonthlyCap(_ cap: Double?) {
        let clean: Double?
        if let c = cap, c.isFinite, c > 0 {
            clean = min(100_000, c)
        } else {
            clean = nil
        }
        lock.lock()
        ensureLoadedLocked()
        _state.monthlyCapUSD = clean
        try? persistLocked()
        lock.unlock()
        postDidChange()
    }

    func setCatalogSubscription(id: String, tierLabel: String, monthlyUSD: Double) {
        guard let cat = Self.catalogApps.first(where: { $0.id == id }) else { return }
        let clamped = monthlyUSD.isFinite ? min(100_000, max(0, monthlyUSD)) : 0
        lock.lock()
        ensureLoadedLocked()
        if clamped <= 0 {
            _state.entries.removeAll { $0.id == id }
        } else if let idx = _state.entries.firstIndex(where: { $0.id == id }) {
            _state.entries[idx] = Entry(id: id, name: cat.displayName, tierLabel: tierLabel, monthlyUSD: clamped, isCustomApp: false)
        } else {
            _state.entries.append(Entry(id: id, name: cat.displayName, tierLabel: tierLabel, monthlyUSD: clamped, isCustomApp: false))
        }
        try? persistLocked()
        lock.unlock()
        postDidChange()
    }

    @discardableResult
    func addCustomSubscription(name: String, monthlyUSD: Double) -> Entry? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, monthlyUSD.isFinite, monthlyUSD > 0 else { return nil }
        let clamped = min(100_000, monthlyUSD)
        let slug = IconImporter.sanitizeSlug(trimmed)
        let uid = UUID().uuidString.prefix(8).lowercased()
        let id = "custom-\(slug)-\(uid)"
        let entry = Entry(id: id, name: trimmed, tierLabel: "Custom", monthlyUSD: clamped, isCustomApp: true)
        lock.lock()
        ensureLoadedLocked()
        _state.entries.append(entry)
        try? persistLocked()
        lock.unlock()
        postDidChange()
        return entry
    }

    func updateCustomSubscription(id: String, monthlyUSD: Double) {
        guard monthlyUSD.isFinite, monthlyUSD > 0 else { return }
        let clamped = min(100_000, monthlyUSD)
        lock.lock()
        ensureLoadedLocked()
        if let idx = _state.entries.firstIndex(where: { $0.id == id }) {
            _state.entries[idx].monthlyUSD = clamped
        }
        try? persistLocked()
        lock.unlock()
        postDidChange()
    }

    func removeCustomSubscription(id: String) {
        lock.lock()
        ensureLoadedLocked()
        _state.entries.removeAll { $0.id == id }
        try? persistLocked()
        lock.unlock()
        postDidChange()
    }

    func resetAll() {
        lock.lock()
        ensureLoadedLocked()
        _state = ConfigState()
        try? persistLocked()
        lock.unlock()
        postDidChange()
    }

    func reload() {
        lock.lock()
        loadedSupportPath = ""
        loadedHomePath = ""
        detectionCache.removeAll()
        ensureLoadedLocked()
        lock.unlock()
        postDidChange()
    }

    private func ensureLoadedLocked() {
        let curSupport = Self.supportDirURL.path
        let curHome = Config.homeDir
        if curHome != loadedHomePath {
            detectionCache.removeAll()
            loadedHomePath = curHome
        }
        if curSupport != loadedSupportPath {
            loadLocked()
            loadedSupportPath = curSupport
        }
    }

    private func loadLocked() {
        _state = ConfigState()
        guard let data = try? Data(contentsOf: Self.fileURL),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        _state.enabled = root["enabled"] as? Bool ?? false
        if let cap = root["monthlyCapUSD"] as? Double, cap.isFinite, cap > 0 {
            _state.monthlyCapUSD = min(100_000, cap)
        }
        if let arr = root["entries"] as? [[String: Any]] {
            for item in arr {
                guard let id = item["id"] as? String, !id.isEmpty,
                      let name = item["name"] as? String, !name.isEmpty,
                      let usd = item["monthlyUSD"] as? Double, usd.isFinite, usd > 0 else { continue }
                let tier = item["tierLabel"] as? String ?? "Custom"
                let isCustom = item["isCustomApp"] as? Bool ?? false
                _state.entries.append(Entry(id: id, name: name, tierLabel: tier,
                                            monthlyUSD: min(100_000, usd), isCustomApp: isCustom))
            }
        }
    }

    private func persistLocked() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: Self.supportDirURL, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        var payload: [String: Any] = [
            "version": 1,
            "enabled": _state.enabled,
            "entries": _state.entries.map { e -> [String: Any] in
                ["id": e.id, "name": e.name, "tierLabel": e.tierLabel,
                 "monthlyUSD": e.monthlyUSD, "isCustomApp": e.isCustomApp]
            }
        ]
        if let cap = _state.monthlyCapUSD, cap > 0 {
            payload["monthlyCapUSD"] = cap
        }
        let jsonData = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
        try jsonData.write(to: Self.fileURL, options: [.atomic])
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Self.fileURL.path)
    }

    private func postDidChange() {
        let fire = { NotificationCenter.default.post(name: .tokenBurnSubscriptionsDidChange, object: self) }
        if Thread.isMainThread { fire() } else { DispatchQueue.main.async(execute: fire) }
    }
}

enum IconResolutionSource: String, Equatable {
    case userCustomImage = "User Image"
    case userLibraryPin = "Pinned Library"
    case userInstalledApp = "Pinned App"
    case bundledAsset = "Bundled Library"
    case installedApp = "Installed macOS App"
    case providerFamily = "Model Family"
    case categorySymbol = "Category Symbol"
    case monogram = "Monogram"
}

enum IconImportError: LocalizedError, Equatable {
    case missingOrNotRegularFile
    case emptyFile
    case fileTooLarge(Int)
    case unsupportedFormat(String)
    case unsafeSVG(String)
    case invalidDimensions(Int, Int)
    case decodeFailed(String)
    case writeFailed(String)

    var errorDescription: String? {
        switch self {
        case .missingOrNotRegularFile:
            return "Selected item is missing or is not a regular image file."
        case .emptyFile:
            return "Image file is empty."
        case .fileTooLarge(let bytes):
            return "Image file exceeds the 8 MB limit (\(bytes / 1024) KB)."
        case .unsupportedFormat(let detail):
            return "Unsupported image format (\(detail)). Choose PNG, JPEG, ICNS, WebP, or a safe local SVG."
        case .unsafeSVG(let reason):
            return "Rejected SVG for safety: \(reason)."
        case .invalidDimensions(let w, let h):
            return "Image dimensions \(w)×\(h) are outside the allowed 8×8 to 4096×4096 range."
        case .decodeFailed(let detail):
            return "Could not decode image data (\(detail))."
        case .writeFailed(let detail):
            return "Could not save normalized icon (\(detail))."
        }
    }
}

enum IconImporter {
    static let maxRasterBytes = 8 * 1024 * 1024
    static let maxSVGBytes = 512 * 1024
    static let minDimension = 8
    static let maxDimension = 4096
    static let maxPixels = 16_777_216
    static let normalizedSize = 128

    /// Validates, safely decodes without scripts or network access, normalizes to a
    /// 128×128 transparent square sRGB PNG with aspect-fit padding, and writes atomically
    /// to `destDir` under a stable generated filename (`custom-<slug>-<sha12>.png`).
    /// Never modifies or overwrites the source file.
    static func importAndNormalize(from sourceURL: URL, targetSlug: String, into destDir: URL) throws -> (filename: String, pngData: Data, image: NSImage) {
        let values = try? sourceURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values?.isRegularFile == true else {
            throw IconImportError.missingOrNotRegularFile
        }
        if let fsz = values?.fileSize {
            if fsz == 0 { throw IconImportError.emptyFile }
            if fsz > maxRasterBytes { throw IconImportError.fileTooLarge(fsz) }
        }
        let rawData: Data
        do {
            rawData = try Data(contentsOf: sourceURL, options: [.mappedIfSafe])
        } catch {
            throw IconImportError.missingOrNotRegularFile
        }
        guard !rawData.isEmpty else { throw IconImportError.emptyFile }
        guard rawData.count <= maxRasterBytes else { throw IconImportError.fileTooLarge(rawData.count) }

        let ext = sourceURL.pathExtension.lowercased()
        let cgImage = try decodeBoundedImage(data: rawData, ext: ext)
        let pngData = try renderNormalizedSRGBPNG(from: cgImage, paddingInset: 8)
        guard let nsImg = NSImage(data: pngData) else {
            throw IconImportError.decodeFailed("normalized PNG verification failed")
        }
        nsImg.size = NSSize(width: normalizedSize, height: normalizedSize)

        let slug = sanitizeSlug(targetSlug)
        let digest = SHA256.hash(data: pngData).compactMap { String(format: "%02x", $0) }.joined()
        let sha12 = String(digest.prefix(12))
        let filename = "custom-\(slug)-\(sha12).png"

        let fm = FileManager.default
        do {
            try fm.createDirectory(at: destDir, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            let outURL = destDir.appendingPathComponent(filename, isDirectory: false)
            try pngData.write(to: outURL, options: [.atomic])
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: outURL.path)
        } catch {
            throw IconImportError.writeFailed(error.localizedDescription)
        }
        return (filename, pngData, nsImg)
    }

    static func sanitizeSlug(_ raw: String) -> String {
        var chars: [Character] = []
        var lastDash = true
        for ch in raw.lowercased() {
            if ch.isASCII && (ch.isLetter || ch.isNumber) {
                chars.append(ch)
                lastDash = false
            } else if !lastDash {
                chars.append("-")
                lastDash = true
            }
            if chars.count >= 40 { break }
        }
        while chars.last == "-" { chars.removeLast() }
        return chars.isEmpty ? "app" : String(chars)
    }

    static func renderNormalizedSRGBPNG(from cg: CGImage, paddingInset: CGFloat = 8) throws -> Data {
        let N = normalizedSize
        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: N, height: N,
                                  bitsPerComponent: 8, bytesPerRow: 0, space: srgb,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw IconImportError.decodeFailed("sRGB context unavailable")
        }
        ctx.interpolationQuality = .high
        let box = CGFloat(N) - 2 * paddingInset
        let sw = CGFloat(cg.width), sh = CGFloat(cg.height)
        let scale = min(box / max(sw, 1), box / max(sh, 1))
        let dw = sw * scale, dh = sh * scale
        let dst = CGRect(x: (CGFloat(N) - dw) / 2, y: (CGFloat(N) - dh) / 2, width: dw, height: dh)
        ctx.draw(cg, in: dst)
        guard let outCG = ctx.makeImage() else {
            throw IconImportError.decodeFailed("context makeImage failed")
        }
        let rep = NSBitmapImageRep(cgImage: outCG)
        rep.size = NSSize(width: N, height: N)
        guard let png = rep.representation(using: .png, properties: [:]) else {
            throw IconImportError.decodeFailed("PNG encoding failed")
        }
        return png
    }

    static func normalizeNSImageToSRGBPNG(_ img: NSImage, paddingInset: CGFloat = 6) -> (Data, NSImage)? {
        let N = normalizedSize
        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: N, height: N,
                                  bitsPerComponent: 8, bytesPerRow: 0, space: srgb,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return nil
        }
        ctx.interpolationQuality = .high
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        let box = CGFloat(N) - 2 * paddingInset
        let sz = img.size.width > 0 && img.size.height > 0 ? img.size : NSSize(width: box, height: box)
        let scale = min(box / sz.width, box / sz.height)
        let dw = sz.width * scale, dh = sz.height * scale
        img.draw(in: NSRect(x: (CGFloat(N) - dw) / 2, y: (CGFloat(N) - dh) / 2, width: dw, height: dh),
                 from: .zero, operation: .sourceOver, fraction: 1.0)
        NSGraphicsContext.restoreGraphicsState()
        guard let outCG = ctx.makeImage() else { return nil }
        let rep = NSBitmapImageRep(cgImage: outCG)
        rep.size = NSSize(width: N, height: N)
        guard let png = rep.representation(using: .png, properties: [:]),
              let outImg = NSImage(data: png) else { return nil }
        outImg.size = NSSize(width: N, height: N)
        return (png, outImg)
    }

    private enum DetectedKind { case png, jpeg, icns, webp, svg }

    private static func detectFormat(data: Data, ext: String) throws -> DetectedKind {
        let bytes = [UInt8](data.prefix(64))
        if bytes.count >= 8 && Array(bytes.prefix(8)) == [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] {
            return .png
        }
        if bytes.count >= 3 && bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF {
            return .jpeg
        }
        if bytes.count >= 4 && Array(bytes.prefix(4)) == [0x69, 0x63, 0x6E, 0x73] {
            return .icns
        }
        if bytes.count >= 12 && Array(bytes[0..<4]) == [0x52, 0x49, 0x46, 0x46]
            && Array(bytes[8..<12]) == [0x57, 0x45, 0x42, 0x50] {
            return .webp
        }
        // Check if text XML/SVG
        let head = String(data: data.prefix(1024), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        if ext == "svg" || head.hasPrefix("<svg") || (head.hasPrefix("<?xml") && head.contains("<svg")) {
            return .svg
        }
        throw IconImportError.unsupportedFormat(ext.isEmpty ? "unknown header" : ".\(ext)")
    }

    private static func decodeBoundedImage(data: Data, ext: String) throws -> CGImage {
        let kind = try detectFormat(data: data, ext: ext)
        if kind == .svg {
            return try decodeSafeLocalSVG(data: data)
        }
        let opts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let src = CGImageSourceCreateWithData(data as CFData, opts as CFDictionary) else {
            throw IconImportError.decodeFailed("ImageIO could not open header")
        }
        if let uti = CGImageSourceGetType(src) as String? {
            let allowedUTIs: Set<String> = [
                UTType.png.identifier,
                UTType.jpeg.identifier,
                UTType.icns.identifier,
                UTType.webP.identifier,
                "org.webmproject.webp",
                "public.webp"
            ]
            if !allowedUTIs.contains(uti) {
                throw IconImportError.unsupportedFormat(uti)
            }
        }
        let count = CGImageSourceGetCount(src)
        guard count > 0 else {
            throw IconImportError.decodeFailed("no image frames present")
        }

        // Pick best bounded representation (for multi-rep .icns, prefer largest <= 1024 within bounds).
        var chosenIdx: Int?
        var chosenArea = -1
        var sawOutOfRange: (Int, Int)?
        for i in 0..<count {
            guard let props = CGImageSourceCopyPropertiesAtIndex(src, i, nil) as? [CFString: Any],
                  let w = props[kCGImagePropertyPixelWidth] as? Int,
                  let h = props[kCGImagePropertyPixelHeight] as? Int else { continue }
            if w < minDimension || h < minDimension || w > maxDimension || h > maxDimension || w * h > maxPixels {
                sawOutOfRange = (w, h)
                continue
            }
            let area = w * h
            // Prefer crisp icon sizes up to 1024x1024 for ICNS, or largest valid frame
            if chosenIdx == nil || (w <= 1024 && h <= 1024 && area > chosenArea) || (chosenArea > 1024 * 1024 && area < chosenArea) {
                chosenIdx = i
                chosenArea = area
            }
        }
        guard let idx = chosenIdx else {
            if let bad = sawOutOfRange {
                throw IconImportError.invalidDimensions(bad.0, bad.1)
            }
            throw IconImportError.decodeFailed("missing pixel dimensions")
        }
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 512,
            kCGImageSourceShouldCacheImmediately: true
        ]
        if let thumb = CGImageSourceCreateThumbnailAtIndex(src, idx, thumbOpts as CFDictionary) {
            return thumb
        }
        if let cg = CGImageSourceCreateImageAtIndex(src, idx, nil) {
            return cg
        }
        throw IconImportError.decodeFailed("corrupt pixel stream")
    }

    /// Strict offline SVG validator and CoreGraphics vector rasterizer.
    /// Rejects DTD/XXE entities, scripts, event attributes, foreignObject, external URLs,
    /// CSS @import, and unbounded viewBox/dimensions. Never invokes WebKit or network I/O.
    private static func decodeSafeLocalSVG(data: Data) throws -> CGImage {
        if data.count > maxSVGBytes {
            throw IconImportError.fileTooLarge(data.count)
        }
        guard !data.contains(0), let rawText = String(data: data, encoding: .utf8) else {
            throw IconImportError.unsafeSVG("invalid UTF-8 encoding")
        }
        let lower = rawText.lowercased()
        guard lower.contains("<svg") && lower.contains("</svg>") else {
            throw IconImportError.unsafeSVG("missing <svg> root element")
        }
        // Reject DTDs, entity expansion, scripts, active tags, and external references.
        let forbiddenSubstrings: [(token: String, reason: String)] = [
            ("<!doctype", "DOCTYPE declarations are not allowed"),
            ("<!entity", "XML entity declarations are not allowed"),
            ("<script", "script elements are not allowed"),
            ("javascript:", "javascript: URIs are not allowed"),
            ("vbscript:", "vbscript: URIs are not allowed"),
            ("data:text/html", "HTML data URIs are not allowed"),
            ("data:image/svg", "nested SVG data URIs are not allowed"),
            ("<foreignobject", "foreignObject elements are not allowed"),
            ("<iframe", "iframe elements are not allowed"),
            ("<embed", "embed elements are not allowed"),
            ("<object", "object elements are not allowed"),
            ("<audio", "audio elements are not allowed"),
            ("<video", "video elements are not allowed"),
            ("<link", "external link elements are not allowed"),
            ("@import", "CSS @import rules are not allowed"),
            ("http://", "external HTTP URLs are not allowed"),
            ("https://", "external HTTPS URLs are not allowed"),
            ("ftp://", "external FTP URLs are not allowed"),
            ("file://", "local file:// URIs are not allowed"),
        ]
        // Strip standard xmlns="http://www.w3.org/..." namespace declarations before checking URLs
        let withoutStandardXMLNS = lower
            .replacingOccurrences(of: "http://www.w3.org/2000/svg", with: "")
            .replacingOccurrences(of: "https://www.w3.org/2000/svg", with: "")
            .replacingOccurrences(of: "http://www.w3.org/1999/xlink", with: "")
            .replacingOccurrences(of: "https://www.w3.org/1999/xlink", with: "")
            .replacingOccurrences(of: "http://purl.org/dc/elements/1.1/", with: "")
            .replacingOccurrences(of: "http://creativecommons.org/ns#", with: "")
            .replacingOccurrences(of: "http://www.w3.org/1999/02/22-rdf-syntax-ns#", with: "")
        for rule in forbiddenSubstrings {
            if withoutStandardXMLNS.contains(rule.token) {
                throw IconImportError.unsafeSVG(rule.reason)
            }
        }
        // Reject protocol-relative URLs (e.g. href="//evil.com" or url(//evil.com))
        if withoutStandardXMLNS.range(of: #"(?:href|src|url\s*\()\s*['"]?//"#, options: .regularExpression) != nil {
            throw IconImportError.unsafeSVG("protocol-relative external URLs are not allowed")
        }
        // Reject any inline event handler attributes (onload=, onerror=, onclick=, onbegin=, etc.)
        if withoutStandardXMLNS.range(of: #"[\s<]on[a-z]+\s*="#, options: .regularExpression) != nil {
            throw IconImportError.unsafeSVG("event handler attributes are not allowed")
        }
        // Reject encoded script/entity smuggling inside attributes (&#x...; / &#...;)
        if withoutStandardXMLNS.range(of: #"&#x?[0-9a-f]+;"#, options: .regularExpression) != nil {
            throw IconImportError.unsafeSVG("numeric character entities in SVG are not allowed")
        }
        // Validate explicit root <svg> width / height / viewBox bounds if specified
        if let svgTagRange = withoutStandardXMLNS.range(of: #"<svg\b[^>]*>"#, options: .regularExpression) {
            let tag = String(withoutStandardXMLNS[svgTagRange])
            for attrName in ["width", "height"] {
                if let r = tag.range(of: "\\b\(attrName)\\s*=\\s*['\"]([^'\"]+)['\"]", options: .regularExpression) {
                    let kv = String(tag[r])
                    if !kv.contains("%"),
                       let numR = kv.range(of: #"[0-9]+(?:\.[0-9]+)?"#, options: .regularExpression),
                       let val = Double(kv[numR]) {
                        if val < 1 || val > Double(maxDimension) {
                            throw IconImportError.invalidDimensions(Int(val), Int(val))
                        }
                    }
                }
            }
            if let vbR = tag.range(of: #"viewbox\s*=\s*['"]([^'"]+)['"]"#, options: .regularExpression) {
                let vbStr = String(tag[vbR])
                if let q1 = vbStr.firstIndex(where: { $0 == "'" || $0 == "\"" }),
                   let q2 = vbStr.lastIndex(where: { $0 == "'" || $0 == "\"" }), q1 < q2 {
                    let inner = vbStr[vbStr.index(after: q1)..<q2]
                    let nums = inner.split(whereSeparator: { $0 == " " || $0 == "," || $0 == "\t" }).compactMap { Double($0) }
                    if nums.count == 4 {
                        let vw = nums[2], vh = nums[3]
                        if vw <= 0 || vh <= 0 || vw > Double(maxDimension) || vh > Double(maxDimension) {
                            throw IconImportError.invalidDimensions(Int(vw), Int(vh))
                        }
                    }
                }
            }
        }

        // Offline CoreGraphics / AppKit NSImage rasterization (no WebKit, no JS, no network)
        guard let img = NSImage(data: data), img.isValid,
              img.size.width > 0, img.size.height > 0 else {
            throw IconImportError.decodeFailed("SVG vector decode failed")
        }
        let targetSide = 256
        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: targetSide, height: targetSide,
                                  bitsPerComponent: 8, bytesPerRow: 0, space: srgb,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw IconImportError.decodeFailed("SVG raster context failed")
        }
        ctx.interpolationQuality = .high
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        let sw = img.size.width, sh = img.size.height
        let scale = min(CGFloat(targetSide) / sw, CGFloat(targetSide) / sh)
        let dw = sw * scale, dh = sh * scale
        img.draw(in: NSRect(x: (CGFloat(targetSide) - dw) / 2, y: (CGFloat(targetSide) - dh) / 2, width: dw, height: dh),
                 from: .zero, operation: .sourceOver, fraction: 1.0)
        NSGraphicsContext.restoreGraphicsState()
        guard let cg = ctx.makeImage() else {
            throw IconImportError.decodeFailed("SVG raster image empty")
        }
        return cg
    }
}

final class AppIconLibrary {
    static let shared = AppIconLibrary()

    struct Provenance: Equatable {
        let source: String
        let upstream: String
        let license: String
    }

    struct ManifestEntry: Equatable {
        let id: String
        let displayName: String
        let category: String
        let bundleIDs: [String]
        let aliases: [String]
        let modelPrefixes: [String]
        let asset: String?
        let provenance: Provenance
    }

    struct CategorySpec: Equatable {
        let id: String
        let displayName: String
        let asset: String
        let provenance: Provenance
    }

    enum OverrideMode: String {
        case custom
        case library
        case installed
    }

    struct UserOverride: Equatable {
        let mode: OverrideMode
        let value: String
        let updatedAt: Int
    }

    struct ResolvedIcon {
        let image: NSImage?
        let pngData: Data?
        let monogram: String
        let source: IconResolutionSource
        let canonicalID: String?
        let displayName: String
        let category: String
        let provenance: String
    }

    enum LookupRole: String {
        case client
        case proxy
        case provider
    }

    private let lock = NSLock()
    private var loadedIconsDir = ""
    private var loadedSupportPath = ""
    private var entriesByID: [String: ManifestEntry] = [:]
    private var orderedEntries: [ManifestEntry] = []
    private var categoriesByID: [String: CategorySpec] = [:]
    private var bundleToID: [String: String] = [:]
    private var aliasToID: [String: String] = [:]
    private var overrides: [String: UserOverride] = [:]

    private var assetImageCache: [String: (NSImage, Data)] = [:]
    private var missingAssets: Set<String> = []
    private var installedBundleCache: [String: (NSImage, Data)] = [:]
    private var missingInstalledBundles: Set<String> = []
    private var customFileCache: [String: (NSImage, Data)] = [:]
    private var resolvedCache: [String: ResolvedIcon] = [:]
    private var monogramPNGCache: [String: Data] = [:]
    private var _revision: Int = 1

    var revision: Int {
        lock.lock()
        defer { lock.unlock() }
        return _revision
    }

    private init() {
        lock.lock()
        ensureLoadedLocked()
        lock.unlock()
    }

    static func bundledIconsDirectory() -> String {
        if let env = ProcessInfo.processInfo.environment["TOKENBURN_ICONS_DIR"], !env.isEmpty {
            return env
        }
        let execDir = (CommandLine.arguments.first as NSString?)?.deletingLastPathComponent
        let candidates = [
            Bundle.main.resourcePath.map { "\($0)/icons" },
            execDir.map { "\($0)/../Resources/icons" },
            FileManager.default.currentDirectoryPath + "/icons"
        ].compactMap { $0 }
        let fm = FileManager.default
        for c in candidates where fm.fileExists(atPath: c + "/manifest.json") || fm.fileExists(atPath: c + "/grokbot.png") {
            return c
        }
        return candidates.first ?? (FileManager.default.currentDirectoryPath + "/icons")
    }

    static var userSupportRoot: URL {
        Config.appSupportDir.appendingPathComponent("TokenBurn", isDirectory: true)
    }
    static var userIconsDirectory: URL {
        userSupportRoot.appendingPathComponent("icons", isDirectory: true)
    }
    static var overridesFileURL: URL {
        userSupportRoot.appendingPathComponent("icon-overrides.json", isDirectory: false)
    }

    static func normalizeKey(_ raw: String) -> String {
        var out: [Character] = []
        var prevSpace = true
        for ch in raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) {
            if ch.isLetter || ch.isNumber {
                out.append(ch)
                prevSpace = false
            } else if !prevSpace {
                out.append(" ")
                prevSpace = true
            }
        }
        while out.last == " " { out.removeLast() }
        return String(out)
    }

    static func deterministicMonogram(for raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "?" }
        let words = normalizeKey(trimmed).split(separator: " ")
        if words.count >= 2, let c0 = words[0].first, let c1 = words[1].first {
            return String([c0, c1]).uppercased()
        }
        if let w = words.first, !w.isEmpty {
            return String(w.prefix(2)).uppercased()
        }
        return String(trimmed.prefix(1)).uppercased()
    }

    /// Deterministic per-app phase offset in [0, 2π) so concurrent streaming badges pulse independently.
    static func pulsePhaseOffset(for identity: String) -> CGFloat {
        var hash: UInt64 = 1469598103934665603
        for b in identity.lowercased().utf8 {
            hash ^= UInt64(b)
            hash &*= 1099511628211
        }
        return CGFloat(hash % 6283) / 1000.0
    }

    /// Deterministic CoreAnimation timeOffset in [0, 1.9) seconds for Popover CABasicAnimation rings.
    static func pulseTimeOffset(for identity: String) -> CFTimeInterval {
        Double(pulsePhaseOffset(for: identity)) / (2.0 * .pi) * 1.9
    }

    static func isGrok(name: String, bundleID: String? = nil) -> Bool {
        if let b = bundleID?.lowercased(), b == "com.anysphere.sand" { return true }
        let id = shared.canonicalIdentityID(name: name, bundleID: bundleID)
        if id == "grokbot" { return true }
        let n = normalizeKey(name)
        return n == "grok" || n == "grok bot" || n == "grokbot"
    }

    func reload() {
        lock.lock()
        loadedIconsDir = ""
        loadedSupportPath = ""
        assetImageCache.removeAll()
        missingAssets.removeAll()
        installedBundleCache.removeAll()
        missingInstalledBundles.removeAll()
        customFileCache.removeAll()
        resolvedCache.removeAll()
        monogramPNGCache.removeAll()
        ensureLoadedLocked()
        _revision += 1
        lock.unlock()
        postDidChange()
    }

    func allManifestEntries() -> [ManifestEntry] {
        lock.lock()
        ensureLoadedLocked()
        let copy = orderedEntries
        lock.unlock()
        return copy
    }

    func allCategories() -> [CategorySpec] {
        lock.lock()
        ensureLoadedLocked()
        let order = ["agent", "proxy", "local-model", "api", "terminal", "unknown"]
        let copy = order.compactMap { categoriesByID[$0] }
        lock.unlock()
        return copy
    }

    func currentOverrides() -> [String: UserOverride] {
        lock.lock()
        ensureLoadedLocked()
        let copy = overrides
        lock.unlock()
        return copy
    }

    func overrideForTarget(name: String, bundleID: String? = nil) -> (key: String, override: UserOverride)? {
        lock.lock()
        defer { lock.unlock() }
        ensureLoadedLocked()
        for k in candidateOverrideKeysLocked(name: name, bundleID: bundleID) {
            if let ov = overrides[k] { return (k, ov) }
        }
        return nil
    }

    /// Canonical target key for saving overrides so bundleID, manifest ID, and display name stay unified.
    func primaryOverrideKey(name: String, bundleID: String? = nil) -> String {
        lock.lock()
        defer { lock.unlock() }
        ensureLoadedLocked()
        if let entry = matchManifestEntryLocked(name: name, bundleID: bundleID, role: .client) {
            return entry.id
        }
        if let bid = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !bid.isEmpty {
            return bid
        }
        let n = Self.normalizeKey(name)
        return n.isEmpty ? "unknown" : n
    }

    func canonicalIdentityID(name: String, bundleID: String? = nil, role: LookupRole = .client) -> String? {
        lock.lock()
        defer { lock.unlock() }
        ensureLoadedLocked()
        return matchManifestEntryLocked(name: name, bundleID: bundleID, role: role)?.id
    }

    // MARK: - Mutation APIs (User Overrides)

    @discardableResult
    func importCustomImage(from url: URL, forName name: String, bundleID: String? = nil) throws -> ResolvedIcon {
        let key = primaryOverrideKey(name: name, bundleID: bundleID)
        let imported = try IconImporter.importAndNormalize(from: url, targetSlug: key, into: Self.userIconsDirectory)
        lock.lock()
        ensureLoadedLocked()
        let oldCustomFile: String? = {
            if let prev = overrides[key], prev.mode == .custom, prev.value != imported.filename {
                return prev.value
            }
            return nil
        }()
        for k in candidateOverrideKeysLocked(name: name, bundleID: bundleID) where k != key {
            overrides.removeValue(forKey: k)
        }
        overrides[key] = UserOverride(mode: .custom, value: imported.filename, updatedAt: Int(Date().timeIntervalSince1970))
        customFileCache[imported.filename] = (imported.image, imported.pngData)
        try persistOverridesLocked()
        resolvedCache.removeAll()
        _revision += 1
        lock.unlock()
        if let old = oldCustomFile {
            try? FileManager.default.removeItem(at: Self.userIconsDirectory.appendingPathComponent(old))
        }
        postDidChange()
        return resolve(name: name, bundleID: bundleID)
    }

    func setLibraryOverride(_ libraryID: String, forName name: String, bundleID: String? = nil) throws {
        let key = primaryOverrideKey(name: name, bundleID: bundleID)
        lock.lock()
        ensureLoadedLocked()
        let oldCustomFile: String? = (overrides[key]?.mode == .custom) ? overrides[key]?.value : nil
        for k in candidateOverrideKeysLocked(name: name, bundleID: bundleID) where k != key {
            overrides.removeValue(forKey: k)
        }
        overrides[key] = UserOverride(mode: .library, value: libraryID, updatedAt: Int(Date().timeIntervalSince1970))
        try persistOverridesLocked()
        resolvedCache.removeAll()
        _revision += 1
        lock.unlock()
        if let old = oldCustomFile {
            try? FileManager.default.removeItem(at: Self.userIconsDirectory.appendingPathComponent(old))
        }
        postDidChange()
    }

    func setInstalledAppOverride(appURL: URL, forName name: String, bundleID: String? = nil) throws {
        let pickedBundleID = Bundle(url: appURL)?.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let icon = NSWorkspace.shared.icon(forFile: appURL.path)
        guard let (pngData, normImg) = IconImporter.normalizeNSImageToSRGBPNG(icon, paddingInset: 4) else {
            throw IconImportError.decodeFailed("could not render installed application icon")
        }
        let key = primaryOverrideKey(name: name, bundleID: bundleID)
        if !pickedBundleID.isEmpty,
           NSWorkspace.shared.urlForApplication(withBundleIdentifier: pickedBundleID) != nil {
            lock.lock()
            ensureLoadedLocked()
            let oldCustomFile: String? = (overrides[key]?.mode == .custom) ? overrides[key]?.value : nil
            for k in candidateOverrideKeysLocked(name: name, bundleID: bundleID) where k != key {
                overrides.removeValue(forKey: k)
            }
            installedBundleCache[pickedBundleID.lowercased()] = (normImg, pngData)
            missingInstalledBundles.remove(pickedBundleID.lowercased())
            overrides[key] = UserOverride(mode: .installed, value: pickedBundleID, updatedAt: Int(Date().timeIntervalSince1970))
            try persistOverridesLocked()
            resolvedCache.removeAll()
            _revision += 1
            lock.unlock()
            if let old = oldCustomFile {
                try? FileManager.default.removeItem(at: Self.userIconsDirectory.appendingPathComponent(old))
            }
        } else {
            // Unregistered .app bundle path: save normalized PNG into user icons dir so we never persist arbitrary paths!
            let slug = IconImporter.sanitizeSlug(key)
            let digest = SHA256.hash(data: pngData).compactMap { String(format: "%02x", $0) }.joined()
            let filename = "custom-\(slug)-\(digest.prefix(12)).png"
            let fm = FileManager.default
            try fm.createDirectory(at: Self.userIconsDirectory, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            let outURL = Self.userIconsDirectory.appendingPathComponent(filename)
            try pngData.write(to: outURL, options: [.atomic])
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: outURL.path)
            lock.lock()
            ensureLoadedLocked()
            let oldCustomFile: String? = (overrides[key]?.mode == .custom && overrides[key]?.value != filename) ? overrides[key]?.value : nil
            overrides[key] = UserOverride(mode: .custom, value: filename, updatedAt: Int(Date().timeIntervalSince1970))
            customFileCache[filename] = (normImg, pngData)
            try persistOverridesLocked()
            resolvedCache.removeAll()
            _revision += 1
            lock.unlock()
            if let old = oldCustomFile {
                try? FileManager.default.removeItem(at: Self.userIconsDirectory.appendingPathComponent(old))
            }
        }
        postDidChange()
    }

    func resetOverride(forName name: String, bundleID: String? = nil) throws {
        let key = primaryOverrideKey(name: name, bundleID: bundleID)
        lock.lock()
        ensureLoadedLocked()
        var customFilesToRemove: [String] = []
        for k in Set([key] + candidateOverrideKeysLocked(name: name, bundleID: bundleID)) {
            if let prev = overrides.removeValue(forKey: k), prev.mode == .custom {
                customFilesToRemove.append(prev.value)
                customFileCache.removeValue(forKey: prev.value)
            }
        }
        try persistOverridesLocked()
        resolvedCache.removeAll()
        _revision += 1
        lock.unlock()
        for f in customFilesToRemove {
            try? FileManager.default.removeItem(at: Self.userIconsDirectory.appendingPathComponent(f))
        }
        postDidChange()
    }

    // MARK: - Resolution Pipeline (5-Tier Cached)

    /// Splits a composite route like "Factory → LiteLLM → Anthropic" into distinct
    /// originating client, proxy, and model provider resolutions.
    func resolveRoute(_ route: String) -> (client: ResolvedIcon, proxy: ResolvedIcon?, provider: ResolvedIcon?) {
        let segments = Self.splitRouteSegments(route)
        let clientSeg = segments.first ?? route
        let client = resolve(name: clientSeg, role: .client)
        if segments.count >= 3 {
            let proxy = resolve(name: segments[1], role: .proxy)
            let provider = resolve(name: segments[segments.count - 1], role: .provider)
            return (client, proxy, provider)
        } else if segments.count == 2 {
            let second = resolve(name: segments[1], role: .provider)
            return (client, nil, second)
        }
        return (client, nil, nil)
    }

    /// Resolves an application, proxy, or model provider strictly in order:
    /// 1) User override -> 2) Bundled asset -> 3) Installed macOS app via NSWorkspace & bundle ID ->
    /// 4) Unambiguous provider / model family -> 5) Original category symbol or deterministic monogram.
    func resolve(name: String, bundleID: String? = nil, role: LookupRole = .client, categoryHint: String? = nil) -> ResolvedIcon {
        let cleanBid = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cacheKey = "\(role.rawValue)|\(cleanBid.lowercased())|\(name)|\(categoryHint ?? "")"
        lock.lock()
        defer { lock.unlock() }
        ensureLoadedLocked()
        if let hit = resolvedCache[cacheKey] {
            return hit
        }
        let computed = computeResolutionLocked(name: name, bundleID: cleanBid.isEmpty ? nil : cleanBid, role: role, categoryHint: categoryHint)
        resolvedCache[cacheKey] = computed
        return computed
    }

    /// Returns cached 128×128 PNG bytes for HTTP `/api/icon` serving (rendering a deterministic
    /// monogram badge PNG when `.monogram` is selected so no broken `<img>` or filesystem path is ever exposed).
    func pngData(name: String, bundleID: String? = nil, id: String? = nil) -> Data? {
        if let explicitID = id?.trimmingCharacters(in: .whitespacesAndNewlines), !explicitID.isEmpty {
            let res = resolve(name: explicitID, bundleID: nil)
            if let d = res.pngData { return d }
            return monogramPNG(for: res.monogram)
        }
        let res = resolve(name: name, bundleID: bundleID)
        if let d = res.pngData { return d }
        return monogramPNG(for: res.monogram)
    }

    /// Returns bundled asset image directly for a manifest entry ID or `cat:<category>` ID (used by Picker menu).
    func libraryPreview(for id: String) -> (NSImage, Data)? {
        lock.lock()
        defer { lock.unlock() }
        ensureLoadedLocked()
        if id.hasPrefix("cat:") {
            let catKey = String(id.dropFirst(4))
            if let cat = categoriesByID[catKey] {
                return loadBundledAssetLocked(cat.asset)
            }
            return nil
        }
        if let entry = entriesByID[id] {
            if let asset = entry.asset, let loaded = loadBundledAssetLocked(asset) {
                return loaded
            }
            for bid in entry.bundleIDs {
                if let inst = loadInstalledBundleIconLocked(bid) { return inst }
            }
            if let cat = categoriesByID[entry.category] {
                return loadBundledAssetLocked(cat.asset)
            }
        }
        return nil
    }

    // MARK: - Internal Locked Helpers

    private static func splitRouteSegments(_ raw: String) -> [String] {
        var normalized = raw
            .replacingOccurrences(of: "->", with: "→")
            .replacingOccurrences(of: "⇢", with: "→")
        if normalized.contains("→") {
            let parts = normalized.split(separator: "→").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            if !parts.isEmpty { return parts }
        }
        normalized = raw
        return [normalized.trimmingCharacters(in: .whitespacesAndNewlines)]
    }

    private func ensureLoadedLocked() {
        let curIcons = Self.bundledIconsDirectory()
        let curSupport = Self.userSupportRoot.path
        if curIcons != loadedIconsDir {
            loadManifestLocked(from: curIcons)
            loadedIconsDir = curIcons
            assetImageCache.removeAll()
            missingAssets.removeAll()
            resolvedCache.removeAll()
        }
        if curSupport != loadedSupportPath {
            loadOverridesLocked()
            loadedSupportPath = curSupport
            customFileCache.removeAll()
            resolvedCache.removeAll()
        }
    }

    private func loadManifestLocked(from dir: String) {
        entriesByID.removeAll()
        orderedEntries.removeAll()
        categoriesByID.removeAll()
        bundleToID.removeAll()
        aliasToID.removeAll()

        let manifestPath = dir + "/manifest.json"
        if let data = try? Data(contentsOf: URL(fileURLWithPath: manifestPath)),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let cats = root["categories"] as? [String: [String: Any]] {
                for (cid, dict) in cats {
                    guard let asset = dict["asset"] as? String else { continue }
                    let disp = dict["displayName"] as? String ?? cid.capitalized
                    let provDict = dict["provenance"] as? [String: Any] ?? [:]
                    let prov = Provenance(
                        source: provDict["source"] as? String ?? "Bundled category symbol",
                        upstream: provDict["upstream"] as? String ?? asset,
                        license: provDict["license"] as? String ?? "MIT"
                    )
                    categoriesByID[cid] = CategorySpec(id: cid, displayName: disp, asset: asset, provenance: prov)
                }
            }
            if let arr = root["identities"] as? [[String: Any]] {
                for item in arr {
                    guard let id = item["id"] as? String, !id.isEmpty,
                          let displayName = item["displayName"] as? String else { continue }
                    let category = item["category"] as? String ?? "unknown"
                    let bundleIDs = item["bundleIDs"] as? [String] ?? []
                    let aliases = item["aliases"] as? [String] ?? []
                    let modelPrefixes = item["modelPrefixes"] as? [String] ?? []
                    let asset = item["asset"] as? String
                    let provDict = item["provenance"] as? [String: Any] ?? [:]
                    let prov = Provenance(
                        source: provDict["source"] as? String ?? "Bundled library",
                        upstream: provDict["upstream"] as? String ?? (asset ?? id),
                        license: provDict["license"] as? String ?? "MIT"
                    )
                    let entry = ManifestEntry(
                        id: id, displayName: displayName, category: category,
                        bundleIDs: bundleIDs, aliases: aliases, modelPrefixes: modelPrefixes,
                        asset: asset, provenance: prov
                    )
                    entriesByID[id] = entry
                    orderedEntries.append(entry)
                    for bid in bundleIDs {
                        bundleToID[bid.lowercased()] = id
                    }
                    for al in Set([id, displayName] + aliases) {
                        let nk = Self.normalizeKey(al)
                        if !nk.isEmpty { aliasToID[nk] = id }
                    }
                }
            }
        }
        // Minimal hardcoded safety net if manifest.json were ever absent in a stripped test dir
        if entriesByID.isEmpty {
            let fallbackEight: [(String, String, String, String)] = [
                ("antigravity", "Antigravity", "com.google.antigravity", "antigravity.png"),
                ("factory", "Factory", "com.electron.factory", "factory.png"),
                ("grokbot", "Grok Bot", "com.anysphere.sand", "grokbot.png"),
                ("cursor", "Cursor", "com.todesktop.230313mzl4w4u92", "cursor.png"),
                ("codex", "Codex", "com.openai.codex", "codex.png"),
                ("claude", "Claude", "com.anthropic.claudefordesktop", "claude.png"),
                ("hermes", "Hermes", "com.nousresearch.hermes", "hermes.png"),
                ("gemini", "Gemini", "com.google.GeminiMacOS", "gemini.png"),
            ]
            for (id, disp, bid, asset) in fallbackEight {
                let e = ManifestEntry(id: id, displayName: disp, category: "agent", bundleIDs: [bid],
                                      aliases: [id, disp.lowercased()], modelPrefixes: [],
                                      asset: asset, provenance: Provenance(source: "Built-in fallback", upstream: asset, license: "MIT"))
                entriesByID[id] = e
                orderedEntries.append(e)
                bundleToID[bid.lowercased()] = id
                aliasToID[Self.normalizeKey(id)] = id
                aliasToID[Self.normalizeKey(disp)] = id
            }
        }
    }

    private func loadOverridesLocked() {
        overrides.removeAll()
        let url = Self.overridesFileURL
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let map = root["overrides"] as? [String: [String: Any]] else { return }
        for (k, dict) in map {
            guard let modeRaw = dict["mode"] as? String,
                  let mode = OverrideMode(rawValue: modeRaw),
                  let val = dict["value"] as? String, !val.isEmpty else { continue }
            let ts = dict["updatedAt"] as? Int ?? 0
            overrides[k] = UserOverride(mode: mode, value: val, updatedAt: ts)
        }
    }

    private func persistOverridesLocked() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: Self.userSupportRoot, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        var map: [String: [String: Any]] = [:]
        for (k, ov) in overrides {
            map[k] = ["mode": ov.mode.rawValue, "value": ov.value, "updatedAt": ov.updatedAt]
        }
        let payload: [String: Any] = ["version": 1, "overrides": map]
        let jsonData = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
        let outURL = Self.overridesFileURL
        try jsonData.write(to: outURL, options: [.atomic])
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: outURL.path)
    }

    private func candidateOverrideKeysLocked(name: String, bundleID: String?) -> [String] {
        var keys: [String] = []
        if let entry = matchManifestEntryLocked(name: name, bundleID: bundleID, role: .client) {
            keys.append(entry.id)
            for b in entry.bundleIDs { keys.append(b.lowercased()) }
        }
        if let b = bundleID?.lowercased(), !b.isEmpty, !keys.contains(b) {
            keys.append(b)
        }
        let n = Self.normalizeKey(name)
        if !n.isEmpty, !keys.contains(n) {
            keys.append(n)
        }
        return keys
    }

    private func extractTargetSegmentLocked(name: String, role: LookupRole) -> String {
        let segments = Self.splitRouteSegments(name)
        let seg: String
        switch role {
        case .client:
            seg = segments.first ?? name
        case .proxy:
            seg = segments.count >= 2 ? segments[1] : (segments.first ?? name)
        case .provider:
            seg = segments.last ?? name
        }
        // Handle Config.sourceLabel composite "keyAlias · uaProduct" without substituting LiteLLM for originating client!
        if seg.contains(" · ") {
            let fullNorm = Self.normalizeKey(seg)
            if aliasToID[fullNorm] != nil { return seg }
            let parts = seg.components(separatedBy: " · ").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            if parts.count >= 2 {
                let p0ID = exactAliasLookupLocked(parts[0])
                let p1ID = exactAliasLookupLocked(parts[1])
                if role == .client {
                    // Prefer originating non-proxy client over a proxy key alias!
                    if let id0 = p0ID, entriesByID[id0]?.category != "proxy" {
                        return parts[0]
                    }
                    if p1ID != nil {
                        return parts[1]
                    }
                }
                if p0ID != nil { return parts[0] }
                if p1ID != nil { return parts[1] }
            }
        }
        return seg
    }

    private func exactAliasLookupLocked(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let norm = Self.normalizeKey(trimmed)
        if let id = aliasToID[norm] { return id }
        // Handle explicit parenthetical qualifiers like "(local)" or "(direct)" on known clients
        let lower = trimmed.lowercased()
        for suffix in [" (local)", " (direct)", " (proxy)", " (cloud)"] {
            if lower.hasSuffix(suffix) {
                let base = String(trimmed.dropLast(suffix.count))
                if let id = aliasToID[Self.normalizeKey(base)] { return id }
            }
        }
        return nil
    }

    private func matchManifestEntryLocked(name: String, bundleID: String?, role: LookupRole) -> ManifestEntry? {
        if let bid = bundleID?.lowercased(), !bid.isEmpty,
           let id = bundleToID[bid], let e = entriesByID[id] {
            return e
        }
        let target = extractTargetSegmentLocked(name: name, role: role)
        if let bidId = bundleToID[target.lowercased()], let e = entriesByID[bidId] {
            return e
        }
        if let id = exactAliasLookupLocked(target), let e = entriesByID[id] {
            return e
        }
        return nil
    }

    private func matchModelProviderLocked(_ raw: String) -> ManifestEntry? {
        let target = extractTargetSegmentLocked(name: raw, role: .provider)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !target.isEmpty else { return nil }
        // Check explicit "provider/model" namespace prefix first (e.g. "anthropic/claude-opus-5-5")
        if let slash = target.firstIndex(of: "/") {
            let prefix = String(target[..<slash])
            let prefixWithSlash = prefix + "/"
            for e in orderedEntries where e.modelPrefixes.contains(where: { $0.lowercased() == prefixWithSlash }) {
                return e
            }
            if let id = aliasToID[Self.normalizeKey(prefix)], let e = entriesByID[id] {
                return e
            }
        }
        let bareModel = target.split(separator: "/").last.map(String.init) ?? target
        for e in orderedEntries {
            for mp in e.modelPrefixes {
                let p = mp.lowercased()
                if !p.hasSuffix("/") && bareModel.hasPrefix(p) {
                    return e
                }
            }
        }
        return nil
    }

    private func loadBundledAssetLocked(_ filename: String) -> (NSImage, Data)? {
        // Prevent path traversal in asset names
        let safeName = (filename as NSString).lastPathComponent
        guard !safeName.isEmpty, safeName == filename else { return nil }
        if let hit = assetImageCache[safeName] { return hit }
        if missingAssets.contains(safeName) { return nil }
        let path = loadedIconsDir + "/" + safeName
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let img = NSImage(data: data), img.isValid else {
            missingAssets.insert(safeName)
            return nil
        }
        assetImageCache[safeName] = (img, data)
        return (img, data)
    }

    private func loadCustomAssetLocked(_ filename: String) -> (NSImage, Data)? {
        let safeName = (filename as NSString).lastPathComponent
        guard !safeName.isEmpty, safeName == filename else { return nil }
        if let hit = customFileCache[safeName] { return hit }
        let url = Self.userIconsDirectory.appendingPathComponent(safeName, isDirectory: false)
        guard let data = try? Data(contentsOf: url),
              let img = NSImage(data: data), img.isValid else {
            return nil
        }
        customFileCache[safeName] = (img, data)
        return (img, data)
    }

    private func loadInstalledBundleIconLocked(_ bundleID: String) -> (NSImage, Data)? {
        if ProcessInfo.processInfo.environment["TOKENBURN_DISABLE_WORKSPACE_ICONS"] == "1" {
            return nil
        }
        let key = bundleID.lowercased()
        if let hit = installedBundleCache[key] { return hit }
        if missingInstalledBundles.contains(key) { return nil }
        guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            missingInstalledBundles.insert(key)
            return nil
        }
        let icon = NSWorkspace.shared.icon(forFile: appURL.path)
        guard let (png, normImg) = IconImporter.normalizeNSImageToSRGBPNG(icon, paddingInset: 4) else {
            missingInstalledBundles.insert(key)
            return nil
        }
        installedBundleCache[key] = (normImg, png)
        return (normImg, png)
    }

    private func computeResolutionLocked(name: String, bundleID: String?, role: LookupRole, categoryHint: String?) -> ResolvedIcon {
        let matched = matchManifestEntryLocked(name: name, bundleID: bundleID, role: role)
        let disp = matched?.displayName ?? (name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Unknown" : name)
        let mono = Self.deterministicMonogram(for: disp)
        let cat = matched?.category ?? categoryHint ?? "unknown"

        // TIER 1: User Override
        for ok in candidateOverrideKeysLocked(name: name, bundleID: bundleID) {
            if let ov = overrides[ok] {
                switch ov.mode {
                case .custom:
                    if let (img, data) = loadCustomAssetLocked(ov.value) {
                        return ResolvedIcon(image: img, pngData: data, monogram: mono, source: .userCustomImage,
                                            canonicalID: matched?.id, displayName: disp, category: cat,
                                            provenance: "User custom normalized sRGB PNG")
                    }
                case .library:
                    if ov.value.hasPrefix("cat:") {
                        let ck = String(ov.value.dropFirst(4))
                        if let cSpec = categoriesByID[ck], let (img, data) = loadBundledAssetLocked(cSpec.asset) {
                            return ResolvedIcon(image: img, pngData: data, monogram: mono, source: .userLibraryPin,
                                                canonicalID: matched?.id, displayName: disp, category: ck,
                                                provenance: "\(cSpec.displayName) (\(cSpec.provenance.license))")
                        }
                    } else if let libEntry = entriesByID[ov.value] {
                        if let asset = libEntry.asset, let (img, data) = loadBundledAssetLocked(asset) {
                            return ResolvedIcon(image: img, pngData: data, monogram: mono, source: .userLibraryPin,
                                                canonicalID: libEntry.id, displayName: disp, category: libEntry.category,
                                                provenance: "\(libEntry.provenance.source) (\(libEntry.provenance.license))")
                        }
                        if let cSpec = categoriesByID[libEntry.category], let (img, data) = loadBundledAssetLocked(cSpec.asset) {
                            return ResolvedIcon(image: img, pngData: data, monogram: mono, source: .userLibraryPin,
                                                canonicalID: libEntry.id, displayName: disp, category: libEntry.category,
                                                provenance: "\(cSpec.displayName) (\(cSpec.provenance.license))")
                        }
                    }
                case .installed:
                    if let (img, data) = loadInstalledBundleIconLocked(ov.value) {
                        return ResolvedIcon(image: img, pngData: data, monogram: mono, source: .userInstalledApp,
                                            canonicalID: matched?.id, displayName: disp, category: cat,
                                            provenance: "Installed macOS application (\(ov.value))")
                    }
                }
            }
        }

        // TIER 2: Bundled Asset
        if let entry = matched, let asset = entry.asset, let (img, data) = loadBundledAssetLocked(asset) {
            return ResolvedIcon(image: img, pngData: data, monogram: mono, source: .bundledAsset,
                                canonicalID: entry.id, displayName: entry.displayName, category: entry.category,
                                provenance: "\(entry.provenance.source) · \(entry.provenance.license)")
        }

        // TIER 3: Installed macOS Icon via NSWorkspace & Bundle ID
        var candidateBundles: [String] = []
        if let bid = bundleID, !bid.isEmpty { candidateBundles.append(bid) }
        if let entry = matched {
            for b in entry.bundleIDs where !candidateBundles.contains(where: { $0.caseInsensitiveCompare(b) == .orderedSame }) {
                candidateBundles.append(b)
            }
        }
        for bid in candidateBundles {
            if let (img, data) = loadInstalledBundleIconLocked(bid) {
                return ResolvedIcon(image: img, pngData: data, monogram: mono, source: .installedApp,
                                    canonicalID: matched?.id, displayName: disp, category: cat,
                                    provenance: "Installed macOS application (\(bid))")
            }
        }

        // TIER 4: Unambiguous Provider or Model Family
        if let familyEntry = matchModelProviderLocked(name) {
            if let asset = familyEntry.asset, let (img, data) = loadBundledAssetLocked(asset) {
                return ResolvedIcon(image: img, pngData: data, monogram: mono, source: .providerFamily,
                                    canonicalID: familyEntry.id, displayName: familyEntry.displayName, category: familyEntry.category,
                                    provenance: "Model family → \(familyEntry.displayName) (\(familyEntry.provenance.license))")
            }
            for bid in familyEntry.bundleIDs {
                if let (img, data) = loadInstalledBundleIconLocked(bid) {
                    return ResolvedIcon(image: img, pngData: data, monogram: mono, source: .providerFamily,
                                        canonicalID: familyEntry.id, displayName: familyEntry.displayName, category: familyEntry.category,
                                        provenance: "Model family → \(familyEntry.displayName) (\(bid))")
                }
            }
        }

        // TIER 5: Original Category Symbol (when identity/category is known) or Deterministic Monogram
        let effectiveCat: String? = {
            if let entry = matched { return entry.category }
            if let hint = categoryHint, !hint.isEmpty, hint != "unknown" { return hint }
            return nil
        }()
        if let cKey = effectiveCat, let cSpec = categoriesByID[cKey],
           let (img, data) = loadBundledAssetLocked(cSpec.asset) {
            return ResolvedIcon(image: img, pngData: data, monogram: mono, source: .categorySymbol,
                                canonicalID: matched?.id, displayName: disp, category: cKey,
                                provenance: "\(cSpec.displayName) · original TokenBurn symbol")
        }

        return ResolvedIcon(image: nil, pngData: nil, monogram: mono, source: .monogram,
                            canonicalID: nil, displayName: disp, category: "unknown",
                            provenance: "Deterministic monogram fallback")
    }

    private func monogramPNG(for mono: String) -> Data? {
        lock.lock()
        if let hit = monogramPNGCache[mono] {
            lock.unlock()
            return hit
        }
        lock.unlock()
        let N = 128
        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: N, height: N,
                                  bitsPerComponent: 8, bytesPerRow: 0, space: srgb,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let ctFont = CTFontCreateWithName("HelveticaNeue-Bold" as CFString, mono.count > 1 ? 54 : 62, nil)
        let fg = CGColor(colorSpace: srgb, components: [0x0A/255.0, 0x0F/255.0, 0x32/255.0, 1.0])!
        let attr = NSAttributedString(string: mono, attributes: [
            kCTFontAttributeName as NSAttributedString.Key: ctFont,
            kCTForegroundColorAttributeName as NSAttributedString.Key: fg
        ])
        let line = CTLineCreateWithAttributedString(attr)
        let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        ctx.textPosition = CGPoint(x: (CGFloat(N) - bounds.width) / 2 - bounds.origin.x,
                                   y: (CGFloat(N) - bounds.height) / 2 - bounds.origin.y)
        CTLineDraw(line, ctx)
        guard let cg = ctx.makeImage() else { return nil }
        let rep = NSBitmapImageRep(cgImage: cg)
        guard let png = rep.representation(using: .png, properties: [:]) else { return nil }
        lock.lock()
        monogramPNGCache[mono] = png
        lock.unlock()
        return png
    }

    private func postDidChange() {
        let fire = {
            NotificationCenter.default.post(name: .tokenBurnIconsDidChange, object: self)
        }
        if Thread.isMainThread { fire() } else { DispatchQueue.main.async(execute: fire) }
    }
}

// MARK: - Preferences → Applications & Logos Native Picker

/// Draws the canonical circular TokenBurn logo badge (28×28 pt default: 24 pt white disc,
/// ~20 pt optically centered artwork, 1.75 pt semantic ring) at 1× or 2× preview scale.
final class LogoBadgePreviewView: NSView {
    enum RingState { case streaming, running, overridden, idle }
    private let diameter: CGFloat
    var image: NSImage? { didSet { needsDisplay = true } }
    var monogram: String = "?" { didSet { needsDisplay = true } }
    var ringState: RingState = .running { didSet { needsDisplay = true } }

    init(diameter: CGFloat = 28) {
        self.diameter = diameter
        super.init(frame: NSRect(x: 0, y: 0, width: diameter, height: diameter))
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: diameter),
            heightAnchor.constraint(equalToConstant: diameter),
        ])
    }
    required init?(coder: NSCoder) { fatalError("unsupported") }

    override func draw(_ dirtyRect: NSRect) {
        let scale = diameter / 28.0
        let box = bounds
        let discInset = 2.0 * scale
        let artInset = 4.0 * scale
        let ringInset = 1.0 * scale

        NSColor.white.withAlphaComponent(ringState == .idle ? 0.85 : 1.0).setFill()
        NSBezierPath(ovalIn: box.insetBy(dx: discInset, dy: discInset)).fill()

        if let img = image {
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(ovalIn: box.insetBy(dx: 3.0 * scale, dy: 3.0 * scale)).addClip()
            img.draw(in: box.insetBy(dx: artInset, dy: artInset),
                     from: .zero, operation: .sourceOver,
                     fraction: ringState == .idle ? 0.75 : 1.0)
            NSGraphicsContext.restoreGraphicsState()
        } else {
            let fsz = (monogram.count > 1 ? 10.0 : 11.0) * scale
            let attr = NSAttributedString(string: monogram, attributes: [
                .font: TB.sans(fsz, .bold),
                .foregroundColor: TB.hex(0x0A0F32)
            ])
            let sz = attr.size()
            attr.draw(at: NSPoint(x: box.midX - sz.width / 2, y: box.midY - sz.height / 2))
        }

        let ringColor: NSColor
        let lineW: CGFloat
        switch ringState {
        case .streaming:
            ringColor = TB.emerald
            lineW = 1.75 * scale
        case .overridden:
            ringColor = TB.accentText
            lineW = 1.65 * scale
        case .running:
            ringColor = TB.accentText.withAlphaComponent(TB.highContrast ? 0.80 : 0.40)
            lineW = 1.1 * scale
        case .idle:
            ringColor = TB.line
            lineW = 1.0 * scale
        }
        ringColor.setStroke()
        let ring = NSBezierPath(ovalIn: box.insetBy(dx: ringInset, dy: ringInset))
        ring.lineWidth = lineW
        ring.stroke()
    }
}

/// Drag-and-drop & click-to-import well for custom application logos.
final class LogoDropZoneView: NSView {
    var onDropURL: ((URL) -> Void)?
    var onClickBrowse: (() -> Void)?
    private var dragActive = false { didSet { needsDisplay = true } }
    private var hoverActive = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        registerForDraggedTypes([.fileURL])
        heightAnchor.constraint(equalToConstant: 66).isActive = true
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("Drop custom logo image or click to choose image")
    }
    required init?(coder: NSCoder) { fatalError("unsupported") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = tracking { removeTrackingArea(t) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { hoverActive = true }
    override func mouseExited(with event: NSEvent) { hoverActive = false }
    override func mouseDown(with event: NSEvent) { onClickBrowse?() }
    override func accessibilityPerformPress() -> Bool { onClickBrowse?(); return true }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard extractDraggedFileURL(sender) != nil else { return [] }
        dragActive = true
        return .copy
    }
    override func draggingExited(_ sender: NSDraggingInfo?) { dragActive = false }
    override func draggingEnded(_ sender: NSDraggingInfo) { dragActive = false }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        dragActive = false
        guard let url = extractDraggedFileURL(sender) else { return false }
        onDropURL?(url)
        return true
    }

    private func extractDraggedFileURL(_ info: NSDraggingInfo) -> URL? {
        let opts: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        return (info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: opts) as? [URL])?.first
    }

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: 1, dy: 1)
        let path = NSBezierPath(roundedRect: r, xRadius: 10, yRadius: 10)
        let fill: NSColor = dragActive
            ? TB.accent.withAlphaComponent(TB.isLight ? 0.10 : 0.22)
            : (hoverActive ? TB.hoverFill : (TB.isLight ? TB.hex(0xf8fafc) : TB.hex(0x0b0e16)))
        fill.setFill()
        path.fill()

        let strokeColor = dragActive ? TB.accentText : (hoverActive ? TB.accentText.withAlphaComponent(0.55) : TB.line)
        strokeColor.setStroke()
        path.lineWidth = dragActive ? 1.6 : 1.15
        path.setLineDash([5, 3.5], count: 2, phase: 0)
        path.stroke()

        let title = dragActive ? "Release to normalize to 128×128 sRGB PNG" : "Drag & drop custom logo here, or click to browse"
        let sub = "PNG · JPEG · ICNS · WebP · Safe Local SVG  (max 8 MB)"
        let tAttr = NSAttributedString(string: title, attributes: [
            .font: TB.sans(11.5, .semibold),
            .foregroundColor: dragActive ? TB.accentText : TB.ink
        ])
        let sAttr = NSAttributedString(string: sub, attributes: [
            .font: TB.sans(10, .regular),
            .foregroundColor: TB.muted
        ])
        let tSz = tAttr.size(), sSz = sAttr.size()
        tAttr.draw(at: NSPoint(x: bounds.midX - tSz.width / 2, y: bounds.midY + 2))
        sAttr.draw(at: NSPoint(x: bounds.midX - sSz.width / 2, y: bounds.midY - sSz.height - 2))
    }
}

/// Flipped document view so NSScrollView pins the application list to the top edge.
private final class FlippedStackContainerView: NSView {
    override var isFlipped: Bool { true }
}

private final class LogoPickerRowView: NSView {
    var onSelect: (() -> Void)?
    let badge = LogoBadgePreviewView(diameter: 28)
    let titleLabel = NSTextField(labelWithString: "")
    let subtitleLabel = NSTextField(labelWithString: "")
    let tagPill = NSTextField(labelWithString: "")
    private let tagBox = NSView()
    var isSelected = false { didSet { syncChrome() } }
    private var isHovered = false { didSet { syncChrome() } }
    private var tracking: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 8

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = TB.sans(12.5, .semibold)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        subtitleLabel.font = TB.mono(10, .regular)
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let textCol = NSStackView(views: [titleLabel, subtitleLabel])
        textCol.orientation = .vertical
        textCol.alignment = .leading
        textCol.spacing = 1
        textCol.translatesAutoresizingMaskIntoConstraints = false

        tagBox.translatesAutoresizingMaskIntoConstraints = false
        tagBox.wantsLayer = true
        tagBox.layer?.cornerRadius = 5
        tagBox.layer?.borderWidth = 1

        tagPill.translatesAutoresizingMaskIntoConstraints = false
        tagPill.font = TB.sans(9.5, .semibold)
        tagBox.addSubview(tagPill)

        addSubview(badge)
        addSubview(textCol)
        addSubview(tagBox)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 40),
            badge.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            badge.centerYAnchor.constraint(equalTo: centerYAnchor),
            textCol.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 8),
            textCol.centerYAnchor.constraint(equalTo: centerYAnchor),
            textCol.trailingAnchor.constraint(lessThanOrEqualTo: tagBox.leadingAnchor, constant: -6),
            tagBox.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            tagBox.centerYAnchor.constraint(equalTo: centerYAnchor),
            tagPill.leadingAnchor.constraint(equalTo: tagBox.leadingAnchor, constant: 5),
            tagPill.trailingAnchor.constraint(equalTo: tagBox.trailingAnchor, constant: -5),
            tagPill.topAnchor.constraint(equalTo: tagBox.topAnchor, constant: 2),
            tagPill.bottomAnchor.constraint(equalTo: tagBox.bottomAnchor, constant: -2),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        syncChrome()
    }
    required init?(coder: NSCoder) { fatalError("unsupported") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = tracking { removeTrackingArea(t) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }
    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func mouseDown(with event: NSEvent) { onSelect?() }
    override func accessibilityPerformPress() -> Bool { onSelect?(); return true }

    func configure(name: String, subtitle: String, resolved: AppIconLibrary.ResolvedIcon, hasOverride: Bool) {
        titleLabel.stringValue = name
        subtitleLabel.stringValue = subtitle
        badge.image = resolved.image
        badge.monogram = resolved.monogram
        badge.ringState = hasOverride ? .overridden : (resolved.image != nil ? .running : .idle)

        if hasOverride {
            tagPill.stringValue = resolved.source == .userCustomImage ? "Custom" : "Pinned"
            tagPill.textColor = TB.accentText
            tagBox.layer?.backgroundColor = TB.accent.withAlphaComponent(TB.isLight ? 0.10 : 0.22).cgColor
            tagBox.layer?.borderColor = TB.accentText.withAlphaComponent(0.38).cgColor
        } else if resolved.source == .installedApp {
            tagPill.stringValue = "macOS"
            tagPill.textColor = TB.emerald
            tagBox.layer?.backgroundColor = TB.emerald.withAlphaComponent(0.12).cgColor
            tagBox.layer?.borderColor = TB.emerald.withAlphaComponent(0.32).cgColor
        } else {
            tagPill.stringValue = resolved.category
            tagPill.textColor = TB.muted
            tagBox.layer?.backgroundColor = (TB.isLight ? NSColor.black.withAlphaComponent(0.03) : NSColor.white.withAlphaComponent(0.05)).cgColor
            tagBox.layer?.borderColor = TB.line.cgColor
        }
        setAccessibilityLabel("\(name), \(resolved.source.rawValue)")
        syncChrome()
    }

    private func syncChrome() {
        titleLabel.textColor = TB.ink
        subtitleLabel.textColor = TB.muted
        if isSelected {
            layer?.backgroundColor = TB.accent.withAlphaComponent(TB.isLight ? 0.11 : 0.24).cgColor
            layer?.borderWidth = 1
            layer?.borderColor = TB.accentText.withAlphaComponent(0.45).cgColor
        } else if isHovered {
            layer?.backgroundColor = TB.hoverFill.cgColor
            layer?.borderWidth = 0
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
            layer?.borderWidth = 0
        }
    }
}

/// Full native Preferences → Applications & Logos management surface.
final class AppLogoPickerView: NSView, NSSearchFieldDelegate {
    struct TargetItem {
        let key: String
        let displayName: String
        let bundleID: String?
        let category: String
        let searchBlob: String
    }

    private let searchField = NSSearchField()
    private let countLabel = NSTextField(labelWithString: "")
    private let listScroll = NSScrollView()
    private let listDoc = FlippedStackContainerView()
    private let listStack = NSStackView()
    private var rowViews: [LogoPickerRowView] = []

    private let detailCard = CardView(edge: 14, spacing: 11)
    private let largePreview = LogoBadgePreviewView(diameter: 56)
    private let actualPreview = LogoBadgePreviewView(diameter: 28)
    private let detailTitle = NSTextField(labelWithString: "")
    private let detailMeta = NSTextField(labelWithString: "")
    private let sourceBadgeBox = NSView()
    private let sourceBadgeLabel = NSTextField(labelWithString: "")
    private let provenanceLabel = NSTextField(labelWithString: "")

    private var autoBtn: PillButton!
    private var resetBtn: PillButton!
    private let libraryPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private var libraryOptionIDs: [String] = []
    private var installedBtn: PillButton!
    private var chooseImgBtn: PillButton!
    private let dropZone = LogoDropZoneView()
    private let feedbackLabel = NSTextField(labelWithString: "")

    private var allTargets: [TargetItem] = []
    private var filteredTargets: [TargetItem] = []
    private var selectedKey: String = "factory"
    private var iconObserver: NSObjectProtocol?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        buildTargets()
        buildUI()
        rebuildLibraryPopup()
        applyFilter()
        iconObserver = NotificationCenter.default.addObserver(forName: .tokenBurnIconsDidChange, object: nil, queue: .main) { [weak self] _ in
            self?.refreshRowsAndInspector()
        }
    }
    required init?(coder: NSCoder) { fatalError("unsupported") }

    deinit {
        if let obs = iconObserver { NotificationCenter.default.removeObserver(obs) }
    }

    private func buildTargets() {
        var seen = Set<String>()
        var items: [TargetItem] = []

        // 1. Configured & watched applications (built-in + user apps.json)
        for spec in AppDelegate.openAppSpecs {
            let cid = AppIconLibrary.shared.canonicalIdentityID(name: spec.name, bundleID: spec.bundleID)
            let k = cid ?? spec.bundleID.lowercased()
            guard seen.insert(k).inserted else { continue }
            let blob = [spec.name, spec.bundleID, k, spec.mode, spec.linked.joined(separator: " ")].joined(separator: " ").lowercased()
            items.append(TargetItem(key: k, displayName: spec.name, bundleID: spec.bundleID, category: "agent", searchBlob: blob))
        }

        // 2. All canonical manifest entries (54 identities)
        for entry in AppIconLibrary.shared.allManifestEntries() {
            guard seen.insert(entry.id).inserted else { continue }
            let blob = ([entry.id, entry.displayName, entry.category] + entry.bundleIDs + entry.aliases).joined(separator: " ").lowercased()
            items.append(TargetItem(key: entry.id, displayName: entry.displayName, bundleID: entry.bundleIDs.first, category: entry.category, searchBlob: blob))
        }

        allTargets = items
        if let first = items.first(where: { $0.key == "factory" }) ?? items.first {
            selectedKey = first.key
        }
    }

    private func buildUI() {
        // Search header row
        searchField.translatesAutoresizingMaskIntoConstraints = false
        searchField.placeholderString = "Search applications, proxies, harnesses & providers…"
        searchField.delegate = self
        searchField.target = self
        searchField.action = #selector(searchChanged)

        countLabel.translatesAutoresizingMaskIntoConstraints = false
        countLabel.font = TB.mono(11, .medium)
        countLabel.textColor = TB.muted

        let topRow = NSStackView(views: [searchField, countLabel])
        topRow.orientation = .horizontal
        topRow.alignment = .centerY
        topRow.spacing = 10
        topRow.translatesAutoresizingMaskIntoConstraints = false

        // Left scrollable list container
        let leftFrame = NSView()
        leftFrame.translatesAutoresizingMaskIntoConstraints = false
        leftFrame.wantsLayer = true
        leftFrame.layer?.cornerRadius = 12
        leftFrame.layer?.borderWidth = 1
        leftFrame.layer?.borderColor = TB.line.cgColor
        leftFrame.layer?.backgroundColor = TB.card.cgColor

        listStack.orientation = .vertical
        listStack.alignment = .width
        listStack.spacing = 3
        listStack.translatesAutoresizingMaskIntoConstraints = false

        listDoc.translatesAutoresizingMaskIntoConstraints = false
        listDoc.addSubview(listStack)

        listScroll.translatesAutoresizingMaskIntoConstraints = false
        listScroll.drawsBackground = false
        listScroll.hasVerticalScroller = true
        listScroll.autohidesScrollers = true
        listScroll.borderType = .noBorder
        listScroll.documentView = listDoc
        leftFrame.addSubview(listScroll)

        NSLayoutConstraint.activate([
            leftFrame.widthAnchor.constraint(equalToConstant: 252),
            listScroll.leadingAnchor.constraint(equalTo: leftFrame.leadingAnchor, constant: 5),
            listScroll.trailingAnchor.constraint(equalTo: leftFrame.trailingAnchor, constant: -5),
            listScroll.topAnchor.constraint(equalTo: leftFrame.topAnchor, constant: 6),
            listScroll.bottomAnchor.constraint(equalTo: leftFrame.bottomAnchor, constant: -6),
            listStack.leadingAnchor.constraint(equalTo: listDoc.leadingAnchor),
            listStack.trailingAnchor.constraint(equalTo: listDoc.trailingAnchor),
            listStack.topAnchor.constraint(equalTo: listDoc.topAnchor),
            listStack.bottomAnchor.constraint(equalTo: listDoc.bottomAnchor),
            listDoc.widthAnchor.constraint(equalTo: listScroll.contentView.widthAnchor),
        ])

        // Right inspector card
        largePreview.ringState = .streaming
        actualPreview.ringState = .streaming
        let actualCaption = TB.label("1×", size: 10, color: TB.muted, weight: .semibold, mono: true)
        let actualCol = NSStackView(views: [actualPreview, actualCaption])
        actualCol.orientation = .vertical
        actualCol.alignment = .centerX
        actualCol.spacing = 2

        let previewPair = NSStackView(views: [largePreview, actualCol])
        previewPair.orientation = .horizontal
        previewPair.alignment = .bottom
        previewPair.spacing = 10

        detailTitle.font = TB.sans(16, .bold)
        detailTitle.textColor = TB.ink
        detailTitle.lineBreakMode = .byTruncatingTail

        detailMeta.font = TB.mono(11, .regular)
        detailMeta.textColor = TB.muted
        detailMeta.lineBreakMode = .byTruncatingMiddle

        sourceBadgeBox.translatesAutoresizingMaskIntoConstraints = false
        sourceBadgeBox.wantsLayer = true
        sourceBadgeBox.layer?.cornerRadius = 6
        sourceBadgeBox.layer?.borderWidth = 1
        sourceBadgeLabel.translatesAutoresizingMaskIntoConstraints = false
        sourceBadgeLabel.font = TB.sans(10.5, .semibold)
        sourceBadgeBox.addSubview(sourceBadgeLabel)
        NSLayoutConstraint.activate([
            sourceBadgeLabel.leadingAnchor.constraint(equalTo: sourceBadgeBox.leadingAnchor, constant: 7),
            sourceBadgeLabel.trailingAnchor.constraint(equalTo: sourceBadgeBox.trailingAnchor, constant: -7),
            sourceBadgeLabel.topAnchor.constraint(equalTo: sourceBadgeBox.topAnchor, constant: 2),
            sourceBadgeLabel.bottomAnchor.constraint(equalTo: sourceBadgeBox.bottomAnchor, constant: -2),
        ])

        let titleCol = NSStackView(views: [detailTitle, detailMeta, sourceBadgeBox])
        titleCol.orientation = .vertical
        titleCol.alignment = .leading
        titleCol.spacing = 4

        let heroRow = NSStackView(views: [previewPair, titleCol, TB.spacer()])
        heroRow.orientation = .horizontal
        heroRow.alignment = .centerY
        heroRow.spacing = 14

        provenanceLabel.font = TB.sans(11, .regular)
        provenanceLabel.textColor = TB.muted
        provenanceLabel.lineBreakMode = .byTruncatingTail

        let rule1 = makeHairline()

        // Resolution mode action pills: Automatic + Reset
        let modeHeading = TB.label("Identity resolution", size: 11.5, color: TB.ink, weight: .semibold)
        autoBtn = PillButton(title: "Automatic", fill: TB.card, ink: TB.ink, hoverFill: TB.hoverFill, corner: 7, height: 26, showsCheck: true)
        autoBtn.onPress = { [weak self] in self?.resetCurrentOverride() }

        resetBtn = PillButton(title: "Reset Override", fill: .clear, ink: TB.muted, hoverFill: TB.hoverFill, corner: 7, height: 26)
        resetBtn.onPress = { [weak self] in self?.resetCurrentOverride() }

        let modeTopRow = NSStackView(views: [modeHeading, TB.spacer(), autoBtn, resetBtn])
        modeTopRow.orientation = .horizontal
        modeTopRow.alignment = .centerY
        modeTopRow.spacing = 6

        // Library selector row
        let libLabel = TB.label("Library mark:", size: 11.5, color: TB.muted, weight: .medium)
        libLabel.widthAnchor.constraint(equalToConstant: 82).isActive = true
        libraryPopup.target = self
        libraryPopup.action = #selector(librarySelectionChanged)
        libraryPopup.setAccessibilityLabel("Library logo assignment")
        let libRow = NSStackView(views: [libLabel, libraryPopup])
        libRow.orientation = .horizontal
        libRow.alignment = .centerY
        libRow.spacing = 8

        // Installed App & Choose Image buttons
        let customLabel = TB.label("Custom icon:", size: 11.5, color: TB.muted, weight: .medium)
        customLabel.widthAnchor.constraint(equalToConstant: 82).isActive = true
        installedBtn = PillButton(title: "Installed App…", fill: TB.card, ink: TB.ink, hoverFill: TB.hoverFill, corner: 7, height: 27)
        installedBtn.onPress = { [weak self] in self?.pickInstalledApp() }
        chooseImgBtn = PillButton(title: "Choose Image…", fill: TB.accent, ink: TB.accentInk, hoverFill: TB.accentHover, pressedFill: TB.accentPress, corner: 7, height: 27)
        chooseImgBtn.layer?.borderColor = TB.accentBorder.cgColor
        chooseImgBtn.onPress = { [weak self] in self?.pickCustomImage() }

        let customRow = NSStackView(views: [customLabel, installedBtn, chooseImgBtn, TB.spacer()])
        customRow.orientation = .horizontal
        customRow.alignment = .centerY
        customRow.spacing = 8

        dropZone.onDropURL = { [weak self] url in self?.handleImageImport(url: url) }
        dropZone.onClickBrowse = { [weak self] in self?.pickCustomImage() }

        feedbackLabel.usesSingleLineMode = false
        feedbackLabel.maximumNumberOfLines = 2
        feedbackLabel.lineBreakMode = .byWordWrapping
        feedbackLabel.font = TB.sans(10.5, .medium)
        feedbackLabel.textColor = TB.muted
        feedbackLabel.stringValue = "Changes apply live across Popover, Dynamic Island, and Dashboard."

        for sub in [heroRow, provenanceLabel, rule1, modeTopRow, libRow, customRow, dropZone, feedbackLabel] {
            detailCard.stack.addArrangedSubview(sub)
            sub.widthAnchor.constraint(equalTo: detailCard.stack.widthAnchor).isActive = true
        }

        let splitRow = NSStackView(views: [leftFrame, detailCard])
        splitRow.orientation = .horizontal
        splitRow.alignment = .top
        splitRow.spacing = 12
        splitRow.translatesAutoresizingMaskIntoConstraints = false

        let outer = NSStackView(views: [topRow, splitRow])
        outer.orientation = .vertical
        outer.alignment = .width
        outer.spacing = 10
        outer.translatesAutoresizingMaskIntoConstraints = false

        addSubview(outer)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 628),
            outer.leadingAnchor.constraint(equalTo: leadingAnchor),
            outer.trailingAnchor.constraint(equalTo: trailingAnchor),
            outer.topAnchor.constraint(equalTo: topAnchor),
            outer.bottomAnchor.constraint(equalTo: bottomAnchor),
            leftFrame.heightAnchor.constraint(equalToConstant: 368),
            detailCard.heightAnchor.constraint(greaterThanOrEqualToConstant: 368),
        ])
    }

    private func makeHairline() -> NSView {
        let v = NSView()
        v.translatesAutoresizingMaskIntoConstraints = false
        v.wantsLayer = true
        v.layer?.backgroundColor = TB.line.cgColor
        v.heightAnchor.constraint(equalToConstant: 1).isActive = true
        return v
    }

    private func rebuildLibraryPopup() {
        libraryPopup.removeAllItems()
        libraryOptionIDs.removeAll()

        libraryPopup.addItem(withTitle: "Automatic (bundle ID / alias / model)")
        libraryOptionIDs.append("")

        libraryPopup.menu?.addItem(.separator())
        libraryOptionIDs.append("-")

        for entry in AppIconLibrary.shared.allManifestEntries() where entry.asset != nil {
            let item = NSMenuItem(title: "\(entry.displayName)  (\(entry.id))", action: nil, keyEquivalent: "")
            if let (img, _) = AppIconLibrary.shared.libraryPreview(for: entry.id),
               let copy = img.copy() as? NSImage {
                copy.size = NSSize(width: 16, height: 16)
                item.image = copy
            }
            libraryPopup.menu?.addItem(item)
            libraryOptionIDs.append(entry.id)
        }

        libraryPopup.menu?.addItem(.separator())
        libraryOptionIDs.append("-")

        for cat in AppIconLibrary.shared.allCategories() {
            let cid = "cat:\(cat.id)"
            let item = NSMenuItem(title: "Symbol · \(cat.displayName)", action: nil, keyEquivalent: "")
            if let (img, _) = AppIconLibrary.shared.libraryPreview(for: cid),
               let copy = img.copy() as? NSImage {
                copy.size = NSSize(width: 16, height: 16)
                item.image = copy
            }
            libraryPopup.menu?.addItem(item)
            libraryOptionIDs.append(cid)
        }
    }

    @objc private func searchChanged() {
        applyFilter()
    }

    func controlTextDidChange(_ obj: Notification) {
        applyFilter()
    }

    private func applyFilter() {
        let q = searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty {
            filteredTargets = allTargets
        } else {
            filteredTargets = allTargets.filter { $0.searchBlob.contains(q) }
        }
        if !filteredTargets.contains(where: { $0.key == selectedKey }),
           let first = filteredTargets.first {
            selectedKey = first.key
        }
        while rowViews.count > filteredTargets.count {
            let last = rowViews.removeLast()
            listStack.removeArrangedSubview(last)
            last.removeFromSuperview()
        }
        while rowViews.count < filteredTargets.count {
            let rv = LogoPickerRowView()
            rowViews.append(rv)
            listStack.addArrangedSubview(rv)
            rv.widthAnchor.constraint(equalTo: listStack.widthAnchor).isActive = true
        }
        refreshRowsAndInspector()
    }

    private var currentTarget: TargetItem? {
        allTargets.first(where: { $0.key == selectedKey }) ?? filteredTargets.first
    }

    private func refreshRowsAndInspector() {
        let overridesCount = AppIconLibrary.shared.currentOverrides().count
        countLabel.stringValue = overridesCount > 0
            ? "\(filteredTargets.count) apps · \(overridesCount) custom"
            : "\(filteredTargets.count) identities"

        for (i, item) in filteredTargets.enumerated() where i < rowViews.count {
            let res = AppIconLibrary.shared.resolve(name: item.displayName, bundleID: item.bundleID, categoryHint: item.category)
            let ov = AppIconLibrary.shared.overrideForTarget(name: item.displayName, bundleID: item.bundleID)
            let sub = item.bundleID ?? item.key
            let rv = rowViews[i]
            rv.configure(name: item.displayName, subtitle: sub, resolved: res, hasOverride: ov != nil)
            rv.isSelected = (item.key == selectedKey)
            rv.onSelect = { [weak self] in
                self?.selectedKey = item.key
                self?.refreshRowsAndInspector()
            }
        }

        guard let target = currentTarget else { return }
        let res = AppIconLibrary.shared.resolve(name: target.displayName, bundleID: target.bundleID, categoryHint: target.category)
        let ov = AppIconLibrary.shared.overrideForTarget(name: target.displayName, bundleID: target.bundleID)

        largePreview.image = res.image
        largePreview.monogram = res.monogram
        actualPreview.image = res.image
        actualPreview.monogram = res.monogram

        detailTitle.stringValue = target.displayName
        if let bid = target.bundleID, !bid.isEmpty {
            detailMeta.stringValue = "\(target.key) · \(bid)"
        } else {
            detailMeta.stringValue = "id: \(target.key) · category: \(res.category)"
        }

        sourceBadgeLabel.stringValue = res.source.rawValue
        let isUserPinned = (ov != nil)
        sourceBadgeLabel.textColor = isUserPinned ? TB.accentText : TB.emerald
        sourceBadgeBox.layer?.backgroundColor = (isUserPinned ? TB.accent : TB.emerald).withAlphaComponent(TB.isLight ? 0.10 : 0.20).cgColor
        sourceBadgeBox.layer?.borderColor = (isUserPinned ? TB.accentText : TB.emerald).withAlphaComponent(0.38).cgColor

        provenanceLabel.stringValue = "Source: \(res.provenance)"

        autoBtn.setChecked(!isUserPinned)
        if !isUserPinned {
            autoBtn.setColors(fill: TB.accent.withAlphaComponent(TB.isLight ? 0.10 : 0.22), hoverFill: TB.hoverFill, pressedFill: TB.pressedFill, ink: TB.accentText)
            autoBtn.layer?.borderColor = TB.accentText.withAlphaComponent(0.42).cgColor
        } else {
            autoBtn.setColors(fill: TB.card, hoverFill: TB.hoverFill, pressedFill: TB.pressedFill, ink: TB.ink)
            autoBtn.layer?.borderColor = TB.line.cgColor
        }
        resetBtn.alphaValue = isUserPinned ? 1.0 : 0.45

        if let ov, ov.override.mode == .library, let idx = libraryOptionIDs.firstIndex(of: ov.override.value) {
            libraryPopup.selectItem(at: idx)
        } else {
            libraryPopup.selectItem(at: 0)
        }
    }

    @objc private func librarySelectionChanged() {
        guard let target = currentTarget else { return }
        let idx = libraryPopup.indexOfSelectedItem
        guard (0..<libraryOptionIDs.count).contains(idx) else { return }
        let chosen = libraryOptionIDs[idx]
        if chosen.isEmpty {
            resetCurrentOverride()
            return
        }
        guard chosen != "-" else { return }
        do {
            try AppIconLibrary.shared.setLibraryOverride(chosen, forName: target.displayName, bundleID: target.bundleID)
            setFeedback("Assigned library mark '\(chosen)' to \(target.displayName).", isError: false)
        } catch {
            setFeedback(error.localizedDescription, isError: true)
        }
    }

    private func resetCurrentOverride() {
        guard let target = currentTarget else { return }
        do {
            try AppIconLibrary.shared.resetOverride(forName: target.displayName, bundleID: target.bundleID)
            setFeedback("Restored automatic icon resolution for \(target.displayName).", isError: false)
        } catch {
            setFeedback(error.localizedDescription, isError: true)
        }
    }

    private func pickInstalledApp() {
        guard let target = currentTarget else { return }
        let panel = NSOpenPanel()
        panel.title = "Choose Installed macOS Application for \(target.displayName)"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        if panel.runModal() == .OK, let appURL = panel.url {
            do {
                try AppIconLibrary.shared.setInstalledAppOverride(appURL: appURL, forName: target.displayName, bundleID: target.bundleID)
                setFeedback("Pinned installed icon from \(appURL.lastPathComponent) for \(target.displayName).", isError: false)
            } catch {
                setFeedback(error.localizedDescription, isError: true)
            }
        }
    }

    private func pickCustomImage() {
        guard let target = currentTarget else { return }
        let panel = NSOpenPanel()
        panel.title = "Choose Custom Logo for \(target.displayName)"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        var types: [UTType] = [.png, .jpeg, .icns, .svg]
        if let webp = UTType("org.webmproject.webp") ?? UTType(filenameExtension: "webp") {
            types.append(webp)
        }
        panel.allowedContentTypes = types
        if panel.runModal() == .OK, let url = panel.url {
            handleImageImport(url: url)
        }
    }

    private func handleImageImport(url: URL) {
        guard let target = currentTarget else { return }
        do {
            _ = try AppIconLibrary.shared.importCustomImage(from: url, forName: target.displayName, bundleID: target.bundleID)
            setFeedback("Imported & normalized 128×128 sRGB PNG for \(target.displayName).", isError: false)
        } catch {
            setFeedback(error.localizedDescription, isError: true)
        }
    }

    private func setFeedback(_ msg: String, isError: Bool) {
        feedbackLabel.stringValue = msg
        feedbackLabel.textColor = isError ? TB.rose : TB.emerald
        refreshRowsAndInspector()
    }
}

/// Renders an AppKit view at 2× Retina resolution to an atomic PNG file.
func writeRetinaPNG(_ view: NSView, rect: NSRect? = nil, to path: String) -> Bool {
    let targetRect = rect ?? view.bounds
    let pw = max(1, Int(ceil(targetRect.width * 2)))
    let ph = max(1, Int(ceil(targetRect.height * 2)))
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: pw, pixelsHigh: ph,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    ) else { return false }
    rep.size = targetRect.size
    view.cacheDisplay(in: targetRect, to: rep)
    guard let png = rep.representation(using: .png, properties: [:]) else { return false }
    return (try? png.write(to: URL(fileURLWithPath: path), options: .atomic)) != nil
}

// MARK: - Preferences → Subscriptions & Budget Native View

private final class SubscriptionRowView: NSView, NSTextFieldDelegate {
    let badge = LogoBadgePreviewView(diameter: 28)
    let titleLabel = NSTextField(labelWithString: "")
    let tagPill = NSTextField(labelWithString: "")
    private let tagBox = NSView()
    let tierPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let customAmountField = NSTextField(string: "")
    private let unit = TB.label("/mo",size:10.5,color:TB.muted,mono:true)
    var removeButton: PillButton?

    private let catalogApp: SubscriptionLedger.CatalogApp?
    private let customEntry: SubscriptionLedger.Entry?

    init(catalog: SubscriptionLedger.CatalogApp, detected: Bool, current: SubscriptionLedger.Entry?) {
        self.catalogApp = catalog
        self.customEntry = nil
        super.init(frame: .zero)
        setupCommon(name: catalog.displayName, iconName: catalog.iconID, bundleID: catalog.bundleIDs.first,
                    tagText: detected ? "Detected" : nil, tagIsEmerald: detected)

        for p in catalog.presets {
            tierPopup.addItem(withTitle: p.label)
        }
        tierPopup.addItem(withTitle: "Custom $/mo…")
        tierPopup.addItem(withTitle: "Annual $/yr…")
        tierPopup.target = self
        tierPopup.action = #selector(tierChanged)

        if let cur = current, cur.monthlyUSD > 0 {
            if let idx = catalog.presets.firstIndex(where: { abs($0.monthlyUSD - cur.monthlyUSD) < 0.01 && $0.label == cur.tierLabel }) {
                tierPopup.selectItem(at: idx)
                customAmountField.stringValue = String(format: "%.0f", cur.monthlyUSD)
                customAmountField.isEditable = false
                customAmountField.isSelectable = false
                customAmountField.textColor = TB.muted
            } else {
                let yearly = cur.tierLabel == "Annual"
                unit.stringValue = yearly ? "/yr" : "/mo"
                tierPopup.selectItem(at: catalog.presets.count + (yearly ? 1 : 0))
                customAmountField.stringValue = String(format:"%.2f",cur.monthlyUSD * (yearly ? 12 : 1))
                customAmountField.isEditable = true
                customAmountField.isSelectable = true
                customAmountField.textColor = TB.ink
            }
        } else {
            tierPopup.selectItem(at: 0)
            customAmountField.stringValue = "0"
            customAmountField.isEditable = false
            customAmountField.isSelectable = false
            customAmountField.textColor = TB.muted
        }
    }

    init(customEntry: SubscriptionLedger.Entry) {
        self.catalogApp = nil
        self.customEntry = customEntry
        super.init(frame: .zero)
        setupCommon(name: customEntry.name, iconName: customEntry.name, bundleID: nil,
                    tagText: "Custom", tagIsEmerald: false)
        tierPopup.isHidden = true
        customAmountField.stringValue = String(format: "%.2f", customEntry.monthlyUSD)
        customAmountField.isEditable = true
        customAmountField.isSelectable = true
        customAmountField.textColor = TB.ink

        let rm = PillButton(title: "×", fill: .clear, ink: TB.muted, hoverFill: TB.hoverFill, corner: 6, height: 22, axLabel: "Remove \(customEntry.name)")
        rm.widthAnchor.constraint(equalToConstant: 24).isActive = true
        rm.onPress = { [weak self] in
            guard let id = self?.customEntry?.id else { return }
            SubscriptionLedger.shared.removeCustomSubscription(id: id)
        }
        removeButton = rm
        if let stack = subviews.first as? NSStackView {
            stack.addArrangedSubview(rm)
        }
    }

    required init?(coder: NSCoder) { fatalError("unsupported") }

    private func setupCommon(name: String, iconName: String, bundleID: String?, tagText: String?, tagIsEmerald: Bool) {
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.backgroundColor = (TB.isLight ? NSColor.black.withAlphaComponent(0.025) : NSColor.white.withAlphaComponent(0.035)).cgColor

        let resolved = AppIconLibrary.shared.resolve(name: iconName, bundleID: bundleID)
        badge.image = resolved.image
        badge.monogram = resolved.monogram
        badge.ringState = tagIsEmerald ? .running : .idle

        titleLabel.font = TB.sans(12, .semibold)
        titleLabel.textColor = TB.ink
        titleLabel.stringValue = name
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        tagBox.translatesAutoresizingMaskIntoConstraints = false
        tagBox.wantsLayer = true
        tagBox.layer?.cornerRadius = 5
        tagBox.layer?.borderWidth = 1
        tagPill.translatesAutoresizingMaskIntoConstraints = false
        tagPill.font = TB.sans(9.5, .semibold)
        tagBox.addSubview(tagPill)
        NSLayoutConstraint.activate([
            tagPill.leadingAnchor.constraint(equalTo: tagBox.leadingAnchor, constant: 5),
            tagPill.trailingAnchor.constraint(equalTo: tagBox.trailingAnchor, constant: -5),
            tagPill.topAnchor.constraint(equalTo: tagBox.topAnchor, constant: 2),
            tagPill.bottomAnchor.constraint(equalTo: tagBox.bottomAnchor, constant: -2),
        ])
        if let tagText {
            tagPill.stringValue = tagText
            let c = tagIsEmerald ? TB.emerald : TB.accentText
            tagPill.textColor = c
            tagBox.layer?.backgroundColor = c.withAlphaComponent(TB.isLight ? 0.10 : 0.20).cgColor
            tagBox.layer?.borderColor = c.withAlphaComponent(0.35).cgColor
        } else {
            tagBox.isHidden = true
        }

        tierPopup.translatesAutoresizingMaskIntoConstraints = false
        tierPopup.controlSize = .small
        tierPopup.widthAnchor.constraint(equalToConstant: 162).isActive = true

        let dollar = TB.label("$", size: 11, color: TB.muted, weight: .medium, mono: true)
        customAmountField.translatesAutoresizingMaskIntoConstraints = false
        customAmountField.font = TB.mono(11.5, .semibold)
        customAmountField.alignment = .right
        customAmountField.isBezeled = true
        customAmountField.bezelStyle = .roundedBezel
        customAmountField.controlSize = .small
        customAmountField.delegate = self
        customAmountField.widthAnchor.constraint(equalToConstant: 56).isActive = true

        let perMo = unit
        let row = NSStackView(views: [badge, titleLabel, tagBox, TB.spacer(), tierPopup, dollar, customAmountField, perMo])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 40),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @objc private func tierChanged() {
        guard let cat = catalogApp else { return }
        let idx = tierPopup.indexOfSelectedItem
        unit.stringValue = idx > cat.presets.count ? "/yr" : "/mo"
        if idx >= 0 && idx < cat.presets.count {
            let p = cat.presets[idx]
            customAmountField.stringValue = String(format: "%.0f", p.monthlyUSD)
            customAmountField.isEditable = false
            customAmountField.isSelectable = false
            customAmountField.textColor = TB.muted
            if p.monthlyUSD > 0 { SubscriptionLedger.shared.setEnabled(true) }
            SubscriptionLedger.shared.setCatalogSubscription(id: cat.id, tierLabel: p.label, monthlyUSD: p.monthlyUSD)
        } else {
            customAmountField.isEditable = true
            customAmountField.isSelectable = true
            customAmountField.textColor = TB.ink
            let monthly = SubscriptionLedger.shared.entry(forCatalogID:cat.id)?.monthlyUSD ?? 0
            let yearly = idx > cat.presets.count
            customAmountField.stringValue = String(format:"%.2f",monthly * (yearly ? 12 : 1))
            if monthly > 0 {
                SubscriptionLedger.shared.setEnabled(true)
                SubscriptionLedger.shared.setCatalogSubscription(id: cat.id, tierLabel: yearly ? "Annual" : "Custom", monthlyUSD: monthly)
            }
            window?.makeFirstResponder(customAmountField)
        }
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        let clean = customAmountField.stringValue.replacingOccurrences(of: "[^0-9.]", with: "", options: .regularExpression)
        guard let val = Double(clean), val.isFinite, val >= 0 else { return }
        if let cat = catalogApp {
            let yearly = tierPopup.indexOfSelectedItem > cat.presets.count
            if val > 0 { SubscriptionLedger.shared.setEnabled(true) }
            SubscriptionLedger.shared.setCatalogSubscription(id:cat.id,tierLabel:yearly ? "Annual" : "Custom",monthlyUSD:yearly ? val/12 : val)
        } else if let ce = customEntry {
            if val <= 0 {
                SubscriptionLedger.shared.removeCustomSubscription(id: ce.id)
            } else {
                SubscriptionLedger.shared.updateCustomSubscription(id: ce.id, monthlyUSD: val)
            }
        }
    }
}

/// Optional Subscriptions & Monthly Budget configuration view in Preferences.
final class SubscriptionConicDialView: NSView {
    var subscriptionsUSD: Double = 0 { didSet { needsDisplay = true } }
    var meteredUSD: Double = 0 { didSet { needsDisplay = true } }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 88).isActive = true
        heightAnchor.constraint(equalToConstant: 88).isActive = true
    }
    required init?(coder: NSCoder) { fatalError("unsupported") }

    override func draw(_ dirtyRect: NSRect) {
        let total = max(0.01, subscriptionsUSD + meteredUSD)
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let radius = min(bounds.width, bounds.height) * 0.5 - 8
        let lineW: CGFloat = 10

        let track = NSBezierPath(ovalIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
        track.lineWidth = lineW
        TB.wash.setStroke()
        track.stroke()

        let subFrac = CGFloat(min(1.0, max(0.0, subscriptionsUSD / total)))
        let startDeg: CGFloat = 90
        if subFrac > 0.005 {
            let endDeg = startDeg - 360 * subFrac
            let p = NSBezierPath()
            p.appendArc(withCenter: center, radius: radius, startAngle: startDeg, endAngle: endDeg, clockwise: true)
            p.lineWidth = lineW
            p.lineCapStyle = .round
            TB.accent.setStroke()
            p.stroke()
        }
        let metFrac = CGFloat(min(1.0 - subFrac, max(0.0, meteredUSD / total)))
        if metFrac > 0.005 {
            let metStart = startDeg - 360 * subFrac
            let metEnd = metStart - 360 * metFrac
            let p = NSBezierPath()
            p.appendArc(withCenter: center, radius: radius, startAngle: metStart, endAngle: metEnd, clockwise: true)
            p.lineWidth = lineW
            p.lineCapStyle = .round
            TB.hex(0x60BEFD).setStroke()
            p.stroke()
        }

        let txt = compactMoney(subscriptionsUSD + meteredUSD)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: TB.mono(11.5, .bold),
            .foregroundColor: TB.ink
        ]
        let sz = (txt as NSString).size(withAttributes: attrs)
        (txt as NSString).draw(at: CGPoint(x: center.x - sz.width / 2, y: center.y - sz.height / 2 + 4), withAttributes: attrs)
        let subAttrs: [NSAttributedString.Key: Any] = [
            .font: TB.sans(8.5, .medium),
            .foregroundColor: TB.muted
        ]
        let subSz = ("/mo" as NSString).size(withAttributes: subAttrs)
        ("/mo" as NSString).draw(at: CGPoint(x: center.x - subSz.width / 2, y: center.y - sz.height / 2 - 8), withAttributes: subAttrs)
    }
}

final class SubscriptionBudgetPrefsView: NSView, NSTextFieldDelegate {
    private let conicDial = SubscriptionConicDialView()
    var meteredSpendProvider: (() -> Double)? {
        didSet { reloadFromLedger() }
    }
    private let filter = NSSegmentedControl(labels:["My plans","All services"],trackingMode:.selectOne,target:nil,action:nil)
    private let enableCheck = NSButton(checkboxWithTitle: "Track monthly AI subscriptions & personal budget", target: nil, action: nil)
    private let capField = NSTextField(string: "")
    private let summaryPill = NSTextField(labelWithString: "")
    private let listScroll = NSScrollView()
    private let listDoc = FlippedStackContainerView()
    private let listStack = NSStackView()
    private let customNameField = NSTextField(string: "")
    private let customPriceField = NSTextField(string: "")
    private var addButton: PillButton!
    private var resetButton: PillButton!
    private var subObserver: NSObjectProtocol?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        buildUI()
        reloadFromLedger()
        subObserver = NotificationCenter.default.addObserver(forName: .tokenBurnSubscriptionsDidChange, object: nil, queue: .main) { [weak self] _ in
            self?.reloadFromLedger()
        }
    }
    required init?(coder: NSCoder) { fatalError("unsupported") }
    deinit {
        if let obs = subObserver { NotificationCenter.default.removeObserver(obs) }
    }

    private func buildUI() {
        let topCard = CardView(edge: 12, spacing: 8)
        enableCheck.target = self
        enableCheck.action = #selector(toggleEnabled)
        enableCheck.font = TB.sans(12.5, .semibold)

        let note = TB.label("Choose a tier or enter your own monthly or annual fee. Detection identifies apps only.",
                            size: 10.5, color: TB.muted)
        note.usesSingleLineMode = false
        note.lineBreakMode = .byWordWrapping

        let capLabel = TB.label("Monthly total cap (optional):", size: 11.5, color: TB.ink, weight: .medium)
        let dollar = TB.label("$", size: 11.5, color: TB.muted, weight: .medium, mono: true)
        capField.translatesAutoresizingMaskIntoConstraints = false
        capField.placeholderString = "e.g. 300"
        capField.font = TB.mono(11.5, .semibold)
        capField.alignment = .right
        capField.delegate = self
        capField.widthAnchor.constraint(equalToConstant: 82).isActive = true
        let perMo = TB.label("/mo", size: 11, color: TB.muted, mono: true)

        summaryPill.font = TB.mono(11, .semibold)
        summaryPill.textColor = TB.accentText
        summaryPill.alignment = .right

        let capRow = NSStackView(views: [capLabel, dollar, capField, perMo, TB.spacer(), summaryPill])
        capRow.orientation = .horizontal
        capRow.alignment = .centerY
        capRow.spacing = 5

        filter.selectedSegment = SubscriptionLedger.shared.state.entries.isEmpty ? 1 : 0
        filter.target = self
        filter.action = #selector(filterChanged)
        let checkRow = NSStackView(views: [enableCheck, TB.spacer(), filter])
        checkRow.orientation = .horizontal
        checkRow.alignment = .centerY
        note.alignment = .left

        let leftCol = NSStackView(views: [checkRow, note, capRow])
        leftCol.orientation = .vertical
        leftCol.alignment = .leading
        leftCol.spacing = 6

        let topRow = NSStackView(views: [conicDial, leftCol])
        topRow.orientation = .horizontal
        topRow.alignment = .centerY
        topRow.spacing = 14

        topCard.stack.alignment = .leading
        topCard.stack.addArrangedSubview(topRow)
        topRow.widthAnchor.constraint(equalTo: topCard.stack.widthAnchor).isActive = true
        checkRow.widthAnchor.constraint(equalTo: leftCol.widthAnchor).isActive = true
        note.widthAnchor.constraint(equalTo: leftCol.widthAnchor).isActive = true
        capRow.widthAnchor.constraint(equalTo: leftCol.widthAnchor).isActive = true

        // Scrollable catalog + custom subscriptions list
        let listFrame = NSView()
        listFrame.translatesAutoresizingMaskIntoConstraints = false
        listFrame.wantsLayer = true
        listFrame.layer?.cornerRadius = 12
        listFrame.layer?.borderWidth = 1
        listFrame.layer?.borderColor = TB.line.cgColor
        listFrame.layer?.backgroundColor = TB.card.cgColor

        listStack.orientation = .vertical
        listStack.alignment = .leading
        listStack.spacing = 4
        listStack.translatesAutoresizingMaskIntoConstraints = false

        listDoc.translatesAutoresizingMaskIntoConstraints = false
        listDoc.addSubview(listStack)

        listScroll.translatesAutoresizingMaskIntoConstraints = false
        listScroll.drawsBackground = false
        listScroll.hasVerticalScroller = true
        listScroll.autohidesScrollers = true
        listScroll.borderType = .noBorder
        listScroll.documentView = listDoc
        listFrame.addSubview(listScroll)

        NSLayoutConstraint.activate([
            listFrame.heightAnchor.constraint(equalToConstant: 248),
            listScroll.leadingAnchor.constraint(equalTo: listFrame.leadingAnchor, constant: 6),
            listScroll.trailingAnchor.constraint(equalTo: listFrame.trailingAnchor, constant: -6),
            listScroll.topAnchor.constraint(equalTo: listFrame.topAnchor, constant: 6),
            listScroll.bottomAnchor.constraint(equalTo: listFrame.bottomAnchor, constant: -6),
            listStack.leadingAnchor.constraint(equalTo: listDoc.leadingAnchor),
            listStack.trailingAnchor.constraint(equalTo: listDoc.trailingAnchor),
            listStack.topAnchor.constraint(equalTo: listDoc.topAnchor),
            listStack.bottomAnchor.constraint(equalTo: listDoc.bottomAnchor),
            listDoc.widthAnchor.constraint(equalTo: listScroll.contentView.widthAnchor),
        ])

        // Bottom Add Custom Subscription row
        let addCard = CardView(edge: 10, spacing: 6)
        customNameField.translatesAutoresizingMaskIntoConstraints = false
        customNameField.placeholderString = "Add custom tool or seat (e.g. Devin, v0, OpenRouter)"
        customNameField.target = self
        customNameField.action = #selector(submitCustomOnReturn)
        customNameField.widthAnchor.constraint(greaterThanOrEqualToConstant: 320).isActive = true

        let d2 = TB.label("$", size: 11.5, color: TB.muted, weight: .medium, mono: true)
        customPriceField.translatesAutoresizingMaskIntoConstraints = false
        customPriceField.placeholderString = "20"
        customPriceField.font = TB.mono(11.5, .semibold)
        customPriceField.alignment = .right
        customPriceField.target = self
        customPriceField.action = #selector(submitCustomOnReturn)
        customPriceField.widthAnchor.constraint(equalToConstant: 56).isActive = true

        addButton = PillButton(title: "Add", fill: TB.accent, ink: TB.accentInk, hoverFill: TB.accentHover, pressedFill: TB.accentPress, corner: 7, height: 26)
        addButton.layer?.borderColor = TB.accentBorder.cgColor
        addButton.widthAnchor.constraint(equalToConstant: 64).isActive = true
        addButton.onPress = { [weak self] in self?.addCustom() }

        resetButton = PillButton(title: "Reset", fill: .clear, ink: TB.muted, hoverFill: TB.hoverFill, corner: 7, height: 26)
        resetButton.widthAnchor.constraint(equalToConstant: 64).isActive = true
        resetButton.onPress = { SubscriptionLedger.shared.resetAll() }

        let addRow = NSStackView(views: [customNameField, d2, customPriceField, addButton, resetButton])
        addRow.orientation = .horizontal
        addRow.alignment = .centerY
        addRow.spacing = 6
        addCard.stack.alignment = .leading
        addCard.stack.addArrangedSubview(addRow)
        addRow.widthAnchor.constraint(equalTo: addCard.stack.widthAnchor).isActive = true

        let outer = NSStackView(views: [topCard, listFrame, addCard])
        outer.orientation = .vertical
        outer.alignment = .leading
        outer.spacing = 10
        outer.translatesAutoresizingMaskIntoConstraints = false
        addSubview(outer)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 628),
            topCard.widthAnchor.constraint(equalTo: outer.widthAnchor),
            listFrame.widthAnchor.constraint(equalTo: outer.widthAnchor),
            addCard.widthAnchor.constraint(equalTo: outer.widthAnchor),
            outer.leadingAnchor.constraint(equalTo: leadingAnchor),
            outer.trailingAnchor.constraint(equalTo: trailingAnchor),
            outer.topAnchor.constraint(equalTo: topAnchor),
            outer.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @objc private func filterChanged() { reloadFromLedger() }
    private func reloadFromLedger() {
        let st = SubscriptionLedger.shared.state
        enableCheck.state = st.enabled ? .on : .off
        if let cap = st.monthlyCapUSD, cap > 0 {
            capField.stringValue = String(format: "%.2f", cap)
        } else {
            capField.stringValue = ""
        }
        let activeSubs = SubscriptionLedger.shared.activeMonthlySubscriptionsUSD
        conicDial.subscriptionsUSD = st.enabled ? activeSubs : 0
        conicDial.meteredUSD = st.enabled ? (meteredSpendProvider?() ?? 0) : 0
        if st.enabled {
            var parts = ["\(compactMoney(activeSubs))/mo subs"]
            if let cap = st.monthlyCapUSD, cap > 0 {
                parts.append("\(compactMoney(cap))/mo cap")
            }
            summaryPill.stringValue = parts.joined(separator: " · ")
            summaryPill.textColor = TB.accentText
        } else {
            summaryPill.stringValue = "Off — using LiteLLM /key/info only"
            summaryPill.textColor = TB.muted
        }

        for v in listStack.arrangedSubviews {
            listStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }

        let sortedCatalog = SubscriptionLedger.catalogApps.sorted { a, b in
            let active = Set(st.entries.map { $0.id })
            if active.contains(a.id) != active.contains(b.id) { return active.contains(a.id) }
            let da = SubscriptionLedger.shared.isDetectedOnMac(a)
            let db = SubscriptionLedger.shared.isDetectedOnMac(b)
            if da != db { return da && !db }
            return false
        }
        for cat in sortedCatalog {
            if filter.selectedSegment == 0 && !st.entries.contains(where:{$0.id == cat.id}) { continue }
            let detected = SubscriptionLedger.shared.isDetectedOnMac(cat)
            let cur = SubscriptionLedger.shared.entry(forCatalogID: cat.id)
            let row = SubscriptionRowView(catalog: cat, detected: detected, current: cur)
            listStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: listStack.widthAnchor).isActive = true
        }
        for custom in st.entries where custom.isCustomApp {
            let row = SubscriptionRowView(customEntry: custom)
            listStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: listStack.widthAnchor).isActive = true
        }
    }

    @objc private func toggleEnabled() {
        SubscriptionLedger.shared.setEnabled(enableCheck.state == .on)
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard (obj.object as? NSTextField) === capField else { return }
        let raw = capField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.isEmpty {
            SubscriptionLedger.shared.setMonthlyCap(nil)
            return
        }
        let clean = raw.replacingOccurrences(of: "[^0-9.]", with: "", options: .regularExpression)
        if let val = Double(clean), val > 0 {
            SubscriptionLedger.shared.setEnabled(true)
            SubscriptionLedger.shared.setMonthlyCap(val)
        } else {
            reloadFromLedger()
        }
    }

    @objc private func submitCustomOnReturn() { addCustom() }

    private func addCustom() {
        let nm = customNameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let clean = customPriceField.stringValue.replacingOccurrences(of: "[^0-9.]", with: "", options: .regularExpression)
        let price = Double(clean) ?? 0
        guard !nm.isEmpty, price > 0 else { return }
        SubscriptionLedger.shared.setEnabled(true)
        SubscriptionLedger.shared.addCustomSubscription(name: nm, monthlyUSD: price)
        customNameField.stringValue = ""
        customPriceField.stringValue = ""
    }
}

// MARK: - Preferences editor (staged; nothing applies until Save)

/// Non-modal preferences window behind the popover's "Prefs…" button. Keeps STAGED
/// copies of every setting: nothing is written to UserDefaults until Save, and Save
/// stays disabled while the staged base URL fails Config.validateBaseURL. The staged
/// env file is checked for a LITELLM_API_KEY entry, and "Test Connection" probes the
/// staged base URL with one authenticated GET before anything is saved. Any feedback
/// that could otherwise echo the key renders only "sk-***" — the key is never
/// displayed, logged, or stored by this editor. The AppDelegate retains the editor
/// while the window is open (cleared on windowWillClose), so the dark window stays
/// live after the popover that opened it is dismissed.
final class PrefsEditor: NSObject, NSTextFieldDelegate, NSWindowDelegate {
    /// Called on the main thread after a successful Save.
    var onApply: (() -> Void)?
    /// Called on the main thread when the window closes (Save, Cancel, or ⌘W).
    var onClose: (() -> Void)?
    /// Prefs now owns the toggles that used to crowd the popover footer.
    var onLaunchAtLogin: ((Bool) -> Void)?
    var onOpenNotifications: (() -> Void)?
    var onRevealHistory: (() -> Void)?
    var meteredSpendProvider: (() -> Double)?

    private var spikeCheck: NSButton!
    private var loginCheck: NSButton!
    private var enhancedCheck: NSButton!
    private var notchCheck: NSButton!
    private var window: NSWindow!
    private var baseURLField: NSTextField!
    private var apiKeyField: NSSecureTextField!
    private var envFileField: NSTextField!
    private var statusField: NSTextField!
    private var themePopup: NSPopUpButton!
    private var scopePopup: NSPopUpButton!
    private var saveButton: NSButton!
    private var testButton: NSButton!
    private var tabSegment: NSSegmentedControl!
    private var generalContainer: NSView!
    private var logosPickerView: AppLogoPickerView!
    private var subscriptionsView: SubscriptionBudgetPrefsView!
    private var rootContentView: NSView!
    private var activeTabIndex = 0
    private var probing = false
    private lazy var probeSession: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 8
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: c)
    }()
    deinit { probeSession.finishTasksAndInvalidate() }

    func bringToFront() {
        guard let window else { return }
        TB.activateWindow(window)
    }

    func run(show: Bool = true, initialTab: Int = 0) {
        activeTabIndex = initialTab
        let baseURLLabel = TB.label("LiteLLM Base URL:", size: 12, color: TB.ink)
        baseURLField = NSTextField(string: Config.defaults.string(forKey: "baseURL") ?? "")
        baseURLField.placeholderString = "LiteLLM base URL (default: \(Config.autoDetectedBaseURL))"
        baseURLField.delegate = self
        baseURLField.widthAnchor.constraint(greaterThanOrEqualToConstant: 290).isActive = true
        baseURLField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let apiKeyLabel = TB.label("API Key:", size: 12, color: TB.ink)
        apiKeyField = NSSecureTextField(string: "")
        apiKeyField.placeholderString = Config.apiKey() != nil
            ? "Loaded ✓ — paste sk-... to update ~/.config/tokenburn/.env"
            : "Paste sk-... key (saves 0600 to ~/.config/tokenburn/.env)"
        apiKeyField.delegate = self
        apiKeyField.widthAnchor.constraint(greaterThanOrEqualToConstant: 290).isActive = true
        apiKeyField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let envLabel = TB.label("Env File (optional):", size: 12, color: TB.ink)
        envFileField = NSTextField(string: Config.defaults.string(forKey: "envFile") ?? "")
        envFileField.placeholderString = "Env file with LITELLM_API_KEY (e.g. ~/.env or ~/.litellm/.env)"
        envFileField.delegate = self
        envFileField.widthAnchor.constraint(greaterThanOrEqualToConstant: 180).isActive = true
        envFileField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let choose = NSButton(title: "Choose…", target: self, action: #selector(chooseEnvFile))
        choose.bezelStyle = .rounded
        let themeLabel = TB.label("Theme:", size: 12, color: TB.ink)
        themePopup = NSPopUpButton(frame: .zero, pullsDown: false)
        themePopup.addItems(withTitles: TBTheme.allCases.map { $0.displayName })
        themePopup.selectItem(at: TBTheme.allCases.firstIndex(of: TBTheme.stored) ?? 0)
        themePopup.setAccessibilityLabel("Popover theme")
        let scopeLabel = TB.label("Proxy Scope:", size: 12, color: TB.ink)
        scopePopup = NSPopUpButton(frame: .zero, pullsDown: false)
        scopePopup.addItems(withTitles: Config.ProxyScope.allCases.map { $0.displayName })
        scopePopup.selectItem(at: Config.ProxyScope.allCases.firstIndex(of: Config.ProxyScope.stored) ?? 0)
        scopePopup.setAccessibilityLabel("Proxy log scope")
        let alertsLabel = TB.label("Alerts:", size: 12, color: TB.ink)
        spikeCheck = NSButton(checkboxWithTitle: "Burn-spike alerts", target: nil, action: nil)
        spikeCheck.state = Self.currentSpikeAlerts ? .on : .off
        let notifButton = NSButton(title: "Notification Settings…", target: self, action: #selector(openNotifs))
        notifButton.bezelStyle = .rounded
        let startupLabel = TB.label("Startup:", size: 12, color: TB.ink)
        loginCheck = NSButton(checkboxWithTitle: "Launch TokenBurn at login", target: nil, action: nil)
        loginCheck.state = SMAppService.mainApp.status == .enabled ? .on : .off
        let styleLabel = TB.label("Style:", size: 12, color: TB.ink)
        enhancedCheck = NSButton(checkboxWithTitle: "Enhanced card glow", target: nil, action: nil)
        enhancedCheck.state = TB.enhanced ? .on : .off
        let islandLabel = TB.label("Island:", size: 12, color: TB.ink)
        notchCheck = NSButton(checkboxWithTitle: "Dynamic Island (notch pill)", target: nil, action: nil)
        notchCheck.state = Config.defaults.bool(forKey: Config.notchKey) ? .on : .off
        let dataLabel = TB.label("Data:", size: 12, color: TB.ink)
        let historyButton = NSButton(title: "Reveal History File", target: self, action: #selector(revealHistory))
        historyButton.bezelStyle = .rounded
        statusField = NSTextField(labelWithString: "")
        statusField.usesSingleLineMode = false
        statusField.lineBreakMode = .byWordWrapping
        statusField.textColor = TB.muted
        statusField.font = TB.sans(11)
        statusField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        testButton = NSButton(title: "Test Connection", target: self, action: #selector(testConnection))
        testButton.bezelStyle = .rounded
        let revert = NSButton(title: "Revert", target: self, action: #selector(revertStaged))
        revert.bezelStyle = .rounded
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancelStaged))
        cancel.bezelStyle = .rounded
        cancel.keyEquivalent = "\u{1b}"
        saveButton = NSButton(title: "Save", target: self, action: #selector(saveStaged))
        saveButton.bezelStyle = .rounded
        saveButton.keyEquivalent = "\r"
        let buttonSpacer = TB.spacer()
        let buttonRow = NSStackView(views: [testButton, buttonSpacer, revert, cancel, saveButton])
        buttonRow.orientation = .horizontal
        buttonRow.spacing = 6

        func fieldRow(_ label: NSTextField, _ views: [NSView]) -> NSStackView {
            label.setContentCompressionResistancePriority(.required, for: .horizontal)
            label.alignment = .right
            label.widthAnchor.constraint(equalToConstant: 120).isActive = true
            let row = NSStackView(views: [label] + views)
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 6
            return row
        }
        let stack = NSStackView(views: [
            fieldRow(baseURLLabel, [baseURLField]),
            fieldRow(apiKeyLabel, [apiKeyField]),
            fieldRow(envLabel, [envFileField, choose]),
            fieldRow(themeLabel, [themePopup, TB.spacer()]),
            fieldRow(scopeLabel, [scopePopup, TB.spacer()]),
            fieldRow(alertsLabel, [spikeCheck, TB.spacer(), notifButton]),
            fieldRow(styleLabel, [enhancedCheck, TB.spacer()]),
            fieldRow(islandLabel, [notchCheck, TB.spacer()]),
            fieldRow(startupLabel, [loginCheck, TB.spacer()]),
            fieldRow(dataLabel, [historyButton, TB.spacer()]),
            statusField,
            buttonRow,
        ])
        stack.orientation = .vertical
        stack.alignment = .width
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false

        tabSegment = NSSegmentedControl(labels: ["General", "Applications & Logos", "Subscriptions & Budget"], trackingMode: .selectOne, target: self, action: #selector(tabSwitched))
        tabSegment.selectedSegment = initialTab
        tabSegment.translatesAutoresizingMaskIntoConstraints = false
        let tabRow = NSStackView(views: [TB.spacer(), tabSegment, TB.spacer()])
        tabRow.orientation = .horizontal
        tabRow.alignment = .centerY

        generalContainer = NSView()
        generalContainer.translatesAutoresizingMaskIntoConstraints = false
        generalContainer.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: generalContainer.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: generalContainer.trailingAnchor),
            stack.topAnchor.constraint(equalTo: generalContainer.topAnchor),
            stack.bottomAnchor.constraint(equalTo: generalContainer.bottomAnchor),
        ])

        logosPickerView = AppLogoPickerView()
        subscriptionsView = SubscriptionBudgetPrefsView()
        subscriptionsView.meteredSpendProvider = meteredSpendProvider

        let autoNote = TB.label("Changes on this tab save automatically.", size: 11, color: TB.muted)
        let doneBtn = NSButton(title: "Done", target: self, action: #selector(doneImmediateTabs))
        doneBtn.bezelStyle = .rounded
        doneBtn.keyEquivalent = "\r"
        let immediateFooter = NSStackView(views: [autoNote, TB.spacer(), doneBtn])
        immediateFooter.orientation = .horizontal
        immediateFooter.alignment = .centerY
        immediateFooter.translatesAutoresizingMaskIntoConstraints = false

        let masterStack = NSStackView(views: [tabRow, generalContainer, logosPickerView, subscriptionsView, immediateFooter])
        masterStack.orientation = .vertical
        masterStack.alignment = .width
        masterStack.spacing = 12
        masterStack.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView()
        content.wantsLayer = true
        content.layer?.backgroundColor = (TB.isLiteLLM ? (TB.isLight ? TB.hex(0xf6f8fc) : TB.hex(0x080809)) : TB.panel).cgColor
        content.appearance = NSAppearance(named: TB.isLight ? .aqua : .darkAqua)
        content.addSubview(masterStack)
        NSLayoutConstraint.activate([
            masterStack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            masterStack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            masterStack.topAnchor.constraint(equalTo: content.topAnchor, constant: 14),
            masterStack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),
        ])
        rootContentView = content

        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 660, height: 470),
                          styleMask: [.titled, .closable],
                          backing: .buffered, defer: false)
        window.title = "TokenBurn Preferences"
        // PrefsEditor owns this window through ARC, including during performClose.
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: TB.isLight ? .aqua : .darkAqua)
        window.backgroundColor = TB.isLiteLLM ? (TB.isLight ? TB.hex(0xf6f8fc) : TB.hex(0x080809)) : TB.panel
        window.contentView = content
        window.delegate = self
        applyTabVisibility(resizeWindow: true, centerWindow: true)
        window.initialFirstResponder = initialTab == 0 ? baseURLField : nil
        if show {
            TB.activateWindow(window)
        }
        refreshStatus()
    }

    func selectTab(_ index: Int) {
        let clamped = max(0, min(2, index))
        activeTabIndex = clamped
        guard let seg = tabSegment,
              generalContainer != nil,
              logosPickerView != nil,
              subscriptionsView != nil,
              rootContentView != nil else { return }
        seg.selectedSegment = clamped
        applyTabVisibility(resizeWindow: true, centerWindow: false)
    }

    @objc private func tabSwitched() {
        window?.endEditing(for: nil)
        activeTabIndex = max(0, tabSegment.selectedSegment)
        applyTabVisibility(resizeWindow: true, centerWindow: false)
    }

    @objc private func doneImmediateTabs() {
        window?.endEditing(for: nil)
        window?.performClose(nil)
    }

    private func applyTabVisibility(resizeWindow: Bool, centerWindow: Bool) {
        let onLogos = (activeTabIndex == 1)
        let onSubs = (activeTabIndex == 2)
        generalContainer.isHidden = (onLogos || onSubs)
        logosPickerView.isHidden = !onLogos
        subscriptionsView.isHidden = !onSubs
        if let f = rootContentView.subviews.first?.subviews.last, f !== subscriptionsView, f !== logosPickerView, f !== generalContainer {
            f.isHidden = !(onLogos || onSubs)
        }
        rootContentView.layoutSubtreeIfNeeded()
        if resizeWindow, let window {
            let fit = rootContentView.fittingSize
            let targetW: CGFloat = (onLogos || onSubs) ? max(660, ceil(fit.width)) : max(540, ceil(fit.width))
            let targetH: CGFloat = max(200, ceil(fit.height))
            let oldFrame = window.frame
            var newFrame = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: targetW, height: targetH))
            newFrame.origin.x = round(oldFrame.midX - newFrame.width / 2)
            newFrame.origin.y = oldFrame.maxY - newFrame.height
            window.setFrame(newFrame, display: true)
            if centerWindow { window.center() }
        }
    }

    /// Design-QA: renders the (never-shown) Prefs window to a 2× Retina PNG.
    func snapshot(to path: String, initialTab: Int = 0) -> Bool {
        run(show: false, initialTab: initialTab)
        guard let view = window.contentView else { return false }
        view.layoutSubtreeIfNeeded()
        view.display()
        return writeRetinaPNG(view, to: path)
    }

    static var currentSpikeAlerts: Bool {
        Config.defaults.object(forKey: Config.spikeAlertsKey) == nil
            || Config.defaults.bool(forKey: Config.spikeAlertsKey)
    }

    @objc private func openNotifs() { onOpenNotifications?() }
    @objc private func revealHistory() { onRevealHistory?() }

    // MARK: staged state

    /// The staged env-file path, tilde-expanded; an empty field means the live/default file.
    private var stagedEnvPath: String {
        let s = envFileField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? Config.envFile : Config.expandPath(s)
    }

    /// Key resolution mirroring Config.apiKey(): direct pasted key first, then staged file,
    /// then default envFile (only when no custom envFile path was typed), then process environment.
    private func stagedKey() -> String? {
        let pasted = apiKeyField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !pasted.isEmpty { return pasted }
        let path = envFileField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !path.isEmpty {
            return Config.keyFromFile(Config.expandPath(path))
                ?? ProcessInfo.processInfo.environment["LITELLM_API_KEY"]
                ?? ProcessInfo.processInfo.environment["LITELLM_MASTER_KEY"]
                ?? ProcessInfo.processInfo.environment["OPENAI_API_KEY"]
        }
        return Config.apiKey()
    }

    /// Full check of the staged values: save gate + human-readable status.
    private func refreshStatus() {
        let (url, reason) = Config.validateBaseURL(baseURLField.stringValue)
        saveButton?.isEnabled = (url != nil)
        var parts: [String] = []
        if let r = reason { parts.append(r) }
        let pasted = apiKeyField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let typedURL = baseURLField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let typedEnv = envFileField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !pasted.isEmpty {
            parts.append("API key staged — Save writes it (0600) to ~/.config/tokenburn/.env.")
        } else if !Config.hasConfiguredProxy && typedURL.isEmpty && typedEnv.isEmpty {
            parts.append("Local-only mode active (Antigravity / Claude / Codex). Optional: enter a LiteLLM URL & key above.")
        } else if !typedEnv.isEmpty && !FileManager.default.fileExists(atPath: stagedEnvPath) && stagedKey() == nil {
            parts.append("Env file not found — paste an API key above or choose an existing .env file.")
        } else if !typedEnv.isEmpty && !Config.envFileHasAPIKey(stagedEnvPath) && stagedKey() == nil {
            parts.append("No LITELLM_API_KEY in \(stagedEnvPath) — paste an API key above.")
        } else if stagedKey() == nil {
            parts.append("Paste a LiteLLM sk-... API key above or choose an existing .env file.")
        } else if typedURL.isEmpty, let origin = Config.discoveredOrigin {
            parts.append("Auto-detected LiteLLM proxy from \(origin) ✓")
        }
        if parts.isEmpty { parts.append("Ready — Save applies the staged values.") }
        statusField.stringValue = parts.joined(separator: " ")
        postStatusChanged()
    }

    private func postStatusChanged() {
        NSAccessibility.post(element: statusField!, notification: .valueChanged)
    }

    // MARK: field feedback

    func controlTextDidChange(_ obj: Notification) {
        let field = obj.object as? NSTextField
        if field === apiKeyField {
            refreshStatus()
            return
        }
        guard field === baseURLField else { return }
        // Cheap path while typing: validate the URL only, no file reads.
        let (url, reason) = Config.validateBaseURL(baseURLField.stringValue)
        saveButton?.isEnabled = (url != nil)
        statusField.stringValue = reason ?? "Ready — Save applies the staged values."
        postStatusChanged()
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        refreshStatus()
    }

    // MARK: actions

    /// Restores the staged values from the live config.
    @objc private func revertStaged() {
        baseURLField.stringValue = Config.defaults.string(forKey: "baseURL") ?? ""
        apiKeyField.stringValue = ""
        envFileField.stringValue = Config.defaults.string(forKey: "envFile") ?? ""
        themePopup.selectItem(at: TBTheme.allCases.firstIndex(of: TBTheme.stored) ?? 0)
        scopePopup.selectItem(at: Config.ProxyScope.allCases.firstIndex(of: Config.ProxyScope.stored) ?? 0)
        spikeCheck.state = Self.currentSpikeAlerts ? .on : .off
        loginCheck.state = SMAppService.mainApp.status == .enabled ? .on : .off
        enhancedCheck.state = TB.enhanced ? .on : .off
        notchCheck.state = Config.defaults.bool(forKey: Config.notchKey) ? .on : .off
        refreshStatus()
    }

    /// Cancel: discards the staged values and closes the (non-modal) window.
    @objc private func cancelStaged() {
        window.performClose(nil)
    }

    /// Save: validates once more, applies, and closes the (non-modal) window.
    @objc private func saveStaged() {
        let (url, reason) = Config.validateBaseURL(baseURLField.stringValue)
        guard url != nil else {
            statusField.stringValue = reason ?? "Fix the base URL before saving."
            postStatusChanged()
            return
        }
        apply()
        window.performClose(nil)
    }

    /// The AppDelegate clears its retained editor when the window goes away.
    func windowWillClose(_ notification: Notification) {
        window.endEditing(for: nil)
        window.delegate = nil
        onClose?()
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
        guard let base = staged.isEmpty ? Config.autoDetectedBaseURL : url, !base.isEmpty else {
            statusField.stringValue = reason ?? "Fix the base URL before testing."
            return
        }
        guard let key = stagedKey() else {
            statusField.stringValue = "No API key found — paste your sk-... key above or pick a .env file."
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
        } else if code == 401 {
            statusField.stringValue = "Auth rejected (HTTP 401) — the key was not accepted (sk-***)"
        } else if code == 403 {
            statusField.stringValue = "Permission denied (HTTP 403) — virtual key needs get_spend_routes permission (sk-***)"
        } else if code == 404 {
            statusField.stringValue = "Endpoint not found (HTTP 404) — check the base URL."
        } else if code == 200 {
            let rows = ((try? JSONSerialization.jsonObject(with: data ?? Data())) as? [String: Any])
                .flatMap { $0["data"] as? [[String: Any]] }?.count ?? 0
            statusField.stringValue = "Connected — HTTP 200, \(rows) log row(s) visible."
        } else {
            statusField.stringValue = "Test failed: HTTP \(code)"
        }
        postStatusChanged()
    }

    // MARK: apply

    /// Save: writes the staged values (base URL in canonical form) and notifies the host.
    private func apply() {
        let (url, reason) = Config.validateBaseURL(baseURLField.stringValue)
        guard let canonical = url else {
            statusField.stringValue = reason ?? "Fix the base URL before saving."
            postStatusChanged()
            return
        }
        Config.defaults.set(canonical, forKey: "baseURL")
        let pastedKey = apiKeyField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        var chosenEnv = envFileField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !pastedKey.isEmpty {
            do {
                let written = try Config.writeAPIKeyToUserEnv(pastedKey)
                chosenEnv = written
            } catch {
                let alert = NSAlert()
                alert.messageText = "Could not save API key"
                alert.informativeText = error.localizedDescription
                alert.runModal()
                return
            }
        }
        Config.defaults.set(chosenEnv, forKey: "envFile")
        let themeIdx = themePopup.indexOfSelectedItem
        if TBTheme.allCases.indices.contains(themeIdx) {
            Config.defaults.set(TBTheme.allCases[themeIdx].rawValue, forKey: Config.themeKey)
        }
        let scopeIdx = scopePopup.indexOfSelectedItem
        if Config.ProxyScope.allCases.indices.contains(scopeIdx) {
            Config.defaults.set(Config.ProxyScope.allCases[scopeIdx].rawValue, forKey: Config.scopeKey)
        }
        Config.defaults.set(spikeCheck.state == .on, forKey: Config.spikeAlertsKey)
        Config.defaults.set(enhancedCheck.state == .on, forKey: Config.enhancedKey)
        Config.defaults.set(notchCheck.state == .on, forKey: Config.notchKey)
        onLaunchAtLogin?(loginCheck.state == .on)
        Config.invalidateKeyCache()   // new file → re-read immediately
        onApply?()
    }
}

// MARK: - Built-in local dashboard (loopback-only HTTP server)

/// The built-in web dashboard: a minimal HTTP/1.1 GET server bound strictly to the
/// loopback interface (never 0.0.0.0), preferring port 48321 and falling back to an
/// ephemeral port when that is taken. NWListener rejects this pinned
/// requiredLocalEndpoint bind on some macOS versions (EINVAL before the socket is
/// even touched), so the listener is plain Darwin sockets — AF_INET/SOCK_STREAM on
/// INADDR_LOOPBACK, SO_REUSEADDR, non-blocking, driven by DispatchSource read sources
/// (a write source only buffers a response that outgrew one write). Serves one
/// self-contained page (zero CDN, no external fonts), a JSON snapshot, and the CSV
/// history export; anything else 404s. Responses close the connection after send
/// (Connection: close), so each poll costs one fresh loopback connection — simple,
/// robust, and stateless.
final class DashboardServer {
    /// Preferred fixed port; when taken (or refused), the server falls back to an
    /// ephemeral port.
    static let preferredPort: UInt16 = 48321
    /// Request-head cap: a head larger than this is closed unanswered.
    static let maxHeadBytes = 65_536

    /// Builds a /api/stats body and hands it back asynchronously. Implementations hop
    /// to the main queue themselves — the server queue never touches app state.
    typealias StatsProvider = (@escaping (String) -> Void) -> Void
    /// Builds the CSV history body for /api/export.csv (same async contract).
    typealias CSVProvider = (@escaping (String) -> Void) -> Void

    private let statsProvider: StatsProvider
    private let csvProvider: CSVProvider
    var modeHandler: ((String) -> Void)?
    var themeHandler: ((TBTheme) -> Void)?
    var prefsHandler: ((Int) -> Void)?
    var privacyHandler: ((Bool) -> Void)?
    var detailProvider: ((String, String, @escaping (String) -> Void) -> Void)?
    private let queue = DispatchQueue(label: "tokenburn.dashboard", qos: .userInitiated)
    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var pendingReady: ((URL) -> Void)?
    private var conns: [ObjectIdentifier: Conn] = [:]
    private(set) var url: URL?
    private let csrfToken: String = {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }()
    private static let maxConcurrentConns = 32

    init(statsProvider: @escaping StatsProvider, csvProvider: @escaping CSVProvider) {
        self.statsProvider = statsProvider
        self.csvProvider = csvProvider
    }

    /// Appends focusKind/focusName to a dashboard URL as URLComponents query items, so
    /// separators inside a value (&, =, space) are percent-encoded rather than breaking
    /// the query string. Nil params return the base untouched.
    static func focusURL(base: URL, focusKind: String?, focusName: String?) -> URL {
        guard let focusKind, let focusName, var comps = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            return base
        }
        comps.queryItems = (comps.queryItems ?? []) + [
            URLQueryItem(name: "focusKind", value: focusKind),
            URLQueryItem(name: "focusName", value: focusName),
        ]
        // URLSearchParams decodes a literal plus as a space.
        comps.percentEncodedQuery = comps.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return comps.url ?? base
    }

    /// Bind loopback-only and publish `url` once ready. Safe to call repeatedly: an
    /// already-bound server reports its URL immediately; a pending bind adopts the
    /// latest `onReady`.
    func start(onReady: ((URL) -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else { return }
            if let url = self.url {
                // Same main-queue contract as bind(): consumers create their
                // NSWindow/WKWebView from this callback.
                DispatchQueue.main.async { onReady?(url) }
                return
            }
            self.pendingReady = onReady
            guard self.listenFD < 0 else { return }   // a bind attempt is in flight
            self.bind(tryPreferred: true)
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.teardownListener()
            self.pendingReady = nil
            self.conns.values.forEach { $0.close() }
            self.conns.removeAll()
            self.url = nil
        }
    }

    private func teardownListener() {
        acceptSource?.cancel()
        acceptSource = nil
        if listenFD >= 0 {
            close(listenFD)
            listenFD = -1
        }
    }

    /// Bind the preferred port; any failure (EADDRINUSE, sandbox EPERM/EINVAL) falls
    /// back to an ephemeral port. If even that cannot bind, the server stays unbound
    /// and `url` stays nil.
    private func bind(tryPreferred: Bool) {
        guard let fd = Self.makeListener(port: tryPreferred ? Self.preferredPort : 0) else {
            if tryPreferred { bind(tryPreferred: false) }
            return
        }
        listenFD = fd
        var addr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getsockname(fd, sa, &len)
            }
        }
        let port = ok == 0 ? UInt16(bigEndian: addr.sin_port) : 0
        url = URL(string: "http://127.0.0.1:\(port)/")
        installAcceptSource()
        let ready = pendingReady
        pendingReady = nil
        // Ready must fire on the main queue: consumers (the dashboard window, e2e
        // harnesses) build NSWindow/WKWebView instances there, and WebKit traps when its
        // one-time initialization runs off-main.
        if let url { DispatchQueue.main.async { ready?(url) } }
    }

    /// AF_INET/SOCK_STREAM listener on 127.0.0.1:port with SO_REUSEADDR + O_NONBLOCK.
    /// Nil on any socket failure.
    private static func makeListener(port: UInt16) -> Int32? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var yes: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)
        let bound = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 16) == 0 else {
            close(fd)
            return nil
        }
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }
        return fd
    }

    private func installAcceptSource() {
        let src = DispatchSource.makeReadSource(fileDescriptor: listenFD, queue: queue)
        src.setEventHandler { [weak self] in
            guard let self else { return }
            while self.listenFD >= 0, let cfd = Self.acceptOne(from: self.listenFD) {
                if self.conns.count >= Self.maxConcurrentConns {
                    let msg = "HTTP/1.1 429 Too Many Requests\r\nRetry-After: 1\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                    _ = msg.withCString { Darwin.write(cfd, $0, strlen($0)) }
                    Darwin.close(cfd)
                    continue
                }
                let conn = Conn(fd: cfd, queue: self.queue) { [weak self] c, method, path, headers, headOnly in
                    self?.route(c, method: method, path: path, headers: headers, headOnly: headOnly)
                } onClose: { [weak self] c in
                    self?.conns.removeValue(forKey: ObjectIdentifier(c))
                }
                self.conns[ObjectIdentifier(conn)] = conn
            }
        }
        src.resume()
        acceptSource = src
    }

    /// accept() with O_NONBLOCK semantics: nil once the backlog is drained.
    private static func acceptOne(from fd: Int32) -> Int32? {
        while true {
            let cfd = accept(fd, nil, nil)
            if cfd >= 0 { return cfd }
            if errno == EINTR { continue }
            return nil
        }
    }

    private func route(_ conn: Conn, method: String, path raw: String, headers: [String: String], headOnly: Bool = false) {
        if let fetchSite = headers["sec-fetch-site"]?.lowercased(),
           (fetchSite == "cross-site" || fetchSite == "same-site") {
            conn.send(Data("Forbidden (cross-site request rejected)\n".utf8),
                      contentType: "text/plain; charset=utf-8", status: "403 Forbidden", cacheControl: "no-store", headOnly: headOnly)
            return
        }
        let path = raw.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
            .first.map(String.init) ?? raw
        switch path {
        case "/", "/index.html":
            guard method == "GET" || method == "HEAD" else {
                conn.send(Data("Method Not Allowed\n".utf8), contentType: "text/plain; charset=utf-8", status: "405 Method Not Allowed", cacheControl: "no-store")
                return
            }
            let page = Self.page(for: TBTheme.stored).replacingOccurrences(of: "__TB_CSRF__", with: csrfToken)
            conn.send(Data(page.utf8), contentType: "text/html; charset=utf-8",
                      status: "200 OK", cacheControl: "no-store", headOnly: headOnly)
        case "/api/stats":
            guard method == "GET" || method == "HEAD" else {
                conn.send(Data("Method Not Allowed\n".utf8), contentType: "text/plain; charset=utf-8", status: "405 Method Not Allowed", cacheControl: "no-store")
                return
            }
            statsProvider { [weak self, weak conn] json in
                // The stats provider gathers state on the main queue; route the reply
                // back onto the server queue so the connection is only ever touched
                // from the queue it was started on.
                self?.queue.async { [weak conn] in
                    conn?.send(Data(json.utf8), contentType: "application/json; charset=utf-8",
                               status: "200 OK", cacheControl: "no-store", headOnly: headOnly)
                }
            }
        case "/api/detail":
            guard method == "GET" || method == "HEAD" else {
                conn.send(Data("Method Not Allowed\n".utf8), contentType: "text/plain; charset=utf-8", status: "405 Method Not Allowed", cacheControl: "no-store")
                return
            }
            let comps = URLComponents(string: "http://127.0.0.1" + raw)
            let qItems = comps?.queryItems ?? []
            let kind = qItems.first(where: { $0.name == "kind" })?.value ?? "app"
            let name = qItems.first(where: { $0.name == "name" })?.value ?? ""
            guard let provider = detailProvider else {
                conn.send(Data("{}".utf8), contentType: "application/json; charset=utf-8", status: "200 OK", cacheControl: "no-store", headOnly: headOnly)
                return
            }
            provider(kind, name) { [weak self, weak conn] json in
                self?.queue.async { [weak conn] in
                    conn?.send(Data(json.utf8), contentType: "application/json; charset=utf-8",
                               status: "200 OK", cacheControl: "no-store", headOnly: headOnly)
                }
            }
        case "/api/icon":
            guard method == "GET" || method == "HEAD" else {
                conn.send(Data("Method Not Allowed\n".utf8), contentType: "text/plain; charset=utf-8", status: "405 Method Not Allowed", cacheControl: "no-store")
                return
            }
            let comps = URLComponents(string: "http://127.0.0.1" + raw)
            let qItems = comps?.queryItems ?? []
            let idParam = qItems.first(where: { $0.name == "id" })?.value
            let nameParam = qItems.first(where: { $0.name == "name" })?.value ?? ""
            let bidParam = qItems.first(where: { $0.name == "bid" })?.value
            if let png = AppIconLibrary.shared.pngData(name: nameParam, bundleID: bidParam, id: idParam) {
                conn.send(png, contentType: "image/png", status: "200 OK",
                          cacheControl: "private, max-age=300", headOnly: headOnly)
            } else {
                conn.send(Data("Not Found\n".utf8), contentType: "text/plain; charset=utf-8",
                          status: "404 Not Found", cacheControl: "no-store", headOnly: headOnly)
            }
        case "/api/export.json":
            guard method == "GET" || method == "HEAD" else {
                conn.send(Data("Method Not Allowed\n".utf8), contentType: "text/plain; charset=utf-8", status: "405 Method Not Allowed", cacheControl: "no-store")
                return
            }
            statsProvider { [weak self, weak conn] json in
                self?.queue.async { [weak conn] in
                    conn?.send(Data(json.utf8), contentType: "application/json; charset=utf-8",
                               status: "200 OK", cacheControl: "no-store",
                               disposition: "attachment; filename=\"TokenBurn-report.json\"",
                               headOnly: headOnly)
                }
            }
        case "/api/export.csv":
            guard method == "GET" || method == "HEAD" else {
                conn.send(Data("Method Not Allowed\n".utf8), contentType: "text/plain; charset=utf-8", status: "405 Method Not Allowed", cacheControl: "no-store")
                return
            }
            csvProvider { [weak self, weak conn] csv in
                self?.queue.async { [weak conn] in
                    conn?.send(Data(csv.utf8), contentType: "text/csv; charset=utf-8",
                               status: "200 OK", cacheControl: "no-store",
                               disposition: "attachment; filename=\"TokenBurn-history.csv\"",
                               headOnly: headOnly)
                }
            }
        case let path where path.hasPrefix("/api/mode"):
            guard method == "POST", headers["x-tokenburn-token"] == csrfToken else {
                conn.send(Data("Forbidden\n".utf8), contentType: "text/plain; charset=utf-8",
                          status: "403 Forbidden", cacheControl: "no-store", headOnly: headOnly)
                return
            }
            let mode = raw.contains("set=island") ? "island" : raw.contains("set=pill") ? "pill" : raw.contains("set=browser") ? "browser" : ""
            if !mode.isEmpty { modeHandler?(mode) }
            conn.send(Data("{\"ok\":true,\"mode\":\"\(mode)\"}\n".utf8),
                      contentType: "application/json; charset=utf-8",
                      status: "200 OK", cacheControl: "no-store", headOnly: headOnly)
        case let path where path.hasPrefix("/api/theme"):
            guard method == "POST", headers["x-tokenburn-token"] == csrfToken else {
                conn.send(Data("Forbidden\n".utf8), contentType: "text/plain; charset=utf-8",
                          status: "403 Forbidden", cacheControl: "no-store", headOnly: headOnly)
                return
            }
            let t: TBTheme? = raw.contains("set=ember") ? .ember : raw.contains("set=litellm-light") ? .litellmLight : raw.contains("set=litellm") ? .litellm : nil
            if let t { themeHandler?(t) }
            conn.send(Data("{\"ok\":true}\n".utf8),
                      contentType: "application/json; charset=utf-8",
                      status: "200 OK", cacheControl: "no-store", headOnly: headOnly)
        case let path where path.hasPrefix("/api/prefs"):
            guard method == "POST", headers["x-tokenburn-token"] == csrfToken else {
                conn.send(Data("Forbidden\n".utf8), contentType: "text/plain; charset=utf-8",
                          status: "403 Forbidden", cacheControl: "no-store", headOnly: headOnly)
                return
            }
            let tab = raw.contains("tab=2") ? 2 : raw.contains("tab=1") ? 1 : 0
            prefsHandler?(tab)
            conn.send(Data("{\"ok\":true}\n".utf8),
                      contentType: "application/json; charset=utf-8",
                      status: "200 OK", cacheControl: "no-store", headOnly: headOnly)
        case let path where path.hasPrefix("/api/privacy"):
            guard method == "POST", headers["x-tokenburn-token"] == csrfToken else {
                conn.send(Data("Forbidden\n".utf8), contentType: "text/plain; charset=utf-8",
                          status: "403 Forbidden", cacheControl: "no-store", headOnly: headOnly)
                return
            }
            let on = raw.contains("set=on")
            privacyHandler?(on)
            conn.send(Data(String(format: "{\"ok\":true,\"privacy\":%@}\n", on ? "true" : "false").utf8),
                      contentType: "application/json; charset=utf-8",
                      status: "200 OK", cacheControl: "no-store", headOnly: headOnly)
        default:
            conn.send(Data("Not Found\n".utf8), contentType: "text/plain; charset=utf-8",
                      status: "404 Not Found", cacheControl: nil, headOnly: headOnly)
        }
    }

    /// One accepted connection: buffers the request head, routes the target, replies,
    /// closes. All callbacks run on the server queue.
    private final class Conn {
        enum Head { case incomplete, reject, badHost, target(String, String, [String: String], Bool) }

        private var fd: Int32
        private let queue: DispatchQueue
        private let onRequest: (Conn, String, String, [String: String], Bool) -> Void
        private let onClose: (Conn) -> Void
        private var buffer = Data()
        private var pendingOut = Data()   // response bytes not yet written
        private var readSource: DispatchSourceRead?
        private var writeSource: DispatchSourceWrite?
        private var routed = false
        private var closed = false

        init(fd: Int32, queue: DispatchQueue,
             onRequest: @escaping (Conn, String, String, [String: String], Bool) -> Void, onClose: @escaping (Conn) -> Void) {
            self.fd = fd
            self.queue = queue
            self.onRequest = onRequest
            self.onClose = onClose
            var yes: Int32 = 1
            _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
            let flags = fcntl(fd, F_GETFL, 0)
            if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }
            let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            src.setEventHandler { [weak self] in self?.readable() }
            src.resume()
            readSource = src
            // 5s idle deadline prevents speculative/unclosed sockets from exhausting FDs
            queue.asyncAfter(deadline: .now() + 5) { [weak self] in
                guard let self, !self.closed, !self.routed else { return }
                self.close()
            }
        }

        private func readable() {
            guard !closed else { return }
            var chunk = [UInt8](repeating: 0, count: 65_536)
            let n = chunk.withUnsafeMutableBytes { buf -> Int in
                recv(fd, buf.baseAddress, buf.count, 0)
            }
            if n > 0 {
                buffer.append(contentsOf: chunk[0..<n])
                if !routed {
                    switch Self.head(in: buffer) {
                    case .target(let method, let path, let headers, let headOnly):
                        routed = true
                        onRequest(self, method, path, headers, headOnly)
                    case .badHost:
                        routed = true
                        send(Data("Forbidden (invalid Host header)\n".utf8),
                             contentType: "text/plain; charset=utf-8", status: "403 Forbidden", cacheControl: "no-store")
                    case .reject:
                        close()
                    case .incomplete:
                        if buffer.count > DashboardServer.maxHeadBytes { close() }
                    }
                }
            } else if n == 0 {
                // Peer FINed its side. A complete request head must still be answered
                // even when the read ended (browsers half-close after sending); only
                // close unanswered when no head parsed.
                if !routed {
                    switch Self.head(in: buffer) {
                    case .target(let method, let path, let headers, let headOnly):
                        routed = true
                        onRequest(self, method, path, headers, headOnly)
                    case .badHost:
                        routed = true
                        send(Data("Forbidden (invalid Host header)\n".utf8),
                             contentType: "text/plain; charset=utf-8", status: "403 Forbidden", cacheControl: "no-store")
                    default:
                        close()
                    }
                } else {
                    close()
                }
            } else if errno != EAGAIN && errno != EWOULDBLOCK {
                close()
            }
        }

        private static func isLoopbackHost(_ raw: String) -> Bool {
            let trimmed = raw.trimmingCharacters(in: .whitespaces).lowercased()
            guard !trimmed.isEmpty else { return false }
            let hostOnly: String
            if trimmed.hasPrefix("[") {
                guard let close = trimmed.firstIndex(of: "]") else { return false }
                hostOnly = String(trimmed[...close])
                let rest = trimmed[trimmed.index(after: close)...]
                if !rest.isEmpty {
                    guard rest.hasPrefix(":"), rest.dropFirst().allSatisfy(\.isNumber), rest.count > 1 else { return false }
                }
            } else if let colon = trimmed.firstIndex(of: ":") {
                hostOnly = String(trimmed[..<colon])
                let port = trimmed[trimmed.index(after: colon)...]
                guard !port.isEmpty, port.allSatisfy(\.isNumber) else { return false }
            } else {
                hostOnly = trimmed
            }
            return hostOnly == "127.0.0.1" || hostOnly == "localhost" || hostOnly == "[::1]"
        }

        private static func head(in data: Data) -> Head {
            guard let end = data.range(of: Data("\r\n\r\n".utf8)) else { return .incomplete }
            let headText = String(decoding: data[..<end.lowerBound], as: UTF8.self)
            let lines = headText.components(separatedBy: "\r\n")
            let line = lines.first ?? ""
            let parts = line.split(separator: " ")
            guard parts.count >= 2, parts[1].hasPrefix("/") else { return .reject }
            let method = String(parts[0])
            guard method == "GET" || method == "HEAD" || method == "POST" else { return .reject }
            // DNS-rebinding defense: require a loopback Host header.
            var headers: [String: String] = [:]
            for h in lines.dropFirst() {
                if let colon = h.firstIndex(of: ":") {
                    let k = h[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                    let v = h[h.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    headers[k] = v
                }
            }
            guard let hostHeader = headers["host"], isLoopbackHost(hostHeader) else { return .badHost }
            return .target(method, String(parts[1]), headers, method == "HEAD")
        }

        func send(_ body: Data, contentType: String, status: String, cacheControl: String?,
                  disposition: String? = nil, headOnly: Bool = false) {
            guard !closed else { return }
            var head = "HTTP/1.1 \(status)\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\n"
            head += "X-Content-Type-Options: nosniff\r\nX-Frame-Options: DENY\r\n"
            head += "Content-Security-Policy: default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src 'self' data:; connect-src 'self'; frame-ancestors 'none'\r\n"
            head += "Connection: close\r\n"
            if let cacheControl { head += "Cache-Control: \(cacheControl)\r\n" }
            if let disposition { head += "Content-Disposition: \(disposition)\r\n" }
            head += "\r\n"
            let payload = headOnly ? Data(head.utf8) : (Data(head.utf8) + body)
            writeOrBuffer(payload)
        }

        private func writeOrBuffer(_ payload: Data) {
            guard !closed else { return }
            let n = payload.withUnsafeBytes { buf -> Int in
                guard let base = buf.baseAddress else { return -1 }
                return write(fd, base, buf.count)
            }
            if n == payload.count {
                close()
                return
            }
            if n > 0 {
                pendingOut = payload.subdata(in: payload.startIndex + n..<payload.endIndex)
            } else if n < 0 && errno != EAGAIN && errno != EWOULDBLOCK {
                close()
                return
            } else {
                pendingOut = payload
            }
            installWriteSource()
        }

        private func installWriteSource() {
            guard writeSource == nil, !closed else { return }
            let src = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue)
            src.setEventHandler { [weak self] in self?.flushPending() }
            src.resume()
            writeSource = src
        }

        private func flushPending() {
            guard !closed else { return }
            guard !pendingOut.isEmpty else { close(); return }
            let n = pendingOut.withUnsafeBytes { buf -> Int in
                guard let base = buf.baseAddress else { return -1 }
                return write(fd, base, buf.count)
            }
            if n == pendingOut.count {
                close()
            } else if n > 0 {
                pendingOut = pendingOut.subdata(in: pendingOut.startIndex + n..<pendingOut.endIndex)
            } else if n < 0 && errno != EAGAIN && errno != EWOULDBLOCK {
                close()
            }
        }

        func close() {
            guard !closed else { return }
            closed = true
            onClose(self)
            let rs = readSource
            readSource = nil
            let ws = writeSource
            writeSource = nil
            // The descriptor must outlive both sources: close only once every cancel
            // handler has run (otherwise a recycled fd could be observed by a stale
            // source). Strong captures keep self alive until the handlers run.
            if let rs {
                rs.setEventHandler(handler: {})
                rs.setCancelHandler { [self] in releaseFD() }
                rs.cancel()
            }
            if let ws {
                ws.setEventHandler(handler: {})
                ws.setCancelHandler { [self] in releaseFD() }
                ws.cancel()
            }
            if rs == nil && ws == nil { releaseFD() }
        }

        private func releaseFD() {
            guard fd >= 0 else { return }
            Darwin.close(fd)
            fd = -1
        }
    }

    struct ModelRate: Codable, Equatable {
        let inputPerMillion: Double
        let cacheReadPerMillion: Double
        let outputPerMillion: Double

        var isValid: Bool {
            inputPerMillion.isFinite && inputPerMillion >= 0
                && cacheReadPerMillion.isFinite && cacheReadPerMillion >= 0
                && outputPerMillion.isFinite && outputPerMillion >= 0
        }
    }

    enum RateSource: String, Equatable {
        case configured
        case builtin
        case unsupported
    }

    struct RateMatch: Equatable {
        let rate: ModelRate
        let source: RateSource
    }

    private static let customRatesLock = NSLock()
    private static var _customModelRates: [String: ModelRate]? = nil
    private static var _fileRatesCache: (path: String, mtime: Date?, rates: [String: ModelRate])? = nil

    /// Programmatic model-rate override map (model key -> $/1M rates). When nil,
    /// loads from `<AppSupport>/TokenBurn/model-rates.json` if present.
    static var customModelRates: [String: ModelRate]? {
        get { customRatesLock.lock(); defer { customRatesLock.unlock() }; return _customModelRates }
        set { customRatesLock.lock(); _customModelRates = newValue; customRatesLock.unlock() }
    }

    static var modelRatesFileURL: URL {
        Config.appSupportDir
            .appendingPathComponent("TokenBurn", isDirectory: true)
            .appendingPathComponent("model-rates.json")
    }

    static func configuredModelRates() -> [String: ModelRate] {
        customRatesLock.lock()
        let explicit = _customModelRates
        customRatesLock.unlock()
        if let explicit { return explicit }
        let url = modelRatesFileURL
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        let mtime = (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate]) as? Date
        customRatesLock.lock()
        if let cached = _fileRatesCache, cached.path == url.path, cached.mtime == mtime {
            let r = cached.rates
            customRatesLock.unlock()
            return r
        }
        customRatesLock.unlock()
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: ModelRate].self, from: data) else {
            return [:]
        }
        let valid = decoded.filter { !$0.key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.value.isValid }
        customRatesLock.lock()
        _fileRatesCache = (url.path, mtime, valid)
        customRatesLock.unlock()
        return valid
    }

    private static let unsupportedLocalPrefixes = [
        "ollama/", "ollama:", "lm-studio/", "lmstudio/", "local/", "mlx/", "llama.cpp/", "vllm-local/"
    ]
    private static let unsupportedCounterNames: Set<String> = [
        "", "unknown", "local", "other", "codex", "claude", "factory", "antigravity", "cursor", "ollama", "lm-studio", "lmstudio"
    ]

    /// Resolves configured or built-in (input, cacheRead, output) $/1M rates.
    /// Rules are ordered specific-first; unsupported local counters and unmapped models
    /// return nil rather than inventing a fallback rate.
    static func resolveModelRate(model: String, customRates: [String: ModelRate]? = nil) -> RateMatch? {
        let m = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !m.isEmpty else { return nil }

        let overrides = customRates ?? configuredModelRates()
        if !overrides.isEmpty {
            let normalized: [(key: String, rate: ModelRate)] = overrides.compactMap { k, v in
                let nk = k.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard !nk.isEmpty, v.isValid else { return nil }
                return (nk, v)
            }
            if let exact = normalized.first(where: { $0.key == m }) {
                return RateMatch(rate: exact.rate, source: .configured)
            }
            let partial = normalized
                .filter { m.contains($0.key) }
                .sorted { a, b in a.key.count != b.key.count ? a.key.count > b.key.count : a.key < b.key }
            if let best = partial.first {
                return RateMatch(rate: best.rate, source: .configured)
            }
        }

        if unsupportedCounterNames.contains(m) || unsupportedLocalPrefixes.contains(where: { m.hasPrefix($0) }) {
            return nil
        }

        let isO1 = (m == "o1" || m.hasPrefix("o1-") || m.contains("/o1"))
        let isO3Mini = m.contains("o3-mini")
        let isO3 = !isO3Mini && (m == "o3" || m.hasPrefix("o3-") || m.contains("/o3"))
        let isO4 = (m == "o4" || m.hasPrefix("o4-") || m.contains("/o4"))
        let rate: ModelRate?
        if m.contains("opus") { rate = ModelRate(inputPerMillion: 15.0, cacheReadPerMillion: 1.50, outputPerMillion: 75.0) }
        else if m.contains("sonnet") { rate = ModelRate(inputPerMillion: 3.0, cacheReadPerMillion: 0.30, outputPerMillion: 15.0) }
        else if m.contains("haiku") { rate = ModelRate(inputPerMillion: 0.80, cacheReadPerMillion: 0.08, outputPerMillion: 4.0) }
        else if m.contains("gpt-4o-mini") { rate = ModelRate(inputPerMillion: 0.15, cacheReadPerMillion: 0.04, outputPerMillion: 0.60) }
        else if m.contains("gpt-4o") || m.contains("gpt-5") { rate = ModelRate(inputPerMillion: 2.50, cacheReadPerMillion: 0.25, outputPerMillion: 10.0) }
        else if isO3Mini || isO4 { rate = ModelRate(inputPerMillion: 1.10, cacheReadPerMillion: 0.28, outputPerMillion: 4.40) }
        else if isO1 || isO3 { rate = ModelRate(inputPerMillion: 10.0, cacheReadPerMillion: 2.50, outputPerMillion: 40.0) }
        else if m.contains("gpt-4.1") { rate = ModelRate(inputPerMillion: 2.00, cacheReadPerMillion: 0.50, outputPerMillion: 8.0) }
        else if m.contains("gemini-4-neon") || (m.contains("gemini") && m.contains("flash")) { rate = ModelRate(inputPerMillion: 0.30, cacheReadPerMillion: 0.06, outputPerMillion: 1.20) }
        else if m.contains("gemini-4-hydrogen") || m.contains("gemini-4-carbon") || (m.contains("gemini") && m.contains("pro")) { rate = ModelRate(inputPerMillion: 1.25, cacheReadPerMillion: 0.25, outputPerMillion: 5.0) }
        else if m.contains("glm") && m.contains("flash") { rate = ModelRate(inputPerMillion: 0.15, cacheReadPerMillion: 0.03, outputPerMillion: 0.60) }
        else if m.contains("glm") { rate = ModelRate(inputPerMillion: 0.60, cacheReadPerMillion: 0.12, outputPerMillion: 2.20) }
        else if m.contains("grok") { rate = ModelRate(inputPerMillion: 2.00, cacheReadPerMillion: 0.50, outputPerMillion: 8.0) }
        else if m.contains("qwen") { rate = ModelRate(inputPerMillion: 0.40, cacheReadPerMillion: 0.08, outputPerMillion: 1.20) }
        else if m.contains("deepseek") { rate = ModelRate(inputPerMillion: 0.27, cacheReadPerMillion: 0.07, outputPerMillion: 1.10) }
        else { rate = nil }
        return rate.map { RateMatch(rate: $0, source: .builtin) }
    }

    /// Cache-aware direct API cost estimate using configured or built-in $/1M rates.
    /// Never floors at actual spend (so proxy premiums surface as negative savings)
    /// and returns nil for unsupported local counters or unmapped models.
    static func estimateDirectPriceDetailed(model: String, tokens: Double,
                                            outputRatio: Double = 0.05, cacheHit: Double = 0.85,
                                            customRates: [String: ModelRate]? = nil) -> (estimate: Double, match: RateMatch)? {
        guard tokens.isFinite, tokens > 0, let match = resolveModelRate(model: model, customRates: customRates) else {
            return nil
        }
        let outShare = max(0.0, min(1.0, outputRatio.isFinite ? outputRatio : 0.05))
        let inShare = 1.0 - outShare
        let hit = max(0.0, min(1.0, cacheHit.isFinite ? cacheHit : 0.85))
        let r = match.rate
        let blended = inShare * ((1.0 - hit) * r.inputPerMillion + hit * r.cacheReadPerMillion) + outShare * r.outputPerMillion
        return (tokens / 1_000_000.0 * blended, match)
    }

    static func estimateDirectPrice(model: String, tokens: Double, actualSpend: Double = 0,
                                    outputRatio: Double = 0.05, cacheHit: Double = 0.85,
                                    customRates: [String: ModelRate]? = nil) -> Double {
        _ = actualSpend
        return estimateDirectPriceDetailed(model: model, tokens: tokens, outputRatio: outputRatio, cacheHit: cacheHit, customRates: customRates)?.estimate ?? 0.0
    }

    static func page(for theme: TBTheme) -> String {
        let base: String
        switch theme {
        case .ember: base = dashboardHTML
        case .litellm: base = dashboardHTMLLiteLLM
        case .litellmLight: base = dashboardHTMLLiteLLMLight
        }
        // The current privacy state is baked into the served markup so the very first
        // paint is already masked — no flash of unmasked identities on refresh.
        return base.replacingOccurrences(of: "__TB_PRIVACY__", with: Privacy.enabled ? "1" : "0")
    }

    /// LiteLLM Dark variant of the dashboard page: neutral dark slate + LiteLLM Blue,
    /// sky-blue Local chart series, preserved --emerald for live indicators/savings, and
    /// a "for LiteLLM" compatibility badge.
    static let dashboardHTMLLiteLLM: String = {
        let override = """
        :root { --bg:#090b10; --panel:#111420; --panel2:#181c2c; --line:rgba(148,163,184,0.16);
          --ink:#f8fafc; --muted:#94a3b8; --amber:#8594ff; --amber-dim:#0117be; --emerald:#34d399; }
        nav.periods button.on { background:#0117be; border-color:#4d63ff; color:#ffffff; }
        .badge.open { background: rgba(133,148,255,.14); }
        .bar { background:#1a1f33; }
        #tooltip { background:#181c2c; }
        .llm { font: 600 11px -apple-system, BlinkMacSystemFont, sans-serif; color:#8594ff;
          background:rgba(1,23,190,0.22); border:1px solid rgba(133,148,255,0.38);
          border-radius:6px; padding:2px 8px; margin-left:8px; }
        :root{--bg:#080809;--from:#3144ee;--to:#91baff;--ring:#8594ff38;--select:#0117be;--selected:white;color-scheme:dark}
        </style>
        """
        return dashboardHTML
            .replacingOccurrences(of: "#ffb340", with: "#8594ff")
            .replacingOccurrences(of: "#34d399", with: "#38bdf8")
            .replacingOccurrences(of: "</style>", with: override)
    }()

    /// LiteLLM Light variant of the dashboard page: white cards on light slate (#f8fafc)
    /// with LiteLLM Blue (#0117be) primary controls, matching LiteLLM's default admin UI.
    static let dashboardHTMLLiteLLMLight: String = {
        let override = """
        :root { --bg:#f8fafc; --canvas:#f6f8fc; --from:#0117be; --to:#4878ff; --ring:#0117be20; --select:#0117be; --selected:white; --panel:#ffffff; --panel2:#f1f5f9; --line:rgba(15,23,42,0.12);
          --ink:#080809; --muted:#475569; --amber:#0117be; --amber-dim:#3b52ff; --emerald:#059669; --rose:#dc2626; }
        nav.periods button.on { background:#0117be; border-color:#0117be; color:#ffffff; }
        td { border-bottom: 1px solid rgba(15,23,42,0.06); }
        .badge.live { background: rgba(5,150,105,.12); color: #059669; }
        .badge.open { background: rgba(1,23,190,.10); color: #0117be; }
        .badge.local { background: rgba(15,23,42,.06); color: #475569; }
        .bar { background:#e2e8f0; }
        #tooltip { background:#ffffff; box-shadow: 0 6px 24px rgba(15,23,42,.14); }
        .llm { font: 600 11px -apple-system, BlinkMacSystemFont, sans-serif; color:#0117be;
          background:rgba(1,23,190,0.08); border:1px solid rgba(1,23,190,0.30);
          border-radius:6px; padding:2px 8px; margin-left:8px; }
        </style>
        """
        return dashboardHTML
            .replacingOccurrences(of: "#ffb340", with: "#0117be")
            .replacingOccurrences(of: "#34d399", with: "#0284c7")
            .replacingOccurrences(of: "#8f8f98", with: "#475569")
            .replacingOccurrences(of: "</style>", with: override)
    }()

    /// Self-contained dashboard page: dark-amber obsidian theme, inline CSS and JS,
    /// zero CDN — it polls /api/stats every 3s and renders everything client-side.
    /// Kept as a raw string so JavaScript's backslashes and template syntax survive
    /// verbatim (no Swift interpolation rules apply).
    static let dashboardHTML: String = #"""
    <!DOCTYPE html>
    <html lang="en" data-tb-privacy="__TB_PRIVACY__">
    <head>
    <meta charset="utf-8"/>
    <meta name="viewport" content="width=device-width, initial-scale=1"/>
    <title>TokenBurn</title>
    <style>
    :root {
      --bg:#09090b; --canvas:#09090b; --panel:#111114; --panel2:#16161a; --rail:#16161a;
      --line:rgba(255,255,255,0.09); --ink:#f4f4f5; --muted:#8f8f98;
      --amber:#ffb340; --amber-dim:#b97e2b; --emerald:#34d399; --rose:#fb7185;
      --from:#ff9128; --to:#ffce70; --ring:#ffb34028; --select:#ffb340; --selected:#241703;
      --mono:ui-monospace, "SF Mono", SFMono-Regular, Menlo, monospace;
    }
    * { box-sizing: border-box; }
    html, body { margin: 0; padding: 0; height: 100%; }
    body {
      background: var(--canvas, var(--bg)); color: var(--ink);
      font: 14px/1.45 -apple-system, BlinkMacSystemFont, "Helvetica Neue", sans-serif;
      font-variant-numeric: tabular-nums; letter-spacing: -0.012em;
    }
    .shell { display: grid; grid-template-columns: 212px minmax(0, 1fr); min-height: 100vh; }
    aside {
      background: var(--panel2); border-right: 1px solid var(--line);
      padding: 18px 12px; display: flex; flex-direction: column; gap: 14px;
      position: sticky; top: 0; height: 100vh;
    }
    .brand { display: flex; align-items: center; gap: 8px; padding: 2px 6px; font-size: 20px; font-weight: 730; letter-spacing: -0.04em; }
    .brand img { width: 26px; height: 26px; border-radius: 7px; object-fit: contain; }
    .brand small { font: 11px var(--mono); color: var(--muted); font-weight: 600; margin-left: 2px; }
    .gw-pill {
      display: flex; align-items: center; gap: 7px; padding: 7px 10px; border-radius: 10px;
      border: 1px solid var(--line); background: var(--panel); font-size: 12.5px; font-weight: 600;
    }
    .dot, .cdot { width: 7px; height: 7px; border-radius: 50%; background: var(--emerald); flex: none; }
    .dot { animation: pulse 2.2s infinite; }
    @keyframes pulse { 0% { box-shadow: 0 0 0 0 rgba(52,211,153,.45); } 70% { box-shadow: 0 0 0 6px rgba(52,211,153,0); } 100% { box-shadow: 0 0 0 0 rgba(52,211,153,0); } }
    .navsec { font-size: 10px; font-weight: 700; letter-spacing: 0.08em; text-transform: uppercase; color: var(--muted); padding: 10px 10px 4px; }
    nav.side button {
      width: 100%; text-align: left; display: flex; align-items: center; gap: 9px;
      padding: 8px 10px; border-radius: 9px; border: 0; background: transparent;
      color: var(--muted); font: inherit; font-size: 13px; font-weight: 550; cursor: pointer;
    }
    nav.side button:hover { background: var(--panel); color: var(--ink); }
    nav.side button.on { background: color-mix(in srgb, var(--amber) 12%, transparent); color: var(--amber); font-weight: 650; }
    nav.side svg { width: 16px; height: 16px; flex: none; }
    .spacer { flex: 1; }
    .seg { display: flex; gap: 2px; padding: 3px; border: 1px solid var(--line); background: var(--panel); border-radius: 10px; }
    .seg button {
      flex: 1; border: 0; background: transparent; color: var(--muted); font: inherit;
      font-size: 11.5px; font-weight: 600; padding: 5px 8px; border-radius: 7px; cursor: pointer; white-space: nowrap;
    }
    .seg button.on { background: var(--select); color: var(--selected); }
    .side-btn {
      width: 100%; border: 1px solid var(--line); background: var(--panel); color: var(--ink);
      border-radius: 9px; padding: 7px 10px; font: inherit; font-size: 12px; font-weight: 600; cursor: pointer;
    }
    .side-btn:hover { filter: brightness(0.96); }
    #privacybtn.on { border-color: var(--amber); color: var(--amber); }
    main { padding: 26px 28px 36px; min-width: 0; max-width: 1220px; }
    .head { display: flex; align-items: flex-start; justify-content: space-between; gap: 12px; flex-wrap: wrap; margin-bottom: 20px; }
    .head h1 { margin: 0; font-size: 28px; font-weight: 720; letter-spacing: -0.045em; line-height: 1.1; }
    .head .sub { font-size: 12.5px; color: var(--muted); margin-top: 4px; display: flex; align-items: center; gap: 8px; }
    .head-actions { display: flex; align-items: center; gap: 8px; flex-wrap: wrap; }
    .btn {
      border: 1px solid var(--line); background: var(--panel); color: var(--ink);
      border-radius: 9px; padding: 6px 12px; font: inherit; font-size: 12px; font-weight: 600; cursor: pointer; text-decoration: none; display: inline-flex; align-items: center; gap: 6px;
    }
    .btn.primary { background: var(--select); border-color: var(--select); color: var(--selected); }
    .card {
      background: var(--panel); border: 1px solid var(--line); border-radius: 14px;
      padding: 18px; margin-bottom: 18px;
      box-shadow: 0 0 0 1.5px var(--canvas, var(--bg)), 0 0 0 2.5px var(--ring);
    }
    .kpis { display: grid; grid-template-columns: repeat(4, minmax(0, 1fr)); padding: 0; overflow: hidden; }
    .kpi { padding: 18px; min-width: 0; }
    .kpi + .kpi { border-left: 1px solid var(--line); }
    .kpi .label { font-size: 12px; color: var(--muted); font-weight: 560; }
    .kpi .value { font-size: clamp(22px, 2.2vw, 32px); font-weight: 700; letter-spacing: -0.04em; margin: 4px 0 2px; }
    .kpi:nth-child(2) .value { color: var(--amber); }
    .kpi:nth-child(4) .value { color: var(--emerald); }
    .kpi .note { font-size: 11.5px; color: var(--muted); }
    #quota:not([hidden]), #substrip:not([hidden]) {
      display: flex; flex-wrap: wrap; align-items: center; gap: 9px 16px;
      padding: 10px 18px; border-top: 1px solid var(--line); grid-column: 1 / -1; color: var(--muted); font-size: 12px;
    }
    #quota strong, #substrip strong { color: var(--ink); }
    #substrip .roi-pos { color: var(--emerald); font-weight: 600; margin-left: auto; }
    .bar { position: relative; height: 5px; background: var(--panel2); border-radius: 999px; overflow: hidden; min-width: 80px; flex: 1; }
    .bar i { position: absolute; inset: 0 auto 0 0; background: linear-gradient(90deg, var(--from), var(--to)); border-radius: 999px; }
    .cardhead { display: flex; align-items: center; gap: 10px; flex-wrap: wrap; margin-bottom: 12px; }
    .cardhead h2 { margin: 0; font-size: 15.5px; font-weight: 680; letter-spacing: -0.03em; }
    .legend { display: flex; gap: 12px; font-size: 12px; color: var(--muted); align-items: center; }
    .legend .sw { display: inline-block; width: 9px; height: 9px; border-radius: 3px; margin-right: 5px; }
    #chart svg { display: block; width: 100%; height: auto; overflow: visible; }
    .pair { display: grid; grid-template-columns: 1.15fr 1fr; gap: 18px; }
    .row { display: flex; align-items: center; gap: 10px; padding: 11px 0; border-top: 1px solid var(--line); font-size: 13px; }
    .row:first-child { border-top: 0; }
    .grow { flex: 1; min-width: 0; }
    .appbadge { width: 28px; height: 28px; border-radius: 50%; display: inline-flex; align-items: center; justify-content: center; flex: none; box-shadow: inset 0 0 0 1px var(--line); padding: 2px; }
    .appbadge .disc { width: 24px; height: 24px; border-radius: 50%; background: #ffffff; display: flex; align-items: center; justify-content: center; overflow: hidden; }
    .appbadge img { width: 19px; height: 19px; object-fit: contain; display: block; }
    .appbadge.streaming { box-shadow: inset 0 0 0 1.75px var(--emerald); animation: pulse 1.9s ease-in-out infinite; }
    #openapps { display: flex; gap: 8px; flex-wrap: wrap; margin-bottom: 14px; }
    .chip { display: inline-flex; align-items: center; gap: 6px; border: 1px solid var(--line); background: var(--panel); border-radius: 999px; padding: 4px 10px; font-size: 12px; }
    .chipbadge { width: 18px; height: 18px; border-radius: 50%; background: #fff; display: inline-flex; align-items: center; justify-content: center; overflow: hidden; }
    .chipbadge img { width: 14px; height: 14px; object-fit: contain; }
    .search { padding: 5px 10px; background: var(--panel2); color: var(--ink); border: 1px solid var(--line); border-radius: 8px; width: 160px; font: inherit; font-size: 12.5px; }
    table { width: 100%; border-collapse: collapse; }
    th { text-align: left; color: var(--muted); font-size: 11.5px; font-weight: 600; padding: 7px 6px; border-bottom: 1px solid var(--line); }
    th.num, td.num { text-align: right; }
    td { padding: 8px 6px; border-bottom: 1px solid var(--line); font-size: 13px; }
    tr:last-child td { border-bottom: 0; }
    .sav-pos { color: var(--emerald); font-weight: 600; }
    .sav-neg { color: var(--rose); font-weight: 600; }
    .prov-tag { display: inline-block; font-size: 10px; font-weight: 600; padding: 1px 5px; border-radius: 5px; margin-left: 5px; vertical-align: middle; background: var(--panel2); border: 1px solid var(--line); color: var(--muted); }
    .prov-est { color: var(--amber); border-color: color-mix(in srgb, var(--amber) 35%, transparent); }
    .prov-muted { color: var(--muted); }
    .cov-banner { font-size: 12px; color: var(--muted); background: var(--panel2); border: 1px solid var(--line); border-radius: 9px; padding: 8px 11px; margin-bottom: 12px; }
    .drawer-kpi .sub { font-size: 11px; color: var(--muted); margin-top: 2px; }
    .dial { width: 176px; aspect-ratio: 1; margin: 14px auto; border-radius: 100%; display: grid; place-items: center; }
    .dial > div { background: var(--panel); width: 152px; aspect-ratio: 1; border-radius: 100%; display: grid; align-content: center; text-align: center; gap: 3px; }
    .dial strong { font-size: 28px; letter-spacing: -0.04em; }
    .subgrid { display: grid; grid-template-columns: 38% 62%; gap: 18px; }
    .route { display: flex; align-items: center; gap: 10px; flex-wrap: wrap; }
    .wire { height: 2px; background: var(--line); flex: 1; min-width: 28px; }
    .logogrid { display: grid; grid-template-columns: repeat(auto-fill, minmax(110px, 1fr)); gap: 8px; }
    .logocard { border: 1px solid var(--line); background: var(--panel2); border-radius: 10px; padding: 10px; text-align: center; font-size: 11.5px; }
    .logocard .appbadge { margin: 0 auto 6px; width: 34px; height: 34px; }
    .logocard .disc { width: 30px; height: 30px; }
    .clickable { cursor: pointer; transition: background 0.14s ease, border-color 0.14s ease, transform 0.12s ease; }
    .row.clickable { margin: 0 -10px; padding: 11px 10px; border-radius: 10px; }
    .row.clickable:hover, tr.clickable:hover td { background: var(--panel2); }
    .chip.clickable:hover { border-color: var(--amber); transform: translateY(-1px); }
    .card.clickable:hover { border-color: var(--amber); }
    .chev { color: var(--muted); font-size: 14px; margin-left: 6px; opacity: 0.7; }
    .drawer-backdrop[hidden], .drawer[hidden] { display: none !important; }
    .drawer-backdrop { position: fixed; inset: 0; background: rgba(4, 7, 18, 0.52); backdrop-filter: blur(3px); z-index: 90; }
    .drawer { position: fixed; top: 0; right: 0; bottom: 0; width: min(540px, 92vw); background: var(--panel); border-left: 1px solid var(--line); z-index: 91; overflow-y: auto; padding: 20px 22px 28px; box-shadow: -12px 0 36px rgba(0, 0, 0, 0.35); }
    .drawer-head { display: flex; align-items: center; gap: 12px; padding-bottom: 14px; border-bottom: 1px solid var(--line); margin-bottom: 16px; }
    .drawer-title { font-size: 18px; font-weight: 700; letter-spacing: -0.03em; margin: 0; }
    .drawer-sub { font-size: 12px; color: var(--muted); margin-top: 2px; word-break: break-all; }
    .drawer-close { margin-left: auto; background: var(--panel2); border: 1px solid var(--line); color: var(--ink); border-radius: 8px; width: 30px; height: 30px; cursor: pointer; font-size: 16px; line-height: 1; }
    .drawer-close:hover { border-color: var(--amber); }
    .drawer-kpis { display: grid; grid-template-columns: repeat(2, minmax(0, 1fr)); gap: 10px; margin-bottom: 16px; }
    .drawer-kpi { background: var(--panel2); border: 1px solid var(--line); border-radius: 10px; padding: 11px 13px; }
    .drawer-kpi .label { font-size: 11px; color: var(--muted); font-weight: 560; }
    .drawer-kpi .val { font-size: 20px; font-weight: 700; letter-spacing: -0.03em; margin-top: 2px; }
    .drawer-sec { margin-top: 16px; }
    .drawer-sec h3 { font-size: 12.5px; text-transform: uppercase; letter-spacing: 0.04em; color: var(--muted); margin: 0 0 8px; }
    .pill-tag { display: inline-flex; align-items: center; gap: 5px; font-size: 11px; font-weight: 600; padding: 2px 8px; border-radius: 999px; background: var(--panel2); border: 1px solid var(--line); color: var(--ink); }
    .pill-tag.live { border-color: var(--emerald); color: var(--emerald); }
    .period-grid { display: grid; grid-template-columns: repeat(4, minmax(0, 1fr)); gap: 8px; }
    .period-box { background: var(--panel2); border: 1px solid var(--line); border-radius: 9px; padding: 8px 10px; text-align: center; }
    .period-box small { display: block; color: var(--muted); font-size: 11px; }
    .period-box b { display: block; font-size: 13.5px; margin-top: 2px; }
    .logocard img { width: 22px; height: 22px; }
    #tooltip { position: fixed; display: none; pointer-events: none; z-index: 20; background: #0a0f32; color: #fff; border-radius: 8px; padding: 8px 11px; font-size: 12px; box-shadow: 0 8px 24px rgba(0,0,0,.35); }
    .empty { color: var(--muted); padding: 24px 0; text-align: center; font-size: 13px; }
    @media (max-width: 880px) {
      .shell { grid-template-columns: 1fr; }
      aside { position: static; height: auto; }
      .kpis { grid-template-columns: repeat(2, 1fr); }
      .pair, .subgrid { grid-template-columns: 1fr; }
    }
    </style><style>
    .shell{display:block} .shell aside{display:flex;position:relative;height:auto;flex-direction:row;align-items:center;justify-content:space-between;flex-wrap:wrap;background:var(--panel);padding:15px 3%;border:0;border-bottom:1px solid var(--line);overflow:visible;z-index:5}
    aside>.navsec,aside>.side,aside>.spacer,aside>.gw-pill{display:none!important}
    #tabs,#subtabs{display:flex;align-items:center;gap:5px;flex-wrap:wrap}
    #tabs button,#subtabs button,#tools summary,.vbtn{display:inline-block;background:none;cursor:pointer;border:0;font:600 13px system-ui;color:var(--muted);padding:9px 16px;border-radius:30px;text-decoration:none}
    #tabs button:hover,#subtabs button:hover,#tools summary,#subtabs .picked{background:var(--panel2);color:var(--ink)}
    #tabs .picked,.vbtn{background:var(--select);color:var(--selected)}
    #tray{position:absolute;right:3%;top:90%;background:var(--panel);padding:15px;border:1px solid var(--line);border-radius:16px;display:grid;gap:8px;box-shadow:0 20px 48px #0002}
    .shell main{margin:auto;padding:32px 4%;max-width:1460px}.head h1{font-size:37px}.head{align-items:center}
    #subtabs{margin-bottom:18px;border-bottom:1px solid var(--line);padding-bottom:12px}#subtabs button{padding:7px 12px}
    #notice:not(:empty){padding:12px 16px;border-radius:12px;background:#eb98211a;margin-bottom:16px;font-weight:550}
    .vpanel{padding:25px;border-radius:20px;border:1px solid var(--line);background:var(--panel);margin:14px 0;overflow:auto}
    .vpanel h2{font-size:22px;letter-spacing:-.04em;margin:0 0 15px}.vpanel p{color:var(--muted);line-height:1.65}.vpanel td{padding:15px 8px}.vpanel strong{font-size:34px;letter-spacing:-.04em}
    .vpanel canvas{width:100%;max-width:660px;border-radius:18px;display:block;margin:20px 0}
    @media(max-width:760px){#tabs{order:4;width:100%}#tabs button{padding:7px}.shell main{padding:16px}#tray{top:50%}}
    </style>
    <style id="runtime-theme"></style>
    </head>
    <body>
    <div class="shell">
      <aside>
        <div class="brand"><img src="/api/icon?id=tokenburn" alt="">TokenBurn<small>4.0</small></div>
        <div id="tabs"></div>
        <details id="tools"><summary>Controls ⌄</summary><div id="tray"></div></details>
        <div class="gw-pill"><span class="dot"></span><span id="gwlabel">LiteLLM</span></div>
        <div class="navsec">Monitor</div>
        <nav class="side" id="sidenav">
          <button data-v="overview" class="on">Overview</button>
          <button data-v="sessions">Live sessions</button>
          <button data-v="budgets">Budgets</button>
          <button data-v="intelligence">Intelligence</button>
          <div class="navsec">Operations</div>
          <button data-v="fleet">Live fleet</button>
          <button data-v="opscost">Session cost</button>
          <button data-v="modelcmp">Model compare</button>
          <button data-v="recon">Reconcile</button>
          <button data-v="routingrec">Routing</button>
          <button data-v="runway">Runway</button>
          <div class="navsec">Manage</div>
          <button data-v="gateways">Gateways</button>
          <button data-v="routing">Routing</button>
          <button data-v="logos">App logos</button>
          <button data-v="prefs">Preferences</button>
        </nav>
        <div class="spacer"></div>
        <button class="side-btn" id="islandbtn" type="button">Dynamic Island</button>
        <button class="side-btn" id="pillbtn" type="button">Menu Bar Pill</button>
        <button class="side-btn" id="privacybtn" type="button" title="Mask aliases, models, gateways and projects on screen, in copies and in exports">Privacy mask: off</button>
        <div class="seg" id="themeseg">
          <button data-t="litellm-light">Light</button>
          <button data-t="litellm">Dark</button>
          <button data-t="ember">Ember</button>
        </div>
      </aside>
      <main>
        <div class="head">
          <div>
            <h1 id="pagetitle">Overview</h1>
            <div class="sub"><span class="dot"></span><span id="pill">connecting…</span></div>
          </div>
          <div class="head-actions">
            <div class="seg" id="periods">
              <button data-p="1 Day">1D</button>
              <button data-p="1 Week" class="on">1W</button>
              <button data-p="1 Month">1M</button>
              <button data-p="1 Year">1Y</button>
              <button data-p="All Time">All</button>
            </div>
            <button class="btn" id="browserbtn" type="button">Browser</button>
            <button class="btn" id="copysumbtn">Copy summary</button>
            <a class="btn" id="exportjsonbtn" href="/api/export.json" download>JSON</a>
            <a class="btn" id="exportbtn" href="/api/export.csv" download>CSV</a>
          </div>
        </div>
        <div id="subtabs"></div>
        <section id="openapps"></section>
        <div id="notice"></div>
        <input type="file" hidden id="snap" accept=".json">
        <div id="viewbody"></div>
      </main>
    </div>
    <div id="tooltip"></div>
    <script>
    (function () {
      'use strict';
      var CSRF = '__TB_CSRF__';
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
        if (v == null || !isFinite(v)) return '—';
        if (v < 0) return '-' + money(-v);
        if (v === 0) return '$0.00';
        if (v < 0.0000005) return '<$0.000001';
        if (v < 0.01) {
          var d = Math.max(3, Math.min(6, Math.ceil(-Math.log10(v)) + 1));
          return '$' + v.toFixed(d);
        }
        if (v >= 1000) return '$' + v.toLocaleString('en-US', { minimumFractionDigits: 2, maximumFractionDigits: 2 });
        return '$' + v.toFixed(2);
      };
      var fmtRate = function (n) {
        if (!isFinite(n)) return '0';
        if (n >= 1000) return (n / 1000).toFixed(1) + 'k';
        return n < 10 ? n.toFixed(1) : String(Math.round(n));
      };
      var dayLabel = function (iso) {
        if (!iso) return '';
        var s = String(iso).trim();
        if (/^\d{1,2}:\d{2}$/.test(s)) return s;
        var hm = s.match(/^\d{4}-\d{2}-\d{2}[T ](\d{2}:\d{2})/);
        if (hm) {
          if (/[Zz]|[+-]\d{2}:?\d{2}$/.test(s)) {
            var dt = new Date(s);
            if (!isNaN(dt.getTime())) return dt.toLocaleTimeString('en-US', { hour: '2-digit', minute: '2-digit', hour12: false });
          }
          return hm[1];
        }
        if (/^\d{4}-\d{2}-\d{2}$/.test(s)) {
          var d = new Date(s + 'T00:00:00Z');
          if (!isNaN(d.getTime())) return d.toLocaleDateString('en-US', { month: 'short', day: 'numeric', timeZone: 'UTC' });
        }
        var parsed = new Date(s);
        if (!isNaN(parsed.getTime())) return parsed.toLocaleDateString('en-US', { month: 'short', day: 'numeric', timeZone: 'UTC' });
        return s;
      };
      var VALID_COST_SOURCES = { billed: 1, local: 1, subscription: 1, unknown: 1, estimated: 1, mixed: 1 };
      function openAppInfo(name) {
        var target = String(name || '').toLowerCase();
        var apps = (data && data.openApps) || [];
        for (var i = 0; i < apps.length; i++) {
          if (String(apps[i].name || '').toLowerCase() === target) return apps[i];
        }
        return null;
      }
      function inferCostSource(item, ctx) {
        var raw = item && item.costSource;
        if (raw && VALID_COST_SOURCES[raw]) return raw;
        ctx = ctx || {};
        var spend = item && item.spend != null ? Number(item.spend) : 0;
        var tokens = item && item.tokens != null ? Number(item.tokens) : 0;
        var tm = String(ctx.trackingMode || '').toLowerCase();
        var nm = String(ctx.name || (item && item.name) || '').toLowerCase();
        if (!tm && nm && ctx.kind !== 'model' && ctx.kind !== 'gateway') {
          var oa = openAppInfo(nm);
          if (oa && oa.trackingMode) tm = String(oa.trackingMode).toLowerCase();
        }
        var isLocalDb = tm === 'local-db' || tm === 'log' || nm.indexOf('antigravity') >= 0;
        var isLocal = tm === 'local' || nm.indexOf('(local)') >= 0;
        if (spend > 0) {
          if (isLocalDb || isLocal || (item && (item.localTokens || 0) > 0)) return 'mixed';
          return 'billed';
        }
        if (ctx.fallbackSource && VALID_COST_SOURCES[ctx.fallbackSource]) return ctx.fallbackSource;
        if (isLocalDb) return 'unknown';
        if (isLocal) return 'local';
        if (ctx.kind === 'gateway') return tokens > 0 ? 'unknown' : 'billed';
        if (data && data.live && data.live.localOnly && ctx.kind === 'model') return 'local';
        if (tokens > 0) return 'unknown';
        if (tm && tm !== 'proxy') return 'unknown';
        return ctx.kind === 'model' ? 'unknown' : 'billed';
      }
      function spendParts(spend, cs, tokens) {
        var hasSpend = spend != null && isFinite(spend) && spend > 0;
        if (cs === 'billed') {
          return { text: money(spend || 0), tag: '', title: 'Billed spend', muted: false, unknown: false, estimated: false };
        }
        if (cs === 'estimated') {
          return hasSpend
            ? { text: '~' + money(spend), tag: 'est.', title: 'Estimated spend (not billed)', muted: false, unknown: false, estimated: true }
            : { text: '—', tag: 'est.', title: 'No estimated spend', muted: true, unknown: true, estimated: true };
        }
        if (cs === 'local') {
          return hasSpend
            ? { text: money(spend), tag: 'local', title: 'Local + billed spend', muted: false, unknown: false, estimated: false }
            : { text: 'local', tag: '', title: 'Local model/runtime (unmetered)', muted: true, unknown: true, estimated: false };
        }
        if (cs === 'subscription') {
          return hasSpend
            ? { text: money(spend), tag: 'plan', title: 'Subscription plan + metered spend', muted: false, unknown: false, estimated: false }
            : { text: 'plan', tag: '', title: 'Covered by subscription plan (not API-billed)', muted: true, unknown: true, estimated: false };
        }
        if (cs === 'mixed') {
          return hasSpend
            ? { text: money(spend), tag: 'partial', title: 'Billed portion only; also includes unbilled/local usage', muted: false, unknown: false, estimated: false }
            : { text: '—', tag: 'mixed', title: 'Mixed sources; no billed spend reported', muted: true, unknown: true, estimated: false };
        }
        return hasSpend
          ? { text: money(spend), tag: 'partial', title: 'Partial spend reported', muted: false, unknown: false, estimated: false }
          : { text: '—', tag: '', title: (tokens > 0 ? 'Cost not reported for this source' : 'No billed spend tracked'), muted: true, unknown: true, estimated: false };
      }
      function fmtSpendHTML(spend, cs, tokens) {
        var p = spendParts(spend, cs, tokens);
        var cls = p.muted ? ' class="prov-muted"' : '';
        var tag = p.tag ? '<span class="prov-tag' + (p.estimated ? ' prov-est' : '') + '">' + esc(p.tag) + '</span>' : '';
        return '<span' + cls + ' title="' + esc(p.title) + '">' + esc(p.text) + '</span>' + tag;
      }
      function fmtSpendPlain(spend, cs, tokens) {
        var p = spendParts(spend, cs, tokens);
        return p.tag ? (p.text + ' (' + p.tag + ')') : p.text;
      }
      // Savings comparability tracks pricing coverage: coveredSpend is the billed spend
      // on models with a direct rate (backend includedInSavings). unmatchedSpend measures
      // a different thing — app-level attribution residual — and must not gate savings.
      function savingsMeta(obj) {
        var totalSpend = (obj && obj.spend) || 0;
        var coveredSpend = (obj && obj.coveredSpend != null && isFinite(obj.coveredSpend))
          ? Math.max(0, Math.min(Number(obj.coveredSpend), Math.max(0, totalSpend)))
          : (obj && obj.models || []).reduce(function (s, m) {
              var cs = inferCostSource(m, { kind: 'model' });
              var comparable = (cs === 'billed' || cs === 'mixed') && (m.spend || 0) > 0 && (m.directEstimate || 0) > 0;
              return s + (comparable ? (m.spend || 0) : 0);
            }, 0);
        var unpricedSpend = Math.max(0, totalSpend - coveredSpend);
        var coveragePct = (obj && obj.coveragePct != null && isFinite(obj.coveragePct))
          ? Math.max(0, Math.min(100, obj.coveragePct))
          : (totalSpend > 0 ? Math.min(100, coveredSpend / totalSpend * 100) : (coveredSpend > 0 ? 100 : 0));
        var directEst = (obj && obj.directListPrice) || 0;
        var hasComparison = directEst > 0 && coveredSpend > 0;
        var isPartial = totalSpend > 0 && (unpricedSpend > 0.0000005 || coveragePct < 99.5);
        return {
          totalSpend: totalSpend,
          coveredSpend: coveredSpend,
          unpricedSpend: unpricedSpend,
          coveragePct: coveragePct,
          hasComparison: hasComparison,
          isPartial: isPartial
        };
      }
      function iconSrc(name, bid, id) {
        var rev = (data && data.iconRevision) || 1;
        if (id) return '/api/icon?id=' + encodeURIComponent(id) + '&v=' + encodeURIComponent(rev);
        return '/api/icon?name=' + encodeURIComponent(name || '') + (bid ? '&bid=' + encodeURIComponent(bid) : '') + '&v=' + encodeURIComponent(rev);
      }
      var data = null, view = 'overview', period = '1 Week', mode = 'combined', curBuckets = [], appSort = { key: 'tokens', desc: true }, modelSort = { key: 'tokens', desc: true }, appQuery = '', modelQuery = '', logoQuery = '';
      function range() { return (data && data.ranges && data.ranges[period]) || { tokens: 0, proxyTokens: 0, localTokens: 0, spend: 0, requests: 0, directListPrice: 0, savings: 0, savingsPct: 0, apps: [], models: [], daily: [] }; }
      // 1 Day carries UTC hourly buckets plus an unallocated residual; every other
      // period falls back to daily buckets.
      function chartBuckets(rng) {
        if (rng && rng.hourly && rng.hourly.length) return rng.hourly;
        return (rng && rng.daily) || [];
      }
      function hourlyUnallocNote(rng) {
        if (!rng || !rng.hourly || !rng.hourly.length) return '';
        var u = rng.hourlyUnallocated;
        if (!u || !isFinite(u.tokens) && !isFinite(u.spend)) return '';
        if (!((u.spend || 0) > 0.0000005) && !((u.tokens || 0) > 0.5)) return '';
        return '<span class="prov-tag prov-est" title="Usage the local ledger could not pin to a UTC hour; excluded from hourly buckets, still counted in the period totals">unallocated ' + esc(money(u.spend || 0)) + ' · ' + esc(fmtTok(u.tokens || 0)) + ' tok</span>';
      }
      var RATE_SOURCE_LABELS = { configured: 'custom rate', builtin: 'list rate', unsupported: 'unpriced' };
      var MIX_SOURCE_LABELS = { measured: 'measured mix', range_output_assumed_cache: 'estimated mix', assumed: 'assumed mix' };
      function modelProvBadge(m) {
        if (!m) return '';
        var rate = RATE_SOURCE_LABELS[m.rateSource];
        var mix = MIX_SOURCE_LABELS[m.mixSource];
        if (!rate && !mix) return '';
        var text = [];
        if (rate) text.push(rate);
        if (mix) text.push(mix);
        var title = [];
        if (rate) title.push('Pricing: ' + (m.rateSource === 'configured' ? 'user-configured rates' : m.rateSource === 'builtin' ? 'built-in list prices' : 'no rate available'));
        if (mix) title.push('Token mix: ' + (m.mixSource === 'measured' ? 'measured from requests' : m.mixSource === 'range_output_assumed_cache' ? 'output share measured, cache hit assumed' : 'assumed defaults'));
        return '<span class="prov-tag' + (m.priced === false ? ' prov-est' : '') + '" title="' + esc(title.join(' · ')) + '">' + esc(text.join(' · ')) + '</span>';
      }
      function postAPI(url) { fetch(url, { method: 'POST', headers: { 'X-TokenBurn-Token': CSRF } }); }
      function applyThemeCSS(t) {
        var st = $('runtime-theme'); if (!st) return;
        if (t === 'litellm') {
          st.textContent = ':root{--bg:#070a18;--canvas:#070a18;--panel:#0d1226;--panel2:#10162f;--rail:#10162f;--line:rgba(148,163,184,0.16);--ink:#f1f5f9;--muted:#94a3b8;--amber:#597fff;--emerald:#34d399;--from:#597fff;--to:#38bdf8;--ring:rgba(89,127,255,0.22);--select:#0117be;--selected:#ffffff;}';
        } else if (t === 'ember') {
          st.textContent = ':root{--bg:#09090b;--canvas:#09090b;--panel:#111114;--panel2:#16161a;--rail:#16161a;--line:rgba(255,255,255,0.09);--ink:#f4f4f5;--muted:#8f8f98;--amber:#ffb340;--emerald:#34d399;--from:#ff9128;--to:#ffce70;--ring:#ffb34028;--select:#ffb340;--selected:#241703;}';
        } else {
          st.textContent = ':root{--bg:#f6f8fc;--canvas:#f6f8fc;--panel:#ffffff;--panel2:#f1f4fa;--rail:#f1f4fa;--line:rgba(10,15,50,0.09);--ink:#0a0f32;--muted:#475569;--amber:#0117be;--emerald:#059669;--from:#0117be;--to:#597fff;--ring:rgba(1,23,190,0.12);--select:#0117be;--selected:#ffffff;}';
        }
      }

      function renderOpenApps(apps) {
        var box = $('openapps');
        var visible = (apps || []).filter(function (a) { return a.running || a.streaming || (a.todayTokens || 0) > 0; }).slice(0, 6);
        box.innerHTML = visible.map(function (a) {
          var st = a.streaming ? fmtRate(a.tokPerSec) + ' tok/s' : (a.todayTokens > 0 ? fmtTok(a.todayTokens) : 'open');
          return '<span class="chip clickable" data-dk="app" data-dn="' + esc(a.name) + '" title="Click for details"><span class="chipbadge"><img src="' + esc(iconSrc(a.name, a.bundleID)) + '" alt=""/></span><b>' + esc(a.name) + '</b><span style="color:var(--muted)">' + esc(st) + '</span></span>';
        }).join('');
      }

      function renderChartSVG(daily) {
        if (!daily || !daily.length) { curBuckets = []; return '<div class="empty">No daily data yet</div>'; }
        curBuckets = daily;
        var W = 860, H = 200, padL = 50, padR = 20, padT = 18, padB = 26;
        var iw = W - padL - padR, ih = H - padT - padB, n = daily.length, slot = iw / n;
        var vals = daily.map(function (d) { return mode === 'spend' ? (d.spend || 0) : (d.tokens || 0); });
        var maxV = Math.max.apply(null, vals.concat([0.0001]));
        var cx = function (i) { return n === 1 ? padL + iw / 2 : padL + i * slot + slot / 2; };
        var s = ['<svg viewBox="0 0 ' + W + ' ' + H + '">'];
        for (var g = 0; g <= 3; g++) {
          var y = padT + ih * (1 - g / 3);
          s.push('<line x1="' + padL + '" y1="' + y + '" x2="' + (W - padR) + '" y2="' + y + '" stroke="var(--line)" stroke-dasharray="3 4"/>');
          s.push('<text x="' + (padL - 8) + '" y="' + (y + 4) + '" fill="var(--muted)" font-size="11" text-anchor="end">' + (mode === 'spend' ? money(maxV * g / 3) : fmtTok(maxV * g / 3)) + '</text>');
        }
        function trace(arr, col, alpha) {
          var pts = arr.map(function (v, i) { return [cx(i), padT + ih - v / maxV * ih]; });
          if (pts.length === 1) {
            var y0 = pts[0][1].toFixed(1), xL = (padL + iw * 0.2).toFixed(1), xR = (padL + iw * 0.8).toFixed(1);
            s.push('<path d="M' + xL + ' ' + y0 + ' H' + xR + ' V' + (padT + ih) + ' H' + xL + 'Z" fill="' + col + '" opacity="' + alpha + '"/>');
            s.push('<line x1="' + xL + '" y1="' + y0 + '" x2="' + xR + '" y2="' + y0 + '" stroke="' + col + '" stroke-width="2.4" stroke-linecap="round"/>');
            s.push('<circle cx="' + pts[0][0].toFixed(1) + '" cy="' + y0 + '" r="4.5" fill="' + col + '"/>');
            return;
          }
          var d = 'M' + pts[0][0].toFixed(1) + ' ' + pts[0][1].toFixed(1);
          for (var i = 1; i < pts.length; i++) {
            var mx = ((pts[i - 1][0] + pts[i][0]) / 2).toFixed(1);
            d += ' C' + mx + ' ' + pts[i - 1][1].toFixed(1) + ' ' + mx + ' ' + pts[i][1].toFixed(1) + ' ' + pts[i][0].toFixed(1) + ' ' + pts[i][1].toFixed(1);
          }
          s.push('<path d="' + d + ' V' + (padT + ih) + ' H' + pts[0][0].toFixed(1) + 'Z" fill="' + col + '" opacity="' + alpha + '"/>');
          s.push('<path d="' + d + '" fill="none" stroke="' + col + '" stroke-width="2.4" stroke-linecap="round"/>');
        }
        if (mode === 'localproxy') {
          trace(daily.map(function (d) { return d.localTokens || 0; }), '#34d399', 0.14);
          trace(daily.map(function (d) { return d.proxyTokens || 0; }), 'var(--from)', 0.16);
        } else if (mode === 'combined') {
          trace(vals, 'var(--from)', 0.16);
          var maxS = Math.max.apply(null, daily.map(function (d) { return d.spend || 0; }).concat([0]));
          if (maxS > 0) {
            var spts = daily.map(function (d, i) { return [cx(i), padT + ih - (d.spend || 0) / maxS * ih]; });
            var sd = 'M' + spts[0][0].toFixed(1) + ' ' + spts[0][1].toFixed(1);
            for (var j = 1; j < spts.length; j++) {
              var smx = ((spts[j - 1][0] + spts[j][0]) / 2).toFixed(1);
              sd += ' C' + smx + ' ' + spts[j - 1][1].toFixed(1) + ' ' + smx + ' ' + spts[j][1].toFixed(1) + ' ' + spts[j][0].toFixed(1) + ' ' + spts[j][1].toFixed(1);
            }
            s.push('<path d="' + sd + '" fill="none" stroke="#fb7185" stroke-width="2.0" stroke-linecap="round" opacity="0.9"/>');
          }
        } else {
          trace(vals, mode === 'spend' ? '#fb7185' : 'var(--from)', 0.16);
        }
        var step = Math.max(1, Math.ceil(n / 7));
        for (var i = 0; i < n; i += step) {
          s.push('<text x="' + cx(i).toFixed(1) + '" y="' + (H - 6) + '" fill="var(--muted)" font-size="11" text-anchor="middle">' + esc(dayLabel(daily[i].date)) + '</text>');
        }
        for (var i = 0; i < n; i++) {
          s.push('<rect data-i="' + i + '" x="' + (padL + i * slot).toFixed(1) + '" y="' + padT + '" width="' + slot.toFixed(1) + '" height="' + ih + '" fill="transparent"/>');
        }
        s.push('</svg>');
        return s.join('');
      }

      function renderOverview(rng) {
        var html = '';
        if (data.live && data.live.localOnly) {
          html += '<section class="card" style="padding:12px 16px;display:flex;align-items:center;gap:12px"><span class="pill-tag live">Local-only mode</span><span class="grow" style="font-size:12.5px;color:var(--muted)">Tracking local harnesses (Claude Code, Codex, Factory, Antigravity, Ollama). Connect a LiteLLM proxy for spend &amp; team budgets.</span><button class="btn primary" id="connectgwbtn">Connect LiteLLM</button></section>';
        }
        var sm = savingsMeta(rng);
        var rngCs = rng.costSource && VALID_COST_SOURCES[rng.costSource] ? rng.costSource : null;
        var billedVal = money(rng.spend || 0), billedNote = 'Billed by proxy', billedStyle = '';
        if (rngCs === 'estimated') {
          billedVal = (rng.spend || 0) > 0 ? '~' + money(rng.spend) : '—';
          billedNote = 'Estimated (not billed)';
        } else if (rngCs === 'local' && !(rng.spend > 0)) {
          billedVal = 'local'; billedNote = 'Local runtime (unmetered)'; billedStyle = ' style="color:var(--muted)"';
        } else if (rngCs === 'subscription' && !(rng.spend > 0)) {
          billedVal = 'plan'; billedNote = 'Covered by subscription'; billedStyle = ' style="color:var(--muted)"';
        } else if (rngCs === 'unknown' && !(rng.spend > 0)) {
          billedVal = '—'; billedNote = 'Cost not reported'; billedStyle = ' style="color:var(--muted)"';
        } else if (!(rng.spend > 0) && (rng.tokens || 0) > 0 && ((data.live && data.live.localOnly) || !(rng.proxyTokens > 0))) {
          billedVal = '—'; billedNote = 'No metered proxy spend'; billedStyle = ' style="color:var(--muted)"';
        } else if ((rng.spend || 0) > 0 && ((rng.localTokens || 0) > 0 || rngCs === 'mixed')) {
          billedNote = 'Billed by proxy · excludes unbilled';
        } else if (!(rng.spend > 0) && !(rng.tokens > 0)) {
          billedVal = '$0.00'; billedNote = 'No usage in period';
        }
        if ((rng.unpricedSpend || 0) > 0.0000005) billedNote += ' · ' + money(rng.unpricedSpend) + ' unpriced';
        var directVal = sm.hasComparison ? ('~' + money(rng.directListPrice)) : '—';
        var directStyle = sm.hasComparison ? '' : ' style="color:var(--muted)"';
        var directNote = sm.hasComparison
          ? (sm.isPartial ? ('Est. on ' + sm.coveragePct.toFixed(0) + '% of billed spend' + ((sm.unpricedSpend || 0) > 0.0000005 ? ' · ' + money(sm.unpricedSpend) + ' unpriced' : '')) : 'Cache-aware list-price est.')
          : 'No comparable billed usage';
        var savNeg = (rng.savings || 0) < 0;
        var savVal = sm.hasComparison ? ((savNeg ? '' : '~') + money(rng.savings)) : '—';
        var savStyle = !sm.hasComparison ? ' style="color:var(--muted)"' : (savNeg ? ' style="color:var(--rose)"' : '');
        var savNote = !sm.hasComparison
          ? 'No comparable billed usage'
          : ((savNeg ? Math.abs(rng.savingsPct || 0).toFixed(1) + '% above direct' : (rng.savingsPct || 0).toFixed(1) + '% below direct') + (sm.isPartial ? ' · ' + sm.coveragePct.toFixed(0) + '% covered' : ''));
        html += '<section class="card kpis" id="kpis">' +
          '<div class="kpi"><div class="label">Tokens burned</div><div class="value">' + fmtTok(rng.tokens) + '</div><div class="note">' + fmtTok(rng.localTokens) + ' local · ' + fmtTok(rng.completion) + ' out</div></div>' +
          '<div class="kpi"><div class="label">Billed spend</div><div class="value"' + billedStyle + '>' + esc(billedVal) + '</div><div class="note">' + esc(billedNote) + '</div></div>' +
          '<div class="kpi"><div class="label">Direct API est.</div><div class="value"' + directStyle + '>' + esc(directVal) + '</div><div class="note">' + esc(directNote) + '</div></div>' +
          '<div class="kpi clickable" data-dk="savings" data-dn="' + esc(period) + '" title="Click for per-model savings breakdown"><div class="label">Est. savings ›</div><div class="value"' + savStyle + '>' + esc(savVal) + '</div><div class="note">' + esc(savNote) + '</div></div>';
        var kb = data.keyBudget, sub = data.subscriptions;
        if (kb && (kb.maxBudget > 0 || kb.teamMaxBudget > 0)) {
          var resetTxt = '';
          if (kb.resetAtEpoch) {
            var hrs = Math.max(0, (kb.resetAtEpoch - Date.now() / 1000) / 3600);
            resetTxt = hrs >= 24 ? (' · resets in ' + Math.round(hrs / 24) + 'd') : (' · resets in ' + Math.max(1, Math.round(hrs)) + 'h');
          }
          if (kb.maxBudget > 0) {
            var pct = Math.min(100, kb.spend / kb.maxBudget * 100);
            html += '<div id="quota"><strong>Key budget ' + money(kb.spend) + ' / ' + money(kb.maxBudget) + '</strong><div class="bar"><i style="width:' + pct + '%"></i></div><span>' + pct.toFixed(0) + '%' + resetTxt + '</span></div>';
          }
          if (kb.teamMaxBudget > 0) {
            var tsp = kb.teamSpend || 0, tpct = Math.min(100, tsp / kb.teamMaxBudget * 100), tOver = tsp >= kb.teamMaxBudget;
            var tLim = (kb.teamRpmLimit ? ' · ' + kb.teamRpmLimit + ' RPM' : '') + (kb.teamTpmLimit ? ' · ' + fmtTok(kb.teamTpmLimit) + ' TPM' : '');
            html += '<div id="quota"><strong' + (tOver ? ' style="color:#fb7185"' : '') + '>Team budget' + (kb.teamId ? ' (' + esc(kb.teamId) + ')' : '') + ' ' + money(tsp) + ' / ' + money(kb.teamMaxBudget) + (tOver ? ' · OVER BUDGET' : '') + '</strong><div class="bar"><i style="width:' + tpct + '%' + (tOver ? ';background:#fb7185' : '') + '"></i></div><span>' + tpct.toFixed(0) + '%' + tLim + '</span></div>';
          }
        }
        if (sub && sub.enabled) {
          var spct = sub.monthlyCapUSD > 0 ? Math.min(100, sub.mtdTotalUSD / sub.monthlyCapUSD * 100) : 0;
          html += '<div id="substrip"><strong>Monthly AI ' + money(sub.mtdTotalUSD) + (sub.monthlyCapUSD > 0 ? ' / ' + money(sub.monthlyCapUSD) : '') + '</strong>' +
            (sub.monthlyCapUSD > 0 ? '<div class="bar"><i style="width:' + spct + '%"></i></div>' : '') +
            '<span>' + money(sub.monthlySubsUSD) + '/mo subs + ' + money(sub.mtdAPISpendUSD) + ' MTD API</span>' +
            (data.insights && isFinite(data.insights.forecast) ? '<span style="' + (sub.monthlyCapUSD > 0 && data.insights.forecast > sub.monthlyCapUSD ? 'color:var(--amber);font-weight:600' : '') + '">· projects ~' + money(data.insights.forecast) + '/mo est.</span>' : '') +
            (rng.allDirectEstimate > 0 ? '<span class="roi-pos">' + period + ' API-equiv ~' + money(rng.allDirectEstimate) + '</span>' : '') + '</div>';
        }
        html += '</section>';

        var chartBk = chartBuckets(rng);
        var hourlyChart = chartBk.length && rng.hourly && rng.hourly.length;
        html += '<section class="card"><div class="cardhead"><h2>Usage</h2><div class="legend">' +
          (mode === 'localproxy' ? '<span><span class="sw" style="background:var(--from)"></span>Proxy</span><span><span class="sw" style="background:#34d399"></span>Local</span>' : mode === 'combined' ? '<span><span class="sw" style="background:var(--from)"></span>Tokens</span><span><span class="sw" style="background:#fb7185"></span>Spend $</span>' : '') +
          (hourlyChart ? '<span class="prov-muted">UTC hours</span>' : '') + hourlyUnallocNote(rng) +
          '</div><div class="spacer"></div><div class="seg" id="modes">' +
          '<button data-m="combined" class="' + (mode === 'combined' ? 'on' : '') + '">Combined</button>' +
          '<button data-m="tokens" class="' + (mode === 'tokens' ? 'on' : '') + '">Tokens</button>' +
          '<button data-m="localproxy" class="' + (mode === 'localproxy' ? 'on' : '') + '">Local vs Proxy</button>' +
          '<button data-m="spend" class="' + (mode === 'spend' ? 'on' : '') + '">Spend</button></div></div><div id="chart">' + renderChartSVG(chartBk) + '</div></section>';

        var liveRows = (data.openApps || []).filter(function (a) { return a.running || a.streaming || (a.todayTokens || 0) > 0; }).slice(0, 4).map(function (a) {
          return '<div class="row clickable" data-dk="app" data-dn="' + esc(a.name) + '"><span class="appbadge ' + (a.streaming ? 'streaming' : '') + '"><span class="disc"><img src="' + esc(iconSrc(a.name, a.bundleID)) + '" alt=""></span></span><div class="grow"><b>' + esc(a.name) + '</b><br><small style="color:var(--muted)">' + esc(a.trackingMode || 'proxy') + '</small></div><b>' + (a.streaming ? fmtRate(a.tokPerSec) + ' tok/s' : fmtTok(a.todayTokens || 0)) + '</b><span class="chev">›</span></div>';
        }).join('') || '<div class="empty">No active sessions</div>';

        var bHTML = '';
        if (sub && sub.enabled) {
          var rem = sub.monthlyCapUSD ? Math.max(0, sub.monthlyCapUSD - sub.mtdTotalUSD) : 0;
          var bpct = sub.monthlyCapUSD ? Math.min(100, sub.mtdTotalUSD / sub.monthlyCapUSD * 100) : 0;
          bHTML = '<div style="font-size:28px;font-weight:700;letter-spacing:-0.04em">' + money(rem) + '</div><div style="color:var(--muted);font-size:12px">remaining of ' + money(sub.monthlyCapUSD || sub.mtdTotalUSD) + '</div><div class="bar" style="margin:12px 0;height:6px"><i style="width:' + bpct + '%"></i></div>';
        } else if (kb && kb.maxBudget > 0) {
          var krem = Math.max(0, kb.maxBudget - kb.spend);
          var kpct = Math.min(100, kb.spend / kb.maxBudget * 100);
          bHTML = '<div style="font-size:28px;font-weight:700;letter-spacing:-0.04em">' + money(krem) + '</div><div style="color:var(--muted);font-size:12px">remaining of ' + money(kb.maxBudget) + '</div><div class="bar" style="margin:12px 0;height:6px"><i style="width:' + kpct + '%"></i></div>';
        } else {
          bHTML = '<div class="empty">Configure a monthly budget in Budgets or Preferences.</div>';
        }
        html += '<div class="pair"><section class="card"><div class="cardhead"><h2>Live sessions</h2></div>' + liveRows + '</section>' +
          '<section class="card"><div class="cardhead"><h2>Budget</h2><div class="spacer"></div><button class="btn" id="editprefs">Edit</button></div>' + bHTML + '</section></div>';

        var mRows = (rng.models || []).slice().filter(function (m) {
          return !modelQuery || String(m.name || '').toLowerCase().indexOf(modelQuery.toLowerCase()) >= 0;
        }).sort(function (a, b) {
          if (modelSort.key === 'name') {
            var an = String(a.name || '').toLowerCase(), bn = String(b.name || '').toLowerCase();
            return modelSort.desc ? (an > bn ? -1 : 1) : (an < bn ? -1 : 1);
          }
          return modelSort.desc ? (b[modelSort.key] || 0) - (a[modelSort.key] || 0) : (a[modelSort.key] || 0) - (b[modelSort.key] || 0);
        }).slice(0, 8);
        var mCaps = (kb && kb.modelMaxBudget) || {}, mSpends = (kb && kb.modelSpend) || {};
        var models = mRows.map(function (m) {
          var cap = mCaps[m.name];
          var capNote = cap > 0 ? '<br><small style="color:var(--muted)">cap ' + money(mSpends[m.name] || m.spend) + ' / ' + money(cap) + '</small>' : '';
          var mCs = inferCostSource(m, { kind: 'model' });
          var mComparable = (mCs === 'billed' || mCs === 'mixed') && (m.spend || 0) > 0 && (m.directEstimate || 0) > 0;
          var mSavCell = mComparable
            ? '<span class="' + ((m.savings || 0) < 0 ? 'sav-neg' : 'sav-pos') + '">' + ((m.savings || 0) < 0 ? '' : '~') + money(m.savings) + '</span>'
            : '<span class="prov-muted">—</span>';
          var mDirCell = (m.directEstimate || 0) > 0 ? ('~' + money(m.directEstimate)) : '<span class="prov-muted">—</span>';
          return '<tr class="clickable" data-dk="model" data-dn="' + esc(m.name) + '"><td><div style="display:flex;align-items:center;gap:8px"><span class="appbadge"><span class="disc"><img src="' + esc(iconSrc(m.name)) + '" alt=""></span></span><div><b>' + esc(m.name) + '</b>' + modelProvBadge(m) + capNote + '</div></div></td><td class="num">' + fmtTok(m.tokens) + '</td><td class="num">' + mDirCell + '</td><td class="num">' + fmtSpendHTML(m.spend, mCs, m.tokens) + '</td><td class="num">' + mSavCell + '<span class="chev">›</span></td></tr>';
        }).join('') || '<tr><td colspan="5" class="empty">No model data yet</td></tr>';
        html += '<section class="card"><div class="cardhead"><h2>Top models</h2><div class="spacer"></div><input class="search" id="modelsearch" placeholder="Search models" value="' + esc(modelQuery) + '"/></div><table><thead><tr><th data-ms="name" style="cursor:pointer">Model</th><th class="num" data-ms="tokens" style="cursor:pointer">Tokens</th><th class="num" data-ms="directEstimate" style="cursor:pointer">Direct est.</th><th class="num" data-ms="spend" style="cursor:pointer">Spend</th><th class="num" data-ms="savings" style="cursor:pointer">Est. savings</th></tr></thead><tbody>' + models + '</tbody></table></section>';
        return html;
      }

      function renderBudgets() {
        var sub = data.subscriptions || { enabled: false, monthlySubsUSD: 0, mtdAPISpendUSD: 0, mtdTotalUSD: 0, monthlyCapUSD: 0, items: [] };
        var tot = sub.mtdTotalUSD || 0, cap = sub.monthlyCapUSD || Math.max(tot, 100);
        var uPct = Math.min(100, tot / cap * 100);
        var sPct = tot > 0 ? uPct * (sub.monthlySubsUSD / tot) : 0;
        var rows = (sub.items || []).map(function (it) {
          return '<div class="row"><span class="appbadge"><span class="disc"><img src="' + esc(iconSrc(it.name)) + '" alt=""></span></span><div class="grow"><b>' + esc(it.name) + '</b><br><small style="color:var(--muted)">' + esc(it.tier) + '</small></div><b>' + money(it.monthlyUSD) + '/mo</b></div>';
        }).join('') || '<div class="empty">No plans configured yet. Click + Add plan to track subscriptions.</div>';
        return '<section class="card"><div class="cardhead"><h2>Subscriptions &amp; Monthly overview</h2><div class="spacer"></div><button class="btn primary" id="addplanbtn">+ Add plan</button></div>' +
          '<div class="subgrid"><div><div class="dial" style="background:conic-gradient(var(--amber) 0 ' + sPct + '%, #60befd ' + sPct + '% ' + uPct + '%, var(--line) ' + uPct + '%)"><div><small style="color:var(--muted)">Monthly total</small><strong>' + money(tot) + '</strong><small style="color:var(--muted)">of ' + money(cap) + '</small></div></div>' +
          '<div class="row"><span class="grow">Subscriptions</span><b>' + money(sub.monthlySubsUSD) + '</b></div>' +
          '<div class="row"><span class="grow">Metered API</span><b>' + money(sub.mtdAPISpendUSD) + '</b></div></div>' +
          '<div>' + rows + '</div></div></section>';
      }

      // ---- Operations (P2): reconciliation, live fleet, model comparison, routing advisor, runway ----
      var opsSessionSort = { key: 'spend', desc: true }, opsModelSort = { key: 'spend', desc: true }, opsQuery = { sessions: '', models: '' };
      function opsFeed() { return (data && data.operations) || null; }
      function opsFresh() {
        var od = opsFeed();
        if (!od || !od.lastSuccessEpoch) return { ok: false, age: -1, label: 'no feed' };
        var age = Math.max(0, Math.round(Date.now() / 1000 - od.lastSuccessEpoch));
        var label = age < 60 ? age + 's ago' : (age < 3600 ? Math.round(age / 60) + 'm ago' : (age / 3600).toFixed(1) + 'h ago');
        return { ok: age < 180, age: age, label: label };
      }
      function opsSorted(rows, sort) {
        return (rows || []).slice().sort(function (a, b) {
          if (sort.key === 'name') {
            var an = String(a.name || '').toLowerCase(), bn = String(b.name || '').toLowerCase();
            return sort.desc ? (an > bn ? -1 : 1) : (an < bn ? -1 : 1);
          }
          return sort.desc ? (b[sort.key] || 0) - (a[sort.key] || 0) : (a[sort.key] || 0) - (b[sort.key] || 0);
        });
      }
      function opsDot(level) { return level === 'alert' ? '#fb7185' : level === 'warn' ? 'var(--amber)' : 'var(--emerald)'; }
      function opsSignalRows(items, emptyText) {
        return (items && items.length ? items : []).map(function (s) {
          return '<div class="row"><span class="dot" style="background:' + opsDot(s[0]) + '"></span><span class="grow">' + s[1] + '</span><span style="color:var(--muted);font-size:11px">' + esc(String(s[0]).toUpperCase()) + '</span></div>';
        }).join('') || '<div class="empty">' + esc(emptyText) + '</div>';
      }
      function opsChart(daily, attrPct) {
        if (!daily || !daily.length) return '<div class="empty">No daily data yet</div>';
        curBuckets = daily;
        var W = 860, H = 190, padL = 50, padR = 20, padT = 18, padB = 26;
        var iw = W - padL - padR, ih = H - padT - padB, n = daily.length, slot = iw / n;
        var vals = daily.map(function (d) { return d.spend || 0; });
        var maxV = Math.max.apply(null, vals.concat([0.0001]));
        var cx = function (i) { return n === 1 ? padL + iw / 2 : padL + i * slot + slot / 2; };
        var s = ['<svg viewBox="0 0 ' + W + ' ' + H + '">'];
        for (var g = 0; g <= 3; g++) {
          var y = padT + ih * (1 - g / 3);
          s.push('<line x1="' + padL + '" y1="' + y + '" x2="' + (W - padR) + '" y2="' + y + '" stroke="var(--line)" stroke-dasharray="3 4"/>');
          s.push('<text x="' + (padL - 8) + '" y="' + (y + 4) + '" fill="var(--muted)" font-size="11" text-anchor="end">' + money(maxV * g / 3) + '</text>');
        }
        function trace(arr, col) {
          var pts = arr.map(function (v, i) { return [cx(i), padT + ih - v / maxV * ih]; });
          if (pts.length === 1) { s.push('<circle cx="' + pts[0][0].toFixed(1) + '" cy="' + pts[0][1].toFixed(1) + '" r="4" fill="' + col + '"/>'); return; }
          var d = 'M' + pts.map(function (p) { return p[0].toFixed(1) + ' ' + p[1].toFixed(1); }).join(' L');
          s.push('<path d="' + d + '" fill="none" stroke="' + col + '" stroke-width="2.2" stroke-linecap="round"/>');
        }
        trace(vals, '#fb7185');
        trace(daily.map(function (d) { return (d.spend || 0) * attrPct; }), 'var(--emerald)');
        var step = Math.max(1, Math.ceil(n / 7));
        for (var i = 0; i < n; i += step) {
          var lab = String(daily[i].date || '');
          s.push('<text x="' + cx(i).toFixed(1) + '" y="' + (H - 6) + '" fill="var(--muted)" font-size="11" text-anchor="middle">' + esc(lab.indexOf('-') < 0 ? lab : dayLabel(lab)) + '</text>');
        }
        for (var j = 0; j < n; j++) s.push('<rect data-i="' + j + '" x="' + (padL + j * slot).toFixed(1) + '" y="' + padT + '" width="' + slot.toFixed(1) + '" height="' + ih + '" fill="transparent"/>');
        s.push('</svg>');
        return s.join('');
      }
      function reconFlags(rng, ctx) {
        var f = [], fresh = opsFresh(), od = opsFeed();
        ['apps', 'models'].forEach(function (key) {
          var rows = rng[key] || [];
          var delta = rows.reduce(function (s, r) { return s + (r.tokens || 0); }, 0) - rng.tokens;
          if (Math.abs(delta) > 0.5) f.push(['alert', key + ': ' + fmtTok(Math.abs(delta)) + (delta > 0 ? ' excess' : ' missing') + ' tokens vs daily totals']);
        });
        if (rng.spend > 0 && ctx.residual > Math.max(0.005, rng.spend * 0.05)) f.push(['alert', 'Residual spend ' + money(ctx.residual) + ' (' + ctx.residualPct.toFixed(1) + '% of period) is not attributed to any model']);
        if ((rng.unmatchedSpend || 0) > 0.0001) f.push(['warn', 'Unmatched spend ' + money(rng.unmatchedSpend) + ' in ' + esc(period) + ' is not tied to an app or model']);
        if (rng.spend > 0 && ctx.coverage < 95) f.push(['warn', 'Attribution coverage ' + ctx.coverage.toFixed(1) + '% — ' + money(Math.max(0, rng.spend - ctx.attributedSpend)) + ' unexplained']);
        if ((ctx.unpricedSpend || 0) > 0.0001) f.push(['warn', 'Pricing coverage ' + ctx.pricingCoverage.toFixed(1) + '% — ' + money(ctx.unpricedSpend) + ' on models without rates is excluded from savings']);
        if (!od) f.push(['warn', 'Operations feed not connected yet — session cost and latency views are waiting on the proxy']);
        else if (!fresh.ok) f.push(['warn', 'Operations feed stale (' + fresh.label + ')']);
        if (rng.tokens > 0 && (rng.proxyTokens || 0) === 0) f.push(['info', 'Period is local-only — reconciliation covers proxy spend']);
        if (!f.length) f.push(['ok', 'All measured spend reconciles against attributed models']);
        return f;
      }
      function renderRecon(rng) {
        var fresh = opsFresh(), od = opsFeed();
        var attributedSpend = 0;
        (rng.models || []).forEach(function (m) { if (!m.isResidual && m.name !== 'other') attributedSpend += m.spend || 0; });
        var appsSpend = 0;
        (rng.apps || []).forEach(function (a) { appsSpend += a.spend || 0; });
        var residual = Math.max(0, rng.spend - attributedSpend);
        var unmatched = rng.unmatchedSpend || 0;
        var residualPct = rng.spend > 0 ? residual / rng.spend * 100 : 0;
        var attrPct = rng.spend > 0 ? Math.max(0, Math.min(1, attributedSpend / rng.spend)) : 0;
        // Attribution quality (app residual) and pricing coverage (savings comparability)
        // are distinct measures; keep them separate rather than reusing rng.coveragePct,
        // which is pricing coverage only.
        var coverage = rng.spend > 0
          ? Math.max(0, Math.min(100, (rng.spend - unmatched) / rng.spend * 100))
          : 100;
        var coveredSpend = rng.coveredSpend || 0;
        var pricingCoverage = (rng.coveragePct != null && isFinite(rng.coveragePct))
          ? Math.max(0, Math.min(100, rng.coveragePct))
          : (rng.spend > 0 ? Math.min(100, coveredSpend / rng.spend * 100) : (coveredSpend > 0 ? 100 : 0));
        var unpriced = rng.unpricedSpend != null ? Math.max(0, rng.unpricedSpend) : Math.max(0, rng.spend - coveredSpend);
        var qCol = coverage >= 98 ? 'var(--emerald)' : coverage >= 90 ? 'var(--amber)' : '#fb7185';
        var qLbl = coverage >= 98 ? 'good coverage' : coverage >= 90 ? 'fair coverage' : 'poor coverage';
        var pCol = pricingCoverage >= 98 ? 'var(--emerald)' : pricingCoverage >= 90 ? 'var(--amber)' : '#fb7185';
        var html = '<section class="card kpis">' +
          '<div class="kpi"><div class="label">Proxy spend · ' + esc(period) + '</div><div class="value">' + money(rng.spend) + '</div><div class="note">' + fmtTok(rng.requests || 0) + ' requests · ' + fmtTok(rng.proxyTokens || 0) + ' proxy tok</div></div>' +
          '<div class="kpi"><div class="label">Attributed to models</div><div class="value">' + money(attributedSpend) + '</div><div class="note">' + (rng.spend > 0 ? (attrPct * 100).toFixed(1) + '% of spend' : 'no proxy spend') + '</div></div>' +
          '<div class="kpi"><div class="label">Residual (unattributed)</div><div class="value" style="color:' + (residual > 0.0001 ? 'var(--amber)' : 'var(--emerald)') + '">' + money(residual) + '</div><div class="note">' + residualPct.toFixed(1) + '% of period spend</div></div>' +
          '<div class="kpi"><div class="label">App residual (unmatched)</div><div class="value" style="color:' + (unmatched > 0.0001 ? 'var(--amber)' : 'inherit') + '">' + money(unmatched) + '</div><div class="note">spend not tied to an app or model</div></div>' +
          '<div class="kpi"><div class="label">Attribution quality</div><div class="value" style="color:' + qCol + '">' + coverage.toFixed(1) + '%</div><div class="note">' + qLbl + '</div></div>' +
          '<div class="kpi"><div class="label">Pricing coverage</div><div class="value" style="color:' + pCol + '">' + pricingCoverage.toFixed(1) + '%</div><div class="note">' + (unpriced > 0.0000005 ? money(unpriced) + ' unpriced' : 'all measured spend priced') + '</div></div>' +
          '<div class="kpi"><div class="label">Feed freshness</div><div class="value" style="font-size:22px">' + esc(fresh.label) + '</div><div class="note">' + (fresh.ok ? 'operations live' : (od ? 'may lag' : 'waiting for proxy feed')) + '</div></div></section>';
        html += '<section class="card"><div class="cardhead"><h2>Auto flags</h2></div>' + opsSignalRows(reconFlags(rng, { residual: residual, residualPct: residualPct, coverage: coverage, attributedSpend: attributedSpend, pricingCoverage: pricingCoverage, unpricedSpend: unpriced }), 'No flags') + '</section>';
        html += '<section class="card"><div class="cardhead"><h2>Residual over time</h2><div class="legend"><span><span class="sw" style="background:#fb7185"></span>Spend</span><span><span class="sw" style="background:var(--emerald)"></span>Attributed (est.)</span>' + (rng.hourly && rng.hourly.length ? '<span class="prov-muted">UTC hours</span>' : '') + hourlyUnallocNote(rng) + '</div></div>' + opsChart(chartBuckets(rng), attrPct) + '</section>';
        var pa = rng.pricingAssumptions || {};
        var paRows = [];
        var basis = { measured_requests: 'measured requests', measured_range: 'measured range output ratio', assumed_default: 'assumed default (5% output)' };
        var cacheBasis = { measured_requests: 'measured requests', mixed: 'partially measured', assumed_heuristic: 'assumed heuristic (50/85%)' };
        paRows.push(['Output ratio basis', basis[pa.outputRatioSource] || 'assumed']);
        paRows.push(['Cache-hit basis', cacheBasis[pa.cacheHitSource] || 'assumed']);
        paRows.push(['Models measured / priced / unpriced', (pa.measuredModelsCount || 0) + ' / ' + (pa.pricedModelsCount || 0) + ' / ' + (pa.unpricedModelsCount || 0)]);
        paRows.push(['Savings floor & clamp', 'none applied — signed premiums preserved']);
        html += '<section class="card"><div class="cardhead"><h2>Estimate basis</h2></div>' + paRows.map(function (kv) {
          return '<div class="row"><span class="grow" style="color:var(--muted)">' + esc(kv[0]) + '</span><span>' + esc(kv[1]) + '</span></div>';
        }).join('') + '</section>';
        var appRows = opsSorted(rng.apps || [], { key: 'spend', desc: true }).slice(0, 6);
        var modelRows = opsSorted(rng.models || [], { key: 'spend', desc: true }).slice(0, 6);
        var appResid = Math.max(0, rng.spend - appsSpend);
        var share = function (v) { return rng.spend > 0 ? (v / rng.spend * 100).toFixed(1) + '%' : '—'; };
        html += '<div class="pair"><section class="card"><div class="cardhead"><h2>App residual</h2></div>' +
          (appRows.length ? '<table><thead><tr><th>App</th><th class="num">Tokens</th><th class="num">Spend</th><th class="num">Share</th></tr></thead><tbody>' +
            appRows.map(function (a) {
              return '<tr><td><div style="display:flex;align-items:center;gap:8px"><span class="appbadge"><span class="disc"><img src="' + esc(iconSrc(a.name)) + '" alt=""></span></span><b>' + esc(a.name) + '</b></div></td><td class="num">' + fmtTok(a.tokens) + '</td><td class="num">' + money(a.spend) + '</td><td class="num">' + share(a.spend) + '</td></tr>';
            }).join('') +
            '<tr><td style="color:var(--muted)">All apps</td><td></td><td class="num">' + money(appsSpend) + '</td><td class="num">' + share(appsSpend) + '</td></tr>' +
            '<tr><td style="color:' + (appResid > 0.0001 ? 'var(--amber)' : 'var(--emerald)') + '"><b>Residual</b></td><td></td><td class="num"><b>' + money(appResid) + '</b></td><td class="num">' + share(appResid) + '</td></tr></tbody></table>'
            : '<div class="empty">No app data for ' + esc(period) + '</div>') + '</section>' +
          '<section class="card"><div class="cardhead"><h2>Model residual</h2></div>' +
          (modelRows.length ? '<table><thead><tr><th>Model</th><th class="num">Tokens</th><th class="num">Spend</th><th class="num">Share</th></tr></thead><tbody>' +
            modelRows.map(function (m) {
              return '<tr><td><div style="display:flex;align-items:center;gap:8px"><span class="appbadge"><span class="disc"><img src="' + esc(iconSrc(m.name)) + '" alt=""></span></span><b>' + esc(m.name) + '</b></div></td><td class="num">' + fmtTok(m.tokens) + '</td><td class="num">' + money(m.spend) + '</td><td class="num">' + share(m.spend) + '</td></tr>';
            }).join('') +
            '<tr><td style="color:var(--muted)">Attributed total</td><td></td><td class="num">' + money(attributedSpend) + '</td><td class="num">' + share(attributedSpend) + '</td></tr>' +
            '<tr><td style="color:' + (residual > 0.0001 ? 'var(--amber)' : 'var(--emerald)') + '"><b>Residual</b></td><td></td><td class="num"><b>' + money(residual) + '</b></td><td class="num">' + share(residual) + '</td></tr></tbody></table>'
            : '<div class="empty">No model data for ' + esc(period) + '</div>') + '</section></div>';
        return html;
      }
      function renderOpsCost() {
        var od = opsFeed();
        var sessions = (od && od.sessions) || [];
        var totSpend = 0, totTok = 0, totReq = 0;
        sessions.forEach(function (s) { totSpend += s.spend || 0; totTok += s.tokens || 0; totReq += s.requests || 0; });
        var rows = opsSorted(sessions, opsSessionSort).filter(function (s) {
          return !opsQuery.sessions || String(s.name || '').toLowerCase().indexOf(opsQuery.sessions.toLowerCase()) >= 0;
        });
        var top = opsSorted(sessions, { key: 'spend', desc: true })[0] || null;
        var html = '<section class="card kpis">' +
          '<div class="kpi"><div class="label">Sessions tracked</div><div class="value">' + sessions.length + '</div><div class="note">recent proxy window</div></div>' +
          '<div class="kpi"><div class="label">Session spend</div><div class="value">' + money(totSpend) + '</div><div class="note">' + fmtTok(totReq) + ' requests</div></div>' +
          '<div class="kpi"><div class="label">Session tokens</div><div class="value">' + fmtTok(totTok) + '</div><div class="note">avg ' + money(totReq > 0 ? totSpend / totReq : 0) + ' per request</div></div>' +
          '<div class="kpi"><div class="label">Top session</div><div class="value" style="font-size:20px">' + esc(top ? String(top.name) : '—') + '</div><div class="note">' + (top ? money(top.spend || 0) + ' · ' + fmtTok(top.tokens || 0) + ' tok' : 'no sessions yet') + '</div></div></section>';
        html += '<section class="card"><div class="cardhead"><h2>Session cost</h2><div class="spacer"></div><input class="search" id="opsesssearch" placeholder="Filter sessions" value="' + esc(opsQuery.sessions) + '"/></div>' +
          (rows.length ? '<table><thead><tr><th data-ocss="name" style="cursor:pointer">Session</th><th class="num" data-ocss="requests" style="cursor:pointer">Requests</th><th class="num" data-ocss="tokens" style="cursor:pointer">Tokens</th><th class="num" data-ocss="spend" style="cursor:pointer">Spend</th><th class="num">$ / request</th><th style="width:20%">Share of spend</th></tr></thead><tbody>' +
            rows.map(function (s) {
              var per = (s.requests || 0) > 0 ? (s.spend || 0) / s.requests : 0;
              var sh = totSpend > 0 ? (s.spend || 0) / totSpend * 100 : 0;
              return '<tr><td><b>' + esc(s.name) + '</b></td><td class="num">' + fmtTok(s.requests || 0) + '</td><td class="num">' + fmtTok(s.tokens || 0) + '</td><td class="num">' + money(s.spend || 0) + '</td><td class="num">' + (per > 0 ? money(per) : '—') + '</td><td><div style="display:flex;align-items:center;gap:8px"><div class="bar"><i style="width:' + Math.max(2, sh).toFixed(1) + '%"></i></div><span style="color:var(--muted);font-size:11.5px;min-width:40px;text-align:right">' + sh.toFixed(1) + '%</span></div></td></tr>';
            }).join('') + '</tbody></table>'
            : '<div class="empty">' + (od ? 'No sessions in the recent window yet' : 'Operations feed not connected yet — waiting for the proxy') + '</div>') + '</section>';
        return html;
      }
      function renderFleet() {
        var live = data.live || {}, lim = data.keyBudget || {};
        var apps = (data.liveApps || []).slice().sort(function (a, b) { return (b.tokPerSec || 0) - (a.tokPerSec || 0); });
        var totTps = apps.reduce(function (s, a) { return s + (a.tokPerSec || 0); }, 0);
        var streaming = apps.filter(function (a) { return (a.tokPerSec || 0) > 0; });
        var rpmOver = (lim.rpmLimit || 0) > 0 && (live.rpm || 0) > lim.rpmLimit;
        var tpmOver = (lim.tpmLimit || 0) > 0 && (live.tpm || 0) > lim.tpmLimit;
        var spike = (live.perHour || 0) > 0 && (live.fivePerHour || 0) > live.perHour * 2;
        var html = '<section class="card kpis">' +
          '<div class="kpi"><div class="label">Fleet throughput</div><div class="value">' + fmtRate(live.tokPerSec || 0) + '</div><div class="note">tok/s · ' + streaming.length + ' streaming app' + (streaming.length === 1 ? '' : 's') + '</div></div>' +
          '<div class="kpi"><div class="label">Requests / min</div><div class="value" style="color:' + (rpmOver ? '#fb7185' : 'inherit') + '">' + fmtRate(live.rpm || 0) + '</div><div class="note">' + (rpmOver ? 'OVER key RPM limit ' + lim.rpmLimit : ((lim.rpmLimit || 0) > 0 ? 'key limit ' + lim.rpmLimit : 'no key RPM limit set')) + '</div></div>' +
          '<div class="kpi"><div class="label">Tokens / min</div><div class="value" style="color:' + (tpmOver ? '#fb7185' : 'inherit') + '">' + fmtTok(live.tpm || 0) + '</div><div class="note">' + (tpmOver ? 'OVER key TPM limit ' + fmtTok(lim.tpmLimit) : ((lim.tpmLimit || 0) > 0 ? 'key limit ' + fmtTok(lim.tpmLimit) : 'no key TPM limit set')) + '</div></div>' +
          '<div class="kpi"><div class="label">Burn rate</div><div class="value" style="color:' + (spike ? 'var(--amber)' : 'inherit') + '">' + money(live.perHour || 0) + '</div><div class="note">per hour' + (spike ? ' · 5-min spike ' + money(live.fivePerHour) + '/hr' : '') + '</div></div></section>';
        var sig = [];
        if (rpmOver) sig.push(['alert', 'Requests/min ' + Math.round(live.rpm) + ' exceeds the key RPM limit of ' + lim.rpmLimit]);
        if (tpmOver) sig.push(['alert', 'Tokens/min ' + fmtTok(live.tpm) + ' exceeds the key TPM limit of ' + fmtTok(lim.tpmLimit)]);
        if (live.proxyOffline) sig.push(['alert', 'Proxy offline — live rates are stale and requests may be failing']);
        if (spike) sig.push(['warn', 'Spend spiking: last 5 minutes run ' + money(live.fivePerHour) + '/hr vs ' + money(live.perHour) + '/hr average']);
        streaming.forEach(function (a) {
          var sh = totTps > 0 ? (a.tokPerSec || 0) / totTps * 100 : 0;
          if (sh > 60) sig.push(['warn', esc(a.name) + ' is driving ' + sh.toFixed(0) + '% of live fleet throughput']);
          else if ((a.tokPerSec || 0) > 20000) sig.push(['warn', esc(a.name) + ' sustaining ' + fmtRate(a.tokPerSec) + ' tok/s']);
        });
        if (live.offline) sig.push(['info', 'Fleet quiet — no live burn detected anywhere']);
        html += '<section class="card"><div class="cardhead"><h2>Runaway signals</h2></div>' + opsSignalRows(sig, 'No runaway signals right now') + '</section>';
        html += '<section class="card"><div class="cardhead"><h2>Fleet (' + apps.length + ')</h2></div>' +
          (apps.length ? '<table><thead><tr><th>App</th><th class="num">Live rate</th><th class="num">Tokens (window)</th><th class="num">Spend (window)</th><th style="width:22%">Share of throughput</th></tr></thead><tbody>' +
            apps.map(function (a) {
              var tps = a.tokPerSec || 0, sh = totTps > 0 ? tps / totTps * 100 : 0;
              return '<tr><td><div style="display:flex;align-items:center;gap:8px"><span class="appbadge ' + (tps > 0 ? 'streaming' : '') + '"><span class="disc"><img src="' + esc(iconSrc(a.name)) + '" alt=""></span></span><b>' + esc(a.name) + '</b></div></td><td class="num" style="color:' + (tps > 0 ? 'var(--emerald)' : 'var(--muted)') + '">' + (tps > 0 ? fmtRate(tps) + ' tok/s' : 'idle') + '</td><td class="num">' + fmtTok(a.tokens || 0) + '</td><td class="num">' + money(a.spend || 0) + '</td><td><div style="display:flex;align-items:center;gap:8px"><div class="bar"><i style="width:' + Math.max(2, sh).toFixed(1) + '%"></i></div><span style="color:var(--muted);font-size:11.5px;min-width:40px;text-align:right">' + sh.toFixed(1) + '%</span></div></td></tr>';
            }).join('') + '</tbody></table>' : '<div class="empty">No apps in the live window</div>') + '</section>';
        return html;
      }
      function renderModelCmp(rng) {
        var od = opsFeed();
        var hasLat = !!(od && od.models && od.models.length);
        var src = hasLat ? od.models : (rng.models || []);
        var rows = opsSorted((src || []).map(function (m) {
          var tok = m.tokens || 0, sp = m.spend || 0;
          return { name: m.name, tokens: tok, spend: sp, requests: m.requests || 0, avgLatency: m.avgLatency || 0, p95Latency: m.p95Latency || 0, tokPerSec: m.tokPerSec || 0, cachePct: m.cachePct || 0, perM: tok > 0 ? sp / tok * 1e6 : 0 };
        }), opsModelSort).filter(function (m) {
          return !opsQuery.models || String(m.name || '').toLowerCase().indexOf(opsQuery.models.toLowerCase()) >= 0;
        });
        var totTok = 0, totSpend = 0, cacheTok = 0;
        (src || []).forEach(function (m) { totTok += m.tokens || 0; totSpend += m.spend || 0; cacheTok += (m.tokens || 0) * (m.cachePct || 0) / 100; });
        var fastest = rows.filter(function (m) { return m.tokPerSec > 0; }).sort(function (a, b) { return b.tokPerSec - a.tokPerSec; })[0] || null;
        var cheapest = rows.filter(function (m) { return m.perM > 0; }).sort(function (a, b) { return a.perM - b.perM; })[0] || null;
        var html = '<section class="card kpis">' +
          '<div class="kpi"><div class="label">Models compared</div><div class="value">' + (src || []).length + '</div><div class="note">' + (hasLat ? 'operations feed' : 'period rollup — latency needs the feed') + '</div></div>' +
          '<div class="kpi"><div class="label">Fastest</div><div class="value" style="font-size:18px">' + (fastest ? esc(fastest.name) : '—') + '</div><div class="note">' + (fastest ? fmtRate(fastest.tokPerSec) + ' tok/s' : 'no throughput data') + '</div></div>' +
          '<div class="kpi"><div class="label">Cheapest / 1M tok</div><div class="value" style="font-size:18px">' + (cheapest ? esc(cheapest.name) : '—') + '</div><div class="note">' + (cheapest ? money(cheapest.perM) : 'no priced usage') + '</div></div>' +
          '<div class="kpi"><div class="label">Cache hit share</div><div class="value">' + (totTok > 0 ? (cacheTok / totTok * 100).toFixed(1) + '%' : '—') + '</div><div class="note">' + fmtTok(cacheTok) + ' cache-served tok</div></div></section>';
        html += '<section class="card"><div class="cardhead"><h2>Model comparison</h2><div class="spacer"></div><input class="search" id="opsmodsearch" placeholder="Filter models" value="' + esc(opsQuery.models) + '"/></div>' +
          (rows.length ? '<table><thead><tr><th data-ocsm="name" style="cursor:pointer">Model</th><th class="num" data-ocsm="tokens" style="cursor:pointer">Tokens</th><th class="num" data-ocsm="spend" style="cursor:pointer">Spend</th><th class="num" data-ocsm="perM" style="cursor:pointer">$ / 1M tok</th><th class="num" data-ocsm="requests" style="cursor:pointer">Reqs</th><th class="num" data-ocsm="avgLatency" style="cursor:pointer">Avg latency</th><th class="num" data-ocsm="p95Latency" style="cursor:pointer">p95</th><th class="num" data-ocsm="tokPerSec" style="cursor:pointer">Tok/s</th><th class="num" data-ocsm="cachePct" style="cursor:pointer">Cache</th></tr></thead><tbody>' +
            rows.map(function (m) {
              return '<tr><td><b>' + esc(m.name) + '</b></td><td class="num">' + fmtTok(m.tokens) + '</td><td class="num">' + money(m.spend) + '</td><td class="num">' + (m.perM > 0 ? money(m.perM) : '—') + '</td><td class="num">' + fmtTok(m.requests) + '</td><td class="num">' + (hasLat && m.avgLatency > 0 ? m.avgLatency.toFixed(0) + ' ms' : '—') + '</td><td class="num">' + (hasLat && m.p95Latency > 0 ? m.p95Latency.toFixed(0) + ' ms' : '—') + '</td><td class="num">' + (m.tokPerSec > 0 ? fmtRate(m.tokPerSec) : '—') + '</td><td class="num">' + (hasLat && (m.cachePct || 0) > 0 ? m.cachePct.toFixed(0) + '%' : '—') + '</td></tr>';
            }).join('') + '</tbody></table>'
            : '<div class="empty">' + (od ? 'No models in the operations window yet' : 'Operations feed not connected yet — showing period rollups') + '</div>') + '</section>';
        return html;
      }
      function renderRoutingRec(rng) {
        var od = opsFeed();
        var src = (od && od.models && od.models.length) ? od.models : (rng.models || []);
        var priced = (src || []).map(function (m) {
          var tok = m.tokens || 0, sp = m.spend || 0;
          return { name: m.name, tokens: tok, spend: sp, perM: tok > 0 ? sp / tok * 1e6 : 0 };
        }).filter(function (m) { return m.perM > 0; }).sort(function (a, b) { return b.perM - a.perM; });
        var floorM = priced.slice().sort(function (a, b) { return a.perM - b.perM; })[0] || null;
        var totTok = priced.reduce(function (s, m) { return s + m.tokens; }, 0);
        var recs = [];
        if (floorM) {
          priced.forEach(function (m) {
            if (m === floorM || floorM.perM <= 0) return;
            var ratio = m.perM / floorM.perM;
            if (ratio < 1.5) return;
            if (m.tokens < totTok * 0.02 && m.spend < 0.5) return;
            var saving = m.tokens * 0.3 * (m.perM - floorM.perM) / 1e6;
            recs.push({ name: m.name, perM: m.perM, ratio: ratio, share: totTok > 0 ? m.tokens / totTok * 100 : 0, saving: saving, floor: floorM.name, floorPerM: floorM.perM });
          });
        }
        var html = '<section class="card" style="padding:12px 16px;display:flex;align-items:center;gap:12px"><span class="pill-tag">Advisory only</span><span class="grow" style="font-size:12.5px;color:var(--muted)">Cautious suggestions from measured cost per 1M tokens. Verify output quality on real tasks before shifting any traffic.</span></section>';
        if (recs.length) {
          html += recs.map(function (r) {
            return '<section class="card"><div class="cardhead"><h2>' + esc(r.name) + '</h2><div class="spacer"></div><span class="pill-tag">shift ≤ 30%</span></div>' +
              '<div class="row"><span class="grow">Current blended cost</span><b>' + money(r.perM) + ' / 1M tok</b></div>' +
              '<div class="row"><span class="grow">Cheapest measured alternative</span><b>' + esc(r.floor) + ' · ' + money(r.floorPerM) + ' / 1M tok</b></div>' +
              '<div class="row"><span class="grow">Period traffic share</span><b>' + r.share.toFixed(1) + '%</b></div>' +
              '<div class="row"><span class="grow">Potential saving if 30% shifts</span><b style="color:var(--emerald)">' + money(r.saving) + '</b></div>' +
              '<div class="row" style="color:var(--muted);font-size:12px">Saving scales with the share actually rerouted; capability gaps are not modeled — start with a small canary share.</div></section>';
          }).join('');
        } else {
          html += '<section class="card"><div class="empty">' + (priced.length < 2 ? (priced.length ? 'Only one priced model measured — need at least two to compare routes' : 'No priced model usage measured yet') : 'No model is priced ≥ 1.5× the cheapest measured route — no change suggested') + '</div></section>';
        }
        return html;
      }
      function renderRunway(rng) {
        var kb = data.keyBudget || null, sub = data.subscriptions || null;
        var burnDay = (rng.dayCount || 0) > 0 ? (rng.spend || 0) / rng.dayCount : 0;
        var html = '';
        if (!kb || ((kb.maxBudget || 0) <= 0 && (kb.teamMaxBudget || 0) <= 0)) {
          html += '<section class="card"><div class="cardhead"><h2>Runway</h2></div><div class="empty">No key or team budget configured. Set a monthly budget in Preferences to compute runway.</div></section>';
        } else {
          var keyPct = kb.maxBudget > 0 ? Math.min(999, kb.spend / kb.maxBudget * 100) : 0;
          var keyRem = kb.maxBudget > 0 ? Math.max(0, kb.maxBudget - kb.spend) : 0;
          var keyRun = kb.maxBudget > 0 && burnDay > 0 ? keyRem / burnDay : -1;
          var runTxt = function (d) { return d < 0 ? 'no burn measured yet' : (d < 1 ? 'under a day' : (d < 45 ? d.toFixed(1) + ' days' : Math.round(d / 30.4) + ' mo')); };
          var resetTxt = '';
          if (kb.resetAtEpoch) {
            var hrs = Math.max(0, (kb.resetAtEpoch * 1000 - Date.now()) / 3600000);
            resetTxt = hrs >= 1 ? (' · resets in ' + (hrs >= 24 ? Math.round(hrs / 24) + 'd' : Math.round(hrs) + 'h')) : ' · resetting now';
          }
          var keyCol = keyPct >= 100 ? '#fb7185' : keyPct >= 80 ? 'var(--amber)' : 'inherit';
          html += '<section class="card kpis">' +
            '<div class="kpi"><div class="label">Key budget used</div><div class="value" style="color:' + keyCol + '">' + (kb.maxBudget > 0 ? keyPct.toFixed(1) + '%' : '—') + '</div><div class="note">' + money(kb.spend) + (kb.maxBudget > 0 ? ' of ' + money(kb.maxBudget) : '') + resetTxt + '</div></div>' +
            '<div class="kpi"><div class="label">Key runway</div><div class="value" style="color:' + (keyRun >= 0 && keyRun < 7 ? '#fb7185' : keyRun >= 0 && keyRun < 14 ? 'var(--amber)' : 'inherit') + '">' + (kb.maxBudget > 0 ? runTxt(keyRun) : '—') + '</div><div class="note">at ' + money(burnDay) + '/day (' + esc(period) + ' burn)</div></div>' +
            '<div class="kpi"><div class="label">Rate limits</div><div class="value" style="font-size:20px">' + ((kb.rpmLimit || 0) > 0 ? kb.rpmLimit + ' RPM' : '—') + '</div><div class="note">' + ((kb.tpmLimit || 0) > 0 ? fmtTok(kb.tpmLimit) + ' TPM' : 'no TPM limit') + '</div></div>' +
            '<div class="kpi"><div class="label">Period burn</div><div class="value">' + money(rng.spend) + '</div><div class="note">' + (rng.dayCount || 1) + ' day window · ' + money(burnDay) + '/day</div></div></section>';
          if (kb.maxBudget > 0 && burnDay > 0 && keyRun >= 0 && keyRun < 7) {
            html += '<section class="card" style="padding:12px 16px"><span class="dot" style="background:#fb7185"></span> <b>Key budget exhausts in ' + runTxt(keyRun) + '</b> <span style="color:var(--muted)">at the current ' + esc(period) + ' burn of ' + money(burnDay) + '/day.</span></section>';
          } else if (kb.maxBudget > 0 && burnDay > 0 && keyRun >= 0 && keyRun < 14) {
            html += '<section class="card" style="padding:12px 16px"><span class="dot" style="background:var(--amber)"></span> <b>Key budget runs out in ' + runTxt(keyRun) + '</b> <span style="color:var(--muted)">— consider trimming use or raising the cap.</span></section>';
          }
          if (kb.teamMaxBudget > 0) {
            var tsp = kb.teamSpend || 0, tpct = Math.min(999, tsp / kb.teamMaxBudget * 100), trem = Math.max(0, kb.teamMaxBudget - tsp), trun = burnDay > 0 ? trem / burnDay : -1;
            html += '<section class="card"><div class="cardhead"><h2>Team budget' + (kb.teamId ? ' · ' + esc(kb.teamId) : '') + '</h2></div>' +
              '<div class="row"><span class="grow">Team spend</span><b>' + money(tsp) + ' / ' + money(kb.teamMaxBudget) + '</b></div>' +
              '<div class="bar" style="margin:8px 0 10px;height:7px"><i style="width:' + Math.min(100, tpct).toFixed(1) + '%' + (tpct >= 100 ? ';background:#fb7185' : '') + '"></i></div>' +
              '<div class="row"><span class="grow">Team runway (period burn est.)</span><b>' + runTxt(trun) + '</b></div></section>';
          }
          if (sub && sub.enabled) {
            var mtd = sub.mtdTotalUSD || 0, cap = sub.monthlyCapUSD || 0;
            var fc = data.insights && isFinite(data.insights.forecast) ? data.insights.forecast : 0;
            html += '<section class="card"><div class="cardhead"><h2>Monthly outlook</h2></div>' +
              '<div class="row"><span class="grow">Month to date</span><b>' + money(mtd) + (cap > 0 ? ' / ' + money(cap) : '') + '</b></div>' +
              (cap > 0 ? '<div class="bar" style="margin:8px 0 10px;height:7px"><i style="width:' + Math.min(100, mtd / cap * 100).toFixed(1) + '%' + (mtd >= cap ? ';background:#fb7185' : '') + '"></i></div>' : '') +
              (fc > 0 ? '<div class="row"><span class="grow">Projected month-end</span><b style="color:' + (cap > 0 && fc > cap ? '#fb7185' : 'inherit') + '">' + money(fc) + (cap > 0 && fc > cap ? ' — over cap by ' + money(fc - cap) : '') + '</b></div>' : '') +
              '</section>';
          }
        }
        return html;
      }
      // Delegated handlers for operations views (sort headers, filter inputs), registered once.
      function opsClickHandler(ev) {
        var th = ev.target && ev.target.closest ? ev.target.closest('th[data-ocss],th[data-ocsm]') : null;
        if (!th) return;
        var isSession = th.hasAttribute('data-ocss');
        var st = isSession ? opsSessionSort : opsModelSort;
        var key = th.getAttribute(isSession ? 'data-ocss' : 'data-ocsm');
        if (st.key === key) st.desc = !st.desc; else { st.key = key; st.desc = true; }
        render();
      }
      function opsInputHandler(ev) {
        var el = ev.target;
        if (el && el.id === 'opsesssearch') { opsQuery.sessions = el.value; render(); }
        else if (el && el.id === 'opsmodsearch') { opsQuery.models = el.value; render(); }
      }
      document.addEventListener('click', opsClickHandler);
      document.addEventListener('input', opsInputHandler);

      function render() {
        if (!data) return;
        var freshBody = $('viewbody');
        if (freshBody) freshBody.style.filter = '';   // masked poll landed; drop the privacy blur
        var live = data.live || {}, rng = range();
        $('pill').textContent = live.offline ? 'offline' : (fmtRate(live.tokPerSec) + ' tok/s' + (live.perHour > 0 ? ' · ' + money(live.perHour) + '/hr' : ''));
        renderOpenApps(data.openApps || []);
        var titles = { overview: 'Overview', sessions: 'Live sessions', budgets: 'Budgets', intelligence: 'Intelligence', gateways: 'Gateways', routing: 'Routing', logos: 'App logos', prefs: 'Preferences', fleet: 'Live fleet', opscost: 'Session cost', modelcmp: 'Model compare', recon: 'Reconciliation', routingrec: 'Routing advisor', runway: 'Runway' };
        $('pagetitle').textContent = titles[view] || 'Overview';
        var body = '';
        if (view === 'overview') body = renderOverview(rng);
        else if (view === 'budgets') body = renderBudgets();
        else if (view === 'sessions') {
          var liveMap = {};
          (data.liveApps || []).forEach(function (la) { liveMap[String(la.name || '').toLowerCase()] = la.tokPerSec || 0; });
          var projMap = (data.insights && data.insights.projects) || {};
          var aRows = (rng.apps || []).map(function (a) {
            return { name: a.name, tokens: a.tokens || 0, spend: a.spend || 0, costSource: a.costSource, sharePct: a.sharePct, liveTps: liveMap[String(a.name || '').toLowerCase()] || 0, project: projMap[a.name] || '' };
          }).filter(function (a) {
            return !appQuery || String(a.name || '').toLowerCase().indexOf(appQuery.toLowerCase()) >= 0 || String(a.project || '').toLowerCase().indexOf(appQuery.toLowerCase()) >= 0;
          }).sort(function (a, b) {
            if (appSort.key === 'name') {
              var an = String(a.name || '').toLowerCase(), bn = String(b.name || '').toLowerCase();
              return appSort.desc ? (an > bn ? -1 : 1) : (an < bn ? -1 : 1);
            }
            return appSort.desc ? (b[appSort.key] || 0) - (a[appSort.key] || 0) : (a[appSort.key] || 0) - (b[appSort.key] || 0);
          });
          var totAppTok = Math.max(1, aRows.reduce(function (s, a) { return s + (a.tokens || 0); }, 0));
          body = '<section class="card"><div class="cardhead"><h2>Applications</h2><div class="spacer"></div><input class="search" id="appsearch" placeholder="Search apps or projects" value="' + esc(appQuery) + '"/></div>' + (aRows.length ? ('<table><thead><tr><th data-as="name" style="cursor:pointer">Application</th><th>Project</th><th class="num" data-as="liveTps" style="cursor:pointer">Live</th><th class="num" data-as="tokens" style="cursor:pointer">Usage</th><th class="num" data-as="spend" style="cursor:pointer">Spend</th><th style="width:22%">Share</th></tr></thead><tbody>' + aRows.map(function (a) {
            var pct = a.sharePct != null ? a.sharePct : (a.tokens || 0) / totAppTok * 100;
            var aCs = inferCostSource(a, { kind: 'app', name: a.name });
            return '<tr class="clickable" data-dk="app" data-dn="' + esc(a.name) + '"><td><div style="display:flex;align-items:center;gap:8px"><span class="appbadge ' + (a.liveTps > 0 ? 'streaming' : '') + '"><span class="disc"><img src="' + esc(iconSrc(a.name)) + '" alt=""></span></span><b>' + esc(a.name) + '</b></div></td><td style="color:var(--muted);font-size:12px">' + esc(a.project || '—') + '</td><td class="num" style="color:' + (a.liveTps > 0 ? 'var(--emerald)' : 'var(--muted)') + '">' + (a.liveTps > 0 ? fmtRate(a.liveTps) + ' tok/s' : '—') + '</td><td class="num">' + fmtTok(a.tokens) + '</td><td class="num">' + fmtSpendHTML(a.spend, aCs, a.tokens) + '</td><td><div style="display:flex;align-items:center;gap:8px"><div class="bar"><i style="width:' + Math.max(2, pct).toFixed(1) + '%"></i></div><span style="color:var(--muted);font-size:11.5px;min-width:40px;text-align:right">' + pct.toFixed(1) + '%</span><span class="chev">›</span></div></td></tr>';
          }).join('') + '</tbody></table>') : '<div class="empty">No application data yet</div>') + '</section>';
        } else if (view === 'intelligence') {
          var ins = data.insights || {};
          var items = [];
          if (isFinite(ins.forecast)) items.push(['Month-end estimate', '~' + money(ins.forecast) + (ins.elapsed ? ' · ' + ins.elapsed + ' UTC days' : '')]);
          (ins.warnings || []).forEach(function (w) { items.push(['Runaway alert', w]); });
          (ins.reviews || []).forEach(function (r) { items.push(['Plan review', r]); });
          var projs = {};
          (rng.apps || []).forEach(function (a) {
            var p = (ins.projects && Object.prototype.hasOwnProperty.call(ins.projects, a.name)) ? ins.projects[a.name] : 'Unassigned';
            if (!projs[p]) projs[p] = { tokens: 0, spend: 0, hasBilled: false, hasEst: false, hasLocal: false, hasSub: false, hasUnknown: false };
            var acs = inferCostSource(a, { kind: 'app', name: a.name });
            projs[p].tokens += (a.tokens || 0);
            projs[p].spend += (a.spend || 0);
            if (acs === 'billed' && (a.spend || 0) > 0) projs[p].hasBilled = true;
            else if (acs === 'estimated') projs[p].hasEst = true;
            else if (acs === 'local') projs[p].hasLocal = true;
            else if (acs === 'subscription') projs[p].hasSub = true;
            else if (acs === 'mixed') { projs[p].hasBilled = true; projs[p].hasUnknown = true; }
            else if ((a.tokens || 0) > 0 || acs === 'unknown') projs[p].hasUnknown = true;
          });
          Object.keys(projs).forEach(function (p) {
            var pr = projs[p], spTxt;
            if (pr.hasBilled && (pr.hasUnknown || pr.hasLocal || pr.hasSub)) spTxt = money(pr.spend) + ' billed + unbilled';
            else if (pr.hasBilled) spTxt = money(pr.spend);
            else if (pr.hasEst) spTxt = '~' + money(pr.spend) + ' est.';
            else if (pr.hasLocal && !pr.hasUnknown && !pr.hasSub) spTxt = 'local';
            else if (pr.hasSub && !pr.hasUnknown && !pr.hasLocal) spTxt = 'plan';
            else if (pr.tokens > 0 || pr.hasUnknown) spTxt = 'unbilled';
            else spTxt = '$0.00';
            items.push(['Project · ' + p, fmtTok(pr.tokens) + ' tok · ' + spTxt]);
          });
          Object.keys(ins.team || {}).forEach(function (k) { items.push(['Workspace · ' + k, ins.team[k]]); });
          if (ins.status) items.push(['Reports', ins.status]);
          body = '<section class="card"><div class="cardhead"><h2>Intelligence</h2></div>' + (items.map(function (x) {
            return '<div class="row"><b class="grow">' + esc(x[0]) + '</b><span>' + esc(x[1]) + '</span></div>';
          }).join('') || '<div class="empty">No alerts or insights right now.</div>') + '</section>';
        } else if (view === 'gateways') {
          var gws = Object.entries((data.insights && data.insights.gateways) || {});
          body = '<section class="card"><div class="cardhead"><h2>Gateways</h2><div class="spacer"></div><button class="btn" id="editgwbtn">Configure…</button></div>' +
            '<div class="row clickable" data-dk="gateway" data-dn="Primary LiteLLM"><b class="grow">Primary LiteLLM</b><span>' + esc(live.statusText || 'Connected') + '</span><span class="chev">›</span></div>' +
            gws.map(function (g) { return '<div class="row clickable" data-dk="gateway" data-dn="' + esc(g[0]) + '"><b class="grow">' + esc(g[0]) + '</b><span>' + esc(g[1]) + '</span><span class="chev">›</span></div>'; }).join('') + '</section>';
        } else if (view === 'routing') {
          body = (rng.apps || []).map(function (a) {
            var route = a.route === 'proxy' ? 'LiteLLM' : a.route === 'subscription' ? 'Subscription' :
              a.route === 'local' ? 'Local record' : a.route === 'mixed' ? 'Mixed' : 'Unverified';
            return '<div class="card clickable" data-dk="app" data-dn="' + esc(a.name) + '"><div class="route"><span class="appbadge"><span class="disc"><img src="' + esc(iconSrc(a.name)) + '" alt=""></span></span><b>' + esc(a.name) + '</b><span class="wire"></span><span>' + route + '</span><span class="wire"></span><b>' + fmtTok(a.tokens) + '</b><span class="chev">›</span></div></div>';
          }).join('') || '<div class="card"><div class="empty">No active routes</div></div>';
        } else if (view === 'logos') {
          var cat = (data.iconCatalog && data.iconCatalog.length) ? data.iconCatalog : ['antigravity', 'factory', 'grokbot', 'codex', 'claude', 'cursor', 'hermes', 'gemini', 'ollama', 'openai', 'anthropic', 'openrouter'].map(function (id) { return { id: id, name: id }; });
          var fcat = cat.filter(function (c) { return !logoQuery || String(c.name || c.id).toLowerCase().indexOf(logoQuery.toLowerCase()) >= 0; });
          body = '<section class="card"><div class="cardhead"><h2>App logos (' + cat.length + ')</h2><div class="spacer"></div><input class="search" id="logosearch" placeholder="Filter logos" value="' + esc(logoQuery) + '"/><button class="btn primary" id="editlogosbtn">Customize in Preferences…</button></div><div class="logogrid">' +
            fcat.map(function (c) { return '<div class="logocard"><div class="appbadge"><div class="disc"><img src="' + esc(iconSrc('', '', c.id)) + '" alt=""></div></div><div>' + esc(c.name || c.id) + '</div></div>'; }).join('') +
            '</div></section>';
        } else if (view === 'fleet') {
          body = renderFleet();
        } else if (view === 'opscost') {
          body = renderOpsCost();
        } else if (view === 'modelcmp') {
          body = renderModelCmp(rng);
        } else if (view === 'recon') {
          body = renderRecon(rng);
        } else if (view === 'routingrec') {
          body = renderRoutingRec(rng);
        } else if (view === 'runway') {
          body = renderRunway(rng);
        } else {
          body = '<section class="card"><div class="cardhead"><h2>Preferences</h2></div><div class="row"><span class="grow">Native Settings &amp; API Key</span><button class="btn primary" id="openprefsbtn">Open Preferences (⌘,)</button></div></section>';
        }
        var ae = document.activeElement, aid = ae && ae.id, asel = ae && ae.selectionStart, aend = ae && ae.selectionEnd;
        var tipEl = $('tooltip'); if (tipEl) tipEl.style.display = 'none';
        var pEl = $('periods'); if (pEl) pEl.style.display = (view === 'budgets' || view === 'gateways' || view === 'logos' || view === 'prefs') ? 'none' : '';
        var bEl = $('browserbtn'); if (bEl && location.search.indexOf('app=1') === -1) bEl.style.display = 'none';
        if(typeof Element!=='undefined') body = studio(body,rng,live);
        $('viewbody').innerHTML = body;
        if(view==='share' && $('graphic')) makeReport(rng);
        if (aid && $(aid)) {
          var ne = $(aid);
          ne.focus();
          try { if (asel != null) ne.setSelectionRange(asel, aend); } catch (e) {}
        }

        var ep = $('editprefs'); if (ep) ep.onclick = function () { postAPI('/api/prefs?tab=2'); };
        var ap = $('addplanbtn'); if (ap) ap.onclick = function () { postAPI('/api/prefs?tab=2'); };
        var eg = $('editgwbtn'); if (eg) eg.onclick = function () { postAPI('/api/prefs?tab=0'); };
        var el = $('editlogosbtn'); if (el) el.onclick = function () { postAPI('/api/prefs?tab=1'); };
        var op = $('openprefsbtn'); if (op) op.onclick = function () { postAPI('/api/prefs?tab=0'); };
        var cg = $('connectgwbtn'); if (cg) cg.onclick = function () { postAPI('/api/prefs?tab=0'); };
        var modesEl = $('modes');
        if (modesEl) modesEl.onclick = function (ev) {
          var b = ev.target.closest('button[data-m]');
          if (!b) return;
          mode = b.getAttribute('data-m');
          render();
        };
        var ms = $('modelsearch'); if (ms) ms.oninput = function () { modelQuery = ms.value; render(); };
        var as = $('appsearch'); if (as) as.oninput = function () { appQuery = as.value; render(); };
        var ls = $('logosearch'); if (ls) ls.oninput = function () { logoQuery = ls.value; render(); };
        document.querySelectorAll('th[data-ms]').forEach(function (th) {
          th.onclick = function () {
            var k = th.getAttribute('data-ms');
            if (modelSort.key === k) modelSort.desc = !modelSort.desc; else { modelSort.key = k; modelSort.desc = true; }
            render();
          };
        });
        document.querySelectorAll('th[data-as]').forEach(function (th) {
          th.onclick = function () {
            var k = th.getAttribute('data-as');
            if (appSort.key === k) appSort.desc = !appSort.desc; else { appSort.key = k; appSort.desc = true; }
            render();
          };
        });
        applyThemeCSS(data.theme);
        document.querySelectorAll('#themeseg button').forEach(function (b) {
          b.classList.toggle('on', b.getAttribute('data-t') === data.theme);
        });
      }

      $('sidenav').onclick = function (ev) {
        var b = ev.target.closest('button[data-v]');
        if (!b) return;
        view = b.getAttribute('data-v');
        document.querySelectorAll('#sidenav button').forEach(function (x) { x.classList.toggle('on', x === b); });
        render();
      };
      $('periods').onclick = function (ev) {
        var b = ev.target.closest('button[data-p]');
        if (!b) return;
        period = b.getAttribute('data-p');
        document.querySelectorAll('#periods button').forEach(function (x) { x.classList.toggle('on', x === b); });
        render();
      };
      $('themeseg').onclick = function (ev) {
        var b = ev.target.closest('button[data-t]');
        if (!b) return;
        var t = b.getAttribute('data-t');
        if (data) data.theme = t;
        applyThemeCSS(t);
        document.querySelectorAll('#themeseg button').forEach(function (x) { x.classList.toggle('on', x === b); });
        postAPI('/api/theme?set=' + t);
      };
      $('islandbtn').onclick = function () { postAPI('/api/mode?set=island'); };
      $('pillbtn').onclick = function () { postAPI('/api/mode?set=pill'); };
      $('browserbtn').onclick = function () { postAPI('/api/mode?set=browser'); };
      var PRIVACY = document.documentElement.getAttribute('data-tb-privacy') === '1';
      function applyPrivacyUI() {
        var b = $('privacybtn');
        if (b) {
          b.textContent = 'Privacy mask: ' + (PRIVACY ? 'on' : 'off');
          b.classList.toggle('on', PRIVACY);
        }
        document.documentElement.setAttribute('data-tb-privacy', PRIVACY ? '1' : '0');
      }
      applyPrivacyUI();
      $('privacybtn').onclick = function () {
        var turningOn = !PRIVACY;
        fetch('/api/privacy?set=' + (turningOn ? 'on' : 'off'), { method: 'POST', headers: { 'X-TokenBurn-Token': CSRF } })
          .then(function (r) { return r.ok ? r.json() : null; })
          .then(function (j) {
            if (!j || !j.ok) return;
            PRIVACY = turningOn;
            applyPrivacyUI();
            // The stats payloads are masked server-side, but the cached snapshot in
            // this tab still holds real labels: blur identity-bearing regions until
            // the next masked poll replaces them, so no real names ever flash.
            var vb = $('viewbody');
            if (vb) vb.style.filter = 'blur(9px)';
            if (!drawerEl.hidden) drawerEl.style.filter = 'blur(9px)';
            poll(true);
          });
      };

      var drawerBackdrop = document.createElement('div');
      drawerBackdrop.className = 'drawer-backdrop';
      drawerBackdrop.hidden = true;
      var drawerEl = document.createElement('div');
      drawerEl.className = 'drawer';
      drawerEl.hidden = true;
      document.body.appendChild(drawerBackdrop);
      document.body.appendChild(drawerEl);

      var drawerTimer = null, drawerState = null, detailReqSeq = 0, detailAbort = null;
      function closeDetail() {
        detailReqSeq++;
        if (detailAbort) { try { detailAbort.abort(); } catch (e) {} detailAbort = null; }
        drawerBackdrop.hidden = true;
        drawerEl.hidden = true;
        drawerState = null;
        if (drawerTimer) { clearInterval(drawerTimer); drawerTimer = null; }
      }
      drawerBackdrop.onclick = closeDetail;
      document.addEventListener('keydown', function (ev) {
        if (ev.key === 'Escape' && !drawerEl.hidden) { closeDetail(); return; }
        if (ev.key === '/' && document.activeElement && document.activeElement.tagName !== 'INPUT') {
          var s = document.querySelector('.search');
          if (s) { ev.preventDefault(); s.focus(); }
        }
        if ((ev.metaKey || ev.ctrlKey) && ev.key >= '1' && ev.key <= '5') {
          var btns = document.querySelectorAll('#periods button[data-p]');
          var idx = parseInt(ev.key, 10) - 1;
          if (btns[idx]) { ev.preventDefault(); btns[idx].click(); }
        }
      });
      var csBtn = $('copysumbtn');
      if (csBtn) csBtn.onclick = function () {
        if (!data) return;
        var rng = range(), lv = data.live || {}, sm = savingsMeta(rng);
        var spendLine = (rng.spend > 0 || !(rng.tokens > 0)) ? money(rng.spend || 0) : 'unbilled';
        var dirLine = sm.hasComparison ? ('~' + money(rng.directListPrice)) : 'n/a';
        var savLine = sm.hasComparison
          ? (((rng.savings || 0) < 0 ? '' : '~') + money(rng.savings) + ' (' + (rng.savingsPct || 0).toFixed(1) + '%' + (sm.isPartial ? ', ' + sm.coveragePct.toFixed(0) + '% covered' : '') + ')')
          : 'n/a';
        var md = '**TokenBurn (' + period + ')**\n' +
          '- Tokens: ' + fmtTok(rng.tokens) + ' (' + fmtTok(rng.localTokens) + ' local)\n' +
          '- Billed Spend: ' + spendLine + ' (Direct API est. ' + dirLine + ')\n' +
          '- Est. Savings: ' + savLine + '\n' +
          '- Gateway: ' + (lv.statusText || 'Connected');
        if (navigator.clipboard && navigator.clipboard.writeText) {
          navigator.clipboard.writeText(md).then(function () {
            csBtn.textContent = '✓ Copied';
            setTimeout(function () { csBtn.textContent = 'Copy summary'; }, 1500);
          });
        }
      };

      function fmtAge(sec) {
        if (!isFinite(sec) || sec < 0) return '—';
        if (sec < 60) return Math.round(sec) + 's ago';
        if (sec < 3600) return Math.round(sec / 60) + 'm ago';
        return (sec / 3600).toFixed(1) + 'h ago';
      }

      function renderMiniTrend(daily, ctx) {
        if (!daily || !daily.length) return '';
        var maxV = Math.max.apply(null, daily.map(function (d) { return d.tokens || 0; }).concat([1]));
        var W = 480, H = 76, bw = W / daily.length;
        var bars = daily.map(function (d, i) {
          var h = Math.max(2, (d.tokens || 0) / maxV * (H - 14));
          var x = (i * bw + 2).toFixed(1), y = (H - h - 2).toFixed(1), w = Math.max(4, bw - 4).toFixed(1);
          var bCs = inferCostSource(d, ctx || {});
          return '<rect x="' + x + '" y="' + y + '" width="' + w + '" height="' + h.toFixed(1) + '" rx="3" fill="var(--from)" opacity="' + ((d.tokens || 0) > 0 ? '0.85' : '0.18') + '"><title>' + esc(d.date) + ': ' + fmtTok(d.tokens) + ' tok · ' + esc(fmtSpendPlain(d.spend, bCs, d.tokens)) + '</title></rect>';
        }).join('');
        var maxS = 0;
        daily.forEach(function (d) { if ((d.spend || 0) > maxS) maxS = d.spend || 0; });
        var spendLine = '';
        if (maxS > 0) {
          var spts = daily.map(function (d, i) {
            return (i * bw + bw / 2).toFixed(1) + ',' + (H - 4 - (d.spend || 0) / maxS * (H - 12)).toFixed(1);
          });
          spendLine = '<polyline points="' + spts.join(' ') + '" fill="none" stroke="#fb7185" stroke-width="1.6" opacity="0.9" stroke-linejoin="round"/>';
        }
        return '<svg viewBox="0 0 ' + W + ' ' + H + '" style="width:100%;height:76px;display:block">' + bars + spendLine + '</svg>';
      }

      // Isolated P1 analytics renderer for the detail drawer; renderDetail appends
      // its output. Kept self-contained so drawer edits elsewhere stay conflict-free.
      function renderAnalytics(a) {
        if (!a) return '';
        var totals = [['Input', a.input || 0], ['Output', a.output || 0], ['Cached', a.cached || 0], ['Uncached', a.uncached || 0]]
          .map(function (kv) { return '<div class="period-box"><small>' + esc(kv[0]) + '</small><b>' + fmtTok(kv[1]) + '</b></div>'; }).join('');
        var last = a.lastSuccessEpoch > 0 ? fmtAge(Math.max(0, (Date.now() - a.lastSuccessEpoch * 1000) / 1000)) : '';
        var facts = [
          ['Avg latency', a.avgLatency > 0 ? a.avgLatency.toFixed(2) + 's' : '—'],
          ['p95 latency', a.p95Latency > 0 ? a.p95Latency.toFixed(2) + 's' : '—'],
          ['Cost / M tok', a.costPerMillion > 0 ? money(a.costPerMillion) : '—'],
          ['Provider', a.provider || '—'],
          ['Gateway', a.gateway || '—']
        ];
        if (last) facts.push(['Last poll', last]);
        if (a.subscriptionCost != null) facts.push(['Subscription (monthly)', money(a.subscriptionCost)]);
        return '<div class="drawer-sec"><h3>Usage analytics</h3>' +
          '<div class="period-grid">' + totals + '</div>' +
          '<table><tbody>' + facts.map(function (kv) {
            return '<tr><td style="color:var(--muted)">' + esc(kv[0]) + '</td><td class="num">' + esc(kv[1]) + '</td></tr>';
          }).join('') + '</tbody></table>' +
          (a.hourly && a.hourly.length ? '<div style="margin-top:10px">' + renderMiniTrend(a.hourly) + '</div>' : '') +
          '</div>';
      }

      function renderDetail(d) {
        drawerEl.style.filter = '';   // fresh masked detail landed; drop the privacy blur
        if (d.kind === 'savings') {
          var sm = savingsMeta(d);
          var savNeg = (d.savings || 0) < 0;
          var covBanner = sm.isPartial
            ? '<div class="cov-banner">Partial comparison: covers <b>' + sm.coveragePct.toFixed(1) + '%</b> of billed spend (' + money(sm.coveredSpend) + ' priced · ' + money(sm.unpricedSpend) + ' unpriced excluded from savings).</div>'
            : '';
          var shtml = '<div class="drawer-head"><div class="grow"><h2 class="drawer-title">' + esc(d.name) + '</h2><div class="drawer-sub">Cache-aware retail API estimate vs covered billed proxy spend</div></div><button class="drawer-close" id="drawerclose" title="Close">×</button></div>' +
            covBanner +
            '<div class="drawer-kpis">' +
            '<div class="drawer-kpi"><div class="label">Direct API est.</div><div class="val"' + (sm.hasComparison ? '' : ' style="color:var(--muted)"') + '>' + (sm.hasComparison ? '~' + money(d.directListPrice) : '—') + '</div></div>' +
            '<div class="drawer-kpi"><div class="label">' + (sm.isPartial ? 'Covered billed spend' : 'Billed spend') + '</div><div class="val" style="color:var(--amber)">' + (sm.coveredSpend > 0 || sm.totalSpend === 0 ? money(sm.coveredSpend) : '—') + '</div>' + (sm.isPartial ? '<div class="sub">of ' + money(sm.totalSpend) + ' total billed</div>' : '') + '</div>' +
            '<div class="drawer-kpi"><div class="label">Est. savings</div><div class="val" style="color:' + (!sm.hasComparison ? 'var(--muted)' : (savNeg ? 'var(--rose)' : 'var(--emerald)')) + '">' + (sm.hasComparison ? ((savNeg ? '' : '~') + money(d.savings)) : '—') + '</div></div>' +
            '<div class="drawer-kpi"><div class="label">Savings %</div><div class="val" style="color:' + (!sm.hasComparison ? 'var(--muted)' : (savNeg ? 'var(--rose)' : 'var(--emerald)')) + '">' + (sm.hasComparison ? (d.savingsPct || 0).toFixed(1) + '%' : '—') + '</div>' + (sm.isPartial ? '<div class="sub">' + sm.coveragePct.toFixed(0) + '% coverage</div>' : '') + '</div>' +
            '</div><div class="drawer-sec"><h3>Per-model savings</h3><table><thead><tr><th>Model</th><th class="num">Direct est.</th><th class="num">Spend</th><th class="num">Est. savings</th></tr></thead><tbody>' +
            (d.models || []).slice(0, 12).map(function (m) {
              var mCs = inferCostSource(m, { kind: 'model' });
              var mComparable = (mCs === 'billed' || mCs === 'mixed') && (m.spend || 0) > 0 && (m.directEstimate || 0) > 0;
              var mDir = (m.directEstimate || 0) > 0 ? ('~' + money(m.directEstimate)) : '<span class="prov-muted">—</span>';
              var mSav = mComparable
                ? '<span class="' + ((m.savings || 0) < 0 ? 'sav-neg' : 'sav-pos') + '">' + ((m.savings || 0) < 0 ? '' : '~') + money(m.savings) + '</span>'
                : '<span class="prov-muted">—</span>';
              return '<tr class="clickable" data-dk="model" data-dn="' + esc(m.name) + '"><td><b>' + esc(m.name) + '</b>' + modelProvBadge(m) + '</td><td class="num">' + mDir + '</td><td class="num">' + fmtSpendHTML(m.spend, mCs, m.tokens) + '</td><td class="num">' + mSav + '<span class="chev">›</span></td></tr>';
            }).join('') + '</tbody></table></div>';
          drawerEl.innerHTML = shtml;
          var scb = $('drawerclose'); if (scb) scb.onclick = closeDetail;
          return;
        }
        var isGw = d.kind === 'gateway';
        var isModel = d.kind === 'model';
        var live = d.live || {};
        var detailCtx = { kind: d.kind, name: d.name, trackingMode: live.trackingMode, fallbackSource: d.costSource };
        var provLabels = { billed: 'Billed', local: 'Local', subscription: 'Subscription', estimated: 'Estimated', mixed: 'Mixed', unknown: 'Unbilled' };
        var statusBadge = isGw
          ? '<span class="pill-tag ' + (d.offline ? '' : 'live') + '">' + esc(d.statusText || (d.offline ? 'Offline' : 'Connected')) + '</span>'
          : isModel
            ? '<span class="pill-tag">' + esc((d.costSource && provLabels[d.costSource]) || 'Model') + '</span>'
            : (live.streaming ? '<span class="pill-tag live">Streaming · ' + fmtRate(live.tokPerSec) + ' tok/s</span>'
              : (live.running ? '<span class="pill-tag">Running</span>' : '<span class="pill-tag">Idle</span>'));
        var subLine = isGw
          ? (d.endpoint || 'LiteLLM Proxy') + (d.lastSuccessAgoSec != null ? ' · last poll ' + fmtAge(d.lastSuccessAgoSec) : '')
          : isModel
            ? ('Model' + (d.provider ? ' · ' + d.provider : '') + (d.costSource ? ' · ' + (provLabels[d.costSource] || d.costSource) : ''))
            : ('Tracking: ' + (live.trackingMode || d.costSource || 'unverified') + (d.project ? ' · Project: ' + d.project : ''));
        var html = '<div class="drawer-head">' +
          '<span class="appbadge ' + (live.streaming ? 'streaming' : '') + '"><span class="disc"><img src="' + esc(iconSrc(isGw ? 'litellm' : d.name, live.bundleID)) + '" alt=""></span></span>' +
          '<div class="grow"><h2 class="drawer-title">' + esc(d.name) + '</h2><div class="drawer-sub">' + esc(subLine) + '</div></div>' +
          statusBadge +
          '<button class="drawer-close" id="drawerclose" title="Close">×</button></div>';

        var periods = d.periods || [];
        var p1d = periods[0] || { tokens: 0, spend: 0 }, p7d = periods[1] || { tokens: 0, spend: 0 };
        var p7dCs = inferCostSource(p7d, detailCtx);
        var p7dParts = spendParts(p7d.spend, p7dCs, p7d.tokens);
        var p7dSub = '';
        if (p7dCs === 'unknown') p7dSub = live.trackingMode ? ('Not reported (' + live.trackingMode + ')') : 'Cost not reported';
        else if (p7dCs === 'local') p7dSub = 'Local record · charge not reported';
        else if (p7dCs === 'subscription') p7dSub = 'Covered by subscription';
        else if (p7dCs === 'estimated') p7dSub = 'Estimated (not billed)';
        else if (p7dCs === 'mixed') p7dSub = 'Billed portion · excludes unbilled';
        if ((p7d.directEstimate || 0) > 0) {
          p7dSub = (p7dSub ? p7dSub + ' · ' : '') + '~' + money(p7d.directEstimate) + ' direct est.' +
            (p7d.coveragePct != null && isFinite(p7d.coveragePct) && p7d.coveragePct < 99.5 ? ' (' + p7d.coveragePct.toFixed(0) + '% covered)' : '');
        }
        if (p7d.estimatedTokens > 0) p7dSub += ' · sample: ' + fmtTok(p7d.estimatedTokens) + ' tokens';
        html += '<div class="drawer-kpis">' +
          '<div class="drawer-kpi"><div class="label">' + (isGw ? 'Proxy 24h tokens' : (isModel ? '24h tokens' : 'Today tokens')) + '</div><div class="val">' + fmtTok((isGw || isModel) ? p1d.tokens : (live.todayTokens || p1d.tokens)) + '</div></div>' +
          '<div class="drawer-kpi"><div class="label">7-day spend</div><div class="val" style="color:' + (p7dParts.muted ? 'var(--muted)' : 'var(--amber)') + '">' + esc(p7dParts.text) + '</div>' + (p7dSub ? '<div class="sub">' + esc(p7dSub) + '</div>' : '') + '</div>' +
          '<div class="drawer-kpi"><div class="label">Avg TTFT (recent)</div><div class="val">' + (d.avgTtftSec > 0 ? d.avgTtftSec.toFixed(2) + 's' : '—') + '</div></div>' +
          '<div class="drawer-kpi"><div class="label">Prompt cache hit</div><div class="val" style="color:var(--emerald)">' + (d.cacheHitPct > 0 ? d.cacheHitPct.toFixed(1) + '%' : '—') + '</div></div>' +
          '</div>';

        if (isGw && d.keyBudget && (d.keyBudget.maxBudget > 0 || d.keyBudget.teamMaxBudget > 0)) {
          var kb = d.keyBudget;
          html += '<div class="drawer-sec"><h3>Key &amp; team budgets</h3>';
          if (kb.maxBudget > 0) {
            var kpct = Math.min(100, kb.spend / kb.maxBudget * 100);
            var rpmTxt = kb.rpmLimit ? (Math.round(d.liveRPM || 0) + ' / ' + kb.rpmLimit + ' RPM') : '';
            var tpmTxt = kb.tpmLimit ? (fmtTok(d.liveTPM || 0) + ' / ' + fmtTok(kb.tpmLimit) + ' TPM') : '';
            html += '<div style="display:flex;justify-content:space-between;font-size:12.5px;margin-bottom:6px"><b>Key: ' + money(kb.spend) + ' / ' + money(kb.maxBudget) + '</b><span style="color:var(--muted)">' + rpmTxt + (rpmTxt && tpmTxt ? ' · ' : '') + tpmTxt + '</span></div>' +
              '<div class="bar" style="height:6px;margin-bottom:10px"><i style="width:' + kpct.toFixed(1) + '%"></i></div>';
          }
          if (kb.teamMaxBudget > 0) {
            var tsp = kb.teamSpend || 0, tpct = Math.min(100, tsp / kb.teamMaxBudget * 100);
            html += '<div style="display:flex;justify-content:space-between;font-size:12.5px;margin-bottom:6px"><b>Team' + (kb.teamId ? ' (' + esc(kb.teamId) + ')' : '') + ': ' + money(tsp) + ' / ' + money(kb.teamMaxBudget) + '</b><span style="color:var(--muted)">' + tpct.toFixed(0) + '%</span></div>' +
              '<div class="bar" style="height:6px"><i style="width:' + tpct.toFixed(1) + '%"></i></div>';
          }
          html += '</div>';
        }
        if (isGw && d.lastError) {
          html += '<div class="drawer-sec"><h3>Last error</h3><div style="font-size:12px;color:#fb7185;background:var(--panel2);padding:8px 10px;border-radius:8px">' + esc(d.lastError) + '</div></div>';
        }

        if (periods.length) {
          html += '<div class="drawer-sec"><h3>Period breakdown</h3><div class="period-grid">' +
            periods.map(function (p) {
              var pCs = inferCostSource(p, detailCtx);
              var extra = [];
              if ((p.directEstimate || 0) > 0) extra.push('~' + money(p.directEstimate) + ' direct est.');
              if (p.observedTokens > 0) extra.push('Sample: ' + fmtTok(p.observedTokens) + ' tokens');
              if (p.coveragePct != null && isFinite(p.coveragePct) && p.coveragePct < 99.5) extra.push(p.coveragePct.toFixed(0) + '% covered');
              if ((p.unattributedTokens || 0) > 0.5) extra.push(fmtTok(p.unattributedTokens) + ' unattributed');
              return '<div class="period-box"><small>' + esc(p.label) + '</small><b>' + fmtTok(p.tokens) + '</b><small>' + fmtSpendHTML(p.spend, pCs, p.tokens) + '</small>' + (extra.length ? '<small class="prov-muted" style="margin-top:2px">' + esc(extra.join(' · ')) + '</small>' : '') + '</div>';
            }).join('') + '</div></div>';
        }

        var trendBk = (d.hourly && d.hourly.length) ? d.hourly : (d.daily || []);
        if (trendBk.length) {
          html += '<div class="drawer-sec"><h3>' + (d.hourly && d.hourly.length ? '24-hour trend (UTC) — tokens & spend' : '14-day trend — tokens & spend') + '</h3>' + renderMiniTrend(trendBk, detailCtx) + '</div>';
        }

        if (isGw && d.routedApps && d.routedApps.length) {
          html += '<div class="drawer-sec"><h3>Routed harnesses</h3>' + d.routedApps.map(function (a) {
            return '<div class="row clickable" data-dk="app" data-dn="' + esc(a.name) + '"><span class="appbadge ' + (a.streaming ? 'streaming' : '') + '"><span class="disc"><img src="' + esc(iconSrc(a.name)) + '" alt=""></span></span><b class="grow">' + esc(a.name) + '</b><span>' + (a.streaming ? fmtRate(a.tokPerSec) + ' tok/s' : fmtTok(a.todayTokens || 0)) + '</span><span class="chev">›</span></div>';
          }).join('') + '</div>';
        }

        if (isModel && d.apps && d.apps.length) {
          html += '<div class="drawer-sec"><h3>Applications</h3>' + d.apps.map(function (a) {
            var aCs = inferCostSource(a, { kind: 'app', name: a.name });
            return '<div class="row clickable" data-dk="app" data-dn="' + esc(a.name) + '"><span class="appbadge"><span class="disc"><img src="' + esc(iconSrc(a.name)) + '" alt=""></span></span><b class="grow">' + esc(a.name) + '</b><span>' + fmtTok(a.tokens || 0) + ' · ' + fmtSpendHTML(a.spend, aCs, a.tokens) + '</span><span class="chev">›</span></div>';
          }).join('') + '</div>';
        }

        var models = d.models || [];
        if (models.length) {
          html += '<div class="drawer-sec"><h3>Models (recent ' + (d.recentRequestCount || 0) + ' reqs)</h3><table><thead><tr><th>Model</th><th class="num">Tokens</th><th class="num">TTFT</th><th class="num">Cache</th><th class="num">Spend</th></tr></thead><tbody>' +
            models.map(function (m) {
              var mCs = inferCostSource(m, { kind: 'model', trackingMode: live.trackingMode, fallbackSource: d.costSource });
              return '<tr class="clickable" data-dk="model" data-dn="' + esc(m.name) + '"><td><b>' + esc(m.name) + '</b></td><td class="num">' + fmtTok(m.tokens) + '</td><td class="num" style="color:var(--muted)">' + (m.avgTtftSec > 0 ? m.avgTtftSec.toFixed(1) + 's' : '—') + '</td><td class="num">' + (m.cachePct > 0 ? m.cachePct.toFixed(0) + '%' : '—') + '</td><td class="num">' + fmtSpendHTML(m.spend, mCs, m.tokens) + '<span class="chev">›</span></td></tr>';
            }).join('') + '</tbody></table></div>';
        }

        var recent = d.recent || [];
        html += '<div class="drawer-sec"><h3>Recent requests</h3>' + (recent.length
          ? '<table><thead><tr><th>Time</th><th>' + (isGw ? 'Harness / Model' : (isModel ? 'Harness' : 'Model')) + '</th><th class="num">Tokens</th><th class="num">TTFT</th><th class="num">Cache</th><th class="num">Cost</th></tr></thead><tbody>' +
            recent.slice(0, 15).map(function (r) {
              var dt = new Date(r.ts * 1000);
              var ts = dt.toTimeString().slice(0, 8);
              var label = isGw ? (esc(r.source) + ' · ' + esc(r.model)) : (isModel ? esc(r.source || '—') : esc(r.model));
              var rCs = inferCostSource(r, detailCtx);
              return '<tr><td style="color:var(--muted);font-size:11.5px">' + ts + '</td><td style="font-size:12px;max-width:170px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap" title="' + label + '">' + label + '</td><td class="num">' + fmtTok(r.tokens) + '</td><td class="num" style="color:var(--muted)">' + (r.ttftSec > 0 ? r.ttftSec.toFixed(1) + 's' : '—') + '</td><td class="num" style="color:var(--emerald)">' + (r.cachePct > 0 ? r.cachePct.toFixed(0) + '%' : '—') + '</td><td class="num">' + fmtSpendHTML(r.spend, rCs, r.tokens) + '</td></tr>';
            }).join('') + '</tbody></table>'
          : '<div class="empty">No recent in-window requests recorded yet.</div>') + '</div>';

        html += renderAnalytics(d.analytics);

        drawerEl.innerHTML = html;
        var cb = $('drawerclose'); if (cb) cb.onclick = closeDetail;
      }

      function fetchDetail(kind, name, silent) {
        var seq = ++detailReqSeq;
        if (detailAbort) { try { detailAbort.abort(); } catch (e) {} detailAbort = null; }
        var opts = { cache: 'no-store' };
        if (typeof AbortController !== 'undefined') {
          detailAbort = new AbortController();
          opts.signal = detailAbort.signal;
        }
        fetch('/api/detail?kind=' + encodeURIComponent(kind) + '&name=' + encodeURIComponent(name), opts)
          .then(function (r) {
            if (!r.ok) throw new Error('HTTP ' + r.status);
            return r.json();
          })
          .then(function (payload) {
            if (seq !== detailReqSeq || !drawerState || drawerEl.hidden || drawerState.kind !== kind || drawerState.name !== name) return;
            renderDetail(payload);
          })
          .catch(function (err) {
            if (err && err.name === 'AbortError') return;
            if (seq !== detailReqSeq || !drawerState || drawerEl.hidden || drawerState.kind !== kind || drawerState.name !== name) return;
            if (!silent) {
              drawerEl.innerHTML = '<div class="drawer-head"><h2 class="drawer-title">' + esc(name) + '</h2><button class="drawer-close" id="drawerclose">×</button></div><div class="empty">Could not load details.</div>';
              var cb2 = $('drawerclose'); if (cb2) cb2.onclick = closeDetail;
            }
          });
      }

      function openDetail(kind, name) {
        detailReqSeq++;
        drawerBackdrop.hidden = false;
        drawerEl.hidden = false;
        drawerState = { kind: kind, name: name };
        drawerEl.innerHTML = '<div class="drawer-head"><h2 class="drawer-title">' + esc(name) + '</h2><button class="drawer-close" id="drawerclose">×</button></div><div class="empty">Loading details…</div>';
        var cb = $('drawerclose'); if (cb) cb.onclick = closeDetail;
        fetchDetail(kind, name, false);
        if (drawerTimer) clearInterval(drawerTimer);
        drawerTimer = setInterval(function () {
          if (drawerState && !drawerEl.hidden) fetchDetail(drawerState.kind, drawerState.name, true);
        }, 3000);
      }

      document.body.addEventListener('click', function (ev) {
        var el = ev.target.closest('[data-dk][data-dn]');
        if (!el) return;
        openDetail(el.getAttribute('data-dk'), el.getAttribute('data-dn'));
      });

      (function () {
        var sp = new URLSearchParams(location.search);
        var fk = sp.get('focusKind'), fn = sp.get('focusName');
        if (fk && fn) setTimeout(function () { openDetail(fk, fn); }, 250);
      })();

      var tip = $('tooltip');
      document.addEventListener('mousemove', function (ev) {
        var hit = ev.target.closest && ev.target.closest('rect[data-i]');
        if (!hit || !curBuckets.length) { tip.style.display = 'none'; return; }
        var b = curBuckets[Number(hit.getAttribute('data-i'))];
        if (!b) { tip.style.display = 'none'; return; }
        var bCs = b.costSource && VALID_COST_SOURCES[b.costSource] ? b.costSource
          : ((b.spend || 0) > 0 ? 'billed' : ((b.tokens || 0) > 0 && (b.localTokens || 0) >= (b.tokens || 0) ? 'local' : ((b.tokens || 0) > 0 ? 'unknown' : 'billed')));
        tip.innerHTML = '<b>' + esc(dayLabel(b.date)) + '</b><br>' + fmtTok(b.tokens) + ' tok · ' + esc(fmtSpendPlain(b.spend, bCs, b.tokens));
        tip.style.display = 'block';
        tip.style.left = Math.min(window.innerWidth - 180, ev.clientX + 12) + 'px';
        tip.style.top = Math.max(8, ev.clientY - 54) + 'px';
      });

      var lastStatsText = '', statsReqSeq = 0;
      function poll(initial) {
        if (!initial && document.hidden) return;
        var seq = ++statsReqSeq;
        fetch('/api/stats', { cache: 'no-store' }).then(function (r) {
          if (!r.ok) throw new Error('HTTP ' + r.status);
          return r.text();
        }).then(function (txt) {
          if (seq !== statsReqSeq) return;
          if (!initial && txt === lastStatsText) return;
          lastStatsText = txt;
          data = JSON.parse(txt);
          render();
        }).catch(function () {});
      }
      const groups={
      Overview:{overview:'Summary',projects:'Projects',recon:'Reconcile',share:'Share'},
      Live:{sessions:'Applications',timeline:'Timeline',meters:'Custom sources',fleet:'Fleet',opscost:'Session costs',machines:'Machines'},
      Models:{modelcmp:'Compare',hardware:'Local compute',intelligence:'Insights',routingrec:'Routing advisor'},
      Budgets:{budgets:'Spending',plans:'Subscriptions',runway:'Runway'},
      Settings:{prefs:'Preferences',gateways:'Gateways',routing:'Observed routes',logos:'App logos'}};
      let snapshots=[],snapshotError='';
      function navigate(v){view=v;$('tools').open=false;render()}
      if(typeof Element!=='undefined'){
       ['islandbtn','pillbtn','privacybtn','themeseg'].forEach(id=>$('tray').appendChild($(id)));
       $('tray').insertAdjacentHTML('beforeend','<button class="side-btn" id="settings4">Settings</button>');
       $('settings4').onclick=()=>navigate('prefs');
       for(let id of ['tabs','subtabs']) $(id).onclick=e=>{if(e.target.dataset.page)navigate(e.target.dataset.page)};
       $('snap').onchange=async function(){
       const f=this.files[0];if(!f)return;this.value='';
       try{if(f.size>2048)throw Error();let s=JSON.parse(await f.text());
       if(s.version!==4||!['1 Day','1 Week','1 Month','1 Year','All Time'].includes(s.period)||!['tokens','spend','at'].every(k=>Number.isFinite(s[k])&&s[k]>=0&&s[k]<1e15)||s.at> Date.now()+60000)throw Error();
       if(!snapshots.some(x=>x.at===s.at&&x.tokens===s.tokens))snapshots.push({tokens:s.tokens,spend:s.spend,period:s.period,at:s.at});snapshotError=''
       }catch{snapshotError='Invalid snapshot. Use a TokenBurn 4.0 export.'}render()};
       document.addEventListener('click',e=>{if(e.target.id==='load4')$('snap').click();if(e.target.id==='clear4'){snapshots=[];snapshotError='';render()}});
      }
      function exportURL(type,bytes){return /TokenBurnNative/.test(navigator.userAgent)?'tokenburn-export://'+type+'#'+bytes:'data:'+(type==='png'?'image/png':'application/json')+';base64,'+bytes}
      function studio(body,r,l){
       const section=Object.keys(groups).find(k=>Object.hasOwn(groups[k],view))||'Overview';
       const button=(v,label,active)=>'<button data-page="'+v+'" class="'+(active?'picked':'')+'" aria-pressed="'+active+'">'+label+'</button>';
       $('tabs').innerHTML=Object.keys(groups).slice(0,4).map(k=>button(Object.keys(groups[k])[0],k,k===section)).join('');
       $('subtabs').innerHTML=Object.entries(groups[section]).map(([v,label])=>button(v,label,v===view)).join('');
       $('pagetitle').textContent=section;
       $('notice').textContent=section==='Live'&&l.fiveMinTokPerSec>0&&l.tokPerSec>3*l.fiveMinTokPerSec?'Spike detected  ·  '+(l.tokPerSec/l.fiveMinTokPerSec).toFixed(1)+'× the five-minute rate':'';
       const panel=(title,content)=>'<section class="vpanel"><h2>'+title+'</h2>'+content+'</section>';
       const table=(head,rows)=>rows.length?'<table><thead><tr>'+head.map(h=>'<th>'+h+'</th>').join('')+'</tr></thead><tbody>'+rows.map(row=>'<tr>'+row.map(c=>'<td>'+esc(String(c))+'</td>').join('')+'</tr>').join('')+'</tbody></table>':'<p>No records yet.</p>';
       const ins=data.insights||{},events=data.timeline||[],s=data.subscriptions||{};
       const meterTable=rows=>table(['Project','Application','Model','Tokens','tok/s','Billed','API equiv.'],rows.map(m=>[m.project,m.app,m.model,fmtTok(m.tokens),m.speed.toFixed(1),m.billed==null?'—':money(m.billed),m.equivalent==null?'—':money(m.equivalent)]));
       if(view==='meters')return panel('Custom sources',meterTable(data.meters||[])+'<p>Latest meters-v4.json snapshot · separate from ledger totals to avoid double counting. API equivalents use configured rates per million tokens.</p>');
       if(view==='projects'){
       const map=new Map();
       for(const a of r.apps||[]){const k=Object.hasOwn(ins.projects||{},a.name)?ins.projects[a.name]:'Unassigned',x=map.get(k)||[k,[],0,0];x[1].push(a.name);x[2]+=a.tokens||0;x[3]+=a.spend||0;map.set(k,x)}
       return panel('Project usage',table(['Project','Applications','Tokens','Recorded spend'],Array.from(map.values()).sort((a,b)=>b[2]-a[2]).map(x=>[x[0],x[1].join(' · '),fmtTok(x[2]),money(x[3])]))+'<p>Grouped by application mappings in insights.json.</p>')+((data.meters||[]).length?panel('Repository mappings · custom snapshot',meterTable(data.meters)):'')}
       if(view==='timeline')return panel('Recent activity','<p>Latest 120 records · primary gateway and local logs · independent of date filter</p>'+table(['Time','Application','Model','Source','Tokens','Billed'],events.map(e=>[new Date(e.at*1000).toLocaleTimeString(),e.app,e.model,e.localLog?'Local log':'Gateway',fmtTok(e.tokens),e.spend==null?'—':money(e.spend)])));
       if(view==='plans')return panel('Monthly commitments','<strong>'+money(s.monthlySubsUSD||0)+'</strong>'+table(['Application','Plan','Monthly'],(s.items||[]).map(x=>[x.name,x.tier||'Custom',money(x.monthlyUSD)])))+panel('Plan review',(ins.reviews||[]).map(x=>'<p>'+esc(x)+'</p>').join('')||'<p>Add a plan and equivalent rate in Preferences for comparisons.</p>');
       if(view==='hardware'){
       let local=events.filter(e=>e.localLog&&e.seconds>0);
       return panel('This Mac',table(['Physical memory','GPU load','GPU memory'],[[data.ramGB?Math.round(data.ramGB)+' GB':'—',data.gpuPct==null?'Unavailable':data.gpuPct+'%',data.gpuBytes==null?'Unavailable':(data.gpuBytes/1073741824).toFixed(2)+' GB']])+'<p>System-wide readings. Local logs can include remote models.</p>')+panel('Recent local records',table(['Application','Model','Output','Elapsed','Output / second'],local.slice(0,15).map(e=>[e.app,e.model,fmtTok(e.output),e.seconds.toFixed(2)+' s',(e.output/e.seconds).toFixed(1)])))+panel('Local model comparison',meterTable((data.meters||[]).filter(m=>m.local))+'<p>API equivalent uses your configured per-million rate. Electricity and hardware costs excluded.</p>')}
       if(view==='machines'){
       const current={version:4,at:Date.now(),period,tokens:r.tokens,spend:r.spend};
       return panel('Offline snapshots','<a class="vbtn" download="TokenBurn.json" href="'+exportURL('json',btoa(JSON.stringify(current)))+'">Save snapshot</a> <button class="btn" id="load4">Import JSON</button> <button class="btn" id="clear4">Clear</button><p>'+snapshotError+'</p>'+table(['Device','Captured','Period','Tokens','Spend'],[current,...snapshots].map((x,i)=>[i?'Snapshot '+i:'This Mac',new Date(x.at).toLocaleString(),x.period,fmtTok(x.tokens),money(x.spend)]))+'<p>Imported totals stay in this window. Shared accounts may overlap.</p>')+(Object.keys(ins.team||{}).length?panel('Shared workspace',table(['Device','Monthly spend'],Object.entries(ins.team))):'')}
       if(view==='share')return panel('Share your burn','<canvas width="1600" height="900" id="graphic"></canvas><a class="vbtn" download="TokenBurn.png" id="save4">Save PNG</a><p>Only totals and the daily trend are included.</p>');
       return body}
      function makeReport(r){
       const c=$('graphic'),g=c.getContext('2d'),bg=g.createLinearGradient(0,900,1550,0);bg.addColorStop(0,'#070921');bg.addColorStop(1,'#0117be');g.fillStyle=bg;g.fillRect(0,0,1600,900);
       function line(text,x,y,size){g.fillStyle='white';g.font='600 '+size+'px system-ui';g.fillText(text,x,y)}
       line('TokenBurn    /    '+period,88,120,45);line(fmtTok(r.tokens)+' tokens',80,335,134);line(money(r.spend)+' recorded spend',92,425,44);
       const days=r.daily||[],max=Math.max(1,...days.map(x=>x.tokens));days.forEach((x,i)=>{g.fillStyle='#abcaff';let w=1420/days.length;g.fillRect(90+i*w,810,w*.83,-Math.max(4,x.tokens/max*300))});
       $('save4').href=exportURL('png',c.toDataURL().split(',')[1])}
      poll(true);
      setInterval(function () { poll(false); }, 3000);
    })();
    </script>
    </body>
    </html>
    """#
}

// MARK: - Request analytics (operations rollups + P1 detail metrics)

extension AppDelegate {
    private struct OpRollup {
        var tokens = 0.0, spend = 0.0, prompt = 0.0, cached = 0.0
        var completion = 0.0, genSec = 0.0, durSec = 0.0
        var requests = 0
        var durations: [Double] = []

        mutating func add(_ r: Req) {
            tokens += r.total
            spend += r.spend
            prompt += r.prompt
            cached += r.cached
            completion += r.completion
            let dur = max(0, r.end.timeIntervalSince(r.start))
            genSec += max(0, r.end.timeIntervalSince(r.genStart))
            durSec += dur
            requests += 1
            durations.append(dur)
        }
    }

    /// Per-session and per-model rollups over the live recent window. Proxy-scope
    /// filtering already happened at ingest, so this only ever aggregates LiteLLM
    /// requests. Sessions are the opaque hashed identifiers captured from proxy
    /// metadata; rows without one are excluded from the session rollup.
    func operationsStats(window: RateWindow) -> [String: Any] {
        let from = window.end.addingTimeInterval(-window.span)
        var bySession: [String: OpRollup] = [:]
        var byModel: [String: OpRollup] = [:]
        for r in litellm.reqs.values where r.end >= from && r.end <= window.end {
            if !r.session.isEmpty { bySession[r.session, default: OpRollup()].add(r) }
            byModel[r.model, default: OpRollup()].add(r)
        }
        let sessions: [[String: Any]] = bySession
            .sorted { $0.value.tokens > $1.value.tokens }
            .prefix(12)
            .map { ["name": Privacy.label(.session, $0.key), "tokens": $0.value.tokens, "spend": $0.value.spend, "requests": $0.value.requests] }
        let models: [[String: Any]] = byModel
            .sorted { $0.value.tokens > $1.value.tokens }
            .prefix(12)
            .map { m, v in
                [
                    "name": Privacy.label(.model, m),
                    "tokens": v.tokens,
                    "spend": v.spend,
                    "requests": v.requests,
                    "avgLatency": v.requests > 0 ? v.durSec / Double(v.requests) : 0,
                    "p95Latency": tbPercentile(v.durations),
                    "tokPerSec": v.genSec > 0 ? v.completion / v.genSec : 0,
                    "cachePct": v.prompt > 0 ? v.cached / v.prompt * 100 : 0
                ]
            }
        var payload: [String: Any] = ["sessions": sessions, "models": models]
        if let ls = litellm.lastSuccess { payload["lastSuccessEpoch"] = ls.timeIntervalSince1970 }
        return payload
    }

    /// P1 metrics for the detail drawer: usage totals, latency spread, unit cost,
    /// routing context, hourly trend, and the monthly subscription cost — the latter
    /// only when the plan config maps this exact name to exactly one plan whose
    /// `source` matches verbatim and an active ledger subscription carries that
    /// plan's name verbatim.
    func detailAnalytics(kind: String, name: String, matchedReqs: [Req], isGateway: Bool, now: Date) -> [String: Any] {
        var input = 0.0, output = 0.0, cached = 0.0, spend = 0.0
        var durations: [Double] = []
        for r in matchedReqs {
            input += r.prompt
            output += r.completion
            cached += r.cached
            spend += r.spend
            durations.append(max(0, r.end.timeIntervalSince(r.start)))
        }
        let totalTokens = input + output
        var payload: [String: Any] = [
            "input": input,
            "output": output,
            "cached": cached,
            "uncached": max(0, input - cached),
            "avgLatency": durations.isEmpty ? 0 : durations.reduce(0, +) / Double(durations.count),
            "p95Latency": tbPercentile(durations),
            "costPerMillion": totalTokens > 0 ? spend / totalTokens * 1_000_000 : 0,
            "provider": topProvider(of: matchedReqs)
        ]
        let hasPrimary = matchedReqs.contains { $0.gateway == "primary" && $0.costSource != .local }
        if isGateway {
            payload["gateway"] = Privacy.label(.gateway, name)
        } else if hasPrimary {
            payload["gateway"] = "LiteLLM"
        } else {
            payload["gateway"] = ""
        }
        if (isGateway ? isPrimaryGatewayName(name) : hasPrimary), let ls = litellm.lastSuccess {
            payload["lastSuccessEpoch"] = ls.timeIntervalSince1970
        }
        payload["hourly"] = hourlyTrend(matchedReqs, now: now)
        if let sub = subscriptionCost(for: name) { payload["subscriptionCost"] = sub }
        return payload
    }

    /// Provider namespace of the heaviest model in the set ("anthropic/claude-…" →
    /// "anthropic"); empty when no model carries a namespaced id.
    private func topProvider(of reqs: [Req]) -> String {
        var byTokens: [String: Double] = [:]
        for r in reqs { byTokens[r.model, default: 0] += r.total }
        guard let top = byTokens.max(by: { $0.value < $1.value })?.key, top.contains("/") else { return "" }
        return String(top[..<top.firstIndex(of: "/")!])
    }

    /// 24 hourly buckets ending at the current hour, in the dashboard's hourly
    /// convention ("HH:00" label, local calendar).
    private func hourlyTrend(_ reqs: [Req], now: Date) -> [[String: Any]] {
        let curHourStart = Calendar.current.dateInterval(of: .hour, for: now)?.start ?? now
        let df = DateFormatter()
        df.dateFormat = "HH:00"
        var out: [[String: Any]] = []
        for offset in stride(from: 23, through: 0, by: -1) {
            let hStart = curHourStart.addingTimeInterval(Double(-offset) * 3600)
            let hEnd = hStart.addingTimeInterval(3600)
            var tok = 0.0, sp = 0.0
            for r in reqs where r.end >= hStart && r.end < hEnd {
                tok += r.total
                sp += r.spend
            }
            out.append(["date": df.string(from: hStart), "tokens": tok, "spend": sp])
        }
        return out
    }

    private func subscriptionCost(for name: String) -> Double? {
        let plans = insights.options?.plans ?? [:]
        let keys = plans.filter { $0.value.source == name }.map(\.key)
        guard keys.count == 1 else { return nil }
        return SubscriptionLedger.shared.activeEntries().first { $0.name == keys[0] }?.monthlyUSD
    }
}

/// Nearest-rank percentile over per-request durations; empty input yields 0.
/// Distinctive name so concurrent in-file helpers can never collide.
private func tbPercentile(_ durations: [Double], _ p: Double = 0.95) -> Double {
    guard !durations.isEmpty else { return 0 }
    let sorted = durations.sorted()
    let idx = min(sorted.count - 1, max(0, Int(ceil(p * Double(sorted.count))) - 1))
    return sorted[idx]
}

// MARK: - Privacy presentation mode

/// Presentation privacy mode ("Privacy mask") replaces identifying values — client
/// aliases, model names, gateway names and endpoints, projects, plan names, team ids
/// and error text — with stable generic labels at every presentation boundary
/// (dashboard payloads, popover, Dynamic Island, copy, exports). Stored history and
/// internal lookups keep real identities; only what leaves the app is masked. Labels
/// are deterministic per value and persisted so they survive relaunches and stay
/// consistent across surfaces and sessions.
enum Privacy {
    /// Identity namespace. The same real value masks under one label per kind so
    /// cross-surface joins keep matching after masking: stats rows ↔ drill-down,
    /// model tables ↔ per-model budget keys, app rows ↔ per-app project tags.
    enum Kind: String {
        case app, model, gateway, project, plan, team, session
        var labelWord: String {
            switch self {
            case .app: return "App"
            case .model: return "Model"
            case .gateway: return "Gateway"
            case .project: return "Project"
            case .plan: return "Plan"
            case .team: return "Team"
            case .session: return "Session"
            }
        }
    }

    static let defaultsKey = Config.privacyKey
    private static let labelsKey = "privacyLabels"
    private static let lock = NSLock()
    private static var cachedLabels: [String: String]?

    static var enabled: Bool { Config.defaults.bool(forKey: defaultsKey) }
    static func set(_ on: Bool) { Config.defaults.set(on, forKey: defaultsKey) }

    /// "Kind|real" -> masked label; persisted in defaults so labels survive relaunch.
    private static var labels: [String: String] {
        if let cached = cachedLabels { return cached }
        let stored = Config.defaults.dictionary(forKey: labelsKey) as? [String: String] ?? [:]
        cachedLabels = stored
        return stored
    }
    private static func saveLabels(_ map: [String: String]) {
        cachedLabels = map
        Config.defaults.set(map, forKey: labelsKey)
    }

    private static func fnv1a(_ s: String) -> Int {
        var hash: UInt64 = 2_166_136_261
        for byte in s.utf8 {
            hash ^= UInt64(byte)
            hash = (hash &* 0x00_00_01_00_00_00_01_B3) & 0xFFFF_FFFF
        }
        return Int(hash)
    }

    /// Bijective base-26 tag: 0→A … 25→Z, 26→AA … (never empty, never zero-padded).
    private static func letters(_ n: Int) -> String {
        var value = max(0, n), out = ""
        repeat {
            out = String(UnicodeScalar(UInt8(65 + value % 26))) + out
            value = value / 26 - 1
        } while value >= 0
        return out
    }

    /// Stable masked label for a real value, memoized in defaults. Deterministic from
    /// a hash of the keyed value, with probing only on the rare collision, so the
    /// same real value lands on the same label everywhere without order dependence.
    /// A disabled mode passes the real value through, so call sites never need a
    /// separate guard.
    static func label(_ kind: Kind, _ real: String) -> String {
        guard enabled else { return real }
        let trimmed = real.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = kind.rawValue + "|" + (trimmed.isEmpty ? real : trimmed)
        lock.lock(); defer { lock.unlock() }
        var map = labels
        if let existing = map[key] { return existing }
        var candidate = fnv1a(key)
        for _ in 0..<(26 * 26) {
            let word = kind.labelWord + " " + letters(candidate % (26 * 26))
            if !map.values.contains(word) {
                map[key] = word
                saveLabels(map)
                return word
            }
            candidate += 1
        }
        let fallback = kind.labelWord + " " + String(map.count)
        map[key] = fallback
        saveLabels(map)
        return fallback
    }

    /// Reverse-resolve a masked label back to the real value so a drill-down fetch
    /// keyed by a masked display name still matches the stored source. Real names
    /// pass through untouched (the map only stores masked labels).
    static func realValue(for kind: Kind, label masked: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        let prefix = kind.rawValue + "|"
        for (key, value) in labels where key.hasPrefix(prefix) && value == masked {
            return String(key.dropFirst(prefix.count))
        }
        return nil
    }

    /// Replace registered identities and URL hosts inside free text (warnings,
    /// reviews, status lines). Host masking runs first so names embedded in hosts
    /// cannot leak through as host fragments.
    static func redact(_ text: String) -> String {
        guard enabled, !text.isEmpty else { return text }
        lock.lock()
        let map = labels
        lock.unlock()
        var out = text
        if let hostRx = try? NSRegularExpression(pattern: "(https?://)([^/\\s:]+(?::\\d+)?)") {
            out = hostRx.stringByReplacingMatches(
                in: out, range: NSRange(out.startIndex..., in: out),
                withTemplate: "$1•••")
        }
        let pairs = map
            .compactMap { key, maskedLabel -> (real: String, label: String)? in
                guard let sep = key.firstIndex(of: "|") else { return nil }
                return (String(key[key.index(after: sep)...]), maskedLabel)
            }
            .sorted { $0.real.count > $1.real.count }
        for pair in pairs where pair.real.count > 2 && !pair.label.contains(pair.real) {
            // Replace every occurrence, not just the first; the label-contains-real
            // guard keeps a real name that is a prefix of its own label from looping.
            while out.range(of: pair.real, options: [.caseInsensitive]) != nil {
                guard let range = out.range(of: pair.real, options: [.caseInsensitive]) else { break }
                out.replaceSubrange(range, with: pair.label)
            }
        }
        return out
    }

    /// Error text can embed hostnames, paths and keys; under privacy mode the whole
    /// message is withheld rather than line-redacted.
    static func errorText(_ message: String) -> String {
        enabled ? "Error hidden (privacy mode)" : message
    }

    /// Proxy hostnames (bare, no scheme) shown in status lines.
    static func host(_ host: String) -> String { enabled ? "•••" : host }
}

// MARK: - Dashboard snapshot (JSON for the built-in server)

extension AppDelegate {
    /// JSON snapshot for the built-in dashboard. Live rates come from the shared
    /// 60–300s window; per-range rollups come from the persisted daily history.
    /// The legacy estimated field (grokTokens) is never included in any total, chart
    /// or cost figure — the dashboard reports measured usage only.
    private enum GPUReading {
        static let lock = NSLock()
        static var cached = [String:NSNumber]()
        static var expires: TimeInterval = 0
        static func sample() -> [String:NSNumber] {
            lock.lock()
            defer { lock.unlock() }
            let now = ProcessInfo.processInfo.systemUptime
            if now < expires { return cached }
            expires = now + 3
            cached.removeAll()
            var serviceList: io_iterator_t = 0
            if IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &serviceList) == KERN_SUCCESS {
                defer { IOObjectRelease(serviceList) }
                while true {
                    let gpu = IOIteratorNext(serviceList)
                    if gpu == 0 { break }
                    defer { IOObjectRelease(gpu) }
                    if let metrics = IORegistryEntryCreateCFProperty(gpu, "PerformanceStatistics" as CFString,kCFAllocatorDefault,0)?.takeRetainedValue() as? [String: NSNumber] {
                        cached["gpuPct"] = metrics["Device Utilization %"]
                        cached["gpuBytes"] = metrics["In use system memory"]
                    }
                }
            }
            return cached
        }
    }

    func dashboardStatsJSON() -> String {
        let window = windowSpan()
        let rates = liveRates(window: window)
        let live: [String: Any] = [
            "tokPerSec": rates.totals.all.completion / window.span,
            "rpm": rates.totals.all.requests / window.span * 60,
            "tpm": rates.totals.all.tokens / window.span * 60,
            "fiveMinTokPerSec": rates.five.completion / 300,
            "perHour": window.hasRecentLogs ? rates.perHour : 0,
            "fivePerHour": window.hasRecentLogs ? rates.fivePerHour : 0,
            // "offline" means nothing is burning anywhere: the proxy is down AND no
            // local source has recent activity either. proxyOffline/hasRecentLogs let
            // the dashboard distinguish "proxy down, local traffic still flowing".
            "offline": isOffline(at: window.now) && !window.hasRecentLogs,
            "proxyOffline": isOffline(at: window.now),
            "hasRecentLogs": window.hasRecentLogs,
            "localOnly": !Config.hasConfiguredProxy,
            "statusText": Privacy.redact(proxyStatus(window)),
        ]
        let liveApps: [[String: Any]] = rates.totals.groups
            .map { (name: $0.key, totals: $0.value) }
            .sorted { $0.totals.tokens > $1.totals.tokens }
            .map { ["name": Privacy.label(.app, $0.name), "tokens": $0.totals.tokens, "spend": $0.totals.spend,
                    "tokPerSec": $0.totals.completion / window.span] }
        var ranges: [String: Any] = [:]
        for span in HistoryStore.Span.cycleOrder + [.all] {
            ranges[span.rawValue] = dashboardRangeStats(span)
        }
        let openApps = openAppsSnapshot(window: window, rates: rates)
        let iconCatalog: [[String: Any]] = AppIconLibrary.shared.allManifestEntries().map {
            ["id": $0.id, "name": $0.displayName, "category": $0.category]
        }
        var payload: [String: Any] = [
            "iconRevision": AppIconLibrary.shared.revision,
            "iconCatalog": iconCatalog,
            "notchIsland": Config.defaults.bool(forKey: Config.notchKey),
            "theme": TB.theme.rawValue,
            "live": live,
            "liveApps": liveApps,
            "openApps": openApps,
            "ranges": ranges
        ]
        payload["operations"] = operationsStats(window: window)
        if let kb = litellm.keyInfo, kb.hasDisplayableQuota {
            var kdict: [String: Any] = ["spend": kb.spend]
            if let m = kb.maxBudget { kdict["maxBudget"] = m }
            if let d = kb.budgetDuration { kdict["duration"] = d }
            if let r = kb.budgetResetAt { kdict["resetAtEpoch"] = r.timeIntervalSince1970 }
            if let rpm = kb.rpmLimit { kdict["rpmLimit"] = rpm }
            if let tpm = kb.tpmLimit { kdict["tpmLimit"] = tpm }
            if let tid = kb.teamId { kdict["teamId"] = Privacy.label(.team, tid) }
            if let ts = kb.teamSpend { kdict["teamSpend"] = ts }
            if let tm = kb.teamMaxBudget { kdict["teamMaxBudget"] = tm }
            if let tr = kb.teamRpmLimit { kdict["teamRpmLimit"] = tr }
            if let tt = kb.teamTpmLimit { kdict["teamTpmLimit"] = tt }
            if !kb.modelSpend.isEmpty {
                kdict["modelSpend"] = Dictionary(uniqueKeysWithValues: kb.modelSpend.map { (Privacy.label(.model, $0.key), $0.value) })
            }
            if !kb.modelMaxBudget.isEmpty {
                kdict["modelMaxBudget"] = Dictionary(uniqueKeysWithValues: kb.modelMaxBudget.map { (Privacy.label(.model, $0.key), $0.value) })
            }
            payload["keyBudget"] = kdict
        }
        if SubscriptionLedger.shared.hasActiveDisplay {
            let mtd = history.currentCalendarMonthSpend(now: window.now)
            let st = SubscriptionLedger.shared.state
            let activeSubs = SubscriptionLedger.shared.activeMonthlySubscriptionsUSD
            var sdict: [String: Any] = [
                "enabled": true,
                "monthlySubsUSD": activeSubs,
                "mtdAPISpendUSD": mtd.apiSpend,
                "mtdTotalUSD": activeSubs + mtd.apiSpend,
                "resetAtEpoch": mtd.nextResetDate.timeIntervalSince1970,
                "items": SubscriptionLedger.shared.activeEntries().map { e -> [String: Any] in
                    ["name": Privacy.label(.plan, e.name), "tier": e.tierLabel, "monthlyUSD": e.monthlyUSD]
                }
            ]
            if let cap = st.monthlyCapUSD, cap > 0 {
                sdict["monthlyCapUSD"] = cap
            }
            payload["subscriptions"] = sdict
        }
        let monthly = history.currentCalendarMonthSpend(now:window.now)
        payload["mtdAPISpendUSD"] = monthly.apiSpend
        let plans = SubscriptionLedger.shared.activeEntries()
        let config = insights.options
        for plan in plans { _ = Privacy.label(.plan, plan.name) }   // register plan identities before redaction
        var analysis: [String:Any] = [
            "forecast": monthly.apiSpend * Double(monthly.daysInMonth) / Double(monthly.daysElapsed) + SubscriptionLedger.shared.activeMonthlySubscriptionsUSD,
            "elapsed":monthly.daysElapsed, "warnings":insights.warnings.map { Privacy.redact($0) },
            "projects":(config?.projects ?? [:]).reduce(into: [String: String]()) { $0[Privacy.label(.app, $1.key)] = Privacy.label(.project, $1.value) },
            "gateways":insights.gateways.reduce(into: [String: String]()) { $0[Privacy.label(.gateway, $1.key)] = Privacy.redact($1.value) },
            "team":insights.team.reduce(into: [String: String]()) { $0[Privacy.label(.team, $1.key)] = Privacy.redact($1.value) },
            "status":Privacy.redact(insights.status)
        ]
        let todayKey = HistoryStore.dayKey.string(from:window.now)
        let monthPrefix = todayKey.prefix(7)
        var sources: [String:SourceTotals] = [:]
        for (key,day) in history.days where key.hasPrefix(monthPrefix) && key <= todayKey {
            for (name,source) in day.bySource ?? [:] {
                sources[name, default:SourceTotals()].t += source.t
                sources[name, default:SourceTotals()].s += source.s
            }
        }
        var seen = Set<String>()
        var categories = Set<String>()
        var reviews: [String] = []
        for entry in plans {
            guard let plan = config?.plans?[entry.name], plan.equivalentPerMillion > 0 else { continue }
            if let category = plan.category, !categories.insert(category).inserted {
                reviews.append("Review overlap in " + category + " · " + entry.name)
            }
            guard seen.insert(plan.source).inserted, let source = sources[plan.source], source.s == 0, source.t > 0,
                  plans.filter({ config?.plans?[$0.name]?.source == plan.source }).count == 1 else {
                reviews.append(entry.name + " · insufficient exclusive unmetered usage"); continue
            }
            let equivalent = source.t / 1_000_000 * plan.equivalentPerMillion
            let fee = entry.monthlyUSD * Double(monthly.daysElapsed) / Double(monthly.daysInMonth)
            var note = String(format:"%@ · $%.2f API estimate vs $%.2f prorated fee", entry.name, equivalent,fee)
            if fee > 0 { note += String(format:" · %.0f%% estimated ROI",100*(equivalent-fee)/fee) }
            if monthly.daysElapsed >= 7, equivalent < fee, let alt = plan.alternativeMonthlyUSD, alt >= 0, alt < entry.monthlyUSD {
                note += String(format:" · check a cheaper tier’s limits ($%.2f/mo difference)",entry.monthlyUSD-alt)
            }
            reviews.append(note)
        }
        analysis["reviews"] = reviews.map { Privacy.redact($0) }
        payload["insights"] = analysis
        struct Meter: Decodable {
            let app, model: String
            let repository: String?
            let tokens, seconds: Double
            let billedUSD: Double?
            let local: Bool
        }
        let feed = WorkspaceInsights.root.appendingPathComponent("meters-v4.json")
        if let attrs = try? FileManager.default.attributesOfItem(atPath: feed.path),
           attrs[.type] as? FileAttributeType == .typeRegular, let size = attrs[.size] as? NSNumber, size.intValue <= 262144,
           let bytes = try? Data(contentsOf:feed), let meters = try? JSONDecoder().decode([Meter].self,from:bytes), meters.count <= 256 {
            payload["meters"] = meters.compactMap { m -> [String:Any]? in
                guard m.tokens >= 0, m.tokens <= 1e14, m.seconds > 0.001, m.seconds <= 31536000,
                      (m.billedUSD ?? 0) >= 0, (m.billedUSD ?? 0) < 1e10,
                      [m.app,m.model].allSatisfy({ !$0.isEmpty && $0.count <= 80 }) else { return nil }
                let project = m.repository.flatMap { config?.repositories?[$0] } ?? config?.projects?[m.app]
                var row:[String:Any] = ["app":Privacy.label(.app,m.app),"model":Privacy.label(.model,m.model),
                    "project":project.map { Privacy.label(.project,$0) } ?? "Unassigned",
                    "tokens":m.tokens,"speed":m.tokens/m.seconds,"local":m.local]
                row["billed"] = m.billedUSD
                if m.local, let rate = config?.localRates?[m.model], rate >= 0, rate <= 1e6 {
                    row["equivalent"] = rate * m.tokens / 1e6
                }
                return row
            }
        }
        let v4Scope = Config.ProxyScope.stored == .mine ? LiteLLMSource.activeScopeKey : nil
        let recent = ledger.recentEvents(gateway: "primary", scopeKey: v4Scope, includeLocal: true, limit: 120)
        payload["timeline"] = recent.map { e -> [String:Any] in
            var item: [String:Any] = ["at":e.start.timeIntervalSince1970,"app":Privacy.label(.app,e.source),
                "model":Privacy.label(.model,e.model),"tokens":e.total,"localLog":e.gateway == "local",
                "seconds":max(0,e.end.timeIntervalSince(e.start)), "output":e.completion]
            if let billed = e.spend { item["spend"] = billed }
            return item
        }
        payload["ramGB"] = Double(ProcessInfo.processInfo.physicalMemory) / 1073741824
        for (key, value) in GPUReading.sample() { payload[key] = value }
        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }

    private static func redactSecrets(_ s: String) -> String {
        var out = s
        for pat in ["(?i)Bearer\\s+[A-Za-z0-9._\\-]+", "sk-[A-Za-z0-9._\\-]{6,}", "(?i)(api_key|key|token)=[^&\\s]+"] {
            if let rx = try? NSRegularExpression(pattern: pat) {
                out = rx.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "***")
            }
        }
        return out
    }

    private struct ReconciledBucket {
        var routes: Set<String> = []
        var name: String
        var tokens: Double = 0
        var spend: Double = 0
        var hasBilled: Bool = false
        var costSources: Set<CostSource> = []
        var costSource: CostSource { CostSource.combine(costSources) }
    }

    private struct ReconciledDayRow {
        let date: String
        let tokens: Double
        let proxyTokens: Double
        let localTokens: Double
        let completion: Double
        let spend: Double
        let requests: Double
        let unmatchedSpend: Double
        let hasBilled: Bool
        let costSource: CostSource
    }

    private struct ReconciledRange {
        let tokens: Double
        let proxyTokens: Double
        let localTokens: Double
        let completion: Double
        let spend: Double
        let requests: Double
        let unmatchedSpend: Double
        let hasBilled: Bool
        let costSource: CostSource
        let daily: [ReconciledDayRow]
        let apps: [ReconciledBucket]
        let models: [ReconciledBucket]
    }

    private static let knownLocalSources: Set<String> = [
        AntigravitySource.sourceName,
        LocalAgentsSource.factorySourceName,
        LocalAgentsSource.codexSourceName,
        LocalAgentsSource.claudeSourceName,
        "Ollama"
    ]

    private func subscriptionCoveredSources() -> Set<String> {
        guard let plans = insights.options?.plans else { return [] }
        let activeNames = Set(SubscriptionLedger.shared.activeEntries().map { $0.name })
        var out = Set<String>()
        for (planName, plan) in plans where activeNames.contains(planName) {
            out.insert(plan.source)
        }
        return out
    }

    private func effectiveCostSource(for ev: LedgerEvent, subSources: Set<String>) -> CostSource {
        if ev.costSource == .local && subSources.contains(ev.source) {
            return .subscription
        }
        return ev.costSource
    }

    private func legacySourceCostSource(_ name: String, spend: Double, subSources: Set<String>) -> CostSource {
        if spend > 0 { return .billed }
        if subSources.contains(name) { return .subscription }
        if Self.knownLocalSources.contains(name) { return .local }
        return .unknown
    }

    private func isPrimaryGatewayName(_ drillName: String) -> Bool {
        let lower = drillName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.isEmpty || lower == "primary" || lower == "primary litellm" { return true }
        if let gates = insights.options?.gateways,
           gates.contains(where: { $0.name.lowercased() == lower }) {
            return false
        }
        if insights.gateways.keys.contains(where: { $0.lowercased() == lower }) {
            return false
        }
        return lower.contains("primary") || lower.contains("litellm")
    }

    private func spanBounds(_ span: HistoryStore.Span, now: Date) -> (first: Date, end: Date) {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let today = cal.startOfDay(for: now)
        if span == .all {
            let first = history.firstDay ?? today
            let end = max(today, history.days.keys.compactMap { HistoryStore.dayKey.date(from: $0) }.max() ?? today)
            return (first, end)
        }
        let end = today
        let first = cal.date(byAdding: .day, value: -(span.spanDays - 1), to: end) ?? end
        return (first, end)
    }

    /// Reconciles UsageLedger events with HistoryStore daily aggregates over [first, end]
    /// without double-counting, preserving pre-ledger history and surfacing explicit residuals.
    private func reconcileRange(first: Date, end: Date, gateway: String = "primary",
                                includeLocal: Bool = true) -> ReconciledRange {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let firstKey = HistoryStore.dayKey.string(from: first)
        let endKey = HistoryStore.dayKey.string(from: end)
        let scopeKey: String? = (gateway == "primary" && Config.ProxyScope.stored == .mine) ? LiteLLMSource.activeScopeKey : nil
        let ledgerEvents = ledger.events(from: firstKey, to: endKey, gateway: gateway, scopeKey: scopeKey, includeLocal: includeLocal)
        let subSources = subscriptionCoveredSources()

        var proxyByDay: [String: [LedgerEvent]] = [:]
        var localByDay: [String: [LedgerEvent]] = [:]
        for ev in ledgerEvents {
            if ev.channel == "proxy" {
                proxyByDay[ev.dayUTC, default: []].append(ev)
            } else if includeLocal {
                localByDay[ev.dayUTC, default: []].append(ev)
            }
        }

        var totalTokens = 0.0, totalProxyTokens = 0.0, totalLocalTokens = 0.0
        var totalCompletion = 0.0, totalSpend = 0.0, totalRequests = 0.0
        var totalUnmatchedSpend = 0.0
        var rangeHasBilled = false
        var rangeSources: Set<CostSource> = []
        var dailyRows: [ReconciledDayRow] = []
        var appMap: [String: ReconciledBucket] = [:]
        var modelMap: [String: ReconciledBucket] = [:]

        func addBucket(_ map: inout [String: ReconciledBucket], name: String, tokens: Double, spend: Double, hasBilled: Bool, cs: CostSource, route: String? = nil) {
            var b = map[name] ?? ReconciledBucket(name: name)
            if let route { b.routes.insert(route) }
            b.tokens += tokens
            b.spend += spend
            if hasBilled { b.hasBilled = true }
            b.costSources.insert(cs)
            map[name] = b
        }

        var day = first
        while day <= end {
            let key = HistoryStore.dayKey.string(from: day)
            let histRec = (gateway == "primary") ? history.days[key] : nil
            let pEvents = proxyByDay[key] ?? []
            let lEvents = localByDay[key] ?? []

            let ledgerProxyTok = pEvents.reduce(0.0) { $0 + $1.total }
            let ledgerProxyComp = pEvents.reduce(0.0) { $0 + $1.completion }
            let ledgerProxySpend = pEvents.reduce(0.0) { $0 + ($1.spend ?? 0) }
            let ledgerProxyHasBilled = pEvents.contains { $0.spend != nil }
            let ledgerProxyReqs = Double(pEvents.count)
            let ledgerLocalTok = lEvents.reduce(0.0) { $0 + $1.total }

            let dayProxyTok = max(histRec?.tokens ?? 0, ledgerProxyTok)
            let dayProxyComp = max(histRec?.completion ?? 0, ledgerProxyComp)
            let dayProxySpend = max(histRec?.spend ?? 0, ledgerProxySpend)
            let dayProxyReqs = max(histRec?.requests ?? 0, ledgerProxyReqs)
            let dayLocalTok = includeLocal ? max(histRec?.localTokens ?? 0, ledgerLocalTok) : 0
            let dayTotalTok = dayProxyTok + dayLocalTok

            var dayCostSources: Set<CostSource> = []
            var dayHasBilled = ledgerProxyHasBilled || dayProxySpend > 0
            var attributedProxyTok = 0.0
            var attributedProxySpend = 0.0
            var attributedModelProxyTok = 0.0
            var attributedModelSpend = 0.0
            var attributedModelLocalTok = 0.0
            var attributedLocalTok = 0.0

            // Legacy rollups combine channels and can survive downward corrections.
            // Never prorate conflicting rows or discard verified ledger observations.
            let legacyApps = histRec?.bySource ?? [:]
            let legacyModels = histRec?.models ?? []
            let appLocal = legacyApps.filter { Self.knownLocalSources.contains($0.key) && $0.value.s == 0 }
            let localAppTokens = appLocal.values.reduce(0.0) { $0 + $1.t }
            let localModelTokens = legacyModels.filter { $0.spend <= 0 }.reduce(0.0) { $0 + $1.tokens }
            let appProxyTokens = legacyApps.values.reduce(0.0) { $0 + $1.t } - localAppTokens
            let modelProxyTokens = legacyModels.reduce(0.0) { $0 + $1.tokens } - localModelTokens
            let validApps = legacyApps.values.reduce(0.0) { $0 + $1.s } <= dayProxySpend + 1e-9
                && appProxyTokens <= dayProxyTok + 1e-6
            let modelSpend = legacyModels.reduce(0.0) { $0 + $1.spend }
            let conflictingMix = modelProxyTokens > dayProxyTok + 1e-6
            // A fully reconciled dollar split can survive a legacy token discrepancy,
            // but its mixed token counts must never drive a savings comparison.
            let validModels = modelSpend <= dayProxySpend + 1e-9
                && (!conflictingMix || abs(modelSpend - dayProxySpend) < 1e-9)

            if !pEvents.isEmpty {
                for ev in pEvents {
                    let cs = ev.costSource
                    let hasB = ev.spend != nil
                    let sp = ev.spend ?? 0
                    attributedProxyTok += ev.total
                    attributedProxySpend += sp
                    attributedModelProxyTok += ev.total
                    attributedModelSpend += sp
                    dayCostSources.insert(cs)
                    addBucket(&appMap, name: ev.source, tokens: ev.total, spend: sp, hasBilled: hasB, cs: cs, route: "proxy")
                    addBucket(&modelMap, name: ev.model, tokens: ev.total, spend: sp, hasBilled: hasB, cs: cs)
                }
            } else if let histRec {
                if validApps, let by = histRec.bySource {
                    for (srcName, st) in by where srcName != "Other" {
                        let isLocalName = Self.knownLocalSources.contains(srcName) && st.s == 0
                        if isLocalName { continue }
                        let cs = legacySourceCostSource(srcName, spend: st.s, subSources: subSources)
                        let hasB = st.s > 0
                        attributedProxyTok += st.t
                        attributedProxySpend += st.s
                        dayCostSources.insert(cs)
                        addBucket(&appMap, name: srcName, tokens: st.t, spend: st.s, hasBilled: hasB, cs: cs, route: "unknown")
                    }
                }
                for m in histRec.models where validModels && m.spend > 0 {
                    attributedModelProxyTok += m.tokens
                    attributedModelSpend += m.spend
                    addBucket(&modelMap, name: m.name, tokens: m.tokens, spend: m.spend, hasBilled: true, cs: conflictingMix ? .mixed : .billed)
                    dayCostSources.insert(.billed)
                }
            }

            if includeLocal {
                if !lEvents.isEmpty {
                    for ev in lEvents {
                        let cs = effectiveCostSource(for: ev, subSources: subSources)
                        dayCostSources.insert(cs)
                        attributedLocalTok += ev.total
                        attributedModelLocalTok += ev.total
                        addBucket(&appMap, name: ev.source, tokens: ev.total, spend: 0, hasBilled: false, cs: cs, route: cs.rawValue)
                        addBucket(&modelMap, name: ev.model, tokens: ev.total, spend: 0, hasBilled: false, cs: cs)
                    }
                } else if let histRec {
                    if localAppTokens <= dayLocalTok + 1e-6, let by = histRec.bySource {
                        for (srcName, st) in by where Self.knownLocalSources.contains(srcName) && st.s == 0 {
                            let cs = legacySourceCostSource(srcName, spend: 0, subSources: subSources)
                            dayCostSources.insert(cs)
                            attributedLocalTok += st.t
                            addBucket(&appMap, name: srcName, tokens: st.t, spend: 0, hasBilled: false, cs: cs, route: cs.rawValue)
                        }
                    }
                    for m in histRec.models where m.spend <= 0 && localModelTokens <= dayTotalTok - attributedModelProxyTok + 1e-6 {
                        let cs: CostSource = dayLocalTok > 0 ? .local : .unknown
                        dayCostSources.insert(cs)
                        attributedModelLocalTok += m.tokens
                        addBucket(&modelMap, name: m.name, tokens: m.tokens, spend: 0, hasBilled: false, cs: cs)
                    }
                }
            }

            // Explicit residuals: whatever the day's authoritative totals carry beyond
            // attributed rows stays visible per dimension (app spans proxy+local, model
            // spans both too) so app/model drills reconcile with the day totals instead
            // of silently vanishing. No false billed zeros: .billed only for a real
            // unattributed spend remainder.
            let dayUnmatchedSpend = max(0.0, dayProxySpend - attributedProxySpend)
            let dayUnmatchedProxyTok = max(0.0, dayProxyTok - attributedProxyTok)
            let dayUnmatchedLocalTok = max(0.0, dayLocalTok - attributedLocalTok)
            let dayUnmatchedModelSpend = max(0.0, dayProxySpend - attributedModelSpend)
            let dayUnmatchedModelTok = max(0.0, dayTotalTok - attributedModelProxyTok - attributedModelLocalTok)
            let dayUnmatchedModelLocalTok = min(dayUnmatchedModelTok, max(0.0, dayLocalTok - attributedModelLocalTok))
            let dayUnmatchedModelProxyTok = dayUnmatchedModelTok - dayUnmatchedModelLocalTok
            // A nonzero residual only arises when the day's authoritative record
            // (history) holds totals the attributed rows cannot cover, so the residual
            // thresholds themselves are the attribution-context gate.
            let hasBilledResidual = dayUnmatchedSpend > 1e-12 || dayUnmatchedModelSpend > 1e-12
            if hasBilledResidual || dayUnmatchedProxyTok > 1e-6 || dayUnmatchedLocalTok > 1e-6 || dayUnmatchedModelTok > 1e-6 {
                if hasBilledResidual { dayHasBilled = true }
                if dayUnmatchedSpend > 1e-12 || dayUnmatchedProxyTok > 1e-6 || dayUnmatchedLocalTok > 1e-6 {
                    var appCS: Set<CostSource> = []
                    if dayUnmatchedSpend > 1e-12 { appCS.insert(.billed) }
                    else if dayUnmatchedProxyTok > 1e-6 { appCS.insert(.unknown) }
                    if dayUnmatchedLocalTok > 1e-6 && dayLocalTok > 0 { appCS.insert(.local) }
                    if appCS.isEmpty { appCS.insert(.unknown) }
                    dayCostSources.insert(CostSource.combine(appCS))
                    addBucket(&appMap, name: "other", tokens: dayUnmatchedProxyTok + dayUnmatchedLocalTok,
                              spend: dayUnmatchedSpend, hasBilled: dayUnmatchedSpend > 1e-12, cs: CostSource.combine(appCS))
                }
                if dayUnmatchedModelTok > 1e-6 || dayUnmatchedModelSpend > 1e-12 {
                    var modelCS: Set<CostSource> = []
                    if dayUnmatchedModelSpend > 1e-12 { modelCS.insert(.billed) }
                    else if dayUnmatchedModelProxyTok > 1e-6 { modelCS.insert(.unknown) }
                    if dayUnmatchedModelLocalTok > 1e-6 && dayLocalTok > 0 { modelCS.insert(.local) }
                    if modelCS.isEmpty { modelCS.insert(.unknown) }
                    dayCostSources.insert(CostSource.combine(modelCS))
                    addBucket(&modelMap, name: "other", tokens: dayUnmatchedModelTok,
                              spend: dayUnmatchedModelSpend, hasBilled: dayUnmatchedModelSpend > 1e-12, cs: CostSource.combine(modelCS))
                }
            }

            if dayHasBilled { rangeHasBilled = true }
            rangeSources.formUnion(dayCostSources)
            totalTokens += dayTotalTok
            totalProxyTokens += dayProxyTok
            totalLocalTokens += dayLocalTok
            totalCompletion += dayProxyComp
            totalSpend += dayProxySpend
            totalRequests += dayProxyReqs
            totalUnmatchedSpend += dayUnmatchedSpend

            dailyRows.append(ReconciledDayRow(
                date: key, tokens: dayTotalTok, proxyTokens: dayProxyTok, localTokens: dayLocalTok,
                completion: dayProxyComp, spend: dayProxySpend, requests: dayProxyReqs,
                unmatchedSpend: dayUnmatchedSpend, hasBilled: dayHasBilled,
                costSource: CostSource.combine(dayCostSources)
            ))

            guard let next = cal.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
        }

        let sortedApps = appMap.values.sorted { a, b in
            if a.name == "other" && b.name != "other" { return false }
            if b.name == "other" && a.name != "other" { return true }
            if a.tokens != b.tokens { return a.tokens > b.tokens }
            return a.spend > b.spend
        }
        let sortedModels = modelMap.values.sorted { a, b in
            if a.tokens != b.tokens { return a.tokens > b.tokens }
            return a.spend > b.spend
        }

        return ReconciledRange(
            tokens: totalTokens, proxyTokens: totalProxyTokens, localTokens: totalLocalTokens,
            completion: totalCompletion, spend: totalSpend, requests: totalRequests,
            unmatchedSpend: totalUnmatchedSpend, hasBilled: rangeHasBilled,
            costSource: CostSource.combine(rangeSources),
            daily: dailyRows, apps: sortedApps, models: sortedModels
        )
    }

    private func mergedRecentReqs(ledgerEvents: [LedgerEvent], liveReqs: [Req]) -> [Req] {
        var byId: [String: Req] = [:]
        // sourceRequestId -> id of the owning row; the proxy snapshot supersedes its
        // local mirror here exactly like the ledger's cross-channel supersession, so
        // a request seen both live and in the ledger (or via both collectors) is
        // never counted twice in the drill-down totals.
        var bySourceRequest: [String: String] = [:]
        var anon: [Req] = []
        func register(_ r: Req) {
            byId[r.id] = r
            if let sid = r.sourceRequestId, !sid.isEmpty, bySourceRequest[sid] == nil {
                bySourceRequest[sid] = r.id
            }
        }
        for ev in ledgerEvents {
            let r = Req(start: ev.start, end: ev.end, genStart: ev.genStart,
                        prompt: ev.prompt, completion: ev.completion, cached: ev.cached,
                        spend: ev.spend ?? 0, source: ev.source, model: ev.model,
                        id: ev.id, costSource: ev.costSource, spendKnown: ev.spend != nil,
                        gateway: ev.gateway, sourceRequestId: ev.sourceRequestId)
            register(r)
        }
        for r in liveReqs {
            if r.id.isEmpty {
                anon.append(r)
                continue
            }
            if let existing = byId[r.id] {
                if r.end > existing.end || r.total > existing.total || abs(r.spend - existing.spend) > 1e-12 {
                    register(r)
                }
                continue
            }
            let sid = r.sourceRequestId ?? ""
            if !sid.isEmpty, let owner = bySourceRequest[sid], let owned = byId[owner] {
                if r.gateway == "local" {
                    continue
                }
                if owned.gateway == "local" {
                    byId[owner] = nil
                    byId[r.id] = r
                    bySourceRequest[sid] = r.id
                    continue
                }
            }
            register(r)
        }
        return (Array(byId.values) + anon).sorted { $0.end > $1.end }
    }

    /// Enriches period rollups in place with coverage measured from the observed
    /// request sample (matched recent + live requests). Nothing is extrapolated over
    /// history the sample does not carry: `coveragePct` is the share of observed
    /// tokens holding a verified bill, `unattributedTokens` the remainder, and
    /// `directEstimate` prices only the observed tokens whose model resolves a rate
    /// (measured per-model token mix against configuredModelRates), so a span with no
    /// observed sample gains no measurement or estimate at all.
    private func enrichPeriodMeasurements(_ periods: inout [[String: Any]], matchedReqs: [Req], now: Date) {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let customRates = DashboardServer.configuredModelRates()
        let spans = HistoryStore.Span.cycleOrder + [.all]
        for idx in periods.indices {
            guard let raw = periods[idx]["label"] as? String,
                  let span = spans.first(where: { $0.rawValue == raw }) else { continue }
            let bounds = spanBounds(span, now: now)
            let endExclusive = cal.date(byAdding: .day, value: 1, to: bounds.end) ?? bounds.end.addingTimeInterval(86400)
            var observed = 0.0, billed = 0.0
            var mix: [String: (prompt: Double, completion: Double, cached: Double, total: Double)] = [:]
            for r in matchedReqs where r.end >= bounds.first && r.end < endExclusive {
                observed += r.total
                if r.spendKnown || r.spend > 0 { billed += r.total }
                let key = r.model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                var acc = mix[key] ?? (0, 0, 0, 0)
                acc.prompt += r.prompt
                acc.completion += r.completion
                acc.cached += r.cached
                acc.total += r.total
                mix[key] = acc
            }
            guard observed > 0 else { continue }
            var estimatedTokens = 0.0
            var directEstimate = 0.0
            for (model, m) in mix where m.total > 0 {
                let outRatio = max(0.0, min(1.0, m.completion / m.total))
                let cacheHit = m.prompt > 0 ? max(0.0, min(1.0, m.cached / m.prompt)) : 0.0
                if let priced = DashboardServer.estimateDirectPriceDetailed(
                    model: model, tokens: m.total, outputRatio: outRatio, cacheHit: cacheHit,
                    customRates: customRates) {
                    directEstimate += priced.estimate
                    estimatedTokens += m.total
                }
            }
            periods[idx]["coveragePct"] = billed / observed * 100
            periods[idx]["unattributedTokens"] = max(0.0, observed - billed)
            periods[idx]["estimatedTokens"] = estimatedTokens
            periods[idx]["observedTokens"] = observed
            periods[idx]["estimateCoveragePct"] = estimatedTokens / observed * 100
            if estimatedTokens > 0 { periods[idx]["directEstimate"] = directEstimate }
        }
    }

    /// On-demand drill-down payload for clicking any tracked harness/app, model, gateway/endpoint, or savings breakdown.
    func dashboardDetailJSON(kind: String, name: String) -> String {
        let window = windowSpan()
        let rates = liveRates(window: window)
        let openApps = openAppsSnapshot(window: window, rates: rates)
        let subSources = subscriptionCoveredSources()
        if kind == "savings" {
            let span = (HistoryStore.Span.cycleOrder + [.all]).first { $0.rawValue == name } ?? .week
            let rng = dashboardRangeStats(span)
            let payload: [String: Any] = [
                "kind": "savings",
                "name": "Direct vs Proxy Savings (" + span.rawValue + ")",
                "spend": rng["spend"] ?? 0,
                "coveredSpend": rng["coveredSpend"] ?? 0,
                "unpricedSpend": rng["unpricedSpend"] ?? 0,
                "unmatchedSpend": rng["unmatchedSpend"] ?? 0,
                "coveragePct": rng["coveragePct"] ?? 0,
                "directListPrice": rng["directListPrice"] ?? 0,
                "savings": rng["savings"] ?? 0,
                "savingsPct": rng["savingsPct"] ?? 0,
                "pricingAssumptions": rng["pricingAssumptions"] ?? [:],
                "models": rng["models"] ?? []
            ]
            guard JSONSerialization.isValidJSONObject(payload),
                  let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
                  let text = String(data: data, encoding: .utf8) else { return "{}" }
            return text
        }
        let isGateway = (kind == "gateway")
        let isModel = (kind == "model")
        let drillName: String = {
            guard Privacy.enabled else { return name }
            if isGateway { return Privacy.realValue(for: .gateway, label: name) ?? name }
            if isModel { return Privacy.realValue(for: .model, label: name) ?? name }
            return Privacy.realValue(for: .app, label: name) ?? name
        }()
        let isPrimaryGw = isGateway && isPrimaryGatewayName(drillName)
        let gwFilter: String = isPrimaryGw ? "primary" : drillName

        // A drill must show exactly the rows it was opened from. The only aliases
        // allowed to aggregate are the openApps specs: their `linked` lanes
        // deliberately share one dashboard row, and that aggregate drill surfaces
        // kind=linked so consumers can tell it from a single exact source row.
        let drillLower = drillName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let linkedLanes: Set<String>? = (isGateway || isModel) ? nil : Self.openAppSpecs
            .first(where: { $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == drillLower })
            .map { spec in Set((spec.linked + [spec.name]).map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }) }
        let matchesApp: (String) -> Bool = { src in
            let s = src.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if let lanes = linkedLanes { return lanes.contains(s) }
            return !drillLower.isEmpty && s == drillLower
        }
        let matchesModel: (String) -> Bool = { $0 == drillName }

        let scopeKey: String? = (Config.ProxyScope.stored == .mine) ? LiteLLMSource.activeScopeKey : nil
        let matchedReqs: [Req]
        if isGateway {
            if isPrimaryGw {
                let led = ledger.recentEvents(gateway: "primary", scopeKey: scopeKey, includeLocal: false, limit: 250)
                matchedReqs = mergedRecentReqs(ledgerEvents: led, liveReqs: Array(litellm.reqs.values))
            } else {
                // Strict gateway isolation: secondary gateways ONLY see events tagged with their own gateway name.
                let led = ledger.recentEvents(gateway: gwFilter, scopeKey: nil, includeLocal: false, limit: 250)
                matchedReqs = mergedRecentReqs(ledgerEvents: led, liveReqs: [])
            }
        } else if isModel {
            let led = ledger.recentEvents(gateway: "primary", scopeKey: scopeKey, includeLocal: true, modelMatch: matchesModel, limit: 250)
            let liveAll = (Array(litellm.reqs.values) + antigravity.reqs + localAgents.reqs).filter { matchesModel($0.model) }
            matchedReqs = mergedRecentReqs(ledgerEvents: led, liveReqs: liveAll)
        } else {
            let led = ledger.recentEvents(gateway: "primary", scopeKey: scopeKey, includeLocal: true, sourceMatch: matchesApp, limit: 250)
            let liveAll = (Array(litellm.reqs.values) + antigravity.reqs + localAgents.reqs).filter { matchesApp($0.source) }
            matchedReqs = mergedRecentReqs(ledgerEvents: led, liveReqs: liveAll)
        }

        func reqCostSource(_ r: Req) -> CostSource {
            if r.costSource == .local && subSources.contains(r.source) { return .subscription }
            if r.costSource != .unknown { return r.costSource }
            if r.spendKnown || r.spend > 0 { return .billed }
            if Self.knownLocalSources.contains(r.source) { return subSources.contains(r.source) ? .subscription : .local }
            return .unknown
        }

        // Model & app breakdown + latency/cache metrics from recent requests
        var byModel: [String: (tokens: Double, prompt: Double, completion: Double, cached: Double, spend: Double, hasBilled: Bool, cs: Set<CostSource>, count: Int, ttftSum: Double, ttftCount: Int)] = [:]
        var byApp: [String: (tokens: Double, prompt: Double, completion: Double, cached: Double, spend: Double, hasBilled: Bool, cs: Set<CostSource>, count: Int)] = [:]
        var ttftSum = 0.0, ttftCount = 0
        var totalPrompt = 0.0, totalCached = 0.0, totalCompletion = 0.0
        var overallSources: Set<CostSource> = []
        var overallBilledSpend = 0.0
        var overallHasBilled = false

        for r in matchedReqs {
            let cs = reqCostSource(r)
            let hasB = r.spendKnown || r.spend > 0
            overallSources.insert(cs)
            if hasB { overallHasBilled = true; overallBilledSpend += r.spend }

            var m = byModel[r.model] ?? (0, 0, 0, 0, 0, false, [], 0, 0, 0)
            m.tokens += r.total; m.prompt += r.prompt; m.completion += r.completion; m.cached += r.cached
            m.spend += r.spend; if hasB { m.hasBilled = true }; m.cs.insert(cs); m.count += 1
            let ttft = r.genStart.timeIntervalSince(r.start)
            if ttft > 0 && ttft < 120 {
                ttftSum += ttft; ttftCount += 1
                m.ttftSum += ttft; m.ttftCount += 1
            }
            byModel[r.model] = m

            var a = byApp[r.source] ?? (0, 0, 0, 0, 0, false, [], 0)
            a.tokens += r.total; a.prompt += r.prompt; a.completion += r.completion; a.cached += r.cached
            a.spend += r.spend; if hasB { a.hasBilled = true }; a.cs.insert(cs); a.count += 1
            byApp[r.source] = a

            totalPrompt += r.prompt; totalCached += r.cached; totalCompletion += r.completion
        }

        let modelsArr: [[String: Any]] = byModel
            .sorted { $0.value.tokens > $1.value.tokens }
            .prefix(10)
            .map { k, v in
                var d: [String: Any] = [
                    "name": Privacy.label(.model, k),
                    "tokens": v.tokens,
                    "prompt": v.prompt,
                    "completion": v.completion,
                    "cached": v.cached,
                    "cachePct": v.prompt > 0 ? (v.cached / v.prompt * 100) : 0,
                    "avgTtftSec": v.ttftCount > 0 ? (v.ttftSum / Double(v.ttftCount)) : 0,
                    "spend": v.spend,
                    "costSource": CostSource.combine(v.cs).rawValue,
                    "requests": v.count
                ]
                if v.hasBilled { d["billedSpend"] = v.spend }
                return d
            }

        let totalAppTokensForModel = byApp.values.reduce(0.0) { $0 + $1.tokens }
        let appsArr: [[String: Any]] = byApp
            .sorted { $0.value.tokens > $1.value.tokens }
            .prefix(12)
            .map { k, v in
                var d: [String: Any] = [
                    "name": Privacy.label(.app, k),
                    "tokens": v.tokens,
                    "spend": v.spend,
                    "costSource": CostSource.combine(v.cs).rawValue,
                    "requests": v.count,
                    "sharePct": totalAppTokensForModel > 0 ? (v.tokens / totalAppTokensForModel * 100) : 0
                ]
                if v.hasBilled { d["billedSpend"] = v.spend }
                return d
            }

        let recentArr: [[String: Any]] = matchedReqs.prefix(25).map { r in
            let dur = max(0, r.end.timeIntervalSince(r.start))
            let ttft = max(0, r.genStart.timeIntervalSince(r.start))
            let cs = reqCostSource(r)
            let hasB = r.spendKnown || r.spend > 0
            var d: [String: Any] = [
                "ts": r.end.timeIntervalSince1970,
                "source": Privacy.label(.app, r.source),
                "model": Privacy.label(.model, r.model),
                "tokens": r.total,
                "prompt": r.prompt,
                "completion": r.completion,
                "cached": r.cached,
                "cachePct": r.prompt > 0 ? (r.cached / r.prompt * 100) : 0,
                "spend": r.spend,
                "costSource": cs.rawValue,
                "durSec": dur,
                "ttftSec": ttft
            ]
            if hasB { d["billedSpend"] = r.spend }
            return d
        }

        // 14-day daily trend (reconciled)
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let now = Date()
        let today = cal.startOfDay(for: now)
        let trendStart = cal.date(byAdding: .day, value: -13, to: today) ?? today
        var daily: [[String: Any]] = []
        if isGateway {
            let rec14 = reconcileRange(first: trendStart, end: today, gateway: gwFilter, includeLocal: false)
            for row in rec14.daily {
                var d: [String: Any] = [
                    "date": row.date, "tokens": row.proxyTokens, "spend": row.spend,
                    "costSource": row.costSource.rawValue
                ]
                if row.hasBilled { d["billedSpend"] = row.spend }
                daily.append(d)
            }
        } else {
            for offset in stride(from: 13, through: 0, by: -1) {
                guard let dayDate = cal.date(byAdding: .day, value: -offset, to: today) else { continue }
                let dayKey = HistoryStore.dayKey.string(from: dayDate)
                let recDay = reconcileRange(first: dayDate, end: dayDate, gateway: "primary", includeLocal: true)
                let hits = isModel
                    ? recDay.models.filter { matchesModel($0.name) }
                    : recDay.apps.filter { matchesApp($0.name) }
                let tok = hits.reduce(0.0) { $0 + $1.tokens }
                let sp = hits.reduce(0.0) { $0 + $1.spend }
                let hasB = hits.contains { $0.hasBilled }
                let cs = CostSource.combine(hits.reduce(into: Set<CostSource>()) { $0.formUnion($1.costSources) })
                var d: [String: Any] = [
                    "date": dayKey, "tokens": tok, "spend": sp, "costSource": cs.rawValue
                ]
                if hasB { d["billedSpend"] = sp }
                daily.append(d)
            }
        }

        // Period rollups (reconciled)
        var periods: [[String: Any]] = []
        var periodSources: Set<CostSource> = []
        for span in [HistoryStore.Span.day, .week, .month, .all] {
            let bounds = spanBounds(span, now: now)
            if isGateway {
                let rec = reconcileRange(first: bounds.first, end: bounds.end, gateway: gwFilter, includeLocal: false)
                periodSources.insert(rec.costSource)
                var p: [String: Any] = [
                    "label": span.rawValue,
                    "tokens": rec.proxyTokens,
                    "spend": rec.spend,
                    "costSource": rec.costSource.rawValue,
                    "sharePct": isPrimaryGw ? 100.0 : (rec.proxyTokens > 0 ? 100.0 : 0.0)
                ]
                if rec.hasBilled { p["billedSpend"] = rec.spend }
                periods.append(p)
            } else {
                let rec = reconcileRange(first: bounds.first, end: bounds.end, gateway: "primary", includeLocal: true)
                let hits = isModel
                    ? rec.models.filter { matchesModel($0.name) }
                    : rec.apps.filter { matchesApp($0.name) }
                let hTok = hits.reduce(0.0) { $0 + $1.tokens }
                let hSpend = hits.reduce(0.0) { $0 + $1.spend }
                let hasB = hits.contains { $0.hasBilled }
                let cs = CostSource.combine(hits.reduce(into: Set<CostSource>()) { $0.formUnion($1.costSources) })
                if hTok > 0 || hasB { periodSources.insert(cs) }
                var p: [String: Any] = [
                    "label": span.rawValue,
                    "tokens": hTok,
                    "spend": hSpend,
                    "costSource": cs.rawValue,
                    "sharePct": rec.tokens > 0 ? (hTok / rec.tokens * 100) : 0
                ]
                if hasB { p["billedSpend"] = hSpend }
                periods.append(p)
            }
        }

        enrichPeriodMeasurements(&periods, matchedReqs: matchedReqs, now: now)
        let topCostSource = CostSource.combine(!overallSources.isEmpty ? overallSources : periodSources)
        let labelKind: Privacy.Kind = isGateway ? .gateway : (isModel ? .model : .app)
        // openApps aggregates span their linked lanes; explicit kind tells the drawer
        // apart from a single-source drill without changing the app-like rendering.
        let payloadKind = linkedLanes != nil ? "linked" : kind
        var payload: [String: Any] = [
            "kind": payloadKind,
            "name": Privacy.label(labelKind, drillName),
            "costSource": topCostSource.rawValue,
            "avgTtftSec": ttftCount > 0 ? (ttftSum / Double(ttftCount)) : 0,
            "cacheHitPct": totalPrompt > 0 ? (totalCached / totalPrompt * 100) : 0,
            "recentRequestCount": matchedReqs.count,
            "models": modelsArr,
            "recent": recentArr,
            "daily": daily,
            "periods": periods
        ]
        if overallHasBilled { payload["billedSpend"] = overallBilledSpend }
        if isModel {
            payload["apps"] = appsArr
        }

        if isGateway {
            if isPrimaryGw {
                payload["endpoint"] = Privacy.redact(Self.redactSecrets(Config.baseURL))
                payload["statusText"] = Privacy.redact(proxyStatus(window))
                payload["offline"] = isOffline(at: window.now)
                payload["lastError"] = Privacy.errorText(Self.redactSecrets(litellm.lastError ?? ""))
                // Gateway live burn is proxy-only: liveRates() also folds direct/local
                // collectors into its totals, which would overstate routed RPM/TPM.
                let proxyLive = window.hasRecentLogs
                    ? litellm.totalsLive(from: window.end.addingTimeInterval(-window.span), to: window.end).all
                    : Totals()
                payload["liveRPM"] = proxyLive.requests / window.span * 60
                payload["liveTPM"] = proxyLive.tokens / window.span * 60
                if let ls = litellm.lastSuccess {
                    payload["lastSuccessAgoSec"] = max(0, Date().timeIntervalSince(ls))
                }
                if let kb = litellm.keyInfo, kb.hasDisplayableQuota {
                    var kd: [String: Any] = ["spend": kb.spend]
                    if let m = kb.maxBudget { kd["maxBudget"] = m }
                    if let d = kb.budgetDuration { kd["duration"] = d }
                    if let r = kb.budgetResetAt { kd["resetAtEpoch"] = r.timeIntervalSince1970 }
                    if let rpm = kb.rpmLimit { kd["rpmLimit"] = rpm }
                    if let tpm = kb.tpmLimit { kd["tpmLimit"] = tpm }
                    if let tid = kb.teamId { kd["teamId"] = Privacy.label(.team, tid) }
                    if let ts = kb.teamSpend { kd["teamSpend"] = ts }
                    if let tm = kb.teamMaxBudget { kd["teamMaxBudget"] = tm }
                    if let tr = kb.teamRpmLimit { kd["teamRpmLimit"] = tr }
                    if let tt = kb.teamTpmLimit { kd["teamTpmLimit"] = tt }
                    if !kb.modelMaxBudget.isEmpty {
                        kd["modelMaxBudget"] = Dictionary(uniqueKeysWithValues: kb.modelMaxBudget.map { (Privacy.label(.model, $0.key), $0.value) })
                    }
                    if !kb.modelSpend.isEmpty {
                        kd["modelSpend"] = Dictionary(uniqueKeysWithValues: kb.modelSpend.map { (Privacy.label(.model, $0.key), $0.value) })
                    }
                    payload["keyBudget"] = kd
                }
                // Routed harnesses are the proxy sources actually observed in this
                // drill-down's matched sample — not every open app whose tracking mode
                // merely implies nonlocal usage.
                let routedSourceLabels = Set(matchedReqs.map { Privacy.label(.app, $0.source) })
                payload["routedApps"] = openApps.filter { entry in
                    guard (entry["trackingMode"] as? String ?? "proxy") != "local" else { return false }
                    let linkedLabels = (entry["linked"] as? [String]) ?? [entry["name"] as? String ?? ""]
                    return linkedLabels.contains { routedSourceLabels.contains($0) }
                }.map {
                    ["name": $0["name"] ?? "", "streaming": $0["streaming"] ?? false, "tokPerSec": $0["tokPerSec"] ?? 0, "todayTokens": $0["todayTokens"] ?? 0]
                }
            } else {
                // Isolated secondary gateway detail: NEVER leak primary gateway telemetry, URL, errors, or routedApps.
                let snap = insights.gatewaySnapshots[drillName]
                let configuredURL = snap?.url ?? insights.options?.gateways?.first(where: { $0.name.lowercased() == drillName.lowercased() })?.url ?? ""
                let gwStatus = snap?.status ?? insights.gateways[drillName] ?? "Unavailable"
                payload["endpoint"] = Privacy.redact(Self.redactSecrets(configuredURL))
                payload["statusText"] = gwStatus.hasPrefix("Unavailable") ? Privacy.errorText(gwStatus) : Privacy.redact(gwStatus)
                payload["offline"] = !(snap?.ok ?? (!gwStatus.hasPrefix("Unavailable") && !gwStatus.isEmpty))
                payload["lastError"] = gwStatus.hasPrefix("Unavailable") ? Privacy.errorText(gwStatus) : ""
                payload["liveRPM"] = 0.0
                payload["liveTPM"] = 0.0
                if let snap, let sp = snap.spend {
                    var kd: [String: Any] = ["spend": sp]
                    if let mb = snap.maxBudget { kd["maxBudget"] = mb }
                    payload["keyBudget"] = kd
                }
                payload["routedApps"] = []
            }
        } else if !isModel {
            if let liveApp = openApps.first(where: { entry in
                let labelName = entry["name"] as? String ?? ""
                let real = Privacy.enabled ? (Privacy.realValue(for: .app, label: labelName) ?? labelName) : labelName
                return real.lowercased() == drillName.lowercased()
            }) {
                payload["live"] = liveApp
            }
            if let proj = insights.options?.projects?[drillName] {
                payload["project"] = Privacy.label(.project, proj)
            }
        }
        payload["analytics"] = detailAnalytics(kind: kind, name: drillName, matchedReqs: matchedReqs,
                                               isGateway: isGateway, now: now)

        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }

    /// One period's rollup: range totals, per-app share, per-model direct-vs-actual
    /// pricing, and a zero-filled chronological daily series for charting. `.all`
    /// spans every stored day, anchored at the earliest known day and tolerant of
    /// future-dated buckets (same convention as `chart(.all)`).
    func dashboardRangeStats(_ span: HistoryStore.Span, now: Date = Date()) -> [String: Any] {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let today = cal.startOfDay(for: now)
        let bounds = spanBounds(span, now: now)
        let first = bounds.first
        let end = bounds.end
        let endExclusive = cal.date(byAdding: .day, value: 1, to: end) ?? end.addingTimeInterval(86400)

        let recRange = reconcileRange(first: first, end: end, gateway: "primary", includeLocal: true)
        let tokens = recRange.tokens
        let proxyTokens = recRange.proxyTokens
        let localTokens = recRange.localTokens
        let completion = recRange.completion
        let spend = recRange.spend
        let requests = recRange.requests
        let unmatchedSpend = recRange.unmatchedSpend

        var daily: [[String: Any]] = []
        for row in recRange.daily {
            var entry: [String: Any] = [:]
            entry["date"] = row.date
            entry["tokens"] = row.tokens
            entry["proxyTokens"] = row.proxyTokens
            entry["localTokens"] = row.localTokens
            entry["spend"] = row.spend
            entry["requests"] = row.requests
            entry["unmatchedSpend"] = row.unmatchedSpend
            entry["costSource"] = row.costSource.rawValue
            if row.hasBilled { entry["billedSpend"] = row.spend }
            daily.append(entry)
        }

        let proxyReqs = Array(litellm.reqs.values)
        let localReqs = antigravity.reqs + localAgents.reqs

        // For 1 Day, preserve the UTC daily contract (`daily` keeps 1 UTC day entry) and
        // expose 24 UTC hourly buckets (00:00..23:00Z) from observed requests (ledger + live),
        // plus an explicit unallocated residual — never fabricating hourly spend.
        var hourly: [[String: Any]]? = nil
        var hourlyUnallocated: [String: Any]? = nil
        if span == .day {
            let dayStr = HistoryStore.dayKey.string(from: today)
            let scopeKey: String? = (Config.ProxyScope.stored == .mine) ? LiteLLMSource.activeScopeKey : nil
            let dayEvents = ledger.events(from: dayStr, to: dayStr, gateway: "primary", scopeKey: scopeKey, includeLocal: true)
            let mergedToday = mergedRecentReqs(ledgerEvents: dayEvents, liveReqs: proxyReqs + localReqs)
            var buckets: [[String: Any]] = []
            var allocProxyTok = 0.0, allocLocalTok = 0.0, allocSpend = 0.0, allocReqs = 0.0
            for hour in 0..<24 {
                let hStart = today.addingTimeInterval(Double(hour) * 3600)
                let hEnd = hStart.addingTimeInterval(3600)
                var pTok = 0.0, lTok = 0.0, sp = 0.0, rq = 0.0
                for r in mergedToday where r.end >= hStart && r.end < hEnd {
                    if r.gateway == "local" || (r.costSource == .local && r.spend == 0) {
                        lTok += r.total; rq += 1
                    } else {
                        pTok += r.total; sp += r.spend; rq += 1
                    }
                }
                allocProxyTok += pTok
                allocLocalTok += lTok
                allocSpend += sp
                allocReqs += rq
                var entry: [String: Any] = [:]
                entry["date"] = String(format: "%02d:00", hour)
                entry["hour"] = hour
                entry["tokens"] = pTok + lTok
                entry["proxyTokens"] = pTok
                entry["localTokens"] = lTok
                entry["spend"] = sp
                entry["requests"] = rq
                buckets.append(entry)
            }
            hourly = buckets
            let allocTok = allocProxyTok + allocLocalTok
            var unalloc: [String: Any] = [:]
            unalloc["tokens"] = max(0.0, tokens - allocTok)
            unalloc["proxyTokens"] = max(0.0, proxyTokens - allocProxyTok)
            unalloc["localTokens"] = max(0.0, localTokens - allocLocalTok)
            unalloc["spend"] = max(0.0, spend - allocSpend)
            unalloc["requests"] = max(0.0, requests - allocReqs)
            unalloc["allocatedTokens"] = allocTok
            unalloc["allocatedProxyTokens"] = allocProxyTok
            unalloc["allocatedLocalTokens"] = allocLocalTok
            unalloc["allocatedSpend"] = allocSpend
            unalloc["allocatedRequests"] = allocReqs
            unalloc["timezone"] = "UTC"
            unalloc["day"] = dayStr
            hourlyUnallocated = unalloc
        }

        // Measure per-model token mix (prompt, completion, cached) from requests
        // overlapping this UTC range so estimates use observed mix when available.
        var measuredMix: [String: (prompt: Double, completion: Double, cached: Double, total: Double)] = [:]
        for r in proxyReqs where r.end >= first && r.end < endExclusive {
            let key = r.model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            var acc = measuredMix[key] ?? (0, 0, 0, 0)
            acc.prompt += r.prompt; acc.completion += r.completion; acc.cached += r.cached; acc.total += r.total
            measuredMix[key] = acc
        }
        for r in localReqs where r.end >= first && r.end < endExclusive {
            let key = r.model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            var acc = measuredMix[key] ?? (0, 0, 0, 0)
            acc.prompt += r.prompt; acc.completion += r.completion; acc.cached += r.cached; acc.total += r.total
            measuredMix[key] = acc
        }

        let apps: [[String: Any]] = recRange.apps.map { b in
            var entry: [String: Any] = [
                "name": Privacy.label(.app, b.name),
                "route": b.name == "other" ? "unknown" : (b.routes.count > 1 ? "mixed" : b.routes.first ?? "unknown"),
                "tokens": b.tokens,
                "spend": b.spend,
                "costSource": b.costSource.rawValue,
                "sharePct": tokens > 0 ? b.tokens / tokens * 100 : 0
            ]
            if b.hasBilled { entry["billedSpend"] = b.spend }
            return entry
        }

        let modelList = recRange.models
        let customRates = DashboardServer.configuredModelRates()
        let hasRangeOut = proxyTokens > 0
        let rangeOutRatio = hasRangeOut ? max(0.0, min(1.0, completion / proxyTokens)) : 0.05
        let avgTokPerReq = requests > 0 ? proxyTokens / requests : 0
        let assumedCacheHit = avgTokPerReq >= 20_000 ? 0.85 : 0.50

        var models: [[String: Any]] = []
        var directListPrice = 0.0
        var coveredSpend = 0.0
        var coveredTokens = 0.0
        var allDirectEstimate = 0.0
        var allDirectCoveredTokens = 0.0
        var pricedLocalTokens = 0.0
        var measuredModelsCount = 0
        var pricedModelsCount = 0
        var unpricedModelsCount = 0

        for m in modelList {
            // The reconciliation residual ("other") is surfaced as a row but is not a
            // real model: it stays out of the pricing counters and savings coverage.
            let isResidual = m.name == "other"
            let key = m.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let outRatio: Double
            let cacheHit: Double
            let mixSource: String
            if let obs = measuredMix[key], obs.total > 0 {
                outRatio = max(0.0, min(1.0, obs.completion / obs.total))
                cacheHit = obs.prompt > 0 ? max(0.0, min(1.0, obs.cached / obs.prompt)) : 0.0
                mixSource = "measured"
                if !isResidual { measuredModelsCount += 1 }
            } else {
                outRatio = rangeOutRatio
                cacheHit = assumedCacheHit
                mixSource = hasRangeOut ? "range_output_assumed_cache" : "assumed"
            }

            let detailed = DashboardServer.estimateDirectPriceDetailed(
                model: m.name, tokens: m.tokens,
                outputRatio: outRatio, cacheHit: cacheHit,
                customRates: customRates
            )
            let isPriced = (detailed != nil)
            let estimate = detailed?.estimate ?? 0.0
            let rateSource = detailed?.match.source.rawValue ?? DashboardServer.RateSource.unsupported.rawValue
            // Savings price one token mix against one verified bill. Rows that blend
            // local and proxy traffic (mixed), carry no attributable bill (unknown),
            // or are local-only hold proxy spend for only part of their tokens, so
            // pricing their full mix against the proxy-only bill would overstate savings.
            let savingsEligibleSource: Bool
            switch m.costSource {
            case .mixed, .unknown, .local: savingsEligibleSource = false
            case .billed, .subscription, .estimated: savingsEligibleSource = true
            }
            let includedInSavings = !isResidual && isPriced && m.spend > 0 && savingsEligibleSource
            let modelSavings = includedInSavings ? (estimate - m.spend) : 0.0

            if isPriced {
                if !isResidual {
                    pricedModelsCount += 1
                    allDirectEstimate += estimate
                    allDirectCoveredTokens += m.tokens
                    if m.spend <= 0 {
                        pricedLocalTokens += m.tokens
                    }
                }
            } else if !isResidual {
                unpricedModelsCount += 1
            }
            if includedInSavings {
                directListPrice += estimate
                coveredSpend += m.spend
                coveredTokens += m.tokens
            }

            let sharePct: Double
            if m.tokens > 0, tokens > 0 {
                sharePct = m.tokens / tokens * 100
            } else if m.spend > 0, spend > 0 {
                sharePct = m.spend / spend * 100
            } else {
                sharePct = 0
            }
            var entry: [String: Any] = [:]
            entry["name"] = Privacy.label(.model, m.name)
            if isResidual { entry["isResidual"] = true }
            entry["tokens"] = m.tokens
            entry["spend"] = m.spend
            if m.hasBilled { entry["billedSpend"] = m.spend }
            entry["costSource"] = m.costSource.rawValue
            entry["directEstimate"] = estimate
            entry["savings"] = modelSavings
            entry["sharePct"] = sharePct
            entry["priced"] = isPriced
            entry["rateSource"] = rateSource
            entry["includedInSavings"] = includedInSavings
            entry["outputRatio"] = outRatio
            entry["cacheHit"] = cacheHit
            entry["mixSource"] = mixSource
            models.append(entry)
        }

        // Direct estimate and savings compare the exact same covered proxy-billed spend.
        // Signed premiums (actual > direct => negative savings & savingsPct) are preserved;
        // no retail floor or 99.9% clamp is applied.
        let savings = directListPrice - coveredSpend
        let savingsPct = directListPrice > 0 ? savings / directListPrice * 100 : 0.0
        let unpricedSpend = max(0.0, spend - coveredSpend)
        let coveragePct = spend > 0 ? coveredSpend / spend * 100 : 0.0
        let unpricedLocalTokens = max(0.0, localTokens - pricedLocalTokens)

        let outputRatioSource: String
        if !modelList.isEmpty && measuredModelsCount == modelList.count {
            outputRatioSource = "measured_requests"
        } else if hasRangeOut {
            outputRatioSource = "measured_range"
        } else {
            outputRatioSource = "assumed_default"
        }
        let cacheHitSource: String
        if !modelList.isEmpty && measuredModelsCount == modelList.count {
            cacheHitSource = "measured_requests"
        } else if measuredModelsCount > 0 {
            cacheHitSource = "mixed"
        } else {
            cacheHitSource = "assumed_heuristic"
        }

        let pricingAssumptions: [String: Any] = [
            "defaultOutputRatio": 0.05,
            "rangeOutputRatio": rangeOutRatio,
            "outputRatioSource": outputRatioSource,
            "assumedCacheHit": assumedCacheHit,
            "cacheHitSource": cacheHitSource,
            "measuredModelsCount": measuredModelsCount,
            "pricedModelsCount": pricedModelsCount,
            "unpricedModelsCount": unpricedModelsCount,
            "configuredRatesCount": customRates.count,
            "retailFloorApplied": false,
            "savingsPctClamped": false,
            "excludesUnsupportedLocal": true,
            "excludesUnattributedTokens": true,
            "savingsRequiresVerifiedBill": true,
        ]

        var result: [String: Any] = [
            "tokens": tokens, "proxyTokens": proxyTokens, "localTokens": localTokens,
            "completion": completion, "spend": spend, "requests": requests,
            "unmatchedSpend": unmatchedSpend,
            "costSource": recRange.costSource.rawValue,
            "directListPrice": directListPrice, "allDirectEstimate": allDirectEstimate,
            "allDirectCoveredTokens": allDirectCoveredTokens,
            "unpricedLocalTokens": unpricedLocalTokens,
            "coveredSpend": coveredSpend, "coveredTokens": coveredTokens,
            "unpricedSpend": unpricedSpend,
            "dayCount": max(1, daily.count), "savings": savings,
            "savingsPct": savingsPct,
            "coveragePct": coveragePct,
            "pricingAssumptions": pricingAssumptions,
            "apps": apps, "models": models, "daily": daily,
        ]
        if recRange.hasBilled { result["billedSpend"] = spend }
        if let hourly { result["hourly"] = hourly }
        if let hourlyUnallocated { result["hourlyUnallocated"] = hourlyUnallocated }
        return result
    }
}

// MARK: - v2.4 prototype: Dynamic Island / notch pill

/// Snapshot the island renders. Built from the same PopoverDisplay the popover uses.
struct IslandState: Equatable {
    struct AppRow: Equatable {
        var name: String
        var streaming: Bool
        var detail: String
        var rate: Double = 0
        var samples: [Double] = []
        var running: Bool = true
        var bundleID: String? = nil
    }
    var speed = "⚡︎ 0 tok/s"
    var cost = ""
    var todaySpend = ""
    var app: String? = nil
    var otherAppsCount = 0
    var apps: [AppRow] = []
    var streaming = false
    var sparkline: [Double] = []
}

/// Native macOS window hosting the local TokenBurn dashboard via WKWebView so users
/// get a real app experience without browser tab clutter ("Open in Browser" remains 1 click away).
final class DashboardWindowController: NSObject, NSWindowDelegate, WKNavigationDelegate {
    private var window: NSWindow?
    private var webView: WKWebView?
    var onExportCSV: (() -> Void)?
    /// User closed the window (red X / ⌘W). Programmatic `close()` bypasses the delegate
    /// on purpose: callers that tear the dashboard down already restore the other
    /// surfaces themselves.
    var onClose: (() -> Void)?
    /// User minimized the dashboard (yellow dot / ⌘M): it stopped owning the screen, so
    /// the pill/island return until it is restored.
    var onMinimize: (() -> Void)?
    /// User restored the miniaturized dashboard from the Dock: exclusivity re-engages.
    var onRestore: (() -> Void)?
    var isOpen: Bool { window != nil }
    var isMiniaturized: Bool { window?.isMiniaturized ?? false }
    /// True while the dashboard window is up on screen (not minimized) — it owns the
    /// screen and the pill/island stand down.
    var isOnScreen: Bool { window?.isMiniaturized == false }

    func show(url: URL) {
        let appURL = URL(string: url.absoluteString + (url.query == nil ? "?app=1" : "&app=1")) ?? url
        if let w = window {
            if w.isMiniaturized { w.deminiaturize(nil) }
            if webView?.url != appURL { webView?.load(URLRequest(url: appURL)) }
            TB.activateWindow(w)
            onRestore?()   // visible again: other surfaces must stand down
            return
        }
        let cfg = WKWebViewConfiguration()
        cfg.applicationNameForUserAgent = "TokenBurnNative"
        let wv = WKWebView(frame: NSRect(x: 0, y: 0, width: 1160, height: 780), configuration: cfg)
        wv.navigationDelegate = self
        wv.underPageBackgroundColor = TB.isLiteLLM ? TB.hex(TB.isLight ? 0xf6f8fc : 0x080809) : TB.panel
        wv.autoresizingMask = [.width, .height]
        wv.load(URLRequest(url: appURL))
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1160, height: 780),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable],
                         backing: .buffered, defer: false)
        w.title = "TokenBurn"
        w.appearance = NSAppearance(named: TB.isLight ? .aqua : .darkAqua)
        w.minSize = NSSize(width: 780, height: 540)
        w.center()
        w.setFrameAutosaveName("TokenBurnDashboardWindow")
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.contentView = wv
        self.window = w
        self.webView = wv
        TB.activateWindow(w)
    }

    func updateAppearance() {
        let bg = TB.isLiteLLM ? TB.hex(TB.isLight ? 0xf6f8fc : 0x080809) : TB.panel
        webView?.underPageBackgroundColor = bg
        window?.appearance = NSAppearance(named: TB.isLight ? .aqua : .darkAqua)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if let url = navigationAction.request.url, url.scheme == "tokenburn-export" {
            decisionHandler(.cancel)
            guard navigationAction.navigationType == .linkActivated, let encoded = url.fragment, encoded.count < 1500000,
                  let bytes = Data(base64Encoded: encoded), let ext = url.host, ["json","png"].contains(ext) else { return }
            DispatchQueue.main.async {
                let panel = NSSavePanel()
                panel.nameFieldStringValue = "TokenBurn." + ext
                if panel.runModal() == .OK, let target = panel.url {
                    do { try bytes.write(to:target, options:.atomic) }
                    catch { NSApplication.shared.presentError(error) }
                }
            }
            return
        }
        if navigationAction.request.url?.path == "/api/export.csv" {
            decisionHandler(.cancel)
            DispatchQueue.main.async { [weak self] in self?.onExportCSV?() }
            return
        }
        decisionHandler(.allow)
    }

    func reloadIfOpen() {
        guard window?.isVisible == true else { return }
        webView?.reload()
    }

    func windowWillClose(_ notification: Notification) {
        teardownWebView()
        onClose?()
    }

    func windowDidMiniaturize(_ notification: Notification) {
        onMinimize?()
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        onRestore?()
    }

    /// Reentry: un-miniaturize and focus an open (possibly minimized) dashboard window
    /// instead of spawning a second surface over it.
    func restoreFromDock() {
        guard let w = window else { return }
        if w.isMiniaturized { w.deminiaturize(nil) }
        TB.activateWindow(w)
    }

    func close() {
        guard let w = window else { return }
        w.delegate = nil
        w.orderOut(nil)
        teardownWebView()
    }

    private func teardownWebView() {
        webView?.stopLoading()
        webView?.loadHTMLString("", baseURL: nil)
        window?.contentView = nil
        webView = nil
        window = nil
    }
}

/// Vilya-style single-row frosted capsule: glowing status orb + live tok/s & $/hr +
/// subtle app/model peek, vertical divider, and icon-only quick actions.
final class NotchIslandView: NSView {
    var state = IslandState() { didSet { if state != oldValue { needsDisplay = true } } }
    var expanded = false { didSet { needsDisplay = true } }
    var topInset: CGFloat = 0          // notch height (0 on notch-less displays)
    var notchWidth: CGFloat = 0
    var onClick: (() -> Void)?
    var onPopover: (() -> Void)?
    var onHide: (() -> Void)?
    var onToggleDrawer: (() -> Void)?
    var onDrawerAction: ((String) -> Void)?
    var onHover: ((Bool) -> Void)?

    private var hoveredAction: Int = -1
    private var isHovered = false
    func setHoveredForRender(_ on: Bool) { isHovered = on; needsDisplay = true }
    var pulsePhase: CGFloat = 0 { didSet { needsDisplay = true } }

    static func resolvedIcon(for name: String) -> NSImage? {
        AppIconLibrary.shared.resolve(name: name).image
    }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseExited(with event: NSEvent) { isHovered = false; hoveredAction = -1; needsDisplay = true; onHover?(false) }
    override func mouseEntered(with event: NSEvent) { isHovered = true; needsDisplay = true; onHover?(true) }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError("unsupported") }

    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self))
        super.updateTrackingAreas()
    }

    func actionRects() -> [NSRect] {
        let g = Self.glowPad
        let r = bounds.insetBy(dx: g, dy: g)
        let cy: CGFloat = r.minY + 19
        let sz: CGFloat = 22
        let rightPad: CGFloat = 10
        return [
            NSRect(x: r.maxX - rightPad - sz * 3 - 8, y: cy - sz / 2, width: sz, height: sz), // Dashboard
            NSRect(x: r.maxX - rightPad - sz * 2 - 4, y: cy - sz / 2, width: sz, height: sz), // Popover
            NSRect(x: r.maxX - rightPad - sz,          y: cy - sz / 2, width: sz, height: sz), // Dock/Hide
        ]
    }

    private var badgeHitRects: [(rect: NSRect, tip: String)] = []

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let idx = actionRects().firstIndex(where: { $0.contains(pt) }) ?? -1
        if idx != hoveredAction {
            hoveredAction = idx
            let tips = ["Expand Dashboard (⌘D)", "Open Quick Popover", "Dock to Menu Bar Pill"]
            toolTip = (0..<tips.count).contains(idx) ? tips[idx] : nil
            needsDisplay = true
            return
        }
        if idx == -1 {
            let hit = badgeHitRects.first(where: { $0.rect.contains(pt) })?.tip
            if toolTip != hit { toolTip = hit }
        }
    }

    func drawerActionRects() -> [(id: String, rect: NSRect)] {
        guard expanded else { return [] }
        let g = Self.glowPad
        let r = bounds.insetBy(dx: g, dy: g)
        let y = r.maxY - 34
        let labels = [("alerts", "Spike Alerts"), ("prefs", "Prefs…")]
        var out: [(String, NSRect)] = []
        var x: CGFloat = r.minX + 14
        let gap: CGFloat = 6
        let w = (r.width - 28 - gap * CGFloat(labels.count - 1)) / CGFloat(labels.count)
        for (id, _) in labels {
            out.append((id, NSRect(x: x, y: y, width: w, height: 22)))
            x += w + gap
        }
        return out
    }

    private var downScreenPt: NSPoint = .zero
    private var downWinOrigin: NSPoint = .zero
    override func rightMouseDown(with event: NSEvent) {
        let menu = NSMenu()
        for (i,label) in ["Speed + cost","Speed","Today","Streaming apps"].enumerated() {
            let item = menu.addItem(withTitle: label, action: #selector(selectMetric(_:)), keyEquivalent: "")
            item.target = self
            item.tag = i
            item.state = Config.defaults.integer(forKey:"islandMetric") == i ? .on : .off
        }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }
    @objc private func selectMetric(_ item:NSMenuItem) {
        Config.defaults.set(item.tag,forKey:"islandMetric")
        needsDisplay = true
    }
    private var didDrag = false
    var onDragEnded: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        let g = Self.glowPad
        let r = bounds.insetBy(dx: g, dy: g)
        let inTop = NSRect(x: r.minX, y: r.minY, width: r.width, height: 38).contains(pt)
        let inDrawer = expanded && r.height > 45 && NSRect(x: r.minX, y: r.minY + 45, width: r.width, height: r.height - 45).contains(pt)
        guard inTop || inDrawer else { return }
        downScreenPt = NSEvent.mouseLocation
        downWinOrigin = window?.frame.origin ?? .zero
        didDrag = false
    }

    override func mouseDragged(with event: NSEvent) {
        let cur = NSEvent.mouseLocation
        let dx = cur.x - downScreenPt.x
        let dy = cur.y - downScreenPt.y
        if !didDrag && hypot(dx, dy) > 4 {
            didDrag = true
        }
        if didDrag, let w = window {
            w.setFrameOrigin(NSPoint(x: downWinOrigin.x + dx, y: downWinOrigin.y + dy))
        }
    }

    override func mouseUp(with event: NSEvent) {
        if didDrag {
            didDrag = false
            onDragEnded?()
            return
        }
        let pt = convert(event.locationInWindow, from: nil)
        let rects = actionRects()
        if pt.y <= Self.glowPad + 38 {
            if rects[0].contains(pt) { onClick?(); return }
            if rects[1].contains(pt) { onPopover?(); return }
            if rects[2].contains(pt) { onHide?(); return }
            onToggleDrawer?()
            return
        }
        for (id, dr) in drawerActionRects() where dr.contains(pt) {
            onDrawerAction?(id)
            return
        }
        onToggleDrawer?()
    }

    static let glowPad: CGFloat = 14
    static func size(expanded: Bool, notchWidth: CGFloat, topInset: CGFloat, appCount: Int = 4) -> NSSize {
        let h = expanded ? CGFloat(44 + min(max(appCount, 1), 6) * 34 + 54) : 38
        return NSSize(width: 460 + glowPad * 2, height: h + glowPad * 2)
    }

    private func attr(_ s: String, _ size: CGFloat, _ color: NSColor, _ w: NSFont.Weight = .medium, mono: Bool = false) -> NSAttributedString {
        let f = mono ? NSFont.monospacedDigitSystemFont(ofSize: size, weight: w) : NSFont.systemFont(ofSize: size, weight: w)
        return NSAttributedString(string: s, attributes: [.font: f, .foregroundColor: color])
    }

    override func draw(_ dirty: NSRect) {
        let g = Self.glowPad
        let r = bounds.insetBy(dx: g, dy: g)
        let isLight = TB.isLight
        let active = expanded || isHovered
        let base: NSColor = TB.isLiteLLM
            ? (isLight ? NSColor.white : (TB.theme == .litellm ? TB.hex(0x101219) : TB.hex(0x1a1311)))
            : TB.panel
        let topRect = NSRect(x: r.minX, y: r.minY, width: r.width, height: 38)
        let topCorner: CGFloat = 19
        let topPath = NSBezierPath(roundedRect: topRect, xRadius: topCorner, yRadius: topCorner)
        let edge = TB.accentText.withAlphaComponent(active ? 0.65 : 0.28)

        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = TB.hex(0x0a0f32, isLight ? 0.20 : 0.45)
        if active && !TB.reduceTransparency && !TB.highContrast {
            shadow.shadowColor = TB.accent.withAlphaComponent(expanded ? 0.36 : 0.22)
        }
        shadow.shadowBlurRadius = 10
        shadow.shadowOffset = NSSize(width: 0, height: -2)
        shadow.set()
        base.withAlphaComponent(TB.reduceTransparency || TB.highContrast ? 1 : 0.98).setFill()
        topPath.fill()
        NSGraphicsContext.restoreGraphicsState()

        if !TB.reduceTransparency && !TB.highContrast {
            NSGraphicsContext.saveGraphicsState()
            topPath.addClip()
            NSGradient(starting: NSColor.white.withAlphaComponent(isLight ? 0.65 : 0.08),
                       ending: NSColor.white.withAlphaComponent(0))?.draw(in: topRect, angle: 90)
            NSGraphicsContext.restoreGraphicsState()
        }
        (TB.highContrast ? TB.ink : edge).setStroke()
        topPath.lineWidth = 1
        topPath.stroke()

        // Signature 115° liquid-glass cobalt-white-sky-cobalt reflective border on hover/expand
        if active && !TB.highContrast, let cg = NSGraphicsContext.current?.cgContext {
            let colors = TB.isLiteLLM
                ? [TB.hex(isLight ? 0x3158ee : 0x3144ee), NSColor.white, TB.hex(0x76baff), NSColor.white, TB.hex(isLight ? 0x0117be : 0x3144ee)]
                : [TB.hex(0xff822c), TB.hex(0xffb340), TB.hex(0xfff6d6), TB.hex(0xff9128)]
            let outline = CGPath(roundedRect: topRect, cornerWidth: topCorner, cornerHeight: topCorner, transform: nil)
            NSGraphicsContext.saveGraphicsState()
            cg.addPath(outline.copy(strokingWithWidth: expanded ? 2.4 : 1.8,
                                    lineCap: .round, lineJoin: .round, miterLimit: 4))
            cg.clip()
            cg.setAlpha(expanded || TB.reduceTransparency ? 1 : 0.85)
            NSGradient(colors: colors)?.draw(in: topRect.insetBy(dx: -2, dy: -2), angle: 115)
            NSGraphicsContext.restoreGraphicsState()
        }
        let halo = NSBezierPath(roundedRect: topRect.insetBy(dx: -2.5, dy: -2.5), xRadius: topCorner + 2.5, yRadius: topCorner + 2.5)
        TB.accentText.withAlphaComponent(active ? 0.22 : 0.14).setStroke()
        halo.lineWidth = 1
        halo.stroke()

        // Detached floating drawer card when expanded (7pt transparent gap)
        if expanded && r.height > 45 {
            let drawerRect = NSRect(x: r.minX, y: r.minY + 45, width: r.width, height: r.height - 45)
            let drawerPath = NSBezierPath(roundedRect: drawerRect, xRadius: 18, yRadius: 18)
            NSGraphicsContext.saveGraphicsState()
            let dShadow = NSShadow()
            dShadow.shadowColor = TB.hex(0x0a0f32, isLight ? 0.22 : 0.48)
            dShadow.shadowBlurRadius = 12
            dShadow.shadowOffset = NSSize(width: 0, height: -3)
            dShadow.set()
            base.withAlphaComponent(TB.reduceTransparency || TB.highContrast ? 1 : 0.98).setFill()
            drawerPath.fill()
            NSGraphicsContext.restoreGraphicsState()
            TB.line.setStroke()
            drawerPath.lineWidth = 1
            drawerPath.stroke()
        }
        let cy = r.minY + 19
        let ink = TB.ink
        let muted = TB.muted
        let orbColor = state.streaming ? TB.emerald : TB.accentText
        let orbRect = NSRect(x: r.minX + 14, y: cy - 4, width: 8, height: 8)
        orbColor.withAlphaComponent(0.35).setFill()
        NSBezierPath(ovalIn: orbRect.insetBy(dx: -2.5, dy: -2.5)).fill()
        orbColor.setFill()
        NSBezierPath(ovalIn: orbRect).fill()

        // Left: live metric + mini-sparkline + todaySpend + subtle peek
        // Reserve action targets, sparkline and at least one full badge first.
        let rects = actionRects()
        let divX = rects[0].minX - 10
        let badges = state.apps.sorted { a, b in
            let rank: (IslandState.AppRow) -> Int = {
                AppIconLibrary.isGrok(name: $0.name, bundleID: $0.bundleID) ? 2 : ($0.streaming ? 1 : 0)
            }
            return rank(a) > rank(b)
        }
        let metricMode = Config.defaults.integer(forKey:"islandMetric")
        let rate = metricMode == 1 ? state.speed : metricMode == 2 ? (state.todaySpend.isEmpty ? "Today —" : "Today " + state.todaySpend) : metricMode == 3 ? "\(state.apps.filter { $0.streaming }.count) streaming" : state.speed + (state.cost.isEmpty ? "" : " · " + state.cost)
        let origin = r.minX + 28
        let limit = divX - origin - 55 - (badges.isEmpty ? 0 : 56)
        let withDaily = rate + " (" + state.todaySpend + ")"
        let dailyFits = metricMode == 0 && !state.todaySpend.isEmpty && attr(withDaily, 12, ink, .semibold, mono: true).size().width <= limit
        let metric = attr(dailyFits ? withDaily : rate, 12, ink, .semibold, mono: true)
        let scale = min(1, limit / max(metric.size().width, 1))
        NSGraphicsContext.saveGraphicsState()
        let tr = NSAffineTransform()
        tr.translateX(by: origin, yBy: cy - metric.size().height / 2)
        tr.scaleX(by: scale, yBy: 1)
        tr.concat()
        metric.draw(at: .zero)
        NSGraphicsContext.restoreGraphicsState()
        var curX = origin + metric.size().width * scale + 8
        let bars = state.sparkline
        if !bars.isEmpty {
            let maxV = max(bars.max() ?? 1, 1)
            let bw: CGFloat = 2.2, gap: CGFloat = 1.2, maxH: CGFloat = 13
            for (bi, v) in bars.suffix(12).enumerated() {
                let bh = max(2.5, CGFloat(v / maxV) * maxH)
                let bx = curX + CGFloat(bi) * (bw + gap)
                let by = cy + maxH / 2 - bh
                let alpha: CGFloat = bi == bars.suffix(12).count - 1 ? 1.0 : 0.45 + 0.45 * CGFloat(bi) / 12.0
                orbColor.withAlphaComponent(alpha).setFill()
                NSBezierPath(roundedRect: NSRect(x: bx, y: by, width: bw, height: bh), xRadius: 1, yRadius: 1).fill()
            }
            curX += CGFloat(min(bars.count, 12)) * (bw + gap) + 6
        }

        badgeHitRects.removeAll(keepingCapacity: true)
        func badge(_ row: IslandState.AppRow, x: CGFloat, y: CGFloat) {
            let box = NSRect(x: x, y: y - 14, width: 28, height: 28)
            let isLiveOrOpen = row.streaming || row.running
            let resolved = AppIconLibrary.shared.resolve(name: row.name, bundleID: row.bundleID)
            NSColor.white.withAlphaComponent((isLiveOrOpen || TB.highContrast) ? 1.0 : 0.78).setFill()
            NSBezierPath(ovalIn: box.insetBy(dx: 2, dy: 2)).fill()
            if let icon = resolved.image {
                NSGraphicsContext.saveGraphicsState()
                NSBezierPath(ovalIn: box.insetBy(dx: 3, dy: 3)).addClip()
                icon.draw(in: box.insetBy(dx: 4, dy: 4), from: .zero, operation: .sourceOver,
                          fraction: (isLiveOrOpen || TB.highContrast) ? 1.0 : 0.68, respectFlipped: true, hints: nil)
                NSGraphicsContext.restoreGraphicsState()
            } else {
                let monoText = resolved.monogram
                let initial = attr(monoText, monoText.count > 1 ? 9.5 : 11, TB.hex(0x080809), .bold)
                initial.draw(at: NSPoint(x: box.midX - initial.size().width / 2, y: y - initial.size().height / 2))
            }
            let phase = pulsePhase + AppIconLibrary.pulsePhaseOffset(for: row.bundleID ?? row.name)
            let pulseOpacity: CGFloat = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                ? 1.0 : (0.72 + 0.28 * (0.5 + 0.5 * sin(phase)))
            if row.streaming {
                TB.emerald.withAlphaComponent(pulseOpacity).setStroke()
            } else if row.running {
                TB.accentText.withAlphaComponent(TB.highContrast ? 0.80 : 0.38).setStroke()
            } else {
                TB.line.withAlphaComponent(TB.highContrast ? 0.72 : 0.55).setStroke()
            }
            let ring = NSBezierPath(ovalIn: box.insetBy(dx: 1, dy: 1))
            ring.lineWidth = row.streaming ? (TB.highContrast ? 2.1 : 1.75) : (TB.highContrast && row.running ? 1.35 : 1.0)
            ring.stroke()
            badgeHitRects.append((box, row.name + " · " + row.detail))
        }
        let space = divX - curX
        let slots = max(0, Int(space / 32))
        let total = badges.isEmpty ? 0 : max(badges.count, state.otherAppsCount + 1)
        let shown = total <= slots ? badges.count : min(badges.count, max(0, Int((space - 21) / 32)))
        for row in badges.prefix(shown) {
            badge(row, x: curX, y: cy)
            curX += 32
        }
        if total > shown {
            let more = attr("+" + String(total - shown), 10, muted, .semibold)
            more.draw(at: NSPoint(x: curX, y: cy - more.size().height / 2))
        }
        let div = NSBezierPath()
        div.move(to: NSPoint(x: divX, y: cy - 8))
        div.line(to: NSPoint(x: divX, y: cy + 8))
        (isLight ? NSColor.black.withAlphaComponent(0.12) : NSColor.white.withAlphaComponent(0.14)).setStroke()
        div.lineWidth = 1; div.stroke()

        // Right: 3 icon-only quick actions (Dashboard, Popover, Dock/Hide)
        let icons = ["arrow.up.left.and.arrow.down.right", "rectangle.expand.vertical", "menubar.dock.rectangle"]
        for (i, box) in rects.enumerated() {
            if hoveredAction == i {
                (isLight ? NSColor.black.withAlphaComponent(0.08) : NSColor.white.withAlphaComponent(0.12)).setFill()
                NSBezierPath(roundedRect: box, xRadius: 6, yRadius: 6).fill()
            }
            if let img = NSImage(systemSymbolName: icons[i], accessibilityDescription: nil) {
                let cfg = NSImage.SymbolConfiguration(pointSize: 11, weight: .medium).applying(.init(paletteColors: [ink]))
                let tinted = img.withSymbolConfiguration(cfg) ?? img
                let sz = tinted.size
                tinted.draw(in: NSRect(x: box.midX - sz.width / 2, y: box.midY - sz.height / 2, width: sz.width, height: sz.height),
                            from: .zero, operation: .sourceOver, fraction: hoveredAction == i ? 1.0 : 0.85, respectFlipped: true, hints: nil)
            }
        }
        guard expanded else { return }

        // Active apps list inside detached drawerRect (starts at r.minY + 45)
        var ry: CGFloat = r.minY + 52
        for row in state.apps.prefix(6) {
            badge(row, x: r.minX + 14, y: ry + 14)
            let dt = attr(row.detail, 11, row.streaming ? TB.accentText : muted, .medium, mono: true)
            let dw = min(210, ceil(dt.size().width))
            let nm = attr(row.name, 12, ink, .semibold)
            let opts: NSString.DrawingOptions = [.usesLineFragmentOrigin, .truncatesLastVisibleLine]
            let trend = row.streaming && row.samples.count > 1 && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            if trend {
                let path = NSBezierPath()
                let peak = max(1,row.samples.max() ?? 1)
                for (i,rate) in row.samples.enumerated() {
                    let x = r.maxX - dw - 82 + CGFloat(i)*52/CGFloat(row.samples.count-1)
                    let point = NSPoint(x:x,y:ry+21-CGFloat(rate/peak)*13)
                    if i == 0 { path.move(to:point) } else { path.line(to:point) }
                }
                TB.emerald.setStroke()
                path.lineWidth = 1.4
                path.stroke()
            }
            nm.draw(with: NSRect(x: r.minX + 52, y: ry + 6, width: r.width - 80 - dw - (trend ? 64 : 0), height: 17), options: opts)
            dt.draw(with: NSRect(x: r.maxX - 16 - dw, y: ry + 7, width: dw, height: 16), options: opts)
            ry += 34
        }
        let alertsOn = Config.defaults.object(forKey: Config.spikeAlertsKey) == nil || Config.defaults.bool(forKey: Config.spikeAlertsKey)
        let labels = [("alerts", alertsOn ? "Spike Alerts ✓" : "Spike Alerts"),
                      ("prefs", "Prefs…")]
        for (idx, item) in drawerActionRects().enumerated() {
            let box = item.rect
            (isLight ? NSColor.black.withAlphaComponent(0.05) : NSColor.white.withAlphaComponent(0.08)).setFill()
            NSBezierPath(roundedRect: box, xRadius: 7, yRadius: 7).fill()
            (isLight ? NSColor.black.withAlphaComponent(0.10) : NSColor.white.withAlphaComponent(0.12)).setStroke()
            NSBezierPath(roundedRect: box, xRadius: 7, yRadius: 7).stroke()
            let t = attr(labels[idx].1, 10, ink, .medium)
            t.draw(at: NSPoint(x: box.midX - t.size().width / 2, y: box.midY - t.size().height / 2))
        }
    }
}

/// Owns the borderless, non-activating panel that hosts the island. Off unless the
/// `notchIsland` default is set; hover expands, click opens the local dashboard.
final class NotchIslandController: NSObject, NSWindowDelegate {
    private var panel: NSPanel?
    private let view = NotchIslandView()
    private var expanded = false
    private weak var app: AppDelegate?
    private var timer: Timer?
    private var pulseTimer: Timer?
    private var snapTimer: Timer?
    private var outsideClickMonitor: Any?
    private var localKeyMonitor: Any?
    private var isProgrammaticMove = false
    private var historySamples: [Double] = []
    private var appSamples: [String:[Double]] = [:]
    private static let posXKey = "islandPosX"
    private static let posTopYKey = "islandPosTopY"

    init(app: AppDelegate) {
        self.app = app
        super.init()
    }

    var enabled: Bool { Config.defaults.bool(forKey: Config.notchKey) }
    var isVisible: Bool { panel != nil }
    var currentFrame: NSRect? { panel?.frame }
    var isExpanded: Bool { expanded }
    /// True from the moment an exclusive surface (popover, dashboard window) takes the
    /// screen until its close/minimize/failure resumes the island. sync() is a no-op
    /// while suspended, so refresh()/theme changes cannot resurface the island behind
    /// the surface that owns the screen.
    private(set) var suspendedForExclusiveSurface = false

    func sync() {
        if suspendedForExclusiveSurface { return }
        if enabled { show() } else { hide() }
    }

    func suspendForExclusiveSurface() {
        suspendedForExclusiveSurface = true
        removeDismissMonitors()
        timer?.invalidate(); timer = nil
        pulseTimer?.invalidate(); pulseTimer = nil
        snapTimer?.invalidate(); snapTimer = nil
        expanded = false
        panel?.orderOut(nil); panel = nil
    }

    /// Ends an exclusive-surface suspension: the island comes back exactly when the
    /// owning surface closed (user X, programmatic), minimized, or failed to appear.
    /// A dashboard handoff still in flight (pending bind/window) — or a dashboard
    /// already on screen while a stale popover-close callback lands — keeps the island
    /// down so the close callback cannot resurface it behind the window.
    func resumeFromExclusiveSurface() {
        guard suspendedForExclusiveSurface,
              app?.dashboardOpenPending != true,
              app?.dashboardWindow.isOnScreen != true else { return }
        suspendedForExclusiveSurface = false
        sync()
    }

    private func installDismissMonitors() {
        removeDismissMonitors()
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard let self, self.expanded else { return }
            let loc = NSEvent.mouseLocation
            if let f = self.panel?.frame, !f.contains(loc) {
                self.setExpanded(false)
            }
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] ev in
            if ev.keyCode == 53, self?.expanded == true { // Esc
                self?.setExpanded(false)
                return nil
            }
            return ev
        }
    }

    private func removeDismissMonitors() {
        if let m = outsideClickMonitor { NSEvent.removeMonitor(m); outsideClickMonitor = nil }
        if let m = localKeyMonitor { NSEvent.removeMonitor(m); localKeyMonitor = nil }
    }

    func collapse() {
        if expanded { setExpanded(false) }
    }

    func expandAndHighlight() {
        guard !suspendedForExclusiveSurface else { return }
        if !enabled { return }
        if panel == nil { show() }
        handleScreenChange()
        setExpanded(true)
        panel?.orderFrontRegardless()
    }

    func handleScreenChange() {
        guard panel != nil else { return }
        layout(animated: false)
    }

    func refreshDisplay() {
        guard panel != nil else { return }
        tick()
        view.needsDisplay = true
    }

    private func targetScreen() -> NSScreen? {
        if let p = panel, let ps = p.screen, NSScreen.screens.contains(ps) {
            return ps
        }
        if Config.defaults.object(forKey: Self.posXKey) != nil,
           Config.defaults.object(forKey: Self.posTopYKey) != nil {
            let sx = CGFloat(Config.defaults.double(forKey: Self.posXKey))
            let sy = CGFloat(Config.defaults.double(forKey: Self.posTopYKey))
            let pt = NSPoint(x: sx + 230, y: sy - 20)
            if let hit = NSScreen.screens.first(where: { $0.frame.contains(pt) }) {
                return hit
            }
        }
        return NSScreen.screens.first ?? NSScreen.main
    }

    private func geometry() -> (screen: NSScreen, inset: CGFloat, notchW: CGFloat)? {
        guard let s = targetScreen() else { return nil }
        let inset = s.safeAreaInsets.top
        if inset > 0, let l = s.auxiliaryTopLeftArea, let r = s.auxiliaryTopRightArea {
            return (s, inset, max(0, s.frame.width - l.width - r.width))
        }
        return (s, 0, 0)
    }

    private func show() {
        guard panel == nil, geometry() != nil else { if panel != nil { layout() }; return }
        let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false; p.backgroundColor = .clear; p.hasShadow = true
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        p.isMovableByWindowBackground = false; p.hidesOnDeactivate = false; p.delegate = self


        view.onClick = { [weak self] in self?.app?.openDashboard() }
        view.onPopover = { [weak self] in
            guard let self, let app = self.app else { return }
            if app.popoverController.isOpen {
                app.closePopover()
            } else {
                let rates = app.refresh(openingPopover: true)
                app.popoverController.content.update(app.popoverDisplay(rates))
                app.popoverController.show(anchorView: self.view, edge: .minY)
            }
        }
        view.onHide = { [weak self] in Config.defaults.set(false, forKey: Config.notchKey); self?.hide() }
        view.onHover = nil
        view.onToggleDrawer = { [weak self] in guard let self else { return }; self.setExpanded(!self.expanded) }
        view.onDrawerAction = { [weak self] id in self?.handleDrawerAction(id) }
        view.onDragEnded = { [weak self] in self?.snapToGrid() }
        p.contentView = view
        panel = p
        layout(animated: false)
        p.orderFrontRegardless()
        app?.closePopover()
        app?.dashboardWindow.close()
        app?.syncStatusItemVisibility()
        let t = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        tick()
    }

    private func hide() {
        removeDismissMonitors()
        timer?.invalidate(); timer = nil
        pulseTimer?.invalidate(); pulseTimer = nil
        snapTimer?.invalidate(); snapTimer = nil
        expanded = false
        app?.closePopover()
        panel?.orderOut(nil); panel = nil
        app?.syncStatusItemVisibility()
    }

    private func handleDrawerAction(_ id: String) {
        guard let app else { return }
        switch id {
        case "alerts":
            let cur = Config.defaults.object(forKey: Config.spikeAlertsKey) == nil || Config.defaults.bool(forKey: Config.spikeAlertsKey)
            Config.defaults.set(!cur, forKey: Config.spikeAlertsKey)
            view.needsDisplay = true
        case "prefs":
            app.editConfig()
        default: break
        }
    }

    private func setExpanded(_ on: Bool) {
        guard expanded != on else { return }
        expanded = on
        if on { installDismissMonitors() } else { removeDismissMonitors() }
        layout(animated: true)
    }

    func windowDidMove(_ notification: Notification) {
        guard !isProgrammaticMove else { return }
        snapTimer?.invalidate()
        let st = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] t in
            guard let self else { t.invalidate(); return }
            if NSEvent.pressedMouseButtons == 0 {
                t.invalidate()
                self.snapTimer = nil
                self.snapToGrid()
            }
        }
        RunLoop.main.add(st, forMode: .common)
        snapTimer = st
    }

    private func snapToGrid() {
        guard let p = panel, let screen = p.screen ?? NSScreen.main else { return }
        let vf = screen.visibleFrame
        let pad = NotchIslandView.glowPad
        let f = p.frame
        let threshold: CGFloat = 48
        let grid: CGFloat = 24

        // Horizontal magnetic anchors: Left, Center, Right, or 24pt grid
        let leftX = vf.minX + 10 - pad
        let centerX = vf.midX - f.width / 2
        let rightX = vf.maxX - f.width - 10 + pad
        var targetX: CGFloat
        if abs(f.minX - centerX) <= threshold { targetX = centerX }
        else if abs(f.minX - leftX) <= threshold { targetX = leftX }
        else if abs(f.minX - rightX) <= threshold { targetX = rightX }
        else { targetX = (round((f.minX - vf.minX) / grid) * grid) + vf.minX }
        targetX = max(leftX, min(rightX, targetX))

        // Vertical magnetic anchors: Top, Middle, Bottom, or 24pt grid
        let topYAnchor = vf.maxY - 10 + pad
        let midYAnchor = vf.midY + f.height / 2
        let botYAnchor = vf.minY + f.height + 10 - pad
        let curTopY = f.maxY
        var targetTopY: CGFloat
        if abs(curTopY - topYAnchor) <= threshold { targetTopY = topYAnchor }
        else if abs(curTopY - midYAnchor) <= threshold { targetTopY = midYAnchor }
        else if abs(curTopY - botYAnchor) <= threshold { targetTopY = botYAnchor }
        else { targetTopY = (round((curTopY - vf.minY) / grid) * grid) + vf.minY }
        targetTopY = max(botYAnchor, min(topYAnchor, targetTopY))

        Config.defaults.set(Double(targetX), forKey: Self.posXKey)
        Config.defaults.set(Double(targetTopY), forKey: Self.posTopYKey)
        let target = NSRect(x: targetX, y: targetTopY - f.height, width: f.width, height: f.height)
        isProgrammaticMove = true
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.18
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)
            p.animator().setFrame(target, display: true)
        }, completionHandler: { [weak self] in
            self?.isProgrammaticMove = false
        })
    }

    private func layout(animated: Bool = true) {
        guard let p = panel, let g = geometry() else { return }
        view.topInset = g.inset; view.notchWidth = g.notchW; view.expanded = expanded
        let size = NotchIslandView.size(expanded: expanded, notchWidth: g.notchW, topInset: g.inset, appCount: view.state.apps.count)
        view.frame = NSRect(origin: .zero, size: size)
        let vf = g.screen.visibleFrame
        let pad = NotchIslandView.glowPad
        let defaultX = vf.midX - size.width / 2
        let defaultTopY = vf.maxY - 10 + pad
        let savedX = Config.defaults.object(forKey: Self.posXKey) != nil ? CGFloat(Config.defaults.double(forKey: Self.posXKey)) : defaultX
        let savedTopY = Config.defaults.object(forKey: Self.posTopYKey) != nil ? CGFloat(Config.defaults.double(forKey: Self.posTopYKey)) : defaultTopY
        let clampedX = max(vf.minX + 10 - pad, min(vf.maxX - size.width - 10 + pad, savedX))
        let clampedTopY = max(vf.minY + size.height + 10 - pad, min(vf.maxY - 10 + pad, savedTopY))
        let frame = NSRect(x: clampedX, y: clampedTopY - size.height, width: size.width, height: size.height)
        isProgrammaticMove = true
        if animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.22
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)
                p.animator().setFrame(frame, display: true)
            }, completionHandler: { [weak self] in
                self?.isProgrammaticMove = false
            })
        } else {
            p.setFrame(frame, display: true)
            isProgrammaticMove = false
        }
    }

    private func tick() {
        guard let app else { return }
        let rates = app.liveRates(window: app.windowSpan())
        historySamples.append(rates.totals.all.completion / max(rates.window.span, 1))
        if historySamples.count > 12 { historySamples.removeFirst(historySamples.count - 12) }
        let d = app.popoverDisplay(rates)
        var st = Self.state(from: d)
        var nextSamples: [String:[Double]] = [:]
        for i in st.apps.indices {
            let row = st.apps[i]
            let key = row.bundleID ?? row.name
            let samples = Array(((appSamples[key] ?? []) + [row.rate]).suffix(20))
            st.apps[i].samples = samples
            nextSamples[key] = samples
        }
        appSamples = nextSamples
        st.sparkline = historySamples
        view.state = st
        if expanded && NSEvent.pressedMouseButtons == 0 && !isProgrammaticMove &&
            view.bounds.height != NotchIslandView.size(expanded: true, notchWidth: view.notchWidth,
                topInset: view.topInset, appCount: st.apps.count).height {
            layout(animated: false)
        }
        if (st.streaming || st.apps.contains(where: { $0.streaming })) && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            if pulseTimer == nil {
                let pt = Timer.scheduledTimer(withTimeInterval: 0.10, repeats: true) { [weak self] _ in
                    self?.view.pulsePhase += 0.45
                }
                RunLoop.main.add(pt, forMode: .common)
                pulseTimer = pt
            }
        } else {
            pulseTimer?.invalidate(); pulseTimer = nil
        }
    }

    static func state(from d: PopoverDisplay) -> IslandState {
        let parts = d.rateText.components(separatedBy: " · ")
        let active = d.openApps.filter { ($0["streaming"] as? Bool) == true || ($0["running"] as? Bool) == true }
        let live = active.first(where: { ($0["streaming"] as? Bool) == true }) ?? active.first
        var visible = Array(active.prefix(6))
        func grok(_ a: [String: Any]) -> Bool {
            AppIconLibrary.isGrok(name: (a["name"] as? String) ?? "", bundleID: a["bundleID"] as? String)
        }
        if visible.count == 6, !visible.contains(where: grok), let app = active.first(where: grok) { visible[5] = app }
        let rows: [IslandState.AppRow] = visible.map { a in
            let raw = (a["name"] as? String) ?? "App"
            let bid = a["bundleID"] as? String
            let nm = raw.components(separatedBy: " · ").first ?? raw
            let st = (a["streaming"] as? Bool) == true
            let run = (a["running"] as? Bool) ?? true
            let tps = (a["tokPerSec"] as? Double) ?? 0
            let ph = (a["perHour"] as? Double) ?? 0
            let det: String
            if st && tps > 0 {
                det = ph >= 0.005 ? "\(fmt(tps)) tok/s · \(money(ph))/hr" : "\(fmt(tps)) tok/s"
            } else if st && ph >= 0.005 {
                det = "\(money(ph))/hr"
            } else {
                // Running-but-idle stays "idle" (headline_check contract): a live
                // process with no traffic is not an active burn.
                det = "idle"
            }
            return IslandState.AppRow(name: nm, streaming: st, detail: det, rate: tps, running: run, bundleID: bid)
        }
        return IslandState(speed: parts.first ?? d.rateText,
                           cost: parts.count > 1 ? parts[1] : "",
                           app: live?["name"] as? String,
                           otherAppsCount: max(0, active.count - 1),
                           apps: rows,
                           streaming: active.contains(where: { ($0["streaming"] as? Bool) == true }))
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

// MARK: - Offscreen popover render (TOKENBURN_RENDER=/path.png)

/// Design-QA hook: renders the popover with a fixed fixture (no network, no history,
/// no status item) to a PNG and exits. TOKENBURN_THEME=ember|litellm picks the theme.
/// Used by the design self-improvement loop to compare themes pixel-for-pixel.
private func renderPopoverFixture(to path: String) -> Bool {
    var chart = HistoryStore.Chart()
    chart.proxyBuckets = [1.8e8, 2.5e8, 2.1e8, 1.4e8, 2.8e8, 1.9e8, 3.1e8, 2.0e8, 1.6e8, 2.4e8, 2.9e8, 1.7e8, 1.5e8, 2.2e8, 1.9e8, 2.6e8, 4.1e8, 6.2e8, 5.8e8, 6.1e8, 4.3e8, 2.9e8, 1.8e8, 2.3e8, 3.7e8, 2.8e8, 1.9e8, 0.8e8]
    chart.localBuckets = chart.proxyBuckets.map { $0 * 0.14 }
    chart.peakIdx = 17
    chart.rangeTok = 11.64e9
    chart.rangeSpend = 144.11
    let models: [HistoryStore.ModelTotal] = [
        .init(name: "GLM-5.3", tokens: 4.82e9, spend: 64.40),
        .init(name: "GLM-5.3-Flash", tokens: 3.18e9, spend: 19.20),
        .init(name: "claude-sonnet-5", tokens: 1.94e9, spend: 41.70),
        .init(name: "gemini-4-hydrogen", tokens: 1.08e9, spend: 12.81),
        .init(name: "gpt-5.6", tokens: 620.0e6, spend: 6.00),
    ]
    let apps: [[String: Any]] = [
        ["name": "Claude Code", "streaming": true, "running": true, "tokPerSec": 177.0, "perHour": 3.89, "todayTokens": 1.42e9, "trackingMode": "proxy"],
        ["name": "Factory Droid", "streaming": true, "running": true, "tokPerSec": 140.0, "perHour": 1.26, "todayTokens": 980.0e6, "trackingMode": "proxy"],
        ["name": "Codex", "streaming": true, "running": true, "tokPerSec": 82.0, "perHour": 2.79, "todayTokens": 512.0e6, "trackingMode": "local"],
        ["name": "Grok Bot", "streaming": true, "running": true, "tokPerSec": 33.0, "perHour": 0.63, "todayTokens": 240.0e6, "trackingMode": "cloud-only"],
        ["name": "Antigravity", "streaming": false, "running": true, "tokPerSec": 0.0, "perHour": 0.0, "todayTokens": 195.0e6, "trackingMode": "local"],
    ]
    let sampleBudget: KeyBudgetInfo? = KeyBudgetInfo(
        spend: 144.11, maxBudget: 200.0, budgetDuration: "7d",
        budgetResetAt: Date().addingTimeInterval(5 * 86400 + 14 * 3600),
        rpmLimit: 240, tpmLimit: 2_000_000)
    let display = PopoverDisplay(
        flowApp: "Factory", flowModel: "GLM-5.3",
        rateText: "\u{26A1}\u{FE0E} 390 tok/s · $7.82/hr",
        period: .week,
        microText: "TOKENS BURNED · LAST 7 DAYS",
        heroText: "11.64B",
        metrics: [("$144.11 burned", TB.isLiteLLM ? TB.accentText : nil), ("142.8k reqs", nil), ("1.49B local", TB.muted)],
        chart: chart,
        rangeText: "Dec 9 → Dec 15",
        detailText: "Peak: Dec 13",
        models: models,
        openApps: apps,
        statusText: "LiteLLM · Work",
        statusState: .healthy,
        spikeAlertsOn: true,
        launchAtLogin: true,
        keyBudget: sampleBudget,
        liveRPM: 24,
        liveTPM: 142_000,
        directEstUSD: 395.66,
        estSavingsUSD: 251.55)
    let vc = PopoverViewController()
    vc.update(display)
    vc.view.wantsLayer = true
    vc.view.layer?.cornerRadius = TB.isLiteLLM ? 20 : 12
    vc.view.layer?.masksToBounds = true
    let size = vc.preferredContentSize
    let tightCrop = ProcessInfo.processInfo.environment["TOKENBURN_RENDER_CROP"] == "1"
    let pad: CGFloat = tightCrop ? 0 : 24
    let backdrop = NSView(frame: NSRect(x: 0, y: 0, width: size.width + 2 * pad, height: size.height + 2 * pad))
    backdrop.wantsLayer = true
    backdrop.layer?.backgroundColor = (tightCrop
        ? (TB.isLight ? NSColor(srgbRed: 0.96, green: 0.97, blue: 0.99, alpha: 1) : NSColor(srgbRed: 0.06, green: 0.07, blue: 0.10, alpha: 1))
        : (TB.isLight ? NSColor(srgbRed: 0.88, green: 0.91, blue: 0.94, alpha: 1) : NSColor(srgbRed: 0.04, green: 0.04, blue: 0.05, alpha: 1))).cgColor
    vc.view.frame = NSRect(x: pad, y: pad, width: size.width, height: size.height)
    backdrop.addSubview(vc.view)
    let win = NSWindow(contentRect: backdrop.frame, styleMask: .borderless, backing: .buffered, defer: false)
    win.contentView = backdrop
    backdrop.layoutSubtreeIfNeeded()
    backdrop.display()
    return writeRetinaPNG(backdrop, to: path)
}

if let renderPath = ProcessInfo.processInfo.environment["TOKENBURN_RENDER"] {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    if renderPath.hasSuffix(".html") {   // dashboard page for the current theme (static, no data)
        let page = DashboardServer.page(for: TB.theme)
        let ok = (try? page.write(toFile: renderPath, atomically: true, encoding: .utf8)) != nil
        print(ok ? "wrote \(TB.theme.rawValue) dashboard -> \(renderPath)" : "write failed")
        exit(ok ? 0 : 1)
    }
    if renderPath.contains("subscriptions") && renderPath.hasSuffix(".png") {
        let v = SubscriptionBudgetPrefsView(frame: NSRect(x: 0, y: 0, width: 580, height: 520))
        v.meteredSpendProvider = { 38.40 }
        if let dial = v.subviews.compactMap({ $0 as? NSStackView }).first?.arrangedSubviews.first as? NSStackView,
           let conic = dial.arrangedSubviews.first as? SubscriptionConicDialView {
            conic.subscriptionsUSD = 430.0
            conic.meteredUSD = 38.40
        }
        v.wantsLayer = true
        v.layer?.backgroundColor = TB.face.cgColor
        v.layoutSubtreeIfNeeded()
        v.display()
        let ok = writeRetinaPNG(v, to: renderPath)
        print(ok ? "wrote \(TB.theme.rawValue) subscriptions -> \(renderPath)" : "write failed")
        exit(ok ? 0 : 1)
    }
    if renderPath.hasSuffix("island-compact.png") || renderPath.hasSuffix("island-active.png") || renderPath.hasSuffix("island-expanded.png") {
        let big = renderPath.hasSuffix("island-expanded.png")
        let hovered = renderPath.hasSuffix("island-active.png")
        let tightCrop = ProcessInfo.processInfo.environment["TOKENBURN_RENDER_CROP"] == "1"
        let v = NotchIslandView()
        v.notchWidth = CGFloat(Double(ProcessInfo.processInfo.environment["TOKENBURN_NOTCH_W"] ?? "0") ?? 0)
        v.topInset = v.notchWidth > 0 ? 32 : 0
        v.expanded = big
        v.setHoveredForRender(hovered)
        v.pulsePhase = 1.15
        let rows: [IslandState.AppRow] = [
            .init(name: "Antigravity", streaming: true, detail: "214 tok/s"),
            .init(name: "Factory", streaming: true, detail: "129 tok/s"),
            .init(name: "Grok Bot", streaming: true, detail: "16 tok/s"),
            .init(name: "Codex", streaming: true, detail: "53 tok/s"),
            .init(name: "Claude", streaming: false, detail: "idle"),
            .init(name: "Cursor", streaming: false, detail: "idle"),
        ]
        v.state = IslandState(
            speed: "\u{26A1}\u{FE0E} 412 tok/s",
            cost: "$0.11/hr",
            app: "Antigravity",
            otherAppsCount: rows.count - 1,
            apps: rows,
            streaming: true,
            sparkline: [14, 19, 17, 25, 31, 28, 34, 38, 36, 42, 40, 44]
        )
        for i in v.state.apps.indices where v.state.apps[i].streaming {
            let demo: [Double] = [2,6,9,5,9,15,10,9,13,12,8,14,16,12,10,13]
            v.state.apps[i].samples = Array(demo.dropFirst(i))
        }
        let sz = NotchIslandView.size(expanded: big, notchWidth: v.notchWidth, topInset: v.topInset, appCount: rows.count)
        if tightCrop {
            let inset = max(0, NotchIslandView.glowPad - 3.5)
            v.frame = NSRect(origin: .zero, size: sz)
            let cropRect = v.bounds.insetBy(dx: inset, dy: inset)
            let win = NSWindow(contentRect: NSRect(origin: .zero, size: sz), styleMask: .borderless, backing: .buffered, defer: false)
            win.isOpaque = false
            win.backgroundColor = .clear
            win.contentView = v
            v.layoutSubtreeIfNeeded()
            v.display()
            let ok = writeRetinaPNG(v, rect: cropRect, to: renderPath)
            print(ok ? "rendered cropped island -> \(renderPath)" : "render failed")
            exit(ok ? 0 : 1)
        }
        let pad: CGFloat = 16
        let bd = NSView(frame: NSRect(x: 0, y: 0, width: sz.width + 2 * pad, height: sz.height + 2 * pad))
        bd.wantsLayer = true
        bd.layer?.backgroundColor = (TB.isLight
            ? NSColor(srgbRed: 0.08, green: 0.13, blue: 0.36, alpha: 1)
            : NSColor(srgbRed: 0.04, green: 0.05, blue: 0.09, alpha: 1)).cgColor
        v.frame = NSRect(x: pad, y: pad, width: sz.width, height: sz.height)
        bd.addSubview(v)
        let win = NSWindow(contentRect: bd.frame, styleMask: .borderless, backing: .buffered, defer: false)
        win.contentView = bd; bd.layoutSubtreeIfNeeded(); bd.display()
        let ok = writeRetinaPNG(bd, to: renderPath)
        print(ok ? "rendered island -> \(renderPath)" : "render failed")
        exit(ok ? 0 : 1)
    }
    if renderPath.contains("picker") && renderPath.hasSuffix(".png") {
        let ok = PrefsEditor().snapshot(to: renderPath, initialTab: 1)
        print(ok ? "rendered logo picker -> \(renderPath)" : "render failed")
        exit(ok ? 0 : 1)
    }
    if renderPath.contains("subscriptions") && renderPath.hasSuffix(".png") {
        let ok = PrefsEditor().snapshot(to: renderPath, initialTab: 2)
        print(ok ? "rendered subscriptions prefs -> \(renderPath)" : "render failed")
        exit(ok ? 0 : 1)
    }
    if renderPath.hasSuffix("prefs.png") {   // Preferences window (never shown on screen)
        let ok = PrefsEditor().snapshot(to: renderPath)
        print(ok ? "rendered prefs window -> \(renderPath)" : "render failed")
        exit(ok ? 0 : 1)
    }
    let ok = renderPopoverFixture(to: renderPath)
    print(ok ? "rendered \(TB.theme.rawValue) popover -> \(renderPath)" : "render failed")
    exit(ok ? 0 : 1)
}

traceMark("process start")
let app = NSApplication.shared
let delegate = AppDelegate()
traceMark("AppDelegate init complete (status item + sources)")
app.delegate = delegate
app.setActivationPolicy(.accessory)

if CommandLine.arguments.contains("--once") || CommandLine.arguments.contains("--once-fast") {
    let onceDelay: TimeInterval = CommandLine.arguments.contains("--once-fast") ? 1.5 : 15.0
    // Diagnostic mode: poll for a few seconds, print the numbers, exit.
    // (Output format is parsed by tests/ab_check.py — keep these lines stable.)
    if let readErr = delegate.history.lastReadError {
        FileHandle.standardError.write(Data("TokenBurn --once: \(readErr)\n".utf8))
        exit(1)
    }
    delegate.poll()
    delegate.antigravity.scanNow()
    delegate.localAgents.scanNow()
    if onceDelay > 2.0 {
        for t in stride(from: 1.0, through: 14.0, by: 1.0) {
            DispatchQueue.main.asyncAfter(deadline: .now() + t) { delegate.poll() }
        }
    } else {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { delegate.poll() }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + onceDelay) {
        let rates = delegate.refresh()
        let window = rates.window
        let w = Config.rateWindow
        let r = window.span == w ? rates.totals
            : delegate.litellm.totals(from: window.end.addingTimeInterval(-w), to: window.end,
                                     by: \.source, also: \.model, completedBy: window.end)
        print("requests tracked: \(delegate.litellm.reqs.count)  error: \(delegate.litellm.lastError ?? "none")")
        let agWindow = delegate.antigravity.totals(from: window.end.addingTimeInterval(-w), to: window.end).all
        print("antigravity: \(delegate.antigravity.stepCount) steps / \(bigFmt(delegate.antigravity.reqs.reduce(0) { $0 + $1.total })) tok (last \(Int(w))s: \(bigFmt(agWindow.tokens)) tok)\(delegate.antigravity.lastIssue.map { " — \($0)" } ?? "")")
        let laWindow = delegate.localAgents.totals(from: window.end.addingTimeInterval(-w), to: window.end).all
        print("local-agents: \(delegate.localAgents.stepCount) steps / \(bigFmt(delegate.localAgents.reqs.reduce(0) { $0 + $1.total })) tok (last \(Int(w))s: \(bigFmt(laWindow.tokens)) tok)\(delegate.localAgents.lastIssue.map { " — \($0)" } ?? "")")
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
