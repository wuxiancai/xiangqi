# Third-party notices

## Chinese Chess Recognition model

- Project: [TheOne1006/chinese-chess-recognition](https://github.com/TheOne1006/chinese-chess-recognition)
- Published model: [Chinese_Chess_Recognition on Hugging Face](https://huggingface.co/spaces/yolo12138/Chinese_Chess_Recognition)
- Pinned revision: `4bcaf91777effa645040ee76d008d45c2ffc03f3`
- File: `xiangqi-nano-v3.onnx` (`nano_v3-0319.onnx` upstream)
- SHA-256: `da66ba9809f15127f8ae729b1755e42ee61c100c4f9979ce0ef13602ac471298`
- License: MIT, as declared in the upstream Hugging Face Space metadata. The model's MIT notice is reproduced in `LICENSE.txt`.

## PaddiChess (implementation reference)

- Project: [PaddiSoft/PaddiChess](https://github.com/PaddiSoft/PaddiChess)
- License: AGPL-3.0.
- Used as an architectural and preprocessing reference for 90-square classification, confidence gating, stable-frame confirmation and fail-closed input verification. PaddiChess source files are not copied into this project; the Swift and Python adapter code here is independently implemented.

## ONNX Runtime

- Version: `1.24.4`
- Project: [microsoft/onnxruntime](https://github.com/microsoft/onnxruntime)
- License: MIT.

## NumPy

- Version: `2.5.5`
- Project: [numpy.org](https://numpy.org/)
- License: BSD-3-Clause.

## PyInstaller

- Version: `6.22.3`
- Project: [pyinstaller.org](https://pyinstaller.org/)
- License: GPL-2.0-or-later with the PyInstaller bootloader exception. The generated Worker is built from this project's `worker.py`; consult the PyInstaller license and exception when redistributing the bundled executable.

This project does not upload captured screenshots or send recognition data to a remote service. Model inference runs locally.
