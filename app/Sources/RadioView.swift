// SPDX-License-Identifier: GPL-2.0-only
import CoreLocation
import SwiftUI

/// The radio stations in range of the Zune, kept in the app's settings.
final class StationList: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published private(set) var stations: [Station] = []
    @Published private(set) var isSearching = false
    /// Where the stations were found, as typed; empty for the Mac's location
    @Published private(set) var place = UserDefaults.standard.string(forKey: "radioPlace") ?? ""
    @Published var problem: String?

    /// Told of every change, and at first.
    var onChange: (([Station]) -> Void)? { didSet { onChange?(stations) } }

    private let locator = CLLocationManager()
    private var isLocating = false

    override init() {
        super.init()
        if let saved = UserDefaults.standard.data(forKey: "radioStations"),
           let list = try? JSONDecoder().decode([Station].self, from: saved) {
            stations = list
        }
        locator.delegate = self
        locator.desiredAccuracy = kCLLocationAccuracyThreeKilometers
    }

    private func keep(_ list: [Station]) {
        stations = list.sorted { $0.tenths < $1.tenths }
        UserDefaults.standard.set(try? JSONEncoder().encode(stations), forKey: "radioStations")
        onChange?(stations)
    }

    /// In place of whatever has that frequency, and of `old`.
    func put(_ station: Station, for old: Int?) {
        keep(stations.filter { $0.tenths != station.tenths && $0.tenths != old } + [station])
    }

    func remove(_ doomed: Set<Int>) { keep(stations.filter { !doomed.contains($0.tenths) }) }

    // MARK: Finding

    func find(near text: String) {
        guard !isSearching else { return }
        isSearching = true
        CLGeocoder().geocodeAddressString(text) { [weak self] places, _ in
            guard let found = places?.first?.location else {
                self?.fail("No place called “\(text)” was found.")
                return
            }
            self?.find(at: found.coordinate, called: text)
        }
    }

    func findHere() {
        guard !isSearching else { return }
        (isSearching, isLocating) = (true, true)
        locate()
    }

    private func locate() {
        guard isLocating else { return }
        switch locator.authorizationStatus {
        case .notDetermined: locator.requestWhenInUseAuthorization()
        case .denied, .restricted:
            fail("The app may not use your location. Type a city or ZIP code, or allow it in "
                 + "System Settings > Privacy & Security > Location Services.")
        default: locator.requestLocation()
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) { locate() }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard isLocating, let found = locations.last else { return }
        isLocating = false
        find(at: found.coordinate, called: "")
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        guard isLocating, (error as? CLError)?.code != .locationUnknown else { return }
        fail("Your Mac could not tell where it is. Type a city or ZIP code instead.")
    }

    private func fail(_ text: String) { (isSearching, isLocating, problem) = (false, false, text) }

    private func find(at coordinate: CLLocationCoordinate2D, called text: String) {
        Task { @MainActor in
            do {
                let found = try await StationFinder.stations(around: coordinate)
                guard !found.isEmpty else { return fail("No stations with an internet stream were found there.") }
                let own = stations.filter(\.isOwn), taken = Set(own.map(\.tenths))
                keep(own + found.filter { !taken.contains($0.tenths) })
                place = text
                UserDefaults.standard.set(text, forKey: "radioPlace")
                isSearching = false
            } catch {
                fail(error.localizedDescription)
            }
        }
    }
}

/// The media manager's page for the radio
struct RadioView: View {
    /// A station being entered or changed
    struct Editing: Identifiable {
        let id = UUID()
        var station: Station?           // nil: a new one
    }

    @ObservedObject var list: StationList
    let search: String
    @Binding var selection: Set<Int>
    @Binding var editing: Editing?
    @State private var place = ""

    private var found: [Station] {
        search.isEmpty ? list.stations : list.stations.filter { station in
            [station.name, station.call, station.city, station.frequency, Genre.names[station.genre]]
                .contains { $0.localizedStandardContains(search) }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    TextField("City or ZIP code", text: $place).textFieldStyle(.roundedBorder).frame(maxWidth: 220)
                        .onSubmit(find)
                    Button("Find Stations", action: find)
                        .disabled(place.trimmingCharacters(in: .whitespaces).isEmpty)
                    Button { list.findHere() } label: { Label("Use My Location", systemImage: "location") }
                    if list.isSearching { ProgressView().controlSize(.small).padding(.leading, 8) }
                    Spacer()
                }
                .disabled(list.isSearching)
                Text("The rounded location (about 10 km) goes to the FCC’s station list, or outside the U.S. to "
                     + "radio-browser.info. Apple looks up the places you type. Stream hosts are asked for the stations nearby.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(12)
            Divider()
            if list.stations.isEmpty {
                Message(symbol: "antenna.radiowaves.left.and.right", title: "No Stations Yet",
                        detail: "Find the FM stations of a place, or click + to enter one. They play over the internet.")
                    .frame(maxHeight: .infinity)
            } else if found.isEmpty {
                Message(symbol: "magnifyingglass", title: "No Results", detail: "Nothing matches “\(search)”.")
                    .frame(maxHeight: .infinity)
            } else {
                Table(found, selection: $selection) {
                    TableColumn("MHz") { Text($0.frequency).monospacedDigit() }.width(50)
                    TableColumn("Station") { Text($0.name).lineLimit(1) }.width(min: 140, ideal: 260)
                    TableColumn("Call Letters") { Text($0.call).foregroundStyle(.secondary) }.width(80)
                    TableColumn("Genre") { Text(Genre.names[$0.genre]).foregroundStyle(.secondary) }.width(min: 70, ideal: 110)
                    TableColumn("City") { Text($0.isOwn ? "Added by you" : $0.city).foregroundStyle(.secondary) }
                        .width(min: 70, ideal: 120)
                }
                .contextMenu(forSelectionType: Int.self) { chosen in
                    if chosen.count == 1, let station = list.stations.first(where: { chosen.contains($0.id) }) {
                        Button("Edit…") { editing = Editing(station: station) }
                    }
                    if !chosen.isEmpty { Button("Remove", role: .destructive) { list.remove(chosen) } }
                } primaryAction: { chosen in
                    if let station = list.stations.first(where: { chosen.contains($0.id) }) {
                        editing = Editing(station: station)
                    }
                }
                .onDeleteCommand { list.remove(selection) }
            }
        }
        .onAppear { place = list.place }
        .onChange(of: list.stations) { selection.formIntersection(list.stations.map(\.id)) }
        .sheet(item: $editing) { StationForm(list: list, old: $0.station) }
        .alert("The Stations Could Not Be Found", isPresented: Binding(
            get: { list.problem != nil }, set: { if !$0 { list.problem = nil } })) {
            Button("OK") {}
        } message: {
            Text(list.problem ?? "")
        }
    }

    private func find() {
        let text = place.trimmingCharacters(in: .whitespaces)
        if !text.isEmpty { list.find(near: text) }
    }
}

private struct StationForm: View {
    @ObservedObject var list: StationList
    let old: Station?
    @State private var tenths: Int
    @State private var name: String
    @State private var address: String
    @State private var genre: Int
    @Environment(\.dismiss) private var dismiss

    init(list: StationList, old: Station?) {
        (self.list, self.old) = (list, old)
        let taken = Set(list.stations.map(\.tenths))
        _tenths = State(initialValue: old?.tenths ?? Station.dial.first { !taken.contains($0) } ?? 879)
        _name = State(initialValue: old?.name ?? "")
        _address = State(initialValue: old?.address ?? "")
        _genre = State(initialValue: old?.genre ?? 0)
    }

    private var url: String? {
        let text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: text), ["http", "https"].contains(url.scheme?.lowercased()), url.host != nil else { return nil }
        return text
    }

    private var replaced: Station? { list.stations.first { $0.tenths == tenths && $0.tenths != old?.tenths } }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(old == nil ? "Add a Station" : "Edit Station").font(.headline)
            Form {
                Picker("Frequency", selection: $tenths) {
                    ForEach(Station.dial, id: \.self) { Text(String(format: "%.1f MHz", Double($0) / 10)).tag($0) }
                }
                TextField("Name", text: $name)
                TextField("Stream address", text: $address, prompt: Text("https://… (MP3 or AAC)"))
                Picker("Genre", selection: $genre) {
                    ForEach(Genre.names.indices, id: \.self) { Text($0 == 0 ? "None" : Genre.names[$0]).tag($0) }
                }
            }
            if let replaced {
                Text("This replaces \(replaced.name).").font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(old == nil ? "Add" : "Save") {
                    var station = old ?? Station(tenths: tenths, name: "", address: "")
                    (station.tenths, station.name) = (tenths, name.trimmingCharacters(in: .whitespaces))
                    (station.address, station.genre, station.isOwn) = (url!, genre, true)
                    list.put(station, for: old?.tenths)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(url == nil || name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 440)
    }
}
