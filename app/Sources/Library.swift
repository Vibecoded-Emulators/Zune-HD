// SPDX-License-Identifier: GPL-2.0-only
import AppKit

struct Song: Identifiable, Hashable, Decodable {
    let id: Int
    let title, artist, album, genre, path: String
    let seconds, track, album_id: Int
    var entry: String { String(id) }

    var albumID: Int { album_id }
    var artistName: String { artist.isEmpty ? "Unknown Artist" : artist }
    var time: String { String(format: "%d:%02d", seconds / 60, seconds % 60) }
    var trackText: String { track > 0 ? String(track) : "" }
}

struct Album: Identifiable {
    let id: Int
    let title, artist: String
    let songs: [Song]
}

struct Photo: Identifiable, Hashable, Decodable {
    let id: Int
    let title, folder, date: String
    var entry: String { "p\(id)" }
}

struct Video: Identifiable, Hashable, Decodable {
    let id: Int
    let title: String
    let seconds: Int
    var entry: String { "v\(id)" }
    var time: String {
        seconds >= 3600 ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
            : String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

struct Playlist: Identifiable, Hashable, Decodable {
    let id: Int
    var title: String
    var songs: [Int]
    var entry: String { "l\(id)" }
}

/// What is on the Zune, read and changed through
/// tools/media/zunemedia.py.  The Zune has to be off while it is changed.
@MainActor
final class Library: ObservableObject {
    @Published private(set) var songs: [Song] = []
    @Published private(set) var photos: [Photo] = []
    @Published private(set) var videos: [Video] = []
    @Published private(set) var playlists: [Playlist] = []
    /// Pictures of albums ("12"), photos ("p12") and videos ("v12").
    @Published private(set) var covers: [String: NSImage] = [:]
    @Published private(set) var free: Int64 = 0
    @Published private(set) var total: Int64 = 0
    @Published private(set) var isReady = false
    /// The first list has arrived.
    @Published private(set) var isLoaded = false
    /// What is going on, for the status line; nil when idle.
    @Published private(set) var activity: String?
    @Published private(set) var progress: Double?
    /// "3 of 4", while several files are added
    @Published private(set) var position: String?
    /// How the last job went, shown for a while.
    @Published private(set) var message: String?
    @Published var problem: String?

    /// Switches the Zune off, then calls back.
    var whenZuneIsOff: ((@escaping () -> Void) -> Void)?
    /// Nothing more to do: the Zune may start.
    var onIdle: (() -> Void)?

    private struct Event: Decodable {
        let event: String
        var done, total, added, exists, failed: Int?
        var part: Double?
        var free: Int64?
        var name, reason, jpeg, entry, state: String?
        var songs: [Song]?
        var photos: [Photo]?
        var videos: [Video]?
        var playlists: [Playlist]?
        var id: Int?

        private enum Key: String, CodingKey {
            case event, done, total, added, exists, failed, free, part
            case name, reason, jpeg, entry, state, songs, photos, videos, playlists, id
        }
        var capacity: Int64?
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Key.self)
            event = try c.decode(String.self, forKey: .event)
            done = try c.decodeIfPresent(Int.self, forKey: .done)
            capacity = try c.decodeIfPresent(Int64.self, forKey: .total)
            total = capacity.map { Int($0) }
            part = try c.decodeIfPresent(Double.self, forKey: .part)
            entry = try c.decodeIfPresent(String.self, forKey: .entry)
            photos = try c.decodeIfPresent([Photo].self, forKey: .photos)
            videos = try c.decodeIfPresent([Video].self, forKey: .videos)
            added = try c.decodeIfPresent(Int.self, forKey: .added)
            exists = try c.decodeIfPresent(Int.self, forKey: .exists)
            failed = try c.decodeIfPresent(Int.self, forKey: .failed)
            playlists = try c.decodeIfPresent([Playlist].self, forKey: .playlists)
            id = try c.decodeIfPresent(Int.self, forKey: .id)
            free = try c.decodeIfPresent(Int64.self, forKey: .free)
            name = try c.decodeIfPresent(String.self, forKey: .name)
            reason = try c.decodeIfPresent(String.self, forKey: .reason)
            state = try c.decodeIfPresent(String.self, forKey: .state)
            jpeg = try c.decodeIfPresent(String.self, forKey: .jpeg)
            songs = try c.decodeIfPresent([Song].self, forKey: .songs)
        }
    }

    private struct Job {
        let arguments: () -> [String]?      // asked for when its turn comes; nil: not needed any more
        let activity: String?
        let onEvent: (Event) -> Void
        let onEnd: () -> Void
        let canCancel: Bool
        let needsZuneOff: Bool
        let playlist: Int?                  // the playlist it saves
    }

    private var jobs: [Job] = []
    private var current: Job?
    private var running: Process?
    private var answers: FileHandle?
    private var generation = 0
    private var isWaiting = false
    var isBusy: Bool { (running != nil || isWaiting) && activity != nil }
    var isEmpty: Bool { songs.isEmpty && photos.isEmpty && videos.isEmpty }
    /// Adding can be stopped, between files or within a video.
    @Published private(set) var canCancel = false

    var albums: [Album] {
        Dictionary(grouping: songs.filter { $0.albumID != 0 }, by: \.albumID).map { id, songs in
            let sorted = songs.sorted { ($0.track, $0.title) < ($1.track, $1.title) }
            let artists = Set(songs.map(\.artistName))
            return Album(id: id, title: sorted[0].album,
                         artist: artists.count == 1 ? sorted[0].artistName : "Various Artists", songs: sorted)
        }
        .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    // MARK: Starting

    /// Read what is on the Zune.
    func start() {
        reload(activity: "Loading your library…")
    }

    /// Before the Zune starts: clears its start page of what is gone.
    func tidy(then: @escaping () -> Void) {
        run(["tidy"], activity: nil, onEvent: { _ in }, onEnd: then)
    }

    // MARK: Playlists

    // Saving means restarting the Zune, so changes show at once and are saved
    // together when no more have come for a while.  A new playlist has a
    // negative number until the app is closed; `numbers` has the Zune's.
    private var numbers: [Int: Int] = [:]
    private var unsaved: [Int] = []
    private var saving: DispatchWorkItem?
    var isSaving: Bool { current?.playlist != nil }

    /// Make a playlist; then is given its number.
    func makePlaylist(_ title: String, songs: [Int], then: @escaping (Int) -> Void = { _ in }) {
        guard isReady else { return }
        let id = min(playlists.map(\.id).min() ?? 0, numbers.keys.min() ?? 0, 0) - 1
        playlists.append(Playlist(id: id, title: title, songs: songs))
        sortPlaylists()
        saveSoon(id)
        then(id)
    }

    /// Change a playlist's title or songs.
    func save(_ playlist: Playlist) {
        guard isReady, let index = playlists.firstIndex(where: { $0.id == playlist.id }),
              playlists[index] != playlist else { return }
        playlists[index] = playlist
        sortPlaylists()
        saveSoon(playlist.id)
    }

    private func sortPlaylists() {
        playlists.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    private func saveSoon(_ id: Int) {
        if !unsaved.contains(id) { unsaved.append(id) }
        saving?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.savePlaylists() }
        saving = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: work)
    }

    /// Save the changed playlists.  Before quitting, the Zune is off already.
    func savePlaylists(quitting: Bool = false, then: @escaping () -> Void = {}) {
        saving?.cancel()
        let ids = unsaved
        guard !ids.isEmpty else { return then() }
        for id in ids {
            run({ [weak self] in
                guard let self, self.unsaved.contains(id),
                      let playlist = self.playlists.first(where: { $0.id == id }) else { return nil }
                let number = self.numbers[id] ?? id
                return ["playlist", number < 0 ? "new" : "l\(number)", playlist.title] + playlist.songs.map(String.init)
            }, activity: "Saving playlists…", needsZuneOff: !quitting, playlist: id) { [weak self] event in
                if event.event == "playlist", let number = event.id, id < 0 { self?.numbers[id] = number }
            } onEnd: {
                if quitting && id == ids.last { then() }
            }
        }
        if !quitting { reload() }
    }

    func add(_ songs: [Int], to id: Int) {
        guard var playlist = playlists.first(where: { $0.id == id }) else { return }
        let new = songs.filter { !playlist.songs.contains($0) }
        guard !new.isEmpty else { return show("Already in “\(playlist.title)”") }
        playlist.songs += new
        save(playlist)
        show("Added \(new.count) \(new.count == 1 ? "song" : "songs") to “\(playlist.title)”")
    }

    // MARK: Jobs

    func reload(activity: String? = nil) {
        run(["list"] + covers.keys, activity: activity) { [weak self] event in
            guard let self else { return }
            if let id = event.entry, let text = event.jpeg, let data = Data(base64Encoded: text),
               let image = NSImage(data: data) {
                covers[id] = image
            }
            guard let songs = event.songs else { return }
            self.songs = songs.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
            self.photos = (event.photos ?? []).sorted {
                ($0.date, $0.title) < ($1.date, $1.title)
            }
            self.videos = (event.videos ?? []).sorted {
                $0.title.localizedStandardCompare($1.title) == .orderedAscending
            }
            let mine = self.playlists.filter { self.unsaved.contains($0.id) }
            self.playlists = (event.playlists ?? []).map { list in
                let id = self.numbers.first { $0.value == list.id }?.key ?? list.id
                return Playlist(id: id, title: list.title, songs: list.songs)
            }.filter { list in !mine.contains { $0.id == list.id } } + mine
            self.sortPlaylists()
            (self.isLoaded, self.isReady) = (true, true)
            self.free = event.free ?? 0
            self.total = event.capacity ?? 0
        }
    }

    func add(_ urls: [URL]) {
        guard isReady else {
            problem = "Your library is still loading. Try again in a moment."
            return
        }
        guard !urls.isEmpty else { return }
        var failures: [String] = []
        run(["add"] + urls.map(\.path), activity: "Adding…", canCancel: true) { [weak self] event in
            guard let self else { return }
            switch event.event {
            case "progress":
                let done = event.done ?? 0, total = max(event.total ?? 1, 1)
                activity = ((event.name ?? "") as NSString).deletingPathExtension
                position = total == 1 ? nil : "\(done + 1) of \(total)"
                progress = (Double(done) + (event.part ?? 0)) / Double(total)
            case "ready":
                (activity, position, progress, canCancel) = ("Restarting the Zune…", nil, 1, false)
                whenZuneIsOff? { [weak self] in try? self?.answers?.write(contentsOf: Data([10])) }
            case "copying":
                activity = "Copying…"
            case "failed":
                failures.append("\(event.name ?? "A file"): \(event.reason ?? "it could not be added")")
            case "done":
                let added = event.added ?? 0, exists = event.exists ?? 0
                var parts: [String] = []
                if added > 0 { parts.append("Added \(added) \(added == 1 ? "item" : "items")") }
                if exists > 0 { parts.append("\(exists) already on the Zune") }
                show(parts.isEmpty ? nil : parts.joined(separator: ", "))
            default:
                break
            }
        } onEnd: { [weak self] in
            if failures.count > 8 {
                failures = Array(failures.prefix(8)) + ["…and \(failures.count - 8) more"]
            }
            if !failures.isEmpty { self?.problem = failures.joined(separator: "\n") }
            // An album may have got its cover only now.
            self?.covers = self?.covers.filter { Int($0.key) == nil } ?? [:]
            self?.reload()
        }
    }

    /// Entries: "12" is a song, "p12" a photo, "v12" a video, "l12" a playlist.
    func remove(_ entries: Set<String>) {
        guard isReady, !entries.isEmpty else { return }
        var removed = 0
        let lists = playlists.filter { entries.contains($0.entry) }.map(\.id)
        let others = entries.filter { !$0.hasPrefix("l") }.sorted()
        // Playlists the Zune does not have yet need nothing more.
        playlists.removeAll { lists.contains($0.id) }
        unsaved.removeAll { lists.contains($0) }
        run({ [weak self] in
            let known = lists.map { self?.numbers[$0] ?? $0 }.filter { $0 > 0 }
            removed = lists.count - known.count
            return known.isEmpty && others.isEmpty ? nil : ["remove"] + others + known.map { "l\($0)" }
        }, activity: "Deleting…", needsZuneOff: true) { [weak self] event in
            guard event.event == "removed", let entry = event.entry else { return }
            removed += 1
            self?.songs.removeAll { $0.entry == entry }
            self?.photos.removeAll { $0.entry == entry }
            self?.videos.removeAll { $0.entry == entry }
            if Int(entry) == nil { self?.covers[entry] = nil }     // the number may be used again
        } onEnd: { [weak self] in
            self?.show("Deleted \(removed) \(removed == 1 ? "item" : "items")")
            self?.reload()
        }
    }

    func cancel() {
        if canCancel { running?.terminate() }
    }

    private func show(_ text: String?) {
        message = text
        guard text != nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            if self?.message == text { self?.message = nil }
        }
    }

    private func run(_ arguments: [String], activity: String?, canCancel: Bool = false,
                     onEvent: @escaping (Event) -> Void, onEnd: @escaping () -> Void = {}) {
        run({ arguments }, activity: activity, canCancel: canCancel, onEvent: onEvent, onEnd: onEnd)
    }

    private func run(_ arguments: @escaping () -> [String]?, activity: String?, canCancel: Bool = false,
                     needsZuneOff: Bool = false, playlist: Int? = nil,
                     onEvent: @escaping (Event) -> Void, onEnd: @escaping () -> Void = {}) {
        jobs.append(Job(arguments: arguments, activity: activity, onEvent: onEvent, onEnd: onEnd,
                        canCancel: canCancel, needsZuneOff: needsZuneOff, playlist: playlist))
        next()
    }

    private func next() {
        guard running == nil, !isWaiting else { return }
        guard !jobs.isEmpty else { onIdle?(); return }
        let job = jobs.removeFirst(), mine = generation
        guard job.arguments() != nil else {
            job.onEnd()
            return next()
        }
        current = job
        activity = job.activity
        guard job.needsZuneOff else { return launch(job) }
        isWaiting = true
        whenZuneIsOff? { [weak self] in
            guard let self, self.generation == mine else { return }
            self.isWaiting = false
            self.launch(job)
        }
    }

    private func launch(_ job: Job) {
        // Asked again: while the Zune was switched off there may have been more changes.
        guard let arguments = job.arguments() else {
            (current, activity) = (nil, nil)
            job.onEnd()
            return next()
        }
        if let id = job.playlist { unsaved.removeAll { $0 == id } }
        let mine = generation
        canCancel = job.canCancel
        position = nil
        progress = nil
        let tool = Process(), output = Pipe(), input = Pipe()
        tool.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        tool.arguments = ["-I", Paths.mediaTool.path, "--json", Paths.disk.path] + arguments
        tool.environment = ProcessInfo.processInfo.environment.merging(
            ["PYTHONDONTWRITEBYTECODE": "1"]) { $1 }
        tool.standardInput = input
        tool.standardOutput = output
        tool.standardError = FileHandle.nullDevice
        do {
            try tool.run()
        } catch {
            problem = error.localizedDescription
            (current, activity) = (nil, nil)
            job.onEnd()
            return next()
        }
        running = tool
        answers = input.fileHandleForWriting
        let file = output.fileHandleForReading
        Thread.detachNewThread {
            var buffer = Data()
            while true {
                let data = file.availableData
                if data.isEmpty { break }
                buffer.append(data)
                while let end = buffer.firstIndex(of: 10) {
                    let line = Data(buffer[buffer.startIndex..<end])
                    buffer = Data(buffer[(end + 1)...])
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.generation == mine,
                              let event = try? JSONDecoder().decode(Event.self, from: line) else { return }
                        if event.event == "error" { self.problem = event.reason }
                        job.onEvent(event)
                    }
                }
            }
            tool.waitUntilExit()
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == mine else { return }
                self.running = nil
                self.current = nil
                self.answers = nil
                self.activity = nil
                self.canCancel = false
                self.progress = nil
                job.onEnd()
                self.next()
            }
        }
    }

    /// Before quitting or restarting: have the tool stop where it safely can.
    /// It is never killed, as it may be changing the Zune's disk.
    /// Changed playlists are still to be saved then, with savePlaylists.
    func finish(then: @escaping () -> Void) {
        saving?.cancel()
        if running != nil, isSaving {       // takes a moment only
            jobs = []
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { self.finish(then: then) }
            return
        }
        generation += 1
        current = nil
        (jobs, isWaiting, activity, canCancel) = ([], false, nil, false)
        let tool = running
        (running, answers) = (nil, nil)
        tool?.terminate()
        func wait() {
            guard let tool, tool.isRunning else { return then() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { wait() }
        }
        wait()
    }
}
