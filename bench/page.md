<!-- markdownlint-disable MD013 MD033 MD041 -->

# Benchmarks

How small, how fast, and with how much memory mzarc compresses mzML files, next to zstd, gzip, xz, and MScompress. The sizes are from $files files of different instruments, speed and memory from $timed of them.

What you get back after decompressing:

- **mzarc exact, zstd, gzip, and xz:** the identical file.
- **mzarc lossy:** the file with its m/z and intensity values rounded slightly, within [fixed limits](#what-the-lossy-mode-changes).
- **MScompress:** a file with the same values, which is not identical to the original.

## In short

- **Size:** mzarc exact makes smaller archives than `zstd -3`, `gzip -6`, and `xz -6` on $ahead files. Compared with the best of the three they are $gain_zlib smaller (median $gain_middle) where the mzML stores its peaks with zlib, as most do, and $gain_plain where it stores them uncompressed.
- **Speed and memory:** on one thread, mzarc exact compresses $pace_compress than `zstd -3` and decompresses $pace_decompress. It needs at most $memory MiB of memory. `xz -6` takes $xz_compress times as long to compress.
- **Lossy mode:** the archives are $lossy_size of the mzML. Compressing takes $lossy_compress times as long as with mzarc exact, and decompressing $lossy_decompress times.
- **MScompress:** the archives are smaller than those of mzarc exact on $other_ahead files, by $other_gain. Decompressing takes $other_decompress times as long, and it needs $other_memory MiB of memory.

## Size, speed, and memory

$figure_overview

- Speed is in MiB of mzML per second. Memory is the peak while compressing or decompressing, whichever is higher.
- `-3` and `-6` are the default compression levels of zstd, gzip, and xz.
- mzarc and zstd are timed in one run, for every version. The times of the other tools are from an earlier day. The machine is the same, but its speed varies from day to day, so differences below $close mean nothing there.

$every_number

## Size on $files files

$figure_files

- **Peaks stored with zlib:** an exact archive has to give back the identical file, so it keeps the zlib data. It only drops the Base64 encoding, which makes up a quarter of that data in an mzML. The rest of what it saves is XML text.
- **Peaks stored uncompressed:** here mzarc exact compresses the peaks too, so it saves much more.
- **MScompress** unpacks the zlib data and makes new zlib data when it decompresses. That can make its archive smaller, and it is why its file is not identical.
- **The lossy mode** saves nothing more on a file without peaks, or with peaks that need no rounding.

<details>
<summary>All sizes, and where the files are from</summary>

$sizes

- Sizes are percentages of the mzML.
$failures
- The files with a dataset number belong to datasets of [PRIDE](https://www.ebi.ac.uk/pride/): $public. ThermoRawFileParser 2.0.0 made those of fusion-prm, lumos-dda, and exploris-dia from raw files.

</details>

## What takes the space

$figure_parts

The XML text is $text_before. In the exact archives it takes $text_after of the size of the mzML. The rest is peak data, and that decides how small an archive can get. The last file stores its peaks uncompressed, so mzarc exact can shrink those too.

## When compressing saves time

$figure_network

Compressing a file, sending it, and decompressing it is faster than sending the mzML as it is on every connection slower than this:

$break_even

The two lines of mzarc cross between $lossy_from and $lossy_until, depending on the file. On slower connections mzarc lossy takes less time in total, because it sends less. On faster ones mzarc exact does, because it computes less.

## What four threads change

$figure_threads

mzarc uses one thread. `zstd -3` compresses $four_itself times as fast with four threads as with one. That is $four_faster times as fast as mzarc exact, for $four_memory MiB of memory instead of $one_memory. It decompresses on one thread in any case, but unless told otherwise it reads and writes on others, which makes it a little faster.

## What the lossy mode changes

Every value in the $files files was compared with the original:

- **m/z** changes by at most 0.000001 Da, which is 0.002 ppm at m/z 500. The largest change found is $mz_change Da.
- **Intensity** changes by at most 0.0244% of its value (1/4096). The largest change found is $intensity_change.
- **Nothing else changes:** metadata, chromatograms, and other arrays come back as they were. Only the array lengths, the index, and the checksum of the mzML are made to fit.

## Where other tools are better

Compared with mzarc exact, on one thread unless it says otherwise:

$not_best

## How it is measured

- **Checks.** An archive counts only after it was decompressed and compared with the original: byte by byte with `cmp`, or value by value with [`validation/compare.zig`](../validation/compare.zig) for MScompress and mzarc lossy. If a tool fails, the page says so and why.
$unchecked
- **Timing.** Each command runs once without being timed, so that the file is in memory, and then $runs times. The median counts. If the middle half of the times spreads over more than 10% of the median, all runs are repeated, at most twice, and the steadiest set counts. [zebrac](https://github.com/eneskemalergin/zebrac) measures time and peak memory.
- **Programs.** mzarc is the release build. zstd, gzip, xz, and pigz are the packages of the Linux distribution, and MScompress is built from source.

## Limits

- It is one machine, with other programs running on it. Compare the tools with each other, not with times from elsewhere.
- Speed and memory are from $timed files only.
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

$versions
- mzarc is built from commit `$commit` with Zig $zig and zmz $zmz, the library that reads mzML for the lossy mode.
- $cpu, $host, frequency governor $governor, `$zebrac`
