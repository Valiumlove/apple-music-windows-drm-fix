#Requires -Version 5.1
<#
.SYNOPSIS
    Health check for Apple Music for Windows DRM / Anisette state.

.DESCRIPTION
    Reports, in about a second and without touching anything:
      * whether the Anisette/ADI identity files exist, who owns them and whether
        the current user can actually write them (an unwritable identity file is
        the known cause of the "instant skip" bug)
      * whether third-party DRM library redirections are present in HKLM
        (written by iOS sideloading tools such as Sideloadly / i4Tools)
      * whether the FairPlay "SC Info" file is writable
      * which Apple Music package is installed and where its logs live

    Exit code: 0 = healthy, 1 = problems found.

.EXAMPLE
    .\Test-AppleMusicDRM.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Continue'
$problems = New-Object System.Collections.ArrayList

function Head { param([string]$m) Write-Host ""; Write-Host "=== $m ===" -ForegroundColor Cyan }
function Good { param([string]$m) Write-Host "  [ok]    $m" -ForegroundColor Green }
function Bad  { param([string]$m) Write-Host "  [PROBLEM] $m" -ForegroundColor Red }
function Info { param([string]$m) Write-Host "  [info]  $m" -ForegroundColor Gray }
function Note { param([string]$m) Write-Host "  [note]  $m" -ForegroundColor Yellow }

Write-Host "Apple Music for Windows - DRM state check  ($(Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))"

# ---------------------------------------------------------------- package
Head "Client"
$pkg = Get-AppxPackage -Name 'AppleInc.AppleMusicWin' -ErrorAction SilentlyContinue | Select-Object -First 1
if ($pkg) {
    Good "installed: $($pkg.PackageFullName)"
    Info "install path: $($pkg.InstallLocation)"
} else {
    Note "Apple Music (AppleInc.AppleMusicWin) is not installed for this user"
}

# ---------------------------------------------------------------- identity files
Head "Anisette / ADI machine identity"
$adiDir = Join-Path $env:ProgramData 'Apple Computer\iTunes\adi'
if (-not (Test-Path $adiDir)) {
    Note "not present yet: $adiDir"
    Note "the client creates it on first successful provisioning"
} else {
    $files = @(Get-ChildItem $adiDir -File -Force -ErrorAction SilentlyContinue)
    if ($files.Count -eq 0) {
        Note "folder exists but is empty - the client will recreate the identity on next launch"
    }
    foreach ($f in $files) {
        $owner = '?'
        try { $owner = (Get-Acl $f.FullName).Owner } catch {}
        $writable = $false
        $err = ''
        try {
            $fs = [System.IO.File]::Open($f.FullName, 'Open', 'ReadWrite', 'None')
            $fs.Close()
            $writable = $true
        } catch { $err = $_.Exception.Message.Split([char]10)[0] }

        if ($writable) {
            Good "$($f.Name)  $($f.Length) bytes  owner=$owner  writable=yes"
        } else {
            Bad  "$($f.Name)  $($f.Length) bytes  owner=$owner  writable=NO"
            Info "  $err"
            [void]$problems.Add("unwritable identity file: $($f.Name)")
        }
        Info "  last written: $($f.LastWriteTime)"
    }
}

# ---------------------------------------------------------------- SC Info
Head "FairPlay machine authorization (SC Info)"
$sc = Join-Path $env:ProgramData 'Apple Computer\iTunes\SC Info\SC Info.txt'
if (Test-Path $sc) {
    $writable = $false
    try { $fs = [System.IO.File]::Open($sc, 'Open', 'ReadWrite', 'None'); $fs.Close(); $writable = $true } catch {}
    if ($writable) { Good "SC Info.txt writable" } else { Bad "SC Info.txt is NOT writable"; [void]$problems.Add('unwritable SC Info.txt') }
} else {
    Note "SC Info.txt not present (recreated on next launch)"
}

# ---------------------------------------------------------------- redirections
Head "Third-party DRM library redirections (HKLM)"
$redirections = @(
    @{ Key = 'HKLM:\SOFTWARE\Apple Inc.\CoreADI';                   Name = 'LibSidePath' },
    @{ Key = 'HKLM:\SOFTWARE\Apple Inc.\CoreFP';                    Name = 'LibSidePath' },
    @{ Key = 'HKLM:\SOFTWARE\Apple Inc.\CoreFP';                    Name = 'Libi4CFPath' },
    @{ Key = 'HKLM:\SOFTWARE\Apple Inc.\CoreFP';                    Name = 'LibiiiiPath' },
    @{ Key = 'HKLM:\SOFTWARE\Apple Inc.\Apple Application Support'; Name = 'InsSideDir' }
)
$hits = 0
foreach ($r in $redirections) {
    if (Test-Path $r.Key) {
        $cur = (Get-ItemProperty -Path $r.Key -Name $r.Name -ErrorAction SilentlyContinue).($r.Name)
        if ($cur) {
            $hits++
            Note "$($r.Name) = $cur"
        }
    }
}
if ($hits -eq 0) {
    Good "none present"
} else {
    Note "$hits redirection(s) present - typically written by Sideloadly / i4Tools."
    Note "These do not by themselves break playback, but they are the marker of a"
    Note "third-party tool having taken over Apple's DRM stack. Fix-AppleMusicDRM.ps1"
    Note "removes them (with a backup)."
}

# ---------------------------------------------------------------- logs
Head "Client logs (used for diagnosis)"
if ($pkg) {
    $logs = Join-Path $env:LOCALAPPDATA "Packages\$($pkg.PackageFamilyName)\LocalState\Logs"
    if (Test-Path $logs) {
        $etls = @(Get-ChildItem $logs -Filter '*.etl' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending)
        if ($etls.Count -gt 0) {
            Info "$($etls.Count) trace file(s); newest: $($etls[0].Name)  $($etls[0].LastWriteTime)"
            Info "analyze with: .\Verify-Playback.ps1 -AnalyzeLogs"
        } else {
            Info "no .etl trace files yet"
        }
    } else {
        Info "log folder not found: $logs"
    }
}

# ---------------------------------------------------------------- verdict
Head "Verdict"
if ($problems.Count -eq 0) {
    Write-Host "  HEALTHY - the DRM state is writable, Apple Music should be able to play." -ForegroundColor Green
    exit 0
} else {
    Write-Host "  $($problems.Count) problem(s) found:" -ForegroundColor Red
    $problems | ForEach-Object { Write-Host "    - $_" -ForegroundColor Red }
    Write-Host ""
    Write-Host "  Run Fix-AppleMusicDRM.ps1 from an elevated PowerShell to repair." -ForegroundColor Yellow
    exit 1
}
