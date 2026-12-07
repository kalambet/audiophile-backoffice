import Foundation

public enum SoundiizExport {
    public static func data(for source: SourceCollection) -> Data {
        let rows: [[String]]
        switch source.kind.mediaKind {
        case .album:
            rows = [["title", "artist", "upc"]] + source.items.map { [$0.title, $0.artist, $0.upc ?? ""] }
        case .artist:
            rows = [["name"]] + source.items.map { [$0.title] }
        case .track:
            rows = [["title", "artist", "album", "isrc"]] + source.items.map {
                [$0.title, $0.artist, $0.album ?? "", $0.isrc ?? ""]
            }
        }
        return Data(CSV.encode(rows).utf8)
    }
}
