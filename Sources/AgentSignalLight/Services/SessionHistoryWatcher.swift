import Foundation
import CoreServices

/// Observe just the provider's session directories. The callback invalidates
/// local history only. Periodic refresh remains the fallback on other volumes.
final class SessionHistoryWatcher {
    /// A slow initial read or a wait in the shared scan queue must not block
    /// the next isolated edit. Keep adaptive backoff for overlapping writes,
    /// actual read failures and power saving.
    static func refreshDelay(
        proposed: Duration, lowPower: Bool, changesDuringScan: Bool, readFailed: Bool
    ) -> Duration {
        let minimum: Duration = lowPower ? .seconds(5) : .seconds(1)
        guard changesDuringScan || readFailed || lowPower else { return minimum }
        return min(.seconds(15), max(minimum, proposed))
    }

    private final class Callback {
        let changed: @Sendable () -> Void
        init(_ changed: @escaping @Sendable () -> Void) { self.changed = changed }
    }

    private let stream: FSEventStreamRef

    init?(roots: [URL], changed: @escaping @Sendable () -> Void) {
        guard !roots.isEmpty else { return nil }
        let callback = Callback(changed)
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(callback).toOpaque(),
            retain: { pointer in
                guard let pointer else { return nil }
                return UnsafeRawPointer(Unmanaged<Callback>.fromOpaque(pointer).retain().toOpaque())
            },
            release: { pointer in
                if let pointer { Unmanaged<Callback>.fromOpaque(pointer).release() }
            }, copyDescription: nil)
        // Both history readers clone live logs to private snapshots. On APFS
        // the clone can also notify the source path and queue another scan.
        // Exclude our process at the stream, not events with ItemCloned:
        // a subsequent external append can carry that same flag.
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents
            | kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagWatchRoot
            | kFSEventStreamCreateFlagIgnoreSelf)
        let paths = roots.map { $0.standardizedFileURL.path } as CFArray
        // The stream retains the callback via its context until invalidation.
        let created = withExtendedLifetime(callback) {
            FSEventStreamCreate(nil, { _, info, count, rawPaths, flags, _ in
                guard let info else { return }
                let paths = Unmanaged<NSArray>.fromOpaque(rawPaths).takeUnretainedValue()
                for index in 0..<count {
                    let flags = flags[index]
                    let rescan = flags & UInt32(kFSEventStreamEventFlagMustScanSubDirs
                        | kFSEventStreamEventFlagRootChanged) != 0
                    let directoryChange = flags & UInt32(kFSEventStreamEventFlagItemIsDir) != 0 &&
                        flags & UInt32(kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemRenamed) != 0
                    if rescan || directoryChange || (paths[index] as? String)?.hasSuffix(".jsonl") == true {
                        Unmanaged<Callback>.fromOpaque(info).takeUnretainedValue().changed()
                        break
                    }
                }
            }, &context, paths, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.35, flags)
        }
        guard let stream = created else { return nil }
        FSEventStreamSetDispatchQueue(stream, DispatchQueue.main)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return nil
        }
        self.stream = stream
    }

    deinit {
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }
}
