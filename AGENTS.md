# Agent notes — read before deploying or debugging the Pis

Operational runbook for agents/humans working on this repo. Deep-dive docs
live in [ansible/README.md](ansible/README.md); this file is the short list
of things that are expensive to rediscover.

## Topology & access

| Host | Address | Role |
|------|---------|------|
| pi0 | `192.168.68.10` | Media stack: Jellyfin, *arr suite, Transmission, Seerr, Traefik, zigbee2mqtt, Home Assistant |
| pi1 | `192.168.68.11` | Monitoring (Prometheus/Alertmanager/Grafana/blackbox/ping) + NFS storage server (`/mnt/data` SSD) |

- Control node is the owner's Mac (`brew install ansible`); `ssh pi@192.168.68.10`
  works with `~/.ssh/id_ed25519` via `~/.ssh/config`. `ansible.cfg` pins
  `private_key_file = ~/.ssh/personal/id_ed25519`, which does not exist by
  default on a fresh clone — symlink it to the real key or fix the path
  before assuming Ansible auth will work.
- Checkouts: `~/rpi-media-server` on both Pis (branch `main`).

## Deploy flow (canonical)

1. Work on a `feat/...` branch → PR → merge to `main`. (Owner preference:
   no direct commits to `main`.)
2. On the Mac: `git switch main && git pull`. If the clone has the tracked
   hook enabled (`scripts/setup-git-hooks.sh --post-merge`, sets
   `core.hooksPath=.githooks`), `.githooks/post-merge` backgrounds
   `scripts/deploy-after-merge.sh`: `--ff-only` pull on both Pis, targeted
   Ansible tags derived from the changed paths, HEAD verification.
   Log: `~/.local/state/rpi-media-server/post-merge-deploy.log`;
   failures also send a Telegram alert.
3. Manual equivalent / catch-up if the hook didn't fire:
   ```sh
   ssh pi@192.168.68.11 'cd ~/rpi-media-server && git pull --ff-only origin main'
   ssh pi@192.168.68.10 'cd ~/rpi-media-server && git pull --ff-only origin main'
   cd ansible
   ansible-playbook playbooks/deploy.yaml -l pi1 --tags alertmanager,peer_watch --vault-password-file .vault_pass
   ansible-playbook playbooks/deploy.yaml -l pi0 --tags docker,peer_watch --vault-password-file .vault_pass
   ```
   Adjust tags to the change; success gate is `failed=0` in the recap.

**Never auto-discard local changes on a Pi.** pi0's tracked
`config/zigbee2mqtt/configuration.yaml` is rewritten by the container at
runtime, so dirty tree there is normal. A ff-pull that overlaps a dirty
file fails loudly on purpose — reconcile manually, then re-run the deploy.

## Vault & secrets — hard rules

- `ansible/inventory/group_vars/all/vault.yaml` is committed **encrypted
  only** (CI enforces). The password is **not** in the repo: on the Mac it
  lives at `~/.vault_pass` (mode 600; `ansible/.vault_pass` symlinks to it).
  Never print, commit, or log the password or decrypted values. Redact
  `apikey`/`passkey` query params when reading Sonarr/Jackett logs.
- If the vault password is lost again: it is unrecoverable (AES-256).
  Rebuild from `vault.yaml.example` with a new password. Telegram values
  are recoverable from pi1's deployed files without printing them:
  `config/alertmanager/telegram_bot_token` (0400 `nobody`, needs sudo;
  pipe it file-to-file) and `chat_id` in the rendered `alertmanager.yml`.
  Non-Telegram keys are placeholders supplied via `docker/.env.private`
  (gitignored, lives only on the Pis).
- `docker/.env` is tracked on purpose — non-secret defaults (image tags,
  hosts, ports). Secrets split into `docker/.env.private`.

## Gotchas (learned the hard way)

- **Compose bind mounts must be relative (`../config/...`), never
  `${PWD}/../config/...`.** Ansible's `command` module sets the working
  directory but not the `PWD` env var, so `${PWD}` resolved under the ssh
  user's home (`/home/config/...`): Home Assistant failed to start and
  Traefik/Prometheus/Alertmanager silently got empty config dirs. Relative
  mounts resolve from the compose file's directory for any invoker.
- **pi0 `docker compose pull` can wedge for 20+ min** under SD-card IO load
  (tell: all health checks timing out at once). Diagnose without guessing:
  `du -sh /var/lib/docker/tmp` flat + near-zero `eth0` rx growth in
  `/proc/net/dev` + flat `write_bytes` in `/proc/$(pgrep -x dockerd)/io`.
  `docker compose stop` unblocks layer extraction (~8 MB/s after), but
  several containers get SIGKILL (137) — expect to verify services after.
  Disk was at 90%; prune dangling images when stable.
- **Alertmanager → Telegram is tuned for a human, not a pager**
  (`ansible/roles/alertmanager/defaults`): `group_by: [alertname, instance]`,
  `group_wait 30s`, `group_interval 30m`, `repeat_interval 24h`. Don't
  revert to 1m/3h defaults without a reason.
- **`scripts/auto_pull.sh` cron is deliberately disabled**
  (`docker_auto_update_enabled: false`): pi0's runtime-dirty tree makes its
  `git pull` under `set -e` die silently, and its `down`/`up -d` full-stack
  bounce is disruptive. Only re-enable after untracking runtime-rewritten
  files (zigbee2mqtt config, HA `scenes.yaml`) and adding a staleness alert
  — see `ansible/roles/docker/tasks/auto_update.yaml`.
- **CI** (reviewdog): yamllint (`.yamllint`), shellcheck, ansible-lint,
  all `fail_level: warning`, plus the vault-encrypted check. Indentation
  errors fail the build; a few pre-existing comment-spacing warnings in
  `docker-compose.pi0.yaml` do not. Run
  `yamllint -c .yamllint docker/docker-compose.pi0.yaml docker/docker-compose.pi1.yaml`
  before pushing compose changes.

## Verification habits

After any deploy: both Pis' `git rev-parse HEAD` == the merge commit,
`docker ps` counts sane (pi0: 19, pi1: 7), Alertmanager
`curl 127.0.0.1:9093/-/healthy` on pi1, and spot-check
`docker inspect` restart counts for any container that was recreated.
