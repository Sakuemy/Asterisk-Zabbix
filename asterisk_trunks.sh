#!/bin/bash
# =============================================================================
# asterisk_trunks.sh - мониторинг транков FreePBX 14 (Asterisk 13) для Zabbix
#
# Список транков берётся из БД FreePBX (таблица trunks), состояние - из CLI
# Asterisk. Поддерживаются chan_sip, PJSIP и IAX2.
#
# Режимы:
#   (без аргумента) | json  - JSON для Zabbix (мастер-элемент asterisk.trunks.get)
#   table                   - человекочитаемая таблица (для ручной проверки)
#
# Статусы:
#   0 - Down (не зарегистрирован / недоступен)
#   1 - Up (Registered / qualify OK)
#   2 - Unknown (qualify выключен, нет данных)
#   3 - Disabled (транк отключён в FreePBX)
#
# Скрипт должен запускаться от root (через sudo), т.к. читает /etc/freepbx.conf
# и подключается к CLI Asterisk.
# =============================================================================

export LC_ALL=C
export PATH="$PATH:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

MODE="${1:-json}"
ASTERISK="${ASTERISK_BIN:-$(command -v asterisk)}"
FREEPBX_CONF="${FREEPBX_CONF:-/etc/freepbx.conf}"
CLI_TIMEOUT=10
SQL_TIMEOUT=10

fail() { echo "ZBX_NOTSUPPORTED: $*"; exit 1; }

[ "$(id -u)" -eq 0 ]          || fail "script must be run as root (use sudo)"
[ -n "$ASTERISK" ] && [ -x "$ASTERISK" ] || fail "asterisk binary not found"
[ -r "$FREEPBX_CONF" ]        || fail "$FREEPBX_CONF is not readable"
command -v mysql >/dev/null   || fail "mysql client not found"

cli() { timeout "$CLI_TIMEOUT" "$ASTERISK" -rx "$1" 2>/dev/null; }

cli "core show version" | grep -q '^Asterisk' \
    || fail "asterisk is not running or CLI is unavailable"

# --- параметры БД из /etc/freepbx.conf ---------------------------------------
conf() {
    sed -n "s/^[[:space:]]*\\\$amp_conf\[['\"]$1['\"]\][[:space:]]*=[[:space:]]*['\"]\(.*\)['\"][[:space:]]*;.*/\1/p" \
        "$FREEPBX_CONF" | head -n1
}
DBUSER=$(conf AMPDBUSER)
DBPASS=$(conf AMPDBPASS)
DBHOST=$(conf AMPDBHOST)
DBNAME=$(conf AMPDBNAME)
: "${DBHOST:=localhost}"
: "${DBNAME:=asterisk}"
[ -n "$DBUSER" ] || fail "cannot read AMPDBUSER from $FREEPBX_CONF"

SQL="SELECT t.trunkid, t.name, t.tech, t.channelid, COALESCE(t.disabled,'off'),
  COALESCE(CASE t.tech
    WHEN 'sip'   THEN (SELECT s.data FROM sip s   WHERE s.id = CONCAT('tr-reg-', t.trunkid) AND s.keyword = 'register'     LIMIT 1)
    WHEN 'pjsip' THEN (SELECT p.data FROM pjsip p WHERE p.id = t.trunkid                     AND p.keyword = 'registration' LIMIT 1)
    WHEN 'iax'   THEN (SELECT i.data FROM iax i   WHERE i.id = CONCAT('tr-reg-', t.trunkid) AND i.keyword = 'register'     LIMIT 1)
  END, '')
FROM trunks t ORDER BY t.trunkid;"

ROWS=$(MYSQL_PWD="$DBPASS" timeout "$SQL_TIMEOUT" mysql -h "$DBHOST" -u "$DBUSER" -N -B "$DBNAME" -e "$SQL" 2>/dev/null) \
    || fail "cannot read trunks from FreePBX database"

has_tech() { awk -F'\t' -v t="$1" '$3==t {f=1} END {exit !f}' <<<"$ROWS"; }

# --- таблица peer'ов: "имя статус latency" -----------------------------------
peers_table() {
    cli "$1" | awk '
        match($0, /(OK \([0-9]+ ms\)|LAGGED \([0-9]+ ms\)|UNREACHABLE|UNKNOWN|Unmonitored)/) {
            st = substr($0, RSTART, RLENGTH); lat = -1
            if (match(st, /[0-9]+/)) lat = substr(st, RSTART, RLENGTH)
            sub(/ .*/, "", st)
            split($1, a, "/")
            print a[1], st, lat
        }'
}

SIP_PEERS=""; SIP_REG=""; PJ_REG=""; PJ_CONT=""; IAX_PEERS=""
if has_tech sip;   then SIP_PEERS=$(peers_table "sip show peers"); SIP_REG=$(cli "sip show registry"); fi
if has_tech pjsip; then PJ_REG=$(cli "pjsip show registrations"); PJ_CONT=$(cli "pjsip show contacts"); fi
if has_tech iax;   then IAX_PEERS=$(peers_table "iax2 show peers"); fi

# активные каналы по транкам: "имя количество"
CALLS=$(cli "core show channels concise" | awk -F'!' '
    { c = $1; sub(/^[^\/]*\//, "", c); sub(/-[0-9a-fA-F]+$/, "", c); n[c]++ }
    END { for (k in n) print k, n[k] }')

# --- вспомогательные функции -------------------------------------------------
json_escape() {
    local s=$1
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    s=${s//$'\t'/ }
    printf '%s' "$s"
}

# register-строка chan_sip: [transport://]user[@domain][:secret[:authuser]]@host[:port][/ext]
parse_reg() {
    local s=$1 hp
    s=${s#*://}
    hp=${s##*@}
    R_USER=${s%%[:@]*}
    hp=${hp%%/*}
    R_PORT=5060
    if [[ $hp == *:* ]]; then R_PORT=${hp##*:}; hp=${hp%%:*}; fi
    R_HOST=$hp
}

sip_registry_state() {
    awk -v h="$R_HOST" -v p="$R_PORT" -v u="$R_USER" '
        function st() {
            if (match($0, /Registered|Unregistered|Rejected|Request Sent|Auth\. Sent|Unreachable|No Authentication|Failed|Timeout/))
                return substr($0, RSTART, RLENGTH)
            return $5
        }
        ($1 == h ":" p || $1 == h) && $3 == u { print st(); found = 1; exit }
        ($1 == h ":" p || $1 == h) && alt == "" { alt = st() }
        END { if (!found && alt != "") print alt }
    ' <<<"$SIP_REG"
}

pjsip_reg_state() {
    awk -v n="$1" '
        index($1, "/") {
            o = $1; sub(/\/.*/, "", o)
            if (o == n || o == n "-reg") {
                if (match($0, /Registered|Unregistered|Rejected|Stopped/)) print substr($0, RSTART, RLENGTH)
                else print $NF
                exit
            }
        }' <<<"$PJ_REG"
}

pjsip_contact() {
    awk -v n="$1" '
        $1 == "Contact:" {
            o = $2; sub(/\/.*/, "", o)
            if (o == n && (!f || ($4 == "Avail" && s != "Avail"))) { s = $4; r = $5; f = 1 }
        }
        END { if (f) print s, r }' <<<"$PJ_CONT"
}

# sets: status state lat
peer_lookup() {
    local pn pst plat
    read -r pn pst plat <<<"$(awk -v n="$2" '$1 == n { print; exit }' <<<"$1")"
    case "$pst" in
        OK)          status=1; state="OK (${plat} ms)"; lat=$plat ;;
        LAGGED)      status=1; state="LAGGED (${plat} ms)"; lat=$plat ;;
        UNREACHABLE) status=0; state="Unreachable" ;;
        UNKNOWN)     status=2; state="Unknown (no qualify answer yet)" ;;
        Unmonitored) status=2; state="Unmonitored (qualify disabled)" ;;
        "")          status=2; state="Peer not found" ;;
        *)           status=2; state="$pst" ;;
    esac
}

# --- основной цикл -----------------------------------------------------------
JSON_ITEMS=()
TABLE_ROWS=()

while IFS=$'\t' read -r tid name tech chan disabled reg; do
    [ -z "$chan" ] && continue
    status=2; state="Unknown"; lat=-1

    if [ "$disabled" = "on" ]; then
        status=3; state="Disabled"
    else
        case "$tech" in
        sip)
            peer_lookup "$SIP_PEERS" "$chan"
            if [ -n "$reg" ]; then
                parse_reg "$reg"
                rs=$(sip_registry_state)
                if [ -n "$rs" ]; then
                    state="$rs"
                    case "$rs" in Registered) status=1 ;; *) status=0 ;; esac
                else
                    state="Registry entry not found; peer: $state"
                fi
            fi
            ;;
        pjsip)
            rs=""
            [ "$reg" = "send" ] && rs=$(pjsip_reg_state "$chan")
            read -r cst crtt <<<"$(pjsip_contact "$chan")"
            case "$cst" in
                Avail)   status=1; state="Avail" ;;
                Unavail) status=0; state="Unavail" ;;
                NonQual) status=2; state="NonQual (qualify disabled)" ;;
                "")      status=2; state="No contact" ;;
                *)       status=2; state="$cst" ;;
            esac
            [[ $crtt =~ ^[0-9]+(\.[0-9]+)?$ ]] && lat=$crtt
            if [ -n "$rs" ]; then
                state="$rs"
                case "$rs" in Registered) status=1 ;; *) status=0 ;; esac
            elif [ "$reg" = "send" ]; then
                state="Registration not found; contact: $state"
            fi
            ;;
        iax)
            peer_lookup "$IAX_PEERS" "$chan"
            ;;
        *)
            status=2; state="Unsupported tech: $tech"
            ;;
        esac
    fi

    calls=$(awk -v n="$chan" '$1 == n { print $2; exit }' <<<"$CALLS")
    : "${calls:=0}"

    JSON_ITEMS+=("$(printf '{"name":"%s","channelid":"%s","tech":"%s","disabled":"%s","status":%s,"state":"%s","latency":%s,"calls":%s}' \
        "$(json_escape "$name")" "$(json_escape "$chan")" "$(json_escape "$tech")" \
        "$(json_escape "$disabled")" "$status" "$(json_escape "$state")" "$lat" "$calls")")
    TABLE_ROWS+=("$(printf '%-24s %-6s %-6s %-6s %-8s %-6s %s' "$name" "$tech" "$status" "$calls" "$lat" "$disabled" "$state")")
done <<<"$ROWS"

case "$MODE" in
    json)
        printf '{"trunks":[%s]}\n' "$(IFS=,; echo "${JSON_ITEMS[*]}")"
        ;;
    table)
        printf '%-24s %-6s %-6s %-6s %-8s %-6s %s\n' NAME TECH STATUS CALLS LAT_MS DISABL STATE
        printf '%s\n' "${TABLE_ROWS[@]}"
        ;;
    *)
        fail "unknown mode '$MODE' (use: json | table)"
        ;;
esac
