"""Vitis (2026.1, unified IDE) batch build: XSA -> standalone platform -> chilliTPU app ELF.

Run on the Vivado PC, from the repo root, after `fpga/build.tcl -tclargs <design>`:
    vitis -s fw/vitis/build_app.py <m2|paper|ours>

Workspace: fw/vitis_ws/<design>/ (gitignored). Prints the ELF path at the end; run it with
    xsdb fw/vitis/run.tcl <design>
The app is fw/src/ unchanged: main.c, dnn_driver.c/.h, and the generated dnn_regs.h and
vectors_lenet.h (`python3 scripts/gen_regs.py`, `python3 scripts/export_fw_vectors.py`).

Status: written on the Mac without Vitis; not run yet. If the Python API differs in your Vitis
version, use the GUI steps in fw/README.md (same sources, same result).
"""
import os
import shutil
import stat
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
SRC = REPO / "fw" / "src"
SOURCES = ["main.c", "dnn_driver.c", "dnn_driver.h", "dnn_regs.h", "vectors_lenet.h"]
DESIGNS = ("m2", "paper", "ours")


def remove_tree(path: Path) -> None:
    """shutil.rmtree that also deletes read-only files: Vitis copies some headers read-only, and
    on Windows rmtree cannot unlink those (PermissionError, WinError 5)."""
    def clear_and_retry(func, p, *_):
        for q in (p, os.path.dirname(p)):         # Windows: the file's flag; POSIX: the folder's
            try:
                os.chmod(q, os.stat(q).st_mode | stat.S_IWRITE | stat.S_IREAD | stat.S_IEXEC)
            except OSError:
                pass
        func(p)
    if sys.version_info >= (3, 12):
        shutil.rmtree(path, onexc=clear_and_retry)
    else:
        shutil.rmtree(path, onerror=clear_and_retry)


def fail(msg: str) -> None:
    print(f"build_app.py: {msg}", file=sys.stderr)
    sys.exit(1)


def check_inputs(design: str) -> Path:
    if design not in DESIGNS:
        fail(f"design must be one of {', '.join(DESIGNS)} (got '{design}')")
    xsa = REPO / "fpga" / "build" / design / f"{design}.xsa"
    if not xsa.exists():
        fail(f"{xsa} not found: run `vivado -mode batch -source fpga/build.tcl -tclargs {design}` first")
    missing = [f for f in SOURCES if not (SRC / f).exists()]
    if missing:
        fail(f"missing in fw/src: {', '.join(missing)}. Generate them: python3 scripts/gen_regs.py; "
             "make vectors; python3 scripts/export_fw_vectors.py")
    return xsa


def main(argv: list) -> int:
    if len(argv) != 1:
        fail("usage: vitis -s fw/vitis/build_app.py <m2|paper|ours>")
    design = argv[0]
    xsa = check_inputs(design)
    import vitis  # only inside Vitis' Python

    ws = REPO / "fw" / "vitis_ws" / design
    if ws.exists():
        remove_tree(ws)                         # a fresh build every time: same XSA, same result
    ws.mkdir(parents=True)
    client = vitis.create_client()
    client.set_workspace(path=str(ws))

    plat_name = f"plat_{design}"
    platform = client.create_platform_component(name=plat_name, hw_design=str(xsa),
                                                os="standalone", cpu="ps7_cortexa9_0")
    platform.build()
    xpfm = next(ws.glob(f"{plat_name}/export/{plat_name}/{plat_name}.xpfm"), None)
    if xpfm is None:
        fail(f"platform build did not produce {plat_name}.xpfm under {ws}")

    app_name = f"chilli_{design}"
    app = client.create_app_component(name=app_name, platform=str(xpfm),
                                      domain="standalone_ps7_cortexa9_0")
    app.import_files(from_loc=str(SRC), files=SOURCES, dest_dir_in_cmp="src")
    app.build()
    elf = next(ws.glob(f"{app_name}/build/{app_name}.elf"), None)
    if elf is None:
        fail(f"app build did not produce {app_name}.elf under {ws}")
    print(f"build_app.py: PASS {design} -> {elf}")
    vitis.dispose()
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
