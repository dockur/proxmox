#!/usr/bin/env bash
set -Eeuo pipefail

# Docker environment variables
: "${DEBUG:="N"}"            # Enable debugging
: "${PASSWORD:="root"}"      # Default password
: "${PASSWORD_HASH:=""}"     # Default password hash
: "${SSH:="N"}"              # Enable SSH server
: "${REQUIRE_KVM:="Y"}"      # Require /dev/kvm by default
: "${REQUIRE_FUSE:="Y"}"     # Require /dev/fuse by default
: "${SHM_SIZE:="1G"}"        # Remount /dev/shm to this size

# Helper functions
info () { printf "%b%s%b" "\E[1;34m❯ \E[1;36m" "${1:-}" "\E[0m\n"; }
error () { printf "%b%s%b" "\E[1;31m❯ " "ERROR: ${1:-}" "\E[0m\n" >&2; }
warn () { printf "%b%s%b" "\E[1;31m❯ " "Warning: ${1:-}" "\E[0m\n" >&2; }

strip() {
  local value="${1:-}"

  # Remove surrounding whitespace
  value="${value#"${value%%[![:space:]]*}"}"
  value="${value%"${value##*[![:space:]]}"}"

  # Remove leading/trailing single/double quotes
  value="${value%\"}"
  value="${value#\"}"
  value="${value%\'}"
  value="${value#\'}"

  # Remove surrounding whitespace again
  value="${value#"${value%%[![:space:]]*}"}"
  value="${value%"${value##*[![:space:]]}"}"

  printf '%s' "$value"
}

enabled() {

  local value
  value=$(strip "${1:-}")

  case "${value,,}" in
    y|yes|true|1|on|enable|enabled) return 0 ;;
    *) return 1 ;;
  esac
}

disabled() {

  local value
  value=$(strip "${1:-}")

  case "${value,,}" in
    n|no|none|false|0|off|disable|disabled) return 0 ;;
    *) return 1 ;;
  esac
}

require_cmd() {

  command -v "$1" >/dev/null 2>&1 || {
    error "Required command not found: $1"
    exit 21
  }

  return 0
}

require_file() {

  [ -f "$1" ] || {
    error "Required file not found: $1"
    exit 22
  }

  return 0
}

is_public_key_file() {

  local file="$1"

  [ -f "$file" ] && [ -s "$file" ] || return 1
  grep -q 'PRIVATE KEY' "$file" && return 1
  grep -Eq '(^|[[:space:]])(ssh-(rsa|ed25519|dss)(-[^[:space:]]+)?|ecdsa-sha2-[^[:space:]]+|sk-(ssh|ecdsa)-[^[:space:]]+)[[:space:]]' "$file" || return 1
  ssh-keygen -l -f "$file" > /dev/null 2>&1
}

continue_or_exit() {

  local code="$1"

  if enabled "$DEBUG"; then
    warn "DEBUG is enabled (DEBUG=${DEBUG}), continuing despite previous error."
    return 0
  fi

  exit "$code"
}

check_privileged() {

  local cap_bnd
  local last_cap
  local max_cap

  cap_bnd="$(grep '^CapBnd:' /proc/$$/status | awk '{print $2}')"
  cap_bnd="$(printf "%d" "0x${cap_bnd}")"

  last_cap="$(cat /proc/sys/kernel/cap_last_cap)"
  max_cap="$(((1 << (last_cap + 1)) - 1))"

  if [ "$cap_bnd" -ne "$max_cap" ]; then
    error "Please start the container with the --privileged flag!"
    continue_or_exit 14
  fi

  return 0
}

check_fuse() {

  if disabled "$REQUIRE_FUSE"; then
    return 0
  fi

  if [ ! -c /dev/fuse ]; then
    error "Could not access /dev/fuse. Make sure the fuse kernel module is loaded and /dev/fuse is passed into the container."
    continue_or_exit 16
  fi

  if [ ! -r /dev/fuse ] || [ ! -w /dev/fuse ]; then
    error "/dev/fuse exists but is not readable/writable."
    continue_or_exit 17
  fi

  return 0
}

check_kvm() {
  local kvm_err=""
  local flags=""

  if disabled "$REQUIRE_KVM"; then
    return 0
  fi

  if [ ! -e /dev/kvm ]; then
    kvm_err="(/dev/kvm is missing)"
  elif [ ! -c /dev/kvm ]; then
    kvm_err="(/dev/kvm is not a character device)"
  elif [ ! -r /dev/kvm ] || [ ! -w /dev/kvm ]; then
    kvm_err="(/dev/kvm is not readable/writable)"
  elif ! sh -c 'echo -n > /dev/kvm' >/dev/null 2>&1; then
    kvm_err="(/dev/kvm is not usable from inside the container)"
  elif [ "$(uname -m)" = "x86_64" ]; then
    flags="$(sed -ne '/^flags/s/^.*: //p' /proc/cpuinfo | head -n1 || true)"

    if ! grep -Eqw 'vmx|svm' <<< "$flags"; then
      kvm_err="(hardware virtualization flag vmx/svm is missing)"
    fi
  fi

  if [ -n "$kvm_err" ]; then
    error "KVM acceleration is not available $kvm_err."
    continue_or_exit 19
  fi

  return 0
}

check_kernel_features() {

  local kernel_release
  local kernel_version
  local kernel_major
  local kernel_minor
  local io_uring_disabled=""
  local probe=""

  kernel_release="$(uname -r)"
  kernel_version="${kernel_release%%-*}"
  IFS=. read -r kernel_major kernel_minor _ <<< "$kernel_version"
  kernel_major="${kernel_major:-0}"
  kernel_minor="${kernel_minor:-0}"

  if (( kernel_major < 3 || (kernel_major == 3 && kernel_minor < 15) )); then
    warn "Host kernel ${kernel_release} is older than Linux 3.15, the minimum supported by systemd 257. The container may not work correctly; upgrading the host kernel is recommended."
  fi

  if [ -r /proc/sys/kernel/io_uring_disabled ]; then
    io_uring_disabled="$(cat /proc/sys/kernel/io_uring_disabled 2>/dev/null || true)"

    if [ "$io_uring_disabled" = "2" ]; then
      warn "io_uring is disabled by the host kernel. Proxmox defaults compatible VM disks to aio=io_uring, so affected VMs may fail to start. Enable io_uring on the host or set the disk Async IO mode to threads."
      return 0
    fi
  fi

  if command -v qemu-img >/dev/null 2>&1; then
    probe="/tmp/.proxmox-io-uring.$$"
    : > "$probe"

    if ! qemu-img info --image-opts "driver=raw,file.driver=file,file.filename=$probe,file.aio=io_uring" >/dev/null 2>&1; then
      rm -f "$probe"

      if (( kernel_major < 5 || (kernel_major == 5 && kernel_minor < 1) )); then
        warn "Host kernel ${kernel_release} does not provide usable io_uring support. Proxmox defaults compatible VM disks to aio=io_uring, so affected VMs may fail to start. Upgrade the host kernel or set the disk Async IO mode to threads."
      else
        warn "io_uring is unavailable from inside this container. Check host kernel and container security restrictions. Proxmox defaults compatible VM disks to aio=io_uring, so affected VMs may fail to start; set the disk Async IO mode to threads if io_uring cannot be enabled."
      fi
    fi

    rm -f "$probe"
    return 0
  fi

  if (( kernel_major < 5 || (kernel_major == 5 && kernel_minor < 1) )); then
    warn "Host kernel ${kernel_release} predates upstream io_uring support in Linux 5.1. Proxmox defaults compatible VM disks to aio=io_uring, so affected VMs may fail to start. Upgrade the host kernel or set the disk Async IO mode to threads."
  fi

  return 0
}

check_cgroups() {

  if [ ! -d /sys/fs/cgroup ]; then
    error "/sys/fs/cgroup is missing. systemd inside the container will not work correctly."
    continue_or_exit 25
  fi

  if [ ! -w /sys/fs/cgroup ]; then
    warn "/sys/fs/cgroup is not writable. systemd or nested services may fail unless the container is configured with writable cgroups."
  fi

  if [ ! -f /sys/fs/cgroup/cgroup.controllers ] && [ ! -d /sys/fs/cgroup/system.slice ]; then
    warn "Could not clearly detect cgroup v2 or a systemd cgroup hierarchy."
  fi

  return 0
}

check_systemd_command() {

  if [ "$#" -eq 0 ]; then
    error "No command specified. This image should normally be started with systemd as PID 1."
    exit 26
  fi

  case "$1" in
    /sbin/init|/lib/systemd/systemd|/usr/lib/systemd/systemd|systemd|init)
      return 0
      ;;
    *)
      warn "Container command is '$*'. For Proxmox VE this should usually be systemd, for example: /sbin/init"
      ;;
  esac

  return 0
}

remount_shm() {

  if [ ! -d /dev/shm ]; then
    warn "/dev/shm does not exist."
    return 0
  fi

  if ! mountpoint -q /dev/shm; then
    warn "/dev/shm is not a mountpoint."
    return 0
  fi

  if ! mount -o "remount,size=${SHM_SIZE}" /dev/shm; then
    warn "Could not remount /dev/shm with size=${SHM_SIZE}."
  fi

  return 0
}

set_timezone() {
  local zone="$1"

  if [ ! -f "/usr/share/zoneinfo/$zone" ]; then
    echo "Invalid timezone: $zone" >&2
    exit 18
  fi

  ln -snf "/usr/share/zoneinfo/$zone" /etc/localtime
  echo "$zone" > /etc/timezone
}

check_localtime() {

  if [ ! -e /etc/localtime ] && [ ! -L /etc/localtime ]; then
    return 1
  fi

  local target
  target="$(readlink -f /etc/localtime 2>/dev/null || true)"

  if [ -z "$target" ] || [ ! -f "$target" ] || [ ! -s "$target" ]; then
    echo "Invalid TZ value." >&2
    exit 1
  fi

  return 0
}

prepare_directory() {

  local path="$1"
  local owner="$2"
  local mode="${3:-}"

  mkdir -p "$path"
  chown "$owner" "$path" || :

  if [ -n "$mode" ]; then
    chmod "$mode" "$path" || :
  fi

  return 0
}

setup_ssh() {

  local key=""
  local source=""

  # Key files are bind-mounted read-only here; keep the directory root-only.
  prepare_directory "/run/ssh-imports" "root:root" "0700"

  # Keep SSH disabled until its configuration is complete.
  ln -sf /dev/null /etc/systemd/system/ssh.service
  ln -sf /dev/null /etc/systemd/system/ssh.socket
  rm -f \
    /etc/systemd/system/multi-user.target.wants/ssh.service \
    /etc/systemd/system/sockets.target.wants/ssh.socket

  if disabled "$SSH"; then
    return 0
  fi

  require_cmd ssh-keygen
  require_cmd sshd

  if is_public_key_file /run/ssh-imports/authorized_keys.in; then
    source=/run/ssh-imports/authorized_keys.in
  elif [ -f /run/ssh-imports/authorized_keys.in ] && [ -s /run/ssh-imports/authorized_keys.in ]; then
    error "Invalid SSH authorized key (expected a public key)."
    return 1
  elif is_public_key_file /run/ssh-imports/id_ed25519.pub.in; then
    source=/run/ssh-imports/id_ed25519.pub.in
  elif [ -f /run/ssh-imports/id_ed25519.pub.in ] && [ -s /run/ssh-imports/id_ed25519.pub.in ]; then
    error "Invalid SSH public key (expected a public key)."
    return 1
  elif [ -f /run/ssh-imports/id_ed25519.in ] && [ -s /run/ssh-imports/id_ed25519.in ]; then
    if ! key=$(ssh-keygen -y -f /run/ssh-imports/id_ed25519.in -P "" 2>/dev/null); then
      error "Failed to derive a public key from /run/ssh-imports/id_ed25519.in (is it passphrase-protected?)."
      return 1
    fi
  else
    error "No SSH authorized key found. Set SSH_AUTHORIZED_KEY, SSH_PUBKEY_PATH, or SSH_PRIVATE_KEY_PATH."
    return 1
  fi

  if ! ssh-keygen -A > /dev/null 2>&1; then
    error "Failed to generate the SSH host keys."
    return 1
  fi

  prepare_directory "/root/.ssh" "root:root" "0700"

  if [ -n "$source" ]; then
    if ! cat "$source" > /root/.ssh/authorized_keys.staged; then
      error "Failed to stage the SSH authorized key."
      return 1
    fi
  elif ! printf '%s\n' "$key" > /root/.ssh/authorized_keys.staged; then
    error "Failed to stage the SSH authorized key."
    return 1
  fi

  if ! is_public_key_file /root/.ssh/authorized_keys.staged; then
    error "Invalid SSH authorized key."
    return 1
  fi

  if [ -f /run/ssh-imports/id_ed25519.in ] && [ -s /run/ssh-imports/id_ed25519.in ]; then
    if ! cat /run/ssh-imports/id_ed25519.in > /root/.ssh/id_ed25519; then
      error "Failed to install /root/.ssh/id_ed25519."
      return 1
    fi
    chown root:root /root/.ssh/id_ed25519 || :
    chmod 600 /root/.ssh/id_ed25519 || :
  fi

  if is_public_key_file /run/ssh-imports/id_ed25519.pub.in; then
    if ! cat /run/ssh-imports/id_ed25519.pub.in > /root/.ssh/id_ed25519.pub; then
      error "Failed to install /root/.ssh/id_ed25519.pub."
      return 1
    fi
  elif [ -f /root/.ssh/id_ed25519 ]; then
    if ! ssh-keygen -y -f /root/.ssh/id_ed25519 -P "" > /root/.ssh/id_ed25519.pub 2>/dev/null; then
      rm -f /root/.ssh/id_ed25519.pub
      warn "Could not derive /root/.ssh/id_ed25519.pub (the private key may be passphrase-protected); continuing without it."
    fi
  fi

  if [ -f /root/.ssh/id_ed25519.pub ]; then
    chown root:root /root/.ssh/id_ed25519.pub || :
    chmod 644 /root/.ssh/id_ed25519.pub || :
  fi

  if ! cat > /usr/local/bin/install-authorized-keys <<'EOF'
#!/bin/sh
set -eu

source=/root/.ssh/authorized_keys.staged
cluster=/etc/pve/priv/authorized_keys
link=/root/.ssh/authorized_keys

if [ ! -s "$source" ]; then
  exit 0
fi

# Proxmox only creates /etc/pve after pve-cluster has started.
i=0
while ! mountpoint -q /etc/pve; do
  i=$((i + 1))
  if [ "$i" -ge 120 ]; then
    echo "Timed out waiting for /etc/pve." >&2
    exit 1
  fi
  sleep 1
done

if [ ! -d /etc/pve/priv ]; then
  mkdir -m 700 /etc/pve/priv
fi

tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT

# Preserve existing keys, including keys from other cluster nodes.
if [ -f "$cluster" ]; then
  cat "$cluster" >> "$tmp" || :
fi
cat "$source" >> "$tmp"
sort -u "$tmp" -o "$tmp"

# PVE creates this symlink later (from pveproxy); create it now so the key is
# written to the shared PVE file instead of a temporary regular file.
if [ ! -L "$link" ]; then
  rm -f "$link"
  ln -s "$cluster" "$link"
fi

# Do not block sshd when pmxcfs is read-only (for example, without quorum).
if [ ! -f "$cluster" ] || ! cmp -s "$tmp" "$cluster"; then
  if ! cat "$tmp" > "$cluster"; then
    echo "Could not update $cluster; keeping the existing file." >&2
  fi
fi
EOF
  then
    error "Failed to write /usr/local/bin/install-authorized-keys."
    return 1
  fi

  chmod 755 /usr/local/bin/install-authorized-keys || :

  prepare_directory "/etc/systemd/system/ssh.service.d" "root:root" "0755"

  if ! cat > /etc/systemd/system/ssh.service.d/10-authorized-keys.conf <<'EOF'
[Unit]
After=pve-cluster.service

[Service]
ExecStartPre=/usr/local/bin/install-authorized-keys
EOF
  then
    error "Failed to write the SSH authorized key service."
    return 1
  fi

  prepare_directory "/etc/ssh/sshd_config.d" "root:root" "0755"

  if ! cat > /etc/ssh/sshd_config.d/00-proxmox-docker.conf <<EOF
PermitRootLogin prohibit-password
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitEmptyPasswords no
PubkeyAuthentication yes
EOF
  then
    error "Failed to write the SSH server configuration."
    return 1
  fi

  # Use the regular service instead of the socket unit, and enable it.
  rm -f /etc/systemd/system/ssh.service

  prepare_directory "/etc/systemd/system/multi-user.target.wants" "root:root" "0755"
  ln -sf /lib/systemd/system/ssh.service /etc/systemd/system/multi-user.target.wants/ssh.service

  info "SSH server enabled."
  return 0
}

cleanup_stale_runtime_files() {

  rm -f \
    /run/pveproxy/pveproxy.pid \
    /run/pvedaemon/pvedaemon.pid \
    /run/pvestatd.pid \
    /run/qmeventd.pid \
    /run/pve-cluster.pid \
    /run/pmxcfs.pid \
    /run/corosync.pid \
    /run/rrdcached.pid \
    /run/watchdog-mux.pid \
    /run/pve-firewall.pid \
    /run/lxcfs.pid \
    /run/postfix/master.pid \
    /var/spool/postfix/pid/master.pid \
    /proxmox.end 2>/dev/null || :

    return 0
}

# Check environment
[ "$(id -u)" -ne "0" ] && error "Script must be executed with root privileges." && exit 11
[ ! -f "/usr/local/bin/entrypoint.sh" ] && error "Script must be run inside the container!" && exit 12

# Check basic required commands.
require_cmd awk
require_cmd grep
require_cmd mount
require_cmd mountpoint
require_cmd chpasswd

# Display version number
info "Starting Proxmox for Docker v$(</etc/version)..."
info "For support visit https://github.com/dockur/proxmox"
echo ""

# Check command before doing one-time setup.
check_systemd_command "$@"

if [ -n "$PASSWORD_HASH" ]; then
  printf 'root:%s\n' "$PASSWORD_HASH" | chpasswd -e
else
  printf 'root:%s\n' "$PASSWORD" | chpasswd
fi

# Runtime checks
check_privileged
check_cgroups
check_fuse
check_kvm
check_kernel_features

# Create loop device nodes required by LXC containers on directory storage.
/usr/local/bin/loop-devices.sh

# Set shm size to prevent cluster joining issues.
remount_shm

# If missing timezone and localtime set them.
if [ -n "${TZ:-}" ]; then
  set_timezone "$TZ"
elif ! check_localtime; then
  set_timezone "UTC"
fi

# Initialize network
# shellcheck source=src/network.sh
. /usr/local/bin/network.sh

# Ensure directory permissions.
prepare_directory "/var/lib/vz" "root:root" "0755"
prepare_directory "/var/lib/pve-cluster" "root:root" "0755"
prepare_directory "/var/log/pveproxy" "www-data:www-data" "0750"

# Common runtime directories used by PVE services.
prepare_directory "/run/pveproxy" "www-data:www-data" "0755"
prepare_directory "/run/pvedaemon" "root:root" "0755"
prepare_directory "/run/pve-cluster" "root:root" "0755"
prepare_directory "/run/lock" "root:root" "1777"
prepare_directory "/run/lock/lxc" "root:root" "0755"

# Remove stale runtime files from unclean container stops.
cleanup_stale_runtime_files

# Configure SSH access when enabled.
if ! setup_ssh; then
  warn "SSH remains disabled."
fi

echo "Booting Proxmox VE..."
exec "$@"
