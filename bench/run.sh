#!/usr/bin/env bash
# Measures mzarc and the tools people use to shrink mzML files on one input.
#
#   bench/run.sh [--samples N] [--threads N] [--output DIR] [--peers] [--sanity] INPUT.mzML
#   bench/run.sh --check
#
# A run writes its rows, context, and report to DIR (a new directory below tmp/bench/runs by default),
# named DIR.partial until it is finished. mzarc is measured every time. The rows of the other tools are
# kept below tmp/bench/cache and used again, because neither they nor the file change; --peers measures
# them anew. --samples is the number of timed runs of each command (5), --threads that of workers in the
# parallel rows (4). --sanity marks a run on a parser example, which is no benchmark. --check runs the
# harness on the smallest example: complete, with rows used again, and with a peer that fails.

set -euo pipefail

usage() {
    sed -n '2,14s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"
}

die() {
    echo "error: $1" >&2
    exit 1
}

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
data_root=$(realpath -m "${MZARC_DATA:-$HOME/Github/data/mzml}")
threads=4
samples=5
output=""
input=""
peers=false
sanity=false
check=false
while (($#)); do
    case "$1" in
        --samples) samples=${2:?missing number after --samples}; shift ;;
        --threads) threads=${2:?missing number after --threads}; shift ;;
        --output) output=${2:?missing directory after --output}; shift ;;
        --peers) peers=true ;;
        --sanity) sanity=true ;;
        --check) check=true ;;
        -h | --help) usage; exit ;;
        -*) die "unknown option: $1" ;;
        *) [[ -z "$input" ]] || die "only one input is taken: $1"; input=$1 ;;
    esac
    shift
done
[[ "$samples" =~ ^[1-9][0-9]*$ && "$threads" =~ ^[1-9][0-9]*$ ]] || die '--samples and --threads take a positive number'

scratch=$(mktemp -d "${TMPDIR:-/var/tmp}/mzarc-benchmark.XXXXXX")
cleanup() {
    local entry
    for entry in "${scratch:?}"/*/* "$scratch"/*; do [[ ! -f "$entry" ]] || rm -f -- "$entry"; done
    for entry in "$scratch"/*/ "$scratch"; do [[ ! -d "$entry" ]] || rmdir -- "$entry"; done
}
trap cleanup EXIT

if $check; then
    tiny="$data_root/examples/tiny.pwiz.1.1.mzML"
    run() { MZARC_BENCH_CACHE="$scratch/$2" bash "${BASH_SOURCE[0]}" --sanity --samples 1 --output "$scratch/$1" "$tiny" >"$scratch/log" 2>&1 || { cat "$scratch/log" >&2; die "the run '$1' failed"; }; }
    holds() { local text; for text in "${@:2}"; do grep -qF -- "$text" "$scratch/$1/report.md" || die "the report of '$1' lacks: $text"; done; }
    run complete cache
    holds complete 'not benchmark evidence' '| mzarc exact ' '| xz -6 -T4 [P] ' '| MScompress -t4 [P] ' '| mzarc lossy '
    echo 'PASS a complete run'
    run again cache
    diff <(grep -v $'\tmzarc ' "$scratch/complete/rows.tsv") <(grep -v $'\tmzarc ' "$scratch/again/rows.tsv") >&2 || die 'the rows of the other tools are not used again'
    ! diff -q <(grep $'\tmzarc ' "$scratch/complete/rows.tsv") <(grep $'\tmzarc ' "$scratch/again/rows.tsv") >/dev/null || die 'mzarc is not measured again'
    echo 'PASS a run that uses rows again'
    # With one worker this peer restores a file that is cut off, with more one that holds another value.
    mkdir "$scratch/fake"
    cat >"$scratch/fake/mscompress" <<'FAKE'
#!/usr/bin/env bash
case "$1 $2" in
    '--json --version') echo '{"version":"0.0.0"}' ;;
    '-t 1') printf '<mzML><binary>\n' >"$4" ;;
    *) sed 's/<binary>A/<binary>B/' "$3" >"$4" ;;
esac
FAKE
    chmod +x "$scratch/fake/mscompress"
    MZARC_BENCH_MSCOMPRESS="$scratch/fake/mscompress" run failing-peer other-cache
    holds failing-peer 'Not measured' '`MScompress -t1`: its restored file does not parse' '`MScompress -t4 [P]`: its restored file differs: '
    echo 'PASS a run with a peer that fails'
    exit
fi

# --- What a run needs ---

[[ -n "$input" ]] || { usage >&2; exit 1; }
[[ -f "$input" ]] || die "input not found: $input"
input=$(realpath "$input")
[[ "$input" != "$data_root/examples/"* ]] || $sanity || die 'parser examples need --sanity: they are no benchmark'
output=$(realpath -m "${output:-$repo_root/tmp/bench/runs/local-$(date +%Y%m%d-%H%M%S)}")
partial="$output.partial"
[[ ! -e "$output" && ! -e "$partial" ]] || die "output already exists: $output"

mzarc="$repo_root/zig-out/bin/mzarc"
compare="$repo_root/zig-out/validation/compare"
mscompress=${MZARC_BENCH_MSCOMPRESS:-$repo_root/tools/bin/mscompress-msz}
python="$repo_root/bench/venv/bin/python"
need() {
    local tool
    for tool in "$@"; do
        command -v "$tool" >/dev/null || die "$tool is missing (tools/build_mscompress.sh builds MScompress, bench/setup.sh the Python environment)"
    done
}
need zig zebrac jq "$python"
[[ $(zebrac --version) == 'zebrac 0.6.2' ]] || die "zebrac 0.6.2 is needed, not $(zebrac --version)"

cd "$repo_root"
load_start=$(cut -d' ' -f1-3 /proc/loadavg)
echo 'building mzarc and the comparison of arrays'
zig build install compare --release=fast --summary failures
mkdir -p "$partial"
source="$scratch/source.mzML"
cp "$input" "$source"
source_bytes=$(stat -c %s "$source")
shape=$("$compare" "$source" "$source")
cache_dir=${MZARC_BENCH_CACHE:-$repo_root/tmp/bench/cache}
mkdir -p "$cache_dir"
cache="$cache_dir/$(basename "$input")-$source_bytes.tsv"
[[ -f "$cache" ]] || : >"$cache"
side() { local name; for name in ms iqr_ms mean_ms sd_ms rss_mib instructions; do printf '%s_%s\t' "$1" "$name"; done; }
printf 'kind\tmethod\tthreads\tversion\tmeasured\tsamples\tarchive_bytes\t%s%snote\n' "$(side encode)" "$(side decode)" >"$partial/rows.tsv"

number=$(awk -F'"' '/\.version/ { print $2; exit }' build.zig.zon)
if git rev-parse -q --verify "refs/tags/v$number" >/dev/null; then
    number=$(git describe --tags --match "v$number" | sed 's/^v//')
fi
git diff --quiet HEAD -- src build.zig || number+=-dirty

# COMMAND : the name and version of a tool.
version() {
    case "$1" in
        "$mzarc") echo "mzarc $number" ;;
        "$mscompress") echo "MScompress $("$mscompress" --json --version | jq -r .version)" ;;
        zstd) zstd --version | sed -E 's/^.* v([^,]+),.*$/zstd \1/' ;;
        xz) echo "xz $(xz --version | awk 'NR == 1 { print $NF }')" ;;
        *) "$1" --version 2>&1 | head -1 ;;
    esac
}

# --- Measuring ---

# OUTPUT NAME COMMAND... : one run that is not timed and the timed ones, each into an output that does
# not exist yet, as in use. Leaves the median, quartile range, mean, and standard deviation of the
# milliseconds, the median MiB of peak RSS, and the median instructions in $scratch/NAME.
measure() {
    local output=$1 name=$2 command k
    shift 2
    command=$(printf '%q ' "$@")
    for ((k = 0; k <= samples; k++)); do
        rm -f -- "$output"
        zebrac --duration 0 --min-samples 1 --max-samples 1 --warmup 0 --quiet --json "$scratch/sample.$k" -- "${command% }" 2>"$scratch/zebrac" ||
            { cat "$scratch/zebrac" >&2; exit 1; }
    done
    rm -- "$scratch/sample.0"
    jq -rs 'def at(q): sort | .[((length - 1) * q | round)];
        map(.results[0]) | if any(.failed_sample_count != 0) then error("a run failed") else . end
        | (map(.wall_time.median / 1e6)) as $ms | ($ms | add / length) as $mean
        | [($ms | at(0.5)), ($ms | at(0.75) - at(0.25)), $mean, ($ms | map(. - $mean | . * .) | add / length | sqrt),
           (map(.peak_rss.median / 1048576) | at(0.5)), (map(.instructions.median // 0) | at(0.5))] | @tsv' \
        "$scratch"/sample.* >"$scratch/$name"
    rm -- "$scratch"/sample.*
}

# KIND METHOD THREADS COMMAND BYTES ENCODE DECODE NOTE : adds a row, and keeps another tool's for later runs.
add() {
    local line
    line=$(IFS=$'\t'; echo "$1"$'\t'"$2"$'\t'"$3"$'\t'"$(version "$4")"$'\t'"$(date +%F)"$'\t'"$samples"$'\t'"${*:5}")
    echo "$line" >>"$partial/rows.tsv"
    [[ "$4" != "$mzarc" ]] || return 0
    { awk -F'\t' -v method="$2" '$2 != method' "$cache"; echo "$line"; } >"$cache.new"
    mv -- "$cache.new" "$cache"
}

# METHOD : adds the row that an earlier run kept, if there is one.
kept() {
    ! $peers && awk -F'\t' -v method="$1" '$2 == method { print; found = 1 } END { exit !found }' "$cache" >>"$partial/rows.tsv"
}

# METHOD THREADS ARCHIVE RESTORED ENCODE... -- DECODE... : a method that gives the file back.
exact() {
    local method=$1 threads=$2 archive=$3 restored=$4 tool=$5
    shift 4
    if kept "$method"; then return; fi
    need "$tool"
    local -a encode=()
    while [[ $1 != -- ]]; do encode+=("$1"); shift; done
    shift
    [[ "$archive" != "$restored".* ]] || cp "$source" "$restored"
    measure "$archive" encode "${encode[@]}"
    measure "$restored" decode "$@"
    cmp "$source" "$restored" || die "$method does not give the file back"
    add exact "$method" "$threads" "$tool" "$(stat -c %s "$archive")" "$(<"$scratch/encode")" "$(<"$scratch/decode")" ''
    rm -f -- "$archive" "$restored"
}

# METHOD THREADS SUFFIX TOOL... : a tool that writes its archive beside the file.
beside() {
    local method=$1 threads=$2 suffix=$3
    shift 3
    exact "$method" "$threads" "$b.$suffix" "$b" "$@" -k "$b" -- "$@" -d -k "$b.$suffix"
}

# METHOD WORKERS THREADS : MScompress, which gives the values back and may fail.
values() {
    local method=$1 workers=$2 threads=$3 archive="$scratch/a.msz" restored="$scratch/b.mzML" reason nothing=$'\t\t\t\t\t'
    if kept "$method"; then return; fi
    need "$mscompress"
    if ! "$mscompress" -t "$workers" "$source" "$archive" >/dev/null || ! "$mscompress" -t "$workers" "$archive" "$restored" >/dev/null; then
        reason='it ended with an error'
    elif ! "$compare" "$source" "$restored" >"$scratch/difference" 2>"$scratch/error"; then
        reason="its restored file $(if [[ -s "$scratch/difference" ]]; then cat "$scratch/difference"; else echo "does not parse"; fi)"
    else
        measure "$archive" encode "$mscompress" -t "$workers" "$source" "$archive"
        measure "$restored" decode "$mscompress" -t "$workers" "$archive" "$restored"
        "$compare" "$source" "$restored" >/dev/null || die "$method restores other values"
        add values "$method" "$threads" "$mscompress" "$(stat -c %s "$archive")" "$(<"$scratch/encode")" "$(<"$scratch/decode")" ''
        return
    fi
    add failed "$method" "$threads" "$mscompress" '' "$nothing" "$nothing" "$reason"
}

one='1 / 1'
many="$threads / $threads"
a="$scratch/a" b="$scratch/b"
echo 'measuring mzarc'
exact 'mzarc exact' "$one" "$a" "$b" "$mzarc" encode "$source" -o "$a" -- "$mzarc" decode "$a" -o "$b"
measure "$a" encode "$mzarc" encode "$source" -o "$a" --lossy
measure "$b" decode "$mzarc" decode "$a" -o "$b"
"$compare" "$source" "$b" --lossy >"$scratch/errors" || die 'a value of the lossy archive is off by too much'
add lossy 'mzarc lossy' "$one" "$mzarc" "$(stat -c %s "$a")" "$(<"$scratch/encode")" "$(<"$scratch/decode")" ''
rm -- "$a" "$b"

echo 'adding the other tools'
beside 'gzip -6' "$one" gz gzip -6 -n
beside 'pigz -6 -p1' "$one" gz pigz -6 -n -p 1
beside "pigz -6 -p$threads [P]" "$many" gz pigz -6 -n -p "$threads"
exact 'zstd -3 --single-thread' "$one" "$a" "$b" zstd -q -3 --single-thread --no-asyncio "$source" -o "$a" -- zstd -q -d --no-asyncio "$a" -o "$b"
exact "zstd -3 -T$threads [P]" "$threads / 1" "$a" "$b" zstd -q -3 "-T$threads" --no-asyncio "$source" -o "$a" -- zstd -q -d --no-asyncio "$a" -o "$b"
beside 'xz -6 -T1' "$one" xz xz -q -6 -T 1
beside "xz -6 -T$threads [P]" "$many" xz xz -q -6 -T "$threads"
values 'MScompress -t1' 1 "$one"
values "MScompress -t$threads [P]" "$threads" "$many"

# --- Context and report ---

{
    echo "kind	$($sanity && echo sanity || echo benchmark)"
    echo "source	${input/#"$data_root"/<data root>}"
    echo "source_name	$(basename "$input")"
    echo "mzml_bytes	$source_bytes"
    echo "spectra	$(awk '/^spectra/ { print $2 }' <<<"$shape")"
    echo "peaks	$(awk '/^peaks/ { print $2 }' <<<"$shape")"
    echo "measured	$(date --iso-8601=seconds)"
    echo "cpu	$(lscpu | awk -F': *' '/^Model name/ { print $2; exit }')"
    echo "host	$(uname -srmo)"
    echo "governor	$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || echo unknown)"
    echo "load_start	$load_start"
    echo "load_end	$(cut -d' ' -f1-3 /proc/loadavg)"
    echo "threads	$threads"
    echo "lossy_mz_error	$(awk '/^mz_error/ { print $2 }' "$scratch/errors")"
    echo "lossy_intensity_error	$(awk '/^intensity_error/ { print $2 }' "$scratch/errors")"
    echo "commit	$(git rev-parse --short HEAD)"
    echo "zig	$(zig version)"
    echo "zmz	$(sed -n 's/.*"zmz-\([0-9.]*\)-.*/\1/p' build.zig.zon)"
    echo "zebrac	$(zebrac --version)"
} >"$partial/context.tsv"
"$python" -I bench/report.py "$partial" $($sanity && echo --sanity)
mv -T -- "$partial" "$output"
echo "report: $output/report.md"
