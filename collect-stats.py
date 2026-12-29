#!/usr/bin/env python3
"""Lightweight Linux telemetry collector for Simple System Monitor.

Reads /proc, /sys, and statvfs directly without shelling out, and wraps the
few optional hardware probes (lspci, nvidia-smi, ip, iw) with strict timeouts
and stdout byte caps. Standard library only.
"""

import ctypes
import glob
import os
import re
import selectors
import shutil
import signal
import subprocess
import sys
import time

ENV_C = {**os.environ, "LC_ALL": "C"}
PR_SET_PDEATHSIG = 1
_LIBC = None
try:
    _LIBC = ctypes.CDLL("libc.so.6", use_errno=False)
except OSError:
    _LIBC = None
VENDOR_MAP = {
    "0x8086": ("intel", "Intel", 1),
    "0x1002": ("amd", "AMD", 2),
    "0x10de": ("nvidia", "NVIDIA", 3),
}


def read_text(path):
    try:
        with open(path, "r", encoding="utf-8", errors="ignore") as handle:
            return handle.read().strip()
    except OSError:
        return ""


def read_int(path, default=None):
    raw = read_text(path)
    if raw and raw.isdigit():
        return int(raw)
    return default


def sanitize_field(value, max_len=64):
    cleaned = re.sub(r"[\|\r\n]+", " ", str(value or ""))
    cleaned = re.sub(r"\s+", " ", cleaned).strip()
    return cleaned[:max_len]


def _make_pdeathsig_preexec(parent_pid):
    """Ensure a child probe dies with SIGKILL if the collector dies unexpectedly."""
    def _preexec():
        if _LIBC is not None:
            try:
                _LIBC.prctl(PR_SET_PDEATHSIG, signal.SIGKILL, 0, 0, 0)
            except Exception:
                pass
        if os.getppid() != parent_pid:
            os._exit(1)
    return _preexec


def run_cmd(argv, timeout_sec=1.0, max_bytes=16384):
    """Run an external probe inside the outer supervisor's process group with
    per-probe timeout, stdout byte cap, and Linux PR_SET_PDEATHSIG cleanup."""
    if not argv or shutil.which(argv[0]) is None:
        return ""
    parent_pid = os.getpid()
    try:
        proc = subprocess.Popen(
            argv,
            shell=False,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            env=ENV_C,
            preexec_fn=_make_pdeathsig_preexec(parent_pid),
        )
    except OSError:
        return ""

    fd = proc.stdout.fileno()
    os.set_blocking(fd, False)
    selector = selectors.DefaultSelector()
    selector.register(fd, selectors.EVENT_READ)
    deadline = time.monotonic() + timeout_sec
    buf = bytearray()
    overflow = False

    def kill_probe():
        try:
            proc.kill()
        except OSError:
            pass

    try:
        remaining = max_bytes + 1
        eof = False
        while not eof:
            rem_sec = deadline - time.monotonic()
            if rem_sec <= 0:
                kill_probe()
                proc.wait()
                return ""
            events = selector.select(timeout=min(rem_sec, 0.05))
            if not events:
                if proc.poll() is not None:
                    try:
                        while remaining > 0:
                            chunk = os.read(fd, min(remaining, 4096))
                            if not chunk:
                                eof = True
                                break
                            buf += chunk
                            remaining -= len(chunk)
                    except BlockingIOError:
                        eof = True
                    break
                continue
            try:
                while remaining > 0:
                    chunk = os.read(fd, min(remaining, 4096))
                    if not chunk:
                        eof = True
                        break
                    buf += chunk
                    remaining -= len(chunk)
                    if len(buf) > max_bytes:
                        overflow = True
                        kill_probe()
                        proc.wait()
                        return ""
            except BlockingIOError:
                pass

        if overflow or len(buf) > max_bytes:
            kill_probe()
            proc.wait()
            return ""

        while proc.poll() is None:
            rem_sec = deadline - time.monotonic()
            if rem_sec <= 0:
                kill_probe()
                proc.wait()
                return ""
            time.sleep(min(rem_sec, 0.01))

        if proc.returncode != 0:
            return ""
        return buf.decode("utf-8", errors="ignore")
    finally:
        try:
            selector.close()
        except Exception:
            pass
        try:
            proc.stdout.close()
        except Exception:
            pass
        if proc.poll() is None:
            kill_probe()
            try:
                proc.wait(timeout=0.5)
            except Exception:
                pass


def collect_timestamp_ms():
    raw = read_text("/proc/uptime")
    if not raw:
        return 0
    try:
        return int(float(raw.split()[0]) * 1000)
    except (ValueError, IndexError):
        return 0


def collect_cpu_counters():
    try:
        with open("/proc/stat", "r", encoding="utf-8", errors="ignore") as handle:
            line = handle.readline()
    except OSError:
        return 0, 0
    parts = line.split()
    if len(parts) < 9 or parts[0] != "cpu":
        return 0, 0
    try:
        vals = [int(p) for p in parts[1:9]]
    except ValueError:
        return 0, 0
    total = sum(vals)
    idle = vals[3] + vals[4]
    return total, idle


def collect_cpu_temp_c():
    raw_temp = 0

    # Priority 1: dedicated CPU hwmon drivers
    cpu_drivers = {"coretemp", "k10temp", "zenpower", "cpu_thermal", "soc_thermal"}
    preferred_labels = {"Package id 0", "Tctl", "Tdie", "CPU"}
    for hwmon in sorted(glob.glob("/sys/class/hwmon/hwmon*")):
        hw_name = read_text(os.path.join(hwmon, "name"))
        if hw_name not in cpu_drivers:
            continue
        preferred = 0
        fallback_max = 0
        for inp in sorted(glob.glob(os.path.join(hwmon, "temp*_input"))):
            val = read_int(inp)
            if val is None or val <= 0 or val >= 150000:
                continue
            label = read_text(inp[:-6] + "_label")
            if label in preferred_labels:
                preferred = val
                break
            if val > fallback_max:
                fallback_max = val
        if preferred > 0:
            raw_temp = preferred
            break
        if fallback_max > 0:
            raw_temp = fallback_max
            break

    # Priority 2: ThinkPad / platform CPU sensor
    if raw_temp <= 0:
        for hwmon in sorted(glob.glob("/sys/class/hwmon/hwmon*")):
            if read_text(os.path.join(hwmon, "name")) != "thinkpad":
                continue
            for lbl_file in sorted(glob.glob(os.path.join(hwmon, "temp*_label"))):
                if read_text(lbl_file) == "CPU":
                    val = read_int(lbl_file[:-6] + "_input")
                    if val is not None and 0 < val < 150000:
                        raw_temp = val
                    break
            if raw_temp > 0:
                break

    # Priority 3: CPU thermal zones (avoiding NVMe/Wi-Fi/GPU/battery)
    if raw_temp <= 0:
        zones = sorted(glob.glob("/sys/class/thermal/thermal_zone*"))
        for tz_type in ("x86_pkg_temp", "cpu-thermal", "acpitz"):
            for zone in zones:
                if read_text(os.path.join(zone, "type")) != tz_type:
                    continue
                val = read_int(os.path.join(zone, "temp"))
                if val is not None and 0 < val < 150000:
                    raw_temp = val
                    break
            if raw_temp > 0:
                break

    return (raw_temp + 500) // 1000 if raw_temp > 0 else 0


def collect_memory():
    mem_total = 0
    mem_avail = 0
    try:
        with open("/proc/meminfo", "r", encoding="utf-8", errors="ignore") as handle:
            for line in handle:
                if line.startswith("MemTotal:"):
                    mem_total = int(line.split()[1])
                elif line.startswith("MemAvailable:"):
                    mem_avail = int(line.split()[1])
                if mem_total and mem_avail:
                    break
    except (OSError, ValueError, IndexError):
        pass
    mem_used = max(0, mem_total - mem_avail)
    percent = (100 * mem_used + mem_total // 2) // mem_total if mem_total > 0 else 0
    return percent, mem_used * 1024, mem_total * 1024


def collect_disk_root():
    try:
        st = os.statvfs("/")
    except OSError:
        return None
    total = st.f_blocks * st.f_frsize
    free = st.f_bfree * st.f_frsize
    avail = st.f_bavail * st.f_frsize
    used = max(0, total - free)
    # Match df capacity percentage: ceil(100 * used / (used + avail))
    denom = used + avail
    percent = (100 * used + denom - 1) // denom if denom > 0 else 0
    percent = max(0, min(100, percent))
    return percent, used, total


def clean_gpu_name(prefix, pci_slot):
    raw = ""
    if pci_slot:
        out = run_cmd(["lspci", "-s", pci_slot], timeout_sec=1.0, max_bytes=2048)
        first_line = out.splitlines()[0] if out else ""
        if ": " in first_line:
            raw = first_line.split(": ", 1)[1]
            raw = re.sub(r"\s*\(rev [^)]+\)\s*$", "", raw).strip()

    model = ""
    if raw:
        brackets = re.findall(r"\[([^\]]+)\]", raw)
        usable = [b for b in brackets if b != "AMD/ATI"]
        if usable:
            model = usable[-1]
        else:
            model = re.sub(r"Corporation\s+|Advanced Micro Devices, Inc\.\s*\[AMD/ATI\]\s*", "", raw)

    if not model:
        return f"{prefix or 'Unknown'} GPU"

    if prefix and not model.lower().startswith(prefix.lower()):
        model = f"{prefix} {model}"

    return sanitize_field(model, 64)


def read_hwmon_gpu_temp(card_path, check_temp2=False):
    for hwmon in sorted(glob.glob(os.path.join(card_path, "device", "hwmon", "hwmon*"))):
        candidates = ["temp1_input"] + (["temp2_input"] if check_temp2 else [])
        for fname in candidates:
            val = read_int(os.path.join(hwmon, fname))
            if val is not None and 0 < val < 150000:
                return (val + 500) // 1000
    return 0


def collect_gpus():
    cards = []
    need_nvidia_smi = False

    for card_path in sorted(glob.glob("/sys/class/drm/card*")):
        card_id = os.path.basename(card_path)
        if not re.fullmatch(r"card[0-9]+", card_id):
            continue
        dev_dir = os.path.join(card_path, "device")
        if read_text(os.path.join(dev_dir, "enable")) == "0":
            continue
        vendor_hex = read_text(os.path.join(dev_dir, "vendor")).lower()
        if vendor_hex not in VENDOR_MAP:
            continue
        gvendor, prefix, vendor_prio = VENDOR_MAP[vendor_hex]

        try:
            pci_slot = os.path.basename(os.path.realpath(dev_dir))
        except OSError:
            pci_slot = ""
        pci_short = pci_slot[-7:].lower() if len(pci_slot) >= 7 else pci_slot.lower()
        rstat = read_text(os.path.join(dev_dir, "power", "runtime_status"))

        is_primary = read_text(os.path.join(card_path, "boot_display")) == "1"
        if not is_primary:
            for st_file in glob.glob(f"{card_path}-*/status"):
                if read_text(st_file) == "connected":
                    is_primary = True
                    break

        if gvendor == "nvidia" and (rstat != "suspended" or is_primary):
            need_nvidia_smi = True

        cards.append({
            "card_id": card_id,
            "card_path": card_path,
            "vendor": gvendor,
            "prefix": prefix,
            "prio": 0 if is_primary else vendor_prio,
            "pci_slot": pci_slot,
            "pci_short": pci_short,
            "rstat": rstat,
            "is_primary": is_primary,
        })

    nv_info = {}
    nv_idx_to_pci = {}
    nv_active_pci = set()
    if need_nvidia_smi:
        q_out = run_cmd(
            [
                "nvidia-smi",
                "--query-gpu=index,pci.bus_id,name,utilization.gpu,temperature.gpu",
                "--format=csv,noheader,nounits",
            ],
            timeout_sec=1.5,
            max_bytes=8192,
        )
        for line in q_out.splitlines()[:16]:
            parts = [p.strip() for p in line.split(",")]
            if len(parts) < 5:
                continue
            nv_idx = re.sub(r"[^0-9]", "", parts[0])
            nv_bus = parts[1].lower()
            if not nv_bus:
                continue
            nv_short = nv_bus[-7:] if len(nv_bus) >= 7 else nv_bus
            nv_name = sanitize_field(parts[2], 64)
            util_digits = re.sub(r"[^0-9]", "", parts[3])
            temp_digits = re.sub(r"[^0-9]", "", parts[4])
            nv_info[nv_short] = (
                nv_name,
                int(util_digits) if util_digits else -1,
                int(temp_digits) if temp_digits else 0,
            )
            if nv_idx:
                nv_idx_to_pci[nv_idx] = nv_short

        p_out = run_cmd(["nvidia-smi", "pmon", "-c", "1"], timeout_sec=1.5, max_bytes=16384)
        for line in p_out.splitlines()[:64]:
            stripped = line.strip()
            if not stripped or stripped.startswith("#"):
                continue
            cols = stripped.split()
            if len(cols) >= 2 and cols[0].isdigit() and cols[1] != "-":
                p_short = nv_idx_to_pci.get(cols[0])
                if p_short:
                    nv_active_pci.add(p_short)

    cards.sort(key=lambda c: (c["prio"], c["card_id"]))
    rows = []
    for c in cards[:16]:
        gvendor = c["vendor"]
        is_primary = c["is_primary"]
        rstat = c["rstat"]
        powered = 1
        has_app = 0
        gusage = -1
        gtemp = 0
        rc6_ms = -1

        if gvendor == "nvidia":
            if rstat == "suspended" and not is_primary:
                powered = 0
                gname = clean_gpu_name(c["prefix"], c["pci_slot"])
            else:
                nv = nv_info.get(c["pci_short"])
                gname = (nv[0] if nv and nv[0] else "") or clean_gpu_name(c["prefix"], c["pci_slot"])
                if nv:
                    gusage = nv[1]
                    gtemp = nv[2]
                if is_primary or c["pci_short"] in nv_active_pci or gusage > 0:
                    has_app = 1
        elif gvendor == "amd":
            gname = clean_gpu_name(c["prefix"], c["pci_slot"])
            if rstat == "suspended" and not is_primary:
                powered = 0
            else:
                busy = read_int(os.path.join(c["card_path"], "device", "gpu_busy_percent"))
                if busy is not None:
                    gusage = busy
                gtemp = read_hwmon_gpu_temp(c["card_path"], check_temp2=False)
                if is_primary or gusage > 0:
                    has_app = 1
        else:  # intel
            gname = clean_gpu_name(c["prefix"], c["pci_slot"])
            if rstat == "suspended" and not is_primary:
                powered = 0
            else:
                for rel in (
                    ("gt", "gt0", "rc6_residency_ms"),
                    ("gt0", "rc6_residency_ms"),
                    ("device", "tile0", "gt0", "gtidle", "idle_residency_ms"),
                ):
                    val = read_int(os.path.join(c["card_path"], *rel))
                    if val is not None:
                        rc6_ms = val
                        break
                gtemp = read_hwmon_gpu_temp(c["card_path"], check_temp2=True)
                if is_primary:
                    has_app = 1

        rows.append(
            f"GPU|{c['card_id']}|{gvendor}|{gname}|{1 if is_primary else 0}|"
            f"{powered}|{has_app}|{gusage}|{gtemp}|{rc6_ms}"
        )
    return rows


def collect_networks():
    default_rank = {}
    rank = 1
    route_out = run_cmd(["ip", "route", "show", "default"], timeout_sec=1.0, max_bytes=4096)
    for line in route_out.splitlines()[:16]:
        tokens = line.split()
        for idx, tok in enumerate(tokens):
            if tok == "dev" and idx + 1 < len(tokens):
                dev = tokens[idx + 1]
                if dev not in default_rank:
                    default_rank[dev] = rank
                    rank += 1
                break

    global_devs = set()
    addr_out = run_cmd(["ip", "-o", "addr", "show", "scope", "global"], timeout_sec=1.0, max_bytes=16384)
    for line in addr_out.splitlines():
        parts = line.split()
        if len(parts) >= 2:
            global_devs.add(parts[1].split("@", 1)[0])

    candidates = []
    for net_dir in sorted(glob.glob("/sys/class/net/*")):
        dev = os.path.basename(net_dir)
        if dev == "lo":
            continue
        if not os.path.exists(os.path.join(net_dir, "device")):
            continue
        if read_text(os.path.join(net_dir, "operstate")) != "up":
            continue
        carrier_path = os.path.join(net_dir, "carrier")
        if os.path.exists(carrier_path) and read_text(carrier_path) != "1":
            continue
        if dev not in global_devs:
            continue

        is_wifi = (
            os.path.isdir(os.path.join(net_dir, "wireless"))
            or os.path.isdir(os.path.join(net_dir, "phy80211"))
        )
        nkind = "wifi" if is_wifi else "eth"
        kind_prio = 2 if is_wifi else 1
        candidates.append((default_rank.get(dev, 99), kind_prio, dev, nkind))

    if not candidates:
        for dev, drank in sorted(default_rank.items(), key=lambda item: item[1]):
            if dev == "lo" or dev not in global_devs:
                continue
            net_dir = os.path.join("/sys/class/net", dev)
            if read_text(os.path.join(net_dir, "operstate")) == "down":
                continue
            candidates.append((drank, 3, dev, "net"))

    candidates.sort()
    candidates = candidates[:16]

    totals = {"eth": 0, "wifi": 0, "net": 0}
    for _, _, _, nkind in candidates:
        totals[nkind] = totals.get(nkind, 0) + 1

    counters = {"eth": 1, "wifi": 1, "net": 1}
    rows = []
    for _, _, dev, nkind in candidates:
        net_dir = os.path.join("/sys/class/net", dev)
        rx = read_int(os.path.join(net_dir, "statistics", "rx_bytes"), 0)
        tx = read_int(os.path.join(net_dir, "statistics", "tx_bytes"), 0)

        speed_mbps = 0
        if nkind == "wifi":
            iw_out = run_cmd(["iw", "dev", dev, "link"], timeout_sec=1.0, max_bytes=4096)
            match = re.search(r"rx bitrate:\s*([0-9]+(?:\.[0-9]+)?)", iw_out)
            if match:
                try:
                    speed_mbps = int(round(float(match.group(1))))
                except ValueError:
                    speed_mbps = 0
            prefix = "WIFI"
        elif nkind == "eth":
            spd = read_int(os.path.join(net_dir, "speed"), 0)
            speed_mbps = spd if spd and spd > 0 else 0
            prefix = "ETH"
        else:
            prefix = "NET"

        idx = counters[nkind]
        counters[nkind] = idx + 1
        label = f"{prefix}-{idx}" if totals[nkind] > 1 else prefix
        rows.append(f"NET|{sanitize_field(dev, 32)}|{nkind}|{label}|{rx}|{tx}|{speed_mbps}")

    return rows


def main():
    lines = []
    lines.append(f"TS|{collect_timestamp_ms()}")

    cpu_total, cpu_idle = collect_cpu_counters()
    cpu_temp = collect_cpu_temp_c()
    lines.append(f"CPU|{cpu_total}|{cpu_idle}|{cpu_temp}")

    mem_pct, mem_used, mem_total = collect_memory()
    lines.append(f"MEM|{mem_pct}|{mem_used}|{mem_total}")

    disk = collect_disk_root()
    if disk is not None:
        lines.append(f"DISK|{disk[0]}|{disk[1]}|{disk[2]}")

    lines.extend(collect_gpus())
    lines.extend(collect_networks())

    sys.stdout.write("\n".join(lines) + "\n")
    sys.stdout.flush()
    return 0


if __name__ == "__main__":
    sys.exit(main())
