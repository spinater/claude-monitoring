import Cocoa
import ServiceManagement

// MARK: - Model  (source: GET /api/oauth/usage -> `limits`, the same data /usage renders)

/// resets_at: accept ISO8601 (incl. 6-digit microseconds) or epoch s/ms.
struct ResetTime: Decodable {
    let date: Date?
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let s = try? c.decode(String.self) {
            date = ResetTime.parseISO(s)
        } else if let n = try? c.decode(Double.self) {
            date = Date(timeIntervalSince1970: n > 1e12 ? n / 1000 : n)
        } else { date = nil }
    }
    /// .withFractionalSeconds only accepts 3 digits; strip fractional seconds and parse to the second.
    static func parseISO(_ s: String) -> Date? {
        let cleaned = s.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]
        return f.date(from: cleaned)
    }
}

struct ModelRef: Decodable { let display_name: String? }
struct Scope: Decodable { let model: ModelRef? }

struct Limit: Decodable {
    let kind: String            // "session" | "weekly_all" | "weekly_scoped" | ...
    let percent: Int
    let severity: String?       // "normal" | "warning" | "critical"
    let resets_at: ResetTime?
    let scope: Scope?
    let is_active: Bool?

    var label: String {
        switch kind {
        case "session":       return "Session (5h)"
        case "weekly_all":    return "Weekly"
        case "weekly_scoped": return "Weekly \(scope?.model?.display_name ?? "(scoped)")"
        default:              return kind.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }
    /// 3-band gauge color: green < 50, yellow 50–84, red ≥ 85 (or on warning/critical severity).
    var color: NSColor {
        if severity == "critical" || percent >= 85 { return NSColor(red: 0.96, green: 0.26, blue: 0.24, alpha: 1) }  // red
        if severity == "warning"  || percent >= 50 { return NSColor(red: 1.00, green: 0.80, blue: 0.15, alpha: 1) }  // yellow
        return NSColor(red: 0.30, green: 0.84, blue: 0.42, alpha: 1)                                                 // green
    }
    var resetText: String {   // popover countdown, e.g. "Resets in 3h 34m"
        guard let d = resets_at?.date else { return "" }
        let s = Int(d.timeIntervalSinceNow)
        if s <= 0 { return "Resetting now" }
        let days = s / 86400, hrs = (s % 86400) / 3600, mins = (s % 3600) / 60
        if days > 0 { return "Resets in \(days)d \(hrs)h \(mins)m" }
        if hrs > 0  { return "Resets in \(hrs)h \(mins)m" }
        return "Resets in \(mins)m"
    }
    var resetCompact: String {   // tray countdown, e.g. "3h34m" / "2d6h" / "45m"
        guard let d = resets_at?.date else { return "" }
        let s = Int(d.timeIntervalSinceNow)
        if s <= 0 { return "now" }
        let days = s / 86400, hrs = (s % 86400) / 3600, mins = (s % 3600) / 60
        if days > 0 { return "\(days)d\(hrs)h" }
        if hrs > 0  { return "\(hrs)h\(mins)m" }
        return "\(mins)m"
    }
    var resetClock: String {   // tray actual time, HH:mm
        guard let d = resets_at?.date else { return "" }
        let f = DateFormatter(); f.dateFormat = "HH:mm"
        return f.string(from: d)
    }
    var resetClockFull: String {   // popover actual time, with weekday if not today
        guard let d = resets_at?.date else { return "" }
        let f = DateFormatter(); f.dateFormat = Calendar.current.isDateInToday(d) ? "HH:mm" : "EEE HH:mm"
        return f.string(from: d)
    }
}

/// User setting: show reset as countdown vs actual clock time (default: actual time).
var useCountdown: Bool {
    get { UserDefaults.standard.bool(forKey: "useCountdown") }
    set { UserDefaults.standard.set(newValue, forKey: "useCountdown") }
}

struct Usage: Decodable { let limits: [Limit]? }

enum FetchError: Error { case noToken, auth, http(Int), badData, rateLimited(Double) }

// MARK: - Data fetch

func fetchToken() throws -> String {
    let user = ProcessInfo.processInfo.environment["USER"] ?? NSUserName()
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
    p.arguments = ["find-generic-password", "-a", user, "-w", "-s", "Claude Code-credentials"]
    let out = Pipe(); p.standardOutput = out; p.standardError = FileHandle.nullDevice
    try p.run(); p.waitUntilExit()
    let data = out.fileHandleForReading.readDataToEndOfFile()
    guard p.terminationStatus == 0,
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let oauth = obj["claudeAiOauth"] as? [String: Any],
          let token = oauth["accessToken"] as? String, !token.isEmpty
    else { throw FetchError.noToken }
    return token
}

/// Self-heal an expired OAuth token the way ai-token-monitor does: run the Claude CLI, which
/// refreshes the Keychain token as a side effect. Best-effort, bounded to 6s so a hang can't stick.
func refreshClaudeCredentials() {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    let cands = [ProcessInfo.processInfo.environment["CLAUDE_CODE_CLI"],
                 "\(home)/.local/bin/claude", "/opt/homebrew/bin/claude",
                 "/usr/local/bin/claude", "\(home)/.claude/local/claude"].compactMap { $0 }
    guard let cli = cands.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: cli)
    p.arguments = ["auth", "status", "--json"]
    p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return }
    let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
    DispatchQueue.global().asyncAfter(deadline: .now() + 6, execute: killer)
    p.waitUntilExit()
    killer.cancel()
}

/// One HTTP attempt. 429 surfaces Retry-After so the caller can back off.
func fetchUsageOnce() throws -> [Limit] {
    let token = try fetchToken()
    let base = ProcessInfo.processInfo.environment["ANTHROPIC_BASE_URL"] ?? "https://api.anthropic.com"
    var req = URLRequest(url: URL(string: "\(base)/api/oauth/usage")!)
    req.timeoutInterval = 8
    req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
    req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    req.setValue("claude-code/2.1.201", forHTTPHeaderField: "User-Agent")  // ponytail: version string, bump if it matters

    var result: Result<[Limit], Error>!
    let sem = DispatchSemaphore(value: 0)
    URLSession.shared.dataTask(with: req) { data, resp, err in
        defer { sem.signal() }
        if let err = err { result = .failure(err); return }
        let http = resp as? HTTPURLResponse
        let code = http?.statusCode ?? 0
        if code == 401 || code == 403 { result = .failure(FetchError.auth); return }
        if code == 429 {
            let secs = (http?.value(forHTTPHeaderField: "Retry-After")).flatMap { Double($0) } ?? 60
            result = .failure(FetchError.rateLimited(secs)); return
        }
        guard (200..<300).contains(code) else { result = .failure(FetchError.http(code)); return }
        guard let data = data, let u = try? JSONDecoder().decode(Usage.self, from: data)
        else { result = .failure(FetchError.badData); return }
        result = .success(u.limits ?? [])
    }.resume()
    sem.wait()
    return try result.get()
}

/// On a 401, refresh the token once via the CLI and retry.
func fetchUsage() throws -> [Limit] {
    do { return try fetchUsageOnce() }
    catch FetchError.auth {
        refreshClaudeCredentials()
        return try fetchUsageOnce()
    }
}

// MARK: - Views

/// Whole menu-bar item drawn as one image: slim colored gauge on the left, then two
/// white lines (percent over reset) perfectly centered in their own column. Rendering it
/// ourselves is the only reliable way to center the text — the button's image+title layout won't.
func trayImage(pct: Int, barColor: NSColor, reset: String) -> NSImage {
    let h: CGFloat = 20, gaugeW: CGFloat = 4, gap: CGFloat = 5, r: CGFloat = 2
    let para = NSMutableParagraphStyle(); para.alignment = .center
    let pctStr = "\(pct)%"
    let pctAttr: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 9, weight: .semibold),
        .foregroundColor: NSColor.white, .paragraphStyle: para]
    let rstAttr: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 7.5),
        .foregroundColor: NSColor.white.withAlphaComponent(0.72), .paragraphStyle: para]
    let pctSz = pctStr.size(withAttributes: pctAttr)
    let rstSz = reset.isEmpty ? .zero : reset.size(withAttributes: rstAttr)
    let textW = ceil(max(pctSz.width, rstSz.width)) + 2
    let img = NSImage(size: NSSize(width: gaugeW + gap + textW, height: h))
    img.lockFocus()
    // Gauge bar, vertically centered.
    let barH: CGFloat = 15, barY = (h - barH) / 2
    NSColor(white: 0.5, alpha: 0.30).setFill()
    NSBezierPath(roundedRect: NSRect(x: 0, y: barY, width: gaugeW, height: barH), xRadius: r, yRadius: r).fill()
    let fillH = max(0, min(barH, barH * CGFloat(pct) / 100))
    if fillH > 0 {
        barColor.setFill()
        NSBezierPath(roundedRect: NSRect(x: 0, y: barY, width: gaugeW, height: fillH), xRadius: r, yRadius: r).fill()
    }
    // Text column: two lines stacked and centered as a block (AppKit coords: y up).
    let colX = gaugeW + gap, lineGap: CGFloat = 1
    let blockH = pctSz.height + (reset.isEmpty ? 0 : rstSz.height + lineGap)
    let top = (h + blockH) / 2
    pctStr.draw(in: NSRect(x: colX, y: top - pctSz.height, width: textW, height: pctSz.height), withAttributes: pctAttr)
    if !reset.isEmpty {
        reset.draw(in: NSRect(x: colX, y: top - pctSz.height - lineGap - rstSz.height, width: textW, height: rstSz.height), withAttributes: rstAttr)
    }
    img.unlockFocus(); img.isTemplate = false
    return img
}

/// Slim segmented horizontal bar, like the /usage screen.
final class BarView: NSView {
    var pct = 0
    var color = NSColor.green
    override func draw(_ dirty: NSRect) {
        let segs = 11, gap: CGFloat = 3
        let segW = (bounds.width - gap * CGFloat(segs - 1)) / CGFloat(segs)
        let filled = Int((Double(pct) / 100 * Double(segs)).rounded())
        for i in 0..<segs {
            let rect = NSRect(x: CGFloat(i) * (segW + gap), y: 0, width: segW, height: bounds.height)
            let p = NSBezierPath(roundedRect: rect, xRadius: bounds.height / 2, yRadius: bounds.height / 2)
            (i < filled ? color : NSColor(white: 0.30, alpha: 1)).setFill()
            p.fill()
        }
    }
}

/// Flipped so we can lay out top-to-bottom with simple frames.
final class Flipped: NSView { override var isFlipped: Bool { true } }

let coffeeURL = URL(string: "https://buymeacoffee.com/spinater")!

/// coffee.JPG, from the app bundle (build.sh copies it into Resources), with a dev-run fallback.
func coffeeImage() -> NSImage? {
    if let p = Bundle.main.path(forResource: "coffee", ofType: "jpg")
            ?? Bundle.main.path(forResource: "coffee", ofType: "JPG") {
        return NSImage(contentsOfFile: p)
    }
    let cwd = FileManager.default.currentDirectoryPath
    return NSImage(contentsOfFile: "\(cwd)/coffee.JPG") ?? NSImage(contentsOfFile: "\(cwd)/coffee.jpg")
}

// MARK: - App

class AppDelegate: NSObject, NSApplicationDelegate {
    let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let popover = NSPopover()
    var timer: Timer?
    var lastUpdated: Date?           // time of last successful fetch
    var lastFetchAt: Date?           // time of last fetch attempt (for throttling)
    var lastRefreshClick: Date?      // time the user last clicked the refresh button
    var cachedLimits: [Limit] = []   // last good data — keep showing it on transient failures
    var lastError: FetchError?
    var rateLimitUntil: Date?        // honor 429 Retry-After: no API calls until this passes
    var fetchInProgress = false      // guard: never two concurrent fetches (avoids dup Keychain prompts)

    func applicationDidFinishLaunching(_ note: Notification) {
        statusItem.button?.title = "…"
        statusItem.button?.target = self
        statusItem.button?.action = #selector(togglePopover)
        popover.behavior = .transient
        popover.appearance = NSAppearance(named: .darkAqua)   // readable dark panel (#4)
        popover.contentViewController = NSViewController()
        popover.contentViewController!.view = Flipped(frame: NSRect(x: 0, y: 0, width: 328, height: 80))
        // Poll every 5 min. The /api/oauth/usage endpoint rate-limits (429) if hit too often;
        // usage numbers barely move minute-to-minute, so 5 min is plenty. ponytail: 300s is the
        // ceiling — raise cadence only if the endpoint tolerates it.
        refresh(force: true)
        timer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in self?.refresh(force: true) }
    }

    @objc func togglePopover() {
        if popover.isShown { popover.performClose(nil) }
        else if let b = statusItem.button {
            NSApp.activate(ignoringOtherApps: true)
            popover.show(relativeTo: b.bounds, of: b, preferredEdge: .minY)
            refresh(force: false)   // throttled: uses cached data if fetched recently
        }
    }

    @objc func manualRefresh() {
        lastRefreshClick = Date()   // record the click so the user sees feedback even if throttled
        refresh(force: true)
        render()                    // ensure the click time shows immediately
    }

    @objc func toggleFormat(_ sender: NSButton) {
        useCountdown = (sender.state == .on)
        render()   // redraw tray + popover with the new reset format
    }

    @objc func openCoffee() { NSWorkspace.shared.open(coffeeURL) }

    // Start-at-login via the modern login-item API (no LaunchAgent plist needed).
    var loginEnabled: Bool {
        if #available(macOS 13.0, *) { return SMAppService.mainApp.status == .enabled }
        return false
    }
    @objc func toggleLogin(_ sender: NSButton) {
        guard #available(macOS 13.0, *) else { return }
        do {
            if sender.state == .on { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
        } catch {
            sender.state = loginEnabled ? .on : .off   // revert on failure
            NSSound.beep()
        }
    }

    func refresh(force: Bool) {
        if fetchInProgress { render(); return }                                   // concurrency guard
        if let until = rateLimitUntil, Date() < until { render(); return }        // honor 429 backoff
        // Throttle so the button can't hammer the endpoint into a 429: 60s normally, but even a
        // forced click keeps a 15s floor between real API calls.
        let minGap = force ? 15.0 : 60.0
        if let t = lastFetchAt, Date().timeIntervalSince(t) < minGap { render(); return }
        lastFetchAt = Date(); fetchInProgress = true
        DispatchQueue.global(qos: .utility).async {
            let r = Result { try fetchUsage() }
            DispatchQueue.main.async {
                self.fetchInProgress = false
                switch r {
                case .success(let ls):
                    self.cachedLimits = ls; self.lastUpdated = Date()
                    self.lastError = nil; self.rateLimitUntil = nil
                case .failure(let e):
                    let fe = e as? FetchError ?? .badData
                    self.lastError = fe
                    if case .rateLimited(let secs) = fe { self.rateLimitUntil = Date().addingTimeInterval(secs) }
                }
                self.render()
            }
        }
    }

    func render() {
        // Menu bar: keep showing the last good session limit even if the latest fetch failed.
        if let s = cachedLimits.first(where: { $0.kind == "session" }) ?? cachedLimits.first {
            // White centered text, colored bar — rendered as one image for reliable centering.
            let reset = useCountdown ? s.resetCompact : s.resetClock
            statusItem.button?.attributedTitle = NSAttributedString(string: "")
            statusItem.button?.image = trayImage(pct: s.percent, barColor: s.color, reset: reset)
            statusItem.button?.imagePosition = .imageOnly
        } else {
            // No data ever fetched yet.
            statusItem.button?.image = nil
            statusItem.button?.imagePosition = .noImage
            statusItem.button?.title = "⚠"
        }
        if popover.isShown { buildPopover() }
    }

    func errorText(_ e: FetchError) -> String {
        switch e {
        case .noToken:      return "No Claude login found — sign in with Claude Code"
        case .auth:         return "Auth expired — open Claude Code to refresh"
        case .rateLimited:
            if let u = rateLimitUntil {
                let f = DateFormatter(); f.dateFormat = "h:mm:ss a"
                return "Rate limited — retrying at \(f.string(from: u))"
            }
            return "Rate limited — retrying shortly"
        default:            return "Can't reach the usage API — retrying"
        }
    }

    // Manual top-down layout (fixed width, static content) — simplest for a static panel.
    func buildPopover() {
        let W: CGFloat = 328, P: CGFloat = 16, cw = W - 2 * P
        let content = Flipped(frame: NSRect(x: 0, y: 0, width: W, height: 10))
        var y: CGFloat = P

        func text(_ s: String, _ size: CGFloat, _ c: NSColor, bold: Bool = false, align: NSTextAlignment = .left,
                  x: CGFloat = P, w: CGFloat = cw, h: CGFloat = 16) {
            let f = NSTextField(labelWithString: s)
            f.font = bold ? .boldSystemFont(ofSize: size) : .systemFont(ofSize: size)
            f.textColor = c; f.alignment = align
            f.frame = NSRect(x: x, y: y, width: w, height: h)
            content.addSubview(f)
        }

        // Header
        text("Claude Usage", 15, .white, bold: true, h: 20)
        let refreshBtn = NSButton(frame: NSRect(x: W - P - 22, y: y - 1, width: 22, height: 22))
        refreshBtn.isBordered = false
        if let sym = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "Refresh") {
            refreshBtn.image = sym; refreshBtn.contentTintColor = NSColor(white: 0.7, alpha: 1)
        } else { refreshBtn.title = "⟳" }
        refreshBtn.target = self; refreshBtn.action = #selector(manualRefresh)
        content.addSubview(refreshBtn)
        y += 22

        let df = DateFormatter(); df.dateFormat = "h:mm:ss a"
        if let u = lastUpdated {
            text("Updated \(df.string(from: u))", 11, NSColor(white: 0.55, alpha: 1), align: .right, h: 14)
        }
        y += 16
        if let c = lastRefreshClick {
            text("Last refresh clicked \(df.string(from: c))", 10, NSColor(white: 0.45, alpha: 1), align: .right, h: 13)
            y += 15
        } else { y += 4 }

        // Stale banner: last fetch failed but we still have older data to show.
        if let e = lastError, !cachedLimits.isEmpty {
            text("⚠ \(errorText(e))", 11, NSColor(red: 0.98, green: 0.72, blue: 0.35, alpha: 1), h: 14); y += 18
        }

        switch Result<[Limit], FetchError>.success(cachedLimits) {
        case .success(let limits) where !limits.isEmpty:
            for l in limits {
                // Line 1: label (left) + percent (right) — short, so they never collide.
                text(l.label, 13, NSColor(white: 0.95, alpha: 1), bold: true, w: 190)
                text("\(l.percent)%", 13, l.color, bold: true, align: .right)
                y += 19
                // Line 2 (under the percentage): always show BOTH countdown and actual time here.
                // (The tray toggle only affects the menu-bar line, not this panel.)
                if !l.resetText.isEmpty {
                    text("\(l.resetText) · \(l.resetClockFull)", 11, NSColor(white: 0.55, alpha: 1), align: .right, h: 14)
                    y += 16
                }
                let bar = BarView(frame: NSRect(x: P, y: y, width: cw, height: 7))
                bar.pct = l.percent; bar.color = l.color
                content.addSubview(bar)
                y += 7 + 18
            }
        case .success, .failure:
            // No cached data yet: show the error if we have one, else a neutral message.
            let msg = lastError.map(errorText) ?? "No active limits reported"
            text(msg, 12, NSColor(red: 0.95, green: 0.6, blue: 0.45, alpha: 1), w: cw, h: 34); y += 40
        }

        // Footer
        // Settings row: Start-at-login (left) + Countdown format (right).
        func checkbox(_ title: String, _ on: Bool, _ action: Selector) -> NSButton {
            let b = NSButton(checkboxWithTitle: title, target: self, action: action)
            b.controlSize = .small; b.font = .systemFont(ofSize: 11)
            b.contentTintColor = NSColor(white: 0.7, alpha: 1)
            b.state = on ? .on : .off; b.sizeToFit()
            return b
        }
        let login = checkbox("Start at login", loginEnabled, #selector(toggleLogin(_:)))
        login.frame = NSRect(x: P, y: y, width: login.frame.width, height: 18)
        content.addSubview(login)
        let fmt = checkbox("Countdown", useCountdown, #selector(toggleFormat(_:)))
        fmt.frame = NSRect(x: W - P - fmt.frame.width, y: y, width: fmt.frame.width, height: 18)
        content.addSubview(fmt)
        y += 26

        let quit = NSButton(frame: NSRect(x: P, y: y, width: 60, height: 22))
        quit.title = "Quit"; quit.bezelStyle = .rounded; quit.controlSize = .small
        quit.target = NSApp; quit.action = #selector(NSApplication.terminate(_:))
        content.addSubview(quit)
        y += 30

        // Buy me a coffee — the coffee.JPG image, clickable, centered.
        if let coffee = coffeeImage() {
            let iw: CGFloat = 110, ih = (iw * coffee.size.height / max(1, coffee.size.width)).rounded()
            let cap = NSTextField(labelWithString: "☕ Buy me a coffee")
            cap.font = .systemFont(ofSize: 11); cap.textColor = NSColor(white: 0.6, alpha: 1)
            cap.alignment = .center; cap.frame = NSRect(x: P, y: y, width: cw, height: 14)
            content.addSubview(cap); y += 18
            let btn = NSButton(frame: NSRect(x: (W - iw) / 2, y: y, width: iw, height: ih))
            btn.isBordered = false; btn.imageScaling = .scaleProportionallyUpOrDown
            btn.image = coffee; btn.imagePosition = .imageOnly; btn.title = ""
            btn.toolTip = "Buy me a coffee"; btn.target = self; btn.action = #selector(openCoffee)
            content.addSubview(btn); y += ih + 4
            // Clickable text link under the QR.
            let link = NSButton(title: "buymeacoffee.com/spinater", target: self, action: #selector(openCoffee))
            link.isBordered = false
            link.attributedTitle = NSAttributedString(string: "buymeacoffee.com/spinater", attributes: [
                .font: NSFont.systemFont(ofSize: 11),
                .foregroundColor: NSColor(red: 0.42, green: 0.7, blue: 1.0, alpha: 1),
                .underlineStyle: NSUnderlineStyle.single.rawValue])
            link.frame = NSRect(x: P, y: y, width: cw, height: 16)
            (link.cell as? NSButtonCell)?.alignment = .center
            content.addSubview(link); y += 20
        }
        y += P

        content.frame = NSRect(x: 0, y: 0, width: W, height: y)
        popover.contentViewController!.view = content
        popover.contentSize = NSSize(width: W, height: y)
    }
}

// MARK: - Entry point

if CommandLine.arguments.contains("--selftest") {
    // Mirrors the live `limits` shape, incl. a scoped Fable window and microsecond ISO reset.
    let sample = """
    {"limits":[
      {"kind":"session","percent":19,"severity":"normal","resets_at":"2026-07-13T13:49:59.915731+00:00","scope":null,"is_active":false},
      {"kind":"weekly_all","percent":37,"severity":"normal","resets_at":1752680399,"scope":null,"is_active":false},
      {"kind":"weekly_scoped","percent":56,"severity":"normal","resets_at":1752680399000,"scope":{"model":{"id":null,"display_name":"Fable"}},"is_active":true}
    ]}
    """.data(using: .utf8)!
    let u = try! JSONDecoder().decode(Usage.self, from: sample)
    let ls = u.limits!
    assert(ls.count == 3, "3 limits")
    assert(ls[0].label == "Session (5h)" && ls[0].percent == 19, "session")
    assert(ls[1].label == "Weekly" && ls[1].percent == 37, "weekly")
    assert(ls[2].label == "Weekly Fable" && ls[2].percent == 56, "scoped fable label")
    assert(ls[0].resets_at?.date != nil && ls[1].resets_at?.date != nil && ls[2].resets_at?.date != nil, "resets parse")
    for l in ls { print(l.label.padding(toLength: 16, withPad: " ", startingAt: 0), "\(l.percent)%".padding(toLength: 5, withPad: " ", startingAt: 0), l.resetText) }
    print("selftest OK")
    exit(0)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
