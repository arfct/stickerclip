import ImageIO
import UIKit
import UniformTypeIdentifiers

/// Turns an image or a line of text into bytes Messages will accept as a
/// sticker: at most `size` pixels on the long edge, under
/// `StickerSize.maxBytes`, PNG when there is transparency and JPEG otherwise.
/// Animated GIF and APNG stay animated.
///
/// Pure functions over `Data`; callers run them off the main actor.
public enum StickerRenderer {
    public struct Options: Sendable, Hashable {
        /// Long-edge pixel size of the output, including any border.
        public var size: Int
        public var hasBorder: Bool

        public init(size: Int = StickerSize.default, hasBorder: Bool = true) {
            self.size = size
            self.hasBorder = hasBorder
        }
    }

    public struct Output: Sendable {
        public let data: Data
        public let format: StickerFormat
        /// The size actually produced, as an entry of `StickerSize.all`;
        /// smaller than requested if the byte limit forced a step down or the
        /// source was passed through at its own, smaller size.
        public let size: Int
        public let hasBorder: Bool
        /// False when asking for a bigger size would not produce one: the
        /// byte limit already forced a step down, or the source is passed
        /// through and is never upscaled.
        public let canGrow: Bool
        public let isAnimated: Bool
    }

    public enum Error: Swift.Error, Sendable {
        case undecodable
        case emptyText
        case textTooLong(limit: Int)
        case encodingFailed
    }

    /// Longer text renders as an unreadable sliver, so it is refused with a
    /// message rather than saved.
    public static let maxTextLength = 120

    // MARK: - Entry points

    public static func render(image data: Data, options: Options) throws -> Output {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), ImageCheck.decodes(source),
              let longEdge = ImageCheck.longEdge(of: data)
        else { throw Error.undecodable }

        let sniffed = StickerFormat(sniffing: data)
        if CGImageSourceGetCount(source) > 1, let sniffed, sniffed != .jpeg {
            if let animated = renderAnimated(data, source: source, format: sniffed, longEdge: longEdge, options: options) {
                return animated
            }
            // Too big to fit as an animation at any size: a still is better
            // than nothing, and the size controls stay meaningful.
        }

        // A still image that already fits needs no re-encoding, which keeps
        // the source's quality; the border makes a new image regardless.
        if !options.hasBorder, let sniffed, data.count <= StickerSize.maxBytes, longEdge <= options.size {
            let size = StickerSize.nearest(toLongEdge: longEdge)
            return Output(
                data: data, format: sniffed, size: size, hasBorder: false,
                canGrow: false, isAnimated: CGImageSourceGetCount(source) > 1
            )
        }

        guard let image = UIImage(data: data) else { throw Error.undecodable }
        return try render(image, transparent: hasAlpha(image), options: options)
    }

    public static func render(text: String, options: Options) throws -> Output {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw Error.emptyText }
        guard trimmed.count <= maxTextLength else { throw Error.textTooLong(limit: maxTextLength) }

        // Three characters or fewer is treated as emoji-sized.
        let font = UIFont.boldSystemFont(ofSize: trimmed.count <= 3 ? 320 : 160)
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        // Dark fill with a white edge reads on both light and dark
        // transcripts, with or without the outline.
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font, .foregroundColor: UIColor.black, .paragraphStyle: paragraph,
            .strokeColor: UIColor.white, .strokeWidth: -4,
        ]
        let attributed = NSAttributedString(string: trimmed, attributes: attributes)
        let bounds = attributed.boundingRect(
            with: CGSize(width: 1200, height: CGFloat.greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil
        )
        let canvas = CGSize(width: ceil(bounds.width) + 16, height: ceil(bounds.height) + 16)
        let image = renderer(size: canvas).image { _ in
            attributed.draw(in: CGRect(origin: CGPoint(x: 8, y: 8), size: bounds.size))
        }
        return try render(image, transparent: true, options: options)
    }

    // MARK: - Still pipeline

    /// Steps down through the size ladder until the encoding fits the byte limit.
    static func render(_ source: UIImage, transparent: Bool, options: Options) throws -> Output {
        let ladder = [options.size] + StickerSize.all.filter { $0 < options.size }
        var last: Output?
        for size in ladder {
            let output = try render(source, transparent: transparent, size: size, border: options.hasBorder)
            if output.data.count <= StickerSize.maxBytes {
                return Output(
                    data: output.data, format: output.format, size: output.size, hasBorder: output.hasBorder,
                    canGrow: size == options.size, isAnimated: false
                )
            }
            last = output
        }
        return last!
    }

    static func render(_ source: UIImage, transparent: Bool, size: Int, border: Bool) throws -> Output {
        let edge = CGFloat(size)
        var image: UIImage
        if border {
            // The stroke and shadow extend past the content, so the content is
            // fitted smaller and the margins bring the whole back to `size`.
            let thickness = max(edge / 20, 1)
            let blur = thickness / 2
            let margin = ceil(thickness + blur + thickness / 4)
            image = fitted(source, maxEdge: edge - 2 * margin)
            image = outlined(image, thickness: thickness)
            image = shadowed(image, blur: blur, offset: CGSize(width: 0, height: thickness / 4))
        } else {
            image = fitted(source, maxEdge: edge)
        }

        let usePNG = transparent || border
        guard let data = usePNG ? image.pngData() : image.jpegData(compressionQuality: 0.7), !data.isEmpty else {
            throw Error.encodingFailed
        }
        return Output(data: data, format: usePNG ? .png : .jpeg, size: size, hasBorder: border, canGrow: false, isAnimated: false)
    }

    // MARK: - Animated pipeline

    /// Keeps every frame. Passes the bytes through untouched when they already
    /// fit; otherwise scales each frame down the ladder, in the source's own
    /// container (GIF stays GIF, APNG stays PNG). The outline is not drawn on
    /// animations: outlining every frame makes them too heavy to fit.
    static func renderAnimated(
        _ data: Data, source: CGImageSource, format: StickerFormat, longEdge: Int, options: Options
    ) -> Output? {
        if data.count <= StickerSize.maxBytes, longEdge <= options.size {
            return Output(
                data: data, format: format, size: StickerSize.nearest(toLongEdge: longEdge), hasBorder: false,
                canGrow: false, isAnimated: true
            )
        }
        let ladder = ([options.size] + StickerSize.all.filter { $0 < options.size }).filter { $0 < longEdge }
        for size in ladder {
            guard let scaled = scaleAnimation(source, format: format, maxEdge: size) else { return nil }
            if scaled.count <= StickerSize.maxBytes {
                return Output(
                    data: scaled, format: format, size: size, hasBorder: false,
                    canGrow: size == options.size && size < longEdge, isAnimated: true
                )
            }
        }
        return nil
    }

    static func scaleAnimation(_ source: CGImageSource, format: StickerFormat, maxEdge: Int) -> Data? {
        let count = CGImageSourceGetCount(source)
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, format.utType.identifier as CFString, count, nil)
        else { return nil }
        let dictionaryKey = format == .gif ? kCGImagePropertyGIFDictionary : kCGImagePropertyPNGDictionary
        let loopKey = format == .gif ? kCGImagePropertyGIFLoopCount : kCGImagePropertyAPNGLoopCount
        CGImageDestinationSetProperties(destination, [dictionaryKey: [loopKey: 0]] as CFDictionary)

        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxEdge,
        ]
        for index in 0 ..< count {
            guard let frame = CGImageSourceCreateThumbnailAtIndex(source, index, thumbnailOptions as CFDictionary)
            else { return nil }
            let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
            let frameDictionary = properties?[dictionaryKey] as? [CFString: Any] ?? [:]
            var kept: [CFString: Any] = [:]
            for key in [kCGImagePropertyGIFDelayTime, kCGImagePropertyGIFUnclampedDelayTime,
                        kCGImagePropertyAPNGDelayTime, kCGImagePropertyAPNGUnclampedDelayTime] {
                if let value = frameDictionary[key] { kept[key] = value }
            }
            CGImageDestinationAddImage(destination, frame, [dictionaryKey: kept] as CFDictionary)
        }
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    // MARK: - Drawing

    /// Fits within `maxEdge`, never below one pixel on either side: a
    /// 3000×1 banner would otherwise round its short edge to zero and encode
    /// to nothing.
    static func fitted(_ image: UIImage, maxEdge: CGFloat) -> UIImage {
        let scale = maxEdge / max(image.size.width, image.size.height, 1)
        let size = CGSize(
            width: max((image.size.width * scale).rounded(), 1),
            height: max((image.size.height * scale).rounded(), 1)
        )
        return renderer(size: size).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
    }

    /// A solid outline around the opaque parts of the image, drawn by
    /// stamping the silhouette around a circle and colouring the union.
    static func outlined(_ image: UIImage, thickness: CGFloat, color: UIColor = .white, samples: Int = 16) -> UIImage {
        let size = CGSize(width: image.size.width + 2 * thickness, height: image.size.height + 2 * thickness)
        return renderer(size: size).image { context in
            for i in 0 ..< samples {
                let angle = CGFloat(i) / CGFloat(samples) * 2 * .pi
                let origin = CGPoint(x: thickness + cos(angle) * thickness, y: thickness + sin(angle) * thickness)
                image.draw(at: origin)
            }
            context.cgContext.setBlendMode(.sourceIn)
            color.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            context.cgContext.setBlendMode(.normal)
            image.draw(at: CGPoint(x: thickness, y: thickness))
        }
    }

    static func shadowed(_ image: UIImage, blur: CGFloat, offset: CGSize, color: UIColor = UIColor(white: 0.2, alpha: 0.333)) -> UIImage {
        let margin = blur + max(abs(offset.width), abs(offset.height))
        let size = CGSize(width: image.size.width + 2 * margin, height: image.size.height + 2 * margin)
        return renderer(size: size).image { context in
            context.cgContext.setShadow(offset: offset, blur: blur, color: color.cgColor)
            image.draw(at: CGPoint(x: margin, y: margin))
        }
    }

    static func hasAlpha(_ image: UIImage) -> Bool {
        guard let info = image.cgImage?.alphaInfo else { return false }
        switch info {
        case .none, .noneSkipFirst, .noneSkipLast: return false
        default: return true
        }
    }

    /// Scale 1 so points are pixels; the output is a file, not a screen.
    private static func renderer(size: CGSize) -> UIGraphicsImageRenderer {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        return UIGraphicsImageRenderer(size: size, format: format)
    }
}
