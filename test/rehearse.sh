#!/usr/bin/env bash
# Rolls a test app in real Docker while clients keep sending POSTs, about a minute. Checks that no request failed and that
# none ran twice, also when the release is bad. Publishes no port; everything lives in the compose project "zdc-rehearsal".
set -uo pipefail
cd "$(dirname "$0")"
SKILL=$PWD/../skills/zero-downtime-compose
WORK=$(mktemp -d); export WORK RUN_AS="$(id -u):$(id -g)"
mkdir "$WORK/data"; cp "$SKILL/assets/router.conf" "$WORK/"; cp -r "$SKILL/assets/pools" "$WORK/"
# a second service, as a user would add one
sed -n "/^upstream app/,\$p" "$WORK/router.conf" | sed "s/app/second/g; s/8080/8081/" >> "$WORK/router.conf"
sed s/app/second/ "$WORK/pools/app.conf" > "$WORK/pools/second.conf"
export COMPOSE="docker compose -f $PWD/compose.yml" POOLS=$WORK/pools
dc() { $COMPOSE "$@"; }
trap 'dc --profile load down -t 1 -v >/dev/null 2>&1; rm -rf "$WORK"' EXIT
bad=0
check() { if [ "$2" = "$3" ]; then echo "  ok    $1"; else echo "  FAIL  $1: expected $3, got $2"; bad=1; fi; }
version() { dc exec -T router wget -qO- http://127.0.0.1:8080/; }

# scene NAME EXPECTED_EXIT EXPECTED_VERSION COMMAND...: run COMMAND under load
scene() {
  local name=$1 want_rc=$2 want_v=$3 rc sent failed twice; shift 3
  echo "$name"; rm -f "$WORK"/data/*
  dc --profile load run --rm -T load >"$WORK/sent" 2>/dev/null </dev/null & local l=$!
  sleep 2; "$@" >"$WORK/log" 2>&1; rc=$?; sleep 1
  touch "$WORK/data/stop"; wait $l
  sent=$(tail -1 "$WORK/sent"); failed=$(cat "$WORK/data/failed" 2>/dev/null | wc -l); twice=$(sort "$WORK/data/served" | uniq -d | wc -l)
  echo "        $sent requests, $failed failed, $twice ran twice"
  [ "$want_rc" = - ] && return
  check "load was running" "$([ "${sent:-0}" -gt 100 ] && echo yes)" yes
  check "exit code" "$rc" "$want_rc"; check "failed requests" "$failed" "${ALLOW_FAILED:-0}"; check "requests run twice" "$twice" 0
  check "version serving" "$(version)" "$want_v"; check "copies" "$(dc ps -aq app | wc -l)" "${COPIES:-1}"
  check "pool file restored" "$(cat "$WORK/pools/app.conf")" "$(cat "$SKILL/assets/pools/app.conf")"
  check "no roll left open" "$(find "$WORK/pools" -name "*.unpinned" -o -name "*.old" -size +0 | wc -l)" 0
  [ $bad = 0 ] || sed 's/^/        | /' "$WORK/log"
}

# interrupted SIGNAL: start a roll and hit it while the new copy is not healthy yet
interrupted() { "$SKILL/scripts/roll.sh" app & local p=$!; sleep 4; kill "-$1" $p; wait $p; }
# a hard kill leaves an unproven copy behind: the next roll must clean up and deploy the new code
after_kill() { interrupted KILL; sleep 1; VERSION=5 MODE=ok "$SKILL/scripts/roll.sh" app; }

dc up -d --wait >/dev/null 2>&1 || { echo "the test stack did not start"; dc logs; exit 1; }
VERSION=2 scene "good release" 0 2 "$SKILL/scripts/roll.sh" app
VERSION=2 scene "nothing changed" 0 2 "$SKILL/scripts/roll.sh" app
VERSION=3 MODE=bad scene "release that never gets healthy" 1 2 "$SKILL/scripts/roll.sh" app
VERSION=4 SMOKE_CMD=false scene "release that fails the smoke test" 1 2 "$SKILL/scripts/roll.sh" app
VERSION=5 MODE=bad scene "interrupted (SIGTERM) before the new copy is healthy" 143 2 interrupted TERM
VERSION=9 MODE=bad scene "killed hard, then a good release" 0 5 after_kill
PORTS=8080,8081 VERSION=6 scene "two services in one run" 0 6 "$SKILL/scripts/roll.sh" second app
check "second service" "$(dc exec -T router wget -qO- http://127.0.0.1:8081/)" 6

echo "WebSocket held open during a release"
rm -f "$WORK"/data/*; dc --profile load run --rm -T ws >"$WORK/ws" 2>/dev/null </dev/null & w=$!
sleep 2; DRAIN_WAIT=8 VERSION=7 "$SKILL/scripts/roll.sh" app >"$WORK/log" 2>&1; rc=$?; sleep 1; touch "$WORK/data/stop"; wait $w
read -r n closes broken seen <"$WORK/ws"; echo "        $n messages answered, $closes clean close, $broken broken connections, versions $seen"
check "exit code" "$rc" 0; check "clean closes" "$closes" 1; check "broken connections" "$broken" 0; check "old version, then new" "$seen" 67

unread() { "$SKILL/scripts/roll.sh" app 2>&1 | head -c 0; return "${PIPESTATUS[0]}"; }
VERSION=11 scene "nobody reads the output (SSH dropped)" 0 11 unread

export REPLICAS=2
COPIES=2 VERSION=8 scene "good release that adds a second copy" 0 8 "$SKILL/scripts/roll.sh" app
COPIES=2 VERSION=9 scene "good release of two copies" 0 9 "$SKILL/scripts/roll.sh" app
echo "release that dies after the switch (requests it held at that moment are lost, the old copy takes over)"
VERSION=bad MODE=dies "$SKILL/scripts/roll.sh" --force app >"$WORK/log" 2>&1 & r=$!   # no load: only the way back matters
dc exec -T router wget -qO- --post-data=held http://127.0.0.1:8080/slow >/dev/null 2>&1 &
wait $r; check "exit code" $? 1; check "noticed during the drain" "$(grep -c "died during the drain" "$WORK/log")" 1; check "version serving" "$(version)" 9
VERSION=10 scene "for comparison: plain docker compose up" - - dc up -d --wait app
[ $bad = 0 ] && echo "rehearsal passed" || { echo "rehearsal FAILED"; exit 1; }
