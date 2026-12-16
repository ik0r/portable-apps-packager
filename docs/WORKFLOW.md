# 日常使用流程

## 总览

整个方案分两段：

```text
上游版本 -> 下载 -> 解压 -> 组装 PAF -> 编译 .paf.exe
           \______________ 本仓库自动完成 ______________/
```

本仓库只负责产出 `.paf.exe`：查询版本、下载、校验、解压、组装和编译全部脚本化。安装由用户自行完成，不在本仓库职责范围内。

## 快速开始

在仓库根目录：

```powershell
# 0. 换机器/首次克隆时
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\bootstrap.ps1

# 1. 看有没有新版本
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\check.ps1

# 2. 构建
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\build.ps1 -App netcatty
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\build.ps1 -App termark
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\build.ps1 -App winbox
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\build.ps1 -App windterm
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\build.ps1 -App mobaxterm
```

或者直接：

```bat
build.bat check
build.bat netcatty
build.bat termark
build.bat winbox
build.bat windterm
build.bat mobaxterm
build.bat all
```

## 构建阶段做了什么

1. **确定版本**
   - GitHub：`releases/latest` + `AssetPattern`。
   - UrlYaml：读取 `latest.yml` 中的 `version:`，再按下载模板拼便携包 URL。
   - UrlHtml：抓官网 HTML，用 `VersionRegex` 取版本，用 `DownloadUrlRegex` 或 `DownloadUrlTemplate` 取下载地址（MobaXterm、WinBox）。
   - Manual：不查网络，使用配置中的 `InstalledVersion` / `CurrentDownloadUrl`。
2. **下载并缓存**
   - 下载到 `downloads\`，已存在则直接复用缓存。
   - 打印 SHA256。若上游同版本号换了文件，需手动删除缓存后重建。
3. **解压并识别应用根目录**
   - 用 7-Zip 解压到 `staging\<AppId>_<时间戳>\_extract`。
   - `ArchiveRoot=auto` 时按 `MainExe` 定位真正的程序根目录。
4. **复制程序文件**
   - 使用 `robocopy`，避免 `Copy-Item` 遇到超长路径/缓存锁定文件失败。
   - 排除 `DataDirectories`（如 `data`），排除 `obj\`、`*.tlog`、`*.nativecodeanalysis.xml`、`*.lastbuildstate`。
   - 显式复制顶层隐藏文件，例如 Termark 的 `.portable`。
5. **应用私有资产与 hook**
   - `resources\` 下的文件原样覆盖进 `App\<AppDirName>\`（忽略 `.gitkeep`）。
   - `hooks\pre-build.ps1`：下载前，可改写版本/下载地址。
   - `hooks\pre-package.ps1`：metadata 写入前，可打补丁或改配置。
6. **写入 PAF 元数据**
   - `App\AppInfo\appinfo.ini`：`PackageVersion` 强制 4 段，例如 `1.2.3.0`；`DisplayVersion` 保留用户可见版本。
   - `App\AppInfo\Launcher\<AppId>.ini`：`ProgramExecutable` 是相对 `App\` 的路径。
   - `App\AppInfo\installer.ini`：声明升级时需保留的运行时数据目录。
   - 图标优先取 `apps\<name>\icons\`，缺失时回退模板；`help.html` 从模板复制。
7. **编译 launcher 和 installer**
   - 直接调用官方工具里的 `makensis.exe`。
   - Installer 配置 `PortableApps.comInstallerConfig.nsh` 必须写成 UTF-16LE with BOM。
   - NSIS 的 `OutFile` 相对路径实际输出到 PAF 目录的父级，脚本随后移动到 `output\`。
8. **收尾与输出**
   - `hooks\post-package.ps1`：`.paf.exe` 生成后执行，可用于签名/拷贝/通知。
   - 成品：`output\<AppId>_<版本>.paf.exe`
   - 日志和 SHA256 同时打印到控制台。

## 检查更新

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\check.ps1
```

输出表：`App / Installed / Latest / Update / Released`，并写入 `logs\check-latest.json`。

重要：`check.ps1` 读取的是 `apps\<name>\config.json` 里的 `InstalledVersion`。所以每次构建出新版后，要把新版本写回该应用的 `config.json`，否则下次仍会提示旧版本。

## 应用图标

图标不再依赖模板。`build.ps1` 会优先读取每个软件目录内的图标：

```text
apps\<name>\icons\appicon.ico
apps\<name>\icons\appicon_16.png
apps\<name>\icons\appicon_32.png
apps\<name>\icons\appicon_75.png
apps\<name>\icons\appicon_128.png
```

当前：

- `apps\deskflow\icons\`：Deskflow 官方图标（多尺寸）
- `apps\netcatty\icons\`：猫头图标
- `apps\termark\icons\`：白色 `T` 图标
- `apps\winbox\icons\`：蓝底立方体（MikroTik）
- `apps\windterm\icons\`：红底终端窗口
- `apps\mobaxterm\icons\`：X 立方体

新软件可用脚本自动生成图标（结果写入 `apps\<name>\icons\`）：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\import_icons.ps1 -Name <name> -Exe <原生EXE路径>
```

要替换图标，把图标放进上述目录后执行 `build.ps1 -App <name> -Force` 重建即可。

## 增删软件

每个软件是 `apps\<name>\` 下一个自包含目录（配置 + 图标 + 可选 resources/hooks）。公共逻辑只在 `scripts\`：

- **新增**：复制 `apps\_template\` 为 `apps\<name>\`，填 `config.json`，生成图标，按需加 resources/hooks。`check.ps1` 和 `build.ps1 -App all` 会自动发现它。
- **删除**：直接删掉 `apps\<name>\` 整个目录即可，引擎和其它软件完全不受影响。

这就是本次目录重构的目的：把一个软件的全部资产收拢到一个目录，增删软件变成单个目录操作，不需要改引擎、也不会波及其它软件。详见[实现说明第 11 节](IMPLEMENTATION_NOTES.md#11-目录架构与扩展机制)。

## 常见问题

| 现象 | 原因 / 处理 |
|---|---|
| PortableApps 更新器看不到这些软件 | 正常。第三方 AppId 无法注册进官方中央数据库。用 `check.ps1` + `build.ps1` + 手动安装。 |
| `App\DefaultData\` 是干什么的？ | PortableApps Launcher 约定的初始数据目录：随 `App\` 打包，**只在首次运行**（Launcher 自己的 `Data\settings` 不存在）时按原结构复制到 `Data\`，之后不再复制，避免覆盖用户数据。凡是希望 `Data\` 一开始就存在文件/配置的场景，都把初始内容放这里（目录名镜像 `Data\` 的键，不能用保留名 `settings`），而不是直接放进 `PAF\Data\`（标准安装器不打包 `Data\`）。脚本的 `SeedDataFiles` 只是自动生成这份 DefaultData 的便捷字段，也可用 `resources\` 手工放置。覆盖安装旧目录不会重新复制 DefaultData，需全新安装或卸载清理 `Data\` 后重装。见实现说明 5.9。 |
| 软件首次运行把设置写到系统目录、不进 PAF `Data\` | 该软件要求数据目录内预先存在配置文件才进入便携模式（如 Deskflow 的 `settings\Deskflow.conf`）。按上行把上游自带的默认文件做成 `App\DefaultData\<Data键>\` 的初始数据，见实现说明 5.9。 |
| 装完启动弹"后台服务离线" | 便携版通常不带后台服务；若同时伴随首次运行仍写系统目录，多半是默认配置没种进去、软件回退了系统路径。按上一条用 `SeedDataFiles` 种到 `App\DefaultData\`，并卸载旧版、清掉遗留 `Data\` 后重装（覆盖安装不补种）。见实现说明 5.11。 |
| 启动弹 `You can't [DirectoriesMove] settings` | 数据目录叫 `settings`，撞上 Launcher 保留键名。`DataDirectories` 改用 `{Name: "<别的名字>", Target: "settings"}` 把 PAF `Data\` 键改名，运行时仍映射到应用内 `settings\`，`SeedDataFiles` 用 `{From, To}` 跟随。见实现说明 5.10。 |
| `check.ps1` 一直提示旧版本 | JSON 的 `InstalledVersion` 没更新。安装成功后改成新版本。 |
| 编译很慢 | Electron 应用约 100~190 MB，NSIS LZMA 压缩需要几分钟，属正常。 |
| NSIS 报超长路径 / 打不开 `.nativecodeanalysis.xml` | 已排除 `obj\`、`*.tlog`、`*.nativecodeanalysis.xml`、`*.lastbuildstate`。新软件如有类似文件，继续补 `/XF`。 |
| `Copy-Item` 报 `DirectoryNotFoundException` | 运行时缓存目录路径过长或被占用。脚本已改用 `robocopy`。 |
| launcher 启动失败 | 检查 `Launcher\<AppId>.ini` 的 `ProgramExecutable`，路径相对 `App\`，例如 `Netcatty\Netcatty.exe`，不是双反斜杠。 |
| 图标是模板图标 | 各应用已有 `apps\<name>\icons\` 真实图标；新软件用 `import_icons.ps1` 生成后重建。 |
| 安装器提示缺少 header bitmap / `help.html` | 需从 Installer 工具 `App\default_bits\*.bmp` 和 Template 复制相应文件；脚本已处理。 |
| `staging\` 越来越多 | 环境禁止递归删除，脚本每次使用唯一时间戳目录。确认构建成功后可手动清理旧目录。 |
| 上游同版本文件变化 | `downloads\` 有缓存。删除对应 zip 后重建。 |
| 版本正则抓到奇怪字符（如单独的 `.`） | 官网标题与版本号之间隔着 HTML 标签。把 `VersionRegex` 与 `DownloadUrlRegex` 锚定到同一条下载链接。 |
| 找不到主 EXE | 官方 zip 内的文件名可能与本地旧版不同（如 WinBox 官方是 `WinBox.exe`）。先用 7-Zip `l` 看包内真实文件名，再设 `MainExePattern`。 |
| 解压很慢、7-Zip 长时间运行 | WindTerm 等包含数千个小文件，7-Zip 解压可能要几分钟，非卡死。 |
| 升级后 launcher 启动失败 | 主 EXE 名带版本号（如 MobaXterm 的 `MobaXterm_Personal_26.7.exe`）时，须设 `LauncherExe` 归一化，否则升级后文件名变化导致路径失效。WinBox 官方 exe 是固定名 `WinBox.exe`，不需要此机制。 |

更深的实现细节和决策记录见 [实现说明与踩坑记录](IMPLEMENTATION_NOTES.md)。
