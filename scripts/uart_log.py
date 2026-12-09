"""Capture the board's UART output into results/board/<design>.log.

Usage (from the repo root, board connected, before pressing Run in Vitis or xsdb):
    python3 scripts/uart_log.py COM5 m2            # Windows: needs `pip install pyserial`
    python3 scripts/uart_log.py /dev/tty.usbserial-XXXX ours

Writes every line the firmware prints (fw/src/main.c), with the git commit and the port on the
first line. Stops when the firmware prints its last line ("PASS board ..." or "FAIL board ..."),
or after --timeout seconds with no new line. Exit code: 0 PASS, 1 FAIL, 2 timeout or no port.
`make report` reads the RESULT lines from results/board/*.log.
"""
from __future__ import annotations

import argparse
import os
import subprocess
import sys
import time
from pathlib import Path
from typing import Callable, Optional, TextIO

REPO = Path(__file__).resolve().parents[1]
BAUD = 115200


def commit() -> str:
    try:
        c = subprocess.run(["git", "-C", str(REPO), "rev-parse", "--short", "HEAD"],
                           capture_output=True, text=True, check=True).stdout.strip()
        dirty = subprocess.run(["git", "-C", str(REPO), "status", "--porcelain"],
                               capture_output=True, text=True).stdout.strip()
        return c + ("-dirty" if dirty else "")
    except (OSError, subprocess.CalledProcessError):
        return "unknown"


def capture(read_line: Callable[[float], Optional[str]], out: TextIO, timeout: float,
            echo: Callable[[str], None] = lambda s: None) -> int:
    """Copies lines until the firmware's last line. read_line(t) returns a line without the
    newline, or None if nothing arrived within t seconds. Returns 0 PASS, 1 FAIL, 2 timeout."""
    while True:
        line = read_line(timeout)
        if line is None:
            out.write(f"# uart_log: no output for {timeout:g} s, stopped\n")
            return 2
        out.write(line + "\n")
        out.flush()
        echo(line)
        if line.startswith("PASS board"):
            return 0
        if line.startswith("FAIL board"):
            return 1


class LineReader:
    """Splits raw bytes into lines; drops CR, ignores bytes that are not UTF-8."""

    def __init__(self, read_bytes: Callable[[float], bytes]):
        self.read_bytes, self.buf = read_bytes, b""

    def __call__(self, timeout: float) -> Optional[str]:
        deadline = time.monotonic() + timeout
        while b"\n" not in self.buf:
            left = deadline - time.monotonic()
            if left <= 0:
                return None
            self.buf += self.read_bytes(min(left, 0.2))
        line, self.buf = self.buf.split(b"\n", 1)
        return line.decode("utf-8", "replace").rstrip("\r")


def open_port(port: str) -> Callable[[float], bytes]:
    try:
        import serial  # pyserial: required for Windows COM ports
        s = serial.Serial(port, BAUD, timeout=0.2)
        return lambda t: s.read(4096)
    except ImportError:
        if os.name != "posix":
            raise SystemExit("uart_log.py: needs pyserial on Windows: pip install pyserial")
    import select
    import termios
    import tty
    fd = os.open(port, os.O_RDONLY | os.O_NOCTTY)
    if os.isatty(fd):
        # raw 115200 8N1, applied now: TCSAFLUSH (tty.setraw) would drop bytes already received
        attrs = termios.tcgetattr(fd)
        tty.cfmakeraw(attrs)
        attrs[4] = attrs[5] = termios.B115200
        termios.tcsetattr(fd, termios.TCSANOW, attrs)

    def read(t: float) -> bytes:
        ready, _, _ = select.select([fd], [], [], t)
        return os.read(fd, 4096) if ready else b""
    return read


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("port", help="serial port: COM5, /dev/tty.usbserial-...")
    ap.add_argument("design", help="m2, paper, ours (names the log file)")
    ap.add_argument("--timeout", type=float, default=600.0, help="seconds without a line before giving up")
    ap.add_argument("--out", type=Path, help="log path (default results/board/<design>.log)")
    args = ap.parse_args(argv)
    out_path = args.out or REPO / "results" / "board" / f"{args.design}.log"
    try:
        reader = LineReader(open_port(args.port))
    except OSError as exc:
        print(f"uart_log.py: cannot open {args.port}: {exc}", file=sys.stderr)
        return 2
    out_path.parent.mkdir(parents=True, exist_ok=True)
    with out_path.open("w") as out:
        out.write(f"# uart_log: design={args.design} port={args.port} commit={commit()} "
                  f"date={time.strftime('%Y-%m-%d %H:%M')}\n")
        print(f"uart_log.py: waiting for {args.design} on {args.port} -> {out_path}")
        rc = capture(reader, out, args.timeout, echo=print)
    print(f"uart_log.py: {('PASS', 'FAIL', 'TIMEOUT')[rc]}, log in {out_path}")
    return rc


if __name__ == "__main__":
    sys.exit(main())
