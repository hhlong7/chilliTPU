"""Tests for scripts/show_layers.py: the board dump parser and the golden comparison."""
from __future__ import annotations

import importlib.util
import io
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
_spec = importlib.util.spec_from_file_location("show_layers", REPO / "scripts" / "show_layers.py")
show_layers = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(show_layers)


def fake_vectors(root: Path) -> None:
    """Small stand-ins for vectors/net_lenet5: conv1 4x4x2, conv2 2x2x3, fc1 5, fc2 4, fc3 10."""
    shapes = {"00_conv1": (16, 2, 4), "01_conv2": (4, 3, 2), "02_fc1": (1, 5, 0),
              "03_fc2": (1, 4, 0), "04_fc3": (1, 10, 0)}
    for i, (d, (m, n, side)) in enumerate(shapes.items()):
        p = root / d
        p.mkdir(parents=True)
        meta = f"M={m}\nN={n}\n" + (f"out_h={side}\nout_w={side}\n" if side else "")
        (p / "meta.txt").write_text(meta)
        vals = [((i * 37 + k * 11) % 256) for k in range(m * n)]
        (p / "y_expected.hex").write_text("\n".join(f"{v:02x}" for v in vals) + "\n")


def dump_text(golden: dict, design: str = "ours-equal", tenant: int = 0, poke=None) -> str:
    lines = ["RESULT design=ours-equal workload=lenet_x2 cycles=1 pass=1"]
    for i, name in enumerate(show_layers.NAMES):
        y = golden[name]["y"].copy()
        if poke and poke[0] == name:
            y[poke[1], poke[2]] = poke[3]
        lines.append(f"DUMP design={design} tenant={tenant} layer={i} name={name} m={y.shape[0]} n={y.shape[1]}")
        for m in range(y.shape[0]):
            lines.append(f"Y {m} " + bytes(int(v) & 0xFF for v in y[m]).hex())
    lines.append("DUMP end")
    return "\r\n".join(lines) + "\r\n"


class TestShowLayers(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        fake_vectors(self.root / "v")
        self.golden = show_layers.load_golden(self.root / "v")

    def tearDown(self):
        self.tmp.cleanup()

    def test_golden_is_signed(self):
        self.assertEqual(self.golden["conv1"]["y"].shape, (16, 2))
        self.assertTrue((self.golden["fc3"]["y"] < 0).any())

    def test_exact_dump_matches(self):
        dumps = show_layers.parse_dump(dump_text(self.golden))
        board = dumps[("ours-equal", 0)]
        with redirect_stdout(io.StringIO()):
            self.assertEqual(show_layers.compare(board, self.golden), 0)

    def test_one_wrong_byte_is_caught(self):
        dumps = show_layers.parse_dump(dump_text(self.golden, poke=("conv2", 1, 2, 99)))
        out = io.StringIO()
        with redirect_stdout(out):
            self.assertEqual(show_layers.compare(dumps[("ours-equal", 0)], self.golden), 1)
        self.assertIn("conv2: 12 bytes, 1 differ", out.getvalue())

    def test_main_log_mode(self):
        log = self.root / "ours.log"
        log.write_text(dump_text(self.golden, tenant=1))
        args = ["--log", str(log), "--tenant", "1", "--vectors", str(self.root / "v"),
                "--images", str(self.root / "none.npz"), "--out", str(self.root / "f.png")]
        with redirect_stdout(io.StringIO()) as out:
            self.assertEqual(show_layers.main(args), 0)
        self.assertTrue((self.root / "f.png").exists())
        self.assertIn("predicted digit", out.getvalue())
        with redirect_stdout(io.StringIO()):
            self.assertEqual(show_layers.main(args[:2] + ["--tenant", "0"] + args[4:]), 1)  # no tenant 0

    def test_bad_row_length_rejected(self):
        text = "DUMP design=d tenant=0 layer=4 name=fc3 m=1 n=10\nY 0 0102\nDUMP end\n"
        with self.assertRaises(SystemExit):
            show_layers.parse_dump(text)


if __name__ == "__main__":
    unittest.main()
