import FFmpegKit
import Foundation

/// Opens media files with libavformat the one way the app should: a local file stays local, so it can't make libavformat reach
/// further URLs (an HLS manifest or concat list posing as a video); a stream the user opened gets http and https and no files; and, where the caller knows what to expect, only the
/// containers on a short list.
enum FFmpegInput {
    /// The containers the remuxer reads. A mislabelled MP4 still opens; a playlist, manifest or concat script doesn't.
    static let remuxFormats = "matroska,webm,mov,mp4"

    struct OpenError: Error {
        var code: Int32
    }

    /// Raised to make libavformat's blocking reads give up early, so a file can be closed while it is being read.
    final class Interrupt: @unchecked Sendable {
        private let lock = NSLock()
        private var raised = false
        func raise() { lock.withLock { raised = true } }
        var isRaised: Bool { lock.withLock { raised } }

        /// While set, a read that failed for good (libavformat has already tried to reconnect) ends the ones after it at once.
        /// The Matroska reader would otherwise look for more data over and over, for minutes. Touched only by the thread that
        /// reads, and cleared before the input is closed.
        nonisolated(unsafe) var watched: UnsafeMutablePointer<AVIOContext>?
        var shouldStop: Bool { isRaised || watched.map { FFmpegInput.hasFailed($0) } == true }

        /// The one an opened input was given.
        static func of(_ context: UnsafeMutablePointer<AVFormatContext>) -> Interrupt? {
            context.pointee.interrupt_callback.opaque.map { Unmanaged<Interrupt>.fromOpaque($0).takeUnretainedValue() }
        }
    }

    /// `formats`: the demuxers allowed (`remuxFormats`), or nil for any. `interrupt` must outlive the returned context.
    static func open(path: String, formats: String? = nil, interrupt: Interrupt? = nil) throws(OpenError) -> UnsafeMutablePointer<AVFormatContext> {
        guard let context = avformat_alloc_context() else { throw OpenError(code: -12) }  // ENOMEM
        if let interrupt {
            context.pointee.interrupt_callback = AVIOInterruptCB(
                callback: { opaque in
                    guard let opaque else { return 0 }
                    return Unmanaged<Interrupt>.fromOpaque(opaque).takeUnretainedValue().shouldStop ? 1 : 0
                },
                opaque: Unmanaged.passUnretained(interrupt).toOpaque()
            )
        }
        var options: OpaquePointer?
        defer { av_dict_free(&options) }
        setProtocols(for: path, in: &options)
        if let formats { av_dict_set(&options, "format_whitelist", formats, 0) }
        // On failure libavformat frees the context and sets the pointer to nil.
        var opened: UnsafeMutablePointer<AVFormatContext>? = context
        let code = avformat_open_input(&opened, path, nil, &options)
        guard code >= 0, let opened else { throw OpenError(code: code) }
        return opened
    }

    /// Whether reading broke off with an error, which the end of the file isn't.
    static func hasFailed(_ io: UnsafeMutablePointer<AVIOContext>) -> Bool {
        let endOfFile: Int32 = -541478725  // AVERROR_EOF, a macro Swift doesn't import
        return io.pointee.error < 0 && io.pointee.error != endOfFile
    }

    static func isStream(_ path: String) -> Bool {
        let start = path.prefix(8).lowercased()
        return start.hasPrefix("http://") || start.hasPrefix("https://")
    }

    private static func setProtocols(for path: String, in options: inout OpaquePointer?) {
        guard isStream(path) else {
            av_dict_set(&options, "protocol_whitelist", "file", 0)
            return
        }
        av_dict_set(&options, "protocol_whitelist", "http,https,tcp,tls", 0)
        // Microseconds. A torrent can take a while to find its first peers.
        av_dict_set(&options, "rw_timeout", "60000000", 0)
        // Pick up where a dropped connection left off. Each round of attempts takes about 4 s, and a cut that can't get through
        // goes through several (one per seek the Matroska reader tries), so this still covers a connection that is away for a while.
        av_dict_set(&options, "reconnect", "1", 0)
        av_dict_set(&options, "reconnect_on_network_error", "1", 0)
        av_dict_set(&options, "reconnect_delay_max", "4", 0)
    }

    /// Runs blocking libavformat work off the calling actor. Cancelling the task interrupts its reads.
    static func interruptible<T: Sendable>(_ work: @escaping @Sendable (Interrupt) throws -> T) async throws -> T {
        let interrupt = Interrupt()
        return try await withTaskCancellationHandler {
            try await Task.detached(priority: .userInitiated) { try work(interrupt) }.value
        } onCancel: {
            interrupt.raise()
        }
    }

    /// The first bytes of a stream.
    static func head(of url: URL, count: Int = 512) async throws -> [UInt8] {
        let path = url.mediaPath
        return try await interruptible { interrupt in
            var callback = AVIOInterruptCB(
                callback: { opaque in
                    guard let opaque else { return 0 }
                    return Unmanaged<Interrupt>.fromOpaque(opaque).takeUnretainedValue().shouldStop ? 1 : 0
                },
                opaque: Unmanaged.passUnretained(interrupt).toOpaque()
            )
            var options: OpaquePointer?
            defer { av_dict_free(&options) }
            setProtocols(for: path, in: &options)
            var io: UnsafeMutablePointer<AVIOContext>?
            let code = avio_open2(&io, path, AVIO_FLAG_READ, &callback, &options)
            guard code >= 0, io != nil else { throw OpenError(code: code) }
            defer { avio_closep(&io) }
            var bytes = [UInt8](repeating: 0, count: count)
            let read = avio_read(io, &bytes, Int32(count))
            guard read >= 0 else { throw OpenError(code: read) }
            return Array(bytes.prefix(Int(read)))
        }
    }

    /// libavformat's text for an error code.
    static func message(_ code: Int32) -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        av_strerror(code, &buffer, buffer.count)
        return buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    }
}

/// Timestamps read from a file, which may be anything: a crafted file must not turn into a crash when they are converted.
enum FFmpegTimestamp {
    /// About 31 years; nothing playable is longer, and every later conversion (`Duration`, `Int64` milliseconds) fits.
    static let limit: Double = 1_000_000_000

    /// `timestamp` in seconds, or nil when it is missing (`AV_NOPTS_VALUE`), the time base is unusable, or the result is out of range.
    static func seconds(_ timestamp: Int64, timeBase: AVRational) -> Double? {
        guard timestamp != Int64.min, timeBase.num > 0, timeBase.den > 0 else { return nil }
        let value = Double(timestamp) * Double(timeBase.num) / Double(timeBase.den)
        return value.isFinite && abs(value) < limit ? value : nil
    }
}
