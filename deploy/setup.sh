#!/usr/bin/env bash
set -euo pipefail

ORIGINALS_DIR="${1:-/data/tmunot-photos}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [[ "${EUID}" -ne 0 ]]; then
  echo "Please run as root (e.g. sudo $0 [originals_dir])" >&2
  exit 1
fi

# 1. Create unprivileged service user if missing
if ! id -u tmunot >/dev/null 2>&1; then
  useradd --system --no-create-home --shell /usr/sbin/nologin tmunot
  echo "Created system user: tmunot"
fi

# 2. Ensure state and originals directories exist with proper ownership
mkdir -p /var/lib/tmunot /etc/tmunot "${ORIGINALS_DIR}"
chown -R tmunot:tmunot /var/lib/tmunot "${ORIGINALS_DIR}"
chmod 0750 /var/lib/tmunot

# 3. Write /etc/tmunot/config.json only if absent (never overwrite operator config)
if [[ ! -f /etc/tmunot/config.json ]]; then
  cat > /etc/tmunot/config.json <<EOF
{
  "originals_dir": "${ORIGINALS_DIR}",
  "data_dir": "/var/lib/tmunot",
  "listen_addr": "127.0.0.1:3001",
  "secure_cookies": true,
  "quality": 90,
  "gallery_thumbnail_height": 165,
  "preview_max_size": 1200,
  "thumbnail_max_size": 600
}
EOF
  chown root:tmunot /etc/tmunot/config.json
  chmod 0640 /etc/tmunot/config.json
  echo "Created /etc/tmunot/config.json (originals_dir=${ORIGINALS_DIR})"
else
  echo "Keeping existing /etc/tmunot/config.json"
fi

# 4. Install and enable systemd service
install -m 0644 "${SCRIPT_DIR}/tmunot.service" /etc/systemd/system/tmunot.service
systemctl daemon-reload
systemctl enable tmunot
echo "Installed and enabled tmunot.service"
