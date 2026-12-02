#!/usr/bin/env bash
# agy-review.sh — run a read-only review with the Antigravity CLI (agy).
# Install it on PATH as `agy-review` (a symlink) so the Claude Code sandbox
# can exclude it by name; see the README.
#
# Usage:
#   agy-review <type> [scope] [--ref FILE[=LABEL] ...] [--focus TEXT] [--model M] [--effort E]
#              [--budget N] [--previous REVIEW.md]
#
#   type   code | security | architecture | design | test           (code reviews)
#          document | resume | plan | idea | report | presentation  (document reviews)
#   scope  --uncommitted        working tree vs HEAD, plus untracked files (default)
#          --staged             staged changes only
#          --last-commit        the HEAD commit
#          --range A..B         an explicit git range
#          --branch [BASE]      current branch vs BASE (auto: origin/HEAD, main, master)
#          --files P [P ...]    specific files or directories (ends at next --flag)
#          --repo               the whole repository (default for architecture)
#          --context-file F     free-form context (design doc, question, plan)
#          --doc F              the document under review (required for document types;
#                               md/txt/csv/html as-is, docx/pdf/pptx/xlsx converted to text)
#   --ref FILE[=LABEL]          supporting material (job description, source data, brief);
#                               repeatable, converted like --doc
#   --model M                   an agy model id, or an alias: opus, sonnet, claude,
#                               gemini, gemini-pro, flash, gpt-oss
#   --budget N                  tool calls agy may make (default: 10 for code scopes,
#                               8 for --context-file and --repo, 4 for documents)
#   --previous REVIEW.md        an earlier round's saved review (its REVIEW_SAVED path):
#                               agy first checks whether those findings are fixed
#
# Environment:
#   AGY_REVIEW_MODEL    model or alias (default: agy's default)
#   AGY_REVIEW_EFFORT   low|medium|high|xhigh|max (default: none; agy's own setting)
#   AGY_REVIEW_BUDGET   default for --budget
#   AGY_REVIEW_TIMEOUT  agy --print-timeout (default: 12m)
#   AGY_REVIEW_OUT_DIR  where reviews are saved (default: $TMPDIR/agy-reviews)
#   AGY_REVIEW_INLINE_LIMIT  bytes of review material inlined in the prompt (default: 100 KiB)
#   AGY_REVIEW_PROMPT_LIMIT  cap on the whole prompt, one -p argument (default: 120000;
#                            Linux allows 128 KiB per argument)
#   AGY_SETTINGS_FILE   agy's settings, whose permissions are merged with the
#                       plugin's read-only allow-list, and whose "model" sets the effort
#                       a model alias resolves to when no effort is given
#                       (default: ~/.gemini/antigravity-cli/settings.json)
#
# Exit codes: 0 ok, 2 usage, 3 nothing to review, 4 cannot convert a document,
#             124 timeout, 127 agy not installed, other = agy's exit code.

set -uo pipefail

# Resolve symlinks so the `agy-review` link on PATH finds the plugin's prompts.
SELF="$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || echo "${BASH_SOURCE[0]}")"
PLUGIN_ROOT="$(cd "$(dirname "$SELF")/.." && pwd)"
PROMPTS="$PLUGIN_ROOT/prompts"
INLINE_LIMIT="${AGY_REVIEW_INLINE_LIMIT:-$((100 * 1024))}"
PROMPT_LIMIT="${AGY_REVIEW_PROMPT_LIMIT:-120000}"
POINTER_RESERVE=3000   # one pointer line (< 300 bytes) for each of at most 10 blocks
SETTINGS_FILE="${AGY_SETTINGS_FILE:-$HOME/.gemini/antigravity-cli/settings.json}"

# Read-only commands agy may run during a review. Passed to agy for each run (merged with
# the user's own settings), so no review is lost to a denied command.
READONLY_ALLOW=(
  "command(git diff)" "command(git log)" "command(git show)" "command(git status)"
  "command(git ls-files)" "command(git grep)" "command(git blame)"
  "command(git --no-pager diff)" "command(git --no-pager log)" "command(git --no-pager show)"
  "command(grep)" "command(rg)" "command(find)" "command(ls)" "command(cat)"
  "command(head)" "command(tail)" "command(nl)" "command(wc)" "command(sed)"
  "command(awk)" "command(pwd)" "command(which)" "command(echo)"
)

die() { echo "agy-review: $*" >&2; exit 2; }

usage() { sed -n '2,46p' "$SELF" | sed 's/^# \{0,1\}//'; exit 2; }

abspath() { echo "$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"; }

# Bash 3.2 (macOS /bin/bash) has no ${var,,}.
lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

[[ $# -ge 1 ]] || usage
TYPE="$1"; shift
case "$TYPE" in
  code|security|architecture|design|test) DOC_TYPE=0 ;;
  document|resume|plan|idea|report|presentation) DOC_TYPE=1 ;;
  -h|--help) usage ;;
  *) die "unknown review type '$TYPE' (expected code|security|architecture|design|test|document|resume|plan|idea|report|presentation)" ;;
esac

SCOPE=""; RANGE=""; BASE=""; CONTEXT_FILE=""; DOC=""; FOCUS=""; PREVIOUS=""
BUDGET="${AGY_REVIEW_BUDGET:-}"
FILES=(); REFS=(); REF_LABELS=()
MODEL="${AGY_REVIEW_MODEL:-}"
EFFORT="${AGY_REVIEW_EFFORT:-}"  # empty: no --effort, agy uses its own setting
TIMEOUT="${AGY_REVIEW_TIMEOUT:-12m}"

need_value() { [[ $# -ge 2 && -n "$2" && "$2" != --* ]] || die "$1 needs a value"; }

set_scope() {
  [[ -z "$SCOPE" || "$SCOPE" == "$1" ]] || die "only one scope allowed (got --$SCOPE and --$1)"
  SCOPE="$1"
}

add_ref() {
  local arg="$1" path="$1" label=""
  # FILE=LABEL, unless the whole argument is itself an existing path.
  if [[ ! -e "$arg" && "$arg" == *=* ]]; then
    path="${arg%=*}"; label="${arg##*=}"
  fi
  [[ -f "$path" ]] || die "reference file not found: $path"
  [[ -n "$label" ]] || { label="$(basename "$path")"; label="${label%.*}"; }
  label="$(tr -c 'A-Za-z0-9._-' '-' <<<"$label" | sed 's/-*$//')"
  REFS+=("$(abspath "$path")"); REF_LABELS+=("${label:-ref}")
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --uncommitted|--staged|--last-commit|--repo) set_scope "${1#--}"; shift ;;
    --range)        set_scope range; need_value "$@"; RANGE="$2"; shift 2 ;;
    --branch)       set_scope branch; shift
                    if [[ $# -gt 0 && "$1" != --* ]]; then BASE="$1"; shift; fi ;;
    --files)        set_scope files; shift
                    while [[ $# -gt 0 && "$1" != --* ]]; do
                      [[ "$1" == /* ]] && FILES+=("$1") || FILES+=("$PWD/$1"); shift
                    done
                    [[ ${#FILES[@]} -gt 0 ]] || die "--files needs at least one path" ;;
    --context-file) set_scope context; need_value "$@"; CONTEXT_FILE="$2"; shift 2
                    [[ -f "$CONTEXT_FILE" ]] || die "context file not found: $CONTEXT_FILE"
                    CONTEXT_FILE="$(abspath "$CONTEXT_FILE")" ;;
    --doc)          set_scope doc; need_value "$@"; DOC="$2"; shift 2
                    [[ -f "$DOC" ]] || die "document not found: $DOC"
                    DOC="$(abspath "$DOC")" ;;
    --ref)          need_value "$@"; add_ref "$2"; shift 2 ;;
    --focus)        need_value "$@"; FOCUS="$2"; shift 2 ;;
    --budget)       need_value "$@"; BUDGET="$2"; shift 2 ;;
    --previous)     need_value "$@"; PREVIOUS="$2"; shift 2
                    [[ -f "$PREVIOUS" ]] || die "previous review not found: $PREVIOUS"
                    PREVIOUS="$(abspath "$PREVIOUS")" ;;
    --model)        need_value "$@"; MODEL="$2"; shift 2 ;;
    --effort)       need_value "$@"; EFFORT="$2"; shift 2 ;;
    -h|--help)      usage ;;
    *)              die "unknown argument '$1'" ;;
  esac
done

case "$EFFORT" in ""|low|medium|high|xhigh|max) ;; *) die "unknown effort '$EFFORT' (expected low|medium|high|xhigh|max)" ;; esac

if [[ $DOC_TYPE -eq 1 ]]; then
  [[ "$SCOPE" == doc ]] || die "a $TYPE review needs --doc FILE${SCOPE:+ (got --$SCOPE)}"
else
  [[ "$SCOPE" != doc ]] || die "--doc is for document reviews (document|resume|plan|idea|report|presentation); use --context-file or --files for a $TYPE review"
  if [[ -z "$SCOPE" ]]; then
    [[ "$TYPE" == architecture ]] && SCOPE=repo || SCOPE=uncommitted
  fi
fi

# Tool-call budget: every agy turn re-sends the whole conversation, so fewer turns is cheaper.
if [[ -z "$BUDGET" ]]; then
  case "$SCOPE" in
    doc)          BUDGET=4 ;;
    context|repo) BUDGET=8 ;;
    *)            BUDGET=10 ;;
  esac
fi
[[ "$BUDGET" =~ ^[0-9]+$ ]] || die "--budget must be a number (got '$BUDGET')"

# --- preflight -------------------------------------------------------------

if ! command -v agy >/dev/null 2>&1; then
  cat >&2 <<'EOF'
agy-review: the Antigravity CLI (agy) is not installed or not on PATH.

Install it:
  curl -fsSL https://antigravity.google/cli/install.sh | bash
Then run `agy` once interactively to sign in.
More info: https://antigravity.google/download
EOF
  exit 127
fi

if ROOT="$(git rev-parse --show-toplevel 2>/dev/null)"; then
  IN_GIT=1
else
  ROOT="$PWD"; IN_GIT=0
  case "$SCOPE" in
    files|repo|context|doc) ;;
    *) die "not inside a git repository; use --files, --repo, --context-file or --doc" ;;
  esac
fi
cd "$ROOT" || die "cannot cd to $ROOT"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/agy-review.XXXXXX")" || die "mktemp failed"
trap 'rm -rf "$WORK"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

OUT_DIR="${AGY_REVIEW_OUT_DIR:-${TMPDIR:-/tmp}/agy-reviews}"
mkdir -p "$OUT_DIR"

# --- model aliases ---------------------------------------------------------

# Prints agy's model ids, one per line. Cached for a day; a stale cache is
# used if `agy models` fails.
list_models() {
  local cache="$OUT_DIR/.models-cache" fresh
  fresh="$(find "$cache" -mmin -1440 2>/dev/null)"
  if [[ -z "$fresh" ]]; then
    if agy models 2>/dev/null | awk -F'\t' 'NF >= 2 && $1 != "" { print $1 }' > "$WORK/models" \
        && [[ -s "$WORK/models" ]]; then
      cp "$WORK/models" "$cache"
    fi
  fi
  [[ -s "$cache" ]] && cat "$cache"
}

# JSON tooling: jq, else python3. Without either, settings are read as text and
# the run has no usage, per-run allow-list or denial details (warned below).
JSON_TOOL=""
if command -v jq >/dev/null 2>&1; then JSON_TOOL=jq
elif command -v python3 >/dev/null 2>&1 && python3 -c 'import json' >/dev/null 2>&1; then JSON_TOOL=python3
fi

# The top-level "model" string in agy's settings.json; empty if missing or unreadable.
# Without jq or python3, the first one-line "model": "..." in the file.
agy_settings_model() {
  [[ -f "$SETTINGS_FILE" && -r "$SETTINGS_FILE" ]] || return 0
  case "$JSON_TOOL" in
    jq) jq -r 'if type == "object" and (.model | type) == "string" then .model else empty end' \
          "$SETTINGS_FILE" 2>/dev/null ;;
    python3) python3 -c 'import json, sys
d = json.load(open(sys.argv[1]))
m = d.get("model") if isinstance(d, dict) else None
print(m if isinstance(m, str) else "")' "$SETTINGS_FILE" 2>/dev/null ;;
    *) grep -oE '"model"[[:space:]]*:[[:space:]]*"[^"]*"' "$SETTINGS_FILE" 2>/dev/null | head -1 \
         | sed -E 's/^"model"[[:space:]]*:[[:space:]]*"(.*)"$/\1/' ;;
  esac
}

# The effort level of the model chosen in agy itself (e.g. "Gemini 4 Neon (Medium)"
# or "gemini-4-neon-medium"), lowercase; empty if unknown.
# Only a "(Level)" or "-level" ending counts, so "Gemini 4 Pro Max" has no level.
agy_effort() {
  agy_settings_model | head -1 | tr '[:upper:]' '[:lower:]' \
    | sed -nE -e 's/.*\((low|medium|high|xhigh|max)\)$/\1/p' \
              -e 's/.*-(low|medium|high|xhigh|max)$/\1/p'
}

# Picks the newest model whose id matches $1 (a regex), at the effort closest
# to $EFFORT, or with no --effort to the level chosen in agy (else high).
# Fallbacks prefer cheaper levels: xhigh and max come last unless asked for.
pick_model() {
  local ids base e pref want="$EFFORT"
  ids="$(list_models | grep -E "$1")" || return 1
  base="$(sed -E 's/-(low|medium|high|xhigh|max)$//' <<<"$ids" | sort -uV | tail -1)"
  [[ -n "$want" ]] || want="$(agy_effort)"
  case "$want" in
    low)    pref="low medium high xhigh max" ;;
    medium) pref="medium high low xhigh max" ;;
    xhigh)  pref="xhigh high max medium low" ;;
    max)    pref="max xhigh high medium low" ;;
    *)      pref="high medium low xhigh max" ;;
  esac
  for e in $pref; do
    if grep -qx "$base-$e" <<<"$ids"; then
      [[ -z "$want" || "$e" == "$want" ]] || echo "agy-review: $base has no '$want' variant; using $base-$e." >&2
      echo "$base-$e"; return 0
    fi
  done
  grep -qx "$base" <<<"$ids" && { echo "$base"; return 0; }
  return 1
}

resolve_model() {
  local re="" alias=1 picked
  MODEL="$(lower "$MODEL")"  # agy's model ids are lowercase
  case "$MODEL" in
    "") return 0 ;;
    opus|claude|claude-opus)       re='^claude-opus-' ;;
    sonnet|claude-sonnet)          re='^claude-sonnet-' ;;
    gemini|gemini-pro|pro)         re='^gemini-.*-pro(-|$)' ;;
    flash|gemini-flash)            re='^gemini-.*-flash(-|$)' ;;
    gpt-oss|gptoss|oss|openai|gpt) re='^gpt-oss-' ;;
    *-low|*-medium|*-high|*-xhigh|*-max) return 0 ;;  # an exact id: pass through
    *)                             alias=0; re="^${MODEL//./\\.}(-(low|medium|high|xhigh|max))?$" ;;
  esac
  if picked="$(pick_model "$re")"; then
    MODEL="$picked"
  elif [[ $alias -eq 0 && "$MODEL" == *-* ]]; then
    return 0  # looks like a model id agy may know: let agy decide
  else
    { echo "agy-review: cannot resolve model '$MODEL'."
      echo "Aliases: opus, sonnet, gemini, flash, gpt-oss. Available models:"
      list_models | sed 's/^/  /' || echo "  (could not run 'agy models'; is agy signed in?)"; } >&2
    exit 2
  fi
}

resolve_model

# agy rejects an effort that conflicts with the model id's suffix
# (`--model x-medium --effort high`), so the suffix wins.
if [[ -n "$EFFORT" && "$MODEL" =~ -(low|medium|high|xhigh|max)$ ]]; then
  [[ "${BASH_REMATCH[1]}" == "$EFFORT" ]] || EFFORT="${BASH_REMATCH[1]}"
fi

# --- document conversion ---------------------------------------------------

has_text() { [[ -s "$1" ]] && grep -q '[^[:space:]]' "$1"; }

py_pptx() {
  python3 - "$1" <<'PY'
import sys
from pptx import Presentation
for i, slide in enumerate(Presentation(sys.argv[1]).slides, 1):
    print(f"## Slide {i}\n")
    for shape in slide.shapes:
        if shape.has_text_frame and shape.text_frame.text.strip():
            print(shape.text_frame.text.strip() + "\n")
    if slide.has_notes_slide and slide.notes_slide.notes_text_frame.text.strip():
        print("Speaker notes: " + slide.notes_slide.notes_text_frame.text.strip() + "\n")
PY
}

py_xlsx() {
  python3 - "$1" <<'PY'
import csv, sys
from openpyxl import load_workbook
out = csv.writer(sys.stdout)
for ws in load_workbook(sys.argv[1], read_only=True, data_only=True).worksheets:
    print(f"## Sheet: {ws.title}")
    for row in ws.iter_rows(values_only=True):
        out.writerow(["" if v is None else v for v in row])
    print()
PY
}

# to_text SRC DEST — write a text rendering of SRC to DEST (always a path
# under $WORK; nothing is written next to SRC). Returns 4 on failure.
to_text() {
  local src="$1" dest="$2" ext="" tried=() c base
  base="$(basename "$src")"
  [[ "$base" == *.* ]] && { ext="${base##*.}"; ext="$(lower "$ext")"; }
  case "$ext" in
    md|markdown|txt|text|csv|tsv|json|yaml|yml|html|htm|xml|rst|tex|org)
      cp "$src" "$dest"; return 0 ;;
    docx) local chain=(pandoc markitdown) ;;
    pdf)  local chain=(pdftotext markitdown) ;;
    pptx) local chain=(markitdown python-pptx) ;;
    xlsx) local chain=(markitdown openpyxl) ;;
    *)
      if file --mime-encoding -b "$src" 2>/dev/null | grep -qvE 'binary'; then
        cp "$src" "$dest"; return 0
      fi
      local chain=(markitdown) ;;
  esac
  for c in "${chain[@]}"; do
    case "$c" in
      pandoc)      command -v pandoc >/dev/null    || continue; pandoc -t gfm -o "$dest" "$src" 2>/dev/null ;;
      pdftotext)   command -v pdftotext >/dev/null || continue; pdftotext -layout "$src" "$dest" 2>/dev/null ;;
      markitdown)  command -v markitdown >/dev/null || continue; markitdown "$src" > "$dest" 2>/dev/null ;;
      python-pptx) python3 -c 'import pptx' 2>/dev/null || continue; py_pptx "$src" > "$dest" 2>/dev/null ;;
      openpyxl)    python3 -c 'import openpyxl' 2>/dev/null || continue; py_xlsx "$src" > "$dest" 2>/dev/null ;;
    esac
    tried+=("$c")
    has_text "$dest" && return 0
  done
  {
    echo "agy-review: cannot convert $src to text."
    if [[ ${#tried[@]} -gt 0 ]]; then
      echo "Tried: ${tried[*]} (no text produced; is the file empty, scanned or protected?)"
    else
      echo "No converter for .${ext:-?} is installed (any one of: ${chain[*]}). Install, for example:"
      echo "  sudo apt install pandoc poppler-utils   # docx, pdf"
      echo "  pipx install 'markitdown[all]'          # docx, pdf, pptx, xlsx"
      echo "  pip install --user python-pptx openpyxl # pptx, xlsx"
    fi
    echo "Or export the document to Markdown/text and review that instead."
  } >&2
  return 4
}

# --- gather context --------------------------------------------------------

CTX="$WORK/context.txt"
UNTRACKED="$WORK/untracked.txt"
: > "$UNTRACKED"
DESC=""

default_base() {
  local ref
  ref="$(git symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null)" && { echo "$ref"; return; }
  for ref in main master origin/main origin/master; do
    git rev-parse --verify --quiet "$ref" >/dev/null && { echo "$ref"; return; }
  done
  return 1
}

case "$SCOPE" in
  uncommitted)
    DESC="uncommitted changes (working tree vs HEAD)"
    if git rev-parse --verify --quiet HEAD >/dev/null; then
      git diff HEAD --no-color --no-ext-diff > "$CTX"
    else
      git diff --cached --no-color --no-ext-diff > "$CTX"
    fi
    git ls-files --others --exclude-standard > "$UNTRACKED" ;;
  staged)
    DESC="staged changes"
    git diff --cached --no-color --no-ext-diff > "$CTX" ;;
  last-commit)
    DESC="the last commit ($(git log -1 --format='%h %s'))"
    git show HEAD --no-color --no-ext-diff --stat --patch > "$CTX" ;;
  range)
    DESC="commit range $RANGE"
    { git log --format='%h %s' "$RANGE" && echo && git diff "$RANGE" --no-color --no-ext-diff; } > "$CTX" \
      || die "invalid range '$RANGE'" ;;
  branch)
    [[ -n "$BASE" ]] || BASE="$(default_base)" || die "cannot detect a base branch; pass --branch BASE"
    DESC="branch $(git rev-parse --abbrev-ref HEAD) vs $BASE"
    { git log --format='%h %s' "$BASE..HEAD" && echo && git diff "$BASE...HEAD" --no-color --no-ext-diff; } > "$CTX" \
      || die "cannot diff against '$BASE'" ;;
  files)
    DESC="specific files/directories"
    for f in "${FILES[@]}"; do [[ -e "$f" ]] || die "path not found: $f"; done
    { echo "Review these paths (read them from the repository):"; printf -- '- %s\n' "${FILES[@]}"; } > "$CTX" ;;
  repo)
    DESC="the whole repository"
    {
      echo "Repository root: $ROOT"
      echo
      echo "Tracked files (first 2000):"
      if [[ $IN_GIT -eq 1 ]]; then git ls-files | head -2000
      else find . -type f -not -path '*/.*' | head -2000; fi
    } > "$CTX" ;;
  context)
    DESC="the provided context document"
    cp "$CONTEXT_FILE" "$CTX" ;;
  doc)
    DESC="the document $(basename "$DOC")"
    to_text "$DOC" "$CTX" || exit 4 ;;
esac

if { [[ ! -s "$CTX" ]] || ! grep -q '[^[:space:]]' "$CTX"; } && [[ ! -s "$UNTRACKED" ]]; then
  echo "agy-review: nothing to review for scope '$SCOPE' ($DESC)." >&2
  exit 3
fi

# Supporting references, converted under $WORK/refs.
REF_TEXT=()
if [[ ${#REFS[@]} -gt 0 ]]; then
  mkdir -p "$WORK/refs"
  for i in "${!REFS[@]}"; do
    REF_TEXT+=("$WORK/refs/$((i + 1))-${REF_LABELS[$i]}.txt")
    to_text "${REFS[$i]}" "${REF_TEXT[$i]}" || exit 4
  done
fi

# Let agy open the files next to the document and references (e.g. raw data).
# ${arr[@]+"${arr[@]}"}: bash < 4.4 treats an empty array as unbound under set -u.
ADD_DIRS=("$ROOT" "$WORK")
for f in "$DOC" ${REFS[@]+"${REFS[@]}"}; do
  [[ -n "$f" ]] || continue
  d="$(dirname "$f")"
  [[ " ${ADD_DIRS[*]} " == *" $d "* ]] || ADD_DIRS+=("$d")
done

# --- build prompt ----------------------------------------------------------

# The prompt is one -p argument (Linux allows 128 KiB per argument), so it is built against
# one budget: the fixed instructions are always inlined; every other block is inlined while it
# fits and otherwise becomes a one-line pointer to a file under $WORK (on agy's --add-dir).
INLINE_LEFT=0
emit_block() {  # emit_block TAG ATTRS FILE
  local tag="$1" attrs="$2" file="$3" size
  size=$(($(wc -c < "$file") + ${#tag} * 2 + ${#attrs} + 8))
  echo "<$tag${attrs:+ $attrs}>"
  if [[ $size -le $INLINE_LEFT ]]; then
    INLINE_LEFT=$((INLINE_LEFT - size))
    cat "$file"
  else
    local pointer
    pointer="Too large to inline ($(wc -c < "$file" | tr -d ' ') bytes). Read it from: $file"
    INLINE_LEFT=$((INLINE_LEFT - ${#pointer} - ${#tag} * 2 - ${#attrs} - 8))   # pointers count too
    echo "$pointer"
  fi
  echo "</$tag>"
}

DIFF_SCOPE=0
case "$SCOPE" in uncommitted|staged|last-commit|range|branch) DIFF_SCOPE=1 ;; esac

# split_patch splits $CTX at `diff --git` lines into $SECTIONS (the part before the first one,
# such as a commit header, is its own section) and lists every file, with its +/- line
# counts, in $CHANGED. pack_patch LEFT then packs whole sections into $INLINE_PATCH while they
# fit; a section that doesn't goes to $REST_DIFF and $SKIPPED, and later sections still get
# their chance.
INLINE_PATCH="$WORK/inline.patch"; REST_DIFF="$WORK/rest.diff"
CHANGED="$WORK/changed-files.txt"; SKIPPED="$WORK/skipped-files.txt"; SECTIONS="$WORK/sections"
section_label() {  # the file a section changes; the raw header when it can't be parsed
  local first; first="$(sed -n '1p' "$1")"
  case "$first" in
    "diff --git a/"*" b/"*) printf '%s' "${first##* b/}" ;;
    "diff --git "*)         printf '%s' "${first#diff --git }" ;;
    *)                      printf '(header)' ;;
  esac
}
section_counts() { awk '/^\+\+\+ |^--- /{next} /^\+/{a++} /^-/{d++} END{printf "+%d -%d", a, d}' "$1"; }
split_patch() {
  local sec label
  : > "$CHANGED"; mkdir -p "$SECTIONS"
  awk -v dir="$SECTIONS" '
    /^diff --git / { n++ }
    { f = sprintf("%s/%06d", dir, n); if (f != prev) { if (prev != "") close(prev); prev = f } print > f }
  ' "$CTX"
  for sec in "$SECTIONS"/*; do
    [[ -f "$sec" ]] || continue
    label="$(section_label "$sec")"
    [[ "$label" == "(header)" ]] || echo "- $label ($(section_counts "$sec"))" >> "$CHANGED"
  done
}
pack_patch() {
  local sec size left="$1"
  : > "$INLINE_PATCH"; : > "$REST_DIFF"; : > "$SKIPPED"
  for sec in "$SECTIONS"/*; do
    [[ -f "$sec" ]] || continue
    size=$(wc -c < "$sec")
    if [[ $size -le $left ]]; then
      cat "$sec" >> "$INLINE_PATCH"; left=$((left - size))
    else
      cat "$sec" >> "$REST_DIFF"
      echo "- $(section_label "$sec") ($(section_counts "$sec"), $size bytes)" >> "$SKIPPED"
    fi
  done
}

PROMPT_FILE="$WORK/prompt.md"
{
  if [[ $DOC_TYPE -eq 1 ]]; then cat "$PROMPTS/_doc_common.md"; else cat "$PROMPTS/_common.md"; fi
  echo
  cat "$PROMPTS/$TYPE.md"
  if [[ -n "$PREVIOUS" ]]; then echo; cat "$PROMPTS/_previous.md"; fi
  echo
  echo "## What to review"
  echo
  echo "Scope: $DESC"
  if [[ $DOC_TYPE -eq 1 ]]; then
    echo "Document file: $DOC"
    echo "Working directory: $ROOT"
  else
    echo "Repository root (your workspace): $ROOT"
  fi
} | sed "s/{{BUDGET}}/$BUDGET/g" > "$PROMPT_FILE"

# What's left for the blocks once the instructions and the pointer reserve are counted.
INLINE_LEFT=$((PROMPT_LIMIT - $(wc -c < "$PROMPT_FILE") - POINTER_RESERVE))
[[ $INLINE_LEFT -le $INLINE_LIMIT ]] || INLINE_LEFT=$INLINE_LIMIT
[[ $INLINE_LEFT -ge 0 ]] || INLINE_LEFT=0

{
  if [[ -n "$FOCUS" ]]; then
    printf '%s\n' "$FOCUS" > "$WORK/focus.txt"
    echo; echo "## Requester's focus"; echo
    emit_block focus "" "$WORK/focus.txt"
  fi
  if [[ -n "$PREVIOUS" ]]; then
    cp "$PREVIOUS" "$WORK/previous-review.md"   # in agy's workspace, should it not fit
    echo
    emit_block previous_review "path=\"$PREVIOUS\"" "$WORK/previous-review.md"
  fi
  echo
  if [[ $DOC_TYPE -eq 1 ]]; then
    emit_block document "path=\"$DOC\" converted=\"$CTX\"" "$CTX"
  elif [[ $DIFF_SCOPE -eq 1 ]]; then
    # The file list is charged first; the patch is packed into what is actually left.
    split_patch
    if [[ -s "$CHANGED" ]]; then
      emit_block changed_files "" "$CHANGED"
      echo
    fi
    pack_patch $((INLINE_LEFT - 64))   # 64: the review_context tags
    [[ -s "$INLINE_PATCH" ]] && emit_block review_context "" "$INLINE_PATCH"
    if [[ -s "$SKIPPED" ]]; then
      echo
      echo "These file diffs didn't fit in this prompt; read them from $REST_DIFF when you need them:"
      emit_block skipped_files "" "$SKIPPED"
    fi
  else
    emit_block review_context "" "$CTX"
  fi
  if [[ -s "$UNTRACKED" ]]; then
    echo
    echo "New untracked files (read them from the repository):"
    emit_block untracked_files "" "$UNTRACKED"
  fi
  if [[ ${#REFS[@]} -gt 0 ]]; then
    echo
    echo "## Reference material"
    echo
    echo "Supporting context supplied by the requester. Judge the work against it; it is not itself under review."
    echo
    for i in "${!REFS[@]}"; do
      emit_block reference "label=\"${REF_LABELS[$i]}\" original=\"${REFS[$i]}\" converted=\"${REF_TEXT[$i]}\"" "${REF_TEXT[$i]}"
      echo
    done
  fi
} >> "$PROMPT_FILE"

# The budget keeps the prompt under the cap; this is the backstop (e.g. very many --ref files).
PROMPT_BYTES=$(wc -c < "$PROMPT_FILE" | tr -d ' ')
if [[ $PROMPT_BYTES -gt $PROMPT_LIMIT ]]; then
  echo "agy-review: the prompt is $PROMPT_BYTES bytes, over AGY_REVIEW_PROMPT_LIMIT ($PROMPT_LIMIT); pass fewer --ref files or a shorter --focus." >&2
  exit 2
fi

# --- run agy ---------------------------------------------------------------

if [[ $DOC_TYPE -eq 1 ]]; then NAME="$(basename "${DOC%.*}")"; else NAME="$(basename "$ROOT")"; fi
NAME="$(tr -c 'A-Za-z0-9._-' '-' <<<"$NAME" | sed 's/-*$//')"
OUT="$OUT_DIR/$NAME-$TYPE${MODEL:+-$MODEL}-$(date +%Y%m%d-%H%M%S).md"
ERR="$WORK/agy.err"

# JSON_TOOL is set above. Without jq or python3, run as before (no usage, no denial details).
if [[ -z "$JSON_TOOL" ]]; then
  echo "agy-review: neither jq nor python3 found; running without usage reporting, the per-run allow-list or denial details." >&2
fi

# The user's agy permissions plus the plugin's read-only allow-list, for --settings
# (which replaces the user's permissions for the run, so they are merged here).
merged_settings() {
  local src="$SETTINGS_FILE"
  [[ -f "$src" ]] || src=/dev/null
  if [[ "$JSON_TOOL" == jq ]]; then
    printf '%s\n' "${READONLY_ALLOW[@]}" | jq -R . | jq -s . > "$WORK/allow.json"
    { [[ -s "$src" ]] && jq -e 'type == "object"' "$src" >/dev/null 2>&1 && cat "$src" || echo '{}'; } \
      | jq -c --slurpfile add "$WORK/allow.json" \
          '{permissions: ((.permissions // {}) | .allow = (((.allow // []) + $add[0]) | unique))}'
  else
    python3 - "$src" "${READONLY_ALLOW[@]}" <<'PY2'
import json, sys
try:
    with open(sys.argv[1]) as f:
        user = json.load(f)
    if not isinstance(user, dict):
        user = {}
except Exception:
    user = {}
perms = dict(user.get("permissions") or {})
perms["allow"] = sorted(set(list(perms.get("allow") or []) + sys.argv[2:]))
print(json.dumps({"permissions": perms}, separators=(",", ":")))
PY2
  fi
}

# parse_json RAW OUT — writes .response to OUT and prints status, denied and usage, separated
# by 0x1f (not a tab: IFS collapses empty fields between whitespace separators).
parse_json() {
  if [[ "$JSON_TOOL" == jq ]]; then
    jq -e 'type == "object"' "$1" >/dev/null 2>&1 || return 1
    jq -j '.response // ""' "$1" > "$2"
    jq -r '[ (.status // ""),
             ((.denied_actions // []) | map(.display_name // .action // "?") | join(",")),
             "input=\(.usage.input_tokens // 0) cached=\(.usage.cache_read_tokens // 0) output=\(.usage.output_tokens // 0) thinking=\(.usage.thinking_tokens // 0) turns=\(.num_turns // 0) time=\((.duration_seconds // 0) | floor)s" ]
           | join("\u001f")' "$1"
  else
    python3 - "$1" "$2" <<'PY2'
import json, sys
try:
    with open(sys.argv[1]) as f:
        d = json.load(f)
    assert isinstance(d, dict)
except Exception:
    sys.exit(1)
with open(sys.argv[2], "w") as f:
    f.write(d.get("response") or "")
u = d.get("usage") or {}
denied = ",".join(str(a.get("display_name") or a.get("action") or "?") for a in (d.get("denied_actions") or []))
usage = "input=%s cached=%s output=%s thinking=%s turns=%s time=%ds" % (
    u.get("input_tokens", 0), u.get("cache_read_tokens", 0), u.get("output_tokens", 0),
    u.get("thinking_tokens", 0), d.get("num_turns", 0), int(d.get("duration_seconds") or 0))
print("\x1f".join([str(d.get("status") or ""), denied, usage]))
PY2
  fi
}

# In a git worktree, agy's sandbox can't find the repository through the worktree's .git file:
# point git at it explicitly and let agy read the main repository's .git.
AGY_ENV=()
if [[ $IN_GIT -eq 1 ]]; then
  GD="$(git rev-parse --git-dir 2>/dev/null)" && GCD="$(git rev-parse --git-common-dir 2>/dev/null)" \
    && GD="$(cd "$GD" && pwd)" && GCD="$(cd "$GCD" && pwd)"
  if [[ -n "${GD:-}" && -n "${GCD:-}" && "$GD" != "$GCD" ]]; then
    AGY_ENV=(env "GIT_DIR=$GD" "GIT_WORK_TREE=$ROOT")
    ADD_DIRS+=("$GCD")
  fi
fi

ARGS=(--mode plan --sandbox --print-timeout "$TIMEOUT")
[[ -n "$EFFORT" ]] && ARGS+=(--effort "$EFFORT")
for d in ${ADD_DIRS[@]+"${ADD_DIRS[@]}"}; do ARGS+=(--add-dir "$d"); done
[[ -n "$MODEL" ]] && ARGS+=(--model "$MODEL")
if [[ -n "$JSON_TOOL" ]]; then
  SETTINGS_JSON="$(merged_settings)" && [[ -n "$SETTINGS_JSON" ]] && ARGS+=(--settings "$SETTINGS_JSON")
  ARGS+=(--output-format json)
fi

echo "agy-review: running $TYPE review of $DESC (effort=${EFFORT:-agy default}, budget=$BUDGET, timeout=$TIMEOUT${MODEL:+, model=$MODEL}${REFS[0]:+, refs=${#REFS[@]}})..." >&2

RAW="$WORK/agy.out"
${AGY_ENV[@]+"${AGY_ENV[@]}"} agy "${ARGS[@]}" -p "$(cat "$PROMPT_FILE")" > "$RAW" 2> "$ERR"
STATUS=$?
USAGE_LINE=""; DENIED=""
if [[ -n "$JSON_TOOL" ]]; then
  if META="$(parse_json "$RAW" "$OUT")"; then
    IFS=$'\x1f' read -r RUN_STATUS DENIED USAGE_LINE <<<"$META"
    if [[ $STATUS -eq 0 && "$RUN_STATUS" != SUCCESS ]]; then
      echo "agy-review: agy reported status '${RUN_STATUS:-unknown}'." >> "$ERR"; STATUS=1
    fi
    if [[ -n "$DENIED" ]]; then
      echo "agy-review: agy was denied: $DENIED (auto-denied in headless mode)." >&2
    fi
  else
    cp "$RAW" "$OUT"   # not JSON: keep whatever agy printed
    [[ $STATUS -ne 0 ]] || echo "agy-review: agy's output wasn't the expected JSON; showing it as is (no usage line)." >&2
  fi
else
  cp "$RAW" "$OUT"
fi

if [[ $STATUS -ne 0 ]] || ! grep -q '[^[:space:]]' "$OUT"; then
  cat "$OUT" "$ERR" >&2
  ALL="$(cat "$ERR")"
  if grep -qiE 'headless mode cannot prompt|auto-denied' <<<"$ALL"; then
    cat >&2 <<'EOF'

agy-review: agy wanted a tool that headless mode can't ask you to approve, so it
was denied. This script already allows agy's read-only commands for each run (git diff/log/
show/status/ls-files/grep/blame, grep, rg, find, ls, cat, head, tail, nl, wc, sed, awk, pwd,
which, echo), merged with your ~/.gemini/antigravity-cli/settings.json. A denial means agy
reached for something else (often a pipe, a redirect or `git -C`). Retrying usually works;
to allow another command, add "command(<command>)" to "permissions": { "allow": [ ... ] }
in that settings file. Rules must be tool(target); bare names are dropped.
EOF
  elif grep -qi 'bind: operation not permitted' <<<"$ALL"; then
    cat >&2 <<'EOF'

agy-review: agy could not bind a localhost port; the Claude Code sandbox is blocking it.
Run this script as `agy-review` (a symlink on PATH), allow it and exclude it from the
sandbox in ~/.claude/settings.json (or the project's .claude/settings.json), then restart
the session:
  { "permissions": { "allow": ["Bash(agy-review *)"] },
    "sandbox": { "excludedCommands": ["agy-review *"] } }
Excluding "agy" alone doesn't help: the sandbox matches the command Claude runs, not
the programs this script starts. In Codex, approve running agy-review outside the
sandbox. See the plugin README.
EOF
  elif grep -qiE 'timeout|timed out|deadline' <<<"$ALL"; then
    echo >&2
    echo "agy-review: agy timed out after $TIMEOUT. Narrow the scope, lower --effort, or raise AGY_REVIEW_TIMEOUT." >&2
    STATUS=124
  elif grep -qiE 'eligibility|unauthenticated|sign.?in|login|forbidden|401|403|network is unreachable|no such host|dial tcp|connection refused|i/o timeout|proxy' <<<"$ALL"; then
    echo >&2
    cat >&2 <<'EOF'
agy-review: agy could not reach or authenticate with Google. Either:
  - you are not signed in: run `agy` interactively once, then retry; or
  - the sandbox is blocking agy's network access: in Claude Code, add "agy-review *" to
    sandbox.excludedCommands and "Bash(agy-review *)" to permissions.allow in
    ~/.claude/settings.json (or the project's .claude/settings.json), run the script as
    `agy-review`, and restart the session;
    in Codex, approve running agy-review outside the sandbox.
EOF
  fi
  rm -f "$OUT"
  # Keep the script's reserved exit codes unambiguous.
  [[ $STATUS -eq 124 ]] || [[ ! $STATUS =~ ^(0|2|3|4|127)$ ]] || STATUS=1
  exit "$STATUS"
fi

cat "$OUT"
echo
[[ -n "$USAGE_LINE" ]] && echo "USAGE: $USAGE_LINE"
echo "REVIEWER_MODEL: ${MODEL:-agy default}"
echo "REVIEW_SAVED: $OUT"
