import Foundation
import Darwin

extension SANEBackend {
    /// 스캔 산출물을 지웁니다. `unlink` 는 파일과 링크만 지우고 폴더는 지우지 않습니다.
    /// `FileManager.removeItem` 은 경로가 폴더면 안의 것까지 모두 지웁니다.
    static func removeScanFile(at url: URL) {
        url.withUnsafeFileSystemRepresentation { path in
            if let path { _ = unlink(path) }
        }
    }

    /// 산출물을 쓸 자리에 폴더가 있으면 스캔을 시작하지 않습니다.
    static func validateScanOutputPaths(_ outputURL: URL, includesInfrared: Bool) throws {
        let targets = includesInfrared ? [outputURL, infraredURL(for: outputURL)] : [outputURL]
        for target in targets {
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: target.path, isDirectory: &isDirectory),
               isDirectory.boolValue {
                throw ScannerError(.ioFailure, "출력 경로가 폴더라서 스캔하지 않습니다: \(target.path)")
            }
        }
    }
}
