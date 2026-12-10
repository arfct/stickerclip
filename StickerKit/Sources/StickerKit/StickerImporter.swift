import Foundation
import UniformTypeIdentifiers

/// Something that can become a sticker, reduced to `Sendable` values so it
/// can cross from the UI into the importer.
public enum StickerSource: Sendable, Hashable {
    case image(Data)
    case file(URL)
    case remote(URL)
    case text(String)
}

public enum ImportError: Error, Sendable, Equatable {
    /// The items offered nothing an image could be made from; carries the
    /// type identifiers they did offer.
    case nothingUsable(types: [String])
    case unreadableFile(URL)
    case fetchFailed(URL)
    case notAnImage(URL)
    case undecodable
}

/// What a set of item providers reduced to.
public struct ProviderReduction: Sendable {
    public var sources: [StickerSource] = []
    /// The type identifiers of each provider that yielded nothing usable.
    public var unusable: [[String]] = []
}

/// Every way in (paste, Photos, Files, share sheet, drop) ends here.
public actor StickerImporter {
    let store: StickerStore
    let draftsDirectory: URL
    private let session: URLSession

    public init(store: StickerStore, draftsDirectory: URL? = nil, session: URLSession = .shared) {
        self.store = store
        self.draftsDirectory = draftsDirectory
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("Drafts-\(UUID().uuidString)", isDirectory: true)
        self.session = session
    }

    /// Renders and saves one source. Rendering is CPU work and runs here,
    /// off the main actor.
    public func `import`(_ source: StickerSource, options: StickerRenderer.Options) async throws -> Sticker {
        let output = try await render(source, options: options)
        return try await store.add(output.data, format: output.format, hasBorder: output.hasBorder, size: output.size)
    }

    /// One result per source, in order; a failure in one does not stop the rest.
    public func `import`(_ sources: [StickerSource], options: StickerRenderer.Options) async -> [Result<Sticker, Error>] {
        var results: [Result<Sticker, Error>] = []
        for source in sources {
            do { results.append(.success(try await `import`(source, options: options))) }
            catch { results.append(.failure(error)) }
        }
        return results
    }

    /// Renders without saving, so a draft can be previewed first.
    func render(_ source: StickerSource, options: StickerRenderer.Options) async throws -> StickerRenderer.Output {
        switch try await resolve(source) {
        case .text(let text): try StickerRenderer.render(text: text, options: options)
        case .image(let data): try StickerRenderer.render(image: data, options: options)
        case .file, .remote: throw ImportError.undecodable
        }
    }

    /// Reduces a source to bytes or text, reading the file or fetching the
    /// URL once. A draft keeps the resolved source, so re-rendering it for an
    /// edit never downloads again and works offline.
    func resolve(_ source: StickerSource) async throws -> StickerSource {
        switch source {
        case .text, .image: source
        case .file(let url): .image(try Self.read(url))
        case .remote(let url): .image(try await fetch(url))
        }
    }

    // MARK: - Item providers

    /// Reduces item providers to sources. Main-actor because `NSItemProvider`
    /// is not `Sendable` and every provider comes from UI (a paste, a drop, a
    /// share sheet), so this runs where they already are, and only the
    /// `Sendable` results cross into the actor.
    ///
    /// Preference order per item: image bytes, then a file, then a web URL,
    /// then text. An empty provider list is an empty result, not an error:
    /// the system polls paste handlers with empty arrays.
    @MainActor public static func sources(from providers: [NSItemProvider]) async -> [StickerSource] {
        await reduce(providers).sources
    }

    /// As `sources(from:)`, also saying which providers gave nothing.
    @MainActor public static func reduce(_ providers: [NSItemProvider]) async -> ProviderReduction {
        var reduction = ProviderReduction()
        for provider in providers {
            if let source = await source(from: provider) {
                reduction.sources.append(source)
            } else {
                reduction.unusable.append(provider.registeredTypeIdentifiers)
            }
        }
        return reduction
    }

    @MainActor static func source(from provider: NSItemProvider) async -> StickerSource? {
        let types = provider.registeredTypeIdentifiers
        for imageType in types where UTType(imageType)?.conforms(to: .image) ?? false {
            if let data = try? await provider.loadData(forTypeIdentifier: imageType) { return .image(data) }
        }
        if provider.canLoadObject(ofClass: NSURL.self), let url = await provider.loadURL() {
            return url.isFileURL ? .file(url) : .remote(url)
        }
        if provider.canLoadObject(ofClass: NSString.self), let text = await provider.loadString() {
            // A copied link sometimes arrives only as text.
            if let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
               let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http", url.host() != nil {
                return .remote(url)
            }
            return .text(text)
        }
        return nil
    }

    // MARK: - Reading

    private static func read(_ url: URL) throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Coordinated.read(url) else { throw ImportError.unreadableFile(url) }
        return data
    }

    /// Copying an image in Safari often puts a URL on the clipboard rather
    /// than image bytes, so a URL is fetched and judged by what comes back.
    private func fetch(_ url: URL) async throws -> Data {
        guard let (data, response) = try? await session.data(from: url),
              let http = response as? HTTPURLResponse, (200 ..< 300).contains(http.statusCode)
        else { throw ImportError.fetchFailed(url) }
        let mime = http.value(forHTTPHeaderField: "Content-Type") ?? ""
        guard mime.hasPrefix("image/") || StickerFormat(sniffing: data) != nil else {
            throw ImportError.notAnImage(url)
        }
        return data
    }
}

extension NSItemProvider {
    /// The completion-handler API, awaited. Fails if the provider vends
    /// nothing for the type; callers treat that as "try the next type".
    @MainActor func loadData(forTypeIdentifier type: String) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            _ = loadDataRepresentation(forTypeIdentifier: type) { data, error in
                if let data { continuation.resume(returning: data) }
                else { continuation.resume(throwing: error ?? ImportError.undecodable) }
            }
        }
    }

    // `loadObject(ofClass:)` is the API that reliably yields objects for
    // providers registered from objects; the value is converted to a Sendable
    // type before it crosses the continuation.

    @MainActor func loadURL() async -> URL? {
        await withCheckedContinuation { continuation in
            _ = loadObject(ofClass: NSURL.self) { object, _ in
                continuation.resume(returning: (object as? NSURL)?.absoluteURL)
            }
        }
    }

    @MainActor func loadString() async -> String? {
        await withCheckedContinuation { continuation in
            _ = loadObject(ofClass: NSString.self) { object, _ in
                continuation.resume(returning: (object as? NSString).map(String.init))
            }
        }
    }
}
