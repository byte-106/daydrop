#!/usr/bin/env bash
# Disable and remove the systemd user units created by install.sh.
set -euo pipefail

DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
UNIT=daydrop
if [[ -f "$DIR/config.env" ]]; then
  . "$DIR/config.env"
fi
UNIT="${UNIT:-daydrop}"

U_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"

systemctl --user disable --now "$UNIT.timer" 2>/dev/null || true
rm -f "$U_DIR/$UNIT.timer" "$U_DIR/$UNIT.service"
systemctl --user daemon-reload

echo "Removed $UNIT.timer and $UNIT.service (download files were left alone)."
