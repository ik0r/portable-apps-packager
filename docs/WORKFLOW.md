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

构建会改变时间戳，导致同一版本的 `.paf.exe` 哈希每次都不同。每次构建后跑一次 `.\scripts\check.ps1 -RefreshHashes`：它从 `output\` 的产物 + 每个产物旁的 `.manifest.json` **合并** README 状态表（版本/哈希/显示名，按名排序，纯离线）。同 `appId` 只保留版本号最新的一份，匹配行更新、新行追加、其它行原样保留；`output\` 为空时直接跳过，新克隆仓库不会把表格清空。只有显式 `-PruneMissing` 才删除本地已无产物的行（空 `output\` 下拒绝执行）。构建清单 `.manifest.json` 记录上游 URL/SHA256、来源类型与哈希来源、脚本/7-Zip/官方工具包/构建输入指纹、构建时间、产物哈希和 `-Verify` 状态；`-NoUpdateCheck` 只在 config 没有显式 pin 时从它回退 URL/哈希。历史产物缺清单时 RefreshHashes 会自动回填一份标记为 `backfilled` 的精简清单。`-Verify` 失败的产物会被隔离到 `output\_failed\`。未重新构建的旧 manifest 仍是 legacy schema（`asset-digest-or-sidecar`、无构建输入指纹/`verified`），只读消费照常工作；`-Force -Verify` 重建后升级为新 schema。

## CI 增量构建与 Release

`.github/workflows/build.yml` 不再每次构建全部应用，而是按应用粒度判断：

1. **触发**：推送 `main`、每周日 18:00（北京时间）计划任务、手动 `workflow_dispatch`。
2. **判定**：`scripts\detect.ps1` 对每个应用联网解析版本，并计算稳定指纹 —— `config.json`（把 CI 回写的 `version.installed` 归一化掉）、`resources\` / `icons\` / `hooks\` / `files\`、共享脚本（build/common/verify/check/bootstrap/gh-helpers/splash 生成器等）与工具链 pin。`files\` 必须计入：HFS2 / AirPlay 的二进制、Bandizip 6 / Honeyview 的 ZIP、Hash / HashMyFiles 的 git 跟踪缓存都直接来自该目录，换文件但版本不变也必须重建。指纹拼上应用 Id 和版本得到 tag：`<AppId>-<版本>-<12位指纹>`。
3. **跳过/构建/仅同步**：`gh release view <tag>` 不存在 → 加入构建矩阵；存在但仓库状态落后（版本未回写、manifest 缺失，或 manifest 记录的 `buildFingerprint` / `buildInputsSha256` 与当前输入不符）→ 加入**仅同步**列表；存在且状态一致 → 跳过。指纹覆盖 `config.json` 非 `installed` 部分与共享脚本，因此“只改配置/工具链、版本不变”的重建也能自愈。旧 manifest 没有 `buildFingerprint` 字段时**转为 BUILD**（sync 同一份 legacy 清单永远无法推进状态），重建一次让新清单带上该字段。这条自愈路径保证某个 matrix job 失败或 sync 提交失败后，已成功发布的应用下一步能收敛，不会因 tag 已存在而永远卡住。
4. **发布**：每个应用只发布自己的 `.paf.exe` + `.manifest.json` 到自己的 Release，标题为 `<AppId> <版本>`。在 Release 列表搜索应用名即可下载对应安装包。force 重建时先构建、自检通过，再删除旧 Release 并重建，失败不会破坏旧包。
5. **回写**：**不上传 Actions artifact**（不占 artifact 配额，也不搬运几百 MB 的 `.paf.exe`）。sync job 用 `gh release download --pattern '*.manifest.json' --dir output` 从每个应用 Release 取回几 KB 的清单，并只把**真正下载成功**的应用 Id 传给同步脚本；全部应用都下载失败时跳过同步，失败的应用不会被检出里的旧清单顺带回写。同一 appId 同时存在新旧 manifest（版本升级时必然如此）按版本号取最新、时间戳破平手，与 README 合并规则一致。`check.ps1 -RefreshHashes -FromManifests` 按清单里的 `packageSha256` 刷新 README；`sync-and-commit.ps1 -Apps <已下载的 Id> -Plan <本次下载的清单列表> -FromManifests` 回写版本、按 Plan（而不是“版本号最大”）决定权威清单、在 sync 侧清理旧 manifest，并提交 `apps\*\config.json` / `README.md` / `output\*.manifest.json`，外加从 Release manifest 实际恢复的版本化 archiveCache（`hash` / `hashmyfiles`）；这些缓存按**精确路径**暂存，其他应用手工维护的 `files\` 输入不会被扫入。build 会用官方包替换旧版本 ZIP 并删除旧缓存，sync 根据 Release manifest 里的 `upstreamUrl` / `upstreamSha256` 从上游重新取回同样的小文件（不占 artifact 配额），避免 main 上 ZIP 停在旧版本；若上游已被新版本覆盖导致哈希不匹配，sync 只告警并跳过该项，不阻断其他应用同步，下次正常构建会重新探测版本。该缓存模板在指纹计算中被排除——版本本身已在 tag 里，这样 detect（下载前）与 manifest（下载后）的指纹才一致，不会循环 sync-only。代价是同版本缓存字节被手动替换不会被 detect 感知；但 build 时会用 manifest 的 `upstreamSha256` / sidecar 校验缓存，字节不符会重新下载，不会静默使用错误字节；若上游漂移导致 sync 跳过恢复，旧缓存会暂时留在 main，下次正常构建会纠正。判定是否同步只比较 `buildFingerprint` 这一个字段，`buildInputsSha256` 仅作溯源，避免两套口径互相打架。`GITHUB_TOKEN` 推送不会再次触发 workflow。sync 不要求整个 build 矩阵成功，部分失败时仍会同步已发布的应用。

手动运行有两个输入：

- `apps`：`all`（默认，只构建“有变化”的应用），或逗号分隔子集，如 `pixpin,snipaste`。目录名（`pixpin`）和 config Id（`PixPinPortable`）都接受，大小写不敏感。
- `force`：勾选后**所有选中应用都会重新构建**，包括 Release 已存在且仓库状态最新的应用（此前只对“状态落后”的应用生效，已修正）。新包自检通过后才删除旧 Release 并重建，用于“我就想重打这个包”。

本地可离线查看判定结果（不构建、不发布）：

```powershell
.\scripts\detect.ps1                          # 全部应用
.\scripts\detect.ps1 -Apps pixpin,snipaste    # 只看指定应用
```

会打印 `apps=`（构建矩阵）、`appids=`、`count=`、`syncapps=`（仅同步列表）、`syncids=`、`allids=`、`synccount=`，并写 `logs\build-plan.json` / `logs\check-latest.json`。

> 首次切换到该方案时，历史 `build-*` Release 不含按应用 tag，所以第一次会为每个应用各建一个 Release（一次性全量）；之后重复运行会全部跳过，直到某个应用真的变化。

## 常见问题

| 现象 | 原因 / 处理 |
|---|---|
| PortableApps 更新器看不到这些软件 | 正常，第三方 AppId 不在官方中央数据库；用 `check.ps1` + `build.ps1` + 手动安装 |
| `App\DefaultData\` 是干什么的？ | PortableApps Launcher 的初始数据目录：随 `App\` 打包，只在首次运行（Launcher 自己的 `Data\settings` 不存在）时按原结构复制到 `Data\`，之后不再复制，避免覆盖用户数据。初始配置/模板放这里，不要放 `PAF\Data\`（标准安装器不打 `Data\`）。`SeedDataFiles` 只是自动生成它的便捷字段。覆盖安装旧目录不会重新复制，需全新安装或卸载清理 `Data\` 后重装。见实现说明 4.5 |
| 软件首次运行把设置写到系统目录 | 该软件要求数据目录内预先存在配置文件才进入便携模式。用 `SeedDataFiles` 把默认文件做成 `App\DefaultData\<Data键>\` 的初始数据，见实现说明 4.5 |
| 装完启动弹“后台服务离线” | 便携版通常不带后台服务；若同时首次运行仍写系统目录，多半是默认配置没生效、软件回退系统路径。按上行修好后卸载旧版、清遗留 `Data\` 重装。见实现说明 4.6 |
| 启动没有 splash 画面 | 确认 `apps\<id>\resources\splash.jpg` 存在且为 416×249 JPEG；构建会复制到 `App\AppInfo\Launcher\splash.jpg`。文件缺失时 Launcher 自动禁用 splash。可用 `.\scripts\generate_splash.py` 批量生成，或在 config.json 顶层设 `SplashTime`（正整数毫秒）调整时长 |
| 启动弹 `You can't [DirectoriesMove] settings` | 数据目录叫 `settings`，撞上 Launcher 保留键名。`DataDirectories` 用 `{Name: "<别的名字>", Target: "settings"}` 改 Data 键，`SeedDataFiles` 用 `{From, To}` 跟随。见实现说明 4.2 |
| `check.ps1` 一直提示旧版本 | `config.json` 的 `version.installed` 没更新 |
| 编译很慢 | Electron 应用约 100~190 MB，NSIS LZMA 压缩需几分钟，属正常 |
| Actions artifact 会不会占空间额度？ | 不会。本流程没有 `upload-artifact` / `download-artifact`；sync 只用 `gh release download --pattern '*.manifest.json'` 从已有 Release 取回几 KB 的清单，`.paf.exe` 始终只在 Release 资产里。被跟踪的 archiveCache（几十 KB 的 ZIP）也是由 sync 按 manifest 的上游 URL/哈希重新下载并提交，不走 artifact |
| 新增 tracked archiveCache 应用要注意什么？ | `bytes.path` 用 `files\xxx-{version}.zip` 放进 `apps\<app>\files\` 并 git 跟踪。该模板（含 `.sha256` sidecar）在指纹里被排除，版本本身进 tag；sync 会把 build 产生的新 ZIP/删掉的旧 ZIP 提交回 main。不要用固定文件名或把大文件塞进 `files\` |
| NSIS 报超长路径 / 打不开 `.nativecodeanalysis.xml` | 已排除 `obj\`、`*.tlog`、`*.nativecodeanalysis.xml`、`*.lastbuildstate`；新软件如有类似文件继续补 `ExcludePaths` / `/XF` |
| 找不到主 EXE / 升级后 launcher 失效 | 以官方 zip 内实际文件名为准设 `shape.mainExePattern`；文件名带版本号的（MobaXterm）再设 `shape.launcherExe` 归一化 |
| launcher 启动失败 | 检查 `Launcher\<AppId>.ini` 的 `ProgramExecutable`，相对 `App\`、单反斜杠，如 `Netcatty\Netcatty.exe` |
| `staging\` 越来越多 | 跑 `.\scripts\clean.ps1` 看 dry-run 报告（每种目录组保留最新 2 个：构建目录与异常残留的 `<AppId>_verify_<时间戳>` 分开计），确认后加 `-Apply` 删除；可用 `-App <id>` 限定。脚本只认带时间戳的构建/verify 目录，不碰其它内容 |
| 上游同版本文件变化 / `SHA256 mismatch` | 看报错里的 `Anchor`：sidecar 基线才提示删 `downloads\<file>` **和** `downloads\<file>.sha256` 再重建；`manifest-sidecar`（旧 manifest 回退哈希）优先跑普通构建重新解析 URL/digest，或写显式 `bytes.sha256`（config pin 优先，manifest 仍提供 URL）；只有坚持 `-NoUpdateCheck` 离线重建时，先确认 manifest 里 `upstreamUrl` 指向目标版本（联网源 URL 只存在 manifest，冻结源还在 `bytes.url`），再删 manifest + 缓存 + sidecar 后重建；config pin / GitHub digest 不符先核对上游或更新 `bytes.sha256`（删缓存不会改变锚点）；`archiveCache` 按 `{version}` 命名缓存：若设了 pin 则按 pin 校验，未设 pin 时靠 sidecar，升级到新版本会下载新文件并清理旧版本缓存；工具/BundledFiles 固定哈希不符说明下载内容异常，不要删缓存绕过。无 digest 的 `urlHtml` probe（WinBox / MobaXterm / Core Temp）跑普通构建前先删旧 `downloads\<file>.sha256`：没有 digest 覆盖旧基线，缓存命中会先报 sidecar 失配（报错已提示删缓存 + sidecar），删后再构建即可 |
| 本地构建的 manifest 与 CI 重新生成的哈希不同 | 稳定字段漂移有两个来源：① CI 的 Windows runner 默认 `core.autocrlf=true`，把 LF 文本 checkout 成 CRLF，而 manifest 的 `toolchainSha256`/`configSha256` 按原始字节算 → 哈希不同；② 空的 `hooks\`/`resources\` 目录不被 git 跟踪，CI 上哈希是 `null`。已用仓库根的 `.gitattributes`（`* text=auto eol=lf` + 二进制例外）强制所有平台 checkout 字节一致，并给空目录放 `.gitkeep`（`Get-DirectoryTreeSha256` 会忽略它）。`buildTime`/`verifiedAt`/`packageSha256` 本就是易变字段，CI 的 `sync-and-commit.ps1` 用 `Get-StableManifestText` 剥掉后比较，不会因此重复提交。**新增 app 时**：若 `hooks\`/`resources\` 为空，务必放一个空 `.gitkeep`，否则本地与 CI 的 manifest 稳定字段仍会不一致 |

更深的实现细节和决策记录见[实现说明与踩坑记录](IMPLEMENTATION_NOTES.md)。
