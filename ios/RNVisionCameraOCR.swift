import Foundation
import UIKit
import CoreMedia
import CoreVideo
import QuartzCore
import VisionCamera
import MLKitVision
import MLKitTextRecognition
import MLKitTextRecognitionChinese
import MLKitTextRecognitionDevanagari
import MLKitTextRecognitionJapanese
import MLKitTextRecognitionKorean
import MLKitCommon

/**
 * Frame processor plugin that runs ML Kit text recognition on a quadrilateral
 * region of the camera frame (iOS counterpart of RNVisionCameraOCRPlugin.kt).
 *
 * The polygon is sampled from the luminance (Y) plane into an upright grayscale
 * rectangle, which removes any tilt of the tag, and passed to ML Kit.
 *
 * Init options:
 *  - language:  "latin" (default), "chinese", "devanagari", "japanese", "korean"
 *  - benchmark: true logs per-call timings with the "OCRTiming" prefix.
 *
 * Call arguments (frame/sensor coordinates, i.e. pixel buffer coordinates):
 *  - topLeft, topRight, bottomRight, bottomLeft: {x, y} polygon corners in card order
 *    (required); topLeft->topRight becomes the top edge of the image.
 */
@objc(RNVisionCameraOCR)
public class RNVisionCameraOCR: FrameProcessorPlugin {

    private static let minCropSize = 16
    private static let pointKeys = ["topLeft", "topRight", "bottomRight", "bottomLeft"]

    private var textRecognizer = TextRecognizer()
    private static let latinOptions = TextRecognizerOptions()
    private static let chineseOptions = ChineseTextRecognizerOptions()
    private static let devanagariOptions = DevanagariTextRecognizerOptions()
    private static let japaneseOptions = JapaneseTextRecognizerOptions()
    private static let koreanOptions = KoreanTextRecognizerOptions()
    private var benchmark = false


    public override init(proxy: VisionCameraProxyHolder, options: [AnyHashable: Any]! = [:]) {
        super.init(proxy: proxy, options: options)
        let language = options["language"] as? String ?? "latin"
        switch language {
        case "chinese":
            self.textRecognizer = TextRecognizer.textRecognizer(options: RNVisionCameraOCR.chineseOptions)
        case "devanagari":
            self.textRecognizer = TextRecognizer.textRecognizer(options: RNVisionCameraOCR.devanagariOptions)
        case "japanese":
            self.textRecognizer = TextRecognizer.textRecognizer(options: RNVisionCameraOCR.japaneseOptions)
        case "korean":
            self.textRecognizer = TextRecognizer.textRecognizer(options: RNVisionCameraOCR.koreanOptions)
        default:
            self.textRecognizer = TextRecognizer.textRecognizer(options: RNVisionCameraOCR.latinOptions)
        }
        self.benchmark = (options["benchmark"] as? Bool) ?? false
    }


    public override func callback(_ frame: Frame, withArguments arguments: [AnyHashable: Any]?) -> Any? {
        guard let polygon = parsePolygon(arguments) else { return nil }

        let start = CACurrentMediaTime()
        guard let prepared = uprightImage(frame: frame, polygon: polygon) else { return nil }
        let preparedAt = CACurrentMediaTime()

        let image = VisionImage(image: prepared)
        // The crop is already upright: topLeft->topRight is its top edge.
        image.orientation = .up

        do {
            let result = try self.textRecognizer.results(in: image)

            if benchmark {
                let doneAt = CACurrentMediaTime()
                NSLog("OCRTiming frame=%ldx%ld input=%ldx%ld prepareMs=%.2f ocrMs=%.2f totalMs=%.2f",
                      frame.width, frame.height,
                      Int(prepared.size.width), Int(prepared.size.height),
                      (preparedAt - start) * 1000, (doneAt - preparedAt) * 1000, (doneAt - start) * 1000)
            }

            if result.text.isEmpty {
                return [String: Any]()
            }
            return [
                "resultText": result.text,
                "blocks": RNVisionCameraOCR.processBlocks(blocks: result.blocks),
            ] as [String: Any]
        } catch {
            print("Failed to recognize text: \(error.localizedDescription).")
            return nil
        }
    }

    private func parsePolygon(_ arguments: [AnyHashable: Any]?) -> [CGPoint]? {
        guard let arguments = arguments else { return nil }
        var points: [CGPoint] = []
        for key in RNVisionCameraOCR.pointKeys {
            guard let point = arguments[key] as? [AnyHashable: Any],
                  let x = (point["x"] as? NSNumber)?.doubleValue,
                  let y = (point["y"] as? NSNumber)?.doubleValue else {
                return nil
            }
            points.append(CGPoint(x: x, y: y))
        }
        return points
    }

    /**
     * Builds an upright grayscale image of the polygon straight from the luminance of
     * the pixel buffer. The corners are expected in card order (topLeft, topRight,
     * bottomRight, bottomLeft), so sampling the quad into a rectangle removes any tilt
     * of the tag. Returns nil when the region is too small or the format unsupported.
     */
    private func uprightImage(frame: Frame, polygon: [CGPoint]) -> UIImage? {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(frame.buffer) else { return nil }

        let topLeft = polygon[0], topRight = polygon[1], bottomRight = polygon[2], bottomLeft = polygon[3]

        let outWidth = Int(((distance(topLeft, topRight) + distance(bottomLeft, bottomRight)) / 2).rounded())
        let outHeight = Int(((distance(topLeft, bottomLeft) + distance(topRight, bottomRight)) / 2).rounded())
        if outWidth < RNVisionCameraOCR.minCropSize || outHeight < RNVisionCameraOCR.minCropSize { return nil }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let frameWidth = CVPixelBufferGetWidth(pixelBuffer)
        let frameHeight = CVPixelBufferGetHeight(pixelBuffer)

        // Copy only the rows/columns the quad touches (plus one pixel for interpolation).
        let xs = polygon.map { $0.x }, ys = polygon.map { $0.y }
        let srcLeft = clamp(Int(floor(xs.min()!)), 0, frameWidth - 1)
        let srcTop = clamp(Int(floor(ys.min()!)), 0, frameHeight - 1)
        let srcRight = clamp(Int(ceil(xs.max()!)) + 1, srcLeft + 1, frameWidth)
        let srcBottom = clamp(Int(ceil(ys.max()!)) + 1, srcTop + 1, frameHeight)
        let srcWidth = srcRight - srcLeft
        let srcHeight = srcBottom - srcTop

        guard let src = copyLumaRegion(pixelBuffer, left: srcLeft, top: srcTop, width: srcWidth, height: srcHeight) else {
            return nil
        }

        let maxX = Float(srcWidth - 1)
        let maxY = Float(srcHeight - 1)
        // Quad corners relative to the copied region.
        let tlX = Float(topLeft.x) - Float(srcLeft), tlY = Float(topLeft.y) - Float(srcTop)
        let trX = Float(topRight.x) - Float(srcLeft), trY = Float(topRight.y) - Float(srcTop)
        let brX = Float(bottomRight.x) - Float(srcLeft), brY = Float(bottomRight.y) - Float(srcTop)
        let blX = Float(bottomLeft.x) - Float(srcLeft), blY = Float(bottomLeft.y) - Float(srcTop)

        var out = [UInt8](repeating: 0, count: outWidth * outHeight)
        src.withUnsafeBufferPointer { s in
            out.withUnsafeMutableBufferPointer { o in
                for row in 0..<outHeight {
                    // Bilinear interpolation of the quad: walk down the left and right
                    // edges, then across the row between them.
                    let v = (Float(row) + 0.5) / Float(outHeight)
                    let leftX = tlX + (blX - tlX) * v
                    let leftY = tlY + (blY - tlY) * v
                    let rightX = trX + (brX - trX) * v
                    let rightY = trY + (brY - trY) * v
                    let rowOffset = row * outWidth

                    for col in 0..<outWidth {
                        let u = (Float(col) + 0.5) / Float(outWidth)
                        let srcX = min(max(leftX + (rightX - leftX) * u, 0), maxX)
                        let srcY = min(max(leftY + (rightY - leftY) * u, 0), maxY)

                        let x0 = Int(srcX)
                        let y0 = Int(srcY)
                        let x1 = min(x0 + 1, srcWidth - 1)
                        let y1 = min(y0 + 1, srcHeight - 1)
                        let fx = srcX - Float(x0)
                        let fy = srcY - Float(y0)

                        let row0 = y0 * srcWidth
                        let row1 = y1 * srcWidth
                        let p00 = Float(s[row0 + x0])
                        let p10 = Float(s[row0 + x1])
                        let p01 = Float(s[row1 + x0])
                        let p11 = Float(s[row1 + x1])
                        let top = p00 + (p10 - p00) * fx
                        let bottom = p01 + (p11 - p01) * fx
                        o[rowOffset + col] = UInt8(min(top + (bottom - top) * fy + 0.5, 255))
                    }
                }
            }
        }

        return grayscaleImage(out, width: outWidth, height: outHeight)
    }

    /**
     * Copies a rectangle of the luminance into a tightly packed array (row stride = width).
     * Supports the YUV formats VisionCamera uses by default (Y plane) and BGRA
     * (luminance computed per pixel). The pixel buffer must be locked.
     */
    private func copyLumaRegion(_ pixelBuffer: CVPixelBuffer, left: Int, top: Int, width: Int, height: Int) -> [UInt8]? {
        var out = [UInt8](repeating: 0, count: width * height)
        let format = CVPixelBufferGetPixelFormatType(pixelBuffer)

        switch format {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            guard let base = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) else { return nil }
            let rowStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
            let bytes = base.assumingMemoryBound(to: UInt8.self)
            out.withUnsafeMutableBufferPointer { o in
                for row in 0..<height {
                    memcpy(o.baseAddress! + row * width, bytes + (top + row) * rowStride + left, width)
                }
            }

        case kCVPixelFormatType_32BGRA:
            guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
            let rowStride = CVPixelBufferGetBytesPerRow(pixelBuffer)
            let bytes = base.assumingMemoryBound(to: UInt8.self)
            out.withUnsafeMutableBufferPointer { o in
                for row in 0..<height {
                    let srcRow = (top + row) * rowStride + left * 4
                    let dstRow = row * width
                    for col in 0..<width {
                        let p = srcRow + col * 4
                        // BT.601 luma: 0.299 R + 0.587 G + 0.114 B, in fixed point.
                        let luma = (29 * Int(bytes[p]) + 150 * Int(bytes[p + 1]) + 77 * Int(bytes[p + 2])) >> 8
                        o[dstRow + col] = UInt8(luma)
                    }
                }
            }

        default:
            print("RNVisionCameraOCR: unsupported pixel format \(format)")
            return nil
        }
        return out
    }

    private func grayscaleImage(_ pixels: [UInt8], width: Int, height: Int) -> UIImage? {
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let cgImage = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 8,
                bytesPerRow: width,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
              ) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }

    private func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
        return hypot(b.x - a.x, b.y - a.y)
    }

    private func clamp(_ value: Int, _ lower: Int, _ upper: Int) -> Int {
        return min(max(value, lower), upper)
    }

      static func processBlocks(blocks:[TextBlock]) -> Array<Any> {
        var blocksArray : [Any] = []
        for block in blocks {
            var blockData : [String:Any] = [:]
            blockData["blockText"] = block.text
            blockData["blockCornerPoints"] = processCornerPoints(block.cornerPoints)
            blockData["blockFrame"] = processFrame(block.frame)
            blockData["lines"] = processLines(lines: block.lines)
            blocksArray.append(blockData)
        }
        return blocksArray
    }

    private static func processLines(lines:[TextLine]) -> Array<Any> {
        var linesArray : [Any] = []
        for line in lines {
            var lineData : [String:Any] = [:]
            lineData["lineText"] = line.text
            lineData["lineLanguages"] = processRecognizedLanguages(line.recognizedLanguages)
            lineData["lineCornerPoints"] = processCornerPoints(line.cornerPoints)
            lineData["lineFrame"] = processFrame(line.frame)
            lineData["elements"] = processElements(elements: line.elements)
            linesArray.append(lineData)
        }
        return linesArray
    }

    private static func processElements(elements:[TextElement]) -> Array<Any> {
        var elementsArray : [Any] = []

        for element in elements {
            var elementData : [String:Any] = [:]
              elementData["elementText"] = element.text
              elementData["elementCornerPoints"] = processCornerPoints(element.cornerPoints)
              elementData["elementFrame"] = processFrame(element.frame)

            elementsArray.append(elementData)
          }

        return elementsArray
    }

    private static func processRecognizedLanguages(_ languages: [TextRecognizedLanguage]) -> [String] {

            var languageArray: [String] = []

            for language in languages {
                guard let code = language.languageCode else {
                    print("No language code exists")
                    break;
                }
                if code.isEmpty{
                    languageArray.append("und")
                }else {
                    languageArray.append(code)

                }
            }

            return languageArray
        }

    private static func processCornerPoints(_ cornerPoints: [NSValue]) -> [[String: CGFloat]] {
        return cornerPoints.compactMap { $0.cgPointValue }.map { ["x": $0.x, "y": $0.y] }
    }

    // Same shape as getFrame() on Android: x/y are the center of the bounding box.
    private static func processFrame(_ frameRect: CGRect) -> [String: CGFloat] {
        return [
            "x": frameRect.midX,
            "y": frameRect.midY,
            "width": frameRect.width,
            "height": frameRect.height,
            "boundingCenterX": frameRect.midX,
            "boundingCenterY": frameRect.midY
        ]
    }
}
