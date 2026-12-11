# Orca CLI surface this was validated against

Validated read-only against the installed CLI: Orca `1.4.304`, PowerShell
`7.7.1`. Every command below was confirmed with `orca <command> --help`, and the
read-only ones (`tab list`, `tab show`, `snapshot`, `get`, `eval`,
`worktree current`) were confirmed to return the JSON envelope this relay
parses.

## Envelope shape

Orca agent-facing commands return:

```json
{ "ok": true, "result": { }, "_meta": { } }
```

`ConvertFrom-RelayEnvelope` refuses anything whose `ok` is not `true`, so a
failed call can never be read as success.

## Commands used

| purpose | command | options relied on |
| --- | --- | --- |
| find the tab | `orca tab list` | `--worktree <selector or all>`, `--show-profile`, `--json` |
| confirm the tab | `orca tab show` | `--page <id>`, `--worktree`, `--json` |
| read the page structure | `orca snapshot` | `--page <id>`, `--interactive`, `--compact`, `--depth`, `--selector`, `--json` |
| type the body | `orca fill` | `--element <ref>` or `--selector`, `--value-stdin`, `--expect-url`, `--page <id>` |
| submit | `orca keypress` | `--key <name>`, `--page <id>`, `--expect-url` |
| submit, button variant | `orca click` | `--element <ref>`, `--page <id>`, `--expect-url` |
| confirm the box is empty | `orca get` | `--what value`, `--element <ref>`, `--page <id>`, `--json` |
| read the answer | `orca eval` | `--expression <js>`, `--page <id>`, `--expect-url`, `--json` |
| answer the original requester | `orca orchestration reply` | `--id <message_id>`, `--body-file <path>`, `--from <handle>`, `--run`, `--json` |
| answer the waking thread | `orca bot reply` | `--text-file <path>`, `--text`, `--json` |
| scope discovery | `orca worktree current`, `orca bot list`, `orca bot chats` | `--json` |

## Result fields the relay reads

| call | field path | used as |
| --- | --- | --- |
| `tab list` | `result.tabs[]`: `browserPageId`, `url`, `title`, `worktreeId`, `index`, `active`, `profileId` | selection input |
| `tab show` | `result.tab`: the same fields | URL re-assertion |
| `snapshot` | `result.refs.<ref>.role`, `result.refs.<ref>.name`, `result.snapshot`, `result.url` | composer resolution |
| `get` | `result.value` (also `text`, `count`, `box`) | send confirmation |
| `eval` | `result.result` as a string, plus `result.origin` | answer text |

## Behavioural notes that shaped the design

- `fill --value-stdin` reads the payload from stdin and drops one trailing
  newline; it rejects empty input. That is why the body is always sent from a
  file or a variable and never assembled into an argument string.
- `--page <id>` is the stable handle; `--index` is positional and drifts. The
  relay always uses `--page`.
- Most browser verbs accept `--expect-url`, which fails before acting when the
  page is elsewhere. It needs an exact absolute URL, so it suits a pinned tab
  and not a prefix; prefix checks are done with `tab show` instead.
- `orca orchestration reply` accepts `--body-file -` and `--from <handle>`. The
  relay passes a real file so multi-line answers survive byte-exactly.
- `orca bot reply` answers wherever the run was woken (issue, pull request or
  thread) and accepts `--text-file`, which is the right shape for a verbatim
  relay.
- Reply tooling needs no URL, token or account of its own: it uses the caller
  identity Orca already has.

## Not used, on purpose

- `orca tab create`: the relay reuses one existing signed-in tab and never opens
  new ones.
- `orca terminal send`, `orca computer *`, `orca automations *`: out of scope
  for a courier and unnecessary authority.
- Any executor of the forwarded text: there is none anywhere in this repo.

## The tracked trial's surface

The opt-in tracked trial ([docs/TRACKED-TRIAL.md](TRACKED-TRIAL.md)) uses the
same browser and reply verbs as the raw path, plus the automation verbs. These
were confirmed read-only with `orca <command> --help` and
`orca automations trigger-options` on Orca `1.4.304`; **nothing was created,
edited or removed** while validating them.

| purpose | command | options relied on |
| --- | --- | --- |
| read the conversation | `orca eval` | `--page`, `--expression` returning one object |
| create the one temporary automation | `orca automations create` | `--bot`, `--name`, `--trigger <cron>`, `--precheck`, `--precheck-timeout`, `--prompt`, `--runs-in new`, `--results-to none`, `--json` |
| fix the strings on an automation already created | `orca automations edit <id>` | `--precheck`, `--prompt` |
| confirm its id | `orca automations list` | `--json` |
| remove it | `orca automations remove` | `<id>`, `--json` |
| disarm it if removal is unconfirmed | `orca automations edit` | `--disabled`, or `--trigger none` |
| run history while trialling | `orca automations runs` | `--id <automation>` |
| which events can start a bot automation | `orca automations trigger-options` | none |

`-Mode preflight` needs no CLI verb of its own: it uses `tab list`, `tab show`
and one `eval` with that destination's read expression, exactly as a tick reads
the page. It issues no `fill`, `keypress`, `click`, `automations` or reply call,
so the surface above is the whole surface, and the preflight cannot type, send,
create or remove anything.

A destination with `observe.quota` costs one more read-only `eval` per tick and
per preflight: the same `orca eval --page <id> --expression <js> --json` call,
carrying the shipped limit-card classifier with that destination's selector
substituted in. No new verb, no write, no authority is added by it.

What the help text settled, and what it did not:

- `--trigger` accepts a five-field cron expression, so "every minute" is
  `--trigger "*/1 * * * *"`; presets and RRULEs exist but are not used.
- `trigger-options` lists Slack, GitHub, Linear, Gmail and calendar events and
  says plainly that only a time starts anything else. There is **no web-page
  reply event**, so a scheduled tick is the only way to notice an answer on a
  page. That is why the trial is cron-based.
- `--precheck` "runs a command only before scheduled runs; exit code 0
  continues, any other exit, error, or timeout skips the run", and it is
  bypassed by a manual run. The trial uses that as its leak guard: a finished
  request makes the precheck exit non-zero, so a left-behind automation becomes
  an inert skip.
- `--runs-in new` is the default and a run "made from a chat other than its Home
  Chat runs in that chat, so its results reach whoever asked there";
  `--results-to chat` is the default. The trial names the originating chat
  explicitly with `--runs-in chat:<id>` and leaves `--results-to chat`.
- `orca orchestration reply` takes `--id <msg_id>` with `--body-file`, and
  `--from <handle>` defaults to the calling chat. Whether a reply issued from a
  scheduled run reaches the chat that asked is a runtime question; the trial
  records the receipt as its confirmation and flags the rest as unverified.
- `orca automations remove <id>` "remove[s] an Orca automation and its run
  history", which means a removed trial automation leaves no run history
  behind — good for privacy, and it also means the trial must record its own
  outcome locally, which it does.
- The listing envelope was confirmed once, read-only, on this machine:
  `orca automations list --json` returns `result.automations[]` with `id`,
  `name`, `prompt`, `precheck`, `enabled`, `rrule`, `nextRunAt`,
  `missedRunGraceMinutes`, `lastRunAt` and friends, plus a second
  `result.items[]` of `{ automationId, selector, usageSummary }` and an
  `orphanCount`. The trial reads `result.automations[].id` for both its "is it
  listed" check and its removal confirmation, and never touches `items`.

What was then confirmed at runtime, on an isolated throwaway automation that
touched no website and no external chat (cron `* * * * *`, `--runs-in new`,
`--results-to none`, scheduled 19:36:00 and dispatched 19:36:04):

- `automations create` really does produce a live rule with that pairing, and a
  scheduled run **of that bot** can then call `automations remove` on its own
  exact id and get `ok:true, removed:true`; an independent lookup afterwards
  found the rule absent and every other rule unchanged. Self-removal is
  therefore not a hope, it is the mechanism this trial relies on.
- Because removal also deletes the run history, the local request record has to
  hold the outcome **before** the removal call. `Relay-Tracked.psm1` saves
  before removing, and a test asserts the store already says `delivered` when
  the removal call arrives.
- The trial plans `--runs-in new --results-to none`, so a one-minute tick never
  writes into a chat. `--results-to chat` remains available as a setting but is
  not the default, for the obvious reason.

Two things about `--precheck` and `--prompt` that only a live run shows:

- both take a **command line as a value**, and Orca runs the precheck later in
  its own shell, so anything inside them has to survive being parsed twice. Paths
  with spaces are wrapped in double quotes by `Format-TrackedCommandArg`; a value
  containing a double quote is refused (`RLY443`) instead of being mangled. The
  module passes these as argv elements straight to `orca`, so nothing it creates
  goes through a shell of ours at all — the quoting exists for the run Orca
  performs and for a human reading `-Mode plan`.
- the command inside them must name the entry point's **real** parameters. The
  first live trial run was skipped precisely because a generated argv said
  `-Precheck` where the entry point only has `-Mode precheck`; the strings are
  now built in one place and the suite binds them against the entry point
  through a real shell, so a rename on either side fails the build.
