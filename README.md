# portable-updater

自动把绿色版软件打包成 **PortableApps.com Format** 的 `.paf.exe`，然后在 PortableApps 平台里像普通软件一样手动安装。

## 为什么这样做

PortableApps 平台自带的「检查更新」**无法检查第三方手动添加的软件**：它读取每个 `appinfo.ini` 的 `PackageVersion`，用 `AppId` 去硬编码的 `portableapps.com/updater/` 中央数据库比对，用户无法往该数据库添加条目。因此第三方软件会被静默跳过。

本仓库不试图绕过该限制，而是把流程做到**最省事**：

1. 自动查询上游最新版本（GitHub Releases / 官网 CDN）
2. 自动下载官方便携版并校验 SHA256
3. 自动组装成标准 PAF 目录结构（含 `appinfo.ini`、launcher、Data 数据保留）
4. 用 PortableApps 官方工具链**全自动**编译出 `.paf.exe`
5. 你在 PortableApps 里双击 `.paf.exe` 手动安装（安装器会保留 `Data` 里的个人数据）

## 支持的软件

| 配置 | 软件 | 版本来源 |
|---|---|---|
| `apps/netcatty.json` | Netcatty | GitHub Releases (`binaricat/Netcatty`) |
| `apps/termark.json` | Termark | 官网 CDN `f.next-terminal.com/termark/latest.yml` |

后续新增软件只需复制一份 `apps/*.json` 并修改字段，无需改脚本。

## 使用

> 首次使用（或换新机器克隆仓库后）先运行一次 `scripts\bootstrap.ps1`，它会校验/下载内置工具链。
> 当前工作副本已包含工具链，可直接使用。

在 PowerShell 中（仓库根目录）：

```powershell
# 1. 检查有没有新版本
.\scripts\check.ps1

# 2. 打包单个软件（自动取最新版本）
.\scripts\build.ps1 -App netcatty

# 只预览，不实际打包
.\scripts\build.ps1 -App netcatty -DryRun

# 用本机 ThirdPartyApps 里已安装的版本打包（不联网下载）
.\scripts\build.ps1 -App netcatty -UseInstalled

# 强制重新打包某个已存在的版本
.\scripts\build.ps1 -App netcatty -Force

# 打包全部
.\scripts\build.ps1 -App all
```

生成的安装包在 `output\`，例如 `output\NetcattyPortable_1.2.4.paf.exe`。
双击它，安装目标选你的 PortableApps 根目录（如 `S:\PortableApps`），安装器会自动放到 `PortableApps\NetcattyPortable\`。

## 目录结构

```
portable-updater/
  apps/          每个软件的 JSON 配置
  scripts/       build.ps1 / check.ps1 / common.ps1
  src/tools/     PortableApps 官方工具链（Launcher / Installer / Template，由 bootstrap.ps1 拉取，不入库）
  downloads/     缓存的上游便携包
  staging/       临时 PAF 组装目录
  output/        成品 .paf.exe
  logs/          构建与检查日志
```

## 数据保留（重要）

携带用户数据的目录（如 Electron 应用的 `data`）在打包时会被放进 PAF 的 `Data\` 而不是 `App\`，并在 launcher 配置里用 `[DirectoriesMove]` 指回应用目录。这样以后升级安装时，个人配置/连接信息不会丢失。`installer.ini` 里也写了 `DirectoriesToPreserve` 作为崩溃时的兜底。

## 工具链来源

`src/tools/` 内含官方工具的原始安装包解压结果：

- PortableApps.com Application Template 3.9.2 — SHA256 `8aaf17a33b3cc8e9bf759578e8664f15fbd0b08d4643abf003f7efa7021369f6`
- PortableApps.com Installer 3.9.26 — SHA256 `819cf1edd6203255804125849ef2444e431624c42d9d44daff2cb135ba3f26aa`
- PortableApps.com Launcher 2.2.9 — SHA256 `7bc93e47b885d5e953fa2082a2e65169ae98128026ac4d747f774a23bd01345b`

打包流程直接调用工具内置的 `makensis.exe`（NSIS 编译器），因此无需图形界面，可完全自动化。

## 新增软件（以 WinBox 为例）

1. 复制 `apps/netcatty.json` 为 `apps/winbox.json`。
2. 按该软件的版本来源填写 `VersionSource`（支持 `GitHub` 和 `UrlYaml` 两种类型）。
3. 填 `AppDirName`（放进 `App\` 的目录名）、`MainExe`（主程序文件名）、`DataDirectories`（需要保留的数据目录）。
4. 运行 `.\scripts\check.ps1` 和 `.\scripts\build.ps1 -App winbox`。

如果版本来源无法自动查询，可把 `VersionSource.Type` 设为 `Manual`，并在 `InstalledVersion` / `CurrentDownloadUrl` 里填好，然后用 `-NoUpdateCheck` 打包。
