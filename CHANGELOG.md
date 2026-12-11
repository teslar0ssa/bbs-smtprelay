# Changelog

All notable changes to bbs-smtprelay. Versions follow
[semantic versioning](https://semver.org/).

## [0.1.1] - 2026-12-11

### Fixed

- Mail to bare local names (`root`, `postmaster`, and Postfix's own warnings
  and bounce notices) went to the BBS instead of `ADMIN_EMAIL`, because
  `myorigin` completed them with the BBS domain. `myorigin` is now
  `$myhostname`, so they're delivered locally and aliased to `ADMIN_EMAIL`.
  Re-run `install.sh` to apply.

## [0.1.0] - 2026-12-11

First release, in production for a Major BBS v10 system behind pfSense, with
the relay on AlmaLinux 10.3 on a Linode Nanode.

### Features

- `install.sh`: one idempotent installer for AlmaLinux / Rocky Linux / RHEL
  9 and 10, Debian 12 and 13, and Ubuntu 22.04, 24.04 and 26.04.
  `--render-only DIR [--target el9|el10|debian]` previews the generated
  config without changing anything.
- Inbound: Postfix as the domain's MX, with postscreen and the Spamhaus ZEN
  blocklist (through a local unbound resolver); recipient verification
  against the BBS; a 30-day retry queue; delivery to the BBS over WireGuard.
- Outbound: a plaintext listener reachable only through the tunnel; adds
  missing `Message-ID` and `Date` headers; optional sender rewriting;
  OpenDKIM signing; delivery direct or through an authenticated smarthost.
- Platform handling: Postfix 3.5 and 3.6+ parameter names, LMDB tables on
  EL10, SELinux port and file labels (enforcing mode kept), firewalld or
  nftables, a systemd-resolved or NetworkManager resolver, and a generated
  self-signed TLS certificate.
- Helper scripts:
  - `preflight.sh`: outbound port 25, forward and reverse DNS, blocklist
  - `dns-records.sh`: print the needed records, or `--check` them
  - `test-send.sh`: test each leg of the relay
  - `status.sh`: a full health check, with a summary of which rollout steps
    are done
- Docs:
  - hosting and choosing a distribution
  - installing
  - the pfSense WireGuard and NAT setup
  - DNS and cutover, including using a subdomain when the main domain's mail
    is elsewhere
  - testing and troubleshooting
  - notes on BBS software
  - moving or removing the relay

### Fixed during the first deployment

- Postfix failed to start on AlmaLinux 10, because its queue and data
  directories were created with the wrong SELinux label. The installer now
  restores the labels before starting Postfix.
- The generated DKIM record contained an invalid `h=rsa-sha256` tag, which
  can make receivers reject signatures. New installs write `h=sha256`, and
  re-running the installer corrects existing ones (then republish the
  record).
- `test-send.sh rcpt-check` counted the BBS's rejection of `EHLO` as a
  rejection of unknown users.
- `preflight.sh` could test outbound port 25 over IPv6. It now tests over
  IPv4, as the relay sends, and reports why a connection failed.
- `status.sh` counted local test messages as mail from the BBS.
