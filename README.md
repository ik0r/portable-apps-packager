# portable-apps-packager

把绿色版软件自动打包成 **PortableApps.com Format** 的 `.paf.exe`。目标是：打包过程尽量无需人工参与，生成的安装包能被 PortableApps 菜单识别，升级时个人配置不丢失。

仓库命名为 `portable-apps-packager`：全小写加连字符是 GitHub 仓库名的通用写法，既保留了官方 `PortableApps` 品牌的可读性，也明确本仓库负责“下载 + 组装 + 编译 PAF 安装包”，而不只是“更新”。`apps/` 目录用于按软件扩展，后续新增软件不需要再改仓库名。

## 当前状态（2026-12-16）

| 应用 | 版本 | 安装包 | SHA256 |
|---|---:|---|---|
| Deskflow Portable | 1.27.0 | `output\DeskflowPortable_1.27.0.paf.exe` | `109c9b58032c50ade0d994cb2fbad1d865dbf7c472c45e8f6cac32102584015d` |
| Netcatty Portable | 1.2.3 | `output\NetcattyPortable_1.2.3.paf.exe` | `a509bf47f99260dadf00240dd0bdec66cf4523aadf02765c29b584fbf627845d` |
| Termark Portable | 1.10.0 | `output\TermarkPortable_1.10.0.paf.exe` | `f420f2519861b0b47360d974ac4203595c8819378ce8e2e8f0832880e19a9bda` |
| WinBox Portable | 4.5 | `output\WinBoxPortable_4.5.paf.exe` | `37b402ee530b7577cb7f7119679c9732269ed6682b3a172be8a4094b939fc302` |
| WindTerm Portable | 2.7.0 | `output\WindTermPortable_2.7.0.paf.exe` | `7b404f14bc512248fab50f0489c7e996f345a95daacbc9d19a7234bab085dc98` |
| MobaXterm Portable | 26.7 | `output\MobaXtermPortable_26.7.paf.exe` | `73b7a33c45aa8e27ab0d4768065d82b4aca7b5b619e53b8f757fe39f333b625f` |

`check.ps1` 最新结果：六个应用均为上游最新版本。MobaXterm 从本地 26.4 自动检测并打包到上游 26.7。

## 为什么不用 PortableApps 自带更新器

PortableApps 平台的“检查更新”只按 `AppId` 查询硬编码的 `portableapps.com/updater/` 中央数据库。第三方软件即使有合法的 `appinfo.ini` 和 `PackageVersion`，也无法注册进该数据库，因此会被静默跳过。

本仓库不试图绕过这个限制，而是把其余步骤自动化：

1. 查询上游最新版本（GitHub Releases / 官网 CDN）。
2. 下载官方便携包并输出 SHA256 供核对。
3. 解压、剔除不该进 `App\` 的用户数据和构建中间产物。
4. 组装标准 PAF 目录（`App\`、`Data\`、`appinfo.ini`、launcher 配置、图标、`help.html`）。
5. 直接调用 PortableApps 官方工具内置的 `makensis.exe`，无 GUI 编译出 `.paf.exe`。
6. 安装器保留 `Data\`，从而保留配置。

## 使用

首次使用或换机器克隆后，先运行一次：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\bootstrap.ps1
```

它会在 `src\tool-packages\` 下载官方工具包并校验 SHA256，然后解压到 `src\tools\`。`src\tools\` 不入库。

日常操作（仓库根目录）：

```powershell
# 检查上游版本
.\scripts\check.ps1

# 预览将要构建什么，不实际打包
.\scripts\build.ps1 -App netcatty -DryRun

# 构建指定应用（默认查询最新版本）
.\scripts\build.ps1 -App netcatty
.\scripts\build.ps1 -App termark

# 强制重建同版本
.\scripts\build.ps1 -App netcatty -Force

# 用本机 ThirdPartyApps 里的现有版本打包，不联网下载
.\scripts\build.ps1 -App netcatty -UseInstalled

# 版本源不可自动查询时使用：走配置里的 InstalledVersion / CurrentDownloadUrl
.\scripts\build.ps1 -App <name> -NoUpdateCheck

# 构建全部应用
.\scripts\build.ps1 -App all
```

也可以直接运行 `build.bat`：

```bat
build.bat check
build.bat netcatty -Force
build.bat termark
build.bat all
```

## 数据保留

Electron 类应用的 `data\` 是运行时用户数据，不进入 PAF 的 `App\`。脚本会：

- 用 `robocopy /XD data` 把数据目录排除在程序主体之外；
- 在 PAF 的 `Data\data\` 建立数据目录；
- 在 launcher 配置中写：

```ini
[DirectoriesMove]
data=%PAL:AppDir%\Netcatty\data
```

这样运行时 `App\Netcatty\data` 实际映射到 `Data\data`；退出后数据回到 `Data\data`。`installer.ini` 中还有 `[DirectoriesToPreserve]`，用于升级安装时兜底保留。

并非所有程序都把数据放在软件目录内。截至目前有三种模式：

- **软件目录内的子目录**（Netcatty、Termark 的 `data`，WindTerm 的 `.wind`，Deskflow 的 `settings`）：用 `DataDirectories`。
- **系统 APPDATA 目录**（WinBox 的 `%APPDATA%\MikroTik\WinBox`）：用 `ExternalDataDirectories`，仍经 launcher 重定向到 PAF `Data\`。
- **软件根目录的单个文件**（MobaXterm 的 `MobaXterm.ini`、`MobaXterm backup.zip`）：用 `DataFiles`（FilesMove）。
- **数据目录内必须预置的默认文件**（Deskflow 的 `settings\Deskflow.conf`）：用 `SeedDataFiles`。上游包自带一份默认配置，但 `DataDirectories` 会把整个目录排除出 `App\`，若不预置，软件首次运行找不到配置文件就会回退到系统目录。脚本会把这份文件从上游根目录种到 `App\DefaultData\<Data键>\`，Launcher 首次运行（`Data\settings` 尚不存在时）会自动把它复制进 `Data\`。**注意不能种到 `PAF\Data\`**——标准 PortableApps Installer 只打包 `App\*`，根本不打 `Data\`。

注意：`Termark` 的 `.portable` 是应用根目录下的隐藏标记文件，不能放进 `DataFiles` 做 FilesMove。脚本会显式复制顶层隐藏文件，把它保留在 `App\Termark\` 下。

Deskflow 有两点要留意：便携版必须依赖 `settings\Deskflow.conf` 存在才会把设置写回应用目录，因此这份 conf 由 `SeedDataFiles` 预置（经 `App\DefaultData\DeskflowSettings\` → Launcher 复制到 `Data\`）；而用户真实的屏幕配置与 TLS 证书（`settings\tls\`）是首次安装后产生的个人数据，不打包进安装包。另外 `settings` 是 PortableApps Launcher 的**保留键名**，不能直接作为 `DataDirectories` 的键，否则启动即弹 `You can't [DirectoriesMove] settings` 错误；Deskflow 用 `{Name: "DeskflowSettings", Target: "settings"}` 把 PAF `Data\` 键名改成 `DeskflowSettings`、运行时仍映射到应用内的 `settings\`。另外 `DefaultData` 只在 Launcher 自己的 `Data\settings` 不存在时复制，已跑过 Launcher 的旧目录覆盖安装不会补种，升级/重装需先卸载旧版并清掉遗留的 `Data\` 目录（已实测通过）。

有些软件带有路径极深的只读资源目录（如 WindTerm 的 PowerShell 命令库），会让 NSIS `File` 命令打开失败。这类目录用配置里的 `ExcludePaths` 排除（相对应用根目录，脚本用 `robocopy /XD` 跳过）。

新增软件时如何判断该用哪种、已有 `data` 如何处理、构建后如何验证，见[实现说明的 data 目录关联机制](docs/IMPLEMENTATION_NOTES.md#5-data-目录关联机制)。

## 应用图标

PortableApps 菜单读取 `App\AppInfo\appicon.ico` 和 `appicon_16/32/75/128.png`。每个应用的图标随其它资产一起放在自己的目录里：

```text
apps\deskflow\icons\
apps\netcatty\icons\
apps\termark\icons\
apps\winbox\icons\
apps\windterm\icons\
apps\mobaxterm\icons\
```

`build.ps1` 优先使用 `apps\<name>\icons\` 下的图标，找不到时才回退到官方模板图标。图标由 `scripts\import_icons.ps1` 从原生 EXE 的资源段提取生成，见[实现说明第 10 节](docs/IMPLEMENTATION_NOTES.md#10-应用图标生成)。

## 目录结构

架构原则是**公共逻辑在 `scripts\`，每个软件的全部资产在 `apps\<name>\`**：`scripts\` 是与具体软件无关的通用引擎，`apps\<name>\` 是自包含的软件目录。增删一个软件 = 增删一个目录，不触碰引擎，也不影响其它软件。

```text
portable-apps-packager/
  apps/
    _template/           新增软件模板（复制整个目录）
      config.json
      icons/  hooks/  resources/
    deskflow/  netcatty/  termark/  winbox/  windterm/  mobaxterm/
      每个软件一个自包含目录，结构如下：
      config.json        版本源、exe 名、数据映射等配置
      icons/             该软件真实图标 appicon.ico / PNG
      hooks/             可选：pre-build / pre-package / post-package.ps1
      resources/         可选：要覆盖进 App 目录的补丁/配置文件
  scripts/               公共引擎（与具体软件无关）
    build.ps1            下载 -> 解压 -> 组装 PAF -> 编译 launcher/installer
    check.ps1            比较配置版本与上游最新版本
    common.ps1           共享 helper：应用发现、配置读取、hook 执行、日志/下载/解压
    bootstrap.ps1        拉取并校验官方工具链
    import_icons.ps1     从 EXE 图标资源生成 appicon.ico / PNG
  src/tools/             官方工具链解压结果（不入库）
  src/tool-packages/     官方工具原始包（不入库）
  downloads/             上游便携包缓存
  staging/               每次构建唯一的临时 PAF 目录
  output/                成品 .paf.exe
  logs/                  检查报告与构建日志
  docs/                  流程与实现说明
```

### 每个软件目录的构成

| 路径 | 必需 | 作用 |
|---|---|---|
| `config.json` | 是 | 软件元数据、版本源、`MainExe`、数据目录映射等 |
| `icons/` | 否 | 该软件真实图标；缺失时回退官方模板图标 |
| `resources/` | 否 | 构建时原样覆盖进 `App\<AppDirName>\` 的文件（补丁、默认配置等）；`.gitkeep` 会被忽略 |
| `hooks/pre-build.ps1` | 否 | 下载/暂存前执行，可改写版本/下载地址 |
| `hooks/pre-package.ps1` | 否 | 文件已暂存、metadata 未写时执行，可打补丁或改配置 |
| `hooks/post-package.ps1` | 否 | `.paf.exe` 生成后执行，可用于签名/拷贝/通知 |

所有 hook 均为可选，声明 `param([hashtable]$Context)`；`$Context` 含 `Name`、`Config`、`Version`、`Url`、`PafDir`、`PafFile` 等字段。详见[实现说明的目录架构章节](docs/IMPLEMENTATION_NOTES.md#11-目录架构与扩展机制)。

## 工具链来源

`bootstrap.ps1` 固定并校验以下官方工具版本：

- PortableApps.com Application Template 3.9.2 — SHA256 `8aaf17a33b3cc8e9bf759578e8664f15fbd0b08d4643abf003f7efa7021369f6`
- PortableApps.com Installer 3.9.26 — SHA256 `819cf1edd6203255804125849ef2444e431624c42d9d44daff2cb135ba3f26aa`
- PortableApps.com Launcher 2.2.9 — SHA256 `7bc93e47b885d5e953fa2082a2e65169ae98128026ac4d747f774a23bd01345b`

打包流程直接调用内置 `makensis.exe`，不依赖官方 GUI generator。

## 新增软件

1. 复制整个 `apps\_template\` 目录为 `apps\<name>\`（含 `config.json` 与空的 `icons/`、`hooks/`、`resources/`）。
2. 编辑 `apps\<name>\config.json`，填写 `Id`、`Name`、`AppDirName`、`MainExe`、`DataDirectories`。
3. 选择 `VersionSource`：
   - `GitHub`：填 `Owner` / `Repo` / `AssetPattern`，其中 `{version}` 是版本占位符。
   - `UrlYaml`：填 `VersionUrl` / `VersionRegex` / `DownloadUrlTemplate`，可选 `FallbackUrlTemplate`。
   - `UrlHtml`：从官网 HTML 正则抓版本和下载地址；填 `VersionUrl` / `VersionRegex` + `DownloadUrlRegex`（URL 含随机串时用）或 `DownloadUrlTemplate`（URL 有规律时用）。
   - `Manual`：配合 `-NoUpdateCheck` 使用。
4. 数据位置：软件目录内的数据目录填 `DataDirectories`；写在 APPDATA 的用 `ExternalDataDirectories`；根目录的单个配置/会话文件用 `DataFiles`；数据目录内必须预置的默认文件用 `SeedDataFiles`（如 Deskflow 的 `settings\Deskflow.conf`）。主 exe 文件名带版本号的，用 `MainExePattern` + `LauncherExe` 归一化（注意以**官方包内文件名**为准，不是本地改名）。
5. 运行 `.\scripts\import_icons.ps1 -Name <name> -Exe <exe>`，图标会写入 `apps\<name>\icons\`。
6. 如需覆盖补丁文件或自定义构建步骤，把文件放进 `resources\`，或按需添加 `hooks\` 下的脚本（见上表）。
7. 运行 `.\scripts\check.ps1` 和 `.\scripts\build.ps1 -App <name>`。

不再需要某个软件时，直接删除 `apps\<name>\` 整个目录即可，`check.ps1` 和 `build.ps1 -App all` 会自动不再包含它。

完整字段说明、坑位和新增软件检查清单见：

- [日常使用流程](docs/WORKFLOW.md)
- [实现说明与踩坑记录](docs/IMPLEMENTATION_NOTES.md)
