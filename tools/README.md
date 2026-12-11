# Local tools

`smoke_test.sh` runs the CLI checks in `zig build ci` against the stripped binary. It needs no Python and no local mzML data.

`build_mscompress.sh` builds MScompress 1.0.16, the peer for mass spectrometry files that [`bench/`](../bench/README.md) compares against. The mass-spectrometry MScompress CLI must come from `tools/bin/mscompress-msz`; the command named `mscompress` on some Linux systems is an unrelated Microsoft compression utility.

```bash
bash tools/build_mscompress.sh
```

The script checks out the pinned upstream commit under ignored `tmp/tools/`, runs the upstream CMake tests, and installs a stripped local binary under ignored `tools/bin/`. Its build and runtime do not use Python. Git, CMake, a C compiler, and network access for the first checkout are required.

MScompress 1.0.16 does not include a project-level license file in its tagged source, and GitHub does not identify a repository license. Keep the binary local. Do not commit or redistribute it from this repository unless the upstream licensing terms are clarified.
