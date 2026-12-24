#!/usr/bin/env bash
# Runs only on a test host/CI. Does not publish any host ports.
set -euo pipefail
container=stroke-docker-check
volume=stroke-docker-check-data
cleanup() {
  status=$?
  if [ "$status" != 0 ]; then
    docker logs "$container" 2>&1 || true
  fi
  docker rm -f "$container" >/dev/null 2>&1 || true
  docker volume rm "$volume" >/dev/null 2>&1 || true
}
trap cleanup EXIT
docker volume create "$volume" >/dev/null
start() {
  docker run -d --name "$container" \
    --env STROKE_DEMO=true --env STROKE_ACCESS_TOKEN=docker-test-only \
    --mount "type=volume,source=$volume,target=/app/data" \
    stroke-timer:local >/dev/null
  for attempt in $(seq 1 60); do
    if [ "$(docker inspect --format '{{.State.Health.Status}}' "$container")" = healthy ]; then
      return
    fi
    sleep 2
  done
  docker logs "$container"
  return 1
}
start
test "$(docker exec "$container" id -u)" != 0
docker exec -i "$container" node --input-type=module <<'JS'
import assert from 'node:assert/strict';
const base = 'http://127.0.0.1:9400';
const page = await fetch(base);
assert.equal(page.status, 200);
const html = await page.text();
const asset = html.match(/(?:src|href)="([^"?]*\/_next\/static\/[^"?]+)[^"]*"/);
assert.ok(asset, 'Production page must include static assets');
assert.equal((await fetch(new URL(asset[1], base))).status, 200);
assert.equal((await fetch(base + '/tools/ekg.html')).status, 200);
assert.equal((await fetch(base + '/api/stroke')).status, 401);
const login = await fetch(base + '/api/stroke', {
  method: 'POST', headers: { 'Content-Type': 'application/json', Origin: base },
  body: JSON.stringify({ op: 'login', token: 'docker-test-only' }),
});
assert.equal(login.status, 200);
const cookie = login.headers.get('set-cookie')?.split(';')[0];
assert.ok(cookie);
const response = await fetch(base + '/api/stroke', {
  method: 'POST', headers: { Cookie: cookie, 'Content-Type': 'application/json', Origin: base },
  body: JSON.stringify({ op: 'new' }),
});
assert.equal(response.status, 200);
const state = await response.json();
assert.ok(Array.isArray(state.cases));
assert.ok(Number.isFinite(state.serverNow));
assert.equal(state.demo, true);
assert.ok(state.cases.some(c => !c.vn), 'Manual case must be written to SQLite');
const manual = state.cases.find(c => !c.vn);
for (const action of ['xlsx', 'docx', 'pptx']) {
  const file = await fetch(`${base}/api/stroke?action=${action}&id=${manual.id}`, {
    headers: { Cookie: cookie },
  });
  assert.equal(file.status, 200, `${action} runtime dependencies must be present: ${file.ok ? '' : await file.text()}`);
  assert.ok((await file.arrayBuffer()).byteLength > 100);
}
JS
docker exec "$container" node scripts/backup.ts /app/backups/check.sqlite
docker stop "$container" >/dev/null
docker rm "$container" >/dev/null
start
docker exec -i "$container" node --input-type=module <<'JS'
import assert from 'node:assert/strict';
import { DatabaseSync } from 'node:sqlite';
const db = new DatabaseSync('/app/data/stroke.sqlite', { readOnly: true });
const state = JSON.parse(db.prepare('SELECT payload FROM state WHERE id=1').get().payload);
assert.ok(state.cases.some(c => !c.vn), 'Case must survive container replacement');
db.close();
JS
