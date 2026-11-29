#!/usr/bin/env bash
#
# validate.sh — gate the agent package before it is pinned in ethpandaops/redpandabot.
#
# The redpandabot reviewer container fetches this repo at a pinned commit
# (AGENTS_REF) on every run and loads `agents/<role>/{agent.json,prompt.md}`
# plus `toolsets.json`. This script validates the exact contract the runtime
# expects, using only bash + jq.
#
# Exit 0 = package is consumable; exit 1 = at least one error (all reported).

set -uo pipefail

cd "$(dirname "$0")/.."

# Accepted thinking levels, APIs, and API key env vars (mirrors redpandabot config.ts).
ALLOWED_THINKING=("off" "minimal" "low" "medium" "high" "xhigh")
ALLOWED_APIS=("anthropic-messages" "openai-completions")
ALLOWED_API_KEY_ENVS=("MODEL_API_KEY" "LITELLM_API_KEY" "FINALIZE_API_KEY")

errors=0
err() { echo "  ✗ $*"; errors=$((errors + 1)); }
ok()  { echo "  ✓ $*"; }

command -v jq >/dev/null || { echo "FATAL: jq is required"; exit 2; }

# ---- toolsets.json --------------------------------------------------------
echo "toolsets.json"
if ! jq empty toolsets.json 2>/dev/null; then
  err "invalid JSON"
  echo "FAILED ($errors error(s))"; exit 1
fi

mapfile -t TOOLSETS < <(jq -r '.toolsets | keys[]' toolsets.json)
if [ "${#TOOLSETS[@]}" -eq 0 ]; then
  err "no toolsets defined"
fi

# Every `includes` target must be a defined toolset (no dangling refs).
for ts in "${TOOLSETS[@]}"; do
  while IFS= read -r inc; do
    [ -z "$inc" ] && continue
    if ! printf '%s\n' "${TOOLSETS[@]}" | grep -qxF "$inc"; then
      err "toolset '$ts' includes undefined toolset '$inc'"
    fi
  done < <(jq -r --arg t "$ts" '.toolsets[$t].includes // [] | .[]' toolsets.json)
done

# Resolve a toolset to a flat tool list (same recursion the consumer does);
# also surfaces include cycles via a visited guard.
resolve_toolset() {
  local ts="$1"; shift
  local seen="$1"
  case ",$seen," in *",$ts,"*) echo "__CYCLE__:$ts"; return 1;; esac
  seen="$seen,$ts"
  jq -r --arg t "$ts" '.toolsets[$t].tools // [] | .[]' toolsets.json
  local inc
  while IFS= read -r inc; do
    [ -z "$inc" ] && continue
    resolve_toolset "$inc" "$seen" || return 1
  done < <(jq -r --arg t "$ts" '.toolsets[$t].includes // [] | .[]' toolsets.json)
}

for ts in "${TOOLSETS[@]}"; do
  resolved="$(resolve_toolset "$ts" "")"
  if printf '%s' "$resolved" | grep -q '__CYCLE__'; then
    err "toolset '$ts' has a circular include"
  fi
done
[ "$errors" -eq 0 ] && ok "${#TOOLSETS[@]} toolset(s) resolve cleanly"

# ---- agents/*/agent.json --------------------------------------------------
shopt -s nullglob
agent_count=0
for agent in agents/*/agent.json; do
  agent_count=$((agent_count + 1))
  dir="$(dirname "$agent")"
  role_dir="$(basename "$dir")"
  before_errors="$errors"
  echo "$agent"

  if ! jq empty "$agent" 2>/dev/null; then
    err "invalid JSON"
    continue
  fi

  # Required fields the consumer reads.
  for field in name model provider base_url thinking prompt; do
    val="$(jq -r --arg f "$field" '.[$f] // empty' "$agent")"
    [ -z "$val" ] && err "missing required field '$field'"
  done

  # Directory name should match agent name.
  name="$(jq -r '.name // empty' "$agent")"
  if [ -n "$name" ] && [ "$name" != "$role_dir" ]; then
    err "name '$name' does not match directory '$role_dir'"
  fi

  # base_url must be HTTPS.
  base_url="$(jq -r '.base_url // empty' "$agent")"
  if [ -n "$base_url" ] && [[ ! "$base_url" =~ ^https:// ]]; then
    err "base_url '$base_url' must start with https://"
  fi

  # api ∈ redpandabot's supported wire protocols.
  api="$(jq -r '.api // empty' "$agent")"
  if [ -n "$api" ] && ! printf '%s\n' "${ALLOWED_APIS[@]}" | grep -qxF "$api"; then
    err "api '$api' is not supported (allowed: ${ALLOWED_APIS[*]})"
  fi

  # api_key_env ∈ redpandabot's allowlisted secret env vars.
  api_key_env="$(jq -r '.api_key_env // empty' "$agent")"
  if [ -n "$api_key_env" ] && ! printf '%s\n' "${ALLOWED_API_KEY_ENVS[@]}" | grep -qxF "$api_key_env"; then
    err "api_key_env '$api_key_env' is not allowed (allowed: ${ALLOWED_API_KEY_ENVS[*]})"
  fi

  # thinking ∈ accepted set.
  thinking="$(jq -r '.thinking // empty' "$agent")"
  if [ -n "$thinking" ] && ! printf '%s\n' "${ALLOWED_THINKING[@]}" | grep -qxF "$thinking"; then
    err "thinking '$thinking' is not valid (allowed: ${ALLOWED_THINKING[*]})"
  fi

  # prompt file must exist, relative to the agent dir.
  prompt="$(jq -r '.prompt // empty' "$agent")"
  if [ -n "$prompt" ] && [ ! -f "$dir/$prompt" ]; then
    err "prompt file '$prompt' not found in $dir"
  fi

  # capabilities.toolset must reference a defined toolset.
  toolset="$(jq -r '.capabilities.toolset // empty' "$agent")"
  if [ -z "$toolset" ]; then
    err "missing capabilities.toolset"
  elif ! printf '%s\n' "${TOOLSETS[@]}" | grep -qxF "$toolset"; then
    err "capabilities.toolset '$toolset' is not defined in toolsets.json"
  fi

  # env.required must be an array of non-empty strings.
  if ! jq -e '.env.required | type == "array"' "$agent" >/dev/null 2>&1; then
    err "env.required must be an array"
  else
    while IFS= read -r v; do
      [ -z "$v" ] && err "env.required contains an empty entry"
    done < <(jq -r '.env.required[]?' "$agent")
  fi

  [ "$errors" -eq "$before_errors" ] && ok "valid"
done

if [ "$agent_count" -eq 0 ]; then
  err "no agents/*/agent.json files found"
fi

echo
if [ "$errors" -gt 0 ]; then
  echo "FAILED ($errors error(s))"
  exit 1
fi
echo "OK — $agent_count agent(s) validated"
