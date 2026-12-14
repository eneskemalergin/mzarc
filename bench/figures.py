"""The figures of the benchmark pages.

Each is drawn twice, on GitHub's light page color and on its dark one, as a PNG at 200 dpi with 256
colors and no dithering: flat charts need few colors, so edges stay crisp and files small. A page shows
the pair through `<picture>`, so a reader sees the one that fits their theme.

Color has one meaning in all of them: orange is mzarc, gray every other tool, and blue what a file is made
of. A filled bar or mark is an archive that gives back the same bytes, an outlined one MScompress, which
gives back the same values in other bytes. In the figure on threads, a ring stands for four of them.

Everything is laid out in inches on a sheet 10 inches wide. A page shows it at about 85 pixels to the inch,
so 8.5 points are the smallest text that can still be read.
"""

import io
import textwrap

import matplotlib

matplotlib.use("agg")
import matplotlib.pyplot as plt  # noqa: E402
import numpy as np  # noqa: E402
from matplotlib.lines import Line2D  # noqa: E402
from matplotlib.patches import Patch  # noqa: E402
from PIL import Image  # noqa: E402

from rows import GENERAL, MAIN, MIB, best_general, gain, transfer  # noqa: E402

plt.rcParams.update({"font.family": "DejaVu Sans", "font.size": 9})

THEMES = {
    "light": dict(bg="#ffffff", ink="#1f2328", ink2="#59636e", grid="#d1d9e0", track="#f2f5f8", exact="#c76f00",
                  lossy="#e5a653", peer="#98a3af", text="#0969da", arrays="#b4d2f3"),
    "dark": dict(bg="#0d1117", ink="#f0f6fc", ink2="#9198a1", grid="#30363d", track="#161c24", exact="#f7a41d",
                 lossy="#96691f", peer="#6e7985", text="#4493f8", arrays="#254a78"),
}
FILES = {name: f"{k}-{name}" for k, name in enumerate(("overview", "files", "parts", "network", "threads"), 1)}
WIDTH = 10
MARGIN = 0.12
NAMES = 1.22  # the column with the names of the tools
PITCH = 0.215  # one row
THICK = 0.72 * PITCH  # one bar


class Sheet:
    """A figure with its title. Every place on it is in inches, from the left and from below the title."""

    def __init__(self, theme, title, words, body):
        self.t = THEMES[theme]
        lines = textwrap.wrap(words, 148)
        self.head = 0.52 + 0.18 * len(lines)
        self.height = self.head + body
        self.fig = plt.figure(figsize=(WIDTH, self.height), facecolor=self.t["bg"])
        self.words(MARGIN, 0.12 - self.head, title, size=13.5, weight="bold", va="top")
        self.words(MARGIN, 0.42 - self.head, "\n".join(lines), color="ink2", va="top", linespacing=1.4)

    def words(self, x, y, text, size=9, color="ink", weight="normal", va="baseline", **how):
        return self.fig.text(x / WIDTH, 1 - (self.head + y) / self.height, text, fontsize=size, color=self.t[color],
                             fontweight=weight, va=va, **how)

    def small(self, x, y, text, **how):
        self.words(x, y, text, size=8.6, color="ink2", **how)

    def group(self, y, name, more=""):
        """The name of a file above its rows, with a few words on it."""
        label = self.words(MARGIN, y, name, size=10, weight="bold")
        wide = label.get_window_extent(self.fig.canvas.get_renderer()).width / self.fig.dpi
        self.small(MARGIN + wide + 0.10, y, more)

    def tool(self, y, name):
        self.words(MARGIN + NAMES - 0.08, y, name, weight=weight_of(name), ha="right", va="center")

    def axes(self, x, y, width, height, spines=()):
        """Axes with no ticks and only the spines named."""
        place = [x / WIDTH, 1 - (self.head + y + height) / self.height, width / WIDTH, height / self.height]
        ax = self.fig.add_axes(place)
        ax.set_facecolor("none")
        for side, spine in ax.spines.items():
            spine.set_visible(side in spines)
            spine.set_color(self.t["grid"])
        ax.tick_params(length=0, labelsize=8.5, labelcolor=self.t["ink2"], pad=5)
        ax.set_xticks([])
        ax.set_yticks([])
        ax.set_axisbelow(True)
        return ax

    def grid(self, ax, axis):
        ax.minorticks_off()
        ax.grid(True, axis=axis, color=self.t["grid"], linewidth=0.6)

    def beside(self, ax, x, y, text, gap=4, color=None, **how):
        """Words at the end of a bar, or inside it with a negative gap."""
        ax.annotate(text, (x, y), xytext=(gap, 0), textcoords="offset points", ha="left" if gap > 0 else "right",
                    va="center", fontsize=8.7, color=color or self.t["ink"], **how)

    def legend(self, handles, y, columns):
        self.fig.legend(handles=handles, loc="upper left", ncol=columns, frameon=False, fontsize=8.5,
                        bbox_to_anchor=(MARGIN / WIDTH, 1 - (self.head + y) / self.height), labelcolor=self.t["ink"],
                        borderaxespad=0, borderpad=0, handletextpad=0.6, columnspacing=2.2, labelspacing=0.55,
                        handlelength=1.3)

    def png(self):
        drawn, small = io.BytesIO(), io.BytesIO()
        self.fig.savefig(drawn, format="png", dpi=200, facecolor=self.t["bg"])
        plt.close(self.fig)
        image = Image.open(drawn).convert("RGB")
        image = image.quantize(256, method=Image.Quantize.MEDIANCUT, dither=Image.Dither.NONE)
        image.save(small, format="png", optimize=True)
        return small.getvalue()


# --- What they share ---

def color_of(name):
    return {"mzarc exact": "exact", "mzarc lossy": "lossy"}.get(name, "peer")


def weight_of(name):
    return "bold" if name.startswith("mzarc") else "normal"


def number(v):
    return f"{v:,.0f}" if v >= 10 else f"{v:.1f}"


def versions(files, names):
    """`zstd 1.6.0 -3` for each name, from the rows drawn."""
    found = {n: next(f["tools"][n]["version"] for f in files if n in f["tools"]) for n in names}
    return ", ".join(" ".join([found[n], *n.split()[1:]]) for n in names).replace(" exact", "")


def tool_legend(t, files, general, bars=True):
    """What the colors and outlines say, with the version of every tool. `general` goes before the tools for any file."""
    def key(color, label, outlined=False, marker="o"):
        face = "none" if outlined else t[color]
        if bars:
            return Patch(facecolor=face, edgecolor=t[color], linewidth=1.2, label=label)
        return Line2D([], [], marker=marker, linestyle="none", markersize=7, markerfacecolor=face, markeredgecolor=t[color],
                      markeredgewidth=1.3, label=label)

    out = [key("exact", f"{versions(files, ['mzarc exact'])}, exact: the same bytes"),
           key("lossy", "lossy: rounded peaks", marker="D"),
           key("peer", general + versions(files, GENERAL) + ": the same bytes")]
    if any("MScompress" in f["tools"] for f in files):
        words = f"{versions(files, ['MScompress'])}: the same values, other bytes"
        out.append(key("peer", words, outlined=True, marker="s"))
    return out


def rows_of(files, tools, group):
    """Where each file starts and where the middle of each tool's row is, below one another, and the inches they take."""
    tall = group + PITCH * len(tools)
    tops = [(file, g * tall) for g, file in enumerate(files)]
    rows = [(file, name, top + group + PITCH * (k + 0.5)) for file, top in tops for k, name in enumerate(tools)]
    return tops, rows, tall * len(files)


# --- The figures ---

def overview(files, theme):
    """Size, speed, and memory of every tool on the timed files."""
    group, top = 0.40, 0.46
    tops, rows, total = rows_of(files, MAIN, group)
    sheet = Sheet(theme, "Size, speed, and memory", "One thread each. Memory is the higher peak of compressing and restoring.",
                  top + total + 0.70)
    t, x = sheet.t, MARGIN + NAMES
    for head, unit, key, width in (("Size", "% of the mzML", "percent", 2.06), ("Compress", "MiB of mzML per second", "encode_rate", 1.88),
                                   ("Restore", "MiB of mzML per second", "decode_rate", 1.88), ("Memory", "MiB at the peak", "memory", 1.88)):
        share = key == "percent"
        ax = sheet.axes(x, top, width, total)
        ax.set_xlim(0, 100 if share else 1.3 * max(f["tools"][n][key] for f, n, _ in rows if n in f["tools"]))
        ax.set_ylim(total, 0)
        sheet.words(x, 0.20, head, size=10.5, weight="bold")
        sheet.small(x, 0.38, unit)
        for file, name, y in rows:
            if share:
                ax.barh(y, 100, THICK, color=t["track"], zorder=1)
            if name not in file["tools"]:
                sheet.beside(ax, 0, y, "fails", color=t["ink2"])
                continue
            value, color = file["tools"][name][key], t[color_of(name)]
            outlined = name == "MScompress"
            ax.barh(y, value, THICK, facecolor=t["bg"] if outlined else color, edgecolor=color, linewidth=1.1 * outlined, zorder=2)
            sheet.beside(ax, value, y, f"{value:.1f}%" if share else number(value), fontweight=weight_of(name))
        x += width + 0.27
    for file, y in tops:
        words = "" if file["about"] == "-" else f"{file['about']}, "
        sheet.group(top + y + group - 0.10, file["label"], f"{file['size'] / MIB:,.0f} MiB, {words}{int(file['spectra']):,} spectra")
    for _, name, y in rows:
        sheet.tool(top + y, name)
    sheet.legend(tool_legend(t, files, ""), top + total + 0.22, 2)
    return sheet.png()


def many_files(files, theme):
    """The size of the archives on every file."""
    groups = [("Arrays without compression", [f for f in files if f["arrays"] == "plain"]),
              ("Arrays in zlib", [f for f in files if f["arrays"] != "plain"])]
    pitch, group, names, right = 0.235, 0.34, 2.92, 0.72
    total = sum(group + pitch * len(g) for _, g in groups) + 0.05
    sheet = Sheet(theme, f"Archive size on {len(files)} files", "From different instruments, methods, and converters. The numbers say "
                  "by how much mzarc's exact archive is smaller than the smallest one of zstd, gzip, and xz.", total + 0.98)
    t, x, width = sheet.t, MARGIN + names, WIDTH - 2 * MARGIN - names - right
    ax = sheet.axes(x, 0, width, total, spines=("bottom",))
    most = 10 * np.ceil(max(f["tools"][n]["percent"] for f in files for n in MAIN if n in f["tools"]) / 10)
    ax.set_xlim(0, most)
    ax.set_ylim(total, 0)
    ax.set_xticks(np.arange(0, most + 1, 10), [f"{v:.0f}%" for v in np.arange(0, most + 1, 10)])
    sheet.grid(ax, "x")
    sheet.small(x + width / 2, total + 0.40, "archive size, % of the mzML", ha="center")
    sheet.small(WIDTH - MARGIN, group - 0.11, "smaller by", ha="right")
    ring = dict(markeredgecolor=t["bg"], markeredgewidth=0.9, linestyle="none")
    y = 0
    for words, members in groups:
        sheet.words(MARGIN, y + group - 0.11, words, size=9.5, weight="bold")
        y += group + pitch / 2
        for file in sorted(members, key=lambda f: f["tools"]["mzarc exact"]["percent"]):
            at = {name: row["percent"] for name, row in file["tools"].items()}
            general = best_general(file)[1]["percent"]
            shown = [at["mzarc lossy"], general, at.get("MScompress", general)]
            ax.hlines(y, min(shown), max(shown), color=t["grid"], linewidth=2.2, zorder=2)
            if "MScompress" in at:
                ax.plot(at["MScompress"], y, "s", markersize=6.3, markerfacecolor=t["bg"], markeredgecolor=t["peer"],
                        markeredgewidth=1.4, zorder=3)
            ax.plot(general, y, "o", markersize=7.6, color=t["peer"], zorder=4, **ring)
            ax.plot(at["mzarc lossy"], y, "D", markersize=6.8, color=t["lossy"], zorder=5, **ring)
            ax.plot(at["mzarc exact"], y, "o", markersize=8.4, color=t["exact"], zorder=6, **ring)
            name = file["about"] + (f" ({file['label']})" if file["timed"] else "")
            sheet.words(x - 0.10, y, name, size=8.8, ha="right", va="center")
            sheet.words(WIDTH - MARGIN, y, f"{gain(file):.1f}%", size=8.8, weight="bold", ha="right", va="center")
            y += pitch
        y -= pitch / 2
    sheet.legend(tool_legend(t, files, "the smallest of ", bars=False), total + 0.58, 2)
    return sheet.png()


def parts(files, theme):
    """What a file and its archives are made of."""
    group, kinds = 0.38, {"mzML": "mzml", "mzarc exact": "exact", "mzarc lossy": "lossy"}
    tops, rows, total = rows_of(files, list(kinds), group)
    sheet = Sheet(theme, "Where the bytes are", "Text and numbers nearly vanish in an archive. What is left is arrays, and of those in "
                  "zlib the exact mode can only undo the Base64.", total + 0.46)
    t = sheet.t
    ax = sheet.axes(MARGIN + NAMES, 0, WIDTH - 2 * MARGIN - NAMES, total)
    ax.set_xlim(0, 100)
    ax.set_ylim(total, 0)
    for file, y in tops:
        arrays = "arrays without compression" if file["arrays"] == "plain" else "arrays in zlib"
        name = file["label"] if file["timed"] else file["about"]
        sheet.group(y + group - 0.10, name, f"{file['size'] / MIB:,.0f} MiB, {arrays}")
    for file, name, y in rows:
        whole = 100 if name == "mzML" else file["tools"][name]["percent"]
        arrays = 100 * int(file[f"{kinds[name]}_array_bytes"]) / file["size"]
        text = whole - arrays
        ax.barh(y, text, THICK, color=t["text"], linewidth=0)
        ax.barh(y, arrays, THICK, left=text, color=t["arrays"], linewidth=0)
        sheet.tool(y, name)
        if name != "mzML":
            sheet.beside(ax, whole, y, f"{whole:.1f}%", fontweight="bold")
            continue
        sheet.beside(ax, 100, y, f"{arrays:.0f}% arrays", gap=-5)
        if text > 20:
            sheet.beside(ax, 0, y, f"{text:.0f}% text and numbers", gap=5, color=t["bg"])
    sheet.legend([Patch(facecolor=t["text"], label="text and numbers"),
                  Patch(facecolor=t["arrays"], label="arrays: m/z, intensities, and others")], total + 0.18, 2)
    return sheet.png()


def network(files, theme):
    """When compressing takes less time than sending the file as it is."""
    left, label, gap, top, height = 0.86, 0.95, 0.10, 0.24, 3.0
    sheet = Sheet(theme, "When compressing pays", "The time to compress a file, send it, and restore it, against sending the mzML as it "
                  "is (the dashed line), by the speed of the connection. Left of the line compressing saves time.", top + height + 0.90)
    t = sheet.t
    width = (WIDTH - 2 * MARGIN - left - gap * (len(files) - 1)) / len(files) - label
    speeds = np.logspace(7, 10, 300)  # bits per second
    ticks = {1e7: "10 Mbit/s", 1e8: "100 Mbit/s", 1e9: "1 Gbit/s", 1e10: "10 Gbit/s"}
    for g, file in enumerate(files):
        x = MARGIN + left + g * (width + label + gap)
        ax = sheet.axes(x, top, width, height, spines=("bottom",))
        ax.set_yscale("log")
        ax.set_ylim(1e7, 1e10)
        ax.set_xlim(0, 150)
        ax.set_yticks(list(ticks), ticks.values() if g == 0 else [""] * len(ticks))
        ax.set_xticks([0, 50, 100, 150], ["0%", "50%", "100%", "150%"])
        sheet.grid(ax, "y")
        ax.axvspan(0, 100, color=t["track"], zorder=0)
        ax.axvline(100, color=t["ink2"], linewidth=1.2, linestyle=(0, (5, 3)), zorder=3)
        sheet.words(x, 0.10, file["label"], size=10, weight="bold")
        ends = []
        for name in (n for n in MAIN if n in file["tools"]):
            share = np.array([100 * transfer(file, name, speed / 8) for speed in speeds])
            own = name.startswith("mzarc")
            ax.plot(share, speeds, color=t[color_of(name)], linewidth=2.4 if own else 1.5, zorder=4 + own + (name == "mzarc exact"),
                    linestyle=(0, (1.2, 1.2)) if name == "MScompress" else "-", solid_capstyle="round")
            ends.append((top + height * (10 - np.interp(150, share, np.log10(speeds))) / 3, name))
        y = 0
        for end, name in sorted(ends):
            y = max(end, y + 0.155)
            sheet.words(x + width + 0.06, y, name, size=8.5, weight=weight_of(name), va="center")
    sheet.small(MARGIN + left, top + height + 0.42, "time, as a share of sending the mzML as it is")
    tools = versions(files, ["mzarc exact", *MAIN[2:]])
    sheet.words(MARGIN, top + height + 0.76, f"{tools}, on one thread each", size=8.5)
    return sheet.png()


def threads(files, theme):
    """What four threads change for the tools that can use them."""
    group, top, space, room = 0.40, 0.30, 0.30, 0.36
    tools = ["mzarc exact", "mzarc lossy", "zstd -3", "pigz -6", "xz -6", "MScompress"]
    tops, rows, total = rows_of(files, tools, group)
    total += 0.05
    sheet = Sheet(theme, "What four threads change", "The numbers say how many times as fast, or as large, four threads are. mzarc uses "
                  "one thread, and pigz is a gzip that can use several.", top + total + 1.16)
    t = sheet.t
    width = (WIDTH - 2 * MARGIN - NAMES - space * 2) / 3
    for c, (head, unit, key) in enumerate((("Compress", "MiB of mzML per second", "encode_rate"),
                                           ("Restore", "MiB of mzML per second", "decode_rate"), ("Memory", "MiB at the peak", "memory"))):
        x = MARGIN + NAMES + c * (width + space)
        ax = sheet.axes(x, top, width - room, total, spines=("bottom",))
        values = [f[where][n][key] for f in files for where in ("tools", "four") for n in tools if n in f[where]]
        low, high = min(values) / 1.25, max(values) * 1.15
        ax.set_xscale("log")
        ax.set_xlim(low, high)
        ax.set_ylim(total, 0)
        marks = [v for v in (1, 10, 100, 1000) if low <= v <= high]
        ax.set_xticks(marks, [f"{v:,}" for v in marks])
        sheet.grid(ax, "x")
        sheet.words(x, 0.20, head, size=10.5, weight="bold")
        sheet.small(x, top + total + 0.36, unit)
        for file, name, y in (r for r in rows if r[1] in r[0]["tools"]):
            one, color = file["tools"][name][key], t[color_of(name)]
            ax.plot(one, y, "D" if name == "mzarc lossy" else "o", markersize=6.6, color=color, zorder=4, clip_on=False)
            if name in file["four"]:
                four = file["four"][name][key]
                ax.plot([one, four], [y, y], color=color, linewidth=1.4, zorder=2)
                ax.plot(four, y, "o", markersize=8, markerfacecolor=t["bg"], markeredgecolor=color, markeredgewidth=1.6,
                        zorder=3, clip_on=False)
                sheet.words(x + width, top + y, f"{four / one:.1f}x", size=8.7, ha="right", va="center")
    for file, y in tops:
        sheet.group(top + y + group - 0.10, file["label"])
    for _, name, y in rows:
        sheet.tool(top + y, name)
    dot = dict(marker="o", linestyle="none", markeredgecolor=t["peer"], markeredgewidth=1.6)
    sheet.legend([Line2D([], [], markersize=6.6, markerfacecolor=t["peer"], label="one thread", **dot),
                  Line2D([], [], markersize=8, markerfacecolor=t["bg"], label="four threads", **dot)], top + total + 0.60, 2)
    sheet.words(MARGIN, top + total + 1.02, versions(files, ["mzarc exact", *tools[2:]]), size=8.5)
    return sheet.png()


def draw_all(files):
    """The bytes of every PNG by its name. The figure on what files are made of adds one whose arrays are not compressed."""
    timed = [f for f in files if f["timed"]]
    plain = [f for f in files if f["arrays"] == "plain" and int(f["spectra"])]
    contrast = [max(plain, key=gain)] if plain else []
    plan = {"overview": (overview, timed), "files": (many_files, files), "parts": (parts, timed + contrast),
            "network": (network, timed), "threads": (threads, timed)}
    return {f"{FILES[name]}-{theme}.png": draw(shown, theme) for name, (draw, shown) in plan.items() for theme in THEMES}
