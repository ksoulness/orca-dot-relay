# Troubleshooting

Every failure carries a code. Match the code, apply the fix, and re-run the
resolve form before using `-Send` again.

Start with the cheapest check after any config edit — it reads the file and
touches no page:

```powershell
pwsh -NoProfile -File .\scripts\Relay-OneShot.ps1 -ConfigPath .\relay.json -ListDestinations
```

## `RLY110`: the destination is not configured

The name in `-Destination` is not one of the names under `targets`. The message
lists what is configured. Three usual causes:

- the name is a shortened or extended form of a real one (`gp`, `gpt2`,
  `Muse网页 chat`): names match whole, so use the exact key;
- the destination was removed from the file: re-add the entry, or use the name
  that replaced it;
- the run is still using an old config path: check `-ConfigPath`.

Nothing falls back to another destination, so this refusal typed nothing and
sent nothing.

## `RLY112`: several destinations and no name

With more than one destination configured, every run must say which one:

```powershell
... -BodyFile .\message.txt -Destination gpt
```

If the request did not say which destination to use, ask — do not pick one, and
do not add a default to the file just to make the call go through.

## `RLY113`: both a `targets` map and a `dot` block

The file is half-way through a migration, and the relay will not guess which
shape is meant. Move the `dot` block into `targets` under the name you want
(with `composer`, `send` and `reply` inside it) and delete the old top-level
blocks, or go back to the single-`dot` shape.

## `RLY115`: an unknown, renamed or removed key

The message names the key and the block it sits in. Either the key was renamed
or the setting is not supported — nothing is silently ignored, by design. Compare
against the field tables in [HOWTO.md](HOWTO.md) and fix the spelling or remove
the key. Note that `composer`, `send` and `reply` belong *inside* a destination
in the `targets` shape, not at the top level.

## `RLY116`: `targets` is empty

The file lists no destinations, so there is nowhere to carry a message. Add at
least one entry, or use the single-`dot` shape.

## `RLY117`: a destination name is not usable

The key is empty, or has surrounding whitespace (`" gpt"`) or control
characters. Fix the key itself; do not paper over it in the caller, because the
name is what a run has to match exactly.

## `RLY102`: the file is not valid JSON

Besides ordinary syntax mistakes, this is also the refusal for two destinations
whose names differ only by letter case (`Dot` and `dot`): they could not be told
apart reliably, so the file is rejected. Rename one.

## `RLY012`: no tab matches the destination's URL prefix

That destination's signed-in chat tab is not open, or its `urlPrefix` does not
match how the page really addresses itself. Other destinations' tabs are never
considered in its place.

```powershell
orca tab list --worktree all --json
```

Compare the tab's `url` with that destination's `urlPrefix` character by
character, including the scheme and any trailing slash. Widen `worktree` to
`all` if the tab lives in a different worktree from the bot.

## `RLY013`: several tabs match

Two conversations are open under the same destination prefix, which is exactly
the case that must never be guessed. Copy the right `browserPageId` into that
destination's `pageId`, or narrow the search with its `worktreeId`.

## `RLY010`: the pinned page id is not open

The tab was closed or replaced, and page ids do not survive a re-open.
Re-discover the tab and update that destination's `pageId`, or clear it and rely
on a unique URL prefix.

## `RLY014`: the tab moved

Something navigated the tab elsewhere between selection and typing. Re-run the
resolve form. If the page keeps navigating on its own, treat that as a stop
condition and report it instead of pinning harder.

## `RLY020` or `RLY022`: the composer is not identifiable, or is ambiguous

The accessible names changed, or the page exposes several text boxes. Look at
the current refs:

```powershell
orca snapshot --page <id> --interactive --compact --json
```

Adjust **that destination's** `composer.roleRegex` and `composer.nameRegex`. If
several legitimate matches remain, set its `composer.index` to the intended one.
Never loosen the regex so far that it also matches a search box, and never copy
one destination's composer settings onto another chat "because they look alike".

## `RLY200`: the send was unconfirmed

The message box still held text after submit, so nothing was resent and nothing
was relayed. Usual causes: the submit key is not the page's send action, or the
page needs its send button clicked. Fix by either:

- changing that destination's `send.key` to the key that page listens for, or
- setting its `send.ref` to the send button's snapshot ref, which switches the
  relay to `orca click`.

Do not "retry once" by hand: a resend can deliver the same message twice.

## `RLY300`: no new answer

The chat did not reply within that destination's `reply.timeoutMs`, or its
`reply.expression` still returns the old text. Re-run the expression by hand
with `orca eval` and check that it returns only the last answer. Also confirm the
page itself finished thinking rather than waiting on you.

## `RLY301`: the answer kept changing

The text was still growing when the deadline hit. Raise that destination's
`reply.settleMs` and `reply.timeoutMs`. Nothing was relayed, and nothing should
be: a half-written answer is not an answer.

## `RLY302`: the answer was empty

The expression returned nothing usable. Usually a selector that no longer
matches the page, or a reply rendered in a different element.

## `RLY030`: orchestration reply without a message id

`-Source orchestration` must be given `-MessageId` with the id of the message
that asked for the forward, otherwise the answer has nowhere exact to go. Do not
work around it by using `stdout` for an orchestrated request: the requester
would never see the answer.

## `RLY050` to `RLY053`: an Orca CLI call failed

The message includes the failing command and its own output. Typical causes:
Orca is not running, the page id is stale, or the tab was closed between steps.
Re-open the tab, then re-run the resolve form.

## The answer arrived, but the wrong place got it

Check the `-Source` used. An orchestrated request must answer its own message
id; a thread request must use `bot-thread`; a person chatting with the bot needs
`stdout` and the bot's own reply text. The relay never forwards an answer to a
second place, so re-sending is a new decision by the person, not a retry.

## The answer came from the wrong chat

That is a bug worth stopping for. Check that the destination named on the command
line is the destination you meant, that its `urlPrefix` is specific enough (a
bare host matches every conversation on that host), and that the entry does not
carry another chat's `pageId`. Then re-run the resolve form and confirm which
page it names before sending anything else.

## Nothing works and the page looks different

Stop. A changed page, a sign-in wall or a new layout is a reason to re-read the
tab and the snapshot and to update that destination deliberately, not to loosen
the selection rules.

## The tracked request is live and nothing is happening

`-Mode status` answers this in one line per request, and the two answers it can
give are not the same problem. Read `ticks` and `stalled` first:

```powershell
./scripts/Relay-Tracked.ps1 -ConfigPath ./relay.tracked.json -Mode status
```

`stalled=yes(ticks_stopped)` or `stalled=yes(no_tick_since_created)` — the
scheduled runs are not arriving, so the request is not slow, it is unobserved.
In order:

1. `orca automations list` — is the request's automation still there and enabled?
   Its name appears in `automation.id` in the same status line.
2. `-Mode precheck -RequestId <request>` by hand — exit 0 means it would run;
   exit 1 means the request is finished and the rule is deliberately inert.
3. If the automation is gone, re-create the one it should have with
   `-Mode plan -RequestId <request>` and use the printed `orca automations
   create` line. Nothing is resent: the question is already on the page.

`stalled=yes(no_progress)` — the runs arrive and the page reads the same thing.
Check that the tab is still open, that its URL still matches the destination's
`urlPrefix`, and that it still shows the same conversation (`RLY424` appears in
the record's events when it does not). An answer that is genuinely still coming
produces the same reading, so this is information, not a verdict: the deadline
still decides, exactly as before.

## A request ended `send_rejected`

The page itself refused the send. `-Mode status` prints its own word —
`quota_exceeded`, `disabled` or `ambiguous` — beside `attempts=1`, and that `1`
is the whole point: the question was typed once, and this trial has no resend
path to disable. Do not retype the question to "make sure": that would be a
second question in the conversation, and the trial would treat it as somebody
else's turn. Wait for the page's own limit to clear, then start a new request.
The old one is terminal and keeps its record.

## A request ended `quota_blocked`, and the requester got a status notice

That is the intended outcome for a page that accepted the question and then
refused to answer it. `-Mode status` prints what the page said, and nothing in
that line is page content:

```text
req-…  quota_blocked  AGY  origin=orchestration  notified=True  reason=quota_card_in_answer
    ticks=1 lastTick=just now silent=0 stalled=no  send=accepted/ok attempts=1
    page limit: kind=third_party_usage_limit  model=…  resets in=…  scope=own_turn
    status notice handed back (status): …\replies\req-….status.txt
```

A finished request is never called stalled — there is nothing left to wait for. A
destination left on the default `report` action keeps the request live, and there
`-Mode status` says `stalled=yes(quota_reported)` while the card is showing, which
is the reading that tells an operator "the page already refused; it is not slow".

What to do: wait for the window the page named, then start a **new** request. Do
not retype the old question into the same conversation to "try again" — that is
a second question, and the trial would treat it as somebody else's turn. The
closed request keeps its record and its status notice; nothing is scheduled and
nothing is retried.

Read the reset line carefully. `resets at <stamp>` is a clock time the page
stated next to a reset label. `card said 'resets in 3 hours' at the error time`
is the page's own countdown, frozen into the text when it refused the turn: it
may be hours out of date on a page that has been open a while, so treat it as
approximate and prefer the absolute form when the page gives one. `model=…` comes
from the page's own accessible name when it has one, and `model=-` means the page
did not say — it is never guessed, and nothing here changes the model.

If `scope` is not `own_turn`, the card was seen but could not be tied to your
request's turn (usually because that page does not report which user turn each
answer belongs to). Nothing was closed on it, and the request kept waiting.
Either supply an `observe` read that reports `answerTurns`, or keep `action` at
its default `report`, which never closes anything.

If the notice is `uncertain`, the handback call failed. The notice itself is
still on disk at the path `-Mode status` printed, and it is never re-sent: a
second copy in someone's chat is worse than a notice that has to be read from the
store. The cleanup is held until the request's documented deadline, which
`-Mode status` prints as `cleanup held (awaiting_status_confirmation) until <time>`;
when that time passes, the automation is removed and the record gains one
`status_handback_expired` event. Until then the ticks keep running and do nothing
but hold — that is the safe timeout working, not a leak. If you want the
automation gone sooner, `orca automations remove <id>` is the same act the
deadline would perform.

## The preflight says `pendingTurn=True` and `stopControls=0` while the page is clearly answering

Then the stop control on that page is labelled in words or a language the shipped
stop list does not know yet, so the page read claims nothing about the turn in
flight — the safe direction, but it also means completion leans on the marker and
quiescence. While a real answer is being written, the reading to expect is
`streaming=True pendingTurn=True`, and `stopControls=1` once the stop button is
recognized. Adding the page's own wording to `STOP_WORDS` in
`templates/gemini-dom.read.js` is the narrow fix; a selector alone is not, because
a label rendered as the button's text has no `aria-label` to match.

`pendingTurn=False` with `complete=False` is a different reading: the newest turn
does have its answer, and the page is telling you that answer is still being
written.

## The preflight says the page does not match the destination

`RLY444` means the read expression returned neither user turns nor assistant
messages, so the destination's `observe` block does not describe that page (or
the tab is on a different product). Nothing was typed, so nothing has to be
undone. Compare the destination's `urlPrefix` with `orca tab show --page <id>`
first, then look at the preflight's warning lines:

- `tier 2/3 selectors matched (…)` — upstream DOM drift; update the tier-1
  selector in `templates/gemini-dom.read.js` (or your own `readExpression`)
  before trusting the read.
- `the page exposes no completion signal` — completion will fall back to
  `settleTicks` quiescence, which is weaker against a streaming pause. Prefer a
  page signal if the page has one.
- `the page reads: …` — a structural hint (a disabled send control under text, or
  a visible error surface). It is never a quota verdict, and it never closes a
  request by itself.
