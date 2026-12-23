import Darwin
import Foundation
import XCTest
@testable import SANEPluginCore

final class ScannerUseLockTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("negaflow-lock-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    func testScanLockBlocksProbesAndASecondScanOfTheSameDevice() throws {
        XCTAssertFalse(ScannerUseLock.isScanInProgress(directory: directory))
        let first = try XCTUnwrap(
            ScannerUseLock.forScan(scannerID: "sane-genesys:libusb:001:004", directory: directory)
        )
        XCTAssertTrue(ScannerUseLock.isScanInProgress(directory: directory))
        // 다시 꽂아 USB 주소가 바뀌어도 같은 장치다.
        XCTAssertNil(
            ScannerUseLock.forScan(scannerID: "sane-genesys:libusb:001:009", directory: directory)
        )
        let other = try XCTUnwrap(
            ScannerUseLock.forScan(scannerID: "sane-epson2:libusb:001:005", directory: directory)
        )
        other.release()
        first.release()
        XCTAssertFalse(ScannerUseLock.isScanInProgress(directory: directory))
    }

    /// 입력을 닫지 않는 호출자 때문에 capabilities 가 끝없이 기다리면 안 된다.
    func testOptionalInputStopsWaitingWhenTheWriterNeverCloses() {
        var ends: [Int32] = [0, 0]
        XCTAssertEqual(pipe(&ends), 0)
        defer { ends.forEach { close($0) } }
        XCTAssertEqual(write(ends[1], "{}", 2), 2)

        let started = Date()
        let data = readOptionalInput(descriptor: ends[0], timeout: 0.3)

        XCTAssertEqual(data, Data("{}".utf8))
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
    }
}
