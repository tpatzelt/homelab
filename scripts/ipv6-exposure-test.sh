#!/usr/bin/env bash
#
# Architecture review 3.6: are the host's IPv6-published ports reachable from
# the internet? Docker publishes 53, 80 and 443 on [::], and Docker-published
# ports bypass ufw, so only the router's IPv6 firewall stands between them and
# the internet. If anything answers, Pi-hole is an open resolver and Caddy is
# reachable without the tunnel (and without CrowdSec's Cloudflare-only view).
#
# Two steps:
#
#   1. On the homelab host, print the public IPv6 address:
#        scripts/ipv6-exposure-test.sh --print
#
#   2. On a machine OUTSIDE the home network that has IPv6 (a laptop on a
#      phone hotspot works; most mobile networks give IPv6), run:
#        ./ipv6-exposure-test.sh <address>
#      or, without a checkout:
#        curl -fsSL https://raw.githubusercontent.com/tpatzelt/homelab/main/scripts/ipv6-exposure-test.sh | bash -s -- <address>
#
# Works with bash on Linux and macOS. Needs curl; nc is used if present, and
# dig (or nslookup) for the UDP test.
# Exit code 0: nothing reachable. 1: something answered. 2: could not test.

set -uo pipefail

if [[ "${1:-}" == "--print" ]]; then
  # Global unicast only: skip ULA (fc00::/7), link-local and temporary
  # (privacy) addresses; the stable one is what a firewall rule would target.
  ip -6 -o addr show scope global 2>/dev/null |
    awk '!/temporary/ {split($4,a,"/"); print a[1]}' |
    grep -viE '^f[cd]' || { echo "no global IPv6 address on this host" >&2; exit 2; }
  exit 0
fi

ADDR="${1:-}"
if [[ -z "$ADDR" || "$ADDR" == -h || "$ADDR" == --help ]]; then
  sed -n '2,22p' "$0" 2>/dev/null || echo "usage: $0 <ipv6-address> | --print"
  exit 2
fi

command -v curl >/dev/null || { echo "needs curl" >&2; exit 2; }

# TCP connect test: nc if there is one, else curl's telnet:// scheme, whose
# time_connect is non-zero only when the connection was established.
tcp_open() {
  if command -v nc >/dev/null; then
    nc -6 -z -w 5 "$ADDR" "$1" >/dev/null 2>&1
    return
  fi
  local t
  t="$(curl -s -o /dev/null -w '%{time_connect}' --connect-timeout 5 -m 3 \
        "telnet://[$ADDR]:$1" </dev/null 2>/dev/null || true)"
  [[ -n "$t" && "$t" != 0 && "$t" != 0.000000 ]]
}

echo "== this machine's own IPv6 connectivity"
mine="$(curl -6 -s --max-time 8 https://api64.ipify.org || true)"
if [[ "$mine" != *:* ]]; then
  echo "   no IPv6 internet here, so the test would prove nothing. Use another network." >&2
  exit 2
fi
echo "   outgoing IPv6 address: $mine"
case "$mine" in
  "${ADDR%:*:*:*:*}"*) echo "   WARNING: that looks like the home prefix; you are probably still inside the LAN." >&2 ;;
esac

open=0
check_tcp() {
  local port="$1" what="$2"
  if tcp_open "$port"; then
    echo "   OPEN    tcp/$port  $what"
    open=1
  else
    echo "   closed  tcp/$port  $what"
  fi
}

echo
echo "== TCP from outside to [$ADDR]"
check_tcp 53    "Pi-hole DNS"
check_tcp 80    "Caddy HTTP"
check_tcp 443   "Caddy HTTPS"
check_tcp 42222 "SSH (host service, ufw applies)"

echo
echo "== UDP 53 (open resolver?)"
answer=""
if command -v dig >/dev/null; then
  answer="$(dig -6 @"$ADDR" +short +time=3 +tries=1 example.com 2>/dev/null | grep -E '^[0-9]' || true)"
elif command -v nslookup >/dev/null; then
  answer="$(nslookup -timeout=3 -retry=1 example.com "$ADDR" 2>/dev/null | awk '/^Address/ && NR>2' || true)"
else
  echo "   skipped: neither dig nor nslookup here"
fi
if [[ -n "$answer" ]]; then
  echo "   OPEN    udp/53  Pi-hole answers DNS queries from the internet"
  open=1
elif command -v dig >/dev/null || command -v nslookup >/dev/null; then
  echo "   closed  udp/53  (no answer)"
fi

echo
echo "== HTTPS answer (only meaningful if 443 is open)"
code="$(curl -6 -sk -o /dev/null -w '%{http_code}' --max-time 8 "https://[$ADDR]/" 2>/dev/null || true)"
echo "   https://[$ADDR]/ -> ${code:-no answer}"

echo
if [[ "$open" -eq 0 ]]; then
  echo "RESULT: nothing reachable. The router blocks inbound IPv6; record that in 3.6."
  exit 0
fi
cat <<'EOF'
RESULT: reachable from the internet. Fix, then run this again:
  - 53/80/443: publish them on IPv4 only, e.g. "0.0.0.0:53:53/udp" and
    "0.0.0.0:443:443" in compose/core and compose/caddy, or block inbound
    IPv6 to the host in the router. Check first whether LAN clients use
    Pi-hole over IPv6 (the router may hand out its IPv6 address as DNS);
    IPv4-only publishing would break that.
  - 42222: ufw should cover it; check 'sudo ufw status verbose' for IPv6 rules.
EOF
exit 1
