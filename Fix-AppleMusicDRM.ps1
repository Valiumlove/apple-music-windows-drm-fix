<#
.SYNOPSIS
    Repairs Apple Music for Windows "instant skip" / no-playback caused by a
    broken (or unwritable) Anisette / ADI machine identity.

.DESCRIPTION
    Symptom this fixes: every track advances to the next one within ~0.5-2 s and
    never actually plays. In the client's own ETW logs you will see:

        ADIOTPRequest failed with error -45061.
        ADIProvisioningEnd failed wth error -45054.
        ... Anisette provisioning failed. <Provisioning session returned error.>
        play> lease> **ERROR** lease request error Anisette provisioning failed.
        play> cm> ***ERROR*** item done loading, err=7513
        ... store-request error 7505

    Root cause: Apple Music must obtain a DRM lease per track, which requires
    valid Anisette (ADI) machine data. If the shared identity files under
    %ProgramData%\Apple Computer\iTunes\adi\ are owned by Administrators and are
    read-only for the user, the client can read a stale identity but can never
    persist a fresh one, so provisioning fails forever.

    This script backs everything up first, then:
      1. deletes the stale ADI identity files and the FairPlay "SC Info" file
      2. grants BUILTIN\Users Modify on %ProgramData%\Apple Computer (recursive)
         so any future identity file is user-writable (this is the durable fix)
      3. removes third-party DRM library redirections that iOS sideloading tools
         (Sideloadly, i4Tools, ...) write into HKLM
      4. restarts Apple Mobile Device Service
      5. writes a rollback script next to the backups

.PARAMETER DryRun
    Show what would be changed without changing anything.

.PARAMETER BackupRoot
    Where to store backups. Default: .\backup-<timestamp> in the current directory.

.EXAMPLE
    .\Fix-AppleMusicDRM.ps1 -DryRun
    .\Fix-AppleMusicDRM.ps1

.NOTES
    Requires an elevated PowerShell. Everything it changes is backed up and a
    rollback script is generated. Reversible.
#>
[CmdletBinding()]
param(
    [switch]$DryRun,
    [string]$BackupRoot
)

$ErrorActionPreference = 'Stop'

# Changing ACLs, deleting SYSTEM-owned files and editing HKLM all require
# elevation. -DryRun only reads, so it is allowed from a normal shell.
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin -and -not $DryRun) {
    Write-Host "This script must run in an elevated PowerShell (Run as Administrator)." -ForegroundColor Red
    Write-Host "Tip: -DryRun works without elevation and only previews the changes:" -ForegroundColor Yellow
    Write-Host "     .\Fix-AppleMusicDRM.ps1 -DryRun" -ForegroundColor Yellow
    exit 1
}
if (-not $isAdmin) {
    Write-Host "Note: running unelevated - some locations may be unreadable and are reported as [skip]." -ForegroundColor Yellow
}

$script:changes = 0
$script:regExportFailed = @()

function Say   { param([string]$m) Write-Host $m }
function Step  { param([string]$m) Write-Host ""; Write-Host "=== $m ===" -ForegroundColor Cyan }
function Apply    { param([string]$m) Write-Host "  [change] $m" -ForegroundColor Yellow; $script:changes++ }
function Skip  { param([string]$m) Write-Host "  [skip]   $m" -ForegroundColor DarkGray }
function Ok    { param([string]$m) Write-Host "  [ok]     $m" -ForegroundColor Green }
function Warn  { param([string]$m) Write-Host "  [warn]   $m" -ForegroundColor Magenta }

# ---------------------------------------------------------------- paths
$programData = $env:ProgramData
$applePd     = Join-Path $programData 'Apple Computer'
$adiDir      = Join-Path $applePd 'iTunes\adi'
$scInfoDir   = Join-Path $applePd 'iTunes\SC Info'

if (-not $BackupRoot) {
    $BackupRoot = Join-Path (Get-Location).Path ("amfix-backup-" + (Get-Date -Format 'yyyyMMdd-HHmmss'))
}

Say "Apple Music DRM repair"
Say "  mode        : $(if ($DryRun) { 'DRY RUN (nothing will be changed)' } else { 'APPLY' })"
Say "  backup root : $BackupRoot"
Say "  identity dir: $adiDir"

if (-not $DryRun) {
    New-Item -ItemType Directory -Force -Path $BackupRoot | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $BackupRoot 'adi')    | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $BackupRoot 'SCInfo') | Out-Null
}

# ---------------------------------------------------------------- 1. ADI
Step "1/5  Stale Anisette / ADI machine identity"
if (Test-Path $adiDir) {
    $adiFiles = @(Get-ChildItem $adiDir -File -Force -ErrorAction SilentlyContinue)
    if ($adiFiles.Count -eq 0) {
        Ok "identity folder is already empty (client will recreate it on next launch)"
    }
    foreach ($f in $adiFiles) {
        $owner = ''
        try { $owner = (Get-Acl $f.FullName).Owner } catch {}
        $writable = $false
        try { $fs = [System.IO.File]::Open($f.FullName, 'Open', 'ReadWrite', 'None'); $fs.Close(); $writable = $true } catch {}
        $why = if (-not $writable) { 'NOT writable by the current user -> this is the bug' } else { 'writable' }
        Say ("         {0}  {1} bytes  owner={2}  {3}" -f $f.Name, $f.Length, $owner, $why)
        if (-not $DryRun) {
            Copy-Item $f.FullName (Join-Path $BackupRoot 'adi') -Force -ErrorAction SilentlyContinue
            Apply "delete $($f.Name)"
            Remove-Item $f.FullName -Force
        } else {
            Apply "would delete $($f.Name)"
        }
    }
} else {
    Skip "identity folder does not exist: $adiDir"
}

# ---------------------------------------------------------------- 2. ACL
Step "2/5  Make the identity folder writable for the logged-on user (durable fix)"
if (Test-Path $applePd) {
    if (-not $DryRun) {
        & icacls.exe $applePd /save (Join-Path $BackupRoot 'acl-apple-computer.txt') /T /C | Out-Null
        Ok "original ACL saved to acl-apple-computer.txt"
        & icacls.exe $applePd /grant '*S-1-5-32-545:(OI)(CI)M' /T /C | Out-Null
        Apply "granted BUILTIN\Users Modify on $applePd (recursive, inherited)"
    } else {
        Apply "would grant BUILTIN\Users Modify on $applePd (recursive)"
    }
} else {
    Skip "not found: $applePd"
}

# ---------------------------------------------------------------- 3. SC Info
Step "3/5  FairPlay machine authorization (SC Info)"
if (Test-Path $scInfoDir) {
    $scFiles = @(Get-ChildItem $scInfoDir -File -Force -ErrorAction SilentlyContinue)
    foreach ($f in $scFiles) {
        if (-not $DryRun) {
            Copy-Item $f.FullName (Join-Path $BackupRoot 'SCInfo') -Force -ErrorAction SilentlyContinue
            Apply "delete $($f.Name)"
            Remove-Item $f.FullName -Force
        } else {
            Apply "would delete $($f.Name)"
        }
    }
    if ($scFiles.Count -eq 0) { Skip "folder is empty" }
} else {
    Skip "not found: $scInfoDir"
}

# ---------------------------------------------------------------- 4. registry
Step "4/5  Third-party DRM library redirections (written by iOS sideloading tools)"
$redirections = @(
    @{ Key = 'HKLM:\SOFTWARE\Apple Inc.\CoreADI';                   Name = 'LibSidePath' },
    @{ Key = 'HKLM:\SOFTWARE\Apple Inc.\CoreFP';                    Name = 'LibSidePath' },
    @{ Key = 'HKLM:\SOFTWARE\Apple Inc.\CoreFP';                    Name = 'Libi4CFPath' },
    @{ Key = 'HKLM:\SOFTWARE\Apple Inc.\CoreFP';                    Name = 'LibiiiiPath' },
    @{ Key = 'HKLM:\SOFTWARE\Apple Inc.\Apple Application Support'; Name = 'InsSideDir' }
)
$regKeys = @($redirections | ForEach-Object { $_.Key } | Select-Object -Unique)

if (-not $DryRun) {
    foreach ($k in $regKeys) {
        if (Test-Path $k) {
            $name = ($k -replace '[\\: ]', '_')
            $regPath = ($k -replace '^HKLM:\\', 'HKLM\') -replace '^HKCU:\\', 'HKCU\'
            & reg.exe export "$regPath" (Join-Path $BackupRoot "$name.reg") /y | Out-Null
            if (-not (Test-Path (Join-Path $BackupRoot "$name.reg"))) {
                $script:regExportFailed += $regPath
            }
        }
    }
    if ($script:regExportFailed.Count -gt 0) {
        Warn "registry export failed for: $($script:regExportFailed -join ', ') (rollback will be incomplete)"
    } else {
        Ok "registry keys exported for rollback"
    }
}

$found = 0
foreach ($r in $redirections) {
    if (Test-Path $r.Key) {
        $cur = (Get-ItemProperty -Path $r.Key -Name $r.Name -ErrorAction SilentlyContinue).($r.Name)
        if ($cur) {
            $found++
            if (-not $DryRun) { Apply "remove $($r.Name) = $cur"; Remove-ItemProperty -Path $r.Key -Name $r.Name -Force }
            else              { Apply "would remove $($r.Name) = $cur" }
        }
    }
}
if ($found -eq 0) { Ok "no third-party redirection found (nothing to clean)" }

# ---------------------------------------------------------------- 5. service
Step "5/5  Restart Apple Mobile Device Service"
# NOTE: the service *name* is literally "Apple Mobile Device Service" (with spaces)
# on most installs, so match loosely instead of assuming AppleMobileDeviceService.
$svc = Get-Service -ErrorAction SilentlyContinue |
       Where-Object { $_.Name -match 'Apple.*Mobile.*Device' -or $_.DisplayName -match 'Apple Mobile Device' } |
       Select-Object -First 1
if ($svc) {
    if (-not $DryRun) {
        try { Restart-Service $svc.Name -Force; Ok "restarted service '$($svc.Name)'" }
        catch { Warn "could not restart '$($svc.Name)': $($_.Exception.Message.Split([char]10)[0])" }
    } else {
        Apply "would restart service '$($svc.Name)'"
    }
} else {
    Skip "Apple Mobile Device service not found (iTunes/Apple Devices not installed?)"
}

# ---------------------------------------------------------------- rollback
if (-not $DryRun) {
    $rbPath = Join-Path $BackupRoot 'rollback-amfix.ps1'
    $rb = @'
#Requires -RunAsAdministrator
# Rollback for Fix-AppleMusicDRM.ps1 - restores identity files, SC Info, ACL and registry.
$ErrorActionPreference = 'Continue'
$bk = $PSScriptRoot
$applePd = Join-Path $env:ProgramData 'Apple Computer'
$adiDir  = Join-Path $applePd 'iTunes\adi'
$scDir   = Join-Path $applePd 'iTunes\SC Info'
New-Item -ItemType Directory -Force -Path $adiDir, $scDir | Out-Null
Get-ChildItem (Join-Path $bk 'adi')    -Force -File -ErrorAction SilentlyContinue | Copy-Item -Destination $adiDir -Force
Get-ChildItem (Join-Path $bk 'SCInfo') -Force -File -ErrorAction SilentlyContinue | Copy-Item -Destination $scDir  -Force
Get-ChildItem $bk -Filter '*.reg' -File | ForEach-Object { & reg.exe import $_.FullName }
if (Test-Path (Join-Path $bk 'acl-apple-computer.txt')) {
    & icacls.exe $applePd /restore (Join-Path $bk 'acl-apple-computer.txt') /C | Out-Null
}
$svc = Get-Service -ErrorAction SilentlyContinue | Where-Object { $_.Name -match 'Apple.*Mobile.*Device' } | Select-Object -First 1
if ($svc) { Restart-Service $svc.Name -Force -ErrorAction SilentlyContinue }
Write-Host 'Rollback complete. Restart Apple Music.'
'@
    Set-Content -Path $rbPath -Value $rb -Encoding UTF8
    Ok "rollback script written: $rbPath"
}

# ---------------------------------------------------------------- summary
Step "Summary"
Say "  changes applied : $script:changes"
if ($DryRun) {
    Say "  DRY RUN - nothing was modified. Re-run without -DryRun to apply."
} else {
    Say "  backups         : $BackupRoot"
    Say "  rollback        : $(Join-Path $BackupRoot 'rollback-amfix.ps1')"
    Say ""
    Say "  Next steps:"
    Say "    1) start Apple Music and play any track - it should now play continuously"
    Say "    2) signing out / back in is NOT required (a fresh identity is created automatically)"
    Say ""
    Say "  If you use Sideloadly weekly, see SideloadlyGuard.ps1 to keep both working."
}
