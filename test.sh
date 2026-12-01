#!/bin/bash
set -u

cd "$(dirname "$0")" || exit 1
tmp="$(mktemp -d)" || exit 1
source ./install.sh
trap 'rm -rf "$tmp"; rm -f "$CURL_LOG"' EXIT

CONF_DIR="$tmp/realm"
CONF_FILE="$CONF_DIR/config.json"
RULES_FILE="$CONF_DIR/rules.list"
FIREWALL_FILE="$CONF_DIR/firewall.list"
HOP_FILE="$CONF_DIR/hop.list"
HOP_SCRIPT="$CONF_DIR/hop.sh"
BIN_PATH="$tmp/realm-bin"
SHORTCUT="$tmp/zhuanfa"
SYSTEMD_UNIT="$tmp/realm.service"
OPENRC_INIT="$tmp/realm.init"
printf '#!/bin/sh\nexit 0\n' > "$BIN_PATH"
chmod +x "$BIN_PATH"

restart_ok=1
service_running=0
stop_calls=0
restart_calls=0
original_open_firewall="$(declare -f open_firewall)"
original_close_firewall="$(declare -f close_firewall)"
original_save_firewall="$(declare -f save_firewall)"
original_run_hop_script="$(declare -f run_hop_script)"
original_write_service="$(declare -f write_service)"
original_install_realm_bin="$(declare -f install_realm_bin)"
original_install_deps="$(declare -f install_deps)"
original_ask_yes="$(declare -f ask_yes)"
original_get_realm_version="$(declare -f get_realm_version)"
original_download_realm="$(declare -f download_realm)"
original_service_restart="$(declare -f service_restart)"
original_service_stop="$(declare -f service_stop)"
original_service_is_active="$(declare -f service_is_active)"
original_detect_os="$(declare -f detect_os)"

# 服务 mock 改成有状态：restart_ok=1 时 restart 置 running=1、stop 置 running=0；
# restart_ok=0 时两者都失败，running 不变。F13 的“stop 失败但服务已停即成功”
# 只有在这种 mock 下才能与旧测试（stop 失败则删规则失败）同时成立。
service_restart() { restart_calls=$((restart_calls + 1)); if [ "$restart_ok" -eq 1 ]; then service_running=1; return 0; fi; return 1; }
service_stop() { stop_calls=$((stop_calls + 1)); if [ "$restart_ok" -eq 1 ]; then service_running=0; return 0; fi; return 1; }
service_is_active() { [ "$service_running" -eq 1 ]; }
ss() { printf 'LISTEN 0 128 0.0.0.0:10000 0.0.0.0:*\nLISTEN 0 128 0.0.0.0:10001 0.0.0.0:*\n'; }
sleep() { :; }
get_public_ip() { :; }
open_firewall() { :; }
close_firewall() { :; }
save_firewall() { :; }
ensure_iptables() { :; }
ip6tables() { return 1; }
hop_runs=0
hop_fail=0
run_hop_script() {
    hop_runs=$((hop_runs + 1))
    [ "$hop_fail" -eq 0 ]
}

fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }
expect_rule() { grep -qxF "$1" "$RULES_FILE" || fail "expected rule: $1"; }

# ---------- 1. 输入校验 ----------
is_port 1 || fail 'is_port 1'
is_port 443 || fail 'is_port 443'
is_port 65535 || fail 'is_port 65535'
is_port 0 && fail 'is_port 0 accepted'
is_port 0443 && fail 'is_port leading zero accepted'
is_port 65536 && fail 'is_port 65536 accepted'
is_port 99999999999999999999 && fail 'is_port huge number accepted'
is_port abc && fail 'is_port alpha accepted'

is_target_addr 1.2.3.4 || fail 'valid ipv4 rejected'
is_target_addr 163.com || fail 'numeric-label domain 163.com rejected'
is_target_addr 1.hk.example.com || fail 'numeric-label subdomain rejected'
is_target_addr xn--fiqs8s.cn || fail 'punycode domain rejected'
is_target_addr localhost || fail 'localhost rejected'
is_target_addr ::1 || fail '::1 rejected'
is_target_addr 2001:db8::1 || fail '2001:db8::1 rejected'
is_target_addr fe80:: || fail 'fe80:: rejected'
is_target_addr ::ffff:192.0.2.128 || fail 'ipv4-mapped ipv6 rejected'
is_target_addr 2001:0db8:85a3:0000:0000:8a2e:0370:7334 || fail 'full ipv6 rejected'
[ "$(normalize_target_addr ' [2001:db8::1] ')" = '2001:db8::1' ] || fail 'bracketed ipv6 not normalized'

for bad_addr in '' '0.0.0.0' '01.2.3.4' '999.1.1.1' '1.2.3.g' 'a..b.com' '-bad.com' 'bad-.com' 'foo.123' \
    ':' '::' '::0' ':::' 'cafe:443' '1::2::3' '2001:db8::12345' ':2001:db8::1' '2001:db8::1:' '1.2.3.4:443'; do
    is_target_addr "$bad_addr" && fail "bad target addr accepted: $bad_addr"
done

if ask_yes 'confirm' y </dev/null; then fail 'EOF was treated as yes'; fi
printf 'yes\n' | ask_yes 'confirm' n || fail '"yes" was not accepted by ask_yes'
printf 'NO\n' | ask_yes 'confirm' y && fail '"NO" was accepted by ask_yes'
# 交互回答：中文是/否、空格、全角数字、空行默认、乱输入不能当成同意
printf '是\n' | ask_yes 'confirm' n || fail 'Chinese 是 was not accepted by ask_yes'
printf '否\n' | ask_yes 'confirm' y && fail 'Chinese 否 was accepted by ask_yes'
printf '是。\n' | ask_yes 'confirm' n || fail '是。 was not accepted by ask_yes'
printf '  y  \n' | ask_yes 'confirm' n || fail 'padded y was not accepted by ask_yes'
printf '\n' | ask_yes 'confirm' y || fail 'empty line did not use default yes'
printf '\n' | ask_yes 'confirm' n && fail 'empty line with default n was treated as yes'
printf 'maybe\n' | ask_yes 'confirm' y && fail 'garbage was treated as yes'
# 用重定向而不是管道：管道会把 ask 放进子 shell，写回去的变量会丢。
f40_check_ask() {
    local f40_got=""
    ask '端口' '443' f40_got <<'EOF' || fail 'ask rejected empty line'

EOF
    [ "$f40_got" = "443" ] || fail "ask did not apply default: [$f40_got]"
    ask '端口' '' f40_got <<'EOF' || fail 'ask rejected fullwidth digits'
  ４４３  
EOF
    [ "$f40_got" = "443" ] || fail "ask did not normalize fullwidth digits: [$f40_got]"
}
f40_check_ask || fail 'f40_check_ask returned non-zero'
realm_version_ge "Realm 2.9.10 (test)" "2.9.1" || fail '2.9.10 should be >= 2.9.1'
if realm_version_ge "Realm 2.9.1" "2.9.10"; then fail '2.9.1 should not be >= 2.9.10'; fi
realm_version_ge "Realm 2.9.6 (test)" "v2.9.6" || fail 'equal versions should pass realm_version_ge'
if realm_version_ge "not-a-version" "2.9.6"; then fail 'unparsable version treated as newer'; fi
# 向导：TCP 连不上只警告一次，用「是」确认就会添加；不再追加「仍要添加吗」
_f40_probe="$(declare -f probe_tcp_target)"
probe_tcp_target() { return 1; }
f40_out="$(ZHUANFA_ASSUME_TTY=1 add_rule 2>&1 <<'EOF'
1.2.3.4
443
10001
是
否

是
EOF
)" || fail 'F40 add wizard failed'
case "$f40_out" in *"确认添加这条规则吗"*) ;; *) fail "F40 missing confirm prompt: $f40_out" ;; esac
case "$f40_out" in *"仍要添加"*) fail 'F40 still asks a second confirm after TCP probe' ;; esac
case "$f40_out" in *"Hysteria2"*) ;; *) fail "F40 TCP failure warning missing: $f40_out" ;; esac
expect_rule '10001|1.2.3.4|443|'
LISTEN_PORT=10001 del_rule >/dev/null || fail 'F40 cleanup del failed'
unset LISTEN_PORT
# 覆盖旧规则选「否」只是换端口，不能把前面填的地址全部丢掉
printf '# 格式：监听端口|目标地址|目标端口|备注\n10001|1.2.3.4|443|old\n' > "$RULES_FILE"
f40_out="$(ZHUANFA_ASSUME_TTY=1 add_rule 2>&1 <<'EOF'
8.8.8.8
8443
10001
否
20002
否

是
EOF
)" || true
case "$f40_out" in *"不覆盖"*) ;; *) fail "F40 overwrite no did not offer another port: $f40_out" ;; esac
case "$f40_out" in *"第 4 步"*) ;; *) fail "F40 overwrite no aborted the wizard: $f40_out" ;; esac
case "$f40_out" in *"已取消，什么都没改"*) fail 'F40 overwrite no cancelled the whole add' ;; esac
expect_rule '10001|1.2.3.4|443|old'
rm -f "$RULES_FILE" "$CONF_FILE" "$HOP_FILE" "$HOP_SCRIPT"
eval "$_f40_probe"
unset _f40_probe f40_out f40_got

# ---------- 2. 首次添加失败回滚到空规则（应调用 service_stop 而非 service_restart） ----------
restart_ok=0
stop_calls=0
restart_calls=0
LISTEN_PORT=10000 TARGET_ADDR=1.2.3.4 TARGET_PORT=443 NOTE=first
if add_rule >/dev/null 2>&1; then fail 'first add succeeded with broken service'; fi
[ "$stop_calls" -eq 1 ] || fail "rollback to empty rules did not call service_stop (got $stop_calls)"
[ "$restart_calls" -eq 1 ] || fail "rollback to empty rules unexpectedly retried service_restart (got $restart_calls)"
has_rules && fail 'rules not empty after failed first add'

# ---------- 3. 规则增删、回滚、自环防护、正则注入防护、无末尾换行 ----------
restart_ok=1
add_rule >/dev/null || fail 'initial add'
expect_rule '10000|1.2.3.4|443|first'

# 自环拒绝
LISTEN_PORT=10000 TARGET_ADDR=127.0.0.1 TARGET_PORT=10000 NOTE=loop
if add_rule >/dev/null 2>&1; then fail 'loopback self-forward accepted'; fi
expect_rule '10000|1.2.3.4|443|first'

# 进程名归属检查：若 ss -tlnp 显示端口被 nginx 而非 realm 占用，应判为未生效并回滚
ss() { printf 'LISTEN 0 128 0.0.0.0:10000 0.0.0.0:* users:(("realm",pid=1,fd=3))\nLISTEN 0 128 0.0.0.0:10001 0.0.0.0:* users:(("nginx",pid=2,fd=4))\n'; }
LISTEN_PORT=10001 TARGET_ADDR=1.2.3.4 TARGET_PORT=443 NOTE=nginxport
if add_rule >/dev/null 2>&1; then fail 'port owned by nginx falsely verified as realm'; fi
rule_exists 10001 && fail 'failed nginx-owned port rule not rolled back'
ss() { printf 'LISTEN 0 128 0.0.0.0:10000 0.0.0.0:*\nLISTEN 0 128 0.0.0.0:10001 0.0.0.0:*\n'; }

LISTEN_PORT=10000 TARGET_ADDR=5.6.7.8 TARGET_PORT=443 NOTE=first
restart_ok=0
if add_rule >/dev/null 2>&1; then fail 'failed restart accepted replacement'; fi
expect_rule '10000|1.2.3.4|443|first'
grep -q '1.2.3.4:443' "$CONF_FILE" || fail 'config not rolled back after add'

if del_rule >/dev/null 2>&1; then fail 'failed restart accepted deletion'; fi
expect_rule '10000|1.2.3.4|443|first'
grep -q '1.2.3.4:443' "$CONF_FILE" || fail 'config not rolled back after delete'

restart_ok=1
NOTE='bad|entry'
if add_rule >/dev/null 2>&1; then fail 'pipe in note accepted'; fi
expect_rule '10000|1.2.3.4|443|first'

# del_rule 非法/正则注入端口必须拒绝
for bad_del in '.*' '10000/d' '010000' '0'; do
    LISTEN_PORT="$bad_del"
    if del_rule >/dev/null 2>&1; then fail "del_rule accepted bad LISTEN_PORT: $bad_del"; fi
done
expect_rule '10000|1.2.3.4|443|first'

# rules.list 缺少末尾换行时，gen_config 与 list_rules 仍能读到最后一行
printf '10000|1.2.3.4|443|no_newline' > "$RULES_FILE"
gen_config || fail 'gen_config without trailing newline'
grep -q '1.2.3.4:443' "$CONF_FILE" || fail 'gen_config dropped line without trailing newline'
list_rules | grep -F 'no_newline' >/dev/null || fail 'list_rules dropped line without trailing newline'
printf '# 格式：监听端口|目标地址|目标端口|备注\n10000|1.2.3.4|443|first\n' > "$RULES_FILE"

# ---------- 4. 端口跳跃（含失败回滚与空 hop.sh 退出码） ----------
LISTEN_PORT=10000 TARGET_ADDR=5.6.7.8 TARGET_PORT=443 NOTE=hy HOP_RANGE=20000-50000
add_rule >/dev/null || fail 'add with port hopping'
grep -qxF '10000|20000|50000' "$HOP_FILE" || fail 'hop range not recorded'
grep -qF -- '--dport 20000:50000 -j REDIRECT --to-ports 10000' "$HOP_SCRIPT" || fail 'hop script missing redirect'
[ "$hop_runs" -gt 0 ] || fail 'hop script not run'
list_rules | grep -F '20000-50000' >/dev/null || fail 'hop range not listed'

# set_hop 失败时回滚 hop.list，保留原有 10000 的跳跃，不记录失败的 10001
hop_fail=1
if set_hop 10001 60000-61000 >/dev/null 2>&1; then fail 'set_hop succeeded when run_hop_script failed'; fi
if grep -q '^10001|' "$HOP_FILE"; then fail 'failed hop range was not rolled back'; fi
grep -qxF '10000|20000|50000' "$HOP_FILE" || fail 'existing hop range lost after rollback'
hop_fail=0

LISTEN_PORT=30000 HOP_RANGE=
if add_rule >/dev/null 2>&1; then fail 'port inside another hop range accepted'; fi
LISTEN_PORT=10001 HOP_RANGE=40000-60000
if add_rule >/dev/null 2>&1; then fail 'overlapping hop range accepted'; fi
HOP_RANGE=500-100
if add_rule >/dev/null 2>&1; then fail 'reversed hop range accepted'; fi
HOP_RANGE=60000:61000
add_rule >/dev/null || fail 'second hop rule'
grep -qxF '10001|60000|61000' "$HOP_FILE" || fail 'colon range not normalised'
LISTEN_PORT=10001
del_rule >/dev/null || fail 'delete hop rule'
if grep -q '^10001|' "$HOP_FILE"; then fail 'hop range left after delete'; fi
HOP_RANGE=
runs_before="$hop_runs"
add_rule >/dev/null || fail 'plain add next to hop rule'
[ "$hop_runs" -gt "$runs_before" ] || fail 'other hop rules not reapplied after plain add'
grep -qxF '10000|20000|50000' "$HOP_FILE" || fail 'plain add touched other hop range'
del_rule >/dev/null || fail 'delete plain rule'

LISTEN_PORT=10000 HOP_RANGE=
add_rule >/dev/null || fail 'overwrite without hopping'
if grep -q '^10000|' "$HOP_FILE"; then fail 'old hop range kept after overwrite'; fi
if grep -q REDIRECT "$HOP_SCRIPT"; then fail 'hop script still redirects'; fi

# 真实运行空的 hop.sh：即使 iptables -X 返回非 0（链不存在），hop.sh 也必须退出 0
eval "$original_run_hop_script"
fake_bin="$tmp/fakebin"
mkdir -p "$fake_bin"
cat > "$fake_bin/iptables" <<'EOF'
#!/bin/sh
exit 1
EOF
chmod +x "$fake_bin/iptables"
PATH="$fake_bin:$PATH" run_hop_script || fail 'empty hop.sh exited non-zero when ZHUANFA_HOP chain was absent'
run_hop_script() { hop_runs=$((hop_runs + 1)); [ "$hop_fail" -eq 0 ]; }

NOTE=second
add_rule >/dev/null || fail 'replacement add'
expect_rule '10000|5.6.7.8|443|second'
if grep -qF '1.2.3.4' "$RULES_FILE"; then fail 'old rule still present'; fi

del_rule >/dev/null || fail 'delete'
if grep -q '^10000|' "$RULES_FILE"; then fail 'deleted rule still present'; fi

# 无规则时 do_restart 应拒绝启动，防止空配置崩溃循环
if do_restart >/dev/null 2>&1; then fail 'do_restart succeeded with no rules'; fi

# ---------- 4b. 离散端口跳跃（单个端口与混写） ----------
# parse_hop_spec 直接测试：规范化与非法输入
out=""
parse_hop_spec "47893 21933" out || fail 'parse_hop_spec space-separated failed'
[ "$out" = '21933,47893' ] || fail "parse_hop_spec not sorted: $out"
parse_hop_spec "21933,47893,20000-20010" out || fail 'parse_hop_spec mixed failed'
[ "$out" = '20000-20010,21933,47893' ] || fail "parse_hop_spec mixed not normalised: $out"
parse_hop_spec "20000:20010" out || fail 'parse_hop_spec colon range failed'
[ "$out" = '20000-20010' ] || fail "parse_hop_spec colon not normalised: $out"
parse_hop_spec "21933-21933" out || fail 'parse_hop_spec N-N failed'
[ "$out" = '21933' ] || fail "parse_hop_spec N-N not normalised to single: $out"
for bad_spec in "" "21933,21933" "21933,20000-50000" "0" "65536" "50000-20000" "abc" "21933-" "21933,abc" "0443" "21933,0443" "21933 21933"; do
    if parse_hop_spec "$bad_spec" out >/dev/null 2>&1; then fail "parse_hop_spec accepted bad spec: $bad_spec"; fi
done
hop_spec_items '21933,20000-20010' | grep -qx '21933 21933' || fail 'hop_spec_items missing single port'
hop_spec_items '21933,20000-20010' | grep -qx '20000 20010' || fail 'hop_spec_items missing range'

# 离散端口：空格分隔的单个端口
LISTEN_PORT=10000 TARGET_ADDR=5.6.7.8 TARGET_PORT=443 NOTE=discrete HOP_RANGE="21933 47893 32718 38244"
add_rule >/dev/null || fail 'add with discrete hop ports'
grep -qxF '10000|21933|21933' "$HOP_FILE" || fail 'discrete hop port 21933 not recorded'
grep -qxF '10000|47893|47893' "$HOP_FILE" || fail 'discrete hop port 47893 not recorded'
grep -qxF '10000|32718|32718' "$HOP_FILE" || fail 'discrete hop port 32718 not recorded'
grep -qxF '10000|38244|38244' "$HOP_FILE" || fail 'discrete hop port 38244 not recorded'
grep -qF -- '--dport 21933 -j REDIRECT --to-ports 10000' "$HOP_SCRIPT" || fail 'hop script missing single-port redirect'
grep -qF -- '--dport 47893 -j REDIRECT --to-ports 10000' "$HOP_SCRIPT" || fail 'hop script missing single-port redirect 47893'
if grep -qF -- '--dport 21933:21933' "$HOP_SCRIPT"; then fail 'single port used colon range in hop script'; fi
[ "$(get_hop 10000)" = '21933,32718,38244,47893' ] || fail "get_hop discrete ports not normalised: $(get_hop 10000)"
list_rules | grep -F '21933,32718,38244,47893' >/dev/null || fail 'discrete hop ports not listed'

# 逗号分隔与混合写法（另一条规则，不冲突）
LISTEN_PORT=10001 TARGET_ADDR=5.6.7.8 TARGET_PORT=443 NOTE=mixed HOP_RANGE="30001,30002,31000-31010"
add_rule >/dev/null || fail 'add with mixed hop spec'
grep -qxF '10001|30001|30001' "$HOP_FILE" || fail 'mixed hop port 30001 not recorded'
grep -qxF '10001|30002|30002' "$HOP_FILE" || fail 'mixed hop port 30002 not recorded'
grep -qxF '10001|31000|31010' "$HOP_FILE" || fail 'mixed hop range 31000-31010 not recorded'
[ "$(get_hop 10001)" = '30001,30002,31000-31010' ] || fail "get_hop mixed spec not normalised: $(get_hop 10001)"
grep -qF -- '--dport 31000:31010 -j REDIRECT --to-ports 10001' "$HOP_SCRIPT" || fail 'hop script missing mixed range redirect'

# 非法输入必须拒绝，且不写 hop.list
for bad_hop in "21933,21933" "21933,20000-50000" "0" "65536" "50000-20000" "abc" "21933-" "21933,abc" "21933,21933-21933" "0443" "21933,0443"; do
    LISTEN_PORT=10002 TARGET_ADDR=5.6.7.8 TARGET_PORT=443 NOTE=bad HOP_RANGE="$bad_hop"
    if add_rule >/dev/null 2>&1; then fail "bad HOP_RANGE accepted: $bad_hop"; fi
    if grep -q '^10002|' "$HOP_FILE"; then fail "bad HOP_RANGE wrote hop.list: $bad_hop"; fi
done

# 冲突：已有跳跃 10000 的离散端口 21933
LISTEN_PORT=10002 TARGET_ADDR=5.6.7.8 TARGET_PORT=443 NOTE=conflict HOP_RANGE=21933
if add_rule >/dev/null 2>&1; then fail 'discrete hop port conflicting with existing hop accepted'; fi
HOP_RANGE=21900-22000
if add_rule >/dev/null 2>&1; then fail 'hop range containing existing discrete port accepted'; fi
if grep -q '^10002|' "$HOP_FILE"; then fail 'conflicting hop wrote hop.list'; fi
# 监听端口落在已有离散跳跃里
LISTEN_PORT=21933 HOP_RANGE=
if add_rule >/dev/null 2>&1; then fail 'listen port inside existing discrete hop accepted'; fi

# 删除规则后该端口的跳跃行全部清除
LISTEN_PORT=10000
del_rule >/dev/null || fail 'delete discrete hop rule'
if grep -q '^10000|' "$HOP_FILE"; then fail 'discrete hop lines left after delete'; fi
if grep -q -- '--dport 21933' "$HOP_SCRIPT"; then fail 'hop script still redirects discrete port after delete'; fi
LISTEN_PORT=10001
del_rule >/dev/null || fail 'delete mixed hop rule'
if grep -q '^10001|' "$HOP_FILE"; then fail 'mixed hop lines left after delete'; fi

# 覆盖旧规则（HOP_RANGE 为空）后旧跳跃清除
LISTEN_PORT=10000 TARGET_ADDR=5.6.7.8 TARGET_PORT=443 NOTE=again HOP_RANGE="21933 47893"
add_rule >/dev/null || fail 're-add discrete hop rule'
grep -qxF '10000|21933|21933' "$HOP_FILE" || fail 're-added discrete hop not recorded'
LISTEN_PORT=10000 HOP_RANGE=
add_rule >/dev/null || fail 'overwrite discrete hop rule without hopping'
if grep -q '^10000|' "$HOP_FILE"; then fail 'old discrete hop kept after overwrite'; fi
if grep -q REDIRECT "$HOP_SCRIPT"; then fail 'hop script still redirects after overwrite'; fi
del_rule >/dev/null || fail 'delete overwritten rule'

# ---------- 5. 防火墙归属、ufw 误判防护、firewalld 重载次数、save_firewall 不误装包 ----------
eval "$original_open_firewall"
eval "$original_close_firewall"
tcp_present=1
udp_present=0
save_calls=0
save_firewall() { save_calls=$((save_calls + 1)); }
ufw() { return 1; }
firewall-cmd() { return 1; }
iptables() {
    if [ "${1:-}" = -w ]; then shift 2; fi
    local operation="$1" proto="$4"
    case "$operation:$proto" in
        -C:tcp) [ "$tcp_present" -eq 1 ] ;;
        -C:udp) [ "$udp_present" -eq 1 ] ;;
        -I:udp) udp_present=1 ;;
        -D:udp) udp_present=0 ;;
        -D:tcp) fail 'preexisting TCP firewall rule was deleted' ;;
        *) fail "unexpected iptables command: $*" ;;
    esac
}
open_firewall 10000 >/dev/null
[ "$udp_present" -eq 1 ] || fail 'UDP firewall rule not opened'
grep -qxF '10000|iptables|udp' "$FIREWALL_FILE" || fail 'UDP firewall ownership missing'
if grep -q '|tcp$' "$FIREWALL_FILE"; then fail 'preexisting TCP rule marked as owned'; fi
close_firewall 10000 >/dev/null
[ "$udp_present" -eq 0 ] || fail 'owned UDP firewall rule not removed'
[ "$tcp_present" -eq 1 ] || fail 'preexisting TCP firewall rule changed'

# 若管理员已手动删掉 iptables 规则，close_firewall 不应报错或残留僵尸记录
printf '10000|iptables|udp\n' > "$FIREWALL_FILE"
close_firewall 10000 >/dev/null
if grep -q '^10000|' "$FIREWALL_FILE"; then fail 'stale iptables firewall record kept after manual removal'; fi

# ufw: DENY 规则和限制来源 IP 的规则不应被当成已放行；裸端口 ALLOW Anywhere 应被识别
ufw_allowed=""
ufw() {
    if [ "${1:-}" = status ]; then
        printf 'Status: active\n\nTo                         Action      From\n--                         ------      ----\n10000/tcp                  DENY        Anywhere\n10000/udp                  ALLOW       10.0.0.1\n10001                      ALLOW       Anywhere\n'
        return 0
    elif [ "${1:-}" = allow ]; then
        ufw_allowed="${ufw_allowed}${2} "
        return 0
    fi
    return 0
}
: > "$FIREWALL_FILE"
open_firewall 10000 >/dev/null
case "$ufw_allowed" in
    *"10000/tcp"*) ;;
    *) fail 'ufw DENY rule tricked open_firewall into skipping 10000/tcp' ;;
esac
case "$ufw_allowed" in
    *"10000/udp"*) ;;
    *) fail 'ufw IP-restricted rule tricked open_firewall into skipping 10000/udp' ;;
esac
ufw_allowed=""
open_firewall 10001 >/dev/null
[ -z "$ufw_allowed" ] || fail "ufw bare port rule was not recognized: $ufw_allowed"

# firewalld: 仅变更时 reload，且删双协议只 reload 一次
ufw() { return 1; }
fw_tcp=0
fw_udp=0
fw_reloads=0
firewall-cmd() {
    case "${1:-}" in
        --state) return 0 ;;
        --reload) fw_reloads=$((fw_reloads + 1)); return 0 ;;
        --permanent)
            case "${2:-}" in
                --query-port=10000/tcp) [ "$fw_tcp" -eq 1 ] ;;
                --query-port=10000/udp) [ "$fw_udp" -eq 1 ] ;;
                --add-port=10000/tcp) fw_tcp=1 ;;
                --add-port=10000/udp) fw_udp=1 ;;
                --remove-port=10000/tcp) fw_tcp=0 ;;
                --remove-port=10000/udp) fw_udp=0 ;;
                *) return 1 ;;
            esac
            ;;
        --query-port=10000/tcp) [ "$fw_tcp" -eq 1 ] ;;
        --query-port=10000/udp) [ "$fw_udp" -eq 1 ] ;;
        *) return 1 ;;
    esac
}
: > "$FIREWALL_FILE"
open_firewall 10000 >/dev/null
[ "$fw_tcp" -eq 1 ] && [ "$fw_udp" -eq 1 ] || fail 'firewalld did not open tcp+udp'
[ "$fw_reloads" -eq 1 ] || fail "firewalld expected 1 reload on open, got $fw_reloads"
# 已放行时重复调用不应再 reload
open_firewall 10000 >/dev/null
[ "$fw_reloads" -eq 1 ] || fail "firewalld reloaded unnecessarily when already open ($fw_reloads)"
close_firewall 10000 >/dev/null
[ "$fw_tcp" -eq 0 ] && [ "$fw_udp" -eq 0 ] || fail 'firewalld did not close tcp+udp'
[ "$fw_reloads" -eq 2 ] || fail "firewalld expected 1 reload on close (total 2), got $fw_reloads"
firewall-cmd() { return 1; }

# save_firewall 0 绝不应调用 apt-get install
eval "$original_save_firewall"
PKG_MGR="apt-get"
fake_sf="$tmp/fake_sf"
mkdir -p "$fake_sf"
printf '#!/bin/sh\nexit 0\n' > "$fake_sf/iptables-save"
printf '#!/bin/sh\necho APT_CALLED >&2; exit 1\n' > "$fake_sf/apt-get"
chmod +x "$fake_sf/iptables-save" "$fake_sf/apt-get"
sf_err="$(PATH="$fake_sf" save_firewall 0 2>&1)"
case "$sf_err" in
    *APT_CALLED*) fail 'save_firewall 0 unexpectedly called apt-get' ;;
esac
save_firewall() { :; }

# port_holder 同时检测 TCP 和 UDP 端口占用
ss() {
    case "${1:-}" in
        -tlnpH) printf 'LISTEN 0 128 0.0.0.0:22 0.0.0.0:* users:(("sshd",pid=1,fd=3))\n' ;;
        -ulnpH) printf 'UNCONN 0 0 0.0.0.0:51820 0.0.0.0:* users:(("wg",pid=2,fd=4))\n' ;;
    esac
}
[ -n "$(port_holder 22)" ] || fail 'port_holder missed TCP port'
[ -n "$(port_holder 51820)" ] || fail 'port_holder missed UDP port'
[ -z "$(port_holder 12345)" ] || fail 'port_holder falsely reported free port'
ss() { printf 'LISTEN 0 128 0.0.0.0:10000 0.0.0.0:*\nLISTEN 0 128 0.0.0.0:10001 0.0.0.0:*\n'; }

# ---------- 6. install_shortcut 同文件保护 ----------
printf '#!/bin/bash\n# dummy\n' > "$SHORTCUT"
chmod +x "$SHORTCUT"
(
    exec -a "$SHORTCUT" bash -c 'source ./install.sh; SHORTCUT="'"$SHORTCUT"'"; install_shortcut'
) || fail 'install_shortcut failed on same-file copy'
grep -q '# dummy' "$SHORTCUT" || fail 'install_shortcut truncated file'

# ---------- 7. do_uninstall 清理孤儿防火墙记录与全部文件 ----------
closed_ports=""
close_firewall() { closed_ports="${closed_ports}${1} "; }
systemctl() { return 0; }
INIT_SYSTEM="systemd"
mkdir -p "$CONF_DIR"
printf '10000|1.2.3.4|443|keep\n' > "$RULES_FILE"
printf '10000|iptables|tcp\n20000|iptables|udp\n' > "$FIREWALL_FILE"
UNINSTALL_CONFIRM=yes do_uninstall >/dev/null || fail 'do_uninstall failed'
case "$closed_ports" in
    *"10000"*) ;;
    *) fail 'do_uninstall missed active rule port 10000' ;;
esac
case "$closed_ports" in
    *"20000"*) ;;
    *) fail 'do_uninstall missed orphan firewall port 20000' ;;
esac
[ ! -e "$BIN_PATH" ] && [ ! -e "$SHORTCUT" ] && [ ! -e "$CONF_DIR" ] || fail 'do_uninstall left files behind'
mkdir -p "$CONF_DIR"
close_firewall() { :; }

# ---------- 8. 升级失败回滚 ----------
printf '10000|1.2.3.4|443|first\n' >> "$RULES_FILE"
printf '#!/bin/sh\necho old\n' > "$BIN_PATH"
chmod +x "$BIN_PATH"
need_root() { :; }
detect_os() { :; }
install_deps() { :; }
write_service() { :; }
install_realm_bin() { printf '#!/bin/sh\necho new\n' > "$BIN_PATH"; chmod +x "$BIN_PATH"; }
restart_count=0
service_restart() {
    restart_count=$((restart_count + 1))
    if [ "$restart_count" -gt 1 ]; then service_running=1; return 0; fi
    return 1
}
if do_install >/dev/null 2>&1; then fail 'failed upgrade reported success'; fi
grep -q 'echo old' "$BIN_PATH" || fail 'previous realm binary not restored'
[ "$restart_count" -eq 2 ] || fail 'previous realm service not restarted'

# ---------- 9. 第一批端口跳跃修复回归（F1/F2/F3/F4/F7/F10/F11/F23/F24/F25/F26/F27/F28） ----------
# 本节用新端口 10003-10006 做 add_rule，ss mock 要先扩到这些端口（否则 port_is_listening 验不过）
ss() { printf 'LISTEN 0 128 0.0.0.0:10000 0.0.0.0:*\nLISTEN 0 128 0.0.0.0:10001 0.0.0.0:*\nLISTEN 0 128 0.0.0.0:10003 0.0.0.0:*\nLISTEN 0 128 0.0.0.0:10004 0.0.0.0:*\nLISTEN 0 128 0.0.0.0:10005 0.0.0.0:*\nLISTEN 0 128 0.0.0.0:10006 0.0.0.0:*\n'; }
# F10: 回环地址（127/8、大小写、IPv4 映射）
for lb in 127.0.0.1 127.0.0.2 127.255.255.255 localhost LocalHost LOCALHOST ::1 ::ffff:127.0.0.1; do
    is_loopback_addr "$lb" || fail "is_loopback_addr rejected: $lb"
done
for not_lb in 8.8.8.8 128.0.0.1 192.168.1.1 ::ffff:8.8.8.8 example.com; do
    is_loopback_addr "$not_lb" && fail "is_loopback_addr accepted non-loopback: $not_lb"
done

# F1: set_hop 变量名不冲突（调用方变量名与 parse 内部 local 同名也不丢规范值）
hop_fail=0
set_hop 10000 "47893 21933" >/dev/null || fail 'F1 set_hop discrete failed'
grep -qxF '10000|21933|21933' "$HOP_FILE" || fail 'F1 hop.list missing 21933'
grep -qxF '10000|47893|47893' "$HOP_FILE" || fail 'F1 hop.list missing 47893'
[ "$(get_hop 10000)" = '21933,47893' ] || fail "F1 get_hop not normalised: $(get_hop 10000)"
grep -qF -- '--dport 21933 -j REDIRECT --to-ports 10000' "$HOP_SCRIPT" || fail 'F1 hop.sh missing 21933 redirect'
set_hop 10001 "20000:20010" >/dev/null || fail 'F1 set_hop colon range failed'
[ "$(get_hop 10001)" = '20000-20010' ] || fail "F1 colon range not normalised: $(get_hop 10001)"
grep -qxF '10001|20000|20010' "$HOP_FILE" || fail 'F1 hop.list missing colon range'

# F23: hop_spec_items 非法输入要返回非 0；hop_conflict / hop_spec_udp_busy 解析失败要报错返回 1
for bad_item in "99999" "50000-20000" "0443" "21933-" "abc" "21933,99999" "0-100" "65536"; do
    if hop_spec_items "$bad_item" >/dev/null 2>&1; then fail "F23 hop_spec_items accepted: $bad_item"; fi
done
hop_spec_items "21933,20000-20010" >/dev/null || fail 'F23 hop_spec_items valid spec rejected'
if hop_conflict 10000 "99999" 2>"$tmp/f23.err"; then fail 'F23 hop_conflict accepted bad spec'; fi
[ -s "$tmp/f23.err" ] || fail 'F23 hop_conflict bad spec gave no error'
if hop_spec_udp_busy "99999" 2>"$tmp/f23b.err"; then fail 'F23 hop_spec_udp_busy accepted bad spec'; fi
[ -s "$tmp/f23b.err" ] || fail 'F23 hop_spec_udp_busy bad spec gave no error'

# F24: 手写损坏 hop.list（s>e 行 + 乱序），get_hop 跳过坏行并按起始端口排序
printf '10002|50000|20000\n10002|47893|47893\n10002|21933|21933\n' >> "$HOP_FILE"
[ "$(get_hop 10002)" = '21933,47893' ] || fail "F24 get_hop damaged list wrong: $(get_hop 10002)"
awk -F'|' -v p=10002 '$1 != p' "$HOP_FILE" > "$tmp/hop.clean" && mv -f "$tmp/hop.clean" "$HOP_FILE"

# F11: 跳跃端口包含本规则自己的中转端口要被拒绝
LISTEN_PORT=10000 TARGET_ADDR=5.6.7.8 TARGET_PORT=443 NOTE=selfhop HOP_RANGE=9999-10001
if add_rule >/dev/null 2>&1; then fail 'F11 hop range containing own listen port accepted'; fi
[ "$(get_hop 10000)" = '21933,47893' ] || fail 'F11 existing hop changed after rejected self-hop'
HOP_RANGE=

# F27: port_in_other_hop 单端口文案不印 21933-21933
f27_out="$(port_in_other_hop 21933 2>&1)" || true
case "$f27_out" in *"21933-21933"*) fail 'F27 single hop port printed as range 21933-21933' ;; esac
case "$f27_out" in *"21933"*) ;; *) fail 'F27 port_in_other_hop gave no 21933 message' ;; esac

# F2: 客户端提示三段分支（先清掉会重叠的旧跳跃）
rm -f "$HOP_FILE"
write_hop_script || fail 'F2 write empty hop script failed'
LISTEN_PORT=10003 TARGET_ADDR=5.6.7.8 TARGET_PORT=443 NOTE=f2range HOP_RANGE=20000-50000
f2_out="$(add_rule 2>&1)" || fail 'F2 add with range failed'
case "$f2_out" in *"hy2://"*":20000-50000"*) fail 'F2 range printed illegal hy2://IP:20000-50000' ;; esac
case "$f2_out" in *"ports: '20000-50000'"*) ;; *) fail "F2 range missing ports: '20000-50000': $f2_out" ;; esac
grep -qxF '10003|20000|50000' "$HOP_FILE" || fail 'F2 range hop not recorded'
LISTEN_PORT=10003
del_rule >/dev/null || fail 'F2 delete range rule'
LISTEN_PORT=10004 TARGET_ADDR=5.6.7.8 TARGET_PORT=443 NOTE=f2single HOP_RANGE=21933
f2_out="$(add_rule 2>&1)" || fail 'F2 add with single port failed'
case "$f2_out" in *"hy2://"*":21933"*) ;; *) fail "F2 single port missing hy2://IP:21933: $f2_out" ;; esac
grep -qxF '10004|21933|21933' "$HOP_FILE" || fail 'F2 single hop not recorded'
LISTEN_PORT=10004
del_rule >/dev/null || fail 'F2 delete single rule'
HOP_RANGE=

# F3: 服务文件去掉 hop.sh 行后，无跳跃 add/del 要补写 hook
hook_calls=0
write_service() { hook_calls=$((hook_calls + 1)); printf 'ExecStartPre=-/bin/sh /etc/realm/hop.sh\n' >> "$SYSTEMD_UNIT"; }
INIT_SYSTEM="systemd"
printf '[Service]\nExecStart=/usr/local/bin/realm\n' > "$SYSTEMD_UNIT"
LISTEN_PORT=10005 TARGET_ADDR=5.6.7.8 TARGET_PORT=443 NOTE=f3plain HOP_RANGE=
add_rule >/dev/null || fail 'F3 plain add failed'
[ "$hook_calls" -ge 1 ] || fail 'F3 ensure_hop_hook not called on plain add'
grep -q 'hop.sh' "$SYSTEMD_UNIT" || fail 'F3 service file not fixed on plain add'
printf '[Service]\nExecStart=/usr/local/bin/realm\n' > "$SYSTEMD_UNIT"
hook_calls=0
LISTEN_PORT=10005
del_rule >/dev/null || fail 'F3 delete plain rule failed'
[ "$hook_calls" -ge 1 ] || fail 'F3 ensure_hop_hook not called on plain del'
grep -q 'hop.sh' "$SYSTEMD_UNIT" || fail 'F3 service file not fixed on plain del'
write_service() { :; }

# F4: run_hop_script 首次失败时，del 后 hop.list 无该端口行且不输出成功语
LISTEN_PORT=10006 TARGET_ADDR=5.6.7.8 TARGET_PORT=443 NOTE=f4hop HOP_RANGE=30001
add_rule >/dev/null || fail 'F4 setup add with hop failed'
grep -qxF '10006|30001|30001' "$HOP_FILE" || fail 'F4 setup hop not recorded'
hop_fail_first=1
run_hop_script() {
    hop_runs=$((hop_runs + 1))
    if [ "$hop_fail_first" -eq 1 ]; then hop_fail_first=0; return 1; fi
    return 0
}
f4_out="$(LISTEN_PORT=10006 del_rule 2>&1)" || true
case "$f4_out" in *"已删除端口 10006"*) fail 'F4 del printed success after set_hop failure' ;; esac
if grep -q '^10006|' "$HOP_FILE"; then fail 'F4 hop lines left after failed del'; fi
run_hop_script() { hop_runs=$((hop_runs + 1)); [ "$hop_fail" -eq 0 ]; }
hop_fail=0
HOP_RANGE=

# F7: awk 写入失败时 set_hop 失败且原 hop.list 原样保留
cp -p "$HOP_FILE" "$tmp/hop.before"
awk() { return 1; }
if set_hop 10000 "30002" >/dev/null 2>&1; then fail 'F7 set_hop succeeded when awk failed'; fi
unset -f awk
cmp -s "$tmp/hop.before" "$HOP_FILE" || fail 'F7 hop.list changed after failed set_hop'

# F26: iptables 缺失时生成的 hop.sh 写日志到 stderr 后仍退出 0
write_hop_script || fail 'F26 write hop script failed'
mkdir -p "$tmp/emptybin"
PATH="$tmp/emptybin" /bin/sh "$HOP_SCRIPT" 2>"$tmp/f26.err"
[ "$?" -eq 0 ] || fail 'F26 hop.sh exited non-zero without iptables'
grep -q 'iptables' "$tmp/f26.err" || fail 'F26 hop.sh gave no iptables message on stderr'

# F25: 超大序号无 integer 噪音且规则未动。用假定终端而不是 script：
# macOS 的 script 会先往终端塞一个 Ctrl-D，第一下 read 会被当成输入结束。
f25_listen_saved="$LISTEN_PORT"
unset LISTEN_PORT
f25_out="$(ZHUANFA_ASSUME_TTY=1 del_rule 2>&1 <<'EOF'
99999999999999999999
q
EOF
)" || true
LISTEN_PORT="$f25_listen_saved"
unset f25_listen_saved
case "$f25_out" in *"integer expression expected"*) fail 'F25 huge serial printed integer expression noise' ;; esac
case "$f25_out" in *"请输入正整数序号"*) ;; *) fail "F25 huge serial not rejected with proper message: $f25_out" ;; esac
unset f25_out
expect_rule '10000|1.2.3.4|443|first'

# F28: 删 hop.sh 留 hop.list，跑 do_install（mock）断言 hop.sh 被重建
printf '10000|21933|21933\n' > "$HOP_FILE"
rm -f "$HOP_SCRIPT"
do_install >/dev/null 2>&1 || fail 'F28 do_install failed'
[ -f "$HOP_SCRIPT" ] || fail 'F28 hop.sh not rebuilt by do_install'
grep -qF -- '--dport 21933 -j REDIRECT --to-ports 10000' "$HOP_SCRIPT" || fail 'F28 rebuilt hop.sh missing redirect'
set_hop 10000 "" >/dev/null || fail 'F28 cleanup set_hop failed'

# ---------- 10. 第二批安装/升级/服务/健壮性修复回归（F5/F8/F12/F13/F18/F19/F20/F29/F30/F31/F33/F34/F35/F36/F37） ----------
# F30: service_start 死代码已删（全仓库无定义、无调用）
if grep -q 'service_start' ./install.sh; then fail 'F30 service_start still present in install.sh'; fi
declare -F service_restart >/dev/null || fail 'F30 service_restart missing after service_start removal'

# F34: change_rules 的 awk 失败要报错；回滚 cp 失败时备份保留
printf '# 格式：监听端口|目标地址|目标端口|备注\n10000|1.2.3.4|443|first\n' > "$RULES_FILE"
gen_config || fail 'F34 setup gen_config failed'
awk() { return 1; }
if change_rules add 10001 5.6.7.8 443 note >"$tmp/f34.out" 2>&1; then fail 'F34 change_rules succeeded when awk failed'; fi
unset -f awk
grep -q '写入规则文件失败' "$tmp/f34.out" || fail 'F34 awk failure gave no error'
expect_rule '10000|1.2.3.4|443|first'
# 回滚 cp 失败时备份保留：先让 apply_and_verify 失败，再让恢复用的 cp 失败
service_restart() { return 1; }
service_is_active() { return 0; }
cp() {
    local _last="${@: -1}"
    if [ "$_last" = "$RULES_FILE" ]; then return 1; fi
    command cp "$@"
}
if change_rules add 10001 5.6.7.8 443 note >"$tmp/f34b.out" 2>&1; then fail 'F34 change_rules succeeded when rollback cp failed'; fi
unset -f cp
grep -q '恢复原规则文件失败' "$tmp/f34b.out" || fail 'F34 rollback cp failure gave no error'
[ -n "$(ls "$CONF_DIR"/.rules.bak.* 2>/dev/null)" ] || fail 'F34 rollback backup was deleted after failed restore'
rm -f "$CONF_DIR"/.rules.bak.*
printf '# 格式：监听端口|目标地址|目标端口|备注\n10000|1.2.3.4|443|first\n' > "$RULES_FILE"
gen_config || fail 'F34 cleanup gen_config failed'

# F8: install_realm_bin 在覆盖后失败，旧二进制必须先恢复再删备份
printf '#!/bin/sh\necho old\n' > "$BIN_PATH"; chmod +x "$BIN_PATH"
printf 'old-config-marker\n' > "$CONF_FILE"
printf '[Unit]\nold-unit-marker\n' > "$SYSTEMD_UNIT"
printf '# 格式：监听端口|目标地址|目标端口|备注\n10000|1.2.3.4|443|first\n' > "$RULES_FILE"
install_realm_bin() { printf '#!/bin/sh\necho BAD-NEW\n' > "$BIN_PATH"; chmod +x "$BIN_PATH"; return 1; }
service_restart() { restart_calls=$((restart_calls + 1)); return 0; }
service_is_active() { return 0; }
INIT_SYSTEM="systemd"
if do_install >/dev/null 2>&1; then fail 'F8 do_install succeeded when install_realm_bin failed'; fi
grep -q 'echo old' "$BIN_PATH" || fail 'F8 old binary not restored after install_realm_bin failure'
grep -q 'old-config-marker' "$CONF_FILE" || fail 'F8 old config not restored after install_realm_bin failure'
# 恢复 §8 风格的 install_realm_bin mock，供 F5 用
install_realm_bin() { printf '#!/bin/sh\necho new\n' > "$BIN_PATH"; chmod +x "$BIN_PATH"; }

# F5: do_install 任一步失败，旧 config.json/服务文件/旧二进制都要恢复
eval "$original_write_service"
printf '#!/bin/sh\necho old\n' > "$BIN_PATH"; chmod +x "$BIN_PATH"
printf 'old-config-marker\n' > "$CONF_FILE"
printf '[Unit]\nold-unit-marker\n' > "$SYSTEMD_UNIT"
printf '# 格式：监听端口|目标地址|目标端口|备注\n10000|1.2.3.4|443|first\n10000|9.9.9.9|999|dup\n' > "$RULES_FILE"
if do_install >/dev/null 2>&1; then fail 'F5 do_install succeeded with duplicate listen ports'; fi
grep -q 'echo old' "$BIN_PATH" || fail 'F5 old binary not restored'
grep -q 'old-config-marker' "$CONF_FILE" || fail 'F5 old config.json not restored'
grep -q 'old-unit-marker' "$SYSTEMD_UNIT" || fail 'F5 old service file not restored'
# F5 第二组：mock write_service 写坏 unit 后失败，旧 unit 必须恢复
printf '#!/bin/sh\necho old\n' > "$BIN_PATH"; chmod +x "$BIN_PATH"
printf 'old-config-marker\n' > "$CONF_FILE"
printf '[Unit]\nold-unit-marker\n' > "$SYSTEMD_UNIT"
printf '# 格式：监听端口|目标地址|目标端口|备注\n10000|1.2.3.4|443|first\n' > "$RULES_FILE"
write_service() { printf 'CORRUPTED-UNIT\n' > "$SYSTEMD_UNIT"; return 1; }
if do_install >/dev/null 2>&1; then fail 'F5 do_install succeeded when write_service failed'; fi
grep -q 'old-unit-marker' "$SYSTEMD_UNIT" || fail 'F5 old unit not restored after write_service failure'
grep -q 'echo old' "$BIN_PATH" || fail 'F5 old binary not restored after write_service failure'
grep -q 'old-config-marker' "$CONF_FILE" || fail 'F5 old config not restored after write_service failure'
eval "$original_write_service"

# F19: 下载的包版本号不符，安装失败且旧二进制保留；版本号相符则放行
printf '#!/bin/sh\necho old\n' > "$BIN_PATH"; chmod +x "$BIN_PATH"
printf '# 格式：监听端口|目标地址|目标端口|备注\n10000|1.2.3.4|443|first\n' > "$RULES_FILE"
get_realm_version() { echo "v9.9.9"; }
download_realm() {
    local dest="$3"
    mkdir -p "$tmp/fake-realm-pkg"
    printf '#!/bin/sh\nif [ "${1:-}" = "--version" ]; then echo "realm 1.0.0"; elif [ "${1:-}" = "--help" ]; then echo "realm 1.0.0"; exit 0; fi\nexit 0\n' > "$tmp/fake-realm-pkg/realm"
    chmod +x "$tmp/fake-realm-pkg/realm"
    tar -czf "$dest" -C "$tmp/fake-realm-pkg" realm
}
ask_yes() { return 0; }
eval "$original_install_realm_bin"
if do_install >/dev/null 2>&1; then fail 'F19 do_install succeeded with mismatched realm version'; fi
grep -q 'echo old' "$BIN_PATH" || fail 'F19 old binary not kept after version mismatch'
# 版本号相符时放行（直接调 install_realm_bin，不走 do_install 的服务流程）
get_realm_version() { echo "v1.0.0"; }
install_realm_bin >/dev/null 2>&1 || fail 'F19 install_realm_bin rejected matching version'
"$BIN_PATH" --version 2>/dev/null | grep -q 'realm 1.0.0' || fail 'F19 matching version binary not installed'
printf '#!/bin/sh\necho old\n' > "$BIN_PATH"; chmod +x "$BIN_PATH"
eval "$original_ask_yes"
eval "$original_get_realm_version"
eval "$original_download_realm"
install_realm_bin() { printf '#!/bin/sh\necho new\n' > "$BIN_PATH"; chmod +x "$BIN_PATH"; }

# F39: 已是最新版本时 install_realm_bin 直接返回，不问、不下载
# （菜单 1 选“安装/更新”时，已装最新版反复追问“是否重新下载”会让人以为卡住）
printf '#!/bin/sh\nif [ "${1:-}" = "--version" ]; then echo "Realm 2.9.6 (test)"; elif [ "${1:-}" = "--help" ]; then echo "Realm 2.9.6 (test)"; exit 0; fi\nexit 0\n' > "$BIN_PATH"; chmod +x "$BIN_PATH"
get_realm_version() { echo "v2.9.6"; }
ask_yes() { printf 'ASK_YES_CALLED\n' >> "$tmp/f39_ask.log"; return 0; }
download_realm() { printf 'DOWNLOAD_CALLED\n' >> "$tmp/f39_dl.log"; return 1; }
rm -f "$tmp/f39_ask.log" "$tmp/f39_dl.log"
eval "$original_install_realm_bin"
install_realm_bin >/dev/null 2>&1 || fail 'F39 install_realm_bin failed when already latest'
[ ! -f "$tmp/f39_ask.log" ] || fail 'F39 prompted user when already latest'
[ ! -f "$tmp/f39_dl.log" ] || fail 'F39 downloaded when already latest'
# 版本落后时要问一句，答 y 就下载安装
printf '#!/bin/sh\nif [ "${1:-}" = "--version" ]; then echo "Realm 2.9.5 (test)"; elif [ "${1:-}" = "--help" ]; then echo "Realm 2.9.5 (test)"; exit 0; fi\nexit 0\n' > "$BIN_PATH"; chmod +x "$BIN_PATH"
download_realm() {
    local dest="$3"
    mkdir -p "$tmp/fake-realm-pkg"
    printf '#!/bin/sh\nif [ "${1:-}" = "--version" ]; then echo "Realm 2.9.6"; elif [ "${1:-}" = "--help" ]; then echo "Realm 2.9.6"; exit 0; fi\nexit 0\n' > "$tmp/fake-realm-pkg/realm"
    chmod +x "$tmp/fake-realm-pkg/realm"
    tar -czf "$dest" -C "$tmp/fake-realm-pkg" realm
}
ask_yes() { return 0; }
install_realm_bin >/dev/null 2>&1 || fail 'F39 install_realm_bin failed when outdated and user said yes'
"$BIN_PATH" --version 2>/dev/null | grep -q 'Realm 2.9.6' || fail 'F39 outdated binary not updated after yes'
# 版本落后、答 n 就保留旧版
printf '#!/bin/sh\nif [ "${1:-}" = "--version" ]; then echo "Realm 2.9.5 (test)"; elif [ "${1:-}" = "--help" ]; then echo "Realm 2.9.5 (test)"; exit 0; fi\nexit 0\n' > "$BIN_PATH"; chmod +x "$BIN_PATH"
ask_yes() { return 1; }
install_realm_bin >/dev/null 2>&1 || fail 'F39 install_realm_bin failed when outdated and user said no'
"$BIN_PATH" --version 2>/dev/null | grep -q 'Realm 2.9.5' || fail 'F39 old binary not kept after user said no'
eval "$original_ask_yes"
eval "$original_get_realm_version"
eval "$original_download_realm"
install_realm_bin() { printf '#!/bin/sh\necho new\n' > "$BIN_PATH"; chmod +x "$BIN_PATH"; }

# F20: rules.list 两行同端口，gen_config 失败且旧 config.json 不被覆盖；非法行只警告一次
printf 'old-config-marker\n' > "$CONF_FILE"
printf '# 格式：监听端口|目标地址|目标端口|备注\n10000|1.2.3.4|443|first\n10000|9.9.9.9|999|dup\n' > "$RULES_FILE"
if gen_config >/dev/null 2>&1; then fail 'F20 gen_config succeeded with duplicate listen ports'; fi
grep -q 'old-config-marker' "$CONF_FILE" || fail 'F20 config.json overwritten despite duplicate ports'
printf '# 格式：监听端口|目标地址|目标端口|备注\n10000|1.2.3.4|443|first\nbadline-no-pipes\n' > "$RULES_FILE"
f20_warns="$(list_rules 2>&1 | grep -c '非法行')"
[ "$f20_warns" -eq 1 ] || fail "F20 list_rules illegal-line warning count wrong: $f20_warns"
printf '# 格式：监听端口|目标地址|目标端口|备注\nbadline-no-pipes\n10000|1.2.3.4|443|first\n' > "$RULES_FILE"
f20_out="$(has_rules 2>&1)"
[ "$(printf '%s' "$f20_out" | grep -c '非法行')" -eq 1 ] || fail 'F20 has_rules illegal-line warning count wrong'
printf '# 格式：监听端口|目标地址|目标端口|备注\n10000|1.2.3.4|443|first\n' > "$RULES_FILE"
gen_config || fail 'F20 cleanup gen_config failed'

# F12: service_is_active 前两次假、第三次真，del 与 do_restart 都要成功（3 次 × 1 秒轮询）
printf '# 格式：监听端口|目标地址|目标端口|备注\n10000|1.2.3.4|443|first\n10001|5.6.7.8|443|second\n' > "$RULES_FILE"
gen_config || fail 'F12 setup gen_config failed'
active_calls=0
service_is_active() { active_calls=$((active_calls + 1)); [ "$active_calls" -ge 3 ]; }
service_restart() { restart_calls=$((restart_calls + 1)); return 0; }
service_stop() { stop_calls=$((stop_calls + 1)); return 0; }
LISTEN_PORT=10001
del_rule >/dev/null 2>&1 || fail 'F12 del failed when service became active on 3rd poll'
[ "$active_calls" -eq 3 ] || fail "F12 del polled service_is_active $active_calls times, expected 3"
rule_exists 10001 && fail 'F12 rule not deleted'
active_calls=0
do_restart >/dev/null 2>&1 || fail 'F12 do_restart failed when service became active on 3rd poll'
[ "$active_calls" -eq 3 ] || fail "F12 do_restart polled service_is_active $active_calls times, expected 3"

# F13: service_stop 返回 1 但服务已停（is_active 为假），删最后一条规则仍成功
service_stop() { return 1; }
service_is_active() { return 1; }
LISTEN_PORT=10000
del_rule >/dev/null 2>&1 || fail 'F13 del failed when stop failed but service already inactive'
rule_exists 10000 && fail 'F13 rule not deleted'
service_stop() { stop_calls=$((stop_calls + 1)); service_running=0; return 0; }
service_is_active() { return 0; }

# F18: rules.list 有非法行且服务起不来，do_restart 失败时旧 config.json 恢复、服务仍在跑
printf 'old-config-marker\n' > "$CONF_FILE"
printf '# 格式：监听端口|目标地址|目标端口|备注\n10000|1.2.3.4|443|first\nbadline-no-pipes\n' > "$RULES_FILE"
f18_restarts=0
service_restart() { f18_restarts=$((f18_restarts + 1)); [ "$f18_restarts" -gt 1 ]; }
service_is_active() { return 0; }
if do_restart >/dev/null 2>&1; then fail 'F18 do_restart succeeded when service failed to start'; fi
grep -q 'old-config-marker' "$CONF_FILE" || fail 'F18 old config.json not restored after failed restart'
grep -q 'badline-no-pipes' "$RULES_FILE" || fail 'F18 rules.list not restored after failed restart'
[ "$f18_restarts" -eq 2 ] || fail "F18 rollback restart not called (got $f18_restarts)"
service_is_active >/dev/null || fail 'F18 service not active after rollback'
printf '# 格式：监听端口|目标地址|目标端口|备注\n10000|1.2.3.4|443|first\n' > "$RULES_FILE"
gen_config || fail 'F18 cleanup gen_config failed'

# F29: INIT_SYSTEM 为空且检测不到时，do_uninstall 报错退出、不删任何东西
printf '#!/bin/sh\necho old\n' > "$BIN_PATH"; chmod +x "$BIN_PATH"
INIT_SYSTEM=""
if UNINSTALL_CONFIRM=yes do_uninstall >/dev/null 2>&1; then fail 'F29 do_uninstall succeeded with unknown init system'; fi
[ -x "$BIN_PATH" ] || fail 'F29 do_uninstall deleted binary with unknown init system'
[ -f "$RULES_FILE" ] || fail 'F29 do_uninstall deleted rules with unknown init system'
INIT_SYSTEM="systemd"

# F31: apk 也要 3 次重试（前两次失败、第三次成功；一直失败则 3 次后返回 1）
apk_calls=0
apk() { apk_calls=$((apk_calls + 1)); [ "$apk_calls" -ge 3 ]; }
if ! apk_install_retry curl >/dev/null 2>&1; then fail 'F31 apk_install_retry did not succeed on 3rd try'; fi
[ "$apk_calls" -eq 3 ] || fail "F31 apk retry call count wrong: $apk_calls"
apk() { apk_calls=$((apk_calls + 1)); return 1; }
apk_calls=0
if apk_install_retry curl >/dev/null 2>&1; then fail 'F31 apk_install_retry succeeded when apk always fails'; fi
[ "$apk_calls" -eq 3 ] || fail "F31 apk always-fail call count wrong: $apk_calls"
# F31+F37：install_deps 的 apk 分支走重试壳，且缺 timeout 时把 coreutils 纳入依赖
# （§8 把 install_deps mock 成空函数，这里先恢复真实版本）
eval "$original_install_deps"
apk_args=""
apk() { apk_args="$*"; return 0; }
old_path="$PATH"
PATH="$tmp/emptybin"
PKG_MGR="apk"
install_deps >/dev/null 2>&1 || fail 'F31/F37 install_deps apk branch failed'
PATH="$old_path"
PKG_MGR="apt-get"
case "$apk_args" in *"coreutils"*) ;; *) fail "F37 install_deps did not require coreutils without timeout: $apk_args" ;; esac
unset -f apk
install_deps() { :; }

# F33: 端口收集失败时卸载必须停下，不能删文件（否则防火墙规则漏关变孤儿）
printf '# 格式：监听端口|目标地址|目标端口|备注\n10000|1.2.3.4|443|first\n' > "$RULES_FILE"
printf '10000|iptables|tcp\n' > "$FIREWALL_FILE"
printf '#!/bin/sh\necho old\n' > "$BIN_PATH"; chmod +x "$BIN_PATH"
INIT_SYSTEM="systemd"
awk() { return 1; }
if UNINSTALL_CONFIRM=yes do_uninstall >/dev/null 2>&1; then fail 'F33 do_uninstall succeeded when port collection failed'; fi
unset -f awk
[ -x "$BIN_PATH" ] || fail 'F33 do_uninstall deleted binary after failed port collection'
[ -f "$RULES_FILE" ] || fail 'F33 do_uninstall deleted rules after failed port collection'

# F35: 规则文件本身是目录（模拟 /etc/realm 不可写）时 ensure_rules_file 必须报错
rm -f "$RULES_FILE"
mkdir -p "$RULES_FILE"
if ensure_rules_file >"$tmp/f35.out" 2>&1; then fail 'F35 ensure_rules_file succeeded with RULES_FILE as directory'; fi
grep -q '规则文件' "$tmp/f35.out" || fail 'F35 ensure_rules_file gave no error'
rmdir "$RULES_FILE"
printf '# 格式：监听端口|目标地址|目标端口|备注\n10000|1.2.3.4|443|first\n' > "$RULES_FILE"

# F36：EXIT/INT/TERM trap 已注册，清理函数可调且真的清掉登记文件
(
    source ./install.sh
    # 不用管道：Bash 3.2 管道左侧在子 shell 中会清空 trap -p 输出，重定向到文件在 Bash 3.2~5.x 均准确
    trap -p EXIT > "$tmp/f36.traps"
    grep -q 'cleanup_temp_files' "$tmp/f36.traps" || exit 1
    trap -p INT > "$tmp/f36.traps"
    grep -q 'exit 130' "$tmp/f36.traps" || exit 1
    trap -p TERM > "$tmp/f36.traps"
    grep -q 'exit 143' "$tmp/f36.traps" || exit 1
    declare -F register_cleanup unregister_cleanup cleanup_temp_files >/dev/null || exit 1
    f36_file="$(make_temp_file)"
    register_cleanup "$f36_file"
    cleanup_temp_files
    [ ! -e "$f36_file" ] || exit 1
) || fail 'F36 trap/cleanup check failed'

# F37: 无 timeout 命令时跳过探测并提示，不做无超时探测
old_path="$PATH"
PATH="$tmp/emptybin"
f37_out="$(probe_tcp_target 1.2.3.4 443 2>&1)"
f37_rc=$?
PATH="$old_path"
[ "$f37_rc" -eq 0 ] || fail 'F37 probe without timeout did not skip with success'
case "$f37_out" in *"timeout"*) ;; *) fail "F37 probe without timeout gave no hint: $f37_out" ;; esac

# ---------- 11. 第三批防火墙/并发/SHA256/README 修复回归（F6/F14/F15/F16/F17/F21/F32/F9/F38/P1） ----------
# F40 已销账：git 历史核实 hop.list 自 f720ba1 引入起一直是三字段（监听|起始|结束），
# 从未有过两字段形态，无需迁移（见汇报）。
service_restart() { return 0; }
service_is_active() { return 0; }
service_stop() { return 0; }

# F6: close_firewall 对 20000 返回 1，do_uninstall 必须失败、保留 firewall.list、不报“干干净净”
mkdir -p "$CONF_DIR"
printf '#!/bin/sh\nexit 0\n' > "$BIN_PATH"; chmod +x "$BIN_PATH"
printf '#!/bin/bash\n# dummy\n' > "$SHORTCUT"; chmod +x "$SHORTCUT"
printf '# 格式：监听端口|目标地址|目标端口|备注\n10000|1.2.3.4|443|first\n' > "$RULES_FILE"
printf '10000|iptables|tcp\n20000|iptables|udp\n' > "$FIREWALL_FILE"
rm -f "$HOP_FILE" "$HOP_SCRIPT"
INIT_SYSTEM="systemd"
close_firewall() { case "${1:-}" in 20000) return 1 ;; *) return 0 ;; esac; }
f6_out="$(UNINSTALL_CONFIRM=yes do_uninstall 2>&1)" || true
case "$f6_out" in *"20000"*) ;; *) fail "F6 do_uninstall did not list failed port 20000: $f6_out" ;; esac
case "$f6_out" in *"干干净净"*) fail 'F6 do_uninstall printed success despite failed firewall cleanup' ;; esac
f6_kept="$(ls -d "$tmp"/realm.uninstalled-* 2>/dev/null)"
[ -n "$f6_kept" ] || fail 'F6 CONF_DIR was not preserved on failed uninstall'
[ -f "$f6_kept/firewall.list" ] || fail 'F6 firewall.list not preserved on failed uninstall'
grep -qxF '20000|iptables|udp' "$f6_kept/firewall.list" || fail 'F6 preserved firewall.list lost the failed port'
[ -x "$BIN_PATH" ] || fail 'F6 binary removed despite failed uninstall'
[ ! -e "$CONF_DIR" ] || fail 'F6 CONF_DIR still in place after failed uninstall (should be renamed)'
rm -rf "$tmp"/realm.uninstalled-*
mkdir -p "$CONF_DIR"
printf '# 格式：监听端口|目标地址|目标端口|备注\n10000|1.2.3.4|443|first\n' > "$RULES_FILE"
gen_config || fail 'F6 cleanup gen_config failed'

# 以下用真实的 open/close/save 函数
eval "$original_open_firewall"
eval "$original_close_firewall"
eval "$original_save_firewall"

# F14: firewall-cmd --reload 失败 → close_firewall 非 0 且记录保留；reload 成功后记录才消失
fw_tcp=1
fw_udp=1
fw_reloads=0
fw_reload_fail=1
firewall-cmd() {
    case "${1:-}" in
        --state) return 0 ;;
        --reload) fw_reloads=$((fw_reloads + 1)); [ "$fw_reload_fail" -eq 0 ] ;;
        --permanent)
            case "${2:-}" in
                --query-port=10000/tcp) [ "$fw_tcp" -eq 1 ] ;;
                --query-port=10000/udp) [ "$fw_udp" -eq 1 ] ;;
                --remove-port=10000/tcp) fw_tcp=0 ;;
                --remove-port=10000/udp) fw_udp=0 ;;
                *) return 1 ;;
            esac
            ;;
        *) return 1 ;;
    esac
}
ufw() { return 1; }
printf '10000|firewalld|tcp\n10000|firewalld|udp\n' > "$FIREWALL_FILE"
if close_firewall 10000 >/dev/null 2>&1; then fail 'F14 close_firewall succeeded when firewalld reload failed'; fi
grep -qxF '10000|firewalld|tcp' "$FIREWALL_FILE" || fail 'F14 firewalld record dropped despite reload failure'
grep -qxF '10000|firewalld|udp' "$FIREWALL_FILE" || fail 'F14 firewalld udp record dropped despite reload failure'
fw_reload_fail=0
close_firewall 10000 >/dev/null 2>&1 || fail 'F14 close_firewall failed after reload fixed'
if grep -q '^10000|' "$FIREWALL_FILE"; then fail 'F14 firewalld records kept after successful close'; fi
firewall-cmd() { return 1; }

# F14: ufw delete 失败 → close 非 0 且记录保留，del_rule 不输出成功语
ufw_present=1
ufw() {
    if [ "${1:-}" = status ]; then
        if [ "${2:-}" = numbered ]; then
            printf 'Status: active\n\n     To                         Action      From\n     --                         ------      ----\n[ 1] 10000/tcp                  ALLOW IN    Anywhere\n[ 2] 10000/udp                  ALLOW IN    Anywhere\n'
        elif [ "$ufw_present" -eq 1 ]; then
            printf 'Status: active\n\nTo                         Action      From\n--                         ------      ----\n10000/tcp                  ALLOW       Anywhere\n10000/udp                  ALLOW       Anywhere\n'
        else
            printf 'Status: active\n\nTo                         Action      From\n--                         ------      ----\n'
        fi
        return 0
    elif [ "${1:-}" = --force ]; then
        return 1
    fi
    return 0
}
printf '10000|ufw|tcp\n10000|ufw|udp\n' > "$FIREWALL_FILE"
if close_firewall 10000 >/dev/null 2>&1; then fail 'F14 close_firewall succeeded when ufw delete failed'; fi
grep -qxF '10000|ufw|tcp' "$FIREWALL_FILE" || fail 'F14 ufw record dropped despite delete failure'
# ufw 里已没有这条规则 → 已清理干净，直接丢弃记录、不算失败
ufw_present=0
close_firewall 10000 >/dev/null 2>&1 || fail 'F14 close_firewall failed when ufw rule already gone'
if grep -q '^10000|' "$FIREWALL_FILE"; then fail 'F14 stale ufw record kept after rule already gone'; fi
ufw_present=1
# del_rule：close 失败时不打印成功语
# （删最后一条规则时服务须显示已停——F13 路径——否则 change_rules 会回滚）
service_is_active() { return 1; }
close_firewall() { return 1; }
f14_out="$(LISTEN_PORT=10000 del_rule 2>&1)" || true
service_is_active() { return 0; }
case "$f14_out" in *"已删除端口 10000"*) fail 'F14 del_rule printed success after close_firewall failure' ;; esac
rule_exists 10000 && fail 'F14 rule not deleted even though del_rule failed on firewall (rule itself should be gone)'
printf '# 格式：监听端口|目标地址|目标端口|备注\n10000|1.2.3.4|443|first\n' > "$RULES_FILE"
gen_config || fail 'F14 cleanup gen_config failed'
eval "$original_close_firewall"

# F15: netfilter-persistent 返回 1 → save_firewall 非 0；成功则 0；无持久化服务则 2
PKG_MGR="apt-get"
fake_nfp="$tmp/fake_nfp"
mkdir -p "$fake_nfp"
printf '#!/bin/sh\nexit 1\n' > "$fake_nfp/netfilter-persistent"
chmod +x "$fake_nfp/netfilter-persistent"
if PATH="$fake_nfp:$PATH" save_firewall 1; then fail 'F15 save_firewall succeeded when netfilter-persistent failed'; fi
printf '#!/bin/sh\nexit 0\n' > "$fake_nfp/netfilter-persistent"
PATH="$fake_nfp:$PATH" save_firewall 1 || fail 'F15 save_firewall failed when netfilter-persistent succeeded'
PATH="$tmp/emptybin" save_firewall 0 2>/dev/null
[ "$?" -eq 2 ] || fail 'F15 save_firewall did not return 2 without persistence service'
PKG_MGR="apk"
save_firewall 0 2>/dev/null
[ "$?" -eq 2 ] || fail 'F15 save_firewall on Alpine without init script did not return 2'
PKG_MGR="apt-get"
# F15: open_firewall 存盘失败时输出重启后可能失效的警告
ufw() { return 1; }
firewall-cmd() { return 1; }
tcp_present=1
udp_present=0
iptables() {
    if [ "${1:-}" = -w ]; then shift 2; fi
    local operation="$1" proto="$4"
    case "$operation:$proto" in
        -C:tcp) [ "$tcp_present" -eq 1 ] ;;
        -C:udp) [ "$udp_present" -eq 1 ] ;;
        -I:udp) udp_present=1 ;;
        -D:udp) udp_present=0 ;;
        *) return 0 ;;
    esac
}
printf '#!/bin/sh\nexit 1\n' > "$fake_nfp/netfilter-persistent"
: > "$FIREWALL_FILE"
f15_out="$(PATH="$fake_nfp:$PATH" open_firewall 10000 2>&1)"
case "$f15_out" in *"重启后"*) ;; *) fail "F15 open_firewall gave no reboot warning on save failure: $f15_out" ;; esac
save_firewall() { :; }

# F16: ufw 里有同端口 DENY 时警告；allow 后复核 ALLOW 生效
ufw16_tcp="DENY"
ufw() {
    if [ "${1:-}" = status ]; then
        printf 'Status: active\n\nTo                         Action      From\n--                         ------      ----\n10000/tcp                  %s        Anywhere\n10000/udp                  ALLOW       Anywhere\n' "$ufw16_tcp"
        return 0
    elif [ "${1:-}" = allow ]; then
        case "${2:-}" in 10000/tcp) ufw16_tcp="ALLOW" ;; esac
        return 0
    fi
    return 0
}
: > "$FIREWALL_FILE"
f16_out="$(open_firewall 10000 2>&1)"
f16_rc=$?
case "$f16_out" in *"DENY"*) ;; *) fail "F16 no DENY warning: $f16_out" ;; esac
case "$f16_out" in *"复核未见"*) fail "F16 re-check warned even though ALLOW took effect: $f16_out" ;; esac
[ "$f16_rc" -eq 0 ] || fail "F16 open_firewall failed after ALLOW took effect (rc=$f16_rc)"

# F17: open 时 -I 带 --comment "zhuanfa-<port>"；旧无备注规则 close 时先试带备注、再按规格删并警告
# （iptables mock 用独立变量 f17_log 记日志：close_firewall 的 local tmp 会遮住全局 ${tmp}）
f17_log="$tmp/f17.log"
ufw() { return 1; }
firewall-cmd() { return 1; }
: > "$f17_log"
iptables() {
    printf '%s\n' "$*" >> "$f17_log"
    if [ "${1:-}" = -w ]; then shift 2; fi
    case "$1" in
        -C) return 1 ;;
        -I|-D) return 0 ;;
        *) return 0 ;;
    esac
}
: > "$FIREWALL_FILE"
open_firewall 10000 >/dev/null 2>&1
grep -q -- '--comment zhuanfa-10000' "$f17_log" || fail 'F17 iptables insert missing --comment zhuanfa-10000'
grep -q -- '-I INPUT' "$f17_log" || fail 'F17 iptables insert not logged'
# 旧规则（无备注）：带备注 -C 不中，按规格 -C 中，-D 不带备注，并警告“无备注”
: > "$f17_log"
iptables() {
    printf '%s\n' "$*" >> "$f17_log"
    local has_comment=0 a
    for a in "$@"; do [ "$a" = "--comment" ] && has_comment=1; done
    if [ "${1:-}" = -w ]; then shift 2; fi
    case "$1" in
        -C) [ "$has_comment" -eq 0 ] ;;
        -I|-D) return 0 ;;
        *) return 0 ;;
    esac
}
printf '10000|iptables|tcp\n' > "$FIREWALL_FILE"
f17_out="$(close_firewall 10000 2>&1)"
f17_rc=$?
[ "$f17_rc" -eq 0 ] || fail "F17 close of legacy un-commented rule failed (rc=$f17_rc)"
grep -q -- '-D INPUT -p tcp --dport 10000 -j ACCEPT' "$f17_log" || fail 'F17 legacy rule was not deleted by spec fallback'
case "$f17_out" in *"无备注"*) ;; *) fail "F17 legacy fallback gave no un-commented warning: $f17_out" ;; esac
if grep -q '^10000|' "$FIREWALL_FILE"; then fail 'F17 legacy record kept after successful close'; fi

# F21: 两次 acquire，第二次失败；释放后能再拿；缺 flock 时自动退回原子 mkdir 目录锁（仍防并发、死进程锁自动回收）
acquire_lock "$tmp/f21.lock" || fail 'F21 first acquire failed'
# 验证 acquire_lock / release_lock 不会把当前 shell 的 stderr 永久重定向到 /dev/null
if [ -L /proc/$$/fd/2 ] && [ "$(readlink /proc/$$/fd/2 2>/dev/null || true)" = "/dev/null" ]; then
    fail 'F21 acquire_lock redirected shell stderr to /dev/null'
fi
if ( unset LOCK_FD LOCK_DIR; acquire_lock "$tmp/f21.lock" >/dev/null 2>&1 ); then fail 'F21 second acquire succeeded despite held lock'; fi
release_lock || fail 'F21 release failed'
if [ -L /proc/$$/fd/2 ] && [ "$(readlink /proc/$$/fd/2 2>/dev/null || true)" = "/dev/null" ]; then
    fail 'F21 release_lock redirected shell stderr to /dev/null'
fi
acquire_lock "$tmp/f21.lock" || fail 'F21 re-acquire after release failed'
release_lock
# 无 flock 环境：用最小 PATH（保留 mkdir/rm/cat）验证 mkdir 原子锁互斥与僵尸锁自动清理
f21_minbin="$tmp/f21_minbin"
mkdir -p "$f21_minbin"
for _cmd in mkdir rm cat dirname; do
    _p="$(command -v "$_cmd" 2>/dev/null || true)"
    [ -n "$_p" ] && ln -sf "$_p" "$f21_minbin/$_cmd"
done
(
    PATH="$f21_minbin"
    acquire_lock "$tmp/f21b.lock" || exit 1
    if ( unset LOCK_FD LOCK_DIR; acquire_lock "$tmp/f21b.lock" >/dev/null 2>&1 ); then exit 2; fi
    release_lock || exit 3
    # 模拟异常崩溃留下的死 PID 锁目录，必须自动回收
    mkdir -p "$tmp/f21b.lock.d"
    printf '999999\n' > "$tmp/f21b.lock.d/pid"
    acquire_lock "$tmp/f21b.lock" || exit 4
    release_lock || exit 5
) || fail "F21 mkdir lock fallback check failed (rc=$?)"

# F32: ufw 已安装但未启用时警告一次，提示启用 ufw 或确认走 iptables
UFW_INACTIVE_WARNED=0
ufw() { if [ "${1:-}" = status ]; then printf 'Status: inactive\n'; return 0; fi; return 1; }
firewall-cmd() { return 1; }
iptables() {
    if [ "${1:-}" = -w ]; then shift 2; fi
    case "$1" in
        -C) return 1 ;;
        -I|-D) return 0 ;;
        *) return 0 ;;
    esac
}
: > "$FIREWALL_FILE"
f32_out="$(open_firewall 10000 2>&1)"
case "$f32_out" in *"ufw 已安装但未启用"*) ;; *) fail "F32 no ufw-inactive warning: $f32_out" ;; esac
case "$f32_out" in *"ufw enable"*) ;; *) fail "F32 warning did not mention ufw enable: $f32_out" ;; esac

# F9: 内置 digest 常量、API 取 digest、下载校验（篡改包/错误 digest → 拒绝，正确 digest → 通过，首源 404 → 次源成功）
[ "$(realm_pinned_sha256 x86_64-unknown-linux-musl)" = "b1cc335547bea8bb2a88178bef12ec7f2363e36200e7ea1d4e1e67627929bf65" ] || fail 'F9 pinned x86_64 digest wrong'
[ "$(realm_pinned_sha256 aarch64-unknown-linux-musl)" = "f4c0318dd86854da483dcb7645b4f39cae2cc3f91c688fef969d53220b949488" ] || fail 'F9 pinned aarch64 digest wrong'
[ "$(realm_pinned_sha256 armv7-unknown-linux-musleabihf)" = "ceedaf367c78f911eac227b2b88b3132f964d05a8b71f7a6a7e429dc78ec1862" ] || fail 'F9 pinned armv7 digest wrong'
[ "$(realm_pinned_sha256 arm-unknown-linux-musleabihf)" = "2e83ca031a96aa171df45f9d929807cd8d2671384698ae2ab54a62d6c347c48c" ] || fail 'F9 pinned arm digest wrong'
mkdir -p "$tmp/f9-pkg-good" "$tmp/f9-pkg-bad"
printf '#!/bin/sh\necho realm 2.9.6\n' > "$tmp/f9-pkg-good/realm"
printf '#!/bin/sh\necho tampered\n' > "$tmp/f9-pkg-bad/realm"
tar -czf "$tmp/f9-good.tar.gz" -C "$tmp/f9-pkg-good" realm
tar -czf "$tmp/f9-bad.tar.gz" -C "$tmp/f9-pkg-bad" realm
f9_good_sha="$(calc_sha256 "$tmp/f9-good.tar.gz")"
f9_mode="ok"
curl() {
    local _dest="" _url="" _a _prev=""
    for _a in "$@"; do
        if [ "$_prev" = "-o" ]; then _dest="$_a"; fi
        _prev="$_a"
        case "$_a" in http*) _url="$_a" ;; esac
    done
    case "$_url" in
        *api.github.com*)
            printf '{\n  "tag_name": "v2.9.6",\n  "assets": [\n    {\n      "name": "realm-x86_64-unknown-linux-musl.tar.gz",\n      "digest": "sha256:%s"\n    }\n  ]\n}\n' "$f9_good_sha"
            return 0
            ;;
    esac
    case "$f9_mode:$_url" in
        first404:https://github.com/*) return 22 ;;
    esac
    case "$f9_mode" in
        bad) cp "$f9_bad_tar" "$_dest" ;;
        *) cp "$f9_good_tar" "$_dest" ;;
    esac
    return 0
}
f9_bad_tar="$tmp/f9-bad.tar.gz"
f9_good_tar="$tmp/f9-good.tar.gz"
[ "$(fetch_realm_digest v2.9.6 x86_64-unknown-linux-musl)" = "$f9_good_sha" ] || fail 'F9 fetch_realm_digest did not return API digest'
f9_mode="ok"
download_realm v2.9.6 x86_64-unknown-linux-musl "$tmp/f9-dl.tar.gz" "$f9_good_sha" >/dev/null 2>&1 || fail 'F9 download rejected correct digest'
f9_mode="bad"
if download_realm v2.9.6 x86_64-unknown-linux-musl "$tmp/f9-dl.tar.gz" "$f9_good_sha" >/dev/null 2>&1; then fail 'F9 download accepted tampered package'; fi
f9_mode="ok"
if download_realm v2.9.6 x86_64-unknown-linux-musl "$tmp/f9-dl.tar.gz" "0000000000000000000000000000000000000000000000000000000000000000" >/dev/null 2>&1; then fail 'F9 download accepted wrong digest'; fi
f9_mode="first404"
download_realm v2.9.6 x86_64-unknown-linux-musl "$tmp/f9-dl.tar.gz" "$f9_good_sha" >/dev/null 2>&1 || fail 'F9 download failed when first mirror 404 but second succeeded'
unset -f curl

# P1: 三种跳跃提示的 Clash ports 一律是带引号字符串，不含列表形式
ufw() { return 1; }
firewall-cmd() { return 1; }
iptables() {
    if [ "${1:-}" = -w ]; then shift 2; fi
    case "$1" in
        -C) return 1 ;;
        -I|-D) return 0 ;;
        *) return 0 ;;
    esac
}
save_firewall() { :; }
rm -f "$HOP_FILE"
write_hop_script || fail 'P1 setup write hop script failed'
LISTEN_PORT=10005 TARGET_ADDR=5.6.7.8 TARGET_PORT=443 NOTE=p1discrete HOP_RANGE="21933 47893 32718 38244"
p1_out="$(add_rule 2>&1)" || fail 'P1 discrete add failed'
case "$p1_out" in *"ports: '21933,32718,38244,47893'"*) ;; *) fail "P1 discrete hint not quoted string: $p1_out" ;; esac
case "$p1_out" in *"ports: ["*) fail 'P1 discrete hint still prints list form' ;; esac
LISTEN_PORT=10005
del_rule >/dev/null || fail 'P1 delete discrete rule'
LISTEN_PORT=10006 TARGET_ADDR=5.6.7.8 TARGET_PORT=443 NOTE=p1single HOP_RANGE=21933
p1_out="$(add_rule 2>&1)" || fail 'P1 single add failed'
case "$p1_out" in *"ports: '21933'"*) ;; *) fail "P1 single hint missing ports: '21933': $p1_out" ;; esac
case "$p1_out" in *"ports: ["*) fail 'P1 single hint still prints list form' ;; esac
LISTEN_PORT=10006
del_rule >/dev/null || fail 'P1 delete single rule'
HOP_RANGE=

# ---------- 12. 全系统 / 64MB 低内存 / 容器独立模式 / IPv6 / 降级兼容回归（U1~U12） ----------
# U1: detect_os 识别所有主流包管理器与无包管理器场景，无 systemd/OpenRC 时自动退回 standalone 不退出
eval "$original_detect_os"
for _pm in apt-get apk dnf yum pacman zypper opkg xbps-install; do
    _u1_dir="$tmp/u1_${_pm}"
    mkdir -p "$_u1_dir"
    printf '#!/bin/sh\nexit 0\n' > "$_u1_dir/$_pm"
    chmod +x "$_u1_dir/$_pm"
    (
        unset -f apt-get apk dnf yum pacman zypper opkg xbps-install systemctl rc-service 2>/dev/null || true
        PATH="$_u1_dir"
        detect_os >/dev/null 2>&1 || exit 1
        [ "$PKG_MGR" = "$_pm" ] || exit 2
        [ -n "$INIT_SYSTEM" ] || exit 3
    ) || fail "U1 detect_os failed for pkg mgr: $_pm"
done
(
    unset -f apt-get apk dnf yum pacman zypper opkg xbps-install systemctl rc-service 2>/dev/null || true
    PATH="$tmp/emptybin"
    detect_os >/dev/null 2>&1 || exit 1
    [ "$PKG_MGR" = "none" ] || exit 2
    [ "$INIT_SYSTEM" = "standalone" ] || exit 3
) || fail 'U1 detect_os failed in minimal/no-pkgmgr/no-init environment'
detect_os() { :; }

# U2: 64MB 低内存模式：线程数限制 + realm-slim 内置 SHA256 + 优先下载 realm-slim + 版本不符绝不覆盖原文件
MEM_TOTAL_MB=64; LOW_MEM_MODE=1
[ "$(detect_tokio_threads)" = "1" ] || fail 'U2 64MB should set TOKIO_WORKER_THREADS=1'
MEM_TOTAL_MB=256; LOW_MEM_MODE=0
[ "$(detect_tokio_threads)" = "2" ] || fail 'U2 256MB should set TOKIO_WORKER_THREADS=2'
MEM_TOTAL_MB=1024; LOW_MEM_MODE=0
[ -z "$(detect_tokio_threads)" ] || fail 'U2 1024MB should leave TOKIO_WORKER_THREADS empty'
for _arch in x86_64-unknown-linux-musl aarch64-unknown-linux-musl armv7-unknown-linux-musleabihf arm-unknown-linux-musleabihf mips-unknown-linux-musl mipsel-unknown-linux-musl; do
    [[ "$(realm_slim_pinned_sha256 "$_arch")" =~ ^[0-9a-f]{64}$ ]] || fail "U2 invalid slim sha256 for $_arch"
done
# 模拟 64MB 低内存机直接调 install_realm_bin：下载 realm-slim 并正确提取安装
MEM_TOTAL_MB=64; LOW_MEM_MODE=1
printf '#!/bin/sh\necho old-bin\n' > "$BIN_PATH"; chmod +x "$BIN_PATH"
get_realm_version() { echo "v2.9.6"; }
u2_prefix=""
download_realm() {
    local dest="$3"
    u2_prefix="${5:-realm}"
    mkdir -p "$tmp/u2-slim-pkg"
    printf '#!/bin/sh\nif [ "${1:-}" = "--version" ]; then echo "Realm 2.9.6"; fi\nexit 0\n' > "$tmp/u2-slim-pkg/realm-slim"
    chmod +x "$tmp/u2-slim-pkg/realm-slim"
    tar -czf "$dest" -C "$tmp/u2-slim-pkg" realm-slim
}
ask_yes() { return 0; }
eval "$original_install_realm_bin"
install_realm_bin >/dev/null 2>&1 || fail 'U2 install_realm_bin slim failed'
[ "$u2_prefix" = "realm-slim" ] || fail "U2 low-mem mode did not request realm-slim (got: $u2_prefix)"
"$BIN_PATH" --version 2>/dev/null | grep -q 'Realm 2.9.6' || fail 'U2 realm-slim binary not installed to BIN_PATH'
# 直接调 install_realm_bin 时版本不符：必须拒绝且原 BIN_PATH 一字未改
get_realm_version() { echo "v9.9.9"; }
if install_realm_bin >/dev/null 2>&1; then fail 'U2 install_realm_bin accepted version mismatch'; fi
"$BIN_PATH" --version 2>/dev/null | grep -q 'Realm 2.9.6' || fail 'U2 install_realm_bin overwrote BIN_PATH before version check'
MEM_TOTAL_MB=0; LOW_MEM_MODE=0
eval "$original_ask_yes"
eval "$original_get_realm_version"
eval "$original_download_realm"
install_realm_bin() { printf '#!/bin/sh\necho new\n' > "$BIN_PATH"; chmod +x "$BIN_PATH"; }

# U3: 多 init 系统生成服务文件（systemd 低内存线程限制 / openrc 用 use net / standalone 真实启停生命周期）
eval "$original_write_service"
systemctl() { return 0; }
rc-update() { return 0; }
INIT_SYSTEM="systemd"; MEM_TOTAL_MB=64; LOW_MEM_MODE=1
write_service >/dev/null 2>&1 || fail 'U3 systemd write_service failed'
grep -q 'TOKIO_WORKER_THREADS=1' "$SYSTEMD_UNIT" || fail 'U3 systemd unit missing TOKIO_WORKER_THREADS=1 in low-mem mode'
INIT_SYSTEM="openrc"; MEM_TOTAL_MB=64; LOW_MEM_MODE=1
write_service >/dev/null 2>&1 || fail 'U3 openrc write_service failed'
grep -q 'use net' "$OPENRC_INIT" || fail 'U3 openrc init should use "use net" for container compatibility'
if grep -q 'need net' "$OPENRC_INIT"; then fail 'U3 openrc init still has fragile "need net"'; fi
grep -q 'TOKIO_WORKER_THREADS=1' "$OPENRC_INIT" || fail 'U3 openrc init missing TOKIO_WORKER_THREADS=1'
# standalone 真实启停测试：不 mock service_restart/stop/is_active，跑真实 realm-ctl.sh 托管后台进程
INIT_SYSTEM="standalone"; MEM_TOTAL_MB=64; LOW_MEM_MODE=1
STANDALONE_CTL="$CONF_DIR/realm-ctl.sh"
printf '#!/bin/sh\ntrap "exit 0" TERM INT\nsleep 30 &\nwait\n' > "$BIN_PATH"; chmod +x "$BIN_PATH"
eval "$original_service_restart"
eval "$original_service_stop"
eval "$original_service_is_active"
standalone_enable_boot() { return 0; }
write_service >/dev/null 2>&1 || fail 'U3 standalone write_service failed'
[ -x "$STANDALONE_CTL" ] || fail 'U3 standalone realm-ctl.sh not executable'
service_restart >/dev/null 2>&1 || fail 'U3 standalone start failed'
service_is_active || fail 'U3 standalone process not active after start'
service_stop >/dev/null 2>&1 || fail 'U3 standalone stop failed'
if service_is_active; then fail 'U3 standalone process still active after stop'; fi
# 恢复测试 mock
MEM_TOTAL_MB=0; LOW_MEM_MODE=0; INIT_SYSTEM="systemd"; STANDALONE_CTL=""
printf '#!/bin/sh\nexit 0\n' > "$BIN_PATH"; chmod +x "$BIN_PATH"
service_restart() { restart_calls=$((restart_calls + 1)); return 0; }
service_stop() { stop_calls=$((stop_calls + 1)); return 0; }
service_is_active() { return 0; }
write_service() { :; }

# U4: do_restart 多规则只重启一次（不按规则数循环重启触发 systemd StartLimitBurst）
printf '# 格式：监听端口|目标地址|目标端口|备注\n10000|1.2.3.4|443|r1\n10001|1.2.3.4|443|r2\n10003|1.2.3.4|443|r3\n10004|1.2.3.4|443|r4\n10005|1.2.3.4|443|r5\n10006|1.2.3.4|443|r6\n' > "$RULES_FILE"
restart_calls=0
do_restart >/dev/null 2>&1 || fail 'U4 do_restart with 6 rules failed'
[ "$restart_calls" -eq 1 ] || fail "U4 do_restart restarted $restart_calls times for 6 rules (expected 1)"
printf '# 格式：监听端口|目标地址|目标端口|备注\n10000|1.2.3.4|443|first\n' > "$RULES_FILE"

# U5: gen_config 自动适配 IPv6 双栈与纯 IPv4
_orig_ipv6="$(declare -f detect_ipv6_support)"
detect_ipv6_support() { return 0; }
gen_config || fail 'U5 gen_config ipv6 failed'
grep -q '"ipv6_only": false' "$CONF_FILE" || fail 'U5 dual-stack config missing ipv6_only: false'
grep -q '"listen": "\[::\]:10000"' "$CONF_FILE" || fail 'U5 dual-stack config missing [::]:10000'
detect_ipv6_support() { return 1; }
gen_config || fail 'U5 gen_config ipv4 failed'
grep -q '"listen": "0.0.0.0:10000"' "$CONF_FILE" || fail 'U5 ipv4-only config missing 0.0.0.0:10000'
eval "$_orig_ipv6"
unset _orig_ipv6

# U6: OpenVZ 缺 xt_comment 时 iptables 自动降级无备注规则；无任何防火墙工具时返回 0；nftables 正常放行/回收
eval "$original_open_firewall"
eval "$original_close_firewall"
ufw() { return 1; }
firewall-cmd() { return 1; }
save_firewall() { return 0; }
u6_log="$tmp/u6_ipt.log"
: > "$u6_log"
iptables() {
    printf '%s\n' "$*" >> "$u6_log"
    local a
    for a in "$@"; do
        [ "$a" = "--comment" ] && return 1
    done
    if [ "${1:-}" = -w ]; then shift 2; fi
    case "$1" in
        -C) return 1 ;;
        -I|-D) return 0 ;;
        *) return 0 ;;
    esac
}
: > "$FIREWALL_FILE"
open_firewall 10000 >/dev/null 2>&1 || fail 'U6 open_firewall failed when kernel lacks xt_comment'
grep -q -- '-I INPUT -p tcp --dport 10000 -j ACCEPT' "$u6_log" || fail 'U6 iptables did not fall back without --comment'
unset -f ufw firewall-cmd iptables
# 无任何防火墙工具时（精简 64MB 小鸡）：返回 0 不报错
(
    PATH="$tmp/emptybin"
    open_firewall 10000 >/dev/null 2>&1
) || fail 'U6 open_firewall failed when no local firewall tool exists'
# nftables 放行与回收（PATH 保留基础命令但不含 ufw/firewall-cmd/iptables）
u6_minbin="$tmp/u6_minbin"
mkdir -p "$u6_minbin"
for _cmd in mkdir grep awk mktemp mv rm; do
    _p="$(command -v "$_cmd" 2>/dev/null || true)"
    [ -n "$_p" ] && ln -sf "$_p" "$u6_minbin/$_cmd"
done
u6_nft_log="$tmp/u6_nft.log"
: > "$u6_nft_log"
nft() {
    printf '%s\n' "$*" >> "$u6_nft_log"
    case "${1:-}" in
        list)
            if [ "${2:-}" = "ruleset" ]; then
                printf 'table inet filter {\n}\n'
            else
                printf 'table inet zhuanfa {\n  chain input {\n  }\n}\n'
            fi
            return 0
            ;;
        -a)
            printf '  tcp dport 10000 accept # handle 11\n  udp dport 10000 accept # handle 12\n'
            return 0
            ;;
        add|delete) return 0 ;;
    esac
}
(
    PATH="$u6_minbin"
    : > "$FIREWALL_FILE"
    open_firewall 10000 >/dev/null 2>&1 || exit 1
    grep -qxF '10000|nft|tcp' "$FIREWALL_FILE" || exit 2
    grep -qxF '10000|nft|udp' "$FIREWALL_FILE" || exit 3
    close_firewall 10000 >/dev/null 2>&1 || exit 4
    if grep -q '^10000|' "$FIREWALL_FILE"; then exit 5; fi
) || fail "U6 nftables open/close failed (rc=$?)"
unset -f nft

# U7: 无 ss 或 ss 失败时，port_is_listening 与 port_holder 自动降级到 netstat
u7_bin="$tmp/u7_netstat"
mkdir -p "$u7_bin"
for _cmd in awk grep printf; do
    _p="$(command -v "$_cmd" 2>/dev/null || true)"
    [ -n "$_p" ] && ln -sf "$_p" "$u7_bin/$_cmd"
done
cat > "$u7_bin/netstat" <<'EOF'
#!/bin/sh
printf 'tcp        0      0 0.0.0.0:10000           0.0.0.0:*               LISTEN      123/realm\n'
EOF
chmod +x "$u7_bin/netstat"
(
    unset -f ss 2>/dev/null || true
    PATH="$u7_bin"
    port_is_listening 10000 || exit 1
    [ -n "$(port_holder 10000)" ] || exit 2
) || fail "U7 netstat fallback failed (rc=$?)"

# U8: 缺 curl 时 download_realm 自动降级到 wget
u8_bin="$tmp/u8_wget"
mkdir -p "$u8_bin"
for _cmd in tar gzip grep awk sha256sum shasum openssl tail head cp rm; do
    _p="$(command -v "$_cmd" 2>/dev/null || true)"
    [ -n "$_p" ] && ln -sf "$_p" "$u8_bin/$_cmd"
done
cat > "$u8_bin/wget" <<EOF
#!/bin/sh
out=""
while [ \$# -gt 0 ]; do
    if [ "\$1" = "-O" ]; then out="\$2"; shift 2; continue; fi
    shift
done
cp "$tmp/f9-good.tar.gz" "\$out"
EOF
chmod +x "$u8_bin/wget"
(
    PATH="$u8_bin"
    download_realm v2.9.6 x86_64-unknown-linux-musl "$tmp/u8-dl.tar.gz" "$f9_good_sha" >/dev/null 2>&1
) || fail 'U8 download_realm wget fallback failed'

# U9: write_hop_script 含 OpenVZ 无 addrtype 降级逻辑
printf '10000|20000|50000\n' > "$HOP_FILE"
write_hop_script || fail 'U9 write_hop_script failed'
grep -q -- '-I PREROUTING 1 -p udp -j ZHUANFA_HOP' "$HOP_SCRIPT" || fail 'U9 hop.sh missing non-addrtype fallback'

# U10: README.md 一键运行命令必须通过 POSIX sh -n 语法校验，且单行字节数 < 1020（防 BusyBox/Alpine ash 截断）
u10_cmd="$(awk '/^```bash/{f=1;next}/^```/{f=0}f' ./README.md)"
[ -n "$u10_cmd" ] || fail 'U10 README.md one-liner missing'
[ "$(printf '%s\n' "$u10_cmd" | wc -l)" -eq 1 ] || fail 'U10 README.md one-liner must be a single line'
u10_bytes="$(printf '%s' "$u10_cmd" | LC_ALL=C wc -c)"
[ "$u10_bytes" -le 1020 ] || fail "U10 README.md one-liner too long (${u10_bytes} bytes > 1020, BusyBox ash truncates)"
printf '%s\n' "$u10_cmd" | sh -n || fail 'U10 README.md one-liner failed sh -n'
# 同时校验 boot.sh 语法与首行 shebang，以及一键命令 → boot.sh 端到端下载/回退流程
[ -s ./boot.sh ] || fail 'U10 boot.sh missing'
head -n 1 ./boot.sh | grep -qx '#!/bin/sh' || fail 'U10 boot.sh shebang must be #!/bin/sh'
sh -n ./boot.sh || fail 'U10 boot.sh failed sh -n'
u10_bin="$tmp/u10-bin"
mkdir -p "$u10_bin"
cat > "$u10_bin/curl" <<EOF
#!/bin/sh
out=""
url=""
while [ \$# -gt 0 ]; do
    case "\$1" in
        -o) out="\$2"; shift 2 ;;
        -m|--connect-timeout|--max-time) shift 2 ;;
        -*) shift ;;
        *) url="\$1"; shift ;;
    esac
done
case "\$url" in
    https://raw.githubusercontent.com/*/boot.sh)
        # 模拟主源返回 200 HTML 误报页，验证会自动切到下一个镜像
        printf '<html>blocked</html>\n' > "\$out"
        exit 0
        ;;
    https://gh-proxy.com/*/boot.sh)
        printf '#!/bin/sh\necho U10_BOOT_OK\n' > "\$out"
        exit 0
        ;;
    *) exit 22 ;;
esac
EOF
chmod +x "$u10_bin/curl"
u10_out="$(PATH="$u10_bin:$PATH" sh -c "$u10_cmd" 2>&1)" || fail "U10 one-liner execution failed: $u10_out"
[ "$u10_out" = "U10_BOOT_OK" ] || fail "U10 unexpected one-liner output: $u10_out"
# 验证 boot.sh 自身也能正确拉取并校验 install.sh（跳过 HTML 误报页，成功切镜像）
cat > "$u10_bin/curl" <<EOF
#!/bin/sh
out=""
url=""
while [ \$# -gt 0 ]; do
    case "\$1" in
        -o) out="\$2"; shift 2 ;;
        -m|--connect-timeout|--max-time) shift 2 ;;
        -*) shift ;;
        *) url="\$1"; shift ;;
    esac
done
case "\$url" in
    https://raw.githubusercontent.com/*/install.sh)
        printf '<html>blocked</html>\n' > "\$out"
        exit 0
        ;;
    https://gh-proxy.com/*/install.sh)
        printf '#!/bin/bash\necho U10_INSTALL_OK\n' > "\$out"
        exit 0
        ;;
    *) exit 22 ;;
esac
EOF
chmod +x "$u10_bin/curl"
u10_boot_out="$(PATH="$u10_bin:$PATH" sh ./boot.sh 2>&1)" || fail "U10 boot.sh execution failed: $u10_boot_out"
[ "$u10_boot_out" = "U10_INSTALL_OK" ] || fail "U10 unexpected boot.sh output: $u10_boot_out"
# 模拟精简 Alpine（无 curl，只有 wget + apk）：先验证 wget-only 路径，再验证 wget 失败后自动 apk 装 curl 再重试
u10_alp="$tmp/u10-alpine"
mkdir -p "$u10_alp"
for _cmd in sh mktemp rm head grep id cat chmod; do
    _p="$(command -v "$_cmd" 2>/dev/null || true)"
    [ -n "$_p" ] && ln -sf "$_p" "$u10_alp/$_cmd"
done
cat > "$u10_alp/wget" <<'EOF'
#!/bin/sh
out=""
url=""
while [ $# -gt 0 ]; do
    case "$1" in
        -qO|-O) out="$2"; shift 2 ;;
        -T) shift 2 ;;
        -*) shift ;;
        *) url="$1"; shift ;;
    esac
done
case "$url" in
    https://raw.githubusercontent.com/*/boot.sh)
        printf '#!/bin/sh\necho U10_WGET_OK\n' > "$out"
        exit 0
        ;;
    *) exit 1 ;;
esac
EOF
chmod +x "$u10_alp/wget"
u10_wget_out="$(PATH="$u10_alp" sh -c "$u10_cmd" 2>&1)" || fail "U10 wget-only one-liner failed: $u10_wget_out"
[ "$u10_wget_out" = "U10_WGET_OK" ] || fail "U10 unexpected wget-only output: $u10_wget_out"
# 再模拟 wget 无法走 HTTPS（缺 ca-certificates/ssl_client），验证自动调 apk 装 curl 后重试成功
printf '#!/bin/sh\nexit 1\n' > "$u10_alp/wget"
cat > "$u10_alp/apk" <<EOF
#!/bin/sh
cat > "$u10_alp/curl" <<'CUREOF'
#!/bin/sh
out=""
while [ \$# -gt 0 ]; do
    case "\$1" in
        -o) out="\$2"; shift 2 ;;
        -m) shift 2 ;;
        *) shift ;;
    esac
done
printf '#!/bin/sh\necho U10_APK_RECOVERY_OK\n' > "\$out"
exit 0
CUREOF
chmod +x "$u10_alp/curl"
exit 0
EOF
chmod +x "$u10_alp/apk"
u10_apk_out="$(PATH="$u10_alp" sh -c "$u10_cmd" 2>&1)" || fail "U10 apk fallback one-liner failed: $u10_apk_out"
[ "$u10_apk_out" = "U10_APK_RECOVERY_OK" ] || fail "U10 unexpected apk fallback output: $u10_apk_out"

# F38 README checks removed 2026-11-29: user deleted the non-interactive + Hysteria2
# sections from README.md, so these content checks no longer apply. The P1 hint
# behavior (quoted-string ports) is still covered by the P1 test above (add_rule output).
printf 'PASS: validation, rules, rollback, EOF, port ownership, firewall, hop rollback, discrete hop ports, shortcut, upgrade recovery, hop batch1 (F1 F2 F3 F4 F7 F10 F11 F23 F24 F25 F26 F27 F28), install batch2 (F5 F8 F12 F13 F18 F19 F20 F29 F30 F31 F33 F34 F35 F36 F37 F39), firewall batch3 (F6 F14 F15 F16 F17 F21 F32 F9 P1), prompts (F40), universal/64MB/multi-OS (U1-U10)\n' 
