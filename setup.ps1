# One command after `git clone` on Windows 10/11: installs everything and starts the dashboard. No admin needed.
#
#   git clone https://github.com/TranNguyenAnhKhoa/harness.git
#   cd harness
#   .\setup.bat   (or: powershell -ExecutionPolicy Bypass -File .\setup.ps1)
#
# Options: -WithOptional / --with-optional, -NoModel / --no-model, -Conda / --conda,
#          -NoAgentCheck / --no-agent-check, -NoStart / --no-start, -Port N / --port N
$ErrorActionPreference = "Stop"
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$Root = $PSScriptRoot
Set-Location $Root

$WithOptional = $false
$NoModel = $false
$ForceConda = $false
$AgentCheck = $true
$StartDash = $true
$Port = ""

# Parse both PowerShell (-NoModel) and bash-style (--no-model) arguments.
for ($i = 0; $i -lt $args.Count; $i++) {
    $a = "$($args[$i])"
    switch -Regex ($a) {
        '^(-WithOptional|--with-optional)$' { $WithOptional = $true; break }
        '^(-NoModel|--no-model)$'           { $NoModel = $true; break }
        '^(-Conda|--conda)$'                { $ForceConda = $true; break }
        '^(-NoAgentCheck|--no-agent-check)$'{ $AgentCheck = $false; break }
        '^(-NoStart|--no-start)$'           { $StartDash = $false; break }
        '^(-Port|--port)$' {
            if ($i + 1 -ge $args.Count) { throw "Thiếu giá trị cho $a" }
            $i++; $Port = "$($args[$i])"; break
        }
        '^(-h|--help|-Help|/\?)$' {
            Get-Content $PSCommandPath -TotalCount 8 | ForEach-Object { $_ -replace '^# ?', '' }
            exit 0
        }
        default { throw "Tham số lạ: $a (xem .\setup.bat --help)" }
    }
}

# Load .env if present
if (Test-Path "$Root\.env") {
    Get-Content "$Root\.env" -Encoding UTF8 | ForEach-Object {
        $line = $_.Trim()
        if ($line -and -not $line.StartsWith('#') -and $line -match '^([^=]+)=(.*)$') {
            $val = $matches[2].Trim().Trim('"').Trim("'")
            [Environment]::SetEnvironmentVariable($matches[1].Trim(), $val, "Process")
        }
    }
}
if (-not $Port) { $Port = if ($env:HARNESS_PORT) { $env:HARNESS_PORT } else { "8790" } }
if ($Port -notmatch '^\d+$') { throw "--port phải là số" }
$env:HARNESS_PORT = $Port
$env:PYTHONUTF8 = "1"
$env:PYTHONIOENCODING = "utf-8"

$Started = Get-Date
$Warnings = [System.Collections.Generic.List[string]]::new()
function Say($msg)  { Write-Host "`n== $msg" -ForegroundColor White }
function Warn($msg) { Write-Host $msg -ForegroundColor Yellow }

function Test-PythonOk($exe, [string[]]$prefix = @()) {
    try {
        $allArgs = $prefix + @("-c", "import sys, venv, ensurepip; sys.exit(0 if (3, 10) <= sys.version_info[:2] <= (3, 13) else 1)")
        & $exe @allArgs *> $null
        return ($LASTEXITCODE -eq 0)
    } catch {
        return $false
    }
}

function Test-FfmpegOk($ffmpegBin, $ffprobeBin) {
    if (-not (Test-Path $ffmpegBin) -or -not (Test-Path $ffprobeBin)) { return $false }
    try {
        $conf = (& $ffmpegBin -hide_banner -buildconf 2>$null) -join "`n"
        return ($conf -match 'enable-libx264' -and $conf -match 'enable-libass' -and $conf -match 'enable-libmp3lame')
    } catch {
        return $false
    }
}

function Get-File($url, $dest) {
    $parent = Split-Path -Parent $dest
    if ($parent) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
    $ProgressPreference = 'SilentlyContinue'
    Invoke-WebRequest -Uri $url -OutFile $dest -UseBasicParsing
}

# ---- 1. Python + FFmpeg -----------------------------------------------------------------------------
Say "1/6 Python và FFmpeg"
$Py = ""
$CondaEnv = "$Root\.tools\conda"

if (-not $ForceConda) {
    if (Get-Command py -ErrorAction SilentlyContinue) {
        foreach ($ver in @("-3.12", "-3.11", "-3.13", "-3.10")) {
            if (Test-PythonOk "py" @($ver)) {
                $Py = (& py $ver -c "import sys; print(sys.executable)" 2>$null).Trim()
                if ($Py -and (Test-Path $Py)) { break }
            }
        }
    }
    if (-not $Py) {
        foreach ($cand in @("python", "python3")) {
            $cmd = Get-Command $cand -ErrorAction SilentlyContinue
            if ($cmd -and (Test-PythonOk $cmd.Source)) {
                $Py = $cmd.Source
                break
            }
        }
    }
}

if (-not $Py) {
    $CondaPy = "$CondaEnv\python.exe"
    if (-not (Test-PythonOk $CondaPy)) {
        Write-Host "Máy thiếu Python 3.10-3.13 (có venv): tạo môi trường riêng $CondaEnv (vài phút)"
        $Solver = ""
        foreach ($c in @("micromamba", "mamba", "conda", "$Root\.tools\bin\micromamba.exe")) {
            $found = Get-Command $c -ErrorAction SilentlyContinue
            if ($found) { $Solver = $found.Source; break }
            if (Test-Path $c) { $Solver = $c; break }
        }
        if (-not $Solver) {
            if ([Environment]::Is64BitOperatingSystem -eq $false) {
                throw "Chỉ hỗ trợ Windows 64-bit."
            }
            Write-Host "Tải micromamba (win-64) vào .tools\bin"
            $TarFile = "$Root\.tools\micromamba.tar.bz2"
            $ExtractTmp = "$Root\.tools\mm_tmp"
            Get-File "https://micro.mamba.pm/api/micromamba/win-64/latest" $TarFile
            New-Item -ItemType Directory -Force -Path "$Root\.tools\bin", $ExtractTmp | Out-Null
            & tar.exe -xf $TarFile -C $ExtractTmp
            if ($LASTEXITCODE -ne 0) { throw "Không giải nén được micromamba.tar.bz2" }
            $MmSrc = "$ExtractTmp\Library\bin\micromamba.exe"
            if (-not (Test-Path $MmSrc)) { $MmSrc = (Get-ChildItem -Path $ExtractTmp -Filter "micromamba.exe" -Recurse | Select-Object -First 1).FullName }
            Move-Item -Force $MmSrc "$Root\.tools\bin\micromamba.exe"
            Remove-Item -Recurse -Force $ExtractTmp, $TarFile -ErrorAction SilentlyContinue
            $Solver = "$Root\.tools\bin\micromamba.exe"
        }
        $env:MAMBA_ROOT_PREFIX = "$Root\.tools\mamba-root"
        & $Solver create -y -q -p $CondaEnv -c conda-forge --override-channels python=3.11
        if ($LASTEXITCODE -ne 0 -or -not (Test-PythonOk $CondaPy)) {
            throw "Tạo môi trường Python trong $CondaEnv thất bại"
        }
    } else {
        Write-Host "Dùng lại Python trong $CondaEnv"
    }
    $Py = $CondaPy
}
Write-Host ("Python: $Py (" + (& $Py --version 2>&1) + ")")

$FfmpegBin = ""
$LocalFf = "$Root\.tools\ffmpeg\bin\ffmpeg.exe"
$LocalFp = "$Root\.tools\ffmpeg\bin\ffprobe.exe"
if (Test-FfmpegOk $LocalFf $LocalFp) {
    $FfmpegBin = $LocalFf
} elseif (-not $ForceConda) {
    $SysFf = Get-Command ffmpeg -ErrorAction SilentlyContinue
    $SysFp = Get-Command ffprobe -ErrorAction SilentlyContinue
    if ($SysFf -and $SysFp -and (Test-FfmpegOk $SysFf.Source $SysFp.Source)) {
        $FfmpegBin = $SysFf.Source
    }
}
if (-not $FfmpegBin) {
    Write-Host "Máy thiếu FFmpeg (libx264/libass/libmp3lame): tải bản dựng Windows vào .tools\ffmpeg"
    $FfZip = "$Root\.tools\ffmpeg.zip"
    $FfTmp = "$Root\.tools\ff_tmp"
    Get-File "https://www.gyan.dev/ffmpeg/builds/ffmpeg-release-essentials.zip" $FfZip
    if (Test-Path $FfTmp) { Remove-Item -Recurse -Force $FfTmp }
    Expand-Archive -Path $FfZip -DestinationPath $FfTmp -Force
    $BinDir = (Get-ChildItem -Path $FfTmp -Filter "ffmpeg.exe" -Recurse | Select-Object -First 1).Directory.FullName
    New-Item -ItemType Directory -Force -Path "$Root\.tools\ffmpeg\bin" | Out-Null
    Copy-Item -Force "$BinDir\*" "$Root\.tools\ffmpeg\bin\"
    Remove-Item -Recurse -Force $FfTmp, $FfZip -ErrorAction SilentlyContinue
    if (-not (Test-FfmpegOk $LocalFf $LocalFp)) {
        throw "FFmpeg tải về thiếu libx264/libass/libmp3lame"
    }
    $FfmpegBin = $LocalFf
}
Write-Host "FFmpeg: $FfmpegBin"

# ---- 2. .venv ---------------------------------------------------------------------------------------
Say "2/6 Môi trường Python .venv"
$VenvPy = "$Root\.venv\Scripts\python.exe"
if ((Test-Path $VenvPy) -and -not (Test-PythonOk $VenvPy)) {
    Write-Host ".venv cũ dùng Python không hỗ trợ: tạo lại"
    Remove-Item -Recurse -Force "$Root\.venv"
}
if (-not (Test-Path $VenvPy)) {
    & $Py -m venv "$Root\.venv"
    if ($LASTEXITCODE -ne 0) { throw "Không tạo được .venv" }
}
& $VenvPy -m pip install -q --disable-pip-version-check --upgrade pip
& $VenvPy -m pip install -q --disable-pip-version-check -r "$Root\requirements.txt"
if ($LASTEXITCODE -ne 0) { throw "Cài requirements.txt thất bại" }
if ($WithOptional) {
    & $VenvPy -m pip install -q --disable-pip-version-check -r "$Root\requirements-optional.txt"
    if ($LASTEXITCODE -ne 0) { throw "Cài requirements-optional.txt thất bại" }
}
& $VenvPy -m pip check
if ($LASTEXITCODE -ne 0) { throw "pip check báo lỗi xung đột gói" }

# ---- 3. model ---------------------------------------------------------------------------------------
Say "3/6 Model ZeroTTS"
if ($NoModel) {
    Write-Host "Bỏ qua (--no-model)"
} else {
    & $VenvPy -m harness.setup_model
    if ($LASTEXITCODE -ne 0) { throw "Tải model ZeroTTS thất bại" }
}

# ---- 4. self-check ----------------------------------------------------------------------------------
Say "4/6 Kiểm tra môi trường"
New-Item -ItemType Directory -Force -Path "$Root\jobs", "$Root\media" | Out-Null
& $VenvPy -m harness.monitor.asciify --check
if ($LASTEXITCODE -ne 0) { throw "Kiểm tra index.html ASCII thất bại" }
& $VenvPy -m harness doctor
if ($LASTEXITCODE -ne 0) { $Warnings.Add("Còn mục THIẾU ở bước 4 (.\run.bat doctor)") }

# ---- 5. agent ---------------------------------------------------------------------------------------
Say "5/6 Agent agy (READ/WRITE)"
$AgyCmd = Get-Command agy -ErrorAction SilentlyContinue
if (-not $AgyCmd) {
    foreach ($ext in @(".exe", ".cmd", ".bat")) {
        if (Test-Path "$Root\.tools\bin\agy$ext") { $AgyCmd = @{ Source = "$Root\.tools\bin\agy$ext" }; break }
    }
}
if (-not $AgyCmd) {
    Warn "Chưa có lệnh agy trên PATH. Cài Antigravity CLI, chạy 'agy' một lần để đăng nhập, rồi chạy lại .\setup.bat."
    $Warnings.Add("Chưa có agy: READ/WRITE sẽ lỗi cho tới khi cài và đăng nhập (hoặc chọn claude/codex/manual trên dashboard)")
} elseif (-not $AgentCheck) {
    Write-Host "agy: $($AgyCmd.Source) (bỏ qua kiểm tra đăng nhập)"
} else {
    Write-Host "agy: $($AgyCmd.Source). Thử một lệnh rất ngắn để kiểm tra đăng nhập..."
    try {
        Push-Location "$Root\media"
        $pinfo = New-Object System.Diagnostics.ProcessStartInfo
        $pinfo.FileName = $AgyCmd.Source
        $pinfo.Arguments = '-p "Reply with the single word OK." --output-format stream-json'
        $pinfo.WorkingDirectory = "$Root\media"
        $pinfo.RedirectStandardOutput = $true
        $pinfo.RedirectStandardError = $true
        $pinfo.UseShellExecute = $false
        $pinfo.CreateNoWindow = $true
        $proc = [System.Diagnostics.Process]::Start($pinfo)
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        if (-not $proc.WaitForExit(120000)) {
            $proc.Kill()
            Warn "agy quá thời gian chờ (120s)."
            $Warnings.Add("agy chưa chạy được ở chế độ nền")
        } else {
            $probeOut = $outTask.Result + "`n" + $errTask.Result
            if ($probeOut -match '"status":"SUCCESS"') {
                Write-Host "agy đã đăng nhập, chạy được ở chế độ nền."
            } else {
                Warn "agy chưa chạy được ở chế độ nền. Chạy 'agy' (tương tác) một lần để đăng nhập, rồi chạy lại .\setup.bat."
                $Warnings.Add("agy chưa đăng nhập được: READ/WRITE sẽ lỗi")
            }
        }
    } finally {
        Pop-Location
    }
}

# ---- 6. dashboard -----------------------------------------------------------------------------------
Say "6/6 Dashboard"
$Url = "http://127.0.0.1:$Port/"
if (-not $StartDash) {
    Write-Host "Bỏ qua (--no-start). Bật bằng: .\start.bat  hoặc  .\service.bat install"
} else {
    & "$Root\service.ps1" install
    $ok = $false
    for ($i = 0; $i -lt 20; $i++) {
        try {
            $resp = Invoke-WebRequest -Uri "${Url}api/overview" -TimeoutSec 2 -UseBasicParsing
            if ($resp.StatusCode -eq 200) { $ok = $true; break }
        } catch {}
        Start-Sleep -Milliseconds 500
    }
    if ($ok) {
        Write-Host "Dashboard đang chạy: $Url"
        try { Start-Process $Url | Out-Null } catch {}
    } else {
        Warn "Dashboard chưa trả lời ở $Url`: xem .\service.bat logs (cổng $Port bận? chạy lại với --port <số khác>)"
        $Warnings.Add("Dashboard chưa lên")
    }
}

$Elapsed = [int]((Get-Date) - $Started).TotalSeconds
Say "Xong sau ${Elapsed}s"
foreach ($w in $Warnings) { Warn "- $w" }
Write-Host @"

Mở dashboard: $Url
Tạo job: nút "+ Job mới" trên dashboard, hoặc .\run.bat new <ten-job> C:\duong\dan\phim.mp4
Dashboard chạy nền: .\service.bat status | logs | restart | stop
"@
