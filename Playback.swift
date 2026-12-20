import Foundation

struct Playback {
    static let transitionLead: TimeInterval = 0.7

    let uri: String
    let isPlaying: Bool
    let volume: Int?
    let remaining: TimeInterval?

    var isAd: Bool { uri.hasPrefix("spotify:ad:") }
}

struct PlaybackClock {
    private var track: (uri: String, reported: TimeInterval, deadline: TimeInterval)?

    mutating func remaining(uri: String, reported: TimeInterval?, now: TimeInterval) -> TimeInterval? {
        guard let reported else {
            track = nil
            return nil
        }

        var remaining = reported
        // Spotify can stop advancing the reported position just before switching tracks.
        // Keep the earlier deadline unless the playhead moves backward.
        if let track, track.uri == uri, reported <= 3, reported <= track.reported + 0.15 {
            remaining = min(reported, max(0, track.deadline - now))
        }
        track = (uri, reported, now + remaining)
        return remaining
    }
}

struct AdMute {
    private(set) var savedVolume: Int?
    private(set) var manuallyUnmuted = false
    private var transition: (uri: String, expires: TimeInterval)?

    var isGuardingTransition: Bool { transition != nil }

    mutating func update(
        _ playback: Playback,
        enabled: Bool,
        guardTransition: Bool,
        now: TimeInterval,
        save: (Int?) -> Void,
        mute: (Int, String?) throws -> Bool,
        restore: (Int) throws -> Void
    ) throws {
        if savedVolume != nil, let volume = playback.volume, volume > 0 {
            clear(save)
            manuallyUnmuted = playback.isAd
        }

        let isContent = !playback.uri.isEmpty && !playback.isAd
        if isContent { manuallyUnmuted = false }

        if enabled, let transition {
            if playback.isAd {
                self.transition = nil
                return
            }
            let atBoundary = playback.uri.isEmpty ||
                (playback.uri == transition.uri && (playback.remaining ?? 0) <= Playback.transitionLead + 0.15)
            if atBoundary, now < transition.expires { return }

            if let volume = savedVolume { try restore(volume) }
            clear(save)
            return
        }

        if !enabled || isContent {
            if let volume = savedVolume {
                try restore(volume)
                clear(save)
            }
        }

        guard enabled, playback.isPlaying, playback.isAd || guardTransition, !manuallyUnmuted,
              savedVolume == nil, let volume = playback.volume, volume > 0 else { return }

        let endingTrack = guardTransition ? playback.uri : nil
        if let endingTrack { transition = (endingTrack, now + 1.4) }
        savedVolume = volume
        save(volume)
        if try !mute(volume, endingTrack) { clear(save) }
    }

    private mutating func clear(_ save: (Int?) -> Void) {
        transition = nil
        savedVolume = nil
        save(nil)
    }

    init(savedVolume: Int?) {
        self.savedVolume = savedVolume
    }
}

struct ProbeSchedule {
    private var boundary: (uri: String, start: TimeInterval, attempted: Bool)?

    mutating func next(after playback: Playback, now: TimeInterval) -> (delay: TimeInterval, guardTransition: Bool) {
        if !playback.isPlaying {
            boundary = nil
            // A slow fallback covers dropped playback notifications.
            return (playback.isAd ? 1 : 20, false)
        }
        if playback.isAd {
            boundary = nil
            return (0.4, false)
        }
        guard let remaining = playback.remaining else { return (1, false) }
        if remaining > Playback.transitionLead + 0.35 {
            boundary = nil
            return (min(4, remaining - Playback.transitionLead - 0.2), false)
        }

        if boundary?.uri != playback.uri { boundary = (playback.uri, now, false) }
        if remaining <= Playback.transitionLead, boundary?.attempted == false {
            boundary?.attempted = true
            return (0.06, true)
        }

        // Some tracks report zero time remaining long before the transition.
        let elapsed = now - (boundary?.start ?? now)
        if elapsed < 1 { return (0.06, false) }
        return (elapsed < 3 ? 0.18 : 1.5, false)
    }
}
