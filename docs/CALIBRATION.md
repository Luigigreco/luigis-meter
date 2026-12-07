# Calibration Guide

luigis-meter estimates Claude Code Max plan quota from local transcripts.
The default limits are tuned for **Max 20x** but they are community
estimates, not official Anthropic numbers. Your actual limits may differ.

This guide shows how to tune `CLAUDE_MAX_5H_TOKENS` and
`CLAUDE_MAX_WEEKLY_TOKENS` until the meter matches Claude Code's built-in
`/usage` popup.

**If you pipe the statusline JSON to the meter, session and week need no calibration**: they
come from `rate_limits` (see the README). What follows applies to the Fable gauge and to the
fallback estimate.

## How counting works

**Recalibrate if you tuned your limits before 2026-12-04.** Two things changed. Earlier
versions summed every transcript line, counting each API call once per content block. And every model weighed the same; now each call is weighted by its API list
price, and limits are expressed in micro-dollars. The variable names still say TOKENS.
The shipped defaults are estimates scaled from the old ones; run the steps below against your
own `/usage` popup to get exact values.
Anthropic does not publish how plan quotas weigh each model: list price is an assumption.

Both limits are expressed in **micro-dollars of API-equivalent cost**, mirroring
Anthropic pricing ratios:

```
weighted = tokens x list price per model (USD per million tokens), in micro-dollars
```

Cache reads are routinely 99% of raw transcript volume; counting them at
full weight saturates the gauge on heavy days while `/usage` still shows
headroom. Defaults: `CLAUDE_MAX_5H_TOKENS=160000000` (160M micro-USD per
5h block), `CLAUDE_MAX_WEEKLY_TOKENS=1600000000` (1.6B micro-USD per week),
estimates scaled from earlier Max 20x tuning.

The 5h block follows Anthropic semantics: it starts at the **first message
after the previous block expired** (floored to the top of the hour) and
closes 5h later — not a rolling "last 5 hours" lookback, which would pin
the countdown at `0h 0m left` under continuous use.

## Prerequisites

- luigis-meter installed and working
- An active Claude Code session with some recent usage (last 1-2 hours)

## Step 1 — Capture the ground truth

Open Claude Code, type `/usage`, and note both percentages **exactly as shown**:

```
Current session  →  X% used  ·  Resets in Yh Zm
Weekly (All)     →  A% used  ·  Resets Day HH:MM
```

Write down:

- `session_used_real` = X
- `weekly_used_real` = A

## Step 2 — Capture the meter output at the same moment

In another terminal (or via the statusline), read luigis-meter's output:

```
⏱ sess left: B% (...) · week left: C% (...) · estimate
```

Convert to "used":

- `session_used_meter` = 100 - B
- `weekly_used_meter` = 100 - C

## Step 3 — Compute the tuning factor

```
5h_factor   = session_used_meter / session_used_real
week_factor = weekly_used_meter / weekly_used_real
```

If the factor is >1, the meter is over-counting (raise the limit).
If the factor is <1, the meter is under-counting (lower the limit).

```
new_5h_limit   = current_5h_limit   × (session_used_meter / session_used_real)
new_week_limit = current_week_limit × (weekly_used_meter / weekly_used_real)
```

### Worked example

Suppose:

- `/usage` shows: session 14% used, weekly 54% used
- luigis-meter shows: `sess left 86%` (→ 14% used), `week left 38%` (→ 62% used)

Session is already aligned (14% ≈ 14%). Weekly is over-counting
(62% > 54%), so we scale up the weekly limit:

```
new_week_limit = 1_600_000_000 × (62 / 54) ≈ 1_837_037_037
```

## Step 4 — Apply the new limits

Add to `~/.zshrc` (or `~/.bashrc`):

```bash
export CLAUDE_MAX_5H_TOKENS=160000000
export CLAUDE_MAX_WEEKLY_TOKENS=1840000000
```

Reload:

```bash
source ~/.zshrc
```

Clear the cache:

```bash
rm -f "${TMPDIR:-/tmp}"/luigis-meter.*.cache
```

Re-run `luigis-meter.sh` and compare again.

## Step 5 — Share your calibration

If your tuned values are stable over several days, **please share them**
by opening a [calibration issue](https://github.com/Luigigreco/luigis-meter/issues/new?template=calibration.yml)
with:

- Your plan tier (Max 5x / Max 20x / Pro)
- Final `CLAUDE_MAX_5H_TOKENS` value
- Final `CLAUDE_MAX_WEEKLY_TOKENS` value
- Optional: your typical workload (light refactor / heavy agentic / mixed)

The more data points we collect, the better the defaults get for everyone.

## Why can't luigis-meter just read the real numbers?

Anthropic's `/usage` popup fetches percentages from a server-side endpoint
that is not exposed to external tools. Claude Code itself passes a JSON
payload to statusline scripts via stdin, but that payload does NOT include
plan quota information — only `cost`, `context_window`, and model metadata.

Until Anthropic surfaces plan quotas in the statusline JSON, any external
tool has to estimate from local transcript data. luigis-meter is just the
simplest way to do that, not magic.
