"""Shared theme, row reading, and figure output for the benchmark report and summary.

Every figure is drawn twice, once on GitHub's light page color and once on its dark one, and saved
as a PNG at 200 dpi with a 256-color palette and no dithering: flat charts need few colors, so the
edges stay crisp and the file stays small. A README shows the pair through `<picture>`, so each
reader sees the version that matches their theme.

Color carries one meaning: mzarc is the orange accent, every other tool is neutral ink. Marker
shape carries the archive's contract (circle: the whole document, byte exact; square: spectra
only; diamond: lossy), and a hollow marker is a parallel run. Every mark also carries a direct
label, so no reading depends on color alone.
"""

import csv
import io
import math
import textwrap
from pathlib import Path

import matplotlib

matplotlib.use("agg")
import matplotlib.pyplot as plt  # noqa: E402
from matplotlib.lines import Line2D  # noqa: E402
from matplotlib.ticker import FuncFormatter, LogLocator, NullFormatter, NullLocator  # noqa: E402
from PIL import Image  # noqa: E402

plt.rcParams.update({"font.family": "DejaVu Sans", "svg.hashsalt": "mzarc"})

# GitHub's page colors, with the mzarc logo's orange as the accent. The light accent is a darker
# step of the same hue, so marks hold 3:1 contrast on white; the dark one is the logo's own.
THEMES = {
    "light": dict(bg="#ffffff", ink="#1f2328", ink2="#59636e", muted="#818b98", grid="#d1d9e0",
                  accent="#c76f00", peer="#59636e", band="#fff4e0"),
    "dark": dict(bg="#0d1117", ink="#f0f6fc", ink2="#9198a1", muted="#656c76", grid="#3d444d",
                 accent="#f7a41d", peer="#9198a1", band="#2a1f0c"),
}

# The contract each archive keeps, its marker, and the words a legend uses for it.
KINDS = {
    "exact": ("o", "whole document, byte exact"),
    "spectra": ("s", "spectra only (Dump V1 fields)"),
    "lossy": ("D", "lossy, within bounds"),
}

MIB = 1048576


def read_rows(path, columns):
    """The rows of one headerless TSV as dicts keyed by `columns`; numbers stay strings."""
    with open(path, newline="") as f:
        return [dict(zip(columns, row)) for row in csv.reader(f, delimiter="\t")]


def read_context(path):
    with open(path, newline="") as f:
        return {row[0]: row[1] for row in csv.reader(f, delimiter="\t") if row}


# Columns record_row and record_steps_row write in bench/run.sh.
ROW_COLUMNS = [
    "method", "threads", "validation", "bytes", "percent",
    "enc_ms", "enc_iqr", "enc_rate", "enc_rss", "dec_ms", "dec_iqr", "dec_rate", "dec_rss",
    "enc_mean", "enc_sd", "dec_mean", "dec_sd", "enc_ins", "dec_ins", "input_bytes",
]
STEP_COLUMNS = ["step", "input_bytes", "output_bytes", "ms", "iqr", "rate", "rss", "ins"]
ERROR_COLUMNS = ["method", "mz_error", "log_error", "limit", "arrays"]


def load_result(directory):
    """One run directory: its context and every row file, numbers converted."""
    d = Path(directory)
    ctx = read_context(d / "context.tsv")
    sections = {}
    for kind in ("exact", "spectra", "lossy"):
        rows = read_rows(d / f"{kind}.tsv", ROW_COLUMNS)
        for r in rows:
            for k in ROW_COLUMNS[3:]:
                r[k] = float(r[k]) if r[k] != "" else None
            r["kind"] = kind
            r["parallel"] = "[P]" in r["method"]
        sections[kind] = rows
    steps = read_rows(d / "steps.tsv", STEP_COLUMNS)
    for r in steps:
        for k in STEP_COLUMNS[1:]:
            r[k] = float(r[k]) if r[k] != "" else None
    errors = read_rows(d / "lossy-errors.tsv", ERROR_COLUMNS)
    # Peer methods the run could not measure, with the reason; absent in older runs.
    failed = d / "failures.tsv"
    ctx["failures"] = read_rows(failed, ["method", "reason"]) if failed.exists() else []
    return ctx, sections, steps, errors


def is_mzarc(method):
    return method.startswith("mzarc")


def short_name(method):
    """A row's method without the parallel marker, for direct labels."""
    return method.replace(" [P]", "")


def plain_name(method):
    """A single-threaded row's tool and level, without its thread flag: `zstd -3`, `xz -6`."""
    for flag in (" --single-thread", " -T1", " -t1", " -p1"):
        method = method.replace(flag, "")
    return method


def mib(value):
    return value / MIB


def log_axis(axis, unit=""):
    """Log axis with 1-2-5 ticks: 0.5, 2, 50, 200, 1k."""
    def fmt(v, _):
        if v >= 1000:
            return f"{v / 1000:g}k{unit}"
        return f"{v:g}{unit}"
    axis.set_major_locator(LogLocator(base=10, subs=(1.0, 2.0, 5.0)))
    axis.set_major_formatter(FuncFormatter(fmt))
    axis.set_minor_formatter(NullFormatter())
    axis.set_minor_locator(NullLocator())


def log_limits(values, pad=1.6):
    lo, hi = min(values), max(values)
    return lo / pad, hi * pad


def frame(theme, nrows, ncols, width, height, grid="both", sharey=False):
    """A figure with the theme's page color, recessive spines, and a light major grid."""
    t = THEMES[theme]
    fig, axes = plt.subplots(nrows, ncols, figsize=(width, height), squeeze=False, sharey=sharey)
    fig.patch.set_facecolor(t["bg"])
    for ax in axes.flat:
        ax.set_facecolor(t["bg"])
        for side in ("top", "right"):
            ax.spines[side].set_visible(False)
        for side in ("left", "bottom"):
            ax.spines[side].set_color(t["muted"])
            ax.spines[side].set_linewidth(0.8)
        ax.tick_params(colors=t["ink2"], labelsize=8.5, length=3, width=0.7)
        if grid:
            ax.grid(True, axis=grid, which="major", color=t["grid"], linewidth=0.6, alpha=0.8)
        ax.set_axisbelow(True)
    return fig, axes


def panel_title(ax, text, theme):
    ax.set_title(text, loc="left", fontsize=10.5, fontweight="bold", color=THEMES[theme]["ink"], pad=8)


def axis_label(ax, theme, x=None, y=None):
    t = THEMES[theme]
    if x:
        ax.set_xlabel(x, fontsize=9, color=t["ink2"], labelpad=6)
    if y:
        ax.set_ylabel(y, fontsize=9, color=t["ink2"], labelpad=6)


def mark(ax, x, y, method, kind, theme, size=8.5, zorder=4):
    """One measured row: shape by contract, accent for mzarc, hollow for a parallel run."""
    t = THEMES[theme]
    color = t["accent"] if is_mzarc(method) else t["peer"]
    hollow = "[P]" in method
    ax.plot(x, y, KINDS[kind][0], markersize=size * (1.15 if is_mzarc(method) else 1),
            markerfacecolor="none" if hollow else color, markeredgecolor=color,
            markeredgewidth=1.5, linestyle="none", zorder=zorder + (1 if is_mzarc(method) else 0))


def legend_handles(theme, kinds, parallel=True):
    t = THEMES[theme]
    out = [Line2D([], [], marker="o", linestyle="none", markersize=8, markerfacecolor=t["accent"],
                  markeredgecolor=t["accent"], label="mzarc")]
    out.append(Line2D([], [], marker="o", linestyle="none", markersize=7.5, markerfacecolor=t["peer"],
                      markeredgecolor=t["peer"], label="other tools"))
    for kind in kinds:
        shape, words = KINDS[kind]
        out.append(Line2D([], [], marker=shape, linestyle="none", markersize=7, markerfacecolor="none",
                          markeredgecolor=t["ink2"], markeredgewidth=1.2, label=words))
    if parallel:
        out.append(Line2D([], [], marker="o", linestyle="none", markersize=7, markerfacecolor="none",
                          markeredgecolor=t["peer"], markeredgewidth=1.5, label="hollow: parallel run [P]"))
    return out


def finish(fig, path_stem, theme, title, subtitle, handles=None, ncol=None):
    """Title and italic note on top, legend centered below, then the theme's PNG."""
    t = THEMES[theme]
    fig.tight_layout(h_pad=1.8, w_pad=2.2)
    boxes = [ax.get_tightbbox() for ax in fig.axes]
    fh = fig.bbox.height
    top = max(b.y1 for b in boxes) / fh
    bottom = min(b.y0 for b in boxes) / fh
    inch = 1 / fig.get_figheight()
    lines = textwrap.wrap(subtitle, int(fig.get_figwidth() * 15))
    fig.text(0.5, top + 0.16 * inch, "\n".join(lines), ha="center", va="bottom", fontsize=9, color=t["ink2"],
             style="italic", linespacing=1.45)
    fig.text(0.5, top + (0.26 + 0.2 * len(lines)) * inch, title, ha="center", va="bottom", fontsize=13,
             color=t["ink"], fontweight="bold")
    if handles:
        fig.legend(handles=handles, loc="upper center", bbox_to_anchor=(0.5, bottom - 0.08 * inch),
                   ncol=ncol or len(handles), frameon=False, fontsize=9, labelcolor=t["ink"],
                   handlelength=1.4, columnspacing=1.6, borderaxespad=0, handletextpad=0.5)
    path = Path(f"{path_stem}-{theme}.png")
    buf = io.BytesIO()
    fig.savefig(buf, format="png", dpi=200, facecolor=t["bg"], bbox_inches="tight", pad_inches=0.2)
    image = Image.open(buf).convert("RGB").quantize(256, method=Image.Quantize.MEDIANCUT, dither=Image.Dither.NONE)
    part = path.with_suffix(".png.part")
    image.save(part, format="png", optimize=True)
    part.replace(path)
    plt.close(fig)


def picture(stem, alt, prefix=""):
    """The `<picture>` block that shows a figure pair in the reader's theme."""
    return "\n".join([
        '<p align="center">',
        "  <picture>",
        f'    <source media="(prefers-color-scheme: dark)" srcset="{prefix}{stem}-dark.png">',
        f'    <source media="(prefers-color-scheme: light)" srcset="{prefix}{stem}-light.png">',
        f'    <img src="{prefix}{stem}-light.png" alt="{alt}" width="100%">',
        "  </picture>",
        "</p>",
    ])


def gmean(values):
    return math.exp(sum(math.log(v) for v in values) / len(values))
