# KehDo — design

KehDo is mostly invisible: a menu-bar icon and a pill. Its two windows (Welcome, Settings) should feel like part of macOS, not a web page.

## Tokens
| Role | Value | Use |
|---|---|---|
| Accent | `#E8590C` (chai orange) | primary buttons, the pill dot, step numbers |
| OK | system green | permission granted, key saved |
| Needs action | system orange | missing permission or key |
| Text / background | system label + window background | everything else, so light and dark mode just work |

- Type: system font only. Window titles 20 pt semibold, section headers 13 pt semibold, body 13 pt, hints 11 pt secondary.
- Spacing: 8 / 12 / 20 pt. Corner radius 10 pt for grouped boxes.
- Windows: fixed width 520 pt, no resize, centred.

## Principles
1. One clear next action per screen: the first unfinished step is the only highlighted button.
2. Status, not instructions: show a green tick or an orange dot with a button that fixes it, instead of paragraphs.
3. Honest about data: say plainly that audio goes to Groq and nothing is stored.

## Avoid
Gradients, cards inside cards, all-caps labels, emoji as icons (use SF Symbols), custom fonts.
