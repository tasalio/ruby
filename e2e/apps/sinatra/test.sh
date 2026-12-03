#!/usr/bin/env bash
# A bare Rack app (Sinatra) with Tasalio::Middleware, checked against the mock ingest at $TASALIO_HOST.
set -euo pipefail
cd "$(dirname "$0")"
export RACK_ENV=production TASALIO_KEY=tsl_sk_e2e PORT="${PORT:-4567}"
bundle install --quiet
curl -fsS -X POST "$TASALIO_HOST/__reset"
bundle exec puma -p "$PORT" config.ru > puma.log 2>&1 &
trap 'kill $(jobs -p) 2>/dev/null; sleep 1' EXIT
for _ in $(seq 60); do curl -fsS "localhost:$PORT/hello/up" > /dev/null 2>&1 && break; sleep 0.5; done
curl -fsS -H 'Cookie: tsl_did=d-sin; tsl_ses=s-sin.1.2' -H 'traceparent: 00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01' "localhost:$PORT/hello/ada"; echo
curl -sS -o /dev/null -w 'boom: %{http_code}\n' "localhost:$PORT/boom"
ruby ../../check.rb sinatra || { tail -n 40 puma.log; exit 1; }
