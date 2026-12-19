#!/usr/bin/env bash
#
# build-netlab-iso.sh — Cyberdeck Edition
# Features: Hungarian layout, NetworkManager (nmtui), Qwen AI CLI, Persistence support.

set -euo pipefail

### Settings #################################################################
DIST="${DIST:-trixie}"
ARCH="${ARCH:-amd64}"
MIRROR="${MIRROR:-http://deb.debian.org/debian/}"
SECURITY_MIRROR="${SECURITY_MIRROR:-http://deb.debian.org/debian-security/}"
LIVE_HOSTNAME="${LIVE_HOSTNAME:-netlab}"
LIVE_LOCALE="${LIVE_LOCALE:-en_US.UTF-8}"
# FIX: Default keyboard set to Hungarian
LIVE_KEYBOARD="${LIVE_KEYBOARD:-hu}" 
LIVE_TIMEZONE="${LIVE_TIMEZONE:-UTC}"
INCLUDE_METASPLOIT="${INCLUDE_METASPLOIT:-1}"
INCLUDE_FIRMWARE="${INCLUDE_FIRMWARE:-1}"
MSF_KEY_URL="${MSF_KEY_URL:-https://apt.metasploit.com/metasploit-framework.gpg.key}"
MSF_KEY_FPR="${MSF_KEY_FPR:-}"
SSH_PUBKEY_FILE="${SSH_PUBKEY_FILE:-}"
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

### Validate SSH key #########################################################
if [[ -n "$SSH_PUBKEY_FILE" ]]; then
  [[ -f "$SSH_PUBKEY_FILE" ]] || die "SSH_PUBKEY_FILE not found: $SSH_PUBKEY_FILE"
  [[ $(stat -c %s "$SSH_PUBKEY_FILE") -lt 8192 ]] || die "key file suspiciously large"
  grep -q "PRIVATE KEY" "$SSH_PUBKEY_FILE" && die "that is a PRIVATE key — pass the .pub file"
  command -v ssh-keygen >/dev/null || die "ssh-keygen needed to validate the key"
  ssh-keygen -l -f "$SSH_PUBKEY_FILE" >/dev/null || die "not a valid SSH public key"
fi

mkdir -p "$BUILD_DIR"
cd "$BUILD_DIR"

### Fetch Metasploit Key #####################################################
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
BOOT_PARAMS+=" console=tty0 console=ttyS0,115200n8"
BOOT_PARAMS+=" live-config.hostname=${LIVE_HOSTNAME}"
BOOT_PARAMS+=" live-config.locales=${LIVE_LOCALE}"
BOOT_PARAMS+=" live-config.keyboard-layouts=${LIVE_KEYBOARD}"
BOOT_PARAMS+=" live-config.timezone=${LIVE_TIMEZONE}"
BOOT_PARAMS+=" live-config.user-default-groups=audio,cdrom,dip,floppy,video,plugdev,netdev,sudo,wireshark"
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
# --- NEW: Wi-Fi, AI, and Keyboard ---
network-manager
console-setup
keyboard-configuration
python3-pip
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

# DHCP on all wired AND wireless NICs via systemd-networkd (fallback)
mkdir -p "$inc/etc/systemd/network"
cat >"$inc/etc/systemd/network/20-all.network" <<'EOF'
[Match]
Name=en* eth* wlan* wl*

[Network]
DHCP=yes
EOF

mkdir -p "$inc/etc/tmpfiles.d"
echo 'L+ /etc/resolv.conf - - - - /run/systemd/resolve/stub-resolv.conf' \
  >"$inc/etc/tmpfiles.d/resolv-stub.conf"

mkdir -p "$inc/etc/ssh/sshd_config.d"
cat >"$inc/etc/ssh/sshd_config.d/10-netlab.conf" <<'EOF'
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin no
EOF

cat >"$inc/etc/motd" <<'EOF'

  netlab — Cyberdeck Edition (nmap / tshark / bettercap / metasploit)
  Wi-Fi: sudo nmtui
  AI:    qwen-chat
  Split: tmux (Ctrl+b, then %)
  Tools need root:  sudo nmap ...   sudo bettercap ...   sudo msfconsole

EOF

if [[ -n "$SSH_PUBKEY_FILE" ]]; then
  mkdir -p "$inc/etc/skel/.ssh"
  install -m 600 "$SSH_PUBKEY_FILE" "$inc/etc/skel/.ssh/authorized_keys"
  chmod 700 "$inc/etc/skel/.ssh"
fi

### Custom AI Script Drop-in ###############################################
mkdir -p "$inc/usr/local/bin"
cat >"$inc/usr/local/bin/qwen-chat" <<'PYEOF'
#!/usr/bin/env python3
import os, sys, json, urllib.request, urllib.error

API_KEY_FILE = os.path.expanduser("~/.qwen_api_key")
API_URL = "https://dashscope-intl.aliyuncs.com/compatible-mode/v1/chat/completions" # Change if using OpenRouter/etc
MODEL = "qwen-plus" # Or qwen-turbo, qwen-max

def get_key():
    if os.path.exists(API_KEY_FILE):
        with open(API_KEY_FILE, "r") as f: return f.read().strip()
    key = input("Enter your Qwen/DashScope API Key: ").strip()
    with open(API_KEY_FILE, "w") as f: f.write(key)
    os.chmod(API_KEY_FILE, 0o600)
    return key

def chat(history):
    key = get_key()
    data = json.dumps({"model": MODEL, "messages": history}).encode()
    req = urllib.request.Request(API_URL, data=data, headers={"Content-Type": "application/json", "Authorization": f"Bearer {key}"})
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            return json.loads(resp.read())["choices"][0]["message"]["content"]
    except Exception as e:
        return f"Error: {e}"

if __name__ == "__main__":
    print("Qwen CLI (Type 'exit' to quit, 'clear' to reset history)")
    history = [{"role": "system", "content": "You are a helpful cybersecurity assistant."}]
    while True:
        try:
            user_in = input("\nYou: ").strip()
            if user_in.lower() in ["exit", "quit"]: break
            if user_in.lower() == "clear": 
                history = [history[0]]; print("History cleared."); continue
            if not user_in: continue
            history.append({"role": "user", "content": user_in})
            print("Qwen: ", end="", flush=True)
            response = chat(history)
            print(response)
            history.append({"role": "assistant", "content": response})
        except KeyboardInterrupt:
            print("\nBye!"); break
PYEOF
chmod +x "$inc/usr/local/bin/qwen-chat"

### Chroot hooks #############################################################
mkdir -p config/hooks/live

cat >config/hooks/live/0100-base.hook.chroot <<'EOF'
#!/bin/sh
set -e
systemctl enable systemd-networkd systemd-resolved
# Enable NetworkManager for nmtui
systemctl enable NetworkManager

echo 'wireshark-common wireshark-common/install-setuid boolean true' | debconf-set-selections
DEBIAN_FRONTEND=noninteractive dpkg-reconfigure wireshark-common

# Install the openai python package for the AI script
pip3 install --break-system-packages openai

apt-get clean
EOF
chmod +x config/hooks/live/0100-base.hook.chroot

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
