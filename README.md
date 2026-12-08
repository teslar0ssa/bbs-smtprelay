# bbs-smtprelay

A small, self-hosted mail relay that lets a bulletin board system built for
1990s SMTP send to and receive from today's internet. That includes Gmail and
Outlook, which now reject mail that isn't authenticated.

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
  just like it always has. The relay fills in headers that old software leaves
  out, signs the message with DKIM, and delivers it over TLS. It can deliver
  directly or through a smarthost such as SMTP2GO or Amazon SES.

## Why

- **Old BBS mail code can't meet today's sender rules.** Since 2024, Gmail
  requires every sender to have SPF or DKIM, matching forward and reverse DNS,
  TLS, and RFC 5322-clean messages with a valid `Message-ID`. Yahoo and
  Microsoft have similar rules. BBS software written in the 90s does none of
  that, and you usually can't change it.
- **Free inbound forwarders are going away.** GhettoSMTP accepted mail on
  port 25 and forwarded it to a non-standard port on home and colo servers.
  It shuts down on **December 31, 2026**, and it recommended running your own
  relay on a small cloud instance. This project is that relay, packaged so
  any sysop can set one up.

## Features

- One installer, safe to re-run: `sudo ./install.sh`
- Postfix, with postscreen and the Spamhaus ZEN blocklist (through a local
  `unbound` resolver, which Spamhaus requires)
- DKIM signing with OpenDKIM, with keys generated for you
- Adds missing `Message-ID` and `Date` headers, and can rewrite odd sender
  addresses
- Recipient verification against the BBS, so the relay doesn't accept mail
  for users who don't exist and bounce it to forged senders later
- WireGuard tunnel to the BBS site (step-by-step guide for pfSense)
- nftables firewall: the plaintext BBS port is only open inside the tunnel
- Direct delivery or smarthost, switched by one setting
- Helper scripts to check port 25 and reverse DNS, print and check your DNS
  records, and send test mail through each leg

## Requirements

- A small Linux server with a **static public IPv4** address and **inbound
  port 25** open. Debian 12/13 or Ubuntu 22.04/24.04. A 1 GB VPS is plenty.
  Outbound port 25 is only needed for direct delivery. See
  [docs/hosting.md](docs/hosting.md).
- A domain whose DNS you control, and the ability to set **reverse DNS** for
  the server's IP. Most VPS providers let you do this.
- Something at the BBS site that can run **WireGuard**: pfSense, OPNsense, a
  Linux VM, and so on. [docs/pfsense.md](docs/pfsense.md) covers pfSense.
- A BBS that sends plain SMTP, either to a host you can configure or straight
  to the internet, where a NAT rule on your router can redirect it.

## Quick start

```bash
git clone https://github.com/teslar0ssa/bbs-smtprelay.git
cd bbs-smtprelay
cp relay.conf.example relay.conf
nano relay.conf                 # your domain, hostname, BBS IP, ...
./scripts/preflight.sh          # can this box send directly? (needs dig)
sudo ./install.sh               # prints the relay's WireGuard key
# set up WireGuard + NAT on your router (docs/pfsense.md), then put the
# router's public key in relay.conf (WG_PEER_PUBKEY) and:
sudo ./install.sh
./scripts/dns-records.sh        # records to publish
./scripts/dns-records.sh --check
./scripts/test-send.sh outbound you@gmail.com
```

The full walkthrough is in [docs/install.md](docs/install.md).

## Documentation

| Doc | What's in it |
|---|---|
| [docs/hosting.md](docs/hosting.md) | Where to run the relay, the port 25 problem, direct vs smarthost |
| [docs/install.md](docs/install.md) | Step-by-step install and upgrades |
| [docs/pfsense.md](docs/pfsense.md) | WireGuard tunnel and NAT rule on pfSense |
| [docs/dns.md](docs/dns.md) | DNS records and how to cut over from your old setup safely |
| [docs/testing.md](docs/testing.md) | Testing each leg, and reading Gmail's verdict |
| [docs/troubleshooting.md](docs/troubleshooting.md) | Logs, queue commands, common failures |

## Repository layout

```
install.sh                  installer (also: --render-only DIR to preview config)
relay.conf.example          all settings, documented
templates/                  config templates the installer fills in
scripts/preflight.sh        port 25, reverse DNS and blocklist checks
scripts/dns-records.sh      print or --check the DNS records
scripts/test-send.sh        send test mail through each leg
docs/                       the guides above
```

## Status

Pre-release. The generated configuration has been tested end to end in a
sandbox:
- inbound relay to a mock BBS
- recipient verification
- open-relay rejection
- the BBS port refused from outside the tunnel
- a header-less message getting `Message-ID`, `Date` and a DKIM signature
  that verifies

The first production deployment (a Major BBS v10 system behind pfSense,
with the relay on Linode) is underway. Issues and pull requests are welcome,
especially notes from other BBS packages.

## License

[MIT](LICENSE)
