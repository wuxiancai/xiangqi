"""Numerical equivalence to the original Paddi sampling, not a timing gate."""
import importlib.util
from pathlib import Path
import unittest
from unittest.mock import patch

import numpy as np

WORKER = Path(__file__).resolve().parents[1] / "macos/JJBridge/Sources/JJBridgeCore/Resources/PaddiRecognition/worker.py"
spec = importlib.util.spec_from_file_location("paddi_worker", WORKER)
worker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(worker)


def reference_sample(image, xs, ys):
    height, width, _ = image.shape
    x0, y0 = np.floor(xs).astype(np.int32), np.floor(ys).astype(np.int32)
    fx, fy = (xs-x0)[None, :, None], (ys-y0)[:, None, None]
    def sample(yy, xx):
        valid = ((yy[:, None] >= 0) & (yy[:, None] < height)
                 & (xx[None, :] >= 0) & (xx[None, :] < width))
        return (image[np.clip(yy, 0, height-1)[:, None],
                      np.clip(xx, 0, width-1)[None, :], :3].astype(np.float64)
                * valid[:, :, None])
    top = sample(y0, x0) * (1-fx) + sample(y0, x0+1) * fx
    bottom = sample(y0+1, x0) * (1-fx) + sample(y0+1, x0+1) * fx
    return np.clip(np.floor(top*(1-fy) + bottom*fy + 0.5), 0, 255).astype(np.uint8)


class PaddiPreprocessTests(unittest.TestCase):
    def test_rotated_offline_fixture_preserves_canonical_orientation(self):
        """Compare two synthetic views of the same static image, not a live board."""
        rng = np.random.default_rng(20261202)
        for height, width in [(1001, 538), (1138, 616), (2002, 1076)]:
            with self.subTest(height=height, width=width):
                image = rng.integers(0, 256, (height, width, 3), dtype=np.uint8)
                header = {"xLines": np.linspace(width * .10, width * .90, 9),
                          "yLines": np.linspace(height * .21, height * .79, 10),
                          "redAtTop": False}
                rotated_header = {"xLines": width - 1 - header["xLines"][::-1],
                                  "yLines": height - 1 - header["yLines"][::-1],
                                  "redAtTop": True}
                canonical = worker.preprocess(image, header)
                rotated = worker.preprocess(image[::-1, ::-1].copy(), rotated_header)
                # Floating-point interpolation may round a half-integer in
                # either direction. At most one 8-bit channel level is allowed.
                np.testing.assert_allclose(canonical, rotated, rtol=0,
                                           atol=1 / 57.12 + 1e-6)
                wrong = worker.preprocess(image[::-1, ::-1].copy(),
                                          dict(rotated_header, redAtTop=False))
                self.assertGreater(float(np.mean(np.abs(canonical - wrong))), .1)

    def test_border_and_fractional_coordinates_are_bit_exact(self):
        rng = np.random.default_rng(42)
        for _ in range(60):
            image = rng.integers(0, 256, (57, 69, 3), dtype=np.uint8)
            xs, ys = rng.uniform(-8, 77, 83), rng.uniform(-8, 65, 91)
            np.testing.assert_array_equal(worker.sample_bilinear(image, xs, ys),
                                          reference_sample(image, xs, ys))

    def test_entire_model_tensor_is_identical_for_both_orientations(self):
        rng = np.random.default_rng(123)
        for height, width in [(1001, 538), (1138, 616), (2002, 1076)]:
            image = rng.integers(0, 256, (height, width, 3), dtype=np.uint8)
            for flipped in [False, True]:
                header = {"xLines": np.linspace(width*.065, width*.935, 9),
                          "yLines": np.linspace(height*.275, height*.782, 10),
                          "redAtTop": flipped}
                actual = worker.preprocess(image, header)
                with patch.object(worker, "sample_bilinear", reference_sample):
                    expected = worker.preprocess(image, header)
                np.testing.assert_array_equal(actual, expected)


if __name__ == "__main__":
    unittest.main()
