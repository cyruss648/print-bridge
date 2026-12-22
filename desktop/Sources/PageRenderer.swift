import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum PageRenderer {
    static func render(_ request: RenderRequest, options: RasterOptions) throws -> [PreviewPage] {
        try Task.checkCancellation()
        let layout = request.layout
        guard ["auto", "portrait", "landscape"].contains(layout.orientation),
              ["fit", "original"].contains(layout.scale), (0..<105).contains(layout.marginMM),
              ["auto", "color", "gray"].contains(request.color) else {
            throw PrintError("请检查纸张方向、缩放、页边距和色彩设置。")
        }
        guard options.dpi > 0, options.maxWidth >= 0, options.maxHeight >= 0,
              (1...100).contains(options.jpegQuality),
              options.canvasWidth < options.canvasHeight,
              validSize(options.canvasWidth, options.canvasHeight) else {
            throw PrintError("请检查分辨率、画布尺寸和图像质量。")
        }
        let area = try printArea(options, margin: layout.marginMM)
        let input = URL(fileURLWithPath: request.input)
        let directory = URL(fileURLWithPath: request.directory, isDirectory: true)
        guard (try? input.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
            throw PrintError("无法读取源文件，请检查文件和访问权限。")
        }
        let pdf: CGPDFDocument?
        switch input.pathExtension.lowercased() {
        case "pdf":
            guard let document = CGPDFDocument(input as CFURL), document.isUnlocked, document.numberOfPages > 0 else {
                throw PrintError("无法打开 PDF，请确认文件完整、未加密且包含页面。")
            }
            pdf = document
        case "png", "jpg", "jpeg":
            pdf = nil
        default:
            throw PrintError("仅支持 PDF、JPEG 和 PNG 文件。")
        }

        var pages: [PreviewPage] = []
        do {
            for number in 1...(pdf?.numberOfPages ?? 1) {
                try autoreleasepool {
                    try Task.checkCancellation()
                    let source: CGContext
                    if let pdf {
                        source = try rasterize(pdf, number: number, dpi: options.dpi)
                    } else {
                        source = try decode(input)
                    }
                    let (image, guide) = try compose(source, layout: layout, options: options, area: area)
                    let page = try PageRaster.save(image, number: number, directory: directory, area: guide,
                                                   quality: options.jpegQuality, grayscale: request.color == "gray")
                    pages.append(page)
                }
            }
            try Task.checkCancellation()
            return pages
        } catch {
            // PageRaster never overwrites files. Only roll back pages saved by this call.
            for page in pages { try? FileManager.default.removeItem(at: page.url) }
            if error is CancellationError || error is PrintError { throw error }
            throw PrintError("保存预览页失败，请检查目录权限和剩余空间。")
        }
    }

    // Check dimensions before asking ImageIO to decompress or Quartz to allocate.
    private static func validSize(_ width: Int, _ height: Int) -> Bool {
        width > 0 && height > 0 && width <= 65_535 && height <= 65_535 && width <= 48_000_000 / height
    }

    private static func rasterize(_ pdf: CGPDFDocument, number: Int, dpi: Int) throws -> CGContext {
        guard let page = pdf.page(at: number), page.rotationAngle % 90 == 0 else {
            throw PrintError("无法读取 PDF 第 \(number) 页或其旋转角度。")
        }
        // The media box retains marks outside the crop box. Quartz's drawing
        // transform already includes /Rotate and the (possibly nonzero) origin.
        let box = page.getBoxRect(.mediaBox)
        let swap = page.rotationAngle % 180 != 0
        let points = CGRect(x: 0, y: 0, width: swap ? box.height : box.width, height: swap ? box.width : box.height)
        let w = points.width * CGFloat(dpi) / 72
        let h = points.height * CGFloat(dpi) / 72
        guard box.origin.x.isFinite, box.origin.y.isFinite, !box.isEmpty,
              let width = Int(exactly: w.rounded(.up)), let height = Int(exactly: h.rounded(.up)),
              validSize(width, height), let context = PageRaster.context(width: width, height: height, gray: false) else {
            throw PrintError("PDF 第 \(number) 页尺寸无效或过大，请降低分辨率。")
        }
        // Quartz can center a small page without enlarging it. Apply the DPI
        // scale explicitly, keeping any fractional pixel padding below the page.
        context.translateBy(x: 0, y: CGFloat(height) - h)
        context.scaleBy(x: CGFloat(dpi) / 72, y: CGFloat(dpi) / 72)
        context.concatenate(page.getDrawingTransform(.mediaBox, rect: points, rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(page)
        return context
    }

    private static func decode(_ url: URL) throws -> CGContext {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source) as String?,
              type == UTType.png.identifier || type == UTType.jpeg.identifier,
              let metadata = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = metadata[kCGImagePropertyPixelWidth] as? Int,
              let height = metadata[kCGImagePropertyPixelHeight] as? Int else {
            throw PrintError("无法读取图片，请检查 JPEG 或 PNG 文件是否完整。")
        }
        guard validSize(width, height) else { throw PrintError("图片尺寸无效或过大，请降低分辨率。") }
        // ImageIO can report a complete image even when the last rows are missing.
        let settings = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        guard hasImageEnd(data, jpeg: type == UTType.jpeg.identifier),
              let image = CGImageSourceCreateImageAtIndex(source, 0, settings),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              image.width == width, image.height == height else {
            throw PrintError("图片解码失败，请检查文件是否完整。")
        }
        let orientation = (metadata[kCGImagePropertyOrientation] as? UInt32)
            .flatMap(CGImagePropertyOrientation.init(rawValue:)) ?? .up
        let transform = CIImage(cgImage: image).orientationTransform(for: orientation)
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        let size = rect.applying(transform).size
        guard let context = PageRaster.context(width: Int(size.width), height: Int(size.height), gray: false)
        else { throw PrintError("无法创建图片画布，请降低分辨率。") }
        // Analyse the same orientation and white-composited pixels we will print.
        context.concatenate(transform)
        context.draw(image, in: rect)
        return context
    }

    private static func hasImageEnd(_ data: Data, jpeg: Bool) -> Bool {
        if jpeg {
            let end = Data([0xff, 0xd9])
            if data.suffix(2) == end { return true }
            // Allow trailing data but don't mistake an embedded thumbnail's EOI
            // for the end of the main scan.
            guard let scan = data.range(of: Data([0xff, 0xda]), options: .backwards) else { return false }
            return data.range(of: end, options: .backwards, in: scan.upperBound..<data.endIndex) != nil
        }
        let end = Data([0, 0, 0, 0, 0x49, 0x45, 0x4e, 0x44, 0xae, 0x42, 0x60, 0x82]) // IEND and CRC
        return data.range(of: end, options: .backwards) != nil
    }

    private static func printArea(_ options: RasterOptions, margin: Double) throws -> CGRect {
        let w = options.canvasWidth, h = options.canvasHeight
        var width = w - 2 * Int((margin * Double(w) / 210).rounded())
        var height = h - 2 * Int((margin * Double(h) / 297).rounded())
        if options.maxWidth > 0 { width = min(width, options.maxWidth) }
        if options.maxHeight > 0 { height = min(height, options.maxHeight) }
        guard width > 0, height > 0 else { throw PrintError("页边距过大，已无可用的排版区域。") }
        return CGRect(x: (w - width) / 2, y: (h - height) / 2, width: width, height: height)
    }

    private struct Bounds {
        var left = Int.max, top = Int.max, right = -1, bottom = -1

        mutating func include(_ x: Int, _ y: Int) {
            left = min(left, x)
            right = max(right, x)
            top = min(top, y)
            bottom = y
        }

        var rect: CGRect {
            guard right >= left else { return .zero }
            return CGRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1)
        }
    }

    private static func measure(_ source: CGContext) throws -> (bounds: CGRect, ink: CGRect) {
        // PageRaster's color context is sRGB, 8-bit RGBX, first row at the top.
        guard let data = source.data, source.bitsPerPixel == 32, source.alphaInfo == .noneSkipLast else {
            throw PrintError("无法读取页面像素。")
        }
        var bounds = Bounds(), ink = Bounds()
        for y in 0..<source.height {
            if y % 128 == 0 { try Task.checkCancellation() }
            let row = data.advanced(by: y * source.bytesPerRow).assumingMemoryBound(to: UInt8.self)
            for x in 0..<source.width {
                let i = x * 4
                if row[i] == 255 && row[i + 1] == 255 && row[i + 2] == 255 { continue }
                bounds.include(x, y)
                // Only use ink more than 4% away from white for direction and centering.
                let r = 255 - Int(row[i]), g = 255 - Int(row[i + 1]), b = 255 - Int(row[i + 2])
                if r * r + g * g + b * b > 312 { ink.include(x, y) } // 3 * (255 * 0.04)^2
            }
        }
        return (bounds.rect, ink.rect)
    }

    private static func compose(_ source: CGContext, layout: Layout, options: RasterOptions,
                                area: CGRect) throws -> (CGImage, PreviewPage.Area) {
        try Task.checkCancellation()
        let page = CGRect(x: 0, y: 0, width: source.width, height: source.height)
        let originalLandscape = page.width > page.height
        var landscape = layout.orientation == "auto" ? originalLandscape : layout.orientation == "landscape"
        var frame = page, bounds = page, content = page
        if layout.detectContent || layout.autoCrop {
            let marks = try measure(source)
            let ink = marks.ink
            if !ink.isEmpty {
                let short = min(ink.width, ink.height), long = max(ink.width, ink.height)
                let reliable = ink.width * ink.height * 20 >= page.width * page.height
                    && short * 20 >= min(page.width, page.height) && long * 100 > short * 105
                let detect = layout.detectContent && reliable
                if detect && layout.orientation == "auto" { landscape = ink.width > ink.height }
                bounds = marks.bounds
                content = ink
                if layout.autoCrop || (detect && landscape != originalLandscape) { frame = bounds }
            }
        }

        let width = landscape ? options.canvasHeight : options.canvasWidth
        let height = landscape ? options.canvasWidth : options.canvasHeight
        let limits = landscape
            ? CGRect(x: area.minY, y: area.minX, width: area.height, height: area.width)
            : area
        var scale = min(limits.width / frame.width, limits.height / frame.height)
        if layout.scale == "original" || !layout.allowUpscale { scale = min(scale, 1) }
        let w = max(1, (bounds.width * scale).rounded())
        let h = max(1, (bounds.height * scale).rounded())
        // Center the visible ink, clamping all nonwhite pixels inside the guide.
        let x = (CGFloat(width) / 2 - (content.midX - bounds.minX) * w / bounds.width).rounded()
        let y = (CGFloat(height) / 2 - (content.midY - bounds.minY) * h / bounds.height).rounded()
        let left = max(limits.minX, min(x, limits.maxX - w))
        let top = max(limits.minY, min(y, limits.maxY - h))
        try Task.checkCancellation()
        guard let cropped = source.makeImage()?.cropping(to: bounds),
              let canvas = PageRaster.context(width: width, height: height, gray: false) else {
            throw PrintError("无法创建排版画布，请降低分辨率。")
        }
        // Image cropping uses top-left coordinates, Quartz drawing uses bottom-left.
        canvas.draw(cropped, in: CGRect(x: left, y: CGFloat(height) - top - h, width: w, height: h))
        guard let result = canvas.makeImage() else { throw PrintError("无法生成排版页面。") }
        let guide = PreviewPage.Area(x: limits.minX / CGFloat(width), y: limits.minY / CGFloat(height),
                                     width: limits.width / CGFloat(width), height: limits.height / CGFloat(height))
        return (result, guide)
    }
}
