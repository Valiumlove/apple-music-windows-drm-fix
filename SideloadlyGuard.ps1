#Requires -Version 5.1
<#
.SYNOPSIS
    Lets Sideloadly (weekly iOS re-signing) and Apple Music co-exist.

.DESCRIPTION
    iOS sideloading tools create the shared Apple identity files under
    %ProgramData%\Apple Computer\iTunes\adi\ . If those files end up owned by
    Administrators (i.e. not writable by the logged-on user), Apple Music can
    never persist a fresh Anisette identity and every track is skipped instantly.

    This guard snapshots Apple Music's identity state, lets you run Sideloadly,
    then restores the snapshot and re-checks. No administrator rights needed:
    once the folder is user-writable, copying files back is enough.

.PARAMETER Mode
    check  - health check only (default)
    before - snapshot Apple Music identity state, then run Sideloadly yourself
    after  - restore the most recent snapshot and re-check

.EXAMPLE
    .\SideloadlyGuard.ps1                 # check
    .\SideloadlyGuard.ps1 -Mode before    # before sideloading
    .\SideloadlyGuard.ps1 -Mode after     # after sideloading

.NOTES
    Run Fix-AppleMusicDRM.ps1 once (elevated) first: it makes the identity folder
    writable, which is what allows this guard to work without admin rights.
#>
[CmdletBinding()]
param(
    [ValidateSet('check', 'before', 'after')]
    [string]$Mode = 'check',
    [string]$SnapshotRoot
)

$ErrorActionPreference = 'Continue'
$adiDir   = Join-Path $env:ProgramData 'Apple Computer\iTunes\adi'
$scInfo   = Join-Path $env:ProgramData 'Apple Computer\iTunes\SC Info\SC Info.txt'
if (-not $SnapshotRoot) { $SnapshotRoot = Join-Path (Get-Location).Path 'sideloadly-snapshots' }
$pointer  = Join-Path $SnapshotRoot 'latest.txt'

function Head { param([string]$m) Write-Host ""; Write-Host "=== $m ===" -ForegroundColor Cyan }
function Good { param([string]$m) Write-Host "  [ok]    $m" -ForegroundColor Green }
function Bad  { param([string]$m) Write-Host "  [PROBLEM] $m" -ForegroundColor Red }
function Info { param([string]$m) Write-Host "  [info]  $m" -ForegroundColor Gray }
function Note { param([string]$m) Write-Host "  [note]  $m" -ForegroundColor Yellow }

function Get-StateReport {
    $problems = New-Object System.Collections.ArrayList
    Head 'Apple Music identity state'
    $files = @(Get-ChildItem $adiDir -File -Force -ErrorAction SilentlyContinue)
    if ($files.Count -eq 0) { Note "no identity files yet in $adiDir (created on next launch)" }
    foreach ($f in $files) {
        $owner = '?'; try { $owner = (Get-Acl $f.FullName).Owner } catch {}
        $writable = $false
        try { $fs = [System.IO.File]::Open($f.FullName, 'Open', 'ReadWrite', 'None'); $fs.Close(); $writable = $true } catch {}
        if ($writable) { Good "$($f.Name) writable (owner $owner)" }
        else { Bad "$($f.Name) NOT writable (owner $owner)"; [void]$problems.Add("unwritable:$($f.Name)") }
    }
    if (Test-Path $scInfo) {
        $w = $false; try { $fs = [System.IO.File]::Open($scInfo, 'Open', 'ReadWrite', 'None'); $fs.Close(); $w = $true } catch {}
        if ($w) { Good 'SC Info.txt writable' } else { Bad 'SC Info.txt NOT writable'; [void]$problems.Add('unwritable:SCInfo') }
    }
    return $problems
}

switch ($Mode) {

    'check' {
        $problems = Get-StateReport
        Head 'Verdict'
        if ($problems.Count -eq 0) {
            Good 'healthy - Apple Music can play'
        } else {
            Bad "$($problems.Count) problem(s): $($problems -join ', ')"
            Note 'run Fix-AppleMusicDRM.ps1 (elevated) once, then check again'
        }
        exit $(if ($problems.Count -eq 0) { 0 } else { 1 })
    }

    'before' {
        $ts  = Get-Date -Format 'yyyyMMdd-HHmmss'
        $dir = Join-Path $SnapshotRoot $ts
        New-Item -ItemType Directory -Force -Path (Join-Path $dir 'adi') | Out-Null
        $n = 0
        foreach ($f in (Get-ChildItem $adiDir -File -Force -ErrorAction SilentlyContinue)) {
            Copy-Item $f.FullName (Join-Path $dir 'adi') -Force -ErrorAction SilentlyContinue
            $n++
        }
        if (Test-Path $scInfo) { Copy-Item $scInfo $dir -Force -ErrorAction SilentlyContinue }
        Set-Content -Path $pointer -Value $dir -Encoding UTF8
        Head 'Snapshot taken'
        Info "directory: $dir"
        Info "identity files: $n"
        if ($n -eq 0) { Note 'no identity files existed yet - the snapshot is effectively empty' }
        Note 'now run Sideloadly; afterwards run: .\SideloadlyGuard.ps1 -Mode after'
    }

    'after' {
        Head 'Restoring snapshot'
        if (-not (Test-Path $pointer)) { Note 'no snapshot recorded - run -Mode before first'; exit 1 }
        $dir = (Get-Content $pointer -Raw).Trim()
        if (-not (Test-Path $dir)) { Note "snapshot folder is gone: $dir"; exit 1 }
        $restored = 0
        foreach ($f in (Get-ChildItem (Join-Path $dir 'adi') -File -Force -ErrorAction SilentlyContinue)) {
            try { Copy-Item $f.FullName $adiDir -Force -ErrorAction Stop; $restored++; Good "restored $($f.Name)" }
            catch { Bad "could not restore $($f.Name): $($_.Exception.Message.Split([char]10)[0])" }
        }
        $scBackup = Join-Path $dir 'SC Info.txt'
        if (Test-Path $scBackup) {
            try { Copy-Item $scBackup (Split-Path $scInfo -Parent) -Force -ErrorAction Stop; Good 'restored SC Info.txt' }
            catch { Bad "could not restore SC Info.txt: $($_.Exception.Message.Split([char]10)[0])" }
        }
        Info "restored $restored identity file(s) from $dir"
        $problems = Get-StateReport
        Head 'Verdict'
        if ($problems.Count -eq 0) { Good 'clean - Apple Music is ready' }
        else {
            Bad "$($problems.Count) problem(s): $($problems -join ', ')"
            Note 'run Fix-AppleMusicDRM.ps1 (elevated) to repair'
        }
        exit $(if ($problems.Count -eq 0) { 0 } else { 1 })
    }
}
