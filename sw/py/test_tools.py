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


_jspec = importlib.util.spec_from_file_location("gen_jtag_tcl", REPO / "scripts" / "gen_jtag_tcl.py")
gen_jtag_tcl = importlib.util.module_from_spec(_jspec)
_jspec.loader.exec_module(gen_jtag_tcl)


class TestGenJtagTcl(unittest.TestCase):

    REC = textwrap.dedent("""\
        R 000 020c0c02
        M chilliTPU M4 board test
        M variant 2
        W 040 00000000
        W 080 0000abcd
        W 004 00000001
        P 00c 00000002
        R 00c 00000002 fffff88f
        R 010 00003d2e
        R 100 0000abcd
        M RESULT design=ours-equal workload=lenet_x2 cycles=15662 cycles_a=15662 cycles_b=15662 pass=1
        W 004 00000001
        P 00c 00000002
        R 00c 00000002
        M RESULT design=ours-equal workload=lenet_x1 cycles=11216 cycles_a=11216 cycles_b=0 pass=1
        M PASS board variant=2 failures=0
    """)

    def test_convert(self):
        cmds, n, variant = gen_jtag_tcl.convert(self.REC.splitlines(), None)
        self.assertEqual((n, variant), (11, 2))
        self.assertEqual(cmds[0], "r 000 020c0c02")
        self.assertIn("p 00c 00000002", cmds)
        self.assertIn("r 00c 00000002 fffff88f", cmds)
        self.assertFalse(any("PASS board" in c for c in cmds))       # done() prints its own verdict
        short, n2, _ = gen_jtag_tcl.convert(self.REC.splitlines(), 1)
        self.assertEqual(n2, 8)
        self.assertTrue(short[-1].startswith("m {RESULT design=ours-equal workload=lenet_x2"))

    def test_bad_input(self):
        with self.assertRaises(ValueError):
            gen_jtag_tcl.convert(["W 040"], None)
        with self.assertRaises(ValueError):
            gen_jtag_tcl.convert(["X 040 00000000"], None)
        with self.assertRaises(ValueError):
            gen_jtag_tcl.convert(self.REC.splitlines(), 3)             # only 2 RESULT lines

    def test_tcl_quote(self):
        self.assertEqual(gen_jtag_tcl.tcl_quote("RESULT a=1"), "{RESULT a=1}")
        self.assertEqual(gen_jtag_tcl.tcl_quote("x {y} $z"), '"x \\{y\\} \\$z"')

    def run_stub(self, reads: list[str]) -> str:
        import shutil
        import subprocess
        if not shutil.which("tclsh"):
            self.skipTest("tclsh not installed")
        with tempfile.TemporaryDirectory() as d:
            rec, out, rd = Path(d, "bus.txt"), Path(d, "ours.tcl"), Path(d, "reads.txt")
            rec.write_text(self.REC)
            rd.write_text("\n".join(reads) + "\n")
            self.assertEqual(gen_jtag_tcl.main([str(rec), str(out)]), 0)
            run = subprocess.run(["tclsh", str(REPO / "scripts" / "jtag_stub" / "run.tcl"), str(out), str(rd)],
                                 capture_output=True, text=True)
            self.assertEqual(run.returncode, 0, run.stderr)
            return run.stdout

    def good_reads(self) -> list[str]:
        return [l.split()[2] for l in self.REC.splitlines() if l[:1] in "RP"]

    def test_tcl_runs_and_passes(self):
        text = self.run_stub(self.good_reads())
        self.assertIn("cycles=15662 cycles_a=15662 cycles_b=15662 pass=1", text)
        self.assertIn("PASS board variant=2 failures=0", text)
        self.assertIn("stub: 4 writes, 7 reads, 0 reads left over", text)

    def test_tcl_ignores_masked_bits(self):
        reads = self.good_reads()
        reads[2] = "00000222"                                           # live slice counts in STATUS
        self.assertIn("PASS board variant=2 failures=0", self.run_stub(reads))

    def test_tcl_catches_a_wrong_read(self):
        reads = self.good_reads()
        reads[reads.index("0000abcd")] = "0000abce"                     # one wrong Y word
        text = self.run_stub(reads)
        self.assertIn("MISMATCH read 0x100 = 0000abce, expected 0000abcd", text)
        self.assertIn("workload=lenet_x2 cycles=15662 cycles_a=15662 cycles_b=15662 pass=0", text)
        self.assertIn("workload=lenet_x1 cycles=11216 cycles_a=11216 cycles_b=0 pass=1", text)
        self.assertIn("FAIL board variant=2 failures=1", text)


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

    UTIL = textwrap.dedent("""\
        | Slice LUTs              | {lut} |     0 |          0 |     53200 | {pct} |
        | Slice Registers         |  9000 |     0 |          0 |    106400 |  8.46 |
        | Block RAM Tile          |    {bram} |     0 |          0 |       140 | 14.29 |
        | DSPs                    |   148 |     0 |          0 |       220 | 67.27 |
        """)
    TIMING = "    WNS(ns)      TNS(ns)\n    -------      -------\n      {wns}        0.000\n"

    def fake_results(self, root: Path):
        import json
        for design, lut, bram in (("m2", 17000, 50), ("ours", 26000, 94.5)):
            d = root / "results" / "vivado" / design
            d.mkdir(parents=True)
            (d / "utilization.rpt").write_text(self.UTIL.format(lut=lut, pct="31.95", bram=bram))
            (d / "timing.rpt").write_text(self.TIMING.format(wns="1.234"))
            (d / "build_info.txt").write_text(f"design  {design}\ncommit  abc1234\nfclk    50 MHz\nWNS     1.234 ns (setup)\n")
        d = root / "results" / "vivado" / "synth_dnn_core_ROWS8_COLS8"
        d.mkdir(parents=True)
        (d / "utilization_summary.rpt").write_text(
            self.UTIL.format(lut=5000, pct="9.40", bram=30).replace("Slice LUTs ", "Slice LUTs*"))
        (d / "timing_synth.rpt").write_text(self.TIMING.format(wns="2.500"))
        (root / "results" / "presynth").mkdir(parents=True)
        for design, lut in (("m2", 17004), ("paper", 25301), ("ours", 25425)):
            (root / "results" / "presynth" / f"{design}.json").write_text(
                json.dumps({"lut": lut, "bram36": 94, "dsp": 174}))

    def test_vivado_reports(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            self.fake_results(root)
            viv = analyze.load_vivado(root / "results" / "vivado")
            synth = analyze.load_synth(root / "results" / "vivado")
            self.assertEqual(set(viv), {"m2", "ours"})                     # synth_* is not a bitstream
            self.assertEqual(viv["ours"]["LUT"], (26000.0, 31.95))
            self.assertEqual((viv["ours"]["wns"], viv["ours"]["fclk"], viv["ours"]["commit"]), (1.234, "50 MHz", "abc1234"))
            self.assertEqual(synth["dnn_core_ROWS8_COLS8"]["LUT"], (5000.0, 9.4))  # "Slice LUTs*" row
            text = analyze.build_report(root)
        self.assertIn("| ours | 26,000 (31.95%) | 9,000 (8.46%) | 94 (14.29%) | 148 (67.27%) | 1.234 | 50 MHz | abc1234 "
                      "| 25,425 | 94 | 174 |", text)
        self.assertIn("| paper | - | - | - | - | - | - | - | 25,301 | 94 | 174 |", text)
        self.assertIn("| ours | +9,000 | +0 | +44 | +0 | +8,421 |", text)
        self.assertIn("| dnn_core_ROWS8_COLS8 | 5,000 (9.4%) |", text)
        self.assertNotIn("Vivado builds in results/vivado", text)

    def test_report_labels_every_number(self):
        with tempfile.TemporaryDirectory() as d:
            (Path(d) / "results").mkdir()
            text = analyze.build_report(Path(d))
            self.fake_results(Path(d))
            full = analyze.build_report(Path(d))
        headers = [l for l in (text + "\n" + full).splitlines()
                   if l.startswith(("| Workload", "| Bitstream", "| Over M2", "| Top", "| Design", "| Speedup"))]
        self.assertGreaterEqual(len(headers), 6)
        for header in headers:
            cols = header.strip("|").split("|")[1:]
            for c in cols:
                if c.strip() in ("Design", "Workload", "FCLK", "Commit", "Equal", "Board check"):
                    continue
                self.assertTrue(any(w in c for w in ("ESTIMATED", "MEASURED")), (header, c))


if __name__ == "__main__":
    unittest.main(verbosity=2)
