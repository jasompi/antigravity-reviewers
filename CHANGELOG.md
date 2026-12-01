# Changelog

## 1.2.0

- Fewer tokens and no lost reviews:
  - a built-in tool-call budget per review type (`--budget`, `AGY_REVIEW_BUDGET`);
  - the read-only allow-list passed to agy for each run (`--settings`, merged with the user's permissions);
  - git worktrees work inside agy (`GIT_DIR`/`GIT_WORK_TREE`, the main `.git` readable);
  - large diffs inlined file by file within a whole-prompt cap (`AGY_REVIEW_PROMPT_LIMIT`), the rest read from one
    file;
  - `--previous REVIEW.md` for a follow-up round.
- A `USAGE:` line (tokens, turns, time) from agy's JSON output; denials and failed runs are reported, not printed as
  an empty review. JSON is read with `jq`, else `python3`; without either the script runs as before.
- The default effort is unchanged (`high`).

## 1.1.1

- Fix `agy-review.sh` on macOS's stock bash 3.2.57 (`/bin/bash`, used by `#!/usr/bin/env bash` when Homebrew bash isn't installed). It failed while parsing its arguments, before running agy:
  - `${MODEL,,}: bad substitution`: `${var,,}` (lowercase) is bash 4+. Lowercasing now uses `tr`.
  - `REFS[@]: unbound variable`: bash before 4.4 treats an empty array as unbound under `set -u`. Arrays that can be empty are now expanded as `${arr[@]+"${arr[@]}"}`.
- `--model` is now case-insensitive for full model ids too: `Claude-Opus-5-5-Low` and `Claude-Sonnet-5-5` resolve like their lowercase forms (before, only aliases such as `Opus` did).
- Minimum bash version: 3.2. Behavior and output are otherwise unchanged.
- Tests: `tests/run-tests.sh` now uses the bash that runs it and covers every scope (`--uncommitted`, `--staged`, `--last-commit`, `--range`, `--branch` with and without a base, `--files`, `--context-file`, `--repo`) with and without a mixed-case `--model` and `--ref`, plus documents with an uppercase extension (`.PDF`). New `tests/lint.sh` runs shellcheck and flags bash 4+ features. CI runs both under bash 5, bash 3.2 and macOS's `/bin/bash`.

## 1.1.0

- Document reviews (resume, plan, idea, report, presentation, document) with `--doc` and `--ref`, model aliases (`opus`, `sonnet`, `gemini`, `flash`, `gpt-oss`), and Codex support.
