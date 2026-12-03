#!/usr/bin/env bash
set -euo pipefail

# Pull-based mirror sync script run on the secondary read-only server (e.g. jlm.rus9n.com).
# Syncs derivatives cache, avatars, video originals, and zembed DB snapshots (in that order)
# from the primary server (padre.rus9n.com).
#
# Configuration via /etc/tmunot/mirror.env or environment variables.

if [[ -f /etc/tmunot/mirror.env ]]; then
    # shellcheck disable=SC1091
    source /etc/tmunot/mirror.env
fi

SOURCE_HOST="${SOURCE_HOST:-padre.rus9n.com}"
SOURCE_USER="${SOURCE_USER:-tmunot-mirror}"
SSH_KEY="${SSH_KEY:-/etc/tmunot/mirror_id_ed25519}"
SOURCE_DATA_DIR="${SOURCE_DATA_DIR:-/var/lib/tmunot}"
SOURCE_ORIGINALS_DIR="${SOURCE_ORIGINALS_DIR:-/media/media2/Tmunot}"
LOCAL_DATA_DIR="${LOCAL_DATA_DIR:-/var/lib/tmunot}"
LOCAL_ORIGINALS_DIR="${LOCAL_ORIGINALS_DIR:-/data/tmunot-photos}"
LOCK_FILE="${LOCK_FILE:-/tmp/tmunot-mirror.lock}"

exec 9>"$LOCK_FILE"
if ! flock -n 9; then
    echo "[mirror] Another sync is already running; skipping."
    exit 0
fi

SSH_OPTS=(
    -i "$SSH_KEY"
    -o BatchMode=yes
    -o ConnectTimeout=15
    -o ServerAliveInterval=10
    -o ServerAliveCountMax=3
    -o StrictHostKeyChecking=yes
)

RSYNC_BASE=(
    rsync -az
    --partial
    --delay-updates
    --delete-after
    --timeout=30
    -e "ssh ${SSH_OPTS[*]}"
)

mkdir -p \
    "$LOCAL_DATA_DIR/cache" \
    "$LOCAL_DATA_DIR/avatars" \
    "$LOCAL_DATA_DIR/db" \
    "$LOCAL_ORIGINALS_DIR"

echo "[mirror] Starting sync from ${SOURCE_USER}@${SOURCE_HOST} ..."

# 1. Derivatives cache (1500px photo previews, 440px thumbnails, 3s video hover clips)
"${RSYNC_BASE[@]}" \
    "${SOURCE_USER}@${SOURCE_HOST}:${SOURCE_DATA_DIR}/cache/" \
    "${LOCAL_DATA_DIR}/cache/"

# 2. User avatars
"${RSYNC_BASE[@]}" \
    "${SOURCE_USER}@${SOURCE_HOST}:${SOURCE_DATA_DIR}/avatars/" \
    "${LOCAL_DATA_DIR}/avatars/"

# 3. Video originals only (needed for full Lightbox playback; skips full-res image originals)
"${RSYNC_BASE[@]}" \
    --prune-empty-dirs \
    --include='*/' \
    --include='*.[mM][pP]4' \
    --include='*.[mM][oO][vV]' \
    --include='*.[mM]4[vV]' \
    --include='*.[wW][eE][bB][mM]' \
    --include='*.[aA][vV][iI]' \
    --exclude='*' \
    "${SOURCE_USER}@${SOURCE_HOST}:${SOURCE_ORIGINALS_DIR}/" \
    "${LOCAL_ORIGINALS_DIR}/"

# 4. Database snapshots LAST so every referenced media file is already present on disk.
#    Excludes WAL files and jwt_secret.bin (each server keeps its own JWT signing secret).
"${RSYNC_BASE[@]}" \
    --include='*.snap.json' \
    --exclude='*' \
    "${SOURCE_USER}@${SOURCE_HOST}:${SOURCE_DATA_DIR}/db/" \
    "${LOCAL_DATA_DIR}/db/"

echo "[mirror] Sync completed successfully."
