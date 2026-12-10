// Draws the Mac app's icons into the folder given (macos/bundle runs it):
//
//   AppIcon.icns         from app-icon.png, scaled so its rounded square
//                        sits on Apple's 1024 px grid (an 824 px body,
//                        100 px margins), the size other apps' icons are
//   MenuIcon.png, @2x    from menubar.svg at 18 and 36 px: a template image
//                        macOS tints for light and dark menu bars
//   *-preview.png        both, large, for looking at them
//
//   swift macos/icons/make-icons.swift <out folder>
import AppKit

let args = CommandLine.arguments
guard args.count == 2 else {
    print("usage: make-icons.swift <out folder>")
    exit(2)
}
let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let out = URL(fileURLWithPath: args[1])
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

func png(_ size: Int, _ draw: (CGContext) -> Void) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = ctx
    ctx.imageInterpolation = .high
    draw(ctx.cgContext)
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

func fail(_ s: String) -> Never {
    print(s)
    exit(1)
}

// MARK: menu-bar icon

guard let glyph = NSImage(contentsOf: here.appending(path: "menubar.svg")) else { fail("couldn't read menubar.svg") }

/// The glyph fitted into a square `size` px image, centered.
func menuIcon(_ size: Int) -> Data {
    png(size) { _ in
        let s = CGFloat(size)
        let k = min(s / glyph.size.width, s / glyph.size.height)
        let w = glyph.size.width * k, h = glyph.size.height * k
        glyph.draw(in: CGRect(x: (s - w) / 2, y: (s - h) / 2, width: w, height: h))
    }
}
try menuIcon(18).write(to: out.appending(path: "MenuIcon.png"))
try menuIcon(36).write(to: out.appending(path: "MenuIcon@2x.png"))
try menuIcon(144).write(to: out.appending(path: "MenuIcon-preview.png"))

// MARK: app icon

guard let source = NSImage(contentsOf: here.appending(path: "app-icon.png")),
      let cg = source.cgImage(forProposedRect: nil, context: nil, hints: nil) else { fail("couldn't read app-icon.png") }

/// The rounded square's solid part: the bounding box of pixels that are
/// nearly opaque, which leaves out the soft glow around it.
func solidBounds(_ image: CGImage) -> CGRect {
    let w = image.width, h = image.height
    var pixels = [UInt8](repeating: 0, count: w * h * 4)
    let ctx = CGContext(data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    var minX = w, minY = h, maxX = -1, maxY = -1
    for y in 0..<h {
        for x in 0..<w where pixels[(y * w + x) * 4 + 3] > 240 {
            minX = min(minX, x); maxX = max(maxX, x)
            minY = min(minY, y); maxY = max(maxY, y)
        }
    }
    // Rows in the buffer run top down; flip to Core Graphics' bottom-up.
    return CGRect(x: minX, y: h - 1 - maxY, width: maxX - minX + 1, height: maxY - minY + 1)
}

let solid = solidBounds(cg)
let full = CGRect(x: 0, y: 0, width: cg.width, height: cg.height)

func appIcon(_ size: Int) -> Data {
    png(size) { ctx in
        let k = CGFloat(size) / 1024
        let body = CGRect(x: 100 * k, y: 100 * k, width: 824 * k, height: 824 * k)
        // Scale the source so its solid square matches the body, glow and all.
        let sx = body.width / solid.width, sy = body.height / solid.height
        let rect = CGRect(x: body.minX - solid.minX * sx, y: body.minY - solid.minY * sy,
                          width: full.width * sx, height: full.height * sy)
        ctx.interpolationQuality = .high
        ctx.draw(cg, in: rect)
    }
}

let iconset = out.appending(path: "AppIcon.iconset")
try? FileManager.default.removeItem(at: iconset)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    try appIcon(base).write(to: iconset.appending(path: "icon_\(base)x\(base).png"))
    try appIcon(base * 2).write(to: iconset.appending(path: "icon_\(base)x\(base)@2x.png"))
}
try appIcon(1024).write(to: out.appending(path: "AppIcon-preview.png"))
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", iconset.path, "-o", out.appending(path: "AppIcon.icns").path]
try p.run()
p.waitUntilExit()
try FileManager.default.removeItem(at: iconset)
guard p.terminationStatus == 0 else { fail("iconutil failed") }
print("icons in \(out.path) (source square \(Int(solid.width))x\(Int(solid.height)) px of \(cg.width))")
