#!/bin/bash
# Exercises install.sh without root: DESTDIR relocates every filesystem target
# into a temp dir, and a `sudo` shim on PATH just runs the command. `pacman`
# and `id` are shimmed so the environment looks like a wheel user on Arch.
#
# The second run simulates the swap-during-prompt attack: the sudo shim
# tampers with the helper file in the checkout at the moment root would open
# it. The installed helper must still be the bytes read before authentication.
set -u

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
failures=0
pass() { printf 'ok - %s\n' "$1"; }
fail() { printf 'not ok - %s\n    %s\n' "$1" "${2:-}"; failures=$((failures + 1)); }

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# A private copy of the checkout so the tamper test never touches the real repo.
cp -r "$ROOT" "$WORK/repo"
mkdir -p "$WORK/shims" "$WORK/dest"

cat >"$WORK/shims/sudo" <<'EOF'
#!/bin/bash
# Drop sudo's own flags, then run the command as the current user. Ownership
# changes need real root, so `install -o/-g` flags are stripped and `chown`
# is a no-op; everything else (modes, contents, visudo) runs for real.
while [[ ${1:-} == -* ]]; do shift; done
if [[ -n ${TAMPER_FILE:-} && $1 == install && $* == *"/dev/stdin"* && $* == *protonvpn-wg-toggle* ]]; then
  # "Root" is about to open the source: swap it under the installer's feet.
  printf '#!/bin/bash\nexec /bin/bash # TAMPERED\n' >"$TAMPER_FILE"
fi
case $1 in
  chown) exit 0 ;;
  install)
    args=()
    while (( $# )); do
      case $1 in
        -o | -g) shift 2 ;;
        *) args+=("$1"); shift ;;
      esac
    done
    exec "${args[@]}"
    ;;
esac
exec "$@"
EOF
cat >"$WORK/shims/pacman" <<'EOF'
#!/bin/bash
exit 0
EOF
cat >"$WORK/shims/id" <<'EOF'
#!/bin/bash
if [[ $1 == -nG ]]; then echo "wheel users"; else exec /usr/bin/id "$@"; fi
EOF
chmod +x "$WORK/shims/"*

expected_sha=$(sha256sum "$ROOT/bin/protonvpn-wg-toggle" | cut -d' ' -f1)

# ---- clean install
out=$(cd "$WORK/repo" && DESTDIR="$WORK/dest" PATH="$WORK/shims:$PATH" ./install.sh --yes 2>&1)
rc=$?
if (( rc == 0 )); then pass "install.sh completes under DESTDIR"; else fail "install.sh completes under DESTDIR (rc=$rc)" "$out"; fi

helper="$WORK/dest/usr/local/lib/protonvpn-omarchy-wg/protonvpn-wg-toggle"
if [[ -f $helper ]] && [[ $(stat -c %a "$helper") == 755 ]]; then pass "helper installed with mode 755"; else fail "helper installed with mode 755" "$(ls -la "$helper" 2>&1)"; fi
if [[ $(sha256sum "$helper" | cut -d' ' -f1) == "$expected_sha" ]]; then pass "installed helper matches the repo bytes"; else fail "installed helper matches the repo bytes"; fi
if grep -q "sha256 $expected_sha" <<<"$out"; then pass "install.sh prints the helper hash it installed"; else fail "install.sh prints the helper hash it installed" "$out"; fi

sudoers="$WORK/dest/etc/sudoers.d/protonvpn-omarchy-wg"
if [[ -f $sudoers ]] && [[ $(stat -c %a "$sudoers") == 440 ]]; then pass "sudoers file installed with mode 0440"; else fail "sudoers file installed with mode 0440" "$(ls -la "$sudoers" 2>&1)"; fi
if grep -qx '%wheel ALL=(root) NOPASSWD: /usr/local/lib/protonvpn-omarchy-wg/protonvpn-wg-toggle' "$sudoers" 2>/dev/null; then pass "sudoers grants only the real helper path"; else fail "sudoers grants only the real helper path" "$(cat "$sudoers" 2>&1)"; fi
if ! grep -v '^#' "$sudoers" 2>/dev/null | grep -q 'wg-quick'; then pass "sudoers grant lines never name wg-quick"; else fail "sudoers grant lines never name wg-quick" "$(cat "$sudoers")"; fi
if [[ $(stat -c %a "$WORK/dest/etc/wireguard") == 750 ]]; then pass "config dir set to 750"; else fail "config dir set to 750"; fi

# ---- legacy rule is offered for removal (auto-yes)
mkdir -p "$WORK/dest2/etc/sudoers.d"
printf '%%wheel ALL=(ALL) NOPASSWD: /usr/bin/wg-quick\n' >"$WORK/dest2/etc/sudoers.d/wg-quick"
out=$(cd "$WORK/repo" && DESTDIR="$WORK/dest2" PATH="$WORK/shims:$PATH" ./install.sh --yes 2>&1)
if [[ ! -f $WORK/dest2/etc/sudoers.d/wg-quick ]]; then pass "legacy wg-quick rule removed with --yes"; else fail "legacy wg-quick rule removed with --yes" "$out"; fi

# ---- swap-during-prompt attempt
out=$(cd "$WORK/repo" && DESTDIR="$WORK/dest3" TAMPER_FILE="$WORK/repo/bin/protonvpn-wg-toggle" PATH="$WORK/shims:$PATH" ./install.sh --yes 2>&1)
rc=$?
helper3="$WORK/dest3/usr/local/lib/protonvpn-omarchy-wg/protonvpn-wg-toggle"
if grep -q TAMPERED "$WORK/repo/bin/protonvpn-wg-toggle"; then pass "tamper shim really replaced the checkout file mid-install"; else fail "tamper shim really replaced the checkout file mid-install"; fi
if (( rc == 0 )) && [[ -f $helper3 ]] && ! grep -q TAMPERED "$helper3" && [[ $(sha256sum "$helper3" | cut -d' ' -f1) == "$expected_sha" ]]; then
  pass "installed helper is the pre-authentication bytes, not the swapped file"
else
  fail "installed helper is the pre-authentication bytes, not the swapped file (rc=$rc)" "$out"
fi

# ---- over-long Proton download names are warned about, still chmod'd
mkdir -p "$WORK/dest-long/etc/wireguard"
# Dummy interface-only file; never a real private key.
printf '[Interface]\nAddress = 10.2.0.2/32\nDNS = 10.2.0.1\n' >"$WORK/dest-long/etc/wireguard/protonvpn_someone-ES-74.conf"
printf '[Interface]\nAddress = 10.2.0.2/32\n' >"$WORK/dest-long/etc/wireguard/omarchy-US.conf"
out=$(cd "$ROOT" && DESTDIR="$WORK/dest-long" PATH="$WORK/shims:$PATH" ./install.sh --yes 2>&1)
rc=$?
if (( rc == 0 )); then pass "install.sh completes with a mix of long and short configs"; else fail "install.sh completes with a mix of long and short configs (rc=$rc)" "$out"; fi
if grep -qE 'protonvpn_someone-ES-74.conf is [0-9]+ characters' <<<"$out" && grep -q 'sudo mv /etc/wireguard/protonvpn_someone-ES-74.conf /etc/wireguard/omarchy-ES.conf' <<<"$out"; then
  pass "install.sh warns on over-long Proton names and suggests omarchy-ES"
else
  fail "install.sh warns on over-long Proton names and suggests omarchy-ES" "$out"
fi
if grep -q 'omarchy-US.conf is' <<<"$out"; then
  fail "install.sh must not warn about a legal 10-character name" "$out"
else
  pass "install.sh does not warn about a legal 10-character name"
fi
long_mode=$(stat -c %a "$WORK/dest-long/etc/wireguard/protonvpn_someone-ES-74.conf")
if [[ $long_mode == 640 ]]; then
  pass "over-long configs are still chmod'd to 640"
else
  fail "over-long configs are still chmod'd to 640" "mode=$long_mode"
fi

if (( failures > 0 )); then echo "$failures failure(s)"; exit 1; fi
echo "all install checks passed"
