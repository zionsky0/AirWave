import Foundation

public struct TrackMetadata: Equatable, Sendable {
    public var title: String
    public var artist: String
    public var album: String

    public init(title: String = "", artist: String = "", album: String = "") {
        self.title = title
        self.artist = artist
        self.album = album
    }

    public var isEmpty: Bool {
        title.isEmpty && artist.isEmpty && album.isEmpty
    }
}

/// Parses AirPlay DMAP (Digital Media Access Protocol) metadata payloads (`mlit`, `minm`, `asar`, `asal`).
public enum DMAPParser {
    public static func parse(_ data: Data) -> TrackMetadata {
        var result = TrackMetadata()
        parseContainer(data, into: &result)
        return result
    }

    private static func parseContainer(_ data: Data, into meta: inout TrackMetadata) {
        var offset = 0
        let count = data.count

        while offset + 8 <= count {
            guard let tag = String(data: data[offset..<(offset + 4)], encoding: .ascii) else {
                break
            }
            let len = Int(data[offset + 4]) << 24
                | Int(data[offset + 5]) << 16
                | Int(data[offset + 6]) << 8
                | Int(data[offset + 7])

            let payloadStart = offset + 8
            let payloadEnd = payloadStart + len
            guard len >= 0, payloadEnd <= count else {
                break
            }

            let payload = data[payloadStart..<payloadEnd]
            switch tag {
            case "mlit":
                parseContainer(Data(payload), into: &meta)
            case "minm":
                if let str = String(data: payload, encoding: .utf8) {
                    meta.title = str
                }
            case "asar":
                if let str = String(data: payload, encoding: .utf8) {
                    meta.artist = str
                }
            case "asal":
                if let str = String(data: payload, encoding: .utf8) {
                    meta.album = str
                }
            default:
                break
            }

            offset = payloadEnd
        }
    }
}
