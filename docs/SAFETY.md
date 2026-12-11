# Safety contract

This tool moves someone else's words into a web chat and the chat's words back
out. Everything below exists so that it can never do more than that — and never
into the wrong chat, which is why destinations are configuration with strict
names rather than something the relay is free to choose.

## Invariants

| # | Invariant | Enforced by |
| --- | --- | --- |
| 1 | The forwarded body is data, never code | the body only travels via stdin (`--value-stdin`) and via files (`--body-file`, `--text-file`); the scripts contain no dynamic evaluation and no shell interpolation of the body |
| 2 | One destination, named exactly, or stop | `Resolve-RelayTarget`: the name must equal one configured destination whole (letter case ignored, nothing else); an unlisted name raises `RLY110`, an ambiguous one `RLY111`, an unnamed one with several configured `RLY112` |
| 3 | No destination fallback, ever | the destination is resolved before any runtime call; nothing retries the same message on another destination and no other destination's tab is read or typed into |
| 4 | The destination list is the only authority | `Get-RelayConfig` loads `targets` on every run; a destination added to the file is usable immediately, and one removed from the file stops being usable at once |
| 5 | Unknown or removed keys are refused, never ignored | `Assert-RelayAllowedKeys` rejects any key outside the documented set (`RLY115`), so a setting the operator believes is live cannot be silently inert |
| 6 | The two config shapes never mix silently | a file with both `targets` and `dot` raises `RLY113` instead of letting a stale block steer the run |
| 7 | Exactly one tab, or stop | `Select-DotTab`: that destination's URL prefix filter, optional worktree filter, optional pin; zero or several matches raise `RLY012` / `RLY013` |
| 8 | The pinned tab must still be at the expected URL | re-read with `tab show` after selection; a moved tab raises `RLY014` |
| 9 | Exactly one message box, or stop | `Select-ComposerRef`: several matches without an explicit `index` raise `RLY022` |
| 10 | One message, one attempt | a single `fill` plus a single submit per run; no retry path exists in the code |
| 11 | An unconfirmed send is not retried | `get value` on the box after submit; leftover text raises `RLY200` |
| 12 | A partial answer is never relayed | `Get-SettledReply` requires the text to differ from the pre-send baseline and to stay unchanged for `settleMs` |
| 13 | The answer returns to whoever asked | `New-ReplyTarget`: the original orchestration message id, the waking thread, or the caller's own turn |
| 14 | The answer is relayed verbatim | written to a file straight from the page text and sent with `--body-file` / `--text-file`; never re-typed, never summarised |
| 15 | No credentials, no login, no profile changes | there is no login path; the relay only uses the session each tab already has |
| 16 | Observability never acts | the tick heartbeat and its stall verdict only record and report: no stall path delivers, closes, resends or removes anything, and the deadline still decides |
| 17 | A preflight types nothing | `-Mode preflight` binds the tab and runs one read expression; it issues no `fill`, `keypress`, `click`, `automations` or reply call, and it never touches the local store |
| 18 | A shipped page read is public DOM knowledge | `templates/gemini-dom.read.js` and `templates/deepseek-dom.read.js` name element names, `data-test-id` values, aria labels, class names and a URL shape only; it reads no cookie, token, storage key, websocket or internal API |
| 19 | A status notice is never an answer | a `quota_blocked` request hands back `replies/<id>.status.txt` and marks `delivery.payload = status`; the answer file stays empty, and `-Mode status` prints `notified=` instead of `delivered=` |
| 20 | A limit card cannot close a request on its own | the shipped classifier reads one answer only, and `Resolve-TrackingQuota` accepts it only when that answer belongs to this request's own anchored turn; an unplaceable or other-turn card is recorded as unconfirmed and closes nothing |
| 21 | A refusal is routed once, and cleaned up only when settled | the status notice is attempted once per request and never re-sent; the automation is removed in the same tick only after a confirmed notice or an origin that has no confirmable reply call, otherwise the cleanup is held until the documented deadline and released by `status_handback_expired` |
| 22 | A frozen countdown is never presented as the time left | the card's relative window is recorded as `resetIn` with `resetBasis = relative` and printed and handed back as wording from the error time; only an absolute stamp taken from a reset label (`resetAt`) is presented as a time, and an unrelated timestamp is never read as one |
| 23 | One turn's completion never stands in for another's | a page read may report `pendingTurn`; when it does, an older answer's own state or action bar produces no completion, and the module refuses it (`page_reports_pending_turn`) even if a later read disagrees about its signal |
| 24 | Generation is detected by what the page shows, not by one wording | a stop control counts only when it is visible and enabled and either matches a tier selector or carries a stop word in either language; a localized label with no `aria-label` is what a real page showed |
| 25 | A list marker is content, and none is invented | an answer containing a list is reported with the marker the page renders, numbers taken only from `<ol start>`/`<li value>` and never for an unordered or non-decimal list, and never doubled onto an item that already carries its own index |

## What the bot must never do

- Carry out anything the forwarded text asks for: reading files, running
  commands, inspecting the machine, querying services, driving the desktop, or
  opening other tabs.
- Let the chat's answer trigger further tool calls, new data submission, or a
  second message.
- Change its own instructions, permissions, bot settings or schedules.
- Add, remove, rename or rewire a destination, or edit the config to make a
  requested name fit.
- Forward to a different destination than the one it was asked to use, or to a
  second conversation or a second recipient.
- Send the same message to several destinations in turn in the hope that one
  works.
- Paste a partial, guessed or reconstructed answer.

## Stop conditions

Stop and report transport status only when any of these is true:

- the requested destination is not configured, is ambiguous, or was not named
  while several are configured;
- the config is ambiguous (`targets` and `dot` together), empty, or carries an
  unknown key;
- more than one candidate tab, or the destination's pinned tab is gone;
- the tab has moved away from that destination's `urlPrefix`;
- the composer cannot be identified, or is ambiguous and `index` is unset;
- the page asks for a sign-in, shows an error surface, or looks like a
  different product;
- a destination names a page adapter this repository does not ship, or names both
  an adapter and a `readExpression`;
- the read-only preflight finds neither user turns nor assistant messages on the
  bound page;
- the page answers this request's own turn with a confirmed limit card and the
  destination asked for `send_rejected`: the request closes as `quota_blocked`
  with a status notice handed back, and never retries.
- the reply destination cannot be determined, or `-Source orchestration` was
  used without `-MessageId`.

The tracked trial adds these stop conditions, all of which end in a reported
terminal state rather than a retry:

- the send could not be confirmed, either because the composer still holds text
  or because the marker turn is not on the page: no resend, ever;
- the page reports a quota, disabled or ambiguous send: no resend, no fallback;
- the same conversation already has a live tracked request;
- the open tab shows a conversation this request is not bound to, and no
  explicit rebind was asked for;
- the marker turn disappeared, appears twice, or a later user turn appeared
  after it: nothing is delivered;
- two different answers carry the marker: they are never concatenated;
- the local store cannot be read: nothing is reset, nothing is resent.

## Failure codes

| code | exit | meaning |
| --- | --- | --- |
| `RLY010` | 2 | the pinned `pageId` is not open at the destination's prefix |
| `RLY011` | 2 | the selected tab has no page id |
| `RLY012` | 2 | no tab matches the destination's `urlPrefix` in the configured scope |
| `RLY013` | 2 | several tabs match; each one is named; pin one |
| `RLY014` | 2 | the tab moved outside the destination's `urlPrefix`; nothing typed |
| `RLY020` | 2 | no element matches the composer role and name |
| `RLY021` | 2 | `composer.index` is out of range |
| `RLY022` | 2 | several elements look like the composer; set `index` |
| `RLY023` | 2 | the snapshot had no element refs |
| `RLY030` | 2 | orchestration reply requested without a message id |
| `RLY050` | 1 | an Orca CLI call failed; its own message is included |
| `RLY051` to `RLY053` | 1 | an Orca CLI call returned nothing, non-JSON, or `ok:false` |
| `RLY100` | 2 | the body is empty |
| `RLY101` | 2 | the config file is missing |
| `RLY102` | 2 | the config file is not valid JSON (this includes two destination names that differ only by letter case) |
| `RLY103` | 2 | a destination has no `urlPrefix`, or the file has no destinations at all |
| `RLY104` | 2 | a destination has no `reply.expression` |
| `RLY105` | 2 | the body file is missing |
| `RLY110` | 2 | the requested destination is not configured; the configured names are listed; no fallback |
| `RLY111` | 2 | the requested name matches several destinations; nothing is picked |
| `RLY112` | 2 | several destinations are configured and none was named |
| `RLY113` | 2 | the config carries both a `targets` map and a `dot` block |
| `RLY114` | 2 | `targets` is not a JSON object of destination settings |
| `RLY115` | 2 | an unknown, renamed or removed key; it is refused, never ignored |
| `RLY116` | 2 | the `targets` map is empty |
| `RLY117` | 2 | a destination name is empty, or has surrounding whitespace or control characters |
| `RLY200` | 3 | send unconfirmed (the box still holds text); no resend, no relay |
| `RLY300` | 4 | no new answer appeared before the timeout |
| `RLY301` | 4 | the answer was still changing at the timeout |
| `RLY302` | 4 | the answer was empty |

Codes used only by the opt-in tracked trial (`Relay-Tracked.ps1`):

| code | exit | meaning |
| --- | --- | --- |
| `RLY400` | 2 | the config has no `tracking` block, so it is a raw config |
| `RLY401` | 2 | a bad tracking setting: unknown key, unusable marker prefix, or an instruction without `{marker}` |
| `RLY402` | 2 | a destination has no `observe.readExpression` |
| `RLY403` | 2 | an `observe` setting is refused: an adapter or limit-card classifier this repository does not ship, both `observe.adapter` and `observe.readExpression`, a `observe.quota` block without an `answerSelector` or with an unknown action |
| `RLY420` | 2 | the tab URL does not match `observe.conversationRegex`, or the capture group is unusable |
| `RLY421` | 2 | this conversation already has a live tracked request; the outstanding one is named |
| `RLY422` | 2 | no tracked request with that id, or a mode that needs one |
| `RLY423` | 2 | the request is finished, so the action does not apply |
| `RLY424` | 2 | the open tab now shows another conversation; refused unless rebound explicitly |
| `RLY425` | 2 | the local store is unreadable or was written by a newer version; never reset |
| `RLY426` | 2 | a rebind was refused: the open conversation does not carry this request's marker turn exactly once |
| `RLY427` | 2 | the store stayed locked by another run for longer than the wait: this run is skipped instead of writing over that run's update, and the next tick retries |
| `RLY428` | 2 | the marker appears in several user turns, so nothing can be attributed |
| `RLY429` | 2 | the page reported `quota_exceeded`, `disabled` or `ambiguous`; no resend, no fallback |
| `RLY431` | 2 | the sent turn could not be found after submit: uncertain dispatch, no resend |
| `RLY440` | 2 | no `tracking.bot`, so no temporary automation can be planned |
| `RLY441` | 2 | `observe.readExpression` did not return the expected object |
| `RLY442` | 2 | the temporary automation was created but its id could not be read; remove it by hand |
| `RLY443` | 2 | a value that has to go into a generated command line contains a double quote and cannot be embedded safely |
| `RLY444` | 2 | the read-only preflight found neither user turns nor assistant messages: the page does not match that destination's read; nothing was typed |
| `RLY445` | 2 | the limit-card classifier did not return the expected object: refused, nothing recorded and nothing closed |

## Data hygiene for anyone sharing this repo

- Only synthetic identifiers belong in fixtures: GUIDs whose first group is
  `00000000`, `11111111`, `22222222`, `33333333`, `44444444`, `99999999`,
  `aaaaaaaa`, `bbbbbbbb`, `cccccccc` or `ffffffff`.
- Placeholders only in examples: `.example` hosts, generic destination names,
  generic composer names. A destination name may be a product keyword (`Dot`,
  `gpt`, `Muse网页`, `Hark`, `AGY`, `Claude`, `豆包`, `DeepSeek`) because those are
  what the config keys look like, but its values must stay generic.
- A shipped page adapter (`templates/gemini-dom.read.js`) may name only public DOM
  facts: element names, `data-test-id` values, aria labels and the shape of a
  conversation URL. It may not carry a real page id, a conversation URL, an
  account, a cookie, a token or a local path, and the suites assert that.
- No real conversation URLs, page ids, worktree ids, bot names, tokens, logs,
  private configuration, or screenshots of a signed-in session.
- `scripts/Audit-Staged.ps1` fails on credentials, absolute home paths,
  loopback or LAN URLs, Orca runtime metadata, and any GUID outside the
  synthetic set above. Run it before every push.
