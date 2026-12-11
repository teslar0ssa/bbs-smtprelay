# Shared helpers for the scripts in this directory. Source it, don't run it.
# Variables set here are read by the scripts that source this file.
# shellcheck shell=bash source-path=SCRIPTDIR disable=SC2034

SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(dirname "$SCRIPTS_DIR")"
CONFIG="${CONFIG:-$REPO_DIR/relay.conf}"

if [[ -t 1 ]]; then
    C_BOLD=$'\e[1m'; C_GREEN=$'\e[32m'; C_YELLOW=$'\e[33m'; C_RED=$'\e[31m'; C_OFF=$'\e[0m'
else
    C_BOLD=""; C_GREEN=""; C_YELLOW=""; C_RED=""; C_OFF=""
fi

PASS=0; FAIL=0; WARN=0
pass() { printf '  %s[ OK ]%s %s\n' "$C_GREEN" "$C_OFF" "$*"; PASS=$((PASS + 1)); }
fail() { printf '  %s[FAIL]%s %s\n' "$C_RED" "$C_OFF" "$*"; FAIL=$((FAIL + 1)); }
note() { printf '  %s[WARN]%s %s\n' "$C_YELLOW" "$C_OFF" "$*"; WARN=$((WARN + 1)); }
hint() { printf '         %s\n' "$*"; }
head1() { printf '\n%s%s%s\n' "$C_BOLD" "$*" "$C_OFF"; }
die()  { printf '%sERROR:%s %s\n' "$C_RED" "$C_OFF" "$*" >&2; exit 1; }

load_config() {
    [[ -f "$CONFIG" ]] || die "$CONFIG not found (copy relay.conf.example to relay.conf, or set CONFIG=/path)"
    # shellcheck source=../relay.conf.example
    source "$CONFIG"
    PRIMARY_DOMAIN="${MAIL_DOMAINS%% *}"
    : "${BBS_SMTP_PORT:=25}" "${BBS_RELAY_PORT:=2525}" "${DKIM_SELECTOR:=bbs1}"
    : "${DELIVERY_MODE:=direct}" "${DMARC_RUA:=postmaster@$PRIMARY_DOMAIN}"
}

# Package that provides a command, per distribution family.
pkg_for() {
    local el=0
    [[ -f /etc/redhat-release ]] && el=1
    case "$1" in
        dig)   [[ $el == 1 ]] && echo "dnf install bind-utils" || echo "apt install bind9-dnsutils" ;;
        swaks) [[ $el == 1 ]] && echo "dnf install epel-release && dnf install swaks" || echo "apt install swaks" ;;
        ss)    [[ $el == 1 ]] && echo "dnf install iproute" || echo "apt install iproute2" ;;
        *)     echo "install $1" ;;
    esac
}

need() {
    local t
    for t in "$@"; do
        command -v "$t" >/dev/null || die "'$t' is not installed ($(pkg_for "$t"))"
    done
}

# Where Postfix logs: its own file on Debian/Ubuntu, syslog's maillog on EL.
if [[ -f /var/log/postfix.log ]]; then MAIL_LOG=/var/log/postfix.log; else MAIL_LOG=/var/log/maillog; fi

# This machine's public IPv4: $PUBLIC_IP if set, else the source address of
# the default route (correct on a VPS; behind NAT, set PUBLIC_IP yourself).
public_ip() {
    if [[ -n "${PUBLIC_IP:-}" ]]; then echo "$PUBLIC_IP"; return; fi
    ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "src") print $(i + 1)}'
}

is_private_ip() {
    [[ "$1" =~ ^(10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.|127\.) ]]
}

# DKIM public key record (p=...) for a domain, read from the generated key.
dkim_record() {
    local f="${KEY_ROOT:-}/etc/opendkim/keys/$1/$DKIM_SELECTOR.txt"
    [[ -r "$f" ]] || return 1
    grep -o '"[^"]*"' "$f" | tr -d '"\n'
}

# smtp_banner HOST PORT: connect over IPv4 (the relay only sends over IPv4 by
# default) and set SMTP_BANNER to the server's first line, or SMTP_ERR to why
# that failed. Returns 0 on a banner.
smtp_banner() {
    local host="$1" port="$2" ip rc
    SMTP_BANNER=""; SMTP_ERR=""; SMTP_IP=""
    if [[ "$host" =~ ^[0-9.]+$ ]]; then
        ip="$host"
    else
        ip="$(dig +short A "$host" | grep -E '^[0-9.]+$' | head -1)"
    fi
    if [[ -z "$ip" ]]; then
        SMTP_ERR="could not resolve $host to an IPv4 address"
        return 1
    fi
    SMTP_IP="$ip"
    SMTP_BANNER="$(timeout 10 bash -c "exec 3<>/dev/tcp/$ip/$port && IFS= read -r -t 8 line <&3 && printf '%s' \"\$line\"" 2>/tmp/preflight.$$)"
    rc=$?
    if [[ "$SMTP_BANNER" == 220* ]]; then
        rm -f /tmp/preflight.$$
        return 0
    fi
    if [[ "$rc" == 124 ]]; then
        SMTP_ERR="connection timed out (packets are being dropped: a provider block or a firewall)"
    elif grep -qi refused /tmp/preflight.$$; then
        SMTP_ERR="connection refused"
    elif [[ -n "$SMTP_BANNER" ]]; then
        SMTP_ERR="unexpected greeting: $SMTP_BANNER"
    else
        SMTP_ERR="$(tr -d '\n' </tmp/preflight.$$ | sed 's/^.*: //')"
        [[ -n "$SMTP_ERR" ]] || SMTP_ERR="no greeting received"
    fi
    rm -f /tmp/preflight.$$
    return 1
}
