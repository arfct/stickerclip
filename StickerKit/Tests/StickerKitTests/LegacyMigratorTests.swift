import Foundation
import Testing
@testable import StickerKit

/// P0-3: stickers from 1.x, from both places 1.x kept them.
struct LegacyMigratorTests {
    /// A folder laid out the way 1.x wrote it: `<name>[-border]-<bytes>.<ext>`.
    func legacyFolder() throws -> (URL, [String: Data]) {
        let folder = Fixture.temporaryDirectory("Legacy")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let png = Fixture.png(color: .red)
        let jpeg = Fixture.image(width: 300, height: 200, alpha: false).jpegData(compressionQuality: 0.8)!
        let gif = Fixture.animation(.gif, edge: 100)
        var files = [
            "sticker-border-\(png.count).png": png,
            "IMG_0042-\(jpeg.count).jpeg": jpeg,
            "party-\(gif.count).gif": gif,
        ]
        if let heic = Fixture.heic() { files["photo-\(heic.count).heic"] = heic }
        for (name, data) in files { try data.write(to: folder.appendingPathComponent(name)) }
        return (folder, files)
    }

    @Test func migratesTheExtensionsOwnDocuments() async throws {
        let (folder, files) = try legacyFolder()
        let store = StickerStore(directory: Fixture.temporaryDirectory("Library"))
        let report = await LegacyMigrator(store: store).migrate(folder: folder)

        #expect(Set(report.migrated) == Set(files.keys))
        #expect(report.failed.isEmpty)
        let stickers = try await store.list().stickers
        #expect(stickers.count == files.count)
        #expect(stickers.contains { $0.hasBorder })
        #expect(stickers.contains { $0.format == .gif })
        #expect(stickers.allSatisfy { ImageCheck.decodes(fileAt: $0.url) })
        // Originals removed only once their copies decoded.
        #expect(Fixture.files(in: folder).isEmpty)
    }

    @Test func keepsAnimationAndOrderFromFileDates() async throws {
        let folder = Fixture.temporaryDirectory("Legacy")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let old = folder.appendingPathComponent("old-100.png")
        let new = folder.appendingPathComponent("new-100.png")
        try Fixture.png(color: .red).write(to: old)
        try Fixture.png(color: .blue).write(to: new)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)], ofItemAtPath: old.path)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_660_000_000)], ofItemAtPath: new.path)

        let store = StickerStore(directory: Fixture.temporaryDirectory("Library"))
        _ = await LegacyMigrator(store: store).migrate(folder: folder)
        let stickers = try await store.list().stickers
        #expect(stickers.map(\.createdAt) == [Date(timeIntervalSince1970: 1_660_000_000), Date(timeIntervalSince1970: 1_600_000_000)])
    }

    /// The window of 1.x builds (1a678c2 to 5339999) that wrote into the
    /// ubiquity container's `Documents`, one level above the new library.
    @Test func migratesLooseFilesInTheCloudDocumentsAndLeavesTheLibraryAlone() async throws {
        let root = Fixture.temporaryDirectory("Cloud")
        let location = LibraryLocation.iCloud(root)
        #expect(location.prepare())
        let documents = try #require(location.legacyCloudDocuments)
        let png = Fixture.png(color: .green)
        try png.write(to: documents.appendingPathComponent("sticker-border-\(png.count).png"))

        let store = StickerStore(directory: location.stickersDirectory)
        let existing = try await store.add(Fixture.png(color: .blue), format: .png, hasBorder: false, size: 300)
        let report = await LegacyMigrator(store: store).migrate(folder: documents)

        #expect(report.migrated.count == 1)
        #expect(try await store.list().stickers.count == 2)
        #expect(try await store.list().stickers.contains(existing))
        #expect(Fixture.files(in: documents) == ["Stickers"])
    }

    @Test func runningTwiceChangesNothing() async throws {
        let (folder, files) = try legacyFolder()
        let store = StickerStore(directory: Fixture.temporaryDirectory("Library"))
        _ = await LegacyMigrator(store: store).migrate(folder: folder)
        let second = await LegacyMigrator(store: store).migrate(folder: folder)
        #expect(second.isEmpty)
        #expect(try await store.list().stickers.count == files.count)
    }

    /// Interrupted between copying and removing the original: the next run
    /// recognises the copy by its content ID and only removes the original.
    @Test func resumesAfterAnInterruptedRunWithoutDuplicating() async throws {
        let (folder, files) = try legacyFolder()
        let store = StickerStore(directory: Fixture.temporaryDirectory("Library"))
        _ = await LegacyMigrator(store: store).migrate(folder: folder)
        // Put the originals back, as if the removals never happened.
        for (name, data) in files { try data.write(to: folder.appendingPathComponent(name)) }

        let report = await LegacyMigrator(store: store).migrate(folder: folder)
        #expect(Set(report.alreadyMigrated) == Set(files.keys))
        #expect(report.migrated.isEmpty)
        #expect(try await store.list().stickers.count == files.count)
        #expect(Fixture.files(in: folder).isEmpty)
    }

    @Test func leavesUndecodableOriginalsInPlace() async throws {
        let folder = Fixture.temporaryDirectory("Legacy")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let empty = folder.appendingPathComponent("sticker-0.png")
        let garbage = folder.appendingPathComponent("sticker-border-12.png")
        try Data().write(to: empty)
        try Data("not an image".utf8).write(to: garbage)

        let store = StickerStore(directory: Fixture.temporaryDirectory("Library"))
        let report = await LegacyMigrator(store: store).migrate(folder: folder)
        #expect(Set(report.failed) == [empty.lastPathComponent, garbage.lastPathComponent])
        #expect(Fixture.files(in: folder).count == 2)
        #expect(try await store.list().stickers.isEmpty)
    }

    @Test func notDownloadedCloudItemsArePendingNotLost() async throws {
        let folder = Fixture.temporaryDirectory("Legacy")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let placeholder = folder.appendingPathComponent(".sticker-border-1234.png.icloud")
        try Data("placeholder".utf8).write(to: placeholder)

        let store = StickerStore(directory: Fixture.temporaryDirectory("Library"))
        let report = await LegacyMigrator(store: store).migrate(folder: folder)
        #expect(report.pending == ["sticker-border-1234.png"])
        #expect(FileManager.default.fileExists(atPath: placeholder.path))
    }

    @Test func missingFolderIsNotAnError() async {
        let store = StickerStore(directory: Fixture.temporaryDirectory("Library"))
        let report = await LegacyMigrator(store: store).migrate(folder: Fixture.temporaryDirectory("Nowhere"))
        #expect(report.isEmpty)
    }
}
