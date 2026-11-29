# 端口转发一键脚本

## 一键运行

```bash
sh -c 'set -e; if [ "$(id -u)" -eq 0 ]; then run=""; elif command -v sudo >/dev/null 2>&1; then run="sudo"; else echo "请用 root 运行，或先安装 sudo" >&2; exit 1; fi; if ! command -v bash >/dev/null 2>&1 || ! command -v curl >/dev/null 2>&1 || [ ! -e /etc/ssl/certs/ca-certificates.crt ]; then if command -v apk >/dev/null 2>&1; then $run apk add --no-cache bash curl ca-certificates; elif command -v apt-get >/dev/null 2>&1; then $run env DEBIAN_FRONTEND=noninteractive apt-get update -qq -o DPkg::Lock::Timeout=120; $run env DEBIAN_FRONTEND=noninteractive apt-get install -y -o DPkg::Lock::Timeout=120 bash curl ca-certificates; else echo "只支持 Debian、Ubuntu、Alpine" >&2; exit 1; fi; fi; f=$(mktemp); trap '\''rm -f "$f"'\'' EXIT; if ! curl -fsSL --connect-timeout 10 --max-time 60 https://raw.githubusercontent.com/imthnio/vps-zhongzhuan/main/install.sh -o "$f" && ! curl -fsSL --connect-timeout 10 --max-time 60 https://cdn.jsdelivr.net/gh/imthnio/vps-zhongzhuan@main/install.sh -o "$f"; then echo "下载失败：两个源都连不上，请检查网络后重试" >&2; exit 1; fi; [ -s "$f" ] && head -n 1 "$f" | grep -q "^#!/bin/bash" || { echo "下载内容不正确：文件为空或不是 install.sh，请重试" >&2; exit 1; }; if [ -n "$run" ]; then sudo bash "$f"; else bash "$f"; fi'
```

## 非交互用法（环境变量，不进菜单）

```bash
LISTEN_PORT=10000 TARGET_ADDR=A的IP TARGET_PORT=443 HOP_RANGE=20000-50000 bash install.sh add   # 添加规则（HOP_RANGE 留空=不开跳跃）
UNINSTALL_CONFIRM=yes bash install.sh uninstall   # 卸载（跳过确认）
bash install.sh install   # 安装/更新 realm（或再跑一遍一键命令，进菜单选 1）
```

## 中转 Hysteria2 端口跳跃节点

落地机 A 上的 Hysteria2 开了端口跳跃，想用这台机器 B 中转：

1. 先在 A 上查 hy 的**真实端口**（不是跳跃那一段，需 root 或 sudo，非 root 时 `ss -p` 看不到进程名）：`ss -ulnp | grep -i hy`，比如是 `443`
2. 在 B 上运行脚本 → 菜单 `2` 添加规则：落地机地址填 `A的IP`，节点端口填 `443`，中转端口直接回车（和节点端口一样）
3. 问「要开启端口跳跃吗」时选 `y`，端口段直接回车用默认的 `20000-50000`；也可以填几个单个端口，用空格或逗号隔开，比如 `21933 47893 32718 38244`，或混着写如 `21933,47893,20000-20010`
4. 去 B 的云服务器控制台「安全组」放行对应的 **UDP 端口**：一段就放行 `20000-50000`，单个端口就放行那几个端口，混写就按列表放行（如 `21933,47893,20000-20010`）；不跳跃（第 3 步选 `n`）也要放行 **443/UDP**
5. 客户端里服务器地址改成 `B的IP`：只开一个端口就直接写 `B的IP:21933`（hy2 链接的端口位）；开一段就把 `20000-50000` 填进端口跳跃（ports），Clash Meta 写 `port: 443` 再加 `ports: '20000-50000'`；开多个离散端口/混写就把 `21933,47893,32718,38244` 填进 ports，Clash Meta 写 `port: 443` 再加 `ports: '21933,47893,32718,38244'`。注意：Clash 的 `port` 填的是**中转端口**（这里写 `443` 是因为第 2 步中转端口直接回车、与节点端口相同，若当时填了别的中转端口就填那个）；`ports` 是**字符串**、要加引号，不能写成 `[21933,47893,32718,38244]` 这种列表。密码、SNI 等其他参数照旧

不想用跳跃也可以：第 3 步选 `n`，客户端填 `B的IP:443` 就行，安全组也要放行 **443/UDP**。
