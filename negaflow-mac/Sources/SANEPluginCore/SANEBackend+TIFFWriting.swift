import Foundation
import CoreGraphics
import CoreImage
import ImageIO

extension SANEBackend {
    static func renderRGBAf(
        _ image: CIImage,
        width: Int,
        height: Int,
        context: CIContext,
        colorSpace linear: CGColorSpace
    ) -> [Float] {
        var buffer = [Float](repeating: 0, count: width * height * 4)
        buffer.withUnsafeMutableBytes { rawBuffer in
            context.render(
                image,
                toBitmap: rawBuffer.baseAddress!,
                rowBytes: width * 4 * MemoryLayout<Float>.size,
                bounds: CGRect(x: 0, y: 0, width: width, height: height),
                format: .RGBAf,
                colorSpace: linear
            )
        }
        return buffer
    }

    static func writeRGB16TIFF(_ pixels: [UInt16], width: Int, height: Int, to url: URL) throws {
        let bigEndianPixels = pixels.map(\.bigEndian)
        var data = Data(count: bigEndianPixels.count * MemoryLayout<UInt16>.size)
        data.withUnsafeMutableBytes { destination in
            bigEndianPixels.withUnsafeBytes { source in
                destination.copyMemory(from: source)
            }
        }
        guard let provider = CGDataProvider(data: data as CFData),
              let image = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 16,
                bitsPerPixel: 48,
                bytesPerRow: width * 3 * MemoryLayout<UInt16>.size,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
              ) else {
            throw ScannerError(.ioFailure, "multi-sample RGB16 이미지 생성 실패")
        }
        removeScanFile(at: url)
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.tiff" as CFString, 1, nil) else {
            throw ScannerError(.ioFailure, "multi-sample TIFF 출력 생성 실패")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw ScannerError(.ioFailure, "multi-sample TIFF 출력 저장 실패")
        }
    }
}
