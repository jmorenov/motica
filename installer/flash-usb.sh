#!/usr/bin/env bash
# Safely writes a Debian ISO image to an external USB drive on macOS or Linux.
# Refuses internal, virtual, read-only, or non-USB disks.

set -euo pipefail

ISO_PATH=""
TARGET_DEVICE=""
EXPECTED_SHA256=""
ASSUME_YES="0"
DRY_RUN="0"

usage() {
  cat <<'EOF'
Usage: flash-usb.sh [options]

Options:
  --iso <path>       Path to the Debian .iso file
                     (default: newest ~/Downloads/debian-*-amd64-netinst.iso)
  --device <disk>    Target external USB disk (e.g. disk4 or /dev/disk4 on macOS;
                     sdb or /dev/sdb on Linux)
  --sha256 <hash>    Verify ISO SHA256 checksum before flashing
  --dry-run          Validate ISO and target USB drive, print commands, do not write
  --yes              Skip interactive confirmation prompt
  -h, --help         Show this help
EOF
}

log() {
  printf '[motica-usb] %s\n' "$*"
}

die() {
  printf '[motica-usb] ERROR: %s\n' "$*" >&2
  exit 1
}

parse_args() {
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --iso)
        [ "$#" -ge 2 ] || die "--iso requires a value"
        ISO_PATH="$2"
        shift 2
        ;;
      --device)
        [ "$#" -ge 2 ] || die "--device requires a value"
        TARGET_DEVICE="$2"
        shift 2
        ;;
      --sha256)
        [ "$#" -ge 2 ] || die "--sha256 requires a value"
        EXPECTED_SHA256="$2"
        shift 2
        ;;
      --dry-run)
        DRY_RUN="1"
        shift
        ;;
      --yes)
        ASSUME_YES="1"
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        die "Unknown argument: $1"
        ;;
    esac
  done
}

resolve_iso() {
  if [ -z "$ISO_PATH" ]; then
    local candidate=""
    local f
    for f in "$HOME"/Downloads/debian-*-amd64-netinst.iso; do
      [ -f "$f" ] || continue
      candidate="$f"
    done
    [ -n "$candidate" ] || die "No --iso given and no debian-*-amd64-netinst.iso found in $HOME/Downloads"
    ISO_PATH="$candidate"
  fi

  [ -f "$ISO_PATH" ] || die "ISO file not found: $ISO_PATH"
  [ -r "$ISO_PATH" ] || die "ISO file is not readable: $ISO_PATH"
  log "Using ISO: $ISO_PATH"

  if [ -z "$EXPECTED_SHA256" ] && [ -r "${ISO_PATH}.sha256" ]; then
    EXPECTED_SHA256="$(awk '{print $1; exit}' "${ISO_PATH}.sha256")"
  fi

  if [ -n "$EXPECTED_SHA256" ]; then
    log "Verifying SHA256 checksum..."
    local actual=""
    if command -v shasum >/dev/null 2>&1; then
      actual="$(shasum -a 256 "$ISO_PATH" | awk '{print $1}')"
    elif command -v sha256sum >/dev/null 2>&1; then
      actual="$(sha256sum "$ISO_PATH" | awk '{print $1}')"
    else
      die "Neither shasum nor sha256sum is available to verify checksum."
    fi
    [ "$actual" = "$EXPECTED_SHA256" ] || die "SHA256 mismatch: expected $EXPECTED_SHA256, got $actual"
    log "SHA256 OK: $actual"
  fi
}

confirm_target() {
  local disk_label="$1"
  if [ "$DRY_RUN" = "1" ] || [ "$ASSUME_YES" = "1" ]; then
    return
  fi
  [ -t 0 ] || die "Refusing to erase $disk_label without interactive terminal (or pass --yes)."
  printf '\nWARNING: ALL DATA ON %s WILL BE ERASED.\n' "$disk_label"
  printf 'Type "%s" to continue: ' "$disk_label"
  local reply=""
  read -r reply
  [ "$reply" = "$disk_label" ] || die "Aborted by user."
}

macos_field() {
  local info="$1"
  local key="$2"
  printf '%s\n' "$info" | awk -F: -v k="$key" '
    $1 ~ "^[[:space:]]*" k "[[:space:]]*$" {
      sub(/^[^:]*:[[:space:]]*/, "", $0)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", $0)
      print $0
      exit
    }
  '
}

flash_macos() {
  if [ -z "$TARGET_DEVICE" ]; then
    log "Detected external physical disks:"
    diskutil list external physical
    [ -t 0 ] || die "Pass --device <diskN> (e.g. --device disk4)."
    printf '\nEnter target disk identifier (e.g. disk4): '
    read -r TARGET_DEVICE
  fi

  local disk_id="${TARGET_DEVICE#/dev/}"
  disk_id="${disk_id#r}"
  [[ "$disk_id" =~ ^disk[0-9]+$ ]] || die "Expected a whole disk identifier like disk4, got: $TARGET_DEVICE"

  local info
  info="$(diskutil info "$disk_id" 2>/dev/null)" || die "Disk not found: $disk_id"

  local whole virtual location protocol read_only media_name disk_size
  whole="$(macos_field "$info" "Whole")"
  virtual="$(macos_field "$info" "Virtual")"
  location="$(macos_field "$info" "Device Location")"
  protocol="$(macos_field "$info" "Protocol")"
  read_only="$(macos_field "$info" "Media Read-Only")"
  media_name="$(macos_field "$info" "Device / Media Name")"
  disk_size="$(macos_field "$info" "Disk Size")"

  [ "$whole" = "Yes" ] || die "Refusing $disk_id: not a whole disk (Whole=$whole)."
  [ "$virtual" = "No" ] || die "Refusing $disk_id: virtual disk (Virtual=$virtual)."
  [ "$location" = "External" ] || die "Refusing $disk_id: not external (Device Location=$location)."
  [ "$protocol" = "USB" ] || die "Refusing $disk_id: protocol is $protocol, expected USB."
  [ "$read_only" = "No" ] || die "Refusing $disk_id: media is read-only."

  log "Target validated: /dev/${disk_id} (${media_name}, ${disk_size}, ${protocol}, ${location})"
  diskutil list "/dev/${disk_id}"

  confirm_target "$disk_id"

  if [ "$DRY_RUN" = "1" ]; then
    log "[dry-run] diskutil unmountDisk /dev/${disk_id}"
    log "[dry-run] sudo dd if=\"$ISO_PATH\" of=\"/dev/r${disk_id}\" bs=4m status=progress"
    log "[dry-run] sync"
    log "[dry-run] diskutil eject /dev/${disk_id}"
    return
  fi

  log "Unmounting /dev/${disk_id}..."
  diskutil unmountDisk "/dev/${disk_id}"

  log "Flashing ISO to /dev/r${disk_id} (sudo required)..."
  sudo dd if="$ISO_PATH" of="/dev/r${disk_id}" bs=4m status=progress
  sync

  log "Ejecting /dev/${disk_id}..."
  diskutil eject "/dev/${disk_id}"
  log "USB drive ready. You can remove it and boot the mini PC from it."
}

flash_linux() {
  if [ -z "$TARGET_DEVICE" ]; then
    log "Detected USB block devices:"
    lsblk -d -p -o NAME,TRAN,SIZE,MODEL | awk 'NR==1 || $2=="usb"'
    [ -t 0 ] || die "Pass --device /dev/sdX."
    printf '\nEnter target USB device path (e.g. /dev/sdb): '
    read -r TARGET_DEVICE
  fi

  local dev_path="$TARGET_DEVICE"
  [[ "$dev_path" == /dev/* ]] || dev_path="/dev/${dev_path}"
  [ -b "$dev_path" ] || die "Block device not found: $dev_path"

  local dev_type dev_tran dev_ro dev_size dev_model
  dev_type="$(lsblk -dn -o TYPE "$dev_path")"
  dev_tran="$(lsblk -dn -o TRAN "$dev_path")"
  dev_ro="$(lsblk -dn -o RO "$dev_path")"
  dev_size="$(lsblk -dn -o SIZE "$dev_path")"
  dev_model="$(lsblk -dn -o MODEL "$dev_path")"

  [ "$dev_type" = "disk" ] || die "Refusing $dev_path: expected TYPE=disk, got $dev_type."
  [ "$dev_tran" = "usb" ] || die "Refusing $dev_path: expected TRAN=usb, got ${dev_tran:-none}."
  [ "$dev_ro" = "0" ] || die "Refusing $dev_path: device is read-only."

  log "Target validated: $dev_path (${dev_model}, ${dev_size}, usb)"
  lsblk -o NAME,SIZE,FSTYPE,LABEL,MOUNTPOINTS "$dev_path"

  confirm_target "$dev_path"

  if [ "$DRY_RUN" = "1" ]; then
    log "[dry-run] Unmount mounted partitions under $dev_path"
    log "[dry-run] sudo dd if=\"$ISO_PATH\" of=\"$dev_path\" bs=4M status=progress conv=fsync"
    log "[dry-run] sync"
    return
  fi

  local part
  while IFS= read -r part; do
    [ -n "$part" ] || continue
    sudo umount "$part" || true
  done < <(lsblk -ln -o PATH,MOUNTPOINT "$dev_path" | awk '$2 != "" {print $1}')

  log "Flashing ISO to $dev_path (sudo required)..."
  sudo dd if="$ISO_PATH" of="$dev_path" bs=4M status=progress conv=fsync
  sync
  if command -v eject >/dev/null 2>&1; then
    sudo eject "$dev_path" || true
  fi
  log "USB drive ready. You can remove it and boot the mini PC from it."
}

main() {
  parse_args "$@"
  resolve_iso

  case "$(uname -s)" in
    Darwin)
      flash_macos
      ;;
    Linux)
      flash_linux
      ;;
    *)
      die "Unsupported operating system: $(uname -s)"
      ;;
  esac
}

main "$@"
