# AGENTS.md — 本仓库的 AI 操作规程

给 AI / 开发者的执行手册：新增或适配一个软件时按本文件走，细节查 `docs/`。本文件只写决策与红线，不重复机制说明。

## 核心不变量（任何时候都不要破坏）

1. **状态唯一来源是 `output\*.manifest.json`**（随仓库提交）。不要再建 README 汇总表或任何平行的版本/哈希清单。`.paf.exe` 本体 gitignore，只发到 GitHub Release。
2. **每个软件 = `apps\<name>\` 一个目录**，增删软件不动引擎与其它应用。
3. **三维配置模型**：`version`（怎么发现版本）/ `bytes`（字节从哪来）/ `shape`（字节怎么组装），正交且必须与 `apps\_template\config.json` 一致。字段细节以模板为准，机制见 `docs/IMPLEMENTATION_NOTES.md#3-三维配置模型`。
4. **运行时用户数据绝不进 `App\`**：用 `DataDirectories` / `ExternalDataDirectories` / `DataFiles` / `SeedDataFiles` 映射，见 `docs/IMPLEMENTATION_NOTES.md#4-data-目录关联机制`。

## 新增软件决策树

**1. `version.probe`（版本怎么发现）**
- 上游有 GitHub Release 且资源名规律 → `github`（`Owner`/`Repo`/`AssetPattern`；monorepo 用 `TagPrefix` 区分组件）
- 有 `latest.yml` 之类的版本清单 → `urlYaml`
- 官网下载页有纯文本版本号（NirSoft / keir.net / 官网直链） → `urlHtml`（`VersionRegex` + `DownloadUrlRegex` 或 `DownloadUrlTemplate`）
- 上游停更 / 版本冻结 → `fixed`（读 `version.installed`，不联网）

**2. `bytes.source`（字节从哪来）**
- 联网下载、URL 含版本 → `download`（落 git 忽略的 `downloads\`）
- 官网页面有版本号、需按版本缓存复用 → `archiveCache` + `bytes.path` 带 `{version}`（`files\` 跟踪或 `downloads\` 忽略，由路径派生）
- 停更小 zip（< 几 MB）原样存库校验 → `localArchive` + `bytes.sha256` pin
- 停更且已解压 → `localDir`

**3. `shape.type`（必须与 `bytes.source` 匹配）**
- `localDir` 配 `directory`；`localArchive`/`archiveCache`/`download` 配 `archive` 或 `singleFile`
- EXE 名带版本 → `shape.mainExePattern` + `shape.launcherExe` 归一化；解压根不对 → `shape.archiveRoot`
- 上游只给单个便携 EXE → `singleFile`

**4. 数据映射**：先实测软件运行时写哪（在临时目录启动一次看新增文件），再选字段；`settings` 是 Launcher 保留键，必须用 `{Name, Target}` 改键。

**5. 其它**：`Category` 用官方合法值之一（见 `docs/IMPLEMENTATION_NOTES.md#6-新增软件检查清单`）；`BundledFiles` 下官网附加文件；`RunAsAdmin` 处理驱动/服务/HKLM；图标用 `scripts/import_icons.ps1 -Name <name> -Exe <exe>`。

## 红线（踩过的坑，别重犯）

- **paths-filter 的 filter key 必须精确等于 `apps/<目录名>/**` 的小写目录名**，且要在 `.github/workflows/build.yml` 的 `detect` job 里登记 `apps/<dir>/**` 到对应 key；漏登记或拼错 = CI 直接 skip 该应用。**提交前用 `.\scripts\detect.ps1 -Event push -Changed '["<dirname>"]'` 验证 count=1**。
- **空 `hooks\`/`resources\` 目录要放 `.gitkeep`**，否则 CI 上目录不存在导致 manifest 哈希漂移。
- **改 `scripts/**`、workflow 或 `apps/_template/**` 会触发全量重建全部应用**。纯文档/配置改动提交带 `[skip ci]`，需要构建时手动 `gh workflow run "build.yml" --ref main -f apps=<name>`。
- **版本/URL 解析必用 `-DryRun` 或 `check.ps1` 先验证**；`urlHtml` 的相对 href 由 `Resolve-VersionSource` 补全 host（已修 `[System.UriPartial]::Authority`），正则要锚定同一条链接，别抓到孤立的点。
- **内置依赖（如 FFmpeg）放 `hooks/pre-package.ps1`**，按真实源码的查找路径摆放（如 VDF 要 `bin\` 下 ffmpeg.exe + ffprobe.exe + 7 DLL；Krokiet 放 exe 同目录），固定官方 URL + SHA256。
- **S: 映射盘上 `Remove-Item` 可能被安全策略拦截**：hook 清理临时文件优先用 `Move-Item` 移出 `App\`；verify 失败产物隔离到 `output\_failed\` 时按 `docs/WORKFLOW.md` 处理。
- **CI 产物哈希与本地构建可能不同**（runner 的 `core.autocrlf`、空目录），一律以 CI Release 的 manifest + finalize 写回为准，不要手工改哈希。
- **授权条款**：`license.txt` 禁止 repackage 分发的软件（如 Advanced Renamer），`License.CommercialUse=false`，仅本人自用，不对外分发；README 免责声明已覆盖此立场。

## 验证清单（提交前逐项过）

```powershell
.\scripts\check.ps1 -App <name>                                   # 版本探测正常
.\scripts\detect.ps1 -Event push -Changed '["<dirname>"]'         # paths-filter count=1
.\scripts\build.ps1 -App <name> -Force -Verify                    # 构建 + 21 项结构自检
.\scripts\finalize.ps1 -Plan '[]' -DryRun                          # 回写预览不报错
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\run.ps1  # Pester 全绿
```

再确认：`output\<Id>_<版本>.paf.exe.manifest.json` 已生成、图标四尺寸齐全、`apps\<name>\config.json` 的 `version.installed` 与构建版本一致。

## 提交与发布

1. `git add apps/<name> output/<manifest> .github/workflows/build.yml`（**.workbuddy/ 不入库**）。
2. 提交带 `[skip ci]`（避免推一次就全量重建），`git push origin main`。
3. 触发单应用构建：`gh workflow run "build.yml" --ref main -f apps=<name>`，用 `gh run watch <id> --exit-status` 等三 job 全绿。
4. 核对 Release `<AppId>-<版本>` 已发布，`git pull --ff-only` 同步 finalize 写回的 config 与 manifest；`publish.ps1` 会自动在每条 Release notes 附自用免责声明。

## 文档索引

- [README.md](README.md)：入口、免责声明、快速开始、目录导航
- [docs/WORKFLOW.md](docs/WORKFLOW.md)：构建阶段、检查更新、CI 三段式、常见问题表
- [docs/IMPLEMENTATION_NOTES.md](docs/IMPLEMENTATION_NOTES.md)：PAF 契约、三维模型、数据目录、图标、踩坑速查、新增软件检查清单、各应用适配记录
