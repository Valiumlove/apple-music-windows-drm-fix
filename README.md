# Apple Music for Windows: instant track skipping — root cause and repair toolkit

**English** | [简体中文](README.zh-CN.md)

**TL;DR** — If Apple Music for Windows drops every track after roughly 0.5–1.5 seconds without ever producing audio, the cause we found is not the sample rate, the network, or the region. The client cannot write its Anisette/ADI device identity back to disk, so it never obtains a DRM lease; it treats each track as a failed load and immediately advances to the next one.

Verified on Windows 11 Pro Insider build `26220.9587` with the Microsoft Store build of Apple Music `1.1540.23042.0` (internal `MusicDesktopWin_Final-1.6.4.90`). The Store channel had no newer build at the time, so updating the app was not an available fix. This repository documents one machine's incident end to end and provides the tooling that repaired it — see [Limitations](#limitations-and-disclaimer) before running anything. Not affiliated with Apple.

Full evidence chain: [docs/ROOT-CAUSE.md](docs/ROOT-CAUSE.md).

## Does this match your problem?

- A track is selected, the UI shows it as playing, but there is no audio. Within about a second the player moves to the next track, and the playback position never advances.
- It happens to every track, in every playlist and album. Sign-in, library, search, and artwork work normally.
- The client's own ETW log (`LocalState\Logs\*.etl`, converted with `tracerpt`) contains at least one of these signatures: `-45061`, `-45054`, `Anisette provisioning failed`, `err=7513`, `store-request error 7505`, or `VisualState: CannotBePositioned`.

Two read-only checks you can run right now (no admin):

```powershell
# 1. Are the identity files being rewritten, or frozen?
Get-ChildItem "$env:ProgramData\Apple Computer\iTunes\adi" -Filter *.pb |
    Select-Object Name, Length, LastWriteTime

# 2. Can your user write them?
icacls "$env:ProgramData\Apple Computer\iTunes\adi\adi.pb"
```

In a healthy setup those `.pb` files are rewritten by the client and your account can modify them. If `LastWriteTime` is frozen at an old date across several playback attempts and `icacls` shows only read/execute access for your account, this toolkit addresses your failure mode. `Test-AppleMusicDRM.ps1` confirms it in seconds.

## What is actually going wrong

Apple Music obtains a per-track DRM lease from Apple before audio can start. The lease request is authenticated with the machine's Anisette/ADI identity, stored in `C:\ProgramData\Apple Computer\iTunes\adi\`. That identity is refreshed periodically, and the client has to write the refreshed copy back.

In this incident the identity files (`adi.pb`, `adi-23D740A6.pb`) were owned by `BUILTIN\Administrators`, and the interactive user had only `ReadAndExecute`. The client could read the old identity but could not replace it. The refresh failed, the lease request aborted, and the player counted each track as a failed load:

```text
ADIOTPRequest failed with error -45061.
StoreAnisetteProvisionMachineRequest
    https://auth.itunes.apple.com/auth/v1/otp/1.5/finish
ADIProvisioningEnd failed wth error -45054.
StoreAppleMusicDownloadAndLease(...) Ignored base response due to error Anisette provisioning failed. <underlyingError: Provisioning session returned error.>
play> lease> **ERROR** lease request error Anisette provisioning failed.
play> qos> error: 7513/-45054
play> cm> ***ERROR*** item done loading, err=7513
```

`OnNowPlayingItem changed` fired 15 times in 13 seconds in one capture, every one of them with `VisualState: CannotBePositioned`; subsequent tracks logged `store-request error 7505`. Nothing ever finished loading, so the audio position never moved. (`wth` is the client's own spelling; log lines are quoted verbatim.)

Three findings made this conclusive:

1. **The identity files were never written.** After four consecutive client runs, `adi.pb` and `adi-23D740A6.pb` still carried their old modification time, `2026-05-24`.
2. **Write access was genuinely denied.** `icacls /grant` on those files failed with `Access denied`, and `File::Open(ReadWrite)` was rejected.
3. **The timeline points at third-party iOS tooling.** Sideloadly's anisette runtime directory, `%LOCALAPPDATA%\Sideloadly\an\`, was created on `2026-05-24 11:26:50`; the ADI files were last written `11:28:31`, 101 seconds later; Sideloadly's own `machine_id.txt` was created at `11:50:56`. That is a timeline correlation, not a captured write event.

Two further problems were present and are covered in the write-up: five registry redirections installed by Sideloadly/i4Tools, and a missing `Apple Root CA` in the Windows trust store. The registry cleanup is bundled into the fix, but we could not isolate how much it contributed — see [Limitations](#limitations-and-disclaimer). The missing root CA is an independent defect with its own script.

## Quick start

Run from the repository folder. If PowerShell refuses to load scripts, the `-ExecutionPolicy Bypass` flag below applies to that single invocation only.

```powershell
# 1. Confirm the diagnosis. Read-only, no admin.
powershell -ExecutionPolicy Bypass -File .\Test-AppleMusicDRM.ps1

# 2. Repair. Run this from an elevated PowerShell (Administrator).
#    Every file and registry value is backed up, and a rollback script is generated.
powershell -ExecutionPolicy Bypass -File .\Fix-AppleMusicDRM.ps1

# 3. Play one track for at least a minute, then check what actually happened.
powershell -ExecutionPolicy Bypass -File .\Verify-Playback.ps1
```

If you would rather not type commands, the repository also has double-click launchers: `run-fix-as-admin.cmd` requests elevation and runs the repair, `check.cmd` runs the health check and then the playback check, and `sideloadly-weekly.cmd` snapshots the Apple identity state, starts Sideloadly, and restores the snapshot when Sideloadly exits.

Quit Apple Music before step 2. The repair deletes the stale ADI identity files (in this incident, the unwritable `adi.pb` and `adi-23D740A6.pb`) and the stale `SC Info\SC Info.txt`, then grants `BUILTIN\Users` modify access on `C:\ProgramData\Apple Computer` recursively, removes the five third-party library redirections from the registry, and restarts `AppleMobileDeviceService`. Everything it touches is backed up first, and a rollback script is written next to the backup. To see the plan without changing anything, add `-DryRun` to the repair command.

Then launch Apple Music and play. **You do not need to sign out or sign back in.** On the repaired machine the client rebuilt the identity files on the next launch: `adi.pb` 531 B, `adi-23D740A6.pb` 458 B, owner set to the interactive user, rebuilt at 23:21:51. A healthy result looks like this: the Windows system media session (SMTC) reports the app as `Playing`, the playback position advances with wall-clock time, and a single track keeps playing for minutes instead of being replaced every second.

If your machine also fails TLS validation against `gsa.apple.com` because `Apple Root CA` is missing from the trust store, install it for the current user (no admin needed):

```powershell
powershell -ExecutionPolicy Bypass -File .\Install-AppleRootCA.ps1
```

The certificate is extracted from Apple's live TLS chain at `gsa.apple.com`; the script installs it only if TLS does not already validate. Verify that the SHA-1 is `611E5B662C593A08FF58D14AE22452D198DF6C60` and that it is valid until 2035-02-10 before trusting it. Run the script with `-Remove` to uninstall. This is a separate trust defect, not the cause of the skipping loop.

## Scripts

| Script | Admin required | What it does |
|---|---|---|
| `Test-AppleMusicDRM.ps1` | No | Read-only health check: identity and `SC Info` writability, third-party redirections, installed package, and where the client logs live. |
| `Fix-AppleMusicDRM.ps1` | Yes | Diagnoses, backs up, repairs, and generates a rollback script. Resets the stale identity files, fixes the `ProgramData` ACL, removes the third-party DRM library redirections, and restarts `AppleMobileDeviceService`. `-DryRun` previews without changes; `-BackupRoot` selects the backup location. |
| `Verify-Playback.ps1` | No | Live mode samples the Windows system media session (SMTC) twice, 15 seconds apart, to prove the position is actually advancing on the same track. `-AnalyzeLogs` counts the known failure signatures in recent ETW traces instead. |
| `Install-AppleRootCA.ps1` | No | Installs the missing `Apple Root CA` into the current user's trust store. `-Remove` uninstalls it; `-Force` skips the confirmation prompt. |
| `SideloadlyGuard.ps1` | No | Snapshots the Apple identity state before a Sideloadly session and restores it afterwards. `-Mode before` / `-Mode after` bracket the session; `-Mode check` only reports state. |
| `AudioPrefs.ps1` | No | Toggles lossless audio and crossfade (`-Lossless on/off`, `-Crossfade on/off`). Prefers a Python interpreter; without one it prints the manual steps and the file to edit. |

## Why the usual advice doesn't help here

The failure is upstream of the audio path: items never finish loading (`item done loading, err=7513`, `VisualState: CannotBePositioned`), so no stream ever reaches the audio engine. Fixes aimed at the mixer, the network, or the app package change nothing that matters.

| Common advice | Result on this machine | Why it was ruled out |
|---|---|---|
| Set the output device to 44.1 kHz / 24-bit | No effect | Measured through the real Core Audio COM interfaces: the default endpoint mix format was 48000 Hz / 32-bit float, the saved device format 48000 Hz / 16-bit — same sample rate. Exclusive mode natively supports 44.1 kHz / 16-bit and 44.1 kHz / 24-bit. In shared mode, 44.1 kHz requires `AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM`, which is the normal WASAPI contract, not a fault. |
| Change proxy / DNS / CDN, or turn the VPN off | No effect | Apple domains resolved DIRECT in the mihomo rules; a direct download and a proxied download of the same AAC stream had identical byte counts; with the system proxy off, an A/B run still skipped every track. |
| Exclude the app from UWP loopback restrictions | Not applicable | The Store package runs as `runFullTrust`. |
| Update the client | No fix available | The Store channel's latest build equaled the installed `1.1540.23042.0`. |
| Check for system clock skew | Ruled out | Measured. |
| Check hardware identifiers | Ruled out | Checked and valid. |
| Check TPM health | Ruled out | Device Manager reports TPM 2.0 as OK. |

## If you also use Sideloadly or i4Tools

Sideloadly installs a private anisette runtime under `%LOCALAPPDATA%\Sideloadly\an\`, is configured with `"anisette_provider": "LocalAnisette"`, and keeps its own `machine_id.txt`. It and i4Tools also register system-level library redirections that Apple components read:

| Registry value | Points at |
|---|---|
| `HKLM\SOFTWARE\Apple Inc.\CoreADI` → `LibSidePath` | `...\Sideloadly\an\CoreADI.dll` |
| `HKLM\SOFTWARE\Apple Inc.\CoreFP` → `LibSidePath` | `...\Sideloadly\an\CoreFP.dll` |
| `HKLM\SOFTWARE\Apple Inc.\CoreFP` → `Libi4CFPath` / `LibiiiiPath` | i4Tools' `CoreFP.dll` |
| `HKLM\SOFTWARE\Apple Inc.\Apple Application Support` → `InsSideDir` | Sideloadly directory |

On the affected machine, Apple Music loaded its own packaged `CoreADI64.dll 7.2.0` and `CoreFP.dll 4.2.1` (verified through the process's loaded-module paths), so these values did not appear to substitute the client's own libraries. What we could prove was the unwritable state under `C:\ProgramData\Apple Computer\iTunes\adi\`, and that state's timestamps fit Sideloadly's anisette runtime being set up in the same session.

If you need both tools:

1. Keep the Apple state tree writable. Re-run `Test-AppleMusicDRM.ps1` after any Sideloadly or i4Tools use.
2. After the one-time repair, bracket Sideloadly sessions with `SideloadlyGuard.ps1 -Mode before` and `-Mode after`; the guard snapshots the identity state and restores it afterwards, and `-Mode check` reports the current state.
3. Treat the registry cleanup as a best-effort reset, not a proven requirement. The ACL repair and registry removal happened in the same step, so the recovery cannot be attributed to the registry part.

## Limitations and disclaimer

- **One machine, one configuration.** The evidence is observational and comes from a single host. It is enough to explain that host's failure; it does not establish prevalence or cover every possible cause of skipping.
- **The failed-write mechanism is inferred, not syscall-traced.** We did not capture an explicit log line saying "could not write the identity file". The conclusion rests on the frozen modification times, the explicit `File::Open(ReadWrite)` denial, and the fact that removing the obstruction and rebuilding the files restored playback. `-45054` is reported as observed; we do not claim to know Apple's internal meaning for that code.
- **The registry redirections are not fully attributed.** The ACL repair and the registry cleanup were applied together. ACL inheritance was verified afterwards — newly created files under `C:\ProgramData\Apple Computer` now carry `BUILTIN\Users:(I)(M)` — so the fatal "unwritable identity file" condition cannot recur in that tree, but the five registry values' direct effect on Apple Music remains unproven.
- **The scripts modify system state.** `Fix-AppleMusicDRM.ps1` deletes files, changes ACLs, and removes `HKLM` values. It backs up what it changes and writes a rollback script, but review it first and keep the backup. Use at your own risk; there is no warranty.
- **The missing Apple Root CA is a separate defect.** Installing it repairs TLS validation for `gsa.apple.com` and `init.push.apple.com` on machines with the same gap; it is not claimed to fix the skipping loop by itself.
- **Certificate handling.** `Install-AppleRootCA.ps1` trusts what Apple's TLS endpoint presents. Verify the SHA-1 listed above before you run it, exactly as you would for any certificate you add to a trust store.
- Not affiliated with Apple, Sideloadly, or i4Tools. Apple Music and related marks belong to Apple Inc.

## Feedback

If this fixed your playback, or if it didn't, an issue with the `Test-AppleMusicDRM.ps1` output and the relevant log signatures would help narrow down variants.

<!-- TODO: add issue link -->

## License

MIT. See [LICENSE](LICENSE).
