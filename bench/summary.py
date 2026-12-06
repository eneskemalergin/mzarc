"""The benchmark index: bench/README.md and its figures, from the accepted per-input results.

    bench/venv/bin/python -I bench/summary.py [BENCH_DIR]

BENCH_DIR (default: this script's directory) holds inputs.tsv, which names each input and its
result directory under results/, and results/LABEL/ for each, as bench/run.sh wrote it. This
writes BENCH_DIR/README.md and the figure pairs under BENCH_DIR/summary/. Every number comes
from the result rows; nothing is typed in by hand.
"""

import csv
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import figures as fx  # noqa: E402
from report import align_tables, num, pct  # noqa: E402

# The single-threaded rows the summary compares, in display order: (row file, method, label, marker).
TOOLS = [
    ("exact", "mzarc exact", "mzarc exact", "o"),
    ("exact", "gzip -6", "gzip -6", "v"),
    ("exact", "zstd -3 --single-thread", "zstd -3", "^"),
    ("exact", "xz -6 -T1", "xz -6", "X"),
    ("lossy", "mzarc lossy", "mzarc lossy", "D"),
    ("spectra", "mzarc spectra", "mzarc spectra", "s"),
    ("spectra", "MScompress -t1", "MScompress", "P"),
]
DOCUMENT = ["mzarc exact", "gzip -6", "zstd -3", "xz -6", "mzarc lossy"]
SPECTRA = ["mzarc spectra", "MScompress"]
EXACT_PEERS = ["gzip -6", "zstd -3", "xz -6"]


def in_words(n):
    """A small count in words."""
    return ["no", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine"][n] if n < 10 else str(n)


def cell(value, fmt):
    """A table cell; `n/a` for a method the input's run could not measure."""
    return "n/a" if value is None else fmt(value)


class Summary:
    def __init__(self, bench):
        self.bench = Path(bench)
        with open(self.bench / "inputs.tsv", newline="") as f:
            self.inputs = list(csv.DictReader(f, delimiter="\t"))
        self.data = {}
        for i in self.inputs:
            ctx, sections, steps, errors = fx.load_result(self.bench / "results" / i["label"])
            rows = {}
            for kind, method, label, _ in TOOLS:
                # None when the run could not measure the method (its failures.tsv says why).
                rows[label] = next((r for r in sections[kind] if r["method"] == method), None)
            self.data[i["label"]] = dict(ctx=ctx, rows=rows, steps=steps, errors=errors, sections=sections)
        self.labels = [i["label"] for i in self.inputs]

    def value(self, label, tool, key):
        row = self.data[label]["rows"][tool]
        return None if row is None else row[key]

    def failures(self):
        """One line per method an input's run could not measure."""
        return [f"- **{label}:** `{f['method']}` is not measured: {f['reason']}."
                for label in self.labels for f in self.data[label]["ctx"]["failures"]]

    # ---- figures ------------------------------------------------------------

    def dots(self, ax, tools, key, theme, log=False, fmt=None):
        """One row per input, one mark per tool on a thin range line; mzarc's values labeled."""
        t = fx.THEMES[theme]
        ys = list(range(len(self.labels)))[::-1]
        marker = {label: m for _, _, label, m in TOOLS}
        values = []
        for y, label in zip(ys, self.labels):
            row = [self.value(label, tool, key) for tool in tools]
            values += [v for v in row if v is not None]
            # Each tool keeps its own lane inside the input's band, so equal values stay visible.
            lanes = [y + 0.3 - 0.6 * k / max(1, len(tools) - 1) for k in range(len(tools))]
            for tool, v, lane in zip(tools, row, lanes):
                if v is None:
                    continue
                own = fx.is_mzarc(tool)
                color = t["accent"] if own else t["peer"]
                ax.plot(v, lane, marker[tool], markersize=8.5, markerfacecolor=color,
                        markeredgecolor=t["bg"], markeredgewidth=0.8, linestyle="none", zorder=5 if own else 4)
                if tool == tools[0]:
                    ax.annotate(fmt(v), (v, lane), xytext=(7, 0), textcoords="offset points", ha="left",
                                va="center", fontsize=7.8, fontweight="bold", color=t["ink"], zorder=6)
        if log:
            ax.set_xscale("log")
            fx.log_axis(ax.xaxis)
            ax.set_xlim(*fx.log_limits(values, 1.5))
        else:
            ax.set_xlim(0, max(values) * 1.08)
        ax.set_ylim(-0.55, len(self.labels) - 0.45)
        ax.set_yticks(ys)
        ax.set_yticklabels(self.labels, fontsize=9, color=t["ink"])
        ax.tick_params(axis="y", length=0)
        for y in ys[:-1]:
            ax.axhline(y - 0.5, color=t["muted"], linewidth=0.6, alpha=0.5, zorder=0)

    def handles(self, theme, tools):
        t = fx.THEMES[theme]
        marker = {label: m for _, _, label, m in TOOLS}
        return [fx.Line2D([], [], marker=marker[tool], linestyle="none", markersize=8,
                          markerfacecolor=t["accent"] if fx.is_mzarc(tool) else t["peer"],
                          markeredgecolor=t["bg"], label=tool) for tool in tools]

    def size_figure(self, theme):
        height = 0.95 * len(self.labels) + 1.6
        fig, axes = fx.frame(theme, 1, 2, 12.5, height, grid="x", sharey=True)
        fig.subplots_adjust(wspace=0.08)
        self.dots(axes[0][0], DOCUMENT, "percent", theme, fmt=lambda v: f"{v:.1f}%")
        self.dots(axes[0][1], SPECTRA, "percent", theme, fmt=lambda v: f"{v:.1f}%")
        for ax, title in ((axes[0][0], "Whole document"), (axes[0][1], "Spectra only")):
            fx.panel_title(ax, title, theme)
            fx.axis_label(ax, theme, x="archive size, % of the mzML")
            ax.xaxis.set_major_formatter(fx.FuncFormatter(lambda v, _: f"{v:g}%"))
        fx.finish(fig, self.bench / "summary" / "01-size", theme, "Archive size on each input",
                  "Smaller is better. Whole document: the archive restores the mzML file, byte exact or, for mzarc "
                  "lossy, with bounded spectrum error. Spectra only: the archive restores the Dump V1 fields. "
                  "mzarc's value labeled.",
                  handles=self.handles(theme, DOCUMENT + SPECTRA))

    def speed_figure(self, theme):
        height = 0.95 * len(self.labels) + 1.6
        fig, axes = fx.frame(theme, 1, 2, 12.5, height, grid="x", sharey=True)
        fig.subplots_adjust(wspace=0.08)
        tools = ["mzarc exact", "gzip -6", "zstd -3", "xz -6", "mzarc spectra", "MScompress"]
        for ax, key, title in ((axes[0][0], "enc_rate", "Encode"), (axes[0][1], "dec_rate", "Decode")):
            self.dots(ax, tools, key, theme, log=True, fmt=lambda v: f"{v:.0f}")
            fx.panel_title(ax, title, theme)
            fx.axis_label(ax, theme, x="MiB of mzML per second, log scale")
        fx.finish(fig, self.bench / "summary" / "02-speed", theme, "Speed on each input",
                  "Faster is right. The mzML size over the median wall time, every tool on one thread; mzarc "
                  "spectra counts its mzarc dump conversion. mzarc exact's speed labeled.",
                  handles=self.handles(theme, tools))

    def memory_figure(self, theme):
        height = 0.95 * len(self.labels) + 1.6
        fig, axes = fx.frame(theme, 1, 2, 12.5, height, grid="x", sharey=True)
        fig.subplots_adjust(wspace=0.08)
        tools = ["mzarc exact", "gzip -6", "zstd -3", "xz -6", "mzarc spectra", "MScompress"]
        for ax, key, title in ((axes[0][0], "enc_rss", "Encode"), (axes[0][1], "dec_rss", "Decode")):
            self.dots(ax, tools, key, theme, log=True, fmt=lambda v: f"{v:.2g}")
            fx.panel_title(ax, title, theme)
            fx.axis_label(ax, theme, x="peak RSS (MiB), log scale")
        fx.finish(fig, self.bench / "summary" / "03-memory", theme, "Peak memory on each input",
                  "Lower is better. Median peak resident set size; mzarc spectra shows the larger of its two steps. "
                  "mzarc exact's value labeled.",
                  handles=self.handles(theme, tools))

    # ---- text ---------------------------------------------------------------

    def table(self, title_cells, rows, left=1):
        out = ["| " + " | ".join(title_cells) + " |",
               "| " + " | ".join(["---"] * left + ["---:"] * (len(title_cells) - left)) + " |"]
        out += ["| " + " | ".join(r) + " |" for r in rows]
        return out

    def not_best(self):
        """Every place a single-threaded peer beats the matching mzarc row, by input."""
        lines = []
        for label in self.labels:
            for peer in EXACT_PEERS:
                for key, words in (("bytes", "is smaller"), ("enc_rate", "encodes faster"),
                                   ("dec_rate", "decodes faster")):
                    own, other = self.value(label, "mzarc exact", key), self.value(label, peer, key)
                    better = other < own if key == "bytes" else other > own
                    if better:
                        ratio = own / other if key == "bytes" else other / own
                        lines.append(f"- **{label}:** `{peer}` {words} than `mzarc exact` "
                                     f"({ratio:.2f}x)." if key != "bytes" else
                                     f"- **{label}:** `{peer}` is {100 * (own - other) / own:.1f}% smaller than "
                                     "`mzarc exact`.")
            own, other = self.data[label]["rows"]["mzarc spectra"], self.data[label]["rows"]["MScompress"]
            if other is None:
                continue
            if other["bytes"] < own["bytes"]:
                lines.append(f"- **{label}:** `MScompress -t1` is {100 * (own['bytes'] - other['bytes']) / own['bytes']:.1f}% "
                             "smaller than `mzarc spectra`.")
            for key, words in (("enc_rate", "encodes"), ("dec_rate", "decodes")):
                if other[key] > own[key]:
                    lines.append(f"- **{label}:** `MScompress -t1` {words} faster than `mzarc spectra` "
                                 f"({other[key] / own[key]:.2f}x).")
        return lines or ["- Nowhere on these inputs."]

    def write(self):
        out = ["<!-- markdownlint-disable MD013 MD033 MD041 -->", "", "# Benchmarks", "",
               f"How mzarc compares with the tools people use to shrink mzML files, on {in_words(len(self.inputs))} inputs of different "
               "shapes. Every method reads the mzML file and every size and speed is relative to it, so the rows "
               "compare directly. Each input's report holds the detail: the parallel runs, timing spread, the "
               "steps of the spectra path, and the commands that check an archive.", ""]
        out += self.table(["Input", "Dataset", "Shape", "mzML (MiB)", "Spectra", "Peaks"], [
            [f"[{i['label']}]", i["dataset"], i["shape"],
             num(fx.mib(int(self.data[i["label"]]["ctx"]["mzml_bytes"]))),
             f"{int(self.data[i['label']]['ctx']['spectra']):,}", f"{int(self.data[i['label']]['ctx']['peaks']):,}"]
            for i in self.inputs], left=3)
        out += ["", "## Size", "", fx.picture("summary/01-size", "Archive size as a share of the mzML, per input "
                                              "and tool"), ""]
        out += self.table(["Input"] + DOCUMENT + SPECTRA, [
            [label] + [cell(self.value(label, tool, "percent"), pct) for tool in DOCUMENT + SPECTRA]
            for label in self.labels])
        out += ["", "- Archive size as a share of the mzML file. The first five restore the whole document, byte "
                "exact except `mzarc lossy`; `mzarc spectra` and MScompress restore the spectra only.",
                "- `mzarc lossy` keeps m/z and intensity within the format's bounds; each report gives the largest "
                "error observed."] + self.failures() + [""]
        tools = ["mzarc exact", "gzip -6", "zstd -3", "xz -6", "mzarc spectra", "MScompress"]
        out += ["## Speed", "", fx.picture("summary/02-speed", "Encode and decode speed per input and tool"), ""]
        for key, words in (("enc_rate", "Encode"), ("dec_rate", "Decode")):
            out += self.table([f"{words} (MiB/s)"] + tools, [
                [label] + [cell(self.value(label, tool, key), lambda v: num(v, 1)) for tool in tools] for label in self.labels])
            out += [""]
        out += ["- MiB of mzML per second at the median wall time, every tool on one thread.",
                "- `mzarc spectra` includes `mzarc dump`, the mzML conversion, in its encode; it decodes to Dump V1 "
                "records, where MScompress writes an mzML document.", ""]
        out += ["## Memory", "", fx.picture("summary/03-memory", "Peak memory per input and tool"), ""]
        for key, words in (("enc_rss", "Encode"), ("dec_rss", "Decode")):
            out += self.table([f"{words} RSS (MiB)"] + tools, [
                [label] + [cell(self.value(label, tool, key), num) for tool in tools] for label in self.labels])
            out += [""]
        out += ["- Median peak resident set size; `mzarc spectra` shows the larger of its two steps.", ""]
        out += ["## Where mzarc is not best", "",
                "Each single-threaded general-purpose compressor against `mzarc exact`, and MScompress against "
                "`mzarc spectra`:", ""]
        out += self.not_best()
        out += ["", "## How the numbers are taken", "",
                "- `bench/run.sh` measures one input: it builds the stripped ReleaseFast binary, checks every "
                "round trip before and after timing, and measures each operation with zebrac (one warmup, then a "
                "fixed number of samples: five on inputs under 100 MB, three on larger ones).",
                "- Every tool runs in the same batch on the same host, so they share its load; each report records "
                "the load average and flags timings whose spread is wide.",
                "- The whole-document archives must restore the mzML byte for byte. The spectra-only archives must "
                "restore the Dump V1 of the mzML byte for byte. The lossy archives must pass `mzarc validate` in "
                "their mode.",
                "- mzarc is single-threaded. Each report adds pigz, zstd, xz, and MScompress on four workers, "
                "marked `[P]`.", ""]
        out += ["## Run it", "", "```bash", "bash bench/setup.sh          # bench/venv for the report and figures",
                "bash tools/build_mscompress.sh   # the MScompress peer, once",
                "bash bench/run.sh --samples 5 ~/Github/data/mzml/PXD075509/15HCD_1.mzML",
                "bench/venv/bin/python -I bench/summary.py", "```", "",
                "- `run.sh` needs Zig 0.16.0, zebrac 0.6.2, gzip, pigz, zstd, xz, and jq on `PATH`, and MScompress "
                "at `tools/bin/mscompress-msz` ([tools/README.md](../tools/README.md)). zebrac is Linux-only and needs "
                "`perf_event_open`; the runner has no fallback measurement source.",
                "- Each operation is one direct zebrac command. The runner requires the reported arguments, sample "
                "counts, failure count, and units to match the request before it keeps a result.",
                "- The release version in `build.zig.zon` must match the latest released entry in `CHANGELOG.md`; "
                "every other tool's version is queried directly.",
                "- A run writes to ignored `tmp/bench/runs/`, under a name that ends in `.partial` until it finishes. "
                "An accepted run is copied to `results/LABEL/` without "
                "its zebrac JSON, and `summary.py` rebuilds this page from those directories; `report.py` redraws "
                "one input's report and figures from its rows.",
                "- `bash bench/run.sh --check` checks the harness on the tiny parser example in the data root "
                "(`~/Github/data/mzml`, or `MZARC_DATA`): argument rejection, output ownership, missing tools, "
                "failed validation, malformed zebrac results, and one complete sanity report. Parser examples need "
                "`--sanity`, which labels the report as a wiring check and draws no figures.",
                "- Only the figures and reports use Python, from the pinned `bench/venv`; the mzarc build, its "
                "tests, and the measurements do not.", ""]
        dates = sorted(self.data[label]["ctx"]["measured"][:10] for label in self.labels)
        commits = sorted({self.data[label]["ctx"]["commit"] for label in self.labels})
        c = self.data[self.labels[0]]["ctx"]
        out += ["## Versions", "",
                f"- mzarc `v{c['mzarc']}` at {', '.join(f'`{x}`' for x in commits)}; measured "
                f"{dates[0]}{'' if dates[0] == dates[-1] else ' to ' + dates[-1]}",
                f"- {c['cpu']}; {c['host']}",
                f"- `{c['zebrac']}`; `{c['gzip']}`; `{c['zstd']}`; `{c['xz']}`; `{c['mscompress']}`", ""]
        out += [f"[{label}]: results/{label}/report.md" for label in self.labels]
        (self.bench / "README.md").write_text("\n".join(align_tables(out)) + "\n")

    def run(self):
        (self.bench / "summary").mkdir(exist_ok=True)
        for theme in fx.THEMES:
            self.size_figure(theme)
            self.speed_figure(theme)
            self.memory_figure(theme)
        self.write()


if __name__ == "__main__":
    if len(sys.argv) > 2:
        print(__doc__.strip().splitlines()[2].strip(), file=sys.stderr)
        sys.exit(2)
    Summary(sys.argv[1] if len(sys.argv) == 2 else Path(__file__).resolve().parent).run()
