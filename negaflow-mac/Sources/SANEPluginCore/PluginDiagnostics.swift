import Foundation

/// `manifest.json` 의 `pluginVersion` 과 같아야 한다(시험이 확인한다).
public let pluginVersionString = "1.1.3"

/// `diagnose` 의 출력. 장치를 열지 않는다.
public struct PluginDiagnostics: Codable, Sendable, Equatable {
    public var pluginVersion: String
    public var protocolVersion: Int
    /// 심볼릭 링크를 따라간 경로. Homebrew 설치면 SANE 빌드 번호가 여기에 드러난다.
    public var scanimagePath: String
    public var scanimageVersion: String?
    public var scanimageError: String?
}

extension SANEBackend {
    public func diagnostics() async -> PluginDiagnostics {
        var report = PluginDiagnostics(
            pluginVersion: pluginVersionString,
            protocolVersion: 2,
            scanimagePath: URL(fileURLWithPath: scanimage).resolvingSymlinksInPath().path
        )
        do {
            report.scanimageVersion = try await runScanimage(args: ["--version"])
                .trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            report.scanimageError = error.localizedDescription
        }
        return report
    }
}
