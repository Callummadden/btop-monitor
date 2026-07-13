#!/usr/bin/env bash
# Install / refresh BTOP Monitor plasmoid + user daemon
set -euo pipefail

PLASMOID_ID="com.callum.btopmonitor"
SRC="$(cd "$(dirname "$0")" && pwd)"
DEST="${HOME}/.local/share/plasma/plasmoids/${PLASMOID_ID}"
UNIT_DIR="${HOME}/.config/systemd/user"
UNIT_FILE="${UNIT_DIR}/btop-proc-daemon.service"
DAEMON="${DEST}/contents/scripts/proc_daemon.py"

echo "==> Installing plasmoid to ${DEST}"
mkdir -p "$(dirname "$DEST")"
if [[ "$SRC" != "$DEST" ]]; then
  rsync -a --delete --exclude '.git' --exclude '__pycache__' "$SRC/" "$DEST/"
else
  echo "    (already in place)"
fi

chmod +x "$DAEMON" 2>/dev/null || true
python3 -m py_compile "$DAEMON"

echo "==> Writing systemd user unit"
mkdir -p "$UNIT_DIR"
cat > "$UNIT_FILE" <<EOF
[Unit]
Description=Btop Process Monitor Daemon
After=graphical-session.target

[Service]
ExecStart=/usr/bin/python3 ${DAEMON}
Restart=always
RestartSec=3

[Install]
WantedBy=default.target
EOF

systemctl --user daemon-reload
systemctl --user enable --now btop-proc-daemon.service

echo "==> Health check"
sleep 0.8
if curl -sf --max-time 2 http://127.0.0.1:18765/health >/dev/null; then
  echo "    daemon OK on :18765"
else
  echo "    WARNING: daemon not responding — check: journalctl --user -u btop-proc-daemon -n 30"
fi

if command -v kpackagetool6 >/dev/null 2>&1; then
  kpackagetool6 -t Plasma/Applet -l 2>/dev/null | grep -F "$PLASMOID_ID" || true
fi

echo
echo "Done. Reload plasmashell for QML:"
echo "  kquitapp6 plasmashell; plasmashell &"
echo "Configure: right-click widget → Configure BTOP Monitor…"
echo "If daemon dies: systemctl --user start btop-proc-daemon"
