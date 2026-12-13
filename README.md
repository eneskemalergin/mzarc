<!-- markdownlint-disable MD033 MD041 -->

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/logo-readme-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="assets/logo-readme-light.svg">
    <img src="assets/logo-readme-light.svg" alt="mzArc" width="180">
  </picture>
</p>

<p align="center">
  A file compressor for mass spectrometry data.<br />
  On the reference file: 75.55 MiB of mzML to a 22.66 MiB archive that restores it byte for byte, smaller than xz -6.
</p>

<p align="center">
  <a href="#quick-start"><img src="https://img.shields.io/badge/zig-0.16.0-F7A41D?style=flat-square&amp;logo=zig&amp;logoColor=white" alt="Zig 0.16.0" /></a>
  <a href="#how-it-works"><img src="https://img.shields.io/badge/status-research%20prototype-C17D10?style=flat-square" alt="Research prototype" /></a>
  <a href="CHANGELOG.md#050---2026-12-05"><img src="https://img.shields.io/badge/version-0.5.0-8B5CF6?style=flat-square" alt="Version 0.5.0" /></a>
  <a href="https://github.com/eneskemalergin/mzarc/actions/workflows/ci.yml"><img src="https://img.shields.io/github/actions/workflow/status/eneskemalergin/mzarc/ci.yml?event=pull_request&amp;style=flat-square&amp;logo=github&amp;label=CI" alt="CI" /></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-4B9D6E?style=flat-square" alt="MIT License" /></a>
</p>

<p align="center">
  <a href="CHANGELOG.md"><img src="https://img.shields.io/badge/changelog-CHANGELOG-E05D44?style=flat-square" alt="Changelog" /></a>
  <a href="https://github.com/eneskemalergin/mzarc/blob/main/bench/README.md"><img src="https://img.shields.io/badge/benchmarks-3%20inputs-0066CC?style=flat-square" alt="Benchmarks" /></a>
  <a href="https://github.com/eneskemalergin/mzarc/issues"><img src="https://img.shields.io/badge/issues-GitHub-8B5CF6?style=flat-square" alt="GitHub issues" /></a>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/footer-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="assets/footer-light.svg">
    <img src="assets/footer-light.svg" alt="" width="480">
  </picture>
</p>

## What mzarc does

`mzarc` does for mzML files what gzip and zstd do for any file: it makes them smaller and gives them back byte for byte. It knows what an mzML holds, so its archives are smaller than those of `xz -6` on the [benchmark](#benchmark). Archiving a file and restoring it take about as long as with `zstd -3`, and about 5 MiB of memory.

```text
mzML -> mzarc encode -> .mzarc -> mzarc decode -> the same mzML
```

- **Exact mode**, the default, restores the file byte for byte, whatever it holds.
- **Lossy mode** (`--lossy`) makes smaller archives by rounding the peaks of the spectra within [stated limits](#how-it-works). Everything else stays as it was: metadata, identifiers, other arrays, chromatograms, and XML text. The restored file does not say that it was rounded; only the archive does, so keep or label lossy files yourself.

mzarc runs on one thread. It reads mzML through [zmz](https://github.com/eneskemalergin/zmz), a Zig library for mass spectrometry formats. The archive format is under development, so no mode is use-ready yet.

## Quick start

mzarc uses Zig 0.16.0 from `PATH`. The first build fetches zmz 0.2.0 and zipir 0.5.0 by URL and hash. Building, testing, and running mzarc do not require Python.

```bash
zig build --release=fast
```

Archive an mzML file, check the archive, and restore the file. `inspect` reads the whole archive without writing the document and reports its restored size:

```bash
./zig-out/bin/mzarc encode input.mzML -o input.mzarc
./zig-out/bin/mzarc inspect input.mzarc
./zig-out/bin/mzarc decode input.mzarc -o restored.mzML
```

`--lossy` makes the smaller archive with rounded peaks. The other two commands read both kinds:

```bash
./zig-out/bin/mzarc encode input.mzML -o input.lossy.mzarc --lossy
```

[mzDiff](https://github.com/eneskemalergin/mzDiff) shows what differs between two mzML files.

The release build is a stripped program of 0.7 MB for the baseline CPU of the host's architecture. On x86-64 it uses AVX2 where the CPU has it, with the same results. Run `zig build` for a Debug build with symbols.

## Benchmark

[bench/README.md](bench/README.md) compares both modes with gzip, zstd, xz, and MScompress on three inputs of different shapes, on one thread and on four. On one thread:

| Input     | Tool        |   Size | Write (MiB/s) | Read (MiB/s) | Memory (MiB) |
| --------- | ----------- | -----: | ------------: | -----------: | -----------: |
| 15HCD     | mzarc exact | 30.00% |           432 |        1,161 |          5.2 |
| 15HCD     | mzarc lossy | 16.48% |           124 |          186 |         12.8 |
| 15HCD     | zstd -3     | 31.27% |           332 |          939 |          5.3 |
| KOR2491   | mzarc exact | 70.99% |           482 |          838 |          3.5 |
| KOR2491   | mzarc lossy | 34.82% |            57 |           76 |          4.5 |
| KOR2491   | zstd -3     | 72.49% |           398 |          651 |          5.1 |
| crosslink | mzarc exact | 70.61% |           573 |          815 |          4.5 |
| crosslink | mzarc lossy | 16.93% |           107 |          142 |          5.8 |
| crosslink | zstd -3     | 71.05% |           473 |          638 |          5.1 |

- The size is that of the archive as a share of the mzML. The speed is mzML read or restored per second. The memory is the peak of writing or reading, whichever is higher.
- The exact archive is smaller than those of `gzip -6`, `zstd -3`, and `xz -6` on all three, at about the speed of `zstd -3`. `xz -6` takes 80 to 230 times as long to write.
- The lossy archive takes more time, because it has to undo the zlib of every array and to do it again.
- MScompress restores the same values, not the same bytes. Its archives are 28.63%, 66.94%, and 73.58% of the mzML, and it reads them at 4 to 13 MiB/s.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="bench/summary/01-size-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="bench/summary/01-size-light.png">
    <img src="bench/summary/01-size-light.png" alt="Archive size as a share of the mzML, per input and tool" width="100%">
  </picture>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="bench/summary/02-speed-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="bench/summary/02-speed-light.png">
    <img src="bench/summary/02-speed-light.png" alt="Encode and decode speed per input and tool" width="100%">
  </picture>
</p>

All tools ran on the same machine, but not on the same day: mzarc is measured for every version, the others only when they change. Speeds within 20% of each other count as equal.

## How it works

An **exact archive** holds the file as a stream of blocks of 512 KiB. A block separates the text of the document, the numbers in it, and its arrays, and codes each with what suits it: a dictionary of repeated text, columns of numbers, byte planes, rANS, and deflate. Memory depends on neither the size of the file nor that of its arrays.

A **lossy archive** holds the same document with rounded peaks, in the same blocks:

- An intensity keeps its first 12 binary digits, so it changes by at most 0.025%, and a count below 4,096 not at all.
- A 64-bit m/z goes to the nearest 0.000002 Da, so it changes by at most 0.000001 Da. It stays exact where all values of its array are 32-bit values stored as 64-bit ones, as many instruments write them. 32-bit m/z arrays always stay exact.
- Arrays that the file holds in zlib are stored without it, whatever they are, because zlib hides their values from the compressor. `decode` compresses them again, and writes the lengths, the index, and the checksum that fit.

A command that fails leaves the output file that was there. A symbolic link at the output path is replaced by the new file; the file it points to is left alone. A CRC-32 covers what an archive stores, and an archive that is damaged or cut off is refused.

The format is 1.0, and not use-ready yet: archives may have to be made again after an update. Of the archives that earlier versions wrote, the exact ones of 0.5.0 can be read. The others are refused with `ArchiveFromEarlierVersion`; restore them with the version that wrote them.

The CI workflow runs the Debug and ReleaseFast gates on Ubuntu (x86-64) and macOS (Apple Silicon). Windows and Linux on Arm are not supported claims.

## Development

Run the focused and combined local gates with Zig 0.16.0:

```bash
zig build test --summary all
zig build ci --release=fast --summary all
```

The combined gate runs the tests, and then checks the installed program: round trips, what it prints and refuses, and that every command works on a file larger than the memory it is given. It does not require Python or local mzML data.

The local comparison needs the peers in the [tool notes](tools/README.md), the plotting environment from `bench/setup.sh`, and a local copy of each mzML input; [bench/README.md](bench/README.md#run-it) gives the commands:

```bash
bash bench/run.sh --samples 5 ~/Github/data/mzml/PXD075509/15HCD_1.mzML
```

Repository responsibilities stay narrow:

```text
src/         The compressor and the command
tests/       Tests and their files
tools/       Smoke test and peer-build commands
validation/  Comparison of two mzML files, which the benchmark checks archives with
bench/       Benchmark harness, per-input reports and rows, and summary figures
```

Real-data inputs live outside the repository; the benchmark reads them from `~/Github/data/mzml` unless `MZARC_DATA` names another root.

The Zig source package contains the binary build, its tests, the license, and release notes. Benchmarks, peer binaries, and local development files remain repository-only.

## Roadmap

Current directions include:

- Compress other open formats, MGF and imzML, as well as mzML.
- A codec for single spectra, in the place of MS-Numpress, for other programs to use as a library.
- Finish supported-host memory and release checks before declaring `.mzarc` use-ready.
- Broaden correctness, performance, and memory checks across acquisition shapes, file sizes, and supported hosts.

Concurrency remains outside the current product scope.

## References

### Formats and compression

- Martens, L. et al. [mzML -- a community standard for mass spectrometry data](https://doi.org/10.1074/mcp.R110.000133). _Molecular & Cellular Proteomics_.
- Bhamber, R. S. et al. (2020). [mzMLb: a future-proof raw mass spectrometry data format based on standards-compliant mzML and optimized for speed and storage requirements](https://doi.org/10.1021/acs.jproteome.0c00192). _Journal of Proteome Research_.
- Duda, J. (2013). [Asymmetric numeral systems: entropy coding combining speed of Huffman coding with compression rate of arithmetic coding](https://arxiv.org/abs/1311.2540). _arXiv:1311.2540_.
- Giesen, F. (2014). [Interleaved entropy coders](https://arxiv.org/abs/1402.3392). _arXiv:1402.3392_.
- Giesen, F. (2014). [rANS notes](https://fgiesen.wordpress.com/2014/02/02/rans-notes/) and the [ryg_rans reference implementation](https://github.com/rygorous/ryg_rans).
- [ms-numpress](https://github.com/ms-numpress/ms-numpress) and [MScompress](https://github.com/chrisagrams/mscompress), mass-spectrometry compression peers.

### Data and tooling

- [PXD075509](https://www.ebi.ac.uk/pride/archive/projects/PXD075509), the current reference dataset.
- [Zig](https://ziglang.org), the language used for the codec, CLI, and tests.
- [zmz](https://github.com/eneskemalergin/zmz), the Zig library that reads mzML for the lossy mode.
- [zebrac](https://github.com/eneskemalergin/zebrac), the Linux measurement tool used by the reference report.

## License and acknowledgements

**mzarc is licensed under the MIT License.** See [LICENSE](LICENSE) for the full terms. [`NOTICE`](NOTICE) carries the notices of the software compiled into the executable: zmz (Apache-2.0), zipir (MIT), and Arm's exp and log tables (MIT). Include `LICENSE` and `NOTICE` with source and binary distributions. The logo and separator in `assets/` adapt the Zig logo and are licensed CC BY-SA 4.0; `NOTICE` has the details.

**mzarc stands on the shoulders of giants.** I am building the codec in Zig, but rewriting an idea does not erase where it came from. The list below records the design references and the logic mzarc uses from each. The full bibliography, external dependencies, and benchmark peers remain in [References](#references).

- **[rANS and `ryg_rans`](https://github.com/rygorous/ryg_rans)**
  - **Relationship:** Design reference, not vendored code.
  - **Credit:** Jarek Duda for asymmetric numeral systems and Fabian Giesen for the byte-aligned reference implementation, interleaved rANS, and notes.
  - **Terms:** [`ryg_rans` is released into the public domain](https://github.com/rygorous/ryg_rans/blob/master/LICENSE).
  - **Logic used:** The reverse-order encoder, the state update, and interleaved states that share one stream of 16-bit words.
  - **How it is used:** `src/rans.zig` and `src/rans_avx2.zig` implement 32-bit rANS with 12-bit frequencies, mzarc's own frequency tables and layout, and checks for damaged input: an order-0 coder with 32 states and an order-1 coder with 48 states, whose loops for AVX2 and for one state at a time write the same bytes.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/footer-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="assets/footer-light.svg">
    <img src="assets/footer-light.svg" alt="" width="480">
  </picture>
</p>

<p align="center"><sub><em>Ions drift to ground</em><br><em>Folded into bit-packed frames -</em><br><em>The machine breathes light.</em></sub></p>
