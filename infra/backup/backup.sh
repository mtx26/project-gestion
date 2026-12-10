#!/usr/bin/env bash
set -euo pipefail

BACKUP_DIR=/backups
RCLONE_CONF=/config/rclone/rclone.conf
INTERVAL_SECONDS=$(( ${BACKUP_INTERVAL_HOURS:-24} * 3600 ))
RETENTION_DAYS=${BACKUP_RETENTION_DAYS:-14}
# GDRIVE_REMOTE: former name, still accepted.
REMOTE=${RCLONE_REMOTE:-${GDRIVE_REMOTE:-}}

if [ -z "$REMOTE" ]; then
  echo "[backup] ERROR: RCLONE_REMOTE is not set (e.g. project-gestion:project-gestion-backups)." >&2
  exit 1
fi

umask 077
mkdir -p "$BACKUP_DIR" "$(dirname "$RCLONE_CONF")"

if [ -s /run/secrets/db_password ]; then
  export PGPASSWORD
  PGPASSWORD=$(cat /run/secrets/db_password)
fi

if [ -s /run/secrets/rclone_config_b64 ]; then
  base64 -d /run/secrets/rclone_config_b64 > "$RCLONE_CONF"
elif [ -n "${RCLONE_CONFIG_B64:-}" ]; then
  echo "$RCLONE_CONFIG_B64" | base64 -d > "$RCLONE_CONF"
fi

if [ ! -s "$RCLONE_CONF" ]; then
  echo "[backup] ERROR: $RCLONE_CONF is missing or empty. Configure the rclone_config_b64 secret or RCLONE_CONFIG_B64." >&2
  exit 1
fi
chmod 600 "$RCLONE_CONF"

RETRIES=${BACKUP_RETRIES:-5}
RETRY_DELAY_SECONDS=${BACKUP_RETRY_DELAY_SECONDS:-60}

# Writes the dump to a temporary name and only renames it once pg_dump and gzip
# both succeeded, so a failed dump never leaves a .sql.gz behind.
dump_to() {
  local file=$1 tmp="$1.partial"
  if pg_dump | gzip > "$tmp" && gzip -t "$tmp"; then
    mv "$tmp" "$file"
  else
    rm -f "$tmp"
    return 1
  fi
}

# Note: run_backup is called from `run_backup || ...`, a context in which bash
# ignores `set -e`. Every step must therefore check its own exit status.
run_backup() {
  local ts file attempt=1
  ts=$(date +%Y%m%d-%H%M%S)
  file="$BACKUP_DIR/project_gestion-$ts.sql.gz"

  echo "[backup] $(date -Iseconds) Dumping database..."
  until dump_to "$file"; do
    if [ "$attempt" -ge "$RETRIES" ]; then
      echo "[backup] ERROR: pg_dump failed after $attempt attempts, keeping existing backups." >&2
      return 1
    fi
    echo "[backup] pg_dump failed (attempt $attempt/$RETRIES), retrying in ${RETRY_DELAY_SECONDS}s..." >&2
    attempt=$((attempt + 1))
    sleep "$RETRY_DELAY_SECONDS"
  done

  echo "[backup] Uploading to $REMOTE..."
  if ! rclone copy "$file" "$REMOTE" --config "$RCLONE_CONF"; then
    echo "[backup] ERROR: upload failed, keeping existing backups." >&2
    return 1
  fi

  echo "[backup] Pruning local backups older than ${RETENTION_DAYS}d..."
  find "$BACKUP_DIR" -name '*.sql.gz' -mtime +"$RETENTION_DAYS" -delete || return 1

  echo "[backup] Pruning remote backups older than ${RETENTION_DAYS}d..."
  rclone delete "$REMOTE" --min-age "${RETENTION_DAYS}d" --config "$RCLONE_CONF" || return 1

  echo "[backup] Done."
}

# `backup.sh --once`: run a single backup and exit with its status.
if [ "${1:-}" = "--once" ]; then
  run_backup
  exit
fi

while true; do
  run_backup || echo "[backup] FAILED at $(date -Iseconds)" >&2
  sleep "$INTERVAL_SECONDS"
done
