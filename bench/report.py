"""The report and figures for one benchmark run directory.

    bench/venv/bin/python -I bench/report.py RUN_DIR [--sanity]

RUN_DIR holds what bench/run.sh wrote: context.tsv and rows.tsv, one row for each method. This writes
RUN_DIR/report.md and, unless --sanity, the figure pairs under RUN_DIR/figures/. Every number in the
report comes from those rows; the tables round them, the TSV file keeps full precision.
"""

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import figures as fx  # noqa: E402

RESTORES = {"exact": "same bytes", "values": "same values", "lossy": "within bounds"}
SPREAD_LIMIT = 5.0  # an IQR above this share of the median marks a timing to repeat
CLOSE = 1.2  # the same program can differ by this much from one day to another
DAYS = f"speeds within {100 * (CLOSE - 1):.0f}% of each other count as equal"


def pct(value):
    return f"{value:.2f}%"


def num(value, digits=2):
    return f"{value:,.{digits}f}"


def batches(rows):
    """The tools of the rows by day and number of runs: [(day, runs, [version, ...]), ...], newest first."""
    out = {}
    for r in rows:
        versions = out.setdefault((r["measured"], int(r["samples"])), [])
        if r["version"] not in versions:
            versions.append(r["version"])
    return [(day, runs, versions) for (day, runs), versions in sorted(out.items(), reverse=True)]


def versus(own, other):
    if own <= other:
        return f"{100 * (other - own) / other:.2f}% smaller than"
    return f"{100 * (own - other) / other:.2f}% larger than"


class Report:
    def __init__(self, directory, sanity):
        self.dir = Path(directory)
        self.sanity = sanity
        self.ctx, self.sections = fx.load_result(self.dir)
        self.mzml_bytes = int(self.ctx["mzml_bytes"])
        self.workers = self.ctx["threads"]
        self.lines = []

    def row(self, kind, method):
        """The row of `method`, or None when the run could not measure it."""
        return next((r for r in self.sections[kind] if r["method"] == method), None)

    def out(self, *lines):
        self.lines.extend(lines)

    # ---- text ---------------------------------------------------------------

    def findings(self):
        exact = self.row("exact", "mzarc exact")
        peers = [r for r in self.sections["exact"] if not fx.is_mzarc(r["method"])]
        single = [r for r in peers if not r["parallel"]]
        smallest = min(peers, key=lambda r: r["bytes"])
        fast = max(single, key=lambda r: r["enc_rate"] * r["dec_rate"])
        self.out(
            f"- **Whole document, byte exact:** `mzarc exact` writes {num(fx.mib(exact['bytes']))} MiB, "
            f"{pct(exact['percent'])} of the mzML, {versus(exact['bytes'], smallest['bytes'])} the smallest "
            f"general-purpose archive, `{smallest['method']}` ({pct(smallest['percent'])}). It encodes at "
            f"{num(exact['enc_rate'])} MiB/s and decodes at {num(exact['dec_rate'])} MiB/s, `{fast['method']}`, the fastest "
            f"other on one thread, at {num(fast['enc_rate'])} and {num(fast['dec_rate'])} MiB/s. Its peak RSS is "
            f"{num(exact['enc_rss'])} and {num(exact['dec_rss'])} MiB.")
        ms = self.row("values", "MScompress -t1")
        if ms is None:
            self.out("- **Same values, other bytes:** `MScompress -t1` is not measured on this input (see Not measured).")
        else:
            self.out(
                f"- **Same values, other bytes:** `MScompress -t1` writes {num(fx.mib(ms['bytes']))} MiB, "
                f"{pct(ms['percent'])} of the mzML, and restores the values but not the bytes. `mzarc exact` is "
                f"{versus(exact['bytes'], ms['bytes'])} that, encodes {exact['enc_rate'] / ms['enc_rate']:.1f} times as "
                f"fast, and decodes {exact['dec_rate'] / ms['dec_rate']:.0f} times as fast.")
        lossy = self.row("lossy", "mzarc lossy")
        self.out(
            f"- **Lossy:** `mzarc lossy` writes {num(fx.mib(lossy['bytes']))} MiB, {pct(lossy['percent'])} of the mzML, "
            f"{versus(lossy['bytes'], exact['bytes'])} the exact archive. It encodes at {num(lossy['enc_rate'])} MiB/s "
            f"and decodes at {num(lossy['dec_rate'])} MiB/s, with {num(lossy['enc_rss'])} and {num(lossy['dec_rss'])} MiB "
            f"peak RSS. {self.errors()}")

    def errors(self):
        """What the lossy archive changed at most, as the comparison of every array found it."""
        mz, intensity = float(self.ctx["lossy_mz_error"]), float(self.ctx["lossy_intensity_error"])
        moved = f"no m/z changed by more than {mz:.7f}".rstrip("0") + " Da" if mz else "no m/z changed"
        return f"Of all its peaks, {moved}, and no intensity by more than {100 * intensity:.4f}%."

    def main_table(self, rows):
        self.out(
            "| Method | Threads | Restores | Size (MiB) | % of mzML | Encode MiB/s | Decode MiB/s | Encode RSS (MiB) | Decode RSS (MiB) |",
            "| --- | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |")
        for r in rows:
            self.out(f"| {r['method']} | {r['threads']} | {RESTORES[r['kind']]} | {num(fx.mib(r['bytes']))} | {pct(r['percent'])} | "
                     f"{num(r['enc_rate'])} | {num(r['dec_rate'])} | {num(r['enc_rss'])} | {num(r['dec_rss'])} |")
        self.out("")

    def timing_table(self, rows):
        self.out(
            "| Method | Encode (ms) | IQR (ms) | Decode (ms) | IQR (ms) |",
            "| --- | ---: | ---: | ---: | ---: |")
        for r in rows:
            self.out(f"| {r['method']} | {num(r['enc_ms'], 1)} | {num(r['enc_iqr'], 1)} | "
                     f"{num(r['dec_ms'], 1)} | {num(r['dec_iqr'], 1)} |")
        self.out("")

    def spread(self):
        rows = self.all_rows()
        noisy = []
        for r in rows:
            for side in ("enc", "dec"):
                share = 100 * r[f"{side}_iqr"] / r[f"{side}_ms"] if r[f"{side}_ms"] > 0 else 0
                if share > SPREAD_LIMIT:
                    noisy.append((share, f"`{r['method']}` {'encode' if side == 'enc' else 'decode'}"))
        total = 2 * len(rows)
        if not noisy:
            return f"- Spread: every one of the {total} timings has an IQR at or below {SPREAD_LIMIT:g}% of its median"
        worst = ", ".join(f"{label} {share:.1f}%" for share, label in sorted(noisy, reverse=True)[:3])
        verb, their = ("has", "its") if len(noisy) == 1 else ("have", "their")
        return (f"- Spread: {len(noisy)} of {total} timings {verb} an IQR above {SPREAD_LIMIT:g}% of {their} median "
                f"(largest: {worst})")

    def write(self):
        c = self.ctx
        name = c["source_name"]
        self.out("<!-- markdownlint-disable MD013 MD033 MD041 -->", "")
        if self.sanity:
            self.out(f"# Harness sanity check: {name}", "",
                     "This parser-example run checks command wiring and round trips. Its sizes, timings, and memory "
                     "are not benchmark evidence.", "")
        else:
            self.out(f"# {name}", "",
                     f"{num(fx.mib(self.mzml_bytes))} MiB of mzML holding {int(c['spectra']):,} spectra "
                     f"and {int(c['peaks']):,} peaks. Every method "
                     "reads this file and every percentage and speed is relative to its size, so the rows compare "
                     "directly.", "",
                     "## Key findings", "")
            self.findings()
            self.out("", fx.picture("figures/tradeoff", "Archive size against encode and decode speed for every "
                                    "method on this file"), "")
        self.out("## Archives", "",
                 "The column Restores says what comes back: the same bytes, the same values in other bytes, or "
                 "values within the limits of the lossy mode. `cmp` checks the first, and `validation/compare.zig` "
                 "the other two, by comparing every array of the restored file with the original.", "")
        self.main_table(self.all_rows())
        self.timing_table(self.all_rows())
        if self.sections["failed"]:
            self.out("Not measured, because the method's own output failed its check:", "")
            for r in self.sections["failed"]:
                self.out(f"- `{r['method']}`: {r['note']}.")
            self.out("")
        if not self.sanity:
            self.out(fx.picture("figures/memory", "Peak RSS of every method on this file, encode and decode"), "")
        rows = self.all_rows() + self.sections["failed"]
        self.out("## Run context", "",
                 f"- Source: `{c['source']}`")
        for day, runs, versions in batches(rows):
            self.out(f"- Measured on {day}, {runs} run{'s' if runs != 1 else ''} of each command after one that is not "
                     f"timed: {', '.join(f'`{v}`' for v in versions)}")
        self.out(f"- mzarc: commit `{c['commit']}`, stripped ReleaseFast, single-threaded; Zig `{c['zig']}`, zmz `{c['zmz']}`",
                 f"- Host: {c['cpu']}; {c['host']}; governor {c['governor']}",
                 f"- Load average (1, 5, 15 min): {c['load_start']} before mzarc's runs, {c['load_end']} after them",
                 f"- Parallel rows: {self.workers} workers, marked `[P]`; the Threads column gives encode / decode",
                 "- Timing: median wall time with its interquartile range (IQR); MiB/s is the mzML size divided by "
                 "the median",
                 f"- Peak RSS: median of the process, by `{c['zebrac']}`",
                 self.spread(), "")
        self.out("## Validation boundaries", "",
                 "- `mzarc exact`, gzip, pigz, zstd, and xz reproduce the mzML file byte for byte.",
                 "- MScompress restores every array with the same values, not necessarily the document's bytes.",
                 "- `mzarc lossy` restores every peak unchanged or within its limit, and every other byte of the "
                 "document; the test suite checks the latter.", "")
        self.out("## Limits", "",
                 "- One file and one acquisition shape; the benchmark index compares several.",
                 "- The lossy row trades bounded spectrum error for size; it is no lossless result.",
                 "- A tool is measured again only when it or the file has changed, so rows of different days stand side "
                 f"by side. The host is the same, its speed on a day is not: {DAYS}.",
                 "- The runner does not clear filesystem caches, randomize operation order, isolate CPUs, or control "
                 "system load and CPU frequency. The load average and spread lines show how quiet the run was.",
                 "- Wall time and RSS are measurements from one host, not portable guarantees.", "")
        self.out("## Machine-readable rows", "",
                 "[rows.tsv](rows.tsv) has every measured number in full precision, and [context.tsv](context.tsv) the "
                 "run around them." + (" They are sanity output, not benchmark evidence." if self.sanity else ""))
        text = "\n".join(align_tables(self.lines)) + "\n"
        (self.dir / "report.md").write_text(text)

    # ---- figures ------------------------------------------------------------

    def all_rows(self):
        return [r for kind in ("exact", "values", "lossy") for r in self.sections[kind]]

    def tradeoff(self, theme):
        rows = [r for r in self.all_rows() if not r["parallel"] and r["method"] != "pigz -6 -p1"]
        fig, axes = fx.frame(theme, 1, 2, 12.5, 5.6, sharey=True)
        top = max(r["percent"] for r in rows)
        for ax, side, title in ((axes[0][0], "enc", "Encode"), (axes[0][1], "dec", "Decode")):
            rates = [r[f"{side}_rate"] for r in rows]
            for r in rows:
                fx.mark(ax, r[f"{side}_rate"], r["percent"], r["method"], r["kind"], theme)
            ax.set_xscale("log")
            fx.log_axis(ax.xaxis)
            ax.set_xlim(*fx.log_limits(rates, 1.5))
            ax.set_ylim(0, top * 1.12)
            label_points(ax, [(r[f"{side}_rate"], r["percent"], fx.plain_name(r["method"]), fx.is_mzarc(r["method"]))
                              for r in rows], theme)
            fx.panel_title(ax, title, theme)
            fx.axis_label(ax, theme, x="MiB of mzML per second, log scale")
            ax.yaxis.set_major_formatter(fx.FuncFormatter(lambda v, _: f"{v:g}%"))
        fx.axis_label(axes[0][0], theme, y="archive size, % of the mzML")
        c = self.ctx
        fx.finish(fig, self.dir / "figures" / "tradeoff", theme,
                  f"Archive size against speed: {c['source_name']}",
                  f"{num(fx.mib(self.mzml_bytes))} MiB mzML, {int(c['spectra']):,} spectra. Speed is the mzML size over the "
                  "median wall time, so every method shares one scale. Lower right is better. Single-threaded runs; the "
                  "tables add the parallel ones.",
                  handles=fx.legend_handles(theme, ["exact", "values", "lossy"], parallel=False))

    def memory(self, theme):
        t = fx.THEMES[theme]
        rows = self.all_rows()
        fig, axes = fx.frame(theme, 1, 2, 12.5, 0.36 * len(rows) + 1.6, grid="x", sharey=True)
        ys = list(range(len(rows)))[::-1]
        for ax, side, title in ((axes[0][0], "enc", "Encode"), (axes[0][1], "dec", "Decode")):
            values = [r[f"{side}_rss"] for r in rows]
            lo, hi = fx.log_limits(values, 1.8)
            for y, r in zip(ys, rows):
                v = r[f"{side}_rss"]
                ax.hlines(y, lo, v, color=t["grid"], linewidth=1.0, zorder=1)
                fx.mark(ax, v, y, r["method"], r["kind"], theme, size=7.5)
                ax.annotate(f"{v:.3g}", (v, y), xytext=(7, 0), textcoords="offset points", va="center",
                            fontsize=7.8, color=t["ink"])
            ax.set_xscale("log")
            fx.log_axis(ax.xaxis)
            ax.set_xlim(lo, hi * 1.6)
            ax.set_ylim(-0.7, len(rows) - 0.3)
            fx.panel_title(ax, title, theme)
            fx.axis_label(ax, theme, x="peak RSS (MiB), log scale")
            ax.tick_params(axis="y", length=0)
        axes[0][0].set_yticks(ys)
        axes[0][0].set_yticklabels([r["method"] for r in rows], fontsize=8.5, color=t["ink"])
        fx.finish(fig, self.dir / "figures" / "memory", theme,
                  f"Peak memory: {self.ctx['source_name']}",
                  "Median peak resident set size of each process.",
                  handles=fx.legend_handles(theme, ["exact", "values", "lossy"]))

    def draw(self):
        (self.dir / "figures").mkdir(exist_ok=True)
        for theme in fx.THEMES:
            self.tradeoff(theme)
            self.memory(theme)


def label_points(ax, points, theme):
    """Direct labels beside each mark: the first of several nearby spots that overlaps no other label,
    no mark, and stays inside the axes; mzarc's labels are placed first."""
    t = fx.THEMES[theme]
    fig = ax.figure
    fig.canvas.draw()
    renderer = fig.canvas.get_renderer()
    to_px = ax.transData.transform
    frame = ax.get_window_extent(renderer)
    marks = [to_px((x, y)) for x, y, _, _ in points]
    radius = 9 * fig.dpi / 72
    taken = []
    spots = [(8, 0, "left", "center"), (-8, 0, "right", "center"), (0, 9, "center", "bottom"),
             (0, -9, "center", "top")]
    for step in (12, 24, 36, 48):
        spots += [(8, step, "left", "center"), (8, -step, "left", "center"),
                  (-8, step, "right", "center"), (-8, -step, "right", "center")]

    def clashes(box, own):
        outside = box.x0 < frame.x0 or box.x1 > frame.x1 or box.y0 < frame.y0 or box.y1 > frame.y1
        return (10 * outside + sum(box.overlaps(other) for other in taken)
                + sum(i != own and box.x0 - radius < mx < box.x1 + radius and box.y0 - radius < my < box.y1 + radius
                      for i, (mx, my) in enumerate(marks)))

    order = sorted(range(len(points)), key=lambda i: not points[i][3])
    for i in order:
        x, y, text, own = points[i]
        best = None
        for spot in spots:
            note = place(ax, x, y, text, own, spot, t)
            box = note.get_window_extent(renderer).expanded(1.04, 1.15)
            note.remove()
            score = clashes(box, i)
            if best is None or score < best[0]:
                best = (score, spot, box)
            if score == 0:
                break
        place(ax, x, y, text, own, best[1], t)
        taken.append(best[2])


def place(ax, x, y, text, own, spot, t):
    dx, dy, ha, va = spot
    return ax.annotate(text, (x, y), xytext=(dx, dy), textcoords="offset points", ha=ha, va=va, fontsize=7.8,
                       color=t["ink"], fontweight="bold" if own else "normal", zorder=6,
                       arrowprops=dict(arrowstyle="-", color=t["muted"], linewidth=0.5, shrinkA=0, shrinkB=5)
                       if abs(dy) > 9 else None)


def align_tables(lines):
    """Pads every Markdown table so its columns line up in the source."""
    out, table = [], []

    def flush():
        if not table:
            return
        cells = [[c.strip() for c in row.strip().strip("|").split("|")] for row in table]
        width = [max(len(r[i]) for r in cells if i < len(r)) for i in range(len(cells[0]))]
        right = [cells[1][i].endswith(":") for i in range(len(width))]
        for i, w in enumerate(width):
            width[i] = max(w, 3 + right[i])
        for n, r in enumerate(cells):
            if n == 1:
                parts = [("-" * (w - 1) + ":") if right[i] else "-" * w for i, w in enumerate(width)]
            else:
                parts = [c.rjust(width[i]) if right[i] else c.ljust(width[i]) for i, c in enumerate(r)]
            out.append("| " + " | ".join(parts) + " |")
        table.clear()

    for line in lines:
        if line.startswith("|"):
            table.append(line)
        else:
            flush()
            out.append(line)
    flush()
    return out


def main(argv):
    if len(argv) not in (1, 2) or (len(argv) == 2 and argv[1] != "--sanity"):
        print(__doc__.strip().splitlines()[2].strip(), file=sys.stderr)
        return 2
    report = Report(argv[0], sanity=len(argv) == 2)
    if not report.sanity:
        report.draw()
    report.write()
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
