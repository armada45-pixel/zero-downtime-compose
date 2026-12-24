# Changelog

## v1.1.0 (2026-12-24)

- `roll.sh`: when the old copy is unhealthy too, the old code still wins and the new copy is removed. A dropped SSH session no longer stops the roll. A failed container listing is an error. A copy that never got healthy gets 30 s to stop.
- Rehearsal: two services in one run, and a WebSocket held open during a release.

## v1.0.0 (2026-12-24)

First version: the skill, `roll.sh`, `migration-compat.sh`, the router config and the rehearsal.
