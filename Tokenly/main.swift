import AppKit
import UserNotifications

// MARK: - Model + parsers

struct Window: Codable { let percent: Double; let resetsAt: Date }
struct Usage: Codable { let fiveHour: Window?; let weekly: Window?; let updated: Date; var plan: String? = nil }

private func window(_ any: Any?, pct: String) -> Window? {
    guard let o = any as? [String: Any],
          let p = o[pct] as? Double,
          let r = o["resets_at"] as? Double else { return nil }
    return Window(percent: p, resetsAt: Date(timeIntervalSince1970: r))
}

/// ~/.claude/.usage.json = {"ts": epoch, "rate_limits": {five_hour:{used_percentage,resets_at}, seven_day:{...}}}
func parseClaude(_ data: Data) -> Usage? {
    guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let rl = o["rate_limits"] as? [String: Any] else { return nil }
    let f = window(rl["five_hour"], pct: "used_percentage")
    let w = window(rl["seven_day"], pct: "used_percentage")
    if f == nil && w == nil { return nil }
    return Usage(fiveHour: f, weekly: w, updated: Date(timeIntervalSince1970: o["ts"] as? Double ?? 0))
}

/// Newest valid `payload.rate_limits` line wins; truncated/non-matching lines are skipped.
func parseCodex(lines: [String], updated: Date) -> Usage? {
    for line in lines.reversed() {
        guard let d = line.data(using: .utf8),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let p = o["payload"] as? [String: Any],
              let rl = p["rate_limits"] as? [String: Any] else { continue }
        let f = window(rl["primary"], pct: "used_percent")
        let w = window(rl["secondary"], pct: "used_percent")
        if f == nil && w == nil { continue }
        return Usage(fiveHour: f, weekly: w, updated: updated, plan: rl["plan_type"] as? String)
    }
    return nil
}

/// Newest session files by mtime (path dates lie for resumed sessions); read only the tail.
func loadCodex(root: URL) -> Usage? {
    let keys: [URLResourceKey] = [.contentModificationDateKey]
    guard let en = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys) else { return nil }
    var files: [(URL, Date)] = []
    for case let u as URL in en where u.pathExtension == "jsonl" {
        files.append((u, (try? u.resourceValues(forKeys: Set(keys)))?.contentModificationDate ?? .distantPast))
    }
    for (url, mtime) in files.sorted(by: { $0.1 > $1.1 }).prefix(30) { // limit-reached sessions carry no windows, so look past a run of them
        guard let h = try? FileHandle(forReadingFrom: url) else { continue }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        try? h.seek(toOffset: size > 1_000_000 ? size - 1_000_000 : 0) // ponytail: tail only; first partial line is skipped as malformed
        guard let data = try? h.readToEnd(), let s = String(data: data, encoding: .utf8) else { continue }
        if let u = parseCodex(lines: s.components(separatedBy: "\n"), updated: mtime) { return u }
    }
    return nil
}

// MARK: - Formatting

func pctText(_ w: Window?, now: Date) -> String {
    guard let w = w else { return "—" }
    return w.resetsAt < now ? "0%" : "\(Int(w.percent.rounded()))%"
}

func label(_ u: Usage?, now: Date) -> String { pctText(u?.fiveHour, now: now) }

func remaining(_ d: Date, now: Date) -> String {
    let s = Int(d.timeIntervalSince(now))
    if s <= 0 { return "reset" }
    let (days, h, m) = (s / 86400, s % 86400 / 3600, s % 3600 / 60)
    if days > 0 { return "\(days)d \(h)h" }
    return h > 0 ? "\(h)h \(m)m" : "\(m)m"
}

func bar(_ percent: Double, cells: Int = 10) -> String {
    let n = max(0, min(cells, Int((percent / 100 * Double(cells)).rounded())))
    return String(repeating: "▰", count: n) + String(repeating: "▱", count: cells - n)
}

func row(_ name: String, _ w: Window?, now: Date) -> String {
    guard let w = w else { return "\(name)  \(bar(0))  —" }
    let past = w.resetsAt < now
    return "\(name)  \(bar(past ? 0 : w.percent))  \(pctText(w, now: now)) — " + (past ? "reset" : "resets in \(remaining(w.resetsAt, now: now))")
}

// MARK: - Sign-in needed

let signInNote = "sign in needed"   // a live source's note when its CLI has no login
/// What the official CLIs print when they have no login.
func saysSignIn(_ s: String) -> Bool {
    let t = s.lowercased()
    return ["sign in", "authentication required", "not logged in"].contains { t.contains($0) }
}

func barText(_ u: Usage?, needsLogin: Bool, now: Date) -> String { needsLogin ? "login" : label(u, now: now) }

/// The grey line under each tool in the dropdown.
/// A lost login always shows, even over numbers fetched before it was lost; other notes only when live data is missing.
func infoText(source: String, updated: String?, note: String, onLive: Bool = false, primer: String?) -> String {
    if note == signInNote { return "⚠ Sign in needed — use the button below" }
    var info = updated.map { "\(source) · updated \($0)" } ?? "no data yet"
    if !onLive && !note.isEmpty { info += " · live: \(note)" }
    if let p = primer { info += " · " + p }
    return info
}

/// (CLI, button title, its own login command). The button runs the command in Terminal; the sign-in itself is the user's.
/// One missed poll stays quiet; once the numbers shown are over 3 minutes old the row says why live failed.
func stillCurrent(_ u: Usage?, onLive: Bool, now: Date) -> Bool { onLive && u.map { now.timeIntervalSince($0.updated) < 180 } == true }
let logins: [(tool: String, title: String, args: [String])] = [
    ("claude", "Sign in to Claude Code…", ["auth", "login"]),
    ("codex", "Sign in to Codex…", ["login"]),
    ("agy", "Sign in to Antigravity…", ["login"]),
]

func loginScript(bin: URL, args: [String]) -> String {
    func q(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: #"'\''"#) + "'" }
    return "#!/bin/zsh\nexport PATH=\(q(bin.deletingLastPathComponent().path)):/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin\n\(q(bin.path)) \(args.joined(separator: " "))\n"
}

// MARK: - Menu-bar progress image

struct BarSeg { let tag: String; let percent: Double?; let weekly: Double?; let text: String; let stale: Bool; var warn = false }

let color5h = NSColor.systemGreen, colorWeek = NSColor.systemPurple
/// Fixed color per window; red once a window is nearly used up (>= 90%).
func barColor(_ p: Double, base: NSColor) -> NSColor { p >= 90 ? .systemRed : base }

/// One row per tool, stacked: "C ▬▬▬▭▭ 42%" over "X ▬▭▭▭▭ 7%"; dynamic colors follow light/dark menu bar.
func barImage(_ segs: [BarSeg]) -> NSImage {
    let font = NSFont.systemFont(ofSize: 9.5, weight: .semibold)
    let barW: CGFloat = 40, gap: CGFloat = 4, h: CGFloat = 22
    let rowH = h / CGFloat(max(1, segs.count))
    func size(_ s: String) -> CGSize { (s as NSString).size(withAttributes: [.font: font]) }
    let tagW = segs.map { size($0.tag).width }.max() ?? 0
    let textW = max(size("100%").width, size("login").width) // fixed column so bars line up
    let total = tagW + gap + barW + gap + textW
    return NSImage(size: NSSize(width: ceil(total), height: h), flipped: false) { _ in
        for (i, s) in segs.enumerated() {
            let y0 = h - CGFloat(i + 1) * rowH, alpha: CGFloat = s.stale ? 0.5 : 1
            func text(_ t: String, at x: CGFloat, color: NSColor = NSColor.labelColor.withAlphaComponent(alpha)) {
                (t as NSString).draw(at: NSPoint(x: x, y: y0 + (rowH - size(t).height) / 2), withAttributes: [.font: font, .foregroundColor: color])
            }
            text(s.tag, at: 0)
            // two thin bars per row: 5h on top, week below
            func drawBar(_ p: Double?, base: NSColor, y: CGFloat, height: CGFloat) {
                let track = NSRect(x: tagW + gap, y: y, width: barW, height: height)
                NSColor.labelColor.withAlphaComponent(0.25 * alpha).setFill()
                NSBezierPath(roundedRect: track, xRadius: height / 2, yRadius: height / 2).fill()
                if let p = p, p > 0 {
                    var f = track; f.size.width = max(height, barW * CGFloat(min(p, 100)) / 100)
                    barColor(p, base: base).withAlphaComponent(alpha).setFill()
                    NSBezierPath(roundedRect: f, xRadius: height / 2, yRadius: height / 2).fill()
                }
            }
            drawBar(s.percent, base: color5h, y: y0 + rowH / 2 + 0.5, height: 4)
            drawBar(s.weekly, base: colorWeek, y: y0 + rowH / 2 - 4, height: 3.5)
            if s.warn { text(s.text, at: tagW + gap + barW + gap, color: .systemOrange) } else { text(s.text, at: tagW + gap + barW + gap) }
        }
        return true
    }
}

// MARK: - Dropdown meter row (same bars as the menu-bar image)

final class MeterRow: NSView {
    let label: String, base: NSColor
    var percent: Double? { didSet { needsDisplay = true } }
    var pct = "—" { didSet { needsDisplay = true } }
    var reset = "" { didSet { needsDisplay = true } }
    init(label: String, base: NSColor) {
        self.label = label; self.base = base
        super.init(frame: NSRect(x: 0, y: 0, width: 320, height: 22))
    }
    required init?(coder: NSCoder) { fatalError() }
    func set(_ w: Window?, now: Date) {
        let past = w.map { $0.resetsAt < now } ?? false
        percent = w.map { past ? 0 : $0.percent }
        pct = pctText(w, now: now)
        reset = w == nil ? "no data" : past ? "reset" : "resets in \(remaining(w!.resetsAt, now: now))"
    }
    override func draw(_ r: NSRect) {
        func text(_ t: String, x: CGFloat, color: NSColor, weight: NSFont.Weight = .regular) {
            let a: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11, weight: weight), .foregroundColor: color]
            let h = (t as NSString).size(withAttributes: a).height
            (t as NSString).draw(at: NSPoint(x: x, y: (bounds.height - h) / 2), withAttributes: a)
        }
        text(label, x: 14, color: .labelColor, weight: .medium)
        let track = NSRect(x: 48, y: (bounds.height - 6) / 2, width: 110, height: 6)
        NSColor.labelColor.withAlphaComponent(0.2).setFill()
        NSBezierPath(roundedRect: track, xRadius: 3, yRadius: 3).fill()
        if let p = percent, p > 0 {
            var f = track; f.size.width = max(6, track.width * CGFloat(min(p, 100)) / 100)
            barColor(p, base: base).setFill()
            NSBezierPath(roundedRect: f, xRadius: 3, yRadius: 3).fill()
        }
        text(pct, x: 166, color: .labelColor, weight: .semibold)
        text(reset, x: 204, color: .secondaryLabelColor)
    }
}

/// Plain text line as a view so it can be updated while the menu is open.
final class TextRow: NSView {
    var text: String { didSet { needsDisplay = true } }
    var warn = false { didSet { needsDisplay = true } }
    let bold: Bool
    init(_ text: String, bold: Bool = false) {
        self.text = text; self.bold = bold
        super.init(frame: NSRect(x: 0, y: 0, width: 320, height: 20))
    }
    required init?(coder: NSCoder) { fatalError() }
    override func draw(_ r: NSRect) {
        let a: [NSAttributedString.Key: Any] = [
            .font: bold ? NSFont.boldSystemFont(ofSize: 13) : NSFont.systemFont(ofSize: 11),
            .foregroundColor: warn ? NSColor.systemOrange : bold ? NSColor.labelColor : NSColor.secondaryLabelColor]
        let h = (text as NSString).size(withAttributes: a).height
        (text as NSString).draw(at: NSPoint(x: 14, y: (bounds.height - h) / 2), withAttributes: a)
    }
}

// MARK: - Live Claude usage (works from VS Code / Desktop / CLI)

func isoDate(_ s: String) -> Date? {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let d = f.date(from: s) { return d }
    f.formatOptions = [.withInternetDateTime]
    return f.date(from: s.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression))
}

/// GET api/oauth/usage -> {"five_hour":{"utilization":37.0,"resets_at":"ISO"},"seven_day":{...},...}
func parseClaudeAPI(_ data: Data, now: Date) -> Usage? {
    guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
    func w(_ k: String) -> Window? {
        guard let d = o[k] as? [String: Any], let u = d["utilization"] as? Double,
              let r = d["resets_at"] as? String, let date = isoDate(r) else { return nil }
        return Window(percent: u, resetsAt: date)
    }
    let f = w("five_hour"), wk = w("seven_day")
    if f == nil && wk == nil { return nil }
    // Between windows Claude reports no 5h window until the next message: it hasn't started, so report it as over (0%), like Codex.
    return Usage(fiveHour: f ?? Window(percent: 0, resetsAt: now.addingTimeInterval(-1)), weekly: wk, updated: now)
}

/// `codex app-server` account/rateLimits/read reply. An unused 5h window slides (reset = now + 5h): it hasn't started, so report it as over.
func parseCodexLive(_ data: Data, now: Date) -> Usage? {
    guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let rl = (o["result"] as? [String: Any])?["rateLimits"] as? [String: Any] else { return nil }
    func w(_ k: String, sliding: Bool) -> Window? {
        guard let d = rl[k] as? [String: Any], let p = d["usedPercent"] as? Double, let r = d["resetsAt"] as? Double else { return nil }
        let mins = d["windowDurationMins"] as? Double ?? 0
        let unstarted = sliding && p == 0 && mins > 0 && r - now.timeIntervalSince1970 >= mins * 60 - 60
        return Window(percent: p, resetsAt: unstarted ? now.addingTimeInterval(-1) : Date(timeIntervalSince1970: r))
    }
    let f = w("primary", sliding: true), wk = w("secondary", sliding: false)
    return f == nil && wk == nil ? nil : Usage(fiveHour: f, weekly: wk, updated: now, plan: rl["planType"] as? String)
}

/// Asks the official Codex CLI for the account's current limits (same data as /status). Uses no quota; Codex handles its own login.
func readCodexLive(timeout: TimeInterval = 20) -> (Usage?, String) {
    guard let bin = findBinary("codex") else { return (nil, "codex not found") }
    let p = cliProcess(bin, ["app-server"])
    let input = Pipe(), output = Pipe()
    p.standardInput = input; p.standardOutput = output; p.standardError = FileHandle.nullDevice
    let done = DispatchSemaphore(value: 0), lock = NSLock()
    var buffer = Data(), reply: Data?
    output.fileHandleForReading.readabilityHandler = { h in
        let chunk = h.availableData
        lock.lock(); defer { lock.unlock() }
        if chunk.isEmpty { h.readabilityHandler = nil; done.signal(); return }
        buffer.append(chunk)
        while let nl = buffer.firstIndex(of: 10) {
            let line = Data(buffer[buffer.startIndex..<nl]); buffer.removeSubrange(buffer.startIndex...nl)
            if let o = try? JSONSerialization.jsonObject(with: line) as? [String: Any], o["id"] as? Int == 1 { reply = line; done.signal() }
        }
    }
    do { try p.run() } catch { return (nil, "could not start codex") }
    let requests = #"""
    {"method":"initialize","id":0,"params":{"clientInfo":{"name":"tokenly","title":"Tokenly","version":"1.0"}}}
    {"method":"initialized","params":{}}
    {"method":"account/rateLimits/read","id":1}

    """#
    try? input.fileHandleForWriting.write(contentsOf: Data(requests.utf8))
    let timedOut = done.wait(timeout: .now() + timeout) == .timedOut
    output.fileHandleForReading.readabilityHandler = nil
    p.terminate()
    lock.lock(); defer { lock.unlock() }
    guard let r = reply else { return (nil, timedOut ? "timeout" : "no reply") }
    let u = parseCodexLive(r, now: Date())
    return (u, u == nil ? "unexpected reply" : "")
}

let agyGroups = [("gemini", "agy · Gemini"), ("3p", "agy · Claude/GPT")]   // (bucket id prefix, title)

/// `agy -p /usage --output-format json` reply. Nil for anything else, including a model answering the text as a prompt.
func parseAgy(_ data: Data, now: Date) -> [String: Usage]? {
    guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any], o["num_turns"] as? Int == 0,
          let cmd = o["command"] as? [String: Any], cmd["name"] as? String == "usage",
          let groups = (cmd["data"] as? [String: Any])?["groups"] as? [[String: Any]] else { return nil }
    var result: [String: Usage] = [:]
    for b in groups.flatMap({ $0["buckets"] as? [[String: Any]] ?? [] }) {
        guard let id = b["id"] as? String, let dash = id.lastIndex(of: "-"), let kind = b["window"] as? String,
              let left = b["remaining_fraction"] as? Double,
              let r = b["reset_time"] as? String, let reset = isoDate(r) else { continue }
        let key = String(id[..<dash]), length: TimeInterval = kind == "5h" ? 5 * 3600 : 7 * 86400
        let unstarted = left >= 1 && reset.timeIntervalSince(now) >= length - 60   // unused windows slide, like Codex
        let w = Window(percent: (1 - left) * 100, resetsAt: unstarted ? now.addingTimeInterval(-1) : reset)
        let old = result[key]
        result[key] = Usage(fiveHour: kind == "5h" ? w : old?.fiveHour, weekly: kind == "5h" ? old?.weekly : w, updated: now)
    }
    return result.isEmpty ? nil : result
}

/// The official CLI's own usage commands: no tokens used. `--log-file /dev/null` so polling doesn't pile up log files.
/// `spentQuota` = the CLI treated the text as a prompt, so we must not ask again.
func readAgyLive(timeout: TimeInterval = 70) -> (usage: [String: Usage]?, note: String, spentQuota: Bool) {
    guard findBinary("agy") != nil else { return (nil, "agy not found", false) }
    func spent(_ data: Data) -> Bool { ((try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["num_turns"] as? Int ?? 0) > 0 }
    // `agy usage` answers within a second when signed out; print mode would wait a minute for a browser login.
    if let r = cliOutput("agy", ["--log-file", "/dev/null", "usage", "--json"], timeout: 20) {
        if let u = parseAgy(r.data, now: Date()) { return (u, "", false) }
        if spent(r.data) { return (nil, "update agy (no /usage)", true) }
        if r.status != 0, saysSignIn(r.err) { return (nil, signInNote, false) }
    }
    // older agy, or a reply shape we don't know: the print-mode slash command
    guard let r = cliOutput("agy", ["-p", "/usage", "--output-format", "json", "--print-timeout", "40s", "--log-file", "/dev/null"], timeout: timeout)
    else { return (nil, "no reply", false) }
    if let u = parseAgy(r.data, now: Date()) { return (u, "", false) }
    if spent(r.data) { return (nil, "update agy (no /usage)", true) }
    if saysSignIn(r.err) { return (nil, signInNote, false) }
    return (nil, r.status == 0 ? "unexpected reply" : "exit \(r.status)", false)
}

/// Output of a short CLI query; nil if it is missing, cannot start or times out.
func cliOutput(_ name: String, _ args: [String], timeout: TimeInterval) -> (data: Data, err: String, status: Int32)? {
    guard let bin = findBinary(name) else { return nil }
    let p = cliProcess(bin, args), out = Pipe(), err = Pipe()
    p.standardOutput = out; p.standardError = err; p.standardInput = FileHandle.nullDevice
    let done = DispatchSemaphore(value: 0)
    p.terminationHandler = { _ in done.signal() }
    do { try p.run() } catch { return nil }
    if done.wait(timeout: .now() + timeout) == .timedOut { p.terminate(); return nil }
    // ponytail: replies are a few KB, below the pipe buffer
    return (out.fileHandleForReading.readDataToEndOfFile(), String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self), p.terminationStatus)
}

/// `claude auth status --json`. Only the two plan fields are read; the reply also holds account details we ignore.
func parseClaudePlan(_ data: Data) -> String? {
    guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
    return [o["planTier"], o["subscriptionType"]].compactMap { $0 as? String }.first { !$0.isEmpty }
}

func readClaudePlan() -> String? { cliOutput("claude", ["auth", "status", "--json"], timeout: 30).flatMap { parseClaudePlan($0.data) } }

/// "Claude", "max_5x" -> "Claude · Max 5x"
func title(_ name: String, plan: String?) -> String {
    guard let p = plan?.replacingOccurrences(of: "_", with: " "), !p.isEmpty else { return name }
    return "\(name) · \(p.prefix(1).uppercased() + p.dropFirst())"
}

/// The keychain entry also holds other things (MCP logins), so it can exist without a Claude login in it.
func parseCredentials(_ data: Data) -> (token: String, expires: Date)? {
    guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let c = o["claudeAiOauth"] as? [String: Any], let t = c["accessToken"] as? String, !t.isEmpty else { return nil }
    return (t, (c["expiresAt"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) } ?? .distantFuture)
}

/// Claude Code's own login token. Read by this app at runtime (macOS asks you to allow it); never logged or stored.
/// On failure the note says why, so the dropdown can tell "sign in" apart from "allow keychain access".
func readKeychainToken() -> (creds: (token: String, expires: Date)?, note: String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
    p.arguments = ["find-generic-password", "-s", "Claude Code-credentials", "-w"]
    let out = Pipe(); p.standardOutput = out; p.standardError = Pipe()
    do { try p.run() } catch { return (nil, "no keychain access") }
    let data = out.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    if p.terminationStatus == 44 { return (nil, signInNote) }   // errSecItemNotFound
    guard p.terminationStatus == 0 else { return (nil, "no keychain access") }
    guard let c = parseCredentials(data) else { return (nil, signInNote) }
    return (c, "")
}

/// Throttled (default 60s) so the 5s UI refresh never hammers the source; `fetch` runs off the main thread.
class LiveSource<Value> {
    private let q = DispatchQueue(label: "tokenly.live")
    private var busy = false, last = Date.distantPast        // main only
    private(set) var latest: Value?, note = ""                // main only
    func expedite() { last = .distantPast }                   // poll again on the next tick
    init(restored: Value? = nil) { latest = restored }       // a reading kept from the last run, shown until the first answer

    func fetch() -> (Value?, String) { (nil, "") }
    func poll(every: TimeInterval = 60, done: @escaping () -> Void) {
        guard !busy, Date().timeIntervalSince(last) >= every else { return }
        busy = true; last = Date()
        q.async {
            let (usage, note) = self.fetch()
            DispatchQueue.main.async {
                self.busy = false; self.note = note
                if let u = usage { self.latest = u }
                done()
            }
        }
    }
}

final class AgyLive: LiveSource<[String: Usage]> {
    private var stopped = false   // fetch queue only
    override func fetch() -> ([String: Usage]?, String) {
        if stopped { return (nil, "update agy (no /usage)") }
        let r = readAgyLive()
        stopped = r.spentQuota
        return (r.usage, r.note)
    }
}

final class CodexLive: LiveSource<Usage> {
    override func fetch() -> (Usage?, String) {
        let (u, note) = readCodexLive()
        if u == nil, let r = cliOutput("codex", ["login", "status"], timeout: 15), r.status != 0 { return (nil, signInNote) }
        return (u, note)
    }
}

/// A rate-limited endpoint stays limited if we keep asking, so wait before the next try.
// ponytail: fixed 5 min; use the server's Retry-After (already shown in the note) if this proves too short or too long
func claudePollEvery(note: String, normal: TimeInterval) -> TimeInterval { note.hasPrefix("HTTP 429") ? max(normal, 300) : normal }

/// Claude Code renews its saved login only when it runs; Tokenly never renews it itself.
let loginExpiredNote = "CLI login expired"

final class ClaudeLive: LiveSource<Usage> {
    private static let savedKey = "lastClaudeLive"   // the last live reading, so a restart doesn't blank the numbers
    private var token: String?, expires = Date.distantPast   // fetch queue only
    init() { super.init(restored: UserDefaults.standard.data(forKey: Self.savedKey).flatMap { try? JSONDecoder().decode(Usage.self, from: $0) }) }
    override func fetch() -> (Usage?, String) {
        var note = "", usage: Usage?
        if self.token == nil || self.expires < Date() {
            let k = readKeychainToken()
            if let c = k.creds { (self.token, self.expires) = (c.token, c.expires) } else { self.token = nil; note = k.note }
        }
        if let t = self.token, self.expires > Date() {
            var req = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage")!, timeoutInterval: 10)
            req.setValue("Bearer \(t)", forHTTPHeaderField: "Authorization")
            req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
            req.setValue("Tokenly/1.0", forHTTPHeaderField: "User-Agent")
            let sem = DispatchSemaphore(value: 0)
            URLSession.shared.dataTask(with: req) { data, resp, err in
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if code == 200, let d = data { usage = parseClaudeAPI(d, now: Date()); if usage == nil { note = "unexpected reply" } }
                else {
                    note = err != nil ? "offline" : "HTTP \(code)"; if code == 401 || code == 403 { self.token = nil }
                    if code == 429, let wait = (resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After") { note += ", retry after \(wait.prefix(30))" }
                }
                sem.signal()
            }.resume()
            sem.wait()
            if let u = usage, let d = try? JSONEncoder().encode(u) { UserDefaults.standard.set(d, forKey: Self.savedKey) }
        } else if note.isEmpty { note = loginExpiredNote }
        return (usage, note)
    }
}

// MARK: - Auto-start: begin a new 5h window by sending one tiny message through the official CLI

/// Prime only when we positively know the 5h window is over: data present + fresh, window gone or past its reset,
/// not within 4h of our last successful prime (that window cannot have ended), not within 10 min of the last attempt.
/// `needsFive`: for a source that always lists its windows (agy), a missing 5h window means the account has none to start.
/// `loginExpired`: the CLI's saved login ran out (e.g. after a long sleep), so no live data can come back until the CLI runs;
/// the message renews it. Sent without knowing the window, under the same spacing.
func shouldPrime(enabled: Bool, usage: Usage?, fresh: Bool, now: Date, lastSuccess: Date, lastAttempt: Date, running: Bool, needsFive: Bool = false, loginExpired: Bool = false) -> Bool {
    // 4h, not 5h: Claude's window starts on the hour, so it can end up to an hour before "5h after our message". No window ends sooner than 4h.
    guard enabled, !running, now.timeIntervalSince(lastSuccess) >= 4 * 3600, now.timeIntervalSince(lastAttempt) >= 600 else { return false }
    if loginExpired { return true }
    guard fresh, let u = usage else { return false }
    if needsFive && u.fiveHour == nil { return false }
    if let w = u.fiveHour, w.resetsAt >= now { return false }
    if let w = u.weekly, w.percent >= 100, w.resetsAt >= now { return false } // the message would only fail
    return true
}

func findBinary(_ name: String) -> URL? {
    let h = NSHomeDirectory(), fm = FileManager.default
    var dirs = ["\(h)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"]
    dirs += ((try? fm.contentsOfDirectory(atPath: "\(h)/.nvm/versions/node")) ?? []).map { "\(h)/.nvm/versions/node/\($0)/bin" }
    return dirs.map { URL(fileURLWithPath: $0).appendingPathComponent(name) }.first { fm.isExecutableFile(atPath: $0.path) }
}

/// launchd gives apps a bare PATH, so node's dir is added. Runs from the temp dir (no project context).
func cliProcess(_ bin: URL, _ args: [String]) -> Process {
    let p = Process(); p.executableURL = bin; p.arguments = args
    p.currentDirectoryURL = URL(fileURLWithPath: NSTemporaryDirectory())
    var env = ProcessInfo.processInfo.environment
    env["PATH"] = "\(bin.deletingLastPathComponent().path):/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
    p.environment = env
    return p
}

/// Runs the CLI once. Returns nil on success, else a short reason.
func runCLI(_ name: String, _ args: [String], timeout: TimeInterval = 120) -> String? {
    guard let bin = findBinary(name) else { return "\(name) not found" }
    let p = cliProcess(bin, args)
    p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice; p.standardInput = FileHandle.nullDevice
    let done = DispatchSemaphore(value: 0)
    p.terminationHandler = { _ in done.signal() }
    do { try p.run() } catch { return "could not start" }
    if done.wait(timeout: .now() + timeout) == .timedOut { p.terminate(); return "timeout" }
    return p.terminationStatus == 0 ? nil : "exit \(p.terminationStatus)"
}

/// `agy models` lists "id<TAB>title" lines. Model names change between releases, so pick at run time.
func cheapestAgyModel(_ listing: String) -> String? {
    listing.split(separator: "\n").compactMap { $0.split(separator: "\t").first.map(String.init) }
        .first { $0.hasSuffix("-low") && !$0.contains(" ") }   // ponytail: first "-low" id; rank tiers if agy ever lists several families
}

final class Primer {
    var needsFive = false, extraArgs: () -> [String] = { [] }   // extraArgs runs off the main thread, just before the message
    let name: String, tool: String, args: [String]
    var lastAttempt = Date.distantPast, running = false, failure = ""
    var onEvent: ((String, Bool) -> Void)?   // (message, loud)
    init(name: String, tool: String, args: [String]) { self.name = name; self.tool = tool; self.args = args }
    var enabled: Bool {
        get { UserDefaults.standard.bool(forKey: "auto" + name) }
        set { UserDefaults.standard.set(newValue, forKey: "auto" + name) }
    }
    var lastSuccess: Date { Date(timeIntervalSince1970: UserDefaults.standard.double(forKey: "primed" + name)) } // persisted: survives restarts

    func maybe(usage: Usage?, fresh: Bool, now: Date, loginExpired: Bool = false, done: @escaping () -> Void) {
        guard shouldPrime(enabled: enabled, usage: usage, fresh: fresh, now: now, lastSuccess: lastSuccess, lastAttempt: lastAttempt, running: running, needsFive: needsFive, loginExpired: loginExpired) else { return }
        running = true; lastAttempt = now
        DispatchQueue.global().async {
            let err = runCLI(self.tool, self.args + self.extraArgs())
            DispatchQueue.main.async {
                self.running = false
                if let e = err {
                    if e != self.failure { self.onEvent?("\(self.name) auto-start failed: \(e)", true) }   // once per distinct failure
                    self.failure = e
                } else {
                    self.failure = ""
                    UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "primed" + self.name)
                    self.onEvent?("\(self.name): new 5h window started", false)
                }
                done()
            }
        }
    }

    func status() -> String {
        if running { return "starting window…" }
        if !failure.isEmpty { return "auto-start failed: \(failure)" }
        let f = DateFormatter(); f.dateFormat = "HH:mm"
        return lastSuccess.timeIntervalSince1970 > 0 ? "primed \(f.string(from: lastSuccess))" : "auto-start on"
    }
}

// MARK: - Alerts

let alertLevels = [95, 80]

/// Highest alert level reached that has not fired yet in this window (caller marks it and all lower levels as fired).
func nextAlert(percent: Double, fired: Set<Int>) -> Int? { alertLevels.first { percent >= Double($0) && !fired.contains($0) } }

/// Per-window watcher (tool + "5h"/"week"): threshold alerts once per window + one "window reset" when a window ends.
final class Alerts {
    private var end: [String: Date] = [:], fired: [String: Set<Int>] = [:]
    func update(_ name: String, _ label: String, _ w: Window?, now: Date, notify: (String, Bool) -> Void) {
        let key = "\(name)|\(label)"
        guard let w = w, w.resetsAt > now else {   // no active window
            if let e = end[key], e <= now { notify("\(name): \(label) window reset", false); end[key] = nil; fired[key] = [] }
            return
        }
        if let e = end[key], abs(e.timeIntervalSince(w.resetsAt)) > 120 { notify("\(name): \(label) window reset", false); fired[key] = [] } // new window seen directly
        end[key] = w.resetsAt
        if let t = nextAlert(percent: w.percent, fired: fired[key] ?? []) {
            fired[key, default: []].formUnion(alertLevels.filter { $0 <= t })
            notify("\(name): \(label) at \(Int(w.percent.rounded()))% — resets in \(remaining(w.resetsAt, now: now))", t >= 95)
        }
    }
}

/// Banner always; sound only when `loud` (95% alerts and failures). Routine events stay silent so night-time auto-start never wakes you.
func notify(_ title: String, _ body: String, loud: Bool = false) {
    guard Bundle.main.bundleIdentifier != nil else { return }   // needs the .app bundle
    let c = UNMutableNotificationContent(); c.title = title; c.body = body; c.sound = loud ? .default : nil
    UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
}

// MARK: - Self-check

func selftest() {
    var failed = false
    func check(_ ok: Bool, _ msg: String) { if !ok { print("FAIL: \(msg)"); failed = true } }
    let now = Date(timeIntervalSince1970: 1_795_000_000)
    let ev = #"{"type":"event_msg","payload":{"type":"token_count","rate_limits":{"primary":{"used_percent":6.0,"window_minutes":300,"resets_at":1795415302},"secondary":{"used_percent":7.0,"window_minutes":10080,"resets_at":1795757096}}}}"#
    let noRL = #"{"type":"event_msg","payload":{"type":"other"}}"#

    let a = parseCodex(lines: [noRL, ev, #"{"type":"ev"#], updated: now)
    check(a?.fiveHour?.percent == 6.0, "codex 5h = 6.0 (skips truncated last line)")
    check(a?.weekly?.percent == 7.0, "codex weekly = 7.0")
    check(parseCodex(lines: [noRL, "garbage"], updated: now) == nil, "codex without rate_limits -> nil")

    let c = parseClaude(#"{"ts":1795000000,"rate_limits":{"five_hour":{"used_percentage":42.4,"resets_at":1795415302},"seven_day":{"used_percentage":9,"resets_at":1795757096}}}"#.data(using: .utf8)!)
    check(c?.fiveHour?.percent == 42.4 && c?.weekly?.percent == 9, "claude parse")
    check(parseClaude(#"{"ts":1,"rate_limits":null}"#.data(using: .utf8)!) == nil, "claude null -> nil")

    check(label(a, now: now) == "6%", "label 6.0 -> 6%")
    check(label(nil, now: now) == "—", "label nil -> dash")
    let past = Usage(fiveHour: Window(percent: 88, resetsAt: now.addingTimeInterval(-5)), weekly: nil, updated: now)
    check(label(past, now: now) == "0%", "label past reset -> 0%")
    check(remaining(now.addingTimeInterval(7800), now: now) == "2h 10m", "remaining 2h 10m")

    check(bar(42) == "▰▰▰▰▱▱▱▱▱▱", "bar 42% -> 4 of 10 cells")
    check(bar(0) == "▱▱▱▱▱▱▱▱▱▱" && bar(150) == "▰▰▰▰▰▰▰▰▰▰", "bar clamps 0..100")
    check(row("5h", nil, now: now) == "5h  ▱▱▱▱▱▱▱▱▱▱  —", "row without data")

    let api = parseClaudeAPI(#"{"five_hour":{"utilization":37.0,"resets_at":"2026-11-25T10:00:00.123456+00:00"},"seven_day":{"utilization":12,"resets_at":"2026-11-30T10:00:00Z"},"seven_day_opus":null}"#.data(using: .utf8)!, now: now)
    check(api?.fiveHour?.percent == 37.0 && api?.weekly?.percent == 12, "api percents")
    check(abs((api?.weekly?.resetsAt.timeIntervalSince(api!.fiveHour!.resetsAt) ?? 0) - 432000) < 1, "api reset dates parse (fractional + plain)")
    check(parseClaudeAPI(#"{"five_hour":null,"seven_day":null}"#.data(using: .utf8)!, now: now) == nil, "api all null -> nil")
    // between windows Claude reports no 5h window at all: that is "not started" (0%), not missing data
    let between = parseClaudeAPI(#"{"five_hour":null,"seven_day":{"utilization":66,"resets_at":"2026-11-30T10:00:00Z"}}"#.data(using: .utf8)!, now: now)
    check(between?.fiveHour.map { $0.percent == 0 && $0.resetsAt < now } == true && label(between, now: now) == "0%", "api: no 5h window -> 0%, over")

    let idle = Usage(fiveHour: Window(percent: 50, resetsAt: now.addingTimeInterval(-60)), weekly: nil, updated: now)
    let busy = Usage(fiveHour: Window(percent: 50, resetsAt: now.addingTimeInterval(600)), weekly: nil, updated: now)
    let noFive = Usage(fiveHour: nil, weekly: Window(percent: 5, resetsAt: now.addingTimeInterval(9999)), updated: now)
    let long = Date.distantPast
    func sp(_ u: Usage?, en: Bool = true, fresh: Bool = true, ok: Date = long, att: Date = long, run: Bool = false) -> Bool {
        shouldPrime(enabled: en, usage: u, fresh: fresh, now: now, lastSuccess: ok, lastAttempt: att, running: run)
    }
    check(sp(idle), "prime: expired window")
    check(sp(noFive), "prime: 5h window absent")
    check(!sp(busy), "no prime: window active")
    check(!sp(idle, en: false), "no prime: disabled")
    check(!sp(nil), "no prime: no data")
    check(!sp(idle, fresh: false), "no prime: stale data")
    check(!sp(idle, run: true), "no prime: already running")
    check(!sp(idle, ok: now.addingTimeInterval(-3600)), "no prime: primed 1h ago")
    // Claude's window starts on the hour, so it can end up to an hour before "5h after the start message"
    check(sp(idle, ok: now.addingTimeInterval(-4 * 3600 - 480)), "prime: started 4h08 ago and the window is over")
    check(!sp(idle, ok: now.addingTimeInterval(-4 * 3600 + 60)), "no prime: started under 4h ago")
    check(!sp(idle, att: now.addingTimeInterval(-300)), "no prime: attempt 5 min ago")
    check(sp(idle, att: now.addingTimeInterval(-601)), "prime: attempt 10+ min ago")
    // an expired CLI login means no live data can come back; the message renews it, so send without knowing the window
    func ex(_ u: Usage?, en: Bool = true, ok: Date = long, att: Date = long) -> Bool {
        shouldPrime(enabled: en, usage: u, fresh: false, now: now, lastSuccess: ok, lastAttempt: att, running: false, loginExpired: true)
    }
    check(ex(nil) && ex(busy), "prime: login expired, window unknown")
    check(!ex(nil, en: false) && !ex(nil, ok: now.addingTimeInterval(-3600)) && !ex(nil, att: now.addingTimeInterval(-300)), "no prime: login expired but off / started 1h ago / tried 5 min ago")

    let rpc = parseCodexLive(#"{"id":1,"result":{"rateLimits":{"primary":{"usedPercent":100,"windowDurationMins":300,"resetsAt":1795015000},"secondary":{"usedPercent":20,"windowDurationMins":10080,"resetsAt":1795500000}}}}"#.data(using: .utf8)!, now: now)
    check(rpc?.fiveHour?.percent == 100 && rpc?.weekly?.percent == 20, "codex live percents")
    check(rpc?.fiveHour?.resetsAt.timeIntervalSince1970 == 1795015000, "codex live reset")
    let unstarted = parseCodexLive(#"{"id":1,"result":{"rateLimits":{"primary":{"usedPercent":0,"windowDurationMins":300,"resetsAt":1795018000},"secondary":null}}}"#.data(using: .utf8)!, now: now)
    check(unstarted?.fiveHour.map { $0.resetsAt < now } == true, "codex live: unused sliding window counts as over")
    check(parseCodexLive(#"{"id":1,"error":{"message":"no"}}"#.data(using: .utf8)!, now: now) == nil, "codex live error -> nil")
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("tokenly-selftest-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    for i in 0...6 {
        let u = tmp.appendingPathComponent("\(i).jsonl")
        try? (i == 0 ? ev : #"{"payload":{"rate_limits":{"limit_id":"premium","primary":null,"secondary":null}}}"#).write(to: u, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(Double(i) * 60)], ofItemAtPath: u.path)
    }
    check(loadCodex(root: tmp)?.fiveHour?.percent == 6.0, "codex: limit-reached sessions don't hide the last real numbers")
    try? FileManager.default.removeItem(at: tmp)
    let weekOut = Usage(fiveHour: nil, weekly: Window(percent: 100, resetsAt: now.addingTimeInterval(9999)), updated: now)
    check(!sp(weekOut), "no prime: weekly limit used up")

    let agyReply = #"{"num_turns":0,"command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"id":"gemini-weekly","window":"weekly","remaining_fraction":0.66,"reset_time":"2026-11-25T10:00:00Z"},{"id":"gemini-5h","window":"5h","remaining_fraction":0,"reset_time":"2026-11-18T12:00:00Z"}]},{"name":"Claude and GPT models","buckets":[{"id":"3p-5h","window":"5h","remaining_fraction":1,"reset_time":"%@"}]}]}}}"#
    let sliding = ISO8601DateFormatter().string(from: now.addingTimeInterval(18000))
    let ag = parseAgy(Data(agyReply.replacingOccurrences(of: "%@", with: sliding).utf8), now: now)
    check(abs((ag?["gemini"]?.weekly?.percent ?? 0) - 34) < 0.01 && ag?["gemini"]?.fiveHour?.percent == 100, "agy: remaining -> used")
    check(ag?["3p"]?.fiveHour.map { $0.percent == 0 && $0.resetsAt < now } == true, "agy: unused sliding window counts as over")
    check(parseAgy(Data(#"{"num_turns":1,"response":"Hello"}"#.utf8), now: now) == nil, "agy: a model reply is not usage")

    // plan names next to the tool name
    check(parseCodexLive(Data(#"{"id":1,"result":{"rateLimits":{"planType":"plus","primary":{"usedPercent":1,"windowDurationMins":300,"resetsAt":1795015000}}}}"#.utf8), now: now)?.plan == "plus", "codex live plan")
    check(parseCodex(lines: [ev.replacingOccurrences(of: #""primary""#, with: #""plan_type":"plus","primary""#)], updated: now)?.plan == "plus", "codex session plan")
    check(parseClaudePlan(Data(#"{"loggedIn":true,"subscriptionType":"max","planTier":"max_5x"}"#.utf8)) == "max_5x", "claude plan: tier first")
    check(parseClaudePlan(Data(#"{"loggedIn":true,"subscriptionType":"pro"}"#.utf8)) == "pro", "claude plan: subscription type")
    check(parseClaudePlan(Data(#"{"loggedIn":false}"#.utf8)) == nil, "claude plan: none")
    check(title("Claude", plan: "max_5x") == "Claude · Max 5x" && title("Codex", plan: "plus") == "Codex · Plus" && title("Codex", plan: nil) == "Codex", "title with plan")
    // Gemini: when the week is used up agy disables the 5h bucket; that must not trigger auto-start
    let spent = parseAgy(Data(#"{"num_turns":0,"command":{"name":"usage","data":{"groups":[{"buckets":[{"id":"gemini-weekly","window":"weekly","remaining_fraction":0,"reset_time":"2027-01-01T00:00:00Z"},{"id":"gemini-5h","window":"5h","disabled":true,"remaining_fraction":1}]}]}}}"#.utf8), now: now)?["gemini"]
    check(spent != nil && spent?.fiveHour == nil && !sp(spent), "no prime: gemini week used up")

    // Claude Code's saved login: say why it can't be used
    check(parseCredentials(Data(#"{"claudeAiOauth":{"accessToken":"t","expiresAt":1795000060000}}"#.utf8))?.expires == now.addingTimeInterval(60), "credentials: token + expiry")
    check(parseCredentials(Data(#"{"mcpOAuth":{"x":{}}}"#.utf8)) == nil, "credentials: entry without a Claude login -> nil")

    // sign-in needed: detect it, show it, offer a button
    check(saysSignIn("Error: Please sign in to view account usage. Launch the CLI without arguments to sign in."), "sign-in: agy usage")
    check(saysSignIn("Authentication required. Please visit the URL to log in:") && saysSignIn("Not logged in"), "sign-in: agy print mode, codex")
    check(!saysSignIn("Logged in using ChatGPT") && !saysSignIn(""), "sign-in: signed in / empty")
    check(barText(nil, needsLogin: true, now: now) == "login" && barText(a, needsLogin: false, now: now) == "6%", "menu bar says login")
    check(infoText(source: "live", updated: nil, note: signInNote, primer: nil) == "⚠ Sign in needed — use the button below", "info row: sign in")
    check(infoText(source: "live", updated: "10:00", note: signInNote, onLive: true, primer: nil).hasPrefix("⚠ Sign in needed"), "info row: login lost while old numbers are still shown")
    check(infoText(source: "live", updated: "10:00", note: "timeout", onLive: true, primer: nil) == "live · updated 10:00", "info row: live data hides a stale note")
    check(infoText(source: "sessions", updated: "10:00", note: "timeout", primer: "primed 09:00") == "sessions · updated 10:00 · live: timeout · primed 09:00", "info row: normal")
    check(loginScript(bin: URL(fileURLWithPath: "/x y/bin/claude"), args: ["auth", "login"]).contains(#"'/x y/bin/claude' auth login"#), "login script quotes the path")

    // Gemini: an account with only a weekly limit has no 5h window to start; and model names change
    let weeklyOnly = parseAgy(Data(#"{"num_turns":0,"command":{"name":"usage","data":{"groups":[{"buckets":[{"id":"gemini-weekly","window":"weekly","remaining_fraction":0.9,"reset_time":"2027-01-01T00:00:00Z"}]}]}}}"#.utf8), now: now)?["gemini"]
    check(weeklyOnly != nil && !shouldPrime(enabled: true, usage: weeklyOnly, fresh: true, now: now, lastSuccess: long, lastAttempt: long, running: false, needsFive: true), "no prime: gemini has no 5h window")
    check(shouldPrime(enabled: true, usage: ag?["3p"], fresh: true, now: now, lastSuccess: long, lastAttempt: long, running: false, needsFive: true), "prime: unused 5h window that exists")
    check(cheapestAgyModel("Fetching available models...\ngemini-4-hydrogen-high\tGemini 4 Hydrogen (High)\ngemini-4-hydrogen-low\tGemini 4 Hydrogen (Low)\n") == "gemini-4-hydrogen-low", "agy: cheapest model from the list")
    check(cheapestAgyModel("Error: please sign in") == nil, "agy: no model list -> CLI default")

    // Claude: a rate limit means wait, and the last live reading survives a restart
    check(claudePollEvery(note: "HTTP 429", normal: 60) == 300 && claudePollEvery(note: "HTTP 429, retry after 30", normal: 15) == 300, "claude: wait 5 min after a rate limit")
    check(claudePollEvery(note: "", normal: 60) == 60 && claudePollEvery(note: "HTTP 500", normal: 15) == 15, "claude: normal pace otherwise")
    let kept = (try? JSONEncoder().encode(a)).flatMap { try? JSONDecoder().decode(Usage.self, from: $0) }
    check(kept != nil && kept?.fiveHour?.percent == a?.fiveHour?.percent && kept?.weekly?.resetsAt == a?.weekly?.resetsAt && kept?.updated == a?.updated, "claude: a saved reading reads back the same")

    check(stillCurrent(a, onLive: true, now: now) && !stillCurrent(a, onLive: true, now: now.addingTimeInterval(200)), "info row: numbers older than 3 min say why live failed")
    check(!stillCurrent(a, onLive: false, now: now) && !stillCurrent(nil, onLive: true, now: now), "info row: fallback or no data is never current")

    // alerts
    check(nextAlert(percent: 70, fired: []) == nil, "alert: below 80")
    check(nextAlert(percent: 85, fired: []) == 80, "alert: 85 -> 80")
    check(nextAlert(percent: 96, fired: []) == 95, "alert: 96 -> 95")
    check(nextAlert(percent: 96, fired: [80]) == 95, "alert: 95 after 80")
    check(nextAlert(percent: 96, fired: [80, 95]) == nil, "alert: nothing left")
    func win(_ p: Double, ends: TimeInterval) -> Usage { Usage(fiveHour: Window(percent: p, resetsAt: now.addingTimeInterval(ends)), weekly: nil, updated: now) }
    let al = Alerts(); var msgs: [String] = [], loud: [Bool] = []
    func step(_ u: Usage?, _ at: Date? = nil) { al.update("T", "5h", u?.fiveHour, now: at ?? now, notify: { msgs.append($0); loud.append($1) }) }
    step(win(50, ends: 3600)); check(msgs.isEmpty, "alerts: 50% silent")
    step(win(85, ends: 3600)); check(msgs.count == 1 && msgs[0].contains("85%"), "alerts: 85% fires once")
    step(win(86, ends: 3600)); check(msgs.count == 1, "alerts: no repeat at 86%")
    step(win(96, ends: 3600)); check(msgs.count == 2, "alerts: 96% fires 95")
    step(win(97, ends: 3600)); check(msgs.count == 2, "alerts: no repeat at 97%")
    step(nil, now.addingTimeInterval(3601)); check(msgs.count == 3 && msgs[2].contains("reset"), "alerts: window end -> reset once")
    step(nil, now.addingTimeInterval(3700)); check(msgs.count == 3, "alerts: reset not repeated")
    let later = now.addingTimeInterval(4000)
    al.update("T", "5h", Window(percent: 85, resetsAt: later.addingTimeInterval(18000)), now: later, notify: { msgs.append($0); loud.append($1) })
    check(msgs.count == 4, "alerts: next window can alert again")
    al.update("T", "week", Window(percent: 82, resetsAt: later.addingTimeInterval(400_000)), now: later, notify: { msgs.append($0); loud.append($1) })
    check(msgs.count == 5 && msgs[4].contains("week at 82%"), "alerts: weekly window alerts on its own, independent of 5h")
    al.update("T", "week", Window(percent: 83, resetsAt: later.addingTimeInterval(400_000)), now: later, notify: { msgs.append($0); loud.append($1) })
    check(msgs.count == 5, "alerts: weekly no repeat")
    // sound: only the 95% alert is loud; 80% and window reset are silent
    check(loud == [false, true, false, false, false], "alerts: only 95% is loud (80% quiet, reset quiet, 85% of next window quiet, weekly 80% quiet)")

    print(failed ? "selftest FAILED" : "selftest ok")
    exit(failed ? 1 : 0)
}

// MARK: - Menu-bar app

final class App: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let home = FileManager.default.homeDirectoryForCurrentUser
    let staleAfter: TimeInterval = 3600, pollEvery: TimeInterval = 5
    var lastRefresh = Date()
    let live = ClaudeLive(), codexLive = CodexLive(), agyLive = AgyLive()
    let alerts = Alerts()
    // Minimal messages: no tools, no session saved, cheapest model. Run from the temp dir (no project context).
    lazy var primers = [
        Primer(name: "Claude", tool: "claude", args: ["-p", "ok", "--model", "haiku", "--no-session-persistence", "--tools", "", "--disable-slash-commands"]),
        Primer(name: "Codex", tool: "codex", args: ["exec", "--skip-git-repo-check", "-s", "read-only", "-c", "model_reasoning_effort=low", "ok"]),
        {
            let p = Primer(name: "Gemini", tool: "agy", args: ["-p", "ok", "--mode", "plan", "--print-timeout", "60s", "--log-file", "/dev/null"])
            p.needsFive = true
            p.extraArgs = {   // cheapest model on offer; none found -> the CLI's default
                let list = cliOutput("agy", ["--log-file", "/dev/null", "models"], timeout: 30).map { String(decoding: $0.data, as: UTF8.self) } ?? ""
                return cheapestAgyModel(list).map { ["--model", $0] } ?? []
            }
            return p
        }(),
    ]
    let footer = TextRow("Refreshed 0s ago")
    var panels: [String: (head: TextRow, five: MeterRow, week: MeterRow, info: TextRow)] = [:]
    var claudePlan: String?, planChecked = Date.distantPast
    var loginItems: [String: NSMenuItem] = [:], loginAlerted: Set<String> = [], hurryUntil = Date.distantPast
    func tool(_ panel: String) -> String { panel == "Claude" ? "claude" : panel == "Codex" ? "codex" : "agy" }

    func applicationDidFinishLaunching(_ n: Notification) {
        if Bundle.main.bundleIdentifier != nil {
            UNUserNotificationCenter.current().delegate = self
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
        if CommandLine.arguments.contains("--notify-test") { // debug: fire one notification and quit
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { notify("Tokenly", "Test notification") }
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) { NSApp.terminate(nil) }
            return
        }
        primers.forEach { $0.onEvent = { notify("Tokenly", $0, loud: $1) } }
        // Menu is built once; refresh() updates the views in place so it stays live while open.
        let menu = NSMenu()
        func addView(_ v: NSView) { let i = NSMenuItem(); i.view = v; menu.addItem(i) }
        let agyTitles = findBinary("agy") == nil ? [] : agyGroups.map { $0.1 }   // dropdown only, hidden without agy
        let names = ["Claude", "Codex"] + agyTitles
        for (n, name) in names.enumerated() {
            let p = (head: TextRow(name, bold: true), five: MeterRow(label: "5h", base: color5h), week: MeterRow(label: "Week", base: colorWeek), info: TextRow(""))
            addView(p.head); addView(p.five); addView(p.week); addView(p.info)
            panels[name] = p
            // one hidden "Sign in" button per CLI, under its last panel; shown only while that CLI has no login
            if n + 1 == names.count || tool(names[n + 1]) != tool(name), let i = logins.firstIndex(where: { $0.tool == tool(name) }) {
                let b = NSMenuItem(title: logins[i].title, action: #selector(signIn(_:)), keyEquivalent: "")
                b.target = self; b.tag = i; b.isHidden = true
                menu.addItem(b); loginItems[logins[i].tool] = b
            }
            menu.addItem(.separator())
        }
        addView(footer)
        menu.addItem(.separator())
        for (i, pr) in primers.enumerated() where pr.tool != "agy" || !agyTitles.isEmpty {
            let t = NSMenuItem(title: "Auto-start \(pr.name) window", action: #selector(toggleAuto(_:)), keyEquivalent: "")
            t.target = self; t.tag = i; t.state = pr.enabled ? .on : .off
            menu.addItem(t)
        }
        menu.addItem(.separator())
        let testItem = NSMenuItem(title: "Send test notification", action: #selector(testNotification), keyEquivalent: "")
        testItem.target = self
        menu.addItem(testItem)
        let refreshItem = NSMenuItem(title: "Refresh now", action: #selector(refresh), keyEquivalent: "r")
        refreshItem.target = self
        menu.addItem(refreshItem)
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        item.menu = menu
        refresh()
        // .common mode: keeps ticking while the menu is open (default mode pauses during menu tracking)
        RunLoop.main.add(Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }, forMode: .common)
    }

    @objc func testNotification() { notify("Tokenly", "Test notification") }

    func userNotificationCenter(_ c: UNUserNotificationCenter, willPresent n: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) { done([.banner, .sound]) }

    /// Opens Terminal on the CLI's own login command, then polls faster for a few minutes so the bars come back quickly.
    @objc func signIn(_ s: NSMenuItem) {
        let l = logins[s.tag]
        guard let bin = findBinary(l.tool) else { return }
        let file = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tokenly-sign-in-\(l.tool).command")
        try? loginScript(bin: bin, args: l.args).write(to: file, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        NSWorkspace.shared.open(file)
        hurryUntil = Date().addingTimeInterval(300)
    }

    @objc func toggleAuto(_ s: NSMenuItem) {
        primers[s.tag].enabled.toggle()
        s.state = primers[s.tag].enabled ? .on : .off
        refresh()
    }

    func tick() {
        let age = Date().timeIntervalSince(lastRefresh)
        if age >= pollEvery { refresh() } else { footer.text = "Refreshed \(Int(age))s ago" }
    }

    @objc func refresh() {
        let now = Date()
        lastRefresh = now
        footer.text = "Refreshed 0s ago"
        let every: TimeInterval = now < hurryUntil ? 15 : 60   // faster right after a Sign in click
        live.poll(every: claudePollEvery(note: live.note, normal: every)) { [weak self] in self?.lastRefresh = .distantPast } // new data -> refresh on next tick
        let fromFile = (try? Data(contentsOf: home.appendingPathComponent(".claude/.usage.json"))).flatMap(parseClaude)
        let claude = [live.latest, fromFile].compactMap { $0 }.max { $0.updated < $1.updated } // freshest source wins
        let isLive = claude != nil && claude?.updated == live.latest?.updated
        codexLive.poll(every: every) { [weak self] in self?.lastRefresh = .distantPast }
        // live wins while current (it sees usage from every device); session files are the offline fallback
        let liveX = codexLive.latest
        let liveFresh = liveX.map { now.timeIntervalSince($0.updated) < 180 } == true   // then skip scanning session files every 5s
        let codex = liveFresh ? liveX
            : [liveX, loadCodex(root: home.appendingPathComponent(".codex/sessions"))].compactMap { $0 }.max { $0.updated < $1.updated }
        let isCodexLive = codex != nil && codex?.updated == liveX?.updated

        func seg(_ tag: String, _ u: Usage?, _ needsLogin: Bool) -> BarSeg {
            let stale = u.map { now.timeIntervalSince($0.updated) > staleAfter } ?? true
            func p(_ w: Window?) -> Double? { w.map { $0.resetsAt < now ? 0 : $0.percent } }
            return BarSeg(tag: tag, percent: p(u?.fiveHour), weekly: p(u?.weekly), text: barText(u, needsLogin: needsLogin, now: now), stale: stale, warn: needsLogin)
        }
        let soon: () -> Void = { [weak self] in self?.lastRefresh = .distantPast }
        primers[0].maybe(usage: claude, fresh: isLive && now.timeIntervalSince(claude!.updated) < 180, now: now, loginExpired: live.note == loginExpiredNote) { [weak self] in
            self?.live.expedite(); soon()
        }
        primers[1].maybe(usage: codex, fresh: isCodexLive && now.timeIntervalSince(codex!.updated) < 180, now: now) { [weak self] in
            self?.codexLive.expedite(); soon()
        }
        if let gemini = panels[agyGroups[0].1] != nil ? agyLive.latest?[agyGroups[0].0] : nil {
            primers[2].maybe(usage: gemini, fresh: agyLive.note.isEmpty && now.timeIntervalSince(gemini.updated) < 180, now: now) { [weak self] in
                self?.agyLive.expedite(); soon()
            }
        }
        if now.timeIntervalSince(planChecked) >= 3600 {   // plans rarely change
            planChecked = now
            DispatchQueue.global().async { [weak self] in
                let plan = readClaudePlan()
                DispatchQueue.main.async {
                    if let p = plan { self?.claudePlan = p; soon() }
                }
            }
        }
        item.button?.title = ""
        item.button?.image = barImage([seg("C", claude, live.note == signInNote), seg("X", codex, codexLive.note == signInNote)])

        let f = DateFormatter(); f.dateFormat = "HH:mm"
        // after a failure, back off: a broken agy shouldn't be launched every minute (a signed-out one answers in a second, so it keeps its pace)
        if panels[agyGroups[0].1] != nil { agyLive.poll(every: agyLive.note.isEmpty || agyLive.note == signInNote ? every : 600) { [weak self] in self?.lastRefresh = .distantPast } }
        var shown: [(name: String, u: Usage?, source: String, onLive: Bool, note: String)] = [
            ("Claude", claude, isLive ? "live" : "CLI", isLive, live.note),
            ("Codex", codex, isCodexLive ? "live" : "sessions", isCodexLive, codexLive.note),
        ]
        shown += agyGroups.map { ($0.1, agyLive.latest?[$0.0], "live", agyLive.note.isEmpty, agyLive.note) }
        for (name, u, source, onLive, note) in shown {
            guard let p = panels[name] else { continue }
            alerts.update(name, "5h", u?.fiveHour, now: now) { notify("Tokenly", $0, loud: $1) }   // threshold + reset notifications
            alerts.update(name, "week", u?.weekly, now: now) { notify("Tokenly", $0, loud: $1) }
            p.head.text = title(name, plan: name == "Claude" ? claudePlan : name == "Codex" ? (codexLive.latest?.plan ?? u?.plan) : nil) // agy exposes no plan
            p.five.set(u?.fiveHour, now: now)
            p.week.set(u?.weekly, now: now)
            let needsLogin = note == signInNote
            let pr = primers.first { $0.name == (name == agyGroups[0].1 ? "Gemini" : name) && $0.enabled }
            p.info.text = infoText(source: source, updated: u.map { f.string(from: $0.updated) }, note: note, onLive: stillCurrent(u, onLive: onLive, now: now), primer: pr?.status())
            p.info.warn = needsLogin
            loginItems[tool(name)]?.isHidden = !needsLogin
            if !needsLogin { loginAlerted.remove(tool(name)) }
            else if loginAlerted.insert(tool(name)).inserted, let l = logins.first(where: { $0.tool == tool(name) }) {
                notify("Tokenly", "\(l.title.dropLast()) needed — open the Tokenly menu")   // once per sign-out
            }
        }
    }
}

if CommandLine.arguments.contains("--selftest") { selftest() }
/// Docs only: view with a rounded background, used to compose the README images.
final class Backdrop: NSView {
    let fill: NSColor, radius: CGFloat
    init(_ frame: NSRect, fill: NSColor, radius: CGFloat = 0) { self.fill = fill; self.radius = radius; super.init(frame: frame) }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override func draw(_ r: NSRect) { fill.setFill(); NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill() }
}

if let i = CommandLine.arguments.firstIndex(of: "--screenshots"), i + 1 < CommandLine.arguments.count { // render README images from sample data
    _ = NSApplication.shared
    let dir = URL(fileURLWithPath: CommandLine.arguments[i + 1])
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let now = Date()
    func win(_ p: Double, _ secs: TimeInterval) -> Window { Window(percent: p, resetsAt: now.addingTimeInterval(secs)) }
    let claude = Usage(fiveHour: win(42, 8_000), weekly: win(68, 3 * 86_400), updated: now)
    let codex = Usage(fiveHour: win(7, 16_000), weekly: win(31, 5 * 86_400), updated: now)
    func save(_ v: NSView, _ name: String) {   // 2x render
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(v.bounds.width * 2), pixelsHigh: Int(v.bounds.height * 2), bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = v.bounds.size
        v.cacheDisplay(in: v.bounds, to: rep)
        try! rep.representation(using: .png, properties: [:])!.write(to: dir.appendingPathComponent(name))
    }
    func seg(_ tag: String, _ u: Usage) -> BarSeg { BarSeg(tag: tag, percent: u.fiveHour?.percent, weekly: u.weekly?.percent, text: label(u, now: now), stale: false) }
    let f = DateFormatter(); f.dateFormat = "HH:mm"
    for dark in [true, false] {
        let mode = dark ? "dark" : "light", look = NSAppearance(named: dark ? .darkAqua : .aqua)
        // menu-bar strip
        let img = barImage([seg("C", claude), seg("X", codex)])
        let strip = Backdrop(NSRect(x: 0, y: 0, width: img.size.width + 28, height: 30), fill: NSColor(white: dark ? 0.13 : 0.88, alpha: 1), radius: 7)
        let iv = NSImageView(image: img); iv.frame = NSRect(x: 14, y: 4, width: img.size.width, height: 22); strip.addSubview(iv)
        strip.appearance = look; save(strip, "menubar-\(mode).png")
        // dropdown
        var rows: [NSView] = []
        let gemini = Usage(fiveHour: win(55, 9_000), weekly: win(34, 6 * 86_400), updated: now)
        let other = Usage(fiveHour: win(0, -1), weekly: win(0, -1), updated: now)
        for (name, u) in [("Claude", claude), ("Codex", codex), (agyGroups[0].1, gemini), (agyGroups[1].1, other)] {
            let five = MeterRow(label: "5h", base: color5h), week = MeterRow(label: "Week", base: colorWeek)
            five.set(u.fiveHour, now: now); week.set(u.weekly, now: now)
            rows += [TextRow(title(name, plan: name == "Claude" ? "max" : name == "Codex" ? "plus" : nil), bold: true), five, week, TextRow("live · updated \(f.string(from: now))")]
            rows.append(Backdrop(NSRect(x: 0, y: 0, width: 292, height: 1), fill: NSColor(white: dark ? 1 : 0, alpha: 0.15)))
        }
        rows.append(TextRow("Refreshed 2s ago"))
        let panel = Backdrop(NSRect(x: 0, y: 0, width: 320, height: rows.reduce(16) { $0 + max($1.frame.height, 1) + ($1 is Backdrop ? 8 : 0) }),
                             fill: NSColor(white: dark ? 0.17 : 0.96, alpha: 1), radius: 12)
        var y: CGFloat = 8
        for v in rows {
            if v is Backdrop { y += 4; v.frame.origin = NSPoint(x: 14, y: y); y += 5 } else { v.frame.origin = NSPoint(x: 0, y: y); y += v.frame.height }
            panel.addSubview(v)
        }
        panel.appearance = look; save(panel, "dropdown-\(mode).png")
        // "sign in needed" state: menu-bar strip + one panel with the warning and the button
        let lost = barImage([BarSeg(tag: "C", percent: nil, weekly: nil, text: barText(nil, needsLogin: true, now: now), stale: true, warn: true), seg("X", codex)])
        let bar = Backdrop(NSRect(x: 0, y: 0, width: lost.size.width + 28, height: 30), fill: NSColor(white: dark ? 0.13 : 0.88, alpha: 1), radius: 7)
        let lv = NSImageView(image: lost); lv.frame = NSRect(x: 14, y: 4, width: lost.size.width, height: 22); bar.addSubview(lv)
        let warnRow = TextRow(infoText(source: "live", updated: nil, note: signInNote, primer: nil)); warnRow.warn = true
        let button = NSTextField(labelWithString: logins[0].title); button.font = .menuFont(ofSize: 13); button.frame = NSRect(x: 14, y: 0, width: 292, height: 22)
        let five = MeterRow(label: "5h", base: color5h), week = MeterRow(label: "Week", base: colorWeek)
        five.set(nil, now: now); week.set(nil, now: now)
        let card = Backdrop(NSRect(x: 0, y: 40, width: 320, height: 122), fill: NSColor(white: dark ? 0.17 : 0.96, alpha: 1), radius: 12)
        var cy: CGFloat = 8
        for v in [TextRow("Claude", bold: true), five, week, warnRow, button] as [NSView] { v.frame.origin.y = cy; cy += v.frame.height + (v === warnRow ? 4 : 0); card.addSubview(v) }
        let both = Backdrop(NSRect(x: 0, y: 0, width: 320, height: 162), fill: .clear)
        both.addSubview(bar); both.addSubview(card)
        both.appearance = look; save(both, "signin-\(mode).png")
    }
    exit(0)
}
if CommandLine.arguments.contains("--print") { // debug: show what the app would display
    let h = FileManager.default.homeDirectoryForCurrentUser, now = Date()
    let claudeLive = ClaudeLive()
    if let k = claudeLive.latest { print("Claude kept reading: \(label(k, now: now)), \(Int(now.timeIntervalSince(k.updated)))s old (shown after a restart until live answers)") }
    let (liveC, noteC) = claudeLive.fetch()
    let c = liveC ?? (try? Data(contentsOf: h.appendingPathComponent(".claude/.usage.json"))).flatMap(parseClaude)
    print("Claude source: \(liveC != nil ? "live" : "CLI file (live: \(noteC))")")
    let (liveX, note) = readCodexLive()
    let x = liveX ?? loadCodex(root: h.appendingPathComponent(".codex/sessions"))
    print("Codex source: \(liveX != nil ? "live" : "sessions (live: \(note))")")
    print("C \(label(c, now: now)) · X \(label(x, now: now))")
    print("\(title("Claude", plan: readClaudePlan())) | \(title("Codex", plan: x?.plan))")
    let agy = readAgyLive()
    if agy.usage == nil { print("agy: \(agy.note)") }
    for (n, u) in [("Claude", c), ("Codex", x)] + agyGroups.compactMap({ g in agy.usage?[g.0].map { (g.1, Optional($0)) } }) { print(n, row("5h", u?.fiveHour, now: Date()), row("Week", u?.weekly, now: Date())) }
    exit(0)
}
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = App()
app.delegate = delegate
app.run()
