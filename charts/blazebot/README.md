# blazebot

Helm chart for the blazebot Discord bot (`apps/go/blazebot` in
[`dotablaze-tech/apps`](https://github.com/dotablaze-tech/apps)): audit log, levels, Twitch alerts and welcomes.

No ingress and no autoscaling. The Service on port 8080 only serves `/liveness` and `/readiness`.

## Deployment

| Env | Argo CD app                    | Namespace            | Image                                                      |
|-----|--------------------------------|----------------------|------------------------------------------------------------|
| non | `dotablaze-tech-blazebot-non`  | `dotablaze-tech-non` | `appVersion`, pushed to `main` by the apps release         |
| prd | `dotablaze-tech-blazebot-prd`  | `dotablaze-tech-prd` | `image.tag` in `values-prd.yaml`, pinned as `<tag>@sha256:<digest>` |

To promote, change `image.tag` in a pull request, resolving the digest with
`tools/resolve-image-digest.sh dotablaze/blazebot <tag>`. `promote-prd.yml` is meant to open that pull request on
every `appVersion` bump, but it cannot open pull requests until the `RELEASE_APP_*` secrets are set.
Changes to `values-prd.yaml` and `argocd/prd/` need the code owner's review.

prd runs as its own Discord application with its own token, limited to Dotablaze's Blazes by `WHITELISTED_GUILDS`.
Its `guilds` config starts empty: each feature goes live in its own pull request once its channels and roles exist.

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
| `DATABASE_USER`, `DATABASE_PASSWORD`                             | `k8s-secret-store`, `platform-postgresql-cluster-<env>-app`               |
| `DISCORD_BOT_TOKEN`, `TWITCH_CLIENT_ID`, `TWITCH_CLIENT_SECRET` | Vault `kv/dotablaze-tech-blazebot` (non) or `kv/dotablaze-tech-blazebot-prd` (prd): `discord_bot_token`, `twitch_client_id`, `twitch_client_secret` |

The owner seeds each Vault entry with `apps/go/blazebot/tools/seed-vault.sh` (in `dotablaze-tech/apps`; `VAULT_PATH` picks the entry). All three
properties must exist, even if the Twitch ones are empty: External Secrets fails the whole `blazebot-<env>` Secret when
one property is missing, and the pod then has no Discord token. The script always writes all three. Reloader restarts the pod when either
Secret changes.

## Guild config

`guilds` is rendered as `{"guilds": ...}` into the `<fullname>-guilds` ConfigMap and mounted read-only at
`/etc/blazebot/guilds.json`. Keys are guild IDs; each may hold `audit`, `levels`, `twitch`, `live` and `welcome`.
`values.yaml` has a commented example. An absent guild or section leaves that feature off.

Quote every ID: `values.schema.json` rejects a number in `envs.WHITELISTED_GUILDS` or any `*_id`/`*_ids` field,
because YAML reads an unquoted ID as a float and drops digits. IDs are not secrets and belong in Git. A change rolls the pod through the `checksum/guilds` annotation.

## Single replica

`replicaCount: 1` with `strategy: Recreate`. Two pods would hold two gateway sessions and post everything twice, so the
old pod stops before the new one starts. A rollout therefore leaves the bot offline for a few seconds.

## Rollback

Remove the app's entry from `argocd/<env>/config.yaml`; Argo CD deletes the app and prunes its resources. The Postgres
`blazebot` schema and the Vault entry remain.

## Render locally

```bash
helm lint charts/blazebot
helm template blazebot charts/blazebot -f charts/blazebot/values.yaml -f charts/blazebot/values-non.yaml
```
