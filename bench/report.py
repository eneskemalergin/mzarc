"""Makes the benchmark pages and their figures from the measured rows.

    bench/venv/bin/python -I bench/report.py            bench/README.md, bench/figures, and the part of README.md on it
    bench/venv/bin/python -I bench/report.py --check    fails when these are not what the rows and words give
    bench/venv/bin/python -I bench/report.py RUN_DIR    RUN_DIR/report.md, on the one file of that run

The words of the pages are in bench/text, with a $name where a number goes. The numbers are worked out here
from rows.tsv and files.tsv, as bench/run.sh wrote them.
"""

import re
import string
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import figures  # noqa: E402
from rows import BENCH, GENERAL, MAIN, MIB, TOOLS, break_even, gain, load, lossy_until  # noqa: E402

EXACT, LOSSY, OTHER = "mzarc exact", "mzarc lossy", "MScompress"
RESTORES = {"exact": "same bytes", "values": "same values", "lossy": "rounded peaks"}
CLOSE = 1.2  # the same program can differ by this much from one day to another
SPREAD = 5  # a quartile range above this many percent of the median is named
TOO_SMALL = 1 << 20  # the times on a smaller file are those of starting a program
START, END = "<!-- The benchmark, written by bench/report.py -->\n", "<!-- End of the benchmark -->"
FIGURES = {
    "overview": "Bars of archive size, compressing speed, restoring speed, and peak memory for mzarc's two modes, zstd, gzip, xz, "
                "and MScompress, on three files",
    "files": "Archive size on every file for mzarc's two modes, the smallest of zstd, gzip, and xz, and MScompress, with the share by "
             "which mzarc's exact archive is smaller than the smallest of the three",
    "parts": "Stacked bars of text and numbers against arrays, for four mzML files and their exact and lossy archives",
    "network": "Curves of the time to compress, send, and restore a file against sending it as it is, by the speed of the connection, "
               "for six tools on three files",
    "threads": "Speed and memory of zstd, pigz, xz, and MScompress on one thread and on four, with mzarc's one thread beside them, on "
               "three files",
}


# --- Words and tables ---

def count(n):
    return "no one two three four five six seven eight nine".split()[n] if n < 10 else f"{n:,}"


def all_of(some, total):
    if some == total:
        return f"all {count(total)}"
    return f"{count(some) if total < 10 else some} of the {count(total)}"


def span(values, form):
    if not values:
        raise SystemExit("error: a sentence in bench/text has nothing left to say, because no row fits it any more")
    low, high = form.format(min(values)), form.format(max(values))
    return low if low == high else f"{low} to {high}"


def listed(words):
    words = list(words)
    return words[0] if len(words) == 1 else ", ".join(words[:-1]) + ("," if len(words) > 2 else "") + " and " + words[-1]


def bits(speed):
    """A speed in bytes per second, in the units of networks."""
    megabits = speed * 8 / 1e6
    return f"{megabits / 1000:.1f} Gbit/s" if megabits >= 1000 else f"{megabits:.0f} Mbit/s"


def table(head, rows, words=1):
    """A Markdown table whose columns line up in the source. The first `words` of them hold words, the others numbers."""
    rows = [[str(c) for c in r] for r in rows]
    wide = [max(3 + (i >= words), *(len(r[i]) for r in [head, *rows])) for i in range(len(head))]

    def line(cells):
        return "| " + " | ".join(c.ljust(w) if i < words else c.rjust(w) for i, (c, w) in enumerate(zip(cells, wide))) + " |"

    rule = ["-" * w if i < words else "-" * (w - 1) + ":" for i, w in enumerate(wide)]
    return "\n".join([line(head), line(rule), *map(line, rows)])


def picture(name, prefix):
    stem = f"{prefix}figures/{figures.FILES[name]}"
    return "\n".join([
        '<p align="center">', "  <picture>",
        f'    <source media="(prefers-color-scheme: dark)" srcset="{stem}-dark.png">',
        f'    <source media="(prefers-color-scheme: light)" srcset="{stem}-light.png">',
        f'    <img src="{stem}-light.png" alt="{FIGURES[name]}" width="100%">',
        "  </picture>", "</p>"])


def fill(name, values):
    """The words of bench/text/NAME.md with the numbers in them. A line that is only a name goes when that has nothing to say."""
    lines = (BENCH / "text" / f"{name}.md").read_text().rstrip("\n").split("\n")
    kept = [line for line in lines if not re.fullmatch(r"\$\w+", line) or values[line[1:]]]
    return string.Template("\n".join(kept)).substitute(values)


# --- What the rows say ---

def ratios(files, name, other, key):
    return [f["tools"][name][key] / f["tools"][other][key] for f in files if name in f["tools"] and other in f["tools"]]


def pace(timed):
    """How long mzarc takes beside `zstd -3`, by the middle of its times for compressing and restoring."""
    times = sorted(ratios(timed, EXACT, "zstd -3", "encode_ms") + ratios(timed, EXACT, "zstd -3", "decode_ms"))
    middle = times[len(times) // 2]
    return "about as long as `zstd -3`" if 1 / 1.5 < middle < 1.5 else f"{middle:.1f} times as long as `zstd -3`"


def every_number(file):
    """The tables of one timed file with every method, and how its run went."""
    rows = list(file["methods"].values())
    results = table(
        ["Method", "Threads", "Restores", "Size (MiB)", "% of mzML", "Compress (MiB/s)", "Restore (MiB/s)", "Memory, compress",
         "Memory, restore"],
        [[r["method"], r["threads"], RESTORES[r["kind"]], f"{r['bytes'] / MIB:,.2f}", f"{r['percent']:.2f}%", f"{r['encode_rate']:,.1f}",
          f"{r['decode_rate']:,.1f}", f"{r['encode_memory']:,.2f}", f"{r['decode_memory']:,.2f}"] for r in rows], words=3)
    times = table(
        ["Method", "Compress (ms)", "IQR (ms)", "Restore (ms)", "IQR (ms)", "Runs", "Measured"],
        [[r["method"], f"{r['encode_ms']:,.1f}", f"{r['encode_iqr']:,.1f}", f"{r['decode_ms']:,.1f}", f"{r['decode_iqr']:,.1f}",
          r["samples"], r["measured"]] for r in rows])
    notes = ["- Memory is in MiB. IQR is the quartile range of the runs. Threads are those of compressing and of restoring; `[P]` marks "
             "the methods with four."]
    notes += [f"- `{r['method']}` is not measured: {r['note']}." for r in file["failed"]]
    spreads = sorted(((100 * r[f"{side}_iqr"] / r[f"{side}_ms"], f"`{r['method']}` {word}") for r in rows
                      for side, word in (("encode", "compressing"), ("decode", "restoring"))), reverse=True)
    wide = [f"{what} {share:.0f}%" for share, what in spreads if share > SPREAD]
    if wide:
        notes.append(f"- {len(wide)} of {len(spreads)} timings have a quartile range above {SPREAD}% of their median. The widest: "
                     f"{', '.join(wide[:3])}.")
    notes.append(f"- The load averages of the machine (1, 5, 15 minutes) were {file['load_start']} before mzarc's runs and "
                 f"{file['load_end']} after them.")
    return "\n\n".join([results, times, "\n".join(notes)])


def sizes(files):
    return table(["File", "Instrument and method", "Dataset", "mzML (MiB)", "Spectra", *MAIN], [
        [f["label"], f["about"], f["dataset"], f"{f['size'] / MIB:,.1f}", f"{int(f['spectra']):,}",
         *(f"{f['tools'][n]['percent']:.2f}%" if n in f["tools"] else "fails" for n in MAIN)] for f in files], words=3)


def not_best(files, timed):
    """Where another tool does better than mzarc's exact mode."""
    out = []
    for name in MAIN[2:]:
        less = [f for f in files if name in f["tools"] and f["tools"][name]["bytes"] < f["tools"][EXACT]["bytes"]]
        if less:
            by = [100 * (1 - r) for r in ratios(less, name, EXACT, "bytes")]
            out.append(f"- **Size:** `{name}` is smaller on {all_of(len(less), len(files))} files, by {span(by, '{:.1f}%')}: "
                       f"{listed(f['about'] for f in less)}.")
    for where, words in (("tools", ""), ("four", " with four threads")):
        for name, _, _ in TOOLS[2:]:
            for key, verb in (("encode_rate", "compresses"), ("decode_rate", "restores")):
                faster = [f[where][name][key] / f["tools"][EXACT][key] for f in timed if name in f[where]]
                faster = [r for r in faster if r > CLOSE]
                if faster:
                    out.append(f"- **Speed:** `{name}`{words} {verb} {span(faster, '{:.1f}')} times as fast on "
                               f"{all_of(len(faster), len(timed))} timed files.")
    for name in MAIN[2:]:
        pairs = [(f["tools"][name]["memory"], f["tools"][EXACT]["memory"]) for f in timed if name in f["tools"]]
        pairs = [p for p in pairs if p[0] < p[1] - 0.5]
        if pairs:
            out.append(f"- **Memory:** `{name}` needs {span([p[0] for p in pairs], '{:.1f}')} MiB on {all_of(len(pairs), len(timed))} "
                       f"timed files, mzarc {span([p[1] for p in pairs], '{:.1f}')} MiB.")
    return "\n".join(out or ["- Nowhere on these files."])


def versions(files):
    """Each version with the days it was measured on, newest first."""
    days, groups = {}, {}
    for r in (r for f in files for r in [*f["methods"].values(), *f["failed"]]):
        days.setdefault(r["version"], set()).add(r["measured"])
    for version, seen in days.items():
        groups.setdefault(tuple(sorted(seen)), []).append(f"`{version}`")
    return "\n".join(f"- {listed(names)}: {listed(seen)}" for seen, names in sorted(groups.items(), reverse=True))


def values(files, prefix):
    """Every number of the words in bench/text, by its name there."""
    timed = [f for f in files if f["timed"]]
    ahead = [f for f in files if gain(f) > 0]
    others = [1 - r for r in ratios(files, OTHER, EXACT, "bytes") if r < 1]
    unchecked = [f for f in files if any(r["encode_memory"] is None for r in f["methods"].values())]
    peaks = [f for f in files if int(f["peaks"])]
    first, zstd = timed[0], [(f["four"]["zstd -3"], f["tools"]["zstd -3"], f["tools"][EXACT]) for f in timed]

    def most(name):
        return max(f["tools"][name]["memory"] for f in files if name in f["tools"])

    def text(f, kind, whole):
        return 100 * (whole - int(f[f"{kind}_array_bytes"])) / f["size"]

    out = {f"figure_{name}": picture(name, prefix) for name in FIGURES}
    out |= {k: first[k] for k in ("commit", "zig", "zmz", "cpu", "host", "governor", "zebrac")}
    out |= {
        "files": count(len(files)),
        "timed": count(len(timed)),
        "close": f"{100 * (CLOSE - 1):.0f}%",
        "ahead": all_of(len(ahead), len(files)),
        "gain_zlib": span([gain(f) for f in ahead if f["arrays"] == "zlib"], "{:.1f}%"),
        "gain_plain": span([gain(f) for f in ahead if f["arrays"] == "plain"], "{:.1f}%"),
        "pace": pace(timed),
        "memory": f"{most(EXACT):.1f}",
        "largest": f"{max(f['size'] for f in files) / MIB:,.0f}",
        "xz_compress": span(ratios(timed, "xz -6", EXACT, "encode_ms"), "{:.0f}"),
        "lossy_size": span([f["tools"][LOSSY]["percent"] for f in peaks], "{:.0f}%"),
        "lossy_compress": span(ratios(timed, LOSSY, EXACT, "encode_ms"), "{:.1f}"),
        "lossy_restore": span(ratios(timed, LOSSY, EXACT, "decode_ms"), "{:.1f}"),
        "other_ahead": all_of(len(others), len(files)),
        "other_gain": span([100 * r for r in others], "{:.1f}%"),
        "other_restore": span(ratios(timed, OTHER, EXACT, "decode_ms"), "{:.0f}"),
        "other_memory": f"{most(OTHER):,.0f}",
        "every_number": "\n\n".join(f"<details>\n<summary>Every number on {f['label']}, with four threads too</summary>\n\n"
                                    f"{every_number(f)}\n\n</details>" for f in timed),
        "sizes": sizes(files),
        "failures": "\n".join(f"- `{r['method']}` fails on {f['label']}: {r['note']}." for f in files for r in f["failed"]),
        "public": ", ".join(f"`{f['file']}` ({f['dataset']})" for f in files if f["dataset"] != "-"),
        "text_before": listed(f"{text(f, 'mzml', f['size']):.0f}% of {f['label']}" for f in timed),
        "text_after": listed(f"{text(f, 'exact', f['tools'][EXACT]['bytes']):.1f}%" for f in timed),
        "break_even": table(["Tool", *(f["label"] for f in timed)],
                            [[n, *(bits(break_even(f, n)) if n in f["tools"] else "fails" for f in timed)] for n in MAIN]),
        "lossy_until": f"{span([lossy_until(f) * 8 / 1e6 for f in timed], '{:.0f}')} Mbit/s",
        "four_faster": span([four["encode_rate"] / own["encode_rate"] for four, _, own in zstd], "{:.1f}"),
        "four_memory": span([four["memory"] for four, _, _ in zstd], "{:.0f}"),
        "one_memory": span([one["memory"] for _, one, _ in zstd], "{:.1f}"),
        "mz_change": f"{max(float(f['lossy_mz_error']) for f in files):.6f}",
        "intensity_change": f"{100 * max(float(f['lossy_intensity_error']) for f in files):.4f}%",
        "not_best": not_best(files, timed),
        "runs": span([int(r["samples"]) for f in timed for r in f["methods"].values()], "{}"),
        "unchecked": f"- One exception to right first: the archives of {listed(f'`{n}`' for n in GENERAL)} on the {count(len(unchecked))} "
                     "files that are not timed were not restored." if unchecked else "",
        "versions": versions(files),
    }
    out["findings"] = fill("findings", out)
    return out


# --- The pages ---

def report(directory):
    """The report on one file, for a run of bench/run.sh with a file of one's own."""
    file = load(directory)[0]
    out = [f"# {file['label']}", f"{file['size'] / MIB:,.2f} MiB of mzML with {int(file['spectra']):,} spectra and "
                                 f"{int(file['peaks']):,} peaks."]
    if file["size"] < TOO_SMALL:
        out.append("This file is too small for its sizes and times to say anything about mzarc.")
    else:
        for theme in figures.THEMES:
            (directory / f"overview-{theme}.png").write_bytes(figures.overview([file], theme))
        out.append("![Size, speed, and memory of every tool](overview-light.png)")
    changes = float(file["lossy_mz_error"]), 100 * float(file["lossy_intensity_error"])
    out += [every_number(file), f"The lossy mode changed {f'no m/z by more than {changes[0]:.6f} Da' if changes[0] else 'no m/z'}, and "
                                f"{f'no intensity by more than {changes[1]:.4f}%' if changes[1] else 'no intensity'}.", versions([file])]
    (directory / "report.md").write_text("\n\n".join(out) + "\n")
    print(f"report: {directory / 'report.md'}")


def main(argv):
    if argv and argv != ["--check"]:
        return report(Path(argv[0]))
    files = load(BENCH / "results")
    readme = BENCH.parent / "README.md"
    before, _, rest = readme.read_text().partition(START)
    _, end, after = rest.partition(END)
    if not end:
        raise SystemExit("error: README.md has no part for the benchmark")
    part = f"{START}\n{fill('readme', values(files, 'bench/'))}\n\n{END}"
    made = {BENCH / "README.md": (fill("page", values(files, "")) + "\n").encode(), readme: (before + part + after).encode()}
    made |= {BENCH / "figures" / name: png for name, png in figures.draw_all(files).items()}
    stale = [path for path, content in made.items() if not path.exists() or path.read_bytes() != content]
    if argv:
        return "\n".join(f"error: {path} is not what the rows and words give; run bench/report.py" for path in stale) or None
    (BENCH / "figures").mkdir(exist_ok=True)
    for path in stale:
        path.write_bytes(made[path])


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
