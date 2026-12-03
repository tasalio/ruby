#!/usr/bin/env bash
# Boots the app as production runs it (Puma cluster, Solid Queue, Sidekiq), drives it, and checks what reached the
# mock ingest at $TASALIO_HOST. Needs Redis at $REDIS_URL.
set -euo pipefail
cd "$(dirname "$0")"
export RAILS_ENV=production TASALIO_KEY=tsl_sk_e2e REDIS_URL="${REDIS_URL:-redis://localhost:6379/0}" PORT="${PORT:-3000}"
bundle install --quiet
mkdir -p storage tmp/pids log && rm -f storage/*.sqlite3*
bin/rails runner 'load "#{Gem.loaded_specs["solid_queue"].gem_dir}/lib/generators/solid_queue/install/templates/db/queue_schema.rb"' > /dev/null
curl -fsS -X POST "$TASALIO_HOST/__reset"
bundle exec puma -C config/puma.rb > log/puma.log 2>&1 &
bin/jobs > log/jobs.log 2>&1 &
bundle exec sidekiq -r ./config/environment.rb > log/sidekiq.log 2>&1 &
trap 'kill $(jobs -p) 2>/dev/null; sleep 1' EXIT
for _ in $(seq 60); do curl -fsS "localhost:$PORT/up" > /dev/null 2>&1 && break; sleep 0.5; done
curl -fsS -H 'X-User-Id: 42' -H 'Cookie: tsl_did=d-e2e; tsl_ses=s-e2e.1764720000000.1764720300000' "localhost:$PORT/orders/7"; echo
curl -fsS -H 'X-User-Id: 42' -H 'baggage: tasalio.device_id=d-13' "localhost:$PORT/orders/13"; echo
curl -sS -o /dev/null -w 'boom: %{http_code}\n' "localhost:$PORT/boom"
curl -sS -o /dev/null -w 'nowhere: %{http_code}\n' "localhost:$PORT/nowhere"
ruby ../../check.rb rails || { tail -n 40 log/*.log; exit 1; }
