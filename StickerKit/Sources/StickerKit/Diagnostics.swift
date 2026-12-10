import Foundation
import os

/// A size-capped log in the App Group container.
///
/// `devicectl` cannot launch or attach to a Messages extension, so `print`
/// from one goes nowhere reachable. This is how the extension reports what
/// happened: `scripts/device-library.sh pull` brings it back.
///
/// Every process appends to it, so it is trimmed to the newest half whenever
/// it passes `maxBytes`, rather than growing for the life of the install.
public enum Diagnostics {
    private static let lock = OSAllocatedUnfairLock(initialState: ())
    public static let maxBytes = 256 * 1024

    /// Deliberately outside the stickers folder, so the store never sees it.
    public static var fileURL: URL? {
        let fileManager = FileManager.default
        let base = fileManager.containerURL(forSecurityApplicationGroupIdentifier: Identifiers.appGroup)
            ?? fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
        guard let base else { return nil }
        let directory = base.appendingPathComponent("Library/Caches", isDirectory: true)
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("diagnostics.log")
    }

    public static func log(_ message: @autoclosure () -> String, process: String = ProcessInfo.processInfo.processName) {
        guard let url = fileURL else { return }
        append("\(Date().formatted(date: .omitted, time: .standard)) [\(process)] \(message())\n", to: url)
    }

    /// Appends a line, trimming the file first if it is over `limit`.
    static func append(_ line: String, to url: URL, limit: Int = maxBytes) {
        lock.withLock {
            trimIfNeeded(url, limit: limit)
            guard let handle = try? FileHandle(forWritingTo: url) else {
                do { try line.write(to: url, atomically: true, encoding: .utf8) } catch {}
                return
            }
            defer { do { try handle.close() } catch {} }
            do {
                try handle.seekToEnd()
                try handle.write(contentsOf: Data(line.utf8))
            } catch {}
        }
    }

    /// Keeps the newest half, cut at a line boundary.
    private static func trimIfNeeded(_ url: URL, limit: Int) {
        guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size > limit,
              let data = try? Data(contentsOf: url)
        else { return }
        var tail = data.suffix(limit / 2)
        if let newline = tail.firstIndex(of: UInt8(ascii: "\n")) {
            tail = tail[tail.index(after: newline)...]
        }
        do { try Data(tail).write(to: url, options: .atomic) } catch {}
    }

    /// Everything an error can tell us, including the underlying `NSError`
    /// that a `localizedDescription` alone leaves out.
    public static func describe(_ error: Error) -> String {
        let nsError = error as NSError
        var parts = ["\(type(of: error)) \(error)"]
        parts.append("domain=\(nsError.domain) code=\(nsError.code)")
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            parts.append("underlying=\(underlying.domain)/\(underlying.code) \(underlying.localizedDescription)")
        }
        if let path = nsError.userInfo[NSFilePathErrorKey] as? String {
            parts.append("path=\(path)")
        }
        return parts.joined(separator: " | ")
    }
}
