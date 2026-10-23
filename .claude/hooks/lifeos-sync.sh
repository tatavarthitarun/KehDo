#!/bin/bash
# Stop: if the repo changed today and the LifeOS session log has no entry for today,
# ask Claude to write one before it finishes. Asks once per stop, never loops.
input=$(cat)
[ "$(echo "$input" | jq -r '.stop_hook_active // false' 2>/dev/null)" = "true" ] && exit 0
cd "$CLAUDE_PROJECT_DIR" 2>/dev/null || exit 0
log=".lifeos/project_status.md"
[ -f "$log" ] || exit 0
today=$(date +%Y-%m-%d)
grep -q "^### $today" "$log" && exit 0
changed=$(git status --porcelain 2>/dev/null | head -1)
commits=$(git log --since="$today 00:00" --oneline 2>/dev/null | head -1)
[ -z "$changed$commits" ] && exit 0
echo "This repo changed today but $log has no '### $today' entry. Add a 2-3 line entry at the top of Session_log (what was done, next steps), update Latest_update, and tick finished Next_actions in .lifeos/README.md. Then finish." >&2
exit 2
