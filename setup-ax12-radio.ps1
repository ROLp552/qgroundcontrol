# Prepares RadioMaster AX12 radios over USB (adb): installs our QGroundControl APK, gives the RadioMaster app
# the genuine radio (MCU) firmware file and checks that the radio's MCU runs it.
#
# Background:
# - The RadioMaster app updates the radio MCU from Download/0x00230226a.sfw, downloading it when missing.
#   On the "ExpressLRS TX Backpack" WiFi (captive, no internet) it saves the Backpack's web page under
#   that name instead and crashes decoding it on every start.
# - With an old MCU firmware, mixes changed in a newer RadioMaster app don't stick (e.g. CH5 source goes
#   back to SA): the app re-reads them from the MCU, which still uses the old format (A8, new is A9).
# Fix: delete .sfw files that are web pages (and the old block folder of that name), copy the genuine
# firmware file, then check the MCU format in the app's log. On A8 the user runs System -> Update Firmware
# in the RadioMaster app.
# Model files (*.rcm) in models\ next to this script are copied to Download, for the app's model Import.
#
# Requirements on each radio: Developer options -> USB debugging ON, connected to this PC with a data cable
# (top USB-C port), and "Allow USB debugging" accepted on the radio.
#
# Usage (from this folder):
#   powershell -ExecutionPolicy Bypass -File .\setup-ax12-radio.ps1
#   powershell -ExecutionPolicy Bypass -File .\setup-ax12-radio.ps1 -Apk C:\qgc-build\APK\QGroundControl-AX12-v10d-branding.apk
#   powershell -ExecutionPolicy Bypass -File .\setup-ax12-radio.ps1 -SkipInstall      # only the RadioMaster part
#   powershell -ExecutionPolicy Bypass -File .\setup-ax12-radio.ps1 -Once             # one radio, then exit
#
# Note: every AX12 reports the same adb serial (0123456789ABCDEF), so connect one radio at a time.
# Radios are told apart by their Android ID: a radio that was just prepared is not processed again.

param(
    [string]$Apk,       # default: the only .apk next to this script, else the build PC's APK
    [switch]$SkipInstall,
    [switch]$Once,      # process a single radio and exit
    [string]$Adb,       # default: platform-tools\adb.exe next to this script, else the build PC's SDK
    [string]$Firmware   # default: firmware\0x00230226a.sfw next to this script
)

$FirmwareName = '0x00230226a.sfw'

# Portable kit: a folder with this script, the .bat, one QGroundControl .apk, platform-tools\ and firmware\
if (-not $Apk) {
    $localApks = @(Get-ChildItem -Path $PSScriptRoot -Filter '*.apk' -File -ErrorAction SilentlyContinue)
    if ($localApks.Count -gt 1) { throw "More than one .apk next to the script, leave only one: $($localApks.Name -join ', ')" }
    $Apk = if ($localApks.Count -eq 1) { $localApks[0].FullName } else { 'C:\qgc-build\APK\QGroundControl-AX12-v10d-branding.apk' }
}
if (-not $Adb) {
    $localAdb = Join-Path $PSScriptRoot 'platform-tools\adb.exe'
    $Adb = if (Test-Path $localAdb) { $localAdb } else { 'C:\Android\Sdk\platform-tools\adb.exe' }
}
if (-not $Firmware) {
    $Firmware = Join-Path $PSScriptRoot "firmware\$FirmwareName"
}

# 'Continue': adb writes notices (e.g. "daemon not running; starting now") to stderr, which
# PowerShell 5.1 turns into terminating errors under 'Stop'. Real failures are checked explicitly.
$ErrorActionPreference = 'Continue'

$Download    = '/storage/emulated/0/Download'
$QgcPackage  = 'org.mavlink.qgroundcontrol'
$RmPackage   = 'com.Flyshark.RadioMasterAX'

if (-not (Test-Path $Adb)) { throw "adb not found: $Adb" }
if (-not $SkipInstall -and -not (Test-Path $Apk)) { throw "APK not found: $Apk (use -Apk or -SkipInstall)" }
if (-not (Test-Path $Firmware)) { throw "Radio firmware not found: $Firmware (use -Firmware)" }
$firmwareBytes = [System.IO.File]::ReadAllBytes($Firmware)
if (($firmwareBytes.Length -lt 10000) -or ([System.Text.Encoding]::ASCII.GetString($firmwareBytes, 0, 64) -match '<(!DOCTYPE|html)')) {
    throw "$Firmware is not a firmware file"
}
$FirmwareHash = (Get-FileHash $Firmware -Algorithm SHA256).Hash.ToLower()
if (-not $SkipInstall) { Write-Host "APK:      $Apk" }
Write-Host "Firmware: $Firmware"

# Start the adb server up front so its startup notice doesn't mix with the device list
& $Adb start-server 2>&1 | Out-Null

function Invoke-AdbShell([string]$serial, [string]$command) {
    # adb prints warnings on stderr that PowerShell 5.1 turns into errors, keep stdout only
    $output = & $Adb -s $serial shell $command 2>$null
    return ($output | Out-String).Trim()
}

function Wait-Radio {
    Write-Host "`nWaiting for a radio (USB debugging on, cable connected)..." -ForegroundColor Cyan
    while ($true) {
        $lines = (& $Adb devices 2>$null) | Select-Object -Skip 1 | Where-Object { $_ -match '\S' }
        $ready = @($lines | Where-Object { $_ -match '\tdevice$' })
        $unauthorized = @($lines | Where-Object { $_ -match '\tunauthorized$' })
        if ($ready.Count -gt 1) {
            Write-Host 'More than one radio is connected, leave only one.' -ForegroundColor Yellow
        } elseif ($ready.Count -eq 1) {
            return ($ready[0] -split '\t')[0]
        } elseif ($unauthorized.Count -gt 0) {
            Write-Host 'Accept "Allow USB debugging" on the radio screen...' -ForegroundColor Yellow
        }
        Start-Sleep -Seconds 2
    }
}

function Install-Qgc([string]$serial) {
    Write-Host "Installing $(Split-Path $Apk -Leaf) ..."
    $result = (& $Adb -s $serial install -r $Apk 2>&1 | Out-String).Trim()
    if ($result -match 'Success') {
        Write-Host '  QGroundControl installed' -ForegroundColor Green
        return $true
    }
    if ($result -match 'INSTALL_FAILED_UPDATE_INCOMPATIBLE') {
        Write-Host '  An incompatible QGroundControl is installed (e.g. RadioMaster''s build, other signature).' -ForegroundColor Yellow
        Write-Host '  Replacing it deletes its settings (comm links, etc.).' -ForegroundColor Yellow
        $answer = Read-Host '  Uninstall it and install ours? (y/N)'
        if ($answer -match '^[yYsS]') {
            & $Adb -s $serial uninstall $QgcPackage 2>$null | Out-Null
            $result = (& $Adb -s $serial install $Apk 2>&1 | Out-String).Trim()
            if ($result -match 'Success') {
                Write-Host '  QGroundControl installed' -ForegroundColor Green
                return $true
            }
        } else {
            Write-Host '  Skipped QGroundControl install' -ForegroundColor Yellow
            return $false
        }
    }
    Write-Host "  Install failed: $result" -ForegroundColor Red
    return $false
}

function Copy-RadioFirmwareFile([string]$serial) {
    Write-Host 'Checking the radio firmware file in Download...'
    $files = (Invoke-AdbShell $serial "ls -1 $Download 2>/dev/null") -split "`r?`n" | Where-Object { $_ -match '\.sfw$' }
    foreach ($name in $files) {
        $path = "$Download/$name"
        if ((Invoke-AdbShell $serial "[ -d '$path' ] && echo dir") -eq 'dir') {
            # Block folder from older versions of this script: it also kept the real firmware out
            Invoke-AdbShell $serial "rmdir '$path'" | Out-Null
            Write-Host "  Removed the old block folder $name"
            continue
        }
        $head = Invoke-AdbShell $serial "head -c 64 '$path'"
        if ($head -match '^\s*<(!DOCTYPE|html)') {
            Invoke-AdbShell $serial "rm -f '$path'" | Out-Null
            Write-Host "  Deleted $name (it was a web page, not firmware)" -ForegroundColor Green
        }
    }

    $target = "$Download/$FirmwareName"
    if ((Invoke-AdbShell $serial "[ -d '$target' ] && echo dir") -eq 'dir') {
        Write-Host "  $FirmwareName is a folder with files inside, remove it by hand" -ForegroundColor Red
        return $false
    }
    $hash = ((Invoke-AdbShell $serial "sha256sum '$target' 2>/dev/null") -split '\s+')[0]
    if ($hash -ne $FirmwareHash) {
        & $Adb -s $serial push $Firmware $target 2>&1 | Out-Null
        $hash = ((Invoke-AdbShell $serial "sha256sum '$target' 2>/dev/null") -split '\s+')[0]
    }
    if ($hash -eq $FirmwareHash) {
        Write-Host "  Genuine firmware file $FirmwareName in place" -ForegroundColor Green
        return $true
    }
    Write-Host "  Could not copy $FirmwareName to the radio" -ForegroundColor Red
    return $false
}

# Copies the model files (*.rcm in models\ next to this script) to the radio's Download folder, where the
# RadioMaster app's model management page imports them (Import). The app's own models are private to it.
function Copy-RadioModels([string]$serial) {
    $models = @(Get-ChildItem -Path (Join-Path $PSScriptRoot 'models') -Filter '*.rcm' -File -ErrorAction SilentlyContinue)
    if ($models.Count -eq 0) {
        return $true
    }
    Write-Host 'Copying RadioMaster model files to Download...'
    $ok = $true
    foreach ($model in $models) {
        $target = "$Download/$($model.Name)"
        $expected = (Get-FileHash $model.FullName -Algorithm SHA256).Hash.ToLower()
        $hash = ((Invoke-AdbShell $serial "sha256sum '$target' 2>/dev/null") -split '\s+')[0]
        if ($hash -ne $expected) {
            & $Adb -s $serial push $model.FullName $target 2>&1 | Out-Null
            $hash = ((Invoke-AdbShell $serial "sha256sum '$target' 2>/dev/null") -split '\s+')[0]
        }
        if ($hash -eq $expected) {
            Write-Host "  $($model.Name) in Download" -ForegroundColor Green
        } else {
            Write-Host "  Could not copy $($model.Name)" -ForegroundColor Red
            $ok = $false
        }
    }
    Write-Host '  On the radio: RadioMaster app -> model management -> Import, pick the model and select it.' -ForegroundColor Yellow
    return $ok
}

# Starts the RadioMaster app and reads, from its log, the mix format the radio MCU returns:
# 'a9' = current firmware, 'a8' = old firmware (mix changes don't stick), $null = not found
function Get-RadioMixFormat([string]$serial) {
    Invoke-AdbShell $serial "am force-stop $RmPackage" | Out-Null
    & $Adb -s $serial logcat -c 2>$null | Out-Null

    # Read the log live: the AX12 log buffer is small and its log daemon prunes the app's burst of
    # start-up lines within seconds, so 'logcat -d' afterwards usually finds nothing
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Adb
    $psi.Arguments = "-s $serial logcat -v brief -s default"
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $reader = [System.Diagnostics.Process]::Start($psi)
    try {
        Invoke-AdbShell $serial "monkey -p $RmPackage -c android.intent.category.LAUNCHER 1" | Out-Null
        Write-Host '  Opening the RadioMaster app on the radio (if it asks for permissions, tap Allow)...'
        $deadline = (Get-Date).AddSeconds(60)
        $pending = $reader.StandardOutput.ReadLineAsync()
        while ((Get-Date) -lt $deadline) {
            if (-not $pending.Wait(1000)) {
                continue
            }
            $line = $pending.Result
            if ($null -eq $line) {
                break
            }
            if ($line -match 'upload mix cfg\s+\d+\s+FLAG:(\w+)') {
                return $Matches[1].ToLower()
            }
            $pending = $reader.StandardOutput.ReadLineAsync()
        }
        return $null
    } finally {
        if (-not $reader.HasExited) {
            $reader.Kill()
        }
    }
}

function Confirm-RadioFirmware([string]$serial) {
    Write-Host 'Checking the radio (MCU) firmware...'
    if (-not (Invoke-AdbShell $serial "pm path $RmPackage")) {
        Write-Host '  The RadioMaster app is not installed, skipping' -ForegroundColor Yellow
        return $false
    }
    while ($true) {
        $format = Get-RadioMixFormat $serial
        if ($format -eq 'a9') {
            Write-Host '  Radio firmware is current (mixes are saved)' -ForegroundColor Green
            return $true
        }
        if ($format -eq 'a8') {
            Write-Host '  Radio firmware is OLD: mix changes (e.g. CH5 source) will not be saved.' -ForegroundColor Yellow
            Write-Host '  On the radio: RadioMaster app -> System -> Update Firmware.' -ForegroundColor Yellow
            Write-Host '  Wait until it finishes, without turning the radio off.' -ForegroundColor Yellow
        } else {
            Write-Host '  Could not read the radio firmware state from the RadioMaster app.' -ForegroundColor Yellow
        }
        $answer = Read-Host '  Press Enter to check again (or type S to skip)'
        if ($answer -match '^[sS]') {
            return $false
        }
    }
}

$done = 0
$lastRadioId = $null
while ($true) {
    $serial = Wait-Radio
    # Every AX12 has the same adb serial, tell radios apart by their Android ID
    $radioId = Invoke-AdbShell $serial 'settings get secure android_id'
    if ($radioId -and ($radioId -eq $lastRadioId)) {
        Write-Host 'This is the radio that was just prepared, connect the next one...' -ForegroundColor Yellow
        Start-Sleep -Seconds 3
        continue
    }
    $lastRadioId = $radioId
    $model = Invoke-AdbShell $serial 'getprop ro.product.model'
    Write-Host "`n=== Radio $radioId ($model) ===" -ForegroundColor Cyan
    if ($model -ne 'AX12') {
        Write-Host "This is not an AX12 ($model), skipping." -ForegroundColor Yellow
    } else {
        $installed = $SkipInstall -or (Install-Qgc $serial)
        $fileOk = Copy-RadioFirmwareFile $serial
        $firmwareOk = $fileOk -and (Confirm-RadioFirmware $serial)
        $modelsOk = Copy-RadioModels $serial
        if ($installed -and $firmwareOk -and $modelsOk) {
            $done++
            Write-Host "Radio ready ($done so far). You can unplug it." -ForegroundColor Green
        } else {
            Write-Host 'Radio NOT fully prepared, see the messages above.' -ForegroundColor Red
        }
    }

    if ($Once) {
        break
    }
    $answer = Read-Host "`nConnect the next radio and press Enter (or type Q to quit)"
    if ($answer -match '^[qQ]') {
        break
    }
}
Write-Host "`nDone, $done radio(s) prepared."
