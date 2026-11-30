#!/usr/bin/env bash
# Copyright (c) 2024-2026 Don Fox. All rights reserved.
#
# Starts both services that make up the Medicaid Claims Checker system:
#   1. Rules engine             (port 8080)
#   2. Web app                  (port 4000)
#
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LOG_DIR="$ROOT_DIR/logs"
BACKEND_LOG="$LOG_DIR/backend.log"
FRONTEND_LOG="$LOG_DIR/frontend.log"
KEEP_LOGS=5
BACKEND_PID=""
FRONTEND_PID=""
RUN_INSTALL=0
RUN_BACKEND=0
RUN_FRONTEND=0
FOREGROUND=0

# Parse arguments
while [[ $# -gt 0 ]]; do
  case "$1" in
    --install)
      RUN_INSTALL=1
      shift
      ;;
    --backend)
      RUN_BACKEND=1
      shift
      ;;
    --frontend)
      RUN_FRONTEND=1
      shift
      ;;
    --foreground|-f)
      FOREGROUND=1
      shift
      ;;
    -h|--help)
      cat <<EOF
Usage: scripts/start.sh [OPTIONS]

Start the Medicaid Claims Checker system (both services)

SERVICES:
  Rules engine             http://localhost:8080
  Web app                  http://localhost:4000

OPTIONS:
  --install      Install/update dependencies before starting
  --backend      Start only the rules engine (port 8080)
  --frontend     Start only the web app (port 4000)
  --foreground   Run in foreground (no background logging)
  -h, --help     Show this help message

Any ports in use will be freed automatically before starting.

EXAMPLES:
  scripts/start.sh                    # Start both services
  scripts/start.sh --install          # Install deps and start all
  scripts/start.sh --backend          # Start only the rules engine
  scripts/start.sh --frontend         # Start only the web app
  scripts/start.sh --frontend -f      # Start only the web app in foreground

LOGS:
  Backend:        $BACKEND_LOG
  Frontend:       $FRONTEND_LOG
  Earlier runs:   $LOG_DIR/previous/ (the last $KEEP_LOGS of each)
EOF
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      echo "Run 'scripts/start.sh --help' for usage information"
      exit 1
      ;;
  esac
done

# If no service specified, run both
if [[ $RUN_BACKEND -eq 0 ]] && [[ $RUN_FRONTEND -eq 0 ]]; then
  RUN_BACKEND=1
  RUN_FRONTEND=1
fi

# Create log directory
mkdir -p "$LOG_DIR"

# Keep the previous run's log instead of overwriting it: move it to
# logs/previous/, named by when it was last written, and keep only the
# newest $KEEP_LOGS for each service.
rotate_log() {
  local log="$1" name
  [[ -s "$log" ]] || return 0
  name="$(basename "$log" .log)"
  mkdir -p "$LOG_DIR/previous"
  mv "$log" "$LOG_DIR/previous/$name-$(date -r "$log" +%Y-%m-%d_%H%M%S).log"
  ls -1t "$LOG_DIR/previous/$name"-*.log | tail -n +$((KEEP_LOGS + 1)) |
    while IFS= read -r old; do rm -f "$old"; done
}

# Cleanup function
cleanup() {
  echo ""
  echo "Stopping services..."
  [[ -n "$BACKEND_PID" ]] && kill "$BACKEND_PID" 2>/dev/null && echo "  Stopped the rules engine (PID $BACKEND_PID)" || true
  [[ -n "$FRONTEND_PID" ]] && kill "$FRONTEND_PID" 2>/dev/null && echo "  Stopped web app (PID $FRONTEND_PID)" || true
}
trap cleanup EXIT INT TERM

# Kill any process on a given port
free_port() {
  local port="$1"
  local service_name="$2"
  local pids

  pids="$(lsof -nP -iTCP:"$port" -sTCP:LISTEN -t 2>/dev/null || true)"
  if [[ -n "$pids" ]]; then
    echo "Port $port ($service_name) in use — killing existing listener(s)..."
    while IFS= read -r pid; do
      [[ -n "$pid" ]] && kill -9 "$pid" 2>/dev/null || true
    done <<< "$pids"
    sleep 1
  fi
}

# Dependency installation
ensure_backend_deps() {
  cd "$ROOT_DIR/rules_engine"
  echo "Installing Haskell dependencies..."
  stack build --only-dependencies --fast
}

ensure_frontend_deps() {
  cd "$ROOT_DIR/web_app"
  echo "Installing the web app's dependencies..."
  mix deps.get
  mix assets.setup
}

# Run migrations
run_migrations() {
  echo "Running migrations..."
  cd "$ROOT_DIR/web_app" && mix ecto.migrate --quiet 2>/dev/null || true
}

# Service starters
start_backend() {
  cd "$ROOT_DIR/rules_engine"
  : "${RULE_ENGINE_SECRET:=dev-secret-change-in-production}"
  export RULE_ENGINE_SECRET
  # Without RULE_ENGINE_TLS_CERT/KEY the engine serves plain HTTP on
  # 127.0.0.1 only. See rules_engine/README.md for serving it to another host.
  echo "Building the rules engine..."
  stack build 2>&1 | grep -E "^(Building|Linking|Error|Warning:|medicaid-claims)" || true
  if [[ $FOREGROUND -eq 1 ]]; then
    echo "Starting the rules engine on port 8080 (foreground)..."
    exec stack exec medicaid-claims-dsl-server
  else
    echo "Starting the rules engine on port 8080..."
    rotate_log "$BACKEND_LOG"
    stack exec medicaid-claims-dsl-server >"$BACKEND_LOG" 2>&1 &
    BACKEND_PID=$!
  fi
}

start_frontend() {
  cd "$ROOT_DIR/web_app"
  if [[ $FOREGROUND -eq 1 ]]; then
    echo "Starting web app on port 4000 (foreground)..."
    exec mix phx.server
  else
    echo "Starting web app on port 4000..."
    rotate_log "$FRONTEND_LOG"
    mix phx.server >"$FRONTEND_LOG" 2>&1 &
    FRONTEND_PID=$!
  fi
}

# Install dependencies if requested
if [[ $RUN_INSTALL -eq 1 ]]; then
  [[ $RUN_BACKEND -eq 1 ]] && ensure_backend_deps
  [[ $RUN_FRONTEND -eq 1 ]] && ensure_frontend_deps
fi

# Free ports automatically
[[ $RUN_BACKEND -eq 1 ]] && free_port 8080 "rules engine"
[[ $RUN_FRONTEND -eq 1 ]] && free_port 4000 "web app"

# Run migrations
run_migrations

# Start services
[[ $RUN_BACKEND -eq 1 ]] && start_backend
[[ $RUN_FRONTEND -eq 1 ]] && start_frontend

# Show status for background mode
if [[ $FOREGROUND -eq 0 ]]; then
  echo ""
  echo "=========================================="
  echo "  Medicaid Claims Checker System - Running"
  echo "=========================================="
  echo ""
  echo "Services:"
  [[ -n "$BACKEND_PID" ]] && echo "  • Rules engine:      PID $BACKEND_PID  →  http://localhost:8080"
  [[ -n "$FRONTEND_PID" ]] && echo "  • Web app:           PID $FRONTEND_PID  →  http://localhost:4000"
  echo ""
  echo "Logs:"
  [[ -n "$BACKEND_PID" ]] && echo "  • tail -f $BACKEND_LOG"
  [[ -n "$FRONTEND_PID" ]] && echo "  • tail -f $FRONTEND_LOG"
  echo ""
  echo "Press Ctrl+C to stop all services."
  echo ""
  wait
fi
