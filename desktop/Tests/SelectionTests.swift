import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

@main
struct SelectionTests {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    private static func check(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        if try !condition() { throw Failure(message) }
    }

    private static func expectFailure(_ name: String, _ action: () throws -> Void) throws {
        do {
            try action()
        } catch {
            return
        }
        throw Failure("Expected failure: \(name)")
    }

    static func main() {
        do {
            try run()
        } catch {
            FileHandle.standardError.write(Data("SelectionTests failed: \(error)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    private static func run() throws {
        try testSelection()
        try testSheets()
        let files = FileManager.default
        let root = ProcessInfo.processInfo.environment["TMPDIR"].map { URL(fileURLWithPath: $0) }
            ?? files.temporaryDirectory
        let directory = root.appendingPathComponent("selection-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: directory) }
        try testPreviewData(in: directory)
        try testExport(in: directory)
        print("SelectionTests passed")
    }

    private static func testSelection() throws {
        try check(PageSelection.indices("1,3-5", count: 5) == [0, 2, 3, 4], "1-based ranges")
        try check(PageSelection.indices(" 5， 2 - 4, 3-5，2,1-1 ", count: 5) == [0, 1, 2, 3, 4],
                  "mixed separators, spaces, ordering and overlap")
        try check(PageSelection.indices("1", count: 1) == [0], "single page")
        let invalid = ["", " \n", ",", "1,", "，2", "1,,2", "1， ,2", "1--2", "-", "-1", "3-",
                       "1-2-3", "2-1", "0", "1-6", "6", "1,+2", "1 2", "1.0", "a", "9999999999999999999999"]
        for (input, count) in invalid.map({ ($0, 5) }) + [("1", 0), ("1", -1)] {
            do {
                _ = try PageSelection.indices(input, count: count)
                throw Failure("Accepted invalid input '\(input)' for \(count) pages")
            } catch let error as LocalizedError {
                let message = error.localizedDescription.unicodeScalars
                try check(message.contains { (0x4E00...0x9FFF).contains($0.value) }, "Missing Chinese error for '\(input)'")
            }
        }
    }

    private static func testSheets() throws {
        // Compute the independent expectation by rounding up each same-orientation run.
        for length in 0...8 {
            for mask in 0..<(1 << length) {
                let pages = (0..<length).map { mask & (1 << $0) != 0 }
                var first = 0
                var expected = 0
                while first < length {
                    let end = pages[first...].firstIndex { $0 != pages[first] } ?? length
                    expected += (end - first + 1) / 2
                    first = end
                }
                try check(PageSelection.sheetCount(landscape: pages, duplex: false) == length, "simplex \(pages)")
                try check(PageSelection.sheetCount(landscape: pages, duplex: true) == expected, "duplex \(pages)")
            }
        }
    }

    private typealias RGB = (UInt8, UInt8, UInt8)
    private static let colors: [RGB] = [(255, 0, 0), (0, 255, 0), (0, 0, 255), (255, 255, 0)]
    private static let space = CGColorSpace(name: CGColorSpace.sRGB)!

    // Explicit top-to-bottom RGB rows give the fixture an orientation independent of PDF drawing.
    private static func makeJPEG(_ url: URL, width: Int, height: Int, offset: Int) throws {
        var bytes = Data(capacity: width * height * 3)
        for y in 0..<height {
            for x in 0..<width {
                let corner = (y < height / 2 ? 0 : 2) + (x < width / 2 ? 0 : 1)
                let marker = min(x, width - 1 - x) < width / 6 && min(y, height - 1 - y) < height / 6
                let rgb: RGB = marker ? colors[(corner + offset) % 4] : (0, 0, 0)
                bytes.append(rgb.0)
                bytes.append(rgb.1)
                bytes.append(rgb.2)
            }
        }
        guard let provider = CGDataProvider(data: bytes as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 24,
                                  bytesPerRow: width * 3, space: space, bitmapInfo: [], provider: provider,
                                  decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let output = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw Failure("Cannot create test JPEG") }
        CGImageDestinationAddImage(output, image, [kCGImageDestinationLossyCompressionQuality: 1.0] as CFDictionary)
        try check(CGImageDestinationFinalize(output), "Cannot save test JPEG")
    }

    private static func checkPixel(_ page: CGPDFPage, x: CGFloat, y: CGFloat, expected: RGB) throws {
        // Render one sample in PDF coordinates, independent of bitmap row storage order.
        let format = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                      space: space, bitmapInfo: format), let data = context.data
        else { throw Failure("Cannot create PDF sample bitmap") }
        context.translateBy(x: 0.5 - x, y: 0.5 - y)
        context.drawPDFPage(page)
        let observed = withExtendedLifetime(context) {
            Array(UnsafeRawBufferPointer(start: data, count: 3))
        }
        try check(zip(observed, [expected.0, expected.1, expected.2]).allSatisfy { abs(Int($0) - Int($1)) < 35 },
                  "Page \(page.pageNumber) at \(x),\(y) expected \(expected), got \(observed)")
    }

    private static func testPreviewData(in directory: URL) throws {
        let plain = directory.appendingPathComponent("original.jpg")
        let replacement = directory.appendingPathComponent("replacement.jpg")
        try makeJPEG(plain, width: 120, height: 240, offset: 0)
        try makeJPEG(replacement, width: 120, height: 240, offset: 1)
        let jpeg = try Data(contentsOf: plain)
        let other = try Data(contentsOf: replacement)
        try check(jpeg != other && PreviewData.read(plain) == jpeg, "Invalid JPEG fixtures")

        let digest = SHA256.hash(data: jpeg).map { String(format: "%02x", $0) }.joined()
        let page = directory.appendingPathComponent("page-001-\(digest).jpg")
        try jpeg.write(to: page)
        try check(PreviewData.read(page) == jpeg, "Matching digest rejected")
        let output = directory.appendingPathComponent("verified.pdf")
        let fresh = directory.appendingPathComponent("new.pdf")
        let pages = [(url: replacement, landscape: false), (url: page, landscape: false)]
        // Both same-size JPEGs must decode before testing substitution on the second page.
        try PDFExport.write(pages: pages, to: output)
        let original = try Data(contentsOf: output)
        for (reason, bytes) in [("substituted JPEG", other), ("truncated JPEG", jpeg.dropLast(2))] {
            try bytes.write(to: page, options: .atomic)
            try check(PreviewData.read(page) == nil, "Accepted \(reason)")
            try expectFailure(reason) { try PDFExport.write(pages: pages, to: output) }
            try check(Data(contentsOf: output) == original, "\(reason) changed existing PDF")
            try expectFailure(reason) { try PDFExport.write(pages: pages, to: fresh) }
            try check(!FileManager.default.fileExists(atPath: fresh.path), "\(reason) left a partial PDF")
        }

        let later = directory.appendingPathComponent("page-1000-\(digest).jpg")
        try jpeg.write(to: later)
        try check(PreviewData.read(later) == jpeg, "Rejected matching four-digit page")
        try other.write(to: later)
        try check(PreviewData.read(later) == nil, "Skipped digest on four-digit page")
        let malformed = directory.appendingPathComponent("page-001-\(digest.dropLast()).jpg")
        try jpeg.write(to: malformed)
        try check(PreviewData.read(malformed) == nil, "Ignored malformed digest")
    }

    private static func testExport(in directory: URL) throws {
        let output = directory.appendingPathComponent("mixed.pdf")
        let sizes = [(120, 240), (300, 150), (180, 180)]
        let images = try sizes.enumerated().map { index, size in
            let url = directory.appendingPathComponent("\(sizes.count - index).jpg")
            try makeJPEG(url, width: size.0, height: size.1, offset: index)
            return url
        }
        // The last page reuses a portrait image on landscape paper.
        let order: [(image: Int, landscape: Bool)] = [(0, false), (1, true), (2, false), (0, true)]
        let pages = order.map { (url: images[$0.image], landscape: $0.landscape) }
        try Data("old contents".utf8).write(to: output)
        try PDFExport.write(pages: pages, to: output)
        guard let pdf = CGPDFDocument(output as CFURL) else { throw Failure("Unreadable PDF") }
        try check(pdf.numberOfPages == pages.count, "Wrong page count")
        for index in pages.indices {
            guard let page = pdf.page(at: index + 1) else { throw Failure("Missing page \(index + 1)") }
            let box = page.getBoxRect(.mediaBox)
            let wide = pages[index].landscape
            try check(abs(box.width - (wide ? 841.89 : 595.28)) < 0.1 &&
                      abs(box.height - (wide ? 595.28 : 841.89)) < 0.1 &&
                      page.rotationAngle == 0 && page.getBoxRect(.cropBox) == box, "Wrong A4 box on page \(index + 1)")
            let source = order[index].image
            let ratio = CGFloat(sizes[source].0) / CGFloat(sizes[source].1)
            let width = min(box.width, box.height * ratio)
            let height = min(box.height, box.width / ratio)
            for corner in 0..<4 {
                let x = box.midX + (corner % 2 == 0 ? -0.45 : 0.45) * width
                let y = box.midY + (corner < 2 ? 0.45 : -0.45) * height
                try checkPixel(page, x: x, y: y, expected: colors[(corner + source) % 4])
            }
            for sign: CGFloat in [-1, 1] {
                let x = width < box.width ? box.midX + sign * (width / 2 + 3) : box.midX
                let y = height < box.height ? box.midY + sign * (height / 2 + 3) : box.midY
                try checkPixel(page, x: x, y: y, expected: (255, 255, 255))
            }
        }

        let original = try Data(contentsOf: output)
        let bad = directory.appendingPathComponent("broken.jpg")
        let missing = directory.appendingPathComponent("missing.jpg")
        try Data("not a JPEG".utf8).write(to: bad)
        try expectFailure("empty pages") { try PDFExport.write(pages: [], to: output) }
        try expectFailure("bad second image") { try PDFExport.write(pages: [pages[0], (bad, true)], to: output) }
        try (original + Data([0xFF, 0xD9])).write(to: bad)
        try check(PreviewData.read(bad) == nil, "Accepted a PDF with a JPEG end marker")
        let jpeg = try Data(contentsOf: pages[1].url)
        try (jpeg.prefix(32) + jpeg.suffix(2)).write(to: bad)
        try expectFailure("JPEG header and end marker without pixels") {
            try PDFExport.write(pages: [(bad, true)], to: output)
        }
        try jpeg.prefix(jpeg.count * 3 / 4).write(to: bad)
        try expectFailure("truncated JPEG") { try PDFExport.write(pages: [pages[0], (bad, true)], to: output) }
        try jpeg.dropLast(2).write(to: bad)
        try check(PreviewData.read(bad) == nil, "Accepted a plain JPEG without its end marker")
        try expectFailure("missing JPEG end marker") { try PDFExport.write(pages: [(bad, true)], to: output) }
        try expectFailure("missing image") { try PDFExport.write(pages: [(missing, false)], to: output) }
        try check(Data(contentsOf: output) == original, "Failed export changed existing PDF")
        let fresh = directory.appendingPathComponent("fresh.pdf")
        try expectFailure("partial new PDF") { try PDFExport.write(pages: [pages[0], (bad, false)], to: fresh) }
        try check(!FileManager.default.fileExists(atPath: fresh.path), "Partial PDF left behind")
        let unavailable = directory.appendingPathComponent("absent/out.pdf")
        try expectFailure("missing parent directory") { try PDFExport.write(pages: pages, to: unavailable) }
        try check(!FileManager.default.fileExists(atPath: unavailable.path), "Unexpected PDF on failed write")
        try expectFailure("overwrite preview") { try PDFExport.write(pages: pages, to: pages[0].url) }
    }
}
