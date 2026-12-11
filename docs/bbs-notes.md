# Notes on BBS software

What we know about how particular BBS packages handle mail, and what that
means for the relay. If you run bbs-smtprelay with something not listed here,
please open an issue or a pull request with what you found. The checklist at
the bottom shows what to look for.

## The Major BBS v10

This is what bbs-smtprelay was designed and tested against. These notes come
from the first production deployment.

**Receiving mail (relay → BBS)**

- The BBS's SMTP server introduces itself as a **Worldgroup** SMTP server:

  ```
  220- <your BBS name> at <your domain>
  220  Worldgroup SMTP server ready at 10-DEC-26 19:16:56
  ```

- It **rejects `EHLO`** with `500 Syntax error, command not recognized` and
  only understands the older `HELO`. Postfix falls back to `HELO` by itself,
  so nothing needs configuring.
- It **rejects unknown users at `RCPT TO`** with
  `550 <user@domain>... Mailbox not found`. That means
  `VERIFY_RECIPIENTS="yes"` works: the relay refuses mail for non-existent
  users up front instead of accepting it and bouncing it later.
- It listens on port 25. Because the relay reaches it through the WireGuard
  tunnel, that port never needs to be open to the internet.

**Sending mail (BBS → relay)**

- It delivers outbound mail itself on **port 25 only**, and you can't point it
  at a smarthost or another port. A NAT rule on the router (pfSense here)
  catches the BBS's outgoing port 25 traffic and redirects it to the relay's
  BBS listener: `10.99.0.1:2525`. See [pfsense.md](pfsense.md), step 8.
- It sends **plain text only**, with no MIME headers. That's fine for
  plain-text mail.
- It sends **no `Message-ID` header**. Gmail requires one, so the relay adds
  it (`always_add_missing_headers`), and it ends in `@<MAIL_HOSTNAME>`.
- Its `Date` header uses an older format, with no weekday and a time-zone
  name instead of an offset, e.g. `11 Dec 2026 14:05:38 CDT`. The standard
  still requires receivers to accept that form, and Gmail does, so the relay
  leaves it alone.
- It uses the correct addresses: both the `From:` header and the envelope
  sender are `user@<your BBS domain>`. So `sender_canonical` needs no rules,
  and the DKIM signature lines up with the From domain for DMARC.

**Result:** sending through a generic relay with no DKIM signature, SPF
softfailed and DMARC failed, and Gmail rejected the mail. Through
bbs-smtprelay, the same message passes SPF, DKIM and DMARC, scores 10/10 on
mail-tester.com, and Gmail accepts it.

## Other packages

Not tested yet. Packages that may benefit, because they send or receive
internet mail over plain SMTP natively or through add-ons:
- Worldgroup and earlier Major BBS releases (likely to behave like v10 above)
- Synchronet, Mystic BBS, Wildcat! / Winserver, WWIV, ENiGMA½
- DOS-era boards (PCBoard, Renegade, Telegard, Maximus) with an SMTP mail
  gateway

## What to check on your BBS

These checks tell you everything the relay needs to know. Run them on the
relay once the tunnel is up:

1. **Does its SMTP server answer, and how?**
   `./scripts/test-send.sh bbs <user>@<your BBS domain>`
   Note the greeting, whether `EHLO` is accepted, and whether the message
   arrives.
2. **Does it reject unknown users at `RCPT`?**
   `./scripts/test-send.sh rcpt-check nosuchuser123@<your BBS domain>`
   If it accepts them, set `VERIFY_RECIPIENTS="no"`.
3. **What does its outbound mail look like?** Before switching outbound,
   send a message from the BBS to an address from
   [mail-tester.com](https://www.mail-tester.com) and look at the full
   headers:
   - the `From:` and `Return-Path:` addresses: if they don't use your BBS
     domain, add rules to `/etc/postfix/sender_canonical`
   - whether `Message-ID` and `Date` are present
   - MIME headers, and any 8-bit characters (ANSI art, extended ASCII)
4. **How does it send?** It either lets you set a smarthost host and port
   (point it at the relay's tunnel address and `BBS_RELAY_PORT`), or it
   delivers on its own to port 25 (redirect that with a NAT rule).

When you report a package, include the software and version, the answers to
the four checks, and anything you had to change.
