import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

@main
struct SheetComposerTests {
    private typealias RGB = [Int]

    private static func check(_ ok: Bool, _ message: String) throws {
        if !ok { throw PrintError(message) }
    }

    private static func filename(_ number: Int, _ bytes: Data) -> String {
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        return String(format: "page-%03d-", number) + hash + ".jpg"
    }

    private static func bitmap(_ width: Int, _ height: Int) throws -> CGContext {
        let format = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: space, bitmapInfo: format)
        else { throw PrintError("Cannot create test bitmap") }
        return context
    }

    private static func fixture(_ number: Int, _ rgb: RGB, landscape: Bool, in root: URL) throws -> PreviewPage {
        let context = try bitmap(landscape ? 594 : 420, landscape ? 420 : 594)
        let c = rgb.map { CGFloat($0) / 255 }
        context.setFillColor(red: c[0], green: c[1], blue: c[2], alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: context.width, height: context.height))
        let data = NSMutableData()
        guard let image = context.makeImage(),
              let output = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw PrintError("Cannot create JPEG fixture") }
        CGImageDestinationAddImage(output, image, nil)
        try check(CGImageDestinationFinalize(output), "Cannot encode JPEG fixture")
        let url = root.appendingPathComponent(filename(number, data as Data))
        try (data as Data).write(to: url)
        return PreviewPage(path: url.path, landscape: landscape)
    }

    // CGImage cropping uses a top-left origin. Sample well away from JPEG boundaries.
    private static func sample(_ image: CGImage, slot: Int, columns: Int, rows: Int) throws -> RGB {
        let x = (2 * (slot % columns) + 1) * image.width / (2 * columns)
        let y = (2 * (slot / columns) + 1) * image.height / (2 * rows)
        let context = try bitmap(1, 1)
        guard let pixel = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)), let data = context.data
        else { throw PrintError("Cannot sample slot \(slot + 1)") }
        context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return withExtendedLifetime(context) { UnsafeRawBufferPointer(start: data, count: 3).map(Int.init) }
    }

    private static func run() async throws {
        let files = FileManager.default
        let parent = ProcessInfo.processInfo.environment["TMPDIR"].map { URL(fileURLWithPath: $0) }
            ?? files.temporaryDirectory
        let root = try makePrivateFolder(in: parent, prefix: "composer-")
        defer { try? files.removeItem(at: root) }
        let red = [255, 0, 0], green = [0, 255, 0], blue = [0, 0, 255], yellow = [255, 255, 0]
        let white = [255, 255, 255]
        let wideRed = try fixture(1, red, landscape: true, in: root)
        let wideGreen = try fixture(2, green, landscape: true, in: root)
        let tallBlue = try fixture(3, blue, landscape: false, in: root)
        let tallYellow = try fixture(4, yellow, landscape: false, in: root)
        let wideBlue = try fixture(5, blue, landscape: true, in: root)

        func verify(_ pages: [PreviewPage], perSide: Int, orientation: String = "auto", gray: Bool = false,
                    expected: [(wide: Bool, cells: [RGB])]) throws {
            let dir = try makePrivateFolder(in: root, prefix: "sheets-")
            let sheets = try SheetComposer.compose(pages, perSide: perSide, orientation: orientation,
                                                   grayscale: gray, directory: dir)
            let label = "\(perSide)-up \(orientation), gray=\(gray)"
            try check(sheets.count == expected.count, "\(label): wrong sheet count")
            for (index, sheet) in sheets.enumerated() {
                let (wide, cells) = expected[index]
                let name = "\(label), sheet \(index + 1)"
                guard let bytes = PreviewData.read(sheet.url),
                      let source = CGImageSourceCreateWithData(bytes as CFData, nil),
                      let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
                else { throw PrintError("\(name): invalid JPEG") }
                try check(sheet.url.path == dir.appendingPathComponent(filename(index + 1, bytes)).path,
                          "\(name): wrong output path or digest")
                try check(sheet.landscape == wide && image.width == (wide ? 594 : 420) &&
                          image.height == (wide ? 420 : 594), "\(name): wrong orientation or dimensions")
                try check((image.colorSpace?.model == .monochrome) == gray, "\(name): wrong color model")
                let columns = perSide == 4 || wide ? 2 : 1
                for (slot, target) in cells.enumerated() {
                    let rgb = try sample(image, slot: slot, columns: columns, rows: perSide / columns)
                    let matches = zip(rgb, target).allSatisfy { abs($0 - $1) < 30 }
                    try check(matches, "\(name), slot \(slot + 1): expected \(target), got \(rgb)")
                }
            }
        }

        try verify([wideRed, wideGreen, tallBlue, tallYellow, wideBlue], perSide: 2,
                   expected: [(false, [red, green]), (true, [blue, yellow]), (false, [blue, white])])
        // Minority first, then ties starting with each orientation, then a partial sheet.
        try verify([tallYellow, wideRed, wideGreen, wideBlue,
                    tallBlue, wideRed, wideGreen, tallYellow,
                    wideGreen, tallBlue, tallYellow, wideRed,
                    tallBlue], perSide: 4,
                   expected: [(true, [yellow, red, green, blue]), (false, [blue, red, green, yellow]),
                              (true, [green, blue, yellow, red]), (false, [blue, white, white, white])])
        try verify([wideRed, wideGreen], perSide: 2, orientation: "landscape", expected: [(true, [red, green])])
        try verify([wideRed, wideGreen, wideBlue], perSide: 4, orientation: "portrait",
                   expected: [(false, [red, green, blue, white])])
        let rose = try fixture(6, [180, 100, 120], landscape: false, in: root)
        try verify([rose], perSide: 2, orientation: "portrait", gray: true,
                   expected: [(false, [[125, 125, 125], white])])

        let output = try makePrivateFolder(in: root, prefix: "cancel-")
        let pair = [wideRed, wideGreen]
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try SheetComposer.compose(pair, perSide: 2, orientation: "auto", grayscale: false, directory: output)
        }
        do {
            _ = try await cancelled.value
            throw PrintError("Composition ignored cancellation")
        } catch is CancellationError {}
        try check(files.contentsOfDirectory(atPath: output.path).isEmpty, "Cancelled job wrote files")

        let damaged = try makePrivateFolder(in: root, prefix: "damaged-")
        try Data(contentsOf: wideGreen.url).dropLast(2).write(to: wideGreen.url)
        let result = try? SheetComposer.compose([tallBlue, tallYellow] + pair, perSide: 2,
                                                orientation: "auto", grayscale: false, directory: damaged)
        try check(result == nil, "Accepted a truncated JPEG on the second sheet")
        try check(files.contentsOfDirectory(atPath: damaged.path).isEmpty, "Partial sheet set retained")
    }

    static func main() async {
        do {
            try await run()
            print("SheetComposerTests passed")
        } catch {
            FileHandle.standardError.write(Data("SheetComposerTests failed: \(error.localizedDescription)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }
}
