// SPDX-License-Identifier: GPL-2.0-only
import SwiftUI
import UniformTypeIdentifiers

/// The media manager window.
struct LibraryView: View {
    enum Section: String, CaseIterable, Identifiable {
        case songs = "Songs", albums = "Albums", artists = "Artists"
        case photos = "Photos", videos = "Videos", radio = "Radio"
        var id: Self { self }
        var symbol: String {
            switch self {
            case .songs: return "music.note"
            case .albums: return "square.stack"
            case .artists: return "music.mic"
            case .photos: return "photo"
            case .videos: return "film"
            case .radio: return "antenna.radiowaves.left.and.right"
            }
        }
    }

    @ObservedObject var library: Library
    let stations: StationList
    let chooseFiles: () -> Void
    /// What the sidebar has selected.
    enum Place: Hashable {
        case section(Section), playlist(Int)
    }

    /// The question for a playlist's name
    struct Naming: Identifiable {
        let id = UUID()
        var playlist: Playlist?         // nil: a new one, with these songs
        var songs: [Int] = []
    }

    @State var place: Place? = .section(.songs)
    @State private var naming: Naming?
    @State private var name = ""
    @State private var search = ""
    @State private var selection = Set<Int>()       // songs
    @State private var picked = Set<String>()       // photos or videos
    @State private var tuned = Set<Int>()           // radio stations
    @State private var editing: RadioView.Editing?
    @State private var album: Int?
    @State private var artist: String?
    @State private var doomed = Set<String>()
    @State private var isDropTarget = false

    var body: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                List(selection: $place) {
                    SwiftUI.Section("Music") {
                        ForEach([Section.songs, .albums, .artists, .radio]) { Label($0.rawValue, systemImage: $0.symbol).tag(Place.section($0)) }
                    }
                    SwiftUI.Section("Pictures") {
                        ForEach([Section.photos, .videos]) { Label($0.rawValue, systemImage: $0.symbol).tag(Place.section($0)) }
                    }
                    SwiftUI.Section("Playlists") {
                        ForEach(library.playlists) { playlist in
                            Label(playlist.title, systemImage: "music.note.list").lineLimit(1)
                                .tag(Place.playlist(playlist.id))
                                .dropDestination(for: String.self) { items, _ in
                                    let songs = SongDrag.songs(items)
                                    if !songs.isEmpty { library.add(songs, to: playlist.id) }
                                    return !songs.isEmpty
                                }
                                .contextMenu {
                                    Button("Rename…") { ask(Naming(playlist: playlist)) }
                                    Button("Delete Playlist…", role: .destructive) { doomed = [playlist.entry] }
                                }
                        }
                        Button { ask(Naming()) } label: { Label("New Playlist…", systemImage: "plus") }
                            .buttonStyle(.plain).foregroundStyle(.secondary)
                            .disabled(!library.isLoaded)
                            .dropDestination(for: String.self) { items, _ in
                                let songs = SongDrag.songs(items)
                                if !songs.isEmpty { ask(Naming(songs: songs)) }
                                return !songs.isEmpty
                            }
                    }
                }
                Capacity(library: library).padding(12)
            }
            .navigationSplitViewColumnWidth(min: 170, ideal: 190, max: 260)
        } detail: {
            VStack(spacing: 0) {
                body(of: place ?? .section(.songs)).frame(maxWidth: .infinity, maxHeight: .infinity)
                StatusLine(library: library)
            }
            .overlay { if isDropTarget { DropHint() } }
        }
        .searchable(text: $search, placement: .toolbar, prompt: "Search")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if place == .section(.radio) {
                    Button { editing = .init() } label: { Label("Add", systemImage: "plus") }
                        .help("Add a radio station by its stream address")
                    Button { stations.remove(tuned) } label: { Label("Remove", systemImage: "trash") }
                        .help("Remove the selected stations")
                        .keyboardShortcut(.delete, modifiers: .command)
                        .disabled(tuned.isEmpty)
                } else {
                    Button(action: chooseFiles) { Label("Add", systemImage: "plus") }
                        .help("Add music, photos, videos or folders to the Zune")
                        .disabled(!library.isReady)
                    Button { doomed = chosen } label: { Label("Delete", systemImage: "trash") }
                        .help("Delete the selected items from the Zune")
                        .keyboardShortcut(.delete, modifiers: .command)
                        .disabled(chosen.isEmpty)
                }
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTarget, perform: drop)
        .onChange(of: place) { (selection, picked, tuned, album, artist) = ([], [], [], nil, nil) }
        .onChange(of: library.songs) { selection.formIntersection(library.songs.map(\.id)) }
        .onChange(of: library.playlists.map(\.id)) {
            if case .playlist(let id) = place, !library.playlists.contains(where: { $0.id == id }) {
                place = .section(.songs)
            }
        }
        .alert(naming?.playlist == nil ? "New Playlist" : "Rename Playlist", isPresented: Binding(
            get: { naming != nil }, set: { if !$0 { naming = nil } }), presenting: naming) { asked in
            TextField("Name", text: $name)
            Button(asked.playlist == nil ? "Create" : "Rename") { answer(asked) }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog(doomedTitle, isPresented: Binding(get: { !doomed.isEmpty },
                                                              set: { if !$0 { doomed = [] } })) {
            Button("Delete", role: .destructive) { library.remove(doomed) }
        } message: {
            Text(doomed.first?.hasPrefix("l") == true ? "Its songs stay on the Zune."
                 : "Only the copy on the Zune is deleted. The files on your Mac are not touched.")
        }
        .alert("Some Items Were Not Added", isPresented: Binding(
            get: { library.problem != nil }, set: { if !$0 { library.problem = nil } })) {
            Button("OK") {}
        } message: {
            Text(library.problem ?? "")
        }
        .frame(minWidth: 680, minHeight: 380)
    }

    private var doomedTitle: String {
        if doomed.count == 1, let entry = doomed.first {
            let title = library.songs.first { $0.entry == entry }?.title
                ?? library.photos.first { $0.entry == entry }?.title
                ?? library.videos.first { $0.entry == entry }?.title
                ?? library.playlists.first { $0.entry == entry }?.title
            return "Delete “\(title ?? "")” from the Zune?"
        }
        let what = doomed.allSatisfy { $0.hasPrefix("p") } ? "photos"
            : doomed.allSatisfy { $0.hasPrefix("v") } ? "videos" : "songs"
        return "Delete \(doomed.count) \(what) from the Zune?"
    }

    private var chosen: Set<String> { selection.isEmpty ? picked : Set(selection.map(String.init)) }

    private func ask(_ question: Naming) {
        name = question.playlist?.title ?? "New Playlist"
        naming = question
    }

    private func answer(_ asked: Naming) {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        if var playlist = asked.playlist {
            playlist.title = title
            library.save(playlist)
        } else {
            library.makePlaylist(title, songs: asked.songs) { id in
                // Its row appears with the next list.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { place = .playlist(id) }
            }
        }
    }

    /// The menu items that put songs on a playlist
    private func playlistMenu(_ songs: [Int]) -> some View {
        Menu("Add to Playlist") {
            ForEach(library.playlists) { playlist in
                Button(playlist.title) { library.add(songs, to: playlist.id) }
            }
            if !library.playlists.isEmpty { Divider() }
            Button("New Playlist…") { ask(Naming(songs: songs)) }
        }
    }

    private func doom(_ songs: Set<Int>) { doomed = Set(songs.map(String.init)) }

    private func matches(_ texts: String...) -> Bool {
        search.split(separator: " ").allSatisfy { word in texts.contains { $0.localizedStandardContains(word) } }
    }

    private var found: [Song] {
        library.songs.filter { matches($0.title, $0.artist, $0.album) }
    }

    @ViewBuilder private func body(of place: Place) -> some View {
        switch place {
        case .section(.radio):
            RadioView(list: stations, search: search, selection: $tuned, editing: $editing)
        case .section(let section):
            body(of: section)
        case .playlist(let id):
            if let playlist = library.playlists.first(where: { $0.id == id }) {
                PlaylistView(playlist: playlist, library: library).id(id)
            } else {
                Loading(text: "Loading your library…")
            }
        }
    }

    @ViewBuilder private func body(of section: Section) -> some View {
        let photos = library.photos.filter { matches($0.title, $0.folder) }
        let videos = library.videos.filter { matches($0.title) }
        if !library.isReady {
            if let activity = library.activity {
                Loading(text: activity)
            } else {
                Message(symbol: "externaldrive.badge.exclamationmark", title: "The Zune Could Not Be Read", detail: "")
            }
        } else if !library.isLoaded {
            Loading(text: "Loading your library…")
        } else if section == .photos ? library.photos.isEmpty
                    : section == .videos ? library.videos.isEmpty : library.songs.isEmpty {
            let what = section == .photos ? "photos" : section == .videos ? "videos" : "songs"
            Message(symbol: section == .photos ? "photo.on.rectangle" : section == .videos ? "film" : "music.note.list",
                    title: "No \(what == "songs" ? "Music" : what.capitalized) Yet",
                    detail: "Drag \(what) or folders here, or click + to choose them.")
        } else if section == .photos ? photos.isEmpty : section == .videos ? videos.isEmpty : found.isEmpty {
            Message(symbol: "magnifyingglass", title: "No Results", detail: "Nothing matches “\(search)”.")
        } else {
            switch section {
            case .songs: SongTable(songs: found, selection: $selection, menu: playlistMenu, delete: doom)
            case .photos: PhotoGrid(photos: photos, covers: library.covers, picked: $picked) { doomed = $0 }
            case .videos: VideoGrid(videos: videos, covers: library.covers, picked: $picked) { doomed = $0 }
            case .albums: albums
            case .artists: artists
            case .radio: EmptyView()        // has a page of its own
            }
        }
    }

    @ViewBuilder private var albums: some View {
        let shown = Set(found.map(\.albumID))
        if let open = library.albums.first(where: { $0.id == album }) {
            VStack(spacing: 0) {
                HStack(spacing: 14) {
                    Button { (album, selection) = (nil, []) } label: { Image(systemName: "chevron.backward") }
                        .help("All albums").keyboardShortcut("[", modifiers: .command)
                    Cover(image: library.covers[String(open.id)], size: 72)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(open.title).font(.title3.bold())
                        Text(open.artist).foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(12)
                Divider()
                SongTable(songs: open.songs, byTrack: true, selection: $selection, menu: playlistMenu, delete: doom)
            }
        } else {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 136), spacing: 18)], spacing: 20) {
                    ForEach(library.albums.filter { shown.contains($0.id) }) { item in
                        Button { album = item.id } label: { AlbumCell(album: item, image: library.covers[String(item.id)]) }
                            .buttonStyle(.plain)
                            .contextMenu {
                                playlistMenu(item.songs.map(\.id))
                                Button("Delete Album from Zune…", role: .destructive) {
                                    doomed = Set(item.songs.map(\.entry))
                                }
                            }
                    }
                }
                .padding(18)
            }
        }
    }

    private var artists: some View {
        let names = Set(found.map(\.artistName)).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        return HSplitView {
            List(names, id: \.self, selection: $artist) { Text($0).lineLimit(1) }
                .frame(minWidth: 150, idealWidth: 210, maxWidth: 320)
            SongTable(songs: found.filter { $0.artistName == (artist ?? names.first) }, showsArtist: false,
                      selection: $selection, menu: playlistMenu, delete: doom)
            .frame(minWidth: 300)
        }
    }

    private func drop(_ providers: [NSItemProvider]) -> Bool {
        let group = DispatchGroup(), lock = NSLock()
        var urls: [URL] = []
        for provider in providers {
            group.enter()
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                if let url, url.isFileURL { lock.withLock { urls.append(url) } }
                group.leave()
            }
        }
        group.notify(queue: .main) { library.add(urls.sorted { $0.path < $1.path }) }
        return true
    }
}

/// Songs on their way to a playlist, as text: "zune-songs:12,13"
enum SongDrag {
    private static let prefix = "zune-songs:"
    static func text(_ songs: [Int]) -> String { prefix + songs.map(String.init).joined(separator: ",") }
    static func songs(_ texts: [String]) -> [Int] {
        texts.filter { $0.hasPrefix(prefix) }.flatMap { $0.dropFirst(prefix.count).split(separator: ",").compactMap { Int($0) } }
    }
}

private struct PlaylistView: View {
    private struct Row: Identifiable {
        let id: String                  // a song may be there twice
        let song: Song
    }

    let playlist: Playlist
    @ObservedObject var library: Library
    @State private var selection = Set<String>()

    private var rows: [Row] {
        let songs = Dictionary(uniqueKeysWithValues: library.songs.map { ($0.id, $0) })
        var seen: [Int: Int] = [:]
        return playlist.songs.compactMap { id in
            seen[id, default: 0] += 1
            return songs[id].map { Row(id: "\(id)-\(seen[id]!)", song: $0) }
        }
    }

    var body: some View {
        let rows = rows
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Cover(image: rows.lazy.compactMap { library.covers[String($0.song.albumID)] }.first, size: 72)
                VStack(alignment: .leading, spacing: 2) {
                    Text(playlist.title).font(.title3.bold()).lineLimit(1)
                    Text("\(rows.count) \(rows.count == 1 ? "song" : "songs"), "
                        + "\(rows.reduce(0) { $0 + $1.song.seconds } / 60) min").foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(12)
            Divider()
            if rows.isEmpty {
                Message(symbol: "music.note.list", title: "No Songs Yet",
                        detail: "Drag songs onto this playlist in the sidebar, or right-click them and choose Add to Playlist.")
                    .frame(maxHeight: .infinity)
            } else {
                List(selection: $selection) {
                    ForEach(rows) { row in
                        HStack(spacing: 10) {
                            Cover(image: library.covers[String(row.song.albumID)], size: 32)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(row.song.title).lineLimit(1)
                                Text(row.song.artistName).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            Text(row.song.time).foregroundStyle(.secondary).monospacedDigit()
                        }
                        .padding(.vertical, 2)
                    }
                    .onMove { from, to in
                        var ids = rows.map(\.song.id)
                        ids.move(fromOffsets: from, toOffset: to)
                        save(ids)
                    }
                }
                .contextMenu(forSelectionType: String.self) { picked in
                    if !picked.isEmpty { Button("Remove from Playlist") { remove(picked) } }
                }
                .onDeleteCommand { remove(selection) }
            }
        }
    }

    private func save(_ songs: [Int]) {
        var changed = playlist
        changed.songs = songs
        library.save(changed)
    }

    private func remove(_ picked: Set<String>) {
        save(rows.filter { !picked.contains($0.id) }.map(\.song.id))
        selection = []
    }
}

private struct SongTable<Extra: View>: View {
    let songs: [Song]
    var byTrack = false
    var showsArtist = true
    @Binding var selection: Set<Int>
    let menu: ([Int]) -> Extra
    let delete: (Set<Int>) -> Void
    @State private var order = [KeyPathComparator(\Song.title, comparator: .localizedStandard)]
    @State private var isSorted = false

    var body: some View {
        let shown = byTrack && !isSorted ? songs : songs.sorted(using: order)
        Table(of: Song.self, selection: $selection,
              sortOrder: Binding(get: { order }, set: { (order, isSorted) = ($0, true) })) {
            TableColumn("#", value: \.track) { Text($0.trackText).foregroundStyle(.secondary).monospacedDigit() }
                .width(28)
            TableColumn("Title", value: \.title, comparator: .localizedStandard)
            if showsArtist { TableColumn("Artist", value: \.artist, comparator: .localizedStandard) }
            TableColumn("Album", value: \.album, comparator: .localizedStandard)
            TableColumn("Genre", value: \.genre, comparator: .localizedStandard).width(min: 50, ideal: 90)
            TableColumn("Time", value: \.seconds) { Text($0.time).foregroundStyle(.secondary).monospacedDigit() }
                .width(48)
        } rows: {
            ForEach(shown) { song in
                // A selected row brings the others along.
                TableRow(song).draggable(SongDrag.text(
                    selection.contains(song.id) ? shown.map(\.id).filter(selection.contains) : [song.id]))
            }
        }
        .contextMenu(forSelectionType: Int.self) { ids in
            if !ids.isEmpty { menu(shown.map(\.id).filter(ids.contains)) }
            if !ids.isEmpty { Button("Delete from Zune…", role: .destructive) { delete(ids) } }
        }
        .onDeleteCommand { if !selection.isEmpty { delete(selection) } }
    }
}

private struct Cover: View {
    let image: NSImage?
    let size: CGFloat

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
            } else {
                Rectangle().fill(.quaternary)
                    .overlay(Image(systemName: "music.note").font(.system(size: size * 0.3)).foregroundStyle(.tertiary))
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 5))
    }
}

/// A picture in a grid: click to pick it, with Command to pick several.
private struct Pick<Under: View>: View {
    let entry: String
    let image: NSImage?
    let symbol: String
    let size: CGSize
    @Binding var picked: Set<String>
    let delete: (Set<String>) -> Void
    @ViewBuilder let under: Under

    var body: some View {
        let isPicked = picked.contains(entry)
        VStack(alignment: .leading, spacing: 3) {
            Group {
                if let image {
                    Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                } else {
                    Rectangle().fill(.quaternary).overlay(Image(systemName: symbol).foregroundStyle(.tertiary))
                }
            }
            .frame(width: size.width, height: size.height)
            .clipShape(RoundedRectangle(cornerRadius: 5))
            .padding(3)
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(isPicked ? Color.accentColor : .clear, lineWidth: 3))
            under.frame(width: size.width, alignment: .leading).padding(.horizontal, 3)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if NSEvent.modifierFlags.contains(.command) {
                picked.formSymmetricDifference([entry])
            } else {
                picked = [entry]
            }
        }
        .contextMenu {
            Button("Delete from Zune…", role: .destructive) { delete(isPicked ? picked : [entry]) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isPicked ? [.isButton, .isSelected] : .isButton)
    }
}

private struct PhotoGrid: View {
    let photos: [Photo]
    let covers: [String: NSImage]
    @Binding var picked: Set<String>
    let delete: (Set<String>) -> Void

    var body: some View {
        let folders = Dictionary(grouping: photos, by: \.folder)
            .sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 112), spacing: 8)], alignment: .leading, spacing: 8) {
                ForEach(folders, id: \.key) { folder, photos in
                    SwiftUI.Section {
                        ForEach(photos) { photo in
                            Pick(entry: photo.entry, image: covers[photo.entry], symbol: "photo",
                                 size: CGSize(width: 106, height: 106), picked: $picked, delete: delete) {}
                                .help(photo.title)
                                .accessibilityLabel(photo.title)
                        }
                    } header: {
                        HStack {
                            Text(folder).font(.headline)
                            Text("\(photos.count)").foregroundStyle(.secondary)
                            Spacer()
                            Button("Select All") { picked = Set(photos.map(\.entry)) }.buttonStyle(.link)
                        }
                        .padding(.top, 8)
                    }
                }
            }
            .padding(.horizontal, 18).padding(.bottom, 18)
        }
    }
}

private struct VideoGrid: View {
    let videos: [Video]
    let covers: [String: NSImage]
    @Binding var picked: Set<String>
    let delete: (Set<String>) -> Void

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 172), spacing: 14)], alignment: .leading, spacing: 16) {
                ForEach(videos) { video in
                    Pick(entry: video.entry, image: covers[video.entry], symbol: "film",
                         size: CGSize(width: 164, height: 123), picked: $picked, delete: delete) {
                        Text(video.title).lineLimit(1)
                        Text(video.time).font(.callout).foregroundStyle(.secondary).monospacedDigit()
                    }
                }
            }
            .padding(18)
        }
    }
}

private struct AlbumCell: View {
    let album: Album
    let image: NSImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Cover(image: image, size: 136)
            Text(album.title).lineLimit(1)
            Text(album.artist).lineLimit(1).font(.callout).foregroundStyle(.secondary)
        }
        .frame(width: 136, alignment: .leading)
        .contentShape(Rectangle())
    }
}

private struct Capacity: View {
    @ObservedObject var library: Library

    var body: some View {
        if library.total > 0 {
            VStack(alignment: .leading, spacing: 5) {
                ProgressView(value: Double(library.total - library.free), total: Double(library.total))
                Text("\(ByteCountFormatter.string(fromByteCount: library.free, countStyle: .file)) free")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

/// What is going on: at the foot of both windows while files are added or
/// deleted, and for a moment afterwards.  A thin line along the top edge
/// fills up; the text is centred in the rest.
struct ProgressBanner: View {
    @ObservedObject var library: Library
    /// Under the Zune's screen: black, with light type like the Zune's own.
    var isZune = false
    static let height: CGFloat = 38

    static func isNeeded(_ library: Library) -> Bool {
        library.isReady && (library.activity != nil || library.message != nil)
    }

    var body: some View {
        GeometryReader { area in
            let isBusy = library.activity != nil
            let isNarrow = area.size.width < 200
            ZStack(alignment: .topLeading) {
                Rectangle().fill(isZune ? Color.white.opacity(0.14) : Color(nsColor: .separatorColor))
                    .frame(height: 1)
                if isBusy {
                    Rectangle().fill(isZune ? Color(red: 0.96, green: 0.52, blue: 0.27) : Color.accentColor)
                        .frame(width: area.size.width * min(max(library.progress ?? 0, 0), 1), height: 2)
                        .animation(.easeOut(duration: 0.25), value: library.progress)
                }
                HStack(spacing: 8) {
                    if !isBusy {
                        Image(systemName: "checkmark").font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(isZune ? Color(red: 0.96, green: 0.52, blue: 0.27) : Color.accentColor)
                    }
                    Text(library.activity ?? library.message ?? "")
                        .lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 0)
                    if isBusy, !isNarrow {
                        Group {
                            if let position = library.position {
                                Text(position)
                            } else if let progress = library.progress {
                                Text(progress, format: .percent.precision(.fractionLength(0)))
                            }
                        }
                        .monospacedDigit().opacity(0.55).fixedSize()
                    }
                    if library.canCancel {
                        Button { library.cancel() } label: {
                            Image(systemName: "xmark").font(.system(size: 10, weight: .semibold))
                                .frame(width: 18, height: 18).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).opacity(0.55)
                        .help("Stop adding").accessibilityLabel("Stop adding")
                    }
                }
                .font(.system(size: isNarrow ? 11 : 13, weight: isZune ? .light : .regular))
                .foregroundStyle(isZune ? Color.white : Color.primary)
                .padding(.horizontal, isNarrow ? 6 : isZune ? 10 : 14)
                .frame(width: area.size.width, height: area.size.height)
            }
        }
        .frame(height: Self.height)
        .background(isZune ? Color.black : Color(nsColor: .windowBackgroundColor))
    }
}

private struct StatusLine: View {
    @ObservedObject var library: Library

    var body: some View {
        if ProgressBanner.isNeeded(library) {
            ProgressBanner(library: library)
        } else {
            Text(summary)
                .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                .frame(maxWidth: .infinity, minHeight: 28)
                .overlay(alignment: .top) { Divider() }
        }
    }

    private var summary: String {
        guard library.isLoaded else { return "" }
        let count = library.songs.count, minutes = library.songs.reduce(0) { $0 + $1.seconds } / 60
        let time = minutes >= 60 ? "\(minutes / 60) hr \(minutes % 60) min" : "\(minutes) min"
        func counted(_ n: Int, _ what: String) -> String { "\(n) \(what)\(n == 1 ? "" : "s")" }
        var parts = [counted(count, "song") + (count > 0 ? " (\(time))" : "")]
        if !library.photos.isEmpty { parts.append(counted(library.photos.count, "photo")) }
        if !library.videos.isEmpty { parts.append(counted(library.videos.count, "video")) }
        return parts.joined(separator: ", ")
    }
}

struct Message: View {
    let symbol, title, detail: String

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: symbol).font(.system(size: 38)).foregroundStyle(.tertiary)
            Text(title).font(.title2.bold()).foregroundStyle(.secondary)
            if !detail.isEmpty { Text(detail).foregroundStyle(.secondary) }
        }
        .padding()
    }
}

private struct Loading: View {
    let text: String

    var body: some View {
        VStack(spacing: 14) {
            ProgressView().controlSize(.large)
            Text(text).font(.title3).foregroundStyle(.secondary)
        }
    }
}

private struct DropHint: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 10)
            .strokeBorder(Color.accentColor, lineWidth: 3)
            .background(Color.accentColor.opacity(0.08))
            .overlay(Text("Drop to add to your Zune").font(.title2.bold())
                .padding(14).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10)))
            .padding(6)
            .allowsHitTesting(false)
    }
}
