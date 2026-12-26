import Foundation
import Testing
@testable import Halation

@Suite struct StreamLinkTests {
    @Test func readsThePlaylistStremioSaves() throws {
        let link = try #require(StreamLink(playlist: "#EXTM3U\n#EXTINF:0\nhttp://127.0.0.1:11470/0123abcd/2"))
        #expect(link.url.absoluteString == "http://127.0.0.1:11470/0123abcd/2")
        #expect(link.title == nil && link.fallbackTitle == "Stream")
    }

    @Test func takesTheTitleAndTheFirstWebAddress() throws {
        let text = "#EXTM3U\r\n#EXTINF:0,Local\r\n/Movies/a.mkv\r\n#EXTINF:0,My Film\r\nhttps://example.com/a.mkv?token=1\r\nhttps://example.com/b.mkv\r\n"
        let link = try #require(StreamLink(playlist: text))
        #expect(link.url.absoluteString == "https://example.com/a.mkv?token=1" && link.title == "My Film")
        #expect(StreamLink(address: "https://example.com/Some%20Film.2024.mkv")?.fallbackTitle == "Some Film.2024")
    }

    @Test func refusesWhatIsNotOneWebVideo() {
        #expect(StreamLink(playlist: "") == nil)
        #expect(StreamLink(playlist: "#EXTM3U\n/Movies/a.mkv\n") == nil)
        #expect(StreamLink(playlist: "#EXTM3U\nfile:///etc/hosts\n") == nil)
        #expect(StreamLink(playlist: "#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXTINF:6,\nhttps://example.com/1.ts\n") == nil)
    }

    @Test func readsAHalationLink() throws {
        let url = try #require(URL(string: "halation://x-callback-url/play?url=https%3A%2F%2Fexample.com%2Fv%3Fa%3D1%26b%3D2&filename=Film.2024.mkv"))
        let link = try #require(StreamLink(link: url))
        #expect(link.url.absoluteString == "https://example.com/v?a=1&b=2" && link.title == "Film.2024")
        #expect(PlayerModel.canOpen(url))
        for bad in ["halation://x-callback-url/play", "halation://x-callback-url/play?url=file%3A%2F%2F%2Fetc%2Fhosts", "halation://other/play?url=https%3A%2F%2Fa.com",
                    "infuse://x-callback-url/play?url=https%3A%2F%2Fa.com"] {
            #expect(!PlayerModel.canOpen(URL(string: bad)!), "\(bad)")
        }
    }

    @Test func recognisesFormatsByTheirFirstBytes() {
        #expect(StreamFormat(head: [0x1A, 0x45, 0xDF, 0xA3, 0x01]) == .matroska)
        #expect(StreamFormat(head: [0, 0, 0, 0x20] + Array("ftypisom".utf8)) == .mp4)
        #expect(StreamFormat(head: Array("#EXTM3U\n".utf8)) == .hls)
        #expect(StreamFormat(head: Array("RIFF1234AVI ".utf8)) == .other)
        #expect(StreamFormat(head: []) == .other)
    }

    @MainActor @Test func resumePositionsDoNotKeepTheAddress() throws {
        let defaults = throwawayDefaults()
        let store = ResumeStore(defaults: defaults)
        let url = try #require(URL(string: "https://example.com/secret-token/film.mkv?key=secret-token"))
        store.update(url: url, position: 100, duration: 1000)
        #expect(store.record(for: url)?.position == 100)
        #expect(store.record(for: URL(string: "https://example.com/other/film.mkv")!) == nil)
        let saved = try #require(defaults.data(forKey: "resumePositions"))
        #expect(!String(decoding: saved, as: UTF8.self).contains("secret-token"))
    }
}

/// Serves one file from the loopback address the way a streaming server does: ranges, no extension, no useful type.
private struct Remote {
    let server: LoopbackServer
    let url: URL

    init(_ file: URL) async throws {
        let body = try Data(contentsOf: file)
        server = try LoopbackServer { $0 == "video/0" ? HTTPResource(body: body, contentType: "application/octet-stream") : nil }
        url = try await server.start().appendingPathComponent("video/0")
    }
}

@MainActor @Suite(.serialized) struct StreamPlaybackTests {
    private func playlist(_ url: URL) throws -> URL {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("halation-\(UUID().uuidString).m3u")
        try Data("#EXTM3U\n#EXTINF:0\n\(url.absoluteString)".utf8).write(to: file)
        return file
    }

    @Test func playsAnMKVStreamFromAPlaylistWithItsSubtitles() async throws {
        let source = try await TestVideo.make(seconds: 14, fps: 10, audioLanguages: ["eng", "fra"])
        let mkv = try MKVFixture.make(from: source, options: .init(subtitle: ("eng", false)))
        let remote = try await Remote(mkv)
        let m3u = try playlist(remote.url)
        defer { remote.server.stop(); [source, mkv, m3u].forEach { try? FileManager.default.removeItem(at: $0) } }

        let services = PlayerServices.testing()
        let player = PlayerModel(services: services)
        defer { player.close() }
        player.open(m3u)
        await waitUntil("the stream to play", timeout: .seconds(20)) { player.isPlaying && player.currentTime > .milliseconds(300) }
        #expect(player.errorMessage == nil)
        #expect(player.mediaInfo?.engineName == "AVFoundation (remuxed)" && !player.isCompatibilityEngine)
        #expect(player.currentURL == remote.url && player.audioTracks.count == 2)
        #expect((player.mediaInfo?.bitrate ?? 0) > 0, "the size comes from the server")
        #expect(services.recents.entries.isEmpty)

        let track = try #require(player.subtitleTracks.first)
        player.selectSubtitle(track)
        player.pause()
        player.seek(to: .seconds(1), precise: true)
        await waitUntil("the subtitle line", timeout: .seconds(10)) { player.activeSubtitleCues().map(\.text) == ["Hello from the fixture"] }

        // Stills would fetch from all over the stream.
        player.updateScrubPreview(fraction: 0.5)
        #expect(!player.scrubThumbnailsAvailable && player.scrubPreview?.image == nil)
    }

    @Test func playsAnMP4StreamWithoutAnExtension() async throws {
        let source = try await TestVideo.make(seconds: 4)
        let remote = try await Remote(source)
        defer { remote.server.stop(); try? FileManager.default.removeItem(at: source) }
        let player = PlayerModel(services: .testing())
        defer { player.close() }
        player.open(try #require(StreamLink(address: remote.url.absoluteString, title: "Film")))
        await waitUntil("the stream to play", timeout: .seconds(20)) { player.isPlaying && player.currentTime > .milliseconds(300) }
        #expect(player.mediaInfo?.engineName == "AVFoundation" && player.displayTitle == "Film")
    }

    /// Uncompressed audio makes these files bigger than what probing and buffers read ahead (about 17 MB).
    private func bigMKV(withoutCues: Bool = false) async throws -> URL {
        let source = try await TestVideo.make(seconds: 30, fps: 10)
        defer { try? FileManager.default.removeItem(at: source) }
        return try MKVFixture.make(from: source, options: .init(pcmAudio: (language: "eng", channels: 6), withoutCues: withoutCues))
    }

    @Test func aStreamWithoutAnIndexGoesToTheCompatibilityEngine() async throws {
        let mkv = try await bigMKV(withoutCues: true)
        let remote = try await Remote(mkv)
        defer { remote.server.stop(); try? FileManager.default.removeItem(at: mkv) }
        let player = PlayerModel(services: .testing())
        defer { player.close() }
        player.open(try #require(StreamLink(address: remote.url.absoluteString)))
        await waitUntil("libmpv to play it", timeout: .seconds(20)) { player.isCompatibilityEngine && player.currentTime > .milliseconds(300) }
        #expect(player.errorMessage == nil)
    }

    @Test func aStreamOnlyLibmpvCanPlayGoesStraightToIt() async throws {
        let file = try LegacyFixture.makeMPEG4(seconds: 4, container: "mpegts", fileExtension: "ts")
        let remote = try await Remote(file)
        defer { remote.server.stop(); try? FileManager.default.removeItem(at: file) }
        let player = PlayerModel(services: .testing())
        defer { player.close() }
        player.open(try #require(StreamLink(address: remote.url.absoluteString)))
        await waitUntil("libmpv to play it", timeout: .seconds(20)) { player.isCompatibilityEngine && player.currentTime > .milliseconds(300) }
        #expect(player.errorMessage == nil)
    }

    @Test func aDeadLinkSaysSo() async throws {
        let source = try await TestVideo.make(seconds: 1)
        let remote = try await Remote(source)
        defer { remote.server.stop(); try? FileManager.default.removeItem(at: source) }
        let player = PlayerModel(services: .testing())
        defer { player.close() }
        player.open(try #require(StreamLink(address: remote.url.deletingLastPathComponent().appendingPathComponent("gone").absoluteString)))
        await waitUntil("the error", timeout: .seconds(20)) { player.errorMessage != nil }
        #expect(player.errorMessage?.hasPrefix("This stream can't be opened") == true)
    }

    @Test func aPlaylistOfLocalFilesIsRefused() async throws {
        let m3u = try playlist(URL(fileURLWithPath: "/Movies/a.mkv"))
        defer { try? FileManager.default.removeItem(at: m3u) }
        let player = PlayerModel(services: .testing())
        player.open(m3u)
        #expect(player.errorMessage == "This playlist has no web address to play.")
    }

    @Test func aDroppedConnectionFailsTheSegmentInsteadOfShorteningIt() async throws {
        let mkv = try await bigMKV()
        let remote = try await Remote(mkv)
        defer { remote.server.stop(); try? FileManager.default.removeItem(at: mkv) }
        let probe = try await MKVProbe.probe(url: remote.url)
        let segments = SegmentPlanner.plan(keyframes: probe.keyframes, duration: probe.duration, target: .seconds(4))
        let muxer = try await SegmentMuxer.open(
            path: remote.url.mediaPath, video: probe.video[0], audio: probe.audio[0], segments: segments, transcodeAudio: true
        )
        defer { muxer.close() }
        _ = try await muxer.segment(1)
        remote.server.stop()
        let start = ContinuousClock.now
        await #expect(throws: SegmentMuxer.Failure.self) { try await muxer.segment(segments.count - 2) }
        #expect(ContinuousClock.now - start < .seconds(30), "it must give up soon after the reconnects do")
    }
}
