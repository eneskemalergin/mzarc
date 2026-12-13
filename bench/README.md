<!-- markdownlint-disable MD013 MD033 MD041 -->

# Benchmarks

How mzarc compares with the tools people use to shrink mzML files, on three inputs of different shapes. Every method reads the mzML file and every size and speed is relative to it, so the rows compare directly. Each input's report holds the detail: the parallel runs and the timing spread.

| Input       | Dataset   | Shape                     | mzML (MiB) | Spectra |      Peaks |
| ----------- | --------- | ------------------------- | ---------: | ------: | ---------: |
| [15HCD]     | PXD075509 | negative mode (reference) |      75.55 |   9,001 |  2,668,458 |
| [KOR2491]   | -         | profile spectra           |      74.65 |   1,004 | 17,311,478 |
| [crosslink] | PXD070424 | large profile spectra     |     375.81 |   4,633 | 33,889,014 |

## Size

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="summary/01-size-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="summary/01-size-light.png">
    <img src="summary/01-size-light.png" alt="Archive size as a share of the mzML, per input and tool" width="100%">
  </picture>
</p>

| Input     | mzarc exact | mzarc lossy | gzip -6 | zstd -3 |  xz -6 | MScompress |
| --------- | ----------: | ----------: | ------: | ------: | -----: | ---------: |
| 15HCD     |      30.00% |      16.48% |  32.14% |  31.27% | 30.96% |     28.63% |
| KOR2491   |      70.99% |      34.82% |  73.49% |  72.49% | 71.99% |     66.94% |
| crosslink |      70.61% |      16.93% |  71.84% |  71.05% | 71.99% |     73.58% |

- Archive size as a share of the mzML file. `mzarc exact`, gzip, zstd, and xz restore it byte for byte, MScompress the same values in other bytes.
- `mzarc lossy` rounds the peaks and keeps everything else. Of all peaks of these inputs no m/z changed by more than 0.000001 Da, and no intensity by more than 0.024%.

## Speed

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="summary/02-speed-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="summary/02-speed-light.png">
    <img src="summary/02-speed-light.png" alt="Encode and decode speed per input and tool" width="100%">
  </picture>
</p>

| Encode (MiB/s) | mzarc exact | mzarc lossy | gzip -6 | zstd -3 | xz -6 | MScompress |
| -------------- | ----------: | ----------: | ------: | ------: | ----: | ---------: |
| 15HCD          |       431.9 |       123.8 |    58.9 |   332.5 |   5.3 |       84.3 |
| KOR2491        |       482.4 |        56.9 |    23.9 |   398.4 |   2.2 |       35.5 |
| crosslink      |       572.8 |       107.3 |    25.6 |   472.7 |   2.5 |       67.9 |

| Decode (MiB/s) | mzarc exact | mzarc lossy | gzip -6 | zstd -3 | xz -6 | MScompress |
| -------------- | ----------: | ----------: | ------: | ------: | ----: | ---------: |
| 15HCD          |     1,161.2 |       185.6 |   424.9 |   938.6 |  83.1 |       13.2 |
| KOR2491        |       837.6 |        75.6 |   216.5 |   650.7 |  38.3 |        3.6 |
| crosslink      |       815.0 |       142.0 |   248.5 |   638.0 |  37.6 |       10.4 |

- MiB of mzML per second at the median wall time, every tool on one thread.

## Memory

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="summary/03-memory-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="summary/03-memory-light.png">
    <img src="summary/03-memory-light.png" alt="Peak memory per input and tool" width="100%">
  </picture>
</p>

| Encode RSS (MiB) | mzarc exact | mzarc lossy | gzip -6 | zstd -3 | xz -6 | MScompress |
| ---------------- | ----------: | ----------: | ------: | ------: | ----: | ---------: |
| 15HCD            |        5.25 |       11.00 |    1.82 |    5.34 | 94.85 |     254.54 |
| KOR2491          |        3.53 |        4.53 |    1.88 |    5.15 | 94.91 |     288.96 |
| crosslink        |        4.53 |        5.77 |    1.83 |    5.15 | 94.91 |     630.95 |

| Decode RSS (MiB) | mzarc exact | mzarc lossy | gzip -6 | zstd -3 | xz -6 | MScompress |
| ---------------- | ----------: | ----------: | ------: | ------: | ----: | ---------: |
| 15HCD            |        3.03 |       12.75 |    1.64 |    4.64 | 10.09 |     256.68 |
| KOR2491          |        2.28 |        3.75 |    1.65 |    4.61 | 10.16 |     450.73 |
| crosslink        |        2.78 |        4.53 |    1.62 |    4.45 | 10.08 |     960.10 |

- Median peak resident set size.

## Where mzarc is not best

Each peer on one thread against `mzarc exact`:

- **15HCD:** `MScompress` is 4.6% smaller than `mzarc exact`.
- **KOR2491:** `MScompress` is 5.7% smaller than `mzarc exact`.

## How the numbers are taken

- `bench/run.sh` measures one input: it builds the stripped ReleaseFast binary, runs each command once without timing and then a number of times under zebrac, each time into a file that does not exist yet, and checks what comes back. The median counts.
- mzarc is measured anew for every version. The rows of the other tools stay, because neither they nor the files change. The machine is the same, its speed on a day is not: speeds within 20% of each other count as equal. Each report names the days and flags timings whose spread is wide.
- `cmp` checks the archives that restore the mzML byte for byte. For MScompress and the lossy archive, `validation/compare.zig` compares every array of the restored file with the original.
- mzarc is single-threaded. Each report adds pigz, zstd, xz, and MScompress on four workers, marked `[P]`.

## Run it

```bash
bash bench/setup.sh          # bench/venv for the report and figures
bash tools/build_mscompress.sh   # the MScompress peer, once
bash bench/run.sh --samples 15 ~/Github/data/mzml/PXD075509/15HCD_1.mzML
bench/venv/bin/python -I bench/summary.py
```

- `run.sh` needs Zig 0.16.0, zebrac 0.6.2, gzip, pigz, zstd, xz, and jq on `PATH`, and MScompress at `tools/bin/mscompress-msz` ([tools/README.md](../tools/README.md)). zebrac is Linux-only and needs `perf_event_open`; the runner has no fallback measurement source.
- The rows of the other tools are kept in ignored `tmp/bench/cache/`, so only the first run on a file takes long: `xz -6` alone needs minutes for a large one. `--peers` measures them anew.
- A run writes to ignored `tmp/bench/runs/`, under a name that ends in `.partial` until it finishes. An accepted run is copied to `results/LABEL/`, and `summary.py` rebuilds this page from those directories; `report.py` redraws one input's report and figures from its rows.
- `bash bench/run.sh --check` runs the harness on the tiny parser example in the data root (`~/Github/data/mzml`, or `MZARC_DATA`): complete, with rows used again, and with a peer that fails. Parser examples need `--sanity`, which labels the report as a wiring check and draws no figures.
- Only the figures and reports use Python, from the pinned `bench/venv`; the mzarc build, its tests, and the measurements do not.

## Versions

- `mzarc 0.5.0-13-gafdad68`: 2026-12-23, 9 to 15 timed runs of each command
- `gzip 1.14`, `pigz 2.8`, `zstd 1.6.0`, `xz 5.8.2`, `MScompress 1.0.16`: 2026-12-04, 3 to 5 timed runs of each command
- AMD Ryzen 9 3950X 16-Core Processor; Linux 7.3.10-300.fc45.x86_64 x86_64 GNU/Linux; `zebrac 0.6.2`

[15HCD]: results/15HCD/report.md
[KOR2491]: results/KOR2491/report.md
[crosslink]: results/crosslink/report.md
