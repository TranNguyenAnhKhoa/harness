# Run the dashboard in the background on Windows.
#   .\service.bat install | start | stop | restart | status | logs [-Follow] | uninstall
param(
    [Parameter(Position = 0)] [string]$Action = "",
    [switch]$Follow
)

$ErrorActionPreference = "Stop"
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$Root = $PSScriptRoot
$TaskName = "ReviewHarnessDashboard"
$RunDir = "$Root\.run"
$PidFile = "$RunDir\review-harness.pid"
$LogFile = "$RunDir\review-harness.log"
$ErrFile = "$RunDir\review-harness.err.log"
$Python = "$Root\.venv\Scripts\python.exe"

if (-not (Test-Path $Python)) {
    Write-Error "Thiếu .venv: chạy .\setup.bat"
    exit 2
}

if (Test-Path "$Root\.env") {
    Get-Content "$Root\.env" -Encoding UTF8 | ForEach-Object {
        $line = $_.Trim()
        if ($line -and -not $line.StartsWith('#') -and $line -match '^([^=]+)=(.*)$') {
            $val = $matches[2].Trim().Trim('"').Trim("'")
            [Environment]::SetEnvironmentVariable($matches[1].Trim(), $val, "Process")
        }
    }
}

$Port = if ($env:HARNESS_PORT) { $env:HARNESS_PORT } else { "8790" }
$HostAddr = if ($env:HARNESS_HOST) { $env:HARNESS_HOST } else { "127.0.0.1" }
if ($Port -notmatch '^\d+$') { throw "HARNESS_PORT phải là số" }
$env:PYTHONPATH = if ($env:PYTHONPATH) { "$Root;$env:PYTHONPATH" } else { $Root }
$env:PYTHONUNBUFFERED = "1"
$env:PYTHONUTF8 = "1"
$env:PYTHONIOENCODING = "utf-8"

function Get-AlivePid {
    if (-not (Test-Path $PidFile)) { return $null }
    $raw = (Get-Content $PidFile -ErrorAction SilentlyContinue | Select-Object -First 1)
    if (-not $raw -or $raw.Trim() -notmatch '^\d+$') { return $null }
    $pidNum = [int]$raw.Trim()
    $proc = Get-Process -Id $pidNum -ErrorAction SilentlyContinue
    if (-not $proc) { return $null }
    try {
        $cmd = (Get-CimInstance Win32_Process -Filter "ProcessId=$pidNum" -ErrorAction SilentlyContinue).CommandLine
        if ($cmd -and ($cmd -notmatch 'harness' -or $cmd -notmatch 'serve')) { return $null }
    } catch {}
    return $pidNum
}

function Start-Bg {
    New-Item -ItemType Directory -Force -Path $RunDir | Out-Null
    $alive = Get-AlivePid
    if ($alive) {
        Write-Host "Đang chạy (pid $alive) tại http://${HostAddr}:$Port/"
        return
    }
    $proc = Start-Process -FilePath $Python `
        -ArgumentList @("-m", "harness", "serve", "--host", $HostAddr, "--port", $Port, "--no-browser") `
        -WorkingDirectory $Root -WindowStyle Hidden `
        -RedirectStandardOutput $LogFile -RedirectStandardError $ErrFile -PassThru
    Set-Content -Path $PidFile -Value $proc.Id -Encoding ascii
    Start-Sleep -Seconds 1
    if (Get-AlivePid) {
        Write-Host "Đang chạy nền (pid $($proc.Id)) tại http://${HostAddr}:$Port/, log $LogFile"
    } else {
        Write-Error "Không khởi động được, xem $LogFile và $ErrFile"
        if (Test-Path $ErrFile) { Get-Content $ErrFile -Tail 10 | Write-Host }
        exit 1
    }
}

function Stop-Bg {
    $alive = Get-AlivePid
    if ($alive) {
        Stop-Process -Id $alive -Force -ErrorAction SilentlyContinue
        Remove-Item -Force $PidFile -ErrorAction SilentlyContinue
        Write-Host "Đã dừng (pid $alive)"
    } else {
        Remove-Item -Force $PidFile -ErrorAction SilentlyContinue
        Write-Host "Không chạy"
    }
}

switch ($Action) {
    "install" {
        Stop-Bg | Out-Null
        Start-Bg
        try {
            $taskAction = New-ScheduledTaskAction -Execute "powershell.exe" `
                -Argument "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$Root\service.ps1`" start" `
                -WorkingDirectory $Root
            $taskTrigger = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
            Register-ScheduledTask -TaskName $TaskName -Action $taskAction -Trigger $taskTrigger -Force | Out-Null
            Write-Host "Đã đăng ký Scheduled Task '$TaskName' (tự bật khi đăng nhập Windows)"
        } catch {
            Write-Host "Chạy nền xong (không đăng ký được tự khởi động: chạy .\service.bat start sau khi reboot)"
        }
    }
    "start"     { Start-Bg }
    "stop"      { Stop-Bg }
    "restart"   { Stop-Bg; Start-Bg }
    "status"    {
        $alive = Get-AlivePid
        if ($alive) { Write-Host "Đang chạy (pid $alive) http://${HostAddr}:$Port/" }
        else { Write-Host "Không chạy" }
    }
    "logs" {
        if ($Follow) {
            if (Test-Path $LogFile) { Get-Content $LogFile -Tail 50 -Wait }
            else { Write-Host "Chưa có log ($LogFile)" }
        } else {
            if (Test-Path $LogFile) { Get-Content $LogFile -Tail 100 }
            if (Test-Path $ErrFile) { Get-Content $ErrFile -Tail 50 }
        }
    }
    "uninstall" {
        try { Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue } catch {}
        Stop-Bg
        Write-Host "Đã gỡ Scheduled Task (nếu có)"
    }
    default {
        Write-Host "Dùng: .\service.bat install | start | stop | restart | status | logs [-Follow] | uninstall"
        exit 2
    }
}
