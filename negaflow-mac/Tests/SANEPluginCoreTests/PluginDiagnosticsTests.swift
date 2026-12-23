import Foundation
import XCTest
@testable import SANEPluginCore

final class PluginDiagnosticsTests: XCTestCase {
    /// 실행 파일이 말하는 버전과 설치 manifest 가 어긋나면 진단이 거짓말을 한다.
    func testVersionConstantsMatchTheManifest() throws {
        let product = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let manifest = try XCTUnwrap(
            JSONSerialization.jsonObject(
                with: Data(contentsOf: product.appendingPathComponent("manifest.json"))
            ) as? [String: Any]
        )
        XCTAssertEqual(manifest["pluginVersion"] as? String, pluginVersionString)

        let header = try String(
            contentsOf: product.deletingLastPathComponent()
                .appendingPathComponent("negaflow-windows/src/wire/version.h"),
            encoding: .utf8
        )
        XCTAssertTrue(header.contains("kPluginVersion = \"\(pluginVersionString)\""))
    }

    func testDiagnosticsReportsTheResolvedScanimageAndItsVersion() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("negaflow-diagnose-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("scanimage")
        try "#!/bin/sh\necho 'scanimage (sane-backends) 9.9'\n"
            .write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let report = await SANEBackend(scanimagePath: script.path).diagnostics()

        XCTAssertEqual(report.pluginVersion, pluginVersionString)
        XCTAssertEqual(report.scanimageVersion, "scanimage (sane-backends) 9.9")
        XCTAssertNil(report.scanimageError)
        XCTAssertEqual(report.scanimagePath, script.resolvingSymlinksInPath().path)
    }
}
