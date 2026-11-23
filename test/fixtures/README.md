# test/fixtures/

Frozen validation fixtures used by `zig build ci` and `zig build check-fixture`.

## frozen.bin

A deterministically sliced 1,000-spectrum subset of the PXD075509 `15HCD_1.bin` Dump V1 (in the benchmark data root at `PXD075509/15HCD_1.bin`). The generator is not part of this repository; the frozen bytes and narrow integrity check are the contract.

### Composition constraints

| Constraint                       | Required      | Actual |
| -------------------------------- | ------------- | ------ |
| Total spectra                    | exactly 1,000 | 1,000  |
| MS1 spectra                      | >= 100        | 110    |
| MS2 spectra                      | >= 800        | 890    |
| Isolation windows (MS2)          | >= 3          | 430    |
| Sparse spectra (< 5 peaks)       | >= 10         | 10     |
| Dense spectra (> 1,000 peaks)    | >= 5          | 46     |
| Empty spectra (0 peaks)          | >= 1          | 1      |

Sparse and empty spectra are fabricated deterministically (`random.seed(42)`) because the source dump (min 16 peaks/spectrum) contains no such spectra naturally.

### dump-inspect summary (`mzarc dump-inspect`)

```text
file: test/fixtures/frozen.bin
spectra: 1000
total peaks: 202806
ms1 count: 110
ms2 count: 890
zero intensity peaks: 0
min peaks per spectrum: 0
median peaks per spectrum: 66.5
max peaks per spectrum: 2339
```

### SHA-256

```sha
9d5a10167356db7afaa4e6c43832a7ea75a53e84dc74e679a881d5d8cf7cb2c6
```

`zig build check-fixture` re-hashes `frozen.bin` at build time (`sha256sum`, or `shasum -a 256` on macOS) and fails if the digest does not match.

## small.mzML and small.bin

`small.mzML` is a hand-written 7,758-byte mzML document for `mzarc dump`. It has four spectra and one chromatogram, and covers:

- retention time in minutes and in seconds, and a spectrum without one;
- f64 and f32 arrays, zlib and uncompressed;
- array terms given directly and through referenceable parameter groups;
- an MS2 precursor, and an MS2 spectrum without one;
- unsorted m/z with a tie, which must sort stably;
- an ID without `scan=` (falls back to the index) and an ID whose first `scan=` has no digits;
- an empty spectrum and a chromatogram, which the dump skips.

`small.bin` is the expected 220-byte Dump V1. The Pyteomics 5.0.1 reference converter wrote it, independently of `mzarc dump`, so it checks the native converter against an outside oracle. `tools/smoke_test.sh` compares `mzarc dump` output with it byte for byte, and checks that a dump of the fixture cut at byte 4,000 fails without replacing an existing destination.

## edge.mzML and edge.bin

`edge.mzML` is `small.mzML` with two changes: the first spectrum's retention time names its minute unit only by accession (`UO:0000031`, no `unitName`), and its intensity array holds 64-bit integers, the first above 2^53 (2^54 + 2^30 + 1). `edge.bin` is the 220-byte Dump V1 the Pyteomics 5.0.1 reference converter writes from it: a retention time of 90 seconds and an intensity rounded once to f32. `tools/smoke_test.sh` compares `mzarc dump` output with it byte for byte.

The smoke test also derives two inputs from `small.mzML`: a malformed `charge state` beside the precursor m/z, which must still dump to exactly `small.bin`, and a retention time of `1e39` seconds, beyond the f32 range, which `mzarc dump` must refuse without replacing an existing destination.

## Adversarial corpus (test/adversarial/)

The files were generated deterministically with seed 42. The generator is not part of this repository; the frozen bytes are the contract. All files use the same flat `RawSpectrum` dump format and feed directly into `mzarc encode`. `mzarc validate-adversarial test/adversarial/` round-trips every file in-memory.

| File                       | Spectra | Peaks/spectrum |
| -------------------------- | ------: | -------------: |
| `empty.bin`                |     100 |              0 |
| `single_peak.bin`          |     100 |              1 |
| `constant_mz.bin`          |     100 |             10 |
| `full_range.bin`           |     100 |              2 |
| `zero_intensity.bin`       |     100 |             10 |
| `near_min_intensity.bin`   |     100 |             10 |
| `near_max_intensity.bin`   |     100 |             10 |
| `mz_zero.bin`              |     100 |              5 |
| `dense.bin`                |     100 |          5,000 |
| `identical_block.bin`      |     128 |             50 |
| `random_block.bin`         |     128 |          20-80 |
| `split_exp_narrow.bin`     |     100 |             20 |
| `split_exp_degenerate.bin` |     100 |              5 |

What each file exercises:

- `empty.bin`: empty spectra; exercises zero-peak path.
- `single_peak.bin`: one-peak spectra; minimal delta array.
- `constant_mz.bin`: all peaks at same m/z; FOR range = 0.
- `full_range.bin`: peaks at m/z 50 and 6000; maximum FOR range.
- `zero_intensity.bin`: zero-intensity peaks mixed with normal ones.
- `near_min_intensity.bin`: intensity approx 1e-38 (near f32 minimum positive normal).
- `near_max_intensity.bin`: intensity approx 1e+37 (near f32 maximum; avoids inf).
- `mz_zero.bin`: one peak at m/z 0.0.
- `dense.bin`: large spectra; multi-block encoding at scale.
- `identical_block.bin`: one full block of identical spectra; zero residuals.
- `random_block.bin`: fully random m/z+intensity; worst-case residuals.
- `split_exp_narrow.bin`: intensities in one decade (2^16..2^17); exponent FOR bit-width = 1.
- `split_exp_degenerate.bin`: all intensities identical; exponent FOR bit-width = 0, exercises zero-length payload path.

Total corpus: 13 files, ~5.99 MiB. All files pass `validate-adversarial` lossless round-trip.
