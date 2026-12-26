import Foundation
import Testing
@testable import NitPicker

/// The captions macOS 27 transcribes from the sound: off unless the user asks, and never over a subtitle.
@MainActor
@Suite struct GeneratedCaptionTests {
    private func subtitle(_ language: String) -> MediaTrack {
        MediaTrack(id: "subtitle-\(language)", kind: .subtitle, language: language, title: nil, codec: nil, channels: nil, isDefault: false, isForced: false, isSpatial: false)
    }

    @Test func areOffByDefaultAndTheSwitchIsRemembered() async {
        let preferences = TestPreferences.make()
        let fake = FakeEngine()
        fake.generatedCaptionsAvailable = true
        let player = PlayerModel(services: .testing(preferences: preferences), engineFactory: { _ in fake })
        defer { player.close() }
        player.open(URL(fileURLWithPath: "/Movies/film.mp4"))
        await waitUntil("playback") { player.state == .playing }
        #expect(player.generatedCaptionsAvailable)
        #expect(!player.showsGeneratedCaptions && !fake.showsGeneratedCaptions)

        player.setShowsGeneratedCaptions(true)
        #expect(fake.showsGeneratedCaptions)
        #expect(preferences.showsGeneratedCaptions)
        let next = PlayerModel(services: .testing(preferences: preferences), engineFactory: { _ in FakeEngine() })
        #expect(next.showsGeneratedCaptions)

        player.setShowsGeneratedCaptions(false)
        #expect(!fake.showsGeneratedCaptions && !preferences.showsGeneratedCaptions)
    }

    @Test func giveWayToASubtitle() async {
        let fake = FakeEngine()
        fake.generatedCaptionsAvailable = true
        fake.subtitleTracks = [subtitle("en")]
        let player = PlayerModel(services: .testing(), engineFactory: { _ in fake })
        defer { player.close() }
        player.open(URL(fileURLWithPath: "/Movies/film.mp4"))
        await waitUntil("playback") { player.state == .playing }
        player.setShowsGeneratedCaptions(true)
        #expect(fake.showsGeneratedCaptions)
        player.selectSubtitle(subtitle("en"))
        #expect(!fake.showsGeneratedCaptions)
        player.selectSubtitle(nil)
        #expect(fake.showsGeneratedCaptions)
    }

    @Test func areOfferedOnlyInTheLanguageBeingSpoken() {
        #expect(AVTrackMapping.generatedCaption(among: ["en-GB"], spokenLanguage: "en") == 0)
        #expect(AVTrackMapping.generatedCaption(among: ["en-GB"], spokenLanguage: "fr") == nil)
        #expect(AVTrackMapping.generatedCaption(among: ["en-GB", "fr-FR"], spokenLanguage: "fr") == 1)
        #expect(AVTrackMapping.generatedCaption(among: ["en-GB"], spokenLanguage: nil) == 0)
        #expect(AVTrackMapping.generatedCaption(among: ["en-GB"], spokenLanguage: "und") == 0)
        #expect(AVTrackMapping.generatedCaption(among: [], spokenLanguage: nil) == nil)
    }

    /// With the real engines. A system that makes no captions (macOS 26, or no speech model) only gets the first half.
    @Test(arguments: [false, true]) func theRealEnginesFollowTheSwitch(remuxed: Bool) async throws {
        let source = try await TestVideo.make(seconds: 6, audioLanguages: ["eng"])
        defer { try? FileManager.default.removeItem(at: source) }
        let url = remuxed ? try MKVFixture.make(from: source) : source
        defer { try? FileManager.default.removeItem(at: url) }
        let engine: any PlaybackEngine = remuxed ? RemuxEngine() : AVFoundationEngine()
        defer { engine.close() }
        func isShowing() -> Bool { (engine as? RemuxEngine)?.isShowingGeneratedCaptions ?? (engine as? AVFoundationEngine)?.isShowingGeneratedCaptions ?? false }

        try await engine.load(url, startAt: nil)
        engine.play()
        try await Task.sleep(for: .seconds(1.5))  // time for the system to pick for itself
        #expect(engine.subtitleTracks.isEmpty, "generated captions aren't listed as a track of the file")
        #expect(!isShowing())

        guard engine.generatedCaptionsAvailable else { return }
        engine.showsGeneratedCaptions = true
        #expect(isShowing())
        engine.showsGeneratedCaptions = false
        try await Task.sleep(for: .milliseconds(500))
        #expect(!isShowing())
    }
}
