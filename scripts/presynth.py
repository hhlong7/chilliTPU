"""ESTIMATED FPGA resources on the Mac (no Vivado): sv2v + Yosys synth_xilinx for the xc7z020.

Usage (from the repo root; `make presynth` runs all four designs):
    python3 scripts/presynth.py mt_top VARIANT=2 --name ours
    python3 scripts/presynth.py dnn_core --name dnn_core

What it is for: finding, a day before Vivado, a memory that does not become BRAM, multipliers
that do not become DSPs, latches, or a design that does not fit. Vivado is the real number.

Arrays: keep register arrays out of reset blocks when nothing reads an entry before it is
written (mt_top's layer list, out_slice's table). A reset forces flip-flops in any tool, and
here sv2v also flattens the array into one long vector that Yosys maps as barrel shifters: the
ours estimate was 124k LUTs that way and 25k without (the arrays become LUT-RAM).

Output: build/presynth/<name>/summary.json and a printed line per resource.
Exit code: 0 fits, 1 does not fit or has latches, 2 tool error.
"""
from __future__ import annotations

import argparse
import json
import math
import re
import shutil
import subprocess
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
# xc7z020clg400-1
CAPACITY = {"lut": 53200, "ff": 106400, "bram36": 140, "dsp": 220}


def rtl_files(top: str) -> list[str]:
    files_f = REPO / "tb" / top / "files.f"
    if not files_f.exists():
        raise SystemExit(f"presynth.py: no tb/{top}/files.f")
    out = []
    for line in files_f.read_text().splitlines():
        line = line.split("//")[0].strip()
        if line.startswith("rtl/"):
            out.append(line)
    return out


def yosys_script(top: str, generics: list[str], design_v: Path, out: Path) -> str:
    chparam = "".join(f"chparam -set {k} {v} {top}; " for k, v in (g.split("=", 1) for g in generics))
    return (f"read_verilog {design_v}; {chparam}"
            f"synth_xilinx -family xc7 -top {top}; "
            f"tee -q -o {out / 'stat.txt'} stat")


def parse_stat(text: str) -> dict:
    """Cell counts of the whole design. Yosys keeps the hierarchy, so `stat` prints each module
    once (not per instance) and then a 'design hierarchy' section with the real totals."""
    if "=== design hierarchy ===" in text:
        text = text.split("=== design hierarchy ===", 1)[1]
    cells: dict[str, int] = {}
    for n, cell in re.findall(r"^\s+(\d+)\s+(\S+)$", text, re.M):
        cells[cell] = cells.get(cell, 0) + int(n)
    count = lambda pat: sum(n for c, n in cells.items() if re.fullmatch(pat, c))
    return {"lut": count(r"LUT\d"), "ff": count(r"FD\w+"), "ramb36": count(r"RAMB36E1"),
            "ramb18": count(r"RAMB18E1"), "lutram": count(r"RAM\d+[MSX]\w*"), "dsp": count(r"DSP48E1"),
            "latches": count(r"LD\w+|\$_DLATCH\w*")}


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("top")
    ap.add_argument("generics", nargs="*", help="NAME=VALUE parameters of the top")
    ap.add_argument("--name", help="output folder name (default: top plus generics)")
    args = ap.parse_args(argv)
    for tool in ("sv2v", "yosys"):
        if not shutil.which(tool):
            print(f"presynth.py: {tool} not found (brew install {tool})", file=sys.stderr)
            return 2
    name = args.name or "_".join([args.top] + [g.replace("=", "") for g in args.generics])
    out = REPO / "build" / "presynth" / name
    out.mkdir(parents=True, exist_ok=True)
    design_v = out / "design.v"
    files = rtl_files(args.top)
    conv = subprocess.run(["sv2v", f"--top={args.top}", *files, "-w", str(design_v)],
                          cwd=REPO, capture_output=True, text=True)
    if conv.returncode:
        print(f"presynth.py: sv2v failed:\n{conv.stderr}", file=sys.stderr)
        return 2
    log = out / "yosys.log"
    run = subprocess.run(["yosys", "-q", "-l", str(log), "-p",
                          yosys_script(args.top, args.generics, design_v, out)],
                         cwd=REPO, capture_output=True, text=True)
    if run.returncode:
        print(f"presynth.py: yosys failed, see {log}\n{run.stderr[-2000:]}", file=sys.stderr)
        return 2
    res = parse_stat((out / "stat.txt").read_text())
    res.update(design=name, top=args.top, generics=args.generics,
               bram36=res["ramb36"] + math.ceil(res["ramb18"] / 2), source="ESTIMATED (Yosys)")
    (out / "summary.json").write_text(json.dumps(res, indent=2) + "\n")

    use = {"lut": res["lut"], "ff": res["ff"], "bram36": res["bram36"], "dsp": res["dsp"]}
    over = [k for k, v in use.items() if v > CAPACITY[k]]
    print(f"presynth {name}: " + ", ".join(f"{k.upper()} {v:,}/{CAPACITY[k]:,} ({100 * v / CAPACITY[k]:.0f}%)"
                                           for k, v in use.items())
          + f", LUTRAM {res['lutram']}, latches {res['latches']}")
    if res["latches"]:
        print(f"presynth {name}: FAIL {res['latches']} latches (see {log})")
    if over:
        print(f"presynth {name}: FAIL does not fit: {', '.join(over)}")
    return 1 if (over or res["latches"]) else 0


if __name__ == "__main__":
    sys.exit(main())
