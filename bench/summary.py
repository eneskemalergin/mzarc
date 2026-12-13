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
from report import CLOSE, DAYS, align_tables, batches, num, pct  # noqa: E402

# The single-threaded rows the summary compares, in display order: (row file, method, label, marker).
TOOLS = [
    ("exact", "mzarc exact", "mzarc exact", "o"),
    ("lossy", "mzarc lossy", "mzarc lossy", "D"),
    ("exact", "gzip -6", "gzip -6", "v"),
    ("exact", "zstd -3 --single-thread", "zstd -3", "^"),
    ("exact", "xz -6 -T1", "xz -6", "X"),
    ("values", "MScompress -t1", "MScompress", "P"),
]
EVERY = [label for _, _, label, _ in TOOLS]
PEERS = EVERY[2:]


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
            ctx, sections = fx.load_result(self.bench / "results" / i["label"])
            rows = {}
            for kind, method, label, _ in TOOLS:
                # None when the run could not measure the method; a row of the kind `failed` says why.
                rows[label] = next((r for r in sections[kind] if r["method"] == method), None)
            self.data[i["label"]] = dict(ctx=ctx, rows=rows, failed=sections["failed"],
                                         all=[r for kind in sections.values() for r in kind])
        self.labels = [i["label"] for i in self.inputs]

    def value(self, label, tool, key):
        row = self.data[label]["rows"][tool]
        return None if row is None else row[key]

    def failures(self):
        """One line per method an input's run could not measure."""
        return [f"- **{label}:** `{r['method']}` is not measured: {r['note']}."
                for label in self.labels for r in self.data[label]["failed"]]

    def lossy_errors(self):
        """The largest changes that the lossy archives made on any input."""
        found = [self.data[label]["ctx"] for label in self.labels]
        mz = max(float(c["lossy_mz_error"]) for c in found)
        intensity = max(float(c["lossy_intensity_error"]) for c in found)
        return f"no m/z changed by more than {mz:.6f} Da, and no intensity by more than {100 * intensity:.3f}%."

    # ---- figures ------------------------------------------------------------

    def dots(self, ax, tools, key, theme, log=False, fmt=None):
        """One row per input, one mark per tool in a lane of its own; mzarc's values labeled."""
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
                if own:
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
        fig, axes = fx.frame(theme, 1, 1, 12.5, height, grid="x")
        ax = axes[0][0]
        self.dots(ax, EVERY, "percent", theme, fmt=lambda v: f"{v:.1f}%")
        fx.axis_label(ax, theme, x="archive size, % of the mzML")
        ax.xaxis.set_major_formatter(fx.FuncFormatter(lambda v, _: f"{v:g}%"))
        fx.finish(fig, self.bench / "summary" / "01-size", theme, "Archive size on each input",
                  "Smaller is better. The archives restore the mzML file byte for byte, but MScompress its values in "
                  "other bytes, and mzarc lossy with rounded peaks. mzarc's sizes labeled.",
                  handles=self.handles(theme, EVERY))

    def speed_figure(self, theme):
        height = 0.95 * len(self.labels) + 1.6
        fig, axes = fx.frame(theme, 1, 2, 12.5, height, grid="x", sharey=True)
        fig.subplots_adjust(wspace=0.08)
        for ax, key, title in ((axes[0][0], "enc_rate", "Encode"), (axes[0][1], "dec_rate", "Decode")):
            self.dots(ax, EVERY, key, theme, log=True, fmt=lambda v: f"{v:.0f}")
            fx.panel_title(ax, title, theme)
            fx.axis_label(ax, theme, x="MiB of mzML per second, log scale")
        fx.finish(fig, self.bench / "summary" / "02-speed", theme, "Speed on each input",
                  "Faster is right. The mzML size over the median wall time, every tool on one thread. "
                  "mzarc's speeds labeled.",
                  handles=self.handles(theme, EVERY))

    def memory_figure(self, theme):
        height = 0.95 * len(self.labels) + 1.6
        fig, axes = fx.frame(theme, 1, 2, 12.5, height, grid="x", sharey=True)
        fig.subplots_adjust(wspace=0.08)
        for ax, key, title in ((axes[0][0], "enc_rss", "Encode"), (axes[0][1], "dec_rss", "Decode")):
            self.dots(ax, EVERY, key, theme, log=True, fmt=lambda v: f"{v:.2g}")
            fx.panel_title(ax, title, theme)
            fx.axis_label(ax, theme, x="peak RSS (MiB), log scale")
        fx.finish(fig, self.bench / "summary" / "03-memory", theme, "Peak memory on each input",
                  "Lower is better. Median peak resident set size. mzarc's values labeled.",
                  handles=self.handles(theme, EVERY))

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
            for peer in PEERS:
                if self.value(label, peer, "bytes") is None:
                    continue
                for key, words in (("bytes", "is smaller"), ("enc_rate", "encodes faster"),
                                   ("dec_rate", "decodes faster")):
                    own, other = self.value(label, "mzarc exact", key), self.value(label, peer, key)
                    better = other < own if key == "bytes" else other > CLOSE * own
                    if better:
                        ratio = own / other if key == "bytes" else other / own
                        lines.append(f"- **{label}:** `{peer}` {words} than `mzarc exact` "
                                     f"({ratio:.2f}x)." if key != "bytes" else
                                     f"- **{label}:** `{peer}` is {100 * (own - other) / own:.1f}% smaller than "
                                     "`mzarc exact`.")
        return lines or ["- Nowhere on these inputs."]

    def write(self):
        out = ["<!-- markdownlint-disable MD013 MD033 MD041 -->", "", "# Benchmarks", "",
               f"How mzarc compares with the tools people use to shrink mzML files, on {in_words(len(self.inputs))} inputs of different "
               "shapes. Every method reads the mzML file and every size and speed is relative to it, so the rows "
               "compare directly. Each input's report holds the detail: the parallel runs and the timing spread.", ""]
        out += self.table(["Input", "Dataset", "Shape", "mzML (MiB)", "Spectra", "Peaks"], [
            [f"[{i['label']}]", i["dataset"], i["shape"],
             num(fx.mib(int(self.data[i["label"]]["ctx"]["mzml_bytes"]))),
             f"{int(self.data[i['label']]['ctx']['spectra']):,}", f"{int(self.data[i['label']]['ctx']['peaks']):,}"]
            for i in self.inputs], left=3)
        out += ["", "## Size", "", fx.picture("summary/01-size", "Archive size as a share of the mzML, per input "
                                              "and tool"), ""]
        out += self.table(["Input"] + EVERY, [
            [label] + [cell(self.value(label, tool, "percent"), pct) for tool in EVERY]
            for label in self.labels])
        out += ["", "- Archive size as a share of the mzML file. `mzarc exact`, gzip, zstd, and xz restore it byte for "
                "byte, MScompress the same values in other bytes.",
                "- `mzarc lossy` rounds the peaks and keeps everything else. Of all peaks of these inputs "
                + self.lossy_errors()] + self.failures() + [""]
        out += ["## Speed", "", fx.picture("summary/02-speed", "Encode and decode speed per input and tool"), ""]
        for key, words in (("enc_rate", "Encode"), ("dec_rate", "Decode")):
            out += self.table([f"{words} (MiB/s)"] + EVERY, [
                [label] + [cell(self.value(label, tool, key), lambda v: num(v, 1)) for tool in EVERY] for label in self.labels])
            out += [""]
        out += ["- MiB of mzML per second at the median wall time, every tool on one thread.", ""]
        out += ["## Memory", "", fx.picture("summary/03-memory", "Peak memory per input and tool"), ""]
        for key, words in (("enc_rss", "Encode"), ("dec_rss", "Decode")):
            out += self.table([f"{words} RSS (MiB)"] + EVERY, [
                [label] + [cell(self.value(label, tool, key), num) for tool in EVERY] for label in self.labels])
            out += [""]
        out += ["- Median peak resident set size.", ""]
        out += ["## Where mzarc is not best", "",
                "Each peer on one thread against `mzarc exact`:", ""]
        out += self.not_best()
        out += ["", "## How the numbers are taken", "",
                "- `bench/run.sh` measures one input: it builds the stripped ReleaseFast binary, runs each command "
                "once without timing and then a number of times under zebrac, each time into a file that does not "
                "exist yet, and checks what comes back. The median counts.",
                "- mzarc is measured anew for every version. The rows of the other tools stay, because neither they nor "
                f"the files change. The machine is the same, its speed on a day is not: {DAYS}. Each report names the "
                "days and flags timings whose spread is wide.",
                "- `cmp` checks the archives that restore the mzML byte for byte. For MScompress and the lossy archive, "
                "`validation/compare.zig` compares every array of the restored file with the original.",
                "- mzarc is single-threaded. Each report adds pigz, zstd, xz, and MScompress on four workers, "
                "marked `[P]`.", ""]
        out += ["## Run it", "", "```bash", "bash bench/setup.sh          # bench/venv for the report and figures",
                "bash tools/build_mscompress.sh   # the MScompress peer, once",
                "bash bench/run.sh --samples 15 ~/Github/data/mzml/PXD075509/15HCD_1.mzML",
                "bench/venv/bin/python -I bench/summary.py", "```", "",
                "- `run.sh` needs Zig 0.16.0, zebrac 0.6.2, gzip, pigz, zstd, xz, and jq on `PATH`, and MScompress "
                "at `tools/bin/mscompress-msz` ([tools/README.md](../tools/README.md)). zebrac is Linux-only and needs "
                "`perf_event_open`; the runner has no fallback measurement source.",
                "- The rows of the other tools are kept in ignored `tmp/bench/cache/`, so only the first run on a file "
                "takes long: `xz -6` alone needs minutes for a large one. `--peers` measures them anew.",
                "- A run writes to ignored `tmp/bench/runs/`, under a name that ends in `.partial` until it finishes. "
                "An accepted run is copied to `results/LABEL/`, and `summary.py` rebuilds this page from those "
                "directories; `report.py` redraws one input's report and figures from its rows.",
                "- `bash bench/run.sh --check` runs the harness on the tiny parser example in the data root "
                "(`~/Github/data/mzml`, or `MZARC_DATA`): complete, with rows used again, and with a peer that fails. Parser examples need "
                "`--sanity`, which labels the report as a wiring check and draws no figures.",
                "- Only the figures and reports use Python, from the pinned `bench/venv`; the mzarc build, its "
                "tests, and the measurements do not.", ""]
        rows = [r for label in self.labels for r in self.data[label]["all"]]
        c = self.data[self.labels[0]]["ctx"]
        out += ["## Versions", ""]
        days = {}
        for day, runs, versions in batches(rows):
            days.setdefault((day, tuple(versions)), []).append(runs)
        for (day, versions), runs in days.items():
            times = f"{min(runs)} to {max(runs)}" if min(runs) < max(runs) else f"{runs[0]}"
            out.append(f"- {', '.join(f'`{v}`' for v in versions)}: {day}, {times} timed runs of each command")
        out += [f"- {c['cpu']}; {c['host']}; `{c['zebrac']}`", ""]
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
