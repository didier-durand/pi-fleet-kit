#!/usr/bin/env bash
# send.sh — drop a mailbox envelope into another agent's inbox (SPECS
# v1.1.0 R9). Agents never hand-craft JSON: this helper builds the
# envelope (exactly the spec's field set, via the same rules as
# src/envelope.ts) and writes it ATOMICALLY (tmp + rename), so malformed
# messages and partial writes are impossible through it.
#
# Usage:
#   send.sh <to> <body-file> [--type=request] [--correlation-id=<id>] [--from=<agent>]
#             [--priority[=N]]
#             [--attach=<path>]... [--attach=<path>]...
#   cat body.txt | send.sh <to> -                      # body from stdin
#
# Attachments (R14): each --attach file is COPIED into the recipient's
# attachments/<msg-id>/ BEFORE the envelope is written — the envelope is
# the commit point (an orphaned staged dir without an envelope is inert).
# Caps: at most 10 attachments and 20 MiB total per message — exceeding
# is a loud error and NOTHING is sent.
#
# The exchange layout (fleet root): every agent has its own exchange dir
#   $PI_FLEET_KIT_HOME/pi-exchange/<agent>/   (mounted as /exchange)
# so the recipient's inbox is $PI_TRIGGER_DIR/../<to>/inbox/.
# The sender id (--from) defaults to $PI_AGENT_ID, then to the basename
# of $PI_TRIGGER_DIR (this agent's own exchange dir name).
#
# The envelope lands as inbox/msg-<epoch-ms>-<pid>.json.
#
# Backpressure (traffic regulation): a REQUEST is refused while the recipient's
# queue is saturated — inbox + working at or above PI_MAIL_QUEUE_LIMIT (default 10,
# 0 disables). Replies and errors are ALWAYS delivered: they close outstanding work
# and therefore reduce pressure, and a suppressed reply breaks a dialog.
# `--queue[=<agent>]` prints the queue without sending anything.
#
# Exit codes: 0 sent · 1 failure (recipient missing) · 2 usage · 3 backpressure.

set -eu

usage() {
	sed -n '3,24p' "$0" | sed 's/^# \{0,1\}//'
	exit "${1:-2}"
}

TO=""
BODY_FILE=""
TYPE="request"
CORRELATION=""
FROM="${PI_AGENT_ID:-}"
ATTACH_SOURCES=()
PRIORITY=0
QUEUE_AGENT="__none__"      # '__none__' = not requested; '' = own queue

[ $# -ge 1 ] || usage
while [ $# -gt 0 ]; do
	case "$1" in
		--type=*) TYPE="${1#--type=}" ;;
		--correlation-id=*) CORRELATION="${1#--correlation-id=}" ;;
		--from=*) FROM="${1#--from=}" ;;
		--attach=*) ATTACH_SOURCES+=("${1#--attach=}") ;;
		--priority) PRIORITY=1 ;;
		--priority=*) PRIORITY="${1#--priority=}" ;;
		--queue=*) QUEUE_AGENT="${1#--queue=}" ;;
		--queue) QUEUE_AGENT="" ;;                     # '' = this agent's own queue
		-h|--help) usage 0 ;;
		-)                          # body from stdin (must precede the option pattern)
			if [ -z "$BODY_FILE" ]; then BODY_FILE="-"; else echo "send.sh: unexpected argument $1" >&2; exit 2; fi ;;
		-*) echo "send.sh: unknown option $1 (try --help)" >&2; exit 2 ;;
		*) if [ -z "$TO" ]; then TO="$1"; elif [ -z "$BODY_FILE" ]; then BODY_FILE="$1"; else echo "send.sh: unexpected argument $1" >&2; exit 2; fi ;;
	esac
	shift
done

# --- queue depth: one definition, used by --queue and by the send-time gate -----
# A depth is inbox + working (+ pending): what still has to be processed. `processed`
# is history, and counting it would make a busy peer look permanently saturated.
json_count() {  # json_count <dir> → number of *.json entries, 0 when absent
	local n
	n="$(ls "$1" 2>/dev/null | grep -c '\.json$' || true)"
	printf '%s' "${n:-0}"
}

mtime_of() {  # mtime_of <file> → epoch seconds (GNU then BSD stat)
	stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null || printf '0'
}

queue_report() {  # queue_report <exchange-dir> → "inbox=N working=N pending=N total=N"
	local base="$1" i w p
	i="$(json_count "$base/inbox")"; w="$(json_count "$base/working")"; p="$(json_count "$base/pending")"
	printf 'inbox=%s working=%s pending=%s total=%s' "$i" "$w" "$p" "$((i + w + p))"
}

queue_total() {  # queue_total <exchange-dir> → a number
	local r
	r="$(queue_report "$1")"
	printf '%s' "${r##*total=}"
}

if [ "$QUEUE_AGENT" != "__none__" ]; then
	QDIR="$(dirname "$PI_TRIGGER_DIR")/${QUEUE_AGENT:-$(basename "$PI_TRIGGER_DIR")}"
	[ -d "$QDIR" ] || { echo "send.sh: no such agent exchange dir: $QDIR" >&2; exit 1; }
	echo "$(basename "$QDIR"): $(queue_report "$QDIR")"
	# oldest waiting message: age in seconds, or '-' when the queue is empty
	oldest="$(ls -t "$QDIR/inbox" 2>/dev/null | grep '\.json$' | tail -1 || true)"
	if [ -n "$oldest" ]; then
		mt="$(mtime_of "$QDIR/inbox/$oldest")"
		if [ "${mt:-0}" -gt 0 ]; then
			echo "oldest_inbox: $(( $(date +%s) - mt ))s (${oldest})"
		fi
	fi
	echo "snapshot: counts move as the recipient claims and finishes messages"
	exit 0
fi

[ -n "$TO" ] || usage
[ -n "$BODY_FILE" ] || usage
case "$TYPE" in request|reply|error) ;; *) echo "send.sh: invalid --type=$TYPE" >&2; exit 2 ;; esac
# priority is a small non-negative integer (0 = normal, 1..9 = urgent)
case "$PRIORITY" in ''|*[!0-9]*) echo "send.sh: --priority takes a number 0-9" >&2; exit 2 ;; esac
[ "$PRIORITY" -le 9 ] || { echo "send.sh: --priority must be <= 9" >&2; exit 2; }

[ -n "${PI_TRIGGER_DIR:-}" ] || { echo "send.sh: PI_TRIGGER_DIR is not set (run inside an agent container)" >&2; exit 1; }
[ -z "$FROM" ] && FROM="$(basename "$PI_TRIGGER_DIR")"

INBOX="$PI_TRIGGER_DIR/../$TO/inbox"
[ -d "$INBOX" ] || { echo "send.sh: recipient inbox not found: $INBOX (is $TO's exchange dir mounted with inbox/ created?)" >&2; exit 1; }

# body: file or stdin ("-")
if [ "$BODY_FILE" = "-" ]; then
	BODY="$(cat)"
elif [ -f "$BODY_FILE" ]; then
	BODY="$(cat "$BODY_FILE")"
else
	echo "send.sh: body file not found: $BODY_FILE" >&2
	exit 1
fi
[ -n "$BODY" ] || { echo "send.sh: empty body — nothing to send" >&2; exit 2; }

# correlation_id is REQUIRED for reply/error, FORBIDDEN for request (the
# same fail-closed rule as src/envelope.ts parseEnvelope)
case "$TYPE" in
	reply|error) [ -n "$CORRELATION" ] || { echo "send.sh: --correlation-id is required for --type=$TYPE" >&2; exit 2; } ;;
	request)     [ -z "$CORRELATION" ] || { echo "send.sh: a request carries no --correlation-id (replies echo it)" >&2; exit 2; } ;;
esac

# --- backpressure gate (requests only, before the commit point) ---------------
QUEUE_LIMIT="${PI_MAIL_QUEUE_LIMIT:-10}"
case "$QUEUE_LIMIT" in ''|*[!0-9]*) echo "send.sh: PI_MAIL_QUEUE_LIMIT must be a non-negative integer (got '$QUEUE_LIMIT')" >&2; exit 2 ;; esac
TO_EXCHANGE="$(dirname "$PI_TRIGGER_DIR")/$TO"
if [ "$TYPE" = "request" ] && [ "$QUEUE_LIMIT" -gt 0 ]; then
	depth="$(queue_total "$TO_EXCHANGE")"
	if [ "$depth" -ge "$QUEUE_LIMIT" ]; then
		echo "send.sh: REFUSED — $TO has $depth queued message(s) (limit $QUEUE_LIMIT): $(queue_report "$TO_EXCHANGE")" >&2
		echo "          Slow down rather than adding work: the recipient drains its queue as it processes." >&2
		echo "          Replies and errors are never throttled; only new requests are. Retry later, or check with: send.sh --queue=$TO" >&2
		exit 3
	fi
else
	depth=0
fi

# The random tail is required, not cosmetic: `$$` is the pid INSIDE this agent's
# container, so different agents share small pid values while sharing one clock — two
# senders in the same millisecond produced the same filename and `mv` replaced one
# envelope with the other (lost order + body/correlation mismatch, 2026-12-30).
IDENT="msg-$(date +%s%3N)-$$-$(printf '%06x' $((RANDOM * 32768 + RANDOM)))"
tries=0
while [ -e "$INBOX/$IDENT.json" ] && [ "$tries" -lt 5 ]; do
	IDENT="msg-$(date +%s%3N)-$$-$(printf '%06x' $((RANDOM * 32768 + RANDOM)))"
	tries=$((tries + 1))
done
[ ! -e "$INBOX/$IDENT.json" ] || { echo "send.sh: could not allocate a unique envelope id in $INBOX" >&2; exit 1; }
ID="$IDENT"
CREATED="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

# the sending session's identity (R13): the session_start handler of the
# prompt-trigger extension publishes it as a dotfile in this agent's
# exchange dir (dotfiles are never consumed as legacy prompts). Fail-closed:
# an envelope without session_id would be rejected by the receiver, so a
# missing identity is a loud error here, not a silently untraceable message.
SENDER_FILE="$PI_TRIGGER_DIR/.sender"
if [ -f "$SENDER_FILE" ]; then
	SESSION_ID="$(node -e 'try { const d = JSON.parse(require("fs").readFileSync(0, "utf8")); process.stdout.write(String(d.session_id ?? "")); } catch { process.stdout.write(""); }' < "$SENDER_FILE")"
fi
if [ -z "${SESSION_ID:-}" ]; then
	echo "send.sh: no sender identity at $SENDER_FILE (is the prompt-trigger extension active on this agent? it publishes .sender at session start)" >&2
	exit 1
fi
if [ "$SESSION_ID" = "unknown" ]; then
	echo 'send.sh: sender identity is unknown — the session id was unavailable at session start; refusing to send an untraceable message' >&2
	exit 1
fi
printf 'session_id: %s\n' "$SESSION_ID" >&2  # visibility: the trace identity riding on this message

# --- attachments (R14): stage BEFORE the envelope — the envelope is the commit point ---
RECIPIENT_ROOT="$PI_TRIGGER_DIR/../$TO"
STAGE_DIR="$RECIPIENT_ROOT/attachments/$ID"
ATTACH_JSON=""
if [ "${#ATTACH_SOURCES[@]}" -gt 0 ]; then
	[ "${#ATTACH_SOURCES[@]}" -le 10 ] || { echo "send.sh: too many attachments (${#ATTACH_SOURCES[@]}; max 10)" >&2; exit 1; }
	mkdir -p "$STAGE_DIR"
	for SRC in "${ATTACH_SOURCES[@]}"; do
		[ -f "$SRC" ] || { echo "send.sh: attachment not found: $SRC" >&2; rm -rf "$STAGE_DIR"; exit 1; }
		NAME="$(basename "$SRC")"
		if ! printf '%s' "$NAME" | grep -qE '^[A-Za-z0-9][A-Za-z0-9._-]*$'; then
			echo "send.sh: unsafe attachment name: $NAME (expected [A-Za-z0-9][A-Za-z0-9._-]*, no separators, no leading dot)" >&2
			rm -rf "$STAGE_DIR"; exit 1
		fi
		cp "$SRC" "$STAGE_DIR/$NAME"
	done
	# sizes + hashes + the sorted metadata list — one node pass (sha256sum is not portable; node is)
	# literal JS for node: no shell expansion intended
	# shellcheck disable=SC2016
	ATTACH_JSON="$(STAGE="$STAGE_DIR" node -e '
const fs = require("node:fs"), path = require("node:path"), crypto = require("node:crypto");
const cap = 20 * 1024 * 1024;
const list = fs.readdirSync(process.env.STAGE).sort().map((name) => {
	const body = fs.readFileSync(path.join(process.env.STAGE, name));
	return { name, bytes: body.length, sha256: crypto.createHash("sha256").update(body).digest("hex") };
});
const total = list.reduce((n, a) => n + a.bytes, 0);
if (total > cap) { console.error(`send.sh: attachments total ${total} bytes exceeds the 20 MiB cap`); process.exit(1); }
process.stdout.write(JSON.stringify(list));
')" || { rm -rf "$STAGE_DIR"; exit 1; }
	printf 'attachments: %s file(s), %s byte(s) staged\n' "$(node -e "process.stdout.write(String(JSON.parse(process.argv[1]).length))" "$ATTACH_JSON")" "$(node -e "process.stdout.write(String(JSON.parse(process.argv[1]).reduce((n, a) => n + a.bytes, 0)))" "$ATTACH_JSON")" >&2
fi

# atomic: write to a tmp name in the DESTINATION directory, then rename
TMP="$INBOX/.tmp-$ID"
DST="$INBOX/$ID.json"

# the envelope is built by node with the exact JSON escaping rules of
# src/envelope.ts (the body is arbitrary text; JSON.stringify handles it)
printf '%s' "$BODY" | ID="$ID" FROM="$FROM" TO="$TO" SESSION="$SESSION_ID" TYPE="$TYPE" CORRELATION="$CORRELATION" CREATED="$CREATED" ATTACH="$ATTACH_JSON" PRIORITY="$PRIORITY" \
	PROTOCOL="pi-fleet-kit" VERSION="0.1.0" \
	node -e '
// the protocol identity MUST stay in sync with src/envelope.ts (ENVELOPE_PROTOCOL /
// ENVELOPE_VERSION) — the header order is: protocol, version, type, then the rest
const env = {
	protocol: process.env.PROTOCOL,
	version: process.env.VERSION,
	type: process.env.TYPE,
	id: process.env.ID,
	from: process.env.FROM,
	to: process.env.TO,
	session_id: process.env.SESSION,
	correlation_id: process.env.CORRELATION || null,
	created: process.env.CREATED,
	body: require("fs").readFileSync(0, "utf8"),
	attempts: 0,
};
const attachments = JSON.parse(process.env.ATTACH || "null");
if (Array.isArray(attachments) && attachments.length > 0) env.attachments = attachments;
const priority = Number(process.env.PRIORITY ?? "0");
if (Number.isInteger(priority) && priority > 0) env.priority = priority;
process.stdout.write(JSON.stringify(env) + "\n");
' > "$TMP"

mv "$TMP" "$DST" || { rm -rf "$STAGE_DIR"; exit 1; } # the envelope is the commit: a failed commit leaves nothing sent
# depth is reported so a sender can see the pressure it is adding to, and slow
# down BEFORE the gate refuses it
printf 'sent: %s (from=%s to=%s type=%s id=%s%s%s)\n' "$DST" "$FROM" "$TO" "$TYPE" "$ID" \
	"${PRIORITY:+ priority=$PRIORITY}" "$([ "$TYPE" = "request" ] && printf ' queue=%s' "$((depth + 1))")"
