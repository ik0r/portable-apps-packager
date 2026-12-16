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

`apps\netcatty\config.json` 使用：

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

`apps\termark\config.json` 使用 `latest.yml`：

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

### UrlHtml

用于官网没有 API / yml、只有下载页 HTML 的软件（本次的 winbox、MobaXterm）。从页面文本正则提取版本，下载地址有两种来源：

```json
"VersionSource": {
  "Type": "UrlHtml",
  "VersionUrl": "https://mobaxterm.mobatek.net/download-home-edition.html",
  "VersionRegex": "MobaXterm Home Edition v([0-9.]+)",
  "DownloadUrlRegex": "(https://download\\.mobatek\\.net/[^\"]*MobaXterm_Portable_v[0-9.]+\\.zip)"
}
```

- `DownloadUrlRegex`：从同一页面直接抓完整下载链接。适合 URL 里含**随机串/时间戳**的情况——MobaXterm 的链接是 `download.mobatek.net/<随机数字>/MobaXterm_Portable_v26.7.zip`，随机段无法用 `{version}` 模板拼出来，只能整条抓取。捕获组 1 作为 URL，其中仍可用 `{version}` 占位符。
- `DownloadUrlTemplate`：URL 有稳定规律时用 `{version}` 拼。winbox 早期配置用过，后改为 `DownloadUrlRegex`。

一个更稳的变体：**版本和下载链接都锚定在同一条 URL 上**。winbox 的页面里版本号只出现在下载路径 `winbox/4.5/...` 中，标题附近的正则容易误匹配（见第 6 节），所以直接让 `VersionRegex` 匹配 `winbox/([0-9.]+)/WinBox_Windows\.zip`，与 `DownloadUrlRegex` 指向同一条链接，避免两处版本不一致。

`check.ps1` 对 UrlHtml 只做版本提取与比较，不解析下载地址。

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

### 5.5 外部数据目录（APPDATA / LOCALAPPDATA）

有些程序（典型是 WinBox）**根本不在软件目录下写数据**，而是写到用户目录，例如：

- `%APPDATA%\MikroTik\WinBox`（会话、地址簿 `Addresses.cdb`、`settings.cfg.viw2`、`workspaces\`）
- `%LOCALAPPDATA%\MikroTik\WinBox`（cache）

这类程序用 `ExternalDataDirectories` 配置，仍靠 PAL 的 `[DirectoriesMove]` 重定向，只是目标在系统目录而非 `App\`：

```json
"ExternalDataDirectories": [
  { "Name": "WinBoxAppData", "Target": "%APPDATA%\\MikroTik\\WinBox" },
  { "Name": "WinBoxCache", "Target": "%LOCALAPPDATA%\\MikroTik\\WinBox" }
]
```

生成的 launcher：

```ini
[DirectoriesMove]
WinBoxAppData=%APPDATA%\MikroTik\WinBox
WinBoxCache=%LOCALAPPDATA%\MikroTik\WinBox
```

要点：

- **等号左边** `Name` 是 PAF `Data\` 下的目录名（脚本会建同名占位目录），**右边** `Target` 是程序运行时期望的系统路径。方向仍与 5.2 一致。
- PAL 启动时会把 `Data\<Name>` 搬到 `Target`，退出时搬回；`Target` 处若已有本机数据，PAL 会自动备份并在退出时恢复，不会误删用户本机的原数据。
- **关键限制**：WinBox 官方**没有** portable 模式。社区请求过 `portable.txt` 或 `-portable` 参数但 MikroTik 未实现；WinBox 4 的 "Move Session Folder" 只能改 sessions 子目录，改不了数据根目录。因此只能靠 launcher 做 APPDATA 重定向——这是 PAF 化的前提，若某程序用系统 API 直接取 APPDATA 且 launcher 重定向失效，则该程序不适合打包成 PAF。
- **首次数据迁移**：/installed 后需把旧 `%APPDATA%\MikroTik\WinBox` 内容复制进 `Data\WinBoxAppData\`，与 5.4 同理。

### 5.6 版本化主程序文件名（LauncherExe）

有些软件的主程序文件名里带版本号，典型是 MobaXterm——官方包里是 `MobaXterm_Personal_26.7.exe`，升级后版本号会变。若把 `MainExe` 写死成带版本号的名字，一升级文件名就变，launcher 的 `ProgramExecutable` 随之失效。

脚本用两个字段解决（当前只有 MobaXterm 用到）：

```json
"MainExe": "MobaXterm.exe",
"MainExePattern": "MobaXterm_Personal_*.exe",
"LauncherExe": "MobaXterm.exe"
```

- `MainExePattern`：通配符，用于从解压目录里定位真正的主 EXE（也用于 `Get-ArchiveRoot` 找包根目录）。
- `LauncherExe`：打包时把主 EXE 重命名成的稳定名字，`launcher.ini` 的 `ProgramExecutable` 指向它。

这样无论上游版本怎么变，PAF 内的主程序入口始终是固定的 `MobaXterm.exe`。

**注意反例 WinBox**：官方 zip 里的主程序就是固定名 `WinBox.exe`（不带版本号），因此它的 `LauncherExe` 为 `null`、`MainExePattern` 直接写 `WinBox.exe`，**不需要**版本化重命名。带版本号的 `WinBox64.v4.5.exe` 只是用户本机旧目录里自己改的名字，不是官方包内容——打包必须以官方 zip 内的实际文件名为准（见第 6 节踩坑表）。

### 5.7 边界情况

- **单个文件**要持久化（不是目录）时用 `DataFiles`，会生成 `[FilesMove]` / `[FilesToPreserve]`。MobaXterm 就是典型案例：`MobaXterm.ini`（设置）和 `MobaXterm backup.zip`（会话）都在应用根目录，脚本会把这两份文件在打包时复制到 `Data\` 作为 FilesMove 的初始源。
- **顶层隐藏标记文件**（如 Termark 的 `.portable`）不要放进 `DataFiles`。脚本会显式复制顶层隐藏文件，把它留在 `App\<AppDir>\`。
- **已提交的具体案例**：
  - Netcatty：`.updaterId` 实际在 `data\` 内，属于运行时数据，`DataFiles` 应为空。
  - Termark：`.portable` 是便携模式标记，必须留在 `App\Termark\`，`DataFiles` 也为空。此前 `.portable` 未被显式复制，导致旧包需重建；最终包已修复并验证 `App\Termark\.portable` 存在。
  - WindTerm：数据在 `App\WindTerm\.wind`（`profiles\default.v10\user.sessions` 等），用 `DataDirectories: [".wind"]`；`profiles.config`、`global\`、`plugins\`、`vendors\` 是程序自带只读资源，留在 `App\`。它还有 `terminal\commands\powershell\winserver2022`、`v7.3` 两个深层命令库目录（数千个 `.command` 文件，完整路径达 244 字符），会让 NSIS `File` 打开失败，需用 `ExcludePaths` 排除。

### 5.8 构建后如何验证

检查三样即可确认关联正确：

- `App\<AppDir>\<d>` 不存在（已被排除）；
- `Data\<d>\` 存在（占位目录已建）；
- `Launcher\<AppId>.ini` 里有正确的 `[DirectoriesMove]` 行。

若配了 `SeedDataFiles`，再确认 `Data\<d>\<预置文件>` 存在（见 5.9）。

### 5.9 必须预置的默认配置文件（SeedDataFiles）

有一类软件的数据目录里**必须事先存在某个配置文件**，它才会进入便携模式，否则首次运行会回退到系统目录，便携性失效。Deskflow 就是典型：官方文档明确写"便携版必须有 `settings/Deskflow.conf`，否则会尝试用系统设置位置"。

矛盾点在于：5.2 的机制会把整个 `settings` 目录用 `robocopy /XD` 排除出 `App\`，只在 `Data\` 建空占位目录。如果不处理，首次运行时 `App\Deskflow\settings\Deskflow.conf` 不存在，Deskflow 就会把设置写到 `%APPDATA%` 之类系统位置。

解决方式是新增可选字段 `SeedDataFiles`——把上游包里自带的默认配置文件，在排除发生前从解压根目录种子复制进 `Data\`：

```json
"DataDirectories": [
  { "Name": "DeskflowSettings", "Target": "settings" }
],
"SeedDataFiles": [
  { "From": "settings\\Deskflow.conf", "To": "DeskflowSettings\\Deskflow.conf" }
]
```

生成的 PAF 结果：
- `App\Deskflow\settings\` 不存在（被排除）；
- `Data\DeskflowSettings\Deskflow.conf` 存在（种子复制自上游包，安装器第 1803 行 `File /r ..\..\Data\*.*` 会把它打进安装器）；
- launcher 的 `[DirectoriesMove] DeskflowSettings=%PAL:AppDir%\Deskflow\settings` 在启动时把 `Data\DeskflowSettings` 搬到 `App\Deskflow\settings`，Deskflow 一启动就看到 conf，走便携路径；退出时搬回 `Data\DeskflowSettings`。

要点：
- **`settings` 是 Launcher 保留键名，绝对不能用作 `DirectoriesMove` 的键**（见 5.10）。所以这里用 `DataDirectories` 的 `{Name, Target}` 形式：`Name`（`DeskflowSettings`）是 PAF `Data\` 下的键，`Target`（`settings`）是运行时应用内目录名。字符串形式的 `DataDirectories` 仍表示两者同名，行为不变。
- `SeedDataFiles` 支持字符串（源与目标同路径）和 `{From, To}`（`From` 相对上游解压根目录，`To` 相对 `Data\`）。这里因为 Data 键改名，`From`/`To` 不同。
- 它和 `DataFiles` 的区别：`DataFiles` 是把应用根目录的单个文件做 FilesMove，且源文件仍在 `App\`；`SeedDataFiles` 是把**已被排除的数据目录内**的文件种子进 `Data\`，源目录不会留在 `App\`。
- 这些字段都是可选的，其余 5 个应用都没配，行为不受影响。
- **个人数据仍不打包**：Deskflow 真实的屏幕配置、配对记录、`settings\tls\` 下的证书/私钥都是首次安装后产生的，随 `DirectoriesMove` 留在 `Data\DeskflowSettings\`，打包时只种子上游的空白默认 conf，不夹带本机数据。

### 5.10 Launcher 保留键名 `settings`（启动即报错）

**现象**：Deskflow 首次打包后启动，弹窗 `DON'T YOU DARE DO THAT! (You can't [DirectoriesMove] settings)`，程序无法启动。

**根因**：PortableApps Launcher 源码 `Other\Source\Segments\DirectoriesMove.nsh` 第 18-20 行有硬编码保护：

```nsis
${If} $0 == $DataDirectory\settings
    MessageBox MB_ICONSTOP "DON'T YOU DARE DO THAT! (You can't [DirectoriesMove] settings)"
${EndIf}
```

因为 `Data\settings\` 被 Launcher 自己占用，用来存 `Data\settings\<AppId>Settings.ini`（`LastDrive`、`LastDirectory`、上次运行环境等，见 `DirectoryMoving.nsh`）。任何软件想把自己的数据目录以 `settings` 作为 `DirectoriesMove` 键，都会撞上这个保护。Deskflow 的原生数据目录恰好就叫 `settings`，直接写 `"DataDirectories": ["settings"]` 就中招。

佐证：报错现场 `App\Deskflow\settings\` 在启动时刻被创建，里面是 `DeskflowPortableSettings.ini`（Launcher 生成的），而不是 Deskflow 的 `Deskflow.conf`——说明 Launcher 先一步占用了 `settings` 目录名。

**处理**：用 `DataDirectories` 的 `{Name, Target}` 形式把 Data 键改名（如 `DeskflowSettings`），`Target` 仍指向应用内的 `settings`。这样 Launcher 的 `Data\settings\<AppId>Settings.ini` 和应用自己的 `Data\DeskflowSettings\` 各占一个目录，互不干扰；运行时 `DeskflowSettings` 被搬到 `App\Deskflow\settings`，Deskflow 照常在应用内 `settings\` 读写。`SeedDataFiles` 也要相应改成 `{From, To}`，把默认 conf 种子到改名后的 `Data\DeskflowSettings\`。

**通用规则**：新增软件时，如果它的数据目录叫 `settings`（或任何与 Launcher 保留名冲突的名字），必须用 `{Name, Target}` 改 Data 键名，不能直接用字符串形式。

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
| NSIS 打不开超长路径的普通文件 | WindTerm 报 `File: failed opening file "...\winserver2022\Microsoft.Windows.ServerManager.Migration\Disable-ServerManagerStandardUserRemoting.command"`（完整路径 244 字符） | 在配置里用 `ExcludePaths` 列出这些深层只读资源目录（如 `terminal\commands\powershell\winserver2022`、`v7.3`），robocopy `/XD` 排除。它们是终端命令自动补全库，不影响 SSH/SFTP 核心功能 |
| 递归删除被环境拦截 | `SAFE_DELETE_FAIL_CLOSED` | 不做递归删除；每次构建用唯一时间戳 staging 目录 |
| PowerShell 5.1 YAML 响应是 byte[] | 正则匹配不到 version | 先按 UTF8 解码为字符串 |
| 图标自动提取不可用 | `Add-Type` / 反射加载 .NET 被拦截，Python 命中 Store alias | 改为一次性用 7-Zip 提取 PE `ICON` 资源 + IrfanView 生成 PNG/ICO，放入 `apps\<name>\icons\`；`build.ps1` 优先使用这些文件 |
| Git Bash 参数 `/O` 被 MSYS 改写 | 变成 `O:/...` | 在 PowerShell 中调用，或测试时设 `MSYS2_ARG_CONV_EXCL='*'` |
| Termark CDN 域名写错 | `f.typeaudit.com` 失败 | 正确为 `f.next-terminal.com`，备用 `ff.next-terminal.com` |
| latest.yml 指向 installer exe | 不是便携 zip | 版本从 yml 读，便携包 URL 按官网模板拼 |
| `Other\*.* -> no files found` 警告 | 早期 staging 的 `Other` 为空 | 非致命；脚本后来显式创建 `Other`，构建成功 |
| WinBox 版本正则误匹配 | 用 `WinBox\s*v?([0-9.]+)` 抓到的是 `.`（页面里标题与版本号之间隔着 HTML 标签） | 让 `VersionRegex` 与 `DownloadUrlRegex` 都锚定同一条下载链接：`winbox/([0-9.]+)/WinBox_Windows\.zip` |
| `Invoke-WebRequest` 进度条刷屏 | 抓 HTML 时大量“正在读取 Web 响应”污染日志 | `Invoke-WebText` 内临时设 `$ProgressPreference='SilentlyContinue'`，用完恢复 |
| PowerShell 5.1 反引号续行转义 | JSON 正则里的 `\"` 需写成 `\\\"` 才能正确落盘 | 写 `DownloadUrlRegex` 时用 `[^\"]`，注意 JSON 与 PowerShell 双层转义 |
| WinBox 主 EXE 找不到 | 配了 `WinBox64.v*.exe`，但官方 zip 里是 `WinBox.exe`（带版本号的 `WinBox64.v4.5.exe` 是用户本地自己改的名） | 以**官方 zip 内实际文件名**为准设 `MainExePattern`；先用 7-Zip `l` 看包内结构 |
| 版本化 EXE 名导致升级后 launcher 失效 | MobaXterm `MobaXterm_Personal_26.4.exe` 升级后文件名变 | 用 `MainExePattern` 通配定位 + `LauncherExe` 重命名为稳定名 |
| 数据写在 APPDATA 而非软件目录 | WinBox 会话在 `%APPDATA%\MikroTik\WinBox`，软件目录无 data | 用 `ExternalDataDirectories` + DirectoriesMove 重定向到 PAF `Data\` |
| MobaXterm 下载 URL 含随机段 | `download.mobatek.net/<随机数字>/...zip` 无法用 `{version}` 模板拼 | `DownloadUrlRegex` 从页面整条抓取 |
| 单文件数据未生成 FilesMove 源 | `DataFiles` 只在 launcher 写了 FilesMove，但 `Data\` 里没有初始文件 | 打包时把 App 里的默认文件复制一份到 `Data\` 作为种子 |
| 数据目录内缺少默认配置 → 软件不进便携模式 | Deskflow 便携版靠 `settings\Deskflow.conf` 判定，但 `DataDirectories` 把 `settings` 排除出 `App\`，`Data\settings` 是空的，首次运行写到系统目录 | 新增 `SeedDataFiles`，把上游包自带的 `settings\Deskflow.conf` 在排除前种子复制进 `Data\`（见 5.9） |
| 启动弹 `You can't [DirectoriesMove] settings` | Deskflow 数据目录叫 `settings`，正好是 Launcher 保留键名（`Data\settings\<AppId>Settings.ini`），`DirectoriesMove.nsh` 有硬编码 MessageBox 拦截 | `DataDirectories` 用 `{Name: "DeskflowSettings", Target: "settings"}` 改 Data 键名、不改运行时目录；`SeedDataFiles` 用 `{From, To}` 跟到新键名（见 5.10） |
| 静默安装验证受环境拦截 | `.paf.exe /S /D=...` 用 `Start-Process`/`Process.Start` 启动均被安全策略拦下、目标目录未创建 | 不强行 GUI 层验证；靠 staging 结构 + 安装器源码 `File /r ..\..\Data\*.*` + 编译日志间接确认，列为待人工确认 |

## 7. 已验证状态

验证日期：2026-12-16。

| 项目 | 结果 |
|---|---|
| Deskflow 构建 | `output\DeskflowPortable_1.27.0.paf.exe`，SHA256 `0f46a767...e419`，12.4 MB；GitHub 版本源 + `SeedDataFiles` + `settings` 保留键名规避（`{Name,Target}` 改 Data 键为 `DeskflowSettings`）已核对：staging 中 `Data\DeskflowSettings\Deskflow.conf` 存在、`App\Deskflow\settings` 被排除、launcher `[DirectoriesMove]` 键为 `DeskflowSettings` |
| Netcatty 构建 | `output\NetcattyPortable_1.2.3.paf.exe`，SHA256 `a509bf47...845d` |
| Termark 构建 | `output\TermarkPortable_1.10.0.paf.exe`，SHA256 `f420f251...a9bda` |
| WinBox 构建 | `output\WinBoxPortable_4.5.paf.exe`，SHA256 `37b402ee...fc302`，15.2 MB；APPDATA 重定向配置已核对（官方 exe 为固定名 `WinBox.exe`，无需版本化归一化） |
| WindTerm 构建 | `output\WindTermPortable_2.7.0.paf.exe`，SHA256 `7b404f14...dc98`，19.4 MB；排除超长命令库后编译通过 |
| MobaXterm 构建 | `output\MobaXtermPortable_26.7.paf.exe`，SHA256 `73b7a33c...625f`，23.8 MB；从本地 26.4 自动升到上游 26.7 |
| 应用图标 | 六个 PAF 均用真实图标；`import_icons.ps1` 生成的 winbox/windterm/mobaxterm/deskflow 图标已生成并确认 |
| PAF 结构 | 7-Zip 能识别为 NSIS 包，含 launcher、appinfo、App\、Other\；各包 launcher 的 DirectoriesMove/FilesMove 已核对 |
| 版本检查 | `check.ps1`：六个应用（1.27.0 / 1.2.3 / 1.10.0 / 4.5 / 2.7.0 / 26.7）均为最新 |
| Git | 提交作者统一为 `ik0r <2631733+ik0r@users.noreply.github.com>` |

尚未验证：

- 实际双击启动应用、观察菜单图标/分类；
- 图形安装向导的点击流程；
- 一次真实“安装新版本并确认 Data 保留”的升级循环；
- WinBox APPDATA 重定向在真实运行时的搬入/搬回（配置已按 PAL 标准写法生成，需实际启动验证）；
- Deskflow 静默安装受环境限制未能执行，Data 落地只通过 staging 结构 + 安装器源码 `File /r ..\..\Data\*.*` + 编译日志间接确认，需实际重新安装后确认 `Data\DeskflowSettings\Deskflow.conf` 存在、不再弹保留名错误框、且首次启动确实走便携模式。首个打包版本曾因 `settings` 保留键名冲突启动报错（见 5.10），已修复为 `DeskflowSettings` 键并重建，待重装验证。

**本次迁移验证到的能力**：MobaXterm 从本地 26.4 自动检测到上游 26.7 并打包出 26.7，证明 `UrlHtml` 版本源 + `DownloadUrlRegex` 的自动更新链路可用；Deskflow 用 GitHub 版本源（tag `v1.27.0` → 版本 `1.27.0`）与 `SeedDataFiles` 处理"数据目录内必须预置默认配置"的场景，并通过 `{Name,Target}` 映射解决 Launcher `settings` 保留键名冲突（见 5.10）。两种新增能力都已在真实启动报错 → 定位源码 → 修复重建的闭环中验证。

## 8. 新增软件检查清单

新增 `apps\<name>\config.json`（可从 `apps\_template\` 整目录复制）后逐项确认：

- [ ] `Id` 全局唯一，通常以 `Portable` 结尾。
- [ ] `AppDirName` 与压缩包内的应用目录一致，或 `ArchiveRoot` 能自动定位到 `MainExe`。
- [ ] 先用 7-Zip `l <archive>` 看包内结构，确认 `MainExe` 的真实文件名；若文件名带版本号，设 `MainExePattern` + `LauncherExe`。
- [ ] `DataDirectories` 只列软件目录内需要持久化的目录；若数据写在 APPDATA，改用 `ExternalDataDirectories`。若数据目录名叫 `settings`（Launcher 保留键），必须用 `{Name, Target}` 改成别的 Data 键名，见 5.10。
- [ ] 根目录的单个配置/会话文件放进 `DataFiles`；顶层隐藏标记文件不要放。
- [ ] 若某软件必须预置数据目录内的配置文件才进入便携模式（如 Deskflow 的 `settings\Deskflow.conf`），用 `SeedDataFiles` 种子进 `Data\`。
- [ ] `VersionSource` 类型与 URL 模板正确，先跑 `check.ps1`。UrlHtml 用 `-DryRun` 确认版本与下载链接都解析对。
- [ ] 先跑 `-DryRun` 看版本和 URL，再正式构建。
- [ ] 图标放进 `apps\<name>\icons\`（可跑 `import_icons.ps1 -Name <name> -Exe <exe>` 自动生成）。
- [ ] 如用 `resources\` 覆盖文件或 `hooks\` 自定义步骤，确认这些文件随目录一起提交。
- [ ] 构建成功后检查 `appinfo.ini`、`Launcher\<AppId>.ini`、`installer.ini`，重点看 `[DirectoriesMove]` 和 `ProgramExecutable`。
- [ ] 安装后更新 `config.json` 的 `InstalledVersion`。

当前已配置：deskflow、netcatty、termark、winbox、windterm、mobaxterm。

## 9. 命名约定

仓库（本地目录与 GitHub 仓库名）统一为 `portable-apps-packager`。命名演进：`portable-updater`（职责过窄）→ `portable-packager` → `portable-apps-packager`。最终采用全小写加连字符：官方品牌写作驼峰 `PortableApps`，去掉驼峰后用连字符 `portable-apps` 补回词边界，可读性好且符合 GitHub 仓库名的 kebab-case 惯例。本仓库的真实职责是“下载 + 组装 + 编译 PAF 安装包”，PortableApps 平台内的更新器仍无法检查第三方 AppId；叫 packager 更能表达长期维护多个第三方应用。每个具体应用由 `apps\<name>\config.json` 描述，因此继续加入新软件时无需再改仓库名或脚本结构。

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

5. 成品存放在（早期 Netcatty/Termark 手工生成时的原始位置，现已迁入各自应用目录）：

   ```text
   apps\netcatty\icons\
   apps\termark\icons\
   ```

6. `build.ps1` 优先复制 `apps\<name>\icons\appicon*`，不存在时才回退到官方模板。

注意：早期 Netcatty/Termark 是手工提取的。后来把这套流程固化成 `scripts\import_icons.ps1`，新软件可直接自动生成：

```powershell
.\scripts\import_icons.ps1 -Name <name> -Exe <path-to-exe>
```

脚本自动完成：7-Zip 提取 `.rsrc\ICON\*`（兼容 `1033` 语言子目录缺失的情况）→ 识别 PNG 帧与单图 ICO(DIB) 帧两种布局 → 选最大正方形帧 → IrfanView 生成 16/32/75/128 PNG → 汇总所有尺寸组装多尺寸 `appicon.ico` → 写入 `apps\<name>\icons\`。已用它为 winbox（9 个尺寸）、windterm、mobaxterm 生成图标。

仍有一个前提：需要 IrfanView Portable 存在于 `S:\PortableApps\PortableApps\IrfanViewPortable\App\IrfanView64\i_view64.exe`。若换机器，改脚本里的路径。

## 11. 目录架构与扩展机制

### 11.1 为什么要拆分

早期所有软件共用 `apps\*.json` 和 `apps\icons\<name>\`：配置与图标物理分离，删一个软件要动两处；更关键的是，配置格式表达不了“某个软件的特殊构建逻辑”，一旦需要只能往 `build.ps1` 里加 `if ($id -eq ...)` 分支，逐渐污染所有软件。

需要澄清：旧 `build.ps1` 本身其实是配置驱动的通用引擎，450 行里没有针对具体软件的分支，当时增删软件只需加/删一个 JSON + 图标目录，并不会改到引擎。真正的问题是**物理内聚**（一个软件的东西不在一起）和**未来扩展点**（没有地方放软件专属脚本/补丁）。

### 11.2 拆分后的结构

```text
apps/
  _template/{config.json, icons/, hooks/, resources/}   模板
  <name>/
    config.json     必需：元数据 + 版本源 + 数据映射
    icons/          可选：真实图标；缺失回退官方模板
    resources/      可选：构建时覆盖进 App 目录的文件
    hooks/          可选：pre-build / pre-package / post-package.ps1
```

原则：**公共逻辑只在 `scripts\`，软件资产只在 `apps\<name>\`。** 增删软件 = 增删一个目录，`scripts\` 与其它软件完全不动。

### 11.3 公共 helper（common.ps1）

把“发现软件、读配置、执行 hook”抽成公共函数，`build.ps1` 与 `check.ps1` 共用：

- `Get-AppDirs [-Name <name>]`：枚举 `apps\*` 下含 `config.json` 的目录（跳过 `_` 开头的模板）；传名字则解析单个。
- `Read-AppConfig -AppDir <dir>`：读取该目录的 `config.json` 为 PSCustomObject。
- `Invoke-AppHook -AppDir -HookName -Context <hashtable>`：若 `hooks\<HookName>.ps1` 存在则执行，传入可变 context；不存在则 no-op。

这样增加一个软件时，两个脚本都无需改动即可自动识别。

### 11.4 hook 契约

hook 是可选 PowerShell 脚本，声明 `param([hashtable]$Context)`。三个时机：

| hook | 执行时机 | 典型用途 |
|---|---|---|
| `pre-build.ps1` | 版本解析后、下载/暂存前 | 改写 `$Context.Version` / `$Context.Url` / `$Context.Fallback` |
| `pre-package.ps1` | app 文件已暂存、metadata 未写 | 打补丁、改 `$Context.Config` |
| `post-package.ps1` | `.paf.exe` 已产出 | 签名、拷贝到别处、通知 |

`$Context` 可用字段：`Name`（目录名）、`Config`、`Version`、`Url`、`Fallback`、`AppDir`、`StageRoot`、`PafDir`、`PafFile`、`Tools`。它是引用类型，hook 改动会传回引擎（例如 `pre-build` 改 Version 会影响最终文件名）。

### 11.5 resources 覆盖机制

`apps\<name>\resources\` 下的文件在 app 文件就位后、metadata 写入前，用 robocopy 原样覆盖进 `App\<AppDirName>\`。适合放：默认配置、补丁 DLL、缺失的附加文件。`.gitkeep`（空目录占位符）会被自动排除，不会进包。这解决了“官方包缺文件/需微调，但不想改引擎”的场景；比 hook 更简单，优先考虑它。

### 11.6 迁移过程与验证

- 用 `git mv` 把 `apps\*.json` → `apps\<name>\config.json`、`apps\icons\<name>\` → `apps\<name>\icons\`，保留重命名历史；为每软件补建空的 `hooks\`、`resources\`（含 `.gitkeep`）。
- 迁移前打了 tag `pre-refactor-apps-layout` 并建备份分支 `backup/pre-refactor-apps-layout`，可随时回退。
- 验证：`check.ps1` 全量识别 5 个应用；临时加 `pre-build`/`post-package` 测试 hook 证明 hook 链路生效后移除；`build.ps1 -App winbox -Force` 完整重建成功，产物含正确图标与 metadata；`-App all -DryRun` 正确枚举 5 个应用。

### 11.7 本次踩坑

| 现象 | 原因 | 处理 |
|---|---|---|
| `找不到与参数名称"and"匹配的参数`（build.ps1 第 461 行） | `if (Test-Path -LiteralPath $x -and (...))` 中 `-and` 被 PowerShell 5.1 当成 `Test-Path` 的命名参数 | 给 `Test-Path` 加括号：`if ((Test-Path -LiteralPath $x) -and (...))` |
| `.gitkeep` 被复制进 PAF 的 `App\` | resources 用 `robocopy /E` 复制时把占位文件也带上 | 统计与复制都排除 `.gitkeep`：`/XF .gitkeep` |
| `-ExecutionPolicy Bypass` 下直接 `& .\scripts\x.ps1` 仍报“禁止运行脚本” | 当前会话执行策略未放开 | 用新进程 `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\x.ps1` |
