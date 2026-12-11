# DNS records and cutover

On the relay, `./scripts/dns-records.sh` prints the exact records for your
setup, with your IP and DKIM key filled in. `./scripts/dns-records.sh --check`
looks them up and compares them.

## Main domain hosted elsewhere? Use a subdomain

If your main domain's mail lives with Microsoft 365, Google Workspace or
another provider, don't move it. Give the BBS its own subdomain, such as
`bbs.example.com`, and name the relay inside it, such as
`mx0.bbs.example.com`:

```bash
MAIL_DOMAINS="bbs.example.com"         # only the subdomain, never example.com
MAIL_HOSTNAME="mx0.bbs.example.com"
ADMIN_EMAIL="you@example.com"          # a mailbox at your main provider
DMARC_RUA="dmarc@example.com"
```

- Put **only the subdomain** in `MAIL_DOMAINS`. If the main domain were listed
  there, the relay would route its mail to the BBS, and BBS users' mail to
  your main mailboxes would loop back instead of reaching them.
- The subdomain gets its own MX, SPF, DMARC and DKIM records, all published at
  or under `bbs.example.com`. They're independent of the main domain's
  records, so don't change those.
- The subdomain's own DMARC record overrides the main domain's policy for
  it, including any `sp=` subdomain policy.
- DMARC reports can go to a mailbox on the main domain without any extra DNS
  record, because the main domain is the subdomain's parent.

## The records

| Name | Type | Value | Purpose |
|---|---|---|---|
| `mx.yourbbs.org` | A | relay's IPv4 | The relay's name |
| `mx.yourbbs.org` | TXT | `v=spf1 a -all` | SPF for the relay's own name (checked against its HELO) |
| *(relay's IP)* | PTR | `mx.yourbbs.org` | Reverse DNS. Set at your VPS provider |
| `yourbbs.org` | MX | `10 mx.yourbbs.org` | Where the world sends your mail |
| `yourbbs.org` | TXT | `v=spf1 ip4:<relay IP> ~all` | SPF: who may send as you |
| `bbs1._domainkey.yourbbs.org` | TXT | `v=DKIM1; k=rsa; p=...` | DKIM public key |
| `_dmarc.yourbbs.org` | TXT | `v=DMARC1; p=none; rua=mailto:...` | DMARC policy and reports |

Notes:

- **One SPF record only.** If you already have one, edit it rather than
  adding a second. In smarthost mode, add your provider's `include:`. Their
  domain-verification page shows it.
- **DKIM length.** A 2048-bit key is longer than 255 characters. Most DNS
  providers split it for you. If yours complains, enter it as several quoted
  strings in a single record.
- **DMARC.** Start with `p=none` and read the aggregate reports sent to
  `DMARC_RUA` for a few weeks. When everything shows SPF/DKIM pass, move to
  `p=quarantine`, then later `p=reject`.

## Cutover order

The goal is no lost mail and no window where outbound mail fails
authentication. Inbound (the MX) and outbound (the NAT rule) are independent,
so you can switch them in either order. For example, you can switch inbound
while you wait for your provider to open outbound port 25.

1. **Build and test the relay first.** Do `install.sh`, the tunnel, and
   `test-send.sh inbound` / `bbs` / `rcpt-check` (see
   [testing.md](testing.md)). Nothing public has changed yet.
2. **Publish the records that don't change mail flow:** the A record, PTR,
   the relay hostname's SPF record, DKIM, and DMARC with `p=none`.
3. **Add the relay to SPF** while keeping your current sender. For example,
   `v=spf1 ip4:<relay IP> include:<current provider> ~all`.
4. **Switch outbound:** change the pfSense NAT rule
   ([pfsense.md](pfsense.md), step 8). Send a test from the BBS to Gmail and
   check "Show original" for SPF, DKIM and DMARC **PASS**.
5. **Lower the MX TTL** to 300 seconds, a day before the switch.
6. **Switch inbound:** replace the MX records (e.g.
   `in1/in2.ghettosmtp.com`) with `10 mx.yourbbs.org`. If your old inbound
   service still works, leave its forwarding path in place for a day or two,
   because senders with cached DNS keep using it. You can tell when it's idle
   from the state count on its pfSense rule.
7. **Clean up** after a few days:
   - remove the old WAN port forward
   - drop the old provider from SPF
   - raise the MX TTL back up
   - change `~all` to `-all` in SPF once you're sure nothing else sends as
     your domain

## Optional extras

- **MTA-STS and TLS-RPT** tell other servers to require TLS to your MX and
  report problems. They need a valid certificate and an HTTPS policy file,
  so they're out of scope for now.
- **Google Postmaster Tools** (postmaster.google.com) shows Gmail's view of
  your domain's reputation and authentication once you send some volume.
