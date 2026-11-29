#!/usr/bin/env bash
#
# grandma-test — verify grandma's context-integrity invariants. Exit non-zero if any fail.
#
# The core promise: loading scope X injects exactly global/* + X/* (+ the project's own
# CLAUDE.md). No other scope's content, and no scope-specific concept baked into grandma
# core. This suite guards that so a context leak can never ship silently.
#
# Usage: grandma-test [scope]     (no arg = all scopes)
# Run it after adding/editing any scope, project, or core script. Bash (not zsh).

set -uo pipefail
ENGINE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ROOT="${GRANDMA_HOME:-$HOME/.grandma}"   # the user's private memory home
source "$ENGINE/lib/grandma-lib.sh"
ASSEMBLE="$ENGINE/lib/assemble.sh"

# Scope-agnostic runtime files that must NOT contain scope-specific content: the runtime
# scripts, and the generic prompts that run across all scopes.
CORE=(lib/grandma-launch.sh lib/grandma-lib.sh lib/grandma-rehydrate.sh lib/grandma-session-end.sh \
      lib/grandma-save.sh lib/grandma-ingest.sh lib/grandma-review.sh lib/grandma-search.sh \
      lib/grandma-update.sh lib/grandma-knit.sh lib/assemble.sh lib/grandma-peek.sh lib/grandma-gemini.sh \
      prompts/distiller.md prompts/onboard.md prompts/ingest.md prompts/new-scope.md \
      prompts/capture.md lib/grandma-watch.sh prompts/watch-digest.md prompts/watch-report.md \
      prompts/peek.md prompts/peek-rules.md lib/grandma-peek-engine.py lib/grandma-peek-rules.py)

fail=0
pass() { printf '  \033[32mok\033[0m   %s\n' "$1"; }
bad()  { printf '  \033[31mFAIL\033[0m %s\n' "$1"; fail=1; }
skip() { printf '  \033[2mskip\033[0m %s\n' "$1"; }

# Home-dependent checks only run when a memory home exists (fresh installs / CI have none)
HOME_OK=0
[[ -d "$ROOT" && -d "$ROOT/global" ]] && HOME_OK=1

# scopes to check
SCOPES=()
if [[ $# -gt 0 ]]; then SCOPES=("$1")
else while IFS= read -r s; do [[ -n "$s" ]] && SCOPES+=("$s"); done < <(list_scopes); fi

# ---- 1. Isolation: each scope bundle contains only global/ + <scope>/ ----
echo "== 1. isolation (bundle = global + scope only) =="
if [[ "$HOME_OK" == "0" ]]; then skip "no memory home at $ROOT (run grandma init)"; SCOPES=(); fi
for sc in ${SCOPES[@]+"${SCOPES[@]}"}; do
  leaked=""
  for mode in "" "--full" "--writing"; do
    bundle="$("$ASSEMBLE" "$sc" $mode 2>/dev/null || true)"
    while IFS= read -r p; do
      [[ -z "$p" ]] && continue
      if [[ "$p" != global/* && "$p" != "$sc"/* ]]; then leaked+="$p($mode) "; fi
    done < <(printf '%s\n' "$bundle" | grep -oE '^----- BEGIN [^ ]+' | sed 's/^----- BEGIN //')
  done
  if [[ -n "$leaked" ]]; then bad "scope '$sc' bundle leaks: $leaked"; else pass "scope '$sc' isolated"; fi
done

# ---- 2. Core purity: no scope NAME hardcoded in core logic (comments excluded) ----
echo "== 2. core purity (no scope names in core logic) =="
# A sweater named after an ordinary word (`work`, `writing`) also matches prompt prose, and grep
# cannot tell prose in a string from logic. purity-allow.txt in the memory home lists sweater
# names the user has looked at and accepted, one per line, so the check stays strict for the rest.
ALLOW="$ROOT/purity-allow.txt"
allscopes=()
while IFS= read -r s; do
  [[ -n "$s" ]] || continue
  if [[ -f "$ALLOW" ]] && grep -qxF "$s" "$ALLOW"; then skip "'$s' is in purity-allow.txt"; continue; fi
  allscopes+=("$s")
done < <(list_scopes)
namehit=0
for f in "${CORE[@]}"; do
  [[ -f "$ENGINE/$f" ]] || continue
  # strip comments (full-line, and trailing ` # ...` in scripts), then look for any literal scope
  # name as a word. A match that is all uppercase is an engine identifier ($HOME, GRANDMA_HOME),
  # never a scope literal: those are lowercase because they name a directory.
  noncomment="$(grep -vE '^[[:space:]]*#' "$ENGINE/$f")"
  [[ "$f" == *.sh ]] && noncomment="$(printf '%s\n' "$noncomment" | sed -E 's/[[:space:]]+#[[:space:]].*$//')"
  for sc in ${allscopes[@]+"${allscopes[@]}"}; do
    if printf '%s\n' "$noncomment" | grep -ioE "\b${sc}\b" | grep -q '[a-z]'; then
      bad "core '$f' hardcodes scope name '$sc' in logic (prose, not logic? add '$sc' to $ALLOW)"; namehit=1
    fi
  done
done
[[ "$namehit" == "0" ]] && pass "no scope names in core logic"

# ---- 3. Core purity: curated scope-jargon denylist absent from core ----
echo "== 3. core purity (no scope-jargon in core) =="
jarghit=0
for den in "$ENGINE/test/core-denylist.txt" "$ROOT/denylist.txt"; do
  [[ -f "$den" ]] || continue
  while IFS= read -r term; do
    [[ -z "$term" || "$term" == \#* ]] && continue
    for f in "${CORE[@]}"; do
      [[ -f "$ENGINE/$f" ]] || continue
      if grep -iqF "$term" "$ENGINE/$f"; then bad "core '$f' contains scope-jargon '$term'"; jarghit=1; fi
    done
  done < "$den"
done
[[ "$jarghit" == "0" ]] && pass "core free of denylisted jargon"

# ---- 4. Secrets: no tokens/keys in tracked memory or config ----
echo "== 4. secrets (none in memory/config) =="
scan_dirs="$ENGINE/prompts $ENGINE/templates $ENGINE/lib"
[[ "$HOME_OK" == "1" ]] && scan_dirs="$scan_dirs $ROOT"
sechit="$(grep -rElED --include='*.md' --include='*.json' \
  'eyJ[A-Za-z0-9_-]{20}|__client=[A-Za-z0-9]|__session=[A-Za-z0-9]|BEGIN [A-Z ]*PRIVATE KEY|Bearer [A-Za-z0-9._-]{20}' \
  $scan_dirs 2>/dev/null | grep -v '/proposals/' | grep -v '/.git/' || true)"
if [[ -n "$sechit" ]]; then bad "possible secret in: $sechit"; else pass "no secrets in memory/config"; fi

# ---- 5. Frontmatter: scope: tag matches the folder ----
echo "== 5. frontmatter (scope tag matches folder) =="
fmhit=0
check_fm() { # dir, expected-lower
  local d="$1" exp="$2" f tag
  for f in "$ROOT/$d"/*.md; do
    [[ -f "$f" ]] || continue
    tag="$(grep -m1 -E '^scope:' "$f" 2>/dev/null | sed 's/^scope:[[:space:]]*//' | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
    [[ -z "$tag" ]] && continue
    if [[ "$tag" != "$exp" ]]; then bad "$d/$(basename "$f") has scope:'$tag' (expected '$exp')"; fmhit=1; fi
  done
}
if [[ "$HOME_OK" == "0" ]]; then skip "no memory home"; fi
[[ "$HOME_OK" == "1" ]] && check_fm global global
[[ "$HOME_OK" == "1" ]] && for sc in ${allscopes[@]+"${allscopes[@]}"}; do check_fm "$sc" "$(printf '%s' "$sc" | tr '[:upper:]' '[:lower:]')"; done
[[ "$fmhit" == "0" ]] && pass "frontmatter scope tags match folders"

# ---- 6. INDEX: referenced files exist (no dangling pointers) ----
echo "== 6. INDEX (no dangling references) =="
idxhit=0
[[ "$HOME_OK" == "0" ]] && skip "no memory home"
if [[ -f "$ROOT/INDEX.md" ]]; then
  while IFS= read -r ref; do
    [[ -z "$ref" ]] && continue
    [[ -f "$ROOT/$ref" ]] || { bad "INDEX references missing file: $ref"; idxhit=1; }
  done < <(grep -oE '\[[A-Za-z0-9_./-]+\.md\]' "$ROOT/INDEX.md" | tr -d '[]')
fi
[[ "$idxhit" == "0" ]] && pass "INDEX references all resolve"

# ---- 7. Auto-distill recursion guard present (prevents the SessionEnd cascade) ----
echo "== 7. auto-distill recursion guard =="
rg_ok=1
# The SessionEnd hook must bail when GRANDMA_DISTILLING is set, and must set it when spawning.
grep -q 'GRANDMA_DISTILLING.*==.*1.*exit 0\|GRANDMA_DISTILLING:-0.*==.*1' "$ENGINE/lib/grandma-session-end.sh" 2>/dev/null || { bad "grandma-session-end.sh missing GRANDMA_DISTILLING guard (recursion risk)"; rg_ok=0; }
grep -q 'GRANDMA_DISTILLING=1' "$ENGINE/lib/grandma-session-end.sh" 2>/dev/null || { bad "grandma-session-end.sh does not set GRANDMA_DISTILLING when spawning the distill"; rg_ok=0; }
grep -q 'GRANDMA_DISTILLING=1 claude -p' "$ENGINE/lib/grandma-save.sh" 2>/dev/null || { bad "grandma-save.sh --auto does not guard its claude -p with GRANDMA_DISTILLING"; rg_ok=0; }
[[ "$rg_ok" == "1" ]] && pass "auto-distill recursion guard in place"

# ---- 8. Auto-distill circuit breaker present (airbag: bounds any runaway) ----
echo "== 8. auto-distill circuit breaker =="
if grep -q 'CIRCUIT BREAKER' "$ENGINE/lib/grandma-save.sh" 2>/dev/null && grep -q 'GRANDMA_AUTOSAVE_CAP' "$ENGINE/lib/grandma-save.sh" 2>/dev/null; then
  pass "circuit breaker present"
else
  bad "grandma-save.sh --auto missing circuit breaker (runaway airbag)"
fi

# ---- 9. Distiller transcript is repo-local (sandbox-readable by headless claude -p) ----
echo "== 9. distiller transcript is sandbox-readable =="
if grep -q 'readable="\$ROOT/\.distill' "$ENGINE/lib/grandma-save.sh" 2>/dev/null; then
  pass "distiller readable transcript is repo-local"
else
  bad "grandma-save.sh readable transcript not under \$ROOT/.distill (headless claude -p can't read it)"
fi

# ---- 10. Capture doctrine wired into launch and exit distill ----
echo "== 10. capture doctrine (passive learning) =="
cap_ok=1
[[ -f "$ENGINE/prompts/capture.md" ]] || { bad "prompts/capture.md missing"; cap_ok=0; }
grep -q 'seven categories' "$ENGINE/prompts/capture.md" 2>/dev/null || { bad "capture.md lacks the category doctrine"; cap_ok=0; }
grep -q 'prompts/capture.md' "$ENGINE/lib/grandma-launch.sh" 2>/dev/null || { bad "launch does not inject capture.md"; cap_ok=0; }
grep -q 'prompts/capture.md' "$ENGINE/lib/grandma-save.sh" 2>/dev/null || { bad "grandma-save.sh sweep does not load capture.md"; cap_ok=0; }
grep -q -- '--add-dir "\$ROOT"' "$ENGINE/lib/grandma-launch.sh" 2>/dev/null || { bad "launch missing --add-dir for the memory repo (captures can't write)"; cap_ok=0; }
[[ "$cap_ok" == "1" ]] && pass "capture doctrine present and wired (launch + sweep + writable repo)"

# ---- 11. Watch machinery is guarded (no runaway LLM, no leaks) ----
echo "== 11. watch machinery guards =="
st_ok=1
[[ -x "$ENGINE/lib/grandma-watch.sh" ]] || { bad "grandma-watch.sh missing or not executable"; st_ok=0; }
grep -q 'GRANDMA_DISTILLING=1' "$ENGINE/lib/grandma-watch.sh" 2>/dev/null || { bad "watch LLM calls not guarded with GRANDMA_DISTILLING"; st_ok=0; }
grep -q 'DIGEST_CAP' "$ENGINE/lib/grandma-watch.sh" 2>/dev/null || { bad "watch digests have no per-tick cap"; st_ok=0; }
grep -q 'tick.lock' "$ENGINE/lib/grandma-watch.sh" 2>/dev/null || { bad "watch tick has no lockfile (concurrent ticks)"; st_ok=0; }
if [[ "$HOME_OK" == "1" ]]; then grep -q '^watches/' "$ROOT/.gitignore" 2>/dev/null || { bad "watches/ not gitignored in memory home"; st_ok=0; }; fi
[[ -f "$ENGINE/prompts/watch-digest.md" && -f "$ENGINE/prompts/watch-report.md" ]] || { bad "watch prompts missing"; st_ok=0; }
grep -q 'grandma-watch.sh" tick' "$ENGINE/lib/grandma-launch.sh" 2>/dev/null || { bad "launch does not tick active watches"; st_ok=0; }
[[ "$st_ok" == "1" ]] && pass "watch machinery guarded (cap, lock, distill-guard, gitignore, wired)"

# ---- 12. Engine purity: no personal data in the public engine ----
echo "== 12. engine contains no personal data =="
pd_ok=1
# pattern assembled from parts so this file never matches itself
pn="an""shu"
hits="$(grep -rniE --exclude-dir=__pycache__ "$pn" "$ENGINE/lib" "$ENGINE/prompts" "$ENGINE/bin" "$ENGINE/templates" 2>/dev/null | grep -v 'grandma-test.sh' || true)"
[[ -n "$hits" ]] && { bad "personal name in engine: $(echo "$hits" | head -3)"; pd_ok=0; }
up="/Use""rs/"
hits2="$(grep -rn "$up" "$ENGINE/lib" "$ENGINE/prompts" "$ENGINE/bin" "$ENGINE/templates" 2>/dev/null | grep -v 'grandma-test.sh' || true)"
[[ -n "$hits2" ]] && { bad "hardcoded user path in engine: $(echo "$hits2" | head -3)"; pd_ok=0; }
[[ "$pd_ok" == "1" ]] && pass "engine free of personal names and user paths"

# ---- 13. Only a real sweater can be loaded, and only its own proposals ----
# Both halves of this were invisible to the suite before: the isolation check (1) only ever
# tests names that list_scopes returns, so a directory it excludes could resolve as a
# sweater and assemble anything sitting in it, and nothing looked at proposal filenames.
echo "== 13. scope resolution (non-sweaters rejected, proposals not shared) =="
sr_ok=1
grep -q 'done < <(list_scopes)' "$ENGINE/lib/grandma-lib.sh" 2>/dev/null || { bad "resolve_scope_dir does not resolve through list_scopes (any directory can load as a sweater)"; sr_ok=0; }
grep -q 'canonical_scope' "$ENGINE/lib/grandma-save.sh" 2>/dev/null || { bad "save.sh names proposals from the typed scope, not the sweater's own spelling (case-mismatched proposals go unseen)"; sr_ok=0; }
for f in lib/grandma-review.sh lib/grandma-launch.sh; do
  grep -qE '\$\{?SCOPE\}?"?\*\.md|\$FILE"\*\.md' "$ENGINE/$f" 2>/dev/null && { bad "$f still globs proposals on a bare scope prefix (a sweater matches longer sweater names)"; sr_ok=0; }
done
if [[ "$HOME_OK" == "1" ]]; then
  for d in proposals watches; do
    [[ -d "$ROOT/$d" ]] || continue
    if (cd "$ENGINE" && ROOT="$ROOT" bash -c '. lib/grandma-lib.sh; resolve_scope_dir "'"$d"'"' >/dev/null 2>&1); then
      bad "'$d' resolves as a sweater (loading it would assemble content from every scope)"; sr_ok=0
    fi
  done
fi
[[ "$sr_ok" == "1" ]] && pass "only real sweaters resolve, and proposals are matched per sweater"

# ---- 14. Installed hooks survive a shell (names with spaces and parentheses) ----
echo "== 14. hook commands are shell-safe =="
hq_ok=1
grep -q 'hook_cmd' "$ENGINE/lib/grandma-lib.sh" 2>/dev/null || { bad "no hook_cmd helper (hook args are interpolated raw)"; hq_ok=0; }
grep -q "printf '%q'" "$ENGINE/lib/grandma-lib.sh" 2>/dev/null || { bad "hook_cmd does not quote its arguments"; hq_ok=0; }
for f in install_rehydrate_hook install_session_end_hook install_precompact_hook; do
  grep -A6 "^$f()" "$ENGINE/lib/grandma-launch.sh" 2>/dev/null | grep -q 'hook_cmd' \
    || { bad "$f builds its command without hook_cmd (a project name with a space breaks it silently)"; hq_ok=0; }
done
grep -q 'def same_script:' "$ENGINE/lib/grandma-lib.sh" 2>/dev/null || { bad "install_hook does not prune a stale entry for the same script (a broken command would survive the fix)"; hq_ok=0; }
[[ "$hq_ok" == "1" ]] && pass "hook commands are quoted, and a stale entry is replaced not duplicated"

# ---- 15. Knit is guarded: nothing leaves without a strip, a look, and a yes ----
echo "== 15. knit guards (share is stripped, confirmed, and never blocks launch) =="
kn_ok=1
[[ -x "$ENGINE/lib/grandma-knit.sh" ]] || { bad "grandma-knit.sh missing or not executable"; kn_ok=0; }
grep -q 'strip_personal' "$ENGINE/lib/grandma-knit.sh" 2>/dev/null || { bad "knit share does not strip the personal scope"; kn_ok=0; }
grep -q 'poll.lock' "$ENGINE/lib/grandma-knit.sh" 2>/dev/null || { bad "knit poll has no lockfile (a stalled poll would spawn siblings)"; kn_ok=0; }
grep -q 'run_bounded' "$ENGINE/lib/grandma-knit.sh" 2>/dev/null || { bad "knit poll does not cap its network call"; kn_ok=0; }
grep -q 'GRANDMA_NO_KNIT_CHECK' "$ENGINE/lib/grandma-lib.sh" 2>/dev/null || { bad "the knit launch banner has no opt-out"; kn_ok=0; }
grep -q 'grandma_knit_notice' "$ENGINE/lib/grandma-launch.sh" 2>/dev/null || { bad "launch does not surface waiting knit shares"; kn_ok=0; }
# The ignore rule only has to hold once knit has actually been used: a home created before
# knit shipped has no .knit/ line and no .knit dir either, and the share path adds the rule
# before it writes the first clone.
if [[ "$HOME_OK" == "1" && -d "$ROOT/.knit" ]]; then
  grep -q '^.knit/' "$ROOT/.gitignore" 2>/dev/null || { bad ".knit/ not gitignored in memory home (share clones would land in memory history)"; kn_ok=0; }
fi
[[ "$kn_ok" == "1" ]] && pass "knit guarded (strip, lock, bounded poll, opt-out, wired, gitignored)"

# ---- 16. No grep can fall back to stdin: every glob operand is backed by /dev/null ----
# A glob is not guaranteed to match. With `shopt -s nullglob` set anywhere up the call stack it
# expands to nothing, and a grep with no file operand reads STDIN — which on a terminal means the
# whole CLI hangs, printing nothing, with no clue why. That shipped: the launch-time review offer
# went silent forever on any memory home holding a directory without .md files. A /dev/null operand
# (not the `2>/dev/null` redirect, which is why the redirects are stripped before looking) makes the
# operand list non-empty in every case.
# This is a lint, and it only claims the common form: a grep whose file operand is a glob rooted in a
# variable ("$dir"/*.md), which is how every path glob in this engine is written. Anchoring on the
# variable is what keeps it off a grep whose PATTERN happens to contain /* — flagging that would be a
# false alarm in a pre-commit hook, which is the way this kind of check usually does more harm than
# good. It therefore does NOT see a bare glob (grep x *.md), a second grep later on the same line, or
# the same stdin fallback in cat or awk. There are none of those today, and the behavioural test in
# test/cmd_review.sh is what actually pins the hang. Comment lines are skipped, and a /dev/null that
# appears only in a comment does not count, because a note must not be able to silence the check.
echo "== 16. no grep reads stdin by accident (glob operands are /dev/null-backed) =="
gs_ok=1
for f in "$ENGINE"/lib/*.sh "$ENGINE/bin/grandma" "$ENGINE/hooks/pre-commit" "$ENGINE/install.sh"; do
  [[ -f "$f" ]] || continue
  while IFS= read -r line; do
    trimmed="${line#"${line%%[![:space:]]*}"}"        # leading blanks off (the grep -n prefix stays)
    case "${trimmed#*:}" in [\#]*) continue ;; esac   # a commented-out example is not shipped logic
    code="${line%%#*}"                                # a trailing comment is not code either
    # the glob has to still be in the code, not only in the comment we just cut
    printf '%s' "$code" | grep -qE '\$[^[:space:]]*/"?\*' || continue
    case "$(printf '%s' "$code" | sed 's/[0-9]*>&*[[:space:]]*\/dev\/null//g')" in
      *'/dev/null'*) continue ;;                      # a real operand, not the 2>/dev/null redirect
    esac
    bad "$(basename "$f"): grep with an unbacked glob operand can read stdin and hang: $trimmed"
    gs_ok=0
  done < <(grep -nE 'grep' "$f" 2>/dev/null | grep -E '\$[^[:space:]]*/"?\*' || true)
done
[[ "$gs_ok" == "1" ]] && pass "every grep glob operand is backed by /dev/null (cannot fall back to stdin)"

# ---- 17. The bundle never depends on fitting in argv, and the doctrine says where logs go ----
# Two kernel limits capped memory for reasons that have nothing to do with how much memory is
# sensible: Linux caps ONE argument at MAX_ARG_STRLEN (131072 bytes, hardcoded, unrelated to
# ARG_MAX), and BSD caps argv plus envp together at ARG_MAX. The bundle used to ride as a single
# argument, so a large home died on the shell's "Argument list too long" moments after grandma
# announced that memory had loaded. A reported home hit that at 1,040,331 bytes.
# Two things keep it fixed and each can regress silently, so both are pinned here.
# (a) The launcher must prefer the file transport and must refuse with its own message when it
#     cannot, rather than attempting an exec the kernel will reject.
# (b) The capture doctrine must NAME the rotating log path. Told only to use "the sweater's log",
#     a model writes <sweater>/log.md, which lands in the always-loaded tier and grows forever.
#     That is what produced the oversized home, so the wording is load-bearing, not cosmetic.
echo "== 17. memory size is not bounded by argv, and logs are routed to the rotating tier =="
bl_ok=1
grep -q 'append-system-prompt-file' "$ENGINE/lib/grandma-launch.sh" 2>/dev/null || {
  bad "launcher does not use --append-system-prompt-file: memory is capped by an argv limit"; bl_ok=0; }
grep -q 'oversized_bundle_error' "$ENGINE/lib/grandma-lib.sh" 2>/dev/null || {
  bad "no oversized-bundle refusal: the shell would report the failure instead"; bl_ok=0; }
grep -q 'prepare_sysprompt' "$ENGINE/lib/grandma-launch.sh" 2>/dev/null || {
  bad "launcher does not route its system prompt through prepare_sysprompt"; bl_ok=0; }
grep -q 'MAX_ARG_STRLEN\|131072' "$ENGINE/lib/grandma-lib.sh" 2>/dev/null || {
  bad "argv limit helper does not account for the Linux per-argument cap"; bl_ok=0; }
grep -q 'run_bounded' "$ENGINE/lib/grandma-lib.sh" 2>/dev/null || {
  bad "the launch-time capability probe is not bounded: an unresponsive CLI would hang the launch"; bl_ok=0; }
# No engine file may hand a prompt to the CLI on argv. grandma-lib.sh is the one exception: it
# holds the guarded fallback, which checks the size first. Every other site goes through
# prepare_sysprompt, so a new caller cannot quietly reintroduce the cap for its own path.
# grandma-lib.sh holds the guarded fallback; grandma-test.sh is this checker and contains the
# pattern as data, so neither is a caller and neither is scanned.
for _f in "$ENGINE"/lib/*.sh; do
  case "$(basename "$_f")" in grandma-lib.sh|grandma-test.sh) continue ;; esac
  if grep -q -- '--append-system-prompt "' "$_f" 2>/dev/null; then
    bad "$(basename "$_f"): passes a system prompt on argv; use prepare_sysprompt"; bl_ok=0
  fi
done
grep -qE 'log/<?YYYY|log/<date>|log/<YYYY' "$ENGINE/prompts/capture.md" 2>/dev/null || {
  bad "capture doctrine does not name log/<date>.md: captures will land in the always-loaded tier"; bl_ok=0; }
grep -q 'log.md' "$ENGINE/prompts/capture.md" 2>/dev/null || {
  bad "capture doctrine does not warn against a flat log.md"; bl_ok=0; }
[[ "$bl_ok" == "1" ]] && pass "bundle transport is file-based, guarded, and logs route to log/<date>.md"

# ---- 18. A sweater's MCP binding keeps the promises it makes ----
# Unbound providers fall through to the account's connectors by design. What must never happen is
# a sweater that asked for strict losing it: --mcp-config ADDS servers to whatever the CLI already
# has, and only --strict-mcp-config makes it replace them. So any file that passes a composed
# config must also carry the strict flag and read MCP_STRICT to decide it. And nothing may ever be
# registered at the CLI's user scope, because that loads in every sweater, strict or not.
echo "== 18. a sweater's MCP binding keeps its strict setting and never leaks through user scope =="
mc_ok=1
# Comments are stripped first. A note that merely mentions the flag must not be able to satisfy
# this check, which is the same reason invariant 16 strips them: the first version of this passed
# happily with the real flag deleted, because the paragraph above it still said the word.
for _f in "$ENGINE"/lib/*.sh; do
  case "$(basename "$_f")" in grandma-test.sh) continue ;; esac
  _code="$(sed 's/#.*$//' "$_f" 2>/dev/null)"
  case "$_code" in
    *--mcp-config*)
      case "$_code" in
        *--strict-mcp-config*MCP_STRICT*|*MCP_STRICT*--strict-mcp-config*) ;;
        *) bad "$(basename "$_f"): passes --mcp-config without honouring a sweater's strict setting"
           mc_ok=0 ;;
      esac ;;
  esac
  # The CLI's own user config loads in every sweater, so the engine must never put one there.
  case "$_code" in
    *"--scope user"*|*"-s user"*)
      bad "$(basename "$_f"): registers an MCP server at user scope, where every sweater loads it"
      mc_ok=0 ;;
  esac
done
[[ "$mc_ok" == "1" ]] && pass "a strict sweater always gets strict mode, and nothing is registered at user scope"

# ---- 19. The gate runs the suite in a clean git environment ----
# Git exports GIT_DIR to every hook, and every process the hook spawns inherits it. GIT_DIR is
# not a hint: with it set, git ignores the directory you are standing in. The suite seeds sandbox
# memory homes with `cd $sandbox && git init && git add -A && git commit`, so under the hook those
# ran against THIS repository — a chain of `fixture: seed memory home` commits landing on the
# branch being committed, once per fixture, silently. It also meant the gate could never pass,
# because smoke and onboard assert a repo in the sandbox that had gone to the real one: the suite
# was green by hand and red under `git commit`, which reads as "my change broke the tests".
# Nothing in the suite can catch this, because the suite is what gets sabotaged — so the check is
# on the hook itself. GIT_DIR alone would fix today's symptom; the rest are unset because they
# redirect git the same way and a future test would meet them the same way.
echo "== 19. pre-commit gate runs the suite in a clean git environment =="
pc="$ENGINE/hooks/pre-commit"
if [[ ! -f "$pc" ]]; then
  skip "no hooks/pre-commit in this checkout"
else
  pc_ok=1
  pc_code="$(grep -vE '^[[:space:]]*#' "$pc")"
  for v in GIT_DIR GIT_INDEX_FILE GIT_WORK_TREE GIT_OBJECT_DIRECTORY; do
    printf '%s\n' "$pc_code" | grep -qE "^[[:space:]]*unset .*\b$v\b|\\\\$" \
      || { bad "hooks/pre-commit does not unset $v (the suite's fixtures would commit to this repo)"; pc_ok=0; }
  done
  printf '%s\n' "$pc_code" | grep -q 'unset GIT_DIR' \
    || { bad "hooks/pre-commit has no 'unset GIT_DIR' line at all"; pc_ok=0; }
  # The repo must be resolved BEFORE the unset: inside a linked worktree, `git rev-parse
  # --show-toplevel` needs git's own variables to answer correctly.
  if printf '%s\n' "$pc_code" | grep -q 'show-toplevel'; then
    r_ln="$(printf '%s\n' "$pc_code" | grep -n 'show-toplevel' | head -n1 | cut -d: -f1)"
    u_ln="$(printf '%s\n' "$pc_code" | grep -n 'unset GIT_DIR' | head -n1 | cut -d: -f1)"
    [[ -n "$r_ln" && -n "$u_ln" && "$r_ln" -lt "$u_ln" ]] \
      || { bad "hooks/pre-commit unsets GIT_DIR before resolving the repo root (breaks in a worktree)"; pc_ok=0; }
  fi
  [[ "$pc_ok" == "1" ]] && pass "the gate cannot commit its own fixtures to this repo"
fi

echo
if [[ "$fail" == "0" ]]; then echo "grandma-test: ALL PASS"; else echo "grandma-test: FAILURES ABOVE"; fi
exit "$fail"
