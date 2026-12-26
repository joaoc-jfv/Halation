import FFmpegKit
import Foundation

/// Reads the text subtitle tracks out of a Matroska file (PLAN.md, milestone 2.3).
///
/// Matroska interleaves subtitles through the whole file, so reading them means one pass over it. The pass reads every
/// text track at once, so choosing a different language later costs nothing, and it reports what it has found as it goes.
enum MKVSubtitleReader {
    /// Codecs whose packets are plain or ASS-style text. Bitmap tracks (PGS, VobSub) are phase 3.
    static func isTextCodec(_ codec: String) -> Bool {
        ["subrip", "ass", "ssa", "webvtt", "text"].contains(codec)
    }

    /// Short name for the track list: `SRT`, `ASS`.
    static func displayName(forCodec codec: String) -> String {
        CodecNames.displayName(forFFmpegCodec: codec)
    }

    /// The text of one packet, ready for `SubtitleMarkup`. SubRip and WebVTT packets are the text itself; ASS packets are
    /// `ReadOrder,Layer,Style,Name,MarginL,MarginR,MarginV,Effect,Text`, so the text is everything after the eighth comma.
    /// Nil for a packet with no text, or one that draws vector shapes (`{\p1}`).
    static func text(fromPacket bytes: [UInt8], codec: String) -> String? {
        var text = String(decoding: bytes, as: UTF8.self)
        if codec == "ass" || codec == "ssa" {
            var commas = 0
            guard let split = text.firstIndex(where: { character in
                if character == "," { commas += 1 }
                return commas == 8
            }) else { return nil }
            text = String(text[text.index(after: split)...])
            if text.range(of: #"\{[^}]*\\p[1-9]"#, options: .regularExpression) != nil { return nil }
            text = text
                .replacingOccurrences(of: "\\N", with: "\n")
                .replacingOccurrences(of: "\\n", with: "\n")
                .replacingOccurrences(of: "\\h", with: " ")
        }
        text = text.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// How long a cue shows when the file doesn't say.
    static let defaultCueDuration: Duration = .seconds(3)

    /// Reads `streams` (the text tracks) from the file in one pass. `progress` gets the cue lists that changed, at most about
    /// once a second and once more at the end. Blocks until the pass is done or the calling task is cancelled, so run it detached.
    static func read(
        path: String, streams: [ProbedStream], progress: @Sendable ([Int: SubtitleCueList]) -> Void
    ) throws {
        guard !streams.isEmpty else { return }
        let context = try MKVProbe.open(path)
        var opened: UnsafeMutablePointer<AVFormatContext>? = context
        defer { avformat_close_input(&opened) }

        let codecs = Dictionary(uniqueKeysWithValues: streams.map { ($0.id, $0.codec) })
        for index in 0..<Int(context.pointee.nb_streams) where codecs[index] == nil {
            context.pointee.streams[index]?.pointee.discard = AVDISCARD_ALL
        }
        guard let packet = av_packet_alloc() else { return }
        defer { var owned: UnsafeMutablePointer<AVPacket>? = packet; av_packet_free(&owned) }

        var cues: [Int: [SubtitleCue]] = [:]
        var changed = Set<Int>()
        var lastReport = ContinuousClock.now
        func report() {
            guard !changed.isEmpty else { return }
            progress(Dictionary(uniqueKeysWithValues: changed.map { ($0, SubtitleCueList(cues[$0] ?? [])) }))
            changed = []
            lastReport = .now
        }

        while av_read_frame(context, packet) >= 0 {
            defer { av_packet_unref(packet) }
            if Task.isCancelled { return }
            let index = Int(packet.pointee.stream_index)
            guard let codec = codecs[index], let stream = context.pointee.streams[index] else { continue }
            guard let cue = cue(from: packet, codec: codec, timeBase: stream.pointee.time_base) else { continue }
            cues[index, default: []].append(cue)
            changed.insert(index)
            if ContinuousClock.now - lastReport >= .seconds(1) { report() }
        }
        report()
    }

    static let maximumPacketSize: Int32 = 64 * 1024

    /// The line one packet of a text track holds, or nil if it has none to show.
    static func cue(from packet: UnsafeMutablePointer<AVPacket>, codec: String, timeBase: AVRational) -> SubtitleCue? {
        let pts = packet.pointee.pts != Int64.min ? packet.pointee.pts : packet.pointee.dts
        guard packet.pointee.size > 0, let data = packet.pointee.data, let seconds = FFmpegTimestamp.seconds(pts, timeBase: timeBase),
              // A subtitle line is a few hundred bytes; anything far bigger isn't one worth drawing.
              packet.pointee.size <= maximumPacketSize,
              let text = text(fromPacket: Array(UnsafeBufferPointer(start: data, count: Int(packet.pointee.size))), codec: codec)
        else { return nil }
        let start = Duration.seconds(max(0, seconds))
        let length = FFmpegTimestamp.seconds(packet.pointee.duration, timeBase: timeBase)
            .flatMap { $0 > 0 ? Duration.seconds($0) : nil } ?? defaultCueDuration
        return SubtitleCue(start: start, end: start + length, text: text)
    }
}

/// Collects the subtitles of a stream from the packets the segment muxer reads anyway. The pass over the whole file that
/// `MKVSubtitleReader.read` makes would download the film a second time. Segments are cut ahead of the playhead, so the lines are
/// there in time; a line that began before the place the user jumped to is missed.
///
/// Used from the muxer's queue only.
final class SubtitleHarvester: @unchecked Sendable {
    private let codecs: [Int: String]
    private let store: SubtitleCueStore
    private let changed: @Sendable () -> Void
    private var pending: [Int: [SubtitleCue]] = [:]

    init(streams: [ProbedStream], store: SubtitleCueStore, changed: @escaping @Sendable () -> Void) {
        codecs = Dictionary(uniqueKeysWithValues: streams.filter { MKVSubtitleReader.isTextCodec($0.codec) }.map { ($0.id, $0.codec) })
        self.store = store
        self.changed = changed
    }

    func wants(_ index: Int) -> Bool { codecs[index] != nil }

    func take(_ packet: UnsafeMutablePointer<AVPacket>, timeBase: AVRational) {
        let index = Int(packet.pointee.stream_index)
        guard let codec = codecs[index], let cue = MKVSubtitleReader.cue(from: packet, codec: codec, timeBase: timeBase) else { return }
        pending[index, default: []].append(cue)
    }

    /// Publishes what the last cut found.
    func flush() {
        guard !pending.isEmpty else { return }
        if store.insert(pending) { changed() }
        pending = [:]
    }
}

/// Cue lists the scan has found so far, safe to read from the main actor while the scan writes from its own thread.
final class SubtitleCueStore: @unchecked Sendable {
    private let lock = NSLock()
    private var lists: [Int: SubtitleCueList] = [:]
    private var finished = false

    func update(_ new: [Int: SubtitleCueList]) {
        lock.withLock { lists.merge(new) { _, new in new } }
    }

    /// Adds lines to the lists, skipping the ones already there (a segment can be cut twice). Returns whether any were new.
    func insert(_ found: [Int: [SubtitleCue]]) -> Bool {
        lock.withLock {
            var changed = false
            for (id, cues) in found {
                var all = lists[id]?.cues ?? []
                let count = all.count
                for cue in cues where !all.contains(cue) { all.append(cue) }
                guard all.count > count else { continue }
                lists[id] = SubtitleCueList(all)
                changed = true
            }
            return changed
        }
    }

    func markFinished() { lock.withLock { finished = true } }

    func list(for streamID: Int) -> SubtitleCueList? { lock.withLock { lists[streamID] } }

    /// Whether the pass over the file has ended (a track with no list then really has no cues).
    var isFinished: Bool { lock.withLock { finished } }
}
