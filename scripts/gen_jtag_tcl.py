"""Turn a fw-sim bus recording into an xsdb script: the JTAG fallback for the board run.

If Vitis blocks the board run, the firmware's register sequence can be driven over JTAG
instead. `make fw-sim VARIANT=v` writes build/fw_sim_<v>/bus.txt (format in
fw/sim/fw_host.cpp), and this script turns it into Tcl for xsdb that programs the normal
bitstream, starts the PS with fpga/build/<design>/ps7_init.tcl, and then replays every write
with `mwr`, checks every read with `mrd` against the value the RTL returned in simulation,
waits on STATUS.DONE where the firmware polled, and prints the firmware's RESULT lines with
pass= set from its own checks. The output also goes to results/board/<design>.log, the same
place the UART logger writes, so `make report` reads it.

Why xsdb and not Vivado's JTAG-to-AXI Master: the PL clock and the PS-PL level shifters come
from the PS, so the PS has to be started by xsdb anyway; xsdb then reaches 0x4000_0000 through
the PS like the firmware does, with the same bitstream and no extra IP.

Usage (from the repo root; `make jtag-tcl` does all three designs):
    python3 scripts/gen_jtag_tcl.py build/fw_sim_2/bus.txt fpga/jtag/ours.tcl --design ours
    python3 scripts/gen_jtag_tcl.py build/fw_sim_2/bus.txt fpga/jtag/ours_short.tcl --results 2

--results N stops after the firmware's N-th RESULT line (ours: 2 = mode 2 equal, two and one
LeNet-5), for a shorter board run.
"""
from __future__ import annotations

import argparse
import subprocess
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
BASE = 0x4000_0000
SECONDS_PER_ACCESS = 0.002       # rough xsdb cost of one mwr/mrd over JTAG (a guess until the board)

PROLOGUE = r"""
set ::BASE {base}
set ::design {design}
set ::repo [file normalize [file join [file dirname [info script]] .. ..]]

# ---------------------------------------------------------------- board setup (as fw/vitis/run.tcl)
proc board_setup {{}} {{
  set dir [file join $::repo fpga build $::design]
  foreach f [list $::design.bit ps7_init.tcl] {{
    if {{![file exists [file join $dir $f]]}} {{
      error "$dir/$f not found: run `vivado -mode batch -source fpga/build.tcl -tclargs $::design` first"
    }}
  }}
  connect
  targets -set -nocase -filter {{name =~ "APU*"}}
  rst -system
  after 1000
  fpga -file [file join $dir $::design.bit]
  source [file join $dir ps7_init.tcl]
  ps7_init
  ps7_post_config
  targets -set -nocase -filter {{name =~ "*A9*#0"}}
  catch {{stop}}
}}

# ---------------------------------------------------------------- helpers
set ::bad 0
set ::bad_total 0
set ::t0 [clock seconds]
set ::log ""

proc say {{text}} {{
  puts $text
  if {{$::log ne ""}} {{ puts $::log $text; flush $::log }}
}}

proc w {{ofs data}} {{ mwr -force [expr {{$::BASE + "0x$ofs"}}] "0x$data" }}

proc rd {{ofs}} {{ return [expr {{[lindex [mrd -force -value [expr {{$::BASE + "0x$ofs"}}]] 0] & 0xFFFFFFFF}}] }}

# read and compare with the value the RTL returned in simulation (only the mask bits)
proc r {{ofs exp {{mask FFFFFFFF}}}} {{
  set got [rd $ofs]
  if {{($got & "0x$mask") != ("0x$exp" & "0x$mask")}} {{
    incr ::bad
    if {{[incr ::bad_total] <= 10}} {{ say [format "MISMATCH read 0x%s = %08x, expected %s" $ofs $got $exp] }}
  }}
}}

# the firmware polled here: read until (value & mask) != 0
proc p {{ofs mask}} {{
  for {{set i 0}} {{$i < 100000}} {{incr i}} {{
    if {{[rd $ofs] & "0x$mask"}} return
  }}
  error "timeout polling 0x$ofs for mask $mask"
}}

# a line the firmware printed; RESULT lines get pass=0 if a read since the last one mismatched
proc m {{text}} {{
  if {{[string match "RESULT *" $text]}} {{
    if {{$::bad}} {{ regsub {{pass=1}} $text {{pass=0}} text }}
    set ::bad 0
  }}
  say $text
}}

proc done {{variant}} {{
  set s [expr {{[clock seconds] - $::t0}}]
  if {{$::bad_total}} {{
    say "FAIL board variant=$variant failures=$::bad_total (jtag, ${{s}} s)"
  }} else {{
    say "PASS board variant=$variant failures=0 (jtag, ${{s}} s)"
  }}
  if {{$::log ne ""}} {{ close $::log }}
}}

# ---------------------------------------------------------------- start
# scripts/jtag_stub/ sets ::jtag_stub to run this file with plain tclsh (no board, no log)
if {{![info exists ::jtag_stub]}} {{
  board_setup
  file mkdir [file join $::repo results board]
  set path [file join $::repo results board $::design.log]
  set ::log [open $path w]
  puts $::log "# {design} over JTAG (xsdb, fpga/jtag/{name}), recorded at commit {commit}"
  puts "log: $path"
}}

# ---------------------------------------------------------------- the recorded sequence
"""


def git_commit() -> str:
    try:
        return subprocess.run(["git", "-C", str(REPO), "rev-parse", "--short", "HEAD"],
                              capture_output=True, text=True, check=True).stdout.strip()
    except (OSError, subprocess.CalledProcessError):
        return "unknown"


def tcl_quote(text: str) -> str:
    """A Tcl word that prints `text` as is (no substitution)."""
    if any(c in text for c in "{}\\"):
        return '"' + "".join("\\" + c if c in '[]$"\\{}' else c for c in text) + '"'
    return "{" + text + "}"


def convert(lines: list[str], results: int | None) -> tuple[list[str], int, int]:
    """Recording lines -> Tcl command lines. Returns (commands, accesses, variant)."""
    out: list[str] = []
    accesses = 0
    seen_results = 0
    variant = -1
    for n, raw in enumerate(lines, 1):
        line = raw.rstrip("\n")
        if not line.strip():
            continue
        kind, _, rest = line.partition(" ")
        if kind == "M":
            if rest.startswith("variant "):
                variant = int(rest.split()[1])
            if rest.startswith(("PASS board", "FAIL board")):
                continue                     # done() prints the JTAG run's own verdict
            out.append(f"m {tcl_quote(rest)}")
            if rest.startswith("RESULT "):
                seen_results += 1
                if results is not None and seen_results >= results:
                    break
            continue
        parts = rest.split()
        if kind not in ("W", "R", "P") or not (len(parts) == 2 or (kind == "R" and len(parts) == 3)):
            raise ValueError(f"line {n}: expected 'W|P <addr> <hex>', 'R <addr> <hex> [<mask>]' or 'M <text>', "
                             f"got {line!r}")
        for word in parts:
            int(word, 16)                    # all hex
        out.append(" ".join([kind.lower(), *parts]))
        accesses += 1
    if results is not None and seen_results < results:
        raise ValueError(f"the recording has only {seen_results} RESULT lines, --results {results} asked for more")
    return out, accesses, variant


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("recording", type=Path, help="build/fw_sim_<v>/bus.txt from make fw-sim")
    ap.add_argument("out", type=Path, help="Tcl file to write, e.g. fpga/jtag/ours.tcl")
    ap.add_argument("--design", help="m2, paper or ours (for messages; default: from the recorded variant)")
    ap.add_argument("--results", type=int, help="stop after the N-th RESULT line")
    args = ap.parse_args(argv)
    try:
        cmds, accesses, variant = convert(args.recording.read_text().splitlines(), args.results)
    except (OSError, ValueError) as e:
        print(f"gen_jtag_tcl.py: {e}", file=sys.stderr)
        return 2
    design = args.design or {0: "m2", 1: "paper", 2: "ours"}.get(variant, "mt_top")
    minutes = accesses * SECONDS_PER_ACCESS / 60
    commit = git_commit()
    header = [
        f"# {args.out.name} - generated by scripts/gen_jtag_tcl.py from {args.recording} (commit {commit}).",
        "# Do not edit: regenerate with `make jtag-tcl`.",
        "#",
        "# Board on USB (JTAG), Vivado build done (fpga/build/<design>/ has the .bit and ps7_init.tcl).",
        "# From the repo root:",
        f"#   xsdb fpga/jtag/{args.out.name}",
        f"# {accesses} bus accesses, about {minutes:.0f} min. Expected: the RESULT lines of `make fw-sim`",
        f"# (CYCLES does not depend on the bus) and a final PASS board line; log in results/board/{design}.log.",
    ]
    args.out.parent.mkdir(parents=True, exist_ok=True)
    body = PROLOGUE.format(base=f"0x{BASE:08X}", design=design, name=args.out.name, commit=commit)
    args.out.write_text("\n".join(header) + "\n" + body + "\n".join(cmds) + f"\ndone {variant}\n")
    print(f"gen_jtag_tcl.py: {args.out}: {accesses} accesses (about {minutes:.0f} min over JTAG)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
