import AppKit

private func color(_ rgb: Int, alpha: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
            blue: CGFloat(rgb & 255) / 255, alpha: alpha)
}

private func rounded(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat,
                     _ radius: CGFloat) -> NSBezierPath {
    NSBezierPath(roundedRect: NSRect(x: x, y: y, width: width, height: height),
                 xRadius: radius, yRadius: radius)
}

private func drawIcon(pixels: Int) -> Data {
    let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8,
                            bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)

    // Work in top-down 1024 px coordinates. At menu sizes leave a one-pixel margin.
    let small = pixels <= 32
    let scale = small ? CGFloat(pixels - 2) / 824 : CGFloat(pixels) / 1024
    context.translateBy(x: CGFloat(pixels) / 2, y: CGFloat(pixels) / 2)
    context.scaleBy(x: scale, y: -scale)
    context.translateBy(x: -512, y: -512)

    func paint(_ shape: NSBezierPath, _ stops: [Int], from: CGPoint? = nil, to: CGPoint? = nil,
               shadow: (offset: CGFloat, blur: CGFloat, opacity: CGFloat)? = nil) {
        if let shadow, !small {
            context.saveGState()
            context.setShadow(offset: CGSize(width: 0, height: -shadow.offset * scale),
                              blur: shadow.blur * scale, color: color(0x061F60, alpha: shadow.opacity).cgColor)
            color(stops.last!).setFill()
            shape.fill()
            context.restoreGState()
        }
        context.saveGState()
        shape.addClip()
        let bounds = shape.bounds
        NSGradient(colors: stops.map { color($0) })!.draw(
            from: from ?? CGPoint(x: bounds.midX, y: bounds.minY),
            to: to ?? CGPoint(x: bounds.midX, y: bounds.maxY),
            options: [.drawsBeforeStartingLocation, .drawsAfterEndingLocation])
        context.restoreGState()
    }

    let tile = NSBezierPath()
    tile.move(to: CGPoint(x: 386, y: 100))
    tile.line(to: CGPoint(x: 638, y: 100))
    tile.curve(to: CGPoint(x: 924, y: 386), controlPoint1: CGPoint(x: 847, y: 100),
               controlPoint2: CGPoint(x: 924, y: 177))
    tile.line(to: CGPoint(x: 924, y: 638))
    tile.curve(to: CGPoint(x: 638, y: 924), controlPoint1: CGPoint(x: 924, y: 847),
               controlPoint2: CGPoint(x: 847, y: 924))
    tile.line(to: CGPoint(x: 386, y: 924))
    tile.curve(to: CGPoint(x: 100, y: 638), controlPoint1: CGPoint(x: 177, y: 924),
               controlPoint2: CGPoint(x: 100, y: 847))
    tile.line(to: CGPoint(x: 100, y: 386))
    tile.curve(to: CGPoint(x: 386, y: 100), controlPoint1: CGPoint(x: 100, y: 177),
               controlPoint2: CGPoint(x: 177, y: 100))
    tile.close()
    paint(tile, [0x4ACBFF, 0x147BFA, 0x0340C5], from: CGPoint(x: 360, y: 100),
          to: CGPoint(x: 658, y: 924), shadow: (13, 22, 0.28))

    // Rear feed and the folded edge of the printer housing.
    let lid = NSBezierPath()
    lid.move(to: CGPoint(x: 206, y: 456))
    lid.line(to: CGPoint(x: 249, y: 364))
    lid.curve(to: CGPoint(x: 314, y: 327), controlPoint1: CGPoint(x: 260, y: 339),
              controlPoint2: CGPoint(x: 281, y: 327))
    lid.line(to: CGPoint(x: 710, y: 327))
    lid.curve(to: CGPoint(x: 775, y: 364), controlPoint1: CGPoint(x: 743, y: 327),
              controlPoint2: CGPoint(x: 764, y: 339))
    lid.line(to: CGPoint(x: 818, y: 456))
    lid.close()
    paint(lid, [0xCEE3FA, 0xF9FDFF, 0xC3DAFA], shadow: (14, 28, 0.25))
    paint(rounded(290, 343, 444, 42, 21), [0x42618F, 0x1B3769])
    context.saveGState()
    context.clip(to: CGRect(x: 0, y: 0, width: 1024, height: 380))
    paint(rounded(323, 210, 378, 200, 24), [0xFFFFFF, 0xF6FAFF, 0xC8DCF8],
          to: CGPoint(x: 512, y: 380), shadow: (6, 12, 0.25))
    context.restoreGState()

    // Front shell, indicator and the inset paper outlet.
    paint(rounded(202, 402, 620, 302, 76), [0xEDF6FF, 0x8BAFDE], shadow: (30, 42, 0.44))
    paint(rounded(202, 400, 620, 287, 76), [0xFFFFFF, 0xF4F9FF, 0xC9DEF9])
    if small {
        let light = pixels == 16 ? rounded(684, 449, 68, 68, 34) : rounded(698, 430, 60, 60, 30)
        paint(light, [0x24E681, 0x00AC55])
    } else {
        paint(rounded(701, 441, 54, 54, 27), [0xA3BAD4, 0xFFFFFF])
        paint(rounded(709, 449, 38, 38, 19), [0x62FFAB, 0x06D675, 0x009C51])
    }
    paint(rounded(262, 530, 500, 148, 42), [0x93AED4, 0xF9FDFF])
    paint(rounded(269, 537, 486, 133, 36), [0x102955, 0x32598D])
    paint(rounded(310, 573, 404, 30, 15), [0x061A3E, 0x1D3968])

    // A slightly flared page makes the direction of travel visible at a glance.
    let page = NSBezierPath()
    page.move(to: CGPoint(x: 335, y: 586))
    page.line(to: CGPoint(x: 689, y: 586))
    page.line(to: CGPoint(x: 725, y: 773))
    page.curve(to: CGPoint(x: 702, y: 803), controlPoint1: CGPoint(x: 729, y: 793),
               controlPoint2: CGPoint(x: 721, y: 803))
    page.line(to: CGPoint(x: 322, y: 803))
    page.curve(to: CGPoint(x: 299, y: 773), controlPoint1: CGPoint(x: 303, y: 803),
               controlPoint2: CGPoint(x: 295, y: 793))
    page.close()
    paint(page, [0x91B4E3, 0xF2F8FF, 0xFFFFFF], to: CGPoint(x: 512, y: 690), shadow: (19, 24, 0.42))

    if small {
        // Align the strokes to full device pixels to keep white space between lines.
        let lines = pixels == 16 ? [(6, 11, 4)] : [(11, 21, 10), (11, 24, 7)]
        let height = CGFloat(pixels / 16) / scale
        for (x, y, width) in lines {
            let line = rounded(100 + CGFloat(x - 1) / scale, 100 + CGFloat(y - 1) / scale,
                               CGFloat(width) / scale, height, height / 2)
            paint(line, [0x218CFF, 0x075DE6])
        }
    } else {
        for (x, y, width) in [(392, 640, 240), (383, 692, 258), (374, 744, 164)] {
            paint(rounded(CGFloat(x), CGFloat(y), CGFloat(width), 19, 9.5), [0x2896FF, 0x116DEB])
        }
    }
    return NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
}

guard CommandLine.arguments.count == 2 else {
    fputs("用法：swift desktop/Icon.swift <输出.iconset 目录>\n", stderr)
    exit(2)
}
let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
for size in [16, 32, 128, 256, 512] {
    for scale in 1...2 {
        let suffix = scale == 2 ? "@2x" : ""
        let file = directory.appendingPathComponent("icon_\(size)x\(size)\(suffix).png")
        try drawIcon(pixels: size * scale).write(to: file, options: .withoutOverwriting)
    }
}
