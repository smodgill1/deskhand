// Deskhand: ⌥Tab window switcher + Windows-style window snapping for macOS.
import Cocoa
import ScreenCaptureKit
import ServiceManagement
import Sparkle

// Private but long-stable API (used by AltTab, Rectangle, etc.) to map an AX window to its CGWindowID.
@_silgen_name("_AXUIElementGetWindow") @discardableResult
func _AXUIElementGetWindow(_ el: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

// MARK: - Accessibility helpers

func axGet<T>(_ el: AXUIElement, _ attr: String) -> T? {
    var v: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success else { return nil }
    return v as? T
}

/// A CF-typed attribute. `as?` to a CF type always succeeds, so the type has to be checked by id.
func axCopy(_ el: AXUIElement, _ attr: String, _ type: CFTypeID) -> CFTypeRef? {
    var v: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success, let v, CFGetTypeID(v) == type else { return nil }
    return v
}

func axElement(_ el: AXUIElement, _ attr: String) -> AXUIElement? { axCopy(el, attr, AXUIElementGetTypeID()).map { $0 as! AXUIElement } }

func axFrame(_ w: AXUIElement) -> CGRect? {
    guard let p = axCopy(w, kAXPositionAttribute, AXValueGetTypeID()), let s = axCopy(w, kAXSizeAttribute, AXValueGetTypeID()) else { return nil }
    var pt = CGPoint.zero, sz = CGSize.zero
    AXValueGetValue(p as! AXValue, .cgPoint, &pt); AXValueGetValue(s as! AXValue, .cgSize, &sz)
    return CGRect(origin: pt, size: sz)
}

/// An app's accessibility window list. The timeout keeps a hung app from freezing Deskhand.
func axWindows(_ pid: pid_t, timeout: Float) -> [AXUIElement]? {
    let el = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(el, timeout)
    return axGet(el, kAXWindowsAttribute)
}

/// The window server's window list (desktop icons and wallpaper left out).
func cgWindows(_ o: CGWindowListOption) -> [[String: Any]] {
    CGWindowListCopyWindowInfo(o.union(.excludeDesktopElements), kCGNullWindowID) as? [[String: Any]] ?? []
}
func bounds(_ d: [String: Any]) -> CGRect? { (d[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) } }

func axSetFrame(_ w: AXUIElement, _ r: CGRect) {
    var o = r.origin, s = r.size
    guard let pv = AXValueCreate(.cgPoint, &o), let sv = AXValueCreate(.cgSize, &s) else { return }
    // size → position → size: shrinking before moving keeps the window from hanging off the screen (macOS then
    // stretches it to the screen edge); repeating the size fixes growth that was clamped before the move.
    AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, sv)
    AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, pv)
    AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, sv)
}

func windowID(_ w: AXUIElement) -> CGWindowID { var id: CGWindowID = 0; _AXUIElementGetWindow(w, &id); return id }

// MARK: - Windows

struct Win {
    /// nil for windows macOS only reports through the window server (other desktops, full-screen apps).
    let ax: AXUIElement?, id: CGWindowID, app: NSRunningApplication, title: String, minimized: Bool
    var onScreen = false // visible on one of the desktops currently showing (gets the ring in ⌥Tab)
    var label: String {
        let name = app.localizedName ?? ""
        return title.isEmpty || title == name ? name : "\(name) — \(title)"
    }
}

/// Remembers the windows you focus, most recent first, so ⌥Tab returns to the exact window you used last.
/// Screen order alone gets this wrong: windows on other desktops or in full screen drop to the back.
final class Recents {
    private(set) var ids: [CGWindowID] = []
    private var observers: [pid_t: AXObserver] = [:]

    func start() {
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self?.watch(app.processIdentifier); self?.noteFocused(app.processIdentifier)
        }
        nc.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  let obs = self?.observers.removeValue(forKey: app.processIdentifier) else { return }
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .commonModes)
        }
        if let app = NSWorkspace.shared.frontmostApplication { watch(app.processIdentifier); noteFocused(app.processIdentifier) }
    }

    func use(_ id: CGWindowID) {
        guard id != 0 else { return }
        ids.removeAll { $0 == id }
        ids.insert(id, at: 0)
        if ids.count > 100 { ids.removeLast() }
    }

    /// Runs on every ⌥Tab press, so a hung app gets 0.1 s, not macOS's default 6 s.
    func noteFocused(_ pid: pid_t) {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.1)
        axElement(app, kAXFocusedWindowAttribute).map { use(windowID($0)) }
    }

    /// Apps you've switched to get an observer for window changes inside the app (clicking another Safari window).
    private func watch(_ pid: pid_t) {
        guard observers[pid] == nil else { return }
        var obs: AXObserver?
        guard AXObserverCreate(pid, { _, el, _, me in
            me.map { Unmanaged<Recents>.fromOpaque($0).takeUnretainedValue().use(windowID(el)) }
        }, &obs) == .success, let obs else { return }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        AXObserverAddNotification(obs, app, kAXFocusedWindowChangedNotification as CFString, Unmanaged.passUnretained(self).toOpaque())
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .commonModes)
        observers[pid] = obs
    }
}
let recents = Recents()

/// ⌥Tab order: windows you used most recently first, then the rest front to back.
func switchOrder(_ ids: [CGWindowID], recent: [CGWindowID], z: [CGWindowID: Int]) -> [Int] {
    let rank = Dictionary(recent.enumerated().map { ($1, $0) }, uniquingKeysWith: min)
    return ids.indices.sorted { (rank[ids[$0]] ?? .max, z[ids[$0]] ?? .max, $0) < (rank[ids[$1]] ?? .max, z[ids[$1]] ?? .max, $1) }
}

/// Every standard window of every regular app, most recently used first.
func listWindows() -> [Win] {
    var z: [CGWindowID: Int] = [:]
    for (i, d) in cgWindows(.optionOnScreenOnly).enumerated() where (d[kCGWindowLayer as String] as? Int) == 0 {
        if let n = d[kCGWindowNumber as String] as? CGWindowID { z[n] = i }
    }
    var out: [Win] = []
    let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
    for app in apps {
        guard let wins = axWindows(app.processIdentifier, timeout: 0.25) else { continue }
        for w in wins where (axGet(w, kAXSubroleAttribute) as String?) == kAXStandardWindowSubrole {
            out.append(Win(ax: w, id: windowID(w), app: app, title: axGet(w, kAXTitleAttribute) ?? "",
                           minimized: axGet(w, kAXMinimizedAttribute) ?? false))
        }
    }
    // Accessibility only lists windows on the desktops you can see. The window server also knows the rest
    // (other desktops, full-screen apps); add those it reports with a real title and size.
    // shortcut: titled + ≥200×150 is a heuristic for "real window"; tighten it if phantom tiles show up in ⌥Tab.
    let seen = Set(out.map(\.id))
    let byPid = Dictionary(apps.map { ($0.processIdentifier, $0) }, uniquingKeysWith: { a, _ in a })
    for d in cgWindows(.optionAll) where (d[kCGWindowLayer as String] as? Int) == 0 {
        guard let id = d[kCGWindowNumber as String] as? CGWindowID, !seen.contains(id),
              let pid = d[kCGWindowOwnerPID as String] as? pid_t, let app = byPid[pid],
              let name = d[kCGWindowName as String] as? String, !name.isEmpty,
              let b = bounds(d), b.width >= 200, b.height >= 150,
              (d[kCGWindowAlpha as String] as? Double ?? 1) > 0,
              // Ghosts of closed windows (e.g. Safari's Settings) stay in the full list but can't be looked up alone.
              windowInfo(id) != nil else { continue }
        out.append(Win(ax: nil, id: id, app: app, title: name, minimized: false))
    }
    // The on-screen window list is exactly what's visible now, so it also decides the ring (slow apps included).
    return switchOrder(out.map(\.id), recent: recents.ids, z: z).map { var w = out[$0]; w.onScreen = z[w.id] != nil; return w }
}

func raise(_ ax: AXUIElement) {
    AXUIElementPerformAction(ax, kAXRaiseAction as CFString)
    AXUIElementSetAttributeValue(ax, kAXMainAttribute as CFString, kCFBooleanTrue)
}

// Private window-server calls (SkyLight) that bring one exact window forward, switching desktops if needed.
// Public APIs can only activate an app, which shows whichever of its windows macOS picks. AltTab uses the same calls.
@_silgen_name("_SLPSSetFrontProcessWithOptions") @discardableResult
func _SLPSSetFrontProcessWithOptions(_ psn: inout ProcessSerialNumber, _ wid: CGWindowID, _ mode: UInt32) -> CGError
@_silgen_name("SLPSPostEventRecordTo") @discardableResult
func SLPSPostEventRecordTo(_ psn: inout ProcessSerialNumber, _ bytes: inout UInt8) -> CGError
@_silgen_name("GetProcessForPID") @discardableResult
func GetProcessForPID(_ pid: pid_t, _ psn: inout ProcessSerialNumber) -> OSStatus

/// Makes `wid` the app's key window: two synthetic window-server events (layout matches AltTab's).
func makeKeyWindow(_ psn: inout ProcessSerialNumber, _ wid: CGWindowID) {
    var bytes = [UInt8](repeating: 0, count: 0xf8)
    bytes[0x04] = 0xf8
    bytes[0x3a] = 0x10
    withUnsafeBytes(of: wid) { for i in 0..<4 { bytes[0x3c + i] = $0[i] } }
    for i in 0x20..<0x30 { bytes[i] = 0xff }
    bytes[0x08] = 0x01; SLPSPostEventRecordTo(&psn, &bytes[0])
    bytes[0x08] = 0x02; SLPSPostEventRecordTo(&psn, &bytes[0])
}

/// Finds the window's accessibility handle, waiting longer than the switcher does (slow apps like Office).
func findAX(_ w: Win, timeout: Float) -> AXUIElement? { findAX(pid: w.app.processIdentifier, wid: w.id, timeout: timeout) }
func findAX(pid: pid_t, wid: CGWindowID, timeout: Float) -> AXUIElement? {
    (axWindows(pid, timeout: timeout) ?? []).first { windowID($0) == wid }
}

@_silgen_name("_AXUIElementCreateWithRemoteToken")
func _AXUIElementCreateWithRemoteToken(_ data: CFData) -> Unmanaged<AXUIElement>?

/// Windows on other desktops aren't in an app's window list, but they still have accessibility handles.
/// Build candidate handles by id (pid + "coco" + element id, AltTab's technique) until one matches the window.
/// Ids grow as an app makes windows (Finder's pass 1000), so the search is limited by time, not by a count.
func axOnOtherDesktop(_ w: Win) -> AXUIElement? {
    var token = Data(count: 20) // bytes 4..<8 stay zero
    var pid = w.app.processIdentifier, magic: Int32 = 0x636f636f
    token.replaceSubrange(0..<4, with: Data(bytes: &pid, count: 4))
    token.replaceSubrange(8..<12, with: Data(bytes: &magic, count: 4))
    let start = CACurrentMediaTime()
    for var id in UInt64(0)..<1_000_000 {
        if CACurrentMediaTime() - start > 0.5 { break }
        token.replaceSubrange(12..<20, with: Data(bytes: &id, count: 8))
        guard let el = _AXUIElementCreateWithRemoteToken(token as CFData)?.takeRetainedValue() else { continue }
        if windowID(el) == w.id { return el }
    }
    return nil
}

/// The window server's record of one window; nil once the window is gone.
func windowInfo(_ id: CGWindowID) -> [String: Any]? {
    (CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]])?.first
}
func isOnScreen(_ id: CGWindowID) -> Bool { windowInfo(id)?[kCGWindowIsOnscreen as String] as? Bool ?? false }

/// Brings one exact window forward, switching desktops if it's on another one. Apps differ in what moves macOS
/// to another desktop, so this tries two ways, tested per app with `Deskhand --testfocus`:
/// 1. Raise the window's accessibility handle (works for most apps, e.g. Grok Bot, Word, Claude).
/// 2. If it's still not visible, activate the app the way a Dock click does (Teams and Activity Monitor ignore 1),
///    then raise the exact window once we've arrived.
func focus(_ w: Win) {
    recents.use(w.id)
    let ax = w.ax ?? findAX(w, timeout: 0.5) ?? axOnOtherDesktop(w) // the window may have left this desktop since ⌥Tab listed it
    if let ax, w.minimized { AXUIElementSetAttributeValue(ax, kAXMinimizedAttribute as CFString, kCFBooleanFalse) }
    var psn = ProcessSerialNumber()
    GetProcessForPID(w.app.processIdentifier, &psn)
    _SLPSSetFrontProcessWithOptions(&psn, w.id, 0x200) // picks which of the app's windows comes forward
    makeKeyWindow(&psn, w.id)
    if let ax {
        AXUIElementSetAttributeValue(AXUIElementCreateApplication(w.app.processIdentifier), kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        raise(ax)
    }
    guard !w.onScreen, !w.minimized else { return }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
        if !isOnScreen(w.id), let url = w.app.bundleURL {
            let cfg = NSWorkspace.OpenConfiguration(); cfg.activates = true
            NSWorkspace.shared.openApplication(at: url, configuration: cfg)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { findAX(w, timeout: 1.0).map(raise) }
    }
}

func focusedWindow() -> AXUIElement? {
    guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
    return axElement(AXUIElementCreateApplication(app.processIdentifier), kAXFocusedWindowAttribute)
}

// MARK: - Geometry (AX coordinates: origin at top-left of the main screen, y grows down)

/// Which part of the screen's width a snapped window covers. `.span` is a custom width (fitted beside a neighbour).
enum Cols: Equatable { case left, right, all, span(CGFloat, CGFloat) }
/// Which part of the screen's height: all of it, or the top or bottom half.
enum Rows: CaseIterable { case all, top, bottom }
struct Snap: Equatable {
    var cols: Cols, rows: Rows
    static let left = Snap(cols: .left, rows: .all), right = Snap(cols: .right, rows: .all), max = Snap(cols: .all, rows: .all)
}
enum Key { case left, right, up, down }
enum Act: Equatable { case snap(Snap), restore, fill(Key) }

/// Flips between AppKit (bottom-left origin) and AX (top-left origin); the formula is its own inverse.
func flip(_ r: CGRect) -> CGRect {
    let h = NSScreen.screens.first?.frame.maxY ?? 0
    return CGRect(x: r.minX, y: h - r.maxY, width: r.width, height: r.height)
}

func rect(_ s: Snap, _ v: CGRect) -> CGRect {
    let hw = (v.width / 2).rounded(.down), hh = (v.height / 2).rounded(.down)
    let (x0, x1): (CGFloat, CGFloat)
    switch s.cols {
    case .left: (x0, x1) = (v.minX, v.minX + hw)
    case .right: (x0, x1) = (v.minX + hw, v.maxX)
    case .all: (x0, x1) = (v.minX, v.maxX)
    case .span(let a, let b): (x0, x1) = (a, b)
    }
    let (y0, y1): (CGFloat, CGFloat)
    switch s.rows {
    case .all: (y0, y1) = (v.minY, v.maxY)
    case .top: (y0, y1) = (v.minY, v.minY + hh)
    case .bottom: (y0, y1) = (v.minY + hh, v.maxY)
    }
    return CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
}

/// Which snap a frame is in. Tolerance covers apps that size in steps (Terminal rows, etc.).
/// A frame touching one side of the screen at any other width counts as a fitted `.span`.
func snapOf(_ f: CGRect, _ v: CGRect, tol: CGFloat = 40) -> Snap? {
    func near(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) <= tol }
    let rows = Rows.allCases.first { r in let t = rect(Snap(cols: .all, rows: r), v); return near(t.minY, f.minY) && near(t.maxY, f.maxY) }
    let fixed = [Cols.left, .right, .all].first { c in let t = rect(Snap(cols: c, rows: .all), v); return near(t.minX, f.minX) && near(t.maxX, f.maxX) }
    let touches = f.width >= 200 && (near(f.minX, v.minX) || near(f.maxX, v.maxX))
    guard let rows, let cols = fixed ?? (touches ? .span(f.minX, f.maxX) : nil) else { return nil }
    return Snap(cols: cols, rows: rows)
}

/// Windows' Win+arrow behaviour with ⌥ instead of ⊞. ← or → again on a half fits it beside its neighbour.
/// ↑ and ↓ step through top half, full height and bottom half of whatever width the window has.
/// `wasCols` is the width a window had before ↑ made it full screen, so ↑ again takes it back to that top.
func nextAct(_ s: Snap?, _ k: Key, wasCols: Cols? = nil) -> Act {
    guard let s else { return [.left: .snap(.left), .right: .snap(.right), .up: .snap(.max)][k] ?? .restore }
    switch k {
    case .left, .right:
        let same: Cols = k == .left ? .left : .right, other: Cols = k == .left ? .right : .left
        if s.cols == same { return s.rows == .all ? .fill(k) : .snap(Snap(cols: same, rows: .all)) }
        if s.cols == other && s.rows == .all { return .restore }
        return .snap(Snap(cols: same, rows: s.rows))
    case .up:
        if s == .max { return .snap(Snap(cols: wasCols ?? .all, rows: .top)) }
        return .snap(s.rows == .top ? .max : Snap(cols: s.cols, rows: s.rows == .bottom ? .all : .top))
    case .down:
        if s == .max || s.rows == .bottom { return .restore }
        return .snap(Snap(cols: s.cols, rows: s.rows == .top ? .all : .bottom))
    }
}

/// Second ⌥← or ⌥→ on a half: the space beside the front-most window on the other side, full height,
/// so the two fill the screen together. nil when there's no such window or the space is too thin.
func fillBeside(_ side: Key, _ v: CGRect, others: [CGRect]) -> Snap? {
    let minW: CGFloat = 200
    let n = others.first { o in
        o.width >= minW && o.height >= 150 && o.intersects(v) && // on this display, not one beside it
        (side == .right ? o.midX < v.midX && o.maxX <= v.maxX - minW : o.midX > v.midX && o.minX >= v.minX + minW)
    }
    guard let n else { return nil }
    return Snap(cols: side == .right ? .span(max(n.maxX, v.minX), v.maxX) : .span(v.minX, min(n.minX, v.maxX)), rows: .all)
}

func visible(_ s: NSScreen) -> CGRect { flip(s.visibleFrame) }
func screen(for r: CGRect) -> NSScreen {
    NSScreen.screens.max { flip($0.frame).intersection(r).area < flip($1.frame).intersection(r).area } ?? NSScreen.main!
}
extension CGRect { var area: CGFloat { isNull ? 0 : width * height } }

// MARK: - UI

final class Tile: NSView {
    static let W: CGFloat = 156, H: CGFloat = 120
    let thumb = NSImageView(), icon = NSImageView(), label = NSTextField(labelWithString: "")
    var onClick: (() -> Void)?

    init(_ win: Win) {
        super.init(frame: NSRect(x: 0, y: 0, width: Tile.W, height: Tile.H))
        wantsLayer = true; layer?.cornerRadius = 12
        thumb.frame = NSRect(x: 8, y: 30, width: 140, height: 82)
        thumb.imageScaling = .scaleProportionallyDown
        let big = win.app.icon?.copy() as? NSImage; big?.size = NSSize(width: 52, height: 52)
        thumb.image = big // placeholder until the screenshot arrives
        icon.frame = NSRect(x: 8, y: 6, width: 18, height: 18)
        icon.image = win.app.icon
        label.frame = NSRect(x: 30, y: 7, width: 118, height: 15)
        label.lineBreakMode = .byTruncatingTail
        label.font = .systemFont(ofSize: 11, weight: .medium); label.textColor = .labelColor
        label.stringValue = win.label; label.toolTip = win.label
        [thumb, icon, label].forEach(addSubview)
        setAccessibilityRole(.button); setAccessibilityLabel(win.label)
    }
    required init?(coder: NSCoder) { nil }

    var selected = false {
        didSet {
            layer?.backgroundColor = selected ? NSColor.controlAccentColor.withAlphaComponent(0.22).cgColor : nil
            layer?.borderWidth = selected ? 2 : 0
            layer?.borderColor = NSColor.controlAccentColor.cgColor
        }
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with e: NSEvent) { onClick?() }
}

/// Index of the tile in row `r+dr` (wrapping top↔bottom) whose column is closest to tile `from`'s. `cells` are (col, row).
func gridNeighbour(_ cells: [(Int, Int)], from: Int, dr: Int) -> Int? {
    guard cells.indices.contains(from), let last = cells.map(\.1).max(), last > 0 else { return nil }
    let (c, r) = cells[from], to = ((r + dr) % (last + 1) + last + 1) % (last + 1)
    return cells.indices.filter { cells[$0].1 == to }.min { abs(cells[$0].0 - c) < abs(cells[$1].0 - c) }
}

/// A borderless floating panel above all windows, on every desktop: the ⌥Tab panel and the divider overlay.
func overlayPanel(_ r: NSRect, shadow: Bool) -> NSPanel {
    let p = NSPanel(contentRect: r, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    p.level = .popUpMenu; p.isOpaque = false; p.backgroundColor = .clear; p.hasShadow = shadow
    p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
    return p
}

func frosted(_ frame: NSRect = .zero, radius: CGFloat) -> NSVisualEffectView {
    let fx = NSVisualEffectView(frame: frame)
    fx.material = .hudWindow; fx.blendingMode = .behindWindow; fx.state = .active
    fx.wantsLayer = true; fx.layer?.cornerRadius = radius; fx.layer?.masksToBounds = true
    return fx
}

/// The frosted ⌥Tab panel of window tiles.
final class Picker {
    let wins: [Win], panel: NSPanel
    var tiles: [Tile] = [], sel = 0, alive = true, cells: [(Int, Int)] = []
    var onPick: ((Win) -> Void)?

    init(_ wins: [Win], in area: NSRect) {
        self.wins = wins
        let pad: CGFloat = 14, gap: CGFloat = 10
        // shortcut: very many windows can make the grid taller than the screen; add scaling if that bites.
        let maxW = min(area.width - 40, area.width * 0.75)
        let n = wins.count, g = wins.prefix { $0.onScreen }.count // on-screen windows sort first
        let k = max(1, min(n, Int((maxW - 2 * pad + gap) / (Tile.W + gap))))
        // Cells: one row if everything fits; otherwise the on-screen group gets its own rows so one ring can wrap it.
        let groupRows = n <= k ? 0 : (g + k - 1) / k
        let grid = (0..<n).map { i in n <= k ? (i, 0) : i < g ? (i % k, i / k) : ((i - g) % k, groupRows + (i - g) / k) }
        cells = grid
        let rows = grid.map(\.1).max()! + 1 // n ≥ 1: startSwitcher returns early when there are no windows
        let w = CGFloat(k) * Tile.W + CGFloat(k - 1) * gap + 2 * pad
        let h = CGFloat(rows) * Tile.H + CGFloat(rows - 1) * gap + 2 * pad
        panel = overlayPanel(NSRect(x: area.midX - w / 2, y: area.midY - h / 2, width: w, height: h), shadow: true)
        let fx = frosted(NSRect(x: 0, y: 0, width: w, height: h), radius: 20)
        panel.contentView = fx
        for (i, win) in wins.enumerated() {
            let t = Tile(win), (c, r) = grid[i]
            t.setFrameOrigin(NSPoint(x: pad + CGFloat(c) * (Tile.W + gap), y: h - pad - Tile.H - CGFloat(r) * (Tile.H + gap)))
            t.onClick = { [weak self] in self.map { $0.onPick?($0.wins[i]) } }
            fx.addSubview(t); tiles.append(t)
        }
        // One ring around every window you can see right now.
        if g > 0 {
            let box = tiles[..<g].map(\.frame).reduce(NSRect.null) { $0.union($1) }.insetBy(dx: -5, dy: -5)
            let ring = NSView(frame: box)
            ring.wantsLayer = true
            ring.layer?.cornerRadius = 16; ring.layer?.borderWidth = 1.5
            ring.layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.55).cgColor
            fx.addSubview(ring, positioned: .below, relativeTo: tiles.first)
        }
    }

    func select(_ i: Int) { sel = (i % wins.count + wins.count) % wins.count; tiles.enumerated().forEach { $1.selected = $0 == sel } }
    func move(_ d: Int) { select(sel + d) }
    /// ↑/↓: the tile in the row above/below whose column is closest (rows can be part-filled where the groups meet).
    func moveRow(_ dr: Int) { gridNeighbour(cells, from: sel, dr: dr).map(select) }
    func show() { select(sel); panel.orderFrontRegardless(); loadThumbs() }
    func close() { alive = false; panel.orderOut(nil) }

    private func loadThumbs() {
        guard CGPreflightScreenCaptureAccess() else { return } // no permission: tiles keep the app icon
        let targets = wins.enumerated().filter { !$0.element.minimized }.map { ($0.offset, $0.element.id) }
        Task { @MainActor in
            guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) else { return }
            for (i, id) in targets {
                guard alive, let scw = content.windows.first(where: { $0.windowID == id }) else { continue }
                let cfg = SCStreamConfiguration()
                cfg.width = 280; cfg.height = max(1, Int(280 * scw.frame.height / max(scw.frame.width, 1)))
                cfg.showsCursor = false
                if let img = try? await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: scw), configuration: cfg), alive {
                    tiles[i].thumb.image = NSImage(cgImage: img, size: .zero)
                }
            }
        }
    }
}

/// One window glide, driven by the display's own refresh (60 or 120 Hz) rather than a timer, so frames land evenly.
/// Ease-in-out keeps the first and last steps small, which hides the moments apps are slowest to redraw.
/// Progress follows the clock, so a slow app gets fewer frames but still arrives on time.
final class Glide: NSObject {
    let w: AXUIElement, from: CGRect, to: CGRect, finish: () -> Void
    let start = CACurrentMediaTime(), dur: CFTimeInterval = 0.24
    var link: CADisplayLink?

    init(_ w: AXUIElement, from: CGRect, to: CGRect, on screen: NSScreen, finish: @escaping () -> Void) {
        self.w = w; self.from = from; self.to = to; self.finish = finish
        super.init()
        link = screen.displayLink(target: self, selector: #selector(step))
        link?.add(to: .main, forMode: .common)
    }

    @objc func step() {
        let p = min(1, (CACurrentMediaTime() - start) / dur)
        if p >= 1 { stop(); finish(); return }
        let e = CGFloat(p < 0.5 ? 4 * p * p * p : 1 - pow(-2 * p + 2, 3) / 2)
        var o = CGPoint(x: (from.minX + (to.minX - from.minX) * e).rounded(), y: (from.minY + (to.minY - from.minY) * e).rounded())
        var s = CGSize(width: (from.width + (to.width - from.width) * e).rounded(),
                       height: (from.height + (to.height - from.height) * e).rounded())
        let t0 = CACurrentMediaTime()
        // Shrinking: resize before moving, or the window hangs off the screen and macOS stretches it to the edge.
        let shrink = to.height < from.height || to.width < from.width
        func size() { if from.size != to.size, let sv = AXValueCreate(.cgSize, &s) { AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, sv) } }
        if shrink { size() }
        if let pv = AXValueCreate(.cgPoint, &o) { AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, pv) }
        if !shrink { size() }
        if CACurrentMediaTime() - t0 > 0.1 { stop(); finish() } // this app is far too slow to redraw: just land it
    }

    func stop() { link?.invalidate(); link = nil }
}

// MARK: - Controller

final class Controller {
    var switcher: Picker?
    var original: [CGWindowID: CGRect] = [:]              // frame before first snap, for ⌥↓ restore
    var lastSnap: [CGWindowID: (Snap, CGRect)] = [:]      // what we set, so stepped-size apps still match
    var beforeMax: [CGWindowID: Cols] = [:]               // width before ↑ went full screen, so ↑ again returns to its top
    let systemWide: AXUIElement = { let s = AXUIElementCreateSystemWide(); AXUIElementSetMessagingTimeout(s, 0.1); return s }()

    static let arrows: [Int: Key] = [123: .left, 124: .right, 126: .up, 125: .down]

    /// Returns true to swallow the event.
    func handle(_ type: CGEventType, _ e: CGEvent) -> Bool {
        let f = e.flags
        switch type {
        case .flagsChanged:
            if switcher != nil && !f.contains(.maskAlternate) { commitSwitcher() }
        case .keyDown:
            let k = Int(e.getIntegerValueField(.keyboardEventKeycode))
            let mods = f.intersection([.maskCommand, .maskAlternate, .maskControl, .maskShift])
            if let s = switcher {
                switch k {
                case 48: s.move(f.contains(.maskShift) ? -1 : 1)
                case 123: s.move(-1)
                case 124: s.move(1)
                case 126: s.moveRow(-1)
                case 125: s.moveRow(1)
                case 53: cancelSwitcher()
                case 36: commitSwitcher()
                default: return false
                }
                return true
            }
            // Everything below needs ⌥ (⌥Tab, ⌥ + arrows); this runs on every key press, so leave early.
            guard mods == .maskAlternate || mods == [.maskAlternate, .maskShift] else { return false }
            if k == 48 { startSwitcher(back: mods.contains(.maskShift)); return true }
            guard let key = Controller.arrows[k] else { return false }
            // ⌥⇧ + arrows snap even while typing (gives up ⌥⇧ word-selection in text).
            if mods.contains(.maskShift) || !typingInTextField() { keySnap(key); return true }
        default: break
        }
        return false
    }

    /// True only when a text cursor is in a box you can type into, so ⌥ + arrows keep jumping by word there.
    func typingInTextField() -> Bool {
        guard let el = axElement(systemWide, kAXFocusedUIElementAttribute) else { return false }
        let role: String = axGet(el, kAXRoleAttribute) ?? ""
        guard [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole].contains(role) else { return false }
        // Read-only text (chat history, web pages, logs) can hold focus too: it only counts if you can type in it.
        var editable: DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(el, kAXValueAttribute as CFString, &editable) == .success, editable.boolValue else { return false }
        // A text cursor (or selected text) shows up as a selection range.
        var range: CFTypeRef?
        return AXUIElementCopyAttributeValue(el, kAXSelectedTextRangeAttribute as CFString, &range) == .success
    }

    // ⌥Tab
    func startSwitcher(back: Bool) {
        // The window you're in now always comes first, even if its app's focus change was missed.
        NSWorkspace.shared.frontmostApplication.map { recents.noteFocused($0.processIdentifier) }
        let wins = listWindows()
        guard !wins.isEmpty else { return }
        let scr = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main!
        let p = Picker(wins, in: scr.visibleFrame)
        p.sel = back ? wins.count - 1 : min(1, wins.count - 1)
        p.onPick = { [weak self] w in self?.cancelSwitcher(); DispatchQueue.main.async { focus(w) } }
        switcher = p
        // A quick ⌥Tab tap switches without flashing the panel.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self, weak p] in
            guard let self, let p, self.switcher === p else { return }
            p.show()
        }
    }
    // Focus runs after the key event returns: it can wait on slow apps, and the keyboard must never wait with it.
    func commitSwitcher() { guard let s = switcher else { return }; let w = s.wins[s.sel]; cancelSwitcher(); DispatchQueue.main.async { focus(w) } }
    func cancelSwitcher() { switcher?.close(); switcher = nil }

    // Snapping
    var anims: [CGWindowID: Glide] = [:]
    var pending: [CGWindowID: Snap] = [:]   // where an in-flight glide is heading, so quick repeat presses chain correctly
    var restoring: Set<CGWindowID> = []
    var enhancedOff: Set<pid_t> = []

    /// Glides a window to `target`, in step with the display's refresh rate.
    func animate(_ w: AXUIElement, to target: CGRect, done: @escaping (CGRect?) -> Void) {
        let id = windowID(w)
        anims[id]?.stop()
        guard let from = axFrame(w) else { axSetFrame(w, target); done(axFrame(w)); return }
        var pid: pid_t = 0; AXUIElementGetPid(w, &pid)
        let appEl = AXUIElementCreateApplication(pid), eui = "AXEnhancedUserInterface" as CFString
        // Apps with "enhanced UI" on animate every resize themselves and stutter; switch it off while we move.
        let enhanced = (axGet(appEl, eui as String) ?? false) || enhancedOff.contains(pid)
        if enhanced { AXUIElementSetAttributeValue(appEl, eui, kCFBooleanFalse); enhancedOff.insert(pid) }
        anims[id] = Glide(w, from: from, to: target, on: screen(for: target)) { [weak self] in
            self?.anims[id] = nil
            axSetFrame(w, target)
            if enhanced { AXUIElementSetAttributeValue(appEl, eui, kCFBooleanTrue); self?.enhancedOff.remove(pid) }
            done(axFrame(w))
        }
    }

    func apply(_ w: AXUIElement, _ z: Snap, on s: NSScreen) {
        let id = windowID(w)
        if original[id] == nil, let f = axFrame(w), currentSnap(w, f) == nil { original[id] = f }
        pending[id] = z; restoring.remove(id)
        animate(w, to: rect(z, visible(s))) { [weak self] got in
            guard let self, self.pending[id] == z else { return }
            self.pending[id] = nil
            if let got { self.lastSnap[id] = (z, got) }
        }
    }

    func currentSnap(_ w: AXUIElement, _ f: CGRect) -> Snap? {
        let id = windowID(w)
        if restoring.contains(id) { return nil }
        if let z = pending[id] { return z }
        if let (z, r) = lastSnap[id], abs(r.minX - f.minX) < 2, abs(r.minY - f.minY) < 2,
           abs(r.width - f.width) < 2, abs(r.height - f.height) < 2 { return z }
        return snapOf(f, visible(screen(for: f)))
    }

    func restore(_ w: AXUIElement) {
        guard let f = axFrame(w) else { return }
        let id = windowID(w)
        let wasSnapped = currentSnap(w, f) != nil
        lastSnap[id] = nil; pending[id] = nil
        var target = original.removeValue(forKey: id)
        if target == nil && wasSnapped { // snapped by something else: settle at a comfortable centred size
            let v = visible(screen(for: f))
            target = CGRect(x: v.midX - v.width / 3, y: v.midY - v.height / 3, width: v.width * 2 / 3, height: v.height * 2 / 3)
        }
        guard let target else { return } // an ordinary window: ⌥↓ leaves it alone
        restoring.insert(id)
        animate(w, to: target) { [weak self] _ in self?.restoring.remove(id) }
    }

    func keySnap(_ key: Key) {
        guard let w = focusedWindow(), let f = axFrame(w) else { return }
        let scr = screen(for: f)
        let id = windowID(w), now = currentSnap(w, f)
        switch nextAct(now, key, wasCols: beforeMax[id]) {
        case .snap(let s):
            if s == .max { beforeMax[id] = now?.cols }
            apply(w, s, on: scr)
        case .restore: restore(w)
        case .fill(let side):
            // Front-most other windows on this screen, so the one you see beside it is the one matched.
            let others = cgWindows(.optionOnScreenOnly).compactMap { d -> CGRect? in
                guard (d[kCGWindowLayer as String] as? Int) == 0, (d[kCGWindowNumber as String] as? CGWindowID) != id,
                      (d[kCGWindowOwnerPID as String] as? pid_t) != getpid() else { return nil }
                return bounds(d)
            }
            fillBeside(side, visible(scr), others: others).map { apply(w, $0, on: scr) }
        }
    }

}

/// How far apart two window edges can be and still count as one shared line.
let edgeTol: CGFloat = 12

/// True when `p` (where the mouse went down) is on the line windows `a` and `b` share, away from its ends.
/// Grabbing a window's top, bottom, outer edges or corners leaves the neighbour alone.
func grabsSharedEdge(p: CGPoint, a: CGRect, b: CGRect) -> Bool {
    let reach: CGFloat = 10, ends: CGFloat = 24 // grab zone either side of the line; dead zone at each end
    let vStart = max(a.minY, b.minY) + ends, vEnd = min(a.maxY, b.maxY) - ends
    let hStart = max(a.minX, b.minX) + ends, hEnd = min(a.maxX, b.maxX) - ends
    for (edgeA, edgeB) in [(a.maxX, b.minX), (a.minX, b.maxX)] where abs(edgeA - edgeB) <= edgeTol {
        if abs(p.x - (edgeA + edgeB) / 2) <= reach, p.y > vStart, p.y < vEnd { return true }
    }
    for (edgeA, edgeB) in [(a.maxY, b.minY), (a.minY, b.maxY)] where abs(edgeA - edgeB) <= edgeTol {
        if abs(p.y - (edgeA + edgeB) / 2) <= reach, p.x > hStart, p.x < hEnd { return true }
    }
    return false
}

// MARK: - Divider drag

/// A window's frame after the shared line moves by `d`. Windows before the line (left/top) change their far
/// edge; windows after it move their near edge and change size the other way.
func dividerFrame(_ f: CGRect, before: Bool, vertical: Bool, d: CGFloat) -> CGRect {
    var r = f
    switch (vertical, before) {
    case (true, true):   r.size.width += d
    case (true, false):  r.origin.x += d; r.size.width -= d
    case (false, true):  r.size.height += d
    case (false, false): r.origin.y += d; r.size.height -= d
    }
    return r
}

final class FlippedView: NSView { override var isFlipped: Bool { true } }

/// Grab the line windows share and drag it, like Windows 11: each window shows a frosted stand-in with its app
/// icon that follows the mouse every frame, then the real windows are resized once when you let go.
/// Other apps can't redraw at mouse speed, so drawing the drag ourselves is the only way it stays smooth.
/// Grabbing anywhere else leaves macOS's normal one-window resize alone. Holding ⌥ on the shared line resizes just that window.
final class Divider {
    struct Side { let id: CGWindowID, pid: pid_t, frame: CGRect, before: Bool }
    static let minSize: CGFloat = 300
    var sides: [Side] = [], vertical = true
    var line: CGFloat = 0, mid: CGFloat = 0, start: CGFloat = 0, d: CGFloat = 0, lo: CGFloat = 0, hi: CGFloat = 0
    var panel: NSPanel?, origin = CGPoint.zero, views: [NSView] = [], handle = NSView()
    var active: Bool { panel != nil }
    var solo = false // ⌥ held on a shared line: one-window resize, with ⌥ hidden from macOS (it would resize both sides)

    /// Mouse went down at `p` (top-left screen coordinates). True if it's on a shared line and we take the drag.
    func begin(at p: CGPoint, flags: CGEventFlags) -> Bool {
        solo = false
        guard controller.anims.isEmpty else { return false }
        let info = cgWindows(.optionOnScreenOnly)
        // The click must land on one of the two windows (frontmost under the pointer, edge zone included),
        // not on a menu, popover or Deskhand's own ⌥Tab panel sitting above the line.
        let under = info.first { d in
            // Skip what clicks pass through: the Dock's invisible full-screen window and the pointer itself (a Window Server window).
            guard !["Dock", "Window Server"].contains(d[kCGWindowOwnerName as String] as? String ?? ""), let f = bounds(d) else { return false }
            return (d[kCGWindowAlpha as String] as? Double ?? 1) > 0 && f.insetBy(dx: -8, dy: -8).contains(p)
        }
        guard let topID = under?[kCGWindowNumber as String] as? CGWindowID else { return false } // most clicks stop here
        let me = getpid()
        let wins: [(id: CGWindowID, pid: pid_t, f: CGRect)] = info.compactMap { d in
            guard (d[kCGWindowLayer as String] as? Int) == 0, let id = d[kCGWindowNumber as String] as? CGWindowID,
                  let pid = d[kCGWindowOwnerPID as String] as? pid_t, pid != me,
                  let f = bounds(d), f.width >= 100, f.height >= 100 else { return nil }
            return (id, pid, f)
        }
        guard let top = wins.first(where: { $0.id == topID }) else { return false }
        for a in wins {
            for b in (a.id == top.id ? wins : [top]) where a.id != b.id { // every pair that includes the clicked window
                let v = abs(a.f.maxX - b.f.minX) <= edgeTol, h = abs(a.f.maxY - b.f.minY) <= edgeTol
                guard v || h, grabsSharedEdge(p: p, a: a.f, b: b.f) else { continue }
                if flags.contains(.maskAlternate) { solo = true; return false }
                vertical = v
                line = v ? (a.f.maxX + b.f.minX) / 2 : (a.f.maxY + b.f.minY) / 2
                let span = flip(screen(for: a.f).frame)
                // Every window with an edge on this line, on this screen, moves with it (e.g. two quarters beside a half).
                // shortcut: a fully hidden window lined up on the same edge moves too; filter by visibility if that bites.
                sides = wins.filter { span.intersects($0.f) }.compactMap { w in
                    let far = v ? w.f.maxX : w.f.maxY, near = v ? w.f.minX : w.f.minY
                    guard let before = abs(far - line) <= edgeTol ? true : abs(near - line) <= edgeTol ? false : nil else { return nil }
                    return Side(id: w.id, pid: w.pid, frame: w.f, before: before)
                }
                let size: (Side) -> CGFloat = { v ? $0.frame.width : $0.frame.height }
                lo = min(0, Divider.minSize - (sides.filter(\.before).map(size).min() ?? 0))
                hi = max(0, (sides.filter { !$0.before }.map(size).min() ?? 0) - Divider.minSize)
                let u = sides.map(\.frame).reduce(CGRect.null) { $0.union($1) }
                mid = v ? u.midY : u.midX
                start = v ? p.x : p.y; d = 0
                show(on: span)
                return true
            }
        }
        return false
    }

    func drag(to p: CGPoint) {
        d = min(hi, max(lo, (vertical ? p.x : p.y) - start))
        layout()
    }

    /// Mouse released: resize the real windows once, let them redraw under the stand-ins, then fade those out.
    func end() {
        guard let p = panel else { return }
        let moves = abs(d) >= 1 ? sides.map { ($0, dividerFrame($0.frame, before: $0.before, vertical: vertical, d: d)) } : []
        panel = nil; views = []; sides = []
        DispatchQueue.main.async { // outside the event tap, so slow apps can't stall the mouse
            for (s, r) in moves { findAX(pid: s.pid, wid: s.id, timeout: 0.3).map { axSetFrame($0, r) } }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                NSAnimationContext.runAnimationGroup({ $0.duration = 0.15; p.animator().alphaValue = 0 }) { p.orderOut(nil) }
            }
        }
    }

    func show(on span: CGRect) {
        origin = span.origin
        let p = overlayPanel(flip(span), shadow: false)
        p.ignoresMouseEvents = true
        let root = FlippedView(frame: NSRect(origin: .zero, size: span.size))
        p.contentView = root
        views = sides.map { s in
            let fx = frosted(radius: 10)
            fx.layer?.borderWidth = 1; fx.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
            let icon = NSImageView(image: NSRunningApplication(processIdentifier: s.pid)?.icon ?? NSImage())
            icon.imageScaling = .scaleProportionallyUpOrDown
            fx.addSubview(icon); root.addSubview(fx)
            return fx
        }
        handle = NSView(); handle.wantsLayer = true
        handle.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.9).cgColor; handle.layer?.cornerRadius = 3
        root.addSubview(handle)
        layout()
        p.orderFrontRegardless(); panel = p
    }

    func layout() {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for (s, v) in zip(sides, views) {
            let r = dividerFrame(s.frame, before: s.before, vertical: vertical, d: d).offsetBy(dx: -origin.x, dy: -origin.y)
            v.frame = r
            v.subviews.first?.frame = NSRect(x: r.width / 2 - 32, y: r.height / 2 - 32, width: 64, height: 64)
        }
        let at = line + d
        handle.frame = vertical ? NSRect(x: at - 3 - origin.x, y: mid - 30 - origin.y, width: 6, height: 60)
                                : NSRect(x: mid - 30 - origin.x, y: at - 3 - origin.y, width: 60, height: 6)
        CATransaction.commit()
    }
}

let divider = Divider()

// MARK: - App

let controller = Controller()
var tap: CFMachPort?

let tapCallback: CGEventTapCallBack = { _, type, event, _ in
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
        return Unmanaged.passUnretained(event)
    }
    switch type {
    case .leftMouseDown:    if divider.begin(at: event.location, flags: event.flags) { return nil }
    case .leftMouseDragged: if divider.active { divider.drag(to: event.location); return nil }
    case .leftMouseUp:      if divider.active { divider.end(); return nil }
    default: return controller.handle(type, event) ? nil : Unmanaged.passUnretained(event)
    }
    // A mouse event Deskhand didn't take. During a ⌥-drag on a shared line, hide ⌥ so macOS resizes one edge only.
    if divider.solo { event.flags.remove(.maskAlternate); if type == .leftMouseUp { divider.solo = false } }
    return Unmanaged.passUnretained(event)
}

/// The app icon's layout (tall pane left, two stacked right) as a menu bar template image,
/// so macOS tints it for light/dark menu bars. The faded pane mirrors the icon's dimmer bottom pane.
func menuBarIcon() -> NSImage {
    let img = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
        let r: CGFloat = 1.8
        NSColor.black.setFill()
        NSBezierPath(roundedRect: NSRect(x: 2, y: 3, width: 6.5, height: 12), xRadius: r, yRadius: r).fill()
        NSBezierPath(roundedRect: NSRect(x: 9.5, y: 9.5, width: 6.5, height: 5.5), xRadius: r, yRadius: r).fill()
        NSColor.black.withAlphaComponent(0.5).setFill()
        NSBezierPath(roundedRect: NSRect(x: 9.5, y: 3, width: 6.5, height: 5.5), xRadius: r, yRadius: r).fill()
        return true
    }
    img.isTemplate = true
    img.accessibilityDescription = "Deskhand"
    return img
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    var item: NSStatusItem!
    let loginItem = NSMenuItem(title: "Open at login", action: #selector(toggleLogin), keyEquivalent: "")
    let axItem = NSMenuItem(title: "", action: #selector(openAccessibility), keyEquivalent: "")
    let recItem = NSMenuItem(title: "", action: #selector(openScreenRecording), keyEquivalent: "")
    let restartItem = NSMenuItem(title: "Restart Deskhand", action: #selector(restart), keyEquivalent: "")
    // Sparkle checks the appcast on GitHub Releases daily and installs signed updates.
    let updater = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
    func applicationDidFinishLaunching(_ n: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = menuBarIcon()
        let menu = NSMenu(); menu.delegate = self
        menu.addItem(withTitle: "⌥⇥ switch windows · ⌥←→↑↓ snap (⌥⇧ while typing)", action: nil, keyEquivalent: "")
        menu.addItem(.separator())
        [loginItem, axItem, recItem, restartItem].forEach { $0.target = self; menu.addItem($0) }
        let updates = NSMenuItem(title: "Check for Updates…", action: #selector(SPUStandardUpdaterController.checkForUpdates(_:)), keyEquivalent: "")
        updates.target = updater; menu.addItem(updates)
        let info = Bundle.main.infoDictionary ?? [:]
        menu.addItem(withTitle: "Version \(info["CFBundleShortVersionString"] ?? "?") (\(info["CFBundleVersion"] ?? "?"))", action: nil, keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Deskhand", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.menu = menu

        if !AXIsProcessTrusted() { welcome() }
        startTap()
        recents.start()
    }

    /// First launch: say why Accessibility is needed before macOS asks. Screen Recording is asked for from the menu, only if wanted.
    func welcome() {
        NSApp.activate()
        let a = NSAlert()
        a.messageText = "Welcome to Deskhand"
        a.informativeText = """
            Deskhand needs Accessibility access to see ⌥Tab and ⌥ + arrows and to move your windows. \
            Click Continue, then turn on Deskhand in System Settings. It starts working straight away.

            Optional: allow Screen Recording from Deskhand's menu bar icon to see window previews in ⌥Tab. \
            Nothing is recorded or sent anywhere.
            """
        a.addButton(withTitle: "Continue")
        a.runModal()
        AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
    }

    /// The tap needs Accessibility permission; keep retrying until the user grants it.
    func startTap() {
        let mask = [CGEventType.keyDown, .flagsChanged, .leftMouseDown, .leftMouseDragged, .leftMouseUp]
            .reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        if let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                     eventsOfInterest: mask, callback: tapCallback, userInfo: nil) {
            tap = t
            CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, t, 0), .commonModes)
            CGEvent.tapEnable(tap: t, enable: true)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.startTap() }
        }
    }

    func menuNeedsUpdate(_ m: NSMenu) {
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
        // Screen Recording is only picked up after a restart, so say so instead of just "needed".
        axItem.title = AXIsProcessTrusted() ? "✓ Accessibility allowed" : "⚠︎ Allow Accessibility…"
        recItem.title = CGPreflightScreenCaptureAccess() ? "✓ Screen Recording allowed (previews on)"
                                                         : "⚠︎ Screen Recording: allow it, then Restart Deskhand…"
    }

    @objc func restart() {
        let cfg = NSWorkspace.OpenConfiguration(); cfg.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: cfg) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }

    func openPrivacy(_ pane: String) {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_\(pane)")!)
    }
    @objc func openScreenRecording() {
        if !CGRequestScreenCaptureAccess() { openPrivacy("ScreenCapture") } // the first call adds Deskhand to the list and asks
    }
    @objc func openAccessibility() { openPrivacy("Accessibility") }

    @objc func toggleLogin() {
        let s = SMAppService.mainApp
        do { try s.status == .enabled ? s.unregister() : s.register() }
        catch { NSAlert(error: error).runModal() }
    }
}

// MARK: - Self-test (run: Deskhand --selftest)

func selfTest() {
    let v = CGRect(x: 0, y: 25, width: 1440, height: 875)
    func r(_ c: Cols, _ rows: Rows = .all) -> CGRect { rect(Snap(cols: c, rows: rows), v) }
    for c in [Cols.left, .right, .all, .span(0, 600), .span(600, 1440)] {
        for rows in Rows.allCases { precondition(snapOf(r(c, rows), v) == Snap(cols: c, rows: rows), "snap round-trip \(c) \(rows)") }
    }
    precondition(r(.left).width + r(.right).width == v.width && r(.left, .top).height + r(.left, .bottom).height == v.height)
    precondition(snapOf(CGRect(x: 300, y: 200, width: 600, height: 400), v) == nil)
    // Every arrow sequence, walked the way keySnap does it (minus the glide). nil = restored to its own size.
    func walk(_ start: CGRect?, _ keys: [Key], others: [CGRect] = []) -> [CGRect?] {
        var f = start, was: Cols?, out: [CGRect?] = []
        for k in keys {
            let s = f.flatMap { snapOf($0, v) }
            switch nextAct(s, k, wasCols: was) {
            case .snap(let n): if n == .max { was = s?.cols }; f = rect(n, v)
            case .restore: f = nil
            case .fill(let side): if let n = fillBeside(side, v, others: others) { f = rect(n, v) }
            }
            out.append(f)
        }
        return out
    }
    let free = CGRect(x: 300, y: 200, width: 600, height: 400), M = v
    let claude = CGRect(x: 0, y: 25, width: 600, height: 875), wa = CGRect(x: 1100, y: 25, width: 340, height: 875)
    let fitR = r(.span(600, 1440)), fitL = r(.span(0, 1100))
    // ⌥→ / ⌥← repeated: half, fit beside the neighbour, half, fit… and never off the screen.
    precondition(walk(free, [.right, .right, .right, .right], others: [claude]) == [r(.right), fitR, r(.right), fitR])
    precondition(walk(free, [.left, .left, .left, .left], others: [claude, wa]) == [r(.left), fitL, r(.left), fitL]) // skips windows on its own side
    precondition(walk(r(.right), [.right], others: []) == [r(.right)])             // nothing to fit beside: stays put
    let leftDisplay = CGRect(x: -2000, y: 25, width: 1200, height: 875)            // front-most, but on the display to the left
    precondition(walk(r(.right), [.right], others: [leftDisplay, claude]) == [fitR])
    precondition(walk(r(.right), [.left, .left]) == [nil, r(.left)])               // other half → restore, then left half
    // ⌥↑ repeated: top, full screen, back to that top, full screen…
    precondition(walk(r(.right), [.up, .up, .up, .up]) == [r(.right, .top), M, r(.right, .top), M])
    precondition(walk(free, [.up, .up, .up]) == [M, r(.all, .top), M])
    // ⌥↓ repeated: bottom, then restore (shrink). Top ↓ goes back to full height.
    precondition(walk(r(.left), [.down, .down]) == [r(.left, .bottom), nil])
    precondition(walk(r(.left, .top), [.down, .down, .up]) == [r(.left), r(.left, .bottom), r(.left)])
    precondition(walk(M, [.down]) == [nil])
    // The same up/down on a fitted window keeps its fitted width.
    precondition(walk(fitR, [.up, .up, .up, .down, .down, .down, .down]) ==
                 [r(.span(600, 1440), .top), M, r(.span(600, 1440), .top), fitR, r(.span(600, 1440), .bottom), nil, nil])
    // Quarters move across, and a fitted quarter ⌥→ becomes the right half.
    precondition(walk(r(.left, .top), [.right, .left, .left]) == [r(.right, .top), r(.left, .top), r(.left)])
    precondition(walk(r(.right, .bottom), [.right]) == [r(.right)])
    precondition(walk(r(.span(600, 1440), .top), [.right]) == [r(.right, .top)])
    // Divider: two halves of a 1440-wide screen, and two stacked quarters.
    let L = CGRect(x: 0, y: 25, width: 720, height: 875), R = CGRect(x: 720, y: 25, width: 720, height: 875)
    let T = CGRect(x: 720, y: 25, width: 720, height: 437), B = CGRect(x: 720, y: 462, width: 720, height: 438)
    // Grab rule: only the middle of the shared line links.
    precondition(grabsSharedEdge(p: CGPoint(x: 721, y: 400), a: L, b: R))   // on the line
    precondition(!grabsSharedEdge(p: CGPoint(x: 721, y: 895), a: L, b: R))  // bottom end / corner
    precondition(!grabsSharedEdge(p: CGPoint(x: 721, y: 30), a: L, b: R))   // top end
    precondition(!grabsSharedEdge(p: CGPoint(x: 400, y: 899), a: L, b: R))  // left window's bottom edge
    precondition(!grabsSharedEdge(p: CGPoint(x: 1439, y: 400), a: L, b: R)) // right window's outer edge
    precondition(grabsSharedEdge(p: CGPoint(x: 900, y: 462), a: T, b: B))   // line between stacked quarters
    // ⌥Tab ↑/↓ across the groups: 5 columns, 7 on-screen windows (rows 0–1, row 1 part-filled), 6 others (rows 2–3).
    let grid = [(0,0),(1,0),(2,0),(3,0),(4,0),(0,1),(1,1),(0,2),(1,2),(2,2),(3,2),(4,2),(0,3)]
    precondition(gridNeighbour(grid, from: 6, dr: 1) == 8)   // (1,1) ↓ → (1,2), not 3 to the right
    precondition(gridNeighbour(grid, from: 8, dr: -1) == 6)  // (1,2) ↑ → (1,1)
    precondition(gridNeighbour(grid, from: 10, dr: -1) == 6) // (3,2) ↑ → closest in the short row
    precondition(gridNeighbour(grid, from: 2, dr: 1) == 6)   // (2,0) ↓ → closest in the short row
    precondition(gridNeighbour(grid, from: 12, dr: 1) == 0)  // bottom ↓ wraps to top
    // Moving the line 120 left: left half shrinks, right half grows into the space, no gap.
    let l2 = dividerFrame(L, before: true, vertical: true, d: -120), r2 = dividerFrame(R, before: false, vertical: true, d: -120)
    precondition(l2 == CGRect(x: 0, y: 25, width: 600, height: 875) && r2 == CGRect(x: 600, y: 25, width: 840, height: 875))
    precondition(dividerFrame(B, before: false, vertical: false, d: 50) == CGRect(x: 720, y: 512, width: 720, height: 388))
    // ⌥Tab order: last-used windows first (5 is on another desktop, so not in z), then the rest front to back.
    precondition(switchOrder([3, 7, 9, 5], recent: [9, 5], z: [9: 0, 7: 1, 3: 2]) == [2, 3, 1, 0])
    print("selftest ok")
}

/// Live check (run: Deskhand --testfocus): jumps to every ⌥Tab window in turn and reports whether it ended up
/// visible and in front. Moves your screens around; minimized windows are skipped so none get restored.
func testFocus() {
    let only = CommandLine.arguments.drop { $0 != "--testfocus" }.dropFirst().first // optional: test windows whose name contains this
    let all = listWindows(), wins = all.filter { only == nil || $0.label.contains(only!) }, back = all.first
    var failed = 0
    for w in wins where !w.minimized {
        focus(w)
        RunLoop.main.run(until: Date() + 2.5) // lets the delayed raise and the desktop switch finish
        let on = cgWindows(.optionOnScreenOnly)
        let visible = on.contains { ($0[kCGWindowNumber as String] as? CGWindowID) == w.id }
        let topOfApp = on.first { ($0[kCGWindowOwnerPID as String] as? pid_t) == w.app.processIdentifier && ($0[kCGWindowLayer as String] as? Int) == 0 &&
            (bounds($0).map { $0.width >= 100 && $0.height >= 100 } ?? false) } // skip helper bits like Word's 66×20 window
        let inFront = (topOfApp?[kCGWindowNumber as String] as? CGWindowID) == w.id
        let appFront = NSWorkspace.shared.frontmostApplication?.processIdentifier == w.app.processIdentifier
        let ok = visible && inFront && appFront
        if !ok { failed += 1 }
        print("\(ok ? "PASS" : "FAIL")  started \(w.onScreen ? "here " : "away ")  visible=\(visible) front=\(inFront) appActive=\(appFront)  \(w.label)")
    }
    back.map(focus)
    print("\(failed) failed of \(wins.filter { !$0.minimized }.count)")
}

/// Live check (run: Deskhand --testkeys, with another app in front): opens two throwaway windows in a helper app and,
/// on every display, drives ⌥ + arrows on one beside the other, then checks ⌥Tab's last-used order. Your windows stay put.
func testKeys() {
    var failed = 0, total = 0
    func check(_ ok: Bool, _ what: String) { total += 1; if !ok { failed += 1 }; print("\(ok ? "PASS" : "FAIL")  \(what)") }
    func settle(_ s: Double = 0.7) { RunLoop.main.run(until: Date() + s) }
    guard let c = focusedWindow() else { print("needs another app's window in front"); return }
    let helper = Process()
    helper.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]); helper.arguments = ["--testwindows"]
    try? helper.run(); settle(2)
    defer { helper.terminate() }
    guard let wins = axWindows(helper.processIdentifier, timeout: 1), wins.count == 2 else { print("helper windows missing"); return }
    let sorted = wins.sorted { (axGet($0, kAXTitleAttribute) ?? "") < (axGet($1, kAXTitleAttribute) ?? "") }
    let (a, b) = (sorted[0], sorted[1])
    func win(_ el: AXUIElement) -> Win? { listWindows().first { $0.id == windowID(el) } }
    func near(_ x: CGRect?, _ y: CGRect) -> Bool { guard let x else { return false }
        return abs(x.minX - y.minX) < 3 && abs(x.minY - y.minY) < 3 && abs(x.width - y.width) < 3 && abs(x.height - y.height) < 3 }

    for s in NSScreen.screens {
        // b sits on the left at 600 wide, a starts as an ordinary window.
        let v = visible(s)
        print("— \(s.localizedName) \(v)")
        axSetFrame(b, CGRect(x: v.minX, y: v.minY, width: 600, height: v.height))
        let free = CGRect(x: v.minX + 300, y: v.minY + 150, width: 700, height: 450)
        axSetFrame(a, free)
        win(b).map(focus); settle(); win(a).map(focus); settle()
        let fit = Cols.span(axFrame(b)!.maxX, v.maxX)
        func r(_ c: Cols, _ rows: Rows = .all) -> CGRect { rect(Snap(cols: c, rows: rows), v) }
        let steps: [(Key, CGRect, String)] = [
            (.right, r(.right), "→ right half"), (.right, r(fit), "→ fits beside the left window"), (.right, r(.right), "→ right half again"),
            (.right, r(fit), "→ fits beside again"), (.up, r(fit, .top), "↑ top of the fitted width"), (.up, v, "↑ full screen"),
            (.up, r(fit, .top), "↑ back to the top"), (.down, r(fit), "↓ full height"), (.down, r(fit, .bottom), "↓ bottom"),
            (.down, free, "↓ restores its own size"), (.left, r(.left), "← left half"), (.up, r(.left, .top), "↑ top-left"),
            (.up, v, "↑ full screen"), (.up, r(.left, .top), "↑ back to top-left"), (.right, r(.right, .top), "→ top-right"),
            (.down, r(.right), "↓ right half"), (.down, r(.right, .bottom), "↓ bottom-right"), (.down, free, "↓ restores"),
        ]
        for (k, want, what) in steps {
            controller.keySnap(k); settle()
            check(near(axFrame(a), want), "\(what)   got \(axFrame(a).map { "\($0)" } ?? "nil")")
        }
        // Linked resize: halves side by side, the shared line dragged left then right; both windows land exactly.
        axSetFrame(b, r(.left)); axSetFrame(a, r(.right)); settle(0.3)
        for d: CGFloat in [-150, 260] {
            let (fb, fa) = (axFrame(b)!, axFrame(a)!)
            let (wb, wa) = (dividerFrame(fb, before: true, vertical: true, d: d), dividerFrame(fa, before: false, vertical: true, d: d))
            axSetFrame(b, wb); axSetFrame(a, wa); settle(0.3)
            check(near(axFrame(b), wb) && near(axFrame(a), wa), "linked resize, line moved \(Int(d))   got \(axFrame(b)!) \(axFrame(a)!)")
        }
    }

    // ⌥Tab: a quick tap goes back to the exact window you came from, not just its app.
    recents.start()
    func quickTap() -> Win? {
        NSWorkspace.shared.frontmostApplication.map { recents.noteFocused($0.processIdentifier) } // as startSwitcher does
        let l = listWindows(); return l.count > 1 ? l[1] : nil
    }
    print("— ⌥Tab")
    win(a).map(focus); settle(); win(c).map(focus); settle()
    check(quickTap()?.id == windowID(a), "⌥Tab from another app returns to the window you came from")
    win(a).map(focus); settle()
    raise(b); settle() // like clicking the app's other window
    win(c).map(focus); settle()
    check(quickTap()?.id == windowID(b), "⌥Tab returns to the window you clicked last, not its app's other one")
    quickTap().map(focus); settle()
    check(quickTap()?.id == windowID(c), "⌥Tab again flips back")
    quickTap().map(focus); settle()
    check(quickTap()?.id == windowID(b), "and again flips forward")
    win(c).map(focus); settle()
    print("\(failed) failed of \(total)")
}

/// Helper app for --testkeys: two plain resizable windows.
func testWindows() {
    NSApplication.shared.setActivationPolicy(.regular)
    let wins = ["Deskhand test A", "Deskhand test B"].map { t in
        let w = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 500, height: 350),
                         styleMask: [.titled, .resizable, .closable, .miniaturizable], backing: .buffered, defer: false)
        w.title = t; w.isReleasedWhenClosed = false; w.makeKeyAndOrderFront(nil); return w
    }
    NSApp.activate()
    withExtendedLifetime(wins) { NSApplication.shared.run() }
}

if CommandLine.arguments.contains("--selftest") { selfTest(); exit(0) }
// Inside a running app, so macOS reports each display's real usable area (it leaves out the menu bar).
if CommandLine.arguments.contains("--testkeys") { DispatchQueue.main.async { testKeys(); exit(0) }; NSApplication.shared.run() }
if CommandLine.arguments.contains("--testwindows") { testWindows() }
if CommandLine.arguments.contains("--testfocus") { testFocus(); exit(0) }

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
