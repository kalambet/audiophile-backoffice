import Foundation

/// Write capabilities are passed only to the additions runner. The preview uses its read protocols.
public protocol FavoriteAdditionEndpoint: Sendable {
    func scope() async throws -> AccountScope
    func favoriteMembership(id: String, kind: MediaKind, favoriteSongsPlaylistID: String?) async throws -> Bool?
    func addFavorite(id: String, kind: MediaKind) async throws
}

public struct FavoriteAccountPair: Codable, Hashable, Sendable {
    public let apple: AccountScope
    public let qobuz: AccountScope

    public init(apple: AccountScope, qobuz: AccountScope) {
        self.apple = apple
        self.qobuz = qobuz
    }

    var storageID: String {
        let fields = [apple.account, apple.storefront, apple.connection, qobuz.account, qobuz.storefront, qobuz.connection]
        return fingerprint(Data(fields.map { "\($0.utf8.count):\($0)" }.joined().utf8))
    }
}

public struct FavoriteAdditionLane: Codable, Hashable, Sendable {
    public let source: Provider
    public let kind: MediaKind
}

public struct FavoriteAddition: Codable, Hashable, Identifiable, Sendable {
    public let lane: FavoriteAdditionLane
    public let sourceID: String
    public let targetID: String
    public let sourceLabel: String
    public let targetLabel: String
    public let evidence: String
    public let beforeBaseline: Bool

    public var source: Provider { lane.source }
    public var destination: Provider { source == .apple ? .qobuz : .apple }
    public var id: String { "\(source.rawValue):\(lane.kind.rawValue):\(sourceID):\(targetID)" }

    init?(row: FavoriteChange) {
        guard !row.removed, let target = row.target, let sourceID = row.item.catalogID,
              let targetID = target.catalogID, !sourceID.isEmpty, !targetID.isEmpty else { return nil }
        lane = FavoriteAdditionLane(source: row.source, kind: row.kind)
        self.sourceID = sourceID
        self.targetID = targetID
        sourceLabel = row.item.label
        targetLabel = target.label
        evidence = row.reason
        beforeBaseline = row.beforeBaseline
    }
}

public struct FavoritesPilotDraft: Identifiable, Sendable {
    public let id = UUID()
    public let pair: FavoriteAccountPair
    public let items: [FavoriteAddition]
}

public enum FavoriteWriteStatus: String, Codable, Sendable {
    case present = "Already present"
    case verified = "Verified"
    case awaitingReadback = "Awaiting readback"
    case review = "Needs review"
}

public struct FavoriteWriteRecord: Identifiable, Codable, Sendable {
    public let addition: FavoriteAddition
    public var status: FavoriteWriteStatus
    public var note: String
    public var accepted: Bool
    public var date: Date
    public var previewConfirmed: Bool?

    public var id: String { addition.id }
}

public struct FavoritesWriteJournal: Codable, Sendable {
    public var records: [FavoriteWriteRecord] = []
    public var retryAt: Date?

    public init() {}

    public var pendingReadbacks: [FavoriteWriteRecord] {
        records.filter { $0.status == .awaitingReadback }
    }

    public var verifiedLanes: Set<FavoriteAdditionLane> {
        Set(records.filter { $0.status == .verified && $0.accepted && $0.previewConfirmed == true }.map(\.addition.lane))
    }

    public func permits(_ addition: FavoriteAddition) -> Bool {
        !records.contains {
            $0.addition.lane == addition.lane &&
            ($0.addition.sourceID == addition.sourceID || $0.addition.targetID == addition.targetID)
        }
    }

    mutating func record(_ item: FavoriteAddition, _ status: FavoriteWriteStatus,
                         note: String, accepted: Bool = false) {
        let result = FavoriteWriteRecord(addition: item, status: status, note: note, accepted: accepted, date: .now)
        if let index = records.firstIndex(where: { $0.id == item.id }) { records[index] = result }
        else { records.append(result) }
    }
}

public enum FavoritesWriteMode: String, Codable, Sendable {
    case previewOnly = "Preview Only"
    case additions = "Sync Verified Additions"
}

public struct FavoritesWritePolicy: Codable, Sendable {
    public let lanes: Set<FavoriteAdditionLane>
    private let pausedLanes: Set<FavoriteAdditionLane>?

    public init(lanes: Set<FavoriteAdditionLane> = []) {
        self.lanes = lanes
        pausedLanes = nil
    }

    private init(pausedLanes: Set<FavoriteAdditionLane>) {
        lanes = []
        self.pausedLanes = pausedLanes
    }

    public var mode: FavoritesWriteMode { lanes.isEmpty ? .previewOnly : .additions }

    public func pausing() -> Self {
        lanes.isEmpty ? self : Self(pausedLanes: lanes)
    }

    public func resuming(journal: FavoritesWriteJournal) throws -> Self {
        let eligible = journal.verifiedLanes
        let requested = pausedLanes ?? (lanes.isEmpty ? eligible : lanes)
        let verified = requested.intersection(eligible)
        guard !verified.isEmpty else {
            throw ImportProblem.message("These accounts have no verified sync directions.")
        }
        return Self(lanes: verified)
    }

    public static func approved(journal: FavoritesWriteJournal) throws -> Self {
        guard journal.verifiedLanes.contains(where: { $0.source == .apple }) else {
            throw ImportProblem.message("Verify the Apple Music → Qobuz pilot before enabling recurring additions.")
        }
        return Self(lanes: journal.verifiedLanes)
    }
}

public extension FavoritesSyncPreview {
    var accountPair: FavoriteAccountPair { FavoriteAccountPair(apple: apple, qobuz: qobuz) }

    func additions(afterBaseline: Bool, lanes: Set<FavoriteAdditionLane>? = nil,
                   journal: FavoritesWriteJournal) -> [FavoriteAddition] {
        let candidates = changes.compactMap { row -> FavoriteAddition? in
            guard row.status == .proposed, !afterBaseline || !row.beforeBaseline,
                  let item = FavoriteAddition(row: row), lanes?.contains(item.lane) ?? true,
                  journal.permits(item) else { return nil }
            return item
        }
        let targets = Dictionary(grouping: candidates) { "\($0.destination.rawValue):\($0.lane.kind.rawValue):\($0.targetID)" }
        return targets.values.compactMap { $0.count == 1 ? $0.first : nil }.sorted { first, second in
            let a = (first.beforeBaseline ? 1 : 0, first.lane.kind == .track ? 0 : 1, first.sourceLabel, first.id)
            let b = (second.beforeBaseline ? 1 : 0, second.lane.kind == .track ? 0 : 1, second.sourceLabel, second.id)
            return a < b
        }
    }

    func pilotDraft(source: Provider, journal: FavoritesWriteJournal) -> FavoritesPilotDraft? {
        let items = additions(afterBaseline: false, journal: journal).filter { $0.source == source }
        guard !items.isEmpty else { return nil }
        return FavoritesPilotDraft(pair: accountPair, items: items)
    }

    fileprivate func supports(_ item: FavoriteAddition) -> Bool {
        changes.contains { row in
            (row.status == .proposed || row.status == .present) && FavoriteAddition(row: row)?.id == item.id
        }
    }
}

public actor FavoritesSyncRunner {
    public static let cycleLimit = 5
    private let store: ImportStore
    private let delays: [Duration]

    public init(store: ImportStore, readbackDelays: [Duration] = [.zero, .seconds(2), .seconds(5)]) {
        self.store = store
        delays = readbackDelays
    }

    public func apply(
        _ draft: FavoritesPilotDraft, selecting ids: Set<String>, current preview: FavoritesSyncPreview,
        apple: any FavoriteAdditionEndpoint, qobuz: any FavoriteAdditionEndpoint, favoriteSongsPlaylistID: String?
    ) async throws -> FavoritesWriteJournal {
        let items = draft.items.filter { ids.contains($0.id) }
        guard draft.pair == preview.accountPair, !ids.isEmpty, ids.count == items.count,
              items.count <= Self.cycleLimit, Set(items.map(\.source)).count == 1 else { throw ImportProblem.changed }
        return try await perform(items, current: preview, apple: apple, qobuz: qobuz,
                                 favoriteSongsPlaylistID: favoriteSongsPlaylistID, automatic: false)
    }

    public func scheduled(
        current preview: FavoritesSyncPreview, apple: any FavoriteAdditionEndpoint,
        qobuz: any FavoriteAdditionEndpoint, favoriteSongsPlaylistID: String?,
        diagnostics: FavoritesSyncDiagnostics = FavoritesSyncDiagnostics()
    ) async throws -> FavoritesWriteJournal {
        let pair = preview.accountPair
        let policy = try store.favoritesWritePolicy(pair)
        guard policy.mode == .additions else {
            return try await reconcile(current: preview, apple: apple, qobuz: qobuz,
                                       favoriteSongsPlaylistID: favoriteSongsPlaylistID, diagnostics: diagnostics)
        }
        let journal = try store.favoritesWriteJournal(pair)
        let items = preview.additions(afterBaseline: true, lanes: policy.lanes.intersection(journal.verifiedLanes), journal: journal)
        return try await perform(Array(items.prefix(Self.cycleLimit)), current: preview, apple: apple, qobuz: qobuz,
                                 favoriteSongsPlaylistID: favoriteSongsPlaylistID, automatic: true, diagnostics: diagnostics)
    }

    public func reconcile(
        current preview: FavoritesSyncPreview, apple: any FavoriteAdditionEndpoint,
        qobuz: any FavoriteAdditionEndpoint, favoriteSongsPlaylistID: String?,
        diagnostics: FavoritesSyncDiagnostics = FavoritesSyncDiagnostics()
    ) async throws -> FavoritesWriteJournal {
        try await perform([], current: preview, apple: apple, qobuz: qobuz,
                          favoriteSongsPlaylistID: favoriteSongsPlaylistID, automatic: false, diagnostics: diagnostics)
    }

    public func closePendingReadback(
        _ id: String, pair: FavoriteAccountPair, apple: any FavoriteAdditionEndpoint,
        qobuz: any FavoriteAdditionEndpoint, favoriteSongsPlaylistID: String?,
        diagnostics: FavoritesSyncDiagnostics = FavoritesSyncDiagnostics()
    ) async throws -> FavoritesWriteJournal {
        let lock = try store.acquireFavoritesWriteLock(pair)
        defer { close(lock) }
        var journal = try store.favoritesWriteJournal(pair)
        guard let index = journal.records.firstIndex(where: { $0.id == id && $0.status == .awaitingReadback }) else {
            throw ImportProblem.changed
        }
        if let retryAt = journal.retryAt, retryAt > .now { return journal }
        let record = journal.records[index]
        let isPresent: Bool
        do {
            try await checkScopes(pair, apple: apple, qobuz: qobuz, diagnostics: diagnostics)
            let destination = record.addition.destination == .apple ? apple : qobuz
            let present = try await diagnostics.capture(record.addition.destination, .readback) {
                guard let present = try await destination.favoriteMembership(
                    id: record.addition.targetID, kind: record.addition.lane.kind, favoriteSongsPlaylistID: favoriteSongsPlaylistID
                ) else { throw ImportProblem.incomplete }
                return present
            }
            try await checkScopes(pair, apple: apple, qobuz: qobuz, diagnostics: diagnostics)
            try Task.checkCancellation()
            isPresent = present
        } catch {
            try recordFailure(error, journal: &journal, pair: pair)
            throw error
        }
        journal.records[index].status = isPresent ? .verified : .review
        journal.records[index].note = isPresent
            ? "Confirmed in destination readback."
            : "Closed after the destination reported the favorite absent. Automatic replay is disabled."
        journal.records[index].date = .now
        try store.saveFavoritesWriteJournal(journal, pair: pair)
        return journal
    }

    public func confirmPreview(_ preview: FavoritesSyncPreview) throws -> FavoritesWriteJournal {
        let pair = preview.accountPair
        let lock = try store.acquireFavoritesWriteLock(pair)
        defer { close(lock) }
        var journal = try store.favoritesWriteJournal(pair)
        guard preview.lastSuccessfulAt == preview.checkedAt, preview.checkedAt != nil else { return journal }
        var changed = false
        for index in journal.records.indices {
            let record = journal.records[index]
            guard record.status == .verified, record.accepted, record.previewConfirmed != true,
                  let check = preview.checkedAt, check >= record.date else { continue }
            let item = record.addition
            let forward = preview.changes.contains {
                $0.status == .present && FavoriteAddition(row: $0)?.id == item.id
            }
            let reverse = preview.changes.contains {
                $0.status == .present && $0.source == item.destination && $0.kind == item.lane.kind &&
                $0.item.catalogID == item.targetID && $0.target?.catalogID == item.sourceID
            }
            if forward && reverse {
                journal.records[index].previewConfirmed = true
                changed = true
            }
        }
        if changed { try store.saveFavoritesWriteJournal(journal, pair: pair) }
        return journal
    }

    private func perform(
        _ items: [FavoriteAddition], current preview: FavoritesSyncPreview, apple: any FavoriteAdditionEndpoint,
        qobuz: any FavoriteAdditionEndpoint, favoriteSongsPlaylistID: String?, automatic: Bool,
        diagnostics: FavoritesSyncDiagnostics = FavoritesSyncDiagnostics()
    ) async throws -> FavoritesWriteJournal {
        let pair = preview.accountPair
        let lock = try store.acquireFavoritesWriteLock(pair)
        defer { close(lock) }
        var journal = try store.favoritesWriteJournal(pair)
        if [journal.retryAt, preview.retryAt].compactMap({ $0 }).contains(where: { $0 > .now }) { return journal }
        let pending = journal.pendingReadbacks
        guard !pending.isEmpty || !items.isEmpty else { return journal }
        try await checkScopes(pair, apple: apple, qobuz: qobuz, diagnostics: diagnostics)

        for record in pending {
            let client = record.addition.destination == .apple ? apple : qobuz
            do {
                let present = try await diagnostics.capture(record.addition.destination, .readback) {
                    try await client.favoriteMembership(id: record.addition.targetID, kind: record.addition.lane.kind,
                                                        favoriteSongsPlaylistID: favoriteSongsPlaylistID)
                }
                if present == true {
                    try await checkScopes(pair, apple: apple, qobuz: qobuz, diagnostics: diagnostics)
                    journal.record(record.addition, .verified, note: "Confirmed in destination readback.", accepted: record.accepted)
                    try store.saveFavoritesWriteJournal(journal, pair: pair)
                } else {
                    diagnostics.record(ImportProblem.pending, provider: record.addition.destination, operation: .readback)
                }
            } catch {
                try recordFailure(error, journal: &journal, pair: pair)
                return journal
            }
        }

        // An uncertain prior request is reconciled by reads only.
        guard !journal.records.contains(where: { $0.status == .awaitingReadback }) else { return journal }
        for item in items where journal.permits(item) {
            try Task.checkCancellation()
            if automatic, try !store.favoritesWritePolicy(pair).lanes.contains(item.lane) { break }
            let source = item.source == .apple ? apple : qobuz
            let destination = item.destination == .apple ? apple : qobuz
            let kind = item.lane.kind
            var accepted = false
            do {
                let read = item.source == .apple ? preview.appleRead : preview.qobuzRead
                let other = item.source == .apple ? preview.qobuzRead : preview.appleRead
                guard preview.supports(item), let coverage = read.collections[kind], coverage.issue == nil,
                      let targetCoverage = other.collections[kind], targetCoverage.issue == nil else {
                    throw ImportProblem.message("The approved match or complete favorite coverage is no longer available.")
                }
                try await checkScopes(pair, apple: apple, qobuz: qobuz, diagnostics: diagnostics)
                try await diagnostics.capture(item.source, .favorites) {
                    guard try await source.favoriteMembership(id: item.sourceID, kind: kind,
                                                              favoriteSongsPlaylistID: favoriteSongsPlaylistID) == true else {
                        throw ImportProblem.message("The source favorite is no longer verified.")
                    }
                }
                let present = try await diagnostics.capture(item.destination, .readback) {
                    guard let present = try await destination.favoriteMembership(
                        id: item.targetID, kind: kind, favoriteSongsPlaylistID: favoriteSongsPlaylistID
                    ) else { throw ImportProblem.incomplete }
                    return present
                }
                try await checkScopes(pair, apple: apple, qobuz: qobuz, diagnostics: diagnostics)
                if present {
                    journal.record(item, .present, note: "Already in the destination before any write.")
                    try store.saveFavoritesWriteJournal(journal, pair: pair)
                    continue
                }
                guard preview.changes.contains(where: {
                    $0.status == .proposed && FavoriteAddition(row: $0)?.id == item.id
                }) else {
                    throw ImportProblem.message("The destination favorite was removed. Review before adding it again.")
                }
                if automatic, try !store.favoritesWritePolicy(pair).lanes.contains(item.lane) { break }
                try Task.checkCancellation()
                journal.record(item, .awaitingReadback, note: "Approved intent committed before dispatch.")
                try store.saveFavoritesWriteJournal(journal, pair: pair)

                try await diagnostics.capture(item.destination, .write) {
                    try await destination.addFavorite(id: item.targetID, kind: kind)
                }
                accepted = true
                journal.record(item, .awaitingReadback, note: "Provider accepted the request. Verifying membership.", accepted: true)
                try store.saveFavoritesWriteJournal(journal, pair: pair)
                for delay in delays {
                    try await Task.sleep(for: delay)
                    let present = try await diagnostics.capture(item.destination, .readback) {
                        try await destination.favoriteMembership(id: item.targetID, kind: kind,
                                                                favoriteSongsPlaylistID: favoriteSongsPlaylistID)
                    }
                    if present == true {
                        try await checkScopes(pair, apple: apple, qobuz: qobuz, diagnostics: diagnostics)
                        journal.record(item, .verified, note: "Confirmed in destination readback.", accepted: true)
                        try store.saveFavoritesWriteJournal(journal, pair: pair)
                        break
                    }
                }
                if journal.records.first(where: { $0.id == item.id })?.status == .awaitingReadback {
                    diagnostics.record(ImportProblem.pending, provider: item.destination, operation: .readback)
                    break
                }
            } catch {
                let dispatched = journal.records.first(where: { $0.id == item.id })?.status == .awaitingReadback
                journal.record(item, dispatched ? .awaitingReadback : .review, note: error.localizedDescription, accepted: accepted)
                try recordFailure(error, journal: &journal, pair: pair)
                break
            }
        }
        return journal
    }

    private func checkScopes(_ pair: FavoriteAccountPair, apple: any FavoriteAdditionEndpoint,
                             qobuz: any FavoriteAdditionEndpoint, diagnostics: FavoritesSyncDiagnostics) async throws {
        try await diagnostics.capture(.apple, .authorization) {
            guard try await apple.scope() == pair.apple else { throw ImportProblem.changed }
        }
        try await diagnostics.capture(.qobuz, .authorization) {
            guard try await qobuz.scope() == pair.qobuz else { throw ImportProblem.changed }
        }
    }

    private func recordFailure(_ error: any Error, journal: inout FavoritesWriteJournal,
                               pair: FavoriteAccountPair) throws {
        if case ImportProblem.rateLimited(let interval) = error {
            journal.retryAt = .now.addingTimeInterval(Double(max(30, interval ?? 60)))
        }
        try store.saveFavoritesWriteJournal(journal, pair: pair)
        try Task.checkCancellation()
    }
}
