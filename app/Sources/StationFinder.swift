// SPDX-License-Identifier: GPL-2.0-only
import CoreLocation
import Foundation

/// The kinds of programme that American RDS knows, by number.
enum Genre {
    static let names = [
        "", "News", "Information", "Sports", "Talk", "Rock", "Classic Rock", "Adult Hits", "Soft Rock", "Top 40",
        "Country", "Oldies", "Soft", "Nostalgia", "Jazz", "Classical", "Rhythm and Blues", "Soft R&B",
        "Foreign Language", "Religious Music", "Religious Talk", "Personality", "Public", "College",
        "Spanish Talk", "Spanish Music", "Hip-Hop",
    ]
    /// The first that fits a station's tags wins.
    private static let words: [(String, Int)] = [
        ("classic rock", 6), ("sport", 3), ("classical", 15), ("jazz", 14), ("hip hop", 26), ("hip-hop", 26),
        ("country", 10), ("top 40", 9), ("top40", 9), ("spanish", 25), ("latin", 25), ("salsa", 25),
        ("christian", 19), ("gospel", 19), ("religious", 20), ("soft rock", 8), ("rnb", 16), ("r&b", 16),
        ("urban", 16), ("oldies", 11), ("classic hits", 11), ("adult contemporary", 8), ("rock", 5), ("alternative", 5),
        ("college", 23), ("public radio", 22), ("npr", 22), ("news", 1), ("talk", 4), ("pop", 9), ("hits", 9),
    ]
    static func number(for tags: String) -> Int {
        let tags = tags.lowercased()
        return words.first { tags.contains($0.0) }?.1 ?? 0
    }
}

/// Finds the FM stations around a place, and their internet streams.
///
/// Around a place in the United States, the FCC's public list has the stations.
/// It is asked with the place, rounded to a tenth of a degree (some 10 km).  The
/// streams come, whichever has one first, from
///  - iHeartRadio's list of its stations, which its own site uses,
///  - the addresses that two large hosts make from the call letters, and
///  - Radio Browser, a free directory that volunteers keep.
/// None of these is told the place, but the hosts see which stations are near it.  Elsewhere, only Radio Browser is asked,
/// with the rounded place.
enum StationFinder {
    struct Stream: Codable {
        var name = "", homepage = "", tags = "", address = "", codec = ""
        var votes = 0, bitrate = 0
    }
    struct Licence {
        var call: String, tenths: Int, kilowatts: Double, kilometres: Double, city: String
        /// Roughly how strong it is here
        var strength: Double { kilowatts / pow(kilometres + 3, 2) }
        /// Beyond 60 km only the stronger ones can be heard.
        var isInRange: Bool { kilometres < 60 || strength > 0.0003 }
    }
    /// A stream that is surely the station's own
    struct Official: Codable {
        var call: String, tenths: Int, name: String, genre: Int, address: String
    }
    /// What is the same for every place in America
    struct Catalogue: Codable { var official: [Official], streams: [Stream] }
    struct Failure: LocalizedError { var errorDescription: String? }

    static func stations(around place: CLLocationCoordinate2D) async throws -> [Station] {
        let latitude = (place.latitude * 10).rounded() / 10, longitude = (place.longitude * 10).rounded() / 10
        // All states are in here; so are others, for which the FCC has nothing.
        if 18...72 ~= latitude && -180 ... -65 ~= longitude {
            let licences = try await licences(latitude, longitude)
            if !licences.isEmpty {
                return await match(licences, with: try await catalogue())
            }
        }
        let streams = try await directory("geo_lat=\(latitude)&geo_long=\(longitude)&geo_distance=60000")
        var found: [Int: (Station, Int)] = [:]
        for stream in streams {
            guard let tenths = frequency(in: stream.name), (found[tenths]?.1 ?? -1) < stream.votes else { continue }
            found[tenths] = (Station(tenths: tenths, name: tidy(stream.name), genre: Genre.number(for: stream.tags),
                                     address: stream.address), stream.votes)
        }
        return found.values.map(\.0).sorted { $0.tenths < $1.tenths }
    }

    // MARK: The FCC's list

    private static func licences(_ latitude: Double, _ longitude: Double) async throws -> [Licence] {
        func parts(_ degrees: Double) -> (Int, Int) {
            let minutes = Int((abs(degrees) * 60).rounded())
            return (minutes / 60, minutes % 60)
        }
        let (north, west) = (parts(latitude), parts(longitude))
        let data = try await load("https://transition.fcc.gov/fcc-bin/fmq?state=&serv=FM&vac=3&list=4&dist=100"
            + "&dlat2=\(north.0)&mlat2=\(north.1)&slat2=0&NS=N&dlon2=\(west.0)&mlon2=\(west.1)&slon2=0&EW=W&size=9")
        return parseLicences(String(decoding: data, as: UTF8.self))
    }

    static func parseLicences(_ text: String) -> [Licence] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            let columns = line.split(separator: "|", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard columns.count > 28, columns[3] == "FM", columns[12] == "US",
                  let megahertz = Double(columns[2].split(separator: " ").first ?? ""),
                  let distance = columns.last(where: { $0.hasSuffix(" km") })?.split(separator: " ").first.flatMap({ Double($0) })
            else { return nil }
            let power = columns[14...15].compactMap { $0.split(separator: " ").first.flatMap { Double($0) } }.max() ?? 0
            let call = columns[1].split(separator: "-").first.map(String.init) ?? ""
            return Licence(call: call, tenths: Int((megahertz * 10).rounded()), kilowatts: power,
                           kilometres: distance, city: columns[10].capitalized)
        }.filter(\.isInRange)
    }

    /// For each frequency, the stream of the strongest station there.  Only the
    /// call letters tell which stream is whose: many others have the same frequency.
    static func match(_ licences: [Licence], with catalogue: Catalogue) async -> [Station] {
        let calls = Set(licences.map(\.call))
        let official = Dictionary(catalogue.official.map { ("\($0.call) \($0.tenths)", $0) }, uniquingKeysWith: { first, _ in first })
        var byCall: [String: [Stream]] = [:]
        for stream in catalogue.streams {
            for word in Set((stream.name + " " + stream.homepage.uppercased()).split { !$0.isLetter && !$0.isNumber }.map(String.init))
            where calls.contains(word) || (word.hasSuffix("FM") && calls.contains(String(word.dropLast(2)))) {
                byCall[calls.contains(word) ? word : String(word.dropLast(2)), default: []].append(stream)
            }
        }
        let hosted = await hosted(calls.subtracting(licences.filter { official["\($0.call) \($0.tenths)"] != nil }.map(\.call)))

        func station(_ licence: Licence) -> Station? {
            let tenths = licence.tenths
            var station = Station(tenths: tenths, name: "", call: licence.call, city: licence.city, address: "")
            func score(_ stream: Stream) -> Int {
                let other = frequency(in: stream.name)
                return (other == tenths ? 1000 : other != nil ? -1000 : 0)
                    + (stream.name.contains(licence.call) ? 300 : 0)
                    // Second programmes carry the letters too.
                    + (stream.name.range(of: #"\bHD-?[2-4]\b"#, options: .regularExpression) != nil ? -900 : 0)
                    // "-DB" marks unrelated stations that borrow the letters.
                    + (stream.name.contains("\(licence.call)-DB") ? -9000 : 0)
                    + min(stream.votes, 200) + min(stream.bitrate, 128) / 4
            }
            let listed = byCall[licence.call]?.max { score($0) < score($1) }.flatMap { score($0) > -500 ? $0 : nil }
            if let listed { station.genre = Genre.number(for: listed.tags + " " + listed.name) }
            if let own = official["\(licence.call) \(tenths)"] {
                (station.name, station.address) = (own.name, own.address)
                if own.genre != 0 { station.genre = own.genre }
            } else if let own = hosted[licence.call] {
                let isPlain = own.name.uppercased().hasPrefix(licence.call)
                (station.name, station.address) = (isPlain ? listed.map { tidy($0.name) } ?? licence.call : own.name, own.address)
                if station.genre == 0 { station.genre = own.genre }
            } else if let listed {
                (station.name, station.address) = (tidy(listed.name), listed.address)
            } else {
                return nil
            }
            return station
        }
        return Dictionary(grouping: licences.filter { Station.dial.contains($0.tenths) }, by: \.tenths).values.compactMap { all in
            let all = all.sorted { $0.strength > $1.strength }
            return all.lazy.filter { $0.strength > all[0].strength / 20 }.compactMap(station).first
        }.sorted { $0.tenths < $1.tenths }
    }

    /// The stations whose streams are where Triton (for many owners) and Audacy
    /// put them.  Only the start of each answer is read.
    private static func hosted(_ calls: Set<String>) async -> [String: (name: String, genre: Int, address: String)] {
        let settings = URLSessionConfiguration.ephemeral
        settings.timeoutIntervalForRequest = 8
        settings.httpMaximumConnectionsPerHost = 6
        let session = URLSession(configuration: settings)
        defer { session.invalidateAndCancel() }
        return await withTaskGroup(of: (String, (String, Int, String)?).self) { group in
            var waiting = calls.sorted()[...], found: [String: (name: String, genre: Int, address: String)] = [:]
            func next() {
                guard let call = waiting.popFirst() else { return }
                group.addTask {
                    for address in ["https://playerservices.streamtheworld.com/api/livestream-redirect/\(call)FMAAC.aac",
                                    "https://live.amperwave.net/direct/audacy-\(call.lowercased())fmaac-imc"] {
                        var request = URLRequest(url: URL(string: address)!)
                        request.setValue("radio/1.0", forHTTPHeaderField: "User-Agent")
                        guard let (bytes, response) = try? await session.bytes(for: request) else { continue }
                        bytes.task.cancel()
                        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                              http.mimeType?.hasPrefix("audio/") == true else { continue }
                        let name = tidy(http.value(forHTTPHeaderField: "icy-name") ?? "")
                        return (call, (name.isEmpty ? call : name,
                                       Genre.number(for: http.value(forHTTPHeaderField: "icy-genre") ?? ""), address))
                    }
                    return (call, nil)
                }
            }
            for _ in 0..<8 { next() }
            for await (call, stream) in group {
                if let stream { found[call] = stream }
                next()
            }
            return found
        }
    }

    /// The place on the dial in a name such as "Z100 WHTZ FM 100.3"
    static func frequency(in name: String) -> Int? {
        guard let found = name.range(of: #"(?<![\d.])(8[7-9]|9\d|10[0-7])[.,]\d(?!\d)"#, options: .regularExpression),
              let megahertz = Double(name[found].replacingOccurrences(of: ",", with: ".")) else { return nil }
        let tenths = Int((megahertz * 10).rounded())
        // Outside America there are stations between those that the Zune's dial has.
        let nearest = tenths % 2 == 0 ? tenths + 1 : tenths
        return Station.dial.contains(nearest) ? nearest : nil
    }

    private static func tidy(_ name: String) -> String {
        name.split(whereSeparator: \.isWhitespace).joined(separator: " ").trimmingCharacters(in: CharacterSet(charactersIn: " _-|\""))
    }

    // MARK: The lists of streams

    private static let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("app.zune-emulator.ZuneHD/catalogue.json")

    /// Some 20 MB, so what matters of it is kept for a week.
    private static func catalogue() async throws -> Catalogue {
        if let date = try? cache.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
           date.timeIntervalSinceNow > -7 * 86_400, let data = try? Data(contentsOf: cache),
           let saved = try? JSONDecoder().decode(Catalogue.self, from: data) {
            return saved
        }
        async let first = iHeart(from: 0)
        async let second = iHeart(from: 5000)
        async let third = iHeart(from: 10_000)
        async let streams = directory("countrycode=US")
        let official = await first + second + third
        let found = Catalogue(official: official, streams: try await streams)
        if !official.isEmpty {
            try? FileManager.default.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? JSONEncoder().encode(found).write(to: cache, options: .atomic)
        }
        return found
    }

    /// Not a documented service: without it, the other two still find stations.
    private static func iHeart(from start: Int) async -> [Official] {
        guard let data = try? await load("https://us.api.iheart.com/api/v2/content/liveStations?countryCode=US&limit=5000&offset=\(start)"),
              let answer = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let hits = answer["hits"] as? [[String: Any]] else { return [] }
        return hits.compactMap { hit in
            guard hit["band"] as? String == "FM", let megahertz = (hit["freq"] as? String).flatMap(Double.init),
                  let call = (hit["callLetters"] as? String)?.split(separator: "-"), let letters = call.first,
                  call.count == 1 || call[1] == "FM", let name = hit["name"] as? String,
                  let streams = hit["streams"] as? [String: Any],
                  let given = (streams["secure_shoutcast_stream"] ?? streams["shoutcast_stream"]) as? String,
                  // Some addresses hold a key that is iHeartRadio's; leave those alone.
                  !given.contains("key="), !given.contains(".m3u8"),
                  // What follows says that iHeartRadio is listening, except for a path.
                  let address = given.contains("?mp=") ? given : given.split(separator: "?").first.map(String.init)
            else { return nil }
            let genres = (hit["genres"] as? [[String: Any]] ?? []).filter { $0["primary"] as? Bool == true }
                .compactMap { $0["name"] as? String }
            return Official(call: String(letters), tenths: Int((megahertz * 10).rounded()), name: tidy(name),
                            genre: Genre.number(for: genres.joined(separator: " ")), address: address)
        }
    }

    // MARK: Radio Browser

    private static func directory(_ query: String) async throws -> [Stream] {
        struct Entry: Decodable {
            var name: String?, homepage: String?, tags: String?, url_resolved: String?, codec: String?
            var votes: Int?, bitrate: Int?, hls: Int?
        }
        let data = try await load("https://all.api.radio-browser.info/json/stations/search?\(query)&hidebroken=true&limit=100000")
        return try JSONDecoder().decode([Entry].self, from: data).compactMap { entry in
            guard entry.hls != 1, ["MP3", "AAC", "AAC+"].contains(entry.codec), let address = entry.url_resolved,
                  address.hasPrefix("http") else { return nil }
            return Stream(name: entry.name ?? "", homepage: entry.homepage ?? "", tags: entry.tags ?? "",
                          address: address, codec: entry.codec ?? "", votes: entry.votes ?? 0,
                          bitrate: entry.bitrate ?? 0)
        }
    }

    private static func load(_ address: String) async throws -> Data {
        var request = URLRequest(url: URL(string: address)!, timeoutInterval: 60)
        request.setValue("radio/1.0", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession(configuration: .ephemeral).data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw Failure(errorDescription: "\(request.url?.host ?? "The server") did not answer as expected. Try again later.")
        }
        return data
    }
}
