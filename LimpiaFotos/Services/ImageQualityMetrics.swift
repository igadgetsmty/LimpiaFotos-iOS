import CoreGraphics
import Foundation
import UIKit

struct QualityMetrics {
    let sharpness: Double
    let brightness: Double
    let darkRatio: Double
}

enum ImageQualityMetrics {
    /// Computes normalized Laplacian variance (sharpness) and luminance statistics on a downscaled grayscale bitmap.
    static func evaluate(cgImage: CGImage) -> QualityMetrics {
        let srcW = cgImage.width
        let srcH = cgImage.height
        guard srcW >= 4, srcH >= 4 else {
            return QualityMetrics(sharpness: 0, brightness: 128, darkRatio: 0)
        }

        let maxDim = 256
        let scale = min(1.0, Double(maxDim) / Double(max(srcW, srcH)))
        let w = max(8, Int(Double(srcW) * scale))
        let h = max(8, Int(Double(srcH) * scale))

        var pixels = [UInt8](repeating: 0, count: w * h)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: &pixels,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return QualityMetrics(sharpness: 0, brightness: 128, darkRatio: 0)
        }

        ctx.interpolationQuality = .low
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))

        let total = w * h
        var sumBrightness: Double = 0
        var darkCount = 0

        for px in pixels {
            let val = Double(px)
            sumBrightness += val
            if px < 35 {
                darkCount += 1
            }
        }

        let brightness = sumBrightness / Double(total)
        let darkRatio = Double(darkCount) / Double(total)

        // 4-neighbor Laplacian variance: [0, 1, 0; 1, -4, 1; 0, 1, 0]
        var lapSum: Double = 0
        var lapSqSum: Double = 0
        let lapCount = (w - 2) * (h - 2)

        if lapCount > 0 {
            for y in 1..<(h - 1) {
                let row = y * w
                for x in 1..<(w - 1) {
                    let idx = row + x
                    let lap = Double(pixels[idx - w])
                        + Double(pixels[idx + w])
                        + Double(pixels[idx - 1])
                        + Double(pixels[idx + 1])
                        - 4.0 * Double(pixels[idx])
                    lapSum += lap
                    lapSqSum += lap * lap
                }
            }
        }

        let meanLap = lapCount > 0 ? lapSum / Double(lapCount) : 0
        let variance = lapCount > 0 ? max(0, (lapSqSum / Double(lapCount)) - (meanLap * meanLap)) : 0

        return QualityMetrics(
            sharpness: (variance * 10).rounded() / 10,
            brightness: (brightness * 10).rounded() / 10,
            darkRatio: darkRatio
        )
    }

    static func qualityScore(sharpness: Double, width: Int, height: Int, brightness: Double) -> Double {
        let sharpNorm = min(sharpness / 350.0, 1.0)
        let mpNorm = min(Double(width * height) / 12_000_000.0, 1.0)
        let exposureNorm = max(0.0, 1.0 - abs(brightness - 128.0) / 128.0)
        return ((sharpNorm * 0.55 + mpNorm * 0.25 + exposureNorm * 0.20) * 1000).rounded() / 10
    }
}
