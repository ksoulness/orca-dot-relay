# orca-ai-relay

A minimal, portable bridge that lets a stock Orca **Codex** bot act as a
one-shot courier to web chats that are already open and already signed in
inside Orca's embedded browser — `Dot`, `gpt`, `Muse网页`, `Hark`, `AGY`,
`Claude`, `豆包`, `DeepSeek`, or whatever else you add.

One message in, exactly one delivery to one named destination, that chat's
answer back to the requester, and nothing else. No framework, no daemon, no
login handling, no credentials.

Previously published as **orca-dot-relay**; the name changed when the relay
stopped being about a single chat. Nothing about the one-destination setup
changed — see [Backward compatibility](#backward-compatibility).

## Destinations are configuration, not code

Which web targets exist is the `targets` map in your `relay.json`. A web target
can be **added, changed or removed at any time**, by editing that map:

- **add** — append one entry with its URL prefix, its composer and its answer
  expression; the next run can use it, with no code change and no reinstall.
- **change** — edit that entry (new tab, new prefix, new composer) in place.
- **remove** — delete that entry. The name then fails closed: a run that still
  asks for it is refused instead of quietly going to another chat.

Each run re-reads the file, so the file is the only authority. A destination
that is missing, unknown, or spelled differently from the file is a hard stop —
see [Fail-closed rules](#fail-closed-rules).

## What it does

- Resolves **one** named destination from configuration, then **one** browser
  tab by that destination's URL prefix, optional worktree id and optional
  pinned page id. Zero or several matches is a hard stop.
- Resolves the message box from a fresh accessibility snapshot, then types the
  body **once**, over stdin, with the exact wording and line breaks.
- Waits until that chat's answer is new and has stopped changing, then hands
  that text back verbatim: to the original orchestration message, to the thread
  that woke the run, or to the chat that asked.

## What it does not do

- It never executes the forwarded text. The body is data, passed over stdin and
  through files, never run as a command and never interpolated into a shell
  line.
- It never resends when a send is unconfirmed, and never relays a partial
  answer as if it were complete.
- It never falls back to another destination, and never tries destinations in
  turn. A wrong chat is worse than no answer.
- It never signs in, never creates tabs, never touches another worktree's tabs,
  and never edits the bot, the profile or anything upstream.

See [docs/SAFETY.md](docs/SAFETY.md) for the full contract.

## Opt-in tracked trial

The raw path waits for the answer inside the same process. A separate,
**opt-in** trial adds what a longer wait needs — and nothing about the raw path
changes unless a config says so:

- one unique, unpredictable **completion marker** per question, appended only in
  the tracked path, so reused wording or a stale answer can never be mistaken
  for this question's answer;
- a **local request store** holding the request identity, the conversation
  fingerprint, the originating chat, the message anchor, the collected replies
  and the delivery state across a process restart;
- **one temporary scheduled Orca automation per request** — every minute by
  default, run in a fresh conversation with no result posted anywhere, so the
  tick stays silent and the answer returns by message reply — created only after
  a confirmed send and removed only after a confirmed handback, or at the
  documented deadline. The outcome is written to the local store *before* the
  removal, because removal also deletes the automation's run history. No
  permanent scheduler, no daemon.
- **one reply, however many bubbles the page uses** — when a destination's read
  expression also reports which user turn each answer belongs to, the several
  assistant bubbles of one answer are handed back together, in page order, with
  the marker stripped once;
- **a store lock** — several requests can be in flight at once, and each tick is
  its own process, so the whole read-modify-write takes a machine-wide mutex
  instead of letting the last writer win.
- **line breaks the page actually renders** — when a page can only report a
  message it has scrolled away as unformatted text, it reports the lines its own
  blocks and `<br>`s imply instead, and the trial joins those with one newline
  each: no item is glued to its neighbour and no line break is invented.
- **a second, narrow completion mode** — for a page whose own assistant refuses
  the marker but renders a summary card of its own, a destination can be switched
  to `native-summary` completion: nothing is appended to the question, the anchor
  is the turn that newly appeared after a recorded baseline, and the answer only
  counts when exactly one card of the expected shape belongs to that turn. The
  card is handed back the way it reads: headings kept, ordered lists numbered
  from the DOM's own `<ol start>`/`<li value>` and never twice, unordered lists
  left unnumbered. It is opt-in per destination, it never treats an ordinary
  unmarked answer as finished, and the marker stays the default everywhere else.
- **a heartbeat for every scheduled run** — each tick records that it ran and
  whether anything moved, so `-Mode status` can tell *the automation stopped
  running* (`ticks_stopped`, `no_tick_since_created`) from *the page never
  changed* (`no_progress`). Both are reports only: a stall never delivers,
  closes, resends or removes anything, and the deadline still decides.
- **the one send attempt's verdict, and the size of what came back** — the page's
  own word for a refusal (`quota_exceeded`, `disabled`, `ambiguous`) or an
  unconfirmed composer is recorded beside `attempts=1`, so "no blind retry" is
  checkable rather than assumed; a handed-back reply reports its character count,
  how many bubbles it was joined from, and the message it answered.
- **an opt-in page adapter, and a read-only preflight** — a destination may name
  a shipped page read instead of pasting one (`observe.adapter`, currently
  `gemini-dom` and `deepseek-dom`), and `-Mode preflight` binds the tab, runs that
  read once and reports counts, selector tiers and warnings without typing,
  sending or touching the store.
- **a limit card, read only where it can be trusted** — when a page answers a
  refused turn with an explicit limit card of its own, a destination can opt into
  a shipped classifier (`observe.quota`). It reads the newest answer only, this
  module then accepts the card only if that answer belongs to the request's own
  turn, and the outcome is either a recorded observation or a `quota_blocked`
  close with a status notice handed back to the requester — never a resend and
  never a fallback.

Two page shapes need one extra key each: `composer.selector` for a message box
with no accessible role or name at all, and `send.selector` for a page that only
sends through a button. Both are described in the trial's own document.

A config opts in with a `tracking` block; the raw one-shot then refuses that
file instead of quietly ignoring the block, and the tracked entry point refuses
a config without one.

```powershell
pwsh -NoProfile -File .\scripts\Relay-Tracked.ps1 -ConfigPath .\relay.tracked.json -Mode start -Destination Dot -BodyFile .\message.txt

# read-only: what that destination's page read actually returns, before any request
pwsh -NoProfile -File .\scripts\Relay-Tracked.ps1 -ConfigPath .\relay.tracked.json -Mode preflight -Destination Dot
```

Full contract, state machine, failure codes and the safe live trial procedure:
[docs/TRACKED-TRIAL.md](docs/TRACKED-TRIAL.md). The shipped example is
[templates/relay.tracked.example.json](templates/relay.tracked.example.json).

## Requirements

- Orca with bots (`orca bot list` works). Verified against Orca `1.4.304`.
- PowerShell 7+ (`pwsh`), verified against 7.7.1.
- An agent CLI available to Orca for the new bot; this template targets
  `codex`.
- One web chat tab per destination **already** open and already signed in
  inside an Orca browser tab. The relay inherits those sessions; it never
  performs a login.

## Quick start

```powershell
# 1. Propose a stock Codex bot; your owner accepts the card in chat.
orca bot create --offer --name "Relay" --purpose "Carries messages to one signed-in web chat tab and back." --agent codex

# 2. Give it this template as its SOUL (Orca owns AGENTS.md, CLAUDE.md, bot.json).
Copy-Item .\templates\SOUL.md "$HOME\.orca\bots\relay\SOUL.md"

# 3. Copy the example config and fill in your own values.
Copy-Item .\templates\relay.example.json .\relay.json

# 4. See which destinations the file currently offers. Types nothing.
pwsh -NoProfile -File .\scripts\Relay-OneShot.ps1 -ConfigPath .\relay.json -ListDestinations

# 5. Resolve only: names the destination, the tab, the message box and the reply
#    target, types nothing.
pwsh -NoProfile -File .\scripts\Relay-OneShot.ps1 -ConfigPath .\relay.json -BodyFile .\message.txt -Destination Dot

# 6. Forward once and relay the answer back.
pwsh -NoProfile -File .\scripts\Relay-OneShot.ps1 -ConfigPath .\relay.json -BodyFile .\message.txt -Destination Dot -Send -Source orchestration -MessageId <id>
```

Step-by-step detail, including how to fill in every config field and how to
add, change or remove a destination, is in [docs/HOWTO.md](docs/HOWTO.md).

## A configuration with several destinations

```json
{
  "worktree": "all",
  "targets": {
    "Dot": {
      "label": "the general web chat",
      "urlPrefix": "https://web-dot.example/chat/conversation-id",
      "composer": { "roleRegex": "^textbox$", "nameRegex": "Message Dot" },
      "reply":    { "expression": "(() => '...last answer as text...')()" }
    },
    "gpt": {
      "urlPrefix": "https://web-gpt.example/chat/conversation-id",
      "composer": { "roleRegex": "^textbox$", "nameRegex": "Message gpt" },
      "reply":    { "expression": "(() => '...last answer as text...')()" }
    }
  }
}
```

Everything here is a placeholder: `.example` hosts, generic names, no real
page ids, no real conversation URLs, no credentials. Each destination is
self-contained, because two different chats almost never share a composer name
or an answer selector.

The shipped [templates/relay.example.json](templates/relay.example.json) lists
the public example destinations used throughout the docs:

| destination | what it is | keep it separate from |
| --- | --- | --- |
| `Dot` | the general web chat the bot answers through | `gpt` |
| `gpt` | a second, independent web chat with its own tab and composer | `Dot` |
| `Muse网页` | the **Muse web chat page** in a browser tab | the Muse handoff route, which is a different mechanism this relay does not do |
| `Hark` | the Hark web chat page | — |
| `AGY` | the AGY web chat page | — |
| `Claude` | the Claude web chat page | — |
| `豆包` | the 豆包 web chat page | — |
| `DeepSeek` | the DeepSeek web chat page | — |

A destination is one chat target. It is never a mode of another destination and
never an alias for another route.

## Fail-closed rules

| situation | behaviour |
| --- | --- |
| a run names a destination that is not in the file | refused; the configured names are listed |
| a run names a shortened, longer or otherwise different form of a configured name | refused; names match whole, ignoring letter case only |
| the file lists several destinations and the run names none | refused; name exactly one |
| the file still carries both a `targets` map and a `dot` block | refused; the shape is ambiguous |
| a destination is removed from the file while a caller still names it | refused; never falls back to the remaining destination |
| a key was removed, renamed or misspelled inside a destination | refused; unknown keys are never ignored |
| the named destination's tab is not open | refused; other destinations' tabs are not considered |

## Backward compatibility

The original single-`dot` configuration keeps working unchanged: same file, same
fields, and `-Destination` may be omitted because there is only one
destination.

```json
{
  "worktree": "all",
  "dot":    { "urlPrefix": "https://web-dot.example/chat/conversation-id", "pageId": "", "worktreeId": "" },
  "composer": { "roleRegex": "^textbox$", "nameRegex": "Message Dot", "index": null },
  "send":     { "key": "Enter" },
  "reply":    { "expression": "(() => '...last answer as text...')()", "settleMs": 3000, "pollMs": 2000, "timeoutMs": 240000 }
}
```

That shape stays valid and is loaded as a single destination named `dot`. See
[templates/relay.single-dot.example.json](templates/relay.single-dot.example.json).
To grow it into a multi-destination file, move the `dot` block into `targets`
under the name you want and move `composer`, `send` and `reply` inside it; the
relay refuses a file that contains both shapes, so nothing is silently ignored
during the migration.

## Layout

```
scripts/Relay-OneShot.ps1   entry point; without -Send it only looks
scripts/DotRelay.psm1       destination, selection, settle and reply logic (testable)
scripts/Relay-Tracked.ps1   entry point for the opt-in tracked trial (start/tick/status/…)
scripts/Relay-Tracked.psm1  marker, local store, state machine and automation plan (testable)
scripts/Audit-Staged.ps1    pre-publish scan for secrets and real identifiers
templates/SOUL.md           portable behaviour contract for the bot
templates/relay.example.json            several destinations
templates/relay.single-dot.example.json one destination, the original shape
templates/relay.tracked.example.json    one destination, opt-in tracking
templates/page-text.js      page-side helper: a block or <br> is a line, text whitespace is not
templates/gemini-dom.read.js opt-in page read for a Gemini-style chat (tiered selectors)
templates/deepseek-dom.read.js opt-in page read for a DeepSeek-style chat (pairs replies by rendered turn)
templates/agy-quota.read.js  opt-in limit-card read, scoped to the newest answer
.github/workflows/tests.yml the offline suite plus audit, on every push and PR
tests/Run-Tests.ps1         offline suite, synthetic fixtures, no live sends
tests/Run-Tracked-Tests.ps1 offline suite for the tracked trial, same fixtures
tests/page-text.test.js     the boundary rule above, against a stand-in DOM
tests/gemini-dom.test.js    the adapter above, against a stand-in DOM
tests/deepseek-dom.test.js the reply-isolation rule above, against a stand-in DOM
tests/agy-quota.test.js     the limit-card rule above, against a stand-in DOM
tests/fixtures/             synthetic Orca JSON envelopes, configs and snapshots
docs/HOWTO.md               setup, daily use, and adding or removing a destination
docs/SAFETY.md              the invariants and every failure code
docs/CLI-CONTRACT.md        the Orca CLI surface this was validated against
docs/TROUBLESHOOTING.md     symptom to fix
docs/VALIDATION.md          what was run, on what versions
docs/TRACKED-TRIAL.md       the opt-in tracked trial: states, codes, live trial plan
```

## One relay, in order

1. Load the config, then resolve the named destination — exactly one, or stop.
2. `tab list` inside the configured scope, then keep only tabs whose URL starts
   with **that destination's** `urlPrefix`.
3. `tab show` that one page and re-assert the URL prefix.
4. `snapshot --interactive --compact` and resolve the message box by role and
   name (or an explicit `composer.index`).
5. Read the current last answer as a baseline, so only a **new** answer counts.
6. `fill --value-stdin` with the body, then `keypress` (or `click` a send
   button).
7. `get value` on the message box: if text is still there, the send is
   unconfirmed — stop, no resend.
8. Poll an `eval` expression until the new answer stops changing.
9. Write the answer to a file and reply with `--body-file` / `--text-file`, or
   print it for your own chat turn.

## Validation

The suites below are offline: synthetic fixtures, an injected fake invoker, no
live sends. A separate live pass ran all eight destinations end to end — one
send, the marker turn, scheduled collection, one receipt, one automation removed
— and is recorded, redacted, in [docs/VALIDATION.md](docs/VALIDATION.md).

```powershell
pwsh -NoProfile -File .\tests\Run-Tests.ps1 -IncludeAudit
pwsh -NoProfile -File .\tests\Run-Tracked-Tests.ps1
```

The suite covers the destination list itself: a destination added by editing the
file becomes usable, a destination removed from the file fails closed with no
fallback, and the single-`dot` shape still loads unchanged.

See [docs/VALIDATION.md](docs/VALIDATION.md) for the recorded run.

## 中文速览

这是一个极小的中转模板：让一个原生 Orca Codex Bot 把一条消息原样送进
**已经登录**的网页聊天标签，只发一次，然后把它回的话原样交回原请求方。

目标网页是配置，不是代码：`relay.json` 里 `targets` 下的每一个条目就是一个网
页目标（`Dot`、`gpt`、`Muse网页`、`Hark`、`AGY`、`Claude`、`豆包`、`DeepSeek`
等），随时可以增加、修改、删除，改完下一次运行就生效，不用改脚本。名字必须与配
置里的**完整名称**一致；名字不在表里、或已被删除，一律拒绝执行，绝不自动改用别
的目标。`gpt` 与 `Dot` 是两个独立目标，`Muse网页` 也不是 Muse 交接那条路。

它绝不自行动手完成消息里的要求，绝不在发送不确定时重发，也绝不猜标签——每个目
标只能精确匹配一个标签，匹配到 0 个或 2 个就停下报告。加 `-Send` 才会发，不加只
做解析；`-ListDestinations` 可以只列出当前配置了哪些目标。

另有一个**可选开启**的跟踪试验（`Relay-Tracked.ps1` + 配置里的 `tracking`
块，与上面的原样转发完全分离）：每条问题带一个一次性、不可预测的完成标记，本地
存一笔请求记录（请求身份、会话指纹、原提问会话、消息锚点、已收回复、投递状态，
进程重启后仍可续），同一会话同时只允许一笔在办请求；发送确认后只建**一个**临时
Orca 定时自动化（默认每分钟一次，带 precheck 兜底），确认交回原会话后才删除，绝
不建常驻调度器。发送不确定绝不重发，也不换目标。细节见
[docs/TRACKED-TRIAL.md](docs/TRACKED-TRIAL.md)。

## License

MIT. See [LICENSE](LICENSE).


