#!/usr/bin/env bash
# Out-of-context Vivado synthesis of one top (any module with tb/<top>/files.f), or all of them.
set -euo pipefail

usage() {
  echo "Usage: bash scripts/synth.sh [all|pe|systolic_array|dnn_core|mt_core|mt_top] [generics]"
  echo "Defaults to all (pe systolic_array dnn_core mt_core). Outputs: build/synth/<top>[_generics]/"
  echo "Generics example: bash scripts/synth.sh mt_top VARIANT=2"
  echo "Overrides: VIVADO, FPGA_PART (xc7z020clg400-1), CLK_PERIOD_NS (10 = 100 MHz; 8 = 125 MHz)."
}

if (( $# > 2 )); then usage >&2; exit 2; fi
generics="${2:-}"
case "${1:-all}" in
  all|pe|systolic_array|dnn_core|mt_core|mt_top) target="${1:-all}" ;;
  -h|--help) usage; exit 0 ;;
  *) usage >&2; exit 2 ;;
esac

vivado="${VIVADO:-vivado}"
if [[ -z "${VIVADO:-}" ]] && ! command -v "$vivado" >/dev/null 2>&1; then
  # Standard Windows installations, including this project's MSYS2 setup.
  candidates=()
  if [[ -n "${XILINX_VIVADO:-}" ]]; then
    xilinx_dir="$XILINX_VIVADO"
    if command -v cygpath >/dev/null 2>&1; then xilinx_dir="$(cygpath -u "$xilinx_dir")"; fi
    candidates+=("$xilinx_dir/bin/vivado" "$xilinx_dir/bin/vivado.bat")
  fi
  candidates+=(/c/AMDDesignTools/*/Vivado/bin/vivado.bat /c/Xilinx/Vivado/*/bin/vivado.bat)
  for candidate in "${candidates[@]}"; do
    if [[ -f "$candidate" ]]; then vivado="$candidate"; break; fi
  done
fi
# MSYS2 can launch .bat files even though command -v does not mark them executable.
if ! command -v "$vivado" >/dev/null 2>&1 && [[ ! -f "$vivado" ]]; then
  echo "ERROR: Vivado not found. Set VIVADO to vivado or vivado.bat, or use a Vivado terminal." >&2
  exit 127
fi

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
cd -- "$repo_root"
mkdir -p build/synth
echo "== Synthesizing $target with Vivado (log: build/synth/console.log)"
if ! "$vivado" -mode batch -nojournal -notrace -log build/synth/vivado.log \
    -source scripts/synth.tcl -tclargs "$target" "${FPGA_PART:-xc7z020clg400-1}" \
    "${CLK_PERIOD_NS:-10}" "$generics" > build/synth/console.log 2>&1; then
  tail -n 30 build/synth/console.log >&2
  echo "FAIL synthesis (see build/synth/console.log)" >&2
  exit 1
fi

echo "PASS synthesis $target"
echo "Checkpoints, netlists, and reports: $repo_root/build/synth/<top>/"
echo "Timing is an unplaced synthesis estimate."
