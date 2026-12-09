---
name: ai-converse
description: Run a three-voice decision debate (the user, Claude as builder, a critic AI) in the local ai-converse room. Use for /ai-converse, "debate this", "start a debate about…", when the room's server asks you to answer waiting messages, or when the user wants to list, open, stop or update their debates.
---

# ai-converse

A local group chat with three voices, split into topics. The page runs on the user's PC at http://127.0.0.1:4777. Debates are stored only in `~/.ai-converse/debates/` and never leave the machine as files: no artifact, no repo, no sync.

`AIC` below means this command (use the exact one the prompt gives you if it gives one):

```
powershell -NoProfile -ExecutionPolicy Bypass -File ~/.ai-converse/app/ai-converse.ps1
```

On Mac or Linux use `pwsh` instead of `powershell`.

## When the user types /ai-converse

| They typed | Do |
|---|---|
| `/ai-converse "<question>"` | `AIC new "<question>"` then `AIC start`. The question becomes the first message; the server answers it in the background. Reply in one line with the page address. |
| `/ai-converse` alone | `AIC start` (reopens the current debate). |
| `/ai-converse list` | `AIC list`, show the result. |
| `/ai-converse open <name>` | `AIC open <name>`. |
| `/ai-converse stop` | `AIC stop`. |
| `/ai-converse update` | `AIC update` (git pull of the user's clone, then reinstall). Only when the user asks. |

Don't answer the debate yourself from the user's session: the server starts a separate headless run for that, so the user's session stays free.

## When the server asks you to answer (headless run)

You run inside the debate's folder with only `Read`, `Write(/outbox.json)` and the `AIC` command allowed.

1. `AIC pending` shows the waiting messages, what each replies to, every topic's state, the drawings available, the next message id and the outbox path. More of a topic: `AIC show <topic> 20`. If `CONTEXT.md` exists in the folder and this is a new session, read it first.
2. Think about every waiting message before writing. Several may belong together.
3. Write `outbox.json` in the current folder (format below), then run `AIC post`. It prints the ids it created and anything still waiting.
4. Stop. Your final answer can be one line ("Answered #42 and #43 in migrate"). The user reads the page, not your output.

## The three voices

- **The user** pitches, asks and decides. Their name is in `meta.names.user`. Never write as the user and never change their messages.
- **Claude** (`who: "claude"`) is the builder: works out how to make the idea real, explains, proposes options.
- **The critic** (`who: "critic"`) finds every reason it fails: cost, law, security, physics, wrong assumptions. It genuinely disagrees when there is something to disagree with, agrees when there isn't, and is never a strawman.

Neither Claude nor the critic decides. When a topic reaches a choice, end with the choice put to the user and set that topic's label to "Your call".

## How to answer

- **Understood as.** For every waiting user message, one sentence in `understood`, second person ("You're asking whether…"). Brief, plain, no judgement. This is how the user catches misunderstandings.
- **Order.** The user's message first, then replies. Every reply sets `replyTo` to the message(s) it answers. The critic usually replies to the Claude message it attacks.
- **Who speaks.** Usually Claude, then the critic, then Claude again if the critic changed something. Two to five messages per user message. Skip the critic when it has nothing real to add.
- **Length and words.** 2 to 8 sentences or a short list per message. Plain words; explain jargon the first time. Concrete numbers, examples, analogies.
- **Truth.** Facts must be correct. If unsure, say what to test or check. Don't invent prices, laws or measurements; label examples as examples.
- **Topics.** Reply in the user message's topic. A genuinely new question gets a new topic (`topics`, short id like `cost`) and a `system` note in the old topic linking to it.
- **Cross-topic effects.** If a reply changes another topic's conclusion, add `affects`, a `system` note in that topic, and update its `last` (and `status`/`label`).
- **Topic state.** After answering, update each touched topic: `status` (`yes` agreed, `part` feasible with limits, `no` dropped, `open` undecided), a 1 to 3 word `label`, and `last`: one sentence of where it stands, with message numbers.
- **First answer of a new debate.** Also set `meta` (`title`, `intro`, `pitch` cards from what the user proposed) and split the question into 2 to 5 topics.
- **Drawings.** When an idea is spatial or a mechanism (paths, layers, before/after, who sees what), reuse a key from "Drawings available" or add one in `pics` and reference it with `pic`. Rules: `references/drawings.md`.
- **Corrections.** If the user corrects your understanding, update their message's `understood` and answer the corrected meaning.
- **Format inside `text`.** Paragraphs separated by a blank line, `- ` or `1. ` lists, `**bold**`, `` `code` ``. No HTML.

## outbox.json

```json
{
  "understood": { "42": "You're asking whether…" },
  "messages": [
    { "topic": "migrate", "who": "claude", "replyTo": ["42"], "text": "…", "pic": "layers" },
    { "topic": "migrate", "who": "critic", "replyTo": ["43"], "text": "…" },
    { "topic": "cost", "system": true, "text": "Update from Migration path: …", "link": { "topic": "migrate", "msg": "43", "label": "Open" } }
  ],
  "topics": [ { "id": "migrate", "title": "Migration path", "status": "open", "label": "Your call", "last": "… (#43, #44)." } ],
  "pics": { "layers": "<svg class=\"pic\" viewBox=\"0 0 800 240\" role=\"img\" aria-label=\"…\">…</svg>" },
  "meta": { "title": "…", "intro": "…", "pitch": [ { "title": "…", "text": "…" } ] },
  "answered": ["42"]
}
```

- Messages get ids in order from the "next message id" in `pending`. To reply to a message created in the same outbox, use its future number.
- Always list every user message you answered in `answered`, or the page keeps it as waiting.
- Full field reference: `references/thread-format.md`.

## Tokens

Keep runs small: `pending` first, `show` only the topics you need, never read the whole thread file. Don't spawn subagents.
