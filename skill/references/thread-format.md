# thread.json format

Each debate lives in `~/.ai-converse/debates/<name>/thread.json`. The server (`ai-converse.ps1 serve`) is the only writer while it runs. Claude changes the thread through the debate's `outbox.json` + `ai-converse.ps1 post`; the page changes it through `POST /api/messages`.

```jsonc
{
  "version": 1,
  "meta": {
    "title": "Should my side project move to Postgres RLS?",
    "intro": "One thread, three voices…",
    "names": { "user": "You", "claude": "Claude", "critic": "Critic AI" },
    "pitch": [ { "title": "Tenant isolation", "text": "…" } ]          // cards under "The pitch"
  },
  "topics": [
    {
      "id": "migrate",                     // a-z, 0-9, hyphen; max 40
      "title": "Migration path",
      "summary": "One-line question this topic answers",
      "status": "open",                 // yes | part | no | open
      "label": "Your call",             // 1-3 words shown on the chip
      "last": "Where it stands, with message numbers (#41).",
      "fresh": false                    // true shows a "New" badge instead of the label
    }
  ],
  "messages": [
    {
      "id": "42",                       // numbers as strings, assigned by the server
      "topic": "migrate",
      "who": "user",                    // user | claude | critic
      "replyTo": ["41", "40"],          // up to 4 from the page, 6 from Claude
      "text": "Plain text with **bold**, `code`, - lists, 1. lists",
      "status": "waiting",              // user messages only: waiting | answered
      "understood": "You're asking whether…",   // user messages only, written by Claude
      "pic": "anchor",                  // optional key into "pics"
      "affects": [ { "topic": "cost", "label": "Updates: Cost" } ],
      "react": "You: 👍",             // optional small badge
      "pitch": true,                    // optional "Pitch" label (seeded messages)
      "ts": "2026-12-08T15:52:05.849Z"
    },
    {
      "id": "s7", "system": true, "topic": "cost",
      "text": "Update from Migration path: …",
      "link": { "topic": "migrate", "msg": "28", "label": "Open" },
      "ts": "…"
    }
  ],
  "pics": { "anchor": "<svg class=\"pic\" viewBox=\"0 0 800 240\" …>…</svg>" }
}
```

Messages seeded from the claude.ai version use `html` instead of `text`. Both render; new messages should use `text`.

## Outbox fields (outbox.json)

| Field | What it does |
|---|---|
| `messages` | Appended in order. `who` must be `claude` or `critic`, or `system: true` for a note. Unknown topics are skipped. |
| `understood` | `{ "<user message id>": "sentence" }` sets the "Understood as" line. |
| `answered` | User message ids to mark answered. |
| `topics` | Patch existing topics by `id`, or create a new one (needs `title`; starts with `fresh: true`). |
| `pics` | New drawings: key `a-z0-9-` (max 30), value an `<svg …>` string under 60 KB. |
| `meta` | `title`, `intro`, `pitch` cards (max 8). |

After a successful post the outbox is reset to `{}`.
