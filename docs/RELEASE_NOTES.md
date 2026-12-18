# 楚河 Beta v1.1.0

- **发布日期：** 2026-11-28
- **包版本：** `1.1.0-beta`
- **Git 标签：** `v1.1.0-beta`
- **定位：** 当前完整项目的 Beta 回退基线，包含此前未提交的项目源码、测试及文档变更。

## 相较 Beta 1.0 的主要变化

- JJ 联动增加暂停/继续按钮；暂停时保留 WebSocket 与棋盘同步，允许手动接管；已提交的一着确认后方可接管。
- 启动时并行初始化 Pikafish、构建 Bridge 和执行棋盘预检；新局缩短请求等待，复用已加载引擎，并丢弃旧局搜索结果。
- 修复一次性配对令牌提前消费造成的就绪误判，以及重复连接干扰和旧连接迟到回调问题。
- 保留完整 90 格识别、棋盘区域隔离、视觉共识、合法着法及落子前后校验；包含当前工作区的视觉识别与启动优化。
- 不改变搜索深度、棋力配置及现有棋规。

## 回退

在工作区干净且旧版本修改已妥善保存后，可使用 `git switch -c restore-beta-v1.1.0 v1.1.0-beta` 建立回退分支。此标签固定源码和 Git 已跟踪资源，不包含被忽略的本机运行日志、临时文件、编译产物或浏览器存储。需要时按原流程重新构建及启动。

## 验收

发布前验收：Node.js 145 项通过、8 项跳过；Swift 66/66；Python 网页服务 9/9；真实本地 WebSocket 集成 7/7；Release 构建、Shell 语法及 Git 差异检查通过。真实 JJ GUI 连续对弈和提速秒数仍以实机日志为准。

---

# 楚河 Beta 1.0

- **包版本：** `1.0.0-beta.1`
- **Git 标签：** `v1.0.0-beta.1`

Beta 1.0 将楚河的棋谱学习、规则校验和 AI 对弈功能，与 macOS 上的微信 JJ 象棋本机自动对弈整合为一个可验证的版本。

## 主要内容

- 中国象棋棋盘、规则引擎、棋谱浏览/导入/回放、本地存储与 AI 对弈。
- Pikafish WebAssembly 引擎及外部 AI 建议接口；外部着法仍须通过本地规则合法性校验。
- macOS JJ Bridge：自动判断 JJ 玩家执红或执黑，映射 Chess 用户与 AI 的执方，读取 90 格棋盘并验证着法，再把双方走棋同步到另一端。
- JJ 视觉识别采用 Paddi 完整棋盘识别、连续帧共识和棋规验证；AI 落子后 JJ 快速应手按顺序同步，避免跳过中间局面。
- 本机鼠标输入、窗口校验、单实例启动/监督恢复、WebSocket 配对与重连，以及着数预算保护。
- 补充视觉识别、双执方、快节奏应手、同步和输入流程的 Swift、Node.js 与 Python 回归测试。

## 验证

发布前执行：

```sh
node --test
python3 -m unittest tests/test_app_server.py
swift test --package-path macos/JJBridge
swift build --package-path macos/JJBridge --configuration release
bash -n start_jj.sh
git diff --check
```

JJ 自动对弈在真实 macOS/微信窗口中已分别验证红方与黑方执方流程。不同 JJ 版本、窗口尺寸、显示缩放和长局稳定性仍建议在目标机器上持续验收；JJ 本机联动属于 Beta 功能，需要 macOS 屏幕录制/辅助功能等相应权限。
