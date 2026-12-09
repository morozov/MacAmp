import Foundation

/// A track to report as playing or played.
struct ListenTrack: Equatable, Sendable {
    let artist: String
    let title: String
    /// Length in seconds; 0 when unknown.
    let duration: Double
}

/// A played track, stamped with the time its playback started.
struct Listen: Equatable, Sendable {
    let track: ListenTrack
    let listenedAt: Date
}

/// The state of local-file playback at one moment.
struct PlaybackSample: Equatable, Sendable {
    let trackID: UUID
    let track: ListenTrack
    /// Seconds into the track.
    let position: Double
    let isPlaying: Bool
}

enum ListenEvent: Equatable, Sendable {
    case playingNow(ListenTrack)
    case listen(Listen)
}

/// Turns periodic playback samples into listen events.
///
/// A track counts as a listen once per play, after it has been heard for half its length
/// or for `maxListeningThreshold`, whichever comes first. Tracks of `minListenDuration`
/// or shorter never count as listens. Tracks without an artist or a title are not reported at all.
/// Only time spent playing counts, so pausing and seeking neither add nor remove listening time.
struct ListenTracker {
    static let minListenDuration: Double = 30
    static let maxListeningThreshold: TimeInterval = 240
    /// The longest gap between samples that counts as listening time. A longer
    /// gap means the process was suspended, not that audio played, and adds nothing.
    static let maxSampleInterval: TimeInterval = 5

    private struct Play {
        let trackID: UUID
        var track: ListenTrack
        let startedAt: Date
        var listened: TimeInterval = 0
        var isListen = false
        var position: Double
        var isPlaying: Bool
        var sampledAt: Date
    }

    private var play: Play?

    /// Records `sample`, or the absence of local playback when it is nil, and returns
    /// the events it triggers.
    mutating func observe(_ sample: PlaybackSample?, at now: Date) -> [ListenEvent] {
        guard let sample, Self.isReportable(sample.track) else {
            play = nil
            return []
        }

        if var current = play, !startsNewPlay(sample, current) {
            var events: [ListenEvent] = []
            let interval = now.timeIntervalSince(current.sampledAt)
            if current.isPlaying && sample.isPlaying && interval > 0 && interval <= Self.maxSampleInterval {
                current.listened += interval
            }
            if sample.track != current.track {
                current.track = sample.track
                if !current.isListen {
                    events.append(.playingNow(sample.track))
                }
            }
            current.position = sample.position
            current.isPlaying = sample.isPlaying
            current.sampledAt = now
            if !current.isListen, current.track.duration > Self.minListenDuration,
               current.listened >= min(current.track.duration / 2, Self.maxListeningThreshold) {
                current.isListen = true
                events.append(.listen(Listen(track: current.track, listenedAt: current.startedAt)))
            }
            play = current
            return events
        }

        guard sample.isPlaying else {
            play = nil
            return []
        }
        play = Play(
            trackID: sample.trackID,
            track: sample.track,
            startedAt: now,
            position: sample.position,
            isPlaying: true,
            sampledAt: now
        )
        return [.playingNow(sample.track)]
    }

    /// A different track, or the same track started over after it counted as a listen,
    /// as repeat-one does.
    private func startsNewPlay(_ sample: PlaybackSample, _ current: Play) -> Bool {
        if sample.trackID != current.trackID { return true }
        return current.isListen && sample.position < 5 && sample.position + 1 < current.position
    }

    /// Whether `track` has the artist and title a report needs.
    static func isReportable(_ track: ListenTrack) -> Bool {
        !track.artist.isEmpty && !track.title.isEmpty
    }
}
