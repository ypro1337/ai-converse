# ai-converse

A local group chat where **you**, **Claude** and a **critic AI** debate a decision, split into topics. You write in a page on your PC; a few seconds later Claude Code answers as the builder, and a critic voice pushes back. You decide.

- **One PowerShell script.** Nothing to install on Windows 10/11. Mac and Linux need [PowerShell 7](https://learn.microsoft.com/powershell/scripting/install/installing-powershell).
- **Your debates stay on your machine.** They are stored in `~/.ai-converse/debates/`, never in this repo, an artifact or a cloud sync. Claude reads them when it answers, like any Claude Code session.
- **Start from Claude Code** with `/ai-converse "your question"`.

![A debate: topics on the left, the thread with Claude's answer on the right](docs/screenshots/topic-thread.png)

| Overview | Light theme | Narrow window |
|---|---|---|
| ![Overview: title, the three voices and the pitch cards](docs/screenshots/overview.png) | ![Light theme of a topic](docs/screenshots/light.png) | ![Narrow window](docs/screenshots/narrow.png) |

The screenshots show the demo debate in [`demo/thread.json`](demo/thread.json), answered by a real Claude Code run.

## Install

Needs [Claude Code](https://code.claude.com/docs) installed and signed in, and git.

```powershell
git clone https://github.com/ypro1337/ai-converse.git
cd ai-converse
powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1
```

This copies the app to `~/.ai-converse/app` and the skill to `~/.claude/skills/ai-converse`. It never touches your debates. `-DryRun` shows what it would do; `-Uninstall` removes the app and skill and keeps your debates.

`-ExecutionPolicy Bypass` applies to that one command only. Your PowerShell policy is not changed.

## Use

In Claude Code:

| Type | What happens |
|---|---|
| `/ai-converse "Should I move to Postgres RLS?"` | Starts a new debate, opens the page, Claude answers. |
| `/ai-converse` | Reopens the current debate. |
| `/ai-converse list` | Lists your debates. |
| `/ai-converse open <name>` | Switches debate. |
| `/ai-converse stop` | Stops the local server. |
| `/ai-converse update` | Pulls this repo and reinstalls. |

In the page: pick a topic, tap **Reply** on up to 4 messages, write, press **Send** (or Ctrl+Enter). Send several; Claude starts 5 seconds after the last one and answers them all in one run. Each of your messages gets an **Understood as** line, so you can catch a misunderstanding early.

Without Claude Code's slash command, call the script directly:

```powershell
$aic = "$HOME\.ai-converse\app\ai-converse.ps1"
powershell -NoProfile -ExecutionPolicy Bypass -File $aic help
```

## How it works

```mermaid
flowchart LR
  P[Page in your browser] -- "POST /api/messages" --> S[ai-converse.ps1 serve<br/>127.0.0.1:4777]
  P -- "polls /api/status every 1.5 s" --> S
  S -- writes --> T[(debates/name/thread.json)]
  S -- "5 s after your last message" --> C[claude -p --resume]
  C -- "ai-converse.ps1 pending" --> S
  C -- "writes outbox.json, then ai-converse.ps1 post" --> S
```

- **One writer.** Only the server writes `thread.json` while it runs, so the page and Claude can't overwrite each other.
- **One loop, one thread.** The server uses a loopback `TcpListener` and checks requests, the 5-second timer and Claude's run in one loop. Claude runs as a separate process.
- **One Claude session per debate.** The first run saves its session id in the debate folder; later runs resume it. Delete `session.json` to start fresh, or set `AI_CONVERSE_RESUME=0`.
- **Narrow permissions.** Claude's headless run may only `Read`, write the debate's `outbox.json`, and run this script.

## Settings

| Variable | Default | What it does |
|---|---|---|
| `AI_CONVERSE_HOME` | `~/.ai-converse` | Where the app and debates live |
| `AI_CONVERSE_PORT` | `4777` | Port (always bound to 127.0.0.1) |
| `AI_CONVERSE_DEBOUNCE_MS` | `5000` | Wait after your last message before Claude starts |
| `AI_CONVERSE_RESUME` | `1` | `0` = fresh Claude session each run |
| `CLAUDE_BIN` | found on PATH | Path to the Claude Code CLI |

## Security

- The server listens on **127.0.0.1 only**. Nobody on your network can reach it.
- Requests with another site's `Origin` are refused, so a web page you visit can't post into your room. Requests with an unknown `Host` are refused (DNS rebinding).
- Request bodies are capped at 256 KB. Ids, topics, sizes and drawings are validated before anything is written.
- Text from the thread is escaped in the page. Drawings (SVG) and seeded `html` messages are trusted on purpose, because only you and Claude write the thread. Don't import threads from people you don't trust.
- `session.json` holds your Claude Code session id and stays in your home folder.

## Updating

Updates are manual on purpose: `/ai-converse update` (or `git pull` then `install.ps1`). Auto-pulling would mean running every future change to this repo without looking. If you install from someone else's fork, pin a release tag.

## Planned

- **Debate page on your phone**: reach your PC's page over the same Wi-Fi with an access code, or from anywhere over a private Tailscale network. Today, use Claude Code Remote Control to follow along from your phone.

## Development

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\run.ps1   # Windows PowerShell 5.1
pwsh -File ./tests/run.ps1                                            # PowerShell 7
```

The tests need no modules. They cover the thread rules, the JSON round trip, argument quoting, and a real server process with a fake Claude (Origin check, size cap, debounce, session resume, posting). CI runs them on Windows PowerShell 5.1, PowerShell 7 on Windows, and PowerShell 7 on Ubuntu.

## License

[MIT](LICENSE)
