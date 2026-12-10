import Foundation
import os
import Testing
import UIKit
import UniformTypeIdentifiers
@testable import StickerKit

/// Answers requests from canned responses keyed by URL, so remote fetches are
/// tested without a network, and counts fetches. Keyed and locked because
/// Swift Testing runs tests in parallel and they all share this class.
final class StubURLProtocol: URLProtocol {
    static let responses = OSAllocatedUnfairLock<[URL: (HTTPURLResponse, Data)]>(initialState: [:])
    static let fetches = OSAllocatedUnfairLock<[URL: Int]>(initialState: [:])

    static func stub(_ url: URL, status: Int, contentType: String, body: Data) {
        let response = HTTPURLResponse(
            url: url, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": contentType]
        )!
        responses.withLock { $0[url] = (response, body) }
    }

    static func fetchCount(_ url: URL) -> Int { fetches.withLock { $0[url] ?? 0 } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let (response, data) = Self.responses.withLock({ $0[url] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        Self.fetches.withLock { $0[url, default: 0] += 1 }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}

func makeImporter(_ label: String = "Importer") -> (StickerImporter, StickerStore) {
    let root = Fixture.temporaryDirectory(label)
    let store = StickerStore(directory: root.appendingPathComponent("Stickers", isDirectory: true))
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [StubURLProtocol.self]
    let importer = StickerImporter(
        store: store, draftsDirectory: root.appendingPathComponent("Drafts", isDirectory: true),
        session: URLSession(configuration: config)
    )
    return (importer, store)
}

struct StickerImporterTests {
    let png = Fixture.png()

    // MARK: Item providers → sources

    @Test func emptyProvidersYieldNoSources() async {
        // The system polls paste handlers with empty arrays; that is not an error.
        let sources = await StickerImporter.sources(from: [])
        #expect(sources.isEmpty)
    }

    @Test func imageProviderBecomesImageBytes() async {
        let provider = NSItemProvider(item: png as NSData, typeIdentifier: UTType.png.identifier)
        let sources = await StickerImporter.sources(from: [provider])
        #expect(sources == [.image(png)])
    }

    @Test func textProviderBecomesText() async {
        let provider = NSItemProvider(object: "hello" as NSString)
        let sources = await StickerImporter.sources(from: [provider])
        #expect(sources == [.text("hello")])
    }

    @Test func linkAsTextBecomesRemote() async {
        let provider = NSItemProvider(object: " https://example.com/pic.png\n" as NSString)
        let sources = await StickerImporter.sources(from: [provider])
        #expect(sources == [.remote(URL(string: "https://example.com/pic.png")!)])
    }

    @Test func webURLProviderBecomesRemote() async {
        let url = URL(string: "https://example.com/pic.png")!
        let provider = NSItemProvider(object: url as NSURL)
        let sources = await StickerImporter.sources(from: [provider])
        #expect(sources == [.remote(url)])
    }

    /// P2-3: an unusable paste used to reduce to nothing, silently.
    @Test func unusableProvidersAreReportedWithTheirTypes() async {
        let provider = NSItemProvider(item: Data([1, 2, 3]) as NSData, typeIdentifier: "com.example.private")
        let reduction = await StickerImporter.reduce([provider])
        #expect(reduction.sources.isEmpty)
        #expect(reduction.unusable == [["com.example.private"]])
    }

    @Test func fileProviderIsUsable() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).png")
        try png.write(to: file)
        let provider = try #require(NSItemProvider(contentsOf: file))
        let sources = await StickerImporter.sources(from: [provider])
        #expect(sources.count == 1)
        let (importer, _) = makeImporter()
        _ = try await importer.import(sources[0], options: .init(hasBorder: false))
    }

    // MARK: Sources → stickers

    @Test func importsTextIntoTheStore() async throws {
        let (importer, store) = makeImporter()
        let sticker = try await importer.import(.text("Yo"), options: .init(size: 300, hasBorder: true))
        let listing = try await store.list()
        #expect(listing.stickers == [sticker])
        #expect(sticker.format == .png)
        #expect(sticker.hasBorder)
    }

    @Test func importsRemoteImage() async throws {
        let url = URL(string: "https://example.com/\(UUID().uuidString).png")!
        StubURLProtocol.stub(url, status: 200, contentType: "image/png", body: png)
        let (importer, _) = makeImporter()
        let sticker = try await importer.import(.remote(url), options: .init(hasBorder: false))
        #expect(sticker.format == .png)
    }

    /// P2-7: a pasted link used to be fetched again on every edit.
    @Test func aDraftFromALinkFetchesOnceAcrossEdits() async throws {
        let url = URL(string: "https://example.com/\(UUID().uuidString).png")!
        StubURLProtocol.stub(url, status: 200, contentType: "image/png", body: Fixture.png(width: 900, height: 600))
        let (importer, store) = makeImporter()
        var draft = try await importer.draft(.remote(url), options: .init(size: 408, hasBorder: true))
        draft = try await importer.redraft(draft, options: .init(size: 300, hasBorder: true))
        draft = try await importer.redraft(draft, options: .init(size: 300, hasBorder: false))
        try await importer.commit(draft)
        #expect(StubURLProtocol.fetchCount(url) == 1)
        #expect(try await store.list().stickers.count == 1)
    }

    @Test func rejectsRemoteContentThatIsNotAnImage() async {
        let url = URL(string: "https://example.com/\(UUID().uuidString)")!
        StubURLProtocol.stub(url, status: 200, contentType: "text/html", body: Data("<html>".utf8))
        let (importer, _) = makeImporter()
        await #expect(throws: ImportError.self) {
            try await importer.import(.remote(url), options: .init())
        }
    }

    @Test func rejectsFailedFetch() async {
        let url = URL(string: "https://example.com/\(UUID().uuidString).png")!
        StubURLProtocol.stub(url, status: 404, contentType: "image/png", body: Data())
        let (importer, _) = makeImporter()
        await #expect(throws: ImportError.self) {
            try await importer.import(.remote(url), options: .init())
        }
    }

    @Test func reportsEachItemSeparately() async throws {
        let (importer, store) = makeImporter()
        let results = await importer.import([.text("ok"), .image(Data("junk".utf8))], options: .init())
        #expect(results.count == 2)
        #expect((try? results[0].get()) != nil)
        #expect((try? results[1].get()) == nil)
        #expect(try await store.list().stickers.count == 1)
    }
}
