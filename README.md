# prompt-shielder

<p align="center">
  <img src="assets/cover.webp" alt="prompt-shielder cover" width="800">
</p>

<p align="center">
  <strong>Compare AI agent config files with SHA-256 hashes you approved.</strong><br>
  One bash script. It fails closed: when it can't check, it says so and exits non-zero.
</p>

<p align="center">
  <a href="./LICENSE"><img src="https://img.shields.io/badge/License-MIT-yellow.svg" alt="MIT License"></a>
  <img src="https://img.shields.io/badge/platform-macOS%20%7C%20Linux-blue" alt="Platform">
</p>

---

## Why

Coding agents load instructions and settings from local files: `CLAUDE.md` and `.claude/settings.json` for Claude Code, `AGENTS.md` for Codex CLI, and so on. An agent that can write files and reads untrusted input (a web page, an issue, a tool result) can be steered into editing one of them, and every later session loads the edited version.

prompt-shielder tells you that a file you approved has changed since you approved it. Each run compares the files you list with the SHA-256 hashes you recorded.

## What it can and can't tell you

- It notices that a listed file's bytes differ from the approved hash, that the file is missing, or that a configured file was never approved.
- It can't tell who changed a file, why, or what changed: it stores hashes, not contents. Keep the files in git, or keep a known-good copy, to see the change.
- It checks only when it runs. A check before you start the agent doesn't cover files the agent re-reads during the session.
- Anything that can write the baseline, your home folder, your `PATH` or the script itself can approve a change. Don't let the agent run the write commands (`--init`, `--add`, `--update`, `--remove`), keep the script outside the project, and consider keeping the baseline outside the working folder too (`PROMPT_SHIELDER_STATE_DIR`).
- It watches the files you list, not folders. A new file, such as an `AGENTS.override.md` or a new skill folder, goes unnoticed. For folders, use git: `git status --porcelain -- <folder>` also shows added files.

## Install

```bash
git clone https://github.com/p3nchan/prompt-shielder.git
cd prompt-shielder
less prompt-shielder.sh    # read it before you run it
```

Needs bash, `shasum` or `sha256sum`, `jq` or `python3`, and standard tools (`awk`, `stat`, `mktemp`). CI runs the tests on Linux and on macOS with its built-in bash 3.2.

## Quick start

In your project folder, list files that exist there. This example assumes `CLAUDE.md` and `.claude/settings.json` do (`.prompt-shielder.example.json` in this repo has a longer list):

```bash
cat > .prompt-shielder.json <<'EOF'
{
  "monitored_files": ["CLAUDE.md", ".claude/settings.json"]
}
EOF

/path/to/prompt-shielder.sh --init --config .prompt-shielder.json   # approve the files as they are now
/path/to/prompt-shielder.sh verify --config .prompt-shielder.json    # check them
```

`--init` records every listed file or none. If one is missing, unreadable or a folder, it stops with exit 3 and leaves the previous baseline as it was.

Pass `--config` to `verify` too: then it also reports a listed file that was never approved, as well as every file in the baseline.

Run the check before you start your agent, so it starts only on files you approved:

```bash
/path/to/prompt-shielder.sh verify --config .prompt-shielder.json && claude
```

After a change, `verify` prints (and exits 1):

```
OK /home/user/project/.claude/settings.json
MISMATCH /home/user/project/CLAUDE.md

Changed files:
  1. See what changed: compare with your last known-good copy (for example: git diff -- <file>).
  2. If you made or approved the change: run --update <file>.
  3. If you didn't: treat it as a security incident. Restore the file from a known-good copy
     and review the prompts, inputs and tool output that could have led to the edit.
```

## Commands

| Command | What it does |
|---------|--------------|
| `verify [--config FILE]` | Check the files against the baseline (the default command). With `--config`, it checks the config's files and the baseline's. |
| `--init --config FILE` | Approve every file in the config as it is now. Replaces the baseline. |
| `--add <file>` | Start watching one more file. |
| `--update <file>` | Approve the current version of a watched file, after you checked the change. |
| `--remove <file>` | Stop watching a file. |
| `--list [--config FILE]` | Show each watched file and its status. |
| `--help` | Show usage. |

## Exit codes

| Code | Meaning |
|------|---------|
| `0` | Every checked file matches the baseline. |
| `1` | A file changed, is missing, or is configured but not approved. |
| `2` | No baseline yet. Run `--init --config FILE`. |
| `3` | Could not check: bad arguments, a missing tool, an unreadable file or folder, a broken config or baseline, a baseline made for another project root, or a failed write of the baseline. The reason is on stderr. |

Treat any non-zero exit as a failed check. Versions before 2026-12 exited 1 on errors too; errors now exit 3, and `--list` now exits like `verify` instead of always 0.

## Configuration

A JSON file with a `monitored_files` array of file paths. Relative entries resolve against the project root; an entry starting with `~/` resolves against your home folder. Paths you pass on the command line resolve against the current folder. Paths are kept as written: a symlinked folder isn't resolved to its target, so if the link is replaced, the file the agent now loads is the one checked.

The baseline stores absolute paths and the project root. If you move or copy the project, run `--init` again in the new place; until then, commands there exit 3. Baselines made before 2026-12 don't record the root (the script warns about it): run `--init --config FILE` once after upgrading.

| Variable | Default | Meaning |
|----------|---------|---------|
| `PROMPT_SHIELDER_ROOT` | current folder | Project root. |
| `INTEGRITY_ROOT` | — | Older name for `PROMPT_SHIELDER_ROOT`. |
| `PROMPT_SHIELDER_STATE_DIR` | `<root>/.prompt-shielder` | Where the baseline and the daily logs live. |

## What to watch

Files your agent loads as instructions or that can run commands, and that you change rarely and on purpose. Examples, checked in December 2026 (your agent's docs list the current set):

- Claude Code: `CLAUDE.md`, `.claude/settings.json` (hooks defined there run shell commands), `.mcp.json`, `~/.claude/settings.json`
- Codex CLI: `AGENTS.md`, `~/.codex/config.toml`

Leave out files that change on their own, such as `.claude/settings.local.json` (written when you grant a standing permission), `~/.claude.json`, or an agent's memory files. Each change there asks for another approval, and routine approvals are how a real change slips through.

## Run it on a schedule

```bash
# Hourly. Log to a file you can write, and alert on any non-zero exit.
0 * * * * cd /path/to/project && /path/to/prompt-shielder.sh verify --config .prompt-shielder.json >> "$HOME/prompt-shielder.log" 2>&1 || your-alert-command
```

## Alternatives

- **Files in a git repository.** `git status --porcelain -- <file>` shows that a file changed and `git diff -- <file>` shows what changed. For committed changes, git also records the author and the date. prompt-shielder records only when it noticed a change.
- **A fixed list, nothing to install.**

  ```bash
  sha256sum CLAUDE.md AGENTS.md > approved.sha256   # approve
  sha256sum -c approved.sha256                        # check: non-zero if a file changed or is missing
  ```

  On macOS, use `shasum -a 256 CLAUDE.md AGENTS.md > approved.sha256` and `shasum -a 256 -c approved.sha256`.

  prompt-shielder adds the cross-check between your config and the baseline, approval one file at a time, and the same command on Linux and macOS.

## Background

prompt-shielder came from the integrity check in our own agent setup. The hash-baseline idea follows the "Config File Hash Baseline" section of SlowMist's [OpenClaw Security Practice Guide](https://github.com/slowmist/openclaw-security-practice-guide).

## Contributing

Issues and PRs welcome. Run `bash tests/run.sh` before you send a change; the tests need both `jq` and `python3`. Design principles:

- **Shell only**: bash and standard tools, no daemon.
- **Fail closed**: a check that can't complete exits non-zero with a reason.
- **Focused**: change detection for a short list of files, not a host intrusion detection system.

## License

MIT. See [LICENSE](./LICENSE).
