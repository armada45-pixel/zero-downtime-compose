---
name: zero-downtime-compose
description: Deploy, restart or roll back Docker Compose services on a single server without failing or repeating a request - new copy beside the old one behind an nginx router, measured drain, safe retries, migrations both versions can live with, and a rehearsal under load that proves it. Use for "zero downtime", "rolling deploy", "blue-green on a VPS", "502 during deploy", "requests fail when I restart a container", "graceful shutdown", or when writing or reviewing a deploy script for Compose. Not for Kubernetes, Swarm or managed platforms, which do this themselves.
license: MIT
---

# Zero-downtime deploys with Docker Compose and nginx

The promise to keep: during a deploy **no request fails and none runs twice**. "The site stayed up" is weaker: a POST cut in half is invisible to an uptime check.

`docker compose up -d` stops the old container before the new one answers. Starting two copies is the easy half. The hard half is stopping the old one: Docker DNS names it for as long as it runs, so callers keep sending to it while it shuts down. Take it out of the router first, wait until nothing is in flight, then stop it.

## 1. Look before you change anything

Read the compose files, proxy config, deploy script, health checks and migrations, then answer these. Each "no" is work to do or a limit to tell the user:

- Can two copies run at once? No `container_name`, no published host port, memory for both, no local file only one may write.
- Is there a healthcheck that is green only when the app can serve (migrations done, database reachable)?
- Does the app finish its requests on SIGTERM? Does the signal reach it (PID 1 is the app, not a shell)?
- Do background jobs survive two copies running for a minute (row locks, `SKIP LOCKED`, `ON CONFLICT`)? A scheduler that must be alone cannot roll: stop it, then start the new one.
- Does **every** caller go through the router, service-to-service calls too?
- What stays a single copy (database, queue, the edge proxy)? Replacing its image is a short outage. Say so.

Do not promise zero downtime for what fails here. Get the user's OK before touching production, and again for each deploy.

## 2. Put a router in front

Add an nginx container with `assets/router.conf`, one `upstream` + `server` block and one `pools/<service>.conf` per service. Point every caller at `http://router:<port>`. Mount the pools **directory**, not single files.

The first deploy that introduces the router is not drop-free, because running copies still call each other directly. Do it at a quiet hour.

## 3. Roll

```bash
COMPOSE="docker compose -f compose.yml --env-file .env" ROUTER=router POOLS=./router/pools \
SMOKE_CMD='curl -fsS https://example.com/healthz' scripts/roll.sh api web
```

Needs bash, jq and flock on the server, and an nginx >= 1.27.3 image with `netstat` as the router (`nginx:alpine` has it, the Debian one does not). `migration-compat.sh` needs git and python3. Order the services so that whoever *offers* a new endpoint goes before whoever calls it: backends, then web. One at a time.

Services whose image and config did not change are left alone. If the new copy never gets healthy, fails the smoke test or dies during the drain, traffic stays on or returns to the old copy and the script exits 1. Mounted files are not compared: use `--force` after changing one.

Around it, a deploy script should: refuse uncommitted code and code without green tests, build every image before touching the server, run `scripts/migration-compat.sh <running-ref>`, reload nginx (never restart it) for config changes, and record what was released.

## 4. Migrations: add first, remove later

Old code runs on the new schema during the roll, and after a rollback. One release may only add: tables, nullable columns or ones with a default. Drop, rename, change type and `SET NOT NULL` wait for a later release, when nothing uses the old shape. The same goes for API fields between services. Locks and the cases the script cannot judge: `references/pitfalls.md`.

## 5. Rollback is the same roll with older images

Tag each release's images with its commit and keep the last three on the server. Rolling back is retagging and running `roll.sh`: no build, no database change. Do it once on a quiet day and time it; a rollback nobody has run is a guess.

## 6. Prove it under load

A health check does not prove this. Send real reads **and writes** through the public path for the whole roll, include slow requests, and count network errors, 502, 503 and 504. The bar is 0, several runs in a row: these races show up once in thousands of requests, so a hundred prove nothing. Give each write an id and check that none ran twice.

`test/rehearse.sh` in this skill's repository does that with a small app; copy its shape for the user's stack. If requests fail even when nothing is being deployed, read `references/pitfalls.md` before blaming the roll.

## Report

Say which services roll and which still blink, the numbers (requests, failed, repeated, runs), whether the rollback was tried and how long it took, and what was not tested.

## Never

- Retry a request that may have reached the app. Only "never connected" is safe to send again.
- Use `sleep` as the drain when you can count connections, or read "could not check" as "zero".
- Rely on `set -e` inside `f || handle`: it is off there. Check each step, above all the traffic switch.
- Run a plain `docker compose up -d` on a rolled service. If someone did, reload the router.
