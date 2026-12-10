"""Turn sim logs, board UART logs, and Vivado reports into tables for the report.

golden.py and vecgen.py prove the hardware computes the right answer.
cyclemodel.py predicts how fast it should be and which design is worth building.
analyze.py puts the prediction next to what the board actually measured.

Rule: every table column is labeled MEASURED or ESTIMATED (PROJECT_PLAN.md section 8).

Usage (from the repo root):
    python3 sw/py/analyze.py                 # or `make report` -> results/report.md
    python3 sw/py/analyze.py --stdout        # print instead of writing

Inputs (all optional; missing ones show as "-" and are listed under "Missing"):
  build/<tb>/*.log                 UVM logs from `make sim` (PASS/FAIL lines)
  results/board/*.log              board UART captures (fw/src/main.c). One line per run:
                                       RESULT design=<name> workload=<name> cycles=<n> ... pass=<0|1>
                                   M4 firmware: design = m2, paper, ours-equal, ours-dyn, ours-seq,
                                   ours-equal-noov; workload = lenet_x2, lenet_x1 (M4_SIM below).
                                   The older cyclemodel tables use DESIGNS x WORKLOADS.
  results/vivado/<design>/         one Vivado build (scripts/collect_results.sh copies it from
                                   fpga/build/<design>/): utilization.rpt, timing.rpt, build_info.txt
  results/vivado/synth_<tag>/      out-of-context synthesis (scripts/synth.sh, e.g. the dnn_core
                                   size sweep): utilization_summary.rpt, timing_synth.rpt
  results/presynth/<design>.json   Yosys estimate (make presynth; collect_results.sh copies it);
                                   build/presynth/<design>/summary.json is read if it is missing
  results/accuracy_*.md            written by train.py (linked, not parsed)
"""
from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

import cyclemodel as cm
import vivado_detail

REPO = Path(__file__).resolve().parents[2]
DESIGNS = ("sequential", "equal", "proportional")   # CTRL.MODE 0, 1, 2

# Standard workloads: the firmware runs exactly these, all networks arriving at cycle 0.
WORKLOADS = {
    "2x_lenet5":       ["lenet5", "lenet5"],
    "lenet5+mnist_fc": ["lenet5", "mnist_fc"],
    "cifar+mnist_fc":  ["cifar_cnn", "mnist_fc"],
    "4_mixed":         ["lenet5", "mnist_fc", "cifar_cnn", "mnist_fc"],
}

# M4: CYCLES the board must print, from the RTL simulation of mt_top (tb/mt_top, make fw-sim;
# results/m4.md). CYCLES counts from CTRL.START, so board and simulation must agree exactly.
M4_SIM = {
    ("m2", "lenet_x2"): 42864,              ("m2", "lenet_x1"): 21432,
    ("paper", "lenet_x2"): 30216,           ("paper", "lenet_x1"): 17131,
    ("ours-equal", "lenet_x2"): 15662,      ("ours-equal", "lenet_x1"): 11216,
    ("ours-dyn", "lenet_x2"): 15662,        ("ours-dyn", "lenet_x1"): 11216,
    ("ours-seq", "lenet_x2"): 22431,        ("ours-seq", "lenet_x1"): 11216,
    ("ours-equal-noov", "lenet_x2"): 27365, ("ours-equal-noov", "lenet_x1"): 17131,
}

RESULT_RE = re.compile(r"RESULT\s+(.*)")
UTIL_ROWS = {"Slice LUTs": "LUT", "Slice Registers": "FF", "Block RAM Tile": "BRAM", "DSPs": "DSP"}
BITSTREAMS = ("m2", "paper", "ours")


# --------------------------------------------------------------------------- estimates
def networks_for(workload: str) -> list[cm.Network]:
    return [cm.Network(f"t{i}_{m}", cm.MODEL_ZOO[m]()) for i, m in enumerate(WORKLOADS[workload])]


def estimate(workload: str, design: str, feed: str, shadow: bool) -> int:
    nets = networks_for(workload)
    if design == "sequential":
        return cm.run_sequential(nets, shadow)["makespan"]
    return cm.simulate(nets, design, feed, shadow)["makespan"]


# --------------------------------------------------------------------------- measured inputs
def parse_sim_logs(build: Path) -> dict[str, tuple[int, int]]:
    """tb -> (passed, failed) from the newest `make sim` logs."""
    out = {}
    for tb_dir in sorted(p for p in build.glob("*") if p.is_dir()):
        logs = list(tb_dir.glob("*.log"))
        logs = [p for p in logs if p.name != "build.log"]
        if not logs:
            continue
        passed = sum(1 for p in logs if re.search(r"^PASS ", p.read_text(errors="replace"), re.M))
        out[tb_dir.name] = (passed, len(logs) - passed)
    return out


def parse_board_logs(board: Path) -> dict[tuple[str, str], dict]:
    """(design, workload) -> {cycles, pass}; the last line wins if a run is repeated."""
    out = {}
    for p in sorted(board.glob("*.log")):
        for line in p.read_text(errors="replace").splitlines():
            m = RESULT_RE.search(line)
            if not m:
                continue
            kv = dict(tok.split("=", 1) for tok in m.group(1).split() if "=" in tok)
            try:
                out[(kv["design"], kv["workload"])] = {"cycles": int(kv["cycles"]), "pass": kv.get("pass") == "1"}
            except (KeyError, ValueError):
                print(f"analyze.py: skipping malformed line in {p.name}: {line.strip()}", file=sys.stderr)
    return out


def parse_utilization(path: Path) -> dict[str, tuple[float, float]]:
    """resource -> (used, util%) from a Vivado report_utilization table."""
    out = {}
    for line in path.read_text(errors="replace").splitlines():
        cells = [c.strip() for c in line.strip().strip("|").split("|")]
        name = cells[0].rstrip("*").strip()          # synthesis reports say "Slice LUTs*"
        if len(cells) >= 5 and name in UTIL_ROWS and UTIL_ROWS[name] not in out:
            try:
                out[UTIL_ROWS[name]] = (float(cells[1]), float(cells[-1].lstrip("<")))
            except ValueError:
                pass
    return out


def parse_wns(path: Path) -> float | None:
    lines = path.read_text(errors="replace").splitlines()
    for i, line in enumerate(lines):
        if "WNS(ns)" in line:
            for nxt in lines[i + 1:i + 4]:
                m = re.match(r"\s*(-?\d+\.\d+)", nxt)
                if m:
                    return float(m.group(1))
    return None


def parse_build_info(path: Path) -> dict[str, str]:
    """build_info.txt from fpga/build.tcl: 'key  value' per line."""
    out = {}
    for line in path.read_text(errors="replace").splitlines():
        key, _, val = line.strip().partition(" ")
        if key:
            out[key] = val.strip()
    return out


def load_vivado(viv: Path) -> dict[str, dict]:
    """design -> {LUT, FF, BRAM, DSP: (used, %), wns, fclk, commit} for each results/vivado/<design>/."""
    out = {}
    for d in sorted(p for p in viv.glob("*") if p.is_dir() and not p.name.startswith("synth_")):
        util, timing, info = d / "utilization.rpt", d / "timing.rpt", d / "build_info.txt"
        if not util.exists():
            continue
        row: dict = dict(parse_utilization(util))
        row["wns"] = parse_wns(timing) if timing.exists() else None
        bi = parse_build_info(info) if info.exists() else {}
        row["fclk"], row["commit"] = bi.get("fclk"), bi.get("commit")
        out[d.name] = row
    return out


def load_synth(viv: Path) -> dict[str, dict]:
    """tag -> utilization + wns for each results/vivado/synth_<tag>/ (out-of-context synthesis)."""
    out = {}
    for d in sorted(viv.glob("synth_*")):
        util = d / "utilization_summary.rpt"
        if util.exists():
            row: dict = dict(parse_utilization(util))
            timing = d / "timing_synth.rpt"
            row["wns"] = parse_wns(timing) if timing.exists() else None
            out[d.name[len("synth_"):]] = row
    return out


def load_presynth(root: Path) -> dict[str, dict]:
    """design -> Yosys summary.json (results/presynth/ first, then build/presynth/)."""
    import json
    out = {}
    for design in ("dnn_core",) + BITSTREAMS:
        for p in (root / "results" / "presynth" / f"{design}.json",
                  root / "build" / "presynth" / design / "summary.json"):
            if p.exists():
                out[design] = json.loads(p.read_text())
                break
    return out


def area_section(viv: dict[str, dict], est: dict[str, dict], synth: dict[str, dict]) -> list[str]:
    def used(row, k):
        return f"{row[k][0]:,.0f} ({row[k][1]:g}%)" if row and k in row else "-"

    out = ["## FPGA resources per bitstream", "",
           "MEASURED = Vivado after place and route (fpga/build.tcl). ESTIMATED = Yosys before Vivado "
           "(make presynth); only the MEASURED numbers go in the report.", "",
           "| Bitstream | MEASURED LUT | MEASURED FF | MEASURED BRAM | MEASURED DSP | MEASURED WNS (ns) | FCLK | Commit "
           "| ESTIMATED LUT | ESTIMATED BRAM36 | ESTIMATED DSP |",
           "|---|---|---|---|---|---|---|---|---|---|---|"]
    for d in BITSTREAMS:
        v, e = viv.get(d), est.get(d)
        out.append(f"| {d} | {used(v, 'LUT')} | {used(v, 'FF')} | {used(v, 'BRAM')} | {used(v, 'DSP')} | "
                   f"{fmt(v and v.get('wns'), '{:.3f}')} | {(v or {}).get('fclk') or '-'} | {(v or {}).get('commit') or '-'} | "
                   f"{fmt(e and e['lut'])} | {fmt(e and e['bram36'])} | {fmt(e and e['dsp'])} |")
    out += ["", "| Over M2 | MEASURED LUT | MEASURED FF | MEASURED BRAM | MEASURED DSP | ESTIMATED LUT |",
            "|---|---|---|---|---|---|"]
    for d in BITSTREAMS[1:]:
        cells = []
        for k in ("LUT", "FF", "BRAM", "DSP"):
            a, b = viv.get(d, {}).get(k), viv.get("m2", {}).get(k)
            cells.append(f"{a[0] - b[0]:+,.0f}" if a and b else "-")
        a, b = est.get(d), est.get("m2")
        cells.append(f"{a['lut'] - b['lut']:+,}" if a and b else "-")
        out.append(f"| {d} | " + " | ".join(cells) + " |")
    if synth:
        out += ["", "## Out-of-context synthesis (MEASURED, Vivado synth only, scripts/synth.sh)", "",
                "| Top | MEASURED LUT | MEASURED FF | MEASURED BRAM | MEASURED DSP | MEASURED WNS (ns, unplaced) |",
                "|---|---|---|---|---|---|"]
        for tag, row in synth.items():
            out.append(f"| {tag} | {used(row, 'LUT')} | {used(row, 'FF')} | {used(row, 'BRAM')} | {used(row, 'DSP')} | "
                       f"{fmt(row.get('wns'), '{:.3f}')} |")
    return out


# --------------------------------------------------------------------------- report
def fmt(v, spec="{:,}") -> str:
    return "-" if v is None else spec.format(v)


def m4_section(board: dict[tuple[str, str], dict]) -> list[str]:
    out = ["## M4 bitstreams: board vs RTL simulation", "",
           "Board CYCLES must equal the simulation exactly (both count from CTRL.START).", "",
           "| Design | Workload | MEASURED board | MEASURED RTL sim | Equal | Board check |",
           "|---|---|---|---|---|---|"]
    for (d, wl), sim_cycles in M4_SIM.items():
        meas = board.get((d, wl))
        same = "-" if not meas else ("yes" if meas["cycles"] == sim_cycles else "**NO**")
        check = "-" if not meas else ("PASS" if meas["pass"] else "**FAIL**")
        out.append(f"| {d} | {wl} | {fmt(meas and meas['cycles'])} | {sim_cycles:,} | {same} | {check} |")
    out += ["", "| Speedup, two LeNet-5 | MEASURED board | MEASURED RTL sim |", "|---|---|---|"]
    for base in ("paper", "m2"):
        b, o = board.get((base, "lenet_x2")), board.get(("ours-equal", "lenet_x2"))
        meas = f"{b['cycles'] / o['cycles']:.2f}x" if (b and o) else "-"
        sim = M4_SIM[(base, "lenet_x2")] / M4_SIM[("ours-equal", "lenet_x2")]
        out.append(f"| ours-equal vs {base} | {meas} | {sim:.2f}x |")
    return out


def build_report(root: Path) -> str:
    build, board_dir, viv = root / "build", root / "results" / "board", root / "results" / "vivado"
    sim = parse_sim_logs(build) if build.exists() else {}
    board = parse_board_logs(board_dir) if board_dir.exists() else {}
    missing = []
    out = ["# chilliTPU results", "",
           "Generated by `python3 sw/py/analyze.py`. Columns say MEASURED (board, sim, Vivado) or ",
           "ESTIMATED (cyclemodel.py, Yosys). Never compare the two without saying which is which.", ""]

    # 1. M4 bitstreams on the board vs the RTL simulation (the measured result)
    out += m4_section(board) + [""]
    if not board:
        missing.append("board logs in results/board/<design>.log (scripts/uart_log.py or xsdb fpga/jtag/<design>.tcl)")

    # 2. design-time cycle model (what justified the design; the firmware does not run these)
    out += ["## Cycle model (ESTIMATED, design time)", "",
            "cyclemodel.py, before the RTL: the per-partition feed + shadow column is the design we built, ",
            "shared feed without shadow weights is the paper-faithful baseline. The MEASURED numbers are ",
            "in the M4 table above.", "",
            "| Workload | Design | ESTIMATED shared feed, no shadow | ESTIMATED per-partition feed + shadow | ESTIMATED speedup over sequential |",
            "|---|---|---|---|---|"]
    for wl in WORKLOADS:
        base_e = estimate(wl, "sequential", "B", True)
        for d in DESIGNS:
            est_a = estimate(wl, d, "A", False)
            est_b = estimate(wl, d, "B", True)
            out.append(f"| {wl} | {d} | {est_a:,} | {est_b:,} | {base_e / est_b:.2f}x |")
    out.append("")

    # 3. FPGA resources
    vivado = load_vivado(viv) if viv.exists() else {}
    synth = load_synth(viv) if viv.exists() else {}
    out += area_section(vivado, load_presynth(root), synth) + [""]
    detail = vivado_detail.load(viv) if viv.exists() else {}
    out += vivado_detail.section(detail, board)
    if detail:
        vivado_detail.write_csv(detail, board, viv / "summary.csv")
    if not vivado:
        missing.append("Vivado builds in results/vivado/<design>/ (scripts/collect_results.sh on the PC)")

    # 4. verification
    out += ["## Verification (MEASURED, simulation)", ""]
    if sim:
        out += ["| Testbench | Tests passed | Tests failed |", "|---|---|---|"]
        out += [f"| {tb} | {p} | {f} |" for tb, (p, f) in sim.items()]
    else:
        out.append("No sim logs yet (run `make sim`).")
        missing.append("sim logs in build/<tb>/ (run make sim)")
    out.append("")

    # 5. accuracy
    acc = sorted((root / "results").glob("accuracy_*.md"))
    out += ["## Accuracy (MEASURED in software)", ""]
    out += [f"- [{p.stem}]({p.name})" for p in acc] or ["None yet (run `python3 sw/py/train.py --model lenet5`)."]
    out.append("")

    if missing:
        out += ["## Missing inputs", ""] + [f"- {m}" for m in missing] + [""]
    return "\n".join(out)


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="Build results/report.md from logs and reports.")
    ap.add_argument("--root", type=Path, default=REPO)
    ap.add_argument("--stdout", action="store_true")
    args = ap.parse_args(argv)
    text = build_report(args.root)
    if args.stdout:
        print(text)
    else:
        path = args.root / "results" / "report.md"
        path.write_text(text)
        print(f"analyze.py: wrote {path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
