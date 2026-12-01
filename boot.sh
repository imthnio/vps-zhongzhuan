#!/bin/sh
# 端口转发一键脚本引导程序（纯 POSIX sh，用于补齐基础依赖并安全拉取 install.sh）

if [ "$(id -u)" -eq 0 ]; then
    run=""
elif command -v sudo >/dev/null 2>&1; then
    run="sudo"
elif command -v doas >/dev/null 2>&1; then
    run="doas"
else
    echo "请用 root 运行，或先安装 sudo/doas" >&2
    exit 1
fi

has_ca() {
    [ -s /etc/ssl/certs/ca-certificates.crt ] ||
    [ -s /etc/pki/tls/certs/ca-bundle.crt ] ||
    [ -s /etc/ssl/ca-bundle.pem ] ||
    [ -s /etc/ssl/cert.pem ]
}

has_dl() {
    command -v curl >/dev/null 2>&1 || command -v wget >/dev/null 2>&1
}

if ! command -v bash >/dev/null 2>&1 || ! has_dl || ! has_ca; then
    if command -v apk >/dev/null 2>&1; then
        $run apk add --no-cache bash curl ca-certificates
    elif command -v apt-get >/dev/null 2>&1; then
        $run env DEBIAN_FRONTEND=noninteractive apt-get update -qq -o Acquire::Languages=none || true
        $run env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends bash curl ca-certificates
    elif command -v dnf >/dev/null 2>&1; then
        $run dnf install -y --setopt=install_weak_deps=False bash ca-certificates
        has_dl || $run dnf install -y --setopt=install_weak_deps=False curl
    elif command -v yum >/dev/null 2>&1; then
        $run yum install -y bash ca-certificates
        has_dl || $run yum install -y curl
    elif command -v pacman >/dev/null 2>&1; then
        $run pacman -Sy --noconfirm --needed bash curl ca-certificates
    elif command -v zypper >/dev/null 2>&1; then
        $run zypper --non-interactive install --no-recommends bash curl ca-certificates
    elif command -v opkg >/dev/null 2>&1; then
        $run opkg update || true
        $run opkg install bash curl ca-bundle
    elif command -v xbps-install >/dev/null 2>&1; then
        $run xbps-install -Sy bash curl ca-certificates
    fi
fi

command -v bash >/dev/null 2>&1 || { echo "缺少 bash，请先手动安装 bash" >&2; exit 1; }
has_dl || { echo "缺少 curl 或 wget，请先手动安装" >&2; exit 1; }

f=""
for d in "${TMPDIR:-/tmp}" /var/tmp; do
    if [ -d "$d" ] && [ -w "$d" ]; then
        f="$(mktemp "${d%/}/zhuanfa.XXXXXX" 2>/dev/null)" && break
    fi
done
[ -n "$f" ] || f="$(mktemp 2>/dev/null)" || { echo "无法创建临时文件" >&2; exit 1; }
trap 'rm -f "$f"' EXIT

ok=0
for u in \
    https://raw.githubusercontent.com/imthnio/vps-zhongzhuan/main/install.sh \
    https://gh-proxy.com/https://raw.githubusercontent.com/imthnio/vps-zhongzhuan/main/install.sh \
    https://v6.gh-proxy.com/https://raw.githubusercontent.com/imthnio/vps-zhongzhuan/main/install.sh \
    https://fastly.jsdelivr.net/gh/imthnio/vps-zhongzhuan@main/install.sh
do
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL --connect-timeout 10 --max-time 60 "$u" -o "$f" 2>/dev/null || continue
    else
        wget -qO "$f" -T 20 "$u" 2>/dev/null || continue
    fi
    if [ -s "$f" ] && head -n 1 "$f" | grep -q "^#!/bin/bash" && bash -n "$f" 2>/dev/null; then
        ok=1
        break
    fi
done

if [ "$ok" -ne 1 ]; then
    echo "下载失败或内容不正确，请检查网络后重试" >&2
    exit 1
fi

if [ -n "$run" ]; then
    $run bash "$f" "$@"
else
    bash "$f" "$@"
fi
