# BTOP Monitor

btop-style system monitor **plasmoid** for **KDE Plasma 6**.

CPU · memory · disks · network · processes · GPU · temps — desktop widget with a local Python daemon for rich process/disk data.

## Features

### Core
- CPU (per-core usage, temps, frequencies), memory/swap, dual GPU (AMD + NVIDIA)
- Disks: physical diskio (model, transport, busy%), filesystems, unmounted partitions, btrfs summary
- Network: per-iface rates, session totals, top talkers (`ss`)
- Process table: interval CPU%, IO, state, tags (flatpak/docker), pin, expand, kill
- Smooth sparklines (shared scale for net/disk up & down)

### Extra
- Temps strip + mini history (cpu / nvme)
- GPU usage + VRAM sparklines
- Battery / UPS (including HID mouse battery when exposed)
- Fans (when hwmon exposes them)
- Session spike peaks + alert history
- Pause (button + optional pause-on-hover)
- Daemon offline banner
- Dense mode, high-contrast theme
- Interface / mount filters (config)
- Copy stats + export config JSON

## Requirements

- **KDE Plasma 6** (`kpackagetool6`, plasmashell)
- **Python 3.10+**
- **systemd** (user unit for the daemon)
- Optional: `nvidia-smi` (NVIDIA GPU), `btrfs-progs`, `docker` (container tags)

## Install

```bash
git clone https://github.com/Callummadden/btop-monitor.git
cd btop-monitor
./install.sh
kquitapp6 plasmashell; plasmashell &
```

Then: desktop → **Add Widgets…** → search **BTOP Monitor**.

`install.sh` will:
1. Copy the plasmoid to `~/.local/share/plasma/plasmoids/com.callum.btopmonitor`
2. Enable a user systemd unit: `btop-proc-daemon.service`
3. Health-check the local API on `http://127.0.0.1:18765/`

### Daemon

```bash
systemctl --user status btop-proc-daemon
journalctl --user -u btop-proc-daemon -f
```

| | |
|---|---|
| API | `http://127.0.0.1:18765/` |
| Health | `http://127.0.0.1:18765/health` |
| Auth token | `$XDG_RUNTIME_DIR/btop-monitor/token` (local kill/actions only) |

### Update

```bash
cd btop-monitor
git pull
./install.sh
kquitapp6 plasmashell; plasmashell &
```

### Uninstall

```bash
systemctl --user disable --now btop-proc-daemon.service
rm -f ~/.config/systemd/user/btop-proc-daemon.service
systemctl --user daemon-reload
rm -rf ~/.local/share/plasma/plasmoids/com.callum.btopmonitor
kquitapp6 plasmashell; plasmashell &
```

## Configure

Right-click widget → **Configure BTOP Monitor…**

Toolbar: **pause** · **copy** · **cfg** (export JSON) · **btop**

## Project layout

```
btop-monitor/
├── metadata.json              # Plasma package metadata
├── install.sh                 # Install / update helper
├── contents/
│   ├── ui/main.qml            # Widget UI
│   ├── ui/SparkLine.qml
│   ├── ui/config/             # Settings UI
│   ├── config/                # Config schema
│   └── scripts/proc_daemon.py # Local stats + process daemon
└── README.md
```

## Development

Edit files in this repo, then:

```bash
./install.sh
# QML changes need a plasmashell restart:
kquitapp6 plasmashell; plasmashell &
# Daemon-only changes: systemctl --user restart btop-proc-daemon
```

## License

[GPL-3.0](LICENSE)
