#!/usr/bin/env bash
set -euo pipefail
unset CDPATH
ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
SCRIPT="${SHIELD_SCRIPT:-$ROOT/prompt-shielder.sh}"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/prompt-shielder-tests.XXXXXX")"
trap 'chmod -R u+w "$TMP"; rm -rf "$TMP"' EXIT
FAILED=0
PASSED=0
ORIGINAL_PATH="$PATH"
BASH_BIN="$(command -v bash)"

# A private PATH exercises each backend without invoking the other by accident.
make_bin() {
    local dest="$1" hidden="$2" name tool
    mkdir -p "$dest"
    for name in bash env dirname basename date mkdir stat mktemp mv rm awk sort cat sleep shasum sha256sum jq python3; do
        case " $hidden " in *" $name "*) continue ;; esac
        tool="$(PATH="$ORIGINAL_PATH" command -v "$name" || true)"
        if [[ -n "$tool" ]]; then ln -s "$tool" "$dest/$name"; fi
    done
}
make_bin "$TMP/neither" 'jq python3'
make_bin "$TMP/nohash" 'shasum sha256sum jq python3'

run() {
    local label="$1" expected="$2" fragment="$3" rc=0
    shift 3
    (cd "$PROJECT" && env -u PROMPT_SHIELDER_ROOT -u INTEGRITY_ROOT -u PROMPT_SHIELDER_STATE_DIR \
        PATH="$BIN" "$@") >"$TMP/out" 2>"$TMP/err" || rc=$?
    local matched=false
    if [[ "$expected" == 3 ]]; then
        if grep -Fq 'ERROR:' "$TMP/err" && grep -Fq -- "$fragment" "$TMP/err"; then matched=true; fi
    elif [[ -z "$fragment" ]] || grep -Fq -- "$fragment" "$TMP/out" "$TMP/err"; then matched=true; fi
    if [[ "$rc" == "$expected" && "$matched" == true ]]; then
        printf 'PASS [%s] %s (exit %s)\n' "$BACKEND" "$label" "$rc"
        PASSED=$((PASSED + 1))
    else
        printf 'FAIL [%s] %s (exit %s, expected %s; fragment: %s)\n' "$BACKEND" "$label" "$rc" "$expected" "$fragment"
        cat "$TMP/out" "$TMP/err"
        FAILED=$((FAILED + 1))
    fi
}
assert() {
    local label="$1"
    shift
    if "$@"; then
        printf 'PASS [%s] %s\n' "$BACKEND" "$label"
        PASSED=$((PASSED + 1))
    else
        printf 'FAIL [%s] %s\n' "$BACKEND" "$label"
        FAILED=$((FAILED + 1))
    fi
}
fresh() {
    N=$((N + 1))
    PROJECT="$TMP/$BACKEND-$N"
    mkdir "$PROJECT"
    printf 'rules\n' >"$PROJECT/rules.md"
    printf 'other\n' >"$PROJECT/other.md"
    printf '{"monitored_files":["rules.md"]}\n' >"$PROJECT/config.json"
    BASELINE="$PROJECT/.prompt-shielder/baseline.json"
}
good() {
    fresh
    run 'setup init' 0 'Baseline initialized' "$BASH_BIN" "$SCRIPT" --init --config config.json
}
snapshot() { cp "$BASELINE" "$TMP/saved"; }
unchanged() { assert 'baseline unchanged' cmp -s "$BASELINE" "$TMP/saved"; }
no_temps() {
    local file
    for file in "$PROJECT/.prompt-shielder"/* "$PROJECT/.prompt-shielder"/.[!.]* "$PROJECT/.prompt-shielder"/..?*; do
        [[ -e "$file" || -L "$file" ]] || continue
        case "$file" in */baseline.json|*/logs) ;; *) return 1 ;; esac
    done
}

for BACKEND in python3 jq; do
    if ! command -v "$BACKEND" >/dev/null 2>&1; then
        printf 'SKIP [%s] backend is not installed\n' "$BACKEND"
        continue
    fi
    if [[ "$BACKEND" == python3 ]]; then HIDDEN=jq; else HIDDEN=python3; fi
    BIN="$TMP/$BACKEND-bin"
    make_bin "$BIN" "$HIDDEN"
    N=0
    START_PASSED=$PASSED
    START_FAILED=$FAILED
    good
    run 'clean' 0 'All 1 file(s)' "$BASH_BIN" "$SCRIPT" verify
    # shellcheck disable=SC2016 # Positional arguments expand in the child shell.
    assert 'redirected output has no escapes' bash -c '! LC_ALL=C grep -q "$(printf "\033")" "$1" "$2"' _ "$TMP/out" "$TMP/err"
    printf 'edited\n' >"$PROJECT/rules.md"
    run 'modified' 1 'MISMATCH' "$BASH_BIN" "$SCRIPT" verify
    run 'modified list' 1 'MODIFIED' "$BASH_BIN" "$SCRIPT" --list
    mv "$PROJECT/rules.md" "$PROJECT/moved.md"
    run 'missing' 1 'MISSING' "$BASH_BIN" "$SCRIPT" verify
    good
    printf '{"monitored_files":["rules.md","other.md"]}' >"$PROJECT/two.json"
    run 'untracked via config' 1 'UNTRACKED' "$BASH_BIN" "$SCRIPT" verify --config two.json
    fresh
    run 'A bare init' 3 '--config' "$BASH_BIN" "$SCRIPT" --init
    assert 'A no baseline written' test ! -e "$BASELINE"
    mkdir -p "$PROJECT/.prompt-shielder"
    printf 'garbage\n' >"$BASELINE"
    run 'B garbage baseline' 3 'invalid baseline' "$BASH_BIN" "$SCRIPT" verify
    printf '{"files":{}}' >"$BASELINE"
    run 'C empty baseline' 3 'selected' "$BASH_BIN" "$SCRIPT" verify
    run 'C empty list' 3 'selected' "$BASH_BIN" "$SCRIPT" --list
    good
    if [[ "$(id -u)" != 0 ]]; then
        chmod 000 "$PROJECT/rules.md"
        run 'E unreadable' 3 'Cannot read or hash watched file' "$BASH_BIN" "$SCRIPT" verify
        chmod 600 "$PROJECT/rules.md"
    else printf 'SKIP [%s] E unreadable: root bypasses permissions\n' "$BACKEND"; fi
    snapshot
    run 'F-F mistyped config' 3 'Cannot read config' "$BASH_BIN" "$SCRIPT" --init --config typo.json
    unchanged
    assert 'F-F mistyped config leaves no temps' no_temps
    good
    snapshot
    printf '{broken' >"$PROJECT/bad.json"
    run 'F-F malformed config' 3 'Cannot read config' "$BASH_BIN" "$SCRIPT" --init --config bad.json
    unchanged
    assert 'F-F malformed config leaves no temps' no_temps
    good
    if [[ "$(id -u)" != 0 ]]; then
        printf '{"monitored_files":["other.md","rules.md"]}' >"$PROJECT/two.json"
        snapshot
        chmod 000 "$PROJECT/rules.md"
        run 'F-G unreadable re-init' 3 'Not an existing readable regular file' "$BASH_BIN" "$SCRIPT" --init --config two.json
        chmod 600 "$PROJECT/rules.md"
        unchanged
        assert 'failed writer leaves no temps' no_temps
    else printf 'SKIP [%s] F-G unreadable: root bypasses permissions\n' "$BACKEND"; fi
    good
    snapshot
    printf '{"monitored_files":["rules.md","absent.md"]}' >"$PROJECT/shrink.json"
    run 'A shrink re-init' 3 'Not an existing readable regular file' "$BASH_BIN" "$SCRIPT" --init --config shrink.json
    unchanged
    assert 'A shrink re-init leaves no temps' no_temps
    good
    run 'F-H no JSON backend' 3 'require jq or python3' env PATH="$TMP/neither" "$BASH_BIN" "$SCRIPT" verify
    run 'F-I missing verify config' 3 'Cannot read config' "$BASH_BIN" "$SCRIPT" verify --config typo.json
    run 'setup add' 0 'Added' "$BASH_BIN" "$SCRIPT" --add other.md
    printf 'tampered\n' >"$PROJECT/other.md"
    run 'F-J baseline-only tamper' 1 'MISMATCH' "$BASH_BIN" "$SCRIPT" verify --config config.json
    run 'F-J list union' 1 'MODIFIED' "$BASH_BIN" "$SCRIPT" --list --config config.json
    good
    cp -R "$PROJECT" "$PROJECT-copy"
    PROJECT="$PROJECT-copy"
    run 'F-K copied root' 3 'baseline belongs to' "$BASH_BIN" "$SCRIPT" verify
    BASELINE="$PROJECT/.prompt-shielder/baseline.json"
    snapshot
    run 'copied root list' 3 'baseline belongs to' "$BASH_BIN" "$SCRIPT" --list
    for COMMAND in --add --update --remove; do
        run "copied root $COMMAND" 3 'baseline belongs to' "$BASH_BIN" "$SCRIPT" "$COMMAND" rules.md
        unchanged
        assert 'baseline belongs to leaves no temps' no_temps
    done
    good
    mkdir "$PROJECT/real"
    printf 'linked\n' >"$PROJECT/real/link.md"
    ln -s real "$PROJECT/docs"
    printf '{"monitored_files":["docs/link.md"]}' >"$PROJECT/link.json"
    run 'F-L init symlink folder' 0 'Baseline initialized' "$BASH_BIN" "$SCRIPT" --init --config link.json
    printf 'edited\n' >"$PROJECT/real/link.md"
    run 'F-L update symlink folder' 0 'updated' "$BASH_BIN" "$SCRIPT" --update docs/link.md
    run 'F-L verify one key' 0 'All 1 file(s)' "$BASH_BIN" "$SCRIPT" verify
    good
    printf '{"monitored_files":["~/rules.md"]}' >"$PROJECT/home.json"
    run 'F-M home expansion' 0 'Baseline initialized' env HOME="$PROJECT" "$BASH_BIN" "$SCRIPT" --init --config home.json
    run 'F-M verify' 0 'All 1 file(s)' "$BASH_BIN" "$SCRIPT" verify
    mkdir "$PROJECT/folder"
    printf '{"monitored_files":["folder"]}' >"$PROJECT/folder.json"
    snapshot
    run 'F-N folder init' 3 'Not an existing readable regular file' "$BASH_BIN" "$SCRIPT" --init --config folder.json
    unchanged
    assert 'F-N folder init leaves no temps' no_temps
    good
    if [[ "$(id -u)" != 0 ]]; then
        chmod -R a-w "$PROJECT/.prompt-shielder"
        run 'F-O read-only state' 0 'WARN' "$BASH_BIN" "$SCRIPT" verify
        assert 'F-O still verifies' grep -Fq 'All 1 file(s)' "$TMP/out"
        chmod -R u+w "$PROJECT/.prompt-shielder"
    else printf 'SKIP [%s] F-O read-only: root bypasses permissions\n' "$BACKEND"; fi
    for COMMAND in --add --update --remove; do
        good
        printf 'garbage' >"$BASELINE"
        snapshot
        run "F-P garbage $COMMAND" 3 'invalid baseline' "$BASH_BIN" "$SCRIPT" "$COMMAND" other.md
        unchanged
        assert 'invalid baseline leaves no temps' no_temps
        assert "F-P no temp files $COMMAND" no_temps
    done
    good
    snapshot
    run 'update untracked' 3 'not tracked; use --add' "$BASH_BIN" "$SCRIPT" --update other.md
    unchanged
    assert 'update untracked leaves no temps' no_temps
    run 'remove untracked' 3 'not tracked; nothing removed' "$BASH_BIN" "$SCRIPT" --remove other.md
    unchanged
    assert 'remove untracked leaves no temps' no_temps
    run 'add tracked no-op' 0 'already tracked' "$BASH_BIN" "$SCRIPT" --add rules.md
    unchanged
    assert 'add tracked no-op leaves no temps' no_temps
    run 'remove last' 0 'Removed' "$BASH_BIN" "$SCRIPT" --remove rules.md
    run 'verify after last removed' 3 'selected' "$BASH_BIN" "$SCRIPT" verify
    run 'two commands' 3 'only one command' "$BASH_BIN" "$SCRIPT" --init --list
    run 'config with add' 3 '--config applies only' "$BASH_BIN" "$SCRIPT" --config config.json --add other.md
    fresh
    run 'external state init' 0 'Baseline initialized' env PROMPT_SHIELDER_STATE_DIR="$PROJECT-state" "$BASH_BIN" "$SCRIPT" --init --config config.json
    run 'external state verify' 0 'All 1 file(s)' env PROMPT_SHIELDER_STATE_DIR="$PROJECT-state" "$BASH_BIN" "$SCRIPT" verify
    assert 'external state leaves project clean' test ! -e "$PROJECT/.prompt-shielder"
    run 'help without hash tools or JSON' 0 'Exit codes:' env PATH="$TMP/nohash" "$BASH_BIN" "$SCRIPT" --help
    good
    # Remove only the optional root field, using the backend currently under test.
    if [[ "$BACKEND" == jq ]]; then
        jq 'del(.root)' "$BASELINE" >"$TMP/legacy"
    else
        python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); d.pop("root",None); print(json.dumps(d))' "$BASELINE" >"$TMP/legacy"
    fi
    mv "$TMP/legacy" "$BASELINE"
    snapshot
    run 'legacy baseline without root' 0 'All 1 file(s)' "$BASH_BIN" "$SCRIPT" verify
    assert 'legacy verify warns on stderr' grep -Fq 'WARN: baseline has no root (made by an older version); run --init --config FILE once to record it.' "$TMP/err"
    unchanged
    assert 'legacy verify warns on stderr leaves no temps' no_temps
    cp -R "$PROJECT" "$PROJECT-legacy-copy"
    LEGACY_ORIGINAL="$PROJECT"
    PROJECT="$PROJECT-legacy-copy"
    printf 'tampered copy\n' >"$PROJECT/rules.md"
    run 'V12 copied legacy warns' 0 'WARN: baseline has no root' "$BASH_BIN" "$SCRIPT" verify
    assert 'V12 copy reads original key' grep -Fq 'All 1 file(s)' "$TMP/out"
    PROJECT="$LEGACY_ORIGINAL"
    for COMMAND in --list --add --update --remove; do
        case "$COMMAND" in --list) set -- "$COMMAND" ;; --add) set -- "$COMMAND" other.md ;; *) set -- "$COMMAND" rules.md ;; esac
        run "legacy $COMMAND" 0 'WARN: baseline has no root' "$BASH_BIN" "$SCRIPT" "$@"
        assert "legacy $COMMAND warns on stderr" grep -Fq 'WARN: baseline has no root' "$TMP/err"
        assert "legacy $COMMAND keeps root absent" python3 -I -c 'import json,sys; assert "root" not in json.load(open(sys.argv[1]))' "$BASELINE"
    done
    run 'legacy init replaces without warning' 0 'Baseline initialized' "$BASH_BIN" "$SCRIPT" --init --config config.json
    assert 'init has no legacy warning' test ! -s "$TMP/err"
    fresh
    for COMMAND in verify --list --update --remove; do
        case "$COMMAND" in --update|--remove) set -- "$COMMAND" rules.md ;; *) set -- "$COMMAND" ;; esac
        run "no baseline $COMMAND" 2 'No baseline' "$BASH_BIN" "$SCRIPT" "$@"
    done
    run 'first add' 0 'Added' "$BASH_BIN" "$SCRIPT" --add rules.md
    run 'first add verify' 0 'All 1 file(s)' "$BASH_BIN" "$SCRIPT" verify
    cp -R "$PROJECT" "$PROJECT-copy"
    PROJECT="$PROJECT-copy"
    run 'first add records root' 3 'baseline belongs to' "$BASH_BIN" "$SCRIPT" verify
    good
    for JSON in '[]' '{}' '{"monitored_files":[]}' '{"monitored_files":[""]}' '{"monitored_files":["  "]}' '{"monitored_files":[4]}' '{"monitored_files":"rules.md"}' '{} {}'; do
        printf '%s' "$JSON" >"$PROJECT/bad.json"
        snapshot
        run "invalid config $JSON" 3 'Cannot read config' "$BASH_BIN" "$SCRIPT" --init --config bad.json
        unchanged
        assert 'Cannot read config leaves no temps' no_temps
    done
    for JSON in '[]' '{}' '{"files":[]}' '{"files":null}' '{} {}'; do
        printf '%s' "$JSON" >"$BASELINE"
        run "invalid baseline $JSON" 3 'invalid baseline' "$BASH_BIN" "$SCRIPT" verify
    done
    good
    mkdir "$PROJECT/folder"
    snapshot
    run 'add folder' 3 'Not an existing readable regular file' "$BASH_BIN" "$SCRIPT" --add folder
    unchanged
    assert 'add folder leaves no temps' no_temps
    if [[ "$(id -u)" != 0 ]]; then
        chmod 000 "$PROJECT/other.md"
        run 'add unreadable' 3 'Not an existing readable regular file' "$BASH_BIN" "$SCRIPT" --add other.md
        unchanged
        assert 'add unreadable leaves no temps' no_temps
        chmod 600 "$PROJECT/other.md"
        chmod -R a-w "$PROJECT/.prompt-shielder"
        run 'failed baseline write' 3 'Cannot create baseline temp' "$BASH_BIN" "$SCRIPT" --update rules.md
        unchanged
        assert 'failed baseline write leaves no temps' no_temps
        assert 'failed write leaves no temp files' no_temps
        chmod -R u+w "$PROJECT/.prompt-shielder"
    fi
    good
    printf '{"monitored_files":["other.md"]}' >"$PROJECT/replacement.json"
    run 'valid re-init replaces baseline' 0 'Baseline initialized: 1' "$BASH_BIN" "$SCRIPT" --init --config replacement.json
    printf 'changed old entry\n' >"$PROJECT/rules.md"
    run 'valid replacement verifies' 0 'All 1 file(s)' "$BASH_BIN" "$SCRIPT" verify
    ERROR_BIN="$TMP/$BACKEND-failed-date"
    make_bin "$ERROR_BIN" "$HIDDEN date"
    printf '#!%s\nexit 5\n' "$BASH_BIN" >"$ERROR_BIN/date"
    chmod +x "$ERROR_BIN/date"
    run 'unplanned tool status maps to 3' 3 'ERROR: could not complete operation' env PATH="$ERROR_BIN" "$BASH_BIN" "$SCRIPT" verify
    fresh
    mkdir -p "$PROJECT/local" "$PROJECT/foreign/local"
    printf 'local\n' >"$PROJECT/local/rules.md"
    run 'F-R absolute root init' 0 'Added' env CDPATH="$PROJECT/foreign" PROMPT_SHIELDER_ROOT="$PROJECT/local" "$BASH_BIN" "$SCRIPT" --add local/rules.md
    run 'F-R relative root verify' 0 'All 1 file(s)' env CDPATH="$PROJECT/foreign" PROMPT_SHIELDER_ROOT=local "$BASH_BIN" "$SCRIPT" verify

    good
    mkdir "$PROJECT/shared"
    printf 'approved\n' >"$PROJECT/shared/CLAUDE.md"
    ln -s shared "$PROJECT/.claude"
    printf '{"monitored_files":[".claude/CLAUDE.md"]}' >"$PROJECT/link.json"
    run 'V1 init watched symlink' 0 'Baseline initialized' "$BASH_BIN" "$SCRIPT" --init --config link.json
    rm "$PROJECT/.claude"
    mkdir "$PROJECT/.claude"
    printf 'replacement\n' >"$PROJECT/.claude/CLAUDE.md"
    run 'V1 swapped folder' 1 'MISMATCH' "$BASH_BIN" "$SCRIPT" verify

    if [[ "$BACKEND" == python3 ]]; then
        good
        mkdir "$PROJECT/work"
        printf 'raise SystemExit(9)\n' >"$PROJECT/json.py"
        printf 'raise SystemExit(9)\n' >"$PROJECT/work/json.py"
        run 'V2 isolated root clean' 0 'All 1 file(s)' "$BASH_BIN" "$SCRIPT" verify
        WATCH_ROOT="$PROJECT"
        PROJECT="$WATCH_ROOT/work"
        run 'V2 isolated clean imports' 0 'All 1 file(s)' env PROMPT_SHIELDER_ROOT="$WATCH_ROOT" PYTHONPATH="$WATCH_ROOT" "$BASH_BIN" "$SCRIPT" verify
        printf 'changed\n' >"$WATCH_ROOT/rules.md"
        run 'V2 isolated tampered imports' 1 'MISMATCH' env PROMPT_SHIELDER_ROOT="$WATCH_ROOT" PYTHONPATH="$WATCH_ROOT" "$BASH_BIN" "$SCRIPT" verify
        PROJECT="$WATCH_ROOT"
        run 'V2 isolated root tampered' 1 'MISMATCH' "$BASH_BIN" "$SCRIPT" verify
    fi

    for COMMAND in --init --add --update --remove; do
        good
        case "$COMMAND" in
            --init) printf '{"monitored_files":["other.md"]}' >"$PROJECT/replace.json"; set -- --init --config replace.json ;;
            --add) set -- --add other.md ;;
            --update) printf 'changed\n' >"$PROJECT/rules.md"; set -- --update rules.md ;;
            --remove) set -- --remove rules.md ;;
        esac
        # shellcheck disable=SC2016 # Close stdout only in the child.
        run "V3 committed $COMMAND closed stdout" 0 '' "$BASH_BIN" -c 'exec "$@" >&-' _ "$BASH_BIN" "$SCRIPT" "$@"
        assert "V3 $COMMAND committed" python3 -I -c 'import json,sys,hashlib; d=json.load(open(sys.argv[1]))["files"]; root=sys.argv[2]; cmd=sys.argv[3]; key=root+("/other.md" if cmd in ("--init","--add") else "/rules.md"); assert (key not in d) if cmd=="--remove" else d[key]["hash"]==hashlib.sha256(open(key,"rb").read()).hexdigest()' "$BASELINE" "$(cd "$PROJECT" && pwd -P)" "$COMMAND"
    done

    good
    printf 'pipe\n' >"$PROJECT/q.md"
    # shellcheck disable=SC2016 # Capture PIPESTATUS before another command overwrites it.
    run 'W3 committed add broken pipe' 0 '' "$BASH_BIN" -c '
        ( sleep 0.5; "$@" --add q.md ) | true
        exit "${PIPESTATUS[0]}"
    ' _ "$BASH_BIN" "$SCRIPT"
    assert 'W3 broken pipe add committed' python3 -I -c 'import json,sys; assert sys.argv[2]+"/q.md" in json.load(open(sys.argv[1]))["files"]' "$BASELINE" "$(cd "$PROJECT" && pwd -P)"

    for KEY in ' ' relative '/bad\rkey' '/bad\nkey' '/bad\u0000key'; do
        good
        python3 -I -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); k=json.loads("\""+sys.argv[2]+"\""); d["files"][k]=next(iter(d["files"].values())); json.dump(d,open(p,"w"))' "$BASELINE" "$KEY"
        if [[ "$KEY" == ' ' ]]; then printf 'changed\n' >"$PROJECT/ "; fi
        run "V4 invalid baseline key $KEY" 3 'invalid baseline' "$BASH_BIN" "$SCRIPT" verify
    done
    good
    python3 -I -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); next(iter(d["files"].values()))["hash"]="old hash"; json.dump(d,open(p,"w"))' "$BASELINE"
    run 'V4 non-hex string hash' 1 'MISMATCH' "$BASH_BIN" "$SCRIPT" verify
    python3 -I -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); next(iter(d["files"].values()))["hash"]=7; json.dump(d,open(p,"w"))' "$BASELINE"
    run 'V4 non-string hash' 3 'invalid baseline' "$BASH_BIN" "$SCRIPT" verify

    fresh
    printf '{"monitored_files":["rules.md\\u0000"]}' >"$PROJECT/nul.json"
    run 'V5 NUL config' 3 'Cannot read config' "$BASH_BIN" "$SCRIPT" --init --config nul.json
    assert 'V5 no baseline' test ! -e "$BASELINE"
    assert 'V5 no temps' no_temps
    good
    snapshot
    printf '{"monitored_files":["rules.md\\u0000"]}' >"$PROJECT/nul.json"
    run 'V5 NUL preserves baseline' 3 'Cannot read config' "$BASH_BIN" "$SCRIPT" --init --config nul.json
    unchanged
    assert 'V5 no temps on replacement' no_temps

    good
    mkdir "$PROJECT/docs"
    printf 'nested\n' >"$PROJECT/docs/rules.md"
    run 'V6 add nested' 0 'Added' "$BASH_BIN" "$SCRIPT" --add docs/rules.md
    if [[ "$(id -u)" != 0 ]]; then
        chmod 000 "$PROJECT/docs"
        run 'V6 unsearchable parent' 3 'cannot check' "$BASH_BIN" "$SCRIPT" verify
        chmod 700 "$PROJECT/docs"
    else printf 'SKIP [%s] V6 unsearchable parent: root bypasses permissions\n' "$BACKEND"; fi
    mkdir "$PROJECT/sub"
    printf 'nested\n' >"$PROJECT/sub/b.md"
    run 'V7 add nested' 0 'Added' "$BASH_BIN" "$SCRIPT" --add sub/b.md
    printf '{"monitored_files":["sub/b.md"]}' >"$PROJECT/sub.json"
    rm -rf "$PROJECT/sub"
    run 'V7 absent folder verify' 1 'MISSING' "$BASH_BIN" "$SCRIPT" verify
    assert 'V8 missing advice' grep -Fq 'Missing files: restore' "$TMP/out"
    # shellcheck disable=SC2016 # Positional argument expands in the child.
    assert 'V8 missing has no changed advice' bash -c '! grep -Fq "Changed files:" "$1"' _ "$TMP/out"
    run 'V7 absent folder config' 1 'MISSING' "$BASH_BIN" "$SCRIPT" verify --config sub.json
    run 'V7 remove absent folder' 0 'Removed' "$BASH_BIN" "$SCRIPT" --remove sub/b.md
    run 'V7 remaining tracked files' 0 'All 2 file(s)' "$BASH_BIN" "$SCRIPT" verify
    run 'V7 absent untracked config' 1 'UNTRACKED' "$BASH_BIN" "$SCRIPT" verify --config sub.json
    assert 'V8 untracked advice' grep -Fq 'Configured but not approved:' "$TMP/out"
    # shellcheck disable=SC2016 # Positional argument expands in the child.
    assert 'V8 untracked has no changed advice' bash -c '! grep -Fq "Changed files:" "$1"' _ "$TMP/out"
    printf 'changed\n' >"$PROJECT/rules.md"
    run 'V8 mixed findings' 1 'Changed files:' "$BASH_BIN" "$SCRIPT" verify --config sub.json
    assert 'V8 mixed untracked advice' grep -Fq 'Configured but not approved:' "$TMP/out"

    fresh
    printf '\357\273\277{"monitored_files":["rules.md"]}' >"$PROJECT/bom.json"
    run 'V11 BOM config' 0 'Baseline initialized' "$BASH_BIN" "$SCRIPT" --init --config bom.json
    run 'V11 setup baseline' 0 'Baseline initialized' "$BASH_BIN" "$SCRIPT" --init --config config.json
    { printf '\357\273\277'; cat "$BASELINE"; } >"$TMP/bom"
    mv "$TMP/bom" "$BASELINE"
    run 'V11 BOM baseline verify' 0 'All 1 file(s)' "$BASH_BIN" "$SCRIPT" verify
    run 'V11 BOM baseline writer' 0 'updated' "$BASH_BIN" "$SCRIPT" --update rules.md

    good
    printf 'garbage' >"$BASELINE"
    run 'V9 init over garbage' 0 'Baseline initialized' "$BASH_BIN" "$SCRIPT" --init --config config.json
    run 'V9 replacement valid' 0 'All 1 file(s)' "$BASH_BIN" "$SCRIPT" verify
    fresh
    run 'V9 unusable TMPDIR init' 0 'Baseline initialized' env TMPDIR=/nonexistent "$BASH_BIN" "$SCRIPT" --init --config config.json
    if command -v sha256sum >/dev/null 2>&1; then
        SHA_BIN="$TMP/$BACKEND-sha256sum"
        make_bin "$SHA_BIN" "$HIDDEN shasum"
        fresh
        run 'V9 sha256sum init' 0 'Baseline initialized' env PATH="$SHA_BIN" "$BASH_BIN" "$SCRIPT" --init --config config.json
        run 'V9 sha256sum clean' 0 'All 1 file(s)' env PATH="$SHA_BIN" "$BASH_BIN" "$SCRIPT" verify
        printf 'changed\n' >"$PROJECT/rules.md"
        run 'V9 sha256sum modified' 1 'MISMATCH' env PATH="$SHA_BIN" "$BASH_BIN" "$SCRIPT" verify
    else printf 'SKIP [%s] sha256sum is not installed\n' "$BACKEND"; fi
    for TOOL in mkdir mktemp mv; do
        good
        snapshot
        FAIL_BIN="$TMP/$BACKEND-failed-$TOOL"
        make_bin "$FAIL_BIN" "$HIDDEN $TOOL"
        printf '#!%s\nprintf "injected tool failure\\n" >&2\nexit 1\n' "$BASH_BIN" >"$FAIL_BIN/$TOOL"
        chmod +x "$FAIL_BIN/$TOOL"
        case "$TOOL" in
            mkdir) REASON='Cannot create state folder' ;;
            mktemp) REASON='Cannot create baseline temp file' ;;
            mv) REASON='Cannot stage baseline entry' ;;
        esac
        run "V20 failed $TOOL" 3 "$REASON" env PATH="$FAIL_BIN" "$BASH_BIN" "$SCRIPT" --add other.md
        assert "V20 $TOOL one stderr line" test "$(wc -l <"$TMP/err" | tr -d ' ')" = 1
        unchanged
        assert "V20 $TOOL no temps" no_temps
    done
    printf 'SUMMARY [%s] %s passed, %s failed\n' "$BACKEND" "$((PASSED - START_PASSED))" "$((FAILED - START_FAILED))"
done
printf 'SUMMARY total: %s passed, %s failed\n' "$PASSED" "$FAILED"
[[ "$FAILED" == 0 ]]
