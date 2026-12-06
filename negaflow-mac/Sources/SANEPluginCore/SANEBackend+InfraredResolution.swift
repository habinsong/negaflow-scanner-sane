import CoreGraphics
import Foundation
import ImageIO

/// 적외선 패스가 본 스캔과 같은 해상도를 지원하지 않는 장치를 위한 처리.
///
/// Epson Perfection V500 Photo 는 Infrared 모드에서 800, 1600, 3200(x2400) dpi 만 받는다. 본 스캔이
/// 6400 dpi 이면 IR 패스를 같은 해상도로 요청할 수 없어 스캔 전체가 실패했다. 이 경우 IR 을
/// 장치가 받는 가장 가까운 해상도로 읽고, 본 스캔과 같은 픽셀 격자로 늘려 돌려준다. IR 채널은
/// 먼지 위치를 알려 주는 측정값이라 본 스캔보다 낮은 해상도에서 읽어도 지오메트리는 같다.
extension SANEBackend {

    /// IR 패스를 본 스캔 격자에 맞춰 다시 그려야 하는 장치인가.
    ///
    /// Epson Perfection V500 Photo(`GT-X770`) 하나다. 이 기종의 IR 패스만 Epson 인터프리터를
    /// 거쳐서, Infrared 모드의 해상도 목록이 본 스캔과 다르고(800/1600/3200) 같은 해상도에서도
    /// 컬러 패스와 몇 픽셀 어긋난다.
    ///
    /// **백엔드가 아니라 모델로 가른다.** V700/V750(`GT-X900`)과 V800/V850(`GT-X980`)의 IR 패스는
    /// 본 스캔과 같은 격자로 들어오고, 실기로 검증된 동작이다. 해상도 목록이 다른지는 Infrared
    /// 모드로 장치를 한 번 더 열어야 보이는데, 스캔 도중의 그 추가 open 이 검증된 기종의 획득을
    /// 건드린다(§canReuseSinglePassOptionsDump). 그래서 그 기종들은 조회도 재샘플링도 하지 않고
    /// 지금까지의 경로를 그대로 쓴다. 패치한 `epson2` 도 같은 모델 이름으로 IR 모드를 연다
    /// (`e2_model(s, "GT-X770")`).
    ///
    /// `scanimage -L` 은 이 기종을 `GT-X770` 으로 보고한다. 판매명으로 들어오는 경우를 위해
    /// `V500` 도 받는다. 장치 정체를 모르면(nil) 재격자화하지 않는다.
    static func needsInfraredRegrid(_ media: MediaSelection) -> Bool {
        guard let model = media.expectedDeviceIdentity?.model else { return false }
        let normalized = model.uppercased().replacingOccurrences(of: " ", with: "")
        return normalized.contains("GT-X770") || normalized.contains("V500")
    }

    /// 요청 해상도가 목록에 없을 때 IR 패스에 쓸 해상도.
    ///
    /// 요청 이하에서 가장 큰 값을 고른다. 요청보다 낮은 값이 하나도 없으면 가장 낮은 값을 쓴다.
    /// 요청 해상도가 목록에 있으면 nil(본 스캔과 같은 해상도)을 돌려준다.
    static func infraredFallbackDPI(requested: Int, available: [Int]) -> Int? {
        guard !available.isEmpty, !available.contains(requested) else { return nil }
        return available.filter { $0 < requested }.max() ?? available.min()
    }

    /// IR 패스의 해상도를 정한다. nil 이면 본 스캔과 같은 해상도를 쓴다.
    ///
    /// `needsInfraredRegrid` 인 장치에만 적용한다. 장치를 한 번 더 여는 일이 이미 검증된 기종의
    /// 다음 획득을 깰 수 있어(§canReuseSinglePassOptionsDump), 다른 장치는 지금처럼 본 스캔과
    /// 같은 해상도로 한 번만 요청한다.
    func infraredResolutionOverride(
        options: ScanOptions,
        media: MediaSelection
    ) async -> Int? {
        guard Self.needsInfraredRegrid(media),
              case .separateMode(let infraredMode) = media.irStrategy,
              let requested = media.resolvedDPI,
              let devname = try? await resolveDeviceAddress(
                for: options,
                media: media,
                forceRefresh: false
              ) else { return nil }

        var args = ["-A", "-d", devname]
        if let source = media.source { args += ["--source", source] }
        args += ["--mode", infraredMode]
        guard let dump = try? await runScanimage(args: args, ownedByScanSession: true),
              case .list(let available) = SaneOptionDump(dump).resolutionSpec else {
            return nil
        }
        return Self.infraredFallbackDPI(requested: requested, available: available)
    }

    /// 16-bit Gray TIFF 를 지정한 크기로 다시 샘플링해 같은 경로에 쓴다. `registration` 이 있으면
    /// IR 내용을 그만큼 위·왼쪽으로 옮겨 컬러 패스에 맞추고, 비는 가장자리는 흰색(먼지 없음)으로 채운다.
    static func resampleGray16TIFF(
        at url: URL, width: Int, height: Int, registration: InfraredRegistration? = nil
    ) throws {
        guard width > 0, height > 0,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              image.bitsPerComponent == 16,
              let colorSpace = image.colorSpace,
              colorSpace.model == .monochrome else {
            throw ScannerError(.ioFailure, "IR TIFF 를 16-bit Gray 로 읽을 수 없어 크기를 맞추지 못했습니다.")
        }

        let little = CGImageAlphaInfo.none.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
        let plain = CGImageAlphaInfo.none.rawValue
        guard let context = [little, plain].lazy.compactMap({ info in
            CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 16,
                bytesPerRow: 0, space: colorSpace, bitmapInfo: info
            )
        }).first else {
            throw ScannerError(.ioFailure, "IR 크기 변환용 비트맵을 만들 수 없습니다.")
        }
        context.interpolationQuality = .high
        if let registration {
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            // 이미지 좌표(아래쪽이 +y)에서 내용은 (x, y) -> (x - dx(y), y - dy(y)) 로 옮겨진다.
            // CGContext 좌표(위쪽이 +y)로 바꾸면 아래 행렬이 된다.
            let h = Double(height)
            context.concatenate(CGAffineTransform(
                a: 1, b: 0, c: registration.dxPerRow, d: 1 - registration.dyPerRow,
                tx: -(registration.dx0 + registration.dxPerRow * h),
                ty: registration.dyPerRow * h + registration.dy0
            ))
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        let temporaryURL = url.deletingLastPathComponent()
            .appendingPathComponent(".resampled-\(UUID().uuidString).tiff")
        guard let scaled = context.makeImage(),
              let destination = CGImageDestinationCreateWithURL(
                temporaryURL as CFURL, "public.tiff" as CFString, 1, nil
              ) else {
            throw ScannerError(.ioFailure, "IR 크기 변환 결과를 만들 수 없습니다.")
        }
        CGImageDestinationAddImage(destination, scaled, nil)
        guard CGImageDestinationFinalize(destination) else {
            try? FileManager.default.removeItem(at: temporaryURL)
            throw ScannerError(.ioFailure, "IR 크기 변환 결과를 쓸 수 없습니다.")
        }
        _ = try FileManager.default.replaceItemAt(url, withItemAt: temporaryURL)
    }
}
