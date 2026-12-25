#!/bin/sh
# time busybox ash checks/bench.sh opt
set -e
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
sed '/^\. /d' "$1/bin/libs/aggregator" > "$work/lib"
. "$work/lib"
AGG_POOL_FILE=$work/pool AGG_STATE_FILE=$work/state AGG_LOCK=$work/lock KVAS_CONF_FILE=/dev/null AGG_MANUAL_FILE=$work/manual
awk 'BEGIN{for(i=1;i<=156;i++) print "vless://user@host" i ".example.org:443?security=tls"}' > "$AGG_POOL_FILE"
printf 'ENABLED=1\nACTIVE=2\nDEAD_1=1\nFAIL_1=2\nFAIL_3=1\nDEAD_4=1\nALIVE_2=%s\nALIVE_5=1\n' "$(date +%s)" > "$AGG_STATE_FILE"
agg_status_json > "$work/output"
jq -e '.total==156 and .links[1].active==1 and .links[1].alive>0 and .links[4].alive==0 and .dead==[1,4] and .fails=={"1":2,"3":1} and .links[155].host=="host156.example.org"' "$work/output"
