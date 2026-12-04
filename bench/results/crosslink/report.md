<!-- markdownlint-disable MD013 MD033 MD041 -->

# 20080_L8B1_crosslink_1.mzML

375.81 MiB of mzML holding 4,633 spectra (1,464 MS1, 3,169 MS2) and 33,889,014 peaks. Every method reads this file and every percentage and speed is relative to its size, so the rows compare directly; what each archive restores differs by section.

## Key findings

- **Whole document, byte exact:** `mzarc exact` writes 265.35 MiB, 70.61% of the mzML, 0.61% smaller than the smallest general-purpose archive, `zstd -3 -T4 [P]` (71.04%). It encodes at 434.09 MiB/s and decodes at 832.08 MiB/s, second-fastest to encode and the fastest to decode among the 5 single-threaded methods (`zstd -3 --single-thread` is the fastest other at 472.74 and 637.96 MiB/s), with 6.30 and 4.25 MiB peak RSS.
- **Spectra only:** `mzarc dump` then `mzarc encode` keep the Dump V1 fields in 282.26 MiB, 75.11% of the mzML, 2.07% larger than `MScompress -t1` (73.58%). Counting the 1.256 s conversion, the path runs at 110.85 MiB/s of mzML, 1.63x the speed of `MScompress -t1`; decoding returns Dump V1 records, where MScompress writes an mzML document.
- **Lossy:** the lossy document archive is 15.78% of the mzML, 77.65% smaller than the exact archive. Largest observed errors: m/z 0.000001000000 Da, and log1p intensity 0.000561114 against a format-wide limit of 0.005415332.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="figures/tradeoff-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="figures/tradeoff-light.png">
    <img src="figures/tradeoff-light.png" alt="Archive size against encode and decode speed for every method on this file" width="100%">
  </picture>
</p>

## Whole document, byte exact

Each archive restores the mzML file byte for byte, checked with `cmp` before and after timing. gzip, pigz, zstd, and xz are general-purpose compressors; mzarc's exact archive models the document's spectrum arrays.

| Method                  | Threads | Size (MiB) | % of mzML | Encode MiB/s | Decode MiB/s | Encode RSS (MiB) | Decode RSS (MiB) |
| ----------------------- | ------- | ---------: | --------: | -----------: | -----------: | ---------------: | ---------------: |
| mzarc exact             | 1 / 1   |     265.35 |    70.61% |       434.09 |       832.08 |             6.30 |             4.25 |
| gzip -6                 | 1 / 1   |     269.97 |    71.84% |        25.61 |       248.49 |             1.83 |             1.62 |
| pigz -6 -p1             | 1 / 1   |     268.74 |    71.51% |        54.62 |       263.23 |             2.73 |             2.20 |
| pigz -6 -p4 [P]         | 4 / 4   |     268.74 |    71.51% |       207.01 |       276.58 |             5.15 |             2.16 |
| zstd -3 --single-thread | 1 / 1   |     267.01 |    71.05% |       472.74 |       637.96 |             5.15 |             4.45 |
| zstd -3 -T4 [P]         | 4 / 1   |     266.97 |    71.04% |     1,501.09 |       639.19 |            91.15 |             4.66 |
| xz -6 -T1               | 1 / 1   |     270.54 |    71.99% |         2.47 |        37.56 |            94.91 |            10.08 |
| xz -6 -T4 [P]           | 4 / 4   |     270.54 |    71.99% |         9.74 |       144.07 |           592.61 |           262.05 |

| Method                  | Encode (ms) | IQR (ms) | Decode (ms) | IQR (ms) |
| ----------------------- | ----------: | -------: | ----------: | -------: |
| mzarc exact             |       865.8 |      4.1 |       451.7 |      2.8 |
| gzip -6                 |    14,673.3 |    134.0 |     1,512.4 |     11.5 |
| pigz -6 -p1             |     6,880.1 |    351.3 |     1,427.7 |     19.5 |
| pigz -6 -p4 [P]         |     1,815.5 |     32.2 |     1,358.8 |     32.2 |
| zstd -3 --single-thread |       795.0 |      6.0 |       589.1 |      8.3 |
| zstd -3 -T4 [P]         |       250.4 |     13.3 |       588.0 |      3.8 |
| xz -6 -T1               |   152,271.1 |  4,821.0 |    10,006.6 |    137.8 |
| xz -6 -T4 [P]           |    38,586.8 |  1,249.7 |     2,608.6 |      6.3 |

## Spectra only

These archives keep the spectra, not the document. `mzarc spectra` is `mzarc dump` (mzML to Dump V1) followed by `mzarc encode`; its encode time is the sum of the two measured steps, and its decode returns the Dump V1 records. MScompress reads the mzML directly and decodes to an mzML document. Both are checked by converting what they restore to Dump V1 and comparing it byte for byte with the reference dump.

| Method             | Threads | Size (MiB) | % of mzML | Encode MiB/s | Decode MiB/s | Encode RSS (MiB) | Decode RSS (MiB) |
| ------------------ | ------- | ---------: | --------: | -----------: | -----------: | ---------------: | ---------------: |
| mzarc spectra      | 1 / 1   |     282.26 |    75.11% |       110.85 |       247.44 |            32.88 |            18.81 |
| MScompress -t1     | 1 / 1   |     276.53 |    73.58% |        67.85 |        10.44 |           630.95 |           960.10 |
| MScompress -t4 [P] | 4 / 4   |     276.61 |    73.60% |       168.81 |        28.68 |           773.46 |         1,379.36 |

| Method             | Encode (ms) | IQR (ms) | Decode (ms) | IQR (ms) |
| ------------------ | ----------: | -------: | ----------: | -------: |
| mzarc spectra      |     3,390.2 |     37.5 |     1,518.8 |     11.3 |
| MScompress -t1     |     5,538.6 |     62.4 |    35,984.4 |    210.0 |
| MScompress -t4 [P] |     2,226.3 |     47.9 |    13,104.1 |    168.0 |

## Lossy archives

The lossy archives trade bounded m/z and intensity error for size; the exact archive is the first row for reference. `mzarc spectra lossy` adds the measured `mzarc dump` to its encode, like `mzarc spectra`.

| Method              | Validation           | Size (MiB) | % of mzML | Encode MiB/s | Decode MiB/s | Encode RSS (MiB) | Decode RSS (MiB) |
| ------------------- | -------------------- | ---------: | --------: | -----------: | -----------: | ---------------: | ---------------: |
| mzarc exact         | byte exact           |     265.35 |    70.61% |       434.09 |       832.08 |             6.30 |             4.25 |
| mzarc lossy         | mzML lossy bounds    |      59.31 |    15.78% |       104.49 |        95.53 |             3.37 |             3.53 |
| mzarc spectra lossy | Dump V1 lossy bounds |     111.94 |    29.79% |       106.29 |       308.05 |            22.38 |            15.31 |

Largest errors `mzarc validate` observed after the timed runs:

- `mzarc lossy`: m/z 0.000001000000 Da, log1p intensity 0.000561114 (format-wide limit 0.005415332); arrays transformed: 9264 of 9269.
- `mzarc spectra lossy`: m/z 0.000001000000 Da, log1p intensity 0.000561145 (format-wide limit 0.005415332); arrays transformed: every array.

The document profile keeps an array exact when the profile cannot hold it: 32-bit m/z, unsupported compression, negative or non-finite intensity. A transformed f64 m/z array whose values are all f32 decodes to its source values exactly. Errors are measured over the values that changed.

## Steps of the spectra path

Each step of `mzarc spectra`, then the commands that check and describe its round trip. `validate` reads both dumps, so its input counts both; every command reads one record or one block at a time.

| Step                 | Input (MiB) | Output (MiB) | Median (ms) | IQR (ms) | Input MiB/s | Peak RSS (MiB) |
| -------------------- | ----------: | -----------: | ----------: | -------: | ----------: | -------------: |
| `mzarc dump`         |      375.81 |       387.95 |     1,256.2 |     18.2 |      299.17 |           3.01 |
| `mzarc encode`       |      387.95 |       282.26 |     2,134.0 |     19.3 |      181.79 |          32.88 |
| `mzarc decode`       |      282.26 |       387.95 |     1,518.8 |     11.3 |      185.84 |          18.81 |
| `mzarc validate`     |      775.91 |            - |       136.6 |      2.7 |    5,678.17 |           2.26 |
| `mzarc dump-inspect` |      387.95 |            - |        59.0 |      1.0 |    6,573.37 |           1.26 |
| `mzarc inspect`      |      282.26 |            - |     1,319.5 |      8.1 |      213.91 |          18.68 |

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="figures/memory-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="figures/memory-light.png">
    <img src="figures/memory-light.png" alt="Peak RSS of every method on this file, encode and decode" width="100%">
  </picture>
</p>

## Run context

- Source: `<data root>/20080_L8B1_crosslink_1.mzML`
- Measured: 2026-12-04T05:49:15-07:00
- Host: AMD Ryzen 9 3950X 16-Core Processor; Linux 7.3.6-200.fc44.x86_64 x86_64 GNU/Linux
- CPU frequency governor: schedutil
- Load average (1, 5, 15 min): 2.07 2.46 2.75 before the build, 2.87 3.03 2.87 after the last measurement
- mzarc build: stripped ReleaseFast, single-threaded
- Sampling: 3 measurements per operation after one warmup
- Parallel rows: 4 workers, marked `[P]`; the Threads column gives encode / decode
- Timing: median wall time with its interquartile range (IQR); MiB/s is the mzML size divided by the median
- Peak RSS: median zebrac direct-child RSS; for a summed path, the larger step's
- Spread: 2 of 26 timings have an IQR above 5% of their median (largest: `zstd -3 -T4 [P]` encode 5.3%, `pigz -6 -p1` encode 5.1%); compare those only after a repeat run

## Validation boundaries

- `mzarc exact`, gzip, pigz, zstd, and xz reproduce the mzML file byte for byte.
- `mzarc spectra` reproduces the reference Dump V1 byte for byte, and `mzarc validate --mode=lossless` accepts it.
- MScompress reproduces the fields Dump V1 keeps, not necessarily the document bytes: its decoded mzML goes through `mzarc dump` and must equal the reference dump byte for byte.
- `mzarc lossy` passes `mzarc validate --mode=mzml-lossy` on the Dump V1 of its decoded document: every peak is unchanged or carries the same transform within the same limit. The archive restores every other document byte; the test suite checks that.
- `mzarc spectra lossy` passes `mzarc validate --mode=lossy`: metadata exact, every m/z equal to its quantized value, and intensity within the format-wide log1p limit.

## Limits

- One file and one acquisition shape; the benchmark index compares several.
- The lossy rows trade bounded spectrum error for size; compare them with each other and with the exact archive, not as lossless results.
- The runner does not clear filesystem caches, randomize operation order, isolate CPUs, or control system load and CPU frequency. The load average and spread lines show how quiet the run was.
- Wall time and RSS are measurements from one host, not portable guarantees.

## Tool versions

- mzarc: `v0.5.0` at `7eef7ac`; Zig `0.16.0`; mzML reading by zmz `0.2.0`
- Measurement: `zebrac 0.6.2`
- General-purpose compressors: `gzip 1.14`; `pigz 2.8`; `zstd 1.6.0`; `xz 5.8.2`
- Spectra compressor: `MScompress 1.0.16`
- Report: `jq-1.8.1`; `matplotlib 3.11.2`

## Machine-readable rows

The full-precision rows sit beside this report; the tables above round them.

- [exact.tsv](exact.tsv), [spectra.tsv](spectra.tsv), [lossy.tsv](lossy.tsv): method, threads, validation, artifact bytes, percent of mzML, encode median, IQR (ms), MiB/s, RSS (MiB), the same four for decode, encode and decode mean and SD (ms), median instructions, and mzML bytes.
- [lossy-errors.tsv](lossy-errors.tsv): method, max m/z error (Da), max log1p intensity error, format-wide log1p limit, arrays transformed.
- [steps.tsv](steps.tsv): step, input bytes, output bytes, median and IQR (ms), input MiB/s, peak RSS (MiB), median instructions.
- [context.tsv](context.tsv): the run context and tool versions above.
