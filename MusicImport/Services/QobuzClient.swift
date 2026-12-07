import Foundation

public struct QobuzCredentials: Codable, Sendable {
    public let appID: String
    public let token: String
    public let storefront: String
    public let experimental: Bool

    public init(appID: String, token: String, storefront: String, experimental: Bool) throws {
        let appID = appID.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let storefront = storefront.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard (1...32).contains(appID.count), appID.allSatisfy({ $0.isASCII && $0.isNumber }),
              (1...4096).contains(token.count),
              token.utf8.allSatisfy({ (33...126).contains($0) }),
              storefront.count == 2, storefront.allSatisfy({ $0.isASCII && $0.isLetter }) else {
            throw ImportProblem.message("Enter the Qobuz application ID, user session, and two-letter account country.")
        }
        self.appID = appID
        self.token = token
        self.storefront = storefront
        self.experimental = experimental
    }
}

public struct QobuzClient: ImportDestination {
    public struct Account: Sendable {
        public let scope: AccountScope
        public let name: String
        public let country: String?
    }

    private let credentials: QobuzCredentials
    private let api: QobuzAPI

    public init(credentials: QobuzCredentials) {
        self.credentials = credentials
        api = QobuzAPI(appID: credentials.appID, token: credentials.token)
    }

    public func scope() async throws -> AccountScope {
        try await account().scope
    }

    public func account() async throws -> Account {
        let data = try await api.request("user/get")
        let wrapped = try? JSONDecoder().decode(UserEnvelope.self, from: data)
        let user = if let wrapped { wrapped.user } else { try JSONDecoder().decode(User.self, from: data) }
        let country = [user.countryCode, user.country].compactMap { $0?.lowercased() }.first {
            $0.utf8.count == 2 && $0.utf8.allSatisfy { (97...122).contains($0) }
        }
        if let country, country != credentials.storefront {
            throw ImportProblem.message("The entered country does not match the Qobuz account.")
        }
        let scope = AccountScope(
            provider: .qobuz,
            account: fingerprint(Data(user.id.value.utf8)),
            storefront: credentials.storefront,
            connection: (credentials.experimental ? "web:" : "official:") + credentials.appID
        )
        let name = [user.displayName, user.login].compactMap { $0 }.first { !$0.isEmpty }
            ?? "Account \(scope.account.prefix(8))"
        return Account(scope: scope, name: name, country: country)
    }

    public func candidates(for media: Media) async throws -> [CatalogItem] {
        let term = [media.title, media.artist].filter { !$0.isEmpty }.joined(separator: " ")
        let payload: Collections = try await api.read(
            "\(media.kind.rawValue)/search", fields: ["query": term, "limit": "12", "offset": "0"]
        )
        guard let page = payload.page(for: media.kind) else { throw ImportProblem.incomplete }
        return page.items.compactMap { asCatalog($0, kind: media.kind) }
    }

    public func releaseBarcodes(trackIDs: Set<String>) async throws -> [String: String] {
        let ids = trackIDs.compactMap(Int64.init).filter { $0 > 0 }.sorted()
        var result = [String: String]()
        var albums = [String: String]()
        for start in stride(from: 0, to: ids.count, by: 40) {
            try Task.checkCancellation()
            let batch = Array(ids[start..<min(start + 40, ids.count)])
            let payload: ReleaseLookup
            do {
                payload = try await api.readTrackMetadata(batch)
            } catch ImportProblem.rateLimited(let interval) {
                let delay = max(1, interval ?? 30)
                guard delay <= 30 else { throw ImportProblem.rateLimited(interval) }
                try await Task.sleep(for: .seconds(delay))
                payload = try await api.readTrackMetadata(batch)
            }
            let requested = Set(batch.map(String.init))
            for track in payload.tracks.items where requested.contains(track.id.value) {
                if let upc = track.album?.upc?.value, !upc.isEmpty {
                    result[track.id.value] = upc
                } else if let id = track.album?.id?.value {
                    albums[track.id.value] = id
                }
            }
        }
        let albumIDs = Set(albums.values).sorted()
        var albumCodes = [String: String]()
        for start in stride(from: 0, to: albumIDs.count, by: 4) {
            try Task.checkCancellation()
            let batch = albumIDs[start..<min(start + 4, albumIDs.count)]
            let codes = try await withThrowingTaskGroup(of: (String, String?).self) { tasks in
                for id in batch {
                    tasks.addTask {
                        do {
                            let album: ReleaseLookup.Album = try await api.read(
                                "album/get", fields: ["album_id": id, "limit": "1"]
                            )
                            return (id, album.id?.value == id ? album.upc?.value : nil)
                        } catch ImportProblem.response(404) {
                            return (id, nil)
                        }
                    }
                }
                return try await tasks.reduce(into: [String: String]()) { $0[$1.0] = $1.1 }
            }
            albumCodes.merge(codes) { old, _ in old }
        }
        for (track, album) in albums { result[track] = albumCodes[album] }
        return result
    }

    public func savedIDs(kind: MediaKind) async throws -> Set<String> {
        Set(try await favoriteEntries(kind: kind).map { $0.id.value })
    }

    public func checkAlbumFavoritesAccess() async throws {
        _ = try await favoritePage(kind: .album, offset: 0, limit: 1)
    }

    private func favoriteEntries(kind: MediaKind) async throws -> [Entry] {
        try await all { offset in
            try await favoritePage(kind: kind, offset: offset, limit: 100)
        }
    }

    private func favoritePage(kind: MediaKind, offset: Int, limit: Int) async throws -> Page {
        let payload: Collections = try await api.read(
            "favorite/getUserFavorites",
            fields: ["type": kind.plural, "limit": String(limit), "offset": String(offset)]
        )
        guard let page = payload.page(for: kind) else { throw ImportProblem.incomplete }
        return page
    }

    public func save(_ item: CatalogItem) async throws {
        var fields = ["album_ids": "", "artist_ids": "", "track_ids": ""]
        fields["\(item.media.kind.rawValue)_ids"] = item.id
        _ = try await api.request("favorite/create", fields: fields, post: true)
    }

    public func playlists() async throws -> [RemotePlaylist] {
        let entries = try await all { offset in
            let payload: Collections = try await api.read(
                "playlist/getUserPlaylists", fields: ["filter": "owner", "limit": "100", "offset": String(offset)]
            )
            guard let page = payload.playlists else { throw ImportProblem.incomplete }
            return page
        }
        let result = entries.compactMap { entry in
            entry.name.map { RemotePlaylist(id: entry.id.value, name: $0, marker: entry.description) }
        }
        guard result.count == entries.count else { throw ImportProblem.incomplete }
        return result
    }

    public func playlistTracks(id: String) async throws -> [String] {
        try await all { offset in
            let entry: Entry = try await api.read(
                "playlist/get", fields: ["playlist_id": id, "extra": "tracks", "limit": "100", "offset": String(offset)]
            )
            guard entry.id.value == id, let tracks = entry.tracks else { throw ImportProblem.incomplete }
            return tracks
        }.map { $0.id.value }
    }

    public func createPlaylist(name: String, marker: String) async throws {
        _ = try await api.request("playlist/create", fields: [
            "name": name, "description": marker, "is_public": "false", "is_collaborative": "false"
        ], post: true)
    }

    public func appendTracks(_ ids: [String], to playlist: String) async throws {
        guard ids.allSatisfy({ !$0.isEmpty && $0.allSatisfy({ $0.isASCII && $0.isNumber }) }) else {
            throw ImportProblem.incomplete
        }
        _ = try await api.request("playlist/addTracks", fields: [
            "playlist_id": playlist, "track_ids": ids.joined(separator: ","), "no_duplicate": "false"
        ], post: true)
    }

    private func all(_ load: (Int) async throws -> Page) async throws -> [Entry] {
        var result: [Entry] = []
        var expectedTotal: Int?
        for _ in 0..<200 {
            let offset = result.count
            let page = try await load(offset)
            if let reportedOffset = page.offset, reportedOffset != offset { throw ImportProblem.incomplete }
            if let total = page.total {
                guard expectedTotal == nil || expectedTotal == total else { throw ImportProblem.incomplete }
                expectedTotal = total
            }
            result += page.items
            if let total = expectedTotal {
                guard result.count <= total else { throw ImportProblem.incomplete }
                if result.count == total { return result }
            } else if page.items.count < (page.limit ?? 100) {
                return result
            }
            guard !page.items.isEmpty else { throw ImportProblem.incomplete }
        }
        throw ImportProblem.incomplete
    }

    private func asCatalog(_ entry: Entry, kind: MediaKind) -> CatalogItem? {
        guard entry.streamable != false, let title = entry.title ?? entry.name, !title.isEmpty else { return nil }
        let target = entry.version.flatMap { $0.isEmpty ? nil : $0 }
        let displayTitle = target.map { "\(title) (\($0))" } ?? title
        let artist = (entry.performer ?? entry.artist ?? entry.album?.artist)?.name ?? ""
        return CatalogItem(
            id: entry.id.value,
            media: Media(kind: kind, title: displayTitle, artist: artist, album: entry.album?.title,
                         isrc: entry.isrc, upc: entry.upc?.value, duration: entry.duration),
            url: entry.url
        )
    }

    private struct ID: Decodable {
        let value: String
        init(from decoder: any Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let string = try? container.decode(String.self) { value = string }
            else { value = String(try container.decode(Int64.self)) }
            guard !value.isEmpty else { throw ImportProblem.incomplete }
        }
    }

    private struct UserEnvelope: Decodable { let user: User }
    private struct User: Decodable {
        let id: ID
        let countryCode: String?
        let country: String?
        let displayName: String?
        let login: String?

        enum CodingKeys: String, CodingKey {
            case id, country, login
            case countryCode = "country_code"
            case displayName = "display_name"
        }
    }
    private struct Page: Decodable {
        let items: [Entry]
        let limit: Int?
        let offset: Int?
        let total: Int?
    }
    private struct Collections: Decodable {
        let albums: Page?
        let tracks: Page?
        let artists: Page?
        let playlists: Page?
        func page(for kind: MediaKind) -> Page? {
            switch kind {
            case .album: albums
            case .track: tracks
            case .artist: artists
            }
        }
    }
    private struct ArtistSummary: Decodable { let name: String? }
    private struct AlbumSummary: Decodable { let title: String?; let artist: ArtistSummary? }
    private struct ReleaseLookup: Decodable {
        let tracks: Tracks

        struct Tracks: Decodable {
            let items: [Track]
        }

        struct Track: Decodable {
            let id: ID
            let album: Album?
        }

        struct Album: Decodable {
            let id: ID?
            let upc: ID?
        }
    }
    private struct Entry: Decodable {
        let id: ID
        let title: String?
        let name: String?
        let version: String?
        let description: String?
        let artist: ArtistSummary?
        let performer: ArtistSummary?
        let album: AlbumSummary?
        let isrc: String?
        let upc: ID?
        let duration: Int?
        let tracks: Page?
        let streamable: Bool?
        let url: URL?
    }
}

struct QobuzAPI: Sendable {
    let appID: String
    let token: String?
    private static let session = URLSession(
        configuration: .ephemeral, delegate: NoQobuzRedirects(), delegateQueue: nil
    )

    func read<T: Decodable>(_ path: String, fields: [String: String] = [:]) async throws -> T {
        try JSONDecoder().decode(T.self, from: await request(path, fields: fields))
    }

    func readTrackMetadata<T: Decodable>(_ ids: [Int64]) async throws -> T {
        let body = try JSONEncoder().encode(["tracks_id": ids])
        let data = try await request("track/getList", post: true, jsonBody: body)
        return try JSONDecoder().decode(T.self, from: data)
    }

    func request(
        _ path: String, fields: [String: String] = [:], post: Bool = false, jsonBody: Data? = nil
    ) async throws -> Data {
        guard path.allSatisfy({ $0.isASCII && ($0.isLetter || $0 == "/") }) else { throw ImportProblem.incomplete }
        var components = URLComponents()
        components.scheme = "https"
        components.host = "www.qobuz.com"
        components.path = "/api.json/0.2/" + path
        if !post, !fields.isEmpty {
            components.percentEncodedQuery = try formEncode(fields)
        }
        guard let url = components.url else { throw ImportProblem.incomplete }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue(appID, forHTTPHeaderField: "X-App-Id")
        if let token { request.setValue(token, forHTTPHeaderField: "X-User-Auth-Token") }
        if post {
            request.httpMethod = "POST"
            request.setValue(jsonBody == nil ? "application/x-www-form-urlencoded" : "application/json",
                             forHTTPHeaderField: "Content-Type")
            request.httpBody = try jsonBody ?? Data(formEncode(fields).utf8)
        }
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await Self.session.data(for: request)
        } catch {
            try Task.checkCancellation()
            throw ImportProblem.message("Could not reach Qobuz. Check the connection and verify any pending write.")
        }
        guard let response = response as? HTTPURLResponse else { throw ImportProblem.incomplete }
        let status = response.statusCode
        if status == 401 || status == 403 { throw ImportProblem.unauthorized }
        if status == 429 {
            throw ImportProblem.rateLimited(response.value(forHTTPHeaderField: "Retry-After").flatMap(Int.init))
        }
        guard (200..<300).contains(status) else { throw ImportProblem.response(status) }
        if let failure = try? JSONDecoder().decode(Status.self, from: data), failure.status == "error" {
            throw ImportProblem.message("Qobuz declined the operation.")
        }
        return data
    }

    private func formEncode(_ fields: [String: String]) throws -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return try fields.sorted(by: { $0.key < $1.key }).map { name, value in
            guard let key = name.addingPercentEncoding(withAllowedCharacters: allowed),
                  let encoded = value.addingPercentEncoding(withAllowedCharacters: allowed) else {
                throw ImportProblem.incomplete
            }
            return key + "=" + encoded
        }.joined(separator: "&")
    }

    private struct Status: Decodable { let status: String }
}

private final class NoQobuzRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

extension QobuzClient: QobuzFavoritesReading {
    private struct FavoriteClocks: Decodable { let last_update: [String: Int] }

    public func explicitFavorites(previous: FavoritesReadout?) async throws -> FavoritesReadout {
        var result = FavoritesReadout()
        let now = Date()
        let full = previous?.fullReadAt.map { now.timeIntervalSince($0) >= 24 * 60 * 60 } ?? true
        result.fullReadAt = previous?.fullReadAt
        do {
            let clocks: FavoriteClocks = try await api.read("user/lastUpdate")
            for kind in MediaKind.allCases {
                if let hint = clocks.last_update["favorite_\(kind.rawValue)"], hint > 0 {
                    result.hints[kind] = hint
                }
            }
        } catch {
            try Task.checkCancellation()
            if case ImportProblem.unauthorized = error { throw error }
            if case ImportProblem.rateLimited(let interval) = error {
                result.retryAt = now.addingTimeInterval(Double(max(30, interval ?? 60)))
            }
        }

        var compact: [String: [ID]]?
        let reusable = MediaKind.allCases.filter { kind in
            if let cached = previous?.collections[kind], cached.issue == nil,
               let hint = result.hints[kind], previous?.hints[kind] == hint { return true }
            return false
        }
        if !full, reusable.count < MediaKind.allCases.count, result.retryAt == nil {
            do {
                compact = try await api.read("favorite/getUserFavoriteIds", fields: ["limit": "5000"])
            } catch {
                try Task.checkCancellation()
                if case ImportProblem.unauthorized = error { throw error }
                if case ImportProblem.rateLimited(let interval) = error {
                    result.retryAt = now.addingTimeInterval(Double(max(30, interval ?? 60)))
                }
            }
        }
        for kind in MediaKind.allCases {
            if result.retryAt != nil {
                result.collections[kind] = FavoriteCollection([], observed: 0,
                    issue: "Qobuz rate limited the scan. Check again after the wait.")
                continue
            }
            let cached = previous?.collections[kind]
            if !full, let cached, cached.issue == nil {
                let compactIDs = compact?[kind.plural]
                if reusable.contains(kind) || (result.hints[kind] != nil && compactIDs.map({
                    $0.count < 5000 && Set($0.map(\.value)) == Set(cached.items.keys)
                }) == true) {
                    result.collections[kind] = cached
                    continue
                }
            }
            do {
                let entries = try await favoriteEntries(kind: kind)
                let items = entries.map { entry in
                    let catalog = asCatalog(entry, kind: kind)
                    return FavoriteItem(id: entry.id.value, catalogID: entry.id.value,
                        label: catalog?.media.label ?? entry.title ?? entry.name ?? entry.id.value, media: catalog?.media)
                }
                let issue = Set(items.map(\.id)).count != items.count ? "Qobuz repeated favorite IDs across pages." : nil
                result.collections[kind] = FavoriteCollection(items, observed: entries.count, issue: issue)
            } catch {
                try Task.checkCancellation()
                if case ImportProblem.unauthorized = error { throw error }
                result.record(error, kind: kind)
            }
        }
        if full && result.complete { result.fullReadAt = now }
        return result
    }
}

extension QobuzClient: FavoriteAdditionEndpoint {
    public func favoriteMembership(id: String, kind: MediaKind, favoriteSongsPlaylistID: String?) async throws -> Bool? {
        let entries = try await favoriteEntries(kind: kind)
        let ids = Set(entries.map(\.id.value))
        guard ids.count == entries.count else { throw ImportProblem.incomplete }
        return ids.contains(id)
    }

    public func addFavorite(id: String, kind: MediaKind) async throws {
        guard !id.isEmpty, id.utf8.count <= 64,
              id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_".contains($0)) }) else {
            throw ImportProblem.incomplete
        }
        try await save(CatalogItem(id: id, media: Media(kind: kind, title: "")))
    }
}
