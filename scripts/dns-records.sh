#!/usr/bin/env bash
#
# dns-records.sh: the DNS records your domain needs, and a checker for them.
#
# Usage: ./scripts/dns-records.sh           print the records to create
#        ./scripts/dns-records.sh --check   look them up and compare
#
# Run it on the relay after install.sh (it reads the generated DKIM key).
# Set PUBLIC_IP=... if the relay sits behind NAT.

set -uo pipefail
# shellcheck source-path=SCRIPTDIR source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
load_config

MODE="print"
[[ "${1:-}" == "--check" ]] && MODE="check"
[[ "${1:-}" == "-h" || "${1:-}" == "--help" ]] && { sed -n '3,9p' "$0" | sed 's/^# \{0,1\}//'; exit 0; }

IP="$(public_ip)"
[[ -n "$IP" ]] || die "could not work out the public IP; set PUBLIC_IP=..."

spf_value() {
    if [[ "$DELIVERY_MODE" == smarthost ]]; then
        echo "v=spf1 ip4:$IP include:<your smarthost's SPF include> ~all"
    else
        echo "v=spf1 ip4:$IP ~all"
    fi
}
dmarc_value() { echo "v=DMARC1; p=none; rua=mailto:$DMARC_RUA; adkim=r; aspf=r"; }

# ---------------------------------------------------------------------------
if [[ "$MODE" == print ]]; then
    head1 "Records for the relay itself"
    printf '  %-40s %-5s %s\n' "$MAIL_HOSTNAME." A "$IP"
    printf '  %-40s %-5s %s\n' "(reverse DNS of $IP)" PTR "$MAIL_HOSTNAME."
    printf '  %-40s %-5s "%s"\n' "$MAIL_HOSTNAME." TXT "v=spf1 a -all"
    echo "  The PTR record is set at your VPS provider, not at your DNS host."
    echo "  The TXT record is SPF for the relay's own name, which some receivers"
    echo "  check against the name it announces itself with (HELO)."

    for d in $MAIL_DOMAINS; do
        head1 "Records for $d"
        printf '  %-40s %-5s %s\n' "$d." MX "10 $MAIL_HOSTNAME."
        printf '  %-40s %-5s "%s"\n' "$d." TXT "$(spf_value)"
        printf '  %-40s %-5s "%s"\n' "_dmarc.$d." TXT "$(dmarc_value)"
        if K="$(dkim_record "$d")"; then
            printf '  %-40s %-5s "%s"\n' "$DKIM_SELECTOR._domainkey.$d." TXT "$K"
            echo "  (Most DNS providers accept the long DKIM value as one string. If yours"
            echo "  caps TXT strings at 255 characters, split it into quoted chunks.)"
        else
            echo "  DKIM: key not found; run install.sh first."
        fi
    done

    cat <<EOF

Notes
  - Remove other MX records (e.g. in1/in2.ghettosmtp.com) when you cut over;
    docs/dns.md has the order to do it in.
  - If your SPF record already lists other senders (for example an AppRiver
    include), keep them until the BBS no longer uses them.
  - Start DMARC at p=none, read the reports for a couple of weeks, then move
    to p=quarantine.
EOF
    if [[ "$DELIVERY_MODE" == smarthost ]]; then
        echo "  - Smarthost: your provider shows the exact SPF include and any CNAME"
        echo "    records for its own DKIM/return path in its domain-verification page."
    fi
    exit 0
fi

# ---------------------------------------------------------------------------
need dig
head1 "Relay host"
A="$(dig +short A "$MAIL_HOSTNAME" | tail -1)"
if [[ "$A" == "$IP" ]]; then pass "A    $MAIL_HOSTNAME -> $IP"; else fail "A    $MAIL_HOSTNAME -> ${A:-nothing} (want $IP)"; fi
PTR="$(dig +short -x "$IP" | head -1)"
if [[ "${PTR%.}" == "$MAIL_HOSTNAME" ]]; then pass "PTR  $IP -> $MAIL_HOSTNAME"; else fail "PTR  $IP -> ${PTR:-nothing} (want $MAIL_HOSTNAME)"; fi
HSPF="$(dig +short TXT "$MAIL_HOSTNAME" | tr -d '"' | grep -i '^v=spf1' || true)"
if [[ -z "$HSPF" ]]; then
    note "SPF  no SPF record on $MAIL_HOSTNAME (recommended: \"v=spf1 a -all\")"
elif [[ "$HSPF" == *" a "* || "$HSPF" == *" a" || "$HSPF" == *"ip4:$IP"* ]]; then
    pass "SPF  $MAIL_HOSTNAME: $HSPF"
else
    fail "SPF  $MAIL_HOSTNAME does not cover $IP: $HSPF"
fi

for d in $MAIL_DOMAINS; do
    head1 "$d"

    MX="$(dig +short MX "$d" | sort -n)"
    if grep -qi " ${MAIL_HOSTNAME}\.\?$" <<<"$MX"; then
        if [[ "$(wc -l <<<"$MX")" -gt 1 ]]; then
            note "MX   includes $MAIL_HOSTNAME, but other MX records exist too:"
            while read -r line; do hint "$line"; done <<<"$MX"
        else
            pass "MX   $d -> $MAIL_HOSTNAME"
        fi
    else
        fail "MX   $d does not point at $MAIL_HOSTNAME (found: ${MX:-nothing})"
    fi

    SPF="$(dig +short TXT "$d" | tr -d '"' | grep -i '^v=spf1' || true)"
    if [[ -z "$SPF" ]]; then
        fail "SPF  no SPF record on $d"
    elif [[ "$(wc -l <<<"$SPF")" -gt 1 ]]; then
        fail "SPF  more than one SPF record on $d (only one is allowed)"
    elif [[ "$DELIVERY_MODE" == direct && "$SPF" != *"ip4:$IP"* ]]; then
        fail "SPF  record does not include ip4:$IP"
        hint "found: $SPF"
    else
        pass "SPF  $SPF"
    fi

    if WANT="$(dkim_record "$d")"; then
        GOT="$(dig +short TXT "$DKIM_SELECTOR._domainkey.$d" | tr -d '" \n')"
        WANTKEY="$(sed -n 's/.*p=\([A-Za-z0-9+/=]*\).*/\1/p' <<<"$WANT")"
        if [[ -z "$GOT" ]]; then
            fail "DKIM no record at $DKIM_SELECTOR._domainkey.$d"
        elif [[ "$GOT" == *"p=$WANTKEY"* ]]; then
            # The optional h= tag lists allowed hashes; it must include sha256.
            HTAG="$(sed -n 's/^\(.*;\)\{0,1\}h=\([^;]*\).*/\2/p' <<<"$GOT")"
            if [[ -n "$HTAG" && ":$HTAG:" != *":sha256:"* ]]; then
                fail "DKIM $DKIM_SELECTOR._domainkey.$d has h=$HTAG, which does not allow sha256"
                hint "Republish the record exactly as ./scripts/dns-records.sh prints it (h=sha256)."
            else
                pass "DKIM $DKIM_SELECTOR._domainkey.$d matches this relay's key"
            fi
        else
            fail "DKIM $DKIM_SELECTOR._domainkey.$d exists but does not match this relay's key"
        fi
    else
        note "DKIM key for $d not found on this machine; run on the relay after install.sh"
    fi

    DM="$(dig +short TXT "_dmarc.$d" | tr -d '"' | grep -i '^v=DMARC1' || true)"
    if [[ -n "$DM" ]]; then pass "DMARC $DM"; else fail "DMARC no record at _dmarc.$d"; fi
done

head1 "Result"
echo "  $PASS ok, $WARN warnings, $FAIL failures"
echo "  (DNS changes can take a while to show up, depending on TTLs.)"
[[ "$FAIL" == 0 ]]
