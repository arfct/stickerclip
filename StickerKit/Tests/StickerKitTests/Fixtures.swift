import Foundation
import ImageIO
import Testing
import UIKit
import UniformTypeIdentifiers
@testable import StickerKit

/// Shared fixtures. Every test gets its own temp folders, so the suites run
/// in parallel without seeing each other's files.
enum Fixture {
    static func temporaryDirectory(_ label: String = "StickerKitTests") -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("\(label)-\(UUID().uuidString)", isDirectory: true)
    }

    /// A small, decodable PNG.
    static func png(width: Int = 120, height: Int = 80, color: UIColor = .systemPink) -> Data {
        image(width: width, height: height, alpha: false, color: color).pngData()!
    }

    /// A flat-coloured image; `alpha` true leaves a transparent margin.
    static func image(width: Int, height: Int, alpha: Bool, color: UIColor = .systemBlue) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = !alpha
        return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { ctx in
            color.setFill()
            let inset = alpha ? CGFloat(min(width, height)) / 8 : 0
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height).insetBy(dx: inset, dy: inset))
        }
    }

    /// Something like a photo: opaque, with enough detail that an outlined
    /// PNG of it does not fit 500 KB at 408 (the case behind P0-1).
    static func photo(edge: Int = 1200) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: CGSize(width: edge, height: edge * 3 / 4), format: format).image { ctx in
            var generator = SystemRandomNumberGenerator()
            for x in stride(from: 0, to: edge, by: 6) {
                for y in stride(from: 0, to: edge * 3 / 4, by: 6) {
                    UIColor(
                        red: .random(in: 0 ... 1, using: &generator), green: .random(in: 0 ... 1, using: &generator),
                        blue: .random(in: 0 ... 1, using: &generator), alpha: 1
                    ).setFill()
                    ctx.fill(CGRect(x: x, y: y, width: 6, height: 6))
                }
            }
        }
        return image.jpegData(compressionQuality: 0.9)!
    }

    /// Random RGBA noise: incompressible, so PNG output blows past the byte limit.
    static func noise(edge: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: edge * edge * 4)
        for i in bytes.indices { bytes[i] = UInt8.random(in: 0 ... 255) }
        let provider = CGDataProvider(data: Data(bytes) as CFData)!
        let cg = CGImage(
            width: edge, height: edge, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: edge * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )!
        return UIImage(cgImage: cg).pngData()!
    }

    /// A multi-frame GIF or APNG of flat colours.
    static func animation(_ type: UTType, edge: Int, frames: Int = 4) -> Data {
        let output = NSMutableData()
        let destination = CGImageDestinationCreateWithData(output, type.identifier as CFString, frames, nil)!
        let isGIF = type == .gif
        let dictionaryKey = isGIF ? kCGImagePropertyGIFDictionary : kCGImagePropertyPNGDictionary
        let delayKey = isGIF ? kCGImagePropertyGIFDelayTime : kCGImagePropertyAPNGDelayTime
        let colors: [UIColor] = [.systemRed, .systemGreen, .systemBlue, .systemYellow, .systemPurple, .systemTeal]
        for index in 0 ..< frames {
            let frame = image(width: edge, height: edge, alpha: true, color: colors[index % colors.count]).cgImage!
            CGImageDestinationAddImage(destination, frame, [dictionaryKey: [delayKey: 0.1]] as CFDictionary)
        }
        #expect(CGImageDestinationFinalize(destination))
        return output as Data
    }

    static func heic(edge: Int = 200) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.heic.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image(width: edge, height: edge, alpha: false).cgImage!, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    static func files(in directory: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
            .filter { !$0.hasPrefix(".") }.sorted()
    }

    /// An environment for `LibraryLocation`/`LibraryBootstrap` rooted in a
    /// temp directory, with an optional fake ubiquity container.
    static func environment(root: URL, signedIn: Bool) -> LibraryEnvironment {
        let cloud = root.appendingPathComponent("Ubiquity", isDirectory: true)
        return LibraryEnvironment(
            hasICloudAccount: { signedIn },
            ubiquityContainer: { signedIn ? cloud : nil },
            appGroupContainer: root.appendingPathComponent("Group", isDirectory: true),
            processSupport: root.appendingPathComponent("Support", isDirectory: true),
            draftsDirectory: root.appendingPathComponent("Drafts", isDirectory: true),
            legacyLocalDocuments: root.appendingPathComponent("ExtensionDocuments", isDirectory: true)
        )
    }
}
