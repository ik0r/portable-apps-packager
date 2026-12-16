# 实现说明与踩坑记录

本文记录为什么脚本这样写、哪些行为是刻意设计、以及以后新增软件时需要避开的坑。

## 1. 方案边界

目标：

- 自动完成第三方绿色软件的版本查询、下载、校验、解压、PAF 组装和 `.paf.exe` 编译；
- 产出的安装包符合 PortableApps.com Format，能被平台菜单识别；
- 升级时保留用户配置；
- 不修改 PortableApps 平台自身。

范围外的事：

- 安装 `.paf.exe`、选择安装目录、刷新菜单等，由用户自行完成，不属于本仓库职责。
- 让 PortableApps 平台内置更新器自动更新第三方 AppId。该更新器只查官方中央数据库，用户无法注册第三方应用。

因此方案是：**下载 + 打包全自动化，产出 `.paf.exe` 供用户安装。**

## 2. PAF 目录契约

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

- `AppId`（如 `NetcattyPortable`）是平台识别应用的 ID，也是安装目录名。
- `AppDirName`（如 `Netcatty`）是应用主体在 `App\` 下的目录名；launcher 的 `ProgramExecutable` 相对 `App\` 写，例如 `Netcatty\Netcatty.exe`。
- `PackageVersion` 必须是 4 段，如 `1.2.3.0`；`DisplayVersion` 才是用户看到的 `1.2.3`。
- `[Control] Start` 指向 PAF 根目录的 launcher，不是原生 EXE。
- `Data\data` 与 `App\<AppDirName>\data` 通过 launcher 的 `[DirectoriesMove]` 双向映射。
- `installer.ini` 的 `[DirectoriesToPreserve]` 保留的是运行时路径 `App\<AppDirName>\data`，作为升级安装时的兜底。

## 3. Headless 构建链

官方 GUI 工具并非都不能命令行调用，但本仓库采用了更底层的稳定路径。

### 3.1 Launcher

`PortableApps.comLauncherGenerator.exe` 尝试自动编译时曾因 appinfo 未就绪而无法产出 launcher。最终直接调用其内置 NSIS 脚本：

```text
makensis.exe
  /O<log>
  /DPACKAGE=<PAF 目录>
  /DNamePortable=<显示名>
  /DAppID=<AppId>
  /DVersion=<PackageVersion>
  Other\Source\PortableApps.comLauncher.nsi
```

生成的 launcher INI 必须注意：

```ini
[Launch]
ProgramExecutable=Netcatty\Netcatty.exe
```

这里曾出现过双反斜杠 `Netcatty\\Netcatty.exe` 的 bug，导致启动路径错误；现已修正为单反斜杠。

### 3.2 Installer

脚本把 `Installer` 工具中的 `App\installer\*` 拷贝到 PAF 的 `Other\Source\`，并从 `App\default_bits\*.bmp` 复制 header bitmap。

`PortableApps.comInstallerConfig.nsh` 由脚本生成，必须写成 **UTF-16LE with BOM**。否则 NSIS 会把 `!define` 解析成乱码/无效命令。

配置文件里定义：

```nsis
!define PORTABLEAPPNAME "Netcatty Portable"
!define APPID "NetcattyPortable"
!define VERSION "1.2.3.0"
!define FILENAME "NetcattyPortable_1.2.3.paf.exe"
!define INSTALLERMULTILINGUAL
!define USES_ENGLISH
!define USES_SIMPCHINESE
!define USES_TRADCHINESE
```

调用 `makensis.exe /DNSISDIR=... PortableApps.comInstaller.nsi` 后，NSIS 的 `OutFile "..\..\..\<name>.paf.exe"` 实际输出到 PAF 目录的**父级 staging 目录**，不是 PAF 根目录。脚本最后把它移动到 `output\`。

### 3.3 工具链固定版本

`bootstrap.ps1` 固定并校验：

| 工具 | 版本 | SHA256 前缀 |
|---|---|---|
| Application Template | 3.9.2 | `8aaf17a3...` |
| Installer | 3.9.26 | `819cf1ed...` |
| Launcher | 2.2.9 | `7bc93e47...` |

`src\tools\` 和 `src\tool-packages\` 被 `.gitignore` 排除，不进入 Git。换机器后运行 `bootstrap.ps1` 可重建。

注意：`bootstrap.ps1` 只检查关键文件是否存在，不校验解压后每个文件。若怀疑工具损坏，删除 `src\tools\<tool>` 后重新运行。

## 4. 版本源处理

### GitHub

`apps\netcatty.json` 使用：

```json
"VersionSource": {
  "Type": "GitHub",
  "Owner": "binaricat",
  "Repo": "Netcatty",
  "AssetPattern": "Netcatty-{version}-win-x64.zip"
}
```

`{version}` 会被替换为去掉 `v` 前缀的版本号，例如 release tag `v1.2.3` -> `1.2.3` -> 资产 `Netcatty-1.2.3-win-x64.zip`。

### UrlYaml

`apps\termark.json` 使用 `latest.yml`：

```json
"VersionSource": {
  "Type": "UrlYaml",
  "VersionUrl": "https://f.next-terminal.com/termark/latest.yml",
  "VersionRegex": "version:\\s*([0-9.]+)",
  "DownloadUrlTemplate": "https://f.next-terminal.com/termark/Termark-{version}-portable-x64.zip",
  "FallbackUrlTemplate": "https://ff.next-terminal.com/termark/Termark-{version}-portable-x64.zip"
}
```

注意：

- `latest.yml` 里的资产主要是 installer exe，不是 portable zip；脚本只用它的 `version` 字段，然后按官网下载模式拼 zip URL。
- 备用 CDN 是 `ff.next-terminal.com`，主站失败时自动 fallback。
- PowerShell 5.1 下 `Invoke-WebRequest.Content` 对 YAML 可能返回 `byte[]`，`check.ps1` 已做 UTF-8 解码兼容。

### Manual

无法自动查询时：

```json
"VersionSource": { "Type": "Manual" }
```

然后用 `-NoUpdateCheck` 打包，版本和下载地址取自 `InstalledVersion` / `CurrentDownloadUrl`。

## 5. data 目录关联机制

### 5.1 要解决的问题

绿色软件的 `data\` 是运行时产生/修改的用户数据（配置、会话、连接信息、缓存）。PAF 规范要求这类数据放在 `Data\`，这样升级时覆盖 `App\` 不会丢数据。但原生程序把路径写死到 `App\<AppDir>\data`，所以需要一层映射把两者关联起来。

整个机制由 JSON 里的一个配置项 `DataDirectories` 驱动，`build.ps1` 据此在四处联动：

| 环节 | 代码位置 | 动作 | 效果 |
|---|---|---|---|
| 复制程序文件 | `robocopy /XD` | 把 `<appRoot>\<d>` 排除在 `App\<AppDir>\` 之外 | 打包时不把个人数据打进安装包 |
| 建立 Data 占位 | `New-Item` | 创建 PAF 的 `Data\<d>\` 空目录 | 让 launcher 映射的键存在 |
| 写 launcher | `[DirectoriesMove]` | `<d>=%PAL:AppDir%\<AppDir>\<d>` | 运行时把 `Data\<d>` 映射成程序期望的路径 |
| 写 installer | `[DirectoriesToPreserve]` | 运行时路径 `App\<AppDir>\<d>` | 升级安装时的兜底保留 |

### 5.2 DirectoriesMove 的方向（最容易搞反）

```text
PAF 内永久位置：  Data\data
程序运行时看到：  App\<AppDir>\data
```

launcher 启动时把 `Data\data` 映射为 `App\<AppDir>\data`，程序照旧读写自己的 `data`；退出时把变更搬回 `Data\data`。语法**等号左边是 PAF `Data\` 下的目录名，右边是程序期望的运行时路径**：

```ini
[DirectoriesMove]
data=%PAL:AppDir%\Netcatty\data
```

### 5.3 新增软件时如何配置 DataDirectories

判断标准：**程序运行时会写入、且你希望在升级后保留的目录**才列进去。

- Electron 应用通常是 `data`，也可能是 `userData`、`config` 等，以程序实际写盘位置为准。
- 不要列程序自带、只读、不需要持久化的目录（如 `resources`、`locales`）。
- 目录名必须与程序期望的一致——因为 DirectoriesMove 的键就是目录名，写错则映射不上。
- 多个数据目录可以列多个，脚本逐一处理。

配置示例：

```json
"DataDirectories": ["data", "config"]
```

会自动生成：

```ini
[DirectoriesMove]
data=%PAL:AppDir%\MyApp\data
config=%PAL:AppDir%\MyApp\config
```

### 5.4 已有 data 目录的处理

分两个层面，不要混淆：

1. **打包时**：脚本用 `robocopy /XD` 自动排除源目录里的 `data`，绝不会把它打进 `App\`。所以即使从一台已经用过的软件目录打包，也不会夹带个人数据。
2. **首次部署时**：把旧 `data` 的内容复制进新 PAF 的 `Data\<d>\`。这一步不在打包脚本内，用 robocopy 并排除运行期临时文件：

```powershell
robocopy.exe <旧data目录> <新PAF>\Data\<d> /E /R:0 /W:0 /NFL /NDL /NJH /NJS /NP `
  /XF lockfile DIPS-wal SharedStorage-wal *-journal
```

路径用变量或占位符，不要写死盘符——本仓库是对外可复用的打包工具，不能绑定某一台机器的目录结构。以后升级只需覆盖安装新的 `.paf.exe`，不必再迁移。

### 5.5 边界情况

- **单个文件**要持久化（不是目录）时用 `DataFiles`，会生成 `[FilesMove]` / `[FilesToPreserve]`。
- **顶层隐藏标记文件**（如 Termark 的 `.portable`）不要放进 `DataFiles`。脚本会显式复制顶层隐藏文件，把它留在 `App\<AppDir>\`。
- **已提交的具体案例**：
  - Netcatty：`.updaterId` 实际在 `data\` 内，属于运行时数据，`DataFiles` 应为空。
  - Termark：`.portable` 是便携模式标记，必须留在 `App\Termark\`，`DataFiles` 也为空。此前 `.portable` 未被显式复制，导致旧包需重建；最终包已修复并验证 `App\Termark\.portable` 存在。

### 5.6 构建后如何验证

检查三样即可确认关联正确：

- `App\<AppDir>\<d>` 不存在（已被排除）；
- `Data\<d>\` 存在（占位目录已建）；
- `Launcher\<AppId>.ini` 里有正确的 `[DirectoriesMove]` 行。

## 6. 踩过的坑

| 坑 | 表现 | 处理 |
|---|---|---|
| PortableApps 更新器不支持第三方 | 菜单中能看到，但更新器查不到 | 用 `check.ps1` + `build.ps1` + 手动安装 |
| 官方 Launcher Generator 不稳定 | 传 PAF 目录后未可靠产出 launcher | 直接调用底层 `makensis.exe` |
| Installer 配置编码错误 | NSIS 报 `Invalid command: "!"` | `PortableApps.comInstallerConfig.nsh` 写 UTF-16LE with BOM |
| 缺 header bitmap | `PortableApps.comInstallerHeaderRTL.bmp -> no files found` | 从 `default_bits\*.bmp` 复制到 `Other\Source\` |
| 缺 `help.html` | `File: "..\..\help.html" -> no files found` | 从模板复制到 PAF 根目录 |
| 日志写在源目录里被打包 | NSIS 尝试打开自身日志文件 | 日志改写到仓库 `logs\`，不放 `Other\Source\` |
| `Copy-Item` 遇缓存长路径失败 | `DirectoryNotFoundException` | 改用 `robocopy.exe` 并排除缓存目录 |
| NSIS 打不开超长 XML | `.nativecodeanalysis.xml` 打开失败 | 排除 `obj\`、`*.tlog`、`*.nativecodeanalysis.xml`、`*.lastbuildstate` |
| 递归删除被环境拦截 | `SAFE_DELETE_FAIL_CLOSED` | 不做递归删除；每次构建用唯一时间戳 staging 目录 |
| PowerShell 5.1 YAML 响应是 byte[] | 正则匹配不到 version | 先按 UTF8 解码为字符串 |
| 图标自动提取不可用 | `Add-Type` / 反射加载 .NET 被拦截，Python 命中 Store alias | 改为一次性用 7-Zip 提取 PE `ICON` 资源 + IrfanView 生成 PNG/ICO，放入 `apps\icons\`；`build.ps1` 优先使用这些文件 |
| Git Bash 参数 `/O` 被 MSYS 改写 | 变成 `O:/...` | 在 PowerShell 中调用，或测试时设 `MSYS2_ARG_CONV_EXCL='*'` |
| Termark CDN 域名写错 | `f.typeaudit.com` 失败 | 正确为 `f.next-terminal.com`，备用 `ff.next-terminal.com` |
| latest.yml 指向 installer exe | 不是便携 zip | 版本从 yml 读，便携包 URL 按官网模板拼 |
| `Other\*.* -> no files found` 警告 | 早期 staging 的 `Other` 为空 | 非致命；脚本后来显式创建 `Other`，构建成功 |

## 7. 已验证状态

验证日期：2026-12-16。

| 项目 | 结果 |
|---|---|
| Netcatty 构建 | `output\NetcattyPortable_1.2.3.paf.exe`，SHA256 `a509bf47...845d` |
| Termark 构建 | `output\TermarkPortable_1.10.0.paf.exe`，SHA256 `f420f251...a9bda` |
| 应用图标 | 两个 PAF 已用真实图标重建；提取校验与 `apps\icons\` 源文件一致 |
| PAF 结构 | 7-Zip 能识别为 NSIS 包，内部包含 launcher、appinfo、App\、Other\ |
| 版本检查 | `check.ps1`：1.2.3 / 1.10.0 均为最新 |
| Git | 工作区干净；全部提交作者统一为 `ik0r <2631733+ik0r@users.noreply.github.com>` |

尚未验证：

- 实际双击启动两个 Electron 应用并观察菜单图标/分类；
- 图形安装向导的点击流程；
- 一次真实“安装新版本并确认 Data 保留”的升级循环。

## 8. 新增软件检查清单

新增 `apps\<name>.json` 后逐项确认：

- [ ] `Id` 全局唯一，通常以 `Portable` 结尾。
- [ ] `AppDirName` 与压缩包内的应用目录一致，或 `ArchiveRoot` 能自动定位到 `MainExe`。
- [ ] `MainExe` 文件名大小写正确。
- [ ] `DataDirectories` 只列真正需要持久化的目录。
- [ ] 顶层隐藏标记文件不应放进 `DataFiles`。
- [ ] `VersionSource` 类型与 URL 模板正确，先跑 `check.ps1`。
- [ ] 先跑 `-DryRun` 看版本和 URL，再正式构建。
- [ ] 构建成功后检查 `appinfo.ini`、`Launcher\<AppId>.ini`、`installer.ini`。
- [ ] 安装后更新 JSON 的 `InstalledVersion`。
- [ ] 若要换图标，替换 `App\AppInfo\appicon*.png/ico` 后重建。

当前 `winbox` 只是后续候选，尚未写配置文件。

## 9. 命名约定

仓库（本地目录与 GitHub 仓库名）统一为 `portable-apps-packager`。命名演进：`portable-updater`（职责过窄）→ `portable-packager` → `portable-apps-packager`。最终采用全小写加连字符：官方品牌写作驼峰 `PortableApps`，去掉驼峰后用连字符 `portable-apps` 补回词边界，可读性好且符合 GitHub 仓库名的 kebab-case 惯例。本仓库的真实职责是“下载 + 组装 + 编译 PAF 安装包”，PortableApps 平台内的更新器仍无法检查第三方 AppId；叫 packager 更能表达长期维护多个第三方应用。每个具体应用由 `apps\<name>.json` 描述，因此继续加入新软件时无需再改仓库名或脚本结构。

## 10. 应用图标生成

PortableApps 菜单读取 `App\AppInfo\appicon.ico` 与 `appicon_16/32/75/128.png`。模板图标只作为兜底；当前两个应用已使用自己的真实图标。

生成方法（一次性操作，不需要在每次构建时重复）：

1. 用 7-Zip 从原生 EXE 中提取图标资源：

   ```powershell
   7z x -y "-o<scratch>" <app.exe> '.rsrc\1033\ICON\*'
   ```

2. Netcatty 的资源本身就是 PNG，尺寸为 16/24/32/48/64/128/256，直接取 16/32/128，并用 IrfanView 把 128 缩放到 75：

   ```powershell
   i_view64.exe <src128.png> "/resize=(75,75)" "/convert=<dst75.png>" /silent
   ```

3. Termark 的资源是单图 ICO，内部为 DIB。用 IrfanView 转成 16/32/128 PNG，并同样缩放出 75。

4. 多尺寸 `appicon.ico` 通过 PowerShell 手工组装 ICONDIR：Netcatty 用 PNG 帧，Termark 用 ICO 内的 DIB 帧。这样保留了各应用原始的多尺寸图标，比用单一尺寸拉伸更清晰。

5. 成品存放在：

   ```text
   apps\icons\netcatty\
   apps\icons\termark\
   ```

6. `build.ps1` 按配置名优先复制 `apps\icons\<name>\appicon*`，不存在时才回退到官方模板。

注意：当前脚本不会自动为新软件提取图标；新软件可按上述方法人工准备图标文件。
