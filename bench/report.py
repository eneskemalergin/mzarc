"""Makes the benchmark page and its figures from the measured rows.

    bench/venv/bin/python -I bench/report.py            bench/README.md and bench/figures
    bench/venv/bin/python -I bench/report.py --check    fails when these are not what the rows and words give
    bench/venv/bin/python -I bench/report.py RUN_DIR    RUN_DIR/report.md, on the one file of that run

The words of the page are in bench/page.md, with a $name where a number goes. The numbers are worked out here
from rows.tsv and files.tsv, as bench/run.sh wrote them.
"""

import re
import string
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import figures  # noqa: E402
from rows import BENCH, GENERAL, MAIN, MIB, TOOLS, break_even, count, gain, load, lossy_until  # noqa: E402

EXACT, LOSSY, OTHER = "mzarc exact", "mzarc lossy", "MScompress"
GIVES_BACK = {"exact": "identical file", "values": "same values", "lossy": "rounded peaks"}
CLOSE = 1.2  # the same program can differ by this much from one day to another
SAME_RUN = 1.05  # and by this much within a run, which is how zstd is timed beside mzarc
SPREAD = 5  # an interquartile range above this many percent of the median is named
TOO_SMALL = 1 << 20  # the times on a smaller file are those of starting a program
FIGURES = {
    "overview": "Bars of archive size, speed of compressing and decompressing, and peak memory for mzarc exact, mzarc lossy, zstd, gzip, "
                "xz, and MScompress, on three mzML files",
    "files": "Archive size on every file for mzarc exact, mzarc lossy, the smallest of zstd, gzip, and xz, and MScompress, with how much "
             "smaller mzarc exact is than the smallest of the three",
    "parts": "Bars split into XML text and peak data, for four mzML files and their exact and lossy archives",
    "network": "Lines of the total time to compress, send, and decompress a file at each connection speed, compared with sending the mzML "
               "as it is, for six tools on three files",
    "threads": "Speed and memory of zstd, pigz, xz, and MScompress on one thread and on four, with mzarc's one thread beside them, on "
               "three files",
}


# --- Words and tables ---

def all_of(some, total):
    if some == total:
        return f"all {count(total)}"
    return f"{count(some) if total < 10 else some} of the {count(total)}"


def span(values, form):
    if not values:
        raise SystemExit("error: a sentence in bench/page.md has nothing left to say, because no row fits it any more")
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


def picture(name):
    stem = f"figures/{figures.FILES[name]}"
    return "\n".join([
        '<p align="center">', "  <picture>",
        f'    <source media="(prefers-color-scheme: dark)" srcset="{stem}-dark.png">',
        f'    <source media="(prefers-color-scheme: light)" srcset="{stem}-light.png">',
        f'    <img src="{stem}-light.png" alt="{FIGURES[name]}" width="100%">',
        "  </picture>", "</p>"])


def page(values):
    """The words of bench/page.md with the numbers in them. A line that is only a name goes when that has nothing to say."""
    lines = (BENCH / "page.md").read_text().split("\n")
    kept = [line for line in lines if not re.fullmatch(r"\$\w+", line) or values[line[1:]]]
    return string.Template("\n".join(kept)).substitute(values)


# --- What the rows say ---

def ratios(files, name, other, key):
    return [f["tools"][name][key] / f["tools"][other][key] for f in files if name in f["tools"] and other in f["tools"]]


def pace(timed, key):
    """How much faster or slower than `zstd -3` mzarc exact is."""
    changes = [100 * (r - 1) for r in ratios(timed, EXACT, "zstd -3", key)]
    low, high = round(min(changes)), round(max(changes))
    if low >= 0:
        return f"{span([low, high], '{}%')} faster"
    if high <= 0:
        return f"{span([-high, -low], '{}%')} slower"
    return f"between {-low}% slower and {high}% faster"


def plain(row):
    """A method without the mark that its row has when it uses four threads."""
    return row["method"].replace(" [P]", "")


def every_number(file):
    """The tables of one timed file with every method, and how its run went."""
    rows = list(file["methods"].values())
    results = table(
        ["Method", "Threads", "After decompressing", "Size (MiB)", "% of mzML", "Compress (MiB/s)", "Decompress (MiB/s)",
         "Memory, compress", "Memory, decompress"],
        [[plain(r), r["threads"], GIVES_BACK[r["kind"]], f"{r['bytes'] / MIB:,.2f}", f"{r['percent']:.2f}%", f"{r['encode_rate']:,.1f}",
          f"{r['decode_rate']:,.1f}", f"{r['encode_memory']:,.2f}", f"{r['decode_memory']:,.2f}"] for r in rows], words=3)
    times = table(
        ["Method", "Compress (ms)", "IQR (ms)", "Decompress (ms)", "IQR (ms)", "Runs", "Measured"],
        [[plain(r), f"{r['encode_ms']:,.1f}", f"{r['encode_iqr']:,.1f}", f"{r['decode_ms']:,.1f}", f"{r['decode_iqr']:,.1f}",
          r["samples"], r["measured"]] for r in rows])
    notes = ["- Threads are given for compressing / decompressing, and I/O stands for threads that only read and write. Memory is the "
             "peak in MiB. IQR is the interquartile range: how far the middle half of the runs is spread."]
    notes += [f"- `{plain(r)}` is not measured: {r['note']}." for r in file["failed"]]
    spreads = sorted(((100 * r[f"{side}_iqr"] / r[f"{side}_ms"], f"`{plain(r)}` {word}") for r in rows
                      for side, word in (("encode", "compressing"), ("decode", "decompressing"))), reverse=True)
    wide = [f"{what} {share:.0f}%" for share, what in spreads if share > SPREAD]
    if wide:
        notes.append(f"- In {len(wide)} of {len(spreads)} timings the IQR is above {SPREAD}% of the median. The widest: "
                     f"{', '.join(wide[:3])}.")
    notes.append(f"- The load of the machine (averages over 1, 5, and 15 minutes) was {file['load_start']} before mzarc's runs and "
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
    for where, threads in (("tools", ""), ("four", " with four threads")):
        for name, _, _ in TOOLS[2:]:
            for key, verb in (("encode_rate", "compresses"), ("decode_rate", "decompresses")):
                own_threads = threads and name.startswith("zstd") and key == "decode_rate"
                words = ", which by default reads and writes on threads of their own," if own_threads else threads
                faster = [f[where][name][key] / f["tools"][EXACT][key] for f in timed if name in f[where]]
                faster = [r for r in faster if r > (SAME_RUN if name.startswith("zstd") else CLOSE)]
                if faster:
                    out.append(f"- **Speed:** `{name}`{words} {verb} {span(faster, '{:.1f}')} times as fast on "
                               f"{all_of(len(faster), len(timed))} timed files.")
    for name in MAIN[2:]:
        pairs = [(f["tools"][name]["memory"], f["tools"][EXACT]["memory"]) for f in timed if name in f["tools"]]
        pairs = [p for p in pairs if p[0] < p[1] - 0.5]
        if pairs:
            out.append(f"- **Memory:** `{name}` needs {span([p[0] for p in pairs], '{:.1f}')} MiB on {all_of(len(pairs), len(timed))} "
                       f"timed files, mzarc exact {span([p[1] for p in pairs], '{:.1f}')} MiB.")
    return "\n".join(out or ["- Nowhere on these files."])


def versions(files):
    """Each version with the days it was measured on, newest first."""
    days, groups = {}, {}
    for r in (r for f in files for r in [*f["methods"].values(), *f["failed"]]):
        days.setdefault(r["version"], set()).add(r["measured"])
    for version, seen in days.items():
        groups.setdefault(tuple(sorted(seen)), []).append(f"`{version}`")
    return "\n".join(f"- {listed(names)}: {listed(seen)}" for seen, names in sorted(groups.items(), reverse=True))


def values(files):
    """Every number of the words in bench/page.md, by its name there."""
    timed = [f for f in files if f["timed"]]
    ahead = [f for f in files if gain(f) > 0]
    others = [1 - r for r in ratios(files, OTHER, EXACT, "bytes") if r < 1]
    unchecked = [f for f in files if any(r["encode_memory"] is None for r in f["methods"].values())]
    peaks = [f for f in files if int(f["peaks"])]
    first, zstd = timed[0], [(f["four"]["zstd -3"], f["tools"]["zstd -3"], f["tools"][EXACT]) for f in timed]

    def text(f, kind, whole):
        return 100 * (whole - int(f[f"{kind}_array_bytes"])) / f["size"]

    out = {f"figure_{name}": picture(name) for name in FIGURES}
    out |= {k: first[k] for k in ("commit", "zig", "zmz", "cpu", "host", "governor", "zebrac")}
    return out | {
        "files": count(len(files)),
        "timed": count(len(timed)),
        "close": f"{100 * (CLOSE - 1):.0f}%",
        "ahead": all_of(len(ahead), len(files)),
        "gain_zlib": span([gain(f) for f in ahead if f["arrays"] == "zlib"], "{:.1f}%"),
        "gain_middle": f"{sorted(gain(f) for f in files if f['arrays'] == 'zlib')[sum(f['arrays'] == 'zlib' for f in files) // 2]:.1f}%",
        "gain_plain": span([gain(f) for f in ahead if f["arrays"] == "plain"], "{:.1f}%"),
        "pace_compress": pace(timed, "encode_rate"),
        "pace_decompress": pace(timed, "decode_rate"),
        "memory": f"{max(f['tools'][EXACT]['memory'] for f in timed):.1f}",
        "xz_compress": span(ratios(timed, "xz -6", EXACT, "encode_ms"), "{:.0f}"),
        "lossy_size": span([f["tools"][LOSSY]["percent"] for f in peaks], "{:.0f}%"),
        "lossy_compress": span(ratios(timed, LOSSY, EXACT, "encode_ms"), "{:.1f}"),
        "lossy_decompress": span(ratios(timed, LOSSY, EXACT, "decode_ms"), "{:.1f}"),
        "other_ahead": all_of(len(others), len(files)),
        "other_gain": span([100 * r for r in others], "{:.1f}%"),
        "other_decompress": span(ratios(timed, OTHER, EXACT, "decode_ms"), "{:.0f}"),
        "other_memory": span([f["tools"][OTHER]["memory"] for f in timed if OTHER in f["tools"]], "{:,.0f}"),
        "every_number": "\n\n".join(f"<details>\n<summary>Every number on {f['label']}, with four threads too</summary>\n\n"
                                    f"{every_number(f)}\n\n</details>" for f in timed),
        "sizes": sizes(files),
        "failures": "\n".join(f"- `{plain(r)}` fails on {f['label']}: {r['note']}." for f in files for r in f["failed"]),
        "public": ", ".join(f"`{f['file']}` ({f['dataset']})" for f in files if f["dataset"] != "-"),
        "text_before": listed(f"{text(f, 'mzml', f['size']):.0f}% of {f['label']}" for f in timed),
        "text_after": listed(f"{text(f, 'exact', f['tools'][EXACT]['bytes']):.1f}%" for f in timed),
        "break_even": table(["Tool", *(f["label"] for f in timed)],
                            [[n, *(bits(break_even(f, n)) if n in f["tools"] else "fails" for f in timed)] for n in MAIN]),
        "lossy_from": bits(min(map(lossy_until, timed))),
        "lossy_until": bits(max(map(lossy_until, timed))),
        "four_itself": span([four["encode_rate"] / one["encode_rate"] for four, one, _ in zstd], "{:.1f}"),
        "four_faster": span([four["encode_rate"] / own["encode_rate"] for four, _, own in zstd], "{:.1f}"),
        "four_memory": span([four["memory"] for four, _, _ in zstd], "{:.0f}"),
        "one_memory": span([one["memory"] for _, one, _ in zstd], "{:.1f}"),
        "mz_change": f"{max(float(f['lossy_mz_error']) for f in files):.6f}",
        "intensity_change": f"{100 * max(float(f['lossy_intensity_error']) for f in files):.4f}%",
        "not_best": not_best(files, timed),
        "runs": span([int(r["samples"]) for f in timed for r in f["methods"].values()], "{}"),
        "unchecked": f"- **Not checked:** the archives of {listed(f'`{n}`' for n in GENERAL)} on the {count(len(unchecked))} files that "
                     "are not timed. Only their size was taken." if unchecked else "",
        "versions": versions(files),
    }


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
    made = {BENCH / "README.md": page(values(files)).encode()}
    made |= {BENCH / "figures" / name: png for name, png in figures.draw_all(files).items()}
    stale = [path for path, content in made.items() if not path.exists() or path.read_bytes() != content]
    if argv:
        return "\n".join(f"error: {path} is not what the rows and words give; run bench/report.py" for path in stale) or None
    (BENCH / "figures").mkdir(exist_ok=True)
    for path in stale:
        path.write_bytes(made[path])


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
