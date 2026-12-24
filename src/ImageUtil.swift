// 跨平台图片小工具（macOS / iOS）
//
// 2026-11-16：Bridge 里的 imageDataURL / imageColor 原来直接用 UIImage /
// UIGraphicsImageRenderer，导致 macOS 目标编译失败。这里改用 CoreGraphics +
// ImageIO，macOS 与 iOS 共用同一份实现。

import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

enum ImageUtil {

    /// 下载后的图片 → 缩小 JPEG dataURL（给网页 canvas 取色/显示用）
    /// 返回 (dataUrl, diag)
    static func smallDataURL(from data: Data, maxSide: CGFloat = 48, quality: Double = 0.8) -> (String, String) {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            return ("", "decode \(data.count)B")
        }
        let w = CGFloat(cg.width), h = CGFloat(cg.height)
        guard w > 0, h > 0 else { return ("", "zero-size") }
        let scale = min(1, maxSide / max(w, h))
        let tw = max(1, Int((w * scale).rounded()))
        let th = max(1, Int((h * scale).rounded()))
        guard let ctx = CGContext(data: nil, width: tw, height: th,
                                  bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return ("", "ctx-fail")
        }
        ctx.interpolationQuality = .high
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: tw, height: th))
        guard let out = ctx.makeImage() else { return ("", "render-fail") }
        let buf = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(buf, UTType.jpeg.identifier as CFString, 1, nil) else {
            return ("", "dest-fail")
        }
        CGImageDestinationAddImage(dest, out, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return ("", "encode-fail") }
        return ("data:image/jpeg;base64," + (buf as Data).base64EncodedString(), "")
    }

    /// 图片平均色（缩到 1x1 后读像素），返回 (#RRGGBB, diag)
    static func averageHex(from data: Data) -> (String, String) {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            return ("", "decode \(data.count)B")
        }
        var pixel = [UInt8](repeating: 0, count: 4)
        guard let ctx = CGContext(data: &pixel, width: 1, height: 1,
                                  bitsPerComponent: 8, bytesPerRow: 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return ("", "ctx-fail")
        }
        ctx.interpolationQuality = .high
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return (String(format: "#%02X%02X%02X", pixel[0], pixel[1], pixel[2]), "")
    }
}
