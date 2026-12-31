import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import UIKit

/// Renders the live card recorder bar directly into a `CVPixelBuffer` / `CMSampleBuffer`
/// so it can float over games inside iOS Picture in Picture (`AVPictureInPictureController`).
enum PiPBoardRenderer {
    static let width = 760
    static let height = 168

    static func makeSampleBuffer(from state: CardRecorderState) -> CMSampleBuffer? {
        guard let pixelBuffer = renderPixelBuffer(from: state) else { return nil }

        var formatDescription: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &formatDescription
        )
        guard status == noErr, let formatDesc = formatDescription else { return nil }

        let now = CMClockGetTime(CMClockGetHostTimeClock())
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 2),
            presentationTimeStamp: now,
            decodeTimeStamp: .invalid
        )

        var sampleBuffer: CMSampleBuffer?
        let sampleStatus = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: formatDesc,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        guard sampleStatus == noErr, let buffer = sampleBuffer else { return nil }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: true) as? [NSMutableDictionary],
           let dict = attachments.first {
            dict[kCMSampleAttachmentKey_DisplayImmediately as String] = kCFBooleanTrue
        }
        return buffer
    }

    static func renderPixelBuffer(from state: CardRecorderState) -> CVPixelBuffer? {
        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pixelBuffer
        )
        guard status == kCVReturnSuccess, let buffer = pixelBuffer else { return nil }

        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

        guard let context = CGContext(
            data: baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        // Flip to top-left UIKit coordinates for crisp text drawing.
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)

        UIGraphicsPushContext(context)
        defer { UIGraphicsPopContext() }

        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        UIColor(red: 0.08, green: 0.10, blue: 0.14, alpha: 1.0).setFill()
        context.fill(bounds)

        // Subtle header divider line.
        let topBarHeight: CGFloat = 104
        let padX: CGFloat = 14
        let colCount = CGFloat(CardRank.douDizhuOrder.count)
        let cellW = (CGFloat(width) - padX * 2) / colCount

        for (idx, rank) in CardRank.douDizhuOrder.enumerated() {
            let count = state.remainingCounts[rank.rawValue]
            let x = padX + CGFloat(idx) * cellW
            let cellRect = CGRect(x: x + 2, y: 12, width: cellW - 4, height: topBarHeight - 18)

            let bgColor: UIColor
            if count == 0 {
                bgColor = UIColor.white.withAlphaComponent(0.05)
            } else if count == 4 && rank != .joker {
                bgColor = UIColor(red: 0.85, green: 0.28, blue: 0.24, alpha: 0.28)
            } else if rank == .joker && count > 0 {
                bgColor = UIColor(red: 0.96, green: 0.65, blue: 0.14, alpha: 0.30)
            } else {
                bgColor = UIColor.white.withAlphaComponent(0.11)
            }

            let path = UIBezierPath(roundedRect: cellRect, cornerRadius: 8)
            bgColor.setFill()
            path.fill()

            let rankColor: UIColor = count == 0
                ? UIColor.white.withAlphaComponent(0.32)
                : (rank == .joker ? UIColor(red: 1.0, green: 0.78, blue: 0.30, alpha: 1.0) : .white)

            drawCentered(
                rank.displayName,
                in: CGRect(x: cellRect.minX, y: cellRect.minY + 6, width: cellRect.width, height: 30),
                font: .systemFont(ofSize: 22, weight: .bold),
                color: rankColor
            )

            let countColor: UIColor
            if count == 0 {
                countColor = UIColor.white.withAlphaComponent(0.28)
            } else if count == 4 || (rank == .joker && count == 2) {
                countColor = UIColor(red: 1.0, green: 0.45, blue: 0.38, alpha: 1.0)
            } else {
                countColor = UIColor(red: 0.45, green: 0.90, blue: 0.65, alpha: 1.0)
            }

            drawCentered(
                "\(count)",
                in: CGRect(x: cellRect.minX, y: cellRect.minY + 40, width: cellRect.width, height: 36),
                font: .monospacedDigitSystemFont(ofSize: 28, weight: .heavy),
                color: countColor
            )
        }

        // Divider
        UIColor.white.withAlphaComponent(0.14).setFill()
        context.fill(CGRect(x: padX, y: topBarHeight + 2, width: CGFloat(width) - padX * 2, height: 1))

        // Bottom info strip: 上家 / 下家 / 剩余 / 状态
        let p2Text = "上家: \(CardRank.formatPlayed(state.player2LastPlayed))"
        let p1Text = "下家: \(CardRank.formatPlayed(state.player1LastPlayed))"
        let sec = Int(state.lastScanTimestamp > 0 ? state.lastScanTimestamp : Date().timeIntervalSince1970) % 100
        let metaText = "剩\(state.totalRemaining)张 · \(state.isBroadcastActive ? (state.isMonitoring ? "识别中" : "已暂停") : "手动") · \(sec)s"

        let rowY: CGFloat = topBarHeight + 14
        drawLeft(p2Text, in: CGRect(x: padX, y: rowY, width: 220, height: 34), font: .systemFont(ofSize: 20, weight: .medium), color: .white.withAlphaComponent(0.9))
        drawLeft(p1Text, in: CGRect(x: 244, y: rowY, width: 220, height: 34), font: .systemFont(ofSize: 20, weight: .medium), color: .white.withAlphaComponent(0.9))
        drawRight(metaText, in: CGRect(x: 470, y: rowY, width: CGFloat(width) - 470 - padX, height: 34), font: .monospacedDigitSystemFont(ofSize: 18, weight: .semibold), color: UIColor(red: 0.55, green: 0.82, blue: 1.0, alpha: 1.0))

        return buffer
    }

    private static func drawCentered(_ text: String, in rect: CGRect, font: UIFont, color: UIColor) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: paragraph,
        ]
        (text as NSString).draw(in: rect, withAttributes: attrs)
    }

    private static func drawLeft(_ text: String, in rect: CGRect, font: UIFont, color: UIColor) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .left
        paragraph.lineBreakMode = .byTruncatingTail
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: paragraph,
        ]
        (text as NSString).draw(in: rect, withAttributes: attrs)
    }

    private static func drawRight(_ text: String, in rect: CGRect, font: UIFont, color: UIColor) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .right
        paragraph.lineBreakMode = .byTruncatingHead
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: paragraph,
        ]
        (text as NSString).draw(in: rect, withAttributes: attrs)
    }
}
