#!/bin/bash
#======================================================================
# 端口转发一键脚本
#----------------------------------------------------------------------
# realm 是什么？
#   一个用 Rust 写的高性能端口转发工具：单文件、不用装运行环境、
#   TCP 和 UDP 一起转，特别适合做"中转"用。
#
# 这个脚本能帮你做什么？（全程中文，跟着提示填就行）
#   1. 自动下载安装 realm，并设成开机自启
#   2. 添加转发规则：别人访问「这台机器:端口A」→ 自动转到「目标:端口B」
#   3. 查看 / 删除规则，重启服务、看状态，一键卸载
#   4. 端口跳跃（可选）：给 Hysteria2 节点做中转时，本机也能开端口跳跃
#
# 一键运行：复制 README 里的"一键运行"命令（会自动装缺的工具）。
# 不要用 管道 | bash 的方式运行，否则进不了交互菜单。
#
# 装好之后，以后直接在终端输入 zhuanfa 就能打开管理菜单。
#
# 支持的系统：Debian / Ubuntu（systemd）、Alpine（OpenRC）
# 支持的架构：x86_64、aarch64、armv7、armv6
#======================================================================

# set -u：引用了没定义的变量就直接报错退出。
# 防止变量名手滑写错了，脚本还傻乎乎地继续往下跑。
set -u

# ==================== 全局配置（一般不用改） ====================
REALM_PIN_VERSION="v2.9.6"              # 脚本内置的 realm 版本号
                                        # 安装时会先联网查官方最新版，查不到就用这个保底
# F9：内置保底版（v2.9.6）各架构包的官方 SHA256，取自 GitHub releases API
# 的 asset digest 字段（2026-11-29 直连 github.com 下载 4 个包实测哈希，
# 其中 aarch64 包 f4c0318d… 与 API 返回的 digest 前缀一致）。只对
# REALM_PIN_VERSION 有效；新版的 digest 改走 API 查（fetch_realm_digest）。
realm_pinned_sha256() {
    case "$1" in
        x86_64-unknown-linux-musl) echo "b1cc335547bea8bb2a88178bef12ec7f2363e36200e7ea1d4e1e67627929bf65" ;;
        aarch64-unknown-linux-musl) echo "f4c0318dd86854da483dcb7645b4f39cae2cc3f91c688fef969d53220b949488" ;;
        armv7-unknown-linux-musleabihf) echo "ceedaf367c78f911eac227b2b88b3132f964d05a8b71f7a6a7e429dc78ec1862" ;;
        arm-unknown-linux-musleabihf) echo "2e83ca031a96aa171df45f9d929807cd8d2671384698ae2ab54a62d6c347c48c" ;;
        *) return 1 ;;
    esac
}
UPSTREAM_REPO="zhboner/realm"           # realm 官方 GitHub 仓库
BIN_PATH="/usr/local/bin/realm"         # realm 二进制文件装到哪里
CONF_DIR="/etc/realm"                   # 放配置的目录
CONF_FILE="$CONF_DIR/config.json"       # realm 主配置文件（脚本自动生成，不用手改）
RULES_FILE="$CONF_DIR/rules.list"       # 规则清单：纯文本，一行一条，格式见文件头注释
FIREWALL_FILE="$CONF_DIR/firewall.list" # 只记录本脚本实际添加的防火墙规则
HOP_FILE="$CONF_DIR/hop.list"           # 端口跳跃清单：一行一个条目，格式：监听端口|起始端口|结束端口；单个端口存成 起始=结束；一个监听端口可有多行
HOP_SCRIPT="$CONF_DIR/hop.sh"           # 根据 hop.list 生成的 iptables 脚本，realm 每次启动前都会先跑它
HOP_DEFAULT_RANGE="20000-50000"         # 端口跳跃默认端口段
SHORTCUT="/usr/local/bin/zhuanfa"       # 快捷命令：装好后终端输入 zhuanfa 直达菜单
SYSTEMD_UNIT="/etc/systemd/system/realm.service"
OPENRC_INIT="/etc/init.d/realm"
CURL_LOG="$(mktemp "${TMPDIR:-/tmp}/zhuanfa-curl.XXXXXX")" || exit 1
# F36：下载/安装中途被 Ctrl-C 打断时，/tmp 会留下 tmpdir（含 tarball）、
# staged 二进制、old_bin 备份。用登记表统一清理：EXIT 时清掉所有已登记项，
# INT/TERM 时先退出（触发 EXIT 清理），不留垃圾。
CLEANUP_PATHS=()
register_cleanup() { [ -n "${1:-}" ] && CLEANUP_PATHS+=("$1"); }
unregister_cleanup() {
    local _p="${1:-}" _i
    [ "${#CLEANUP_PATHS[@]}" -eq 0 ] && return 0
    for _i in "${!CLEANUP_PATHS[@]}"; do
        if [ "${CLEANUP_PATHS[$_i]}" = "$_p" ]; then unset "CLEANUP_PATHS[$_i]"; fi
    done
}
cleanup_temp_files() {
    local _p
    for _p in "${CLEANUP_PATHS[@]:-}"; do
        [ -n "$_p" ] && rm -rf "$_p"
    done
    rm -f "$CURL_LOG"
}
trap 'cleanup_temp_files' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# F21：并发锁。两个终端同时加/删规则会丢规则（读-改-写没锁）。
# main() 分发前拿一把非阻塞锁（flock -n），持有整个进程，退出时 fd 自动释放。
# 注意：不要用阻塞式 flock，会挂住。直接调函数（如 del_rule）的场景也可手动调这组函数。
LOCK_FD=""
acquire_lock() {
    # $1=锁文件（默认 $CONF_DIR/.lock）。
    # 返回 0=已持有；1=拿不到（本进程已持有、缺 flock 命令、建不出锁文件）；
    # 2=另一个 zhuanfa 会话正在运行。
    local lock_file="${1:-$CONF_DIR/.lock}"
    if [ -n "${LOCK_FD:-}" ]; then
        say_err "本进程已持有并发锁"
        return 1
    fi
    if ! command -v flock >/dev/null 2>&1; then
        say_err "缺少 flock 命令，无法加并发锁（请安装 util-linux）；为避免两个会话同时改规则，已停止"
        return 1
    fi
    mkdir -p "$(dirname "$lock_file")" 2>/dev/null || { say_err "无法创建锁文件目录：$(dirname "$lock_file")"; return 1; }
    exec {LOCK_FD}>"$lock_file" 2>/dev/null || { LOCK_FD=""; say_err "无法创建锁文件：$lock_file"; return 1; }
    if ! flock -n "$LOCK_FD" 2>/dev/null; then
        exec {LOCK_FD}>&- 2>/dev/null || true
        LOCK_FD=""
        say_err "另一个 zhuanfa 会话正在运行（锁：${lock_file}），请稍后再试"
        return 2
    fi
    return 0
}
release_lock() {
    if [ -n "${LOCK_FD:-}" ]; then
        flock -u "$LOCK_FD" 2>/dev/null || true
        exec {LOCK_FD}>&- 2>/dev/null || true
        LOCK_FD=""
    fi
    return 0
}

# 下载镜像前缀（按顺序挨个试）。
# 有些 VPS 直连 GitHub 很慢甚至连不上，后面几个是加速镜像，
# 脚本会自动轮询，哪个能下就用哪个，你不用操心。
MIRROR_PREFIXES=(
    "https://github.com"
    "https://gh-proxy.com/https://github.com"
    "https://ghproxy.net/https://github.com"
    "https://ghfast.top/https://github.com"
)

# 系统信息（detect_os 函数会自动填好）
PKG_MGR=""      # 包管理器：apt-get（Debian/Ubuntu）或 apk（Alpine）
INIT_SYSTEM=""  # 服务管理：systemd 或 openrc
UFW_INACTIVE_WARNED=0  # F32：ufw 未启用警告每个进程只提醒一次

# ==================== 彩色输出小工具 ====================
# 为了让重要信息一眼能看到：绿色=成功，黄色=提醒，红色=出错，蓝色=说明
C_RED='\033[0;31m'; C_GREEN='\033[0;32m'; C_YELLOW='\033[1;33m'; C_BLUE='\033[0;34m'; C_NC='\033[0m'

say_ok()   { printf '%b✓ %s%b\n' "$C_GREEN" "$*" "$C_NC"; }
say_info() { printf '%b%s%b\n' "$C_BLUE" "$*" "$C_NC"; }
say_warn() { printf '%b⚠ %s%b\n' "$C_YELLOW" "$*" "$C_NC"; }
say_err()  { printf '%b✗ %s%b\n' "$C_RED" "$*" "$C_NC" >&2; }
say_step() { printf '\n%b>>> %s%b\n' "$C_YELLOW" "$*" "$C_NC"; }

# ==================== 输入校验小工具 ====================
# 端口：1~65535，不接受前导 0（避免 0443 导致规则与 ss 监听检查不一致）
is_port() {
    [[ "${1:-}" =~ ^[1-9][0-9]{0,4}$ ]] && [ "$1" -le 65535 ]
}

# IPv4：四段数字，每段 0~255，不接受前导 0（避免八进制歧义）
is_ipv4() {
    local ip="${1:-}"
    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    local IFS='.'
    local -a parts
    read -ra parts <<< "$ip"
    [ "${#parts[@]}" -eq 4 ] || return 1
    local n
    for n in "${parts[@]}"; do
        [[ "$n" =~ ^(0|[1-9][0-9]{0,2})$ ]] || return 1
        [ "$n" -le 255 ] || return 1
    done
    return 0
}

# IPv6：严格校验标准格式与压缩格式（含 ::ffff:1.2.3.4），排除 cafe:443、1::2::3、::: 等非法输入
is_ipv6() {
    local ip="${1:-}"
    [[ "$ip" == *":"* ]] || return 1
    [[ "$ip" =~ ^[0-9a-fA-F:.]+$ ]] || return 1
    [[ "$ip" == *":::"* ]] && return 1
    if [[ "$ip" == :* ]] && [[ "$ip" != ::* ]]; then return 1; fi
    if [[ "$ip" == *: ]] && [[ "$ip" != *:: ]]; then return 1; fi

    if [[ "$ip" == *.* ]]; then
        local prefix="${ip%:*}"
        local suffix="${ip##*:}"
        is_ipv4 "$suffix" || return 1
        [[ "$prefix" == *.* ]] && return 1
        ip="${prefix}:0:0"
    fi

    local left="" right="" has_dd=0
    if [[ "$ip" == *"::"* ]]; then
        has_dd=1
        left="${ip%%::*}"
        right="${ip#*::}"
        [[ "$right" == *"::"* ]] && return 1
    else
        left="$ip"
    fi

    local count=0 seg
    local -a segs
    if [ -n "$left" ]; then
        IFS=':' read -ra segs <<< "$left"
        for seg in "${segs[@]}"; do
            [[ "$seg" =~ ^[0-9a-fA-F]{1,4}$ ]] || return 1
            count=$((count + 1))
        done
    fi
    if [ -n "$right" ]; then
        IFS=':' read -ra segs <<< "$right"
        for seg in "${segs[@]}"; do
            [[ "$seg" =~ ^[0-9a-fA-F]{1,4}$ ]] || return 1
            count=$((count + 1))
        done
    fi

    if [ "$has_dd" -eq 1 ]; then
        [ "$count" -le 7 ] || return 1
    else
        [ "$count" -eq 8 ] || return 1
    fi
    return 0
}

# 域名：允许 163.com、1.hk.example.com、localhost 等合法主机名；
# 拒绝 1.2.3.g、a..b、-bad.com、foo.123 等非法域名
is_domain() {
    local d="${1:-}"
    [ -n "$d" ] && [ "${#d}" -le 253 ] || return 1
    if [[ "$d" != *.* ]]; then
        [[ "$d" =~ ^[a-zA-Z]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]]
        return $?
    fi
    [[ "$d" == .* || "$d" == *. || "$d" == *..* ]] && return 1
    local IFS='.'
    local -a labels
    read -ra labels <<< "$d"
    local lbl last=""
    for lbl in "${labels[@]}"; do
        [[ "$lbl" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]] || return 1
        last="$lbl"
    done
    # 顶级域必须是 2 位以上字母或 punycode（xn--...）
    [[ "$last" =~ ^([a-zA-Z]{2,63}|[xX][nN]--[a-zA-Z0-9-]{1,59})$ ]]
}

# 规范化目标地址：去掉空白字符；若用户从节点链接直接粘贴了 [IPv6]，自动去掉方括号
normalize_target_addr() {
    local a
    a="$(printf '%s' "${1:-}" | tr -d '[:space:]')"
    if [[ "$a" == \[*\] ]] && [[ "$a" == *":"* ]]; then
        a="${a#\[}"
        a="${a%\]}"
    fi
    printf '%s' "$a"
}

# 目标地址：合法 IPv4（不含 0.0.0.0）、合法 IPv6（不含 ::）或合法域名
is_target_addr() {
    local a="${1:-}"
    [ -n "$a" ] || return 1
    if [[ "$a" =~ ^[0-9.]+$ ]]; then
        is_ipv4 "$a" && [ "$a" != "0.0.0.0" ]
        return $?
    fi
    if [[ "$a" == *":"* ]]; then
        is_ipv6 "$a" && [[ "$a" =~ [1-9a-fA-F] ]]
        return $?
    fi
    is_domain "$a"
}

is_loopback_addr() {
    # 先转小写再比对（LocalHost/LOCALHOST 都算）；127.0.0.0/8 整个段都算回环
    local _lb="${1:-}"
    _lb="$(printf '%s' "$_lb" | tr '[:upper:]' '[:lower:]')"
    case "$_lb" in
        localhost|::1|0:0:0:0:0:0:0:1) return 0 ;;
    esac
    if is_ipv4 "$_lb" && [[ "$_lb" =~ ^127\. ]]; then return 0; fi
    # IPv4 映射地址 ::ffff:127.x.x.x
    if [[ "$_lb" =~ ^::ffff:127\. ]]; then
        local _mapped="${_lb#::ffff:}"
        is_ipv4 "$_mapped" && return 0
    fi
    return 1
}

# 去掉首尾空白，并把中文输入法常打出来的全角数字/标点换成半角。
# 只动两端空白和全角符号，中间的空格留着（跳跃端口用空格分隔）。
normalize_typed() {
    local s="${1:-}"
    s="${s//　/ }"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    s="${s//０/0}"; s="${s//１/1}"; s="${s//２/2}"; s="${s//３/3}"; s="${s//４/4}"
    s="${s//５/5}"; s="${s//６/6}"; s="${s//７/7}"; s="${s//８/8}"; s="${s//９/9}"
    s="${s//Ｙ/Y}"; s="${s//ｙ/y}"; s="${s//Ｎ/N}"; s="${s//ｎ/n}"
    s="${s//，/,}"; s="${s//：/:}"; s="${s//－/-}"; s="${s//–/-}"; s="${s//—/-}"
    printf '%s' "$s"
}

# 去掉答案末尾的句号、问号，避免「是。」被当成看不懂
strip_tail_punct() {
    local s="${1:-}" prev
    while true; do
        prev="$s"
        case "$s" in
            *。) s="${s%。}" ;;
            *．) s="${s%．}" ;;
            *.)  s="${s%.}" ;;
            *！) s="${s%！}" ;;
            *!)  s="${s%!}" ;;
            *？) s="${s%？}" ;;
            *\?) s="${s%\?}" ;;
            *，) s="${s%，}" ;;
            *,)  s="${s%,}" ;;
        esac
        [ "$s" = "$prev" ] && break
    done
    printf '%s' "$s"
}

# 用户是不是想放弃当前这一步。备注里允许写「取消」，所以只在填地址/端口时用。
is_quit() {
    case "$(normalize_typed "${1:-}")" in
        q|Q|quit|exit|取消) return 0 ;;
    esac
    return 1
}

# 把一句是/否回答收成 y、n 或 ?（看不懂）。空字符串不算，调用方要先处理「直接回车」。
yn_meaning() {
    local s low
    s="$(strip_tail_punct "$(normalize_typed "${1:-}")")"
    [ -n "$s" ] || { printf '?'; return 0; }
    low="$(printf '%s' "$s" | tr '[:upper:]' '[:lower:]')"
    case "$low" in
        y|yes|是|是的|好|好的|对|对的|要|确认|行|可以|1) printf 'y' ;;
        n|no|否|不是|不|不要|不用|不好|不行|不对|取消|算了|跳过|0) printf 'n' ;;
        *) printf '?' ;;
    esac
}

# 通用提问：ask "提示语" "默认值" 变量名
# 直接回车 → 用默认值。提示里写明回车会填进什么，不再只写一个含糊的「默认」。
# 没给默认值就原样收下（由调用处再校验）。输入结束（Ctrl-D）返回 1。
ask() {
    local _ask_prompt="$1" _ask_default="$2" _ask_var="$3"
    local _ask_input="" _ask_line="" _ask_q=""
    if [ -n "$_ask_default" ]; then
        _ask_line="${_ask_prompt} [直接回车 = ${_ask_default}]"
    else
        _ask_line="${_ask_prompt}"
    fi
    # 问题用黄色，跟上面的蓝色说明分开，光标停在这一行末尾
    printf '%b%s:%b ' "$C_YELLOW" "$_ask_line" "$C_NC" >&2
    IFS= read -r _ask_input || return 1
    _ask_input="$(normalize_typed "$_ask_input")"
    if [ -z "$_ask_input" ] && [ -n "$_ask_default" ]; then
        _ask_input="$_ask_default"
    fi
    # 不用 printf -v：它在函数里做完 $(...) 之后，bash 3.2 会把值写进自己的局部变量，
    # 调用方一个字都收不到，向导等于白填。标识符校验后再赋值，避免 eval 被变量名带跑。
    [[ "$_ask_var" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
    printf -v _ask_q '%q' "$_ask_input"
    eval "${_ask_var}=${_ask_q}"
}

# 是/否提问：ask_yes "提示语" "默认(y/n)"
# 返回 0=是，1=否。EOF、超时、非交互下的乱输入都当否（不能在没人应答时误确认）。
# 交互终端里看不懂就再问，不能把「是」当成否，也不能把打错一个字当成取消整件事。
ask_yes() {
    local prompt="$1" default="${2:-n}"
    local hint ans meaning
    if [ "$default" = "y" ]; then
        hint="回车=是，n 或「否」=不是"
    else
        hint="回车=否，y 或「是」=是"
    fi
    while true; do
        printf '%b%s%b [%s]: ' "$C_YELLOW" "$prompt" "$C_NC" "$hint" >&2
        ans=""
        if [ -t 0 ]; then
            IFS= read -r ans || return 1
        else
            # 管道/非终端：读一行就走。没有数据不要干等（EOF 立刻返回，空管道最多等 1 秒）
            IFS= read -r -t 1 ans || return 1
        fi
        ans="$(normalize_typed "$ans")"
        if [ -z "$ans" ]; then
            [ "$default" = "y" ] && return 0
            return 1
        fi
        meaning="$(yn_meaning "$ans")"
        case "$meaning" in
            y) return 0 ;;
            n) return 1 ;;
        esac
        if [ ! -t 0 ]; then
            return 1
        fi
        say_err "没看懂「${ans}」。同意输入 y 或「是」，拒绝输入 n 或「否」。括号里写了直接回车算哪一个。"
    done
}

# 操作做完先停住。否则菜单马上重画，把「客户端怎么改」和报错顶出屏幕。
pause_return() {
    [ -t 0 ] || return 0
    echo ""
    printf '%b%s%b' "$C_YELLOW" "看完上面的结果后，按回车返回菜单" "$C_NC" >&2
    IFS= read -r _ || return 1
    return 0
}

# realm 配置里 remote 的写法：IPv6 地址要加方括号，不然会跟端口的冒号混淆
# 比如 ::1:8080 是错的，[::1]:8080 才对
fmt_remote() {
    local addr="$1" port="$2"
    addr="${addr#\[}"
    addr="${addr%\]}"
    if [[ "$addr" == *":"* ]]; then
        printf '[%s]:%s\n' "$addr" "$port"
    else
        printf '%s:%s\n' "$addr" "$port"
    fi
}

# ==================== 系统检测 ====================
need_root() {
    # realm 要监听端口、写系统目录，必须 root 权限
    if [ "$(id -u)" -ne 0 ]; then
        say_err "请用 root 权限运行，比如前面加 sudo："
        say_err "  sudo bash install.sh"
        exit 1
    fi
}

detect_os() {
    # 包管理器：Debian/Ubuntu 用 apt-get，Alpine 用 apk
    if command -v apt-get >/dev/null 2>&1; then
        PKG_MGR="apt-get"
    elif command -v apk >/dev/null 2>&1; then
        PKG_MGR="apk"
    else
        say_err "没找到 apt-get 也没找到 apk，这个系统我不认识，装不了"
        exit 1
    fi
    # 服务管理：有 systemctl 且确实以 systemd 启动；或 Alpine OpenRC
    if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
        INIT_SYSTEM="systemd"
    elif command -v rc-service >/dev/null 2>&1; then
        INIT_SYSTEM="openrc"
    elif command -v systemctl >/dev/null 2>&1; then
        say_err "检测到 systemctl，但当前环境不是以 systemd 启动（比如 Docker 容器），无法管理后台服务"
        exit 1
    else
        say_err "没找到 systemctl 也没找到 rc-service，不知道怎么管理服务"
        exit 1
    fi
    say_info "检测到系统：包管理=${PKG_MGR}，服务管理=${INIT_SYSTEM}"
}

apt_install_retry() {
    # 刚开机的机器常有系统自动更新占着 dpkg 锁：
    # DPkg::Lock::Timeout 让 apt 自己等锁 120 秒，还不行就多试几轮。
    local i
    if ! DEBIAN_FRONTEND=noninteractive apt-get update -qq -o DPkg::Lock::Timeout=120 >"$CURL_LOG" 2>&1; then
        say_warn "apt-get update 出错了，最后几行日志："
        tail -n 5 "$CURL_LOG" 2>/dev/null | sed 's/^/  /'
    fi
    for i in 1 2 3 4 5; do
        if DEBIAN_FRONTEND=noninteractive apt-get install -y -o DPkg::Lock::Timeout=120 "$@" >>"$CURL_LOG" 2>&1; then
            return 0
        fi
        if [ "$i" -eq 5 ]; then
            say_err "依赖安装失败（试了 5 次），最后几行日志："
            tail -n 8 "$CURL_LOG" 2>/dev/null | sed 's/^/  /'
            return 1
        fi
        say_warn "第 $i 次安装没成功（可能 dpkg 锁被系统更新占着），15 秒后重试…"
        sleep 15
    done
}

apk_install_retry() {
    # 与 apt_install_retry 对称：apk 也重试 3 次（网络抖动时直接失败太冤）。
    local i
    for i in 1 2 3; do
        if apk add --no-cache "$@" >"$CURL_LOG" 2>&1; then
            return 0
        fi
        if [ "$i" -eq 3 ]; then
            say_err "依赖安装失败（试了 3 次），最后几行日志："
            tail -n 8 "$CURL_LOG" 2>/dev/null | sed 's/^/  /'
            return 1
        fi
        say_warn "第 $i 次安装没成功，5 秒后重试…"
        sleep 5
    done
}

install_deps() {
    # 脚本依赖的小工具：curl 下载、tar 解压、ss 看端口占用、timeout 给目标探测做超时、ca-certificates 校验 HTTPS 证书
    say_step "检查必备小工具（curl/tar/ss/timeout/ca-certificates）"
    local need=()
    command -v curl >/dev/null 2>&1 || need+=("curl")
    command -v tar  >/dev/null 2>&1 || need+=("tar")
    command -v ss   >/dev/null 2>&1 || need+=("iproute2")  # ss 在 iproute2 包里
    command -v timeout >/dev/null 2>&1 || need+=("coreutils")  # F37：timeout 在 coreutils 包里，缺了目标探测会没有超时
    [ -e /etc/ssl/certs/ca-certificates.crt ] || need+=("ca-certificates")
    if [ "${#need[@]}" -eq 0 ]; then
        say_ok "小工具都齐了"
        return 0
    fi
    say_info "需要安装：${need[*]}，正在用 $PKG_MGR 安装…"
    if [ "$PKG_MGR" = "apt-get" ]; then
        apt_install_retry "${need[@]}" || return 1
    else
        apk_install_retry "${need[@]}" || return 1
    fi
    say_ok "小工具安装完成"
}

# 从一段文字里取出第一个 x.y.z。取不到返回 1。
parse_version_triplet() {
    local s="${1:-}"
    if [[ "$s" =~ ([0-9]+)\.([0-9]+)\.([0-9]+) ]]; then
        printf '%s %s %s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}"
        return 0
    fi
    return 1
}

# $1 的版本是否不低于 $2。两段文字里各取一个 x.y.z，按数字比较，不看前后缀。
realm_version_ge() {
    local a b a1 a2 a3 b1 b2 b3
    a="$(parse_version_triplet "${1:-}")" || return 1
    b="$(parse_version_triplet "${2:-}")" || return 1
    read -r a1 a2 a3 <<< "$a"
    read -r b1 b2 b3 <<< "$b"
    if [ "$a1" -ne "$b1" ]; then [ "$a1" -gt "$b1" ]; return; fi
    if [ "$a2" -ne "$b2" ]; then [ "$a2" -gt "$b2" ]; return; fi
    [ "$a3" -ge "$b3" ]
}

# ==================== 下载安装 realm ====================
detect_arch() {
    # realm 官方提供的是 musl 静态编译版：不依赖系统运行库，
    # Debian 和 Alpine 都能直接跑，所以这里直接选 musl 的包。
    local m
    m="$(uname -m)"
    case "$m" in
        x86_64)        echo "x86_64-unknown-linux-musl" ;;
        aarch64|arm64) echo "aarch64-unknown-linux-musl" ;;
        armv7l|armv7)  echo "armv7-unknown-linux-musleabihf" ;;
        armv6l|armv6)  echo "arm-unknown-linux-musleabihf" ;;
        *)
            say_err "你的 CPU 架构是 ${m}，realm 官方没提供这个架构的包，装不了"
            return 1
            ;;
    esac
}

get_realm_version() {
    # 先问 GitHub API 拿最新版本号；问不到（比如 GitHub 连不上）就用内置版本保底。
    # 注意：提示必须走 stderr（>&2），stdout 只输出版本号。
    say_info "正在查询 realm 最新版本…" >&2
    local ver=""
    ver="$(curl -fsSL --connect-timeout 8 --max-time 15 \
        "https://api.github.com/repos/$UPSTREAM_REPO/releases/latest" 2>/dev/null \
        | grep -o '"tag_name": *"[^" ]*"' | head -1 | cut -d'"' -f4)"
    if [[ "$ver" =~ ^v[0-9]+\.[0-9]+\.[0-9]+([-.][a-zA-Z0-9.]+)?$ ]]; then
        say_ok "官方最新版本：$ver" >&2
    else
        ver="$REALM_PIN_VERSION"
        say_warn "查不到最新版本（可能 GitHub 连不上），用内置版本 $ver 继续" >&2
    fi
    echo "$ver"
}

# F9：查某版本某架构包的官方 SHA256（GitHub releases API 的 asset digest 字段）。
# 输出 64 位十六进制（不含 sha256: 前缀）；查不到返回 1。
# 注意：asset 对象里 name 在 digest 前面，先定位到该包名那行，再取其后的 digest。
fetch_realm_digest() {
    local ver="$1" asset="$2" api_json digest=""
    api_json="$(curl -fsSL --connect-timeout 8 --max-time 15 \
        "https://api.github.com/repos/$UPSTREAM_REPO/releases/tags/$ver" 2>/dev/null)" || return 1
    digest="$(printf '%s\n' "$api_json" | awk -v name="realm-$asset.tar.gz" '
        /"name":/ { found = (index($0, "\"" name "\"") > 0) }
        found && /"digest": *"sha256:[0-9a-f]+/ {
            if (match($0, /sha256:[0-9a-f]+/)) { print substr($0, RSTART + 7, RLENGTH - 7); exit }
        }')"
    [ -n "$digest" ] || return 1
    printf '%s\n' "$digest"
}

download_realm() {
    # $1=版本号  $2=架构包名  $3=保存路径  $4=期望的 SHA256（可空；为空则不校验）
    # 按 MIRROR_PREFIXES 的顺序挨个试，哪个成功用哪个。
    local ver="$1" asset="$2" dest="$3" want_sha="${4:-}"
    local rel="/$UPSTREAM_REPO/releases/download/$ver/realm-$asset.tar.gz"
    local prefix url got_sha
    if [ -n "$want_sha" ] && ! command -v sha256sum >/dev/null 2>&1; then
        say_err "缺少 sha256sum 命令，无法校验下载包，已停止安装"
        return 1
    fi
    for prefix in "${MIRROR_PREFIXES[@]}"; do
        url="${prefix}${rel}"
        say_info "尝试下载：$url"
        # -f：服务器报错（如 404）就直接失败，不把错页存下来当压缩包
        # -L：跟随跳转；--connect-timeout 10：10 秒连不上就换源
        # --max-time 300：单个源最多等 5 分钟，免得卡死
        if curl -fSL --connect-timeout 10 --max-time 300 -o "$dest" "$url" 2>"$CURL_LOG"; then
            # F9：先验 SHA256 再验包内容；不匹配就换下一个源（镜像可能被投毒或下错包）
            if [ -n "$want_sha" ]; then
                got_sha="$(sha256sum "$dest" 2>/dev/null | awk '{ print $1 }')"
                if [ "$got_sha" != "$want_sha" ]; then
                    say_warn "下载包的 SHA256 与官方不符（可能被篡改或下错了包），换下一个源"
                    continue
                fi
            fi
            # 简单验货：压缩包里必须能解出名叫 realm（或 ./realm）的文件
            if tar -tzf "$dest" 2>/dev/null | grep -Eq '^(\./)?realm$'; then
                say_ok "下载成功，验货通过"
                return 0
            fi
            say_warn "下载下来的文件解不开（可能下了个错页），换下一个源"
        else
            say_warn "这个源失败了，换下一个（报错：$(tail -n 1 "$CURL_LOG" 2>/dev/null | head -c 100)）"
        fi
    done
    say_err "所有下载源都失败了。常见原因：这台机器连不上 GitHub，换个网络或挂代理再试"
    return 1
}

install_realm_bin() {
    say_step "安装 realm 二进制文件"
    local ver asset tmpdir staged bin_dir
    asset="$(detect_arch)" || return 1
    # 先拿最新版本号（查不到就用内置版保底，get_realm_version 内部会提示）。
    ver="$(get_realm_version)"
    # 已经装过且能跑 → 先比对版本：已是最新就直接返回，不再问“要不要重装”
    # （菜单 1 本就是“安装/更新”，已是最新时反复追问只会让人以为卡住了）。
    if [ -x "$BIN_PATH" ] && "$BIN_PATH" --help >/dev/null 2>&1; then
        say_ok "检测到 realm 已经装过了（${BIN_PATH}）"
        local _cur_ver="" _want_ver="${ver#v}"
        _cur_ver="$("$BIN_PATH" --version 2>/dev/null | head -n 1 || true)"
        [ -z "$_cur_ver" ] && _cur_ver="$("$BIN_PATH" --help 2>/dev/null | head -n 1 || true)"
        # 用 x.y.z 数字比较。以前用「当前版本字符串是否包含目标版本」，
        # 2.9.10 会把 2.9.1 包进去，误判成已是最新，菜单 1 就不再提示更新。
        if [ -n "$_cur_ver" ] && realm_version_ge "$_cur_ver" "$_want_ver"; then
            say_ok "当前版本不低于 ${ver}，无需更新"
            return 0
        fi
        if [ -n "$_cur_ver" ]; then
            say_info "当前版本：${_cur_ver}；最新版本：${ver}"
        else
            say_info "最新版本：${ver}（当前版本无法识别）"
        fi
        if ! ask_yes "要更新到 ${ver} 吗（会覆盖现在装的版本）" "n"; then
            say_info "保留现有版本，跳过下载"
            return 0
        fi
    fi
    say_info "目标安装包：realm-${asset}.tar.gz（版本 ${ver}）"
    # F9：定期望 SHA256。保底版用内置常量；新版问 GitHub API；都拿不到就明确
    # 告诉用户本次不校验，让用户确认后再装（默认不装）。
    local want_sha=""
    if [ "$ver" = "$REALM_PIN_VERSION" ]; then
        want_sha="$(realm_pinned_sha256 "$asset" || true)"
    fi
    if [ -z "$want_sha" ]; then
        want_sha="$(fetch_realm_digest "$ver" "$asset" 2>/dev/null || true)"
    fi
    if [ -z "$want_sha" ]; then
        say_warn "拿不到版本 $ver 的官方 SHA256，本次安装无法校验下载包是否被篡改"
        if ! ask_yes "校验不了安装包，仍要继续安装吗" "n"; then
            say_info "已取消安装"
            return 1
        fi
    fi
    tmpdir="$(mktemp -d)" || return 1
    register_cleanup "$tmpdir"
    if ! download_realm "$ver" "$asset" "$tmpdir/realm.tar.gz" "$want_sha"; then
        rm -rf "$tmpdir"
        unregister_cleanup "$tmpdir"
        return 1
    fi
    say_info "正在解压安装…"
    if ! tar -xzf "$tmpdir/realm.tar.gz" -C "$tmpdir" \
        || [ ! -f "$tmpdir/realm" ] \
        || ! chmod +x "$tmpdir/realm" \
        || ! "$tmpdir/realm" --help >/dev/null 2>&1; then
        rm -rf "$tmpdir"
        unregister_cleanup "$tmpdir"
        say_err "下载的 realm 无法运行，原版本未被覆盖"
        return 1
    fi
    bin_dir="$(dirname "$BIN_PATH")"
    mkdir -p "$bin_dir" || { rm -rf "$tmpdir"; unregister_cleanup "$tmpdir"; return 1; }
    staged="$(mktemp "${BIN_PATH}.XXXXXX")" || { rm -rf "$tmpdir"; unregister_cleanup "$tmpdir"; return 1; }
    register_cleanup "$staged"
    if ! cp "$tmpdir/realm" "$staged" || ! chmod +x "$staged" || ! mv -f "$staged" "$BIN_PATH"; then
        rm -f "$staged"
        rm -rf "$tmpdir"
        unregister_cleanup "$staged"
        unregister_cleanup "$tmpdir"
        say_err "安装 realm 文件失败，原版本未被覆盖"
        return 1
    fi
    rm -rf "$tmpdir"
    unregister_cleanup "$staged"
    unregister_cleanup "$tmpdir"
    # 最终验货：二进制必须能跑起来（架构不对时这里会挂），且版本要与目标版本一致。
    # F19：先跑 --version 核对（realm 输出如 "Realm 2.9.6 ..."），不支持再看 --help 首行；
    # 两处都拿不到版本号时只警告不断言（realm 的 --help 首行是简介、没有版本号）。
    if "$BIN_PATH" --help >/dev/null 2>&1; then
        local got_ver="" want_ver="${ver#v}"
        got_ver="$("$BIN_PATH" --version 2>/dev/null | head -n 1 || true)"
        if [ -z "$got_ver" ]; then
            got_ver="$("$BIN_PATH" --help 2>/dev/null | head -n 1 || true)"
        fi
        if [ -z "$got_ver" ]; then
            say_warn "无法核对 realm 版本（--version/--help 均未输出版本号），已按能运行放行"
            say_ok "realm 安装成功：${BIN_PATH}（版本 ${ver}，未核对）"
        elif [[ "$got_ver" == *"$want_ver"* ]]; then
            say_ok "realm 安装成功：${BIN_PATH}（版本 ${ver}）"
        else
            say_err "下载的 realm 版本与目标版本不符（目标 ${ver}，实际：${got_ver}），原版本未被覆盖"
            return 1
        fi
    else
        say_err "文件装好了但运行失败，可能是 CPU 架构不匹配，请检查"
        return 1
    fi
}

# ==================== 服务管理（屏蔽 systemd / OpenRC 差异） ====================
service_stop()    { if [ "$INIT_SYSTEM" = "openrc" ]; then rc-service realm stop;    else systemctl stop realm;    fi; }
service_restart() { if [ "$INIT_SYSTEM" = "openrc" ]; then rc-service realm restart; else systemctl restart realm; fi; }
service_enable() {
    if [ "$INIT_SYSTEM" = "openrc" ]; then
        rc-update add realm default >/dev/null 2>&1
    else
        systemctl enable realm >/dev/null 2>&1
    fi
}
service_is_active() {
    if [ "$INIT_SYSTEM" = "openrc" ]; then
        rc-service realm status >/dev/null 2>&1
    else
        systemctl is-active --quiet realm 2>/dev/null
    fi
}
service_is_enabled() {
    if [ "$INIT_SYSTEM" = "openrc" ]; then
        rc-update show default 2>/dev/null | awk '$1 == "realm" { found=1 } END { exit !found }'
    else
        systemctl is-enabled --quiet realm 2>/dev/null
    fi
}

# F12：重启服务并等它真正起来：重启一次，之后最多等 3 秒（每秒查一次 service_is_active）。
# 服务启动稍慢时，单次 sleep 1 就判失败会误触发回滚；change_rules / do_install / do_restart 共用。
wait_service_active() {
    service_restart || return 1
    local attempt
    for attempt in 1 2 3; do
        sleep 1
        service_is_active && return 0
    done
    return 1
}

write_service() {
    # 给 realm 写服务文件，并设开机自启。
    # 服务文件是脚本自己生成的，不依赖系统自带——
    # Alpine 很多软件包根本不带 OpenRC 脚本，这个坑我们替你踩过了。
    # F5：写临时文件 + mv 原子替换，写一半失败不会留下截断的 unit；
    # 覆盖旧 unit 前先备份一份，daemon-reload / 开机自启失败时恢复旧文件。
    say_step "配置 realm 系统服务（开机自启）"
    mkdir -p "$CONF_DIR" || return 1
    local svc_file="$SYSTEMD_UNIT" svc_tmp="" svc_bak=""
    [ "$INIT_SYSTEM" = "openrc" ] && svc_file="$OPENRC_INIT"
    mkdir -p "$(dirname "$svc_file")" || { say_err "创建服务目录失败：$(dirname "$svc_file")"; return 1; }
    if [ -f "$svc_file" ]; then
        svc_bak="$(mktemp "$(dirname "$svc_file")/.realm-service.bak.XXXXXX")" || return 1
        cp -p "$svc_file" "$svc_bak" || { rm -f "$svc_bak"; say_err "备份服务文件失败：$svc_file"; return 1; }
    fi
    svc_tmp="$(mktemp "$(dirname "$svc_file")/.realm-service.XXXXXX")" || { rm -f "$svc_bak"; return 1; }
    if [ "$INIT_SYSTEM" = "systemd" ]; then
        cat > "$svc_tmp" <<'EOF'
[Unit]
Description=realm 高性能端口转发
After=network-online.target firewalld.service ufw.service netfilter-persistent.service
Wants=network-online.target

[Service]
Type=simple
# 端口跳跃的 iptables 规则：开机/重启时重新铺一遍；前面的 - 表示没开跳跃（文件不存在）也不影响启动
ExecStartPre=-/bin/sh /etc/realm/hop.sh
ExecStart=/usr/local/bin/realm -c /etc/realm/config.json
Restart=on-failure
RestartSec=5
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
    else
        # OpenRC：realm 自己不会转后台，靠 command_background=true 让 OpenRC 托管它
        cat > "$svc_tmp" <<'EOF'
#!/sbin/openrc-run
name="realm 高性能端口转发"
command="/usr/local/bin/realm"
command_args="-c /etc/realm/config.json"
command_background=true
pidfile="/run/realm.pid"

depend() {
    need net
    after firewall iptables
}

# 端口跳跃的 iptables 规则：开机/重启时重新铺一遍，没开跳跃就跳过
start_pre() {
    [ -f /etc/realm/hop.sh ] && sh /etc/realm/hop.sh
    return 0
}
EOF
        chmod +x "$svc_tmp" || { rm -f "$svc_tmp" "$svc_bak"; say_err "设置服务文件权限失败"; return 1; }
    fi
    if ! mv -f "$svc_tmp" "$svc_file"; then
        rm -f "$svc_tmp" "$svc_bak"
        say_err "写入服务文件失败：$svc_file"
        return 1
    fi
    if [ "$INIT_SYSTEM" = "systemd" ]; then
        if ! systemctl daemon-reload; then
            say_err "systemd daemon-reload 失败"
            [ -n "$svc_bak" ] && { cp -p "$svc_bak" "$svc_file" 2>/dev/null; systemctl daemon-reload >/dev/null 2>&1 || true; }
            rm -f "$svc_bak"
            return 1
        fi
    fi
    if ! service_enable; then
        say_err "设置 realm 开机自启失败"
        [ -n "$svc_bak" ] && { cp -p "$svc_bak" "$svc_file" 2>/dev/null; [ "$INIT_SYSTEM" = "systemd" ] && systemctl daemon-reload >/dev/null 2>&1 || true; }
        rm -f "$svc_bak"
        return 1
    fi
    rm -f "$svc_bak"
    say_ok "服务已配置，开机自动启动"
}

# ==================== 配置生成 ====================
# 规则清单 rules.list：纯文本，一行一条，格式：
#   监听端口|目标地址|目标端口|备注
# 比如：
#   10000|8.8.8.8|443|转发到香港落地机
ensure_rules_file() {
    if [ ! -f "$RULES_FILE" ]; then
        mkdir -p "$CONF_DIR" || { say_err "创建配置目录失败：$CONF_DIR"; return 1; }
        printf '# 格式：监听端口|目标地址|目标端口|备注\n' > "$RULES_FILE" || { say_err "创建规则文件失败：$RULES_FILE"; return 1; }
    fi
}

# 判断一条规则的字段是否合法（确保 list_rules / gen_config / del_rule / has_rules 口径一致）
is_valid_rule_fields() {
    local lport="${1:-}" raddr="${2:-}" rport="${3:-}"
    [ -n "$lport" ] || return 1
    case "$lport" in \#*) return 1 ;; esac
    is_port "$lport" && is_target_addr "$raddr" && is_port "$rport"
}

gen_config() {
    # 每次增删规则后都调它，根据 rules.list 重新生成 realm 的 config.json（原子替换）
    # F20：监听端口重复即失败（调用方走回滚），不让手改坏的 rules.list 直接击垮服务；
    # 失败时不碰旧 config.json。
    mkdir -p "$CONF_DIR" || return 1
    local tmp
    tmp="$(mktemp "$CONF_DIR/.config.json.XXXXXX")" || return 1
    {
        echo '{'
        echo '  "log": {"level": "warn", "output": "stdout"},'
        # no_tcp=false 且 use_udp=true：TCP 和 UDP 一起转，小白不用纠结选协议
        echo '  "network": {"no_tcp": false, "use_udp": true},'
        echo '  "endpoints": ['
        local first=1 lport raddr rport note
        local -A seen_ports=()
        if [ -f "$RULES_FILE" ]; then
            while IFS='|' read -r lport raddr rport note || [ -n "${lport:-}" ]; do
                is_valid_rule_fields "${lport:-}" "${raddr:-}" "${rport:-}" || continue
                if [ -n "${seen_ports[$lport]:-}" ]; then
                    say_err "规则文件里监听端口 $lport 重复了，请先修正：$RULES_FILE"
                    rm -f "$tmp"
                    return 1
                fi
                seen_ports[$lport]=1
                if [ "$first" -eq 1 ]; then first=0; else echo ","; fi
                # 监听地址写 0.0.0.0：本机所有 IPv4 地址都能连
                printf '    {"listen": "0.0.0.0:%s", "remote": "%s"}' \
                    "$lport" "$(fmt_remote "$raddr" "$rport")"
            done < "$RULES_FILE"
        fi
        [ "$first" -eq 0 ] && echo ""
        echo '  ]'
        echo '}'
    } > "$tmp" && mv -f "$tmp" "$CONF_FILE" || { rm -f "$tmp"; return 1; }
}

# 查某个监听端口是否已经有规则了（精确匹配第一列，防正则注入）
rule_exists() {
    is_port "${1:-}" || return 1
    [ -f "$RULES_FILE" ] || return 1
    awk -F'|' -v p="$1" '$1 == p { found=1; exit } END { exit !found }' "$RULES_FILE"
}

has_rules() {
    [ -f "$RULES_FILE" ] || return 1
    local lport raddr rport note warned=0
    while IFS='|' read -r lport raddr rport note || [ -n "${lport:-}" ]; do
        is_valid_rule_fields "${lport:-}" "${raddr:-}" "${rport:-}" && return 0
        # 空行与注释行不算；其余非法行只警告一次（不逐行刷屏）
        case "${lport:-}" in ''|\#*) continue ;; esac
        if [ "$warned" -eq 0 ]; then
            warned=1
            say_warn "规则文件里有非法行，已跳过：$RULES_FILE"
        fi
    done < "$RULES_FILE"
    return 1
}

# ==================== 防火墙放行 ====================
record_firewall_rule() {
    mkdir -p "$CONF_DIR" || return 1
    local entry="$1|$2|$3"
    if [ -f "$FIREWALL_FILE" ] && grep -qxF "$entry" "$FIREWALL_FILE"; then return 0; fi
    printf '%s\n' "$entry" >> "$FIREWALL_FILE"
}

open_firewall() {
    # $1=端口。转发端口必须在防火墙放行，不然外面连不进来。
    # 按 ufw → firewalld → iptables 的顺序，能用哪个用哪个。
    # 注意：云厂商的安全组/防火墙在控制台里，脚本够不着，那个要自己去开。
    local port="$1" proto failed=0
    if command -v ufw >/dev/null 2>&1; then
        local ufw_out
        ufw_out="$(LC_ALL=C ufw status 2>/dev/null || true)"
        if printf '%s\n' "$ufw_out" | grep -q "Status: active"; then
            for proto in tcp udp; do
                if ! printf '%s\n' "$ufw_out" | awk -v rule="$port/$proto" -v bare="$port" '
                    ($1 == rule || $1 == bare) && $2 == "ALLOW" && ($3 == "Anywhere" || ($3 == "IN" && $4 == "Anywhere")) { found=1 }
                    END { exit !found }'; then
                    # F16：同端口已有 DENY/REJECT 时，ufw 按顺序先匹配前面的 DENY，
                    # 后补的 ALLOW 不生效。只警告、不自动 ufw insert 1 allow
                    #（插队改规则顺序会让用户困惑），让用户自己处理。
                    if printf '%s\n' "$ufw_out" | awk -v rule="$port/$proto" -v bare="$port" '
                        ($1 == rule || $1 == bare) && ($2 == "DENY" || $2 == "REJECT") { found=1 }
                        END { exit !found }'; then
                        say_warn "ufw 里已有 $port/$proto 的 DENY/REJECT 规则（排在前面会先匹配），即使补一条 ALLOW 也可能不生效；请用 ufw status numbered 查看并手动处理"
                    fi
                    if ufw allow "$port/$proto" >/dev/null 2>&1; then
                        record_firewall_rule "$port" ufw "$proto" || { say_warn "无法记录 $port/$proto 的防火墙归属"; failed=1; }
                        # F16：成功后复核 ufw status，确认 ALLOW 真的生效了
                        local ufw_out2
                        ufw_out2="$(LC_ALL=C ufw status 2>/dev/null || true)"
                        if ! printf '%s\n' "$ufw_out2" | awk -v rule="$port/$proto" -v bare="$port" '
                            ($1 == rule || $1 == bare) && $2 == "ALLOW" && ($3 == "Anywhere" || ($3 == "IN" && $4 == "Anywhere")) { found=1 }
                            END { exit !found }'; then
                            say_warn "ufw 放行 $port/$proto 后复核未见 ALLOW 生效，请检查 ufw 规则顺序"
                            failed=1
                        fi
                    else
                        say_warn "ufw 放行 $port/$proto 失败，请检查防火墙"
                        failed=1
                    fi
                fi
            done
            if [ "$failed" -eq 0 ]; then say_ok "系统防火墙已放行 ${port}（ufw，TCP+UDP）"; fi
            return "$failed"
        fi
        # F32：ufw 装着但没启用——后面会绕过 ufw 直接写 iptables/firewalld，
        # 之后 ufw enable 会冲掉这些规则。每个进程只提醒一次。
        if [ "${UFW_INACTIVE_WARNED:-0}" -eq 0 ]; then
            UFW_INACTIVE_WARNED=1
            say_warn "ufw 已安装但未启用：本次绕过 ufw 直接写 iptables/firewalld；之后执行 ufw enable 会冲掉这些规则，建议先启用 ufw（ufw enable）或确认一直走 iptables"
        fi
    fi
    if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
        local fw_changed=0
        for proto in tcp udp; do
            if ! firewall-cmd --permanent --query-port="$port/$proto" >/dev/null 2>&1; then
                if firewall-cmd --permanent --add-port="$port/$proto" >/dev/null 2>&1; then
                    fw_changed=1
                    record_firewall_rule "$port" firewalld "$proto" || { say_warn "无法记录 $port/$proto 的防火墙归属"; failed=1; }
                else
                    say_warn "firewalld 放行 $port/$proto 失败，请检查防火墙"
                    failed=1
                fi
            elif ! firewall-cmd --query-port="$port/$proto" >/dev/null 2>&1; then
                fw_changed=1
            fi
        done
        if [ "$fw_changed" -eq 1 ]; then
            firewall-cmd --reload >/dev/null 2>&1 || failed=1
        fi
        if [ "$failed" -eq 0 ]; then say_ok "系统防火墙已放行 ${port}（firewalld，TCP+UDP）"; fi
        return "$failed"
    fi
    if command -v iptables >/dev/null 2>&1; then
        # 已有规则可能是管理员手工添加的，不登记为本脚本所有。
        # F17：新加的规则带 --comment "zhuanfa-<port>" 备注，回收时只删自己的。
        local ipt_changed=0
        for proto in tcp udp; do
            if ! iptables -w 5 -C INPUT -p "$proto" --dport "$port" -m comment --comment "zhuanfa-$port" -j ACCEPT >/dev/null 2>&1; then
                if iptables -w 5 -I INPUT -p "$proto" --dport "$port" -m comment --comment "zhuanfa-$port" -j ACCEPT >/dev/null 2>&1; then
                    ipt_changed=1
                    record_firewall_rule "$port" iptables "$proto" || { say_warn "无法记录 $port/$proto 的防火墙归属"; failed=1; }
                else
                    say_warn "iptables 放行 $port/$proto 失败，请检查防火墙"
                    failed=1
                fi
            fi
        done
        # F15：存盘失败要警告（重启后放行可能失效），并算本次放行未完成
        if [ "$ipt_changed" -eq 1 ]; then
            local _svrc=0
            save_firewall 1 || _svrc=$?
            if [ "$_svrc" -ne 0 ]; then
                say_warn "iptables 规则已放行但存盘失败（save_firewall 返回 ${_svrc}），重启后 $port 的放行可能失效"
                failed=1
            fi
        fi
        if [ "$failed" -eq 0 ]; then say_ok "系统防火墙已放行 ${port}（iptables，TCP+UDP）"; fi
        return "$failed"
    fi
    say_warn "没找到能用的防火墙工具，端口 $port 没自动放行；如果外面连不进来，先检查防火墙/安全组"
    return 1
}

# ufw status 里是否有本脚本口径的放行规则（$1=端口 $2=tcp|udp）。
# 与 open_firewall 的判断一致：ALLOW 且来源 Anywhere；DENY、限来源 IP 的不算。
ufw_rule_present() {
    local port="$1" proto="$2" ufw_out
    ufw_out="$(LC_ALL=C ufw status 2>/dev/null || true)"
    printf '%s\n' "$ufw_out" | awk -v rule="$port/$proto" -v bare="$port" '
        ($1 == rule || $1 == bare) && $2 == "ALLOW" && ($3 == "Anywhere" || ($3 == "IN" && $4 == "Anywhere")) { found=1 }
        END { exit !found }'
}

# ufw status numbered 里 $1/$2 的 ALLOW 规则有几条（F17：多条就含糊不清）。
# 输出数字；ufw status numbered 读不到时输出空并返回 1。
ufw_allow_count() {
    local port="$1" proto="$2" numbered
    numbered="$(LC_ALL=C ufw status numbered 2>/dev/null)" || return 1
    [ -n "$numbered" ] || return 1
    printf '%s\n' "$numbered" | awk -v rule="$port/$proto" -v bare="$port" '
        { f=1; if ($1 ~ /^\[/) f=3
          if (($f == rule || $f == bare) && $(f+1) == "ALLOW" && ($(f+2) == "Anywhere" || ($(f+2) == "IN" && $(f+3) == "Anywhere"))) c++ }
        END { print c+0 }'
}

close_firewall() {
    # 只回收自己添加的规则，且使用当时记录的后端；旧安装没有登记的规则保留。
    # 返回 0 = 指定端口的登记规则已全部回收（或本来就不存在）；
    # 非 0 = 有规则未回收，未回收的记录保留在 firewall.list 里，下次还会再试（F6/F14）。
    local port="$1" saved_port backend proto tmp
    local reload_firewalld=0 save_ipt=0 failed=0 rc
    local removed_ipt="" _svrc
    [ -f "$FIREWALL_FILE" ] || return 0
    mkdir -p "$CONF_DIR" || return 1
    tmp="$(mktemp "$CONF_DIR/.firewall.XXXXXX")" || return 1
    while IFS='|' read -r saved_port backend proto || [ -n "${saved_port:-}" ]; do
        [ -z "${saved_port:-}" ] && continue
        if [ "$saved_port" != "$port" ]; then
            printf '%s|%s|%s\n' "$saved_port" "$backend" "$proto" >> "$tmp"
            continue
        fi
        rc=0
        case "$backend" in
            ufw)
                if command -v ufw >/dev/null 2>&1; then
                    # F14：先查 ufw status——这条 ALLOW 根本不存在就是已清理干净，
                    # 直接丢弃记录；只有删除命令本身失败才算失败。
                    # F17：再用 status numbered 核对条数，多条相同规则时含糊不清，
                    # 留给用户手动处理并保留记录。
                    if ufw_rule_present "$port" "$proto"; then
                        local _n=""
                        if ! _n="$(ufw_allow_count "$port" "$proto")"; then
                            say_warn "无法核对 ufw 规则（ufw status numbered 读不到），$port/$proto 的记录已保留，请手动处理"
                            rc=1
                        elif [ "$_n" -gt 1 ]; then
                            say_warn "ufw 里有 $_n 条 $port/$proto 的放行规则，分不清哪条是本脚本加的，请手动处理（ufw status numbered），记录已保留"
                            rc=1
                        elif ! ufw --force delete allow "$port/$proto" >/dev/null 2>&1; then
                            rc=1
                        fi
                    fi
                else
                    rc=1
                fi
                ;;
            firewalld)
                if command -v firewall-cmd >/dev/null 2>&1; then
                    if firewall-cmd --permanent --query-port="$port/$proto" >/dev/null 2>&1; then
                        if firewall-cmd --permanent --remove-port="$port/$proto" >/dev/null 2>&1; then
                            reload_firewalld=1
                        else
                            rc=1
                        fi
                    fi
                else
                    rc=1
                fi
                ;;
            iptables)
                if command -v iptables >/dev/null 2>&1; then
                    # F17：先按带备注的规则删（本次改动后新加的规则都有 zhuanfa-<port> 备注）；
                    # 删不掉再按规格删旧规则（无备注），并警告。
                    if iptables -w 5 -C INPUT -p "$proto" --dport "$port" -m comment --comment "zhuanfa-$port" -j ACCEPT >/dev/null 2>&1; then
                        if iptables -w 5 -D INPUT -p "$proto" --dport "$port" -m comment --comment "zhuanfa-$port" -j ACCEPT >/dev/null 2>&1; then
                            save_ipt=1
                            removed_ipt="$removed_ipt $port|iptables|$proto"
                        else
                            rc=1
                        fi
                    elif iptables -w 5 -C INPUT -p "$proto" --dport "$port" -j ACCEPT >/dev/null 2>&1; then
                        say_warn "$port/$proto 有一条无备注的旧 iptables 规则，已按规格删除（无法确认是不是本脚本加的）"
                        if iptables -w 5 -D INPUT -p "$proto" --dport "$port" -j ACCEPT >/dev/null 2>&1; then
                            save_ipt=1
                            removed_ipt="$removed_ipt $port|iptables|$proto"
                        else
                            rc=1
                        fi
                    fi
                    # 两条 -C 都不中 = 规则已被人手动删掉，算已清理
                else
                    rc=1
                fi
                ;;
            *)
                rc=1
                ;;
        esac
        if [ "$rc" -ne 0 ]; then
            say_warn "未能回收 $backend 的 $port/$proto 放行规则，请手动检查"
            printf '%s|%s|%s\n' "$saved_port" "$backend" "$proto" >> "$tmp"
            failed=1
        fi
    done < "$FIREWALL_FILE"
    # F14：firewalld 改了永久配置要先 reload 成功再落盘新表；reload 失败则
    # 不动旧表（记录保留，下次再试），直接返回失败。
    if [ "$reload_firewalld" -eq 1 ]; then
        if ! firewall-cmd --reload >/dev/null 2>&1; then
            say_err "firewalld 重载失败，$port 的防火墙记录已保留；请手动运行：firewall-cmd --reload"
            rm -f "$tmp"
            return 1
        fi
    fi
    mv -f "$tmp" "$FIREWALL_FILE" || { rm -f "$tmp"; return 1; }
    if [ "$save_ipt" -eq 1 ]; then
        # F15：存盘失败要警告并算本次回收未完成（存盘里的旧规则重启后会复活，
        # 所以把本次删掉的登记加回去，下次还会再试）；返回 2 表示本来就没
        # 有持久化服务，重启后规则自然消失，不算失败。
        _svrc=0
        save_firewall 0 || _svrc=$?
        if [ "$_svrc" -eq 1 ]; then
            say_warn "iptables 规则已删除但存盘失败，重启后 $port 的放行规则可能复活；记录已保留"
            local _rp
            for _rp in $removed_ipt; do printf '%s\n' "$_rp" >> "$FIREWALL_FILE"; done
            failed=1
        fi
    fi
    return "$failed"
}

save_firewall() {
    # 把当前 iptables 规则存盘，重启后还在。
    # $1=1 允许按需安装 iptables-persistent；$1=0 只在已安装持久化服务时存盘（避免删规则/卸载时误装包）。
    # ufw / firewalld 自己会持久化，不要在它们启用时调用本函数。
    # 返回值：0=已保存；1=保存失败；2=无持久化服务（Alpine 缺 init 脚本，或 Debian 未装
    # netfilter-persistent 且不允许安装）。调用方按返回值警告（F15）。
    local allow_install="${1:-0}"
    if [ "$PKG_MGR" = "apk" ]; then
        if [ -f /etc/init.d/iptables ]; then
            rc-update add iptables default >/dev/null 2>&1 || return 1
            /etc/init.d/iptables save >/dev/null 2>&1 || return 1
            return 0
        fi
        return 2
    fi
    if command -v netfilter-persistent >/dev/null 2>&1; then
        netfilter-persistent save >/dev/null 2>&1 || return 1
        return 0
    fi
    if [ "$allow_install" -eq 1 ] && [ "$PKG_MGR" = "apt-get" ] && command -v iptables-save >/dev/null 2>&1; then
        DEBIAN_FRONTEND=noninteractive apt-get install -y -o DPkg::Lock::Timeout=120 iptables-persistent >/dev/null 2>&1 || return 1
        if command -v netfilter-persistent >/dev/null 2>&1; then
            netfilter-persistent save >/dev/null 2>&1 || return 1
            return 0
        fi
        return 1
    fi
    return 2
}

get_public_ip() {
    # 尽量拿本机公网 IPv4（realm 监听 0.0.0.0，强制 -4 避免双栈机拿到 IPv6）
    local url ip=""
    for url in "https://api4.ipify.org" "https://ipv4.icanhazip.com" "https://ipinfo.io/ip" "https://ifconfig.me/ip"; do
        ip="$(curl -4 -fsSL --connect-timeout 4 --max-time 6 "$url" 2>/dev/null | tr -d '[:space:]' || true)"
        if is_ipv4 "$ip"; then
            printf '%s\n' "$ip"
            return 0
        fi
    done
    return 0
}

# ==================== 端口跳跃（给 Hysteria2 节点用） ====================
# 原理：Hysteria2 的"端口跳跃"其实只有一个真实端口，是靠 iptables
# 把一串 UDP 端口都导到这个真实端口上。中转机也照这个思路：
# realm 只监听一个端口，再用 iptables 把这些 UDP 端口全部导给它。
# 客户端在这串端口里随便跳，最后都进同一条转发规则。
# 跳跃端口可以是一段范围（20000-50000），也可以是单个端口
# （21933 47893 32718 38244），还可以混着写（21933,47893,20000-20010）。

# 跳跃端口规格：单个端口、一段范围、或二者混写，逗号/空格分隔。
# 比如：21933 47893 32718 38244、21933,47893、20000-50000、21933,47893,20000-20010
# 输出规范形式：按起始端口排序，单个端口只写数字，范围写 N-M，逗号分隔。
# 用法：parse_hop_spec "输入" 输出变量名
# 注意：bash 的 local 是动态作用域。parse_hop_spec 内部若用与调用方同名的
# local 变量（如都叫 spec），printf -v 写输出时会写到函数自己的局部变量，
# 调用方拿不到规范值。所以内部变量名一律加 _hop_ 前缀，不与调用方重名。
parse_hop_spec() {
    local _hop_in="${1:-}" _hop_out_var="$2"
    [ -n "$_hop_in" ] || return 1
    local -a starts=() ends=()
    local norm tok s e i _rs _re
    norm="$(printf '%s' "$_hop_in" | tr ',' ' ')"
    local -a toks
    read -ra toks <<< "$norm"
    [ "${#toks[@]}" -gt 0 ] || return 1
    for tok in "${toks[@]}"; do
        if [[ "$tok" =~ ^([0-9]{1,5})[-:]([0-9]{1,5})$ ]]; then
            # 立刻存下来：后面调 is_port 会覆盖 BASH_REMATCH
            _rs="${BASH_REMATCH[1]}"; _re="${BASH_REMATCH[2]}"
            # 先按字符串校验（is_port 会拒前导 0、拒超范围），再转数字
            is_port "$_rs" && is_port "$_re" || return 1
            s=$((10#$_rs))
            e=$((10#$_re))
            [ "$s" -le "$e" ] || return 1
        elif [[ "$tok" =~ ^[0-9]{1,5}$ ]]; then
            is_port "$tok" || return 1
            s=$((10#$tok))
            e="$s"
        else
            return 1
        fi
        # 同一规格里不许重复或重叠
        for i in "${!starts[@]}"; do
            if [ "$s" -le "${ends[$i]}" ] && [ "${starts[$i]}" -le "$e" ]; then
                return 1
            fi
        done
        starts+=("$s")
        ends+=("$e")
    done
    # 按起始端口排序（条目数很少，简单冒泡就够）
    local -a order=()
    local j tmp
    for i in "${!starts[@]}"; do order+=("$i"); done
    local n=${#order[@]}
    for ((i=0; i<n; i++)); do
        for ((j=i+1; j<n; j++)); do
            if [ "${starts[${order[$j]}]}" -lt "${starts[${order[$i]}]}" ]; then
                tmp="${order[$i]}"; order[$i]="${order[$j]}"; order[$j]="$tmp"
            fi
        done
    done
    local _hop_canon="" idx
    for idx in "${order[@]}"; do
        s="${starts[$idx]}"; e="${ends[$idx]}"
        if [ "$s" = "$e" ]; then
            _hop_canon="${_hop_canon:+$_hop_canon,}$s"
        else
            _hop_canon="${_hop_canon:+$_hop_canon,}$s-$e"
        fi
    done
    printf -v "$_hop_out_var" '%s' "$_hop_canon"
}

# 把规范形式的跳跃规格展开成 "起始 结束" 列表，一行一项，供其他函数循环用。
# 只认 "-" 连接的范围（parse_hop_spec 已把 ":" 归一化成 "-"）。
# 用法：hop_spec_items "规范规格"
hop_spec_items() {
    local spec="${1:-}"
    [ -n "$spec" ] || return 1
    local IFS=','
    local -a toks
    read -ra toks <<< "$spec"
    [ "${#toks[@]}" -gt 0 ] || return 1
    local tok s e _rs _re
    for tok in "${toks[@]}"; do
        if [[ "$tok" =~ ^([0-9]{1,5})-([0-9]{1,5})$ ]]; then
            # 立刻存下来：后面调 is_port 会覆盖 BASH_REMATCH
            _rs="${BASH_REMATCH[1]}"; _re="${BASH_REMATCH[2]}"
            is_port "$_rs" && is_port "$_re" || return 1
            s=$((10#$_rs)); e=$((10#$_re))
            [ "$s" -le "$e" ] || return 1
        elif [[ "$tok" =~ ^[0-9]{1,5}$ ]]; then
            is_port "$tok" || return 1
            s=$((10#$tok)); e="$s"
        else
            return 1
        fi
        printf '%s %s\n' "$s" "$e"
    done
}

# 规格里有没有别的程序在用 UDP？有就逐行打出来（realm 自己的不算）
hop_spec_udp_busy() {
    local spec="${1:-}" s e _items
    # 解析失败要报错返回 1，不能把“解析失败”当成“无占用”
    _items="$(hop_spec_items "$spec")" || { say_err "跳跃端口不合法：$spec"; return 1; }
    while read -r s e; do
        hop_udp_busy "$s" "$e"
    done <<< "$_items"
}

# 查某个监听端口开了哪些跳跃端口，输出规范形式（如 21933,47893,32718,38244 或 20000-50000），没开就什么都不输出
get_hop() {
    [ -f "$HOP_FILE" ] || return 0
    local p="$1" _p s e out=""
    local -a starts=() ends=()
    while IFS='|' read -r _p s e || [ -n "${_p:-}" ]; do
        [ "$_p" = "$p" ] || continue
        is_port "$s" && is_port "$e" || continue
        # 损坏的行（s>e）直接跳过，不输出
        [ "$((10#$s))" -le "$((10#$e))" ] || continue
        starts+=("$((10#$s))")
        ends+=("$((10#$e))")
    done < "$HOP_FILE"
    # 按起始端口排序输出，与 parse_hop_spec 的规范形式一致
    local -a order=()
    local i j tmp n=${#starts[@]}
    for i in "${!starts[@]}"; do order+=("$i"); done
    for ((i=0; i<n; i++)); do
        for ((j=i+1; j<n; j++)); do
            if [ "${starts[${order[$j]}]}" -lt "${starts[${order[$i]}]}" ]; then
                tmp="${order[$i]}"; order[$i]="${order[$j]}"; order[$j]="$tmp"
            fi
        done
    done
    local idx
    for idx in "${order[@]}"; do
        s="${starts[$idx]}"; e="${ends[$idx]}"
        if [ "$s" = "$e" ]; then
            out="${out:+$out,}$s"
        else
            out="${out:+$out,}$s-$e"
        fi
    done
    [ -n "$out" ] && printf '%s\n' "$out"
}

# 跳跃规格会不会跟别的规则打架？会就报错说明原因并返回 0
# $1=这条规则自己的监听端口（自己不算冲突），$2=跳跃规格（规范形式）
hop_conflict() {
    local own="$1" spec="$2" s e _items
    # 解析失败要报错返回 1，不能把“解析失败”当成“无冲突”
    _items="$(hop_spec_items "$spec")" || { say_err "跳跃端口不合法：$spec"; return 1; }
    while read -r s e; do
        hop_item_conflict "$own" "$s" "$e" && return 0
    done <<< "$_items"
    return 1
}

# 单个端口/端口段会不会跟别的规则打架（hop_conflict 的内部实现）
# $1=这条规则自己的监听端口，$2/$3=起止端口；冲突返回 0
hop_item_conflict() {
    local own="$1" s="$2" e="$3" p a b disp adisp
    # 跳跃端口里不能包含本规则自己的中转端口，否则 UDP 会被导回自己
    if is_port "$own" && is_port "$s" && is_port "$e" && [ "$s" -le "$own" ] && [ "$own" -le "$e" ]; then
        if [ "$s" = "$e" ]; then disp="$s"; else disp="$s-$e"; fi
        say_err "跳跃端口 $disp 里包含本规则自己的中转端口 ${own}，换个端口吧"
        return 0
    fi
    if [ "$s" = "$e" ]; then disp="$s"; else disp="$s-$e"; fi
    if [ -f "$RULES_FILE" ]; then
        while IFS='|' read -r p _ || [ -n "${p:-}" ]; do
            case "$p" in ''|\#*) continue ;; esac
            is_port "$p" || continue
            [ "$p" = "$own" ] && continue
            if [ "$p" -ge "$s" ] && [ "$p" -le "$e" ]; then
                say_err "端口 $disp 里包含另一条规则的端口 ${p}，会抢走它的 UDP 流量，换个端口吧"
                return 0
            fi
        done < "$RULES_FILE"
    fi
    if [ -f "$HOP_FILE" ]; then
        while IFS='|' read -r p a b || [ -n "${p:-}" ]; do
            is_port "$p" && is_port "$a" && is_port "$b" || continue
            [ "$p" = "$own" ] && continue
            if [ "$s" -le "$b" ] && [ "$a" -le "$e" ]; then
                if [ "$a" = "$b" ]; then adisp="$a"; else adisp="$a-$b"; fi
                say_err "端口 $disp 跟端口 $p 的跳跃端口 $adisp 重叠了，换个端口吧"
                return 0
            fi
        done < "$HOP_FILE"
    fi
    return 1
}

# 某个监听端口是不是落在了别的规则的跳跃端口段里？是就报错并返回 0
port_in_other_hop() {
    local port="$1" p a b
    [ -f "$HOP_FILE" ] || return 1
    while IFS='|' read -r p a b || [ -n "${p:-}" ]; do
        is_port "$p" && is_port "$a" && is_port "$b" || continue
        [ "$p" = "$port" ] && continue
        if [ "$port" -ge "$a" ] && [ "$port" -le "$b" ]; then
            local adisp
            if [ "$a" = "$b" ]; then adisp="$a"; else adisp="$a-$b"; fi
            say_err "端口 $port 在端口 $p 的跳跃端口 $adisp 里面，UDP 会被导走，换个端口吧"
            return 0
        fi
    done < "$HOP_FILE"
    return 1
}

# 端口段里有没有别的程序在用 UDP？有就逐行打出来（realm 自己的不算）
hop_udp_busy() {
    ss -ulnpH 2>/dev/null | awk -v s="$1" -v e="$2" '
        NR == 1 && $1 == "State" { next }
        /"realm"/ { next }
        {
            col = ($1 ~ /^(tcp|udp)$/) ? $5 : $4
            n = split(col, a, ":")
            p = a[n] + 0
            if (p >= s && p <= e) print "  " col "  " $NF
        }'
}

# 检查本机某个端口是否已被其他程序占用（TCP + UDP）
port_holder() {
    local port="$1"
    { ss -tlnpH 2>/dev/null; ss -ulnpH 2>/dev/null; } | awk -v port="$port" '
        $1 == "State" || $1 == "Netid" { next }
        {
            col = ($1 ~ /^(tcp|udp)$/) ? $5 : $4
            n = split(col, a, ":")
            if (a[n] == port) { print; exit }
        }'
}

ensure_iptables() {
    # 端口跳跃要靠 iptables；精简版 Debian 12/13、Alpine 可能没装，没有就装上
    command -v iptables >/dev/null 2>&1 && return 0
    say_info "端口跳跃需要 iptables，正在安装…"
    if [ "$PKG_MGR" = "apt-get" ]; then
        apt_install_retry iptables || return 1
    elif [ "$PKG_MGR" = "apk" ]; then
        apk_install_retry iptables || return 1
    fi
    command -v iptables >/dev/null 2>&1 && return 0
    say_err "iptables 安装失败，请手动安装后重试"
    return 1
}

write_hop_script() {
    # 根据 hop.list 生成 hop.sh（原子写入）。规则全放在自己的 ZHUANFA_HOP 链里：
    # 每次先整条链删干净再重建，跑多少遍都不会重复，也不碰别人的 iptables 规则。
    mkdir -p "$CONF_DIR" || return 1
    local tmp p s e
    local -a lines=()
    if [ -f "$HOP_FILE" ]; then
        while IFS='|' read -r p s e || [ -n "${p:-}" ]; do
            is_port "$p" && is_port "$s" && is_port "$e" && [ "$s" -le "$e" ] || continue
            if [ "$s" = "$e" ]; then
                lines+=("iptables -w 5 -t nat -A ZHUANFA_HOP -p udp --dport $s -j REDIRECT --to-ports $p || ok=1")
            else
                lines+=("iptables -w 5 -t nat -A ZHUANFA_HOP -p udp --dport $s:$e -j REDIRECT --to-ports $p || ok=1")
            fi
        done < "$HOP_FILE"
    fi
    tmp="$(mktemp "$CONF_DIR/.hop.sh.XXXXXX")" || return 1
    {
        echo '#!/bin/sh'
        echo '# 由 zhuanfa 脚本根据 hop.list 自动生成，不用手改'
        echo 'command -v iptables >/dev/null 2>&1 || { echo "zhuanfa: 未找到 iptables，端口跳跃未生效" >&2; exit 0; }'
        echo 'while iptables -w 5 -t nat -D PREROUTING -p udp -m addrtype --dst-type LOCAL -j ZHUANFA_HOP 2>/dev/null; do :; done'
        echo 'iptables -w 5 -t nat -F ZHUANFA_HOP 2>/dev/null || true'
        echo 'iptables -w 5 -t nat -X ZHUANFA_HOP 2>/dev/null || true'
        if [ "${#lines[@]}" -gt 0 ]; then
            echo 'ok=0'
            echo 'iptables -w 5 -t nat -N ZHUANFA_HOP || ok=1'
            local line
            for line in "${lines[@]}"; do
                echo "$line"
            done
            # 只接管发给本机的包，免得误伤本机上 Docker 之类转出去的流量
            echo 'iptables -w 5 -t nat -I PREROUTING 1 -p udp -m addrtype --dst-type LOCAL -j ZHUANFA_HOP || ok=1'
            echo 'exit $ok'
        else
            echo 'exit 0'
        fi
    } > "$tmp" && chmod +x "$tmp" && mv -f "$tmp" "$HOP_SCRIPT" || { rm -f "$tmp"; return 1; }
}

run_hop_script() {
    sh "$HOP_SCRIPT" >"$CURL_LOG" 2>&1
}

ensure_hop_hook() {
    # 老版本脚本装的服务文件里没有"启动前先跑 hop.sh"这一步，
    # 不补上的话重启机器后端口跳跃就没了。这里检测一下，缺了就重写服务文件。
    local f="$SYSTEMD_UNIT"
    [ "$INIT_SYSTEM" = "openrc" ] && f="$OPENRC_INIT"
    [ -n "$INIT_SYSTEM" ] || return 0
    grep -q 'hop.sh' "$f" 2>/dev/null && return 0
    write_service >/dev/null || say_warn "未能更新服务文件以自动恢复端口跳跃，请手动检查"
}

# 设置 / 关闭某个监听端口的端口跳跃：set_hop 端口 "规格"（第二个参数留空 = 关闭）
# 规格是规范形式：单个端口、端口段、或逗号分隔的混写，如 21933,47893,20000-20010
set_hop() {
    # 坑：parse_hop_spec 内部用 local 变量接收入参与输出变量名；若调用方变量与
    # 其内部 local 同名（如都叫 spec），bash 动态作用域下 printf -v 会写到函数
    # 自己的局部变量，调用方拿不到规范值。所以这里用 _hop_spec，不与之重名。
    local port="$1" _hop_spec="${2:-}" tmp backup="" had_hop_file=0
    if [ -n "$_hop_spec" ]; then
        parse_hop_spec "$_hop_spec" _hop_spec || { say_err "跳跃端口不合法：$_hop_spec"; return 1; }
        ensure_iptables || return 1
    elif [ -z "$(get_hop "$port")" ]; then
        # 这条本来就没开跳跃。但前面 firewall-cmd --reload 之类的操作可能把
        # nat 表冲掉了，别的规则的跳跃也跟着没了，所以顺手重铺一遍
        # F28：hop.sh 缺失但 hop.list 非空时，先生成 hop.sh 再跑
        if [ ! -f "$HOP_SCRIPT" ] && [ -s "$HOP_FILE" ]; then
            if ! write_hop_script; then
                say_err "端口跳跃脚本生成失败"
                ensure_hop_hook
                return 1
            fi
        fi
        if [ -f "$HOP_SCRIPT" ]; then
            if ! run_hop_script; then
                say_warn "端口跳跃规则重铺失败，可以手动跑：sh $HOP_SCRIPT"
                [ -s "$CURL_LOG" ] && tail -n 3 "$CURL_LOG" | sed 's/^/  /'
            fi
        fi
        ensure_hop_hook
        return 0
    fi
    mkdir -p "$CONF_DIR" || return 1
    if [ -f "$HOP_FILE" ]; then
        had_hop_file=1
        backup="$(mktemp "$CONF_DIR/.hop.bak.XXXXXX")" || return 1
        cp -p "$HOP_FILE" "$backup" || { rm -f "$backup"; return 1; }
    fi
    tmp="$(mktemp "$CONF_DIR/.hop.XXXXXX")" || { rm -f "$backup"; return 1; }
    if [ "$had_hop_file" -eq 1 ]; then
        if ! awk -F'|' -v p="$port" '$1 != p' "$HOP_FILE" > "$tmp"; then
            rm -f "$tmp" "$backup"
            say_err "写入跳跃配置失败"
            return 1
        fi
    fi
    if [ -n "$_hop_spec" ]; then
        local s e
        while read -r s e; do
            printf '%s|%s|%s\n' "$port" "$s" "$e" >> "$tmp" || { rm -f "$tmp" "$backup"; say_err "写入跳跃配置失败"; return 1; }
        done < <(hop_spec_items "$_hop_spec")
        # 非空 spec 必须产出至少一行，否则不要静默生成空 hop.sh
        local _hop_lines
        _hop_lines="$(awk -F'|' -v p="$port" '$1 == p { c++ } END { print c+0 }' "$tmp")"
        if [ "$_hop_lines" -eq 0 ]; then
            rm -f "$tmp" "$backup"
            say_err "跳跃端口不合法或为空，未生成跳跃配置"
            return 1
        fi
    fi
    # 用 cp 而不用 mv：失败时 $tmp 还在，spec 为空的回滚要把它移回 hop.list
    if ! cp -f "$tmp" "$HOP_FILE"; then
        rm -f "$tmp" "$backup"
        say_err "写入跳跃配置失败"
        return 1
    fi
    if ! write_hop_script || ! run_hop_script; then
        local err_tail=""
        [ -s "$CURL_LOG" ] && err_tail="$(tail -n 3 "$CURL_LOG")"
        # 回滚目标按 spec 区分：非空恢复 ${backup}；为空则回滚到“已去掉该端口
        # 所有行”的新文件，即 ${tmp} 内容（失败时不要删 ${tmp}，把它移回）
        if [ -n "$_hop_spec" ]; then
            if [ "$had_hop_file" -eq 1 ]; then
                cp -p "$backup" "$HOP_FILE" 2>/dev/null || true
            else
                rm -f "$HOP_FILE"
            fi
            rm -f "$tmp"
        else
            mv -f "$tmp" "$HOP_FILE" 2>/dev/null || true
        fi
        rm -f "$backup"
        # 重试一次回滚后的 hop.sh，仍失败也报错返回 1（不打印成功）
        write_hop_script >/dev/null 2>&1 && run_hop_script >/dev/null 2>&1 || true
        if [ -n "$_hop_spec" ]; then
            say_err "端口跳跃的 iptables 规则未生效，已恢复原有跳跃配置"
        else
            say_err "端口跳跃的 iptables 规则未生效，删除后的跳跃配置已保留，请手动跑：sh $HOP_SCRIPT"
        fi
        if [ -n "$err_tail" ]; then
            printf '%s\n' "$err_tail" | sed 's/^/  /' >&2
        fi
        return 1
    fi
    rm -f "$tmp" "$backup"
    ensure_hop_hook
    return 0
}

# ==================== 规则管理 ====================
need_installed() {
    # 加/删规则前先确认 realm 装好了，没装就指条明路
    if [ ! -x "$BIN_PATH" ]; then
        say_err "realm 还没安装，请先选菜单 1 安装"
        return 1
    fi
}

list_rules() {
    echo ""
    say_info "========== 当前转发规则 =========="
    local i=0 valid=0 warned=0 lport raddr rport note hop
    if [ ! -f "$RULES_FILE" ]; then
        say_info "还没有任何规则，选菜单 2 添加第一条吧"
        return 1
    fi
    while IFS='|' read -r lport raddr rport note || [ -n "${lport:-}" ]; do
        if ! is_valid_rule_fields "${lport:-}" "${raddr:-}" "${rport:-}"; then
            # 空行与注释行不算；其余非法行只警告一次（不逐行刷屏）
            case "${lport:-}" in ''|\#*) continue ;; esac
            if [ "$warned" -eq 0 ]; then
                warned=1
                say_warn "规则文件里有非法行，已跳过：$RULES_FILE"
            fi
            continue
        fi
        valid=1
        i=$((i + 1))
        printf "  [%d] 中转端口 %s  →  落地机 %s" "$i" "$lport" "$(fmt_remote "$raddr" "$rport")"
        [ -n "${note:-}" ] && printf " （%s）" "$note"
        hop="$(get_hop "$lport")"
        [ -n "$hop" ] && printf "  [端口跳跃 UDP %s]" "$hop"
        echo ""
    done < "$RULES_FILE"
    if [ "$valid" -eq 0 ]; then
        say_info "还没有任何规则，选菜单 2 添加第一条吧"
        return 1
    fi
    say_info "共 $i 条规则（TCP 和 UDP 都转）"
    return 0
}

# 检查 realm 是否正在监听指定端口
port_is_listening() {
    local port="$1" out
    out="$(ss -tlnp 2>/dev/null || true)"
    if printf '%s\n' "$out" | grep -q 'users:(('; then
        printf '%s\n' "$out" | awk -v port="$port" '
            /"realm"/ {
                col = ($1 ~ /^(tcp|udp)$/) ? $5 : $4
                n = split(col, a, ":")
                if (a[n] == port) { found=1; exit }
            }
            END { exit !found }'
    else
        printf '%s\n' "$out" | awk -v port="$port" '
            $1 == "State" || $1 == "Netid" { next }
            {
                col = ($1 ~ /^(tcp|udp)$/) ? $5 : $4
                n = split(col, a, ":")
                if (a[n] == port) { found=1; exit }
            }
            END { exit !found }'
    fi
}

# 重启服务让新配置生效，并确认端口真的在监听
apply_and_verify() {
    local port="$1"
    gen_config || return 1
    say_info "正在重启 realm 服务使规则生效…"
    if ! service_restart; then
        say_err "服务重启失败！用菜单 6 看看状态，或检查配置文件：$CONF_FILE"
        return 1
    fi
    local attempt
    for attempt in 1 2 3; do
        sleep 1
        if service_is_active && port_is_listening "$port"; then
            say_ok "端口 $port 已在监听，规则生效！"
            return 0
        fi
    done
    say_err "服务未运行或端口 $port 未由 realm 监听，规则未生效"
    return 1
}

# 先保存原规则；新配置无法启动时，恢复原规则和配置。
change_rules() {
    local action="$1" port="$2" addr="${3:-}" remote_port="${4:-}" note="${5:-}"
    local backup tmp
    is_port "$port" || { say_err "监听端口不合法：$port"; return 1; }
    ensure_rules_file || return 1
    backup="$(mktemp "$CONF_DIR/.rules.bak.XXXXXX")" || return 1
    cp -p "$RULES_FILE" "$backup" || { rm -f "$backup"; return 1; }
    tmp="$(mktemp "$CONF_DIR/.rules.tmp.XXXXXX")" || { rm -f "$backup"; return 1; }
    if ! awk -F'|' -v p="$port" '$1 != p' "$RULES_FILE" > "$tmp"; then
        rm -f "$tmp" "$backup"
        say_err "写入规则文件失败（${RULES_FILE}），请检查磁盘与文件权限"
        return 1
    fi
    if [ "$action" = "add" ]; then
        if ! printf '%s|%s|%s|%s\n' "$port" "$addr" "$remote_port" "$note" >> "$tmp"; then
            rm -f "$tmp" "$backup"
            return 1
        fi
    fi
    if ! mv -f "$tmp" "$RULES_FILE"; then
        rm -f "$tmp" "$backup"
        return 1
    fi
    if [ "$action" = "add" ]; then
        if apply_and_verify "$port"; then
            rm -f "$backup"
            return 0
        fi
    else
        if gen_config; then
            if has_rules; then
                if wait_service_active; then
                    rm -f "$backup"
                    return 0
                fi
            else
                # F13：删最后一条规则时，service_stop 失败也不直接回滚，
                # 只要服务确实停了（! service_is_active）就算成功。
                service_stop >/dev/null 2>&1 || true
                if ! service_is_active; then
                    rm -f "$backup"
                    return 0
                fi
            fi
        fi
    fi
    say_warn "应用新规则失败，正在恢复原规则"
    if ! cp -p "$backup" "$RULES_FILE"; then
        say_err "恢复原规则文件失败：${RULES_FILE}（备份保存在 ${backup}）"
        return 1
    fi
    rm -f "$backup"
    gen_config || { say_err "恢复原配置文件失败：$CONF_FILE"; return 1; }
    if has_rules; then
        service_restart >/dev/null 2>&1 || say_err "原规则也未能重新启动，请检查服务状态"
    else
        service_stop >/dev/null 2>&1 || true
    fi
    return 1
}

probe_tcp_target() {
    local addr="$1" port="$2"
    if command -v timeout >/dev/null 2>&1; then
        timeout 5 bash -c ': >"/dev/tcp/$1/$2"' _ "$addr" "$port" 2>/dev/null
    else
        # F37：无 timeout 命令时不对丢包目标做无超时探测（/dev/tcp 可挂约 2 分钟），
        # 直接跳过探测并提示（装 coreutils 可恢复，见 install_deps）。
        say_warn "系统里没有 timeout 命令，跳过目标连通性探测（安装 coreutils 后恢复）"
        return 0
    fi
}

add_rule() {
    need_installed || return 1
    # 两种用法：
    # 交互：直接调 add_rule，跟着向导一步步填（菜单 2 就是这么进来的）
    # 非交互：环境变量传参，适合老手写脚本调用：
    #   LISTEN_PORT=10000 TARGET_ADDR=1.2.3.4 TARGET_PORT=443 NOTE="备注" bash install.sh add
    #   要端口跳跃再加 HOP_RANGE（一段端口如 20000-50000，单个端口如 "21933 47893"，混写如 "21933,47893,20000-20010"；不加 = 这条规则不开跳跃）
    local lport="${LISTEN_PORT:-}" raddr="${TARGET_ADDR:-}" rport="${TARGET_PORT:-}" note="${NOTE:-}"
    local hop_range="${HOP_RANGE:-}"
    if [ -z "$lport$raddr$rport" ]; then
        # ---------------- 交互式向导 ----------------
        # ZHUANFA_ASSUME_TTY=1 只给测试用：管道里也能把向导跑完。真人使用必须是终端。
        if [ ! -t 0 ] && [ "${ZHUANFA_ASSUME_TTY:-}" != "1" ]; then
            say_err "当前不是交互终端，进不了填表向导。请把三个参数一次传进来："
            say_err '  LISTEN_PORT=10000 TARGET_ADDR=1.2.3.4 TARGET_PORT=443 NOTE="备注" bash install.sh add'
            return 1
        fi
        echo ""
        say_info "========== 添加转发规则 =========="
        echo "  你的设备 → 这台中转机的「中转端口」 → 落地机的「节点端口」"
        echo "  黄色的是要你输入的那一行。填错会让你重填，不会直接把整件事取消。"
        echo "  随时输入 q 放弃添加。"
        # 第 1 步：落地机地址
        while true; do
            echo ""
            say_info "第 1 步 · 落地机地址（节点在哪台机器上）"
            say_info "  链接里 @ 和端口之间的那段。例：hy2://密码@1.2.3.4:443 就填 1.2.3.4"
            ask "落地机 IP 或域名" "" raddr || return 1
            if is_quit "$raddr"; then say_info "已取消"; return 1; fi
            raddr="${raddr//。/.}"; raddr="${raddr//．/.}"
            raddr="$(normalize_target_addr "$raddr")"
            is_target_addr "$raddr" && break
            say_err "地址格式不对（不要带端口）。例如 1.2.3.4 或 hk.example.com"
        done
        # 第 2 步：节点端口（落地机上的端口）
        while true; do
            echo ""
            say_info "第 2 步 · 节点端口（落地机上节点本来的端口）"
            say_info "  上面例子里冒号后面的数字，443 就填 443。落地机开了跳跃的，填它真正在听的端口。"
            ask "节点端口，1 到 65535" "" rport || return 1
            if is_quit "$rport"; then say_info "已取消"; return 1; fi
            rport="$(printf '%s' "$rport" | tr -d '[:space:]')"
            is_port "$rport" && break
            say_err "端口不合法，请输入 1~65535 的数字（不要带前导 0）"
        done
        # 第 3 步：中转端口（本机监听端口）
        while true; do
            echo ""
            say_info "第 3 步 · 中转端口（以后客户端连这台机器用的端口）"
            say_info "  不知道填什么就直接回车，用和节点端口一样的 ${rport}。"
            ask "中转端口，1 到 65535" "$rport" lport || return 1
            if is_quit "$lport"; then say_info "已取消"; return 1; fi
            lport="$(printf '%s' "$lport" | tr -d '[:space:]')"
            if ! is_port "$lport"; then
                say_err "端口不合法，请输入 1~65535 的数字（不要带前导 0）"
                continue
            fi
            if is_loopback_addr "$raddr" && [ "$lport" = "$rport" ]; then
                say_err "中转端口和本机目标端口相同（${raddr}:${rport}），会造成死循环，请换个端口"
                continue
            fi
            port_in_other_hop "$lport" && continue
            if rule_exists "$lport"; then
                say_warn "中转端口 $lport 已经有一条规则"
                if ask_yes "要覆盖这条旧规则吗" "n"; then
                    break
                fi
                say_info "不覆盖。换一个中转端口，或输入 q 放弃添加。"
                continue
            fi
            local holder
            holder="$(port_holder "$lport")"
            if [ -n "$holder" ]; then
                say_warn "端口 $lport 已经被其他程序占用了："
                printf '  %s\n' "$(printf '%s' "$holder" | head -c 200)"
                if ! ask_yes "端口被占着，仍要用 ${lport} 吗" "n"; then
                    say_info "那换一个中转端口，或输入 q 放弃添加。"
                    continue
                fi
            fi
            break
        done
        # 第 4 步：端口跳跃（可选）。回车代表什么必须跟默认值一致，不能写「回车跳过」却默认「是」。
        echo ""
        say_info "第 4 步 · 端口跳跃（只有 Hysteria2 需要，普通转发选否）"
        local old_hop hop_busy hop_q hop_default
        old_hop="$(get_hop "$lport")"
        if [ -n "$old_hop" ]; then
            hop_default="y"
            hop_q="这条规则已经开着端口跳跃（UDP ${old_hop}）。要继续开着吗（选「否」会关掉）"
            say_info "  选「是」可以改端口。直接回车 = 继续开着。"
        else
            hop_default="n"
            hop_q="要开启端口跳跃吗"
            say_info "  开了之后，客户端连本机一段 UDP 端口（默认 ${HOP_DEFAULT_RANGE}）都会进这条规则。"
            say_info "  普通转发直接回车就行（等于选否）。"
        fi
        if ask_yes "$hop_q" "$hop_default"; then
            while true; do
                say_info "  一段：20000-50000    几个端口：21933 47893    混写：21933,47893,20000-20010"
                ask "跳跃端口" "${old_hop:-$HOP_DEFAULT_RANGE}" hop_range || return 1
                if is_quit "$hop_range"; then say_info "已取消"; return 1; fi
                if ! parse_hop_spec "$hop_range" hop_range; then
                    say_err "格式不对。一段写成 20000-50000，单个端口写数字，多个用空格或逗号隔开。"
                    continue
                fi
                hop_conflict "$lport" "$hop_range" && continue
                hop_busy="$(hop_spec_udp_busy "$hop_range")"
                if [ -n "$hop_busy" ]; then
                    say_warn "这些端口里已经有别的程序在用 UDP，开了跳跃它们就收不到 UDP 了："
                    printf '%s\n' "$hop_busy" | head -n 5
                    if ask_yes "仍要占用这些端口吗" "n"; then
                        break
                    fi
                    say_info "那重新填一组跳跃端口。"
                    continue
                fi
                break
            done
        else
            hop_range=""
        fi
        # 第 5 步：备注（可选）
        while true; do
            echo ""
            say_info "第 5 步 · 备注（可空，只是给你自己看的名字）"
            ask "备注，例如「香港落地机」。直接回车跳过" "" note || return 1
            if [[ "$note" == *'|'* || "$note" == *$'\n'* || "$note" == *$'\r'* ]]; then
                say_err "备注不能包含竖线（|）或换行，请重新输入"
                continue
            fi
            break
        done
        # 先探测再问一次。Hysteria2 的 TCP 本来就不通，不要确认完再追加一个吓人的二次确认。
        echo ""
        say_info "---------- 请确认 ----------"
        echo "  你的设备 → 这台中转机:${lport} → $(fmt_remote "$raddr" "$rport")（TCP 和 UDP 都转）"
        echo "  中转端口（这台机器）： $lport"
        echo "  落地机地址：           $raddr"
        echo "  节点端口（落地机）：   $rport"
        if [ -n "$note" ]; then
            echo "  备注：                 $note"
        else
            echo "  备注：                 （无）"
        fi
        if [ -n "$hop_range" ]; then
            echo "  端口跳跃：             本机 UDP $hop_range → 中转端口 $lport"
        else
            echo "  端口跳跃：             不开"
        fi
        echo ""
        if ! probe_tcp_target "$raddr" "$rport"; then
            say_warn "用 TCP 连 $(fmt_remote "$raddr" "$rport") 没连上"
            say_info "  地址或端口填错会这样。Hysteria2、TUIC 只用 UDP，TCP 连不上是正常的，回车仍会添加。"
        else
            say_ok "目标 $(fmt_remote "$raddr" "$rport") 现在 TCP 能连通"
        fi
        ask_yes "确认添加这条规则吗" "y" || { say_info "已取消，什么都没改"; return 1; }
    else
        # ---------------- 非交互：参数走环境变量 ----------------
        lport="$(printf '%s' "$lport" | tr -d '[:space:]')"
        raddr="$(normalize_target_addr "$raddr")"
        rport="$(printf '%s' "$rport" | tr -d '[:space:]')"
        # hop_range 不去掉空白：单个端口用空格分隔时，空白就是分隔符，parse_hop_spec 会处理
        is_port "$lport" || { say_err "LISTEN_PORT 不合法：$lport"; return 1; }
        is_target_addr "$raddr" || { say_err "TARGET_ADDR 不合法：$raddr"; return 1; }
        is_port "$rport" || { say_err "TARGET_PORT 不合法：$rport"; return 1; }
        if is_loopback_addr "$raddr" && [ "$lport" = "$rport" ]; then
            say_err "LISTEN_PORT 与本机 TARGET_PORT 相同（${raddr}:${rport}），会造成死循环"
            return 1
        fi
        if [ -n "$hop_range" ]; then
            parse_hop_spec "$hop_range" hop_range || { say_err "HOP_RANGE 不合法：${hop_range}（一段端口写 20000-50000，单个端口写数字，多个用逗号或空格隔开，如 21933,47893,20000-20010）"; return 1; }
            hop_conflict "$lport" "$hop_range" && return 1
            [ -n "$(hop_spec_udp_busy "$hop_range")" ] && say_warn "端口 $hop_range 里已有别的程序在用 UDP，开跳跃后它们会收不到 UDP"
        fi
    fi
    if [[ "$note" == *'|'* || "$note" == *$'\n'* || "$note" == *$'\r'* ]]; then
        say_err "备注不能包含竖线或换行"
        return 1
    fi
    port_in_other_hop "$lport" && return 1
    change_rules add "$lport" "$raddr" "$rport" "$note" || return 1
    open_firewall "$lport" || say_warn "转发已配置，但防火墙未完全放行 ${lport}，请检查系统防火墙"
    local pubip hop_ok=0
    pubip="$(get_public_ip)"
    # 覆盖旧规则时 hop_range 为空，set_hop 会顺手把旧的跳跃关掉
    if ! set_hop "$lport" "$hop_range"; then
        hop_ok=1
        if [ -n "$hop_range" ]; then
            say_warn "端口跳跃没开成功，但单端口转发是好的，客户端先填单个端口 ${lport} 用着"
        else
            say_warn "旧的端口跳跃规则未能完全清理，请手动检查：sh $HOP_SCRIPT"
        fi
    fi
    echo ""
    say_ok "本机转发已启动：${pubip:-这台机器的IP}:${lport} → $(fmt_remote "$raddr" "$rport")"
    if [ -n "$hop_range" ] && [ "$hop_ok" -eq 0 ]; then
        say_ok "端口跳跃已开启：本机 UDP ${hop_range} 都会转到这条规则"
        echo ""
        say_info "---------- 客户端怎么改 ----------"
        echo " 原来节点里的服务器地址换成本机的："
        if [[ "$hop_range" =~ ^[0-9]+$ ]]; then
            # 单个端口：直接写进 hy2 链接的端口位；Clash 的 ports 是字符串，要加引号
            echo "   hy2:// 链接 / Hysteria2 官方客户端：服务器写 ${pubip:-这台机器的IP}:${hop_range}"
            echo "   Clash Meta（mihomo）：server 写 ${pubip:-这台机器的IP}，port 写 ${lport}，再加一行 ports: '${hop_range}'"
        elif [[ "$hop_range" == *","* ]]; then
            # 含逗号的混写/多离散端口：Clash 的 ports 是字符串（不是列表），要加引号
            echo "   Hysteria2 官方客户端：在端口跳跃（ports）里填 ${hop_range}，服务器写 ${pubip:-这台机器的IP}"
            echo "   Clash Meta（mihomo）：server 写 ${pubip:-这台机器的IP}，port 写 ${lport}，再加一行 ports: '${hop_range}'"
        else
            # 单一段范围：ports 填范围字符串，不写 hy2://IP:范围（非法）
            echo "   Hysteria2 官方客户端：在端口跳跃（ports）里填 ${hop_range}，服务器写 ${pubip:-这台机器的IP}"
            echo "   Clash Meta（mihomo）：server 写 ${pubip:-这台机器的IP}，port 写 ${lport}，再加一行 ports: '${hop_range}'"
        fi
        echo " 密码、SNI（域名）、证书设置这些都照旧，不要改"
        echo " 不想跳跃也行：端口直接填 ${lport}"
        echo ""
        say_warn "记得去云服务器控制台的「安全组/防火墙」里放行 UDP ${hop_range}（如需直连单端口，也放行 ${lport}），脚本改不到那里"
    else
        echo ""
        say_info "---------- 客户端怎么改 ----------"
        echo " 服务器地址：$raddr  改成  ${pubip:-这台机器的IP}"
        if [ "$rport" = "$lport" ]; then
            echo " 端口：      ${lport}（不用改）"
        else
            echo " 端口：      $rport  改成  ${lport}"
        fi
        echo " 密码、SNI（域名）、证书设置这些都照旧，不要改"
        echo ""
        say_warn "记得去云服务器控制台的「安全组/防火墙」里放行端口 ${lport}（TCP 和 UDP），脚本改不到那里"
    fi
    say_info "外部能否访问，还取决于云安全组、NAT 映射和目标服务器状态"
}

del_rule() {
    need_installed || return 1
    # 两种用法：交互（按序号删）/ 非交互（LISTEN_PORT=端口 bash install.sh del）
    local lport="${LISTEN_PORT:-}"
    if [ -z "$lport" ]; then
        if [ ! -t 0 ] && [ "${ZHUANFA_ASSUME_TTY:-}" != "1" ]; then
            say_err "当前不是交互终端，请用环境变量指定要删除的监听端口："
            say_err "  LISTEN_PORT=10000 bash install.sh del"
            return 1
        fi
        list_rules || return 1
        echo ""
        local choice="" idx _p _a _rp _n
        while true; do
            ask "要删除哪一条？填上面的 [数字]，输入 q 返回" "" choice || return 1
            choice="$(printf '%s' "$choice" | tr -d '[:space:]')"
            if is_quit "$choice"; then say_info "已取消"; return 1; fi
            # 先按文字挡掉超大数字，避免 [ "$idx" -eq "$choice" ] 打出 integer expression expected
            if ! [[ "$choice" =~ ^[1-9][0-9]{0,4}$ ]]; then
                say_err "请输入正整数序号"
                continue
            fi
            # 与 list_rules 共用同一校验逻辑，保证序号与规则严格一致
            lport=""
            idx=0
            while IFS='|' read -r _p _a _rp _n || [ -n "${_p:-}" ]; do
                is_valid_rule_fields "${_p:-}" "${_a:-}" "${_rp:-}" || continue
                idx=$((idx + 1))
                if [ "$idx" -eq "$choice" ]; then
                    lport="$_p"
                    break
                fi
            done < "$RULES_FILE"
            if [ -z "$lport" ]; then
                say_err "没有序号 ${choice}，上面最大是 ${idx}"
                continue
            fi
            if ask_yes "确认删除第 ${choice} 条（中转端口 ${lport}）吗" "n"; then
                break
            fi
            say_info "未删除。重新输入序号，或输入 q 返回菜单。"
        done
    else
        lport="$(printf '%s' "$lport" | tr -d '[:space:]')"
        is_port "$lport" || { say_err "LISTEN_PORT 不合法：$lport"; return 1; }
    fi
    rule_exists "$lport" || { say_err "端口 $lport 没有对应的规则"; return 1; }
    local had_hop="" fw_failed=0
    had_hop="$(get_hop "$lport")"
    change_rules del "$lport" || return 1
    # F14：防火墙回收失败时不打印成功语；但跳跃清理仍要继续（规则已删，
    # 跳跃还指着这个端口，不清会留一条死 redirect），最后统一返回失败。
    if ! close_firewall "$lport"; then  # 回收这条规则放行的防火墙端口（仅 iptables 改动时会存盘）
        say_warn "端口 $lport 的防火墙规则未完全回收，上面有手动清理提示；防火墙记录已保留"
        fw_failed=1
    fi
    # 放在防火墙操作之后：firewall-cmd --reload 可能冲掉 nat 表，这里删完顺便把剩下的跳跃重铺
    if ! set_hop "$lport" ""; then
        say_warn "端口 $lport 的跳跃规则没删干净，可以手动跑：sh $HOP_SCRIPT"
        return 1
    fi
    # F15：跳跃存盘失败要警告（重启后跳跃可能复活）；无持久化服务（返回 2）不算失败
    if [ -n "$had_hop" ]; then
        local _svrc=0
        save_firewall 0 || _svrc=$?
        if [ "$_svrc" -eq 1 ]; then
            say_warn "iptables 跳跃规则存盘失败，重启后 $lport 的跳跃可能复活"
            fw_failed=1
        fi
    fi
    if [ "$fw_failed" -ne 0 ]; then
        return 1
    fi
    say_ok "已删除端口 $lport 的规则"
}

do_restart() {
    need_installed || return 1
    ensure_hop_hook
    if ! has_rules; then
        say_warn "还没有转发规则，不需要启动服务；请先选菜单 2 添加规则"
        return 1
    fi
    # F18：走 change_rules 式流程——先备份 rules.list + config.json，
    # 失败恢复旧配置并重启；端口校验复用 apply_and_verify（重启 + 3 次轮询 + 端口监听）。
    local backup conf_backup="" failed=0
    backup="$(mktemp "$CONF_DIR/.rules.bak.XXXXXX")" || return 1
    cp -p "$RULES_FILE" "$backup" || { rm -f "$backup"; say_err "备份规则文件失败"; return 1; }
    if [ -f "$CONF_FILE" ]; then
        conf_backup="$(mktemp "$CONF_DIR/.config.bak.XXXXXX")" || { rm -f "$backup"; return 1; }
        cp -p "$CONF_FILE" "$conf_backup" || { rm -f "$backup" "$conf_backup"; say_err "备份配置文件失败"; return 1; }
    fi
    local lport raddr rport note
    while IFS='|' read -r lport raddr rport note || [ -n "${lport:-}" ]; do
        is_valid_rule_fields "${lport:-}" "${raddr:-}" "${rport:-}" || continue
        apply_and_verify "$lport" || { failed=1; break; }
    done < "$RULES_FILE"
    if [ "$failed" -eq 0 ]; then
        rm -f "$backup" "$conf_backup"
        say_ok "服务已重启并正常运行"
        return 0
    fi
    say_warn "重启失败，正在恢复原配置"
    cp -p "$backup" "$RULES_FILE" || { say_err "恢复原规则文件失败：$RULES_FILE"; rm -f "$backup" "$conf_backup"; return 1; }
    if [ -n "$conf_backup" ]; then
        cp -p "$conf_backup" "$CONF_FILE" || { say_err "恢复原配置文件失败：$CONF_FILE"; rm -f "$backup" "$conf_backup"; return 1; }
    fi
    rm -f "$backup" "$conf_backup"
    if has_rules; then
        service_restart >/dev/null 2>&1 || say_err "原配置也未能重新启动，请检查服务状态"
    else
        service_stop >/dev/null 2>&1 || true
    fi
    say_err "重启失败，用菜单 6 看看状态"
    return 1
}

# ==================== 安装 / 卸载 ====================
restore_old_bin() {
    local old_bin="$1" staged=""
    [ -n "$old_bin" ] && [ -f "$old_bin" ] || return 0
    staged="$(mktemp "${BIN_PATH}.XXXXXX")" || true
    if [ -n "$staged" ] && cp -p "$old_bin" "$staged" && mv -f "$staged" "$BIN_PATH"; then
        if has_rules; then
            service_restart >/dev/null 2>&1 || say_err "旧版本也未能重新启动，请检查服务状态"
        fi
        say_warn "已恢复原来的 realm 程序"
        return 0
    fi
    rm -f "$staged"
    say_err "无法恢复原来的 realm 程序；备份保存在 $old_bin"
    return 1
}

# 恢复升级前的全部备份（$1=old_bin $2=old_conf $3=old_svc $4=old_rules）。
# 每项恢复成功就删掉自己的备份；恢复失败的备份保留在原地（报错里已写明路径），
# 并从清理登记表里注销，免得 EXIT 时把它清掉。恢复后重启服务并校验 service_is_active。
restore_install_state() {
    local _rb_bin="${1:-}" _rb_conf="${2:-}" _rb_svc="${3:-}" _rb_rules="${4:-}" _rc=0 _svc_file="$SYSTEMD_UNIT"
    [ "$INIT_SYSTEM" = "openrc" ] && _svc_file="$OPENRC_INIT"
    if [ -n "$_rb_bin" ] && [ -f "$_rb_bin" ]; then
        if restore_old_bin "$_rb_bin"; then
            rm -f "$_rb_bin"
        else
            _rc=1
        fi
        unregister_cleanup "$_rb_bin"
    fi
    if [ -n "$_rb_conf" ] && [ -f "$_rb_conf" ]; then
        if cp -p "$_rb_conf" "$CONF_FILE" 2>/dev/null; then
            rm -f "$_rb_conf"
        else
            say_err "恢复配置文件失败：${CONF_FILE}（备份保存在 ${_rb_conf}）"
            _rc=1
        fi
        unregister_cleanup "$_rb_conf"
    fi
    if [ -n "$_rb_svc" ] && [ -f "$_rb_svc" ]; then
        if cp -p "$_rb_svc" "$_svc_file" 2>/dev/null; then
            rm -f "$_rb_svc"
            [ "$INIT_SYSTEM" = "systemd" ] && systemctl daemon-reload >/dev/null 2>&1 || true
        else
            say_err "恢复服务文件失败：${_svc_file}（备份保存在 ${_rb_svc}）"
            _rc=1
        fi
        unregister_cleanup "$_rb_svc"
    fi
    if [ -n "$_rb_rules" ] && [ -f "$_rb_rules" ]; then
        if cp -p "$_rb_rules" "$RULES_FILE" 2>/dev/null; then
            rm -f "$_rb_rules"
        else
            say_err "恢复规则文件失败：${RULES_FILE}（备份保存在 ${_rb_rules}）"
            _rc=1
        fi
        unregister_cleanup "$_rb_rules"
    fi
    if has_rules; then
        service_is_active || service_restart >/dev/null 2>&1 || true
        service_is_active || { say_err "恢复后服务仍未运行，请检查服务状态"; _rc=1; }
    else
        service_stop >/dev/null 2>&1 || true
    fi
    return "$_rc"
}

do_install() {
    say_step "开始安装 realm"
    need_root
    detect_os
    install_deps || return 1
    # F5：升级回滚要恢复的不只是二进制，配置文件、服务文件、规则清单一起备份，
    # 任一步失败全部恢复后再重启校验。
    local old_bin="" old_conf="" old_svc="" old_rules="" svc_file="$SYSTEMD_UNIT"
    [ "$INIT_SYSTEM" = "openrc" ] && svc_file="$OPENRC_INIT"
    if [ -x "$BIN_PATH" ]; then
        old_bin="$(mktemp)" || return 1
        cp -p "$BIN_PATH" "$old_bin" || { rm -f "$old_bin"; return 1; }
        register_cleanup "$old_bin"
    fi
    if [ -f "$CONF_FILE" ]; then
        old_conf="$(mktemp)" || return 1
        cp -p "$CONF_FILE" "$old_conf" || { rm -f "$old_conf"; return 1; }
        register_cleanup "$old_conf"
    fi
    if [ -f "$svc_file" ]; then
        old_svc="$(mktemp)" || return 1
        cp -p "$svc_file" "$old_svc" || { rm -f "$old_svc"; return 1; }
        register_cleanup "$old_svc"
    fi
    if [ -f "$RULES_FILE" ]; then
        old_rules="$(mktemp)" || return 1
        cp -p "$RULES_FILE" "$old_rules" || { rm -f "$old_rules"; return 1; }
        register_cleanup "$old_rules"
    fi
    if ! install_realm_bin; then
        # F8：先恢复旧二进制（install_realm_bin 可能已把坏的新版写进去了），再删备份
        restore_install_state "$old_bin" "$old_conf" "$old_svc" "$old_rules"
        return 1
    fi
    if ! write_service || ! ensure_rules_file || ! gen_config; then
        restore_install_state "$old_bin" "$old_conf" "$old_svc" "$old_rules"
        return 1
    fi
    # 有 hop.list 即按它生成 hop.sh，无则生成空脚本（开机不阻塞）
    write_hop_script || say_warn "端口跳跃脚本生成失败，请手动检查"
    if has_rules; then
        say_info "正在启动服务…"
        if wait_service_active; then
            say_ok "realm 服务运行中，开机自启已设置"
        else
            restore_install_state "$old_bin" "$old_conf" "$old_svc" "$old_rules"
            say_err "服务未能启动，安装未完成；请用菜单 6 检查状态"
            return 1
        fi
    else
        service_stop >/dev/null 2>&1 || true
        say_info "还没有转发规则；添加第一条规则后会启动服务"
    fi
    rm -f "$old_bin" "$old_conf" "$old_svc" "$old_rules"
    install_shortcut
    echo ""
    say_ok "安装完成！以后在终端输入 zhuanfa 就能打开管理菜单"
}

install_shortcut() {
    # 把脚本自身复制一份到 /usr/local/bin/zhuanfa，做成快捷命令。
    # 如果是管道/进程替换方式运行的（$0 不是普通文件），就没东西可复制，跳过。
    case "$0" in
        /dev/fd/*|/proc/self/fd/*) return 0 ;;
    esac
    [ -f "$0" ] || return 0
    [ "$0" -ef "$SHORTCUT" ] && return 0
    local sc_dir tmp
    sc_dir="$(dirname "$SHORTCUT")"
    mkdir -p "$sc_dir" || return 1
    tmp="$(mktemp "${SHORTCUT}.XXXXXX")" || return 1
    if cp "$0" "$tmp" && chmod +x "$tmp" && mv -f "$tmp" "$SHORTCUT"; then
        say_ok "快捷命令已创建：以后直接输入 zhuanfa 打开菜单"
    else
        rm -f "$tmp"
        return 1
    fi
}

# 收集规则清单和防火墙登记表里的全部端口（去重前），写入 $1。
# F33：先写临时文件再检查——收集失败必须返回 1，调用方不得继续删，
# 否则 ports 为空/不全，防火墙规则漏关、随后 rm -rf 删登记变孤儿规则。
collect_uninstall_ports() {
    local out="$1" _p _a _rp _n
    : > "$out" || return 1
    if [ -f "$RULES_FILE" ]; then
        while IFS='|' read -r _p _a _rp _n || [ -n "${_p:-}" ]; do
            is_port "${_p:-}" && printf '%s\n' "$_p" >> "$out"
        done < "$RULES_FILE" || return 1
    fi
    if [ -f "$FIREWALL_FILE" ]; then
        awk -F'|' '$1 ~ /^[1-9][0-9]*$/ { print $1 }' "$FIREWALL_FILE" >> "$out" || return 1
    fi
    return 0
}

do_uninstall() {
    say_warn "即将删除：realm 程序、系统服务、全部转发规则和配置"
    # F29：INIT_SYSTEM 为空时先检测，仍未知就报错退出，不继续删
    # （默认走 systemd 分支会在 OpenRC 机器上删错地方）。
    [ -n "$INIT_SYSTEM" ] || detect_os
    if [ -z "$INIT_SYSTEM" ]; then
        say_err "无法检测服务管理系统（systemd/OpenRC），已停止卸载，未删除任何内容"
        return 1
    fi
    # 非交互卸载时传 UNINSTALL_CONFIRM=yes 跳过确认；默认必须手动确认，防手滑
    if [ "${UNINSTALL_CONFIRM:-}" != "yes" ]; then
        ask_yes "确认卸载吗（realm、服务和全部规则都会删掉）" "n" || { say_info "已取消"; return 1; }
    fi
    # 收集规则清单和防火墙登记表里的全部端口（去重），避免遗漏孤儿规则
    local ports="" p had_hop=0 ports_file=""
    ports_file="$(mktemp "${TMPDIR:-/tmp}/zhuanfa-ports.XXXXXX")" || { say_err "创建临时文件失败"; return 1; }
    if ! collect_uninstall_ports "$ports_file"; then
        say_err "收集待清理端口失败，已停止卸载，未删除任何内容"
        rm -f "$ports_file"
        return 1
    fi
    ports="$(sort -u "$ports_file" | tr '\n' ' ')"
    rm -f "$ports_file"
    service_stop >/dev/null 2>&1 || true
    if [ "$INIT_SYSTEM" = "openrc" ]; then
        rc-update del realm default >/dev/null 2>&1 || true
        rm -f "$OPENRC_INIT"
    else
        systemctl disable realm >/dev/null 2>&1 || true
        rm -f "$SYSTEMD_UNIT"
        systemctl daemon-reload >/dev/null 2>&1 || true
    fi
    # F6：汇总每条端口的回收结果；失败的端口记下来，最后统一报错，
    # 只有全部回收成功才删配置目录。
    local fw_failed="" hop_failed=0
    for p in $ports; do
        if ! close_firewall "$p"; then
            fw_failed="$fw_failed $p"
        fi
    done
    # 端口跳跃：清空清单再生成一遍 hop.sh，跑一下就把 ZHUANFA_HOP 链整条删掉了
    if [ -f "$HOP_SCRIPT" ] || [ -f "$HOP_FILE" ]; then
        had_hop=1
        # 先备份清单：清理失败时能恢复清单再试，不丢清理依据
        local hop_backup=""
        if [ -f "$HOP_FILE" ]; then
            hop_backup="$(mktemp "$CONF_DIR/.hop.bak.XXXXXX")" && cp -p "$HOP_FILE" "$hop_backup" || hop_backup=""
        fi
        rm -f "$HOP_FILE"
        if ! write_hop_script || ! run_hop_script; then
            say_warn "端口跳跃清理失败（hop.sh 未能重铺），请手动跑：sh $HOP_SCRIPT"
            [ -n "$hop_backup" ] && cp -p "$hop_backup" "$HOP_FILE" 2>/dev/null
            hop_failed=1
        fi
        [ -n "$hop_backup" ] && rm -f "$hop_backup"
    fi
    # 只有清过跳跃规则时才顺手存盘（且不安装任何新包）
    # F15：存盘失败要警告；无持久化服务（返回 2）不算失败
    if [ "$had_hop" -eq 1 ]; then
        local _svrc=0
        save_firewall 0 || _svrc=$?
        [ "$_svrc" -eq 1 ] && say_warn "iptables 跳跃规则存盘失败，重启后跳跃可能复活"
    fi
    # F6：有规则没回收干净时，不删 firewall.list——把整个配置目录改名保留，
    # 明确报错列出未回收的端口和手动清理命令；只有全部回收成功才 rm -rf。
    if [ -n "$fw_failed" ] || [ "$hop_failed" -ne 0 ]; then
        local kept_dir
        kept_dir="$(dirname "$CONF_DIR")/realm.uninstalled-$(date +%Y%m%d-%H%M%S)-$$"
        say_err "卸载未完成：防火墙/跳跃规则没有回收干净，配置目录没有删除"
        [ -n "$fw_failed" ] && say_err "未回收的端口：${fw_failed}（登记见 firewall.list）"
        [ "$hop_failed" -ne 0 ] && say_err "端口跳跃未清理干净，请手动跑：sh $HOP_SCRIPT"
        say_err "手动清理防火墙示例：ufw delete allow 端口/tcp；firewall-cmd --permanent --remove-port=端口/tcp 后 firewall-cmd --reload；iptables -D INPUT -p tcp --dport 端口 -m comment --comment \"zhuanfa-端口\" -j ACCEPT（无备注的旧规则去掉 -m comment 一段）"
        if mv -f "$CONF_DIR" "$kept_dir"; then
            say_err "配置目录已保留在 ${kept_dir}，手动清理完再删除该目录"
        else
            say_err "保留配置目录失败，仍在 ${CONF_DIR}，请手动处理"
        fi
        return 1
    fi
    rm -f "$BIN_PATH" "$SHORTCUT"
    rm -rf "$CONF_DIR"
    say_ok "卸载完成，干干净净"
}

show_status() {
    echo ""
    say_info "========== 运行状态 =========="
    if [ -x "$BIN_PATH" ]; then
        echo " realm 程序：已安装（${BIN_PATH}）"
    else
        echo " realm 程序：未安装（先选菜单 1 安装）"
    fi
    if service_is_active; then
        echo " 服务状态：运行中"
    else
        echo " 服务状态：未运行"
    fi
    if service_is_enabled; then
        echo " 开机自启：已开启"
    else
        echo " 开机自启：未开启"
    fi
    echo ""
    say_info "正在监听的端口（realm，TCP/UDP）："
    local listening
    listening="$({ ss -tlnp 2>/dev/null; ss -ulnp 2>/dev/null; } | grep -F '"realm"' || true)"
    if [ -n "$listening" ]; then
        printf '%s\n' "$listening" | sed 's/^/  /'
    elif [ "$(id -u)" -ne 0 ]; then
        say_info " （当前不是 root，无法查看具体进程名；请用 sudo zhuanfa 或 root 运行）"
    else
        say_info " （没有）"
    fi
    if [ -f "$HOP_FILE" ] && grep -q '^[1-9]' "$HOP_FILE"; then
        echo ""
        say_info "端口跳跃规则（UDP）："
        local p hop
        for p in $(awk -F'|' '$1 ~ /^[1-9][0-9]*$/ { print $1 }' "$HOP_FILE" | sort -un); do
            hop="$(get_hop "$p")"
            [ -n "$hop" ] && echo "  本机 UDP ${hop}  →  中转端口 ${p}"
        done
        if [ "$(id -u)" -eq 0 ] && command -v iptables >/dev/null 2>&1; then
            if iptables -w 5 -t nat -S ZHUANFA_HOP >/dev/null 2>&1; then
                say_ok "iptables 跳跃链（ZHUANFA_HOP）已加载"
            else
                say_warn "iptables 跳跃链（ZHUANFA_HOP）未加载，可运行：sh $HOP_SCRIPT"
            fi
        fi
    fi
}

# ==================== 主菜单 ====================
show_menu() {
    while true; do
        echo ""
        echo "========== 端口转发管理菜单 =========="
        if service_is_active; then
            echo " realm 状态：运行中"
        else
            echo " realm 状态：未运行"
        fi
        echo ""
        echo " 1. 安装 / 更新 realm（第一次用先选这个）"
        echo " 2. 添加转发规则（支持 Hysteria2 端口跳跃）"
        echo " 3. 查看转发规则"
        echo " 4. 删除转发规则"
        echo " 5. 重启 realm 服务"
        echo " 6. 查看运行状态"
        echo " 7. 卸载（删除 realm 和所有规则）"
        echo " 0. 退出"
        echo "======================================"
        local c=""
        printf '%b%s%b' "$C_YELLOW" "请选择 [0-7]（输入数字后回车）: " "$C_NC" >&2
        IFS= read -r c || { say_info "输入已结束，退出菜单"; return 0; }
        c="$(normalize_typed "$c")"
        c="$(printf '%s' "$c" | tr -d '[:space:]')"
        case "$c" in
            1) do_install; pause_return || return 0 ;;
            2) add_rule; pause_return || return 0 ;;
            3) list_rules || true; pause_return || return 0 ;;
            4) del_rule; pause_return || return 0 ;;
            5) do_restart; pause_return || return 0 ;;
            6) show_status; pause_return || return 0 ;;
            7) if do_uninstall; then return 0; fi; pause_return || return 0 ;;
            0) say_info "再见"; exit 0 ;;
            *) say_err "请输入 0 到 7 的数字。例如添加规则输入 2。" ;;
        esac
    done
}

# ==================== 入口 ====================
main() {
    # 参数优先，其次环境变量 ACTION，都没有就进交互菜单。
    # 比如：bash install.sh install / ACTION=add LISTEN_PORT=... bash install.sh
    local action="${1:-${ACTION:-}}"
    # F21：分发前拿并发锁（非阻塞，持有整个进程）。拿不到说明另一个会话在跑，
    # 直接退出；锁文件建不出来时，只读的 list/status 不加锁继续，其他动作退出。
    acquire_lock
    local _lock_rc=$?
    if [ "$_lock_rc" -eq 2 ]; then
        exit 1
    elif [ "$_lock_rc" -ne 0 ]; then
        case "$action" in
            list|status) say_warn "无法创建并发锁文件，本次不加锁继续（只读操作）" ;;
            *) exit 1 ;;
        esac
    fi
    case "$action" in
        install)
            do_install
            ;;
        uninstall)
            need_root; detect_os; do_uninstall
            ;;
        add)
            need_root; detect_os; install_deps || exit 1; add_rule
            ;;
        del)
            need_root; detect_os; del_rule
            ;;
        list)
            list_rules || true
            ;;
        restart)
            need_root; detect_os; do_restart
            ;;
        status)
            detect_os; show_status
            ;;
        ""|menu)
            # 没给参数 → 进交互菜单。但如果是管道方式运行（stdin 不是终端），
            # read 会直接读到 EOF，菜单会瞎转。与其这样，不如直接告诉正确的打开方式。
            if [ ! -t 0 ]; then
                say_err "检测到不是交互终端，菜单需要键盘输入，进不去。"
                say_info '不要用 管道 | bash 的方式运行，请复制 README 里的"一键运行"命令。'
                exit 1
            fi
            need_root; detect_os; install_deps || exit 1
            # 用一键命令跑了新版脚本，但 zhuanfa 还是老版本？顺手更新，免得下次用 zhuanfa 又回到老功能
            if [ -f "$SHORTCUT" ] && [ -f "$0" ] && ! [ "$0" -ef "$SHORTCUT" ] && ! cmp -s "$0" "$SHORTCUT"; then
                install_shortcut || true
            fi
            show_menu
            ;;
        *)
            say_err "未知参数：${action}（可用：install / add / del / list / restart / status / uninstall）"
            exit 1
            ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
