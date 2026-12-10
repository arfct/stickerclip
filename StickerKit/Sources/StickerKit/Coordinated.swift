import Foundation
import ImageIO

/// File access through `NSFileCoordinator`.
///
/// A ubiquity container cannot be read with plain `FileManager` calls:
/// on device, `contentsOfDirectory` on its `Documents` fails with POSIX 11,
/// "Resource deadlock avoided", and an item iCloud has not downloaded yet has
/// no bytes to read. Coordinated access is the file-presenter contract iCloud
/// expects. It costs nothing measurable on a local folder, so the store uses
/// it everywhere rather than branching on where the library lives, and the
/// same code runs in unit tests against a temp directory.
public enum Coordinated {
    public static func read(_ url: URL) throws -> Data {
        try coordinateReading(url, options: []) { try Data(contentsOf: $0) }
    }

    /// Runs `body` while holding a coordinated read on `url`. For a folder
    /// this covers everything inside it, so one call can list and inspect.
    public static func coordinateReading<T>(
        _ url: URL, options: NSFileCoordinator.ReadingOptions, _ body: (URL) throws -> T
    ) throws -> T {
        var coordinationError: NSError?
        var result: Result<T, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: options, error: &coordinationError) { url in
            result = Result { try body(url) }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: url.path]) }
        return try result.get()
    }

    public static func write(_ data: Data, to url: URL) throws {
        try coordinateWriting(url, options: .forReplacing) { try data.write(to: $0, options: .atomic) }
    }

    public static func remove(_ url: URL) throws {
        try coordinateWriting(url, options: .forDeleting) { try FileManager.default.removeItem(at: $0) }
    }

    public static func createDirectory(_ url: URL) throws {
        try coordinateWriting(url, options: []) {
            try FileManager.default.createDirectory(at: $0, withIntermediateDirectories: true)
        }
    }

    public static func coordinateWriting<T>(
        _ url: URL, options: NSFileCoordinator.WritingOptions, _ body: (URL) throws -> T
    ) throws -> T {
        var coordinationError: NSError?
        var result: Result<T, Error>?
        NSFileCoordinator().coordinate(writingItemAt: url, options: options, error: &coordinationError) { url in
            result = Result { try body(url) }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path]) }
        return try result.get()
    }
}

/// Whether bytes or a file really are an image, as opposed to a file with an
/// image's name. A 0-byte or truncated file passes an extension check and
/// then shows as a blank cell, or worse, lets a migrator delete the original
/// of a copy that never decoded.
public enum ImageCheck {
    public static func decodes(_ data: Data) -> Bool {
        guard hasCompleteTrailer(head: data.prefix(8), tail: data.suffix(16)),
              let source = CGImageSourceCreateWithData(data as CFData, nil)
        else { return false }
        return decodes(source)
    }

    public static func decodes(fileAt url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: 8)) ?? Data()
        let end = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: end > 16 ? end - 16 : 0)
        let tail = (try? handle.readToEnd()) ?? Data()
        guard hasCompleteTrailer(head: head, tail: tail),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil)
        else { return false }
        return decodes(source)
    }

    /// ImageIO happily decodes the first half of a PNG, JPEG or GIF, so a
    /// file cut short by a failed copy or sync would pass. These formats end
    /// with a fixed marker; check for it. Other formats are left to ImageIO.
    static func hasCompleteTrailer(head: Data, tail: Data) -> Bool {
        let head = [UInt8](head), tail = [UInt8](tail)
        guard !head.isEmpty else { return false }
        if head.starts(with: [0x89, 0x50, 0x4E, 0x47]) {
            // IEND chunk type followed by its CRC.
            return tail.count >= 8 && Array(tail.suffix(8).prefix(4)) == [0x49, 0x45, 0x4E, 0x44]
        }
        if head.starts(with: [0xFF, 0xD8]) {
            // EOI, allowing trailing padding some encoders add.
            let trimmed = Array(tail.reversed().drop { $0 == 0x00 }.reversed())
            return trimmed.count >= 2 && Array(trimmed.suffix(2)) == [0xFF, 0xD9]
        }
        if head.starts(with: [0x47, 0x49, 0x46]) { return tail.last == 0x3B }
        return true
    }

    /// Header and first frame, not the whole image: listing a folder of
    /// stickers does this for every file.
    static func decodes(_ source: CGImageSource) -> Bool {
        guard CGImageSourceGetStatus(source) == .statusComplete, CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 0
        else { return false }
        // A small thumbnail forces a real decode of the first frame; a
        // truncated file passes every header check and fails only here.
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 16,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) != nil else { return false }
        return CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete
    }

    /// Long edge in pixels, or nil when the data is not an image.
    public static func longEdge(of data: Data) -> Int? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int
        else { return nil }
        return max(width, height)
    }

    public static func frameCount(of data: Data) -> Int {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return 0 }
        return CGImageSourceGetCount(source)
    }
}
