# portable-apps-packager

把绿色版软件自动打包成 **PortableApps.com Format** 的 `.paf.exe`：查询版本、下载校验、解压、组装 PAF、调用官方 `makensis.exe` 编译。安装由用户自行完成；官方更新器只查自己的中央数据库，第三方 AppId 不会被更新，因此升级走本仓库的 `check.ps1` + `build.ps1` + 手动安装。

## 使用范围与免责声明

本仓库及其 Release 中的 `.paf.exe` 构建产物由仓库所有者**仅用于个人自用**（跨设备取用与备份），**不向任何第三方提供下载、再分发或商业使用授权**。仓库当前设为公开（public）只是便于本人访问，不构成对公众的分发许可。

- **上游权利归原作者**：所打包软件的著作权、商标与许可条款均归各自上游作者/发行方所有。本仓库不取得、不转让、也不替代任何上游许可；使用相关软件前请自行阅读并遵守其原始授权。
- **特别提示（Advanced Renamer）**：Advanced Renamer（Hulubulu Software）的 `license.txt` 禁止将其重新打包进其它安装程序对外分发，免费授权仅限个人非频繁使用、商用需另购授权。仓库中的 `AdvancedRenamerPortable_*.paf.exe` 仅为所有者本人从自有 Release 取回自用，不含任何对外再分发授权。
- **按「现状」提供、无担保**：本仓库的脚本与打包产物不附带任何明示或默示担保（包括适销性、特定用途适用性与不侵权保证）；因使用或无法使用所致的任何后果由使用者自行承担。
- **权利方联系**：若你是某上游软件的作者或权利方，认为本仓库的打包产物涉及你的权益，请通过 GitHub 联系仓库所有者，将立即下架对应应用与其 Release。

## 快速开始

首次使用或换机器先跑 bootstrap（自动下载校验官方工具链），日常在仓库根目录执行：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\bootstrap.ps1
.\scripts\check.ps1                              # 检查上游版本
.\scripts\build.ps1 -App Netcatty                # 构建指定应用（-DryRun 预览 / -Force 强制重建 / -Verify 自检）
.\scripts\build.ps1 -App all                     # 构建全部
.\scripts\detect.ps1                             # CI 判定预览（不下载字节）
.\scripts\clean.ps1                              # 预览可清理的 staging 目录（加 -Apply 真正删除）
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\run.ps1  # 回归测试
```

也可用 `build.bat check`、`build.bat <name> [-Force]`、`build.bat all`。完整参数与用法见 [日常使用流程](docs/WORKFLOW.md#快速开始)。

## 目录结构

公共逻辑在 `scripts\`，每个软件的全部资产在 `apps\<name>\`：增删软件 = 增删一个目录。

```text
portable-apps-packager/
  apps/<name>/         config.json + icons/ files/ resources/ hooks/（模板见 apps/_template/）
  scripts/             build / check / detect / publish / finalize / verify / clean / bootstrap 等
  output/              成品 .paf.exe（gitignore）+ 同名 .manifest.json（状态唯一来源，入库）
  docs/                流程、实现说明与 AI 操作规程
  downloads/ src/ staging/ logs/   缓存、工具链、临时目录、日志（均不入库）
```

## 文档导航

| 想做什么 | 看哪份 |
|---|---|
| 日常命令、构建阶段、CI 增量构建、常见问题排障 | [日常使用流程](docs/WORKFLOW.md) |
| 三维配置模型、数据目录关联、图标生成、踩坑速查、新增软件检查清单 | [实现说明与踩坑记录](docs/IMPLEMENTATION_NOTES.md) |
| 给 AI / 开发者：新增与适配一个软件的决策树、红线、验证清单 | [AGENTS.md](AGENTS.md) |
