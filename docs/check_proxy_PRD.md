# `check_proxy.sh` 增强需求分析与产品需求文档（PRD v1.2）

- **文档状态**：已定稿（v1.2 二次修订，待执行脚本改造）
- **关联文件**：[`check_proxy.sh`](../check_proxy.sh)
- **目标平台**：Ubuntu 18.04–24.04、CentOS 7–9
- **更新日期**：2026-11-30
- **实测依据**：2026-11-30 内网 14 节点巡检（`10.0.204.31-44:7892`，ID/HK 出口）

---

## 1. 背景与目标

当前 [`check_proxy.sh`](../check_proxy.sh) 仅支持对固定网段 `10.0.204.<START>-<END>` 的 `http` 代理进行串行探测，输出出口 IP 与国家代码。为满足局域网多网段、多协议代理节点的巡检与带宽评估需求，本次升级在保持原有简单易用习惯的基础上，落地以下确定性能力：

1. **目标与全局配置扩展**：支持不连续 IP / 范围表达式（如 `10.0.204.11,10.0.203.210-221,10.0.8.11`）；全局统一指定协议（`http` / `socks5` / `socks5h`）与端口；完善参数校验与 `-h/--help`。
2. **精准错误诊断**：基于 `curl` 退出码与 `%{http_code}` 精确区分“代理不通”、“超时”、“接口限流”、“接口异常”、“响应异常”。
3. **三级 JSON 解析**：按 `jq` → `python3` → 纯 Shell 正则兜底三级降级提取字段，适配 CentOS 7 等极简环境。
4. **延迟与上下行带宽测速**：使用 `https://cp.cloudflare.com/generate_204`（默认，多源顺序回退）测量 HTTP 延迟（ms）；使用 `speed.cloudflare.com` 按**下行最多 10s + 上行最多 10s** 串行测量真实带宽（单位 `Mbps`）。主接口限流（HTTP 429）先尝试备用接口，仍失败及不可达节点跳过后续测速。
5. **终端对齐修复**：解决 UTF-8 中文状态文案字节数与显示宽度不一致导致的列错位问题。

> **v1.2 二次修订说明（实测驱动）**：2026-11-30 对内网 `10.0.204.31-44:7892` 的 14 个节点实测发现：
> 1. `www.gstatic.com/generate_204` 经该批出口 15s 零字节（`exit 28`），导致延迟列全部 `(超时)`；同节点 `cp.cloudflare.com/generate_204` 0.17s 返回 `204`。原「5s 限时偏紧」假设不成立，属目标源不可达。
> 2. `ipinfo.io` 对 33/35/39 连续两轮返回 429（出口 IP 级持续限流），短时重试无效；31 出现一次 `E35`（TLS 握手异常），属瞬时抖动。
> 因此 v1.2 聚焦「延迟多源回退」与「IP 查询备用源 + 字段映射」两项可靠性改造，并明确 429 默认不重试。

---

## 2. 已确认架构决策与逻辑评审

### 2.1 已确认核心决策
| 决策项 | 确认结论 | 逻辑合理性评估 |
| :--- | :--- | :--- |
| **测速分工** | `cp.cloudflare.com/generate_204`（默认，多源回退）测延迟；`speed.cloudflare.com` 测上下行带宽 | 合理。`generate_204` 无响应体无法测吞吐，分工明确。 |
| **限时口径** | **单次测速阶段上限 10s**（下行最多 10s + 上行最多 10s） | 合理。10s 窗口能充分越过 TLS 握手与 TCP 慢启动阶段，结果远比 2~3s 准确。 |
| **执行方式与单位** | 串行逐个节点执行；带宽单位统一 `Mbps`（`Bytes/s * 8 / 1000000`） | 合理。避免多节点并发抢占同一物理出口带宽造成数值偏低。 |
| **协议与端口粒度** | 仅在全局参数中统一指定协议与端口，目标列表专注 IP/范围 | 合理。避免 URL 解析歧义与维护复杂度，输入更简洁。 |
| **限流跳过策略（v1.2 调整）** | 主接口 429 时先尝试备用接口一次；备用仍失败则跳过后续延迟与带宽测速 | 合理。既缩短异常场景等待，又避免持续性限流误杀可用节点。 |
| **目标运行环境** | Ubuntu 18–24、CentOS 7–9 | 明确了系统工具链基线，需重点兼容 **CentOS 7 的 `curl 7.29.0` 与默认无 `jq`/`python3`** 场景。 |
| **延迟探测源（v1.2）** | 默认 `https://cp.cloudflare.com/generate_204`；`LATENCY_URLS` 支持多源顺序回退（默认 Cloudflare → gstatic） | 合理。实测 gstatic 在该批出口 15s 零字节，Cloudflare 同节点 0.17s 命中，且与测速同域、可达性最一致。 |
| **IP 查询容错（v1.2）** | 主接口返回 429/5xx/响应异常时，用 `URL_FALLBACK`（默认 `https://ipwho.is/`，字段 `ip`/`country_code`）尝试一次 | 合理。33/35/39 连续两轮 429，属持续性限流；备用源已实测返回标准 JSON 与国家代码。 |
| **429 重试策略（v1.2）** | 默认不重试（`IP_RETRY=0`）；可选 `IP_RETRY`（0–3）仅对非超时的连接类异常重试，间隔 1s | 合理。实测 429 短时重试无效；`E35` 属瞬时 TLS 异常，可按需开启。 |

### 2.2 目标系统环境适配要点（Ubuntu 18–24 / CentOS 7–9）
1. **CentOS 7 `curl 7.29.0` 兼容性**：
   - `curl 7.29.0` 支持 `-x http://`、`-x socks5://`、`-x socks5h://`，但**不支持 `CURLE_PROXY`（退出码 `97`，curl 7.73.0 引入）**，在老版本 curl 上代理握手失败通常表现为退出码 `7`、`52` 或 `56`。错误映射需同时覆盖 `5/7/52/56/97`。
   - `curl 7.29.0` 不支持 `-x https://` 代理，因此全局协议白名单收敛为 `http`、`socks5`、`socks5h`，兼顾全平台可用性。
2. **CentOS 7 最小化安装缺失组件**：
   - CentOS 7 默认未预装 `jq` 与 `python3`（默认仅有 Python 2.7），因此保留纯正则作为无依赖兜底十分必要。
   - **UTF-8 列宽计算陷阱**：Ubuntu 18–24 与 CentOS 7–9 均自带 GNU coreutils `wc -L`，但若系统 `LANG`/`LC_ALL` 为 `C` 或 `POSIX`（容器/远程 SSH 常见），`wc -L` 会把中文 UTF-8 多字节拆成单字节列宽导致计算错误。需显式探测 UTF-8 locale（如 `LC_ALL=C.UTF-8` 或 `en_US.UTF-8`）配合 `wc -L` 或基于字符字节规则计算全角宽度。
3. **10 秒定时采样触发 `curl` 退出码 `28` 的处理**：
   - 下行请求 50MB、上行推送 20MB 配合 `-m 10` 时，带宽低于 40Mbps（下行）或 16Mbps（上行）的节点在第 10 秒会被 `curl` 中断并返回 **`exit 28`**。
   - **关键规则**：只要 `size_download > 0`（下行）或 `size_upload > 0`（上行），`exit 28` 属于**正常的 10 秒采样截断**，必须正常计算并输出平均 `Mbps`；仅当传输字节为 `0` 时才判为测速超时失败。
4. **`dd | curl` 管道退出码与握手优化**：
   - 10 秒截断时 `curl` 先关闭标准输入，`dd` 收到 `SIGPIPE` 返回非零退出码。脚本严禁因全局 `pipefail` 误判失败，必须通过 `${PIPESTATUS[1]}` 读取 `curl` 自身的退出码。
   - 上行请求显式添加 `-H "Expect:"` 禁用 `Expect: 100-continue`，消除多余 RTT 延迟。
5. **单一探测源不可靠**：实测存在对 `www.gstatic.com` 静默阻断的出口（15s 零字节）。延迟探测必须支持多源回退，且回退只在首源失败时发生，避免每个节点固定多付 5s。

### 2.3 真实环境实测结论（v1.2 依据）
- **环境**：内网巡检机串行巡检 `10.0.204.31-44:7892`（HTTP），出口分布于 ID / HK；其中 4 个节点主接口 429、1 个节点曾出现 `E35`。
- **延迟源**：单节点诊断 `curl -m 15` 访问 gstatic 仍为 `http=000`、零字节（`exit 28`），确认不是超时参数问题；同节点 `cp.cloudflare.com/generate_204` 返回 `204 / 0.17s`。切换后 14 节点延迟均可测（177–1128ms）。
- **限流特征**：33/35/39 连续两轮 429（429 响应正常返回，说明代理连通）；31 首轮 429、次轮 `E35`。判定 429 为出口 IP 级持续限流，短时重试无收益。
- **测速**：`exit 28` 截断计速正常（如 208.2 Mbps）；HK 节点上下行严重不对称（下行 0.05–0.89 Mbps、上行 1.8–5.4 Mbps），属节点侧限速，非脚本缺陷。
- **备用源验证**：`https://ipwho.is/` 实测返回 `ip` / `country_code`（HTTPS、无 Key），选为默认备用源；`ip-api.com` 可作备选（HTTP，字段 `query`/`countryCode`）。`speed.cloudflare.com/meta` 与 `api.ip.sb` 实测均返回 `403`，不采用。
- **分类与对齐**：`(接口限流)`、`(异常:E35)`、`(超时)` 与 UTF-8 列对齐均符合 v1.1。

---

## 3. 功能需求详细设计

### FR-1：命令行接口（CLI）与向后兼容

#### 1.1 选项参数定义
| 短选项 | 长选项 | 说明 | 默认值 |
| :--- | :--- | :--- | :--- |
| `-t` | `--targets` | 目标 IP 或末段范围列表，英文逗号分隔 | `10.0.204.31-44` |
| `-p` | `--port` | 全局代理端口（`1`~`65535`） | `7892` |
| `-P` | `--proto` | 全局代理协议（`http` / `socks5` / `socks5h`） | `http` |
| `-T` | `--timeout` | 单次带宽测试限时（秒，正整数） | `10` |
| `-S` | `--skip-speed` | 仅检测出口 IP、国家与延迟，跳过上下行测速 | 关闭 |
| `-h` | `--help` | 显示完整使用说明与示例并退出 | - |

#### 1.2 环境变量覆写
- `URL`：出口 IP 查询接口（默认 `https://ipinfo.io/json`）
- `URL_FALLBACK`：出口 IP 备用接口，仅在主接口限流/异常/响应异常时尝试一次（默认 `https://ipwho.is/`；置空表示关闭）
- `FALLBACK_IP_FIELD` / `FALLBACK_COUNTRY_FIELD`：备用接口字段名（默认 `ip` / `country_code`；例如 ip-api.com 用 `query` / `countryCode`）
- `IP_RETRY`：IP 查询瞬时异常重试次数，`0–3`（默认 `0`，仅对非超时的 `exit != 0` 生效，间隔 1s）
- `LATENCY_URLS`：延迟测试地址列表，英文逗号分隔、按序回退（默认 `https://cp.cloudflare.com/generate_204,https://www.gstatic.com/generate_204`）
- `LATENCY_URL`：延迟测试单源覆写（兼容 v1.1；与 `LATENCY_URLS` 同时设置时以 `LATENCY_URLS` 为准）
- `DOWN_URL`：下行测速接口（默认 `https://speed.cloudflare.com/__down?bytes=52428800`）
- `UP_URL`：上行测速接口（默认 `https://speed.cloudflare.com/__up`）
- `IP_TIMEOUT`：出口 IP 查询超时（默认 `10` 秒）
- `LATENCY_TIMEOUT`：单源延迟测试超时（默认 `5` 秒）
- 帮助文本中的默认值需同步更新（`LATENCY_URLS`、`URL_FALLBACK` 等）。

#### 1.3 旧版位置参数兼容
- 保留原用法 `./check_proxy.sh [起始IP] [结束IP] [端口]`：
  - 当未使用 `-t/--targets` 且位置参数为 `1~3` 个纯数字时，自动按 `10.0.204.<START>-<END>` 与 `<PORT>` 解析（协议默认 `http`）。
  - 位置参数超过 3 个、含非数字、或与 `-t/-p` 混用时，输出报错并退出（退出码 `2`）。

---

### FR-2：不连续主机 IP 范围解析逻辑

1. **支持格式**（仅含 IP 与范围，不包含协议与端口）：
   - 单 IP：`10.0.204.11`
   - 同段连续范围：`10.0.203.210-221`（仅允许第四段为 `START-END` 形式）
   - 混合列表：`10.0.204.11,10.0.203.210-221,10.0.8.11`（自动去除片段前后空格，忽略尾随空逗号如末尾误加的 `,` 或直接对空段报错）
2. **展开与去重**：
   - 按输入顺序逐段展开为纯 IP 列表，使用索引去重（保留首次出现顺序），再统一拼接全局 `proto://ip:port`。

---

### FR-3：参数合法性校验

脚本启动时先于任何网络请求执行校验，失败时输出至 `stderr` 并以退出码 `2` 终止：
1. **未知参数 / 缺值校验**：捕获未定义 flag 或参数缺失（如 `-p` 后无值）。
2. **端口校验**：必须为纯数字整数且 `1 <= PORT <= 65535`。
3. **协议校验**：转小写并去除可能误写的 `://` 后，严格匹配 `http`、`socks5`、`socks5h` 之一。
4. **超时校验**：`-T` 必须为纯正整数（`>= 1`）。
5. **IP 与范围校验**：
   - 四段均须为纯数字且 `0 <= octet <= 255`（禁止负数、字母、多余点号）。
   - 范围表达式 `A-B` 与旧版位置参数 `START` / `END` 必须满足 `START <= END`。
   - 解析后节点总数必须 `>= 1`。

---

### FR-4：状态判定与错误分类矩阵

出口 IP 查询不使用 `curl -f`，同步采集 `curl_exit` 与 `http_code`：

| 状态分类 | 判定规则 | 显示文案 | 后续行为 |
| :--- | :--- | :--- | :--- |
| **成功** | `exit == 0` 且 `http_code == 200` 且提取到 `ip` | `<出口IP>` | 测延迟 → 测下行 → 测上行 |
| **超时** | `exit == 28` | `(超时)` | **跳过**延迟与测速 |
| **代理不通** | `exit ∈ {5, 7, 97}`，或 `exit ∈ {52, 56} && http_code == 000` | `(代理不通)` | **跳过**延迟与测速 |
| **接口限流** | `exit == 0` 且 `http_code == 429` | `(接口限流)` | **尝试备用接口一次**；备用成功则按「成功」继续，否则**跳过**延迟与测速 |
| **接口异常** | `exit == 0` 且 `http_code != 200`（如 `403`/`502`/`503`） | `(接口异常:<code>)` | **尝试备用接口一次**；备用成功则继续，否则**跳过**延迟与测速 |
| **响应异常** | `exit == 0` 且 `http_code == 200` 但解析不到 `ip` | `(响应异常)` | **尝试备用接口一次**；备用成功则继续，否则**跳过**延迟与测速 |
| **其他连接异常** | 其余 `exit != 0`（如 `6` DNS失败、`35`/`60` TLS失败） | `(异常:E<exit>)` | **跳过**延迟与测速（可选 `IP_RETRY` 重试） |

**备用接口触发规则（v1.2）**：仅当主接口在「接口层面」不可用（`exit == 0` 但 `http_code == 429`、`http_code != 200`、或 200 无 `ip`）时，用 `URL_FALLBACK` 尝试一次；`超时`、`代理不通` 及 TLS 类网络失败不触发备用，避免单节点等待翻倍（可用 `IP_RETRY` 做有限重试）。备用接口成功时，展示备用返回的 `ip`/国家代码，该行按成功继续测延迟与带宽；备用也失败时，保留主接口的分类文案并跳过测速。

---

### FR-5：三级 JSON 字段提取策略

脚本初始化时探测一次可用解析器并缓存至变量 `JSON_PARSER`（`jq` / `python3` / `regex`）：
1. **`jq`**：`jq -r '.ip // empty'`、`.country // empty'`（屏蔽非 JSON 报错）。
2. **`python3`**：`json.loads()` 提取字符串字段并捕获异常返回空串。
3. **正则兜底**：通过 `tr -d '\r\n'` 压缩换行后，用 `grep -o` + `sed` 提取 `"ip"` 与 `"country"`，兼容无 `jq`、无 `python3` 的 CentOS 7 最小化环境。
4. **字段名可配置（v1.2）**：主接口固定提取 `ip` / `country`（兼容 ipinfo）；备用接口按 `FALLBACK_IP_FIELD` / `FALLBACK_COUNTRY_FIELD` 提取，默认 `ip` / `country_code`（适配 ipwho.is）。三级解析器逻辑不变。

---

### FR-6：延迟与上下行带宽测试规范

1. **延迟测试（多源 `generate_204`，v1.2）**：
   - 源列表：`LATENCY_URLS`（默认 `https://cp.cloudflare.com/generate_204` 为首源，`https://www.gstatic.com/generate_204` 为回退源）。
   - 命令（按源串行尝试，命中即停）：`curl -s -o /dev/null --connect-timeout 5 -m "$LATENCY_TIMEOUT" -x "$proxy" -w '%{http_code}|%{time_total}' "$url"`
   - 判定：首个 `exit == 0` 且 `http_code` 为 `204`（或 `200`）的源胜出，将 `time_total` 乘以 1000 四舍五入为毫秒（如 `142ms`）。
   - 全部源失败：若任一次 `exit == 28` 显示 `(超时)`，否则显示 `-`。默认首源实测 0.17s 命中，gstatic 仅在首源失败时回退，不产生固定额外耗时。
2. **下行带宽（`speed.cloudflare.com/__down`）**：
   - 命令：`curl -s -o /dev/null --connect-timeout 5 -m "$TIMEOUT" -x "$proxy" -w '%{http_code}|%{size_download}|%{time_total}|%{time_starttransfer}|%{speed_download}' "$DOWN_URL"`
   - 判定：`(exit == 0 || exit == 28)` 且 `size_download > 0`（若 `exit == 0` 需同时满足 `http_code == 200`；若 `exit == 28` 需确保非 403/429 等错误响应，即 `http_code == 200`）。
   - 速率计算（`awk` 浮点计算）：
     - 若 `time_total - time_starttransfer > 0.05`，使用纯传输速率 `size_download / (time_total - time_starttransfer)` 剔除建连/TLS 握手耗时；否则使用 `speed_download`。
     - 换算：`mbps = bytes_per_sec * 8 / 1000000`，格式化为 `%.1f Mbps`（或小于 1 Mbps 时 `%.2f Mbps`）。
3. **上行带宽（`speed.cloudflare.com/__up`）**：
   - 命令：`dd if=/dev/zero bs=1M count=20 2>/dev/null | curl -s -o /dev/null -X POST -H "Expect:" --data-binary @- --connect-timeout 5 -m "$TIMEOUT" -x "$proxy" -w '%{http_code}|%{size_upload}|%{time_total}|%{time_starttransfer}|%{speed_upload}' "$UP_URL"`
   - 用 `curl_exit=${PIPESTATUS[1]}` 获取 `curl` 退出码。
   - 判定：
     - `curl_exit == 0` 且 `http_code == 200` 且 `size_upload > 0` → 正常完成，计算 `Mbps`；
     - `curl_exit == 28` 且 `size_upload > 0`（且 `http_code == 000 || http_code == 200`）→ 10s 定时采样截断，计算 `Mbps`；
     - 其余情况 → 显示 `-` 或 `(失败)`。

---

### FR-7：输出格式与 UTF-8 对齐规范

#### 7.1 终端表格样式
```text
PROXY                         => IP/STATUS          COUNTRY  DELAY    DOWN         UP
http://10.0.204.11:7892       => 104.28.12.34       US       142ms    86.4 Mbps    21.5 Mbps
http://10.0.203.210:7892      => (代理不通)         -        -        -            -
socks5h://10.0.8.11:7892      => (接口限流)         -        -        -            -
http://10.0.203.211:7892      => 45.11.22.33        JP       98ms     124.2 Mbps   45.0 Mbps
```

#### 7.2 跨系统 UTF-8 列宽对齐策略
1. 检测当前系统可用的 UTF-8 locale（依次检测 `C.UTF-8`、`en_US.UTF-8`、`zh_CN.UTF-8`），设置本地化计算函数 `display_width()`：
   - 若存在 `python3`：使用 `unicodedata.east_asian_width` 精确累加全角/宽字符（`F`/`W` 计 2，其余计 1）。
   - 否则若存在可用的 UTF-8 locale：使用 `LC_ALL="$UTF8_LOCALE" wc -L` 获取终端真实显示列宽。
   - 极简无 UTF-8 locale 兜底：使用 `awk` / `wc -c` 与 `${#str}` 估算多字节中文字符额外宽度（对于 3 字节 UTF-8 中文，`extra_bytes = (bytes - chars) / 2`，`display_width = chars + extra_bytes`）。
2. `pad_right(text, width)` 按 `width - display_width` 动态补空格，保证所有列在 Ubuntu 18–24 与 CentOS 7–9 任意 locale 下均严格对齐。

---

## 4. 非功能需求与验收标准

### 4.1 非功能需求
- **零临时文件**：下行丢弃至 `/dev/null`，上行通过 `dd` 管道内存流发送。
- **优雅中断**：捕获 `SIGINT` / `SIGTERM`，退出时清理当前子进程，不残留 `dd` / `curl`。
- **语法兼容**：遵循 Bash 4.2+（CentOS 7 为 Bash 4.2.46），不使用 Bash 4.3+ / 5.x 独有语法（如 `local -n` nameref）。

### 4.2 验收标准
- [ ] `-h/--help` 输出完整说明及示例，退出码 `0`。
- [ ] 旧式位置参数 `./check_proxy.sh 31 35 7892` 向后兼容。
- [ ] `-t "10.0.204.11,10.0.203.210-212,10.0.8.11"` 展开正确且保持输入顺序并去重。
- [ ] 非法端口、越界 IP、逆序范围、非法协议、冲突参数均有明确报错与非零退出码。
- [ ] `http`、`socks5`、`socks5h` 三种协议均能正确透传测试。
- [ ] 在无 `jq`、无 `python3` 且 `LANG=C` 的模拟条件下，JSON 解析与中文对齐均无异常。
- [ ] 精确区分 `(代理不通)`、`(超时)`、`(接口限流)`、`(接口异常:xxx)`、`(响应异常)`，且备用源仍失败时限流/异常节点跳过测速。
- [ ] 低速代理到达 10 秒限制触发 `curl exit 28` 时仍正常输出有效上下行 `Mbps` 速率。
- [ ] 默认运行使用 Cloudflare 延迟源，gstatic 仅作回退；14 节点实测不再出现「测速成功但延迟全部超时」。
- [ ] `LATENCY_URLS` 多源顺序回退生效，全部失败时按 `(超时)`/`-` 规则展示；`LATENCY_URL` 单源覆写仍兼容。
- [ ] 主接口 429/5xx/响应异常时自动使用 `URL_FALLBACK` 并正确输出 IP/国家；字段映射可通过 `FALLBACK_*_FIELD` 切换（如 ip-api 的 `query`/`countryCode`）。
- [ ] `IP_RETRY=0` 时行为与 v1.1 一致；`IP_RETRY>=1` 仅对非超时的连接类异常重试。

---

## 5. 修订记录
| 版本 | 日期 | 说明 |
| :--- | :--- | :--- |
| v1.1 | 2026-11-30 | 初版定稿：多目标/多协议、错误分类、三级解析、延迟与测速、UTF-8 对齐 |
| v1.2 | 2026-11-30 | 基于 14 节点实测：延迟默认源改为 Cloudflare 并支持多源回退；新增 IP 查询备用源与字段映射；429 默认不重试、新增可选 `IP_RETRY` |
