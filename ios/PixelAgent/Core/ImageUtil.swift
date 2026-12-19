import Foundation
import UIKit

enum ImageUtil {

    static func clampQuality(_ quality: Int) -> Int {
        return PAHttpUtil.clampInt(quality, 1, 100)
    }

    /// Scales the image down so its width is at most `maxWidth` (0 / negative = no limit).
    static func resize(_ image: UIImage, maxWidth: Int) -> UIImage {
        guard maxWidth > 0 else { return image }
        let size = image.size
        guard size.width > 0, size.height > 0 else { return image }
        if size.width <= CGFloat(maxWidth) { return image }
        let ratio = CGFloat(maxWidth) / size.width
        let newSize = CGSize(width: CGFloat(maxWidth), height: (size.height * ratio).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: newSize, format: format)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: newSize))
        }
    }

    static func jpegData(_ image: UIImage, quality: Int) -> Data? {
        let q = CGFloat(clampQuality(quality)) / 100.0
        return image.jpegData(compressionQuality: q)
    }

    struct Encoded {
        let data: Data
        let width: Int
        let height: Int
    }

    static func encode(_ image: UIImage, maxWidth: Int, quality: Int) -> Encoded? {
        let scaled = resize(image, maxWidth: maxWidth)
        guard let data = jpegData(scaled, quality: quality) else { return nil }
        let scale = scaled.scale <= 0 ? 1.0 : scaled.scale
        let w = Int((scaled.size.width * scale).rounded())
        let h = Int((scaled.size.height * scale).rounded())
        return Encoded(data: data, width: w, height: h)
    }

    /// Decodes JPEG/PNG data, optionally scales to maxWidth and re-encodes as JPEG.
    static func reencode(_ data: Data, maxWidth: Int, quality: Int) -> Encoded? {
        guard let image = UIImage(data: data) else { return nil }
        return encode(image, maxWidth: maxWidth, quality: quality)
    }

    /// Pixel dimensions of encoded image data.
    static func pixelSize(_ data: Data) -> (width: Int, height: Int)? {
        guard let image = UIImage(data: data) else { return nil }
        let scale = image.scale <= 0 ? 1.0 : image.scale
        return (Int((image.size.width * scale).rounded()), Int((image.size.height * scale).rounded()))
    }
}
