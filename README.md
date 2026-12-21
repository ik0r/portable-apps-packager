# portable-apps-packager

把绿色版软件自动打包成 **PortableApps.com Format** 的 `.paf.exe`：查询版本、下载校验、解压、组装 PAF、调用官方 `makensis.exe` 编译。安装由用户自行完成；官方更新器只查自己的中央数据库，第三方 AppId 不会被更新，因此升级走本仓库的 `check.ps1` + `build.ps1` + 手动安装。

## 当前状态（由 `check.ps1 -RefreshHashes` 从产物 + manifest 自动合并）

| 应用 | 版本 | 安装包 | SHA256 |
|---|---:|---|---|
| AirPlay Portable | 20130401 | `output\AirPlayPortable_20130401.paf.exe` | `9809db4fc0985884144094addb48e01121655f9f9b37c0a3719be124251609e8` |
| Bandizip 6 Portable | 6.29 | `output\Bandizip6Portable_6.29.paf.exe` | `e6c396da4193b7820959016427582592663eca5c8eae330556520a1750e3f3bd` |
| Bitwarden Portable | 2026.11.2 | `output\BitwardenPortable_2026.11.2.paf.exe` | `125819368c277cf8ffdd6ed3c00ff75bc4303f2687f5f28e2fd697003d19f5c6` |
| Core Temp Portable | 1.21 | `output\CoreTempPortable_1.21.paf.exe` | `81bd9343726e35b004d9efb2b8ab84594d7ac2a7c954394b1f5a7b5511601973` |
| Deskflow Portable | 1.27.0 | `output\DeskflowPortable_1.27.0.paf.exe` | `5d86c9060bee2d4e569477fc7efe6b5c3329cf7f09e8e5364993dbd5370fd209` |
| Hash Portable | 1.04 | `output\HashPortable_1.04.paf.exe` | `1d613704d7b4b9de1d4687f10239eb76907dac67b2c285af5d312a96965eb990` |
| HashMyFiles Portable | 2.52 | `output\HashMyFilesPortable_2.52.paf.exe` | `6262e2c03be461803e06d9f1481217e2050093f455708cf8708aae91afea844d` |
| HFS 2 Portable | 2.4-rc07 | `output\HFS2Portable_2.4-rc07.paf.exe` | `fce8ab5249f4efac7708544db8fb947d33924fdceeb746e0c7cd83bd503932c7` |
| HFS 3 Portable | 3.4.3 | `output\HFS3Portable_3.4.3.paf.exe` | `2f73faff3feefdc639a2409ab2d508ad0ddb87ee9f8845543dc3625900ae0805` |
| Honeyview Portable | 5.53 | `output\HoneyviewPortable_5.53.paf.exe` | `a74dc032782416103f950479886634485f95c433e9da12e46d857d740e68ef9d` |
| MobaXterm Portable | 26.7 | `output\MobaXtermPortable_26.7.paf.exe` | `2053f3185a7f4bb9e99f5c157c73383d7e4a634248b516a13072bceb5aa23767` |
| Netcatty Portable | 1.2.4 | `output\NetcattyPortable_1.2.4.paf.exe` | `f69e71e6dbc774755e8425c0a238bb4d41f40ee8b67eb86f7849138270a910d1` |
| PixPin Portable | 3.7.4.8 | `output\PixPinPortable_3.7.4.8.paf.exe` | `1576504612f25f9394a014103b590ee10403ce86d442d89013832d98d0d3e5bd` |
| Snipaste Portable | 2.11.3 | `output\SnipastePortable_2.11.3.paf.exe` | `6c837dc5f361dda0b0c6fb7f853e2c2e81f658156807bab1a2446511c913d7ba` |
| Termark Portable | 1.10.2 | `output\TermarkPortable_1.10.2.paf.exe` | `41b2da0ba7786f5b3c9a18eeee2c7c4f7d6f9478092e809042f0b280923f7939` |
| WinBox Portable | 4.5 | `output\WinBoxPortable_4.5.paf.exe` | `2a7772bf62fa529d24a7cf3d9d2f76e5c284d715eddbbbfd754397d9167bdb20` |
| WindTerm Portable | 2.7.0 | `output\WindTermPortable_2.7.0.paf.exe` | `3c8e167bb2896eeb2ad8cbc8a6a56c749d67b8056188d6b580da4c04d4fc9eb9` |

## 快速开始

首次使用或换机器：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\bootstrap.ps1
```

日常操作（仓库根目录）：

```powershell
.\scripts\check.ps1                              # 检查上游版本
.\scripts\build.ps1 -App netcatty -DryRun        # 预览，不打包
.\scripts\build.ps1 -App netcatty                # 构建指定应用
.\scripts\build.ps1 -App netcatty -Force         # 强制重建同版本
.\scripts\build.ps1 -App netcatty -InstalledSource "D:\path\to\extracted\app"  # 用本地已解压拷贝打包（不下载，路径自定；不能与 -App all 同用）
.\scripts\build.ps1 -App <name> -NoUpdateCheck   # 版本源不可自动查询时
.\scripts\build.ps1 -App <name> -Verify          # 构建后自检包结构（失败则退出码 1）
.\scripts\build.ps1 -App <name> -CleanStage      # 构建成功后删除本次 staging
.\scripts\verify.ps1 -App netcatty               # 单独验证已有产物的包结构
.\scripts\build.ps1 -App all                     # 构建全部
.\scripts\detect.ps1                             # CI 判定预览：哪些应用要构建/仅同步/跳过（不联网下载字节）
.\scripts\sync-and-commit.ps1 -DryRun            # 预览 CI 回写（不会提交/推送）
.\scripts\check.ps1 -RefreshHashes               # 离线合并产物到上表：同 appId 只取最新版，其它行保留
.\scripts\check.ps1 -RefreshHashes -PruneMissing # 显式删除本地已无产物的行（空 output 会拒绝执行）
.\scripts\check.ps1 -App winbox -MarkInstalled 4.5  # 安装后统一回写 version.installed，避免多处手改
.\scripts\check.ps1 -App hashmyfiles              # urlHtml probe：抓官网版本号（几 KB 网页），只读不改仓库
.\scripts\check.ps1 -FailOnUpdate                # CI/计划任务：有更新或错误时退出码 1
.\scripts\clean.ps1                              # 预览可清理的 staging 目录（dry-run）
.\scripts\clean.ps1 -Keep 2 -Apply               # 确认后真正清理，构建目录每应用保留最新 2 个；verify 残留单独分组保留
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\run.ps1  # 回归测试（需 Pester 3.4+，兼容 5.x）
```

也可用 `build.bat check`、`build.bat <name> [-Force]`、`build.bat all`。

### 可信度与可复现

- **上游完整性锚点**：下载主程序时按优先级校验 SHA256 —— config 的 `bytes.sha256` > GitHub Release asset 的 `digest` > 缓存 sidecar。首次下载/命中旧缓存时记录 `downloads\<file>.sha256`，之后缓存命中会校验它，防止上游同名覆盖或缓存损坏（工具自举仍用固定哈希）。清单用 `hashOrigin` 区分锚点：`config` / `github-digest` 是本次配置或上游接口背书；`sidecar` 是首次见到的 TOFU 基线；`manifest-sidecar` 是复用历史构建清单的基线；`git-tracked-archive` / `git-tracked-dir-tree` / `installed-source-tree` 表示离线本地源。若同版本上游换文件，需同时删 `downloads\<file>` 和 `downloads\<file>.sha256` 再重建；报错信息按锚点来源给出对应恢复步骤（sidecar 才提示删这两个文件；`manifest-sidecar` 优先建议普通构建重新解析 URL/digest，或写显式 pin；只有坚持 `-NoUpdateCheck` 离线重建时才在确认 manifest 里 `upstreamUrl` 后删 manifest、缓存和 sidecar；config/GitHub pin 提示更新 pin 或核对上游；工具/BundledFiles 固定哈希不会引导绕过校验）。`github` / `urlYaml` / `urlHtml` probe 的下载 URL 每次由 `version` 维度联网解析；`fixed` probe 的离线源保留 `bytes.url` 仅作溯源。`bytes.source=archiveCache` 是**通用版本化缓存**：`bytes.path` 含 `{version}` 占位符（如 `files\x-{version}.zip`），build 解析版本后先查该版本缓存——命中且哈希一致就直接用（不联网），未命中才下载并写入，随后清理其它版本的旧缓存。`files\` 为 git 跟踪；`downloads\` 或留空为 git 忽略。`hashmyfiles` / `hash` 用此模式：check 只抓官网网页拿版本号（几 KB），build 才按版本取字节。无 upstream digest 的 `urlHtml` probe（WinBox / MobaXterm / Core Temp）跑普通构建前先删掉旧的 `downloads\<file>.sha256`：这类源没有 digest 覆盖旧基线，缓存命中会先因 sidecar 失配报错（报错已提示删缓存 + sidecar），删后再构建即成功，只是多一步。
- **构建清单**：每个 `output\*.paf.exe` 旁生成同名 `.manifest.json`，记录版本、上游 URL/SHA256（显式本地源为 `null`）、来源指纹（目录源为稳定树哈希）、`hashOrigin`、脚本/7-Zip/官方工具包哈希、`config.json` 与 `resources\` / `hooks\` / `icons\` 的输入哈希、构建时间、产物哈希和 `-Verify` 状态。`-NoUpdateCheck` 只把清单当 URL/哈希回退，config 里的显式 pin 永远优先；回退哈希以 `manifest-sidecar` 标注，不再误报为 config pin。
- **旧版本自动清理**：某应用成功构建出新版本后，`build.ps1` 自动删除 `output\` 里该应用**更旧版本**的 `.paf.exe` 与 manifest（按清单内容里的 `appId` / `version` 判定，不按文件名；只删严格更旧的，重建旧版不会误删新版；坏清单跳过保留待查）。因此仓库里每个应用始终只留当前版本，历史版本由 GitHub Release 保存。`-NoPruneStale` 可关闭该行为。
- **CI 按应用增量构建 + 自动回写版本**：GitHub Actions 在推送 `main`、每周计划任务或手动触发时，先跑 `scripts/detect.ps1` 逐个应用判断是否需要重建，不再全量构建。每个应用有自己的 Release tag `<AppId>-<版本>-<12位指纹>`，tag 里含应用名（在 Release 列表搜应用名即可找到安装包），该 Release 的 assets 只有这一个应用的 `.paf.exe` + manifest。指纹覆盖 `config.json`（去掉 CI 回写的 `version.installed`）、`resources\` / `icons\` / `hooks\` / `files\`、共享脚本与工具链 pin；版本升级或任一输入变化才会生成新 tag 并构建，共享脚本变化则所有应用一并重建。若 Release 已存在但仓库状态落后（版本没回写、manifest 缺失或指纹/输入哈希变化），detect 会安排一次**仅同步**修复，避免部分构建失败后再也不会自愈；manifest 里记录同一指纹，所以仅改配置或共享脚本导致的重建也能自愈。sync job 不用 Actions artifact：它用 `gh release download --pattern '*.manifest.json'` 直接从各应用 Release 取回小清单，按清单里的 `packageSha256` 刷新 README，然后在 sync 侧清理旧 manifest，只暂存并提交 `apps\*\config.json` / `README.md` / `output\*.manifest.json`，外加从 Release manifest 实际恢复的那几个版本化 archiveCache ZIP（build 在独立 runner 上替换/删除的 ZIP，sync 按清单中的上游 URL/哈希重新取回后按**精确路径**暂存；其他应用手工维护的 `files\` 输入不会被扫入；不占 artifact 配额；同版本缓存字节的手动替换不计入指纹，但 build 会用清单哈希校验、不会误用旧字节）。是否同步只比较 `buildFingerprint`，`buildInputsSha256` 仅作溯源。`.paf.exe` 仍 gitignore、只在 Release 分发，推送回 `main`。manifest 只忽略 `buildTime`/`verifiedAt` 这两个时间戳；`packageSha256` 必须与 README 的 SHA 列保持一致，所以不会被当作易变字段丢弃。GITHUB_TOKEN 的推送不会再次触发 workflow。手动运行时 `apps` 填 `all`（默认）或逗号分隔子集（如 `pixpin,snipaste`，目录名或 Id 均可），`force` 勾选则**所有选中应用（包括 Release 已存在且仓库最新的）都重新构建**，新包自检通过后才删除旧 Release 并重建，失败不会破坏旧包。脚本支持 `-DryRun` / `-NoPush` 本地验证。**首次切换到该方案时**，旧的 `build-*` Release 没有按应用 tag，所以第一次会为每个应用各建一个 Release（一次性全量），之后只构建变化的应用。详见 [docs/WORKFLOW.md](docs/WORKFLOW.md#ci-增量构建与-release)。
- **自检失败隔离**：`build.ps1 -Verify` 失败会把 `.paf.exe` 与 manifest 移到 `output\_failed\`，并在 manifest 记录 `verified: false`；下次不带 `-Force` 重建不会误判为 `SKIP`。
- **状态自动回写**：README 状态表由 `-RefreshHashes` 从产物 + manifest **合并**：同 `appId` 只保留最新版，匹配行更新、新行追加、其它行原样保留；`output\` 为空时直接跳过，绝不因新克隆仓库而清空表格。只有显式加 `-PruneMissing` 才删除缺失行。安装新版本后用 `-MarkInstalled` 回写 `version.installed`（联网源的下载 URL 由 `version` probe 解析，版本由官网页面/API 自动读出，无需手工维护）。二者配合消除原先 config / README / 文档清单三份手工状态漂移。旧产物保留的历史 manifest（`hashOrigin` 为 `asset-digest-or-sidecar`、缺 `buildInputsSha256` / `verified`）属 legacy schema，功能不受影响；只有重新构建才会升级为当前 schema。

## 数据保留

绿色软件运行时写入的 `data\`、`settings\` 等目录不能进 `App\`。脚本用 `robocopy /XD` 排除源数据目录，在 launcher 写 `[DirectoriesMove]`：`data=%PAL:AppDir%\Netcatty\data`（等号左边是 PAF `Data\` 键，右边是程序期望的运行时路径）。`Data\` 由 Launcher 首次运行时创建，标准 Installer 不打包它；初始文件走 `App\DefaultData\`。`installer.ini` 的 `[DirectoriesToPreserve]` 是升级时的兜底保留。

配置字段按数据位置选择：

| 配置字段 | 用途 | 例子 |
|---|---|---|
| `DataDirectories` | 软件目录内需持久化的目录 | Netcatty/Termark 的 `data`、WindTerm 的 `.wind`、Deskflow 的 `settings`、Bitwarden 的 `bitwarden-appdata` |
| `ExternalDataDirectories` | 写在 APPDATA 等系统目录的数据 | WinBox 的 `%APPDATA%\MikroTik\WinBox` |
| `DataFiles` | 应用根目录的单个配置/会话文件 | MobaXterm 的 `MobaXterm.ini`、`MobaXterm backup.zip`；Core Temp 的 `CoreTemp.ini`；Bandizip 6 的 `Bandizip.ini`；HashMyFiles 的 `HashMyFiles.cfg` |
| `SeedDataFiles` | 需在 `App\DefaultData\` 预置、首次运行复制到 `Data\` 的初始文件 | Deskflow 的 `settings\Deskflow.conf` |
| `BundledFiles` | 构建时从官网下载的附加文件，复制进 `App\<AppDir>\` | Core Temp 官网的 `Languages\zh-CN.lng` |
| `RunAsAdmin` | Launcher 请求管理员权限：`force`（拒绝则不启动）、`try`（拒绝则降级）、`compile-force` | Core Temp 的 `force`（驱动需要提权） |
| `CommandLineArguments` / `WorkingDirectory` | 启动参数与工作目录 | HFS 3 的 `--port 8080 --cwd .`，工作目录指向映射后的 `Data\HFSData` |

`App\DefaultData\` 是 PortableApps Launcher 的初始数据目录：随 `App\` 打包，首次运行（Launcher 自己的 `Data\settings` 不存在）时按原结构复制到 `Data\`，之后不再复制，避免覆盖用户数据。凡是希望 `Data\` 一开始就存在文件的场景，都把初始内容放进 `App\DefaultData\<Data键>\`，不要放进 `PAF\Data\`（标准 Installer 不打包 `Data\`）。`SeedDataFiles` 只是脚本侧自动生成这份 DefaultData 的便捷字段，也可用 `resources\` 手工放置。判断条件是 `Data\settings` 是否存在，覆盖安装到已运行过的旧目录不会重新复制，需全新安装或卸载后清理遗留 `Data\` 重装。

程序自带的固定配置（非用户数据）若需改动——例如关闭自动更新/广告推送——把改好的文件放进 `apps\<name>\resources\`，构建时覆盖进 `App\<AppDir>\`，不写进仓库的程序 ZIP 也不碰注册表。Bandizip 6 即用此清空 `config.ini` 的 `[UPDATER]` URL（软件设置仍留在 `Bandizip.ini`，按 `DataFiles` 持久化）。官方单独提供的语言包也走 `resources\`：如 HashMyFiles 把简中 `HashMyFiles_lng.ini` 放进 `resources\`，构建时覆盖进 `App\HashMyFiles\`，由程序按固定文件名自动加载；语言包是固定程序资源（非用户数据），不放 `DataFiles`。

注意：`settings` 是 Launcher 保留键名，应用数据目录若叫 `settings`，用 `DataDirectories` 的 `{Name, Target}` 改用别的 Data 键名（见实现说明第 4 节）。`Termark\.portable` 这类顶层隐藏标记文件不能放进 `DataFiles`，脚本会显式保留在 `App\<AppDir>\`。路径极深的只读资源目录（如 WindTerm 的 PowerShell 命令库）会让 NSIS `File` 失败，用 `ExcludePaths` 排除。

详细机制见[实现说明的数据目录章节](docs/IMPLEMENTATION_NOTES.md#4-data-目录关联机制)。

## 图标

PortableApps 菜单读取 `App\AppInfo\appicon.ico` 和 `appicon_16/32/75/128.png`。图标放在 `apps\<name>\icons\`，`build.ps1` 优先使用，缺失才回退官方模板。新软件用 `scripts\import_icons.ps1 -Name <name> -Exe <原生EXE路径>` 生成，替换图标后 `build.ps1 -App <name> -Force` 重建。脚本依赖的 7-Zip 和 IrfanView 都按需从官方下载、校验 SHA256、缓存到仓库 `downloads\`，解压到 `src\tools\` 下使用（7-Zip 用官方 x64 安装包内的完整版，需用自带的 `7zr.exe` 引导解压），均不依赖本机预装或本地目录。详见[实现说明的图标章节](docs/IMPLEMENTATION_NOTES.md#7-应用图标生成)。

## 目录结构

公共逻辑在 `scripts\`，每个软件的全部资产在 `apps\<name>\`：增删软件 = 增删一个目录。

```text
portable-apps-packager/
  apps/
    _template/           config.json + icons/ hooks/ resources/
    airplay/  bandizip6/  bitwarden/  coretemp/  deskflow/  hfs2/  hfs3/  hash/  hashmyfiles/  honeyview/  mobaxterm/  netcatty/  pixpin/  snipaste/  termark/  winbox/  windterm/
      config.json        版本源、exe 名、数据映射等配置
      icons/             真实图标 appicon.ico / PNG（可选，缺失回退模板）
      files/             上游已冻结时 git 跟踪的原始程序文件或 ZIP（可选）
      resources/         构建时覆盖进 App\<AppDirName>\ 的文件（可选，如 Bandizip 6 关闭更新的 config.ini）
      hooks/             pre-build / pre-package / post-package.ps1（可选）
  scripts/               build.ps1 / check.ps1 / common.ps1 / verify.ps1 / clean.ps1 / cli.ps1 / bootstrap.ps1 / import_icons.ps1 / detect.ps1 / sync-and-commit.ps1 / gh-helpers.ps1 / generate_splash.py
  src/tools/             官方工具链解压结果（不入库）
  src/tool-packages/     官方工具原始包（不入库）
  downloads/             上游便携包缓存
  staging/               每次构建唯一的临时 PAF 目录
  output/                成品 .paf.exe
  logs/                  检查报告与构建日志
  docs/                  流程与实现说明
```

hook 可选，声明 `param([hashtable]$Context)`；`$Context` 含 `Name`、`Config`、`Version`、`Url`、`PafDir`、`PafFile` 等字段，改动会传回引擎。详见[实现说明的架构章节](docs/IMPLEMENTATION_NOTES.md#8-架构与扩展机制)。

## 工具链

`bootstrap.ps1` 固定并校验官方 Application Template / Installer / Launcher（版本与 SHA256 以 `common.ps1` 的 `Get-BootstrapToolSpecs` 为准，不在文档重复，避免升级时漂移）。`src\tools\`、`src\tool-packages\`、`downloads\` 不入库，换机器后重跑 bootstrap 即可；bootstrap 第一步会通过 `Ensure-SevenZip` 按需下载完整版 7-Zip（含 `downloads\7zr.exe` 引导器，版本/哈希见 `common.ps1` 的 `Ensure-SevenZip`），build/图标脚本共用该自举函数，全仓库无需预装 7-Zip。打包直接调用内置 `makensis.exe`，不依赖官方 GUI generator。

## 新增软件

1. 复制 `apps\_template\` 为 `apps\<name>\`，填 `config.json` 的 `Id`、`Name`、`AppDirName`、`shape.mainExe`。`Category` 必须是 PortableApps 官方合法值之一：`Accessibility` / `Development` / `Education` / `Games` / `Graphics & Pictures` / `Internet` / `Music & Video` / `Office` / `Security` / `Utilities`（大小写与 `&` 精确匹配）；写错（如 `Graphics & Media`）平台不会报错，但会把软件归到"其它"类别。看图用 `Graphics & Pictures`，SSH/终端/网络工具用 `Internet`，压缩/硬件监控用 `Utilities`，密码管理用 `Security`。
2. 配置三维模型（`version` / `bytes` / `shape`，字段细节看 `apps\_template\config.json`）：
   - **`version.probe`**（版本怎么发现）：`github`（`Owner`/`Repo`/`AssetPattern`；monorepo 加 `TagPrefix` 按 tag 前缀选组件，如 Bitwarden 桌面版 `desktop-v`，避免 `/latest` 误指 web 版）、`urlYaml`（`latest.yml` + `VersionRegex`/`DownloadUrlTemplate`）、`urlHtml`（HTML 正则抓版本/链接，含固定直链）、`fixed`（版本冻结，取 `version.installed`，不联网）。`version.installed` 是当前/安装版本。
   - **`bytes.source`**（字节从哪来）：`download`（联网下载到 git 忽略的 `downloads\`，URL 由 probe 解析）、`archiveCache`（下载到 `bytes.path` 缓存并复用；`files\` git 跟踪、`downloads\` 或空 git 忽略，跟踪状态由路径派生）、`localArchive`（git 跟踪的 ZIP，构建时解压）、`localDir`（git 跟踪的已解压目录，直接复制）。`bytes.sha256` 是可选的完整性 pin；`bytes.url` 仅作溯源/离线回退，在线 probe 不需要填写。固定 URL 原地换内容时用 `archiveCache` + `{version}` 路径，不再需要 `cacheByVersion`。
   - **`shape.type`**（字节怎么组装）：`archive`（ZIP/7z 解压）、`directory`（已解压文件直接复制）、`singleFile`（单个便携 EXE 直接放入 `App\<AppDir>\`）。`shape.mainExe` 是主程序；EXE 文件名带版本时用 `shape.mainExePattern` + `shape.launcherExe` 归一化；`shape.archiveRoot` 指定解压根。
3. 按数据位置配置 `DataDirectories` / `ExternalDataDirectories` / `DataFiles` / `SeedDataFiles`（与三维无关，顶层字段）。若语言包/插件是主程序包外单独提供的，用 `BundledFiles` 配 URL 与 `App\<AppDir>\` 内目标路径，构建时下载并校验，不把本地文件复制进仓库。GitHub 单文件 50 MiB 起警告、100 MiB 硬拒、仓库建议 <1 GB，几 MB 的 zip 直接 git 跟踪即可，不需要 LFS/Release；zip 很大时才考虑 LFS（免费 10 GB 存储/月流量）或 GitHub Release 资产（单资产 <2 GiB）。若程序加载驱动/服务或写 HKLM，设 `RunAsAdmin: force`，让直接点击也通过 Launcher 弹 UAC 提权（拒绝则不启动；Windows 不允许静默绕过 UAC）。若程序把配置写在工作目录，用 `WorkingDirectory` 指向映射后的 `App\<AppDir>\<data目录>`，并用 `CommandLineArguments` 传 `--cwd .`、端口等参数（HFS 用这条链路免管理员启动）。
4. 运行 `scripts\import_icons.ps1 -Name <name> -Exe <exe>` 生成图标；如需补丁/自定义步骤，放 `resources\` 或 `hooks\`。
5. 跑 `scripts\check.ps1` 和 `scripts\build.ps1 -App <name>`；用 `-DryRun` 先确认版本与 URL。
6. 安装成功后用 `.\scripts\check.ps1 -App <name> -MarkInstalled <版本>` 统一回写 `config.json` 的 `version.installed` 并合并 README 状态表，否则 `check.ps1` 仍报旧版本。

删除软件直接删 `apps\<name>\` 目录，引擎和其它软件不受影响。完整检查清单见[实现说明](docs/IMPLEMENTATION_NOTES.md#6-新增软件检查清单)。

更多流程与排障见[日常使用流程](docs/WORKFLOW.md)，实现决策见[实现说明与踩坑记录](docs/IMPLEMENTATION_NOTES.md)。
