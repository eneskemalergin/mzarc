<!-- markdownlint-disable MD033 MD041 -->

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/logo-readme-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="assets/logo-readme-light.svg">
    <img src="assets/logo-readme-light.svg" alt="mzArc" width="180">
  </picture>
</p>

<p align="center">
  Domain-specific compression for mzML-derived mass spectrometry spectra.<br />
  On the reference file: 75.55 MiB of mzML to a 22.67 MiB archive that restores it byte for byte, smaller than xz -6.
</p>

<p align="center">
  <a href="#quick-start"><img src="https://img.shields.io/badge/zig-0.16.0-F7A41D?style=flat-square&amp;logo=zig&amp;logoColor=white" alt="Zig 0.16.0" /></a>
  <a href="#format-and-validation"><img src="https://img.shields.io/badge/status-research%20prototype-C17D10?style=flat-square" alt="Research prototype" /></a>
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

`mzarc` is a research codec for mass spectrometry data. It keeps the CLI natively single-threaded and reads mzML through [zmz](https://github.com/eneskemalergin/zmz), a Zig mzML library. It has two archive paths:

```text
mzML -> mzarc encode -> .mzarc -> mzarc decode -> mzML
mzML -> mzarc dump -> Dump V1 -> mzarc encode -> .mzarc -> mzarc decode -> Dump V1
```

- **mzML documents.** Exact mode restores the source file byte for byte. Lossy mode quantizes spectrum m/z (f64) and intensity arrays and changes nothing else; m/z arrays whose values are f32 stored as f64, as many instruments write them, come back exact: metadata, identifiers, other arrays, chromatograms, and XML text stay as they were, and decode rebuilds `encodedLength`, the index offsets, and `fileChecksum` for the new byte positions. The decoded document carries no marker of the lossy step; only the archive records it, so keep or label lossy outputs yourself. On the 75.55 MiB reference file, exact mode writes 30.00% of the source and lossy mode 20.56% ([bench/README.md](bench/README.md)).
- **Dump V1 spectra.** Blocks of up to 1,024 spectra hold the fields Dump V1 retains, and each block decodes alone. m/z values become differences, places in a dictionary of the values that repeat, or, for profile spectra, positions on the instrument's calibration curve; the bytes then go through rANS or deflate. Lossless mode returns every field exactly. Lossy mode quantizes intensities, and m/z values that need f64, within stated limits.

The `.mzarc` 1.0 format remains under development, so no mode is use-ready yet.

## Quick start

mzarc uses Zig 0.16.0 from `PATH`. The first build fetches zmz 0.2.0 and its zipir 0.5.0 dependency by URL and hash; wthecksum `crc32` is vendored in `vendor/crc32`. Building, testing, and running mzarc do not require Python.

```bash
zig build --release=fast
```

Archive an mzML document exactly or lossily, check the archive, then restore it. `inspect` reads the whole archive without writing the document and reports its restored size:

```bash
./zig-out/bin/mzarc encode input.mzML -o input.mzarc
./zig-out/bin/mzarc encode input.mzML -o input.lossy.mzarc --lossy
./zig-out/bin/mzarc inspect input.mzarc
./zig-out/bin/mzarc decode input.mzarc -o restored.mzML
```

Check a lossy mzML round trip peak by peak: each value must be unchanged or carry the documented lossy transform within its bound.

```bash
./zig-out/bin/mzarc decode input.lossy.mzarc -o restored.lossy.mzML
./zig-out/bin/mzarc dump input.mzML -o input.bin
./zig-out/bin/mzarc dump restored.lossy.mzML -o restored.lossy.bin
./zig-out/bin/mzarc validate input.bin restored.lossy.bin --mode=mzml-lossy
```

Convert an mzML file to Dump V1, encode its retained spectra, and inspect the archive:

```bash
./zig-out/bin/mzarc dump input.mzML -o input.bin
./zig-out/bin/mzarc encode input.bin -o input.mzarc
./zig-out/bin/mzarc inspect input.mzarc
```

`dump` refuses an mzML array whose values do not match its declared length, and names the spectrum and the array. Lossy `encode` does the same, but only for the arrays it quantizes. A Dump V1 archive holds spectra of MS levels 1 and 2 with m/z that never decreases. `dump` sorts by m/z but writes every MS level, so `encode` refuses a dump that has MS3 spectra (`UnsupportedMsLevel`). Archives of the mzML document take any level.

Decode and validate a lossless round trip:

```bash
./zig-out/bin/mzarc decode input.mzarc -o restored.bin
./zig-out/bin/mzarc validate input.bin restored.bin --mode=lossless
```

`validate` compares two Dump V1 files value by value. It does not check that `encode` would take them.

The release build installs a stripped ReleaseFast binary for the host architecture's baseline CPU. It retains frame pointers and unwind metadata. On x86-64 it also carries a copy of the codecs for exact mzML archives and Dump V1 archives built for x86-64-v3, and uses it on CPUs that support that level; both copies write the same bytes. `-Dx86-64-v3=false` leaves the copy out, for a binary of 1.2 MB instead of 2.1 MB. Run `zig build` for a native-host Debug binary with symbols.

## Benchmark

[bench/README.md](bench/README.md) compares mzarc with gzip, zstd, xz, and MScompress on three inputs of different shapes, every method reading the mzML file; each input has its own report with the parallel runs, timing spread, and validation commands. Single-threaded results for the byte-exact document archives:

| Input     | mzarc exact | Smallest peer | mzarc decode (MiB/s) | zstd -3 decode (MiB/s) | mzarc decode RSS (MiB) |
| --------- | ----------: | ------------: | -------------------: | ---------------------: | ---------------------: |
| 15HCD     |      30.00% |        30.96% |                  891 |                    939 |                   4.55 |
| KOR2491   |      70.99% |        71.99% |                  671 |                    651 |                   3.45 |
| crosslink |      70.61% |        71.05% |                  832 |                    638 |                   4.25 |

- Sizes are a share of the mzML; the smallest peer is the smallest of gzip -6, zstd -3, and xz -6 on one thread.
- The exact archive is the smallest on all three. It decodes faster than `zstd -3` on KOR2491 and crosslink and 5% slower on 15HCD, and encodes at 303 to 434 MiB/s, 57 to 176 times faster than `xz -6`.
- The lossy document archive is 20.56%, 44.44%, and 15.78% of the mzML on the same inputs.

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

Every tool ran in the same batch on one shared host, so the comparison is fair within an input; absolute speeds move with the host's load, which each report records.

## Format and validation

Format 1.0 defines Dump V1, its numeric transforms, every stored field, and the reader rejection rules. The codec is single-threaded, preserves global scan order, and leaves an existing destination unchanged when encode or decode fails. A symbolic link at the output path is replaced by the new file; the file it points to is left alone. It accepts at most 500,000 spectra and 500,000 blocks. Each block is limited to 1,024 spectra and 524,288 peaks, with derived payload limits checked before proportional allocation or read. These limits keep the measured 64-bit process below the 64 MiB release ceiling; final supported-host confirmation is still pending.

Lossless mode returns every accepted Dump V1 field with the same bits, including each supported f64 m/z value. Lossy mode decides for each block: m/z values stay exact when all of them are f32 values stored as f64, and intensities when all of them are whole numbers below 2^31. Other m/z values are quantized with a nominal half-step of 0.000001 Da at the default scale, plus normal f64 operation rounding. The validator accepts a value that did not change; for any other it recomputes the transform and requires the decoded f64 bits to match. Intensity error is checked in `log1p` space; its format-wide limit depends on `--intensity-quant` and is about 0.5430% on `1 + intensity` at the default 16,384 levels. A custom validation level must match the value used for encoding.

Format 1.0 is not use-ready yet. Development archives may need regeneration, and compatibility with earlier development layouts is not promised. A Dump V1 archive written by version 0.5.0 or earlier is refused with `ArchiveFromEarlierVersion`; encode the dump again. Archives of mzML documents still decode.

Each block of a Dump V1 archive carries a CRC-32/ISO-HDLC checksum over its header and payload, so a damaged block is refused instead of decoding to other values. The checksum comes from wthecksum `crc32`, a Zig library by the same author, vendored in `vendor/crc32` until its own repository is published. It selects PCLMUL or VEX PCLMUL on x86-64 and the CRC32 or PMULL instructions on AArch64 at run time, and keeps a portable table path. The CI workflow runs the Debug and ReleaseFast gates on Ubuntu (x86-64) and macOS (Apple Silicon). Windows and Linux on Arm are not supported claims.

## Development

Run the focused and combined local gates with Zig 0.16.0:

```bash
zig build test --summary all
zig build ci --release=fast --summary all
```

The combined release gate runs ReleaseFast tests, verifies the frozen fixture, checks `mzarc dump` against a small mzML fixture, exercises adversarial, lossless, and lossy CLI round trips and exact and lossy mzML archives, and checks that damaged archives and inputs are rejected, all against the stripped binary. It does not require Python or local mzML data.

The local comparison needs the peers in the [tool notes](tools/README.md), the plotting environment from `bench/setup.sh`, and a local copy of each mzML input; [bench/README.md](bench/README.md#run-it) gives the commands:

```bash
bash bench/run.sh --samples 5 ~/Github/data/mzml/PXD075509/15HCD_1.mzML
```

Repository responsibilities stay narrow:

```text
src/         Zig codec and CLI
test/        Unit, property, malformed-input, fixture, and CLI data
vendor/      wthecksum crc32, vendored unchanged
tools/       Smoke test and peer-build commands
bench/       Benchmark harness, per-input reports and rows, and summary figures
```

Real-data inputs live outside the repository; the benchmark reads them from `~/Github/data/mzml` unless `MZARC_DATA` names another root.

The Zig source package contains the binary build, its tests, the license, and release notes. Benchmarks, peer binaries, and local development files remain repository-only.

## Roadmap

Current directions include:

- Finish supported-host memory and release checks before declaring `.mzarc` use-ready.
- Broaden correctness, performance, and memory checks across acquisition shapes, file sizes, and supported hosts.
- Keep improving archive size, throughput, and RSS where measurements show a material cost.
- Explore DIA-specific coding when representative data justifies it.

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
- [zmz](https://github.com/eneskemalergin/zmz), the Zig mzML library behind `mzarc dump`.
- [zebrac](https://github.com/eneskemalergin/zebrac), the Linux measurement tool used by the reference report.

## License and acknowledgements

**mzarc is licensed under the MIT License.** See [LICENSE](LICENSE) for the full terms. [`NOTICE`](NOTICE) carries the notices of the software compiled into the executable: zmz (Apache-2.0), zipir (MIT), and Arm's exp and log tables (MIT). Include `LICENSE` and `NOTICE` with source and binary distributions. The logo and separator in `assets/` adapt the Zig logo and are licensed CC BY-SA 4.0; `NOTICE` has the details.

**mzarc stands on the shoulders of giants.** I am building the codec in Zig, but rewriting an idea does not erase where it came from. The list below records the design references and the logic mzarc uses from each. The full bibliography, external dependencies, and benchmark peers remain in [References](#references).

- **[rANS and `ryg_rans`](https://github.com/rygorous/ryg_rans)**
  - **Relationship:** Design reference, not vendored code.
  - **Credit:** Jarek Duda for asymmetric numeral systems and Fabian Giesen for the byte-aligned reference implementation, interleaved rANS, and notes.
  - **Terms:** [`ryg_rans` is released into the public domain](https://github.com/rygorous/ryg_rans/blob/master/LICENSE).
  - **Logic used:** The reverse-order encoder, the state update, and interleaved states that share one stream of 16-bit words.
  - **How it is used:** `src/rans_scalar.zig` and `src/rans_simd.zig` implement 32-bit rANS with 12-bit frequencies, mzarc's own frequency tables and wire layout, and checks for damaged input: an order-0 coder with 32 states for both kinds of archive and an order-1 coder with 48 states for exact mzML archives, in AVX2 loops and in scalar loops that write the same bytes.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/footer-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="assets/footer-light.svg">
    <img src="assets/footer-light.svg" alt="" width="480">
  </picture>
</p>

<p align="center"><sub><em>Ions drift to ground</em><br><em>Folded into bit-packed frames -</em><br><em>The machine breathes light.</em></sub></p>
