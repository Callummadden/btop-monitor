#!/usr/bin/env python3
"""Btop monitor daemon — system stats JSON API for the Plasma widget."""
from __future__ import annotations

import glob
import json
import os
import pwd
import secrets
import signal
import subprocess
import threading
import time
from collections import deque
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from typing import Any

PORT = 18765
INTERVAL = 1.0
HIST_LEN = 80
PROC_DEFAULT = 24
PROC_MAX = 80

RUNTIME_DIR = os.environ.get("XDG_RUNTIME_DIR", f"/tmp/btop-monitor-{os.getuid()}")
TOKEN_DIR = os.path.join(RUNTIME_DIR, "btop-monitor")
TOKEN_FILE = os.path.join(TOKEN_DIR, "token")
HIST_FILE = os.path.join(TOKEN_DIR, "history.json")

# ── Auth ──────────────────────────────────────────────

def ensure_token() -> str:
    os.makedirs(TOKEN_DIR, mode=0o700, exist_ok=True)
    try:
        os.chmod(TOKEN_DIR, 0o700)
    except OSError:
        pass
    if os.path.isfile(TOKEN_FILE):
        try:
            with open(TOKEN_FILE) as f:
                tok = f.read().strip()
            if len(tok) >= 16:
                return tok
        except OSError:
            pass
    tok = secrets.token_hex(24)
    fd = os.open(TOKEN_FILE, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        f.write(tok)
    return tok


AUTH_TOKEN = ensure_token()

# ── Globals ───────────────────────────────────────────

_HZ = os.sysconf("SC_CLK_TCK")
_CPUS = os.cpu_count() or 1
_MY_UID = os.getuid()
_PAGE_SIZE = os.sysconf("SC_PAGE_SIZE")

_current_sort = "cpu"
_sort_desc = True  # True = high→low / Z→A / high pid first for numeric reverse
_proc_limit = PROC_DEFAULT
_cached_data: dict[str, Any] = {}
_data_lock = threading.Lock()

_prev_procs: dict[int, tuple[int, float]] = {}  # pid -> (jiffies, mono_ts)
_prev_io: dict[int, tuple[int, int, float]] = {}  # pid -> (read_b, write_b, mono_ts)
_net_prev: dict[str, tuple[int, int, float]] = {}  # iface -> (rx, tx, ts)
_net_session = {"down": 0, "up": 0}
# sectors_r, sectors_w, io_ticks_ms, mono_ts
_disk_prev: dict[str, tuple[int, int, int, float]] = {}
_rapl_prev: tuple[int, float] | None = None  # (energy_uj, mono_ts)

# Rolling history for sparklines (survives plasmoid reload)
_history: dict[str, deque] = {
    "cpu": deque(maxlen=HIST_LEN),
    "mem": deque(maxlen=HIST_LEN),
    "gpu0": deque(maxlen=HIST_LEN),
    "gpu0_vram": deque(maxlen=HIST_LEN),
    "gpu1": deque(maxlen=HIST_LEN),
    "gpu1_vram": deque(maxlen=HIST_LEN),
    "net_down": deque(maxlen=HIST_LEN),
    "net_up": deque(maxlen=HIST_LEN),
    "disk_read": deque(maxlen=HIST_LEN),
    "disk_write": deque(maxlen=HIST_LEN),
    "cpu_power": deque(maxlen=HIST_LEN),
    "load": deque(maxlen=HIST_LEN),
    "temp_cpu": deque(maxlen=HIST_LEN),
    "temp_nvme": deque(maxlen=HIST_LEN),
}

# Alert state (rate-limit notifications)
_alert_last: dict[str, float] = {}
_alert_cfg = {
    "cpu": 90.0,
    "gpu_temp": 80.0,
    "mem": 90.0,
    "disk": 90.0,
    "notify": False,
}
_alert_history: deque = deque(maxlen=40)
_filters = {
    "hide_ifaces": [],       # exact names to hide
    "show_ifaces": [],       # if non-empty, only these
    "hide_mounts": [],       # mount points to hide
    "show_mounts": [],       # if non-empty, only these
}
_btrfs_cache: list[dict[str, Any]] = []
_btrfs_ts = 0.0
_net_talkers_cache: list[dict[str, Any]] = []
_net_talkers_ts = 0.0
_docker_name_cache: dict[str, str] = {}
_docker_ts = 0.0


def _safe_int(s: Any, default: int = 0) -> int:
    try:
        return int(float(s))
    except (TypeError, ValueError):
        return default


def _safe_float(s: Any, default: float = 0.0) -> float:
    try:
        return float(s)
    except (TypeError, ValueError):
        return default


def _read_text(path: str, default: str = "") -> str:
    try:
        with open(path) as f:
            return f.read().strip()
    except OSError:
        return default


def _read_int(path: str, default: int = 0) -> int:
    return _safe_int(_read_text(path, str(default)), default)


# ── Basic system ──────────────────────────────────────

def get_loadavg() -> str:
    try:
        with open("/proc/loadavg") as f:
            p = f.read().split()
        return f"{p[0]} {p[1]} {p[2]}"
    except OSError:
        return "0.00 0.00 0.00"


def get_uptime() -> str:
    try:
        with open("/proc/uptime") as f:
            secs = float(f.read().split()[0])
        h = int(secs // 3600)
        m = int((secs % 3600) // 60)
        return f"{h}:{m:02d}"
    except (OSError, ValueError, IndexError):
        return "0:00"


def get_hostname() -> str:
    return _read_text("/proc/sys/kernel/hostname", "linux")


def get_cpu_model() -> str:
    try:
        with open("/proc/cpuinfo") as f:
            for line in f:
                if line.startswith("model name"):
                    return line.split(":", 1)[1].strip()
    except OSError:
        pass
    return "Unknown CPU"


def get_mem_info() -> dict[str, Any]:
    """Full /proc/meminfo snapshot (bytes). Plasma sensors often lack available/cached."""
    keys = {
        "MemTotal:": "total",
        "MemFree:": "free",
        "MemAvailable:": "available",
        "Cached:": "cached",
        "Buffers:": "buffers",
        "SwapTotal:": "swap_total",
        "SwapFree:": "swap_free",
        "SReclaimable:": "sreclaimable",
    }
    raw: dict[str, int] = {}
    try:
        with open("/proc/meminfo") as f:
            for line in f:
                for prefix, name in keys.items():
                    if line.startswith(prefix):
                        raw[name] = int(line.split()[1]) * 1024  # kB → B
                        break
    except (OSError, ValueError, IndexError):
        pass
    total = raw.get("total", 0)
    free = raw.get("free", 0)
    available = raw.get("available", 0)
    cached = raw.get("cached", 0) + raw.get("buffers", 0) + raw.get("sreclaimable", 0)
    swap_total = raw.get("swap_total", 0)
    swap_free = raw.get("swap_free", 0)
    # "used" ≈ total − available (matches btop / free -h)
    used = max(0, total - available) if available else max(0, total - free)
    pct = (used / total * 100.0) if total > 0 else 0.0
    return {
        "total": total,
        "used": used,
        "free": free,
        "available": available,
        "cached": cached,
        "swap_total": swap_total,
        "swap_used": max(0, swap_total - swap_free),
        "pct": round(pct, 1),
    }


def get_mem_pct() -> float:
    return float(get_mem_info().get("pct") or 0.0)


def get_cpu_usage_total() -> float:
    """Quick overall CPU% from /proc/stat deltas stored on function attrs."""
    try:
        with open("/proc/stat") as f:
            parts = f.readline().split()
        # user nice system idle iowait irq softirq steal
        nums = [int(x) for x in parts[1:9]]
        idle = nums[3] + nums[4]
        total = sum(nums)
    except (OSError, ValueError, IndexError):
        return 0.0
    prev = getattr(get_cpu_usage_total, "_prev", None)
    get_cpu_usage_total._prev = (idle, total)  # type: ignore[attr-defined]
    if not prev:
        return 0.0
    didle = idle - prev[0]
    dtotal = total - prev[1]
    if dtotal <= 0:
        return 0.0
    return max(0.0, min(100.0, (1.0 - didle / dtotal) * 100.0))


# ── RAPL / CPU power ──────────────────────────────────

def get_cpu_power() -> dict[str, Any]:
    """Package power via powercap energy_uj deltas (AMD uses intel-rapl ABI).

    Note: energy_uj is often root-readable only. Optional one-time fix:
      sudo chmod a+r /sys/class/powercap/intel-rapl:*/energy_uj
      sudo sh -c 'echo 1 > /sys/class/powercap/intel-rapl:0/enabled'
    """
    global _rapl_prev
    candidates = sorted(glob.glob("/sys/class/powercap/intel-rapl:*/energy_uj"))
    # Prefer package-0 over core domains
    path = ""
    for p in candidates:
        parent = os.path.dirname(p)
        name = _read_text(f"{parent}/name")
        if name.startswith("package"):
            path = p
            break
    if not path and candidates:
        path = candidates[0]
    if not path:
        return {"watts": 0.0, "available": False, "hint": "no-rapl"}

    try:
        with open(path) as f:
            energy = int(f.read().strip())
    except (OSError, ValueError):
        return {
            "watts": 0.0,
            "available": False,
            "hint": "rapl-permission (chmod a+r energy_uj)",
        }

    now = time.monotonic()
    watts = 0.0
    available = True
    if _rapl_prev is not None:
        prev_e, prev_t = _rapl_prev
        dt = now - prev_t
        de = energy - prev_e
        if de < 0:
            de = energy
        if dt > 0:
            watts = (de / 1_000_000.0) / dt
            watts = max(0.0, min(watts, 500.0))
    _rapl_prev = (energy, now)
    return {"watts": round(watts, 1), "available": available}


# ── Temps strip ───────────────────────────────────────

def get_temps() -> list[dict[str, Any]]:
    """Curated hwmon temps: CPU, NVMe, RAM, WiFi, etc."""
    out: list[dict[str, Any]] = []
    for hw in sorted(glob.glob("/sys/class/hwmon/hwmon*")):
        name = _read_text(f"{hw}/name", "sensor")
        if name in ("amdgpu", "nvidia"):  # GPUs shown separately
            continue
        if name.startswith("hidpp"):
            continue
        for temp_f in sorted(glob.glob(f"{hw}/temp*_input")):
            base = temp_f[: -len("_input")]
            label = _read_text(f"{base}_label", Path(temp_f).name.replace("_input", ""))
            raw = _read_int(temp_f, 0)
            if raw <= 0:
                continue
            c = raw / 1000.0
            # Skip absurd
            if c < 0 or c > 125:
                continue
            pretty = name
            if name == "k10temp":
                pretty = "cpu"
            elif name == "nvme":
                pretty = "nvme"
            elif name == "spd5118":
                pretty = "dimm"
            elif "wifi" in name or "iwl" in name:
                pretty = "wifi"
            tag = f"{pretty}/{label}" if label and label not in ("temp1", "Composite") else pretty
            if name == "k10temp" and label == "Tctl":
                tag = "cpu"
            elif name == "k10temp" and label.startswith("Tccd"):
                tag = label.lower()
            elif name == "nvme" and label == "Composite":
                tag = "nvme"
            elif name == "nvme":
                continue  # skip secondary nvme sensors
            out.append({"id": tag, "name": tag, "temp": round(c, 1), "chip": name})
    # Dedupe by id preferring first
    seen: set[str] = set()
    uniq = []
    for t in out:
        if t["id"] in seen:
            continue
        seen.add(t["id"])
        uniq.append(t)
    # Prefer a short useful set
    priority = ["cpu", "tccd1", "nvme", "dimm", "wifi"]
    uniq.sort(key=lambda x: (priority.index(x["id"]) if x["id"] in priority else 50, x["id"]))
    return uniq[:6]


# ── Disks (btop-style: physical disks + filesystems + unmounted partitions) ──

# Capacity is slow-changing — cache so the UI doesn't jitter every second
_disk_usage_cache: list[dict[str, Any]] = []
_disk_usage_ts: float = 0.0
_lsblk_cache: dict[str, Any] = {}
_lsblk_ts: float = 0.0
DISK_USAGE_TTL = 30.0
LSBLK_TTL = 15.0

# name -> (read_ema, write_ema, busy_ema)
_disk_io_smooth: dict[str, tuple[float, float, float]] = {}


def _lsblk_tree() -> dict[str, Any]:
    """lsblk inventory: disks, partitions, models, mountpoints."""
    global _lsblk_cache, _lsblk_ts
    now = time.monotonic()
    if _lsblk_cache and now - _lsblk_ts < LSBLK_TTL:
        return _lsblk_cache
    try:
        r = subprocess.run(
            [
                "lsblk", "-J", "-b",
                "-o", "NAME,PATH,SIZE,TYPE,FSTYPE,MOUNTPOINT,MOUNTPOINTS,LABEL,UUID,MODEL,TRAN,ROTA,PKNAME,HOTPLUG,STATE",
            ],
            capture_output=True, text=True, timeout=5,
        )
        if r.returncode == 0 and r.stdout.strip():
            _lsblk_cache = json.loads(r.stdout)
            _lsblk_ts = now
            return _lsblk_cache
    except (OSError, subprocess.SubprocessError, json.JSONDecodeError, ValueError):
        pass
    return _lsblk_cache or {"blockdevices": []}


def _iter_block_nodes(nodes: list | None = None, parent: str | None = None):
    if nodes is None:
        nodes = (_lsblk_tree().get("blockdevices") or [])
    for n in nodes:
        yield n, parent
        kids = n.get("children") or []
        if kids:
            yield from _iter_block_nodes(kids, n.get("name"))


def get_physical_disks() -> list[dict[str, Any]]:
    """Whole disks (sda, nvme0n1, zram…) with model/size/transport — like btop diskio list."""
    disks = []
    for n, _ in _iter_block_nodes():
        if n.get("type") not in ("disk", "rom"):
            continue
        name = n.get("name") or ""
        if not name or name.startswith("loop"):
            continue
        # Count partitions / mount status
        parts = []
        for ch in (n.get("children") or []):
            mps = ch.get("mountpoints") or []
            if not mps and ch.get("mountpoint"):
                mps = [ch.get("mountpoint")]
            mps = [m for m in mps if m]
            parts.append({
                "name": ch.get("name"),
                "size": int(ch.get("size") or 0),
                "fstype": ch.get("fstype") or "",
                "label": ch.get("label") or "",
                "mounts": mps,
                "uuid": (ch.get("uuid") or "")[:8],
            })
        disks.append({
            "device": name,
            "path": n.get("path") or f"/dev/{name}",
            "size": int(n.get("size") or 0),
            "model": (n.get("model") or "").strip() or name,
            "tran": n.get("tran") or ("zram" if name.startswith("zram") else ""),
            "rota": bool(n.get("rota")),
            "hotplug": bool(n.get("hotplug")),
            "fstype": n.get("fstype") or "",  # swap for zram
            "mounts": [m for m in (n.get("mountpoints") or []) if m],
            "partitions": parts,
            "part_count": len(parts),
            "mounted_parts": sum(1 for p in parts if p["mounts"]),
        })
    # Prefer real storage first, zram last
    disks.sort(key=lambda d: (1 if d["device"].startswith("zram") else 0, d["device"]))
    return disks


def get_disk_usage() -> list[dict[str, Any]]:
    """Mounted filesystems (btop disks box) — more complete than / + /home + /boot only."""
    global _disk_usage_cache, _disk_usage_ts
    now = time.monotonic()
    if _disk_usage_cache and (now - _disk_usage_ts) < DISK_USAGE_TTL:
        return _disk_usage_cache

    skip_fs = {
        "tmpfs", "devtmpfs", "squashfs", "overlay", "proc", "sysfs", "devpts",
        "cgroup", "cgroup2", "pstore", "bpf", "tracefs", "debugfs", "securityfs",
        "hugetlbfs", "mqueue", "fusectl", "configfs", "rpc_pipefs", "binfmt_misc",
        "autofs", "efivarfs", "ramfs", "nsfs", "portal",
    }
    # Always keep these if present
    prefer = {"/", "/home", "/boot", "/boot/efi", "/var", "/usr", "/opt", "/data", "/mnt"}
    # btrfs subvols that duplicate the same stats as /
    btrfs_noise = {"/root", "/srv", "/var/cache", "/var/log", "/var/tmp"}
    disks: list[dict[str, Any]] = []
    try:
        result = subprocess.run(
            ["df", "-B1", "--output=source,target,fstype,size,used,avail,pcent"],
            capture_output=True, text=True, timeout=5,
        )
        if result.returncode != 0:
            return _disk_usage_cache
        for line in result.stdout.strip().split("\n")[1:]:
            parts = line.split()
            if len(parts) < 7:
                continue
            source, mount, fstype = parts[0], parts[1], parts[2]
            if fstype in skip_fs or fstype.startswith("fuse."):
                continue
            if mount.startswith(("/run", "/sys", "/proc", "/dev", "/snap")):
                continue
            # Keep prefer mounts, top-level, /mnt|/media, and other real block devices
            top_level = mount.count("/") == 1
            under_mnt = mount.startswith(("/mnt/", "/media/", "/data/", "/games/", "/storage/"))
            is_block = source.startswith("/dev/")
            if mount in btrfs_noise:
                continue
            if mount not in prefer and not top_level and not under_mnt and not is_block:
                continue
            # Skip deep bind-ish paths beyond 2 levels unless prefer/mnt
            if mount.count("/") > 2 and mount not in prefer and not under_mnt:
                continue
            try:
                total, used, avail = int(parts[3]), int(parts[4]), int(parts[5])
                pct = int(parts[6].rstrip("%"))
            except ValueError:
                continue
            dev_name = source.split("/")[-1]
            # Map partition → parent disk when possible
            parent = ""
            for n, pk in _iter_block_nodes():
                if n.get("name") == dev_name:
                    parent = pk or ""
                    break
            disks.append({
                "mount": mount,
                "device": dev_name,
                "source": source,
                "parent": parent,
                "fstype": fstype,
                "total": total,
                "used": used,
                "avail": avail,
                "pct": pct,
                "label": "",
            })
    except (OSError, subprocess.SubprocessError):
        return _disk_usage_cache

    # Attach labels from lsblk
    label_by_name = {}
    for n, _ in _iter_block_nodes():
        if n.get("label"):
            label_by_name[n.get("name")] = n.get("label")
    for d in disks:
        d["label"] = label_by_name.get(d["device"], "")

    # Keep important mounts even when they share one btrfs volume (/, /home).
    # Dedupe only less-important clones of the same stats.
    keep_always = {"/", "/home", "/boot", "/boot/efi", "/var", "/usr", "/opt", "/data"}
    by_key: dict[tuple, list] = {}
    for d in disks:
        key = (d["device"], d["total"], d["used"])
        by_key.setdefault(key, []).append(d)

    final = []
    for key, group in by_key.items():
        important = [d for d in group if d["mount"] in keep_always]
        if important:
            final.extend(important)
        else:
            # one representative (shortest path)
            group.sort(key=lambda d: (len(d["mount"]), d["mount"]))
            final.append(group[0])

    final.sort(
        key=lambda d: (
            0 if d["mount"] in ("/", "/home") else 1 if d["mount"] in ("/boot", "/boot/efi") else 2,
            d["mount"],
        ),
    )
    _disk_usage_cache = final
    _disk_usage_ts = now
    return _disk_usage_cache


def get_unmounted_partitions() -> list[dict[str, Any]]:
    """Partitions with a filesystem but no mount (e.g. Windows NTFS on nvme) — btop still lists these disks."""
    out = []
    for n, parent in _iter_block_nodes():
        if n.get("type") != "part":
            continue
        fstype = n.get("fstype") or ""
        if not fstype or fstype in ("swap",):
            continue
        mps = [m for m in (n.get("mountpoints") or []) if m]
        if n.get("mountpoint"):
            mps.append(n["mountpoint"])
        mps = [m for m in mps if m and m != "[SWAP]"]
        if mps:
            continue  # mounted — covered by get_disk_usage
        out.append({
            "device": n.get("name") or "",
            "parent": parent or "",
            "size": int(n.get("size") or 0),
            "fstype": fstype,
            "label": n.get("label") or "",
            "uuid": (n.get("uuid") or "")[:13],
            "path": n.get("path") or "",
        })
    return out


def get_disk_io() -> list[dict[str, Any]]:
    """Per-disk read/write rates + util% from /proc/diskstats (btop diskio)."""
    global _disk_prev, _disk_io_smooth
    now = time.monotonic()
    results = []
    seen_now: set[str] = set()
    alpha = 0.35

    # Build model map from lsblk
    models = {}
    sizes = {}
    trans = {}
    for n, _ in _iter_block_nodes():
        if n.get("type") == "disk":
            name = n.get("name") or ""
            models[name] = (n.get("model") or "").strip()
            sizes[name] = int(n.get("size") or 0)
            trans[name] = n.get("tran") or ("zram" if name.startswith("zram") else "")

    try:
        with open("/proc/diskstats") as f:
            for line in f:
                p = line.split()
                if len(p) < 14:
                    continue
                name = p[2]
                # Whole disks only (btop diskio box); zram is swap (shown under mem)
                if name.startswith(("loop", "ram", "fd", "zram")):
                    continue
                if "p" in name and (name.startswith("nvme") or name.startswith("mmcblk")):
                    # nvme0n1p1 — partition
                    continue
                if name.startswith(("sd", "hd", "vd", "xvd")) and name[-1].isdigit():
                    continue  # sda1
                if name.startswith("dm-") or name.startswith("md") and name[2:].isdigit():
                    # skip md partitions pattern; allow md0 as array
                    if name.startswith("dm-"):
                        continue

                try:
                    sectors_r = int(p[5])
                    sectors_w = int(p[9])
                    io_ticks = int(p[12]) if len(p) > 12 else 0  # ms spent doing I/O
                except ValueError:
                    continue

                seen_now.add(name)
                read_bps = write_bps = busy = 0.0
                prev = _disk_prev.get(name)
                if prev:
                    pr, pw, pticks, pts = prev
                    dt = now - pts
                    if dt > 0:
                        read_bps = max(0.0, (sectors_r - pr) * 512 / dt)
                        write_bps = max(0.0, (sectors_w - pw) * 512 / dt)
                        # util% ≈ Δio_ticks / Δt_ms
                        busy = max(0.0, min(100.0, (io_ticks - pticks) / (dt * 1000.0) * 100.0))
                _disk_prev[name] = (sectors_r, sectors_w, io_ticks, now)

                sr, sw, sb = _disk_io_smooth.get(name, (0.0, 0.0, 0.0))
                sr = alpha * read_bps + (1 - alpha) * sr
                sw = alpha * write_bps + (1 - alpha) * sw
                sb = alpha * busy + (1 - alpha) * sb
                if sr < 512:
                    sr *= 0.5
                if sw < 512:
                    sw *= 0.5
                _disk_io_smooth[name] = (sr, sw, sb)

                results.append({
                    "device": name,
                    "model": models.get(name, ""),
                    "size": sizes.get(name, 0),
                    "tran": trans.get(name, ""),
                    "read": int(round(sr)),
                    "write": int(round(sw)),
                    "busy": round(sb, 1),
                })
    except (OSError, ValueError):
        pass

    for k in list(_disk_prev.keys()):
        if k not in seen_now:
            del _disk_prev[k]
            _disk_io_smooth.pop(k, None)

    # Always surface known physical disks even if quiet (skip zram — swap lives under mem)
    have = {r["device"] for r in results}
    for d in get_physical_disks():
        dev = d["device"]
        if dev in have or dev.startswith(("loop", "zram", "ram")):
            continue
        results.append({
            "device": dev,
            "model": d.get("model") or "",
            "size": d.get("size") or 0,
            "tran": d.get("tran") or "",
            "read": 0,
            "write": 0,
            "busy": 0.0,
        })

    results.sort(key=lambda d: (-(d["read"] + d["write"]), d["device"]))
    return results[:12]


# ── Network ───────────────────────────────────────────

def get_network() -> dict[str, Any]:
    global _net_prev, _net_session
    now = time.monotonic()
    ifaces = []
    total_down = total_up = 0
    rate_down = rate_up = 0.0
    try:
        with open("/proc/net/dev") as f:
            for line in f:
                line = line.strip()
                if not line or line.startswith("Inter") or line.startswith("face"):
                    continue
                parts = line.split()
                if len(parts) < 10:
                    continue
                iface = parts[0].rstrip(":")
                if iface == "lo":
                    continue
                rx, tx = int(parts[1]), int(parts[9])
                total_down += rx
                total_up += tx
                rd = ru = 0.0
                prev = _net_prev.get(iface)
                if prev:
                    prx, ptx, pts = prev
                    dt = now - pts
                    if dt > 0:
                        drx, dtx = rx - prx, tx - ptx
                        if drx >= 0:
                            rd = drx / dt
                        if dtx >= 0:
                            ru = dtx / dt
                        if 0 <= drx < (1 << 62):
                            # session totals only count positive deltas once globally later
                            pass
                _net_prev[iface] = (rx, tx, now)
                rate_down += rd
                rate_up += ru
                # Hide idle virtual bridges / veth unless transferring
                virtual = iface.startswith(("br-", "veth", "docker", "virbr", "tun", "tap"))
                if virtual and rd + ru < 256:
                    continue
                if rx > 0 or tx > 0 or rd > 0 or ru > 0:
                    ifaces.append({
                        "name": iface,
                        "rx": rx,
                        "tx": tx,
                        "down": round(rd),
                        "up": round(ru),
                    })
    except (OSError, ValueError):
        pass

    # Session totals from aggregate counters
    prev_all = _net_prev.get("__all__")
    if prev_all:
        prx, ptx, pts = prev_all
        dd, du = total_down - prx, total_up - ptx
        if 0 <= dd < (1 << 62):
            _net_session["down"] += dd
        if 0 <= du < (1 << 62):
            _net_session["up"] += du
    _net_prev["__all__"] = (total_down, total_up, now)

    ifaces.sort(key=lambda i: i["down"] + i["up"], reverse=True)
    return {
        "ifaces": ifaces[:8],
        "down": round(rate_down),
        "up": round(rate_up),
        "total_down": _net_session["down"],
        "total_up": _net_session["up"],
    }


# ── GPU ───────────────────────────────────────────────

def _amd_gpus() -> list[dict[str, Any]]:
    gpus = []
    for card in sorted(glob.glob("/sys/class/drm/card[0-9]")):
        dev = f"{card}/device"
        vendor = _read_text(f"{dev}/vendor")
        if vendor != "0x1002":
            continue
        busy = _read_int(f"{dev}/gpu_busy_percent", 0)
        vram_used = _read_int(f"{dev}/mem_info_vram_used", 0)
        vram_total = _read_int(f"{dev}/mem_info_vram_total", 0)
        temp = power = fan = 0
        for hw in glob.glob(f"{dev}/hwmon/hwmon*"):
            # edge temp preferred
            for tf, lab in (
                (f"{hw}/temp1_input", f"{hw}/temp1_label"),
            ):
                if os.path.isfile(tf):
                    temp = max(temp, _read_int(tf, 0) // 1000)
            if os.path.isfile(f"{hw}/power1_input"):
                power = _read_int(f"{hw}/power1_input", 0) // 1_000_000
            if os.path.isfile(f"{hw}/fan1_input"):
                fan = _read_int(f"{hw}/fan1_input", 0)
        # name from PCI if possible
        name = _read_text(f"{dev}/product_name") or _read_text(f"{dev}/label")
        if not name:
            slot = ""
            for line in _read_text(f"{dev}/uevent").splitlines():
                if line.startswith("PCI_SLOT_NAME="):
                    slot = line.split("=", 1)[1]
                    break
            if slot:
                try:
                    r = subprocess.run(
                        ["lspci", "-s", slot],
                        capture_output=True, text=True, timeout=2,
                    )
                    if r.returncode == 0 and r.stdout.strip():
                        # "12:00.0 VGA ...: Advanced Micro Devices, Inc. [AMD/ATI] Raphael (rev c2)"
                        desc = r.stdout.strip()
                        if ": " in desc:
                            desc = desc.split(": ", 1)[-1]
                        if " (rev" in desc:
                            desc = desc.split(" (rev")[0]
                        # Prefer chip codename after [AMD/ATI]
                        if "[AMD/ATI]" in desc:
                            desc = desc.split("[AMD/ATI]", 1)[-1].strip()
                        elif "[AMD]" in desc:
                            desc = desc.split("[AMD]", 1)[-1].strip()
                        name = ("AMD " + desc if not desc.upper().startswith("AMD") else desc)[:48]
                except (OSError, subprocess.SubprocessError):
                    pass
        if not name:
            name = f"AMD GPU ({os.path.basename(card)})"
        boot_vga = _read_text(f"{dev}/boot_vga") == "1"
        vram_mib = vram_total // (1024 * 1024)
        # APU / iGPU: boot VGA and/or small carve-out VRAM (typical ≤2 GiB)
        integrated = boot_vga or (0 < vram_mib <= 2048)
        gpus.append({
            "name": name[:48],
            "vendor": "amd",
            "temp": temp,
            "usage": busy,
            "mem_used": vram_used // (1024 * 1024),
            "mem_total": vram_mib,
            "fan": fan,
            "power": power,
            "power_limit": 0,
            "integrated": integrated,
        })
    return gpus


def _nvidia_gpus() -> list[dict[str, Any]]:
    gpus = []
    try:
        result = subprocess.run(
            [
                "nvidia-smi",
                "--query-gpu=name,temperature.gpu,utilization.gpu,memory.used,memory.total,fan.speed,power.draw,power.limit",
                "--format=csv,noheader,nounits",
            ],
            capture_output=True, text=True, timeout=5,
        )
        if result.returncode != 0:
            return gpus
        for line in result.stdout.strip().split("\n"):
            if not line.strip():
                continue
            parts = [p.strip() for p in line.split(",")]
            if len(parts) < 8 or not parts[0]:
                continue
            name = parts[0][:48]
            mem_total = _safe_int(parts[4])
            # Treat tiny NVIDIA (rare eGPU/MX-ish) as integrated; discrete otherwise
            low = name.lower()
            integrated = mem_total <= 2048 and any(
                x in low for x in ("mx ", "mx1", "mx2", "mx3", "mx4", "mx5", "iris", "uhd")
            )
            gpus.append({
                "name": name,
                "vendor": "nvidia",
                "temp": _safe_int(parts[1]),
                "usage": _safe_int(parts[2]),
                "mem_used": _safe_int(parts[3]),
                "mem_total": mem_total,
                "fan": _safe_int(parts[5]),
                "power": _safe_int(parts[6]),
                "power_limit": _safe_int(parts[7]),
                "integrated": integrated,
            })
    except (OSError, subprocess.SubprocessError):
        pass
    return gpus


def get_gpu_info() -> list[dict[str, Any]]:
    gpus = _amd_gpus() + _nvidia_gpus()
    # If every GPU was flagged integrated (APU-only machine), keep them displayable
    # but still mark integrated so hybrid systems can hide the iGPU alone.
    return gpus


def get_gpu_processes() -> list[dict[str, Any]]:
    procs = []
    try:
        result = subprocess.run(
            ["nvidia-smi", "--query-compute-apps=pid,process_name,used_memory",
             "--format=csv,noheader,nounits"],
            capture_output=True, text=True, timeout=5,
        )
        if result.returncode != 0:
            return procs
        for line in result.stdout.strip().split("\n"):
            if not line.strip():
                continue
            parts = [p.strip() for p in line.split(",")]
            if len(parts) < 3:
                continue
            try:
                procs.append({
                    "pid": int(parts[0]),
                    "name": parts[1][:24],
                    "vram": _safe_int(parts[2]),
                })
            except ValueError:
                continue
    except (OSError, subprocess.SubprocessError):
        pass
    return procs


# ── Processes ─────────────────────────────────────────

def _uid_name(uid: int) -> str:
    try:
        return pwd.getpwuid(uid).pw_name
    except KeyError:
        return str(uid)


def _app_tag(pid: int, comm: str, cmd: str) -> str:
    """Flatpak / container-ish label."""
    try:
        with open(f"/proc/{pid}/cgroup") as f:
            cg = f.read()
        if "app-flatpak-" in cg:
            for part in cg.replace("/", "\n").split():
                if part.startswith("app-flatpak-"):
                    # app-flatpak-org.foo.Bar-xxxxx.scope
                    name = part.replace("app-flatpak-", "").split(".scope")[0]
                    name = name.rsplit("-", 1)[0] if name.count("-") > 1 else name
                    return f"flatpak:{name[:28]}"
        if "docker" in cg or "/system.slice/docker-" in cg:
            return "docker"
        if "lxc" in cg:
            return "lxc"
    except OSError:
        pass
    if "bwrap" in comm or "/app/" in cmd[:40]:
        return "sandbox"
    return ""


def read_procs(sort_by: str = "cpu", limit: int = PROC_DEFAULT, descending: bool | None = None) -> list[list[Any]]:
    global _prev_procs, _prev_io
    if descending is None:
        descending = _sort_desc
    now = time.monotonic()
    procs: list[list[Any]] = []
    seen: set[int] = set()
    limit = max(5, min(int(limit), PROC_MAX))

    try:
        entries = os.listdir("/proc")
    except OSError:
        return []

    for name in entries:
        if not name.isdigit():
            continue
        pid = int(name)
        seen.add(pid)
        try:
            with open(f"/proc/{pid}/stat") as f:
                raw = f.read()
            rparen = raw.rfind(")")
            if rparen < 0:
                continue
            comm = raw[raw.find("(") + 1 : rparen]
            parts = raw[rparen + 2 :].split()
            if len(parts) < 20:
                continue
            state = parts[0]
            ppid = int(parts[1])
            utime = int(parts[11])
            stime = int(parts[12])
            nice = int(parts[16]) if len(parts) > 16 else 0
            threads = int(parts[17]) if len(parts) > 17 else 1
            total_jiffies = utime + stime

            prev = _prev_procs.get(pid)
            if prev is not None:
                prev_j, prev_t = prev
                dt = now - prev_t
                dj = total_jiffies - prev_j
                if dt > 0 and dj >= 0:
                    cpu_pct = min((dj / _HZ / dt) * 100.0, 100.0 * _CPUS)
                else:
                    cpu_pct = 0.0
            else:
                cpu_pct = 0.0
            _prev_procs[pid] = (total_jiffies, now)

            user = "root"
            rss_kb = 0
            cpus_allowed = ""
            with open(f"/proc/{pid}/status") as f:
                for line in f:
                    if line.startswith("Uid:"):
                        user = _uid_name(int(line.split()[1]))
                    elif line.startswith("VmRSS:"):
                        rss_kb = int(line.split()[1])
                    elif line.startswith("Cpus_allowed_list:"):
                        cpus_allowed = line.split(":", 1)[1].strip()

            cmd = ""
            try:
                with open(f"/proc/{pid}/cmdline", "rb") as f:
                    cmd = f.read().replace(b"\x00", b" ").decode("utf-8", "replace").strip()
            except OSError:
                pass
            full_cmd = cmd if cmd else comm

            # IO rates
            io_r = io_w = 0.0
            try:
                rb = wb = 0
                with open(f"/proc/{pid}/io") as f:
                    for line in f:
                        if line.startswith("read_bytes:"):
                            rb = int(line.split()[1])
                        elif line.startswith("write_bytes:"):
                            wb = int(line.split()[1])
                prev_io = _prev_io.get(pid)
                if prev_io:
                    prb, pwb, pts = prev_io
                    dt = now - pts
                    if dt > 0:
                        if rb >= prb:
                            io_r = (rb - prb) / dt
                        if wb >= pwb:
                            io_w = (wb - pwb) / dt
                _prev_io[pid] = (rb, wb, now)
            except (OSError, ValueError):
                pass

            tag = _app_tag(pid, comm, full_cmd)

            if cpu_pct > 0.05 or rss_kb > 10240 or io_r + io_w > 100_000:
                if rss_kb >= 1048576:
                    mem_str = f"{rss_kb / 1048576:.1f}G"
                elif rss_kb >= 1024:
                    mem_str = f"{rss_kb / 1024:.0f}M"
                else:
                    mem_str = f"{rss_kb}K"
                # [pid, name, cmd, threads, user, mem_str, cpu, cpus_allowed, mem_bytes,
                #  state, nice, io_r, io_w, ppid, full_cmd, tag]
                procs.append([
                    pid,
                    comm[:18],
                    (full_cmd[:48] if full_cmd else comm),
                    threads,
                    user[:8],
                    mem_str,
                    round(cpu_pct, 1),
                    cpus_allowed,
                    rss_kb * 1024,
                    state,
                    nice,
                    round(io_r),
                    round(io_w),
                    ppid,
                    full_cmd[:200],
                    tag,
                ])
        except (FileNotFoundError, PermissionError, ValueError, IndexError, OSError):
            continue

    for p in list(_prev_procs.keys()):
        if p not in seen:
            del _prev_procs[p]
            _prev_io.pop(p, None)

    rev = bool(descending)
    if sort_by == "mem":
        procs.sort(key=lambda p: p[8], reverse=rev)
    elif sort_by == "pid":
        procs.sort(key=lambda p: p[0], reverse=rev)
    elif sort_by == "name":
        procs.sort(key=lambda p: p[1].lower(), reverse=rev)
    elif sort_by == "io":
        procs.sort(key=lambda p: p[11] + p[12], reverse=rev)
    else:
        procs.sort(key=lambda p: p[6], reverse=rev)

    return procs[:limit]


# ── Alerts ────────────────────────────────────────────

def evaluate_alerts(data: dict[str, Any]) -> list[dict[str, Any]]:
    alerts = []
    now = time.monotonic()
    cpu = data.get("cpu_pct", 0)
    mem = data.get("mem_pct", 0)
    if cpu >= _alert_cfg["cpu"]:
        alerts.append({"id": "cpu", "level": "crit", "msg": f"CPU {cpu:.0f}%"})
    if mem >= _alert_cfg["mem"]:
        alerts.append({"id": "mem", "level": "crit", "msg": f"Memory {mem:.0f}%"})
    for g in data.get("gpu", []):
        if g.get("temp", 0) >= _alert_cfg["gpu_temp"]:
            alerts.append({
                "id": f"gpu_temp_{g.get('name','')[:12]}",
                "level": "warn",
                "msg": f"GPU {g.get('temp')}°C",
            })
    for d in data.get("disks", []):
        if d.get("pct", 0) >= _alert_cfg["disk"]:
            alerts.append({
                "id": f"disk_{d.get('mount')}",
                "level": "warn",
                "msg": f"Disk {d.get('mount')} {d.get('pct')}%",
            })

    for a in alerts:
        last = _alert_last.get(a["id"], 0)
        if now - last > 30:
            _alert_history.appendleft({
                "id": a["id"],
                "level": a.get("level", "warn"),
                "msg": a["msg"],
                "ts": time.time(),
            })
        if _alert_cfg.get("notify") and now - last > 120:
            _alert_last[a["id"]] = now
            try:
                subprocess.Popen(
                    ["notify-send", "-u", "normal", "-a", "BTOP Monitor",
                     "System alert", a["msg"]],
                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                )
            except OSError:
                pass
        elif now - last > 30:
            _alert_last[a["id"]] = now
    return alerts


# ── Extra collectors ──────────────────────────────────

def get_batteries() -> list[dict[str, Any]]:
    """Batteries/UPS with clear laptop vs peripheral labelling.

    Linux sysfs `scope`:
      System = machine battery (laptop/notebook)
      Device = peripheral (mouse, keyboard, headset, gamepad, …)
    """
    out = []
    for path in sorted(glob.glob("/sys/class/power_supply/*")):
        ptype = _read_text(f"{path}/type")
        if ptype not in ("Battery", "UPS"):
            continue
        name = os.path.basename(path)
        cap = _read_int(f"{path}/capacity", -1)
        status = _read_text(f"{path}/status", "Unknown")
        # Skip empty/odd entries
        if cap < 0 and not os.path.isfile(f"{path}/energy_now"):
            continue

        manufacturer = _read_text(f"{path}/manufacturer")
        model = _read_text(f"{path}/model_name")
        technology = _read_text(f"{path}/technology")  # Li-ion, etc.
        scope = _read_text(f"{path}/scope")  # System | Device
        serial = _read_text(f"{path}/serial_number")

        # Infer kind when scope missing
        lname = name.lower()
        if ptype == "UPS":
            kind = "ups"
            kind_label = "UPS"
        elif scope == "System" or lname in ("bat0", "bat1", "cbat", "battery") or lname.startswith("bat"):
            # BAT0 / BATT common laptop ids; System scope is authoritative
            if scope == "Device":
                kind = "device"
                kind_label = "device"
            else:
                kind = "laptop"
                kind_label = "laptop"
        elif scope == "Device" or "hidpp" in lname or "hid" in lname or "mouse" in lname:
            kind = "device"
            kind_label = "device"
        elif scope == "System":
            kind = "laptop"
            kind_label = "laptop"
        else:
            kind = "battery"
            kind_label = "battery"

        # Human-readable product string
        product_parts = []
        if manufacturer and manufacturer not in (model or ""):
            product_parts.append(manufacturer)
        if model:
            product_parts.append(model)
        product = " ".join(product_parts).strip()
        if not product:
            # Fallback from sysfs name
            if "hidpp" in lname:
                product = "HID wireless device"
            elif kind == "laptop":
                product = "Internal battery"
            else:
                product = name

        # Short label for the strip, e.g. "device · Logitech G Pro …"
        short_product = product[:40]
        display = f"{kind_label} · {short_product}"

        out.append({
            "name": name,
            "model": (model or product)[:48],
            "manufacturer": manufacturer[:32],
            "product": product[:64],
            "display": display[:72],
            "kind": kind,                 # laptop | device | ups | battery
            "kind_label": kind_label,     # human
            "scope": scope or "",         # System | Device | ""
            "type": ptype.lower(),
            "technology": technology[:16],
            "capacity": max(0, cap) if cap >= 0 else 0,
            "status": status,
            "serial": serial[:20],
            "present": _read_text(f"{path}/present", "1") not in ("0", "false"),
        })
    # Laptop / system first, then devices
    order = {"laptop": 0, "ups": 1, "battery": 2, "device": 3}
    out.sort(key=lambda b: (order.get(b["kind"], 9), b.get("display", "")))
    return out


def get_fans() -> list[dict[str, Any]]:
    fans = []
    for hw in sorted(glob.glob("/sys/class/hwmon/hwmon*")):
        chip = _read_text(f"{hw}/name", "hwmon")
        for fan_f in sorted(glob.glob(f"{hw}/fan*_input")):
            rpm = _read_int(fan_f, 0)
            if rpm <= 0:
                continue
            base = fan_f[: -len("_input")]
            label = _read_text(f"{base}_label", Path(fan_f).name.replace("_input", ""))
            fans.append({
                "name": f"{chip}/{label}" if label else chip,
                "rpm": rpm,
            })
    return fans[:8]


def get_btrfs() -> list[dict[str, Any]]:
    """Best-effort btrfs filesystem usage (cached)."""
    global _btrfs_cache, _btrfs_ts
    now = time.monotonic()
    if _btrfs_cache and now - _btrfs_ts < 30:
        return _btrfs_cache
    out = []
    try:
        r = subprocess.run(
            ["btrfs", "filesystem", "show", "--raw"],
            capture_output=True, text=True, timeout=5,
        )
        if r.returncode != 0:
            _btrfs_ts = now
            return _btrfs_cache
        # Parse "Label: 'x'  uuid: ... Total devices N FS bytes used X"
        # and device lines: "devid 1 size … path /dev/sda2"
        cur: dict[str, Any] = {}
        for line in r.stdout.splitlines():
            line = line.strip()
            if line.startswith("Label:"):
                if cur:
                    out.append(cur)
                raw_label = ""
                if "Label: none" in line or line.startswith("Label: none"):
                    raw_label = ""
                elif "'" in line:
                    raw_label = line.split("'", 2)[1] or ""
                uuid = ""
                if "uuid:" in line:
                    uuid = line.split("uuid:", 1)[1].strip().split()[0]
                cur = {
                    "label": raw_label,
                    "uuid": uuid[:8] if uuid else "",
                    "device": "",
                    "used": 0,
                    "devices": 0,
                }
            elif line.startswith("devid") and cur and "path" in line:
                # "devid    1 size 0 used 0 path /dev/sda2 MISSING"
                parts = line.split()
                if "path" in parts:
                    pi = parts.index("path")
                    if pi + 1 < len(parts):
                        path = parts[pi + 1]
                        if path.startswith("/dev/"):
                            cur["device"] = path[5:]  # sda2
                        else:
                            cur["device"] = path
            elif "FS bytes used" in line and cur:
                parts = line.split()
                for i, p in enumerate(parts):
                    if p == "used" and i + 1 < len(parts):
                        cur["used"] = _safe_int(parts[i + 1])
                    if p == "devices" and i + 1 < len(parts):
                        cur["devices"] = _safe_int(parts[i + 1])
        if cur:
            out.append(cur)
        # Prefer real label → device → uuid short → "btrfs"
        for item in out:
            if item.get("label") and item["label"] not in ("none", "btrfs"):
                continue
            if item.get("device"):
                item["label"] = item["device"]
            elif item.get("uuid"):
                item["label"] = item["uuid"]
            else:
                item["label"] = "btrfs"
    except (OSError, subprocess.SubprocessError):
        pass
    _btrfs_cache = out
    _btrfs_ts = now
    return out


def get_docker_names() -> dict[str, str]:
    """cid prefix -> container name."""
    global _docker_name_cache, _docker_ts
    now = time.monotonic()
    if now - _docker_ts < 15 and _docker_name_cache:
        return _docker_name_cache
    names: dict[str, str] = {}
    try:
        r = subprocess.run(
            ["docker", "ps", "--format", "{{.ID}} {{.Names}}"],
            capture_output=True, text=True, timeout=3,
        )
        if r.returncode == 0:
            for line in r.stdout.splitlines():
                parts = line.strip().split(None, 1)
                if len(parts) == 2:
                    names[parts[0][:12]] = parts[1][:28]
    except (OSError, subprocess.SubprocessError):
        pass
    _docker_name_cache = names
    _docker_ts = now
    return names


def enrich_proc_tags(procs: list) -> list:
    """Add docker container names into tag field when possible."""
    docker = get_docker_names()
    if not docker:
        return procs
    for p in procs:
        if len(p) < 16:
            continue
        tag = p[15] or ""
        if tag and tag != "docker":
            continue
        # Scan cgroup for container id
        try:
            pid = p[0]
            with open(f"/proc/{pid}/cgroup") as f:
                cg = f.read()
            for cid, cname in docker.items():
                if cid in cg:
                    p[15] = f"docker:{cname}"
                    break
        except OSError:
            continue
    return procs


def get_net_talkers(limit: int = 6) -> list[dict[str, Any]]:
    """Best-effort top processes with network sockets (via ss)."""
    global _net_talkers_cache, _net_talkers_ts
    now = time.monotonic()
    if now - _net_talkers_ts < 3 and _net_talkers_cache:
        return _net_talkers_cache
    counts: dict[int, dict[str, Any]] = {}
    try:
        r = subprocess.run(
            ["ss", "-tunap"],
            capture_output=True, text=True, timeout=3,
        )
        if r.returncode != 0:
            return _net_talkers_cache
        import re
        # users:(("name",pid=123,fd=4))
        pat = re.compile(r'users:\(\("([^"]+)",pid=(\d+)')
        for line in r.stdout.splitlines()[1:]:
            m = pat.search(line)
            if not m:
                continue
            name, pid_s = m.group(1), m.group(2)
            pid = int(pid_s)
            ent = counts.get(pid)
            if not ent:
                ent = {"pid": pid, "name": name[:20], "sockets": 0}
                counts[pid] = ent
            ent["sockets"] += 1
    except (OSError, subprocess.SubprocessError, ValueError):
        pass
    out = sorted(counts.values(), key=lambda x: x["sockets"], reverse=True)[:limit]
    _net_talkers_cache = out
    _net_talkers_ts = now
    return out


def filter_disks(disks: list[dict[str, Any]]) -> list[dict[str, Any]]:
    show = _filters.get("show_mounts") or []
    hide = set(_filters.get("hide_mounts") or [])
    if show:
        return [d for d in disks if d.get("mount") in show]
    if hide:
        return [d for d in disks if d.get("mount") not in hide]
    return disks


def filter_ifaces(ifaces: list[dict[str, Any]]) -> list[dict[str, Any]]:
    show = _filters.get("show_ifaces") or []
    hide = set(_filters.get("hide_ifaces") or [])
    if show:
        return [i for i in ifaces if i.get("name") in show]
    if hide:
        return [i for i in ifaces if i.get("name") not in hide]
    return ifaces


def spike_summary(data: dict[str, Any]) -> dict[str, Any]:
    """What spiked recently (from history)."""
    def peak(key: str) -> float:
        h = _history.get(key)
        if not h:
            return 0.0
        return float(max(h)) if h else 0.0

    return {
        "cpu_peak": round(peak("cpu"), 1),
        "mem_peak": round(peak("mem"), 1),
        "gpu_peak": round(peak("gpu0"), 1),
        "net_down_peak": round(peak("net_down")),
        "net_up_peak": round(peak("net_up")),
        "disk_write_peak": round(peak("disk_write")),
        "window_samples": len(_history.get("cpu") or []),
    }


# ── History ───────────────────────────────────────────

def update_history(data: dict[str, Any]) -> None:
    _history["cpu"].append(data.get("cpu_pct", 0))
    _history["mem"].append(data.get("mem_pct", 0))
    gpus = data.get("gpu") or []
    _history["gpu0"].append(gpus[0]["usage"] if len(gpus) > 0 else 0)
    if len(gpus) > 0 and gpus[0].get("mem_total"):
        _history["gpu0_vram"].append(
            round(gpus[0]["mem_used"] / max(gpus[0]["mem_total"], 1) * 100, 1)
        )
    else:
        _history["gpu0_vram"].append(0)
    _history["gpu1"].append(gpus[1]["usage"] if len(gpus) > 1 else 0)
    if len(gpus) > 1 and gpus[1].get("mem_total"):
        _history["gpu1_vram"].append(
            round(gpus[1]["mem_used"] / max(gpus[1]["mem_total"], 1) * 100, 1)
        )
    else:
        _history["gpu1_vram"].append(0)
    net = data.get("net") or {}
    _history["net_down"].append(net.get("down", 0))
    _history["net_up"].append(net.get("up", 0))
    dios = data.get("disk_io") or []
    tr = sum(d.get("read", 0) for d in dios)
    tw = sum(d.get("write", 0) for d in dios)
    _history["disk_read"].append(tr)
    _history["disk_write"].append(tw)
    _history["cpu_power"].append((data.get("cpu_power") or {}).get("watts", 0))
    try:
        load1 = float(str(data.get("load", "0")).split()[0])
    except (ValueError, IndexError):
        load1 = 0.0
    _history["load"].append(load1)
    temp_cpu = temp_nvme = 0.0
    for t in data.get("temps") or []:
        if t.get("id") == "cpu" or t.get("name") == "cpu":
            temp_cpu = t.get("temp", 0)
        if t.get("id") == "nvme" or t.get("name") == "nvme":
            temp_nvme = t.get("temp", 0)
    _history["temp_cpu"].append(temp_cpu)
    _history["temp_nvme"].append(temp_nvme)


def history_snapshot() -> dict[str, list]:
    return {k: list(v) for k, v in _history.items()}


def save_history() -> None:
    try:
        with open(HIST_FILE, "w") as f:
            json.dump(history_snapshot(), f)
    except OSError:
        pass


def load_history() -> None:
    try:
        with open(HIST_FILE) as f:
            data = json.load(f)
        for k, v in data.items():
            if k in _history and isinstance(v, list):
                _history[k].clear()
                for item in v[-HIST_LEN:]:
                    _history[k].append(item)
    except (OSError, json.JSONDecodeError, TypeError):
        pass


# ── Build ─────────────────────────────────────────────

def build_data() -> dict[str, Any]:
    cpu_pct = get_cpu_usage_total()
    mem = get_mem_info()
    mem_pct = float(mem.get("pct") or 0.0)
    gpus = get_gpu_info()
    disks = filter_disks(get_disk_usage())
    disk_io = get_disk_io()
    physical_disks = get_physical_disks()
    unmounted = get_unmounted_partitions()
    net = get_network()
    net["ifaces"] = filter_ifaces(net.get("ifaces") or [])
    cpu_power = get_cpu_power()
    temps = get_temps()
    procs = enrich_proc_tags(read_procs(_current_sort, _proc_limit, _sort_desc))

    data: dict[str, Any] = {
        "procs": procs,
        "load": get_loadavg(),
        "uptime": get_uptime(),
        "disks": disks,
        "disk_io": disk_io,
        "physical_disks": physical_disks,
        "unmounted": unmounted,
        "gpu": gpus,
        "gpu_procs": get_gpu_processes(),
        "cpu_model": get_cpu_model(),
        "hostname": get_hostname(),
        "net": net,
        "net_totals": {"total_down": net["total_down"], "total_up": net["total_up"]},
        "sort": _current_sort,
        "sort_desc": _sort_desc,
        "cores": _CPUS,
        "auth_token": AUTH_TOKEN,
        "cpu_pct": round(cpu_pct, 1),
        "mem": mem,
        "mem_pct": round(mem_pct, 1),
        "cpu_power": cpu_power,
        "temps": temps,
        "proc_limit": _proc_limit,
        "ts": time.time(),
        "batteries": get_batteries(),
        "fans": get_fans(),
        "btrfs": get_btrfs(),
        "net_talkers": get_net_talkers(),
        "filters": {
            "hide_ifaces": list(_filters.get("hide_ifaces") or []),
            "show_ifaces": list(_filters.get("show_ifaces") or []),
            "hide_mounts": list(_filters.get("hide_mounts") or []),
            "show_mounts": list(_filters.get("show_mounts") or []),
        },
        "ok": True,
        "version": 2,
    }
    update_history(data)
    data["history"] = history_snapshot()
    data["alerts"] = evaluate_alerts(data)
    data["alert_history"] = list(_alert_history)[:20]
    data["spikes"] = spike_summary(data)
    return data


# ── HTTP ──────────────────────────────────────────────

def _check_token(handler: BaseHTTPRequestHandler, body: dict | None = None) -> bool:
    hdr = handler.headers.get("X-Btop-Token", "")
    if hdr and secrets.compare_digest(hdr, AUTH_TOKEN):
        return True
    if body and isinstance(body, dict):
        tok = str(body.get("token", ""))
        if tok and secrets.compare_digest(tok, AUTH_TOKEN):
            return True
    return False


def _json_response(handler: BaseHTTPRequestHandler, code: int, obj: Any) -> None:
    try:
        payload = json.dumps(obj, separators=(",", ":")).encode()
        handler.send_response(code)
        handler.send_header("Content-Type", "application/json")
        handler.send_header("Content-Length", str(len(payload)))
        handler.end_headers()
        handler.wfile.write(payload)
    except (BrokenPipeError, ConnectionResetError):
        pass


def _pid_owned_by_us(pid: int) -> bool:
    try:
        return os.stat(f"/proc/{pid}").st_uid == _MY_UID
    except OSError:
        return False


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        path = self.path.split("?", 1)[0].rstrip("/") or "/"
        if path == "/health":
            _json_response(self, 200, {"ok": True})
            return
        with _data_lock:
            data = _cached_data
        _json_response(self, 200, data)

    def do_POST(self):
        global _current_sort, _sort_desc, _proc_limit, _alert_cfg, _filters, _cached_data
        try:
            length = int(self.headers.get("Content-Length", 0))
            raw = self.rfile.read(length) if length else b"{}"
            body = json.loads(raw) if raw else {}
        except (ValueError, json.JSONDecodeError):
            _json_response(self, 400, {"ok": False, "error": "bad json"})
            return

        path = self.path.split("?", 1)[0].rstrip("/") or "/"

        if path in ("/sort", "/") and "sort" in body:
            sort = str(body["sort"])
            if sort not in ("cpu", "mem", "pid", "name", "io"):
                _json_response(self, 400, {"ok": False, "error": "bad sort"})
                return
            # Toggle direction when re-clicking same column; optional explicit desc
            if "desc" in body:
                _sort_desc = bool(body["desc"])
            elif sort == _current_sort:
                _sort_desc = not _sort_desc
            else:
                # New column: default to descending for metrics, ascending for name/pid
                _sort_desc = sort not in ("name", "pid")
            _current_sort = sort
            # Rebuild immediately so next GET has sorted procs
            try:
                data = build_data()
                with _data_lock:
                    _cached_data = data
            except Exception:
                pass
            _json_response(self, 200, {
                "ok": True,
                "sort": _current_sort,
                "sort_desc": _sort_desc,
            })
            return

        if path == "/config":
            if "proc_limit" in body:
                _proc_limit = max(5, min(int(body["proc_limit"]), PROC_MAX))
            if "alerts" in body and isinstance(body["alerts"], dict):
                for k in ("cpu", "gpu_temp", "mem", "disk"):
                    if k in body["alerts"]:
                        _alert_cfg[k] = float(body["alerts"][k])
                if "notify" in body["alerts"]:
                    _alert_cfg["notify"] = bool(body["alerts"]["notify"])
            if "filters" in body and isinstance(body["filters"], dict):
                for k in ("hide_ifaces", "show_ifaces", "hide_mounts", "show_mounts"):
                    if k in body["filters"] and isinstance(body["filters"][k], list):
                        _filters[k] = [str(x) for x in body["filters"][k] if str(x).strip()]
            _json_response(self, 200, {
                "ok": True,
                "proc_limit": _proc_limit,
                "alerts": _alert_cfg,
                "filters": _filters,
            })
            return

        if path in ("/kill", "/") and "pid" in body:
            if not _check_token(self, body):
                _json_response(self, 403, {"ok": False, "error": "forbidden"})
                return
            try:
                pid = int(body["pid"])
            except (TypeError, ValueError):
                _json_response(self, 400, {"ok": False, "error": "bad pid"})
                return
            sig = signal.SIGTERM
            if body.get("force") or body.get("sig") == 9:
                sig = signal.SIGKILL
            if pid <= 1 or pid == os.getpid():
                _json_response(self, 400, {"ok": False, "error": "refused"})
                return
            if not os.path.exists(f"/proc/{pid}"):
                _json_response(self, 200, {"ok": True, "note": "already gone"})
                return
            if not _pid_owned_by_us(pid):
                _json_response(self, 403, {"ok": False, "error": "not owner"})
                return
            try:
                os.kill(pid, sig)
                _json_response(self, 200, {"ok": True, "signal": int(sig)})
            except ProcessLookupError:
                _json_response(self, 200, {"ok": True, "note": "already gone"})
            except PermissionError:
                _json_response(self, 403, {"ok": False, "error": "permission"})
            return

        _json_response(self, 400, {"ok": False, "error": "bad request"})

    def do_OPTIONS(self):
        try:
            self.send_response(204)
            self.send_header("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
            self.send_header("Access-Control-Allow-Headers", "Content-Type, X-Btop-Token")
            self.end_headers()
        except (BrokenPipeError, ConnectionResetError):
            pass

    def log_message(self, format, *args):
        pass


def run_server():
    server = HTTPServer(("127.0.0.1", PORT), Handler)
    server.serve_forever()


if __name__ == "__main__":
    load_history()
    threading.Thread(target=run_server, daemon=True).start()
    print(f"Serving on http://127.0.0.1:{PORT} (token in {TOKEN_FILE})", flush=True)

    # Prime deltas
    build_data()
    time.sleep(0.4)

    tick = 0
    while True:
        data = build_data()
        with _data_lock:
            _cached_data = data
        tick += 1
        if tick % 30 == 0:
            save_history()
        time.sleep(INTERVAL)
