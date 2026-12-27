# blazebot

Helm chart for the blazebot Discord bot (`apps/go/blazebot` in
[`dotablaze-tech/apps`](https://github.com/dotablaze-tech/apps)): audit log, levels, Twitch alerts and welcomes.

No ingress and no autoscaling. The Service on port 8080 only serves `/liveness` and `/readiness`.

## Deployment

non is deployed by the `blazebot-non` entry in `argocd/non/config.yaml`. To set it up again, add that entry only once:

1. the Vault secret below is seeded,
2. `blazebot-twitch-non` has been written with `tools/bot-secrets` (without it the pod cannot start), and
3. `envs.WHITELISTED_GUILDS` and `guilds` in `values-non.yaml` hold the test server.

prd is not set up: there is no `values-prd.yaml` and no `argocd/prd` entry. Add both together, with a published image,
because `promote-prd.yml` picks up every chart that has a `values-prd.yaml` and fails for all of them if one tag cannot
be resolved.

## Values

| Value                                    | Meaning                                                                  |
|------------------------------------------|--------------------------------------------------------------------------|
| `image.tag`                              | Empty follows `appVersion`, which the apps release pushes to `main`      |
| `envs.MODE`                              | `production`, `non` or `local`                                           |
| `envs.DEBUG`                             | Debug logging                                                            |
| `envs.WHITELISTED_GUILDS`                | Quoted CSV of guild IDs, enforced when non-empty, required outside prod  |
| `envs.DATABASE_HOST` / `_PORT` / `_NAME` | Postgres; the bot migrates its own `blazebot` schema                     |
| `guilds`                                 | Per-guild feature config, see below                                      |
| `externalSecrets`, `envSecrets`          | ExternalSecrets and the env vars read from them                          |

The chart sets `SD_VERSION`, `GUILD_CONFIG_FILE=/etc/blazebot/guilds.json` and `API_PORT` itself; rendering fails if
`envs` or `envSecrets` sets one of them.

## Secrets

| Env var                                    | non                                                       | prd                                                       |
|--------------------------------------------|-----------------------------------------------------------|-----------------------------------------------------------|
| `DATABASE_USER`, `DATABASE_PASSWORD`       | `k8s-secret-store`, `platform-postgresql-cluster-non-app` | `k8s-secret-store`, `platform-postgresql-cluster-prd-app` |
| `DISCORD_BOT_TOKEN`                        | Vault `kv/dotablaze-tech-blazebot`, `discord_bot_token`   | Secret `blazebot-keys-prd`, written by hand               |
| `TWITCH_CLIENT_ID`, `TWITCH_CLIENT_SECRET` | Secret `blazebot-twitch-non`, written by hand             | Secret `blazebot-keys-prd`, written by hand               |

The hand-written Secrets are a temporary exception to keeping secrets in Vault, ended by DOTA-79. They are not in Git and
no ExternalSecret creates them: they are written once by
[`tools/bot-secrets`](https://github.com/dotablaze-tech/apps/tree/main/tools/bot-secrets). If one is deleted, a running pod
carries on but cannot restart until the script has run again. Both environments and clipbot use one Twitch secret, so a new
one has to reach all of their Secrets together.

Reloader restarts the pod when a Secret it reads changes.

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
`blazebot` schema, the non Vault entry and the hand-written Secrets remain.

## Render locally

```bash
helm lint charts/blazebot
helm template blazebot charts/blazebot -f charts/blazebot/values.yaml -f charts/blazebot/values-non.yaml
```
