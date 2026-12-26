import Foundation

/// What a stream is, from its first bytes: an address may have no extension, or a wrong one.
enum StreamFormat: Equatable, Sendable {
    case matroska
    case mp4
    case hls
    case other

    init(head: [UInt8]) {
        func matches(_ text: String, at offset: Int = 0) -> Bool { head.dropFirst(offset).starts(with: text.utf8) }
        if head.starts(with: [0x1A, 0x45, 0xDF, 0xA3]) {
            self = .matroska
        } else if ["ftyp", "moov", "mdat", "wide", "free", "skip"].contains(where: { matches($0, at: 4) }) {
            self = .mp4
        } else if matches("#EXTM3U") {
            self = .hls
        } else {
            self = .other
        }
    }

    /// Reads the start of the stream. This is the first contact with the server, so a dead link fails here, with its reason.
    static func detect(_ url: URL) async throws -> StreamFormat {
        do {
            return StreamFormat(head: try await FFmpegInput.head(of: url))
        } catch let error as FFmpegInput.OpenError {
            try Task.checkCancellation()
            throw PlaybackError.loadFailed("This stream can't be opened: \(FFmpegInput.message(error.code))")
        }
    }

    /// For AVFoundation, which otherwise goes by the address's extension and the server's word.
    var mimeType: String? {
        switch self {
        case .mp4: "video/mp4"
        case .hls: "application/vnd.apple.mpegurl"
        case .matroska, .other: nil
        }
    }
}
