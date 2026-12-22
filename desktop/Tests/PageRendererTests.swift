import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

@main
struct PageRendererTests {
    static let options = RasterOptions(dpi: 72, maxWidth: 420, maxHeight: 594,
                                       canvasWidth: 420, canvasHeight: 594, jpegQuality: 98)

    static func main() async {
        do {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("pages-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: root) }
            let tests = PageRendererTests(root: root)
            try tests.pdfPages()
            try tests.layouts()
            try tests.photos()
            try await tests.failures()
            print("PageRendererTests passed")
        } catch {
            FileHandle.standardError.write(Data("PageRendererTests failed: \(error.localizedDescription)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    let root: URL

    func check(_ ok: Bool, _ message: String) throws {
        if !ok { throw PrintError(message) }
    }

    func render(_ input: URL, _ layout: Layout = Layout(), options: RasterOptions = options,
                color: String = "auto", directory: URL? = nil) throws -> [PreviewPage] {
        let folder = directory ?? root.appendingPathComponent(UUID().uuidString)
        if directory == nil {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }
        let request = RenderRequest(printer: "offline", input: input.path, directory: folder.path,
                                    layout: layout, color: color)
        return try PageRenderer.render(request, options: options)
    }

    // Decode the actual saved JPEG, including its real size, mode and edge pixels.
    struct Pixels {
        let width: Int
        let height: Int
        let gray: Bool
        let rgbx: [UInt8]

        init(_ page: PreviewPage) throws {
            guard let source = CGImageSourceCreateWithURL(page.url as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
                  let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let bitmap = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                         bytesPerRow: image.width * 4, space: space,
                                         bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
                  let address = bitmap.data else { throw PrintError("无法解码预览页。") }
            width = image.width
            height = image.height
            gray = image.colorSpace?.model == .monochrome
            bitmap.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            rgbx = Array(UnsafeBufferPointer(start: address.assumingMemoryBound(to: UInt8.self), count: width * height * 4))
        }

        func rgb(_ x: Int, _ y: Int) -> [Int] {
            let start = (y * width + x) * 4
            return rgbx[start..<(start + 3)].map(Int.init)
        }

        var blackBounds: CGRect {
            var left = width, top = height, right = -1, bottom = -1
            for y in 0..<height {
                for x in 0..<width where rgbx[(y * width + x) * 4] < 128 {
                    left = min(x, left)
                    top = min(y, top)
                    right = max(x, right)
                    bottom = max(y, bottom)
                }
            }
            if right < 0 { return .zero }
            return CGRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1)
        }
    }

    func verify(_ page: PreviewPage, _ label: String, _ landscape: Bool, _ expected: CGRect) throws {
        let pixels = try Pixels(page)
        try check(page.landscape == landscape && pixels.width == (landscape ? 594 : 420)
                  && pixels.height == (landscape ? 420 : 594), "\(label) 方向或画布错误。")
        let found = pixels.blackBounds
        try check(found.isEmpty == expected.isEmpty && abs(found.minX - expected.minX) <= 2
                  && abs(found.minY - expected.minY) <= 2 && abs(found.maxX - expected.maxX) <= 2
                  && abs(found.maxY - expected.maxY) <= 2, "\(label) 着墨范围 \(found)，预期 \(expected)。")
    }

    // Explicit page dictionaries keep /Rotate and nonzero media origins independent
    // of the PDF drawing and transform code being exercised.
    func pdf(_ pages: [(box: String, rotation: Int, marks: String)]) throws -> URL {
        let url = root.appendingPathComponent("混合 页面-\(UUID()).PDF")
        let kids = pages.indices.map { "\(3 + 2 * $0) 0 R" }.joined(separator: " ")
        var objects = ["<< /Type /Catalog /Pages 2 0 R >>",
                       "<< /Type /Pages /Count \(pages.count) /Kids [\(kids)] >>"]
        for page in pages {
            objects.append("<< /Type /Page /Parent 2 0 R /MediaBox [\(page.box)] /Rotate \(page.rotation) " +
                           "/Resources << >> /Contents \(objects.count + 2) 0 R >>")
            objects.append("<< /Length \(page.marks.utf8.count) >>\nstream\n\(page.marks)\nendstream")
        }
        var file = "%PDF-1.4\n"
        var xref = "xref\n0 \(objects.count + 1)\n0000000000 65535 f \n"
        for (i, object) in objects.enumerated() {
            xref += String(format: "%010d 00000 n \n", file.utf8.count)
            file += "\(i + 1) 0 obj\n\(object)\nendobj\n"
        }
        let offset = file.utf8.count
        file += xref + "trailer\n<< /Size \(objects.count + 1) /Root 1 0 R >>\nstartxref\n\(offset)\n%%EOF\n"
        try Data(file.utf8).write(to: url)
        return url
    }

    func pdfPages() throws {
        let mixed = try pdf([("0 0 190 270", 0, "20 120 60 120 re f"),
                             ("-40 10 150 280", 0, "-30 185 160 80 re f"),
                             ("0 0 190 270", 0, ""), ("0 0 190 270", 90, "")])
        let pages = try render(mixed)
        try check(pages.count == 4, "PDF 页数错误。")
        for (index, page) in pages.enumerated() {
            try check(page.url.lastPathComponent.hasPrefix(String(format: "page-%03d-", index + 1)), "页序错误。")
        }
        try verify(pages[0], "纵向", false, CGRect(x: 150, y: 177, width: 120, height: 240))
        try verify(pages[1], "横向票据", true, CGRect(x: 20, y: 71, width: 554, height: 277))
        try verify(pages[2], "空白", false, .zero)
        try verify(pages[3], "旋转空白", true, .zero)

        // At 200 dpi a half-inch by one-inch mark must stay 100 x 200 pixels.
        let inch = try pdf([("0 0 72 144", 0, "10 44 36 72 re f"),
                            ("10 20 82 164", 90, "28 56 36 72 re f")])
        var dpiOptions = Self.options
        dpiOptions.dpi = 200
        let original = try render(inch, Layout(scale: "original"), options: dpiOptions)
        try verify(original[0], "PDF 原始尺寸", false, CGRect(x: 160, y: 197, width: 100, height: 200))
        try verify(original[1], "PDF 旋转原始尺寸", true, CGRect(x: 197, y: 160, width: 200, height: 100))
        dpiOptions.dpi = 36
        let reduced = try render(inch, Layout(scale: "original"), options: dpiOptions)
        try verify(reduced[0], "PDF 低分辨率", false, CGRect(x: 201, y: 279, width: 18, height: 36))
        try verify(reduced[1], "PDF 旋转低分辨率", true, CGRect(x: 279, y: 201, width: 36, height: 18))

        let marks = "1 0 0 rg 10 120 100 100 re f 0 1 0 rg 10 20 100 100 re f"
        let rotations = try pdf([0, 90, 180, 270].map { ("10 20 110 220", $0, marks) })
        var exact = Self.options
        exact.canvasWidth = 100
        exact.canvasHeight = 200
        let rotated = try render(rotations, Layout(marginMM: 0), options: exact)
        try check(rotated.map(\.landscape) == [false, true, false, true], "PDF 方向错误。")
        for (i, page) in rotated.enumerated() {
            let pixels = try Pixels(page)
            let a = pixels.rgb(25, 25), b = pixels.rgb(pixels.width - 25, pixels.height - 25)
            let red = i == 0 || i == 3
            try check(a[red ? 0 : 1] > 240 && a[red ? 1 : 0] < 15 &&
                      b[red ? 1 : 0] > 240 && b[red ? 0 : 1] < 15, "PDF 旋转 \(i * 90)° 后色块错位。")
        }
    }

    func image(_ width: Int, _ height: Int, orientation: Int? = nil, paint: (CGContext) -> Void) throws -> URL {
        let type: UTType = orientation == nil ? .png : .jpeg
        let input = root.appendingPathComponent("\(UUID()).\(orientation == nil ? "png" : "JPEG")")
        guard let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                     bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let target = CGImageDestinationCreateWithURL(input as CFURL, type.identifier as CFString, 1, nil) else {
            throw PrintError("无法合成测试图片。")
        }
        bitmap.translateBy(x: 0, y: CGFloat(height))
        bitmap.scaleBy(x: 1, y: -1)
        paint(bitmap)
        guard let pixels = bitmap.makeImage() else { throw PrintError("无法创建测试像素。") }
        var properties: [CFString: Any] = [:]
        if let orientation {
            properties[kCGImagePropertyOrientation] = orientation
            properties[kCGImageDestinationLossyCompressionQuality] = 1.0
        }
        CGImageDestinationAddImage(target, pixels, properties as CFDictionary)
        guard CGImageDestinationFinalize(target) else { throw PrintError("无法保存测试图片。") }
        return input
    }

    func layouts() throws {
        let wide = CGRect(x: 0, y: 0, width: 160, height: 80)
        let receipt = CGRect(x: 10, y: 15, width: 160, height: 80)
        let cases: [(String, Int, Int, CGRect, Layout, Bool, CGRect)] = [
            ("短标题", 190, 270, CGRect(x: 10, y: 12, width: 160, height: 6), Layout(), false,
             CGRect(x: 50, y: 291, width: 320, height: 12)),
            ("小印章", 190, 270, CGRect(x: 120, y: 198, width: 40, height: 20), Layout(), false,
             CGRect(x: 170, y: 277, width: 80, height: 40)),
            ("单像素", 190, 270, CGRect(x: 189, y: 269, width: 1, height: 1), Layout(), false,
             CGRect(x: 209, y: 296, width: 2, height: 2)),
            ("近方形", 190, 270, CGRect(x: 15, y: 15, width: 105, height: 100), Layout(), false,
             CGRect(x: 105, y: 197, width: 210, height: 200)),
            ("固定原方向", 190, 270, receipt, Layout(orientation: "portrait"), false,
             CGRect(x: 50, y: 217, width: 320, height: 160)),
            ("适应纸张", 160, 80, wide, Layout(), true, CGRect(x: 20, y: 71, width: 554, height: 277)),
            ("无边距", 160, 80, wide, Layout(marginMM: 0), true, CGRect(x: 0, y: 61, width: 594, height: 297)),
            ("原始尺寸", 160, 80, wide, Layout(scale: "original"), true, CGRect(x: 217, y: 170, width: 160, height: 80)),
            ("禁止放大", 160, 80, wide, Layout(allowUpscale: false), true, CGRect(x: 217, y: 170, width: 160, height: 80)),
            ("强制纵向", 160, 80, wide, Layout(orientation: "portrait"), false, CGRect(x: 20, y: 202, width: 380, height: 190)),
            ("强制横向", 80, 160, CGRect(x: 0, y: 0, width: 80, height: 160), Layout(orientation: "landscape"), true,
             CGRect(x: 202, y: 20, width: 190, height: 380)),
            ("关闭检测", 190, 270, receipt, Layout(detectContent: false), false, CGRect(x: 40, y: 57, width: 320, height: 160)),
            ("独立裁剪", 190, 270, receipt, Layout(detectContent: false, autoCrop: true), false,
             CGRect(x: 20, y: 202, width: 380, height: 190)),
            ("去白边", 190, 270, CGRect(x: 20, y: 30, width: 60, height: 120), Layout(autoCrop: true), false,
             CGRect(x: 71, y: 20, width: 277, height: 554)),
            ("原始尺寸仍须缩小", 800, 400, CGRect(x: 0, y: 0, width: 800, height: 400), Layout(scale: "original"), true,
             CGRect(x: 20, y: 71, width: 554, height: 277))
        ]
        for (label, width, height, ink, layout, landscape, expected) in cases {
            let input = try image(width, height) { context in
                context.setFillColor(gray: 1, alpha: 1)
                context.fill(CGRect(x: 0, y: 0, width: width, height: height))
                context.setFillColor(gray: 0, alpha: 1)
                context.fill(ink)
            }
            let pages = try render(input, layout)
            try check(pages.count == 1, "\(label) 页数错误。")
            try verify(pages[0], label, landscape, expected)
        }

        // Faint edges constrain the scale and position without turning the receipt upright.
        let pale = try image(190, 270) { context in
            context.setFillColor(red: 0.97, green: 0.97, blue: 0.97, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 190, height: 270))
            context.setFillColor(gray: 0, alpha: 1)
            context.fill(receipt)
        }
        let page = try render(pale)[0]
        try verify(page, "浅色边缘", true, CGRect(x: 185, y: 41, width: 225, height: 113))
        let pixels = try Pixels(page)
        try check((243...251).contains(pixels.rgb(297, 395)[0]) && pixels.rgb(297, 410)[0] >= 253, "底部浅色内容丢失。")
        var capped = Self.options
        capped.maxWidth = 301
        capped.maxHeight = 501
        let horizontal = try render(pale, options: capped)[0]
        try check(horizontal.area == PreviewPage.Area(x: 46.0 / 594, y: 59.0 / 420, width: 501.0 / 594,
                                                       height: 301.0 / 420), "横向排版区域上限错误。")
        let portrait = try render(pale, Layout(orientation: "portrait", marginMM: 5.25))[0]
        try check(portrait.area == PreviewPage.Area(x: 11.0 / 420, y: 11.0 / 594, width: 398.0 / 420,
                                                     height: 572.0 / 594), "小数边距错误。")
    }

    func photos() throws {
        let transparent = try image(190, 270) { context in
            context.setFillColor(red: 1, green: 0, blue: 0, alpha: 0.5)
            context.fill(CGRect(x: 10, y: 15, width: 160, height: 80))
        }
        let alpha = try render(transparent)[0]
        let pixels = try Pixels(alpha)
        let center = pixels.rgb(297, 210)
        try check(alpha.landscape && pixels.rgb(5, 5).min()! >= 253 && center[0] > 248
                  && (120...135).contains(center[1]) && (120...135).contains(center[2]), "透明图片未正确合成白底。")
        let blank = try image(270, 190) { _ in }
        try verify(render(blank)[0], "全透明", true, .zero)

        // Left red, right green. The EXIF mirror/rotation determines the leading color.
        var exact = Self.options
        exact.canvasWidth = 32
        exact.canvasHeight = 64
        let layout = Layout(marginMM: 0)
        for orientation in 1...8 {
            let input = try image(64, 32, orientation: orientation) { context in
                context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
                context.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
                context.setFillColor(red: 0, green: 1, blue: 0, alpha: 1)
                context.fill(CGRect(x: 32, y: 0, width: 32, height: 32))
            }
            let page = try render(input, layout, options: exact, color: "color")[0]
            let photo = try Pixels(page)
            let landscape = orientation <= 4
            let first = photo.rgb(16, 16)
            let last = photo.rgb(photo.width - 16, photo.height - 16)
            let red = [1, 4, 5, 6].contains(orientation)
            try check(page.landscape == landscape && photo.width == (landscape ? 64 : 32)
                      && photo.height == (landscape ? 32 : 64) && !photo.gray
                      && first[red ? 0 : 1] > 240 && first[red ? 1 : 0] < 15
                      && last[red ? 1 : 0] > 240 && last[red ? 0 : 1] < 15,
                      "EXIF 方向 \(orientation) 错误，色块 \(first) 和 \(last)。")
            if orientation == 6 {
                let gray = try Pixels(render(input, layout, options: exact, color: "gray")[0])
                try check(gray.gray && gray.width == 32 && gray.height == 64
                          && gray.rgb(16, 16)[0] < gray.rgb(16, 48)[0], "灰度转换错误。")
            }
        }
    }

    func failures() async throws {
        let output = root.appendingPathComponent("rollback")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let marker = output.appendingPathComponent("保留")
        try Data([1]).write(to: marker)
        func reject(_ input: URL, layout: Layout = Layout(), options: RasterOptions = Self.options,
                    message: String) throws {
            do {
                _ = try render(input, layout, options: options, directory: output)
            } catch let error as PrintError {
                try check(error.message.contains(message), "错误信息不符：\(error.message)")
                return
            }
            throw PrintError("未拒绝错误输入：\(message)")
        }
        let huge = try pdf([("0 0 100 200", 0, "0 0 50 50 re f"), ("0 0 9000 9000", 0, "")])
        try reject(huge, message: "第 2 页")
        try reject(huge, layout: Layout(marginMM: 104.9), message: "页边距")
        try reject(huge, layout: Layout(marginMM: .nan), message: "页边距")
        var oversized = Self.options
        oversized.canvasHeight = Int.max
        try reject(huge, options: oversized, message: "画布")
        let invalid = root.appendingPathComponent("bad.jpg")
        try Data([0, 1, 2]).write(to: invalid)
        try reject(invalid, message: "图片")
        for orientation in [nil, 6] as [Int?] {
            let input = try image(384, 512, orientation: orientation) { context in
                for y in stride(from: 0, to: 512, by: 16) {
                    context.fill(CGRect(x: 5, y: y, width: 374, height: 8))
                }
            }
            let complete = try Data(contentsOf: input)
            for percent in [42, 90, 99] {
                try complete.prefix(complete.count * percent / 100).write(to: input)
                try reject(input, message: "图片")
            }
        }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try render(huge, directory: output)
        }
        do {
            _ = try await cancelled.value
            throw PrintError("未响应取消。")
        } catch is CancellationError {}
        let remaining = try FileManager.default.contentsOfDirectory(atPath: output.path)
        try check(remaining == [marker.lastPathComponent], "失败或取消后残留文件，或误删已有文件。")
    }
}
