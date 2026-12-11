# bbs-smtprelay

A small, self-hosted mail relay that lets a legacy bulletin board system send
to and receive from today's internet. That includes Gmail and Outlook, which
now reject mail that isn't authenticated.

One cheap Linux box (a $5 VPS works) sits between your BBS and the internet:

```mermaid
flowchart LR
    S[Internet senders] -- "MX, port 25" --> E
    subgraph E [bbs-smtprelay]
        P[Postfix + postscreen] --- D[OpenDKIM]
    end
    E -- "inbound, WireGuard" --> B[Your BBS]
    B -- "outbound, plaintext\ninside WireGuard" --> E
    E -- "TLS, DKIM-signed" --> R[Gmail, Outlook, ...]
```

- **Inbound:** the relay is your domain's MX. It takes mail on port 25, filters
  the worst of the spam bots, checks the recipient exists on the BBS, and
  passes the mail to the BBS through a WireGuard tunnel. While the BBS is down,
  mail waits in the relay's queue (30 days by default) instead of bouncing.
  The BBS itself never has to be reachable from the internet.
- **Outbound:** the BBS sends plain, unauthenticated SMTP through the tunnel,
  just like it always has. The relay fills in headers that legacy software
  leaves out, signs the message with DKIM, and delivers it over TLS. It can
  deliver directly or through a smarthost such as SMTP2GO or Amazon SES.

## Built for The Major BBS v10

bbs-smtprelay was designed and tested against **[The Major BBS v10](https://www.themajorbbs.com/)**, 
running behind pfSense with the relay on a Linode VPS.

Nothing in it is specific to MBBS, though. It may also be useful for any
board or legacy mail system that can hand off plain SMTP, either to a host you
configure or straight to the internet (a NAT rule then redirects it). For
example:

- **Worldgroup** and earlier Major BBS releases
- **Synchronet BBS**
- **Mystic BBS**
- **Wildcat!** / Wildcat! Interactive Net Server (Winserver)
- **WWIV**
- **ENiGMA½**
- DOS-era boards such as **PCBoard**, **Renegade**, **Telegard** or
  **Maximus**, when paired with gateway software that sends internet mail over
  SMTP

[docs/bbs-notes.md](docs/bbs-notes.md) has the details of how MBBS v10 handles
mail, and a short checklist for working out the same things on your own BBS.
If you run it with one of these, or anything else, please open an issue with
what worked and what didn't. Notes from other packages are very welcome.

## Why

- **Legacy BBS mail code can't meet today's sender rules.** Since 2024, Gmail
  requires every sender to have SPF or DKIM, matching forward and reverse DNS,
  TLS, and RFC 5322-clean messages with a valid `Message-ID`. Yahoo and
  Microsoft have similar rules. Legacy BBS software does none of that, and
  you usually can't change it.
- **Free inbound forwarders are going away.** GhettoSMTP accepted mail on
  port 25 and forwarded it to a non-standard port on home and colo servers.
  It announced it would end all service on December 31, 2026, and it
  recommended running your own relay on a small cloud instance. This project
  is that relay, packaged so any sysop can set one up.

## Features

- One installer, safe to re-run: `sudo ./install.sh`
- Works on AlmaLinux/Rocky Linux 9 and 10 (SELinux stays enforcing, and
  firewalld is configured for you) and on Debian/Ubuntu
- Postfix, with postscreen and the Spamhaus ZEN blocklist (through a local
  `unbound` resolver, which Spamhaus requires)
- DKIM signing with OpenDKIM, with keys generated for you
- Adds missing `Message-ID` and `Date` headers, and can rewrite odd sender
  addresses
- Recipient verification against the BBS, so the relay doesn't accept mail
  for users who don't exist and bounce it to forged senders later
- WireGuard tunnel to the BBS site (step-by-step guide for pfSense)
- Firewall: the plaintext BBS port is only open inside the tunnel
- Direct delivery or smarthost, switched by one setting
- Helper scripts to check port 25 and reverse DNS, print and check your DNS
  records, and send test mail through each leg

## Requirements

- A small Linux server with a **static public IPv4** address and **inbound
  port 25** open. A 1 GB VPS is plenty. Outbound port 25 is only needed for
  direct delivery. See [docs/hosting.md](docs/hosting.md).
  - **AlmaLinux 9 or 10** (recommended) or **Rocky Linux 9 or 10**. RHEL 9
    or 10 works too if you enable EPEL yourself.
  - **Debian 12/13** or **Ubuntu 22.04/24.04/26.04**.
- A domain whose DNS you control, and the ability to set **reverse DNS** for
  the server's IP. Most VPS providers let you do this. If your main domain's
  mail is hosted elsewhere (Microsoft 365, Google Workspace), give the BBS a
  subdomain such as `bbs.example.com`. See [docs/dns.md](docs/dns.md).
- Something at the BBS site that can run **WireGuard**: pfSense, OPNsense, a
  Linux VM, and so on. [docs/pfsense.md](docs/pfsense.md) covers pfSense.
- A BBS that sends plain SMTP, either to a host you can configure or straight
  to the internet, where a NAT rule on your router can redirect it.

## Quick start

```bash
# AlmaLinux / Rocky:  dnf -y install git bind-utils
# Debian / Ubuntu:    apt -y install git bind9-dnsutils
git clone https://github.com/teslar0ssa/bbs-smtprelay.git /opt/bbs-smtprelay
cd /opt/bbs-smtprelay
cp relay.conf.example relay.conf
vi relay.conf                   # your domain, hostname, BBS IP, ...
./scripts/preflight.sh          # can this box send directly?
sudo ./install.sh               # prints the relay's WireGuard key
# set up WireGuard + NAT on your router (docs/pfsense.md), then put the
# router's public key in relay.conf (WG_PEER_PUBKEY) and:
sudo ./install.sh
./scripts/dns-records.sh        # records to publish
./scripts/dns-records.sh --check
./scripts/test-send.sh outbound you@gmail.com
./scripts/status.sh             # health check, and what is left to do
```

The full walkthrough is in [docs/install.md](docs/install.md).

## Documentation

| Doc | What's in it |
|---|---|
| [docs/hosting.md](docs/hosting.md) | Where to run the relay, which distribution, the port 25 problem, direct vs smarthost |
| [docs/install.md](docs/install.md) | Step-by-step install and upgrades |
| [docs/pfsense.md](docs/pfsense.md) | WireGuard tunnel and NAT rule on pfSense |
| [docs/dns.md](docs/dns.md) | DNS records and how to cut over from your old setup safely |
| [docs/testing.md](docs/testing.md) | Testing each leg, and reading Gmail's verdict |
| [docs/troubleshooting.md](docs/troubleshooting.md) | Logs, queue commands, SELinux, common failures |
| [docs/bbs-notes.md](docs/bbs-notes.md) | How The Major BBS v10 handles mail, and what to check on other BBS software |
| [docs/uninstall.md](docs/uninstall.md) | Moving the relay to a new server, or removing it |

## Repository layout

```
install.sh                  installer (also: --render-only DIR [--target el9|el10|debian])
relay.conf.example          all settings, documented
templates/                  config templates the installer fills in
scripts/preflight.sh        port 25, reverse DNS and blocklist checks
scripts/dns-records.sh      print or --check the DNS records
scripts/test-send.sh        send test mail through each leg
scripts/status.sh           health check and "where am I" summary of the rollout
docs/                       the guides above
CHANGELOG.md                what changed in each release
```

## Status

**v0.1.0**: in production at one site. See [CHANGELOG.md](CHANGELOG.md).
What has been tested:

- The generated configuration was run end to end on a Debian-family sandbox:
  - inbound relay to a mock BBS, with STARTTLS
  - recipient verification, including the BBS-offline case (senders are told
    to retry, not bounced)
  - open-relay rejection
  - the BBS port refused from outside the tunnel
  - postscreen deny list
  - a header-less message getting `Message-ID`, `Date` and a DKIM signature
    that verifies
- **In production:** The Major BBS v10 behind pfSense, with the relay on
  AlmaLinux 10.3 (SELinux enforcing) on a Linode Nanode:
  - inbound mail arrives through the relay's MX and is delivered to the BBS
    over WireGuard; unknown users are refused up front, and bots are turned
    away by postscreen
  - outbound mail from the BBS (plain text, no Message-ID, legacy Date
    format) leaves with an added Message-ID, a DKIM signature and TLS 1.3,
    and passes SPF, DKIM and DMARC. It scores 10/10 on mail-tester.com and
    Gmail accepts it. Through the previous relay, Gmail rejected it.

  That deployment found and fixed an SELinux labelling bug, an invalid
  DKIM `h=` tag, and two helper-script false positives.
- AlmaLinux/Rocky 9 configuration renders cleanly and passes Postfix's
  checks, but hasn't been installed on a real EL9 host yet. Debian and
  Ubuntu have been tested in a sandbox, not yet in production.

Reports from other BBS packages and distributions are welcome.

## License

[MIT](LICENSE). Copyright (c) 2026 Dave "Vector" Kleinatland.
