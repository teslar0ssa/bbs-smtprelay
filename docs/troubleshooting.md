# Troubleshooting

## Where to look

The mail log is `/var/log/maillog` on AlmaLinux/Rocky and
`/var/log/postfix.log` on Debian/Ubuntu. It's called `$MAIL_LOG` below.

| What | Command |
|---|---|
| Mail log (all of Postfix) | `tail -f $MAIL_LOG` |
| Only mail from the BBS | `grep postfix/bbs $MAIL_LOG` |
| Only deliveries to the BBS | `grep postfix/tobbs $MAIL_LOG` |
| DKIM signer | `journalctl -u opendkim -n 50` |
| Tunnel | `wg show` |
| Firewall rules | `firewall-cmd --list-all --zone=bbs-tunnel` and `firewall-cmd --list-all` (firewalld), or `nft list table inet bbs_smtprelay` |
| SELinux denials | `ausearch -m avc -ts recent` |
| Config Postfix is using | `postconf -n` and `postconf -M` |

## Queue commands

```bash
mailq                        # what's waiting, and why
postqueue -f                 # retry everything now
postqueue -i <ID>            # retry one message
postcat -q <ID> | less       # read a queued message
postsuper -d <ID>            # delete one message
postsuper -d ALL deferred    # delete everything stuck in deferred
```

## Common problems

### Outbound

**Gmail rejects or spam-folders mail. The response mentions reverse DNS or a
PTR record.**
The relay's IP has no reverse DNS, or it doesn't match `MAIL_HOSTNAME`. Run
`./scripts/preflight.sh`.

**Gmail says the message is "unauthenticated", or DMARC fails.**
Check Show original:
- **DKIM none or fail.** The From domain probably isn't one of
  `MAIL_DOMAINS` (or a subdomain of one), so OpenDKIM didn't sign. Look for
  `no signing table match` in `journalctl -u opendkim`. Fix the address with
  `/etc/postfix/sender_canonical`.
- **DKIM fail with a smarthost.** The provider's link or open tracking
  rewrote the message. Turn tracking off.
- **`opendkim-testkey` says `unknown hash 'rsa-sha256'`.** Installs from
  before mid-December 2026 published the DKIM record with an invalid
  `h=rsa-sha256` tag, which can make receivers reject the signature. Run
  `git pull && ./install.sh` (it corrects the record file to `h=sha256`),
  then republish the TXT record exactly as `./scripts/dns-records.sh` prints
  it. The key itself doesn't change.
- **The key in DNS doesn't match.** Run
  `opendkim-testkey -d yourbbs.org -s bbs1 -vvv` and
  `./scripts/dns-records.sh --check`.

**Mail went out without a DKIM signature, and the log says `connect to Milter
service inet:127.0.0.1:8891: Connection refused`.**
OpenDKIM isn't running. The relay is set to keep delivering rather than hold
mail when that happens, so nothing is lost, but the mail is unsigned. Run
`systemctl status opendkim`, fix the cause, then `systemctl restart opendkim`.

**`connect to ...:25: Connection timed out` for every outside domain.**
Your provider blocks outbound port 25. Ask them to unblock it, or switch to
`DELIVERY_MODE="smarthost"` (see [hosting.md](hosting.md)).

**Gmail temporarily rate-limits you (421 with "unusual rate").**
New IPs have no reputation yet. Volume from a BBS is usually low enough that
this clears up within days. A smarthost avoids it.

**Mail goes out over IPv6 and fails SPF or PTR checks.**
Keep `INET_PROTOCOLS="ipv4"` unless you've set up IPv6 PTR and SPF too.

### From the BBS

**Nothing from the BBS shows up in the log.**
The BBS isn't reaching the relay:
- Check the pfSense NAT rule source and destination port. Look in
  **Diagnostics > States** for traffic to `10.99.0.1:2525`.
- Check `wg show` for a handshake.
- On the relay, run `tcpdump -ni wg0 port 2525` while the BBS sends.
- If firewalld is running, check that `wg0` is in the `bbs-tunnel` zone with
  `firewall-cmd --get-zone-of-interface=wg0`.

**`Client host rejected: Access denied` on the BBS listener.**
The connection didn't come from `BBS_IP` or the tunnel network. Usually
pfSense is NATing the traffic: the WG_RELAY interface has an upstream gateway
set, or you have manual outbound NAT rules. Remove the gateway, or add the
address the relay sees to `mynetworks`.

### Inbound

**`Recipient address rejected: undeliverable address` for a real user.**
Address verification asked the BBS, and the BBS said no, or couldn't be
reached. Run `./scripts/test-send.sh rcpt-check user@yourbbs.org`. Postfix
re-checks a failed address about 3 hours later. To clear the cache now:

```bash
systemctl stop postfix
rm -f /var/lib/postfix/verify_cache.db /var/lib/postfix/verify_cache.lmdb
systemctl start postfix
```

**Inbound mail is queued with `connect to 192.168.x.x: Connection timed
out`.**
The relay can't reach the BBS through the tunnel. Check, in order:
- `wg show`
- the pfSense **WG_RELAY** pass rule (TCP from `10.99.0.1` to the BBS port)
- whether the BBS's mail server is running

Queued mail retries automatically for `QUEUE_LIFETIME`.

**Legitimate senders are refused by postscreen.**
They're listed on Spamhaus ZEN. Check
[check.spamhaus.org](https://check.spamhaus.org/). To let one in anyway, add
it to `/etc/postfix/postscreen_access.cidr` (the installer never overwrites
it) and run `postfix reload`:

```
203.0.113.25/32    permit
```

### SELinux (AlmaLinux/Rocky)

**A service fails to start, or Postfix logs `bind ... Permission denied` or
`connect ... Permission denied`.**
Look for denials:

```bash
ausearch -m avc -ts recent
```

Some common causes:
- **A port that isn't labelled.** The installer labels `BBS_RELAY_PORT`,
  `BBS_SMTP_PORT` and the smarthost port as `smtp_port_t`, and 8891 as
  `milter_port_t`. If you changed a port by hand, re-run `install.sh` or run
  `semanage port -a -t smtp_port_t -p tcp <port>`.
- **Files copied in by hand that kept the wrong label.** Run
  `restorecon -Rv /etc/postfix /etc/opendkim`.
- **`open lock file /var/lib/postfix/master.lock: ... Permission denied`.**
  Postfix's data or queue directory has the generic `var_lib_t` label instead
  of Postfix's own. Fix it with
  `restorecon -Rv /var/lib/postfix /var/spool/postfix`, then
  `systemctl restart postfix`. Current versions of `install.sh` do this
  automatically.

Please don't turn SELinux off to "fix" it. Open an issue with the `ausearch`
output instead, so the installer can handle it for everyone.

### Installer

**`nothing is listening on SSH_PORT`.** `SSH_PORT` in `relay.conf` doesn't
match your SSH server. Fix it so the firewall won't lock you out.

**`unbound did not answer a test query`.** Run `systemctl status unbound`.
Another resolver may already be using 127.0.0.1:53.

**`could not install epel-release`.** On RHEL itself (not Alma/Rocky), EPEL
isn't in the default repositories. Enable it as its documentation describes,
then re-run `install.sh`.
