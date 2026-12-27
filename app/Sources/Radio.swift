// SPDX-License-Identifier: GPL-2.0-only
import AudioToolbox
import Foundation

/// A station: a place on the dial and the internet stream that is heard there.
struct Station: Codable, Identifiable, Equatable {
    var tenths: Int                     // of a MHz: 1003 is 100.3
    var name: String
    var call = ""                       // call letters, if known
    var city = ""
    var genre = 0                       // as in RDS, see Genre
    var address: String
    var isOwn = false                   // entered by hand

    var id: Int { tenths }
    var frequency: String { String(format: "%.1f", Double(tenths) / 10) }

    /// The Zune's dial has only these: 87.9, 88.1 … 107.9.
    static let dial = Array(stride(from: 879, through: 1079, by: 2))

    /// The number that RDS sends for American call letters.  The Zune turns it
    /// back into the letters.  Others get a number that stands for no letters.
    var code: UInt16 {
        let letters = call.utf8.map { Int($0) - 65 }
        guard letters.count == 4, letters.allSatisfy({ 0..<26 ~= $0 }), call.first == "K" || call.first == "W"
        else { return 1 }
        return UInt16(letters[1] * 676 + letters[2] * 26 + letters[3] + (call.first == "K" ? 4096 : 21672))
    }

    /// As much of the name as fits the 8 characters of RDS.
    var shortName: String {
        let words = Station.plain(name).split { " -|:,/()@\"".contains($0) }.map(String.init)
            .filter { Double($0) == nil && $0.uppercased() != "FM" }
        var short: [String] = []
        for word in words {
            if (short + [word]).joined(separator: " ").count > 8 { break }
            short.append(word)
        }
        if short.last?.lowercased() == "the" { short.removeLast() }
        if !short.isEmpty { return short.joined(separator: " ") }
        return call.isEmpty ? String((words.first ?? frequency).prefix(8)) : call
    }

    /// Without accents and other signs that RDS writes differently.
    static func plain(_ text: String) -> String {
        let latin = text.applyingTransform(.toLatin, reverse: false)?
            .applyingTransform(.stripDiacritics, reverse: false) ?? text
        let marks: [Character: Character] = ["’": "'", "‘": "'", "“": "\"", "”": "\"", "–": "-", "—": "-"]
        return String(latin.map { marks[$0] ?? $0 }.filter { $0.isASCII && $0 >= " " && $0 != "\u{7F}" })
    }
}

/// Plays internet stations to the Zune's radio.  The other end, and what is
/// said, is in the emulator's hw/arm/zunehd-radio.c.
final class Radio {
    private let queue = DispatchQueue(label: "zune.radio")
    private let sending = NSLock()
    private var socket: Int32 = -1      // under `sending`
    private var stations: [Int: Station] = [:]
    private var tuned = 0               // Hz
    private var isWanted = false
    private var stream: RadioStream?
    private var changes = 0
    private var failures = 0

    func connect(to url: URL, while isRunning: @escaping () -> Bool) {
        Thread.detachNewThread { [self] in
            var found: Int32?
            while found == nil && isRunning() {
                found = connectUnixSocket(url)
                if found == nil { usleep(100_000) }
            }
            guard let fd = found else { return }
            sending.withLock { socket = fd }
            queue.sync { sendList() }
            var line: [UInt8] = [], buffer = [UInt8](repeating: 0, count: 512)
            while true {
                let n = read(fd, &buffer, buffer.count)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { break }
                for byte in buffer[..<n] {
                    if byte == 10 {
                        let words = String(decoding: line, as: UTF8.self).split(separator: " ").map(String.init)
                        queue.async { [self] in obey(words) }
                        line = []
                    } else {
                        line.append(byte)
                    }
                }
            }
            // Whoever is sending fails now, and lets go of the lock.
            shutdown(fd, SHUT_RDWR)
            sending.withLock { close(fd); socket = -1 }
            queue.async { [self] in (isWanted, tuned) = (false, 0); restart() }
        }
    }

    func use(_ list: [Station]) {
        queue.async { [self] in
            let before = stations[tuned / 100_000]
            stations = Dictionary(list.map { ($0.tenths, $0) }, uniquingKeysWith: { first, _ in first })
            sendList()
            if stations[tuned / 100_000] != before { restart() }
        }
    }

    private func obey(_ words: [String]) {
        switch words.first {
        case "tune":
            guard words.count == 2, let hz = Int(words[1]), hz != tuned else { return }
            tuned = hz
        case "on": isWanted = true
        case "off": isWanted = false
        default: return
        }
        restart()
    }

    /// Start with the station that the Zune is tuned to, if there is one.
    private func restart() {
        changes += 1
        failures = 0
        stream?.stop()
        stream = nil
        guard let station = stations[tuned / 100_000] else { return describe(nil, text: "") }
        describe(station, text: station.name)
        // The dial passes many stations on its way.
        if isWanted { play(station, after: 0.4) }
    }

    private func play(_ station: Station, after delay: Double) {
        let mine = changes, hz = tuned
        queue.asyncAfter(deadline: .now() + delay) { [self] in
            guard mine == changes, let url = URL(string: station.address) else { return }
            stream = RadioStream(url, onSound: { [weak self] sound in
                self?.send("A", hz, sound)
            }, onTitle: { [weak self] title in
                self?.queue.async {
                    guard let self, mine == self.changes else { return }
                    self.failures = 0
                    self.describe(station, text: title.isEmpty ? station.name : title)
                }
            }, onEnd: { [weak self] in
                self?.queue.async {
                    guard let self, mine == self.changes else { return }
                    self.failures += 1
                    self.play(station, after: min(60, pow(2, Double(self.failures))))
                }
            })
        }
    }

    private func sendList() {
        send("L", 0, stations.keys.sorted().flatMap { [UInt8($0 >> 8), UInt8($0 & 255)] })
    }

    private func describe(_ station: Station?, text: String) {
        func field(_ text: String, _ size: Int) -> [UInt8] {
            let bytes = Array(Station.plain(text).utf8.prefix(size))
            return bytes + [UInt8](repeating: 0, count: size - bytes.count)
        }
        let code = station?.code ?? 0
        let strength: UInt8 = station == nil ? 0 : 60
        var data: [UInt8] = [strength, UInt8(code >> 8), UInt8(code & 255), UInt8(station?.genre ?? 0)]
        data += field(station?.shortName ?? "", 8)
        data += field(text, 64)
        send("S", tuned, data)
    }

    /// Waits while the Zune has enough sound for now.
    private func send(_ kind: Character, _ hz: Int, _ data: [UInt8]) {
        sending.withLock {
            guard socket >= 0 else { return }
            let step = 4096
            for start in stride(from: 0, to: max(data.count, 1), by: step) {
                let part = data[start..<min(start + step, data.count)]
                var head: [UInt8] = [kind.asciiValue!, 0, UInt8(part.count >> 8), UInt8(part.count & 255)]
                for shift in [24, 16, 8, 0] { head.append(UInt8(hz >> shift & 255)) }
                guard sendAll(socket, head + part) else { return }
            }
        }
    }
}

/// An MP3 or AAC stream from the internet, turned into plain sound.
final class RadioStream: NSObject, URLSessionDataDelegate {
    private let onSound: ([UInt8]) -> Void
    private let onTitle: (String) -> Void
    private let onEnd: () -> Void
    private var session: URLSession?
    private var isStopped = false       // under `lock`
    private let lock = NSLock()
    private var hops = 0
    // Titles come between the sound, after each `gap` bytes of it.
    private var gap = 0, untilTitle = 0
    private var titleLeft = 0
    private var title: [UInt8] = []
    private var isList = false          // the address of a stream, not the stream
    private var list = Data()
    // Decoding
    private var parser: AudioFileStreamID?
    private var converter: AudioConverterRef?
    private var packet: UnsafeMutableRawPointer?
    private var packetSize: UInt32 = 0
    private var packetInfo = AudioStreamPacketDescription()
    private var channels: UInt32 = 2

    /// The calls come from a thread of its own; sound only as fast as taken.
    init(_ url: URL, onSound: @escaping ([UInt8]) -> Void, onTitle: @escaping (String) -> Void,
         onEnd: @escaping () -> Void) {
        (self.onSound, self.onTitle, self.onEnd) = (onSound, onTitle, onEnd)
        super.init()
        let settings = URLSessionConfiguration.ephemeral
        settings.timeoutIntervalForRequest = 20
        settings.timeoutIntervalForResource = 7 * 86_400
        let calls = OperationQueue()
        calls.maxConcurrentOperationCount = 1
        session = URLSession(configuration: settings, delegate: self, delegateQueue: calls)
        open(url)
    }

    private func open(_ url: URL) {
        var request = URLRequest(url: url)
        request.setValue("1", forHTTPHeaderField: "Icy-MetaData")
        request.setValue("radio/1.0", forHTTPHeaderField: "User-Agent")
        session?.dataTask(with: request).resume()
    }

    func stop() {
        lock.withLock { isStopped = true }
        session?.invalidateAndCancel()
    }

    private var isOver: Bool { lock.withLock { isStopped } }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let http = response as? HTTPURLResponse
        guard !isOver, http == nil || http!.statusCode == 200 else { return completionHandler(.cancel) }
        let type = (response.mimeType ?? "").lowercased()
        isList = type.contains("mpegurl") || type.contains("scpls") || type.hasPrefix("text/")
        list = Data()
        gap = Int(http?.value(forHTTPHeaderField: "icy-metaint") ?? "") ?? 0
        (untilTitle, titleLeft, title) = (gap, 0, [])
        if !isList {
            let me = Unmanaged.passUnretained(self).toOpaque()
            AudioFileStreamOpen(me, { me, _, property, _ in
                if property == kAudioFileStreamProperty_ReadyToProducePackets {
                    Unmanaged<RadioStream>.fromOpaque(me).takeUnretainedValue().makeConverter()
                }
            }, { me, _, count, data, infos in
                Unmanaged<RadioStream>.fromOpaque(me).takeUnretainedValue().decode(data, Int(count), infos)
            }, type.contains("aac") ? kAudioFileAAC_ADTSType : kAudioFileMP3Type, &parser)
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if isList {
            list.append(data)
            if list.count > 65_536 { dataTask.cancel() }
            return
        }
        var rest = data[...]
        while !rest.isEmpty && !isOver {
            if titleLeft > 0 {
                let part = rest.prefix(titleLeft)
                title += part
                titleLeft -= part.count
                rest = rest.dropFirst(part.count)
                if titleLeft == 0 {
                    if let text = RadioStream.song(in: title) { onTitle(text) }
                    title = []
                    untilTitle = gap
                }
            } else if gap > 0 && untilTitle == 0 {
                titleLeft = Int(rest.first!) * 16
                if titleLeft == 0 { untilTitle = gap }
                rest = rest.dropFirst()
            } else {
                let part = gap > 0 ? rest.prefix(untilTitle) : rest
                untilTitle -= gap > 0 ? part.count : 0
                rest = rest.dropFirst(part.count)
                if let parser {
                    part.withUnsafeBytes { _ = AudioFileStreamParseBytes(parser, UInt32($0.count), $0.baseAddress, []) }
                }
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let converter { AudioConverterDispose(converter) }
        if let parser { AudioFileStreamClose(parser) }
        (converter, parser) = (nil, nil)
        guard !isOver else { return }
        if isList, error == nil, hops < 3, let next = RadioStream.address(in: list, at: task.currentRequest?.url) {
            hops += 1
            return open(next)
        }
        session.finishTasksAndInvalidate()
        onEnd()
    }

    /// The first address in a .m3u or .pls file
    static func address(in list: Data, at base: URL?) -> URL? {
        let text = String(decoding: list, as: UTF8.self)
        guard !text.contains("#EXT-X-") else { return nil }     // a stream in pieces (HLS), which this cannot play
        for line in text.split(whereSeparator: \.isNewline) {
            let line = line.trimmingCharacters(in: .whitespaces)
            if let start = line.range(of: "http", options: .caseInsensitive),
               start.lowerBound == line.startIndex || line.lowercased().hasPrefix("file") {
                return URL(string: String(line[start.lowerBound...]), relativeTo: base)
            }
        }
        return nil
    }

    /// The song in "StreamTitle='…';", empty between songs; nil if it says nothing of it.
    static func song(in bytes: [UInt8]) -> String? {
        let bytes = Array(bytes.prefix { $0 != 0 })
        let text = String(bytes: bytes, encoding: .utf8) ?? String(bytes: bytes, encoding: .isoLatin1) ?? ""
        guard let start = text.range(of: "StreamTitle='") else { return nil }
        var song = String(text[start.upperBound...])
        song = String(song[..<(song.range(of: "';")?.lowerBound ?? song.endIndex)])
        // iHeartRadio: Artist - text="Title" song_spot="M" …, with another kind of spot between songs
        if let title = song.range(of: "text=\"") {
            let after = song[title.upperBound...]
            let name = after[..<(after.firstIndex(of: "\"") ?? after.endIndex)]
            let artist = song[..<title.lowerBound].trimmingCharacters(in: CharacterSet(charactersIn: " -"))
            let isSong = !artist.isEmpty && (!song.contains("song_spot=\"") || song.contains("song_spot=\"M\""))
            return isSong ? "\(artist) - \(name)" : ""
        }
        song = song.trimmingCharacters(in: CharacterSet(charactersIn: " -"))
        return song.contains("=\"") ? "" : song
    }

    private func makeConverter() {
        guard let parser, converter == nil else { return }
        var from = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout.size(ofValue: from))
        AudioFileStreamGetProperty(parser, kAudioFileStreamProperty_DataFormat, &size, &from)
        // AAC may have a better version of itself inside.
        var listSize: UInt32 = 0
        if AudioFileStreamGetPropertyInfo(parser, kAudioFileStreamProperty_FormatList, &listSize, nil) == noErr, listSize > 0 {
            var formats = [AudioFormatListItem](repeating: AudioFormatListItem(),
                                                count: Int(listSize) / MemoryLayout<AudioFormatListItem>.stride)
            if AudioFileStreamGetProperty(parser, kAudioFileStreamProperty_FormatList, &listSize, &formats) == noErr {
                var best: UInt32 = 0
                size = 4
                if AudioFormatGetProperty(kAudioFormatProperty_FirstPlayableFormatFromList, listSize, &formats,
                                          &size, &best) == noErr, Int(best) < formats.count {
                    from = formats[Int(best)].mASBD
                }
            }
        }
        channels = min(from.mChannelsPerFrame, 2)
        var to = AudioStreamBasicDescription(
            mSampleRate: 44_100, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 2 * channels, mFramesPerPacket: 1, mBytesPerFrame: 2 * channels,
            mChannelsPerFrame: channels, mBitsPerChannel: 16, mReserved: 0)
        AudioConverterNew(&from, &to, &converter)
    }

    private func decode(_ data: UnsafeRawPointer, _ count: Int, _ infos: UnsafeMutablePointer<AudioStreamPacketDescription>?) {
        guard let converter, let infos else { return }
        let frames = 4096
        var sound = [Int16](repeating: 0, count: frames * 2)
        for i in 0..<count where !isOver {
            packet = UnsafeMutableRawPointer(mutating: data + Int(infos[i].mStartOffset))
            packetSize = infos[i].mDataByteSize
            var made: UInt32
            repeat {
                made = UInt32(frames)
                let channels = channels
                let status = sound.withUnsafeMutableBytes { bytes in
                    var buffers = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                        mNumberChannels: channels, mDataByteSize: made * 2 * channels, mData: bytes.baseAddress))
                    return AudioConverterFillComplexBuffer(converter, { _, count, buffers, info, me in
                        let me = Unmanaged<RadioStream>.fromOpaque(me!).takeUnretainedValue()
                        guard let packet = me.packet else {
                            count.pointee = 0
                            return RadioStream.noMore
                        }
                        count.pointee = 1
                        buffers.pointee.mBuffers.mData = packet
                        buffers.pointee.mBuffers.mDataByteSize = me.packetSize
                        me.packetInfo = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0,
                                                                     mDataByteSize: me.packetSize)
                        withUnsafeMutablePointer(to: &me.packetInfo) { info?.pointee = $0 }
                        me.packet = nil
                        return noErr
                    }, Unmanaged.passUnretained(self).toOpaque(), &made, &buffers, nil)
                }
                if status != noErr && status != RadioStream.noMore {
                    AudioConverterReset(converter)
                    break
                }
                let n = Int(made)
                if n > 0 {
                    if channels == 1 {
                        for k in stride(from: n - 1, through: 0, by: -1) { (sound[2 * k], sound[2 * k + 1]) = (sound[k], sound[k]) }
                    }
                    onSound(sound.withUnsafeBytes { Array($0[..<(n * 4)]) })
                }
            } while made == frames
        }
    }

    private static let noMore: OSStatus = 1
}
