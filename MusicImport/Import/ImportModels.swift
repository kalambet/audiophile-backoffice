import Foundation
import CryptoKit

public enum Provider: String, Codable, Hashable, Sendable {
    case apple, qobuz
    public var label: String { self == .apple ? "Apple Music" : "Qobuz" }
}

public enum MediaKind: String, Codable, Hashable, Sendable, CaseIterable {
    case album, track, artist
    public var plural: String { self == .track ? "tracks" : rawValue + "s" }
}

public struct Media: Codable, Hashable, Sendable {
    public let kind: MediaKind
    public let title: String
    public let artist: String
    public var album: String?
    public var isrc: String?
    public var upc: String?
    public var duration: Int?

    public init(
        kind: MediaKind, title: String, artist: String = "", album: String? = nil,
        isrc: String? = nil, upc: String? = nil, duration: Int? = nil
    ) {
        self.kind = kind
        self.title = title
        self.artist = artist
        self.album = album
        self.isrc = isrc
        self.upc = upc
        self.duration = duration
    }

    public var label: String { artist.isEmpty ? title : "\(artist) — \(title)" }
}

public struct CatalogItem: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    public let media: Media
    public let url: URL?
    public init(id: String, media: Media, url: URL? = nil) {
        self.id = id
        self.media = media
        self.url = url
    }
}

public struct AccountScope: Codable, Hashable, Sendable {
    public let provider: Provider
    public let account: String
    public let storefront: String
    public let connection: String

    public init(provider: Provider, account: String, storefront: String, connection: String) {
        self.provider = provider
        self.account = account
        self.storefront = storefront
        self.connection = connection
    }
}

public enum SourceKind: String, CaseIterable, Identifiable, Codable, Sendable {
    case savedAlbums = "Saved albums"
    case favoriteTracks = "Favorite tracks"
    case followedArtists = "Followed artists"
    case playlist = "Playlist"

    public var id: String { rawValue }
    public var mediaKind: MediaKind {
        switch self {
        case .favoriteTracks, .playlist: .track
        case .savedAlbums: .album
        case .followedArtists: .artist
        }
    }
}

public struct SourceCollection: Codable, Hashable, Sendable, Identifiable {
    public let id: UUID
    public let title: String
    public let origin: String
    public let kind: SourceKind
    public let items: [Media]
    public let fingerprint: String

    public init(title: String, origin: String, kind: SourceKind, items: [Media], fingerprint: String) {
        id = UUID()
        self.title = title
        self.origin = origin
        self.kind = kind
        self.items = items
        self.fingerprint = fingerprint
    }
}

public enum ImportProblem: LocalizedError, Sendable {
    case message(String)
    case unauthorized
    case response(Int)
    case rateLimited(Int?)
    case connection(Int?)
    case incomplete
    case changed
    case pending

    public var errorDescription: String? {
        switch self {
        case .message(let text): text
        case .unauthorized: "Reconnect the account before continuing."
        case .response(let status): "The service returned HTTP \(status)."
        case .rateLimited(let seconds):
            seconds.map { "The service limited requests. Wait at least \($0) seconds before checking again." }
                ?? "The service limited requests. Wait before checking again."
        case .connection: "Could not reach the service. Check the connection and verify any pending write."
        case .incomplete: "The service did not return a complete result."
        case .changed: "The account or destination changed. Review a new preview before applying."
        case .pending: "The write has not been verified. Check the destination before retrying."
        }
    }
}

public func fingerprint(_ bytes: Data) -> String {
    SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
}

public struct RemotePlaylist: Codable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let marker: String?
    public init(id: String, name: String, marker: String? = nil) {
        self.id = id
        self.name = name
        self.marker = marker
    }
}

public protocol QobuzPreviewReading: Sendable {
    func scope() async throws -> AccountScope
    func candidates(for media: Media) async throws -> [CatalogItem]
    func savedIDs(kind: MediaKind) async throws -> Set<String>
    func playlists() async throws -> [RemotePlaylist]
    func playlistTracks(id: String) async throws -> [String]
}

public protocol ImportDestination: QobuzPreviewReading {
    func save(_ item: CatalogItem) async throws
    func createPlaylist(name: String, marker: String) async throws
    func appendTracks(_ ids: [String], to playlist: String) async throws
}
