import CoreServices
import Foundation

/// FSEvents watcher for a folder tree. Event-driven (no polling); callbacks
/// arrive on the main queue, coalesced by FSEvents' own latency.
final class FileWatcher {
    private var stream: FSEventStreamRef?
    private let handler: ([String], Bool) -> Void

    init?(root: URL, latency: TimeInterval = 0.3, handler: @escaping (_ paths: [String], _ rescan: Bool) -> Void) {
        self.handler = handler
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            guard let info else { return }
            let watcher = Unmanaged<FileWatcher>.fromOpaque(info).takeUnretainedValue()
            let array = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
            // Under a burst of changes FSEvents drops the individual events
            // and asks for a rescan instead.
            let dropped = UInt32(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped)
            let rescan = (0..<count).contains { flags[$0] & dropped != 0 }
            watcher.handler(Array(array.prefix(count)), rescan)
        }
        guard let s = FSEventStreamCreate(nil, callback, &context, [root.path] as CFArray,
                                          FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency,
                                          UInt32(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents)) else { return nil }
        stream = s
        FSEventStreamSetDispatchQueue(s, .main)
        FSEventStreamStart(s)
    }

    deinit {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }
}
