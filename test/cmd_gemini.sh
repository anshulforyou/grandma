#!/usr/bin/env bash
# Behavioral tests for `grandma gemini <sweater> [project]`. A fake gemini stands in for the real
# one: it records what it was handed, copies the memory file it was given (the launcher deletes
# it on exit), and writes a transcript in Gemini's own format so the distill path has one.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENGINE="$(cd "$HERE/.." && pwd)"
. "$HERE/lib/assert.sh"
. "$HERE/lib/fixture.sh"

GBIN="$ENGINE/bin/grandma"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
export GRANDMA_HOME="$TMP/home"; export SHELL="" GRANDMA_NO_SPLASH=1 GRANDMA_NO_UPDATE_CHECK=1
# Gemini's data dir goes to the sandbox, so nothing here can read or write the user's real one.
export GEMINI_CLI_HOME="$TMP/ghome"
make_fixture_home "$GRANDMA_HOME"

BIN="$TMP/bin"; mkdir -p "$BIN"
make_fake_claude "$BIN" >/dev/null
cat > "$BIN/gemini" <<'SHIM'
#!/usr/bin/env bash
out="${FAKE_GEMINI_OUT:?}"; mkdir -p "$out"
printf '%s\n' "$@" > "$out/args"
pwd > "$out/cwd"
prev=""
for a in "$@"; do
  if [ "$prev" = "--include-directories" ]; then
    printf '%s\n' "$a" > "$out/include"
    first="${a%%,*}"
    cp "$first/GEMINI.md" "$out/memory.md" 2>/dev/null
    ls -ld "$first" | cut -c1-10 > "$out/dirmode"
    ls -l "$first/GEMINI.md" | cut -c1-10 > "$out/filemode"
  fi
  prev="$a"
done
chats="$GEMINI_CLI_HOME/.gemini/tmp/proj/chats"; mkdir -p "$chats"
t="$chats/session-fake.jsonl"
{
  echo '{"sessionId":"s1","projectHash":"h1","startTime":"x","kind":"main"}'
  echo '{"id":"u0","type":"user","content":[{"text":"<session_context>\nMEMORY-SHOULD-NOT-BE-DISTILLED\n</session_context>"}]}'
  echo '{"id":"u1","type":"user","content":[{"text":"we deploy with fly now"}]}'
  echo '{"id":"g1","type":"gemini","content":"partial"}'
  echo '{"$set":{"lastUpdated":"y"}}'
  echo '{"id":"g1","type":"gemini","content":"noted, fly from now on"}'
} > "$t"
if [ "${FAKE_GEMINI_HANG:-0}" = 1 ]; then
  echo $$ > "$out/pid"
  trap 'echo hup >> "$out/signals"; exit 0' HUP
  trap 'echo int >> "$out/signals"' INT
  while :; do sleep 1; done
fi
exit "${FAKE_GEMINI_RC:-0}"
SHIM
chmod +x "$BIN/gemini"
export PATH="$BIN:$PATH"
OUT="$TMP/out"; export FAKE_GEMINI_OUT="$OUT"

section "gemini — dry run, plain and kebab sweater, known project"
capture env GRANDMA_DRY_RUN=1 "$GBIN" gemini globex
assert_rc 0 "grandma gemini globex (dry run) runs"
assert_contains "memory: globex loaded" "banner names the sweater"
assert_contains "cli:          gemini" "plan names the gemini CLI"
assert_not_contains "unbound variable" "survives set -u"
capture env GRANDMA_DRY_RUN=1 "$GBIN" gemini home-ops yard
assert_rc 0 "kebab sweater plus project runs"
assert_contains "memory: home-ops loaded" "kebab sweater memory loads, not split on the dash"
assert_contains "KNOWN project 'Yard'" "resolves the kebab sweater's project"

section "gemini — refusals"
capture "$GBIN" gemini
assert_rc 2 "no sweater prints usage"
capture "$GBIN" gemini nosuchsweater
assert_rc 1 "an unknown sweater is refused"
capture "$GBIN" gemini globex nope-not-real
assert_rc 1 "an unknown project points at the Claude onboarding"
assert_contains "grandma globex nope-not-real" "names the command that onboards it"
capture "$GBIN" gemini globex --bogus
assert_rc 2 "an unknown grandma flag is refused"

section "gemini — launch hands over exactly global plus this sweater"
rm -rf "$OUT"
capture env GRANDMA_NO_AUTOSAVE=1 "$GBIN" gemini globex </dev/null
assert_rc 0 "launch returns the CLI's exit code"
assert_file "$OUT/memory.md" "gemini received a GEMINI.md through --include-directories"
LAST_OUT="$(cat "$OUT/memory.md" 2>/dev/null)"
assert_contains "Go on GCP, Postgres" "globex facts are in the memory"
assert_contains "Test User" "global identity is in the memory"
assert_contains "grandma memory repo is at $GRANDMA_HOME" "the capture doctrine names the memory home"
assert_not_contains "trash goes out Sunday" "home-ops memory never reaches a globex session"
assert_not_contains "chose atlas for migrations" "on-demand memory stays out without --full"
LAST_OUT="$(cat "$OUT/include" 2>/dev/null)"
assert_contains ",$GRANDMA_HOME" "the memory home is a workspace dir, so captures can land"
LAST_OUT="$(cat "$OUT/args" 2>/dev/null)"
assert_contains "-i" "the confirmation prompt goes in as the opening turn"
assert_contains "memory: globex loaded" "the opening turn carries the banner"
LAST_OUT="$(cat "$OUT/dirmode" "$OUT/filemode" 2>/dev/null)"
assert_contains "drwx------" "the memory folder is private to the user"
assert_contains "-rw-------" "the memory file is private to the user"
mdir="$(sed -n 1p "$OUT/include" | cut -d, -f1)"
assert_no_file "$mdir" "the memory folder is removed when the session ends"

section "gemini — failing CLI still cleans up"
rm -rf "$OUT"
capture env GRANDMA_NO_AUTOSAVE=1 FAKE_GEMINI_RC=3 "$GBIN" gemini globex </dev/null
assert_rc 3 "the CLI's failure code comes through"
mdir="$(sed -n 1p "$OUT/include" | cut -d, -f1)"
assert_no_file "$mdir" "the memory folder is removed after a failed session too"

section "gemini — known project: launches there, carries its CLAUDE.md"
rm -rf "$OUT"
capture env GRANDMA_NO_AUTOSAVE=1 "$GBIN" gemini home-ops yard </dev/null
assert_rc 0 "project launch runs"
LAST_OUT="$(cat "$OUT/cwd")"
assert_contains "projects/yard" "the session starts in the project folder"
LAST_OUT="$(cat "$OUT/memory.md")"
assert_contains "home yard chores project" "the project's CLAUDE.md rides in the memory file"
assert_contains "trash goes out Sunday" "home-ops memory is loaded"
assert_not_contains "Go on GCP" "globex memory is not"

section "gemini — passthru flags reach gemini"
rm -rf "$OUT"
capture env GRANDMA_NO_AUTOSAVE=1 "$GBIN" gemini globex -- -m some-model </dev/null
LAST_OUT="$(cat "$OUT/args")"
assert_contains "some-model" "flags after -- are forwarded"

section "gemini transcript — readable for the distiller"
T="$GEMINI_CLI_HOME/.gemini/tmp/proj/chats/session-fake.jsonl"
capture bash -c '. "'"$ENGINE"'/lib/grandma-lib.sh"; extract_readable_transcript "'"$T"'" "'"$TMP"'/r.md"; cat "'"$TMP"'/r.md"'
assert_contains "USER: we deploy with fly now" "user turns come through"
assert_contains "ASSISTANT: noted, fly from now on" "the last copy of a streamed reply wins"
assert_not_contains "partial" "an earlier copy of the same reply is dropped"
assert_not_contains "MEMORY-SHOULD-NOT-BE-DISTILLED" "Gemini's session context, which holds the memory, is not fed back"
printf '%s\n' '{"type":"user","message":{"role":"user","content":"claude turn"}}' > "$TMP/c.jsonl"
capture bash -c '. "'"$ENGINE"'/lib/grandma-lib.sh"; extract_readable_transcript "'"$TMP"'/c.jsonl" "'"$TMP"'/c.md"; cat "'"$TMP"'/c.md"'
assert_contains "USER: claude turn" "Claude transcripts read exactly as before"

section "gemini — exit distill uses this session's Gemini transcript"
rm -rf "$OUT" "$GRANDMA_HOME/proposals/globex-session-fake.md"
capture env "$GBIN" gemini globex </dev/null
assert_rc 0 "launch with autosave runs"
wait_until 15 'test -f "$GRANDMA_HOME/proposals/globex-session-fake.md"'
assert_file "$GRANDMA_HOME/proposals/globex-session-fake.md" "the session's own Gemini transcript was distilled into a proposal"
# shellcheck disable=SC2034  # read by assert helpers from test/lib/assert.sh
LAST_OUT="$(cat "$GRANDMA_HOME/proposals/globex-session-fake.md" 2>/dev/null)"
assert_contains "scope=globex" "the proposal is filed under the launched sweater"

section "gemini — a hang-up sent to grandma alone still ends gemini and removes the memory"
# Found live: a hang-up that reached only the wrapper left gemini running and the memory on disk.
rm -rf "$OUT"
env GRANDMA_NO_AUTOSAVE=1 FAKE_GEMINI_HANG=1 "$GBIN" gemini globex </dev/null >/dev/null 2>&1 &
wpid=$!
wait_until 10 'test -s "$OUT/pid"'
gpid="$(cat "$OUT/pid" 2>/dev/null)"
mdir="$(sed -n 1p "$OUT/include" 2>/dev/null | cut -d, -f1)"
kill -INT "$wpid" 2>/dev/null
sleep 1
if kill -0 "$wpid" 2>/dev/null; then ok "Ctrl+C reaching grandma does not end the session"; else fail "Ctrl+C reaching grandma does not end the session"; fi
assert_file "$mdir" "the memory stays in place while the session runs"
kill -HUP "$wpid" 2>/dev/null
wait_until 10 '! kill -0 "$wpid" 2>/dev/null'
wait "$wpid" 2>/dev/null; wrc=$?
if [ "$wrc" = 129 ]; then ok "grandma exits as hung up"; else fail "grandma exits as hung up (rc=$wrc)"; fi
if kill -0 "$gpid" 2>/dev/null; then fail "gemini was not left running"; kill -9 "$gpid"; else ok "gemini was not left running"; fi
assert_no_file "$mdir" "the memory folder is removed after a hang-up"

section "gemini — reserved name"
capture bash -c '. "'"$ENGINE"'/lib/grandma-lib.sh"; scope_name_is_reserved gemini && echo RESERVED'
assert_contains "RESERVED" "a sweater cannot be named gemini"

echo
if [ "$FAILS" -eq 0 ]; then echo "cmd_gemini: PASS"; else echo "cmd_gemini: $FAILS FAILURE(S)"; exit 1; fi
