#!/usr/bin/env bash
# ==============================================================================
# check_proxy.sh - 局域网代理节点巡检
#
# 功能:
#   - 批量探测代理出口 IP / 国家（jq -> python3 -> 正则 三级解析）
#   - 精确区分 (代理不通) / (超时) / (接口限流) / (接口异常:xxx) / (响应异常)
#   - 延迟多源顺序回退；上下行带宽串行测速（单次限时默认 10s）
#   - UTF-8 中英文混排终端表格对齐
#
# 目标环境: Ubuntu 18.04-24.04 / CentOS 7-9（Bash 4.2+，curl 7.29+）
# 需求文档: docs/check_proxy_PRD.md
#
# 退出码: 0 执行完成；2 参数或配置错误
# ==============================================================================

# ---------------------------------------------------------------------------
# 默认参数（可被命令行选项或环境变量覆盖）
# ---------------------------------------------------------------------------
TARGETS_SPEC=""
PORT="7892"
PROTO="http"
TIMEOUT="10"
SKIP_SPEED=0

URL="${URL:-https://ipinfo.io/json}"
URL_FALLBACK="${URL_FALLBACK-https://ipwho.is/}"
FALLBACK_IP_FIELD="${FALLBACK_IP_FIELD:-ip}"
FALLBACK_COUNTRY_FIELD="${FALLBACK_COUNTRY_FIELD:-country_code}"
IP_RETRY="${IP_RETRY:-0}"
LATENCY_URLS="${LATENCY_URLS:-}"
LATENCY_URL="${LATENCY_URL:-}"
DOWN_URL="${DOWN_URL:-https://speed.cloudflare.com/__down?bytes=52428800}"
UP_URL="${UP_URL:-https://speed.cloudflare.com/__up}"
IP_TIMEOUT="${IP_TIMEOUT:-10}"
LATENCY_TIMEOUT="${LATENCY_TIMEOUT:-5}"

CURL_BIN="curl"

# ---------------------------------------------------------------------------
# 运行时状态
# ---------------------------------------------------------------------------
TARGET_IPS=()
JSON_PARSER="regex"
WIDTH_MODE="estimate"
UTF8_LOCALE=""

NODE_OK=0
NODE_IP=""
NODE_COUNTRY="-"
NODE_STATUS=""

CATEGORY=""
STATUS_TEXT=""
MAIN_IP=""
MAIN_COUNTRY=""
CURL_EXIT=0
HTTP_CODE="000"
HTTP_BODY=""

# 输出列显示宽度
COL_PROXY=30
COL_STATUS=19
COL_COUNTRY=9
COL_DELAY=9
COL_DOWN=13

# ---------------------------------------------------------------------------
# 基础工具
# ---------------------------------------------------------------------------
usage() {
  cat <<'EOF'
用法:
  ./check_proxy.sh [选项]
  ./check_proxy.sh [起始IP] [结束IP] [端口]        # 兼容旧版（10.0.204.x 网段）

选项:
  -t, --targets LIST     目标 IP / 范围，英文逗号分隔
                         支持: 单 IP、同段第四段范围、混合列表
                         默认: 10.0.204.31-44
  -p, --port PORT        全局代理端口（1-65535），默认 7892
  -P, --proto PROTO      全局代理协议: http / socks5 / socks5h，默认 http
  -T, --timeout SECONDS  单次带宽测试限时（正整数秒），默认 10
  -S, --skip-speed       仅检测出口 IP / 国家 / 延迟，跳过上下行测速
  -h, --help             显示本帮助并退出

目标格式示例:
  10.0.204.11
  10.0.203.210-221
  10.0.204.11,10.0.203.210-221,10.0.8.11

环境变量:
  URL                    出口 IP 主接口（默认 https://ipinfo.io/json）
  URL_FALLBACK           出口 IP 备用接口，置空关闭（默认 https://ipwho.is/）
  FALLBACK_IP_FIELD      备用接口 IP 字段（默认 ip）
  FALLBACK_COUNTRY_FIELD 备用接口国家字段（默认 country_code）
  IP_RETRY               IP 查询瞬时异常重试次数 0-3（默认 0，间隔 1s）
  LATENCY_URLS           延迟源列表，逗号分隔按序回退
                         （默认 https://cp.cloudflare.com/generate_204,https://www.gstatic.com/generate_204）
  LATENCY_URL            延迟源单源覆写（与 LATENCY_URLS 同时设置时后者优先）
  DOWN_URL               下行测速接口（默认 https://speed.cloudflare.com/__down?bytes=52428800）
  UP_URL                 上行测速接口（默认 https://speed.cloudflare.com/__up）
  IP_TIMEOUT             出口 IP 查询超时秒数（默认 10）
  LATENCY_TIMEOUT        单源延迟测试超时秒数（默认 5）

示例:
  ./check_proxy.sh
  ./check_proxy.sh -t "10.0.204.11,10.0.203.210-212" -p 7892
  ./check_proxy.sh -t "10.0.8.11" -p 1080 -P socks5h -S
  ./check_proxy.sh 31 35 7892
EOF
}

die() {
  printf '错误: %s\n' "$*" >&2
  exit 2
}

require_value() {
  local name="$1"
  if (( $# < 2 )) || [[ "$2" == -* ]]; then
    die "选项 ${name} 缺少参数值"
  fi
}

validate_port() {
  local value="$1"
  [[ "$value" =~ ^[0-9]{1,5}$ ]] || return 1
  (( 10#$value >= 1 && 10#$value <= 65535 )) || return 1
  PORT=$((10#$value))
}

validate_proto() {
  local value="${1,,}"
  value="${value%://}"
  case "$value" in
    http|socks5|socks5h)
      PROTO="$value"
      return 0
      ;;
  esac
  return 1
}

validate_positive_int() {
  local value="$1" max_len="$2"
  [[ "$value" =~ ^[0-9]+$ ]] || return 1
  (( ${#value} <= max_len )) || return 1
  (( 10#$value >= 1 ))
}

validate_ip() {
  local ip="$1" octet
  [[ "$ip" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]] || return 1
  local IFS='.'
  for octet in $ip; do
    (( 10#$octet <= 255 )) || return 1
  done
  return 0
}

# ---------------------------------------------------------------------------
# 命令行解析（含旧版位置参数兼容）
# ---------------------------------------------------------------------------
parse_args() {
  local -a positional=()
  local targets_set=0 port_set=0

  while (( $# > 0 )); do
    case "$1" in
      -h|--help)
        usage
        exit 0
        ;;
      -t|--targets)
        require_value "$@"
        TARGETS_SPEC="$2"
        targets_set=1
        shift 2
        ;;
      -p|--port)
        require_value "$@"
        PORT="$2"
        port_set=1
        shift 2
        ;;
      -P|--proto)
        require_value "$@"
        PROTO="$2"
        shift 2
        ;;
      -T|--timeout)
        require_value "$@"
        TIMEOUT="$2"
        shift 2
        ;;
      -S|--skip-speed)
        SKIP_SPEED=1
        shift
        ;;
      --)
        shift
        while (( $# > 0 )); do
          positional+=("$1")
          shift
        done
        ;;
      -*)
        die "未知选项: $1"
        ;;
      *)
        positional+=("$1")
        shift
        ;;
    esac
  done

  if (( ${#positional[@]} > 0 )); then
    (( ${#positional[@]} <= 3 )) || die "位置参数最多 3 个: [起始IP] [结束IP] [端口]"
    local value
    for value in "${positional[@]}"; do
      [[ "$value" =~ ^[0-9]+$ ]] || die "位置参数必须为纯数字: ${value}"
    done
    if (( targets_set == 1 || port_set == 1 )); then
      die "位置参数不能与 -t/--targets 或 -p/--port 混用"
    fi
    TARGETS_SPEC="10.0.204.${positional[0]}-${positional[1]:-44}"
    if (( ${#positional[@]} >= 3 )); then
      PORT="${positional[2]}"
    fi
  fi

  if (( targets_set == 0 )) && (( ${#positional[@]} == 0 )); then
    TARGETS_SPEC="10.0.204.31-44"
  fi

  validate_port "$PORT" || die "端口必须为 1-65535 的整数: ${PORT}"
  validate_proto "$PROTO" || die "协议仅支持 http / socks5 / socks5h: ${PROTO}"
  validate_positive_int "$TIMEOUT" 6 || die "选项 -T/--timeout 必须为正整数秒: ${TIMEOUT}"
  TIMEOUT=$((10#$TIMEOUT))

  if ! [[ "$IP_RETRY" =~ ^[0-9]+$ ]] || (( 10#$IP_RETRY > 3 )); then
    die "环境变量 IP_RETRY 必须为 0-3 的整数: ${IP_RETRY}"
  fi
  IP_RETRY=$((10#$IP_RETRY))

  validate_positive_int "$IP_TIMEOUT" 6 || die "环境变量 IP_TIMEOUT 必须为正整数秒: ${IP_TIMEOUT}"
  IP_TIMEOUT=$((10#$IP_TIMEOUT))

  validate_positive_int "$LATENCY_TIMEOUT" 6 || die "环境变量 LATENCY_TIMEOUT 必须为正整数秒: ${LATENCY_TIMEOUT}"
  LATENCY_TIMEOUT=$((10#$LATENCY_TIMEOUT))

  [[ -n "$URL" ]] || die "环境变量 URL 不能为空"
  if (( SKIP_SPEED == 0 )); then
    [[ -n "$DOWN_URL" ]] || die "环境变量 DOWN_URL 不能为空"
    [[ -n "$UP_URL" ]] || die "环境变量 UP_URL 不能为空"
  fi

  if [[ -z "$LATENCY_URLS" ]]; then
    if [[ -n "$LATENCY_URL" ]]; then
      LATENCY_URLS="$LATENCY_URL"
    else
      LATENCY_URLS="https://cp.cloudflare.com/generate_204,https://www.gstatic.com/generate_204"
    fi
  fi
}

# ---------------------------------------------------------------------------
# 目标展开：IP、第四段范围、混合列表，保持顺序并去重
# ---------------------------------------------------------------------------
add_target() {
  local ip="$1" existing
  for existing in "${TARGET_IPS[@]}"; do
    [[ "$existing" == "$ip" ]] && return 0
  done
  TARGET_IPS+=("$ip")
}

build_targets() {
  local spec="$1" raw item a b prefix start end i
  local -a items
  TARGET_IPS=()

  IFS=',' read -r -a items <<< "$spec"

  for raw in "${items[@]}"; do
    item="${raw//[[:space:]]/}"
    [[ -z "$item" ]] && continue

    case "$item" in
      *-*)
        a="${item%%-*}"
        b="${item#*-}"
        [[ "$b" == *-* ]] && die "范围表达式非法: ${item}"
        validate_ip "$a" || die "非法 IP: ${a}"
        prefix="${a%.*}"
        case "$b" in
          *.*)
            validate_ip "$b" || die "非法 IP: ${b}"
            [[ "${b%.*}" == "$prefix" ]] || die "仅支持同网段第四段范围: ${item}"
            end="${b##*.}"
            ;;
          *)
            [[ "$b" =~ ^[0-9]{1,3}$ ]] || die "非法范围结束值: ${b}"
            end="$b"
            ;;
        esac
        start="${a##*.}"
        (( 10#$start <= 10#$end )) || die "范围起始值大于结束值: ${item}"
        (( 10#$end <= 255 )) || die "IP 段超出 0-255: ${item}"
        for (( i = 10#$start; i <= 10#$end; i++ )); do
          add_target "${prefix}.${i}"
        done
        ;;
      *)
        validate_ip "$item" || die "非法 IP: ${item}"
        add_target "$item"
        ;;
    esac
  done

  (( ${#TARGET_IPS[@]} >= 1 )) || die "目标列表为空或未解析到有效 IP"
}

# ---------------------------------------------------------------------------
# JSON 字段提取：jq -> python3 -> 正则兜底
# ---------------------------------------------------------------------------
init_json_parser() {
  if command -v jq >/dev/null 2>&1; then
    JSON_PARSER="jq"
  elif command -v python3 >/dev/null 2>&1; then
    JSON_PARSER="python3"
  else
    JSON_PARSER="regex"
  fi
}

extract_field() {
  local json="$1" field="$2"
  case "$JSON_PARSER" in
    jq)
      printf '%s' "$json" | jq -r --arg f "$field" '.[$f] // empty' 2>/dev/null | tr -d '\r'
      ;;
    python3)
      printf '%s' "$json" | python3 -c '
import sys, json
try:
    data = json.loads(sys.stdin.buffer.read().decode("utf-8", "replace"))
    value = data.get(sys.argv[1], "")
    if isinstance(value, str):
        sys.stdout.write(value)
except Exception:
    pass
' "$field" | tr -d '\r'
      ;;
    *)
      printf '%s' "$json" \
        | tr -d '\r\n' \
        | grep -o "\"${field}\"[[:space:]]*:[[:space:]]*\"[^\"]*\"" \
        | head -n 1 \
        | sed 's/.*"\([^"]*\)"$/\1/'
      ;;
  esac
}

# ---------------------------------------------------------------------------
# UTF-8 显示宽度与列对齐
# ---------------------------------------------------------------------------
is_utf8_charmap() {
  case "$1" in
    *UTF-8*|*utf8*|*UTF8*|*utf-8*)
      return 0
      ;;
  esac
  return 1
}

init_width_mode() {
  if command -v python3 >/dev/null 2>&1; then
    WIDTH_MODE="python3"
    return
  fi

  local charmap loc
  charmap=$(locale charmap 2>/dev/null)
  if is_utf8_charmap "$charmap"; then
    WIDTH_MODE="wc"
    UTF8_LOCALE=""
    return
  fi

  for loc in C.UTF-8 en_US.UTF-8 zh_CN.UTF-8; do
    charmap=$(LC_ALL="$loc" locale charmap 2>/dev/null)
    if is_utf8_charmap "$charmap"; then
      WIDTH_MODE="wc"
      UTF8_LOCALE="$loc"
      return
    fi
  done

  WIDTH_MODE="estimate"
}

display_width() {
  local text="$1" chars bytes width
  case "$WIDTH_MODE" in
    python3)
      printf '%s' "$text" | python3 -c '
import sys, unicodedata
data = sys.stdin.buffer.read().decode("utf-8", "replace")
width = 0
for ch in data:
    width += 2 if unicodedata.east_asian_width(ch) in ("F", "W") else 1
sys.stdout.write(str(width))
'
      ;;
    wc)
      if [[ -n "$UTF8_LOCALE" ]]; then
        printf '%s' "$text" | LC_ALL="$UTF8_LOCALE" wc -L | tr -d '[:space:]'
      else
        printf '%s' "$text" | wc -L | tr -d '[:space:]'
      fi
      ;;
    *)
      chars=${#text}
      bytes=$(printf '%s' "$text" | wc -c | tr -d '[:space:]')
      [[ "$bytes" =~ ^[0-9]+$ ]] || bytes="$chars"
      width=$(( chars + (bytes - chars) / 2 ))
      printf '%s' "$width"
      ;;
  esac
}

pad_right() {
  local text="$1" target="$2" width
  width=$(display_width "$text")
  [[ "$width" =~ ^[0-9]+$ ]] || width=${#text}
  if (( width < target )); then
    printf '%s%*s' "$text" $((target - width)) ''
  else
    printf '%s' "$text"
  fi
}

print_row() {
  printf '%s => %s%s%s%s%s\n' \
    "$(pad_right "$1" "$COL_PROXY")" \
    "$(pad_right "$2" "$COL_STATUS")" \
    "$(pad_right "$3" "$COL_COUNTRY")" \
    "$(pad_right "$4" "$COL_DELAY")" \
    "$(pad_right "$5" "$COL_DOWN")" \
    "$6"
}

print_header() {
  print_row "PROXY" "IP/STATUS" "COUNTRY" "DELAY" "DOWN" "UP"
}

# ---------------------------------------------------------------------------
# 出口 IP 查询与状态分类
# ---------------------------------------------------------------------------
run_ip_query() {
  local proxy="$1" url="$2" out
  out=$("$CURL_BIN" -s --connect-timeout 5 -m "$IP_TIMEOUT" -x "$proxy" \
    -w '\n%{http_code}' "$url" 2>/dev/null)
  CURL_EXIT=$?
  HTTP_CODE="${out##*$'\n'}"
  HTTP_BODY="${out%$'\n'*}"
  [[ "$HTTP_CODE" =~ ^[0-9]{3}$ ]] || HTTP_CODE="000"
}

classify_main() {
  CATEGORY="other"
  STATUS_TEXT=""
  MAIN_IP=""
  MAIN_COUNTRY=""

  if (( CURL_EXIT == 0 )); then
    case "$HTTP_CODE" in
      200)
        MAIN_IP=$(extract_field "$HTTP_BODY" "ip")
        MAIN_COUNTRY=$(extract_field "$HTTP_BODY" "country")
        if [[ -n "$MAIN_IP" ]]; then
          CATEGORY="ok"
        else
          CATEGORY="parse"
          STATUS_TEXT="(响应异常)"
        fi
        ;;
      429)
        CATEGORY="limited"
        STATUS_TEXT="(接口限流)"
        ;;
      *)
        CATEGORY="http"
        STATUS_TEXT="(接口异常:${HTTP_CODE})"
        ;;
    esac
  elif (( CURL_EXIT == 28 )); then
    CATEGORY="timeout"
    STATUS_TEXT="(超时)"
  elif (( CURL_EXIT == 5 || CURL_EXIT == 7 || CURL_EXIT == 97 )); then
    CATEGORY="down"
    STATUS_TEXT="(代理不通)"
  elif (( CURL_EXIT == 52 || CURL_EXIT == 56 )) && [[ "$HTTP_CODE" == "000" ]]; then
    CATEGORY="down"
    STATUS_TEXT="(代理不通)"
  else
    CATEGORY="other"
    STATUS_TEXT="(异常:E${CURL_EXIT})"
  fi
}

query_node() {
  local proxy="$1" attempt=0 fip fcountry

  while :; do
    run_ip_query "$proxy" "$URL"
    classify_main
    if [[ "$CATEGORY" == "other" ]] && (( attempt < IP_RETRY )); then
      attempt=$((attempt + 1))
      sleep 1
      continue
    fi
    break
  done

  if [[ "$CATEGORY" == "limited" || "$CATEGORY" == "http" || "$CATEGORY" == "parse" ]] \
     && [[ -n "$URL_FALLBACK" ]]; then
    run_ip_query "$proxy" "$URL_FALLBACK"
    if (( CURL_EXIT == 0 )) && [[ "$HTTP_CODE" == "200" ]]; then
      fip=$(extract_field "$HTTP_BODY" "$FALLBACK_IP_FIELD")
      if [[ -n "$fip" ]]; then
        fcountry=$(extract_field "$HTTP_BODY" "$FALLBACK_COUNTRY_FIELD")
        CATEGORY="ok"
        MAIN_IP="$fip"
        MAIN_COUNTRY="$fcountry"
      fi
    fi
  fi

  if [[ "$CATEGORY" == "ok" ]]; then
    NODE_OK=1
    NODE_IP="$MAIN_IP"
    if [[ -n "$MAIN_COUNTRY" ]]; then
      NODE_COUNTRY="$MAIN_COUNTRY"
    else
      NODE_COUNTRY="-"
    fi
    NODE_STATUS="$MAIN_IP"
  else
    NODE_OK=0
    NODE_IP=""
    NODE_COUNTRY="-"
    NODE_STATUS="$STATUS_TEXT"
  fi
}

# ---------------------------------------------------------------------------
# 延迟与上下行带宽
# ---------------------------------------------------------------------------
measure_latency() {
  local proxy="$1" url out ec code elapsed ms saw_timeout=0
  local -a urls

  IFS=',' read -r -a urls <<< "$LATENCY_URLS"
  for url in "${urls[@]}"; do
    url="${url//[[:space:]]/}"
    [[ -z "$url" ]] && continue
    out=$("$CURL_BIN" -s -o /dev/null --connect-timeout 5 -m "$LATENCY_TIMEOUT" \
      -x "$proxy" -w '%{http_code}|%{time_total}' "$url" 2>/dev/null)
    ec=$?
    code="${out%%|*}"
    elapsed="${out#*|}"
    if (( ec == 0 )) && [[ "$code" == "204" || "$code" == "200" ]]; then
      ms=$(awk -v v="$elapsed" 'BEGIN { printf "%d", v * 1000 + 0.5 }')
      printf '%sms\n' "$ms"
      return 0
    fi
    if (( ec == 28 )); then
      saw_timeout=1
    fi
  done

  if (( saw_timeout == 1 )); then
    printf '%s\n' '(超时)'
  else
    printf '%s\n' '-'
  fi
}

measure_down() {
  local proxy="$1" out ec code size total start speed mbps
  out=$("$CURL_BIN" -s -o /dev/null --connect-timeout 5 -m "$TIMEOUT" -x "$proxy" \
    -w '%{http_code}|%{size_download}|%{time_total}|%{time_starttransfer}|%{speed_download}' \
    "$DOWN_URL" 2>/dev/null)
  ec=$?
  IFS='|' read -r code size total start speed <<< "$out"

  [[ "$code" =~ ^[0-9]{3}$ ]] || code="000"
  [[ "$size" =~ ^[0-9]+$ ]] || size=0
  [[ -n "$total" ]] || total=0
  [[ -n "$start" ]] || start=0
  [[ -n "$speed" ]] || speed=0

  if [[ "$code" != "200" ]] || (( ec != 0 && ec != 28 )); then
    printf '%s\n' '-'
    return 0
  fi

  mbps=$(awk -v sz="$size" -v t="$total" -v st="$start" -v sp="$speed" 'BEGIN {
    if (sz + 0 <= 0) exit
    d = t - st
    bps = (d > 0.05) ? sz / d : sp + 0
    if (bps <= 0) exit
    m = bps * 8 / 1000000
    if (m < 1) printf "%.2f", m
    else printf "%.1f", m
  }')

  if [[ -n "$mbps" ]]; then
    printf '%s Mbps\n' "$mbps"
  else
    printf '%s\n' '-'
  fi
}

measure_up() {
  local proxy="$1" out ec code size total start speed mbps
  out=$( {
      dd if=/dev/zero bs=1M count=20 2>/dev/null | \
        "$CURL_BIN" -s -o /dev/null -X POST -H "Expect:" --data-binary @- \
          --connect-timeout 5 -m "$TIMEOUT" -x "$proxy" \
          -w '%{http_code}|%{size_upload}|%{time_total}|%{time_starttransfer}|%{speed_upload}' \
          "$UP_URL" 2>/dev/null
      printf '__CURL_EXIT__%s' "${PIPESTATUS[1]}"
    } )

  if [[ "$out" != *__CURL_EXIT__* ]]; then
    printf '%s\n' '-'
    return 0
  fi
  ec="${out##*__CURL_EXIT__}"
  out="${out%__CURL_EXIT__*}"

  IFS='|' read -r code size total start speed <<< "$out"
  [[ "$code" =~ ^[0-9]{3}$ ]] || code="000"
  [[ "$size" =~ ^[0-9]+$ ]] || size=0
  [[ -n "$total" ]] || total=0
  [[ -n "$speed" ]] || speed=0

  if (( ec == 0 )); then
    [[ "$code" == "200" ]] || { printf '%s\n' '-'; return 0; }
  elif (( ec == 28 )); then
    [[ "$code" == "200" || "$code" == "000" ]] || { printf '%s\n' '-'; return 0; }
  else
    printf '%s\n' '-'
    return 0
  fi

  mbps=$(awk -v sz="$size" -v t="$total" -v sp="$speed" 'BEGIN {
    if (sz + 0 <= 0) exit
    bps = sp + 0
    if (bps <= 0 && t + 0 > 0) bps = sz / t
    if (bps <= 0) exit
    m = bps * 8 / 1000000
    if (m < 1) printf "%.2f", m
    else printf "%.1f", m
  }')

  if [[ -n "$mbps" ]]; then
    printf '%s Mbps\n' "$mbps"
  else
    printf '%s\n' '-'
  fi
}

# ---------------------------------------------------------------------------
# 中断处理
# ---------------------------------------------------------------------------
on_interrupt() {
  trap - INT TERM
  local pid
  printf '\n'
  for pid in $(jobs -p 2>/dev/null); do
    kill "$pid" 2>/dev/null
  done
  if command -v pkill >/dev/null 2>&1; then
    pkill -TERM -P $$ 2>/dev/null
  fi
  exit 130
}

# ---------------------------------------------------------------------------
# 主流程
# ---------------------------------------------------------------------------
main() {
  parse_args "$@"
  build_targets "$TARGETS_SPEC"
  init_json_parser
  init_width_mode
  trap 'on_interrupt' INT TERM

  local ipaddr proxy delay down up

  print_header

  for ipaddr in "${TARGET_IPS[@]}"; do
    proxy="${PROTO}://${ipaddr}:${PORT}"
    query_node "$proxy"

    if (( NODE_OK == 1 )); then
      delay=$(measure_latency "$proxy")
      down="-"
      up="-"
      if (( SKIP_SPEED == 0 )); then
        down=$(measure_down "$proxy")
        up=$(measure_up "$proxy")
      fi
      print_row "$proxy" "$NODE_IP" "$NODE_COUNTRY" "$delay" "$down" "$up"
    else
      print_row "$proxy" "$NODE_STATUS" "-" "-" "-" "-"
    fi
  done
}

main "$@"
