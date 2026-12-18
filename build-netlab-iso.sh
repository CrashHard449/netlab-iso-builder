#!/usr/bin/env bash
#
# build-netlab-iso.sh — build a headless, CLI-only Debian live ISO with
#   nmap, tshark, bettercap and (optionally) metasploit-framework.
#
# Run as root on a Debian (or Debian container/VM) host with:
#   apt install live-build curl gnupg openssh-client
#
# Usage:
#   sudo ./build-netlab-iso.sh
#   sudo SSH_PUBKEY_FILE=~/.ssh/id_ed25519.pub ./build-netlab-iso.sh
#   sudo INCLUDE_METASPLOIT=0 ./build-netlab-iso.sh        # Debian-archive only
#   sudo MSF_KEY_FPR=<40-hex fingerprint> ./build-netlab-iso.sh   # non-interactive
#
# Only use the resulting image on systems/networks you own or are explicitly
# authorised to test.

set -euo pipefail

### Settings (override through the environment) ##############################
DIST="${DIST:-trixie}"
ARCH="${ARCH:-amd64}"
MIRROR="${MIRROR:-http://deb.debian.org/debian/}"
SECURITY_MIRROR="${SECURITY_MIRROR:-http://deb.debian.org/debian-security/}"
LIVE_HOSTNAME="${LIVE_HOSTNAME:-netlab}"
LIVE_LOCALE="${LIVE_LOCALE:-en_US.UTF-8}"
LIVE_KEYBOARD="${LIVE_KEYBOARD:-us}"
LIVE_TIMEZONE="${LIVE_TIMEZONE:-UTC}"
INCLUDE_METASPLOIT="${INCLUDE_METASPLOIT:-1}"
INCLUDE_FIRMWARE="${INCLUDE_FIRMWARE:-1}"      # common Wi-Fi/NIC firmware
MSF_KEY_URL="${MSF_KEY_URL:-https://apt.metasploit.com/metasploit-framework.gpg.key}"
MSF_KEY_FPR="${MSF_KEY_FPR:-}"                 # pin the expected fingerprint
SSH_PUBKEY_FILE="${SSH_PUBKEY_FILE:-}"         # your *public* key (optional)
BUILD_DIR="${BUILD_DIR:-$PWD/netlab-build}"
IMAGE_NAME="${IMAGE_NAME:-netlab-${DIST}-${ARCH}}"

### Helpers ##################################################################
die()  { echo "ERROR: $*" >&2; exit 1; }
info() { echo -e "\n==> $*"; }

[[ $EUID -eq 0 ]] || die "run as root (live-build needs it)"
for bin in lb curl gpg; do
  command -v "$bin" >/dev/null || die "missing dependency: $bin"
done
[[ -e "$BUILD_DIR" ]] && die "$BUILD_DIR already exists; remove it or set BUILD_DIR"

### Validate the optional SSH public key #####################################
if [[ -n "$SSH_PUBKEY_FILE" ]]; then
  [[ -f "$SSH_PUBKEY_FILE" ]] || die "SSH_PUBKEY_FILE not found: $SSH_PUBKEY_FILE"
  [[ $(stat -c %s "$SSH_PUBKEY_FILE") -lt 8192 ]] || die "key file suspiciously large"
  grep -q "PRIVATE KEY" "$SSH_PUBKEY_FILE" && die "that is a PRIVATE key — pass the .pub file"
  command -v ssh-keygen >/dev/null || die "ssh-keygen needed to validate the key"
  ssh-keygen -l -f "$SSH_PUBKEY_FILE" >/dev/null || die "not a valid SSH public key"
fi

mkdir -p "$BUILD_DIR"
cd "$BUILD_DIR"

### Fetch + verify the Rapid7 signing key (before touching anything else) ####
MSF_KEY_READY=0
if [[ "$INCLUDE_METASPLOIT" == "1" ]]; then
  info "Fetching Rapid7 (Metasploit) APT signing key"
  tmp_key="$(mktemp)"; trap 'rm -f "$tmp_key"' EXIT
  curl --proto '=https' --tlsv1.2 -fsSL "$MSF_KEY_URL" -o "$tmp_key"

  got_fpr="$(gpg --show-keys --with-colons "$tmp_key" | awk -F: '/^fpr:/{print $10; exit}')"
  got_uid="$(gpg --show-keys --with-colons "$tmp_key" | awk -F: '/^uid:/{print $10; exit}')"
  [[ -n "$got_fpr" ]] || die "could not read a fingerprint from the downloaded key"

  echo "    Key owner  : $got_uid"
  echo "    Fingerprint: $got_fpr"

  if [[ -n "$MSF_KEY_FPR" ]]; then
    want="$(tr -d ' ' <<<"$MSF_KEY_FPR" | tr '[:lower:]' '[:upper:]')"
    [[ "$want" == "$got_fpr" ]] || die "fingerprint mismatch! expected $want, got $got_fpr"
    echo "    Fingerprint matches MSF_KEY_FPR."
  else
    [[ -t 0 ]] || die "no MSF_KEY_FPR pinned and no TTY to confirm on"
    echo "    Compare this with the fingerprint published by Rapid7 through a"
    echo "    separate channel before continuing."
    read -r -p "    Trust this key for the ISO build? [y/N] " ans
    [[ "$ans" =~ ^[Yy]$ ]] || die "aborted by user (re-run with INCLUDE_METASPLOIT=0 to skip)"
  fi

  mkdir -p config/archives
  gpg --dearmor <"$tmp_key" >config/archives/metasploit.key.chroot
  echo "deb [arch=${ARCH}] https://apt.metasploit.com lucid main" \
    >config/archives/metasploit.list.chroot
  MSF_KEY_READY=1
fi

### lb config ################################################################
info "Configuring live-build (${DIST}/${ARCH})"
BOOT_PARAMS="boot=live components quiet"
BOOT_PARAMS+=" console=tty0 console=ttyS0,115200n8"          # VGA + serial console
BOOT_PARAMS+=" live-config.hostname=${LIVE_HOSTNAME}"
BOOT_PARAMS+=" live-config.locales=${LIVE_LOCALE}"
BOOT_PARAMS+=" live-config.keyboard-layouts=${LIVE_KEYBOARD}"
BOOT_PARAMS+=" live-config.timezone=${LIVE_TIMEZONE}"
BOOT_PARAMS+=" live-config.user-default-groups=audio,cdrom,dip,floppy,video,plugdev,netdev,sudo,wireshark"
# FIX: Explicitly set username, password, and autologin
BOOT_PARAMS+=" live-config.username=live live-config.password=live live-config.autologin=yes"

AREAS="main"
[[ "$INCLUDE_FIRMWARE" == "1" ]] && AREAS="main non-free-firmware"

lb config noauto \
  --mode debian \
  --distribution "$DIST" \
  --architectures "$ARCH" \
  --archive-areas "$AREAS" \
  --binary-images iso-hybrid \
  --debian-installer none \
  --debootstrap-options "--include=ca-certificates,gnupg" \
  --apt-recommends false \
  --security true \
  --updates true \
  --memtest none \
  --mirror-bootstrap "$MIRROR" \
  --mirror-chroot "$MIRROR" \
  --mirror-binary "$MIRROR" \
  --mirror-chroot-security "$SECURITY_MIRROR" \
  --mirror-binary-security "$SECURITY_MIRROR" \
  --image-name "$IMAGE_NAME" \
  --iso-application "netlab" \
  --iso-volume "NETLAB" \
  --bootappend-live "$BOOT_PARAMS"

### Package list #############################################################
info "Writing package list"
mkdir -p config/package-lists
{
  cat <<'EOF'
# --- base / headless ---
live-boot
live-config
live-config-systemd
systemd-sysv
systemd-resolved
openssh-server
sudo
ca-certificates
curl
iproute2
iputils-ping
net-tools
iw
wpasupplicant
nano
tmux
less
# --- tools ---
nmap
tshark
bettercap
bettercap-caplets
EOF
  [[ "$MSF_KEY_READY" == "1" ]] && echo "metasploit-framework"
  [[ "$INCLUDE_FIRMWARE" == "1" ]] && printf '%s\n' \
    firmware-linux firmware-iwlwifi firmware-realtek firmware-atheros
} >config/package-lists/netlab.list.chroot

### Files baked into the image ###############################################
info "Writing image overlay files"
inc=config/includes.chroot

# DHCP on all wired NICs via systemd-networkd
mkdir -p "$inc/etc/systemd/network"
cat >"$inc/etc/systemd/network/20-wired.network" <<'EOF'
[Match]
Name=en* eth*

[Network]
DHCP=yes
EOF

# Point /etc/resolv.conf at the resolved stub at boot
mkdir -p "$inc/etc/tmpfiles.d"
echo 'L+ /etc/resolv.conf - - - - /run/systemd/resolve/stub-resolv.conf' \
  >"$inc/etc/tmpfiles.d/resolv-stub.conf"

# SSH: key-only, no root login
mkdir -p "$inc/etc/ssh/sshd_config.d"
cat >"$inc/etc/ssh/sshd_config.d/10-netlab.conf" <<'EOF'
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin no
EOF

cat >"$inc/etc/motd" <<'EOF'

  netlab — headless live image (nmap / tshark / bettercap / metasploit)
  Use only on systems and networks you are authorised to test.
  Console login: user "live" (password: "live").
  Tools need root:  sudo nmap ...   sudo bettercap ...   sudo msfconsole

EOF

# Optional: authorised SSH key for the live user (copied via /etc/skel)
if [[ -n "$SSH_PUBKEY_FILE" ]]; then
  mkdir -p "$inc/etc/skel/.ssh"
  install -m 600 "$SSH_PUBKEY_FILE" "$inc/etc/skel/.ssh/authorized_keys"
  chmod 700 "$inc/etc/skel/.ssh"
fi

### Chroot hooks #############################################################
mkdir -p config/hooks/live

cat >config/hooks/live/0100-base.hook.chroot <<'EOF'
#!/bin/sh
set -e
systemctl enable systemd-networkd systemd-resolved

# Allow non-root packet capture for members of the "wireshark" group
echo 'wireshark-common wireshark-common/install-setuid boolean true' | debconf-set-selections
DEBIAN_FRONTEND=noninteractive dpkg-reconfigure wireshark-common

apt-get clean
EOF
chmod +x config/hooks/live/0100-base.hook.chroot

# Only start sshd on boot if a key was baked in
if [[ -n "$SSH_PUBKEY_FILE" ]]; then
  cat >config/hooks/live/0200-ssh.hook.chroot <<'EOF'
#!/bin/sh
set -e
systemctl enable ssh
EOF
  chmod +x config/hooks/live/0200-ssh.hook.chroot
else
  cat >config/hooks/live/0200-ssh.hook.chroot <<'EOF'
#!/bin/sh
set -e
systemctl disable ssh || true
EOF
  chmod +x config/hooks/live/0200-ssh.hook.chroot
fi

# FIX: Bulletproof user creation hook to ensure 'live' user exists with password
cat >config/hooks/live/0300-user.hook.chroot <<'EOF'
#!/bin/sh
set -e
id live >/dev/null 2>&1 || useradd -m -s /bin/bash live
echo 'live:live' | chpasswd
usermod -aG sudo,netdev,wireshark,plugdev live
EOF
chmod +x config/hooks/live/0300-user.hook.chroot

### Build ####################################################################
info "Building ISO (this takes a while and needs several GB of disk)"
lb build 2>&1 | tee build.log

iso="$(ls -1 ./*.iso 2>/dev/null | head -n1 || true)"
[[ -n "$iso" ]] || die "no ISO produced — check $BUILD_DIR/build.log"
sha256sum "$iso" | tee "${iso}.sha256"

info "Done: $BUILD_DIR/${iso#./}"
echo "Write it to USB with:  dd if=${iso#./} of=/dev/sdX bs=4M status=progress conv=fsync"
