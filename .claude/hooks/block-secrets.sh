#!/bin/bash
# PreToolUse (Bash): refuse a `git commit` whose staged changes look like they hold a secret.
# Exit 2 blocks the command and shows the message to Claude.
cmd=$(jq -r '.tool_input.command // empty' 2>/dev/null)
echo "$cmd" | grep -qE '(^|[;&|[:space:]])git[[:space:]]+([^;&|]*[[:space:]])?commit' || exit 0
cd "$CLAUDE_PROJECT_DIR" 2>/dev/null || exit 0

if command -v gitleaks >/dev/null 2>&1; then
  gitleaks protect --staged --no-banner --redact >/dev/null 2>&1 && exit 0
  echo "Blocked: gitleaks found a secret in the staged changes. Unstage it, move it to an ignored .env file, then commit." >&2
  exit 2
fi

names=$(git diff --cached --name-only | grep -E '(^|/)(\.env(\..*)?|.*\.(pem|p12|jks|keystore)|token\.json|credentials\.json|google-services\.json|local\.properties)$' | grep -v -E '\.env\.(example|sample|template)$')
added=$(git diff --cached -U0 | grep -E '^\+[^+]')
lines=$({
  echo "$added" | grep -E 'AKIA[0-9A-Z]{16}|-----BEGIN [A-Z ]*PRIVATE KEY-----|sk-[A-Za-z0-9_-]{20,}|gh[pousr]_[A-Za-z0-9]{30,}|AIza[0-9A-Za-z_-]{35}'
  echo "$added" | grep -iE '(api[_-]?key|secret|token|passw(or)?d)["'"'"']?[[:space:]]*[:=][[:space:]]*["'"'"'][^"'"'"'[:space:]]{12,}["'"'"']'
} | sort -u | cut -c1-80)
[ -z "$names$lines" ] && exit 0
{
  echo "Blocked: the staged changes look like they contain a secret."
  [ -n "$names" ] && echo "Files that should not be committed:" && echo "$names"
  [ -n "$lines" ] && echo "Suspicious lines (first 80 chars):" && echo "$lines"
  echo "Unstage them, keep the value in an ignored .env file, then commit. If this is a false positive, tell the user and let them commit."
} >&2
exit 2
