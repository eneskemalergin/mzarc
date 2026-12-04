"""The report and figures for one benchmark run directory.

    bench/venv/bin/python -I bench/report.py RUN_DIR [--sanity]

RUN_DIR holds what bench/run.sh measured: context.tsv, exact.tsv, spectra.tsv, lossy.tsv,
lossy-errors.tsv, and steps.tsv. This writes RUN_DIR/report.md and, unless --sanity, the figure
pairs under RUN_DIR/figures/. Every number in the report comes from those rows; the tables round
them, the TSV files keep full precision.
"""

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import figures as fx  # noqa: E402

SPREAD_LIMIT = 5.0  # an IQR above this share of the median marks a timing to repeat


def pct(value):
    return f"{value:.2f}%"


def num(value, digits=2):
    return f"{value:,.{digits}f}"


def threads(cls):
    """'single / single' -> '1 / 1'; 'fixed-4 / fixed-4 helpers' -> '4 / 4'."""
    parts = []
    for side in cls.split(" / "):
        side = side.replace(" helpers", "")
        parts.append("1" if side == "single" else side.removeprefix("fixed-"))
    return " / ".join(parts)


def ordinal(n):
    return {1: "the fastest", 2: "second-fastest", 3: "third-fastest"}.get(n, f"{n}th-fastest")


def standing(encode, decode):
    """'second-fastest in both directions', or '... to encode and ... to decode'."""
    if encode == decode:
        return f"{ordinal(encode)} in both directions"
    return f"{ordinal(encode)} to encode and {ordinal(decode)} to decode"


def versus(own, other):
    if own <= other:
        return f"{100 * (other - own) / other:.2f}% smaller than"
    return f"{100 * (own - other) / other:.2f}% larger than"


def times(own, other):
    """How many times faster `own` is than `other`, as words."""
    ratio = own / other
    if ratio >= 1:
        return f"{ratio:.2f}x the speed of"
    return f"{1 / ratio:.2f}x slower than"


class Report:
    def __init__(self, directory, sanity):
        self.dir = Path(directory)
        self.sanity = sanity
        self.ctx, self.sections, self.steps, self.errors = fx.load_result(self.dir)
        self.mzml_bytes = int(self.ctx["mzml_bytes"])
        self.dump_bytes = int(self.ctx["dump_bytes"])
        self.workers = self.ctx["threads"]
        self.lines = []

    def row(self, kind, method):
        """The row of `method`, or None when the run could not measure it (`failures.tsv`)."""
        return next((r for r in self.sections[kind] if r["method"] == method), None)

    def out(self, *lines):
        self.lines.extend(lines)

    # ---- text ---------------------------------------------------------------

    def findings(self):
        exact = self.row("exact", "mzarc exact")
        peers = [r for r in self.sections["exact"] if not fx.is_mzarc(r["method"])]
        single = [r for r in peers if not r["parallel"]]
        smallest = min(peers, key=lambda r: r["bytes"])
        fast_enc = max(single, key=lambda r: r["enc_rate"])
        fast_dec = max(single, key=lambda r: r["dec_rate"])
        enc_rank = 1 + sum(r["enc_rate"] > exact["enc_rate"] for r in single)
        dec_rank = 1 + sum(r["dec_rate"] > exact["dec_rate"] for r in single)
        if fast_enc is fast_dec:
            fastest = (f"`{fast_enc['method']}` is the fastest other at {num(fast_enc['enc_rate'])} and "
                       f"{num(fast_dec['dec_rate'])} MiB/s")
        else:
            fastest = (f"the fastest others are `{fast_enc['method']}` at {num(fast_enc['enc_rate'])} MiB/s encode "
                       f"and `{fast_dec['method']}` at {num(fast_dec['dec_rate'])} MiB/s decode")
        self.out(
            f"- **Whole document, byte exact:** `mzarc exact` writes {num(fx.mib(exact['bytes']))} MiB, "
            f"{pct(exact['percent'])} of the mzML, {versus(exact['bytes'], smallest['bytes'])} the smallest "
            f"general-purpose archive, `{smallest['method']}` ({pct(smallest['percent'])}). It encodes at "
            f"{num(exact['enc_rate'])} MiB/s and decodes at {num(exact['dec_rate'])} MiB/s, {standing(enc_rank, dec_rank)} "
            f"among the {len(single) + 1} single-threaded methods ({fastest}), with "
            f"{num(exact['enc_rss'])} and {num(exact['dec_rss'])} MiB peak RSS.")
        spectra = self.row("spectra", "mzarc spectra")
        ms = self.row("spectra", "MScompress -t1")
        dump = next(s for s in self.steps if s["step"] == "mzarc dump")
        if ms is None:
            self.out(
                f"- **Spectra only:** `mzarc dump` then `mzarc encode` keep the Dump V1 fields in "
                f"{num(fx.mib(spectra['bytes']))} MiB, {pct(spectra['percent'])} of the mzML. Counting the "
                f"{num(dump['ms'] / 1000, 3)} s conversion, the path runs at {num(spectra['enc_rate'])} MiB/s of mzML. "
                f"`MScompress -t1` is not measured on this input (see Not measured).")
        else:
            self.out(
                f"- **Spectra only:** `mzarc dump` then `mzarc encode` keep the Dump V1 fields in "
                f"{num(fx.mib(spectra['bytes']))} MiB, {pct(spectra['percent'])} of the mzML, "
                f"{versus(spectra['bytes'], ms['bytes'])} `MScompress -t1` ({pct(ms['percent'])}). Counting the "
                f"{num(dump['ms'] / 1000, 3)} s conversion, the path runs at {num(spectra['enc_rate'])} MiB/s of mzML, "
                f"{times(spectra['enc_rate'], ms['enc_rate'])} `MScompress -t1`; decoding returns Dump V1 records, "
                f"where MScompress writes an mzML document.")
        lossy = self.row("lossy", "mzarc lossy")
        err = {e["method"]: e for e in self.errors}["mzarc lossy"]
        mz = ("m/z unchanged (its arrays hold f32 values, which the profile restores exactly)"
              if float(err["mz_error"]) == 0 else f"m/z {err['mz_error']} Da")
        self.out(
            f"- **Lossy:** the lossy document archive is {pct(lossy['percent'])} of the mzML, "
            f"{versus(lossy['bytes'], exact['bytes'])} the exact archive. Largest observed errors: {mz}, and log1p "
            f"intensity {err['log_error']} against a format-wide limit of {err['limit']}.")

    def main_table(self, rows):
        self.out(
            "| Method | Threads | Size (MiB) | % of mzML | Encode MiB/s | Decode MiB/s | Encode RSS (MiB) | Decode RSS (MiB) |",
            "| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |")
        for r in rows:
            self.out(f"| {r['method']} | {threads(r['threads'])} | {num(fx.mib(r['bytes']))} | {pct(r['percent'])} | "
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
        rows = [r for kind in ("exact", "spectra", "lossy") for r in self.sections[kind]]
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
                f"(largest: {worst}); compare those only after a repeat run")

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
                     f"({int(c['ms1']):,} MS1, {int(c['ms2']):,} MS2) and {int(c['peaks']):,} peaks. Every method "
                     "reads this file and every percentage and speed is relative to its size, so the rows compare "
                     "directly; what each archive restores differs by section.", "",
                     "## Key findings", "")
            self.findings()
            self.out("", fx.picture("figures/tradeoff", "Archive size against encode and decode speed for every "
                                    "method on this file"), "")
        self.out("## Whole document, byte exact", "",
                 "Each archive restores the mzML file byte for byte, checked with `cmp` before and after timing. "
                 "gzip, pigz, zstd, and xz are general-purpose compressors; mzarc's exact archive models the "
                 "document's spectrum arrays.", "")
        self.main_table(self.sections["exact"])
        self.timing_table(self.sections["exact"])
        self.out("## Spectra only", "",
                 "These archives keep the spectra, not the document. `mzarc spectra` is `mzarc dump` (mzML to "
                 "Dump V1) followed by `mzarc encode`; its encode time is the sum of the two measured steps, and "
                 "its decode returns the Dump V1 records. MScompress reads the mzML directly and decodes to an mzML "
                 "document. Both are checked by converting what they restore to Dump V1 and comparing it byte for "
                 "byte with the reference dump.", "")
        self.main_table(self.sections["spectra"])
        self.timing_table(self.sections["spectra"])
        if self.ctx["failures"]:
            self.out("Not measured, because the method's own output failed the check above:", "")
            for f in self.ctx["failures"]:
                self.out(f"- `{f['method']}`: {f['reason']}.")
            self.out("")
        self.out("## Lossy archives", "",
                 "The lossy archives trade bounded m/z and intensity error for size; the exact archive is the "
                 "first row for reference. `mzarc spectra lossy` adds the measured `mzarc dump` to its encode, like "
                 "`mzarc spectra`.", "",
                 "| Method | Validation | Size (MiB) | % of mzML | Encode MiB/s | Decode MiB/s | Encode RSS (MiB) | Decode RSS (MiB) |",
                 "| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |")
        for r in [self.row("exact", "mzarc exact")] + self.sections["lossy"]:
            self.out(f"| {r['method']} | {r['validation']} | {num(fx.mib(r['bytes']))} | {pct(r['percent'])} | "
                     f"{num(r['enc_rate'])} | {num(r['dec_rate'])} | {num(r['enc_rss'])} | {num(r['dec_rss'])} |")
        self.out("", "Largest errors `mzarc validate` observed after the timed runs:", "")
        for e in self.errors:
            self.out(f"- `{e['method']}`: m/z {e['mz_error']} Da, log1p intensity {e['log_error']} "
                     f"(format-wide limit {e['limit']}); arrays transformed: {e['arrays']}.")
        self.out("", "The document profile keeps an array exact when the profile cannot hold it: 32-bit m/z, "
                 "unsupported compression, negative or non-finite intensity. A transformed f64 m/z array whose values "
                 "are all f32 decodes to its source values exactly. Errors are measured over the values that changed.",
                 "")
        self.out("## Steps of the spectra path", "",
                 "Each step of `mzarc spectra`, then the commands that check and describe its round trip. "
                 "`validate` reads both dumps, so its input counts both; every command reads one record or one "
                 "block at a time.", "",
                 "| Step | Input (MiB) | Output (MiB) | Median (ms) | IQR (ms) | Input MiB/s | Peak RSS (MiB) |",
                 "| --- | ---: | ---: | ---: | ---: | ---: | ---: |")
        for s in self.steps:
            output = num(fx.mib(s["output_bytes"])) if s["output_bytes"] else "-"
            self.out(f"| `{s['step']}` | {num(fx.mib(s['input_bytes']))} | {output} | {num(s['ms'], 1)} | "
                     f"{num(s['iqr'], 1)} | {num(s['rate'])} | {num(s['rss'])} |")
        self.out("")
        if not self.sanity:
            self.out(fx.picture("figures/memory", "Peak RSS of every method on this file, encode and decode"), "")
        samples = int(c["samples"])
        self.out("## Run context", "",
                 f"- Source: `{c['source']}`",
                 f"- Measured: {c['measured']}",
                 f"- Host: {c['cpu']}; {c['host']}",
                 f"- CPU frequency governor: {c['governor']}",
                 f"- Load average (1, 5, 15 min): {c['load_start']} before the build, {c['load_end']} after the last "
                 "measurement",
                 "- mzarc build: stripped ReleaseFast, single-threaded",
                 f"- Sampling: {samples} measurement{'s' if samples != 1 else ''} per operation after one warmup",
                 f"- Parallel rows: {self.workers} workers, marked `[P]`; the Threads column gives encode / decode",
                 "- Timing: median wall time with its interquartile range (IQR); MiB/s is the mzML size divided by "
                 "the median",
                 "- Peak RSS: median zebrac direct-child RSS; for a summed path, the larger step's",
                 self.spread(), "")
        self.out("## Validation boundaries", "",
                 "- `mzarc exact`, gzip, pigz, zstd, and xz reproduce the mzML file byte for byte.",
                 "- `mzarc spectra` reproduces the reference Dump V1 byte for byte, and `mzarc validate "
                 "--mode=lossless` accepts it.",
                 "- MScompress reproduces the fields Dump V1 keeps, not necessarily the document bytes: its decoded "
                 "mzML goes through `mzarc dump` and must equal the reference dump byte for byte.",
                 "- `mzarc lossy` passes `mzarc validate --mode=mzml-lossy` on the Dump V1 of its decoded document: "
                 "every peak is unchanged or carries the same transform within the same limit. The archive restores "
                 "every other document byte; the test suite checks that.",
                 "- `mzarc spectra lossy` passes `mzarc validate --mode=lossy`: metadata exact, every m/z equal to its "
                 "quantized value, and intensity within the format-wide log1p limit.", "")
        self.out("## Limits", "",
                 "- One file and one acquisition shape; the benchmark index compares several.",
                 "- The lossy rows trade bounded spectrum error for size; compare them with each other and with the "
                 "exact archive, not as lossless results.",
                 "- The runner does not clear filesystem caches, randomize operation order, isolate CPUs, or control "
                 "system load and CPU frequency. The load average and spread lines show how quiet the run was.",
                 "- Wall time and RSS are measurements from one host, not portable guarantees.", "")
        self.out("## Tool versions", "",
                 f"- mzarc: `v{c['mzarc']}` at `{c['commit']}`; Zig `{c['zig']}`; mzML reading by zmz `{c['zmz']}`",
                 f"- Measurement: `{c['zebrac']}`",
                 f"- General-purpose compressors: `{c['gzip']}`; `{c['pigz']}`; `{c['zstd']}`; `{c['xz']}`",
                 f"- Spectra compressor: `{c['mscompress']}`",
                 f"- Report: `{c['jq']}`; `{c['matplotlib']}`", "")
        self.out("## Machine-readable rows", "",
                 "The full-precision rows sit beside this report; the tables above round them."
                 + (" They are sanity output, not benchmark evidence." if self.sanity else ""), "",
                 "- [exact.tsv](exact.tsv), [spectra.tsv](spectra.tsv), [lossy.tsv](lossy.tsv): method, threads, "
                 "validation, artifact bytes, percent of mzML, encode median, IQR (ms), MiB/s, RSS (MiB), the same "
                 "four for decode, encode and decode mean and SD (ms), median instructions, and mzML bytes.",
                 "- [lossy-errors.tsv](lossy-errors.tsv): method, max m/z error (Da), max log1p intensity error, "
                 "format-wide log1p limit, arrays transformed.",
                 "- [steps.tsv](steps.tsv): step, input bytes, output bytes, median and IQR (ms), input MiB/s, "
                 "peak RSS (MiB), median instructions.",
                 "- [context.tsv](context.tsv): the run context and tool versions above.")
        text = "\n".join(align_tables(self.lines)) + "\n"
        (self.dir / "report.md").write_text(text)

    # ---- figures ------------------------------------------------------------

    def all_rows(self):
        return [r for kind in ("exact", "spectra", "lossy") for r in self.sections[kind]]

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
                  f"{num(fx.mib(self.mzml_bytes))} MiB mzML, {int(c['spectra']):,} spectra. Median of "
                  f"{c['samples']} run{'s' if c['samples'] != '1' else ''} after one warmup; speed is the mzML size over wall time, so every method "
                  "shares one scale. Lower right is better. Single-threaded runs; the tables add the parallel ones.",
                  handles=fx.legend_handles(theme, ["exact", "spectra", "lossy"], parallel=False))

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
                  "Median peak resident set size of each process; a summed spectra path shows its larger step.",
                  handles=fx.legend_handles(theme, ["exact", "spectra", "lossy"]))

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
