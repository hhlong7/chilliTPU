"""Vivado detail for the report: synthesis vs implementation, critical path, power breakdown, area per
module, efficiency (throughput, GOPS, PE utilization, energy per inference) and summary.csv.

Inputs: results/vivado/<design>/{synth,impl}/*.rpt from scripts/vivado_reports.tcl (on the PC),
results/vivado/<design>/build_info.txt from fpga/build.tcl, and the board cycle counts.
Every column says MEASURED (Vivado counts and timing, board cycles) or ESTIMATED (Vivado's
vectorless power, anything derived from it, Fmax projections). Used by analyze.py.
"""
from __future__ import annotations

import csv
import re
from pathlib import Path

BITSTREAMS = ("m2", "paper", "ours")
BOARD_DESIGN = {"m2": "m2", "paper": "paper", "ours": "ours-equal"}   # RESULT design= per bitstream
STAGES = ("synth", "impl")
PES = 144                                                           # 12 x 12 array
# LeNet-5 MACs per inference: sum of M*K*N over its 5 layers (vectors/net_lenet5/*/meta.txt):
# conv1 576*25*6 + conv2 64*150*16 + fc1 256*120 + fc2 120*84 + fc3 84*10.
LENET_MACS = 86_400 + 153_600 + 30_720 + 10_080 + 840               # 281,640
UTIL_ROWS = {"Slice LUTs": "LUT", "Slice Registers": "FF", "Block RAM Tile": "BRAM", "DSPs": "DSP",
             "Slice": "SLICE", "LUT as Memory": "LUTRAM"}
POWER_ROWS = {"Total On-Chip Power (W)": "total", "Dynamic (W)": "dynamic", "Device Static (W)": "static",
              "Clocks": "clocks", "Slice Logic": "logic", "Signals": "signals", "Block RAM": "bram",
              "DSPs": "dsp", "I/O": "io", "PS7": "ps7", "Confidence Level": "confidence"}
NUM = r"-?\d+(?:\.\d+)?"


def _cells(line: str) -> list[str]:
    return [c.strip() for c in line.strip().strip("|").split("|")]


# ----------------------------------------------------------------------------- parsers
def parse_utilization(path: Path) -> dict[str, tuple[float, float]]:
    """resource -> (used, util %); first occurrence of each row (the summary tables)."""
    out: dict[str, tuple[float, float]] = {}
    for line in path.read_text(errors="replace").splitlines():
        c = _cells(line)
        name = c[0].rstrip("*").strip()
        if len(c) >= 5 and name in UTIL_ROWS and UTIL_ROWS[name] not in out:
            try:
                out[UTIL_ROWS[name]] = (float(c[1]), float(c[-1].lstrip("<")))
            except ValueError:
                pass
    return out


def parse_timing_summary(path: Path) -> dict[str, float]:
    """Design Timing Summary: WNS TNS fail total WHS THS fail total WPWS TPWS fail total."""
    lines = path.read_text(errors="replace").splitlines()
    keys = ("wns", "tns", "tns_fail", "tns_total", "whs", "ths", "ths_fail", "ths_total", "wpws")
    for i, line in enumerate(lines):
        if "WNS(ns)" in line and "WHS(ns)" in line:
            for nxt in lines[i + 1:i + 5]:
                vals = re.findall(NUM, nxt)
                if len(vals) >= len(keys):
                    return {k: float(v) for k, v in zip(keys, vals)}
    return {}


def parse_critical_path(path: Path) -> dict[str, float | str]:
    """The first (worst) setup path: slack, requirement, data path delay split, logic levels."""
    out: dict[str, float | str] = {}
    pats = {
        "slack": rf"Slack(?: \(\w+\))?\s*:\s*({NUM})ns",
        "source": r"Source:\s+(\S+)",
        "destination": r"Destination:\s+(\S+)",
        "requirement": rf"Requirement:\s+({NUM})ns",
        "delay": rf"Data Path Delay:\s+({NUM})ns",
        "logic_pct": rf"\(logic {NUM}ns \(({NUM})%\)",
        "levels": r"Logic Levels:\s+(\d+)",
        "level_cells": r"Logic Levels:\s+\d+\s+\(([^)]*)\)",
    }
    for line in path.read_text(errors="replace").splitlines():
        for k, p in pats.items():
            if k in out:
                continue
            m = re.search(p, line)
            if m:
                v = m.group(1)
                out[k] = v if k in ("source", "destination", "level_cells") else float(v)
        if "levels" in out and "delay" in out and "slack" in out:
            break
    return out


def parse_power(path: Path) -> dict[str, float | str]:
    """report_power summary + on-chip components: W per row, plus the confidence level."""
    out: dict[str, float | str] = {}
    for line in path.read_text(errors="replace").splitlines():
        c = _cells(line)
        if len(c) < 2 or c[0] not in POWER_ROWS or POWER_ROWS[c[0]] in out:
            continue
        key = POWER_ROWS[c[0]]
        if key == "confidence":
            out[key] = c[1]
            continue
        m = re.match(NUM, c[1])
        if m:
            out[key] = float(m.group(0))
    return out


def _base_module(name: str) -> str:
    """mt_core__parameterized0 -> mt_core; m2_bd_dut_0_0_mt_top_wrap -> mt_top_wrap."""
    name = re.sub(r"^\w+?_bd_\w+?_\d+_\d+_", "", name)
    name = re.sub(r"_\d+$", "", name)          # Vivado numbers each copy: out_slice_0 -> out_slice
    return re.sub(r"__parameterized\d+$", "", name)


def parse_hier(path: Path, value_cols: dict[str, str]) -> list[dict]:
    """Rows of a hierarchical table: {instance, module, depth, <key>: float...}."""
    rows, header = [], None
    for line in path.read_text(errors="replace").splitlines():
        if not line.startswith("|"):
            continue
        raw = line.strip().strip("|").split("|")
        cells = [c.strip() for c in raw]
        if header is None:
            if "Instance" in cells or "Name" in cells:
                header = cells
            continue
        if len(cells) != len(header):
            continue
        rec: dict = {"instance": cells[0], "depth": (len(raw[0]) - len(raw[0].lstrip(" "))) // 2}
        mod_col = "Module" if "Module" in header else None
        rec["module"] = _base_module(cells[header.index(mod_col)]) if mod_col else ""
        for col, key in value_cols.items():
            if col in header:
                m = re.match(NUM, cells[header.index(col)])
                rec[key] = float(m.group(0)) if m else 0.0
        rows.append(rec)
    return rows


CORE_RE = re.compile(r"^(mt_core|dnn_core)$")
HIER_UTIL = {"Total LUTs": "LUT", "FFs": "FF", "RAMB36": "RAMB36", "RAMB18": "RAMB18", "DSP Blocks": "DSP"}


def core_modules(util_hier: Path, power_hier: Path | None) -> list[dict]:
    """The core's total and its direct children, grouped by module (instances counted), with power."""
    rows = parse_hier(util_hier, HIER_UTIL)
    power = {}
    if power_hier and power_hier.exists():
        for r in parse_hier(power_hier, {"Power (W)": "W"}):
            power[r["instance"]] = r.get("W")
    start = next((i for i, r in enumerate(rows) if CORE_RE.match(r["module"])), None)
    if start is None:
        return []
    core = rows[start]
    kids = []
    for r in rows[start + 1:]:
        if r["depth"] <= core["depth"]:
            break
        kids.append(r)
    child_depth = min((r["depth"] for r in kids), default=None)
    groups: dict[str, dict] = {}
    for r in (r for r in kids if r["depth"] == child_depth):
        name = r["module"] or r["instance"]
        if r["instance"].startswith("("):                    # the core's own cells, no submodule
            name = f"{core['module']} own logic"
        g = groups.setdefault(name, {"module": name, "n": 0,
                                                            **{k: 0.0 for k in HIER_UTIL.values()}, "W": None})
        g["n"] += 1
        for k in HIER_UTIL.values():
            g[k] += r.get(k, 0.0)
        if power.get(r["instance"]) is not None:
            g["W"] = (g["W"] or 0.0) + power[r["instance"]]
    total = {"module": f"{core['module']} (total)", "n": 1, **{k: core.get(k, 0.0) for k in HIER_UTIL.values()},
             "W": power.get(core["instance"])}
    listed = sorted(groups.values(), key=lambda g: -g["LUT"])
    rest = {k: total[k] - sum(g[k] for g in listed) for k in HIER_UTIL.values()}
    # Vivado leaves some cells unattributed (here: the tenants' buffer BRAMs). Children can also add
    # up to slightly more LUTs than their parent (shared LUTs counted per child): no negative counts.
    rest = {k: (v if v > 0.5 else None) for k, v in rest.items()}
    if any(v is not None for v in rest.values()):
        listed.append({"module": "not attributed to a submodule (total - rows above)", "n": "-", **rest, "W": None})
    return [total] + listed


# ----------------------------------------------------------------------------- loading
def fclk_mhz(build_info: Path) -> float | None:
    if not build_info.exists():
        return None
    m = re.search(rf"fclk\s+({NUM})\s*MHz", build_info.read_text())
    return float(m.group(1)) if m else None


def load(viv: Path) -> dict[str, dict]:
    """design -> {fclk, synth: {...}, impl: {...}} for each results/vivado/<design>/ with stage reports."""
    out = {}
    for design in BITSTREAMS:
        d = viv / design
        stages = {}
        for st in STAGES:
            sd = d / st
            if not (sd / "utilization.rpt").exists():
                continue
            row: dict = {"util": parse_utilization(sd / "utilization.rpt")}
            for name, fn, key in (("timing_summary.rpt", parse_timing_summary, "timing"),
                                  ("power.rpt", parse_power, "power")):
                row[key] = fn(sd / name) if (sd / name).exists() else {}
            cp = sd / "critical_paths.rpt"
            row["path"] = parse_critical_path(cp if cp.exists() else sd / "timing_summary.rpt") \
                if (cp.exists() or (sd / "timing_summary.rpt").exists()) else {}
            if (sd / "utilization_hier.rpt").exists():
                row["modules"] = core_modules(sd / "utilization_hier.rpt", sd / "power_hier.rpt")
            stages[st] = row
        if stages:
            out[design] = {"fclk": fclk_mhz(d / "build_info.txt"), **stages}
    return out


# ----------------------------------------------------------------------------- derived
def fmax_mhz(fclk: float | None, wns: float | None) -> float | None:
    """Setup-limited estimate: 1 / (period - WNS)."""
    if not fclk or wns is None:
        return None
    period = 1000.0 / fclk - wns
    return 1000.0 / period if period > 0 else None


def efficiency(cycles: int | None, fclk: float | None, power: dict, luts: float | None,
               networks: int = 2) -> dict[str, float]:
    """Two LeNet-5 at once (batch 1 each): time, throughput, GOPS, PE utilization, energy."""
    if not cycles or not fclk:
        return {}
    t = cycles / (fclk * 1e6)                                   # seconds
    macs = networks * LENET_MACS
    out = {"time_us": t * 1e6, "inf_per_s": networks / t, "gops": 2 * macs / t / 1e9,
           "pe_util": macs / (cycles * PES), "macs_per_cycle": macs / cycles}
    if luts:
        out["gops_per_klut"] = out["gops"] / (luts / 1000)
    pl = (power.get("dynamic", 0) - power.get("ps7", 0)) if "dynamic" in power and "ps7" in power else None
    if "total" in power:
        out["uj_per_inf_total"] = power["total"] * t / networks * 1e6
    if pl is not None and pl > 0:
        out["pl_dyn_w"] = pl
        out["uj_per_inf_pl"] = pl * t / networks * 1e6
        out["gops_per_w_pl"] = out["gops"] / pl
    return out


# ----------------------------------------------------------------------------- report
def _f(v, spec="{:,.3f}") -> str:
    return "-" if v is None else spec.format(v)


def _u(util: dict, k: str) -> str:
    return f"{util[k][0]:,.0f} ({util[k][1]:g}%)" if k in util else "-"


def section(det: dict[str, dict], board: dict[tuple[str, str], dict]) -> list[str]:
    if not det:
        return ["## Vivado detail", "",
                "No stage reports yet: on the PC run `vivado -mode batch -source scripts/vivado_reports.tcl "
                "-tclargs m2 paper ours`, commit results/vivado, then `make report`.", ""]
    out = ["## Vivado detail: synthesis vs implementation", "",
           "MEASURED = Vivado's counts and static timing analysis. Synthesis timing has no placement or routing "
           "(an optimistic preview); implementation is after routing. Fmax is ESTIMATED: 1 / (period - WNS). "
           "WPWS = worst pulse width slack (clock/BRAM/DSP minimum pulse widths).", "",
           "| Design | Stage | MEASURED LUT | MEASURED FF | MEASURED BRAM | MEASURED DSP | MEASURED slices "
           "| MEASURED WNS (ns) | MEASURED TNS (ns) | MEASURED WHS (ns) | MEASURED THS (ns) | MEASURED WPWS (ns) "
           "| ESTIMATED Fmax (MHz) |",
           "|---|---|---|---|---|---|---|---|---|---|---|---|---|"]
    for d, row in det.items():
        for st in STAGES:
            if st not in row:
                continue
            u, t = row[st]["util"], row[st]["timing"]
            out.append(f"| {d} | {st} | {_u(u, 'LUT')} | {_u(u, 'FF')} | {_u(u, 'BRAM')} | {_u(u, 'DSP')} | "
                       f"{_u(u, 'SLICE')} | {_f(t.get('wns'))} | {_f(t.get('tns'))} | {_f(t.get('whs'))} | "
                       f"{_f(t.get('ths'))} | {_f(t.get('wpws'))} | {_f(fmax_mhz(row['fclk'], t.get('wns')), '{:.1f}')} |")

    out += ["", "### Critical path (worst setup path after implementation)", "",
            "| Design | MEASURED slack (ns) | MEASURED requirement (ns) | MEASURED data path delay (ns) "
            "| MEASURED logic share | MEASURED logic levels | Cells on the path | Source -> destination |",
            "|---|---|---|---|---|---|---|---|"]
    for d, row in det.items():
        p = row.get("impl", {}).get("path", {})
        if p:
            short = lambda n: re.sub(r"^\w+_bd_i/(dut_0/inst/u_mt_top/(g_\w+\.)?)?", "", n or "?")
            ends = f"`{short(p.get('source'))}` -> `{short(p.get('destination'))}`"
            out.append(f"| {d} | {_f(p.get('slack'))} | {_f(p.get('requirement'))} | {_f(p.get('delay'))} | "
                       f"{_f(p.get('logic_pct'), '{:.0f}%')} | {_f(p.get('levels'), '{:.0f}')} | "
                       f"{p.get('level_cells', '-')} | {ends} |")

    out += ["", "### Power after implementation (ESTIMATED, vectorless, at the build's FCLK)", "",
            "PS7 is the ARM side, present in every design. PL dynamic = dynamic - PS7: what the accelerator adds.", "",
            "| Design | ESTIMATED total (W) | ESTIMATED static (W) | ESTIMATED dynamic (W) | ESTIMATED PS7 (W) "
            "| ESTIMATED PL dynamic (W) | ESTIMATED clocks (W) | ESTIMATED signals (W) | ESTIMATED logic (W) "
            "| ESTIMATED BRAM (W) | ESTIMATED DSP (W) | Confidence |",
            "|---|---|---|---|---|---|---|---|---|---|---|---|"]
    for d, row in det.items():
        pw = row.get("impl", {}).get("power", {})
        if pw:
            pl = pw["dynamic"] - pw["ps7"] if "dynamic" in pw and "ps7" in pw else None
            out.append(f"| {d} | " + " | ".join(_f(pw.get(k)) for k in ("total", "static", "dynamic", "ps7"))
                       + f" | {_f(pl)} | " + " | ".join(_f(pw.get(k)) for k in ("clocks", "signals", "logic", "bram", "dsp"))
                       + f" | {pw.get('confidence', '-')} |")

    for d, row in det.items():
        mods = row.get("impl", {}).get("modules")
        if not mods:
            continue
        out += ["", f"### Area and power per module: {d} core (after implementation)", "",
                "| Module | Instances | MEASURED LUT | MEASURED FF | MEASURED RAMB36 | MEASURED RAMB18 | MEASURED DSP "
                "| ESTIMATED power (W) |", "|---|---|---|---|---|---|---|---|"]
        for g in mods:
            out.append(f"| {g['module']} | {g['n']} | {_f(g['LUT'], '{:,.0f}')} | {_f(g['FF'], '{:,.0f}')} | "
                       f"{_f(g['RAMB36'], '{:g}')} | {_f(g['RAMB18'], '{:g}')} | {_f(g['DSP'], '{:g}')} | {_f(g.get('W'))} |")

    out += ["", "### Efficiency: two LeNet-5 at once, batch 1 each", "",
            f"Cycles are MEASURED on the board; LeNet-5 = {LENET_MACS:,} MACs per inference, 1 MAC = 2 ops. "
            f"Peak = {PES} PEs x 2 ops x FCLK. PE utilization = MACs / (cycles x {PES}). Energy and GOPS/W use "
            "the ESTIMATED power above.", "",
            "| Design | MEASURED cycles | MEASURED time (us) | MEASURED inferences/s | MEASURED GOPS "
            "| MEASURED MACs/cycle | MEASURED PE utilization | MEASURED GOPS per kLUT | ESTIMATED uJ/inference (total) "
            "| ESTIMATED uJ/inference (PL dynamic) | ESTIMATED GOPS/W (PL dynamic) |",
            "|---|---|---|---|---|---|---|---|---|---|---|"]
    for d, row in det.items():
        b = board.get((BOARD_DESIGN[d], "lenet_x2"))
        luts = row.get("impl", {}).get("util", {}).get("LUT", (None,))[0]
        e = efficiency(b and b["cycles"], row["fclk"], row.get("impl", {}).get("power", {}), luts)
        if not e:
            continue
        out.append(f"| {d} | {b['cycles']:,} | {e['time_us']:,.1f} | {e['inf_per_s']:,.0f} | {e['gops']:.3f} | "
                   f"{e['macs_per_cycle']:.1f} | {e['pe_util']:.1%} | {_f(e.get('gops_per_klut'), '{:.4f}')} | "
                   f"{_f(e.get('uj_per_inf_total'), '{:.1f}')} | {_f(e.get('uj_per_inf_pl'), '{:.2f}')} | "
                   f"{_f(e.get('gops_per_w_pl'), '{:.2f}')} |")
    peak = [row["fclk"] for row in det.values() if row.get("fclk")]
    if peak:
        out.append(f"\nPeak at {peak[0]:g} MHz: {PES * 2 * peak[0] / 1000:.2f} GOPS.")
    return out + [""]


def write_csv(det: dict[str, dict], board: dict[tuple[str, str], dict], path: Path) -> None:
    """One row per design and stage, for charts (results/vivado/summary.csv)."""
    cols = ["design", "stage", "fclk_mhz", "lut", "lut_pct", "ff", "ff_pct", "bram", "bram_pct", "dsp", "dsp_pct",
            "slices", "slices_pct", "wns_ns", "tns_ns", "whs_ns", "ths_ns", "wpws_ns", "fmax_est_mhz",
            "crit_levels", "crit_delay_ns", "power_total_w", "power_static_w", "power_dynamic_w", "power_ps7_w",
            "power_pl_dynamic_w", "board_cycles_lenet_x2", "time_us", "gops", "pe_util", "uj_per_inf_total",
            "uj_per_inf_pl", "gops_per_w_pl"]
    rows = []
    for d, row in det.items():
        b = board.get((BOARD_DESIGN[d], "lenet_x2"))
        for st in STAGES:
            if st not in row:
                continue
            s = row[st]
            u, t, pw, p = s["util"], s["timing"], s.get("power", {}), s.get("path", {})
            pl = pw["dynamic"] - pw["ps7"] if "dynamic" in pw and "ps7" in pw else None
            e = efficiency(b and b["cycles"], row["fclk"], pw, u.get("LUT", (None,))[0]) if st == "impl" else {}
            r = {"design": d, "stage": st, "fclk_mhz": row["fclk"],
                 "wns_ns": t.get("wns"), "tns_ns": t.get("tns"), "whs_ns": t.get("whs"), "ths_ns": t.get("ths"),
                 "wpws_ns": t.get("wpws"), "fmax_est_mhz": fmax_mhz(row["fclk"], t.get("wns")),
                 "crit_levels": p.get("levels"), "crit_delay_ns": p.get("delay"),
                 "power_total_w": pw.get("total"), "power_static_w": pw.get("static"),
                 "power_dynamic_w": pw.get("dynamic"), "power_ps7_w": pw.get("ps7"), "power_pl_dynamic_w": pl,
                 "board_cycles_lenet_x2": b["cycles"] if (b and st == "impl") else None,
                 "time_us": e.get("time_us"), "gops": e.get("gops"), "pe_util": e.get("pe_util"),
                 "uj_per_inf_total": e.get("uj_per_inf_total"), "uj_per_inf_pl": e.get("uj_per_inf_pl"),
                 "gops_per_w_pl": e.get("gops_per_w_pl")}
            for k, key in (("lut", "LUT"), ("ff", "FF"), ("bram", "BRAM"), ("dsp", "DSP"), ("slices", "SLICE")):
                if key in u:
                    r[k], r[k + "_pct"] = u[key]
            rows.append(r)
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=cols)
        w.writeheader()
        for r in rows:
            w.writerow({k: ("" if r.get(k) is None else round(r[k], 4) if isinstance(r[k], float) else r[k])
                        for k in cols})
