#!/bin/bash
#
# luigis-meter.test.sh — TDD RED-phase harness for luigis-meter.sh
#
# This suite is written AGAINST FUTURE BEHAVIOR that does not exist in the
# script yet. It is expected (and correct) that it FAILS right now. It goes
# green only after the implementer adds the seams below to luigis-meter.sh.
#
# ============================================================================
# REQUIRED TESTABILITY SEAMS (implementer TODO — Phase 2)
# ============================================================================
#
# 1. CLAUDE_PROJECTS_DIR (env override)
#    Today PROJECTS_DIR is hardcoded at line 41:
#        PROJECTS_DIR="$HOME/.claude/projects"
#    Needed:
#        PROJECTS_DIR="${CLAUDE_PROJECTS_DIR:-$HOME/.claude/projects}"
#    Without this the script can never be pointed at a fixture directory,
#    so it always reads the real (uncontrolled) transcript history — no test
#    here can be deterministic until this lands.
#
# 2. CLAUDE_NOW_EPOCH (env override for "now")
#    Today `NOW=$(date +%s)` (line 65) and the weekly-reset DOW/HOUR
#    computation (line 159, 163) call `date +%u` / `date +%H` against the
#    real wall clock. Needed: a single seam, e.g.
#        NOW="${CLAUDE_NOW_EPOCH:-$(date +%s)}"
#    and derive DOW/CURR_HOUR from $NOW (not fresh `date` calls) so time-based
#    assertions are reproducible regardless of when/where the test runs.
#
# 3. CLAUDE_WEEKLY_RESET_DOW / CLAUDE_WEEKLY_RESET_HHMM (env override)
#    Today the weekly reset day is hardcoded to Friday and the hour to 14:00
#    (lines 156-174). Needed: read target dow (1=Mon..7=Sun) and HH:MM from
#    CLAUDE_WEEKLY_RESET_DOW / CLAUDE_WEEKLY_RESET_HHMM (defaulting to 5 /
#    14:00 to preserve current behavior), and print the actual configured
#    HH:MM in RESET_WEEK_STR (today it prints the CURRENT wall-clock hour on
#    the Sat/Sun branch inputs — that's the "buggy" behavior Test Group A
#    pins down).
#
# 4. CLAUDE_FABLE_WEEKLY_TOKENS (env override) + a distinct Fable gauge
#    Today all models are summed into one weighted total; there is no
#    per-model breakout. Needed: when CLAUDE_FABLE_WEEKLY_TOKENS is set,
#    compute a second weighted sum restricted to
#    `.message.model == "claude-fable-5"` and print a second gauge (e.g.
#    "fable left: NN%") alongside the existing line(s).
#
# None of the above exist yet. Every RED failure below is a direct
# consequence of one of these four gaps. Do not "fix" this test file to
# work around their absence — add the seams to luigis-meter.sh instead.
# ============================================================================
#
# Fixtures: test/fixtures/projects/{testA,testB,testC}/*.jsonl are generated
# fresh on every run (timestamps relative to actual "now", file mtime = now)
# so `find -mtime -7` always picks them up once CLAUDE_PROJECTS_DIR exists.
#
# Usage: bash test/luigis-meter.test.sh

set -u

# --- Paths ---------------------------------------------------------------
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$TEST_DIR/.." && pwd)"
SCRIPT="$ROOT_DIR/luigis-meter.sh"
FIXTURES_ROOT="$TEST_DIR/fixtures/projects"
# The script keys its cache by the active caps (luigis-meter.<cksum>.cache),
# so clear every variant — legacy un-keyed name included.
CACHE_GLOB_DIR="${TMPDIR:-/tmp}"

PASS=0
FAIL=0

# --- Assert helpers --------------------------------------------------------
assert_contains() {
    local haystack="$1" needle="$2" desc="$3"
    if printf '%s' "$haystack" | grep -qF -- "$needle"; then
        echo "  PASS: $desc"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: $desc"
        echo "        expected to find: [$needle]"
        echo "        in output:"
        printf '%s\n' "$haystack" | sed 's/^/          | /'
        FAIL=$((FAIL + 1))
    fi
}

assert_matches() {
    local haystack="$1" pattern="$2" desc="$3"
    if printf '%s' "$haystack" | grep -Eq -- "$pattern"; then
        echo "  PASS: $desc"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: $desc"
        echo "        expected to match regex: [$pattern]"
        echo "        in output:"
        printf '%s\n' "$haystack" | sed 's/^/          | /'
        FAIL=$((FAIL + 1))
    fi
}

assert_not_matches() {
    local haystack="$1" pattern="$2" desc="$3"
    if printf '%s' "$haystack" | grep -Eq -- "$pattern"; then
        echo "  FAIL: $desc"
        echo "        expected NOT to match regex: [$pattern]"
        echo "        in output:"
        printf '%s\n' "$haystack" | sed 's/^/          | /'
        FAIL=$((FAIL + 1))
    else
        echo "  PASS: $desc"
        PASS=$((PASS + 1))
    fi
}

assert_equal_approx() {
    local actual="$1" expected="$2" tolerance="$3" desc="$4"
    if [ -z "$actual" ]; then
        echo "  FAIL: $desc"
        echo "        could not extract an actual value from output"
        FAIL=$((FAIL + 1))
        return
    fi
    local diff=$(( actual - expected ))
    if [ "$diff" -lt 0 ]; then diff=$(( -diff )); fi
    if [ "$diff" -le "$tolerance" ]; then
        echo "  PASS: $desc (actual=$actual expected=$expected +/-$tolerance)"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: $desc (actual=$actual expected=$expected +/-$tolerance)"
        FAIL=$((FAIL + 1))
    fi
}

# --- Timestamp helper (BSD date w/ GNU fallback, matches script's style) ---
iso_from_epoch() {
    local epoch="$1"
    date -u -r "$epoch" "+%Y-%m-%dT%H:%M:%S.000Z" 2>/dev/null || \
    date -u -d "@$epoch" "+%Y-%m-%dT%H:%M:%S.000Z" 2>/dev/null
}

write_record() {
    # write_record <file> <epoch> <model> <input> <output> <cache_creation> <cache_read>
    local file="$1" epoch="$2" model="$3" in="$4" out="$5" cc="$6" cr="$7"
    local ts
    ts=$(iso_from_epoch "$epoch")
    printf '{"type":"assistant","timestamp":"%s","message":{"model":"%s","usage":{"input_tokens":%s,"output_tokens":%s,"cache_creation_input_tokens":%s,"cache_read_input_tokens":%s}}}\n' \
        "$ts" "$model" "$in" "$out" "$cc" "$cr" >> "$file"
}

run_meter() {
    # run_meter <env assignments...> -- captures stdout, deletes cache first.
    # Invoked as `bash "$SCRIPT"` (not executed directly) so the test harness
    # never needs to touch the script's file permissions.
    rm -f "$CACHE_GLOB_DIR"/luigis-meter.cache "$CACHE_GLOB_DIR"/luigis-meter.*.cache
    env "$@" bash "$SCRIPT"
}

# strip_ansi: removes CSI color codes (ESC [ ... letter) and OSC 8 hyperlink
# sequences (ESC ] 8 ;; ... BEL) so numeric extraction via grep isn't broken
# by an escape sequence sitting between a label and its value (the script
# colors every percentage, e.g. "week left: \x1b[32m88%\x1b[0m"). This does
# not change what is being asserted, only makes the extraction robust to
# terminal styling.
strip_ansi() {
    local esc bel
    esc=$(printf '\033')
    bel=$(printf '\007')
    sed -E "s/${esc}\\[[0-9;]*[A-Za-z]//g; s/${esc}\\][^${bel}]*${bel}//g"
}

NOW_EPOCH=$(date +%s)
CURRENT_HHMM=$(date +%H:%M)

echo "=============================================================="
echo "luigis-meter TDD harness — RED phase (seams not yet implemented)"
echo "=============================================================="

# ============================================================================
# GROUP A — weekly reset configurable via env
# ============================================================================
echo ""
echo "--- Group A: configurable weekly reset (CLAUDE_WEEKLY_RESET_DOW/HHMM) ---"

FIX_A="$FIXTURES_ROOT/testA"
rm -rf "$FIX_A"
mkdir -p "$FIX_A"
write_record "$FIX_A/session1.jsonl" "$NOW_EPOCH" "claude-opus-4-8" 1000 500 0 0

OUT_A=$(run_meter \
    CLAUDE_PROJECTS_DIR="$FIX_A" \
    CLAUDE_NOW_EPOCH="$NOW_EPOCH" \
    CLAUDE_WEEKLY_RESET_DOW=7 \
    CLAUDE_WEEKLY_RESET_HHMM=14:59)

assert_contains "$OUT_A" "14:59" \
    "reset field shows configured HH:MM (14:59), not hardcoded 14:00/current clock"
assert_matches "$OUT_A" "(Sun|dom)" \
    "reset field shows configured weekday label (Sunday), not hardcoded Friday"
assert_not_matches "$OUT_A" "reset Fri" \
    "reset field must NOT read 'reset Fri ...' when DOW override=7 (Sunday)"
assert_not_matches "$OUT_A" "reset [A-Za-z]+ ${CURRENT_HHMM}" \
    "reset HH:MM must NOT be the current wall-clock time (${CURRENT_HHMM}) — that was the original bug"

# ============================================================================
# GROUP B — separate Fable gauge line
# ============================================================================
echo ""
echo "--- Group B: distinct Fable gauge (CLAUDE_FABLE_WEEKLY_TOKENS) ---"

FIX_B="$FIXTURES_ROOT/testB"
rm -rf "$FIX_B"
mkdir -p "$FIX_B"
write_record "$FIX_B/session1.jsonl" "$NOW_EPOCH" "claude-fable-5" 2000 1000 0 0
write_record "$FIX_B/session1.jsonl" "$(( NOW_EPOCH - 3600 ))" "claude-opus-4-8" 5000 3000 0 0

OUT_B=$(run_meter \
    CLAUDE_PROJECTS_DIR="$FIX_B" \
    CLAUDE_NOW_EPOCH="$NOW_EPOCH" \
    CLAUDE_FABLE_WEEKLY_TOKENS=500000)

assert_matches "$OUT_B" "[Ff]able" \
    "output contains a distinct 'fable'/'Fable' gauge token"
assert_matches "$OUT_B" "[Ff]able[^%]{0,40}[0-9]{1,3}%" \
    "the Fable gauge token is followed by a percentage value"

# ============================================================================
# GROUP C — regression guard: weekly % must match independently-computed math
# ============================================================================
echo ""
echo "--- Group C: weekly aggregate math regression guard ---"

FIX_C="$FIXTURES_ROOT/testC"
rm -rf "$FIX_C"
mkdir -p "$FIX_C"

# Three records, all inside the 7-day window. Numbers chosen so the expected
# weighted sum is a clean value the test can recompute independently using
# the SAME formula documented in luigis-meter.sh:
#   weighted = input + output + 1.25*cache_creation + 0.10*cache_read
# R1: 1000 + 2000 + 1.25*800  + 0.10*5000  = 3000 + 1000 + 500  = 4500
# R2: 500  + 500  + 1.25*0    + 0.10*10000 = 1000 + 0    + 1000 = 2000
# R3: 2000 + 3000 + 1.25*400  + 0.10*2000  = 5000 + 500  + 200  = 5700
# TOTAL WEIGHTED = 4500 + 2000 + 5700 = 12200
write_record "$FIX_C/session1.jsonl" "$(( NOW_EPOCH - 2 * 86400 ))" "claude-opus-4-8" 1000 2000 800 5000
write_record "$FIX_C/session1.jsonl" "$(( NOW_EPOCH - 1 * 86400 ))" "claude-opus-4-8" 500  500  0   10000
write_record "$FIX_C/session1.jsonl" "$(( NOW_EPOCH - 3 * 3600 ))"  "claude-opus-4-8" 2000 3000 400 2000

EXPECTED_SUM=12200
MAX_WEEKLY_C=100000

# Independent computation of the expected "week left %" using the exact
# formula from the docstring (mirrors the script's own truncating printf).
EXPECTED_PCT_USED=$(awk -v s="$EXPECTED_SUM" -v m="$MAX_WEEKLY_C" 'BEGIN { printf "%d", (s*100/m) }')
EXPECTED_PCT_LEFT=$(( 100 - EXPECTED_PCT_USED ))

# The weekly window is anchored to the LAST reset (not rolling 7d), so pin
# the reset weekday 3 days AHEAD of "now": the last reset then fell ~4 days
# ago and every fixture record (oldest: -2d) is inside the window, keeping
# the expected sum deterministic on any weekday the suite runs.
CURR_DOW_TEST=$(date -r "$NOW_EPOCH" +%u 2>/dev/null || date -d "@$NOW_EPOCH" +%u)
TARGET_DOW_C=$(( (CURR_DOW_TEST - 1 + 3) % 7 + 1 ))

OUT_C=$(run_meter \
    CLAUDE_PROJECTS_DIR="$FIX_C" \
    CLAUDE_NOW_EPOCH="$NOW_EPOCH" \
    CLAUDE_WEEKLY_RESET_DOW="$TARGET_DOW_C" \
    CLAUDE_MAX_WEEKLY_TOKENS="$MAX_WEEKLY_C")

ACTUAL_PCT=$(printf '%s' "$OUT_C" | strip_ansi | grep -oE 'week left: [0-9]+%' | grep -oE '[0-9]+' | head -1)

assert_equal_approx "${ACTUAL_PCT:-}" "$EXPECTED_PCT_LEFT" 1 \
    "week-left% for controlled fixture matches independently-computed weighted formula"

# ============================================================================
# GROUP D — 5h block anchored at the FLOORED hour of its first message
# ============================================================================
echo ""
echo "--- Group D: 5h countdown uses hour-floored block anchor ---"

FIX_D="$FIXTURES_ROOT/testD"
rm -rf "$FIX_D"
mkdir -p "$FIX_D"

# Single message ~90min ago, deliberately offset +30min past its hour
# boundary so flooring is NOT a no-op. Anthropic semantics (verified against
# the /usage popup 2026-07-31): block anchor = first message floored to the
# hour, block end = anchor + 5h. The un-floored behavior would report 30
# minutes MORE remaining, so this assertion discriminates old vs new.
M_RAW=$(( NOW_EPOCH - 5400 ))
M_EPOCH=$(( M_RAW - (M_RAW % 3600) + 1800 ))
write_record "$FIX_D/session1.jsonl" "$M_EPOCH" "claude-opus-4-8" 1000 500 0 0

ANCHOR_D=$(( M_EPOCH - (M_EPOCH % 3600) ))
SECS_LEFT_D=$(( ANCHOR_D + 18000 - NOW_EPOCH ))
H_EXP_D=$(( SECS_LEFT_D / 3600 ))
M_EXP_D=$(( (SECS_LEFT_D % 3600) / 60 ))

OUT_D=$(run_meter \
    CLAUDE_PROJECTS_DIR="$FIX_D" \
    CLAUDE_NOW_EPOCH="$NOW_EPOCH")

assert_contains "$OUT_D" "${H_EXP_D}h ${M_EXP_D}m left" \
    "5h countdown derives from hour-floored anchor (would be +30min without flooring)"

# ============================================================================
# GROUP E — one API call = one count, however many transcript lines it spans
# ============================================================================
echo ""
echo "--- Group E: dedup by message.id + requestId ---"

FIX_E="$FIXTURES_ROOT/testE"
rm -rf "$FIX_E"
mkdir -p "$FIX_E"

write_record_id() {
    # write_record_id <file> <epoch> <model> <msg_id> <request_id> <input> <output> <cc> <cr>
    local file="$1" epoch="$2" model="$3" mid="$4" rid="$5" in="$6" out="$7" cc="$8" cr="$9"
    local ts
    ts=$(iso_from_epoch "$epoch")
    printf '{"type":"assistant","timestamp":"%s","requestId":"%s","message":{"id":"%s","model":"%s","usage":{"input_tokens":%s,"output_tokens":%s,"cache_creation_input_tokens":%s,"cache_read_input_tokens":%s}}}\n' \
        "$ts" "$rid" "$mid" "$model" "$in" "$out" "$cc" "$cr" >> "$file"
}

# Claude Code writes ONE transcript line PER CONTENT BLOCK (thinking, text,
# each tool_use) and repeats the whole call's `usage` on every line. Observed
# 2026-12-04 on real transcripts: 2440 lines for 994 API calls in one week,
# i.e. a 2.60x overcount when lines are summed as-is.
#   call 1: 3 lines, same id       -> counts ONCE  = 1000 + 1000 = 2000
#   call 2: 1 line, different id   -> counts once  = 2000
#   2 lines WITHOUT any id         -> no key, each counts = 2 * 2000 = 4000
# EXPECTED = 8000 (summing every line would give 14000).
T_E=$(( NOW_EPOCH - 3600 ))
write_record_id "$FIX_E/session1.jsonl" "$T_E"          "claude-opus-4-8" "msg_AAA" "req_111" 1000 1000 0 0
write_record_id "$FIX_E/session1.jsonl" "$(( T_E + 1 ))" "claude-opus-4-8" "msg_AAA" "req_111" 1000 1000 0 0
write_record_id "$FIX_E/session1.jsonl" "$(( T_E + 2 ))" "claude-opus-4-8" "msg_AAA" "req_111" 1000 1000 0 0
write_record_id "$FIX_E/session1.jsonl" "$(( T_E + 60 ))" "claude-opus-4-8" "msg_BBB" "req_222" 1000 1000 0 0
write_record    "$FIX_E/session1.jsonl" "$(( T_E + 120 ))" "claude-opus-4-8" 1000 1000 0 0
write_record    "$FIX_E/session1.jsonl" "$(( T_E + 180 ))" "claude-opus-4-8" 1000 1000 0 0

MAX_WEEKLY_E=100000
EXPECTED_LEFT_E=$(( 100 - 8000 * 100 / MAX_WEEKLY_E ))

OUT_E=$(run_meter \
    CLAUDE_PROJECTS_DIR="$FIX_E" \
    CLAUDE_NOW_EPOCH="$NOW_EPOCH" \
    CLAUDE_WEEKLY_RESET_DOW="$TARGET_DOW_C" \
    CLAUDE_MAX_WEEKLY_TOKENS="$MAX_WEEKLY_E" \
    CLAUDE_MAX_5H_TOKENS="$MAX_WEEKLY_E")

ACTUAL_WEEK_E=$(printf '%s' "$OUT_E" | strip_ansi | grep -oE 'week left: [0-9]+%' | grep -oE '[0-9]+' | head -1)
ACTUAL_SESS_E=$(printf '%s' "$OUT_E" | strip_ansi | grep -oE 'sess left: [0-9]+%' | grep -oE '[0-9]+' | head -1)

assert_equal_approx "${ACTUAL_WEEK_E:-}" "$EXPECTED_LEFT_E" 0 \
    "week-left% counts each API call once (86 = every line summed)"
assert_equal_approx "${ACTUAL_SESS_E:-}" "$EXPECTED_LEFT_E" 0 \
    "sess-left% counts each API call once (86 = every line summed)"

# ============================================================================
# GROUP F — Fable gauge follows the model family, not one exact id
# ============================================================================
echo ""
echo "--- Group F: Fable gauge matches claude-fable-5* ids ---"

FIX_F="$FIXTURES_ROOT/testF"
rm -rf "$FIX_F"
mkdir -p "$FIX_F"

# Real transcripts carry "claude-fable-5-2"; an exact match on
# "claude-fable-5" left the gauge pinned at 100% (observed 2026-12-04).
#   fable-5-2: 2000 + 1000 = 3000   fable-5: 1000 + 1000 = 2000
#   opus and the look-alike id "claude-fable-50" must NOT count.
# EXPECTED fable used = 5000 of 10000 -> 50% left.
write_record "$FIX_F/session1.jsonl" "$(( NOW_EPOCH - 600 ))" "claude-fable-5-2" 2000 1000 0 0
write_record "$FIX_F/session1.jsonl" "$(( NOW_EPOCH - 500 ))" "claude-fable-5"   1000 1000 0 0
write_record "$FIX_F/session1.jsonl" "$(( NOW_EPOCH - 400 ))" "claude-opus-5-5"  4000 4000 0 0
write_record "$FIX_F/session1.jsonl" "$(( NOW_EPOCH - 300 ))" "claude-fable-50"  4000 4000 0 0

OUT_F=$(run_meter \
    CLAUDE_PROJECTS_DIR="$FIX_F" \
    CLAUDE_NOW_EPOCH="$NOW_EPOCH" \
    CLAUDE_WEEKLY_RESET_DOW="$TARGET_DOW_C" \
    CLAUDE_FABLE_WEEKLY_TOKENS=10000)

ACTUAL_FABLE_F=$(printf '%s' "$OUT_F" | strip_ansi | grep -oE 'fable: [0-9]+%' | grep -oE '[0-9]+' | head -1)

assert_equal_approx "${ACTUAL_FABLE_F:-}" 50 0 \
    "fable-left% sums claude-fable-5 and claude-fable-5-2, nothing else"

# ============================================================================
# Summary
# ============================================================================
echo ""
echo "=============================================================="
echo "RESULTS: $PASS passed, $FAIL failed"
echo "=============================================================="

if [ "$FAIL" -gt 0 ]; then
    exit 1
fi
exit 0
