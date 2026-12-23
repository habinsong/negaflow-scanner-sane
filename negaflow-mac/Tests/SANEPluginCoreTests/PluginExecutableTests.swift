import Darwin
import Foundation
import XCTest
@testable import SANEPluginCore

/// 빌드한 플러그인 실행 파일을 호스트처럼 띄워 명령 진입점을 확인한다.
/// `detect` 는 시스템 `dll.conf` 를 고칠 수 있어 여기서 부르지 않는다.
final class PluginExecutableTests: XCTestCase {
    private struct Running {
        let process: Process
        let input: Pipe
        let output: Pipe
        let errors: Pipe

        func finish(timeout: TimeInterval = 30, file: StaticString = #filePath, line: UInt = #line)
            -> (status: Int32, stdout: String, stderr: String) {
            let deadline = Date().addingTimeInterval(timeout)
            while process.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
            if process.isRunning {
                XCTFail("플러그인이 \(timeout)초 안에 끝나지 않았습니다.", file: file, line: line)
                kill(process.processIdentifier, SIGKILL)
            }
            process.waitUntilExit()
            return (
                process.terminationStatus,
                String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
                String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            )
        }
    }

    private func launch(_ arguments: [String], scanimage: URL? = nil) throws -> Running {
        let executable = Bundle(for: PluginExecutableTests.self).bundleURL
            .deletingLastPathComponent().appendingPathComponent("negaflow-scanner-sane")
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        if let scanimage { environment["NEGAFLOW_SCANIMAGE_PATH"] = scanimage.path }
        process.environment = environment
        let running = Running(process: process, input: Pipe(), output: Pipe(), errors: Pipe())
        process.standardInput = running.input
        process.standardOutput = running.output
        process.standardError = running.errors
        try process.run()
        return running
    }

    private func wait(for url: URL, timeout: TimeInterval = 30) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !FileManager.default.fileExists(atPath: url.path) {
            if Date() > deadline { return false }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return true
    }

    func testVersionAndArgumentErrors() throws {
        let version = try launch(["version"]).finish()
        XCTAssertEqual(version.status, 0)
        XCTAssertEqual(version.stdout, "\(pluginVersionString)\n")

        let missing = try launch(["capabilities"]).finish()
        XCTAssertEqual(missing.status, 1)
        XCTAssertEqual(missing.stdout, "")

        let help = try launch(["help"]).finish()
        XCTAssertEqual(help.stdout, "")
        XCTAssertTrue(help.stderr.contains("capabilities <deviceId>"))
    }

    /// 입력을 닫지 않는 호출자 앞에서도 조회가 끝나야 한다.
    func testCapabilitiesAnswersWhenTheCallerKeepsStdinOpen() throws {
        let device = try XCTUnwrap(
            VirtualSANEDevice.opticFilmScanners.first { $0.name == "OpticFilm 8100" }
        )
        let fixture = try VirtualScanimageFixture(device: device)
        defer { fixture.cleanup() }

        let result = try launch(
            ["capabilities", device.scannerID],
            scanimage: fixture.executableURL
        ).finish()

        XCTAssertEqual(result.status, 0, result.stderr)
        XCTAssertTrue(result.stdout.contains("\"resolutionsDPI\""))
    }

    /// 호스트의 종료 신호가 `scanimage` 까지 가고, 그동안 다른 명령은 장치를 열지 않는다.
    func testTerminationSignalCancelsTheScanAndProbesAreRefusedMeanwhile() throws {
        var device = try XCTUnwrap(
            VirtualSANEDevice.opticFilmScanners.first { $0.name == "OpticFilm 8100" }
        )
        device.acquisitionHangs = true
        let fixture = try VirtualScanimageFixture(device: device)
        defer { fixture.cleanup() }
        let output = fixture.outputURL("scan.tiff")
        let marker = output.deletingLastPathComponent()

        let scan = try launch(["scan"], scanimage: fixture.executableURL)
        defer { if scan.process.isRunning { kill(scan.process.processIdentifier, SIGKILL) } }
        let request: [String: Any] = [
            "protocolVersion": 2,
            "requestID": "7A91B43D-90F8-41E2-B71D-04D17CD9E03B",
            "deviceID": device.scannerID,
            "resolutionDPI": device.fullScanResolution.dpi,
            "bitDepth": 16,
            "colorMode": "color",
            "filmType": "colorNegative",
            "preview": false,
            "multiExposure": false,
            "infrared": false,
            "scanArea": [
                "originXMM": 0, "originYMM": 0,
                "widthMM": device.previewArea.widthMM, "heightMM": device.previewArea.heightMM,
            ],
            "outputRawTIFF": true,
            "outputPath": output.path,
        ]
        try scan.input.fileHandleForWriting.write(
            contentsOf: JSONSerialization.data(withJSONObject: request)
        )
        try scan.input.fileHandleForWriting.close()
        XCTAssertTrue(wait(for: marker.appendingPathComponent("started")), "획득이 시작되지 않았습니다.")

        let probe = try launch(
            ["capabilities", device.scannerID],
            scanimage: fixture.executableURL
        ).finish()
        XCTAssertEqual(probe.status, 1)
        XCTAssertTrue(probe.stderr.contains("다른 스캔이 진행 중"), probe.stderr)

        scan.process.terminate()
        let result = scan.finish()

        XCTAssertNotEqual(result.status, 0)
        XCTAssertTrue(result.stdout.contains("취소"), result.stdout)
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: marker.appendingPathComponent("cancelled").path),
            "scanimage 가 종료 신호를 받지 못했습니다."
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
    }
}
