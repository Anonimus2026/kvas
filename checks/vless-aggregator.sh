#!/bin/sh
# From the repository root: XRAY=/path/to/xray busybox ash checks/vless-aggregator.sh
# Run with Entware-style jq --without-oniguruma first in PATH as well as full jq.
# Set XRAY_LEGACY to also exercise the pre-flat vnext schema.
set -e
src=${1:-opt}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
sed -n '/^_vless_query()/,/^set_cursor_to_line_above()/p' "$src/bin/libs/vless" | sed '$d' > "$work/lib"
sed '/^\. /d' "$src/bin/libs/aggregator" >> "$work/lib"
sed -n '/^proxy_probe_port()/,/^}/p; /^test_proxy_connection()/,/^}/p; /^_cv_fail_count()/,/^}/p; /^test_connection()/,/^}/p' "$src/bin/main/check_vpn" >> "$work/lib"
. "$work/lib"
test -x "$XRAY"
PROXY_LOCAL_IP=127.0.0.1 PROXY_VLESS_PORT=1097 VLESS_CONFIG_FILE=$work/test.json
AGG_STATE_FILE=$work/state AGG_POOL_FILE=$work/pool AGG_LOCK=$work/lock
base='vless://11111111-1111-4111-8111-111111111111@example.org:443?'
enc=mlkem768x25519plus.native.0rtt.AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
fm='%7B%22tcp%22%3A%5B%7B%22type%22%3A%22header-custom%22%2C%22settings%22%3A%7B%22clients%22%3A%5B%5B%7B%22type%22%3A%22str%22%2C%22packet%22%3A%22a%3Db%26c%22%7D%5D%5D%7D%7D%5D%7D'
check(){ jq -e ".outbounds[0] | $1" "$VLESS_CONFIG_FILE" >/dev/null; }
profile="${base}encryption=$enc&security=none&fm=$fm#test"
vless_link_parse "$profile"
check ".settings.encryption==\"$enc\" and .streamSettings.finalmask.tcp[0].settings.clients[0][0].packet==\"a=b&c\" and (.streamSettings|has(\"tlsSettings\")|not)"
vless_link_parse "$profile" "$work/probe.json" "$AGG_SB_DEEP_PORT"
jq -e --slurpfile main "$VLESS_CONFIG_FILE" --arg port "$AGG_SB_DEEP_PORT" \
    '.inbounds[0].port==$port and .outbounds==$main[0].outbounds' "$work/probe.json" >/dev/null
vless_link_parse "${base}security=tls&fm=header-custom&type=tcp&alpn=h2%2Chttp%2F1.1" "$VLESS_CONFIG_FILE" 10977
check '.settings.encryption=="none" and .streamSettings.finalmask.tcp[0].type=="header-custom" and .streamSettings.tlsSettings.alpn[1]=="http/1.1"'
jq -e '.inbounds[0].port=="10977"' "$VLESS_CONFIG_FILE" >/dev/null
vless_link_parse "${base}security=reality&pbk=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA&sid=1234&sni=example.org&type=xhttp&extra=%7B%22xPaddingBytes%22%3A%22100-200%22%7D&path=%2Fx%3Fa%3D1%26b%3D2"
check '.streamSettings.xhttpSettings.path=="/x?a=1&b=2" and .streamSettings.xhttpSettings.xPaddingBytes=="100-200" and (.settings|has("flow")|not)'
vless_link_parse "${base%@*}@[2001:db8::1]:443?security=tls&alpn=%20h2%20,%09http%2F1.1&security=none"
check '.settings.address=="2001:db8::1" and .settings.port==443 and .streamSettings.tlsSettings.alpn==["h2","http/1.1"]'
cp "$VLESS_CONFIG_FILE" "$work/prev"
for endpoint in 'example.org' ':443' 'a@b:443' 'a:65536' 'a:0' 'a:xyz' '[::1:443'; do
    if vless_link_parse "${base%@*}@$endpoint?security=none" 2>/dev/null; then exit 1; fi
    cmp "$work/prev" "$VLESS_CONFIG_FILE"
done
for bad in 'security=tls&fm=%7B' 'encryption=mlkem768x25519plus' 'security=none&encryption=mlkem768x25519plus.native.0rtt.bad' 'security=reality'; do
    if vless_link_parse "$base$bad" 2>/dev/null; then echo "accepted malformed parameters: $bad"; exit 1; fi
    cmp "$work/prev" "$VLESS_CONFIG_FILE"
done
if [ -n "${XRAY_LEGACY:-}" ]; then
    XRAY=$XRAY_LEGACY vless_link_parse "${base}security=tls&type=ws&path=%2Fws"
    check '.settings.vnext[0].users[0].encryption=="none" and .streamSettings.wsSettings.path=="/ws"'
fi
echo 'PASS VLESS + Xray validation'
one=${base}security=tls#one; two=${base}security=tls#two; three=${base}security=tls#three
printf '%s\n' "$one" "$two" "$three" > "$AGG_POOL_FILE"
printf 'ENABLED=1\nACTIVE=2\nALIVE_1=%s\nDEAD_3=1\nSTANDBY=1\n' "$(date +%s)" > "$AGG_STATE_FILE"
agg_wan_ok(){ return 0; }
agg_isolated_test(){ echo "$1" >> "$work/tests"; return "${result:-0}"; }
tg_notify(){ :; }
agg_sub_select
test "$(cat "$work/tests")" = "$three"
test "$(agg_get SUBALIVE)" = 3
test "$(agg_get DEAD_3)" = 0
agg_set ALIVE_3 0; result=1
agg_sub_select
test "$(agg_pool_count)" = 3
test "$(agg_get FAIL_3)" = 1
AGG_MANUAL_FILE=$work/manual KVAS_CONF_FILE=/dev/null
agg_status_json | jq -e '.active==2 and .total==3 and .links[1].active==1 and .fails=={"3":1} and .links[0].alive>0 and .dead==[]' >/dev/null
printf '%s other %s\n' "$(date +%s)" "$$" > "$AGG_LOCK"
if agg_locked touch "$work/conflict"; then exit 1; fi
test ! -e "$work/conflict"
rm -f "$AGG_LOCK"
(agg_locked touch "$work/acquired")
test -e "$work/acquired" && test ! -e "$AGG_LOCK" || exit 1
agg_sub_url(){ echo https://example.invalid/test; }
curl(){ for file do :; done; printf '%s\n' "$three" "$two" "$two" | base64 > "$file"; }
agg_sub_fetch force
test "$(agg_pool_count)" = 3
test "$(agg_pool_get "$(agg_active_idx)")" = "$two"
test "$(agg_get STANDBY)" = 3
test "$(agg_get FAIL_1)" = 1
_agg_cmd_del 3
test "$(agg_active_idx)" = 2
_agg_cmd_del 1
test "$(agg_active_idx)" = 1
test "$(agg_pool_get 1)" = "$two"
: > "$work/tests"
if agg_scan 1 all; then exit 1; fi
test "$(wc -l < "$work/tests")" = 1
agg_set DEAD_1 1; _agg_active_ok 1
test "$(agg_get DEAD_1)" = 0
echo 'PASS status, lock, subscription, rotation and index remap'
agg_xray_restart_quiet(){ echo restart >> "$work/rest"; }
sleep(){ :; }
_agg_probe_run(){ return 1; }
cp "$VLESS_CONFIG_FILE" "$work/prev"
if agg_apply_link 1 "$two"; then exit 1; fi
cmp "$work/prev" "$VLESS_CONFIG_FILE"
test "$(wc -l < "$work/rest")" = 2
echo 'PASS rollback on failed live probe'
test "$(proxy_probe_port Proxy21)" = 1097
CLI_INTERFACE=Proxy21 ENTWARE_INTERFACE=t2s21
_cv_fail_reset(){ touch "$work/reset"; }
restart_vpn_connection(){ touch "$work/bounce"; }
_cv_fail_count(){ return 0; }
_tg_probe_state(){ echo ok; }
curl(){ return 1; }
sed -n '/^test_connection()/,/^}/p' "$src/bin/main/check_vpn" | sed '/# Telegram/,$d' > "$work/cv"
echo '}' >> "$work/cv"
. "$work/cv"
test_connection
test -e "$work/reset" && test ! -e "$work/bounce" || exit 1
echo 'PASS Proxy21 watchdog coordination'
