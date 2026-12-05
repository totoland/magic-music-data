// Builds App/Assets.xcassets/AppIcon.appiconset from the logo artwork.
//
//   swiftc -O scripts/make-app-icon.swift -o build/make-app-icon
//   build/make-app-icon design/app-icon-source.png App/Assets.xcassets/AppIcon.appiconset
//
// The icon uses only the mark (the lime/cyan shape), not the TOTOLAND / MIXZA wordmark: the
// system already shows the name under the icon, and the words are unreadable at 16–76 px.
// The mark is found as the bounding box of saturated pixels, so the white text and the dark
// background are left out automatically.
//
// iPad: one 1024 px opaque square (the system rounds the corners; App Store icons have no alpha).
// Mac: the macOS template shape (824 px rounded square on a 1024 canvas, soft shadow), every size.

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let args = CommandLine.arguments
guard args.count == 3 else {
    FileHandle.standardError.write("usage: make-app-icon <source.png> <AppIcon.appiconset>\n".data(using: .utf8)!)
    exit(2)
}
let sourceURL = URL(fileURLWithPath: args[1])
let outDir = URL(fileURLWithPath: args[2])

guard let src = CGImageSourceCreateWithURL(sourceURL as CFURL, nil),
      let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
    fatalError("can't read \(sourceURL.path)")
}

let space = CGColorSpace(name: CGColorSpace.sRGB)!

func rgbaPixels(_ image: CGImage) -> (bytes: [UInt8], width: Int, height: Int) {
    let w = image.width, h = image.height
    var bytes = [UInt8](repeating: 0, count: w * h * 4)
    let ctx = CGContext(data: &bytes, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    return (bytes, w, h)
}

// MARK: - Find the mark and the background color

let (px, w, h) = rgbaPixels(image)
var minX = w, minY = h, maxX = -1, maxY = -1
for y in 0..<h {
    for x in 0..<w {
        let i = (y * w + x) * 4
        let r = Int(px[i]), g = Int(px[i + 1]), b = Int(px[i + 2])
        let hi = max(r, g, b), lo = min(r, g, b)
        if hi > 120 && hi - lo > 90 { // saturated: the lime/cyan mark, not white text or the dark background
            minX = min(minX, x); maxX = max(maxX, x)
            minY = min(minY, y); maxY = max(maxY, y)
        }
    }
}
guard maxX > minX, maxY > minY else { fatalError("no colored mark found in \(sourceURL.path)") }
// Rows in `px` run top-down (the context was drawn unflipped into a top-left buffer).
let pad = 4
let markRect = CGRect(x: max(0, minX - pad), y: max(0, minY - pad),
                      width: min(w, maxX + pad + 1) - max(0, minX - pad),
                      height: min(h, maxY + pad + 1) - max(0, minY - pad))
// Background: average of the four corners.
func pixel(_ x: Int, _ y: Int) -> (Double, Double, Double) {
    let i = (y * w + x) * 4
    return (Double(px[i]) / 255, Double(px[i + 1]) / 255, Double(px[i + 2]) / 255)
}
let corners = [pixel(2, 2), pixel(w - 3, 2), pixel(2, h - 3), pixel(w - 3, h - 3)]
let bgR: CGFloat = corners.map(\.0).reduce(0, +) / 4
let bgG: CGFloat = corners.map(\.1).reduce(0, +) / 4
let bgB: CGFloat = corners.map(\.2).reduce(0, +) / 4
let bg = CGColor(colorSpace: space, components: [bgR, bgG, bgB, 1])!

/// The mark with its background keyed out ("color to alpha" against `bg`), so the source's
/// uneven dark background doesn't show as a box on the flat icon background.
func keyedMark() -> CGImage {
    let x0 = Int(markRect.minX), y0 = Int(markRect.minY), mw = Int(markRect.width), mh = Int(markRect.height)
    let bgc = [Double(bgR), Double(bgG), Double(bgB)]
    var out = [UInt8](repeating: 0, count: mw * mh * 4)
    for y in 0..<mh {
        for x in 0..<mw {
            let c = pixel(x0 + x, y0 + y)
            let ch = [c.0, c.1, c.2]
            // Smallest alpha that explains the pixel as content over bg (content is brighter).
            var a = 0.0
            for k in 0..<3 { a = max(a, (ch[k] - bgc[k]) / (1 - bgc[k])) }
            if a < 0.08 { continue }      // background noise / gradient
            a = min(1, (a - 0.08) / 0.92)
            let o = (y * mw + x) * 4
            for k in 0..<3 {
                let straight = a > 0 ? min(1, max(0, (ch[k] - bgc[k] * (1 - a)) / a)) : 0
                out[o + k] = UInt8((straight * a * 255).rounded()) // premultiplied
            }
            out[o + 3] = UInt8((a * 255).rounded())
        }
    }
    let ctx = CGContext(data: &out, width: mw, height: mh, bitsPerComponent: 8, bytesPerRow: mw * 4,
                        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    return ctx.makeImage()!
}
let mark = keyedMark()

print("mark \(Int(markRect.width))×\(Int(markRect.height)) at (\(Int(markRect.minX)), \(Int(markRect.minY)))")

// MARK: - Render

func drawMark(in ctx: CGContext, box: CGRect, widthFraction: Double) {
    let aspect = Double(mark.height) / Double(mark.width)
    var mw = box.width * widthFraction
    var mh = mw * aspect
    if mh > box.height * widthFraction { mh = box.height * widthFraction; mw = mh / aspect }
    // Optical centering: the mark's weight sits low-left, so nudge it up slightly.
    let rect = CGRect(x: box.midX - mw / 2, y: box.midY - mh / 2 + box.height * 0.01, width: mw, height: mh)
    ctx.interpolationQuality = .high
    ctx.draw(mark, in: rect)
}

func render(size: Int, opaque: Bool, _ draw: (CGContext, CGFloat) -> Void) -> CGImage {
    let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                        bitmapInfo: opaque ? CGImageAlphaInfo.noneSkipLast.rawValue : CGImageAlphaInfo.premultipliedLast.rawValue)!
    let scale = CGFloat(size) / 1024
    ctx.scaleBy(x: scale, y: scale)
    draw(ctx, scale)
    return ctx.makeImage()!
}

func iPadIcon() -> CGImage {
    render(size: 1024, opaque: true) { ctx, _ in
        let box = CGRect(x: 0, y: 0, width: 1024, height: 1024)
        ctx.setFillColor(bg)
        ctx.fill(box)
        drawMark(in: ctx, box: box, widthFraction: 0.74)
    }
}

func macIcon(size: Int) -> CGImage {
    render(size: size, opaque: false) { ctx, _ in
        let shape = CGRect(x: 100, y: 100, width: 824, height: 824)
        let path = CGPath(roundedRect: shape, cornerWidth: 185, cornerHeight: 185, transform: nil)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 24,
                      color: CGColor(colorSpace: space, components: [0, 0, 0, 0.35])!)
        ctx.addPath(path)
        ctx.setFillColor(bg)
        ctx.fillPath()
        ctx.restoreGState()
        ctx.saveGState()
        ctx.addPath(path)
        ctx.clip()
        drawMark(in: ctx, box: shape, widthFraction: 0.74)
        ctx.restoreGState()
        // Hairline edge so the dark tile still reads on a dark Dock.
        ctx.addPath(CGPath(roundedRect: shape.insetBy(dx: 1, dy: 1), cornerWidth: 184, cornerHeight: 184, transform: nil))
        ctx.setStrokeColor(CGColor(colorSpace: space, components: [1, 1, 1, 0.08])!)
        ctx.setLineWidth(2)
        ctx.strokePath()
    }
}

func write(_ image: CGImage, _ name: String) {
    let url = outDir.appendingPathComponent(name)
    let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else { fatalError("can't write \(url.path)") }
}

try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

var entries: [[String: String]] = []
write(iPadIcon(), "icon-ios-1024.png")
entries.append(["filename": "icon-ios-1024.png", "idiom": "universal", "platform": "ios", "size": "1024x1024"])

for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
        write(macIcon(size: points * scale), name)
        entries.append(["filename": name, "idiom": "mac", "scale": "\(scale)x", "size": "\(points)x\(points)"])
    }
}

let contents: [String: Any] = ["images": entries, "info": ["author": "xcode", "version": 1]]
let json = try JSONSerialization.data(withJSONObject: contents, options: [.prettyPrinted, .sortedKeys])
try json.write(to: outDir.appendingPathComponent("Contents.json"))

let catalog = outDir.deletingLastPathComponent().appendingPathComponent("Contents.json")
if !FileManager.default.fileExists(atPath: catalog.path) {
    try #"{ "info" : { "author" : "xcode", "version" : 1 } }"#.write(to: catalog, atomically: true, encoding: .utf8)
}
print("wrote \(entries.count) icons to \(outDir.path)")
