#!/bin/bash
set -e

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

jq_success() {
    jq -e '.success == true' >/dev/null 2>&1
}

jq_all_success() {
    jq -s -e 'length > 0 and all(.[]; .success == true)' >/dev/null 2>&1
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

generate_vlessenc_pair() {
    local resp pair dec enc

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

show_status() {
    print_banner
    echo -e "${B}Docker Containers:${N}"
    local names="caddy 3xui_app"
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
}

show_help() {
    echo -e "${B}Usage:${N} $0 [command]"
    echo ""
    echo "Commands:"
    echo -e "  (no args)      ${C}Full installation${N}  — setup everything from scratch"
    echo -e "  ${C}add-client${N}     ${Y}Add new client${N}      — add a client to existing installation"
    echo -e "  ${C}status${N}         ${Y}Show status${N}         — display current configuration"
    echo -e "  ${C}help${N}           ${Y}Show help${N}"
    echo ""
    echo -e "${B}Examples:${N}"
    echo -e "  $0                    # Full install"
    echo -e "  $0 add-client         # Add new client"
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
echo -e "${Y}--- Lampac (Lampa media) Telegram gate ---${N}"
read -s -p "Lampac Telegram bot token (from @BotFather): " LAMPAC_BOT_TOKEN; echo
read -p "Lampac Telegram bot username (e.g. relampac_bot) [relampac_bot]: " LAMPAC_BOT_USERNAME
LAMPAC_BOT_USERNAME=${LAMPAC_BOT_USERNAME:-relampac_bot}
read -p "Owner Telegram ID (numeric, optional): " LAMPAC_OWNER_ID
if [ -n "$LAMPAC_OWNER_ID" ]; then
    [[ "$LAMPAC_OWNER_ID" =~ ^[0-9]+$ ]] || { echo -e "${R}[ERROR]${N} Owner Telegram ID must be numeric"; exit 1; }
    OWNER_JSON="[$LAMPAC_OWNER_ID]"
else
    OWNER_JSON="[]"
fi
[[ "$LAMPAC_BOT_TOKEN" =~ ^[0-9]+:[A-Za-z0-9_-]{30,}$ ]] || { echo -e "${R}[ERROR]${N} Invalid bot token (expected <id>:<secret>)"; exit 1; }
[[ "$LAMPAC_BOT_USERNAME" =~ ^[A-Za-z0-9_]{4,64}$ ]] || { echo -e "${R}[ERROR]${N} Invalid bot username"; exit 1; }
LAMPAC_SERVICE_NAME="Lampac"
echo -e "${Y}---------------------------------------------${N}"
echo ""

echo -e "${Y}--- Client Configuration ---${N}"

read -p "Enable advanced XHTTP padding obfuscation (padding needs Xray-core v26.6.1+; the full profile needs v26.6.22+)? [y/N]: " XHTTP_OBFS_CHOICE
case "${XHTTP_OBFS_CHOICE:-n}" in
    y|Y|yes|YES|Yes) XHTTP_ADVANCED_OBFS=true ;;
    *) XHTTP_ADVANCED_OBFS=false ;;
esac
echo ""

ADMIN_PATH="admin-$(head -c 8 /dev/urandom | base64 | tr -dc 'a-z0-9' | head -c 8)"
SUB_PATH="sub-$(head -c 8 /dev/urandom | base64 | tr -dc 'a-z0-9' | head -c 8)"
JSON_PATH="json-$(head -c 8 /dev/urandom | base64 | tr -dc 'a-z0-9' | head -c 8)"
CLASH_PATH="clash-$(head -c 8 /dev/urandom | base64 | tr -dc 'a-z0-9' | head -c 8)"
XHTTP_PATH="api/v$(shuf -i 1-999 -n 1)"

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

echo -e "${G}[1/9]${N} Preparing directories..."
mkdir -p "$SERVER_DIR/3x-ui/db"
# Mirror upstream 3x-ui v3.11.0 owner-only storage: 0700 dir / 0600 files
chmod 700 "$SERVER_DIR/3x-ui/db"
for f in "$XUI_DB_DIR/x-ui.db" "$XUI_DB_DIR/x-ui.db-wal" "$XUI_DB_DIR/x-ui.db-shm"; do
    if [ -e "$f" ]; then chmod 600 "$f"; fi
done
mkdir -p "$SERVER_DIR/caddy/data"
echo -e "  ${G}Done${N}"

echo -e "${G}[2/9]${N} Enabling BBR..."
if ! grep -q "net.core.default_qdisc=fq" /etc/sysctl.conf; then
    echo "net.core.default_qdisc=fq" | tee -a /etc/sysctl.conf
    echo "net.ipv4.tcp_congestion_control=bbr" | tee -a /etc/sysctl.conf
    sysctl -p >/dev/null 2>&1
fi
echo -e "  ${G}BBR enabled${N}"

echo -e "${G}[3/9]${N} Generating Caddyfile from template..."
if [ ! -f "$SERVER_DIR/Caddyfile.template" ]; then
    echo -e "${R}[ERROR]${N} Caddyfile.template not found"
    exit 1
fi
cp "$SERVER_DIR/Caddyfile.template" "$SERVER_DIR/Caddyfile"
sed -i "s|\$DOMAIN|$DOMAIN|g" "$SERVER_DIR/Caddyfile"
sed -i "s|\$ADMIN_PATH|$ADMIN_PATH|g" "$SERVER_DIR/Caddyfile"
sed -i "s|\$SUB_PATH|$SUB_PATH|g" "$SERVER_DIR/Caddyfile"
sed -i "s|\$JSON_PATH|$JSON_PATH|g" "$SERVER_DIR/Caddyfile"
sed -i "s|\$CLASH_PATH|$CLASH_PATH|g" "$SERVER_DIR/Caddyfile"
sed -i "s|\$XHTTP_PATH|$XHTTP_PATH|g" "$SERVER_DIR/Caddyfile"
echo -e "  ${G}Domain and paths updated${N}"

echo -e "${G}[4/9]${N} Generating Caddy bcrypt hash..."
read -s -p "Enter password for web basic_auth: " WEB_PASSWORD
echo ""
if ! command -v docker &> /dev/null; then
    echo -e "${R}[ERROR]${N} Docker not found. Install Docker first."
    exit 1
fi
BCRYPT_HASH=$(docker run --rm -i caddy caddy hash-password <<< "$WEB_PASSWORD" 2>/dev/null) || {
    echo -e "${R}[ERROR]${N} Failed to generate bcrypt hash"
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
    exit 1
}
echo -e "  ${G}Caddyfile is valid${N}"

echo -e "${G}[5/9]${N} Configuring firewall..."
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

echo -e "${G}[6/9]${N} Configuring Lampac media service (Telegram gate)..."
LAMPAC_CONF_DIR="$SERVER_DIR/lampac/config"
mkdir -p "$SERVER_DIR/lampac"/{config,database,cache,mods}

GENERATE_LAMPAC=true
if [ -f "$LAMPAC_CONF_DIR/init.conf" ]; then
    read -p "Lampac config already exists. Recreate? [y/N]: " RECREATE
    if [[ "$RECREATE" =~ ^[Yy]$ ]]; then GENERATE_LAMPAC=true; else GENERATE_LAMPAC=false; fi
fi

if [ "$GENERATE_LAMPAC" = true ]; then
    MUTATIONS_SECRET=$(head -c 32 /dev/urandom | md5sum | head -c 32)
    LAMPAC_PASSWD=$(head -c 32 /dev/urandom | md5sum | head -c 32)

    jq -n \
      --arg bot_token "$LAMPAC_BOT_TOKEN" \
      --arg bot_username "$LAMPAC_BOT_USERNAME" \
      --arg service_name "$LAMPAC_SERVICE_NAME" \
      --arg mutations "$MUTATIONS_SECRET" \
      --argjson owner "$OWNER_JSON" \
      '{
        listen: {ip:"127.0.0.1", port:9118},
        BaseModule: {SkipModules: ["Catalog","Tracks","Transcoding","WebLog","CacheMedia","ForkPlayerXML","MsxNative","Potok","TorrServer"]},
        accsdb: {enable: true},
        TelegramAuth: {
          enable: true,
          data_dir: "database/tgauth",
          mutations_api_secret: $mutations,
          owner_telegram_ids: $owner,
          auto_provision_users: false,
          auto_provision_role: "user",
          accsdb_sync_group_admin: 100,
          bot: {
            enable: true,
            token: $bot_token,
            username: $bot_username,
            display_name: $service_name,
            owner_telegram_ids: $owner
          }
        },
        KnownProxies: [{ip:"127.0.0.1",prefixLength:8}]
      }' > "$LAMPAC_CONF_DIR/init.conf"
    echo -e "  ${G}init.conf written${N}"

    echo "$LAMPAC_PASSWD" > "$LAMPAC_CONF_DIR/passwd"
    printf '[]' > "$LAMPAC_CONF_DIR/users.json"
    echo -e "  ${G}passwd + users.json written${N}"
else
    echo -e "  ${Y}Keeping existing Lampac config${N}"
fi

chown -R 1000:1000 "$SERVER_DIR/lampac"
[ -f "$LAMPAC_CONF_DIR/init.conf" ] && chmod 600 "$LAMPAC_CONF_DIR/init.conf"
[ -f "$LAMPAC_CONF_DIR/passwd" ] && chmod 600 "$LAMPAC_CONF_DIR/passwd"
echo -e "  ${G}permissions set (uid 1000, secrets 600)${N}"

echo -e "${G}[7/9]${N} Starting services..."
# Ensure the lampac fork submodule is present so `docker compose build` can
# use ./external/lampac as the build context.
git -C "$SERVER_DIR" submodule update --init external/lampac 2>/dev/null || git -C "$SERVER_DIR" submodule update --init --recursive 2>/dev/null || true
cd "$SERVER_DIR"
# Build before stopping the running stack, so a broken derived 3x-ui image
# (for example an upstream URL change that the sponsor patch refuses) cannot
# take a working installation down.
docker compose build 3xui lampac
docker compose down
docker compose up -d
echo -e "  ${G}Services started${N}"

echo -e "${G}[8/9]${N} Configuring 3x-ui inbound, Host, and client via API..."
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

echo -e "${G}[9/9] Done.${N}"

print_summary
