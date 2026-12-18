# 楚河：中国象棋学习与对弈

当前发布版本：**Beta v1.1.0**（包版本 `1.1.0-beta`，Git 标签 `v1.1.0-beta`）。本版为后续功能开发的完整回退基线；自动对弈与 JJ 本机联动仍建议在实际使用环境中持续验证。

HTML/CSS/JavaScript 单页应用。棋盘以 SVG 绘制，规则、棋谱校验和 AI 搜索主要在浏览器本地运行。内部棋谱格式为 `xiangqi-study/v1` UTF-8 JSON；格式定义见 [JSON Schema](docs/xiangqi-study-v1.schema.json)，导入样例见 [格式示例](examples/xiangqi-study-v1.example.json)。样例是原创格式演示，不是古谱或历史对局。另支持 XQF/CBL 主线、棋谱文本、DOCX、PDF 和常见图片导入；单文件最大 500 MiB。

## 本地运行

上传项目目录到服务器后，在项目根目录一键部署（脚本会创建项目虚拟环境并监听 `0.0.0.0`）：

```sh
python3 scripts/deploy.py
```

Linux（必须有 systemd）：`sudo python3 scripts/deploy.py`。macOS 使用 launchd，Windows 使用任务计划程序。默认从端口 `8000` 开始；若端口被占用，自动递增检查 `8001`、`8002` 等端口。可通过 `PORT=8080` 指定其他起始端口，仍会在占用时向后顺延。服务端口是 HTTP 上游端口；公网部署请配置带有效 TLS 证书的 HTTPS 域名及 Nginx/Caddy 等反向代理。Pikafish 多线程 WASM 需要浏览器安全上下文，并要求页面响应含 `Cross-Origin-Opener-Policy: same-origin` 与 `Cross-Origin-Embedder-Policy: require-corp`；项目 Python 服务已发送这些头，反向代理须保留或添加它们。公网 IP 直连 HTTP 不能启动 Pikafish；`http://localhost` 仅适用于本机开发。部署后通过 HTTPS 域名访问。停止并禁用自启动：`python3 scripts/stop.py`；Linux 用 `sudo python3 scripts/stop.py`。停止不删除服务配置或项目文件；再次执行部署会重新启用并启动。ES modules、IndexedDB 和 Service Worker 需要 HTTP(S) 页面，直接用 `file://` 打开不受支持。

Linux systemd 服务模板位于 `deploy/xiangqi.service`，部署脚本会按上传目录、运行用户和端口生成服务单元。`scripts/run_server.py` 可用于本机临时运行，但生产部署应使用 `deploy.py`，以确保服务受 systemd/launchd/任务计划管理。

GitHub Actions 每日检查 Pikafish 官方发行版与 NNUE 更新，在 CI runner 上使用 Emscripten 构建并发布版本化引擎文件。项目服务器无需 Docker；网页从公开版本清单自动下载新引擎。手机 App 的整包更新采用版本提示和用户手动下载安装包。

内置棋谱当前共 106 盘：现代大师对局 36 盘、残局 40 盘，以及来自 MIT 许可 XQF 数据集的《橘中秘》《梅花谱》《适情雅趣》古谱各 10 盘。来源和授权见 `data/ATTRIBUTION.md`。

## macOS 桌面版（独立应用）

双击 `macos/dist/楚河-darwin-arm64/楚河.app` 即可打开桌面版。桌面外壳使用 Electron，打包时原样内置同一套 Web 源码、Pikafish、预编译 Swift Bridge、Paddi 模型和冻结识别程序，并携带 Python 运行时、复用 Electron 自带的 Node.js。启动 App 默认进入普通对弈，不自动启动 JJ。棋盘下方「重新开始」后的「启动」按钮调用原有自动识别执方流程；「停止」结束本 App 启动的联动并恢复普通页面，本地网页服务保持运行。macOS 菜单栏「JJ 联动」保留手动执方、只读及停止入口。桌面棋盘按窗口宽高等比例缩放，网页样式不变。若已有终端联动监督器，请先用原停止命令退出，避免重复会话。关闭 App 会停止由 App 启动的进程，不主动停止既有外部服务。原有 Web 版及 `./start_jj.sh` 使用方式保持不变。

每次完全打开 App 时立即静默检查权限，缺少多项权限时合并为一个详细说明弹窗，权限齐全不弹窗；点击「启动」时仍复核屏幕录制权限；AppleScript 输入模式还检查辅助功能与 System Events 自动化权限。仅静默检查权限，不主动请求系统授权；缺失时仅显示楚河自己的详细手动设置说明与打开系统设置按钮，授权未完成则保留普通对弈页面。自动化条目若未出现，macOS 不支持手动新增，须由用户明确发起授权，本版不会在启动时主动触发。屏幕录制授权后可能需要完全退出并重开 App；首次从旧的临时签名迁移到固定的 Apple Development 签名时，macOS 可能要求重新授权；后续同身份覆盖更新仍由系统决定是否保留。只读模式不要求点击相关权限。

本产物为 Apple Silicon（ARM64）、macOS 14 及以上的独立 App，可复制到兼容 Mac 的「应用程序」目录，不需要原项目、Python、Node.js、Swift 或 Xcode。JJ 联动仍需要微信及相应的系统授权。Intel Mac 需另行构建。默认使用 8000 端口保持本机 Electron 已有 IndexedDB 的同源状态；该端口被其他服务占用时明确报错，不静默切换。

独立 App 的导入棋谱和运行日志分别存放于 ~/Library/Application Support/楚河/imported 与 runtime，不再与开发目录实时共享。个人棋谱、配置和运行数据不嵌入 App。跨电脑迁移个人数据可用已有备份功能。Chrome 与 Electron 的 IndexedDB 分离：如需迁移旧网页本地状态，先在 Chrome 使用原有备份导出，再在桌面版使用 JSON 导入；备份包含棋谱、当前棋局、API 地址与模型，**不包含 API 密钥**，需按原设置方式重新输入。未修改原 Chrome 数据。

### 从干净克隆打包

开发机需为 Apple Silicon，已安装 Node.js 24、Xcode 命令行工具（可运行 `swift --version`）和 [uv](https://docs.astral.sh/uv/getting-started/installation/)。首次构建需要访问 npm、GitHub 和 PyPI；Paddi 识别器及 Swift 工具会从仓库源文件构建，不需要旧版 App。

使用自己的 Apple Development 签名身份。可在本机运行 `security find-identity -v -p codesigning` 查询证书指纹，从 Apple 开发者账户或 Xcode 查询 Team ID。下面的值是占位符，不要提交个人配置。也可在本机 `~/.config/chuhe/desktop-signing.json` 配置 `fingerprint`、`teamIdentifier`；缺失、失效或团队不匹配时会停止，不退回临时签名。

```sh
uv python install 3.12.13
ELECTRON_SKIP_BINARY_DOWNLOAD=1 npm ci --prefix macos/desktop
CHESS_CODESIGN_CERT_SHA1='你的证书指纹' CHESS_CODESIGN_TEAM='你的 Team ID' npm --prefix macos/desktop run package
```

如需指定已安装的公开可重定位 Python 3.12.13 发行包，设置 `CHESS_PORTABLE_PYTHON` 为包含 `bin/python3.12` 的目录。默认产物为 `macos/dist/楚河-darwin-arm64/楚河.app`。仓库已包含与 WASM 配套的离线 Pikafish NNUE；不需要提取旧 App 的模型。

Apple Development 签名供本地开发使用，不等同于 Developer ID 或 Apple 公证。Pikafish NNUE 等第三方资源遵守各自的许可证；可打包不等同于取得商用和公开分发授权。

## 手机安装（PWA）

本站支持跨平台 PWA。将网站部署到 HTTPS 域名后，Android Chrome 可使用页面中的“安装应用”按钮；iPhone/iPad 请在 Safari 中点“分享”→“添加到主屏幕”。无需 Apple/Google 开发者账号、应用商店或 Docker。网页外壳、棋盘与本地数据可在首次打开后离线使用；Pikafish 新版本清单及引擎下载需要网络连接。升级网站后，Service Worker 会更新缓存的应用文件。

## 验证

```sh
npm test
```

## 功能现状

- 已实现标准初始局面、主要象棋走法、合法性、自将约束、将军/将死/困毙判断。
- 已实现棋谱检索、分类、JSON 导入、逐着回放、自动播放和本地持久化。
- 已实现本地双人、基础搜索 AI、兼容 Chat Completions API 的建议接口、着法合法性检查及本地降级。
- macOS 支持楚河与微信 JJ 象棋本机自动对弈，自动识别 JJ 执红/执黑、校验棋盘局面、同步双方着法，并在确认后持续运行至将死或规则判和。JJ 联动需要本机授权及独立 Bridge；参阅 [`docs/jj-xiangqi-bridge.md`](docs/jj-xiangqi-bridge.md)。该功能处于 Beta 验证阶段。
- macOS JJ 联动默认直接运行 `./start_jj.sh` 即可启用视觉识别并自动判断执方；也可运行 `./start_jj.sh red` 或 `./start_jj.sh black` 手动指定。正常自动对弈模式下，独立识别 JJ 结算页的“再来一局”，停止旧局着法并仅点击一次，等待新局完整棋盘和执方校验后自动续局。手动暂停、只读和限着测试不自动续局；仍可手动点击 JJ 的“再来一局”并选择 Chess 的红方/黑方，无需重启终端服务。
- “红方 / 黑方 / 暂停”同一行；暂停仅阻止新自动着法并保留棋盘同步，已发送着法确认后可手动接管 JJ；点击“继续”恢复。
- 内置库当前收录 106 盘，着法均通过规则校验：36 盘现代大师对局、40 盘 CCPD 残局，以及《橘中秘》《梅花谱》《适情雅趣》各 10 盘古谱。现代/残局数据源为 [Chinese Chess Practical Dataset（CC BY 4.0）](https://github.com/Yvonne761/Chinese-Chess-Practical-Dataset)，古谱来自固定提交且采用 MIT License 的 [象棋鱼 XQF 数据集](https://github.com/zfdang/chinese-chess-fish-android)。完整来源、版本和归属见 `data/ATTRIBUTION.md`。
- 个人导入棋谱只存本机，不随仓库或独立 App 分发；自托管数据默认位于 `data/imported/`，首次导入会创建该目录。
- 导入适配支持 JSON、XQF 主线、CCBridge CBL 多盘主线（文件夹批量导入）、TXT/MD、常见 PGN/ICCS/FEN 文本、DOCX、PDF 和常见图片；文本/文档/图片识别结果可编辑，所有转换着法均逐手通过本地规则校验。CBL 变着树、旧版 DOC、加密文档和从棋盘图片直接识别局面暂不支持；DOCX/PDF/OCR 解析器按需从 CDN 加载，文件在浏览器本机处理。
- 内置 AI 棋力未经认证；API 模型强度无法与引擎等级等同。API 密钥存于当前浏览器 IndexedDB，浏览器直连服务商存在密钥暴露与 CORS 限制。
- 自托管静态文件可由 HTTPS 静态站点托管；首版无后端进程，因此无需 systemd 服务。

## 停止服务

在 Linux 或 macOS 项目目录执行 `./stop.sh`。脚本会停止并禁用对应的 systemd/launchd 服务，再检查并停止由本项目 `app_server.py` 或 `run_server.py` 直接启动的残留进程。Linux 若通过 systemd 部署，会在需要时调用 `sudo`。Windows 请运行 `python scripts/stop.py`。
