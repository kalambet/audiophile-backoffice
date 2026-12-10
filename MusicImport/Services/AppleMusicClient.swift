import Foundation
@preconcurrency import MusicKit

struct AppleMusicTokenFailure: LocalizedError {
    let cause: any Error
    var developer = false

    var errorDescription: String? {
        developer ? "MusicKit couldn’t get a developer token." : "MusicKit couldn’t get a user token."
    }
}

public struct ApplePlaylistISRCs: Sendable {
    public var libraryToCatalog: [String: String] = [:]
    public var codes: [String: String] = [:]
    public var failedRequests = 0

    public init() {}
}

public struct AppleMusicClient: Sendable {
    public init() {}

    public func authorize() async throws -> AccountScope {
        guard await MusicAuthorization.request() == .authorized else { throw ImportProblem.unauthorized }
        let subscription = try await MusicSubscription.current
        guard subscription.hasCloudLibraryEnabled else {
            throw ImportProblem.message("Turn on Sync Library in Music before connecting Apple Music.")
        }
        let result = try await scope()
        let _: [Resource] = try await pages("/v1/me/library/albums", query: ["limit": "1"], maximumPages: 1)
        return result
    }

    public func scope() async throws -> AccountScope {
        guard MusicAuthorization.currentStatus == .authorized else { throw ImportProblem.unauthorized }
        let tokens = MusicDataRequest.tokenProvider
        let developer = try await requestToken(developer: true) { try await tokens.developerToken(options: []) }
        let user = try await requestToken { try await tokens.userToken(for: developer, options: []) }
        let storefront = try await MusicDataRequest.currentCountryCode.lowercased()
        guard !user.isEmpty, storefront.count == 2, storefront.allSatisfy(\.isASCII) else {
            throw ImportProblem.incomplete
        }
        return AccountScope(provider: .apple, account: fingerprint(Data(user.utf8)),
                            storefront: storefront, connection: "MusicKit")
    }

    private func requestToken(developer: Bool = false, _ request: () async throws -> String) async throws -> String {
        do {
            return try await request()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            let cause = (error as? MusicDataRequest.Error).map {
                ImportProblem.response($0.originalResponse.urlResponse.statusCode)
            }
            throw AppleMusicTokenFailure(cause: cause ?? error, developer: developer)
        }
    }

    public func sourcePlaylists() async throws -> [RemotePlaylist] {
        let resources: [Resource] = try await pages("/v1/me/library/playlists", query: ["limit": "100"])
        return resources.compactMap { entry in
            entry.attributes?.name.map { RemotePlaylist(id: entry.id, name: $0) }
        }
    }

    public func sourcePlaylist(id: String, title: String, limit: Int) async throws -> SourceCollection {
        let resources: [Resource] = try await pages(
            "/v1/me/library/playlists/\(try pathID(id))/tracks",
            query: ["limit": String(limit)], maximumPages: 1
        )
        let items = resources.prefix(limit).compactMap { asCatalog($0, kind: .track)?.media }
        return try source(title, kind: .playlist, items: items)
    }

    public func sourceAlbums(limit: Int) async throws -> SourceCollection {
        let albums: [Resource] = try await pages(
            "/v1/me/library/albums", query: ["include": "catalog", "limit": String(limit)], maximumPages: 1
        )
        let items = albums.prefix(limit).compactMap { album in
            let catalog = album.relationships?["catalog"]?.data.first
            let resource = catalog.map { Resource(id: $0.id, attributes: $0.attributes ?? album.attributes, relationships: nil) } ?? album
            return asCatalog(resource, kind: .album)?.media
        }
        return try source("Apple Music saved albums", kind: .savedAlbums, items: items)
    }

    public func sourceArtists(limit: Int) async throws -> SourceCollection {
        let artists: [Resource] = try await pages(
            "/v1/me/library/artists", query: ["filter[inFavorites]": "true", "limit": "100"]
        )
        let items = artists.filter { $0.attributes?.inFavorites == true }.prefix(limit)
            .compactMap { asCatalog($0, kind: .artist)?.media }
        return try source("Apple Music favorite artists", kind: .followedArtists, items: items)
    }

    public func sourceFavorites(limit: Int) async throws -> SourceCollection {
        let songs: [Resource] = try await pages(
            "/v1/me/library/songs", query: ["extend": "inFavorites", "include": "catalog", "limit": "100"]
        )
        let items = songs.filter { $0.attributes?.inFavorites == true }.prefix(limit).compactMap { song in
            let resource = song.relationships?["catalog"]?.data.first.map {
                Resource(id: $0.id, attributes: $0.attributes ?? song.attributes, relationships: nil)
            } ?? song
            return asCatalog(resource, kind: .track)?.media
        }
        return try source("Apple Music favorite songs", kind: .favoriteTracks, items: items)
    }

    public func sourceReplay(limit: Int) async throws -> SourceCollection {
        let envelope: Envelope<ReplaySummary> = try await decode(
            "/v1/me/music-summaries", query: ["filter[year]": "latest", "views": "top-songs"]
        )
        guard let songs = envelope.data.first?.views?["top-songs"]?.data else { throw ImportProblem.incomplete }
        let items = songs.prefix(limit).compactMap { asCatalog($0, kind: .track)?.media }
        return try source("Apple Music Replay", kind: .playlist, items: items)
    }

    private func source(_ title: String, kind: SourceKind, items: [Media]) throws -> SourceCollection {
        guard !items.isEmpty else { throw ImportProblem.message("No eligible Apple Music items were returned.") }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return SourceCollection(title: title, origin: "Apple Music", kind: kind, items: items,
                                fingerprint: fingerprint(try encoder.encode(items)))
    }

    private func asCatalog(_ entry: Resource, kind: MediaKind) -> CatalogItem? {
        guard let attributes = entry.attributes, let title = attributes.name, !title.isEmpty else { return nil }
        return CatalogItem(id: entry.id, media: Media(
            kind: kind, title: title, artist: attributes.artistName ?? "", album: attributes.albumName,
            isrc: attributes.isrc, upc: attributes.upc, duration: attributes.durationInMillis.map { $0 / 1_000 }
        ), url: attributes.url)
    }

    private func pages<T: Decodable & Sendable>(
        _ path: String, query: [String: String] = [:], maximumPages: Int = 200
    ) async throws -> [T] {
        var url = try makeURL(path, query: query)
        var collected: [T] = []
        var visited: Set<URL> = []
        for _ in 0..<maximumPages {
            guard visited.insert(url).inserted else { throw ImportProblem.incomplete }
            let envelope = try JSONDecoder().decode(Envelope<T>.self, from: await request(url))
            collected += envelope.data
            guard let next = envelope.next else { return collected }
            if maximumPages == 1 { return collected }
            guard let nextURL = URL(string: next, relativeTo: url)?.absoluteURL else {
                throw ImportProblem.incomplete
            }
            url = nextURL
        }
        throw ImportProblem.incomplete
    }

    private func decode<T: Decodable>(_ path: String, query: [String: String] = [:]) async throws -> T {
        try JSONDecoder().decode(T.self, from: await request(path, query: query))
    }

    private func request(
        _ path: String, query: [String: String] = [:]
    ) async throws -> Data {
        try await request(makeURL(path, query: query))
    }

    private func request(_ url: URL) async throws -> Data {
        guard url.scheme == "https", url.host == "api.music.apple.com", url.path.hasPrefix("/v1/"),
              url.user == nil, url.password == nil, url.port == nil else { throw ImportProblem.incomplete }
        let request = URLRequest(url: url, timeoutInterval: 20)
        do {
            let response = try await MusicDataRequest(urlRequest: request).response()
            guard (200..<300).contains(response.urlResponse.statusCode) else {
                throw responseError(response.urlResponse)
            }
            return response.data
        } catch let error as MusicDataRequest.Error {
            throw responseError(error.originalResponse.urlResponse)
        } catch let error as MusicTokenRequestError {
            throw AppleMusicTokenFailure(cause: error, developer: error == .developerTokenRequestFailed)
        }
    }

    private func responseError(_ response: HTTPURLResponse) -> ImportProblem {
        switch response.statusCode {
        case 401, 403: .unauthorized
        case 429: .rateLimited(response.value(forHTTPHeaderField: "Retry-After").flatMap(Int.init))
        default: .response(response.statusCode)
        }
    }

    private func makeURL(_ path: String, query: [String: String]) throws -> URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "api.music.apple.com"
        components.path = path
        if !query.isEmpty {
            components.queryItems = query.sorted(by: { $0.key < $1.key }).map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        guard let url = components.url else { throw ImportProblem.incomplete }
        return url
    }

    private func pathID(_ id: String) throws -> String {
        guard !id.isEmpty, id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || ".-_".contains($0)) }),
              id != ".", id != ".." else { throw ImportProblem.incomplete }
        return id
    }

    private struct Envelope<T: Decodable & Sendable>: Decodable, Sendable {
        let data: [T]
        let next: String?
        let meta: PageMetadata?
    }
    private struct PageMetadata: Decodable, Sendable {
        let total: Int?
    }

    private struct PlaylistFolderRoot: Decodable {
        let data: [CatalogReference]
        let meta: FolderMetadata?

        struct FolderMetadata: Decodable {
            let filters: [String: [String: [CatalogReference]]]?
        }
    }
    private struct ReplaySummary: Decodable { let views: [String: Envelope<Resource>]? }
    private struct Resource: Decodable, Sendable {
        let id: String
        let attributes: Attributes?
        let relationships: [String: Envelope<CatalogReference>]?
        var type: String? = nil
    }
    private struct CatalogReference: Decodable, Sendable {
        let id: String
        let attributes: Attributes?
    }
    private struct Attributes: Decodable, Sendable {
        let name: String?
        let artistName: String?
        let albumName: String?
        let isrc: String?
        let upc: String?
        let durationInMillis: Int?
        let url: URL?
        let inFavorites: Bool?
        let canEdit: Bool?
        let hasCatalog: Bool?
        let isFavoriteSongsPlaylist: Bool?
        let playParams: PlayParameters?
    }
    private struct PlayParameters: Decodable, Sendable {
        let catalogId: String?
        let kind: String?
    }
}

extension AppleMusicClient {
    public func lookupPlaylistISRCs(
        inventory: FullInventory,
        storefront: String,
        progress: @Sendable (Int, Int) async -> Void
    ) async throws -> ApplePlaylistISRCs {
        guard storefront.utf8.count == 2, storefront.utf8.allSatisfy({ (97...122).contains($0) }) else {
            throw ImportProblem.incomplete
        }
        let tracks = inventory.groups.filter { $0.kind == .playlist }.flatMap(\.items).filter { $0.media != nil }
        var result = ApplePlaylistISRCs()
        var mapped = [String: Set<String>]()
        for item in tracks {
            if let catalogID = item.catalogID, Self.isSongCatalogID(catalogID) {
                mapped[item.sourceID, default: []].insert(catalogID)
            }
        }
        for (libraryID, ids) in mapped where ids.count == 1 {
            result.libraryToCatalog[libraryID] = ids.first
        }
        let unmapped = Set(tracks.compactMap { item -> String? in
            guard item.catalogID == nil, result.libraryToCatalog[item.sourceID] == nil,
                  item.sourceID.hasPrefix("i."), (try? pathID(item.sourceID)) != nil else { return nil }
            return item.sourceID
        }).sorted()
        for batch in Self.idBatches(unmapped) {
            try Task.checkCancellation()
            let songs = try await readIDBatch(path: "/v1/me/library/songs", ids: batch, include: "catalog")
            if let songs {
                for song in songs {
                    if let id = song.relationships?["catalog"]?.data.first?.id ?? song.attributes?.playParams?.catalogId,
                       Self.isSongCatalogID(id) {
                        result.libraryToCatalog[song.id] = id
                    }
                }
            } else {
                result.failedRequests += 1
            }
        }

        var known = [String: Set<String>]()
        for item in tracks {
            if let id = item.catalogID, let code = item.media?.isrc { known[id, default: []].insert(code) }
        }
        for (id, values) in known where values.count == 1 { result.codes[id] = values.first }
        let ids = Set(tracks.compactMap { $0.catalogID ?? result.libraryToCatalog[$0.sourceID] }
            .filter { Self.isSongCatalogID($0) && result.codes[$0] == nil }).sorted()
        var checked = 0
        for batch in Self.idBatches(ids) {
            try Task.checkCancellation()
            let songs = try await readIDBatch(path: "/v1/catalog/\(storefront)/songs", ids: batch)
            if let songs {
                for song in songs {
                    guard let code = song.attributes?.isrc?.uppercased(), code.utf8.count == 12,
                          code.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) }) else { continue }
                    result.codes[song.id] = code
                }
            } else {
                result.failedRequests += 1
            }
            checked += batch.count
            await progress(checked, ids.count)
        }
        return result
    }

    private static func isSongCatalogID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.allSatisfy { (48...57).contains($0) }
    }

    private static func idBatches(_ ids: [String]) -> [ArraySlice<String>] {
        stride(from: 0, to: ids.count, by: 100).map { ids[$0..<min($0 + 100, ids.count)] }
    }

    public func releaseBarcodes(
        songIDs: Set<String>, storefront: String
    ) async throws -> [String: String] {
        guard storefront.utf8.count == 2, storefront.utf8.allSatisfy({ (97...122).contains($0) }) else {
            throw ImportProblem.incomplete
        }
        var albumsForSong = [String: Set<String>]()
        for batch in Self.idBatches(songIDs.filter(Self.isSongCatalogID).sorted()) {
            try Task.checkCancellation()
            let songs = try await readIDBatch(path: "/v1/catalog/\(storefront)/songs", ids: batch, include: "albums")
            for song in songs ?? [] {
                guard song.relationships?["albums"]?.next == nil else { continue }
                let albums = song.relationships?["albums"]?.data ?? []
                let albumName = song.attributes?.albumName
                let named = albums.filter { albumName != nil && $0.attributes?.name == albumName }
                let possible = named.isEmpty ? albums : named
                if possible.count == 1 { albumsForSong[song.id] = Set(possible.map(\.id)) }
            }
        }
        let albumIDs = Set(albumsForSong.values.flatMap { $0 }).filter(Self.isSongCatalogID).sorted()
        var barcodes = [String: String]()
        for batch in Self.idBatches(albumIDs) {
            try Task.checkCancellation()
            let albums = try await readIDBatch(path: "/v1/catalog/\(storefront)/albums", ids: batch)
            for album in albums ?? [] { barcodes[album.id] = album.attributes?.upc }
        }
        return albumsForSong.compactMapValues { $0.first.flatMap { barcodes[$0] } }
    }

    private func readIDBatch(
        path: String, ids: ArraySlice<String>, include: String? = nil
    ) async throws -> [Resource]? {
        var query = ["ids": ids.joined(separator: ",")]
        query["include"] = include
        do {
            let response: Envelope<Resource> = try await decode(path, query: query)
            return response.data
        } catch ImportProblem.rateLimited(let interval) {
            let seconds = max(1, interval ?? 30)
            guard seconds <= 30 else { throw ImportProblem.rateLimited(interval) }
            try await Task.sleep(for: .seconds(seconds))
            let response: Envelope<Resource> = try await decode(path, query: query)
            return response.data
        } catch ImportProblem.response(404) where ids.count > 1 {
            let middle = ids.startIndex + ids.count / 2
            let left = try await readIDBatch(path: path, ids: ids[..<middle], include: include)
            let right = try await readIDBatch(path: path, ids: ids[middle...], include: include)
            guard let left, let right else { return nil }
            return left + right
        } catch ImportProblem.response(404) {
            return []
        } catch ImportProblem.unauthorized {
            throw ImportProblem.unauthorized
        } catch {
            try Task.checkCancellation()
            return nil
        }
    }

    public func captureFullLibrary(
        favoriteSongsPlaylistID: String? = nil,
        checkpoint: @Sendable (FullInventory) async throws -> Void
    ) async throws -> FullInventory {
        var inventory = FullInventory()
        inventory.favoriteSongsPlaylistID = favoriteSongsPlaylistID
        var playlistResources: [Resource] = []
        do {
            _ = try await fullPages("/v1/me/library/playlists", query: ["extend": "inFavorites"]) { records, total in
                playlistResources = records
                inventory.playlistCount = records.count
                inventory.playlistExpected = total
                try await checkpoint(inventory)
            }
        } catch {
            try Task.checkCancellation()
            inventory.inventoryIssues.append("Playlist inventory: \(error.localizedDescription)")
        }

        var folders: [String: String] = [:]
        do {
            folders = try await playlistFolders()
        } catch {
            try Task.checkCancellation()
            inventory.inventoryIssues.append("Playlist folder paths could not be verified. Playlist contents are listed separately.")
        }

        var favoritePlaylistIDs = Set<String>()
        var listed = Set<String>()
        for playlist in playlistResources {
            guard listed.insert(playlist.id).inserted else {
                inventory.inventoryIssues.append("Apple Music returned a repeated playlist identifier.")
                continue
            }
            let name = playlist.attributes?.name ?? "Unnamed playlist"
            var group = FullSourceGroup(id: playlist.id, name: name, kind: .playlist)
            group.folder = folders[playlist.id]
            group.favorite = playlist.attributes?.inFavorites
            // A personal mix or a user-created list with this name does not prove a favorite.
            if playlist.attributes?.isFavoriteSongsPlaylist == true || playlist.id == favoriteSongsPlaylistID {
                favoritePlaylistIDs.insert(playlist.id)
            }
            let index = inventory.groups.count
            inventory.groups.append(group)
            do {
                let id = try pathID(playlist.id)
                _ = try await fullPages("/v1/me/library/playlists/\(id)/tracks") { records, total in
                    inventory.groups[index].items = records.map { fullItem($0, kind: .track) }
                    inventory.groups[index].observed = records.count
                    inventory.groups[index].expected = total
                    try await checkpoint(inventory)
                }
            } catch {
                try Task.checkCancellation()
                inventory.groups[index].issue = error.localizedDescription
                try await checkpoint(inventory)
            }
        }

        for kind in [FullSourceKind.savedAlbums, .favoriteAlbums, .favoriteSongs, .favoriteArtists] {
            inventory.groups.append(FullSourceGroup(id: kind.rawValue, name: kind.rawValue, kind: kind))
        }
        let albums = inventory.groups.count - 4
        let favoriteAlbums = albums + 1
        let songs = albums + 2
        let artists = albums + 3
        let favoritePlaylists = inventory.groups.filter { favoritePlaylistIDs.contains($0.id) }

        do {
            _ = try await fullPages("/v1/me/library/albums", query: ["extend": "inFavorites", "include": "catalog"]) {
                records, total in
                inventory.groups[albums].items = records.map { fullItem($0, kind: .album, preferCatalog: true) }
                inventory.groups[albums].observed = records.count
                inventory.groups[albums].expected = total
                inventory.groups[favoriteAlbums].items = records.filter { $0.attributes?.inFavorites == true }
                    .map { fullItem($0, kind: .album, preferCatalog: true) }
                inventory.groups[favoriteAlbums].observed = records.count
                inventory.groups[favoriteAlbums].expected = total
                inventory.groups[favoriteAlbums].issue = unknownFavorites(in: records, kind: .album)
                try await checkpoint(inventory)
            }
        } catch {
            try Task.checkCancellation()
            inventory.groups[albums].issue = error.localizedDescription
            inventory.groups[favoriteAlbums].issue = error.localizedDescription
        }

        func reconciledSongs(_ records: [Resource]) -> [FullSourceItem] {
            let flagged = records.filter { $0.attributes?.inFavorites == true }
                .map { fullItem($0, kind: .track, preferCatalog: true) }
            var seen = Set<String>()
            return (flagged + favoritePlaylists.flatMap(\.items)).filter { item in
                let identity = item.catalogID.map { "catalog:\($0)" } ?? "library:\(item.sourceID)"
                return seen.insert(identity).inserted
            }
        }
        inventory.groups[songs].items = reconciledSongs([])
        do {
            _ = try await fullPages("/v1/me/library/songs", query: ["extend": "inFavorites", "include": "catalog"]) {
                records, total in
                inventory.flaggedFavoriteSongs = records.filter { $0.attributes?.inFavorites == true }
                    .map { fullItem($0, kind: .track, preferCatalog: true) }
                inventory.groups[songs].items = reconciledSongs(records)
                inventory.groups[songs].observed = records.count
                inventory.groups[songs].expected = total
                inventory.groups[songs].issue = unknownFavorites(in: records, kind: .track)
                try await checkpoint(inventory)
            }
        } catch {
            try Task.checkCancellation()
            inventory.groups[songs].issue = error.localizedDescription
        }
        if favoritePlaylists.isEmpty || favoritePlaylists.contains(where: { $0.issue != nil }) ||
            (favoriteSongsPlaylistID != nil && favoritePlaylists.allSatisfy({ $0.id != favoriteSongsPlaylistID })) {
            let details = [
                inventory.groups[songs].issue, "The system Favorite Songs playlist could not be verified in full."
            ].compactMap { $0 }
            inventory.groups[songs].issue = details.joined(separator: " ")
        }

        do {
            _ = try await fullPages("/v1/me/library/artists", query: ["filter[inFavorites]": "true", "extend": "inFavorites"]) {
                records, total in
                inventory.groups[artists].items = records.filter { $0.attributes?.inFavorites == true }
                    .map { fullItem($0, kind: .artist, preferCatalog: true) }
                inventory.groups[artists].observed = records.count
                inventory.groups[artists].expected = total
                inventory.groups[artists].issue = unknownFavorites(in: records, kind: .artist)
                try await checkpoint(inventory)
            }
        } catch {
            try Task.checkCancellation()
            inventory.groups[artists].issue = error.localizedDescription
        }

        inventory.capturing = false
        try await checkpoint(inventory)
        return inventory
    }

    private func unknownFavorites(in records: [Resource], kind: MediaKind) -> String? {
        let missing = records.count(where: { $0.attributes?.inFavorites == nil })
        return missing == 0 ? nil : "Apple Music omitted the favorite flag for \(missing) \(kind.plural)."
    }

    private func fullItem(_ entry: Resource, kind: MediaKind, preferCatalog: Bool = false) -> FullSourceItem {
        let catalog = entry.relationships?["catalog"]?.data.first
        let catalogID = catalog?.id ?? entry.attributes?.playParams?.catalogId
            ?? (entry.id.allSatisfy(\.isNumber) && !entry.id.isEmpty ? entry.id : nil)
        let candidate = if let catalog, preferCatalog {
            Resource(id: entry.id, attributes: catalog.attributes ?? entry.attributes, relationships: nil)
        } else {
            entry
        }
        let unsupported = kind == .track && (
            entry.type?.contains("music-videos") == true || entry.attributes?.playParams?.kind == "music-video"
        )
        var media = unsupported ? nil : asCatalog(candidate, kind: kind)?.media
        if let sourceAlbum = entry.attributes?.albumName, media?.album == nil { media?.album = sourceAlbum }
        let label = media?.label ?? entry.attributes?.name ?? entry.id
        return FullSourceItem(sourceID: entry.id, catalogID: catalogID, media: media, label: label,
                              issue: unsupported ? "Music video." : (media == nil ? "Track metadata is unavailable." : nil))
    }

    private func fullPages(
        _ path: String, query: [String: String] = [:],
        checkpoint: ([Resource], Int?) async throws -> Void
    ) async throws -> [Resource] {
        let parameters = query.merging(["limit": "25"]) { current, _ in current }
        let first = try makeURL(path, query: parameters)
        return try await FullPreviewPaging.read(from: first, fetch: { url in
            let requestURL = try FullPreviewPaging.preservingQuery(query, in: url)
            let payload: Data
            do {
                payload = try await request(requestURL)
            } catch ImportProblem.unauthorized {
                try Task.checkCancellation()
                try await Task.sleep(for: .milliseconds(750))
                payload = try await request(url)
            } catch ImportProblem.rateLimited(let interval) {
                let seconds = max(1, interval ?? 30)
                guard seconds <= 30 else { throw ImportProblem.rateLimited(interval) }
                try await Task.sleep(for: .seconds(seconds))
                payload = try await request(requestURL)
            }
            let envelope = try JSONDecoder().decode(Envelope<Resource>.self, from: payload)
            let next: URL?
            if let cursor = envelope.next {
                guard let resolved = URL(string: cursor, relativeTo: url)?.absoluteURL else {
                    throw ImportProblem.incomplete
                }
                next = resolved
            } else {
                next = nil
            }
            return FullPreviewPage(items: envelope.data, next: next, total: envelope.meta?.total)
        }, checkpoint: checkpoint)
    }

    private func playlistFolders() async throws -> [String: String] {
        let root: PlaylistFolderRoot = try await decode(
            "/v1/me/library/playlist-folders", query: ["filter[identity]": "playlistsroot"]
        )
        guard let id = root.meta?.filters?["identity"]?["playlistsroot"]?.first?.id ?? root.data.first?.id else {
            throw ImportProblem.incomplete
        }
        var pending: [(id: String, path: String)] = [(id, "")]
        var visited = Set<String>()
        var folders: [String: String] = [:]
        while let current = pending.popLast() {
            guard visited.insert(current.id).inserted else { throw ImportProblem.incomplete }
            let children = try await fullPages(
                "/v1/me/library/playlist-folders/\(try pathID(current.id))/children", checkpoint: { _, _ in }
            )
            for child in children {
                if child.type == "library-playlist-folders" {
                    let path = [current.path, child.attributes?.name ?? "Unnamed folder"]
                        .filter { !$0.isEmpty }.joined(separator: " / ")
                    pending.append((child.id, path))
                } else if child.type == "library-playlists", !current.path.isEmpty {
                    folders[child.id] = current.path
                }
            }
        }
        return folders
    }
}

extension AppleMusicClient: AppleFavoritesReading {
    public func explicitFavorites(favoriteSongsPlaylistID: String?) async throws -> FavoritesReadout {
        var result = FavoritesReadout()
        var playlistSongs: [Resource] = []
        var playlistIssue: String?
        var playlistFailure: FavoritesSyncIssue?
        do {
            let playlists = try await favoritePages("/v1/me/library/playlists", query: ["extend": "inFavorites"])
            let favoriteLists = playlists.filter { record in
                record.attributes?.isFavoriteSongsPlaylist == true || record.id == favoriteSongsPlaylistID
            }
            result.favoritePlaylists = playlists.count {
                $0.attributes?.inFavorites == true && $0.attributes?.isFavoriteSongsPlaylist != true &&
                $0.id != favoriteSongsPlaylistID
            }
            result.deferred = ["\(result.favoritePlaylists ?? 0) explicit playlist favorites reported. Playlist mapping is deferred."]
            if favoriteLists.count == 1, let list = favoriteLists.first {
                playlistSongs = try await favoritePages("/v1/me/library/playlists/\(try pathID(list.id))/tracks",
                                                        query: ["include": "catalog"])
            } else {
                playlistIssue = "The system Favorite Songs playlist could not be verified."
            }
        } catch {
            try Task.checkCancellation()
            if case ImportProblem.unauthorized = error { throw error }
            let failure = FavoritesSyncIssue(provider: .apple, operation: .favorites, error: error)
            playlistIssue = failure.message
            playlistFailure = failure
            result.deferred = ["Playlist favorite coverage could not be verified."]
            if case ImportProblem.rateLimited(let interval) = error {
                result.retryAt = .now.addingTimeInterval(Double(max(30, interval ?? 60)))
            }
        }

        for kind in [MediaKind.track, .album, .artist] {
            if result.retryAt != nil {
                let known = kind == .track ? playlistSongs.map { favoriteItem($0, kind: .track) } : []
                result.collections[kind] = FavoriteCollection(known, observed: known.count,
                    issue: "Apple Music rate limited the scan. Check again after the wait.",
                    failure: kind == .track ? playlistFailure : nil)
                continue
            }
            let component = kind == .track ? "songs" : kind.plural
            var query = ["extend": "inFavorites", "include": "catalog"]
            if kind == .artist { query["filter[inFavorites]"] = "true" }
            do {
                let records = try await favoritePages("/v1/me/library/\(component)", query: query)
                if kind == .album { result.savedAlbums = records.count }
                let positives = records.filter { $0.attributes?.inFavorites == true }
                let known = (positives + (kind == .track ? playlistSongs : [])).map { favoriteItem($0, kind: kind) }
                let duplicates = Set(records.map(\.id)).count != records.count
                    ? "Apple Music repeated library IDs across pages." : nil
                let issue = [unknownFavorites(in: records, kind: kind), kind == .track ? playlistIssue : nil, duplicates]
                    .compactMap { $0 }.joined(separator: " ")
                result.collections[kind] = FavoriteCollection(known, observed: records.count,
                    issue: issue.isEmpty ? nil : issue, failure: kind == .track ? playlistFailure : nil)
            } catch {
                try Task.checkCancellation()
                if case ImportProblem.unauthorized = error { throw error }
                let known = kind == .track ? playlistSongs.map { favoriteItem($0, kind: kind) } : []
                result.record(error, kind: kind, provider: .apple, known: known)
            }
        }
        return result
    }

    private func favoritePages(_ path: String, query: [String: String]) async throws -> [Resource] {
        do {
            return try await fullPages(path, query: query.merging(["limit": "100"]) { _, size in size }) { _, _ in }
        } catch ImportProblem.response(400), ImportProblem.response(413), ImportProblem.response(504) {
            return try await fullPages(path, query: query) { _, _ in }
        }
    }

    private func favoriteItem(_ resource: Resource, kind: MediaKind) -> FavoriteItem {
        let item = fullItem(resource, kind: kind, preferCatalog: true)
        return FavoriteItem(id: item.sourceID, catalogID: item.catalogID, label: item.label, media: item.media)
    }

    public func favoriteCandidates(for media: Media, storefront: String) async throws -> [CatalogItem] {
        struct SearchResults: Decodable, Sendable {
            let results: [String: Envelope<Resource>]
        }
        let component = media.kind == .track ? "songs" : media.kind.plural
        let country = try pathID(storefront)
        let term = [media.title, media.artist].filter { !$0.isEmpty }.joined(separator: " ")
        let payload: SearchResults = try await decode("/v1/catalog/\(country)/search",
            query: ["types": component, "term": term, "limit": "12"])
        return payload.results[component]?.data.compactMap { asCatalog($0, kind: media.kind) } ?? []
    }
}

extension AppleMusicClient: FavoriteAdditionEndpoint {
    public func favoriteMembership(id: String, kind: MediaKind, favoriteSongsPlaylistID: String?) async throws -> Bool? {
        let component = kind == .track ? "songs" : kind.plural
        let country = try await MusicDataRequest.currentCountryCode.lowercased()
        do {
            let resource: Envelope<Resource> = try await decode(
                "/v1/catalog/\(try pathID(country))/\(component)/\(try pathID(id))",
                query: ["extend": "inFavorites"]
            )
            if let exact = resource.data.first(where: { $0.id == id }), let flag = exact.attributes?.inFavorites {
                return flag
            }
        } catch ImportProblem.response(400), ImportProblem.response(404) {
            // Complete library reads also cover the system Favorite Songs playlist.
        }

        let read = try await explicitFavorites(favoriteSongsPlaylistID: favoriteSongsPlaylistID)
        if let retryAt = read.retryAt {
            throw ImportProblem.rateLimited(max(1, Int(retryAt.timeIntervalSinceNow.rounded(.up))))
        }
        guard let coverage = read.collections[kind], coverage.issue == nil else { return nil }
        return coverage.items[id] != nil
    }

    public func addFavorite(id: String, kind: MediaKind) async throws {
        guard !id.isEmpty, id.utf8.count <= 20, id.utf8.allSatisfy({ (48...57).contains($0) }) else {
            throw ImportProblem.incomplete
        }
        let component = kind == .track ? "songs" : kind.plural
        let url = try makeURL("/v1/me/favorites", query: ["ids[\(component)]": id])
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 25)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "data": [["id": id, "type": component, "attributes": ["rating": 1]] as [String: Any]]
        ])
        do {
            let response = try await MusicDataRequest(urlRequest: request).response()
            guard (200..<300).contains(response.urlResponse.statusCode) else {
                throw responseError(response.urlResponse)
            }
        } catch let error as MusicDataRequest.Error {
            throw responseError(error.originalResponse.urlResponse)
        } catch let error as MusicTokenRequestError {
            throw AppleMusicTokenFailure(cause: error, developer: error == .developerTokenRequestFailed)
        }
    }
}
