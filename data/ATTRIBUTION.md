# 棋谱数据来源与授权

## 近现代大师对局

- 数据集：Chinese Chess Practical Dataset (CCPD)，作者 Yu-Han Tseng 与 Bo-Nian Chen。
- 来源仓库：https://github.com/Yvonne761/Chinese-Chess-Practical-Dataset
- 固定版本：`368a47a947773dd8692c026e286dd19b6277b993`
- 数据集声明许可：Creative Commons Attribution 4.0 International (CC BY 4.0)。
- 本项目处理：从作者标注的“大師對局”中选取样本，将 Big5 编码 PGN 的中文记谱转为本项目 `xiangqi-study/v1` ICCS 着法，过滤未能完整解析或不能通过本地合法走法校验的记录。原始来源链接随每盘记录保留。
- 再分发：保留作者/数据集署名、来源链接、许可说明和本项目修改说明；不表示作者为本项目背书。CC BY 4.0 要求见 https://creativecommons.org/licenses/by/4.0/ 。
- 数据范围：本地库包含至少 30 盘大师对局及 40 盘残局记录；两类均来自该 CC BY 4.0 数据集。
- 可复现：运行 `node scripts/import-ccpd.mjs`；脚本会访问固定版本 GitHub API 与原始文件，未选取/未校验的条目不会写入库中。

## 古谱

- 数据集：象棋鱼（Chinese Chess Fish Android）内置 XQF 古谱目录。
- 来源仓库：https://github.com/zfdang/chinese-chess-fish-android
- 固定版本：`c89b333dc9999742c772ff43bcb1c16d8a290853`
- 仓库许可：MIT License，Copyright (c) 2024 Zhengfa Dang；完整文本见 `data/licenses/chinese-chess-fish-MIT.txt`。
- 数据范围：从固定提交的古谱目录选取《橘中秘》10 盘、《梅花谱》10 盘、《适情雅趣》10 盘，共 30 盘 XQF 主线。
- 本项目处理：在浏览器外只读下载 XQF，使用 `src/xqf.js` 解码初始局面与主线，再用 `src/rules.js` 逐着校验并转换为 `xiangqi-study/v1`。仅保留不超过 50 字的原始逐着注释。
- 可复现：运行 `npm run import:ancient`。脚本固定仓库提交，任何候选只要不能完整解码或通过规则回放就不会写入 `data/records/ancient-games.json`。
- 再分发：保留本署名、固定来源 URL、MIT License 文本和本项目修改说明。古谱原文属于历史文献，此处只对所选电子转录来源声明许可依据，不表示对底本版本作额外权利主张。
