#!/usr/bin/env bash
# eject-drives.sh
#
# Safely eject all external drives (or a specific one) on Omarchy/Arch+Hyprland.
# Place this at: ~/.local/bin/eject-drives
# Make executable: chmod +x ~/.local/bin/eject-drives
#
# Usage:
#   eject-drives             → interactive: list & pick a drive to eject
#   eject-drives --all       → eject ALL external drives automatically
#   eject-drives /dev/sdb    → eject a specific device
#   eject-drives --help      → show this help
#
# Dependencies (all present in a standard Omarchy install):
#   - udisks2   (udisksctl)
#   - util-linux (lsblk)
#   - libnotify (notify-send) — for desktop notifications

set -euo pipefail

# ── helpers ────────────────────────────────────────────────────────────────────

notify() {
  local urgency="${1:-normal}"
  local title="${2:-Eject Drives}"
  local msg="${3:-}"
  # notify-send is optional; fallback to echo if unavailable
  if command -v notify-send &>/dev/null; then
    notify-send --urgency="$urgency" --app-name="Eject Drives" "$title" "$msg"
  fi
  echo "[$urgency] $title: $msg"
}

get_external_drives() {
  # List block devices that are:
  #   - not internal (TRAN != sata/nvme/mmc when internal, or hotplug=1)
  #   - removable or connected via USB/Thunderbolt
  #   - have at least one mounted partition
  lsblk -J -o NAME,TRAN,HOTPLUG,MOUNTPOINTS,TYPE,SIZE,LABEL 2>/dev/null \
    | python3 -c "
import json, sys

data = json.load(sys.stdin)
results = []

def walk(devices, parent=None):
    for dev in devices:
        name     = dev.get('name', '')
        tran     = dev.get('tran') or ''
        hotplug  = dev.get('hotplug', False)
        dtype    = dev.get('type', '')
        size     = dev.get('size', '')
        label    = dev.get('label') or ''
        mounts   = dev.get('mountpoints') or []
        children = dev.get('children') or []

        # Identify external: USB/Thunderbolt transport, or hotplug=true
        # Exclude loop, rom, internal nvme/sata that are not hotplug
        is_external = (
            tran in ('usb', 'thunderbolt')
            or (hotplug and tran not in ('sata', 'nvme', 'mmc', ''))
        )

        if dtype == 'disk' and is_external:
            # Collect all mount points from children
            all_mounts = [m for m in mounts if m]
            for child in children:
                all_mounts += [m for m in (child.get('mountpoints') or []) if m]
            results.append({
                'dev': f'/dev/{name}',
                'tran': tran,
                'size': size,
                'label': label,
                'mounts': all_mounts,
            })
        else:
            walk(children, name)

walk(data.get('blockdevices', []))

for r in results:
    mounts = ','.join(r['mounts']) if r['mounts'] else '(not mounted)'
    label  = f\" [{r['label']}]\" if r['label'] else ''
    print(f\"{r['dev']}|{r['tran']}|{r['size']}{label}|{mounts}\")
"
}

eject_device() {
  local dev="$1"

  # Validate it's a real block device
  if [[ ! -b "$dev" ]]; then
    notify critical "Eject Failed" "$dev is not a valid block device."
    return 1
  fi

  echo "→ Flushing write cache (sync)..."
  sync

  # Unmount all partitions belonging to this device
  local partitions
  partitions=$(lsblk -lno NAME,TYPE "$dev" | awk '$2=="part" || $2=="disk" {print "/dev/"$1}')

  for part in $partitions; do
    local mounts
    mounts=$(lsblk -lno MOUNTPOINTS "$part" 2>/dev/null | grep -v '^$' || true)
    if [[ -n "$mounts" ]]; then
      echo "→ Unmounting $part..."
      if ! udisksctl unmount -b "$part" --no-user-interaction 2>/dev/null; then
        # Fallback to umount
        while IFS= read -r mp; do
          [[ -z "$mp" ]] && continue
          umount "$mp" 2>/dev/null || true
        done <<< "$mounts"
      fi
    fi
  done

  # Power off the device (spins it down + signals safe removal)
  echo "→ Powering off $dev..."
  if udisksctl power-off -b "$dev" --no-user-interaction 2>/dev/null; then
    notify normal "✅ Ejected" "$(basename "$dev") was safely ejected. You can now unplug it."
    echo "✅ $(basename "$dev") safely ejected."
  else
    # udisksctl power-off may fail for some USB flash drives; eject is fine too
    if eject "$dev" 2>/dev/null; then
      notify normal "✅ Ejected" "$(basename "$dev") ejected."
      echo "✅ $(basename "$dev") ejected."
    else
      notify critical "⚠ Partial Eject" "$(basename "$dev") unmounted but could not be powered off. Safe to unplug."
      echo "⚠ $(basename "$dev") unmounted (power-off skipped — safe to unplug)."
    fi
  fi
}

usage() {
  grep '^# ' "$0" | sed 's/^# //' | head -20
  exit 0
}

# ── main ───────────────────────────────────────────────────────────────────────

case "${1:-}" in
  --help|-h) usage ;;

  --all)
    echo "🔍 Scanning for external drives..."
    mapfile -t drives < <(get_external_drives)

    if [[ ${#drives[@]} -eq 0 ]]; then
      notify normal "No Drives Found" "No external drives detected."
      echo "No external drives found."
      exit 0
    fi

    echo "Found ${#drives[@]} external drive(s):"
    for d in "${drives[@]}"; do
      dev=$(cut -d'|' -f1 <<< "$d")
      info=$(cut -d'|' -f2-4 <<< "$d")
      echo "  $dev  ($info)"
    done
    echo ""

    for d in "${drives[@]}"; do
      dev=$(cut -d'|' -f1 <<< "$d")
      echo "Ejecting $dev..."
      eject_device "$dev" || true
    done
    ;;

  /dev/*)
    # Direct device path given
    eject_device "$1"
    ;;

  "")
    # Interactive mode — list drives and let user pick
    echo "🔍 Scanning for external drives..."
    mapfile -t drives < <(get_external_drives)

    if [[ ${#drives[@]} -eq 0 ]]; then
      notify normal "No Drives Found" "No external drives detected."
      echo "No external drives found."
      exit 0
    fi

    echo ""
    echo "External drives detected:"
    echo "─────────────────────────────────────────────"
    i=1
    for d in "${drives[@]}"; do
      dev=$(cut -d'|' -f1 <<< "$d")
      tran=$(cut -d'|' -f2 <<< "$d")
      size=$(cut -d'|' -f3 <<< "$d")
      mnt=$(cut -d'|' -f4 <<< "$d")
      printf "  [%d] %-12s  %-6s  %-12s  %s\n" "$i" "$dev" "$tran" "$size" "$mnt"
      ((i++))
    done
    echo "  [a] Eject ALL"
    echo "  [q] Quit"
    echo "─────────────────────────────────────────────"
    read -rp "Choose a drive to eject: " choice

    case "$choice" in
      q|Q) echo "Cancelled."; exit 0 ;;
      a|A)
        for d in "${drives[@]}"; do
          dev=$(cut -d'|' -f1 <<< "$d")
          eject_device "$dev" || true
        done
        ;;
      *)
        if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#drives[@]} )); then
          dev=$(cut -d'|' -f1 <<< "${drives[$((choice-1))]}")
          eject_device "$dev"
        else
          echo "Invalid selection."
          exit 1
        fi
        ;;
    esac
    ;;

  *)
    echo "Unknown argument: $1"
    echo "Run with --help for usage."
    exit 1
    ;;
esac
