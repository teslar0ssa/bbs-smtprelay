# DNS records and cutover

On the relay, `./scripts/dns-records.sh` prints the exact records for your
setup, with your IP and DKIM key filled in. `./scripts/dns-records.sh --check`
looks them up and compares them.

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
authentication.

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
   `in1/in2.ghettosmtp.com`) with `10 mx.yourbbs.org`. Leave the old
   forwarding path working for a few days. Senders with cached DNS will keep
   using it, and GhettoSMTP runs until December 31, 2026.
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
