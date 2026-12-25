#!/bin/sh
# BusyBox ash + jq; isolate all device state and replace only external services.
set -e
src=${1:-opt}
w=$(mktemp -d)
trap 'rm -rf "$w"' EXIT
sed '/^\. /d' "$src/bin/libs/aggregator" > "$w/lib"
. "$w/lib"
AGG_STATE_FILE=$w/state AGG_POOL_FILE=$w/pool AGG_MANUAL_FILE=$w/saved
AGG_LOCK=$w/lock AGG_ABORT_FILE=$w/abort KVAS_CONF_FILE=$w/conf VLESS_CONFIG_FILE=$w/xray
echo INFACE_CLI=Proxy21 > "$KVAS_CONF_FILE"
echo original > "$VLESS_CONFIG_FILE"
tg_notify(){ :; }; _agg_dns_heal(){ :; }; _agg_cron_heal(){ :; }
agg_wan_ok(){ return 0; }; agg_tunnel_return(){ :; }; agg_sb_round(){ :; }
sleep(){ :; }; agg_xray_restart_quiet(){ echo restart >> "$w/rest"; }
agg_isolated_test(){ echo "$1" >> "$w/tested"; [ "$1" = "$live" ]; }
vless_link_parse(){ echo "$1" > "$2"; }
_agg_probe_run(){ return "${probe:-0}"; }; agg_probe(){ _agg_probe_run; }
agg_status_json | jq -e '.total==0 and .mode=="off"' >/dev/null
for i in 1 2 3 4 5 6 7; do echo "vless://user@host$i:443"; done > "$AGG_POOL_FILE"
live=$(agg_pool_get 2)
rev=$(agg_revision)
# Run the job in a separate shell as the real CGI does (agg_locked owns EXIT).
job(){ (mkdir "$AGG_LOCK.pending"; agg_select_job 123 "$@"; test ! -d "$AGG_LOCK.pending"); }
expect(){ test "$(cat "$AGG_LOCK.job")" = "123 $1"; test "$(agg_active_idx)" = "$2"; test "$(agg_mode)" = "$3"; }
job agg_set 2 "$rev"; expect ok 2 manual
test "$(cat "$VLESS_CONFIG_FILE")" = "$live"
test "$(cat "$AGG_MANUAL_FILE")" = original
agg_status_json | jq -e '.mode=="manual" and .links[1].active==1' >/dev/null
job agg_set 1 "$rev"; expect unreachable 2 manual
echo 'vless://user@host8:443' >> "$AGG_POOL_FILE"
job agg_set 3 "$rev"; expect changed 2 manual
job agg_auto; expect ok 2 auto
test "$(wc -l < "$w/rest")" = 1
echo 'PASS manual selection, failed candidate, stale list, Auto without restart'
job agg_set 2; expect ok 2 manual
live=$(agg_pool_get 3)
(agg_tunnel_capture(){ return 1; }; job agg_set 3; expect bind 2 manual)
test "$(cat "$VLESS_CONFIG_FILE")" = "$(agg_pool_get 2)"
agg_set STANDBY 3
probe=2; _agg_fastprobe_body; test "$(agg_get FAIL_2)" = 0
probe=1; _agg_fastprobe_body; test "$(agg_get FAIL_2)" = 1
test "$(agg_mode)" = manual
agg_probe(){ return 1; }; probe=0
_agg_fastprobe_body
test "$(agg_active_idx)" = 3 && test "$(agg_mode)" = auto || exit 1
test "$(cat "$VLESS_CONFIG_FILE")" = "$live"
echo 'PASS bind rollback, WAN outage, two failed probes, automatic standby'
agg_set ACTIVE 0; agg_set CHECKIDX 1
live=$(agg_pool_get 7)
_agg_fastprobe_body; test "$(agg_active_idx)" = 0
test "$(agg_get CHECKIDX)" = 6
_agg_fastprobe_body; test "$(agg_active_idx)" = 7
for i in 1 2 3 4 5 6; do agg_set "DEAD_$i" 1; done
agg_scan 1
test "$(agg_active_idx)" = 7
echo 'PASS rotating recovery and skipping dead entries'
