import AppKit
import ScriptingBridge

enum SpotifyError: Error {
    case automationDenied, unavailable
}

// Scripting Bridge installs these Objective-C accessors from Spotify's dictionary.
@objc private protocol SpotifyProperties {
    @objc optional var playerState: Int { get }
    @objc optional var playerPosition: Double { get }
    @objc optional var currentTrack: SBObject? { get }
    @objc optional var soundVolume: Int { get }
    @objc optional func setSoundVolume(_ volume: Int)
}

@objc private protocol SpotifyTrackProperties {
    @objc optional var spotifyUrl: String? { get }
    @objc optional var duration: Int { get }
}

extension SBApplication: SpotifyProperties {}
extension SBObject: SpotifyTrackProperties {}

final class Spotify: NSObject, SBApplicationDelegate {
    static let bundleID = "com.spotify.client"
    private static let playing = 0x6B505350 // 'kPSP' in Spotify.sdef
    private var connection: (pid: pid_t, app: SBApplication)?
    private var lastError: Int?
    private var playbackClock = PlaybackClock()

    private var runningApp: NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID).first
    }

    var isRunning: Bool {
        guard runningApp != nil else {
            disconnect()
            return false
        }
        return true
    }

    func disconnect() {
        connection = nil
        playbackClock = PlaybackClock()
    }

    func playback(checkSavedVolume: Bool) throws -> Playback {
        let app = try target()
        let playing = try isPlaying(app)
        let track = try currentTrack(app)
        let uri = try trackURI(track)
        let ad = uri.hasPrefix("spotify:ad:")
        var reportedRemaining: TimeInterval?
        if playing, !uri.isEmpty, !ad, let track,
           let duration = try missingTrackAllowed({ track.duration }), duration > 0,
           let position = try request({ app.playerPosition }), position.isFinite, position >= 0 {
            reportedRemaining = max(0, Double(duration) / 1000 - position)
        }
        let remaining = playbackClock.remaining(
            uri: uri, reported: reportedRemaining, now: ProcessInfo.processInfo.systemUptime
        )
        let nearEnd = remaining.map { $0 <= Playback.transitionLead } ?? false
        let volume = ad || checkSavedVolume || nearEnd ? try readVolume(app) : nil
        return Playback(uri: uri, isPlaying: playing, volume: volume, remaining: remaining)
    }

    func mute(expectedVolume: Int, endingTrack: String?) throws -> Bool {
        let app = try target()
        guard try isPlaying(app) else { return false }
        let uri = try trackURI(currentTrack(app))
        guard uri.hasPrefix("spotify:ad:") || uri == endingTrack,
              try readVolume(app) == expectedVolume else { return false }
        try writeVolume(0, to: app)
        return true
    }

    func restore(_ volume: Int) throws {
        let app = try target()
        guard try readVolume(app) == 0 else { return }
        try writeVolume(volume, to: app)
        // Spotify rounds down some values when reporting the slider position.
        if try readVolume(app) == volume - 1 {
            try writeVolume(min(100, volume + 1), to: app)
        }
    }

    func eventDidFail(_ event: UnsafePointer<AppleEvent>, withError error: any Error) -> Any? {
        lastError = (error as NSError).code
        return nil
    }

    private func target() throws -> SpotifyProperties {
        guard let pid = runningApp?.processIdentifier else { throw SpotifyError.unavailable }
        if let connection, connection.pid == pid { return connection.app }
        // Target this process so a probe cannot relaunch Spotify as it quits.
        guard let app = SBApplication(processIdentifier: pid) else { throw SpotifyError.unavailable }
        app.timeout = 120 // 60 ticks per second
        app.delegate = self
        connection = (pid, app)
        playbackClock = PlaybackClock()
        return app
    }

    private func isPlaying(_ app: SpotifyProperties) throws -> Bool {
        guard let state = try request({ app.playerState }) else { throw SpotifyError.unavailable }
        return state == Self.playing
    }

    private func currentTrack(_ app: SpotifyProperties) throws -> SpotifyTrackProperties? {
        try missingTrackAllowed { app.currentTrack ?? nil }
    }

    private func trackURI(_ track: SpotifyTrackProperties?) throws -> String {
        guard let track else { return "" }
        return try missingTrackAllowed { track.spotifyUrl ?? nil } ?? ""
    }

    private func readVolume(_ app: SpotifyProperties) throws -> Int {
        guard let volume = try request({ app.soundVolume }), (0...100).contains(volume) else {
            throw SpotifyError.unavailable
        }
        return volume
    }

    private func writeVolume(_ volume: Int, to app: SpotifyProperties) throws {
        guard let set = app.setSoundVolume else { throw SpotifyError.unavailable }
        try request { set(volume) }
    }

    private func request<Value>(_ send: () -> Value) throws -> Value {
        lastError = nil
        let result = send()
        if let lastError { throw error(for: lastError) }
        return result
    }

    private func missingTrackAllowed<Value>(_ send: () -> Value?) throws -> Value? {
        lastError = nil
        let result = send()
        guard let lastError else { return result }
        if lastError == -1728 || lastError == -1700 { return nil }
        throw error(for: lastError)
    }

    private func error(for code: Int) -> SpotifyError {
        code == -1743 ? .automationDenied : .unavailable
    }
}
