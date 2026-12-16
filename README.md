# portable-apps-packager

把绿色版软件自动打包成 **PortableApps.com Format** 的 `.paf.exe`，再按 PortableApps 的常规方式手动安装。目标是：软件出现在 PortableApps 菜单中，升级时个人配置不丢失，打包过程尽量无需人工参与。

仓库命名为 `portable-apps-packager`：全小写加连字符是 GitHub 仓库名的通用写法，既保留了官方 `PortableApps` 品牌的可读性，也明确本仓库负责“下载 + 组装 + 编译 PAF 安装包”，而不只是“更新”。`apps/` 目录用于按软件扩展，后续新增软件不需要再改仓库名。

## 当前状态（2026-12-16）

| 应用 | 版本 | 安装包 | SHA256 |
|---|---:|---|---|
| Netcatty Portable | 1.2.3 | `output\NetcattyPortable_1.2.3.paf.exe` | `a509bf47f99260dadf00240dd0bdec66cf4523aadf02765c29b584fbf627845d` |
| Termark Portable | 1.10.0 | `output\TermarkPortable_1.10.0.paf.exe` | `f420f2519861b0b47360d974ac4203595c8819378ce8e2e8f0832880e19a9bda` |

两个应用已安装到：

- `S:\PortableApps\PortableApps\NetcattyPortable`
- `S:\PortableApps\PortableApps\TermarkPortable`

`check.ps1` 最新结果：两个应用均为上游最新版本。原始 `ThirdPartyApps` 里的 `data` 目录已迁移到各自 PAF 的 `Data\data`。

## 为什么不用 PortableApps 自带更新器

PortableApps 平台的“检查更新”只按 `AppId` 查询硬编码的 `portableapps.com/updater/` 中央数据库。第三方软件即使有合法的 `appinfo.ini` 和 `PackageVersion`，也无法注册进该数据库，因此会被静默跳过。

本仓库不试图绕过这个限制，而是把其余步骤自动化：

1. 查询上游最新版本（GitHub Releases / 官网 CDN）。
2. 下载官方便携包并输出 SHA256 供核对。
3. 解压、剔除不该进 `App\` 的用户数据和构建中间产物。
4. 组装标准 PAF 目录（`App\`、`Data\`、`appinfo.ini`、launcher 配置、图标、`help.html`）。
5. 直接调用 PortableApps 官方工具内置的 `makensis.exe`，无 GUI 编译出 `.paf.exe`。
6. 用户双击 `.paf.exe` 安装；安装器保留 `Data\`，从而保留配置。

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

### 安装时选哪个目录

安装目标应选 **PortableApps 应用根目录**，在本机是：

```text
S:\PortableApps\PortableApps
```

不是 `S:\PortableApps`。安装器会自动在其下创建 `<AppId>\` 子目录，例如：

```text
S:\PortableApps\PortableApps\NetcattyPortable
S:\PortableApps\PortableApps\TermarkPortable
```

安装后如菜单未立即刷新，重启 PortableApps Platform 或菜单。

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

注意：`Termark` 的 `.portable` 是应用根目录下的隐藏标记文件，不能放进 `DataFiles` 做 FilesMove。脚本会显式复制顶层隐藏文件，把它保留在 `App\Termark\` 下。

## 应用图标

PortableApps 菜单读取 `App\AppInfo\appicon.ico` 和 `appicon_16/32/75/128.png`。仓库为两个应用保存了各自的真实图标：

```text
apps\icons\netcatty\
apps\icons\termark\
```

`build.ps1` 优先使用 `apps\icons\<配置名>\` 下的图标，找不到时才回退到官方模板图标。Netcatty 使用猫头图标，Termark 使用白色 `T` 图标。

更换已安装应用的图标后，需要重启 PortableApps Platform 或菜单才会刷新显示。

## 目录结构

```text
portable-apps-packager/
  apps/                每个软件一个 JSON 配置
    _template.json     新增软件模板
    netcatty.json
    termark.json
    icons/             每个应用真实图标（按配置名分目录）
  scripts/
    build.ps1          下载 -> 解压 -> 组装 PAF -> 编译 launcher/installer
    check.ps1          比较配置版本与上游最新版本
    common.ps1         共享 helper
    bootstrap.ps1      拉取并校验官方工具链
  src/tools/           官方工具链解压结果（不入库）
  src/tool-packages/   官方工具原始包（不入库）
  downloads/           上游便携包缓存
  staging/             每次构建唯一的临时 PAF 目录
  output/              成品 .paf.exe
  logs/                检查报告与构建日志
  docs/                流程与实现说明
```

## 工具链来源

`bootstrap.ps1` 固定并校验以下官方工具版本：

- PortableApps.com Application Template 3.9.2 — SHA256 `8aaf17a33b3cc8e9bf759578e8664f15fbd0b08d4643abf003f7efa7021369f6`
- PortableApps.com Installer 3.9.26 — SHA256 `819cf1edd6203255804125849ef2444e431624c42d9d44daff2cb135ba3f26aa`
- PortableApps.com Launcher 2.2.9 — SHA256 `7bc93e47b885d5e953fa2082a2e65169ae98128026ac4d747f774a23bd01345b`

打包流程直接调用内置 `makensis.exe`，不依赖官方 GUI generator。

## 新增软件

1. 复制 `apps\_template.json` 为 `apps\<name>.json`。
2. 填写 `Id`、`Name`、`AppDirName`、`MainExe`、`DataDirectories`。
3. 选择 `VersionSource`：
   - `GitHub`：填 `Owner` / `Repo` / `AssetPattern`，其中 `{version}` 是版本占位符。
   - `UrlYaml`：填 `VersionUrl` / `VersionRegex` / `DownloadUrlTemplate`，可选 `FallbackUrlTemplate`。
   - `Manual`：配合 `-NoUpdateCheck` 使用。
4. 运行 `.\scripts\check.ps1` 和 `.\scripts\build.ps1 -App <name>`。

完整字段说明、坑位和新增软件检查清单见：

- [日常使用流程](docs/WORKFLOW.md)
- [实现说明与踩坑记录](docs/IMPLEMENTATION_NOTES.md)
