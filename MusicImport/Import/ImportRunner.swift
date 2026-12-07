import Foundation

public actor ImportRunner {
    private let store: ImportStore
    private let readbackDelays: [Duration]
    private var running = false
    private var paused = false
    public static let batchKey = "apple-qobuz.pilot"

    public init(store: ImportStore, readbackDelays: [Duration] = [.zero, .seconds(2), .seconds(5)]) {
        self.store = store
        self.readbackDelays = readbackDelays
    }

    public func current() throws -> ImportBatch? {
        try store.get(ImportBatch.self, key: Self.batchKey)
    }

    public func install(_ batch: ImportBatch) throws {
        guard !running, try current()?.complete != false, batch.actionCount <= ImportPlanner.pilotLimit else {
            throw ImportProblem.message("Finish reconciling the previous pilot before approving another one.")
        }
        guard batch.operations.allSatisfy({ $0.scope.provider == .qobuz }) else {
            throw ImportProblem.changed
        }
        try persist(batch)
    }

    public func pause() { paused = true }

    public func run(
        destination: any ImportDestination, reconcileOnly: Bool = false
    ) async throws -> ImportBatch {
        guard !running, var batch = try current() else {
            throw ImportProblem.message("There is no approved pilot ready to run.")
        }
        running = true
        paused = false
        defer { running = false }
        batch.note = nil
        for index in batch.operations.indices {
            if paused || Task.isCancelled { batch.note = "Paused"; break }
            let operation = batch.operations[index]
            if operation.status == .verified || operation.status == .alreadyPresent { continue }
            if reconcileOnly, operation.status == .ready || operation.status == .readyToAppend { continue }
            do {
                guard operation.scope.provider == .qobuz, try await destination.scope() == operation.scope else {
                    throw ImportProblem.changed
                }
                try await advance(&batch, index: index, destination: destination, reconcileOnly: reconcileOnly)
            } catch {
                batch.note = "Qobuz: \(error.localizedDescription)"
                break
            }
        }
        try persist(batch)
        return batch
    }

    private func advance(
        _ batch: inout ImportBatch, index: Int, destination: any ImportDestination, reconcileOnly: Bool
    ) async throws {
        let operation = batch.operations[index]
        switch operation.action {
        case .save(let item):
            if operation.status == .ready {
                if try await destination.savedIDs(kind: item.media.kind).contains(item.id) {
                    batch.operations[index].status = .alreadyPresent
                    try persist(batch)
                    return
                }
                try requireActive()
                batch.operations[index].status = .saving
                try persist(batch)
                try await destination.save(item)
            }
            try await verify {
                try await destination.savedIDs(kind: item.media.kind).contains(item.id)
            }
            batch.operations[index].status = .verified
            try persist(batch)
        case .createPlaylist(let name, let marker, let tracks):
            if operation.status == .ready {
                let existing = try await destination.playlists().filter { $0.name == name }
                if !existing.isEmpty {
                    guard existing.count == 1, let match = existing.first, match.marker == marker,
                          try await destination.playlistTracks(id: match.id) == tracks else {
                        throw ImportProblem.changed
                    }
                    batch.operations[index].playlistID = match.id
                    batch.operations[index].status = .alreadyPresent
                    try persist(batch)
                    return
                }
                try requireActive()
                batch.operations[index].status = .creating
                try persist(batch)
                try await destination.createPlaylist(name: name, marker: marker)
            }
            if batch.operations[index].status == .creating {
                var matchID: String?
                for delay in readbackDelays {
                    try requireActive()
                    try await Task.sleep(for: delay)
                    let matches = try await destination.playlists().filter { $0.name == name }
                    if matches.count > 1 { throw ImportProblem.changed }
                    if let match = matches.first {
                        guard match.marker == marker else { throw ImportProblem.changed }
                        matchID = match.id
                        break
                    }
                }
                guard let matchID else { throw ImportProblem.pending }
                batch.operations[index].playlistID = matchID
                batch.operations[index].status = .readyToAppend
                try persist(batch)
            }
            if reconcileOnly, batch.operations[index].status == .readyToAppend { return }
            guard let playlist = batch.operations[index].playlistID,
                  try await destination.playlists().contains(where: {
                      $0.id == playlist && $0.name == name && $0.marker == marker
                  }) else { throw ImportProblem.changed }
            if batch.operations[index].status == .readyToAppend {
                guard try await destination.playlistTracks(id: playlist).isEmpty else {
                    throw ImportProblem.changed
                }
                try requireActive()
                batch.operations[index].status = .appending
                try persist(batch)
                try await destination.appendTracks(tracks, to: playlist)
            }
            try await verify { try await destination.playlistTracks(id: playlist) == tracks }
            batch.operations[index].status = .verified
            try persist(batch)
        }
    }

    private func verify(_ check: () async throws -> Bool) async throws {
        for delay in readbackDelays {
            try requireActive()
            try await Task.sleep(for: delay)
            if try await check() { return }
        }
        throw ImportProblem.pending
    }

    private func requireActive() throws {
        try Task.checkCancellation()
        if paused { throw ImportProblem.message("Paused") }
    }

    private func persist(_ batch: ImportBatch) throws {
        try store.put(batch, key: Self.batchKey)
    }
}
