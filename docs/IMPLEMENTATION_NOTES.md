# 实现说明与踩坑记录

记录脚本为何这样写、哪些行为是刻意设计，以及新增软件时需要避开的坑。快速上手见 [README](../README.md)，日常流程见 [WORKFLOW](WORKFLOW.md)。

## 1. PAF 目录契约

脚本生成的最小 PAF 结构：

```text
<AppId>/
  <AppId>.exe                  # PortableApps Launcher 生成物
  help.html                    # Installer NSI 必需
  App/
    AppInfo/
      appinfo.ini
      installer.ini
      Launcher/<AppId>.ini
      appicon.ico / appicon_*.png
    <AppDirName>/
      <MainExe>
      ...
      data/                    # 运行时目录，通过 DirectoriesMove 映射
  Data/
    data/                      # 真正持久化用户数据的位置
  Other/
    Source/                    # installer/launcher 源材料
```

关键约定：

- `AppId`（如 `NetcattyPortable`）是平台识别 ID，也是安装目录名；`AppDirName`（如 `Netcatty`）是应用主体目录名。
- `ProgramExecutable` 相对 `App\` 写，必须是单反斜杠：`Netcatty\Netcatty.exe`（曾因双反斜杠启动失败）。
- `PackageVersion` 必须 4 段（`1.2.3.0`），`DisplayVersion` 才是用户看到的 `1.2.3`。
- `[Control] Start` 指向 PAF 根目录的 launcher，不是原生 EXE。

## 2. 构建链关键约束

官方 GUI 工具不稳定时，脚本直接调用其内置 `makensis.exe`：Launcher Generator 曾无法可靠产出 launcher，因此改为本地 NSIS 脚本编译。三个必须记住的约束：

- `PortableApps.comInstallerConfig.nsh` 必须写 **UTF-16LE with BOM**，否则 NSIS 报 `Invalid command: "!"`。
- NSIS `OutFile "..\..\..."` 实际输出到 PAF 目录的**父级 staging 目录**，脚本随后移动到 `output\`。
- 日志写到仓库 `logs\`，不能写在 `Other\Source\`，否则 NSIS 会尝试打包自身日志。

工具链版本与 SHA256 以 `common.ps1` 的 `Get-BootstrapToolSpecs`（Launcher/Installer/Template，供 bootstrap 与 manifest 共用）、`common.ps1`（`Ensure-SevenZip`）、`import_icons.ps1`（IrfanView 常量）内的值为准，不在文档重复；换机器重跑 `bootstrap.ps1` 即可。

## 3. 三维配置模型

config 把原来揉在 `VersionSource.Type` 里的三件事拆成正交的三维（字段细节以 `apps\_template\config.json` 为准）。`Read-AppConfig` 里的 `Expand-ConfigDimensions` 是唯一转换点：把三维投影成引擎内部的扁平字段，哈希/缓存/溯源算法对三维无感——既彻底统一了配置模型，又不推翻前几轮 review 积累的完整性逻辑。

**维度一：`version`（版本怎么发现）**
- `probe`：`github`（`releases/latest` + `AssetPattern`，`{version}` 去掉 `v` 前缀；可选 `TagPrefix` 供 monorepo 多组件发布按 tag 前缀选组件，如 Bitwarden `desktop-v`，避免 `/latest` 误指 web 版）、`urlYaml`（读 `latest.yml` 的 `version:`，按模板拼 URL，备用 CDN fallback；PS 5.1 下 `Content` 可能是 `byte[]`，已做 UTF-8 解码）、`urlHtml`（HTML 正则抓版本/链接；随机段 URL 如 MobaXterm 用 `DownloadUrlRegex` 整条抓，规律 URL 用 `DownloadUrlTemplate`；更稳的做法是让 `VersionRegex` 与 `DownloadUrlRegex` 锚定同一条链接——WinBox 早期误抓到单独的 `.`，改为匹配 `winbox/([0-9.]+)/WinBox_Windows\.zip` 后解决）、`fixed`（上游冻结，取 `version.installed`，不联网）。四种 probe 中前三种联网、先抓版本，`fixed` 不联网；没有 `archivePE`——NirSoft / keir.net 这类固定直链的官方页面有纯文本版本号，直接用 `urlHtml` 抓即可，比读 EXE 的 PE 版本更简单统一。
- `installed`：当前/安装版本。
- `check.ps1` 对 `urlHtml` 只做版本提取与比较，不解析下载地址。安装新版后用 `check.ps1 -App <name> -MarkInstalled <version>` 回写 `version.installed`（只改该字段），否则 check 仍报旧版本。

**维度二：`bytes`（字节从哪来）**
- `source`：`download`（联网下载，URL 由 probe 解析）、`archiveCache`（下载到 `bytes.path` 缓存复用，`files\` git 跟踪 / `downloads\` 或空 git 忽略，跟踪状态由路径派生）、`localArchive`（git 跟踪的官方 zip 原样，构建时解压到 `staging\...\_local_extract`、打印 SHA256 后按 `shape.mainExe` 定位）、`localDir`（git 跟踪的已解压目录，直接复制，manifest 记稳定目录树哈希）。原样存 zip 的好处是字节可校验、库里不多一份解压树；几 MB 小包直接 git 跟踪即可，GitHub >50 MiB 警告 / >100 MiB 拒 push、仓库建议 <1 GB，超大包才用 LFS（免费 10 GB）或 Release 资产（<2 GiB/个）。
- `url`：溯源/离线回退 URL，可选。在线 probe（`github`/`urlYaml`/`urlHtml`）的下载 URL 每次由 probe 解析，`bytes.url` 可不填；`fixed` 离线源保留它仅作 `upstreamUrl` 溯源。
- `path` / `sha256`（可选 pin）。版本化缓存统一用 `archiveCache` + `{version}` 路径；固定 URL 原地换内容也走这条路径（如 Core Temp `downloads\coretemp-{version}.zip`），不再有 `cacheByVersion`。
- 官网停更的应用（Bandizip 6 / Honeyview）用 `fixed` + `localArchive`：版本冻结、完全离线，`bytes.sha256` 校验 git 跟踪 ZIP 的字节完整性（防上游换字节）。Bandizip 6 官网已到 8.02 但固定链接永远 6.29，所以不读网页版本号。

**维度三：`shape`（字节怎么组装）**
- `type`：`archive`（ZIP/7z 解压）、`directory`（已解压文件直接复制）、`singleFile`（单个便携 EXE 直接放入 `App\<AppDir>\`，数据目录通常写在 EXE 同级，配进 `DataDirectories`）。
- `mainExe` / `mainExePattern` + `launcherExe`（EXE 名带版本时归一化，以官方 zip 内实际文件名为准）/ `archiveRoot`。

`version.installed` 与 `output\*.manifest.json` 不再是两份手工状态：manifest 随仓库提交、作为版本/哈希/溯源的唯一来源，`-NoUpdateCheck` 只在 config 没有显式 pin 时从 manifest 读 URL/哈希。

**上游完整性校验**：主程序下载按优先级取 SHA256 锚点 —— config `bytes.sha256` > GitHub Release asset 的 `digest`（API 返回 `sha256:<hex>`）> 缓存 sidecar。`Invoke-Download -Sidecar` 首次下载/命中旧缓存时写入 `downloads\<file>.sha256`，之后命中缓存先校验，防止上游同名覆盖或缓存损坏；显式哈希不符则删除重下并再次校验。各来源的可信度不同，清单用 `hashOrigin` 明确记录：`config` / `github-digest` 是本次配置或上游接口背书，`sidecar` 只是首次见到的 TOFU 基线，`manifest-sidecar` 表示本次锚点复用了历史构建清单里的基线（不是本次从上游或配置取得）。`archiveCache` 无 pin 时记 `sidecar`（版本来自官网页面、字节由首次记录的 sidecar 背书），有 pin 时为 `config`；缓存字节哈希记为 `upstreamSha256`，`sourceKind` 区分 `git-tracked-archive-cache` / `downloads-archive-cache`。离线源另记 `git-tracked-archive`（原 ZIP 哈希，构建时用 `bytes.sha256` pin 校验，不符即报错）、`git-tracked-dir-tree`（按相对路径排序的稳定树哈希，`localDir` 不支持单文件 pin）；显式 `-InstalledSource` 记 `installed-source-tree` 且 `upstreamUrl`/`upstreamSha256` 为 `null`，不把 config 里的 URL 冒充本地目录的事实来源。manifest 的 `dimensions` 字段记录本次构建的三维值（`probe` / `source` / `shape` / `tracked`）。工具链（bootstrap/IrfanView/7-Zip）始终用写死的官方 SHA256。

**哈希失配恢复**：改版后固定 URL 或同版本上游替换文件不再静默用旧缓存，而是 fail-closed 报 `SHA256 mismatch`。错误里的 `Anchor` 字段区分来源：sidecar 基线要同时删除缓存文件和 sidecar 再重建；`manifest-sidecar` 来自旧 manifest 回退（旧 manifest 的 `hashOrigin` 即使是 `config` / `github-digest` 也只代表当时的来源）：优先跑不带 `-NoUpdateCheck` 的普通构建重新解析 URL/digest；或核对后写显式 `bytes.sha256`（config pin 优先，manifest 仍提供 URL，通常无需删 manifest）；只有坚持 `-NoUpdateCheck` 离线重建时，先确认 manifest 里 `upstreamUrl` 指向目标版本（联网源 URL 只存在 manifest，冻结源还在 `bytes.url`），再删 manifest + 缓存 + sidecar 后重建；config pin / GitHub digest 不符先核对上游并更新预期值（删缓存不会改变锚点）；`archiveCache` 按 `{version}` 命名缓存：设了 pin 时按 pin 校验，没设 pin 时靠 sidecar；版本升级会下载新版本文件并清理旧版本缓存；工具自举与 BundledFiles 的硬编码哈希不符说明下载内容异常，不引导删缓存绕过校验。无 upstream digest 的 `urlHtml` probe（WinBox / MobaXterm / Core Temp）没有更高优先级的 digest 覆盖旧 sidecar，普通构建会先命中旧 sidecar 失配（报错正确提示删缓存 + sidecar）；想一步到位，跑普通构建前先删旧 `downloads\<file>.sha256`。旧 manifest 可能是 legacy schema（缺 `buildInputsSha256` / `verified` / `dimensions`），只读消费兼容。

**固定 URL、内容原地更新的下载源**：有些发布方的下载 URL 和文件名都不带版本，每版直接覆盖同一个文件（Core Temp 的 `https://www.alcpu.com/CoreTemp/CoreTemp64.zip`）。这类源统一用 `bytes.source: archiveCache` + `bytes.path: "downloads\coretemp-{version}.zip"`；版本一变缓存文件名就变，旧缓存由 `Remove-StaleVersionCaches` 清理，sidecar 随缓存名区分。对现有应用（URL 本身含版本）无影响。这类源的版本只能从页面正文抓（Core Temp 用 `version.VersionRegex: "Core Temp ([0-9.]+):"`），下载链接用 `version.DownloadUrlTemplate` 写死固定 URL。

## 4. data 目录关联机制

### 4.1 问题与联动

绿色软件的 `data\`、`settings\` 是运行时用户数据，PAF 规范要求放 `Data\`，但原生程序把路径写死在 `App\<AppDir>\data`。`DataDirectories` 驱动四处联动：

| 环节 | 动作 | 效果 |
|---|---|---|
| `robocopy /XD` | 排除源数据目录 | 不把个人数据打进安装包 |
| `App\DefaultData\<键>\` | 随 App 打包初始文件 | Launcher 首次运行复制到 `Data\`（标准 Installer 不打包 `Data\`） |
| `[DirectoriesMove]` | `<键>=%PAL:AppDir%\<AppDir>\<目标>` | 运行时映射程序期望路径，`Data\` 由 Launcher 创建 |
| `[DirectoriesToPreserve]` | 运行时路径 `App\<AppDir>\<目标>` | 升级安装时兜底保留 |

方向最容易搞反：**等号左边是 PAF `Data\` 下的目录名，右边是程序期望的运行时路径**。启动时把 `Data\<d>` 映射为 `App\<AppDir>\<d>`，退出时搬回。

### 4.2 配置选择

配置字段按数据位置选择：

| 配置字段 | 用途 | 例子 |
|---|---|---|
| `DataDirectories` | 软件目录内需持久化的目录 | Netcatty/Termark 的 `data`、WindTerm 的 `.wind`、Deskflow 的 `settings`、Bitwarden 的 `bitwarden-appdata`、Advanced Renamer 的 `AdvData` |
| `ExternalDataDirectories` | 写在 APPDATA 等系统目录的数据 | WinBox 的 `%APPDATA%\MikroTik\WinBox`；Krokiet 的 `%APPDATA%\Qarmin\Krokiet` 与 `%LOCALAPPDATA%\Qarmin\Czkawka` |
| `DataFiles` | 应用根目录的单个配置/会话文件 | MobaXterm 的 `MobaXterm.ini`、`MobaXterm backup.zip`；Core Temp 的 `CoreTemp.ini`；Bandizip 6 的 `Bandizip.ini`；HashMyFiles 的 `HashMyFiles.cfg`；VideoDuplicateFinder 的 `Settings.json`、`ScannedFiles.db` |
| `SeedDataFiles` | 需在 `App\DefaultData\` 预置、首次运行复制到 `Data\` 的初始文件 | Deskflow 的 `settings\Deskflow.conf` |
| `BundledFiles` | 构建时从官网下载的附加文件，复制进 `App\<AppDir>\` | Core Temp 官网的 `Languages\zh-CN.lng` |
| `RunAsAdmin` | Launcher 请求管理员权限：`force`（拒绝则不启动）、`try`（拒绝则降级）、`compile-force` | Core Temp 的 `force`（驱动需要提权） |
| `CommandLineArguments` / `WorkingDirectory` | 启动参数与工作目录 | HFS 3 的 `--port 8080 --cwd .`，工作目录指向映射后的 `Data\HFSData` |

只列**程序运行时会写入、且升级后要保留**的目录；不要列自带只读资源（`resources`、`locales` 等）。

- 软件目录内的数据目录 → `DataDirectories`。
- APPDATA / LOCALAPPDATA 的数据 → `ExternalDataDirectories`，仍靠 `[DirectoriesMove]` 重定向；`Target` 处若已有本机数据，PAL 会自动备份并在退出时恢复。WinBox 官方没有 portable 模式，只能靠这层重定向，若某程序用系统 API 直接取 APPDATA 且重定向失效，则不适合 PAF 化。
- 应用根目录的单个文件 → `DataFiles`，生成 `[FilesMove]` / `[FilesToPreserve]`。Core Temp 的 `CoreTemp.ini` 是典型：官方 zip 里**没有** ini，首次运行才在 exe 同级生成；构建时 App 里自然找不到该文件，脚本会报无害的 `DataFiles entry ... not found in App\` WARN 并跳过复制，Launcher 的 `[FilesMove]` 仍会让程序退出时把 ini 落到 `Data\`，下次启动再搬回——和 MobaXterm.ini 同一机制。
- **数据目录名叫 `settings` 时**：`settings` 是 Launcher 保留键（`Data\settings\<AppId>Settings.ini`），不能用字符串形式，必须写 `DataDirectories: [{ "Name": "DeskflowSettings", "Target": "settings" }]`：`Name` 是 PAF `Data\` 键，`Target` 才是应用内目录名。否则启动即弹 `You can't [DirectoriesMove] settings`。
- 主 EXE 名带版本号（MobaXterm `MobaXterm_Personal_26.7.exe`）时用 `shape.mainExePattern` 通配定位 + `shape.launcherExe` 重命名成稳定名；WinBox 官方 exe 固定为 `WinBox.exe`，不需要此机制——**以官方 zip 内实际文件名为准**，本地改名不算。
- **上游只给单文件便携 EXE**（不可解压成文件树）时设 `shape.type: singleFile`：构建跳过解压，把该 EXE 直接放进 `App\<AppDir>\` 并以 `shape.mainExe` 命名，后续 robocopy/launcher/installer 流程不变。这类 EXE 的数据目录通常写在自身同级（Bitwarden 官方 portable 就是 `.\bitwarden-appdata`），把它配进 `DataDirectories` 即可让 Launcher 在 `App\` 与 `Data\` 间搬移，无需环境变量重定向。图标需从 EXE 内嵌的真实主程序提取（见第 7 节）。

顶层隐藏标记文件（Termark 的 `.portable`、Netcatty 的 `.updaterId`）不要放进 `DataFiles`；脚本显式复制顶层隐藏文件，保留在 `App\<AppDir>\`。WindTerm 的深层命令库目录（完整路径 244 字符）会让 NSIS `File` 失败，用 `ExcludePaths` 排除。

### 4.3 已有 data 目录的迁移

打包时脚本已用 `robocopy /XD` 排除源数据目录，不会夹带个人数据。首次部署旧数据时需手工复制进 `Data\<d>\`（只做一次，以后覆盖安装即可）：

```powershell
robocopy.exe <旧data目录> <新PAF>\Data\<d> /E /R:0 /W:0 /NFL /NDL /NJH /NJS /NP `
  /XF lockfile DIPS-wal SharedStorage-wal *-journal
```

路径用变量或占位符，不要写死盘符——本仓库是对外可复用的工具，不能绑定某台机器的目录结构。

### 4.4 构建后验证

用 `scripts\verify.ps1 -App <name>`（或 `build.ps1 -Verify` 构建后自动执行）对产出的 `.paf.exe` 做结构化自检：包非空、manifest 存在且 `packageSha256` 与当前文件一致、launcher exe / `appinfo.ini` / `installer.ini` / `Launcher\<AppId>.ini` 齐全、`ProgramExecutable` 指向的 App 内文件真实存在、appinfo 的 AppId/Category/DisplayVersion 与配置/清单一致、`[DirectoriesMove]`/`[FilesMove]` 不用保留键名（`settings` 等）、`installer.ini` 的 `[DirectoriesToPreserve]`/`[FilesToPreserve]` 覆盖配置声明的目录与文件、`SeedDataFiles` 确实落在 `App\DefaultData\`、`App\<AppDir>\` 内不含运行时数据目录。判定失败返回退出码 1，可进 CI。`-Verify` 失败时 `build.ps1` 把产物移到 `output\_failed\` 并在 manifest 写 `verified: false`，避免下次构建误判为 SKIP。

手动抽查时确认：`App\<AppDir>\<d>` 不存在（已被 robocopy 排除）、`Launcher\<AppId>.ini` 有正确的 `[DirectoriesMove]` 行、配了 `SeedDataFiles` 则 `App\DefaultData\<目标相对路径>` 存在。注意标准 Installer 不打包 `Data\`，所以包内没有也不该有 `Data\<d>\` 占位——构建脚本已不在 staging 里生成这类无效占位。`-CleanStage` 可在构建成功后删除本次 staging（失败时保留现场供排查）。

### 4.5 `App\DefaultData\`：PAF 的初始数据目录

**这是 PortableApps 的通用机制，与具体软件无关。** `App\DefaultData\` 是 Launcher 约定的“首次运行初始数据”目录。Launcher 源码 `Segments\Settings.nsh` 的 `SegmentInit` 逻辑：

```nsis
${IfNot} ${FileExists} $EXEDIR\Data\settings
    CreateDirectory $EXEDIR\Data\settings
    ${If} ${FileExists} $EXEDIR\App\DefaultData\*.*
        CopyFiles /SILENT $EXEDIR\App\DefaultData\*.* $EXEDIR\Data
    ${EndIf}
${EndIf}
```

只有**第一次运行**（Launcher 自己的 `Data\settings` 不存在）时，才把 `App\DefaultData\` 下全部内容按原结构复制到 `Data\`；之后不再复制，避免覆盖用户数据。凡希望 `Data\` 一开始就存在默认配置、模板或会话文件，都把初始内容放进 `App\DefaultData\<Data键>\`。

**为什么不能放进 `PAF\Data\`**：标准 PortableApps.com Installer 根本不打包 `Data\`——只打 `App\*`、`Other\*` 和根目录 exe/html，`Data\` 只在插件安装器分支才打。放进 staging 的 `Data\` 不会进 `.paf.exe`，安装后仍是空目录。放在 `App\DefaultData\` 则随 `App\*` 天然被打包。

**`SeedDataFiles` 只是脚本侧的便捷字段**：把上游解压目录里的初始文件自动复制到 `PAF\App\DefaultData\<Data键>\`，本质是在替你准备 DefaultData；也可不用该字段，直接把文件放进 `resources\`。支持字符串（源与目标同路径）或 `{From, To}`（`From` 相对上游解压根目录，`To` 相对 `App\DefaultData\`）。与 `DataFiles` 的区别：`DataFiles` 的源文件仍留在 `App\`，`SeedDataFiles` 的初始文件放进 DefaultData，源数据目录不必留在 `App\`。

通用要点：

- `DefaultData\` 的目录结构要镜像 `Data\` 的键名；若 Data 键用 `{Name, Target}` 改名，DefaultData 子目录也用改名后的 `Name`，**不能叫 `settings`**（Launcher 自己占用）。
- **只在首次运行复制**：判断条件是 `Data\settings` 是否存在。覆盖安装到已跑过 Launcher 的旧目录不会重新复制。要让 DefaultData 生效，需全新安装，或卸载旧版并清掉遗留 `Data\` 后重装；若仅删 `Data\settings` 触发复制，注意同名文件可能覆盖 `Data\` 里已有的用户文件，先备份真实数据。
- 个人数据（如 Deskflow 的配对记录、`settings\tls\` 证书）是安装后产生的，不通过 DefaultData 打包，只在 `Data\<Data键>\` 持久化。

案例：Deskflow 便携版必须有 `settings\Deskflow.conf` 才使用应用内设置，否则回退系统配置。用 `SeedDataFiles` 把上游空白 conf 种进 `App\DefaultData\DeskflowSettings\`，首启 Launcher 复制到 `Data\DeskflowSettings\`，再经 `[DirectoriesMove]` 搬到 `App\Deskflow\settings`，Deskflow 即进入便携模式。2026-12-16 实测：卸载旧版、清理遗留 `Data\` 后重装，启动正常无弹窗。

### 4.6 Deskflow 的两个衍生坑

- **保留键名报错**：直接把数据目录写成 `"DataDirectories": ["settings"]` 会触发 `DirectoriesMove.nsh` 的硬编码 MessageBox 拦截。用 5.2 节的 `{Name, Target}` 改 Data 键即可；`SeedDataFiles` 用 `{From, To}` 跟随新键名。
- **“后台服务离线”弹窗**：便携版本来就不含 daemon（官方 README 明确说明）；但只有 conf 未生效、回退系统配置时 GUI 才会去连服务并弹窗。修好 DefaultData 种子、进入便携模式后自动消失，无需在弹窗上操作。便携版仍不能作为 UAC 提示/登录界面下的客户端（上游限制）。

## 5. 长期踩坑速查

| 现象 | 处理 |
|---|---|
| PortableApps 更新器看不到第三方软件 | 正常，第三方 AppId 不在官方数据库；走 `check.ps1` + `build.ps1` + 手动安装 |
| staging 目录膨胀 | 每次构建用唯一时间戳目录、不做原地覆盖；`clean.ps1` 默认 dry-run，`-Apply` 才删除，`build.ps1 -CleanStage` 可在成功构建后删本次目录 |
| `Copy-Item` 遇缓存长路径失败 | 改用 `robocopy.exe` 并排除缓存目录 |
| NSIS 打不开超长 XML / 路径 | 排除 `obj\`、`*.tlog`、`*.nativecodeanalysis.xml`、`*.lastbuildstate`；深层资源目录用 `ExcludePaths` |
| PowerShell 5.1 `if (Test-Path $x -and ...)` 报参数错误 | 给 `Test-Path` 加括号：`if ((Test-Path -LiteralPath $x) -and (...))` |
| `Invoke-WebRequest` 进度条刷屏 | `Invoke-WebText` 内临时设 `$ProgressPreference='SilentlyContinue'` |
| JSON 正则里的 `\"` 落盘后不对 | PowerShell 5.1 反引号续行需写 `\\\"`，正则用 `[^\"]` |
| Git Bash 把 `/O` 改写成 `O:/...` | 在 PowerShell 中调用，或设 `MSYS2_ARG_CONV_EXCL='*'` |
| 图标自动提取失败（`Add-Type` 被拦、Python 命中 Store alias） | 一次性用 7-Zip 提 PE `ICON` + IrfanView 生成，结果放 `apps\<name>\icons\`；见第 7 节 |
| `staging\` 目录越来越多 | `clean.ps1` 报告并（加 `-Apply` 后）删除旧的 `<AppId>_<时间戳>` 与 `<AppId>_verify_<时间戳>` 目录；构建目录每应用保留最新 N 个，异常残留的 verify 目录按 `<AppId>_verify` 单独分组保留 N 个 |
| 静默安装验证被安全策略拦下 | `.paf.exe /S /D=...` 用 `Start-Process`/`Process.Start` 均失败；靠 staging 结构 + 安装器源码 + 实机反馈验证，GUI 安装流程列为待人工确认 |

## 6. 新增软件检查清单

`Category` 必须是 PortableApps 官方合法值之一：`Accessibility` / `Development` / `Education` / `Games` / `Graphics & Pictures` / `Internet` / `Music & Video` / `Office` / `Security` / `Utilities`（大小写与 `&` 精确匹配）；写错（如 `Graphics & Media`）平台不报错，但会把软件归到"其它"类别。看图用 `Graphics & Pictures`，SSH/终端/网络工具用 `Internet`，压缩/硬件监控用 `Utilities`。

- [ ] 复制 `apps\_template\` 为 `apps\<name>\`，`Id` 全局唯一（通常以 `Portable` 结尾）。
- [ ] 先用 7-Zip `l <archive>` 看包内结构；`AppDirName` 与包内目录一致，`MainExe` 用官方真实文件名。
- [ ] `shape.mainExe` 带版本号时设 `shape.mainExePattern` + `shape.launcherExe`。
- [ ] 三维字段（`version` / `bytes` / `shape`）与 URL 正确，先跑 `check.ps1`；`urlHtml` probe 用 `-DryRun` 确认版本和链接都解析对。
- [ ] 按数据位置选 `DataDirectories` / `ExternalDataDirectories` / `DataFiles` / `SeedDataFiles`；数据目录叫 `settings` 时用 `{Name, Target}` 改键。
- [ ] 需预置初始文件时放 `App\DefaultData\<Data键>\`（种子用 `SeedDataFiles` 或 `resources\`），不能放 `PAF\Data\`。
- [ ] 图标放进 `apps\<name>\icons\`；补丁放 `resources\`，自定义步骤放 `hooks\`。
- [ ] 官方包外单独提供的语言包/插件用 `BundledFiles` 从 URL 下载，不复制本机文件进仓库；有官网页面版本号的软件用 `version.probe: urlHtml` + `bytes.source: archiveCache`（`bytes.path` 带 `{version}`，`files\` 跟踪或 `downloads\` 忽略），真正离线/停更的软件用 `version.probe: fixed` + `bytes.source: localDir`（已解压目录）或 `localArchive`（小 zip 原样）把官方文件 git 跟踪。
- [ ] 需要驱动/服务/HKLM 权限的程序设 `RunAsAdmin: force`；直接点击会弹 UAC，取消则退出，无法静默提权。
- [ ] 配置写在工作目录的程序用 `WorkingDirectory` 指向已映射的数据目录，必要时用 `CommandLineArguments` 传 `--cwd .` 或非特权端口。
- [ ] 构建后检查 `appinfo.ini`、`Launcher\<AppId>.ini`、`installer.ini`，重点看 `[DirectoriesMove]` 与 `ProgramExecutable`；安装后用 `-MarkInstalled` 更新 `version.installed`。

当前已配置：airplay、bandizip6、bitwarden、coretemp、deskflow、hfs2、hfs3、hash、hashmyfiles、honeyview、mobaxterm、netcatty、termark、winbox、windterm。

## 7. 应用图标生成

PortableApps 菜单读取 `App\AppInfo\appicon.ico` 与 `appicon_16/32/75/128.png`；`build.ps1` 优先用 `apps\<name>\icons\`，缺失才回退官方模板。运行：

```powershell
.\scripts\import_icons.ps1 -Name <name> -Exe <path-to-exe>
```

脚本自动完成：7-Zip 提取 `.rsrc\ICON\*`（兼容无 `1033` 语言目录）→ 识别 PNG 帧与单图 ICO(DIB) 帧 → 选最大正方形帧 → IrfanView 生成 16/32/75/128 PNG → 组装多尺寸 `appicon.ico`。已用它为 winbox（9 个尺寸）、windterm、mobaxterm、deskflow、bitwarden、bandizip6、hash 生成图标。

**单帧且非 PNG 的边界情况**：若源 EXE 只有一个 ICO/DIB 帧且其尺寸恰好等于某个目标尺寸（如 Hash 1.04 只有单个 32x32 ICO 帧），脚本不能把原始帧字节直接复制成 `appicon_32.png`（那样文件头是 ICO 而非 PNG）。已修正为仅当源帧本身是 PNG 时才原样复制，其余一律经 IrfanView 转换，保证四个 PNG 都是真 PNG。

**单文件便携 EXE 的图标**：像 Bitwarden 的 `bit-Bitwarden-Portable-*.exe` 是 NSIS 壳（7-Zip 需 `-tnsis` 才看得到内层），外壳没有可用 ICON 资源目录。做法是先用 `7z x -tnsis` 取出内层 `$PLUGINSDIR\app-64.7z`，再从该 7z 里提取真正的 `Bitwarden.exe`，把它喂给 `import_icons.ps1` 即可正常出图（4 个尺寸）。

两个外部依赖都由脚本按需拉取，**不依赖本机安装的任何目录或盘符**；缓存放在 `downloads\`、解压产物放在 `src\tools\`，两者都不入库，换机器重跑即自动重建。

- **IrfanView**：版本、URL 与 SHA256 定义在 `import_icons.ps1` 顶部常量，首次运行从官网下载 ZIP 到 `downloads\`，校验后用 PowerShell 内置 `Expand-Archive` 解压到 `src\tools\irfanview\`，用其中的 `i_view64.exe`。官方下载页有"再点一次开始下载"的中间页，脚本用 cookie jar + 两次 curl 请求处理。
- **7-Zip**：`Ensure-SevenZip`（`common.ps1`，build/bootstrap/图标脚本共用）确保 `src\tools\7zip\7z.exe`，版本/URL/哈希均在该函数内。完整版 console 是必需的——`extra` 包里的 `7za.exe` 缺少 NSIS、PE 两个格式解码器，bootstrap 解 `.paf.exe` 和图标脚本提 `.rsrc` 都会失败；完整版只随官方 x64 安装包（实为 7z 自解压档）分发，所以先用独立引导器 `7zr.exe` 把 `7z.exe`+`7z.dll` 从安装包里解出来，再用 `7zr x` 解压。

缓存规则相同：`downloads\` 里已有文件且哈希正确就跳过下载（哈希不符则删掉重下），解压产物已存在则连解压都跳过。所有路径由仓库根目录推导，无需改配置。

## 8. 架构与扩展机制

早期所有软件共用 `apps\*.json` 与 `apps\icons\<name>\`：配置和图标物理分离，也没有地方放软件专属脚本/补丁。现在的原则是**公共逻辑只在 `scripts\`，软件资产只在 `apps\<name>\`**：

```text
apps/
  _template/{config.json, icons/, hooks/, resources/}
  <name>/config.json + icons/ + resources/ + hooks/
```

`common.ps1` 提供 `Get-AppDirs`（枚举应用目录）、`Read-AppConfig`（读配置并 `Assert-AppConfig` 校验）、`Invoke-AppHook`（按需执行 hook），`build.ps1` 与 `check.ps1` 共用，新增软件无需改引擎。`check.ps1` 把单个应用的配置读取/校验也放进 `try`，一个写坏的 config 只会让该行显示 `ERR`，不会中断整份报告；`build.ps1 -App all` 同样逐应用隔离失败。

hook 是可选 PowerShell 脚本，声明 `param([hashtable]$Context)`；`$Context` 含 `Name`、`Config`、`Version`、`Url`、`Fallback`、`AppDir`、`StageRoot`、`PafDir`、`PafFile`、`Tools`，是引用类型，改动会传回引擎。

| hook | 时机 | 典型用途 |
|---|---|---|
| `pre-build.ps1` | 版本解析后、下载前 | 改写 `$Context.Version` / `$Context.Url` |
| `pre-package.ps1` | 文件已暂存、metadata 未写 | 打补丁、改配置 |
| `post-package.ps1` | `.paf.exe` 已产出 | 签名、拷贝、通知 |

`resources\` 下的文件在 metadata 写入前用 robocopy 原样覆盖进 `App\<AppDirName>\`（`.gitkeep` 自动排除）。适合放默认配置、补丁 DLL、缺失的附加文件；比 hook 简单，优先考虑。

需要随包附带但**不应进仓库**的官方附加文件（如 Core Temp 官网单独提供的语言包），用 `BundledFiles`：`Url` 是下载地址，`Destination` 是 `App\<AppDirName>\` 内相对路径，`Sha256` 可选（校验缓存，不符则重下；上游改文件时更新哈希），`CacheByVersion` 可选（固定 URL 内容原地更新时给缓存名加版本前缀）。构建时下载到 `downloads\` 并复制到目标位置，执行顺序在 `resources\` 之后，因此同名文件以官网下载为准。

## 9. 验证状态

安装包清单与完整 SHA256 见入库的 `output\*.manifest.json`（版本、上游 URL/SHA256、来源类型与树哈希、`hashOrigin`、脚本/7-Zip/官方工具包/构建输入指纹、产物哈希、`-Verify` 状态），或对应 GitHub Release 的 manifest 资产；manifest 是状态的唯一来源，不再维护 README 汇总表。通用核对：7-Zip 识别各包为 NSIS 安装包，含 launcher、appinfo、`App\`、`Other\`；各 launcher 的 `[DirectoriesMove]` / `[FilesMove]` 正确；`check.ps1` 全部应用解析正常（Bitwarden、Termark 报上游有更新，属既有情况）。

逐应用核对要点：

| 应用 | 版本源 / 构建链路 | 数据映射与关键校验 |
|---|---|---|
| AirPlay | fixed + `localDir`（上游冻结，AP3-Class 2013-04-01） | 国产音乐播放器飞乐、非 Apple AirPlay；社区归档 EXE（1.84 MiB，SHA256 `f8a69620...`，VeriSign 签名）git 跟踪在 `files\`，完全离线；实测隔离 APPDATA 探明只写 `%APPDATA%\AIRPLAY\`，整棵树走 `ExternalDataDirectories`（`AirPlayConfig`）映射进 Data\，不在 EXE 旁写文件、不建 HKCU 注册表；在线服务已死、忽略二进制残留的"update available"字符串；`Category=Music & Video`；图标取自 EXE 自身资源 |
| Bandizip 6 | `fixed` + `localArchive` + pin（最后无广告版 6.29） | 官方 v6.29 ZIP（5.25 MiB，SHA256 `fb3f9db5...`，与 Scoop 记录一致）git 跟踪在 `files\`，CDN 直链可下、`dl.php?old-portable` 已失效；`resources\config.ini` 覆盖 ZIP 原版、清空 `[UPDATER]` URL 与 `URL_AD` 关闭自动更新/广告，`show_update_always=0`（便携版不改注册表）；`Bandizip.ini`（用户设置，Scoop persist 同名文件）走 `[FilesMove]`（首次缺失 WARN 无害）；46 个语言含 `langs\SimpChinese.ini`；双架构 EXE（64 位主程序）；图标取自官方 `Bandizip64.exe` 资源 |
| Hash | `urlHtml` + `archiveCache` + pin + `{version}` 缓存（最后版 1.04 / 2006-10-14） | 官方 `hash-1.04.zip` 仅 15584 字节、内含单个 `Hash.exe`（32 位），SHA256 `33a09e66...1e9110` git 跟踪在 `files\`；纯绿色无 ini/注册表写入，数据映射全空、构建无 WARN；License 对齐同作者官方 winMd5Sum PAF（免费可分发）；`Category=Utilities`；图标取自 `Hash.exe` 唯一 32x32 帧（触发并修复了 import_icons 单帧非 PNG 的边界 bug） |
| HashMyFiles | `urlHtml` + `archiveCache` + `{version}` 缓存（活跃维护，官网页面抓版本） | 官方 64 位 `hashmyfiles-{version}.zip` 85693 字节（v2.52 / 2026-10-30，SHA256 `892b7ce8...63261b`）git 跟踪在 `files\`，含 exe+chm+readme；补 SHA-256/384/512（Hash 1.04 与 winMd5Sum 都没有）；简中 `HashMyFiles_lng.ini`（官方 `trans/hashmyfiles_schinese1.zip`，GBK/v2.50，SHA256 `5cf6c713...` 的包）放 `resources\`、构建时覆盖进 `App\HashMyFiles\` 由程序按固定名加载（语言包是固定资源不进 `DataFiles`）；用户设置 `HashMyFiles.cfg` 走 `[FilesMove]`（首次缺失 WARN 无害）；freeware 可免费分发但不得收费/改文件，PAF 原样打包合规；与 Hash 1.04 共存互补；图标取自 `HashMyFiles.exe` 的 16x16 帧放大 |
| Deskflow | GitHub `deskflow-{v}-win-x64-portable.zip` | 默认 conf 经 `App\DefaultData\DeskflowSettings\` 入包；`{Name,Target}` 避开保留键 `settings`；用户实测卸载旧版、清 `Data\` 后重装启动正常 |
| Bitwarden | `github` probe + `TagPrefix=desktop-v`（避开 `/latest` 的 web 版）+ `singleFile` shape | 258 MB single EXE 原样放进 `App\Bitwarden\Bitwarden.exe`；`[DirectoriesMove] bitwarden-appdata`；包内无个人数据；全流程约 4 分 22 秒 |
| Core Temp | `urlHtml` probe + 固定 URL + `archiveCache` + `BundledFiles` | 缓存名 `coretemp-{version}.zip`；`[FilesMove] CoreTemp.ini` / installer 保留；`RunAsAdmin=force`；App 内仅官方 5 文件 + 官网下载 `Languages\zh-CN.lng`，无个人 ini |
| HFS 3 | GitHub `hfs-windows-x64-{v}.zip` | `--port 8080 --cwd .` + `WorkingDirectory=%PAL:AppDir%\HFS3\data`；`[DirectoriesMove] HFSData`；6 个上游插件种子进 `App\DefaultData\HFSData\plugins`；App 内无本机 config/日志 |
| HFS 2 | fixed + `localDir`（上游冻结，完全离线） | 官方 `hfs.exe`/`hfs.lng` git 跟踪在 `files\`（与用户本地哈希一致，未复制）；中文 `hfs.lng` 为 NaitLee RC7 社区翻译（733 键与官方一致，713 行含中文，Internet Archive 获取），英文原版存 `hfs.en.lng`；`[FilesMove] hfs.ini` |
| Honeyview | `fixed` + `localArchive` + pin（上游停更） | 官方 v5.53 ZIP（5.6 MiB，SHA256 `953a77ea...`）git 跟踪在 `files\`，构建时解压并校验；`config.ini` 不被程序改写、留 `App\`，`setting.ini` 运行时生成走 `[FilesMove]`（首次缺失 WARN 无害）；中文 `langs\Simplified_Chinese.ini` 官方自带，首次启动选择；图标取自 zip 内官方 ico；未复制本地第三方重打包文件 |
| MobaXterm | `urlHtml` probe + `DownloadUrlRegex`（随机段 URL） | `shape.mainExePattern` + `shape.launcherExe` 归一化带版本号的 exe |
| WinBox | `urlHtml` probe（版本与下载链接同一正则锚定） | 两个 `ExternalDataDirectories`（APPDATA/LOCALAPPDATA）映射 + Data 占位 |
| Netcatty / WindTerm | GitHub；WindTerm 用 `ExcludePaths` 绕过超长路径 | `DataDirectories`（`data` / `.wind`）映射 |

以上包均由 `build.ps1` 实际编译产出；哈希与溯源由各自 `output\*.manifest.json` 统一记录，不再手工维护。

尚未验证：

- Hash 的 `.paf.exe` 安装后实机启动：MD5/SHA1/CRC32 计算正确、多文件/拖拽/命令行输入正常、结果可复制到剪贴板或保存文本、SendTo 集成可用。
- HashMyFiles 的 `.paf.exe` 安装后实机启动：首次即简体中文界面（确认 `resources\HashMyFiles_lng.ini` 加载）、MD5/SHA1/CRC32/SHA-256/384/512 计算正确、多文件/文件夹/拖拽/通配符正常、结果可复制/导出、退出后 `HashMyFiles.cfg` 从 `App\HashMyFiles\` 搬回 `Data\`。
- Bandizip 6 的 `.paf.exe` 安装后实机启动：直接点击无更新/广告弹窗（确认 `resources\config.ini` 的 `[UPDATER]` 清空生效）、首次启动语言选择框可选简体中文、解压/压缩正常、退出后 `Bandizip.ini` 从 `App\Bandizip6\` 搬回 `Data\`。
- 图形安装向导的逐页点击流程、菜单图标/分类的实机显示；
- 一次真实“覆盖安装新版本并确认 `Data\` 保留”的升级循环；
- WinBox APPDATA 重定向、以及 Deskflow 个人配置/配对记录/TLS 证书在 `Data\DeskflowSettings\` 的真实搬入搬回；
- 不清 `Data\` 直接覆盖安装时 DefaultData 不会补种（按 4.5 的机制推断，需实机确认）。
- Bitwarden 的 `.paf.exe` 安装后实机启动：`bitwarden-appdata` 在 `App\Bitwarden\` 与 `Data\` 间搬移、单文件 EXE 正常自解压运行、无个人数据随包分发。
- Core Temp 的 `.paf.exe` 安装后实机启动：直接点击经 `RunAsAdmin=force` 的 UAC 提示后驱动加载正常、`CoreTemp.ini` 在 `App\CoreTemp\` 与 `Data\` 间搬移、中文语言文件生效；以及一次真实升级循环验证固定 URL 源能靠 `archiveCache` + `{version}` 拿到新版文件。
- HFS 2 / HFS 3 的 `.paf.exe` 安装后实机启动：HFS 2 用种子 `hfs.ini` 在 8080 端口免提权启动、默认中文 `hfs.lng` 生效且可用 `hfs.en.lng` 回退英文、退出后 `hfs.ini` 从 `App\HFS2\` 搬回 `Data\`；HFS 3 配置/日志/插件写入 `Data\HFSData\` 并在退出后搬回，通过浏览器访问管理页，升级后配置不丢。
- Honeyview 的 `.paf.exe` 安装后实机启动：首次启动时在语言选择框选简体中文、图片/压缩包浏览正常、退出后 `setting.ini` 从 `App\Honeyview\` 搬回 `Data\` 并在升级后保留。

MobaXterm 从本地 26.4 自动检测到上游 26.7 并打包，证明 `urlHtml` + `DownloadUrlRegex` 链路可用；Deskflow 验证了 `SeedDataFiles` 与 `{Name, Target}` 的闭环（真实报错 → 查 Launcher/安装器源码 → 修复重建 → 重装验证）。Core Temp 补上了 `urlHtml` + `DownloadUrlTemplate` + `archiveCache` + `{version}` 这条"固定 URL、内容原地更新"的链路。

## 10. 管理员权限需求评估（2026-12-17）

| 应用 | 结论 | 依据 |
|---|---|---|
| Core Temp | `RunAsAdmin=force` | 读取 CPU DTS 需要加载内核驱动；非提权直接点击会失败。 |
| Deskflow | 不设置 | Windows daemon 是以 SYSTEM 运行的服务，只有 MSI 安装版提供；portable 包没有 daemon，种子 `Deskflow.conf` 会让 GUI 主动禁用 service mode。给 GUI 提权既不能替代该服务，也无法在 UAC/登录界面控制客户端。 |
| MobaXterm | 不设置 | 官方明确 portable 单 EXE 不需要安装或管理员权限。 |
| Bitwarden / Netcatty / Termark / WindTerm / WinBox | 不设置 | 均为用户态客户端，数据写在 `App\`、`Data\` 或 `%APPDATA%`，不加载驱动/服务、不写 HKLM。WinBox 的设备发现是普通网络访问，不需提权。 |
| HFS 2 / HFS 3 | 不设置 | HFS 2 用种子 `hfs.ini` 的 `port=8080`，HFS 3 用启动参数 `--port 8080`；都不监听需提权的 80 端口。 |

## 11. HFS 2 / HFS 3 与同类文件共享工具选型（2026-12-17）

结论：**两个都接入，分成独立应用**。用户反馈 HFS 3 的 Node/网页管理体验不如 HFS 2 的经典原生界面顺手，因此 `apps\HFS2`（v2.4-rc07）保留为日常首选，`apps\HFS3`（3.4.3）作为活跃维护、无 2.x CVE 的备选。官方明确说明 HFS 2.3–2.4 存在未修复的远程代码执行漏洞，**HFS 2 仅限可信内网使用**；对外暴露优先 HFS 3。本地 `hfs-windows-x64-0.55.0` 是旧 beta，不打包。HFS 2 的上游已冻结（最后一个官方 release 是 2020-08-02），官方只提供 `hfs.exe` + `hfs.lng` 两个资产而非 zip，均下载后 git 跟踪在 `apps\HFS2\files\`，构建完全离线。

| 方案 | 优点 | 不接入本仓库的原因 |
|---|---|---|
| HFS 2.x / 0.55 beta | 体积极小、经典拖拽分享 | 2.x 按用户偏好接入 `apps\HFS2`，但带未修复 CVE 告警；0.55 是旧 beta，不打包。 |
| FileBrowser / Copyparty | 功能强、跨平台、权限细 | 偏服务器形态，需要较多参数或配置文件；“选文件即分享”的直观性不如 HFS，且版本源与单 EXE 结构不如 HFS 稳定。 |
| Caddy / Nginx | 生产级 HTTPS、性能与审计能力强 | 需要写配置，不是给普通用户的临时分享工具；更适合长期服务而非 PortableApps 菜单里的绿色应用。 |
| Python `http.server` / Node `http-server` | 零安装、命令一行 | 依赖本机运行时，没有图形界面、账户/权限/限速。 |
| Syncthing / FileZilla Server | 分别适合 P2P 同步和 FTP 管理 | 协议与使用场景不同，访客不能只用浏览器下载。 |

HFS 3 的 `config.yaml`、日志和已安装插件写在当前工作目录。打包时把 `WorkingDirectory` 指向 `App\HFS3\data`，该目录由 `[DirectoriesMove] HFSData` 映射到 `Data\HFSData`；上游 zip 自带的 6 个插件通过 `SeedDataFiles` 预置到 `App\DefaultData\HFSData\plugins\`，首次启动后用户配置全部留在 `Data\`。默认 80 端口需要管理员权限，因此 launcher 固定传 `--port 8080 --cwd .`，不需要 `RunAsAdmin`。HFS 2 则把默认 `hfs.ini`（`active=yes`、`port=8080`）放进 `files\`，通过 `DataFiles` 让 Launcher 在 `Data\` 与 `App\HFS2\` 间搬移，避免首次运行的 shell 集成提示和提权需求。官方 `hfs.lng` 只有英文；包内默认使用 NaitLee 针对 RC7 的社区简体中文翻译（键集合并与官方一致），英文原版保留为 `hfs.en.lng` 供回退。

## 12. 任务栏固定与 BaseAppID（2026-12-30）

**现象**：PortableApps.com Platform 右键菜单里的「固定到任务栏」对所有自打包应用都是灰色，而官方列表安装的 PAF 可以点。

**原因**：PA Platform 从 v16 起要求应用在自己的 `App\AppInfo\appinfo.ini` 的 `[Control]` 段声明 `BaseAppID`（Windows AppUserModelID）才允许生成可固定的快捷方式；平台默认禁用，官方对无任务栏图标的应用甚至规定写 `NOT-NEEDED`。我们的 `New-AppInfoIni` 只写了 `Icons=1` / `Start=<AppId>.exe`，没有 `BaseAppID`，所以一律灰掉。这与软件本身无关。

**尝试与实测**：在 `New-AppInfoIni` 统一补 `BaseAppID=%BASELAUNCHERPATH%\App\<AppDirName>\<MainExe>`，用 Arke 单应用实测：固定项确实变可点，但启动后出现**双图标**（一个固定图标 + 一个运行态图标）。曾一度回退，后因用户需要任务栏固定快捷启动而重新启用，见下方「决定」。

**根因**：Windows 靠 AppUserModelID 把「固定快捷方式」和「运行窗口」合并成一个任务栏按钮，两者 ID 必须一致。PA 平台写入的 ID 来自 `BaseAppID` 展开后的路径字符串；而 Arke 便携版在运行时调用 `SetCurrentProcessExplicitAppUserModelID` 显式设置 `Koimsurai.Arke.<FNV-1a(小写 exe 完整路径)>`——哈希依赖**用户本机安装路径**，打包时无法预知，也没有环境变量 / 命令行 / 配置 / 注册表覆盖项。任何静态 `BaseAppID` 都对不上，双图标无解。这正是 PortableApps 官方论坛里 Zotero 7、Google Chrome 遇到的同一问题：官方对这类"每台机器动态 AppID"的应用最终直接移除了「固定到任务栏」能力。同样用 Rust / GPU / Electron 框架、可能自设 AppUserModelID 的应用（Winc、Argus、Netcatty、Bitwarden 等）也有同类隐患，一刀切写 `BaseAppID` 反而引入双图标风险。

**决定（2026-12-30 调整）**：统一在 `New-AppInfoIni` 写 `BaseAppID` / `BaseAppID64`，指向 launcher 实际运行的主 exe（`%BASELAUNCHERPATH%\App\<AppDirName>\<MainExe>`，与 `ProgramExecutable` 一致；`MainExe` 在写 metadata 前已由 `Copy-AppFilesIntoPaf` 归一化为 `LauncherExe`）。目的是让 PortableApps 菜单里的「固定到任务栏」可用，方便把常用软件钉在任务栏快速启动——菜单条目多时逐个找不方便。代价是自设动态 AppUserModelID 的应用（已知 Arke）会出现双图标，用户接受这一取舍，不为个别应用开特例增加复杂度。

补充：`BaseAppID` 只改固定快捷方式的 AppUserModelID，不改快捷方式目标；目标始终是 `<AppId>Portable.exe`（launcher），Data 映射与便携性不受影响。少数自设动态 ID 的应用若想单图标固定，仍可按官方论坛的手动办法（用 7+ Taskbar Tweaker 读出本机 AppID 填进安装后的 `appinfo.ini` 并刷新平台菜单），属本机一次性操作，不进打包流程。

参考：PortableApps.com Format 3.9 `[Control]` 规范、`portableapps.com/node/71620`（Zotero）、`portableapps.com/node/66367`（Chrome）。
