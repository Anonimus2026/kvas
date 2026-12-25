#!/bin/sh
# Run from the repository root with busybox ash. No network or router required.
set -e
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
sed '/^\. /d' "${1:-opt}/bin/libs/aggregator" > "$work/lib"
. "$work/lib"
AGG_STATE_FILE=$work/state AGG_POOL_FILE=$work/pool AGG_LOCK=$work/lock
base='vless://11111111-1111-4111-8111-111111111111@example.org:443?'
enc='encryption=mlkem768x25519plus.random.0rtt.test'
fm='fm=%7B%22tcp%22%3A%5B%5D%7D'
link="${base}${enc}&${fm}&flow=xtls-rprx-vision&security=none&type=tcp"
plain="${base}encryption=none&fm=&type=tcp#label&fm=ignored"
printf '%s\n' "$link" "$plain" > "$AGG_POOL_FILE"
printf 'ACTIVE=0\nDEAD_1=123\nFAIL_1=2\n' > "$AGG_STATE_FILE"
agg_wan_ok(){ return 0; }
agg_link_tcp(){ echo tcp >> "$work/calls"; return 1; }
agg_sb_deep(){ echo deep >> "$work/calls"; test "$1" = "$link" || return 1; return "${deep_rc:-0}"; }
_agg_sweep_recover(){ :; }
_agg_cmd_check_all
test "$(agg_get DEAD_1)" = 0
test "$(agg_get FAIL_1)" = 0
test "$(agg_get ALIVE_1)" -gt 0
test "$(agg_get DEAD_2)" -gt 0
test "$(cat "$work/calls")" = "$(printf 'deep\ntcp')"
agg_sb_round
test "$(agg_get STANDBY)" = 1
(
    AGG_SB_DEEP=0 AGG_SB_TESTS_MAX=1
    agg_set STANDBY 0
    agg_sb_round
    test "$(agg_get STANDBY)" = 0
    test "$(tail -n 1 "$work/calls")" = tcp
)
for link in "${base}${enc}" "${base}security=none&${fm}"; do
    agg_isolated_test "$link"
done
for deep_rc in 1 2; do
    rc=0; agg_isolated_test "$link" || rc=$?
    test "$rc" = "$deep_rc"
done
echo 'PASS sweep, standby, ML-KEM, FinalMask and Xray failure handling'
