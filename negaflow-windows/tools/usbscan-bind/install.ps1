# negaflow-scanner-sane - 스캐너 USB 통로 열기
#
# 하는 일은 하나다: 스캐너를 Windows 자신의 usbscan.sys 에 묶어 sanei_usb 가 열 수 있게
# 한다. 바이너리는 하나도 설치하지 않는다.
#
# 서명에 대하여
#   pnputil 은 서명 없는 INF 를 거부한다. 그래서 이 스크립트가 자체 서명 인증서를 만들고
#   카탈로그에 서명한 뒤 공개 인증서만 신뢰 저장소에 넣는다. **개인 키는 서명 직후
#   지운다** - 남겨 두면 그 키로 서명한 것을 이 PC 가 계속 믿는다. 테스트 서명 모드도,
#   보안 부팅 해제도 필요 없다. -RemoveCertificate 로 인증서까지 되돌릴 수 있다.
#
# 순서에 대하여
#   **먼저 설치하고, 성공한 뒤에야 벤더 바인딩을 건드린다.** 반대로 하면 설치가 실패했을
#   때 멀쩡히 쓰던 스캐너가 죽는다. 실제로 그렇게 만든 적이 있다.
#
# 관리자 PowerShell 에서:
#   powershell -ExecutionPolicy Bypass -File install.ps1
#   powershell -ExecutionPolicy Bypass -File install.ps1 -Uninstall

[CmdletBinding()]
param(
    [switch]$Uninstall,
    # 신뢰 저장소에 넣은 자체 서명 인증서까지 지운다.
    [switch]$RemoveCertificate,
    # 설치 프로그램은 상승한 자식 프로세스의 종료 코드를 직접 받지 못한다.
    # 모든 작업을 마친 뒤에만 고정된 성공 표식을 남겨 부모가 결과를 확인하게 한다.
    [switch]$WriteSuccessMarker,
    # 설치 프로그램은 이 스크립트를 보호된 폴더에 복사해 실행하므로 표식 자리를 넘겨 준다.
    [string]$SuccessMarkerPath,
    # 설치 검증이 32/64비트 PowerShell 양쪽의 시스템 도구 경로만 안전하게 확인한다.
    [switch]$CheckPrerequisites
)

$ErrorActionPreference = 'Stop'
# 콘솔이 이 파일의 한글을 그대로 보이게 한다. 이 줄이 없으면 5.1 이 ANSI 로 읽어 깨진다.
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch {}

$here    = $PSScriptRoot
$inf     = Join-Path $here 'negaflow-usbscan.inf'
$catalog = Join-Path $here 'negaflow-usbscan.cat'
$subject = 'CN=negaflow-scanner-sane driver signing'
$successMarker = Join-Path $here 'install.success'
if ($SuccessMarkerPath) { $successMarker = $SuccessMarkerPath }

# 32비트 PowerShell 에서 System32 는 SysWOW64 로 리디렉션된다. 64비트 OS 의
# 32비트 프로세스만 쓸 수 있는 Sysnative 별칭으로 네이티브 시스템 도구를 연다.
$nativeSystemDirectory = Join-Path $env:SystemRoot 'System32'
if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess) {
    $nativeSystemDirectory = Join-Path $env:SystemRoot 'Sysnative'
}
$pnputil = Join-Path $nativeSystemDirectory 'pnputil.exe'
if (-not (Test-Path -LiteralPath $pnputil -PathType Leaf)) {
    throw "pnputil.exe 를 찾을 수 없습니다: $pnputil"
}

function Write-SuccessMarker {
    if ($WriteSuccessMarker) {
        # 사용자 폴더에 관리자 권한으로 쓴다. 이미 있는 것(링크 포함)은 지우고 새로 만든다.
        if (Test-Path -LiteralPath $successMarker) { Remove-Item -LiteralPath $successMarker -Force }
        $stream = [IO.File]::Open($successMarker, [IO.FileMode]::CreateNew)
        try { $stream.Write([Text.Encoding]::ASCII.GetBytes('ok'), 0, 2) } finally { $stream.Dispose() }
    }
}

function Invoke-PnpUtil {
    param(
        [Parameter(Mandatory)][string[]]$ArgumentList,
        # 실패가 아닌 종료 코드. 259 는 맞는 장치가 지금 없거나 더 나은 드라이버가 이미
        # 있다는 뜻이고 3010 은 재부팅이 남았다는 성공이다.
        [int[]]$SuccessCodes = @(0)
    )

    $output = & $pnputil @ArgumentList 2>&1
    $exitCode = $LASTEXITCODE
    if ($SuccessCodes -notcontains $exitCode) {
        $detail = ($output | Out-String).Trim()
        throw "pnputil.exe 실패 (종료 코드 $exitCode): $detail"
    }
    return $output
}

if ($CheckPrerequisites) {
    Write-Output "pnputil=$pnputil"
    Write-SuccessMarker
    return
}

$isAdmin = ([Security.Principal.WindowsPrincipal]`
    [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    throw '관리자 권한이 필요합니다. 관리자 PowerShell 에서 다시 실행하십시오.'
}

function Get-NegaflowPackages {
    # pnputil 의 항목 이름은 Windows 표시 언어를 따른다(한국어판은 "게시된 이름"). 항목
    # 이름 대신 게시 이름의 모양(oemNN.inf)으로 읽는다.
    $text = (Invoke-PnpUtil -ArgumentList @('/enum-drivers') | Out-String)
    $found = @()
    foreach ($block in ($text -split "`r?`n`r?`n")) {
        if ($block -match 'negaflow-usbscan\.inf' -and $block -match '\boem\d+\.inf\b') {
            $found += $Matches[0]
        }
    }
    return $found
}

# 우리 INF 에 적힌 하드웨어 ID 의 장치만 다룬다. 제조사 ID 전체로 고르면 같은 회사의
# 프린터까지 껐다 켜게 된다.
function Get-ScannerDevices {
    $ids = Select-String -LiteralPath $inf -Pattern 'USB\\VID_[0-9A-Fa-f]{4}&PID_[0-9A-Fa-f]{4}' |
        ForEach-Object { $_.Matches[0].Value } | Sort-Object -Unique
    Get-PnpDevice -ErrorAction SilentlyContinue | Where-Object {
        $instance = $_.InstanceId
        $_.Present -and @($ids | Where-Object { $instance -like "$_*" }).Count -gt 0
    }
}

function Show-ScannerState {
    $devices = Get-ScannerDevices
    if (-not $devices) { Write-Output '  (스캐너 없음)'; return }
    foreach ($device in $devices) {
        $service = (Get-PnpDeviceProperty -InstanceId $device.InstanceId `
            -KeyName 'DEVPKEY_Device_Service' -ErrorAction SilentlyContinue).Data
        $infName = (Get-PnpDeviceProperty -InstanceId $device.InstanceId `
            -KeyName 'DEVPKEY_Device_DriverInfPath' -ErrorAction SilentlyContinue).Data
        # Windows PowerShell 5.1 에는 ?? 가 없다. 이 스크립트는 5.1 에서 돌아야 한다.
        if (-not $service) { $service = '-' }
        if (-not $infName) { $infName = '-' }
        '  {0,-8} service={1,-10} inf={2,-18} {3}' -f `
            $device.Status, $service, $infName, $device.FriendlyName
    }
}

function Reenumerate-Scanners {
    # 이미 꽂혀 있던 장치는 부팅 때 잡힌 바인딩을 유지한다. 다시 열거해야 새 INF 를 본다.
    foreach ($device in Get-ScannerDevices) {
        try { Disable-PnpDevice -InstanceId $device.InstanceId -Confirm:$false -ErrorAction Stop | Out-Null } catch {}
        try { Enable-PnpDevice  -InstanceId $device.InstanceId -Confirm:$false -ErrorAction Stop | Out-Null } catch {}
    }
    # 그래도 안 붙으면 없는 장치로 남아 있을 수 있다. 버스를 다시 훑는다.
    try { Invoke-PnpUtil -ArgumentList @('/scan-devices') | Out-Null } catch {}
}

# 개인 키를 지운다. 공개 인증서는 같은 저장소에 다시 넣어 이미 설치된 패키지의 신뢰를 지킨다.
function Remove-SigningKeys {
    foreach ($store in 'My', 'Root', 'TrustedPublisher') {
        $holders = @(Get-ChildItem "Cert:\LocalMachine\$store" -ErrorAction SilentlyContinue |
            Where-Object { $_.Subject -eq $subject -and $_.HasPrivateKey })
        foreach ($holder in $holders) {
            $bytes = $holder.RawData
            try { Remove-Item $holder.PSPath -DeleteKey -Force }
            catch { Remove-Item $holder.PSPath -Force -ErrorAction SilentlyContinue }
            if ($store -ne 'My') { Add-TrustedCertificate -Store $store -RawData $bytes }
            Write-Output "개인 키 제거: $store\$($holder.Thumbprint)"
        }
    }
}

# 공개 부분만 담은 사본을 신뢰 저장소에 넣는다.
function Add-TrustedCertificate {
    param([Parameter(Mandatory)][string]$Store, [Parameter(Mandatory)][byte[]]$RawData)

    $public = New-Object Security.Cryptography.X509Certificates.X509Certificate2 `
        -ArgumentList (, $RawData)
    $open = New-Object Security.Cryptography.X509Certificates.X509Store($Store, 'LocalMachine')
    $open.Open('ReadWrite')
    try { $open.Add($public) } finally { $open.Close() }
}

function Remove-SigningCertificates {
    param([string]$Keep)

    foreach ($store in 'My', 'Root', 'TrustedPublisher') {
        Get-ChildItem "Cert:\LocalMachine\$store" -ErrorAction SilentlyContinue |
            Where-Object { $_.Subject -eq $subject -and $_.Thumbprint -ne $Keep } |
            ForEach-Object {
                Write-Output "인증서 제거: $store\$($_.Thumbprint)"
                Remove-Item $_.PSPath -Force
            }
    }
}

Write-Output '=== 지금 상태 ==='
Show-ScannerState

if ($Uninstall) {
    foreach ($package in Get-NegaflowPackages) {
        Write-Output "제거: $package"
        Invoke-PnpUtil -ArgumentList @('/delete-driver', $package, '/uninstall') -SuccessCodes 0, 3010
    }
    Remove-SigningKeys
    if ($RemoveCertificate) {
        Remove-SigningCertificates
    }
    if (Test-Path $catalog) { Remove-Item $catalog -Force }
    Reenumerate-Scanners
    Write-Output '=== 제거 후 ==='
    Show-ScannerState
    Write-SuccessMarker
    return
}

# --- 1. 서명 인증서 ---
# 앞 판이 남긴 개인 키를 먼저 없앤다.
Remove-SigningKeys
$before = @(Get-NegaflowPackages)

Write-Output '=== 자체 서명 인증서 생성 ==='
$certificate = New-SelfSignedCertificate -Type CodeSigningCert -Subject $subject `
    -CertStoreLocation 'Cert:\LocalMachine\My' -NotAfter (Get-Date).AddYears(10) `
    -KeyUsage DigitalSignature -KeyExportPolicy NonExportable
try {
    # 드라이버 패키지를 받으려면 발급자를 신뢰(Root)하고 게시자도 신뢰(TrustedPublisher)해야 한다.
    foreach ($store in 'Root', 'TrustedPublisher') {
        Add-TrustedCertificate -Store $store -RawData $certificate.RawData
        Write-Output "인증서 신뢰 추가: $store"
    }

    # --- 2. 카탈로그 생성과 서명 ---
    Write-Output '=== 카탈로그 서명 ==='
    if (Test-Path $catalog) { Remove-Item $catalog -Force }
    New-FileCatalog -Path $inf -CatalogFilePath $catalog -CatalogVersion 2 | Out-Null
    $signed = Set-AuthenticodeSignature -FilePath $catalog -Certificate $certificate `
        -HashAlgorithm SHA256
    if ($signed.Status -ne 'Valid') {
        throw "카탈로그 서명 실패: $($signed.Status) $($signed.StatusMessage)"
    }
}
finally {
    # 서명이 끝났으면(실패해도) 개인 키는 더 쓸 데가 없다.
    Remove-Item "Cert:\LocalMachine\My\$($certificate.Thumbprint)" -DeleteKey -Force
}

# --- 3. 설치. 성공을 확인하기 전에는 아무것도 지우지 않는다 ---
Write-Output '=== 설치 ==='
try {
    Invoke-PnpUtil -ArgumentList @('/add-driver', $inf, '/install') -SuccessCodes 0, 259, 3010
}
catch {
    Write-Warning 'INF 설치 실패. 벤더 바인딩은 그대로 두었으므로 지금 쓰던 스캐너는 계속 동작합니다.'
    Get-ChildItem 'Cert:\LocalMachine\Root', 'Cert:\LocalMachine\TrustedPublisher' |
        Where-Object { $_.Thumbprint -eq $certificate.Thumbprint } |
        ForEach-Object { Remove-Item $_.PSPath -Force }
    throw
}

# 새 패키지가 등록됐을 때만 이전 패키지와 이전 인증서를 걷는다.
$added = @(Get-NegaflowPackages | Where-Object { $before -notcontains $_ })
if ($added.Count -gt 0) {
    foreach ($package in $before) {
        try {
            Invoke-PnpUtil -ArgumentList @('/delete-driver', $package, '/uninstall') -SuccessCodes 0, 3010 |
                Out-Null
        }
        catch { Write-Warning "이전 패키지를 지우지 못했습니다: $package" }
    }
    Remove-SigningCertificates -Keep $certificate.Thumbprint
}

Reenumerate-Scanners
Write-Output '=== 설치 후 ==='
Show-ScannerState
Write-Output ''
Write-Output 'service=usbscan 이면 통로가 열린 것입니다. 이어서:'
Write-Output '  negaflow-scanner-sane.exe detect'
Write-SuccessMarker
