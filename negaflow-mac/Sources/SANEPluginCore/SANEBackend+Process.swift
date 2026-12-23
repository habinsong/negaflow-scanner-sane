import Foundation

extension SANEBackend {
    /// SIGTERM을 받은 scanimage가 `sane_cancel()`을 끝낼 때까지 기다리는 시간. 넘기면 SIGKILL한다.
    /// 호스트의 강제 종료 유예(scan 5초, detect·capabilities 2초)보다 짧아야 플러그인이 먼저 정리한다.
    static let scanTerminationGrace: TimeInterval = 4.0
    static let utilityTerminationGrace: TimeInterval = 1.5

    public func cancelScan() async {
        // 진행 중인 scanimage 프로세스를 종료한다.
        // 단순 Task.cancel() 로는 잡히지 않는다 — 실제 Process 를 죽여야 USB 가 풀린다.
        let (process, grace) = requestOwnedScanCancellation()
        guard let process, process.isRunning else { return }
        Self.terminateThenKill(process, grace: grace)
    }

    /// 호스트가 종료 신호를 보냈다. `cancelScan`과 달리 되돌리지 않는다 — 신호가 두 scanimage
    /// 실행 사이(재시도 대기, 다음 노출 패스)에 와도 다음 실행을 띄우지 않는다.
    public func requestTermination() async {
        markTerminationRequested()
        await cancelScan()
    }

    /// SIGTERM을 보내고, grace 안에 끝나지 않으면 같은 Process 인스턴스의 PID만 SIGKILL한다.
    fileprivate static func terminateThenKill(_ process: Process, grace: TimeInterval) {
        process.terminate()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + grace) {
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
        }
    }

    /// 한 backend 인스턴스에서 scan session은 하나만 허용한다. 이름/경로 기반 전역 process
    /// 검색은 하지 않으며, 이 인스턴스가 직접 생성해 보관한 Process만 취소 대상으로 삼는다.
    func beginScanSession() throws -> UUID {
        processLock.lock()
        defer { processLock.unlock() }
        if let process = currentProcess, !process.isRunning {
            currentProcess = nil
        }
        guard !scanCancellationRequested, !terminationRequested else {
            throw ScannerError(.cancelled, "스캔이 취소되었습니다.")
        }
        guard activeScanSessionID == nil, currentProcess == nil else {
            throw ScannerError(.busy, "이 plugin instance에서 scanimage가 이미 실행 중입니다.")
        }
        let sessionID = UUID()
        activeScanSessionID = sessionID
        return sessionID
    }

    func endScanSession(_ sessionID: UUID) {
        processLock.lock()
        defer { processLock.unlock() }
        guard activeScanSessionID == sessionID else { return }
        if let process = currentProcess, !process.isRunning {
            currentProcess = nil
        }
        activeScanSessionID = nil
        scanCancellationRequested = false
    }

    func snapshotOwnedScanProcess() -> Process? {
        processLock.lock()
        defer { processLock.unlock() }
        return currentProcess
    }

    private func requestOwnedScanCancellation() -> (Process?, TimeInterval) {
        processLock.lock()
        defer { processLock.unlock() }
        guard activeScanSessionID != nil || currentProcess != nil else {
            return (nil, 0)
        }
        scanCancellationRequested = true
        let grace = activeScanSessionID != nil
            ? Self.scanTerminationGrace
            : Self.utilityTerminationGrace
        return (currentProcess, grace)
    }

    private func markTerminationRequested() {
        processLock.lock()
        defer { processLock.unlock() }
        terminationRequested = true
    }

    func isScanCancellationRequested() -> Bool {
        processLock.lock()
        defer { processLock.unlock() }
        return scanCancellationRequested || terminationRequested
    }

    private func launchOwnedScanProcess(
        _ process: Process,
        requiresScanSession: Bool
    ) throws {
        processLock.lock()
        defer { processLock.unlock() }
        guard currentProcess == nil,
              requiresScanSession ? activeScanSessionID != nil : activeScanSessionID == nil else {
            throw ScannerError(.busy, "소유한 scanimage process slot을 사용할 수 없습니다.")
        }
        guard !scanCancellationRequested, !terminationRequested else {
            throw ScannerError(.cancelled, "스캔이 취소되었습니다.")
        }
        try process.run()
        currentProcess = process
    }

    func runScanimage(args: [String], ownedByScanSession: Bool = false) async throws -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: scanimage)
        proc.arguments = args
        proc.environment = makeSaneEnvironmentWithDefaultDevice()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        // 파이프 버퍼(64KB)가 가득 차면 scanimage 가 블록한다(실제 교착 사례).
        // 반드시 proc.run() "이후에" 백그라운드에서 readDataToEndOfFile() 로 drain.
        let outBox = BufferBox()
        let errBox = BufferBox()
        let timeoutState = UtilityProcessTimeoutState()
        let outQ = DispatchQueue(label: "negaflow.sane.stdout")
        let errQ = DispatchQueue(label: "negaflow.sane.stderr")
        try launchOwnedScanProcess(
            proc,
            requiresScanSession: ownedByScanSession
        )
        let timer = DispatchSource.makeTimerSource(
            queue: DispatchQueue(label: "negaflow.sane.utility-process-timeout")
        )
        timer.schedule(deadline: .now() + utilityProcessTimeout)
        timer.setEventHandler { [weak proc] in
            guard let proc, timeoutState.claimTimeout(for: proc) else { return }
            Self.terminateThenKill(proc, grace: Self.utilityTerminationGrace)
        }
        timer.resume()
        // `-d`가 붙은 실행만 장치를 실제로 연다. 목록 조회(-L/-f)는 주소를 바꾸지 않는다.
        let opensDevice = args.contains("-d")
        defer {
            timer.cancel()
            clearCurrentProcess(proc)
            if opensDevice { noteDeviceOpened() }
            if !ownedByScanSession {
                clearUtilityProcessCancellation()
            }
        }
        let outWork = DispatchWorkItem { outBox.data = outPipe.fileHandleForReading.readDataToEndOfFile() }
        let errWork = DispatchWorkItem { errBox.data = errPipe.fileHandleForReading.readDataToEndOfFile() }
        outQ.async(execute: outWork)
        errQ.async(execute: errWork)
        proc.waitUntilExit()
        // 두 drain 작업이 끝날 때까지 대기.
        outWork.wait()
        errWork.wait()
        let stderr = String(data: errBox.data, encoding: .utf8) ?? ""
        let stdout = String(data: outBox.data, encoding: .utf8) ?? ""
        lastStderr = stderr
        if isScanCancellationRequested() {
            throw ScannerError(.cancelled, "스캔이 취소되었습니다.")
        }
        if timeoutState.didTimeOut {
            throw ScannerError(
                .timeout,
                "scanimage 조회가 \(Int(utilityProcessTimeout))초 안에 끝나지 않았습니다."
            )
        }
        guard proc.terminationReason == .exit, proc.terminationStatus == 0 else {
            let detail = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            let message = detail.isEmpty
                ? "scanimage가 종료 코드 \(proc.terminationStatus)로 실패했습니다."
                : detail
            let error = ScannerError(Self.utilityErrorCode(forStderr: message), message)
            lastError = error
            throw error
        }
        return stdout
    }

    /// scanimage 의 stderr 문장으로 오류 종류를 정한다. "invalid argument" 는 만료된 USB 주소로
    /// 장치를 열 때만 연결 문제다. 옵션을 거절할 때도 같은 말이 나온다.
    static func utilityErrorCode(forStderr message: String) -> ScannerError.Code {
        let normalized = message.lowercased()
        if normalized.contains("access to resource has been denied")
            || normalized.contains("device busy")
            || normalized.contains("resource busy") {
            return .busy
        }
        if normalized.contains("no such device")
            || normalized.contains("not connected")
            || (normalized.contains("open of device") && normalized.contains("invalid argument")) {
            return .notConnected
        }
        return .ioFailure
    }

    /// 백그라운드 drain 스레드가 안전하게 쓸 수 있는 버퍼 홀더.
    private final class BufferBox: @unchecked Sendable {
        var data = Data()
    }

    private final class UtilityProcessTimeoutState: @unchecked Sendable {
        private let lock = NSLock()
        private var timedOut = false

        var didTimeOut: Bool {
            lock.lock()
            defer { lock.unlock() }
            return timedOut
        }

        func claimTimeout(for process: Process) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !timedOut, process.isRunning else { return false }
            timedOut = true
            return true
        }
    }

    private enum AcquisitionTimeoutKind: Sendable {
        case firstProgress
        case stalled
    }

    /// 첫 진행률뿐 아니라 마지막 진행률 이후의 유휴 시간도 감시한다. 총 스캔 시간은
    /// 제한하지 않으며, scanimage가 progress를 계속 내는 한 고해상도 장기 스캔도 허용한다.
    private final class AcquisitionProgressWatchdog: @unchecked Sendable {
        private let lock = NSLock()
        private var timer: DispatchSourceTimer?
        private var observedProgress = false
        private var timedOut: AcquisitionTimeoutKind?
        private var finished = false
        private var stallTimeout: TimeInterval = 0
        private var deadline = DispatchTime.now()

        func start(
            firstTimeout: TimeInterval,
            stallTimeout: TimeInterval,
            process: Process
        ) {
            self.stallTimeout = stallTimeout
            let firstDeadline = DispatchTime.now() + firstTimeout
            self.deadline = firstDeadline
            let timer = DispatchSource.makeTimerSource(
                queue: DispatchQueue(label: "negaflow.sane.acquisition-progress-timeout")
            )
            timer.schedule(deadline: firstDeadline)
            timer.setEventHandler { [weak self, weak process] in
                guard let self, let process, process.isRunning,
                      self.claimTimeout() != nil else {
                    return
                }
                SANEBackend.terminateThenKill(process, grace: SANEBackend.scanTerminationGrace)
            }
            timer.resume()

            lock.lock()
            if finished {
                lock.unlock()
                timer.cancel()
                return
            }
            self.timer = timer
            lock.unlock()
        }

        func markProgress() {
            lock.lock()
            guard !finished, timedOut == nil else {
                lock.unlock()
                return
            }
            observedProgress = true
            let timer = self.timer
            let stallTimeout = self.stallTimeout
            let deadline = DispatchTime.now() + stallTimeout
            self.deadline = deadline
            lock.unlock()
            timer?.schedule(deadline: deadline)
        }

        func finish() -> (timeout: AcquisitionTimeoutKind?, observedProgress: Bool) {
            lock.lock()
            finished = true
            let didTimeOut = timedOut
            let didObserveProgress = observedProgress
            let timer = self.timer
            self.timer = nil
            lock.unlock()
            timer?.cancel()
            return (didTimeOut, didObserveProgress)
        }

        private func claimTimeout() -> AcquisitionTimeoutKind? {
            lock.lock()
            guard !finished, timedOut == nil else {
                lock.unlock()
                return nil
            }
            let now = DispatchTime.now()
            if now.uptimeNanoseconds < deadline.uptimeNanoseconds {
                let timer = self.timer
                let deadline = self.deadline
                lock.unlock()
                timer?.schedule(deadline: deadline)
                return nil
            }
            let kind: AcquisitionTimeoutKind = observedProgress ? .stalled : .firstProgress
            timedOut = kind
            lock.unlock()
            return kind
        }
    }

    static func usesAutomaticAcquisitionWatchdog(backend: String?) -> Bool {
        backend != "pieusb"
    }

    func runScanimageTo(
        args: [String],
        outputURL: URL,
        phase: ScanPhase,
        progressRange: ClosedRange<Double>,
        progress: @escaping @Sendable (ScanProgress) -> Void
    ) async throws -> (exitCode: Int32, madeProgress: Bool) {
        return try await withCheckedThrowingContinuation {
            (cont: CheckedContinuation<(exitCode: Int32, madeProgress: Bool), Error>) in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: scanimage)
            proc.arguments = args
            proc.environment = makeSaneEnvironmentWithDefaultDevice()
            self.stderrBuffer = ""
            Self.removeScanFile(at: outputURL)
            FileManager.default.createFile(atPath: outputURL.path, contents: nil)
            // 출력 파일을 열지 못한 채 실행하면 TIFF 가 플러그인의 stdout(NDJSON)을 물려받는다.
            guard let handle = try? FileHandle(forWritingTo: outputURL) else {
                cont.resume(throwing: ScannerError(.ioFailure, "scan 출력 파일을 만들 수 없습니다."))
                return
            }
            proc.standardOutput = handle
            let errPipe = Pipe()
            proc.standardError = errPipe
            self.scanProgressBuffer = ""
            let watchdog = AcquisitionProgressWatchdog()
            let stderrReadLock = NSLock()
            errPipe.fileHandleForReading.readabilityHandler = { [weak self] fh in
                stderrReadLock.lock()
                defer { stderrReadLock.unlock() }
                let chunk = fh.availableData
                guard !chunk.isEmpty else {
                    fh.readabilityHandler = nil
                    return
                }
                guard let s = String(data: chunk, encoding: .utf8) else { return }
                if self?.appendScanimageStderr(
                    s,
                    phase: phase,
                    progressRange: progressRange,
                    progress: progress
                ) == true {
                    watchdog.markProgress()
                }
            }
            proc.terminationHandler = { [weak self] p in
                errPipe.fileHandleForReading.readabilityHandler = nil
                // readabilityHandler가 이미 가져간 progress chunk까지 처리된 뒤 최종
                // stderr를 drain해야, 빠른 I/O 실패를 "진행 전"으로 오판하지 않는다.
                stderrReadLock.lock()
                if let rest = try? errPipe.fileHandleForReading.readToEnd(),
                   let s = String(data: rest, encoding: .utf8) {
                    if self?.appendScanimageStderr(
                        s,
                        phase: phase,
                        progressRange: progressRange,
                        progress: progress
                    ) == true {
                        watchdog.markProgress()
                    }
                }
                let watchdogResult = watchdog.finish()
                stderrReadLock.unlock()
                try? handle.close()
                // 프로세스 추적 해제 — 좀비 방지.
                self?.clearCurrentProcess(p)
                // 스캔은 언제나 장치를 연다 → 종료 시 libusb 주소가 바뀐 것으로 본다.
                self?.noteDeviceOpened()
                if self?.isScanCancellationRequested() == true {
                    cont.resume(throwing: ScannerError(.cancelled, "스캔이 취소되었습니다."))
                } else if let timedOut = watchdogResult.timeout {
                    switch timedOut {
                    case .firstProgress:
                        cont.resume(throwing: ScannerError(
                            .timeout,
                            "scanimage가 \(Int(self?.acquisitionFirstProgressTimeout ?? 0))초 안에 첫 이미지 데이터를 반환하지 않았습니다."
                        ))
                    case .stalled:
                        cont.resume(throwing: ScannerError(
                            .timeout,
                            "scanimage 진행률이 \(Int(self?.acquisitionProgressStallTimeout ?? 0))초 동안 갱신되지 않았습니다."
                        ))
                    }
                } else {
                    cont.resume(returning: (
                        exitCode: p.terminationStatus,
                        madeProgress: watchdogResult.observedProgress
                    ))
                }
            }
            do {
                try self.launchOwnedScanProcess(
                    proc,
                    requiresScanSession: true
                )
                let device = args.indices
                    .first(where: { args[$0] == "-d" && args.indices.contains($0 + 1) })
                    .map { args[$0 + 1] }
                let backend = device.map(Self.backendName)
                // pieusb는 shading/calibration과 실제 acquisition을 sane_start 안에서
                // 동기 실행해 첫 progress가 장시간 없을 수 있다. 중간 종료는 transport
                // 상태를 불명확하게 만들므로 사용자 취소만 허용한다.
                if Self.usesAutomaticAcquisitionWatchdog(backend: backend) {
                    watchdog.start(
                        firstTimeout: self.acquisitionFirstProgressTimeout,
                        stallTimeout: self.acquisitionProgressStallTimeout,
                        process: proc
                    )
                }
            } catch {
                _ = watchdog.finish()
                try? handle.close()
                cont.resume(throwing: error)
            }
        }
    }

    func clearCurrentProcess(_ process: Process) {
        processLock.lock()
        defer { processLock.unlock() }
        if currentProcess === process {
            currentProcess = nil
        }
    }

    private func clearUtilityProcessCancellation() {
        processLock.lock()
        defer { processLock.unlock() }
        guard activeScanSessionID == nil, currentProcess == nil else { return }
        scanCancellationRequested = false
    }

    func appendStderr(_ s: String) { stderrBuffer += s }

    func appendScanimageStderr(
        _ chunk: String,
        phase: ScanPhase,
        progressRange: ClosedRange<Double>,
        progress: @escaping @Sendable (ScanProgress) -> Void
    ) -> Bool {
        appendStderr(chunk)
        let previousProgressCount = Self.scanimageProgressRecordCount(in: scanProgressBuffer)
        let combined = scanProgressBuffer + chunk
        let foundProgress = Self.scanimageProgressRecordCount(in: combined) > previousProgressCount
        if let fraction = Self.scanimageProgressFraction(in: combined) {
            let mapped = progressRange.lowerBound
                + (progressRange.upperBound - progressRange.lowerBound) * fraction
            progress(ScanProgress(phase: phase, fraction: mapped, message: "Scanning"))
        }
        scanProgressBuffer = String(combined.suffix(160))
        return foundProgress
    }

    static func scanimageProgressRecordCount(in text: String) -> Int {
        let pattern = #"(?i)progress\s*:?\s*(?:\([^)]*\)|[0-9]{1,3}(?:[\.,][0-9]+)?\s*%)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return 0 }
        return regex.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text))
    }

    static func scanimageProgressFraction(in text: String) -> Double? {
        let pattern = #"(?i)progress\s*:?\s*([0-9]{1,3}(?:[\.,][0-9]+)?)\s*%"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).last,
              let range = Range(match.range(at: 1), in: text)
        else { return nil }
        let number = text[range].replacingOccurrences(of: ",", with: ".")
        guard let percent = Double(number), percent.isFinite else { return nil }
        return min(max(percent / 100, 0), 1)
    }

    /// 오류 문구에 쓸 stderr 에서 진행률 레코드를 뺀다. 레코드가 없으면 그대로 돌려준다.
    static func withoutProgressRecords(_ text: String) -> String {
        let pattern = #"(?i)progress\s*:?\s*(?:\([^)]*\)|[0-9]{1,3}(?:[\.,][0-9]+)?\s*%)"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              scanimageProgressRecordCount(in: text) > 0 else { return text }
        let stripped = regex.stringByReplacingMatches(
            in: text,
            range: NSRange(text.startIndex..., in: text),
            withTemplate: ""
        )
        return stripped
            .split(whereSeparator: \.isNewline)
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .joined(separator: "\n")
    }

    func takeStderr() -> String {
        let s = Self.withoutProgressRecords(stderrBuffer)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        stderrBuffer = ""
        lastStderr = s
        return s
    }



    /// 인스턴스용 환경 — 정적 버전에 캐시된 기본 디바이스를 얹는다.
    /// SANE_DEFAULT_DEVICE 가 있으면 scanimage -L 가 probe 없이 그 장치를 바로 연다.
    func makeSaneEnvironmentWithDefaultDevice() -> [String: String] {
        var env = Self.makeSaneEnvironment(scanimagePath: scanimage)
        // 캐시된 주소가 유효하면 기본 디바이스로 주입. open으로 만료된 주소는 캐시에서
        // 이미 지워지므로(noteDeviceOpened) 죽은 주소가 주입되지 않는다.
        if let cached = cachedAddress,
           cachedAddressIsStableSelector || Date().timeIntervalSince(cachedAddressAt) < addressCacheTTL {
            env["SANE_DEFAULT_DEVICE"] = cached
        }
        return env
    }
}
