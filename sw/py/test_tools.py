"""Tests for scripts/gen_regs.py and analyze.py parsers. No PyTorch, no Vivado needed.

Run from the repo root:
    python -m unittest discover -s sw/py -v
"""
import importlib.util
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path

import analyze
import spec

REPO = Path(__file__).resolve().parents[2]
_spec = importlib.util.spec_from_file_location("gen_regs", REPO / "scripts" / "gen_regs.py")
gen_regs = importlib.util.module_from_spec(_spec)
sys.modules["gen_regs"] = gen_regs   # dataclasses need the module registered
_spec.loader.exec_module(gen_regs)

GOOD = """
meta: {name: dnn, data_width: 32, addr_width: 12, version: 3}
registers:
  - name: CTRL
    offset: 0x000
    access: rw
    fields:
      - {name: START, bits: "0"}
      - {name: MODE, bits: "3:2"}
  - name: CYCLES
    offset: 0x008
    access: ro
    fields:
      - {name: COUNT, bits: "31:0"}
"""


class TestGenRegs(unittest.TestCase):

    def load(self, text):
        with tempfile.TemporaryDirectory() as d:
            p = Path(d) / "r.yaml"
            p.write_text(textwrap.dedent(text))
            return gen_regs.load(p)

    def test_good_map(self):
        meta, regs = self.load(GOOD)
        self.assertEqual([r.name for r in regs], ["CTRL", "CYCLES"])
        mode = regs[0].fields[1]
        self.assertEqual((mode.lsb, mode.width, mode.mask), (2, 2, 0xC))
        self.assertIn("CTRL_MODE_MASK = 32'h0000000C", gen_regs.gen_sv(meta, regs))
        self.assertIn("#define DNN_CYCLES_ADDR 0x008u", gen_regs.gen_c(meta, regs))
        ns = {}
        exec(gen_regs.gen_py(meta, regs), ns)
        self.assertEqual(ns["REGS"]["CTRL"], (0, "rw", {"START": (0, 1), "MODE": (2, 2)}))

    def test_rejects_bad_maps(self):
        bad = {
            "misaligned":   GOOD.replace("0x008", "0x006"),
            "duplicate":    GOOD.replace("0x008", "0x000"),
            "overlap":      GOOD.replace('bits: "3:2"', 'bits: "1:0"'),
            "too wide":     GOOD.replace('"31:0"', '"32:0"'),
            "bad access":   GOOD.replace("access: ro", "access: rx"),
            "out of range": GOOD.replace("0x008", "0x1000"),
        }
        for name, text in bad.items():
            with self.subTest(name):
                with self.assertRaises(gen_regs.RegmapError):
                    self.load(text)

    def test_blocks_expand_per_instance(self):
        text = GOOD + textwrap.dedent("""
        blocks:
          - name: TENANT
            size: 0x100
            instances: {T0: 0x100, T1: 0x200}
            registers:
              - name: QUANT
                offset: 0x030
                access: rw
                fields:
                  - {name: SHIFT, bits: "20:16"}
        """)
        meta, regs = self.load(text)
        addr = {r.name: r.offset for r in regs}
        self.assertEqual((addr["T0_QUANT"], addr["T1_QUANT"]), (0x130, 0x230))
        sv, c = gen_regs.gen_sv(meta, regs), gen_regs.gen_c(meta, regs)
        self.assertIn("T1_BASE = 12'h200", sv)
        self.assertIn("TENANT_QUANT_OFS = 12'h030", sv)
        self.assertIn("TENANT_QUANT_SHIFT_LSB = 16", sv)
        self.assertIn("#define DNN_T1_QUANT_ADDR 0x230u", c)
        self.assertIn("#define DNN_TENANT_QUANT_SHIFT_MASK  0x001F0000u", c)
        ns = {}
        exec(gen_regs.gen_py(meta, regs), ns)
        self.assertEqual(ns["DNN_T1_BASE"] + ns["DNN_TENANT_QUANT_OFS"], ns["DNN_T1_QUANT_ADDR"])
        bad = {"outside block": [("offset: 0x030", "offset: 0x100")],
               "base not aligned": [("T1: 0x200", "T1: 0x210")],
               "clashes with global": [("T0: 0x100", "T0: 0x000"), ("offset: 0x030", "offset: 0x008")]}
        for name, edits in bad.items():
            with self.subTest(name):
                broken = text
                for old, new in edits:
                    broken = broken.replace(old, new)
                with self.assertRaises(gen_regs.RegmapError):
                    self.load(broken)

    def test_real_regmap_is_valid(self):
        self.assertEqual(gen_regs.main(["--check"]), 0)

    def test_real_regmap_fits_the_core(self):
        """Register fields must match the dnn_core port widths (dnn_pkg / spec.py)."""
        _, regs = gen_regs.load(REPO / "spec" / "regmap.yaml")
        width = {f"{r.name}.{f.name}": f.width for r in regs for f in r.fields}
        for t in ("T0", "T1"):
            self.assertEqual(width[f"{t}_QUANT.SCALE"], spec.SCALE_W)
            self.assertEqual(width[f"{t}_QUANT.SHIFT"], spec.SHIFT_W)
            self.assertEqual(width[f"{t}_LAYER_M.VALUE"], (1024).bit_length())   # M_W for ACC_DEPTH = 1024
            self.assertEqual(width[f"{t}_SETUP.MAX_SLICES"], 3)
        self.assertEqual(width["T0_LAYER_KT.VALUE"], 16)                     # DIM_W
        for name in ("BUF_ADDR", "T0_X_BASE", "T0_W_BASE", "T0_BIAS_BASE", "T0_Y_BASE"):
            self.assertEqual(width[f"{name}.VALUE"], (4096 - 1).bit_length(), name)   # MEM_DEPTH = 4096
        data = [r for r in regs if r.name.startswith("BUF_DATA")]
        self.assertEqual(32 * len(data), spec.COLS * spec.BIAS_W)          # widest word: bias
        self.assertEqual([r.name for r in data], [f"BUF_DATA{i}" for i in range(len(data))])
        self.assertEqual([r.offset for r in data], [data[0].offset + 4 * i for i in range(len(data))])


_uspec = importlib.util.spec_from_file_location("uart_log", REPO / "scripts" / "uart_log.py")
uart_log = importlib.util.module_from_spec(_uspec)
_uspec.loader.exec_module(uart_log)


_pspec = importlib.util.spec_from_file_location("presynth", REPO / "scripts" / "presynth.py")
presynth = importlib.util.module_from_spec(_pspec)
_pspec.loader.exec_module(presynth)


class TestPresynth(unittest.TestCase):

    STAT = textwrap.dedent("""
        === pe ===
             40   LUT6
             32   FDRE
              2   DSP48E1
        === top ===
              7   LUT3
              1   RAMB18E1
        === design hierarchy ===
                +----------Count including submodules.
           1000 top
             10   pe
             47   LUT3
            400   LUT6
            320   FDRE
             20   DSP48E1
              3   RAMB18E1
              2   RAMB36E1
              4   RAM32M
              1   LDCE
    """)

    def test_counts_only_design_totals(self):
        r = presynth.parse_stat(self.STAT)
        # the per-module sections (40 LUT6, 7 LUT3, ...) must not be added on top
        self.assertEqual((r["lut"], r["ff"], r["dsp"]), (447, 320, 20))
        self.assertEqual((r["ramb36"], r["ramb18"], r["lutram"], r["latches"]), (2, 3, 4, 1))

    def test_single_module_report(self):
        r = presynth.parse_stat("=== top ===\n     5   LUT2\n     3   FDSE\n")
        self.assertEqual((r["lut"], r["ff"]), (5, 3))


class TestUartLog(unittest.TestCase):

    def run_capture(self, chunks: list[bytes]):
        import io
        feed = list(chunks)
        reader = uart_log.LineReader(lambda t: feed.pop(0) if feed else b"")
        out = io.StringIO()
        return uart_log.capture(reader, out, timeout=0.05), out.getvalue()

    def test_stops_on_pass_and_joins_split_lines(self):
        rc, text = self.run_capture([b"variant 2\r\nRESULT design=ours-equal wor", b"kload=lenet_x2 cycles=15662 pass=1\r\n",
                                     b"PASS board variant=2 failures=0\r\n", b"after the end\n"])
        self.assertEqual(rc, 0)
        self.assertEqual(text.splitlines(), ["variant 2", "RESULT design=ours-equal workload=lenet_x2 cycles=15662 pass=1",
                                             "PASS board variant=2 failures=0"])

    def test_fail_and_timeout(self):
        self.assertEqual(self.run_capture([b"FAIL board variant=1 failures=2\n"])[0], 1)
        rc, text = self.run_capture([b"variant 0\n", b"half a li"])
        self.assertEqual(rc, 2)
        self.assertIn("no output", text)

    def test_pty_end_to_end(self):
        """The real port path (POSIX tty, no pyserial) on a pseudo-terminal, fed a fw-sim log."""
        if sys.platform == "win32":
            self.skipTest("POSIX only")
        import os
        import threading
        import termios
        import tty
        master, slave = os.openpty()
        attrs = termios.tcgetattr(slave)          # raw before any byte, as when the logger is
        tty.cfmakeraw(attrs)                      # started before the board runs (the runbook order)
        termios.tcsetattr(slave, termios.TCSANOW, attrs)
        lines = ["chilliTPU M4 board test", "variant 1",
                 "RESULT design=paper workload=lenet_x2 cycles=30216 cycles_a=30175 cycles_b=30216 pass=1",
                 "PASS board variant=1 failures=0"]
        writer = threading.Thread(target=lambda: [os.write(master, (l + "\r\n").encode()) for l in lines])
        with tempfile.TemporaryDirectory() as d:
            out = Path(d) / "paper.log"
            writer.start()
            rc = uart_log.main([os.ttyname(slave), "paper", "--timeout", "5", "--out", str(out)])
            writer.join()
            got = out.read_text().splitlines()
            board = analyze.parse_board_logs(Path(d))
        os.close(master)
        self.assertEqual(rc, 0)
        self.assertTrue(got[0].startswith("# uart_log: design=paper"))
        self.assertEqual(got[1:], lines)
        self.assertEqual(board[("paper", "lenet_x2")], {"cycles": 30216, "pass": True})


class TestAnalyze(unittest.TestCase):

    def test_board_log(self):
        with tempfile.TemporaryDirectory() as d:
            (Path(d) / "run.log").write_text(
                "boot...\nRESULT design=equal workload=2x_lenet5 cycles=18000 pass=1\n"
                "RESULT design=sequential workload=2x_lenet5 cycles=20500 pass=0\nRESULT garbage\n")
            got = analyze.parse_board_logs(Path(d))
        self.assertEqual(got[("equal", "2x_lenet5")], {"cycles": 18000, "pass": True})
        self.assertFalse(got[("sequential", "2x_lenet5")]["pass"])

    def test_m4_board_vs_sim(self):
        board = {("paper", "lenet_x2"): {"cycles": 30216, "pass": True},
                 ("ours-equal", "lenet_x2"): {"cycles": 15663, "pass": True}}
        text = "\n".join(analyze.m4_section(board))
        self.assertIn("| paper | lenet_x2 | 30,216 | 30,216 | yes | PASS |", text)
        self.assertIn("| ours-equal | lenet_x2 | 15,663 | 15,662 | **NO** | PASS |", text)
        self.assertIn("| ours-equal vs paper | 1.93x | 1.93x |", text)
        self.assertIn("| m2 | lenet_x1 | - | 21,432 | - | - |", text)

    def test_vivado_reports(self):
        util = textwrap.dedent("""\
            | Slice LUTs              | 12345 |     0 |          0 |     53200 | 23.20 |
            | Slice Registers         |  9000 |     0 |          0 |    106400 |  8.46 |
            | Block RAM Tile          |    20 |     0 |          0 |       140 | 14.29 |
            | DSPs                    |   148 |     0 |          0 |       220 | 67.27 |
            """)
        timing = "    WNS(ns)      TNS(ns)\n    -------      -------\n      0.412        0.000\n"
        with tempfile.TemporaryDirectory() as d:
            (Path(d) / "util_12x12.rpt").write_text(util)
            (Path(d) / "timing_12x12.rpt").write_text(timing)
            u = analyze.parse_utilization(Path(d) / "util_12x12.rpt")
            self.assertEqual(u["DSP"], (148.0, 67.27))
            self.assertEqual(analyze.parse_wns(Path(d) / "timing_12x12.rpt"), 0.412)
            self.assertEqual(analyze.size_of(Path(d) / "util_12x12.rpt"), "12x12")

    def test_report_labels_every_number(self):
        with tempfile.TemporaryDirectory() as d:
            (Path(d) / "results").mkdir()
            text = analyze.build_report(Path(d))
        for header in [l for l in text.splitlines() if l.startswith("| Workload")]:
            cols = header.strip("|").split("|")[2:]
            for c in cols:
                self.assertTrue(any(w in c for w in ("ESTIMATED", "MEASURED", "Board check")), c)


if __name__ == "__main__":
    unittest.main(verbosity=2)
