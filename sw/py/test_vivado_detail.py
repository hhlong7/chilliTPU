"""Tests for vivado_detail.py: report parsers, derived metrics, report section and CSV."""
from __future__ import annotations

import csv
import tempfile
import textwrap
import unittest
from pathlib import Path

import vivado_detail as vd

TIMING = textwrap.dedent("""\
    ------------------------------------------------------------------------------------------------
    | Design Timing Summary
    | ---------------------
    ------------------------------------------------------------------------------------------------

        WNS(ns)      TNS(ns)  TNS Failing Endpoints  TNS Total Endpoints      WHS(ns)      THS(ns)  THS Failing Endpoints  THS Total Endpoints     WPWS(ns)     TPWS(ns)  TPWS Failing Endpoints  TPWS Total Endpoints
        -------      -------  ---------------------  -------------------      -------      -------  ---------------------  -------------------     --------     --------  ----------------------  --------------------
          3.484        0.000                      0                58490        0.008        0.000                      0                58490        8.750        0.000                       0                 19203

    Max Delay Paths
    --------------------------------------------------------------------------------------
    Slack (MET) :             3.484ns  (required time - arrival time)
      Source:                 u_core/u_part/count_b_reg[2]_rep__0/C
      Destination:            u_core/u_array/row_loop[0].col_loop[10].pe_inst/w_shadow_reg[5]/CE
      Requirement:            20.000ns  (clk_fpga_0 rise@20.000ns - clk_fpga_0 rise@0.000ns)
      Data Path Delay:        15.698ns  (logic 0.732ns (4.663%)  route 14.966ns (95.337%))
      Logic Levels:           2  (LUT3=1 LUT4=1)
    """)

UTIL = textwrap.dedent("""\
    | Slice LUTs                 | 24346 |     0 |          0 |     53200 | 45.76 |
    |   LUT as Memory            |   810 |     0 |          0 |     17400 |  4.66 |
    | Slice Registers            | 18393 |     0 |          0 |    106400 | 17.29 |
    | Slice                                      |  8602 |     0 |          0 |     13300 | 64.68 |
    | Block RAM Tile    |   94 |     0 |          0 |       140 | 67.14 |
    | DSPs           |   24 |     0 |          0 |       220 | 10.91 |
    """)

POWER = textwrap.dedent("""\
    +--------------------------+--------------+
    | Total On-Chip Power (W)  | 1.838        |
    | Design Power Budget (W)  | Unspecified* |
    | Dynamic (W)              | 1.700        |
    | Device Static (W)        | 0.138        |
    | Confidence Level         | Low          |
    +--------------------------+--------------+
    +----------------+-----------+----------+-----------+-----------------+
    | On-Chip        | Power (W) | Used     | Available | Utilization (%) |
    +----------------+-----------+----------+-----------+-----------------+
    | Clocks         |     0.040 |        3 |       --- |             --- |
    | Slice Logic    |     0.150 |    51000 |       --- |             --- |
    | Signals        |     0.180 |    40000 |       --- |             --- |
    | Block RAM      |     0.060 |       94 |       140 |           67.14 |
    | DSPs           |     0.014 |       24 |       220 |           10.91 |
    | PS7            |     1.256 |        1 |       --- |             --- |
    | Static Power   |     0.138 |          |           |                 |
    +----------------+-----------+----------+-----------+-----------------+
    """)

HIER = textwrap.dedent("""\
    +------------------------------+------------------------------+------------+------------+---------+------+-------+--------+--------+------------+
    |           Instance           |            Module            | Total LUTs | Logic LUTs | LUTRAMs | SRLs |  FFs  | RAMB36 | RAMB18 | DSP Blocks |
    +------------------------------+------------------------------+------------+------------+---------+------+-------+--------+--------+------------+
    | ours_bd_wrapper              |                        (top) |      24346 |      23536 |     810 |    0 | 18393 |     90 |      8 |         24 |
    |   ours_bd_i                  |                      ours_bd |      24346 |      23536 |     810 |    0 | 18393 |     90 |      8 |         24 |
    |     dut_0                    |     ours_bd_dut_0_0          |      23000 |      22200 |     800 |    0 | 17000 |     90 |      8 |         24 |
    |       u_core                 |                      mt_core |      22000 |      21200 |     800 |    0 | 16000 |     90 |      8 |         24 |
    |         u_array              |               systolic_array |      12000 |      12000 |       0 |    0 |  9000 |      0 |      0 |          0 |
    |           pe_inst            |                           pe |         80 |         80 |       0 |    0 |    60 |      0 |      0 |          0 |
    |         u_part               |                    part_ctrl |        300 |        300 |       0 |    0 |   200 |      0 |      0 |          0 |
    |         g_slice[0].u_slice   |       out_slice__parameterized0 |   1000 |       1000 |       0 |    0 |   800 |      2 |      1 |          6 |
    |         g_slice[1].u_slice   |       out_slice__parameterized0_3 | 1000 |       1000 |       0 |    0 |   800 |      2 |      1 |          6 |
    |         (u_core)             |                      mt_core |        100 |        100 |       0 |    0 |   100 |      0 |      0 |          0 |
    |       u_regs                 |                    axil_regs |        500 |        500 |       0 |    0 |   400 |      0 |      0 |          0 |
    +------------------------------+------------------------------+------------+------------+---------+------+-------+--------+--------+------------+
    """)

POWER_HIER = textwrap.dedent("""\
    +------------------------------+-----------+
    | Name                         | Power (W) |
    +------------------------------+-----------+
    | ours_bd_wrapper              |     1.700 |
    |   ours_bd_i                  |     1.700 |
    |     dut_0                    |     0.420 |
    |       u_core                 |     0.400 |
    |         u_array              |     0.250 |
    |         u_part               |     0.002 |
    |         g_slice[0].u_slice   |     0.030 |
    |         g_slice[1].u_slice   |     0.031 |
    +------------------------------+-----------+
    """)


def write_design(root: Path, design: str, fclk: int = 50) -> None:
    d = root / design
    for st in vd.STAGES:
        sd = d / st
        sd.mkdir(parents=True)
        (sd / "utilization.rpt").write_text(UTIL)
        (sd / "timing_summary.rpt").write_text(TIMING)
        (sd / "power.rpt").write_text(POWER)
        (sd / "utilization_hier.rpt").write_text(HIER)
        if st == "impl":
            (sd / "power_hier.rpt").write_text(POWER_HIER)
    (d / "build_info.txt").write_text(f"design  {design}\nfclk    {fclk} MHz\n")


class TestParsers(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)

    def tearDown(self):
        self.tmp.cleanup()

    def put(self, name, text):
        p = self.root / name
        p.write_text(text)
        return p

    def test_timing_summary(self):
        t = vd.parse_timing_summary(self.put("t.rpt", TIMING))
        self.assertEqual((t["wns"], t["tns"], t["whs"], t["ths"], t["wpws"]), (3.484, 0.0, 0.008, 0.0, 8.75))
        self.assertEqual(t["tns_total"], 58490)

    def test_critical_path(self):
        p = vd.parse_critical_path(self.put("t.rpt", TIMING))
        self.assertEqual((p["slack"], p["requirement"], p["delay"], p["levels"]), (3.484, 20.0, 15.698, 2))
        self.assertAlmostEqual(p["logic_pct"], 4.663)
        self.assertEqual(p["level_cells"], "LUT3=1 LUT4=1")
        self.assertTrue(p["destination"].endswith("w_shadow_reg[5]/CE"))

    def test_utilization_includes_slices(self):
        u = vd.parse_utilization(self.put("u.rpt", UTIL))
        self.assertEqual(u["SLICE"], (8602.0, 64.68))
        self.assertEqual(u["LUT"], (24346.0, 45.76))
        self.assertEqual(u["BRAM"], (94.0, 67.14))

    def test_power_breakdown(self):
        p = vd.parse_power(self.put("p.rpt", POWER))
        self.assertEqual((p["total"], p["dynamic"], p["static"], p["ps7"]), (1.838, 1.7, 0.138, 1.256))
        self.assertEqual((p["clocks"], p["signals"], p["bram"], p["dsp"]), (0.04, 0.18, 0.06, 0.014))
        self.assertEqual(p["confidence"], "Low")

    def test_core_modules(self):
        mods = vd.core_modules(self.put("h.rpt", HIER), self.put("ph.rpt", POWER_HIER))
        self.assertEqual(mods[0]["module"], "mt_core (total)")
        self.assertEqual((mods[0]["LUT"], mods[0]["W"]), (22000, 0.4))
        by = {m["module"]: m for m in mods[1:]}
        self.assertEqual(set(by), {"systolic_array", "part_ctrl", "out_slice", "mt_core own logic",
                                   "not attributed to a submodule (total - rows above)"})   # pe is a grandchild
        rest = by["not attributed to a submodule (total - rows above)"]
        self.assertEqual((rest["LUT"], rest["RAMB36"], rest["DSP"]), (22000 - 14400, 86, 12))
        self.assertEqual((by["out_slice"]["n"], by["out_slice"]["LUT"], by["out_slice"]["DSP"]), (2, 2000, 12))
        self.assertAlmostEqual(by["out_slice"]["W"], 0.061)
        self.assertNotIn("axil_regs", by)                                     # outside the core

    def test_fmax_and_efficiency(self):
        self.assertAlmostEqual(vd.fmax_mhz(50, 3.484), 1000 / 16.516)
        self.assertIsNone(vd.fmax_mhz(None, 1.0))
        e = vd.efficiency(15662, 50, {"total": 1.838, "dynamic": 1.7, "ps7": 1.256}, 24346)
        self.assertAlmostEqual(e["time_us"], 313.24)
        self.assertAlmostEqual(e["pe_util"], 2 * vd.LENET_MACS / (15662 * 144))
        self.assertAlmostEqual(e["gops"], 4 * vd.LENET_MACS / 313.24e-6 / 1e9)
        self.assertAlmostEqual(e["pl_dyn_w"], 0.444)
        self.assertAlmostEqual(e["uj_per_inf_pl"], 0.444 * 313.24 / 2)
        self.assertEqual(vd.efficiency(None, 50, {}, None), {})

    def test_lenet_macs_match_vectors(self):
        vec = Path(__file__).resolve().parents[2] / "vectors" / "net_lenet5"
        if not vec.exists():
            self.skipTest("vectors not generated (make vectors)")
        total = 0
        for meta in sorted(vec.glob("0*/meta.txt")):
            kv = dict(t.split("=", 1) for t in meta.read_text().split() if "=" in t)
            total += int(kv["M"]) * int(kv["K"]) * int(kv["N"])
        self.assertEqual(total, vd.LENET_MACS)


class TestSection(unittest.TestCase):
    def test_section_and_csv(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            write_design(root, "ours")
            det = vd.load(root)
            board = {("ours-equal", "lenet_x2"): {"cycles": 15662, "pass": True}}
            text = "\n".join(vd.section(det, board))
            vd.write_csv(det, board, root / "summary.csv")
            with (root / "summary.csv").open() as f:
                rows = list(csv.DictReader(f))
        self.assertIn("| ours | impl | 24,346 (45.76%) | 18,393 (17.29%) | 94 (67.14%) | 24 (10.91%) | 8,602 (64.68%) "
                      "| 3.484 | 0.000 | 0.008 | 0.000 | 8.750 | 60.5 |", text)
        self.assertIn("| ours | 3.484 | 20.000 | 15.698 | 5% | 2 | LUT3=1 LUT4=1 |", text)
        self.assertIn("| ours | 1.838 | 0.138 | 1.700 | 1.256 | 0.444 |", text)
        self.assertIn("| mt_core (total) | 1 | 22,000 |", text)
        self.assertIn("| ours | 15,662 | 313.2 |", text)
        self.assertIn("| 25.0% |", text)                                     # PE utilization
        self.assertEqual([r["stage"] for r in rows], ["synth", "impl"])
        self.assertEqual(rows[1]["board_cycles_lenet_x2"], "15662")
        self.assertEqual(rows[0]["board_cycles_lenet_x2"], "")
        # every header column is labeled MEASURED or ESTIMATED (except names and the confidence)
        for line in text.splitlines():
            if line.startswith(("| Design", "| Module")):
                for c in line.strip("|").split("|")[1:]:
                    if c.strip() in ("Stage", "Instances", "Confidence", "Cells on the path", "Source -> destination"):
                        continue
                    self.assertTrue("MEASURED" in c or "ESTIMATED" in c, (line, c))

    def test_no_reports_says_what_to_run(self):
        text = "\n".join(vd.section({}, {}))
        self.assertIn("scripts/vivado_reports.tcl", text)


if __name__ == "__main__":
    unittest.main()
