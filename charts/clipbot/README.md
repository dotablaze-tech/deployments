# clipbot

Helm chart for the Twitch `!clip` bot ([`apps/go/clipbot`](https://github.com/dotablaze-tech/apps/tree/main/apps/go/clipbot)).

- No public address: the bot reads chat over an outgoing connection. The Service only serves the probes.
- One replica with `strategy: Recreate`. Cooldowns are in memory, and two pods would answer every command twice.
- Test and production read the same chat, so each needs its own `CLIP_COMMAND`; CI fails if they match. Test answers
  `!cliptest`, for the channel owner only.
- `appVersion` is pushed by the apps release; prd pins the image digest through `promote-prd.yml`.

prd is not deployed. `values-prd.yaml` still describes the old service and must be rewritten first.

## Secrets

A temporary exception to keeping secrets in Vault, ended by DOTA-79. The Secret `clipbot-keys-<env>` is not in Git and no
ExternalSecret creates it: it is written once by
[`tools/bot-secrets`](https://github.com/dotablaze-tech/apps/tree/main/tools/bot-secrets) with `TWITCH_CLIENT_ID`,
`TWITCH_CLIENT_SECRET`, `TWITCH_REFRESH_TOKEN`, `TWITCH_BROADCASTER_ID` and `TWITCH_BOT_ID`.

If it is deleted, a running pod carries on but cannot restart until the script has run again. Reloader restarts the pod when
it changes.
