import AVFoundation
import Foundation
import Testing
@testable import MacAmp

/// Exercises the decode-once path end to end: a real file goes through
/// `PlaybackReader` into a real `AVAudioEngine`, and the test checks that the
/// audio arrives at the output, that the analyzer is fed from the same pass,
/// and that the run reports completion.
@Suite("PlaybackReader", .tags(.audio))
struct PlaybackReaderTests {

    /// Write a WAV of a full-scale sine so both the output and the analyzer have
    /// something unambiguous to find.
    private func makeToneFile(seconds: Double, frequency: Double, sampleRate: Double) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("playback-reader-\(UUID().uuidString).wav")
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 2, interleaved: false)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)

        let frames = AVAudioFrameCount(seconds * sampleRate)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        for channel in 0..<2 {
            let data = buffer.floatChannelData![channel]
            let step: Double = 2.0 * Double.pi * frequency / sampleRate
            for i in 0..<Int(frames) {
                let phase: Double = step * Double(i)
                data[i] = Float(0.5 * sin(phase))
            }
        }
        try file.write(from: buffer)
        return url
    }

    @MainActor
    @Test("Decodes into the player and the analyzer feed from one pass")
    func feedsPlayerAndAnalyzer() async throws {
        let sampleRate = 44100.0
        let url = try makeToneFile(seconds: 2.0, frequency: 1000, sampleRate: sampleRate)
        defer { try? FileManager.default.removeItem(at: url) }

        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        engine.attach(player)
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 2, interleaved: false)!
        engine.connect(player, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = 0

        let feed = SpectrumBandFeed()
        let ended = Ended()
        let reader = PlaybackReader(playerNode: player, feed: feed) { _ in
            ended.mark()
        }

        engine.prepare()
        try engine.start()

        let file = try AVAudioFile(forReading: url)
        reader.start(url: url, startFrame: 0, endFrame: file.length, outputFormat: format, seekID: nil)
        player.play()

        // Let the reader prime and the engine render a little.
        try await Task.sleep(nanoseconds: 600_000_000)

        // The analyzer must hold frames for audio near the start of the file,
        // which is the whole point: they exist before that audio is due.
        let deadline = ContinuousClock.now + .seconds(5)
        while feed.frame(at: 0.05) == nil || feed.frame(at: 1.8) == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(feed.frame(at: 1.8) != nil, "analyzer feed has no frame for the last chunk scheduled at start")
        let early = feed.frame(at: 0.05)
        #expect(early != nil, "analyzer feed has no frame for the opening of the file")

        // A 1 kHz tone at twelve bands per octave from bin 1 lands around band
        // 24, and must dominate the bands well away from it.
        if let early {
            #expect(early.count == SpectrumBandAnalyzer.bandCount)
            let peakBand = (early.enumerated().max { $0.element < $1.element })?.offset ?? -1
            #expect((20...29).contains(peakBand), "1 kHz peaked at band \(peakBand)")
            #expect(early[70] < early[peakBand], "high bands should be quiet for a pure tone")
        }

        // Playback actually advanced, so the buffers really were scheduled.
        #expect(player.isPlaying)
        if let nodeTime = player.lastRenderTime, let playerTime = player.playerTime(forNodeTime: nodeTime) {
            #expect(playerTime.sampleTime > 0, "player rendered no frames")
        }

        player.stop()
        engine.stop()
    }

    @MainActor
    @Test("Reports completion at the end of a run")
    func reportsCompletion() async throws {
        let sampleRate = 44100.0
        let url = try makeToneFile(seconds: 0.4, frequency: 440, sampleRate: sampleRate)
        defer { try? FileManager.default.removeItem(at: url) }

        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        engine.attach(player)
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 2, interleaved: false)!
        engine.connect(player, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = 0

        let feed = SpectrumBandFeed()
        let ended = Ended()
        let reader = PlaybackReader(playerNode: player, feed: feed) { _ in
            ended.mark()
        }

        engine.prepare()
        try engine.start()
        let file = try AVAudioFile(forReading: url)
        reader.start(url: url, startFrame: 0, endFrame: file.length, outputFormat: format, seekID: nil)
        player.play()

        var waited = 0
        while !ended.value && waited < 40 {
            try await Task.sleep(nanoseconds: 100_000_000)
            waited += 1
        }
        #expect(ended.value, "completion never fired for a 0.4 s file")

        player.stop()
        engine.stop()
    }

    @MainActor
    @Test("Converts when the file rate differs from the graph rate")
    func convertsMismatchedRate() async throws {
        // The graph runs at the output device's rate, so a file recorded at a
        // different one has to be converted on the way to the player.
        let url = try makeToneFile(seconds: 1.0, frequency: 1000, sampleRate: 22050)
        defer { try? FileManager.default.removeItem(at: url) }

        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        engine.attach(player)
        let graphFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44100, channels: 2, interleaved: false)!
        engine.connect(player, to: engine.mainMixerNode, format: graphFormat)
        engine.mainMixerNode.outputVolume = 0

        let feed = SpectrumBandFeed()
        let reader = PlaybackReader(playerNode: player, feed: feed) { _ in }

        engine.prepare()
        try engine.start()
        let file = try AVAudioFile(forReading: url)
        reader.start(url: url, startFrame: 0, endFrame: file.length, outputFormat: graphFormat, seekID: nil)
        player.play()

        try await Task.sleep(nanoseconds: 500_000_000)

        #expect(feed.frame(at: 0.05) != nil, "no analyzer frames for a resampled file")
        if let nodeTime = player.lastRenderTime, let playerTime = player.playerTime(forNodeTime: nodeTime) {
            #expect(playerTime.sampleTime > 0, "resampled audio never reached the player")
        }

        player.stop()
        engine.stop()
    }

    @MainActor
    @Test("Analysis keeps a bounded backlog and skips abandoned runs")
    func analysisBacklogIsBounded() async throws {
        let sampleRate = 44100.0
        let url = try makeToneFile(seconds: 10.0, frequency: 440, sampleRate: sampleRate)
        defer { try? FileManager.default.removeItem(at: url) }

        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        engine.attach(player)
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 2, interleaved: false)!
        engine.connect(player, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = 0
        engine.prepare()
        try engine.start()
        defer { engine.stop() }

        let reader = PlaybackReader(playerNode: player, feed: SpectrumBandFeed()) { _ in }
        let gate = DispatchSemaphore(value: 0)
        let jobs = Counter()
        reader.beforeAnalysisForTesting = {
            jobs.increment()
            gate.wait()
        }
        let file = try AVAudioFile(forReading: url)
        reader.start(url: url, startFrame: 0, endFrame: file.length, outputFormat: format, seekID: nil)
        // Playing consumes chunks, so more are scheduled than analysis admits.
        player.play()
        try await Task.sleep(nanoseconds: 1_500_000_000)
        #expect(reader.scheduledChunkCountForTesting > PlaybackReader.maxPendingAnalyses)

        reader.stop()
        for _ in 0..<reader.scheduledChunkCountForTesting { gate.signal() }
        let deadline = ContinuousClock.now + .seconds(5)
        while reader.pendingAnalysisCountForTesting > 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(jobs.value == PlaybackReader.maxPendingAnalyses)
        #expect(reader.analyzedChunkCountForTesting == 0)
    }

    @MainActor
    @Test("A chunk decoded for an abandoned run never reaches the player")
    func abandonedChunkIsDropped() async throws {
        let sampleRate = 44100.0
        let url = try makeToneFile(seconds: 2.0, frequency: 440, sampleRate: sampleRate)
        defer { try? FileManager.default.removeItem(at: url) }

        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        engine.attach(player)
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 2, interleaved: false)!
        engine.connect(player, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = 0
        engine.prepare()
        try engine.start()

        let reader = PlaybackReader(playerNode: player, feed: SpectrumBandFeed()) { _ in }
        // Abandon the run while its first chunk sits decoded but not yet scheduled.
        let once = Ended()
        reader.beforeScheduleForTesting = { [weak reader] in
            guard !once.value else { return }
            once.mark()
            reader?.stop()
        }
        let file = try AVAudioFile(forReading: url)
        reader.start(url: url, startFrame: 0, endFrame: file.length, outputFormat: format, seekID: nil)

        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(once.value, "the hook never ran")
        #expect(reader.scheduledChunkCountForTesting == 0, "a chunk from the abandoned run was scheduled")

        engine.stop()
    }

    @MainActor
    @Test("Once stopped, the reader does not refill a stopped player")
    func stoppedReaderStaysStopped() async throws {
        let sampleRate = 44100.0
        let url = try makeToneFile(seconds: 5.0, frequency: 440, sampleRate: sampleRate)
        defer { try? FileManager.default.removeItem(at: url) }

        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        engine.attach(player)
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 2, interleaved: false)!
        engine.connect(player, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = 0
        engine.prepare()
        try engine.start()

        let reader = PlaybackReader(playerNode: player, feed: SpectrumBandFeed()) { _ in }
        let file = try AVAudioFile(forReading: url)
        reader.start(url: url, startFrame: 0, endFrame: file.length, outputFormat: format, seekID: nil)
        try await Task.sleep(nanoseconds: 300_000_000)
        let primed = reader.scheduledChunkCountForTesting
        #expect(primed > 0)

        // Stopping the player releases every queued chunk, which would otherwise
        // ask the reader for the next one.
        reader.stop()
        player.stop()
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(reader.scheduledChunkCountForTesting == primed, "the reader refilled a stopped player")

        engine.stop()
    }

    @MainActor
    @Test("Stopping playback stops the reader too")
    func stopAudioStopsTheReader() async throws {
        let url = try makeToneFile(seconds: 5.0, frequency: 440, sampleRate: 44100)
        defer { try? FileManager.default.removeItem(at: url) }

        let engine = AudioEngineController(eqNode: AVAudioUnitEQ(numberOfBands: 10), visualizerPipeline: VisualizerPipeline())
        try engine.loadFile(url: url)
        _ = engine.scheduleFrom(time: 0, seekID: nil)
        try await Task.sleep(nanoseconds: 300_000_000)
        let primed = engine.scheduledChunkCountForTesting
        #expect(primed > 0)

        engine.stopAudio()
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(engine.scheduledChunkCountForTesting == primed, "the reader refilled the stopped player")
        engine.shutdown()
    }

    @MainActor
    @Test("Shortening a run cuts the reads at the new end unless they are past it")
    func shortensRun() async throws {
        let sampleRate = 44100.0
        let url = try makeToneFile(seconds: 4.0, frequency: 440, sampleRate: sampleRate)
        defer { try? FileManager.default.removeItem(at: url) }

        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        engine.attach(player)
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 2, interleaved: false)!
        engine.connect(player, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = 0

        let reader = PlaybackReader(playerNode: player, feed: SpectrumBandFeed()) { _ in }
        #expect(!reader.shortenRun(to: 1000), "a reader with no run accepted a new end")

        let file = try AVAudioFile(forReading: url)
        reader.start(url: url, startFrame: 0, endFrame: file.length, outputFormat: format, seekID: nil)
        let primedEnd = reader.scheduledSnapshotForTesting().sourceEnd
        #expect(primedEnd == AVAudioFramePosition(3.0 * sampleRate))

        let newEnd = AVAudioFramePosition(3.25 * sampleRate)
        #expect(!reader.shortenRun(to: AVAudioFramePosition(2.0 * sampleRate)), "accepted an end inside scheduled audio")
        #expect(!reader.shortenRun(to: primedEnd), "accepted an end at the last scheduled frame")
        #expect(!reader.shortenRun(to: file.length + 1), "accepted an end past the run")
        #expect(reader.shortenRun(to: newEnd))
        #expect(reader.shortenRun(to: newEnd), "rejected the end the run already has")
        #expect(!reader.shortenRun(to: AVAudioFramePosition(3.5 * sampleRate)), "lengthened a shortened run")

        engine.prepare()
        try engine.start()
        player.play()
        let deadline = ContinuousClock.now + .seconds(5)
        var scheduled = reader.scheduledSnapshotForTesting()
        while scheduled.sourceEnd < newEnd, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
            scheduled = reader.scheduledSnapshotForTesting()
        }
        #expect(scheduled.sourceEnd == newEnd)
        #expect(scheduled.chunks == 7)
        #expect(reader.shortenRun(to: newEnd), "rejected the end the run already scheduled")
        #expect(!reader.shortenRun(to: AVAudioFramePosition(3.1 * sampleRate)))

        player.stop()
        engine.stop()
    }

    @Test("A seek drops frames staged for the abandoned position")
    func resetDropsStaleFrames() {
        let feed = SpectrumBandFeed()
        let stale = feed.currentGeneration
        let bands = [Float](repeating: 42, count: SpectrumBandAnalyzer.bandCount)

        feed.append(bands, at: 10.0, generation: stale)
        #expect(feed.frame(at: 10.0) != nil)

        let fresh = feed.reset()
        #expect(feed.frame(at: 10.0) == nil, "reset kept frames from before the seek")

        feed.append(bands, at: 10.0, generation: stale)
        #expect(feed.frame(at: 10.0) == nil, "a frame from the abandoned position was accepted")

        feed.append(bands, at: 10.0, generation: fresh)
        #expect(feed.frame(at: 10.0) != nil, "a frame for the new position was rejected")
    }

    @Test("Frames outside the tolerance are not offered")
    func toleranceBounds() {
        let feed = SpectrumBandFeed()
        let generation = feed.currentGeneration
        feed.append([Float](repeating: 7, count: SpectrumBandAnalyzer.bandCount), at: 5.0, generation: generation)

        #expect(feed.frame(at: 5.0) != nil)
        #expect(feed.frame(at: 5.2) != nil)
        #expect(feed.frame(at: 9.0) == nil, "a frame four seconds away was offered as current")
    }
}

/// Records a completion callback arriving from a background queue.
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

private final class Ended: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false

    func mark() {
        lock.lock()
        fired = true
        lock.unlock()
    }

    var value: Bool {
        lock.lock()
        defer { lock.unlock() }
        return fired
    }
}
