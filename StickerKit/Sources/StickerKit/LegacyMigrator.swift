import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Brings stickers from Stickerclip 1.x into the library.
///
/// 1.x kept stickers in one of two places, both read here:
///
/// - **The Messages extension's own `Documents`.** Every 1.x build wrote here
///   when no iCloud account was signed in, and 1.1.1 (d727147) always did.
///   The extension keeps its bundle ID, so the new extension sees this folder
///   in place.
/// - **The ubiquity container's `Documents`.** Builds from 1a678c2 to 5339999
///   (September and October 2022) wrote there whenever an iCloud account was
///   signed in, and moved the local files there on launch; bc2f63a turned it
///   off. The new library is `Documents/Stickers` in the same container, so
///   those files sit one level up from it.
///
/// Both wrote flat folders of `<name>[-border]-<bytes>.<ext>`, where `<name>`
/// is the pasted file's name or "sticker", `<bytes>` the encoded size, and
/// `<ext>` whatever the pasted type's extension was (`png`, `jpg`, `gif`, and
/// for passed-through originals anything else, `jpeg` or `heic` included).
/// The order was modification date, newest first; tapping a sticker touched
/// it to the top.
///
/// Each file is copied in under a new name, read back and decoded, and only
/// then is the original removed. The new name's ID is a hash of the bytes, so
/// a run interrupted between the copy and the removal finds its copy on the
/// next run and just removes the original: idempotent and resumable. Files
/// that do not decode are left exactly where they are.
public struct LegacyMigrator: Sendable {
    public let store: StickerStore

    public struct Report: Sendable, Equatable {
        public var migrated: [String] = []
        /// Already in the library from an earlier, interrupted run.
        public var alreadyMigrated: [String] = []
        /// Not decodable as an image: left in place.
        public var failed: [String] = []
        /// iCloud has not downloaded them yet: requested, left for next time.
        public var pending: [String] = []

        public var isEmpty: Bool { migrated.isEmpty && alreadyMigrated.isEmpty && failed.isEmpty && pending.isEmpty }
    }

    public init(store: StickerStore) {
        self.store = store
    }

    /// Migrates the loose files in `folder`. Subfolders (the new library
    /// among them) and hidden files are not touched.
    public func migrate(folder: URL) async -> Report {
        var report = Report()
        guard FileManager.default.fileExists(atPath: folder.path) else { return report }
        let keys: [URLResourceKey] = [
            .isDirectoryKey, .contentModificationDateKey, .creationDateKey,
            .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey,
        ]
        let entries: [(URL, URLResourceValues?)]
        do {
            entries = try Coordinated.coordinateReading(folder, options: .immediatelyAvailableMetadataOnly) { folder in
                try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys, options: [])
                    .map { ($0, try? $0.resourceValues(forKeys: Set(keys))) }
            }
        } catch {
            Diagnostics.log("migrator could not list \(folder.path): \(Diagnostics.describe(error))")
            return report
        }

        var known = Set(((try? await store.list())?.stickers ?? []).map(\.id))
        for (url, values) in entries {
            let name = url.lastPathComponent
            if values?.isDirectory == true { continue }
            if name.hasPrefix(".") {
                // An iCloud item not downloaded yet, on systems that use
                // placeholder files.
                if name.hasSuffix(".icloud") {
                    let real = folder.appendingPathComponent(String(name.dropFirst().dropLast(".icloud".count)))
                    requestDownload(real)
                    report.pending.append(real.lastPathComponent)
                }
                continue
            }
            if values?.isUbiquitousItem == true, let status = values?.ubiquitousItemDownloadingStatus,
               status == .notDownloaded {
                requestDownload(url)
                report.pending.append(name)
                continue
            }

            guard let original = try? Coordinated.read(url), ImageCheck.decodes(original),
                  let (data, format) = Self.stickerBytes(from: original)
            else {
                report.failed.append(name)
                continue
            }
            let id = Self.id(for: original)
            let stem = url.deletingPathExtension().lastPathComponent
            do {
                if known.contains(id) {
                    report.alreadyMigrated.append(name)
                } else {
                    let filename = StickerFilename(
                        createdAt: values?.contentModificationDate ?? values?.creationDate ?? .now,
                        id: id,
                        hasBorder: stem.contains("-border"),
                        size: StickerSize.nearest(toLongEdge: ImageCheck.longEdge(of: data) ?? StickerSize.default),
                        format: format
                    )
                    let sticker = try await store.write(data, as: filename)
                    guard let copied = try? Coordinated.read(sticker.url), copied == data, ImageCheck.decodes(copied) else {
                        throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: sticker.url.path])
                    }
                    known.insert(id)
                    report.migrated.append(name)
                }
                try Coordinated.remove(url)
            } catch {
                Diagnostics.log("migrator failed on \(name): \(Diagnostics.describe(error))")
                report.failed.append(name)
            }
        }
        if !report.isEmpty {
            Diagnostics.log(
                "migrated \(report.migrated.count), already \(report.alreadyMigrated.count), "
                    + "failed \(report.failed.count), pending \(report.pending.count) from \(folder.lastPathComponent)"
            )
        }
        return report
    }

    private func requestDownload(_ url: URL) {
        do { try FileManager.default.startDownloadingUbiquitousItem(at: url) }
        catch { Diagnostics.log("download request failed for \(url.lastPathComponent): \(Diagnostics.describe(error))") }
    }

    /// Eight hex digits of the content hash: stable across runs, so the same
    /// original always maps to the same library file.
    static func id(for data: Data) -> String {
        SHA256.hash(data: data).prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    /// The bytes to store: the original when Messages can show it as is,
    /// otherwise (HEIC, WebP, TIFF passed through by 1.x) the first frame
    /// re-encoded as PNG.
    static func stickerBytes(from data: Data) -> (Data, StickerFormat)? {
        if let format = StickerFormat(sniffing: data) { return (data, format) }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return (output as Data, .png)
    }
}
