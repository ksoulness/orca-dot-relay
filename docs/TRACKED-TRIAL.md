# The opt-in tracked trial

The raw one-shot (`Relay-OneShot.ps1`) types once and waits inside the same
process. That is enough when the answer comes in a couple of minutes, and it is
the only thing this repository did until now.

This trial is the other half: the same one destination and the same single send,
but with three additions that a longer wait needs — a completion marker that
proves which answer belongs to which question, a local store that survives a
restart, and exactly one temporary scheduled automation per request so the wait
outlives the process that sent it.

It is opt-in, it is separate from the raw path, and it is a **trial**: the parts
that could only be confirmed on a real machine are listed under
[What is verified, and what is not](#what-is-verified-and-what-is-not).

## Why a marker

A web chat has no request ids. If the relay sends "summarise this" twice, the
second answer cannot be told apart from the first by text alone, and an answer
that was already on the page before the send looks exactly like a new one.

So, in the tracked path only, one line is appended to the question:

```
When you have finished answering, end your reply with this exact line on its
own, unchanged, with nothing after it: [[RELAY-<32 random hex characters>]]
```

The marker is fresh for every question, drawn from a cryptographic random
source, and is never reused. An answer counts only when the marker is present
**exactly once, as the last non-empty line**, in the last assistant message that
carries it. That single rule settles reused wording, stale answers, and answers
still being streamed. The marker line is removed before the answer is handed
back, so the requester never sees it.

## Native summary completion (opt-in, one destination at a time)

One page in this workspace refuses the marker outright: asked to end its answer
with `[[RELAY-…]]`, its own assistant answers, in plain words, that it will not
emit a relay validation line. For such a page there is a second, **narrow**
completion mode. It is off by default, it is decided per destination, and it
never appends anything to the question:

```json
"observe": {
  "completion": "native-summary",
  "summary": { "expectedLists": [6, 2] },
  "readExpression": "…"
}
```

That page renders a summary card of its own after the answer, so completion is
decided on structure instead of on a line:

- **the anchor is positional, not textual.** Before anything is typed, the tick
  path records how many user turns the conversation already has. Ours is the one
  turn that appears beyond that count whose text is this question. An identical
  question that was already in the conversation sits at or below the baseline and
  can never be picked, so a recurring wording is not a hazard.
- **and it survives a sliding window.** One measured page kept only its newest
  three turns in the DOM by the time the question came back, so a count of eight
  was no longer a position and a live request was closed as an uncertain
  dispatch while its card sat on the page. The baseline therefore also records
  the **hash of the turn that was newest at the time**. When a read reports no
  more turns than that count, the newest rendered turn still counts if it is this
  question *and* it is not the hashed one — so the identical older question is
  refused, never guessed, and a page that dropped enough old turns no longer
  hides a question that really is there. Without that hash the fallback is not
  available and the request keeps waiting or closes unproven, exactly as before.
- **nothing is appended.** The prompt file is the question, byte for byte — there
  is no marker to strip and none is created.
- **the card must be ours and complete.** Exactly one summary card may belong to
  our turn, it must carry exactly the sections listed in `expectedLists` in that
  order, every section must have exactly the expected number of items, and no
  item may be blank. A card that belongs to an earlier turn is stale; two cards
  for one turn are ambiguous; a card with fewer items than expected is still
  rendering. None of those count, and none are ever joined or guessed at.
- **the page must settle.** Either the page reports its own completion signal, or
  the same card is read unchanged for `settleTicks` extra reads.
- **nothing else counts.** A short "done" bubble on its own is not completion, an
  ordinary unmarked answer is not completion, and the trial never treats "the
  page stopped talking" as finished. If the card never reaches its expected shape
  the request times out like any other.

The page reports the cards it rendered as `summaryCards`, each
`{ turn, title, lists }`, where `turn` is the user turn the card belongs to and
`lists` is the ordered content of every list on the card's face. What gets handed
back is what a reader sees for that turn: the assistant's own bubbles, then each
section of the card with its items on their own lines and a blank line between
sections. The handback, the store and the one temporary automation are the same
as the marker mode — this changes how completion is decided, not how delivery
happens.

**Scope, stated plainly.** This is not a general "the answer finished" signal. It
proves one thing only: *this page rendered a card of exactly this shape for my own
turn.* If that page stops rendering cards, changes its section counts, or renders
a different kind of card for a different task, this mode stops completing and the
request times out — which is why `expectedLists` is per destination and per trial,
why the mode must be switched on deliberately, and why the marker remains the
default everywhere else. Two destinations also cannot both watch one conversation:
the outstanding-request rule is per conversation, so one live request at a time.

What that page has done so far, in counts rather than text: one ordinary **raw**
relay there (no marker appended, none asked for) was handed back to its
originating chat with one opening bubble, the card's short title, an ordered
checklist of 6 items, a short heading, an ordered summary of 2 items and the
closing text last — intact and in order. That is raw handback, not scheduled
tracking: it shows the card exists and survives the trip, not that the
one-minute tick completes, hands back and removes its own automation on it. That
last part is still a coordinated live run away.

### Headings and list numbers are content, not decoration

A card is not a pile of rows. Read as rows alone, a card loses two things a reader
sees: its **headings** (the card's title, and any heading between sections) and
the **numbers** of an ordered list. A page that can report more than bare text
therefore reports its card as an ordered sequence of blocks,
`{ kind: 'text' | 'list', … }`, with each list's own `<ol>`/`<ul>` semantics; the
trial composes the handback from those blocks and keeps both.

The numbering rule is HTML's, never a guess:

- an `<ol start="4">` numbers from 4, and a `<li value="7">` resets to 7 with the
  next item continuing from 8;
- a list whose items already carry their own numbers is **not** numbered again;
- a `<ul>`, or a list whose markup says nothing about ordering, gets **no**
  numbers at all — an unmarked list is reported as unordered rather than guessed
  into an ordered one;
- each block stays its own paragraph and each item its own line, so list
  boundaries survive exactly as the card drew them.

Measured read-only on the card that page had already produced, comparing the old
rows-only handback with the block composition of the very same card: 9 non-empty
lines before, 11 after — exactly the two heading lines added — with 8 numbered
lines and the item text byte-for-byte unchanged (equal hashes over the item
texts). Cardinality (`6,2`) and anchoring are untouched by any of this: the same
one-card-per-turn rule and the same baseline-anchored turn decide completion.

## One reply, several bubbles

Some chat pages render one answer as **several distinct assistant messages** —
bubbles, not paragraphs inside one bubble — and a reader sees them as one reply
in order. The marker goes on the last of them, because that is where the answer
actually ends.

When `observe.readExpression` also returns `answerTurns`, a tick collects every
answer whose turn is the request's own turn (or a later one), in page order,
strips the marker line from whichever bubble carried it, and hands the whole
thing back joined by a blank line. `replies.segmentCount` and
`replies.segments` (hashes, never text) record how many bubbles were joined, and
`-Mode status` keeps showing the one answer file. Ambiguity rules are unchanged
and still win: two *different* answers carrying the marker, or the marker twice
in one bubble, is a refusal, never a concatenation. Without `answerTurns` the
previous behaviour stands exactly as it was: the last marker-carrying bubble is
the answer.

## The shape of one request

| state | meaning | what a tick does |
| --- | --- | --- |
| `planned` | resolved and stored, nothing typed (`-Mode start` without `-Execute`) | waits for a human |
| `sending` | typed and submitted, confirmation not yet written | recovers to `sent` if the marker turn is on the page, otherwise `uncertain_dispatch` |
| `sent` | marker turn confirmed on the page | collects until the answer is complete |
| `answered` | a complete answer is stored in the local answer file | hands it back once |
| `delivered` | handback confirmed (or recorded as unconfirmed) | removes the temporary automation |
| `timed_out` | deadline and late grace both passed | removes the temporary automation |
| `send_rejected` | the page reported quota, disabled or ambiguous send | removes the temporary automation, never resends |
| `quota_blocked` | the page accepted the question and then answered that turn with an explicit limit card | hands a status notice back, then removes the temporary automation; never resends |
| `uncertain_dispatch` | the send could not be proven | removes the temporary automation, never resends |
| `manual_intervention` | the marker turn was edited or deleted by hand | closes without delivering |
| `superseded` | a later user turn appeared after ours | closes without delivering |
| `abandoned` | closed by the operator | removes the temporary automation |
| `failed` | the marker appears in several turns, so nothing can be attributed | closes without delivering |

Only `planned`, `sending`, `sent` and `answered` own their conversation. While
one of them exists, a second `start` in the same conversation is refused with
`RLY421`: two live questions in one chat is exactly how answers get mixed up.

## The automation, and why it is temporary

There is no scheduler in this repository, and no permanent automation. Each
request gets one Orca automation, planned by `-Mode plan`, created only when the
operator asks for it after a confirmed send, and removed once the answer is
handed back (or at the documented deadline, or on any other terminal state):

```
orca automations create --bot <bot> --name relay-<request> \
  --trigger "*/1 * * * *" \
  --precheck "pwsh -NoProfile -File \"<repo>/scripts/Relay-Tracked.ps1\" -ConfigPath \"<cfg>\" -StorePath \"<store>\" -Mode precheck -RequestId <id>" \
  --precheck-timeout 60 \
  --prompt "Run exactly this one relay tick, and do nothing else: pwsh -NoProfile -File \"<repo>/scripts/Relay-Tracked.ps1\" -ConfigPath \"<cfg>\" -StorePath \"<store>\" -Mode tick -RequestId <id> -Execute -Json . Do not type into any page, do not resend, and do not create or remove any automation yourself beyond what that command does." \
  --runs-in new --results-to none --json
```

The command lines above are generated, not retyped. `Relay-Tracked.ps1` has one
`-Mode` plus ordinary flags; there is no `-Precheck` and no `-Tick` parameter,
and a first live trial run proved exactly why that matters: an argv naming
`-Precheck` binds against nothing, so the first scheduled run was skipped. Both
strings are now built by one function, `Get-TrackingEntryCommand`, and the test
suite feeds the generated `precheck` and `tick` lines back through a real shell
into the real entry point (`pwsh -Command`, and `cmd /c` for the second parser),
asserting they exit 0 / 1 / 2 as expected instead of failing parameter binding.

Quoting on Windows, since that is where this runs:

- every value that is not a bare token — any path with a space — is wrapped in
  double quotes by `Format-TrackedCommandArg`, which is what both `cmd` and
  PowerShell accept for a path;
- a value that itself contains a double quote cannot be embedded safely, so it is
  refused (`RLY443`) rather than silently mangled into something that looks
  right and runs somewhere else;
- the request id is a bare token by construction (`req-<hex>`), so it needs no
  quoting, and `-StorePath` is passed explicitly because the run happens in a
  fresh conversation with no useful working directory;
- `-Mode precheck` and `-Mode tick` are *values* of `-Mode`, so they are never
  quoted and never joined: `-Mode precheck`, not `-Modeprecheck`.

The `\"` in the block above are literal double quotes, there because the whole
command is itself passed as one quoted value. The module never builds this as a
shell string: it passes argv elements straight to `orca`, which is why the plan
can be trusted and a hand-retyped copy cannot. Prefer `-CreateAutomation`.

### Fixing an automation an older build created

An automation planned before this fix carries the made-up `-Precheck`, so its
every run is skipped. It does not need to be recreated; edit the two command
strings in place (nothing runs when you edit):

```powershell
orca automations edit <automation-id> `
  --precheck "pwsh -NoProfile -File `"<repo>\scripts\Relay-Tracked.ps1`" -ConfigPath `"<cfg>`" -StorePath `"<store>`" -Mode precheck -RequestId <request>"

orca automations edit <automation-id> `
  --prompt "Run exactly this one relay tick, and do nothing else: pwsh -NoProfile -File `"<repo>\scripts\Relay-Tracked.ps1`" -ConfigPath `"<cfg>`" -StorePath `"<store>`" -Mode tick -RequestId <request> -Execute -Json . Do not type into any page, do not resend, and do not create or remove any automation yourself beyond what that command does."
```

`-Mode plan` prints both strings exactly as this build would create them, so
copy them from there rather than retyping; then confirm with
`orca automations show <automation-id>`.

The tick is deliberately silent. `--runs-in new` gives every run a fresh
conversation and `--results-to none` posts nothing anywhere, because a
one-minute run that reported into a chat would fill it, and the answer is handed
back by the reply call to the original message, not by whatever the scheduled
run says. The run's only jobs are the tick, the evidence in the local store, and
taking its own automation away.

That order matters and is enforced in code: the handback outcome is written to
the store **before** the removal call, because `orca automations remove` deletes
the automation together with its run history, so after removal the local record
is the only evidence left.

`orca automations trigger-options` was checked on the installed Orca (1.4.304):
there is **no** web-page-reply event — Slack, GitHub, Linear, Gmail and calendar
events, plus schedules, are the only starts. A scheduled tick is therefore the
only way to notice a web answer, which is why the trial is built on cron.

The precheck is the safety net for a leaked automation: it exits non-zero as
soon as the request is finished, so even an automation that could not be removed
becomes an inert skip instead of a loop.

### Several requests at once: the store is locked

The store is one file, and every scheduled tick is its own process: each reads
the whole file, changes one record and writes it back. Run two or more requests
at the same time without a lock and the last writer wins, silently dropping the
other's update — an eight-page live pass lost two finished records that way,
after their automations had already removed themselves and their receipts had
already arrived. Nothing double-sent (each send is confirmed against the page),
but the local record no longer matched reality.

So `start`, `tick`, `abandon` and `rebind` all take one machine-wide named mutex
per store for the whole read-modify-write. It is a mutex, not a lock file, so a
crashed process cannot leave a stale lock; a run that cannot get the lock within
the wait (120 s) exits with `RLY427` instead of writing, and the next tick
retries. The cost is only that concurrent ticks take turns.

## Configuration

```json
{
  "worktree": "all",
  "tracking": {
    "storePath": "",
    "bot": "relay",
    "schedule": "*/1 * * * *",
    "deadlineMs": 900000,
    "lateGraceMs": 300000,
    "settleTicks": 1,
    "markerPrefix": "RELAY",
    "runsIn": "new",
    "resultsTo": "none",
    "instruction": "... {marker} ..."
  },
  "targets": {
    "Dot": {
      "urlPrefix": "https://web-dot.example/chat/conversation-id",
      "composer": { "roleRegex": "^textbox$", "nameRegex": "Message Dot" },
      "reply":   { "expression": "..." },
      "observe": {
        "readExpression": "(() => { ... return JSON.stringify({ turns, answers, complete, streaming, send }); })()",
        "conversationRegex": "/chat/(?<conversation>[^/?#]+)",
        "conversationGroup": 1
      }
    }
  }
}
```

`tracking` is the opt-in switch. Without it the file is a raw config and the
tracked entry point refuses it (`RLY400`); with it, the raw one-shot refuses the
file (`RLY115`) rather than quietly ignoring the block.

| key | meaning | default |
| --- | --- | --- |
| `storePath` | where the local request store lives | `%LOCALAPPDATA%\orca-ai-relay\tracked` on Windows, `~/.local/state/orca-ai-relay-tracked` elsewhere; `ORCA_RELAY_TRACK_STORE` overrides |
| `bot` | Orca bot the temporary automation runs as | required before an automation plan can be built |
| `schedule` | cron for that automation | `*/1 * * * *` |
| `deadlineMs` | how long an answer is waited for | 900000 (15 min) |
| `lateGraceMs` | how long a late answer is still collected after the deadline | 300000 (5 min) |
| `settleTicks` | consecutive identical reads that prove the answer stopped changing | 1 |
| `markerPrefix` | marker word, letters and digits only | `RELAY` |
| `runsIn` | where a tick runs: `new`, `chat` or `chat:<id>` | `new` |
| `resultsTo` | where a tick's own result goes: `none`, `chat` or `thread` | `none` |
| `instruction` | the appended line; must contain `{marker}` | see above |
| `tickCommand` | override for the tick the automation runs; may use `{id}`, `{config}`, `{script}` | the repository's own tick |
| `stallMinutes` | how long a live request may go without a scheduled run before it is reported as stalled | twice the schedule's minute step, never less than 3 |
| `stallTicks` | consecutive runs that move nothing before a request is reported as not progressing | 5 |

Each destination needs its own `observe` block, and that block names exactly one
page read: either `readExpression`, which runs in the page, or `adapter`, which
names a shipped one (the two are mutually exclusive, and see
[the adapter section](#the-opt-in-gemini-dom-adapter-and-the-read-only-preflight)).

What that read must return (or JSON-encode) is an object with:

- `turns` — the user messages, oldest first;
- `answers` — the assistant messages, oldest first;
- `answerTurns` — optional, which user turn each answer belongs to (0-based,
  same length as `answers`). This is what lets several assistant bubbles be
  joined back into the one reply the chat gave; see
  [One reply, several bubbles](#one-reply-several-bubbles);
- `complete` — optional, a trustworthy "this answer is finished" signal;
- `streaming` — optional, true while the page is still writing;
- `send` — optional, `{ "status": "ok" | "quota_exceeded" | "disabled" | "ambiguous", "detail": "..." }`.

Two page shapes need one extra key each in the destination itself, because they
cannot be described by role and name at all:

| key | meaning |
| --- | --- |
| `composer.selector` | the message box as a whole CSS/`xpath=` selector, for a page whose composer has no accessible role or name (a bare `contenteditable` div). It wins over `roleRegex`/`nameRegex`, and the snapshot is skipped for that destination. |
| `send.selector` | the send button as a whole CSS/`xpath=` selector, for a page that sends only through a button. It is clicked instead of pressing `send.key`. |

And one destination can opt into reading the page's own limit card:

| key | meaning |
| --- | --- |
| `observe.quota` | `{ classifier, answerSelector, bannerSelector?, action? }`: a shipped, turn-scoped limit-card classifier. Without it nothing about a limit is ever read; see [A page that answers with a limit card](#a-page-that-answers-with-a-limit-card-instead-of-an-answer). |

### Reading text a page has scrolled away from

A virtualised page renders only what is on screen: an off-screen message keeps
its element but `innerText` comes back empty, while `textContent` still holds the
words. One measured page did exactly that, and a read expression that used
`innerText` alone reported "the marker turn is gone" and closed a perfectly live
request as `manual_intervention`.

Falling back to `textContent` fixes that and creates a subtler bug: `textContent`
has no notion of layout, so it glues neighbouring block elements together with no
separator at all. On the same page, 70 numbered items came back inside a single
638-character line. Counting lines then says "131 lines for a 200-item answer",
which reads like a shortfall when nothing is missing — only the line breaks are.
Replacing them from the raw source text would be the opposite mistake: source
whitespace is not layout, and a page that renders one paragraph would be given
hundreds of line breaks it never showed.

So the rule is: **a block-level box or a `<br>` is a line boundary; ordinary
whitespace is not.** The page reports each message either as `text` (what it
rendered) or as `blocks` (the lines its own boundaries still imply), and the
trial joins those blocks with exactly one newline each:

```js
// inside observe.readExpression - see templates/page-text.js for the shipped
// version, which also keeps pre-formatted text and skips hidden nodes
answers: [...document.querySelectorAll(ANSWER)].map(el => {
  const rendered = (el.innerText || '').trim();
  return rendered ? { text: rendered } : { blocks: blocksOf(el) };
})
```

`Join-TrackingBlocks` is the tested half of that contract: one newline per
reported line, blank blocks dropped, each line trimmed only at its edges, so no
line and no space is invented. `templates/page-text.js` is the page-side half
(block display values, `<br>`, `white-space: pre*`, hidden and script nodes) and
`tests/page-text.test.js` exercises it against a stand-in DOM.

Measured on the same page, read-only, before and after: the identical reply came
back as 131 non-empty lines with 70 items welded into one line, and after the
change as 201 lines holding 200 distinct ordered items plus the page's own marker
line, with no blank line introduced.

That rule also has an honest consequence worth stating: a page that renders its
whole answer as **one** paragraph (normal white-space, no block boundaries, no
`<br>`) has no line to give. Its truthful read is one line, so the marker cannot
be "the last line" there and the trial will not complete on it. Inventing the
line breaks the page never rendered would hide that; the trial records it as an
unobserved completion instead.

### The ending format decides, not the page

One measured page made this concrete, and it changes what a trial on such a page
should ask for. That page renders structure perfectly well when the answer has
any — an existing answer on it came back as three paragraphs and a two-item list
(eight rendered lines) — but a long plain-text answer came back as a single
paragraph of one rendered line, because a line break without a blank line is a
soft break and the renderer collapses it. So the same page is readable or not
depending entirely on whether the final token is given a block of its own.

Two consequences are recorded rather than smoothed over:

- a marker welded into the text of the only paragraph is **not** completion, and
  the suite now pins that pair down (welded in: refused; one rendered block later:
  delivered);
- a "terminal suffix" mode — a unique token at the very end of the text, without
  needing its own line — was **not** added. It would only be trustworthy with a
  native idle/completion signal to corroborate it, and the page that motivated it
  exposes none (measured: no `aria-busy`, no `data-state`/`data-status`/
  `data-running`/`data-streaming`/`data-loading` anywhere in its conversation).
  Without that signal, a suffix could only be trusted once the text stopped
  changing, which is the very guess the marker rule exists to avoid.

So the readable ending on such a page is an **answer-shape** requirement, not a
config trick: ask for Markdown, and ask for the marker as its own final paragraph
after a blank line, with nothing before or after it in that paragraph. A fenced
code block would do as well in principle but is *unverified* on a page with no
`<pre>`/`<code>` anywhere in it, so the paragraph is the shape to try first. If the
renderer still welds the marker into the last paragraph, the honest conclusion is
that this page cannot be completed by a line-defined marker, not that the rule
should be relaxed.

`conversationRegex` picks the conversation key out of the tab URL (whole match
if it has no capture group, group 1 otherwise, or the group `conversationGroup`
names). Only a hash of destination plus key is stored — never the URL.

### Visible quota signals: shipped only when reliable

`send.status` is opt-in per page, and it was deliberately **not** wired for
ChatGPT. What was measured on the live relay conversation, read-only and with
boolean answers only:

| candidate signal | result |
| --- | --- |
| any DOM attribute anywhere matching `limit`, `quota`, `rate limit`, `throttle`, `upsell`, `cap` | 0 matches |
| error surfaces (`[data-testid*="error"]`, `[role="alert"]`) | 0 |
| English limit wording in the page text | not present |
| Chinese limit wording, matched token by token | only `次数` matched, and it sits **outside** the conversation, in ordinary interface chrome |
| composer `contenteditable` | `"true"` (so "the composer went read-only" is not a usable signal either, at least not today) |

That last row is why no quota detector is shipped. A text match for `次数` fires
on the page as it is right now, with no limit in effect — and a false positive
would be classified as `send_rejected`, which is terminal: a perfectly live
question would be closed and never tracked. A structural signal would be safe to
use, but this build exposes none.

So a blocked or refused send on ChatGPT is left as an **unconfirmed** case. It
surfaces as the safe failure instead: the composer keeps the text (unconfirmed
send) or the marker turn never appears (`uncertain_dispatch`), or the deadline
passes (`timed_out`). None of those resend, none fall back, and each is reported
in `-Mode status`. Wiring a real signal is a one-line change to
`observe.readExpression` once a limit state can actually be observed on the page.

That still holds for a wording match. It no longer holds for a **structural,
turn-scoped** card: a page measured later answers a refused turn with an explicit
limit card of its own, and `observe.quota` now ships a classifier for exactly that
shape, with the module itself confirming the card belongs to our own turn. See
[A page that answers with a limit card](#a-page-that-answers-with-a-limit-card-instead-of-an-answer).

## Commands

```powershell
# resolve only: destination, tab, conversation fingerprint, marker, plan
./scripts/Relay-Tracked.ps1 -ConfigPath ./relay.tracked.json -Mode start -Destination Dot -BodyFile ./message.txt

# send once, confirm the marker turn, then create the one temporary automation
./scripts/Relay-Tracked.ps1 -ConfigPath ./relay.tracked.json -Mode start -Destination Dot `
    -BodyFile ./message.txt -Source orchestration -MessageId <message-id> -Execute -CreateAutomation

# what the automation runs, every minute
./scripts/Relay-Tracked.ps1 -ConfigPath ./relay.tracked.json -Mode tick -RequestId <request> -Execute -Json

# the automation's precheck: exit 0 while the request still needs ticks
./scripts/Relay-Tracked.ps1 -ConfigPath ./relay.tracked.json -Mode precheck -RequestId <request>

./scripts/Relay-Tracked.ps1 -ConfigPath ./relay.tracked.json -Mode status
./scripts/Relay-Tracked.ps1 -ConfigPath ./relay.tracked.json -Mode plan -RequestId <request>
./scripts/Relay-Tracked.ps1 -ConfigPath ./relay.tracked.json -Mode abandon -RequestId <request> -Execute
./scripts/Relay-Tracked.ps1 -ConfigPath ./relay.tracked.json -Mode rebind -RequestId <request> -Execute

# read-only preflight of one destination's page read: types nothing, sends
# nothing, creates nothing, and never touches the local store
./scripts/Relay-Tracked.ps1 -ConfigPath ./relay.tracked.json -Mode preflight -Destination Dot
```

`-Source orchestration` hands the answer back with
`orca orchestration reply --id <original message> --body-file <answer>`, which
returns a receipt — the only handback path a script can confirm. `bot-thread`
uses `orca bot reply --text-file`. Any other origin has no reply call this trial
can make and confirm: with the default silent tick the answer is written to the
local answer file and reported by `-Mode status`. Setting `tracking.resultsTo`
to `chat` instead routes it through the automation run's own final message — and
then the chat gets a message on every tick, which is why it is not the default.
Either way the record says `verifiable: false`.

## Failure modes, and what each one does

| situation | behaviour |
| --- | --- |
| the composer still holds text after a short poll of reads | `RLY200`: send unconfirmed, no resend, state stays `sending` |
| the marker turn never appears after submit | `RLY431`: `uncertain_dispatch`, no resend, no automation |
| the page reports quota, disabled or ambiguous send | `RLY429`: `send_rejected`, no resend, no fallback destination |
| the same conversation already has a live request | `RLY421`: refused, the outstanding request is named |
| the tab was reopened (new page id, same conversation) | re-bound automatically by fingerprint |
| the tab now shows another conversation | `RLY424`: refused; `-Mode rebind` is the operator's decision |
| the marker turn was edited or deleted | `manual_intervention`, nothing delivered |
| a newer user turn appeared after ours | `superseded`, nothing delivered |
| the answer stops changing but the page gives no signal | completes after `settleTicks`+1 identical reads, recorded with `pageSignal: false` |
| the page reports `streaming: true`, or the marker is not the last line | keeps waiting |
| two different answers carry the marker | never concatenated, never delivered; reported as ambiguous |
| the deadline and late grace both pass | `timed_out`, terminal, no resend, automation removed |
| an answer arrives after the deadline while the record is still open | delivered by whatever tick sees it, however late: a complete answer always wins |
| an answer arrives after the record was closed as `timed_out` | one manual recovery read with `-Late`, counted and logged in the record |
| the process dies mid-send | next tick proves the turn or closes as `uncertain_dispatch` |
| scheduled runs stop arriving | `-Mode status` reports `ticks_stopped` with the minutes since the last run; nothing is resent and nothing is closed |
| runs keep arriving and the page never changes | `-Mode status` reports `no_progress` with the streak; the deadline still decides, exactly as before |
| a destination names an adapter this repository does not ship, or names both an adapter and a `readExpression` | `RLY403`: refused, never merged and never guessed |
| the preflight finds neither user turns nor assistant messages | `RLY444`: the page does not match that destination's read; nothing was typed |
| a destination's `observe.quota` names an unknown classifier, gives no `answerSelector`, or asks for an unknown action | `RLY403`: refused at load time, before any request exists |
| the limit classifier returns text that is not the expected object | `RLY445`: refused; the tick reports it and writes nothing |
| the page answers our turn with a confirmed limit card, `action: send_rejected` | `quota_blocked`: a status notice is handed back to the same origin, then the automation is removed; no resend, no fallback, no later recovery read |
| a limit card is seen but cannot be tied to our own turn | recorded as `unconfirmed`; nothing is closed and the request keeps waiting |
| the page shows an older card from another turn | never read at all: the classifier reads only the newest answer |
| the store cannot be read | `RLY425`: refused; `state.json.bak` beside it is the last good copy |
| the temporary automation cannot be removed | recorded, retried on the next tick, and the precheck makes it inert |
| the page virtualises and an off-screen turn reads back empty | read `textContent` as the fallback, as above; with `innerText` alone a live request is closed as `manual_intervention` |
| several requests are in flight and a tick cannot take the store lock | `RLY427`, that run writes nothing and the next tick retries |
| the whole conversation renders one answer as several bubbles | joined in page order when `observe.answerTurns` is provided; otherwise the last marker bubble is the answer |
| the origin message was not addressed to the relay bot | the reply is refused by Orca (`bot_reply_not_yours`), recorded as an unconfirmed handback; the request needs an origin sent **to the bot** |

## The deadline race, and the one manual recovery

The two rows above about a late answer are not the same rule, and the difference
is what makes a scheduled tick safe to run every minute.

While a record is open, the clock never throws an answer away: the tick reads the
page first, and if the answer is complete it is delivered even if the deadline
and the grace window are long gone. The clock only closes a record when a tick
observes "past the grace window and no complete answer" — and **that same tick
removes the automation**, because a request that produced nothing must not keep a
one-minute rule alive forever.

So the recoverable window ends at the first tick after the grace window that
finds no answer. From that moment the record is `timed_out`, terminal, and its
automation is gone; an answer that turns up afterwards is not lost, but picking
it up is now a deliberate act:

```powershell
./scripts/Relay-Tracked.ps1 -ConfigPath ./relay.tracked.json -Mode tick -RequestId <request> -Execute -Late
```

That is exactly what the live trial did when its first scheduled runs were being
skipped: the corrected rule carried `-Late` for that one request, and the read
that followed handed the answer back.

`-Late` is **not** in the generated tick command, and must not be: a generated
`-Late` would make every closed request collectible again forever, which is not a
deadline at all. The manual read is recorded so the two are never confused —
`collect.lateReads` counts it, the event log gets `late_recovery_read`, the
state detail says `(late recovery read, after the deadline)`, and `-Mode status`
prints `lateReads=<n>`. A handback produced that way also says so in its own
result note, so nobody can read it later as a scheduled delivery.

## When the scheduled runs stop moving: heartbeat and stall verdict

A tick that finds nothing new is by design quiet: it delivers nothing, removes
nothing and posts nothing. The problem that quiet creates is that two very
different situations then look identical from outside — a scheduler that is
working perfectly on a slow answer, and a scheduler that is not running at all.
Measured once in real use: a first live request sat `sent` for a while with no
movement, and the reason was not the page but a precheck that exited non-zero, so
every scheduled run was being skipped and nothing anywhere said so.

So every exit path of a tick now writes a heartbeat before that run returns,
whatever it found, and the report separates the two silences:

| stored fact | what it means |
| --- | --- |
| `ticks.count` | how many scheduled runs have read this record |
| `ticks.lastAt` | when the last one did |
| `ticks.lastMovedAt` | when the record last changed at all |
| `ticks.silentStreak` | consecutive runs that read the same page and moved nothing |
| `ticks.longestSilence` | the longest such streak this request has had |
| `ticks.lastReason` | the read reason the last run recorded |

`-Mode status` turns those into a verdict with a reason, never into a guess:

| reason | what it means, and what to check |
| --- | --- |
| `no_tick_since_created` | no scheduled run has ever read this request: the automation never started, or never ran |
| `ticks_stopped` | runs were arriving and stopped: the automation was skipped, disabled, edited or removed, or the machine slept through its schedule |
| `no_progress` | runs keep arriving and the page keeps saying the same thing: the tab may be closed, the page may show another conversation, or the answer is simply still coming |
| `quota_reported` | runs keep arriving and the page already answered the turn with an explicit limit card: it is not slow, it refused. Only a destination left on the default `report` action can show this, because a closed request is never called stalled |

The thresholds are two optional keys: `stallMinutes` (default: twice the
schedule's own minute step, never less than three minutes) and `stallTicks`
(default `5`). Nothing here changes the state machine. A stall is an
observation: it never delivers, never closes a request, never removes an
automation and never moves the deadline, because a request that has stopped
moving is exactly the case where guessing would be worst. It is also reported
**once per episode** — the event log gets one `tick_stalled` event and the tick's
own note carries the sentence until movement resumes — so a long silence does not
bury the log or repeat a line every minute.

A run that *throws* writes nothing, which is deliberate: its own failure is
reported by the run that threw, and a schedule whose runs keep throwing then
reads as `ticks_stopped` once the idle window passes. That is the honest reading
— such runs are not landing — and it is the reading this report exists for.

`-Mode status` prints the same facts in one line per request, next to the send
verdict and the handback:

```text
req-…  sent  Dot  origin=orchestration  delivered=False  automation=…  reason=no_marker_answer  lateReads=0
    ticks=9 lastTick=1m ago silent=8 stalled=no  send=accepted/ok attempts=1
```

## What the one send attempt said, and how much was handed back

Two more things were true but unreadable: *why* a send failed, and *how big* the
reply was. Both are now recorded and printed, without any page text becoming part
of the repository's own vocabulary.

| field | meaning |
| --- | --- |
| `send.outcome` | the single attempt's verdict: `accepted`, the page's own word (`quota_exceeded`, `disabled`, `ambiguous`), `unconfirmed_composer`, `turn_not_found`, `turn_ambiguous` |
| `send.attempts` | always `1` on a failure path: the proof that nothing was retried |
| `send.hint` | whatever the page's `send.detail` said, truncated to 160 characters, in `-Mode status` only |
| `replies.answerChars` | how many characters were handed back |
| `replies.segmentCount` | how many assistant bubbles that reply was joined from |
| `origin.messageId` | the message the answer was handed back to |

The point of `send.attempts` beside `send.outcome` is that "confirmed quota, no
blind retry" becomes something a reader can check rather than believe: one
attempt, one verdict, and an answer file that was kept when the handback itself
failed (`deliveryUncertain`, with its path printed, never re-sent automatically).

An empty composer is that verdict's evidence, and on one measured page the box
was cleared a beat after the key press landed. One read called it a refusal and
closed a request whose question was already on the page. So the check is now a
short poll of reads (`ComposerVerifyPolls`, four by default, 400 ms apart): the
first empty read wins, and a page that really kept its text still ends as
`unconfirmed_composer`. The poll only reads — it never fills or presses again, so
`send.attempts` stays `1`.

## A page that answers with a limit card instead of an answer

This one was found the hard way, live. A confirmed unique send, then instead of
an answer the newest assistant turn held an explicit limit card — a `div` with
`role="button"`, no `data-testid` and no class hint, whose own text began with
`Error`, named a narrow third-party usage limit, and stated when it resets. The
temporary automation then ran its ticks as designed: each exited 0, each read
the page, each saw "no marker answer", and the request sat there until a human
abandoned it and removed the automation by hand. Nothing was wrong with the
schedule; the trial simply had no way to notice that the page had already
answered, in the only way it was going to.

The same page still shows older cards from earlier turns, and an ordinary answer
may mention a limit in passing. That is why the earlier decision to ship **no**
wording-based quota detector stands, and why this is not a reversal of it: what
is shipped now is narrow, structural and **turn-scoped**, and three conditions
have to hold at once.

1. **The card must be structurally one.** Inside one answer container, an element
   with `role="button"` (or `alert`/`alertdialog`) whose own text starts with the
   page's error label, is card-sized, and carries the limit wording *and* the
   exhaustion word. Ordinary prose is never a candidate: it has no such element.
2. **Only the newest answer is read.** The classifier names one selector — the
   operator's own, because only the operator can say how that page exposes one
   assistant answer — and reads exactly the last element it matches. An older
   card is never seen, because it is never read. `tests/agy-quota.test.js` pins
   that down with a page holding both: an old card and a clean newest answer
   report no card at all.
3. **The module then decides whose turn it is.** The classifier says which answer
   the card sits in; the tick compares that answer with the `answerTurns` pairing
   the multi-bubble join already relies on, and accepts the card only when that
   answer belongs to this request's anchored user turn. Anything else is recorded
   as `unconfirmed` (or `another_turn`) and can never close a request.

Configuration is opt-in per destination, and it is refused rather than guessed:

```json
{
  "AGY": {
    "urlPrefix": "https://agy.example/chat/",
    "composer": { "selector": "div.prompt-box textarea" },
    "reply":    { "expression": "..." },
    "observe": {
      "readExpression": "...",
      "quota": {
        "classifier": "agy-quota-card",
        "answerSelector": "div.answer",
        "bannerSelector": "div.limit-banner",
        "action": "send_rejected"
      }
    }
  }
}
```

| key | meaning |
| --- | --- |
| `classifier` | a shipped classifier; this repository ships `agy-quota-card`, and any other name is refused (`RLY403`) |
| `answerSelector` | **required**: the CSS selector of one assistant answer bubble on that page. The classifier reads only the newest match; without a selector it refuses to run rather than scan the conversation |
| `bannerSelector` | optional: a page-level banner, consulted **only** after a card matched inside our own answer, and only to fill in a model or a reset the card left out — its absolute reset is preferred over the card's frozen countdown, and its accessible names are where a live page puts its actual model |
| `modelSelector` | optional: the page's own model control, for a page that keeps it outside the answer *and* outside the banner. Without it, a single page-wide control whose accessible name names the current model is used; more than one, or none, means the model is reported as unknown |
| `action` | `report` (default) or `send_rejected` |

`report` records what the page said, replaces the waiting reason with
`quota_card_in_answer`, and lets the request run to its deadline exactly as
before. `send_rejected` closes the request as `quota_blocked`, and only when the
card was confirmed to be in our own turn.

Both capture what the page chose to state, and never its text: `quota.kind`,
`quota.model`, `quota.resetIn`, `quota.scope`, `quota.at`, `quota.seenTicks`. The
model and the reset window are length-capped and dropped entirely if they look
like an address or a link, so a captured field can never smuggle page content
into the store.

### A frozen countdown is not a clock, and a finished card is not a forecast

Two things a live read-only preflight of this path taught, both of which are now
rules rather than hopes.

**The relative window is stale by construction.** `Resets in 3 hours` is text the
page wrote at the moment it refused the turn. Nothing rewrites it, so on a page
that has been open for a while it can be hours out of date. So the classifier
reports it as `resetIn` with `resetBasis = relative`, and everything downstream
says *what the page said then* rather than *what is left now*: `-Mode status`
prints `card said 'resets in 3 hours' at the error time (not time left now)`, and
the status notice says the same in its own words. When the page also states a
real clock time next to a reset label, that wins: `resetAt` with
`resetBasis = absolute`, and it is the only form presented as a time. An
unrelated timestamp on the page — an error time, say — is never taken for a
reset; the label has to be there.

A live page worded its absolute stamp as *"It will refresh on 2026/12/11
22:30:00"*, so the labels that count include refresh/刷新 as well as reset, and a
seconds field is kept when the page states one.

**The model comes from the accessible name when the page has one.** A live page
carried its actual model in a button's accessible name
(`Select model, current: …`) rather than in the card's text, so the classifier
prefers an `aria-label` naming a model and only then a labelled `Model:` field.
If neither is there, the model is reported as unknown — never guessed — and
nothing here ever changes which model the page is using.

That control may sit outside both the answer and the banner, so `observe.quota`
accepts a `modelSelector` for it; without one, the classifier will use a single
page-wide control whose accessible name names the current model, and report
unknown when there is not exactly one, because a duplicated or historical control
could name a model that is no longer in effect.

**A preflight is an observation, not a forecast.** The preflight's warning used
to read "a request started now would be closed as quota_blocked", which a card
sitting in a *finished* turn cannot support: that card says the page refused that
turn, not that it will refuse the next one. It now says `observed now:` and names
the page's own reading, and the predictive half is gone. The same restraint is
why a tick acts on a card only after tying it to its own anchored turn.

### The status notice: an answer that says there is no answer

A request closed as `quota_blocked` will never produce an answer, so leaving the
requester in silence is the wrong outcome even though it is the safe one. Before
the automation is removed — a removal that also deletes the run history — the
tick hands a **status notice** back to the same origin, by the same reply call an
answer would use:

```text
Relay status for request <id> on <destination>: no answer was produced.
The page answered this request's question with an explicit limit instead of an answer (third_party_usage_limit).
The page named the model in effect: <model>.
It said the limit resets in <window>.
Nothing was resent, no other destination was tried, and no automated retry is scheduled.
The request is closed. Ask again once the limit has cleared, as a new request.
```

It is deliberately not an answer, and the record says so in three places: the
notice lives in `replies/<id>.status.txt` and never in the answer file,
`delivery.payload` is `status`, and `-Mode status` prints `notified=` instead of
`delivered=`.

### Route once, and clean up only when that is settled

The notice is attempted **once per request** and is never re-sent — a second copy
arriving in someone's chat is worse than a notice that has to be read from the
store. That creates an ordering rule for the cleanup:

- a **confirmed** notice (or an origin with no machine-confirmable reply call at
  all, where the local file *is* the delivery) is followed by the automation's
  removal in the same tick;
- an **unconfirmed** notice is recorded as `delivery.uncertain`, and the cleanup is
  **held**: `delivery.holdReason = awaiting_status_confirmation` and
  `delivery.holdUntil` the documented deadline, which `-Mode status` prints. The
  automation stays, its precheck keeps the ticks alive, and each tick does nothing
  but hold. When the deadline passes, the tick records one
  `status_handback_expired` event and removes the automation: that deadline is the
  **explicit safe timeout**, and it is the only thing other than a confirmed
  handback that may end the loop.

So a quota close can never be silently swept away on the strength of a failed
call, and it can never repeat itself while waiting to be swept.

There is no `-Late` recovery read for `quota_blocked`, and that is on purpose:
the constraint is on the turn the page refused, not on the clock, so there is no
later read that could find an answer for it.

## The opt-in Gemini DOM adapter, and the read-only preflight

One destination can name a shipped page read instead of pasting its own:

```json
{
  "Gemini": {
    "urlPrefix": "https://gemini.example/app/",
    "composer": { "nameRegex": "Enter a prompt here" },
    "send":     { "key": "Enter" },
    "reply":    { "expression": "..." },
    "observe":  { "adapter": "gemini-dom" }
  }
}
```

`observe.adapter` and `observe.readExpression` are the same setting and are
refused together (`RLY403`); an adapter name this repository does not ship is
refused rather than guessed (`RLY403`). The adapter supplies only the read
expression and, if the config does not name one, the conversation key regex. It
never supplies a tab, a composer, a route, a cookie or a credential, and it does
not change how completion is decided: `observe.completion` stays the marker
unless the destination itself says otherwise.

`templates/gemini-dom.read.js` is that expression. It is one self-contained
JavaScript expression that returns the same generic page model any hand-written
expression returns, plus a `diagnostics` object only the preflight prints. Three
things about it are deliberate:

- **tiered selectors.** Tier 1 is a semantic custom element or a `data-test-id`,
  tier 2 a bilingual aria label or a plain class, tier 3 a structural fallback.
  The first tier that matches wins, and a tier-2/3 win is reported as
  `degraded`, so upstream DOM drift shows up in the preflight output instead of
  in a silent behaviour change.
- **the reasoning block is never the answer.** Gemini renders its thinking next
  to the answer and can reuse the answer's own class inside it, so the reasoning
  containers are subtracted by containment, not by wording. A turn with a
  reasoning block and no separable answer is reported as an answer that could not
  be read — never as the reasoning.
- **structural signals only.** `streaming` is the page's stop control being
  present and visible; `complete` needs that control to be gone *and* the last
  assistant turn to carry its action bar. A disabled send control under text, or
  a visible error surface, is reported as a diagnostic string in `send.detail`
  and never as `quota_exceeded`: the terminal verdicts are reserved for signals a
  page can only produce one way.

### Two things a live send taught about the completion pair

Both were measured on a real request, read-only, after one confirmed send:

- **The stop control is localized, and a selector cannot see it.** The page showed
  an enabled, displayed button reading `停止回答` with no usable `aria-label`, so a
  selector-only stop slot reported nothing and the page looked idle while it was
  still answering — `streaming=false, complete=true` on a turn that was mid-flight.
  So a stop control is now anything visible and enabled that either matches a
  tier selector *or* carries a stop word in either language
  (`停止`, `停止回答`, `停止生成`, `中止生成`, `取消生成`, `Stop`, …), checked on the
  element's own accessible name and then its own text, with a length ceiling so a
  whole answer can never match. A disabled or hidden one is not a generating
  state.
- **A finished answer is not a finished turn.** The same read had one completed
  old answer with its action bar and a newer question with no answer yet, and it
  claimed `complete=true` — from the wrong turn. The adapter now reports
  `pendingTurn` whenever the page's own pairing says the newest user turn has no
  answer of its own, and then claims no completion at all, while `streaming` keeps
  reporting what the stop control says. The module refuses completion on
  `pendingTurn = true` as well (`page_reports_pending_turn`), so the rule holds
  even if a later page read disagrees about its own signal.

`-Mode preflight` prints both: `page now says: complete=… streaming=…
pendingTurn=… stopControls=…`, and a pending turn on an answered page is now a
reading an operator can act on instead of a confident, wrong "complete".

The measured control is exactly `button[aria-label="停止回答"]`, with no
`data-testid`, so it is now a tier-1 selector as well as a stop word: the selector
answers the common case quickly, and the word list is what keeps a *differently*
localized build from looking idle.

### A list marker is content

One handback came back with all three item texts intact and none of the visible
list markers, the way an earlier summary card had. The page's own DOM explained
it: one `<ol>` with three `<li>`, `list-style-type: none`, an empty `::marker`,
and every `<li>` carrying `content: counter(list-item) "."` in `::before` — the
numbers exist on screen and nowhere in the text.

So an answer that contains a list is reported as lines with the marker already
written, and only when the page's own semantics support it:

- an ordered list renders `1.`, `2.`, `3.` from `<ol start>` and `<li value>`, and
  a `list-style-type` of `none` counts as numbered, because a counter in
  `::before` is exactly a rendered number;
- an unordered list is never numbered (a bullet carries no text to copy, and
  inventing one would be worse than leaving it), and neither is an ordered list
  whose style is `lower-alpha`, roman or any other scheme whose marker cannot be
  reproduced faithfully;
- an item that already begins with its own index is never given a second one.

Nothing else changes: the module still joins reported blocks one newline each, so
no line break and no marker is invented, and a plain paragraph answer is reported
exactly as before.

### A reply is paired by the turn the page still renders

One page virtualises hard enough to drop the **user** message while keeping its
answer, so the rendered list was

```
[ assistant answer ] [ user question ] [ assistant answer ]
```

where the first answer belonged to a request of an earlier round. A read that
walks the list and assigns "the turn counter so far, or zero if there is none
yet" gave that answer turn `0` — this request's own turn — and a single handback
joined a previous reply into a later one. Measured on that live page, read-only:

| read | turns | answers | answerTurns | answer the module would join | distinct items |
| --- | --- | --- | --- | --- | --- |
| counted walk, guessing `0` | 1 | 2 | `0,0` | 2 bubbles, 1998 chars, 172 lines, 2 marker lines | 100 (`1..100`) for a 70-item request |
| `observe.adapter: "deepseek-dom"` | 1 | 1 | `0` | 1 bubble, 918 chars, 71 lines, 1 marker line | 70 (`1..70`) |

`templates/deepseek-dom.read.js` therefore reports an assistant message only when
the user turn that owns it is verifiably rendered before it, and drops it
otherwise, in two shapes: an answer before **any** user message (its user node is
gone), and a second assistant message with no user message between (this page
renders one answer per turn, so the later one lost its node). A dropped answer can
never be joined, and a dropped bubble that carried the completion marker makes the
request fail to complete rather than complete with someone else's words. Both
drops are counted in the adapter's `diagnostics`, which the preflight prints, so
the shortening is visible instead of silent. This page exposes no completion
signal, so completion stays on `settleTicks` quiescence exactly as before.

### `-Mode preflight`: read-only, and before any request exists

```powershell
./scripts/Relay-Tracked.ps1 -ConfigPath ./relay.tracked.json -Mode preflight -Destination Gemini
```

The preflight binds the tab, runs that destination's own read expression once and
reports what came back: turn and answer counts, how many answers could be paired
with a user turn, whether the page exposes a completion signal, the current
`complete`/`streaming`/`send` reading, the selector slots that matched, and a
warning line for every degraded tier. When a limit card is configured it runs that
read too, and says whether the newest answer currently holds one. It prints a
hashed conversation fingerprint and counts — never a page id, a URL or any
message text.

It also states a **verdict**, which is the difference between a page that is
broken and a page that is refusing turns today:

| verdict | meaning |
| --- | --- |
| `ready` | the read matches and the page is not refusing anything |
| `page_limit` | the read matches and the newest answer holds an explicit limit card |
| `page_refusal` | the read matches and the page shows a structural refusal hint (`send.detail`) |

A browser or transport failure is never a verdict: it throws (`RLY05x`) and the
preflight stops there.

It types nothing, sends nothing, clicks nothing, creates nothing, removes nothing
and does not touch the local store — nothing is written until a request exists.
That is what makes it safe to run on a signed-in page whose conversation must not
gain a question: the preflight reads the conversation that is already there. A
page that matches nothing is a loud stop (`RLY444`), not an empty report.

What it cannot prove, and does not claim: that a send is accepted, that the
question turn appears, or that an answer completes. Those need one live request,
which stays the operator's decision. The short version of that recipe:

1. `-Mode preflight -Destination Gemini` — confirm counts, no degraded warnings,
   and `pageSignal=True`.
2. `-Mode start` without `-Execute` — names the tab, the fingerprint, the marker
   and the prompt file; types nothing.
3. One short but **substantive** benign question with
   `-Execute -CreateAutomation`, then watch `-Mode status` show `ticks`,
   `send=accepted` and, eventually, `delivered`. Ask for a small ordinary task
   (a handful of fictional shelf labels, say) rather than passing a bare test
   token: a bare token can draw a generic refusal instead of generation, which
   proves the submission but teaches nothing about completion.
4. If it goes quiet, `-Mode status` now says whether the runs stopped or the page
   did, which is the whole point of the heartbeat above.

## Eight signed-in pages, run live

One pass covered every destination the relay workspace keeps open: `Dot`, `gpt`,
`Muse网页`, `Hark`, `AGY`, `Claude`, `豆包` and `DeepSeek`. Each got its own
adapter (composer, submit path, read expression), its own request record, its own
one-minute automation and its own originating message. Every prompt was benign,
short, and identical in shape: a numbered list (100 or 200 items) with a
`CHECK-FIRST` first item, a `CHECK-MIDDLE` middle item and a `CHECK-FINAL` last
item, so order, tail and completeness can be checked without reading anything
private. Nothing about the conversations themselves is recorded here: no URLs, no
page or message ids, no text, and no exact local timing — durations appear in
coarse bands only.

| destination | sent | marker turn | completion | assistant bubbles (counted) | items received / requested | checks | receipt | automation gone |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `Dot` | once | confirmed | quiescence | 3, joined (638+753+714) | 200 / 200, in order | first, middle, final | yes | yes |
| `gpt` | once | confirmed | page signal | 1 | 100 / 100, in order | first, middle, final | yes | yes |
| `gpt` (heavier retry) | once | confirmed | page signal | 1 | 200 / 200, in order | first, middle, final | yes | yes |
| `gpt` (independent trial, same bound conversation) | once | confirmed | page signal | 1 | 180 / 180, in order | its own start, middle, end | yes | yes |
| `Muse网页` | once | confirmed | page signal | 3, joined (402+412+256) | 100 / 100, in order | first, middle, final | yes | yes |
| `AGY` | once | confirmed | quiescence | 1 | 100 / 100, in order | first, middle, final | yes | yes |
| `Claude` | once | confirmed | page signal | 1 | 100 / 100, in order | first, middle, final | yes | yes |
| `豆包` | once | confirmed | quiescence | 1 | 100 / 100, in order | first, middle, final | yes | yes |
| `DeepSeek` | once | confirmed | quiescence | 1 | 100 / 100 distinct, in order | first, middle, final | yes | yes |
| `Hark` | once (+1 bounded retry) | confirmed | none — the page refuses the marker | 1 per attempt | no items, no marker | — | no | yes (abandoned) |

That bubble column is a physical count of rendered assistant messages per turn,
not paragraphs. Multi-bubble was only physically observed on `Dot` and
`Muse网页`; every other page emitted one bubble for the reply, so multi-bubble is
recorded as **unobserved** there. `Hark` is an explicit **non-pass**: its own
assistant refused twice to emit the completion line, nothing could be attributed,
the test was not retried again with the marker forced, and no further message of
any kind was sent to that page.

The item column is counted, not inferred from line breaks: `Dot`'s reply arrived
as 131 non-empty lines but 200 distinct ordered indices, because its earliest
bubble came back through `textContent` with the line breaks collapsed and 70
items shared one long line. That was a rendering artefact, not a shortfall, and
the boundary-preserving read described above now rebuilds it as 201 lines (200
items plus the page's own marker line). `DeepSeek` is the mirror case — four of
its items repeat their own index label inside the text, so a naive index-token
count reads 104 while the distinct indices are exactly 1..100.

Seven of eight therefore ran the whole path: resolve, one send, marker turn
confirmed on the page, scheduled collection, one handback with a receipt, exactly
one automation created and removed. What each page needed, briefly:

- `Dot` — bubbles are two different `article` shapes (self vs assistant) and the
  list virtualises: off-screen turns only expose `textContent`, so the read
  expression needs the fallback above or a live request looks like it vanished.
  It also splits one reply across three assistant bubbles; the joined handback
  kept page order, and the marker only ever sat on the last bubble. `Muse网页`
  did the same three-bubble split, and its joined text matches the delivered
  file character for character.
- `gpt` — its own per-turn state attribute is usable as a completion signal: it
  was read as `complete` on the finished turns, so the answer is delivered on the
  read that sees `complete` without waiting for quiescence. The other value (a
  turn still generating) was not observed on this page, so the signal is trusted
  only in the direction that is measured.
- `Muse网页` — role attributes carry user/assistant, the answer body has its own
  element, and the assistant container exposes an `aria-busy` attribute that read
  `false` once the answer was complete; what it reads during generation was not
  observed here either.
- `AGY` — the composer is an unnamed `contenteditable` (hence
  `composer.selector`), the send button is the only submit (hence
  `send.selector`), and the answer element renders with `white-space: normal`,
  so `innerText` collapses every line: the newline-preserving read is required
  or the marker never counts as the last line.
- `Claude` — `data-is-streaming` on the assistant row read `false` on completed
  answers; the streaming half of that signal was not observed in this pass.
- `豆包` — no accessible textbox at all in the interactive snapshot; the editor is
  a bare ProseMirror `contenteditable`, so `composer.selector` again, and user
  vs assistant are told apart by the send-boundary attribute.
- `DeepSeek` — plain class-based DOM, user messages have no markdown body, answers
  do.
- `Hark` — the send and the marker turn worked, but that page's own assistant
  refused twice, in plain words, to emit the completion line, on the grounds that
  its chat is not part of this kind of relay. Without the marker no answer can
  ever be attributed, so the request was closed by hand rather than left to time
  out. Multi-bubble and slow generation are therefore **unobserved** for Hark,
  and so is delivery.

One routing fact this pass settled, and it is the one that would otherwise
silently spoil a handback: a scheduled tick runs as the bot, and Orca refuses a
reply from it to a message that was not addressed to that bot
(`bot_reply_not_yours`). An originating message addressed to the worker session
therefore cannot be answered by the relay — the first request of this pass did
exactly that and ended `delivered` with `uncertain: true` and no receipt. The fix
is on the orchestration side, not in the relay: the request's origin has to be a
message that was sent **to the relay bot**. That is how all eight destinations
were finally run, and it is why every handback above carries a receipt.

Also worth recording, because it is easy to over-claim: a pending poll proves
only that the request still had no complete answer at that moment. It can be
pending because of the quiescence rule, a late-starting scheduled run, or
housekeeping — not necessarily because the page was generating slowly. So slow
generation is claimed exactly once: `gpt`, in the same bound ordinary
conversation, took three successful scheduled checks in consecutive minutes and
was still awaiting its first complete answer on the second of them, delivering in
the fourth minute. That is a real multi-minute pending state, and it is **not** a
claim that the page's streaming indicator was observed active — it was never read
as true, so that half stays unobserved. For the other destinations the extra
polls (`AGY` the most, a couple each on `豆包`, `DeepSeek` and the 2nd `Dot`
request) are recorded as polls, with no page-level streaming signal seen and no
slow-generation claim made. `Hark`'s pending polls are a refusal, not a slow
answer. Two records (`Muse网页` and `Claude`) lost their own store update to the
concurrent-write bug described above; their receipts had already been produced,
so both were reconciled from the originating chat and the reconciliation is
recorded as an event in the store, not passed off as a scheduled write.

## What the references settled, and what was deliberately not taken

Four public projects were read while adding the heartbeat, the send verdict and
the Gemini adapter. No code was copied from any of them; what follows is the
lesson, and where it went.

**`Harzva/web-ai-subagent`** (a zero-dependency local subagent over the same kind
of signed-in web pages; its `docs/ADAPTER-PROTOCOL.md` and
`src/adapters/gemini.mjs` are the scoped implementation reference):

- *Tiered selectors with a degradation warning.* Its adapter protocol requires
  every selector slot to be an ordered list of tier 1 (semantic element or
  `data-test-id`), tier 2 (bilingual aria label or plain class) and tier 3
  (structural) candidates, and emits a warning when a lower tier is used, so
  upstream DOM drift is noticed early. Taken as the shape of
  `templates/gemini-dom.read.js`: the first tier that matches wins, and every
  tier-2/3 win is reported as `degraded` by the preflight.
- *A dedicated stop control as the streaming signal.* Its protocol lists
  `stopBtn` as its own required slot and calls it "critical for streaming
  stability detection", separate from the send button. Taken as `streaming`, and
  as half of `complete`.
- *Reasoning must not leak into the answer.* It documents that a reasoning block
  often reuses the very class the final answer uses, and that the answer
  container has to be targeted or the reasoning excluded. Taken as the
  containment subtraction in the adapter, plus the rule that a turn with a
  reasoning block and no separable answer reads as an unreadable answer rather
  than as the reasoning.
- *A conversation URL regex with one capture group, kept JSON-safe.* Taken as the
  adapter's default `conversationRegex` for the fingerprint — hashed, never
  stored — while the composer and the tab stay the operator's own settings.
- *Adapter hygiene: no local paths, addresses or secrets.* Its
  `validateAdapter()` refuses them outright. Taken as a test in both suites.
- *Honest walls versus transient busy.* It separates login/CAPTCHA walls from
  retryable overload wording. **Only half taken**: the repo already refuses
  wording-based quota matching (the measured page fires `次数` with no limit in
  force, and `send_rejected` is terminal), so the Gemini adapter reports a
  structural hint in `send.detail` and never a terminal verdict.

**`Zen4-bit/Proxima`** (multi-provider MCP over logged-in browser sessions):

- *Conversation identity lives on the provider side and is referenced, never
  re-created.* Its Session routing keeps the conversation with the site and
  identifies a session by reference. Taken as the shape of our identity: a
  destination plus a hashed conversation key, with a rebind that must prove the
  fingerprint matches before anything is collected.
- *Response framing by renderer-level interception.* Proxima captures streaming
  tokens straight from provider websocket and HTTP responses, which is why its
  output is smooth and its selectors are few. **Not taken, on purpose.** This
  relay reads only the rendered DOM through one documented page expression: no
  private protocol, no token stream, no page storage, no cookie. The cost is
  that completion needs a page signal plus the marker; the benefit is that there
  is nothing here that has to be re-engineered when a provider changes an
  internal API, and nothing that behaves like credentialed interception.

**`mvanhorn/agent-tincan`** (durable request/reply queues between agents):

- *A named stuck state with a reason, and a growing silence that is itself the
  signal.* Its `tincan top` sorts stuck agents first and names why (`claim
  lapsed`, `woken, silent 15m`, `oldest queued 2h`), and an agent whose wait loop
  died is visible as a growing last-seen. Taken directly as `ticks_stopped` /
  `no_progress` / `no_tick_since_created`, as the heartbeat fields, and as the
  refusal to let a stall change any state.
- *Tell the asker once, not every tick.* Its stale-claim notice is sent once.
  Taken as one `tick_stalled` event per episode.
- *A durable reply that survives a lost poll, and is never invented.* Its replies
  start unseen, come back on the next poll, and the relay nudges a bounded number
  of times. Taken as the recorded handback: the answer file and its delivery
  state are kept, a failed handback is `uncertain` and printed with its path, and
  it is still never re-sent automatically — a duplicate handback into someone's
  chat is worse than a visible unfinished one.
- *Status says whose request, never what was asked.* Taken as a rule for every
  new field: counts, hashes, reason codes and paths, never question or answer
  text.

*(Optional, read for its failure-state vocabulary: `llm-api-pool`-style gateways
score a channel down rather than queueing behind it, cool down after a run of
failures with a growing backoff, and explicitly ignore a quota reading older than
`QUOTA_STALE_SECONDS` so a stale reading cannot park a channel forever. The
useful part here is the last one: the heartbeat is what tells a stale reading
from a current one, and `send.outcome` is only ever reported beside the attempt
that produced it.)*

## What is verified, and what is not

Verified offline, on this machine, with fakes: everything in the table above,
139 cases in `tests/Run-Tracked-Tests.ps1` (including the multi-bubble join, the
block-to-line reconstruction, the native-summary completion path, the
bare-selector composer, the store lock, the tick heartbeat and its three stall
verdicts, the single-attempt send verdicts, a 40k-character three-bubble handback,
the limit-card path in both of its modes, and the Gemini adapter's config,
preflight and read-only guarantees),
plus the raw suite, the data audit, the page-side boundary rule in
`tests/page-text.test.js`, the adapter's own DOM test in
`tests/gemini-dom.test.js`, and the limit-card classifier's own DOM test in
`tests/agy-quota.test.js`. Verified by reading the installed CLI (`orca 1.4.304`):
`orca automations create|edit|remove|list|show|trigger-options --help`, and
`orca orchestration reply --help` (`--id`, `--body-file`, `--from`).

Verified at runtime, on this machine, with an isolated throwaway automation that
touched no website and no external chat — a real Orca cron `* * * * *`
automation created with `--runs-in new --results-to none`, scheduled for
19:36:00 and dispatched at 19:36:04. Its own run first recorded its evidence,
then removed its own exact id and got `ok:true, removed:true` back; an
independent lookup then found it absent and every other rule unchanged. So:

- a scheduled run of a bot **can** create and remove a real automation on an
  exact id, in that order;
- `--runs-in new` together with `--results-to none` is a working pair, which is
  what the trial now plans by default;
- removal takes the automation and its run history with it, so the local store
  must hold the outcome first. The trial saves before removing, and a test
  asserts the record already says `delivered` at the moment the removal call
  arrives.

A read-only `orca automations list --json` also confirmed the listing envelope
the trial reads (`result.automations[].{id,name}`). Because of that, an
unreadable id in the create reply is no longer a dead end: the trial looks the
automation up by the unique name the request owns, and only stops loudly when
nothing — or more than one automation — carries that name.

The first live run against a real ChatGPT conversation then settled two more
things, one of them by failing:

- a unique user turn carrying the marker, and its answer, were observed on the
  real page, so the marker round trip works outside the fakes;
- the live request record ended complete: `page_signal_and_marker` (so the page's
  own completion signal and the marker agreed), an `orchestration reply` handback
  with a receipt recorded, and an automation removal confirmed absent from the
  listing — the whole path works when a tick runs;
- the first **scheduled** run was skipped, because the generated argv said
  `-Precheck` while the entry point only has `-Mode precheck`. That is a real
  skip caused by a non-zero precheck, so Orca's skip-on-non-zero behaviour is now
  observed rather than merely documented — and the generator, its docs and the
  suite were fixed so that the strings are built in one place and bound back
  against the entry point through a real shell (`pwsh -Command` and `cmd /c`),
  which is what the old self-consistent string assertions could never catch.

The corrected rule then ran the loop by itself, and the scheduled handback
passed: the page held exactly one user turn carrying the request's marker and an
answer, the rule's own scheduled tick handed back **exactly that answer, with the
marker stripped**, to the initial orchestration request in the chat that asked,
produced exactly one receipt, left the durable state `delivered`, and left no
automation behind. So the end-to-end path is live-verified: send once, wait on a
schedule, hand back once, clean up once. (No conversation text, message id or
automation id from that run appears in this repository.)

**Still not verified at runtime:**

1. That `orca automations create --json` returns the new id where
   `Read-TrackingAutomationId` looks for it. The name lookup above is the
   fallback, and it only works if the create really landed, so this is a
   cosmetic unknown rather than a blocker.
2. That a *successful* precheck keeps the run: skip-on-failure is observed, the
   continue-on-zero half has not been seen from Orca itself yet.
3. That `--missed-run-grace-minutes` is needed at all: a one-minute schedule on
   a sleeping machine can miss runs, and this trial does not set the grace
   window yet.
4. Any page-specific expression: `readExpression`, `conversationRegex`, and the
   `complete`/`streaming` signals are per-site and must be measured by hand on
   the real page. Without them the trial still works, but completion falls back
   to quiescence, which is weaker against a streaming pause.
5. Whether the page ever renders the instruction into the assistant answer as a
   quote. If it does, the marker can appear twice; the trial then refuses the
   answer instead of delivering half of it.
6. Whether an explicit `--results-to chat` is wanted at all. It works as a
   setting, but it means the chat gets a message every minute, so the default is
   silence and an answer with a chat origin is kept in the local answer file
   until someone reads it.
7. The Gemini adapter's `streaming`/`complete` pair *during generation*. Two live
   reads have now bracketed it: an idle conversation matched every tier-1 selector
   with nothing degraded, answers paired with their user turns, and
   `complete=True, streaming=False, pageSignal=True`; and a mid-answer
   conversation exposed the two rules above — a localized stop control a selector
   could not see, and a completed old answer standing in for the current turn.
   Both are now handled and covered offline, but the *newly added* stop-word
   detection and the `pendingTurn` rule have themselves not yet been observed on
   that live page by this build. That is a preflight away:
   `stopControls=1` while it generates and `pendingTurn=True` until the new
   answer appears are the two readings to look for. Nothing in the adapter falls
   back to a guess if a tier misses: a page it cannot read reports `RLY444` at
   preflight, or simply never completes.
8. The limit-card classifier against a live page. Its rules come from a measured
   observation of one page (a card in the newest assistant turn, after a
   confirmed send, with no model answer), and it is exercised against a stand-in
   DOM in both directions — card present, and card absent with an older card
   still on the page. What is still owed is one live pass where a real card is
   read by a real tick: `-Mode preflight` will say `page_limit` while a card is
   showing, which is the cheapest way to confirm the selectors before relying on
   the terminal `send_rejected` action.

## A small, safe live trial

Nothing below happens on its own: the send and the automation creation are the
operator's, each is reversible, and the scheduled tick stays silent.

1. **Prepare.** One Orca bot (`orca bot create --offer --name relay …`), one
   already signed-in web chat tab, and `relay.tracked.json` copied from
   `templates/relay.tracked.example.json` with the real `urlPrefix`,
   `conversationRegex`, composer name and `readExpression` filled in. Measure
   `readExpression` by hand first (`orca eval --page <id> --expression '…'`) and
   confirm it returns turns, answers and, if the page has one, a completion
   signal. Use a short `deadlineMs` for the trial, for example `120000`.
2. **Resolve only.** `-Mode start` without `-Execute`. Types nothing. Check the
   destination, the tab, the conversation fingerprint, the marker and the prompt
   file.
3. **Send once, no automation.** `-Mode start -Execute` with
   `-Source orchestration -MessageId <id>` and no `-CreateAutomation`. This
   proves the send, the marker turn confirmation and the store, with no
   scheduler involved. Watch the page: the question must appear exactly once.
4. **Poll by hand.** `-Mode tick -RequestId <request>` (read-only) until it says
   `answered`, then `-Mode tick -Execute` to hand the answer back and confirm the
   receipt on the originating chat.
5. **Add the automation.** `-Mode plan -RequestId <request>` prints the exact
   `orca automations create` line. Create it (or re-run step 3 with
   `-CreateAutomation`), then confirm it with `orca automations list` and
   `orca automations runs --id <automation>`. Nothing appears in any chat: that
   is the point of `--results-to none`.
6. **Watch one full request end to end.** The answer arrives on the originating
   message (`-Mode status` says `delivered`, with the reply receipt recorded),
   `orca automations list` no longer shows the automation, and `-Mode status`
   shows `automationRemoved: true`. This is the step that settles the one
   remaining unknown, the cross-chat reply from a scheduled run. If anything
   else fails, stop there: the request is still safe, nothing is resent.
7. **Abort at any time.** `-Mode abandon -RequestId <request> -Execute`, then a
   tick (or `orca automations remove <id>` by hand) to take the automation away.
8. **Break it on purpose.** Delete the question with the marker by hand, and
   confirm the trial closes as `manual_intervention` without delivering, and
   removes its automation. That is the failure mode most likely to appear in
   real use.
