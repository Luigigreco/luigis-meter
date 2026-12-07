#!/bin/bash
#
# luigis-meter.test.sh — regression suite for luigis-meter.sh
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
echo "luigis-meter regression suite"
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
# the opus-4-8 list price (USD per million tokens: input 5, output 25, cache
# write 1.25*5, cache read 0.50), so the weight is in micro-dollars:
# R1: 1000*5 + 2000*25 + 800*6.25 + 5000*0.50  = 62500
# R2: 500*5  + 500*25  + 0        + 10000*0.50 = 20000
# R3: 2000*5 + 3000*25 + 400*6.25 + 2000*0.50  = 88500
# TOTAL WEIGHTED = 62500 + 20000 + 88500 = 171000
write_record "$FIX_C/session1.jsonl" "$(( NOW_EPOCH - 2 * 86400 ))" "claude-opus-4-8" 1000 2000 800 5000
write_record "$FIX_C/session1.jsonl" "$(( NOW_EPOCH - 1 * 86400 ))" "claude-opus-4-8" 500  500  0   10000
write_record "$FIX_C/session1.jsonl" "$(( NOW_EPOCH - 3 * 3600 ))"  "claude-opus-4-8" 2000 3000 400 2000

EXPECTED_SUM=171000
MAX_WEEKLY_C=1000000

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
# each tool_use) and repeats the whole call's `usage` on every line.
# Each line weighs 1000*5 + 1000*25 = 30000 micro-dollars (opus-4-8).
#   call 1: 3 lines, same id       -> counts ONCE  = 30000
#   call 2: 1 line, different id   -> counts once  = 30000
#   2 lines WITHOUT any id         -> no key, each counts = 2 * 30000 = 60000
# EXPECTED = 120000 (summing every line would give 180000).
T_E=$(( NOW_EPOCH - 3600 ))
write_record_id "$FIX_E/session1.jsonl" "$T_E"          "claude-opus-4-8" "msg_AAA" "req_111" 1000 1000 0 0
write_record_id "$FIX_E/session1.jsonl" "$(( T_E + 1 ))" "claude-opus-4-8" "msg_AAA" "req_111" 1000 1000 0 0
write_record_id "$FIX_E/session1.jsonl" "$(( T_E + 2 ))" "claude-opus-4-8" "msg_AAA" "req_111" 1000 1000 0 0
write_record_id "$FIX_E/session1.jsonl" "$(( T_E + 60 ))" "claude-opus-4-8" "msg_BBB" "req_222" 1000 1000 0 0
write_record    "$FIX_E/session1.jsonl" "$(( T_E + 120 ))" "claude-opus-4-8" 1000 1000 0 0
write_record    "$FIX_E/session1.jsonl" "$(( T_E + 180 ))" "claude-opus-4-8" 1000 1000 0 0

MAX_WEEKLY_E=1000000
EXPECTED_LEFT_E=$(( 100 - 120000 * 100 / MAX_WEEKLY_E ))

OUT_E=$(run_meter \
    CLAUDE_PROJECTS_DIR="$FIX_E" \
    CLAUDE_NOW_EPOCH="$NOW_EPOCH" \
    CLAUDE_WEEKLY_RESET_DOW="$TARGET_DOW_C" \
    CLAUDE_MAX_WEEKLY_TOKENS="$MAX_WEEKLY_E" \
    CLAUDE_MAX_5H_TOKENS="$MAX_WEEKLY_E")

ACTUAL_WEEK_E=$(printf '%s' "$OUT_E" | strip_ansi | grep -oE 'week left: [0-9]+%' | grep -oE '[0-9]+' | head -1)
ACTUAL_SESS_E=$(printf '%s' "$OUT_E" | strip_ansi | grep -oE 'sess left: [0-9]+%' | grep -oE '[0-9]+' | head -1)

assert_equal_approx "${ACTUAL_WEEK_E:-}" "$EXPECTED_LEFT_E" 0 \
    "week-left% counts each API call once (82 = every line summed)"
assert_equal_approx "${ACTUAL_SESS_E:-}" "$EXPECTED_LEFT_E" 0 \
    "sess-left% counts each API call once (82 = every line summed)"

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
#   fable-5-2: 2000*8  + 1000*40 = 56000   fable-5: 1000*10 + 1000*50 = 60000
#   opus and the look-alike id "claude-fable-50" must NOT count.
# EXPECTED fable used = 116000 of 232000 micro-dollars -> 50% left.
write_record "$FIX_F/session1.jsonl" "$(( NOW_EPOCH - 600 ))" "claude-fable-5-2" 2000 1000 0 0
write_record "$FIX_F/session1.jsonl" "$(( NOW_EPOCH - 500 ))" "claude-fable-5"   1000 1000 0 0
write_record "$FIX_F/session1.jsonl" "$(( NOW_EPOCH - 400 ))" "claude-opus-5-5"  4000 4000 0 0
write_record "$FIX_F/session1.jsonl" "$(( NOW_EPOCH - 300 ))" "claude-fable-50"  4000 4000 0 0

OUT_F=$(run_meter \
    CLAUDE_PROJECTS_DIR="$FIX_F" \
    CLAUDE_NOW_EPOCH="$NOW_EPOCH" \
    CLAUDE_WEEKLY_RESET_DOW="$TARGET_DOW_C" \
    CLAUDE_FABLE_WEEKLY_TOKENS=232000)

ACTUAL_FABLE_F=$(printf '%s' "$OUT_F" | strip_ansi | grep -oE 'fable: [0-9]+%' | grep -oE '[0-9]+' | head -1)

assert_equal_approx "${ACTUAL_FABLE_F:-}" 50 0 \
    "fable-left% sums claude-fable-5 and claude-fable-5-2, nothing else"

# ============================================================================
# GROUP G — each call is weighted by its model's list price, in micro-dollars
# ============================================================================
echo ""
echo "--- Group G: per-model list price weighting ---"

FIX_G="$FIXTURES_ROOT/testG"
rm -rf "$FIX_G"
mkdir -p "$FIX_G"
N_G=0

write_record_split() {
    # write_record_split <file> <epoch> <model> <input> <output> <cc_total> <cc_5m> <cc_1h> <cache_read>
    local file="$1" epoch="$2" model="$3" in="$4" out="$5" cc="$6" c5="$7" c1="$8" cr="$9"
    local ts
    ts=$(iso_from_epoch "$epoch")
    printf '{"type":"assistant","timestamp":"%s","message":{"model":"%s","usage":{"input_tokens":%s,"output_tokens":%s,"cache_creation_input_tokens":%s,"cache_creation":{"ephemeral_5m_input_tokens":%s,"ephemeral_1h_input_tokens":%s},"cache_read_input_tokens":%s}}}\n' \
        "$ts" "$model" "$in" "$out" "$cc" "$c5" "$c1" "$cr" >> "$file"
}

assert_week_left() {
    # assert_week_left <dir> <weekly cap> <expected left%> <description>
    local dir="$1" cap="$2" expected="$3" desc="$4" out actual
    out=$(run_meter \
        CLAUDE_PROJECTS_DIR="$dir" \
        CLAUDE_NOW_EPOCH="$NOW_EPOCH" \
        CLAUDE_WEEKLY_RESET_DOW="$TARGET_DOW_C" \
        CLAUDE_MAX_WEEKLY_TOKENS="$cap")
    actual=$(printf '%s' "$out" | strip_ansi | grep -oE 'week left: [0-9]+%' | grep -oE '[0-9]+' | head -1)
    assert_equal_approx "${actual:-}" "$expected" 0 "$desc"
}

price_case() {
    # price_case <weekly cap> <expected left%> <model> <input> <output> <cc> <cache_read> <description>
    N_G=$(( N_G + 1 ))
    local dir="$FIX_G/case$N_G"
    mkdir -p "$dir"
    write_record "$dir/session1.jsonl" "$(( NOW_EPOCH - 600 ))" "$3" "$4" "$5" "$6" "$7"
    assert_week_left "$dir" "$1" "$2" "$8"
}

# weight = input*P_in + output*P_out + 1.25*P_in*cache_creation + P_read*cache_read
# (no cache_creation object in these records: the whole write is priced as 5m).
# Cap = 2 * expected weight, so a correct weight reads "50% left".
# Standard record: 10000 in, 2000 out, 4000 cache write, 50000 cache read
#   -> weight = 15000*P_in + 2000*P_out + 50000*P_read
price_case 420000 50 "claude-fable-5-2"  10000 2000 4000 50000 "fable-5-2 at 8/40/0.20 (weight 210000)"
price_case 525000 50 "claude-fable-5-1"  10000 2000 4000 50000 "fable-5-1 at 10/50/0.25 (weight 262500)"
price_case 600000 50 "claude-fable-5"    10000 2000 4000 50000 "fable-5 at 10/50/1.00 (weight 300000)"
price_case 220000 50 "claude-opus-5-5"   10000 2000 4000 50000 "opus-5-5 at 4/20/0.20 (weight 110000)"
price_case 300000 50 "claude-opus-4-6"   10000 2000 4000 50000 "opus-4-6 at 5/25/0.50 (weight 150000)"
price_case 110000 50 "claude-sonnet-5-5" 10000 2000 4000 50000 "sonnet-5-5 at 2/10/0.10 (weight 55000)"
price_case 120000 50 "claude-sonnet-5"   10000 2000 4000 50000 "sonnet-5 at 2/10/0.20 (weight 60000)"
price_case 180000 50 "claude-sonnet-4-6" 10000 2000 4000 50000 "sonnet-4-6 at 3/15/0.30 (weight 90000)"
price_case 6000   50 "claude-haiku-5-5"  10000 2000 4000 50000 "haiku-5-5, prompt 64000, at 0.10/0.50/0.01 (weight 3000)"
# prompt 114000 -> high tier: 15000*0.50 + 2000*2.50 + 100000*0.05 = 17500
price_case 35000  50 "claude-haiku-5-5"  10000 2000 4000 100000 "haiku-5-5, prompt 114000, at 0.50/2.50/0.05 (weight 17500)"
price_case 60000  50 "claude-haiku-4-5"  10000 2000 4000 50000 "haiku-4-5 at 1/5/0.10 (weight 30000)"
price_case 1000000 100 "<synthetic>"     10000 2000 4000 50000 "<synthetic> weighs nothing"
price_case 300000 50 "claude-opus-4-5"   10000 2000 4000 50000 "unlisted opus-4-5 falls back to 5/25/0.50 (weight 150000)"
price_case 300000 50 "claude-foo-1"      10000 2000 4000 50000 "unknown id falls back to 5/25/0.50 (weight 150000)"
price_case 300000 50 ""                  10000 2000 4000 50000 "empty model id falls back to 5/25/0.50 (weight 150000)"
# Haiku threshold is strict. prompt 100001: 1*0.50 + 2000*2.50 + 100000*0.05 = 10000.5
price_case 20000  50 "claude-haiku-5-5"  1 2000 0 100000 "haiku-5-5, prompt 100001, uses the high tier"
# prompt exactly 100000 stays low: 2000*0.50 + 100000*0.01 = 2000
price_case 4000   50 "claude-haiku-5-5"  0 2000 0 100000 "haiku-5-5, prompt 100000, uses the low tier"

# Split cache write on opus-5-5: 7000 written = 3000 (5m) + 3000 (1h) + 1000 unsplit
#   10000*4 + 2000*20 + (3000+1000)*5 + 3000*8 + 50000*0.20 = 134000
mkdir -p "$FIX_G/split"
write_record_split "$FIX_G/split/session1.jsonl" "$(( NOW_EPOCH - 600 ))" "claude-opus-5-5" 10000 2000 7000 3000 3000 50000
assert_week_left "$FIX_G/split" 268000 50 "5m and 1h cache writes priced at 1.25x and 2x input (weight 134000)"

# ============================================================================
# GROUP H — official percentages from the statusline JSON (rate_limits)
# ============================================================================
echo ""
echo "--- Group H: rate_limits read from stdin ---"

FIX_H="$FIXTURES_ROOT/testH"
rm -rf "$FIX_H"
mkdir -p "$FIX_H"
write_record "$FIX_H/session1.jsonl" "$(( NOW_EPOCH - 600 ))" "claude-opus-4-8" 1000 500 0 0

limits_json() {
    # limits_json <5h used> <5h resets_at> <7d used> <7d resets_at>
    printf '{"rate_limits":{"five_hour":{"used_percentage":%s,"resets_at":%s},"seven_day":{"used_percentage":%s,"resets_at":%s}}}' "$@"
}
meter_h() {
    run_meter CLAUDE_PROJECTS_DIR="$FIX_H" CLAUDE_NOW_EPOCH="$NOW_EPOCH" | strip_ansi
}
R5=$(( NOW_EPOCH + 7500 ))   # 2h 5m from now
R7=$(( NOW_EPOCH + 3 * 86400 ))
R7_LABEL=$( (LC_ALL=C date -r "$R7" "+%a %H:%M" 2>/dev/null) || LC_ALL=C date -d "@$R7" "+%a %H:%M")

OUT_H=$(limits_json 21 "$R5" 36.4 "$R7" | meter_h)
assert_contains "$OUT_H" "sess left: 79% (2h 5m left)" "session comes from five_hour"
assert_contains "$OUT_H" "week left: 64% (reset ${R7_LABEL})" "week and reset come from seven_day"
assert_matches "$OUT_H" "fable: [0-9]+% \(estimate\)" "Fable alone is labelled as estimate"
assert_not_matches "$OUT_H" "· estimate" "no global estimate label when both are official"

OUT_H0=$(printf '' | meter_h)
assert_contains "$OUT_H0" "· estimate" "empty stdin keeps the local estimate"
OUT_HX=$(printf 'not json' | meter_h)
assert_contains "$OUT_HX" "· estimate" "invalid stdin keeps the local estimate"
OUT_HS=$(limits_json 90 "$(( NOW_EPOCH - 10 ))" 90 "$(( NOW_EPOCH - 10 ))" | meter_h)
assert_contains "$OUT_HS" "· estimate" "expired windows are ignored"
assert_not_matches "$OUT_HS" "left: 10%" "expired percentages are not shown"

OUT_HP=$(printf '{"rate_limits":{"seven_day":{"used_percentage":50,"resets_at":%s}}}' "$R7" | meter_h)
assert_contains "$OUT_HP" "week left: 50%" "a single window is used on its own"
assert_contains "$OUT_HP" "· estimate" "the other one stays an estimate"

# No cache wipe between the two runs: different values must not share a cache.
limits_json 10 "$R5" 10 "$R7" | meter_h >/dev/null
OUT_HC=$(limits_json 70 "$R5" 70 "$R7" | env CLAUDE_PROJECTS_DIR="$FIX_H" CLAUDE_NOW_EPOCH="$NOW_EPOCH" bash "$SCRIPT" | strip_ansi)
assert_contains "$OUT_HC" "week left: 30%" "cache is keyed by the official values"

# ============================================================================
# GROUP I — Fable percentage from an external reading file
# ============================================================================
echo ""
echo "--- Group I: CLAUDE_FABLE_USAGE_FILE ---"

READING="$CACHE_GLOB_DIR/lm-test-fable-reading"
meter_i() {
    limits_json 21 "$R5" 36 "$R7" | run_meter CLAUDE_PROJECTS_DIR="$FIX_H" \
        CLAUDE_NOW_EPOCH="$NOW_EPOCH" CLAUDE_FABLE_USAGE_FILE="$READING" | strip_ansi
}
READ_AT=$(( NOW_EPOCH - 300 ))
READ_HHMM=$(date -r "$READ_AT" "+%H:%M" 2>/dev/null || date -d "@$READ_AT" "+%H:%M")

echo "$READ_AT 43" > "$READING"
OUT_I=$(meter_i)
assert_contains "$OUT_I" "fable: 57% (${READ_HHMM})" "fresh reading shows percent left and its time"
assert_not_matches "$OUT_I" "estimate" "nothing is an estimate when all three are read"

# No cache wipe: a new reading must show up at once.
echo "$READ_AT 80" > "$READING"
OUT_IC=$(limits_json 21 "$R5" 36 "$R7" | env CLAUDE_PROJECTS_DIR="$FIX_H" CLAUDE_NOW_EPOCH="$NOW_EPOCH" \
    CLAUDE_FABLE_USAGE_FILE="$READING" bash "$SCRIPT" | strip_ansi)
assert_contains "$OUT_IC" "fable: 20%" "cache is keyed by the reading"

echo "$(( NOW_EPOCH - 3600 )) 43" > "$READING"
assert_contains "$(meter_i)" "fable: n/d" "a reading older than 30 minutes is not shown"
echo "garbage" > "$READING"
assert_contains "$(meter_i)" "fable: n/d" "an unreadable file gives n/d"
rm -f "$READING"
assert_contains "$(meter_i)" "fable: n/d" "a missing file gives n/d, never the estimate"

OUT_IE=$(printf '' | run_meter CLAUDE_PROJECTS_DIR="$FIX_H" CLAUDE_NOW_EPOCH="$NOW_EPOCH" \
    CLAUDE_FABLE_USAGE_FILE="$READING" | strip_ansi)
assert_contains "$OUT_IE" "· estimate" "session and week estimates stay labelled"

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
