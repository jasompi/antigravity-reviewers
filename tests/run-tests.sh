#!/usr/bin/env bash
# Offline tests for scripts/agy-review.sh, using tests/mock-agy instead of agy.
# Usage: tests/run-tests.sh            (tests with the bash running this file)
#        /bin/bash tests/run-tests.sh  (e.g. macOS's stock bash 3.2)
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/../scripts/agy-review.sh"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0
echo "# bash $BASH_VERSION ($BASH)"

# A bin dir with the mock agy plus a fake pdftotext, ahead of the real PATH.
mkdir -p "$T/bin" "$T/tmp" "$T/out" "$T/docs" "$T/nogit"
ln -s "$HERE/mock-agy" "$T/bin/agy"
# `#!/usr/bin/env bash` scripts (agy-review.sh, mock-agy) run with the bash under test.
ln -s "$BASH" "$T/bin/bash"
cat > "$T/bin/pdftotext" <<'SH'
#!/usr/bin/env bash
echo "PDF TEXT of $(basename "$2")" > "${@: -1}"
SH
chmod +x "$T/bin/pdftotext"

# A minimal PATH with no document converters, for the exit-4 / exit-127 tests.
mkdir -p "$T/minbin"
for t in bash env git sed grep awk cat cp mktemp rm mkdir date tr basename dirname readlink wc find sort tail head file; do
  p="$(command -v "$t")" && ln -s "$p" "$T/minbin/$t"
done
rm -f "$T/minbin/bash"; ln -s "$BASH" "$T/minbin/bash"

export TMPDIR="$T/tmp" AGY_REVIEW_OUT_DIR="$T/out"
# Never read the real agy settings (its model and effort would change the results).
export AGY_SETTINGS_FILE="$T/no-agy-settings.json"
unset AGY_REVIEW_EFFORT AGY_REVIEW_MODEL
export MOCK_AGY_LOG="$T/args" MOCK_AGY_PROMPT="$T/prompt" MOCK_AGY_COUNT="$T/models-calls"

printf '# Jane Doe\n\nEngineer.\n' > "$T/docs/resume.md"
printf 'Senior engineer, Go, Kubernetes.\n' > "$T/docs/jd.md"
printf 'fake pdf bytes\n' > "$T/docs/report.pdf"
printf 'PK\003\004 fake docx\000\001' > "$T/docs/deck.docx"
: > "$T/docs/empty.md"
printf 'a,b\n1,2\n' > "$T/docs/data=v2.csv"

# run [env...] -- args...   (runs from $T/nogit unless CWD is set)
run() {
  local envs=()
  while [[ $# -gt 0 && "$1" != -- ]]; do envs+=("$1"); shift; done
  shift
  rm -f "$T/args" "$T/prompt"
  OUT="$(cd "${CWD:-$T/nogit}" && env PATH="$T/bin:$PATH" ${envs[@]+"${envs[@]}"} "$SCRIPT" "$@" 2>"$T/stderr")"
  CODE=$?
  ERR="$(cat "$T/stderr")"
  if grep -qE 'unbound variable|bad substitution|syntax error' <<<"$ERR"; then
    fail "bash error running: $*"
  fi
}

ok()   { PASS=$((PASS + 1)); echo "ok   - $1"; }
fail() { FAIL=$((FAIL + 1)); echo "FAIL - $1"; echo "       code=$CODE"; echo "$ERR" | sed 's/^/       stderr: /' | head -8; }
expect_code() { [[ $CODE -eq $2 ]] && ok "$1" || fail "$1 (expected exit $2)"; }
expect() { local name="$1"; shift; if "$@"; then ok "$name"; else fail "$name"; fi; }
has() { grep -qF -- "$2" "$1"; }

# --- argument handling ---
run -- resume;                                      expect_code "document type without --doc is rejected" 2
expect "  ...and says --doc is needed" grep -q 'needs --doc' <<<"$ERR"
run -- resume --uncommitted;                        expect_code "document type rejects git scopes" 2
run -- code --doc "$T/docs/resume.md";              expect_code "--doc is rejected for code reviews" 2
run -- resume --doc "$T/docs/missing.md";           expect_code "missing document" 2
run -- resume --doc "$T/docs/resume.md" --ref "$T/docs/nope.md"; expect_code "missing reference" 2
run -- resume --doc "$T/docs/resume.md" --effort huge; expect_code "bad effort" 2
run -- bogus;                                       expect_code "unknown review type" 2

# --- a document review outside git ---
run -- resume --doc "$T/docs/resume.md" --ref "$T/docs/jd.md=job-description" --focus "senior role"
expect_code "resume review outside git" 0
expect "  prompt uses the document contract" has "$T/prompt" "Number the findings \`D1\`"
expect "  prompt uses the resume rubric" has "$T/prompt" "Review type: Resume"
expect "  document block inlined" has "$T/prompt" "<document path=\"$T/docs/resume.md\""
expect "  document text inlined" has "$T/prompt" "Engineer."
expect "  reference block labeled" has "$T/prompt" "<reference label=\"job-description\" original=\"$T/docs/jd.md\""
expect "  reference text inlined" has "$T/prompt" "Senior engineer, Go, Kubernetes."
expect "  focus included" has "$T/prompt" "senior role"
expect "  document dir added to workspace" has "$T/args" "$T/docs"
expect "  read-only flags passed" "$BASH" -c "grep -qx -- '--sandbox' '$T/args' && grep -qx plan '$T/args'"
expect "  reviewer model printed" grep -q '^REVIEWER_MODEL: agy default$' <<<"$OUT"
expect "  review saved" "$BASH" -c "f=\$(sed -n 's/^REVIEW_SAVED: //p' <<<'$OUT'); [[ -s \$f && \$f == *resume-resume-* ]]"

run -- report --doc "$T/docs/resume.md" --ref "$T/docs/data=v2.csv"
expect_code "a reference path containing '=' still works" 0
expect "  label taken from the file name" has "$T/prompt" 'label="data-v2"'

run -- resume --doc "$T/docs/empty.md";             expect_code "empty document is nothing to review" 3

# --- conversion ---
run -- report --doc "$T/docs/report.pdf"
expect_code "pdf converted with pdftotext" 0
expect "  converted text in the prompt" has "$T/prompt" "PDF TEXT of"
expect "  nothing written next to the source" "$BASH" -c "[[ ! -e '$T/docs/report.txt' ]]"

OLDPATH="$PATH"
# shellcheck disable=SC2123  # a minimal PATH on purpose
PATH="$T/minbin"
run -- presentation --doc "$T/docs/deck.docx"
PATH="$OLDPATH"
expect_code "no converter installed gives exit 4" 4
expect "  ...with install hints" grep -q 'pipx install' <<<"$ERR"

run AGY_REVIEW_INLINE_LIMIT=10 -- resume --doc "$T/docs/resume.md" --ref "$T/docs/jd.md"
expect_code "large inputs" 0
expect "  are referenced by path, not inlined" has "$T/prompt" "Too large to inline"

# --- effort ---
run -- resume --doc "$T/docs/resume.md"
expect "no --effort by default (agy's own setting)" "$BASH" -c "! grep -qx -- '--effort' '$T/args'"
expect "  shown as agy default" grep -q 'effort=agy default' <<<"$ERR"
run -- resume --doc "$T/docs/resume.md" --effort xhigh
expect "--effort is passed when given" "$BASH" -c "grep -A1 -x -- '--effort' '$T/args' | grep -qx xhigh"
run AGY_REVIEW_EFFORT=low -- resume --doc "$T/docs/resume.md"
expect "AGY_REVIEW_EFFORT is passed" "$BASH" -c "grep -A1 -x -- '--effort' '$T/args' | grep -qx low"
printf '{"model": "Claude Opus 5.5 (Medium)"}\n' > "$T/medium-settings.json"
run AGY_SETTINGS_FILE="$T/medium-settings.json" -- plan --doc "$T/docs/resume.md" --model opus
expect "an alias follows the effort chosen in agy" has "$T/args" "claude-opus-5-5-medium"
expect "  still with no --effort" "$BASH" -c "! grep -qx -- '--effort' '$T/args'"
run AGY_SETTINGS_FILE="$T/medium-settings.json" -- plan --doc "$T/docs/resume.md" --model opus --effort low
expect "--effort beats the effort chosen in agy" has "$T/args" "claude-opus-5-5-low"
run AGY_SETTINGS_FILE="$T/medium-settings.json" AGY_REVIEW_EFFORT=high -- plan --doc "$T/docs/resume.md" --model opus
expect "AGY_REVIEW_EFFORT beats the effort chosen in agy" has "$T/args" "claude-opus-5-5-high"
printf '{"permissions":{"allow":[]},"model":"gemini-4-neon-xhigh"}\n' > "$T/xhigh-settings.json"
run AGY_SETTINGS_FILE="$T/xhigh-settings.json" -- plan --doc "$T/docs/resume.md" --model gemini-4-neon
expect "agy's model as a hyphenated -xhigh id sets the level" has "$T/args" "gemini-4-neon-xhigh"
printf '{"model": "auto"}\n' > "$T/auto-settings.json"
run AGY_SETTINGS_FILE="$T/auto-settings.json" -- plan --doc "$T/docs/resume.md" --model opus
expect "agy's model with no level falls back to high" has "$T/args" "claude-opus-5-5-high"
printf '{"model": "Gemini 4 Pro Max"}\n' > "$T/bare-settings.json"
run AGY_SETTINGS_FILE="$T/bare-settings.json" -- plan --doc "$T/docs/resume.md" --model gemini-4-argon
expect "a bare trailing word in agy's model is not a level" has "$T/args" "gemini-4-argon-high"
printf '{\n  "model":\n    "Claude Opus 5.5 (Medium)"\n}\n' > "$T/split-settings.json"
run AGY_SETTINGS_FILE="$T/split-settings.json" -- plan --doc "$T/docs/resume.md" --model opus
expect "agy's model split over two lines is read" has "$T/args" "claude-opus-5-5-medium"
printf '{"mcp":{"x":{"model":"Claude Opus 5.5 (Low)"}},"model":"Claude Opus 5.5 (Medium)"}\n' > "$T/nested-settings.json"
run AGY_SETTINGS_FILE="$T/nested-settings.json" -- plan --doc "$T/docs/resume.md" --model opus
expect_code "a nested \"model\" key runs" 0
expect "  and is ignored" has "$T/args" "claude-opus-5-5-medium"
printf '{"mcp":{"x":{"model":"Claude Opus 5.5 (Low)"}}}\n' > "$T/nested-only-settings.json"
run AGY_SETTINGS_FILE="$T/nested-only-settings.json" -- plan --doc "$T/docs/resume.md" --model opus
expect_code "only a nested \"model\" key runs" 0
expect "  and falls back to high" has "$T/args" "claude-opus-5-5-high"
if [[ $(id -u) -ne 0 ]]; then
  printf '{"model": "Claude Opus 5.5 (Low)"}\n' > "$T/locked-settings.json"; chmod 000 "$T/locked-settings.json"
  run AGY_SETTINGS_FILE="$T/locked-settings.json" -- plan --doc "$T/docs/resume.md" --model opus
  expect_code "unreadable agy settings still run" 0
  expect "  quietly, at high" "$BASH" -c "grep -qF claude-opus-5-5-high '$T/args' && ! grep -qi 'permission denied' '$T/stderr'"
  chmod 600 "$T/locked-settings.json"
fi

# --- model aliases ---
rm -f "$T/out/.models-cache" "$T/models-calls"
run -- plan --doc "$T/docs/resume.md" --model opus
expect "opus resolves to claude-opus-5-5-high" has "$T/args" "claude-opus-5-5-high"
expect "  REVIEWER_MODEL shows it" grep -q '^REVIEWER_MODEL: claude-opus-5-5-high$' <<<"$OUT"
run -- plan --doc "$T/docs/resume.md" --model gpt-oss
expect "gpt-oss falls back to its only level, -medium" has "$T/args" "gpt-oss-120b-medium"
expect_code "  ...and the run succeeds" 0
expect "  and no --effort is passed" "$BASH" -c "! grep -qx -- '--effort' '$T/args'"
run -- plan --doc "$T/docs/resume.md" --model gpt-oss --effort high
expect "gpt-oss at --effort high notes the fallback" grep -q "no 'high' variant" <<<"$ERR"
expect "  --effort follows the model suffix" "$BASH" -c "grep -A1 -x -- '--effort' '$T/args' | grep -qx medium"
run -- plan --doc "$T/docs/resume.md" --model claude-opus-5-5-low
expect_code "an exact id with a different default effort still runs" 0
run -- plan --doc "$T/docs/resume.md" --model gemini --effort medium
expect "gemini at medium picks the nearest (pro-high)" has "$T/args" "gemini-3.1-pro-high"
run -- plan --doc "$T/docs/resume.md" --model flash --effort low
expect "flash picks the newest flash at low" has "$T/args" "gemini-3.8-flash-low"
run -- plan --doc "$T/docs/resume.md" --model claude-sonnet-5-5
expect "a base id gets the effort suffix" has "$T/args" "claude-sonnet-5-5-high"
run -- plan --doc "$T/docs/resume.md" --model Claude-Sonnet-5-5
expect "a mixed-case base id resolves" has "$T/args" "claude-sonnet-5-5-high"
run -- plan --doc "$T/docs/resume.md" --model Claude-Opus-5-5-Low
expect_code "a mixed-case exact id runs" 0
expect "  as the lowercase id" has "$T/args" "claude-opus-5-5-low"
expect "  with no --effort" "$BASH" -c "! grep -qx -- '--effort' '$T/args'"
run -- plan --doc "$T/docs/resume.md" --model claude-opus-5-5-low --effort high
expect_code "an exact id with a conflicting --effort runs" 0
expect "  --effort follows its suffix" "$BASH" -c "grep -A1 -x -- '--effort' '$T/args' | grep -qx low"
run -- plan --doc "$T/docs/resume.md" --model gemini-4-neon
expect "a base id with an -xhigh variant picks -high, not -xhigh" has "$T/args" "gemini-4-neon-high"
run -- plan --doc "$T/docs/resume.md" --model gemini-4-neon --effort xhigh
expect "--effort xhigh picks the -xhigh variant" has "$T/args" "gemini-4-neon-xhigh"
run -- plan --doc "$T/docs/resume.md" --model gemini-4-neon --effort max
expect "--effort max falls back to -xhigh" has "$T/args" "gemini-4-neon-xhigh"
expect "  ...with a note" grep -q "no 'max' variant" <<<"$ERR"
run -- plan --doc "$T/docs/resume.md" --model Gemini-4-Neon-XHigh --effort high
expect_code "an exact -xhigh id with a conflicting --effort runs" 0
expect "  as the lowercase id" has "$T/args" "gemini-4-neon-xhigh"
expect "  --effort follows its suffix" "$BASH" -c "grep -A1 -x -- '--effort' '$T/args' | grep -qx xhigh"
run -- plan --doc "$T/docs/resume.md" --model gemini-4-argon --effort max
expect "--effort max picks an available -max variant" has "$T/args" "gemini-4-argon-max"
run -- plan --doc "$T/docs/resume.md" --model Gemini-4-Argon-Max --effort high
expect_code "an exact -max id with a conflicting --effort runs" 0
expect "  as the lowercase id" has "$T/args" "gemini-4-argon-max"
expect "  --effort follows its suffix" "$BASH" -c "grep -A1 -x -- '--effort' '$T/args' | grep -qx max"
expect "agy models was called once (cached)" "$BASH" -c "[[ \$(wc -l < '$T/models-calls') -eq 1 ]]"

rm -f "$T/models-calls"
run -- plan --doc "$T/docs/resume.md" --model claude-opus-5-5-low
expect "an exact id passes through" has "$T/args" "claude-opus-5-5-low"
expect "  without calling agy models" "$BASH" -c "[[ ! -e '$T/models-calls' ]]"
run -- plan --doc "$T/docs/resume.md" --model gemini-4-argon-max
expect "an exact -max id passes through" has "$T/args" "gemini-4-argon-max"
expect "  without calling agy models" "$BASH" -c "[[ ! -e '$T/models-calls' ]]"

touch -t 202001010000 "$T/out/.models-cache"  # stale; POSIX touch, also BSD/macOS
run MOCK_AGY_MODELS_FAIL=1 -- plan --doc "$T/docs/resume.md" --model sonnet
expect "a stale cache is used when agy models fails" has "$T/args" "claude-sonnet-5-5-high"

run -- plan --doc "$T/docs/resume.md" --model gemma
expect_code "unknown alias" 2
expect "  lists the models" grep -q 'gpt-oss-120b-medium' <<<"$ERR"

# --- agy failures ---
run MOCK_AGY_EXIT=5 -- resume --doc "$T/docs/resume.md";  expect_code "agy's exit code is passed through" 5
run MOCK_AGY_EXIT=4 -- resume --doc "$T/docs/resume.md";  expect_code "agy exit codes that clash with ours map to 1" 1
run MOCK_AGY_EXIT=1 MOCK_AGY_STDERR="print timeout exceeded" -- resume --doc "$T/docs/resume.md"
expect_code "timeouts map to 124" 124
OLDPATH="$PATH"
# shellcheck disable=SC2123  # a minimal PATH on purpose
PATH="$T/minbin"
CODE=0; ( cd "$T/nogit" && env PATH="$T/minbin" "$T/minbin/bash" "$SCRIPT" resume --doc "$T/docs/resume.md" ) >/dev/null 2>"$T/stderr"; CODE=$?; ERR="$(cat "$T/stderr")"
PATH="$OLDPATH"
expect_code "agy not installed gives 127" 127

# --- code reviews still work ---
git init -q "$T/repo" && printf 'x = 1\n' > "$T/repo/a.py" \
  && git -C "$T/repo" add a.py && git -C "$T/repo" -c user.name=t -c user.email=t@t commit -qm init
CWD="$T/repo" run -- code --uncommitted;            expect_code "clean tree is nothing to review" 3
CWD="$T/repo" run -- code --last-commit
expect_code "code review of the last commit" 0
expect "  prompt uses the code contract" has "$T/prompt" "independent senior engineer"
expect "  review_context block" has "$T/prompt" "<review_context>"
CWD="$T/repo" run -- code --last-commit --ref "$T/docs/jd.md=spec"
expect "--ref works with code reviews" has "$T/prompt" '<reference label="spec"'
CWD="$T/nogit" run -- code --last-commit;           expect_code "git scopes outside git" 2

# --- every scope, with/without a mixed-case --model alias and a reference ---
# main: init; feature: + c.py; then a.py modified (unstaged), b.py staged, u.py untracked.
git() { command git -C "$T/repo" -c user.name=t -c user.email=t@t "$@"; }
git branch -q -m main && git checkout -q -b feature
printf 'z = 1\n' > "$T/repo/c.py" && git add c.py && git commit -qm "add c"
printf 'x = 2\n' > "$T/repo/a.py"; printf 'y = 1\n' > "$T/repo/b.py"; printf 'u = 1\n' > "$T/repo/u.py"
git add b.py
unset -f git
printf 'Design: add a cache.\n' > "$T/docs/design.md"
for scope in "--uncommitted" "--staged" "--last-commit" "--range HEAD~1..HEAD" "--branch" "--branch main" \
             "--files a.py b.py" "--context-file $T/docs/design.md" "--repo"; do
  for model in "" "--model Opus"; do
    for ref in "" "--ref $T/docs/jd.md=spec"; do
      name="code $scope${model:+ $model}${ref:+ --ref}"
      # shellcheck disable=SC2086  # word-split the flag strings on purpose
      CWD="$T/repo" run -- code $scope $model $ref
      expect_code "$name" 0
      expect "  repo is the workspace" has "$T/args" "$T/repo"
      if [[ -n "$model" ]]; then
        expect "  Opus resolves to claude-opus-5-5-high" has "$T/args" "claude-opus-5-5-high"
      else
        expect "  no --model passed" "$BASH" -c "[[ -s '$T/args' ]] && ! grep -qx -- '--model' '$T/args'"
      fi
      if [[ -n "$ref" ]]; then
        expect "  reference included" has "$T/prompt" '<reference label="spec"'
        expect "  reference dir added to workspace" has "$T/args" "$T/docs"
      else
        expect "  no reference section" "$BASH" -c "[[ -s '$T/prompt' ]] && ! grep -q '## Reference material' '$T/prompt'"
      fi
    done
  done
done
CWD="$T/repo" run -- code --files a.py b.py
expect "--files lists both paths" "$BASH" -c "grep -qF -- '- $T/repo/a.py' '$T/prompt' && grep -qF -- '- $T/repo/b.py' '$T/prompt'"
CWD="$T/repo" run -- code --uncommitted
expect "--uncommitted includes the diff" has "$T/prompt" "+x = 2"
expect "  and untracked files" has "$T/prompt" "u.py"
CWD="$T/repo" run -- code --staged
expect "--staged includes only staged changes" "$BASH" -c "grep -qF -- '+y = 1' '$T/prompt' && ! grep -qF -- '+x = 2' '$T/prompt'"
CWD="$T/repo" run -- code --range HEAD~1..HEAD
expect "--range includes the commit" has "$T/prompt" "+z = 1"
CWD="$T/repo" run -- code --branch
expect "--branch detects main as the base" has "$T/prompt" "branch feature vs main"
expect "  and includes the branch's commit" has "$T/prompt" "+z = 1"

# --- uppercase extensions ---
printf 'fake pdf bytes\n' > "$T/docs/SCAN.PDF"
for model in "" "--model Opus"; do
  for ref in "" "--ref $T/docs/jd.md"; do
    # shellcheck disable=SC2086
    run -- report --doc "$T/docs/SCAN.PDF" $model $ref
    expect_code "report --doc SCAN.PDF${model:+ $model}${ref:+ --ref}" 0
    expect "  .PDF converted with pdftotext" has "$T/prompt" "PDF TEXT of SCAN.PDF"
  done
done

# --- 1.2.0: budget, per-run allow-list, JSON usage, denials, worktrees, packing, --previous ---
CWD="$T/repo" run -- code --last-commit
expect "code scopes get a budget of 10" has "$T/prompt" "at most 10 tool calls"
expect "USAGE line from agy's JSON" has <(echo "$OUT") "USAGE: input=1200 cached=5000 output=300 thinking=40 turns=3 time=7s"
expect "  the review is still printed" has <(echo "$OUT") "Mock review."
expect "  --output-format json is passed" "$BASH" -c "grep -qx -- '--output-format' '$T/args' && grep -qx json '$T/args'"
expect "  --settings carries the read-only allow-list" "$BASH" -c "grep -qx -- '--settings' '$T/args' && grep -qF 'command(git diff)' '$T/args' && grep -qF 'command(rg)' '$T/args'"
CWD="$T/repo" run -- architecture --context-file "$T/docs/design.md"
expect "--context-file gets a budget of 8" has "$T/prompt" "at most 8 tool calls"
run -- resume --doc "$T/docs/resume.md"
expect "documents get a budget of 4" has "$T/prompt" "at most 4 tool calls"
run -- resume --doc "$T/docs/resume.md" --budget 2
expect "--budget overrides the default" has "$T/prompt" "at most 2 tool calls"
run AGY_REVIEW_BUDGET=7 -- resume --doc "$T/docs/resume.md"
expect "AGY_REVIEW_BUDGET sets the default" has "$T/prompt" "at most 7 tool calls"
run -- resume --doc "$T/docs/resume.md" --budget lots;  expect_code "a non-numeric budget is rejected" 2

printf '{"model":"x","permissions":{"allow":["command(make)"],"deny":["command(rm)"]}}\n' > "$T/agy-settings.json"
run AGY_SETTINGS_FILE="$T/agy-settings.json" -- resume --doc "$T/docs/resume.md"
expect "the user's allow rules are kept" has "$T/args" "command(make)"
expect "  and their deny rules" has "$T/args" '"deny":["command(rm)"]'
expect "  next to the plugin's list" has "$T/args" "command(nl)"
printf 'not json' > "$T/bad-settings.json"
run AGY_SETTINGS_FILE="$T/bad-settings.json" -- resume --doc "$T/docs/resume.md"
expect_code "unreadable agy settings still run" 0
expect "  with the plugin's list" has "$T/args" "command(git log)"

run MOCK_AGY_DENY=1 -- resume --doc "$T/docs/resume.md"
expect_code "a denied tool (empty review) is an error" 1
expect "  naming what was denied" has <(echo "$ERR") "agy was denied: Bash"
expect "  with the allow-list hint" has <(echo "$ERR") "already allows agy's read-only commands"
run MOCK_AGY_STATUS=ERROR -- resume --doc "$T/docs/resume.md"
expect_code "a status other than SUCCESS is an error" 1

run -- resume --doc "$T/docs/resume.md" --previous "$T/docs/jd.md"
expect "--previous adds the follow-up instructions" has "$T/prompt" "## Follow-up round"
expect "  and the earlier review" has "$T/prompt" "<previous_review path=\"$T/docs/jd.md\">"
run -- resume --doc "$T/docs/resume.md" --previous "$T/docs/none.md"; expect_code "a missing --previous is rejected" 2

# Worktrees: git env and the common .git for agy.
command git -C "$T/repo" worktree add -q "$T/wt" main 2>/dev/null
export MOCK_AGY_ENV="$T/agy-env"
CWD="$T/wt" run -- code --last-commit
expect_code "review inside a worktree" 0
expect "  GIT_DIR points at the worktree's git dir" "$BASH" -c "grep -q '^GIT_DIR=/.*/worktrees/wt$' '$T/agy-env'"
expect "  GIT_WORK_TREE is the worktree" "$BASH" -c "grep -q '^GIT_WORK_TREE=.*/wt$' '$T/agy-env'"
expect "  the common .git is on agy's workspace" "$BASH" -c "grep -q '/repo/.git$' '$T/args'"
CWD="$T/repo" run -- code --last-commit
expect "no git env outside a worktree" "$BASH" -c "grep -qx 'GIT_DIR=' '$T/agy-env'"
unset MOCK_AGY_ENV

# Large diffs: whole file sections are inlined while they fit; an oversized first file is skipped.
git init -q "$T/big" && printf 'base\n' > "$T/big/a.txt" && printf 'base\n' > "$T/big/b.txt" \
  && command git -C "$T/big" add -A && command git -C "$T/big" -c user.name=t -c user.email=t@t commit -qm init
awk 'BEGIN { for (i = 0; i < 4000; i++) print "BIGLINE " i }' > "$T/big/a.txt"
printf 'base\nSMALLCHANGE\n' > "$T/big/b.txt"
CWD="$T/big" run AGY_REVIEW_INLINE_LIMIT=8000 MOCK_AGY_POINTERS="$T/pointers" -- code --uncommitted
expect "a small file after an oversized one is inlined" has "$T/prompt" "+SMALLCHANGE"
expect "  pointed-to files exist while agy runs" "$BASH" -c "grep -q '^readable .*/rest.diff' '$T/pointers' && ! grep -q '^missing' '$T/pointers'"
expect "  the oversized one is not" "$BASH" -c "! grep -q 'BIGLINE 3999' '$T/prompt'"
expect "  and is pointed to in rest.diff" "$BASH" -c "grep -q 'rest.diff' '$T/prompt' && grep -qF -- '- a.txt (+4000 -1' '$T/prompt'"
expect "  changed files are listed" has "$T/prompt" "- b.txt (+1 -0)"
command git -C "$T/big" add -A
CWD="$T/big" run AGY_REVIEW_INLINE_LIMIT=8000 -- code --staged
expect "--staged overflow goes to rest.diff too" "$BASH" -c "grep -q 'rest.diff' '$T/prompt' && grep -q '+SMALLCHANGE' '$T/prompt'"

# The whole prompt stays under the cap, even with many untracked files and a long focus.
git init -q "$T/many" && printf 'x\n' > "$T/many/k" && command git -C "$T/many" add k \
  && command git -C "$T/many" -c user.name=t -c user.email=t@t commit -qm init
i=1; while [[ $i -le 1500 ]]; do : > "$T/many/untracked-file-number-$i.txt"; i=$((i + 1)); done
LONGFOCUS="$(awk 'BEGIN { for (i = 0; i < 2000; i++) printf "focus words %d ", i }')"
CWD="$T/many" run AGY_REVIEW_PROMPT_LIMIT=12000 -- code --uncommitted --focus "$LONGFOCUS"
expect_code "an untracked-only review runs" 0
expect "  the prompt stays under AGY_REVIEW_PROMPT_LIMIT" "$BASH" -c "[[ \$(wc -c < '$T/prompt') -le 12000 ]]"
expect "  the untracked list becomes a pointer" "$BASH" -c "grep -q 'untracked.txt' '$T/prompt' && ! grep -q 'untracked-file-number-1500' '$T/prompt'"
expect "  the focus becomes a pointer" "$BASH" -c "grep -q 'focus.txt' '$T/prompt' && ! grep -q 'focus words 1999' '$T/prompt'"

# JSON fallbacks: python3 without jq, and text mode with neither.
for kind in py none; do
  mkdir -p "$T/$kind-bin"
  for f in "$T/minbin"/*; do ln -sf "$(readlink "$f")" "$T/$kind-bin/$(basename "$f")"; done
  ln -sf "$HERE/mock-agy" "$T/$kind-bin/agy"
done
PY3="$(command -v python3 || true)"
if [[ -n "$PY3" ]]; then
  ln -sf "$PY3" "$T/py-bin/python3"
  OUT="$(cd "$T/nogit" && env PATH="$T/py-bin" "$T/py-bin/bash" "$SCRIPT" resume --doc "$T/docs/resume.md" 2>"$T/stderr")"; CODE=$?; ERR="$(cat "$T/stderr")"
  expect_code "python3 parses agy's JSON when jq is missing" 0
  expect "  USAGE from python3" has <(echo "$OUT") "USAGE: input=1200 cached=5000 output=300 thinking=40 turns=3 time=7s"
  expect "  --settings from python3" has "$T/args" "command(git blame)"
  rm -f "$T/args"
  ( cd "$T/nogit" && env PATH="$T/py-bin" AGY_SETTINGS_FILE="$T/nested-settings.json" "$T/py-bin/bash" "$SCRIPT" plan --doc "$T/docs/resume.md" --model opus ) >/dev/null 2>"$T/stderr"; CODE=$?; ERR="$(cat "$T/stderr")"
  expect_code "python3 settings run" 0
  expect "  python3 reads the top-level model, not a nested one" has "$T/args" "claude-opus-5-5-medium"
else
  ok "python3 fallback skipped (no python3)"
fi
OUT="$(cd "$T/nogit" && env PATH="$T/none-bin" "$T/none-bin/bash" "$SCRIPT" resume --doc "$T/docs/resume.md" 2>"$T/stderr")"; CODE=$?; ERR="$(cat "$T/stderr")"
expect_code "text mode without jq or python3" 0
expect "  warns once" has <(echo "$ERR") "neither jq nor python3"
expect "  still prints the review" has <(echo "$OUT") "Mock review."
expect "  no --output-format" "$BASH" -c "! grep -qx -- '--output-format' '$T/args'"
rm -f "$T/args"
( cd "$T/nogit" && env PATH="$T/none-bin" AGY_SETTINGS_FILE="$T/medium-settings.json" "$T/none-bin/bash" "$SCRIPT" plan --doc "$T/docs/resume.md" --model opus ) >/dev/null 2>"$T/stderr"; CODE=$?; ERR="$(cat "$T/stderr")"
expect_code "text-mode settings run" 0
expect "  agy's model level is read as text" has "$T/args" "claude-opus-5-5-medium"

run MOCK_AGY_DENY=partial -- resume --doc "$T/docs/resume.md"
expect_code "a review with a denied tool still succeeds" 0
expect "  and names the denial" has <(echo "$ERR") "agy was denied: Bash"
run AGY_REVIEW_INLINE_LIMIT=10 MOCK_AGY_POINTERS="$T/pointers" -- resume --doc "$T/docs/resume.md" --previous "$T/docs/jd.md"
expect "an oversized --previous is read from agy's workspace" "$BASH" -c "grep -q 'Read it from: .*/previous-review.md' '$T/prompt'"
expect "  and every pointed-to file exists while agy runs" "$BASH" -c "grep -q '^readable .*/previous-review.md' '$T/pointers' && ! grep -q '^missing' '$T/pointers'"
run AGY_REVIEW_PROMPT_LIMIT=5000 -- resume --doc "$T/docs/resume.md" --ref "$T/docs/jd.md" --ref "$T/docs/jd.md" --ref "$T/docs/jd.md" --ref "$T/docs/jd.md" --ref "$T/docs/jd.md" --ref "$T/docs/jd.md"
expect_code "a prompt over the cap is refused" 2
expect "  with a clear message" has <(echo "$ERR") "over AGY_REVIEW_PROMPT_LIMIT"
command git -C "$T/big" config core.quotePath true
printf 'quoted\n' > "$T/big/café.md"; command git -C "$T/big" add "café.md"
CWD="$T/big" run -- code --staged
expect "a git-quoted file name is still listed" has "$T/prompt" 'caf\303\251.md'

CWD="$T/big" run AGY_REVIEW_INLINE_LIMIT=1 -- code --staged
expect "no empty review_context when nothing fits" "$BASH" -c "! grep -q '<review_context>' '$T/prompt' && grep -q 'rest.diff' '$T/prompt'"

echo
echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
