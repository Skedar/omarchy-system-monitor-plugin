#!/usr/bin/env bash

export LC_ALL=C
set -u
shopt -s nullglob

trim_ws() {
  printf '%s' "${1//[[:space:]]/}"
}

HAS_TIMEOUT=0
command -v timeout >/dev/null 2>&1 && HAS_TIMEOUT=1

run_bounded() {
  local secs="$1"
  shift
  if [ "$HAS_TIMEOUT" -eq 1 ]; then
    timeout -k 0.5 "$secs" "$@"
  else
    "$@"
  fi
}

# Monotonic timestamp in milliseconds for accurate delta calculations in QML.
awk '{ printf "TS|%d\n", $1 * 1000 }' /proc/uptime 2>/dev/null || printf 'TS|0\n'

# ---------------------------------------------------------------------------
# CPU counters + dedicated CPU temperature sensor
# ---------------------------------------------------------------------------
read -r _ u n s i iw irq sirq st _ < /proc/stat
cpu_total=$((u + n + s + i + iw + irq + sirq + st))
cpu_idle=$((i + iw))

cpu_temp_raw=0

# Priority 1: dedicated CPU hwmon drivers (Intel coretemp, AMD k10temp/zenpower, ARM cpu_thermal)
for hwmon in /sys/class/hwmon/hwmon*; do
  [ -r "$hwmon/name" ] || continue
  IFS= read -r hw_name < "$hwmon/name"
  case "$hw_name" in
    coretemp|k10temp|zenpower|cpu_thermal|soc_thermal) ;;
    *) continue ;;
  esac

  preferred=0
  fallback_max=0
  for input in "$hwmon"/temp*_input; do
    [ -r "$input" ] || continue
    IFS= read -r val < "$input"
    val=$(trim_ws "$val")
    case "$val" in *[!0-9]*|'') continue ;; esac
    if [ "$val" -le 0 ] || [ "$val" -ge 150000 ]; then continue; fi

    lbl_file="${input%_input}_label"
    if [ -r "$lbl_file" ]; then
      IFS= read -r lbl < "$lbl_file"
      case "$lbl" in
        "Package id 0"|"Tctl"|"Tdie"|"CPU")
          preferred=$val
          break
          ;;
      esac
    fi
    if [ "$val" -gt "$fallback_max" ]; then
      fallback_max=$val
    fi
  done

  if [ "$preferred" -gt 0 ]; then
    cpu_temp_raw=$preferred
    break
  elif [ "$fallback_max" -gt 0 ]; then
    cpu_temp_raw=$fallback_max
    break
  fi
done

# Priority 2: ThinkPad / platform CPU sensor
if [ "$cpu_temp_raw" -le 0 ]; then
  for hwmon in /sys/class/hwmon/hwmon*; do
    [ -r "$hwmon/name" ] || continue
    IFS= read -r hw_name < "$hwmon/name"
    [ "$hw_name" = "thinkpad" ] || continue
    for lbl_file in "$hwmon"/temp*_label; do
      [ -r "$lbl_file" ] || continue
      IFS= read -r lbl < "$lbl_file"
      if [ "$lbl" = "CPU" ]; then
        input="${lbl_file%_label}_input"
        if [ -r "$input" ]; then
          IFS= read -r val < "$input"
          val=$(trim_ws "$val")
          case "$val" in *[!0-9]*|'') ;; *)
            if [ "$val" -gt 0 ] && [ "$val" -lt 150000 ]; then cpu_temp_raw=$val; fi
          ;; esac
        fi
        break
      fi
    done
    [ "$cpu_temp_raw" -gt 0 ] && break
  done
fi

# Priority 3: CPU thermal zones (avoiding NVMe/Wi-Fi/GPU/battery)
if [ "$cpu_temp_raw" -le 0 ]; then
  for tz_type in x86_pkg_temp cpu-thermal acpitz; do
    for zone in /sys/class/thermal/thermal_zone*; do
      [ -r "$zone/type" ] && [ -r "$zone/temp" ] || continue
      IFS= read -r ztype < "$zone/type"
      [ "$ztype" = "$tz_type" ] || continue
      IFS= read -r val < "$zone/temp"
      val=$(trim_ws "$val")
      case "$val" in *[!0-9]*|'') continue ;; esac
      if [ "$val" -gt 0 ] && [ "$val" -lt 150000 ]; then
        cpu_temp_raw=$val
        break 2
      fi
    done
  done
fi

cpu_temp_c=0
if [ "$cpu_temp_raw" -gt 0 ]; then
  cpu_temp_c=$(((cpu_temp_raw + 500) / 1000))
fi

printf 'CPU|%s|%s|%s\n' "$cpu_total" "$cpu_idle" "$cpu_temp_c"

# ---------------------------------------------------------------------------
# Memory (rounded percentage, MemTotal - MemAvailable matching free/btop)
# ---------------------------------------------------------------------------
read -r mem_total mem_avail < <(
  awk '/^MemTotal:/ { t=$2 } /^MemAvailable:/ { a=$2 } END { printf "%d %d\n", t+0, a+0 }' /proc/meminfo
)
mem_total=${mem_total:-0}
mem_avail=${mem_avail:-0}
mem_used=$((mem_total - mem_avail))
[ "$mem_used" -ge 0 ] || mem_used=0
if [ "$mem_total" -gt 0 ]; then
  mem_percent=$(((100 * mem_used + mem_total / 2) / mem_total))
else
  mem_percent=0
fi
printf 'MEM|%s|%s|%s\n' "$mem_percent" "$((mem_used * 1024))" "$((mem_total * 1024))"

# ---------------------------------------------------------------------------
# Root Disk (/)
# ---------------------------------------------------------------------------
run_bounded 1 df -P -B1 / 2>/dev/null | awk 'NR == 2 {
  gsub(/%/, "", $5)
  printf "DISK|%d|%s|%s\n", $5 + 0, $3, $2
}'

# ---------------------------------------------------------------------------
# GPUs (universal Intel / AMD / NVIDIA detection + hybrid active tracking)
# ---------------------------------------------------------------------------
clean_gpu_name() {
  local vendor="$1"
  local pci_slot="$2"
  local prefix=""
  case "$vendor" in
    intel) prefix="Intel" ;;
    amd) prefix="AMD" ;;
    nvidia) prefix="NVIDIA" ;;
  esac

  local raw=""
  if [ -n "$pci_slot" ] && command -v lspci >/dev/null 2>&1; then
    raw=$(run_bounded 1 lspci -s "$pci_slot" 2>/dev/null | head -n 1 | sed -E 's/^[^:]+: //; s/ \(rev [^)]+\)$//')
  fi

  local model=""
  if [ -n "$raw" ]; then
    # Extract the last [...] bracket (e.g. [UHD Graphics 620], [GeForce MX150], [Radeon RX 7900 XTX])
    local last_bracket
    last_bracket=$(printf '%s' "$raw" | sed -nE 's/.*\[([^]]+)\][^[ ]*$/\1/p')
    if [ -n "$last_bracket" ] && [ "$last_bracket" != "AMD/ATI" ]; then
      model="$last_bracket"
    else
      model=$(printf '%s' "$raw" | sed -E 's/Corporation //g; s/Advanced Micro Devices, Inc\. \[AMD\/ATI\] //g; s/  +/ /g')
    fi
  fi

  if [ -z "$model" ]; then
    printf '%s GPU' "${prefix:-Unknown}"
    return
  fi

  # Prepend vendor prefix if not already present at the start
  local model_lc prefix_lc
  model_lc=$(printf '%s' "$model" | tr '[:upper:]' '[:lower:]')
  prefix_lc=$(printf '%s' "$prefix" | tr '[:upper:]' '[:lower:]')
  if [ -n "$prefix" ] && [[ "$model_lc" != "$prefix_lc"* ]]; then
    model="$prefix $model"
  fi

  # Sanitize delimiters
  printf '%s' "$model" | tr '|\n\r' '   ' | sed -E 's/^ +| +$//g'
}

declare -a gpu_cards=()
declare -A gpu_vendor_map=()
declare -A gpu_pci_map=()
declare -A gpu_pci_short_map=()
declare -A gpu_rstat_map=()
declare -A gpu_primary_map=()
need_nvidia_smi=0

for card in /sys/class/drm/card[0-9]*; do
  card_id="${card##*/}"
  [[ "$card_id" =~ ^card[0-9]+$ ]] || continue
  [ -r "$card/device/vendor" ] || continue

  # Skip completely disabled/unpowered PCI devices
  if [ -r "$card/device/enable" ]; then
    IFS= read -r dev_enable < "$card/device/enable"
    [ "$dev_enable" = "0" ] && continue
  fi

  IFS= read -r vendor_hex < "$card/device/vendor"
  case "$vendor_hex" in
    0x8086) gvendor="intel" ;;
    0x1002) gvendor="amd" ;;
    0x10de) gvendor="nvidia" ;;
    *) continue ;;
  esac

  pci_path=$(readlink -f "$card/device" 2>/dev/null || true)
  pci_slot="${pci_path##*/}"
  pci_short=$(printf '%s' "${pci_slot: -7}" | tr '[:upper:]' '[:lower:]')

  rstat=""
  if [ -r "$card/device/power/runtime_status" ]; then
    IFS= read -r rstat < "$card/device/power/runtime_status"
  fi

  is_primary=0
  if [ -r "$card/boot_display" ]; then
    IFS= read -r boot_disp < "$card/boot_display"
    [ "$boot_disp" = "1" ] && is_primary=1
  fi
  if [ "$is_primary" -eq 0 ]; then
    for st_file in "$card"-*/status; do
      [ -r "$st_file" ] || continue
      IFS= read -r st_val < "$st_file"
      if [ "$st_val" = "connected" ]; then
        is_primary=1
        break
      fi
    done
  fi

  gpu_cards+=("$card_id")
  gpu_vendor_map["$card_id"]="$gvendor"
  gpu_pci_map["$card_id"]="$pci_slot"
  gpu_pci_short_map["$card_id"]="$pci_short"
  gpu_rstat_map["$card_id"]="$rstat"
  gpu_primary_map["$card_id"]="$is_primary"

  if [ "$gvendor" = "nvidia" ] && { [ "$rstat" != "suspended" ] || [ "$is_primary" -eq 1 ]; }; then
    need_nvidia_smi=1
  fi
done

# Query NVIDIA only when at least one NVIDIA card is awake (avoids waking RTD3 dGPUs)
declare -A nv_name_map=()
declare -A nv_usage_map=()
declare -A nv_temp_map=()
declare -A nv_idx_to_pci=()
declare -A nv_proc_map=()

if [ "$need_nvidia_smi" -eq 1 ] && command -v nvidia-smi >/dev/null 2>&1; then
  while IFS=, read -r nv_idx nv_bus nv_name nv_util nv_temp; do
    nv_idx=$(printf '%s' "$nv_idx" | tr -cd '0-9')
    nv_bus=$(printf '%s' "$nv_bus" | tr -d ' ' | tr '[:upper:]' '[:lower:]')
    [ -n "$nv_bus" ] || continue
    nv_short="${nv_bus: -7}"
    nv_name=$(printf '%s' "$nv_name" | sed -E 's/^ +| +$//g' | tr '|\n\r' '   ')
    nv_util=$(printf '%s' "$nv_util" | tr -cd '0-9')
    nv_temp=$(printf '%s' "$nv_temp" | tr -cd '0-9')
    nv_name_map["$nv_short"]="$nv_name"
    nv_usage_map["$nv_short"]="${nv_util:--1}"
    nv_temp_map["$nv_short"]="${nv_temp:-0}"
    [ -n "$nv_idx" ] && nv_idx_to_pci["$nv_idx"]="$nv_short"
  done < <(run_bounded 1.5 nvidia-smi --query-gpu=index,pci.bus_id,name,utilization.gpu,temperature.gpu --format=csv,noheader,nounits 2>/dev/null | head -n 16)

  while read -r p_gpu p_pid _; do
    case "$p_gpu" in ''|\#*|*[!0-9]*) continue ;; esac
    if [ -n "$p_pid" ] && [ "$p_pid" != "-" ]; then
      p_short="${nv_idx_to_pci[$p_gpu]:-}"
      [ -n "$p_short" ] && nv_proc_map["$p_short"]=1
    fi
  done < <(run_bounded 1.5 nvidia-smi pmon -c 1 2>/dev/null | head -n 64)
fi

declare -a gpu_lines=()
for card_id in "${gpu_cards[@]}"; do
  card="/sys/class/drm/$card_id"
  gvendor="${gpu_vendor_map[$card_id]}"
  pci_slot="${gpu_pci_map[$card_id]}"
  pci_short="${gpu_pci_short_map[$card_id]}"
  rstat="${gpu_rstat_map[$card_id]}"
  is_primary="${gpu_primary_map[$card_id]}"

  # Priority: display-driving primary GPU first, then Intel -> AMD -> NVIDIA
  if [ "$is_primary" -eq 1 ]; then
    prio=0
  else
    case "$gvendor" in
      intel) prio=1 ;;
      amd) prio=2 ;;
      nvidia) prio=3 ;;
      *) prio=4 ;;
    esac
  fi

  gname=""
  powered=1
  has_app=0
  gusage=-1
  gtemp=0
  rc6_ms=-1

  if [ "$gvendor" = "nvidia" ]; then
    if [ "$rstat" = "suspended" ] && [ "$is_primary" -eq 0 ]; then
      powered=0
      has_app=0
      gusage=-1
      gtemp=0
      gname=$(clean_gpu_name "$gvendor" "$pci_slot")
    else
      gname="${nv_name_map[$pci_short]:-}"
      [ -n "$gname" ] || gname=$(clean_gpu_name "$gvendor" "$pci_slot")
      gusage="${nv_usage_map[$pci_short]:--1}"
      gtemp="${nv_temp_map[$pci_short]:-0}"
      if [ "$is_primary" -eq 1 ] || [ "${nv_proc_map[$pci_short]:-0}" -eq 1 ] || [ "$gusage" -gt 0 ]; then
        has_app=1
      fi
    fi
  elif [ "$gvendor" = "amd" ]; then
    gname=$(clean_gpu_name "$gvendor" "$pci_slot")
    if [ "$rstat" = "suspended" ] && [ "$is_primary" -eq 0 ]; then
      powered=0
      has_app=0
    else
      if [ -r "$card/device/gpu_busy_percent" ]; then
        IFS= read -r busy_val < "$card/device/gpu_busy_percent"
        busy_val=$(trim_ws "$busy_val")
        case "$busy_val" in *[!0-9]*|'') ;; *) gusage=$busy_val ;; esac
      fi
      for hwmon in "$card"/device/hwmon/hwmon*; do
        if [ -r "$hwmon/temp1_input" ]; then
          IFS= read -r tval < "$hwmon/temp1_input"
          tval=$(trim_ws "$tval")
          case "$tval" in *[!0-9]*|'') ;; *)
            if [ "$tval" -gt 0 ] && [ "$tval" -lt 150000 ]; then
              gtemp=$(((tval + 500) / 1000))
              break
            fi
          ;; esac
        fi
      done
      if [ "$is_primary" -eq 1 ] || [ "$gusage" -gt 0 ]; then
        has_app=1
      fi
    fi
  elif [ "$gvendor" = "intel" ]; then
    gname=$(clean_gpu_name "$gvendor" "$pci_slot")
    if [ "$rstat" = "suspended" ] && [ "$is_primary" -eq 0 ]; then
      powered=0
      has_app=0
    else
      # i915 exposes gt/gt0/rc6_residency_ms or gt0/rc6_residency_ms;
      # xe exposes device/tile0/gt0/gtidle/idle_residency_ms.
      rc6_file=""
      if [ -r "$card/gt/gt0/rc6_residency_ms" ]; then
        rc6_file="$card/gt/gt0/rc6_residency_ms"
      elif [ -r "$card/gt0/rc6_residency_ms" ]; then
        rc6_file="$card/gt0/rc6_residency_ms"
      elif [ -r "$card/device/tile0/gt0/gtidle/idle_residency_ms" ]; then
        rc6_file="$card/device/tile0/gt0/gtidle/idle_residency_ms"
      fi
      if [ -n "$rc6_file" ]; then
        IFS= read -r rc6_val < "$rc6_file"
        rc6_val=$(trim_ws "$rc6_val")
        case "$rc6_val" in *[!0-9]*|'') ;; *) rc6_ms=$rc6_val ;; esac
      fi
      # i915 exposes temp1_input; xe exposes temp2_input
      for hwmon in "$card"/device/hwmon/hwmon*; do
        tfile=""
        if [ -r "$hwmon/temp1_input" ]; then tfile="$hwmon/temp1_input"
        elif [ -r "$hwmon/temp2_input" ]; then tfile="$hwmon/temp2_input"
        fi
        if [ -n "$tfile" ]; then
          IFS= read -r tval < "$tfile"
          tval=$(trim_ws "$tval")
          case "$tval" in *[!0-9]*|'') ;; *)
            if [ "$tval" -gt 0 ] && [ "$tval" -lt 150000 ]; then
              gtemp=$(((tval + 500) / 1000))
              break
            fi
          ;; esac
        fi
      done
      [ "$is_primary" -eq 1 ] && has_app=1
    fi
  fi

  gpu_lines+=("${prio}|${card_id}|${gvendor}|${gname}|${is_primary}|${powered}|${has_app}|${gusage}|${gtemp}|${rc6_ms}")
done

if [ "${#gpu_lines[@]}" -gt 0 ]; then
  while IFS= read -r sorted_line; do
    # Strip sort priority prefix before emitting
    printf 'GPU|%s\n' "${sorted_line#*|}"
  done < <(printf '%s\n' "${gpu_lines[@]}" | sort -t'|' -k1,1n -k2,2)
fi

# ---------------------------------------------------------------------------
# Active Network Links (only UP + carrier + global IP; ETH/WIFI or ETH-1/WIFI-1)
# ---------------------------------------------------------------------------
declare -A default_rank=()
rank_counter=1
while read -r def_dev; do
  [ -n "$def_dev" ] || continue
  if [ -z "${default_rank[$def_dev]:-}" ]; then
    default_rank["$def_dev"]=$rank_counter
    rank_counter=$((rank_counter + 1))
  fi
done < <(run_bounded 1 ip route show default 2>/dev/null | awk '{ for (i = 1; i <= NF; i++) if ($i == "dev") { print $(i + 1); break } }' | head -n 16)

declare -a net_candidates=()
for net_dir in /sys/class/net/*; do
  dev="${net_dir##*/}"
  [ "$dev" = "lo" ] && continue
  # Physical interfaces only (skip docker, veth, bridges, tailscale, tun/tap)
  [ -e "$net_dir/device" ] || continue
  [ -r "$net_dir/operstate" ] || continue
  IFS= read -r oper < "$net_dir/operstate"
  [ "$oper" = "up" ] || continue
  if [ -r "$net_dir/carrier" ]; then
    IFS= read -r carrier < "$net_dir/carrier"
    [ "$carrier" = "1" ] || continue
  fi
  # Must have an active global IPv4/IPv6 address
  if [ -z "$(run_bounded 1 ip -o addr show dev "$dev" scope global 2>/dev/null | head -n 1)" ]; then
    continue
  fi

  if [ -d "$net_dir/wireless" ] || [ -d "$net_dir/phy80211" ]; then
    nkind="wifi"
    kind_prio=2
  else
    nkind="eth"
    kind_prio=1
  fi

  drank="${default_rank[$dev]:-99}"
  net_candidates+=("${drank}|${kind_prio}|${dev}|${nkind}")
done

# Fallback if no physical interface is up (e.g., VPN-only/tethered default route)
if [ "${#net_candidates[@]}" -eq 0 ]; then
  for def_dev in "${!default_rank[@]}"; do
    [ "$def_dev" = "lo" ] && continue
    net_dir="/sys/class/net/$def_dev"
    [ -r "$net_dir/operstate" ] || continue
    IFS= read -r oper < "$net_dir/operstate"
    [ "$oper" = "down" ] && continue
    if [ -n "$(run_bounded 1 ip -o addr show dev "$def_dev" scope global 2>/dev/null | head -n 1)" ]; then
      net_candidates+=("${default_rank[$def_dev]}|3|${def_dev}|net")
    fi
  done
fi

if [ "${#net_candidates[@]}" -gt 0 ]; then
  declare -a sorted_nets=()
  eth_total=0
  wifi_total=0
  net_total=0
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    sorted_nets+=("$entry")
    case "${entry##*|}" in
      eth) eth_total=$((eth_total + 1)) ;;
      wifi) wifi_total=$((wifi_total + 1)) ;;
      *) net_total=$((net_total + 1)) ;;
    esac
  done < <(printf '%s\n' "${net_candidates[@]}" | sort -t'|' -k1,1n -k2,2n -k3,3)

  eth_idx=1
  wifi_idx=1
  net_idx=1
  for entry in "${sorted_nets[@]}"; do
    IFS='|' read -r _ _ dev nkind <<< "$entry"
    net_dir="/sys/class/net/$dev"
    rx=0
    tx=0
    [ -r "$net_dir/statistics/rx_bytes" ] && IFS= read -r rx < "$net_dir/statistics/rx_bytes"
    [ -r "$net_dir/statistics/tx_bytes" ] && IFS= read -r tx < "$net_dir/statistics/tx_bytes"
    rx=$(trim_ws "$rx")
    tx=$(trim_ws "$tx")
    case "$rx" in *[!0-9]*|'') rx=0 ;; esac
    case "$tx" in *[!0-9]*|'') tx=0 ;; esac

    speed_mbps=0
    if [ "$nkind" = "wifi" ]; then
      if command -v iw >/dev/null 2>&1; then
        speed_mbps=$(run_bounded 1 iw dev "$dev" link 2>/dev/null | awk '/rx bitrate:/ { printf "%d", $3 + 0.5; exit }')
        speed_mbps=$(trim_ws "$speed_mbps")
        case "$speed_mbps" in *[!0-9]*|'') speed_mbps=0 ;; esac
      fi
      if [ "$wifi_total" -gt 1 ]; then
        nlabel="WIFI-${wifi_idx}"
      else
        nlabel="WIFI"
      fi
      wifi_idx=$((wifi_idx + 1))
    elif [ "$nkind" = "eth" ]; then
      if [ -r "$net_dir/speed" ]; then
        IFS= read -r raw_speed < "$net_dir/speed"
        raw_speed=$(trim_ws "$raw_speed")
        case "$raw_speed" in *[!0-9]*|'') raw_speed=0 ;; *) speed_mbps=$raw_speed ;; esac
      fi
      if [ "$eth_total" -gt 1 ]; then
        nlabel="ETH-${eth_idx}"
      else
        nlabel="ETH"
      fi
      eth_idx=$((eth_idx + 1))
    else
      if [ "$net_total" -gt 1 ]; then
        nlabel="NET-${net_idx}"
      else
        nlabel="NET"
      fi
      net_idx=$((net_idx + 1))
    fi

    printf 'NET|%s|%s|%s|%s|%s|%s\n' "$dev" "$nkind" "$nlabel" "$rx" "$tx" "$speed_mbps"
  done
fi
