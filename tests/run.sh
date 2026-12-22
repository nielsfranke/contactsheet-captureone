#!/usr/bin/env bash
# Test the plugin against a throw-away local ContactSheet server (own database, own temp folder).
# Needs a ContactSheet checkout with a backend virtualenv: CS_BACKEND=/path/to/contactsheet/backend
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BACKEND="${CS_BACKEND:-$HOME/contactsheet/backend}"
FW="${CO_SDK:-$ROOT/../Capture One Plugin SDK (Mac) v1.0.1}/Library/Frameworks"
PORT="${PORT:-8971}"
TMP="$(mktemp -d)"
PID=""
trap '[ -n "$PID" ] && kill "$PID" 2>/dev/null; rm -rf "$TMP"' EXIT

export DB_URL="sqlite:///$TMP/t.db" UPLOAD_DIR="$TMP/u" EXPORTS_DIR="$TMP/e" BRANDING_DIR="$TMP/b" WATERMARKS_DIR="$TMP/w"
export SECRET_KEY=plugin-tests PYTHONDONTWRITEBYTECODE=1
mkdir -p "$TMP"/{u,e,b,w}
cd "$BACKEND"
CS_TOKEN="$(.venv/bin/python - <<'PY'
from app import models
from app.database import Base, engine, SessionLocal
Base.metadata.create_all(bind=engine)
from app.services import api_token_service
print(api_token_service.generate(
    SessionLocal(), name="t", scopes=["galleries:read", "galleries:write", "images:write"])[1])
PY
)"
.venv/bin/python -m uvicorn app.main:app --port "$PORT" --log-level warning >"$TMP/server.log" 2>&1 &
PID=$!
export CS_TOKEN CS_URL="http://127.0.0.1:$PORT"
for _ in $(seq 60); do curl -s -o /dev/null "$CS_URL/api/galleries" && break; sleep 0.5; done
clang -Wno-nullability-completeness -fobjc-arc -fmodules -F "$FW" -framework CaptureOnePlugins -framework Foundation -framework AppKit \
  -Wl,-rpath,"$(dirname "$FW")" "$ROOT/tests/plugin_test.m" -o "$TMP/plugin_test"
"$TMP/plugin_test" 2>&1 || { tail -20 "$TMP/server.log"; exit 1; }
