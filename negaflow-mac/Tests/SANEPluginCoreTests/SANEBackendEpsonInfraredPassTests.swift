import Foundation
import XCTest
@testable import SANEPluginCore

/// 패치한 `epson2` 의 별도 Infrared 모드 패스.
///
/// V500 Photo 를 위해 들어온 IR 재격자화(해상도 대체, 재샘플링, 컬러 패스 정렬)가 실기로 검증된
/// V700/V750/V800/V850 의 IR 패스를 건드리지 않는지가 이 파일의 본론이다. 같은 가짜 scanimage
/// 앞에서 호출 인자와 IR 파일 바이트를 직접 본다.
final class SANEBackendEpsonInfraredPassTests: XCTestCase {

    private func device(named name: String) throws -> VirtualSANEDevice {
        try XCTUnwrap(VirtualSANEDevice.epsonInfraredFlatbeds.first { $0.name == name }, name)
    }

    private func scanWithInfrared(
        _ device: VirtualSANEDevice,
        fixture: VirtualScanimageFixture
    ) async throws -> (result: ScanResult, invocations: [String]) {
        let backend = SANEBackend(scanimagePath: fixture.executableURL.path)
        let detected = try await backend.detectScanners()
        XCTAssertEqual(detected.count, 1, device.name)
        let descriptor = try XCTUnwrap(detected.first, device.name)
        XCTAssertEqual(descriptor.model, device.model, device.name)

        let report = try await backend.getCapabilitiesReport(scannerID: descriptor.id)
        XCTAssertTrue(report.capabilities.supportsInfrared, device.name)

        let options = ScanOptions(
            scannerID: descriptor.id,
            resolution: device.fullScanResolution,
            bitDepth: .sixteen,
            colorMode: .color,
            filmType: .colorNegative,
            scanArea: ScanArea(originXMM: 10, originYMM: 20, widthMM: 36, heightMM: 24),
            infraredEnabled: true,
            outputRawTIFF: true,
            temporaryOutputURL: fixture.outputURL("scan.tiff"),
            capabilityToken: report.capabilityToken
        )
        let result = try await backend.startFullScan(options) { _ in }
        let invocations = try fixture.invocations()
            .split(separator: "\n")
            .map(String.init)
        return (result, invocations)
    }

    /// V700(GT-X900)·V800(GT-X980): IR 은 지금까지처럼 본 스캔 해상도로 한 번 읽고, 파일에 손대지 않는다.
    func testVerifiedEpsonsKeepTheirInfraredPassUntouched() async throws {
        for name in [
            "Epson Perfection V700 (IR)", "Epson Perfection V750 (IR)",
            "Epson Perfection V800 (IR)", "Epson Perfection V850 (IR)",
        ] {
            let device = try device(named: name)
            let fixture = try VirtualScanimageFixture(device: device)
            defer { fixture.cleanup() }

            let (result, log) = try await scanWithInfrared(device, fixture: fixture)
            XCTAssertTrue(result.hasInfraredChannel, name)
            let irURL = try XCTUnwrap(result.infraredFileURL, name)

            // 스캔 도중 Infrared 모드로 장치를 한 번 더 열지 않는다.
            XCTAssertFalse(
                log.contains { $0.hasPrefix("-A") && $0.contains("--mode Infrared") },
                "\(name): 검증된 기종에 Infrared 모드 옵션 조회가 끼어들었습니다. \(log)"
            )

            // IR 패스는 본 스캔과 같은 해상도로 요청한다.
            let irAcquisition = try XCTUnwrap(
                log.first { !$0.hasPrefix("-A") && $0.contains("--mode Infrared") }, name
            )
            XCTAssertTrue(
                irAcquisition.contains("--resolution \(device.fullScanResolution.dpi) "),
                "\(name): \(irAcquisition)"
            )

            // 결과 IR 파일은 장치가 낸 바이트 그대로다.
            XCTAssertEqual(
                try Data(contentsOf: irURL),
                try Data(contentsOf: fixture.root.appendingPathComponent("epson-infrared-16.tiff")),
                "\(name): IR TIFF 가 다시 쓰였습니다."
            )

            // IR 관련 경고도 새로 붙지 않는다.
            XCTAssertFalse(
                result.warnings.contains { $0.localizedCaseInsensitiveContains("infrared") },
                "\(name): \(result.warnings)"
            )
        }
    }

    /// V500 Photo(GT-X770): IR 은 그 모드가 받는 해상도로 읽고 본 스캔 격자로 되돌린다.
    func testV500ReadsInfraredAtASupportedResolutionAndRegridsIt() async throws {
        let device = try device(named: "Epson Perfection V500 Photo")
        let fixture = try VirtualScanimageFixture(device: device)
        defer { fixture.cleanup() }

        let (result, log) = try await scanWithInfrared(device, fixture: fixture)
        XCTAssertTrue(result.hasInfraredChannel)
        let irURL = try XCTUnwrap(result.infraredFileURL)

        // 6400 dpi 는 Infrared 모드에 없다. 목록을 조회해 확인하고 3200 으로 읽는다.
        XCTAssertTrue(
            log.contains { $0.hasPrefix("-A") && $0.contains("--mode Infrared") },
            "Infrared 모드 해상도 목록을 조회하지 않았습니다: \(log)"
        )
        let irAcquisition = try XCTUnwrap(
            log.first { !$0.hasPrefix("-A") && $0.contains("--mode Infrared") }
        )
        XCTAssertTrue(irAcquisition.contains("--resolution 3200 "), irAcquisition)

        // 읽은 30x20 을 본 스캔 60x40 으로 되돌렸고, 그 사실을 경고로 알린다.
        let (irWidth, irHeight) = SANEBackend.imageSize(at: irURL)
        XCTAssertEqual(irWidth, result.width)
        XCTAssertEqual(irHeight, result.height)
        XCTAssertTrue(
            result.warnings.contains { $0.contains("30x20") && $0.contains("\(result.width)x\(result.height)") },
            "\(result.warnings)"
        )
    }

    /// 재격자화 대상은 모델로 가른다. 백엔드가 같아도 검증된 기종은 들어오지 않는다.
    func testOnlyTheInterpreterDrivenEpsonIsRegridded() {
        func media(_ model: String?) -> SANEBackend.MediaSelection {
            var media = SANEBackend.MediaSelection()
            media.expectedDeviceIdentity = model.map {
                SANEBackend.DeviceIdentity(vendor: "Epson", model: $0)
            }
            return media
        }

        XCTAssertTrue(SANEBackend.needsInfraredRegrid(media("GT-X770")))
        XCTAssertTrue(SANEBackend.needsInfraredRegrid(media("Perfection V500 Photo")))
        XCTAssertFalse(SANEBackend.needsInfraredRegrid(media("GT-X900")))
        XCTAssertFalse(SANEBackend.needsInfraredRegrid(media("GT-X980")))
        XCTAssertFalse(SANEBackend.needsInfraredRegrid(media("Perfection V750 Photo")))
        XCTAssertFalse(SANEBackend.needsInfraredRegrid(media("Perfection V850 Pro")))
        XCTAssertFalse(SANEBackend.needsInfraredRegrid(media(nil)))
    }
}
