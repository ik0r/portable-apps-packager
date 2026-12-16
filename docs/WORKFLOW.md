# 日常使用流程

## 总览

整个方案分两段：

```text
上游版本 -> 下载 -> 解压 -> 组装 PAF -> 编译 .paf.exe -> 安装到 PortableApps
           \__________________ 本仓库自动 __________________/  \_人工或本页无 GUI 方式_/
```

PortableApps 平台自带更新器无法检查第三方软件，所以最后一步仍需安装 `.paf.exe`。但下载、校验、组装和编译已经全部脚本化。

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
```

或者直接：

```bat
build.bat check
build.bat netcatty
build.bat termark
build.bat all
```

## 构建阶段做了什么

1. **确定版本**
   - GitHub：`releases/latest` + `AssetPattern`。
   - UrlYaml：读取 `latest.yml` 中的 `version:`，再按下载模板拼便携包 URL。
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
5. **写入 PAF 元数据**
   - `App\AppInfo\appinfo.ini`：`PackageVersion` 强制 4 段，例如 `1.2.3.0`；`DisplayVersion` 保留用户可见版本。
   - `App\AppInfo\Launcher\<AppId>.ini`：`ProgramExecutable` 是相对 `App\` 的路径。
   - `App\AppInfo\installer.ini`：声明升级时需保留的运行时数据目录。
   - 从模板复制 `appicon*.png/ico` 和 `help.html`。
6. **编译 launcher 和 installer**
   - 直接调用官方工具里的 `makensis.exe`。
   - Installer 配置 `PortableApps.comInstallerConfig.nsh` 必须写成 UTF-16LE with BOM。
   - NSIS 的 `OutFile` 相对路径实际输出到 PAF 目录的父级，脚本随后移动到 `output\`。
7. **输出**
   - 成品：`output\<AppId>_<版本>.paf.exe`
   - 日志和 SHA256 同时打印到控制台。

## 安装 / 升级

### 推荐：双击安装

双击 `output\` 里的 `.paf.exe`，安装目录选：

```text
S:\PortableApps\PortableApps
```

注意不是 `S:\PortableApps`。安装器会在该目录下创建 `<AppId>\` 子目录。

- 首次安装：安装器创建完整 PAF 目录，`Data\` 中的用户数据目录会保留。
- 升级安装：直接覆盖安装即可。安装器默认保留 `Data\`，所以配置、会话、连接信息不会丢。
- 菜单未刷新：重启 PortableApps Platform 或菜单。

### 本次采用：无 GUI 安装/验证

为了在无交互环境中验证安装包，本次没有点击安装向导，而是直接从 `.paf.exe` 提取与安装器相同的载荷：

```powershell
$7z = 'S:\PortableApps\PortableApps\7-ZipPortable\App\7-Zip64\7z.exe'
$dest = 'S:\PortableApps\PortableApps\NetcattyPortable'
& $7z x 'S:\PortableApps\portable-apps-packager\output\NetcattyPortable_1.2.3.paf.exe' "-o$dest" -y -- `
  'App\*' 'Data\*' 'Other\*' 'NetcattyPortable.exe' 'help.html'
```

Termark 同理，只替换文件名、目标目录和 launcher 名称。这样做能验证 PAF 内容和菜单发现机制，但**不等于验证安装向导交互**。日常仍建议双击 `.paf.exe` 安装。

安装后已确认：

- 两个 launcher 存在；
- `appinfo.ini` 的 AppId / 版本 / Start 正确；
- Termark 的 `.portable` 保留；
- 原 `ThirdPartyApps` 的 `data` 已迁移到 `Data\data`。

## 检查更新

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\check.ps1
```

输出表：`App / Installed / Latest / Update / Released`，并写入 `logs\check-latest.json`。

重要：`check.ps1` 读取的是 `apps\<name>.json` 里的 `InstalledVersion`，**不是**已安装目录的 `appinfo.ini`。所以每次成功安装后，要把新版本写回 JSON，否则下次仍会提示旧版本。

## 首次迁移已有绿色软件的数据

打包时刻意没有把 `data\` 塞进 `.paf.exe`，所以首次安装后要把原目录的数据放进新 PAF：

```text
S:\PortableApps\ThirdPartyApps\Netcatty-1.2.3-win-x64\data
  -> S:\PortableApps\PortableApps\NetcattyPortable\Data\data

S:\PortableApps\ThirdPartyApps\Termark-1.10.0-portable-x64\data
  -> S:\PortableApps\PortableApps\TermarkPortable\Data\data
```

建议用 `robocopy`，并排除运行期临时文件：

```powershell
robocopy.exe $srcData $dstData /E /R:0 /W:0 /NFL /NDL /NJH /NJS /NP `
  /XF lockfile DIPS-wal SharedStorage-wal *-journal
```

以后升级只需安装新的 `.paf.exe`，不用再迁移。

## 应用图标

图标不再依赖模板。`build.ps1` 会优先读取：

```text
apps\icons\<配置名>\appicon.ico
apps\icons\<配置名>\appicon_16.png
apps\icons\<配置名>\appicon_32.png
apps\icons\<配置名>\appicon_75.png
apps\icons\<配置名>\appicon_128.png
```

当前：

- `apps\icons\netcatty\`：猫头图标
- `apps\icons\termark\`：白色 `T` 图标

如果只替换了已安装目录里的图标，需要重启 PortableApps Platform 或菜单才能刷新。要通过重建 `.paf.exe` 永久生效，把图标放进上述目录后执行 `build.ps1 -App <name> -Force`。

## 常见问题

| 现象 | 原因 / 处理 |
|---|---|
| PortableApps 更新器看不到这两个软件 | 正常。第三方 AppId 无法注册进官方中央数据库。用 `check.ps1` + `build.ps1` + 手动安装。 |
| `check.ps1` 一直提示旧版本 | JSON 的 `InstalledVersion` 没更新。安装成功后改成新版本。 |
| 编译很慢 | Electron 应用约 100~190 MB，NSIS LZMA 压缩需要几分钟，属正常。 |
| NSIS 报超长路径 / 打不开 `.nativecodeanalysis.xml` | 已排除 `obj\`、`*.tlog`、`*.nativecodeanalysis.xml`、`*.lastbuildstate`。新软件如有类似文件，继续补 `/XF`。 |
| `Copy-Item` 报 `DirectoryNotFoundException` | 运行时缓存目录路径过长或被占用。脚本已改用 `robocopy`。 |
| launcher 启动失败 | 检查 `Launcher\<AppId>.ini` 的 `ProgramExecutable`，路径相对 `App\`，例如 `Netcatty\Netcatty.exe`，不是双反斜杠。 |
| 图标是模板图标 | 当前两个应用已有 `apps\icons\<name>\` 真实图标；新软件请按同样目录放图标后重建。若刚替换已安装目录，重启菜单即可。 |
| 安装器提示缺少 header bitmap / `help.html` | 需从 Installer 工具 `App\default_bits\*.bmp` 和 Template 复制相应文件；脚本已处理。 |
| 想静默安装 | 官方安装器的 `/SILENT=true` 只在 PortableAppsPlatform.exe 正在运行时生效，普通 NSIS `/S` 会被 `.onInit` 的 `SetSilent normal` 覆盖。不要依赖 `/S`。 |
| `staging\` 越来越多 | 环境禁止递归删除，脚本每次使用唯一时间戳目录。确认构建成功后可手动清理旧目录。 |
| 上游同版本文件变化 | `downloads\` 有缓存。删除对应 zip 后重建。 |

更深的实现细节和决策记录见 [实现说明与踩坑记录](IMPLEMENTATION_NOTES.md)。
