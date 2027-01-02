#!/bin/bash
set -eE

REPO_URL="https://github.com/w3struk/serv.git"
INSTALL_DIR="${SERV_INSTALL_DIR:-/opt/serv}"

# ─── Self-loading bootstrap ──────────────────────────────
LAUNCH_DIR="$(cd "$(dirname "$0")" && pwd -P 2>/dev/null || echo "/dev/null")"
if [ ! -f "$LAUNCH_DIR/docker-compose.yml" ]; then
    [ "$EUID" -ne 0 ] && { echo "[ERROR] Run as root"; exit 1; }

    if ! command -v git &>/dev/null; then
        echo "Installing git..."
        if command -v apt-get &>/dev/null; then
            apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq git
        elif command -v dnf &>/dev/null; then
            dnf install -y git
        elif command -v yum &>/dev/null; then
            yum install -y git
        elif command -v apk &>/dev/null; then
            apk add --no-cache git
        else
            echo "[ERROR] git is required. Install git manually and re-run."
            exit 1
        fi
    fi

    if [ -d "$INSTALL_DIR/.git" ]; then
        cd "$INSTALL_DIR" && git fetch origin main && git reset --hard origin/main
    elif [ -d "$INSTALL_DIR" ]; then
        echo "[ERROR] $INSTALL_DIR exists but is not a git repository. Remove it first."
        exit 1
    else
        mkdir -p "$(dirname "$INSTALL_DIR")"
        git clone --depth 1 --branch main "$REPO_URL" "$INSTALL_DIR"
    fi

    exec "$INSTALL_DIR/setup.sh" "$@"
fi

# ─── Normal startup ──────────────────────────────────────
if [ "$EUID" -ne 0 ]; then
    echo -e "\033[0;31m[ERROR]\033[0m Run as root"
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd -P)"
SERVER_DIR="$SCRIPT_DIR"
XUI_DB_DIR="$SERVER_DIR/3x-ui/db"
XUI_DB_PATH="$XUI_DB_DIR/x-ui.db"
LAMPAC_CONF_DIR="$SERVER_DIR/lampac/config"
LAMPAC_BACKUP_DIR=""
LAMPAC_ROLLBACK_ARMED=false
LAMPAC_WAS_RUNNING=false
LAMPAC_STATE="FRESH"

# Colors
R="\033[0;31m"
G="\033[0;32m"
Y="\033[0;33m"
C="\033[0;36m"
B="\033[1m"
N="\033[0m"

# Read a single settings value from the x-ui SQLite DB, with a fallback.
xui_db_value() {
    local key="$1" fallback="$2" out
    if [ ! -f "$XUI_DB_PATH" ]; then
        printf '%s' "$fallback"
        return 0
    fi
    if out=$(sqlite3 "$XUI_DB_PATH" "SELECT value FROM settings WHERE key='$key' LIMIT 1;" 2>&1); then
        if [ -n "$out" ]; then printf '%s' "$out"; else printf '%s' "$fallback"; fi
        return 0
    fi
    echo -e "${Y}[WARN]${N} Cannot read x-ui DB ($XUI_DB_PATH): $out" >&2
    echo -e "       Run as root; upstream stores it owner-only (0700 dir / 0600 files)." >&2
    printf '%s' "$fallback"
}

API_PREFIX=""
VLESS_FLOW="xtls-rprx-vision"
VLESS_CLIENT_ENCRYPTION=""
VLESS_SERVER_DECRYPTION="none"

ensure_jq() {
    if command -v jq >/dev/null 2>&1; then
        return 0
    fi

    echo -e "${Y}jq not found. Installing jq...${N}"
    local installed=false
    if command -v apt-get >/dev/null 2>&1; then
        if apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y jq; then
            installed=true
        fi
    elif command -v dnf >/dev/null 2>&1; then
        if dnf install -y jq; then
            installed=true
        fi
    elif command -v yum >/dev/null 2>&1; then
        if yum install -y jq; then
            installed=true
        fi
    elif command -v apk >/dev/null 2>&1; then
        if apk add --no-cache jq; then
            installed=true
        fi
    else
        echo -e "${R}[ERROR]${N} jq is required, but no supported package manager was found. Install jq manually and rerun this script."
        exit 1
    fi

    if [ "$installed" != "true" ] || ! command -v jq >/dev/null 2>&1; then
        echo -e "${R}[ERROR]${N} jq installation failed. Install jq manually and rerun this script."
        exit 1
    fi
}

persist_firewall() {
    # Save the just-applied iptables rules so they survive a reboot.
    # Mechanism differs per distro family. Best-effort: failure warns but
    # does not abort (live rules already work until reboot).
    if command -v apt-get >/dev/null 2>&1; then
        # Debian/Ubuntu: iptables-persistent -> netfilter-persistent service.
        # Preseed autosave=false so install is non-interactive and does NOT
        # capture whatever rules happen to be loaded right now.
        printf 'iptables-persistent iptables-persistent/autosave_v4 boolean false\niptables-persistent iptables-persistent/autosave_v6 boolean false\n' \
            | debconf-set-selections 2>/dev/null || true
        if DEBIAN_FRONTEND=noninteractive apt-get install -y -qq iptables-persistent; then
            mkdir -p /etc/iptables
            local v4_saved=false v6_saved=true
            if iptables-save > /etc/iptables/rules.v4 2>/dev/null; then
                v4_saved=true
            else
                echo -e "  ${Y}Warning:${N} iptables-persistent installed but IPv4 rules save failed."
            fi
            if [ "${IPV6_FIREWALL_CONFIGURED:-false}" = "true" ]; then
                if ip6tables-save > /etc/iptables/rules.v6 2>/dev/null; then
                    v6_saved=true
                else
                    v6_saved=false
                    echo -e "  ${Y}Warning:${N} IPv6 rules save failed."
                fi
            fi
            if [ "$v4_saved" = "true" ] && [ "$v6_saved" = "true" ]; then
                if command -v systemctl >/dev/null 2>&1 && systemctl enable netfilter-persistent >/dev/null 2>&1; then
                    if [ "${IPV6_FIREWALL_CONFIGURED:-false}" = "true" ]; then
                        echo -e "  ${G}Firewall rules persisted (IPv4 and IPv6, netfilter-persistent)${N}"
                    else
                        echo -e "  ${G}Firewall rules persisted (IPv4, netfilter-persistent)${N}"
                    fi
                else
                    echo -e "  ${Y}Warning:${N} Rules were saved but boot service could not be enabled; rules may not survive reboot."
                fi
            fi
        else
            echo -e "  ${Y}Warning:${N} Could not install iptables-persistent; rules will not survive reboot."
        fi
    elif command -v dnf >/dev/null 2>&1 || command -v yum >/dev/null 2>&1; then
        local pm_install_ok=false
        if command -v dnf >/dev/null 2>&1; then
            dnf install -y iptables-services && pm_install_ok=true
        else
            yum install -y iptables-services && pm_install_ok=true
        fi
        if [ "$pm_install_ok" = "true" ]; then
            if iptables-save > /etc/sysconfig/iptables 2>/dev/null; then
                if command -v systemctl >/dev/null 2>&1 && systemctl enable iptables >/dev/null 2>&1; then
                    echo -e "  ${G}Firewall rules persisted (iptables service)${N}"
                else
                    echo -e "  ${Y}Warning:${N} Rules saved to /etc/sysconfig/iptables but boot service could not be enabled; rules may not survive reboot."
                fi
            else
                echo -e "  ${Y}Warning:${N} iptables-services installed but rules save failed."
            fi
        else
            echo -e "  ${Y}Warning:${N} Could not install iptables-services; rules will not survive reboot."
        fi
    elif command -v apk >/dev/null 2>&1; then
        # Alpine: OpenRC iptables service loads /etc/iptables/rules-save at boot
        apk add --no-cache iptables >/dev/null || true
        if [ -f /etc/conf.d/iptables ]; then
            sed -i 's/SAVE_ON_STOP="yes"/SAVE_ON_STOP="no"/' /etc/conf.d/iptables || true
        fi
        mkdir -p /etc/iptables
        if iptables-save > /etc/iptables/rules-save 2>/dev/null; then
            if rc-update add iptables boot >/dev/null 2>&1; then
                echo -e "  ${G}Firewall rules persisted (OpenRC iptables)${N}"
            else
                echo -e "  ${Y}Warning:${N} Rules saved to /etc/iptables/rules-save but boot service could not be enabled; rules may not survive reboot."
            fi
        else
            echo -e "  ${Y}Warning:${N} Rules save failed; rules will not survive reboot."
        fi
    else
        echo -e "  ${Y}Warning:${N} Unknown distro — cannot persist firewall rules. Run iptables-save manually."
    fi
}

# Enable BBR with fq and verify it in the running kernel, not just on disk.
# On Debian 13 (systemd-sysctl) /etc/sysctl.conf is not applied at boot when
# drop-ins are used — only /etc/sysctl.d/*.conf is — and tcp_bbr stays unloaded
# until modprobe/modules-load pulls it in, so setting the sysctl alone fails.
ensure_bbr() {
    local sysctl_file="${SERV_BBR_SYSCTL_FILE:-/etc/sysctl.d/99-serv-bbr.conf}"
    local modules_file="${SERV_BBR_MODULES_FILE:-/etc/modules-load.d/serv-bbr.conf}"

    if command -v modprobe >/dev/null 2>&1; then
        modprobe tcp_bbr >/dev/null 2>&1 || true
    fi

    local avail
    avail=$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null || true)
    if [[ " $avail " != *" bbr "* ]]; then
        echo -e "${R}[ERROR]${N} Kernel does not provide BBR (tcp_available_congestion_control: ${avail:-unknown})" >&2
        return 1
    fi

    mkdir -p "$(dirname "$sysctl_file")" "$(dirname "$modules_file")"
    if [ ! -f "$modules_file" ] || ! grep -qx 'tcp_bbr' "$modules_file" 2>/dev/null; then
        printf 'tcp_bbr\n' > "$modules_file"
    fi

    cat > "$sysctl_file" <<'EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF

    sysctl -w net.core.default_qdisc=fq >/dev/null 2>&1 || {
        echo -e "${R}[ERROR]${N} Failed to apply net.core.default_qdisc=fq" >&2
        return 1
    }
    sysctl -w net.ipv4.tcp_congestion_control=bbr >/dev/null 2>&1 || {
        echo -e "${R}[ERROR]${N} Failed to apply net.ipv4.tcp_congestion_control=bbr" >&2
        return 1
    }

    local cc qdisc
    cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true)
    qdisc=$(sysctl -n net.core.default_qdisc 2>/dev/null || true)
    if [ "$cc" != "bbr" ] || [ "$qdisc" != "fq" ]; then
        echo -e "${R}[ERROR]${N} BBR verification failed (congestion_control=${cc:-unknown}, qdisc=${qdisc:-unknown})" >&2
        return 1
    fi

    if [ "$sysctl_file" = "/etc/sysctl.d/99-serv-bbr.conf" ] && [ -f /etc/sysctl.conf ]; then
        if grep -Eq '^[[:space:]]*net\.ipv4\.tcp_congestion_control[[:space:]]*=[[:space:]]*[^#[:space:]]+' /etc/sysctl.conf \
            && ! grep -Eq '^[[:space:]]*net\.ipv4\.tcp_congestion_control[[:space:]]*=[[:space:]]*bbr[[:space:]]*$' /etc/sysctl.conf; then
            echo -e "${Y}Warning:${N} /etc/sysctl.conf sets a different tcp_congestion_control (it applies only on sysctl -p / sysctl --system)." >&2
        fi
    fi

    echo -e "  ${G}[OK]${N} BBR active (tcp_congestion_control=bbr, default_qdisc=fq; persisted in $sysctl_file and $modules_file)"
    return 0
}

jq_success() {
    jq -e '.success == true' >/dev/null 2>&1
}

jq_all_success() {
    jq -s -e 'length > 0 and all(.[]; .success == true)' >/dev/null 2>&1
}

# A bind-mount source that does not exist is created by Docker as a directory.
# That silently breaks init.conf/users.json/passwd, so reject it up front.
ensure_regular_file() {
    local path="$1" name="${2:-$1}"
    if [ -d "$path" ]; then
        echo -e "${R}[ERROR]${N} $name is a directory: $path" >&2
        echo "Docker creates a directory when a bind-mount source is missing. Remove it and rerun." >&2
        return 1
    fi
    return 0
}

lampac_read() {
    local filter="$1"
    [ -f "$LAMPAC_CONF_DIR/init.conf" ] || return 0
    jq -r "$filter // empty" "$LAMPAC_CONF_DIR/init.conf" 2>/dev/null || true
}

lampac_matches() {
    local filter="$1"
    [ -f "$LAMPAC_CONF_DIR/init.conf" ] || return 1
    jq -e "$filter" "$LAMPAC_CONF_DIR/init.conf" >/dev/null 2>&1
}

lampac_detect_state() {
    if [ ! -f "$LAMPAC_CONF_DIR/init.conf" ]; then
        echo "FRESH"
        return 0
    fi
    if ! jq -e . "$LAMPAC_CONF_DIR/init.conf" >/dev/null 2>&1; then
        echo "UNCONFIGURED"
        return 0
    fi
    if lampac_matches '(.TelegramAuth != null) or (.TelegramAuthBot != null) or ((.LampaWeb.telegramAuthGate.enabled // false) == true)'; then
        echo "LEGACY"
        return 0
    fi
    if lampac_matches '(.QRAuthBot.enable // false) == true and ((.QRAuthBot.admin_ids // []) | type == "array") and (((.QRAuthBot.admin_ids // []) | length) > 0)'; then
        echo "QRAUTH"
        return 0
    fi
    echo "UNCONFIGURED"
}

# Restore the pre-migration state if anything fails after lampac is stopped.
lampac_rollback() {
    local rc=$?
    set +e
    trap - ERR
    cd "$SERVER_DIR" 2>/dev/null || true

    if [ "$LAMPAC_ROLLBACK_ARMED" != "true" ]; then
        exit "$rc"
    fi

    echo -e "${R}[ERROR]${N} Lampac update failed; restoring the previous state..."

    if [ -n "$LAMPAC_BACKUP_DIR" ] && [ -d "$LAMPAC_BACKUP_DIR" ]; then
        for f in init.conf passwd users.json; do
            [ -f "$LAMPAC_BACKUP_DIR/$f" ] && cp -a "$LAMPAC_BACKUP_DIR/$f" "$LAMPAC_CONF_DIR/$f"
        done
        if [ -f "$LAMPAC_BACKUP_DIR/Caddyfile" ]; then
            cp -a "$LAMPAC_BACKUP_DIR/Caddyfile" "$SERVER_DIR/Caddyfile"
            docker compose up -d --force-recreate caddy >/dev/null 2>&1 || true
        fi
        if [ -d "$LAMPAC_BACKUP_DIR/database" ]; then
            rm -rf "$SERVER_DIR/lampac/database"
            cp -a "$LAMPAC_BACKUP_DIR/database" "$SERVER_DIR/lampac/database"
        fi
        rm -f "$LAMPAC_CONF_DIR"/*.tmp
        if [ -f "$LAMPAC_BACKUP_DIR/current.conf" ] && docker ps --format '{{.Names}}' | grep -qx lampac; then
            docker cp "$LAMPAC_BACKUP_DIR/current.conf" lampac:/lampac/current.conf >/dev/null 2>&1 || true
        fi
    fi

    if [ "$LAMPAC_WAS_RUNNING" = "true" ] && docker image inspect lampac-fork:7307e6c >/dev/null 2>&1; then
        docker rm -f lampac >/dev/null 2>&1 || true
        docker run -d --name lampac --restart unless-stopped --network host \
            --shm-size 1024m --security-opt no-new-privileges:true \
            -v "$SERVER_DIR/lampac/config/init.conf:/lampac/init.conf" \
            -v "$SERVER_DIR/lampac/config/passwd:/lampac/passwd" \
            -v "$SERVER_DIR/lampac/config/users.json:/lampac/users.json" \
            -v "$SERVER_DIR/lampac/database:/lampac/database" \
            -v "$SERVER_DIR/lampac/cache:/lampac/cache" \
            -v "$SERVER_DIR/lampac/mods:/lampac/mods" \
            lampac-fork:7307e6c >/dev/null 2>&1 || true
    elif [ "$LAMPAC_WAS_RUNNING" = "true" ]; then
        echo -e "${Y}Warning:${N} old image lampac-fork:7307e6c is missing; lampac is left stopped." >&2
    fi

    chown -R 1000:1000 "$SERVER_DIR/lampac" 2>/dev/null || true
    exit "$rc"
}

IPV6_FIREWALL_CONFIGURED=false

# API helpers (use API_PREFIX for non-install modes like add-client)
csrf_token() {
    curl -s --max-time 5 -b "$COOKIE_FILE" -c "$COOKIE_FILE" "http://127.0.0.1:2053${API_PREFIX}/csrf-token" \
        | jq -r '.obj // empty' 2>/dev/null
}

xui_json() {
    local url="$1" json="$2"
    local token
    token=$(csrf_token)
    printf '%s' "$json" | curl -s --max-time 10 -b "$COOKIE_FILE" -c "$COOKIE_FILE" -X POST "$url" \
        -H "Content-Type: application/json" \
        -H "X-Requested-With: XMLHttpRequest" \
        -H "X-CSRF-Token: $token" \
        --data-binary @-
}

xui_post_form() {
    local url="$1" data="$2"
    local token
    token=$(csrf_token)
    curl -s --max-time 30 -b "$COOKIE_FILE" -c "$COOKIE_FILE" -X POST "$url" \
        -H "Content-Type: application/x-www-form-urlencoded; charset=UTF-8" \
        -H "X-Requested-With: XMLHttpRequest" \
        -H "X-CSRF-Token: $token" \
        --data-binary "$data"
}

xui_get_json() {
    local url="$1"
    local token
    token=$(csrf_token)
    curl -s --max-time 10 -b "$COOKIE_FILE" -c "$COOKIE_FILE" -X GET "$url" \
        -H "X-Requested-With: XMLHttpRequest" \
        -H "X-CSRF-Token: $token"
}

xui_login() {
    local u="$1" p="$2"
    local csrf form
    csrf=$(csrf_token)
    [ -z "$csrf" ] && return 1
    form=$(jq -nr --arg username "$u" --arg password "$p" \
        '{username: $username, password: $password} | to_entries | map("\(.key)=\(.value | @uri)") | join("&")') || return 1
    local resp
    resp=$(printf '%s' "$form" | curl -s --max-time 10 -b "$COOKIE_FILE" -c "$COOKIE_FILE" \
        -X POST "http://127.0.0.1:2053${API_PREFIX}/login" \
        -H "Content-Type: application/x-www-form-urlencoded; charset=UTF-8" \
        -H "X-Requested-With: XMLHttpRequest" \
        -H "X-CSRF-Token: $csrf" \
        --data-binary @-)
    echo "$resp" | jq_success
}

# Force the client VLESS Encryption string into 1-RTT mode: rewrite only the
# third dot-separated segment (0rtt -> 1rtt), preserving the mode, any padding
# segments and all key material byte-for-byte. The server decryption string
# (ticket lifetime such as 600s) is never passed through here. Mirrors the
# upstream setVlessEncryptionRttMode helper (3x-ui PR #7864). Prints the
# rewritten string; returns non-zero on an unexpected format.
force_client_encryption_1rtt() {
    local IFS='.'
    local -a parts
    read -ra parts <<< "$1"
    [ "${#parts[@]}" -ge 4 ] || return 1
    [ "${parts[0]}" = "mlkem768x25519plus" ] || return 1
    case "${parts[2]}" in
        1rtt)
            printf '%s\n' "$1"
            ;;
        0rtt)
            parts[2]="1rtt"
            printf '%s\n' "${parts[*]}"
            ;;
        *)
            return 1
            ;;
    esac
}

generate_vlessenc_pair() {
    local resp pair dec enc enc_1rtt

    if ! resp=$(xui_get_json "http://127.0.0.1:2053${API_PREFIX}/panel/api/server/getNewVlessEnc"); then
        echo -e "${R}[ERROR]${N} Failed to request VLESS Encryption pair from 3x-ui" >&2
        return 1
    fi

    pair=$(echo "$resp" | jq -r '
        if .success != true then empty
        else
            (.obj.auths // []) as $auths
            | (($auths | map(select((.id // "") == "mlkem768"))[0]) // $auths[0])
            | select(.decryption and .encryption)
            | [.decryption, .encryption]
            | @tsv
        end
    ' 2>/dev/null || true)
    dec=${pair%%$'\t'*}
    enc=${pair#*$'\t'}

    if [ -z "$pair" ] || [ "$dec" = "$enc" ] || [ -z "$dec" ] || [ -z "$enc" ]; then
        echo -e "${R}[ERROR]${N} Could not parse VLESS Encryption pair from 3x-ui response" >&2
        return 1
    fi

    # Fresh installs use 1-RTT client mode (as on the live deployment): only
    # the third segment of the client string changes; keys and the server
    # decryption string stay untouched. The panel backend always returns
    # 0rtt (xray vlessenc), so rewrite it here before storing.
    if ! enc_1rtt=$(force_client_encryption_1rtt "$enc"); then
        echo -e "${R}[ERROR]${N} Unexpected client encryption format from 3x-ui response" >&2
        return 1
    fi
    enc="$enc_1rtt"

    VLESS_SERVER_DECRYPTION="$dec"
    VLESS_CLIENT_ENCRYPTION="$enc"
}

# Convert an uppercase ISO alpha-2 code to regional-indicator symbols.
country_code_to_flag() {
    local code="$1" first second
    [[ "$code" =~ ^[A-Z]{2}$ ]] || return 1
    printf -v first '\\U%08x' "$((0x1F1E6 + $(printf '%d' "'${code:0:1}") - 65))"
    printf -v second '\\U%08x' "$((0x1F1E6 + $(printf '%d' "'${code:1:1}") - 65))"
    printf -v first '%b' "$first"
    printf -v second '%b' "$second"
    [ -n "$first" ] && [ -n "$second" ] || return 1
    printf '%s%s\n' "$first" "$second"
}

get_xhttp_remark() {
    local country_code flag
    # Keep only the validated code; the public IP response is never retained.
    country_code=$(curl -4fsS --connect-timeout 3 --max-time 8 --retry 2 --retry-delay 1 --retry-max-time 20 \
        'https://ipwho.is/' 2>/dev/null \
        | jq -r 'select(.success == true and (.country_code | type) == "string" and (.country_code | test("^[A-Z]{2}$"))) | .country_code' \
        2>/dev/null || true)
    if flag=$(country_code_to_flag "$country_code") && [ -n "$flag" ]; then
        printf '%s %s · VLESS-XHTTP\n' "$flag" "$country_code"
    else
        printf '%s\n' 'VLESS-XHTTP'
    fi
}

build_xhttp_payload() {
    jq -nc \
        --arg path "/$1" \
        --arg advanced_obfs "$2" \
        --arg server_decryption "$3" \
        --arg client_encryption "$4" \
        --arg remark "$5" '
        def xhttp_settings:
            {
                path: $path,
                mode: "stream-up",
                headers: {"User-Agent": "chrome"},
                xPaddingBytes: "100-1000",
                sessionIDTable: "Base62",
                sessionIDLength: "16-32",
                scStreamUpServerSecs: "20-80",
                scMaxBufferedPosts: 30,
                # Server-only receive windows (6 MiB stream / 64 MiB connection).
                # Avoids Go h2 default 1 MiB connection-window stalls when Caddy
                # multiplexes stream-up uploads over shared h2c UDS connections.
                # 3x-ui strips h2Params from client JSON subscriptions.
                h2Params: {
                    maxReceiveBufferPerStream: 6291456,
                    maxReceiveBufferPerConnection: 67108864
                },
                enableXmux: true,
                xmux: {
                    maxConcurrency: "",
                    maxConnections: "3",
                    cMaxReuseTimes: 0,
                    hMaxRequestTimes: "600-900",
                    hMaxReusableSecs: "1800-3000",
                    hKeepAlivePeriod: 0
                }
            } + if $advanced_obfs == "true" then {
                xPaddingObfsMode: true,
                xPaddingKey: "trace",
                xPaddingHeader: "X-Trace-ID",
                xPaddingPlacement: "queryInHeader",
                xPaddingMethod: "tokenish",
                serverMaxHeaderBytes: 16384
            } else {} end;
        {
            up: 0,
            down: 0,
            total: 0,
            remark: $remark,
            enable: true,
            expiryTime: 0,
            listen: "@uds_xhttp",
            port: 0,
            protocol: "vless",
            settings: ({
                clients: [],
                decryption: $server_decryption,
                encryption: $client_encryption
            } | tojson),
            streamSettings: ({
                network: "xhttp",
                security: "none",
                sockopt: {acceptProxyProtocol: true, trustedXForwardedFor: ["127.0.0.1/32"]},
                xhttpSettings: xhttp_settings
            } | tojson),
            sniffing: ({
                enabled: true,
                destOverride: ["http", "tls"],
                routeOnly: true
            } | tojson),
            allocate: ({
                strategy: "always",
                refresh: 5,
                concurrency: 3
            } | tojson)
        }'
}

build_host_payload() {
    jq -nc \
        --argjson inbound_id "$1" \
        --arg domain "$2" \
        '{
            inboundIds: [$inbound_id],
            hosts: [$domain],
            remark: "public",
            isDisabled: false,
            port: 443,
            security: "tls",
            overrideSniFromAddress: true,
            keepSniBlank: false,
            path: "",
            alpn: ["h2", "http/1.1"],
            fingerprint: "chrome"
        }'
}

build_client_payload() {
    jq -nc \
        --arg email "$1" \
        --arg client_id "$2" \
        --arg sub_id "$3" \
        --arg flow "$4" \
        --arg inbound_ids "$5" '
        {
            client: ({
                email: $email,
                id: $client_id,
                subId: $sub_id,
                enable: true,
                limitIp: 0,
                totalGB: 0,
                expiryTime: 0,
                tgId: 0
            }
            + if $flow != "" then {flow: $flow} else {} end),
            inboundIds: ($inbound_ids | split(",") | map(tonumber))
        }'
}

select_xhttp_inbound() {
    jq -c '
        def object_or_empty:
            if type == "object" then .
            elif type == "string" then (fromjson? // {})
            else {} end;

        [.obj[]?
            | . as $inbound
            | ($inbound.streamSettings | object_or_empty) as $stream
            | select(
                (($inbound.protocol // "") == "vless")
                and (($inbound.listen // "") == "@uds_xhttp")
                and ((($inbound.port // 0) | tostring) == "0")
                and (($stream.network // "") == "xhttp")
            )
        ] as $candidates
        | [$candidates[] | select((.remark // "") | contains("VLESS-XHTTP"))] as $named
        | {
            candidateCount: ($candidates | length),
            namedCount: ($named | length),
            inbound: (
                if ($named | length) == 1 then $named[0]
                elif (($named | length) == 0 and ($candidates | length) == 1) then $candidates[0]
                else null end
            )
        }
    '
}

# Number of existing XHTTP/UDS inbounds select_xhttp_inbound would consider
# (0 on a fresh panel). The full installer uses it to refuse adding a second
# backend inbound with a freshly generated key pair over an existing one.
xhttp_inbound_candidate_count() {
    select_xhttp_inbound | jq -r '.candidateCount // 0'
}

xhttp_inbound_has_vlessenc() {
    jq -r '
        def object_or_empty:
            if type == "object" then .
            elif type == "string" then (fromjson? // {})
            else {} end;

        (.inbound.settings | object_or_empty) as $settings
        | if (((($settings.decryption // "") != "") and (($settings.decryption // "") != "none"))
              and ((($settings.encryption // "") != "") and (($settings.encryption // "") != "none")))
          then "true" else "false" end
    '
}

# Check if docker services are running
check_installed() {
    docker compose ls --filter "name=serv" 2>/dev/null | grep -q "serv" && return 0
    return 1
}

caddy_redir_domain() {
    sed -n '/redir/p' "$SERVER_DIR/Caddyfile" 2>/dev/null | grep -oP 'https://\K[^{}]+' | head -1 | sed 's/{uri} permanent//' || true
}

caddy_handle_path() {
    local pattern="$1"
    grep -oP "$pattern" "$SERVER_DIR/Caddyfile" 2>/dev/null | head -1 | sed 's/handle \///' || true
}

caddy_admin_prefix_segment() {
    grep -oP 'handle /\K[^/]+' "$SERVER_DIR/Caddyfile" 2>/dev/null | grep '^admin-' | head -1 || true
}

print_banner() {
    echo ""
    echo -e "${C}╔══════════════════════════════════════╗${N}"
    echo -e "${C}║   ${B}steal-oneself Server Setup${N}${C}        ║${N}"
    echo -e "${C}╚══════════════════════════════════════╝${N}"
    echo ""
}

print_summary() {
    echo ""
    echo -e "${G}╔══════════════════════════════════════╗${N}"
    echo -e "${G}║     ${B}Setup Complete${N}${G}                 ║${N}"
    echo -e "${G}╚══════════════════════════════════════╝${N}"
    echo ""
    echo -e "${B}URLs:${N}"
    echo -e "  ${C}Panel:${N}  https://${C}$DOMAIN${N}/$ADMIN_PATH/"
    echo -e "  ${C}Lampa:${N}  https://${C}$DOMAIN${N}/"
    echo ""
    if [ -n "${SUB_ID:+x}" ]; then
        echo -e "${B}XHTTP Subscription:${N}"
        echo -e "  ${C}VLESS:${N} https://${C}$DOMAIN${N}/$SUB_PATH/$SUB_ID"
        echo -e "  ${C}JSON:${N}  https://${C}$DOMAIN${N}/$JSON_PATH/$SUB_ID"
        echo -e "  ${C}Clash:${N} https://${C}$DOMAIN${N}/$CLASH_PATH/$SUB_ID"
        echo ""
    fi
    echo -e "${B}Credentials:${N}"
    echo -e "  ${Y}Web Auth:${N} admin / [your password]"
    echo -e "  ${Y}3x-ui:${N}    $XUI_USER / ${G}$XUI_PASS${N}"
    if [ -n "$LAMPAC_BOT_USERNAME" ]; then
        echo -e "  ${Y}QRAuth bot:${N} @$LAMPAC_BOT_USERNAME"
        echo -e "  ${Y}QRAuth admins:${N} $LAMPAC_ADMIN_IDS_JSON"
        echo -e "  ${Y}Accsdb password:${N} jq -r '.accsdb.shared_passwd' lampac/config/init.conf"
    fi
    if [ -n "$CLIENT_ID" ]; then
        echo -e "  ${Y}XHTTP UUID:${N} ${C}$CLIENT_ID${N}"
    fi
    if [ -n "$XHTTP_PATH" ]; then
        echo -e "  ${Y}XHTTP path:${N} /$XHTTP_PATH/"
    fi
    if [ -n "$VLESS_CLIENT_ENCRYPTION" ] && [ "$VLESS_CLIENT_ENCRYPTION" != "none" ]; then
        echo -e "  ${Y}VLESS Encryption:${N} ${G}enabled${N}"
        echo -e "  ${Y}XTLS flow:${N} ${C}$VLESS_FLOW${N}"
        echo -e "  ${Y}Client encryption:${N} ${C}$VLESS_CLIENT_ENCRYPTION${N}"
        echo -e "  ${Y}Note:${N} client encryption is stored in inbound settings for subscription rendering."
    fi
    echo ""
    echo -e "${Y}Note: Certificates might take a minute to generate.${N}"
    echo ""
}

add_client() {
    print_banner
    echo -e "${G}Adding new client to existing installation...${N}"
    echo ""

    check_installed || {
        echo -e "${R}[ERROR]${N} Installation not found. Run without arguments to install."
        exit 1
    }

    read -p "3x-ui Username: " XUI_USER
    read -s -p "3x-ui Password: " XUI_PASS
    echo ""

    DOMAIN=$(caddy_redir_domain)

    local ADM=$(caddy_admin_prefix_segment)
    API_PREFIX="/$ADM"

    COOKIE_FILE=$(mktemp)
    if ! xui_login "$XUI_USER" "$XUI_PASS"; then
        echo -e "${R}[ERROR]${N} Login failed"
        rm "$COOKIE_FILE"
        exit 1
    fi
    echo -e "${G}Logged in${N}"

    read -p "Enter client email/purpose (or press Enter for auto): " CLIENT_EMAIL
    echo ""

    local csrf

    get_inbound_ids() {
        local csrf; csrf=$(csrf_token)
        local resp
        resp=$(curl -s --max-time 5 -b "$COOKIE_FILE" "http://127.0.0.1:2053${API_PREFIX}/panel/api/inbounds/list" \
            -H "X-Requested-With: XMLHttpRequest" -H "X-CSRF-Token: $csrf") || resp=''
        local selection
        selection=$(printf '%s\n' "$resp" | select_xhttp_inbound 2>/dev/null) || selection=''
        ID_XHTTP=$(printf '%s\n' "$selection" | jq -r '.inbound.id // empty' 2>/dev/null)
        XHTTP_CANDIDATE_COUNT=$(printf '%s\n' "$selection" | jq -r '.candidateCount // 0' 2>/dev/null)
        XHTTP_NAMED_COUNT=$(printf '%s\n' "$selection" | jq -r '.namedCount // 0' 2>/dev/null)
        XHTTP_HAS_VLESSENC=$(printf '%s\n' "$selection" | xhttp_inbound_has_vlessenc 2>/dev/null)
    }

    gen_email() {
        echo "$(tr -dc 'a-z0-9' < /dev/urandom | head -c 8)@$(tr -dc 'a-z0-9' < /dev/urandom | head -c 4).com"
    }

    get_inbound_ids
    if ! [[ "$ID_XHTTP" =~ ^[0-9]+$ ]]; then
        echo -e "${R}[ERROR]${N} Could not uniquely identify the XHTTP inbound (compatible: ${XHTTP_CANDIDATE_COUNT:-0}, preferred-name matches: ${XHTTP_NAMED_COUNT:-0})."
        rm "$COOKIE_FILE"
        exit 1
    fi

    CID=$(cat /proc/sys/kernel/random/uuid)
    SID=$(head -c 16 /dev/urandom | md5sum | head -c 16)
    EMAIL="${CLIENT_EMAIL:-$(gen_email)}"
    CLIENT_FLOW=""
    if [ "$XHTTP_HAS_VLESSENC" = "true" ]; then
        CLIENT_FLOW="$VLESS_FLOW"
    fi

    PAYLOAD=$(build_client_payload "$EMAIL" "$CID" "$SID" "$CLIENT_FLOW" "$ID_XHTTP")
    RESPONSE=$(xui_json "http://127.0.0.1:2053${API_PREFIX}/panel/api/clients/add" "$PAYLOAD")

    if echo "$RESPONSE" | jq_success; then
        echo -e "  ${G}[OK]${N} Client record created and attached"
    else
        echo -e "  ${R}[ERROR]${N} Failed to create client record"
        rm "$COOKIE_FILE"
        exit 1
    fi

    echo ""
    echo -e "${G}╔══════════════════════════════════════╗${N}"
    echo -e "${G}║     ${B}Client Added${N}${G}                  ║${N}"
    echo -e "${G}╚══════════════════════════════════════╝${N}"
    echo ""
    SUB_PATH=$(xui_db_value subPath "/sub/")
    CLASH_PATH=$(xui_db_value subClashPath "/clash/")
    echo -e "${B}XHTTP Subscription links:${N}"
    echo -e "  ${C}VLESS:${N} https://${C}${DOMAIN}${N}${SUB_PATH}${SID}  (${EMAIL})"
    echo -e "  ${C}Clash:${N} https://${C}${DOMAIN}${N}${CLASH_PATH}${SID}  (${EMAIL})"
    echo ""
    echo -e "${B}XHTTP UUID:${N} ${C}$CID${N}"
    if [ -n "$CLIENT_FLOW" ]; then
        echo -e "${B}XTLS flow:${N} ${C}$CLIENT_FLOW${N}"
        echo -e "${B}VLESS Encryption:${N} ${G}enabled via inbound settings${N}"
    fi

    rm "$COOKIE_FILE"
}

is_ipv4() {
    local ip="$1" octet
    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    local IFS=.
    for octet in $ip; do
        [ "$((10#$octet))" -le 255 ] || return 1
    done
    return 0
}

# Send internet traffic through a second IP while clients keep connecting to
# the entry IP: sets sendThrough on the freedom outbound and resolves targets
# to IPv4 so an IPv4 exit cannot fail on an AAAA answer.
exit_ip() {
    print_banner
    echo -e "${G}Configuring the egress IP of the direct outbound...${N}"
    echo ""

    check_installed || {
        echo -e "${R}[ERROR]${N} Installation not found. Run without arguments to install."
        exit 1
    }

    local target_ip=""
    local clear=false
    while [ $# -gt 0 ]; do
        case "$1" in
            --clear|clear) clear=true ;;
            -*) echo -e "${R}[ERROR]${N} Unknown option: $1"; exit 1 ;;
            *)
                if [ -n "$target_ip" ]; then
                    echo -e "${R}[ERROR]${N} Only one address is expected, got '$target_ip' and '$1'"
                    exit 1
                fi
                target_ip="$1"
                ;;
        esac
        shift
    done
    if [ "$clear" = true ] && [ -n "$target_ip" ]; then
        echo -e "${R}[ERROR]${N} --clear does not take an address"
        exit 1
    fi

    if [ "$clear" = false ]; then
        if [ -z "$target_ip" ]; then
            read -p "Egress IPv4 (second IP on this server): " target_ip
        fi
        if ! is_ipv4 "$target_ip"; then
            echo -e "${R}[ERROR]${N} Invalid IPv4 address: $target_ip"
            exit 1
        fi
        if ! ip -4 -o addr show | awk '{print $4}' | cut -d/ -f1 | grep -qx "$target_ip"; then
            echo -e "${R}[ERROR]${N} $target_ip is not assigned to any local interface."
            echo "  Attach the address on the host and make it survive reboot first (README → «Второй IP»)."
            echo "  Current IPv4 addresses:"
            ip -4 -o addr show | awk '{print "    "$2": "$4}'
            exit 1
        fi
        echo "  Checking that the host can reach the internet from $target_ip..."
        local egress_probe
        egress_probe=$(curl -4 -s --max-time 10 --interface "$target_ip" https://ipwho.is/ 2>/dev/null \
            | jq -r 'select(.success == true) | .ip' 2>/dev/null || true)
        if [ "$egress_probe" != "$target_ip" ]; then
            echo -e "${R}[ERROR]${N} Test request from $target_ip failed (answer: ${egress_probe:-none})."
            echo "  The address is assigned, but outbound routing from it does not work."
            echo "  Fix the gateway/route for the additional IP, then rerun."
            exit 1
        fi
        echo -e "  ${G}[OK]${N} $target_ip is assigned and routes to the internet"

        local domain resolved
        domain=$(caddy_redir_domain)
        resolved=$(getent ahostsv4 "$domain" 2>/dev/null | awk 'NR==1{print $1}')
        if [ -n "$resolved" ] && [ "$resolved" = "$target_ip" ]; then
            echo -e "${Y}Warning:${N} $domain resolves to $target_ip, which would become the egress IP."
            echo "  Clients must connect to the entry IP; point the A record at the entry address."
        fi
    fi

    local ADM
    ADM=$(caddy_admin_prefix_segment)
    if [ -z "$ADM" ]; then
        echo -e "${R}[ERROR]${N} Could not determine the panel path from $SERVER_DIR/Caddyfile"
        exit 1
    fi
    API_PREFIX="/$ADM"

    local xui_user xui_pass
    read -p "3x-ui Username: " xui_user
    read -s -p "3x-ui Password: " xui_pass
    echo ""

    COOKIE_FILE=$(mktemp)
    if ! xui_login "$xui_user" "$xui_pass"; then
        echo -e "${R}[ERROR]${N} Login failed"
        rm -f "$COOKIE_FILE"
        exit 1
    fi

    local resp current test_url i
    if ! resp=$(xui_json "http://127.0.0.1:2053${API_PREFIX}/panel/api/xray/" '{}'); then
        echo -e "${R}[ERROR]${N} Failed to read the Xray template from 3x-ui"
        rm -f "$COOKIE_FILE"
        exit 1
    fi
    if ! printf '%s' "$resp" | jq -e 'type == "object" and (.obj | type == "string" or type == "object")' >/dev/null 2>&1; then
        echo -e "${R}[ERROR]${N} Unexpected answer from 3x-ui (panel still booting or wrong panel path?)"
        rm -f "$COOKIE_FILE"
        exit 1
    fi
    test_url=$(printf '%s' "$resp" | jq -r '.obj | if type == "string" then (fromjson? // {}) else . end | .outboundTestUrl // empty' 2>/dev/null || true)
    test_url=${test_url:-https://www.google.com/generate_204}
    current=$(printf '%s' "$resp" | jq -c '.obj | if type == "string" then (fromjson? // {}) else . end | .xraySetting // empty' 2>/dev/null || true)
    # Peel wrappers that older 3x-ui versions could leave in the template.
    for i in 1 2 3; do
        if printf '%s' "$current" | jq -e 'type == "object" and has("xraySetting")' >/dev/null 2>&1; then
            current=$(printf '%s' "$current" | jq -c '.xraySetting')
        else
            break
        fi
    done
    if ! printf '%s' "$current" | jq -e 'type == "object" and (.outbounds | type == "array")' >/dev/null 2>&1; then
        echo -e "${R}[ERROR]${N} Unexpected Xray template from 3x-ui"
        rm -f "$COOKIE_FILE"
        exit 1
    fi

    local freedom_count chosen
    freedom_count=$(printf '%s' "$current" | jq '[.outbounds[]? | select(.protocol == "freedom")] | length')
    if [ "$freedom_count" -eq 0 ]; then
        echo -e "${R}[ERROR]${N} No freedom outbound in the Xray template"
        rm -f "$COOKIE_FILE"
        exit 1
    fi
    if [ "$freedom_count" -eq 1 ]; then
        chosen=$(printf '%s' "$current" | jq -r '.outbounds[] | select(.protocol == "freedom") | (.tag // "")')
    elif printf '%s' "$current" | jq -e '[.outbounds[]? | select(.protocol == "freedom" and ((.tag // "") == "direct"))] | length > 0' >/dev/null; then
        chosen="direct"
    else
        echo -e "${R}[ERROR]${N} Several freedom outbounds and none is tagged 'direct':"
        printf '%s' "$current" | jq -r '.outbounds[]? | select(.protocol == "freedom") | "    tag=\(.tag // "—")"'
        rm -f "$COOKIE_FILE"
        exit 1
    fi

    local new_cfg
    if [ "$clear" = true ]; then
        new_cfg=$(printf '%s' "$current" | jq -c --arg tag "$chosen" '
            .outbounds |= map(
                if (.protocol == "freedom") and ((.tag // "") == $tag) then
                    del(.sendThrough)
                    | if ((.streamSettings.sockopt.domainStrategy // "") == "UseIPv4")
                      then del(.streamSettings.sockopt.domainStrategy)
                      | if (.streamSettings.sockopt | length) == 0 then del(.streamSettings.sockopt) else . end
                      | if (.streamSettings | length) == 0 then del(.streamSettings) else . end
                      else . end
                else . end)')
    else
        new_cfg=$(printf '%s' "$current" | jq -c --arg tag "$chosen" --arg ip "$target_ip" '
            .outbounds |= map(
                if (.protocol == "freedom") and ((.tag // "") == $tag) then
                    .sendThrough = $ip
                    | .streamSettings = ((.streamSettings // {})
                        | .sockopt = ((.sockopt // {}) | .domainStrategy = "UseIPv4"))
                else . end)')
    fi
    if ! printf '%s' "$new_cfg" | jq -e 'type == "object" and (.outbounds | type == "array")' >/dev/null 2>&1; then
        echo -e "${R}[ERROR]${N} Failed to build the updated Xray template"
        rm -f "$COOKIE_FILE"
        exit 1
    fi

    local form upd msg
    form=$(jq -nr --arg v "$new_cfg" --arg u "$test_url" \
        '"xraySetting=\($v | @uri)&outboundTestUrl=\($u | @uri)"')
    upd=$(xui_post_form "http://127.0.0.1:2053${API_PREFIX}/panel/api/xray/update" "$form")
    if ! printf '%s' "$upd" | jq_success; then
        msg=$(printf '%s' "$upd" | jq -r '.msg // "unknown error"' 2>/dev/null)
        echo -e "${R}[ERROR]${N} 3x-ui rejected the template: $msg"
        rm -f "$COOKIE_FILE"
        exit 1
    fi

    echo "  Restarting Xray..."
    local csrf
    csrf=$(csrf_token)
    curl -s --max-time 15 -b "$COOKIE_FILE" -c "$COOKIE_FILE" -X POST \
        "http://127.0.0.1:2053${API_PREFIX}/panel/api/server/restartXrayService" \
        -H "Content-Type: application/json" \
        -H "X-Requested-With: XMLHttpRequest" \
        -H "X-CSRF-Token: $csrf" \
        -d "{}" > /dev/null || true
    rm -f "$COOKIE_FILE"

    # 3x-ui v3.13.0+ tests the candidate config and verifies listener readiness
    # before confirming the restart, so a fixed 3s sleep can race the new core.
    local runtime="" applied="" xray_up=false expected_ip="$target_ip"
    [ "$clear" = true ] && expected_ip=""
    for _ in $(seq 1 30); do
        if docker exec 3xui_app sh -c 'for c in /proc/[0-9]*/comm; do [ "$(cat "$c" 2>/dev/null)" = xray ] && exit 0; done; exit 1' >/dev/null 2>&1; then
            xray_up=true
            runtime=$(docker exec 3xui_app cat bin/config.json 2>/dev/null || true)
            if [ -n "$runtime" ]; then
                applied=$(printf '%s' "$runtime" \
                    | jq -r --arg tag "$chosen" '.outbounds[]? | select(.protocol == "freedom" and ((.tag // "") == $tag)) | (.sendThrough // "")' 2>/dev/null \
                    | head -1)
                if [ "$applied" = "$expected_ip" ]; then
                    break
                fi
            fi
        fi
        sleep 1
    done

    if [ "$xray_up" != "true" ]; then
        echo -e "${R}[ERROR]${N} Xray is not running after the restart"
        echo "  Check the Xray log in the panel (Xray → Logs) or: docker logs 3xui_app --tail 50"
        exit 1
    fi
    if [ -z "$runtime" ]; then
        echo -e "${R}[ERROR]${N} Cannot read the runtime Xray config (bin/config.json)"
        echo "  Check the Xray log in the panel (Xray → Logs) or: docker logs 3xui_app --tail 50"
        exit 1
    fi
    if [ "$clear" = true ]; then
        if [ -n "$applied" ]; then
            echo -e "${R}[ERROR]${N} sendThrough is still set at runtime: $applied"
            exit 1
        fi
    elif [ "$applied" != "$target_ip" ]; then
        echo -e "${R}[ERROR]${N} Runtime config does not show sendThrough=$target_ip (got: ${applied:-none})"
        echo "  Check the Xray log in the panel (Xray → Logs) or: docker logs 3xui_app --tail 50"
        exit 1
    fi

    echo ""
    if [ "$clear" = true ]; then
        echo -e "${G}Egress IP cleared${N} — the outbound uses the default source address again."
    else
        echo -e "${G}Egress configured${N}"
        echo -e "  ${Y}Outbound:${N} freedom (tag: ${chosen:-<none>})"
        echo -e "  ${Y}Exit IP:${N}  ${C}$target_ip${N}"
        echo -e "  ${Y}DNS:${N}      keep the A record on the entry IP — clients connect there"
        echo ""
        echo "  Verify from a client: https://ipwho.is/ should show $target_ip."
    fi
    echo ""
}

show_status() {
    print_banner
    echo -e "${B}Docker Containers:${N}"
    local names="caddy 3xui_app lampac"
    for n in $names; do
        if docker ps --format "{{.Names}}" 2>/dev/null | grep -q "^$n$"; then
            echo -e "  ${G}✅${N} $n  $(docker ps --filter name=$n --format '{{.Status}}')"
        else
            echo -e "  ${R}❌${N} $n  not running"
        fi
    done
    echo ""

    local DOMAIN=""
    local ADMIN_PATH=""
    local SUB_PATH=""
    local JSON_PATH=""
    local CLASH_PATH=""
    local XHTTP_PATH=""

    # Read config from Caddyfile
    if [ -f "$SERVER_DIR/Caddyfile" ]; then
        ADMIN_PATH=$(caddy_handle_path 'handle /admin-\w+')
        SUB_PATH=$(caddy_handle_path 'handle /sub-\w+')
        JSON_PATH=$(caddy_handle_path 'handle /json[^/]*')
        CLASH_PATH=$(caddy_handle_path 'handle /clash[^/]*')
        DOMAIN=$(caddy_redir_domain)
    fi

    if [ -n "$DOMAIN" ]; then
        echo -e "${B}Domain:${N} ${C}$DOMAIN${N}"
        echo ""
        echo -e "${B}URLs:${N}"
        [ -n "$ADMIN_PATH" ] && echo -e "  ${C}Panel:${N} https://$DOMAIN/$ADMIN_PATH/"
        [ -n "$SUB_PATH" ]   && echo -e "  ${C}Sub:${N}   https://$DOMAIN/$SUB_PATH/"
        [ -n "$JSON_PATH" ]  && echo -e "  ${C}JSON:${N}  https://$DOMAIN/$JSON_PATH/"
        [ -n "$CLASH_PATH" ] && echo -e "  ${C}Clash:${N} https://$DOMAIN/$CLASH_PATH/"
    fi

    echo ""
    echo -e "${B}Inbounds & Clients:${N}"
    local xui_config
    if xui_config=$(docker exec 3xui_app cat bin/config.json 2>/dev/null) && [ -n "$xui_config" ] && echo "$xui_config" | jq -r '
def settings_obj:
    if (.settings | type) == "string" then (.settings | fromjson? // {})
    elif (.settings | type) == "object" then .settings
    else {} end;

[.inbounds[]? | select(((.tag // "") | contains("api")) | not)] as $inbounds
| if ($inbounds | length) == 0 then
    "  (none)"
  else
    $inbounds[]
    | . as $inbound
    | ($inbound | settings_obj) as $settings
    | ($settings | (.clients // [])) as $clients
    | (((($settings.decryption // "") != "" and ($settings.decryption // "") != "none")
        and (($settings.encryption // "") != "" and ($settings.encryption // "") != "none"))) as $vlessenc
    | [
        "  \($inbound.remark // $inbound.tag // "") (\($inbound.port // ""), \($inbound.streamSettings.network // "tcp"), \($inbound.streamSettings.security // "none")) - \($clients | length) client(s)\(if $vlessenc then " vlessenc=on" else "" end)",
        ($clients[]? | "    └ \((.id // "")[0:8])... sub=\(.subId // "")\(if (.flow // "") != "" then " flow=\(.flow)" else "" end)\(if (.email // "") != "" then " email=\(.email)" else "" end)")
      ][]
  end
' 2>/dev/null; then
        :  # success
    else
        echo -e "  ${R}cannot read config${N}"
    fi

    echo ""
    if [ -n "$xui_config" ]; then
        local egress
        egress=$(printf '%s' "$xui_config" | jq -r '[.outbounds[]? | select((.sendThrough // "") != "") | "\(if (.tag // "") == "" then .protocol else .tag end) → \(.sendThrough)"] | join(", ")' 2>/dev/null)
        [ -n "$egress" ] && echo -e "${B}Egress:${N} ${C}$egress${N}" && echo ""
    fi
    if sqlite3 "$XUI_DB_PATH" <<<".exit" 2>/dev/null; then
        echo -e "${B}Settings:${N}"
        local subPath subURI webBase
        subPath=$(xui_db_value subPath "—")
        subURI=$(xui_db_value subURI "—")
        webBase=$(xui_db_value webBasePath "—")
        echo -e "  ${Y}Sub Path:${N}     $subPath"
        echo -e "  ${Y}Sub URI:${N}      $subURI"
        echo -e "  ${Y}Web Base Path:${N} $webBase"
    else
        echo -e "  ${Y}Settings:${N}      DB not readable: $XUI_DB_PATH (check permissions / root)"
    fi

    echo ""
    local cc qdisc
    cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "unknown")
    qdisc=$(sysctl -n net.core.default_qdisc 2>/dev/null || echo "unknown")
    if [ "$cc" = "bbr" ] && [ "$qdisc" = "fq" ]; then
        echo -e "${B}Kernel TCP:${N} ${G}bbr${N} (qdisc: $qdisc)"
    else
        echo -e "${B}Kernel TCP:${N} ${Y}$cc${N} (qdisc: $qdisc — BBR not active, run '$0 bbr')"
    fi
    echo ""
}

# Relaunch the full interactive installer inside a tmux session so an SSH
# disconnect does not abort a minutes-long install halfway. Only for the
# install command, only on a real terminal, and only once (the inner run
# sees $TMUX set and skips). Opt out with SERV_NO_TMUX=1. If tmux cannot be
# installed, warn and continue in the current terminal.
maybe_relaunch_in_tmux() {
    [ "${1:-install}" = "install" ] || return 0
    [ -z "${TMUX:-}" ] || return 0
    [ "${SERV_NO_TMUX:-0}" != "1" ] || return 0
    { [ -t 0 ] && [ -t 1 ]; } || return 0

    if ! command -v tmux >/dev/null 2>&1; then
        if command -v apt-get >/dev/null 2>&1; then
            apt-get update -qq >/dev/null 2>&1 && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq tmux >/dev/null 2>&1 || true
        elif command -v dnf >/dev/null 2>&1; then
            dnf install -y tmux >/dev/null 2>&1 || true
        elif command -v yum >/dev/null 2>&1; then
            yum install -y tmux >/dev/null 2>&1 || true
        elif command -v apk >/dev/null 2>&1; then
            apk add --no-cache tmux >/dev/null 2>&1 || true
        fi
    fi
    if ! command -v tmux >/dev/null 2>&1; then
        echo -e "${Y}Warning:${N} tmux is not available; continuing in this terminal (an SSH disconnect will abort the install)." >&2
        return 0
    fi

    local script_path="$SCRIPT_DIR/setup.sh"
    if [ ! -f "$script_path" ]; then
        script_path="/tmp/serv-setup.sh"
        cp "$0" "$script_path" 2>/dev/null || return 0
        chmod +x "$script_path" 2>/dev/null || true
    fi

    echo -e "${C}Launching the installer inside tmux session 'serv-setup'.${N}"
    echo "  Reconnect after a disconnect:  tmux attach -t serv-setup"
    echo "  Detach without stopping it:    Ctrl+B then d"
    exec tmux new-session -A -s serv-setup "bash '$script_path'; exec bash"
}

show_help() {
    echo -e "${B}Usage:${N} $0 [command]"
    echo ""
    echo "Commands:"
    echo -e "  (no args)      ${C}Full installation${N}  — setup everything from scratch"
    echo -e "  ${C}add-client${N}     ${Y}Add new client${N}      — add a client to existing installation"
    echo -e "  ${C}exit-ip${N}        ${Y}Configure egress IP${N} — send outbound traffic via a second IP"
    echo -e "  ${C}bbr${N}            ${Y}Enable BBR${N}          — load tcp_bbr and enable BBR + fq persistently"
    echo -e "  ${C}status${N}         ${Y}Show status${N}         — display current configuration"
    echo -e "  ${C}help${N}           ${Y}Show help${N}"
    echo ""
    echo "  The interactive installer relaunches itself inside tmux session 'serv-setup'"
    echo "  so an SSH disconnect does not abort it (tmux attach -t serv-setup). Disable with SERV_NO_TMUX=1."
    echo ""
    echo -e "${B}Examples:${N}"
    echo -e "  $0                    # Full install"
    echo -e "  $0 add-client         # Add new client"
    echo -e "  $0 exit-ip            # Prompt for the second IP and route outbound traffic via it"
    echo -e "  $0 exit-ip --clear    # Drop sendThrough and use the default source address"
    echo -e "  $0 bbr                # Enable and verify BBR + fq without reinstalling"
    echo -e "  $0 status             # Show status"
    echo ""
}

# ─── CLI dispatch ──────────────────────────────────────────────────────────────
case "${1:-install}" in
    help|--help|-h)
        show_help
        exit 0
        ;;
    add-client)
        ensure_jq
        add_client
        exit 0
        ;;
    exit-ip)
        ensure_jq
        shift
        exit_ip "$@"
        exit 0
        ;;
    bbr)
        ensure_bbr
        exit 0
        ;;
    status)
        check_installed || {
            echo -e "${R}[ERROR]${N} Installation not found."
            exit 1
        }
        ensure_jq
        show_status
        exit 0
        ;;
    install)
        maybe_relaunch_in_tmux "${1:-install}"
        ensure_jq
        ;;  # continue below
    *)
        echo -e "${R}[ERROR]${N} Unknown command: $1"
        show_help
        exit 1
        ;;
esac

# ═══════════════════════════════════════════════════════════════════════════════
# FULL INSTALLATION
# ═══════════════════════════════════════════════════════════════════════════════

print_banner

read -p "Domain (e.g. mydomain.com): " DOMAIN
if ! echo "$DOMAIN" | grep -qE '^[a-zA-Z0-9]([a-zA-Z0-9.-]*[a-zA-Z0-9])?\.[a-zA-Z]{2,}$'; then
    echo -e "${R}[ERROR]${N} Invalid domain format"
    exit 1
fi

echo ""
echo -e "${Y}--- 3x-ui Panel Credentials ---${N}"
read -p "3x-ui Username (default: admin): " XUI_USER
XUI_USER=${XUI_USER:-admin}
read -s -p "3x-ui Password (default: admin): " XUI_PASS
echo ""
XUI_PASS=${XUI_PASS:-admin}
echo -e "${Y}-------------------------------${N}"
echo ""
# Lampac state and consent happen before any filesystem/firewall/Caddy mutation.
LAMPAC_STATE=$(lampac_detect_state)
ensure_regular_file "$LAMPAC_CONF_DIR/init.conf" "lampac/config/init.conf" || exit 1
ensure_regular_file "$LAMPAC_CONF_DIR/passwd" "lampac/config/passwd" || exit 1
ensure_regular_file "$LAMPAC_CONF_DIR/users.json" "lampac/config/users.json" || exit 1
if [ -f "$LAMPAC_CONF_DIR/users.json" ] && ! jq -e 'type == "array"' "$LAMPAC_CONF_DIR/users.json" >/dev/null 2>&1; then
    echo -e "${R}[ERROR]${N} lampac/config/users.json is not a JSON array; fix or remove it before rerunning"
    exit 1
fi
LAMPAC_BOT_TOKEN=""
LAMPAC_BOT_USERNAME=""
LAMPAC_ADMIN_IDS=""
LAMPAC_ADMIN_IDS_JSON="[]"

if [ "$LAMPAC_STATE" = "LEGACY" ]; then
    echo -e "${Y}--- Lampac: legacy TelegramAuth configuration found ---${N}"
    echo "Upstream Lampac 1.93.2 does not use the fork's TelegramAuth.bot block."
    echo "The migration backs up config/users/database, switches to QRAuth and resets users.json."
    read -p "Migrate Lampac to upstream + QRAuth now? [Y/n]: " LAMPAC_MIGRATE
    case "${LAMPAC_MIGRATE:-y}" in
        n|N|no|NO|No)
            echo -e "${R}[ERROR]${N} Migration cancelled. Nothing was changed."
            exit 1
            ;;
    esac
fi

echo -e "${Y}--- Lampac (Lampa media) QRAuth ---${N}"
if [ "$LAMPAC_STATE" = "QRAUTH" ]; then
    echo "Existing QRAuth configuration found; keeping init.conf and users.json unchanged."
    LAMPAC_BOT_USERNAME=$(lampac_read '.DenyPage.tg_target' | sed 's/^@//')
    LAMPAC_ADMIN_IDS_JSON=$(lampac_read '.QRAuthBot.admin_ids' | jq -c '. // []' 2>/dev/null || echo '[]')
    [ -n "$LAMPAC_BOT_USERNAME" ] || { echo -e "${R}[ERROR]${N} Existing QRAuth config has no DenyPage.tg_target"; exit 1; }
    if ! lampac_matches '((.QRAuthBot.admin_ids // []) | type == "array" and length > 0 and all(.[]; type == "number"))'; then
        echo -e "${R}[ERROR]${N} Existing QRAuth config has invalid QRAuthBot.admin_ids"
        exit 1
    fi
    if lampac_matches '.BaseModule.SkipModules | index("QRAuth")'; then
        echo -e "${R}[ERROR]${N} Existing QRAuth config still lists QRAuth in BaseModule.SkipModules"
        exit 1
    fi
else
    DEFAULT_LAMPAC_TOKEN=$(lampac_read '.TelegramAuth.bot.token // .TelegramAuthBot.bot_token // ""')
    DEFAULT_LAMPAC_USERNAME=$(lampac_read '(.TelegramAuth.bot.username // .LampaWeb.telegramAuthGate.botUsername // "")' | sed 's/^@//')
    DEFAULT_LAMPAC_ADMINS=$(lampac_read '[(.TelegramAuth.owner_telegram_ids // .TelegramAuth.bot.owner_telegram_ids // .TelegramAuthBot.owner_telegram_ids // .QRAuthBot.admin_ids // [])[]] | map(tostring) | join(",")')

    read -s -p "Lampac QRAuth bot token (from @BotFather): " LAMPAC_BOT_TOKEN; echo
    [ -n "$LAMPAC_BOT_TOKEN" ] || LAMPAC_BOT_TOKEN="$DEFAULT_LAMPAC_TOKEN"
    read -p "Lampac QRAuth bot username (without @)${DEFAULT_LAMPAC_USERNAME:+ [$DEFAULT_LAMPAC_USERNAME]}: " LAMPAC_BOT_USERNAME
    LAMPAC_BOT_USERNAME=${LAMPAC_BOT_USERNAME:-$DEFAULT_LAMPAC_USERNAME}
    LAMPAC_BOT_USERNAME=${LAMPAC_BOT_USERNAME#@}
    read -p "Admin Telegram IDs (comma-separated, at least one)${DEFAULT_LAMPAC_ADMINS:+ [$DEFAULT_LAMPAC_ADMINS]}: " LAMPAC_ADMIN_IDS
    LAMPAC_ADMIN_IDS=${LAMPAC_ADMIN_IDS:-$DEFAULT_LAMPAC_ADMINS}

    [[ "$LAMPAC_BOT_TOKEN" =~ ^[0-9]+:[A-Za-z0-9_-]{30,}$ ]] || { echo -e "${R}[ERROR]${N} Invalid bot token (expected <id>:<secret>)"; exit 1; }
    [[ "$LAMPAC_BOT_USERNAME" =~ ^[A-Za-z0-9_]{4,64}$ ]] || { echo -e "${R}[ERROR]${N} Invalid bot username"; exit 1; }
    [ -n "$LAMPAC_ADMIN_IDS" ] || { echo -e "${R}[ERROR]${N} At least one admin Telegram ID is required"; exit 1; }

    for id in ${LAMPAC_ADMIN_IDS//,/ }; do
        [[ "$id" =~ ^[0-9]+$ ]] || { echo -e "${R}[ERROR]${N} Admin Telegram ID must be numeric: $id"; exit 1; }
        LAMPAC_ADMIN_IDS_JSON=$(jq -c --argjson id "$id" '. + [$id]' <<<"$LAMPAC_ADMIN_IDS_JSON")
    done
    [ "$LAMPAC_ADMIN_IDS_JSON" != "[]" ] || { echo -e "${R}[ERROR]${N} At least one admin Telegram ID is required"; exit 1; }

    GETME_JSON=$(curl -fsS --max-time 10 "https://api.telegram.org/bot${LAMPAC_BOT_TOKEN}/getMe" 2>/dev/null || true)
    if ! echo "$GETME_JSON" | jq -e '.ok == true and (.result.username | type) == "string"' >/dev/null 2>&1; then
        echo -e "${R}[ERROR]${N} Telegram getMe failed; check the bot token and server network"
        exit 1
    fi
    ACTUAL_BOT_USERNAME=$(echo "$GETME_JSON" | jq -r '.result.username')
    if [ "$(echo "$ACTUAL_BOT_USERNAME" | tr '[:upper:]' '[:lower:]')" != "$(echo "$LAMPAC_BOT_USERNAME" | tr '[:upper:]' '[:lower:]')" ]; then
        echo -e "${R}[ERROR]${N} Bot username mismatch: token belongs to @$ACTUAL_BOT_USERNAME"
        exit 1
    fi
fi
echo -e "${Y}---------------------------------------------${N}"
echo ""

echo -e "${Y}--- Client Configuration ---${N}"

read -p "Enable advanced XHTTP padding obfuscation (padding needs Xray-core v26.6.1+; the full profile needs v26.6.22+)? [y/N]: " XHTTP_OBFS_CHOICE
case "${XHTTP_OBFS_CHOICE:-n}" in
    y|Y|yes|YES|Yes) XHTTP_ADVANCED_OBFS=true ;;
    *) XHTTP_ADVANCED_OBFS=false ;;
esac
echo ""

OLD_ADMIN_PATH=""
OLD_SUB_PATH=""
OLD_JSON_PATH=""
OLD_CLASH_PATH=""
OLD_XHTTP_PATH=""
if [ -f "$SERVER_DIR/Caddyfile" ]; then
    OLD_ADMIN_PATH=$(grep -oP 'handle /\Kadmin-[a-z0-9]+' "$SERVER_DIR/Caddyfile" 2>/dev/null | head -1 || true)
    OLD_SUB_PATH=$(grep -oP 'handle /\Ksub-[a-z0-9]+' "$SERVER_DIR/Caddyfile" 2>/dev/null | head -1 || true)
    OLD_JSON_PATH=$(grep -oP 'handle /\Kjson-[a-z0-9]+' "$SERVER_DIR/Caddyfile" 2>/dev/null | head -1 || true)
    OLD_CLASH_PATH=$(grep -oP 'handle /\Kclash-[a-z0-9]+' "$SERVER_DIR/Caddyfile" 2>/dev/null | head -1 || true)
    OLD_XHTTP_PATH=$(grep -oP 'handle /\Kapi/v[0-9]+' "$SERVER_DIR/Caddyfile" 2>/dev/null | head -1 || true)
fi

ADMIN_PATH="${OLD_ADMIN_PATH:-admin-$(head -c 8 /dev/urandom | base64 | tr -dc 'a-z0-9' | head -c 8)}"
SUB_PATH="${OLD_SUB_PATH:-sub-$(head -c 8 /dev/urandom | base64 | tr -dc 'a-z0-9' | head -c 8)}"
JSON_PATH="${OLD_JSON_PATH:-json-$(head -c 8 /dev/urandom | base64 | tr -dc 'a-z0-9' | head -c 8)}"
CLASH_PATH="${OLD_CLASH_PATH:-clash-$(head -c 8 /dev/urandom | base64 | tr -dc 'a-z0-9' | head -c 8)}"
XHTTP_PATH="${OLD_XHTTP_PATH:-api/v$(shuf -i 1-999 -n 1)}"

CLIENT_ID=$(cat /proc/sys/kernel/random/uuid)
SUB_ID=$(head -c 16 /dev/urandom | md5sum | head -c 16)
CLIENT_SUFFIX=$(tr -dc 'a-z0-9' < /dev/urandom | head -c 10)
CLIENT_EMAIL="client-$CLIENT_SUFFIX"
XHTTP_REMARK=$(get_xhttp_remark)

echo -e "${G}=== Configuration Summary ===${N}"
echo -e "${Y}Domain:${N}      ${C}$DOMAIN${N}"
echo -e "${Y}Admin path:${N}  /$ADMIN_PATH/"
echo -e "${Y}Sub path:${N}    /$SUB_PATH/"
echo -e "${Y}JSON path:${N}   /$JSON_PATH/"
echo -e "${Y}Clash path:${N}  /$CLASH_PATH/"
echo -e "${Y}XHTTP path:${N}  /$XHTTP_PATH/"
echo -e "${Y}XHTTP remark:${N} $XHTTP_REMARK"
echo -e "${Y}XHTTP UUID:${N}  ${C}$CLIENT_ID${N}"
echo -e "${Y}Advanced XHTTP padding:${N} $XHTTP_ADVANCED_OBFS"
echo -e "${Y}VLESS Encryption:${N} enabled by default"
echo -e "${Y}XTLS flow:${N}   $VLESS_FLOW"
echo ""

echo -e "${G}[1/9]${N} Building images..."
# Build before touching any config so a failed GHCR pull/build cannot leave a
# half-migrated init.conf/users.json behind a still-running old container.
(cd "$SERVER_DIR" && docker compose build --pull 3xui lampac)
echo -e "  ${G}Images built${N}"

echo -e "${G}[2/9]${N} Preparing directories..."
mkdir -p "$SERVER_DIR/3x-ui/db"
# Mirror upstream 3x-ui v3.11.0 owner-only storage: 0700 dir / 0600 files
chmod 700 "$SERVER_DIR/3x-ui/db"
for f in "$XUI_DB_DIR/x-ui.db" "$XUI_DB_DIR/x-ui.db-wal" "$XUI_DB_DIR/x-ui.db-shm"; do
    if [ -e "$f" ]; then chmod 600 "$f"; fi
done
mkdir -p "$SERVER_DIR/caddy/data"
echo -e "  ${G}Done${N}"

echo -e "${G}[3/9]${N} Enabling BBR..."
ensure_bbr

echo -e "${G}[4/9]${N} Generating Caddyfile from template..."
if [ ! -f "$SERVER_DIR/Caddyfile.template" ]; then
    echo -e "${R}[ERROR]${N} Caddyfile.template not found"
    exit 1
fi
rm -f "$SERVER_DIR/Caddyfile.pre-migration"
if [ -f "$SERVER_DIR/Caddyfile" ]; then
    cp -a "$SERVER_DIR/Caddyfile" "$SERVER_DIR/Caddyfile.pre-migration"
fi
cp "$SERVER_DIR/Caddyfile.template" "$SERVER_DIR/Caddyfile"
sed -i "s|\$DOMAIN|$DOMAIN|g" "$SERVER_DIR/Caddyfile"
sed -i "s|\$ADMIN_PATH|$ADMIN_PATH|g" "$SERVER_DIR/Caddyfile"
sed -i "s|\$SUB_PATH|$SUB_PATH|g" "$SERVER_DIR/Caddyfile"
sed -i "s|\$JSON_PATH|$JSON_PATH|g" "$SERVER_DIR/Caddyfile"
sed -i "s|\$CLASH_PATH|$CLASH_PATH|g" "$SERVER_DIR/Caddyfile"
sed -i "s|\$XHTTP_PATH|$XHTTP_PATH|g" "$SERVER_DIR/Caddyfile"
echo -e "  ${G}Domain and paths updated${N}"

echo -e "${G}[5/9]${N} Generating Caddy bcrypt hash..."
read -s -p "Enter password for web basic_auth: " WEB_PASSWORD
echo ""
if ! command -v docker &> /dev/null; then
    echo -e "${R}[ERROR]${N} Docker not found. Install Docker first."
    exit 1
fi
BCRYPT_HASH=$(docker run --rm -i caddy caddy hash-password <<< "$WEB_PASSWORD" 2>/dev/null) || {
    echo -e "${R}[ERROR]${N} Failed to generate bcrypt hash"
    [ -f "$SERVER_DIR/Caddyfile.pre-migration" ] && cp -a "$SERVER_DIR/Caddyfile.pre-migration" "$SERVER_DIR/Caddyfile"
    exit 1
}
sed -i "s|\$WEB_PASSWORD_HASH|$BCRYPT_HASH|g" "$SERVER_DIR/Caddyfile"
echo -e "  ${G}Caddy bcrypt hash updated${N}"

# Validate the rendered config before anything starts, so a broken Caddyfile
# cannot pass the installer silently and leave Caddy crash-looping.
CADDY_IMAGE=$(tr -d '\r' < "$SERVER_DIR/docker-compose.yml" | awk '$1 == "image:" && $2 ~ /^caddy:/ { print $2; exit }')
if [ -z "$CADDY_IMAGE" ]; then
    echo -e "${R}[ERROR]${N} Could not read the pinned caddy image from docker-compose.yml"
    exit 1
fi
CADDY_VALIDATE_OUT=$(docker run --rm -v "$SERVER_DIR/Caddyfile:/etc/caddy/Caddyfile:ro" "$CADDY_IMAGE" caddy validate --config /etc/caddy/Caddyfile 2>&1) || {
    echo -e "${R}[ERROR]${N} Caddyfile validation failed:"
    echo "$CADDY_VALIDATE_OUT" | sed 's/^/    /'
    [ -f "$SERVER_DIR/Caddyfile.pre-migration" ] && cp -a "$SERVER_DIR/Caddyfile.pre-migration" "$SERVER_DIR/Caddyfile"
    exit 1
}
echo -e "  ${G}Caddyfile is valid${N}"

echo -e "${G}[6/9]${N} Configuring firewall..."
# On RHEL-family, firewalld and iptables-services conflict at runtime and
# stopping firewalld wipes live rules — so disable it BEFORE applying ours.
if { command -v dnf >/dev/null 2>&1 || command -v yum >/dev/null 2>&1; } && command -v systemctl >/dev/null 2>&1; then
    if systemctl is-active --quiet firewalld 2>/dev/null; then
        systemctl stop firewalld 2>/dev/null || true
        echo -e "  ${Y}firewalld stopped${N}"
    fi
    if systemctl is-enabled --quiet firewalld 2>/dev/null; then
        systemctl disable firewalld 2>/dev/null || true
        echo -e "  ${Y}firewalld disabled (conflicts with iptables)${N}"
    fi
fi
iptables -P INPUT ACCEPT
iptables -F
iptables -A INPUT -m state --state RELATED,ESTABLISHED -j ACCEPT
iptables -A INPUT -p tcp --dport 22 -j ACCEPT
iptables -A INPUT -p tcp --dport 80 -j ACCEPT
iptables -A INPUT -p tcp --dport 443 -j ACCEPT
iptables -A INPUT -p udp --dport 443 -j ACCEPT
iptables -A INPUT -i lo -j ACCEPT
iptables -P INPUT DROP

# Configure IPv6 only when the host has a global IPv6 address.  Missing IPv6
# tooling or an address must leave the existing IPv6 firewall untouched.
if command -v ip >/dev/null 2>&1 && command -v ip6tables >/dev/null 2>&1 \
    && ip -6 addr show scope global 2>/dev/null | grep -qE 'inet6 [^[:space:]]+ scope global'; then
    ip6tables -P INPUT ACCEPT
    ip6tables -F INPUT
    ip6tables -A INPUT -i lo -j ACCEPT
    ip6tables -A INPUT -m state --state RELATED,ESTABLISHED -j ACCEPT
    ip6tables -A INPUT -p ipv6-icmp -j ACCEPT
    ip6tables -A INPUT -p tcp --dport 22 -j ACCEPT
    ip6tables -A INPUT -p tcp --dport 80 -j ACCEPT
    ip6tables -A INPUT -p tcp --dport 443 -j ACCEPT
    ip6tables -A INPUT -p udp --dport 443 -j ACCEPT
    ip6tables -P INPUT DROP
    IPV6_FIREWALL_CONFIGURED=true
    echo -e "  ${G}IPv6 firewall configured${N}"
else
    echo -e "  ${Y}IPv6 firewall skipped (no global IPv6 address or IPv6 tooling unavailable)${N}"
fi
persist_firewall
echo -e "  ${G}Firewall configured${N}"

echo -e "${G}[7/9]${N} Configuring Lampac (QRAuth)..."
mkdir -p "$SERVER_DIR/lampac"/{config,database,cache,mods}

if docker ps --format '{{.Names}}' | grep -qx lampac; then
    LAMPAC_WAS_RUNNING=true
fi

LAMPAC_SKIP_JSON='["Catalog","Tracks","Transcoding","WebLog","CacheMedia","ForkPlayerXML","MsxNative","Potok","TorrServer","TelegramAuth","TelegramAuthBot","SeriesNotify","OidcAuth"]'
LAMPAC_SHARED_PASSWD=$(lampac_read '.accsdb.shared_passwd')
if [ "${#LAMPAC_SHARED_PASSWD}" -lt 32 ]; then
    LAMPAC_SHARED_PASSWD=$(head -c 32 /dev/urandom | md5sum | head -c 32)
fi

USERS_NONEMPTY=false
if [ -f "$LAMPAC_CONF_DIR/users.json" ] && jq -e 'type == "array" and length > 0' "$LAMPAC_CONF_DIR/users.json" >/dev/null 2>&1; then
    USERS_NONEMPTY=true
fi
RESET_USERS=false
case "$LAMPAC_STATE" in
    FRESH|LEGACY)
        RESET_USERS=true
        ;;
    UNCONFIGURED)
        if [ "$USERS_NONEMPTY" = true ]; then
            read -p "Lampac users.json is not empty. Reset it for QRAuth? [y/N]: " RESET_LAMPAC_USERS
            case "${RESET_LAMPAC_USERS:-n}" in
                y|Y|yes|YES|Yes) RESET_USERS=true ;;
                *) echo -e "  ${Y}Keeping existing users.json (backup is still created).${N}" ;;
            esac
        else
            RESET_USERS=true
        fi
        ;;
esac

cd "$SERVER_DIR"
LAMPAC_ROLLBACK_ARMED=true
trap lampac_rollback ERR
docker compose stop lampac >/dev/null 2>&1 || true

LAMPAC_BACKUP_DIR="/root/serv-lampac-backup-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$LAMPAC_BACKUP_DIR"
chmod 700 "$LAMPAC_BACKUP_DIR"
for f in init.conf passwd users.json; do
    [ -f "$LAMPAC_CONF_DIR/$f" ] && cp -a "$LAMPAC_CONF_DIR/$f" "$LAMPAC_BACKUP_DIR/$f"
done
if [ -f "$SERVER_DIR/Caddyfile.pre-migration" ]; then
    cp -a "$SERVER_DIR/Caddyfile.pre-migration" "$LAMPAC_BACKUP_DIR/Caddyfile"
elif [ -f "$SERVER_DIR/Caddyfile" ]; then
    cp -a "$SERVER_DIR/Caddyfile" "$LAMPAC_BACKUP_DIR/Caddyfile"
fi
[ -d "$SERVER_DIR/lampac/database" ] && cp -a "$SERVER_DIR/lampac/database" "$LAMPAC_BACKUP_DIR/database"
[ -f "$SERVER_DIR/lampac/config/current.conf" ] && cp -a "$SERVER_DIR/lampac/config/current.conf" "$LAMPAC_BACKUP_DIR/current.conf"
docker cp lampac:/lampac/current.conf "$LAMPAC_BACKUP_DIR/current.conf" >/dev/null 2>&1 || true
cp -a "$SERVER_DIR/docker-compose.yml" "$SERVER_DIR/setup.sh" "$LAMPAC_BACKUP_DIR/"
[ -f "$SERVER_DIR/Caddyfile" ] && cp -a "$SERVER_DIR/Caddyfile" "$LAMPAC_BACKUP_DIR/Caddyfile.new"
git -C "$SERVER_DIR" rev-parse HEAD > "$LAMPAC_BACKUP_DIR/git-head.txt" 2>/dev/null || true
docker image inspect lampac-fork:7307e6c > "$LAMPAC_BACKUP_DIR/lampac-fork-inspect.json" 2>/dev/null || true
if docker image inspect lampac-fork:7307e6c >/dev/null 2>&1; then
    docker save -o "$LAMPAC_BACKUP_DIR/lampac-fork-7307e6c.tar" lampac-fork:7307e6c
    gzip -f "$LAMPAC_BACKUP_DIR/lampac-fork-7307e6c.tar"
    gzip -t "$LAMPAC_BACKUP_DIR/lampac-fork-7307e6c.tar.gz"
else
    echo -e "${Y}Warning:${N} old image lampac-fork:7307e6c is not present; rollback to the old behavior is limited."
fi
echo -e "  ${G}Backup written: $LAMPAC_BACKUP_DIR${N}"

if [ "$LAMPAC_STATE" != "QRAUTH" ]; then
    LAMPAC_INIT_JSON=$(jq -n \
      --arg bot_token "$LAMPAC_BOT_TOKEN" \
      --arg bot_username "$LAMPAC_BOT_USERNAME" \
      --argjson admins "$LAMPAC_ADMIN_IDS_JSON" \
      --arg shared_passwd "$LAMPAC_SHARED_PASSWD" \
      --argjson skip "$LAMPAC_SKIP_JSON" \
      '{
        listen: {ip:"127.0.0.1", port:9118},
        openstat: {enable: true},
        BaseModule: {SkipModules: $skip},
        accsdb: {enable: true, shared_passwd: $shared_passwd, shared_daytime: 365},
        QRAuthBot: {
          enable: true,
          bot_token: $bot_token,
          admin_ids: $admins,
          users_file_path: "users.json",
          log_path: "tgbot.log"
        },
        DenyPage: {
          tg_target: ("@" + $bot_username),
          show_qr: true,
          page_title: "Вход в Lampa",
          page_subtitle: "Войдите через Telegram или по паролю.",
          poster_wall: true,
          poster_source: "trending"
        },
        KnownProxies: [{ip:"127.0.0.1",prefixLength:8}]
      }')

    printf '%s\n' "$LAMPAC_INIT_JSON" > "$LAMPAC_CONF_DIR/init.conf.tmp"
    jq -e '
      .openstat.enable == true and
      .accsdb.enable == true and
      (.accsdb.shared_passwd | type == "string" and length >= 32) and
      .accsdb.shared_daytime == 365 and
      .QRAuthBot.enable == true and
      (.QRAuthBot.bot_token | test("^[0-9]+:[A-Za-z0-9_-]{30,}$")) and
      (.QRAuthBot.admin_ids | type == "array" and length > 0 and all(.[]; type == "number")) and
      .QRAuthBot.users_file_path == "users.json" and
      .QRAuthBot.log_path == "tgbot.log" and
      (.DenyPage.tg_target | test("^@[A-Za-z0-9_]{4,64}$")) and
      (.BaseModule.SkipModules | index("QRAuth") | not) and
      (.BaseModule.SkipModules | index("TelegramAuth")) and
      (.BaseModule.SkipModules | index("TelegramAuthBot")) and
      (.BaseModule.SkipModules | index("OidcAuth")) and
      ((.LampaWeb.telegramAuthGate // {}) | (.enabled // false) == false) and
      (has("TelegramAuth") | not)
    ' "$LAMPAC_CONF_DIR/init.conf.tmp" >/dev/null
    chmod 600 "$LAMPAC_CONF_DIR/init.conf.tmp"
    chown 1000:1000 "$LAMPAC_CONF_DIR/init.conf.tmp"
    mv "$LAMPAC_CONF_DIR/init.conf.tmp" "$LAMPAC_CONF_DIR/init.conf"
    echo -e "  ${G}init.conf written${N}"
else
    echo -e "  ${Y}Keeping existing QRAuth init.conf and users.json${N}"
fi

if [ ! -f "$LAMPAC_CONF_DIR/passwd" ]; then
    head -c 32 /dev/urandom | md5sum | head -c 32 > "$LAMPAC_CONF_DIR/passwd.tmp"
    chmod 600 "$LAMPAC_CONF_DIR/passwd.tmp"
    chown 1000:1000 "$LAMPAC_CONF_DIR/passwd.tmp"
    mv "$LAMPAC_CONF_DIR/passwd.tmp" "$LAMPAC_CONF_DIR/passwd"
    echo -e "  ${G}root passwd generated${N}"
fi

if [ ! -f "$LAMPAC_CONF_DIR/users.json" ] || [ "$RESET_USERS" = true ]; then
    printf '[]\n' > "$LAMPAC_CONF_DIR/users.json.tmp"
    jq -e 'type == "array"' "$LAMPAC_CONF_DIR/users.json.tmp" >/dev/null
    chmod 600 "$LAMPAC_CONF_DIR/users.json.tmp"
    chown 1000:1000 "$LAMPAC_CONF_DIR/users.json.tmp"
    mv "$LAMPAC_CONF_DIR/users.json.tmp" "$LAMPAC_CONF_DIR/users.json"
    echo -e "  ${G}users.json reset${N}"
fi

chown -R 1000:1000 "$SERVER_DIR/lampac"
chmod 600 "$LAMPAC_CONF_DIR/init.conf" "$LAMPAC_CONF_DIR/passwd" "$LAMPAC_CONF_DIR/users.json"
echo -e "  ${G}permissions set (uid 1000, secrets 600)${N}"

echo -e "${G}[8/9]${N} Starting services..."
cd "$SERVER_DIR"
docker compose up -d --remove-orphans
if ! docker compose exec -T caddy caddy reload --config /etc/caddy/Caddyfile >/dev/null 2>&1; then
    docker compose up -d --force-recreate caddy
fi
LAMPAC_HEALTH=""
for _ in $(seq 1 30); do
    LAMPAC_HEALTH=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' lampac 2>/dev/null || true)
    [ "$LAMPAC_HEALTH" = "healthy" ] && break
    sleep 2
done
if [ "$LAMPAC_HEALTH" != "healthy" ]; then
    echo -e "${R}[ERROR]${N} lampac did not become healthy (status: ${LAMPAC_HEALTH:-unknown})"
    false
fi
LAMPAC_ROLLBACK_ARMED=false
trap - ERR
rm -f "$LAMPAC_CONF_DIR"/*.tmp
rm -f "$SERVER_DIR/Caddyfile.pre-migration"
echo -e "  ${G}Services started${N}"

echo -e "${G}[9/9]${N} Configuring 3x-ui inbound, Host, and client via API..."
echo "  Waiting for 3x-ui to be ready (max 60s)..."
MAX_RETRIES=30
RETRY_COUNT=0
until curl -s -o /dev/null -w "%{http_code}" http://127.0.0.1:2053/csrf-token | grep -q "200"; do
    sleep 2
    RETRY_COUNT=$((RETRY_COUNT+1))
    if [ $RETRY_COUNT -ge $MAX_RETRIES ]; then
        echo -e "${R}[ERROR]${N} 3x-ui failed to start in time"
        exit 1
    fi
done

COOKIE_FILE=$(mktemp)

echo "  Getting CSRF token..."
CSRF_TOKEN=$(csrf_token)
if [ -z "$CSRF_TOKEN" ]; then
    echo -e "${R}[ERROR]${N} Failed to get CSRF token"
    rm "$COOKIE_FILE"
    exit 1
fi

echo "  Logging in to the 3x-ui panel..."
XUI_CURRENT_USER=""
XUI_CURRENT_PASS=""
if xui_login "admin" "admin"; then
    # Images up to v3.10.2 still seed the default account.
    XUI_CURRENT_USER="admin"
    XUI_CURRENT_PASS="admin"
else
    # 3x-ui v3.11.0+ no longer seeds admin/admin: the panel creates a random
    # first user and prints it once, so the seeded credentials are unknown.
    # Try the requested ones first (no mutation), then set them through the
    # panel CLI, which creates or updates the first panel user.
    echo "  Panel has no default account (3x-ui v3.11.0+) — checking the requested credentials..."
    CLI_OUT=""
    CLI_TRIES=0
    until xui_login "$XUI_USER" "$XUI_PASS"; do
        CLI_TRIES=$((CLI_TRIES + 1))
        if [ "$CLI_TRIES" -ge 3 ]; then
            echo -e "${R}[ERROR]${N} Could not set the panel credentials inside the container: ${CLI_OUT:-no output}"
            echo -e "${Y}Hint:${N} run 'docker exec 3xui_app /app/x-ui setting -username <user> -password <pass>' manually, then re-run."
            rm "$COOKIE_FILE"
            exit 1
        fi
        # The CLI prints failures on stdout and still exits 0, so the login
        # attempt below is the real check. The panel may hold the SQLite write
        # lock, hence the retries.
        CLI_OUT=$(docker exec 3xui_app /app/x-ui setting -username "$XUI_USER" -password "$XUI_PASS" 2>&1) || true
        sleep 2
    done
    XUI_CURRENT_USER="$XUI_USER"
    XUI_CURRENT_PASS="$XUI_PASS"
fi

echo "  Checking Hosts API compatibility..."
HOSTS_PREFLIGHT_RESP=$(xui_get_json "http://127.0.0.1:2053/panel/api/hosts/list") || true
if ! echo "$HOSTS_PREFLIGHT_RESP" | jq_success; then
    MSG=$(echo "$HOSTS_PREFLIGHT_RESP" | jq -r '.msg // empty' 2>/dev/null || true)
    MSG=${MSG:-"Hosts API unavailable or unsupported"}
    echo -e "${R}[ERROR]${N} Hosts API preflight failed: $MSG"
    echo -e "${R}[ERROR]${N} This installer requires 3x-ui v3.5.0+ with grouped /panel/api/hosts support."
    rm "$COOKIE_FILE"
    exit 1
fi
echo -e "  ${G}Hosts API available${N}"

# Refuse to install over an existing XHTTP backend inbound: the steps below
# generate a fresh VLESS Encryption pair and would add a duplicate inbound
# with different keys, which existing clients would not use.
EXISTING_RESP=$(xui_get_json "http://127.0.0.1:2053${API_PREFIX}/panel/api/inbounds/list" || true)
EXISTING_XHTTP_COUNT=$(printf '%s' "$EXISTING_RESP" | xhttp_inbound_candidate_count 2>/dev/null || true)
if [ -z "$EXISTING_XHTTP_COUNT" ]; then
    echo -e "${R}[ERROR]${N} Failed to list existing inbounds via API"
    rm -f "$COOKIE_FILE"
    exit 1
fi
if [ "$EXISTING_XHTTP_COUNT" != "0" ]; then
    echo -e "${R}[ERROR]${N} Existing XHTTP inbound(s) found ($EXISTING_XHTTP_COUNT) — the full installer refuses to add a second backend inbound with new keys."
    echo "  This server already has an installation. Use '$0 add-client' to add a client to the existing inbound."
    rm -f "$COOKIE_FILE"
    exit 1
fi

# 1. Generate VLESS Encryption pair for inbound settings.
# 3x-ui stores both the server decryption and the client encryption strings at
# inbound settings level; subscriptions read settings.encryption from there.
echo "  Generating VLESS Encryption pair..."
if ! generate_vlessenc_pair; then
    rm "$COOKIE_FILE"
    exit 1
fi
echo -e "  ${G}VLESS Encryption enabled${N} (${VLESS_FLOW})"

# 1. Add XHTTP Backend (UDS @uds_xhttp, port 0)
echo "  Adding XHTTP Backend inbound..."
XHTTP_PAYLOAD=$(build_xhttp_payload "$XHTTP_PATH" "$XHTTP_ADVANCED_OBFS" "$VLESS_SERVER_DECRYPTION" "$VLESS_CLIENT_ENCRYPTION" "$XHTTP_REMARK")
XHTTP_RESP=$(xui_json "http://127.0.0.1:2053/panel/api/inbounds/add" "$XHTTP_PAYLOAD") || true
if ! echo "$XHTTP_RESP" | jq_success; then
    echo -e "${R}[ERROR]${N} XHTTP Backend creation failed"
    rm "$COOKIE_FILE"
    exit 1
fi
XHTTP_ID=$(echo "$XHTTP_RESP" | jq -r '.obj.id // empty')
if ! [[ "$XHTTP_ID" =~ ^[0-9]+$ ]]; then
    echo -e "${R}[ERROR]${N} XHTTP Backend creation returned invalid inbound id: ${XHTTP_ID:-empty}"
    rm "$COOKIE_FILE"
    exit 1
fi

# 2. Create public Host group for subscription rendering
echo "  Creating public Host group..."
HOST_PAYLOAD=$(build_host_payload "$XHTTP_ID" "$DOMAIN")
HOST_ADD_RESP=$(xui_json "http://127.0.0.1:2053/panel/api/hosts/add" "$HOST_PAYLOAD") || true
if ! echo "$HOST_ADD_RESP" | jq -e \
    --argjson inbound_id "$XHTTP_ID" \
    --arg domain "$DOMAIN" '
    .success == true
    and ((.obj | type) == "array")
    and ((.obj | length) == 1)
    and ((.obj[0].id // 0) != 0)
    and (((.obj[0].groupId // "") | length) > 0)
    and (.obj[0].inboundId == $inbound_id)
    and (.obj[0].address == $domain)
    and (.obj[0].port == 443)
    and (.obj[0].security == "tls")
    and (.obj[0].overrideSniFromAddress == true)
    and (.obj[0].fingerprint == "chrome")
    and (((.obj[0].alpn // []) | index("h2")) != null)
    and (((.obj[0].alpn // []) | index("http/1.1")) != null)
    and (.obj[0].path == "")
' >/dev/null 2>&1; then
    MSG=$(echo "$HOST_ADD_RESP" | jq -r '.msg // empty' 2>/dev/null || true)
    MSG=${MSG:-"invalid Hosts API add response"}
    echo -e "${R}[ERROR]${N} Host group creation failed: $MSG"
    rm "$COOKIE_FILE"
    exit 1
fi
HOST_GROUP_ID=$(echo "$HOST_ADD_RESP" | jq -r '.obj[0].groupId')

HOST_READBACK_RESP=$(xui_get_json "http://127.0.0.1:2053/panel/api/hosts/byInbound/$XHTTP_ID") || true
if ! echo "$HOST_READBACK_RESP" | jq -e \
    --argjson inbound_id "$XHTTP_ID" \
    --arg group_id "$HOST_GROUP_ID" \
    --arg domain "$DOMAIN" \
    --arg host "$DOMAIN:443" '
    .success == true
    and ((.obj | type) == "array")
    and (
        [.obj[]? | select(
            (.groupId == $group_id)
            and (((.inboundIds // []) | index($inbound_id)) != null)
            and (((.hosts // []) | index($host)) != null)
            and (.isDisabled == false)
            and (.port == 443)
            and (.security == "tls")
            and (.overrideSniFromAddress == true)
            and (.fingerprint == "chrome")
            and ((.alpn // []) | index("h2") != null)
            and ((.alpn // []) | index("http/1.1") != null)
            and (.path == "")
        )] | length > 0
    )
' >/dev/null 2>&1; then
    echo -e "${R}[ERROR]${N} Host readback validation failed for inbound $XHTTP_ID and domain $DOMAIN"
    rm "$COOKIE_FILE"
    exit 1
fi
echo -e "  ${G}Public Host group created${N}"

# 3. Create subscription client and attach to XHTTP inbound
echo "  Creating subscription client..."
CLIENT_PAYLOAD=$(build_client_payload "$CLIENT_EMAIL" "$CLIENT_ID" "$SUB_ID" "$VLESS_FLOW" "$XHTTP_ID")
CLIENT_RESPONSE=$(xui_json "http://127.0.0.1:2053/panel/api/clients/add" "$CLIENT_PAYLOAD")
if ! echo "$CLIENT_RESPONSE" | jq_success; then
    echo -e "${R}[ERROR]${N} Subscription client creation failed"
    rm "$COOKIE_FILE"
    exit 1
fi
echo -e "  ${G}Subscription client created${N}"

# 4. Configure subscription and panel settings (before credential change, session still valid)
echo "  Configuring panel and subscription settings..."
ALL_SETTINGS_RESP=$(xui_json "http://127.0.0.1:2053/panel/api/setting/all" "{}")
if ! echo "$ALL_SETTINGS_RESP" | jq_success; then
    MSG=$(echo "$ALL_SETTINGS_RESP" | jq -r '.msg // "unknown error"' 2>/dev/null)
    echo -e "${R}[ERROR]${N} Failed to fetch current settings: $MSG"
    rm "$COOKIE_FILE"
    exit 1
fi
XHTTP_XMUX=''

UPDATED_SETTINGS=$(echo "$ALL_SETTINGS_RESP" | jq -c \
    --arg web_base_path "/$ADMIN_PATH/" \
    --arg sub_path "/$SUB_PATH/" \
    --arg json_path "/$JSON_PATH/" \
    --arg clash_path "/$CLASH_PATH/" \
    --arg sub_uri "https://$DOMAIN/$SUB_PATH/" \
    --arg sub_json_uri "https://$DOMAIN/$JSON_PATH/" \
    --arg sub_clash_uri "https://$DOMAIN/$CLASH_PATH/" \
    --arg sub_json_mux "$XHTTP_XMUX" \
    '.obj
     | .webBasePath = $web_base_path
     | .subEnable = true
     | .subPath = $sub_path
     | .subURI = $sub_uri
     | .subJsonEnable = true
     | .subJsonPath = $json_path
     | .subJsonURI = $sub_json_uri
     | .subJsonMux = $sub_json_mux
     | .subClashEnable = true
     | .subClashPath = $clash_path
     | .subClashURI = $sub_clash_uri
     | .webListen = "127.0.0.1"')
SETTINGS_RESP=$(xui_json "http://127.0.0.1:2053/panel/api/setting/update" "$UPDATED_SETTINGS")
if echo "$SETTINGS_RESP" | jq_success; then
    echo -e "  ${G}Panel and subscription configured${N}"
else
    MSG=$(echo "$SETTINGS_RESP" | jq -r '.msg // "unknown error"' 2>/dev/null)
    echo -e "${Y}Warning:${N} Failed to configure panel settings ($MSG)"
fi

# 5. Update 3x-ui credentials to user-provided values (if they differ from the current ones)
if [ "$XUI_CURRENT_USER" != "$XUI_USER" ] || [ "$XUI_CURRENT_PASS" != "$XUI_PASS" ]; then
    echo "  Updating 3x-ui credentials..."
    CRED_PAYLOAD=$(jq -nc \
        --arg old_username "$XUI_CURRENT_USER" \
        --arg old_password "$XUI_CURRENT_PASS" \
        --arg new_username "$XUI_USER" \
        --arg new_password "$XUI_PASS" \
        '{oldUsername:$old_username,oldPassword:$old_password,newUsername:$new_username,newPassword:$new_password}')
    CRED_RESP=$(xui_json "http://127.0.0.1:2053/panel/api/setting/updateUser" "$CRED_PAYLOAD")
    if echo "$CRED_RESP" | jq_success; then
        echo -e "  ${G}Credentials updated${N}"
        # Re-login with new credentials so restart call below uses a valid session
        if ! xui_login "$XUI_USER" "$XUI_PASS"; then
            echo -e "${Y}Warning:${N} Re-login after credential change failed"
        fi
    else
        MSG=$(echo "$CRED_RESP" | jq -r '.msg // "unknown error"' 2>/dev/null)
        echo -e "${Y}Warning:${N} Failed to update credentials ($MSG)"
    fi
fi

# 6. Restart panel to apply settings
echo "  Checkpointing DB WAL..."
if [ -f "$XUI_DB_PATH" ]; then
    sqlite3 "$XUI_DB_PATH" "PRAGMA wal_checkpoint;" 2>/dev/null || echo -e "  ${Y}Warning:${N} WAL checkpoint failed — DB not readable ($XUI_DB_PATH)"
fi
echo "  Restarting panel..."
CSRF=$(csrf_token)
curl -s --max-time 10 -b "$COOKIE_FILE" -c "$COOKIE_FILE" -X POST "http://127.0.0.1:2053/panel/api/setting/restartPanel" \
    -H "Content-Type: application/json" \
    -H "X-Requested-With: XMLHttpRequest" \
    -H "X-CSRF-Token: $CSRF" \
    -d "{}" > /dev/null || true
sleep 3

rm "$COOKIE_FILE"
echo -e "  ${G}Inbound, Host, and subscription configured via API${N}"

echo -e "${G}Done.${N}"

print_summary
