#!/bin/bash
# Tests for bin/protonvpn-wg-toggle, the only command the sudoers rule grants.
# Everything here runs unprivileged: the wrapper must refuse bad input before
# it ever reaches wg-quick, so refusals are observable without root. The one
# accepting path is exercised only up to wg-quick's own "must be root" error.
set -u

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
TOGGLE="$ROOT/bin/protonvpn-wg-toggle"
failures=0

check() {
  local desc="$1" expected_rc="$2"
  shift 2
  local output rc
  output=$("$TOGGLE" "$@" 2>&1)
  rc=$?
  if (( rc == expected_rc )); then
    printf 'ok - %s\n' "$desc"
  else
    printf 'not ok - %s (rc=%s, want %s)\n    %s\n' "$desc" "$rc" "$expected_rc" "$output"
    failures=$((failures + 1))
  fi
}

[[ -x $TOGGLE ]] || { echo "not ok - $TOGGLE is missing or not executable"; exit 1; }

# 64 = EX_USAGE: malformed request. 66 = EX_NOINPUT: well-formed name, no such config.
check "refuses no arguments" 64
check "refuses one argument" 64 up
check "refuses four arguments" 64 up omarchy-US omarchy extra
check "refuses unknown dns mode" 64 up omarchy-US cloudflare
check "refuses unknown action" 64 restart omarchy-US
check "refuses an absolute config path" 64 up /tmp/evil.conf
check "refuses a relative path escaping the config dir" 64 up ../../tmp/evil
check "refuses a name with a slash" 64 up "omarchy-../evil"
check "refuses a name with whitespace" 64 up "omarchy-US /tmp/evil.conf"
check "refuses a name starting with a dash (option injection)" 64 up --help
check "refuses a name starting with a dot" 64 up .hidden
check "refuses an over-long interface name" 64 up abcdefghijklmnop
check "refuses an empty name" 64 up ""
check "refuses a well-formed name that has no config file" 66 up no-such-cfg
check "refuses a well-formed name that has no config file with omarchy dns" 66 up no-such-cfg omarchy
check "refuses a well-formed name that has no config file with proton dns" 66 up no-such-cfg proton

# A real config name passes validation and reaches wg-quick, which (unprivileged)
# fails for its own reasons rather than the wrapper's. Skipped when no configs
# are readable, e.g. on CI.
shopt -s nullglob
confs=(/etc/wireguard/*.conf)
if (( ${#confs[@]} > 0 )) && [[ -r ${confs[0]} ]]; then
  name=$(basename "${confs[0]}" .conf)
  output=$("$TOGGLE" down "$name" 2>&1)
  rc=$?
  if (( rc != 64 && rc != 66 )); then
    printf 'ok - accepts the real config "%s" and hands it to wg-quick (rc=%s)\n' "$name" "$rc"
  else
    printf 'not ok - rejected the real config "%s"\n    %s\n' "$name" "$output"
    failures=$((failures + 1))
  fi
else
  echo "ok - skipped real-config check (no readable configs in /etc/wireguard)"
fi

# DNS filter / parser (sourced; does not run main, needs no root).
dns_work=$(mktemp)
trap 'rm -f "$dns_work"' EXIT
cat >"$dns_work" <<'EOF'
[Interface]
PrivateKey = REDACTED
Address = 10.2.0.2/32, 2a07:b944::2:2/128
DNS = 10.2.0.1, 2a07:b944::2:1
# DNS = 1.1.1.1
PreUp = true

[Peer]
# ES#74
Endpoint = 1.2.3.4:51820
EOF

dns_eval=$(bash -c '
  source "$1"
  printf "FILTERED_HAS_DNS=%s\n" "$(strip_dns_lines "$2" | grep -c "^DNS" || true)"
  printf "FILTERED_KEEPS_KEY=%s\n" "$(strip_dns_lines "$2" | grep -c "PrivateKey = REDACTED" || true)"
  printf "FILTERED_KEEPS_COMMENT=%s\n" "$(strip_dns_lines "$2" | grep -c "# DNS = 1.1.1.1" || true)"
  printf "SERVERS=%s\n" "$(dns_servers_from_conf "$2")"
' bash "$TOGGLE" "$dns_work")
eval_line() { grep -E "^$1=" <<<"$dns_eval" | cut -d= -f2-; }

if [[ $(eval_line FILTERED_HAS_DNS) == 0 ]]; then
  printf 'ok - strip_dns_lines drops DNS = assignments\n'
else
  printf 'not ok - strip_dns_lines drops DNS = assignments\n    %s\n' "$dns_eval"
  failures=$((failures + 1))
fi
if [[ $(eval_line FILTERED_KEEPS_KEY) == 1 ]]; then
  printf 'ok - strip_dns_lines keeps the rest of the config\n'
else
  printf 'not ok - strip_dns_lines keeps the rest of the config\n    %s\n' "$dns_eval"
  failures=$((failures + 1))
fi
if [[ $(eval_line FILTERED_KEEPS_COMMENT) == 1 ]]; then
  printf 'ok - strip_dns_lines keeps commented DNS lines\n'
else
  printf 'not ok - strip_dns_lines keeps commented DNS lines\n    %s\n' "$dns_eval"
  failures=$((failures + 1))
fi
servers=$(eval_line SERVERS)
if [[ ${servers% } == "10.2.0.1 2a07:b944::2:1" ]]; then
  printf 'ok - dns_servers_from_conf reads Proton IPv4 and IPv6 DNS\n'
else
  printf 'not ok - dns_servers_from_conf reads Proton IPv4 and IPv6 DNS\n    [%s]\n' "$servers"
  failures=$((failures + 1))
fi

if (( failures > 0 )); then
  echo "$failures failure(s)"
  exit 1
fi
echo "all toggle checks passed"
