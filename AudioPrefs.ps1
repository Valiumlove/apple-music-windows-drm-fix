#Requires -Version 5.1
<#
.SYNOPSIS
    Toggle Apple Music for Windows lossless audio / crossfade.

.DESCRIPTION
    Apple Music stores these in a binary plist:
      %LOCALAPPDATA%\Packages\<AppleMusicPFN>\LocalCache\Roaming\Apple Computer\Preferences\AMPLibraryAgent.exe.plist

    This script needs a Python interpreter with the standard library (plistlib).
    If no Python is found it prints the file path and the values to change by hand
    (the in-app setting under Settings > Playback is the supported way anyway).

    Apple Music must be closed before changing the file.

.PARAMETER Lossless
    on | off | status   (default: status)

.PARAMETER Crossfade
    on | off | status   (default: status)

.EXAMPLE
    .\AudioPrefs.ps1
    .\AudioPrefs.ps1 -Lossless off
    .\AudioPrefs.ps1 -Lossless on -Crossfade off
#>
[CmdletBinding()]
param(
    [ValidateSet('status', 'on', 'off')][string]$Lossless  = 'status',
    [ValidateSet('status', 'on', 'off')][string]$Crossfade = 'status'
)

$ErrorActionPreference = 'Stop'

$pkg = Get-AppxPackage -Name 'AppleInc.AppleMusicWin' -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $pkg) { Write-Host "Apple Music (AppleInc.AppleMusicWin) is not installed." -ForegroundColor Red; exit 1 }

$pref = Join-Path $env:LOCALAPPDATA "Packages\$($pkg.PackageFamilyName)\LocalCache\Roaming\Apple Computer\Preferences"
$file = Join-Path $pref 'AMPLibraryAgent.exe.plist'
if (-not (Test-Path $file)) { Write-Host "preference file not found: $file" -ForegroundColor Red; exit 1 }

if ($Lossless -ne 'status' -or $Crossfade -ne 'status') {
    if (Get-Process AppleMusic, AMPLibraryAgent -ErrorAction SilentlyContinue) {
        Write-Host "Apple Music is running. Close it first (including AMPLibraryAgent), then re-run." -ForegroundColor Yellow
        Write-Host "  Get-Process AppleMusic,AMPLibraryAgent -EA SilentlyContinue | Stop-Process -Force"
        exit 1
    }
}

$py = $null
foreach ($cand in 'python', 'python3', 'py') {
    $c = Get-Command $cand -ErrorAction SilentlyContinue
    if ($c) { $py = $c.Source; break }
}

$map = @{ on = 'True'; off = 'False'; status = 'None' }
$script = @'
import plistlib, sys, os, shutil, datetime
f, want_lossless, want_crossfade = sys.argv[1], sys.argv[2], sys.argv[3]
d = plistlib.load(open(f, 'rb'))
print('current: losslessEnabled=%s  crossfadeEnabled=%s' % (d.get('losslessEnabled'), d.get('crossfadeEnabled')))
changed = False
for key, want in (('losslessEnabled', want_lossless), ('crossfadeEnabled', want_crossfade)):
    if want == 'None':
        continue
    v = (want == 'True')
    if d.get(key) != v:
        bak = f + '.' + datetime.datetime.now().strftime('%Y%m%d-%H%M%S') + '.bak'
        shutil.copy2(f, bak)
        d[key] = v
        changed = True
        print('  %s -> %s  (backup: %s)' % (key, v, os.path.basename(bak)))
if changed:
    d2 = d
    plistlib.dump(d2, open(f, 'wb'), fmt=plistlib.FMT_BINARY)
    d3 = plistlib.load(open(f, 'rb'))
    print('written: losslessEnabled=%s  crossfadeEnabled=%s' % (d3.get('losslessEnabled'), d3.get('crossfadeEnabled')))
else:
    print('no change needed.')
'@

if ($py) {
    $tmp = Join-Path $env:TEMP ("amprefs-" + [guid]::NewGuid().ToString('N').Substring(0, 8) + ".py")
    Set-Content -Path $tmp -Value $script -Encoding UTF8
    & $py $tmp $file $map[$Lossless] $map[$Crossfade]
    $rc = $LASTEXITCODE
    Remove-Item $tmp -Force -ErrorAction SilentlyContinue
    exit $rc
} else {
    Write-Host "No Python interpreter found, so the plist cannot be edited automatically." -ForegroundColor Yellow
    Write-Host ""
    Write-Host "Either use the in-app setting (Settings > Playback in Apple Music), or edit:" -ForegroundColor Yellow
    Write-Host "  $file"
    Write-Host "  keys: losslessEnabled, crossfadeEnabled  (boolean)"
    exit 1
}
