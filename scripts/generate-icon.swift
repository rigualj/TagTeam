#!/usr/bin/env swift
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: generate-icon.swift <output-AppIcon.icns>\n", stderr)
    exit(1)
}

let outputICNS = URL(fileURLWithPath: CommandLine.arguments[1])
let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

func renderIcon(size: Int) -> CGImage {
    let s = CGFloat(size)
    let ctx = CGContext(
        data: nil,
        width: size,
        height: size,
        bitsPerComponent: 8,
        bytesPerRow: size * 4,
        space: colorSpace,
        bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
    )!

    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)

    // macOS rounded squircle background
    let inset = s * 0.08
    let cardRect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let radius = s * 0.21
    let bgPath = CGPath(roundedRect: cardRect, cornerWidth: radius, cornerHeight: radius, transform: nil)

    ctx.saveGState()
    ctx.addPath(bgPath)
    ctx.clip()

    // Deep athletic slate-navy to teal gradient
    let gradColors = [
        CGColor(colorSpace: colorSpace, components: [0.06, 0.14, 0.22, 1.0])!,
        CGColor(colorSpace: colorSpace, components: [0.07, 0.29, 0.34, 1.0])!
    ] as CFArray
    let grad = CGGradient(colorsSpace: colorSpace, colors: gradColors, locations: [0.0, 1.0])!
    ctx.drawLinearGradient(
        grad,
        start: CGPoint(x: 0, y: s),
        end: CGPoint(x: s, y: 0),
        options: []
    )
    ctx.restoreGState()

    // Subtle rim highlight
    ctx.saveGState()
    ctx.addPath(bgPath)
    ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [0.45, 0.95, 0.90, 0.28])!)
    ctx.setLineWidth(max(1.5, s * 0.012))
    ctx.strokePath()
    ctx.restoreGState()

    // Viewfinder corner brackets
    let vfInset = s * 0.20
    let vfArm = s * 0.11
    let vfLeft = vfInset
    let vfRight = s - vfInset
    let vfBottom = vfInset
    let vfTop = s - vfInset

    ctx.saveGState()
    ctx.setStrokeColor(CGColor(colorSpace: colorSpace, components: [0.35, 0.92, 0.78, 0.92])!)
    ctx.setLineWidth(max(2.0, s * 0.028))
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)

    ctx.beginPath()
    // Top-left
    ctx.move(to: CGPoint(x: vfLeft, y: vfTop - vfArm))
    ctx.addLine(to: CGPoint(x: vfLeft, y: vfTop))
    ctx.addLine(to: CGPoint(x: vfLeft + vfArm, y: vfTop))
    // Top-right
    ctx.move(to: CGPoint(x: vfRight - vfArm, y: vfTop))
    ctx.addLine(to: CGPoint(x: vfRight, y: vfTop))
    ctx.addLine(to: CGPoint(x: vfRight, y: vfTop - vfArm))
    // Bottom-left
    ctx.move(to: CGPoint(x: vfLeft, y: vfBottom + vfArm))
    ctx.addLine(to: CGPoint(x: vfLeft, y: vfBottom))
    ctx.addLine(to: CGPoint(x: vfLeft + vfArm, y: vfBottom))
    // Bottom-right
    ctx.move(to: CGPoint(x: vfRight - vfArm, y: vfBottom))
    ctx.addLine(to: CGPoint(x: vfRight, y: vfBottom))
    ctx.addLine(to: CGPoint(x: vfRight, y: vfBottom + vfArm))
    ctx.strokePath()
    ctx.restoreGState()

    // Crisp athletic "#" emblem centered inside viewfinder
    let fontSize = s * 0.44
    let font = CTFontCreateWithName("HelveticaNeue-Bold" as CFString, fontSize, nil)
    let attrs: [CFString: Any] = [
        kCTFontAttributeName: font,
        kCTForegroundColorAttributeName: CGColor(colorSpace: colorSpace, components: [1.0, 1.0, 1.0, 0.97])!
    ]
    let attrStr = CFAttributedStringCreate(nil, "#" as CFString, attrs as CFDictionary)!
    let line = CTLineCreateWithAttributedString(attrStr)
    let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
    let tx = (s - bounds.width) * 0.5 - bounds.origin.x
    let ty = (s - bounds.height) * 0.5 - bounds.origin.y

    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -s * 0.015),
        blur: s * 0.04,
        color: CGColor(colorSpace: colorSpace, components: [0, 0, 0, 0.45])
    )
    ctx.textPosition = CGPoint(x: tx, y: ty)
    CTLineDraw(line, ctx)
    ctx.restoreGState()

    return ctx.makeImage()!
}

func pngData(for image: CGImage) -> Data {
    let data = NSMutableData()
    let dest = CGImageDestinationCreateWithData(data as CFMutableData, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, image, nil)
    CGImageDestinationFinalize(dest)
    return data as Data
}

let entries: [(String, Int)] = [
    ("icp4", 16),
    ("icp5", 32),
    ("icp6", 64),
    ("ic07", 128),
    ("ic08", 256),
    ("ic09", 512),
    ("ic10", 1024)
]

var body = Data()
for (code, size) in entries {
    let img = renderIcon(size: size)
    let png = pngData(for: img)
    body.append(contentsOf: code.utf8)
    var chunkLen = UInt32(8 + png.count).bigEndian
    withUnsafeBytes(of: &chunkLen) { body.append(contentsOf: $0) }
    body.append(png)
}

var icns = Data()
icns.append(contentsOf: "icns".utf8)
var totalLen = UInt32(8 + body.count).bigEndian
withUnsafeBytes(of: &totalLen) { icns.append(contentsOf: $0) }
icns.append(body)

try FileManager.default.createDirectory(at: outputICNS.deletingLastPathComponent(), withIntermediateDirectories: true)
try icns.write(to: outputICNS, options: .atomic)
print("Generated TagTeam AppIcon.icns (\(icns.count / 1024) KB) at \(outputICNS.path)")
