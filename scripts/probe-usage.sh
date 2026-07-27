#!/bin/bash
# Probe the (undocumented) OAuth usage endpoint Claude Code's /usage command uses.
# Re-run whenever the response shape seems to have changed, then update
# Tests/ClaudeMeterTests/Fixtures/usage-response.json (sanitized) to re-pin the schema.
set -euo pipefail

CREDS=$(security find-generic-password -s "Claude Code-credentials" -w)
TOKEN=$(printf '%s' "$CREDS" | python3 -c "import sys, json; print(json.load(sys.stdin)['claudeAiOauth']['accessToken'])")

curl -sS --max-time 15 https://api.anthropic.com/api/oauth/usage \
	-H "Authorization: Bearer $TOKEN" \
	-H "anthropic-beta: oauth-2025-04-20" \
	-H "Content-Type: application/json" | python3 -m json.tool
