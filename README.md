# zero-downtime-compose

An [Agent Skill](https://agentskills.io) (Claude Code and others) for deploying Docker Compose services on **one server** without failing or repeating a request. It comes with the script that does the roll and a rehearsal that proves it.

```bash
npx skills add armada45-pixel/zero-downtime-compose
```

Or copy `skills/zero-downtime-compose` to `~/.claude/skills/`. Read `scripts/roll.sh` before you use it: it starts, stops and removes containers.

## How it works

1. Start the new copy beside the old one and wait until it is healthy.
2. Point an internal nginx router at the new copy and reload it.
3. Run your smoke test. If it fails, traffic goes back.
4. Wait until the router holds **no connection** to the old copy, then stop it.

Until the last step the old copy is still there and can take the traffic back. A new copy that is healthy but wrong does serve users between the switch and the way back, so make the smoke test a good one.

## Tested

`test/rehearse.sh` runs a small app in real Docker while 8 clients send POSTs without a pause. Each POST has an id, so one that ran twice is found.

One run on 24 December 2026 (Docker 29, Compose 5, nginx 1.31):

| Scene | Requests | Failed | Ran twice |
|---|---|---|---|
| Good release | 2,679 | 0 | 0 |
| Nothing changed | 769 | 0 | 0 |
| Release that never gets healthy: the old one stays | 4,103 | 0 | 0 |
| Release that fails the smoke test: traffic goes back | 3,948 | 0 | 0 |
| Script interrupted half way | 3,033 | 0 | 0 |
| Script killed hard, then a good release | 5,820 | 0 | 0 |
| Two services in one run | 5,722 | 0 | 0 |
| Nobody reads the output (SSH dropped) | 2,774 | 0 | 0 |
| Release that goes from one copy to two | 2,854 | 0 | 0 |
| Release of both copies | 2,919 | 0 | 0 |
| Release that dies during the drain: traffic goes back | no load in this scene | - | - |
| Plain `docker compose up -d` | 14,507 | 14,092 | 0 |

An open WebSocket keeps working on the old copy during the drain, gets one clean close and connects again to the new one (187 messages, no broken connection). That needs an app that says goodbye on SIGTERM and a client that reconnects.

The last row shows that the test does see failures. Its count says little about the length of the outage, since refused requests fail fast and are sent again at once.

It takes about three minutes. Not tested: Podman, macOS.

## What was there already

I looked on GitHub and skills.sh in December 2026. These are good, and some ideas here come from them:

| | What it is | Difference |
|---|---|---|
| [docker-rollout](https://github.com/wowu/docker-rollout) | CLI plugin for Traefik and nginx-proxy | Drains with a hook and a fixed sleep. The simplest choice if you use Traefik |
| [changeover](https://github.com/upwatchly/changeover) | CLI for Traefik, with rollback and recovery | Going back when the new copy dies and the deploy lock are ideas from here |
| [RollHook](https://github.com/jkrumm/rollhook) | Deploy server with a dashboard | A service to run, not a method |
| [vps-blue-green-prepare](https://github.com/lucaswilliameufrasio/agent-skills) | Skill that plans a blue-green setup | No script. Checking through the real path before finishing is also there |
| [django-safe-migration](https://github.com/vintasoftware/django-ai-plugins) | Skill for Django migrations | Much deeper on PostgreSQL locks. Use it if you use Django |
| [deployment-strategies](https://github.com/arjunprabhulal/devops-skills) and other blue-green skills | Choosing a strategy, mostly Kubernetes and cloud | No single-server Compose |

What I did not find elsewhere: counting the connections in flight instead of sleeping, marking a 502 that is safe to retry, and a rehearsal that also looks for requests that ran twice.

## Versions

Every version is a commit with a git tag; `CHANGELOG.md` says what changed.

## License

MIT
