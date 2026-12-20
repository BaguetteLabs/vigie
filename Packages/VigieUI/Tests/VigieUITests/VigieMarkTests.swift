import AppKit
import SwiftUI
import Testing

@testable import VigieUI

@MainActor
struct VigieMarkTests {
    @Test func vPathEndpointsScaleToTheSize() {
        let rect = CGRect(x: 0, y: 0, width: 200, height: 200)
        let path = MarkVShape().path(in: rect)
        var points: [CGPoint] = []
        // Path has no Sequence conformance, so forEach is the only way to walk it.
        // swift-format-ignore: ReplaceForEachWithForLoop
        path.forEach { element in
            switch element {
            case .move(let p), .line(let p): points.append(p)
            default: break
            }
        }
        #expect(points == [CGPoint(x: 54, y: 86), CGPoint(x: 100, y: 154), CGPoint(x: 146, y: 86)])
    }

    @Test func dotCenterScalesToTheSize() {
        let rect = CGRect(x: 0, y: 0, width: 200, height: 200)
        let box = MarkDotShape().path(in: rect).boundingRect
        #expect(box == CGRect(x: 84, y: 38, width: 32, height: 32))
        #expect(CGPoint(x: box.midX, y: box.midY) == CGPoint(x: 100, y: 54))
        let small = MarkDotShape(radius: BrandMark.Variant.small.dotRadius).path(in: rect).boundingRect
        #expect(small.width == 36)
    }

    @Test func vProgressDrawsNothingThenEverything() {
        let rect = CGRect(x: 0, y: 0, width: 100, height: 100)
        let v = MarkVShape().path(in: rect)
        #expect(v.trimmedPath(from: 0, to: 0).boundingRect.isEmpty)
        #expect(v.trimmedPath(from: 0, to: 1).boundingRect == v.boundingRect)
        #expect(v.trimmedPath(from: 0, to: 0.5).boundingRect.height > 0)
        #expect(v.trimmedPath(from: 0, to: 0.5).boundingRect.height < v.boundingRect.height + 0.001)
    }

    @Test func rendersAmberTileAndInkDot() throws {
        let renderer = ImageRenderer(content: VigieMark(size: 64))
        renderer.scale = 2
        let image = try #require(renderer.cgImage)
        let rep = NSBitmapImageRep(cgImage: image)
        #expect(rep.pixelsWide == 128)
        // Raw device components: the bitmap holds the sRGB values as drawn.
        let tile = try #require(rep.colorAt(x: 20, y: 70))
        #expect(abs(tile.redComponent - 245 / 255) < 0.02 && abs(tile.greenComponent - 165 / 255) < 0.02)
        #expect(abs(tile.blueComponent - 36 / 255) < 0.02)
        // Dot center: (50, 27) of 100 -> (64, 34.6) of 128 pixels.
        let dot = try #require(rep.colorAt(x: 64, y: 35))
        #expect(abs(dot.redComponent - 22 / 255) < 0.02 && abs(dot.blueComponent - 29 / 255) < 0.02)
    }
}
