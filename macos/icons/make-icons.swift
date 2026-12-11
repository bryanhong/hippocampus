// Draws the Mac app's icons into the folder given (macos/bundle runs it):
//
//   AppIcon.icon         an Icon Composer document from app-icon.png:
//                        the artwork cropped to its solid square as one
//                        full-bleed layer (macos/bundle compiles it)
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

/// The rounded square's solid part, in the image's top-down pixel
/// coordinates: the bounding box of pixels that are nearly opaque, which
/// leaves out the soft glow and shadow around it.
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
    return CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
}

// macOS 26 boxes any icon that isn't its rounded-square shape in a gray
// tile, so the app ships an Icon Composer document instead of an .icns:
// one full-bleed layer, the artwork cropped to its solid square, which
// macOS cuts to its own shape. macos/bundle compiles it with actool.
let solid = solidBounds(cg)
guard let art = cg.cropping(to: solid) else { fail("couldn't crop app-icon.png") }
let doc = out.appending(path: "AppIcon.icon")
try? FileManager.default.removeItem(at: doc)
try FileManager.default.createDirectory(at: doc.appending(path: "Assets"), withIntermediateDirectories: true)
let layer = png(1024) { ctx in
    // The square's rounded corners are transparent; the fill below shows there.
    ctx.interpolationQuality = .high
    ctx.draw(art, in: CGRect(x: 0, y: 0, width: 1024, height: 1024))
}
try layer.write(to: doc.appending(path: "Assets/art.png"))
try layer.write(to: out.appending(path: "AppIcon-preview.png"))
let json = """
{
  "fill" : { "solid" : "srgb:0.13,0.12,0.36,1.0" },
  "groups" : [
    {
      "layers" : [
        { "image-name" : "art.png", "name" : "art", "glass" : false }
      ]
    }
  ],
  "supported-platforms" : { "squares" : "shared" }
}
"""
try Data(json.utf8).write(to: doc.appending(path: "icon.json"))
print("icons in \(out.path) (artwork square \(Int(solid.width))x\(Int(solid.height)) px of \(cg.width))")
