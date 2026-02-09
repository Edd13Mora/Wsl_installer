<# 
WSL2 + Kali installer (robust + friendly output)
Run in PowerShell as Administrator:
  powershell -ExecutionPolicy Bypass -File .\wsl.ps1
#>

[CmdletBinding()]
param(
  [switch]$UpdateKali = $true,
  [switch]$SetKaliDefault = $false,
  [string]$DistroName = "kali-linux"
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"

# -----------------------------
# Pretty output helpers
# -----------------------------
function Write-Section([string]$Text) {
  Write-Host ""
  Write-Host ("=" * 72) -ForegroundColor DarkGray
  Write-Host ("  " + $Text) -ForegroundColor Cyan
  Write-Host ("=" * 72) -ForegroundColor DarkGray
}

function Write-Info([string]$Text) { Write-Host ("[i] " + $Text) -ForegroundColor Gray }
function Write-Ok([string]$Text)   { Write-Host ("[+] " + $Text) -ForegroundColor Green }
function Write-Warn([string]$Text) { Write-Host ("[!] " + $Text) -ForegroundColor Yellow }
function Write-Fail([string]$Text) { Write-Host ("[-] " + $Text) -ForegroundColor Red }

function Invoke-Step {
  param(
    [Parameter(Mandatory)] [string]$Name,
    [Parameter(Mandatory)] [scriptblock]$Action
  )
  Write-Info $Name
  try {
    & $Action
    Write-Ok ($Name + " - done")
  }
  catch {
    Write-Fail ($Name + " - failed")
    Write-Fail ("Reason: " + $_.Exception.Message)
    throw
  }
}

# -----------------------------
# Environment checks
# -----------------------------
function Assert-Administrator {
  $id = [Security.Principal.WindowsIdentity]::GetCurrent()
  $p  = New-Object Security.Principal.WindowsPrincipal($id)
  if (-not $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw "Please run PowerShell as Administrator (elevated)."
  }
}

function Get-WindowsBuildInfo {
  $os = Get-CimInstance Win32_OperatingSystem
  [pscustomobject]@{
    Caption = $os.Caption
    Version = [Version]$os.Version
    Build   = [int]$os.BuildNumber
  }
}

function Test-Command([string]$Name) {
  return [bool](Get-Command $Name -ErrorAction SilentlyContinue)
}

function Needs-Reboot {
  # Common reboot-pending indicators (tolerant: never throws if values are missing)
  $paths = @(
    "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending",
    "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired"
  )

  foreach ($p in $paths) {
    if (Test-Path $p) { return $true }
  }

  # Session Manager: PendingFileRenameOperations may or may not exist
  $sm = "HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager"
  if (Test-Path $sm) {
    try {
      $props = Get-ItemProperty -Path $sm -ErrorAction Stop
      if ($null -ne $props.PSObject.Properties["PendingFileRenameOperations"]) {
        $val = $props.PendingFileRenameOperations
        if ($val) { return $true }
      }
    } catch {
      # If we cannot read it, assume no reboot is required rather than failing the script
      return $false
    }
  }

  return $false
}

# -----------------------------
# WSL/Features helpers
# -----------------------------
function Get-OptionalFeatureState([string]$FeatureName) {
  $f = Get-WindowsOptionalFeature -Online -FeatureName $FeatureName -ErrorAction SilentlyContinue
  if (-not $f) { return $null }
  return $f.State
}

function Enable-OptionalFeatureSafe([string]$FeatureName) {
  $state = Get-OptionalFeatureState $FeatureName
  if ($null -eq $state) {
    throw "Windows Optional Feature '$FeatureName' not found on this system."
  }

  if ($state -eq "Enabled") {
    Write-Ok ("Feature already enabled: " + $FeatureName)
    return
  }

  Write-Warn ("Enabling Windows feature: " + $FeatureName)
  Enable-WindowsOptionalFeature -Online -FeatureName $FeatureName -All -NoRestart | Out-Null
  Write-Ok ("Enabled (or scheduled) feature: " + $FeatureName)
}

function Ensure-WSL2Ready {
  Write-Section "WSL2 prerequisites"

  $win = Get-WindowsBuildInfo
  Write-Info ("Detected: " + $win.Caption + " | Version " + $win.Version + " | Build " + $win.Build)

  if ($win.Build -lt 18362) {
    throw ("Your Windows build (" + $win.Build + ") is too old for WSL2. Please update Windows first.")
  }

  Invoke-Step "Check Administrator privileges" { Assert-Administrator }

  Invoke-Step "Enable 'Microsoft-Windows-Subsystem-Linux' feature" {
    Enable-OptionalFeatureSafe -FeatureName "Microsoft-Windows-Subsystem-Linux"
  }

  Invoke-Step "Enable 'VirtualMachinePlatform' feature" {
    Enable-OptionalFeatureSafe -FeatureName "VirtualMachinePlatform"
  }

  if (Test-Command "wsl.exe") {
    Write-Ok "wsl.exe is available"
    try {
      Invoke-Step "Set WSL default version to 2" {
        & wsl.exe --set-default-version 2 | Out-Null
      }
    } catch {
      Write-Warn "Could not set default WSL version yet (may require reboot)."
    }
  } else {
    Write-Warn "wsl.exe not found yet. It should appear after reboot once features are applied."
  }

  if (Needs-Reboot) {
    Write-Warn "A reboot is required before continuing (features pending)."
    Write-Warn "Reboot your PC, then re-run this script."
    throw "RebootRequired"
  }
}

function Install-WSLIfSupported {
  Write-Section "WSL installation / update"

  if (-not (Test-Command "wsl.exe")) {
    Write-Warn "wsl.exe still not found. If you just enabled features, reboot and re-run."
    throw "WSLNotAvailable"
  }

  $hasInstall = $true
  try { & wsl.exe --install --help 1>$null 2>$null } catch { $hasInstall = $false }

  if ($hasInstall) {
    Invoke-Step "Update WSL (kernel + components)" {
      & wsl.exe --update | Out-Null
    }
  } else {
    Write-Warn "This Windows build supports wsl.exe but not 'wsl --install/--update'."
    Write-Warn "You may need a Windows update, or install Kali from Microsoft Store as fallback."
  }
}

function Get-InstalledDistros {
  if (-not (Test-Command "wsl.exe")) { return @() }
  $raw = & wsl.exe -l -q 2>$null
  if (-not $raw) { return @() }
  return @($raw | Where-Object { $_ -and $_.Trim().Length -gt 0 } | ForEach-Object { $_.Trim() })
}

function Ensure-KaliInstalled {
  Write-Section "Kali Linux installation"

  if (-not (Test-Command "wsl.exe")) {
    throw "wsl.exe not available - cannot install distro."
  }

  $distros = Get-InstalledDistros
  if ($distros -contains $DistroName) {
    Write-Ok ("Distro already installed: " + $DistroName)
    return
  }

  $hasInstall = $true
  try { & wsl.exe --install --help 1>$null 2>$null } catch { $hasInstall = $false }

  if ($hasInstall) {
    Invoke-Step ("Install distro '" + $DistroName + "' (this may take a few minutes)") {
      & wsl.exe --install -d $DistroName | Out-Null
    }
  } else {
    Write-Warn "Automatic distro install is not supported on your system."
    Write-Warn "Fallback: install 'Kali Linux' from Microsoft Store, then re-run this script."
    throw "DistroInstallNotSupported"
  }

  if (Needs-Reboot) {
    Write-Warn "A reboot is required after installing WSL components/distro."
    Write-Warn "Reboot your PC, then re-run this script."
    throw "RebootRequired"
  }
}

function Ensure-KaliOnWSL2 {
  Write-Section "Ensure Kali is running on WSL2"

  $v = & wsl.exe -l -v 2>$null
  if (-not $v) {
    Write-Warn "Could not read 'wsl -l -v' output. Continuing anyway."
    return
  }

  $kaliLine = $v | Where-Object { $_ -match ("^\s*\*?\s*" + [regex]::Escape($DistroName) + "\s+") }
  if (-not $kaliLine) {
    Write-Warn "Kali not found in 'wsl -l -v' output (unexpected)."
    return
  }

  $line = ($kaliLine -replace "\s+", " ").Trim()
  $parts = $line.Split(" ")
  $version = $parts[-1]

  if ($version -eq "2") {
    Write-Ok "Kali is already on WSL2"
    return
  }

  Invoke-Step "Convert Kali to WSL2 (can take time)" {
    & wsl.exe --set-version $DistroName 2 | Out-Null
  }
}

function Initialize-Kali {
  Write-Section "Kali first-run initialization"

  Write-Warn "Kali may ask you to create a Linux user on first launch (normal)."

  Invoke-Step "Launch Kali (first run)" {
    & wsl.exe -d $DistroName -- bash -lc "echo '[Kali] First run OK'" | Out-Null
  }

  if ($SetKaliDefault) {
    Invoke-Step "Set Kali as default WSL distro" {
      & wsl.exe --set-default $DistroName | Out-Null
    }
  }

  if ($UpdateKali) {
    Write-Section "Kali update (apt)"
    Write-Warn "This can take a while depending on your internet."

    Invoke-Step "Run: sudo apt update && sudo apt -y full-upgrade" {
      & wsl.exe -d $DistroName -- bash -lc "sudo apt update && sudo apt -y full-upgrade" | Out-Null
    }

    Invoke-Step "Install baseline tools (kali-linux-default)" {
      & wsl.exe -d $DistroName -- bash -lc "sudo apt -y install kali-linux-default" | Out-Null
    }
  } else {
    Write-Info "Skipping Kali updates (UpdateKali = false)"
  }
}

# -----------------------------
# Main
# -----------------------------
try {
  Write-Section "WSL2 + Kali Linux - Automated Setup"

  Ensure-WSL2Ready
  Install-WSLIfSupported
  Ensure-KaliInstalled
  Ensure-KaliOnWSL2
  Initialize-Kali

  Write-Section "All done"
  Write-Ok "WSL2 is ready and Kali is installed."
  Write-Info "Useful commands:"
  Write-Host ("  wsl -l -v") -ForegroundColor Gray
  Write-Host ("  wsl -d " + $DistroName) -ForegroundColor Gray
  Write-Host ("  wsl --shutdown") -ForegroundColor Gray
}
catch {
  if ($_.Exception.Message -eq "RebootRequired") {
    Write-Section "Action required"
    Write-Warn "Reboot your PC now, then run this script again (same command)."
    exit 3010
  }

  Write-Section "Setup failed"
  Write-Fail $_.Exception.Message
  Write-Info "Tip: Re-run in an elevated PowerShell and make sure Windows is up to date."
  exit 1
}
finally {
  $ProgressPreference = "Continue"
}
