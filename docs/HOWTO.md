# How to set up and use a relay bot

This walks through one complete setup on a machine that already runs Orca with
bots, then through the daily one-shot flow, and then through the part that
matters most: adding, changing and removing web destinations. Everything here is
local: no account is created, nothing is published, and no credentials are
handled.

## 0. Before you start

Check three facts, in this order:

```powershell
orca --version                                  # expects 1.4.x
orca bot list --json                           # bots work on this machine
orca tab list --worktree all --json            # your signed-in chat tabs are visible
```

Every tab you plan to use as a destination must already be signed in. This
template deliberately contains no login flow: if a page asks for a sign-in, that
is a stop condition, not a step to automate.

## 1. Create the bot

Propose a stock Codex bot from a chat; Orca shows your owner a card and creates
nothing until it is accepted.

```powershell
orca bot create --offer --name "Relay" --purpose "Carries one message to one signed-in web chat tab and carries the answer back." --agent codex
```

`--agent codex` is what makes it a stock Orca Codex bot. Your owner can change
the model or effort on the card before accepting.

## 2. Install the behaviour contract

Copy the template over the new bot's `SOUL.md`:

```powershell
Copy-Item .\templates\SOUL.md "$HOME\.orca\bots\relay\SOUL.md"
```

Leave `AGENTS.md`, `CLAUDE.md` and `bot.json` alone — Orca writes those and
rewrites any edits. Store anything extra in `MEMORY.md` or `memory/`.

## 3. Pick the config shape

Two shapes are supported, and a file must use exactly one of them.

**One destination** — the original shape, unchanged:

```json
{
  "worktree": "all",
  "dot": { "urlPrefix": "https://web-dot.example/chat/conversation-id", "pageId": "", "worktreeId": "" },
  "composer": { "roleRegex": "^textbox$", "nameRegex": "Message Dot", "index": null },
  "send": { "key": "Enter" },
  "reply": { "expression": "(() => '...last answer as text...')()", "settleMs": 3000, "pollMs": 2000, "timeoutMs": 240000 }
}
```

That file loads as a single destination named `dot`, and `-Destination` may be
omitted. See `templates/relay.single-dot.example.json`.

**Several destinations** — everything a destination needs lives inside its own
entry:

```json
{
  "worktree": "all",
  "targets": {
    "Dot": { "urlPrefix": "...", "composer": { }, "send": { }, "reply": { } },
    "gpt": { "urlPrefix": "...", "composer": { }, "reply": { } }
  }
}
```

See `templates/relay.example.json`. A file that carries both `dot` and `targets`
is refused (`RLY113`) rather than guessed at, so a half-finished migration
cannot run.

To migrate an existing single-destination file: rename the `dot` block to your
chosen destination name, put it under `targets`, and move `composer`, `send` and
`reply` inside it. Then delete the old top-level blocks.

## 4. Add a destination

A destination is one already-open, already-signed-in chat tab, named by you:
`Dot`, `gpt`, `Muse网页`, `Hark`, `AGY`, `Claude`, `豆包`, `DeepSeek`, or any
name you like. Keep unrelated chats apart: `gpt` is its own tab, not a mode of
`Dot`; `Muse网页` is the Muse web chat page, not the Muse handoff route.

`dot-relay`-era file names still work, since `-ConfigPath` takes any path; the
`relay.json` name is only the example.

Steps:

1. List tabs across every worktree, because the signed-in chat often lives in a
   different worktree from the bot's own folder:

   ```powershell
   orca tab list --worktree all --json
   ```

   Each tab carries `browserPageId`, `url`, `title`, `worktreeId` and
   `profileId`.

2. Add one entry under `targets`, using that tab's values:

   | field | from | why |
   | --- | --- | --- |
   | the entry name | you | the exact name callers will use |
   | `urlPrefix` | the tab's `url`, cut before any conversation-specific tail | cheap, stable filter |
   | `pageId` | the tab's `browserPageId` | pins one tab even when several match |
   | `worktreeId` | the tab's `worktreeId` | keeps another worktree's tab out of reach |
   | `label` | you | optional human description, never used for matching |

3. Teach that destination its own composer and answer expression (steps 5 and 6
   below). Two chats almost never share these, which is why they are not shared
   in the file.

4. Confirm it is live:

   ```powershell
   pwsh -NoProfile -File .\scripts\Relay-OneShot.ps1 -ConfigPath .\relay.json -ListDestinations
   pwsh -NoProfile -File .\scripts\Relay-OneShot.ps1 -ConfigPath .\relay.json -BodyFile .\message.txt -Destination gpt
   ```

No code changes, no reinstall, no restart: the file is re-read on every run.

Set `worktree` to `all` to search every worktree, or to a specific selector to
search only that one. Selection is strict on purpose: one surviving tab or an
error. If you leave `pageId` empty and two tabs match a destination's prefix,
the relay refuses and names both.

## 5. Teach a destination the message box

Snapshot the pinned tab and read the ref map:

```powershell
orca snapshot --page <browserPageId> --interactive --compact --json
```

The `result.refs` map gives each element a `role` and a `name`. Find the
composer, then describe it inside that destination:

```json
"composer": { "roleRegex": "^textbox$", "nameRegex": "Message", "index": null }
```

Rules:

- `roleRegex` and `nameRegex` are matched against the snapshot's `role` and
  `name`, as regular expressions.
- If two elements match, the relay refuses and prints both. Set `index` to the
  zero-based position among the matches to choose deliberately.
- If a chat has no accessible name on its composer, use a broader `nameRegex`
  (or an empty string to accept any name) plus an explicit `index`.
- Some pages expose the message box as a bare `contenteditable` div with no
  role and no name at all, so no snapshot ref can ever match it. Name the
  element directly instead, and the snapshot is skipped for that destination:

  ```json
  "composer": { "selector": "div.tiptap.ProseMirror[contenteditable=\"true\"]" }
  ```

  A `selector` wins over `roleRegex`/`nameRegex`. It is passed to the browser as
  a whole CSS or `xpath=` selector, so it must match exactly one element.
- The submit step has the same escape hatch. By default the relay presses
  `send.key` (usually Enter); a destination whose page only sends through a
  button can name it:

  ```json
  "send": { "selector": "[data-testid=\"send-button\"]" }
  ```

  `send.selector` is clicked instead of pressing a key; `send.ref` still works
  for a snapshot ref, but a selector survives a re-snapshot.

## 6. Teach a destination where the answer appears

`reply.expression` is a page-context expression that returns the text of the
**last** answer as a string. It must be plain data extraction — no clicks, no
network calls, nothing that acts on the page.

A shape that works on many assistant-style chat pages:

```js
(() => {
  const nodes = document.querySelectorAll('[data-message-author-role="assistant"]');
  if (!nodes.length) return '';
  return nodes[nodes.length - 1].innerText;
})()
```

Adapt the selector to your page. Test it by hand before wiring it up:

```powershell
orca eval --page <browserPageId> --expression "<your expression>" --json
```

The relay compares this value before the send with the value after it, so a
stale answer in the transcript can never be mistaken for the new one.

Timing fields, all optional and per destination:

| field | default | meaning |
| --- | --- | --- |
| `reply.settleMs` | 3000 | the answer must stay unchanged this long to count as finished |
| `reply.pollMs` | 2000 | how often to re-read the page |
| `reply.timeoutMs` | 240000 | give up after this long |

## 7. Change a destination at any time

Edit that destination's entry and nothing else. Typical changes:

| change | edit |
| --- | --- |
| the tab was re-opened, so its page id is new | `pageId` |
| the site moved the conversation to a new URL | `urlPrefix` |
| the page redesigned its composer | `composer.nameRegex`, `composer.index` |
| the answer is rendered somewhere else now | `reply.expression` |
| sends stopped registering | `send.key`, or `send.ref` for a send button |
| the chat got slower | `reply.settleMs`, `reply.timeoutMs` |

Then resolve before sending, because the old tab may no longer be the one you
think:

```powershell
pwsh -NoProfile -File .\scripts\Relay-OneShot.ps1 -ConfigPath .\relay.json -BodyFile .\message.txt -Destination gpt
```

## 8. Remove a destination

Delete its entry from `targets`, and nothing else. From then on:

- `-ListDestinations` no longer lists it;
- a run that still names it is refused with `RLY110`, listing what is still
  configured;
- nothing falls back to another destination, and no tab of another destination
  is read or typed into.

Removal is therefore safe: the worst outcome is a refusal, never a message in
the wrong chat.

## 9. What happens when the name does not match

Names match whole, ignoring letter case only. Nothing else is close enough.

| run says | configured | result |
| --- | --- | --- |
| `-Destination gpt` | `gpt` | runs |
| `-Destination GPT` | `gpt` | runs (letter case only) |
| `-Destination gp` | `gpt` | `RLY110`, not configured |
| `-Destination gpt2` | `gpt` | `RLY110`, not configured |
| `-Destination "Muse网页 chat"` | `Muse网页` | `RLY110`, not configured |
| `-Destination muse网页` | `Muse网页` | runs (letter case only) |
| nothing | `Dot`, `gpt` | `RLY112`, name exactly one |
| nothing | only `dot` | runs, the single destination |

## 10. Resolve before you send

Put the message body in a file, one file per message, and run without `-Send`:

```powershell
pwsh -NoProfile -File .\scripts\Relay-OneShot.ps1 -ConfigPath .\relay.json -BodyFile .\message.txt -Destination Dot
```

It prints the destination, the selected page, the composer ref, the reply
target, and the exact command sequence it would run — and types nothing. Run
this whenever the machine, the tab, the page, or the destination list has
changed.

## 11. Send once

```powershell
pwsh -NoProfile -File .\scripts\Relay-OneShot.ps1 -ConfigPath .\relay.json -BodyFile .\message.txt -Destination Dot -Send
```

Where the answer goes is decided by `-Source`:

| situation | flags |
| --- | --- |
| an Orchestration message asked for this | `-Source orchestration -MessageId <that message id>` |
| a thread or issue woke the run | `-Source bot-thread` |
| a person is talking to the bot in its chat | `-Source stdout` |

`-Source orchestration` answers the original message with
`orca orchestration reply --id <id> --body-file <file>`, so the requester is the
one who gets it. `-Source bot-thread` uses `orca bot reply --text-file`.
`-Source stdout` sends no mail at all and prints the answer for the bot's own
turn, which is how a relay bot answers the person who is chatting with it.

Useful extras: `-ReplyPath .\reply.txt` keeps the answer at a known path,
`-From <handle>` sets the caller handle on the reply, `-Json` prints the whole
result as JSON.

## 12. Confirm what happened

Exit codes are the transport status:

| code | meaning |
| --- | --- |
| 0 | answer relayed |
| 2 | config, destination or selection problem; nothing was typed |
| 3 | send unconfirmed; nothing was resent and nothing relayed |
| 4 | no settled answer (timeout, empty, or still changing); nothing relayed |

The bot's own rule is the same one this script enforces: report the transport
status and stop. Never re-send, never summarise, never guess, never move the
message to another destination.

## 13. Daily use as a bot

A reasonable bot loop, in the bot's own words:

1. Read the message body it was asked to forward, and the destination it was
   asked to use.
2. Write the body verbatim to `message.txt`.
3. Run the resolve form for that destination; if it fails, report the transport
   status and stop.
4. Run the `-Send` form with the `-Source` that matches who asked.
5. If the exit code is 0 and `-Source stdout`, its reply to the person is
   exactly the answer text.

If no destination was named and several exist, ask which one and stop. Do not
choose by guessing, and do not edit `relay.json` to make a name fit.

## Notes that save time

- `fill --value-stdin` drops one trailing newline. Do not rely on a trailing
  blank line surviving.
- Pass the body as a file (`-BodyFile`) rather than `-Body`; a file needs no
  quoting and keeps multi-line text byte-exact.
- One file, one message. Never put two requests in one body: the chat sees one
  message and answers once.
- `-ListDestinations` is the cheapest sanity check after any config edit: it
  reads the file and touches no page.
