import Foundation
import SQLite3

public struct ImportStore: Sendable {
    private let file: URL

    public init(file: URL) { self.file = file }

    public static func applicationStore() throws -> Self {
        let directory = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        ).appendingPathComponent("Music Import", isDirectory: true)
        return Self(file: directory.appendingPathComponent("imports.sqlite"))
    }

    public func fullPreview() throws -> FullImportPreview? {
        try get(FullImportPreview.self, key: "apple-qobuz.full-preview.v1")
    }

    public func saveFullPreview(_ preview: FullImportPreview) throws {
        try put(preview, key: "apple-qobuz.full-preview.v1")
    }

    public func favoriteSongsPlaylistID(for apple: AccountScope) throws -> String? {
        let reference = try get(FavoriteSongsReference.self, key: "apple-qobuz.full-preview.v1")
        guard reference?.apple == apple else { return nil }
        return reference?.inventory.favoriteSongsPlaylistID
    }

    private struct FavoriteSongsReference: Decodable {
        let apple: AccountScope
        let inventory: Inventory

        struct Inventory: Decodable {
            let favoriteSongsPlaylistID: String?
        }
    }

    public func favoritesSyncPreview() throws -> FavoritesSyncPreview? {
        try get(FavoritesSyncPreview.self, key: "apple-qobuz.favorites-sync-preview.v1")
    }

    public func saveFavoritesSyncPreview(_ preview: FavoritesSyncPreview) throws {
        try put(preview, key: "apple-qobuz.favorites-sync-preview.v1")
    }

    public func favoritesSyncFailure(_ pair: FavoriteAccountPair) throws -> FavoritesSyncFailure? {
        try get(FavoritesSyncFailure.self, key: "favorites-failure.v1.\(pair.storageID)")
    }

    public func saveFavoritesSyncFailure(_ failure: FavoritesSyncFailure, pair: FavoriteAccountPair) throws {
        try put(failure, key: "favorites-failure.v1.\(pair.storageID)")
    }

    public func favoritesWriteJournal(_ pair: FavoriteAccountPair) throws -> FavoritesWriteJournal {
        try get(FavoritesWriteJournal.self, key: "favorites-journal.v1.\(pair.storageID)") ?? FavoritesWriteJournal()
    }

    func saveFavoritesWriteJournal(_ journal: FavoritesWriteJournal, pair: FavoriteAccountPair) throws {
        try put(journal, key: "favorites-journal.v1.\(pair.storageID)")
    }

    public func favoritesWritePolicy(_ pair: FavoriteAccountPair) throws -> FavoritesWritePolicy {
        try get(FavoritesWritePolicy.self, key: "favorites-policy.v1.\(pair.storageID)") ?? FavoritesWritePolicy()
    }

    public func saveFavoritesWritePolicy(_ policy: FavoritesWritePolicy, pair: FavoriteAccountPair) throws {
        try put(policy, key: "favorites-policy.v1.\(pair.storageID)")
    }

    func acquireFavoritesWriteLock(_ pair: FavoriteAccountPair) throws -> Int32 {
        let directory = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("favorites-\(pair.storageID).lock").path
        let descriptor = open(path, O_CREAT | O_WRONLY | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw ImportProblem.incomplete }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            throw ImportProblem.message("Another favorites writer is active for these accounts.")
        }
        return descriptor
    }

    public func get<T: Decodable>(_ type: T.Type, key: String) throws -> T? {
        try withDatabase { db in
            let statement = try prepare("SELECT payload FROM state WHERE key = ?", db: db)
            defer { sqlite3_finalize(statement) }
            try check(sqlite3_bind_text(statement, 1, key, -1, transient), expected: SQLITE_OK)
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return nil }
            try check(result, expected: SQLITE_ROW)
            let length = Int(sqlite3_column_bytes(statement, 0))
            guard let bytes = sqlite3_column_blob(statement, 0), length > 0 else { throw ImportProblem.incomplete }
            return try JSONDecoder().decode(type, from: Data(bytes: bytes, count: length))
        }
    }

    public func put<T: Encodable>(_ value: T, key: String) throws {
        let data = try JSONEncoder().encode(value)
        guard data.count <= Int(Int32.max) else { throw ImportProblem.incomplete }
        try withDatabase { db in
            let statement = try prepare(
                "INSERT INTO state (key, payload) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET payload = excluded.payload",
                db: db
            )
            defer { sqlite3_finalize(statement) }
            try check(sqlite3_bind_text(statement, 1, key, -1, transient), expected: SQLITE_OK)
            try data.withUnsafeBytes { bytes in
                try check(sqlite3_bind_blob(statement, 2, bytes.baseAddress, Int32(bytes.count), transient), expected: SQLITE_OK)
            }
            try check(sqlite3_step(statement), expected: SQLITE_DONE)
        }
    }

    private var transient: sqlite3_destructor_type { unsafeBitCast(-1, to: sqlite3_destructor_type.self) }

    private func withDatabase<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        var handle: OpaquePointer?
        let code = sqlite3_open_v2(file.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        defer { if let handle { sqlite3_close(handle) } }
        try check(code, expected: SQLITE_OK)
        guard let handle else { throw ImportProblem.incomplete }
        try check(sqlite3_busy_timeout(handle, 2_000), expected: SQLITE_OK)
        try check(sqlite3_exec(
            handle, "CREATE TABLE IF NOT EXISTS state (key TEXT PRIMARY KEY, payload BLOB NOT NULL)", nil, nil, nil
        ), expected: SQLITE_OK)
        return try body(handle)
    }

    private func prepare(_ sql: String, db: OpaquePointer) throws -> OpaquePointer {
        var statement: OpaquePointer?
        try check(sqlite3_prepare_v2(db, sql, -1, &statement, nil), expected: SQLITE_OK)
        guard let statement else { throw ImportProblem.incomplete }
        return statement
    }

    private func check(_ code: Int32, expected: Int32) throws {
        guard code == expected else {
            throw ImportProblem.message("Could not read or save import state (SQLite \(code)).")
        }
    }
}
