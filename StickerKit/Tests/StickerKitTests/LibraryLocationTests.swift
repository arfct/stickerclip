import Foundation
import Testing
@testable import StickerKit

struct LibraryLocationTests {
    @Test func iCloudLibraryIsAFolderInDocuments() {
        // Documents is what Files shows as the app's iCloud Drive folder; the
        // container declares one supported folder level for the subfolder.
        let container = URL(fileURLWithPath: "/tmp/ubiquity", isDirectory: true)
        let location = LibraryLocation.iCloud(container)
        #expect(location.stickersDirectory.path == "/tmp/ubiquity/Documents/Stickers")
        #expect(location.legacyCloudDocuments?.path == "/tmp/ubiquity/Documents")
        #expect(location.isSynced)
    }

    @Test func appGroupLocationIsNotUnderDocuments() {
        let location = LibraryLocation.appGroup(URL(fileURLWithPath: "/tmp/group", isDirectory: true))
        #expect(location.stickersDirectory.path == "/tmp/group/Stickers")
        #expect(location.legacyCloudDocuments == nil)
        #expect(!location.isSynced)
    }

    @Test func prepareReportsWhetherTheFolderCanBeMade() throws {
        let usable = LibraryLocation.appGroup(Fixture.temporaryDirectory("Prepare"))
        #expect(usable.prepare())
        #expect(FileManager.default.fileExists(atPath: usable.stickersDirectory.path))
        // /dev is not writable: a container that will not accept writes.
        #expect(LibraryLocation.appGroup(URL(fileURLWithPath: "/dev/null")).prepare() == false)
        #expect(LibraryLocation.iCloud(URL(fileURLWithPath: "/dev/null")).prepare() == false)
    }

    @Test func resolvesToICloudWhenSignedIn() async {
        let root = Fixture.temporaryDirectory("Resolve")
        let location = await LibraryLocation.resolve(in: Fixture.environment(root: root, signedIn: true))
        #expect(location == .iCloud(root.appendingPathComponent("Ubiquity", isDirectory: true)))
        #expect(FileManager.default.fileExists(atPath: location.stickersDirectory.path))
    }

    @Test func resolvesToTheAppGroupWhenSignedOut() async {
        let root = Fixture.temporaryDirectory("Resolve")
        let location = await LibraryLocation.resolve(in: Fixture.environment(root: root, signedIn: false))
        guard case .appGroup = location else {
            Issue.record("expected the App Group, got \(location)")
            return
        }
        #expect(location.stickersDirectory.path.hasPrefix(root.appendingPathComponent("Group").path))
    }

    @Test func fallsBackWhenTheContainerIsUnusable() async {
        let root = Fixture.temporaryDirectory("Resolve")
        var environment = Fixture.environment(root: root, signedIn: true)
        environment.ubiquityContainer = { URL(fileURLWithPath: "/dev/null") }
        let location = await LibraryLocation.resolve(in: environment)
        #expect(!location.isSynced)
    }

    @Test func resolvesSomewhereWithoutEntitlements() async {
        // The test process has no App Group or iCloud entitlement.
        let location = await LibraryLocation.resolve()
        #expect(location.stickersDirectory.lastPathComponent == "Stickers")
    }
}

/// The launch sequence against a fake iCloud container.
struct LibraryBootstrapTests {
    @Test func signedOutKeepsEverythingLocalAndMigratesTheExtensionDocuments() async throws {
        let root = Fixture.temporaryDirectory("Bootstrap")
        let environment = Fixture.environment(root: root, signedIn: false)
        let documents = try #require(environment.legacyLocalDocuments)
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        try Fixture.png().write(to: documents.appendingPathComponent("sticker-border-5000.png"))

        let report = await LibraryBootstrap.run(in: environment, migrateLocalDocuments: true)
        #expect(!report.location.isSynced)
        #expect(report.legacyLocal?.migrated.count == 1)
        #expect(try await StickerStore(directory: report.location.stickersDirectory).list().stickers.count == 1)
    }

    /// An account appears: the local library, 1.x's loose cloud files and
    /// 1.x's local files all end up in `Documents/Stickers`, once.
    @Test func signingInMovesEverythingIntoTheContainerOnce() async throws {
        let root = Fixture.temporaryDirectory("Bootstrap")

        // Signed out: a sticker made locally.
        let signedOut = Fixture.environment(root: root, signedIn: false)
        let local = await LibraryBootstrap.run(in: signedOut, migrateLocalDocuments: true).location
        try await StickerStore(directory: local.stickersDirectory)
            .add(Fixture.png(color: .red), format: .png, hasBorder: true, size: 408)

        // 1.x leftovers in both places.
        let signedIn = Fixture.environment(root: root, signedIn: true)
        let cloudDocuments = root.appendingPathComponent("Ubiquity/Documents", isDirectory: true)
        try FileManager.default.createDirectory(at: cloudDocuments, withIntermediateDirectories: true)
        try Fixture.png(color: .green).write(to: cloudDocuments.appendingPathComponent("sticker-1111.png"))
        let localDocuments = try #require(signedIn.legacyLocalDocuments)
        try FileManager.default.createDirectory(at: localDocuments, withIntermediateDirectories: true)
        try Fixture.png(color: .blue).write(to: localDocuments.appendingPathComponent("sticker-border-2222.png"))

        let report = await LibraryBootstrap.run(in: signedIn, migrateLocalDocuments: true)
        #expect(report.location.isSynced)
        #expect(report.movedToCloud?.moved.count == 1)
        #expect(report.legacyCloud?.migrated == ["sticker-1111.png"])
        #expect(report.legacyLocal?.migrated == ["sticker-border-2222.png"])

        let cloud = StickerStore(directory: report.location.stickersDirectory)
        #expect(try await cloud.list().stickers.count == 3)
        #expect(Fixture.files(in: local.stickersDirectory).isEmpty)
        #expect(Fixture.files(in: cloudDocuments) == ["Stickers"])

        // Again, as on the next launch: nothing moves, nothing duplicates.
        let again = await LibraryBootstrap.run(in: signedIn, migrateLocalDocuments: true)
        #expect(again.movedToCloud?.moved.isEmpty == true)
        #expect(again.legacyCloud?.isEmpty == true)
        #expect(try await cloud.list().stickers.count == 3)
    }

    @Test func adoptsOrphanedDrafts() async throws {
        let root = Fixture.temporaryDirectory("Bootstrap")
        let environment = Fixture.environment(root: root, signedIn: true)
        try FileManager.default.createDirectory(at: environment.draftsDirectory, withIntermediateDirectories: true)
        try Fixture.png().write(to: environment.draftsDirectory.appendingPathComponent("\(UUID().uuidString)-0badf00d-300-true.png"))

        let report = await LibraryBootstrap.run(in: environment, migrateLocalDocuments: false)
        #expect(report.adoptedDrafts == 1)
        #expect(try await StickerStore(directory: report.location.stickersDirectory).list().stickers.count == 1)
    }
}

struct DiagnosticsTests {
    /// P3: the log used to grow without bound.
    @Test func logIsTrimmedPastItsLimit() throws {
        let url = Fixture.temporaryDirectory("Diag").appendingPathExtension("log")
        for index in 0 ..< 400 {
            Diagnostics.append("line \(index) \(String(repeating: "x", count: 40))\n", to: url, limit: 4096)
        }
        let size = try #require(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        #expect(size <= 4096 + 64)
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(text.hasSuffix("line 399 \(String(repeating: "x", count: 40))\n"))
        #expect(text.hasPrefix("line "))
    }
}
