import Darwin
import Foundation

/// 플러그인은 명령마다 새 프로세스라, 장치를 누가 쓰는지는 프로세스 사이의 잠금으로만 안다.
///
/// 스캔은 표식 파일을 공유 잠금하고 장치 키 파일을 배타 잠금한다. 장치를 여는 검색·조회는
/// 표식이 잠겨 있으면 시작하지 않는다. 잠금은 프로세스가 죽으면 커널이 풀어 남지 않는다.
public final class ScannerUseLock {
    private var descriptors: [Int32]

    private static let markerName = "negaflow-scanner-sane.scanning.lock"

    public static var defaultDirectory: URL { FileManager.default.temporaryDirectory }

    private init(descriptors: [Int32]) {
        self.descriptors = descriptors
    }

    /// 같은 장치를 다른 스캔이 쓰고 있으면 nil. 잠금 파일을 만들 수 없으면 막지 않는다.
    public static func forScan(
        scannerID: String,
        directory: URL = defaultDirectory
    ) -> ScannerUseLock? {
        var held: [Int32] = []
        // 조회 쪽이 확인하느라 잠깐 배타 잠금을 쥐므로 여기서는 기다린다.
        if let marker = openLockFile(directory.appendingPathComponent(markerName)) {
            if flock(marker, LOCK_SH) == 0 { held.append(marker) } else { close(marker) }
        }
        let deviceFile = directory.appendingPathComponent(
            "negaflow-scanner-sane.device.\(stableDeviceKey(scannerID)).lock"
        )
        if let device = openLockFile(deviceFile) {
            guard flock(device, LOCK_EX | LOCK_NB) == 0 else {
                close(device)
                held.forEach { close($0) }
                return nil
            }
            held.append(device)
        }
        return ScannerUseLock(descriptors: held)
    }

    public static func isScanInProgress(directory: URL = defaultDirectory) -> Bool {
        guard let marker = openLockFile(directory.appendingPathComponent(markerName)) else {
            return false
        }
        defer { close(marker) }
        guard flock(marker, LOCK_EX | LOCK_NB) == 0 else { return errno == EWOULDBLOCK }
        flock(marker, LOCK_UN)
        return false
    }

    public func release() {
        descriptors.forEach { close($0) }
        descriptors = []
    }

    /// USB 버스·주소 번호는 다시 꽂을 때마다 바뀌므로 잠금 이름에서 뺀다.
    static func stableDeviceKey(_ scannerID: String) -> String {
        var parts = scannerID.split(separator: ":", omittingEmptySubsequences: false)
        while parts.count > 1, let last = parts.last, !last.isEmpty, last.allSatisfy(\.isNumber) {
            parts.removeLast()
        }
        let safe = parts.joined(separator: ":").map { character -> Character in
            character.isASCII && (character.isLetter || character.isNumber || "._-".contains(character))
                ? character : "_"
        }
        return String(safe.prefix(120))
    }

    private static func openLockFile(_ url: URL) -> Int32? {
        let descriptor = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        return descriptor >= 0 ? descriptor : nil
    }
}

/// 선택적인 요청 본문을 읽는다. 입력을 닫지 않는 호출자 앞에서 멈추지 않도록 기다리는 시간을
/// 정해 둔다. 시간이 지나면 그때까지 읽은 것만 돌려준다.
public func readOptionalInput(descriptor: Int32, timeout: TimeInterval) -> Data {
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 8_192)
    let deadline = Date().addingTimeInterval(timeout)
    while data.count <= 1_048_576 {
        let remaining = deadline.timeIntervalSinceNow
        guard remaining > 0 else { break }
        var request = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        let ready = poll(&request, 1, Int32(remaining * 1_000) + 1)
        if ready < 0, errno == EINTR { continue }
        guard ready > 0 else { break }
        let count = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
        if count < 0, errno == EINTR { continue }
        guard count > 0 else { break }
        data.append(contentsOf: buffer[0..<count])
    }
    return data
}
