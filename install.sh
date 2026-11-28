#!/usr/bin/env bash
# Install the systemd user timer/service for this downloader.
set -euo pipefail

DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
UNIT=daydrop
if [[ -f "$DIR/config.env" ]]; then
  . "$DIR/config.env"
fi
UNIT="${UNIT:-daydrop}"

U_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
mkdir -p "$U_DIR"

chmod +x "$DIR/downloader.sh" "$DIR/browser-cookie-helper.js"

cat > "$U_DIR/$UNIT.service" <<EOF
[Unit]
Description=Boot chunk downloader
After=network-online.target graphical-session.target

[Service]
Type=oneshot
ExecStart="$DIR/downloader.sh"
WorkingDirectory="$DIR"
Nice=19
IOSchedulingClass=idle
TimeoutStartSec=infinity
StandardOutput=null
StandardError=journal

EOF

cat > "$U_DIR/$UNIT.timer" <<EOF
[Unit]
Description=Run chunk downloader shortly after login

[Timer]
OnBootSec=90s
AccuracySec=30s

[Install]
WantedBy=timers.target
EOF

systemctl --user daemon-reload
systemctl --user enable "$UNIT.timer"

echo "Enabled $UNIT.timer"
echo "Files: $U_DIR/$UNIT.{service,timer}"
echo "Start now with: systemctl --user start $UNIT.service"
