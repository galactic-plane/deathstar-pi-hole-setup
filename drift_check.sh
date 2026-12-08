#!/bin/bash
#===============================================================================
# File: drift_check.sh
# Project: Death Star Pi-hole Setup
# Description: Tells whether the scripts on the Pi still match this repository.
#              It compares SHA-256 checksums of what push_to_pi.sh deploys with
#              what is on the Pi, and separates "the repo moved on" from "the
#              Pi copy was edited".
#
#              After a verified push, a MANIFEST.sha256 file is written next to
#              the Pi's scripts. It records what was pushed, so a later push
#              can tell a file that only lags the repo (safe to replace) from
#              one somebody changed on the Pi (never replaced silently).
#
#              Every file gets one class:
#                same        identical on both sides
#                behind      the repo changed since the last push; the Pi copy
#                            is untouched
#                missing     in the repo, not on the Pi
#                retired     on the Pi, dropped from the repo since the last
#                            push, untouched
#                pi-changed  changed on the Pi since the last push    (blocks)
#                differs     differs and there is no push record      (blocks)
#                pi-only     only on the Pi, not a retired file       (blocks)
#
#              Sourced by push_to_pi.sh and integrity-check.sh on the
#              development machine. It prints nothing by itself and is not
#              deployed to the Pi. The only function that writes to the Pi is
#              drift_write_manifest.
#
# Work directory: drift_collect fills a directory with these files
#              desired      what the repo would deploy: "<sha256>  <path>"
#              current      what is on the Pi, same format
#              baseline     the Pi's MANIFEST.sha256 (only when it has one)
#              classified   "<class><TAB><path>" for every file, sorted
#              meta         key=value lines, read with drift_meta
#===============================================================================

# The directory push_to_pi.sh deploys, relative to the repository root. LICENSE
# from the repository root is deployed next to it.
DRIFT_SOURCE_DIR="deathstar-pi-hole-setup"
DRIFT_MANIFEST_NAME="MANIFEST.sha256"

# Names that are never deployed, compared or deleted on the Pi, at any depth.
# This keeps editor and Python leftovers out of the comparison and keeps
# secrets from being pushed by accident. The same rules go to the Pi (see
# drift_remote_snapshot), whose find skips these paths before it hashes
# anything, so a file that matches (a root-owned .env, say) is never read.
DRIFT_IGNORED_NAMES=(
    "__pycache__" "*.pyc" ".DS_Store" "._*" "Thumbs.db" "*.swp" "*.swo" "*~"
    "*.log" "*.log.*" "*.tmp" "*.temp" "*.bak" "*.orig"
    ".env" ".env.local" ".env.*.local" "*.key" "*.pem" "fing_api_key"
)

# Names that are ignored only at the top of the deployed directory
DRIFT_IGNORED_TOP=("${DRIFT_MANIFEST_NAME}" "backups")

# Order in which drift_report_lines lists the classes
DRIFT_CLASS_ORDER=(pi-changed differs pi-only behind missing retired same)

# Why the last drift_collect failed
DRIFT_ERROR=""

# The reason the last drift_collect failed, for the caller to print
drift_error() {
    printf '%s\n' "${DRIFT_ERROR}"
}

# True when a path (relative to the deployed directory) is not part of the
# deployment: a top-level name in DRIFT_IGNORED_TOP, or any path component that
# matches DRIFT_IGNORED_NAMES
drift_is_ignored() {
    local rel="${1#./}" top part pattern
    local -a parts=()
    top="${rel%%/*}"
    for pattern in "${DRIFT_IGNORED_TOP[@]}"; do
        if [[ "${top}" == "${pattern}" ]]; then
            return 0
        fi
    done
    IFS=/ read -r -a parts <<<"${rel}"
    for part in "${parts[@]}"; do
        for pattern in "${DRIFT_IGNORED_NAMES[@]}"; do
            # shellcheck disable=SC2053  # the names are glob patterns on purpose
            if [[ "${part}" == ${pattern} ]]; then
                return 0
            fi
        done
    done
    return 1
}

# The rsync --exclude options that match drift_is_ignored, one per line. Names
# that rsync excludes are also protected from --delete on the Pi.
drift_rsync_excludes() {
    local name
    for name in "${DRIFT_IGNORED_NAMES[@]}"; do
        printf '%s\n' "--exclude=${name}"
    done
    for name in "${DRIFT_IGNORED_TOP[@]}"; do
        printf '%s\n' "--exclude=/${name}"
    done
}

# SHA-256 of standard input, printed as "<hash>  -" (sha256sum on Linux, shasum
# on macOS)
drift_sha256() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum
    else
        shasum -a 256
    fi
}

# The path of a deployed file in the repository: LICENSE lives in the root,
# everything else under DRIFT_SOURCE_DIR
drift_local_path() {
    local root="${1%/}" rel="$2"
    if [[ "${rel}" == "LICENSE" ]]; then
        printf '%s/LICENSE\n' "${root}"
    else
        printf '%s/%s/%s\n' "${root}" "${DRIFT_SOURCE_DIR}" "${rel}"
    fi
}

# Every file push_to_pi.sh deploys from the repository at <root>, as paths
# relative to the Pi's script directory, sorted. Symlinks count as files, as
# they do in the Pi's list: rsync -a deploys a link as a link, and the Pi
# checksums what it points to. Fails when the source directory is missing, a
# file name is one a checksum list cannot hold, or a link points to no file
# (the Pi could never match it).
drift_deploy_files() {
    local root="${1%/}" src rel
    local -a files=()
    src="${root}/${DRIFT_SOURCE_DIR}"
    if [[ ! -d "${src}" ]]; then
        return 1
    fi
    while IFS= read -r -d '' rel; do
        rel="${rel#"${src}/"}"
        if drift_is_ignored "${rel}"; then
            continue
        fi
        if [[ "${rel}" == *$'\n'* || "${rel}" == *\\* ]]; then
            echo "drift: a file name under ${DRIFT_SOURCE_DIR}/ has a newline or backslash in it" >&2
            return 1
        fi
        if [[ -L "${src}/${rel}" && ! -f "${src}/${rel}" ]]; then
            echo "drift: ${DRIFT_SOURCE_DIR}/${rel} is a symlink that points to no file - fix or remove it before deploying" >&2
            return 1
        fi
        files+=("${rel}")
    done < <(find "${src}" \( -type f -o -type l \) -print0 || true)
    if [[ -f "${root}/LICENSE" ]]; then
        files+=("LICENSE")
    fi
    if ((${#files[@]} > 0)); then
        printf '%s\n' "${files[@]}" | LC_ALL=C sort
    fi
}

# "<sha256>  <path>" for every file drift_deploy_files lists. The format is
# the one sha256sum -c reads.
drift_local_manifest() {
    local root="${1%/}" listing rel path digest
    listing=$(drift_deploy_files "${root}") || return 1
    while IFS= read -r rel; do
        if [[ -z "${rel}" ]]; then
            continue
        fi
        path=$(drift_local_path "${root}" "${rel}")
        digest=$(drift_sha256 <"${path}") || return 1
        printf '%s  %s\n' "${digest%% *}" "${rel}"
    done <<<"${listing}"
}

# Comment lines at the top of MANIFEST.sha256: which commit was pushed, when,
# and how to verify it on the Pi. "-dirty" marks uncommitted changes.
drift_manifest_header() {
    local root="${1%/}" rev="" changes="" stamp
    if command -v git >/dev/null 2>&1; then
        rev=$(git -C "${root}" rev-parse --short HEAD 2>/dev/null || true)
        if [[ -n "${rev}" ]]; then
            changes=$(git -C "${root}" status --porcelain -- "${DRIFT_SOURCE_DIR}" LICENSE 2>/dev/null || true)
            if [[ -n "${changes}" ]]; then
                rev="${rev}-dirty"
            fi
        fi
    fi
    stamp=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    printf '# Death Star Pi-hole Setup - files deployed by push_to_pi.sh\n'
    printf '# repository: %s\n' "${rev:-unknown}"
    printf '# pushed: %s\n' "${stamp}"
    printf '# verify on the Pi: sha256sum -c --quiet %s\n' "${DRIFT_MANIFEST_NAME}"
}

# Checksums of everything under the Pi's script directory over SSH. Read-only.
# The directory name goes through the remote shell, so only plain path
# characters are accepted. Extra arguments are ssh options.
#
# The ignore rules (DRIFT_IGNORED_NAMES, DRIFT_IGNORED_TOP) travel with the
# script as quoted arrays, so that the Pi's find prunes those paths before
# anything is hashed. An ignored file the SSH user cannot read (a root-owned
# mode-600 .env) then cannot fail the snapshot and block a push, --force
# included. Symlinks are listed too (rsync --delete would remove one, so it
# must show up); one that points to no regular file cannot be hashed and is
# named on a #DRIFT-BROKEN line instead.
#
# Output sections, parsed by drift_snapshot_parse:
#   #DRIFT-HOME <dir>      the Pi user's home directory
#   #DRIFT-NO-DIR          the directory does not exist (nothing else follows)
#   #DRIFT-REAL <dir>      the directory with symlinks resolved
#   #DRIFT-CURRENT         then "<sha256>  ./<path>" for every file and for
#                          every symlink that points to a file
#   #DRIFT-HASH-RC <n>     exit status of the checksum step
#   #DRIFT-BROKEN <path>   one per symlink that points to no regular file
#   #DRIFT-BASELINE        then the contents of MANIFEST.sha256, if there is one
#   #DRIFT-END             last line; without it the output was cut off
drift_remote_snapshot() {
    local target="$1" remote_dir="$2" dir_re='^/[A-Za-z0-9._/@+=-]+$' names top body script
    shift 2
    if [[ ! "${remote_dir}" =~ ${dir_re} ]]; then
        echo "drift: the remote directory name has characters this check does not support" >&2
        return 2
    fi
    printf -v names '%q ' "${DRIFT_IGNORED_NAMES[@]}"
    printf -v top '%q ' "${DRIFT_IGNORED_TOP[@]}"
    IFS= read -r -d '' body <<'DRIFT_REMOTE' || true
dir="$1"
manifest="$2"
printf '#DRIFT-HOME %s\n' "${HOME}"
if [ ! -d "${dir}" ]; then
    printf '#DRIFT-NO-DIR\n#DRIFT-END\n'
    exit 0
fi
cd "${dir}" || exit 3
printf '#DRIFT-REAL %s\n' "$(pwd -P)"
skip=(-false)
for name in "${ignored_top[@]}"; do
    skip+=(-o -path "./${name}")
done
for name in "${ignored_names[@]}"; do
    skip+=(-o -name "${name}")
done
printf '#DRIFT-CURRENT\n'
find . \( "${skip[@]}" \) -prune -o \( -type f -o \( -type l -exec test -f {} \; \) \) -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum
rc="${PIPESTATUS[2]}"
printf '#DRIFT-HASH-RC %s\n' "${rc}"
find . \( "${skip[@]}" \) -prune -o -type l ! -exec test -f {} \; -print0 | while IFS= read -r -d '' link; do
    printf '#DRIFT-BROKEN %s\n' "${link}"
done
if [ -f "${manifest}" ]; then
    printf '#DRIFT-BASELINE\n'
    cat "${manifest}"
fi
printf '#DRIFT-END\n'
DRIFT_REMOTE
    script="ignored_names=(${names})"$'\n'"ignored_top=(${top})"$'\n'"${body}"
    ssh "$@" "${target}" bash -s -- "${remote_dir}" "${DRIFT_MANIFEST_NAME}" <<<"${script}"
}

# Splits the output of drift_remote_snapshot into <outdir>/current,
# <outdir>/baseline and <outdir>/meta. Ignored paths are dropped. Fails (and
# sets DRIFT_ERROR) when the output is incomplete or has a line it cannot read,
# so a partial answer is never taken for a clean one.
drift_snapshot_parse() {
    local raw="$1" outdir="$2" line section="" path bad=0 ended=0 hash_rc="" nodir=0
    local hash_re='^([0-9a-f]{64}) [ *](.+)$'
    : >"${outdir}/current"
    : >"${outdir}/meta"
    rm -f "${outdir}/baseline"
    while IFS= read -r line || [[ -n "${line}" ]]; do
        case "${line}" in
            "#DRIFT-HOME "*) printf 'home=%s\n' "${line#"#DRIFT-HOME "}" >>"${outdir}/meta" ;;
            "#DRIFT-REAL "*) printf 'real=%s\n' "${line#"#DRIFT-REAL "}" >>"${outdir}/meta" ;;
            "#DRIFT-HASH-RC "*) hash_rc="${line#"#DRIFT-HASH-RC "}" ;;
            "#DRIFT-BROKEN "*)
                # No content to hash: the zero checksum matches nothing, so the link
                # counts as a different file (and blocks a push) instead of failing the check
                path="${line#"#DRIFT-BROKEN "}"
                path="${path#./}"
                if ! drift_is_ignored "${path}"; then
                    printf '%064d  %s\n' 0 "${path}" >>"${outdir}/current"
                    echo "drift: ${path} on the Pi is a symlink that points to no file, so it cannot be compared" >&2
                fi
                ;;
            "#DRIFT-NO-DIR") nodir=1 ;;
            "#DRIFT-CURRENT") section="current" ;;
            "#DRIFT-BASELINE")
                section="baseline"
                : >"${outdir}/baseline"
                ;;
            "#DRIFT-END")
                ended=1
                section=""
                ;;
            "" | "#"*) ;;
            *)
                if [[ -z "${section}" ]]; then
                    continue
                fi
                if [[ ! "${line}" =~ ${hash_re} ]]; then
                    bad=1
                    continue
                fi
                path="${BASH_REMATCH[2]#./}"
                if drift_is_ignored "${path}"; then
                    continue
                fi
                printf '%s  %s\n' "${BASH_REMATCH[1]}" "${path}" >>"${outdir}/${section}"
                ;;
        esac
    done <"${raw}"
    if ((ended == 0)); then
        DRIFT_ERROR="the answer from the Pi was cut off"
        return 1
    fi
    if ((nodir == 0)) && [[ "${hash_rc}" != "0" ]]; then
        DRIFT_ERROR="the Pi could not read every file in ${DRIFT_SOURCE_DIR}"
        return 1
    fi
    if ((bad == 1)); then
        DRIFT_ERROR="a file name on the Pi has a character the check cannot handle"
        return 1
    fi
    if ((nodir == 1)); then
        printf 'nodir=1\n' >>"${outdir}/meta"
    fi
    if [[ -f "${outdir}/baseline" ]]; then
        printf 'baseline=1\n' >>"${outdir}/meta"
    fi
    return 0
}

# A value from <outdir>/meta: home, real, nodir or baseline. Fails when the key
# is not there.
drift_meta() {
    local outdir="$1" key="$2" line
    while IFS= read -r line; do
        if [[ "${line}" == "${key}="* ]]; then
            printf '%s\n' "${line#"${key}="}"
            return 0
        fi
    done <"${outdir}/meta"
    return 1
}

# Compares the repository's files with the Pi's. The first two arguments are
# checksum lists ("<sha256>  <path>"); the third is the Pi's last push record
# and may be missing or empty. Prints "<class><TAB><path>" lines, sorted.
drift_classify() {
    local desired="$1" current="$2" baseline="${3:-}" has_baseline=0 result
    if [[ -n "${baseline}" && -f "${baseline}" ]]; then
        has_baseline=1
    else
        baseline="/dev/null"
    fi
    result=$(awk -v has_baseline="${has_baseline}" '
        function entry(line,    hash) {
            if (length(line) < 67) return 0
            hash = substr(line, 1, 64)
            if (hash !~ /^[0-9a-f]+$/) return 0
            e_hash = hash
            e_path = substr(line, 67)
            return 1
        }
        src == "D" { if (entry($0)) want[e_path] = e_hash; next }
        src == "C" { if (entry($0)) have[e_path] = e_hash; next }
        src == "B" { if (entry($0)) base[e_path] = e_hash; next }
        END {
            for (p in want) {
                if (!(p in have)) {
                    print "missing\t" p
                } else if (have[p] == want[p]) {
                    print "same\t" p
                } else if (has_baseline != 1) {
                    print "differs\t" p
                } else if ((p in base) && base[p] == have[p]) {
                    print "behind\t" p
                } else {
                    print "pi-changed\t" p
                }
            }
            for (p in have) {
                if (p in want) continue
                if (has_baseline == 1 && (p in base) && base[p] == have[p]) {
                    print "retired\t" p
                } else {
                    print "pi-only\t" p
                }
            }
        }
    ' src=D "${desired}" src=C "${current}" src=B "${baseline}") || return 1
    if [[ -n "${result}" ]]; then
        printf '%s\n' "${result}" | LC_ALL=C sort
    fi
}

# True for the classes that stop a push until somebody has looked at them
drift_class_blocks() {
    case "$1" in
        pi-changed | differs | pi-only) return 0 ;;
        *) return 1 ;;
    esac
}

# A short phrase for a class
drift_class_label() {
    case "$1" in
        same) echo "identical to the repo" ;;
        behind) echo "older than the repo (the repo changed since the last push)" ;;
        missing) echo "not on the Pi yet" ;;
        retired) echo "no longer in the repo (unchanged since the last push)" ;;
        pi-changed) echo "changed on the Pi since the last push" ;;
        differs) echo "different from the repo (no push record says which side is newer)" ;;
        pi-only) echo "only on the Pi" ;;
        *) echo "$1" ;;
    esac
}

# How many files have a class in a classified list
drift_count() {
    awk -F'\t' -v class="$1" '$1 == class {n++} END {print n + 0}' "$2"
}

# The paths that have a class, one per line
drift_paths() {
    awk -F'\t' -v class="$1" '$1 == class {print substr($0, length(class) + 2)}' "$2"
}

# How many files are in a class that blocks a push
drift_blocking_count() {
    awk -F'\t' '$1 == "pi-changed" || $1 == "differs" || $1 == "pi-only" {n++} END {print n + 0}' "$1"
}

# True when every file is identical on both sides
drift_in_sync() {
    local differing
    differing=$(awk -F'\t' '$1 != "same" {n++} END {print n + 0}' "$1")
    [[ "${differing}" -eq 0 ]]
}

# One "<kind>|<text>" line per class that has files, blocking classes first.
# kind is "block" for a class that stops a push, "note" for the others and
# "same" for identical files. The text is "<count> <label>: <names>"; at most
# <max> names are listed (default 12).
drift_report_lines() {
    local file="$1" max="${2:-12}" class count kind names label i
    local -a paths=()
    for class in "${DRIFT_CLASS_ORDER[@]}"; do
        count=$(drift_count "${class}" "${file}")
        if ((count == 0)); then
            continue
        fi
        label=$(drift_class_label "${class}")
        if [[ "${class}" == "same" ]]; then
            printf 'same|%s %s\n' "${count}" "${label}"
            continue
        fi
        kind="note"
        if drift_class_blocks "${class}"; then
            kind="block"
        fi
        mapfile -t paths < <(drift_paths "${class}" "${file}" || true)
        names=""
        for ((i = 0; i < ${#paths[@]} && i < max; i++)); do
            names+="${names:+, }${paths[i]}"
        done
        if ((${#paths[@]} > max)); then
            names+=" (+$((${#paths[@]} - max)) more)"
        fi
        printf '%s|%s %s: %s\n' "${kind}" "${count}" "${label}" "${names}"
    done
}

# Whether a path is in the Pi's current list
drift_current_has() {
    awk -v wanted="$2" 'substr($0, 67) == wanted {found = 1} END {exit !found}' "$1/current"
}

# Refuses a Pi directory that must not be mirrored with --delete: the Pi
# user's home directory, one of its parents, or a directory that has files but
# no setup.sh and so does not look like the Death Star scripts. Prints the
# reason and fails when the directory is unsafe. Needs a drift_collect result.
drift_dir_problem() {
    local outdir="$1" home="" real=""
    if drift_meta "${outdir}" nodir >/dev/null; then
        return 0
    fi
    real=$(drift_meta "${outdir}" real || true)
    home=$(drift_meta "${outdir}" home || true)
    real="${real%/}/"
    if [[ "${real}" == "/" ]] || { [[ -n "${home}" ]] && [[ "${home%/}/" == "${real}"* ]]; }; then
        echo "the Pi directory is the home directory, one of its parents or /"
        return 1
    fi
    if [[ -s "${outdir}/current" ]] && ! drift_current_has "${outdir}" "setup.sh"; then
        echo "the Pi directory has files but no setup.sh, so it does not look like the Death Star scripts"
        return 1
    fi
    return 0
}

# Reads the repository and the Pi and classifies every file. Needs a work
# directory path that may not exist yet. Extra arguments are ssh options.
# Returns 0 and fills the work directory, or returns 2 (cannot check) with the
# reason in DRIFT_ERROR.
drift_collect() {
    local root="$1" target="$2" remote_dir="$3" outdir="$4" detail=""
    shift 4
    DRIFT_ERROR=""
    if ! mkdir -p "${outdir}"; then
        DRIFT_ERROR="could not create a work directory"
        return 2
    fi
    if ! drift_local_manifest "${root}" >"${outdir}/desired"; then
        DRIFT_ERROR="could not list the files of this repository"
        return 2
    fi
    if ! drift_remote_snapshot "${target}" "${remote_dir}" "$@" >"${outdir}/raw" 2>"${outdir}/ssh-errors"; then
        detail=$(tail -n 1 "${outdir}/ssh-errors" 2>/dev/null || true)
        DRIFT_ERROR="could not read the files on the Pi over SSH${detail:+ (${detail})}"
        return 2
    fi
    if ! drift_snapshot_parse "${outdir}/raw" "${outdir}"; then
        return 2
    fi
    if ! drift_classify "${outdir}/desired" "${outdir}/current" "${outdir}/baseline" >"${outdir}/classified"; then
        DRIFT_ERROR="could not compare the two file lists"
        return 2
    fi
    return 0
}

# Records what was pushed: uploads MANIFEST.sha256 (header plus the desired
# list of a drift_collect run) to the Pi's script directory. The file is
# written under a temporary name and renamed, so a cut connection never
# leaves a half-written record. Extra arguments are ssh options.
drift_write_manifest() {
    local root="$1" outdir="$2" target="$3" remote_dir="$4" dir_re='^/[A-Za-z0-9._/@+=-]+$'
    local manifest="${outdir}/manifest" dest
    shift 4
    if [[ ! "${remote_dir}" =~ ${dir_re} ]]; then
        return 2
    fi
    dest="${remote_dir%/}/${DRIFT_MANIFEST_NAME}"
    {
        drift_manifest_header "${root}"
        cat "${outdir}/desired"
    } >"${manifest}" || return 1
    # shellcheck disable=SC2029  # the paths are expanded here on purpose
    ssh "$@" "${target}" "cat > ${dest}.tmp && mv ${dest}.tmp ${dest}" <"${manifest}"
}
