<#
.SYNOPSIS
    VPN이나 포트포워딩 없이 Chrome 원격 데스크톱보다 쾌적하게 PC 화면을 원격 제어할 수 있는
    오픈소스 RustDesk를 자동 설치하고, 이 PC의 RustDesk ID를 확인·복사합니다.
#>
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator
)

$projectRoot = Split-Path -Parent $PSScriptRoot
$logDir = Join-Path $projectRoot "logs"
$setupLogPath = Join-Path $logDir "rustdesk-setup.log"

if (-not $isAdmin) {
    Write-Host "RustDesk 설치 및 서비스 확인을 위해 관리자 권한 UAC 창을 띄웁니다..." -ForegroundColor Cyan
    try {
        $argList = "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`""
        $proc = Start-Process -FilePath "powershell.exe" -ArgumentList $argList -Verb RunAs -Wait -PassThru
        if (Test-Path $setupLogPath) {
            Write-Host ""
            Get-Content -Path $setupLogPath -Encoding UTF8 | Select-Object -Last 30 | ForEach-Object { Write-Host $_ }
        }
        exit $proc.ExitCode
    }
    catch {
        Write-Host "[오류] 관리자 권한 승격이 취소되었거나 실패했습니다: $($_.Exception.Message)" -ForegroundColor Red
        exit 1
    }
}

function Find-RustDeskExe {
    $cmd = Get-Command rustdesk.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    foreach ($p in @(
        "C:\Program Files\RustDesk\rustdesk.exe",
        "C:\Program Files (x86)\RustDesk\rustdesk.exe",
        (Join-Path $env:LOCALAPPDATA "Programs\RustDesk\rustdesk.exe")
    )) {
        if (-not [string]::IsNullOrWhiteSpace($p) -and (Test-Path $p)) {
            return $p
        }
    }
    return $null
}

if (-not (Test-Path $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }
Start-Transcript -Path $setupLogPath -Force | Out-Null
try {
    Write-Host "==========================================================" -ForegroundColor Cyan
    Write-Host "  RustDesk 원격 제어 자동 설치 및 연동 안내 (VPN 불필요)" -ForegroundColor Cyan
    Write-Host "==========================================================" -ForegroundColor Cyan
    Write-Host ""

    $rdExe = Find-RustDeskExe
    if (-not $rdExe) {
        Write-Host "[설치] RustDesk가 없어 winget으로 설치를 시도합니다..." -ForegroundColor Yellow
        try {
            & winget.exe install --source winget --id RustDesk.RustDesk --exact --accept-source-agreements --accept-package-agreements
        }
        catch {
            Write-Host "[경고] winget 실행 오류: $($_.Exception.Message)" -ForegroundColor Yellow
        }
        $env:Path = [System.Environment]::GetEnvironmentVariable("Path", "Machine") + ";" + [System.Environment]::GetEnvironmentVariable("Path", "User")
        $rdExe = Find-RustDeskExe
    }

    if (-not $rdExe) {
        Write-Host "[안내] 자동 설치에 실패했습니다. 아래 공식 페이지에서 Windows 설치 파일을 받아 실행하세요." -ForegroundColor Red
        Write-Host "  https://rustdesk.com/download" -ForegroundColor Cyan
        exit 1
    }

    Write-Host "[확인] RustDesk 경로: $rdExe" -ForegroundColor Green

    $rdSvc = Get-Service -Name "RustDesk" -ErrorAction SilentlyContinue
    if ($null -ne $rdSvc) {
        if ($rdSvc.Status -ne "Running") {
            Start-Service -Name "RustDesk" -ErrorAction SilentlyContinue
            Start-Sleep -Seconds 1
        }
        $rdSvc = Get-Service -Name "RustDesk" -ErrorAction SilentlyContinue
        Write-Host "[서비스 상태] RustDesk -> $($rdSvc.Status)" -ForegroundColor Green
    }
    else {
        Write-Host "[안내] RustDesk 앱을 한 번 실행해 좌측 하단 '서비스 설치'를 눌러 두면 재부팅 후 로그인 화면에서도 접속됩니다." -ForegroundColor Yellow
    }

    $rdId = ""
    try {
        $rawId = (& $rdExe --get-id 2>$null | Out-String).Trim()
        if ($rawId -match '^[0-9A-Za-z._-]{4,32}$') {
            $rdId = $rawId
        }
    }
    catch {}

    Write-Host ""
    Write-Host "==================== RustDesk 설정 안내 ====================" -ForegroundColor Yellow
    if ($rdId) {
        try { Set-Clipboard -Value $rdId -ErrorAction SilentlyContinue } catch {}
        Write-Host "  이 PC의 RustDesk ID : $rdId  (클립보드 복사됨)" -ForegroundColor Cyan
        Write-Host "  PWA 연동 방법       : 앱 상단 ⚙️ 서버 설정 → 원격 제어 앱 'RustDesk' → PC ID에 붙여넣기" -ForegroundColor Green
    }
    else {
        Write-Host "  [참고] 아직 ID가 생성되지 않았습니다. RustDesk 앱을 한 번 실행하면 화면에 ID가 표시됩니다." -ForegroundColor Yellow
    }
    Write-Host ""
    Write-Host "  [무인 접속(부재 중 원격 제어) 필수 설정]" -ForegroundColor White
    Write-Host "   1) RustDesk 앱 실행 → 설정(⋮) → 보안 → '영구 비밀번호 설정' (강력한 비밀번호)" -ForegroundColor White
    Write-Host "   2) (권장) 같은 보안 메뉴에서 2단계 인증(2FA) 활성화" -ForegroundColor White
    Write-Host "   3) 스마트폰에 RustDesk 앱 설치(Android/iOS: https://rustdesk.com/download)" -ForegroundColor White
    Write-Host "   4) 전원 관리 PWA에서 [🖥️ RustDesk 원격 연결]을 누르면 ID가 자동 전달되어 바로 연결됩니다!" -ForegroundColor White
    Write-Host "============================================================" -ForegroundColor Yellow
}
finally {
    Stop-Transcript | Out-Null
}
