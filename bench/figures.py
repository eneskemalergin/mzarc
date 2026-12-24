"""The figures of the benchmark page.

Each is drawn twice, on GitHub's light page color and on its dark one, as a PNG at 200 dpi with 256
colors and no dithering: flat charts need few colors, so edges stay crisp and files small. A page shows
the pair through `<picture>`, so a reader sees the one that fits their theme.

Color has one meaning in all of them: orange is mzarc, gray every other tool, and blue what a file is made
of. MScompress is outlined, because the file it gives back is not identical to the original. In the figure on
threads, a ring stands for four of them.

Everything is laid out in inches on a sheet 10 inches wide. A page shows it at about 85 pixels to the inch,
so 8.5 points are the smallest text that can still be read.
"""

import io
import re
import textwrap

import matplotlib

matplotlib.use("agg")
import matplotlib.pyplot as plt  # noqa: E402
import numpy as np  # noqa: E402
from matplotlib.lines import Line2D  # noqa: E402
from matplotlib.patches import Rectangle  # noqa: E402
from PIL import Image  # noqa: E402

from rows import MAIN, MIB, best_general, count, gain, transfer  # noqa: E402

plt.rcParams.update({"font.family": "DejaVu Sans", "font.size": 9})

THEMES = {
    "light": dict(bg="#ffffff", ink="#1f2328", ink2="#59636e", grid="#d1d9e0", track="#f2f5f8", exact="#c76f00",
                  lossy="#e5a653", peer="#98a3af", text="#0969da", arrays="#b4d2f3"),
    "dark": dict(bg="#0d1117", ink="#f0f6fc", ink2="#9198a1", grid="#30363d", track="#161c24", exact="#f7a41d",
                 lossy="#96691f", peer="#6e7985", text="#4493f8", arrays="#254a78"),
}
FILES = {name: f"{k}-{name}" for k, name in enumerate(("overview", "files", "parts", "network", "threads"), 1)}
DPI = 200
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
        self.fig = plt.figure(figsize=(WIDTH, self.height), dpi=DPI, facecolor=self.t["bg"])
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

    def mark(self, x, y, shape, color, outlined=False):
        """A small bar or marker in front of words at `y`. Returns where the words start."""
        across, up = x / WIDTH, 1 - (self.head + y) / self.height
        face = self.t["bg" if outlined else color]
        if shape == "bar":
            self.fig.add_artist(Rectangle((across, up - 0.05 / self.height), 0.18 / WIDTH, 0.10 / self.height, facecolor=face,
                                          edgecolor=self.t[color], linewidth=1.1))
            return x + 0.25
        self.fig.add_artist(Line2D([across + 0.06 / WIDTH], [up], marker=shape, markersize=7, markerfacecolor=face,
                                   markeredgecolor=self.t[color], markeredgewidth=1.4))
        return x + 0.18

    def key(self, y, *lines):
        """What the marks stand for: lines of (mark or None, words), with what stands in parentheses in gray."""
        for k, line in enumerate(lines):
            x, middle = MARGIN, y + 0.20 * k
            for mark, words in line:
                x = self.mark(x, middle, *mark) if mark else x
                for part in filter(None, re.split(r"(\([^)]*\))", words)):
                    text = self.words(x, middle, part, size=8.7, color="ink2" if part[0] == "(" else "ink", va="center")
                    x += self.length(text)
                x += 0.30

    def length(self, text):
        """The inches from the start of some words to where the next ones go, with the spaces at their end."""
        renderer, words = self.fig.canvas.get_renderer(), text.get_text()
        wide = []
        for shown in (words + "|", "|"):
            text.set_text(shown)
            wide.append(text.get_window_extent(renderer).width)
        text.set_text(words)
        return (wide[0] - wide[1]) / self.fig.dpi

    def png(self):
        drawn, small = io.BytesIO(), io.BytesIO()
        self.fig.savefig(drawn, format="png", dpi=DPI, facecolor=self.t["bg"])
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


def mark_of(name, shape):
    """How a tool is drawn: the shape, its color, and whether it is outlined."""
    return "D" if name == "mzarc lossy" else shape, color_of(name), name == "MScompress"


def named(files, name):
    """A tool with its version, as `zstd -3 (v1.6.0)`."""
    version = next(f["tools"][name]["version"] for f in files if name in f["tools"])
    return f"{name} (v{version.split()[-1]})"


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
    sheet = Sheet(theme, "Size, speed, and memory" + (f" on {count(len(files))} mzML files" if len(files) > 1 else ""),
                  "Each tool compressed a file and decompressed it again, on one thread. mzarc exact, zstd, gzip, and xz give back the "
                  "identical file. mzarc lossy rounds the peaks slightly. MScompress (outlined) keeps every value, but its file is not "
                  "identical.",
                  top + total + 0.42)
    t, x = sheet.t, MARGIN + NAMES
    for head, unit, key, width in (("Size", "% of the mzML, lower is better", "percent", 2.06),
                                   ("Compress", "MiB/s, higher is better", "encode_rate", 1.88),
                                   ("Decompress", "MiB/s, higher is better", "decode_rate", 1.88),
                                   ("Memory", "peak MiB, lower is better", "memory", 1.88)):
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
        words = [f"file of {file['size'] / MIB:,.0f} MiB", file["about"], f"{int(file['spectra']):,} spectra"]
        sheet.group(top + y + group - 0.10, file["label"], ", ".join(w for w in words if w != "-"))
    for _, name, y in rows:
        sheet.tool(top + y, name)
    sheet.key(top + total + 0.26, [(None, named(files, n)) for n in MAIN if any(n in f["tools"] for f in files)])
    return sheet.png()


def many_files(files, theme):
    """The size of the archives on every file."""
    groups = [("Peaks stored uncompressed", [f for f in files if f["arrays"] == "plain"]),
              ("Peaks stored with zlib (usual)", [f for f in files if f["arrays"] != "plain"])]
    pitch, group, names, right = 0.235, 0.38, 2.92, 0.86
    total = sum(group + pitch * len(g) for _, g in groups) + 0.05
    sheet = Sheet(theme, f"Archive size on {len(files)} mzML files", "The files are from different instruments and methods. The "
                  "percentages on the right compare mzarc exact with the smallest of zstd, gzip, and xz: 20% smaller means 80 MiB instead "
                  "of 100.", total + 0.96)
    t, x, width = sheet.t, MARGIN + names, WIDTH - 2 * MARGIN - names - right
    ax = sheet.axes(x, 0, width, total, spines=("bottom",))
    most = 10 * np.ceil(max(f["tools"][n]["percent"] for f in files for n in MAIN if n in f["tools"]) / 10)
    ax.set_xlim(0, most)
    ax.set_ylim(total, 0)
    ax.set_xticks(np.arange(0, most + 1, 10), [f"{v:.0f}%" for v in np.arange(0, most + 1, 10)])
    sheet.grid(ax, "x")
    sheet.small(x + width / 2, total + 0.40, "archive size, % of the mzML, lower is better", ha="center")
    sheet.small(WIDTH - MARGIN, group - 0.26, "mzarc exact", ha="right")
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
            else:
                sheet.beside(ax, max(shown), y, "MScompress fails", gap=9, color=t["ink2"])
            ax.plot(general, y, "o", markersize=7.6, color=t["peer"], zorder=4, **ring)
            ax.plot(at["mzarc exact"], y, "o", markersize=8.8, color=t["exact"], zorder=5, **ring)
            ax.plot(at["mzarc lossy"], y, "D", markersize=5.8, color=t["lossy"], zorder=6, **ring)
            name = file["about"] + (f" ({file['label']})" if file["timed"] else "")
            sheet.words(x - 0.10, y, name, size=8.8, ha="right", va="center")
            sheet.words(WIDTH - MARGIN, y, f"{gain(file):.1f}%", size=8.8, weight="bold", ha="right", va="center")
            y += pitch
        y -= pitch / 2
    general = ("o", "peer"), f"smallest of {named(files, 'zstd -3')}, {named(files, 'gzip -6')}, and {named(files, 'xz -6')}"
    own = [(mark_of(n, "o"), named(files, n)) for n in ("mzarc exact", "mzarc lossy")]
    sheet.key(total + 0.62, own + [(mark_of("MScompress", "s"), named(files, "MScompress"))], [general])
    return sheet.png()


def parts(files, theme):
    """What a file and its archives are made of."""
    group, kinds = 0.38, {"mzML": "mzml", "mzarc exact": "exact", "mzarc lossy": "lossy"}
    tops, rows, total = rows_of(files, list(kinds), group)
    sheet = Sheet(theme, "What takes the space in an mzML and in its archives", "An mzML is XML text around blocks of peak data. mzarc "
                  "shrinks the text to almost nothing. Peak data stored with zlib is compressed already: mzarc exact only drops its Base64 "
                  "encoding, which is a quarter of it. mzarc lossy rounds the values and compresses them again.", total + 0.40)
    t = sheet.t
    ax = sheet.axes(MARGIN + NAMES, 0, WIDTH - 2 * MARGIN - NAMES, total)
    ax.set_xlim(0, 100)
    ax.set_ylim(total, 0)
    for file, y in tops:
        arrays = "peaks stored uncompressed" if file["arrays"] == "plain" else "peaks stored with zlib"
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
        sheet.beside(ax, 100, y, f"{arrays:.0f}% peak data", gap=-5)
        if text > 20:
            sheet.beside(ax, 0, y, f"{text:.0f}% XML text", gap=5, color=t["bg"])
    sheet.key(total + 0.22, [(("bar", "text"), "XML text"), (("bar", "arrays"), "peak data: m/z, intensity, and other arrays"),
                             (None, named(files, "mzarc exact").replace(" exact", ""))])
    return sheet.png()


def network(files, theme):
    """When compressing takes less time than sending the file as it is."""
    left, label, gap, top, height = 0.86, 0.95, 0.10, 0.40, 3.0
    sheet = Sheet(theme, "When compressing a file before sending it saves time", "Total time to compress a file, send it, and decompress "
                  "it, compared with sending the mzML as it is (dashed line). Where a tool's line is left of the dashed one, compressing "
                  "is faster at that connection speed.", top + height + 0.86)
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
        sheet.words(x, 0.26, file["label"], size=10, weight="bold")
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
    sheet.small(MARGIN, 0.11, "connection")
    sheet.small(MARGIN, 0.26, "speed")
    sheet.small(MARGIN + left, top + height + 0.40, "total time, % of the time to send the mzML as it is, lower is better")
    sheet.key(top + height + 0.68, [(None, named(files, n)) for n in MAIN])
    return sheet.png()


def threads(files, theme):
    """What four threads change for the tools that can use them."""
    group, top, space, room = 0.40, 0.46, 0.30, 0.36
    tools = ["mzarc exact", "mzarc lossy", "zstd -3", "pigz -6", "xz -6", "MScompress"]
    tops, rows, total = rows_of(files, tools, group)
    total += 0.05
    sheet = Sheet(theme, "What four threads change", "The number at the right of each row compares four threads with one: 2.8x is 2.8 "
                  "times the speed, or 2.8 times the memory. mzarc always uses one thread. pigz is a gzip that can use several.",
                  top + total + 0.78)
    t = sheet.t
    width = (WIDTH - 2 * MARGIN - NAMES - space * 2) / 3
    for c, (head, unit, key) in enumerate((("Compress", "MiB/s, higher is better", "encode_rate"),
                                           ("Decompress", "MiB/s, higher is better", "decode_rate"),
                                           ("Memory", "peak MiB, lower is better", "memory"))):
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
        sheet.small(x, 0.38, unit)
        sheet.small(x + width, 0.38, "change", ha="right")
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
    marks = [(("o", "peer"), "one thread"), (("o", "peer", True), "four threads")]
    sheet.key(top + total + 0.44, marks, [(None, named(files, n)) for n in tools])
    return sheet.png()


def draw_all(files):
    """The bytes of every PNG by its name. The figure on what files are made of adds one whose arrays are not compressed."""
    timed = [f for f in files if f["timed"]]
    plain = [f for f in files if f["arrays"] == "plain" and int(f["spectra"])]
    contrast = [max(plain, key=gain)] if plain else []
    plan = {"overview": (overview, timed), "files": (many_files, files), "parts": (parts, timed + contrast),
            "network": (network, timed), "threads": (threads, timed)}
    return {f"{FILES[name]}-{theme}.png": draw(shown, theme) for name, (draw, shown) in plan.items() for theme in THEMES}
