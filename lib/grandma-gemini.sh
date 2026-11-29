#!/usr/bin/env bash
#
# grandma gemini: the same remembered session, run in Gemini CLI instead of Claude Code.
#
# Usage:
#   grandma gemini <sweater> [project] [task words...] [--full] [--writing] [-- <gemini flags>]
#
# How each job maps onto Gemini CLI:
#   load     The assembled memory is written as GEMINI.md into a private temp folder, and that
#            folder is passed with --include-directories. Gemini reads it as a context file,
#            and rebuilds that context after it compresses the chat, so the memory survives
#            compression. Nothing is written into the project or into ~/.gemini.
#   write    The memory home is passed with --include-directories too, so captures can land.
#   project  A known project's CLAUDE.md is added to the same context file, since Gemini only
#            reads GEMINI.md on its own.
#   end      The session is wrapped, not exec'd. On a clean exit the session's own Gemini
#            transcript is distilled and a review is offered. On a closed window it is
#            distilled in the background, as the Claude path does.
# Not done here: onboarding a new project (use the Claude path), sweater MCP servers, and the
# mid-task checkpoint, because Gemini's PreCompress hook cannot inject anything.

set -euo pipefail

ENGINE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export GRANDMA_ENGINE="$ENGINE"
ROOT="${GRANDMA_HOME:-$HOME/.grandma}"
ASSEMBLE="$ENGINE/lib/assemble.sh"
source "$ENGINE/lib/grandma-lib.sh"

GEMINI_BIN="${GRANDMA_GEMINI_BIN:-gemini}"
# Where Gemini keeps its chats. GEMINI_CLI_HOME moves it, and the tests rely on that.
GEMINI_DATA="${GEMINI_CLI_HOME:-$HOME}/.gemini"

usage() {
  echo "usage: grandma gemini <sweater> [project] [task...] [--full] [--writing] [-- <gemini flags>]" >&2
}

# ---- parse args ----
SCOPE=""; PROJECT=""; TASK=(); PASS=(); PASSTHRU=(); ddash=0
for arg in "$@"; do
  if [[ "$ddash" == "1" ]]; then PASSTHRU+=("$arg"); continue; fi
  case "$arg" in
    --) ddash=1 ;;
    --full|--writing) PASS+=("$arg") ;;
    -h|--help) usage; exit 0 ;;
    -*) echo "unknown flag: $arg (forward gemini flags after --)" >&2; exit 2 ;;
    *)
      if [[ -z "$SCOPE" && "$arg" != *" "* ]]; then SCOPE="$arg"
      elif [[ -z "$SCOPE" ]]; then usage; exit 2
      elif [[ -z "$PROJECT" && ${#TASK[@]} -eq 0 && "$arg" != *" "* ]]; then PROJECT="$arg"
      else TASK+=("$arg"); fi ;;
  esac
done
[[ -n "$SCOPE" ]] || { usage; exit 2; }

if ! resolve_scope_dir "$SCOPE" >/dev/null 2>&1; then
  echo "no sweater '$SCOPE' yet. Run 'grandma' to knit one, then 'grandma gemini <sweater>'." >&2
  exit 1
fi
SCOPE_DIR="$(resolve_scope_dir "$SCOPE")"

LAUNCH_DIR=""; RP_NAME=""
if [[ -n "$PROJECT" ]]; then
  resolve_project "$SCOPE_DIR" "$PROJECT"
  case "$RP_STATUS" in
    OK)    LAUNCH_DIR="$RP_DIR" ;;
    AMBIG) echo "'$PROJECT' matches multiple projects in $SCOPE: $RP_CANDS" >&2
           echo "be more specific." >&2; exit 2 ;;
    NONE)  echo "'$PROJECT' is not a project in $SCOPE yet. Onboard it once with: grandma $SCOPE $PROJECT" >&2
           exit 1 ;;
  esac
fi

# ---- the memory, same text the Claude path appends to its system prompt ----
BUNDLE="$("$ASSEMBLE" "$SCOPE" ${PASS[@]+"${PASS[@]}"})"
FILE_COUNT="$(printf '%s\n' "$BUNDLE" | grep -c '^----- BEGIN ' || true)"
TOKENS=$(( ${#BUNDLE} / 4 ))

MEMORY="You are operating with a memory bundle for scope '$SCOPE'. Treat it as authoritative context about the user and this work context (their name and identity are in the bundle): follow the working preferences and writing style it describes, and use its facts/people/decisions. Do not echo the bundle back; just act on it.

$BUNDLE

$(cat "$ENGINE/prompts/capture.md")

The grandma memory repo is at $ROOT (it is one of your workspace directories, so you can write captures there)."

if [[ -n "$LAUNCH_DIR" && -f "$LAUNCH_DIR/CLAUDE.md" && ! -f "$LAUNCH_DIR/GEMINI.md" ]]; then
  MEMORY="$MEMORY

===== PROJECT INSTRUCTIONS ($RP_NAME, from its CLAUDE.md) =====
$(cat "$LAUNCH_DIR/CLAUDE.md")"
fi

BANNER="memory: $SCOPE loaded · $FILE_COUNT files · ~${TOKENS} tokens"
[[ -n "$LAUNCH_DIR" ]] && BANNER="$BANNER · project $RP_NAME"
CONFIRM="Before anything else, print exactly one short confirmation line in this shape, filling the hint from the loaded identity/facts (e.g. role + current focus):
  ▣ $BANNER — <3-6 word who-I-am-in-this-sweater hint>
Then"
if [[ ${#TASK[@]} -gt 0 ]]; then
  INIT="$CONFIRM address this task:

${TASK[*]}"
else
  INIT="$CONFIRM reply only with 'ready — what are we working on?' and wait for my task."
fi

if [[ "${GRANDMA_DRY_RUN:-0}" == "1" ]]; then
  echo "cli:          gemini ($GEMINI_BIN)" >&2
  if [[ -n "$LAUNCH_DIR" ]]; then
    echo "mode:         KNOWN project '$RP_NAME' → cd $LAUNCH_DIR" >&2
  fi
  echo "banner:       $BANNER" >&2
  echo "memory:       GEMINI.md in a private temp folder (${#MEMORY} chars), removed on exit" >&2
  echo "would launch: (cd ${LAUNCH_DIR:-.} && $GEMINI_BIN --include-directories <tmpdir>,$ROOT ${PASSTHRU[*]:-} -i <init>)" >&2
  echo "--- init prompt ---" >&2
  printf '%s\n' "$INIT" >&2
  exit 0
fi

command -v "$GEMINI_BIN" >/dev/null 2>&1 || {
  echo "gemini is not installed. Install it with: npm install -g @google/gemini-cli" >&2; exit 1; }

# ---- write the memory where only this session can read it ----
MEMDIR=""; MARKER=""
cleanup() {
  if [[ -n "${MEMDIR:-}" ]]; then rm -rf "$MEMDIR"; fi
  MEMDIR=""
  return 0
}
trap cleanup EXIT
MEMDIR="$(mktemp -d "${TMPDIR:-/tmp}/grandma-gemini.XXXXXX")"
chmod 700 "$MEMDIR"
( umask 077; printf '%s\n' "$MEMORY" > "$MEMDIR/GEMINI.md" )
# Anything newer than this is the session's own transcript.
MARKER="$MEMDIR/.started"; : > "$MARKER"

# newest_transcript: the Gemini chat this session wrote, or nothing.
newest_transcript() {
  local f best="" ; [[ -d "$GEMINI_DATA/tmp" ]] || return 0
  while IFS= read -r f; do
    [[ -z "$best" || "$f" -nt "$best" ]] && best="$f"
  done < <(find "$GEMINI_DATA/tmp" -path '*/chats/*.jsonl' -newer "$MARKER" 2>/dev/null)
  printf '%s' "$best"
}

distill() {   # distill <transcript> [foreground]
  local t="$1"
  [[ -n "$t" && -f "$t" ]] || return 0
  [[ "${GRANDMA_NO_AUTOSAVE:-0}" == "1" ]] && return 0
  if [[ "${2:-}" == "foreground" ]]; then
    "$ENGINE/lib/grandma-save.sh" "$SCOPE" ${RP_NAME:+"$RP_NAME"} --transcript "$t" --auto 2>/dev/null | tail -n1
  else
    nohup "$ENGINE/lib/grandma-save.sh" "$SCOPE" ${RP_NAME:+"$RP_NAME"} --transcript "$t" --auto >/dev/null 2>&1 &
    disown 2>/dev/null || true
  fi
}

# A hang-up that reaches only this wrapper does not reach gemini, and a foreground child would
# keep bash from running this trap until gemini exits on its own, leaving the memory file on
# disk. So gemini runs as a child bash waits on, and the trap hands the signal on to it.
GEMINI_PID=""
on_hangup() {
  if [[ -n "$GEMINI_PID" ]]; then
    kill -HUP "$GEMINI_PID" 2>/dev/null || true
    wait "$GEMINI_PID" 2>/dev/null || true
  fi
  distill "$(newest_transcript)"; cleanup; exit 129
}
trap on_hangup HUP TERM

grandma_splash "$SCOPE"
printf '  ⟳ %s\n  ⟳ launching Gemini CLI — she confirms memory in her first line\n\n' "$BANNER" >&2

[[ -n "$LAUNCH_DIR" ]] && cd "$LAUNCH_DIR"
export GRANDMA_SCOPE="$SCOPE" GRANDMA_PROJECT="${RP_NAME:-}" GRANDMA_LAUNCH_DIR="$PWD"
# Ctrl+C belongs to gemini (it cancels a turn). A no-op handler, not an ignore, so gemini still
# gets the default and the wrapper does not die and delete the memory mid-session.
trap ':' INT
# <&0 keeps the terminal as gemini's stdin: a background job otherwise gets /dev/null.
"$GEMINI_BIN" --include-directories "$MEMDIR,$ROOT" ${PASSTHRU[@]+"${PASSTHRU[@]}"} -i "$INIT" <&0 &
GEMINI_PID=$!
RC=0
while :; do
  RC=0; wait "$GEMINI_PID" || RC=$?
  kill -0 "$GEMINI_PID" 2>/dev/null || break   # a Ctrl+C interrupts the wait, not gemini
done
GEMINI_PID=""
trap - HUP TERM INT

# ---- after the session: distill it and offer the review ----
TRANSCRIPT="$(newest_transcript)"
cleanup
if [[ -z "$TRANSCRIPT" ]]; then
  exit "$RC"
fi
if [ -t 0 ] && [[ "${GRANDMA_NO_AUTOSAVE:-0}" != "1" ]]; then
  set +e
  printf '\n  🧶 grandma is looking over the session… (Ctrl+C to skip)\n' >&2
  proposal="$(distill "$TRANSCRIPT" foreground)"
  dirty="$(git -C "$ROOT" status --porcelain -- '*.md' 2>/dev/null | wc -l | tr -d ' ')"
  if [[ -n "$proposal" && -f "$proposal" ]] \
     && grep -qvE '^#|^[[:space:]]*$|No durable learnings|\(distiller failed\)' "$proposal" 2>/dev/null; then
    printf '  🧶 grandma drafted a proposal from this %s session. review it now? [Y/n] ' "$SCOPE" >&2
    read -r ans
    if [[ "${ans:-y}" =~ ^[Yy]?$ ]]; then exec "$ENGINE/lib/grandma-review.sh" --apply "$SCOPE"; fi
    printf '  🧶 left for later: grandma review %s\n' "$SCOPE" >&2
  else
    printf '  🧶 nothing new to remember from this session.\n' >&2
  fi
  [[ "${dirty:-0}" -gt 0 ]] && printf '  🧶 memory has %s uncommitted change(s): git -C %s diff\n' "$dirty" "$ROOT" >&2
  printf '\n' >&2
else
  distill "$TRANSCRIPT"
fi
exit "$RC"
