import AVFoundation
import Foundation
import Testing
@testable import MacAmp

@MainActor
@Suite("Playlist removal during CUE playback", .tags(.audio))
struct PlaylistCueRemovalTests {

    /// Three contiguous 4 s slices of one 12 s file, with `player` paused at
    /// `time` in slice `playing`. `unrelated`, when given, is a non-CUE entry
    /// inserted into the playlist at that index.
    @MainActor
    private struct Fixture {
        let url: URL
        let tracks: [Track]
        let unrelated = Track(url: URL(fileURLWithPath: "/nonexistent/unrelated.mp3"), title: "Unrelated", artist: "", duration: 1)
        let player: AudioPlayer

        init(playing: Int = 0, pausedAt time: Double, unrelatedAt unrelatedIndex: Int? = nil) throws {
            let root = try #require(UnitTestSupport.applicationSupportDirectory)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            url = root.appendingPathComponent("cue-removal-\(UUID().uuidString).wav")
            let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2))
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44100 * 12))
            buffer.frameLength = buffer.frameCapacity
            do {
                let file = try AVAudioFile(forWriting: url, settings: format.settings)
                try file.write(from: buffer)
            }
            let url = url
            tracks = (0..<3).map { index in
                Track(url: url, title: "Track \(index)", artist: "", duration: 4,
                      cueSlice: CueSlice(startTime: Double(index * 4), duration: 4,
                                         cueSheetURL: url.appendingPathExtension("cue"), trackNumber: index + 1))
            }
            player = AudioPlayer()
            var entries = tracks
            if let unrelatedIndex { entries.insert(unrelated, at: unrelatedIndex) }
            entries.forEach(player.playlistController.addTrack)
            player.playTrack(track: tracks[playing])
            player.seek(to: time, resume: false)
            player.engineForTesting.waitForReaderForTesting()
        }

        var scheduledChunks: Int { player.engineForTesting.settledChunkCountForTesting }

        func tearDown() {
            player.stop()
            try? FileManager.default.removeItem(at: url)
        }
    }

    @Test("Removing the slices after the playing one ends the run there without rescheduling")
    func removalEndsRunInPlace() throws {
        let fixture = try Fixture(pausedAt: 0.25)
        defer { fixture.tearDown() }
        let player = fixture.player
        let chunks = fixture.scheduledChunks
        #expect(player.engineForTesting.scheduledEndSecondsForTesting == 12)

        player.removeTracks(at: [1, 2])

        #expect(fixture.scheduledChunks == chunks, "the removal rescheduled playback")
        #expect(player.engineForTesting.scheduledEndSecondsForTesting == 4)
        #expect(player.currentTrack == fixture.tracks[0])
        #expect(player.isPaused)
        #expect(player.currentTime == 0.25)
    }

    @Test("Removing the playing slice lets it play to its own end")
    func removingPlayingSlice() throws {
        let fixture = try Fixture(pausedAt: 0.25)
        defer { fixture.tearDown() }
        let player = fixture.player
        let chunks = fixture.scheduledChunks

        player.removeTracks(at: [0, 1, 2])

        #expect(fixture.scheduledChunks == chunks, "the removal rescheduled playback")
        #expect(player.engineForTesting.scheduledEndSecondsForTesting == 4)
        #expect(player.currentTrack == fixture.tracks[0])
        #expect(player.playlist.isEmpty)
    }

    @Test("Clearing and cropping end the run at the playing slice")
    func clearAndCrop() throws {
        for edit in ["clear", "crop"] {
            let fixture = try Fixture(pausedAt: 0.25)
            defer { fixture.tearDown() }
            let player = fixture.player
            let chunks = fixture.scheduledChunks

            if edit == "clear" {
                player.clearPlaylist()
            } else {
                player.replacePlaylist(with: [fixture.tracks[0], fixture.tracks[2]])
            }

            #expect(fixture.scheduledChunks == chunks, "\(edit) rescheduled playback")
            #expect(player.engineForTesting.scheduledEndSecondsForTesting == 4, "\(edit) kept the old end")
        }
    }

    @Test("Removing a slice that already played leaves playback alone")
    func removingPlayedSlice() throws {
        let fixture = try Fixture(pausedAt: 0.25)
        defer { fixture.tearDown() }
        let player = fixture.player
        player.engineForTesting.onProgressUpdate?(4.5, 0.375)
        #expect(player.currentTrack == fixture.tracks[1])
        let chunks = fixture.scheduledChunks

        player.removeTracks(at: [0])

        #expect(fixture.scheduledChunks == chunks, "the removal rescheduled playback")
        #expect(player.engineForTesting.scheduledEndSecondsForTesting == 12)
        #expect(player.currentTrack == fixture.tracks[1])
    }

    @Test("A new end inside audio already scheduled re-seeks once to the current position")
    func lateRemovalReseeks() throws {
        let fixture = try Fixture(pausedAt: 3.0)
        defer { fixture.tearDown() }
        let player = fixture.player
        let chunks = fixture.scheduledChunks

        player.removeTracks(at: [1, 2])

        #expect(fixture.scheduledChunks == chunks + 2, "expected one re-seek scheduling 3.0–4.0 s")
        #expect(player.engineForTesting.scheduledEndSecondsForTesting == 4)
        #expect(player.currentTrack == fixture.tracks[0])
        #expect(player.isPaused)
        #expect(player.currentTime == 3.0)
    }

    @Test("Removing an entry that joins more slices onto the run leaves playback alone")
    func removalJoiningSlices() throws {
        for edit in ["remove", "crop"] {
            let fixture = try Fixture(pausedAt: 0.25, unrelatedAt: 1)
            defer { fixture.tearDown() }
            let player = fixture.player
            let chunks = fixture.scheduledChunks
            #expect(player.engineForTesting.scheduledEndSecondsForTesting == 4)

            if edit == "remove" {
                player.removeTracks(at: [1])
            } else {
                player.replacePlaylist(with: fixture.tracks)
            }

            #expect(fixture.scheduledChunks == chunks, "\(edit) rescheduled playback")
            #expect(player.engineForTesting.scheduledEndSecondsForTesting == 4, "\(edit) moved the end")
            #expect(player.currentTime == 0.25)
        }
    }

    @Test("Clearing while the last slice plays leaves playback alone after its end is scheduled")
    func clearDuringLastSlice() throws {
        let fixture = try Fixture(playing: 2, pausedAt: 1.5)
        defer { fixture.tearDown() }
        let player = fixture.player
        let chunks = fixture.scheduledChunks
        #expect(player.engineForTesting.scheduledEndSecondsForTesting == 12)

        player.clearPlaylist()

        #expect(fixture.scheduledChunks == chunks, "the clear rescheduled playback")
        #expect(player.engineForTesting.scheduledEndSecondsForTesting == 12)
        #expect(player.currentTime == 1.5)
    }

    @Test("A removed playing slice plays to its end, then the first remaining entry starts")
    func completionAfterRemovingPlayingSlice() async throws {
        let fixture = try Fixture(pausedAt: 0.25)
        defer { fixture.tearDown() }
        let player = fixture.player
        let chunks = fixture.scheduledChunks

        player.removeTracks(at: [0])
        #expect(fixture.scheduledChunks == chunks, "the removal rescheduled playback")
        #expect(player.engineForTesting.scheduledEndSecondsForTesting == 4)

        player.play()
        let deadline = ContinuousClock.now + .seconds(8)
        while player.currentTrack == fixture.tracks[0], ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(player.currentTrack == fixture.tracks[1])
    }
}
