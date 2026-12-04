<!-- markdownlint-disable MD013 MD033 MD041 -->

# 15HCD_1.mzML

75.55 MiB of mzML holding 9,001 spectra (917 MS1, 8,084 MS2) and 2,668,458 peaks. Every method reads this file and every percentage and speed is relative to its size, so the rows compare directly; what each archive restores differs by section.

## Key findings

- **Whole document, byte exact:** `mzarc exact` writes 22.67 MiB, 30.00% of the mzML, 3.09% smaller than the smallest general-purpose archive, `xz -6 -T1` (30.96%). It encodes at 303.45 MiB/s and decodes at 890.99 MiB/s, second-fastest in both directions among the 5 single-threaded methods (`zstd -3 --single-thread` is the fastest other at 332.46 and 938.56 MiB/s), with 8.98 and 4.55 MiB peak RSS.
- **Spectra only:** `mzarc dump` then `mzarc encode` keep the Dump V1 fields in 14.46 MiB, 19.14% of the mzML, 33.13% smaller than `MScompress -t1` (28.63%). Counting the 0.328 s conversion, the path runs at 164.45 MiB/s of mzML, 1.95x the speed of `MScompress -t1`; decoding returns Dump V1 records, where MScompress writes an mzML document.
- **Lossy:** the lossy document archive is 20.56% of the mzML, 31.49% smaller than the exact archive. Largest observed errors: m/z unchanged (its arrays hold f32 values, which the profile restores exactly), and log1p intensity 0.000642643 against a format-wide limit of 0.005415332.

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
| mzarc exact             | 1 / 1   |      22.67 |    30.00% |       303.45 |       890.99 |             8.98 |             4.55 |
| gzip -6                 | 1 / 1   |      24.29 |    32.14% |        58.91 |       424.87 |             1.82 |             1.64 |
| pigz -6 -p1             | 1 / 1   |      24.08 |    31.87% |       113.18 |       408.62 |             2.91 |             2.23 |
| pigz -6 -p4 [P]         | 4 / 4   |      24.08 |    31.87% |       407.23 |       474.14 |             4.66 |             2.17 |
| zstd -3 --single-thread | 1 / 1   |      23.63 |    31.27% |       332.46 |       938.56 |             5.34 |             4.64 |
| zstd -3 -T4 [P]         | 4 / 1   |      23.61 |    31.26% |       946.75 |       916.22 |            74.61 |             4.64 |
| xz -6 -T1               | 1 / 1   |      23.39 |    30.96% |         5.28 |        83.10 |            94.85 |            10.09 |
| xz -6 -T4 [P]           | 4 / 4   |      23.40 |    30.97% |        13.74 |       201.69 |           427.10 |           116.80 |

| Method                  | Encode (ms) | IQR (ms) | Decode (ms) | IQR (ms) |
| ----------------------- | ----------: | -------: | ----------: | -------: |
| mzarc exact             |       249.0 |      9.1 |        84.8 |      5.2 |
| gzip -6                 |     1,282.5 |     13.4 |       177.8 |      2.3 |
| pigz -6 -p1             |       667.5 |      8.4 |       184.9 |     10.5 |
| pigz -6 -p4 [P]         |       185.5 |      7.2 |       159.3 |     21.2 |
| zstd -3 --single-thread |       227.2 |      1.0 |        80.5 |      0.4 |
| zstd -3 -T4 [P]         |        79.8 |      7.4 |        82.5 |      0.8 |
| xz -6 -T1               |    14,312.2 |    716.0 |       909.2 |     21.6 |
| xz -6 -T4 [P]           |     5,498.5 |    109.8 |       374.6 |      3.6 |

## Spectra only

These archives keep the spectra, not the document. `mzarc spectra` is `mzarc dump` (mzML to Dump V1) followed by `mzarc encode`; its encode time is the sum of the two measured steps, and its decode returns the Dump V1 records. MScompress reads the mzML directly and decodes to an mzML document. Both are checked by converting what they restore to Dump V1 and comparing it byte for byte with the reference dump.

| Method             | Threads | Size (MiB) | % of mzML | Encode MiB/s | Decode MiB/s | Encode RSS (MiB) | Decode RSS (MiB) |
| ------------------ | ------- | ---------: | --------: | -----------: | -----------: | ---------------: | ---------------: |
| mzarc spectra      | 1 / 1   |      14.46 |    19.14% |       164.45 |       505.51 |             9.04 |             6.83 |
| MScompress -t1     | 1 / 1   |      21.63 |    28.63% |        84.29 |        13.20 |           254.54 |           256.68 |
| MScompress -t4 [P] | 4 / 4   |      21.62 |    28.62% |       212.10 |        37.39 |           272.41 |           214.97 |

| Method             | Encode (ms) | IQR (ms) | Decode (ms) | IQR (ms) |
| ------------------ | ----------: | -------: | ----------: | -------: |
| mzarc spectra      |       459.4 |      9.5 |       149.5 |      2.3 |
| MScompress -t1     |       896.3 |     10.4 |     5,722.0 |     28.1 |
| MScompress -t4 [P] |       356.2 |      6.4 |     2,020.8 |     30.4 |

## Lossy archives

The lossy archives trade bounded m/z and intensity error for size; the exact archive is the first row for reference. `mzarc spectra lossy` adds the measured `mzarc dump` to its encode, like `mzarc spectra`.

| Method              | Validation           | Size (MiB) | % of mzML | Encode MiB/s | Decode MiB/s | Encode RSS (MiB) | Decode RSS (MiB) |
| ------------------- | -------------------- | ---------: | --------: | -----------: | -----------: | ---------------: | ---------------: |
| mzarc exact         | byte exact           |      22.67 |    30.00% |       303.45 |       890.99 |             8.98 |             4.55 |
| mzarc lossy         | mzML lossy bounds    |      15.53 |    20.56% |        69.95 |       106.66 |             2.51 |             1.78 |
| mzarc spectra lossy | Dump V1 lossy bounds |      12.66 |    16.76% |       140.49 |       467.38 |             9.79 |             6.84 |

Largest errors `mzarc validate` observed after the timed runs:

- `mzarc lossy`: m/z 0.000000000000 Da, log1p intensity 0.000642643 (format-wide limit 0.005415332); arrays transformed: 18002 of 18007.
- `mzarc spectra lossy`: m/z 0.000001000000 Da, log1p intensity 0.000644625 (format-wide limit 0.005415332); arrays transformed: every array.

The document profile keeps an array exact when the profile cannot hold it: 32-bit m/z, unsupported compression, negative or non-finite intensity. A transformed f64 m/z array whose values are all f32 decodes to its source values exactly. Errors are measured over the values that changed.

## Steps of the spectra path

Each step of `mzarc spectra`, then the commands that check and describe its round trip. `validate` reads both dumps, so its input counts both; every command reads one record or one block at a time.

| Step                 | Input (MiB) | Output (MiB) | Median (ms) | IQR (ms) | Input MiB/s | Peak RSS (MiB) |
| -------------------- | ----------: | -----------: | ----------: | -------: | ----------: | -------------: |
| `mzarc dump`         |       75.55 |        30.78 |       327.8 |      5.4 |      230.49 |           1.26 |
| `mzarc encode`       |       30.78 |        14.46 |       131.6 |      4.1 |      233.80 |           9.04 |
| `mzarc decode`       |       14.46 |        30.78 |       149.5 |      2.3 |       96.77 |           6.83 |
| `mzarc validate`     |       61.56 |            - |        25.9 |      1.9 |    2,372.77 |           1.01 |
| `mzarc dump-inspect` |       30.78 |            - |         6.8 |      0.5 |    4,528.12 |           0.87 |
| `mzarc inspect`      |       14.46 |            - |        70.3 |      4.9 |      205.70 |           6.68 |

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="figures/memory-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="figures/memory-light.png">
    <img src="figures/memory-light.png" alt="Peak RSS of every method on this file, encode and decode" width="100%">
  </picture>
</p>

## Run context

- Source: `<data root>/PXD075509/15HCD_1.mzML`
- Measured: 2026-12-04T05:11:33-07:00
- Host: AMD Ryzen 9 3950X 16-Core Processor; Linux 7.3.6-200.fc44.x86_64 x86_64 GNU/Linux
- CPU frequency governor: schedutil
- Load average (1, 5, 15 min): 1.67 2.10 2.81 before the build, 3.75 2.95 2.98 after the last measurement
- mzarc build: stripped ReleaseFast, single-threaded
- Sampling: 5 measurements per operation after one warmup
- Parallel rows: 4 workers, marked `[P]`; the Threads column gives encode / decode
- Timing: median wall time with its interquartile range (IQR); MiB/s is the mzML size divided by the median
- Peak RSS: median zebrac direct-child RSS; for a summed path, the larger step's
- Spread: 5 of 26 timings have an IQR above 5% of their median (largest: `pigz -6 -p4 [P]` decode 13.3%, `zstd -3 -T4 [P]` encode 9.2%, `mzarc exact` decode 6.1%); compare those only after a repeat run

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
