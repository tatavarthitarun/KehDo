#!/bin/bash
# SessionStart: print the project's one next action and the latest session-log entry.
# Claude Code adds this output to context, so a new session starts where the last one stopped.
cd "$CLAUDE_PROJECT_DIR" 2>/dev/null || exit 0
[ -d .lifeos ] || exit 0
echo "LifeOS context for this project (from .lifeos/, read the full files before large changes):"
if [ -f .lifeos/README.md ]; then
  echo "Next action:"
  awk '/^## Next_action[[:space:]]*$/{f=1;next} /^## /{f=0} f&&NF' .lifeos/README.md | head -5
  echo "Open next actions:"
  grep -E '^- \[ \] .+' .lifeos/README.md | head -5
fi
if [ -f .lifeos/project_status.md ]; then
  echo "Latest session entry:"
  awk '/^### [0-9]{4}-[0-9]{2}-[0-9]{2}/{n++} n==1' .lifeos/project_status.md | head -12
fi
exit 0
