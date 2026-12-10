import ImageIO
import Testing
import UIKit
import UniformTypeIdentifiers
@testable import StickerKit

struct StickerRendererTests {
    func longEdge(_ data: Data) -> Int { ImageCheck.longEdge(of: data) ?? 0 }

    @Test func opaqueSourceBecomesJPEGAtRequestedSize() throws {
        let source = Fixture.image(width: 1000, height: 600, alpha: false).jpegData(compressionQuality: 0.9)!
        let out = try StickerRenderer.render(image: source, options: .init(size: 408, hasBorder: false))
        #expect(out.format == .jpeg)
        #expect(out.size == 408)
        #expect(longEdge(out.data) == 408)
        #expect(out.data.count <= StickerSize.maxBytes)
    }

    @Test func transparentSourceBecomesPNG() throws {
        let source = Fixture.image(width: 900, height: 900, alpha: true).pngData()!
        let out = try StickerRenderer.render(image: source, options: .init(size: 300, hasBorder: false))
        #expect(out.format == .png)
        #expect(longEdge(out.data) == 300)
    }

    @Test func borderForcesPNGAndStaysWithinSize() throws {
        let source = Fixture.image(width: 1000, height: 600, alpha: false).jpegData(compressionQuality: 0.9)!
        let out = try StickerRenderer.render(image: source, options: .init(size: 408, hasBorder: true))
        #expect(out.format == .png)
        #expect(out.hasBorder)
        let edge = longEdge(out.data)
        #expect(edge <= 408 && edge >= 396, "border margins should bring the long edge back to about the requested size, got \(edge)")
    }

    @Test func stepsDownWhenEncodingExceedsByteLimit() throws {
        let out = try StickerRenderer.render(image: Fixture.noise(edge: 1000), options: .init(size: 516, hasBorder: false))
        #expect(out.size < 516)
        #expect(out.data.count <= StickerSize.maxBytes)
        #expect(StickerSize.all.contains(out.size))
        #expect(out.canGrow == false)
    }

    /// P2-1: the output says what it really is, and that Bigger cannot help.
    @Test func reportsActualSizeAndWhetherItCanGrow() throws {
        let photo = Fixture.photo()
        let stepped = try StickerRenderer.render(image: photo, options: .init(size: 516, hasBorder: true))
        #expect(stepped.data.count <= StickerSize.maxBytes)
        #expect(longEdge(stepped.data) <= stepped.size)
        if stepped.size < 516 { #expect(stepped.canGrow == false) }

        let fits = try StickerRenderer.render(image: Fixture.png(width: 1000, height: 800), options: .init(size: 300, hasBorder: false))
        #expect(fits.size == 300)
        #expect(fits.canGrow)
    }

    @Test func smallStillImagePassesThroughUnchanged() throws {
        let source = Fixture.image(width: 200, height: 200, alpha: true).pngData()!
        let out = try StickerRenderer.render(image: source, options: .init(size: 408, hasBorder: false))
        #expect(out.data == source)
        #expect(out.format == .png)
        #expect(out.canGrow == false)
    }

    @Test func smallGIFPassesThroughEvenWhenBorderRequested() throws {
        let gif = Fixture.animation(.gif, edge: 120)
        let out = try StickerRenderer.render(image: gif, options: .init(size: 408, hasBorder: true))
        #expect(out.data == gif)
        #expect(out.format == .gif)
        #expect(out.hasBorder == false)
        #expect(out.isAnimated)
    }

    /// P2-2: a GIF bigger than the chosen size used to become one PNG frame.
    @Test func largeGIFIsScaledAndStaysAnimated() throws {
        let gif = Fixture.animation(.gif, edge: 800)
        let out = try StickerRenderer.render(image: gif, options: .init(size: 300, hasBorder: false))
        #expect(out.format == .gif)
        #expect(ImageCheck.frameCount(of: out.data) == 4)
        #expect(longEdge(out.data) <= 300)
        #expect(out.size == 300)
    }

    /// P2-2: an APNG used to be flattened whenever the outline was on.
    @Test func apngWithBorderRequestedStaysAnimated() throws {
        let apng = Fixture.animation(.png, edge: 200)
        #expect(ImageCheck.frameCount(of: apng) == 4)
        let out = try StickerRenderer.render(image: apng, options: .init(size: 408, hasBorder: true))
        #expect(out.format == .png)
        #expect(ImageCheck.frameCount(of: out.data) == 4)
        #expect(out.isAnimated)
    }

    /// P2-6: a 3000×1 banner used to round its short edge to 0 and save an
    /// empty file.
    @Test func extremeAspectRatioStillMakesAnImage() throws {
        let banner = Fixture.image(width: 3000, height: 1, alpha: false).pngData()!
        for border in [false, true] {
            let out = try StickerRenderer.render(image: banner, options: .init(size: 408, hasBorder: border))
            #expect(!out.data.isEmpty)
            #expect(ImageCheck.decodes(out.data))
        }
    }

    @Test func textBecomesTransparentPNG() throws {
        let out = try StickerRenderer.render(text: "Hi", options: .init(size: 408, hasBorder: true))
        #expect(out.format == .png)
        #expect(longEdge(out.data) <= 408)
        #expect(StickerRenderer.hasAlpha(UIImage(data: out.data)!))
    }

    /// P3: any length of text used to render as an unreadable sliver.
    @Test func longTextIsRefused() {
        let long = String(repeating: "word ", count: 600)
        #expect(throws: StickerRenderer.Error.self) {
            try StickerRenderer.render(text: long, options: .init())
        }
    }

    @Test func emptyTextIsRejected() {
        #expect(throws: StickerRenderer.Error.self) {
            try StickerRenderer.render(text: "  \n", options: .init())
        }
    }

    @Test func garbageIsRejected() {
        #expect(throws: StickerRenderer.Error.self) {
            try StickerRenderer.render(image: Data("not an image".utf8), options: .init())
        }
    }
}
