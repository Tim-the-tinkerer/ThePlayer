#!/usr/bin/env swift
import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

func renderIcon(size: Int) -> CGImage? {
    let s = CGFloat(size)
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: nil,
        width: size,
        height: size,
        bitsPerComponent: 8,
        bytesPerRow: size * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }

    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high

    let margin = s * 0.06
    let corner = s * 0.22
    let rect = CGRect(x: margin, y: margin, width: s - margin * 2, height: s - margin * 2)
    let path = CGPath(roundedRect: rect, cornerWidth: corner, cornerHeight: corner, transform: nil)

    ctx.saveGState()
    ctx.addPath(path)
    ctx.clip()

    let colors = [
        CGColor(srgbRed: 0.16, green: 0.15, blue: 0.14, alpha: 1),
        CGColor(srgbRed: 0.08, green: 0.08, blue: 0.09, alpha: 1),
    ] as CFArray
    if let gradient = CGGradient(colorsSpace: colorSpace, colors: colors, locations: [0, 1]) {
        ctx.drawLinearGradient(
            gradient,
            start: CGPoint(x: rect.midX, y: rect.maxY),
            end: CGPoint(x: rect.midX, y: rect.minY),
            options: []
        )
    }
    ctx.restoreGState()

    ctx.setStrokeColor(CGColor(srgbRed: 0.91, green: 0.65, blue: 0.29, alpha: 0.45))
    ctx.setLineWidth(max(1, s * 0.012))
    ctx.addPath(path)
    ctx.strokePath()

    let ring = CGRect(
        x: rect.midX - s * 0.24,
        y: rect.midY - s * 0.24,
        width: s * 0.48,
        height: s * 0.48
    )
    ctx.setStrokeColor(CGColor(srgbRed: 0.91, green: 0.65, blue: 0.29, alpha: 1))
    ctx.setLineWidth(max(1.5, s * 0.028))
    ctx.strokeEllipse(in: ring)

    let play = CGMutablePath()
    let cx = rect.midX + s * 0.015
    let cy = rect.midY
    let half = s * 0.11
    play.move(to: CGPoint(x: cx - half * 0.55, y: cy + half))
    play.addLine(to: CGPoint(x: cx - half * 0.55, y: cy - half))
    play.addLine(to: CGPoint(x: cx + half * 0.85, y: cy))
    play.closeSubpath()
    ctx.setFillColor(CGColor(srgbRed: 0.96, green: 0.94, blue: 0.90, alpha: 1))
    ctx.addPath(play)
    ctx.fillPath()
    return ctx.makeImage()
}

func writePNG(_ image: CGImage, to url: URL) throws {
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        throw NSError(domain: "GenerateAppIcon", code: 1, userInfo: [NSLocalizedDescriptionKey: "Could not create \(url.lastPathComponent)"])
    }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else {
        throw NSError(domain: "GenerateAppIcon", code: 2, userInfo: [NSLocalizedDescriptionKey: "Could not write \(url.lastPathComponent)"])
    }
}

do {
    let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    let assets = root.appendingPathComponent("Assets")
    let iconset = assets.appendingPathComponent("AppIcon.iconset")
    try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
    let sizes: [(Int, String)] = [
        (16, "icon_16x16.png"),
        (32, "diana.k@example.org"),
        (32, "icon_32x32.png"),
        (64, "ivan.p@example.net"),
        (128, "icon_128x128.png"),
        (256, "wendy.h@example.net"),
        (256, "icon_256x256.png"),
        (512, "wendy.h@example.net"),
        (512, "icon_512x512.png"),
        (1024, "walt.e@example.net"),
    ]
    for (px, name) in sizes {
        guard let image = renderIcon(size: px) else {
            throw NSError(domain: "GenerateAppIcon", code: 3, userInfo: [NSLocalizedDescriptionKey: "Could not render \(px)"])
        }
        try writePNG(image, to: iconset.appendingPathComponent(name))
    }
    guard let master = renderIcon(size: 1024) else {
        throw NSError(domain: "GenerateAppIcon", code: 3, userInfo: [NSLocalizedDescriptionKey: "Could not render 1024"])
    }
    try writePNG(master, to: assets.appendingPathComponent("AppIcon-1024.png"))
    let icns = assets.appendingPathComponent("AppIcon.icns")
    let iconutil = Process()
    iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
    iconutil.arguments = ["-c", "icns", iconset.path, "-o", icns.path]
    try iconutil.run()
    iconutil.waitUntilExit()
    if iconutil.terminationStatus != 0 {
        fputs("iconutil failed\n", stderr)
        exit(1)
    }
    print("Wrote \(icns.path)")
} catch {
    fputs("GenerateAppIcon failed: \(error.localizedDescription)\n", stderr)
    exit(1)
}
