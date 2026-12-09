#!/usr/bin/env bash
# collect_results.sh - copy the PC's build outputs into results/ so they can be committed and
# `make report` (sw/py/analyze.py) can read them. Run from the repo root after the builds.
#
#   fpga/build/<design>/reports/{utilization,timing}.rpt + build_info.txt -> results/vivado/<design>/
#   build/synth/<tag>/{utilization_summary,timing_synth}.rpt             -> results/vivado/synth_<tag>/
#   build/presynth/<design>/summary.json                                 -> results/presynth/<design>.json
#
# Board logs already land in results/board/ (scripts/uart_log.py, xsdb fpga/jtag/<design>.tcl).
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."

n=0
for d in fpga/build/*/; do
  design=$(basename "$d")
  [[ -f "$d/reports/utilization.rpt" ]] || continue
  mkdir -p "results/vivado/$design"
  cp "$d/reports/utilization.rpt" "results/vivado/$design/"
  [[ -f "$d/reports/timing.rpt" ]] && cp "$d/reports/timing.rpt" "results/vivado/$design/"
  [[ -f "$d/build_info.txt" ]] && cp "$d/build_info.txt" "results/vivado/$design/"
  echo "collect: $design (Vivado build)"; n=$((n + 1))
done
for d in build/synth/*/; do
  tag=$(basename "$d")
  [[ -f "$d/utilization_summary.rpt" ]] || continue
  mkdir -p "results/vivado/synth_$tag"
  cp "$d/utilization_summary.rpt" "results/vivado/synth_$tag/"
  [[ -f "$d/timing_synth.rpt" ]] && cp "$d/timing_synth.rpt" "results/vivado/synth_$tag/"
  echo "collect: synth_$tag (out-of-context synthesis)"; n=$((n + 1))
done
for d in build/presynth/*/; do
  design=$(basename "$d")
  [[ -f "$d/summary.json" ]] || continue
  mkdir -p results/presynth
  cp "$d/summary.json" "results/presynth/$design.json"
  echo "collect: presynth $design (Yosys estimate)"; n=$((n + 1))
done
echo "collect_results.sh: $n copied. Next: make report, then commit results/."
