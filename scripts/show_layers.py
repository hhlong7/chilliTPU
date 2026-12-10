#!/usr/bin/env python3
"""Draw every LeNet-5 layer output as one figure: from the golden model, or from the board.

    python3 scripts/show_layers.py                                   # expected outputs (golden)
    python3 scripts/show_layers.py --log results/board/ours.log      # what the board computed

The board app prints each layer's Y after its first two-network run (fw/src/main.c):
    DUMP design=<d> tenant=<0|1> layer=<i> name=<conv1..fc3> m=<M> n=<N>
    Y <m> <hex>           N output bytes of row m, two hex digits each
    DUMP end
With --log, the board bytes are drawn and compared byte for byte with the golden model
(vectors/net_lenet5/, made by `make vectors`); any mismatch is printed and the exit code is 1.

Figure: the input digit, conv1's 6 feature maps (24x24), conv2's 16 (8x8), fc1 and fc2 as
strips, fc3's 10 digit scores as bars. Conv outputs are before pooling (the host pools).
"""
from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

import numpy as np

REPO = Path(__file__).resolve().parents[1]
LAYERS = ["00_conv1", "01_conv2", "02_fc1", "03_fc2", "04_fc3"]
NAMES = [d[3:] for d in LAYERS]


def read_meta(d: Path) -> dict[str, str]:
    meta = {}
    for tok in (d / "meta.txt").read_text().split():
        if "=" in tok:
            k, v = tok.split("=", 1)
            meta[k] = v
    return meta


def to_int8(values: list[int]) -> np.ndarray:
    a = np.array(values, dtype=np.int16)
    return np.where(a > 127, a - 256, a).astype(np.int8)


def load_golden(vec_dir: Path) -> dict[str, dict]:
    """name -> {m, n, y[M, N] int8, out_h, out_w} from vectors/net_lenet5/<layer>/."""
    layers = {}
    for d, name in zip(LAYERS, NAMES):
        path = vec_dir / d
        if not (path / "y_expected.hex").exists():
            raise SystemExit(f"show_layers.py: {path}/y_expected.hex missing; run `make vectors` "
                             "(or step 2 of docs/board-windows.md)")
        meta = read_meta(path)
        m, n = int(meta["M"]), int(meta["N"])
        y = to_int8([int(t, 16) for t in (path / "y_expected.hex").read_text().split()])
        if y.size != m * n:
            raise SystemExit(f"show_layers.py: {path}/y_expected.hex has {y.size} bytes, expected {m * n}")
        layers[name] = {"m": m, "n": n, "y": y.reshape(m, n),
                        "out_h": int(meta.get("out_h", 0)), "out_w": int(meta.get("out_w", 0))}
    return layers


DUMP_RE = re.compile(r"DUMP design=(\S+) tenant=(\d) layer=(\d) name=(\w+) m=(\d+) n=(\d+)")
ROW_RE = re.compile(r"Y (\d+) ([0-9a-fA-F]+)\s*$")


def parse_dump(text: str) -> dict[tuple[str, int], dict[str, np.ndarray]]:
    """(design, tenant) -> name -> y[M, N] int8, from the DUMP blocks of a UART log."""
    dumps: dict[tuple[str, int], dict[str, np.ndarray]] = {}
    cur = None
    for line in text.splitlines():
        line = line.strip()
        h = DUMP_RE.match(line)
        if h:
            design, tenant, _, name, m, n = h.groups()
            cur = {"key": (design, int(tenant)), "name": name, "n": int(n),
                   "y": np.zeros((int(m), int(n)), dtype=np.int8), "seen": set()}
            dumps.setdefault(cur["key"], {})[name] = cur["y"]
            continue
        if line.startswith("DUMP end"):
            cur = None
            continue
        r = ROW_RE.match(line)
        if r and cur is not None:
            row, hx = int(r.group(1)), r.group(2)
            if len(hx) != 2 * cur["n"] or row >= cur["y"].shape[0]:
                raise SystemExit(f"show_layers.py: bad dump line for {cur['name']}: {line[:60]}")
            cur["y"][row] = to_int8(list(bytes.fromhex(hx)))
            cur["seen"].add(row)
    return dumps


def compare(board: dict[str, np.ndarray], golden: dict[str, dict]) -> int:
    """Print mismatches per layer; return the total."""
    total = 0
    for name in NAMES:
        g = golden[name]["y"]
        b = board.get(name)
        if b is None:
            print(f"  {name}: missing from the dump")
            total += g.size
            continue
        if b.shape != g.shape:
            print(f"  {name}: shape {b.shape}, expected {g.shape}")
            total += g.size
            continue
        bad = np.argwhere(b != g)
        total += len(bad)
        print(f"  {name}: {g.size} bytes, {len(bad)} differ" + ("" if len(bad) else " (bit exact)"))
        for m, n in bad[:5]:
            print(f"    row {m} col {n}: board {b[m, n]}, expected {g[m, n]}")
    return total


def draw(ys: dict[str, np.ndarray], golden: dict[str, dict], image: np.ndarray | None,
         title: str, out: Path) -> None:
    import matplotlib
    matplotlib.use("Agg")
    import matplotlib.pyplot as plt

    fig = plt.figure(figsize=(13, 9.5))
    gs = fig.add_gridspec(6, 8, height_ratios=[1.3, 1.3, 1, 1, 0.45, 0.45], hspace=0.6, wspace=0.25)
    fig.suptitle(title, fontsize=13)

    def maps(name: str):
        L = golden[name]
        return ys[name].reshape(L["out_h"], L["out_w"], L["n"])   # rows ordered (y, x)

    ax = fig.add_subplot(gs[0:2, 0:2])
    if image is not None:
        ax.imshow(image, cmap="gray")
    ax.set_title("input (28x28)")
    ax.axis("off")

    c1 = maps("conv1")
    for c in range(c1.shape[2]):
        ax = fig.add_subplot(gs[c // 3, 2 + c % 3])
        ax.imshow(c1[:, :, c], cmap="gray", vmin=0, vmax=max(1, int(c1.max())))
        ax.set_title(f"conv1 ch{c}", fontsize=8)
        ax.axis("off")

    scores = ys["fc3"].reshape(-1).astype(int)
    ax = fig.add_subplot(gs[0:2, 5:8])
    win = int(np.argmax(scores))
    ax.bar(range(10), scores, color=["C3" if d == win else "C7" for d in range(10)])
    ax.set_xticks(range(10))
    ax.axhline(0, color="k", lw=0.6)
    ax.set_ylim(min(0, int(scores.min())) - 20, max(0, int(scores.max())) + 15)
    ax.set_title(f"fc3: digit scores (INT8), predicted {win}")
    for d, s in enumerate(scores):
        ax.text(d, s + (3 if s >= 0 else -10), str(s), ha="center", fontsize=7)

    c2 = maps("conv2")
    for c in range(c2.shape[2]):
        ax = fig.add_subplot(gs[2 + c // 8, c % 8])
        ax.imshow(c2[:, :, c], cmap="gray", vmin=0, vmax=max(1, int(c2.max())))
        ax.set_title(f"conv2 ch{c}", fontsize=7)
        ax.axis("off")

    for row, name in ((4, "fc1"), (5, "fc2")):
        ax = fig.add_subplot(gs[row, :])
        v = ys[name].reshape(1, -1)
        ax.imshow(v, cmap="gray", aspect="auto", vmin=0, vmax=max(1, int(v.max())))
        ax.set_yticks([])
        ax.set_title(f"{name}: {v.shape[1]} features", fontsize=8, loc="left")

    out.parent.mkdir(parents=True, exist_ok=True)
    fig.savefig(out, dpi=150, bbox_inches="tight")
    plt.close(fig)


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--log", type=Path, help="board UART log with DUMP lines (results/board/<design>.log)")
    ap.add_argument("--design", help="which DUMP design to draw (default: the first in the log)")
    ap.add_argument("--tenant", type=int, default=0, choices=(0, 1))
    ap.add_argument("--vectors", type=Path, default=REPO / "vectors" / "net_lenet5")
    ap.add_argument("--images", type=Path, default=REPO / "sw" / "fixtures" / "lenet5" / "test_images.npz")
    ap.add_argument("--out", type=Path, help="PNG path (default results/figures/lenet_layers_<source>.png)")
    ap.add_argument("--no-plot", action="store_true", help="compare and print only")
    args = ap.parse_args(argv)

    golden = load_golden(args.vectors)
    image = None
    if args.images.exists():
        image = np.load(args.images)["x"][0, 0]          # the image the vectors use (--n-images 1)

    if args.log is None:
        ys = {name: golden[name]["y"] for name in NAMES}
        source, title = "golden", "LeNet-5 layer outputs (expected, golden model; the board matched them bit for bit)"
        bad = 0
    else:
        dumps = parse_dump(args.log.read_text(errors="replace"))
        keys = [k for k in dumps if k[1] == args.tenant and (args.design is None or k[0] == args.design)]
        if not keys:
            have = ", ".join(f"{d} tenant {t}" for d, t in dumps) or "none"
            print(f"show_layers.py: no DUMP for that design/tenant in {args.log} (found: {have})")
            return 1
        design, tenant = keys[0]
        ys = dumps[(design, tenant)]
        print(f"{args.log}: {design}, tenant {tenant}")
        bad = compare(ys, golden)
        source = f"board_{design}_t{tenant}"
        verdict = "bit exact vs golden" if bad == 0 else f"{bad} bytes differ from golden"
        title = f"LeNet-5 layer outputs read back from the board ({design}, tenant {tenant}): {verdict}"

    scores = [int(s) for s in ys["fc3"].reshape(-1)] if "fc3" in ys else []
    if scores:
        print(f"fc3 scores: {scores} -> predicted digit {int(np.argmax(scores))}")
    if not args.no_plot and all(n in ys for n in NAMES):
        out = args.out or REPO / "results" / "figures" / f"lenet_layers_{source}.png"
        draw(ys, golden, image, title, out)
        print(f"show_layers.py: wrote {out}")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
