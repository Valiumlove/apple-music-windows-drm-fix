# Root cause analysis: instant track skipping in Apple Music for Windows

**Status:** root cause identified and repaired on the affected machine.
**Scope:** one host, one client build, observational and hands-on evidence. No claim of universality — see [§9](#9-limitations-and-open-questions).
**Related:** [README](../README.md) · [README.zh-CN](../README.zh-CN.md)

---

## 1. Summary

Apple Music for Windows skipped every track after 0.5–1.5 seconds. Nothing was ever audible, and the playback position never advanced. The failure was not in the audio path, the network, the region, or the app package. It was in the client's **device identity persistence**:

> The client's Anisette/ADI identity state under `C:\ProgramData\Apple Computer\iTunes\adi\` was owned by `BUILTIN\Administrators` and readable but not writable by the interactive user. The client could never persist a refreshed identity. The Anisette provisioning session ended with error `-45054`, the per-track DRM lease request aborted with *"Anisette provisioning failed"*, and the player treated every item as a failed load.

The state was resolved by, as administrator:

1. deleting the unwritable identity files (`adi.pb`, `adi-23D740A6.pb`) and the stale `SC Info\SC Info.txt`,
2. recursively granting `BUILTIN\Users` modify access on `C:\ProgramData\Apple Computer`,
3. removing five third-party library redirection values from the registry,
4. restarting `AppleMobileDeviceService`.

After the repair the client rebuilt the identity files on its next launch and played a single track continuously for more than four minutes. **No sign-out or re-authentication was required.**

A second, independent defect was found and fixed: the machine's trust stores contained 58 root certificates and **zero** Apple roots, so `gsa.apple.com` failed with `UntrustedRoot` and `init.push.apple.com` with `PartialChain`. That is documented separately in [§8](#8-secondary-defect-missing-apple-root-ca).

---

## 2. Environment

| Item | Value |
|---|---|
| Operating system | Windows 11 Pro Insider, build `26220.9587` |
| Client | Apple Music for Windows, Store build `1.1540.23042.0`, internal `MusicDesktopWin_Final-1.6.4.90` |
| Update state | Store channel's latest build equaled the installed build; no update available |
| Identity state path | `C:\ProgramData\Apple Computer\iTunes\adi\` |
| Third-party software present | Sideloadly (private anisette runtime in `%LOCALAPPDATA%\Sideloadly\an\`), i4Tools |
| Observed failure rate | 15 `OnNowPlayingItem changed` events within 13 seconds in one capture |

**Evidence sources.** The client's own ETW logs under `LocalState\Logs\*.etl`, converted to text with `tracerpt`; ACL inspection with `icacls` and direct `File::Open(ReadWrite)` attempts; registry queries under `HKLM\SOFTWARE\Apple Inc.`; process module enumeration for the running client; the Windows system media session (SMTC) readout; and TLS chain inspection for `gsa.apple.com` and `init.push.apple.com`.

---

## 3. Symptom

- A track is selected; the UI reports it as playing; no audio is produced.
- The player advances to the next track within roughly 0.5–1.5 seconds. In one capture, `OnNowPlayingItem changed` occurred 15 times in 13 seconds.
- Every occurrence carried `VisualState: CannotBePositioned`, i.e. the track was never mounted, so there was no playback position to report.
- Library, artwork, search, and sign-in were unaffected. The failure was isolated to playback and lease acquisition.

An interval of one to two seconds does not indicate a buffering stall or a decoder error. It indicates that the client **abandoned** the item, which is what the log evidence in the next section shows.

---

## 4. Evidence

### 4.1 Client playback log

Converted from the client's ETW logs, the failure sequence is:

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

Then, for each following track: `store-request error 7505`. Track changes continued every 0.5–1.5 seconds while every item failed to finish loading.

Notes on the quotation:

- Lines are reproduced verbatim, including the client's own `wth` spelling.
- `StoreAnisetteProvisionMachineRequest` is the client asking Apple's provisioning service (`/auth/v1/otp/1.5/finish`) to (re)provision the machine identity.
- `ADIProvisioningEnd failed` and the `<underlyingError: Provisioning session returned error.>` line show the provisioning session itself not completing.
- `play> qos> error: 7513/-45054` is the same failure surfacing at the playback quality layer, and `item done loading, err=7513` is the player giving up on the item.

What this establishes: the client fails **before** any audio is handed to the audio engine. Sample-rate, mixer, and network tuning act downstream of this point and cannot fix it.

### 4.2 Identity state files and ACL

The Anisette/ADI identity is persisted in two files under `C:\ProgramData\Apple Computer\iTunes\adi\`. The observed state:

| Probe | Result |
|---|---|
| Owner of `adi.pb` and `adi-23D740A6.pb` | `BUILTIN\Administrators` |
| Effective access for the interactive user | `ReadAndExecute` |
| `icacls /grant` attempt on the files | `Access denied` |
| `File::Open(ReadWrite)` on the files | Rejected |
| `LastWriteTime` after four consecutive client runs | Unchanged at `2026-05-24` |
| `LastWriteTime` during those runs | Never moved; the client never successfully wrote the files |

The last row is the decisive observation: this was not a one-off corrupted file. Across four client launches the client **never once** rewrote the identity state, which is only possible if the write was denied every time. Together with the explicit open-for-write rejection, this places the failure at identity **write-back**, before the provisioning response can be committed.

### 4.3 Timeline relative to Sideloadly

| Timestamp | Event |
|---|---|
| `2026-05-24 11:26:50` | Sideloadly's anisette runtime directory `%LOCALAPPDATA%\Sideloadly\an\` created |
| `2026-05-24 11:28:31` | `adi.pb` and `adi-23D740A6.pb` last written — 101 seconds after the runtime directory was created |
| `2026-05-24 11:50:56` | Sideloadly's `machine_id.txt` created |

Sideloadly is configured with `"anisette_provider": "LocalAnisette"` and maintains its own `machine_id.txt`. The 101-second gap and the fact that the identity files' last write falls inside Sideloadly's setup window are consistent with the identity state having been written by that tooling, under an elevated context that left `BUILTIN\Administrators` as the owner.

This is a **timeline correlation**, not a captured write event: no ETW or filesystem telemetry was recorded at the moment those files were written. It is, however, the only component we identified on the machine that is configured to manage an anisette identity of its own.

### 4.4 Third-party registry redirections

Five values installed by Sideloadly/i4Tools were present:

| Registry key | Value name | Data |
|---|---|---|
| `HKLM\SOFTWARE\Apple Inc.\CoreADI` | `LibSidePath` | `...\Sideloadly\an\CoreADI.dll` |
| `HKLM\SOFTWARE\Apple Inc.\CoreFP` | `LibSidePath` | `...\Sideloadly\an\CoreFP.dll` |
| `HKLM\SOFTWARE\Apple Inc.\CoreFP` | `Libi4CFPath` | i4Tools' `CoreFP.dll` |
| `HKLM\SOFTWARE\Apple Inc.\CoreFP` | `LibiiiiPath` | i4Tools' `CoreFP.dll` |
| `HKLM\SOFTWARE\Apple Inc.\Apple Application Support` | `InsSideDir` | Sideloadly directory |

`CoreADI` is the Apple device identity (Anisette/OTP) component; `CoreFP` is the FairPlay DRM component. These values redirect Apple components to third-party implementations.

However, the running client was verified to have loaded its **own packaged** libraries: `CoreADI64.dll 7.2.0` and `CoreFP.dll 4.2.1`, confirmed through the process's loaded-module paths. So these redirections did not visibly substitute the client's DRM libraries in this process. Their direct effect on Apple Music is **not established** — see [§9](#9-limitations-and-open-questions).

### 4.5 Repair outcome (identity state)

After the repair, the same probes read:

| Probe | Result |
|---|---|
| Identity files | Rebuilt |
| Sizes | `adi.pb` 531 B; `adi-23D740A6.pb` 458 B |
| Owner | The interactive user |
| Timestamp | `23:21:51` |
| Parent tree ACL inheritance | New files under `C:\ProgramData\Apple Computer` inherit `BUILTIN\Users:(I)(M)` |

The per-user inheritance entry confirms that the condition which made the identity unwritable is structurally gone inside that tree: anything newly created there is modifiable by `BUILTIN\Users` from the moment of creation.

### 4.6 Playback verification

The client was started, one track was played, and the system media session (SMTC) was read:

| Observation | Value |
|---|---|
| SMTC status | `Playing`, app session for the Apple Music client |
| Position advance | 15.0 seconds of playback position over 15.0 seconds of wall-clock time |
| Track identity | Same track across the check |
| Continuous playback | More than 4 minutes on a single track |

During the fault, no track survived one second. This is the acceptance criterion that matters: observed playback continuity, not absence of log lines.

---

## 5. Causal model

```text
playback requested
  └─ per track: acquire DRM lease
       ├─ build request credential from the local ADI/Anisette identity
       │     └─ fails: "ADIOTPRequest failed with error -45061."
       ├─ client attempts machine re-provisioning
       │     ├─ request to auth.itunes.apple.com /auth/v1/otp/1.5/finish
       │     └─ session cannot complete: "ADIProvisioningEnd failed wth error -45054."
       ├─ lease request aborts: "lease request error Anisette provisioning failed."
       ├─ qos: "7513/-45054"; player: "item done loading, err=7513"
       └─ client marks the track failed and advances (0.5–1.5 s)
             └─ repeats identically for every track
```

**Why write-back is identified as the failing step:**

1. The two ADI state files are the client's persistent identity store, and the interactive user has no write access to them.
2. Four consecutive client runs left their modification times frozen at `2026-05-24`; no successful write ever occurred.
3. The provisioning session ends with `<underlyingError: Provisioning session returned error.>`, which is consistent with a session whose result cannot be persisted.
4. Removing the obstruction and letting the client rebuild the state restored playback, with no re-authentication.

**What is inferred rather than directly observed:**

- We did **not** capture a syscall-level or log-level statement of the form "failed to write `adi.pb`". The link between the `-45054` provisioning failure and the ACL denial is an inference from the four facts above.
- `-45054` is reported as observed. We make no claim about Apple's internal definition of that code, and no claim that the same code has only one cause on other machines.

---

## 6. Hypotheses ruled out

Each was checked with a measurement, not by changing settings and watching for luck.

| Hypothesis | Measurement | Conclusion |
|---|---|---|
| Sample rate / format mismatch | Real Core Audio COM measurements: default render endpoint `GetMixFormat()` = 48000 Hz / 32-bit float / 2 ch; saved `PKEY_AudioEngine_DeviceFormat` = 48000 Hz / 16-bit / 2 ch; exclusive-mode support matrix natively accepts 44.1 kHz / 16-bit and 44.1 kHz / 24-bit. Shared-mode 44.1 kHz requires `AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM` — normal WASAPI contract, not a fault. | Same sample rate on both sides; no mismatch. Irrelevant anyway, because no item ever loads. |
| Proxy / CDN / DNS | Apple domains matched the proxy rules as DIRECT; direct and proxied downloads of the same AAC stream had identical byte counts; with the system proxy off, an A/B run still skipped every track. | Excluded. |
| UWP loopback isolation | Package runs with `runFullTrust`. | Not applicable. |
| Outdated client | Store channel version query: latest build = installed `1.1540.23042.0`. | No update available; not the cause. |
| System clock skew | System time measured; no meaningful skew. | Excluded. |
| Invalid hardware identifiers | Firmware/OS identifiers checked. | Valid; excluded. |
| TPM problem | Device Manager reports TPM 2.0 status OK. | Excluded. |

The audio-format and network items deserve emphasis because they are the most frequently suggested fixes: both were measured directly and neither could have been the cause of an item that never finishes loading.

---

## 7. Repair

### 7.1 Automated

Run `Fix-AppleMusicDRM.ps1` from an elevated PowerShell. It diagnoses, backs up everything it touches, performs the steps below, and writes a rollback script. Add `-DryRun` to preview the plan without changing anything. See the [README](../README.md#quick-start) for the exact invocation.

### 7.2 Manual equivalent

The steps below mirror what the script does. The script also creates the backups and the rollback script; if you do this by hand, preserve the state before deleting anything.

```powershell
# Elevated PowerShell.

# 0) Back up first (the script does this automatically).
reg export "HKLM\SOFTWARE\Apple Inc." "$env:USERPROFILE\Desktop\apple-inc-backup.reg"
Copy-Item "C:\ProgramData\Apple Computer" "$env:USERPROFILE\Desktop\AppleComputer-backup" -Recurse

# 1) Remove the stale, unwritable identity state and the FairPlay machine record.
Remove-Item "C:\ProgramData\Apple Computer\iTunes\adi\adi.pb" -Force
Remove-Item "C:\ProgramData\Apple Computer\iTunes\adi\adi-23D740A6.pb" -Force
Remove-Item "C:\ProgramData\Apple Computer\iTunes\SC Info\SC Info.txt" -Force

# 2) Let ordinary users modify the tree so the client can persist a new identity.
icacls "C:\ProgramData\Apple Computer" /grant "*S-1-5-32-545:(OI)(CI)M" /T

# 3) Remove the five third-party library redirections.
Remove-ItemProperty "HKLM:\SOFTWARE\Apple Inc.\CoreADI" -Name LibSidePath
Remove-ItemProperty "HKLM:\SOFTWARE\Apple Inc.\CoreFP" -Name LibSidePath
Remove-ItemProperty "HKLM:\SOFTWARE\Apple Inc.\CoreFP" -Name Libi4CFPath
Remove-ItemProperty "HKLM:\SOFTWARE\Apple Inc.\CoreFP" -Name LibiiiiPath
Remove-ItemProperty "HKLM:\SOFTWARE\Apple Inc.\Apple Application Support" -Name InsSideDir

# 4) Restart the Apple device service so the client picks up the new state cleanly.
Restart-Service AppleMobileDeviceService
```

The `*S-1-5-32-545` form is the language-independent SID for `BUILTIN\Users`; the command works on non-English Windows installations. `/T` applies the change recursively.

There is nothing to reconfigure in the client: the identity is rebuilt automatically on the next launch. In this incident that rebuild happened at `23:21:51`.

### 7.3 Acceptance criteria used

| Check | Passing result |
|---|---|
| Identity files | Rebuilt, owned by the interactive user, nonzero size (`adi.pb` 531 B, `adi-23D740A6.pb` 458 B in this run) |
| SMTC | The Apple Music session reports `Playing` |
| Position | Advances roughly 1:1 with wall-clock time |
| Track | A single track continues for minutes, not 0.5–1.5 seconds |
| Sign-in | Not required; no sign-out/re-login step was performed |

`Verify-Playback.ps1` automates the SMTC and ETL parts of this check.

---

## 8. Secondary defect: missing Apple Root CA

This is a separate finding, fixed during the same investigation, with its own installer and rollback. It is **not** claimed to be the cause of the skipping loop.

**Observation.** The machine's root stores contained 58 certificates and **none** from Apple:

- `gsa.apple.com` — chain ends at an untrusted root: `UntrustedRoot`.
- `init.push.apple.com` — incomplete chain: `PartialChain`.

**Fix.** The root certificate was extracted unchanged from the TLS handshake chain that `gsa.apple.com` itself presents, and installed into the **current user's** root store, which requires no administrator rights:

```powershell
certutil -user -addstore Root <path-to-Apple Root CA .cer>
```

`Install-AppleRootCA.ps1` performs the same operation: it refuses anything that is not an Apple, self-signed root, installs only if TLS does not already validate, and re-tests the endpoint afterwards. Review the printed fingerprint before confirming.

Certificate facts recorded during the repair:

| Property | Value |
|---|---|
| Subject | `Apple Root CA` |
| SHA-1 thumbprint | `611E5B662C593A08FF58D14AE22452D198DF6C60` |
| Valid until | `2035-02-10` |
| Post-install result for `gsa.apple.com` | `policyErr=None` |

**Rollback.**

```powershell
certutil -user -delstore Root 611E5B662C593A08FF58D14AE22452D198DF6C60
```

Or run `Install-AppleRootCA.ps1 -Remove`, which deletes the Apple roots it finds in the per-user store. Whether a missing Apple root contributes to Anisette provisioning failures on other machines is **not established** here; on this machine it was treated as an independent trust defect.

---

## 9. Limitations and open questions

1. **Single host.** Every observation comes from one Windows 11 Insider machine and one client build. The causal chain explains this machine; other machines may reach the same symptom through different means.
2. **Inference at one link.** The ACL denial is proven; the provisioning failure is logged; the causal link between them is inferred. No telemetry captured the exact moment a write was refused.
3. **Registry attribution missing.** The ACL repair and the removal of the five redirections were performed together. Recovery cannot be attributed to the registry change. Since the client loaded its own DRM libraries, the redirections may be irrelevant to Apple Music entirely. ACL inheritance was verified afterward, so the fatal condition cannot recur in that tree regardless.
4. **Trigger history is circumstantial.** The Sideloadly timeline is strongly suggestive (runtime directory created, identity files last written 101 seconds later) but no write event was captured. An elevated context created by some other process could produce the same ownership/ACL state.
5. **Error-code semantics unknown.** `-45061`, `-45054`, `7505`, and `7513` are quoted exactly as the client emitted them. No assertion is made about their internal definitions.
6. **Generalization warning.** The absence of `Anisette provisioning failed` in a log means this analysis does not apply. Do not apply the repair to unrelated skipping causes.

---

## Appendix A — verbatim log excerpt

Representative per-track sequence after playback was requested, reproduced from the converted ETW output:

```text
OnNowPlayingItem changed
VisualState: CannotBePositioned
ADIOTPRequest failed with error -45061.
StoreAnisetteProvisionMachineRequest
    https://auth.itunes.apple.com/auth/v1/otp/1.5/finish
ADIProvisioningEnd failed wth error -45054.
StoreAppleMusicDownloadAndLease(...) Ignored base response due to error Anisette provisioning failed. <underlyingError: Provisioning session returned error.>
play> lease> **ERROR** lease request error Anisette provisioning failed.
play> qos> error: 7513/-45054
play> cm> ***ERROR*** item done loading, err=7513
```

Repeat pattern observed for the follow-up tracks:

```text
OnNowPlayingItem changed          (15 occurrences in 13 seconds)
VisualState: CannotBePositioned   (accompanying each occurrence)
store-request error 7505          (per track)
```

---

## Appendix B — probe commands

Read-only checks used during the investigation. Run them in a normal, non-elevated PowerShell.

```powershell
# Identity state: names, sizes, timestamps, ACLs.
Get-ChildItem "$env:ProgramData\Apple Computer\iTunes\adi" -Filter *.pb |
    Select-Object Name, Length, CreationTime, LastWriteTime
icacls "$env:ProgramData\Apple Computer\iTunes\adi"

# Can the current user open the identity file for writing?
$p = "$env:ProgramData\Apple Computer\iTunes\adi\adi.pb"
try   { $fs = [IO.File]::Open($p, 'Open', 'ReadWrite'); $fs.Dispose(); 'WRITABLE' }
catch { "NOT WRITABLE: $($_.Exception.Message)" }

# Third-party redirections.
Get-ItemProperty "HKLM:\SOFTWARE\Apple Inc.\CoreADI" LibSidePath
Get-ItemProperty "HKLM:\SOFTWARE\Apple Inc.\CoreFP" LibSidePath, Libi4CFPath, LibiiiiPath
Get-ItemProperty "HKLM:\SOFTWARE\Apple Inc.\Apple Application Support" InsSideDir

# Loaded DRM libraries of the running client (module paths).
Get-Process | Where-Object ProcessName -like '*Music*' |
    ForEach-Object { $_.Modules } |
    Where-Object ModuleName -like 'Core*' |
    Select-Object ModuleName, FileName

# Apple roots in the machine and user trust stores.
Get-ChildItem Cert:\LocalMachine\Root, Cert:\CurrentUser\Root |
    Where-Object Subject -like '*Apple*' |
    Select-Object Subject, Thumbprint
```

The playback-log side is automated by `Verify-Playback.ps1`; it reads the client's ETL output and the SMTC state rather than asking you to eyeball a text dump.
