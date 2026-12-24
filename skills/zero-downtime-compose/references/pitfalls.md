# Pitfalls

Read the part that matches the symptom.

## A few requests fail even without a deploy
- **Upstream keepalive.** nginx >= 1.29.7 reuses upstream connections by default. If the app closes a connection after its answer, nginx may already have put the next request on it: a reset, and a failed POST about once in thousands under load ("upstream prematurely closed connection"). Set `keepalive 0;` in the upstream, or make the app's idle timeout longer than nginx's. Confirm with a packet capture (RST from the app).
- nginx does not send a POST to the next server once it has been sent, and that is right. Do not turn on `proxy_next_upstream non_idempotent`.

## Requests fail while the old copy stops
- It was still in DNS or in the pool. Switch the pool, reload, wait for zero connections, then stop.
- `nginx -s reload` returns before the old workers stop taking requests. Read zero twice, a second apart.
- Workers that hold a long stream (SSE, WebSocket) stay until it ends, so an open WebSocket uses all of `DRAIN_WAIT`. On SIGTERM the app should send a close frame (1001), or it blocks its own shutdown. Set `worker_shutdown_timeout` in the main nginx config and make clients reconnect.
- A caller that keeps connections to the router alive can hit one that a reload closes: `keepalive_timeout 0` on the router's servers.
- `stop_grace_period` is 10 s by default, then SIGKILL. Set it above the longest request or job.
- `CMD npm start` or `CMD sh -c ...`: the shell is PID 1 and the app never sees SIGTERM. Use the exec form.
- The app's own shutdown timer (a "force exit after 10 s") cuts long requests too.

## The new copy gets no traffic, or an old address is used
- A `proxy_pass` to a plain name is resolved once, at start. Use `resolver 127.0.0.11 valid=5s` with `server name:port resolve;`.
- Runtimes cache DNS as well (Bun 30 s, the JVM possibly for good). Going through the router avoids it.
- While a service has no container, Docker DNS answers with an error and nginx keeps the old address. After recreating a container by hand, reload the router.
- A single bind-mounted file is tied to its inode: `sed -i`, `mv` and plain `rsync` make a new file the container never sees. Mount the directory, or write in place (`rsync --inplace`).

## Which failures a caller may retry
Safe, also for a POST: connection refused, host unreachable, connect timeout, and the router's 502/504 with `X-Not-Sent: 1`. Not safe: a reset, a read timeout, a 502 without that header. A streamed body cannot be sent again. Hide the header at the edge, and cap retries at a few seconds.

## Healthy, but broken
- A green health check says that the process answers. Use `SMOKE_CMD` for a request through the public path, and save a real form after the deploy: a wrong allowed origin breaks every POST while every page opens.
- A new copy that dies during the switch loses the requests it was handling. `roll.sh` sends new ones back to the old copy; it cannot bring those back.
- Open browser tabs still run the old frontend. Keep the old hashed assets for a while, or offer a reload, never in the middle of typing.

## Migrations (PostgreSQL)
- Compatible is not enough: a fast `ALTER TABLE` that waits behind a long transaction blocks every query after it. `SET LOCAL lock_timeout = '2s'` in the migration makes it fail instead.
- Index on a table in use: `CREATE INDEX CONCURRENTLY`, outside a transaction (most migration tools need a marker in the file for that).
- CHECK or foreign key on a big table: `ADD CONSTRAINT ... NOT VALID`, then `VALIDATE CONSTRAINT` in another transaction.
- Judge by hand: a new UNIQUE, CHECK or foreign key may refuse what old code writes; a new row security policy may hide rows from old code; an UPDATE may change data that old code still reads.
- Two copies starting together must not migrate at the same time. Use a tool that takes an advisory lock.

## The deploy script itself
- `cmd | tail; echo $?` shows the status of `tail`. Save `rc=$?` right after the command, or use `pipefail`.
- Two deploys at once: take a lock. `roll.sh` does.
- A dropped SSH session can kill a script. Run it in `tmux` or with `nohup`. `roll.sh` undoes an unfinished roll when it is interrupted, and after a hard kill on its next run.
- Overwriting the running release's image tag before giving it a second tag leaves nothing to roll back to.
