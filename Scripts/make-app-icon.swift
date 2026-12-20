#!/usr/bin/env swift
// Draws the Vigie mark ("Lookout V", docs/branding/vigie-icon.svg) into the macOS AppIcon PNGs.
// Run from anywhere: `swift Scripts/make-app-icon.swift`. CoreGraphics only.
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let amber = CGColor(srgbRed: 245 / 255, green: 165 / 255, blue: 36 / 255, alpha: 1)
let ink = CGColor(srgbRed: 22 / 255, green: 24 / 255, blue: 29 / 255, alpha: 1)

/// Pixel sizes of the ten macOS slots (1x and 2x of 16, 32, 128, 256, 512).
let slots: [(points: Int, scale: Int)] = [
    (16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2),
]

func render(canvas: Int) -> CGImage {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let context = CGContext(
        data: nil, width: canvas, height: canvas, bitsPerComponent: 8, bytesPerRow: 0, space: space,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.interpolationQuality = .high
    context.setShouldAntialias(true)
    // macOS template: tile is 824/1024 of the canvas, centered, corner radius 22 % of the tile.
    let tile = CGFloat(canvas) * 824 / 1024
    let inset = (CGFloat(canvas) - tile) / 2
    // Flip so the 100 x 100 mark box has y down, like the SVG.
    context.translateBy(x: inset, y: inset + tile)
    context.scaleBy(x: tile / 100, y: -tile / 100)
    let small = canvas <= 32
    let dotRadius: CGFloat = small ? 9 : 8
    let strokeWidth: CGFloat = small ? 14 : 12
    context.addPath(CGPath(roundedRect: CGRect(x: 0, y: 0, width: 100, height: 100), cornerWidth: 22, cornerHeight: 22, transform: nil))
    context.setFillColor(amber)
    context.fillPath()
    context.setFillColor(ink)
    context.fillEllipse(in: CGRect(x: 50 - dotRadius, y: 27 - dotRadius, width: 2 * dotRadius, height: 2 * dotRadius))
    context.setStrokeColor(ink)
    context.setLineWidth(strokeWidth)
    context.setLineCap(.round)
    context.setLineJoin(.round)
    context.move(to: CGPoint(x: 27, y: 43))
    context.addLine(to: CGPoint(x: 50, y: 77))
    context.addLine(to: CGPoint(x: 73, y: 43))
    context.strokePath()
    return context.makeImage()!
}

let root = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
    .deletingLastPathComponent().deletingLastPathComponent()
let setURL = root.appendingPathComponent("App/Assets.xcassets/AppIcon.appiconset")
var images: [[String: String]] = []
for slot in slots {
    let pixels = slot.points * slot.scale
    let name = "icon_\(slot.points)x\(slot.points)@\(slot.scale)x.png"
    let url = setURL.appendingPathComponent(name)
    let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, render(canvas: pixels), nil)
    guard CGImageDestinationFinalize(destination) else { fatalError("could not write \(name)") }
    images.append([
        "filename": name, "idiom": "mac", "scale": "\(slot.scale)x", "size": "\(slot.points)x\(slot.points)",
    ])
    print("\(name) \(pixels) px")
}
let contents: [String: Any] = ["images": images, "info": ["author": "xcode", "version": 1]]
let data = try JSONSerialization.data(withJSONObject: contents, options: [.prettyPrinted, .sortedKeys])
try data.write(to: setURL.appendingPathComponent("Contents.json"))
