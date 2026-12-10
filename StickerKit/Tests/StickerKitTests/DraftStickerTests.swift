import Foundation
import Testing
@testable import StickerKit

struct DraftStickerTests {
    let png = Fixture.png(width: 200, height: 140)

    @Test func draftingDoesNotTouchTheLibrary() async throws {
        let (importer, store) = makeImporter("Draft")
        let draft = try await importer.draft(.image(png), options: .init(size: 408, hasBorder: true))
        #expect(FileManager.default.fileExists(atPath: draft.url.path))
        #expect(try await store.list().stickers.isEmpty)
    }

    @Test func committingMovesItIntoTheLibraryAndClearsTheDraft() async throws {
        let (importer, store) = makeImporter("Draft")
        let draft = try await importer.draft(.image(png), options: .init(size: 300, hasBorder: true))
        let sticker = try #require(try await importer.commit(draft))

        #expect(try await store.list().stickers == [sticker])
        #expect(sticker.hasBorder)
        #expect(sticker.size == draft.size)
        #expect(!FileManager.default.fileExists(atPath: draft.url.path))
    }

    @Test func discardingLeavesNothingBehind() async throws {
        let (importer, store) = makeImporter("Draft")
        let draft = try await importer.draft(.image(png), options: .init())
        await importer.discard(draft)
        #expect(!FileManager.default.fileExists(atPath: draft.url.path))
        #expect(try await store.list().stickers.isEmpty)
    }

    @Test func redraftingKeepsIdentityAndChangesTheFile() async throws {
        let (importer, _) = makeImporter("Draft")
        let bordered = try await importer.draft(.image(png), options: .init(size: 408, hasBorder: true))
        let plain = try await importer.redraft(bordered, options: .init(size: 408, hasBorder: false))

        #expect(plain.id == bordered.id)
        #expect(plain.hasBorder == false)
        // A fresh URL, because MSStickerView caches by path.
        #expect(plain.url != bordered.url)
        #expect(!FileManager.default.fileExists(atPath: bordered.url.path))
        #expect(FileManager.default.fileExists(atPath: plain.url.path))
    }

    /// P0-1: a re-render that lands on the same actual size used to write
    /// the same path and then delete it, so the sticker was lost on commit.
    @Test func redraftToTheSameSizeKeepsItsFileAndCommits() async throws {
        let (importer, store) = makeImporter("Draft")
        let first = try await importer.draft(.image(png), options: .init(size: 300, hasBorder: true))
        let again = try await importer.redraft(first, options: .init(size: 300, hasBorder: true))
        #expect(again.size == first.size)
        #expect(again.url != first.url)
        #expect(FileManager.default.fileExists(atPath: again.url.path))
        #expect(try await importer.commit(again) != nil)
        #expect(try await store.list().stickers.count == 1)
    }

    /// P0-1 as the review reproduced it: a bordered photo steps down to the
    /// same size for both Bigger and Smaller.
    @Test func biggerAndSmallerOnASteppedDownPhotoNeverLoseIt() async throws {
        let (importer, store) = makeImporter("Draft")
        var draft = try await importer.draft(.image(Fixture.photo()), options: .init(size: 408, hasBorder: true))
        for size in [516, 408, 300, 300] {
            draft = try await importer.redraft(draft, options: .init(size: size, hasBorder: true))
            #expect(FileManager.default.fileExists(atPath: draft.url.path))
        }
        #expect(try await importer.commit(draft) != nil)
        #expect(try await store.list().stickers.count == 1)
        #expect(Fixture.files(in: await importer.draftsDirectory).isEmpty)
    }

    /// P2-1: the size controls follow what was rendered.
    @Test func sizeStepsFollowTheRenderedSize() async throws {
        let (importer, _) = makeImporter("Draft")
        let small = try await importer.draft(.image(Fixture.png(width: 1000, height: 700)), options: .init(size: 300, hasBorder: false))
        #expect(small.size == 300)
        #expect(small.biggerSize == 408)
        #expect(small.smallerSize == 192)

        let tiny = try await importer.draft(.image(Fixture.png(width: 150, height: 100)), options: .init(size: 408, hasBorder: false))
        #expect(tiny.biggerSize == nil, "a passed-through small image cannot get bigger")
    }
}

/// P0-2 and P1-4: what happens to a draft when the surface goes away, and
/// when adds overlap.
struct DraftLifecycleTests {
    let png = Fixture.png(width: 200, height: 140)

    /// The synchronous path used from `willResignActive`: the sticker is in
    /// the library before the call returns.
    @Test func finalizeWritesTheStickerBeforeReturning() async throws {
        let (importer, store) = makeImporter("Lifecycle")
        let draft = try await importer.draft(.image(png), options: .init(size: 300, hasBorder: true))
        let url = try StickerImporter.finalize(draft, into: store.directory)
        #expect(url != nil)
        #expect(!FileManager.default.fileExists(atPath: draft.url.path))
        #expect(try await store.list().stickers.count == 1)

        // A commit that runs afterwards finds nothing to do and adds nothing.
        #expect(try await importer.commit(draft) == nil)
        #expect(try await store.list().stickers.count == 1)
    }

    /// The process is killed with a draft open: the next launch adopts it.
    @Test func orphanedDraftsAreAdoptedIntoTheLibrary() async throws {
        let (importer, store) = makeImporter("Lifecycle")
        let draft = try await importer.draft(.image(png), options: .init(size: 300, hasBorder: true))
        let drafts = await importer.draftsDirectory

        // Also a draft in the pre-2.0 naming, and a broken one.
        let oldName = drafts.appendingPathComponent("\(UUID().uuidString)-300-true.png")
        try png.write(to: oldName)
        try Data().write(to: drafts.appendingPathComponent("\(UUID().uuidString)-0badf00d-300-false.png"))

        let adopted = StickerImporter.adoptOrphanedDrafts(in: [drafts], into: store.directory)
        #expect(adopted == 2)
        let stickers = try await store.list().stickers
        #expect(stickers.count == 2)
        #expect(stickers.allSatisfy { $0.hasBorder && $0.size == 300 })
        #expect(Fixture.files(in: drafts).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: draft.url.path))
    }

    @Test func adoptionSkipsTheDraftStillBeingEdited() async throws {
        let (importer, store) = makeImporter("Lifecycle")
        let draft = try await importer.draft(.image(png), options: .init())
        let adopted = StickerImporter.adoptOrphanedDrafts(
            in: [await importer.draftsDirectory], into: store.directory, excluding: draft.url
        )
        #expect(adopted == 0)
        #expect(FileManager.default.fileExists(atPath: draft.url.path))
    }

    /// P1-4: two adds that overlap used to keep only the later one.
    @Test func overlappingAddsKeepEverySticker() async throws {
        let (importer, store) = makeImporter("Lifecycle")
        let session = DraftSession(importer: importer)
        let sources: [StickerSource] = (0 ..< 6).map { .text("S\($0)") }
        await withTaskGroup(of: Void.self) { group in
            for source in sources {
                group.addTask { _ = try? await session.begin(source, options: .init(size: 300, hasBorder: true)) }
            }
        }
        try await session.commit()
        #expect(try await store.list().stickers.count == 6)
        #expect(Fixture.files(in: await importer.draftsDirectory).isEmpty)
    }

    @Test func overlappingEditsAndAddsKeepEverySticker() async throws {
        let (importer, store) = makeImporter("Lifecycle")
        let session = DraftSession(importer: importer)
        try await session.begin(.image(png), options: .init(size: 300, hasBorder: true))
        async let edit: DraftSticker? = session.update(.init(size: 192, hasBorder: false))
        async let add: DraftSticker = session.begin(.text("next"), options: .init())
        _ = try await (edit, add)
        try await session.commit()
        #expect(try await store.list().stickers.count == 2)
    }

    @Test func discardThroughTheSessionSavesNothing() async throws {
        let (importer, store) = makeImporter("Lifecycle")
        let session = DraftSession(importer: importer)
        try await session.begin(.image(png), options: .init())
        await session.discard()
        try await session.commit()
        #expect(try await store.list().stickers.isEmpty)
        #expect(await session.current == nil)
    }
}
