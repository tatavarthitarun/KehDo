#!/bin/bash
# PostToolUse (Write|Edit): format the file Claude just touched, if a formatter is installed.
# Never blocks: a missing formatter or a formatting error must not stop the session.
f=$(jq -r '.tool_input.file_path // empty' 2>/dev/null)
[ -f "$f" ] || exit 0
has() { command -v "$1" >/dev/null 2>&1; }
case "$f" in
  *.py)                  has ruff && ruff format -q "$f" ;;
  *.kt|*.kts)            has ktlint && ktlint -F "$f" ;;
  *.swift)               has swiftformat && swiftformat -q "$f" ;;
  *.ts|*.tsx|*.js|*.jsx|*.mjs|*.css|*.json)
                         [ -x "$CLAUDE_PROJECT_DIR/node_modules/.bin/prettier" ] &&
                           "$CLAUDE_PROJECT_DIR/node_modules/.bin/prettier" --write --log-level silent "$f" ;;
esac >/dev/null 2>&1
exit 0
