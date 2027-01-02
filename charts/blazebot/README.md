# blazebot

Helm chart for the blazebot Discord bot (`apps/go/blazebot` in
[`dotablaze-tech/apps`](https://github.com/dotablaze-tech/apps)): audit log, levels, Twitch alerts and welcomes.

No ingress and no autoscaling. The Service on port 8080 only serves `/liveness` and `/readiness`.

## Deployment

Nothing deploys this chart yet. To deploy non, add a `blazebot-non` entry to `argocd/non/config.yaml` once:

1. the Vault secret below is seeded,
2. the first release has replaced the `0.0.0` placeholder `appVersion` (that image does not exist), and
3. `envs.WHITELISTED_GUILDS` and `guilds` in `values-non.yaml` hold the test server.

## Production

| Env | Argo CD app                   | Namespace            | Image                                                               |
|-----|-------------------------------|----------------------|---------------------------------------------------------------------|
| non | `dotablaze-tech-blazebot-non` | `dotablaze-tech-non` | `appVersion`, pushed to `main` by the apps release                  |
| prd | `dotablaze-tech-blazebot-prd` | `dotablaze-tech-prd` | `image.tag` in `values-prd.yaml`, pinned as `<tag>@sha256:<digest>` |

`promote-prd.yml` opens the pull request that moves `image.tag` on every `appVersion` bump. To open one by hand, run
`gh workflow run promote-prd.yml -f app=blazebot [-f tag=<tag>]`. If blazebot's tag cannot be resolved, the run fails and
proposes no chart, meowbot included. Changes to `values-prd.yaml` and `argocd/prd/` need the code owner's review.

prd runs as its own Discord application with its own token, limited to Dotablaze's Blazes by `WHITELISTED_GUILDS`.
On now: the go-live post for dotablaze in the livestreams channel, and the Live role for any member while they stream.
Everything else is off: no logs, no XP, no welcome. `/ping`, `/rank`, `/leaderboard` and `/levels` are registered; the last
three answer that levels are not enabled. Each cutover phase adds its section in its own pull request once the channels
and roles exist.

The go-live ping needs Mention @everyone, @here, and All Roles for the bot in that channel, because the ping role is not
mentionable; without it the post appears but notifies nobody.

It shares the `dotablazetech_prd` database with meowbot and creates its own `blazebot` schema there on first start.

### Before the first deploy

1. The Discord application "Blazebot" exists, with the Presence, Server Members and Message Content intents on. Without
   them the pod crash-loops.
2. The Secret `blazebot-keys-prd` exists in `dotablaze-tech-prd`, written by `tools/bot-secrets` (see
   [Secrets](#secrets)). Without it the pod does not start. To check without showing any value:
   `kubectl -n dotablaze-tech-prd describe secret blazebot-keys-prd` lists `DISCORD_BOT_TOKEN`, `TWITCH_CLIENT_ID` and
   `TWITCH_CLIENT_SECRET`.
3. The bot is in the server, added with the link from `store_bot_secrets.py invite`. Commands register only at startup, so
   a later invite needs a pod restart.

## Values

| Value                                    | Meaning                                                                  |
|------------------------------------------|--------------------------------------------------------------------------|
| `image.tag`                              | Empty follows `appVersion` (non); prd pins `<tag>@sha256:<digest>`       |
| `envs.MODE`                              | `production`, `non` or `local`                                           |
| `envs.DEBUG`                             | Debug logging                                                            |
| `envs.WHITELISTED_GUILDS`                | Quoted CSV of guild IDs, enforced when non-empty, required outside prod  |
| `envs.DATABASE_HOST` / `_PORT` / `_NAME` | Postgres; the bot migrates its own `blazebot` schema                     |
| `guilds`                                 | Per-guild feature config, see below                                      |
| `externalSecrets`, `envSecrets`          | ExternalSecrets and the env vars read from them                          |

The chart sets `SD_VERSION`, `GUILD_CONFIG_FILE=/etc/blazebot/guilds.json` and `API_PORT` itself; rendering fails if
`envs` or `envSecrets` sets one of them.

## Secrets

| Env var                                                          | Source                                                                    |
|------------------------------------------------------------------|---------------------------------------------------------------------------|
| `DATABASE_USER`, `DATABASE_PASSWORD`                             | `k8s-secret-store`, `platform-postgresql-cluster-non-app`                 |
| `DISCORD_BOT_TOKEN`, `TWITCH_CLIENT_ID`, `TWITCH_CLIENT_SECRET` | Vault `kv/dotablaze-tech-blazebot`: `discord_bot_token`, `twitch_client_id`, `twitch_client_secret` |

The owner seeds the Vault entry with `apps/go/blazebot/tools/seed-vault.sh` (in `dotablaze-tech/apps`). All three
properties must exist, even if the Twitch ones are empty: External Secrets fails the whole `blazebot-non` Secret when
one property is missing, and the pod then has no Discord token. The script always writes all three. Reloader restarts the pod when either
Secret changes.

## Guild config

`guilds` is rendered as `{"guilds": ...}` into the `<fullname>-guilds` ConfigMap and mounted read-only at
`/etc/blazebot/guilds.json`. Keys are guild IDs; each may hold `audit`, `levels`, `twitch`, `live`, `welcome` and
`promo`.
`values.yaml` has a commented example. An absent guild or section leaves that feature off.

Quote every ID: `values.schema.json` rejects a number in `envs.WHITELISTED_GUILDS` or any `*_id`/`*_ids` field,
because YAML reads an unquoted ID as a float and drops digits. IDs are not secrets and belong in Git. A change rolls the pod through the `checksum/guilds` annotation.

## Single replica

`replicaCount: 1` with `strategy: Recreate`. Two pods would hold two gateway sessions and post everything twice, so the
old pod stops before the new one starts. A rollout therefore leaves the bot offline for a few seconds.

## Rollback

Removing an app entry needs a new line with the reason in `argocd/removals.txt`, in the same change. Without it, CI
fails. The root README shows the format.

Remove the app's entry from `argocd/<env>/config.yaml`; Argo CD deletes the app and prunes its resources. The Postgres
`blazebot` schema and the Vault entry remain.

For prd, remove only the `blazebot-prd` entry from `argocd/prd/config.yaml`, with the line
`remove prd/blazebot-prd: <reason>` in `argocd/removals.txt`. Leave `values-prd.yaml` in place: later promotions edit that
file, so reverting the pull request that added it would conflict. Wait for the sync, then delete the hand-written Secret: `kubectl -n dotablaze-tech-prd delete secret blazebot-keys-prd`. The slash commands stay listed in
the server, unanswered, until the bot is removed from it. To go back to an older image instead, run
`gh workflow run promote-prd.yml -f app=blazebot -f tag=<tag>@sha256:<digest>`.

## Render locally

```bash
helm lint charts/blazebot
helm template blazebot charts/blazebot -f charts/blazebot/values.yaml -f charts/blazebot/values-non.yaml
helm template blazebot charts/blazebot -f charts/blazebot/values.yaml -f charts/blazebot/values-prd.yaml
```
