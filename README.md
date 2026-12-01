# 端口转发一键脚本

## 一键运行

```bash
sh -c 'h(){ command -v "$1">/dev/null;};f=$(mktemp /tmp/zf.XXXXXX)||exit 1;trap '\''rm -f "$f"'\'' EXIT;g=imthnio/vps-zhongzhuan;p=https://raw.githubusercontent.com/$g/main/boot.sh;d(){ for u in $p https://gh-proxy.com/$p https://v6.gh-proxy.com/$p https://fastly.jsdelivr.net/gh/$g@main/boot.sh;do if h curl;then curl -fsSL -m 20 "$u" -o "$f";else wget -qO "$f" -T 15 "$u";fi 2>/dev/null&&head -n1 "$f"|grep -q "^#!/bin/sh"&&sh -n "$f"&&return 0;done;return 1;};d||{ s=;[ $(id -u) = 0 ]||s=$(command -v sudo||command -v doas);k="curl ca-certificates";for m in apk apt-get dnf yum pacman zypper opkg xbps-install;do h $m&&break;m=;done;case $m in apk)$s $m add --no-cache $k;;apt*)$s $m update -qq;$s $m install -y $k;;dnf|yum)$s $m install -y ca-certificates;h curl||$s $m install -y curl;;pac*)$s $m -Sy --noconfirm $k;;zyp*)$s $m -n in $k;;opkg)$s $m update;$s $m install curl ca-bundle;;xbps*)$s $m -Sy $k;;esac;d;}||{ echo "下载失败，请检查网络">&2;exit 1;};sh "$f"'
```
