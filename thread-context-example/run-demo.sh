#!/usr/bin/env bash
# Starts a throwaway Temporal dev server, runs demo.rb against it, then stops the server.
# Requires the `temporal` CLI on PATH. Override the port with TEMPORAL_PORT.
set -euo pipefail

cd "$(dirname "$0")"

PORT="${TEMPORAL_PORT:-7233}"
ADDRESS="localhost:${PORT}"

if ! command -v temporal >/dev/null 2>&1; then
  echo "temporal CLI not found on PATH" >&2
  exit 1
fi

if nc -z localhost "$PORT" 2>/dev/null; then
  echo "Port $PORT is already in use; set TEMPORAL_PORT to a free port" >&2
  exit 1
fi

bundle install --quiet

SERVER_LOG="$(mktemp -t temporal-dev-server.XXXXXX)"
temporal server start-dev --headless --port "$PORT" --log-level warn >"$SERVER_LOG" 2>&1 &
SERVER_PID=$!

stop_server() {
  if kill -0 "$SERVER_PID" 2>/dev/null; then
    kill "$SERVER_PID"
    wait "$SERVER_PID" 2>/dev/null || true
  fi
  rm -f "$SERVER_LOG"
}
trap stop_server EXIT

echo "Starting Temporal dev server on $ADDRESS..."
for _ in $(seq 1 60); do
  if ! kill -0 "$SERVER_PID" 2>/dev/null; then
    echo "Dev server exited during startup:" >&2
    cat "$SERVER_LOG" >&2
    exit 1
  fi
  if temporal operator cluster health --address "$ADDRESS" >/dev/null 2>&1; then
    break
  fi
  sleep 0.5
done

if ! temporal operator cluster health --address "$ADDRESS" >/dev/null 2>&1; then
  echo "Dev server did not become healthy within 30s:" >&2
  cat "$SERVER_LOG" >&2
  exit 1
fi

TEMPORAL_ADDRESS="$ADDRESS" bundle exec ruby demo.rb
