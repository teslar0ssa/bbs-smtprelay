#!/usr/bin/env bash
#
# bbs-smtprelay installer
#
# Turns a fresh Linux box into a mail relay for a legacy BBS:
#   inbound:  internet --25--> postscreen/Postfix --WireGuard--> BBS
#   outbound: BBS --plaintext over WireGuard--> Postfix + DKIM --> internet
#
# Supported: AlmaLinux / Rocky Linux / RHEL 9 and 10,
#            Debian 12 and 13, Ubuntu 22.04, 24.04 and 26.04.
#
# Usage:
#   sudo ./install.sh                     # uses ./relay.conf
#   sudo ./install.sh -c /path/relay.conf
#   ./install.sh --render-only ./render [--target el9|el10|debian]
#                                         # write all config under ./render,
#                                         # touch nothing on this system
#
# Safe to run again after editing relay.conf.

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEMPLATES="$REPO_DIR/templates"
CONFIG="$REPO_DIR/relay.conf"
ROOT=""              # filesystem prefix; empty means the real system
RENDER_ONLY=0
TARGET=""            # render-only: platform to generate for
FORCE=0

# Restart flags, set when a rendered file actually changed.
CHANGED_WG=0
CHANGED_FW=0

# ---------------------------------------------------------------------------
# Output helpers
# ---------------------------------------------------------------------------

if [[ -t 1 ]]; then
    C_BOLD=$'\e[1m'; C_GREEN=$'\e[32m'; C_YELLOW=$'\e[33m'; C_RED=$'\e[31m'; C_OFF=$'\e[0m'
else
    C_BOLD=""; C_GREEN=""; C_YELLOW=""; C_RED=""; C_OFF=""
fi

step() { printf '\n%s==> %s%s\n' "$C_BOLD" "$*" "$C_OFF"; }
info() { printf '    %s\n' "$*"; }
ok()   { printf '    %s%s%s\n' "$C_GREEN" "$*" "$C_OFF"; }
warn() { printf '    %sWARNING:%s %s\n' "$C_YELLOW" "$C_OFF" "$*" >&2; }
die()  { printf '%sERROR:%s %s\n' "$C_RED" "$C_OFF" "$*" >&2; exit 1; }

usage() {
    sed -n '3,20p' "$0" | sed 's/^# \{0,1\}//'
    cat <<'EOF'

Options:
  -c, --config FILE      config file (default: relay.conf next to this script)
      --render-only DIR  write the generated config under DIR and stop
      --target T         with --render-only: generate for el9, el10 or debian
                         (default: this machine's platform)
      --force            continue on an untested OS or SSH port mismatch
  -h, --help             show this help
EOF
}

# ---------------------------------------------------------------------------
# Arguments and config
# ---------------------------------------------------------------------------

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -c|--config)   CONFIG="${2:?--config needs a file}"; shift 2 ;;
            --render-only) ROOT="$(mkdir -p "${2:?--render-only needs a directory}" && cd "$2" && pwd)"
                           RENDER_ONLY=1; shift 2 ;;
            --target)      TARGET="${2:?--target needs el9, el10 or debian}"; shift 2 ;;
            --force)       FORCE=1; shift ;;
            -h|--help)     usage; exit 0 ;;
            *)             die "unknown option: $1 (try --help)" ;;
        esac
    done
    if [[ -n "$TARGET" && "$RENDER_ONLY" == 0 ]]; then
        die "--target only makes sense with --render-only"
    fi
}

load_config() {
    [[ -f "$CONFIG" ]] || die "config file $CONFIG not found. Copy relay.conf.example to relay.conf and edit it."
    # shellcheck source=relay.conf.example
    source "$CONFIG"

    : "${MAIL_DOMAINS:?MAIL_DOMAINS is not set}"
    : "${MAIL_HOSTNAME:?MAIL_HOSTNAME is not set}"
    : "${ADMIN_EMAIL:?ADMIN_EMAIL is not set}"
    : "${BBS_IP:?BBS_IP is not set}"
    : "${DMARC_RUA:=postmaster@${MAIL_DOMAINS%% *}}"
    : "${BBS_SMTP_PORT:=25}"
    : "${BBS_RELAY_PORT:=2525}"
    : "${WG_INTERFACE:=wg0}"
    : "${WG_LISTEN_PORT:=51820}"
    : "${WG_TUNNEL_CIDR:=10.99.0.0/30}"
    : "${WG_EDGE_IP:=10.99.0.1}"
    : "${WG_PEER_IP:=10.99.0.2}"
    : "${WG_PEER_PUBKEY:=}"
    : "${WG_PEER_ENDPOINT_IP:=}"
    : "${WG_PEER_ENDPOINT_PORT:=51820}"
    : "${DELIVERY_MODE:=direct}"
    : "${SMARTHOST_HOST:=}"
    : "${SMARTHOST_PORT:=2525}"
    : "${SMARTHOST_USER:=}"
    : "${SMARTHOST_PASS:=}"
    : "${QUEUE_LIFETIME:=30d}"
    : "${VERIFY_RECIPIENTS:=yes}"
    : "${DNSBL:=yes}"
    : "${DKIM_SELECTOR:=bbs1}"
    : "${INET_PROTOCOLS:=ipv4}"
    : "${MESSAGE_SIZE_LIMIT:=26214400}"
    : "${TLS_CERT:=}"
    : "${TLS_KEY:=}"
    : "${MANAGE_FIREWALL:=yes}"
    : "${SSH_PORT:=22}"

    PRIMARY_DOMAIN="${MAIL_DOMAINS%% *}"
    WG_PREFIX="${WG_TUNNEL_CIDR#*/}"

    local re_ip='^[0-9]{1,3}(\.[0-9]{1,3}){3}$'
    local re_port='^[0-9]{1,5}$'
    [[ "$BBS_IP" =~ $re_ip ]]        || die "BBS_IP must be an IPv4 address, got '$BBS_IP'"
    [[ "$WG_EDGE_IP" =~ $re_ip ]]    || die "WG_EDGE_IP must be an IPv4 address"
    [[ "$WG_PEER_IP" =~ $re_ip ]]    || die "WG_PEER_IP must be an IPv4 address"
    [[ "$WG_TUNNEL_CIDR" == */* ]]   || die "WG_TUNNEL_CIDR must look like 10.99.0.0/30"
    for p in BBS_SMTP_PORT BBS_RELAY_PORT WG_LISTEN_PORT SSH_PORT SMARTHOST_PORT WG_PEER_ENDPOINT_PORT; do
        [[ "${!p}" =~ $re_port ]] || die "$p must be a port number, got '${!p}'"
    done
    [[ "$BBS_RELAY_PORT" != 25 ]]    || die "BBS_RELAY_PORT cannot be 25; that port is the public MX listener"
    [[ "$MAIL_HOSTNAME" == *.* ]]    || die "MAIL_HOSTNAME must be a full hostname like mx.yourbbs.org"
    [[ "$DKIM_SELECTOR" =~ ^[a-zA-Z0-9-]+$ ]] || die "DKIM_SELECTOR may only contain letters, digits and dashes"
    if [[ -n "$WG_PEER_PUBKEY" && ! "$WG_PEER_PUBKEY" =~ ^[A-Za-z0-9+/]{42}[AEIMQUYcgkosw480]=$ ]]; then
        die "WG_PEER_PUBKEY does not look like a WireGuard public key"
    fi
    if [[ -n "$TLS_CERT" || -n "$TLS_KEY" ]] && [[ -z "$TLS_CERT" || -z "$TLS_KEY" ]]; then
        die "set both TLS_CERT and TLS_KEY, or leave both empty for a generated certificate"
    fi
    case "$DELIVERY_MODE" in
        direct) ;;
        smarthost)
            [[ -n "$SMARTHOST_HOST" && -n "$SMARTHOST_USER" && -n "$SMARTHOST_PASS" ]] \
                || die "DELIVERY_MODE=smarthost needs SMARTHOST_HOST, SMARTHOST_USER and SMARTHOST_PASS" ;;
        *) die "DELIVERY_MODE must be 'direct' or 'smarthost'" ;;
    esac
    case "$INET_PROTOCOLS" in ipv4|ipv6|all) ;; *) die "INET_PROTOCOLS must be ipv4, ipv6 or all" ;; esac
    for v in VERIFY_RECIPIENTS DNSBL MANAGE_FIREWALL; do
        case "${!v}" in yes|no) ;; *) die "$v must be 'yes' or 'no'" ;; esac
    done
}

# ---------------------------------------------------------------------------
# Platform detection
#
# Everything that differs between the Debian and Red Hat families is decided
# here, so the steps below can stay the same for both.
# ---------------------------------------------------------------------------

version_ge() { [[ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -1)" == "$2" ]]; }

detect_platform() {
    local id="" like="" ver=""
    if [[ -n "$TARGET" ]]; then
        case "$TARGET" in
            el9)    FAMILY=el;     EL_MAJOR=9;  PF_VERSION=3.5 ;;
            el10)   FAMILY=el;     EL_MAJOR=10; PF_VERSION=3.8 ;;
            debian) FAMILY=debian; EL_MAJOR="";  PF_VERSION=3.7 ;;
            *) die "--target must be el9, el10 or debian" ;;
        esac
        OS_NAME="target $TARGET"
    else
        [[ -r /etc/os-release ]] || die "cannot read /etc/os-release"
        # shellcheck disable=SC1091
        id="$(. /etc/os-release; echo "${ID:-}")"
        like="$(. /etc/os-release; echo "${ID_LIKE:-}")"
        ver="$(. /etc/os-release; echo "${VERSION_ID:-}")"
        OS_NAME="$(. /etc/os-release; echo "${PRETTY_NAME:-$id $ver}")"
        EL_MAJOR=""
        if [[ "$id" == debian || "$id" == ubuntu || " $like " == *" debian "* ]]; then
            FAMILY=debian
            SUPPORTED=0
            case "$id:$ver" in debian:12|debian:13|ubuntu:22.04|ubuntu:24.04|ubuntu:26.04) SUPPORTED=1 ;; esac
        elif [[ " $id $like " == *" rhel "* || " $like " == *" fedora "* ]]; then
            FAMILY=el
            EL_MAJOR="${ver%%.*}"
            SUPPORTED=0
            [[ "$EL_MAJOR" == 9 || "$EL_MAJOR" == 10 ]] && SUPPORTED=1
        else
            die "$OS_NAME is not a Debian- or Red Hat-family system"
        fi
        PF_VERSION=""   # read after postfix is installed
    fi

    if [[ "$FAMILY" == el ]]; then
        CA_FILE=/etc/pki/tls/certs/ca-bundle.crt
        UNBOUND_CONF=/etc/unbound/conf.d/bbs-smtprelay.conf
        NFT_MAIN=/etc/sysconfig/nftables.conf
        MAIL_LOG=/var/log/maillog
        PF_CHROOT=n
    else
        CA_FILE=/etc/ssl/certs/ca-certificates.crt
        UNBOUND_CONF=/etc/unbound/unbound.conf.d/bbs-smtprelay.conf
        NFT_MAIN=/etc/nftables.conf
        MAIL_LOG=/var/log/postfix.log
        PF_CHROOT=y
    fi
}

# Postfix-specific choices, made once Postfix is installed (or from --target).
detect_postfix() {
    if [[ -z "$PF_VERSION" ]]; then
        PF_VERSION="$(postconf -dh mail_version 2>/dev/null)" || die "postfix is not installed"
        # Match the chroot setting the distribution uses for its own services.
        PF_CHROOT="$(postconf -M smtp/inet 2>/dev/null | awk '{print $5}')"
        [[ "$PF_CHROOT" == y || "$PF_CHROOT" == n ]] || PF_CHROOT=n
        if postconf -m | grep -qx hash; then MAP_TYPE="hash"; CACHE_MAP_TYPE="btree"
        else MAP_TYPE="lmdb"; CACHE_MAP_TYPE="lmdb"; fi
    else
        if [[ "$TARGET" == el10 ]]; then MAP_TYPE="lmdb"; CACHE_MAP_TYPE="lmdb"
        else MAP_TYPE="hash"; CACHE_MAP_TYPE="btree"; fi
    fi

    # Postfix 3.6 renamed the postscreen allow/deny parameters and added
    # compatibility level 3.6. EL9 ships 3.5.
    if version_ge "$PF_VERSION" 3.6; then
        COMPAT_LEVEL=3.6
        PS_ALLOW_THRESHOLD=postscreen_dnsbl_allowlist_threshold
        PS_DENY_ACTION=postscreen_denylist_action
    else
        COMPAT_LEVEL=2
        PS_ALLOW_THRESHOLD=postscreen_dnsbl_whitelist_threshold
        PS_DENY_ACTION=postscreen_blacklist_action
    fi

    # Postfix's systemd unit: Debian runs instances (postfix@-), EL does not.
    if [[ "$FAMILY" == debian ]]; then POSTFIX_UNIT="postfix@-"; else POSTFIX_UNIT="postfix"; fi
}

# ---------------------------------------------------------------------------
# Template rendering
# ---------------------------------------------------------------------------

# Only these variables are substituted, so Postfix's own $variables survive.
# shellcheck disable=SC2016  # single quotes are intentional: envsubst wants literal ${VAR}s
TEMPLATE_VARS='${MAIL_HOSTNAME} ${PRIMARY_DOMAIN} ${MAIL_DOMAINS} ${INET_PROTOCOLS}
${WG_TUNNEL_CIDR} ${BBS_IP} ${VERIFY_RESTRICTION} ${QUEUE_LIFETIME} ${MESSAGE_SIZE_LIMIT}
${POSTSCREEN_BLOCK} ${DELIVERY_BLOCK} ${TLS_CERT} ${TLS_KEY} ${SSH_PORT} ${WG_LISTEN_PORT}
${WG_INTERFACE} ${BBS_RELAY_PORT} ${COMPAT_LEVEL} ${DISTRO_BLOCK} ${MAP_TYPE}
${CACHE_MAP_TYPE} ${CA_FILE} ${MAILLOG_BLOCK}'

build_blocks() {
    if [[ "$VERIFY_RECIPIENTS" == yes ]]; then
        VERIFY_RESTRICTION=$',\n    reject_unverified_recipient'
    else
        VERIFY_RESTRICTION=""
    fi

    local dnsbl_sites=""
    if [[ "$DNSBL" == yes ]]; then
        dnsbl_sites='zen.spamhaus.org=127.0.0.[2..11]*3 list.dnswl.org=127.0.[0..255].[1..3]*-2'
    fi
    POSTSCREEN_BLOCK="# --- postscreen: first line of defence against spam bots ---------------
# Bots that talk before the greeting are dropped; with DNSBL=yes, IPs on the
# Spamhaus ZEN blocklist are refused and DNSWL-listed senders skip the wait.
# Addresses marked reject in postscreen_access.cidr are dropped.
postscreen_access_list = permit_mynetworks, cidr:/etc/postfix/postscreen_access.cidr
${PS_DENY_ACTION} = drop
postscreen_greet_action = enforce
postscreen_dnsbl_action = enforce
postscreen_dnsbl_threshold = 3
${PS_ALLOW_THRESHOLD} = -1
postscreen_dnsbl_sites = ${dnsbl_sites}
postscreen_cache_map = ${CACHE_MAP_TYPE}:\$data_directory/postscreen_cache"

    if [[ "$DELIVERY_MODE" == smarthost ]]; then
        DELIVERY_BLOCK="# Smarthost delivery: everything not for the BBS goes to ${SMARTHOST_HOST},
# authenticated, over an encrypted connection.
relayhost = [${SMARTHOST_HOST}]:${SMARTHOST_PORT}
smtp_sasl_auth_enable = yes
smtp_sasl_password_maps = ${MAP_TYPE}:/etc/postfix/sasl_passwd
smtp_sasl_security_options = noanonymous
smtp_sasl_tls_security_options = noanonymous
smtp_tls_security_level = encrypt"
    else
        DELIVERY_BLOCK="# Direct delivery: this box talks to the recipient mail servers itself, using
# STARTTLS whenever they offer it (Gmail and the rest all do).
relayhost =
smtp_tls_security_level = may"
    fi

    if [[ "$FAMILY" == debian ]]; then
        MAILLOG_BLOCK="# One plain log file is friendlier than journalctl. Rotated by logrotate.
maillog_file = /var/log/postfix.log"
    else
        MAILLOG_BLOCK="# Logged through syslog; rsyslog writes it to /var/log/maillog."
    fi

    # Keep the distribution's own path settings (EL's main.cf lists them),
    # taken from the main.cf that existed before this installer first ran.
    local pf="$ROOT/etc/postfix" src=""
    if [[ -f "$pf/main.cf.pre-bbs-smtprelay" ]]; then
        src="$pf/main.cf.pre-bbs-smtprelay"
    elif [[ -f "$pf/main.cf" ]] && ! grep -q 'GENERATED by install.sh' "$pf/main.cf"; then
        src="$pf/main.cf"
    fi
    DISTRO_BLOCK=""
    if [[ -n "$src" ]]; then
        local kept
        kept="$(grep -E '^(queue_directory|command_directory|daemon_directory|data_directory|mail_owner|setgid_group|sendmail_path|newaliases_path|mailq_path|html_directory|manpage_directory|sample_directory|readme_directory|meta_directory|shlib_directory)[[:space:]]*=' "$src" || true)"
        if [[ -n "$kept" ]]; then
            DISTRO_BLOCK=$'\n'"# Paths kept from the distribution's original main.cf."$'\n'"$kept"$'\n'
        fi
    fi

    if [[ -z "$TLS_CERT" ]]; then
        TLS_CERT=/etc/postfix/tls/relay-cert.pem
        TLS_KEY=/etc/postfix/tls/relay-key.pem
        GENERATE_CERT=1
    else
        GENERATE_CERT=0
    fi

    export MAIL_HOSTNAME PRIMARY_DOMAIN MAIL_DOMAINS INET_PROTOCOLS WG_TUNNEL_CIDR BBS_IP \
           VERIFY_RESTRICTION QUEUE_LIFETIME MESSAGE_SIZE_LIMIT POSTSCREEN_BLOCK DELIVERY_BLOCK \
           TLS_CERT TLS_KEY SSH_PORT WG_LISTEN_PORT WG_INTERFACE BBS_RELAY_PORT COMPAT_LEVEL \
           DISTRO_BLOCK MAP_TYPE CACHE_MAP_TYPE CA_FILE MAILLOG_BLOCK
}

# put_file DEST MODE  (content on stdin)
# Writes DEST under $ROOT if the content changed. Keeps a one-time backup of
# any pre-existing file as DEST.pre-bbs-smtprelay. Returns 0 if changed.
put_file() {
    local dest="$ROOT$1" mode="$2" tmp
    tmp="$(mktemp)"
    cat >"$tmp"
    mkdir -p "$(dirname "$dest")"
    if [[ -f "$dest" ]] && cmp -s "$tmp" "$dest"; then
        rm -f "$tmp"
        return 1
    fi
    if [[ -f "$dest" && ! -f "$dest.pre-bbs-smtprelay" ]]; then
        cp -p "$dest" "$dest.pre-bbs-smtprelay"
    fi
    install -m "$mode" "$tmp" "$dest"
    rm -f "$tmp"
    info "wrote $1"
    return 0
}

# render TEMPLATE DEST MODE
render() {
    envsubst "$TEMPLATE_VARS" <"$TEMPLATES/$1" | put_file "$2" "$3"
}

# ---------------------------------------------------------------------------
# Steps
# ---------------------------------------------------------------------------

check_system() {
    step "Checking the system"
    [[ "$(id -u)" == 0 ]] || die "run as root (sudo ./install.sh)"
    if [[ "$SUPPORTED" == 1 ]]; then
        ok "$OS_NAME is supported"
    else
        [[ "$FORCE" == 1 ]] || die "$OS_NAME is untested. Use AlmaLinux/Rocky 9 or 10, Debian 12/13 or Ubuntu 22.04/24.04/26.04, or pass --force."
        warn "$OS_NAME is untested; continuing because of --force"
    fi
    command -v systemctl >/dev/null || die "systemd is required"

    if [[ "$MANAGE_FIREWALL" == yes ]] && command -v ss >/dev/null; then
        if [[ -z "$(ss -Htln "sport = :$SSH_PORT")" ]]; then
            [[ "$FORCE" == 1 ]] || die "nothing is listening on SSH_PORT=$SSH_PORT. Fix SSH_PORT in relay.conf so the firewall does not lock you out (or pass --force)."
            warn "nothing listens on SSH_PORT=$SSH_PORT; continuing because of --force"
        fi
    fi
}

install_packages() {
    step "Installing packages"
    if [[ "$FAMILY" == debian ]]; then
        export DEBIAN_FRONTEND=noninteractive
        echo "postfix postfix/main_mailer_type select No configuration" | debconf-set-selections
        echo "postfix postfix/mailname string $MAIL_HOSTNAME" | debconf-set-selections
        apt-get update -qq
        apt-get install -y -qq \
            postfix opendkim opendkim-tools wireguard-tools unbound \
            nftables swaks bind9-dnsutils libsasl2-modules openssl ca-certificates \
            gettext-base logrotate iproute2 >/dev/null
    else
        # OpenDKIM and swaks come from EPEL, which wants CRB enabled too.
        if ! rpm -q epel-release >/dev/null 2>&1; then
            dnf -y -q install epel-release \
                || die "could not install epel-release. On RHEL itself, install EPEL by hand: https://docs.fedoraproject.org/en-US/epel/"
        fi
        if command -v crb >/dev/null; then crb enable >/dev/null 2>&1 || true; fi
        local -a pkgs=(postfix opendkim opendkim-tools wireguard-tools unbound nftables
                       bind-utils cyrus-sasl-plain openssl ca-certificates gettext logrotate
                       iproute rsyslog policycoreutils-python-utils)
        # EL10 has no Berkeley DB; Postfix's LMDB maps are a separate package.
        [[ "$EL_MAJOR" -ge 10 ]] && pkgs+=(postfix-lmdb)
        dnf -y -q install "${pkgs[@]}"
        dnf -y -q install swaks >/dev/null 2>&1 \
            || warn "swaks is not available from your repositories; the test scripts need it (they will tell you)"
    fi
    ok "packages installed"
}

configure_selinux() {
    [[ "$RENDER_ONLY" == 0 ]] || return 0
    command -v selinuxenabled >/dev/null && selinuxenabled || return 0
    step "Configuring SELinux"

    # ensure_port TYPE PORT: label a TCP port so the confined service may use it.
    ensure_port() {
        local type="$1" port="$2"
        if semanage port -l | awk -v t="$type" '$1 == t' | grep -Eq "(^|[ ,])$port(,|$)"; then
            return 0
        fi
        semanage port -a -t "$type" -p tcp "$port" 2>/dev/null \
            || semanage port -m -t "$type" -p tcp "$port"
        info "labelled tcp/$port as $type"
    }

    # Postfix may listen on, and connect to, these as SMTP ports.
    local p
    for p in "$BBS_RELAY_PORT" "$BBS_SMTP_PORT"; do ensure_port smtp_port_t "$p"; done
    [[ "$DELIVERY_MODE" == smarthost ]] && ensure_port smtp_port_t "$SMARTHOST_PORT"
    # OpenDKIM listens on 8891.
    ensure_port milter_port_t 8891

    restorecon -R /etc/postfix /etc/opendkim /etc/opendkim.conf /etc/wireguard /etc/unbound 2>/dev/null || true
    ok "SELinux stays enforcing; ports and file labels set"
}

configure_postfix() {
    step "Configuring Postfix (version $PF_VERSION, $MAP_TYPE maps)"
    local pf="$ROOT/etc/postfix"

    # TLS certificate for inbound STARTTLS: self-signed unless you gave one.
    if [[ "$GENERATE_CERT" == 1 && ! -f "$ROOT$TLS_KEY" ]]; then
        mkdir -p "$ROOT/etc/postfix/tls"
        chmod 0755 "$ROOT/etc/postfix/tls"
        openssl req -x509 -newkey rsa:2048 -sha256 -nodes -days 3650 \
            -subj "/CN=$MAIL_HOSTNAME" -addext "subjectAltName=DNS:$MAIL_HOSTNAME" \
            -keyout "$ROOT$TLS_KEY" -out "$ROOT$TLS_CERT" 2>/dev/null
        chmod 0600 "$ROOT$TLS_KEY"
        chmod 0644 "$ROOT$TLS_CERT"
        info "generated a self-signed TLS certificate for $MAIL_HOSTNAME"
    fi

    # main.cf is fully generated.
    render postfix/main.cf /etc/postfix/main.cf 0644 || true

    # master.cf: start from the distribution's file and adjust it with
    # postconf, so nothing else in it is disturbed.
    if [[ ! -f "$pf/master.cf" ]]; then
        [[ -f /etc/postfix/master.cf ]] || die "no master.cf to start from; is postfix installed?"
        cp /etc/postfix/master.cf "$pf/master.cf"
    fi
    local -a pc=(postconf -c "$pf")
    local c="$PF_CHROOT"

    # Port 25: postscreen in front of smtpd.
    "${pc[@]}" -M "smtp/inet=smtp inet n - $c - 1 postscreen"
    "${pc[@]}" -M "smtpd/pass=smtpd pass - - $c - - smtpd"
    "${pc[@]}" -M "dnsblog/unix=dnsblog unix - - $c - 0 dnsblog"
    "${pc[@]}" -M "tlsproxy/unix=tlsproxy unix - - $c - 0 tlsproxy"

    # Remove a BBS listener left over from a previous BBS_RELAY_PORT.
    local old
    while read -r old; do
        if [[ -n "$old" && "$old" != "$BBS_RELAY_PORT/inet" ]]; then
            "${pc[@]}" -MX "$old"
            info "removed old BBS listener $old"
        fi
    done < <("${pc[@]}" -P 2>/dev/null \
             | awk '$0 ~ /\/syslog_name = postfix\/bbs$/ {split($1, a, "/"); print a[1] "/" a[2]}')

    # The BBS listener: plaintext, no auth, mynetworks only, DKIM-signed.
    local svc="$BBS_RELAY_PORT/inet"
    "${pc[@]}" -M "$svc=$BBS_RELAY_PORT inet n - $c - - smtpd"
    local p
    for p in \
        syslog_name=postfix/bbs \
        smtpd_tls_security_level=none \
        smtpd_sasl_auth_enable=no \
        smtpd_helo_required=no \
        smtpd_client_restrictions=permit_mynetworks,reject \
        smtpd_relay_restrictions=permit_mynetworks,reject \
        smtpd_recipient_restrictions=permit_mynetworks,reject \
        smtpd_milters=inet:127.0.0.1:8891
    do
        "${pc[@]}" -P "$svc/$p"
    done

    # Delivery to the BBS: plain SMTP, never TLS or SASL, whatever the
    # smarthost settings say.
    "${pc[@]}" -M "tobbs/unix=tobbs unix - - $c - - smtp"
    for p in \
        syslog_name=postfix/tobbs \
        smtp_tls_security_level=none \
        smtp_sasl_auth_enable=no
    do
        "${pc[@]}" -P "tobbs/unix/$p"
    done

    # transport: every BBS domain goes through the tunnel to the BBS.
    local d
    {
        echo "# GENERATED by install.sh: mail for these domains goes to the BBS."
        for d in $MAIL_DOMAINS; do
            printf '%s\ttobbs:[%s]:%s\n' "$d" "$BBS_IP" "$BBS_SMTP_PORT"
        done
    } | put_file /etc/postfix/transport 0644 || true
    postmap "$MAP_TYPE:$pf/transport"

    # Files created once, then left to the user.
    if [[ ! -f "$pf/sender_canonical" ]]; then
        put_file /etc/postfix/sender_canonical 0644 <"$TEMPLATES/postfix/sender_canonical" || true
    fi
    if [[ ! -f "$pf/postscreen_access.cidr" ]]; then
        put_file /etc/postfix/postscreen_access.cidr 0644 <"$TEMPLATES/postfix/postscreen_access.cidr" || true
    fi

    # Smarthost credentials.
    rm -f "$pf"/sasl_passwd.db "$pf"/sasl_passwd.lmdb
    if [[ "$DELIVERY_MODE" == smarthost ]]; then
        printf '[%s]:%s %s:%s\n' "$SMARTHOST_HOST" "$SMARTHOST_PORT" "$SMARTHOST_USER" "$SMARTHOST_PASS" \
            | put_file /etc/postfix/sasl_passwd 0600 || true
        postmap "$MAP_TYPE:$pf/sasl_passwd"
        chmod 0600 "$pf"/sasl_passwd.*
    else
        rm -f "$pf/sasl_passwd"
    fi

    # Aliases: mail for root/postmaster on this box goes to ADMIN_EMAIL.
    local aliases="$ROOT/etc/aliases"
    mkdir -p "$(dirname "$aliases")"
    {
        [[ -f "$aliases" ]] && grep -Ev '^(root|postmaster):' "$aliases" || echo "# See man 5 aliases"
        echo "postmaster: root"
        echo "root: $ADMIN_EMAIL"
    } >"$aliases.new"
    mv "$aliases.new" "$aliases"
    postalias "$MAP_TYPE:$aliases"

    # Warnings from postconf usually mean a typo somewhere.
    local warnings
    warnings="$("${pc[@]}" -n 2>&1 >/dev/null | grep -v 'disabling IPv6' || true)"
    [[ -z "$warnings" ]] || warn "postconf reported: $warnings"
    ok "Postfix configured"
}

configure_opendkim() {
    step "Configuring OpenDKIM"
    render opendkim/opendkim.conf /etc/opendkim.conf 0644 || true

    local d keydir
    {
        echo "# GENERATED by install.sh"
        for d in $MAIL_DOMAINS; do
            printf '%s._domainkey.%s %s:%s:/etc/opendkim/keys/%s/%s.private\n' \
                "$DKIM_SELECTOR" "$d" "$d" "$DKIM_SELECTOR" "$d" "$DKIM_SELECTOR"
        done
    } | put_file /etc/opendkim/KeyTable 0644 || true

    {
        echo "# GENERATED by install.sh"
        for d in $MAIL_DOMAINS; do
            printf '*@%s %s._domainkey.%s\n' "$d" "$DKIM_SELECTOR" "$d"
            printf '*@*.%s %s._domainkey.%s\n' "$d" "$DKIM_SELECTOR" "$d"
        done
    } | put_file /etc/opendkim/SigningTable 0644 || true

    printf '# GENERATED by install.sh\n127.0.0.1\n::1\n%s\n%s\n' "$WG_TUNNEL_CIDR" "$BBS_IP" \
        | put_file /etc/opendkim/TrustedHosts 0644 || true

    for d in $MAIL_DOMAINS; do
        keydir="$ROOT/etc/opendkim/keys/$d"
        if [[ ! -f "$keydir/$DKIM_SELECTOR.private" ]]; then
            mkdir -p "$keydir"
            opendkim-genkey -b 2048 -r -s "$DKIM_SELECTOR" -d "$d" -D "$keydir"
            info "generated DKIM key $DKIM_SELECTOR for $d"
        fi
        # Early versions of this installer asked opendkim-genkey for
        # "h=rsa-sha256", which is not a valid DKIM hash name (it should be
        # "sha256"). Fix the published-record file; the key itself is fine.
        if grep -q 'h=rsa-sha256' "$keydir/$DKIM_SELECTOR.txt" 2>/dev/null; then
            sed -i 's/h=rsa-sha256/h=sha256/' "$keydir/$DKIM_SELECTOR.txt"
            warn "corrected the DKIM DNS record for $d (h=rsa-sha256 -> h=sha256). Republish it: ./scripts/dns-records.sh"
        fi
        chmod 0700 "$keydir"
        chmod 0600 "$keydir/$DKIM_SELECTOR.private"
    done
    if [[ "$RENDER_ONLY" == 0 ]]; then
        chown -R opendkim:opendkim /etc/opendkim/keys
        # EL's opendkim service reads extra options from here; a socket set
        # there would override ours.
        if [[ -f /etc/sysconfig/opendkim ]] && grep -Eq '^[^#]*-p[[:space:]]' /etc/sysconfig/opendkim; then
            warn "/etc/sysconfig/opendkim sets a socket with -p; remove it so OpenDKIM listens on 127.0.0.1:8891"
        fi
    fi
    ok "OpenDKIM configured"
}

configure_wireguard() {
    step "Configuring WireGuard ($WG_INTERFACE)"
    local wgdir="$ROOT/etc/wireguard"
    mkdir -p "$wgdir"
    chmod 0700 "$wgdir"
    if [[ ! -f "$wgdir/$WG_INTERFACE.key" ]]; then
        (umask 077; wg genkey >"$wgdir/$WG_INTERFACE.key")
        info "generated WireGuard key"
    fi
    wg pubkey <"$wgdir/$WG_INTERFACE.key" >"$wgdir/$WG_INTERFACE.pub"
    WG_EDGE_PUBKEY="$(cat "$wgdir/$WG_INTERFACE.pub")"

    {
        echo "# GENERATED by install.sh: edit relay.conf and re-run instead."
        echo "[Interface]"
        echo "Address = $WG_EDGE_IP/$WG_PREFIX"
        echo "ListenPort = $WG_LISTEN_PORT"
        echo "PostUp = wg set %i private-key /etc/wireguard/%i.key"
        if [[ -n "$WG_PEER_PUBKEY" ]]; then
            echo
            echo "[Peer]"
            echo "# pfSense (or other WireGuard peer) at the BBS site"
            echo "PublicKey = $WG_PEER_PUBKEY"
            echo "AllowedIPs = $WG_PEER_IP/32, $BBS_IP/32"
            [[ -z "$WG_PEER_ENDPOINT_IP" ]] || echo "Endpoint = $WG_PEER_ENDPOINT_IP:$WG_PEER_ENDPOINT_PORT"
            echo "PersistentKeepalive = 25"
        fi
    } | put_file "/etc/wireguard/$WG_INTERFACE.conf" 0600 && CHANGED_WG=1

    if [[ -z "$WG_PEER_PUBKEY" ]]; then
        warn "WG_PEER_PUBKEY is empty: the tunnel has no peer yet. Set up pfSense, put its public key in relay.conf and run install.sh again."
    fi
    ok "WireGuard configured"
}

configure_unbound() {
    step "Configuring local DNS resolver (unbound)"
    render unbound/bbs-smtprelay.conf "$UNBOUND_CONF" 0644 || true

    if [[ "$RENDER_ONLY" == 1 ]]; then return 0; fi
    systemctl enable --quiet unbound
    systemctl restart unbound

    # Point the system resolver at unbound.
    if systemctl is-active --quiet systemd-resolved; then
        printf '# GENERATED by install.sh: resolve through the local unbound.\n[Resolve]\nDNS=127.0.0.1\nDomains=~.\n' \
            | put_file /etc/systemd/resolved.conf.d/bbs-smtprelay.conf 0644 \
            && systemctl restart systemd-resolved
        info "systemd-resolved now forwards to unbound"
    else
        if systemctl is-active --quiet NetworkManager; then
            # Stop NetworkManager from rewriting /etc/resolv.conf.
            printf '# GENERATED by install.sh: resolv.conf points at the local unbound.\n[main]\ndns=none\n' \
                | put_file /etc/NetworkManager/conf.d/90-bbs-smtprelay.conf 0644 \
                && systemctl reload NetworkManager
        fi
        if [[ -L /etc/resolv.conf ]]; then
            warn "/etc/resolv.conf is a symlink managed by something else; point it at 127.0.0.1 yourself"
        else
            printf '# GENERATED by install.sh: local unbound resolver.\nnameserver 127.0.0.1\noptions edns0 trust-ad\n' \
                | put_file /etc/resolv.conf 0644 || true
            info "/etc/resolv.conf points at unbound (if it reverts after a reboot, see docs/install.md)"
        fi
    fi
    if dig +short +time=3 +tries=1 @127.0.0.1 gmail.com MX >/dev/null 2>&1; then
        ok "unbound is resolving"
    else
        warn "unbound did not answer a test query; check: systemctl status unbound"
    fi
}

configure_firewall() {
    step "Configuring the firewall"
    if [[ "$MANAGE_FIREWALL" != yes ]]; then
        warn "MANAGE_FIREWALL=no: make sure port $BBS_RELAY_PORT is NOT reachable from the internet"
        rm -f "$ROOT/etc/nftables.d/bbs-smtprelay.nft"
        return 0
    fi

    if [[ "$RENDER_ONLY" == 0 ]] && systemctl is-active --quiet firewalld; then
        configure_firewalld
    else
        configure_nftables
    fi
}

# firewalld (the default on AlmaLinux/Rocky): open SSH, SMTP and WireGuard in
# the default zone; put the tunnel in its own zone that only allows the BBS port.
configure_firewalld() {
    local zone p fc=(firewall-cmd --permanent -q)
    zone="$(firewall-cmd --get-default-zone)"
    "${fc[@]}" --zone="$zone" --add-service=smtp
    "${fc[@]}" --zone="$zone" --add-port="$WG_LISTEN_PORT/udp"
    if [[ "$SSH_PORT" == 22 ]]; then
        "${fc[@]}" --zone="$zone" --add-service=ssh
    else
        "${fc[@]}" --zone="$zone" --add-port="$SSH_PORT/tcp"
    fi

    if ! firewall-cmd --permanent --get-zones | tr ' ' '\n' | grep -qx bbs-tunnel; then
        "${fc[@]}" --new-zone=bbs-tunnel
    fi
    for p in $(firewall-cmd --permanent --zone=bbs-tunnel --list-ports); do
        [[ "$p" == "$BBS_RELAY_PORT/tcp" ]] || "${fc[@]}" --zone=bbs-tunnel --remove-port="$p"
    done
    "${fc[@]}" --zone=bbs-tunnel --add-port="$BBS_RELAY_PORT/tcp"
    "${fc[@]}" --zone=bbs-tunnel --change-interface="$WG_INTERFACE"
    firewall-cmd -q --reload
    ok "firewalld: zone '$zone' allows ssh, smtp and udp/$WG_LISTEN_PORT; zone 'bbs-tunnel' ($WG_INTERFACE) allows tcp/$BBS_RELAY_PORT"
}

configure_nftables() {
    render nftables/bbs-smtprelay.nft /etc/nftables.d/bbs-smtprelay.nft 0644 && CHANGED_FW=1

    local main="$ROOT$NFT_MAIN"
    if [[ ! -f "$main" ]]; then
        printf '#!/usr/sbin/nft -f\n\nflush ruleset\n' | put_file "$NFT_MAIN" 0755 || true
    fi
    if ! grep -q 'include "/etc/nftables.d/\*.nft"' "$main"; then
        printf '\n# Added by bbs-smtprelay\ninclude "/etc/nftables.d/*.nft"\n' >>"$main"
        info "added nftables.d include to $NFT_MAIN"
        CHANGED_FW=1
    fi

    if [[ "$RENDER_ONLY" == 1 ]]; then return 0; fi
    if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q 'Status: active'; then
        warn "ufw is active too. Both firewalls apply, so only ports allowed by BOTH get through."
    fi
    nft -c -f "$NFT_MAIN" || die "nftables rejected the generated rules; nothing was applied"
    systemctl enable --quiet nftables
    if [[ "$CHANGED_FW" == 1 ]]; then
        nft -f "$NFT_MAIN"
        info "firewall rules loaded"
    fi
    ok "nftables allows: tcp/$SSH_PORT (ssh), tcp/25 (smtp), udp/$WG_LISTEN_PORT (wireguard), tcp/$BBS_RELAY_PORT on $WG_INTERFACE only"
}

configure_misc() {
    step "Logging and service ordering"
    if [[ "$FAMILY" == debian ]]; then
        render logrotate/bbs-smtprelay /etc/logrotate.d/bbs-smtprelay 0644 || true
        if [[ "$RENDER_ONLY" == 0 ]]; then
            touch /var/log/postfix.log
            chmod 0640 /var/log/postfix.log
        fi
    elif [[ "$RENDER_ONLY" == 0 ]]; then
        systemctl enable --now --quiet rsyslog
    fi
    render systemd/postfix-after-wireguard.conf \
        "/etc/systemd/system/$POSTFIX_UNIT.service.d/bbs-smtprelay.conf" 0644 || true
    ok "mail log: $MAIL_LOG"
}

start_services() {
    step "Starting services"
    systemctl daemon-reload

    systemctl enable --quiet opendkim
    systemctl restart opendkim

    systemctl enable --quiet "wg-quick@$WG_INTERFACE"
    if [[ "$CHANGED_WG" == 1 ]] || ! systemctl is-active --quiet "wg-quick@$WG_INTERFACE"; then
        systemctl restart "wg-quick@$WG_INTERFACE"
    fi

    # "postfix check" creates any missing queue and data directories. On EL
    # they can be created here for the first time, from this (unconfined)
    # shell, which gives them the wrong SELinux label and stops Postfix from
    # starting. Restore the policy's labels before starting it.
    postfix check
    if command -v selinuxenabled >/dev/null && selinuxenabled; then
        restorecon -R /var/spool/postfix /var/lib/postfix /etc/postfix /etc/aliases* \
            /etc/opendkim /etc/opendkim.conf 2>/dev/null || true
        [[ -e /var/log/maillog ]] && restorecon /var/log/maillog
    fi
    systemctl enable --quiet postfix
    systemctl restart postfix

    local s failed=0
    for s in unbound opendkim "wg-quick@$WG_INTERFACE" "$POSTFIX_UNIT"; do
        if systemctl is-active --quiet "$s"; then ok "$s is running"; else warn "$s is NOT running (systemctl status $s)"; failed=1; fi
    done
    if [[ "$failed" == 1 ]]; then
        warn "some services failed; see above"
        if command -v selinuxenabled >/dev/null && selinuxenabled; then
            warn "SELinux is enforcing; check for denials with: ausearch -m avc -ts recent"
        fi
    fi
}

summary() {
    step "Summary"
    if [[ "$RENDER_ONLY" == 1 ]]; then
        ok "Configuration for $OS_NAME rendered under $ROOT (nothing on this system was changed)."
        return 0
    fi

    cat <<EOF

    ${C_BOLD}1. WireGuard: values for pfSense${C_OFF}
       This relay's public key : $WG_EDGE_PUBKEY
       Endpoint                : <this server's public IP>:$WG_LISTEN_PORT
       Allowed IPs (on pfSense): $WG_EDGE_IP/32
       pfSense tunnel address  : $WG_PEER_IP/$WG_PREFIX
       Full walkthrough: docs/pfsense.md

    ${C_BOLD}2. pfSense NAT rule for outbound mail${C_OFF}
       Redirect the BBS's outgoing SMTP to $WG_EDGE_IP port $BBS_RELAY_PORT.

    ${C_BOLD}3. DNS records to publish${C_OFF}
       Run:  ./scripts/dns-records.sh
       Then: ./scripts/dns-records.sh --check

    ${C_BOLD}4. Test${C_OFF}
       ./scripts/preflight.sh       (port 25, reverse DNS)
       ./scripts/test-send.sh ...   (see docs/testing.md)

    Mail log: $MAIL_LOG
EOF
    if [[ -z "$WG_PEER_PUBKEY" ]]; then
        printf '\n    %sNext:%s set up pfSense, paste its public key into WG_PEER_PUBKEY in relay.conf, and run install.sh again.\n' "$C_YELLOW" "$C_OFF"
    fi
}

main() {
    parse_args "$@"
    load_config
    detect_platform
    if [[ "$RENDER_ONLY" == 0 ]]; then
        check_system
        install_packages
    else
        step "Render-only mode: writing config for $OS_NAME under $ROOT"
        for t in postconf postmap postalias opendkim-genkey wg envsubst openssl; do
            command -v "$t" >/dev/null || die "--render-only still needs '$t' installed (postfix, opendkim-tools, wireguard-tools, gettext, openssl)"
        done
    fi
    detect_postfix
    build_blocks
    configure_postfix
    configure_opendkim
    configure_wireguard
    configure_unbound
    configure_firewall
    configure_misc
    configure_selinux
    if [[ "$RENDER_ONLY" == 0 ]]; then
        start_services
    fi
    summary
}

main "$@"
