#!/usr/bin/env bash
# 局域网代理批量巡检与测速脚本（兼容 Ubuntu 18-24 / CentOS 7-9）

set -u

DEFAULT_TARGETS="10.0.204.31-44"
DEFAULT_PORT="7892"
DEFAULT_PROTO="http"
DEFAULT_SPEED_TIMEOUT="10"

URL="${URL:-https://ipinfo.io/json}"
LATENCY_URL="${LATENCY_URL:-https://www.gstatic.com/generate_204}"
DOWN_URL="${DOWN_URL:-https://speed.cloudflare.com/__down?bytes=52428800}"
UP_URL="${UP_URL:-https://speed.cloudflare.com/__up}"
IP_TIMEOUT="${IP_TIMEOUT:-10}"
LATENCY_TIMEOUT="${LATENCY_TIMEOUT:-5}"

TARGETS="$DEFAULT_TARGETS"
PORT="$DEFAULT_PORT"
PROTO="$DEFAULT_PROTO"
SPEED_TIMEOUT="$DEFAULT_SPEED_TIMEOUT"
SKIP_SPEED=0

JSON_PARSER=""
UTF8_LOCALE=""
HAS_PYTHON3=0

declare -a TARGET_IPS=()

usage() {
    cat <<'EOF'
用法:
  check_proxy.sh [选项]
  check_proxy.sh [起始IP] [结束IP] [端口]      (兼容旧版 10.0.204.<起始>-<结束>)

选项:
  -t, --targets <列表>     目标 IP 或末段范围，英文逗号分隔 (默认: 10.0.204.31-44)
                           示例: 10.0.204.11,10.0.203.210-221,10.0.8.11
  -p, --port <端口>        全局代理端口，范围 1-65535 (默认: 7892)
  -P, --proto <协议>       全局代理协议: http | socks5 | socks5h (默认: http)
  -T, --timeout <秒>       单次下行/上行带宽测速限时秒数 (默认: 10)
  -S, --skip-speed         仅检测出口 IP、国家与延迟，跳过上下行带宽测试
  -h, --help               显示本帮助信息并退出

环境变量覆写:
  URL                      出口 IP 查询接口 (默认: https://ipinfo.io/json)
  LATENCY_URL              延迟测试地址 (默认: https://www.gstatic.com/generate_204)
  DOWN_URL                 下行测速地址 (默认: https://speed.cloudflare.com/__down?bytes=52428800)
  UP_URL                   上行测速地址 (默认: https://speed.cloudflare.com/__up)
  IP_TIMEOUT               出口 IP 查询超时秒数 (默认: 10)
  LATENCY_TIMEOUT          延迟测试超时秒数 (默认: 5)

示例:
  ./check_proxy.sh
  ./check_proxy.sh 31 44 7892
  ./check_proxy.sh -t "10.0.204.11,10.0.203.210-221,10.0.8.11" -P http -p 7892
  ./check_proxy.sh -t "10.0.204.11-15" -P socks5h -p 1080 -T 10
  ./check_proxy.sh -t "10.0.204.11-20" -S
EOF
}

err_exit() {
    printf '错误: %s\n' "$1" >&2
    printf '使用 -h 或 --help 查看帮助。\n' >&2
    exit "${2:-2}"
}

on_interrupt() {
    printf '\n已中断检测。\n' >&2
    exit 130
}

trap on_interrupt INT TERM

is_uint() {
    [[ "$1" =~ ^[0-9]+$ ]]
}

validate_octet() {
    local val="$1"
    is_uint "$val" || return 1
    (( 10#$val >= 0 && 10#$val <= 255 ))
}

parse_args() {
    local used_opt_targets=0
    local used_opt_port=0
    local -a pos_args=()

    while (( $# > 0 )); do
        case "$1" in
            -h|--help)
                usage
                exit 0
                ;;
            -S|--skip-speed)
                SKIP_SPEED=1
                shift
                ;;
            -t|--targets)
                (( $# >= 2 )) || err_exit "选项 $1 缺少参数值"
                TARGETS="$2"
                used_opt_targets=1
                shift 2
                ;;
            --targets=*)
                TARGETS="${1#*=}"
                used_opt_targets=1
                shift
                ;;
            -p|--port)
                (( $# >= 2 )) || err_exit "选项 $1 缺少参数值"
                PORT="$2"
                used_opt_port=1
                shift 2
                ;;
            --port=*)
                PORT="${1#*=}"
                used_opt_port=1
                shift
                ;;
            -P|--proto)
                (( $# >= 2 )) || err_exit "选项 $1 缺少参数值"
                PROTO="$2"
                shift 2
                ;;
            --proto=*)
                PROTO="${1#*=}"
                shift
                ;;
            -T|--timeout)
                (( $# >= 2 )) || err_exit "选项 $1 缺少参数值"
                SPEED_TIMEOUT="$2"
                shift 2
                ;;
            --timeout=*)
                SPEED_TIMEOUT="${1#*=}"
                shift
                ;;
            --)
                shift
                while (( $# > 0 )); do
                    pos_args+=("$1")
                    shift
                done
                ;;
            -*)
                err_exit "未知选项: $1"
                ;;
            *)
                pos_args+=("$1")
                shift
                ;;
        esac
    done

    if (( ${#pos_args[@]} > 0 )); then
        if (( used_opt_targets == 1 || used_opt_port == 1 )); then
            err_exit "不能同时混用旧版位置参数与 -t/--targets 或 -p/--port"
        fi
        if (( ${#pos_args[@]} > 3 )); then
            err_exit "位置参数过多，最多支持 [起始IP] [结束IP] [端口]"
        fi

        local start_octet="${pos_args[0]}"
        local end_octet="${pos_args[1]:-$start_octet}"
        local pos_port="${pos_args[2]:-$DEFAULT_PORT}"

        validate_octet "$start_octet" || err_exit "起始 IP 段无效: '$start_octet' (需为 0-255 整数)"
        validate_octet "$end_octet" || err_exit "结束 IP 段无效: '$end_octet' (需为 0-255 整数)"
        (( 10#$start_octet <= 10#$end_octet )) || err_exit "起始 IP 段 ($start_octet) 不能大于结束 IP 段 ($end_octet)"

        TARGETS="10.0.204.$((10#$start_octet))-$((10#$end_octet))"
        PORT="$pos_port"
    fi

    PROTO="${PROTO,,}"
    PROTO="${PROTO%://}"
    case "$PROTO" in
        http|socks5|socks5h) ;;
        *) err_exit "不支持的协议: '$PROTO' (仅支持 http、socks5、socks5h)" ;;
    esac

    is_uint "$PORT" || err_exit "端口号无效: '$PORT' (需为 1-65535 整数)"
    (( 10#$PORT >= 1 && 10#$PORT <= 65535 )) || err_exit "端口号超出范围: '$PORT' (需为 1-65535)"
    PORT="$((10#$PORT))"

    is_uint "$SPEED_TIMEOUT" || err_exit "测速超时时间无效: '$SPEED_TIMEOUT' (需为正整数)"
    (( 10#$SPEED_TIMEOUT >= 1 )) || err_exit "测速超时时间必须 >= 1 秒"
    SPEED_TIMEOUT="$((10#$SPEED_TIMEOUT))"

    is_uint "$IP_TIMEOUT" && (( 10#$IP_TIMEOUT >= 1 )) || err_exit "环境变量 IP_TIMEOUT 无效: '$IP_TIMEOUT'"
    is_uint "$LATENCY_TIMEOUT" && (( 10#$LATENCY_TIMEOUT >= 1 )) || err_exit "环境变量 LATENCY_TIMEOUT 无效: '$LATENCY_TIMEOUT'"
    IP_TIMEOUT="$((10#$IP_TIMEOUT))"
    LATENCY_TIMEOUT="$((10#$LATENCY_TIMEOUT))"
}

trim_ws() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

expand_targets() {
    local raw_trimmed
    raw_trimmed="$(trim_ws "$TARGETS")"
    [[ -n "$raw_trimmed" ]] || err_exit "目标列表不能为空"

    local -A seen_ips=()
    local -a parts=()
    local part
    IFS=',' read -ra parts <<< "$TARGETS"

    # 若以逗号结尾且 split 未产生尾元素，或中间存在空片段均视为非法或显式检查
    if [[ "$raw_trimmed" == *, ]]; then
        err_exit "目标列表不能以逗号结尾: '$TARGETS'"
    fi

    for part in "${parts[@]}"; do
        part="$(trim_ws "$part")"
        [[ -n "$part" ]] || err_exit "目标列表存在空片段: '$TARGETS'"

        if [[ "$part" == *"://"* || "$part" == *:* ]]; then
            err_exit "目标片段 '$part' 不应包含协议或端口，请通过 -P 和 -p 全局指定"
        fi

        if [[ "$part" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)\.([0-9]+)$ ]]; then
            local o1="${BASH_REMATCH[1]}" o2="${BASH_REMATCH[2]}" o3="${BASH_REMATCH[3]}" o4="${BASH_REMATCH[4]}"
            validate_octet "$o1" && validate_octet "$o2" && validate_octet "$o3" && validate_octet "$o4" \
                || err_exit "无效的 IPv4 地址: '$part'"
            local ip="$((10#$o1)).$((10#$o2)).$((10#$o3)).$((10#$o4))"
            if [[ -z "${seen_ips[$ip]+x}" ]]; then
                seen_ips["$ip"]=1
                TARGET_IPS+=("$ip")
            fi
        elif [[ "$part" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)\.([0-9]+)-([0-9]+)$ ]]; then
            local o1="${BASH_REMATCH[1]}" o2="${BASH_REMATCH[2]}" o3="${BASH_REMATCH[3]}"
            local start_o="${BASH_REMATCH[4]}" end_o="${BASH_REMATCH[5]}"
            validate_octet "$o1" && validate_octet "$o2" && validate_octet "$o3" \
                && validate_octet "$start_o" && validate_octet "$end_o" \
                || err_exit "无效的 IPv4 范围表达式: '$part'"
            (( 10#$start_o <= 10#$end_o )) || err_exit "IP 范围起始段大于结束段: '$part'"

            local prefix="$((10#$o1)).$((10#$o2)).$((10#$o3))"
            local last ip
            for (( last = 10#$start_o; last <= 10#$end_o; last++ )); do
                ip="${prefix}.${last}"
                if [[ -z "${seen_ips[$ip]+x}" ]]; then
                    seen_ips["$ip"]=1
                    TARGET_IPS+=("$ip")
                fi
            done
        else
            err_exit "无效的目标 IP 或范围表达式: '$part'"
        fi
    done

    (( ${#TARGET_IPS[@]} > 0 )) || err_exit "未解析出有效目标 IP"
}

detect_runtime_tools() {
    if command -v jq >/dev/null 2>&1; then
        JSON_PARSER="jq"
    elif command -v python3 >/dev/null 2>&1; then
        JSON_PARSER="python3"
    else
        JSON_PARSER="regex"
    fi

    if command -v python3 >/dev/null 2>&1; then
        HAS_PYTHON3=1
    fi

    # 探测可用的 UTF-8 locale 以保证 wc -L 在 LANG=C 下也能准确计算显示列宽
    local loc
    for loc in "${LC_ALL:-}" "${LANG:-}" "C.UTF-8" "C.utf8" "en_US.UTF-8" "en_US.utf8" "zh_CN.UTF-8" "zh_CN.utf8"; do
        [[ -n "$loc" ]] || continue
        if [[ "${loc,,}" == *utf-8* || "${loc,,}" == *utf8* ]]; then
            if LC_ALL="$loc" locale charmap 2>/dev/null | grep -qiE '^utf-?8$'; then
                UTF8_LOCALE="$loc"
                break
            fi
        fi
    done
}

extract_json_field() {
    local json_body="$1"
    local field="$2"

    case "$JSON_PARSER" in
        jq)
            printf '%s' "$json_body" | jq -r --arg k "$field" '
                if type == "object" and (.[$k] | type) == "string" then .[$k] else empty end
            ' 2>/dev/null
            ;;
        python3)
            printf '%s' "$json_body" | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
    if isinstance(data, dict):
        val = data.get(sys.argv[1], "")
        if isinstance(val, str):
            sys.stdout.write(val)
except Exception:
    pass
' "$field" 2>/dev/null
            ;;
        regex)
            printf '%s' "$json_body" | tr -d '\r\n' \
                | grep -o "\"${field}\"[[:space:]]*:[[:space:]]*\"[^\"]*\"" \
                | head -n 1 \
                | sed 's/.*:[[:space:]]*"\([^"]*\)"$/\1/'
            ;;
    esac
}

display_width() {
    local text="$1"

    # 纯 ASCII 可打印字符快速路径：显示列宽等于字节长度
    if [[ -z "${text//[ -~]/}" ]]; then
        printf '%d' "${#text}"
        return 0
    fi

    if (( HAS_PYTHON3 == 1 )); then
        python3 -c '
import sys, unicodedata
s = sys.argv[1]
w = sum(2 if unicodedata.east_asian_width(c) in ("F", "W") else 1 for c in s)
sys.stdout.write(str(w))
' "$text" 2>/dev/null && return 0
    fi

    if [[ -n "$UTF8_LOCALE" ]]; then
        LC_ALL="$UTF8_LOCALE" wc -L <<< "$text" | tr -d '[:space:]'
        return 0
    fi

    # 无 UTF-8 locale 且无 python3 时的纯字节规则兜底（UTF-8 中文 3 字节映射为 2 显示列）
    printf '%s' "$text" | LC_ALL=C awk '
    {
        n = length($0)
        w = 0
        i = 1
        while (i <= n) {
            c = substr($0, i, 1)
            # 利用八进制或字节比较难以纯 POSIX 获取编码，改由正则匹配 UTF-8 序列长度
            if (substr($0, i) ~ /^[\000-\177]/) {
                w += 1; i += 1
            } else if (substr($0, i) ~ /^[\300-\337][\200-\277]/) {
                w += 1; i += 2
            } else if (substr($0, i) ~ /^[\340-\357][\200-\277][\200-\277]/) {
                w += 2; i += 3
            } else if (substr($0, i) ~ /^[\360-\367][\200-\277][\200-\277][\200-\277]/) {
                w += 2; i += 4
            } else {
                w += 1; i += 1
            }
        }
        printf "%d", w
    }'
}

pad_right() {
    local text="$1"
    local target_width="$2"
    local w pad
    w="$(display_width "$text")"
    (( pad = target_width - w ))
    printf '%s' "$text"
    if (( pad > 0 )); then
        printf '%*s' "$pad" ""
    fi
}

format_mbps() {
    local size_bytes="$1"
    local time_total="$2"
    local time_base="$3"
    local fallback_speed="$4"

    awk -v sz="$size_bytes" -v tt="$time_total" -v tb="$time_base" -v sp="$fallback_speed" '
    BEGIN {
        xfer = tt - tb
        if (xfer > 0.05 && sz > 0) {
            rate = sz / xfer
        } else {
            rate = sp + 0
        }
        mbps = (rate * 8.0) / 1000000.0
        if (mbps < 1.0) {
            printf "%.2f Mbps", mbps
        } else {
            printf "%.1f Mbps", mbps
        }
    }'
}

is_positive_num() {
    awk -v v="$1" 'BEGIN { exit ((v + 0) > 0) ? 0 : 1 }'
}

query_exit_ip() {
    local proxy="$1"
    local marker=$'\n__CURL_HTTP_CODE__:'
    local raw curl_exit http_code body ip country

    raw=$(curl -s --connect-timeout 5 -m "$IP_TIMEOUT" -x "$proxy" \
        -w "${marker}%{http_code}" "$URL")
    curl_exit=$?

    if [[ "$raw" == *"$marker"* ]]; then
        http_code="${raw##*"$marker"}"
        body="${raw%"$marker"*}"
    else
        http_code="000"
        body="$raw"
    fi

    if (( curl_exit == 28 )); then
        printf '%s|%s|%s\n' "FAIL" "(超时)" "-"
        return 0
    fi

    if (( curl_exit == 5 || curl_exit == 7 || curl_exit == 97 )) \
        || { (( curl_exit == 52 || curl_exit == 56 )) && [[ "$http_code" == "000" ]]; }; then
        printf '%s|%s|%s\n' "FAIL" "(代理不通)" "-"
        return 0
    fi

    if (( curl_exit != 0 )); then
        printf '%s|%s|%s\n' "FAIL" "(异常:E${curl_exit})" "-"
        return 0
    fi

    if [[ "$http_code" == "429" ]]; then
        printf '%s|%s|%s\n' "FAIL" "(接口限流)" "-"
        return 0
    fi

    if [[ "$http_code" != "200" ]]; then
        printf '%s|%s|%s\n' "FAIL" "(接口异常:${http_code})" "-"
        return 0
    fi

    ip="$(extract_json_field "$body" "ip")"
    country="$(extract_json_field "$body" "country")"

    if [[ -z "$ip" ]]; then
        printf '%s|%s|%s\n' "FAIL" "(响应异常)" "-"
        return 0
    fi

    [[ -n "$country" ]] || country="-"
    printf '%s|%s|%s\n' "OK" "$ip" "$country"
}

measure_latency() {
    local proxy="$1"
    local metrics curl_exit http_code time_total

    metrics=$(curl -s -o /dev/null --connect-timeout 5 -m "$LATENCY_TIMEOUT" -x "$proxy" \
        -w '%{http_code}|%{time_total}' "$LATENCY_URL")
    curl_exit=$?

    IFS='|' read -r http_code time_total <<< "$metrics"

    if (( curl_exit == 0 )) && [[ "$http_code" == "204" || "$http_code" == "200" ]]; then
        awk -v t="$time_total" 'BEGIN { printf "%.0fms", t * 1000.0 }'
    elif (( curl_exit == 28 )); then
        printf '%s' "(超时)"
    else
        printf '%s' "-"
    fi
}

measure_download() {
    local proxy="$1"
    local metrics curl_exit http_code size_dl time_total time_st speed_dl

    metrics=$(curl -s -o /dev/null --connect-timeout 5 -m "$SPEED_TIMEOUT" -x "$proxy" \
        -w '%{http_code}|%{size_download}|%{time_total}|%{time_starttransfer}|%{speed_download}' \
        "$DOWN_URL")
    curl_exit=$?

    IFS='|' read -r http_code size_dl time_total time_st speed_dl <<< "$metrics"

    if (( curl_exit == 0 || curl_exit == 28 )) \
        && [[ "$http_code" == "200" ]] \
        && is_positive_num "${size_dl:-0}"; then
        format_mbps "$size_dl" "$time_total" "$time_st" "$speed_dl"
    else
        printf '%s' "-"
    fi
}

measure_upload() {
    local proxy="$1"
    local metrics curl_exit http_code size_ul time_total time_st speed_ul dummy

    # 10s 截断时 curl 先关闭 stdin，dd 会因 SIGPIPE 返回非零；
    # 因此把 curl 自身的退出码（PIPESTATUS[1]）随指标一并带回，避免误判。
    metrics=$(
        dd if=/dev/zero bs=1M count=20 2>/dev/null \
            | curl -s -o /dev/null -X POST -H "Expect:" --data-binary @- \
                --connect-timeout 5 -m "$SPEED_TIMEOUT" -x "$proxy" \
                -w '|%{http_code}|%{size_upload}|%{time_total}|%{time_starttransfer}|%{speed_upload}' \
                "$UP_URL"
        printf '|%s' "${PIPESTATUS[1]}"
    )

    IFS='|' read -r dummy http_code size_ul time_total time_st speed_ul curl_exit <<< "$metrics"

    if { (( curl_exit == 0 )) && [[ "$http_code" == "200" || "$http_code" == "201" || "$http_code" == "204" ]]; } \
        || { (( curl_exit == 28 )) && [[ "$http_code" == "000" || "$http_code" == "200" || "$http_code" == "201" || "$http_code" == "204" ]]; }; then
        if is_positive_num "${size_ul:-0}"; then
            format_mbps "$size_ul" "$time_total" "$time_st" "$speed_ul"
            return 0
        fi
    fi

    printf '%s' "-"
}

print_row() {
    local col_proxy="$1"
    local col_ip="$2"
    local col_country="$3"
    local col_delay="$4"
    local col_down="$5"
    local col_up="$6"

    pad_right "$col_proxy" 30
    printf ' => '
    pad_right "$col_ip" 20
    printf ' '
    pad_right "$col_country" 9
    printf ' '
    pad_right "$col_delay" 9
    printf ' '
    pad_right "$col_down" 12
    printf ' '
    printf '%s\n' "$col_up"
}

main() {
    parse_args "$@"
    expand_targets
    detect_runtime_tools

    print_row "PROXY" "IP/STATUS" "COUNTRY" "DELAY" "DOWN" "UP"

    local ip proxy res_state res_ip res_country delay_str down_str up_str
    for ip in "${TARGET_IPS[@]}"; do
        proxy="${PROTO}://${ip}:${PORT}"
        IFS='|' read -r res_state res_ip res_country <<< "$(query_exit_ip "$proxy")"

        if [[ "$res_state" == "OK" ]]; then
            delay_str="$(measure_latency "$proxy")"
            if (( SKIP_SPEED == 1 )); then
                down_str="-"
                up_str="-"
            else
                down_str="$(measure_download "$proxy")"
                up_str="$(measure_upload "$proxy")"
            fi
        else
            delay_str="-"
            down_str="-"
            up_str="-"
        fi

        print_row "$proxy" "$res_ip" "$res_country" "$delay_str" "$down_str" "$up_str"
    done
}

main "$@"
