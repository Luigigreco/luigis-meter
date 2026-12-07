# luigis-meter

[\![powered by luigis-meter](https://img.shields.io/badge/powered%20by-luigis--meter-ff79c6?style=flat-square)](https://github.com/Luigigreco/luigis-meter)

> Know exactly how much Claude Code runway you have — 5h session and weekly —
> before the `/usage` popup would tell you. Statusline-native, calibratable, MIT.

**luigis-meter** is a terminal-native quota indicator for Claude Code Max
users. It reads your local transcripts, estimates how much of your 5-hour
session and weekly Max plan quota is still available, and surfaces it right
in your statusline. No more `/usage` popup hunting.

![luigis-meter in action — real Claude Code statusline](docs/screenshot.png)

## Why

Claude Code's built-in `/usage` popup is great — but it's a popup. You have
to interrupt your flow, type a command, read numbers, close it. If you work
intensely enough to hit Max plan limits, you want that information **always
visible**, not one keystroke away.

luigis-meter puts the gauge where you already look: your statusline.

## Features

- ⏱ **Session 5h remaining** — with countdown to reset
- 📅 **Weekly remaining** — with reset day/time
- 🎨 **Color-coded** — green (safe), yellow (watch), red (danger)
- 🚀 **Fast** — 30s cache, <10ms on warm reads
- 📦 **Zero runtime deps** — bash, jq, awk, find, date. Already on macOS/Linux.
- 🔧 **Calibratable** — override defaults via environment variables
- 🏷️ **Brand-visible** — `luigis-meter` prefix identifies the tool at a glance

## Install

### One-liner

```bash
curl -sSL https://raw.githubusercontent.com/Luigigreco/luigis-meter/main/install.sh | bash
```

This downloads `luigis-meter.sh` into `~/.claude/scripts/` and prints the
snippet to paste into your existing `~/.claude/statusline.sh`. It never
overwrites files without asking.

### Manual

```bash
mkdir -p ~/.claude/scripts
curl -o ~/.claude/scripts/luigis-meter.sh \
  https://raw.githubusercontent.com/Luigigreco/luigis-meter/main/luigis-meter.sh
chmod +x ~/.claude/scripts/luigis-meter.sh
```

Then add to your `~/.claude/statusline.sh`, just before the final `echo`:

```bash
METER_LINE=$(bash ~/.claude/scripts/luigis-meter.sh 2>/dev/null)
```

And after the final `echo`:

```bash
[ -n "$METER_LINE" ] && echo -e "$METER_LINE"
```

If you don't have a `statusline.sh` yet, see `examples/statusline.sh.example`
for a minimal starting point.

## Output format

```
luigis-meter ⏱ sess left: 85% (2h 13m left) · week left: 39% (reset Sun 14:59) · fable: 72% · estimate
```

| Part                | Meaning                                       |
| ------------------- | --------------------------------------------- |
| `lm`                | brand prefix — this is luigis-meter           |
| `⏱`                | visual marker for the meter line              |
| `sess left: N%`     | percent of the 5-hour session block remaining |
| `(Nh Nm left)`      | time until the current 5-hour block resets    |
| `week left: N%`     | percent of the weekly quota remaining         |
| `(reset Day HH:MM)` | next weekly reset                             |
| `fable: N%`         | percent of the weekly Fable 5 cap remaining   |
| `estimate`          | reminder that these are local estimates       |

### Official session and week percentages

Claude Code passes a `rate_limits` object in the
[statusline JSON](https://code.claude.com/docs/en/statusline). Pipe that JSON to the meter:

```bash
INPUT=$(cat)
printf '%s' "$INPUT" | bash ~/.claude/scripts/luigis-meter.sh
```

`sess left` and `week left` then show the official values and need no calibration. The line
ends with `fable: N% (estimate)`: there is no Fable field, so that gauge stays local.
A missing, invalid or expired window falls back to the local estimate, marked `· estimate`.
The field is present for claude.ai subscribers after the first response of a session.
An idle session shows the values from its last response.

If you have your own source for the Fable percentage, set `CLAUDE_FABLE_USAGE_FILE` to a file
holding one line, `<epoch> <used%>`. The meter shows the percent left with the time of the
reading. A missing reading, or one older than 30 minutes, shows `fable: n/d`. The meter does
not produce that file.

Colors follow "remaining" semantics: green >50%, yellow 20-50%, red <20%.

## Defaults (Max 20x)

Limits are expressed in **micro-dollars of API-equivalent cost**
(`tokens x list price per model (USD per million tokens)`), so cache reads
— routinely 99% of raw transcript volume — don't saturate the gauge.
Default limits are estimates scaled from earlier Max 20x calibrations:

```bash
CLAUDE_MAX_5H_TOKENS=160000000      # 160M micro-USD per 5h block
CLAUDE_MAX_WEEKLY_TOKENS=1600000000 # 1.6B micro-USD per week
CLAUDE_FABLE_WEEKLY_TOKENS=955000000 # 955M micro-USD per week, claude-fable-5 family
CLAUDE_WEEKLY_RESET_DOW=7           # weekly reset day, 1=Mon .. 7=Sun
CLAUDE_WEEKLY_RESET_HHMM=14:59      # weekly reset time, local
```

If the numbers drift for you, see [CALIBRATION.md](docs/CALIBRATION.md)
for the retuning procedure, and consider sharing your tuned values via
the [calibration issue template](https://github.com/Luigigreco/luigis-meter/issues/new?template=calibration.yml).

## FAQ

**Q: Why does my `sess left` show high % but `(0h 0m left)` or `(resetting...)`?**

A: Not a bug. Claude Code's 5-hour session block starts from your **first
message after the previous block expired** (floored to the top of the
hour) and closes 5 hours later regardless of how much you used. If you
sent one message almost 5h ago and then nothing, you'll see high
"remaining" but imminent reset. Once the block expires, the gauge starts
fresh. This matches the `/usage` popup semantics.

**Q: Why are the defaults tuned for Max 20x specifically?**

A: That's the tier the original author uses. Max 5x and Pro users should
expect the defaults to drift significantly — please retune via
[CALIBRATION.md](docs/CALIBRATION.md) and consider opening a calibration
issue so the community can converge on per-tier defaults.

**Q: When does the weekly count reset?**

A: At the last weekly boundary before now, the same way the `/usage` popup
shows "Resets <Day> HH:MM". The default is Sunday 14:59 local time. Your
account may differ: set `CLAUDE_WEEKLY_RESET_DOW` (1=Mon .. 7=Sun) and
`CLAUDE_WEEKLY_RESET_HHMM` to the values in your popup.

**Q: How are cache tokens counted?**

A: At their real billing weight, not at face value:
`tokens x list price per model (USD per million tokens)`. Claude Code
uses prompt caching aggressively, so cache reads are routinely 99% of
raw transcript volume — counting them at full weight would saturate the
gauge to 0% on heavy days, while ignoring them entirely would miss real
consumption. Each token type is priced at the model's API list price.

**Q: Can this push me over the limit faster by running frequently?**

A: No. The script only **reads** local JSONL files that already exist. It
makes zero API calls to Anthropic. Running it every second costs nothing.

**Q: What if Anthropic changes the Max plan limits?**

A: The hardcoded defaults will go stale. Either wait for a new release
that updates them, or retune via env vars yourself. Calibration issues
are the mechanism for catching drift quickly.

## How it works

luigis-meter scans `~/.claude/projects/**/*.jsonl` (Claude Code's local
transcript files), sums the list-price cost of each call for the current 5h
block and week, and divides by the quota limits.

The meter makes **no** connection to Anthropic's servers. Without `rate_limits` on stdin
it is a local estimate based on data Claude Code already writes to disk. Quality depends on
calibration.

### What is counted

- `.message.usage.input_tokens`
- `.message.usage.output_tokens`
- `.message.usage.cache_creation_input_tokens`
- `.message.usage.cache_read_input_tokens`

One API call is counted once. Claude Code writes one transcript line per content block
(thinking, text, each tool call) and repeats the call's full `usage` on every line; the meter
keeps one line per `message.id` + `requestId`.
Each call is weighted by its list price: tokens times the per-model price in USD per million
tokens, so the totals and the limits are in micro-dollars of API-equivalent cost.

### What is NOT counted

- Tool call overhead and server tool tokens (not exposed in transcripts)

## Limitations

- **Not authoritative**: Anthropic's `/usage` popup uses server-side data.
  This tool uses local transcripts. They can diverge.
- **Weekly reset is configured, not read**: the meter counts from the last
  `CLAUDE_WEEKLY_RESET_DOW` / `HHMM` boundary. Set both to match your `/usage` popup.
- **Limits drift over time**: If Anthropic changes Max plan quotas, the
  hardcoded defaults will go stale. Recalibrate periodically.
- **Single-tier counting**: Sonnet and Opus costs are summed together.

## Show it off

Using luigis-meter? Add this badge to your README and give the tool a home on
your projects:

[\![powered by luigis-meter](https://img.shields.io/badge/powered%20by-luigis--meter-ff79c6?style=flat-square)](https://github.com/Luigigreco/luigis-meter)

Markdown to copy-paste:

```markdown
[\![powered by luigis-meter](https://img.shields.io/badge/powered%20by-luigis--meter-ff79c6?style=flat-square)](https://github.com/Luigigreco/luigis-meter)
```

Every badge is a backlink. Every backlink makes the next user discover the tool.
Thank you for keeping the runway visible.

## Community

luigis-meter is part of the Claude Code power-user ecosystem. Worth
following for updates, tips, and related tools:

- [@luigigreco on X](https://x.com/luigigreco) — creator, tool updates
- [@ClaudeCodeLog on X](https://x.com/ClaudeCodeLog) — Claude Code changelog bot
- [@tom_doerr on X](https://x.com/tom_doerr) — community tools and experiments
- [@bcherny on X](https://x.com/bcherny) — Claude Code creator (Anthropic)

If you build something on top of luigis-meter or fork it into a variant,
tag `@luigigreco` — I'd love to see it.

## Roadmap

- [x] Initial release
- [x] Brand visible in output (`luigis-meter` prefix)
- [x] Calibrated defaults from real Max 20x data
- [x] FAQ for confusing edge cases
- [ ] Homebrew tap (`brew install luigigreco/meter/luigis-meter`)
- [ ] Community-contributed calibration dataset for Max 5x / Pro tiers
- [ ] Alert mode (`notify-send` when `sess left < 10%`)
- [ ] Split Sonnet / Opus counters (if Anthropic publishes split limits)

## Contributing

Calibration data is gold. If your numbers diverge from `/usage`, open a
[calibration issue](https://github.com/Luigigreco/luigis-meter/issues/new?template=calibration.yml)
with:

- Your plan (Max 5x / Max 20x / Pro)
- Real "used" percentages from `/usage`
- luigis-meter percentages at the same moment
- Your tuned env var values (if any)

The more data points we collect, the better the defaults get for everyone.

## License

MIT. Use it, fork it, rebrand it. If you build something cool on top, I'd
love to hear about it: [@luigigreco on X](https://x.com/luigigreco).

## Credits

- Built by [Luigi Greco](https://github.com/Luigigreco) — because the
  `/usage` popup was never enough.
- Inspired by [ccusage](https://github.com/ryoppippi/ccusage), which solves
  a different slice of the same problem.

---

_A tool from Luigi — built in a terminal, for people who live in a terminal._
