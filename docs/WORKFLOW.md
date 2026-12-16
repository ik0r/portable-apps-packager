# 日常使用流程

## 首次打包

```powershell
cd S:\PortableApps\portable-updater
powershell -ExecutionPolicy Bypass -File .\scripts\build.ps1 -App netcatty
powershell -ExecutionPolicy Bypass -File .\scripts\build.ps1 -App termark
```

（或直接双击 `build.bat` 后输入命令。）

脚本会：

1. 查询上游最新版本（GitHub API / 官网 latest.yml）。
2. 下载官方便携包到 `downloads\`，并打印 SHA256。
3. 解压到临时目录，剔除 `data\` 用户数据与 C++ 构建中间产物（超长路径会让 NSIS 编译失败）。
4. 组装标准 PAF 目录：`App\<AppId>\`、`App\AppInfo\`、`Data\`、launcher 配置、图标。
5. 调用内置 `makensis.exe` 编译启动器与安装包（全程无 GUI）。
6. 成品放到 `output\<AppId>_<版本>.paf.exe`。

## 安装 / 升级

双击 `output\` 里的 `.paf.exe`，安装目录选你的 PortableApps 根目录（例如 `S:\PortableApps`）。

- 首次安装：安装器会在 `PortableApps\<AppId>\` 建好程序，并同时在 `Data\` 里保留用户数据目录。
- 升级安装：直接覆盖安装即可。安装器默认**保留 `Data\` 目录**，所以你的 SSH 连接、配置、会话记录不会丢。

安装后软件会出现在 PortableApps 菜单中，与其他软件一样启动。

## 检查更新

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\check.ps1
```

输出一张表：`Installed` / `Latest` / `Update`。更新可用时再执行对应 `build.ps1`。

## 为什么要手动安装

PortableApps 平台的“检查更新”只查官方中央数据库（按 AppId 匹配），第三方软件无法注册进去。所以**无法**让平台自动检查并更新这些软件。当前方案把“下载 + 打包”完全自动化，只保留最后一步手动安装（双击 + 选目录），这是在不修改平台的前提下最省事的做法。

## 打包后更新版本记录

打包成功后，把 `apps\<name>.json` 里的 `InstalledVersion` 改成新版本号，这样 `check.ps1` 才能正确判断后续是否有更新。`CurrentDownloadUrl` 可选更新（仅 `-NoUpdateCheck` 时使用）。

## 常见问题

- **编译很慢**：Electron 应用约 100~190 MB，NSIS LZMA 压缩需要几分钟，属正常。
- **路径过长报错**：脚本已排除 `obj\`、`*.tlog`、`*.nativecodeanalysis.xml`。若新增软件仍有此问题，在 `build.ps1` 的 `/XF` 列表里补充即可。
- **图标不对**：把自定义图标放到 `staging\<...>\<AppId>\App\AppInfo\appicon*.png/ico` 后重新打包，或替换 `src\tools\template\AppNamePortable\App\AppInfo\` 下的模板图标。
- **launcher 无法启动**：检查 `App\AppInfo\Launcher\<AppId>.ini` 的 `ProgramExecutable` 是否指向正确的相对路径（相对 `App\` 目录）。
