#!/usr/bin/env bash
#
# status.sh: inventory and health check of the relay, and where you are in
# the rollout. Read-only: it changes nothing. Run it on the relay as root.
#
# Usage: ./scripts/status.sh
#        OLD_INBOUND_PORT=2525 ./scripts/status.sh
#            also check whether your old inbound path (e.g. the port forward
#            GhettoSMTP used) is still open on WG_PEER_ENDPOINT_IP.

set -uo pipefail
# shellcheck source-path=SCRIPTDIR source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
load_config
: "${WG_INTERFACE:=wg0}" "${WG_PEER_IP:=10.99.0.2}" "${WG_LISTEN_PORT:=51820}"
: "${WG_PEER_ENDPOINT_IP:=}" "${SMARTHOST_HOST:=}" "${SMARTHOST_PORT:=2525}"
: "${OLD_INBOUND_PORT:=}"

[[ "$(id -u)" == 0 ]] || die "run as root (it reads the mail queue, WireGuard state and logs)"
need dig

IP="$(public_ip)"
if [[ -f /etc/redhat-release ]]; then POSTFIX_UNIT=postfix; else POSTFIX_UNIT="postfix@-"; fi
MAP_TYPE="$(postconf -h default_database_type 2>/dev/null || echo hash)"

# Phase facts, filled in as we go and summarised at the end.
F_SERVICES=0; F_DKIM=0; F_TUNNEL=0; F_BBS=0; F_OUT_PATH=0
F_BBS_SWITCHED=0; F_MX="no"; F_OLD_OPEN="unknown"; F_SPF_APPRIVER=0; F_DMARC_POLICY=""

listening() {  # listening PROTO PORT [ADDR]: is something listening there?
    local proto="$1" port="$2" addr="${3:-}" flag="-Hltn"
    [[ "$proto" == udp ]] && flag="-Hlun"
    if [[ -n "$addr" ]]; then
        [[ -n "$(ss "$flag" "src $addr:$port" 2>/dev/null)" ]]
    else
        [[ -n "$(ss "$flag" "sport = :$port" 2>/dev/null)" ]]
    fi
}

# ---------------------------------------------------------------------------
head1 "System"
# shellcheck disable=SC1091
echo "  OS        : $(. /etc/os-release; echo "$PRETTY_NAME")"
echo "  Public IP : $IP"
echo "  Uptime    : $(uptime -p 2>/dev/null || uptime)"
if [[ "$(hostname -f 2>/dev/null)" == "$MAIL_HOSTNAME" ]]; then
    pass "hostname is $MAIL_HOSTNAME"
else
    note "hostname -f is '$(hostname -f 2>/dev/null)', expected $MAIL_HOSTNAME (Postfix uses relay.conf, so this is cosmetic)"
fi
if command -v getenforce >/dev/null; then
    case "$(getenforce)" in
        Enforcing) pass "SELinux is enforcing" ;;
        *)         note "SELinux is $(getenforce); the installer is written for enforcing mode" ;;
    esac
fi
if [[ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" == yes ]]; then
    pass "clock is synchronised"
else
    note "clock is not reported as synchronised (timedatectl); TLS and DKIM like accurate time"
fi

# ---------------------------------------------------------------------------
head1 "Services"
svc_ok=1
for s in unbound opendkim "wg-quick@$WG_INTERFACE" "$POSTFIX_UNIT"; do
    a="$(systemctl is-active "$s" 2>/dev/null)"; e="$(systemctl is-enabled "$s" 2>/dev/null)"
    if [[ "$a" == active && "$e" == enabled ]]; then
        pass "$s is running and enabled at boot"
    else
        fail "$s is ${a:-unknown} / ${e:-unknown}"; svc_ok=0
        hint "systemctl status $s"
    fi
done
if systemctl is-active --quiet firewalld; then
    if firewall-cmd --get-zone-of-interface="$WG_INTERFACE" 2>/dev/null | grep -qx bbs-tunnel; then
        pass "firewalld: $WG_INTERFACE is in the bbs-tunnel zone"
    else
        fail "firewalld is running but $WG_INTERFACE is not in the bbs-tunnel zone (re-run install.sh)"; svc_ok=0
    fi
elif nft list table inet bbs_smtprelay >/dev/null 2>&1; then
    if systemctl is-enabled --quiet nftables; then
        pass "nftables: bbs_smtprelay table loaded, nftables enabled at boot"
    else
        note "nftables rules are loaded but the nftables service is not enabled; they would vanish on reboot"
    fi
else
    note "no bbs-smtprelay firewall rules found (fine if MANAGE_FIREWALL=no and you filter elsewhere)"
fi

head1 "Listening ports"
if ! command -v ss >/dev/null; then
    note "cannot check listening ports: 'ss' is not installed ($(pkg_for ss))"
else
if listening tcp 25; then pass "tcp/25 (inbound SMTP, postscreen)"; else fail "nothing on tcp/25"; svc_ok=0; fi
if listening tcp "$BBS_RELAY_PORT"; then pass "tcp/$BBS_RELAY_PORT (mail from the BBS)"; else fail "nothing on tcp/$BBS_RELAY_PORT"; svc_ok=0; fi
if listening tcp 8891 127.0.0.1; then pass "127.0.0.1:8891 (OpenDKIM)"; else fail "OpenDKIM is not listening on 127.0.0.1:8891"; svc_ok=0; fi
if listening tcp 53 127.0.0.1 || listening udp 53 127.0.0.1; then pass "127.0.0.1:53 (unbound)"; else fail "unbound is not listening on 127.0.0.1:53"; svc_ok=0; fi
if listening udp "$WG_LISTEN_PORT"; then pass "udp/$WG_LISTEN_PORT (WireGuard)"; else fail "nothing on udp/$WG_LISTEN_PORT"; svc_ok=0; fi
fi

# ---------------------------------------------------------------------------
head1 "Postfix"
echo "  Version   : $(postconf -dh mail_version 2>/dev/null) ($MAP_TYPE tables)"
echo "  Delivery  : $DELIVERY_MODE$([[ "$DELIVERY_MODE" == smarthost ]] && echo " via $SMARTHOST_HOST:$SMARTHOST_PORT")"
if [[ "$(postconf -h myhostname)" == "$MAIL_HOSTNAME" ]]; then
    pass "myhostname = $MAIL_HOSTNAME"
else
    fail "myhostname is $(postconf -h myhostname), not $MAIL_HOSTNAME (re-run install.sh)"; svc_ok=0
fi
for d in $MAIL_DOMAINS; do
    t="$(postmap -q "$d" "$MAP_TYPE:/etc/postfix/transport" 2>/dev/null)"
    if [[ "$t" == "tobbs:[$BBS_IP]:$BBS_SMTP_PORT" ]]; then
        pass "mail for $d goes to the BBS ($t)"
    else
        fail "transport for $d is '${t:-missing}' (re-run install.sh)"; svc_ok=0
    fi
done
if postconf -P 2>/dev/null | grep -q "^$BBS_RELAY_PORT/inet/smtpd_milters = inet:127.0.0.1:8891"; then
    pass "mail from the BBS is DKIM-signed"
else
    fail "the BBS listener has no DKIM milter (re-run install.sh)"; svc_ok=0
fi
out="$(postfix check 2>&1)"; rc=$?
out="$(grep -v 'disabling IPv6' <<<"$out" | grep . || true)"
if [[ "$rc" == 0 && -z "$out" ]]; then
    pass "postfix check is clean"
else
    note "postfix check said: $(head -2 <<<"${out:-exit code $rc}" | tr '\n' ' ')"
fi
CERT="$(postconf -h smtpd_tls_cert_file)"
if [[ -r "$CERT" ]]; then
    end="$(openssl x509 -in "$CERT" -noout -enddate 2>/dev/null | cut -d= -f2)"
    days=$(( ( $(date -d "$end" +%s) - $(date +%s) ) / 86400 ))
    if (( days > 30 )); then pass "TLS certificate valid for $days more days"; else note "TLS certificate expires in $days days ($CERT)"; fi
else
    fail "TLS certificate $CERT is missing"
fi
[[ "$svc_ok" == 1 ]] && F_SERVICES=1

# ---------------------------------------------------------------------------
head1 "DKIM"
dkim_ok=1
for d in $MAIL_DOMAINS; do
    if [[ ! -f "/etc/opendkim/keys/$d/$DKIM_SELECTOR.private" ]]; then
        fail "no private key for $d (selector $DKIM_SELECTOR)"; dkim_ok=0; continue
    fi
    r="$(opendkim-testkey -d "$d" -s "$DKIM_SELECTOR" -k "/etc/opendkim/keys/$d/$DKIM_SELECTOR.private" -vvv 2>&1)"
    if grep -q 'key OK' <<<"$r"; then
        pass "$DKIM_SELECTOR._domainkey.$d is published and matches the private key"
    elif grep -qiE 'record not found|no key|NXDOMAIN' <<<"$r"; then
        fail "$DKIM_SELECTOR._domainkey.$d is not in DNS yet (./scripts/dns-records.sh shows the record)"; dkim_ok=0
    elif grep -q "unknown hash" <<<"$r"; then
        fail "$DKIM_SELECTOR._domainkey.$d has an invalid h= tag ($(grep -o "unknown hash '[^']*'" <<<"$r"))"
        hint "git pull && ./install.sh, then republish the record ./scripts/dns-records.sh prints."; dkim_ok=0
    elif grep -q 'unexpected reply class/type' <<<"$r"; then
        fail "could not look up $DKIM_SELECTOR._domainkey.$d (DNS lookup failed, not necessarily missing)"; dkim_ok=0
    else
        fail "DKIM check for $d: $(tail -1 <<<"$r")"; dkim_ok=0
    fi
done
[[ "$dkim_ok" == 1 ]] && F_DKIM=1

# ---------------------------------------------------------------------------
head1 "DNS"
for d in $MAIL_DOMAINS; do
    MX="$(dig +short MX "$d" | sort -n)"
    if grep -qi " ${MAIL_HOSTNAME}\.\?$" <<<"$MX"; then
        if [[ "$(grep -c . <<<"$MX")" -gt 1 ]]; then
            note "MX for $d includes the relay, but other MX hosts remain:"
            while read -r line; do hint "$line"; done <<<"$MX"
            F_MX="partly"
        else
            pass "MX for $d is the relay"; F_MX="yes"
        fi
    else
        note "MX for $d does not point at the relay yet (Phase 7):"
        while read -r line; do hint "${line:-none}"; done <<<"${MX:-}"
    fi
    SPF="$(dig +short TXT "$d" | tr -d '"' | grep -i '^v=spf1' || true)"
    [[ "$SPF" == *appriver* ]] && F_SPF_APPRIVER=1
    DM="$(dig +short TXT "_dmarc.$d" | tr -d '"' | grep -i '^v=DMARC1' || true)"
    F_DMARC_POLICY="$(sed -n 's/.*[; ]p=\([a-z]*\).*/\1/p' <<<"$DM")"
done
echo "  Full record check (./scripts/dns-records.sh --check):"
"$SCRIPTS_DIR/dns-records.sh" --check 2>&1 | grep -E '\[( OK |FAIL|WARN)\]|^ {9}' | sed 's/^/  /'

# ---------------------------------------------------------------------------
head1 "Resolver and reputation"
if grep -q '^nameserver 127.0.0.1' /etc/resolv.conf || [[ -f /etc/systemd/resolved.conf.d/bbs-smtprelay.conf ]]; then
    pass "system resolver points at the local unbound"
else
    fail "/etc/resolv.conf no longer points at 127.0.0.1 (Network Helper or NetworkManager rewrote it?)"
fi
REV="$(awk -F. '{print $4"."$3"."$2"."$1}' <<<"$IP")"
if ! dig +short +time=3 +tries=1 @127.0.0.1 example.com A 2>/dev/null | grep -qE '^[0-9.]+$'; then
    note "could not check Spamhaus: the local resolver did not answer"
else
    Z="$(dig +short @127.0.0.1 "$REV.zen.spamhaus.org" A 2>/dev/null | grep -E '^[0-9.]+$' | head -1)"
    case "$Z" in
        "")            pass "$IP is not on Spamhaus ZEN" ;;
        127.255.255.*) note "Spamhaus refused the query ($Z)" ;;
        *)             fail "$IP is listed on Spamhaus ZEN ($Z): https://check.spamhaus.org/" ;;
    esac
fi

# ---------------------------------------------------------------------------
head1 "Tunnel and BBS"
if [[ -z "$(wg show "$WG_INTERFACE" peers 2>/dev/null)" ]]; then
    fail "no WireGuard peer configured (set WG_PEER_PUBKEY in relay.conf, re-run install.sh)"
else
    hs="$(wg show "$WG_INTERFACE" latest-handshakes 2>/dev/null | awk '{print $2}' | sort -n | tail -1)"
    age=$(( $(date +%s) - ${hs:-0} ))
    if [[ "${hs:-0}" == 0 ]]; then
        fail "the tunnel has never completed a handshake"
    elif (( age < 180 )); then
        pass "tunnel handshake ${age}s ago"; F_TUNNEL=1
    else
        fail "last tunnel handshake was ${age}s ago (should be under 3 minutes)"
    fi
fi
if ping -c2 -W2 -q "$WG_PEER_IP" >/dev/null 2>&1; then
    pass "pfSense answers ping at $WG_PEER_IP"
else
    note "no ping reply from $WG_PEER_IP (fine if you removed the ICMP rule on WG_RELAY)"
fi
if smtp_banner "$BBS_IP" "$BBS_SMTP_PORT"; then
    pass "BBS mail server answers at $BBS_IP:$BBS_SMTP_PORT: ${SMTP_BANNER:0:60}"; F_BBS=1
else
    fail "cannot reach the BBS mail server at $BBS_IP:$BBS_SMTP_PORT: $SMTP_ERR"
fi

# ---------------------------------------------------------------------------
head1 "Outbound delivery"
if [[ "$DELIVERY_MODE" == smarthost ]]; then
    if smtp_banner "$SMARTHOST_HOST" "$SMARTHOST_PORT"; then
        pass "smarthost $SMARTHOST_HOST:$SMARTHOST_PORT answers"; F_OUT_PATH=1
    else
        fail "cannot reach smarthost $SMARTHOST_HOST:$SMARTHOST_PORT: $SMTP_ERR"
    fi
else
    if smtp_banner gmail-smtp-in.l.google.com 25; then
        pass "outbound port 25 is open (Gmail at $SMTP_IP answered)"; F_OUT_PATH=1
    else
        fail "outbound port 25 is blocked: $SMTP_ERR"
        hint "Waiting on your provider, or switch to DELIVERY_MODE=\"smarthost\"."
    fi
fi

# ---------------------------------------------------------------------------
head1 "Mail queue"
Q="$(postqueue -p 2>/dev/null)"
if grep -q 'Mail queue is empty' <<<"$Q"; then
    pass "queue is empty"
else
    domains_re="$(sed 's/ /|/g; s/\./\\./g' <<<"$MAIL_DOMAINS")"
    to_bbs="$(grep -E '^[[:space:]]+[^[:space:]]+@('"$domains_re"')$' <<<"$Q" | grep -c . || true)"
    total="$(grep -cE '^[[:space:]]+[^[:space:]()]+@[^[:space:]]+$' <<<"$Q" || true)"
    note "$total recipient(s) queued, $to_bbs of them waiting for the BBS"
    grep -E '^[[:space:]]*\(' <<<"$Q" | sed 's/^[[:space:]]*//' | cut -c1-110 | sort | uniq -c | sort -rn | head -4 \
        | while read -r line; do hint "$line"; done
    hint "Details: mailq     Retry now: postqueue -f"
fi

# ---------------------------------------------------------------------------
head1 "Mail activity"
if [[ -r "$MAIL_LOG" ]]; then
    first="$(head -1 "$MAIL_LOG" | awk '{print $1, $2, $3}')"
    echo "  From $MAIL_LOG, since ${first:-the start of the log}:"
    cnt() { grep -cE "$1" "$MAIL_LOG" 2>/dev/null || true; }
    # Only count connections from the BBS itself, not test-send.sh on localhost.
    n_bbs_in="$(grep -E 'postfix/bbs/smtpd\[[0-9]+\]: [0-9A-F]+: client=' "$MAIL_LOG" 2>/dev/null \
                | grep -vc 'client=localhost\[' || true)"
    printf '  %-44s %s\n' \
        "Delivered to the BBS (inbound)"            "$(cnt 'postfix/tobbs/smtp\[.*status=sent')" \
        "Deferred to the BBS (will retry)"          "$(cnt 'postfix/tobbs/smtp\[.*status=deferred')" \
        "Received from the BBS (outbound)"          "$n_bbs_in" \
        "Test messages via test-send.sh"            "$(cnt 'postfix/bbs/smtpd\[[0-9]+\]: [0-9A-F]+: client=localhost\[')" \
        "Delivered to the internet"                 "$(cnt 'postfix/smtp\[.*status=sent')" \
        "Deferred to the internet (will retry)"     "$(cnt 'postfix/smtp\[.*status=deferred')" \
        "Bounced"                                   "$(cnt 'status=bounced')" \
        "Refused: blocklisted or bot (postscreen)"  "$(cnt 'postscreen\[[0-9]+\]: (NOQUEUE: reject|PREGREET|DNSBL rank)')" \
        "Refused: unknown BBS user"                 "$(cnt 'No such user on this BBS')" \
        "Refused: relay attempts"                   "$(cnt 'Relay access denied')"
    signed="$(cnt 'DKIM-Signature field added')"
    if [[ "$signed" == 0 ]] && command -v journalctl >/dev/null; then
        signed="$(journalctl -u opendkim --no-pager 2>/dev/null | grep -c 'DKIM-Signature field added' || true)"
    fi
    printf '  %-44s %s\n' "DKIM-signed by OpenDKIM" "$signed"
    (( n_bbs_in > 0 )) && F_BBS_SWITCHED=1
else
    note "cannot read $MAIL_LOG"
fi

# ---------------------------------------------------------------------------
if [[ -n "$OLD_INBOUND_PORT" && -n "$WG_PEER_ENDPOINT_IP" ]]; then
    head1 "Old inbound path"
    if smtp_banner "$WG_PEER_ENDPOINT_IP" "$OLD_INBOUND_PORT"; then
        note "$WG_PEER_ENDPOINT_IP:$OLD_INBOUND_PORT still reaches a mail server (the old port forward is open)"
        F_OLD_OPEN="yes"
    else
        pass "$WG_PEER_ENDPOINT_IP:$OLD_INBOUND_PORT is closed ($SMTP_ERR)"
        F_OLD_OPEN="no"
    fi
fi

# ---------------------------------------------------------------------------
head1 "Where you are"
row() { printf '  %-36s %s\n' "$1" "$2"; }
yn() { [[ "$1" == 1 ]] && echo "${C_GREEN}done${C_OFF}" || echo "${C_YELLOW}${2:-not yet}${C_OFF}"; }
row "Relay installed and healthy"          "$(yn "$F_SERVICES" "problems above")"
row "DKIM record published"                "$(yn "$F_DKIM")"
row "Tunnel up"                            "$(yn "$F_TUNNEL" "down")"
row "Relay can reach the BBS"              "$(yn "$F_BBS" "no")"
row "Outbound path open"                   "$(yn "$F_OUT_PATH" "blocked")"
row "BBS sends through the relay"          "$(yn "$F_BBS_SWITCHED" "not yet (pfSense NAT still points elsewhere)")"
case "$F_MX" in
    yes)    row "Inbound (MX) switched"      "${C_GREEN}done${C_OFF}" ;;
    partly) row "Inbound (MX) switched"      "${C_YELLOW}partly (old MX records remain)${C_OFF}" ;;
    *)      row "Inbound (MX) switched"      "${C_YELLOW}not yet${C_OFF}" ;;
esac
case "$F_OLD_OPEN" in
    yes) row "Old inbound port forward"     "${C_YELLOW}still open${C_OFF}" ;;
    no)  row "Old inbound port forward"     "${C_GREEN}closed${C_OFF}" ;;
    *)   row "Old inbound port forward"     "not checked (OLD_INBOUND_PORT=2525 ./scripts/status.sh)" ;;
esac
row "AppRiver removed from SPF"            "$( [[ "$F_SPF_APPRIVER" == 0 ]] && echo "${C_GREEN}yes${C_OFF}" || echo "${C_YELLOW}not yet${C_OFF}")"
row "DMARC policy"                         "${F_DMARC_POLICY:-none published}"

echo
printf '  %sNext:%s ' "$C_BOLD" "$C_OFF"
if   [[ "$F_SERVICES" != 1 ]]; then echo "fix the failures above, starting with Services."
elif [[ "$F_DKIM" != 1 ]]; then echo "publish the DKIM record (./scripts/dns-records.sh), then re-run this."
elif [[ "$F_TUNNEL" != 1 || "$F_BBS" != 1 ]]; then echo "get the tunnel and BBS reachable (docs/pfsense.md, docs/testing.md)."
elif [[ "$F_MX" != yes ]]; then echo "Phase 7: point the MX at $MAIL_HOSTNAME (this doesn't depend on outbound)."
elif [[ "$F_OUT_PATH" != 1 ]]; then echo "wait for the provider to open port 25, or switch to DELIVERY_MODE=\"smarthost\"."
elif [[ "$F_BBS_SWITCHED" != 1 ]]; then echo "Phase 6: test outbound (./scripts/test-send.sh outbound you@gmail.com), then change the pfSense NAT target to ${WG_EDGE_IP:-10.99.0.1}:$BBS_RELAY_PORT."
elif [[ "$F_OLD_OPEN" == yes ]]; then echo "delete the old inbound port forward on pfSense."
elif [[ "$F_SPF_APPRIVER" == 1 ]]; then echo "remove the AppRiver include from SPF."
elif [[ "$F_DMARC_POLICY" == none ]]; then echo "after a couple of weeks of clean DMARC reports, move DMARC to p=quarantine and SPF to -all."
else echo "nothing. The relay is fully in service."
fi
if [[ "$F_OLD_OPEN" == unknown && "$F_MX" == yes ]]; then
    printf '  %sAlso:%s if you had an old inbound port forward (e.g. for GhettoSMTP), remove it once\n' "$C_BOLD" "$C_OFF"
    echo "        the MX change has settled. Check it with: OLD_INBOUND_PORT=<port> ./scripts/status.sh"
fi
echo
echo "  $PASS ok, $WARN warnings, $FAIL failures"
