import CoreGraphics
import Foundation
import ImageIO

enum SheetComposer {
    static func compose(_ pages: [PreviewPage], perSide: Int, orientation: String, grayscale: Bool,
                        directory: URL, quality: Int = 94) throws -> [PreviewPage] {
        try Task.checkCancellation()
        guard [2, 4].contains(perSide), !pages.isEmpty, ["auto", "portrait", "landscape"].contains(orientation),
              (try FileManager.default.contentsOfDirectory(atPath: directory.path)).isEmpty else {
            throw PrintError("无法合并页面，请检查排版选项。")
        }
        var sides: [PreviewPage] = []
        var finished = false
        defer { if !finished { for side in sides { try? FileManager.default.removeItem(at: side.url) } } }
        for start in stride(from: 0, to: pages.count, by: perSide) {
            let group = pages[start..<min(start + perSide, pages.count)]
            let wide = group.filter(\.landscape).count
            let sourceWide = wide * 2 == group.count ? pages[start].landscape : wide * 2 > group.count
            let landscape = orientation == "auto" ? (perSide == 2 ? !sourceWide : sourceWide) : orientation == "landscape"
            let side = try autoreleasepool {
                let first = pages[start]
                let raster = try read(first)
                let short = min(raster.width, raster.height)
                let long = max(raster.width, raster.height)
                let width = landscape ? long : short
                let height = landscape ? short : long
                guard let canvas = PageRaster.context(width: width, height: height, gray: grayscale)
                else { throw PrintError("无法分配合并画布。") }
                var area = first.area ?? PreviewPage.Area(x: 0, y: 0, width: 1, height: 1)
                if landscape != first.landscape {
                    area = .init(x: area.y, y: area.x, width: area.height, height: area.width)
                }
                let cols = perSide == 4 || landscape ? 2 : 1
                let rows = perSide / cols
                let w = area.width * Double(width) / Double(cols)
                let h = area.height * Double(height) / Double(rows)
                for (cell, page) in group.enumerated() {
                    try Task.checkCancellation()
                    try autoreleasepool {
                        let image = cell == 0 ? raster : try read(page)
                        guard image.width == (page.landscape ? long : short),
                              image.height == (page.landscape ? short : long)
                        else { throw PrintError("页面尺寸不一致，请重新生成预览。") }
                        let factor = min(w / Double(image.width), h / Double(image.height))
                        let imageW = Double(image.width) * factor
                        let imageH = Double(image.height) * factor
                        let x = area.x * Double(width) + Double(cell % cols) * w + (w - imageW) / 2
                        let top = area.y * Double(height) + Double(cell / cols) * h + (h - imageH) / 2
                        let y = Double(height) - top - imageH
                        canvas.draw(image, in: CGRect(x: x, y: y, width: imageW, height: imageH))
                    }
                }
                guard let output = canvas.makeImage() else { throw PrintError("合并排版失败。") }
                return try PageRaster.save(output, number: sides.count + 1, directory: directory,
                                           area: area, quality: quality, grayscale: grayscale)
            }
            sides.append(side)
        }
        finished = true
        return sides
    }

    private static func read(_ page: PreviewPage) throws -> CGImage {
        try Task.checkCancellation()
        guard let data = PreviewData.read(page.url),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else {
            throw PrintError("合并时无法读取预览页，请重新生成预览。")
        }
        return image
    }
}
