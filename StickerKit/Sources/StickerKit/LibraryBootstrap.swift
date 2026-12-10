import Foundation

/// Everything that has to happen before a surface shows the library, in one
/// place so the app and both extensions do it the same way:
///
/// 1. Resolve where the library lives (iCloud or local).
/// 2. In iCloud: move in any stickers made while signed out (the local
///    store), once; and import what 1.x builds left in the container's
///    `Documents`.
/// 3. In the Messages extension: import 1.x stickers from its own
///    `Documents`.
/// 4. Add drafts a killed process left behind to the library.
///
/// Every step is idempotent, so running it on every launch and on every
/// account change is safe.
public enum LibraryBootstrap {
    public struct Report: Sendable {
        public var location: LibraryLocation
        public var movedToCloud: StickerStore.MergeReport?
        public var legacyCloud: LegacyMigrator.Report?
        public var legacyLocal: LegacyMigrator.Report?
        public var adoptedDrafts = 0
    }

    public static func run(
        in environment: LibraryEnvironment = .live,
        migrateLocalDocuments: Bool,
        currentDraft: URL? = nil
    ) async -> Report {
        let location = await LibraryLocation.resolve(in: environment)
        let store = StickerStore(directory: location.stickersDirectory)
        var report = Report(location: location)

        if location.isSynced {
            let local = LibraryLocation.local(in: environment)
            do {
                let merge = try await store.absorb(contentsOf: local.stickersDirectory)
                if !merge.moved.isEmpty || !merge.renamed.isEmpty || !merge.duplicates.isEmpty {
                    Diagnostics.log("moved \(merge.moved.count + merge.renamed.count) local sticker(s) to iCloud")
                }
                report.movedToCloud = merge
            } catch {
                Diagnostics.log("move to iCloud failed: \(Diagnostics.describe(error))")
            }
            if let legacy = location.legacyCloudDocuments {
                report.legacyCloud = await LegacyMigrator(store: store).migrate(folder: legacy)
            }
        }

        if migrateLocalDocuments, let documents = environment.legacyLocalDocuments {
            report.legacyLocal = await LegacyMigrator(store: store).migrate(folder: documents)
        }

        report.adoptedDrafts = StickerImporter.adoptOrphanedDrafts(
            in: [environment.draftsDirectory, LibraryEnvironment.legacyTemporaryDrafts],
            into: location.stickersDirectory,
            excluding: currentDraft
        )
        return report
    }
}

/// Change notification for the library folder, as an `AsyncStream`.
///
/// In iCloud this is an `NSMetadataQuery` over the ubiquitous documents
/// scope: it reports files arriving from other devices, downloads finishing,
/// and deletions. Locally it is a file-system event source on the folder,
/// which is how the app sees a sticker the Share or Messages extension just
/// saved. Either way the element carries no detail; the consumer re-lists.
@MainActor
public enum LibraryChanges {
    public static func stream(for location: LibraryLocation) -> AsyncStream<Void> {
        location.isSynced ? metadataStream(for: location) : folderStream(for: location.stickersDirectory)
    }

    private static func metadataStream(for location: LibraryLocation) -> AsyncStream<Void> {
        AsyncStream { continuation in
            let query = NSMetadataQuery()
            query.searchScopes = [NSMetadataQueryUbiquitousDocumentsScope]
            query.predicate = NSPredicate(
                format: "%K BEGINSWITH %@", NSMetadataItemPathKey, location.stickersDirectory.standardizedFileURL.path
            )
            let center = NotificationCenter.default
            let names: [Notification.Name] = [.NSMetadataQueryDidFinishGathering, .NSMetadataQueryDidUpdate]
            let observers = names.map { name in
                center.addObserver(forName: name, object: query, queue: .main) { _ in
                    continuation.yield()
                }
            }
            let box = QueryBox(query: query, observers: observers)
            continuation.onTermination = { _ in
                Task { @MainActor in box.stop() }
            }
            query.start()
        }
    }

    private static func folderStream(for directory: URL) -> AsyncStream<Void> {
        AsyncStream { continuation in
            let descriptor = open(directory.path, O_EVTONLY)
            guard descriptor >= 0 else {
                continuation.finish()
                return
            }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: descriptor, eventMask: [.write, .delete, .rename], queue: .main
            )
            source.setEventHandler { continuation.yield() }
            source.setCancelHandler { close(descriptor) }
            continuation.onTermination = { _ in source.cancel() }
            source.resume()
        }
    }

    private final class QueryBox: @unchecked Sendable {
        let query: NSMetadataQuery
        let observers: [NSObjectProtocol]
        init(query: NSMetadataQuery, observers: [NSObjectProtocol]) {
            self.query = query
            self.observers = observers
        }

        @MainActor func stop() {
            query.stop()
            observers.forEach(NotificationCenter.default.removeObserver)
        }
    }
}
