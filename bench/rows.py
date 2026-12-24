"""Reads what bench/run.sh measured, for the pages and the figures.

rows.tsv has one row for each method on each file, and files.tsv one for each file, with what is in it
and how the run went. bench/inputs.tsv says which files there are. Here a file is a dictionary with the
rows by the names that the pages use for the tools, and with the speeds and shares worked out.
"""

import csv
from pathlib import Path

BENCH = Path(__file__).resolve().parent
MIB = 1048576

# The name on the pages, the method on one thread, and the one on four.
TOOLS = [
    ("mzarc exact", "mzarc exact", None),
    ("mzarc lossy", "mzarc lossy", None),
    ("zstd -3", "zstd -3 --single-thread", "zstd -3 -T4 [P]"),
    ("gzip -6", "gzip -6", None),
    ("pigz -6", "pigz -6 -p1", "pigz -6 -p4 [P]"),
    ("xz -6", "xz -6 -T1", "xz -6 -T4 [P]"),
    ("MScompress", "MScompress -t1", "MScompress -t4 [P]"),
]
MAIN = ["mzarc exact", "mzarc lossy", "zstd -3", "gzip -6", "xz -6", "MScompress"]
GENERAL = ["zstd -3", "gzip -6", "xz -6"]


def count(n):
    """A number in a sentence: in words up to nine."""
    return "no one two three four five six seven eight nine".split()[n] if n < 10 else f"{n:,}"


def table(path):
    with open(path, newline="") as f:
        return list(csv.DictReader(f, delimiter="\t"))


def load(directory):
    """The measured files of a directory, in the order of inputs.tsv."""
    listed = {r["label"]: r for r in table(BENCH / "inputs.tsv")}
    files = []
    for facts in table(Path(directory) / "files.tsv"):
        size = int(facts["mzml_bytes"])
        file = dict(facts, label=facts["input"], size=size, methods={}, tools={}, four={}, failed=[])
        file.update({k: listed.get(file["label"], {}).get(k, "-") for k in ("dataset", "file", "arrays", "about")})
        files.append(file)
    for r in table(Path(directory) / "rows.tsv"):
        file = next(f for f in files if f["label"] == r["input"])
        if r["kind"] == "failed":
            file["failed"].append(r)
            continue
        file["methods"][r["method"]] = worked_out(r, file["size"])
    order = [method for _, single, many in TOOLS for method in (single, many)]
    for file in files:
        file["methods"] = dict(sorted(file["methods"].items(), key=lambda m: order.index(m[0])))
        for name, single, many in TOOLS:
            if single in file["methods"]:
                file["tools"][name] = file["methods"][single]
            if many in file["methods"]:
                file["four"][name] = file["methods"][many]
        file["timed"] = file["tools"]["mzarc exact"]["timed"]
    labels = list(listed)
    return sorted(files, key=lambda f: labels.index(f["label"]) if f["label"] in labels else -1)


def worked_out(r, size):
    row = dict(r, bytes=int(r["archive_bytes"]), timed=int(r["samples"]) > 0)
    row["percent"] = 100 * row["bytes"] / size
    memory = []
    for side in ("encode", "decode"):
        if row["timed"]:
            row[f"{side}_ms"], row[f"{side}_iqr"] = float(r[f"{side}_ms"]), float(r[f"{side}_iqr_ms"])
            row[f"{side}_rate"] = size / MIB / (row[f"{side}_ms"] / 1000)
        row[f"{side}_memory"] = float(r[f"{side}_rss_mib"]) if r[f"{side}_rss_mib"] else None
        memory.append(row[f"{side}_memory"] or 0)
    row["memory"] = max(memory) or None
    return row


def best_general(file):
    """The smallest archive of the tools for any file: its name and its row."""
    name = min(GENERAL, key=lambda n: file["tools"][n]["bytes"])
    return name, file["tools"][name]


def gain(file):
    """By how many percent mzarc's exact archive is smaller than the smallest of those."""
    other = best_general(file)[1]["bytes"]
    return 100 * (other - file["tools"]["mzarc exact"]["bytes"]) / other


def transfer(file, name, speed):
    """The time to compress a file, send it at `speed` bytes per second, and decompress it, as a share of the
    time to send it as it is."""
    row = file["tools"][name]
    return (row["encode_ms"] / 1000 + row["decode_ms"] / 1000 + row["bytes"] / speed) / (file["size"] / speed)


def lossy_until(file):
    """The speed, in bytes per second, up to which the lossy archive takes less time than the exact one."""
    exact, lossy = file["tools"]["mzarc exact"], file["tools"]["mzarc lossy"]
    longer = sum(lossy[side] - exact[side] for side in ("encode_ms", "decode_ms")) / 1000
    return (exact["bytes"] - lossy["bytes"]) / longer


def break_even(file, name):
    """The speed, in bytes per second, up to which compressing takes less time than sending the file as it is."""
    row = file["tools"][name]
    return (file["size"] - row["bytes"]) / ((row["encode_ms"] + row["decode_ms"]) / 1000)
