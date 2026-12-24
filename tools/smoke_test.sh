#!/usr/bin/env bash
# Checks the installed command: round trips, what it prints and refuses, and its memory.
#
#   tools/smoke_test.sh [MZARC]      (default: zig-out/bin/mzarc)

set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
mzarc=$(realpath "${1:-zig-out/bin/mzarc}")
small=$PWD/tests/data/small.mzML
version=$(awk -F'"' '/^ *\.version = / { print $2; exit }' build.zig.zon)
scratch=$(mktemp -d "${TMPDIR:-/var/tmp}/mzarc-smoke.XXXXXX")
trap 'rm -f -- "${scratch:?}"/*; rmdir -- "$scratch"' EXIT
cd "$scratch"

fail() {
    echo "FAIL $1" >&2
    [[ ! -s err ]] || cat err >&2
    exit 1
}

# LABEL STATUS TEXT COMMAND... : the command ends with the status and prints the text, on standard
# output when it succeeds and on standard error when it fails.
expect() {
    local label=$1 status=$2 text=$3 got=0
    shift 3
    "$@" >out 2>err || got=$?
    ((got == status)) || fail "$label: exit status $got"
    if ((status == 0)); then grep -qF -- "$text" out; else grep -qF -- "$text" err && [[ ! -s out ]]; fi || fail "$label: does not print: $text"
    echo "PASS $label"
}

same() {
    cmp -s "$2" "$3" || fail "$1"
    echo "PASS $1"
}

expect 'help' 0 'mzarc encode <input.mzML>' "$mzarc" --help
expect 'help on a command' 0 'mzarc encode <input.mzML>' "$mzarc" encode --help
expect 'version' 0 "mzarc $version" "$mzarc" --version
expect 'no command' 1 'Usage:' "$mzarc"
expect 'unknown command' 1 'error: unknown command dump' "$mzarc" dump "$small"

expect 'exact encode' 0 'mode: exact' "$mzarc" encode "$small" -o small.mzarc
expect 'exact inspect' 0 "document bytes: $(wc -c <"$small" | tr -d ' ')" "$mzarc" inspect small.mzarc
expect 'exact decode' 0 'mode: exact' "$mzarc" decode small.mzarc -o small.mzML
same 'an exact archive gives the file back' "$small" small.mzML
cat "$small" | expect 'a pipe as input' 0 "document bytes: $(wc -c <"$small" | tr -d ' ')" "$mzarc" encode /dev/stdin -o piped.mzarc
same 'a pipe gives the same archive' small.mzarc piped.mzarc
expect 'lossy encode' 0 'arrays stored as values: 6' "$mzarc" encode --lossy --output lossy.mzarc "$small"
expect 'lossy decode' 0 'mode: lossy' "$mzarc" decode lossy.mzarc -o lossy.mzML
cp small.mzarc 'a"b.mzarc'
expect 'inspect as JSON' 0 '{"file":"a\"b.mzarc","mode":"exact",' "$mzarc" inspect 'a"b.mzarc' --json

expect 'missing output' 1 'encode needs an output' "$mzarc" encode "$small"
expect 'missing input' 1 'encode needs an input' "$mzarc" encode -o refused
expect 'missing path' 1 '-o needs a path' "$mzarc" encode "$small" -o
expect 'repeated output' 1 '-o is given more than once' "$mzarc" encode "$small" -o refused -o refused
expect 'unknown option' 1 'unexpected argument --lossyy' "$mzarc" encode "$small" -o refused --lossyy
expect 'option of another command' 1 'unexpected argument --json' "$mzarc" encode "$small" -o refused --json
expect 'second input' 1 "unexpected argument $small" "$mzarc" encode "$small" "$small" -o refused
expect 'missing file' 1 'error: missing.mzML: no such file (FileNotFound)' "$mzarc" encode missing.mzML -o refused
expect 'missing folder' 1 'error: missing/a: its folder does not exist (FileNotFound)' "$mzarc" decode small.mzarc -o missing/a
expect 'malformed mzML' 1 'xml_rule=' "$mzarc" encode small.mzarc -o refused --lossy
head -c 1000 small.mzarc >cut.mzarc
expect 'damaged archive' 1 'error: cut.mzarc: the archive is damaged or cut off (DamagedArchive)' "$mzarc" decode cut.mzarc -o refused
[[ ! -e refused ]] || fail 'a command that failed wrote its output'
ln -s small.mzML link.mzML
for output in small.mzML ./small.mzML link.mzML; do
    expect "output is the input: $output" 1 'OutputIsInput' "$mzarc" encode small.mzML -o "$output"
done
same 'a refused output is unchanged' "$small" small.mzML

# A command that is ended by a signal deletes what it has written. The pipe keeps it waiting for more.
mkfifo pipe
exec 3<>pipe
files=$(ls | wc -l)
"$mzarc" encode pipe -o small.mzarc 2>err &
for ((tries = 0; tries < 200 && $(ls | wc -l) == files; tries++)); do sleep 0.05; done
(($(ls | wc -l) == files + 1)) || fail 'an interrupted encode did not start its output'
kill -TERM $!
got=0
wait $! || got=$?
exec 3>&-
((got == 143 && $(ls | wc -l) == files)) || fail "an interrupted encode: exit status $got, files: $(ls | tr '\n' ' ')"
same 'an interrupted encode leaves only the old output' small.mzarc piped.mzarc

# Every command works in 24 MiB of address space on a file larger than that. Only Linux keeps the limit.
if [[ $(uname -s) != Linux ]]; then
    echo 'SKIP memory (needs Linux)'
    exit
fi
awk '/<spectrum index="0"/ { copying = 1 }
    copying { block = block $0 "\n" }
    !copying { print }
    /<\/spectrum>/ && copying { copying = 0; for (i = 0; i < 24000; i++) printf "%s", block }' "$small" >large.mzML
ulimit -v 24576
for mode in exact lossy; do
    expect "$mode encode in 24 MiB" 0 "mode: $mode" "$mzarc" encode large.mzML -o large.mzarc $([[ $mode == exact ]] || echo --lossy)
    expect "$mode inspect in 24 MiB" 0 "mode: $mode" "$mzarc" inspect large.mzarc
    expect "$mode decode in 24 MiB" 0 "mode: $mode" "$mzarc" decode large.mzarc -o large.out
    [[ $mode == lossy ]] || same 'the large file comes back' large.mzML large.out
done
