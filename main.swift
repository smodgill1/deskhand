// Deskhand: ⌥Tab window switcher + Windows-style window snapping for macOS.
import Cocoa
import ScreenCaptureKit
import ServiceManagement

// Private but long-stable API (used by AltTab, Rectangle, etc.) to map an AX window to its CGWindowID.
@_silgen_name("_AXUIElementGetWindow") @discardableResult
func _AXUIElementGetWindow(_ el: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

// MARK: - Accessibility helpers

func axGet<T>(_ el: AXUIElement, _ attr: String) -> T? {
    var v: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success else { return nil }
    return v as? T
}

func axElement(_ el: AXUIElement, _ attr: String) -> AXUIElement? {
    var v: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success, let v,
          CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
    return (v as! AXUIElement)
}

func axFrame(_ w: AXUIElement) -> CGRect? {
    func val(_ a: String) -> AXValue? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(w, a as CFString, &v) == .success, let v,
              CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        return (v as! AXValue)
    }
    guard let p = val(kAXPositionAttribute), let s = val(kAXSizeAttribute) else { return nil }
    var pt = CGPoint.zero, sz = CGSize.zero
    AXValueGetValue(p, .cgPoint, &pt); AXValueGetValue(s, .cgSize, &sz)
    return CGRect(origin: pt, size: sz)
}

func axSetFrame(_ w: AXUIElement, _ r: CGRect) {
    var o = r.origin, s = r.size
    guard let pv = AXValueCreate(.cgPoint, &o), let sv = AXValueCreate(.cgSize, &s) else { return }
    // position → size → position: moving first lets the size fit, repeating fixes apps that clamp.
    AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, pv)
    AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, sv)
    AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, pv)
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

/// Every standard window of every regular app, front-most first (z-order ≈ most recently used).
func listWindows() -> [Win] {
    let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    var z: [CGWindowID: Int] = [:]
    for (i, d) in info.enumerated() where (d[kCGWindowLayer as String] as? Int) == 0 {
        if let n = d[kCGWindowNumber as String] as? CGWindowID { z[n] = i }
    }
    var out: [(Win, Int)] = []
    let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
    for app in apps {
        let el = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(el, 0.25) // a hung app must not freeze the switcher
        guard let wins: [AXUIElement] = axGet(el, kAXWindowsAttribute) else { continue }
        for w in wins where (axGet(w, kAXSubroleAttribute) as String?) == kAXStandardWindowSubrole {
            let win = Win(ax: w, id: windowID(w), app: app, title: axGet(w, kAXTitleAttribute) ?? "",
                          minimized: axGet(w, kAXMinimizedAttribute) ?? false)
            out.append((win, out.count))
        }
    }
    // Accessibility only lists windows on the desktops you can see. The window server also knows the rest
    // (other desktops, full-screen apps); add those it reports with a real title and size.
    // shortcut: titled + ≥200×150 is a heuristic for "real window"; tighten it if phantom tiles appear in the log.
    let seen = Set(out.map { $0.0.id })
    let byPid = Dictionary(apps.map { ($0.processIdentifier, $0) }, uniquingKeysWith: { a, _ in a })
    let all = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    for d in all where (d[kCGWindowLayer as String] as? Int) == 0 {
        guard let id = d[kCGWindowNumber as String] as? CGWindowID, !seen.contains(id),
              let pid = d[kCGWindowOwnerPID as String] as? pid_t, let app = byPid[pid],
              let name = d[kCGWindowName as String] as? String, !name.isEmpty,
              let bd = d[kCGWindowBounds as String] as? NSDictionary,
              let b = CGRect(dictionaryRepresentation: bd), b.width >= 200, b.height >= 150,
              (d[kCGWindowAlpha as String] as? Double ?? 1) > 0,
              // Ghosts of closed windows (e.g. Safari's Settings) stay in the full list but can't be looked up alone.
              !((CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]]) ?? []).isEmpty else { continue }
        out.append((Win(ax: nil, id: id, app: app, title: name, minimized: false), out.count))
    }
    // The on-screen window list is exactly what's visible now, so it also decides the ring (slow apps included).
    return out.sorted { (z[$0.0.id] ?? Int.max, $0.1) < (z[$1.0.id] ?? Int.max, $1.1) }
        .map { var w = $0.0; w.onScreen = z[w.id] != nil; return w }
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
    var w = wid
    withUnsafeBytes(of: &w) { for i in 0..<4 { bytes[0x3c + i] = $0[i] } }
    for i in 0x20..<0x30 { bytes[i] = 0xff }
    bytes[0x08] = 0x01; SLPSPostEventRecordTo(&psn, &bytes[0])
    bytes[0x08] = 0x02; SLPSPostEventRecordTo(&psn, &bytes[0])
}

/// Finds the window's accessibility handle, waiting longer than the switcher does (slow apps like Office).
func findAX(_ w: Win, timeout: Float) -> AXUIElement? { findAX(pid: w.app.processIdentifier, wid: w.id, timeout: timeout) }
func findAX(pid: pid_t, wid: CGWindowID, timeout: Float) -> AXUIElement? {
    let appEl = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(appEl, timeout)
    let wins: [AXUIElement] = axGet(appEl, kAXWindowsAttribute) ?? []
    return wins.first { windowID($0) == wid }
}

@_silgen_name("_AXUIElementCreateWithRemoteToken")
func _AXUIElementCreateWithRemoteToken(_ data: CFData) -> Unmanaged<AXUIElement>?

/// Windows on other desktops aren't in an app's window list, but they still have accessibility handles.
/// Build candidate handles by id (pid + "coco" + element id, AltTab's technique) until one matches the window.
func axOnOtherDesktop(_ w: Win) -> AXUIElement? {
    var token = Data(count: 20)
    var pid = w.app.processIdentifier, zero: Int32 = 0, magic: Int32 = 0x636f636f
    token.replaceSubrange(0..<4, with: Data(bytes: &pid, count: 4))
    token.replaceSubrange(4..<8, with: Data(bytes: &zero, count: 4))
    token.replaceSubrange(8..<12, with: Data(bytes: &magic, count: 4))
    let start = CACurrentMediaTime()
    for var id in UInt64(0)..<1000 where CACurrentMediaTime() - start < 0.3 {
        token.replaceSubrange(12..<20, with: Data(bytes: &id, count: 8))
        guard let el = _AXUIElementCreateWithRemoteToken(token as CFData)?.takeRetainedValue() else { continue }
        if windowID(el) == w.id { return el }
    }
    return nil
}

func isOnScreen(_ id: CGWindowID) -> Bool {
    let d = (CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]])?.first
    return d?[kCGWindowIsOnscreen as String] as? Bool ?? false
}

/// Brings one exact window forward, switching desktops if it's on another one. Apps differ in what moves macOS
/// to another desktop, so this tries two ways, tested per app with `Deskhand --testfocus`:
/// 1. Raise the window's accessibility handle (works for most apps, e.g. Grok Bot, Word, Claude).
/// 2. If it's still not visible, activate the app the way a Dock click does (Teams and Activity Monitor ignore 1),
///    then raise the exact window once we've arrived.
func focus(_ w: Win) {
    let ax = w.ax ?? findAX(w, timeout: 0.5) ?? (w.onScreen ? nil : axOnOtherDesktop(w))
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

enum Zone: CaseIterable { case left, right, max, tl, tr, bl, br }
enum Key { case left, right, up, down }
enum Act: Equatable { case snap(Zone), restore, toScreen(Int, Zone) }

/// Flips between AppKit (bottom-left origin) and AX (top-left origin); the formula is its own inverse.
func flip(_ r: CGRect) -> CGRect {
    let h = NSScreen.screens.first?.frame.maxY ?? 0
    return CGRect(x: r.minX, y: h - r.maxY, width: r.width, height: r.height)
}

func rect(_ z: Zone, _ v: CGRect) -> CGRect {
    let hw = (v.width / 2).rounded(.down), hh = (v.height / 2).rounded(.down)
    switch z {
    case .left:  return CGRect(x: v.minX, y: v.minY, width: hw, height: v.height)
    case .right: return CGRect(x: v.minX + hw, y: v.minY, width: v.width - hw, height: v.height)
    case .max:   return v
    case .tl:    return CGRect(x: v.minX, y: v.minY, width: hw, height: hh)
    case .tr:    return CGRect(x: v.minX + hw, y: v.minY, width: v.width - hw, height: hh)
    case .bl:    return CGRect(x: v.minX, y: v.minY + hh, width: hw, height: v.height - hh)
    case .br:    return CGRect(x: v.minX + hw, y: v.minY + hh, width: v.width - hw, height: v.height - hh)
    }
}

/// Which zone a frame sits in. Tolerance covers apps that size in steps (Terminal rows, etc.).
func zoneOf(_ f: CGRect, _ v: CGRect, tol: CGFloat = 40) -> Zone? {
    Zone.allCases.first { z in
        let r = rect(z, v)
        return abs(r.minX - f.minX) <= tol && abs(r.minY - f.minY) <= tol &&
               abs(r.width - f.width) <= tol && abs(r.height - f.height) <= tol
    }
}

/// Windows' Win+arrow behaviour, with ⌥ instead of ⊞.
func nextAct(_ z: Zone?, _ k: Key) -> Act {
    switch (k, z) {
    case (.left, .left?):   return .toScreen(-1, .right)
    case (.left, .right?):  return .restore
    case (.left, .tr?):     return .snap(.tl)
    case (.left, .br?):     return .snap(.bl)
    case (.left, _):        return .snap(.left)
    case (.right, .right?): return .toScreen(1, .left)
    case (.right, .left?):  return .restore
    case (.right, .tl?):    return .snap(.tr)
    case (.right, .bl?):    return .snap(.br)
    case (.right, _):       return .snap(.right)
    case (.up, .left?):     return .snap(.tl)
    case (.up, .right?):    return .snap(.tr)
    case (.up, .bl?):       return .snap(.left)
    case (.up, .br?):       return .snap(.right)
    case (.up, _):          return .snap(.max)
    case (.down, .left?):   return .snap(.bl)
    case (.down, .right?):  return .snap(.br)
    case (.down, .tl?):     return .snap(.left)
    case (.down, .tr?):     return .snap(.right)
    case (.down, _):        return .restore
    }
}

func screens() -> [NSScreen] { NSScreen.screens.sorted { $0.frame.minX < $1.frame.minX } }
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
        let cell: (Int) -> (Int, Int) = { i in
            n <= k ? (i, 0) : i < g ? (i % k, i / k) : ((i - g) % k, groupRows + (i - g) / k)
        }
        cells = (0..<n).map(cell)
        let rows = n <= k ? 1 : groupRows + (n - g + k - 1) / k
        let w = CGFloat(k) * Tile.W + CGFloat(k - 1) * gap + 2 * pad
        let h = CGFloat(rows) * Tile.H + CGFloat(rows - 1) * gap + 2 * pad
        panel = NSPanel(contentRect: NSRect(x: area.midX - w / 2, y: area.midY - h / 2, width: w, height: h),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .popUpMenu; panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        let fx = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: w, height: h))
        fx.material = .hudWindow; fx.blendingMode = .behindWindow; fx.state = .active
        fx.wantsLayer = true; fx.layer?.cornerRadius = 20; fx.layer?.masksToBounds = true
        panel.contentView = fx
        for (i, win) in wins.enumerated() {
            let t = Tile(win), (c, r) = cell(i)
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
        var o = CGPoint(x: from.minX + (to.minX - from.minX) * e, y: from.minY + (to.minY - from.minY) * e)
        var s = CGSize(width: (from.width + (to.width - from.width) * e).rounded(),
                       height: (from.height + (to.height - from.height) * e).rounded())
        let t0 = CACurrentMediaTime()
        if let pv = AXValueCreate(.cgPoint, &o) { AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, pv) }
        if from.size != to.size, let sv = AXValueCreate(.cgSize, &s) { AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, sv) }
        if CACurrentMediaTime() - t0 > 0.1 { stop(); finish() } // this app is far too slow to redraw: just land it
    }

    func stop() { link?.invalidate(); link = nil }
}

// MARK: - Controller

final class Controller {
    var switcher: Picker?
    var original: [CGWindowID: CGRect] = [:]              // frame before first snap, for ⌥↓ restore
    var lastSnap: [CGWindowID: (Zone, CGRect)] = [:]      // what we set, so stepped-size apps still match
    let systemWide: AXUIElement = { let s = AXUIElementCreateSystemWide(); AXUIElementSetMessagingTimeout(s, 0.1); return s }()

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
            if k == 48 && (mods == .maskAlternate || mods == [.maskAlternate, .maskShift]) {
                startSwitcher(back: mods.contains(.maskShift)); return true
            }
            let arrows: [Int: Key] = [123: .left, 124: .right, 126: .up, 125: .down]
            if mods == .maskAlternate, let key = arrows[k], !typingInTextField() { keySnap(key); return true }
            // ⌥⇧ + arrows snap even while typing (gives up ⌥⇧ word-selection in text).
            if mods == [.maskAlternate, .maskShift], let key = arrows[k] { keySnap(key); return true }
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
    var pending: [CGWindowID: Zone] = [:]   // where an in-flight glide is heading, so quick repeat presses chain correctly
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

    func apply(_ w: AXUIElement, _ z: Zone, on s: NSScreen) {
        let id = windowID(w)
        if original[id] == nil, let f = axFrame(w), currentZone(w, f) == nil { original[id] = f }
        pending[id] = z; restoring.remove(id)
        animate(w, to: rect(z, visible(s))) { [weak self] got in
            guard let self, self.pending[id] == z else { return }
            self.pending[id] = nil
            if let got { self.lastSnap[id] = (z, got) }
        }
    }

    func currentZone(_ w: AXUIElement, _ f: CGRect) -> Zone? {
        let id = windowID(w)
        if restoring.contains(id) { return nil }
        if let z = pending[id] { return z }
        if let (z, r) = lastSnap[id], abs(r.minX - f.minX) < 2, abs(r.minY - f.minY) < 2,
           abs(r.width - f.width) < 2, abs(r.height - f.height) < 2 { return z }
        return zoneOf(f, visible(screen(for: f)))
    }

    func restore(_ w: AXUIElement) {
        guard let f = axFrame(w) else { return }
        let id = windowID(w)
        let wasSnapped = currentZone(w, f) != nil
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
        switch nextAct(currentZone(w, f), key) {
        case .snap(let z): apply(w, z, on: scr)
        case .restore: restore(w)
        case .toScreen(let d, let z):
            let all = screens()
            guard let i = all.firstIndex(of: scr), all.indices.contains(i + d) else { return }
            apply(w, z, on: all[i + d])
        }
    }

}

/// True when `p` (where the mouse went down) is on the line windows `a` and `b` share, away from its ends.
/// Grabbing a window's top, bottom, outer edges or corners leaves the neighbour alone.
func grabsSharedEdge(p: CGPoint, a: CGRect, b: CGRect, tol: CGFloat = 12, reach: CGFloat = 10, ends: CGFloat = 24) -> Bool {
    let vStart = max(a.minY, b.minY) + ends, vEnd = min(a.maxY, b.maxY) - ends
    let hStart = max(a.minX, b.minX) + ends, hEnd = min(a.maxX, b.maxX) - ends
    for (edgeA, edgeB) in [(a.maxX, b.minX), (a.minX, b.maxX)] where abs(edgeA - edgeB) <= tol {
        if abs(p.x - (edgeA + edgeB) / 2) <= reach, p.y > vStart, p.y < vEnd { return true }
    }
    for (edgeA, edgeB) in [(a.maxY, b.minY), (a.minY, b.maxY)] where abs(edgeA - edgeB) <= tol {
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
        let me = getpid()
        let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let wins: [(id: CGWindowID, pid: pid_t, f: CGRect)] = info.compactMap { d in
            guard (d[kCGWindowLayer as String] as? Int) == 0, let id = d[kCGWindowNumber as String] as? CGWindowID,
                  let pid = d[kCGWindowOwnerPID as String] as? pid_t, pid != me,
                  let bd = d[kCGWindowBounds as String] as? NSDictionary, let f = CGRect(dictionaryRepresentation: bd),
                  f.width >= 100, f.height >= 100 else { return nil }
            return (id, pid, f)
        }
        // The click must land on one of the two windows (frontmost under the pointer, edge zone included),
        // not on a menu, popover or Deskhand's own ⌥Tab panel sitting above the line.
        let under = info.first { d in
            // Skip what clicks pass through: the Dock's invisible full-screen window and the pointer itself (a Window Server window).
            guard !["Dock", "Window Server"].contains(d[kCGWindowOwnerName as String] as? String ?? ""),
                  let bd = d[kCGWindowBounds as String] as? NSDictionary, let f = CGRect(dictionaryRepresentation: bd) else { return false }
            return (d[kCGWindowAlpha as String] as? Double ?? 1) > 0 && f.insetBy(dx: -8, dy: -8).contains(p)
        }
        guard let topID = under?[kCGWindowNumber as String] as? CGWindowID,
              let top = wins.first(where: { $0.id == topID }) else { return false }
        for a in wins {
            for b in wins where a.id != b.id && (a.id == top.id || b.id == top.id) {
                let v = abs(a.f.maxX - b.f.minX) <= 12, h = abs(a.f.maxY - b.f.minY) <= 12
                guard v || h, grabsSharedEdge(p: p, a: a.f, b: b.f) else { continue }
                if flags.contains(.maskAlternate) { solo = true; return false }
                vertical = v
                line = v ? (a.f.maxX + b.f.minX) / 2 : (a.f.maxY + b.f.minY) / 2
                let span = flip(screen(for: a.f).frame)
                // Every window with an edge on this line, on this screen, moves with it (e.g. two quarters beside a half).
                // shortcut: a fully hidden window lined up on the same edge moves too; filter by visibility if that bites.
                sides = wins.filter { span.intersects($0.f) }.compactMap { w in
                    let far = v ? w.f.maxX : w.f.maxY, near = v ? w.f.minX : w.f.minY
                    return abs(far - line) <= 12 ? Side(id: w.id, pid: w.pid, frame: w.f, before: true)
                         : abs(near - line) <= 12 ? Side(id: w.id, pid: w.pid, frame: w.f, before: false) : nil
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
        let p = NSPanel(contentRect: flip(span), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.level = .popUpMenu; p.isOpaque = false; p.backgroundColor = .clear; p.hasShadow = false; p.ignoresMouseEvents = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        let root = FlippedView(frame: NSRect(origin: .zero, size: span.size))
        p.contentView = root
        views = sides.map { s in
            let fx = NSVisualEffectView()
            fx.material = .hudWindow; fx.blendingMode = .behindWindow; fx.state = .active
            fx.wantsLayer = true; fx.layer?.cornerRadius = 10; fx.layer?.masksToBounds = true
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
    case .leftMouseDown:
        if divider.begin(at: event.location, flags: event.flags) { return nil }
        if divider.solo { event.flags.remove(.maskAlternate) }
        return Unmanaged.passUnretained(event)
    case .leftMouseDragged:
        if divider.active { divider.drag(to: event.location); return nil }
        if divider.solo { event.flags.remove(.maskAlternate) }
        return Unmanaged.passUnretained(event)
    case .leftMouseUp:
        if divider.active { divider.end(); return nil }
        if divider.solo { event.flags.remove(.maskAlternate); divider.solo = false }
        return Unmanaged.passUnretained(event)
    default: return controller.handle(type, event) ? nil : Unmanaged.passUnretained(event)
    }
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
    let updateItem = NSMenuItem(title: "Update from GitHub", action: #selector(update), keyEquivalent: "")
    func applicationDidFinishLaunching(_ n: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = menuBarIcon()
        let menu = NSMenu(); menu.delegate = self
        menu.addItem(withTitle: "⌥⇥ switch windows · ⌥←→↑↓ snap (⌥⇧ while typing)", action: nil, keyEquivalent: "")
        menu.addItem(.separator())
        [loginItem, axItem, recItem, restartItem, updateItem].forEach { $0.target = self; menu.addItem($0) }
        let version = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        menu.addItem(withTitle: "Version \(version)", action: nil, keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Deskhand", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.menu = menu

        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        AXIsProcessTrustedWithOptions(opts)
        if !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }
        startTap()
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

    /// Pulls the latest code from GitHub into Application Support and runs its build.sh, which installs and relaunches.
    @objc func update() {
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-lc", """
            set -e
            D="$HOME/Library/Application Support/Deskhand/src"
            if [ -d "$D/.git" ]; then git -C "$D" pull --ff-only; else git clone https://github.com/smodgill1/deskhand.git "$D"; fi
            "$D/build.sh"
            """]
        p.standardOutput = out; p.standardError = out
        // On success build.sh quits this copy and opens the new one, so only a failure gets here.
        p.terminationHandler = { p in
            guard p.terminationStatus != 0 else { return }
            let log = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            DispatchQueue.main.async {
                let a = NSAlert(); a.messageText = "Update failed"; a.informativeText = String(log.suffix(1500)); a.runModal()
            }
        }
        do { try p.run() } catch { NSAlert(error: error).runModal() }
    }

    @objc func restart() {
        let cfg = NSWorkspace.OpenConfiguration(); cfg.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: cfg) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }

    @objc func openScreenRecording() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
    }

    @objc func toggleLogin() {
        let s = SMAppService.mainApp
        do { try s.status == .enabled ? s.unregister() : s.register() }
        catch { NSAlert(error: error).runModal() }
    }

    @objc func openAccessibility() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }
}

// MARK: - Self-test (run: Deskhand --selftest)

func selfTest() {
    let v = CGRect(x: 0, y: 25, width: 1440, height: 875)
    for z in Zone.allCases { precondition(zoneOf(rect(z, v), v) == z, "zone round-trip \(z)") }
    precondition(rect(.left, v).width + rect(.right, v).width == v.width)
    precondition(rect(.tl, v).height + rect(.bl, v).height == v.height)
    precondition(zoneOf(CGRect(x: 300, y: 200, width: 600, height: 400), v) == nil)
    precondition(nextAct(nil, .left) == .snap(.left))
    precondition(nextAct(.left, .left) == .toScreen(-1, .right))
    precondition(nextAct(.right, .left) == .restore)
    precondition(nextAct(.left, .up) == .snap(.tl))
    precondition(nextAct(.left, .down) == .snap(.bl))
    precondition(nextAct(.tl, .right) == .snap(.tr))
    precondition(nextAct(.max, .down) == .restore)
    precondition(nextAct(nil, .up) == .snap(.max))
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
    print("selftest ok")
}

/// Live check (run: Deskhand --testfocus): jumps to every ⌥Tab window in turn and reports whether it ended up
/// visible and in front. Moves your screens around; minimized windows are skipped so none get restored.
func testFocus() {
    let only = CommandLine.arguments.drop { $0 != "--testfocus" }.dropFirst().first // optional: test windows whose name contains this
    let wins = listWindows().filter { only == nil || $0.label.contains(only!) }, back = listWindows().first
    var failed = 0
    for w in wins where !w.minimized {
        focus(w)
        RunLoop.main.run(until: Date() + 2.5) // lets the delayed raise and the desktop switch finish
        let on = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let visible = on.contains { ($0[kCGWindowNumber as String] as? CGWindowID) == w.id }
        let topOfApp = on.first { ($0[kCGWindowOwnerPID as String] as? pid_t) == w.app.processIdentifier && ($0[kCGWindowLayer as String] as? Int) == 0 }
        let inFront = (topOfApp?[kCGWindowNumber as String] as? CGWindowID) == w.id
        let appFront = NSWorkspace.shared.frontmostApplication?.processIdentifier == w.app.processIdentifier
        let ok = visible && inFront && appFront
        if !ok { failed += 1 }
        print("\(ok ? "PASS" : "FAIL")  started \(w.onScreen ? "here " : "away ")  visible=\(visible) front=\(inFront) appActive=\(appFront)  \(w.label)")
    }
    back.map(focus)
    print("\(failed) failed of \(wins.filter { !$0.minimized }.count)")
}

if CommandLine.arguments.contains("--selftest") { selfTest(); exit(0) }
if CommandLine.arguments.contains("--testfocus") { testFocus(); exit(0) }

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
