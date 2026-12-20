<#
.SYNOPSIS
    tunnel-config.json 설정에 따라 cloudflared(Quick Tunnel 또는 Named Tunnel)를 상시 실행합니다.
    Quick Tunnel 사용 시 발급된 HTTPS 주소를 logs\cloudflare-tunnel-url.txt에 저장하고, 선택적 웹훅 알림을 전송합니다.
#>
$ErrorActionPreference = 'Continue'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch {}

$projectRoot = Split-Path -Parent $PSScriptRoot
$configPath = Join-Path $projectRoot "tunnel-config.json"
$logDir = Join-Path $projectRoot "logs"
$logPath = Join-Path $logDir "cloudflare-tunnel.log"
$urlFilePath = Join-Path $logDir "cloudflare-tunnel-url.txt"
$defaultPwaBaseUrl = "https://wjsrlfdnd-gif.github.io/pc-remote-power/"
$maxLogBytes = 2 * 1024 * 1024

if (-not (Test-Path $logDir)) {
    New-Item -ItemType Directory -Path $logDir -Force | Out-Null
}

function Rotate-TunnelLogIfNeeded {
    try {
        if ((Test-Path $logPath) -and ((Get-Item $logPath).Length -gt $maxLogBytes)) {
            Copy-Item -Path $logPath -Destination "$logPath.old" -Force
            Set-Content -Path $logPath -Value "" -Encoding UTF8
        }
    }
    catch {}
}

function Write-TunnelLog {
    param([string]$Message)
    Rotate-TunnelLogIfNeeded
    $line = "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] $Message"
    Add-Content -Path $logPath -Value $line -Encoding UTF8
}

function Find-CloudflaredExe {
    param([string]$ConfiguredPath)
    $candidates = @()
    if (-not [string]::IsNullOrWhiteSpace($ConfiguredPath)) { $candidates += $ConfiguredPath }
    $cmd = Get-Command cloudflared.exe -ErrorAction SilentlyContinue
    if ($cmd) { $candidates += $cmd.Source }
    $candidates += @(
        (Join-Path $projectRoot "tools\cloudflared.exe"),
        "C:\Program Files (x86)\cloudflared\cloudflared.exe",
        "C:\Program Files\cloudflared\cloudflared.exe"
    )
    foreach ($c in $candidates) {
        if (-not [string]::IsNullOrWhiteSpace($c) -and (Test-Path $c)) {
            return $c
        }
    }
    return $null
}

function Send-TunnelWebhook {
    param([string]$WebhookUrl, [string]$PcName, [string]$PublicUrl, [string]$PwaLink)
    if ([string]::IsNullOrWhiteSpace($WebhookUrl)) { return }
    try {
        $lower = $WebhookUrl.ToLowerInvariant()
        if ($lower -like "*discord.com/api/webhooks/*" -or $lower -like "*discordapp.com/api/webhooks/*") {
            $body = @{
                content = "⚡ **$PcName 원격 전원 터널 연결 완료 (VPN 불필요)**`n• 서버 주소: $PublicUrl`n• PWA 자동 설정 열기: $PwaLink"
            } | ConvertTo-Json -Compress
            Invoke-RestMethod -Uri $WebhookUrl -Method Post -ContentType "application/json; charset=utf-8" -Body ([System.Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec 8 | Out-Null
        }
        else {
            $asciiName = ($PcName -replace '[^\x20-\x7E]', '').Trim()
            if ([string]::IsNullOrWhiteSpace($asciiName)) { $asciiName = "PC" }
            $bodyText = "$PcName 원격 전원 터널이 시작되었습니다.`n서버 주소: $PublicUrl`nPWA 열기: $PwaLink"
            Invoke-RestMethod -Uri $WebhookUrl -Method Post -Headers @{ Title = "$asciiName Remote Power"; Click = $PwaLink } -ContentType "text/plain; charset=utf-8" -Body ([System.Text.Encoding]::UTF8.GetBytes($bodyText)) -TimeoutSec 8 | Out-Null
        }
        Write-TunnelLog "[알림 전송 완료] $PublicUrl"
    }
    catch {
        Write-TunnelLog "[알림 전송 실패] $($_.Exception.Message)"
    }
}

function Get-SyncTopic {
    param([string]$ApiToken)
    if ([string]::IsNullOrWhiteSpace($ApiToken)) { return "" }
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes("pcrp-sync:" + $ApiToken.Trim())
        $hash = $sha.ComputeHash($bytes)
        $hex = ([System.BitConverter]::ToString($hash) -replace '-', '').ToLowerInvariant()
        return "pcrp-" + $hex.Substring(0, 24)
    }
    finally {
        $sha.Dispose()
    }
}

function Publish-SyncUrl {
    param([string]$SyncTopic, [string]$PublicUrl, [string]$PcName)
    if ([string]::IsNullOrWhiteSpace($SyncTopic) -or [string]::IsNullOrWhiteSpace($PublicUrl)) { return }
    try {
        $payload = @{
            serverUrl = $PublicUrl
            pcName = $PcName
            mode = "direct"
            ts = [int]([DateTimeOffset]::UtcNow.ToUnixTimeSeconds())
        } | ConvertTo-Json -Compress
        Invoke-RestMethod -Uri "https://ntfy.sh/$SyncTopic" -Method Post -ContentType "text/plain; charset=utf-8" -Body ([System.Text.Encoding]::UTF8.GetBytes($payload)) -TimeoutSec 8 | Out-Null
        Write-TunnelLog "[주소 자동 동기화 완료] $SyncTopic -> $PublicUrl"
    }
    catch {
        Write-TunnelLog "[주소 자동 동기화 실패] $($_.Exception.Message)"
    }
}

if (-not (Test-Path $configPath)) {
    Write-TunnelLog "[오류] tunnel-config.json을 찾을 수 없습니다: $configPath"
    exit 1
}

$webConfigPath = Join-Path $projectRoot "web-config.json"
$apiToken = ""
if (Test-Path $webConfigPath) {
    try {
        $wcfg = Get-Content -Path $webConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($wcfg.ApiToken) { $apiToken = $wcfg.ApiToken.ToString().Trim() }
    } catch {}
}
$syncTopic = Get-SyncTopic -ApiToken $apiToken

$cfg = Get-Content -Path $configPath -Raw -Encoding UTF8 | ConvertFrom-Json
$mode = if ($cfg.TunnelMode) { $cfg.TunnelMode.ToString().Trim().ToLowerInvariant() } else { "quick" }
$port = if ($cfg.TargetPort) { [int]$cfg.TargetPort } else { 18080 }
$pcName = if ($cfg.PcDisplayName) { $cfg.PcDisplayName.ToString().Trim() } else { $env:COMPUTERNAME }
$token = if ($cfg.TunnelToken) { $cfg.TunnelToken.ToString().Trim() } else { "" }
$publicUrl = if ($cfg.PublicUrl) { $cfg.PublicUrl.ToString().Trim().TrimEnd('/') } else { "" }
$webhookUrl = if ($cfg.NotifyWebhookUrl) { $cfg.NotifyWebhookUrl.ToString().Trim() } else { "" }
$pwaBaseUrl = if ($cfg.PwaBaseUrl -and -not [string]::IsNullOrWhiteSpace($cfg.PwaBaseUrl.ToString())) { $cfg.PwaBaseUrl.ToString().Trim() } else { $defaultPwaBaseUrl }

$cfExe = Find-CloudflaredExe -ConfiguredPath $cfg.CloudflaredPath
if (-not $cfExe) {
    Write-TunnelLog "[오류] cloudflared.exe를 찾을 수 없습니다."
    exit 1
}

if ($mode -eq "token") {
    if ([string]::IsNullOrWhiteSpace($token)) {
        Write-TunnelLog "[오류] Named Tunnel 토큰이 비어 있습니다."
        exit 1
    }
    if (-not [string]::IsNullOrWhiteSpace($publicUrl)) {
        $pwaLink = "${pwaBaseUrl}?server=$([Uri]::EscapeDataString($publicUrl))&mode=direct&name=$([Uri]::EscapeDataString($pcName))"
        [System.IO.File]::WriteAllText($urlFilePath, "$publicUrl`r`n$pwaLink`r`n", (New-Object System.Text.UTF8Encoding($false)))
    }
    while ($true) {
        Rotate-TunnelLogIfNeeded
        Write-TunnelLog "Named Tunnel 시작: $cfExe"
        & $cfExe tunnel --no-autoupdate run --token $token *>> $logPath
        $exitCode = $LASTEXITCODE
        Write-TunnelLog "[경고] Named Tunnel 종료(코드 $exitCode) — 5초 후 자동 재연결합니다..."
        Start-Sleep -Seconds 5
    }
}

$lastUrl = ""
$regex = [regex]'https://[a-z0-9-]+\.trycloudflare\.com'

while ($true) {
    Rotate-TunnelLogIfNeeded
    Write-TunnelLog "Quick Tunnel 시작: http://127.0.0.1:$port"

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $cfExe
    $psi.Arguments = "tunnel --no-autoupdate --url http://127.0.0.1:$port"
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi

    $outQueue = [System.Collections.Concurrent.ConcurrentQueue[string]]::new()
    $outHandler = {
        param($sender, $eventArgs)
        if ($null -ne $eventArgs.Data) {
            $Event.MessageData.Enqueue($eventArgs.Data)
        }
    }
    $outSub = Register-ObjectEvent -InputObject $proc -EventName OutputDataReceived -Action $outHandler -MessageData $outQueue
    $errSub = Register-ObjectEvent -InputObject $proc -EventName ErrorDataReceived -Action $outHandler -MessageData $outQueue

    try {
        $null = $proc.Start()
        $proc.BeginOutputReadLine()
        $proc.BeginErrorReadLine()

        while (-not $proc.HasExited -or -not $outQueue.IsEmpty) {
            $line = $null
            if ($outQueue.TryDequeue([ref]$line)) {
                Rotate-TunnelLogIfNeeded
                Add-Content -Path $logPath -Value $line -Encoding UTF8
                $m = $regex.Match($line)
                if ($m.Success) {
                    $found = $m.Value.TrimEnd('/')
                    if ($found -ne $lastUrl) {
                        $lastUrl = $found
                        $pwaLink = "${pwaBaseUrl}?server=$([Uri]::EscapeDataString($found))&mode=direct&name=$([Uri]::EscapeDataString($pcName))"
                        if (-not [string]::IsNullOrWhiteSpace($syncTopic)) {
                            $pwaLink = "$pwaLink&sync=$([Uri]::EscapeDataString($syncTopic))"
                        }
                        [System.IO.File]::WriteAllText($urlFilePath, "$found`r`n$pwaLink`r`n", (New-Object System.Text.UTF8Encoding($false)))
                        Write-TunnelLog "[Quick Tunnel 준비 완료] $found"
                        Publish-SyncUrl -SyncTopic $syncTopic -PublicUrl $found -PcName $pcName
                        Send-TunnelWebhook -WebhookUrl $webhookUrl -PcName $pcName -PublicUrl $found -PwaLink $pwaLink
                    }
                }
            }
            else {
                Start-Sleep -Milliseconds 150
            }
        }
        $proc.WaitForExit()
        Write-TunnelLog "[경고] Quick Tunnel 종료(코드 $($proc.ExitCode)) — 5초 후 자동 재연결합니다..."
    }
    finally {
        Unregister-Event -SourceIdentifier $outSub.Name -ErrorAction SilentlyContinue
        Unregister-Event -SourceIdentifier $errSub.Name -ErrorAction SilentlyContinue
        Remove-Job -Id $outSub.Id -Force -ErrorAction SilentlyContinue
        Remove-Job -Id $errSub.Id -Force -ErrorAction SilentlyContinue
        if ($null -ne $proc) { $proc.Dispose() }
    }

    Start-Sleep -Seconds 5
}
