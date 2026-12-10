import Foundation

/// The sticker library on disk: one folder of image files, nothing else.
///
/// Every read tolerates what it finds. A file that isn't a sticker is reported
/// in `Listing.skipped`, never thrown on: the previous app force-decoded every
/// file in its folder and one stray file took the extension down.
///
/// All access is coordinated (see `Coordinated`), which is what makes the same
/// store work in an iCloud ubiquity container and in the App Group container.
public actor StickerStore {
    public nonisolated let directory: URL

    public struct Listing: Sendable {
        /// Newest first. Includes iCloud items still downloading
        /// (`isDownloaded == false`).
        public var stickers: [Sticker] = []
        /// Files in the folder that could not be read as stickers.
        public var skipped: [URL] = []

        public var downloadingCount: Int { stickers.count { !$0.isDownloaded } }
    }

    /// Decode results by file identity, so a folder is not re-decoded on
    /// every change notification.
    private var decodeCache: [CacheKey: Bool] = [:]
    private struct CacheKey: Hashable {
        let url: URL
        let size: Int
        let modified: Date?
    }

    public init(directory: URL) {
        self.directory = directory
    }

    // MARK: - Listing

    public func list() throws -> Listing {
        try ensureDirectory()
        let keys: [URLResourceKey] = [
            .isDirectoryKey, .creationDateKey, .contentModificationDateKey, .fileSizeKey,
            .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey,
        ]
        let directory = directory
        let entries: [(URL, URLResourceValues?)] = try Coordinated.coordinateReading(
            directory, options: .immediatelyAvailableMetadataOnly
        ) { directory in
            try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys, options: [])
                .map { ($0, try? $0.resourceValues(forKeys: Set(keys))) }
        }

        var listing = Listing()
        var toDownload: [URL] = []
        for (url, values) in entries {
            if values?.isDirectory == true { continue }
            let name = url.lastPathComponent

            // Before iOS 17 an iCloud item not yet downloaded appears as a
            // hidden ".<name>.icloud" placeholder.
            if name.hasPrefix("."), name.hasSuffix(".icloud") {
                let realName = String(name.dropFirst().dropLast(".icloud".count))
                let realURL = directory.appendingPathComponent(realName)
                if let sticker = Self.sticker(at: realURL, fallbackDate: values?.creationDate, isDownloaded: false) {
                    listing.stickers.append(sticker)
                    toDownload.append(realURL)
                }
                continue
            }
            if name.hasPrefix(".") { continue }

            let isDownloaded: Bool
            if values?.isUbiquitousItem == true, let status = values?.ubiquitousItemDownloadingStatus {
                isDownloaded = status == .current || status == .downloaded
            } else {
                isDownloaded = true
            }

            let fallbackDate = values?.creationDate ?? values?.contentModificationDate
            guard let sticker = Self.sticker(at: url, fallbackDate: fallbackDate, isDownloaded: isDownloaded) else {
                listing.skipped.append(url)
                continue
            }
            if !isDownloaded {
                listing.stickers.append(sticker)
                toDownload.append(url)
                continue
            }
            if decodes(url, size: values?.fileSize ?? -1, modified: values?.contentModificationDate) {
                listing.stickers.append(sticker)
            } else {
                listing.skipped.append(url)
            }
        }
        listing.stickers.sort { ($0.createdAt, $0.id) > ($1.createdAt, $1.id) }
        listing.skipped.sort { $0.lastPathComponent < $1.lastPathComponent }

        for url in toDownload {
            do { try FileManager.default.startDownloadingUbiquitousItem(at: url) }
            catch { Diagnostics.log("download request failed for \(url.lastPathComponent): \(Diagnostics.describe(error))") }
        }
        return listing
    }

    private func decodes(_ url: URL, size: Int, modified: Date?) -> Bool {
        let key = CacheKey(url: url, size: size, modified: modified)
        if let cached = decodeCache[key] { return cached }
        let result = size != 0 && ImageCheck.decodes(fileAt: url)
        decodeCache[key] = result
        return result
    }

    /// True when a sticker with this ID is in the folder, in any format.
    public func contains(id: String) throws -> Bool {
        try list().stickers.contains { $0.id == id }
    }

    // MARK: - Writing

    /// Writes already-rendered sticker bytes under a fresh name.
    @discardableResult
    public func add(_ data: Data, format: StickerFormat, hasBorder: Bool, size: Int, createdAt: Date = .now) throws -> Sticker {
        try ensureDirectory()
        // Random IDs make a clash a one-in-four-billion event per second, but
        // two adds in the same second must never overwrite each other.
        var name = StickerFilename.make(hasBorder: hasBorder, size: size, format: format, createdAt: createdAt)
        while FileManager.default.fileExists(atPath: directory.appendingPathComponent(name.string).path) {
            name = StickerFilename.make(hasBorder: hasBorder, size: size, format: format, createdAt: createdAt)
        }
        return try write(data, as: name)
    }

    /// Writes bytes under a given name, replacing any file of that name.
    /// The migrator uses this with deterministic names so a re-run lands on
    /// the same file rather than duplicating it.
    @discardableResult
    public func write(_ data: Data, as name: StickerFilename) throws -> Sticker {
        try ensureDirectory()
        let url = directory.appendingPathComponent(name.string)
        try Coordinated.write(data, to: url)
        return Sticker(name, at: url)
    }

    public func remove(_ sticker: Sticker) throws {
        try Coordinated.remove(sticker.url)
        decodeCache = decodeCache.filter { $0.key.url != sticker.url }
    }

    // MARK: - Absorbing another folder

    public struct MergeReport: Sendable, Equatable {
        public var moved: [String] = []
        /// Same name already here with the same bytes: the local copy was dropped.
        public var duplicates: [String] = []
        /// Same name here with different bytes: moved under a new ID.
        public var renamed: [String] = []
        /// Not stickers, or not decodable: left where they were.
        public var leftBehind: [URL] = []
    }

    /// Moves every sticker in `source` into this store and removes it from
    /// `source`. Used once an iCloud account appears, to carry the stickers
    /// made while signed out into the container. Idempotent: a second run
    /// finds nothing left to move. Files are copied with a coordinated write
    /// and verified before the original is removed.
    public func absorb(contentsOf source: URL) throws -> MergeReport {
        var report = MergeReport()
        guard source.standardizedFileURL != directory.standardizedFileURL,
              FileManager.default.fileExists(atPath: source.path) else { return report }
        try ensureDirectory()

        let files = try FileManager.default.contentsOfDirectory(
            at: source, includingPropertiesForKeys: [.isDirectoryKey, .creationDateKey], options: [.skipsHiddenFiles]
        )
        for file in files {
            let values = try? file.resourceValues(forKeys: [.isDirectoryKey, .creationDateKey])
            if values?.isDirectory == true { continue }
            guard let data = try? Data(contentsOf: file), ImageCheck.decodes(data),
                  let sticker = Self.sticker(at: file, fallbackDate: values?.creationDate, isDownloaded: true)
            else {
                report.leftBehind.append(file)
                continue
            }
            let name = file.lastPathComponent
            let destination = directory.appendingPathComponent(name)
            do {
                if FileManager.default.fileExists(atPath: destination.path) {
                    if (try? Coordinated.read(destination)) == data {
                        report.duplicates.append(name)
                    } else {
                        let renamed = StickerFilename.make(
                            hasBorder: sticker.hasBorder, size: sticker.size, format: sticker.format,
                            createdAt: sticker.createdAt
                        )
                        try verifiedWrite(data, to: directory.appendingPathComponent(renamed.string))
                        report.renamed.append(name)
                    }
                } else {
                    try verifiedWrite(data, to: destination)
                    report.moved.append(name)
                }
                try FileManager.default.removeItem(at: file)
            } catch {
                Diagnostics.log("absorb failed for \(name): \(Diagnostics.describe(error))")
                report.leftBehind.append(file)
            }
        }
        return report
    }

    private func verifiedWrite(_ data: Data, to url: URL) throws {
        try Coordinated.write(data, to: url)
        guard try Coordinated.read(url) == data else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
        }
    }

    // MARK: - Reading

    /// A sticker for a file, or nil if the name is not one we show. Says
    /// nothing about whether the bytes decode; `list()` checks that.
    ///
    /// Names in the current format carry their own metadata. Names from the
    /// old app (`sticker-border-371011.png`) are still listed, from file dates,
    /// in case one lands here by hand.
    static func sticker(at url: URL, fallbackDate: Date?, isDownloaded: Bool = true) -> Sticker? {
        let name = url.lastPathComponent
        if let parsed = StickerFilename(parsing: name) {
            return Sticker(parsed, at: url, isDownloaded: isDownloaded)
        }
        guard let format = StickerFormat(fileExtension: url.pathExtension) else { return nil }
        let stem = url.deletingPathExtension().lastPathComponent
        return Sticker(
            id: stem,
            url: url,
            createdAt: fallbackDate ?? .distantPast,
            hasBorder: stem.contains("-border"),
            size: StickerSize.default,
            format: format,
            isDownloaded: isDownloaded
        )
    }

    private func ensureDirectory() throws {
        guard !FileManager.default.fileExists(atPath: directory.path) else { return }
        try Coordinated.createDirectory(directory)
    }
}

extension Sticker {
    init(_ name: StickerFilename, at url: URL, isDownloaded: Bool = true) {
        self.init(
            id: name.id,
            url: url,
            createdAt: name.createdAt,
            hasBorder: name.hasBorder,
            size: name.size,
            format: name.format,
            isDownloaded: isDownloaded
        )
    }
}
