# Validation record

What was actually run, on which versions, and what it proves. No live send was
performed at any point: no message was typed into a page, no mail was sent, and
no bot, profile or upstream file was modified.

## Environment

| item | value |
| --- | --- |
| Orca CLI | `1.4.304` (`orca --version`, and the binary's product version agree) |
| PowerShell | `7.7.1` |
| git | `2.54.0.windows.1` |
| platform | Windows, PowerShell 7 |

## CLI help checks

Read-only `--help` runs against the installed CLI confirmed every subcommand the
relay calls, including the options it depends on:

- `orca tab list` with `--worktree` and `--json`
- `orca tab show` with `--page` and `--json`
- `orca snapshot` with `--page`, `--interactive`, `--compact`, `--json`
- `orca fill` with `--element`, `--value-stdin`, `--expect-url`, `--page`
- `orca keypress` with `--key`, `--expect-url`, `--page`
- `orca click` with `--element`, `--expect-url`, `--page`
- `orca get` with `--what`, `--element`, `--page`
- `orca eval` with `--expression`, `--expect-url`, `--page`
- `orca orchestration reply` with `--id`, `--body-file`, `--from`
- `orca bot reply` with `--text-file`

Read-only calls (`tab list`, `tab show`, `snapshot`, `get`, `eval`,
`worktree current`) were also run once each to confirm the JSON envelope shape
documented in [CLI-CONTRACT.md](CLI-CONTRACT.md). Those runs produced no side
effects: they only read.

The multi-destination work added no Orca CLI call at all: a destination is a
config entry, and every runtime call the relay makes is one of the commands
above.

The tracked trial added help-only checks for the automation verbs, and one
read-only `orca automations trigger-options` run. **No automation was created,
edited or removed, and no message was sent**, while validating them:

- `orca automations create` with `--bot`, `--name`, `--trigger`, `--precheck`,
  `--precheck-timeout`, `--prompt`, `--runs-in`, `--results-to`, `--json`
- `orca automations list`, `show`, `remove`, `runs`, `edit` (`--disabled`,
  `--trigger none`)
- `orca automations trigger-options`: Slack, GitHub, Linear, Gmail and calendar
  events only; no web-page reply event, so a schedule is the only start a page
  answer can use

Two automation facts were then confirmed at runtime by the operator, on an
isolated throwaway automation that touched no website and no external chat: a
cron `* * * * *` rule created with `--runs-in new --results-to none` was
scheduled for 19:36:00 and dispatched at 19:36:04, and its own run recorded its
evidence and then removed its own exact id with `ok:true, removed:true`; an
independent lookup found it absent and the other rules unchanged. The tracked
code was changed to match: the handback outcome is written to the store before
the removal call (removal deletes the run history), and a tick now plans
`--runs-in new --results-to none` so a one-minute run posts nothing into a chat.
Self-removal therefore moved from "unverified" to "verified".

The full loop was then live-verified end to end, on a real ChatGPT conversation.
The page held exactly one user turn carrying the request's marker and an answer;
the record showed `page_signal_and_marker`; the handback to the initial
orchestration request was confirmed by a receipt; the durable state read
`delivered`; and the automation was absent afterwards. After the first scheduled
runs were skipped (below), the rule was corrected in place to `-Mode precheck` /
`-Mode tick`, and its next scheduled tick handed back exactly the original answer
text — with the marker stripped — to the chat that asked, producing exactly one
receipt. No conversation text, message id or automation id from that run is
recorded in this repository; only the shape of the evidence is.

The first live run against a real ChatGPT conversation then found a defect the
offline suite could not: the plan generated `-Precheck` and `-Tick` as if they
were entry-point parameters, while `Relay-Tracked.ps1` only has `-Mode precheck`
and `-Mode tick`, so the first scheduled run was skipped by parameter binding.
The generator now builds both strings in one place (`Get-TrackingEntryCommand`),
quotes every non-token value, passes `-StorePath` explicitly, and refuses a value
containing a double quote (`RLY443`); the suite feeds the generated lines back
through `pwsh -Command` and `cmd /c` into the real entry point, so an argv that
names a parameter that does not exist now fails the build instead of the run.
That skipped run also settled the precheck skip path by observation (non-zero
skips), while the continue-on-zero half remains unobserved.

Visible quota signals were probed for ChatGPT and **not** wired: this build
exposes no structural limit marker at all, and the only text hit (`次数`) sits in
ordinary interface chrome with no limit in effect — a false positive would be
terminal (`send_rejected`) and would close a live request, so a blocked send
stays an unconfirmed case that surfaces as an unconfirmed send, an uncertain
dispatch, or a timeout.

## Test suite

```powershell
pwsh -NoProfile -File .\tests\Run-Tests.ps1 -IncludeAudit
```

Result: **59 passed, 0 failed.**

Coverage by area:

| area | cases | proves |
| --- | --- | --- |
| config | 3 | defaults applied; a missing `urlPrefix` or `reply.expression` stops the run |
| destination set | 12 | several destinations load with their own settings; the shipped multi-destination example lists the documented public names; the shipped single-`dot` example still loads as one destination; `targets` + `dot` together, an empty map, an unknown or removed key, a shared block beside `targets`, an unknown key in a nested block, a destination missing its own prefix or expression, a name with surrounding whitespace, and names differing only by letter case are all refused |
| destination resolution | 7 | the exact name resolves; letter case alone does not matter; an unlisted name, a prefix, a longer guess and a trailing space are refused and the configured names are listed; several destinations with no name is refused; a single destination may be unnamed; two names differing only by case are ambiguous and never picked |
| tab selection | 6 | one match wins; zero, several, and stale-pin cases all refuse; pin and worktree filters narrow deliberately |
| composer selection | 5 | the named box wins over a search box; ambiguity, bad index and no match all refuse |
| answer settling | 3 | a settled new answer is returned; unchanged baseline and still-changing text both refuse |
| reply target | 4 | orchestration answers the original message id; a missing id refuses; thread and stdout routes are correct |
| plan mode | 5 | the resolve step writes nothing; the body never appears in any command line; the named destination decides the tab, composer and answer; a non-ASCII destination name resolves to its own page; a destination whose tab is closed refuses rather than using another |
| destination list changes | 2 | a destination added by editing the file becomes usable with no code change; a destination removed from the file fails closed with no fallback and no runtime call |
| one-shot send | 4 | body delivered verbatim on stdin, submit once, confirm, one reply carrying the exact multi-line answer; unconfirmed send neither resends nor replies; empty body refuses before any runtime call; the body reaches only the named destination and the other pages are never touched |
| static guards | 2 | the scripts contain no dynamic evaluation and never build `--value` / `--body` from a variable |
| CLI wiring | 5 | a missing config or body file exits 2 cleanly; `-ListDestinations` lists the configured names and exits 0; an unlisted destination exits 2; several destinations with no `-Destination` exits 2 |
| data audit | 1 | the staged tree passes `scripts/Audit-Staged.ps1` |

The same command runs on every push to `main` and on every pull request through
`.github/workflows/tests.yml` (Windows runner, `pwsh` 7), so the published tree
is checked by the same suite that is described here.

## Tracked trial suite

```powershell
pwsh -NoProfile -File .\tests\Run-Tracked-Tests.ps1
```

Result: **88 passed, 0 failed.**

| area | cases | proves |
| --- | --- | --- |
| marker and prompt | 7 | markers are unique, bracketed and unpredictable; a bad prefix is refused; the question is preserved verbatim with exactly one marker line appended; an instruction without `{marker}` is refused; only one standalone final marker counts; the marker is stripped before handback |
| config | 8 | a raw config is refused by the tracked entry point and a tracking config by the raw one; defaults are every minute, fifteen minutes, five minutes grace; a destination without `observe.readExpression`, an unknown key in `tracking` or `observe`, and an instruction without `{marker}` are all refused; the shipped template loads |
| conversation fingerprint | 4 | the same conversation fingerprints the same and another one differs; query and fragment are ignored without a regex; an unmatched or out-of-range `conversationRegex` is refused |
| local store | 5 | a missing store is empty; a corrupt store is refused instead of reset; an unknown id is refused; the on-disk record is the whole identity of the request; the store holds the fingerprint, not the conversation URL |
| dispatch | 8 | without `-Execute` nothing is typed; a real send goes over stdin once, submits once and confirms the marker turn; the marker never appears in an argument list; an unconfirmed submit stops without resending; a turn that never appears is an uncertain dispatch; a quota report closes the request with no fallback; a second live request in one conversation is refused; abandoning frees the conversation |
| collection | 10 | waits without a marker answer; a non-final marker is not completion; stability or a page signal completes; `streaming` blocks completion; several marker answers are ambiguous and never concatenated; a page-assembled multi-part answer is delivered verbatim; the deadline closes the request; a late answer inside the grace window is delivered; `-Late` is the only recovery after it; a reused question never completes another request |
| delivery | 4 | the answer returns to the originating message id by file, once; repeated ticks deliver once and remove the automation once; a failed handback is recorded as unconfirmed and never retried; a chat origin is reported as not machine-verifiable |
| safety | 5 | a deleted marker turn is manual intervention; a later user turn supersedes; a destination removed from the config leaves the request untouched; the tracked path never sends to an unconfigured destination; the guard scans cover both tracked files |
| binding and rebind | 5 | a reopened tab re-binds by fingerprint; a tab showing another conversation is refused; the raw selection rules are reused; a rebind is refused without the marker turn and applied only on `-Execute` |
| automation | 11 | the plan is one cron run per minute, `--runs-in new --results-to none`, with a precheck, and creates nothing; an explicit chat results-to is possible but never the default; an unusable `runsIn`/`resultsTo` is refused; a missing bot name is refused; create confirms the listed id; an id-less create is recovered from the listing by its unique name; a create that cannot be found again is a loud stop; removal is confirmed by listing again; an unconfirmed removal stays recorded; the precheck keeps live runs and skips finished ones; an abandoned request still loses its automation |
| housekeeping order | 1 | the store already says `delivered`, with the receipt recorded, at the moment the automation removal call arrives — because removal takes the run history with it |
| generated argv binding | 7 | a value with a space is quoted and one containing a double quote is refused (`RLY443`); the generated precheck line, run through `pwsh -Command`, exits 0 while the request is live and 1 once it is finished, with no parameter-binding error; the same line also parses under `cmd /c`; the generated tick line binds every flag and stops at `RLY422` on a missing store, before any browser work; a made-up `-Precheck` flag is refused by the entry point, which is the live failure this area exists for; the shipped docs name the same flags the generator emits |
| deadline race and late recovery | 2 | a complete answer seen by the tick that crosses the deadline is delivered rather than closed, however late, and needs no recovery read; the timeout tick removes the automation in that same tick, after which a plain (generated) tick stays closed and a manual `-Late` read is the only handback — counted in `collect.lateReads`, logged as `late_recovery_read`, reported as an action and surfaced by `-Mode status` |
| restart | 3 | a send interrupted before confirmation recovers to `sent` without resending; a send that cannot be proven becomes `uncertain_dispatch`; a fresh module load rebuilds the request from disk |

Every case uses an injected fake invoker with synthetic page reads from
`tests/fixtures/`, and a throwaway store directory. No page was typed into, no
mail was sent, no automation was created or removed.

One read-only smoke run of the real entry point was also made against the
installed CLI, with the shipped template and a throwaway store:

- `-Mode status` on an empty store printed `no tracked requests` and exited 0;
- `-Mode start` without `-Execute` reached tab selection through the real
  `orca tab list --json`, found no tab for the template's placeholder prefix,
  refused with `RLY012` and exited 2, typing nothing and writing no request.

That confirms the tracked module parses the real tab envelope and that a
refused start leaves no state behind, without sending anything.

All runtime interaction in these tests goes through an injected fake invoker
that replays synthetic envelopes from `tests/fixtures/`, so the Orca runtime is
never touched. The add and remove cases edit a temporary config file the way an
operator would, and assert that the next run follows the file.

## Data audit

`scripts/Audit-Staged.ps1` scanned every staged and tracked file for:

- credentials (GitHub, OpenAI-style, Slack, AWS, bearer headers, private keys)
- email addresses, absolute Windows home paths, loopback or LAN URLs
- Orca runtime metadata, session handles and dispatch ids
- any GUID outside the documented synthetic set
- binary content and oversized files

Result: clean.

## Public examples

Every destination in the shipped examples is a placeholder: `.example` hosts,
generic composer names, no page ids, no conversation URLs, no credentials, no
worktree ids. The destination *names* are product keywords (`Dot`, `gpt`,
`Muse网页`, `Hark`, `AGY`, `Claude`, `豆包`, `DeepSeek`) because that is what a
config key looks like, and the docs state plainly that `gpt` is a separate
destination from `Dot`, and that `Muse网页` is the Muse web chat page rather than
the Muse handoff route.

## Eight signed-in pages, live

A later pass ran the tracked trial against every destination the workspace keeps
open, one destination at a time, on the same machine: `Dot`, `gpt`, `Muse网页`,
`Hark`, `AGY`, `Claude`, `豆包`, `DeepSeek`. Each destination had its own adapter,
its own local request record, one temporary one-minute automation, and one
originating message addressed to the relay bot. Prompts were benign and
identical in shape: a numbered list of 100 (or, for two heavier retries, 200)
short lines, with `CHECK-FIRST`, `CHECK-MIDDLE` and `CHECK-FINAL` markers at the
first, middle and last line. No conversation text, URL, page id, message id or
automation id is reproduced here.

The bubble column is a physical count of the assistant messages rendered for
that request's own turn (not paragraphs, not inferred), the run column is the
number of scheduled one-minute runs that actually happened — counted from the
relay bot's own run conversations — and "pending" is how many of those runs
quoted a state of `sent`/`sending`, i.e. polls that ran while the answer was
still owed, rather than a figure derived from the delivery clock. Durations are
given in coarse bands only: this document publishes no exact local timing, no
clock timestamp, and nothing from a conversation.

The item column is counted, not eyeballed: distinct `第N项` indices in the
delivered text, whether they run 1..N in order, and how many non-empty lines
carry no item at all (headings, rules, separators, a leftover marker line).

| destination | state | completion | bubbles (lengths) | marker bubbles | items received / requested | item order & wrappers | tail | delivered after | runs (pending) | receipt | automation removed |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `Dot` (2nd request) | delivered | quiescence | 3 (638+753+714) | 1 | 200 / 200 in 131 non-empty lines | 1..200 ascending, no duplicates, no missing, 0 wrapper lines | `CHECK-FINAL` last | a few minutes | 4 (3) | yes | yes |
| `Dot` (1st request) | `manual_intervention`, a false negative | — | 3 (368+373+235) | 1 | not delivered | — | — | — | 4 (1) | no | yes |
| `gpt` (1st request) | delivered, handback unconfirmed | page signal | 1 (observed at collection; the turn is now outside the rendered window) | 1 | 100 / 100 | 1..100 ascending, no duplicates, no missing, 0 wrapper lines | `CHECK-FINAL` last | under a minute | 1 | no | yes |
| `gpt` (2nd request, heavier) | delivered | page signal | 1 (2572) | 1 | 200 / 200 | 1..200 ascending, no duplicates, no missing, 0 wrapper lines | `CHECK-FINAL` last | under a minute | 1 (0) | yes | yes |
| `gpt` (independent trial, same bound conversation) | delivered to its own source chat | page signal | 1 (7397) | 1 | 180 / 180 ordered items | 1..180 ascending, no duplicates; that prompt used its own start/middle/end wording, so the literal `CHECK-*` tokens do not appear | end check present | about four minutes | 3 (2) + the delivering run | yes | yes |
| `Muse网页` | delivered | page signal | 3 (402+412+256) | 1 | 100 / 100 | 1..100 ascending, no duplicates, no missing, 0 wrapper lines | `CHECK-FINAL` last | a few minutes | 1 (0) | yes | yes |
| `AGY` | delivered | quiescence | 1 (1271) | 1 | 100 / 100 | 1..100 ascending, no duplicates, no missing, 0 wrapper lines | `CHECK-FINAL` last | several minutes | 6 (5) | yes | yes |
| `Claude` | delivered | page signal | 1 (1221) | 1 | 100 / 100 | 1..100 ascending, no duplicates, no missing, 0 wrapper lines | `CHECK-FINAL` last | a few minutes | 1 (0) | yes | yes |
| `豆包` | delivered | quiescence | 1 (1465) | 1 | 100 / 100 | 1..100 ascending, no duplicates, no missing, 0 wrapper lines | `CHECK-FINAL` last | a few minutes | 3 (2) | yes | yes |
| `DeepSeek` | delivered | quiescence | 1 (1078) | 1 | 100 distinct indices, 104 index tokens | 1..100 ascending; four items repeat their own label in the text, so a naive token count over-counts but nothing is duplicated or missing | `CHECK-FINAL` last | a few minutes | 3 (2) | yes | yes |
| `Hark` (1st) | abandoned, explicit non-pass | none — the page refused the marker | 1 (80) | 0 | no items, no marker | — | — | — | 7 (7) | no | yes |
| `Hark` (2nd, one bounded lighter retry) | abandoned, explicit non-pass | none — the page refused the marker again | 1 (52) | 0 | no items, no marker | — | — | — | 2 (2) | no | yes |

Multi-bubble was **physically observed** on `Dot` and `Muse网页` only: three
distinct assistant bubbles each, marker on the last one, joined in page order.
`gpt`, `AGY`, `Claude`, `豆包`, `DeepSeek` each rendered one bubble, so
multi-bubble is **unobserved** there and their paragraphs were never counted as
bubbles. `Hark` also rendered one bubble per attempt. `Hark` is a **non-pass**
and stays one: the page's own assistant refused twice, in plain words, to emit
the completion line, so nothing could be attributed, no receipt exists, and that
test was not retried a third time, the marker was not forced, and no further
message of any kind was sent to that page afterwards.

Duplicate sends versus intentionally distinct cases: every request carried its
own unique marker and each page shows exactly one user turn per marker, so
nothing was sent twice. The repeated pages are distinct prompts, not retries of
the same test — `Dot` twice (the standard 100-line prompt, then the heavier
200-line prompt after the first was falsely closed by the virtualisation bug),
`gpt` three times across two owners (100-line, 200-line, and Win's own 180-item
trial in the very same bound ordinary conversation), `Hark` twice (the standard
prompt, then one bounded lighter retry). All other destinations were sent once.

Every answer was checked for ordered completeness rather than read for content:
the distinct item indices, whether they run 1..N in order, duplicates, gaps,
non-item wrapper lines, the three `CHECK-*` lines at the requested indices, and
a short hash of the delivered file. Every delivered answer had exactly one
`CHECK-FIRST`, one `CHECK-MIDDLE` and one `CHECK-FINAL`, the marker line stripped
(zero marker lines left in any delivered file) and no headings, rules or
separators. The one number that needs reading twice is `Dot`: its 131 non-empty
lines are not 131 items — the earliest bubble came back through `textContent`
with its line breaks collapsed, so 70 items shared one long line while the other
130 lines carried one item each. Counted by item, `Dot` received all 200
requested indices in order, so the line count was a rendering artefact and not a
shortfall.

That artefact is now fixed rather than explained. The page-side read reports a
message either as `text` or as `blocks` (the lines its own block boxes and
`<br>`s still imply), and `Join-TrackingBlocks` joins them with one newline each,
dropping blank blocks and trimming only the line edges, so nothing is invented.
Re-read read-only on the same page afterwards: the identical reply came back as
201 non-empty lines holding 200 distinct ordered items plus the page's own marker
line, with no blank line introduced — the same content the delivered 131-line
file carried, now with the line breaks the page actually renders. The rule is
covered twice: `tests/page-text.test.js` (nine cases over a stand-in DOM: block
items, inline spans, `<br>`, empty blocks, source whitespace between blocks,
pre-wrapped text, nested blocks, hidden and script nodes, and the
rendered-vs-blocks shape) and the PowerShell-side join in the tracked suite.

One consequence is recorded rather than papered over: the `AGY` answer is
rendered as a single paragraph — one `<p>`, normal white-space, no `<br>`, and
source newlines the renderer collapses (measured: one block that wraps to about
two dozen visual lines). Its honest read is therefore one line, so the marker
cannot sit on "the last line" there, and the earlier `AGY` delivery must be read
as having come from the adapter that rebuilt line breaks the page never showed.
That is a limit of a marker defined on a line boundary, not something the read
should hide by inventing breaks.

`AGY` was then examined on its own, read-only, and the limit is narrower and more
useful than that first note suggested. The page **does** render structure when the
answer has any: one existing answer on that page came back as three paragraphs and
a two-item list, i.e. eight rendered lines, while the long plain-text answer came
back as one paragraph of one rendered line. So what decides this is the *ending
format of the answer*, not the page: a token that the renderer keeps as its own
block is a line, and a token welded into the text of the only paragraph is not.
Two regression cases now pin exactly that pair down (a marker written inside the
answer text never counts; the same marker one rendered block later does).

The current strict reader therefore does **not** validate the earlier `AGY`
delivery — that text was produced by the adapter that reconstructed line breaks
the page never rendered, and it is not evidence for the current behaviour. Nor was
a terminal-suffix completion mode added for `AGY`: that mode would need a native
idle/completion signal to corroborate it, and this page exposes none (measured
read-only on the conversation: zero `aria-busy` elements, zero
`data-state`/`data-status`/`data-running`/`data-streaming`/`data-loading`
attributes). Without such a signal a suffix could only be trusted once the text
stops changing, which is precisely the assumption the marker rule exists to avoid,
so it was not built rather than built weakly.

What *is* prepared for `AGY`, as a local private setup for one bounded run, is the
strict marker mode with a block-based read. Verified read-only, not by sending:

- the destination keeps `completion` unset (so it stays `marker`), carries no
  `summary` block and no suffix shortcut, and its read and reply expressions both
  go through the rendered-block helper rather than raw text;
- the read reports **rendered** lines: on the answers already on that page, a
  markdown answer comes back as 5 rendered lines from three paragraphs plus a
  two-item list, while a 101-source-line plain-text answer comes back as **1**
  rendered line — which is exactly the difference the reader must respect;
- the page reports no completion or streaming signal at all, so completion can
  only come from the marker plus a settled read (two identical reads a minute
  apart), never from a guess.

The one bounded run therefore has to be handed to the operator with an answer
shape, not a config trick: a body that asks for **Markdown** — a one-line lead
paragraph, an unordered list of three items, an ordered list of two — and then
asks, after a blank line, for a **final paragraph that contains nothing but the
marker**, with explicit instructions not to put it in a list, not in a code
fence, not bold or italic, with nothing before or after it. A fenced code block
would be the second-best shape and is *unverified* on that page: no `<pre>` or
`<code>` exists in any answer there, so whether a fence renders as its own block
is not known.

Status of the strict mode on `AGY` after all of this: **unconfirmed**. Nothing
has been sent to that page in this pass, so no answer has been observed with a
marker in a final block of its own. If the single bounded run produces that block,
the strict path is confirmed; if the renderer welds the marker into the last
paragraph, the strict mode on that page stays unconfirmed rather than being
loosened — that is the outcome to expect and it is the honest one.

What the pass found, and what changed because of it:

- **One reply, several bubbles.** `Dot` and `Muse网页` each answered in three
  distinct assistant bubbles (402/412/256 chars on `Muse网页`) with the marker
  only on the last. The tracked path joined them in page order via the new
  optional `observe.answerTurns`, recorded the count and the per-bubble hashes,
  and handed the whole reply back once; on `Muse网页` the joined text equals the
  delivered file character for character. The ambiguity rules were unchanged and
  are still tested.
- **A composer with no accessible name.** `豆包` has no textbox in the
  interactive snapshot, and `AGY`'s composer is an unnamed `contenteditable`.
  Both were reached with the new `composer.selector`, and `AGY`'s send button
  with the new `send.selector`; the snapshot step is skipped for such a
  destination. `AGY` also renders with `white-space: normal`, so its adapter
  needs the newline-preserving read.
- **Virtualised text.** `Dot` returns an empty `innerText` for an off-screen
  turn. The adapter now falls back to `textContent`; before that, one live
  request was closed as `manual_intervention` while its marker turn was still
  there. Recorded as a real false negative of the first adapter.
- **Concurrent writes.** With several requests in flight, the single-file store
  was read-modified-written by independent processes and the last writer won;
  two finished records (`Muse网页`, `Claude`) lost their `delivered` state and
  their automation id *after* their handbacks had already produced receipts.
  Nothing double-sent. The store now has a machine-wide mutex around the whole
  read-modify-write (`RLY427` when the wait expires), and the two records were
  reconciled from the originating chat with an explicit
  `reconciled_from_originating_chat` event rather than being rewritten silently.
- **Origin routing.** The first attempt of the pass used an originating message
  addressed to the *worker session*; the scheduled tick runs as the bot, Orca
  refused the reply (`bot_reply_not_yours`), and the request ended `delivered`
  with `uncertain: true` and no receipt — the safe outcome, and a real
  demonstration of it. All eight destinations were then run with an origin
  addressed to the relay bot, which is what makes every receipt above
  confirmable.
- **Site policy.** `Hark` accepted the send and confirmed the marker turn, but
  its own assistant refused twice, explicitly, to output the completion line.
  One bounded, lighter retry was made, as the procedure allows; when that was
  also refused the request was closed rather than left to time out. Multi-bubble
  behaviour and slow generation are therefore **not observed** for `Hark`.
  It stays a **non-pass**: the same test was not retried a third time and the
  marker was never forced into the page.

### `Hark`: the raw handback of a summary card (structural counts only)

Separately from the tracked trial, one ordinary raw relay to that same page — no
marker appended, no marker asked for — was handed back to its originating chat and
arrived structurally intact. Counted, not quoted: one opening assistant bubble,
then the page's own summary card carrying a short title, an ordered checklist of
**6 items**, a short heading between the sections, an ordered summary of **2
items**, and the closing text last. Nothing was truncated, re-ordered or joined,
and no marker appears anywhere in it because none was requested.

That is **raw handback evidence only**. It shows the output survives the trip
intact and that this page really does render the card the native-summary mode
waits for; it does not show that the *scheduled* native-summary path completes,
hands back and cleans up, which is still unproven and needs its own coordinated
live run with a single temporary monitor.

The scheduled native-summary path was then confirmed live by the operator: one
request, handback to its own originating chat, and the temporary rule gone
afterwards. That run also showed what the card reader was losing — the web card
displays its headings and its `1..6` / `1..2` list numbers, while the delivered
text carried the six and two rows without either. The reader now reports the card
as ordered blocks (headings included, each list with its `<ol>`/`<ul>` semantics,
`<ol start>` and `<li value>` honoured, no numbering where the site numbers its
own items or the list is unordered) and the handback is composed from those.

Re-read read-only on the card that run had already produced, comparing the old
rows-only handback with the block composition of the same card (counts and hashes
only, no text): 9 non-empty lines before and 11 after, exactly two heading lines
added, 8 numbered lines, item counts still `6,2`, and the item text unchanged —
equal hashes over the item texts. Cardinality and anchoring validation were not
touched, and that test was not re-sent: the numbers come from re-reading the turn
already on the page.

One independent run by a second operator is included above as its own row. It
used the **same bound ordinary `gpt` conversation** as this pass, in the same
page and the same thread — not another conversation — and it is listed separately
because it is a different prompt and a different owner, not because it ran
anywhere else. That run reported exactly one submitted user turn, three
successful scheduled checks in consecutive minutes with the second of them still
awaiting the first complete answer, delivery in the fourth minute into its own
source chat, 180 ordered items delivered as 7354 characters with its start,
middle and end checks present and the marker stripped, one receipt and its
monitor gone. This pass recounted the turn instead of taking the report on trust:
one assistant bubble, 180 distinct ordered item markers, 7397 rendered
characters — the delivered 7354 plus the marker line that the page itself still
holds and the handback strips. Its scheduled waits were its own; this pass's two
`gpt` requests on that conversation had both finished before those checks ran, so
none of this pass's requests was pending during them.

After the pass, `orca automations list` was read back and no rule whose name
starts `relay` exists: every temporary timer these requests created is gone, and
none of the machine's other automations was touched.

### What the pending polls do and do not prove

A pending poll means one thing only: at that moment the request still had no
complete, unambiguous answer. It is not, on its own, evidence that the page was
still generating slowly — a poll can be pending because the completion rule wants
a second identical read (quiescence), because the scheduled run itself started
late, or because housekeeping had not finished. So this document claims slow
generation only where a pending state was actually observed across minutes:

- `gpt`, on the same bound ordinary conversation, one submission: three
  successful scheduled checks in consecutive minutes, the second of them still
  awaiting the first complete answer, delivery in the fourth minute. That is a
  genuine multi-minute pending state. It is **not** a claim that the page's
  streaming indicator was observed active — that attribute was never read as
  true for it, and no such claim is made.
- For every other destination a pending poll is recorded as a poll, not as slow
  generation: `AGY` had the most of them and `豆包`, `DeepSeek` and the 2nd `Dot`
  request had a couple each, but no page-level streaming signal was observed on
  any of them, so their extra polls are attributed to the completion rule, run
  scheduling or housekeeping, and none of them is reported as a slow page.
- `Hark`'s polls were pending for the reason given above — the marker never
  arrived at all — which is a refusal, not a slow answer.

The offline suites were re-run after these changes: 111 tracked cases, 59 raw
cases, the data audit and the eleven page-text cases under node, all passing.

The native-summary mode added for one page is covered the same way, with the page
faked: nothing is appended to the question, the anchor is the turn beyond the
recorded baseline (so an identical earlier question is not mistaken for it), a
card with the expected sections is delivered with its list boundaries intact, and
a short "done" bubble, a stale card, a duplicate card, a card with a missing item,
a later user turn and an edited anchor are each refused without delivering. The
read-only preflight against the real page before any send resolved the tab, the
conversation and the card as `{6, 2}` items, and confirmed the prompt file was the
question byte for byte with nothing appended and the page untouched.

## Observability and the Gemini adapter (offline pass)

Three small changes were made and verified offline; **no live request was sent
for this pass**, no automation was created or removed, and no store outside a
throwaway temp directory was read or written.

What changed:

1. every scheduled run writes a heartbeat (`ticks.count`, `lastAt`,
   `lastMovedAt`, `silentStreak`, `longestSilence`, `lastReason`) before it
   decides anything, and `-Mode status` turns those into one of three named stall
   reasons or into no verdict at all;
2. the single send attempt records its own verdict (`send.outcome`) beside its
   attempt count, and `-Mode status` prints it with the page's truncated hint;
3. a handback reports the reply's size (`replies.answerChars`), the number of
   assistant bubbles it was joined from (`segmentCount`) and the message it
   answered (`origin.messageId`);
4. a destination may opt into a shipped page read with `observe.adapter`
   (`gemini-dom`), and `-Mode preflight` runs any destination's read once and
   reports what it returned, typing nothing.

How it was verified, on this machine, PowerShell 7.7.1:

| check | result |
| --- | --- |
| `pwsh -NoProfile -File tests/Run-Tracked-Tests.ps1` | 139 passed, 0 failed (was 111 before this pass; the new cases are the heartbeat, the three stall reasons, the once-per-episode report, the send verdicts, the 40k-character three-bubble handback, the adapter config shape, the preflight's read-only guarantees, its empty-page refusal, the adapter's hygiene checks, and twelve limit-card cases including the once-only notice with its held cleanup and safe-timeout release, plus the observed-not-forecast warning, the absolute-over-relative reset, the page-reported pending turn and the localized stop control) |
| `pwsh -NoProfile -File tests/Run-Tests.ps1` | 58 passed, 0 failed (the raw path is untouched) |
| `node tests/gemini-dom.test.js` | 28 passed, 0 failed (turns/answers pairing, reasoning exclusion, the completion signal's three states, off-screen line rebuilding, tier degradation, the send hint, a localized stop button found by its own words, a disabled or hidden one ignored, a pending newest turn never completed from an older answer, an ordered list numbered as the page renders it with CSS counters, an unordered list never numbered, no doubling on a self-numbered item, `<ol start>`/`<li value>` honoured, a lettered list left alone, and that the adapter reads no cookie, storage, websocket or internal API) |
| `node tests/agy-quota.test.js` | 21 passed, 0 failed (a card in the newest answer; an older card invisible; an old card beside the current one, where only the current facts come back; prose that mentions a limit; a card without the error label; the right words with no card role; an answer-length blob; no answer container; an unsubstituted selector; banner corroboration only after a match; a frozen countdown labelled `relative`; an absolute banner stamp winning over it; a date-and-time stamp; an unrelated timestamp refused as a reset; the model read from the page's accessible name; an address-shaped accessible name dropped; a reset worded as "refresh on" with seconds; a single page-level model control used and two of them refused; no card text returned; DOM-only hygiene) |
| `node tests/gemini-dom.test.js` equivalence case | the adapter's line-boundary rule returns exactly what `templates/page-text.js` returns on the same stand-in DOM, so the duplicated rule cannot drift unnoticed |
| preflight guard | the fake-invoker preflight issues no `fill`, `keypress`, `click`, `automations` or reply call, and creates no `state.json` |
| stall guard | a 5-tick silent run leaves the record `sent`, delivers nothing and logs exactly one `tick_stalled` event |
| limit-card guard | a confirmed card in report mode leaves the record `sent` with `collect.reason = quota_card_in_answer` and posts nothing; in `send_rejected` mode it closes as `quota_blocked`, hands one status notice to the same origin, keeps the answer file empty, records `delivery.payload = status`, and removes the automation in the same tick with the outcome already on disk |
| limit-card scope guard | an unplaceable card records `quota.scope = unconfirmed` and closes nothing; the classifier is invoked exactly once per tick and its substituted selector contains no surviving `__ANSWER_SELECTOR__` token |

What this pass did **not** do, and does not claim: it did not run the Gemini
adapter against a live page with a new question. The selectors are tiered, they
are exercised against a stand-in DOM, and `-Mode preflight` measures them on a
real page read-only — but the `streaming`/`complete` pair and the user-turn
selector stay unmeasured until an operator runs the preflight and then one short
live question.

The limit-card rules come from a live observation reported by the coordinator —
a card in the newest assistant turn, after a confirmed unique send, with no model
answer and ticks that kept reading "no answer" — and not from a page this pass
opened. This pass read, sent and created nothing on that tab.

## One live read-only preflight, on the real Gemini tab

Between those offline passes, `-Mode preflight` was run **once**, read-only, on
the already-open signed-in Gemini conversation, through a private local config
kept outside version control (`*.local.json`, never committed):

```text
verdict:       ready
read:          turns=1 answers=1 pairedAnswers=1  completion=marker  pageSignal=True
page now says: complete=True streaming=False send=ok
warning:       none: the read matches this page
```

What that settled, and no more: the shipped `gemini-dom` adapter's **tier-1**
selectors all matched on the live page with nothing degraded
(`turns`, `answers`, `actions`, `editor` each hit once; `stop` and the send
control were absent, which is the idle state); the page pairs its answers with
user turns, so a multi-bubble reply can be joined there; and the page exposes a
completion signal, so completion does not have to lean on quiescence. It typed
nothing, sent nothing, created nothing and wrote no store.

What it did not settle: that a send is accepted, that the marker turn appears, or
that an answer completes — those still need one live request, which remains the
operator's decision. The live `send` slot matched nothing at tier 1-3 on this
page, so the adapter's "send control is disabled under text" hint is inactive
there; submission for that destination is the configured `send.key`, not a
button.

## The limit-card path, measured live (read-only)

A separate live read-only preflight bound the limit-card classifier to a page
whose own assistant refuses a turn, in an isolated config, and returned
`page_limit` with `third_party_usage_limit`, `readOnly = true` and no store
written. It also exposed three things that no offline test could have:

- the card's `Resets in …` is text frozen at the moment of the error, while the
  page's own banner carries an absolute reset — hence `resetAt` / `resetBasis`,
  and the rule that a relative window is never presented as the time left;
- the page states its actual model in a button's accessible name, not in the
  card's text — hence the accessible-name-first model capture;
- a preflight warning that predicted "a request started now would be closed" was
  wrong to predict anything from a card in a finished turn — hence the
  `observed now:` wording and the removal of the forecast.

Those three are now covered by offline cases (see the two tables above); the live
run itself remains the operator's, and this pass neither repeated it nor touched
that page.

## Two live reads of one real Gemini request

After the operator confirmed a single live send on the Gemini destination, two
read-only snapshots of that conversation taken a minute apart showed an enabled,
displayed button reading `停止回答`, while a read-only preflight from the then
pinned build reported `turns=2, answers=1, streaming=false, complete=true,
stopControls=0`. That pairing is the whole finding:

- the stop control was localized and carried no usable `aria-label`, so a
  selector-only stop slot saw nothing and the page read looked idle while it was
  still answering;
- the one answer on the page was the *older*, finished one, and its action bar was
  taken as completion for a newest turn that had not produced anything yet.

Both are now rules rather than accidents: a visible, enabled element carrying a
stop word in either language counts as a stop control (and `stopControls` reports
how many), and a page whose own pairing says the newest turn is unanswered
reports `pendingTurn`, claims no completion, and makes the module refuse
completion as well. Verified offline with five new adapter cases (localized
button, disabled and hidden variants, a pending newest turn, and a pending turn
that becomes answered) and two module cases (the `page_reports_pending_turn`
refusal, and the preflight reporting both facts). The live re-read that would
confirm them on that page is the operator's, not this pass's.

## The first complete live tracked run, and what it exposed

One real request then ran end to end on the Gemini destination, from the
originating Home chat: a single send, seven scheduled polls while the answer was
still being written, and the eighth - a natural scheduled run, not a manual read -
handed back a complete three-item answer exactly once, with the completion marker
stripped, the record delivered, and the temporary automation gone afterwards. Send
to receipt was a little over seven minutes, which only says that a one-minute
schedule on a slow page waits rather than fails.

Two gaps came out of the same run, and both are now rules with offline cases
behind them:

- the handback kept all three item texts and none of the visible list markers,
  because the page numbers an ordered list with a CSS counter in `::before` and an
  empty `::marker`. An answer containing a list is now reported with its markers
  written, under narrow rules: ordered only, decimal or counter-driven, numbers
  taken from `<ol start>` and `<li value>`, never doubled onto an item that
  already carries its own index, and unordered lists never numbered;
- the stop control was `button[aria-label="停止回答"]` with no `data-testid`, which
  a selector-only slot could not see, so the page looked idle mid-answer. The stop
  word list plus that tier now covers it, and `pendingTurn` keeps an older
  finished answer from standing in for the current turn.

A live limit-card preflight on the other destination reported the same two
remaining unknowns - `model` empty and `resetBasis` relative - because that page
words its absolute stamp as "It will refresh on ..." and keeps its model control
outside both the answer and the banner. Both forms are now read, and the readings
that could not be tied to them are still labelled as observations rather than
promoted into claims.

## Provenance

The behaviour rules in this repository were written for this project. A local
bot's own `SOUL.md` was read once as a behaviour reference for what a relay
must refuse, and no text from it, no identifier from it, and no other local
configuration is reproduced here. Nothing in this repository is Orca source
code, a desktop adapter, or a copy of an installed profile.

## Known limits

- `reply.expression` is site-specific by design; the shipped example is a
  pattern to adapt, not a guaranteed selector. Each destination needs its own,
  and the tests cannot prove a real page still matches it.
- `fill --value-stdin` drops one trailing newline.
- Page changes between the snapshot and the fill are caught only by the
  post-submit value check, so a rewritten page still needs a human look.
- The relay reuses an existing signed-in tab. If that tab is signed out, the
  correct behaviour is to stop, not to log in.
- Destination names are compared by whole name, ignoring letter case. Nearby
  names (`Muse网页` and `Muse webpage`) are not treated as the same destination,
  and nothing warns that they look alike: choose names that cannot be confused.
- Of the tracked trial's runtime questions, four are now settled on real Orca: a
  scheduled run removing its own automation, the
  `--runs-in new --results-to none` pairing, the cross-chat
  `orchestration reply` from a scheduled run, and skip-on-a-failing-precheck
  (see above). Still open: the exact shape of the create reply (with a
  listing-name fallback in place), the continue-on-a-successful-precheck half,
  and whether a missed-run grace window is needed. They are steps 4 to 6 of the
  live trial in [TRACKED-TRIAL.md](TRACKED-TRIAL.md).
- `observe.readExpression` and the optional page completion signal are
  site-specific. Without a signal the trial falls back to quiescence, which is
  weaker against a page that pauses mid-answer.
- A blocked or quota-refused send on ChatGPT is unconfirmed: no structural limit
  marker exists on that page, and a text-based one would fire on ordinary
  interface wording. The failure is safe (nothing is resent, the request ends as
  unconfirmed, uncertain or timed out) but it is not reported as `send_rejected`.
