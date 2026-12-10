// Draws the Mac app's icons into the folder given (macos/bundle runs it):
//
//   AppIcon.icns         the mascot (docs/mascot.svg) on a rounded square,
//                        in Apple's 1024 px layout: an 824 px body with
//                        a 185 px corner radius, so macOS shows it as is
//   MenuIcon.png, @2x    the menu-bar icon: a one-color pixel-art hippo
//                        head, a template image macOS tints for light and
//                        dark menu bars
//   MenuIcon-preview.png the menu-bar icon at 8x, for looking at it
//
//   swift macos/icons/make-icons.swift <repo> <out folder>
import AppKit

let args = CommandLine.arguments
guard args.count == 3 else {
    print("usage: make-icons.swift <repo> <out folder>")
    exit(2)
}
let repo = URL(fileURLWithPath: args[1])
let out = URL(fileURLWithPath: args[2])
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

func png(_ size: Int, _ draw: (CGContext) -> Void) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = ctx
    draw(ctx.cgContext)
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

// MARK: menu-bar icon

// The head from the front, left half only; the right half mirrors it.
// X is drawn, . is empty. The glasses are two empty lenses with a pupil
// in each, the nostrils two empty dots; ears are rings.
let half = [
    "...XXX...",
    "..X...X..",
    "..X...XXX",
    "...XXXXXX",
    "..XXXXXXX",
    ".XXX...XX",
    ".XXX.X.XX",
    ".XXX...XX",
    ".XXXXXXXX",
    "XXXXXXXXX",
    "XXXXXX.XX",
    "XXXXXXXXX",
    "XXXXXXXXX",
    "XXXXXXXXX",
    ".XXXXXXXX",
    "..XXXXXXX",
    "...XXXXXX",
]
let grid = half.map { $0 + String($0.reversed()) }
let gridW = grid[0].count, gridH = grid.count

/// The grid centered in a square `size` px image, `scale` px per cell.
func menuIcon(size: Int, scale: Int) -> Data {
    png(size) { cg in
        cg.setFillColor(NSColor.black.cgColor)
        let x0 = (size - gridW * scale) / 2
        let y0 = (size - gridH * scale) / 2
        for (r, row) in grid.enumerated() {
            for (c, ch) in row.enumerated() where ch == "X" {
                // Core Graphics counts rows up from the bottom.
                cg.fill(CGRect(x: x0 + c * scale, y: size - y0 - (r + 1) * scale, width: scale, height: scale))
            }
        }
    }
}
try menuIcon(size: 18, scale: 1).write(to: out.appending(path: "MenuIcon.png"))
try menuIcon(size: 36, scale: 2).write(to: out.appending(path: "MenuIcon@2x.png"))
try menuIcon(size: 18 * 8, scale: 8).write(to: out.appending(path: "MenuIcon-preview.png"))

// MARK: app icon

guard let mascot = NSImage(contentsOf: repo.appending(path: "docs/mascot.svg")) else {
    print("couldn't read docs/mascot.svg")
    exit(1)
}

func appIcon(_ size: Int) -> Data {
    png(size) { cg in
        let k = CGFloat(size) / 1024
        let body = CGRect(x: 100 * k, y: 100 * k, width: 824 * k, height: 824 * k)
        let shape = CGPath(roundedRect: body, cornerWidth: 185 * k, cornerHeight: 185 * k, transform: nil)
        cg.addPath(shape)
        cg.clip()
        let colors = [NSColor(srgbRed: 0.93, green: 0.91, blue: 0.99, alpha: 1).cgColor,
                      NSColor(srgbRed: 0.79, green: 0.76, blue: 0.94, alpha: 1).cgColor] as CFArray
        let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1])!
        cg.drawLinearGradient(gradient, start: CGPoint(x: body.minX, y: body.maxY),
                              end: CGPoint(x: body.maxX, y: body.minY), options: [])
        // The mascot is taller than wide: fit its height to 88% of the body.
        let h = body.height * 0.88
        let w = h * mascot.size.width / mascot.size.height
        let rect = CGRect(x: body.midX - w / 2, y: body.minY + body.height * 0.05, width: w, height: h)
        mascot.draw(in: rect)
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
guard p.terminationStatus == 0 else { exit(1) }
print("icons in \(out.path)")
