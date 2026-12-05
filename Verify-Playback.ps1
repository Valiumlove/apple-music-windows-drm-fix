#Requires -Version 5.1
<#
.SYNOPSIS
    Proves whether Apple Music is really playing, or analyse its own trace logs
    for the "instant skip" signature.

.DESCRIPTION
    Default mode: reads the Windows System Media Transport Controls session for
    Apple Music twice, 15 seconds apart. If the playback position advances by
    roughly 15 seconds while the same track stays loaded, playback is genuinely
    progressing. This is non-invasive: it never starts or stops the player.

    -AnalyzeLogs: converts the client's ETW traces (LocalState\Logs\*.etl) with
    tracerpt and counts the known failure signatures and how often the now-playing
    item changed. A healthy session shows 0 of the error signatures and only a
    handful of track changes.

.PARAMETER Seconds
    Gap between the two position samples (default 15).

.PARAMETER AnalyzeLogs
    Analyse trace logs instead of sampling playback position.

.PARAMETER Minutes
    How far back to look for trace files (default 60).

.EXAMPLE
    .\Verify-Playback.ps1
    .\Verify-Playback.ps1 -AnalyzeLogs -Minutes 30
#>
[CmdletBinding()]
param(
    [int]$Seconds = 15,
    [switch]$AnalyzeLogs,
    [int]$Minutes = 60
)

$ErrorActionPreference = 'Continue'

function Head { param([string]$m) Write-Host ""; Write-Host "=== $m ===" -ForegroundColor Cyan }
function Good { param([string]$m) Write-Host "  [ok]    $m" -ForegroundColor Green }
function Info { param([string]$m) Write-Host "  [info]  $m" -ForegroundColor Gray }
function Note { param([string]$m) Write-Host "  [note]  $m" -ForegroundColor Yellow }
function Bad  { param([string]$m) Write-Host "  [PROBLEM] $m" -ForegroundColor Red }

$pkg = Get-AppxPackage -Name 'AppleInc.AppleMusicWin' -ErrorAction SilentlyContinue | Select-Object -First 1

# ------------------------------------------------------------------ log mode
if ($AnalyzeLogs) {
    if (-not $pkg) { Bad 'Apple Music (AppleInc.AppleMusicWin) is not installed'; exit 1 }
    $logs = Join-Path $env:LOCALAPPDATA "Packages\$($pkg.PackageFamilyName)\LocalState\Logs"
    if (-not (Test-Path $logs)) { Bad "log folder not found: $logs"; exit 1 }

    $cutoff = (Get-Date).AddMinutes(-$Minutes)
    $etls = @(Get-ChildItem $logs -Filter '*.etl' -ErrorAction SilentlyContinue |
              Where-Object { $_.LastWriteTime -ge $cutoff } | Sort-Object LastWriteTime)
    Head "Trace files from the last $Minutes minute(s)"
    if ($etls.Count -eq 0) {
        Note 'no trace files found.'
        Note 'the client writes timestamped dumps periodically while it runs;'
        Note 'if it is running now, wait ~30 s and try again.'
        exit 1
    }
    foreach ($e in $etls) { Info "$($e.LastWriteTime.ToString('HH:mm:ss'))  $($e.Length) bytes  $($e.Name)" }

    $tmp = Join-Path $env:TEMP ("amverify-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Force -Path $tmp | Out-Null

    $patterns = [ordered]@{
        'ADIOTPRequest failed'          = 'ADIOTPRequest failed'
        'ADIProvisioningEnd failed'     = 'ADIProvisioningEnd failed'
        'Anisette provisioning failed'  = 'Anisette provisioning failed'
        'lease request error'           = 'lease request error'
        'item done loading err=7513'    = 'err=7513'
        'store-request error 7505'      = 'err=7505'
        'now-playing item changed'      = 'OnNowPlayingItem changed'
        'CannotBePositioned'            = 'CannotBePositioned'
    }
    $counts = @{}
    foreach ($k in $patterns.Keys) { $counts[$k] = 0 }

    foreach ($e in $etls) {
        $csv = Join-Path $tmp ($e.BaseName + '.csv')
        & tracerpt.exe $e.FullName -o $csv -of CSV -y 2>&1 | Out-Null
        if (-not (Test-Path $csv)) { continue }
        foreach ($line in (Get-Content $csv -ErrorAction SilentlyContinue)) {
            foreach ($k in $patterns.Keys) {
                if ($line.Contains($patterns[$k])) { $counts[$k]++ }
            }
        }
    }
    Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue

    Head 'Signature counts'
    foreach ($k in $patterns.Keys) {
        $c = $counts[$k]
        $isError = $k -notin @('now-playing item changed', 'CannotBePositioned')
        if ($isError -and $c -eq 0) { Good ("{0,-32} {1}" -f $k, $c) }
        elseif ($isError)           { Bad  ("{0,-32} {1}" -f $k, $c) }
        else                        { Info ("{0,-32} {1}" -f $k, $c) }
    }

    $errors = 0
    foreach ($k in $patterns.Keys) {
        if ($k -notin @('now-playing item changed', 'CannotBePositioned')) { $errors += $counts[$k] }
    }
    Head 'Verdict'
    if ($errors -eq 0) {
        Good 'no DRM / Anisette failure signatures - playback should be healthy'
        exit 0
    } else {
        Bad "$errors failure signature line(s) found - this is the instant-skip bug"
        Note 'run Fix-AppleMusicDRM.ps1 from an elevated PowerShell'
        exit 1
    }
}

# ------------------------------------------------------------------ SMTC mode
Head 'Reading the Windows media session for Apple Music'
try {
    Add-Type -AssemblyName System.Runtime.WindowsRuntime -ErrorAction Stop
    $asTask = ([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
        $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and
        $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1' })[0]
    function Await($op, $type) {
        $t = $asTask.MakeGenericMethod($type).Invoke($null, @($op))
        [void]$t.Wait(15000)
        $t.Result
    }
    $mgrType = [Windows.Media.Control.GlobalSystemMediaTransportControlsSessionManager, Windows.Media.Control, ContentType=WindowsRuntime]
    $mgr = Await ($mgrType::RequestAsync()) ([Windows.Media.Control.GlobalSystemMediaTransportControlsSessionManager])

    $session = $null
    foreach ($s in $mgr.GetSessions()) {
        if ($s.SourceAppUserModelId -match 'AppleMusic') { $session = $s; break }
    }
    if (-not $session) {
        Bad 'no Apple Music media session found.'
        Note 'start playback in Apple Music first, then re-run.'
        exit 1
    }

    $propsType = [Windows.Media.Control.GlobalSystemMediaTransportControlsSessionMediaProperties, Windows.Media.Control, ContentType=WindowsRuntime]
    $props = Await ($session.TryGetMediaPropertiesAsync()) $propsType
    $status = $session.GetPlaybackInfo().PlaybackStatus
    Info "track : $($props.Title) - $($props.Artist)"
    Info "status: $status"

    $a = $session.GetTimelineProperties()
    Info "t=0   : position $($a.Position) / $($a.EndTime)"
    Start-Sleep -Seconds $Seconds
    $b = $session.GetTimelineProperties()
    $props2 = Await ($session.TryGetMediaPropertiesAsync()) $propsType
    Info "t=$Seconds : position $($b.Position) / $($b.EndTime)"

    $advanced = ($b.Position - $a.Position).TotalSeconds
    $sameTrack = ($props.Title -eq $props2.Title)

    Head 'Verdict'
    Info "position advanced: $([math]::Round($advanced,1)) s in $Seconds s"
    Info "same track       : $sameTrack"
    if ($advanced -ge ($Seconds * 0.6) -and $sameTrack) {
        Good 'playback is genuinely progressing - no skipping'
        exit 0
    } elseif (-not $sameTrack) {
        Bad 'the track changed within the sample window - skipping is still happening'
        Note 'run Test-AppleMusicDRM.ps1, then Fix-AppleMusicDRM.ps1 if it reports problems'
        exit 1
    } else {
        Note 'position did not advance (paused, buffering, or not playing)'
        exit 1
    }
} catch {
    Bad "could not read the media session: $($_.Exception.Message.Split([char]10)[0])"
    Note 'try: .\Verify-Playback.ps1 -AnalyzeLogs'
    exit 1
}
