# Drawings

Add a drawing when the idea is spatial or a mechanism: roads and exits, layers of a packet, who sees which address, before/after, cost levels. Skip it for opinions or lists.

## Rules

- One `<svg>` per key, starting exactly like this:
  `<svg class="pic" viewBox="0 0 800 H" role="img" aria-label="What the drawing shows, in one sentence">`
  Width is always 800; pick the height to fit (usually 180–330).
- Picture-book style: few simple shapes, the subject drawn as itself (a house, a road, an envelope), not boxes and arrows.
- Reuse the page's symbols with `<use href="#house" x y width height/>`. Available: `#house` (80×72), `#castle` (100×92, the game server), `#relay` (60×80, a relay/forwarding box), `#env` (20×14, a letter/packet), `#door` (40×60).
- Text: `<text>` with `class="sm"` for small grey captions, no class for bold 15 px labels. Every label sits in clear space, never on a line or shape.
- Colours: `#ff5a3c` trouble/jam, `#1fa968` good/clear road, `#7b5cff` Claude/relay/tunnel, `#ffc83d` highlight. Neutral shapes use `var(--wall)` fill, `var(--ink)` stroke, `var(--road)` for road bands, `var(--line)` for dividers, so dark mode works.
- No scripts, no external images, no fonts. Keep it under 60 KB.

## Existing keys

Each debate has its own drawings in `thread.json` → `pics`. `pending` lists the keys available in the current debate; reuse one before drawing a new one.
