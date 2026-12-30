# 日常使用流程

## 总览

```text
上游版本 -> 下载 -> 解压 -> 组装 PAF -> 编译 .paf.exe
           \______________ 本仓库自动完成 ______________/
```

本仓库只负责产出 `.paf.exe`；安装、刷新菜单由用户自行完成。

## 快速开始

仓库根目录执行（首次或换机器先跑 bootstrap；各参数含义见 [README](../README.md#快速开始)）：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\bootstrap.ps1
.\scripts\check.ps1
.\scripts\build.ps1 -App netcatty -DryRun
.\scripts\build.ps1 -App netcatty
.\scripts\build.ps1 -App all
```

## 构建阶段做了什么

1. 按 `version.probe` 确定版本：`github` / `urlYaml` / `urlHtml` 按各自 feed 联网解析（含固定直链的官网页面）；`fixed` 直接用 `version.installed`，不查网络。所有联网 probe 都是**先拿版本号**，再取字节。
2. 按 `bytes.source` 取字节：`download` 联网下载（URL 由 probe 解析）；`archiveCache` 下载到 `bytes.path` 缓存并复用（`files\...` 应用内 git 跟踪，`downloads\...` 或空 git 忽略，跟踪状态由路径派生）；`localArchive` 取 git 跟踪的官方 zip 并校验 `bytes.sha256` pin（不符即报错，防上游换字节/损坏）；`localDir` 取 git 跟踪的已解压目录（manifest 记稳定目录树哈希，不支持单文件 pin）。`bytes.sha256` 是可选 pin。联网下载的主程序包和 `BundledFiles` 落 `downloads\` 并复用缓存，按 `bytes.sha256` > GitHub asset `digest` > 缓存 sidecar 校验，首次下载/命中旧缓存时记录 `downloads\<file>.sha256`，之后命中先校验（不符则删缓存重下）。这是 fail-closed：若上游同版本替换文件，只有 sidecar 基线需要同时删除 `downloads\<file>` 和 `downloads\<file>.sha256` 再重建；若锚点是 config 的 `bytes.sha256` 或 GitHub digest，应先核对上游并更新 pin，删缓存不会改变预期值。报错会按锚点来源给出对应步骤和完整路径。
3. 按 `shape.type` 组装（必须与 `bytes.source` 匹配：`localDir` 配 `directory`，`localArchive`/`archiveCache`/`download` 配 `archive` 或 `singleFile`）：`archive` 用 7-Zip 解到 `staging\<AppId>_<时间戳>\_extract`（`localArchive` 用 `_local_extract`；`archiveCache` 与 `download` 共用 `_extract`），`shape.archiveRoot=auto` 时按 `shape.mainExe` 定位程序根目录；`directory` 直接复制；`singleFile` 把单个 EXE 放到 `App\<AppDir>\`。`Read-AppConfig` 把三维投影成引擎内部字段，哈希/缓存/溯源算法对三维无感。
4. `robocopy` 复制程序文件，排除 `DataDirectories` 和构建中间产物，显式复制顶层隐藏文件；`resources\` 覆盖后，`BundledFiles` 从 URL 下载覆盖进 `App\<AppDir>\`；`hooks\pre-build.ps1` 可在此时改写版本/URL。
5. 写 `appinfo.ini`、`Launcher\<AppId>.ini`（含可选 `RunAsAdmin`、`CommandLineArguments`、`WorkingDirectory`、`SplashTime`）、`installer.ini`，复制图标与 `help.html`；若 `apps\<id>\resources\splash.jpg` 存在，复制到 `App\AppInfo\Launcher\splash.jpg`，PortableApps Launcher 会在启动时显示 1500ms（默认）或 `SplashTime` 指定的毫秒数；`hooks\pre-package.ps1` 在 metadata 写入前执行。启动图可用 `.\scripts\generate_splash.py` 依据各应用图标批量生成（需 Pillow）。
6. 调官方 `makensis.exe` 编译 launcher/installer，产出 `output\<AppId>_<版本>.paf.exe`；`hooks\post-package.ps1` 在打包后执行。

## 检查更新

```powershell
.\scripts\check.ps1
```

输出 `App / Installed / Latest / Update / Released`，并写入 `logs\check-latest.json`。`check.ps1` 读的是 `config.json` 的 `version.installed`——安装新版后用 `.\scripts\check.ps1 -App <name> -MarkInstalled <版本>` 回写该字段，否则仍报旧版本。**联网 probe 的 check 只读版本、不下载字节、不改仓库**（`urlHtml` 抓几 KB 网页）；`fixed` probe 永远显示 `no`。`-FailOnUpdate` 让 CI/计划任务在有更新或错误时以退出码 1 结束。

### 版本化字节缓存（archiveCache）

所有联网应用都遵循同一流程：**先抓版本 → 按版本查缓存 → 命中即用 → 未命中才下载**。版本化缓存统一用 `bytes.source=archiveCache` + `bytes.path` 含 `{version}` 占位符（如 `files\hashmyfiles-{version}.zip` 或 `downloads\coretemp-{version}.zip`）；`bytes.source=download` 仅用于 URL 本身已带版本、无需复用缓存的应用，落在 git 忽略的 `downloads\`。两者共用 `Invoke-Download` 的命中/校验逻辑：

- `check.ps1`：只抓版本号（几 KB 网页/API），**不下载字节、不改仓库**。
- `build.ps1`：解析版本后把 `{version}` 替换成实际版本算出缓存路径 → 文件存在且哈希一致（pin 或 sidecar）就直接用，**不联网**；否则下载到该路径、记录 sidecar，并删除其它版本的旧缓存（只留当前版本）。`files\...` 由 git 跟踪；`downloads\...` 或留空落在 git 忽略的 `downloads\`。
- 钉版本加 `bytes.sha256`（Hash 已加）：缓存字节按 pin 校验，上游换字节报 anchor 为 `config` 的失配；未钉版本（HashMyFiles）靠首次记录的 sidecar 做 TOFU 基线。
- 离线重建（`-NoUpdateCheck`）用 `version.installed` 算缓存路径，只读已落盘缓存，不联网；缓存缺失会尝试按溯源 URL 下载。

`fixed` probe 的离线源（`bytes.source: localDir` 的 HFS2 / AirPlay，`localArchive` 的 Bandizip 6 / Honeyview）不联网、不走缓存，直接从 git 跟踪的目录/ZIP 构建；`localArchive` 的 pin 校验本地字节完整性。

构建会改变时间戳，导致同一版本的 `.paf.exe` 哈希每次都不同。每个 `output\*.paf.exe` 旁的 `.manifest.json` 是**状态唯一来源**（随仓库提交，不另维护 README 汇总表）：记录上游 URL/SHA256、来源类型与哈希来源、脚本/7-Zip/官方工具包/构建输入指纹、构建时间、产物哈希和 `-Verify` 状态；要查已打包应用与校验哈希看这些 manifest 或对应 Release 的 manifest 资产。`-NoUpdateCheck` 只在 config 没有显式 pin 时从它回退 URL/哈希。`-Verify` 失败的产物会被隔离到 `output\_failed\`。未重新构建的旧 manifest 仍是 legacy schema（`asset-digest-or-sidecar`、无构建输入指纹/`verified`），只读消费照常工作；`-Force -Verify` 重建后升级为新 schema。

**旧版本自动清理**：某应用成功构建出新版本后，`build.ps1` 自动删除 `output\` 里该应用**更旧版本**的 `.paf.exe` 与 manifest（按清单内容里的 `appId` / `version` 判定，不按文件名；只删严格更旧的，重建旧版不会误删新版；坏清单跳过保留待查）。因此仓库里每个应用始终只留当前版本，历史版本由 GitHub Release 保存。`-NoPruneStale` 可关闭该行为。

## CI 按应用增量构建与 Release

`.github/workflows/build.yml` 是**三个 job**，每个只做一件事：

1. **detect**（只读）：决定本次构建哪些应用，并把每个应用的版本/URL/SHA **解析好**写进 plan（`apps` 输出）。push 用 `dorny/paths-filter@v4` 按 `apps/<name>/**` 判断目录变化；schedule 逐个探测版本，仅当 `<AppId>-<版本>` 的 Release 不存在时纳入；手动按 `apps` 选子集。改 `scripts/**`、workflow 或 `_template` 则重建全部。detect 只读网页/API 文本，不下载 ZIP，不写 git。schedule 为每天 2 次（`17 2,14 * * *`，即北京时间 10:17/22:17，避开整点以降低 GitHub 高峰延迟/丢弃），新版本最多落后约 12 小时；public 仓库 Actions 分钟数虽免费，但每次 detect 探测约 21 个上游，频率再高主要压力在上游限流而非 Actions 成本，`concurrency: paf-build` 串行也会让过密 schedule 排队堆积，故不设更短间隔。
2. **build**（matrix 并行）：`fromJSON(needs.detect.outputs.apps)` 一个 leg 一个应用。每个 leg checkout 默认 commit（**不用 `ref: main`**），bootstrap 工具后调 `publish.ps1 -PlanEntry <该应用 plan 条目>`：build.ps1 用 plan 里解析好的版本/URL/SHA 构建（`-PlanEntry`，不再联网探测版本），`-Verify` 通过后发 `<AppId>-<版本>` Release，assets 只有该应用的 `.paf.exe` + manifest。leg 不写任何 git 状态，所以 17 个并行 leg 不会抢 main。fail-fast 关闭，单个失败不影响其它。
3. **finalize**（一次写回）：`if: always()`，即使部分 leg 失败也跑，只处理 Release 确实存在且 manifest 版本匹配 plan 的应用。对每个应用从该 Release 下载几 KB manifest 到临时目录，读字段：`version` → `config.json` 的 `version.installed`；把 manifest 复制到 `output\*.manifest.json` 作为状态唯一来源；git 跟踪的 archiveCache 应用从 config 的 `bytes.path` 识别（不依赖 manifest 额外字段），按 `upstreamUrl`/`upstreamSha256` 用 `Invoke-Download` 还原到该版本化路径（哈希命中零网络）并清理旧版本。然后提交 `apps\*\config.json` / `output\*.manifest.json` 和**确实恢复过缓存**的应用的 `files\`，push 一次。其他应用手工维护的 `files\` 输入不会被扫入。`.paf.exe` 仍 gitignore，只在 Release 分发；`GITHUB_TOKEN` 推送不触发 workflow，回写不成环。缓存还原若因上游漂移失败只告警跳过，不阻断其他应用的状态回写。

三个 job 都用**默认 checkout（触发 commit）**，没有 `ref: main`、没有跨 runner 状态猜测、没有 artifact、没有指纹。manifest 的 `buildInputsSha256` 仅作溯源，不参与判定；目录变化由 push 的 git diff 捕获，版本变化由 Release tag 是否存在捕获。版本只在 detect 探测一次，build 和 finalize 全程消费现成值。

手动运行只有一个输入：`apps` = `all`（默认）或逗号分隔子集，如 `pixpin,snipaste`。目录名（`pixpin`）和 config Id（`PixPinPortable`）都接受，大小写不敏感。要重打同版本包，手动指定该应用即可。

本地可离线查看判定结果（不构建、不发布）：

```powershell
.\scripts\detect.ps1                                  # 计划任务视角：探测全部版本
.\scripts\detect.ps1 -Event push -Changed '["pixpin"]' # 模拟 push
.\scripts\detect.ps1 -Event workflow_dispatch -Apps pixpin,snipaste
```

会打印 `apps=`（构建矩阵 JSON 数组，每个条目含 `app/id/version/tag/url/fallback/sha256/shaSource`）、`ids=`、`count=`，并写 `logs\build-plan.json` / `logs\check-latest.json`。matrix leg 用 `toJSON(matrix.app)` 把单个条目传给 `publish.ps1 -PlanEntry`，finalize 用整个 `apps` 数组。

> 切换到新 tag 格式后，旧 Release 的名称不同，第一次计划任务会为每个应用各建一个 `<AppId>-<版本>` Release（一次性全量）；之后只有版本变化或目录变化才会重建。

## 常见问题

| 现象 | 原因 / 处理 |
|---|---|
| PortableApps 更新器看不到这些软件 | 正常，第三方 AppId 不在官方中央数据库；用 `check.ps1` + `build.ps1` + 手动安装 |
| `App\DefaultData\` 是干什么的？ | PortableApps Launcher 的初始数据目录：随 `App\` 打包，只在首次运行（Launcher 自己的 `Data\settings` 不存在）时按原结构复制到 `Data\`，之后不再复制，避免覆盖用户数据。初始配置/模板放这里，不要放 `PAF\Data\`（标准安装器不打 `Data\`）。`SeedDataFiles` 只是自动生成它的便捷字段。覆盖安装旧目录不会重新复制，需全新安装或卸载清理 `Data\` 后重装。见实现说明 4.5 |
| 软件首次运行把设置写到系统目录 | 该软件要求数据目录内预先存在配置文件才进入便携模式。用 `SeedDataFiles` 把默认文件做成 `App\DefaultData\<Data键>\` 的初始数据，见实现说明 4.5 |
| 装完启动弹“后台服务离线” | 便携版通常不带后台服务；若同时首次运行仍写系统目录，多半是默认配置没生效、软件回退系统路径。按上行修好后卸载旧版、清遗留 `Data\` 重装。见实现说明 4.6 |
| 启动没有 splash 画面 | 确认 `apps\<id>\resources\splash.jpg` 存在且为 416×249 JPEG；构建会复制到 `App\AppInfo\Launcher\splash.jpg`。文件缺失时 Launcher 自动禁用 splash。可用 `.\scripts\generate_splash.py` 批量生成，或在 config.json 顶层设 `SplashTime`（正整数毫秒）调整时长 |
| 「固定到任务栏」是灰色 | `appinfo.ini` 需声明 `BaseAppID`，PA Platform v16+ 才允许固定；已统一启用。若仍灰色，确认安装的是带 `BaseAppID` 的较新 `.paf.exe` 并在平台里刷新菜单（F5）。少数自设动态 AppUserModelID 的应用（如 Arke）固定后会出现双图标，属已知取舍。详见实现说明 12 |
| 启动弹 `You can't [DirectoriesMove] settings` | 数据目录叫 `settings`，撞上 Launcher 保留键名。`DataDirectories` 用 `{Name: "<别的名字>", Target: "settings"}` 改 Data 键，`SeedDataFiles` 用 `{From, To}` 跟随。见实现说明 4.2 |
| `check.ps1` 一直提示旧版本 | `config.json` 的 `version.installed` 没更新 |
| 编译很慢 | Electron 应用约 100~190 MB，NSIS LZMA 压缩需几分钟，属正常 |
| Actions artifact 会不会占空间额度？ | 不会。本流程没有任何 `upload-artifact` / `download-artifact`；`.paf.exe` 始终只在 Release 资产里，finalize 只从 Release 下载几 KB 的 manifest，仓库只提交几 KB 的 manifest 和几百 KB 的版本化缓存 |
| 新增 tracked archiveCache 应用要注意什么？ | `bytes.path` 用 `files\xxx-{version}.zip` 放进 `apps\<app>\files\` 并 git 跟踪。finalize 从 config 的 `bytes.path` 识别这类应用，从该 Release 的 `upstreamUrl`/`upstreamSha256` 把新 ZIP 下载回 `files/` 并删旧版本，随当次提交写回 main（哈希命中时零网络）。上游防止缓存丢失，且版本没变时 build/finalize 都命中缓存、不会重复下载。不要用固定文件名或把大文件塞进 `files\` |
| NSIS 报超长路径 / 打不开 `.nativecodeanalysis.xml` | 已排除 `obj\`、`*.tlog`、`*.nativecodeanalysis.xml`、`*.lastbuildstate`；新软件如有类似文件继续补 `ExcludePaths` / `/XF` |
| 找不到主 EXE / 升级后 launcher 失效 | 以官方 zip 内实际文件名为准设 `shape.mainExePattern`；文件名带版本号的（MobaXterm）再设 `shape.launcherExe` 归一化 |
| launcher 启动失败 | 检查 `Launcher\<AppId>.ini` 的 `ProgramExecutable`，相对 `App\`、单反斜杠，如 `Netcatty\Netcatty.exe` |
| `staging\` 越来越多 | 跑 `.\scripts\clean.ps1` 看 dry-run 报告（每种目录组保留最新 2 个：构建目录与异常残留的 `<AppId>_verify_<时间戳>` 分开计），确认后加 `-Apply` 删除；可用 `-App <id>` 限定。脚本只认带时间戳的构建/verify 目录，不碰其它内容 |
| 上游同版本文件变化 / `SHA256 mismatch` | 看报错里的 `Anchor`：sidecar 基线才提示删 `downloads\<file>` **和** `downloads\<file>.sha256` 再重建；`manifest-sidecar`（旧 manifest 回退哈希）优先跑普通构建重新解析 URL/digest，或写显式 `bytes.sha256`（config pin 优先，manifest 仍提供 URL）；只有坚持 `-NoUpdateCheck` 离线重建时，先确认 manifest 里 `upstreamUrl` 指向目标版本（联网源 URL 只存在 manifest，冻结源还在 `bytes.url`），再删 manifest + 缓存 + sidecar 后重建；config pin / GitHub digest 不符先核对上游或更新 `bytes.sha256`（删缓存不会改变锚点）；`archiveCache` 按 `{version}` 命名缓存：若设了 pin 则按 pin 校验，未设 pin 时靠 sidecar，升级到新版本会下载新文件并清理旧版本缓存；工具/BundledFiles 固定哈希不符说明下载内容异常，不要删缓存绕过。无 digest 的 `urlHtml` probe（WinBox / MobaXterm / Core Temp）跑普通构建前先删旧 `downloads\<file>.sha256`：没有 digest 覆盖旧基线，缓存命中会先报 sidecar 失配（报错已提示删缓存 + sidecar），删后再构建即可 |
| 本地构建的 manifest 与 CI 重新生成的哈希不同 | 稳定字段漂移有两个来源：① CI 的 Windows runner 默认 `core.autocrlf=true`，把 LF 文本 checkout 成 CRLF，而 manifest 的 `toolchainSha256`/`configSha256` 按原始字节算 → 哈希不同；② 空的 `hooks\`/`resources\` 目录不被 git 跟踪，CI 上哈希是 `null`。已用仓库根的 `.gitattributes`（`* text=auto eol=lf` + 二进制例外）强制所有平台 checkout 字节一致，并给空目录放 `.gitkeep`（`Get-DirectoryTreeSha256` 会忽略它）。这些字段现在只是溯源信息，不再参与“要不要构建”的判定，所以哈希差异不会造成死循环。**新增 app 时**：若 `hooks\`/`resources\` 为空，务必放一个空 `.gitkeep`，保证 manifest 记录稳定 |

更深的实现细节和决策记录见[实现说明与踩坑记录](IMPLEMENTATION_NOTES.md)。
