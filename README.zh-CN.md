# Apple Music for Windows 瞬间跳歌：根因与修复工具集

[English](README.md) | **简体中文**

**一句话结论** —— Apple Music for Windows 每首歌只停留 0.5~1.5 秒就跳到下一首，而且全程没有声音。我们定位到的原因不是采样率、网络或区域：客户端**无法把 Anisette/ADI 设备身份写回磁盘**，因此拿不到 DRM 播放许可（lease），把每首歌都判成"加载失败"并立刻切歌。

本仓库的验证环境：Windows 11 Pro Insider build `26220.9587`，Microsoft Store 版 Apple Music `1.1540.23042.0`（内部版本 `MusicDesktopWin_Final-1.6.4.90`）。当时 Store 渠道最新版本与本机相同，所以"升级客户端"这条路走不通。以下内容来自一台机器的完整排查记录，并附有修复这套问题的工具——动手前请先看[局限与免责](#局限与免责)。与 Apple 无隶属关系。

完整证据链见 [docs/ROOT-CAUSE.md](docs/ROOT-CAUSE.md)。

## 怎么确认你遇到的是同一个问题

- 选中一首歌后界面显示正在播放，但没有声音；大约 1 秒内播放器跳到下一首，播放位置从未推进。
- 每一首歌、每个歌单、每张专辑都一样；登录、资料库、搜索、封面都正常。
- 客户端自带的 ETW 日志（`LocalState\Logs\*.etl`，用 `tracerpt` 转换为文本）里至少出现以下一个特征：`-45061`、`-45054`、`Anisette provisioning failed`、`err=7513`、`store-request error 7505`、`VisualState: CannotBePositioned`。

现在就可以跑两个只读检查（无需管理员）：

```powershell
# 1. 身份文件到底有没有被重写，还是时间戳一直冻着？
Get-ChildItem "$env:ProgramData\Apple Computer\iTunes\adi" -Filter *.pb |
    Select-Object Name, Length, LastWriteTime

# 2. 你的账户能不能写它们？
icacls "$env:ProgramData\Apple Computer\iTunes\adi\adi.pb"
```

正常环境下这些 `.pb` 文件会被客户端重写，你的账户也有修改权限。如果尝试播放几轮之后 `LastWriteTime` 仍停留在一个旧日期，且 `icacls` 显示你的账户只有读取/执行权限，那么本工具集针对的正是这种故障模式。运行 `Test-AppleMusicDRM.ps1` 几秒内即可确认。

## 真正出了什么问题

Apple Music 每播放一首歌，都要先用本机的 **Anisette/ADI 设备身份**向 Apple 换取这首歌的 DRM 播放许可，之后音频才能开始。设备身份保存在 `C:\ProgramData\Apple Computer\iTunes\adi\`，会被定期刷新，客户端必须把刷新后的副本**写回**去。

本次故障中，身份文件（`adi.pb`、`adi-23D740A6.pb`）的属主是 `BUILTIN\Administrators`，交互用户只有 `ReadAndExecute`。客户端能读到旧身份，但无法替换它。刷新失败，许可请求随之中止，播放器把每首歌都当成加载失败：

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

在其中一次抓取里，`OnNowPlayingItem changed` 在 13 秒内出现了 15 次，每一次都伴随 `VisualState: CannotBePositioned`；之后每首歌都记录 `store-request error 7505`。没有任何一首真正装载完成，所以播放位置始终不动。（`wth` 是客户端日志里的原始拼写，以上日志行均为原样引用。）

让结论成立的三个发现：

1. **身份文件从未被写入。** 连续 4 轮客户端运行之后，`adi.pb` 与 `adi-23D740A6.pb` 的修改时间仍然停留在 `2026-05-24`。
2. **写权限确实被拒绝。** 对这两个文件执行 `icacls /grant` 报 `Access denied`，`File::Open(ReadWrite)` 被拒绝。
3. **时间线与第三方 iOS 工具吻合。** Sideloadly 的 anisette 运行库目录 `%LOCALAPPDATA%\Sideloadly\an\` 创建于 `2026-05-24 11:26:50`；上述身份文件的最后修改时间是 `11:28:31`，相隔 101 秒；Sideloadly 自己的 `machine_id.txt` 创建于 `11:50:56`。这是时间线上的相关，不是抓到了写入事件。

此外还有两个问题，详见技术复盘：Sideloadly/i4Tools 写入的 5 个注册表重定向，以及 Windows 信任根库缺失 `Apple Root CA`。注册表清理被合并进了修复脚本，但我们无法单独归因它的作用——见[局限与免责](#局限与免责)。缺失根证书是另一个独立缺陷，有单独的脚本处理。

## 快速开始

在仓库目录下执行。如果 PowerShell 拒绝加载脚本，下面命令里的 `-ExecutionPolicy Bypass` 只对当次调用生效。

```powershell
# 1. 确认诊断。只读，无需管理员。
powershell -ExecutionPolicy Bypass -File .\Test-AppleMusicDRM.ps1

# 2. 修复。请在以管理员身份运行的 PowerShell 中执行。
#    脚本会先备份每一个将被改动的文件和注册表值，并生成回滚脚本。
powershell -ExecutionPolicy Bypass -File .\Fix-AppleMusicDRM.ps1

# 3. 播放一首歌至少一分钟，然后检查实际发生了什么。
powershell -ExecutionPolicy Bypass -File .\Verify-Playback.ps1
```

不想敲命令的话，仓库里也有双击即可运行的入口：`run-fix-as-admin.cmd` 会自动请求提权并执行修复；`check.cmd` 先体检、再验证播放；`sideloadly-weekly.cmd` 会先快照 Apple 身份状态，启动 Sideloadly，并在其退出后恢复快照。

执行第 2 步前请退出 Apple Music。修复动作包括：删除陈旧的身份文件（本次故障中是不可写的 `adi.pb` 与 `adi-23D740A6.pb`）和陈旧的 `SC Info\SC Info.txt`，然后递归授予 `BUILTIN\Users` 对 `C:\ProgramData\Apple Computer` 的修改权限；移除注册表中 5 个第三方库重定向值；重启 `AppleMobileDeviceService`。所有改动之前都会备份，并在备份目录旁生成回滚脚本。若想先看计划而不做任何改动，在修复命令后加 `-DryRun`。

然后启动 Apple Music 并播放。**不需要退出登录，也不需要重新登录。** 在修复后的机器上，客户端下次启动就重建了身份文件：`adi.pb` 531 B、`adi-23D740A6.pb` 458 B，属主为交互用户，重建时间 23:21:51。正常的结果是这样的：Windows 系统媒体会话（SMTC）显示该应用为 `Playing`，播放位置随墙上时间推进，单曲能连续播放数分钟，而不是每秒换一首。

如果你的机器上 `Apple Root CA` 也不在信任存储里、访问 `gsa.apple.com` 时 TLS 校验失败，可为当前用户安装（无需管理员）：

```powershell
powershell -ExecutionPolicy Bypass -File .\Install-AppleRootCA.ps1
```

证书从 `gsa.apple.com` 自己的 TLS 握手链中原样提取；如果 TLS 本来就能通过校验，脚本不会安装任何东西。信任前请核对 SHA-1 为 `611E5B662C593A08FF58D14AE22452D198DF6C60`、有效期至 2035-02-10。需要卸载时用 `-Remove` 运行同一脚本。这是一个独立的信任缺陷，不是跳歌循环的成因。

## 脚本清单

| 脚本 | 需要管理员 | 作用 |
|---|---|---|
| `Test-AppleMusicDRM.ps1` | 否 | 只读体检：身份文件与 `SC Info` 是否可写、是否存在第三方重定向、已安装的客户端包与日志位置。 |
| `Fix-AppleMusicDRM.ps1` | 是 | 诊断 + 修复 + 自动备份 + 生成回滚脚本。重置陈旧的身份文件、修正 `ProgramData` 的 ACL、移除第三方 DRM 库重定向、重启 `AppleMobileDeviceService`。`-DryRun` 只预览不改动；`-BackupRoot` 指定备份位置。 |
| `Verify-Playback.ps1` | 否 | 实时模式间隔 15 秒两次采样系统媒体会话（SMTC），确认同一首歌的播放位置确实在推进；`-AnalyzeLogs` 则改为统计最近 ETW 日志中的已知故障特征。 |
| `Install-AppleRootCA.ps1` | 否 | 把缺失的 `Apple Root CA` 装入当前用户的信任根；`-Remove` 可卸载，`-Force` 跳过确认提示。 |
| `SideloadlyGuard.ps1` | 否 | 在 Sideloadly 会话前快照 Apple 身份状态、会话后恢复并复检。`-Mode before` / `-Mode after` 分别对应前后，`-Mode check` 只报告状态。 |
| `AudioPrefs.ps1` | 否 | 切换无损与交叉淡入淡出（`-Lossless on/off`、`-Crossfade on/off`）。优先调用 Python 解释器；没有 Python 时会打印手动修改步骤与目标文件。 |

## 为什么常见建议在这里没用

故障发生在音频链路的上游：音频条目从未装载完成（`item done loading, err=7513`、`VisualState: CannotBePositioned`），流根本没有进入音频引擎。针对混音器、网络或应用包的调整，都改不到真正出问题的环节。

| 常见建议 | 本机结果 | 排除依据 |
|---|---|---|
| 把输出设备改成 44.1 kHz / 24-bit | 无效 | 通过真实的 Core Audio COM 接口实测：默认端点混音格式 48000 Hz / 32-bit float，已保存的设备格式 48000 Hz / 16-bit，采样率一致。独占模式原生支持 44.1 kHz / 16-bit 与 44.1 kHz / 24-bit。共享模式下 44.1 kHz 需要 `AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM`，这是正常的 WASAPI 契约，不是故障。 |
| 改代理 / DNS / CDN，或关掉 VPN | 无效 | mihomo 规则里 Apple 域名全部判为 DIRECT；直连与走代理下载同一个 AAC 流，字节数完全相同；关掉系统代理做 A/B，仍然每首都跳。 |
| 给应用加 UWP 回环豁免 | 不适用 | 该 Store 包以 `runFullTrust` 运行。 |
| 升级客户端 | 无可用修复 | Store 渠道最新版本与本机已装的 `1.1540.23042.0` 相同。 |
| 检查系统时钟偏差 | 已排除 | 实测。 |
| 检查硬件标识 | 已排除 | 实测有效。 |
| 检查 TPM 状态 | 已排除 | 设备管理器显示 TPM 2.0 状态 OK。 |

## 如果你也在用 Sideloadly 或 i4Tools

Sideloadly 会在 `%LOCALAPPDATA%\Sideloadly\an\` 下安装一套私有 anisette 运行库，配置里使用 `"anisette_provider": "LocalAnisette"`，并维护自己的 `machine_id.txt`。它和 i4Tools 还会写入 Apple 组件会读取的系统级库重定向：

| 注册表值 | 指向 |
|---|---|
| `HKLM\SOFTWARE\Apple Inc.\CoreADI` → `LibSidePath` | `...\Sideloadly\an\CoreADI.dll` |
| `HKLM\SOFTWARE\Apple Inc.\CoreFP` → `LibSidePath` | `...\Sideloadly\an\CoreFP.dll` |
| `HKLM\SOFTWARE\Apple Inc.\CoreFP` → `Libi4CFPath` / `LibiiiiPath` | i4Tools 的 `CoreFP.dll` |
| `HKLM\SOFTWARE\Apple Inc.\Apple Application Support` → `InsSideDir` | Sideloadly 目录 |

在受影响机器上，Apple Music 加载的是**自己包内**的 `CoreADI64.dll 7.2.0` 与 `CoreFP.dll 4.2.1`（通过进程已加载模块路径核实），所以这些注册表值并没有替换掉客户端自己的库。我们能证明的是 `C:\ProgramData\Apple Computer\iTunes\adi\` 下的状态不可写，而该状态的时间戳与 Sideloadly 在同一次会话里搭建 anisette 运行库吻合。

如果你两个工具都要用：

1. 保持 Apple 状态目录可写。每次用过 Sideloadly 或 i4Tools 之后重跑 `Test-AppleMusicDRM.ps1`。
2. 完成一次性修复后，用 `SideloadlyGuard.ps1 -Mode before` 与 `-Mode after` 把 Sideloadly 会话包起来：守卫会在会话前快照身份状态、会话后恢复并复检；`-Mode check` 只报告当前状态。
3. 把注册表清理当作一次尽力而为的重置，而非已被证明的必要步骤。ACL 修复与注册表移除是在同一步完成的，无法把恢复单独归因于注册表部分。

## 局限与免责

- **只验证了一台机器、一套配置。** 证据来自单台主机的观察，足以解释这台机器的故障，但不能证明普遍性，也不能覆盖跳歌的所有可能原因。
- **"写不回去"这一机制是推断，不是系统调用级追踪。** 我们没有抓到一条明确写着"写身份文件失败"的日志。结论建立在三点之上：修改时间冻结、`File::Open(ReadWrite)` 被明确拒绝、以及移除障碍并重建文件后播放恢复。`-45054` 按观测到的形式记录，我们并不声称知道 Apple 对该错误码的内部定义。
- **注册表重定向未能单独归因。** ACL 修复与注册表清理是一起做的。事后的继承检查已生效——`C:\ProgramData\Apple Computer` 下新建文件自动带 `BUILTIN\Users:(I)(M)`——所以"身份文件不可写"这一致命条件在该目录树内结构上不会再出现；但那 5 个注册表值对 Apple Music 的直接影响仍未证实。
- **脚本会修改系统状态。** `Fix-AppleMusicDRM.ps1` 会删除文件、修改 ACL、移除 `HKLM` 下的值。它会在改动前备份，并生成回滚脚本，但请先审阅再运行，并保留备份。使用风险自负，不提供任何担保。
- **缺失 Apple Root CA 是独立缺陷。** 在存在同样缺口的机器上安装它，修复的是 `gsa.apple.com` / `init.push.apple.com` 的 TLS 校验；不声称它本身能修好跳歌。
- **证书处理。** `Install-AppleRootCA.ps1` 信任的是 Apple TLS 端点当时给出的证书。运行前请像对待任何要加入信任存储的证书一样，核对上面列出的 SHA-1。
- 与 Apple、Sideloadly、i4Tools 均无隶属关系。Apple Music 及相关商标归 Apple Inc. 所有。

## 反馈

如果它修好了你的播放，或者没修好，欢迎开 issue，并附上 `Test-AppleMusicDRM.ps1` 的输出与相关日志特征，这有助于区分不同变体。

<!-- TODO: add issue link -->

## 许可证

MIT。见 [LICENSE](LICENSE)。
