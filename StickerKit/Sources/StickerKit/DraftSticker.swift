import Foundation

/// A sticker being worked on: rendered to a file so it can be previewed and
/// dragged, but not yet in the library.
///
/// The file matters. `MSSticker` needs a file URL, so a draft has to exist on
/// disk to be a real, draggable sticker before the user commits to it. It
/// lives outside the library folder, so it never shows among the saved
/// stickers, but in a persistent per-process folder (see
/// `LibraryEnvironment.draftsDirectory`) rather than `tmp`: if the process is
/// killed before the draft is committed, the next launch finds the file and
/// adds it to the library (`StickerImporter.adoptOrphanedDrafts`). Leaving the
/// extension can therefore never lose a sticker.
public struct DraftSticker: Sendable, Equatable, Identifiable {
    public let id: UUID
    /// Already resolved to bytes or text, so an edit never refetches.
    public let source: StickerSource
    public let url: URL
    public let options: StickerRenderer.Options
    public let format: StickerFormat
    /// The size actually rendered, which may be smaller than requested when
    /// the byte limit forced a step down.
    public let size: Int
    public let hasBorder: Bool
    public let byteCount: Int
    /// Whether a bigger size could come out bigger; see `Output.canGrow`.
    public let canGrow: Bool
    public let isAnimated: Bool

    /// True when the source is kept as-is, an animation, so the outline
    /// control has nothing to act on.
    public var isPassthrough: Bool { isAnimated }

    /// The next size up from what was actually rendered, or nil when there
    /// is none or it would not come out bigger.
    public var biggerSize: Int? {
        guard canGrow else { return nil }
        return StickerSize.all.last { $0 > size }
    }

    /// The next size down from what was actually rendered.
    public var smallerSize: Int? {
        StickerSize.all.first { $0 < size }
    }
}

/// Draft filenames: `<draft id>-<render id>-<size>-<border>.<ext>`. The render
/// ID makes every render a new path, so replacing a draft never deletes the
/// file it just wrote (the bug when a re-render landed on the same size), and
/// `MSStickerView`, which caches by URL, always shows the new image. Builds
/// before this one wrote `<draft id>-<size>-<border>.<ext>` to `tmp/Drafts`;
/// both forms parse.
struct DraftFilename {
    let size: Int
    let hasBorder: Bool
    let format: StickerFormat

    static func make(id: UUID, size: Int, hasBorder: Bool, format: StickerFormat) -> String {
        let render = String(format: "%08x", UInt32.random(in: .min ... .max))
        return "\(id.uuidString)-\(render)-\(size)-\(hasBorder).\(format.fileExtension)"
    }

    init?(parsing name: String) {
        let pattern = /^[0-9A-Fa-f-]{36}(?:-[0-9a-f]{8})?-(\d+)-(true|false)\.([A-Za-z]+)$/
        guard let match = name.wholeMatch(of: pattern), let size = Int(match.1),
              let format = StickerFormat(fileExtension: String(match.3))
        else { return nil }
        self.size = size
        hasBorder = match.2 == "true"
        self.format = format
    }
}

extension StickerImporter {
    /// Renders a source for preview without touching the library.
    public func draft(_ source: StickerSource, options: StickerRenderer.Options, id: UUID = UUID()) async throws -> DraftSticker {
        let resolved = try await resolve(source)
        let output = try await render(resolved, options: options)
        try FileManager.default.createDirectory(at: draftsDirectory, withIntermediateDirectories: true)
        let name = DraftFilename.make(id: id, size: output.size, hasBorder: output.hasBorder, format: output.format)
        let url = draftsDirectory.appendingPathComponent(name)
        try output.data.write(to: url, options: .atomic)

        return DraftSticker(
            id: id, source: resolved, url: url, options: options, format: output.format,
            size: output.size, hasBorder: output.hasBorder, byteCount: output.data.count,
            canGrow: output.canGrow, isAnimated: output.isAnimated
        )
    }

    /// Re-renders the same draft with different options, keeping its identity.
    /// The new file is written before the old one is removed, and their
    /// paths always differ.
    public func redraft(_ draft: DraftSticker, options: StickerRenderer.Options) async throws -> DraftSticker {
        let updated = try await self.draft(draft.source, options: options, id: draft.id)
        if updated.url != draft.url { discardFile(of: draft) }
        return updated
    }

    /// Moves a draft into the library. Returns nil when the draft's file is
    /// already gone because `finalize` got to it first.
    @discardableResult
    public func commit(_ draft: DraftSticker) async throws -> Sticker? {
        guard FileManager.default.fileExists(atPath: draft.url.path) else { return nil }
        let data = try Data(contentsOf: draft.url)
        let sticker = try await store.add(data, format: draft.format, hasBorder: draft.hasBorder, size: draft.size)
        discardFile(of: draft)
        return sticker
    }

    public func discard(_ draft: DraftSticker) {
        discardFile(of: draft)
    }

    private func discardFile(of draft: DraftSticker) {
        do { try FileManager.default.removeItem(at: draft.url) } catch {}
    }

    /// Commits a draft file into a library folder synchronously, from any
    /// thread. For the moment a surface is going away, when an awaited commit
    /// may not get to run before the process is suspended or killed.
    @discardableResult
    public nonisolated static func finalize(_ draft: DraftSticker, into libraryDirectory: URL) throws -> URL? {
        guard let data = try? Data(contentsOf: draft.url) else { return nil }
        let url = try writeUnique(data, size: draft.size, hasBorder: draft.hasBorder, format: draft.format, into: libraryDirectory)
        try FileManager.default.removeItem(at: draft.url)
        return url
    }

    /// Adds every draft file left in `directories` to the library and removes
    /// it: drafts from a process that was killed before it committed them.
    /// Files that do not decode are removed without being added. Returns the
    /// number adopted.
    @discardableResult
    public nonisolated static func adoptOrphanedDrafts(in directories: [URL], into libraryDirectory: URL, excluding: URL? = nil) -> Int {
        var adopted = 0
        for directory in directories {
            guard let files = try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
            ) else { continue }
            for file in files where file.standardizedFileURL != excluding?.standardizedFileURL {
                defer { do { try FileManager.default.removeItem(at: file) } catch {} }
                guard let name = DraftFilename(parsing: file.lastPathComponent),
                      let data = try? Data(contentsOf: file), ImageCheck.decodes(data)
                else {
                    Diagnostics.log("dropped unreadable draft \(file.lastPathComponent)")
                    continue
                }
                do {
                    try writeUnique(data, size: name.size, hasBorder: name.hasBorder, format: name.format, into: libraryDirectory)
                    adopted += 1
                } catch {
                    Diagnostics.log("adopt failed for \(file.lastPathComponent): \(Diagnostics.describe(error))")
                }
            }
        }
        if adopted > 0 { Diagnostics.log("adopted \(adopted) orphaned draft(s)") }
        return adopted
    }

    @discardableResult
    nonisolated static func writeUnique(_ data: Data, size: Int, hasBorder: Bool, format: StickerFormat, into directory: URL) throws -> URL {
        if !FileManager.default.fileExists(atPath: directory.path) { try Coordinated.createDirectory(directory) }
        var url: URL
        repeat {
            url = directory.appendingPathComponent(StickerFilename.make(hasBorder: hasBorder, size: size, format: format).string)
        } while FileManager.default.fileExists(atPath: url.path)
        try Coordinated.write(data, to: url)
        return url
    }
}

/// The one draft a surface is editing, with every change to it serialized.
///
/// Adds, edits, commits and discards run strictly one after another, in the
/// order they were asked for. Without that, two adds that overlap (a double
/// tap on Paste, or a paste while a pasted link is still downloading) each
/// see no draft, and the later one overwrites the earlier without committing
/// it: one sticker silently gone.
public actor DraftSession {
    public let importer: StickerImporter
    public private(set) var current: DraftSticker?
    private var tail: Task<Void, Never>?

    public init(importer: StickerImporter) {
        self.importer = importer
    }

    /// Commits whatever is being edited, then drafts `source`.
    @discardableResult
    public func begin(_ source: StickerSource, options: StickerRenderer.Options) async throws -> DraftSticker {
        try await serially { session in
            try await session.commitCurrent()
            let draft = try await session.importer.draft(source, options: options)
            session.current = draft
            return draft
        }
    }

    /// Commits whatever is being edited, then saves every source straight to
    /// the library.
    public func importAll(_ sources: [StickerSource], options: StickerRenderer.Options) async throws -> [Result<Sticker, Error>] {
        try await serially { session in
            try await session.commitCurrent()
            return await session.importer.import(sources, options: options)
        }
    }

    /// Re-renders the current draft. Nil when there is no draft any more.
    @discardableResult
    public func update(_ options: StickerRenderer.Options) async throws -> DraftSticker? {
        try await serially { session in
            guard let current = session.current else { return nil }
            let updated = try await session.importer.redraft(current, options: options)
            session.current = updated
            return updated
        }
    }

    public func commit() async throws {
        try await serially { session in try await session.commitCurrent() }
    }

    public func discard() async {
        _ = try? await serially { session in
            if let current = session.current { await session.importer.discard(current) }
            session.current = nil
        }
    }

    /// Forgets the current draft without touching its file, after a
    /// synchronous `StickerImporter.finalize` has already saved it.
    public func forget(_ id: UUID) async {
        _ = try? await serially { session in
            if session.current?.id == id { session.current = nil }
        }
    }

    private func commitCurrent() async throws {
        guard let draft = current else { return }
        current = nil
        do {
            try await importer.commit(draft)
        } catch {
            // Keep it: the file is still there and the next launch adopts it.
            Diagnostics.log("commit failed, left for adoption: \(Diagnostics.describe(error))")
            throw error
        }
    }

    private func serially<T: Sendable>(_ operation: @escaping @Sendable (isolated DraftSession) async throws -> T) async throws -> T {
        let previous = tail
        let task = Task<T, Error> {
            await previous?.value
            return try await operation(self)
        }
        tail = Task { _ = try? await task.value }
        return try await task.value
    }
}
