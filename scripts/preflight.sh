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
smtp_banner() {
    # Print the first line a server sends, or nothing on failure.
    timeout 10 bash -c "exec 3<>/dev/tcp/$1/$2 && IFS= read -r -t 8 line <&3 && printf '%s' \"\$line\"" 2>/dev/null
}

B="$(smtp_banner gmail-smtp-in.l.google.com 25)"
if [[ "$B" == 220* ]]; then
    pass "outbound port 25 is open (Gmail answered)"
    DIRECT_OK=1
else
    fail "cannot reach Gmail on port 25: your provider is blocking outbound SMTP"
    hint "Linode: open a support ticket asking for SMTP restrictions to be lifted"
    hint "(set the reverse DNS first), or use DELIVERY_MODE=\"smarthost\"."
    DIRECT_OK=0
fi

if [[ "$DELIVERY_MODE" == smarthost && -n "${SMARTHOST_HOST:-}" ]]; then
    B="$(smtp_banner "$SMARTHOST_HOST" "${SMARTHOST_PORT:-2525}")"
    if [[ "$B" == 220* ]]; then
        pass "smarthost $SMARTHOST_HOST:${SMARTHOST_PORT:-2525} answers"
    else
        fail "cannot reach smarthost $SMARTHOST_HOST:${SMARTHOST_PORT:-2525}"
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
