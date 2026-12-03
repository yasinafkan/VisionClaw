#!/usr/bin/env bash
set -Eeuo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
GATEWAY_DIR="$ROOT_DIR/gateway"
AGENT_DIR="$ROOT_DIR/agent"
GATEWAY_ENV="$GATEWAY_DIR/.env"
AGENT_VENV="$AGENT_DIR/.venv"
GEMINI_KEY_FILE="$AGENT_DIR/.google-api-key"
STATE_DIR="$ROOT_DIR/.local/visionclaw"
GATEWAY_PID_FILE="$STATE_DIR/gateway.pid"
AGENT_PID_FILE="$STATE_DIR/agent.pid"
GATEWAY_LOG="$STATE_DIR/gateway.log"
AGENT_LOG="$STATE_DIR/agent.log"
replace_gemini_key=false

case "${1:-}" in
  ""|start) ;;
  --replace-gemini-key) replace_gemini_key=true ;;
  *)
    printf 'Usage: ./start.sh [--replace-gemini-key]\n' >&2
    exit 2
    ;;
esac

umask 077
mkdir -p "$STATE_DIR"

is_google_api_key() {
  [[ "$1" =~ ^AIza[0-9A-Za-z_-]{30,}$ || "$1" =~ ^AQ\.[^[:space:]]+$ ]]
}

if [[ ! -f "$GATEWAY_ENV" ]]; then
  printf 'Missing %s; restore the saved Gateway configuration first.\n' "$GATEWAY_ENV" >&2
  exit 1
fi

backend_enabled="$(
  awk -F= '/^AGENT_BACKEND_ENABLED=/{value=$2; gsub(/["\047]/, "", value); print value; found=1; exit} END{if (!found) print "unset"}' \
    "$GATEWAY_ENV"
)"
if [[ "$backend_enabled" != "false" ]]; then
  printf 'Refusing to start: set AGENT_BACKEND_ENABLED=false in gateway/.env to avoid paid agent calls.\n' >&2
  exit 1
fi

for name in LIVEKIT_URL LIVEKIT_API_KEY LIVEKIT_API_SECRET GATEWAY_SERVICE_TOKEN GATEWAY_TOKENS; do
  if ! grep -q "^${name}=" "$GATEWAY_ENV"; then
    printf 'Missing %s in gateway/.env.\n' "$name" >&2
    exit 1
  fi
done

if ! curl -fsS --max-time 2 http://127.0.0.1:8788/health >/dev/null 2>&1; then
  if [[ ! -x "$GATEWAY_DIR/node_modules/.bin/tsx" ]]; then
    printf 'Installing Gateway dependencies (only needed once)...\n'
    npm --prefix "$GATEWAY_DIR" ci
  fi
  nohup npm --prefix "$GATEWAY_DIR" start >>"$GATEWAY_LOG" 2>&1 </dev/null &
  printf '%s\n' "$!" >"$GATEWAY_PID_FILE"

  ready=false
  for _ in {1..30}; do
    if curl -fsS --max-time 2 http://127.0.0.1:8788/health >/dev/null 2>&1; then
      ready=true
      break
    fi
    sleep 1
  done
  if [[ "$ready" != true ]]; then
    printf 'Gateway did not become healthy; inspect %s.\n' "$GATEWAY_LOG" >&2
    exit 1
  fi
  printf 'Gateway started.\n'
else
  printf 'Gateway already healthy on port 8788.\n'
fi

if [[ -n "${CODESPACE_NAME:-}" ]]; then
  if ! command -v gh >/dev/null 2>&1; then
    printf 'GitHub CLI is unavailable; could not verify public port visibility.\n' >&2
    exit 1
  fi
  public=false
  for _ in {1..15}; do
    if gh codespace ports visibility 8788:public -c "$CODESPACE_NAME" >/dev/null 2>&1; then
      visibility="$(gh codespace ports -c "$CODESPACE_NAME" --json sourcePort,visibility \
        --jq 'map(select(.sourcePort == 8788))[0].visibility' 2>/dev/null || true)"
      if [[ "$visibility" == "public" ]]; then
        public=true
        break
      fi
    fi
    sleep 1
  done
  if [[ "$public" != true ]]; then
    printf 'Could not verify that Codespaces port 8788 is Public.\n' >&2
    exit 1
  fi
  printf 'Codespaces port 8788 is Public.\n'
fi

if [[ -L "$GEMINI_KEY_FILE" ]]; then
  printf 'Refusing to read a symlink at %s.\n' "$GEMINI_KEY_FILE" >&2
  exit 1
fi

key_prompt_required="$replace_gemini_key"
if [[ -s "$GEMINI_KEY_FILE" && "$replace_gemini_key" != true ]]; then
  saved_gemini_key="$(<"$GEMINI_KEY_FILE")"
  if ! is_google_api_key "$saved_gemini_key"; then
    printf 'Saved Gemini key does not match the expected Google API key format.\n' >&2
    key_prompt_required=true
  fi
  unset saved_gemini_key
fi

key_was_replaced=false
if [[ ! -s "$GEMINI_KEY_FILE" || "$key_prompt_required" == true ]]; then
  if [[ ! -t 0 ]]; then
    printf 'Run ./start.sh --replace-gemini-key from a terminal to enter a valid key securely.\n' >&2
    exit 1
  fi
  printf 'Gemini API key (input hidden; stored locally, not in Git): '
  IFS= read -r -s gemini_key
  printf '\n'
  if ! is_google_api_key "$gemini_key"; then
    unset gemini_key
    printf 'Expected a legacy AIza or AQ. Google API key; the value was not saved.\n' >&2
    exit 1
  fi
  temporary_key_file="$(mktemp "$AGENT_DIR/.google-api-key.XXXXXX")"
  printf '%s' "$gemini_key" >"$temporary_key_file"
  chmod 600 "$temporary_key_file"
  mv -f "$temporary_key_file" "$GEMINI_KEY_FILE"
  unset gemini_key
  key_was_replaced=true
fi

chmod 600 "$GEMINI_KEY_FILE"
gemini_key="$(<"$GEMINI_KEY_FILE")"
if [[ -z "$gemini_key" ]]; then
  printf 'The saved Gemini API key file is empty.\n' >&2
  exit 1
fi

requirements_hash="$(sha256sum "$AGENT_DIR/requirements.txt" | awk '{print $1}')"
requirements_marker="$AGENT_VENV/.requirements.sha256"
if [[ ! -x "$AGENT_VENV/bin/python" ]]; then
  python3 -m venv "$AGENT_VENV"
fi
if [[ ! -f "$requirements_marker" ]] || [[ "$(<"$requirements_marker")" != "$requirements_hash" ]]; then
  printf 'Installing or updating Agent dependencies (only when requirements change)...\n'
  "$AGENT_VENV/bin/python" -m pip install -r "$AGENT_DIR/requirements.txt"
  printf '%s\n' "$requirements_hash" >"$requirements_marker"
fi

agent_running=false
if [[ -s "$AGENT_PID_FILE" ]]; then
  read -r agent_pid <"$AGENT_PID_FILE"
  if [[ "$agent_pid" =~ ^[0-9]+$ ]]; then
    agent_command="$(ps -p "$agent_pid" -o args= 2>/dev/null || true)"
    if [[ "$agent_command" == *"$AGENT_DIR/main.py"* ]]; then
      agent_running=true
    fi
  fi
fi

if [[ "$agent_running" != true ]]; then
  (
    cd "$AGENT_DIR"
    set -a
    # shellcheck disable=SC1090
    . "$GATEWAY_ENV"
    set +a
    unset ANTHROPIC_API_KEY GATEWAY_TOKENS
    export GOOGLE_API_KEY="$gemini_key"
    export GOOGLE_GENAI_API_VERSION="v1beta"
    export GATEWAY_URL="http://127.0.0.1:8788"
    export GEMINI_MODEL="gemini-3.8-live"
    nohup "$AGENT_VENV/bin/python" "$AGENT_DIR/main.py" start >>"$AGENT_LOG" 2>&1 </dev/null &
    printf '%s\n' "$!" >"$AGENT_PID_FILE"
  )
  sleep 2
  read -r agent_pid <"$AGENT_PID_FILE"
  agent_command="$(ps -p "$agent_pid" -o args= 2>/dev/null || true)"
  if [[ "$agent_command" != *"$AGENT_DIR/main.py"* ]]; then
    printf 'LiveKit Agent failed to start; inspect %s.\n' "$AGENT_LOG" >&2
    exit 1
  fi
  printf 'LiveKit Agent process is running; inspect its local log to confirm registration.\n'
else
  if [[ "$key_was_replaced" == true ]]; then
    printf 'Key saved securely, but the running Agent still has its previous key. Restart the Codespace, then run ./start.sh again.\n' >&2
    exit 1
  fi
  printf 'LiveKit Agent already running.\n'
fi

unset gemini_key
if [[ -n "${CODESPACE_NAME:-}" ]]; then
  printf 'iPhone Gateway URL: https://%s-8788.app.github.dev\n' "$CODESPACE_NAME"
fi
printf 'Logs are stored locally under .local/visionclaw/.\n'
