# JJ Bridge

本机 WebSocket 服务，将经过校验的 JJ 棋盘快照发布给 Chess 页面。正式路线使用 ScreenCaptureKit + PaddiChess 在内存中识别 90 格，通过 JXA/System Events 校验微信窗口，再由 CoreGraphics 发送鼠标事件。默认不使用 Computer Use、不启动其 daemon；显式设置 `JJ_INPUT_DRIVER=computer-use` 才选择备用驱动。JXA 会激活微信并移动系统鼠标，不承诺后台/光标隔离。

## 构建与测试

```sh
swift test --package-path macos/JJBridge
npm run test:jj-bridge-integration
npm run test:server
```

如需**仅验收真实视觉流、不连接 AI、不发送鼠标指令**，可运行：

```sh
swift build --package-path macos/JJBridge --configuration release --product jj-visual-probe
macos/JJBridge/.build/release/jj-visual-probe

# Optional read-only mapping/diagnostic run (no WebSocket, engine or mouse input).
# It independently reclassifies all 90 squares every 15 captured frames (~1 second).
JJ_VISUAL_DEBUG=1 macos/JJBridge/.build/release/jj-visual-probe --duration-seconds 30

# Optional known-position recovery. Pass exactly 90 cells in rank-major order;
# use '.' for an empty square and the bridge's r/h/e/a/k/c/p piece codes.
# The seed is only a calibration reference: Paddi must still recognize all 90
# squares and may accept at most one legal move by the seeded side to move.
JJ_VISUAL_DEBUG=1 macos/JJBridge/.build/release/jj-visual-probe \
  --duration-seconds 30 --initial-board '<90-cells>' --initial-side black

# Synthetic snapshot input for isolated local protocol testing only.
macos/JJBridge/.build/release/jj-bridge --port 8765 --jj-side red --snapshot-input --read-only
```

外部棋盘状态只采用视觉识别；本机 WebSocket 与 stdin 测试接口仍保留。不再提供 JJ 网络采集、代理、运行时探测或证书相关启动入口。

该探针仅运行约 12 秒的 ScreenCaptureKit + Paddi 识别，输出帧数、确认快照及独立复核结果。ONNX 全盘复核可能接近或超过 500ms，所以落子前会在推理**结束后**再次检查原始帧龄；超过 500ms 直接拒绝点击，绝不使用过期画面授权输入。

## 启动

普通源码启动先校验 Release 产物指纹（Swift 源码、资源、Package.swift、工具链和两份可执行文件及资源包）；一致则复用，变化或缺失时交给 SwiftPM 正常构建，失败不继续启动。首次构建和源码变更后的构建耗时不计入热启动目标。

在项目根目录可以使用一键启动脚本（macOS）：

```sh
./start_jj.sh        # 默认根据 JJ 棋盘方向自动识别你的执方
./start_jj.sh red    # 你在 JJ 执红
./start_jj.sh black  # 你在 JJ 执黑
./start_jj.sh stop   # 停止后台 JJ Bridge
```

不带参数运行 ./start_jj.sh 会先运行只读 Paddi 探针，以标准开局（或最近一次已验证中局盘面）为 seed，重新识别当前 90 格。只有 0 或恰好 1 手合法变化、独立当前帧复核和周期诊断都通过，才报告当前 board、sideToMove 与 JJ 用户执方；随后把该当前中局和待行方原样交给 Bridge。这样 JJ 黑方打开 Chess 时，即使红方已经先走，Chess 也会采用该中局并由黑方 AI 继续，不会再当成红方初始开局。停机期间若超过一步、状态不明或识别不一致，拒绝启动，不猜棋。若旧中局 seed 与当前画面不匹配，启动器只再尝试一次标准开局 seed；仍只接受标准开局后 0/1 手，避免把上一局缓存误用到新一局。执方仍根据 JJ 玩家所在屏幕底边推断（红方在下为用户红，红方在上为用户黑），可用 red/black 手动覆盖。用户执红时 Chess 用户黑、AI 红先走；用户执黑时 Chess 用户红、AI 黑先走。脚本会检查/启动 Chess 本机网页服务、编译 Release 版 JJ Bridge、启动 ScreenCaptureKit 视觉读取与本机 WebSocket，并等待服务进程、配对接口和稳定棋盘都就绪后才打开 Chess 页面。单个启动锁拒绝重复启动；Bridge 崩溃时监督器会在同一端口重启服务并重新发布配对信息。最近一次完整 Paddi 识别并通过会话校验的盘面写入 .runtime/jj-bridge-last-snapshot.json（权限 0600），崩溃重启时只用作视觉 seed，当前画面必须重新经 Paddi 全盘确认；超过一步的停机期间变化不自动推断。主启动器忽略终端关闭时的 HUP，Ctrl-C 或 ./start_jj.sh stop 可停止服务。默认输入驱动为 JXA/CoreGraphics；Computer Use 需显式设置 JJ_INPUT_DRIVER=computer-use。

Bridge 默认从端口 8765 开始，使用 lsof 检查所有网络接口；若端口被其他应用占用，会在 8765–8785 范围自动选择首个空闲端口，不会关闭其他应用。显式设置 JJ_BRIDGE_PORT 时，若端口已占用则明确报错并要求更换。启动器只有在本次 Bridge PID 确认已监听 WebSocket、配对接口返回端口吻合且 Paddi 稳定棋盘就绪后，才会打开 Chess 页面。

PaddiChess 的专用 ONNX 棋子识别已接入 JJ Bridge，需显式设置 `JJ_ENABLE_PADDI_VISUAL=1` 才启动视觉联动。默认真实落子预算仍为 1 着。JXA 是默认输入：`osascript -l JavaScript` 先以 System Events 校验 WeChat PID、`JJ象棋` 窗口和边界，再由 CoreGraphics 发送 mouseMoved/down/up；该方式会激活微信并移动系统鼠标。WebSocket 每 10 秒 ping、30 秒无 pong 触发恢复；浏览器断线后 250ms 起步、最多 3 秒退避重连，并重新全量同步。localStorage 保存轮换重连令牌，Web Locks 避免多个 Chess 标签页争用连接。快速应手时，Paddi 只在证明“预期 AI 着法 + 恰好一手合法对手回复”后按序发布中间/最终两份快照；不支持猜测两步以上变化。真实长局及黑方执方 UI 复验仍未完成，暂不建议设置 `JJ_MAX_CONFIRMED_MOVES=0`。`JJ_READ_ONLY=1` 时不发送点击。

显式指定 JJ 中用户执哪一方：

```sh
swift build --package-path macos/JJBridge
macos/JJBridge/.build/debug/jj-bridge --port 8765 --jj-side red --visual
```

服务只监听 `127.0.0.1`。视觉模式会在项目 `.runtime/jj-bridge-pairing.json` 写入权限为 `0600` 的短期配对信息，Chess 页面通过同源 `/api/jj-bridge-pairing` 在内存中自动发现；不需要用户输入令牌或点击配对。一次性配对是本机 WebSocket 的访问认证，不能在不增加同等 Origin/会话认证的情况下直接删除，否则其他本机网页也可能向 JJ Bridge 发送鼠标指令。首次配对后文件立即删除；5 分钟未使用则过期。终端仍会打印令牌，仅作为静态托管或故障排查时的后备方式。

### 视觉读取

先在微信中打开 JJ 象棋并停在完整、无弹窗的标准开局棋盘，然后启动：

```sh
JJ_ENABLE_PADDI_VISUAL=1 ./start_jj.sh red
```

- 首次使用需授予启动进程 macOS“屏幕录制”权限；未授予时服务不会启动视觉读取。
- 服务通过窗口标题 `JJ象棋` 实时查找窗口，只捕获该窗口内容，不保存截图帧，也不上传画面。
- 默认目标为 60 FPS，可用 `--visual-fps 15-60` 调整。窗口移动或缩放后会在 500 ms 内重新绑定并继续读取。
- 首版要求从标准开局建立标定；棋子身份由 PaddiChess 的 `xiangqi-nano-v3.onnx` 对 90 个交叉点逐格分类，并输出每格置信度。低于 0.80、未知类别或完整棋盘校验失败时拒绝发布。
- 模型由独立常驻 Worker 运行，默认使用 ONNX Runtime CPU Provider；发布盘面前要求连续 3 次完整 90 格识别一致（最多 7 次尝试），并通过当前盘面与合法变化交叉校验。
- 对局状态一般严格一步一识别。唯一允许的快速应手例外是存在待确认 AI 命令时，最终 90 格盘面必须可由该命令的精确 `expectedAfterHash` 中间盘面再加一手规则合法的对手回复唯一重放；服务端将两份快照依次发布，其他多步/歧义变化继续拒绝。
- 每次自动点击前，先对最新 ScreenCaptureKit 帧执行一次独立的 Paddi 全盘识别，并与命令的 `beforeHash` 比对；帧超过 500ms、盘面变化或模型识别不一致时禁止点击。默认 JXA 会先验证微信 PID、`JJ象棋` 唯一窗口、窗口位置/尺寸与点击坐标范围，再使用 CoreGraphics 发送真实系统鼠标事件。点击后再等待模型确认 `expectedAfterHash`，超时不重放点击。
- 窗口移动或缩放后，保留当前 90 格棋局，按新窗口边界重新查找九列、十行并核对已有占子格；标定成功后才继续。
- 非标准开局、多格异常变化、悔棋后的无法唯一还原状态或识别失败都会保持旧快照并提示；不会把猜测棋盘发布给 Chess。
- 图像处理直接读取 ScreenCaptureKit 的 BGRA 像素缓冲；Worker 按 PaddiChess 模型预处理规范生成张量，不上传截图。当前版本尚未移植 PaddiChess 的低置信度局部 OCR 补识，遇到低置信度格会直接暂停。

首次构建会执行 `scripts/build-paddi-recognizer.sh`，使用 Python 3.12、ONNX Runtime 1.24.4 和 PyInstaller 生成 macOS 原生识别 Worker。模型 SHA-256 在 Worker 启动时校验。模型来源及许可见 `Sources/JJBridgeCore/Resources/PaddiRecognition/THIRD_PARTY_NOTICES.md`。

当前没有视觉源时仍可使用 stdin：

## 快照输入

服务从标准输入读取单行 JSON，每行一帧：

```json
{"type":"snapshot","gameID":"game-1","board":["... 90 个格子 ..."],"sideToMove":"red","phase":"playing","observedAt":1763500000000}
```

| 字段 | 必需 | 约束 |
| --- | --- | --- |
| `type` | 是 | 固定为 `snapshot` |
| `gameID` | 是 | 非空字符串 |
| `board` | 是 | 90 个元素；空格为 `null`，棋子编码为 `rheakcpRHEAKCP` |
| `sideToMove` | 是 | `red` 或 `black` |
| `phase` | 是 | `waiting`、`playing`、`finished` 或 `unknown` |
| `observedAt` | 是 | 本机单调时间戳，单位毫秒；早于当前快照时拒绝 |
| `boardHash` | 否 | 提供时会与服务端计算结果核对，不匹配则拒绝 |

棋盘按 `rank * 9 + file` 排列，`rank=0` 是黑方底线，`rank=9` 是红方底线。服务端不接受任意 `boardHash`，始终重新计算。

首次完成配对后发送完整 `session.start` 和 `jj.snapshot(full=true)`。Chess 发送正确 `sync.ack` 后，新快照以 `full=false` 发布。断线重连必须先重新发送最新完整快照；旧令牌和重复序号不能恢复会话。服务端每 10 秒 ping、30 秒未收到 pong 判定失活；浏览器自动重试，并以单标签页锁避免轮换令牌竞争。

无效输入只写入错误日志，不覆盖最后有效快照。标准输入结束后服务继续运行并保留最后有效快照，但不再接受新棋盘更新。

Chess 发送通过校验的 AI 着法时，服务端向标准输出写入一行机器可读命令，并在视觉模式下自动消费同一命令：

```text
JJ_BRIDGE_COMMAND {"type":"jj.move","requestId":"...","gameID":"...","mover":"red","from":"e7","to":"b7","beforeHash":"...","expectedAfterHash":"..."}
```

命令输出只表示 Chess 已请求一次落子，不表示 JJ 已接受。视觉模式由 `JJMoveCommandRunner` 动态计算当前窗口内的棋子交点、执行起点和终点点击，并等待新的稳定 JJ 快照与 `expectedAfterHash` 一致。stdin 模式不会自动向 JJ 发送点击。

## 后台鼠标输入核心

`JJBridgeCore` 包含 `JJMouseController`。视觉模式真实点击前还需要：

- macOS 辅助功能权限。
- JJ 棋盘 9×10 交点区域的屏幕坐标矩形。
- 与 JJ 当前显示方向匹配的 `JJBoardOrientation`。
- 能在点击后提供稳定 90 格棋盘快照的视觉或其他运行状态源。

控制器会拒绝当前行棋方不符或 `beforeHash` 不一致的命令，并在预期摘要未达成时暂停联动。Swift 从捕获窗口实时取得 bounds；默认 JXA poster 使用 System Events 按 WeChat PID/`JJ象棋` 窗口标题/边界校验目标，再调用 CoreGraphics 在全局屏幕坐标发送鼠标移动、按下和释放事件。该路径会激活微信并移动系统光标；不能宣称后台/光标隔离。Computer Use daemon 仅在显式 `JJ_INPUT_DRIVER=computer-use` 时启用。

`JJMoveCommandRunner` 串行执行单个待确认着法。默认等待 10 秒；超时后不会重放点击，服务会暂停联动并保留最后稳定快照。日志会记录鼠标屏幕坐标、实际点击坐标，以及预期起点/终点占用变化，便于区分点击坐标错误、JJ 未执行着法和视觉识别失败。

## Chess 页面

使用项目自带的 `scripts/app_server.py` 打开“AI 研究与对弈”页后，页面可通过同源接口自动发现本机视觉服务的一次性配对信息并连接；由 `start_jj.sh` 启动时会自动连接并按 JJ 执方设置 Chess 用户执方。手动打开页面时，仍可点击“自动连接”重新发现服务。页面完成全量快照和摘要核对后显示执方映射。

自动发现接口只返回当前用户可读、5 分钟内有效且对应进程仍在运行的一次性令牌；其他来源的浏览器请求会被拒绝。令牌不是长期密钥，不写入棋谱、日志或项目仓库。

页面必须使用当前 `scripts/app_server.py` 实际打印的地址。临时测试端口停止后，继续使用旧标签页会使同源引擎版本和 WebAssembly 资源请求失败，界面会把这种情况误报为“服务器未部署已验证的本机引擎资源”。同一对局使用 Web Locks 单页面所有权；第二个标签页只等待，不会抢占当前重连令牌。

首次令牌消费后，页面会把客户端身份、Session、轮换重连令牌和双向序号检查点保存在 `localStorage`。断线后自动重连并重新接收最新完整棋盘；不会从未完成同步的旧局面继续。标签页关闭时 Web Lock 释放，新标签页在获得独占锁后可以安全接管同一会话。
