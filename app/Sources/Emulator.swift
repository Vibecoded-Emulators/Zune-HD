// SPDX-License-Identifier: GPL-2.0-only
import AppKit

/// Where things are.  The app uses the emulator, firmware, disk and tools of
/// the project folder it was built from.
enum Paths {
    static let root: URL = {
        let saved = Bundle.main.object(forInfoDictionaryKey: "ZuneRoot") as? String
        return URL(fileURLWithPath: saved ?? ".")
    }()
    static let emulator = root.appendingPathComponent("qemu/src/build/qemu-system-arm")
    static let kernel = root.appendingPathComponent("firmware/v4.5/NK.bin")
    static let programs = root.appendingPathComponent("firmware/v4.5/EXT.bin")
    static let bootROM = root.appendingPathComponent("firmware/irom.bin")
    static let mediaTool = root.appendingPathComponent("tools/media/zunemedia.py")
    static let disk = root.appendingPathComponent("disk/emmc-zb.img")
    /// Sockets, private to this user.
    static let run = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("zunehd-\(getpid())")
    static let screenSocket = run.appendingPathComponent("screen")
    static let controlSocket = run.appendingPathComponent("control")
    static let radioSocket = run.appendingPathComponent("radio")
}

/// The Zune's buttons, by the emulator's key names.
enum ZuneButton: String {
    case home = "f1", media = "f2", turn = "f3", power = "f4"
}

func connectUnixSocket(_ url: URL) -> Int32? {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let path = Array(url.path.utf8)
    guard fd >= 0, path.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path) }
    let size = socklen_t(MemoryLayout<sockaddr_un>.size)
    let result = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, size) }
    }
    var on: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    if result != 0 {
        close(fd)
        return nil
    }
    return fd
}

@discardableResult
func sendAll(_ fd: Int32, _ bytes: [UInt8]) -> Bool {
    var sent = 0
    while sent < bytes.count {
        let n = bytes.withUnsafeBytes { write(fd, $0.baseAddress! + sent, bytes.count - sent) }
        if n < 0 && errno == EINTR { continue }
        if n <= 0 { return false }
        sent += n
    }
    return true
}

/// Runs the emulator as a hidden helper process and passes on its screen.
final class Emulator {
    enum State: Equatable {
        case off, starting, running, switchingOff
        case failed(String)
    }

    private(set) var state = State.off { didSet { if state != oldValue { onState?(state) } } }
    var onState: ((State) -> Void)?
    var onFrame: ((CGImage) -> Void)?

    private var process: Process?
    private let web = WebHelper()
    private let battery = Battery()
    let radio = Radio()
    private var errors = Pipe()
    private var control: Int32 = -1
    private let controlQueue = DispatchQueue(label: "zune.control")
    /// What to do once the Zune is off, while it is being switched off.
    private var whenOff: [() -> Void] = []
    private var isSwitchingOff = false
    private var pressed: [ZuneButton: Date] = [:]
    private var starts = 0
    private var isLocked = false
    private var lockSeen = 0
    /// Quarter turns clockwise, as the Zune's motion sensor feels them.
    private(set) var turns = 0

    // MARK: Starting and stopping

    func start() {
        guard process == nil else { return }
        let files = FileManager.default
        for url in [Paths.emulator, Paths.kernel, Paths.programs, Paths.bootROM, Paths.mediaTool, Paths.disk]
        where !files.fileExists(atPath: url.path) {
            state = .failed("\(url.lastPathComponent) is missing from \(url.deletingLastPathComponent().path).")
            return
        }
        if let owner = Emulator.diskOwner() {
            state = .failed("Another Zune emulator (process \(owner)) is using this Zune’s disk. Quit it, then try again.")
            return
        }
        // Sockets left by an app that did not quit normally
        for old in (try? files.contentsOfDirectory(atPath: NSTemporaryDirectory())) ?? []
        where old.hasPrefix("zunehd-") {
            if let pid = Int32(old.dropFirst(7)), kill(pid, 0) != 0, errno == ESRCH {
                try? files.removeItem(atPath: NSTemporaryDirectory() + old)
            }
        }
        do {
            try files.createDirectory(at: Paths.run, withIntermediateDirectories: true,
                                      attributes: [.posixPermissions: 0o700])
        } catch {
            state = .failed(error.localizedDescription)
            return
        }
        for socket in [Paths.screenSocket, Paths.controlSocket, Paths.radioSocket] {
            try? files.removeItem(at: socket)
        }

        func option(_ url: URL) -> String { url.path.replacingOccurrences(of: ",", with: ",,") }
        let emulator = Process()
        emulator.executableURL = Paths.emulator
        emulator.arguments = [
            "-M", "zunehd,audiodev=snd,radio=radio,battery=\(battery.state.percent),charger=\(battery.state.charger ? "on" : "off"),ext=\(option(Paths.programs))",
            // Twice the usual sound in reserve (93 ms), for when the Mac is busy
            "-audiodev", "coreaudio,id=snd,out.buffer-count=8",
            // The radio's stations come from the internet, through this app
            "-chardev", "socket,id=radio,path=\(option(Paths.radioSocket)),server=on,wait=off",
            "-kernel", Paths.kernel.path, "-bios", Paths.bootROM.path,
            "-drive", "file=\(option(Paths.disk)),if=sd,index=0,format=raw",
            "-display", "none", "-serial", "null", "-monitor", "none",
            // The Zune's screen sends each new frame by itself; this is for anything else
            "-vnc", "unix:\(option(Paths.screenSocket)),refresh-interval=33",
            "-qmp", "unix:\(option(Paths.controlSocket)),server=on,wait=off",
        ]
        // The Zune's browser knows no modern encryption: the helper does that part
        web.start()
        if let port = web.port { emulator.arguments! += ["-global", "zunehd-wlan.web-port=\(port)"] }
        errors = Pipe()
        emulator.standardInput = FileHandle.nullDevice
        emulator.standardOutput = FileHandle.nullDevice
        emulator.standardError = errors
        let output = errors
        emulator.terminationHandler = { [weak self] done in
            let text = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
            DispatchQueue.main.async { self?.ended(status: done.terminationStatus, message: text) }
        }
        (isSwitchingOff, turns, darkened, isDark, isAsleep) = (false, 0, 0, false, false)
        starts += 1
        state = .starting
        do {
            try emulator.run()
        } catch {
            state = .failed(error.localizedDescription)
            return
        }
        process = emulator
        UserDefaults.standard.set(Int(emulator.processIdentifier), forKey: "helper")
        Thread.detachNewThread { [weak self] in self?.readScreen(of: emulator) }
        // The lock screen appears after about 45 seconds; do not wait for ever.
        let mine = starts
        DispatchQueue.main.asyncAfter(deadline: .now() + 120) { [weak self] in
            if self?.starts == mine { self?.markRunning() }
        }
        controlQueue.async { [weak self] in self?.openControl(of: emulator) }
        radio.connect(to: Paths.radioSocket) { emulator.isRunning }
    }

    /// Switch the Zune off as its owner would, so that it saves its settings:
    /// hold the power button, then swipe down.  Then it cuts its own power.
    func switchOff(then: @escaping () -> Void = {}) {
        guard process != nil else { return then() }
        whenOff.append(then)
        guard !isSwitchingOff else { return }
        isSwitchingOff = true
        if state == .running { beginSwitchingOff() }       // else once it has started
    }

    private func beginSwitchingOff() {
        state = .switchingOff
        let mine = starts
        func after(_ seconds: Double, _ step: @escaping () -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
                if let self, self.starts == mine, self.process != nil { step() }
            }
        }
        func hold(at time: Double) {
            after(time) { self.releaseAll(); self.set(.power, down: true) }
            after(time + 4) { self.set(.power, down: false) }
            // The panel takes a moment to come down; if a swipe comes too early, the next one works.
            for wait in [5.0, 8] {
                after(time + wait) { self.swipe(from: CGPoint(x: 0.5, y: 0.42), to: CGPoint(x: 0.5, y: 0.99), seconds: 0.9) }
            }
        }
        // Holding the button of a sleeping Zune only wakes it, so wake it first.
        let first = isDark ? 3.0 : 0
        if isDark {
            releaseAll()
            set(.power, down: true)
            after(0.45) { self.set(.power, down: false) }
        }
        hold(at: first)
        hold(at: first + 14)            // once more, if it did not work
        after(first + 28) { self.stop() }
    }

    /// Stop without letting the Zune save, for when it does not respond.
    func stop() {
        guard let emulator = process else { return }
        isSwitchingOff = true
        command("{\"execute\":\"quit\"}")
        controlQueue.sync {}
        let end = Date().addingTimeInterval(4)
        while emulator.isRunning && Date() < end { usleep(20_000) }
        if emulator.isRunning { emulator.terminate() }
        // Not waitUntilExit: it runs the main loop meanwhile.
        while emulator.isRunning { usleep(20_000) }
        try? FileManager.default.removeItem(at: Paths.run)
    }

    /// The display has been switched off.
    private var isDark = false {
        didSet {
            guard isDark != oldValue else { return }
            darkened += 1
            if !isDark {
                isAsleep = false
            } else {
                let mine = darkened     // not for black moments in videos, or after leaving the browser
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                    if let self, self.darkened == mine { self.isAsleep = true }
                }
                // Its display can go off even before the lock screen is there.
                let start = starts
                DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
                    guard let self, self.darkened == mine, self.darkened > 2, self.state == .starting,
                          self.starts == start, self.lockSeen != start else { return }
                    self.lockSeen = start
                    self.wake(tries: 4, start: start)
                }
            }
        }
    }
    private var darkened = 0
    private(set) var isAsleep = false { didSet { if isAsleep != oldValue { onSleep?() } } }
    var onSleep: (() -> Void)?

    /// The Zune counts how long nobody has touched it from when it was switched
    /// on, so it often turns its display off as soon as it has started.  Then
    /// wake it, and only show it once its lock screen is there to stay.
    private func follow(isLocked: Bool) {
        self.isLocked = isLocked
        guard state == .starting, isLocked, lockSeen != starts else { return }
        lockSeen = starts
        watch(until: Date().addingTimeInterval(6), start: starts)
    }

    private func watch(until end: Date, start: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, self.starts == start, self.process != nil else { return }
            if !self.isLocked {
                self.wake(tries: 4, start: start)
            } else if Date() > end {
                self.markRunning()
            } else {
                self.watch(until: end, start: start)
            }
        }
    }

    /// A press while the display is still going dark does nothing.
    private func wake(tries: Int, start: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.starts == start, self.process != nil else { return }
            if self.isLocked || tries == 0 { return self.markRunning() }
            self.press(.power)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.wake(tries: tries - 1, start: start)
            }
        }
    }

    func markRunning() {
        guard state == .starting else { return }
        state = .running
        if isSwitchingOff { beginSwitchingOff() }
    }

    private func ended(status: Int32, message: String) {
        process = nil
        pressed = [:]
        starts += 1
        UserDefaults.standard.removeObject(forKey: "helper")
        try? FileManager.default.removeItem(at: Paths.run)
        controlQueue.async { [self] in
            if control >= 0 { close(control) }
            control = -1
        }
        let last = message.split(separator: "\n").last.map(String.init) ?? "The emulator stopped (\(status))."
        // It ends by itself, without an error, when the Zune switches off.
        state = isSwitchingOff || status == 0 ? .off : .failed(last)
        isSwitchingOff = false
        let waiting = whenOff
        whenOff = []
        waiting.forEach { $0() }
    }

    /// The process that has the disk open, if any.  A helper left over from
    /// a crash of this app is ended.
    static func diskOwner() -> Int32? {
        func holder() -> Int32? {
            let lsof = Process(), out = Pipe()
            lsof.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
            lsof.arguments = ["-t", "--", Paths.disk.path]
            lsof.standardOutput = out
            lsof.standardError = FileHandle.nullDevice
            guard (try? lsof.run()) != nil else { return nil }
            let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            return text.split(separator: "\n").first.flatMap { Int32($0) }
        }
        guard let owner = holder() else { return nil }
        if Int(owner) == UserDefaults.standard.integer(forKey: "helper"), parent(of: owner) == 1 {
            kill(owner, SIGTERM)
            for _ in 0..<50 where kill(owner, 0) == 0 { usleep(100_000) }
            return holder()
        }
        return owner
    }

    private static func parent(of pid: Int32) -> Int32? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size ? Int32(info.pbi_ppid) : nil
    }

    // MARK: Buttons

    private func openControl(of emulator: Process) {
        while emulator.isRunning {
            if let fd = connectUnixSocket(Paths.controlSocket) {
                control = fd
                sendAll(fd, Array("{\"execute\":\"qmp_capabilities\"}\n".utf8))
                DispatchQueue.main.async { [weak self] in self?.followBattery() }
                Thread.detachNewThread {     // replies are not needed
                    var buffer = [UInt8](repeating: 0, count: 4096)
                    while read(fd, &buffer, buffer.count) > 0 {}
                }
                return
            }
            usleep(50_000)
        }
    }

    private func command(_ json: String) {
        controlQueue.async { [self] in
            if control >= 0 { sendAll(control, Array((json + "\n").utf8)) }
        }
    }

    /// The Zune's battery is this Mac's.
    private func followBattery() {
        let set = { [weak self] (state: Battery.State) in
            for (property, value) in [("battery", "\(state.percent)"), ("charger", "\(state.charger)")] {
                self?.command("{\"execute\":\"qom-set\",\"arguments\":{\"path\":\"/machine\",\"property\":\"\(property)\",\"value\":\(value)}}")
            }
        }
        battery.onChange = { set($0) }
        set(battery.state)
    }

    private func send(_ events: [String]) {
        command("{\"execute\":\"input-send-event\",\"arguments\":{\"events\":[\(events.joined(separator: ","))]}}")
    }

    private func sendKey(_ button: ZuneButton, _ down: Bool) {
        send(["{\"type\":\"key\",\"data\":{\"down\":\(down),\"key\":{\"type\":\"qcode\",\"data\":\"\(button.rawValue)\"}}}"])
    }

    /// The Zune does not notice presses shorter than about 0.4 seconds.
    func set(_ button: ZuneButton, down: Bool) {
        if down {
            pressed[button] = Date()
            return sendKey(button, true)
        }
        guard let since = pressed[button] else { return }
        let left = 0.45 + since.timeIntervalSinceNow
        DispatchQueue.main.asyncAfter(deadline: .now() + max(left, 0)) { [weak self] in
            guard let self, self.pressed[button] == since else { return }
            self.pressed[button] = nil
            self.sendKey(button, false)
        }
    }

    func press(_ button: ZuneButton) {
        set(button, down: true)
        set(button, down: false)
    }

    private func releaseAll() {
        pressed.keys.forEach { sendKey($0, false) }
        pressed = [:]
        pinch(nil)
    }

    /// Turn the Zune a quarter to the right, or to the left.
    func turn(right: Bool) {
        turns = (turns + (right ? 1 : 3)) % 4
        for _ in 0..<(right ? 1 : 3) {
            sendKey(.turn, true)
            sendKey(.turn, false)
        }
    }

    // MARK: Touch

    private static func finger(_ down: Bool) -> String {
        "{\"type\":\"btn\",\"data\":{\"button\":\"left\",\"down\":\(down)}}"
    }

    /// A finger on the screen, at 0...1 from its top left corner; nil lifts it.
    func touch(_ point: CGPoint?, isNew: Bool = false) {
        guard let point else { return send([Self.finger(false)]) }
        func axis(_ name: String, _ value: CGFloat) -> String {
            "{\"type\":\"abs\",\"data\":{\"axis\":\"\(name)\",\"value\":\(Int(min(max(value, 0), 1) * 32767))}}"
        }
        send([axis("x", point.x), axis("y", point.y)])
        if isNew { send([Self.finger(true)]) }
    }

    /// Two fingers on the screen, for pinching; nil lifts both.
    func pinch(_ points: (CGPoint, CGPoint)?, isNew: Bool = false) {
        func second(_ type: String, _ axis: String = "x", _ value: CGFloat = 0) -> String {
            "{\"type\":\"mtt\",\"data\":{\"type\":\"\(type)\",\"slot\":1,\"tracking-id\":1,\"axis\":\"\(axis)\",\"value\":\(Int(min(max(value, 0), 1) * 32767))}}"
        }
        guard let points else {
            send([second("end")])
            return touch(nil)
        }
        send([second("data", "x", points.1.x), second("data", "y", points.1.y)] + (isNew ? [second("begin")] : []))
        touch(points.0, isNew: isNew)
    }

    private func swipe(from: CGPoint, to: CGPoint, seconds: Double) {
        let steps = 30
        for step in 0...steps {
            let part = Double(step) / Double(steps)
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds * part) { [weak self] in
                self?.touch(CGPoint(x: from.x + (to.x - from.x) * part, y: from.y + (to.y - from.y) * part), isNew: step == 0)
                if step == steps { self?.touch(nil) }
            }
        }
    }

    // MARK: Screen (a small VNC client on a private socket)

    private func readScreen(of emulator: Process) {
        var fd: Int32?
        while fd == nil && emulator.isRunning {
            fd = connectUnixSocket(Paths.screenSocket)
            if fd == nil { usleep(50_000) }
        }
        guard let fd else { return }
        defer { close(fd) }

        func receive(_ count: Int) -> [UInt8]? {
            var bytes = [UInt8](repeating: 0, count: count)
            var got = 0
            while got < count {
                let n = bytes.withUnsafeMutableBytes { read(fd, $0.baseAddress! + got, count - got) }
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { return nil }
                got += n
            }
            return bytes
        }
        func number(_ b: [UInt8], _ at: Int, _ size: Int) -> Int {
            b[at..<at + size].reduce(0) { $0 << 8 | Int($1) }
        }

        guard receive(12) != nil else { return }
        sendAll(fd, Array("RFB 003.008\n".utf8))
        guard let types = receive(1), receive(Int(types[0])) != nil else { return }
        sendAll(fd, [1])                                       // no authentication
        guard receive(4) != nil else { return }
        sendAll(fd, [1])
        guard let hello = receive(24), receive(number(hello, 20, 4)) != nil else { return }
        var width = number(hello, 0, 2), height = number(hello, 2, 2)
        // 32 bits, little endian, blue first; raw rectangles and resizing
        sendAll(fd, [0, 0, 0, 0, 32, 24, 0, 1, 0, 255, 0, 255, 0, 255, 16, 8, 0, 0, 0, 0])
        sendAll(fd, [2, 0, 0, 2, 0, 0, 0, 0, 0xFF, 0xFF, 0xFF, 0x21])
        var pixels = [UInt8](repeating: 0, count: width * height * 4)

        func request(incremental: Bool) {
            sendAll(fd, [3, incremental ? 1 : 0, 0, 0, 0, 0, UInt8(width >> 8), UInt8(width & 255),
                         UInt8(height >> 8), UInt8(height & 255)])
        }
        request(incremental: false)
        while let kind = receive(1) {
            switch kind[0] {
            case 0:
                guard let head = receive(3) else { return }
                var resized = false
                for _ in 0..<number(head, 1, 2) {
                    guard let r = receive(12) else { return }
                    let x = number(r, 0, 2), y = number(r, 2, 2)
                    let w = number(r, 4, 2), h = number(r, 6, 2)
                    if number(r, 8, 4) == 0xFFFF_FF21 {
                        (width, height, resized) = (w, h, true)
                        pixels = [UInt8](repeating: 0, count: w * h * 4)
                        continue
                    }
                    guard let data = receive(w * h * 4) else { return }
                    guard x + w <= width, y + h <= height else { continue }
                    for row in 0..<h {
                        let to = ((y + row) * width + x) * 4
                        pixels.replaceSubrange(to..<to + w * 4, with: data[row * w * 4..<(row + 1) * w * 4])
                    }
                }
                if let image = picture(pixels, width, height) {
                    let isLocked = Self.showsLockScreen(pixels, width, height)
                    let isDark = !stride(from: 0, to: pixels.count - 4, by: 28).contains {
                        pixels[$0] | pixels[$0 + 1] | pixels[$0 + 2] != 0
                    }
                    DispatchQueue.main.async { [weak self] in
                        self?.isDark = isDark
                        self?.onFrame?(image)
                        self?.follow(isLocked: isLocked)
                    }
                }
                request(incremental: !resized)
            case 1:
                guard let head = receive(5), receive(number(head, 3, 2) * 6) != nil else { return }
            case 2:
                break
            case 3:
                guard let head = receive(7), receive(number(head, 3, 4)) != nil else { return }
            default:
                return
            }
        }
    }

    /// The Zune starts on its lock screen: the only one with a light bar
    /// along the foot, from edge to edge.
    private static func showsLockScreen(_ pixels: [UInt8], _ width: Int, _ height: Int) -> Bool {
        guard width == 272, height == 480 else { return false }
        return [4, 40, 90, 180, 230, 268].allSatisfy { x in
            let at = (468 * width + x) * 4, (blue, green, red) = (Int(pixels[at]), Int(pixels[at + 1]), Int(pixels[at + 2]))
            return min(red, green, blue) > 150 && max(red, green, blue) - min(red, green, blue) < 24
        }
    }

    private func picture(_ pixels: [UInt8], _ width: Int, _ height: Int) -> CGImage? {
        guard width > 0, height > 0, let data = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        let format = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue
            | CGBitmapInfo.byteOrder32Little.rawValue)
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: format, provider: data, decode: nil, shouldInterpolate: false,
                       intent: .defaultIntent)
    }
}
