import Foundation
import StickerKit
import SwiftUI

/// The sticker library as the UI sees it, for every surface. Owns the store
/// and the draft session for this process and keeps a main-actor snapshot of
/// the folder; mutations go through here so the snapshot follows.
@MainActor @Observable
final class LibraryModel {
    struct Notice: Identifiable, Equatable {
        let id = UUID()
        let title: String
        let message: String
    }

    private(set) var location: LibraryLocation?
    private(set) var stickers: [Sticker] = []
    private(set) var skipped: [URL] = []
    private(set) var isLoading = false
    private(set) var isImporting = false
    /// Something to tell the user. Shown by whichever view is on screen; a
    /// failure while a surface was closing is kept in the App Group defaults
    /// and shown the next time any surface opens.
    var notice: Notice?

    /// The sticker being worked on, if any. Rendered to a draft file and only
    /// in the library once committed: when another add replaces it, when the
    /// editor closes, or synchronously when the surface goes away.
    private(set) var draft: DraftSticker?

    /// How new stickers are rendered. Remembered across launches and shared
    /// with the extensions through the App Group defaults.
    var options: StickerRenderer.Options {
        didSet { Self.save(options) }
    }

    /// The 1.x Messages extension kept its stickers in its own `Documents`;
    /// only that process can see them, so only it migrates them.
    private let migratesLocalDocuments: Bool
    private let environment: LibraryEnvironment
    private var store: StickerStore?
    private var session: DraftSession?
    private var watcher: Task<Void, Never>?
    private var identityObserver: NSObjectProtocol?

    init(migratesLocalDocuments: Bool = false, environment: LibraryEnvironment = .live) {
        self.migratesLocalDocuments = migratesLocalDocuments
        self.environment = environment
        options = Self.loadOptions()
    }

    var isReady: Bool { store != nil }
    var downloadingCount: Int { stickers.count { !$0.isDownloaded } }

    // MARK: - Loading

    /// Resolves the location, runs migration and draft adoption, and starts
    /// watching the folder. Called on every appearance; repeat calls refresh.
    func load() async {
        if store == nil { await bootstrap() }
        await refresh()
        if let pending = Self.takePendingNotice() { notice = pending }
    }

    private func bootstrap() async {
        let report = await LibraryBootstrap.run(
            in: environment, migrateLocalDocuments: migratesLocalDocuments, currentDraft: draft?.url
        )
        let location = report.location
        let store = StickerStore(directory: location.stickersDirectory)
        self.location = location
        self.store = store
        session = DraftSession(importer: StickerImporter(store: store, draftsDirectory: environment.draftsDirectory))
        draft = nil
        watch(location)
        observeAccountChanges()
        if let failed = report.legacyLocal?.failed ?? report.legacyCloud?.failed, !failed.isEmpty {
            notice = Notice(
                title: "Some old stickers couldn't be moved",
                message: "\(failed.count) file\(failed.count == 1 ? "" : "s") from the previous version couldn't be read. They were left where they were."
            )
        }
    }

    /// Re-lists whenever the folder changes: iCloud bringing files in from
    /// other devices, downloads finishing, or another process (the Share or
    /// Messages extension) saving a sticker.
    private func watch(_ location: LibraryLocation) {
        watcher?.cancel()
        let changes = LibraryChanges.stream(for: location)
        watcher = Task { [weak self] in
            for await _ in changes {
                guard let self, !Task.isCancelled else { return }
                await self.refresh()
            }
        }
    }

    /// Signing in or out of iCloud moves the library: start over, which
    /// moves local stickers into iCloud when an account appears.
    private func observeAccountChanges() {
        guard identityObserver == nil else { return }
        identityObserver = NotificationCenter.default.addObserver(
            forName: .NSUbiquityIdentityDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in await self?.accountChanged() }
        }
    }

    private func accountChanged() async {
        Diagnostics.log("iCloud account changed")
        await commitDraft()
        store = nil
        await load()
    }

    func refresh() async {
        guard let store else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let listing = try await store.list()
            stickers = listing.stickers
            skipped = listing.skipped
        } catch {
            Diagnostics.log("list failed: \(Diagnostics.describe(error))")
            notice = Notice(title: "Couldn't read your stickers", message: Self.describe(error))
        }
    }

    // MARK: - Adding

    /// Item providers from a paste, drop, or share sheet. Reduced to sources
    /// here on the main actor (providers are not `Sendable`), then imported.
    func add(_ providers: [NSItemProvider]) async {
        // The system polls paste handlers with empty arrays; that is not a paste.
        guard !providers.isEmpty else { return }
        let reduction = await StickerImporter.reduce(providers)
        if reduction.sources.isEmpty {
            report(ImportError.nothingUsable(types: reduction.unusable.flatMap { $0 }))
            return
        }
        await add(reduction.sources)
        if !reduction.unusable.isEmpty {
            notice = Notice(
                title: "Some items were skipped",
                message: "\(reduction.unusable.count) of the items weren't images, links or text."
            )
        }
    }

    /// One source opens the editor; several are saved straight away, since
    /// there is one editor. Adds run one after another through the draft
    /// session, so two that overlap both land.
    func add(_ sources: [StickerSource]) async {
        guard let session, !sources.isEmpty else { return }
        isImporting = true
        defer { isImporting = false }
        do {
            if sources.count == 1, let source = sources.first {
                draft = try await session.begin(source, options: options)
                await refresh()
            } else {
                draft = nil
                let results = try await session.importAll(sources, options: options)
                let failures = results.compactMap { result -> Error? in
                    if case .failure(let error) = result { return error }
                    return nil
                }
                await refresh()
                if let first = failures.first {
                    notice = Notice(
                        title: failures.count == results.count ? "Couldn't make a sticker" : "\(failures.count) of \(results.count) couldn't be added",
                        message: Self.describe(first)
                    )
                }
            }
        } catch {
            report(error)
        }
    }

    // MARK: - Draft

    /// Re-renders the draft with new options. The choice is remembered, so
    /// the next sticker starts the way this one ended.
    func updateDraft(_ options: StickerRenderer.Options) async {
        guard let session, draft != nil else { return }
        self.options = options
        do {
            draft = try await session.update(options)
        } catch {
            report(error)
        }
    }

    func commitDraft() async {
        guard let session, draft != nil else { return }
        draft = nil
        do {
            try await session.commit()
            await refresh()
        } catch {
            report(error)
        }
    }

    func discardDraft() async {
        guard let session, draft != nil else { return }
        draft = nil
        await session.discard()
    }

    /// Saves the draft before returning. For `willResignActive` and the
    /// like, where an awaited commit may never get to run: the extension can
    /// be suspended or killed a moment after Home. If even this fails, the
    /// draft file stays where the next launch adopts it, and the failure is
    /// kept to be shown then.
    func finalizeDraftNow() {
        guard let current = draft, let location else { return }
        draft = nil
        do {
            try StickerImporter.finalize(current, into: location.stickersDirectory)
            Diagnostics.log("finalized draft on exit")
        } catch {
            Diagnostics.log("finalize on exit failed: \(Diagnostics.describe(error))")
            Self.savePendingNotice(Notice(
                title: "Your last sticker wasn't saved yet",
                message: "It will be added next time Stickerclip opens. (\(Self.describe(error)))"
            ))
        }
        let session = session
        Task { await session?.forget(current.id) }
    }

    // MARK: - Saving without an editor

    struct SaveOutcome: Equatable {
        var saved = 0
        var failed = 0
        var detail: String?

        var summary: String {
            switch (saved, failed) {
            case (0, _): "Nothing was saved"
            case (_, 0): saved == 1 ? "Saved to your stickers" : "Saved \(saved) stickers"
            default: "Saved \(saved), \(failed) couldn't be saved"
            }
        }
    }

    /// For the Share extension: every item straight into the library.
    func save(_ providers: [NSItemProvider]) async -> SaveOutcome {
        guard let session else { return SaveOutcome(detail: "The sticker library isn't available.") }
        let reduction = await StickerImporter.reduce(providers)
        var outcome = SaveOutcome(failed: reduction.unusable.count)
        if reduction.sources.isEmpty {
            outcome.detail = Self.describe(ImportError.nothingUsable(types: reduction.unusable.flatMap { $0 }))
            return outcome
        }
        isImporting = true
        defer { isImporting = false }
        do {
            let results = try await session.importAll(reduction.sources, options: options)
            for result in results {
                switch result {
                case .success: outcome.saved += 1
                case .failure(let error):
                    outcome.failed += 1
                    outcome.detail = outcome.detail ?? Self.describe(error)
                }
            }
        } catch {
            outcome.failed += reduction.sources.count
            outcome.detail = Self.describe(error)
        }
        Diagnostics.log("share saved \(outcome.saved), failed \(outcome.failed)")
        await refresh()
        return outcome
    }

    // MARK: - Removing

    func remove(_ toRemove: [Sticker]) async {
        guard let store else { return }
        var failures: [Error] = []
        for sticker in toRemove {
            do { try await store.remove(sticker) } catch { failures.append(error) }
        }
        await refresh()
        if let first = failures.first {
            Diagnostics.log("delete failed: \(Diagnostics.describe(first))")
            notice = Notice(title: "Couldn't delete \(failures.count == 1 ? "a sticker" : "\(failures.count) stickers")", message: Self.describe(first))
        }
    }

    private func report(_ error: Error) {
        Diagnostics.log("import failed: \(Diagnostics.describe(error))")
        notice = Notice(title: "Couldn't make a sticker", message: Self.describe(error))
    }

    // MARK: - Persistence

    private static let defaults = UserDefaults(suiteName: Identifiers.appGroup) ?? .standard

    private static func loadOptions() -> StickerRenderer.Options {
        var options = StickerRenderer.Options()
        if defaults.object(forKey: "showBorder") != nil { options.hasBorder = defaults.bool(forKey: "showBorder") }
        let size = defaults.integer(forKey: "stickerSize")
        if StickerSize.all.contains(size) { options.size = size }
        return options
    }

    private static func save(_ options: StickerRenderer.Options) {
        defaults.set(options.hasBorder, forKey: "showBorder")
        defaults.set(options.size, forKey: "stickerSize")
    }

    private static func savePendingNotice(_ notice: Notice) {
        defaults.set([notice.title, notice.message], forKey: "pendingNotice")
    }

    private static func takePendingNotice() -> Notice? {
        guard let parts = defaults.stringArray(forKey: "pendingNotice"), parts.count == 2 else { return nil }
        defaults.removeObject(forKey: "pendingNotice")
        return Notice(title: parts[0], message: parts[1])
    }

    static func describe(_ error: Error) -> String {
        switch error {
        case ImportError.nothingUsable: "Nothing there can become a sticker. Copy an image, a link to one, or some text."
        case ImportError.notAnImage(let url): "\(url.host() ?? "That link") didn't return an image."
        case ImportError.fetchFailed: "Couldn't download that image."
        case ImportError.unreadableFile: "Couldn't read that file."
        case ImportError.undecodable, StickerRenderer.Error.undecodable: "That isn't an image Stickerclip can read."
        case StickerRenderer.Error.emptyText: "There's no text to make a sticker from."
        case StickerRenderer.Error.textTooLong(let limit): "That's too much text for a sticker. Try \(limit) characters or fewer."
        case StickerRenderer.Error.encodingFailed: "Couldn't encode that image."
        default: (error as NSError).localizedDescription
        }
    }
}
