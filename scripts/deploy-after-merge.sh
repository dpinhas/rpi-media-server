#!/usr/bin/env bash
# Post-merge deploy: pull the new main commit on both Pis, then run
# targeted Ansible tags (derived from the changed paths) from this Mac.
#
# Normally invoked in the background by .githooks/post-merge; can also be
# run manually in the foreground. Pi pulls are --ff-only: if a Pi's tree
# is dirty in a file the merge touches, the pull fails loudly and nothing
# is discarded automatically - reconcile manually, then re-run this.

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_PATH="$SCRIPT_DIR/$(basename "${BASH_SOURCE[0]}")"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/rpi-media-server"
LOG_FILE="$STATE_DIR/post-merge-deploy.log"
LOCK_DIR="$STATE_DIR/deploy.lock.d"
VAULT_PASS_FILE="$REPO_DIR/ansible/.vault_pass"
VAULT_FILE="$REPO_DIR/ansible/inventory/group_vars/all/vault.yaml"

# Values may be handed down from a --background parent.
BACKGROUND=0
DRY_RUN="${_DEPLOY_DRY_RUN:-0}"
FROM_REV="${_DEPLOY_FROM:-}"
TO_REV="${_DEPLOY_TO:-}"
ONLY_HOST="${_DEPLOY_ONLY:-}"
POST_MERGE_HOOK="${POST_MERGE_HOOK:-0}"

usage() {
  echo "Usage: $SCRIPT_PATH [--background] [--dry-run] [--only pi0|pi1] [--from REV] [--to REV]" >&2
}

while [ $# -gt 0 ]; do
  case "$1" in
    --background) BACKGROUND=1 ;;
    --foreground) BACKGROUND=0 ;;
    --dry-run) DRY_RUN=1 ;;
    --only)
      [ $# -ge 2 ] || { usage; exit 2; }
      ONLY_HOST="$2"; shift ;;
    --from)
      [ $# -ge 2 ] || { usage; exit 2; }
      FROM_REV="$2"; shift ;;
    --to)
      [ $# -ge 2 ] || { usage; exit 2; }
      TO_REV="$2"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown argument: $1" >&2; usage; exit 2 ;;
  esac
  shift
done

case "$ONLY_HOST" in
  ""|pi0|pi1) ;;
  *) echo "--only must be pi0 or pi1" >&2; exit 2 ;;
esac

mkdir -p "$STATE_DIR"

# Background mode (from the hook): relaunch detached, log to file, return.
if [ "$BACKGROUND" = 1 ]; then
  _DEPLOY_DRY_RUN="$DRY_RUN" _DEPLOY_FROM="$FROM_REV" _DEPLOY_TO="$TO_REV" \
  _DEPLOY_ONLY="$ONLY_HOST" POST_MERGE_HOOK="$POST_MERGE_HOOK" \
    nohup "$SCRIPT_PATH" --foreground >>"$LOG_FILE" 2>&1 &
  echo "post-merge deploy started in background (pid $!, log: $LOG_FILE)" >&2
  exit 0
fi

# Foreground output routing is handled at the invocation site below:
# tty -> tee to log file + terminal; non-tty (background child) -> stdout
# is already the log file.

log() { printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }

acquire_lock() {
  if mkdir "$LOCK_DIR" 2>/dev/null; then
    printf '%s\n' "$$" >"$LOCK_DIR/pid"
    return 0
  fi
  local pid=""
  [ -f "$LOCK_DIR/pid" ] && pid="$(cat "$LOCK_DIR/pid")"
  if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
    log "deploy already running (pid $pid); skipping"
    return 1
  fi
  log "removing stale deploy lock (pid ${pid:-unknown})"
  rm -rf "$LOCK_DIR"
  mkdir "$LOCK_DIR" && printf '%s\n' "$$" >"$LOCK_DIR/pid"
}

if ! acquire_lock; then
  exit 0
fi
trap 'rm -rf "$LOCK_DIR"' EXIT

host_ip() {
  # Keep in sync with ansible/inventory/hosts.yaml.
  case "$1" in
    pi0) echo "192.168.68.10" ;;
    pi1) echo "192.168.68.11" ;;
  esac
}

TAGS=""
add_tag() {
  case ",$TAGS," in
    *",$1,"*) ;;
    *) TAGS="${TAGS:+$TAGS,}$1" ;;
  esac
}

compute_tags() {
  # $1 = host, $2 = newline-separated changed paths
  local host="$1" changed="$2" file
  TAGS=""
  while IFS= read -r file; do
    [ -n "$file" ] || continue
    case "$file" in
      ansible/roles/common/*) add_tag common ;;
      ansible/roles/nfs/*) add_tag nfs ;;
      ansible/roles/docker/*) add_tag docker ;;
      docker/*) add_tag docker ;;
      scripts/auto_pull.sh) add_tag docker ;;
      ansible/roles/alertmanager/*|config/alertmanager/*)
        [ "$host" = pi1 ] && add_tag alertmanager ;;
      ansible/roles/peer_watch/*) add_tag peer_watch ;;
      ansible/inventory/*)
        # Inventory/vault changes can affect any role.
        add_tag common; add_tag nfs; add_tag docker; add_tag peer_watch
        [ "$host" = pi1 ] && add_tag alertmanager ;;
      config/*) add_tag docker ;;
    esac
  done <<EOF
$changed
EOF
}

notify_failure() {
  # Best-effort Telegram alert via the vault bot. Never prints secrets.
  [ "$DRY_RUN" = 0 ] || return 0
  [ -f "$VAULT_PASS_FILE" ] || return 0
  command -v ansible-vault >/dev/null 2>&1 || return 0
  local content token chat_id
  content="$(ansible-vault view --vault-password-file "$VAULT_PASS_FILE" "$VAULT_FILE" 2>/dev/null)" || return 0
  token="$(printf '%s\n' "$content" | grep '^vault_telegram_bot_token:' | sed -e 's/^[^:]*: *//' -e 's/^"//' -e 's/"$//')"
  chat_id="$(printf '%s\n' "$content" | grep '^vault_telegram_chat_id:' | sed -e 's/^[^:]*: *//' | grep -E '^-?[0-9]+$' || true)"
  unset content
  if [ -n "$token" ] && [ -n "$chat_id" ]; then
    curl -fsS -m 15 -o /dev/null \
      "https://api.telegram.org/bot${token}/sendMessage" \
      --data-urlencode "chat_id=${chat_id}" \
      --data-urlencode "text=⚠️ Post-merge deploy failed: $1 (log: $LOG_FILE on Mac)" \
      >/dev/null 2>&1 || true
  fi
  unset token chat_id
}

FAILURES=""
note_failure() {
  FAILURES="${FAILURES:+$FAILURES; }$1"
  log "FAIL: $1"
}

deploy_host() {
  local host="$1" ip from_sha pi_branch pi_head changed
  ip="$(host_ip "$host")"
  log "=== $host ($ip) ==="

  # Base revision for the changed-paths diff.
  if [ -n "$FROM_REV" ]; then
    from_sha="$(git -C "$REPO_DIR" rev-parse "$FROM_REV" 2>/dev/null)" || {
      note_failure "$host: cannot resolve --from $FROM_REV"; return 1; }
  else
    from_sha="$(ssh -o BatchMode=yes -o ConnectTimeout=10 "pi@$ip" \
      'git -C ~/rpi-media-server rev-parse HEAD' 2>/dev/null)" || {
      note_failure "$host: cannot read HEAD over ssh"; return 1; }
  fi
  log "$host at ${from_sha:0:7}, target ${TARGET_SHA:0:7}"

  pi_branch="$(ssh -o BatchMode=yes -o ConnectTimeout=10 "pi@$ip" \
    'git -C ~/rpi-media-server branch --show-current' 2>/dev/null)"
  if [ "$pi_branch" != "main" ]; then
    note_failure "$host: checkout is on branch '${pi_branch:-unknown}', expected main"
    return 1
  fi

  if [ "$DRY_RUN" = 1 ]; then
    log "[dry-run] would run on $host: git pull --ff-only origin main"
  else
    if ! ssh -o BatchMode=yes -o ConnectTimeout=10 "pi@$ip" \
        'cd ~/rpi-media-server && git pull --ff-only origin main'; then
      log "$host dirty tracked files (pull may have failed on these):"
      ssh -o BatchMode=yes -o ConnectTimeout=10 "pi@$ip" \
        'git -C ~/rpi-media-server status --porcelain' 2>/dev/null | sed 's/^/  /'
      note_failure "$host: git pull failed (dirty tree?); reconcile manually, nothing discarded"
      return 1
    fi
  fi

  pi_head="$(ssh -o BatchMode=yes -o ConnectTimeout=10 "pi@$ip" \
    'git -C ~/rpi-media-server rev-parse HEAD' 2>/dev/null)"
  if [ "$DRY_RUN" = 0 ] && [ "$pi_head" != "$TARGET_SHA" ]; then
    note_failure "$host: HEAD after pull is ${pi_head:0:7}, expected ${TARGET_SHA:0:7}"
    return 1
  fi

  changed="$(git -C "$REPO_DIR" diff --name-only "$from_sha" "$TARGET_SHA")"
  compute_tags "$host" "$changed"
  if [ -z "$TAGS" ]; then
    log "$host: no deployable changes between ${from_sha:0:7} and ${TARGET_SHA:0:7}; skipping Ansible"
    return 0
  fi
  log "$host: changed paths map to Ansible tags: $TAGS"

  if [ "$DRY_RUN" = 1 ]; then
    log "[dry-run] would run: (cd ansible && ansible-playbook playbooks/deploy.yaml -l $host --tags $TAGS --vault-password-file .vault_pass)"
    return 0
  fi
  if [ ! -f "$VAULT_PASS_FILE" ]; then
    note_failure "$host: vault password file missing ($VAULT_PASS_FILE)"
    return 1
  fi
  if (cd "$REPO_DIR/ansible" && ansible-playbook playbooks/deploy.yaml \
        -l "$host" --tags "$TAGS" --vault-password-file .vault_pass); then
    log "$host: Ansible OK"
    return 0
  fi
  note_failure "$host: Ansible failed (tags: $TAGS)"
  return 1
}

# --- main ---------------------------------------------------------------

run_deploy() {
log "post-merge deploy starting (dry_run=$DRY_RUN hook=$POST_MERGE_HOOK)"

CURRENT_BRANCH="$(git -C "$REPO_DIR" branch --show-current)"
if [ "$POST_MERGE_HOOK" = 1 ] && [ "$CURRENT_BRANCH" != "main" ]; then
  log "not on main (branch: $CURRENT_BRANCH); skipping deploy"
  exit 0
fi
if [ "$CURRENT_BRANCH" != "main" ]; then
  log "warning: manual run from branch '$CURRENT_BRANCH' (target is current HEAD)"
fi

TARGET_SHA="$(git -C "$REPO_DIR" rev-parse "${TO_REV:-HEAD}" 2>/dev/null)" || {
  log "cannot resolve target revision '${TO_REV:-HEAD}'"
  exit 1
}
log "target commit: $TARGET_SHA"

if ! command -v ansible-playbook >/dev/null 2>&1; then
  if [ "$DRY_RUN" = 1 ]; then
    log "warning: ansible-playbook not found (dry-run only)"
  else
    note_failure "ansible-playbook not found on this Mac (brew install ansible)"
    notify_failure "$FAILURES"
    exit 1
  fi
fi

HOSTS="pi1 pi0"
[ -n "$ONLY_HOST" ] && HOSTS="$ONLY_HOST"

for host in $HOSTS; do
  deploy_host "$host" || true
done

if [ -n "$FAILURES" ]; then
  log "post-merge deploy FAILED: $FAILURES"
  notify_failure "$FAILURES"
  exit 1
fi
log "post-merge deploy OK for: $HOSTS (target ${TARGET_SHA:0:7})"
}

if [ -t 1 ]; then
  run_deploy 2>&1 | tee -a "$LOG_FILE"
  exit "${PIPESTATUS[0]}"
else
  run_deploy
fi
