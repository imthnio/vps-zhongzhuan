# 端口转发一键脚本

## 一键运行

```bash
sh -c 'set -e; if [ "$(id -u)" -eq 0 ]; then run=""; elif command -v sudo >/dev/null 2>&1; then run="sudo"; else echo "请用 root 运行，或先安装 sudo" >&2; exit 1; fi; if ! command -v bash >/dev/null 2>&1 || ! command -v curl >/dev/null 2>&1 || [ ! -e /etc/ssl/certs/ca-certificates.crt ]; then if command -v apk >/dev/null 2>&1; then $run apk add --no-cache bash curl ca-certificates; elif command -v apt-get >/dev/null 2>&1; then $run env DEBIAN_FRONTEND=noninteractive apt-get update -qq -o DPkg::Lock::Timeout=120; $run env DEBIAN_FRONTEND=noninteractive apt-get install -y -o DPkg::Lock::Timeout=120 bash curl ca-certificates; else echo "只支持 Debian、Ubuntu、Alpine" >&2; exit 1; fi; fi; f=$(mktemp); trap '\''rm -f "$f"'\'' EXIT; curl -fsSL --connect-timeout 10 --max-time 60 https://raw.githubusercontent.com/imthnio/vps-zhongzhuan/main/install.sh -o "$f" || curl -fsSL --connect-timeout 10 --max-time 60 https://cdn.jsdelivr.net/gh/imthnio/vps-zhongzhuan@main/install.sh -o "$f"; [ -s "$f" ] && head -n 1 "$f" | grep -q "^#!/bin/bash" || { echo "下载的脚本不正确" >&2; exit 1; }; if [ -n "$run" ]; then sudo bash "$f"; else bash "$f"; fi'
```

## 中转 Hysteria2 端口跳跃节点

落地机 A 上的 Hysteria2 开了端口跳跃，想用这台机器 B 中转：

1. 先在 A 上查 hy 的**真实端口**（不是跳跃那一段）：`ss -ulnp | grep -i hy`，比如是 `443`
2. 在 B 上运行脚本 → 菜单 `2` 添加规则：落地机地址填 `A的IP`，节点端口填 `443`，中转端口直接回车（和节点端口一样）
3. 问「要开启端口跳跃吗」时选 `y`，端口段直接回车用默认的 `20000-50000`；也可以填几个单个端口，用空格或逗号隔开，比如 `21933 47893 32718 38244`，或混着写如 `21933,47893,20000-20010`
4. 去 B 的云服务器控制台「安全组」放行对应的 **UDP 端口**（一段就放行 `20000-50000`，单个端口就放行那几个端口；如需直连单端口，也放行 **443**）
5. 客户端里服务器地址改成 `B的IP`，端口跳跃（ports）里填你开的那串端口：一段就填 `20000-50000`，单个端口就填 `21933,47893,32718,38244`（Clash Meta 写 `port: 443` 再加 `ports: [21933,47893,32718,38244]`），密码、SNI 等其他参数照旧

不想用跳跃也可以：第 3 步选 `n`，客户端填 `B的IP:443` 就行。
