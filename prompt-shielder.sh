#!/usr/bin/env bash
# prompt-shielder.sh: compare AI agent config files with SHA-256 hashes you approved.
# It notices that a listed file changed since you last approved it. It cannot tell who
# changed it, why, or what changed, and it checks only when it runs.

set -euo pipefail
unset CDPATH
TEMP_FILE=""
NEXT_FILE=""
PLANNED_EXIT=""

finish() {
    PLANNED_EXIT="$1"
    exit "$1"
}
die() {
    printf 'ERROR: %s\n' "$*" >&2
    finish 3
}
# shellcheck disable=SC2329 # Invoked by the EXIT trap.
on_exit() {
    local status=$?
    trap - EXIT
    if [[ -n "$TEMP_FILE" ]]; then rm -f "$TEMP_FILE" || status=3; fi
    if [[ -n "$NEXT_FILE" ]]; then rm -f "$NEXT_FILE" || status=3; fi
    if [[ "$status" != 0 && "$status" != "$PLANNED_EXIT" ]]; then
        printf 'ERROR: could not complete operation (status %s).\n' "$status" >&2
        status=3
    fi
    exit "$status"
}
trap on_exit EXIT

usage() {
    local line
    while IFS= read -r line; do printf '%s\n' "$line"; done <<'HELP'
Usage: prompt-shielder.sh [COMMAND]

Commands:
  --init --config FILE       Approve all listed files; replace the baseline atomically
  verify [--config FILE]     Compare baseline files plus any config entries (default)
  --list [--config FILE]     List the same checked set and its status
  --add FILE                 Approve a new file; already tracked is a no-op
  --update FILE              Re-approve one tracked file after reviewing its change
  --remove FILE              Remove one tracked file
  --help                     Show this help

Config format: {"monitored_files": ["rules.md", "config/settings.json"]}
Entries must be non-blank strings naming readable regular files for init.
Config paths resolve against the root; a leading ~/ expands to HOME.
Command-line paths resolve against the current directory.

Environment:
  PROMPT_SHIELDER_ROOT       Project root (default: current directory)
  INTEGRITY_ROOT             Alias, used when PROMPT_SHIELDER_ROOT is unset or empty
  PROMPT_SHIELDER_STATE_DIR  State and logs (default: <root>/.prompt-shielder)

Exit codes:
  0  Every selected file matched, with at least one checked; or command succeeded
  1  A file changed, is missing, or is configured but untracked
  2  No baseline exists (verify, --list, --update, --remove)
  3  Could not check: invalid arguments, tools, input, root, or failed state write
Treat any non-zero exit as a failed check.

Example (rules.md exists and was reviewed):
  printf '%s\n' '{"monitored_files":["rules.md"]}' > watch.json
  /path/to/prompt-shielder.sh --init --config watch.json
  /path/to/prompt-shielder.sh verify --config watch.json
  /path/to/prompt-shielder.sh --list
HELP
}

COMMAND="verify"
COMMAND_ARG=""
CONFIG_FILE=""
COMMAND_SEEN=false
while (( $# > 0 )); do
    case "$1" in
        --config)
            [[ -z "$CONFIG_FILE" ]] || die "--config specified more than once"
            shift
            [[ -n "${1:-}" ]] || die "--config requires a file path"
            CONFIG_FILE="$1"
            ;;
        verify|--init|--list|--help|--add|--update|--remove)
            [[ "$COMMAND_SEEN" == false ]] || die "Specify only one command"
            COMMAND_SEEN=true
            COMMAND="$1"
            case "$COMMAND" in
                --add|--update|--remove)
                    shift
                    [[ -n "${1:-}" ]] || die "$COMMAND requires a file path"
                    COMMAND_ARG="$1"
                    ;;
            esac
            ;;
        *) die "Unexpected argument: $1. Run --help for usage." ;;
    esac
    shift
done
if [[ -n "$CONFIG_FILE" ]]; then
    case "$COMMAND" in
        --init|verify|--list) ;;
        *) die "--config applies only to --init, verify and --list" ;;
    esac
fi
if [[ "$COMMAND" == --help ]]; then usage; finish 0; fi
[[ "$COMMAND" != --init || -n "$CONFIG_FILE" ]] || die "--init requires --config FILE"

if command -v jq >/dev/null 2>&1; then
    JSON_BACKEND=jq
elif command -v python3 >/dev/null 2>&1; then
    JSON_BACKEND=python3
else
    die "JSON operations require jq or python3"
fi
if command -v shasum >/dev/null 2>&1; then
    HASH_TOOL=shasum
elif command -v sha256sum >/dev/null 2>&1; then
    HASH_TOOL=sha256sum
else
    die "Missing SHA256 tool (need shasum or sha256sum)"
fi
RAW_ROOT="${PROMPT_SHIELDER_ROOT:-${INTEGRITY_ROOT:-$PWD}}"
ROOT="$(cd "$RAW_ROOT" 2>/dev/null && pwd -P)" || die "Cannot resolve project root: $RAW_ROOT"
STATE_DIR="${PROMPT_SHIELDER_STATE_DIR:-$ROOT/.prompt-shielder}"
BASELINE_FILE="$STATE_DIR/baseline.json"
LOG_DIR="$STATE_DIR/logs"
LOG_FILE="$LOG_DIR/check-$(date +%Y-%m-%d).log"
GREEN=""; RED=""; RESET=""
if [[ -t 1 ]]; then GREEN=$'\033[0;32m'; RED=$'\033[0;31m'; RESET=$'\033[0m'; fi

log() {
    if ! (mkdir -p "$LOG_DIR" && printf '%s %s\n' "$(date '+%Y-%m-%dT%H:%M:%S')" "$*" >>"$LOG_FILE") 2>/dev/null; then
        printf 'WARN: cannot write log: %s\n' "$LOG_FILE" >&2
    fi
}

# All lists use one line per path; reject line breaks rather than split a name.
resolve_path() {
    local input="$1" base="$2" parent name ancestor normalized
    case "$input" in *$'\n'*|*$'\r'*) return 3 ;; esac
    case "$input" in /*) ;; *) input="$base/$input" ;; esac
    parent="$(dirname "$input")" || return 3
    name="$(basename "$input")" || return 3
    if normalized="$(cd "$parent" 2>/dev/null && pwd)"; then
        parent="$normalized"
    else
        ancestor="$parent"
        while [[ ! -e "$ancestor" && ! -L "$ancestor" ]]; do
            ancestor="$(dirname "$ancestor")" || return 3
        done
        [[ -d "$ancestor" && -x "$ancestor" ]] || return 3
    fi
    printf '%s/%s\n' "${parent%/}" "$name"
}

parse_config_files() {
    if [[ "$JSON_BACKEND" == jq ]]; then
        jq -ers 'if length == 1 and (.[0] | type == "object") then .[0] else error("expected one object") end
          | .monitored_files
          | if type == "array" and length > 0 then . else error("expected non-empty monitored_files") end
          | if all(.[]; type == "string" and
              (explode | any(. != 32 and . != 9 and . != 13 and . != 10)) and
              (explode | any(. == 0 or . == 10 or . == 13) | not))
            then .[] else error("expected non-blank path strings without line breaks") end' "$CONFIG_FILE"
    else
        python3 -I - "$CONFIG_FILE" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8-sig") as f:
    d = json.load(f)
a = d.get("monitored_files") if isinstance(d, dict) else None
if not isinstance(a, list) or not a or not all(
        isinstance(p, str) and p.strip(" \t\r\n") and not any(c in p for c in "\r\n\0") for p in a):
    raise ValueError("expected non-empty monitored_files of non-blank path strings without line breaks")
print("\n".join(a))
PY
    fi
}
validate_baseline() {
    if [[ "$JSON_BACKEND" == jq ]]; then
        jq -es 'length == 1 and (.[0] | type == "object" and (.files | type == "object")
          and ((has("root") | not) or (.root | type == "string"))
          and (.files | to_entries | all(.[];
            (.key | startswith("/") and
              (explode | any(. == 0 or . == 10 or . == 13) | not)) and
            (.value | type == "object" and (.hash | type == "string")))))' "$BASELINE_FILE" >/dev/null
    else
        python3 -I - "$BASELINE_FILE" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8-sig") as f:
    d = json.load(f)
if not (isinstance(d, dict) and isinstance(d.get("files"), dict)
        and ("root" not in d or isinstance(d["root"], str))
        and all(isinstance(k, str) and k.startswith("/") and not any(c in k for c in "\r\n\0")
                and isinstance(v, dict) and isinstance(v.get("hash"), str)
                for k, v in d["files"].items())):
    raise ValueError("invalid baseline shape or hash entry")
PY
    fi
}
get_baseline_root() {
    if [[ "$JSON_BACKEND" == jq ]]; then
        jq -r 'if has("root") then "root:" + .root else "legacy" end' "$BASELINE_FILE"
    else
        python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1], encoding="utf-8-sig")); print("root:"+d["root"] if "root" in d else "legacy")' "$BASELINE_FILE"
    fi
}
get_baseline_hash() {
    if [[ "$JSON_BACKEND" == jq ]]; then
        jq -r --arg fp "$1" '.files[$fp].hash // ""' "$BASELINE_FILE"
    else
        python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1], encoding="utf-8-sig"))["files"].get(sys.argv[2], {}).get("hash", ""))' "$BASELINE_FILE" "$1"
    fi
}
list_baseline_files() {
    if [[ "$JSON_BACKEND" == jq ]]; then
        jq -r '.files | keys[]' "$BASELINE_FILE"
    else
        python3 -I -c 'import json,sys; print("\n".join(sorted(json.load(open(sys.argv[1], encoding="utf-8-sig"))["files"])))' "$BASELINE_FILE"
    fi
}

compute_hash() {
    local file="$1" result
    [[ -f "$file" && -r "$file" ]] || return 3
    if [[ "$HASH_TOOL" == shasum ]]; then
        result="$(shasum -a 256 <"$file")" || return 3
    else
        result="$(sha256sum <"$file")" || return 3
    fi
    result="${result%% *}"
    [[ ${#result} == 64 && "$result" != *[!a-fA-F0-9]* ]] || return 3
    printf '%s\n' "$result"
}
new_baseline() {
    local now="$1"
    if [[ "$JSON_BACKEND" == jq ]]; then
        jq -n --arg root "$ROOT" --arg ts "$now" '{root: $root, created: $ts, updated: $ts, files: {}}'
    else
        python3 -I -c 'import json,sys; print(json.dumps(dict(root=sys.argv[1], created=sys.argv[2], updated=sys.argv[2], files={} ), indent=2))' "$ROOT" "$now"
    fi
}
write_entry() {
    local action="$1" file="$2" hash="$3" size="$4" now="$5"
    if [[ "$JSON_BACKEND" == jq ]]; then
        jq --arg action "$action" --arg fp "$file" --arg h "$hash" --argjson sz "$size" --arg ts "$now" \
            'if $action == "remove" then del(.files[$fp])
             else .files[$fp] = {hash: $h, size: $sz, recorded: $ts} end | .updated = $ts' "$TEMP_FILE"
    else
        python3 -I - "$TEMP_FILE" "$action" "$file" "$hash" "$size" "$now" <<'PY'
import json, sys
path, action, file, sha, size, now = sys.argv[1:]
with open(path, encoding="utf-8-sig") as f:
    d = json.load(f)
if action == "remove":
    del d["files"][file]
else:
    d["files"][file] = dict(hash=sha, size=int(size), recorded=now)
d["updated"] = now
print(json.dumps(d, indent=2))
PY
    fi
}

CONFIG_FILES=""
if [[ -n "$CONFIG_FILE" ]]; then
    RAW_FILES="$(parse_config_files 2>/dev/null)" || die "Cannot read config or invalid monitored_files: $CONFIG_FILE"
    while IFS= read -r raw; do
        case "$raw" in \~/*) raw="$HOME/${raw#\~/}" ;; esac
        file="$(resolve_path "$raw" "$ROOT")" || die "Cannot resolve config entry: $raw"
        CONFIG_FILES="${CONFIG_FILES}${file}"$'\n'
    done <<<"$RAW_FILES"
fi

HAS_BASELINE=false
if [[ -e "$BASELINE_FILE" || -L "$BASELINE_FILE" ]]; then
    HAS_BASELINE=true
    # Init deliberately replaces even an invalid old baseline after all inputs succeed.
    if [[ "$COMMAND" != --init ]]; then
        validate_baseline 2>/dev/null || die "Cannot read baseline or invalid baseline shape: $BASELINE_FILE"
        BASELINE_ROOT="$(get_baseline_root 2>/dev/null)" || die "Cannot read baseline root"
        if [[ "$BASELINE_ROOT" == legacy ]]; then
            printf 'WARN: baseline has no root (made by an older version); run --init --config FILE once to record it.\n' >&2
        else
            BASELINE_ROOT="${BASELINE_ROOT#root:}"
            [[ "$BASELINE_ROOT" == "$ROOT" ]] || die "baseline belongs to $BASELINE_ROOT"
        fi
    fi
elif [[ "$COMMAND" != --init && "$COMMAND" != --add ]]; then
    printf 'No baseline found. Run --init --config FILE.\n' >&2
    finish 2
fi

case "$COMMAND" in
    verify|--list)
        FILES="$(list_baseline_files 2>/dev/null)" || die "Cannot list baseline files"
        FILES="$(printf '%s\n%s\n' "$FILES" "$CONFIG_FILES" | awk 'length($0) > 0 && !seen[$0]++')" || die "Cannot build checked set"
        [[ -n "$FILES" ]] || die "No files selected for checking"
        total=0
        findings=0
        changed=0; missing=0; untracked=0
        while IFS= read -r file; do
            expected="$(get_baseline_hash "$file" 2>/dev/null)" || die "Cannot read baseline hash: $file"
            resolve_path "$file" "$ROOT" >/dev/null || die "cannot check watched path: $file"
            if [[ -e "$file" && ! -f "$file" ]]; then die "Not a regular file: $file"; fi
            current=""
            if [[ -f "$file" ]]; then
                current="$(compute_hash "$file" 2>/dev/null)" || die "Cannot read or hash watched file: $file"
            fi
            if [[ -z "$expected" ]]; then
                status=UNTRACKED
                untracked=$((untracked + 1))
            elif [[ -z "$current" ]]; then
                status=MISSING
                missing=$((missing + 1))
            elif [[ "$current" != "$expected" ]]; then
                changed=$((changed + 1))
                if [[ "$COMMAND" == --list ]]; then status=MODIFIED; else status=MISMATCH; fi
            else
                status=OK
            fi
            total=$((total + 1))
            if [[ "$status" == OK ]]; then
                printf '%s%s%s %s\n' "$GREEN" "$status" "$RESET" "$file"
            else
                findings=$((findings + 1))
                printf '%s%s%s %s\n' "$RED" "$status" "$RESET" "$file"
            fi
        done <<<"$FILES"
        log "Checked $total file(s); $findings finding(s)."
        if (( findings > 0 )); then
            if (( changed > 0 )); then
                cat <<'ACTIONS'

Changed files:
  1. See what changed: compare with your last known-good copy (for example: git diff -- <file>).
  2. If you made or approved the change: run --update <file>.
  3. If you didn't: treat it as a security incident. Restore the file from a known-good copy
     and review the prompts, inputs and tool output that could have led to the edit.
ACTIONS
            fi
            if (( missing > 0 )); then
                printf '\nMissing files: restore them from a known-good copy, or, if you removed one on purpose, run --remove <file>.\n'
            fi
            if (( untracked > 0 )); then
                printf '\nConfigured but not approved: review each file, then run --add <file>.\n'
            fi
            finish 1
        fi
        printf '%sAll %s file(s) match the approved baseline.%s\n' "$GREEN" "$total" "$RESET"
        finish 0
        ;;
    --init)
        FILES="$(printf '%s' "$CONFIG_FILES" | awk 'length($0) > 0 && !seen[$0]++')" || die "Cannot build init file list"
        ;;
    --add|--update|--remove)
        file="$(resolve_path "$COMMAND_ARG" "$(pwd -P)")" || die "Cannot resolve path: $COMMAND_ARG"
        expected=""
        if [[ "$HAS_BASELINE" == true ]]; then
            expected="$(get_baseline_hash "$file" 2>/dev/null)" || die "Cannot read baseline hash: $file"
        fi
        case "$COMMAND" in
            --add)
                if [[ -n "$expected" ]]; then printf 'File already tracked: %s\n' "$file"; finish 0; fi
                ;;
            --update) [[ -n "$expected" ]] || die "$file: not tracked; use --add" ;;
            --remove) [[ -n "$expected" ]] || die "$file: not tracked; nothing removed" ;;
        esac
        FILES="$file"
        ;;
esac

[[ ! -d "$BASELINE_FILE" ]] || die "Cannot replace baseline directory: $BASELINE_FILE"
mkdir -p "$STATE_DIR" 2>/dev/null || die "Cannot create state folder: $STATE_DIR"
TEMP_FILE="$(mktemp "$STATE_DIR/.baseline.XXXXXX" 2>/dev/null)" || die "Cannot create baseline temp file"
NOW="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
if [[ "$COMMAND" == --init || "$HAS_BASELINE" == false ]]; then
    new_baseline "$NOW" >"$TEMP_FILE" || die "Cannot write new baseline"
else
    cat "$BASELINE_FILE" >"$TEMP_FILE" || die "Cannot copy baseline"
fi
count=0
while IFS= read -r file; do
    [[ -n "$file" ]] || continue
    hash=""
    size=0
    action="set"
    if [[ "$COMMAND" == --remove ]]; then
        action=remove
    else
        hash="$(compute_hash "$file" 2>/dev/null)" || die "Not an existing readable regular file, or cannot hash: $file"
        size="$(stat -f%z "$file" 2>/dev/null || stat -c%s "$file" 2>/dev/null)" || die "Cannot read file size: $file"
    fi
    NEXT_FILE="$(mktemp "$STATE_DIR/.baseline.XXXXXX" 2>/dev/null)" || die "Cannot create baseline temp file"
    write_entry "$action" "$file" "$hash" "$size" "$NOW" >"$NEXT_FILE" || die "Cannot write baseline entry: $file"
    mv -f "$NEXT_FILE" "$TEMP_FILE" 2>/dev/null || die "Cannot stage baseline entry: $file"
    NEXT_FILE=""
    count=$((count + 1))
done <<<"$FILES"
(( count > 0 )) || die "No files selected for baseline"
mv -f "$TEMP_FILE" "$BASELINE_FILE" 2>/dev/null || die "Cannot replace baseline: $BASELINE_FILE"
TEMP_FILE=""
case "$COMMAND" in
    --init) message="Baseline initialized: $count file(s)." ;;
    --add) message="Added to monitoring: $FILES" ;;
    --update) message="Baseline updated: $FILES" ;;
    --remove) message="Removed from monitoring: $FILES" ;;
esac
trap '' PIPE
printf '%s\n' "$message" 2>/dev/null || :
log "$message" || :
finish 0
