<!-- markdownlint-disable MD013 MD033 MD041 -->

# Benchmarks

How mzarc compares with the tools people use to shrink mzML files, on three inputs of different shapes. Every method reads the mzML file and every size and speed is relative to it, so the rows compare directly. Each input's report holds the detail: the parallel runs, timing spread, the steps of the spectra path, and the commands that check an archive.

| Input                                    | Dataset   | Shape                              | mzML (MiB) | Spectra |      Peaks |
| ---------------------------------------- | --------- | ---------------------------------- | ---------: | ------: | ---------: |
| [15HCD](results/15HCD/report.md)         | PXD075509 | negative mode, the reference input |      75.55 |   9,001 |  2,668,458 |
| [KOR2491](results/KOR2491/report.md)     | -         | profile spectra                    |      74.65 |   1,004 | 17,311,478 |
| [crosslink](results/crosslink/report.md) | PXD070424 | profile, large spectra             |     375.81 |   4,633 | 33,889,014 |

## Size

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="summary/01-size-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="summary/01-size-light.png">
    <img src="summary/01-size-light.png" alt="Archive size as a share of the mzML, per input and tool" width="100%">
  </picture>
</p>

| Input     | mzarc exact | gzip -6 | zstd -3 |  xz -6 | mzarc lossy | mzarc spectra | MScompress |
| --------- | ----------: | ------: | ------: | -----: | ----------: | ------------: | ---------: |
| 15HCD     |      30.00% |  32.14% |  31.27% | 30.96% |      20.56% |        19.14% |     28.63% |
| KOR2491   |      70.99% |  73.49% |  72.49% | 71.99% |      44.44% |       109.89% |     66.94% |
| crosslink |      70.61% |  71.84% |  71.05% | 71.99% |      15.78% |        75.11% |     73.58% |

- Archive size as a share of the mzML file. The first five restore the whole document, byte exact except `mzarc lossy`; `mzarc spectra` and MScompress restore the spectra only.
- `mzarc lossy` keeps m/z and intensity within the format's bounds; each report gives the largest error observed.

## Speed

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="summary/02-speed-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="summary/02-speed-light.png">
    <img src="summary/02-speed-light.png" alt="Encode and decode speed per input and tool" width="100%">
  </picture>
</p>

| Encode (MiB/s) | mzarc exact | gzip -6 | zstd -3 | xz -6 | mzarc spectra | MScompress |
| -------------- | ----------: | ------: | ------: | ----: | ------------: | ---------: |
| 15HCD          |       303.4 |    58.9 |   332.5 |   5.3 |         164.4 |       84.3 |
| KOR2491        |       319.1 |    23.9 |   398.4 |   2.2 |          71.1 |       35.5 |
| crosslink      |       434.1 |    25.6 |   472.7 |   2.5 |         110.9 |       67.9 |

| Decode (MiB/s) | mzarc exact | gzip -6 | zstd -3 | xz -6 | mzarc spectra | MScompress |
| -------------- | ----------: | ------: | ------: | ----: | ------------: | ---------: |
| 15HCD          |       891.0 |   424.9 |   938.6 |  83.1 |         505.5 |       13.2 |
| KOR2491        |       670.8 |   216.5 |   650.7 |  38.3 |         157.7 |        3.6 |
| crosslink      |       832.1 |   248.5 |   638.0 |  37.6 |         247.4 |       10.4 |

- MiB of mzML per second at the median wall time, every tool on one thread.
- `mzarc spectra` includes `mzarc dump`, the mzML conversion, in its encode; it decodes to Dump V1 records, where MScompress writes an mzML document.

## Memory

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="summary/03-memory-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="summary/03-memory-light.png">
    <img src="summary/03-memory-light.png" alt="Peak memory per input and tool" width="100%">
  </picture>
</p>

| Encode RSS (MiB) | mzarc exact | gzip -6 | zstd -3 | xz -6 | mzarc spectra | MScompress |
| ---------------- | ----------: | ------: | ------: | ----: | ------------: | ---------: |
| 15HCD            |        8.98 |    1.82 |    5.34 | 94.85 |          9.04 |     254.54 |
| KOR2491          |        5.05 |    1.88 |    5.15 | 94.91 |         20.57 |     288.96 |
| crosslink        |        6.30 |    1.83 |    5.15 | 94.91 |         32.88 |     630.95 |

| Decode RSS (MiB) | mzarc exact | gzip -6 | zstd -3 | xz -6 | mzarc spectra | MScompress |
| ---------------- | ----------: | ------: | ------: | ----: | ------------: | ---------: |
| 15HCD            |        4.55 |    1.64 |    4.64 | 10.09 |          6.83 |     256.68 |
| KOR2491          |        3.45 |    1.65 |    4.61 | 10.16 |         15.24 |     450.73 |
| crosslink        |        4.25 |    1.62 |    4.45 | 10.08 |         18.81 |     960.10 |

- Median peak resident set size; `mzarc spectra` shows the larger of its two steps.

## Where mzarc is not best

Each single-threaded general-purpose compressor against `mzarc exact`, and MScompress against `mzarc spectra`:

- **15HCD:** `zstd -3` encodes faster than `mzarc exact` (1.10x).
- **15HCD:** `zstd -3` decodes faster than `mzarc exact` (1.05x).
- **KOR2491:** `zstd -3` encodes faster than `mzarc exact` (1.25x).
- **KOR2491:** `MScompress -t1` is 39.1% smaller than `mzarc spectra`.
- **crosslink:** `zstd -3` encodes faster than `mzarc exact` (1.09x).
- **crosslink:** `MScompress -t1` is 2.0% smaller than `mzarc spectra`.

## How the numbers are taken

- `bench/run.sh` measures one input: it builds the stripped ReleaseFast binary, checks every round trip before and after timing, and measures each operation with zebrac (one warmup, then a fixed number of samples: five on inputs under 100 MB, three on larger ones).
- Every tool runs in the same batch on the same host, so they share its load; each report records the load average and flags timings whose spread is wide.
- The whole-document archives must restore the mzML byte for byte. The spectra-only archives must restore the Dump V1 of the mzML byte for byte. The lossy archives must pass `mzarc validate` in their mode.
- mzarc is single-threaded. Each report adds pigz, zstd, xz, and MScompress on four workers, marked `[P]`.

## Run it

```bash
bash bench/setup.sh          # bench/venv for the report and figures
bash tools/build_mscompress.sh   # the MScompress peer, once
bash bench/run.sh --samples 5 ~/Github/data/mzml/PXD075509/15HCD_1.mzML
bench/venv/bin/python -I bench/summary.py
```

- `run.sh` needs Zig 0.16.0, zebrac 0.6.2, gzip, pigz, zstd, xz, and jq on `PATH`, and MScompress at `tools/bin/mscompress-msz` ([tools/README.md](../tools/README.md)). zebrac is Linux-only and needs `perf_event_open`; the runner has no fallback measurement source.
- Each operation is one direct zebrac command. The runner requires the reported arguments, sample counts, failure count, and units to match the request before it keeps a result.
- The release version in `build.zig.zon` must match the latest released entry in `CHANGELOG.md`; every other tool's version is queried directly.
- A run writes to ignored `tmp/bench/runs/`. An accepted run is copied to `results/LABEL/` without its zebrac JSON, and `summary.py` rebuilds this page from those directories; `report.py` redraws one input's report and figures from its rows.
- `bash bench/run.sh --check` checks the harness on the tiny parser example in the data root (`~/Github/data/mzml`, or `MZARC_DATA`): argument rejection, output ownership, missing tools, failed validation, malformed zebrac results, and one complete sanity report. Parser examples need `--sanity`, which labels the report as a wiring check and draws no figures.
- Only the figures and reports use Python, from the pinned `bench/venv`; the mzarc build, its tests, and the measurements do not.

## Versions

- mzarc `v0.5.0` at `7eef7ac`; measured 2026-12-04
- AMD Ryzen 9 3950X 16-Core Processor; Linux 7.3.6-200.fc44.x86_64 x86_64 GNU/Linux
- `zebrac 0.6.2`; `gzip 1.14`; `zstd 1.6.0`; `xz 5.8.2`; `MScompress 1.0.16`
