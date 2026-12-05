#Requires -Version 5.1
<#
.SYNOPSIS
    Installs the missing Apple Root CA into the current user's trusted root store.

.DESCRIPTION
    Some Windows installs are missing Apple's legacy root "Apple Root CA" from the
    trust store. When that happens, TLS to any endpoint that chains to it fails:

        gsa.apple.com         -> UntrustedRoot   (Apple ID / Grand Slam auth)
        init.push.apple.com   -> PartialChain

    Other Apple hosts (amp-api.music.apple.com, buy.itunes.apple.com, mzstatic,
    ...) are unaffected because they chain to DigiCert roots instead.

    IMPORTANT - scope of this fix:
    This is a SEPARATE trust-store defect, NOT the cause of the "instant skip"
    bug. In the environment this was diagnosed on, repairing the trust store made
    the FairPlay certificate step succeed but tracks were STILL skipped, because
    the blocking condition was an unwritable Anisette/ADI identity file. Run this
    script to repair TLS, and Fix-AppleMusicDRM.ps1 to repair playback.

    This script does NOT download anything. It reads the certificate chain that
    gsa.apple.com itself presents, extracts the self-signed root from it, prints
    its details, and installs it for the current user (no admin rights required).
    Nothing is installed if TLS already validates.

.PARAMETER Remove
    Uninstall the certificate instead of installing it.

.PARAMETER Force
    Skip the interactive confirmation.

.EXAMPLE
    .\Install-AppleRootCA.ps1
    .\Install-AppleRootCA.ps1 -Remove
#>
[CmdletBinding()]
param(
    [switch]$Remove,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
$TestHost = 'gsa.apple.com'

function Head { param([string]$m) Write-Host ""; Write-Host "=== $m ===" -ForegroundColor Cyan }
function Good { param([string]$m) Write-Host "  [ok]    $m" -ForegroundColor Green }
function Info { param([string]$m) Write-Host "  [info]  $m" -ForegroundColor Gray }
function Note { param([string]$m) Write-Host "  [note]  $m" -ForegroundColor Yellow }
function Bad  { param([string]$m) Write-Host "  [PROBLEM] $m" -ForegroundColor Red }

function Test-GsaTls {
    <# returns $true when the chain to $TestHost validates #>
    $ok = $false
    $cb = [System.Net.Security.RemoteCertificateValidationCallback] {
        param($sender, $cert, $chain, $errors)
        if ($null -eq $errors) { $script:tlsOk = $true }
        return $true
    }
    $script:tlsOk = $false
    try {
        $tcp = New-Object System.Net.Sockets.TcpClient
        $iar = $tcp.BeginConnect($TestHost, 443, $null, $null)
        if (-not $iar.AsyncWaitHandle.WaitOne(8000)) { throw 'connect timeout' }
        $tcp.EndConnect($iar)
        $ssl = New-Object System.Net.Security.SslStream($tcp.GetStream(), $false, $cb)
        $ssl.AuthenticateAsClient($TestHost)
        $ssl.Dispose(); $tcp.Close()
        $ok = $script:tlsOk
    } catch {
        Info "TLS probe error: $($_.Exception.Message.Split([char]10)[0])"
    }
    return $ok
}

function Get-RootFromChain {
    <# returns the self-signed root certificate presented by $TestHost #>
    $script:rootRaw = $null
    $cb = [System.Net.Security.RemoteCertificateValidationCallback] {
        param($sender, $cert, $chain, $errors)
        if ($null -ne $chain) {
            foreach ($el in $chain.ChainElements) {
                if ($el.Certificate.Subject -eq $el.Certificate.Issuer) { $script:rootRaw = $el.Certificate.RawData }
            }
        }
        return $true
    }
    $tcp = New-Object System.Net.Sockets.TcpClient
    $iar = $tcp.BeginConnect($TestHost, 443, $null, $null)
    if (-not $iar.AsyncWaitHandle.WaitOne(8000)) { throw 'connect timeout' }
    $tcp.EndConnect($iar)
    $ssl = New-Object System.Net.Security.SslStream($tcp.GetStream(), $false, $cb)
    $ssl.AuthenticateAsClient($TestHost)
    Start-Sleep -Milliseconds 200
    $ssl.Dispose(); $tcp.Close()
    if (-not $script:rootRaw) { throw "the server did not present a self-signed root; cannot proceed" }
    return $script:rootRaw
}

Write-Host "Apple Root CA installer (current user trust store)"

Head 'Step 1 - does TLS to gsa.apple.com already validate?'
if (Test-GsaTls) {
    Good "yes - $TestHost validates with the current trust store"
    if (-not $Remove) {
        Info 'nothing to do; the missing-root problem does not apply to this machine'
        exit 0
    }
} else {
    Note "$TestHost does NOT validate - the missing root is present"
}

if ($Remove) {
    $store = New-Object System.Security.Cryptography.X509Certificates.X509Store('Root', 'CurrentUser')
    $store.Open('ReadWrite')
    $apple = @($store.Certificates | Where-Object { $_.Subject -match 'Apple Root CA' })
    $store.Close()
    if ($apple.Count -eq 0) { Note 'no Apple root certificates found in CurrentUser\Root'; exit 0 }
    foreach ($c in $apple) {
        $fs = "$env:TEMP\$($c.Thumbprint).cer"
        [System.IO.File]::WriteAllBytes($fs, $c.RawData)
        & certutil.exe -user -delstore Root $c.Thumbprint | Out-Null
        Remove-Item $fs -Force -ErrorAction SilentlyContinue
        Good "removed $($c.Subject) ($($c.Thumbprint))"
    }
    exit 0
}

Head 'Step 2 - extract the root certificate from the server chain'
$raw = Get-RootFromChain
$tmp = Join-Path $env:TEMP ("appleroot-" + [guid]::NewGuid().ToString('N').Substring(0, 8) + ".cer")
[System.IO.File]::WriteAllBytes($tmp, $raw)
$cert = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2($tmp)

Info "subject    : $($cert.Subject)"
Info "issuer     : $($cert.Issuer)"
Info "SHA-1      : $($cert.Thumbprint)"
Info "SHA-256    : $($cert.GetCertHashString('SHA256'))"
Info "valid      : $($cert.NotBefore) .. $($cert.NotAfter)"
Info "self-signed: $($cert.Subject -eq $cert.Issuer)"

if ($cert.Subject -notmatch 'Apple') {
    Bad "the extracted root is not an Apple certificate - refusing to install it"
    Remove-Item $tmp -Force -ErrorAction SilentlyContinue
    exit 1
}
if ($cert.Subject -ne $cert.Issuer) {
    Bad 'the extracted certificate is not self-signed - refusing to install it'
    Remove-Item $tmp -Force -ErrorAction SilentlyContinue
    exit 1
}

$store = New-Object System.Security.Cryptography.X509Certificates.X509Store('Root', 'CurrentUser')
$store.Open('ReadOnly')
$already = @($store.Certificates | Where-Object { $_.Thumbprint -eq $cert.Thumbprint })
$store.Close()
if ($already.Count -gt 0) {
    Good 'this exact certificate is already in CurrentUser\Root'
    Remove-Item $tmp -Force -ErrorAction SilentlyContinue
} else {
    if (-not $Force) {
        Write-Host ""
        Write-Host "  About to trust the certificate above for the CURRENT USER only." -ForegroundColor Yellow
        $answer = Read-Host "  Type Y to install, anything else to abort"
        if ($answer -notmatch '^[Yy]') { Note 'aborted'; Remove-Item $tmp -Force -ErrorAction SilentlyContinue; exit 1 }
    }
    Head 'Step 3 - install into CurrentUser\Root'
    & certutil.exe -user -addstore -f Root $tmp | Out-Null
    $store.Open('ReadOnly')
    $installed = @($store.Certificates | Where-Object { $_.Thumbprint -eq $cert.Thumbprint })
    $store.Close()
    if ($installed.Count -gt 0) {
        Good "installed: $($cert.Subject)"
        Info "to undo: certutil -user -delstore Root $($cert.Thumbprint)"
    } else {
        Bad 'installation did not take effect'
        Remove-Item $tmp -Force -ErrorAction SilentlyContinue
        exit 1
    }
    Remove-Item $tmp -Force -ErrorAction SilentlyContinue
}

Head 'Step 4 - verify'
if (Test-GsaTls) {
    Good "$TestHost now validates"
} else {
    Bad "$TestHost still does not validate"
    exit 1
}
