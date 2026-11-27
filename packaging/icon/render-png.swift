import AppKit
// 把 SVG 渲染成指定边长的 PNG。用法：swift render-png.swift <svg> <png> [边长，默认 1024]（由 make-icon.sh 调用）。
let src = NSImage(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))!
let px = Int(CommandLine.arguments[3]) ?? 1024
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
src.draw(in: NSRect(x: 0, y: 0, width: px, height: px)); NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[2]))
