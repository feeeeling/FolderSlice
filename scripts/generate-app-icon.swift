#!/usr/bin/env swift

import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Generates all 10 standard macOS AppIcon.appiconset PNG sizes (16pt..512pt @1x/@2x, up to 1024x1024)
/// following Apple macOS Human Interface Guidelines (824x824 continuous superellipse squircle inside 1024x1024 canvas
/// with transparent outer margin and subtle elevation drop shadow).
///
/// Visual Motif for Folder Slice (文件夹夹):
/// - Deep sapphire-to-ocean macOS squircle base with subtle top specular rim;
/// - Translucent sky-cyan macOS folder body on the left/center;
/// - Luminous frosted-glass "Edge Slice" floating drawer sliding in from the right edge with crisp file rows
///   and macOS Finder color tag dots (red, amber, green).

struct IconSpec {
    let filename: String
    let pixelSize: Int
    let pointSize: String
    let scale: String
}

let specs: [IconSpec] = [
    IconSpec(filename: "icon_16x16.png", pixelSize: 16, pointSize: "16x16", scale: "1x"),
    IconSpec(filename: "icon_16x16@2x.png", pixelSize: 32, pointSize: "16x16", scale: "2x"),
    IconSpec(filename: "icon_32x32.png", pixelSize: 32, pointSize: "32x32", scale: "1x"),
    IconSpec(filename: "icon_32x32@2x.png", pixelSize: 64, pointSize: "32x32", scale: "2x"),
    IconSpec(filename: "icon_128x128.png", pixelSize: 128, pointSize: "128x128", scale: "1x"),
    IconSpec(filename: "icon_128x128@2x.png", pixelSize: 256, pointSize: "128x128", scale: "2x"),
    IconSpec(filename: "icon_256x256.png", pixelSize: 256, pointSize: "256x256", scale: "1x"),
    IconSpec(filename: "icon_256x256@2x.png", pixelSize: 512, pointSize: "256x256", scale: "2x"),
    IconSpec(filename: "icon_512x512.png", pixelSize: 512, pointSize: "512x512", scale: "1x"),
    IconSpec(filename: "icon_512x512@2x.png", pixelSize: 1024, pointSize: "512x512", scale: "2x"),
]

func roundedCGPath(rect: CGRect, radius: CGFloat) -> CGPath {
    CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

func makeFolderPath(in rect: CGRect) -> CGPath {
    let path = CGMutablePath()
    let minX = rect.minX
    let maxX = rect.maxX
    let minY = rect.minY
    let maxY = rect.maxY
    let tabHeight = rect.height * 0.14
    let bodyTopY = maxY - tabHeight
    let tabWidth = rect.width * 0.42
    let r: CGFloat = rect.width * 0.085
    let slopeDX = tabHeight * 0.65

    path.move(to: CGPoint(x: minX + r, y: minY))
    path.addLine(to: CGPoint(x: maxX - r, y: minY))
    path.addArc(tangent1End: CGPoint(x: maxX, y: minY), tangent2End: CGPoint(x: maxX, y: minY + r), radius: r)
    path.addLine(to: CGPoint(x: maxX, y: bodyTopY - r))
    path.addArc(tangent1End: CGPoint(x: maxX, y: bodyTopY), tangent2End: CGPoint(x: maxX - r, y: bodyTopY), radius: r)
    path.addLine(to: CGPoint(x: minX + tabWidth + slopeDX, y: bodyTopY))
    path.addLine(to: CGPoint(x: minX + tabWidth, y: maxY))
    path.addLine(to: CGPoint(x: minX + r, y: maxY))
    path.addArc(tangent1End: CGPoint(x: minX, y: maxY), tangent2End: CGPoint(x: minX, y: maxY - r), radius: r)
    path.addLine(to: CGPoint(x: minX, y: minY + r))
    path.addArc(tangent1End: CGPoint(x: minX, y: minY), tangent2End: CGPoint(x: minX + r, y: minY), radius: r)
    path.closeSubpath()
    return path
}

func renderMaster1024Icon() -> CGImage {
    let dim = 1024
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(
        data: nil,
        width: dim,
        height: dim,
        bitsPerComponent: 8,
        bytesPerRow: dim * 4,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high

    // Clear transparent background (Apple HIG 100px margin around 824x824 squircle)
    ctx.clear(CGRect(x: 0, y: 0, width: dim, height: dim))

    let squircleRect = CGRect(x: 100, y: 100, width: 824, height: 824)
    let squircleRadius: CGFloat = 186.0
    let squirclePath = roundedCGPath(rect: squircleRect, radius: squircleRadius)

    // 1. Outer macOS HIG elevation shadow
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -14),
        blur: 28,
        color: CGColor(srgbRed: 0.02, green: 0.07, blue: 0.18, alpha: 0.36)
    )
    ctx.addPath(squirclePath)
    ctx.setFillColor(CGColor(srgbRed: 0.07, green: 0.19, blue: 0.42, alpha: 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    // 2. Clip to Squircle for interior background & glow
    ctx.saveGState()
    ctx.addPath(squirclePath)
    ctx.clip()

    // Deep sapphire -> ocean blue -> vibrant cyan-indigo background gradient
    let bgColors: [CGColor] = [
        CGColor(srgbRed: 0.05, green: 0.11, blue: 0.25, alpha: 1.0), // bottom deep navy
        CGColor(srgbRed: 0.08, green: 0.27, blue: 0.58, alpha: 1.0), // mid royal blue
        CGColor(srgbRed: 0.14, green: 0.49, blue: 0.88, alpha: 1.0), // top bright azure
    ]
    let bgLocations: [CGFloat] = [0.0, 0.52, 1.0]
    let bgGradient = CGGradient(colorsSpace: cs, colors: bgColors as CFArray, locations: bgLocations)!
    ctx.drawLinearGradient(
        bgGradient,
        start: CGPoint(x: 512, y: 100),
        end: CGPoint(x: 512, y: 924),
        options: []
    )

    // Soft radial ambient glow on the right edge (highlighting the "Edge Wake" origin)
    let glowColors: [CGColor] = [
        CGColor(srgbRed: 0.38, green: 0.86, blue: 1.0, alpha: 0.46),
        CGColor(srgbRed: 0.20, green: 0.60, blue: 0.98, alpha: 0.0),
    ]
    let glowGrad = CGGradient(colorsSpace: cs, colors: glowColors as CFArray, locations: [0.0, 1.0])!
    ctx.drawRadialGradient(
        glowGrad,
        startCenter: CGPoint(x: 860, y: 504),
        startRadius: 0,
        endCenter: CGPoint(x: 860, y: 504),
        endRadius: 440,
        options: [.drawsBeforeStartLocation]
    )

    // 3. Back Folder Tab & Folder Body (Classic macOS Sky-Blue Folder shifted slightly left)
    let folderRect = CGRect(x: 196, y: 266, width: 492, height: 422)
    let backFolderPath = makeFolderPath(in: folderRect)

    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -12),
        blur: 24,
        color: CGColor(srgbRed: 0.01, green: 0.05, blue: 0.14, alpha: 0.38)
    )
    ctx.addPath(backFolderPath)
    ctx.setFillColor(CGColor(srgbRed: 0.20, green: 0.63, blue: 0.96, alpha: 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(backFolderPath)
    ctx.clip()
    let backTabGrad = CGGradient(
        colorsSpace: cs,
        colors: [
            CGColor(srgbRed: 0.16, green: 0.56, blue: 0.92, alpha: 1.0),
            CGColor(srgbRed: 0.36, green: 0.77, blue: 1.00, alpha: 1.0),
        ] as CFArray,
        locations: [0.0, 1.0]
    )!
    ctx.drawLinearGradient(
        backTabGrad,
        start: CGPoint(x: folderRect.midX, y: folderRect.minY),
        end: CGPoint(x: folderRect.midX, y: folderRect.maxY),
        options: []
    )
    ctx.restoreGState()

    // White inner paper sheet peeking out of the folder
    let paperRect = CGRect(x: 230, y: 330, width: 424, height: 292)
    let paperPath = roundedCGPath(rect: paperRect, radius: 26)
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: 3),
        blur: 10,
        color: CGColor(srgbRed: 0.0, green: 0.12, blue: 0.30, alpha: 0.20)
    )
    ctx.addPath(paperPath)
    ctx.setFillColor(CGColor(srgbRed: 0.96, green: 0.98, blue: 1.0, alpha: 0.94))
    ctx.fillPath()
    ctx.restoreGState()

    // Front folder pocket flap
    let frontPocketRect = CGRect(x: 196, y: 266, width: 492, height: 316)
    let frontPocketPath = roundedCGPath(rect: frontPocketRect, radius: 42)
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: 4),
        blur: 12,
        color: CGColor(srgbRed: 0.02, green: 0.14, blue: 0.34, alpha: 0.24)
    )
    ctx.addPath(frontPocketPath)
    ctx.setFillColor(CGColor(srgbRed: 0.35, green: 0.78, blue: 1.0, alpha: 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(frontPocketPath)
    ctx.clip()
    let pocketGrad = CGGradient(
        colorsSpace: cs,
        colors: [
            CGColor(srgbRed: 0.24, green: 0.68, blue: 0.98, alpha: 1.0),
            CGColor(srgbRed: 0.53, green: 0.88, blue: 1.00, alpha: 1.0),
        ] as CFArray,
        locations: [0.0, 1.0]
    )!
    ctx.drawLinearGradient(
        pocketGrad,
        start: CGPoint(x: frontPocketRect.midX, y: frontPocketRect.minY),
        end: CGPoint(x: frontPocketRect.midX, y: frontPocketRect.maxY),
        options: []
    )
    // Top highlight stripe on folder pocket
    ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.55))
    ctx.setLineWidth(5)
    ctx.move(to: CGPoint(x: frontPocketRect.minX + 34, y: frontPocketRect.maxY - 3))
    ctx.addLine(to: CGPoint(x: frontPocketRect.maxX - 34, y: frontPocketRect.maxY - 3))
    ctx.strokePath()
    ctx.restoreGState()

    // 4. Foreground "Floating Edge Slice Drawer" (frosted glass panel docked near the right edge)
    let sliceRect = CGRect(x: 470, y: 222, width: 374, height: 564)
    let slicePath = roundedCGPath(rect: sliceRect, radius: 52)

    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: -16, height: -14),
        blur: 34,
        color: CGColor(srgbRed: 0.02, green: 0.08, blue: 0.22, alpha: 0.45)
    )
    ctx.addPath(slicePath)
    ctx.setFillColor(CGColor(srgbRed: 0.97, green: 0.99, blue: 1.0, alpha: 0.93))
    ctx.fillPath()
    ctx.restoreGState()

    // Glass slice gradient + crisp inner border
    ctx.saveGState()
    ctx.addPath(slicePath)
    ctx.clip()
    let glassGrad = CGGradient(
        colorsSpace: cs,
        colors: [
            CGColor(srgbRed: 0.90, green: 0.95, blue: 1.00, alpha: 0.96),
            CGColor(srgbRed: 0.99, green: 1.00, blue: 1.00, alpha: 0.98),
        ] as CFArray,
        locations: [0.0, 1.0]
    )!
    ctx.drawLinearGradient(
        glassGrad,
        start: CGPoint(x: sliceRect.midX, y: sliceRect.minY),
        end: CGPoint(x: sliceRect.midX, y: sliceRect.maxY),
        options: []
    )

    // Search capsule bar at top of floating slice
    let searchPill = CGRect(x: sliceRect.minX + 34, y: sliceRect.maxY - 96, width: sliceRect.width - 68, height: 48)
    ctx.addPath(roundedCGPath(rect: searchPill, radius: 24))
    ctx.setFillColor(CGColor(srgbRed: 0.14, green: 0.34, blue: 0.64, alpha: 0.11))
    ctx.fillPath()

    // Accent green dot inside search bar (Passive Focus zero-steal indicator)
    ctx.setFillColor(CGColor(srgbRed: 0.16, green: 0.76, blue: 0.44, alpha: 1.0))
    ctx.fillEllipse(in: CGRect(x: searchPill.minX + 16, y: searchPill.midY - 9, width: 18, height: 18))

    let searchLine = CGRect(x: searchPill.minX + 46, y: searchPill.midY - 6, width: 138, height: 12)
    ctx.addPath(roundedCGPath(rect: searchLine, radius: 6))
    ctx.setFillColor(CGColor(srgbRed: 0.22, green: 0.35, blue: 0.54, alpha: 0.30))
    ctx.fillPath()

    // Three clean file item cards inside the floating slice with Finder color tag dots
    let rowColors: [(icon: CGColor, tag: CGColor, selected: Bool)] = [
        (
            CGColor(srgbRed: 0.13, green: 0.54, blue: 0.96, alpha: 1.0),
            CGColor(srgbRed: 0.98, green: 0.33, blue: 0.31, alpha: 1.0), // Finder Red
            true
        ),
        (
            CGColor(srgbRed: 0.55, green: 0.36, blue: 0.96, alpha: 1.0),
            CGColor(srgbRed: 0.99, green: 0.64, blue: 0.16, alpha: 1.0), // Finder Orange
            false
        ),
        (
            CGColor(srgbRed: 0.15, green: 0.74, blue: 0.58, alpha: 1.0),
            CGColor(srgbRed: 0.20, green: 0.78, blue: 0.35, alpha: 1.0), // Finder Green
            false
        ),
    ]

    for (idx, spec) in rowColors.enumerated() {
        let rowY = sliceRect.maxY - 216 - CGFloat(idx) * 124
        let rowRect = CGRect(x: sliceRect.minX + 28, y: rowY, width: sliceRect.width - 56, height: 98)
        let rowPath = roundedCGPath(rect: rowRect, radius: 24)
        ctx.addPath(rowPath)
        if spec.selected {
            ctx.setFillColor(CGColor(srgbRed: 0.12, green: 0.52, blue: 0.96, alpha: 0.16))
        } else {
            ctx.setFillColor(CGColor(srgbRed: 0.16, green: 0.28, blue: 0.48, alpha: 0.06))
        }
        ctx.fillPath()

        // Thumbnail tile
        let thumbRect = CGRect(x: rowRect.minX + 18, y: rowRect.midY - 27, width: 54, height: 54)
        ctx.addPath(roundedCGPath(rect: thumbRect, radius: 14))
        ctx.setFillColor(spec.icon)
        ctx.fillPath()

        // Primary title pill
        let titleWidth: CGFloat = idx == 0 ? 150 : (idx == 1 ? 132 : 142)
        let titleRect = CGRect(x: thumbRect.maxX + 18, y: rowRect.midY + 6, width: titleWidth, height: 15)
        ctx.addPath(roundedCGPath(rect: titleRect, radius: 7.5))
        ctx.setFillColor(CGColor(srgbRed: 0.11, green: 0.19, blue: 0.32, alpha: spec.selected ? 0.86 : 0.68))
        ctx.fillPath()

        // Subtitle pill
        let subRect = CGRect(x: thumbRect.maxX + 18, y: rowRect.midY - 18, width: 96, height: 11)
        ctx.addPath(roundedCGPath(rect: subRect, radius: 5.5))
        ctx.setFillColor(CGColor(srgbRed: 0.32, green: 0.42, blue: 0.56, alpha: 0.38))
        ctx.fillPath()

        // Finder Color Tag Dot on right
        let dotRect = CGRect(x: rowRect.maxX - 38, y: rowRect.midY - 10, width: 20, height: 20)
        ctx.setFillColor(spec.tag)
        ctx.fillEllipse(in: dotRect)
    }

    ctx.restoreGState()

    // Crisp specular border around the floating glass slice
    ctx.saveGState()
    ctx.addPath(slicePath)
    ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.85))
    ctx.setLineWidth(4.5)
    ctx.strokePath()
    ctx.restoreGState()

    // Glowing right-edge trigger bar indicator (6pt Multi-slot / Edge Wake motif)
    let edgePillRect = CGRect(x: 882, y: 372, width: 16, height: 264)
    ctx.saveGState()
    ctx.setShadow(
        offset: .zero,
        blur: 18,
        color: CGColor(srgbRed: 0.42, green: 0.92, blue: 1.0, alpha: 0.90)
    )
    ctx.addPath(roundedCGPath(rect: edgePillRect, radius: 8))
    ctx.setFillColor(CGColor(srgbRed: 0.68, green: 0.96, blue: 1.0, alpha: 0.96))
    ctx.fillPath()
    ctx.restoreGState()

    // Subtle inner rim highlight around the outer squircle
    ctx.addPath(roundedCGPath(rect: squircleRect.insetBy(dx: 2, dy: 2), radius: squircleRadius - 2))
    ctx.setStrokeColor(CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.22))
    ctx.setLineWidth(4.0)
    ctx.strokePath()

    ctx.restoreGState() // end squircle clip

    return ctx.makeImage()!
}

func downsample(_ master: CGImage, to pixelSize: Int) -> CGImage {
    if master.width == pixelSize && master.height == pixelSize {
        return master
    }
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(
        data: nil,
        width: pixelSize,
        height: pixelSize,
        bitsPerComponent: 8,
        bytesPerRow: pixelSize * 4,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.interpolationQuality = .high
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.draw(master, in: CGRect(x: 0, y: 0, width: pixelSize, height: pixelSize))
    return ctx.makeImage()!
}

func writePNG(_ image: CGImage, to url: URL) throws {
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        throw NSError(domain: "IconGen", code: 1, userInfo: [NSLocalizedDescriptionKey: "Cannot create PNG destination"])
    }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else {
        throw NSError(domain: "IconGen", code: 2, userInfo: [NSLocalizedDescriptionKey: "Cannot finalize PNG \(url.lastPathComponent)"])
    }
}

let scriptURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
let rootDir = scriptURL.deletingLastPathComponent().deletingLastPathComponent()
let appIconDir = rootDir.appendingPathComponent("FolderSlice/Assets.xcassets/AppIcon.appiconset", isDirectory: true)
try FileManager.default.createDirectory(at: appIconDir, withIntermediateDirectories: true)

let master = renderMaster1024Icon()
for spec in specs {
    let scaled = downsample(master, to: spec.pixelSize)
    let outURL = appIconDir.appendingPathComponent(spec.filename)
    try writePNG(scaled, to: outURL)
}

var imagesJSON: [[String: String]] = []
for spec in specs {
    imagesJSON.append([
        "filename": spec.filename,
        "idiom": "mac",
        "scale": spec.scale,
        "size": spec.pointSize,
    ])
}

let contentsDict: [String: Any] = [
    "images": imagesJSON,
    "info": [
        "author": "xcode",
        "version": 1,
    ],
]
let jsonData = try JSONSerialization.data(withJSONObject: contentsDict, options: [.prettyPrinted, .sortedKeys])
try jsonData.write(to: appIconDir.appendingPathComponent("Contents.json"), options: .atomic)
print("Generated 10 macOS AppIcon PNG assets and updated Contents.json in \(appIconDir.path)")
