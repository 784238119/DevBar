# DevBar

DevBar 是一个 macOS 菜单栏开发服务管理器。它把多个本地项目及其前台服务集中到一个界面中，适合在 vibe coding 开始前一键启动 Web、API、数据库代理等开发进程，并持续查看状态和日志。

> 当前版本为早期本地发布版：最低支持 macOS 15，产物使用 ad-hoc 签名，未经过 Apple Developer ID 签名和公证。

## 界面预览

> 以下图片用于展示 DevBar 的主要使用方式，具体文案和控件细节以当前版本为准。

### 集中配置工作区与服务

![DevBar 工作区与服务配置界面](docs/superpowers/specs/assets/devbar-settings-warm-prism-v2.png)

在主窗口中统一维护工作区、服务启动命令、健康检查和环境变量，并决定哪些服务参与“启动全部”。

### 从菜单栏快速控制服务

<p align="center">
  <img src="docs/superpowers/specs/assets/devbar-menubar-warm-prism.png" alt="DevBar 菜单栏服务控制界面" width="520">
</p>

无需反复切换终端，即可从菜单栏查看服务状态、启动或停止单个服务，并快速进入主窗口。

## 适合解决什么问题

- 每次开始编码前，需要在多个终端中重复进入目录并执行启动命令。
- 同一工作区包含多个服务，希望一键启动或停止，同时保留单个服务控制能力。
- AI 编码工具需要依赖本地服务，但服务是否启动、是否健康、日志在哪里不够直观。
- 不希望 DevBar 自动把服务设为开机启动；启动动作仍由使用者控制。

DevBar 只管理你明确配置的命令。它不会猜测或自动修复失败的服务；Worktree 依赖准备也只会在你配置了准备命令后执行。

## 直接安装

安装包仅支持搭载 Apple 芯片（Apple Silicon）的 Mac，要求 macOS 15 或更高版本。

1. 从 [GitHub Releases](https://github.com/784238119/DevBar/releases/latest) 的 **Assets** 下载 `DevBar-*-macos-arm64.dmg`，打开后将 `DevBar.app` 拖入“应用程序”。
2. 首次打开若被 macOS 拦截，在“系统设置 → 隐私与安全性”中确认打开。
3. 添加工作区，填写项目根目录。
4. 为工作区添加服务，例如：

   - 名称：`Web`
   - 工作目录：`.`
   - 命令：`npm run dev`
   - 健康检查：`http://127.0.0.1:3000`

5. 回到菜单栏，点击“启动全部”开始 vibe coding。

命令通过非交互 zsh 在前台运行。若命令依赖只在交互式 shell 中初始化的工具，请先确认该工具可从当前 zsh 环境解析，或在服务环境变量中显式补充 `PATH`。

### 并行运行 Git Worktree

打开设置中的「Worktree」页，左侧显示 Git 发现的目录，右侧显示该目录的服务、端口和状态。页面和菜单栏打开期间会自动刷新列表。点击「启动全部」，或从服务行的菜单启动单个服务。菜单栏也可以直接启停各目录，切换查看目录时已有实例继续运行。

Worktree 不需要先建立规则。未覆盖的服务会直接继承主工作区的启动命令、相对工作目录、环境变量、监听端口和健康检查。配置优先级为「目录覆盖 → 项目规则 → 主服务设置」。在「项目规则」里可以统一设置端口、工作目录、健康检查和准备命令。选用自动分配前，先确认服务确实读取指定的端口环境变量；变量名默认是 `PORT`，也可以在服务设置中修改。例如，Web 通过 `PORT` 读取端口，首选端口为 `3000`，本地健康检查地址为 `http://127.0.0.1:3000`。如果 `3000` 被占用，DevBar 会选出可用端口，并同步更新传给服务的变量和本地健康检查。前端 API 地址仍按项目需要配置。

在 Worktree 的项目规则或目录覆盖中，可以为服务配置「准备命令」。非主目录 Worktree 首次启动该服务时，DevBar 会先在该服务的工作目录执行准备命令，输出写入服务日志；成功后记住该 Worktree、工作目录和命令，后续启动与重启不再重复执行。准备失败会阻止服务启动并保留日志；修改锁文件或手工删除依赖后，可以在 Worktree 页对该服务选择「重新准备」。准备命令只允许在 Worktree 目录内的工作目录执行；同一目录的准备会串行进行，多个服务共用相同目录和命令时只执行一次。DevBar 不识别具体包管理器，只执行你填写的命令。

服务可以配置同名「互斥组」。同一工作区内，同一组的新实例启动前会停止已有实例；如果旧实例停止失败或超时，本次启动会取消。同一批「启动全部」中如果包含两个同组成员，DevBar 会直接拒绝，避免产生启动顺序歧义。不同工作区的同名组互不影响。

服务右键菜单和 Worktree 设置页都提供「指定端口启动…」。端口只对本次启动生效，会写入该服务配置的端口环境变量，并同步替换本地 HTTP/TCP 健康检查端口；不会保存到 `config.json`。远端健康检查地址不会被改写。

Git 移除 Worktree 后，DevBar 会在启动时和每 5 秒的检查中停止该目录的实例，删除对应目录覆盖，并把该实例的日志目录移入废纸篓。清理只会在 Git 能返回可信的 Worktree 列表时执行；Git 查询失败、默认目录异常或目录只是临时不可用时不会误删配置。项目源码和未登记的目录不会被删除。

使用 MCP 时，把当前任务在 DevBar 所在 Mac 上的绝对路径作为 `cwd` 传给服务查询、日志或启停工具，仓库内的子目录也可以识别。也可以用 `list_worktrees` 返回的 `worktree_path` 显式指定目录。两项均省略时使用工作区的默认目录。启动或重启 Worktree 服务时，如果配置了尚未完成的准备命令，会先执行准备命令；期间状态仍返回 `starting`，准备失败后服务进入 `failed`。

## 本地开发启动

前置条件：

- macOS 15 或更高版本
- Xcode（包含 macOS SDK）
- [XcodeGen](https://github.com/yonaskolb/XcodeGen)，仅在修改 `project.yml` 后重新生成工程时需要

```bash
brew bundle
xcodegen generate
open DevBar.xcodeproj
```

在 Xcode 中选择 `DevBar` Scheme，运行到 `My Mac`。

也可以用命令行构建：

```bash
xcodebuild \
  -project DevBar.xcodeproj \
  -scheme DevBar \
  -configuration Debug \
  -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath .build/DerivedData \
  build
```

## Vibe coding 启动清单

在把 DevBar 交给 Codex、Claude Code 或其他 AI 编码工具前，建议按下面顺序配置：

1. 每个仓库建立一个工作区，根目录指向仓库根路径。
2. 每个长期运行的前台进程建立一个服务；不要把一次性迁移、删除或发布命令放入“启动全部”。
3. 优先配置 HTTP/TCP 健康检查，避免“进程存在”被误认为“服务可用”。
4. 密钥通过项目自身的安全配置或服务环境变量提供，不要写入启动命令。
5. 先在 DevBar 中手动启动一次并检查日志，再让 AI 工具依赖这些服务执行浏览器或接口验证。

推荐让 AI 工具先读取本 README，再读取 `project.yml` 和相关模块源码。修改服务调度、退出逻辑或日志目录时，应同时运行对应测试，不要只验证界面。

## 配置与日志

- 主配置：`~/Library/Application Support/DevBar/config.json`
- 配置备份：`~/Library/Application Support/DevBar/config.json.bak`
- 默认日志目录：由偏好设置中的“日志目录”决定
- 服务日志按 `工作区 UUID/服务 UUID/YYYY/MM/DD/` 分目录保存；默认保留 7 天，并在日志活动时定期清理过期日期目录

配置文件当前 schema 版本为 `1`。不要手工写入更高版本；应用会拒绝无法理解的未来 schema，避免静默破坏配置。

停止服务时，DevBar 按 `SIGINT → SIGTERM → SIGKILL` 的顺序回收进程组。退出应用时若仍有服务运行，会要求确认，不应通过强制退出替代正常停止。

## 供 Agent 调用的 MCP

在“偏好设置 → MCP 服务”中设置本机端口（默认 `43171`），点击“启动 MCP”。DevBar 会记住上次启停状态：上次运行时，下次打开会自动启动；上次停止或首次使用时保持停止。关闭 DevBar 或点击“停止 MCP”后，外部连接不可用。HTTP 端点仅监听 `127.0.0.1`，要求随机生成的 Bearer 令牌；令牌写入 Codex `config.toml`，不写入 DevBar `config.json`。设置页提供一份通用 stdio JSON 配置，其他 MCP 客户端可按各自格式转换。stdio helper 位于 `DevBar.app/Contents/Helpers/DevBarMCPProxy`，它会连接正在运行的 DevBar MCP 服务。

提供的工具包括：`get_app_info`、`get_current_time`、`list_workspaces`、`list_services`、`get_service_status`、`get_service_logs`、`start_service`、`stop_service`、`restart_service`。单服务操作使用工作区和服务 UUID；日志最多返回最近 200 条记录且限制输出大小。`start_service` 可额外传入 `port`（`1...65535`），用于本次启动的端口覆盖，规则与界面「指定端口启动…」一致且不会持久化。MCP 不提供配置修改、批量启停、日志删除或任意命令执行。重启会等待旧进程按现有停止策略退出，再按最新保存的配置启动。

复制的配置包含访问令牌，应只保存在可信的本机客户端配置中。重新生成令牌会立即使旧令牌失效，已配置的 Agent 需要更新。服务日志是应用自己的 stdout/stderr，可能包含应用打印的敏感信息。

## 版本更新

偏好设置中可以启用“自动检查更新”，也可以通过应用菜单或设置页立即检查。更新清单由公开仓库根目录的 `appcast.xml` 提供，安装包从 GitHub Releases 下载，并使用 Sparkle Ed25519 签名校验。

v0.1.0 尚未集成更新器，因此必须手动安装一次 v0.2.0 或更高版本；之后才能通过应用检查新版本。当前发布包仍是 ad-hoc 签名、未经 Apple 公证，默认只自动检查并提示，不启用后台静默安装。

## 测试

完整测试：

```bash
xcodebuild \
  -project DevBar.xcodeproj \
  -scheme DevBar \
  -configuration Debug \
  -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath .build/DerivedData \
  test
```

UI 测试依赖 macOS Accessibility/XCTest UI 会话，必须在已登录的图形桌面运行。只看到编译成功不能代表菜单栏和窗口流程已经通过。

## 打包

```bash
./Scripts/package-release.sh
```

脚本会执行 Release 构建、校验 app 与内嵌 `DevBarRunner`、验证 ad-hoc 签名，并在 `dist/` 生成：

- 面向普通用户安装的 DMG，其中包含 `DevBar.app` 和“Applications”快捷方式；
- 便于自动化分发的 ZIP；
- 两种产物各自的 SHA-256 文件。
- 使用本机钥匙串中的 `DevBar` Sparkle 私钥签名 DMG，并更新仓库根目录的 `appcast.xml`。

发布时应先提交代码与新生成的 `appcast.xml`，将对应 tag 推到 GitHub 后创建 Release 并上传 DMG；确认下载地址可访问后，最后再推送包含新 appcast 的主分支。这样客户端不会在安装包尚未就绪时看到更新。不要提交或导出 Sparkle 私钥。

正式对外分发前仍需：

1. 设置唯一且稳定的 Bundle ID 和版本号。
2. 使用 Developer ID Application 证书签名。
3. 提交 Apple Notary Service 并 staple 公证票据。
4. 在一台未安装开发证书的干净 Mac 上验证安装、首次启动、服务停止和升级。
