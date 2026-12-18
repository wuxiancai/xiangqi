#!/usr/bin/env python3
"""Persistent ONNX worker for the MIT-licensed PaddiChess xiangqi model.

Protocol: 4-byte big-endian JSON-header length, JSON header, raw BGRA frame;
reply: 4-byte big-endian JSON length followed by one JSON result.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import struct
import sys
import time
from pathlib import Path

import numpy as np
import onnxruntime as ort

MODEL_SHA256 = "da66ba9809f15127f8ae729b1755e42ee61c100c4f9979ce0ef13602ac471298"
CLASSES = ".xKABNRCPkabnrcp"
MODEL_INPUT = (1, 3, 315, 280)


def read_exact(stream, size: int) -> bytes:
    chunks = bytearray()
    while len(chunks) < size:
        part = stream.read(size - len(chunks))
        if not part:
            if not chunks:
                return b""
            raise EOFError("truncated worker request")
        chunks.extend(part)
    return bytes(chunks)


def sample_bilinear(image: np.ndarray, xs: np.ndarray, ys: np.ndarray) -> np.ndarray:
    """Sample RGB pixels at separable x/y coordinates with black border fill."""
    height, width, _ = image.shape
    x0 = np.floor(xs).astype(np.int32)
    y0 = np.floor(ys).astype(np.int32)
    x1 = x0 + 1
    y1 = y0 + 1
    fx = (xs - x0).astype(np.float64)[None, :, None]
    fy = (ys - y0).astype(np.float64)[:, None, None]
    # Separable interpolation: compute the same horizontal blends once
    # per source row, then gather the two vertical neighbours. Keep float64,
    # operation order, zero border, and final rounding identical.
    rows = np.unique(np.clip(np.concatenate((y0, y1)), 0, height - 1))
    subset = image[rows, :, :3]
    left = subset[:, np.clip(x0, 0, width - 1), :].astype(np.float64)
    left *= ((x0 >= 0) & (x0 < width))[None, :, None]
    right = subset[:, np.clip(x1, 0, width - 1), :].astype(np.float64)
    right *= ((x1 >= 0) & (x1 < width))[None, :, None]
    horizontal = left * (1 - fx) + right * fx
    top = horizontal[np.searchsorted(rows, np.clip(y0, 0, height - 1))]
    top *= ((y0 >= 0) & (y0 < height))[:, None, None]
    bottom = horizontal[np.searchsorted(rows, np.clip(y1, 0, height - 1))]
    bottom *= ((y1 >= 0) & (y1 < height))[:, None, None]
    return np.clip(np.floor(top * (1 - fy) + bottom * fy + 0.5), 0, 255).astype(np.uint8)


def preprocess(image: np.ndarray, header: dict) -> np.ndarray:
    left, right = float(header["xLines"][0]), float(header["xLines"][8])
    top, bottom = float(header["yLines"][0]), float(header["yLines"][9])
    red_at_top = bool(header.get("redAtTop", False))
    sx, sy = (right - left) / 350.0, (bottom - top) / 400.0
    origin_x, origin_y = left, top
    if red_at_top:
        origin_x, origin_y, sx, sy = right, bottom, -sx, -sy

    # Match PaddiChess: 450x500 source warp, centre crop 400x450,
    # then bilinear resize to the model's 280x315 RGB input.
    crop_x = np.array([round((origin_x + (x - 25) * sx) * 32) / 32 for x in range(400)])
    crop_y = np.array([round((origin_y + (y - 25) * sy) * 32) / 32 for y in range(450)])
    crop = sample_bilinear(image, crop_x, crop_y)
    resize_x = (np.arange(280, dtype=np.float64) + 0.5) * 400 / 280 - 0.5
    resize_y = (np.arange(315, dtype=np.float64) + 0.5) * 450 / 315 - 0.5
    resized = sample_bilinear(crop, resize_x, resize_y).astype(np.float32)
    mean = np.array([123.675, 116.28, 103.53], dtype=np.float32)
    std = np.array([58.395, 57.12, 57.375], dtype=np.float32)
    normalized = (resized - mean) / std
    return np.transpose(normalized, (2, 0, 1))[None, ...].astype(np.float32)


def load_session(model_path: Path, use_coreml: bool = False):
    digest = hashlib.sha256(model_path.read_bytes()).hexdigest()
    if digest != MODEL_SHA256:
        raise RuntimeError(f"model_sha256_mismatch expected={MODEL_SHA256} actual={digest}")
    options = ort.SessionOptions()
    options.intra_op_num_threads = 2
    options.inter_op_num_threads = 1
    options.graph_optimization_level = ort.GraphOptimizationLevel.ORT_ENABLE_ALL
    available = ort.get_available_providers()
    providers = ["CPUExecutionProvider"]
    if use_coreml and "CoreMLExecutionProvider" in available:
        providers = ["CoreMLExecutionProvider", "CPUExecutionProvider"]
    session = ort.InferenceSession(str(model_path), sess_options=options, providers=providers)
    inputs, outputs = session.get_inputs(), session.get_outputs()
    if len(inputs) != 1 or len(outputs) != 1:
        raise RuntimeError(f"unexpected_model_io inputs={len(inputs)} outputs={len(outputs)}")
    if len(outputs[0].shape) != 3:
        raise RuntimeError(f"unexpected_output_rank={outputs[0].shape}")
    return session, inputs[0].name, outputs[0].name, session.get_providers()


def recognize(session, input_name: str, output_name: str, pixels: bytes, header: dict):
    decode_started = time.perf_counter()
    width, height, row_bytes = int(header["width"]), int(header["height"]), int(header["rowBytes"])
    if width <= 0 or height <= 0 or row_bytes < width * 4 or len(pixels) != row_bytes * height:
        raise ValueError("invalid_bgra_frame")
    frame = np.frombuffer(pixels, dtype=np.uint8).reshape((height, row_bytes))[:, :width * 4]
    frame = frame.reshape((height, width, 4))[:, :, [2, 1, 0]].copy()
    decode_ms = (time.perf_counter() - decode_started) * 1000
    preprocess_started = time.perf_counter()
    tensor = preprocess(frame, header)
    preprocess_ms = (time.perf_counter() - preprocess_started) * 1000
    inference_started = time.perf_counter()
    output = session.run([output_name], {input_name: tensor})[0]
    inference_ms = (time.perf_counter() - inference_started) * 1000
    if output.shape != (1, 90, 16) or not np.isfinite(output).all():
        raise RuntimeError(f"invalid_model_output shape={output.shape}")
    scores = output[0]
    indices = np.argmax(scores, axis=1)
    confidence = scores[np.arange(90), indices]
    pieces = "".join(CLASSES[int(i)] for i in indices)
    return {
        "ok": True,
        "pieces": pieces,
        "confidence": [float(x) for x in confidence],
        "providers": session.get_providers(),
        "elapsedMs": None,
        "decodeMs": decode_ms,
        "preprocessMs": preprocess_ms,
        "inferenceMs": inference_ms,
    }


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--model", required=True)
    parser.add_argument("--coreml", action="store_true")
    parser.add_argument("--self-test-image")
    args = parser.parse_args()
    session, input_name, output_name, providers = load_session(Path(args.model), args.coreml)
    if args.self_test_image:
        from PIL import Image
        image = Image.open(args.self_test_image).convert("RGBA")
        rgb = np.asarray(image)[:, :, :3].copy()
        h, w = rgb.shape[:2]
        result = recognize(session, input_name, output_name, np.concatenate(
            [rgb[:, :, ::-1], np.full((h, w, 1), 255, dtype=np.uint8)], axis=2
        ).tobytes(), {
            "width": w, "height": h, "rowBytes": w * 4,
            "xLines": [float(x) for x in np.linspace(0, w - 1, 9)],
            "yLines": [float(y) for y in np.linspace(0, h - 1, 10)],
            "redAtTop": False,
        })
        result["providers"] = providers
        print(json.dumps(result, ensure_ascii=False))
        return

    stdin, stdout = sys.stdin.buffer, sys.stdout.buffer
    while True:
        prefix = read_exact(stdin, 4)
        if not prefix:
            break
        header_size = struct.unpack(">I", prefix)[0]
        if header_size <= 0 or header_size > 64 * 1024:
            raise RuntimeError("invalid_header_size")
        header = json.loads(read_exact(stdin, header_size))
        pixel_size = int(header["rowBytes"]) * int(header["height"])
        if pixel_size <= 0 or pixel_size > 64 * 1024 * 1024:
            raise RuntimeError("invalid_frame_size")
        pixels = read_exact(stdin, pixel_size)
        started = time.perf_counter()
        try:
            result = recognize(session, input_name, output_name, pixels, header)
            result["elapsedMs"] = (time.perf_counter() - started) * 1000
        except Exception as exc:  # fail closed; never invent a board
            result = {"ok": False, "error": f"{type(exc).__name__}:{exc}"}
        payload = json.dumps(result, separators=(",", ":")).encode("utf-8")
        stdout.write(struct.pack(">I", len(payload)))
        stdout.write(payload)
        stdout.flush()


if __name__ == "__main__":
    main()
