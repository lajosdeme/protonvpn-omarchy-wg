#!/usr/bin/env bash
# One-time system setup for the Proton VPN (WireGuard) Omarchy plugin.
#
#   1. Installs wireguard-tools and libnotify if missing.
#   2. Installs bin/protonvpn-wg-toggle as root into
#      /usr/local/lib/protonvpn-omarchy-wg/ and lets members of `wheel` run
#      that one command without a password. The wrapper only accepts
#      `up|down <name> [omarchy|proton]` for a root-owned config inside
#      /etc/wireguard, so the grant cannot be turned into "run any WireGuard
#      config as root".
#   3. Makes /etc/wireguard readable by `wheel` only (root:wheel, 750/640),
#      so the widget can list configs and read server names while private
#      keys stay hidden from other users.
#
# Trust model: this script elevates with sudo, so run it only from a checkout
# you trust (a clean `omarchy plugin add` of the upstream repo). It reads the
# helper into memory before the first sudo prompt and installs those exact
# bytes from stdin, then verifies the installed hash as root — so nothing on
# disk is re-read after authentication. It cannot defend against code that
# already runs as your user before you start it; no user-run installer can.
#
# Re-run after updating the plugin to pick up wrapper changes. Undo with
# ./uninstall.sh. Pass --yes to replace an existing, different sudoers rule
# without being asked. DESTDIR= relocates the install root (for tests).
set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
DESTDIR=${DESTDIR:-}
CONFIG_DIR=/etc/wireguard
HELPER_DIR=/usr/local/lib/protonvpn-omarchy-wg
HELPER="$HELPER_DIR/protonvpn-wg-toggle"           # path the sudoers rule grants
SUDOERS_FILE=/etc/sudoers.d/protonvpn-omarchy-wg
LEGACY_SUDOERS_FILE=/etc/sudoers.d/wg-quick
ASSUME_YES=0

for arg in "$@"; do
  case $arg in
    --yes | -y) ASSUME_YES=1 ;;
    -h | --help)
      sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *) echo "unknown argument: $arg" >&2; exit 64 ;;
  esac
done

info() { printf '\033[0;34m[INFO]\033[0m %s\n' "$*"; }
ok() { printf '\033[0;32m[OK]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[WARN]\033[0m %s\n' "$*"; }
die() { printf '\033[0;31m[ERROR]\033[0m %s\n' "$*" >&2; exit 1; }

confirm() {
  (( ASSUME_YES )) && return 0
  local reply
  read -r -p "$1 [y/N] " reply
  [[ $reply == [yY]* ]]
}

# Proton download names look like protonvpn_<user>-ES-74. Prefer omarchy-ES,
# then omarchy-ES-74 if that name is already taken and still fits in 15 chars.
suggest_ifname() {
  local base=$1 cc num suggested
  if [[ $base =~ (^|[^A-Za-z])([A-Za-z]{2})-([0-9]+)$ ]]; then
    cc=${BASH_REMATCH[2]^^}
    num=${BASH_REMATCH[3]}
    suggested="omarchy-$cc"
    if [[ -e $DESTDIR$CONFIG_DIR/$suggested.conf ]]; then
      local alt="omarchy-$cc-$num"
      if (( ${#alt} <= 15 )); then
        suggested=$alt
      fi
    fi
    printf '%s\n' "$suggested"
    return
  fi
  printf '%s\n' "omarchy-vpn"
}

[[ $EUID -eq 0 ]] && die "Run as your normal user, not root (sudo is used where needed)."
id -nG "$USER" | tr ' ' '\n' | grep -qx wheel || die "$USER is not in the wheel group. Run: sudo usermod -aG wheel $USER, then log out and back in."
[[ -f $SCRIPT_DIR/bin/protonvpn-wg-toggle ]] || die "bin/protonvpn-wg-toggle not found next to this script."

# Freeze the helper now, before any sudo prompt. Everything privileged below
# installs from this variable, never from the (user-writable) file again.
helper_src=$(<"$SCRIPT_DIR/bin/protonvpn-wg-toggle")
helper_sha=$(printf '%s\n' "$helper_src" | sha256sum | cut -d' ' -f1)
[[ ${helper_src:0:11} == "#!/bin/bash" ]] || die "bin/protonvpn-wg-toggle does not look like the helper script."

info "Checking packages..."
missing=()
for pkg in wireguard-tools libnotify; do
  pacman -Qi "$pkg" &>/dev/null || missing+=("$pkg")
done
if (( ${#missing[@]} )); then
  sudo pacman -S --needed --noconfirm "${missing[@]}"
fi
ok "wireguard-tools and libnotify present"

info "Installing the privileged helper to $HELPER..."
sudo install -d -o root -g root -m 755 "$DESTDIR$HELPER_DIR"
printf '%s\n' "$helper_src" | sudo install -o root -g root -m 755 /dev/stdin "$DESTDIR$HELPER"
installed_sha=$(sudo sha256sum "$DESTDIR$HELPER" | cut -d' ' -f1)
if [[ $installed_sha != "$helper_sha" ]]; then
  sudo rm -f "$DESTDIR$HELPER" "$DESTDIR$SUDOERS_FILE"
  die "installed helper hash $installed_sha does not match the bytes read before authentication ($helper_sha); removed it"
fi
ok "helper installed (root:root 755), sha256 $helper_sha"

info "Configuring passwordless access to the helper for wheel..."
sudoers_rule="# Installed by protonvpn-omarchy-wg. Grants only the validating wrapper, never wg-quick itself.
%wheel ALL=(root) NOPASSWD: $HELPER
"
if [[ -f $DESTDIR$SUDOERS_FILE ]] && [[ $(sudo cat "$DESTDIR$SUDOERS_FILE") != "$sudoers_rule" ]]; then
  warn "$SUDOERS_FILE exists with different content:"
  sudo cat "$DESTDIR$SUDOERS_FILE" | sed 's/^/    /'
  confirm "Replace it?" || die "Left $SUDOERS_FILE untouched."
fi
sudo install -d -m 755 "$DESTDIR/etc/sudoers.d"
printf '%s' "$sudoers_rule" | sudo install -m 0440 -o root -g root /dev/stdin "$DESTDIR$SUDOERS_FILE"
sudo visudo -cf "$DESTDIR$SUDOERS_FILE" >/dev/null || { sudo rm -f "$DESTDIR$SUDOERS_FILE"; die "sudoers syntax check failed"; }
ok "$SUDOERS_FILE installed"

# Earlier versions of this plugin (and the proton-vpn-arch waybar script it
# replaced) granted /usr/bin/wg-quick with unrestricted arguments, which lets
# any wheel process run an arbitrary config's hooks as root. Retire it.
if [[ -f $DESTDIR$LEGACY_SUDOERS_FILE ]] && sudo grep -q 'wg-quick' "$DESTDIR$LEGACY_SUDOERS_FILE"; then
  warn "$LEGACY_SUDOERS_FILE grants wg-quick directly, which is a passwordless root primitive:"
  sudo cat "$DESTDIR$LEGACY_SUDOERS_FILE" | sed 's/^/    /'
  if confirm "Remove it? (the plugin no longer needs it)"; then
    sudo rm -f "$DESTDIR$LEGACY_SUDOERS_FILE"
    ok "removed $LEGACY_SUDOERS_FILE"
  else
    warn "kept $LEGACY_SUDOERS_FILE — consider removing it by hand"
  fi
fi

info "Setting permissions on $CONFIG_DIR..."
sudo mkdir -p "$DESTDIR$CONFIG_DIR"
sudo chown root:wheel "$DESTDIR$CONFIG_DIR"
sudo chmod 750 "$DESTDIR$CONFIG_DIR"
shopt -s nullglob
confs=("$DESTDIR$CONFIG_DIR"/*.conf)
if (( ${#confs[@]} )); then
  sudo chown root:wheel "${confs[@]}"
  sudo chmod 640 "${confs[@]}"
  ok "${#confs[@]} config(s) set to root:wheel 640"
  # Proton's download page names files protonvpn_<user>-<CC>-<N>.conf,
  # which is longer than IFNAMSIZ-1 (15). The wrapper refuses those names.
  for conf in "${confs[@]}"; do
    base=$(basename -- "$conf" .conf)
    if (( ${#base} > 15 )); then
      suggested=$(suggest_ifname "$base")
      warn "$base.conf is ${#base} characters; kernel interface names are at most 15."
      echo "  The widget will not be able to use this file until you rename it, e.g.:"
      echo "    sudo mv $CONFIG_DIR/$base.conf $CONFIG_DIR/$suggested.conf"
    fi
  done
else
  warn "No .conf files in $CONFIG_DIR yet."
  echo "  Download WireGuard configs at https://account.protonvpn.com/downloads (platform: GNU/Linux),"
  echo "  rename them to ≤15 characters (Proton's default names are longer), then:"
  echo "    sudo install -o root -g wheel -m 640 ~/Downloads/omarchy-XX.conf $CONFIG_DIR/"
fi

if [[ -n $DESTDIR ]]; then
  ok "DESTDIR=$DESTDIR: skipping the live sudo verification"
  exit 0
fi

info "Verifying..."
if sudo -n "$HELPER" up /tmp/not-a-name 2>/dev/null; then
  die "the helper accepted a path argument — refusing to continue"
fi
rc=0
sudo -n "$HELPER" up no-such-cfg &>/dev/null || rc=$?
if (( rc == 66 )); then
  ok "sudo -n runs the helper without a password and the helper validates its input"
else
  warn "sudo -n $HELPER did not run cleanly (rc=$rc). Log out and back in, then re-run this script."
fi
if sudo -n /usr/bin/wg-quick --help &>/dev/null; then
  warn "wg-quick itself is still passwordless via some other sudoers rule — check /etc/sudoers.d/"
fi
ls "$CONFIG_DIR" >/dev/null && ok "$CONFIG_DIR is readable by $USER"

echo
ok "System setup done. If the widget is already enabled it works immediately; otherwise:"
echo "  omarchy plugin add https://github.com/lajosdeme/protonvpn-omarchy-wg.git --enable"
