import Foundation
import Synchronization

public struct FavoritesSyncIssue: Codable, Hashable, Sendable {
    public enum Operation: String, Codable, Sendable {
        case authorization = "Authorization"
        case favorites = "Read favorites"
        case matching = "Match catalog items"
        case write = "Add favorite"
        case readback = "Verify favorite"
        case local = "Sync state"
    }

    public let provider: Provider?
    public let operation: Operation
    public let message: String

    public var title: String {
        "\(provider?.label ?? "Music Import") · \(operation.rawValue)"
    }

    init(provider: Provider?, operation: Operation, error: any Error) {
        self.provider = provider
        let tokenFailure = error as? AppleMusicTokenFailure
        self.operation = tokenFailure == nil ? operation : .authorization
        let cause = tokenFailure?.cause ?? error
        switch cause {
        case ImportProblem.unauthorized: message = "Reconnect this account in Accounts."
        case ImportProblem.rateLimited: message = "HTTP 429. The service asked sync to wait."
        case ImportProblem.response(let status):
            message = tokenFailure?.errorDescription.map { "\($0) HTTP \(status)." }
                ?? "The service returned HTTP \(status)."
        case ImportProblem.changed: message = "The account or favorite changed during the check."
        case ImportProblem.incomplete: message = "The check returned incomplete data."
        case ImportProblem.pending: message = "The destination hasn’t confirmed this favorite yet."
        case ImportProblem.connection(let code):
            message = code.map { "Network error (\($0))." } ?? "Couldn’t reach the service."
        case let error as URLError: message = "Network error (\(error.code.rawValue))."
        default: message = tokenFailure?.errorDescription ?? "The operation couldn’t complete."
        }
    }
}

public struct FavoritesSyncFailure: Codable, Sendable {
    public enum Retry: Equatable, Sendable {
        case recovered(Date), inProgress, paused, needsConnection, scheduled(Date)
    }

    public let attemptedAt: Date
    public let issues: [FavoritesSyncIssue]
    public internal(set) var recoveredAt: Date?

    public func retry(isChecking: Bool, isPaused: Bool, nextCheck: Date?) -> Retry {
        if let recoveredAt { return .recovered(recoveredAt) }
        if isChecking { return .inProgress }
        if isPaused { return .paused }
        if let nextCheck { return .scheduled(nextCheck) }
        return .needsConnection
    }
}

public final class FavoritesSyncDiagnostics: Sendable {
    private let recorded = Mutex(Set<FavoritesSyncIssue>())

    public init() {}

    public var issues: [FavoritesSyncIssue] {
        recorded.withLock { $0.sorted { ($0.title, $0.message) < ($1.title, $1.message) } }
    }

    public func updatedFailure(
        previous: FavoritesSyncFailure?, attemptedAt: Date, completedAt: Date?
    ) throws -> FavoritesSyncFailure? {
        try Task.checkCancellation()
        let issues = issues
        if !issues.isEmpty {
            return FavoritesSyncFailure(attemptedAt: attemptedAt, issues: issues, recoveredAt: nil)
        }
        guard let completedAt, var previous, previous.recoveredAt == nil else { return nil }
        previous.recoveredAt = completedAt
        return previous
    }

    public func record(_ error: any Error, provider: Provider?, operation: FavoritesSyncIssue.Operation) {
        guard !Task.isCancelled, !(error is CancellationError) else { return }
        insert(FavoritesSyncIssue(provider: provider, operation: operation, error: error))
    }

    public func capture<T: Sendable>(
        _ provider: Provider?, _ operation: FavoritesSyncIssue.Operation, _ work: @Sendable () async throws -> T
    ) async rethrows -> T {
        do {
            return try await work()
        } catch {
            record(error, provider: provider, operation: operation)
            throw error
        }
    }

    func recordCoverage(_ read: FavoritesReadout, provider: Provider) {
        for kind in MediaKind.allCases {
            if let issue = read.collections[kind]?.failure {
                insert(issue)
            } else if read.collections[kind] == nil || read.collections[kind]?.issue != nil {
                record(read.retryAt == nil ? ImportProblem.incomplete : ImportProblem.rateLimited(nil),
                       provider: provider, operation: .favorites)
            }
        }
    }

    private func insert(_ issue: FavoritesSyncIssue) {
        recorded.withLock { _ = $0.insert(issue) }
    }
}

public struct FavoriteItem: Codable, Hashable, Sendable {
    public let id: String
    public let catalogID: String?
    public let label: String
    public let media: Media?

    public init(id: String, catalogID: String?, label: String, media: Media?) {
        self.id = id
        self.catalogID = catalogID
        self.label = label
        self.media = media
    }

    var key: String { catalogID ?? id }
}

public struct FavoriteCollection: Codable, Sendable {
    public let items: [String: FavoriteItem]
    public let observed: Int
    public let issue: String?
    let failure: FavoritesSyncIssue?

    public init(_ favorites: [FavoriteItem], observed: Int, issue: String? = nil) {
        self.init(favorites, observed: observed, issue: issue, failure: nil)
    }

    init(_ favorites: [FavoriteItem], observed: Int, issue: String?, failure: FavoritesSyncIssue?) {
        items = Dictionary(favorites.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        self.observed = observed
        self.issue = issue
        self.failure = failure
    }
}

public struct FavoritesReadout: Codable, Sendable {
    public var collections: [MediaKind: FavoriteCollection] = [:]
    public var savedAlbums: Int?
    public var favoritePlaylists: Int?
    public var deferred: [String] = []
    public var hints: [MediaKind: Int] = [:]
    public var retryAt: Date?
    public var fullReadAt: Date?

    public init() {}

    public var complete: Bool {
        MediaKind.allCases.allSatisfy { kind in
            collections[kind].map { $0.issue == nil } ?? false
        }
    }

    mutating func record(_ error: any Error, kind: MediaKind, provider: Provider, known: [FavoriteItem] = []) {
        let failure = FavoritesSyncIssue(provider: provider, operation: .favorites, error: error)
        collections[kind] = FavoriteCollection(known, observed: known.count, issue: failure.message, failure: failure)
        if case ImportProblem.rateLimited(let interval) = error {
            retryAt = .now.addingTimeInterval(Double(max(30, interval ?? 60)))
        }
    }
}

public protocol AppleFavoritesReading: Sendable {
    func scope() async throws -> AccountScope
    func explicitFavorites(favoriteSongsPlaylistID: String?) async throws -> FavoritesReadout
    func favoriteCandidates(for media: Media, storefront: String) async throws -> [CatalogItem]
}

public protocol QobuzFavoritesReading: Sendable {
    func scope() async throws -> AccountScope
    func candidates(for media: Media) async throws -> [CatalogItem]
    func explicitFavorites(previous: FavoritesReadout?) async throws -> FavoritesReadout
}

public enum FavoriteChangeStatus: String, Codable, Sendable, CaseIterable {
    case proposed = "Proposed addition"
    case present = "Already present"
    case review = "Needs review"
    case removal = "Removed at source"
    case conflict = "Conflicting changes"
    case savedOnly = "Saved-album import"
}

public struct FavoriteChange: Identifiable, Codable, Sendable {
    public let source: Provider
    public let kind: MediaKind
    public let item: FavoriteItem
    public let beforeBaseline: Bool
    public let removed: Bool
    public var observedAt: Date? = nil
    public var target: FavoriteItem?
    public var status: FavoriteChangeStatus
    public var reason: String

    public var id: String { "\(source.rawValue):\(kind.rawValue):\(item.key)" }
    public var destination: Provider { source == .apple ? .qobuz : .apple }
}

struct FavoriteMapping: Codable, Hashable, Sendable {
    let kind: MediaKind
    let apple: FavoriteItem
    let qobuz: FavoriteItem
    let evidence: String
}

public struct FavoritesSyncPreview: Codable, Sendable {
    public let apple: AccountScope
    public let qobuz: AccountScope
    public var checkedAt: Date?
    public var lastSuccessfulAt: Date?
    public var appleRead = FavoritesReadout()
    public var qobuzRead = FavoritesReadout()
    public var changes: [FavoriteChange] = []
    public var retryAt: Date? { [appleRead.retryAt, qobuzRead.retryAt, matchRetryAt].compactMap { $0 }.max() }
    var matchRetryAt: Date?
    var appleBaseline: [MediaKind: FavoriteCollection] = [:]
    var qobuzBaseline: [MediaKind: FavoriteCollection] = [:]
    var mappings: Set<FavoriteMapping> = []
    var savedAlbumImports: Set<String> = []

    public init(apple: AccountScope, qobuz: AccountScope) {
        self.apple = apple
        self.qobuz = qobuz
    }

    public mutating func recoverMappings(from preview: FullImportPreview) {
        guard preview.apple == apple, preview.qobuz == qobuz, preview.matched, preview.verifiedDestination else { return }
        var explicit = Set<String>()
        var saved = Set<String>()
        for group in preview.inventory.groups {
            for row in preview.rows(in: group) {
                guard let match = row.selected else { continue }
                if group.kind == .savedAlbums && row.status == .proposed { saved.insert(match.id) }
                if group.kind == .favoriteAlbums { explicit.insert(match.id) }
                let identity = FavoriteItem(id: row.item.sourceID, catalogID: row.item.catalogID,
                                            label: row.item.label, media: row.item.media)
                let qobuzItem = FavoriteItem(id: match.id, catalogID: match.id, label: match.media.label, media: match.media)
                let evidence = preview.releaseEvidence?[row.id] ?? "Verified match from the initial import preview."
                mappings.insert(FavoriteMapping(kind: match.media.kind, apple: identity, qobuz: qobuzItem, evidence: evidence))
            }
        }
        savedAlbumImports.formUnion(saved.subtracting(explicit))
    }

    public mutating func observe(apple newApple: FavoritesReadout, qobuz newQobuz: FavoritesReadout, at date: Date) {
        checkedAt = date
        if newApple.complete && newQobuz.complete { lastSuccessfulAt = date }
        appleRead = newApple
        qobuzRead = newQobuz
        var rows = Dictionary(changes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let events = updates(source: .apple, current: newApple, previous: appleBaseline, at: date) +
                     updates(source: .qobuz, current: newQobuz, previous: qobuzBaseline, at: date)
        for event in events {
            rows[event.id] = event
            if event.source == .qobuz && event.kind == .album && event.removed {
                savedAlbumImports.remove(event.item.key)
            }
        }
        rows = rows.filter { _, row in
            let current = row.source == .apple ? newApple : newQobuz
            guard !row.removed, let collection = current.collections[row.kind], collection.issue == nil else { return true }
            return collection.items[row.item.key] != nil
        }
        classifyAll(rows)
        appleBaseline.merge(newApple.collections.filter { $0.value.issue == nil }) { _, new in new }
        qobuzBaseline.merge(newQobuz.collections.filter { $0.value.issue == nil }) { _, new in new }
    }

    private func updates(
        source: Provider, current: FavoritesReadout, previous: [MediaKind: FavoriteCollection], at date: Date
    ) -> [FavoriteChange] {
        MediaKind.allCases.flatMap { kind -> [FavoriteChange] in
            guard let collection = current.collections[kind] else { return [] }
            let old = previous[kind]
            // Known positives are visible in a partial first snapshot. Only complete reads yield later changes.
            guard old == nil || collection.issue == nil else { return [] }
            let prior = Set(old?.items.keys.map { $0 } ?? [])
            let now = Set(collection.items.keys)
            func row(_ item: FavoriteItem, removed: Bool) -> FavoriteChange {
                FavoriteChange(source: source, kind: kind, item: item, beforeBaseline: old == nil, removed: removed,
                               observedAt: old == nil ? nil : date, status: .review, reason: "")
            }
            return now.subtracting(prior).compactMap { collection.items[$0].map { row($0, removed: false) } } +
                   prior.subtracting(now).compactMap { old?.items[$0].map { row($0, removed: true) } }
        }
    }

    private mutating func classifyAll(_ rows: [String: FavoriteChange]) {
        var index: [String: [FavoriteMapping]] = [:]
        for pair in mappings {
            let applePrefix = "apple:\(pair.kind.rawValue):"
            index[applePrefix + pair.apple.key, default: []].append(pair)
            if pair.apple.id != pair.apple.key {
                index[applePrefix + pair.apple.id, default: []].append(pair)
            }
            index["qobuz:\(pair.kind.rawValue):\(pair.qobuz.key)", default: []].append(pair)
        }
        changes = rows.values.map { row in
            let key = "\(row.source.rawValue):\(row.kind.rawValue):\(row.item.id)"
            let pairs = index[row.id, default: []] + (key == row.id ? [] : index[key, default: []])
            return classify(row, linked: pairs, rows: rows)
        }.sorted { $0.id < $1.id }
    }

    private func classify(
        _ input: FavoriteChange, linked: [FavoriteMapping], rows: [String: FavoriteChange]
    ) -> FavoriteChange {
        var row = input
        func result(_ status: FavoriteChangeStatus, _ reason: String) -> FavoriteChange {
            row.status = status
            row.reason = reason
            return row
        }
        let source = row.source == .apple ? appleRead : qobuzRead
        let destination = row.source == .apple ? qobuzRead : appleRead
        let kind = row.kind
        let key = row.item.key
        let matches = Dictionary(
            linked.map { mapping in
                let item = row.source == .apple ? mapping.qobuz : mapping.apple
                return (item.key, (item, mapping.evidence))
            }, uniquingKeysWith: { first, second in
                func priority(_ choice: (FavoriteItem, String)) -> (Int, Int, String, String, String) {
                    (choice.0.catalogID == nil ? 1 : 0, choice.1.hasPrefix("Same ISRC") ? 0 : 1,
                     choice.1, choice.0.label, choice.0.id)
                }
                return priority(first) <= priority(second) ? first : second
            }
        )
        let present = destination.collections[kind]?.items ?? [:]
        let strong = matches.isEmpty ? row.item.media.map { media in
            present.values.filter { item in
                guard let target = item.media else { return false }
                switch kind {
                case .track: guard media.isrc != nil, media.isrc == target.isrc else { return false }
                case .album: break
                case .artist: return false
                }
                return Self.sameRecordingOrRelease(media, target)
            }
        } ?? [] : []
        let match = matches.count == 1 ? matches.values.first
            : matches.isEmpty && strong.count == 1 ? strong.first.map { ($0, "Matching catalog metadata and recording or release code.") }
            : nil
        row.target = match?.0
        if row.removed { return result(.removal, "Observed on the source. Review the removal here.") }
        if row.source == .qobuz, kind == .album, savedAlbumImports.contains(key) {
            return result(.savedOnly, "Earlier saved-album import. The existing Qobuz favorite does not establish a new preference.")
        }
        if let match, let favorite = present[match.0.key] ??
            present.values.filter({ $0.id == match.0.id }).min(by: { $0.key < $1.key }) {
            row.target = favorite
            return result(.present, match.1)
        }
        if let match, rows["\(row.destination.rawValue):\(kind.rawValue):\(match.0.key)"]?.removed == true {
            return result(.conflict, "The corresponding favorite was removed on the other service. Review both changes.")
        }
        guard let sourceCollection = source.collections[kind], sourceCollection.issue == nil,
              let targetCollection = destination.collections[kind],
              targetCollection.issue == nil else {
            return result(.review, "Favorite coverage is incomplete. Check both accounts before proposing an addition.")
        }
        guard let match, match.0.catalogID != nil else {
            return result(.review, matches.count > 1 || strong.count > 1
                ? "More than one catalog match. Review the identity." : "A verified destination catalog identity is needed.")
        }
        return result(.proposed, match.1)
    }

    public static func scan(
        _ initial: Self, apple: any AppleFavoritesReading, qobuz: any QobuzFavoritesReading,
        favoriteSongsPlaylistID: String?, forceQobuzRead: Bool = false,
        diagnostics: FavoritesSyncDiagnostics = FavoritesSyncDiagnostics()
    ) async throws -> Self {
        func checkScopes() async throws {
            try await diagnostics.capture(.apple, .authorization) {
                guard try await apple.scope() == initial.apple else { throw ImportProblem.changed }
            }
            try await diagnostics.capture(.qobuz, .authorization) {
                guard try await qobuz.scope() == initial.qobuz else { throw ImportProblem.changed }
            }
        }
        try await checkScopes()
        async let appleRead = diagnostics.capture(.apple, .favorites) {
            let read = try await apple.explicitFavorites(favoriteSongsPlaylistID: favoriteSongsPlaylistID)
            diagnostics.recordCoverage(read, provider: .apple)
            return read
        }
        async let qobuzRead = diagnostics.capture(.qobuz, .favorites) {
            let previous = forceQobuzRead || initial.checkedAt == nil ? nil : initial.qobuzRead
            let read = try await qobuz.explicitFavorites(previous: previous)
            diagnostics.recordCoverage(read, provider: .qobuz)
            return read
        }
        let (newApple, newQobuz) = try await (appleRead, qobuzRead)
        var result = initial
        result.observe(apple: newApple, qobuz: newQobuz, at: .now)
        // The baseline can contain hundreds of historical differences. Resolve newly observed edits first.
        result.matchRetryAt = nil
        for row in result.changes where row.status == .review && !row.beforeBaseline && row.target == nil {
            if result.retryAt.map({ $0 > .now }) == true { break }
            let source = row.source == .apple ? newApple : newQobuz
            let target = row.source == .apple ? newQobuz : newApple
            guard source.collections[row.kind]?.issue == nil, target.collections[row.kind]?.issue == nil,
                  let media = row.item.media else { continue }
            do {
                let found = try await diagnostics.capture(row.destination, .matching) {
                    switch row.source {
                    case .apple: try await qobuz.candidates(for: media)
                    case .qobuz: try await apple.favoriteCandidates(for: media, storefront: initial.apple.storefront)
                    }
                }
                let strong = found.filter { candidate in
                    if row.kind == .artist {
                        return Self.artistName(media.title) == Self.artistName(candidate.media.title)
                    }
                    return Self.sameRecordingOrRelease(media, candidate.media)
                }
                guard strong.count == 1, let match = strong.first else { continue }
                if row.kind == .artist && !result.hasArtistEvidence(name: media.title, candidate: match.media.title) {
                    continue
                }
                let item = FavoriteItem(id: match.id, catalogID: match.id, label: match.media.label, media: match.media)
                result.mappings.insert(FavoriteMapping(kind: row.kind,
                    apple: row.source == .apple ? row.item : item, qobuz: row.source == .qobuz ? row.item : item,
                    evidence: row.kind == .artist ? "Exact name corroborated by a matched album with the same release barcode."
                        : "Verified destination catalog match using recording or release code."))
            } catch {
                try Task.checkCancellation()
                if case ImportProblem.rateLimited(let seconds) = error {
                    result.matchRetryAt = .now.addingTimeInterval(Double(max(seconds ?? 60, 30)))
                    break
                }
                if case ImportProblem.unauthorized = error { throw error }
            }
        }
        let rows = Dictionary(uniqueKeysWithValues: result.changes.map { ($0.id, $0) })
        result.classifyAll(rows)
        try await checkScopes()
        return result
    }

    private static func sameRecordingOrRelease(_ source: Media, _ target: Media) -> Bool {
        guard source.kind != .track || (source.album?.isEmpty == false && target.album?.isEmpty == false) else {
            return false
        }
        return ImportPlanner.isStrongMatch(source, target)
    }

    private static func artistName(_ name: String) -> String {
        name.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private func hasArtistEvidence(name: String, candidate: String) -> Bool {
        let knownName = Self.artistName(name)
        guard !knownName.isEmpty, knownName == Self.artistName(candidate) else { return false }
        return mappings.contains { pair in
            guard pair.kind == .album, let source = pair.apple.media, let target = pair.qobuz.media,
                  Self.sameRecordingOrRelease(source, target) else { return false }
            return Self.artistName(source.artist) == knownName && Self.artistName(target.artist) == knownName
        }
    }

    public var csv: String {
        var rows = [["Source", "Destination", "Category", "Observation", "Source item", "Source ID",
                     "Destination item", "Destination ID", "Status", "Evidence"]]
        for (provider, read) in [(Provider.apple, appleRead), (.qobuz, qobuzRead)] {
            for kind in MediaKind.allCases {
                if let collection = read.collections[kind] {
                    rows.append([provider.label, "", kind.rawValue, "Coverage", "", "", "", "",
                                 collection.issue == nil ? "Complete" : "Incomplete",
                                 collection.issue ?? "\(collection.items.count) distinct favorites, \(collection.observed) rows read."])
                }
            }
            for note in read.deferred {
                rows.append([provider.label, "", "", "Coverage", "", "", "", "", "Deferred", note])
            }
            if let count = read.savedAlbums {
                rows.append([provider.label, "", "Saved albums", "Coverage", "", "", "", "", "Separate", "\(count) saved albums."])
            }
        }
        rows += changes.map { row in
            [row.source.label, row.destination.label, row.kind.rawValue,
             row.beforeBaseline ? "At baseline" : "After baseline", row.item.label, row.item.key,
             row.target?.label ?? "", row.target?.key ?? "", row.status.rawValue, row.reason]
        }
        return CSV.encode(rows)
    }
}

public enum FavoritesPreviewSchedule {
    public static let interval: TimeInterval = 30 * 60

    public static func next(lastAttempt: Date?, retryAt: Date?, now: Date) -> Date {
        max(lastAttempt?.addingTimeInterval(interval) ?? now, retryAt ?? now)
    }
}
