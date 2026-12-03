$ErrorActionPreference = "Stop"

$source = Join-Path $PSScriptRoot "com.krstock.streamdock.sdPlugin"
$targetDir = Join-Path $env:APPDATA "HotSpot\StreamDock\plugins"
$dest = Join-Path $targetDir "com.krstock.streamdock.sdPlugin"
$legacyDest = Join-Path $targetDir "com.antigravity.krstock.sdPlugin"
$taskName = "MiraboxKRStockRelay"

function Stop-RelayProcesses {
    # 0) 기존 작업 스케줄러 실행 중지
    try {
        Stop-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
    } catch {}

    $pidsToKill = New-Object System.Collections.Generic.HashSet[int]

    # 1) 포트 18765 점유 프로세스 탐색 (Get-NetTCPConnection)
    try {
        $conns = Get-NetTCPConnection -LocalPort 18765 -State Listen -ErrorAction SilentlyContinue
        foreach ($c in $conns) {
            if ($c.OwningProcess -gt 0 -and $c.OwningProcess -ne $PID) {
                [void]$pidsToKill.Add([int]$c.OwningProcess)
            }
        }
    } catch {}

    # 2) netstat 폴백으로 포트 18765 점유 프로세스 탐색
    try {
        $lines = netstat -ano | Select-String ":18765\s+.*LISTENING\s+(\d+)$"
        foreach ($m in $lines) {
            $procId = [int]$m.Matches[0].Groups[1].Value
            if ($procId -gt 0 -and $procId -ne $PID) {
                [void]$pidsToKill.Add($procId)
            }
        }
    } catch {}

    # 3) 명령줄 기반 기존 릴레이(powershell / pwsh / wscript) 탐색
    try {
        $procs = Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe' OR Name = 'pwsh.exe' OR Name = 'wscript.exe'" -ErrorAction SilentlyContinue
        foreach ($p in $procs) {
            if ($p.ProcessId -ne $PID -and ($p.CommandLine -like "*local-relay.ps1*" -or $p.CommandLine -like "*start-relay.vbs*")) {
                [void]$pidsToKill.Add([int]$p.ProcessId)
            }
        }
    } catch {}

    foreach ($procId in $pidsToKill) {
        try {
            Write-Host "Stopping existing relay process (PID: $procId)..." -ForegroundColor Yellow
            Stop-Process -Id $procId -Force -ErrorAction SilentlyContinue
        } catch {}
    }

    if ($pidsToKill.Count -gt 0) {
        Start-Sleep -Milliseconds 800
    }
}

function Remove-DirWithRetry {
    param(
        [string]$Path,
        [int]$MaxRetries = 5
    )
    if (-not (Test-Path $Path)) { return $true }
    for ($i = 1; $i -le $MaxRetries; $i++) {
        try {
            Remove-Item -Path $Path -Recurse -Force -ErrorAction Stop
            return $true
        } catch {
            if ($i -eq $MaxRetries) {
                return $false
            }
            Start-Sleep -Milliseconds 500
        }
    }
    return $false
}

# 1. 기존 릴레이 프로세스(포트 18765 포함) 자동 종료
Stop-RelayProcesses

# 2. 구버전 시작프로그램 VBS 바로가기 정리 (작업 스케줄러로 완전 대체)
$startupDir = [Environment]::GetFolderPath("Startup")
$legacyShortcut = Join-Path $startupDir "MiraboxKRStockRelay.lnk"
if (Test-Path $legacyShortcut) {
    Remove-Item -Path $legacyShortcut -Force -ErrorAction SilentlyContinue
    Write-Host "Removed legacy Startup shortcut (replaced by Task Scheduler)." -ForegroundColor Yellow
}

# 3. 구버전 폴더 정리 및 새 플러그인 폴더 복사
if (-not (Test-Path $targetDir)) {
    New-Item -ItemType Directory -Path $targetDir -Force | Out-Null
}

if (Test-Path $legacyDest) {
    if (Remove-DirWithRetry -Path $legacyDest) {
        Write-Host "Removed legacy folder: $legacyDest" -ForegroundColor Yellow
    } else {
        Write-Host "[참고] 구버전 폴더($legacyDest)가 Stream Dock에서 사용 중이라 건너뛰고 설치를 계속합니다." -ForegroundColor Yellow
    }
}

if (Test-Path $dest) {
    if (-not (Remove-DirWithRetry -Path $dest)) {
        Write-Host "[오류] 기존 플러그인 폴더가 사용 중입니다. 트레이에서 Mirabox Stream Dock을 완전히 종료한 뒤 다시 실행해 주세요." -ForegroundColor Red
        exit 1
    }
}

Copy-Item -Path $source -Destination $dest -Recurse -Force
Write-Host "Installed plugin to: $dest" -ForegroundColor Green

# 4. Windows 작업 스케줄러 등록 (로그인 시 실행 + 5분 주기 자동 감시, VBS 미사용)
$relayPs1 = Join-Path $dest "relay\local-relay.ps1"
$currentUser = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
$psArgs = "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$relayPs1`""
$taskRegistered = $false

try {
    $action = New-ScheduledTaskAction -Execute "powershell.exe" -Argument $psArgs -WorkingDirectory $env:TEMP
    $triggerLogon = New-ScheduledTaskTrigger -AtLogOn -User $currentUser
    $triggerRepeat = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 5)
    $settings = New-ScheduledTaskSettingsSet `
        -AllowStartIfOnBatteries `
        -DontStopIfGoingOnBatteries `
        -StartWhenAvailable `
        -MultipleInstances IgnoreNew `
        -ExecutionTimeLimit ([TimeSpan]::Zero) `
        -RestartCount 3 `
        -RestartInterval (New-TimeSpan -Minutes 1)
    $principal = New-ScheduledTaskPrincipal -UserId $currentUser -LogonType Interactive -RunLevel Limited

    Register-ScheduledTask `
        -TaskName $taskName `
        -Action $action `
        -Trigger @($triggerLogon, $triggerRepeat) `
        -Settings $settings `
        -Principal $principal `
        -Description "Mirabox KR/Global Stock & Macro Local Realtime Relay (Auto-Watchdog)" `
        -Force | Out-Null

    $taskRegistered = $true
    Write-Host "Registered Task Scheduler watchdog: $taskName (AtLogOn + Every 5 min, No VBS)" -ForegroundColor Green
} catch {
    Write-Host "[참고] PowerShell 작업 스케줄러 등록 실패 ($($_.Exception.Message)). schtasks로 대체 시도합니다..." -ForegroundColor Yellow
    try {
        $trCmd = "powershell.exe $psArgs"
        & schtasks.exe /Create /TN $taskName /SC MINUTE /MO 5 /TR $trCmd /F | Out-Null
        if ($LASTEXITCODE -eq 0) {
            $taskRegistered = $true
            Write-Host "Registered Task Scheduler via schtasks: $taskName (Every 5 min)" -ForegroundColor Green
        }
    } catch {}
}

# 5. 로컬 릴레이 즉시 실행 및 상태 확인
if ($taskRegistered) {
    try {
        Start-ScheduledTask -TaskName $taskName -ErrorAction Stop
    } catch {
        Start-Process "powershell.exe" -ArgumentList $psArgs -WindowStyle Hidden -WorkingDirectory $env:TEMP
    }
} else {
    Start-Process "powershell.exe" -ArgumentList $psArgs -WindowStyle Hidden -WorkingDirectory $env:TEMP
}

$running = $false
for ($i = 1; $i -le 8; $i++) {
    Start-Sleep -Milliseconds 500
    try {
        $health = Invoke-RestMethod -Uri "http://127.0.0.1:18765/health" -TimeoutSec 2
        if ($health.ok) {
            Write-Host "Local realtime relay (v$($health.version)) is RUNNING on http://127.0.0.1:18765" -ForegroundColor Cyan
            Write-Host "Relay log file: $env:TEMP\krstock-relay.log" -ForegroundColor DarkGray
            $running = $true
            break
        }
    } catch {}
}

if (-not $running) {
    Write-Host "[참고] 로컬 릴레이 시작 대기 중입니다. 로그($env:TEMP\krstock-relay.log)를 확인하거나 방화벽 알림을 허용해 주세요." -ForegroundColor Yellow
}

Write-Host "Please restart Mirabox Stream Dock to load the plugin." -ForegroundColor Cyan
