#!/usr/bin/env bash
#
# test-send.sh: send test messages through each leg of the relay. Run it on
# the relay.
#
# Usage:
#   ./scripts/test-send.sh outbound <to> [from]
#       Pretend to be the BBS: send a bare, legacy-style message (no Date, no
#       Message-ID) to the BBS listener. The relay should add the missing
#       headers, DKIM-sign it and deliver it. Send it to a Gmail address and
#       use "Show original", or to an address from https://www.mail-tester.com
#       to get a score. [from] defaults to sysop@<your primary domain>.
#
#   ./scripts/test-send.sh inbound <user@yourdomain>
#       Hand a message to the relay's port 25, as the internet would. It should
#       come out on the BBS through the tunnel.
#
#   ./scripts/test-send.sh bbs <user@yourdomain>
#       Talk to the BBS's SMTP server directly through the tunnel, bypassing
#       the queue. If this fails, the problem is the tunnel or the BBS.
#
#   ./scripts/test-send.sh rcpt-check <nosuchuser@yourdomain>
#       Ask the BBS whether it would accept a made-up user (without sending).
#       VERIFY_RECIPIENTS=yes needs the BBS to REJECT here.

set -uo pipefail
# shellcheck source-path=SCRIPTDIR source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
load_config
need swaks

usage() { sed -n '3,25p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

CMD="${1:-}"; TO="${2:-}"
[[ -n "$CMD" && -n "$TO" ]] || usage 1
FROM="${3:-sysop@$PRIMARY_DOMAIN}"
STAMP="$(date '+%Y-%m-%d %H:%M:%S %Z')"

case "$CMD" in
    outbound)
        MSG="$(mktemp)"
        trap 'rm -f "$MSG"' EXIT
        # Deliberately minimal headers, like legacy BBS software produces.
        printf 'From: Sysop <%s>\r\nTo: <%s>\r\nSubject: bbs-smtprelay outbound test %s\r\n\r\nThis message entered the relay on the BBS listener with no Date or\r\nMessage-ID header. If it arrived with DKIM=pass, the relay works.\r\n' \
            "$FROM" "$TO" "$STAMP" >"$MSG"
        echo "Sending as the BBS: 127.0.0.1:$BBS_RELAY_PORT, $FROM -> $TO"
        swaks --server "127.0.0.1:$BBS_RELAY_PORT" --helo bbs-test \
              --from "$FROM" --to "$TO" --data "@$MSG"
        echo
        echo "Queued. Follow delivery with:  tail -f $MAIL_LOG"
        ;;
    inbound)
        echo "Delivering to the relay's port 25 for $TO"
        swaks --server 127.0.0.1:25 --helo test.invalid \
              --from "test@$MAIL_HOSTNAME" --to "$TO" \
              --header "Subject: bbs-smtprelay inbound test $STAMP"
        echo
        echo "Queued. Watch it go to the BBS with:  grep tobbs $MAIL_LOG | tail"
        ;;
    bbs)
        echo "Talking directly to the BBS at $BBS_IP:$BBS_SMTP_PORT"
        swaks --server "$BBS_IP:$BBS_SMTP_PORT" --helo "$MAIL_HOSTNAME" \
              --from "test@$MAIL_HOSTNAME" --to "$TO" \
              --header "Subject: bbs-smtprelay direct-to-BBS test $STAMP"
        ;;
    rcpt-check)
        echo "Asking the BBS at $BBS_IP:$BBS_SMTP_PORT about $TO (nothing is sent)"
        OUT="$(swaks --server "$BBS_IP:$BBS_SMTP_PORT" --helo "$MAIL_HOSTNAME" \
                     --from "test@$MAIL_HOSTNAME" --to "$TO" --quit-after RCPT 2>&1)"
        echo "$OUT" | grep -E '^(<-|<\*\*|\*\*\*)'
        # Judge only the reply to RCPT TO: some BBS mail servers reject EHLO
        # with a 5xx too, which says nothing about recipients.
        RCPT_REPLY="$(awk '/^ *-> RCPT TO/ {getline; print; exit}' <<<"$OUT")"
        if grep -qE '^<\*\* +5[0-9][0-9]' <<<"$RCPT_REPLY"; then
            pass "the BBS rejects unknown users at RCPT: VERIFY_RECIPIENTS=\"yes\" will work"
        elif grep -qE '^<- +250' <<<"$RCPT_REPLY"; then
            note "the BBS accepted $TO. If that user really doesn't exist, set VERIFY_RECIPIENTS=\"no\""
            hint "(otherwise the relay accepts mail for anyone and the BBS bounces it later)."
        else
            fail "could not get an answer from the BBS; check the tunnel (wg show) and the BBS"
        fi
        ;;
    -h|--help) usage 0 ;;
    *) usage 1 ;;
esac
