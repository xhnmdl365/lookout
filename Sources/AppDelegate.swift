// The floating panel, the menu bar icon and the debug triggers.
import SwiftUI
import AppKit

// The panel floats beside whatever app the user works in, so a click on it should act at once,
// not just bring it forward and wait for a second click. Views decide that one by one, and the
// ones SwiftUI makes inside a scroll view say no; becoming key before the click is handled
// makes it an ordinary click for all of them.
final class FloatingPanel: NSPanel {
    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown || event.type == .rightMouseDown, !isKeyWindow { makeKey() }
        super.sendEvent(event)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    var panel: NSPanel!
    var statusItem: NSStatusItem!
    var renderTimer: Timer?
    var store: Store!
    var renderWindow: NSWindow?  // the offscreen copy being drawn for render-now
    var pendingJump: String?

    @objc func showPanel() {
        if panel.isMiniaturized { panel.deminiaturize(nil) }
        panel.orderFrontRegardless()
    }
    @objc func quit() { NSApp.terminate(nil) }

    // Closing the panel (close button or Esc) only hides it; the Dock or menu bar icon brings it back.
    func windowWillClose(_ notification: Notification) {
        log("panel closed (event: \(NSApp.currentEvent.map { "\($0.type.rawValue)" } ?? "none"))")
    }

    func applicationWillTerminate(_ notification: Notification) { log("terminate") }

    // MARK: Keeping the panel on its screen

    // Where the user put the panel: which screen, and where on it. A saved frame alone is a point
    // in the space all screens share, measured from the main screen, so when a monitor that
    // becomes the main screen is plugged in, the same point lands on another screen.
    private struct Placement: Codable {
        var screen: String  // the display's UUID, which stays the same across reconnections
        var left: Double    // from the screen's left edge to the panel's
        var top: Double     // from the screen's top edge to the panel's
    }
    private let placementKey = "panelPlacement"

    private func screenID(_ screen: NSScreen) -> String? {
        guard let n = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let uuid = CGDisplayCreateUUIDFromDisplayID(n.uint32Value)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(nil, uuid) as String
    }

    private func savePlacement() {
        guard let screen = panel.screen, let id = screenID(screen) else { return }
        let p = Placement(screen: id, left: panel.frame.minX - screen.frame.minX, top: screen.frame.maxY - panel.frame.maxY)
        UserDefaults.standard.set(try? JSONEncoder().encode(p), forKey: placementKey)
    }

    private func describePanel() -> String {
        "panel on \(panel.screen?.localizedName ?? "no screen") at \(Int(panel.frame.minX)),\(Int(panel.frame.minY))"
    }

    // Puts the panel back where the user left it, if that screen is connected; otherwise it stays
    // where macOS put it, and goes back once that screen returns.
    private func restorePlacement() {
        guard let data = UserDefaults.standard.data(forKey: placementKey),
              let p = try? JSONDecoder().decode(Placement.self, from: data) else { return log("no placement to restore") }
        guard let screen = NSScreen.screens.first(where: { screenID($0) == p.screen }) else {
            return log("placement's screen isn't connected; \(describePanel())")
        }
        let f = screen.visibleFrame, size = panel.frame.size
        let x = min(max(screen.frame.minX + p.left, f.minX), f.maxX - size.width)
        let y = min(max(screen.frame.maxY - p.top - size.height, f.minY), f.maxY - size.height)
        let target = NSRect(origin: NSPoint(x: x, y: y), size: size)
        guard target != panel.frame else { return log("panel already in place on \(screen.localizedName)") }
        panel.setFrame(target, display: true)
        log("panel put back on its screen")
    }

    // Only the user's own moves count: macOS also moves the panel when screens change, and those
    // must not replace where the user put it.
    func windowDidMove(_ notification: Notification) {
        if NSEvent.pressedMouseButtons & 1 != 0 { savePlacement() }
    }

    // macOS reports putting the panel back on another screen as a resize, with no mouse down.
    func windowDidResize(_ notification: Notification) {
        if NSEvent.pressedMouseButtons & 1 != 0 { savePlacement() }
    }

    // The panel's frame as macOS saved it: "x y width height", then the screen's.
    private func savedFrame() -> NSRect? {
        let n = (UserDefaults.standard.string(forKey: "NSWindow Frame ClaudeTasksPanel") ?? "")
            .split(separator: " ").compactMap { Double($0) }
        return n.count >= 4 ? NSRect(x: n[0], y: n[1], width: n[2], height: n[3]) : nil
    }

    @objc private func screensChanged() {
        // macOS has usually moved its windows by the time it reports the change, but can keep
        // rearranging them for a moment after, so this waits.
        log("screens changed: \(NSScreen.screens.map(\.localizedName).joined(separator: ", ")); \(describePanel())")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.restorePlacement() }
    }

    // Opening the app again (Finder, Spotlight, `open`) brings the panel back.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showPanel()
        return true
    }

    // A `render-now` file in the data folder saves the panel as render.png, for checking the
    // look without screen-recording permission. It draws an offscreen copy of the panel, so the
    // user's own panel never moves. A number in the file renders at that height; the word
    // "actions" shows every row's hover buttons, "settings" the settings page, "yesterday"
    // the latest past day, "calendar" the day picker on its own, "w420" a width of 420,
    // "q:scorm" the results of searching for "scorm", and "dark" or "light" that theme.
    @objc func renderIfAsked() {
        // A `triage-now` file runs Triage, over every listed task when it says "all"; "dry" only
        // writes the task list Claude would get.
        let triage = dataDir.appendingPathComponent("triage-now")
        if let words = try? String(contentsOf: triage, encoding: .utf8) {
            try? FileManager.default.removeItem(at: triage)
            store.runJudge(all: words.contains("all"), dry: words.contains("dry"))
        }
        // A `summarize-now` file holding a day ("2026-01-31") has Claude summarize it again.
        let summarizeFile = dataDir.appendingPathComponent("summarize-now")
        if let day = try? String(contentsOf: summarizeFile, encoding: .utf8) {
            try? FileManager.default.removeItem(at: summarizeFile)
            store.summarize(day.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        // A `jump-now` file holding a section title scrolls the next render to that section.
        let jump = dataDir.appendingPathComponent("jump-now")
        if let title = try? String(contentsOf: jump, encoding: .utf8) {
            try? FileManager.default.removeItem(at: jump)
            pendingJump = title.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let trigger = dataDir.appendingPathComponent("render-now")
        guard renderWindow == nil, let request = try? String(contentsOf: trigger, encoding: .utf8) else { return }
        try? FileManager.default.removeItem(at: trigger)
        let words = request.split(whereSeparator: \.isWhitespace)
        let width = words.first { $0.hasPrefix("w") }.flatMap { Double($0.dropFirst()) } ?? panel.frame.width
        let size = NSSize(width: width,
                          height: words.compactMap { Double($0) }.first ?? panel.contentView?.bounds.height ?? 600)
        // Borderless windows aren't kept on screen, so this one draws far off it.
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30000, y: -30000), size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        if words.contains("dark") { window.appearance = Theme.dark.appearance }
        if words.contains("light") { window.appearance = Theme.light.appearance }
        let today = dayKey(Date())
        let root = words.contains("calendar")
            ? AnyView(DayCalendar(recorded: Set(store.days), selected: today, today: today) { _ in }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(Color(nsColor: .windowBackgroundColor)))
            : AnyView(ContentView(store: store, forRender: true))
        let view = NSHostingView(rootView: root)
        window.contentView = view
        window.orderFrontRegardless()
        renderWindow = window
        RenderCheck.shared.showActions = words.contains("actions")
        RenderCheck.shared.settings = words.contains("settings")
        RenderCheck.shared.day = words.contains("yesterday") ? store.days.last { $0 < dayKey(Date()) } : nil
        RenderCheck.shared.search = words.first { $0.hasPrefix("q:") }.map { String($0.dropFirst(2)) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            if let j = self.pendingJump { RenderCheck.shared.jump = j }
            self.pendingJump = nil
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?
                    .write(to: dataDir.appendingPathComponent("render.png"))
            }
            RenderCheck.shared.showActions = false
            RenderCheck.shared.settings = false
            RenderCheck.shared.jump = nil
            RenderCheck.shared.day = nil
            RenderCheck.shared.search = nil
            window.orderOut(nil)
            window.contentView = nil
            self.renderWindow = nil
        }
    }

    // The menu bar while Lookout is in front: Quit, and Edit, which is what makes copy, paste
    // and undo work in the to-do fields.
    private func buildMainMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(NSMenuItem(title: "Show Panel", action: #selector(showPanel), keyEquivalent: "0"))
        appMenu.addItem(.separator())
        appMenu.addItem(NSMenuItem(title: "Hide Lookout", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h"))
        appMenu.addItem(NSMenuItem(title: "Quit Lookout", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        appMenu.items.first?.target = self
        appItem.submenu = appMenu
        main.addItem(appItem)
        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z"))
        let redo = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(redo)
        edit.addItem(.separator())
        edit.addItem(NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        edit.addItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        edit.addItem(NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        edit.addItem(NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        editItem.submenu = edit
        main.addItem(editItem)
        NSApp.mainMenu = main
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        migrateLegacyData()  // before anything creates the new data folder
        buildMainMenu()
        ThemeSetting.shared.apply()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "checklist", accessibilityDescription: "Lookout")
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "Show Panel", action: #selector(showPanel), keyEquivalent: ""))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(quit), keyEquivalent: "q"))
        menu.items.forEach { $0.target = self }
        statusItem.menu = menu

        panel = FloatingPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 600),
                        styleMask: [.titled, .closable, .miniaturizable, .resizable, .utilityWindow, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        panel.title = "Lookout"
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        // As narrow as the list lays out; any narrower and SwiftUI would centre it and cut off both sides.
        panel.contentMinSize = NSSize(width: 300, height: 260)
        store = Store()
        panel.contentView = NSHostingView(rootView: ContentView(store: store))
        if !panel.setFrameUsingName("ClaudeTasksPanel"), let f = NSScreen.main?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: f.maxX - 380, y: f.maxY - 620))
        }
        panel.setFrameAutosaveName("ClaudeTasksPanel")
        if UserDefaults.standard.data(forKey: placementKey) == nil {
            // The first run that keeps a placement takes it from the frame saved last time, not
            // from where macOS just put the panel: it moves a window to the main screen when its
            // screen's usable area has changed since (the Dock moved there, say).
            if let saved = savedFrame(), NSScreen.screens.contains(where: { $0.frame.contains(NSPoint(x: saved.midX, y: saved.midY)) }) {
                panel.setFrame(saved, display: false)
            }
            savePlacement()
        } else {
            restorePlacement()
        }
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        panel.orderFrontRegardless()
        renderTimer = Timer.scheduledTimer(timeInterval: 2, target: self, selector: #selector(renderIfAsked),
                                           userInfo: nil, repeats: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}
