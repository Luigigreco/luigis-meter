#!/bin/bash
#
# luigis-meter.sh
#
# Local-estimate quota meter for Claude Code on Max plans.
# Reads Claude Code transcripts under ~/.claude/projects/**/*.jsonl and
# estimates how much of the 5-hour session block and the weekly quota is
# still available. NOT an authoritative source: Claude Code's built-in
# /usage popup remains the ground truth. This tool produces a calibratable
# local estimate so you can see "remaining" at a glance in your statusline.
#
# With the statusline JSON on stdin, session and week come from `rate_limits`.
#
# Output example:
#   "lm ⏱ sess left: 85% (2h 13m left) · week left: 39% (reset Fri 18:07) · estimate"
#
# Token accounting uses each model API list price:
#   weighted = tokens x list price per model (USD per million tokens), in micro-dollars
# Counting cache reads at full weight saturates the gauge on heavy days
# (cache reads are routinely 99% of raw volume) while the real /usage
# popup still shows headroom.
#
# Environment variables (override defaults in ~/.zshrc if the numbers drift
# from Claude Code's /usage popup). Units are micro-dollars of API-equivalent cost:
#   CLAUDE_MAX_5H_TOKENS       default 160000000   (micro-USD per 5h block, Max 20x)
#   CLAUDE_MAX_WEEKLY_TOKENS   default 1600000000  (micro-USD per week,     Max 20x)
#   CLAUDE_FABLE_WEEKLY_TOKENS default 955000000   (micro-USD/week for the claude-fable-5 family;
#                                                    estimate scaled from the old default, see docs/CALIBRATION.md)
#
# Testability / configuration seams:
#   CLAUDE_PROJECTS_DIR      override the transcripts root (default ~/.claude/projects)
#   CLAUDE_NOW_EPOCH         override "now" (epoch seconds) for deterministic runs/tests
#   CLAUDE_WEEKLY_RESET_DOW  weekly reset weekday, 1=Mon..7=Sun (default 7 = Sunday)
#   CLAUDE_WEEKLY_RESET_HHMM weekly reset time HH:MM local (default "14:59")
#
# Default limits are estimates scaled from earlier Max 20x tuning. See docs/CALIBRATION.md
# for how to retune to your own plan and workload.
#
# KNOWN LIMITATION: the session (5h) estimate is reconstructed purely from
# local ~/.claude/projects transcripts. Anthropic meters quota account-wide,
# including cross-surface usage that writes NO local transcript (cloud-
# scheduled agents/routines, claude.ai web, mobile, Desktop app). This gauge
# can therefore diverge from the official /usage popup, which remains ground
# truth — this tool is a local estimate, not an authoritative source.
#
# Cache: $TMPDIR/luigis-meter.<cksum-of-caps>.cache with 30s TTL — keyed by
# the active caps so sessions launched with different env don't overwrite
# each other's gauge.
# Dependencies: bash, jq, awk, find, date (GNU or BSD — fallbacks included).
#
# Project: https://github.com/Luigigreco/luigis-meter
# License: MIT
#

set -u

# --- Config ---
MAX_5H_TOKENS="${CLAUDE_MAX_5H_TOKENS:-160000000}"
MAX_WEEKLY_TOKENS="${CLAUDE_MAX_WEEKLY_TOKENS:-1600000000}"
FABLE_WEEKLY_TOKENS="${CLAUDE_FABLE_WEEKLY_TOKENS:-955000000}"
PROJECTS_DIR="${CLAUDE_PROJECTS_DIR:-$HOME/.claude/projects}"
# Cache keyed by the active caps: sessions launched with different env
# (e.g. recalibrated ~/.zshrc vs long-running pre-change sessions) would
# otherwise overwrite a shared cache every TTL and make the gauge flicker
# between configs (observed 2026-08-02).
# Official percentages: Claude Code passes `rate_limits` in the statusline
# JSON. Pipe that JSON to this script to use them. Missing, invalid or
# expired values fall back to the local estimate. There is no Fable field.
STDIN_JSON=""
if [ ! -t 0 ]; then
    STDIN_JSON=$(cat 2>/dev/null)
fi
NOW="${CLAUDE_NOW_EPOCH:-$(date +%s)}"
read_window() {
    # read_window <window> -> "<used% rounded> <resets_at>", or nothing
    printf '%s' "$STDIN_JSON" | jq -r --arg w "$1" --argjson now "$NOW" '
        .rate_limits[$w]?
        | select((.used_percentage | type) == "number" and (.resets_at | type) == "number")
        | select(.resets_at > $now)
        | "\(.used_percentage | round) \(.resets_at | floor)"
    ' 2>/dev/null | head -1
}
OFFICIAL_5H=""
OFFICIAL_WEEK=""
if [ -n "$STDIN_JSON" ]; then
    OFFICIAL_5H=$(read_window five_hour)
    OFFICIAL_WEEK=$(read_window seven_day)
fi

# Optional external Fable reading: one line "<epoch> <used%>", written by
# whatever you use to read it. When the variable is set the local Fable
# estimate is never shown: a missing or old reading prints n/d.
FABLE_USAGE_FILE="${CLAUDE_FABLE_USAGE_FILE:-}"
FABLE_READ_AT=""
FABLE_READ_USED=""
if [ -n "$FABLE_USAGE_FILE" ] && [ -r "$FABLE_USAGE_FILE" ]; then
    read -r FABLE_READ_AT FABLE_READ_USED < "$FABLE_USAGE_FILE" || true
    case "${FABLE_READ_AT}:${FABLE_READ_USED}" in
        *[!0-9:]*|:*|*:) FABLE_READ_AT=""; FABLE_READ_USED="" ;;
    esac
    if [ -n "$FABLE_READ_AT" ] && [ $(( NOW - FABLE_READ_AT )) -gt 1800 ]; then
        FABLE_READ_AT=""
        FABLE_READ_USED=""
    fi
fi

CACHE_KEY=$(printf '%s-%s-%s-%s-%s-%s-%s-%s' "$FABLE_USAGE_FILE" "$FABLE_READ_AT" "$FABLE_READ_USED" "$MAX_5H_TOKENS" "$MAX_WEEKLY_TOKENS" "$FABLE_WEEKLY_TOKENS" "$OFFICIAL_5H" "$OFFICIAL_WEEK" | cksum | awk '{print $1}')
CACHE_FILE="${TMPDIR:-/tmp}/luigis-meter.${CACHE_KEY}.cache"
CACHE_TTL=30

# --- Cache check ---
if [ -f "$CACHE_FILE" ]; then
    # GNU first: GNU `stat -f` means "file system" and prints text before failing.
    CACHE_MTIME=$(stat -c %Y "$CACHE_FILE" 2>/dev/null || stat -f %m "$CACHE_FILE" 2>/dev/null || echo 0)
    AGE=$(( $(date +%s) - CACHE_MTIME ))
    if [ "$AGE" -lt "$CACHE_TTL" ]; then
        cat "$CACHE_FILE"
        exit 0
    fi
fi

# --- Prerequisite checks ---
if ! command -v jq &>/dev/null; then
    exit 0
fi
if [ ! -d "$PROJECTS_DIR" ]; then
    exit 0
fi

# --- Time windows (epoch seconds) ---
# Injectable clock: lets tests pin "now" for deterministic output. All
# time-of-day / weekday logic (weekly reset included) derives from $NOW,
# never from independent live `date` calls. $NOW is set above.

# --- Weekly reset config (computed early: it anchors the weekly window) ---
# Cross-platform epoch formatting/parsing: BSD `date -r`/`-j -f` (macOS)
# with GNU `date -d` fallback. Everything derives from $NOW, never from a
# fresh independent `date` call, so CLAUDE_NOW_EPOCH fully controls results.
fmt_epoch() {
    # fmt_epoch <epoch> <date-format>
    date -r "$1" "$2" 2>/dev/null || date -d "@$1" "$2" 2>/dev/null
}
parse_datetime() {
    # parse_datetime "YYYY-MM-DD HH:MM:SS" -> epoch
    date -j -f "%Y-%m-%d %H:%M:%S" "$1" +%s 2>/dev/null || date -d "$1" +%s 2>/dev/null
}

WEEKLY_RESET_DOW="${CLAUDE_WEEKLY_RESET_DOW:-7}"      # 1=Mon .. 7=Sun, default Sun
WEEKLY_RESET_HHMM="${CLAUDE_WEEKLY_RESET_HHMM:-14:59}"

CURR_DOW=$(fmt_epoch "$NOW" "+%u")                    # 1=Mon .. 7=Sun
TODAY_STR=$(fmt_epoch "$NOW" "+%Y-%m-%d")
TARGET_TODAY_EPOCH=$(parse_datetime "${TODAY_STR} ${WEEKLY_RESET_HHMM}:00")

DAYS_TO_TARGET=$(( (WEEKLY_RESET_DOW - CURR_DOW + 7) % 7 ))
if [ "$DAYS_TO_TARGET" -eq 0 ] && [ -n "$TARGET_TODAY_EPOCH" ] && [ "$NOW" -ge "$TARGET_TODAY_EPOCH" ]; then
    DAYS_TO_TARGET=7  # today IS the target weekday but the reset time already passed
fi
RESET_WEEK_EPOCH=$(( ${TARGET_TODAY_EPOCH:-0} + DAYS_TO_TARGET * 86400 ))

# Weekly window: since the LAST reset (fixed window, mirroring the /usage
# popup "Resets <Day> HH:MM"), NOT a rolling 7 days. Verified against the
# real popup 2026-07-31: rolling-7d counted usage from before the reset and
# skewed the gauge. Falls back to rolling 7d only if date parsing failed.
if [ -n "$TARGET_TODAY_EPOCH" ]; then
    WEEK_START=$(( RESET_WEEK_EPOCH - 7 * 86400 ))
else
    WEEK_START=$(( NOW - 7 * 86400 ))
fi

# --- Collect JSONL files modified in the last 7 days ---
FILES=$(find "$PROJECTS_DIR" -name "*.jsonl" -mtime -7 2>/dev/null)

if [ -z "$FILES" ]; then
    SUM_5H=0
    SUM_WEEK=0
    BLOCK_START_TS=0
    SUM_FABLE_WEEK=0
else
    # jq streaming: emit "<epoch>\t<weight>\t<model>\t<key>" for every
    # assistant record with a usage field. The weight is the list price of
    # the call in micro-dollars (tokens x USD per million tokens):
    #   input*P_in + output*P_out + (cache_5m + rest)*1.25*P_in
    #     + cache_1h*2*P_in + cache_read*P_read
    #   rest = max(0, cache_creation_input_tokens - cache_5m - cache_1h)
    # The model column feeds the separate Fable gauge (FIX B) without a
    # second file scan. The key (message.id|requestId, empty when both are
    # missing) feeds the dedup step below.
    READ_DATA=$(echo "$FILES" | tr '\n' '\0' | xargs -0 cat 2>/dev/null | jq -rc '
        # Model id -> [P_in, P_out, P_read], USD per million tokens.
        # First match wins, so longer prefixes come first. Unknown or empty
        # ids take the last row.
        def price:
            if startswith("claude-fable-5-2") then [8, 40, 0.20]
            elif startswith("claude-mythos-5-2") then [8, 40, 0.20]
            elif startswith("claude-fable-5-1") then [10, 50, 0.25]
            elif startswith("claude-mythos-5-1") then [10, 50, 0.25]
            elif startswith("claude-fable-5") then [10, 50, 1.00]
            elif startswith("claude-mythos-5") then [10, 50, 1.00]
            elif startswith("claude-opus-5-5") then [4, 20, 0.20]
            elif startswith("claude-opus-5") then [5, 25, 0.50]
            elif startswith("claude-opus-4-8") then [5, 25, 0.50]
            elif startswith("claude-opus-4-7") then [5, 25, 0.50]
            elif startswith("claude-opus-4-6") then [5, 25, 0.50]
            elif startswith("claude-sonnet-5-5") then [2, 10, 0.10]
            elif startswith("claude-sonnet-5") then [2, 10, 0.20]
            elif startswith("claude-sonnet-4-6") then [3, 15, 0.30]
            elif startswith("claude-haiku-5-5") then [0.10, 0.50, 0.01]
            elif startswith("claude-haiku-4-5") then [1, 5, 0.10]
            elif . == "<synthetic>" then [0, 0, 0]
            else [5, 25, 0.50]
            end;
        def cost:
            (.model // "") as $model
            | .usage
            | (.input_tokens // 0) as $input
            | (.output_tokens // 0) as $output
            | (.cache_creation_input_tokens // 0) as $written
            | (.cache_read_input_tokens // 0) as $read
            | (.cache_creation.ephemeral_5m_input_tokens // 0) as $write_5m
            | (.cache_creation.ephemeral_1h_input_tokens // 0) as $write_1h
            | ([0, $written - $write_5m - $write_1h] | max) as $rest
            # Haiku 5.5 has a higher tier for the whole call on long prompts.
            | (if ($model | startswith("claude-haiku-5-5")) and ($input + $written + $read) > 100000
               then [0.50, 2.50, 0.05]
               else ($model | price)
               end) as [$p_in, $p_out, $p_read]
            | $input * $p_in
              + $output * $p_out
              + ($write_5m + $rest) * 1.25 * $p_in
              + $write_1h * 2 * $p_in
              + $read * $p_read;
        select(.type == "assistant") | select(.message.usage | type == "object") |
        [
            (.timestamp // "" | if . == "" then 0 else (. | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) end),
            (.message | cost | round),
            (.message.model // ""),
            (if (.message.id // .requestId) then ((.message.id // "") + "|" + (.requestId // "")) else "" end)
        ] | @tsv
    ' 2>/dev/null)

    SUM_5H=0
    SUM_WEEK=0
    BLOCK_START_TS=0
    SUM_FABLE_WEEK=0
    if [ -n "$READ_DATA" ]; then
        # Block segmentation, matching Anthropic semantics: a 5h block
        # starts at the FIRST message after the previous block expired,
        # anchored at that message's epoch FLOORED to the top of the hour.
        # Verified against the real /usage popup 2026-07-31: first message
        # at 23:59 -> popup shows "Resets 4am", i.e. block = 23:00-04:00.
        # The floor applies only when a NEW block opens (expiry is then
        # checked against the floored anchor), so re-anchoring always jumps
        # to the current message's hour — no chain-drift. A rolling "5h ago"
        # lookback (which pinned the countdown at "0h 0m left" under
        # continuous use — the ORIGINAL bug) is equally avoided.
        # NB: epoch%3600 floors on UTC hour boundaries, which coincide with
        # local ones for whole-hour TZ offsets (not for :30/:45 offsets).
        # Dedup: one API call spans several transcript lines that repeat its
        # usage. Per non-empty key keep the earliest timestamp (with that
        # model) and the highest weight; keyless lines all pass through.
        AGG=$(echo "$READ_DATA" | awk -F'\t' 'BEGIN { OFS="\t" }
        $4 == "" { print $1, $2, $3; next }
        !($4 in ts) { ts[$4] = $1; weight[$4] = $2; model[$4] = $3; next }
        {
            if ($1 + 0 < ts[$4] + 0) { ts[$4] = $1; model[$4] = $3; }
            if ($2 + 0 > weight[$4] + 0) { weight[$4] = $2; }
        }
        END { for (k in ts) print ts[k], weight[k], model[k] }
        ' | sort -n | awk -v week="$WEEK_START" '
        BEGIN { sw=0; bstart=0; bsum=0; swf=0 }
        $1 >= week {
            if (bstart == 0 || $1 >= bstart + 18000) {
                bstart = $1 - ($1 % 3600);  # anchor = first msg floored to hour
                bsum = 0;
            }
            sw += $2;
            bsum += $2;
            if ($3 ~ /^claude-fable-5(-|$)/) { swf += $2; }
        }
        END { printf "%.0f %.0f %d %.0f\n", bsum, sw, bstart, swf }
        ')
        SUM_5H=$(echo "$AGG" | awk '{print $1}')
        SUM_WEEK=$(echo "$AGG" | awk '{print $2}')
        BLOCK_START_TS=$(echo "$AGG" | awk '{print $3}')
        SUM_FABLE_WEEK=$(echo "$AGG" | awk '{print $4}')
    fi
fi

# If the last block already expired (no messages since), the session
# gauge starts fresh: its tokens belong to a dead block.
if [ "$BLOCK_START_TS" -gt 0 ] && [ "$NOW" -ge "$(( BLOCK_START_TS + 5 * 3600 ))" ]; then
    SUM_5H=0
    BLOCK_START_TS=0
fi

# --- Compute remaining percentages ---
PCT_5H_USED=$(awk -v s="$SUM_5H" -v m="$MAX_5H_TOKENS" 'BEGIN { printf "%d", (m > 0 ? s*100/m : 100) }')
PCT_WEEK_USED=$(awk -v s="$SUM_WEEK" -v m="$MAX_WEEKLY_TOKENS" 'BEGIN { printf "%d", (m > 0 ? s*100/m : 100) }')
PCT_5H=$(( 100 - PCT_5H_USED ))
if [ "$PCT_5H" -lt 0 ]; then PCT_5H=0; fi
PCT_WEEK=$(( 100 - PCT_WEEK_USED ))
if [ "$PCT_WEEK" -lt 0 ]; then PCT_WEEK=0; fi

# Fable-5 gauge: separate weekly cap, same list-price weight,
# restricted to records where .message.model is in the claude-fable-5 family.
PCT_FABLE_USED=$(awk -v s="$SUM_FABLE_WEEK" -v m="$FABLE_WEEKLY_TOKENS" 'BEGIN { printf "%d", (m > 0 ? s*100/m : 100) }')
PCT_FABLE=$(( 100 - PCT_FABLE_USED ))
if [ "$PCT_FABLE" -lt 0 ]; then PCT_FABLE=0; fi
if [ "$PCT_FABLE" -gt 100 ]; then PCT_FABLE=100; fi

# --- Reset time for 5h block ---
# The block closes 5h after its start regardless of how much was used.
# If the current block already expired (no messages since), there is no
# active block: show a full fresh window.
if [ "$BLOCK_START_TS" -gt 0 ] && [ "$NOW" -lt "$(( BLOCK_START_TS + 5 * 3600 ))" ]; then
    RESET_5H_EPOCH=$(( BLOCK_START_TS + 5 * 3600 ))
    SECS_LEFT=$(( RESET_5H_EPOCH - NOW ))
    if [ "$SECS_LEFT" -lt 0 ]; then
        SECS_LEFT=0
    fi
    # When reset is imminent (<60s) and the block was barely used (>90% left),
    # show "resetting..." instead of "0h 0m left" to reduce confusion.
    if [ "$SECS_LEFT" -lt 60 ] && [ "$PCT_5H" -gt 90 ]; then
        RESET_5H_STR="resetting..."
    else
        H_LEFT=$(( SECS_LEFT / 3600 ))
        M_LEFT=$(( (SECS_LEFT % 3600) / 60 ))
        RESET_5H_STR="${H_LEFT}h ${M_LEFT}m left"
    fi
else
    RESET_5H_STR="5h 0m left"
fi

# --- Weekly reset label (epoch computed at the top of the script, where it
# also anchors the weekly window) ---
RESET_WEEK_LABEL=$(LC_ALL=C fmt_epoch "$RESET_WEEK_EPOCH" "+%a")
if [ -z "$RESET_WEEK_LABEL" ]; then
    RESET_WEEK_LABEL="Sun"
fi
RESET_WEEK_STR="${RESET_WEEK_LABEL} ${WEEKLY_RESET_HHMM}"

# --- Official values override the local estimate ---
pct_left() {
    local left=$(( 100 - $1 ))
    if [ "$left" -lt 0 ]; then left=0; fi
    if [ "$left" -gt 100 ]; then left=100; fi
    echo "$left"
}
if [ -n "$OFFICIAL_5H" ]; then
    PCT_5H=$(pct_left "${OFFICIAL_5H% *}")
    SECS_LEFT=$(( ${OFFICIAL_5H#* } - NOW ))
    RESET_5H_STR="$(( SECS_LEFT / 3600 ))h $(( (SECS_LEFT % 3600) / 60 ))m left"
fi
if [ -n "$OFFICIAL_WEEK" ]; then
    PCT_WEEK=$(pct_left "${OFFICIAL_WEEK% *}")
    RESET_WEEK_STR=$(LC_ALL=C fmt_epoch "${OFFICIAL_WEEK#* }" "+%a %H:%M")
fi

# --- Colors (input is "remaining %") ---
RESET="\033[0m"
BOLD="\033[1m"
DIM="\033[2m"
GREEN="\033[32m"
YELLOW="\033[33m"
RED="\033[31m"
CYAN="\033[36m"
MAGENTA="\033[35m"
WHITE="\033[37m"
UNDERLINE="\033[4m"
ITALIC="\033[3m"

color_for_pct() {
    local p=$1
    if [ "$p" -gt 50 ]; then echo "$GREEN"
    elif [ "$p" -gt 20 ]; then echo "$YELLOW"
    else echo "$RED"
    fi
}
C5H=$(color_for_pct "$PCT_5H")
CWK=$(color_for_pct "$PCT_WEEK")
CFAB=$(color_for_pct "$PCT_FABLE")

# --- Build output ---
# Brand prefix: "lm" = luigis-meter (short, low footprint, still visible)
# OSC 8 hyperlinks: clickable in iTerm2, Ghostty, Kitty, VSCode terminal, WezTerm.
# Falls back to plain text in terminals without OSC 8 (e.g. Apple Terminal.app).
REPO_LINK_START="\033]8;;https://github.com/Luigigreco/luigis-meter\a"
X_LINK_START="\033]8;;https://x.com/luigigreco\a"
LINK_END="\033]8;;\a"

# Brand is clickable → opens the repo (primary discovery hook)
BRAND="${REPO_LINK_START}${BOLD}${UNDERLINE}${MAGENTA}luigis-meter${RESET}${LINK_END}"
# Credit is clickable → opens the X profile (personal brand hook)
CREDIT="· ${GREEN}follow for updates: x.com/luigigreco${RESET}"

FABLE_STR="${CFAB}${PCT_FABLE}%${RESET}"
if [ -n "$FABLE_USAGE_FILE" ]; then
    if [ -n "$FABLE_READ_USED" ]; then
        PCT_FABLE=$(pct_left "$((10#$FABLE_READ_USED))")
        FABLE_STR="$(color_for_pct "$PCT_FABLE")${PCT_FABLE}%${RESET} ($(fmt_epoch "$FABLE_READ_AT" "+%H:%M"))"
    else
        FABLE_STR="n/d"
    fi
fi

# Label only what is still an estimate.
if [ -z "$OFFICIAL_5H" ] || [ -z "$OFFICIAL_WEEK" ]; then
    ESTIMATE_LABEL=" · estimate"
elif [ -z "$FABLE_USAGE_FILE" ]; then
    ESTIMATE_LABEL=" (estimate)"
else
    ESTIMATE_LABEL=""
fi

OUTPUT="${BRAND} ${CYAN}⏱${RESET} sess left: ${C5H}${PCT_5H}%${RESET} (${RESET_5H_STR}) · week left: ${CWK}${PCT_WEEK}%${RESET} (reset ${RESET_WEEK_STR}) · fable: ${FABLE_STR}${ESTIMATE_LABEL} ${CREDIT}"

# Tagline: second row under the metrics, italic dim.
# Passive marketing on every refresh without cluttering the data line.
TAGLINE="${ITALIC}${WHITE}Never let the /usage popup surprise you.${RESET}"

# --- Write cache and print ---
{
    echo -e "$OUTPUT"
    echo -e "$TAGLINE"
} > "$CACHE_FILE"
cat "$CACHE_FILE"
exit 0
