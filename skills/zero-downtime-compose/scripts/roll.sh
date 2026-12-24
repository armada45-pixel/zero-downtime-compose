#!/usr/bin/env bash
# Replace Docker Compose services one at a time on a single host, without failing or repeating a request.
# Traffic must reach each service through an nginx router container (assets/router.conf). For every service:
#   1. pin its pool to the running copies, start new copies beside them, wait until they are healthy
#   2. pin the pool to the new copies and reload nginx (its old workers finish the requests they carry)
#   3. optional smoke test through the real path; a failure sends traffic back to the old copies
#   4. wait until the router holds no connection to the old copies, then stop them with SIGTERM
# Until step 4 ends the old copies can take the traffic back: a bad release never becomes an outage.
#
#   roll.sh app worker-api       # only what changed (image id or compose config) is replaced
#   roll.sh --force app          # replace it anyway: a restart without downtime
#
# Environment:
#   COMPOSE       compose command, default "docker compose" (add -f / --env-file / --profile here)
#   ROUTER        compose service name of the nginx router, default "router"
#   POOLS         host directory of the pool files, default ./router/pools (one <service>.conf each)
#   SMOKE_CMD     run after the switch, before the old copies stop; $SERVICE is set; non-zero = switch back
#   HEALTHY_WAIT  seconds a new copy may take to become healthy, default 180
#   DRAIN_WAIT    seconds to wait for requests in flight, default 180 (longer ones are left to SIGTERM)
#
# Every step checks its result explicitly: `set -e` is off inside a function called as `f || ...`, so a failed
# switch would otherwise go on and stop the only copy that still gets traffic.
set -uo pipefail
: "${COMPOSE:=docker compose}" "${ROUTER:=router}" "${POOLS:=./router/pools}" "${HEALTHY_WAIT:=180}" "${DRAIN_WAIT:=180}"
FORCE=0; [ "${1:-}" = --force ] && { FORCE=1; shift; }
[ $# -gt 0 ] || { echo "usage: roll.sh [--force] SERVICE..." >&2; exit 2; }
say() { echo "roll: $*"; }
die() { echo "roll: $*" >&2; exit 1; }
# shellcheck disable=SC2086  # COMPOSE is a command with arguments
dc() { $COMPOSE "$@"; }

[ -d "$POOLS" ] || die "no pool directory $POOLS"
exec 9>"$POOLS/.lock"; flock -n 9 || die "another roll is running"
R=$(dc ps -q "$ROUTER") && [ -n "$R" ] || die "the router ($ROUTER) is not running"
json=$(dc config --format json) || die "invalid compose config"

# output is kept: with nobody left to read it (ssh gone), docker itself would die writing it
reload() { local o; o=$(docker exec "$R" nginx -t -q 2>&1 && docker exec "$R" nginx -s reload 2>&1) || { say "router: $o" >&2; return 1; }; }
networks() { docker inspect -f '{{range $n, $v := .NetworkSettings.Networks}}{{$n}} {{$v.IPAddress}}{{"\n"}}{{end}}' "$1"; }
# address on a network the router is on as well
ip_of() { awk 'NF < 2 {next} NR == FNR {net[$1]; next} $1 in net {print $2; exit}' <(networks "$R") <(networks "$1"); }
healthy() { [ "$(docker inspect -f '{{.State.Status}}/{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$1" 2>/dev/null)" = running/healthy ]; }

# pin SERVICE PORT CONTAINER...: the pool names exactly these copies; the original file waits in <service>.unpinned
pin() {
  local f=$POOLS/$1.conf s=$1 port=$2 c ip lines=""; shift 2
  for c in "$@"; do ip=$(ip_of "$c"); [ -n "$ip" ] || { say "$s: no address shared with the router" >&2; return 1; }; lines+="server $ip:$port;"$'\n'; done
  [ -f "$POOLS/$s.unpinned" ] || cp "$f" "$POOLS/$s.unpinned" || return 1
  printf '%s' "$lines" > "$f.tmp" && mv "$f.tmp" "$f" && reload
}
# back to the original file; fails when the router does not take it
unpin() { [ ! -f "$POOLS/$1.unpinned" ] || { mv "$POOLS/$1.unpinned" "$POOLS/$1.conf" && reload; }; }

# connections the router still holds to these ip:port; "?" if it cannot be asked (never read that as zero)
in_flight() {
  local out; out=$(docker exec "$R" netstat -tn 2>/dev/null) || { echo "?"; return; }
  awk -v a=" $* " '$6 == "ESTABLISHED" && index(a, " " $5 " ") {n++} END {print n + 0}' <<<"$out"
}
# drain SERVICE PORT CONTAINER...: wait until the router carries nothing for them. The reload is asynchronous, so zero
# must be read twice in a row. While WATCH is set, those containers must stay healthy.
drain() {
  local s=$1 port=$2 c left="?" zero=0 blind=0 addrs=""; shift 2; d=0
  for c in "$@"; do addrs+="$(ip_of "$c"):$port "; done
  sleep 2
  while [ $zero -lt 2 ] && [ $d -lt "$DRAIN_WAIT" ]; do
    for c in $WATCH; do healthy "$c" || { why="the new copy died during the drain"; return 1; }; done
    left=$(in_flight "$addrs"); if [ "$left" = 0 ]; then zero=$((zero + 1)); else zero=0; fi
    if [ "$left" = "?" ]; then blind=$((blind + 1)); else blind=0; fi
    [ $blind -lt 10 ] || { why="cannot see what is in flight"; return 1; }
    sleep 1; d=$((d + 1)); [ $((d % 30)) != 0 ] || say "$s: $left requests still in flight (${d}s)"
  done
  [ $zero = 2 ] || say "$s: $left connections left after ${d}s, SIGTERM lets the app finish them" >&2
}

# <service>.old lists the copies that served before the roll, and is emptied once the new ones are proven. Whoever finds
# it filled (the exit trap, or the next run after a hard kill) knows that a roll is unfinished and which copies to keep.
revert() { # SERVICE: traffic back to the old copies, the unproven ones go
  local s=$1 port c all old="" up="" new="" t="" WATCH=""
  port=$(port_of "$POOLS/$s.conf")
  all=$(dc ps -aq "$s") || { say "$s: WARNING: cannot list its containers, the roll stays unfinished" >&2; return 1; }
  for c in $all; do
    if ! grep -qx "$c" "$POOLS/$s.old"; then new+="$c "; healthy "$c" || t="-t 30"
    elif healthy "$c"; then old+="$c "
    elif [ "$(docker inspect -f '{{.State.Status}}' "$c")" = running ]; then up+="$c "; fi
  done
  old=${old:-$up}  # none healthy (the database blinked?): the old code is still the proven one
  if [ -z "$old" ]; then say "$s: WARNING: the old copies are gone, keeping what runs" >&2
  elif [ -n "$new" ]; then
    # shellcheck disable=SC2086  # one id per word, here and below
    pin "$s" "$port" $old || { say "$s: WARNING: the router did not take the way back, both copies left running" >&2; return 1; }
    # shellcheck disable=SC2086
    { drain "$s" "$port" $new; docker stop $t $new; docker rm -f $new; } >/dev/null || { say "$s: WARNING: the new copy could not be removed" >&2; return 1; }
  fi
  : > "$POOLS/$s.old"; unpin "$s"
}
recover() { # everything an earlier or interrupted roll left behind
  local f s rc=0
  for f in "$POOLS"/*.old; do [ -s "$f" ] || continue; s=$(basename "$f" .old); say "$s: undoing an unfinished roll" >&2; revert "$s" || rc=1; done
  [ $rc = 0 ] || return 1
  for f in "$POOLS"/*.unpinned; do [ ! -f "$f" ] || unpin "$(basename "$f" .unpinned)" || rc=1; done
  return $rc
}
port_of() { grep -v '^ *#' "$1" | grep -m1 -oE ':[0-9]+' | tr -d :; }
smoke() { [ -z "${SMOKE_CMD:-}" ] || SERVICE=$1 bash -c "$SMOKE_CMD"; }

docker exec "$R" netstat -tn >/dev/null 2>&1 || die "the router image has no netstat (nginx:alpine has it): cannot see requests in flight"
# a dropped SSH session: writing a line must not kill the roll, nor its repair
trap '' PIPE
trap recover EXIT; trap 'exit 129' HUP; trap 'exit 130' INT; trap 'exit 143' TERM
recover || die "could not repair an unfinished roll (above)"

roll() {
  local s=$1 f=$POOLS/$1.conf port img want have all old="" gone="" new="" c n i st d=0 why="" WATCH=""
  [ -f "$f" ] || { say "$s: no pool file $f" >&2; return 1; }
  jq -e --arg s "$s" '.services[$s]' <<<"$json" >/dev/null || { say "$s: not in the compose config" >&2; return 1; }
  jq -e --arg s "$s" '.services[$s] | (.container_name == null) and ([.ports[]? | select(.published)] == [])' <<<"$json" >/dev/null ||
    { say "$s: container_name or a published port: two copies cannot run side by side" >&2; return 1; }
  port=$(port_of "$f"); [ -n "$port" ] || { say "$s: no port in $f" >&2; return 1; }
  img=$(jq -r --arg s "$s" '.services[$s].image // empty' <<<"$json"); [ -n "$img" ] || { say "$s: set image: in the compose file" >&2; return 1; }
  want=$(docker image inspect -f '{{.Id}}' "$img" 2>/dev/null) || { say "$s: image $img is not on this host" >&2; return 1; }
  have=$(dc config --hash "$s") || return 1; want+=" ${have##* }"

  # stopped and crash-looping copies serve nothing, and compose would start them again instead of creating new ones
  all=$(dc ps -aq "$s") || { say "$s: cannot list its containers" >&2; return 1; }
  for c in $all; do
    if [ "$(docker inspect -f '{{.State.Status}}' "$c")" = running ]; then old+="$c "; else gone+="$c "; fi
  done
  # shellcheck disable=SC2086
  [ -z "$gone" ] || { say "$s: removing copies that are not running"; docker rm -f $gone >/dev/null || return 1; }
  if [ -z "$old" ]; then
    say "$s: not running, starting it"; dc up -d --no-deps --no-recreate --wait --wait-timeout "$HEALTHY_WAIT" "$s" && smoke "$s" || { say "$s: FAILED to start" >&2; return 1; }; return 0
  fi
  if [ $FORCE = 0 ]; then
    st=same
    for c in $old; do
      have=$(docker inspect -f '{{.Image}} {{index .Config.Labels "com.docker.compose.config-hash"}}' "$c")
      [ "$have" = "$want" ] || st=changed
    done
    [ $st = changed ] || { say "$s: up to date"; return 0; }
  fi

  # 1. new copies beside the old ones: as many as compose asks for, never fewer than run now
  n=$(jq -r --arg s "$s" '.services[$s] | .deploy.replicas // .scale // 1' <<<"$json"); i=$(wc -w <<<"$old"); [ "$n" -ge "$i" ] || n=$i
  # shellcheck disable=SC2086
  { printf '%s\n' $old > "$POOLS/$s.old" && pin "$s" "$port" $old; } || { recover; return 1; }
  fail() { say "$s: FAILED, $1; the old copy keeps the traffic" >&2; docker logs --tail 20 "$(head -1 <<<"$new")" 2>&1 | sed "s/^/  $s new: /" >&2; revert "$s"; return 1; }
  dc up -d --no-deps --no-recreate --scale "$s=$((i + n))" "$s" >/dev/null 2>&1
  new=$(dc ps -aq "$s" | grep -vxFf "$POOLS/$s.old")
  [ "$(wc -w <<<"$new")" = "$n" ] || { fail "the new copies did not start"; return 1; }
  for ((i = 0; i < HEALTHY_WAIT; i++)); do
    st=ok; for c in $new; do healthy "$c" || st=wait; done
    [ $st = ok ] && break
    for c in $new; do case $(docker inspect -f '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}no-healthcheck{{end}}' "$c") in *unhealthy|*no-healthcheck|exited*|dead*|restarting*) st=bad;; esac; done
    [ $st = bad ] && break
    sleep 1
  done
  [ $st = ok ] || { fail "the new copy is not healthy after ${i}s"; return 1; }

  # 2-4. switch, prove it through the real path, drain
  # shellcheck disable=SC2086
  pin "$s" "$port" $new || { fail "the router did not take the switch"; return 1; }
  if [ -n "${SMOKE_CMD:-}" ]; then sleep 1; smoke "$s" || { fail "the smoke test failed"; return 1; }; fi
  WATCH=$new
  # shellcheck disable=SC2086
  drain "$s" "$port" $old || { fail "$why"; return 1; }

  # the new copies are proven. No signal may stop the script between here and the restored pool
  trap '' HUP INT TERM
  : > "$POOLS/$s.old"
  # shellcheck disable=SC2086
  docker stop $old >/dev/null && docker rm $old >/dev/null || { say "$s: FAILED to remove the old copy" >&2; return 1; }
  unpin "$s" || { say "$s: rolled, but the router did not take the restored pool file" >&2; return 1; }
  trap 'exit 129' HUP; trap 'exit 130' INT; trap 'exit 143' TERM
  say "$s: rolled (healthy in ${i}s, drained in ${d}s)"
  return 0
}

for s in "$@"; do roll "$s" || die "stopped at $s: services after it were not touched"; done
