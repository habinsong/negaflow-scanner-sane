import Foundation
import CoreGraphics
import ImageIO

extension SANEBackend {
    /// 한 번의 scanimage 실행이 담당하는 패스 종류.
    enum AcquisitionPass: Sendable, Equatable {
        case main       // RGB(또는 요청 모드) 본 스캔
        case infrared   // 별도 IR 패스(genesys 소스 교체 / epson2 커스텀 모드 교체)
    }

    public func startPreviewScan(
        _ options: ScanOptions,
        progress: @escaping @Sendable (ScanProgress) -> Void
    ) async throws -> ScanResult {
        guard options.resolution == .preview,
              !options.infraredEnabled,
              !options.multiExposureEnabled else {
            throw ScannerError(.unsupportedOption, "preview 옵션을 플러그인 내부에서 변환할 수 없습니다.")
        }
        return try await startFullScan(options, progress: progress)
    }

    public func startFullScan(
        _ options: ScanOptions,
        progress: @escaping @Sendable (ScanProgress) -> Void
    ) async throws -> ScanResult {
        let scanSessionID = try beginScanSession()
        defer { endScanSession(scanSessionID) }

        let outURL = options.temporaryOutputURL
            ?? Self.makeTempURL(prefix: "negaflow_scan", suffix: ".tiff")
        try Self.validateScanOutputPaths(outURL, includesInfrared: options.infraredEnabled)

        if options.multiExposureEnabled, options.resolution != .preview {
            return try await startSoftwareMultiPassScan(options, outputURL: outURL, progress: progress)
        }

        // 중요: USB 장치 주소(libusb:bus:dev)는 스캐너 리셋/재열거로 매번 바뀐다.
        // scannerID에 박힌 과거 주소로 open하면 "Invalid argument"로 실패한다.
        // 따라서 스캔 직전에 반드시 scanimage 장치 목록에서 현재 주소를 다시 얻는다.
        // 소스/모드/깊이/해상도/IR을 장치 옵션에서 한 번 해석(주소가 바뀌어도 media는 불변).
        let media = try await resolveValidatedMedia(options: options)
        progress(ScanProgress(phase: .warmingLamp, fraction: 0.02, message: "Warming lamp"))

        let t0 = Date()
        var warnings: [String] = []
        var infraredURL: URL? = nil
        var infraredFailure: String? = nil

        try await runSingleAcquisition(
            options: options,
            media: media,
            pass: .main,
            outputURL: outURL,
            brightness: nil,
            staleRetryProgress: 0.05,
            scanProgressRange: 0.08...(media.usesInfrared && media.irStrategy.needsSeparatePass ? 0.78 : 0.92),
            progress: progress
        )
        if media.usesInfrared, media.irStrategy.needsSeparatePass {
            let pass = try await acquireInfraredPass(
                options: options, media: media, mainOutputURL: outURL,
                startProgress: 0.80, progress: progress
            )
            infraredURL = pass.url
            infraredFailure = pass.failure
            warnings += pass.warnings
        }
        if case .cleanImage = media.irStrategy {
            warnings.append("IR dust removal applied inside the SANE backend (--clean-image); no separate IR channel file.")
        }

        let duration = Date().timeIntervalSince(t0)
        let result = try validatedScanResult(
            options: options,
            media: media,
            outputURL: outURL,
            infraredURL: infraredURL,
            infraredFailure: infraredFailure,
            duration: duration,
            warnings: warnings
        )
        progress(ScanProgress(phase: .complete, fraction: 1.0, message: "Scan complete"))
        return result
    }

    private func startSoftwareMultiPassScan(
        _ options: ScanOptions,
        outputURL: URL,
        progress: @escaping @Sendable (ScanProgress) -> Void
    ) async throws -> ScanResult {
        let t0 = Date()
        let exposurePlan = Self.hardwareExposurePlan()
        let passCount = exposurePlan.count
        let labels = (0..<passCount).map { "sample\($0 + 1)" }
        let urls = labels.map { Self.makeTempURL(prefix: "negaflow_multipass_\($0)", suffix: ".tiff") }
        defer {
            if !Self.shouldKeepMultiPassArtifacts {
                for url in urls {
                    Self.removeScanFile(at: url)
                }
            }
        }

        let media = try await resolveValidatedMedia(options: options)
        progress(ScanProgress(phase: .warmingLamp, fraction: 0.02, message: "Warming lamp"))
        for index in 0..<passCount {
            let base = 0.08 + Double(index) * (0.70 / Double(passCount))
            var passOptions = options
            passOptions.hardwareExposureTime = exposurePlan[index]
            progress(ScanProgress(
                phase: .scanningRGB,
                fraction: base,
                message: "Exposure bracket \(index + 1)/\(passCount) @ \(exposurePlan[index])"
            ))
            try await runSingleAcquisition(
                options: passOptions,
                media: media,
                pass: .main,
                outputURL: urls[index],
                brightness: nil,
                staleRetryProgress: base,
                scanProgressRange: base...(base + 0.70 / Double(passCount)),
                progress: progress
            )
        }

        progress(ScanProgress(phase: .processingNegative, fraction: 0.82, message: "Merging exposure brackets"))
        do {
            try Self.mergeHardwareExposureScans(
                sampleURLs: urls,
                exposureTimes: exposurePlan,
                outputURL: outputURL
            )
        } catch {
            // 저장하다 만 파일이 결과처럼 남지 않게 한다.
            Self.removeScanFile(at: outputURL)
            self.lastError = ScannerError(.ioFailure, "multi-sample merge failed: \(error.localizedDescription)")
            throw lastError!
        }

        var warnings = [
            "Hardware scan-exposure-time bracket \(Self.hardwareExposureTimes) used with \(Self.hardwareExposureSamplesPerStop) sample(s) per exposure; same-exposure samples reduce random/color noise before clipped/low-signal regions are filled from alternate exposures."
        ]
        if Self.shouldKeepMultiPassArtifacts {
            warnings.append("Multi-pass intermediate TIFFs kept: \(urls.map(\.path).joined(separator: ", "))")
        }

        // IR: 별도 패스 전략(genesys 소스/epson2 모드)만 다중노출과 조합 가능.
        var infraredURL: URL? = nil
        var infraredFailure: String? = nil
        if media.usesInfrared {
            if media.irStrategy.needsSeparatePass {
                // 병합 진행률(0.82)보다 뒤로 가지 않게 그 자리에서 시작한다.
                let pass = try await acquireInfraredPass(
                    options: options, media: media, mainOutputURL: outputURL,
                    startProgress: 0.82, progress: progress
                )
                infraredURL = pass.url
                infraredFailure = pass.failure
                warnings += pass.warnings
            } else {
                warnings.append("Infrared skipped: this device's IR method cannot be combined with multi-exposure passes.")
            }
        }

        let duration = Date().timeIntervalSince(t0)
        let result = try validatedScanResult(
            options: options,
            media: media,
            outputURL: outputURL,
            infraredURL: infraredURL,
            infraredFailure: infraredFailure,
            duration: duration,
            warnings: warnings
        )
        progress(ScanProgress(phase: .complete, fraction: 1.0, message: "Multi-Exposure scan complete"))
        return result
    }

    // MARK: protocol v2 exact-option / artifact contract

    struct ScannedTIFFMetadata: Sendable, Equatable {
        var width: Int
        var height: Int
        var bitDepth: BitDepth
        var colorMode: ColorMode
    }

    private func resolveValidatedMedia(options: ScanOptions) async throws -> MediaSelection {
        do {
            let media = try await resolveMedia(options: options)
            try Self.validateExactOptions(options, media: media)
            return media
        } catch let error as ScannerError {
            lastError = error
            throw error
        } catch {
            let scannerError = ScannerError(.ioFailure, error.localizedDescription)
            lastError = scannerError
            throw scannerError
        }
    }

    static func validateExactOptions(_ options: ScanOptions, media: MediaSelection) throws {
        if options.resolution == .preview {
            guard media.hasPreviewOption else {
                throw ScannerError(.unsupportedOption, "scanimage -A에 --preview가 없습니다.")
            }
        } else {
            guard media.resolvedDPI == options.resolution.dpi else {
                throw ScannerError(
                    .unsupportedOption,
                    "요청 resolution \(options.resolution.dpi)dpi를 정확히 적용할 수 없습니다."
                )
            }
        }

        switch options.focus {
        case .auto:
            guard media.hasAutofocusOption else {
                throw ScannerError(.unsupportedOption, "이 스캐너는 --autofocus를 제공하지 않습니다.")
            }
        case .manual(let position):
            guard let focusRange = media.focusRange else {
                throw ScannerError(.unsupportedOption, "이 스캐너는 --focus를 제공하지 않습니다.")
            }
            guard focusRange.containsExactly(Double(position)) else {
                throw ScannerError(
                    .unsupportedOption,
                    "요청 focus \(position)을 정확히 적용할 수 없습니다."
                )
            }
        case .none:
            break
        }

        // 고정 심도 기기는 --depth를 보낼 수 없으므로 요청 심도가 그 값과 같을 때만 통과한다.
        // 실제 결과가 이 심도인지는 획득 뒤 TIFF 검증이 다시 확인한다.
        if let fixedDepth = media.fixedDepth {
            guard fixedDepth == options.bitDepth else {
                throw ScannerError(
                    .unsupportedOption,
                    "이 스캐너는 \(fixedDepth.rawValue)-bit 고정이라 "
                        + "\(options.bitDepth.rawValue)-bit 요청을 적용할 수 없습니다."
                )
            }
        } else {
            guard media.hasDepthOption, let depth = media.depthArgument else {
                throw ScannerError(.unsupportedOption, "요청 bitDepth를 정확히 적용할 --depth가 없습니다.")
            }
            switch options.bitDepth {
            case .eight where depth != 8:
                throw ScannerError(.unsupportedOption, "8-bit 요청을 정확히 적용할 수 없습니다.")
            case .sixteen where depth <= 8:
                throw ScannerError(.unsupportedOption, "16-bit 요청을 정확히 적용할 수 없습니다.")
            default:
                break
            }
        }

        if media.hasModeOption, let mode = media.mode {
            let normalizedMode = mode.lowercased()
            switch options.colorMode {
            case .color where !normalizedMode.contains("color"):
                throw ScannerError(.unsupportedOption, "color 요청을 정확히 적용할 수 없습니다.")
            case .gray where !(normalizedMode.contains("gray") || normalizedMode.contains("grey")):
                throw ScannerError(.unsupportedOption, "gray 요청을 정확히 적용할 수 없습니다.")
            case .lineart, .infrared:
                throw ScannerError(.unsupportedOption, "lineart/infrared primary mode는 protocol v2에서 지원하지 않습니다.")
            default:
                break
            }
        } else {
            guard media.dedicatedFilmDevice, options.colorMode == .color else {
                throw ScannerError(.unsupportedOption, "요청 colorMode를 정확히 적용할 --mode가 없습니다.")
            }
        }

        if let source = media.source, !isTransparencySource(source) {
            throw ScannerError(.unsupportedOption, "투과 필름 source를 정확히 선택할 수 없습니다.")
        }
        if media.hasFilmTypeOption, media.filmType == nil {
            throw ScannerError(.unsupportedOption, "요청 filmType polarity를 정확히 적용할 수 없습니다.")
        }

        let backend = backendName(
            of: options.scannerID.replacingOccurrences(of: "sane-", with: "")
        )
        if backend == "pieusb", !media.hasAdvanceOption {
            throw ScannerError(
                .unsupportedOption,
                "pieusb의 자동 슬라이드 이동을 끌 활성 --advance 옵션이 없습니다."
            )
        }
        if backend == "epson2" {
            if media.hasColorCorrectionOption, media.colorCorrection == nil {
                throw ScannerError(
                    .unsupportedOption,
                    "epson2의 내부 color correction을 끌 수 없습니다."
                )
            }
            if media.hasGammaCorrectionOption, media.gammaCorrection == nil {
                throw ScannerError(
                    .unsupportedOption,
                    "epson2의 선형 gamma 설정을 정확히 적용할 수 없습니다."
                )
            }
        }

        if media.usesCornerPixelGeometry {
            guard media.originXPixels != nil,
                  media.originYPixels != nil,
                  media.rightPixels != nil,
                  media.bottomPixels != nil else {
                throw ScannerError(.unsupportedOption, "요청 scanArea를 pel 모서리 좌표로 적용할 수 없습니다.")
            }
        } else if media.widthPixels != nil, media.heightPixels != nil {
            if media.originXPixels == nil || media.originYPixels == nil {
                guard options.scanArea.originXMM == 0, options.scanArea.originYMM == 0 else {
                    throw ScannerError(.unsupportedOption, "요청 scanArea 원점을 pel 단위로 적용할 수 없습니다.")
                }
            }
        } else if options.resolution == .preview, media.dedicatedFilmDevice {
            guard options.scanArea.originXMM == 0, options.scanArea.originYMM == 0 else {
                throw ScannerError(.unsupportedOption, "preview scanArea 원점을 적용할 수 없습니다.")
            }
        } else {
            // 높이는 백엔드 절삭을 무해화하려고 1mm 미만으로 정렬될 수 있다(epson2AlignedHeightMM).
            // 계약은 요청값이 아니라 실제로 보낼 값을 기준으로 확인한다.
            let appliedHeightMM = options.scanArea.heightMM + media.heightAlignmentMM
            guard let widthRange = media.scanWidthRange,
                  let heightRange = media.scanHeightRange,
                  widthRange.containsExactly(options.scanArea.widthMM),
                  heightRange.containsExactly(appliedHeightMM),
                  abs(media.heightAlignmentMM) < 1 + 1e-9,
                  media.widthMM == options.scanArea.widthMM,
                  media.heightMM == appliedHeightMM else {
                throw ScannerError(.unsupportedOption, "요청 scanArea를 mm 또는 pel 단위로 정확히 적용할 수 없습니다.")
            }
            if let leftRange = media.scanLeftRange, let topRange = media.scanTopRange {
                guard leftRange.containsExactly(options.scanArea.originXMM),
                      topRange.containsExactly(options.scanArea.originYMM),
                      media.originXMM == options.scanArea.originXMM,
                      media.originYMM == options.scanArea.originYMM else {
                    throw ScannerError(.unsupportedOption, "요청 scanArea 원점을 mm 단위로 정확히 적용할 수 없습니다.")
                }
            } else if options.scanArea.originXMM != 0 || options.scanArea.originYMM != 0 {
                throw ScannerError(.unsupportedOption, "요청 scanArea 원점을 적용할 -l/-t 옵션이 없습니다.")
            }
            if let surfaceRight = media.scanSurfaceRightMM,
               options.scanArea.originXMM + options.scanArea.widthMM > surfaceRight + 1e-9 {
                throw ScannerError(
                    .unsupportedOption,
                    "요청 scanArea의 원점+폭이 스캔 가능한 오른쪽 경계를 넘습니다."
                )
            }
            if let surfaceBottom = media.scanSurfaceBottomMM,
               options.scanArea.originYMM + appliedHeightMM > surfaceBottom + 1e-9 {
                throw ScannerError(
                    .unsupportedOption,
                    "요청 scanArea의 원점+높이가 스캔 가능한 아래쪽 경계를 넘습니다."
                )
            }
        }

        try Self.validateOutputSize(options)

        try validateAdjustment(
            options.brightnessAdjustment,
            range: media.brightnessRange,
            name: "brightness"
        )
        try validateAdjustment(
            options.contrastAdjustment,
            range: media.contrastRange,
            name: "contrast"
        )
        if let exposure = options.hardwareExposureTime {
            guard media.hasScanExposureOption,
                  media.hardwareExposureRange?.containsExactly(Double(exposure)) == true else {
                throw ScannerError(
                    .unsupportedOption,
                    "요청 hardwareExposureTime을 정확히 적용할 수 없습니다."
                )
            }
        }

        if options.multiExposureEnabled {
            guard options.colorMode == .color, options.bitDepth == .sixteen else {
                throw ScannerError(.unsupportedOption, "Multi-Exposure는 16-bit color 출력만 지원합니다.")
            }
            guard media.hasScanExposureOption,
                  let range = media.hardwareExposureRange,
                  hardwareExposureTimes.allSatisfy({ range.containsExactly(Double($0)) }) else {
                throw ScannerError(.unsupportedOption, "Multi-Exposure 노출 계획을 장치가 정확히 지원하지 않습니다.")
            }
            if options.infraredEnabled, !media.irStrategy.needsSeparatePass {
                throw ScannerError(
                    .unsupportedOption,
                    "이 장치의 IR 방식은 Multi-Exposure와 정확히 결합할 수 없습니다."
                )
            }
        }

        if options.infraredEnabled {
            switch media.irStrategy {
            case .separateSource, .separateMode:
                break
            case .none, .cleanImage:
                throw ScannerError(.unsupportedOption, "별도 IR 채널을 정확히 획득할 수 없습니다.")
            }
        }
    }

    private static func validateAdjustment(
        _ value: Double?,
        range: ScannerOptionRange?,
        name: String
    ) throws {
        guard let value else { return }
        if value == 0, range == nil {
            return
        }
        guard range?.containsExactly(value) == true else {
            throw ScannerError(.unsupportedOption, "요청 \(name) 값을 정확히 적용할 수 없습니다.")
        }
    }

    /// `scanimage` 의 TIFF 는 길이를 32비트로 적는다. 화소가 4GiB 를 넘으면 파일 길이가 잘리고,
    /// ImageIO 는 오류 없이 틀린 화소를 돌려준다(2026-12-23 실측). 긴 스캔 전에 거절한다.
    static func validateOutputSize(_ options: ScanOptions) throws {
        let pixelsPerMM = Double(options.resolution.dpi) / 25.4
        let bytes = (options.scanArea.widthMM * pixelsPerMM).rounded(.down)
            * (options.scanArea.heightMM * pixelsPerMM).rounded(.down)
            * (options.colorMode == .color ? 3 : 1)
            * (options.bitDepth == .sixteen ? 2 : 1)
        guard bytes <= Double(UInt32.max) - 1_048_576 else {
            throw ScannerError(
                .unsupportedOption,
                "요청한 스캔은 4GB를 넘어 TIFF로 저장할 수 없습니다. 해상도나 스캔 영역을 줄여 주세요."
            )
        }
    }

    static func validatedScannedTIFF(
        at url: URL,
        expectedBitDepth: BitDepth,
        expectedColorMode: ColorMode
    ) throws -> ScannedTIFFMetadata {
        let values: URLResourceValues
        do {
            values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        } catch {
            throw ScannerError(.ioFailure, "scanimage 출력 파일을 읽을 수 없습니다.")
        }
        guard values.isRegularFile == true,
              values.isSymbolicLink != true,
              (values.fileSize ?? 0) > 0 else {
            throw ScannerError(.ioFailure, "scanimage 출력이 비어 있거나 regular file이 아닙니다.")
        }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              CGImageSourceGetCount(source) == 1,
              CGImageSourceGetType(source) as String? == "public.tiff" else {
            throw ScannerError(.ioFailure, "scanimage 출력 형식이 단일 TIFF가 아닙니다.")
        }
        let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let image = CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary),
              image.width > 0,
              image.height > 0,
              let actualBitDepth = BitDepth(rawValue: image.bitsPerComponent) else {
            throw ScannerError(.ioFailure, "scanimage TIFF를 실제 이미지로 decode할 수 없습니다.")
        }
        let actualColorMode: ColorMode
        switch image.colorSpace?.model {
        case .rgb:
            actualColorMode = .color
        case .monochrome:
            actualColorMode = .gray
        default:
            throw ScannerError(.ioFailure, "scanimage TIFF color model이 RGB/Gray가 아닙니다.")
        }
        guard actualBitDepth == expectedBitDepth else {
            throw ScannerError(
                .ioFailure,
                "scanimage TIFF bitDepth 불일치: requested \(expectedBitDepth.rawValue), actual \(actualBitDepth.rawValue)"
            )
        }
        guard actualColorMode == expectedColorMode else {
            throw ScannerError(
                .ioFailure,
                "scanimage TIFF colorMode 불일치: requested \(expectedColorMode.rawValue), actual \(actualColorMode.rawValue)"
            )
        }
        return ScannedTIFFMetadata(
            width: image.width,
            height: image.height,
            bitDepth: actualBitDepth,
            colorMode: actualColorMode
        )
    }

    private func validatedScanResult(
        options: ScanOptions,
        media: MediaSelection,
        outputURL: URL,
        infraredURL: URL?,
        infraredFailure: String?,
        duration: TimeInterval,
        warnings: [String]
    ) throws -> ScanResult {
        var infraredURL = infraredURL
        var infraredFailure = infraredFailure
        var warnings = warnings
        do {
            let metadata = try Self.validatedScannedTIFF(
                at: outputURL,
                expectedBitDepth: options.bitDepth,
                expectedColorMode: options.colorMode
            )
            if options.infraredEnabled {
                if let url = infraredURL {
                    do {
                        let infrared = try Self.validatedScannedTIFF(
                            at: url,
                            expectedBitDepth: options.bitDepth,
                            expectedColorMode: .gray
                        )
                        guard infrared.width == metadata.width,
                              infrared.height == metadata.height else {
                            throw ScannerError(.ioFailure, "RGB/IR TIFF 픽셀 크기가 일치하지 않습니다.")
                        }
                    } catch let error as ScannerError where acceptsInfraredFailure {
                        Self.removeScanFile(at: url)
                        infraredURL = nil
                        infraredFailure = "Infrared result rejected: \(error.localizedDescription)"
                        warnings.append(infraredFailure!)
                    }
                } else if !acceptsInfraredFailure || infraredFailure == nil {
                    throw ScannerError(.ioFailure, "요청한 별도 IR 채널 결과가 없습니다.")
                }
            } else if infraredURL != nil {
                throw ScannerError(.ioFailure, "요청하지 않은 IR 채널 결과가 생성됐습니다.")
            }
            return ScanResult(
                rawFileURL: outputURL,
                width: metadata.width,
                height: metadata.height,
                resolution: options.resolution,
                bitDepth: metadata.bitDepth,
                colorSpace: metadata.colorMode == .color ? "RGB" : "Gray",
                hasInfraredChannel: infraredURL != nil,
                infraredFileURL: infraredURL,
                scanDuration: duration,
                backendUsed: .sane,
                warnings: warnings,
                appliedScanArea: ScanArea(
                    originXMM: media.originXMM ?? options.scanArea.originXMM,
                    originYMM: media.originYMM ?? options.scanArea.originYMM,
                    widthMM: media.widthMM ?? options.scanArea.widthMM,
                    heightMM: media.heightMM ?? options.scanArea.heightMM
                ),
                infraredFailure: options.infraredEnabled && infraredURL == nil ? infraredFailure : nil
            )
        } catch let error as ScannerError {
            Self.removeScanFile(at: outputURL)
            if let infraredURL { Self.removeScanFile(at: infraredURL) }
            lastError = error
            throw error
        }
    }

    private static var shouldKeepMultiPassArtifacts: Bool {
        let value = ProcessInfo.processInfo.environment["NEGAFLOW_KEEP_MULTIPASS"] ?? ""
        return value == "1" || value.lowercased() == "true"
    }

    // MARK: 단일 획득 (재시도 포함)

    func runSingleAcquisition(
        options: ScanOptions,
        media: MediaSelection,
        pass: AcquisitionPass,
        outputURL: URL,
        brightness: Int?,
        resolutionOverride: Int? = nil,
        staleRetryProgress: Double,
        scanProgressRange: ClosedRange<Double>,
        progress: @escaping @Sendable (ScanProgress) -> Void
    ) async throws {
        let backend = Self.backendName(
            of: options.scannerID.replacingOccurrences(of: "sane-", with: "")
        )
        // pieusb는 full scan 자체가 다음 슬라이드 이동을 수반할 수 있다. 같은 요청을
        // 자동 재시도하면 다른 프레임을 덮어쓸 수 있으므로 한 번만 실행한다.
        let attemptCount = backend == "pieusb" ? 1 : 2
        var lastStderr = ""
        for attempt in 0..<attemptCount {
            if attempt > 0 {
                invalidateAddressCache()
            }
            do {
                let devname = try await resolveDeviceAddress(
                    for: options,
                    media: media,
                    forceRefresh: attempt > 0
                )
                let args = makeScanimageArgs(
                    devname: devname,
                    options: options,
                    media: media,
                    pass: pass,
                    brightness: brightness,
                    resolutionOverride: resolutionOverride
                )
                let acquisition = try await runScanimageTo(
                    args: args,
                    outputURL: outputURL,
                    phase: pass == .infrared ? .scanningIR : .scanningRGB,
                    progressRange: scanProgressRange,
                    progress: progress
                )
                let stderr = takeStderr()
                if isScanCancellationRequested() {
                    throw ScannerError(.cancelled, "스캔이 취소되었습니다.")
                }
                if acquisition.exitCode == 0 {
                    if Self.containsInexactOptionWarning(stderr) {
                        throw ScannerError(
                            .unsupportedOption,
                            "SANE가 요청 옵션을 다른 값으로 반올림했습니다: \(stderr)"
                        )
                    }
                    return
                }
                lastStderr = stderr
                if attempt == 0, attemptCount > 1,
                   !acquisition.madeProgress,
                   Self.isStaleDeviceError(lastStderr) {
                    progress(ScanProgress(
                        phase: .warmingLamp,
                        fraction: staleRetryProgress,
                        message: "Re-detecting scanner"
                    ))
                    continue
                }
                let detail = lastStderr.isEmpty
                    ? "scanimage exit \(acquisition.exitCode)"
                    : "scanimage exit \(acquisition.exitCode): \(lastStderr)"
                self.lastError = ScannerError(.ioFailure, detail)
                throw lastError!
            } catch let err as ScannerError {
                if attempt == 0, backend == "genesys",
                   err.code == .timeout,
                   err.message.contains("첫 이미지 데이터"),
                   !isScanCancellationRequested() {
                    Self.removeScanFile(at: outputURL)
                    invalidateAddressCache()
                    progress(ScanProgress(
                        phase: .warmingLamp,
                        fraction: staleRetryProgress,
                        message: "Re-detecting scanner"
                    ))
                    continue
                }
                Self.removeScanFile(at: outputURL)
                self.lastError = err
                throw err
            } catch {
                Self.removeScanFile(at: outputURL)
                self.lastError = ScannerError(.ioFailure, error.localizedDescription)
                throw error
            }
        }
        let detail = lastStderr.isEmpty ? "scanimage 재시도 실패" : "scanimage 재시도 실패: \(lastStderr)"
        self.lastError = ScannerError(.ioFailure, detail)
        throw lastError!
    }

    // MARK: 별도 IR 패스 (genesys IR 소스 / epson2 커스텀 Infrared 모드)

    private struct InfraredPass {
        var url: URL?
        var warnings: [String]
        /// 얻지 못한 사유. `url`이 nil일 때만 있다.
        var failure: String?

        static func failed(_ reason: String) -> InfraredPass {
            InfraredPass(url: nil, warnings: [reason], failure: reason)
        }
    }

    /// RGB 본 스캔 후 같은 지오메트리/해상도로 IR 채널을 한 번 더 읽는다.
    /// IR 실패는 여기서 던지지 않고 사유로 돌려준다. 컬러 결과를 남길지는 호스트가 그런 결과를
    /// 받는지에 달렸다(`validatedScanResult`). 취소는 실패가 아니므로 던지고 컬러도 지운다.
    private func acquireInfraredPass(
        options: ScanOptions,
        media: MediaSelection,
        mainOutputURL: URL,
        startProgress: Double,
        progress: @escaping @Sendable (ScanProgress) -> Void
    ) async throws -> InfraredPass {
        let irURL = Self.infraredURL(for: mainOutputURL)
        progress(ScanProgress(phase: .scanningIR, fraction: startProgress, message: "Scanning infrared"))
        // 장치의 IR 모드가 본 스캔 해상도를 받지 않으면 가까운 해상도로 읽고 아래에서 늘린다.
        let infraredDPI = await infraredResolutionOverride(options: options, media: media)
        do {
            try await runSingleAcquisition(
                options: options,
                media: media,
                pass: .infrared,
                outputURL: irURL,
                brightness: nil,
                resolutionOverride: infraredDPI,
                staleRetryProgress: startProgress,
                scanProgressRange: startProgress...0.96,
                progress: progress
            )
        } catch {
            Self.removeScanFile(at: irURL)
            if isScanCancellationRequested() || (error as? ScannerError)?.code == .cancelled {
                Self.removeScanFile(at: mainOutputURL)
                throw ScannerError(.cancelled, "스캔이 취소되었습니다.")
            }
            return .failed("Infrared pass failed: \(error.localizedDescription)")
        }
        let (w, h) = Self.imageSize(at: irURL)
        guard w > 0, h > 0 else {
            Self.removeScanFile(at: irURL)
            return .failed("Infrared pass produced an unreadable image; IR channel dropped.")
        }
        var warnings: [String] = []
        // V500 Photo 의 IR 은 800/1600/3200(x2400) dpi 로만 읽혀 본 스캔과 픽셀 격자가 다를 수 있고,
        // 같은 격자에서도 컬러 패스와 어긋난다(§needsInfraredRegrid). 그 기종만 여기서 맞춘다.
        // V700~V850 을 비롯한 다른 장치는 IR 파일에 손대지 않고, 격자가 다르면 지금처럼 아래
        // 검증에서 실패한다.
        let (mainWidth, mainHeight) = Self.imageSize(at: mainOutputURL)
        if Self.needsInfraredRegrid(media), mainWidth > 0, mainHeight > 0 {
            // IR 패스는 컬러 패스와 스캔마다 다른 양만큼 어긋난다. 먼지로 이동량을 재서 맞춘다.
            let registration = try? Self.estimateInfraredRegistration(colorURL: mainOutputURL, infraredURL: irURL)
            let resized = (w, h) != (mainWidth, mainHeight)
            do {
                if resized || registration != nil {
                    try Self.resampleGray16TIFF(
                        at: irURL, width: mainWidth, height: mainHeight, registration: registration
                    )
                }
                if resized {
                    warnings.append(
                        "Infrared scanned at \(w)x\(h) pixels and resampled to \(mainWidth)x\(mainHeight) pixels to match the color scan."
                    )
                }
                if let registration {
                    let middle = registration.shift(atRow: Double(mainHeight) / 2)
                    warnings.append(String(
                        format: "Infrared registered to the color scan (shift at the middle row: %.0f rows, %.0f columns).",
                        middle.dy, middle.dx
                    ))
                } else {
                    warnings.append("Infrared could not be registered to the color scan (too little dust); it is used unshifted.")
                }
            } catch {
                Self.removeScanFile(at: irURL)
                return .failed("Infrared pass could not be resampled: \(error.localizedDescription)")
            }
        }
        return InfraredPass(url: irURL, warnings: warnings, failure: nil)
    }

    static func infraredURL(for outputURL: URL) -> URL {
        let base = outputURL.deletingPathExtension()
        let ext = outputURL.pathExtension.isEmpty ? "tiff" : outputURL.pathExtension
        return base.appendingPathExtension("ir").appendingPathExtension(ext)
    }

    /// "open of device ... failed: Invalid argument" 등 USB 주소가 만료됐을 때
    /// 나타나는 전형적 오류인지 판별. 이 경우 주소를 다시 얻어 재시도하면 보통 성공한다.
    static func isStaleDeviceError(_ stderr: String) -> Bool {
        let s = stderr.lowercased()
        return s.contains("invalid argument")
            || s.contains("open of device")
            || s.contains("failed to open")
            || s.contains("device busy")
            || s.contains("no such device")
            || s.contains("i/o error")
            || s.contains("device i/o")
    }

    /// 비활성 옵션에 값을 준 scanimage 의 오류인지 판별한다(`attempted to set inactive option`).
    static func isInactiveOptionError(_ stderr: String) -> Bool {
        stderr.lowercased().contains("attempted to set inactive option")
    }

    /// scanimage 는 요청값을 장치 표현으로 옮길 때 `rounded value of <opt> from <a> to <b>` 를
    /// stderr 에 남긴다. 그런데 SANE 은 값을 고정소수점(1/65536)으로 들고 있어 mm 요청은 대개
    /// 정확히 표현되지 않고, 그래서 **표시상 같은 값**에도 이 경고가 붙는다 — GT-X900 의
    /// 투과 영역 요청이 `from 149.86 to 149.86` 으로 경고를 내면서 스캔이 통째로 거절됐다.
    /// 요청이 실제로 다른 값으로 바뀐 경우에만 실패로 본다. 형식을 읽지 못하면 보수적으로
    /// 경고로 취급한다.
    static func containsInexactOptionWarning(_ stderr: String) -> Bool {
        for line in stderr.split(whereSeparator: \.isNewline) {
            let lower = line.lowercased()
            guard lower.contains("rounded value of") else { continue }
            guard let fromRange = lower.range(of: " from "),
                  let toRange = lower.range(
                      of: " to ",
                      range: fromRange.upperBound..<lower.endIndex
                  ) else {
                return true
            }
            let requested = lower[fromRange.upperBound..<toRange.lowerBound]
                .trimmingCharacters(in: .whitespaces)
            let applied = lower[toRange.upperBound...]
                .trimmingCharacters(in: .whitespaces)
            if requested != applied { return true }
        }
        return false
    }

    func resolveDeviceAddress(
        for options: ScanOptions,
        media: MediaSelection,
        forceRefresh: Bool
    ) async throws -> String {
        let raw = options.scannerID.replacingOccurrences(of: "sane-", with: "")
        let backend = Self.backendName(of: raw)
        if !forceRefresh {
            // 이 스캔 세션에서 이미 열어본 적이 있는 선택자를 최우선으로 재사용한다.
            // capability 토큰에 적힌 주소는 그 토큰을 만들 때의 open으로 이미 만료됐을 수
            // 있으므로(§currentDeviceAddress), 검증된 선택자가 있으면 그쪽이 항상 낫다.
            // 이게 없으면 다중 노출·IR처럼 패스가 여러 번인 스캔에서 패스마다 죽은 주소로
            // 한 번씩 헛되이 acquisition을 걸고 목록 조회를 반복한다.
            if let live = liveCachedSelector(
                targetDevice: raw,
                targetBackend: backend,
                expectedIdentity: media.expectedDeviceIdentity
            ) {
                return live
            }
            if let acquisitionDevice = media.acquisitionDevice,
               !Self.isVolatileUSBSelector(acquisitionDevice) {
                return acquisitionDevice
            }
        }
        return try await currentDeviceAddressWithRetry(
            targetDevice: raw,
            targetBackend: backend,
            expectedIdentity: media.expectedDeviceIdentity,
            allowSingleBackendSelector: true
        )
    }

    static func isVolatileUSBSelector(_ value: String) -> Bool {
        value.contains(":libusb:")
    }

    private func currentDeviceAddressWithRetry(
        targetDevice: String?,
        targetBackend: String?,
        expectedIdentity: DeviceIdentity?,
        allowSingleBackendSelector: Bool
    ) async throws -> String {
        var lastError: Error?
        // 목록 조회를 반복해도 고칠 수 없는 실패(모호한 다중 장치, 모델 불일치)는 즉시
        // 포기한다. 예전에는 이런 오류에도 5번을 재시도해 스캐너에 목록 조회 폭풍을 쏟아부었다.
        for attempt in 0..<3 {
            do {
                return try await currentDeviceAddress(
                    targetDevice: targetDevice,
                    targetBackend: targetBackend,
                    expectedIdentity: expectedIdentity,
                    allowSingleBackendSelector: allowSingleBackendSelector,
                    ownedByScanSession: true
                )
            } catch let error as ScannerError where !Self.isRetryableAddressError(error) {
                throw error
            } catch {
                lastError = error
                if attempt < 2 {
                    try? await Task.sleep(nanoseconds: 800_000_000)
                }
            }
        }
        throw lastError ?? ScannerError(.notConnected, "scanimage 장치 목록에서 장치를 찾지 못함")
    }

    /// 장치 목록을 다시 읽어서 해결될 여지가 있는 오류인지.
    static func isRetryableAddressError(_ error: ScannerError) -> Bool {
        switch error.code {
        case .cancelled, .timeout, .unsupportedOption, .driverConflict:
            return false
        case .busy, .ioFailure:
            return true
        case .notConnected, .unknown:
            // 장치가 아직 목록에 안 뜬 경우만 재시도 가치가 있다. 여러 대가 잡혀 모호하거나
            // 다른 모델이 붙어 있는 상황은 재시도해도 같은 답이 나온다.
            let message = error.message
            return !message.contains("여러 대라")
                && !message.contains("일치하지 않습니다")
        }
    }

    // MARK: scanimage 인자 생성

    /// 장치가 실제 노출하는 옵션(MediaSelection)만으로 인자를 만든다.
    /// 없는 옵션에 플래그를 넘기면 scanimage 가 즉시 실패하므로(coolscan3 의 --mode 등),
    /// nil 필드는 전부 생략한다. IR 패스는 소스/모드만 교체하고 지오메트리/해상도/깊이를
    /// 본 스캔과 동일하게 유지한다(먼지 맵 정렬을 위해 픽셀 격자가 같아야 함).
    func makeScanimageArgs(
        devname: String,
        options: ScanOptions,
        media: MediaSelection,
        pass: AcquisitionPass = .main,
        brightness: Int? = nil,
        resolutionOverride: Int? = nil
    ) -> [String] {
        var args: [String] = ["-d", devname, "-p"]

        var mode = media.mode
        var source = media.source
        if pass == .infrared {
            switch media.irStrategy {
            case .separateSource(let irSource):
                source = irSource
                mode = media.irPassMode ?? media.mode
            case .separateMode(let irMode):
                mode = irMode
            case .none, .cleanImage:
                break
            }
        }
        if let source { args += ["--source", source] }
        if let mode { args += ["--mode", mode] }

        let backend = Self.backendName(
            of: options.scannerID.replacingOccurrences(of: "sane-", with: "")
        )

        // 감마 테이블과 초점은 **두 패스 모두** 같아야 한다. IR 채널은 그림이 아니라 측정값이다.
        //
        // 감마: GT-X900 실측에서 IR 패스를 장치 기본 감마로 찍으면 신호가 전부 흰쪽 끝에
        // 몰린다 — 프레임의 2~3.4%가 65535 에 그대로 잘리고 21~55%가 65000 위에 뭉친다.
        // 결함 신호는 필름 베이스 바로 아래에 있는데 그 구간이 압축·절단되는 것이다.
        // 같은 자리를 선형 테이블로 찍으면 필름 베이스가 0.81 에 앉고 잘림이 없다.
        //
        // 초점: 두 패스의 초점면이 다르면 배율이 달라져 결함 지도가 결함에서 몇 px 옆에
        // 놓인다. 그러면 복원이 멀쩡한 필름을 덮고 결함은 남는다.
        if backend == "epson2", media.hasGammaCorrectionOption,
           let gammaCorrection = media.gammaCorrection {
            args += ["--gamma-correction", gammaCorrection]
        }
        // 초점은 요청이 있을 때만 보낸다. 지정하지 않으면 장치 기본값이 그대로 쓰인다.
        // autofocus와 focus를 함께 보내면 장치가 어느 쪽을 따르는지 보장할 수 없어 갈라 둔다.
        switch options.focus {
        case .auto where media.hasAutofocusOption:
            args += ["--autofocus=yes"]
        case .manual(let position) where media.focusRange != nil:
            args += ["--focus=\(position)"]
            if media.hasAutofocusOption { args += ["--autofocus=no"] }
        case .auto, .manual, .none:
            break
        }

        if pass == .main {
            if backend == "pieusb", media.hasAdvanceOption {
                args += ["--advance=no"]
            }
            if backend == "epson2",
               media.hasColorCorrectionOption, let colorCorrection = media.colorCorrection {
                args += ["--color-correction", colorCorrection]
            }
            if let filmType = media.filmType,
               let optionName = media.filmTypeOptionName {
                if optionName == "negative" {
                    args += ["--negative=\(filmType)"]
                } else {
                    args += ["--\(optionName)", filmType]
                }
            }
            if media.hasBrightnessOption {
                if let brightness {
                    args += ["--brightness=\(brightness)"]
                } else if let brightness = options.brightnessAdjustment {
                    args += ["--brightness=\(Self.saneNumber(brightness))"]
                }
            }
            if media.hasContrastOption, let contrast = options.contrastAdjustment {
                args += ["--contrast=\(Self.saneNumber(contrast))"]
            }
            if media.hasScanExposureOption, let exposureTime = options.hardwareExposureTime {
                args += ["--scan-exposure-time=\(exposureTime)"]
            }
            if case .cleanImage(let optionName) = media.irStrategy {
                args += ["--\(optionName)=yes"]
            }
            if options.resolution == .preview, media.hasPreviewOption {
                args += ["--preview=yes"]
            }
        }

        if let dpi = resolutionOverride ?? media.resolvedDPI { args += ["--resolution", "\(dpi)"] }
        if let depth = media.depthArgument { args += ["--depth", "\(depth)"] }
        if media.usesCornerPixelGeometry,
           let left = media.originXPixels,
           let top = media.originYPixels,
           let right = media.rightPixels,
           let bottom = media.bottomPixels {
            args += [
                "--tl-x", "\(left)",
                "--tl-y", "\(top)",
                "--br-x", "\(right)",
                "--br-y", "\(bottom)",
            ]
        } else if let x = media.originXMM, let y = media.originYMM {
            args += ["-l", Self.saneNumber(x), "-t", Self.saneNumber(y)]
        } else if let x = media.originXPixels, let y = media.originYPixels {
            args += ["-l", "\(x)", "-t", "\(y)"]
        }
        if let w = media.widthMM, let h = media.heightMM {
            args += ["-x", Self.saneNumber(w), "-y", Self.saneNumber(h)]
        } else if let w = media.widthPixels, let h = media.heightPixels {
            args += ["-x", "\(w)", "-y", "\(h)"]
        }
        args += ["--format=tiff"]
        return args
    }

    private static func saneNumber(_ value: Double) -> String {
        if value.rounded() == value { return String(Int(value)) }
        return String(value)
    }
}

extension SANEBackend.IRStrategy {
    /// 별도 스캔 패스가 필요한 전략인지(소스 교체/모드 교체).
    var needsSeparatePass: Bool {
        switch self {
        case .separateSource, .separateMode: return true
        case .none, .cleanImage: return false
        }
    }
}
