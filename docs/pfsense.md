# pfSense: WireGuard tunnel and NAT rule

This connects the relay to the BBS network and redirects the BBS's outbound
mail into the tunnel. It's written for pfSense CE 2.7+/Plus 23.x+ with the
WireGuard package. Menu names can differ slightly between versions.

The examples use the defaults from `relay.conf.example`:

| Thing | Value |
|---|---|
| Tunnel network | `10.99.0.0/30` |
| Relay's tunnel IP (`WG_EDGE_IP`) | `10.99.0.1` |
| pfSense's tunnel IP (`WG_PEER_IP`) | `10.99.0.2` |
| WireGuard port, both ends | `51820/udp` |
| BBS LAN IP (`BBS_IP`) | `192.168.1.20` |
| BBS listener on the relay (`BBS_RELAY_PORT`) | `2525` |

How it fits together: pfSense routes the BBS's LAN address through the tunnel
without NAT. The relay sees the BBS's real IP, and the relay can reach the
BBS's SMTP port directly. No port on your WAN is exposed for mail.

## 1. Install WireGuard

**System > Package Manager > Available Packages**: install **WireGuard**.

## 2. Create the tunnel

**VPN > WireGuard > Tunnels > Add Tunnel**

- **Enable**: checked
- **Description**: `bbs-smtprelay`
- **Listen Port**: `51820`
- **Interface Keys**: click **Generate**. Copy the **public key**: it goes
  into `WG_PEER_PUBKEY` in the relay's `relay.conf`.
- **Interface Addresses**: leave empty. The address goes on the assigned
  interface in step 5.

Save.

## 3. Add the relay as a peer

**VPN > WireGuard > Peers > Add Peer**

- **Enable**: checked
- **Tunnel**: `tun_wg0 (bbs-smtprelay)` (or whichever number it got)
- **Description**: `relay`
- **Dynamic Endpoint**: unchecked
- **Endpoint**: the relay's public IP, **Port** `51820`
- **Keep Alive**: `25`
- **Public Key**: the key `install.sh` printed (also in
  `/etc/wireguard/wg0.pub` on the relay)
- **Allowed IPs**: `10.99.0.1/32`

Save.

## 4. Turn WireGuard on

**VPN > WireGuard > Settings**: check **Enable WireGuard** and save.

## 5. Assign an interface

**Interfaces > Interface Assignments**: choose the `tun_wg0` port in the
"Available network ports" list, click **Add**, then open the new interface
(e.g. `OPT2`).

- **Enable**: checked
- **Description**: `WG_RELAY`
- **IPv4 Configuration Type**: Static IPv4
- **MTU**: `1420`
- **IPv4 Address**: `10.99.0.2` / `30`
- **IPv4 Upstream gateway**: **None**. This matters: with a gateway set,
  pfSense's automatic outbound NAT would start rewriting the BBS's address.

Save and **Apply Changes**.

## 6. Firewall rules

**Firewall > Rules > WAN**: add a rule so the relay can reach the tunnel port.
pfSense also starts the tunnel itself, but this lets the relay bring it back
after a reboot on either side.

- Action **Pass**, Protocol **UDP**
- Source: **Single host**, the relay's public IP
- Destination: **WAN address**, port `51820`

**Firewall > Rules > WG_RELAY** (the interface tab, *not* the "WireGuard"
group tab): let the relay deliver mail to the BBS.

- Action **Pass**, Protocol **TCP**
- Source: **Single host** `10.99.0.1`
- Destination: **Single host** `192.168.1.20`, port `25` (your
  `BBS_SMTP_PORT`)
- Optionally a second rule passing **ICMP** from `10.99.0.1`, for ping tests.

## 7. Check the tunnel

- **Status > WireGuard** should show a recent handshake with the relay peer.
  The relay's side needs `WG_PEER_PUBKEY` set and `install.sh` re-run first.
- On the relay:

  ```bash
  wg show
  ping -c3 10.99.0.2
  ./scripts/test-send.sh rcpt-check nosuchuser@yourbbs.org
  ```

## 8. Redirect the BBS's outbound mail

You probably already have a port forward that sends the BBS's mail to your
current relay (e.g. `relay.appriver.com:2525`). Edit it. If there isn't one,
create it.

**Firewall > NAT > Port Forward**

- **Interface**: `LAN` (the interface the BBS is on)
- **Protocol**: TCP
- **Source** (under *Display Advanced*): **Single host** `192.168.1.20`
- **Destination**: **Any**
- **Destination port range**: `SMTP (25)`, or whatever port the BBS sends to
- **Redirect target IP**: **Single host** `10.99.0.1`
- **Redirect target port**: `2525`
- **NAT reflection**: Disable
- **Filter rule association**: Add associated filter rule

Save and apply. If your LAN rules use policy routing (for example sending LAN
traffic out a VPN gateway), make sure the associated pass rule sits above
those rules, so this traffic uses the normal routing table.

## 9. Test from the BBS

Send a message from the BBS to an outside address, then check:

- **Diagnostics > States**, filter on `2525`: a state from `192.168.1.20` to
  `10.99.0.1:2525`.
- On the relay: `grep postfix/bbs /var/log/maillog | tail` (`/var/log/postfix.log` on Debian/Ubuntu)

## 10. Clean up after the cutover

When the MX record points at the relay and old mail has drained (see
[dns.md](dns.md)), delete the WAN port forward that GhettoSMTP (or your old
inbound service) used to reach the BBS.
