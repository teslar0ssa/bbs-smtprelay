#!/usr/bin/env bash
#
# preflight.sh: can this box send mail directly, or should it use a smarthost?
#
# Checks outbound port 25, forward and reverse DNS for MAIL_HOSTNAME, and
# whether this IP is on the Spamhaus blocklist. Safe to run before or after
# install.sh; it changes nothing.
#
# Usage: ./scripts/preflight.sh            (reads relay.conf)
#        PUBLIC_IP=203.0.113.5 ./scripts/preflight.sh   (if behind NAT)

set -uo pipefail
# shellcheck source-path=SCRIPTDIR source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
load_config
need dig

IP="$(public_ip)"
[[ -n "$IP" ]] || die "could not work out this machine's public IP; set PUBLIC_IP=..."

head1 "This server"
echo "  Public IPv4 : $IP"
echo "  Hostname    : $MAIL_HOSTNAME"
if is_private_ip "$IP"; then
    note "$IP is a private address, so this box is behind NAT."
    hint "Re-run with PUBLIC_IP=<the address the internet sees> for accurate DNS checks."
fi

head1 "Forward and reverse DNS"
A="$(dig +short A "$MAIL_HOSTNAME" | tail -1)"
if [[ "$A" == "$IP" ]]; then
    pass "$MAIL_HOSTNAME resolves to $IP"
elif [[ -z "$A" ]]; then
    fail "$MAIL_HOSTNAME has no A record"
    hint "Create: $MAIL_HOSTNAME. A $IP"
else
    fail "$MAIL_HOSTNAME resolves to $A, not $IP"
fi

PTR="$(dig +short -x "$IP" | head -1)"
if [[ "${PTR%.}" == "$MAIL_HOSTNAME" ]]; then
    pass "reverse DNS of $IP is $MAIL_HOSTNAME"
elif [[ -z "$PTR" ]]; then
    fail "$IP has no reverse DNS (PTR) record"
    hint "Linode: Cloud Manager > your Linode > Network > IP address menu > Edit RDNS."
    hint "The A record must exist first. Other hosts: ask your provider to set it."
else
    fail "reverse DNS of $IP is ${PTR%.}, should be $MAIL_HOSTNAME"
    hint "Gmail rejects or spam-folders mail when forward and reverse DNS don't match."
fi

head1 "Outbound SMTP"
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

if smtp_banner gmail-smtp-in.l.google.com 25; then
    pass "outbound port 25 is open (Gmail at $SMTP_IP answered over IPv4)"
    DIRECT_OK=1
else
    fail "cannot reach Gmail ${SMTP_IP:+at $SMTP_IP }on port 25 over IPv4: $SMTP_ERR"
    hint "Linode: open a support ticket asking for SMTP restrictions to be lifted"
    hint "(set the reverse DNS first). If they already lifted them, reboot the"
    hint "Linode, and check that your Cloud Firewall's OUTBOUND policy is Accept."
    hint "Or use DELIVERY_MODE=\"smarthost\"."
    DIRECT_OK=0
fi

if [[ "$DELIVERY_MODE" == smarthost && -n "${SMARTHOST_HOST:-}" ]]; then
    if smtp_banner "$SMARTHOST_HOST" "${SMARTHOST_PORT:-2525}"; then
        pass "smarthost $SMARTHOST_HOST:${SMARTHOST_PORT:-2525} answers"
    else
        fail "cannot reach smarthost $SMARTHOST_HOST:${SMARTHOST_PORT:-2525}: $SMTP_ERR"
    fi
fi

head1 "Reputation"
if dig +short +time=3 +tries=1 @127.0.0.1 example.com >/dev/null 2>&1; then
    REV="$(awk -F. '{print $4"."$3"."$2"."$1}' <<<"$IP")"
    Z="$(dig +short @127.0.0.1 "$REV.zen.spamhaus.org" A | head -1)"
    case "$Z" in
        "")            pass "$IP is not on Spamhaus ZEN" ;;
        127.255.255.*) note "Spamhaus refused the query ($Z); the resolver may be forwarding to a public DNS service" ;;
        *)             fail "$IP is listed on Spamhaus ZEN ($Z)"
                       hint "Look it up at https://check.spamhaus.org/ ; a listed IP will struggle to deliver directly." ;;
    esac
else
    note "no local resolver on 127.0.0.1 yet (install.sh sets up unbound); skipping the blocklist check"
fi

head1 "Verdict"
if [[ "$DIRECT_OK" == 1 && "$FAIL" == 0 ]]; then
    echo "  ${C_GREEN}Direct delivery should work.${C_OFF} DELIVERY_MODE=\"direct\" is fine."
elif [[ "$DIRECT_OK" == 1 ]]; then
    echo "  Port 25 is open, but fix the failures above before sending directly,"
    echo "  or use DELIVERY_MODE=\"smarthost\" in the meantime."
else
    echo "  Use DELIVERY_MODE=\"smarthost\" (or get port 25 unblocked, then re-run this)."
fi
echo "  $PASS ok, $WARN warnings, $FAIL failures"
[[ "$FAIL" == 0 ]]
