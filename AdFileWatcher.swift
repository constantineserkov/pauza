import CoreServices
import Foundation

// Wake the playback probe when Spotify updates its local ad state.
final class AdFileWatcher {
    private var stream: FSEventStreamRef?
    private let onChange: () -> Void

    init(onChange: @escaping () -> Void) {
        self.onChange = onChange
    }

    func start() {
        guard stream == nil else { return }
        let users = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Spotify/Users", isDirectory: true)
        guard FileManager.default.fileExists(atPath: users.path) else { return }

        var context = FSEventStreamContext()
        context.info = Unmanaged.passUnretained(self).toOpaque()
        let flags = kFSEventStreamCreateFlagUseCFTypes |
            kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer
        guard let next = FSEventStreamCreate(nil, { _, info, _, paths, _, _ in
            guard let info,
                  let changed = Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as? [String],
                  changed.contains(where: { $0.hasSuffix("/ad-state-storage.bnk") }) else { return }
            Unmanaged<AdFileWatcher>.fromOpaque(info).takeUnretainedValue().onChange()
        }, &context, [users.path] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.04, FSEventStreamCreateFlags(flags)) else { return }

        FSEventStreamSetDispatchQueue(next, .main)
        if FSEventStreamStart(next) {
            stream = next
        } else {
            FSEventStreamInvalidate(next)
            FSEventStreamRelease(next)
        }
    }

    func stop() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }

    deinit { stop() }
}
