import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum PreviewData {
    static func read(_ url: URL) -> Data? {
        // ImageIO can report a complete JPEG even when its end marker is missing.
        guard url.isFileURL, let bytes = try? Data(contentsOf: url),
              bytes.suffix(2).elementsEqual([0xFF, 0xD9]),
              let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              CGImageSourceGetType(source) as String? == UTType.jpeg.identifier
        else { return nil }

        // Every page produced by the app carries its content digest in its filename.
        let name = url.lastPathComponent
        if let prefix = name.range(of: #"^page-[0-9]{3,}-"#, options: .regularExpression) {
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            guard name[prefix.upperBound...] == "\(digest).jpg" else { return nil }
        }
        return bytes
    }
}

enum PDFExport {
    private enum ExportError: LocalizedError {
        case empty, destination, preview(Int), invalidPDF

        var errorDescription: String? {
            switch self {
            case .empty: return "请选择至少一页再导出 PDF。"
            case .destination: return "请另选本地 PDF 保存位置，不能覆盖预览图。"
            case .preview(let page): return "无法读取第 \(page) 页的 JPEG 预览图，请重新生成预览。"
            case .invalidPDF: return "无法生成完整的 PDF 文件。"
            }
        }
    }

    static func write(pages: [(url: URL, landscape: Bool)], to destination: URL) throws {
        guard !pages.isEmpty else { throw ExportError.empty }
        guard destination.isFileURL,
              !pages.contains(where: { $0.url.standardizedFileURL == destination.standardizedFileURL })
        else { throw ExportError.destination }

        // Only replace the destination once Quartz has finalized a readable document.
        let data = NSMutableData()
        try render(pages, into: data)
        guard let provider = CGDataProvider(data: data),
              let document = CGPDFDocument(provider),
              document.numberOfPages == pages.count else { throw ExportError.invalidPDF }
        try data.write(to: destination, options: .atomic)
    }

    private static func previewImage(at url: URL) -> CGImage? {
        guard let bytes = PreviewData.read(url),
              let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(
                  source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
              ),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete
        else { return nil }
        return image
    }

    private static func render(_ pages: [(url: URL, landscape: Bool)], into data: NSMutableData) throws {
        guard let consumer = CGDataConsumer(data: data),
              let context = CGContext(consumer: consumer, mediaBox: nil, nil)
        else { throw ExportError.invalidPDF }
        defer { context.closePDF() }

        let short: CGFloat = 210 * 72 / 25.4
        let long: CGFloat = 297 * 72 / 25.4
        for (index, page) in pages.enumerated() {
            try autoreleasepool {
                guard let image = previewImage(at: page.url) else {
                    throw ExportError.preview(index + 1)
                }

                var paper = CGRect(x: 0, y: 0, width: page.landscape ? long : short,
                                   height: page.landscape ? short : long)
                let scale = min(paper.width / CGFloat(image.width), paper.height / CGFloat(image.height))
                let width = CGFloat(image.width) * scale
                let height = CGFloat(image.height) * scale
                let frame = CGRect(x: (paper.width - width) / 2, y: (paper.height - height) / 2,
                                   width: width, height: height)

                // The preview is already oriented. Quartz PDF coordinates use the lower-left origin.
                context.beginPage(mediaBox: &paper)
                context.setFillColor(gray: 1, alpha: 1)
                context.fill(paper)
                context.draw(image, in: frame)
                context.endPage()
            }
        }
    }
}
