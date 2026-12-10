import Foundation
import Testing
@testable import StickerKit

struct StickerStoreTests {
    let png = Fixture.png()

    func makeStore() -> StickerStore {
        StickerStore(directory: Fixture.temporaryDirectory("StickerStoreTests"))
    }

    @Test func createsItsFolderOnFirstUse() async throws {
        let store = makeStore()
        #expect(!FileManager.default.fileExists(atPath: store.directory.path))
        _ = try await store.list()
        #expect(FileManager.default.fileExists(atPath: store.directory.path))
    }

    @Test func addsListsAndRemoves() async throws {
        let store = makeStore()
        let added = try await store.add(png, format: .png, hasBorder: true, size: 408)

        var listing = try await store.list()
        #expect(listing.stickers == [added])
        #expect(listing.skipped.isEmpty)
        #expect(added.hasBorder)
        #expect(added.size == 408)
        #expect(added.isDownloaded)
        #expect(try Data(contentsOf: added.url) == png)

        try await store.remove(added)
        listing = try await store.list()
        #expect(listing.stickers.isEmpty)
    }

    @Test func listsNewestFirst() async throws {
        let store = makeStore()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let older = try await store.add(png, format: .png, hasBorder: false, size: 408, createdAt: t0)
        let newer = try await store.add(png, format: .png, hasBorder: false, size: 408, createdAt: t0 + 60)
        let listing = try await store.list()
        #expect(listing.stickers.map(\.id) == [newer.id, older.id])
    }

    @Test func skipsFilesThatAreNotStickersInsteadOfFailing() async throws {
        let store = makeStore()
        _ = try await store.list()
        let stray = store.directory.appendingPathComponent("notes.txt")
        try Data("not a sticker".utf8).write(to: stray)
        try FileManager.default.createDirectory(at: store.directory.appendingPathComponent("sub"), withIntermediateDirectories: true)

        let listing = try await store.list()
        #expect(listing.stickers.isEmpty)
        #expect(listing.skipped == [stray])
    }

    /// P2-5: a 0-byte or garbage file with a sticker's name used to be listed
    /// and shown as a blank cell.
    @Test func undecodableFilesAreSkippedNotListed() async throws {
        let store = makeStore()
        _ = try await store.list()
        let empty = store.directory.appendingPathComponent("photo-border-1234.png")
        try Data().write(to: empty)
        let garbage = store.directory.appendingPathComponent("2026-09-19T08-05-11Z-a1b2c3d4-border-408.png")
        try Data("garbage bytes, not a png".utf8).write(to: garbage)
        let truncated = store.directory.appendingPathComponent("2026-09-19T08-05-12Z-a1b2c3d5-300.png")
        try png.prefix(png.count / 2).write(to: truncated)
        let good = try await store.add(png, format: .png, hasBorder: false, size: 300)

        let listing = try await store.list()
        #expect(listing.stickers == [good])
        #expect(Set(listing.skipped.map(\.lastPathComponent)) == [
            empty.lastPathComponent, garbage.lastPathComponent, truncated.lastPathComponent,
        ])
    }

    @Test func listsOldAppFilenamesFromFileDates() async throws {
        let store = makeStore()
        _ = try await store.list()
        let legacy = store.directory.appendingPathComponent("sticker-border-371011.png")
        try png.write(to: legacy)

        let listing = try await store.list()
        let sticker = try #require(listing.stickers.first)
        #expect(sticker.id == "sticker-border-371011")
        #expect(sticker.hasBorder)
        #expect(sticker.format == .png)
        #expect(sticker.size == StickerSize.default)
        #expect(sticker.createdAt > .distantPast)
    }

    /// P1-4, store side: many adds in the same second never overwrite each other.
    @Test func concurrentAddsInTheSameSecondAllLand() async throws {
        let store = makeStore()
        let moment = Date(timeIntervalSince1970: 1_800_000_000)
        let data = png
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0 ..< 40 {
                group.addTask { _ = try await store.add(data, format: .png, hasBorder: false, size: 300, createdAt: moment) }
            }
            try await group.waitForAll()
        }
        #expect(try await store.list().stickers.count == 40)
    }

    @Test func iCloudPlaceholdersAreListedAsDownloading() async throws {
        let store = makeStore()
        _ = try await store.list()
        let name = "2026-09-19T08-05-11Z-a1b2c3d4-border-408.png"
        try Data("placeholder plist".utf8).write(to: store.directory.appendingPathComponent(".\(name).icloud"))

        let listing = try await store.list()
        let sticker = try #require(listing.stickers.first)
        #expect(sticker.id == "a1b2c3d4")
        #expect(sticker.isDownloaded == false)
        #expect(listing.downloadingCount == 1)
        #expect(listing.skipped.isEmpty)
    }
}

/// The one-time move of local stickers into iCloud, against a fake container.
struct StoreMergeTests {
    @Test func movesEveryStickerAndEmptiesTheSource() async throws {
        let local = StickerStore(directory: Fixture.temporaryDirectory("Local"))
        let cloud = StickerStore(directory: Fixture.temporaryDirectory("Cloud"))
        let a = try await local.add(Fixture.png(color: .red), format: .png, hasBorder: true, size: 408)
        let b = try await local.add(Fixture.png(color: .green), format: .png, hasBorder: false, size: 300)

        let report = try await cloud.absorb(contentsOf: local.directory)
        #expect(Set(report.moved) == [a.url.lastPathComponent, b.url.lastPathComponent])
        #expect(Set(try await cloud.list().stickers.map(\.id)) == [a.id, b.id])
        #expect(try await local.list().stickers.isEmpty)

        // Idempotent: nothing left to do the second time.
        let again = try await cloud.absorb(contentsOf: local.directory)
        #expect(again == StickerStore.MergeReport())
    }

    @Test func sameNameSameBytesIsADuplicateDifferentBytesIsKeptBoth() async throws {
        let local = StickerStore(directory: Fixture.temporaryDirectory("Local"))
        let cloud = StickerStore(directory: Fixture.temporaryDirectory("Cloud"))
        let name = StickerFilename(createdAt: .now, id: "0badcafe", hasBorder: false, size: 300, format: .png)
        let other = StickerFilename(createdAt: .now, id: "0badbeef", hasBorder: false, size: 300, format: .png)
        try await local.write(Fixture.png(color: .red), as: name)
        try await cloud.write(Fixture.png(color: .red), as: name)
        try await local.write(Fixture.png(color: .blue), as: other)
        try await cloud.write(Fixture.png(color: .yellow), as: other)

        let report = try await cloud.absorb(contentsOf: local.directory)
        #expect(report.duplicates == [name.string])
        #expect(report.renamed == [other.string])
        #expect(try await cloud.list().stickers.count == 3)
        #expect(Fixture.files(in: local.directory).isEmpty)
    }

    @Test func leavesUndecodableFilesWhereTheyAre() async throws {
        let local = StickerStore(directory: Fixture.temporaryDirectory("Local"))
        let cloud = StickerStore(directory: Fixture.temporaryDirectory("Cloud"))
        _ = try await local.list()
        let junk = local.directory.appendingPathComponent("2026-09-19T08-05-11Z-a1b2c3d4-408.png")
        try Data("junk".utf8).write(to: junk)

        let report = try await cloud.absorb(contentsOf: local.directory)
        #expect(report.leftBehind.map(\.lastPathComponent) == [junk.lastPathComponent])
        #expect(FileManager.default.fileExists(atPath: junk.path))
        #expect(try await cloud.list().stickers.isEmpty)
    }
}
