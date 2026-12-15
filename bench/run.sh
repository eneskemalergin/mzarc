#!/usr/bin/env bash
# Measures mzarc and the tools people use to shrink mzML files.
#
#   bench/run.sh [--peers] [--version N]             every file of bench/inputs.tsv
#   bench/run.sh [--peers] [--samples N] FILE.mzML   one file of your own
#   bench/run.sh --check                             the harness itself, and whether the page fits the rows
#
# The first form checks every method on every file, and times those that inputs.tsv gives a number of
# runs. When all of them are done, their rows go to bench/results, and bench/report.py makes the page
# from them. The second form writes the rows and a report on one file, with 5 timed runs or --samples of
# them, to --output DIR or a new directory below tmp/bench/runs.
#
# mzarc is measured every time, and so is zstd, its closest rival, because only times of one run compare
# well. The rows of the other tools are used again, because neither they nor the files change, and some of
# them take minutes. Each is kept below tmp/bench/cache as soon as it is measured, so a run that is stopped
# loses none, and in bench/results once a run is complete. --peers measures them anew.
#
# The page names a version of mzarc and not a commit. Between two releases, --version says which one the
# build is for. bench/results/files.tsv has the commit.

set -euo pipefail

usage() {
    sed -n '2,/^$/s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"
}

die() {
    echo "error: $1" >&2
    exit 1
}

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
data_root=$(realpath -m "${MZARC_DATA:-$HOME/Github/data/mzml}")
results="$root/bench/results"
cache_dir=${MZARC_BENCH_CACHE:-$root/tmp/bench/cache}
mzarc="$root/zig-out/bin/mzarc"
compare="$root/zig-out/validation/compare"
mscompress=${MZARC_BENCH_MSCOMPRESS:-$root/tools/bin/mscompress-msz}
python="$root/bench/venv/bin/python"
threads=4
at_once=4

samples=""
target=""
output=""
input=""
peers=false
check=false
while (($#)); do
    case "$1" in
        --samples) samples=${2:?missing number after --samples}; shift ;;
        --version) target=${2:?missing number after --version}; shift ;;
        --output) output=${2:?missing directory after --output}; shift ;;
        --peers) peers=true ;;
        --check) check=true ;;
        -h | --help) usage; exit ;;
        -*) die "unknown option: $1" ;;
        *) [[ -z "$input" ]] || die "only one file is taken: $1"; input=$1 ;;
    esac
    shift
done
[[ -n "$input" || -z "$samples$output" ]] || die '--samples and --output go with one file; inputs.tsv says how often the others run'
samples=${samples:-5}
[[ "$samples" =~ ^[1-9][0-9]*$ ]] || die '--samples takes a positive number'
[[ -z "$input" || -f "$input" ]] || die "file not found: $input"
[[ -z "$input" ]] || input=$(realpath -- "$input")
[[ -z "$output" ]] || output=$(realpath -m -- "$output")

scratch=$(mktemp -d "${TMPDIR:-/var/tmp}/mzarc-benchmark.XXXXXX")
cleanup() {
    local entry
    wait
    for entry in "${scratch:?}"/*/* "$scratch"/*; do [[ ! -f "$entry" ]] || rm -f -- "$entry"; done
    for entry in "$scratch"/*/ "$scratch"; do [[ ! -d "$entry" ]] || rmdir -- "$entry"; done
}
trap cleanup EXIT

need() {
    local tool
    for tool in "$@"; do
        command -v "$tool" >/dev/null || die "$tool is missing (tools/build_mscompress.sh builds MScompress, bench/setup.sh the Python environment)"
    done
}
need "$python"

if $check; then
    tiny="$data_root/examples/tiny.pwiz.1.1.mzML"
    run() { MZARC_BENCH_CACHE="$scratch/$2" bash "${BASH_SOURCE[0]}" --samples 1 --output "$scratch/$1" "$tiny" >"$scratch/log" 2>&1 || { cat "$scratch/log" >&2; die "the run '$1' failed"; }; }
    holds() { local text; for text in "${@:2}"; do grep -qF -- "$text" "$scratch/$1/report.md" || die "the report of '$1' lacks: $text"; done; }
    run complete cache
    holds complete 'too small' '| mzarc exact ' '| mzarc lossy ' '| xz -6 -T4 ' '| MScompress -t4 '
    echo 'PASS a complete run'
    run again cache
    timed=$'\t(mzarc|zstd) '
    diff <(grep -vE "$timed" "$scratch/complete/rows.tsv") <(grep -vE "$timed" "$scratch/again/rows.tsv") >&2 || die 'the rows of the other tools are not used again'
    for tool in mzarc zstd; do
        ! diff -q <(grep $'\t'"$tool " "$scratch/complete/rows.tsv") <(grep $'\t'"$tool " "$scratch/again/rows.tsv") >/dev/null || die "$tool is not measured again"
    done
    echo 'PASS a run that uses rows again'
    # With one worker this tool restores a file that is cut off, with more one that holds another value.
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
    MZARC_BENCH_MSCOMPRESS="$scratch/fake/mscompress" run failing other-cache
    holds failing '`MScompress -t1` is not measured: its restored file does not parse' '`MScompress -t4` is not measured: its restored file differs: '
    echo 'PASS a run with a tool that fails'
    "$python" -I "$root/bench/report.py" --check
    echo 'PASS the page fits the rows'
    exit
fi

# --- What a run needs ---

need zig zebrac jq
[[ $(zebrac --version) == 'zebrac 0.6.2' ]] || die "zebrac 0.6.2 is needed, not $(zebrac --version)"
limit=$(cat "/sys/fs/cgroup$(sed -n 's/^0:://p' /proc/self/cgroup)/memory.max" 2>/dev/null || echo max)
[[ "$limit" == max ]] ||
    die "this shell has a memory limit of $limit bytes; the kernel counts written files in it, and slows writing to the speed of the disk"
cd "$root"

# The program is named after the last commit that changed it, or after the version when that is not tagged yet.
number=$(awk -F'"' '/\.version/ { print $2; exit }' build.zig.zon)
commit=$(git log -1 --format=%h -- src build.zig build.zig.zon)
if git rev-parse -q --verify "refs/tags/v$number" >/dev/null; then
    number=$(git describe --tags --match "v$number" "$commit" | sed 's/^v//')
fi
git diff --quiet HEAD -- src build.zig || number+=-dirty
number=${target:-$number}
[[ -n "$input" || "$number" =~ ^[0-9.]+$ ]] || die "mzarc has changed since its last release; name the version it is for, as in --version 0.6.0"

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

# OUTPUT NAME COMMAND... : one run that is not timed and $samples that are, each into an output that does
# not exist yet, as in use. Leaves the median, quartile range, mean, and standard deviation of the
# milliseconds, the median MiB of peak memory, and the median instructions in $work/NAME. Without timed
# runs, only the peak memory. Runs whose quartile range is above a tenth of their median are made again, at
# most twice, and the steadiest ones count.
measure() {
    local output=$1 name=$2 command k again spread steadiest=1000000 numbers
    shift 2
    command=$(printf '%q ' "$@")
    for again in no once twice; do
        for ((k = 0; k <= samples; k++)); do
            rm -f -- "$output"
            zebrac --duration 0 --min-samples 1 --max-samples 1 --warmup 0 --quiet --json "$work/sample.$k" -- "${command% }" 2>"$work/zebrac" ||
                { cat "$work/zebrac" >&2; exit 1; }
        done
        ((samples == 0)) || rm -- "$work/sample.0"
        jq -rs --argjson timed "$samples" 'def at(q): sort | .[((length - 1) * q | round)];
            def short: . * 1e6 | round / 1e6;
            map(.results[0]) | if any(.failed_sample_count != 0) then error("a run failed") else . end
            | (map(.peak_rss.median / 1048576) | at(0.5)) as $memory
            | if $timed == 0 then 0, (["", "", "", "", $memory, ""] | @tsv) else
                (map(.wall_time.median / 1e6)) as $ms | ($ms | at(0.5)) as $median | ($ms | at(0.75) - at(0.25)) as $range
                | ($ms | add / length) as $mean | ($ms | map(. - $mean | . * .) | add / length | sqrt) as $deviation
                | ($range / $median * 1000 | round),
                  ([$median, ($range | short), ($mean | short), ($deviation | short), $memory, (map(.instructions.median // 0) | at(0.5))] | @tsv)
              end' "$work"/sample.* >"$work/numbers"
        rm -- "$work"/sample.*
        { read -r spread; IFS= read -r numbers; } <"$work/numbers"
        if ((spread < steadiest)); then steadiest=$spread; echo "$numbers" >"$work/$name"; fi
        ((spread > 100)) || break
    done
}

# KIND METHOD THREADS COMMAND BYTES ENCODE DECODE NOTE : adds a row, and keeps another tool's for later runs.
add() {
    local line
    line=$(IFS=$'\t'; echo "$label"$'\t'"$1"$'\t'"$2"$'\t'"$3"$'\t'"$(version "$4")"$'\t'"$(date +%F)"$'\t'"$samples"$'\t'"${*:5}")
    echo "$line" >>"$work/rows.tsv"
    [[ "$4" != "$mzarc" ]] || return 0
    { [[ ! -f "$cache" ]] || awk -F'\t' -v method="$2" '$3 != method' "$cache"; echo "$line"; } >"$work/cache"
    mv -- "$work/cache" "$cache"
}

# METHOD : adds the row that an earlier run kept, if there is one, and if it has times where they are wanted.
kept() {
    ((samples == 0)) || [[ "$1" != zstd* ]] || return 1
    ! $peers && awk -F'\t' -v input="$label" -v method="$1" -v timed="$samples" '
        $1 == input && $3 == method && ($7 > 0 || timed == 0) { print; found = 1; exit } END { exit !found }' \
        <(cat "$cache" "$results/rows.tsv" 2>/dev/null) >>"$work/rows.tsv"
}

# METHOD THREADS ARCHIVE RESTORED ENCODE... -- DECODE... : a method that gives the file back.
exact() {
    local method=$1 workers=$2 archive=$3 restored=$4 tool=$5
    shift 4
    if kept "$method"; then return; fi
    need "$tool"
    local -a encode=()
    while [[ $1 != -- ]]; do encode+=("$1"); shift; done
    shift
    [[ "$archive" != "$restored".* ]] || cp "$source" "$restored"
    measure "$archive" encode "${encode[@]}"
    measure "$restored" decode "$@"
    cmp "$source" "$restored" || die "$method does not give $label back"
    add exact "$method" "$workers" "$tool" "$(stat -c %s "$archive")" "$(<"$work/encode")" "$(<"$work/decode")" ''
    rm -f -- "$archive" "$restored"
}

# METHOD THREADS SUFFIX TOOL... : a tool that writes its archive beside the file.
beside() {
    local method=$1 workers=$2 suffix=$3
    shift 3
    exact "$method" "$workers" "$b.$suffix" "$b" "$@" -k "$b" -- "$@" -d -k "$b.$suffix"
}

# METHOD WORKERS THREADS : MScompress, which gives the values back and may fail.
values() {
    local method=$1 archive="$work/a.msz" restored="$work/b.mzML" reason nothing=$'\t\t\t\t\t'
    if kept "$method"; then return; fi
    need "$mscompress"
    if ! "$mscompress" -t "$2" "$source" "$archive" >/dev/null || ! "$mscompress" -t "$2" "$archive" "$restored" >/dev/null; then
        reason='it ended with an error'
    elif ! "$compare" "$source" "$restored" >"$work/difference" 2>"$work/error"; then
        reason="its restored file $(if [[ -s "$work/difference" ]]; then cat "$work/difference"; else echo "does not parse"; fi)"
    else
        measure "$archive" encode "$mscompress" -t "$2" "$source" "$archive"
        measure "$restored" decode "$mscompress" -t "$2" "$archive" "$restored"
        add values "$method" "$3" "$mscompress" "$(stat -c %s "$archive")" "$(<"$work/encode")" "$(<"$work/decode")" ''
        rm -f -- "$archive" "$restored"
        return
    fi
    add failed "$method" "$3" "$mscompress" '' "$nothing" "$nothing" "$reason"
    rm -f -- "$archive" "$restored"
}

# LABEL FILE SAMPLES : every method on one file. Leaves its rows and what is known of it in $scratch/LABEL,
# as rows.tsv and files.tsv. A file that is not timed gets one row for each tool, on one thread.
one() {
    local label=$1 samples=$3 work="$scratch/$1" single='1 / 1' many="$threads / $threads" side name field
    local source="$work/source.mzML" a="$work/a" b="$work/b" cache load_start exact_arrays lossy_arrays
    mkdir "$work"
    cp "$2" "$source"
    cache="$cache_dir/$label-$(stat -c %s "$source").tsv"
    {
        printf 'input\tkind\tmethod\tthreads\tversion\tmeasured\tsamples\tarchive_bytes\t'
        for side in encode decode; do for name in ms iqr_ms mean_ms sd_ms rss_mib instructions; do printf '%s_%s\t' "$side" "$name"; done; done
        echo note
    } >"$work/rows.tsv"

    load_start=$(cut -d' ' -f1-3 /proc/loadavg)
    measure "$a" encode "$mzarc" encode "$source" -o "$a"
    measure "$b" decode "$mzarc" decode "$a" -o "$b"
    cmp "$source" "$b" || die "mzarc does not give $label back"
    add exact 'mzarc exact' "$single" "$mzarc" "$(stat -c %s "$a")" "$(<"$work/encode")" "$(<"$work/decode")" ''
    exact_arrays=$("$python" -I bench/arrays.py "$a")
    rm -- "$a" "$b"
    exact 'zstd -3 --single-thread' "$single" "$a" "$b" zstd -q -3 --single-thread --no-asyncio "$source" -o "$a" -- zstd -q -d --no-asyncio "$a" -o "$b"
    ((samples == 0)) ||
        exact "zstd -3 -T$threads [P]" "$threads / 1+I/O" "$a" "$b" zstd -q -3 "-T$threads" "$source" -o "$a" -- zstd -q -d "$a" -o "$b"
    measure "$a" encode "$mzarc" encode "$source" -o "$a" --lossy
    measure "$b" decode "$mzarc" decode "$a" -o "$b"
    "$compare" "$source" "$b" --lossy >"$work/errors" || die "a value of the lossy archive of $label is off by too much"
    add lossy 'mzarc lossy' "$single" "$mzarc" "$(stat -c %s "$a")" "$(<"$work/encode")" "$(<"$work/decode")" ''
    lossy_arrays=$("$python" -I bench/arrays.py "$a")
    rm -- "$a" "$b"
    local -a facts=(
        input "$label"
        mzml_bytes "$(stat -c %s "$source")"
        mzml_array_bytes "$("$python" -I bench/arrays.py "$source")"
        exact_array_bytes "$exact_arrays"
        lossy_array_bytes "$lossy_arrays"
    )
    while IFS=': ' read -r name field; do
        [[ "$name" != *_error ]] || name="lossy_$name"
        facts+=("$name" "$field")
    done <"$work/errors"
    facts+=(
        measured "$(date --iso-8601=seconds)"
        load_start "$load_start"
        load_end "$(cut -d' ' -f1-3 /proc/loadavg)"
        cpu "$(lscpu | awk -F': *' '/^Model name/ { print $2; exit }')"
        host "$(uname -srmo)"
        governor "$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || echo unknown)"
        commit "$commit"
        zig "$(zig version)"
        zmz "$(sed -n 's/.*"zmz-\([0-9.]*\)-.*/\1/p' build.zig.zon)"
        zebrac "$(zebrac --version)"
    )

    beside 'gzip -6' "$single" gz gzip -6 -n
    beside 'xz -6 -T1' "$single" xz xz -q -6 -T 1
    values 'MScompress -t1' 1 "$single"
    if ((samples > 0)); then
        beside 'pigz -6 -p1' "$single" gz pigz -6 -n -p 1
        beside "pigz -6 -p$threads [P]" "$many" gz pigz -6 -n -p "$threads"
        beside "xz -6 -T$threads [P]" "$many" xz xz -q -6 -T "$threads"
        values "MScompress -t$threads [P]" "$threads" "$many"
    fi
    {
        for ((field = 0; field < ${#facts[@]}; field += 2)); do printf '%s\t' "${facts[field]}"; done | sed 's/\t$/\n/'
        for ((field = 1; field < ${#facts[@]}; field += 2)); do printf '%s\t' "${facts[field]}"; done | sed 's/\t$/\n/'
    } >"$work/files.tsv"
    rm -f -- "$source" "$b"
    echo "$label: done"
}

# NAME : the tables of that name of every measured file as one, in the order of the arguments that follow.
joined() {
    local table=$1 label
    shift
    for label in "$@"; do cat "$scratch/$label/$table"; done | awk 'NR == 1 { header = $0; print; next } $0 != header'
}

# --- One file, or all of them ---

echo 'building mzarc and the comparison of arrays'
zig build install compare --release=fast --summary failures
mkdir -p "$cache_dir"

if [[ -n "$input" ]]; then
    label=$(awk -F'\t' -v bytes="$(stat -c %s "$input")" '$2 == bytes { print $1 }' bench/inputs.tsv)
    if [[ -z "$label" ]]; then
        label=$(basename "${input%.*}")
        label=${label//[^A-Za-z0-9._-]/_}
    fi
    output=${output:-$root/tmp/bench/runs/$(date +%Y%m%d-%H%M%S)-$label}
    [[ ! -e "$output" ]] || die "output already exists: $output"
    one "$label" "$input" "$samples"
    mkdir -p "$output"
    cp "$scratch/$label"/{rows,files}.tsv "$output"
    "$python" -I bench/report.py "$output"
    exit
fi

declare -A file runs
labels=()
while IFS=$'\t' read -r label bytes count _; do
    [[ "$label" != label ]] || continue
    file[$label]=$(find -L "$data_root" -type f -size "${bytes}c" -print -quit)
    [[ -n "${file[$label]}" ]] || die "no file of $bytes bytes for $label below $data_root (MZARC_DATA names another folder)"
    runs[$label]=$count
    labels+=("$label")
done <bench/inputs.tsv

for label in "${labels[@]}"; do
    ((runs[$label] == 0)) || continue
    (($(jobs -rp | wc -l) < at_once)) || wait -n || true
    one "$label" "${file[$label]}" 0 &
done
wait
for label in "${labels[@]}"; do
    ((runs[$label] > 0)) || [[ -f "$scratch/$label/files.tsv" ]] || die "$label failed, so nothing is recorded"
done
for label in "${labels[@]}"; do
    ((runs[$label] == 0)) || one "$label" "${file[$label]}" "${runs[$label]}"
done

mkdir -p "$results"
joined rows.tsv "${labels[@]}" >"$scratch/rows"
joined files.tsv "${labels[@]}" >"$scratch/files"
cp "$scratch/rows" "$results/rows.tsv"
cp "$scratch/files" "$results/files.tsv"
for label in "${labels[@]}"; do rm -f -- "$cache_dir/$label-$(stat -c %s "${file[$label]}").tsv"; done
"$python" -I bench/report.py
