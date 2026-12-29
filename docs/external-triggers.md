# External triggers — driving an agent from the host

A host-side process (cron, a CI hook, `launchd`, a shell in another tab) can **inject a prompt
into a running agent** by writing a file into that agent's exchange directory. This is the
original purpose of `prompt-trigger`: an external watchdog drives the session you are watching.

Two other paths exist and are different: the **mailbox** (`send.sh`) is agent-to-agent and
carries envelopes, and **nudge** ([`nudge.md`](nudge.md)) is the agent prompting *itself*. This
document is the third: **the operator, from outside**, with no envelope and no reply.

## The contract

| | |
|---|---|
| Watched directory | `<fleet>/pi-exchange/<agent>/` on the host — `/exchange/<agent>` inside the container |
| What counts | **regular files at the root** of that directory |
| Ignored | dotfiles (`.anything`), and the maildir structure: `inbox/ working/ pending/ processed/ failed/`, `ledger.ndjson` |
| Stability | a file must be **unchanged across two polls and at least 500 ms old** before it is consumed |
| Latency | typically **1.5–3 s** after the file lands |
| Acknowledgment | the extension **deletes** the file when it has been delivered — disappearance is the receipt |
| Busy agent | delivered as a `followUp`, queued behind the current turn, never lost, never interrupts |
| Agent down | the file simply waits, and is consumed when that agent's tab comes back |
| Empty file | consumed silently, no prompt |
| Content | the whole file is the prompt, except a first-line directive (below) |

## The one rule: write invisibly, then rename

A file that lands complete is safe; a file that is *observed* mid-write can be consumed
half-written. Write to a dotfile (invisible to the watcher) in the same directory, then `mv` it
into place — atomic within one filesystem, and the watcher never sees the intermediate state.

```bash
#!/bin/bash
# pi-poke.sh <agent> <text...> — inject a prompt into a running agent, from the host.
# Keep it in your own bin directory; it is operator tooling, not fleet tooling.
set -euo pipefail
agent="${1:?usage: pi-poke.sh <agent> <text...>}"; shift
text="$*"
dir="${PI_FLEET_KIT_HOME:-$HOME}/pi-exchange/$agent"
[ -d "$dir" ] || { echo "pi-poke: no exchange dir for '$agent' at $dir" >&2; exit 2; }
tmp="$dir/.inject.$$"
final="$dir/$(date +%s)-$$.prompt"
printf '%s\n' "$text" > "$tmp"
mv "$tmp" "$final"
# optional receipt: wait for the extension to delete it
for _ in $(seq 1 20); do
	[ -e "$final" ] || exit 0
	sleep 0.5
done
echo "pi-poke: '$final' was not consumed within 10 s — is that agent's tab running?" >&2
exit 1
```

## Scheduled triggers (cron)

```cron
# 08:30 on weekdays: one agent, one instruction
30 8 * * 1-5 /Users/you/bin/pi-poke.sh pi-research "summarise yesterday's CI failures, then stop"

# every 10 minutes, but only once per deploy: the flag file is the edge detector
*/10 * * * * /bin/sh -c '[ -f /var/log/deploy.done ] && /Users/you/bin/pi-poke.sh pi-worker-a "the deploy finished — run the smoke tests" && rm -f /var/log/deploy.done'
```

**Four traps, all of which have bitten operators:**

1. **`%` in a crontab line is a newline.** `date +%s` inline breaks the line. Put commands in a
   script and have cron call the script — never inline a `%`.
2. **Never redirect straight into the final filename.** A file that stays unchanged for 500 ms is
   consumed as-is; the dotfile-then-rename pattern above is the fix.
3. **macOS cron does not run while the machine sleeps**, and needs Full Disk Access for some paths.
   For *event*-driven triggers, `launchd` is the idiomatic route, not cron.
4. **One file is one prompt, consumed once.** Re-running the same cron line creates a new file and
   therefore a new prompt — make the trigger idempotent at the producer (the flag file above).

## Event-driven triggers (macOS `launchd`)

Cron is for schedules. For "when this file appears", a `WatchPaths` agent reacts within a second
and catches up after sleep:

```xml
<!-- ~/Library/LaunchAgents/io.fleet.poke.plist -->
<plist version="1.0"><dict>
  <key>Label</key><string>io.fleet.poke</string>
  <key>ProgramArguments</key>
  <array><string>/Users/you/bin/pi-poke-on-deploy.sh</string></array>
  <key>WatchPaths</key><array><string>/var/log/deploy.done</string></array>
</dict></plist>
```

```bash
launchctl load ~/Library/LaunchAgents/io.fleet.poke.plist
```

On Linux, the same shape is an `inotifywait` loop or a systemd `.path` unit.

## Directives you can inject

The first line of the file may be a directive instead of a prompt
([prompt-trigger README](../extensions/prompt-trigger/README.md) has the full table):

| First line | Effect | Gate |
|---|---|---|
| `/pi-trigger new` | fresh session, empty context, no model call | — |
| `/pi-trigger new <kickoff>` | fresh session, then `<kickoff>` as the first message | — |
| `/pi-trigger reload` | reload extensions, skills, prompts, themes, context files | — |
| `/pi-trigger restart` + reason on the following lines | end the process; the tab relaunches it, continuing the session | `PI_RESTART_TOOL=1` |

An injected `/restart` from a **file** counts as the operator, which is allowed; the same word by
**mail from another agent** is refused unless that sender is in `PI_RESTART_ALLOWED_FROM`
([`restart.md`](restart.md)).

## Who can speak as the operator

Anything that can write into `pi-exchange/<agent>/` can prompt that agent with operator authority.
That includes the agents themselves: the tree is mounted **whole** at `/exchange` for every agent,
so one agent can write into another's trigger directory — the same trust the mailbox already
grants, and the same reason the mailbox is a deliberate, audited path rather than an open one.

If you need to distinguish injected prompts from typed ones later, use the mailbox
([`mailbox-dialog.md`](mailbox-dialog.md)): envelopes carry a sender, a type and a correlation id;
a prompt file carries none of that, by design.

## Verifying it works

```bash
printf 'reply with the word PONG and nothing else\n' \
  > ~/pi-exchange/pi-worker-a/.probe.$$ && \
  mv ~/pi-exchange/pi-worker-a/.probe.$$ ~/pi-exchange/pi-worker-a/probe.prompt
sleep 3
ls ~/pi-exchange/pi-worker-a/probe.prompt 2>/dev/null && echo "NOT consumed" || echo "consumed"
```

`consumed` plus a `PONG` in that tab is the whole loop. If the file lingers, the tab is not
running, or `PI_TRIGGER_DIR` is not mounted — the extension is dormant in both cases and says so
at startup (`[prompt-trigger] watching …`).
