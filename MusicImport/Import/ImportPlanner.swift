import Foundation

public enum MatchState: String, Codable, Sendable {
    case ready = "Ready"
    case alreadyPresent = "Already present"
    case review = "Needs review"
    case unavailable = "No match found"
}

public struct PreviewRow: Identifiable, Codable, Sendable {
    public let id: UUID
    public let source: Media
    public let collection: SourceCollection.ID
    public let origin: String
    public let playlist: String?
    public let scope: AccountScope
    public let candidates: [CatalogItem]
    public let savedIDs: Set<String>
    public let state: MatchState
    public var selectedID: String?
    public var included: Bool

    public var selection: CatalogItem? { candidates.first { $0.id == selectedID } }
}

public struct Preview: Sendable {
    public var rows: [PreviewRow] = []
    public var notices: [String] = []

    public init() {}
}

public enum ImportAction: Codable, Hashable, Sendable {
    case save(CatalogItem)
    case createPlaylist(name: String, marker: String, tracks: [String])

    public var size: Int {
        switch self {
        case .save: 1
        case .createPlaylist(_, _, let tracks): tracks.count + 1
        }
    }

    public var label: String {
        switch self {
        case .save(let item): item.media.label
        case .createPlaylist(let name, _, let tracks): "\(name) (\(tracks.count) tracks)"
        }
    }
}

public enum ImportStatus: String, Codable, Sendable {
    case ready = "Ready"
    case saving = "Save awaiting verification"
    case creating = "Playlist creation awaiting verification"
    case readyToAppend = "Playlist created"
    case appending = "Playlist tracks awaiting verification"
    case verified = "Verified"
    case alreadyPresent = "Already present"
}

public struct ImportOperation: Identifiable, Codable, Sendable {
    public let id: UUID
    public let scope: AccountScope
    public let action: ImportAction
    public let origins: [String]
    public var status: ImportStatus
    public var playlistID: String?

    init(scope: AccountScope, action: ImportAction, origins: [String]) {
        id = UUID()
        self.scope = scope
        self.action = action
        self.origins = origins
        status = .ready
    }
}

public struct ImportBatch: Identifiable, Codable, Sendable {
    public let id: UUID
    public let createdAt: Date
    public let sourceFingerprints: [String]
    public var operations: [ImportOperation]
    public var note: String?

    public var complete: Bool {
        operations.allSatisfy { $0.status == .verified || $0.status == .alreadyPresent }
    }

    public var actionCount: Int { operations.reduce(0) { $0 + $1.action.size } }
}

public enum ImportPlanner {
    public static let pilotLimit = 20

    public static func preview(
        collections: [SourceCollection], destination: any ImportDestination
    ) async throws -> Preview {
        let scope = try await destination.scope()
        guard scope.provider == .qobuz else { throw ImportProblem.changed }
        var preview = Preview()
        var saved: [MediaKind: Set<String>] = [:]
        var heldKinds: Set<MediaKind> = []
        var playlistReadVerified = false
        for source in collections {
            let playlist = source.kind == .playlist ? source.title : nil
            if playlist != nil, !playlistReadVerified {
                do { _ = try await destination.playlists(); playlistReadVerified = true }
                catch {
                    try Task.checkCancellation()
                    preview.notices.append("Qobuz could not read owned playlists; \(source.title) held.")
                    continue
                }
            }
            for item in source.items {
                try Task.checkCancellation()
                if playlist == nil, saved[item.kind] == nil {
                    if heldKinds.contains(item.kind) { continue }
                    do { saved[item.kind] = try await destination.savedIDs(kind: item.kind) }
                    catch {
                        try Task.checkCancellation()
                        heldKinds.insert(item.kind)
                        preview.notices.append("Qobuz could not verify existing \(item.kind.plural); these additions are held.")
                        continue
                    }
                }
                let candidates = try await destination.candidates(for: item)
                let matches = candidates.filter { isStrongMatch(item, $0.media) }
                let match = matches.count == 1 ? matches.first : nil
                let known = playlist == nil ? saved[item.kind, default: []] : []
                let state: MatchState = if let match { known.contains(match.id) ? .alreadyPresent : .ready }
                else { candidates.isEmpty ? .unavailable : .review }
                preview.rows.append(PreviewRow(
                    id: UUID(), source: item, collection: source.id, origin: source.origin,
                    playlist: playlist, scope: scope, candidates: candidates, savedIDs: known,
                    state: state, selectedID: match?.id, included: state == .ready
                ))
            }
        }
        return preview
    }

    public static func approve(rows: [PreviewRow], collections: [SourceCollection]) throws -> ImportBatch {
        var saves: [SaveKey: Int] = [:]
        var playlists: [PlaylistKey: Int] = [:]
        var operations: [ImportOperation] = []
        let id = UUID()
        for row in rows where row.included {
            guard row.scope.provider == .qobuz else { throw ImportProblem.changed }
            guard let match = row.selection, match.media.kind == row.source.kind else {
                throw ImportProblem.message("Choose a catalog match for every selected row.")
            }
            if let playlist = row.playlist {
                let key = PlaylistKey(scope: row.scope, source: row.collection)
                if let index = playlists[key],
                   case .createPlaylist(let name, let marker, let tracks) = operations[index].action {
                    let origins = operations[index].origins
                    operations[index] = ImportOperation(
                        scope: row.scope, action: .createPlaylist(name: name, marker: marker, tracks: tracks + [match.id]),
                        origins: origins
                    )
                } else {
                    playlists[key] = operations.count
                    operations.append(ImportOperation(
                        scope: row.scope,
                        action: .createPlaylist(name: playlist, marker: "", tracks: [match.id]),
                        origins: [row.origin]
                    ))
                }
            } else if !row.savedIDs.contains(match.id) {
                let key = SaveKey(scope: row.scope, kind: match.media.kind, id: match.id)
                if let index = saves[key] {
                    let origins = operations[index].origins
                    if !origins.contains(row.origin) {
                        operations[index] = ImportOperation(
                            scope: row.scope, action: .save(match), origins: origins + [row.origin]
                        )
                    }
                } else {
                    saves[key] = operations.count
                    operations.append(ImportOperation(scope: row.scope, action: .save(match), origins: [row.origin]))
                }
            }
        }
        for (key, index) in playlists {
            guard let collection = collections.first(where: { $0.id == key.source }),
                  case .createPlaylist(let name, _, let tracks) = operations[index].action else {
                throw ImportProblem.incomplete
            }
            let identity = try JSONEncoder().encode([collection.origin, collection.title, collection.fingerprint] + tracks)
            let marker = fingerprint(identity)
            operations[index] = ImportOperation(
                scope: key.scope,
                action: .createPlaylist(name: "Pilot · \(String(name.prefix(45))) · \(marker.prefix(12))",
                                        marker: "Music Import \(marker)", tracks: tracks),
                origins: operations[index].origins
            )
        }
        let batch = ImportBatch(
            id: id, createdAt: .now, sourceFingerprints: collections.map(\.fingerprint),
            operations: operations
        )
        guard batch.actionCount > 0 else {
            throw ImportProblem.message("There are no new items selected for the pilot.")
        }
        guard batch.actionCount <= pilotLimit else {
            throw ImportProblem.message("Select at most \(pilotLimit) actions, including playlist creation and tracks.")
        }
        return batch
    }

    private struct SaveKey: Hashable {
        let scope: AccountScope
        let kind: MediaKind
        let id: String
    }

    private struct PlaylistKey: Hashable {
        let scope: AccountScope
        let source: UUID
    }

    private static func normalized(_ value: String) -> String {
        value.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func code(_ value: String?) -> String? {
        guard let value else { return nil }
        let clean = value.filter { $0.isLetter || $0.isNumber }.uppercased()
        return clean.isEmpty ? nil : clean
    }

    static func releaseBarcode(_ input: String?) -> String? {
        guard let input else { return nil }
        let digits = input.filter { !$0.isWhitespace && $0 != "-" }
        guard (8...14).contains(digits.utf8.count),
              digits.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        let product = String(digits.drop(while: { $0 == "0" }))
        return product.isEmpty ? nil : product
    }

    static func isStrongMatch(_ source: Media, _ target: Media) -> Bool {
        guard source.kind == target.kind, normalized(source.title) == normalized(target.title) else { return false }
        if source.kind == .artist { return true }
        guard !source.artist.isEmpty, normalized(source.artist) == normalized(target.artist) else { return false }
        if let sourceDuration = source.duration, let targetDuration = target.duration,
           abs(Double(sourceDuration) - Double(targetDuration)) > 3 { return false }
        if source.kind == .album {
            if let sourceBarcode = releaseBarcode(source.upc), let targetBarcode = releaseBarcode(target.upc) {
                return sourceBarcode == targetBarcode
            }
            guard let upc = code(source.upc) else { return false }
            return upc == code(target.upc)
        }
        if let sourceAlbum = source.album, let targetAlbum = target.album,
           normalized(sourceAlbum) != normalized(targetAlbum) { return false }
        if let sourceID = code(source.isrc) { return sourceID == code(target.isrc) }
        return false
    }
}
