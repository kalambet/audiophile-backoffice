import Foundation

public enum FullSourceKind: String, Codable, CaseIterable, Sendable {
    case playlist = "Playlist"
    case savedAlbums = "Saved albums"
    case favoriteSongs = "Favorite songs"
    case favoriteAlbums = "Favorite albums"
    case favoriteArtists = "Favorite artists"

    var mediaKind: MediaKind {
        switch self {
        case .playlist, .favoriteSongs: .track
        case .savedAlbums, .favoriteAlbums: .album
        case .favoriteArtists: .artist
        }
    }
}

public struct FullSourceItem: Codable, Hashable, Sendable {
    public let sourceID: String
    public let catalogID: String?
    public let media: Media?
    public let label: String
    public let issue: String?

    public init(sourceID: String, catalogID: String? = nil, media: Media?, label: String, issue: String? = nil) {
        self.sourceID = sourceID
        self.catalogID = catalogID
        self.media = media
        self.label = label
        self.issue = issue
    }

    var lookupKey: String {
        guard let media else { return "" }
        let fields = [media.kind.rawValue, catalogID ?? "", media.isrc ?? "", media.upc ?? "",
                      media.title, media.artist, media.album ?? "", media.duration.map(String.init) ?? ""]
        return fields.map { "\($0.utf8.count):\($0)" }.joined()
    }
}

public struct FullSourceGroup: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let kind: FullSourceKind
    public var folder: String? = nil
    public var favorite: Bool? = nil
    public var items: [FullSourceItem] = []
    public var observed = 0
    public var expected: Int? = nil
    public var issue: String? = nil

    public init(id: String, name: String, kind: FullSourceKind) {
        self.id = id
        self.name = name
        self.kind = kind
    }
}

public struct FullInventory: Codable, Equatable, Sendable {
    public var groups: [FullSourceGroup] = []
    public var playlistCount = 0
    public var playlistExpected: Int? = nil
    public var favoriteSongsPlaylistID: String? = nil
    var flaggedFavoriteSongs: [FullSourceItem]? = nil
    public var inventoryIssues: [String] = []
    public var capturing = true

    public init() {}

    public var incomplete: Bool {
        capturing || !inventoryIssues.isEmpty || groups.contains { $0.issue != nil }
    }

    public mutating func reconcileFavoriteSongs(playlistID: String) throws {
        guard !capturing,
              let playlist = groups.first(where: { $0.kind == .playlist && $0.id == playlistID && $0.issue == nil }),
              let index = groups.firstIndex(where: { $0.kind == .favoriteSongs }) else {
            throw ImportProblem.incomplete
        }
        let flagged = flaggedFavoriteSongs ?? groups[index].items
        flaggedFavoriteSongs = flagged
        favoriteSongsPlaylistID = playlistID
        var seen = Set<String>()
        groups[index].items = (flagged + playlist.items).filter { item in
            let key = item.catalogID.map { "catalog:\($0)" } ?? "library:\(item.sourceID)"
            return seen.insert(key).inserted
        }
        let unresolved = "The system Favorite Songs playlist could not be verified in full."
        let issue = groups[index].issue?.replacingOccurrences(of: unresolved, with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        groups[index].issue = issue.isEmpty ? nil : issue
    }
}

public enum FullPreviewStatus: String, CaseIterable, Codable, Sendable {
    case proposed = "Proposed addition"
    case existing = "Already present"
    case review = "Needs review"
    case unavailable = "No match found"
    case unsupported = "Unsupported"
    case deferred = "Read deferred"
}

public struct FullPreviewRow: Identifiable, Sendable {
    public let id: String
    public let position: Int
    public let item: FullSourceItem
    public let candidates: [CatalogItem]
    public let selected: CatalogItem?
    public let status: FullPreviewStatus
    public let reason: String
}

public struct FullPreviewPage<Value: Sendable>: Sendable {
    public let items: [Value]
    public let next: URL?
    public let total: Int?

    public init(items: [Value], next: URL?, total: Int?) {
        self.items = items
        self.next = next
        self.total = total
    }
}

public enum FullPreviewPaging {
    public static func preservingQuery(_ query: [String: String], in url: URL) throws -> URL {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw ImportProblem.incomplete
        }
        let current = parts.queryItems ?? []
        let names = Set(current.map(\.name))
        let missing: [URLQueryItem] = query.sorted(by: { $0.key < $1.key }).compactMap { key, value in
            names.contains(key) ? nil : URLQueryItem(name: key, value: value)
        }
        guard !missing.isEmpty else { return url }
        var appended = URLComponents()
        appended.queryItems = missing
        parts.percentEncodedQuery = [parts.percentEncodedQuery, appended.percentEncodedQuery]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "&")
        guard let resolved = parts.url else { throw ImportProblem.incomplete }
        return resolved
    }

    public static func read<Value: Sendable>(
        from first: URL,
        fetch: (URL) async throws -> FullPreviewPage<Value>,
        checkpoint: ([Value], Int?) async throws -> Void
    ) async throws -> [Value] {
        var cursor: URL? = first
        var visited = Set<URL>()
        var items: [Value] = []
        var expected: Int?
        while let url = cursor {
            try Task.checkCancellation()
            guard visited.insert(url).inserted else { throw ImportProblem.incomplete }
            let page = try await fetch(url)
            if let total = page.total {
                guard total >= 0, expected == nil || expected == total else { throw ImportProblem.incomplete }
                expected = total
            }
            items.append(contentsOf: page.items)
            try await checkpoint(items, expected)
            guard (expected ?? items.count) >= items.count,
                  page.next == nil || !page.items.isEmpty else { throw ImportProblem.incomplete }
            cursor = page.next
        }
        guard expected == nil || items.count == expected else { throw ImportProblem.incomplete }
        return items
    }
}

struct FullQobuzInventory: Codable, Equatable, Sendable {
    var favorites: [MediaKind: Set<String>] = [:]
    var playlists: [RemotePlaylist]? = nil
    var tracks: [String: [String]] = [:]
    var issues: [String] = []
}

public struct PlaylistISRCReport: Codable, Sendable {
    public let playlistEntries: Int
    public let catalogLinks: Int
    public let entriesWithISRC: Int
    public let matchedBefore: Int
    public let matchedAfter: Int
    public let failedAppleRequests: Int

    public var summary: String {
        "Playlist ISRCs: \(entriesWithISRC) of \(playlistEntries) entries. Verified matches: \(matchedBefore) before and \(matchedAfter) after."
    }
}

public struct PlaylistReleaseReview: Codable, Sendable {
    public let reviewedEntries: Int
    public let uniqueTrackQueries: Int
    public let verifiedByBarcode: Int
    public let verifiedByMetadata: Int
    public let stillUnresolved: Int

    public var summary: String {
        "Reviewed \(reviewedEntries) same-ISRC occurrences. Verified \(verifiedByBarcode) by release barcode and \(verifiedByMetadata) by matching release metadata. \(stillUnresolved) still need review."
    }
}

public struct PlaylistReleaseQuery: Sendable {
    public let rowID: String
    public let item: FullSourceItem
    public let candidates: [CatalogItem]
}

public struct FullImportPreview: Codable, Sendable {
    public let apple: AccountScope
    public let qobuz: AccountScope
    public var inventory: FullInventory
    var catalog: [String: [CatalogItem]] = [:]
    var failures: [String: String] = [:]
    var choices: [String: String] = [:]
    var destination = FullQobuzInventory()
    public var destinationVerification: String? = nil
    public var verifiedDestination = false
    public var matched = false
    public var retryAfter: Date? = nil
    public var playlistISRCReport: PlaylistISRCReport? = nil
    public var playlistReleaseReview: PlaylistReleaseReview? = nil
    var releaseEvidence: [String: String]? = nil

    public init(apple: AccountScope, qobuz: AccountScope, inventory: FullInventory = FullInventory()) {
        self.apple = apple
        self.qobuz = qobuz
        self.inventory = inventory
    }

    public var issues: [String] { inventory.inventoryIssues + destination.issues }
    public var lookupCount: Int { catalog.count }
    public var playlistMatches: Int {
        inventory.groups.filter { $0.kind == .playlist }
            .reduce(0) { count, group in count + rows(in: group).count(where: { $0.selected != nil }) }
    }
    public var distinctLookupCount: Int {
        Set(inventory.groups.flatMap(\.items).filter { $0.media != nil }.map(\.lookupKey)).count
    }

    public func rows(in group: FullSourceGroup) -> [FullPreviewRow] {
        let preliminary = group.items.enumerated().map { index, item -> FullPreviewRow in
            let id = "\(group.id)#\(index + 1)"
            func row(_ status: FullPreviewStatus, _ reason: String, _ candidates: [CatalogItem] = [],
                     _ selected: CatalogItem? = nil) -> FullPreviewRow {
                FullPreviewRow(id: id, position: index + 1, item: item, candidates: candidates,
                               selected: selected, status: status, reason: reason)
            }
            guard let media = item.media else { return row(.unsupported, item.issue ?? "Source metadata is unavailable.") }
            let key = item.lookupKey
            guard let candidates = catalog[key] else {
                return row(.deferred, failures[key] ?? "The catalog lookup is pending.")
            }
            let strong = candidates.filter { ImportPlanner.isStrongMatch(media, $0.media) }
            let choice = choices[id].flatMap { chosen in candidates.first { $0.id == chosen } }
            guard let match = choice ?? (strong.count == 1 ? strong.first : nil) else {
                return row(candidates.isEmpty ? .unavailable : .review,
                           candidates.isEmpty ? "The catalog search returned no candidates."
                               : "Verify the recording or release.", candidates)
            }
            if group.kind == .playlist {
                guard destination.playlists != nil else {
                    return row(.deferred, "Qobuz playlists could not be verified.", candidates, match)
                }
                return row(.proposed, "Private playlist entry.", candidates, match)
            }
            guard let saved = destination.favorites[media.kind] else {
                return row(.deferred, "Qobuz favorites could not be verified for this category.", candidates, match)
            }
            return saved.contains(match.id)
                ? row(.existing, "Already a Qobuz favorite.", candidates, match)
                : row(.proposed, "Qobuz favorite.", candidates, match)
        }
        guard group.kind == .playlist else { return preliminary }
        let outcome = playlistOutcome(for: group, rows: preliminary)
        return preliminary.map { row in
            guard row.status == .proposed else { return row }
            return FullPreviewRow(id: row.id, position: row.position, item: row.item, candidates: row.candidates,
                                  selected: row.selected, status: outcome.status, reason: outcome.reason)
        }
    }

    private func playlistOutcome(
        for group: FullSourceGroup, rows: [FullPreviewRow]
    ) -> (status: FullPreviewStatus, reason: String) {
        guard let playlists = destination.playlists else { return (.deferred, "Qobuz playlists could not be verified.") }
        guard group.issue == nil else { return (.deferred, "The Apple Music playlist read is incomplete.") }
        let named = playlists.filter { Self.playlistName($0.name) == Self.playlistName(group.name) }
        guard !named.isEmpty else { return (.proposed, "Private playlist entry.") }
        guard named.allSatisfy({ destination.tracks[$0.id] != nil }) else {
            return (.deferred, "An existing playlist with this title could not be read.")
        }
        let ids = rows.compactMap { $0.selected?.id }
        if ids.count == rows.count, named.contains(where: { destination.tracks[$0.id] == ids }) {
            return (.existing, "An owned playlist has the exact ordered tracks.")
        }
        return (.review, "An owned playlist has the same title. Review before importing.")
    }

    public func playlistStatus(for group: FullSourceGroup) -> (status: FullPreviewStatus, reason: String) {
        let groupRows = rows(in: group)
        let outcome = playlistOutcome(for: group, rows: groupRows)
        if outcome.status == .proposed, !groupRows.isEmpty,
           groupRows.allSatisfy({ $0.status != .proposed }) {
            return (.review, "Review the tracks before proposing this playlist.")
        }
        return outcome
    }

    public mutating func select(_ candidateID: String, rowID: String?) {
        guard let rowID else { return }
        releaseEvidence?.removeValue(forKey: rowID)
        if candidateID.isEmpty { choices.removeValue(forKey: rowID) }
        else { choices[rowID] = candidateID }
    }

    public mutating func keepChoices(in groupIDs: Set<String>) {
        choices = choices.filter { key, _ in
            guard let separator = key.lastIndex(of: "#") else { return false }
            return groupIDs.contains(String(key[..<separator]))
        }
        releaseEvidence = releaseEvidence?.filter { choices[$0.key] != nil }
    }

    public var counts: [FullPreviewStatus: Int] {
        var result: [FullPreviewStatus: Int] = [:]
        for group in inventory.groups {
            for row in rows(in: group) { result[row.status, default: 0] += 1 }
        }
        return result
    }

    public var proposedFavorites: Int { favoriteReasons.count }

    private var favoriteReasons: [String: Set<String>] {
        var reasons: [String: Set<String>] = [:]
        for group in inventory.groups where group.kind != .playlist {
            for row in rows(in: group) where row.status == .proposed {
                if let match = row.selected {
                    reasons["\(match.media.kind.rawValue):\(match.id)", default: []].insert(group.kind.rawValue)
                }
            }
        }
        return reasons
    }

    public var csv: String {
        var cells = [["Category", "Collection", "Folder", "Position", "Apple Music item", "Qobuz item",
                      "Qobuz ID", "Status", "Reason", "Source ID", "Observed", "Expected", "Favorites",
                      "Qobuz release", "Qobuz duration (seconds)", "Apple Music catalog ID", "Apple Music ISRC",
                      "Release verification"]]
        for issue in issues + [destinationVerification, playlistISRCReport?.summary, playlistReleaseReview?.summary].compactMap({ $0 }) {
            cells.append(["Run", "", "", "", "", "", "", "Coverage", issue, "", "", "", "", "", "", "", "", ""])
        }
        let reasons = favoriteReasons
        for group in inventory.groups {
            let groupRows = rows(in: group)
            let playlist = group.kind == .playlist
            let summary = playlist ? playlistStatus(for: group) : nil
            cells.append([
                group.kind.rawValue, group.name, group.folder ?? "", "", "", "", "",
                summary?.status.rawValue ?? (group.issue == nil ? "Coverage" : "Incomplete"),
                group.issue ?? summary?.reason ?? "", group.id, String(group.observed), group.expected.map(String.init) ?? "",
                playlist ? (group.favorite.map { $0 ? "Yes" : "No" } ?? "Unknown") : "", "", "", "", "", ""
            ])
            for row in groupRows {
                let match = row.selected
                let favorite = match.flatMap { reasons["\($0.media.kind.rawValue):\($0.id)"] }
                let reason = !playlist && row.status == .proposed && favorite != nil
                    ? "Qobuz favorite from " + (favorite ?? []).sorted().joined(separator: ", ") + "."
                    : row.reason
                cells.append([
                    group.kind.rawValue, group.name, group.folder ?? "", playlist ? String(row.position) : "",
                    row.item.label, match?.media.label ?? "", match?.id ?? "", row.status.rawValue, reason,
                    row.item.sourceID, "", "", "", match?.media.album ?? "", match?.media.duration.map(String.init) ?? "",
                    row.item.catalogID ?? "", row.item.media?.isrc ?? "", releaseEvidence?[row.id] ?? ""
                ])
            }
        }
        return CSV.encode(cells)
    }

    public var unresolvedReleaseQueries: [PlaylistReleaseQuery] {
        inventory.groups.filter { $0.kind == .playlist }.flatMap { group in
            rows(in: group).compactMap { row in
                guard row.selected == nil, let code = row.item.media?.isrc?.uppercased(), !code.isEmpty else { return nil }
                var ids = Set<String>()
                let same = row.candidates.filter { $0.media.isrc?.uppercased() == code && ids.insert($0.id).inserted }
                return same.isEmpty ? nil : PlaylistReleaseQuery(rowID: row.id, item: row.item, candidates: same)
            }
        }
    }

    public mutating func resolvePlaylistReleases(
        appleBarcodes: [String: String], qobuzBarcodes: [String: String]
    ) {
        let queries = unresolvedReleaseQueries
        var verifiedByBarcode = 0
        var verifiedByMetadata = 0
        var evidence = releaseEvidence ?? [:]
        for query in queries {
            guard let source = query.item.media else { continue }
            let barcode = ImportPlanner.releaseBarcode(query.item.catalogID.flatMap { appleBarcodes[$0] })
            let byBarcode = query.candidates.filter { candidate in
                guard let barcode else { return false }
                return ImportPlanner.releaseBarcode(qobuzBarcodes[candidate.id]) == barcode &&
                    Self.compatibleDuration(source, candidate.media, requireBoth: false)
            }
            if byBarcode.count == 1, let match = byBarcode.first, let barcode {
                choices[query.rowID] = match.id
                evidence[query.rowID] = "Same ISRC and release barcode (\(barcode))."
                verifiedByBarcode += 1
            } else if byBarcode.isEmpty {
                let byMetadata = query.candidates.filter { candidate in
                    if let barcode, let candidateBarcode = ImportPlanner.releaseBarcode(qobuzBarcodes[candidate.id]),
                       barcode != candidateBarcode { return false }
                    return Self.sameReleaseMetadata(source, candidate.media)
                }
                if byMetadata.count == 1, let match = byMetadata.first {
                    choices[query.rowID] = match.id
                    evidence[query.rowID] = "Same ISRC, release title, track title, credits, and duration."
                    verifiedByMetadata += 1
                }
            }
        }
        releaseEvidence = evidence
        playlistReleaseReview = PlaylistReleaseReview(
            reviewedEntries: queries.count, uniqueTrackQueries: Set(queries.map { $0.item.lookupKey }).count,
            verifiedByBarcode: verifiedByBarcode, verifiedByMetadata: verifiedByMetadata,
            stillUnresolved: queries.count - verifiedByBarcode - verifiedByMetadata
        )
    }

    private static func compatibleDuration(_ source: Media, _ target: Media, requireBoth: Bool) -> Bool {
        guard let a = source.duration, let b = target.duration else { return !requireBoth }
        return abs(Double(a) - Double(b)) <= 3
    }

    private static func sameReleaseMetadata(_ source: Media, _ target: Media) -> Bool {
        func normalized(_ value: String?) -> String {
            let folded = (value ?? "").folding(options: [.diacriticInsensitive, .caseInsensitive],
                                                locale: Locale(identifier: "en_US_POSIX"))
            return folded.split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
        }
        let album = normalized(source.album)
        let artist = normalized(source.artist)
        let title = normalized(source.title)
        return !album.isEmpty && !artist.isEmpty && !title.isEmpty &&
            album == normalized(target.album) && artist == normalized(target.artist) && title == normalized(target.title) &&
            compatibleDuration(source, target, requireBoth: true)
    }

    public mutating func addPlaylistISRCs(_ metadata: ApplePlaylistISRCs) {
        let before = playlistISRCReport?.matchedBefore ?? playlistMatches
        let originalCatalog = catalog
        let originalFailures = failures
        var catalogLinks = 0
        var entriesWithISRC = 0
        var playlistEntries = 0
        for index in inventory.groups.indices where inventory.groups[index].kind == .playlist {
            for position in inventory.groups[index].items.indices {
                let old = inventory.groups[index].items[position]
                playlistEntries += 1
                guard var media = old.media,
                      let catalogID = old.catalogID ?? metadata.libraryToCatalog[old.sourceID] else { continue }
                catalogLinks += 1
                media.isrc = metadata.codes[catalogID] ?? media.isrc
                if media.isrc != nil { entriesWithISRC += 1 }
                let enriched = FullSourceItem(
                    sourceID: old.sourceID, catalogID: catalogID, media: media, label: old.label, issue: old.issue
                )
                // Qobuz was searched by title and artist, which enrichment does not change.
                if let candidates = originalCatalog[old.lookupKey] { catalog[enriched.lookupKey] = candidates }
                if let failure = originalFailures[old.lookupKey] { failures[enriched.lookupKey] = failure }
                inventory.groups[index].items[position] = enriched
            }
        }
        let activeKeys = Set(inventory.groups.flatMap(\.items).filter { $0.media != nil }.map(\.lookupKey))
        catalog = catalog.filter { activeKeys.contains($0.key) }
        failures = failures.filter { activeKeys.contains($0.key) }
        playlistISRCReport = PlaylistISRCReport(
            playlistEntries: playlistEntries, catalogLinks: catalogLinks, entriesWithISRC: entriesWithISRC,
            matchedBefore: before, matchedAfter: playlistMatches, failedAppleRequests: metadata.failedRequests
        )
    }

    static func playlistName(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).folding(
            options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX")
        )
    }

    public static func scan(
        _ initial: Self,
        destination reader: any QobuzPreviewReading,
        concurrentReads: Int = 4,
        checkpoint: @Sendable (Self) async throws -> Void
    ) async throws -> Self {
        var result = initial
        guard !result.inventory.capturing, try await reader.scope() == result.qobuz else { throw ImportProblem.changed }
        result.destination = try await readDestination(reader, groups: result.inventory.groups)
        result.matched = false
        result.verifiedDestination = false
        result.destinationVerification = nil
        try await checkpoint(result)

        var attempted = Set<String>()
        var jobs: [(key: String, media: Media)] = []
        for group in result.inventory.groups {
            for item in group.items {
                guard let media = item.media else { continue }
                let key = item.lookupKey
                guard result.catalog[key] == nil, attempted.insert(key).inserted else { continue }
                jobs.append((key, media))
            }
        }
        let width = min(max(concurrentReads, 1), 4)
        var publishedCount = 0
        for start in stride(from: 0, to: jobs.count, by: width) {
            try Task.checkCancellation()
            if let retryAfter = result.retryAfter, retryAfter > .now {
                let delay = retryAfter.timeIntervalSinceNow
                guard delay <= 30 else {
                    try await checkpoint(result)
                    return result
                }
                try await Task.sleep(for: .seconds(delay))
            }
            result.retryAfter = nil
            let batch = jobs[start..<min(start + width, jobs.count)]
            let reads = await withTaskGroup(of: (String, Result<[CatalogItem], Error>).self) { tasks in
                for (key, media) in batch {
                    tasks.addTask {
                        do { return (key, .success(try await reader.candidates(for: media))) }
                        catch { return (key, .failure(error)) }
                    }
                }
                return await tasks.reduce(into: []) { $0.append($1) }
            }
            var authorizationFailed = false
            for (key, response) in reads {
                switch response {
                case .success(let candidates):
                    result.catalog[key] = candidates
                    result.failures.removeValue(forKey: key)
                case .failure(ImportProblem.rateLimited(let seconds)):
                    let retry = Date.now.addingTimeInterval(Double(max(1, seconds ?? 30)))
                    result.retryAfter = max(result.retryAfter ?? .distantPast, retry)
                    result.failures[key] = "Qobuz rate-limited this read. Resume after the retry time."
                case .failure(ImportProblem.unauthorized):
                    authorizationFailed = true
                case .failure(let error):
                    result.failures[key] = error.localizedDescription
                }
            }
            publishedCount += reads.count
            if publishedCount >= 48 || result.retryAfter != nil || authorizationFailed || Task.isCancelled {
                try await checkpoint(result)
                publishedCount = 0
            }
            try Task.checkCancellation()
            if authorizationFailed { throw ImportProblem.unauthorized }
            if result.retryAfter != nil { return result }
        }
        result.matched = true
        try await checkpoint(result)
        guard try await reader.scope() == result.qobuz else { throw ImportProblem.changed }
        let after = try await readDestination(reader, groups: result.inventory.groups)
        result.verifiedDestination = after.issues.isEmpty && result.destination.issues.isEmpty && after == result.destination
        result.destinationVerification = result.verifiedDestination
            ? "Qobuz playlist and favorites reads agreed before and after the preview."
            : "Qobuz verification was incomplete or the destination changed during the preview."
        if after != result.destination { result.destination = after }
        try await checkpoint(result)
        return result
    }

    private static func readDestination(
        _ reader: any QobuzPreviewReading, groups: [FullSourceGroup]
    ) async throws -> FullQobuzInventory {
        var result = FullQobuzInventory()
        for kind in MediaKind.allCases {
            do {
                result.favorites[kind] = try await reader.savedIDs(kind: kind)
            } catch {
                try Task.checkCancellation()
                result.issues.append("Qobuz \(kind.plural) favorites: \(error.localizedDescription)")
            }
        }
        do {
            result.playlists = try await reader.playlists().sorted { $0.id < $1.id }
        } catch {
            try Task.checkCancellation()
            result.issues.append("Qobuz owned playlists: \(error.localizedDescription)")
        }
        let names = Set(groups.filter { $0.kind == .playlist }.map { playlistName($0.name) })
        for playlist in result.playlists ?? [] where names.contains(playlistName(playlist.name)) {
            do {
                result.tracks[playlist.id] = try await reader.playlistTracks(id: playlist.id)
            } catch {
                try Task.checkCancellation()
                result.issues.append("Qobuz playlist \(playlist.name): \(error.localizedDescription)")
            }
        }
        return result
    }
}
