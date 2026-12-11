# Testing

Test each leg in order. When something fails, the first failing step tells
you where to look. All commands run on the relay, from the repo directory. `$MAIL_LOG` means
`/var/log/maillog` on AlmaLinux/Rocky and `$MAIL_LOG` on
Debian/Ubuntu.

## Quick health check

At any point, this checks everything at once (services, ports, Postfix, DKIM,
DNS, the tunnel, the BBS, outbound port 25, the queue and recent activity) and
ends with which rollout steps are done and what to do next:

```bash
./scripts/status.sh
OLD_INBOUND_PORT=2525 ./scripts/status.sh   # also check whether your old inbound
                                            # port forward is still open
```

It's read-only and safe to run as often as you like. The sections below test
each leg by hand.

## 1. Tunnel and BBS

```bash
wg show                                        # "latest handshake" should be recent
ping -c3 10.99.0.2                             # pfSense's end of the tunnel
./scripts/test-send.sh bbs sysop@yourbbs.org   # straight to the BBS, no queue
```

If the last one fails, the problem is the tunnel or the pfSense rule on the
`WG_RELAY` interface, not Postfix.

## 2. Does the BBS reject unknown users?

```bash
./scripts/test-send.sh rcpt-check nosuchuser12345@yourbbs.org
```

- **Rejected (5xx):** good. Keep `VERIFY_RECIPIENTS="yes"`. The relay will
  refuse mail for non-existent users up front.
- **Accepted (250):** the BBS accepts everything and bounces later. Set
  `VERIFY_RECIPIENTS="no"` and re-run `install.sh`, or verification would
  pass every address anyway.

## 3. Inbound through the queue

```bash
./scripts/test-send.sh inbound sysop@yourbbs.org
grep tobbs $MAIL_LOG | tail -3      # look for status=sent
```

Check that the message shows up on the BBS.

After the MX cutover, test from the outside too: send from a Gmail account to
`sysop@yourbbs.org`.

## 4. Outbound

```bash
./scripts/test-send.sh outbound you@gmail.com
tail -f $MAIL_LOG
```

This sends a message with no `Date` or `Message-ID`, the way legacy BBS software
does, into the BBS listener. In Gmail, open it, choose **Show original**, and
check:

```
SPF:   PASS with IP <relay IP>
DKIM:  'PASS' with domain yourbbs.org
DMARC: 'PASS'
```

For a scored report, send to the address shown at
[mail-tester.com](https://www.mail-tester.com):

```bash
./scripts/test-send.sh outbound test-xxxxxxxx@srv1.mail-tester.com
```

## 5. From the BBS itself

Send mail from the BBS's own mail system to an outside address and to a
local user. On the relay:

```bash
grep postfix/bbs $MAIL_LOG | tail     # the BBS connected
```

If the From address looks wrong (no domain, or an internal hostname),
rewrite it in `/etc/postfix/sender_canonical` and run `postfix reload`. The
file has examples.

## 6. DNS

```bash
./scripts/dns-records.sh --check
```

## Things the relay should refuse

You can try these from another machine with
`swaks --server mx.yourbbs.org ...`:

- Relaying to an outside domain: `554 5.7.1 Relay access denied`
- Mail for a made-up user (with verification on): `550 5.1.1 ... No such
  user on this BBS`
- Connecting to port 2525 from the internet: no answer (firewall)
