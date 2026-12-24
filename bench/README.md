<!-- markdownlint-disable MD013 MD033 MD041 -->

# Benchmarks

How small, how fast, and with how much memory mzarc compresses mzML files, next to zstd, gzip, xz, and MScompress. The sizes are from 19 files of different instruments, speed and memory from three of them.

What you get back after decompressing:

- **mzarc exact, zstd, gzip, and xz:** the identical file.
- **mzarc lossy:** the file with its m/z and intensity values rounded slightly, within [fixed limits](#what-the-lossy-mode-changes).
- **MScompress:** a file with the same values, which is not identical to the original.

## In short

- **Size:** mzarc exact makes smaller archives than `zstd -3`, `gzip -6`, and `xz -6` on all 19 files. Compared with the best of the three they are 0.6% to 7.5% smaller (median 2.3%) where the mzML stores its peaks with zlib, as most do, and 8.3% to 30.9% where it stores them uncompressed.
- **Speed and memory:** on one thread, mzarc exact compresses 0% to 13% faster than `zstd -3` and decompresses 7% to 29% faster. It needs at most 5.0 MiB of memory. `xz -6` takes 79 to 208 times as long to compress.
- **Lossy mode:** the archives are 5% to 41% of the mzML. Compressing takes 3.6 to 7.8 times as long as with mzarc exact, and decompressing 5.6 to 9.3 times.
- **MScompress:** the archives are smaller than those of mzarc exact on 7 of the 19 files, by 2.7% to 22.4%. Decompressing takes 79 to 205 times as long, and it needs 257 to 960 MiB of memory.

## Size, speed, and memory

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="figures/1-overview-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="figures/1-overview-light.png">
    <img src="figures/1-overview-light.png" alt="Bars of archive size, speed of compressing and decompressing, and peak memory for mzarc exact, mzarc lossy, zstd, gzip, xz, and MScompress, on three mzML files" width="100%">
  </picture>
</p>

- Speed is in MiB of mzML per second. Memory is the peak while compressing or decompressing, whichever is higher.
- `-3` and `-6` are the default compression levels of zstd, gzip, and xz.
- mzarc and zstd are timed in one run, for every version. The times of the other tools are from an earlier day. The machine is the same, but its speed varies from day to day, so differences below 20% mean nothing there.

<details>
<summary>Every number on 15HCD, with four threads too</summary>

| Method                  | Threads   | After decompressing | Size (MiB) | % of mzML | Compress (MiB/s) | Decompress (MiB/s) | Memory, compress | Memory, decompress |
| ----------------------- | --------- | ------------------- | ---------: | --------: | ---------------: | -----------------: | ---------------: | -----------------: |
| mzarc exact             | 1 / 1     | identical file      |      22.66 |    30.00% |            415.0 |            1,047.6 |             5.04 |               3.04 |
| mzarc lossy             | 1 / 1     | rounded peaks       |      12.45 |    16.48% |            115.7 |              171.9 |            10.54 |              12.54 |
| zstd -3 --single-thread | 1 / 1     | identical file      |      23.63 |    31.27% |            381.2 |              958.8 |             5.16 |               4.65 |
| zstd -3 -T4             | 4 / 1+I/O | identical file      |      23.61 |    31.26% |            952.5 |            1,360.8 |            73.45 |               6.38 |
| gzip -6                 | 1 / 1     | identical file      |      24.29 |    32.14% |             58.9 |              424.9 |             1.82 |               1.64 |
| pigz -6 -p1             | 1 / 1     | identical file      |      24.08 |    31.87% |            113.2 |              408.6 |             2.91 |               2.23 |
| pigz -6 -p4             | 4 / 4     | identical file      |      24.08 |    31.87% |            407.2 |              474.1 |             4.66 |               2.17 |
| xz -6 -T1               | 1 / 1     | identical file      |      23.39 |    30.96% |              5.3 |               83.1 |            94.85 |              10.09 |
| xz -6 -T4               | 4 / 4     | identical file      |      23.40 |    30.97% |             13.7 |              201.7 |           427.10 |             116.80 |
| MScompress -t1          | 1 / 1     | same values         |      21.63 |    28.63% |             84.3 |               13.2 |           254.54 |             256.68 |
| MScompress -t4          | 4 / 4     | same values         |      21.62 |    28.62% |            212.1 |               37.4 |           272.41 |             214.97 |

| Method                  | Compress (ms) | IQR (ms) | Decompress (ms) | IQR (ms) | Runs |   Measured |
| ----------------------- | ------------: | -------: | --------------: | -------: | ---: | ---------: |
| mzarc exact             |         182.0 |     10.8 |            72.1 |      4.1 |   15 | 2026-12-23 |
| mzarc lossy             |         652.8 |     16.9 |           439.5 |     21.0 |   15 | 2026-12-23 |
| zstd -3 --single-thread |         198.2 |     11.9 |            78.8 |      5.9 |   15 | 2026-12-23 |
| zstd -3 -T4             |          79.3 |      6.3 |            55.5 |      4.9 |   15 | 2026-12-23 |
| gzip -6                 |       1,282.5 |     13.4 |           177.8 |      2.3 |    5 | 2026-12-04 |
| pigz -6 -p1             |         667.5 |      8.4 |           184.9 |     10.5 |    5 | 2026-12-04 |
| pigz -6 -p4             |         185.5 |      7.2 |           159.3 |     21.2 |    5 | 2026-12-04 |
| xz -6 -T1               |      14,312.2 |    716.0 |           909.2 |     21.6 |    5 | 2026-12-04 |
| xz -6 -T4               |       5,498.5 |    109.8 |           374.6 |      3.6 |    5 | 2026-12-04 |
| MScompress -t1          |         896.3 |     10.4 |         5,722.0 |     28.1 |    5 | 2026-12-04 |
| MScompress -t4          |         356.2 |      6.4 |         2,020.8 |     30.4 |    5 | 2026-12-04 |

- Threads are given for compressing / decompressing, and I/O stands for threads that only read and write. Memory is the peak in MiB. IQR is the interquartile range: how far the middle half of the runs is spread.
- In 9 of 22 timings the IQR is above 5% of the median. The widest: `pigz -6 -p4` decompressing 13%, `zstd -3 -T4` decompressing 9%, `zstd -3 -T4` compressing 8%.
- The load of the machine (averages over 1, 5, and 15 minutes) was 13.47 18.77 17.77 before mzarc's runs and 13.43 18.27 17.63 after them.

</details>

<details>
<summary>Every number on KOR2491, with four threads too</summary>

| Method                  | Threads   | After decompressing | Size (MiB) | % of mzML | Compress (MiB/s) | Decompress (MiB/s) | Memory, compress | Memory, decompress |
| ----------------------- | --------- | ------------------- | ---------: | --------: | ---------------: | -----------------: | ---------------: | -----------------: |
| mzarc exact             | 1 / 1     | identical file      |      52.99 |    70.99% |            450.5 |              749.0 |             3.25 |               2.29 |
| mzarc lossy             | 1 / 1     | rounded peaks       |      25.99 |    34.82% |             57.9 |               80.5 |             4.29 |               3.54 |
| zstd -3 --single-thread | 1 / 1     | identical file      |      54.11 |    72.49% |            398.3 |              697.4 |             5.17 |               4.62 |
| zstd -3 -T4             | 4 / 1+I/O | identical file      |      54.08 |    72.45% |            840.0 |              863.6 |            85.60 |               6.36 |
| gzip -6                 | 1 / 1     | identical file      |      54.86 |    73.49% |             23.9 |              216.5 |             1.88 |               1.65 |
| pigz -6 -p1             | 1 / 1     | identical file      |      54.54 |    73.06% |             52.5 |              248.8 |             2.90 |               2.16 |
| pigz -6 -p4             | 4 / 4     | identical file      |      54.54 |    73.06% |            195.0 |              265.5 |             5.16 |               2.17 |
| xz -6 -T1               | 1 / 1     | identical file      |      53.74 |    71.99% |              2.2 |               38.3 |            94.91 |              10.16 |
| xz -6 -T4               | 4 / 4     | identical file      |      53.68 |    71.92% |              6.5 |              105.9 |           448.34 |             153.13 |
| MScompress -t1          | 1 / 1     | same values         |      49.97 |    66.94% |             35.5 |                3.6 |           288.96 |             450.73 |
| MScompress -t4          | 4 / 4     | same values         |      50.02 |    67.01% |            104.0 |               12.5 |           406.73 |             429.11 |

| Method                  | Compress (ms) | IQR (ms) | Decompress (ms) | IQR (ms) | Runs |   Measured |
| ----------------------- | ------------: | -------: | --------------: | -------: | ---: | ---------: |
| mzarc exact             |         165.7 |      8.0 |            99.7 |      5.9 |   15 | 2026-12-23 |
| mzarc lossy             |       1,290.1 |     24.5 |           926.7 |     21.1 |   15 | 2026-12-23 |
| zstd -3 --single-thread |         187.4 |     13.8 |           107.0 |      2.5 |   15 | 2026-12-23 |
| zstd -3 -T4             |          88.9 |      3.9 |            86.4 |      4.1 |   15 | 2026-12-23 |
| gzip -6                 |       3,122.0 |     43.9 |           344.8 |      9.6 |    5 | 2026-12-04 |
| pigz -6 -p1             |       1,421.3 |      7.5 |           300.1 |      2.7 |    5 | 2026-12-04 |
| pigz -6 -p4             |         382.8 |      9.8 |           281.1 |     19.2 |    5 | 2026-12-04 |
| xz -6 -T1               |      33,215.1 |    423.8 |         1,951.1 |    151.6 |    5 | 2026-12-04 |
| xz -6 -T4               |      11,458.6 |    346.4 |           704.7 |     20.4 |    5 | 2026-12-04 |
| MScompress -t1          |       2,104.2 |      5.3 |        20,457.1 |     16.0 |    5 | 2026-12-04 |
| MScompress -t4          |         717.6 |      8.3 |         5,952.0 |     27.8 |    5 | 2026-12-04 |

- Threads are given for compressing / decompressing, and I/O stands for threads that only read and write. Memory is the peak in MiB. IQR is the interquartile range: how far the middle half of the runs is spread.
- In 4 of 22 timings the IQR is above 5% of the median. The widest: `xz -6 -T1` decompressing 8%, `zstd -3 --single-thread` compressing 7%, `pigz -6 -p4` decompressing 7%.
- The load of the machine (averages over 1, 5, and 15 minutes) was 13.43 18.27 17.63 before mzarc's runs and 10.56 16.69 17.13 after them.

</details>

<details>
<summary>Every number on crosslink, with four threads too</summary>

| Method                  | Threads   | After decompressing | Size (MiB) | % of mzML | Compress (MiB/s) | Decompress (MiB/s) | Memory, compress | Memory, decompress |
| ----------------------- | --------- | ------------------- | ---------: | --------: | ---------------: | -----------------: | ---------------: | -----------------: |
| mzarc exact             | 1 / 1     | identical file      |     265.35 |    70.61% |            513.9 |              875.3 |             4.29 |               2.54 |
| mzarc lossy             | 1 / 1     | rounded peaks       |      63.63 |    16.93% |            110.9 |              156.1 |             4.96 |               4.04 |
| zstd -3 --single-thread | 1 / 1     | identical file      |     267.01 |    71.05% |            515.7 |              680.9 |             5.36 |               4.61 |
| zstd -3 -T4             | 4 / 1+I/O | identical file      |     266.97 |    71.04% |          1,404.2 |              826.4 |            90.37 |               6.65 |
| gzip -6                 | 1 / 1     | identical file      |     269.97 |    71.84% |             25.6 |              248.5 |             1.83 |               1.62 |
| pigz -6 -p1             | 1 / 1     | identical file      |     268.74 |    71.51% |             54.6 |              263.2 |             2.73 |               2.20 |
| pigz -6 -p4             | 4 / 4     | identical file      |     268.74 |    71.51% |            207.0 |              276.6 |             5.15 |               2.16 |
| xz -6 -T1               | 1 / 1     | identical file      |     270.54 |    71.99% |              2.5 |               37.6 |            94.91 |              10.08 |
| xz -6 -T4               | 4 / 4     | identical file      |     270.54 |    71.99% |              9.7 |              144.1 |           592.61 |             262.05 |
| MScompress -t1          | 1 / 1     | same values         |     276.53 |    73.58% |             67.9 |               10.4 |           630.95 |             960.10 |
| MScompress -t4          | 4 / 4     | same values         |     276.61 |    73.60% |            168.8 |               28.7 |           773.46 |           1,379.36 |

| Method                  | Compress (ms) | IQR (ms) | Decompress (ms) | IQR (ms) | Runs |   Measured |
| ----------------------- | ------------: | -------: | --------------: | -------: | ---: | ---------: |
| mzarc exact             |         731.2 |     42.7 |           429.4 |     25.8 |    9 | 2026-12-23 |
| mzarc lossy             |       3,387.9 |    118.3 |         2,407.2 |    107.8 |    9 | 2026-12-23 |
| zstd -3 --single-thread |         728.7 |     38.8 |           552.0 |     21.6 |    9 | 2026-12-23 |
| zstd -3 -T4             |         267.6 |      5.9 |           454.8 |     27.4 |    9 | 2026-12-23 |
| gzip -6                 |      14,673.3 |    134.0 |         1,512.4 |     11.5 |    3 | 2026-12-04 |
| pigz -6 -p1             |       6,880.1 |    351.3 |         1,427.7 |     19.5 |    3 | 2026-12-04 |
| pigz -6 -p4             |       1,815.5 |     32.2 |         1,358.8 |     32.2 |    3 | 2026-12-04 |
| xz -6 -T1               |     152,271.1 |  4,821.0 |        10,006.6 |    137.8 |    3 | 2026-12-04 |
| xz -6 -T4               |      38,586.8 |  1,249.7 |         2,608.6 |      6.3 |    3 | 2026-12-04 |
| MScompress -t1          |       5,538.6 |     62.4 |        35,984.4 |    210.0 |    3 | 2026-12-04 |
| MScompress -t4          |       2,226.3 |     47.9 |        13,104.1 |    168.0 |    3 | 2026-12-04 |

- Threads are given for compressing / decompressing, and I/O stands for threads that only read and write. Memory is the peak in MiB. IQR is the interquartile range: how far the middle half of the runs is spread.
- In 5 of 22 timings the IQR is above 5% of the median. The widest: `zstd -3 -T4` decompressing 6%, `mzarc exact` decompressing 6%, `mzarc exact` compressing 6%.
- The load of the machine (averages over 1, 5, and 15 minutes) was 10.56 16.69 17.13 before mzarc's runs and 7.60 13.99 16.12 after them.

</details>

## Size on 19 files

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="figures/2-files-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="figures/2-files-light.png">
    <img src="figures/2-files-light.png" alt="Archive size on every file for mzarc exact, mzarc lossy, the smallest of zstd, gzip, and xz, and MScompress, with how much smaller mzarc exact is than the smallest of the three" width="100%">
  </picture>
</p>

- **Peaks stored with zlib:** an exact archive has to give back the identical file, so it keeps the zlib data. It only drops the Base64 encoding, which makes up a quarter of that data in an mzML. The rest of what it saves is XML text.
- **Peaks stored uncompressed:** here mzarc exact compresses the peaks too, so it saves much more.
- **MScompress** unpacks the zlib data and makes new zlib data when it decompresses. That can make its archive smaller, and it is why its file is not identical.
- **The lossy mode** saves nothing more on a file without peaks, or with peaks that need no rounding.

<details>
<summary>All sizes, and where the files are from</summary>

| File           | Instrument and method        | Dataset   | mzML (MiB) | Spectra | mzarc exact | mzarc lossy | zstd -3 | gzip -6 |  xz -6 | MScompress |
| -------------- | ---------------------------- | --------- | ---------: | ------: | ----------: | ----------: | ------: | ------: | -----: | ---------: |
| 15HCD          | Orbitrap Lumos negative mode | PXD075509 |       75.6 |   9,001 |      30.00% |      16.48% |  31.27% |  32.14% | 30.96% |     28.63% |
| KOR2491        | Waters profile mode          | -         |       74.6 |   1,004 |      70.99% |      34.82% |  72.49% |  73.49% | 71.99% |     66.94% |
| crosslink      | Orbitrap XL profile MS1      | PXD070424 |      375.8 |   4,633 |      70.61% |      16.93% |  71.05% |  71.84% | 71.99% |     73.58% |
| qtrap-mrm      | QTRAP 6500 MRM chromatograms | PXD066465 |        3.0 |       0 |       5.66% |       5.62% |   8.29% |   9.98% |  6.17% |      fails |
| agilent-gc     | Agilent GC-MS                | -         |       11.8 |   2,594 |      27.09% |      11.25% |  28.09% |  28.94% | 27.91% |     21.02% |
| fusion-prm     | Orbitrap Fusion PRM          | PXD006618 |       14.7 |   2,103 |      26.36% |      12.61% |  27.17% |  28.27% | 27.09% |     25.00% |
| orbitrap-tmt   | Orbitrap TMT MS2 spectra     | -         |       20.1 |   2,732 |      15.39% |      11.67% |  26.45% |  31.19% | 22.27% |     26.41% |
| iontrap-ms2    | Ion trap MS2 spectra         | -         |       34.2 |   4,535 |      15.12% |      11.38% |  23.35% |  25.58% | 21.51% |     23.31% |
| tripletof      | TripleTOF 5600 DDA           | -         |       38.4 |   1,502 |      64.43% |      25.72% |  65.04% |  66.47% | 65.64% |     65.49% |
| shimadzu-gc    | Shimadzu GC-MS               | -         |       43.4 |   7,100 |       4.58% |       4.57% |   9.71% |  10.95% |  5.77% |      8.63% |
| waters-uv      | Waters DDA with UV spectra   | -         |       85.7 |  18,373 |      21.35% |      11.36% |  22.15% |  23.35% | 22.09% |     19.76% |
| ms1-only       | LC-MS with MS1 only          | -         |      105.1 |   2,029 |      70.68% |      31.95% |  71.28% |  72.15% | 72.02% |     71.28% |
| waters-ms1-ms2 | Waters MS1 and MS2           | -         |      153.2 |   2,725 |      70.55% |      37.25% |  70.96% |  72.13% | 71.65% |     71.09% |
| velos          | Orbitrap Velos profile MS1   | -         |      195.3 |   1,814 |      71.99% |      15.79% |  72.40% |  73.34% | 73.38% |     82.94% |
| timstof-ms2    | timsTOF MS2 spectra          | -         |      243.8 |  40,106 |      16.47% |       9.81% |  18.70% |  19.40% | 17.80% |     17.24% |
| lumos-dda      | Orbitrap Lumos DDA           | PXD005209 |      306.9 |  31,758 |      39.84% |      22.46% |  40.93% |  42.00% | 40.86% |     38.77% |
| zenotof        | ZenoTOF 7600 MS2 spectra     | -         |      374.4 |  71,082 |      23.88% |       9.85% |  25.03% |  25.93% | 24.55% |     24.54% |
| timstof-ms1    | timsTOF MS1 spectra          | -         |      391.6 |   2,389 |      74.01% |      40.63% |  74.48% |  75.06% | 75.04% |     74.48% |
| exploris-dia   | Orbitrap Exploris 480 DIA    | PXD060810 |      578.2 |  64,053 |      36.13% |      20.26% |  37.04% |  38.19% | 36.99% |     34.43% |

- Sizes are percentages of the mzML.
- `MScompress -t1` fails on qtrap-mrm: it ended with an error.
- The files with a dataset number belong to datasets of [PRIDE](https://www.ebi.ac.uk/pride/): `15HCD_1.mzML` (PXD075509), `20080_L8B1_crosslink_1.mzML` (PXD070424), `Drug_substance_3_scheduled_MRM.mzML` (PXD066465), `1fmol_HSP90_SILpepmix_PRM.mzML` (PXD006618), `JC_BIOID_Neg_01.mzML` (PXD005209), `20231123_DIA_ASD_ADHD_sample_B01_12.mzML` (PXD060810). ThermoRawFileParser 2.0.0 made those of fusion-prm, lumos-dda, and exploris-dia from raw files.

</details>

## What takes the space

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="figures/3-parts-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="figures/3-parts-light.png">
    <img src="figures/3-parts-light.png" alt="Bars split into XML text and peak data, for four mzML files and their exact and lossy archives" width="100%">
  </picture>
</p>

The XML text is 61% of 15HCD, 4% of KOR2491, and 6% of crosslink. In the exact archives it takes 1.0%, 0.1%, and 0.2% of the size of the mzML. The rest is peak data, and that decides how small an archive can get. The last file stores its peaks uncompressed, so mzarc exact can shrink those too.

## When compressing saves time

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="figures/4-network-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="figures/4-network-light.png">
    <img src="figures/4-network-light.png" alt="Lines of the total time to compress, send, and decompress a file at each connection speed, compared with sending the mzML as it is, for six tools on three files" width="100%">
  </picture>
</p>

Compressing a file, sending it, and decompressing it is faster than sending the mzML as it is on every connection slower than this:

| Tool        |      15HCD |    KOR2491 |  crosslink |
| ----------- | ---------: | ---------: | ---------: |
| mzarc exact | 1.7 Gbit/s | 684 Mbit/s | 798 Mbit/s |
| mzarc lossy | 485 Mbit/s | 184 Mbit/s | 452 Mbit/s |
| zstd -3     | 1.6 Gbit/s | 585 Mbit/s | 713 Mbit/s |
| gzip -6     | 294 Mbit/s |  48 Mbit/s |  55 Mbit/s |
| xz -6       |  29 Mbit/s |   5 Mbit/s |   5 Mbit/s |
| MScompress  |  68 Mbit/s |   9 Mbit/s |  20 Mbit/s |

The two lines of mzarc cross between 102 Mbit/s and 365 Mbit/s, depending on the file. On slower connections mzarc lossy takes less time in total, because it sends less. On faster ones mzarc exact does, because it computes less.

## What four threads change

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="figures/5-threads-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="figures/5-threads-light.png">
    <img src="figures/5-threads-light.png" alt="Speed and memory of zstd, pigz, xz, and MScompress on one thread and on four, with mzarc's one thread beside them, on three files" width="100%">
  </picture>
</p>

mzarc uses one thread. `zstd -3` compresses 2.1 to 2.7 times as fast with four threads as with one. That is 1.9 to 2.7 times as fast as mzarc exact, for 73 to 90 MiB of memory instead of 5.2 to 5.4. It decompresses on one thread in any case, but unless told otherwise it reads and writes on others, which makes it a little faster.

## What the lossy mode changes

Every value in the 19 files was compared with the original:

- **m/z** changes by at most 0.000001 Da, which is 0.002 ppm at m/z 500. The largest change found is 0.000001 Da.
- **Intensity** changes by at most 0.0244% of its value (1/4096). The largest change found is 0.0244%.
- **Nothing else changes:** metadata, chromatograms, and other arrays come back as they were. Only the array lengths, the index, and the checksum of the mzML are made to fit.

## Where other tools are better

Compared with mzarc exact, on one thread unless it says otherwise:

- **Size:** `MScompress` is smaller on 7 of the 19 files, by 2.7% to 22.4%: Orbitrap Lumos negative mode, Waters profile mode, Agilent GC-MS, Orbitrap Fusion PRM, Waters DDA with UV spectra, Orbitrap Lumos DDA, and Orbitrap Exploris 480 DIA.
- **Speed:** `zstd -3` with four threads compresses 1.9 to 2.7 times as fast on all three timed files.
- **Speed:** `zstd -3`, which by default reads and writes on threads of their own, decompresses 1.2 to 1.3 times as fast on two of the three timed files.
- **Memory:** `gzip -6` needs 1.8 to 1.9 MiB on all three timed files, mzarc exact 3.2 to 5.0 MiB.

## How it is measured

- **Checks.** An archive counts only after it was decompressed and compared with the original: byte by byte with `cmp`, or value by value with [`validation/compare.zig`](../validation/compare.zig) for MScompress and mzarc lossy. If a tool fails, the page says so and why.
- **Not checked:** the archives of `zstd -3`, `gzip -6`, and `xz -6` on the 16 files that are not timed. Only their size was taken.
- **Timing.** Each command runs once without being timed, so that the file is in memory, and then 3 to 15 times. The median counts. If the middle half of the times spreads over more than 10% of the median, all runs are repeated, at most twice, and the steadiest set counts. [zebrac](https://github.com/eneskemalergin/zebrac) measures time and peak memory.
- **Programs.** mzarc is the release build. zstd, gzip, xz, and pigz are the packages of the Linux distribution, and MScompress is built from source.

## Limits

- It is one machine, with other programs running on it. Compare the tools with each other, not with times from elsewhere.
- Speed and memory are from three files only.
- No other lossy tool is compared with mzarc lossy yet.

## Run it

```bash
bash bench/setup.sh              # the Python environment for the figures
bash tools/build_mscompress.sh   # MScompress
bash bench/run.sh                # all files, then this page
bash bench/run.sh FILE.mzML      # one file of your own, with a report below tmp/bench/runs/
bash bench/run.sh --check        # tests the benchmark itself
```

- `run.sh` needs Zig 0.16.0, zebrac 0.6.2 (Linux only), jq, and the tools it compares. It finds the files of [inputs.tsv](inputs.tsv) by their size, below `~/Github/data/mzml` or the folder that `MZARC_DATA` names.
- It times mzarc and zstd and takes the results of the other tools from earlier runs, which makes it a matter of minutes. `--peers` times those again too, which takes about an hour.
- Between two releases, `--version` names the version that the build is for, as in `--version 0.6.0`.
- [results/rows.tsv](results/rows.tsv) has every number, one row for each tool and file. [results/files.tsv](results/files.tsv) says what is in each file and how its run went. [report.py](report.py) makes this page from them, with the words of [page.md](page.md).

## Versions

- `mzarc 0.6.0`: 2026-12-23
- `MScompress 1.0.16`: 2026-12-04 and 2026-12-23
- `pigz 2.8`: 2026-12-04
- `zstd 1.6.0`: 2026-12-03 and 2026-12-23
- `gzip 1.14` and `xz 5.8.2`: 2026-12-03 and 2026-12-04
- mzarc is built from commit `b90fcc5` with Zig 0.16.0 and zmz 0.2.0, the library that reads mzML for the lossy mode.
- AMD Ryzen 9 3950X 16-Core Processor, Linux 7.3.10-300.fc45.x86_64 x86_64 GNU/Linux, frequency governor powersave, `zebrac 0.6.2`
