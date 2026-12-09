# Where to run the relay

The relay needs a static public IPv4 address with inbound port 25 open. For
direct delivery it also needs outbound port 25 and reverse DNS you control.

## Option A: a small VPS (recommended)

A 1 GB VPS such as a Linode Nanode is plenty for a BBS. Why a VPS:

- Internet scanners and spam bots hammer the VPS, not your home or colo
  router.
- If your BBS site goes offline, mail waits on the VPS for up to
  `QUEUE_LIFETIME` (30 days by default) instead of bouncing after the
  sender's usual 5 days.
- The BBS is reached only through the WireGuard tunnel, so it needs no open
  ports at all.

## Option B: a VM next to the BBS

A Linux VM on the same network as the BBS (on a Hyper-V or Proxmox host, for
example) costs nothing extra and keeps outbound plaintext SMTP on your LAN.
The trade-offs:

- Your router has to forward port 25 to the VM, so it takes the scanner
  traffic.
- There's no off-site queue. If the site goes down, senders retry on their own
  schedule, usually for about 5 days.
- Direct delivery from that IP depends on whether the provider lets you set
  reverse DNS, and on the IP's reputation.

The installer works the same here. Without a tunnel you can point the
WireGuard settings at nothing, set `BBS_IP` to the BBS's LAN address, and
open `BBS_RELAY_PORT` to the BBS in the firewall yourself.
`MANAGE_FIREWALL="no"` lets you manage that by hand. This setup is less
tested than Option A.

## Which Linux distribution?

The installer supports two families:

| Family | Versions | Notes |
|---|---|---|
| **AlmaLinux / Rocky Linux** (and RHEL) | 9, 10 | OpenDKIM and swaks come from EPEL, which the installer enables. SELinux stays enforcing, and firewalld is configured. |
| **Debian / Ubuntu** | Debian 12, 13; Ubuntu 22.04, 24.04, 26.04 | Everything comes from the standard repositories. |

**Recommendation: AlmaLinux**, version 10 if your provider offers it (9 is
fine too). For a mail relay, AlmaLinux and Rocky Linux are effectively
interchangeable. Both rebuild Red Hat Enterprise Linux, release on almost the
same days, and use the same paths and packages, so this guide works for
either. The differences:

- **Compatibility promise.** Rocky aims to be bug-for-bug identical to RHEL.
  Since 2023, AlmaLinux has aimed for application (ABI) compatibility, so it
  can ship fixes ahead of Red Hat. That matters for vendor software with
  strict support matrices, not for Postfix and WireGuard.
- **Older hardware.** AlmaLinux 10 also publishes an x86_64_v2 build for
  older CPUs that RHEL 10 and Rocky 10 no longer support. That can matter on
  cheap or older VPS hosts.
- **Governance.** AlmaLinux is run by a non-profit foundation with a
  community-elected board. Rocky is run by the Rocky Enterprise Software
  Foundation, with CIQ as its main commercial backer.

If you already know and prefer Rocky, use Rocky. Support lasts until 2032 for
the 9 series and about 2035 for the 10 series.

Two things differ on EL compared with Debian/Ubuntu:
- the mail log is `/var/log/maillog` rather than `/var/log/postfix.log`
- on EL10, Postfix uses `lmdb:` tables instead of `hash:`, because RHEL 10
  dropped Berkeley DB

The installer handles both. You'll only notice them when reading logs or
editing tables by hand.

## The port 25 problem

Many cloud providers block **outbound** port 25 to stop spam. Inbound port 25
is normally fine, so the inbound half of the relay works everywhere.

**Linode / Akamai:**
- Accounts created after November 5, 2019 have outbound ports 25, 465 and
  587 restricted by default.
- To lift the restriction, set the server's reverse DNS first, then open a
  support ticket. Requests are reviewed case by case and are sometimes
  declined.
- Accounts older than that date were originally exempt. Reports vary, so
  check rather than assume.

**Any provider:** after creating the server and setting its A and PTR
records, run:

```bash
./scripts/preflight.sh
```

It tries to reach Gmail on port 25, checks forward and reverse DNS, and
checks the IP against Spamhaus. Then it tells you whether direct delivery is
realistic.

## Direct delivery or smarthost?

| | Direct (`DELIVERY_MODE="direct"`) | Smarthost (`DELIVERY_MODE="smarthost"`) |
|---|---|---|
| Needs outbound port 25 | Yes | No (uses 2525 or 587) |
| Depends on your IP's reputation | Yes | No, uses the provider's |
| Third party sees your mail | No | Yes |
| Cost | Nothing extra | Free tiers usually cover a BBS |
| Setup | Reverse DNS plus SPF for your IP | Sign up, verify domain, add their SPF/DNS records |

You can switch at any time: change `DELIVERY_MODE` and re-run `install.sh`.

### Smarthost providers

Free tiers that fit a BBS, as of December 2026 (check their current pricing):

- **SMTP2GO**: free plan with 1,000 emails/month and 200/day. A 25/hour cap
  applies until you verify your sending domain. Accepts port 2525.
- **Brevo**: free plan of about 300 emails/day.
- **Amazon SES**: pay as you go, about $0.10 per 1,000 emails. Needs an AWS
  account and a short approval to leave its sandbox.

With any smarthost:

1. **Verify your domain** in the provider's dashboard and publish the DNS
   records it gives you.
2. **Turn off open and click tracking.** Tracking rewrites the message, which
   breaks the DKIM signature the relay added.
3. Put the provider's SPF `include:` in your SPF record (see
   [dns.md](dns.md)).

Your relay still DKIM-signs everything with your own domain, so DMARC passes
whichever path the mail takes.
