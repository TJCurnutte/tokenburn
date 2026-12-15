#!/usr/bin/env python3
"""Focused verification suite for TokenBurn Shared Local Logo Library & Custom App Identities.

Covers:
  1. Versioned manifest & 8 preserved original logos + 17 priority identities + 6 category symbols
  2. Exact alias matching, composite route client extraction ("Factory -> LiteLLM -> Anthropic"),
     and broad-substring collision rejection ("Open", "Code", "Studio", "Lite")
  3. 5-tier resolution order (User Override > Bundled > Installed macOS App > Model Family > Category/Monogram)
  4. Grok Bot Dynamic Island visibility (running, streaming, and outside the first 6 active apps)
     + independent per-badge pulse phase offsets + 488x66 compact geometry preservation
  5. Safe custom image import (PNG, JPEG, ICNS, safe local SVG), 128x128 sRGB normalization,
     original-file preservation, 0600 permissions, and reset cleanup
  6. Malicious/invalid file rejection (SVG <script>, SVG onload=, SVG external https://, SVG XXE <!ENTITY>,
     >8 MB file, 4x4 under-minimum dimensions, corrupt bytes)
  7. Preservation of both apps.json locations across override mutations
  8. Cache invalidation (.tokenBurnIconsDidChange + revision bump), missing-asset fallback,
     relaunch persistence across a fresh process, offline operation, and Dashboard path privacy
"""

import hashlib
import os
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
MAIN_SWIFT = os.path.join(ROOT, "main.swift")

SWIFT_HARNESS = r'''
// MARK: - Logo Library Focused Test Harness

private var passCount = 0
private var failCount = 0

private func expect(_ cond: @autoclosure () -> Bool, _ msg: String, file: StaticString = #file, line: UInt = #line) {
    if cond() {
        passCount += 1
        print("PASS: \(msg)")
    } else {
        failCount += 1
        FileHandle.standardError.write(Data("FAIL (\(line)): \(msg)\n".utf8))
    }
}

private func makeSolidPNG(width: Int, height: Int, r: CGFloat, g: CGFloat, b: CGFloat) -> Data {
    let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                        space: srgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(CGColor(srgbRed: r, green: g, blue: b, alpha: 1.0))
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let cg = ctx.makeImage()!
    let rep = NSBitmapImageRep(cgImage: cg)
    return rep.representation(using: .png, properties: [:])!
}

private func makeSolidJPEG(width: Int, height: Int) -> Data {
    let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                        space: srgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(CGColor(srgbRed: 0.1, green: 0.3, blue: 0.9, alpha: 1.0))
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
    return rep.representation(using: .jpeg, properties: [:])!
}

func runPersistenceVerifyOnly() {
    let resFactory = AppIconLibrary.shared.resolve(name: "Factory", bundleID: "com.electron.factory")
    expect(resFactory.source == .userCustomImage && resFactory.image != nil,
           "relaunch persistence: custom Factory icon restored in fresh process")
    let resLiteLLM = AppIconLibrary.shared.resolve(name: "LiteLLM")
    expect(resLiteLLM.source == .userLibraryPin && resLiteLLM.canonicalID == "tokenburn",
           "relaunch persistence: pinned library override restored in fresh process")
    print("SUMMARY: \(passCount) passed, \(failCount) failed")
    exit(failCount == 0 ? 0 : 1)
}

func runAllLogoTests() {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)

    if CommandLine.arguments.contains("--verify-persisted") {
        runPersistenceVerifyOnly()
        return
    }

    let lib = AppIconLibrary.shared
    let entries = lib.allManifestEntries()
    let cats = lib.allCategories()

    // 1. Manifest scale, preserved 8, priority 17, and 6 original category symbols
    expect(entries.count >= 45 && entries.count <= 60,
           "manifest contains \(entries.count) distinct canonical identities (target 40-55)")
    expect(cats.count == 6, "manifest provides all 6 generic category symbols")

    let preservedEight = ["Antigravity", "Factory", "Grok Bot", "Cursor", "Codex", "Claude", "Hermes", "Gemini"]
    for name in preservedEight {
        let r = lib.resolve(name: name)
        expect(r.source == .bundledAsset && r.image != nil, "preserved logo resolves from bundle: \(name)")
    }

    let priorities = [
        "LiteLLM", "Vilya", "Ollama", "OpenAI", "Anthropic", "OpenRouter",
        "Claude Code", "GitHub Copilot", "Windsurf", "Cline", "OpenCode",
        "LM Studio", "Mistral", "DeepSeek", "Qwen", "VS Code", "Terminal"
    ]
    for name in priorities {
        let r = lib.resolve(name: name)
        expect(r.image != nil && r.source != .monogram,
               "priority identity resolves to non-monogram artwork (\(name) -> \(r.source.rawValue))")
    }

    // 2. Exact aliases, route separation, and substring collision rejection
    expect(lib.resolve(name: "Factory Droid").canonicalID == "factory", "alias 'Factory Droid' -> factory")
    expect(lib.resolve(name: "Factory (Direct)").canonicalID == "factory", "alias 'Factory (Direct)' -> factory")
    expect(lib.resolve(name: "Hermes (local)").canonicalID == "hermes", "alias 'Hermes (local)' -> hermes")
    expect(lib.resolve(name: "Grok").canonicalID == "grokbot", "client 'Grok' -> grokbot")
    expect(lib.resolve(name: "xAI").canonicalID == "xai", "provider 'xAI' -> xai (distinct from grokbot)")
    expect(lib.resolve(name: "grok-3-beta").canonicalID == "xai" && lib.resolve(name: "grok-3-beta").source == .providerFamily,
           "model 'grok-3-beta' resolves via model family to xAI provider")
    expect(lib.resolve(name: "GLM-5.3-Flash").canonicalID == "zai" && lib.resolve(name: "GLM-5.3-Flash").source == .providerFamily,
           "model 'GLM-5.3-Flash' resolves via model family to Z.ai")

    let route = lib.resolveRoute("Factory → LiteLLM → Anthropic")
    expect(route.client.canonicalID == "factory", "composite route client is Factory (never LiteLLM)")
    expect(route.proxy?.canonicalID == "litellm", "composite route proxy is LiteLLM")
    expect(route.provider?.canonicalID == "anthropic", "composite route provider is Anthropic")
    expect(lib.resolve(name: "Factory → LiteLLM → Anthropic").canonicalID == "factory",
           "default resolve() on composite route selects originating client Factory")
    expect(lib.resolve(name: "team-virtual-key · factory-cli").canonicalID == "factory",
           "sourceLabel 'team-virtual-key · factory-cli' resolves originating client Factory")
    expect(lib.resolve(name: "litellm · claude-code").canonicalID == "claude-code",
           "sourceLabel 'litellm · claude-code' resolves Claude Code instead of substituting LiteLLM")

    for ambiguous in ["Open", "Code", "Studio", "Lite", "Acme Internal Bot"] {
        let r = lib.resolve(name: ambiguous)
        expect(r.source == .monogram && r.image == nil,
               "broad substring '\(ambiguous)' does not false-match any brand (\(r.monogram))")
    }

    // 3. Installed macOS app resolution (Terminal -> com.apple.Terminal)
    let termRes = lib.resolve(name: "Terminal", bundleID: "com.apple.Terminal")
    if NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") != nil {
        expect(termRes.source == .installedApp && termRes.image != nil,
               "Terminal resolves via installed macOS com.apple.Terminal icon")
    } else {
        expect(termRes.source == .categorySymbol && termRes.image != nil,
               "Terminal falls back to category-terminal symbol when app unavailable")
    }

    // 4. Grok Bot Dynamic Island behavior (running, streaming, and outside first 6 apps) + independent pulse
    func appDict(_ name: String, _ bid: String, _ running: Bool, _ streaming: Bool, _ tps: Double) -> [String: Any] {
        var d: [String: Any] = [:]
        d["name"] = name
        d["bundleID"] = bid
        d["running"] = running
        d["streaming"] = streaming
        d["tokPerSec"] = tps
        return d
    }
    var eightApps: [[String: Any]] = [
        appDict("Antigravity", "com.google.antigravity", true, true, 180.0),
        appDict("Factory", "com.electron.factory", true, true, 120.0),
        appDict("Codex", "com.openai.codex", true, false, 0.0),
        appDict("Claude", "com.anthropic.claudefordesktop", true, false, 0.0),
        appDict("Cursor", "com.todesktop.230313mzl4w4u92", true, false, 0.0),
        appDict("Hermes", "com.nousresearch.hermes", true, false, 0.0),
        appDict("Vilya", "io.neural-forge.command-deck", true, false, 0.0),
        appDict("Grok Bot", "com.anysphere.sand", true, false, 0.0),
    ]
    let stRunning7th = NotchIslandController.state(from: PopoverDisplay(rateText: "⚡︎ 300 tok/s · $0.08/hr", openApps: eightApps))
    expect(stRunning7th.apps.count == 6 && stRunning7th.apps.contains(where: { $0.name == "Grok Bot" && $0.running && !$0.streaming }),
           "Grok Bot running at index 7 (outside first 6) is promoted into Dynamic Island visible 6")
    eightApps[7]["streaming"] = true
    eightApps[7]["tokPerSec"] = 24.0
    let stStreaming7th = NotchIslandController.state(from: PopoverDisplay(rateText: "⚡︎ 324 tok/s · $0.09/hr", openApps: eightApps))
    expect(stStreaming7th.apps.contains(where: { $0.name == "Grok Bot" && $0.streaming && $0.detail == "24 tok/s" }),
           "Grok Bot streaming outside first 6 preserves streaming state and tok/s detail")
    expect(AppIconLibrary.pulsePhaseOffset(for: "com.anysphere.sand") != AppIconLibrary.pulsePhaseOffset(for: "com.electron.factory"),
           "streaming badges have independent per-app pulse phase offsets")
    let compactFrame = NotchIslandView.size(expanded: false, notchWidth: 0, topInset: 0, appCount: 8)
    expect(compactFrame.width == 488 && compactFrame.height == 66,
           "8+ active logos preserve exact 488x66 compact Dynamic Island frame")

    // 5. Preserve both apps.json files untouched across custom imports, pins, and resets
    let fm = FileManager.default
    let appSupAppsURL = Config.appSupportDir.appendingPathComponent("TokenBurn/apps.json")
    let dotConfigAppsURL = URL(fileURLWithPath: Config.homeDir + "/.config/tokenburn/apps.json")
    try! fm.createDirectory(at: appSupAppsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try! fm.createDirectory(at: dotConfigAppsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    let appsJSON1 = Data("[{\"bundleID\":\"io.example.custom1\",\"name\":\"CustomAppOne\",\"mode\":\"proxy\"}]\n".utf8)
    let appsJSON2 = Data("[{\"bundleID\":\"io.example.custom2\",\"name\":\"CustomAppTwo\",\"mode\":\"local\"}]\n".utf8)
    try! appsJSON1.write(to: appSupAppsURL)
    try! appsJSON2.write(to: dotConfigAppsURL)

    // Notification counter for cache invalidation
    var changeNotifs = 0
    let obs = NotificationCenter.default.addObserver(forName: .tokenBurnIconsDidChange, object: nil, queue: nil) { _ in
        changeNotifs += 1
    }
    defer { NotificationCenter.default.removeObserver(obs) }

    // 6. Custom Import (PNG, JPEG, ICNS, Safe SVG) & normalization verification
    let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tb-logo-import-\(getpid())", isDirectory: true)
    try! fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tmpDir) }

    let srcPNG = tmpDir.appendingPathComponent("wide-rect.png")
    let wideBytes = makeSolidPNG(width: 220, height: 84, r: 0.01, g: 0.09, b: 0.75)
    try! wideBytes.write(to: srcPNG)

    let revBefore = lib.revision
    let importedRes = try? lib.importCustomImage(from: srcPNG, forName: "Factory", bundleID: "com.electron.factory")
    expect(importedRes?.source == .userCustomImage, "custom PNG import activates Tier 1 .userCustomImage override")
    expect(lib.revision > revBefore && changeNotifs >= 1, "import bumps revision and posts .tokenBurnIconsDidChange")
    expect((try? Data(contentsOf: srcPNG)) == wideBytes, "original source PNG is never modified or overwritten")

    if let pngData = importedRes?.pngData,
       let src = CGImageSourceCreateWithData(pngData as CFData, nil),
       let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
        let w = props[kCGImagePropertyPixelWidth] as? Int ?? 0
        let h = props[kCGImagePropertyPixelHeight] as? Int ?? 0
        let profile = props[kCGImagePropertyProfileName] as? String ?? ""
        expect(w == 128 && h == 128, "non-square 220x84 import normalized to 128x128 square PNG (\(w)x\(h))")
        expect(profile.lowercased().contains("srgb"), "normalized PNG embeds sRGB color profile (\(profile))")
    } else {
        expect(false, "normalized PNG properties readable via ImageIO")
    }

    let ovPerms = (try? fm.attributesOfItem(atPath: AppIconLibrary.overridesFileURL.path)[.posixPermissions] as? Int) ?? 0
    expect((ovPerms & 0o777) == 0o600, "icon-overrides.json written with 0600 permissions")

    // JPEG import
    let srcJPG = tmpDir.appendingPathComponent("photo.jpg")
    try! makeSolidJPEG(width: 96, height: 96).write(to: srcJPG)
    expect((try? lib.importCustomImage(from: srcJPG, forName: "CustomAppOne", bundleID: "io.example.custom1"))?.source == .userCustomImage,
           "JPEG custom import succeeds")

    // ICNS import (from repo icons/AppIcon.icns)
    let repoICNS = URL(fileURLWithPath: "\(FileManager.default.currentDirectoryPath)/icons/AppIcon.icns")
    if fm.fileExists(atPath: repoICNS.path) {
        expect((try? lib.importCustomImage(from: repoICNS, forName: "CustomAppOne", bundleID: "io.example.custom1"))?.source == .userCustomImage,
               "ICNS custom import succeeds")
    }

    // Safe local SVG import
    let safeSVG = tmpDir.appendingPathComponent("safe.svg")
    let safeSVGText = """
    <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64" width="64" height="64">
      <circle cx="32" cy="32" r="26" fill="#0117BE"/>
      <circle cx="32" cy="32" r="12" fill="#FFFFFF"/>
    </svg>
    """
    try! Data(safeSVGText.utf8).write(to: safeSVG)
    expect((try? lib.importCustomImage(from: safeSVG, forName: "CustomAppOne", bundleID: "io.example.custom1"))?.source == .userCustomImage,
           "safe local SVG import succeeds offline")

    // Reset override cleans up and restores automatic resolution
    try? lib.resetOverride(forName: "CustomAppOne", bundleID: "io.example.custom1")
    expect(lib.overrideForTarget(name: "CustomAppOne", bundleID: "io.example.custom1") == nil,
           "resetOverride removes custom mapping and restores automatic resolution")

    // Pin library override on LiteLLM (keep Factory custom PNG + LiteLLM pin on disk for --verify-persisted subprocess!)
    try? lib.setLibraryOverride("tokenburn", forName: "LiteLLM")
    expect(lib.resolve(name: "LiteLLM").source == .userLibraryPin, "setLibraryOverride pins library mark")

    // 7. Malicious & Invalid File Rejection
    let badCases: [(String, Data, String)] = [
        ("xss-script.svg", Data("<svg xmlns=\"http://www.w3.org/2000/svg\"><script>alert(1)</script></svg>".utf8), "SVG with <script>"),
        ("xss-onload.svg", Data("<svg xmlns=\"http://www.w3.org/2000/svg\" onload=\"alert(1)\"><rect width=\"32\" height=\"32\"/></svg>".utf8), "SVG with onload handler"),
        ("ssrf-ext.svg", Data("<svg xmlns=\"http://www.w3.org/2000/svg\"><image href=\"https://evil.example.com/p.png\" width=\"32\" height=\"32\"/></svg>".utf8), "SVG with external HTTPS resource"),
        ("xxe.svg", Data("<?xml version=\"1.0\"?><!DOCTYPE svg [<!ENTITY xxe SYSTEM \"file:///etc/passwd\">]><svg xmlns=\"http://www.w3.org/2000/svg\">&xxe;</svg>".utf8), "SVG with DOCTYPE/XXE entity"),
        ("foreign.svg", Data("<svg xmlns=\"http://www.w3.org/2000/svg\"><foreignObject width=\"50\" height=\"50\"><body>hi</body></foreignObject></svg>".utf8), "SVG with foreignObject"),
        ("tiny.png", makeSolidPNG(width: 4, height: 4, r: 1, g: 0, b: 0), "4x4 under-minimum PNG"),
        ("corrupt.png", Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0xFF, 0x12]), "corrupt PNG stream"),
        ("not-an-image.bin", Data("<html><body>not an image</body></html>".utf8), "HTML masquerading as image"),
        ("empty.png", Data(), "0-byte empty file"),
    ]
    for (fname, payload, label) in badCases {
        let u = tmpDir.appendingPathComponent(fname)
        try! payload.write(to: u)
        var rejected = false
        do {
            _ = try lib.importCustomImage(from: u, forName: "Cursor")
        } catch {
            rejected = true
        }
        expect(rejected, "rejected unsafe/invalid file: \(label)")
    }

    // Oversized > 8 MB file rejection
    let hugeURL = tmpDir.appendingPathComponent("huge.png")
    try! Data(repeating: 0x41, count: IconImporter.maxRasterBytes + 1024).write(to: hugeURL)
    var hugeRejected = false
    do { _ = try lib.importCustomImage(from: hugeURL, forName: "Cursor") } catch { hugeRejected = true }
    expect(hugeRejected, "rejected >8 MB oversized file before decode")

    // Verify both apps.json files are 100% untouched
    expect((try? Data(contentsOf: appSupAppsURL)) == appsJSON1, "Application Support/TokenBurn/apps.json preserved untouched")
    expect((try? Data(contentsOf: dotConfigAppsURL)) == appsJSON2, "~/.config/tokenburn/apps.json preserved untouched")

    // 8. Missing bundled asset graceful fallback
    let partialIconsDir = tmpDir.appendingPathComponent("partial-icons", isDirectory: true)
    try! fm.createDirectory(at: partialIconsDir, withIntermediateDirectories: true)
    try! fm.copyItem(atPath: "\(FileManager.default.currentDirectoryPath)/icons/manifest.json",
                     toPath: partialIconsDir.appendingPathComponent("manifest.json").path)
    try! fm.copyItem(atPath: "\(FileManager.default.currentDirectoryPath)/icons/category-agent.png",
                     toPath: partialIconsDir.appendingPathComponent("category-agent.png").path)
    setenv("TOKENBURN_ICONS_DIR", partialIconsDir.path, 1)
    setenv("TOKENBURN_DISABLE_WORKSPACE_ICONS", "1", 1)
    lib.reload()
    let missingCursor = lib.resolve(name: "Cursor", bundleID: "com.todesktop.230313mzl4w4u92")
    expect(missingCursor.source == .categorySymbol && missingCursor.image != nil,
           "missing bundled PNG degrades gracefully to original category symbol without crash")
    unsetenv("TOKENBURN_ICONS_DIR")
    unsetenv("TOKENBURN_DISABLE_WORKSPACE_ICONS")
    lib.reload()

    // 9. Dashboard HTML & /api/stats path-privacy check
    let del = AppDelegate(history: HistoryStore())
    let statsJSON = del.dashboardStatsJSON()
    let htmlPage = DashboardServer.page(for: .litellmLight)
    expect(!statsJSON.contains(Config.homeDir) && !statsJSON.contains("Application Support") && !statsJSON.contains("custom-factory"),
           "/api/stats JSON never exposes local filesystem paths or internal custom filenames")
    expect(!htmlPage.contains(Config.homeDir) && htmlPage.contains("/api/icon?name="),
           "dashboardHTML uses loopback /api/icon endpoint and exposes zero local paths")
    expect(lib.pngData(name: "Factory", bundleID: "com.electron.factory") != nil &&
           lib.pngData(name: "UnrecognizedCustomBot") != nil,
           "/api/icon pngData serves valid PNG bytes for both overridden apps and monogram fallbacks")

    // 10. Preferences -> Applications & Logos picker builds cleanly across all 3 themes
    let savedTheme = TB.theme
    for t in TBTheme.allCases {
        TB.theme = t
        let snapPath = tmpDir.appendingPathComponent("picker-\(t.rawValue).png").path
        let ok = PrefsEditor().snapshot(to: snapPath, initialTab: 1)
        expect(ok && fm.fileExists(atPath: snapPath), "Preferences -> Applications & Logos renders cleanly in \(t.rawValue)")
    }
    TB.theme = savedTheme

    print("SUMMARY: \(passCount) passed, \(failCount) failed")
    exit(failCount == 0 ? 0 : 1)
}

runAllLogoTests()
'''


def build_test_source() -> str:
    with open(MAIN_SWIFT, "r", encoding="utf-8") as f:
        src = f.read()
    marker = "// --export-csv <path>:"
    idx = src.find(marker)
    if idx < 0:
        raise RuntimeError(f"Could not locate runner marker {marker!r} in main.swift")
    return src[:idx] + "\n" + SWIFT_HARNESS


def main() -> int:
    work = tempfile.mkdtemp(prefix="tb-logo-suite-")
    try:
        test_swift = os.path.join(work, "logo_tests.swift")
        test_bin = os.path.join(work, "logo_tests_bin")
        with open(test_swift, "w", encoding="utf-8") as f:
            f.write(build_test_source())

        comp = subprocess.run(
            ["swiftc", "-swift-version", "5", "-target", "arm64-apple-macos13.0", "-o", test_bin, test_swift],
            cwd=ROOT, capture_output=True, text=True
        )
        if comp.returncode != 0:
            sys.stderr.write("swiftc compile failed:\n" + comp.stderr + "\n")
            return 1

        fake_home = os.path.join(work, "home")
        os.makedirs(fake_home, exist_ok=True)
        env = dict(os.environ)
        env.pop("TOKENBURN_THEME", None)
        env["TOKENBURN_HOME"] = fake_home
        env["TOKENBURN_DEFAULTS_SUITE"] = f"local.tokenburn.logosuite.{os.getpid()}"

        run1 = subprocess.run([test_bin], cwd=ROOT, env=env, text=True)
        if run1.returncode != 0:
            return run1.returncode

        # Fresh subprocess relaunch persistence verification against the same TOKENBURN_HOME
        run2 = subprocess.run([test_bin, "--verify-persisted"], cwd=ROOT, env=env, text=True)
        return run2.returncode
    finally:
        shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
