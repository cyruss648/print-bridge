import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Store only newly rendered pixels. No source photo metadata goes into a print job.
enum PageRaster {
    static func save(_ image: CGImage, number: Int, directory: URL, area: PreviewPage.Area,
                     quality: Int, grayscale: Bool) throws -> PreviewPage {
        try Task.checkCancellation()
        guard number > 0, directory.isFileURL, (1...100).contains(quality) else {
            throw PrintError("请检查排版页码和图像质量。")
        }
        let raster: CGImage
        if grayscale && image.colorSpace?.model != .monochrome {
            guard let context = context(width: image.width, height: image.height, gray: true) else {
                throw PrintError("无法创建灰度画布，请降低分辨率。")
            }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            guard let gray = context.makeImage() else { throw PrintError("灰度转换失败。") }
            raster = gray
        } else {
            raster = image
        }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw PrintError("无法创建预览图。") }
        let properties = [kCGImageDestinationLossyCompressionQuality: Double(quality) / 100] as CFDictionary
        CGImageDestinationAddImage(destination, raster, properties)
        guard CGImageDestinationFinalize(destination) else { throw PrintError("生成预览图失败。") }
        let bytes = data as Data
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let name = String(format: "page-%03d-", number) + digest + ".jpg"
        let url = directory.appendingPathComponent(name)
        try Task.checkCancellation()
        try bytes.write(to: url, options: .withoutOverwriting)
        return PreviewPage(path: url.path, landscape: raster.width > raster.height, area: area)
    }

    static func context(width: Int, height: Int, gray: Bool) -> CGContext? {
        let space = gray ? CGColorSpaceCreateDeviceGray() : CGColorSpace(name: CGColorSpace.sRGB)!
        let info: CGImageAlphaInfo = gray ? .none : .noneSkipLast
        guard width > 0, height > 0, width <= 48_000_000 / height,
              let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                     bytesPerRow: 0, space: space, bitmapInfo: info.rawValue) else { return nil }
        bitmap.setFillColor(gray: 1, alpha: 1)
        bitmap.fill(CGRect(x: 0, y: 0, width: width, height: height))
        bitmap.interpolationQuality = .high
        return bitmap
    }
}
