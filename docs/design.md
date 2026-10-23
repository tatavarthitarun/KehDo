# KehDo — design

KehDo is mostly invisible: a menu-bar icon and a pill. Its two windows (Welcome, Settings) should feel like part of macOS, not a web page.

## Tokens
| Role | Value | Use |
|---|---|---|
| Accent (saffron) | `#E8590C` | primary buttons, pill bars/dots, current-step ring, toggles |
| Ink | `#1F3A93` (text-on-window variant in dark mode `#7D9BFF`) | brand: app icon, welcome band, selected sidebar tab |
| OK | system green | permission granted, key saved |
| Needs action | system orange | missing permission or key |
| Text / background | system label + window background | everything else, so light and dark mode just work |

- Wordmark: "कह दो" in Kohinoor Devanagari (Bold in the icon/menu-bar glyph, Semibold in the welcome band); ships with macOS. Everything else is the system font.
- Type: system font. Window titles 20 pt semibold, section headers 13 pt semibold, body 13 pt, hints 11 pt secondary.
- Spacing: 8 / 12 / 20 pt. Corner radius 10 pt for grouped boxes.
- Windows: fixed width 520 pt, no resize, centred.

## Principles
1. One clear next action per screen: the first unfinished step is the only highlighted button.
2. Status, not instructions: show a green tick or an orange dot with a button that fixes it, instead of paragraphs.
3. Honest about data: say plainly that audio goes to Groq and nothing is stored.

## Avoid
Cards inside cards, step-number badges, all-caps labels, emoji as icons (use SF Symbols), any custom font except the Devanagari wordmark.

## Decisions (2026-10-24)
Picked from `docs/design-options.html`: **L1** logo (ink squircle, white क, three saffron bars; menu-bar idle icon is a template क), **P3** quiet orb pill (44pt circle, bars while listening, bouncing dots while thinking, widens only to say "Pasted" or an error), **W2** welcome (ink band + plain checklist with hairlines).
