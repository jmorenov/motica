#!/usr/bin/env bash
# Workshop provisioning entrypoint.
# Uploads versions.yml and installer/ to the target Debian 13 mini PC and runs install-home.sh there
# with sudo, as a regular admin user that logs in with an SSH key (never as root).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

TARGET_HOST=""
SSH_USER="motica"
SSH_PORT="22"
ZIGBEE_PORT=""
ZIGBEE_ADAPTER=""
ZIGBEE_CHANNEL=""
SSH_KEY=""
TAILSCALE="0"
TAILSCALE_AUTHKEY_FILE=""
CLOUDFLARE_TOKEN_FILE=""
PUBLIC_HOSTNAME=""

usage() {
  cat <<'EOF'
Usage: provision.sh --host <ip-or-hostname> [--user <admin-user>] [options]

Options:
  --host <host>            Target mini PC IP or SSH hostname (required)
  --user <user>            Admin user on the target: a sudo user that logs in with your SSH key
                           (default: motica, the standard admin login on customer boxes; root is
                           refused because the installer disables root login)
  --ssh-port <port>        SSH port (default: 22)
  --ssh-key <path>         SSH private key to use (default: whatever ssh picks, e.g. ~/.ssh/id_ed25519)
  --zigbee-port <port>     Coordinator: tcp://<ip>:6638 (network) or /dev/serial/by-id/<id> (USB)
  --zigbee-adapter <name>  Zigbee2MQTT adapter driver (default on the target: ember)
  --zigbee-channel <num>   Zigbee channel 11-26, used only when the network is created (default: 20)
  --tailscale              Set up Tailscale for maintenance access by the Motica team (opt-in).
                           Without --tailscale-authkey-file a login URL is printed for you to open.
  --tailscale-authkey-file <path>
                           Local file with a Tailscale auth key, used once and deleted on the mini PC.
                           Needs --tailscale (or Tailscale set up by an earlier run).
  --cloudflare-tunnel-token-file <path>
                           Local file with the token of a remotely-managed Cloudflare Tunnel: customer
                           access by browser (opt-in). Stored root-only on the mini PC.
  --public-hostname <fqdn> The tunnel's public hostname (e.g. customer.example.com), Home Assistant's
                           external_url. Requires the tunnel.
  -h, --help               Show this help

Secret files are uploaded over ssh's stdin, never on a command line, and deleted on the mini PC.

Extra ssh options can be passed in the MOTICA_SSH_OPTS environment variable (split on spaces), e.g.
  MOTICA_SSH_OPTS="-o IdentityFile=~/.ssh/id_work -o IdentitiesOnly=yes"

Before the first run, copy your key to the target: ssh-copy-id motica@<host>
EOF
}

die() {
  printf '[motica-provision] ERROR: %s\n' "$*" >&2
  exit 1
}

log() {
  printf '[motica-provision] %s\n' "$*"
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --host)
      [ "$#" -ge 2 ] || die "--host requires a value"
      TARGET_HOST="$2"
      shift 2
      ;;
    --user)
      [ "$#" -ge 2 ] || die "--user requires a value"
      SSH_USER="$2"
      shift 2
      ;;
    --ssh-port)
      [ "$#" -ge 2 ] || die "--ssh-port requires a value"
      SSH_PORT="$2"
      shift 2
      ;;
    --ssh-key)
      [ "$#" -ge 2 ] || die "--ssh-key requires a value"
      SSH_KEY="$2"
      shift 2
      ;;
    --tailscale)
      TAILSCALE="1"
      shift
      ;;
    --tailscale-authkey-file)
      [ "$#" -ge 2 ] || die "--tailscale-authkey-file requires a value"
      TAILSCALE_AUTHKEY_FILE="$2"
      shift 2
      ;;
    --cloudflare-tunnel-token-file)
      [ "$#" -ge 2 ] || die "--cloudflare-tunnel-token-file requires a value"
      CLOUDFLARE_TOKEN_FILE="$2"
      shift 2
      ;;
    --public-hostname)
      [ "$#" -ge 2 ] || die "--public-hostname requires a value"
      PUBLIC_HOSTNAME="$2"
      shift 2
      ;;
    --zigbee-port)
      [ "$#" -ge 2 ] || die "--zigbee-port requires a value"
      ZIGBEE_PORT="$2"
      shift 2
      ;;
    --zigbee-adapter)
      [ "$#" -ge 2 ] || die "--zigbee-adapter requires a value"
      ZIGBEE_ADAPTER="$2"
      shift 2
      ;;
    --zigbee-channel)
      [ "$#" -ge 2 ] || die "--zigbee-channel requires a value"
      ZIGBEE_CHANNEL="$2"
      shift 2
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

[ -n "$TARGET_HOST" ] || { usage; exit 1; }
[ -n "$SSH_USER" ] || die "--user must not be empty: a sudo user on the target that logs in with your SSH key."
[ "$SSH_USER" != "root" ] || die "Refusing to provision as root: the installer disables root login over SSH. Use a sudo user."
[ -r "$REPO_ROOT/versions.yml" ] || die "Missing $REPO_ROOT/versions.yml"
[ -r "$REPO_ROOT/installer/install-home.sh" ] || die "Missing $REPO_ROOT/installer/install-home.sh"

# Checks a local secret file before anything is sent.
require_secret_file() {
  local option="$1" file="$2"
  if [ ! -f "$file" ] || [ ! -r "$file" ]; then
    die "$option: file not found or not readable: $file"
  fi
  [ -s "$file" ] || die "$option: file is empty: $file"
}

if [ -n "$TAILSCALE_AUTHKEY_FILE" ]; then
  TAILSCALE_AUTHKEY_FILE="${TAILSCALE_AUTHKEY_FILE/#\~/$HOME}"
  require_secret_file --tailscale-authkey-file "$TAILSCALE_AUTHKEY_FILE"
fi
if [ -n "$CLOUDFLARE_TOKEN_FILE" ]; then
  CLOUDFLARE_TOKEN_FILE="${CLOUDFLARE_TOKEN_FILE/#\~/$HOME}"
  require_secret_file --cloudflare-tunnel-token-file "$CLOUDFLARE_TOKEN_FILE"
fi
if [ -n "$PUBLIC_HOSTNAME" ] && [ -z "$CLOUDFLARE_TOKEN_FILE" ]; then
  log "--public-hostname without a token file: it only takes effect on a box whose tunnel was set up earlier."
fi

REMOTE_ARGS=(--admin-user "$SSH_USER")
[ -z "$ZIGBEE_PORT" ] || REMOTE_ARGS+=(--zigbee-port "$ZIGBEE_PORT")
[ -z "$ZIGBEE_ADAPTER" ] || REMOTE_ARGS+=(--zigbee-adapter "$ZIGBEE_ADAPTER")
[ -z "$ZIGBEE_CHANNEL" ] || REMOTE_ARGS+=(--zigbee-channel "$ZIGBEE_CHANNEL")
[ "$TAILSCALE" != "1" ] || REMOTE_ARGS+=(--tailscale)
[ -z "$PUBLIC_HOSTNAME" ] || REMOTE_ARGS+=(--public-hostname "$PUBLIC_HOSTNAME")

# Always under /tmp, never $TMPDIR: on macOS that is /var/folders/.../T/ and a control socket path
# over about 100 bytes makes ssh fail ("ControlPath too long").
CONTROL_DIR="$(mktemp -d /tmp/motica-ssh.XXXXXX)"
TARGET="${SSH_USER}@${TARGET_HOST}"
SSH_OPTS=(
  -p "$SSH_PORT"
  -o ControlMaster=auto
  -o "ControlPath=$CONTROL_DIR/%C"
  -o ControlPersist=600
)
REMOTE_DIR=""
cleanup() {
  if [ -n "$REMOTE_DIR" ]; then
    # shellcheck disable=SC2029
    ssh "${SSH_OPTS[@]}" "$TARGET" "rm -rf $(printf '%q' "$REMOTE_DIR")" >/dev/null 2>&1 || true
  fi
  ssh "${SSH_OPTS[@]}" -O exit "$TARGET" >/dev/null 2>&1 || true
  rm -rf "$CONTROL_DIR"
}
trap cleanup EXIT

if [ -n "$SSH_KEY" ]; then
  SSH_KEY="${SSH_KEY/#\~/$HOME}"
  [ -r "$SSH_KEY" ] || die "SSH key not found or not readable: $SSH_KEY"
  SSH_OPTS+=(-i "$SSH_KEY" -o IdentitiesOnly=yes)
fi
if [ -n "${MOTICA_SSH_OPTS:-}" ]; then
  # Intentional word splitting: the variable holds ssh options separated by spaces.
  # shellcheck disable=SC2206
  SSH_OPTS+=($MOTICA_SSH_OPTS)
fi

# macOS ships bsdtar, which stores extended attributes (LIBARCHIVE.xattr.com.apple.provenance,
# AppleDouble files) that GNU tar on Debian warns about. Leave them out; GNU tar has none to leave out.
# (${array[@]+...} below keeps an empty array legal under set -u on macOS's bash 3.2.)
TAR_OPTS=()
export COPYFILE_DISABLE=1
if tar --version 2>/dev/null | grep -qi bsdtar; then
  if tar --no-mac-metadata -cf /dev/null -T /dev/null 2>/dev/null; then
    TAR_OPTS+=(--no-mac-metadata)
  fi
  if tar --no-xattrs -cf /dev/null -T /dev/null 2>/dev/null; then
    TAR_OPTS+=(--no-xattrs)
  fi
fi


# The installer turns off password login, so the key must already work before it runs.
log "Checking key-based SSH login to ${TARGET}..."
if ! ssh_out="$(ssh "${SSH_OPTS[@]}" -o BatchMode=yes "$TARGET" true 2>&1)"; then
  printf '%s\n' "$ssh_out" >&2
  if printf '%s\n' "$ssh_out" | grep -q 'Permission denied'; then
    die "SSH login to ${TARGET} was refused (output above). If your key is not installed yet, run: ssh-copy-id -p ${SSH_PORT} ${TARGET}; for a non-default key, use --ssh-key <path>."
  fi
  die "SSH connection to ${TARGET} failed (ssh output above); this is not necessarily a key problem."
fi

REMOTE_DIR="$(ssh "${SSH_OPTS[@]}" "$TARGET" 'mktemp -d /tmp/motica-install.XXXXXX')"
[ -n "$REMOTE_DIR" ] || die "Could not create a working directory on ${TARGET_HOST}."

log "Uploading installer to ${TARGET_HOST}:${REMOTE_DIR}..."
# shellcheck disable=SC2029  # remote paths are quoted locally on purpose
tar ${TAR_OPTS[@]+"${TAR_OPTS[@]}"} -czf - -C "$REPO_ROOT" versions.yml installer/install-home.sh | \
  ssh "${SSH_OPTS[@]}" "$TARGET" "tar -xzf - -C $(printf '%q' "$REMOTE_DIR")"

# Secrets travel on ssh's stdin into 0600 files inside the 0700 work directory: they are never part
# of a command line, so they cannot show up in ps, shell history or sudo/auth logs. The installer
# deletes them after use, and the cleanup below removes the whole directory anyway.
upload_secret() {
  local local_file="$1" remote_name="$2"
  # shellcheck disable=SC2029
  ssh "${SSH_OPTS[@]}" "$TARGET" "umask 077 && cat > $(printf '%q' "$REMOTE_DIR/$remote_name")" <"$local_file" \
    || die "Could not upload $remote_name to ${TARGET_HOST}."
}
if [ -n "$TAILSCALE_AUTHKEY_FILE" ]; then
  upload_secret "$TAILSCALE_AUTHKEY_FILE" tailscale-authkey
  REMOTE_ARGS+=(--tailscale-authkey-file "$REMOTE_DIR/tailscale-authkey")
fi
if [ -n "$CLOUDFLARE_TOKEN_FILE" ]; then
  upload_secret "$CLOUDFLARE_TOKEN_FILE" cloudflare-tunnel-token
  REMOTE_ARGS+=(--cloudflare-tunnel-token-file "$REMOTE_DIR/cloudflare-tunnel-token")
fi

REMOTE_CMD="sudo bash $(printf '%q' "$REMOTE_DIR/installer/install-home.sh") --versions $(printf '%q' "$REMOTE_DIR/versions.yml") $(printf '%q ' "${REMOTE_ARGS[@]}")
status=\$?
rm -rf $(printf '%q' "$REMOTE_DIR")
exit \$status"

# A terminal lets sudo ask for the admin password; without one, sudo must be passwordless.
TTY_OPT=(-T)
[ ! -t 0 ] || TTY_OPT=(-t)

log "Running install-home.sh on ${TARGET_HOST} with sudo..."
# shellcheck disable=SC2029
ssh "${SSH_OPTS[@]}" "${TTY_OPT[@]}" "$TARGET" "$REMOTE_CMD"
log "Provisioning of ${TARGET_HOST} finished."
