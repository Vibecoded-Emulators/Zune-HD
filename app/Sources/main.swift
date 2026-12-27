// SPDX-License-Identifier: GPL-2.0-only
import AppKit
import Combine
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuItemValidation {
    let emulator = Emulator()
    let library = Library()
    let screen = ScreenView(frame: NSRect(origin: .zero, size: ScreenView.size))
    private(set) var zuneWindow: NSWindow!
    private(set) var libraryWindow: NSWindow!
    private var watching: Set<AnyCancellable> = []
    /// Why the Zune is being switched off, if this app does it.
    private enum Reason { case change, restart, quit }
    private var reason: Reason?
    private var shouldRun = true
    private var isTidying = false
    private var footer: NSHostingView<ProgressBanner>!
    private var isFooterShown = false
    let stations = StationList()

    // MARK: Life cycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = makeMenu()
        makeWindows()

        screen.onButton = { [weak self] in self?.button($0, down: $1) }
        screen.onTouch = { [weak self] in self?.touch($0, isNew: $1) }
        screen.onPinch = { [weak self] points, isNew in
            guard let self, self.emulator.state == .running, !self.emulator.isAsleep else { return }
            self.emulator.pinch(points, isNew: isNew)
        }
        screen.onDrop = { [weak self] in self?.add($0) }
        emulator.onFrame = { [screen] in screen.show($0) }
        emulator.onSleep = { [weak self] in self?.showSleep() }
        emulator.onState = { [weak self] in self?.zuneChanged($0) }
        library.objectWillChange.receive(on: RunLoop.main)
            .sink { [weak self] in self?.updateFooter() }
            .store(in: &watching)
        library.$problem.receive(on: RunLoop.main).sink { [weak self] problem in
            guard let self, let problem, !self.libraryWindow.isVisible else { return }
            self.library.problem = nil
            self.alert("Some Items Were Not Added", problem)
        }.store(in: &watching)

        library.whenZuneIsOff = { [weak self] done in
            self?.reason = .change
            self?.emulator.switchOff(then: done)
        }
        library.onIdle = { [weak self] in
            guard let self, self.shouldRun, self.reason == nil || self.reason == .change else { return }
            self.reason = nil
            self.start()
        }
        screen.show(notice: "starting", isBusy: true)
        stations.onChange = { [emulator] in emulator.radio.use($0) }
        library.start()
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { showZune(nil) }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if library.isBusy && library.isReady && !library.isSaving {
            let alert = NSAlert()
            alert.messageText = "Files are still being added"
            alert.informativeText = "If you quit now, the remaining files are not added."
            alert.addButton(withTitle: "Keep Adding")
            alert.addButton(withTitle: "Quit")
            if alert.runModal() == .alertFirstButtonReturn { return .terminateCancel }
        }
        if reason == .quit { return .terminateNow }
        reason = .quit
        zuneWindow.makeKeyAndOrderFront(nil)
        screen.show(notice: "switching off", isBusy: true)
        library.finish { [self] in
            // While it starts there is nothing to save yet.
            if emulator.state == .starting { emulator.stop() }
            emulator.switchOff { [self] in
                library.savePlaylists(quitting: true) { sender.reply(toApplicationShouldTerminate: true) }
            }
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) { emulator.stop() }

    /// Music opened with the app, or dropped on its Dock icon.
    func application(_ application: NSApplication, open urls: [URL]) {
        guard !library.isReady else { return add(urls) }
        library.$isReady.first { $0 }.receive(on: RunLoop.main).sink { [weak self] _ in self?.add(urls) }
            .store(in: &watching)
    }

    private func zuneChanged(_ state: Emulator.State) {
        switch state {
        case .starting:
            screen.turns = 0
            applySize()
            screen.show(notice: "starting", isBusy: true)
        case .running:
            if reason != .quit { showSleep() }
        case .switchingOff:
            screen.show(notice: reason == .change ? "updating" : reason == .restart ? "restarting" : "switching off", isBusy: true)
        case .off:
            screen.show(nil)
            if reason == nil {
                shouldRun = false
                screen.show(notice: "off")
            }
        case .failed(let reason):
            shouldRun = false
            screen.show(nil)
            screen.show(notice: "the Zune could not start")
            alert("The Zune Could Not Start", reason)
        }
    }

    private func alert(_ title: String, _ text: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        if zuneWindow.isVisible {
            alert.beginSheetModal(for: zuneWindow)
        } else {
            alert.runModal()
        }
    }

    private func add(_ urls: [URL]) {
        if library.isReady {
            library.add(urls)
        } else {
            alert("Your Library Is Still Loading", "Try again in a moment.")
        }
    }

    private func showSleep() {
        if emulator.state == .running { screen.show(notice: emulator.isAsleep ? "asleep" : nil) }
    }

    private func touch(_ point: CGPoint?, isNew: Bool) {
        guard emulator.state == .running else { return }
        // On a real one only the power button does this.
        if emulator.isAsleep, isNew { return emulator.press(.power) }
        emulator.touch(point, isNew: isNew)
    }

    /// The power button also starts a Zune that is off.
    private func button(_ button: ZuneButton, down: Bool) {
        switch emulator.state {
        case .running: emulator.set(button, down: down)
        case .off, .failed: if button == .power, down { switchOn(nil) }
        default: break
        }
    }

    // MARK: Windows

    private func makeWindows() {
        zuneWindow = NSWindow(contentRect: screen.frame, styleMask: [.titled, .closable, .miniaturizable],
                              backing: .buffered, defer: false)
        zuneWindow.title = "Zune HD"
        zuneWindow.appearance = NSAppearance(named: .darkAqua)
        zuneWindow.backgroundColor = .black
        zuneWindow.titlebarAppearsTransparent = true     // so it is black as well
        let content = NSView(frame: screen.frame)
        content.addSubview(screen)
        footer = NSHostingView(rootView: ProgressBanner(library: library, isZune: true))
        footer.sizingOptions = []
        footer.isHidden = true
        content.addSubview(footer)
        zuneWindow.contentView = content
        zuneWindow.isReleasedWhenClosed = false
        zuneWindow.delegate = self
        zuneWindow.initialFirstResponder = screen
        applySize()
        if !zuneWindow.setFrameUsingName("Zune") { zuneWindow.center() }
        applySize()
        zuneWindow.setFrameAutosaveName("Zune")
        zuneWindow.makeKeyAndOrderFront(nil)

        let view = LibraryView(library: library, stations: stations, chooseFiles: { [weak self] in self?.addMusic(nil) })
        libraryWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 560),
                                 styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                 backing: .buffered, defer: false)
        libraryWindow.title = "Zune HD Media"
        libraryWindow.contentViewController = NSHostingController(rootView: view)
        libraryWindow.setContentSize(NSSize(width: 900, height: 560))
        libraryWindow.isReleasedWhenClosed = false
        libraryWindow.toolbarStyle = .unified
        if !libraryWindow.setFrameUsingName("Library") { libraryWindow.center() }
        libraryWindow.setFrameAutosaveName("Library")
    }

    func windowDidResignKey(_ notification: Notification) { screen.releaseAll() }

    private var scale: CGFloat {
        let saved = UserDefaults.standard.double(forKey: "scale")
        return saved > 0 ? saved : 1.5
    }

    private func applySize() {
        let top = zuneWindow.frame.maxY, size = ScreenView.size
        let (width, height) = screen.turns % 2 == 1 ? (size.height, size.width) : (size.width, size.height)
        zuneWindow.setContentSize(NSSize(width: width * scale, height: height * scale))
        screen.frame = NSRect(x: 0, y: 0, width: width * scale, height: height * scale)
        footer.frame = NSRect(x: 0, y: isFooterShown ? 0 : -ProgressBanner.height,
                              width: width * scale, height: ProgressBanner.height)
        zuneWindow.setFrameTopLeftPoint(NSPoint(x: zuneWindow.frame.minX, y: top))
    }

    /// The footer slides over the foot of the screen; the window stays as it is.
    private func updateFooter() {
        let show = ProgressBanner.isNeeded(library)
        guard show != isFooterShown else { return }
        isFooterShown = show
        if show { footer.isHidden = false }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.25
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            footer.animator().setFrameOrigin(NSPoint(x: 0, y: show ? 0 : -ProgressBanner.height))
        } completionHandler: { [weak self] in
            guard let self, !self.isFooterShown else { return }
            self.footer.isHidden = true
        }
    }

    // MARK: Commands

    @objc func showZune(_ sender: Any?) { zuneWindow.makeKeyAndOrderFront(nil) }
    @objc func showLibrary(_ sender: Any?) { libraryWindow.makeKeyAndOrderFront(nil) }

    @objc func addMusic(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.message = "Choose music, photos, videos or folders to add to the Zune."
        panel.prompt = "Add"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.allowedContentTypes = [.audio, .image, .movie, .folder]
        panel.begin { [weak self] in if $0 == .OK { self?.add(panel.urls) } }
    }

    @objc func pressButton(_ sender: NSMenuItem) {
        if let name = sender.representedObject as? String, let button = ZuneButton(rawValue: name) {
            emulator.press(button)
        }
    }

    @objc func switchOn(_ sender: Any?) {
        guard !library.isBusy else { return }
        (shouldRun, reason) = (true, nil)
        start()
    }

    /// First sees that the Zune's start page has something to show: it stays
    /// blank if all that was played last is gone.
    private func start() {
        switch emulator.state {
        case .off, .failed: break
        default: return
        }
        guard !isTidying else { return }
        // Not while something else runs with this disk; the emulator says so
        guard Emulator.diskOwner() == nil else { return emulator.start() }
        isTidying = true
        library.tidy { [weak self] in
            guard let self else { return }
            self.isTidying = false
            if self.shouldRun, !self.library.isBusy { self.emulator.start() }
        }
    }

    @objc func switchOff(_ sender: Any?) { emulator.switchOff() }

    @objc func restartZune(_ sender: Any?) {
        guard !library.isBusy else { return }
        reason = .restart
        if emulator.state == .starting { emulator.stop() }
        emulator.switchOff { [weak self] in
            // Once the state has settled
            DispatchQueue.main.async { self?.switchOn(nil) }
        }
    }

    @objc func setSize(_ sender: NSMenuItem) {
        UserDefaults.standard.set(Double(sender.tag) / 100, forKey: "scale")
        applySize()
    }

    @objc func turnZune(_ sender: NSMenuItem) {
        screen.releaseAll()
        emulator.turn(right: sender.tag == 1)
        screen.turns = emulator.turns
        applySize()
    }

    @objc func showKeys(_ sender: Any?) {
        alert("Zune HD Controls", """
            Click, drag or scroll – touch the screen, or wake the Zune
            H, Esc or F1 – the Home button, below the screen
            Space, M or F2 – the media button: volume and playback
            P or F4 – the power button: sleep, or hold and swipe down to switch off

            Choose View > Turn Right or Turn Left to hold the Zune sideways, for videos \
            and web pages.
            """)
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(addMusic):
            return library.isReady
        case #selector(pressButton), #selector(turnZune), #selector(switchOff):
            return emulator.state == .running
        case #selector(switchOn):
            if case .failed = emulator.state { return !library.isBusy }
            return emulator.state == .off && !library.isBusy
        case #selector(restartZune):
            return (emulator.state == .running || emulator.state == .starting) && !library.isBusy
        case #selector(setSize):
            item.state = CGFloat(item.tag) / 100 == scale ? .on : .off
            return true
        default:
            return true
        }
    }

    private func makeMenu() -> NSMenu {
        let bar = NSMenu()
        func menu(_ title: String, _ items: [NSMenuItem]) {
            let holder = NSMenuItem(), menu = NSMenu(title: title)
            items.forEach(menu.addItem)
            holder.submenu = menu
            bar.addItem(holder)
            if title == "Window" { NSApp.windowsMenu = menu }
            if title == "Help" { NSApp.helpMenu = menu }
        }
        func item(_ title: String, _ action: Selector?, _ key: String = "",
                  _ modifiers: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            return item
        }
        func button(_ title: String, _ button: ZuneButton) -> NSMenuItem {
            let item = item(title, #selector(pressButton))
            item.representedObject = button.rawValue
            return item
        }
        func size(_ title: String, _ percent: Int, _ key: String) -> NSMenuItem {
            let item = item(title, #selector(setSize), key)
            item.tag = percent
            return item
        }
        menu("Zune HD", [
            item("About Zune HD", #selector(NSApplication.orderFrontStandardAboutPanel(_:))), .separator(),
            item("Hide Zune HD", #selector(NSApplication.hide(_:)), "h"),
            item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            item("Show All", #selector(NSApplication.unhideAllApplications(_:))), .separator(),
            item("Quit Zune HD", #selector(NSApplication.terminate(_:)), "q"),
        ])
        menu("File", [
            item("Add to Zune…", #selector(addMusic), "o"), .separator(),
            item("Close Window", #selector(NSWindow.performClose(_:)), "w"),
        ])
        menu("Edit", [
            item("Cut", #selector(NSText.cut(_:)), "x"), item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"),
            item("Select All", #selector(NSText.selectAll(_:)), "a"),
        ])
        func turn(_ title: String, _ tag: Int, _ modifiers: NSEvent.ModifierFlags) -> NSMenuItem {
            let item = item(title, #selector(turnZune), "r", modifiers)
            item.tag = tag
            return item
        }
        menu("Controls", [
            button("Home", .home), button("Volume and Playback", .media), button("Sleep or Wake", .power), .separator(),
            item("Switch On", #selector(switchOn)), item("Switch Off", #selector(switchOff)),
            item("Restart Zune", #selector(restartZune)),
        ])
        menu("View", [size("Small", 100, "1"), size("Normal", 150, "2"), size("Large", 200, "3"), .separator(),
                      turn("Turn Right", 1, .command), turn("Turn Left", 0, [.command, .shift])])
        menu("Window", [
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"), .separator(),
            item("Zune HD", #selector(showZune), "0"), item("Zune HD Media", #selector(showLibrary), "l"), .separator(),
            item("Bring All to Front", #selector(NSApplication.arrangeInFront(_:))),
        ])
        menu("Help", [item("Zune HD Controls", #selector(showKeys))])
        return bar
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared, delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.regular)
    app.run()
}
