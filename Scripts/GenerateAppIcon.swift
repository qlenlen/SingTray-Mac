import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct IconVariant {
    let baseSize: Int
    let scale: Int
    var pixels: Int { baseSize * scale }
    var filename: String {
        scale == 1 ? "icon_\(baseSize)x\(baseSize).png" : "icon_\(baseSize)x\(baseSize)@\(scale)x.png"
    }
}

let variants = [
    IconVariant(baseSize: 16, scale: 1),
    IconVariant(baseSize: 16, scale: 2),
    IconVariant(baseSize: 32, scale: 1),
    IconVariant(baseSize: 32, scale: 2),
    IconVariant(baseSize: 128, scale: 1),
    IconVariant(baseSize: 128, scale: 2),
    IconVariant(baseSize: 256, scale: 1),
    IconVariant(baseSize: 256, scale: 2),
    IconVariant(baseSize: 512, scale: 1),
    IconVariant(baseSize: 512, scale: 2)
]

guard CommandLine.arguments.count == 3 else {
    FileHandle.standardError.write(Data("Usage: swift GenerateAppIcon.swift <iconset-dir> <icns-path>\n".utf8))
    exit(64)
}

let iconsetURL = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let icnsURL = URL(fileURLWithPath: CommandLine.arguments[2])
let fileManager = FileManager.default
try? fileManager.removeItem(at: iconsetURL)
try fileManager.createDirectory(at: iconsetURL, withIntermediateDirectories: true)

for variant in variants {
    let image = drawIcon(size: variant.pixels)
    let destinationURL = iconsetURL.appendingPathComponent(variant.filename)
    try writePNG(image, to: destinationURL)
}

try? fileManager.removeItem(at: icnsURL)
let process = Process()
process.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
process.arguments = ["-c", "icns", iconsetURL.path, "-o", icnsURL.path]
try process.run()
process.waitUntilExit()
guard process.terminationStatus == 0 else {
    FileHandle.standardError.write(Data("iconutil failed\n".utf8))
    exit(Int32(process.terminationStatus))
}

func drawIcon(size: Int) -> CGImage {
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
    let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace, bitmapInfo: bitmapInfo)!
    let scale = CGFloat(size) / 1024
    context.scaleBy(x: scale, y: scale)
    let rect = CGRect(x: 0, y: 0, width: 1024, height: 1024)
    context.clear(rect)
    let shadowRect = rect.insetBy(dx: 64, dy: 72)
    context.setShadow(offset: CGSize(width: 0, height: -18), blur: 42, color: CGColor(gray: 0, alpha: 0.28))
    let background = CGPath(roundedRect: shadowRect, cornerWidth: 210, cornerHeight: 210, transform: nil)
    context.addPath(background)
    context.clip()
    let gradient = CGGradient(colorsSpace: colorSpace, colors: [cgColor(20, 184, 166), cgColor(37, 99, 235), cgColor(88, 28, 135)] as CFArray, locations: [0.0, 0.58, 1.0])!
    context.drawLinearGradient(gradient, start: CGPoint(x: 120, y: 880), end: CGPoint(x: 880, y: 120), options: [])
    context.resetClip()
    context.setShadow(offset: .zero, blur: 0)
    context.addPath(background)
    context.setStrokeColor(CGColor(gray: 1, alpha: 0.34))
    context.setLineWidth(24)
    context.strokePath()
    drawWave(in: context)
    drawTray(in: context)
    return context.makeImage()!
}

func drawWave(in context: CGContext) {
    context.saveGState()
    context.setStrokeColor(CGColor(gray: 1, alpha: 0.95))
    context.setLineCap(.round)
    context.setLineJoin(.round)
    context.setLineWidth(56)
    context.move(to: CGPoint(x: 296, y: 548))
    context.addCurve(to: CGPoint(x: 728, y: 548), control1: CGPoint(x: 392, y: 692), control2: CGPoint(x: 632, y: 692))
    context.strokePath()
    context.setLineWidth(44)
    context.move(to: CGPoint(x: 358, y: 466))
    context.addCurve(to: CGPoint(x: 666, y: 466), control1: CGPoint(x: 434, y: 566), control2: CGPoint(x: 590, y: 566))
    context.strokePath()
    context.setLineWidth(40)
    context.move(to: CGPoint(x: 438, y: 390))
    context.addCurve(to: CGPoint(x: 586, y: 390), control1: CGPoint(x: 478, y: 438), control2: CGPoint(x: 546, y: 438))
    context.strokePath()
    context.restoreGState()
}

func drawTray(in context: CGContext) {
    context.saveGState()
    context.setStrokeColor(CGColor(gray: 1, alpha: 0.96))
    context.setFillColor(CGColor(gray: 1, alpha: 0.20))
    context.setLineWidth(42)
    context.setLineCap(.round)
    context.setLineJoin(.round)
    let tray = CGRect(x: 304, y: 238, width: 416, height: 154)
    let trayPath = CGPath(roundedRect: tray, cornerWidth: 46, cornerHeight: 46, transform: nil)
    context.addPath(trayPath)
    context.fillPath()
    context.move(to: CGPoint(x: 326, y: 344))
    context.addLine(to: CGPoint(x: 698, y: 344))
    context.strokePath()
    context.setFillColor(CGColor(gray: 1, alpha: 0.96))
    context.fillEllipse(in: CGRect(x: 474, y: 274, width: 76, height: 76))
    context.restoreGState()
}

func writePNG(_ image: CGImage, to url: URL) throws {
    guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        throw CocoaError(.fileWriteUnknown)
    }
    CGImageDestinationAddImage(destination, image, nil)
    if !CGImageDestinationFinalize(destination) { throw CocoaError(.fileWriteUnknown) }
}

func cgColor(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat, alpha: CGFloat = 1) -> CGColor {
    CGColor(red: red / 255, green: green / 255, blue: blue / 255, alpha: alpha)
}
