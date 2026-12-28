#Requires -Version 5.1
<#
.SYNOPSIS
  Native Windows PowerShell packer for OPD2513 12G+256G build firmware (Magisk root via adb).
.DESCRIPTION
  Pulls the 4 gen80200 GPU firmware blobs and FW_NT36536_HUAXING.img (from /vendor/firmware or /odm/firmware)
  read-only using `su -c cat` (binary-safe streaming), writes inputs/gpu-fw/ and inputs/touch-fw/ with
  SHA256SUMS.txt and manifest.json, and compresses them into opd2513-firmware.tar.gz with tar.exe.
  Never modifies anything on the tablet.
.PARAMETER OutFile
  Output tar.gz path. Default: opd2513-firmware.tar.gz in the current directory.
#>
param(
    [string]$OutFile = "opd2513-firmware.tar.gz"
)

$ErrorActionPreference = "Stop"

function Test-Root {
    $out = (& adb shell "su -c id" 2>$null) -join "`n"
    return ($out -match "uid=0")
}

function Invoke-AdbRootShell([string]$Cmd) {
    # Single quotes around $Cmd in device su -c '...' — caller avoids single quotes inside $Cmd.
    $out = (& adb shell "su -c '$Cmd'" 2>$null)
    if ($null -eq $out) { return "" }
    return (($out -join "`n") -replace "`r", "")
}

function Copy-RootFile([string]$Remote, [string]$LocalDst) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = "adb"
    $psi.Arguments = "exec-out `"su -c 'cat $Remote'`""
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    [void]$proc.Start()
    $fs = [System.IO.File]::Open($LocalDst, [System.IO.FileMode]::Create)
    try {
        $proc.StandardOutput.BaseStream.CopyTo($fs)
    } finally {
        $fs.Close()
    }
    $proc.WaitForExit(30000) | Out-Null
    if (-not $proc.HasExited) {
        $proc.Kill()
        throw "Timeout reading $Remote"
    }
}

$adbCmd = Get-Command adb -ErrorAction SilentlyContinue
if (-not $adbCmd) { throw "adb not found in PATH. Install Android SDK platform-tools first." }
$state = (& adb get-state 2>$null)
if ($state -ne "device") { throw "adb device is not in 'device' state (got: $state)." }

Write-Host "Checking Magisk root (allow the prompt on the tablet if it appears)..."
if (-not (Test-Root)) { throw "Root via 'su -c' is not available. Firmware files under /vendor and /odm require root." }

$tarCmd = Get-Command tar -ErrorAction SilentlyContinue
if (-not $tarCmd) { throw "tar.exe not found. Windows 10+ ships tar.exe in System32; run from a current PowerShell session." }

$work = Join-Path ([System.IO.Path]::GetTempPath()) ("opd-fw-" + [Guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Force -Path (Join-Path $work "inputs/gpu-fw"), (Join-Path $work "inputs/touch-fw") | Out-Null

$targets = @(
    @{ Name = "gen80200_gmu.bin";     Sub = "gpu-fw";   Cands = @("/vendor/firmware/gen80200_gmu.bin", "/odm/firmware/gen80200_gmu.bin") },
    @{ Name = "gen80200_sqe.fw";      Sub = "gpu-fw";   Cands = @("/vendor/firmware/gen80200_sqe.fw", "/odm/firmware/gen80200_sqe.fw") },
    @{ Name = "gen80200_aqe.fw";      Sub = "gpu-fw";   Cands = @("/vendor/firmware/gen80200_aqe.fw", "/odm/firmware/gen80200_aqe.fw") },
    @{ Name = "gen80200_zap.mbn";     Sub = "gpu-fw";   Cands = @("/vendor/firmware/gen80200_zap.mbn", "/odm/firmware/gen80200_zap.mbn") },
    @{ Name = "FW_NT36536_HUAXING.img"; Sub = "touch-fw"; Cands = @("/vendor/firmware/FW_NT36536_HUAXING.img", "/odm/firmware/FW_NT36536_HUAXING.img", "/vendor/odm/firmware/FW_NT36536_HUAXING.img", "/odm/firmware/tp/25926/FW_NT36536_HUAXING.img") }
)

$defaults = @{
    "gen80200_gmu.bin" = "259c6a9f3b59333da4d99a966dc313853b571989b35022464ceb38e9aaef4e8c"
    "gen80200_sqe.fw"  = "cc4d416207c3a3553d5def208c77abcd50d7cf7948a12045247160a6600e65a9"
    "gen80200_aqe.fw"  = "e5c3ac2a5e2faf3a240479caf17c4c8d41a33a52786022d2cba0e4de411003a1"
    "gen80200_zap.mbn" = "6b2a536c005678d8acb283030a4edf694f0eb15130e16c9e818b52651905200d"
}

try {
    $manifestFiles = New-Object System.Collections.Generic.List[object]
    $sumLines = New-Object System.Collections.Generic.List[string]

    foreach ($t in $targets) {
        $found = $null
        foreach ($cand in $t.Cands) {
            $check = Invoke-AdbRootShell ("[ -f " + $cand + " ] && echo yes || echo no").Trim()
            if ($check -eq "yes") { $found = $cand; break }
        }
        if (-not $found) {
            Write-Host "  [$($t.Name)] Not in standard paths, running read-only find under /vendor and /odm..."
            $hits = (Invoke-AdbRootShell ("find /odm /vendor -name " + $t.Name + " 2>/dev/null")) -split "`n"
            foreach ($h in $hits) {
                $hp = $h.Trim()
                if ($hp.Length -eq 0) { continue }
                $chk = Invoke-AdbRootShell ("[ -f " + $hp + " ] && echo yes || echo no").Trim()
                if ($chk -eq "yes") { $found = $hp; break }
            }
        }
        if (-not $found) { throw "Could not find $($t.Name) on the tablet." }

        $dst = Join-Path $work ("inputs/" + $t.Sub + "/" + $t.Name)
        Write-Host "  [$($t.Name)] Pulling $found"
        Copy-RootFile $found $dst
        $fi = Get-Item $dst
        if ($fi.Length -lt 256) { throw "$($t.Name) is only $($fi.Length) bytes; extraction failed (check root permission)." }
        $hash = (Get-FileHash -Algorithm SHA256 -Path $dst).Hash.ToLowerInvariant()
        $rel = "inputs/" + $t.Sub + "/" + $t.Name
        $sumLines.Add("$hash  $rel")
        $match = $null
        if ($defaults.ContainsKey($t.Name)) {
            $match = ($hash -eq $defaults[$t.Name])
            $tag = if ($match) { "matches bundled pin" } else { "DIFFERS from bundled pin (keep allow_fw_mismatch=true)" }
            Write-Host ("    sha256=" + $hash + " [" + $tag + "]")
        } else {
            Write-Host ("    sha256=" + $hash)
        }
        $manifestFiles.Add([pscustomobject]@{
            archive_path = $rel
            device_source = $found
            bytes = [int64]$fi.Length
            sha256 = $hash
            matches_bundled_default_pin = $match
        })
    }

    [System.IO.File]::WriteAllLines((Join-Path $work "SHA256SUMS.txt"), $sumLines, (New-Object System.Text.UTF8Encoding($false)))
    $model = ((& adb shell getprop ro.product.model 2>$null) -join "").Trim()
    $ota = ((& adb shell getprop ro.build.version.ota 2>$null) -join "").Trim()
    $fp = ((& adb shell getprop ro.build.fingerprint 2>$null) -join "").Trim()
    $manifest = [pscustomobject]@{
        device_model = $model
        ota_version = $ota
        fingerprint = $fp
        default_pins_from = "Lolip-Box OPD2513_16.0.7.202 reference unit"
        files = $manifestFiles.ToArray()
    }
    $json = $manifest | ConvertTo-Json -Depth 5
    [System.IO.File]::WriteAllText((Join-Path $work "manifest.json"), $json, (New-Object System.Text.UTF8Encoding($false)))

    $outFull = [System.IO.Path]::GetFullPath($OutFile)
    if (Test-Path $outFull) { Remove-Item $outFull -Force }
    & tar -czf $outFull -C $work .
    if ($LASTEXITCODE -ne 0) { throw "tar failed with exit code $LASTEXITCODE" }
    $outSize = (Get-Item $outFull).Length
    Write-Host ""
    Write-Host "Packed: $outFull ($outSize bytes)"
    Write-Host "Upload this file as opd2513-firmware.tar.gz to a Release in your private board GitHub repo (e.g. tag firmware-v1)."
    Write-Host "NEVER commit raw firmware files to git."
} finally {
    if (Test-Path $work) { Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue }
}
