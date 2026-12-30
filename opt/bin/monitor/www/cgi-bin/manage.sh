#!/bin/sh
# Management API for KVAS Web UI v2
# Actions: auth, hosts, vpn, failover, upgrade, backup, restore, update, kvas_list

PATH=/opt/sbin:/opt/bin:/opt/usr/bin:/usr/sbin:/usr/bin:/sbin:/bin
export PATH

PASS_FILE=/opt/kvas_web_pass
TOKEN_DIR=/tmp/kvas_web_tokens
KVAS_BIN=/opt/apps/kvas/bin/kvas
FAILOVER_CONF=/opt/etc/kvas.failover.conf
KVAS_LIST=/opt/etc/kvas.list
TAGS_FILE=/opt/etc/tags.list
KVAS_CONF_FILE=/opt/etc/kvas.conf
PARENTAL_LIST=/opt/etc/adblock/block.list
PARENTAL_PAGE=/opt/apps/kvas/bin/monitor/www/blocked.html
# Telegram-уведомления (P.8)
if ! . /opt/apps/kvas/bin/libs/tgq 2>/dev/null; then
	tg_notify(){ :; }
	tg_check_kvas_update(){ echo "up_to_date"; }
	tg_conf_get(){ :; }
fi
tg_upsert() {
	if grep -q "^$1=" "$KVAS_CONF_FILE" 2>/dev/null; then
		sed -i "s|^$1=.*|$1=$2|" "$KVAS_CONF_FILE"
	else
		printf '%s=%s\n' "$1" "$2" >> "$KVAS_CONF_FILE"
	fi
}

json_str() { printf '%s' "$1" | tr -d '\000-\010\013\015-\037\177' | sed 's/\\/\\\\/g; s/"/\\"/g' | awk 'BEGIN{ORS=""} {if(NR>1) printf "\\n"; print}'; }
json_error() {
	[ "${KVAS_DOWNLOAD:-}" != 1 ] || printf 'HTTP/1.0 400 Bad Request\r\nContent-Type: application/json\r\nCache-Control: no-store\r\n\r\n'
	printf '{"error":"%s"}\n' "$(json_str "$1")"; exit 0
}
json_ok()    { printf '{"ok":true,"msg":"%s"}\n' "$(json_str "$1")"; exit 0; }

start_restore() {
	local src="$1"
	[ -d "$src" ] || json_error 'Каталог бэкапа не найден'
	( set -C; : > /tmp/kvas_restore.lock ) 2>/dev/null || { [ -z "$2" ] || rm -rf "$2"; json_error 'Восстановление уже выполняется'; }
	if [ -n "$2" ]; then
		local target="/opt/kvas_backup_restore_$(date +%Y%m%d-%H%M%S)_$$"
		mv "$src" "$target" || { rm -rf "$2"; rm -f /tmp/kvas_restore.lock; json_error 'Не удалось сохранить каталог бэкапа'; }
		rm -rf "$2"; src=$target; touch "$src"
	fi
	rm -f /tmp/kvas_restore.rc /tmp/kvas_restore.log
	(
		"$KVAS_BIN" restore "$src" > /tmp/kvas_restore.log 2>&1
		echo "$?" > /tmp/kvas_restore.rc
		rm -f /tmp/kvas_restore.lock
	) </dev/null >/dev/null 2>&1 &
	printf '{"ok":true,"pending":true,"task":"restore","msg":"Восстановление из бэкапа..."}\n'
}

urldecode() { echo "$1" | sed 's/+/ /g; s/%\([0-9A-Fa-f][0-9A-Fa-f]\)/\\x\1/g' | xargs -0 printf; }

# POST передаёт исходную ссылку целиком, включая длинные encryption и fm.
# Старые страницы по-прежнему отправляют URL-кодированное поле link.
vless_input() {
	if [ "$REQUEST_METHOD" = POST ]; then
		[ -s "$KVAS_POST_BODY" ] || return 1
		cat "$KVAS_POST_BODY"
	else
		case "&$QUERY_STRING" in
			*'&link='*) local raw=${QUERY_STRING##*link=}; urldecode "${raw%%&*}" ;;
			*) return 1 ;;
		esac
	fi
}

# ---------------- parental helpers ----------------
PARENTAL_TMP=/opt/etc/adblock/temporary.list
PARENTAL_D_DIR=/opt/etc/adblock/parental.d
PARENTAL_ADDR=/opt/etc/dnsmasq.d/kvas-parental.dnsmasq

parental_re() { printf '%s' "$1" | sed 's/[][.*^$\\]/\\&/g'; }

parental_exp_epoch() {
	# домен → эпоха срока (пусто = навсегда)
	[ -f "$PARENTAL_TMP" ] || return 0
	local _e
	_e=$(awk -F'|' -v d="$1" '$1==d{print $2; exit}' "$PARENTAL_TMP" 2>/dev/null)
	[ -z "$_e" ] && return 0
	case "$_e" in
		''|*[!0-9]*) date -d "$_e" +%s 2>/dev/null ;;
		*) echo "$_e" ;;
	esac
}

parental_is_active() {
	local _e
	_e=$(parental_exp_epoch "$1")
	[ -z "$_e" ] && return 0
	[ "$(date +%s)" -lt "$_e" ]
}

parental_active_list() {
	[ -f "$PARENTAL_LIST" ] || return 0
	local _d
	while IFS= read -r _d; do
		[ -z "$_d" ] && continue
		case "$_d" in \#*) continue ;; esac
		parental_is_active "$_d" && echo "$_d"
	done < "$PARENTAL_LIST"
}

parental_regen() {
	# rebuild parental.d (hosts) + address-file (домен и поддомены) из активных
	mkdir -p "$PARENTAL_D_DIR" /opt/etc/dnsmasq.d
	: > "$PARENTAL_D_DIR/parental.list"
	local _pf="${PARENTAL_ADDR}.$$" _d
	: > "$_pf"
	while IFS= read -r _d; do
		[ -z "$_d" ] && continue
		echo "0.0.0.0 ${_d}" >> "$PARENTAL_D_DIR/parental.list"
		echo "address=/${_d}/0.0.0.0" >> "$_pf"
	done <<PARENTAL_EOF
$(parental_active_list)
PARENTAL_EOF
	mv -f "$_pf" "$PARENTAL_ADDR" 2>/dev/null
}

parental_block_exact() {
	touch /opt/etc/adblock/ads.kvas.list
	grep -qxF "0.0.0.0 $1" /opt/etc/adblock/ads.kvas.list || echo "0.0.0.0 $1" >> /opt/etc/adblock/ads.kvas.list
}

parental_unblock_exact() {
	local _re
	_re=$(parental_re "$1")
	[ -f /opt/etc/adblock/ads.kvas.list ] && sed -i "/^0\.0\.0\.0 ${_re}\$/d" /opt/etc/adblock/ads.kvas.list 2>/dev/null
	[ -f /opt/etc/AdGuardHome/kvas.ipset ] && sed -i "\|^${_re}/|d" /opt/etc/AdGuardHome/kvas.ipset 2>/dev/null
	[ -f /opt/etc/dnsmasq.d/kvas.dnsmasq ] && sed -i "/ipset=\/${_re}\//d" /opt/etc/dnsmasq.d/kvas.dnsmasq 2>/dev/null
}

parental_sync_ads() {
	if parental_is_active "$1"; then
		parental_block_exact "$1"
	else
		parental_unblock_exact "$1"
	fi
}

parental_dns_apply() {
	local _r=false _dp
	if ! grep -q "addn-hosts=/opt/etc/adblock/ads.kvas.list" /opt/etc/dnsmasq.conf 2>/dev/null; then
		echo "addn-hosts=/opt/etc/adblock/ads.kvas.list" >> /opt/etc/dnsmasq.conf
		_r=true
	fi
	if ! grep -q "hostsdir=/opt/etc/adblock/parental.d" /opt/etc/dnsmasq.conf 2>/dev/null; then
		echo "hostsdir=/opt/etc/adblock/parental.d" >> /opt/etc/dnsmasq.conf
		_r=true
	fi
	if ! grep -q "^conf-dir=/opt/etc/dnsmasq.d/" /opt/etc/dnsmasq.conf 2>/dev/null; then
		echo "conf-dir=/opt/etc/dnsmasq.d/,*.dnsmasq" >> /opt/etc/dnsmasq.conf
		_r=true
	fi
	if [ "$_r" = "true" ]; then
		/opt/etc/init.d/S56dnsmasq restart >/dev/null 2>&1
	else
		_dp=$(pidof dnsmasq 2>/dev/null)
		[ -n "$_dp" ] && kill -HUP $_dp 2>/dev/null
	fi
}
# ---------------- /parental helpers ----------------

# Brute-force protection (global)
FAIL_COUNT=/tmp/kvas_fail_count
FAIL_TIME=/tmp/kvas_fail_time
MAX_FAILS=5
LOCKOUT=300

check_bruteforce() {
	[ ! -f "$FAIL_COUNT" ] && return 0
	local fails=$(cat "$FAIL_COUNT" 2>/dev/null)
	[ -z "$fails" ] && return 0
	[ "$fails" -lt "$MAX_FAILS" ] 2>/dev/null && return 0
	local last=$(cat "$FAIL_TIME" 2>/dev/null || echo 0)
	local now=$(date +%s 2>/dev/null || echo 0)
	local elapsed=$((now - last))
	if [ "$elapsed" -lt "$LOCKOUT" ]; then
		echo $((LOCKOUT - elapsed))
		return 1
	fi
	rm -f "$FAIL_COUNT" "$FAIL_TIME"
	return 0
}

record_fail() {
	local now=$(date +%s 2>/dev/null || echo 0)
	local fails=$(cat "$FAIL_COUNT" 2>/dev/null || echo 0)
	fails=$((fails + 1))
	echo "$fails" > "$FAIL_COUNT"
	echo "$now" > "$FAIL_TIME"
}

reset_fails() {
	rm -f "$FAIL_COUNT" "$FAIL_TIME"
}



check_token() {
	local t="$1"
	[ -z "$t" ] && json_error "auth required"
	case "$t" in *[!a-zA-Z0-9]*) json_error 'invalid token';; esac
	[ ! -f "$TOKEN_DIR/$t" ] && json_error "invalid token"
	local created=$(cat "$TOKEN_DIR/$t" 2>/dev/null)
	[ -z "$created" ] && json_error "token expired"
	local now=$(date +%s 2>/dev/null || echo 0)
	[ $((now - created)) -gt 3600 ] && rm -f "$TOKEN_DIR/$t" && json_error "token expired"
	echo "$now" > "$TOKEN_DIR/$t"
}

mk_token() {
	mkdir -p "$TOKEN_DIR" 2>/dev/null
	local t=$(head -c 32 /dev/urandom 2>/dev/null | md5sum 2>/dev/null | awk '{print $1}')
	[ -z "$t" ] && t=$(echo "$$$(date)$$" | md5sum | awk '{print $1}')
	date +%s 2>/dev/null > "$TOKEN_DIR/$t" || echo "1" > "$TOKEN_DIR/$t"
	printf '%s' "$t"
}

# Detect active VPN — checks which is configured and running
detect_vpn_mode() {
	# Check INFACE_CLI first (Proxy21/Proxy41) — more reliable than INFACE_ENT (t2s21/t2s41)
	local inface_cli=$(grep "^INFACE_CLI=" /opt/etc/kvas.conf 2>/dev/null | cut -d= -f2)
	local inface_ent=$(grep "^INFACE_ENT=" /opt/etc/kvas.conf 2>/dev/null | cut -d= -f2)
	if [ -n "$inface_cli" ]; then
		case "$inface_cli" in
			*Proxy21*|*vless*) echo "vless"; return ;;
			*Proxy41*|*hysteria*) echo "hysteria"; return ;;
		esac
	fi
	if [ -n "$inface_ent" ]; then
		# Other interface — return description from inface_equals
		local desc=$(grep "|${inface_ent}|" /opt/etc/inface_equals 2>/dev/null | head -1 | cut -d'|' -f3 | sed 's/^"//; s/"$//')
		[ -n "$desc" ] && echo "$desc" || echo "$inface_ent"
		return
	fi
	# Fallback: check which process is running
	if [ -f /var/run/xray.pid ] && kill -0 $(cat /var/run/xray.pid) 2>/dev/null; then
		echo "vless"
		return
	fi
	if [ -f /var/run/hysteria.pid ] && kill -0 $(cat /var/run/hysteria.pid) 2>/dev/null; then
		echo "hysteria"
		return
	fi
	echo "none"
}

# Check if specific VPN process is running — use pidof/pgrep for reliability
check_vpn_running() {
	case "$1" in
		vless)
			if pidof xray >/dev/null 2>&1; then
				echo "true"
			elif [ -f /var/run/xray.pid ] && kill -0 $(cat /var/run/xray.pid) 2>/dev/null; then
				echo "true"
			else
				echo "false"
			fi
			;;
		hysteria)
			if pidof hysteria >/dev/null 2>&1; then
				echo "true"
			elif [ -f /var/run/hysteria.pid ] && kill -0 $(cat /var/run/hysteria.pid) 2>/dev/null; then
				echo "true"
			else
				echo "false"
			fi
			;;
	esac
}

# Get failover mode from config
get_failover_mode() {
	if [ -f "$FAILOVER_CONF" ]; then
		grep "^FAILOVER_MODE=" "$FAILOVER_CONF" 2>/dev/null | cut -d= -f2
	fi
}

# Check if failover daemon is running
check_failover_daemon() {
	[ -f /var/run/kvas-failover.pid ] && kill -0 $(cat /var/run/kvas-failover.pid 2>/dev/null) 2>/dev/null && echo "true" || echo "false"
}

# --- Main ---


check_service() {
	local service="$1"
	if [ -f "/opt/etc/init.d/${service}" ]; then
		/opt/etc/init.d/${service} status 2>/dev/null | grep -qi "alive\|running\|started" && echo "running" || echo "stopped"
	else
		echo "not_installed"
	fi
}

check_updates() {
	# Общая логика в libs/tgq (tg_check_kvas_update): GitHub + update_found dedup.
	# Там же фоновый вызов из tg_health (cron.15min, rate-limit 1h).
	tg_check_kvas_update 2>/dev/null || echo "up_to_date"
}

get_tag_domain_list_from_file() {
	# BusyBox-совместимый: awk с index() вместо regex ~
	awk -v sec="$2" '{
		if (index($0, "[" sec "]")) { flag=1; next }
		if (index($0, "[") && index($0, "]")) { flag=0 }
		if (flag) print
	}' "$1" 2>/dev/null
}

run_service() {
	local _act="$1"
	shift
	local _s
	for _s in "$@"; do
		if [ -f "$_s" ]; then
			"$_s" "$_act" 2>&1
			return $?
		fi
	done
	echo "service script not found: $*" >&2
	return 1
}


main() {
	local action token pass hash stored kvaspkg kvaspkg_name kvaspkg_ver
	local vpn_mode failover hysteria_running vless_running host_count first
	local domain out rc mode enabled primary interval threshold cmd path

	action=$(echo "$QUERY_STRING" | sed 's/.*action=//; s/&.*//' 2>/dev/null)
	token=$(echo "$QUERY_STRING" | sed 's/.*token=//; s/&.*//' 2>/dev/null)
	[ "$action" = "$QUERY_STRING" ] && action=""
	[ "$token" = "$QUERY_STRING" ] && token=""

	case "$action" in
		auth_status)
			if [ -f "$PASS_FILE" ] && [ -s "$PASS_FILE" ]; then
				printf '{"ok":true,"has_password":true}\n'
			else
				printf '{"ok":true,"has_password":false}\n'
			fi
			;;
		set_pass)
			pass=$(urldecode "$(echo "$QUERY_STRING" | sed 's/.*pass=//; s/&.*//' 2>/dev/null)")
			[ "$pass" = "$QUERY_STRING" ] && pass=""
			[ -z "$pass" ] && json_error "pass required"
			[ ${#pass} -lt 4 ] && json_error "min 4 symbols"
			echo -n "$pass" | md5sum | awk '{print $1}' > "$PASS_FILE"
			json_ok "password set"
			;;
		auth)
			pass=$(urldecode "$(echo "$QUERY_STRING" | sed 's/.*pass=//; s/&.*//' 2>/dev/null)")
			[ "$pass" = "$QUERY_STRING" ] && pass=""
			[ -z "$pass" ] && json_error "pass required"
			hash=$(echo -n "$pass" | md5sum | awk '{print $1}')
			stored=$(cat "$PASS_FILE" 2>/dev/null | awk '{print $1}')
			[ "$hash" != "$stored" ] && json_error "wrong password"
			token=$(mk_token)
			printf '{"ok":true,"token":"%s"}\n' "$token"
			;;
		system_status)
			check_token "$token"
			kvaspkg=$(opkg list-installed 2>/dev/null | grep kvas | head -1)
			kvaspkg_name=$(echo "$kvaspkg" | awk '{print $1}')
			kvaspkg_ver=$(echo "$kvaspkg" | awk '{print $3}')
			vpn_mode=$(detect_vpn_mode)
			vless_running=$(check_vpn_running "vless")
			hysteria_running=$(check_vpn_running "hysteria")
			failover=$(get_failover_mode)
			[ -z "$failover" ] && failover="manual"
			host_count=$(wc -l < "$KVAS_LIST" 2>/dev/null || echo 0)
			# Service status — check init.d script existence + process running
			xray_svc="not_installed"
			hysteria_svc="not_installed"
			# Xray: init.d at /opt/apps/kvas/etc/init.d/S97xray
			if [ -f "/opt/apps/kvas/etc/init.d/S97xray" ]; then
				if pidof xray >/dev/null 2>&1; then
					xray_svc="running"
				else
					xray_svc="stopped"
				fi
			fi
			# Hysteria: init.d at /opt/apps/kvas/hysteria/etc/init.d/S99hysteria
			if [ -f "/opt/apps/kvas/hysteria/etc/init.d/S99hysteria" ]; then
				if pidof hysteria >/dev/null 2>&1; then
					hysteria_svc="running"
				else
					hysteria_svc="stopped"
				fi
			fi
			# Xray version
			xray_ver=""
			[ -x /opt/sbin/xray ] && xray_ver=$(/opt/sbin/xray version 2>/dev/null | head -1 | sed 's/Xray //' | sed 's/ .*//')
			awg_running="false"
			[ -f /var/run/wireproxy.pid ] && kill -0 "$(cat /var/run/wireproxy.pid 2>/dev/null)" 2>/dev/null && awg_running="true"
			# AmneziaWG (wireproxy) service + resource profile — как xray/hysteria строки
			awg_svc="not_installed"
			if [ -f "/opt/apps/kvas/awg/etc/init.d/S99awg" ]; then
				if [ "$awg_running" = "true" ] || pidof wireproxy >/dev/null 2>&1; then
					awg_svc="running"
				else
					awg_svc="stopped"
				fi
			fi
			awg_profile=$(sed -n 's/^RESOURCE_PROFILE=//p' /opt/apps/kvas/awg/etc/conf/env.sh 2>/dev/null | head -1 | tr -d '"')
			[ -z "$awg_profile" ] && awg_profile="balanced"
			dnsmasq_running=$(check_service S56dnsmasq)
			printf '{"ok":true,"pkg":"%s","ver":"%s","mode":"%s","failover":"%s","vless":"%s","hysteria":"%s","awg":"%s","dnsmasq":"%s","hosts":"%s","xray_service":"%s","hysteria_service":"%s","xray_version":"%s","awg_service":"%s","awg_profile":"%s"}\n' \
				"$(json_str "$kvaspkg_name")" "$(json_str "$kvaspkg_ver")" "$(json_str "$vpn_mode")" "$(json_str "$failover")" \
				"$vless_running" "$hysteria_running" "$awg_running" "$dnsmasq_running" "$host_count" \
				"$(json_str "$xray_svc")" "$(json_str "$hysteria_svc")" "$(json_str "$xray_ver")" \
				"$(json_str "$awg_svc")" "$(json_str "$awg_profile")"
			;;
		health_details)
			check_token "$token"
			# VPN: process + SOCKS ports listening (real, not just PID)
			vpn_proc="false"
			{ pidof xray >/dev/null 2>&1 || pidof hysteria >/dev/null 2>&1 || { [ -f /var/run/wireproxy.pid ] && kill -0 "$(cat /var/run/wireproxy.pid 2>/dev/null)" 2>/dev/null; }; } && vpn_proc="true"
			vpn_port="false"
			command -v ss >/dev/null 2>&1 && { ss -tlnp 2>/dev/null | grep -qE ':(1097|10808) ' && vpn_port="true"; }
			[ "$vpn_port" = "false" ] && command -v netstat >/dev/null 2>&1 && netstat -tlnp 2>/dev/null | grep -qE ':(1097|10808) ' && vpn_port="true"
			# AdGuard: conf + init + HTTP on real web port from http.address (not dns port)
			ag_conf="false"
			[ "$(grep '^ADGUARD_ENABLE=' /opt/etc/kvas.conf 2>/dev/null | cut -d= -f2)" = "true" ] && [ -f /opt/etc/init.d/S99adguardhome ] && ag_conf="true"
			_ag_yaml=/opt/etc/AdGuardHome/AdGuardHome.yaml
			[ ! -f "$_ag_yaml" ] && [ -f /opt/etc/.kvas/backup/AdGuardHome.yaml ] && _ag_yaml=/opt/etc/.kvas/backup/AdGuardHome.yaml
			ag_port=""
			if [ -f "$_ag_yaml" ]; then
				ag_port=$(awk '/^http:/{h=1;next} /^[a-z]/{h=0} h && $1=="address:"{n=split($2,a,":"); print a[n]; exit}' "$_ag_yaml" 2>/dev/null)
				[ -z "$ag_port" ] && ag_port=$(awk '/^http:/{h=1;next} /^dns:|^[a-z]/{h=0} h && /^  port:/{print $2; exit}' "$_ag_yaml" 2>/dev/null)
				[ -z "$ag_port" ] && ag_port=$(grep '^bind_port:' "$_ag_yaml" 2>/dev/null | head -1 | awk '{print $2}')
			fi
			case "$ag_port" in ''|*[!0-9]*|9753|6060|53) ag_port=8086 ;; esac
			ag_http="false"
			if command -v ss >/dev/null 2>&1; then
				ss -tln 2>/dev/null | grep -qE "[:.]${ag_port}[[:space:]]" && ag_http="true"
			elif command -v netstat >/dev/null 2>&1; then
				netstat -tln 2>/dev/null | grep -qE "[:.]${ag_port}[[:space:]]" && ag_http="true"
			fi
			if [ "$ag_http" = "false" ]; then
				if command -v curl >/dev/null 2>&1; then
					curl -s -o /dev/null -m 2 "http://127.0.0.1:${ag_port}/" 2>/dev/null && ag_http="true"
					[ "$ag_http" = "false" ] && curl -s -o /dev/null -m 2 "http://localhost:${ag_port}/" 2>/dev/null && ag_http="true"
				elif command -v wget >/dev/null 2>&1; then
					wget -q -O /dev/null -T 2 "http://127.0.0.1:${ag_port}/" 2>/dev/null && ag_http="true"
				fi
			fi
			[ "$ag_http" = "false" ] && pidof AdGuardHome >/dev/null 2>&1 && ag_http="true"
			# dnsmasq (v684): жив по init + слушает ПОРТ КОНФИГА (9753) — :53 держит
			# ndnproxy (REDIRECT KVAS_DNS), старая проверка ':53 ' давала ложный OK
			dns_alive=$(check_service S56dnsmasq)
			dns_resolve="false"
			_dns_p=$(sed -n 's/^port=//p' /opt/etc/dnsmasq.conf 2>/dev/null | head -1 | tr -cd '0-9')
			[ -z "$_dns_p" ] && _dns_p=9753
			dns_port="$_dns_p"
			if pidof dnsmasq >/dev/null 2>&1; then
				command -v ss >/dev/null 2>&1 && ss -lnp 2>/dev/null | grep -q ":${_dns_p} " && dns_resolve="true"
				[ "$dns_resolve" = "false" ] && command -v netstat >/dev/null 2>&1 && netstat -lnp 2>/dev/null | grep -q ":${_dns_p} " && dns_resolve="true"
			fi
			# v684: кто держит порт и последняя причина падения — для кнопки в Web UI
			dns_holder=""
			if [ "$dns_resolve" = "false" ]; then
				dns_holder=$(netstat -lnp 2>/dev/null | grep ":${_dns_p} " | head -1 | sed -n 's|.*[[:space:]][0-9]*/\(.*\)$|\1|p')
				[ -z "$dns_holder" ] && command -v ss >/dev/null 2>&1 && dns_holder=$(ss -lnp 2>/dev/null | grep ":${_dns_p} " | head -1 | sed -n 's|.*("\([^"]*\)".*|\1|p')
			fi
			# v685: причину падения отдаём ТОЛЬКО когда dnsmasq реально не здоров
			# (не слушает порт) — иначе чип «работает» соседствует с протухшей
			# причиной от прошлого сбоя, пережившей успешный рестарт
			dns_lasterr=""
			if [ "$dns_resolve" != "true" ]; then
				[ -s /opt/var/kvas/dnsmasq.lasterr ] && dns_lasterr=$(head -c 300 /opt/var/kvas/dnsmasq.lasterr | sed 's/\\/\\\\/g; s/"/\\"/g')
			fi
			# Adblock config (conf only)
			adblock_conf="false"
			grep -q "addn-hosts=/opt/etc/adblock/ads.kvas.list" /opt/etc/dnsmasq.conf 2>/dev/null && adblock_conf="true"
			# Failover: mode + daemon PID + last check (kill -0 is real liveness)
			fo_mode=$(get_failover_mode); [ -z "$fo_mode" ] && fo_mode="manual"
			fo_daemon=$(check_failover_daemon)
			# v657: Aggregator state
			agg_enabled="false"
			agg_active=0
			agg_total=0
			agg_dead=0
			agg_standby=0
			if [ -f /opt/var/kvas/aggregator.state ]; then
				[ "$(sed -n 's/^ENABLED=//p' /opt/var/kvas/aggregator.state 2>/dev/null | head -1)" = "1" ] && agg_enabled="true"
				agg_active=$(sed -n 's/^ACTIVE=//p' /opt/var/kvas/aggregator.state 2>/dev/null | head -1)
				case "$agg_active" in ''|*[!0-9]*) agg_active=0 ;; esac
				# v659: warm standby slot (проверенный TCP-скринингом кандидат)
				agg_standby=$(sed -n 's/^STANDBY=//p' /opt/var/kvas/aggregator.state 2>/dev/null | head -1)
				case "$agg_standby" in ''|*[!0-9]*) agg_standby=0 ;; esac
			fi
			if [ -s /opt/etc/kvas.aggregator ]; then
				# v659: grep -c при 0 совпадений печатает 0 и exit 1 -> старый "|| echo 0"
				# давал "0\n0" в JSON (валидный ответ ломался, мертвы все чипы)
				agg_total=$(grep -c '^vless://' /opt/etc/kvas.aggregator 2>/dev/null || true)
				agg_dead=$(grep -c '^DEAD_.*=[^0]' /opt/var/kvas/aggregator.state 2>/dev/null || true)
				case "$agg_total" in ''|*[!0-9]*) agg_total=0 ;; esac
				case "$agg_dead" in ''|*[!0-9]*) agg_dead=0 ;; esac
			fi
			# валидация standby против пула/dead
			[ "${agg_standby}" -gt "${agg_total}" ] 2>/dev/null && agg_standby=0
			if [ "${agg_standby}" != "0" ]; then
				_agg_sbd=$(sed -n "s/^DEAD_${agg_standby}=//p" /opt/var/kvas/aggregator.state 2>/dev/null | head -1)
				[ -n "${_agg_sbd}" ] && [ "${_agg_sbd}" != "0" ] && agg_standby=0
			fi
			printf '{"ok":true,"vpn_proc":"%s","vpn_port":"%s","ag_conf":"%s","ag_http":"%s","ag_port":"%s","dns_alive":"%s","dns_resolve":"%s","dns_port":"%s","dns_holder":"%s","dns_lasterr":"%s","adblock":"%s","fo_mode":"%s","fo_daemon":"%s","agg_enabled":"%s","agg_active":%s,"agg_total":%s,"agg_dead":%s,"agg_standby":%s}\n' \
				"$vpn_proc" "$vpn_port" "$ag_conf" "$ag_http" "$ag_port" "$dns_alive" "$dns_resolve" "$dns_port" "$dns_holder" "$dns_lasterr" "$adblock_conf" "$fo_mode" "$fo_daemon" "$agg_enabled" "$agg_active" "$agg_total" "$agg_dead" "$agg_standby"
			;;
		hosts)
			check_token "$token"
			[ ! -f "$KVAS_LIST" ] && echo '{"ok":true,"hosts":[]}' && return
			tr -d '\000-\011\013-\037\177' < "$KVAS_LIST" | sed 's/\\/\\\\/g; s/"/\\"/g' | awk 'BEGIN{printf "{\"ok\":true,\"hosts\":["; f=1} {gsub(/\r/,""); if($0=="")next; if(!f)printf ","; f=0; printf "\"%s\"",$0} END{printf "]}"}'
			;;
		host_add)
			check_token "$token"
			domain=$(urldecode "$(echo "$QUERY_STRING" | sed 's/.*domain=//; s/&.*//' 2>/dev/null)")
			[ "$domain" = "$QUERY_STRING" ] && domain=""
			[ -z "$domain" ] && json_error "domain required"
			out=$($KVAS_BIN add "$domain" 2>&1)
			rc=$?
			# v647: CLI пишет «Такой домен уже есть в защищенном списке!» (warning,
			# зелёный) или «УЖЕ ЕСТЬ В СПИСКЕ» (when_alert) — ищем без учёта регистра
			if echo "$out" | grep -qiE 'уже есть|УЖЕ ЕСТЬ'; then
				json_ok "$domain already exists"
			elif [ $rc -ne 0 ]; then
				json_error "add failed: $out"
			elif echo "$out" | grep -qE 'НЕ ДОБАВЛЕН|ОШИБКА|error'; then
				json_error "add failed: $out"
			else
				json_ok "added $domain"
			fi
			;;
		host_del)
			check_token "$token"
			domain=$(urldecode "$(echo "$QUERY_STRING" | sed 's/.*domain=//; s/&.*//' 2>/dev/null)")
			[ "$domain" = "$QUERY_STRING" ] && domain=""
			[ -z "$domain" ] && json_error "domain required"
			out=$($KVAS_BIN del "$domain" 2>&1)
			rc=$?
			[ $rc -ne 0 ] && json_error "del failed: $out"
			# v645: вместо полного kvas init — лёгкий refresh dnsmasq + HUP.
			# Полный init при удалении одного домена из веб = десятки секунд ожидания.
			# ipset-правила обновятся при следующем init / cron / рефреше.
			/opt/apps/kvas/bin/main/dnsmasq &>/dev/null
			kill -HUP "$(pidof dnsmasq)" 2>/dev/null
			# фон: снять conntrack-записи по удалённому домену (если был статик IP)
			(
				_ip=$(printf '%s' "$domain" | sed -n -E 's|^(https?://)?([^/:]+).*|\2|p' | head -1)
				if echo "$_ip" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$'; then
					conntrack -D --dst "$_ip" 2>/dev/null || true
				fi
				/opt/apps/kvas/bin/main/ipset &>/dev/null
			) &
			json_ok "removed $domain"
			;;
		host_del_multi)
			# v688: массовое удаление — чекбоксы в списке доменов; тело POST:
			# домены по \n (как uploadHosts/host_import). Один вызов kvas del на
			# весь список (CLI принимает несколько аргументов) — один фоновый
			# ipset/dnsmasq-рефреш вместо N-кратных, как в host_del.
			check_token "$token"
			_body="${KVAS_POST_BODY:-}"
			[ -z "$_body" ] && json_error "no POST body"
			[ -s "$_body" ] || json_error "empty body"
			_out=$(
				# subshell: set -- не трогает позиционные параметры manage.sh
				set --
				while IFS= read -r _d || [ -n "${_d}" ]; do
					_d=$(printf '%s' "$_d" | tr -d '\r' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
					[ -n "${_d}" ] || continue
					set -- "$@" "${_d}"
				done < "${_body}"
				[ $# -gt 0 ] || { printf 'no domains\n'; exit 3; }
				$KVAS_BIN del "$@" 2>&1
			)
			_rc=$?
			rm -f "${_body}"
			[ "${_rc}" = "3" ] && json_error "no domains"
			_rm=$(printf '%s\n' "${_out}" | grep -c 'УДАЛЕН')
			# v645-паттерн: лёгкий refresh dnsmasq + HUP, полный rebuild ipset в фоне
			/opt/apps/kvas/bin/main/dnsmasq &>/dev/null
			kill -HUP "$(pidof dnsmasq)" 2>/dev/null
			(
				/opt/apps/kvas/bin/main/ipset &>/dev/null
			) &
			[ "${_rc}" -ne 0 ] && json_error "del failed: ${_out}"
			json_ok "removed ${_rm} domains"
			;;
		host_import)
			check_token "$token"
			domains=$(cat 2>/dev/null)
			if [ -z "$domains" ]; then
				domains=$(echo "$QUERY_STRING" | sed 's/.*domains=//; s/&.*//' 2>/dev/null | sed 's/%0A/
/g; s/+/ /g')
			fi
			[ -z "$domains" ] && json_error "domains required"
			total=$(echo "$domains" | grep -v '^[[:space:]]*$' | grep -v '^[[:space:]]*#' | grep '\.' | wc -l)
			[ "$total" = "0" ] && json_error "нет доменов для импорта"
			[ -f /tmp/kvas_import_pid.txt ] && kill "$(cat /tmp/kvas_import_pid.txt)" 2>/dev/null
			rm -f /tmp/kvas_import_out.txt /tmp/kvas_import_data.txt /tmp/kvas_import_pid.txt
			echo "$domains" > /tmp/kvas_import_data.txt
			(
				$KVAS_BIN import /tmp/kvas_import_data.txt > /tmp/kvas_import_out.txt 2>&1
				echo ">>>EXIT:$?" >> /tmp/kvas_import_out.txt
			) < /dev/null &
			echo $! > /tmp/kvas_import_pid.txt
			printf '{"ok":true,"total":%s}\n' "$total"
			;;
		host_import_poll)
			check_token "$token"
			if [ ! -f /tmp/kvas_import_out.txt ]; then
				printf '{"ok":true,"done":true,"running":false}\n'
				return
			fi
			if grep -q ">>>EXIT:" /tmp/kvas_import_out.txt 2>/dev/null; then
				import_out=$(grep -v ">>>EXIT:" /tmp/kvas_import_out.txt 2>/dev/null)
				exit_code=$(grep ">>>EXIT:" /tmp/kvas_import_out.txt 2>/dev/null | sed 's/>>>EXIT://')
				rm -f /tmp/kvas_import_out.txt /tmp/kvas_import_data.txt /tmp/kvas_import_pid.txt
				[ "$exit_code" != "0" ] && printf '{"ok":false,"error":"import failed","output":"%s"}\n' "$(json_str "$import_out")" && return
				printf '{"ok":true,"done":true,"output":"%s"}\n' "$(json_str "$import_out")"
			else
				lines=$(wc -l < /tmp/kvas_import_out.txt 2>/dev/null || echo 0)
				last_line=$(tail -1 /tmp/kvas_import_out.txt 2>/dev/null || echo "")
				printf '{"ok":true,"done":false,"lines":"%s","last":"%s"}\n' "$lines" "$(json_str "$last_line")"
			fi
			;;
		host_clear)
			check_token "$token"
			# v645: раньше здесь был полный kvas init (перезапуск всех сервисов) —
			# при загрузке файла с «заменить» веб висел на десятки секунд.
			# Достаточно очистить файл + лёгкий refresh dnsmasq (ipset-таблица + HUP).
			# Полный init не нужен: ipset пересоздастся при следующем import/init.
			cp -f "$KVAS_LIST" "${KVAS_LIST}.bak.$$" 2>/dev/null || true
			: > "$KVAS_LIST"
			/opt/apps/kvas/bin/main/dnsmasq &>/dev/null
			kill -HUP "$(pidof dnsmasq)" 2>/dev/null
			# фон: полный rebuild ipset (не блокируем CGI)
			(
				/opt/apps/kvas/bin/main/ipset &>/dev/null
				rm -f "${KVAS_LIST}.bak.$$" 2>/dev/null
			) &
			json_ok "list cleared"
			;;
		vpn_status)
			check_token "$token"
			vpn_mode=$(detect_vpn_mode)
			vless_running=$(check_vpn_running "vless")
			hysteria_running=$(check_vpn_running "hysteria")
			printf '{"ok":true,"mode":"%s","vless":"%s","hysteria":"%s"}\n' \
				"$(json_str "$vpn_mode")" "$vless_running" "$hysteria_running"
			;;
		tunnel_check)
			check_token "$token"
			vless_ok="false"
			hysteria_ok="false"
			other_ok="false"
			other_desc=""
			# v608: реальная проверка тоннеля — реплика диагностики (tunnel_test_site/tg_job):
			# HTTPS через туннель на 2ip.io (max-time 10) + ifconfig.me фоллбэк.
			# v606/v607 использовали внешний домен, который не резолвился у пользователя,
			# обе пробы падали → "порт открыт, тоннель не проверен" при рабочем VLESS.
			inface_cli=$(grep "^INFACE_CLI=" /opt/etc/kvas.conf 2>/dev/null | cut -d= -f2)
			inface_ent=$(grep "^INFACE_ENT=" /opt/etc/kvas.conf 2>/dev/null | cut -d= -f2)
			_tun_ip_ok() { echo "$1" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$'; }
			# 1) VLESS: проба через тоннельный интерфейс (как test_vless_proxy в CLI)
			case "$inface_cli" in
				*Proxy21*|*vless*)
					[ -n "$inface_ent" ] && {
						_probe_ip=$(curl -4 -s --connect-timeout 3 --max-time 6 --interface "$inface_ent" "https://2ip.io" 2>/dev/null)
						_tun_ip_ok "$_probe_ip" && vless_ok="true"
					}
					;;
			esac
			# 2) VLESS: SOCKS-проба — как tunnel_test_site в диагностике
			# v663: socks5h — DNS через тоннель (локальный DNS/AdGuard не должен
			# ломать пробу при рабочем тоннеле); + литеральный IP 1.1.1.1 trace
			if [ "$vless_ok" = "false" ]; then
				_probe_ip=$(curl -s --connect-timeout 4 --max-time 10 -x "socks5h://127.0.0.1:1097" "https://2ip.io" 2>/dev/null)
				_tun_ip_ok "$_probe_ip" && vless_ok="true"
				[ "$vless_ok" = "false" ] && {
					_probe_ip=$(curl -s --connect-timeout 4 --max-time 6 -x "socks5h://127.0.0.1:1097" "https://ifconfig.me" 2>/dev/null)
					_tun_ip_ok "$_probe_ip" && vless_ok="true"
				}
				[ "$vless_ok" = "false" ] && {
					_probe_ip=$(curl -sk --connect-timeout 4 --max-time 8 -x "socks5h://127.0.0.1:1097" "https://1.1.1.1/cdn-cgi/trace" 2>/dev/null | sed -n 's/^ip=//p' | head -1)
					_tun_ip_ok "$_probe_ip" && vless_ok="true"
				}
			fi
			# 3) Hysteria: SOCKS через локальный порт (как test_connection.sh/tg_job site)
			_hyst_port=10808
			[ -f /opt/apps/kvas/hysteria/etc/conf/env.sh ] && {
				_hp=$(grep '^PROXY_LOCAL_PORT_SOCKS=' /opt/apps/kvas/hysteria/etc/conf/env.sh 2>/dev/null | cut -d= -f2)
				[ -n "${_hp}" ] && [ "${_hp}" -ge 1 ] 2>/dev/null && _hyst_port="${_hp}"
			}
			_probe_ip=$(curl -s --connect-timeout 4 --max-time 10 -x "socks5://127.0.0.1:${_hyst_port}" "https://2ip.io" 2>/dev/null)
			_tun_ip_ok "$_probe_ip" && hysteria_ok="true"
			[ "$hysteria_ok" = "false" ] && {
				_probe_ip=$(curl -s --connect-timeout 4 --max-time 6 -x "socks5://127.0.0.1:${_hyst_port}" "https://ifconfig.me" 2>/dev/null)
				_tun_ip_ok "$_probe_ip" && hysteria_ok="true"
			}
			# Fallback: if real probe failed, still show port state as weak signal (process up)
			if [ "$vless_ok" = "false" ]; then
				command -v ss >/dev/null 2>&1 && ss -tlnp 2>/dev/null | grep -q ":1097 " && vless_ok="port"
				[ "$vless_ok" = "false" ] && command -v netstat >/dev/null 2>&1 && netstat -tlnp 2>/dev/null | grep -q ":1097 " && vless_ok="port"
			fi
			if [ "$hysteria_ok" = "false" ]; then
				command -v ss >/dev/null 2>&1 && ss -tlnp 2>/dev/null | grep -q ":10808 " && hysteria_ok="port"
				[ "$hysteria_ok" = "false" ] && command -v netstat >/dev/null 2>&1 && netstat -tlnp 2>/dev/null | grep -q ":10808 " && hysteria_ok="port"
			fi
			# Check other VPN interface (OpenConnect, WG, awg...)
			case "$inface_cli" in
				""|*Proxy21*|*vless*|*Proxy41*|*hysteria*) ;;
				*Proxy42*|*awg*)
					# v642: реальная проверка AWG — проба HTTPS через SOCKS wireproxy
					# (реплика check_awg из failover); раньше было только link UP,
					# а t2sXX поднимается в Keenetic всегда — «✓ работает» был мнимым
					other_desc=$(grep "|${inface_ent}|" /opt/etc/inface_equals 2>/dev/null | head -1 | cut -d'|' -f3 | sed 's/^"//; s/"$//')
					[ -z "$other_desc" ] && other_desc="AmneziaWG"
					_awg_port=10818
					[ -f /opt/apps/kvas/awg/etc/conf/env.sh ] && {
						_ap=$(grep '^PROXY_LOCAL_PORT_SOCKS=' /opt/apps/kvas/awg/etc/conf/env.sh 2>/dev/null | cut -d= -f2)
						[ -n "${_ap}" ] && [ "${_ap}" -ge 1 ] 2>/dev/null && _awg_port="${_ap}"
					}
					_probe_ip=$(curl -s --connect-timeout 4 --max-time 10 -x "socks5://127.0.0.1:${_awg_port}" "https://2ip.io" 2>/dev/null)
					_tun_ip_ok "$_probe_ip" && other_ok="true"
					[ "$other_ok" = "false" ] && {
						_probe_ip=$(curl -s --connect-timeout 4 --max-time 6 -x "socks5://127.0.0.1:${_awg_port}" "https://ifconfig.me" 2>/dev/null)
						_tun_ip_ok "$_probe_ip" && other_ok="true"
					}
					# слабый сигнал: SOCKS-порт слушает (wireproxy поднят, но сервер недоступен)
					[ "$other_ok" = "false" ] && {
						command -v ss >/dev/null 2>&1 && ss -tlnp 2>/dev/null | grep -q ":${_awg_port} " && other_ok="port"
						[ "$other_ok" = "false" ] && command -v netstat >/dev/null 2>&1 && netstat -tlnp 2>/dev/null | grep -q ":${_awg_port} " && other_ok="port"
					}
					;;
				*)
					other_desc=$(grep "|${inface_ent}|" /opt/etc/inface_equals 2>/dev/null | head -1 | cut -d'|' -f3 | sed 's/^"//; s/"$//')
					[ -z "$other_desc" ] && other_desc="$inface_ent"
					/opt/sbin/ip link show "$inface_ent" 2>/dev/null | grep -q '<.*UP' && other_ok="true"
					;;
			esac
			# v634: aggregator state (enabled + active index) for the sysTunnel badge
			_agg_en=$(sed -n 's/^ENABLED=//p' /opt/var/kvas/aggregator.state 2>/dev/null | head -1)
			_agg_act=$(sed -n 's/^ACTIVE=//p' /opt/var/kvas/aggregator.state 2>/dev/null | head -1)
			[ "${_agg_en}" = "1" ] && _agg_en=true || _agg_en=false
			case "${_agg_act}" in ''|*[!0-9]*) _agg_act=0 ;; esac
			# v663: host активного сервера — чтобы в UI было видно КАКОЙ IP работает
			_agg_host=""
			if [ "${_agg_act}" -gt 0 ] 2>/dev/null; then
				_agg_host=$(awk -v n="${_agg_act}" 'BEGIN{c=0} /^[[:space:]]*#/{next} /^[[:space:]]*$/{next} {c++; if(c==n){print; exit}}' /opt/etc/kvas.aggregator 2>/dev/null | sed 's|^vless://||; s|^[^@]*@||; s|[:/?#].*$||')
			fi
			# v642: other — строка "true"|"port"|"false" (как vless/hysteria); раньше был boolean
			printf '{"ok":true,"vless":"%s","hysteria":"%s","other":"%s","other_desc":"%s","agg":%s,"agg_active":%s,"agg_host":"%s"}\n' "$vless_ok" "$hysteria_ok" "$other_ok" "$other_desc" "$_agg_en" "$_agg_act" "$_agg_host"
			;;
		agg_status)
			check_token "$token"
			_out=$(. /opt/apps/kvas/bin/libs/aggregator 2>/dev/null; agg_status_json)
			case "${_out}" in '{"ok":true,'*) printf '%s\n' "${_out}" ;; *) json_error "aggregator unavailable" ;; esac
			;;
		agg_add)
			check_token "$token"
			_agg_link=$(vless_input)
			[ -n "${_agg_link}" ] || json_error "link required"
			_out=$(. /opt/apps/kvas/bin/libs/aggregator 2>/dev/null; agg_cmd_add "${_agg_link}" 2>&1); _rc=$?
			[ "${_rc}" -eq 0 ] && json_ok "${_out}" || json_error "${_out}"
			;;
		agg_addfile)
			check_token "$token"
			# v652: bulk import — body is raw vless:// lines (one per line)
			_agg_body="${KVAS_POST_BODY:-}"
			[ -z "${_agg_body}" ] && json_error "no POST body"
			[ -s "${_agg_body}" ] || json_error "empty file"
			_out=$(. /opt/apps/kvas/bin/libs/aggregator 2>/dev/null; agg_cmd_addfile "${_agg_body}" 2>&1); _rc=$?
			[ "${_rc}" -eq 0 ] && json_ok "${_out}" || json_error "${_out}"
			;;
		agg_sub)
			# v680: URL подписки живёт ТОЛЬКО в /opt/etc/kvas.conf (в коде/гите —
			# пустой дефолт). Пустой url= — очистка. Секретный путь в ответ не эхо.
			check_token "$token"
			_agg_url=$(echo "$QUERY_STRING" | sed 's/^.*&url=//; s/&token=[^&]*$//')
			_agg_url=$(urldecode "${_agg_url}")
			if [ -z "${_agg_url}" ]; then
				tg_upsert AGG_SUB_URL ""
				json_ok "Подписка отключена (автообновление пула выключено)"
			fi
			case "${_agg_url}" in
				http://*|https://*) ;;
				*) json_error "URL подписки должен начинаться с http:// или https://" ;;
			esac
			tg_upsert AGG_SUB_URL "${_agg_url}"
			json_ok "Подписка сохранена: обновление пула — раз в 6 ч при включённом агрегаторе (v680)"
			;;
		agg_subfetch)
			# v680: «Обновить из подписки сейчас» — fetch+отбор в фоне под локом.
			# v682: без enabled-guard — при выключенном агрегаторе fetch только
			# наполняет пул (agg_sub_select защищён: тоннель не переключает),
			# далее «Включить агрегатор» проходит без ручной ссылки
			check_token "$token"
			sh -c '. /opt/apps/kvas/bin/libs/aggregator 2>/dev/null || exit 0; _t0=$(date +%s); agg_wait_lock 120 || exit 1; agg_abort_check "${_t0}" || { echo "Aggregator: aborted (Off pressed while waiting)"; exit 1; }; AGG_LOCK_TAG=subfetch agg_locked _agg_sub_refresh' \
				</dev/null 2>&1 | /opt/apps/kvas/bin/main/tsfilter > /opt/var/kvas/agg.last.log &
			json_ok "Aggregator: subscription fetch started (waits if busy), then press On to enable (log: /opt/var/kvas/agg.last.log)"
			;;
		agg_progress)
			check_token "$token"
			read -r _job _phase 2>/dev/null < /tmp/kvas-aggregator.lock.job || json_error 'Операция прервана'
			printf '{"ok":true,"job":"%s","phase":"%s"}\n' "$_job" "$_phase"
			;;
		agg_del|agg_set|agg_auto)
			check_token "$token"
			# v635: greedy .*n= matched the n= inside "token=" (apiBtn appends &token= last) - anchor to &n=
			_agg_n=$(echo "$QUERY_STRING" | sed 's/.*&n=//; s/&.*//')
			[ "${_agg_n}" = "$QUERY_STRING" ] && _agg_n=""
			[ "$action" = agg_auto ] && _agg_n=0
			case "${_agg_n}" in ''|*[!0-9]*) json_error "n required (1..pool)" ;; esac
			# v660: всё в фон (httpd-таймаут CGI). v661: ждём чужой лок до 120с.
			# v662: sh -c (не скобки) — в локе пишется pid этого sh; Off может его убить
			# v663: t0 + abort — если пользователь нажал Off пока ждали лок, действие отменяется
			if [ "$action" != agg_del ]; then
				_rev=$(printf '%s' "$QUERY_STRING" | sed -n 's/.*&rev=\([^&]*\).*/\1/p')
				case "$_rev" in *[!0-9a-f]*) json_error 'Обновите список серверов' ;; esac
				_pending=/tmp/kvas-aggregator.lock.pending
				_now=$(date +%s)
				if [ -d "$_pending" ] && [ $((_now - $(stat -c %Y "$_pending" || echo "$_now"))) -gt 600 ]; then rmdir "$_pending"; fi
				mkdir "$_pending" 2>/dev/null || json_error 'Переключение уже выполняется'
				_job=$_now-$$
				printf '%s waiting\n' "$_job" > /tmp/kvas-aggregator.lock.job
				sh -c '. /opt/apps/kvas/bin/libs/aggregator && agg_select_job "$@"' worker "$_job" "$action" "$_agg_n" "$_rev" \
					</dev/null 2>&1 | /opt/apps/kvas/bin/main/tsfilter >> /opt/var/kvas/agg.last.log &
				printf '{"ok":true,"job":"%s"}\n' "$_job"
			else
				sh -c '. /opt/apps/kvas/bin/libs/aggregator 2>/dev/null || exit 0; _t0=$(date +%s); agg_wait_lock 120 || exit 1; agg_abort_check "${_t0}" || { echo "Aggregator: aborted (Off pressed while waiting)"; exit 1; }; agg_cmd_del "'"${_agg_n}"'"' \
					</dev/null 2>&1 | /opt/apps/kvas/bin/main/tsfilter > /opt/var/kvas/agg.last.log &
				json_ok "Aggregator: removing #${_agg_n} started (waits up to 2min if busy), refresh status in ~15s (log: /opt/var/kvas/agg.last.log)"
			fi
			;;
		agg_on)
			check_token "$token"
			# v634: pool scan runs full tests (xray restarts + probes) - too slow for CGI,
			# run in background and let the UI poll agg_status
			sh -c '. /opt/apps/kvas/bin/libs/aggregator 2>/dev/null || exit 0; _t0=$(date +%s); agg_wait_lock 120 || exit 1; agg_abort_check "${_t0}" || { echo "Aggregator: aborted (Off pressed while waiting)"; exit 1; }; agg_cmd_on' \
				</dev/null 2>&1 | /opt/apps/kvas/bin/main/tsfilter > /opt/var/kvas/agg.last.log &
			json_ok "Aggregator: scan started (tests up to 5 servers; waits if busy), refresh status in ~30s (log: /opt/var/kvas/agg.last.log)"
			;;
		agg_purge)
			check_token "$token"
			# v661: фон + ожидание лока (раньше sync падал на «busy», пока идёт скан)
			sh -c '. /opt/apps/kvas/bin/libs/aggregator 2>/dev/null || exit 0; _t0=$(date +%s); agg_wait_lock 120 || exit 1; agg_abort_check "${_t0}" || { echo "Aggregator: aborted (Off pressed while waiting)"; exit 1; }; agg_cmd_purge' \
				</dev/null 2>&1 | /opt/apps/kvas/bin/main/tsfilter > /opt/var/kvas/agg.last.log &
			json_ok "Aggregator: purge started (waits up to 2min if busy), refresh status in ~15s (log: /opt/var/kvas/agg.last.log)"
			;;
		agg_clear)
			# v689: «Очистить список» — весь пул + все метки; Вкл/Выкл и подписку
			# не трогаем (после очистки «Из подписки» наполняет пул заново)
			check_token "$token"
			sh -c '. /opt/apps/kvas/bin/libs/aggregator 2>/dev/null || exit 0; _t0=$(date +%s); agg_wait_lock 120 || exit 1; agg_abort_check "${_t0}" || { echo "Aggregator: aborted (Off pressed while waiting)"; exit 1; }; agg_cmd_clear' \
				</dev/null 2>&1 | /opt/apps/kvas/bin/main/tsfilter > /opt/var/kvas/agg.last.log &
			json_ok "Aggregator: clearing pool started (waits up to 2min if busy), refresh status in ~15s (log: /opt/var/kvas/agg.last.log)"
			;;
		agg_off)
			check_token "$token"
			# v662: OFF немедленно ПРЕРЫВАЕТ текущую операцию (убивает держателя лока),
			# без ожидания — пользовательское право остановить зависший скан
			sh -c '. /opt/apps/kvas/bin/libs/aggregator 2>/dev/null && agg_cmd_off' \
				</dev/null 2>&1 | /opt/apps/kvas/bin/main/tsfilter > /opt/var/kvas/agg.last.log &
			json_ok "Aggregator: OFF started (interrupts current run if any), refresh status in ~10s (log: /opt/var/kvas/agg.last.log)"
			;;
		agg_check)
			check_token "$token"
			# v635: same &n= anchor as agg_del (token= contains n= too)
			_agg_n=$(echo "$QUERY_STRING" | sed 's/.*&n=//; s/&.*//')
			[ "${_agg_n}" = "$QUERY_STRING" ] && _agg_n=""
			case "${_agg_n}" in ''|*[!0-9]*) _agg_n="" ;; esac
			# v664: &all=1 — полный прогон пула с бюджетом по времени (~3 мин на нажатие)
			_agg_all=$(echo "$QUERY_STRING" | sed 's/.*&all=//; s/&.*//')
			[ "${_agg_all}" = "$QUERY_STRING" ] && _agg_all=""
			# v634: full tests are slow (xray restarts) - background + UI poll
			if [ "${_agg_all}" = "1" ]; then
				sh -c '. /opt/apps/kvas/bin/libs/aggregator 2>/dev/null || exit 0; _t0=$(date +%s); agg_wait_lock 120 || exit 1; agg_abort_check "${_t0}" || { echo "Aggregator: aborted (Off pressed while waiting)"; exit 1; }; agg_cmd_check all' \
					</dev/null 2>&1 | /opt/apps/kvas/bin/main/tsfilter > /opt/var/kvas/agg.last.log &
				json_ok "Aggregator: full pool sweep started (~3min per press, press again to continue), refresh status in ~60s (log: /opt/var/kvas/agg.last.log)"
			elif [ -n "${_agg_n}" ]; then
				sh -c '. /opt/apps/kvas/bin/libs/aggregator 2>/dev/null || exit 0; _t0=$(date +%s); agg_wait_lock 120 || exit 1; agg_abort_check "${_t0}" || { echo "Aggregator: aborted (Off pressed while waiting)"; exit 1; }; agg_cmd_check "'"${_agg_n}"'"' \
					</dev/null 2>&1 | /opt/apps/kvas/bin/main/tsfilter > /opt/var/kvas/agg.last.log &
				json_ok "Aggregator: testing #${_agg_n} started (~15-30s), refresh status in ~30s (log: /opt/var/kvas/agg.last.log)"
			else
				sh -c '. /opt/apps/kvas/bin/libs/aggregator 2>/dev/null || exit 0; _t0=$(date +%s); agg_wait_lock 120 || exit 1; agg_abort_check "${_t0}" || { echo "Aggregator: aborted (Off pressed while waiting)"; exit 1; }; agg_cmd_check' \
					</dev/null 2>&1 | /opt/apps/kvas/bin/main/tsfilter > /opt/var/kvas/agg.last.log &
				json_ok "Aggregator: check started, refresh status in ~30s (log: /opt/var/kvas/agg.last.log)"
			fi
			;;
		agg_log)
			check_token "$token"
			# v661: что реально произошло (действия идут в фон — ответ уходит сразу)
			_log=$(tail -n 40 /opt/var/kvas/agg.last.log 2>/dev/null)
			_log=$(printf '%s' "${_log}" | tr -d '\000-\011\013-\037\177' | sed 's/\\/\\\\/g; s/"/\\"/g' | awk 'BEGIN{ORS="\\n"} {print}' | sed 's/\\n$//')
			printf '{"ok":true,"log":"%s"}\n' "${_log}"
			;;
		sys_top)
			check_token "$token"
			# v664: снимок процессов + loadavg — «CPU 100% — что именно ест?»
			# v665: авто-подсказка — параллельные kvas vpn set (главный CPU-убийца)
			_load=$(cat /proc/loadavg 2>/dev/null)
			_top=$(top -bn1 2>/dev/null | head -22)
			[ -z "${_top}" ] && _top=$(ps w 2>/dev/null | head -30)
			_vsn=$(ps w 2>/dev/null | grep -c '[k]vas vpn set')
			if [ "${_vsn}" -gt 1 ] 2>/dev/null; then
				_top="WARNING: ${_vsn} x 'kvas vpn set' running in parallel — this is the CPU hog (v665 blocks new ones; kill old PIDs or reboot)!
${_top}"
			fi
			_top=$(printf '%s' "${_top}" | sed 's/\\/\\\\/g; s/"/\\"/g' | awk 'BEGIN{ORS="\\n"} {print}' | sed 's/\\n$//')
			printf '{"ok":true,"load":"%s","top":"%s"}\n' "${_load}" "${_top}"
			;;
		vpn_interfaces)
			check_token "$token"
			current=$(grep "^INFACE_ENT=" /opt/etc/kvas.conf 2>/dev/null | cut -d= -f2)
			printf '{"ok":true,"current":"%s","interfaces":[' "$current"
			_first=1
			_seen=""
			while IFS='|' read -r cli ent desc rest; do
				[ -n "$ent" ] && [ -n "$desc" ] || continue
				# Skip duplicates (same ent already seen)
				case "$_seen" in
					*"|$ent|"*) continue ;;
				esac
				_seen="${_seen}|${ent}|"
				# Skip entries where interface doesn't exist (stale)
				# SOCKS interfaces (t2s*, ezcfg*) might not exist if proxy is off — keep them
				case "$ent" in
					t2s*|ezcfg*) ;;
					*)
						ip link show "$ent" 2>/dev/null | grep -q '<' || continue
						;;
				esac
				[ $_first -eq 1 ] || printf ','
				_active=false; [ "$ent" = "$current" ] && _active=true
				_esc=$(printf '%s' "$cli" | sed 's/\\/\\\\/g; s/"/\\"/g')
				_ese=$(printf '%s' "$ent" | sed 's/\\/\\\\/g; s/"/\\"/g')
				_esd=$(printf '%s' "$desc" | sed 's/\\/\\\\/g; s/^"//; s/"$//')
				printf '{"cli":"%s","ent":"%s","desc":"%s","active":%s}' \
					"$_esc" "$_ese" "$_esd" "$_active"
				_first=0
			done < /opt/etc/inface_equals 2>/dev/null
			# v654: aggregator как виртуальный пункт списка (пул непуст)
			if [ -s /opt/etc/kvas.aggregator ]; then
				[ $_first -eq 1 ] || printf ','
				# v656: active=true если aggregator ENABLED=1
				_agg_active=false
				if [ "$(sed -n 's/^ENABLED=//p' /opt/var/kvas/aggregator.state 2>/dev/null | head -1)" = "1" ]; then
					_agg_active=true
				fi
				printf '{"cli":"aggregator","ent":"aggregator","desc":"Aggregator VLESS","active":%s}' "$_agg_active"
			fi
			printf ']}'
			;;
		vpn_set)
			check_token "$token"
			iface=$(echo "$QUERY_STRING" | sed 's/.*iface=//; s/&.*//')
			[ "$iface" = "$QUERY_STRING" ] && iface=""
			if [ -n "$iface" ]; then
				_vpn_arg="$iface"
			else
				proto=$(echo "$QUERY_STRING" | sed 's/.*proto=//; s/&.*//')
				[ "$proto" = "$QUERY_STRING" ] && proto=""
				case "$proto" in
					vless|hysteria) ;;
					*) json_error "proto must be vless or hysteria" ;;
				esac
				_vpn_arg="$proto"
			fi
			# v654: aggregator — включаем агрегатор (scan пула + VLESS из первого живого)
			# v665: НЕ rm -f лока вслепую: если переключение уже идёт (живой pid в локе) —
			# отказ. Раньше каждый клик убивал чужой лок и запускал ЕЩЁ ОДИН параллельный
			# kvas vpn set / agg_cmd_on → полные init друг на друге → CPU 100%.
			if [ -f /tmp/kvas_vpn_set.lock ]; then
				_vlp=$(cat /tmp/kvas_vpn_set.lock 2>/dev/null)
				case "${_vlp}" in ''|*[!0-9]*) _vlp="" ;; esac
				if [ -n "${_vlp}" ] && kill -0 "${_vlp}" 2>/dev/null; then
					json_error "Переключение тонеля уже идёт (pid ${_vlp}) — подождите завершения"
				fi
				rm -f /tmp/kvas_vpn_set.lock
			fi
			if [ "$_vpn_arg" = "aggregator" ]; then
				# v655: полный vpn_progress паттерн (lock/rc/log) — иначе «код ?»
				# v665: sh -c — pid в локе = живой родитель на всё время agg_cmd_on
				rm -f /tmp/kvas_vpn_set.rc /tmp/kvas_vpn_set.log 2>/dev/null || true
				sh -c 'echo $$ > /tmp/kvas_vpn_set.lock; . /opt/apps/kvas/bin/libs/aggregator 2>/dev/null && agg_cmd_on; echo $? > /tmp/kvas_vpn_set.rc; rm -f /tmp/kvas_vpn_set.lock' \
					>/dev/null 2>&1 &
				printf '{"ok":true,"pending":true,"msg":"Aggregator: scan started..."}\n'
				return 0
			fi
			# v640: фон (как vless_new) — ручное переключение тонеля долбит дольше
			# httpd-таймаута → «Failed to fetch» в браузере. Результат через vpn_progress.
			rm -f /tmp/kvas_vpn_set.rc /tmp/kvas_vpn_set.log 2>/dev/null || true
			sh -c 'echo $$ > /tmp/kvas_vpn_set.lock; '"$KVAS_BIN"' vpn set "'"$_vpn_arg"'" > /tmp/kvas_vpn_set.log 2>&1; echo $? > /tmp/kvas_vpn_set.rc; rm -f /tmp/kvas_vpn_set.lock' \
				>/dev/null 2>&1 &
			printf '{"ok":true,"pending":true,"msg":"Переключение тонеля..."}\n'
			;;
		failover_status)
			check_token "$token"
			failover_mode=$(get_failover_mode)
			[ -z "$failover_mode" ] && failover_mode="manual"
			primary=""
			secondary=""
			interval=15
			threshold=2
			probe1="https://2ip.io"
			probe2="https://ifconfig.me"
			if [ -f "$FAILOVER_CONF" ]; then
				primary=$(grep "^PRIMARY=" "$FAILOVER_CONF" 2>/dev/null | cut -d= -f2)
				secondary=$(grep "^SECONDARY=" "$FAILOVER_CONF" 2>/dev/null | cut -d= -f2)
				tertiary=$(grep "^TERTIARY=" "$FAILOVER_CONF" 2>/dev/null | cut -d= -f2)
				interval=$(grep "^CHECK_INTERVAL=" "$FAILOVER_CONF" 2>/dev/null | cut -d= -f2)
				threshold=$(grep "^FAIL_THRESHOLD=" "$FAILOVER_CONF" 2>/dev/null | cut -d= -f2)
				_probe1=$(grep "^PROBE_URL1=" "$FAILOVER_CONF" 2>/dev/null | cut -d= -f2-)
				_probe2=$(grep "^PROBE_URL2=" "$FAILOVER_CONF" 2>/dev/null | cut -d= -f2-)
				[ -n "$_probe1" ] && probe1="$_probe1"
				[ -n "$_probe2" ] && probe2="$_probe2"
			fi
			[ -z "$primary" ] && primary="-"
			[ -z "$secondary" ] && secondary="-"
			[ -z "$tertiary" ] && tertiary=""
			[ -z "$interval" ] && interval=15
			[ -z "$threshold" ] && threshold=2
			daemon_running=$(check_failover_daemon)
			# Получаем доступные каналы из failover lib
			local _avail=""
			if [ -f /opt/apps/kvas/bin/libs/failover ]; then
				_avail=$(. /opt/apps/kvas/bin/libs/failover 2>/dev/null; get_available_channels 2>/dev/null)
			fi
			printf '{"ok":true,"enabled":"%s","primary":"%s","secondary":"%s","tertiary":"%s","interval":"%s","threshold":"%s","probe1":"%s","probe2":"%s","daemon":"%s","available":"%s"}\n' \
				"$(json_str "$failover_mode")" "$(json_str "$primary")" "$(json_str "$secondary")" "$(json_str "$tertiary")" "$interval" "$threshold" "$(json_str "$probe1")" "$(json_str "$probe2")" "$daemon_running" "$(json_str "$_avail")"
			;;
			failover)
			check_token "$token"
			cmd=$(echo "$QUERY_STRING" | sed 's/.*cmd=//; s/&.*//' 2>/dev/null)
			[ "$cmd" = "$QUERY_STRING" ] && cmd=""
			case "$cmd" in
				on|off)
					( $KVAS_BIN failover "$cmd" >/dev/null 2>&1 ) &
					json_ok "failover $cmd started"
					;;
				status)
					out=$($KVAS_BIN failover status 2>&1)
					out=$(echo "$out" | tr -d '\033\r' | sed 's/\[[0-9][0-9;]*[a-zA-Z]//g; s/\[m//g; s/\[m//g' | sed 's/\t/ /g; s/\\/\\\\/g; s/"/\\"/g; s/$/\\n/' | tr -d '\n')
					printf '{"ok":true,"data":"%s"}\n' "$out"
					;;
				set_primary)
					_val=$(echo "$QUERY_STRING" | sed 's/.*val=//; s/&token=.*//')
					_val=$(echo "$_val" | sed 's/+/ /g; s/%/\\x/g' | xargs -0 printf 2>/dev/null)
					out=$($KVAS_BIN failover set primary "$_val" 2>&1 | tr -d '\033\r\n' | sed 's/\[[0-9][0-9;]*[a-zA-Z]//g; s/\[m//g')
					json_ok "$out"
					;;
				set_secondary)
					_val=$(echo "$QUERY_STRING" | sed 's/.*val=//; s/&token=.*//')
					_val=$(echo "$_val" | sed 's/+/ /g; s/%/\\x/g' | xargs -0 printf 2>/dev/null)
					out=$($KVAS_BIN failover set secondary "$_val" 2>&1 | tr -d '\033\r\n' | sed 's/\[[0-9][0-9;]*[a-zA-Z]//g; s/\[m//g')
					json_ok "$out"
					;;
				set_tertiary)
					_val=$(echo "$QUERY_STRING" | sed 's/.*val=//; s/&token=.*//')
					_val=$(echo "$_val" | sed 's/+/ /g; s/%/\\x/g' | xargs -0 printf 2>/dev/null)
					out=$($KVAS_BIN failover set tertiary "$_val" 2>&1 | tr -d '\033\r\n' | sed 's/\[[0-9][0-9;]*[a-zA-Z]//g; s/\[m//g')
					json_ok "$out"
					;;
				set_interval)
					_val=$(echo "$QUERY_STRING" | sed 's/.*val=//; s/&token=.*//')
					case "$_val" in
						''|*[!0-9]*|0*) json_error "interval must be an integer >= 1 (seconds)" ;;
					esac
					out=$($KVAS_BIN failover set interval "$_val" 2>&1 | tr -d '\033\r\n' | sed 's/\[[0-9][0-9;]*[a-zA-Z]//g; s/\[m//g')
					json_ok "$out"
					;;
				set_threshold)
					_val=$(echo "$QUERY_STRING" | sed 's/.*val=//; s/&token=.*//')
					case "$_val" in
						''|*[!0-9]*|0*) json_error "threshold must be an integer >= 1" ;;
					esac
					out=$($KVAS_BIN failover set threshold "$_val" 2>&1 | tr -d '\033\r\n' | sed 's/\[[0-9][0-9;]*[a-zA-Z]//g; s/\[m//g')
					json_ok "$out"
					;;
				set_probe1|set_probe2)
					_val=$(echo "$QUERY_STRING" | sed 's/.*val=//; s/&token=.*//')
					_val=$(echo "$_val" | sed 's/+/ /g; s/%/\\x/g' | xargs -0 printf 2>/dev/null)
					case "$_val" in
						http://*|https://*) ;;
						*) json_error "probe url must start with http:// or https://" ;;
					esac
					_pnum="${cmd#set_probe}"
					out=$($KVAS_BIN failover set "probe${_pnum}" "$_val" 2>&1 | tr -d '\033\r\n' | sed 's/\[[0-9][0-9;]*[a-zA-Z]//g; s/\[m//g')
					json_ok "$out"
					;;
				history)
					_hf=/opt/var/log/kvas-failover-history.log
					[ ! -f "$_hf" ] && echo '{"ok":true,"items":[]}' && exit 0
					awk 'BEGIN{printf "{\"ok\":true,\"items\":["; f=1}
					{ gsub(/\r/,""); if($0=="")next; if(!f)printf ","; f=0; n=split($0,a,"|"); gsub(/\\/,"\\\\",a[1]); gsub(/"/,"\\\"",a[1]); gsub(/\\/,"\\\\",a[2]); gsub(/"/,"\\\"",a[2]); gsub(/\\/,"\\\\",a[3]); gsub(/"/,"\\\"",a[3]); gsub(/\\/,"\\\\",a[4]); gsub(/"/,"\\\"",a[4]); printf "{\"t\":\"%s\",\"from\":\"%s\",\"to\":\"%s\",\"reason\":\"%s\"}", a[1],a[2],a[3],a[4] }
					END{printf "]}\n"}' "$_hf" | tail -c 8000
					;;
				*) json_error "cmd must be on/off/status/set_primary/set_secondary/set_tertiary/set_interval/set_threshold/set_probe1/set_probe2/history" ;;
			esac
			;;
		xray_status)
			check_token "$token"
			_ver=""
			_running="false"
			if [ -x /opt/sbin/xray ]; then
				_ver=$(/opt/sbin/xray version 2>/dev/null | head -1 | sed 's/Xray //' | sed 's/ .*//')
				pidof xray >/dev/null 2>&1 && _running="true"
			fi
			printf '{"ok":true,"version":"%s","running":"%s"}\n' "$_ver" "$_running"
			;;
		xray_versions)
			check_token "$token"
			printf '{"ok":true,"versions":['
			_first=1
			curl -s --max-time 15 "https://api.github.com/repos/XTLS/Xray-core/releases" 2>/dev/null | \
				jq -r ".[0:15] | .[] | .tag_name" 2>/dev/null | while IFS= read -r _v; do
					[ -n "$_v" ] || continue
					[ $_first -eq 1 ] || printf ','
					printf '"%s"' "$_v"
					_first=0
				done
			printf ']}'
			;;
		xray_install)
			check_token "$token"
			_ver=$(echo "$QUERY_STRING" | sed 's/.*version=//; s/&token=.*//')
			_ver=$(echo "$_ver" | sed 's/+/ /g; s/%/\\x/g' | xargs -0 printf 2>/dev/null)
			[ -z "$_ver" ] && json_error "version required"
			# установка ядра xray — до 60с: фоном + vpn_progress (task=xray_install)
			rm -f /tmp/kvas_xray_inst.lock /tmp/kvas_xray_inst.rc /tmp/kvas_xray_inst.log 2>/dev/null || true
			(
				touch /tmp/kvas_xray_inst.lock
				{
					out=$($KVAS_BIN xray core "$_ver" 2>&1); rc=$?
					echo "$out"
					echo $rc > /tmp/kvas_xray_inst.rc
				} > /tmp/kvas_xray_inst.log 2>&1
				rm -f /tmp/kvas_xray_inst.lock 2>/dev/null || true
			) >/dev/null 2>&1 &
			printf '{"ok":true,"pending":true,"task":"xray_install","msg":"Установка xray..."}\n'
			;;
		awg_new)
			check_token "$token"
			_link=$(echo "$QUERY_STRING" | sed 's/.*link=//')
			_link=$(echo "$_link" | sed 's/+/ /g; s/%/\\x/g' | xargs -0 printf 2>/dev/null)
			[ -z "$_link" ] && json_error "link required"
			printf '%s' "$_link" > /tmp/kvas_awg_link.data
			# awg new — до 60с: фоном + vpn_progress (task=awg_new)
			rm -f /tmp/kvas_awg_new.lock /tmp/kvas_awg_new.rc /tmp/kvas_awg_new.log 2>/dev/null || true
			(
				touch /tmp/kvas_awg_new.lock
				{
					out=$($KVAS_BIN awg new /tmp/kvas_awg_link.data 2>&1); rc=$?
					echo "$out"
					echo $rc > /tmp/kvas_awg_new.rc
				} > /tmp/kvas_awg_new.log 2>&1
				rm -f /tmp/kvas_awg_new.lock /tmp/kvas_awg_link.data 2>/dev/null || true
			) >/dev/null 2>&1 &
			printf '{"ok":true,"pending":true,"task":"awg_new","msg":"Настройка AmneziaWG..."}\n'
			;;
		awg_new_b64)
			# URL-safe base64 контент файла (через GET)
			check_token "$token"
			# Parameter expansion — надёжнее echo|sed для длинных строк
			_rest="${QUERY_STRING#*data=}"
			_data="${_rest%%&*}"
			[ -z "$_data" ] && json_error "data required"
			# Конвертируем URL-safe base64 → стандартный
			_data=$(printf '%s' "$_data" | tr '_-' '/+')
			# Добавляем padding (=)
			_mod=$((${#_data} % 4))
			[ "$_mod" -eq 2 ] && _data="${_data}=="
			[ "$_mod" -eq 3 ] && _data="${_data}="
			# Декодируем base64 в файл
			_tmpf=/tmp/kvas_awg_b64.data
			_b64f=/tmp/kvas_awg_b64raw.$$
			printf '%s' "$_data" > "$_b64f"
			base64 -d "$_b64f" > "$_tmpf" 2>/dev/null
			rm -f "$_b64f"
			[ -s "$_tmpf" ] || json_error "base64 decode failed"
			# awg new — до 60с: фоном + vpn_progress (task=awg_new_b64)
			rm -f /tmp/kvas_awg_b64.lock /tmp/kvas_awg_b64.rc /tmp/kvas_awg_b64.log 2>/dev/null || true
			(
				touch /tmp/kvas_awg_b64.lock
				{
					out=$($KVAS_BIN awg new /tmp/kvas_awg_b64.data 2>&1); rc=$?
					[ -z "$out" ] && out="AmneziaWG настроен"
					echo "$out"
					echo $rc > /tmp/kvas_awg_b64.rc
				} > /tmp/kvas_awg_b64.log 2>&1
				rm -f /tmp/kvas_awg_b64.lock /tmp/kvas_awg_b64.data 2>/dev/null || true
			) >/dev/null 2>&1 &
			printf '{"ok":true,"pending":true,"task":"awg_new_b64","msg":"Настройка AmneziaWG..."}\n'
			;;
		awg_status)
			check_token "$token"
			_running="false"
			_installed="false"
			[ -x /opt/apps/kvas/awg/bin/wireproxy ] && _installed="true"
			[ -f /var/run/wireproxy.pid ] && kill -0 "$(cat /var/run/wireproxy.pid 2>/dev/null)" 2>/dev/null && _running="true"
			printf '{"ok":true,"installed":"%s","running":"%s"}\n' "$_installed" "$_running"
			;;
		awg_mode)
			check_token "$token"
			_profile=$(echo "$QUERY_STRING" | sed -n 's/.*[&?]profile=\([^&]*\).*/\1/p')
			_envf=/opt/apps/kvas/awg/etc/conf/env.sh
			if [ -z "$_profile" ]; then
				_cur=$(sed -n 's/^RESOURCE_PROFILE=//p' "$_envf" 2>/dev/null | head -1 | tr -d '"')
				[ -z "$_cur" ] && _cur="balanced"
				printf '{"ok":true,"profile":"%s"}\n' "$_cur"
			else
				case "$_profile" in
					eco|balanced|perf|auto) ;;
					*) json_error "unknown profile: ${_profile}" ;;
				esac
				out=$($KVAS_BIN awg mode "$_profile" 2>&1 | head -40 | tr -d '\033\r' | sed 's/\[[0-9][0-9;]*[a-zA-Z]//g; s/\[m//g' | sed 's/\t/ /g; s/\\/\\\\/g; s/"/\\"/g; s/$/\\n/' | tr -d '\n')
				_cur=$(sed -n 's/^RESOURCE_PROFILE=//p' "$_envf" 2>/dev/null | head -1 | tr -d '"')
				[ -z "$_cur" ] && _cur="$_profile"
				[ -z "$out" ] && out="Профиль установлен: ${_cur}\\n"
				printf '{"ok":true,"profile":"%s","output":"%s"}\n' "$_cur" "$out"
			fi
			;;
		awg_config)
			check_token "$token"
			if [ -f /opt/etc/awg/awg.conf ]; then
				_conf=$(cat /opt/etc/awg/awg.conf 2>/dev/null | tr -d '\033\r' | sed 's/\\/\\\\/g; s/"/\\"/g; s/\t/ /g; s/$/\\n/' | tr -d '\n')
				printf '{"ok":true,"config":"%s"}\n' "$_conf"
			else
				printf '{"ok":true,"config":""}\n'
			fi
			;;
		adguard_status)
			check_token "$token"
			_enabled=$(grep "^ADGUARD_ENABLE=" /opt/etc/kvas.conf 2>/dev/null | cut -d= -f2)
			_installed="false"
			[ -f /opt/bin/AdGuardHome ] && [ -f /opt/etc/init.d/S99adguardhome ] && _installed="true"
			_ag_yaml=/opt/etc/AdGuardHome/AdGuardHome.yaml
			[ ! -f "$_ag_yaml" ] && [ -f /opt/etc/.kvas/backup/AdGuardHome.yaml ] && _ag_yaml=/opt/etc/.kvas/backup/AdGuardHome.yaml
			_ag_port=""
			if [ -f "$_ag_yaml" ]; then
				_ag_port=$(awk '/^http:/{h=1;next} /^[a-z]/{h=0} h && $1=="address:"{n=split($2,a,":"); print a[n]; exit}' "$_ag_yaml" 2>/dev/null)
				[ -z "$_ag_port" ] && _ag_port=$(awk '/^http:/{h=1;next} /^dns:|^[a-z]/{h=0} h && /^  port:/{print $2; exit}' "$_ag_yaml" 2>/dev/null)
				[ -z "$_ag_port" ] && _ag_port=$(grep '^bind_port:' "$_ag_yaml" 2>/dev/null | head -1 | awk '{print $2}')
			fi
			case "$_ag_port" in ''|*[!0-9]*|9753|6060|53) _ag_port=8086 ;; esac
			_http="false"
			if command -v ss >/dev/null 2>&1; then
				ss -tln 2>/dev/null | grep -qE "[:.]${_ag_port}[[:space:]]" && _http="true"
			elif command -v netstat >/dev/null 2>&1; then
				netstat -tln 2>/dev/null | grep -qE "[:.]${_ag_port}[[:space:]]" && _http="true"
			fi
			if [ "$_http" = "false" ]; then
				if command -v curl >/dev/null 2>&1; then
					curl -s -o /dev/null -m 2 "http://127.0.0.1:${_ag_port}/" 2>/dev/null && _http="true"
				elif command -v wget >/dev/null 2>&1; then
					wget -q -O /dev/null -T 2 "http://127.0.0.1:${_ag_port}/" 2>/dev/null && _http="true"
				fi
			fi
			[ "$_http" = "false" ] && pidof AdGuardHome >/dev/null 2>&1 && _http="true"
			_running="false"
			[ "$_http" = "true" ] && _running="true"
			[ "$_running" = "false" ] && pidof AdGuardHome >/dev/null 2>&1 && _running="true"
			_state="off"
			if [ "$_enabled" = "true" ] && [ "$_running" = "true" ]; then
				_state="on"
			elif [ "$_enabled" = "true" ]; then
				_state="degraded"
			fi
			printf '{"ok":true,"adguard":"%s","installed":"%s","running":"%s","enabled":"%s","port":"%s"}\n' \
				"$_state" "$_installed" "$_running" "$([ "$_enabled" = "true" ] && echo true || echo false)" "$_ag_port"
			;;
		adguard_install)
			check_token "$token"
			# v640: opkg update/install до ~45с+ — обрывал httpd (Failed to fetch).
			# Фон, результат — JSON (msg/port/need_setup) в логе, опрос task=ag_install.
			rm -f /tmp/kvas_ag_inst.lock /tmp/kvas_ag_inst.rc /tmp/kvas_ag_inst.log 2>/dev/null || true
			(
				touch /tmp/kvas_ag_inst.lock
				{
					_busy=""
					[ -f /opt/tmp/opkg.lock ] && _busy="opkg busy"
					if [ -z "$_busy" ]; then
						if [ ! -f /opt/bin/AdGuardHome ]; then
							opkg update >/dev/null 2>&1
							opkg install adguardhome-go --force-maintainer >/dev/null 2>&1
						fi
						[ -f /opt/bin/AdGuardHome ] || _busy="install failed"
					fi
					if [ -z "$_busy" ]; then
						mkdir -p /opt/etc/AdGuardHome /opt/var/log /opt/var/run
						if [ -f /opt/apps/kvas/etc/init.d/S99adguard ]; then
							if [ -f /opt/etc/init.d/S99adguardhome ] && ! grep -q kvas /opt/etc/init.d/S99adguardhome 2>/dev/null; then
								mkdir -p /opt/var/backups/kvas 2>/dev/null || true
								mv /opt/etc/init.d/S99adguardhome /opt/var/backups/kvas/S99adguardhome.origin 2>/dev/null || true
							fi
							cp /opt/apps/kvas/etc/init.d/S99adguard /opt/etc/init.d/S99adguardhome
							chmod 755 /opt/etc/init.d/S99adguardhome
						fi
					fi
					if [ -n "$_busy" ]; then
						printf 'ERROR: %s\n' "$_busy"
						echo 1 > /tmp/kvas_ag_inst.rc
					elif [ -f /opt/etc/AdGuardHome/AdGuardHome.yaml ]; then
						_ag_port=$(awk '/^http:/{h=1;next} /^[a-z]/{h=0} h && $1=="address:"{n=split($2,a,":"); print a[n]; exit}' /opt/etc/AdGuardHome/AdGuardHome.yaml 2>/dev/null)
						case "$_ag_port" in ''|*[!0-9]*|9753|6060|53) _ag_port=8086 ;; esac
						printf '{"ok":true,"msg":"AdGuard Home установлен (web :%s)","port":"%s","need_setup":false}\n' "$_ag_port" "$_ag_port"
						echo 0 > /tmp/kvas_ag_inst.rc
					else
						if ! pidof AdGuardHome >/dev/null 2>&1; then
							nohup /opt/bin/AdGuardHome -c /opt/etc/AdGuardHome/AdGuardHome.yaml -l /opt/var/log/AdGuardHome.log >/dev/null 2>&1 &
							sleep 2
						fi
						_rip=$(ip -4 addr show 2>/dev/null | awk '/inet 192\.168\.|inet 10\.|inet 172\./{print $2}' | cut -d/ -f1 | head -1)
						[ -z "$_rip" ] && _rip=$(nvram get lan_ipaddr 2>/dev/null)
						[ -z "$_rip" ] && _rip=$(uci -q get network.lan.ipaddr 2>/dev/null)
						[ -z "$_rip" ] && _rip=$(hostname -I 2>/dev/null | awk '{print $1}')
						[ -z "$_rip" ] && _rip="192.168.1.1"
						printf '{"ok":true,"msg":"Пакет установлен. Настройте AdGuard в новой вкладке (порт 3000).","need_setup":true,"setup_url":"http://%s:3000","port":"3000"}\n' "$_rip"
						echo 0 > /tmp/kvas_ag_inst.rc
					fi
				} > /tmp/kvas_ag_inst.log 2>&1
				rm -f /tmp/kvas_ag_inst.lock 2>/dev/null || true
			) >/dev/null 2>&1 &
			printf '{"ok":true,"pending":true,"task":"ag_install","msg":"Установка AdGuard Home..."}\n'
			;;
		adguard_uninstall)
			check_token "$token"
			# v640: фон + vpn_progress (task=ag_uninstall), лог = текст результата
			rm -f /tmp/kvas_ag_uninst.lock /tmp/kvas_ag_uninst.rc /tmp/kvas_ag_uninst.log 2>/dev/null || true
			(
				touch /tmp/kvas_ag_uninst.lock
				{
					out=$($KVAS_BIN adguard uninstall 2>&1); rc=$?
					[ -z "$out" ] && out="AdGuard Home удален"
					printf '%s\n' "$out"
					echo $rc > /tmp/kvas_ag_uninst.rc
				} > /tmp/kvas_ag_uninst.log 2>&1
				rm -f /tmp/kvas_ag_uninst.lock 2>/dev/null || true
			) >/dev/null 2>&1 &
			printf '{"ok":true,"pending":true,"task":"ag_uninstall","msg":"Удаление AdGuard Home..."}\n'
			;;
		adguard_on)
			check_token "$token"
			_ag_yaml=/opt/etc/AdGuardHome/AdGuardHome.yaml
			[ ! -f "$_ag_yaml" ] && [ -f /opt/etc/.kvas/backup/AdGuardHome.yaml ] && {
				cp /opt/etc/.kvas/backup/AdGuardHome.yaml "$_ag_yaml" 2>/dev/null || true
			}
			rm -f /tmp/kvas_ag_on.lock /tmp/kvas_ag_on.log 2>/dev/null || true
			(
				touch /tmp/kvas_ag_on.lock
				if [ -f "$_ag_yaml" ]; then
					. /opt/apps/kvas/bin/libs/main 2>/dev/null || true
					. /opt/apps/kvas/bin/libs/vpn 2>/dev/null || true
					if [ -f /opt/apps/kvas/etc/init.d/S99adguard ]; then
						cp /opt/apps/kvas/etc/init.d/S99adguard /opt/etc/init.d/S99adguardhome 2>/dev/null || true
						chmod 755 /opt/etc/init.d/S99adguardhome 2>/dev/null || true
					fi
					if type adguardhome_setup >/dev/null 2>&1; then
						adguardhome_setup
					else
						$KVAS_BIN adguard on </dev/null
					fi
				else
					printf 'n\nn\n' | $KVAS_BIN adguard on
				fi
				rm -f /tmp/kvas_ag_on.lock 2>/dev/null || true
			) >/tmp/kvas_ag_on.log 2>&1 &
			printf '{"ok":true,"pending":true,"msg":"Запуск AdGuard..."}\n'
			;;
		adguard_off)
			check_token "$token"
			rm -f /tmp/kvas_ag_off.lock /tmp/kvas_ag_off.log 2>/dev/null || true
			(
				touch /tmp/kvas_ag_off.lock
				$KVAS_BIN adguard off
				rm -f /tmp/kvas_ag_off.lock 2>/dev/null || true
			) >/tmp/kvas_ag_off.log 2>&1 &
			printf '{"ok":true,"pending":true,"msg":"Остановка AdGuard..."}\n'
			;;
		vless_new)
			check_token "$token"
			_link=$(vless_input)
			[ -z "$_link" ] && json_error "link required"
			# Фоновый запуск: CGI отвечает сразу, результат опрашивается через vpn_progress.
			# Иначе CGI-таймаут httpd обрывает соединение («Failed to fetch» в браузере).
			rm -f /tmp/kvas_vless_new.lock /tmp/kvas_vless_new.rc /tmp/kvas_vless_new.log 2>/dev/null || true
			(
				touch /tmp/kvas_vless_new.lock
				{ printf '%s\nq\n' "$_link" | $KVAS_BIN vless new; echo $? > /tmp/kvas_vless_new.rc; } > /tmp/kvas_vless_new.log 2>&1
				rm -f /tmp/kvas_vless_new.lock 2>/dev/null || true
			) >/dev/null 2>&1 &
			printf '{"ok":true,"pending":true,"msg":"Запуск настройки VLESS..."}\n'
			;;
		hysteria_new)
			check_token "$token"
			_link=$(echo "$QUERY_STRING" | sed 's/.*link=//')
			_link=$(echo "$_link" | sed 's/+/ /g; s/%/\\x/g' | xargs -0 printf 2>/dev/null)
			[ -z "$_link" ] && json_error "link required"
			# Фоновый запуск (см. vless_new) — результат опрашивается через vpn_progress
			rm -f /tmp/kvas_hyst_new.lock /tmp/kvas_hyst_new.rc /tmp/kvas_hyst_new.log 2>/dev/null || true
			(
				touch /tmp/kvas_hyst_new.lock
				{ printf '%s\n' "$_link" | $KVAS_BIN hysteria new; echo $? > /tmp/kvas_hyst_new.rc; } > /tmp/kvas_hyst_new.log 2>&1
				rm -f /tmp/kvas_hyst_new.lock 2>/dev/null || true
			) >/dev/null 2>&1 &
			printf '{"ok":true,"pending":true,"msg":"Запуск настройки Hysteria..."}\n'
			;;
		vpn_progress)
			check_token "$token"
			_task=$(echo "$QUERY_STRING" | sed 's/.*task=//; s/&.*//')
			case "$_task" in
				vless)   _lock=/tmp/kvas_vless_new.lock; _rc=/tmp/kvas_vless_new.rc; _log=/tmp/kvas_vless_new.log ;;
				hysteria) _lock=/tmp/kvas_hyst_new.lock; _rc=/tmp/kvas_hyst_new.rc; _log=/tmp/kvas_hyst_new.log ;;
				tags_add) _lock=/tmp/kvas_tags_add.lock; _rc=/tmp/kvas_tags_add.rc; _log=/tmp/kvas_tags_add.log ;;
				tags_del) _lock=/tmp/kvas_tags_del.lock; _rc=/tmp/kvas_tags_del.rc; _log=/tmp/kvas_tags_del.log ;;
				xray_install) _lock=/tmp/kvas_xray_inst.lock; _rc=/tmp/kvas_xray_inst.rc; _log=/tmp/kvas_xray_inst.log ;;
				awg_new) _lock=/tmp/kvas_awg_new.lock; _rc=/tmp/kvas_awg_new.rc; _log=/tmp/kvas_awg_new.log ;;
				awg_new_b64) _lock=/tmp/kvas_awg_b64.lock; _rc=/tmp/kvas_awg_b64.rc; _log=/tmp/kvas_awg_b64.log ;;
				adblock_on) _lock=/tmp/kvas_adblock_on.lock; _rc=/tmp/kvas_adblock_on.rc; _log=/tmp/kvas_adblock_on.log ;;
				restore) _lock=/tmp/kvas_restore.lock; _rc=/tmp/kvas_restore.rc; _log=/tmp/kvas_restore.log ;;
				route_refresh) _lock=/tmp/kvas_route_refresh.lock; _rc=/tmp/kvas_route_refresh.rc; _log=/tmp/kvas_route_refresh.log ;;
				guest_add) _lock=/tmp/kvas_guest_add.lock; _rc=/tmp/kvas_guest_add.rc; _log=/tmp/kvas_guest_add.log ;;
				guest_del) _lock=/tmp/kvas_guest_del.lock; _rc=/tmp/kvas_guest_del.rc; _log=/tmp/kvas_guest_del.log ;;
				kvas_test) _lock=/tmp/kvas_test.lock; _rc=/tmp/kvas_test.rc; _log=/tmp/kvas_test.log ;;
				kvas_debug) _lock=/tmp/kvas_debug.lock; _rc=/tmp/kvas_debug.rc; _log=/tmp/kvas_debug.log ;;
				kvas_debug_dns) _lock=/tmp/kvas_debug_dns.lock; _rc=/tmp/kvas_debug_dns.rc; _log=/tmp/kvas_debug_dns.log ;;
				kvas_debug_iptables) _lock=/tmp/kvas_debug_ipt.lock; _rc=/tmp/kvas_debug_ipt.rc; _log=/tmp/kvas_debug_ipt.log ;;
				list2_add) _lock=/tmp/kvas_list2_add.lock; _rc=/tmp/kvas_list2_add.rc; _log=/tmp/kvas_list2_add.log ;;
				list2_del) _lock=/tmp/kvas_list2_del.lock; _rc=/tmp/kvas_list2_del.rc; _log=/tmp/kvas_list2_del.log ;;
				vpn_set) _lock=/tmp/kvas_vpn_set.lock; _rc=/tmp/kvas_vpn_set.rc; _log=/tmp/kvas_vpn_set.log ;;
				site_test) _lock=/tmp/kvas_site_test.lock; _rc=/tmp/kvas_site_test.rc; _log=/tmp/kvas_site_test.log ;;
				speed) _lock=/tmp/kvas_speed.lock; _rc=/tmp/kvas_speed.rc; _log=/tmp/kvas_speed.log ;;
				ag_install) _lock=/tmp/kvas_ag_inst.lock; _rc=/tmp/kvas_ag_inst.rc; _log=/tmp/kvas_ag_inst.log ;;
				ag_uninstall) _lock=/tmp/kvas_ag_uninst.lock; _rc=/tmp/kvas_ag_uninst.rc; _log=/tmp/kvas_ag_uninst.log ;;
				tg_test) _lock=/tmp/kvas_tg_test.lock; _rc=/tmp/kvas_tg_test.rc; _log=/tmp/kvas_tg_test.log ;;
				backup) _lock=/tmp/kvas_backup.lock; _rc=/tmp/kvas_backup.rc; _log=/tmp/kvas_backup.log ;;
				kvas_init) _lock=/tmp/kvas_init.lock; _rc=/tmp/kvas_init.rc; _log=/tmp/kvas_init.log ;;
				update) _lock=/tmp/kvas_update.lock; _rc=/tmp/kvas_update.rc; _log=/tmp/kvas_update.log ;;
				backup_dl) _lock=/tmp/kvas_bak_dl.lock; _rc=/tmp/kvas_bak_dl.rc; _log=/tmp/kvas_bak_dl.log ;;
				tg_chat) _lock=/tmp/kvas_tg_chat.lock; _rc=/tmp/kvas_tg_chat.rc; _log=/tmp/kvas_tg_chat.log ;;
				*) json_error "task required" ;;
			esac
			_running="false"
			[ -f "$_lock" ] && _running="true"
			_rc_val=""
			[ "$_running" = "false" ] && [ -f "$_rc" ] && _rc_val=$(tr -dc '0-9' < "$_rc" 2>/dev/null)
			_out=""
			# Сначала обрезаем лог (до 7500 байт), потом экранируем — иначе JSON ломается
			if [ -f "$_log" ]; then
				case "$_task" in restore) _read=tail;; *) _read=head;; esac
				_out=$($_read -c 7500 "$_log" 2>/dev/null | tr -d '\033\r' | sed 's/\[[0-9][0-9;]*[a-zA-Z]//g; s/\[m//g; s/\t/ /g; s/\\/\\\\/g; s/"/\\"/g; s/$/\\n/' | tr -d '\n')
			fi
			printf '{"ok":true,"running":%s,"rc":"%s","log":"%s"}\n' "$_running" "$_rc_val" "$_out"
			;;
		tunnel_start)
			check_token "$token"
			_iface=$(echo "$QUERY_STRING" | sed 's/.*iface=//; s/&.*//')
			_iface=$(echo "$_iface" | sed 's/+/ /g; s/%/\\x/g' | xargs -0 printf 2>/dev/null)
			[ -z "$_iface" ] && json_error "iface required"
			case "$_iface" in
				Proxy21|vless|t2s21)   out=$(rm -f /opt/var/kvas/svc.vless.disabled; $KVAS_BIN failover start >/dev/null 2>&1; run_service start /opt/etc/init.d/S24xray /opt/etc/init.d/S97xray /opt/apps/kvas/etc/init.d/S97xray 2>&1) ;;
				Proxy41|hysteria|t2s41) out=$(rm -f /opt/var/kvas/svc.hysteria.disabled; run_service start /opt/etc/init.d/S99hysteria /opt/apps/kvas/hysteria/etc/init.d/S99hysteria 2>&1) ;;
				Proxy42|awg)           out=$(rm -f /opt/var/kvas/svc.awg.disabled; $KVAS_BIN awg start 2>&1) ;;
				dnsmasq)               out=$($KVAS_BIN dnsmasq start 2>&1) ;;
				*)
					# Keenetic VPN - через RCI API
					curl -s -d '{"up":"true"}' "localhost:79/rci/interface/${_iface}" &>/dev/null
					out="Interface ${_iface} up"
					;;
			esac
			out=$(echo "$out" | tr -d '\033\r\n' | sed 's/\[[0-9][0-9;]*[a-zA-Z]//g; s/\[m//g; s/\\/\\\\/g; s/"/\\"/g')
			json_ok "$out"
			;;
		tunnel_stop)
			check_token "$token"
			_iface=$(echo "$QUERY_STRING" | sed 's/.*iface=//; s/&.*//')
			_iface=$(echo "$_iface" | sed 's/+/ /g; s/%/\\x/g' | xargs -0 printf 2>/dev/null)
			[ -z "$_iface" ] && json_error "iface required"
			case "$_iface" in
				Proxy21|vless|t2s21)   out=$(run_service stop /opt/etc/init.d/S24xray /opt/etc/init.d/S97xray /opt/apps/kvas/etc/init.d/S97xray 2>&1; mkdir -p /opt/var/kvas; touch /opt/var/kvas/svc.vless.disabled) ;;
				Proxy41|hysteria|t2s41) out=$(run_service stop /opt/etc/init.d/S99hysteria /opt/apps/kvas/hysteria/etc/init.d/S99hysteria 2>&1; mkdir -p /opt/var/kvas; touch /opt/var/kvas/svc.hysteria.disabled) ;;
				Proxy42|awg)           out=$($KVAS_BIN awg stop 2>&1; mkdir -p /opt/var/kvas; touch /opt/var/kvas/svc.awg.disabled) ;;
				dnsmasq)               out=$($KVAS_BIN dnsmasq stop 2>&1) ;;
				*)
					curl -s -d '{"down":"true"}' "localhost:79/rci/interface/${_iface}" &>/dev/null
					out="Interface ${_iface} down"
					;;
			esac
			out=$(echo "$out" | tr -d '\033\r\n' | sed 's/\[[0-9][0-9;]*[a-zA-Z]//g; s/\[m//g; s/\\/\\\\/g; s/"/\\"/g')
			json_ok "$out"
			;;
		tunnel_restart)
			check_token "$token"
			_iface=$(echo "$QUERY_STRING" | sed 's/.*iface=//; s/&.*//')
			_iface=$(echo "$_iface" | sed 's/+/ /g; s/%/\\x/g' | xargs -0 printf 2>/dev/null)
			[ -z "$_iface" ] && json_error "iface required"
			case "$_iface" in
				Proxy21|vless|t2s21)   out=$(rm -f /opt/var/kvas/svc.vless.disabled; run_service restart /opt/etc/init.d/S24xray /opt/etc/init.d/S97xray /opt/apps/kvas/etc/init.d/S97xray 2>&1) ;;
				Proxy41|hysteria|t2s41) out=$(rm -f /opt/var/kvas/svc.hysteria.disabled; run_service restart /opt/etc/init.d/S99hysteria /opt/apps/kvas/hysteria/etc/init.d/S99hysteria 2>&1) ;;
				Proxy42|awg)           out=$(rm -f /opt/var/kvas/svc.awg.disabled; $KVAS_BIN awg restart 2>&1) ;;
				dnsmasq)               out=$($KVAS_BIN dnsmasq restart 2>&1) ;;
				*)
					json_error "restart not supported for ${_iface}"
					;;
			esac
			out=$(echo "$out" | tr -d '\033\r\n' | sed 's/\[[0-9][0-9;]*[a-zA-Z]//g; s/\[m//g; s/\\/\\\\/g; s/"/\\"/g')
			json_ok "$out"
			;;
		kvas_list)
			check_token "$token"
			# Download kvas.list
			if [ -f "$KVAS_LIST" ]; then
				printf "HTTP/1.0 200 OK\r\nContent-Type: text/plain\r\nContent-Disposition: attachment; filename=\"kvas.list\"\r\n\r\n"
				cat "$KVAS_LIST"
			else
				printf "HTTP/1.0 404 Not Found\r\nContent-Type: text/plain\r\n\r\nFile not found"
			fi
			return
			;;
		kvas_list_upload)
			check_token "$token"
			# Upload kvas.list — content is in POST body
			# For now, just return current list
			if [ -f "$KVAS_LIST" ]; then
				local count=$(wc -l < "$KVAS_LIST" 2>/dev/null || echo 0)
				json_ok "list has $count entries"
			else
				json_ok "list is empty"
			fi
			;;
		update)
			check_token "$token"
			# v640: update+init долго (обновление списков, перезапуск) — фон + vpn_progress (task=update)
			rm -f /tmp/kvas_update.lock /tmp/kvas_update.rc /tmp/kvas_update.log 2>/dev/null || true
			(
				touch /tmp/kvas_update.lock
				{
					out=$($KVAS_BIN update 2>&1; $KVAS_BIN init 2>&1); rc=$?
					if [ $rc -ne 0 ]; then
						printf 'update failed: %s\n' "$out"
					else
						printf 'update done\n'
					fi
					echo $rc > /tmp/kvas_update.rc
				} > /tmp/kvas_update.log 2>&1
				rm -f /tmp/kvas_update.lock 2>/dev/null || true
			) >/dev/null 2>&1 &
			printf '{"ok":true,"pending":true,"task":"update","msg":"Обновление KVAS..."}\n'
			;;
		kvas_init)
			check_token "$token"
			# v640: init перезапускает сервисы и тянет (до ~60с+) — фон + vpn_progress (task=kvas_init)
			rm -f /tmp/kvas_init.lock /tmp/kvas_init.rc /tmp/kvas_init.log 2>/dev/null || true
			(
				touch /tmp/kvas_init.lock
				{
					out=$($KVAS_BIN init 2>&1); rc=$?
					if [ $rc -ne 0 ]; then
						printf 'init failed: %s\n' "$out"
					else
						printf 'kvas init done\n'
					fi
					echo $rc > /tmp/kvas_init.rc
				} > /tmp/kvas_init.log 2>&1
				rm -f /tmp/kvas_init.lock 2>/dev/null || true
			) >/dev/null 2>&1 &
			printf '{"ok":true,"pending":true,"task":"kvas_init","msg":"Перезапуск KVAS..."}\n'
			;;
		upgrade)
			check_token "$token"
			out=$(printf '1\n' | $KVAS_BIN upgrade 2>&1 | head -400 | tr -d '\033\r' | sed 's/\[[0-9][0-9;]*[a-zA-Z]//g; s/\[m//g' | sed 's/\t/ /g; s/\\/\\\\/g; s/"/\\"/g; s/$/\\n/' | tr -d '\n')
			$KVAS_BIN monitor web stop >/dev/null 2>&1
			sleep 1
			$KVAS_BIN monitor web start >/dev/null 2>&1 &
			sleep 2
			printf '{"ok":true,"output":"%s"}\n' "$out"
			;;
		rollback)
			check_token "$token"
			# rollback: 1=репозиторий, 2=предыдущая версия из списка
			out=$(printf '1\n2\n' | $KVAS_BIN upgrade rollback 2>&1 | head -400 | tr -d '\033\r' | sed 's/\[[0-9][0-9;]*[a-zA-Z]//g; s/\[m//g' | sed 's/\t/ /g; s/\\/\\\\/g; s/"/\\"/g; s/$/\\n/' | tr -d '\n')
			$KVAS_BIN monitor web stop >/dev/null 2>&1
			sleep 1
			$KVAS_BIN monitor web start >/dev/null 2>&1 &
			sleep 2
			printf '{"ok":true,"output":"%s"}\n' "$out"
			;;
		check_update)
			check_token "$token"
			update_info=$(check_updates 2>/dev/null)
			printf '{"ok":true,"update":"%s"}\n' "$(json_str "$update_info")"
			;;
		opkg)
			check_token "$token"
			cmd=$(echo "$QUERY_STRING" | sed 's/.*cmd=//; s/&.*//' 2>/dev/null)
			[ "$cmd" = "$QUERY_STRING" ] && cmd=""
			case "$cmd" in
				mirror_status)
					# v687: opkg читает src/gz из /opt/etc/opkg.conf И /opt/etc/opkg.d/*.conf.
					# Раньше смотрели только opkg.conf: после обновления entware рабочие
					# URL уезжают в opkg.d, а в opkg.conf остаётся/возвращается официальный
					# → Web UI писал «nju», а opkg ходил на официальный (жалоба: зеркало
					# «слетает», UI врёт). Собираем ВСЕ src/gz и дедуплицируем.
					_conf=/opt/etc/opkg.conf
					_allsrc=$( { grep '^src/gz ' "$_conf" 2>/dev/null; cat /opt/etc/opkg.d/*.conf 2>/dev/null | grep '^src/gz '; } | awk '{print $3}' | sort -u)
					_src1=$(echo "${_allsrc}" | grep -v '^$' | head -1)
					_mirror="custom"
					_has_nju=false
					_has_off=false
					for _u in ${_allsrc}; do
						case "$_u" in
							*mirrors.nju.edu.cn*) _has_nju=true ;;
							*bin.entware.net*|*pkg.entware.net*) _has_off=true ;;
						esac
					done
					# официальный приоритет: он «перетирает» зеркало при opkg update
					if [ "${_has_off}" = "true" ]; then
						_mirror="official"
					elif [ "${_has_nju}" = "true" ]; then
						_mirror="nju"
					fi
					_lock_pids=$(ps w 2>/dev/null | grep -E 'opkg (update|install|remove)|wget .*opkg' | grep -v grep | awk '{print $1}' | tr '\n' ' ')
					_lock="free"
					{ [ -f /opt/tmp/opkg.lock ] || [ -n "$_lock_pids" ]; } && _lock="busy"
					printf '{"ok":true,"mirror":"%s","src":"%s","nju":%s,"official":%s,"lock":"%s","lock_pids":"%s"}\n' \
						"$_mirror" "$(json_str "${_allsrc}" | tr '\n' ' ')" "${_has_nju}" "${_has_off}" \
						"$_lock" "$(json_str "$_lock_pids")"
					;;
				mirror_set)
					val=$(echo "$QUERY_STRING" | sed 's/.*val=//; s/&token=.*//')
					# v687: зеркало пишется в opkg.conf И opkg.d/*.conf — иначе opkg
					# читает src/gz из opkg.d и выбор не применяется (UI врёт).
					_conf_files="/opt/etc/opkg.conf"
					[ -d /opt/etc/opkg.d ] && _conf_files="${_conf_files} /opt/etc/opkg.d/"*.conf
					# v638: зеркало только по http — busybox wget на Keenetic собран без SSL
					# и отказывается качать https:// («wget: not an http or ftp url»)
					case "$val" in
						nju)
							for _f in ${_conf_files}; do
								[ -f "$_f" ] || continue
								sed -i 's|http://bin\.entware\.net|http://mirrors.nju.edu.cn/entware|g' "$_f"
								sed -i 's|http://pkg\.entware\.net|http://mirrors.nju.edu.cn/entware|g' "$_f"
								# уже переключённый https → конвертируем в рабочий http
								sed -i 's|https://mirrors\.nju\.edu\.cn/entware|http://mirrors.nju.edu.cn/entware|g' "$_f"
							done
							;;
						official)
							for _f in ${_conf_files}; do
								[ -f "$_f" ] || continue
								sed -i 's|https://mirrors\.nju\.edu\.cn/entware|http://bin.entware.net|g' "$_f"
								sed -i 's|http://mirrors\.nju\.edu\.cn/entware|http://bin.entware.net|g' "$_f"
							done
							;;
						*) json_error "val must be nju|official" ;;
					esac
					# v687: запоминаем выбор — postinst/upgrade пере-применяет его,
					# чтобы entware-обновление не «слетало» обратно на официальный.
					if [ "${val}" = "nju" ] || [ "${val}" = "official" ]; then
						grep -q '^ENTWARE_MIRROR=' "${KVAS_CONF_FILE}" 2>/dev/null \
							&& sed -i "s|^ENTWARE_MIRROR=.*|ENTWARE_MIRROR=${val}|" "${KVAS_CONF_FILE}" \
							|| printf 'ENTWARE_MIRROR=%s\n' "${val}" >> "${KVAS_CONF_FILE}"
					fi
					out=$( { grep '^src/gz ' /opt/etc/opkg.conf 2>/dev/null; cat /opt/etc/opkg.d/*.conf 2>/dev/null | grep '^src/gz '; } | awk '{print $3}' | sort -u | tr '\n' ' ')
					json_ok "mirror: $out"
					;;
				lock_clear)
					# осознанное действие: убиваем зависшие opkg/wget (недоступный feed держит lock)
					for _p in $(ps w 2>/dev/null | grep -E 'opkg (update|install|remove)|wget .*opkg' | grep -v grep | awk '{print $1}'); do
						kill -9 "$_p" 2>/dev/null
					done
					rm -f /opt/tmp/opkg.lock 2>/dev/null
					rm -rf /opt/tmp/opkg-* 2>/dev/null
					json_ok "lock cleared"
					;;
				*) json_error "cmd must be mirror_status|mirror_set|lock_clear" ;;
			esac
			;;
		backup)
			check_token "$token"
			# v640: фон + vpn_progress (task=backup), лог = текст результата
			( set -C; : > /tmp/kvas_backup.lock ) 2>/dev/null || json_error 'Копия уже создаётся'
			rm -f /tmp/kvas_backup.rc /tmp/kvas_backup.log
			(
				{
					_out=$($KVAS_BIN backup 2>&1)
					_rc=$?
					_out=$(printf '%s' "$_out" | tr -d '\033\r\n' | sed 's/\[[0-9][0-9;]*[a-zA-Z]//g; s/\[m//g')
					[ $_rc -ne 0 ] && printf 'backup failed: %s\n' "$_out"
					[ $_rc -eq 0 ] && printf '%s\n' "$_out"
					echo $_rc > /tmp/kvas_backup.rc
				} > /tmp/kvas_backup.log 2>&1
				rm -f /tmp/kvas_backup.lock 2>/dev/null || true
			) >/dev/null 2>&1 &
			printf '{"ok":true,"pending":true,"task":"backup","msg":"Создание резервной копии..."}\n'
			;;
		restore)
			check_token "$token"
			path=$(printf '%s' "$QUERY_STRING" | tr '&' '\n' | sed -n 's/^path=//p' | head -1)
			# пустой path → последний каталог; если его нет — ошибка
			if [ -z "$path" ]; then
				path=$(ls -dt /opt/kvas_backup_* 2>/dev/null | head -1)
				[ -z "$path" ] && json_error "Нет резервных копий"
			fi
			printf '%s\n' "$path" | grep -Eq '^/opt/kvas_backup_[a-zA-Z0-9_-]+$' || json_error 'Неверный каталог бэкапа'
			[ -d "$path" ] || json_error "Каталог бэкапа не найден: $path"
			start_restore "$path"
			;;
		backup_download)
			check_token "$token"
			# v640: kvas backup + tar — фон + vpn_progress (task=backup_dl),
			# лог = JSON {url,name,files} для рендера на клиенте
			( set -C; : > /tmp/kvas_bak_dl.lock ) 2>/dev/null || json_error 'Архив уже создаётся'
			rm -f /tmp/kvas_bak_dl.rc /tmp/kvas_bak_dl.log
			(
				umask 077
				{
					_result=$("$KVAS_BIN" backup 2>&1); _rc=$?
					_dir=$(printf '%s\n' "$_result" | sed -n 's/^Резервная копия сохранена: //p' | tail -1)
					_name=${_dir##*/}
					_archive=/opt/.$_name.tar.gz
					if [ "$_rc" != 0 ] || [ ! -d "$_dir" ]; then
						printf 'Ошибка создания копии: %s\n' "$_result"
						echo 1 > /tmp/kvas_bak_dl.rc
					elif ! tar -czf "$_archive.tmp" -C /opt "$_name" || ! mv -f "$_archive.tmp" "$_archive"; then
						rm -f "$_archive.tmp"
						echo 'Не удалось создать архив'
						echo 1 > /tmp/kvas_bak_dl.rc
					elif [ "$(wc -c < "$_archive")" -gt 268435456 ]; then
						rm -f "$_archive"
						echo "Архив больше 256 МиБ. Локальная копия: $_dir"
						echo 1 > /tmp/kvas_bak_dl.rc
					else
						_files=$(ls -1 "$_dir")
						printf '{"ok":true,"url":"/cgi-bin/manage.sh?action=backup_file&id=%s","name":"%s","files":"%s"}\n' "$_name" "$_name" "$(json_str "$_files")"
						echo 0 > /tmp/kvas_bak_dl.rc
					fi
				} > /tmp/kvas_bak_dl.log 2>&1
				rm -f /tmp/kvas_bak_dl.lock 2>/dev/null || true
			) >/dev/null 2>&1 &
			printf '{"ok":true,"pending":true,"task":"backup_dl","msg":"Создание архива..."}\n'
			;;
		backup_file|backup_cleanup)
			check_token "$token"
			_id=$(printf '%s' "$QUERY_STRING" | sed 's/.*&id=//;s/&.*//')
			printf '%s\n' "$_id" | grep -Eq '^kvas_backup_[0-9_-]+$' || json_error 'Неверное имя архива'
			_archive=/opt/.$_id.tar.gz
			if [ "$action" = backup_cleanup ]; then
				rm -f "$_archive" /opt/apps/kvas/bin/monitor/www/kvas_backup.tar.gz || json_error 'Ошибка удаления архива'
				json_ok 'cleaned'
			fi
			[ "$KVAS_DOWNLOAD" = 1 ] && [ -s "$_archive" ] || json_error 'Архив не найден'
			printf 'HTTP/1.0 200 OK\r\nContent-Type: application/gzip\r\nContent-Disposition: attachment; filename="%s.tar.gz"\r\nCache-Control: no-store\r\nContent-Length: %s\r\n\r\n' "$_id" "$(wc -c < "$_archive")"
			cat "$_archive"
			;;
		restore_upload)
			check_token "$token"
			_post_file="${KVAS_POST_BODY:-}"
			[ -z "$_post_file" ] && json_error "no POST body"
			[ -s "$_post_file" ] || json_error "empty body"
			# безопасно: распаковываем во временный каталог, ищем kvas_backup_*, потом ставим
			[ ! -f /tmp/kvas_restore.lock ] || json_error 'Восстановление уже выполняется'
			. /opt/apps/kvas/bin/libs/backup
			backup_archive_check "$_post_file" 2>/dev/null || json_error 'Неверный архив или превышен лимит распаковки 1 ГиБ'
			_utmp=$(mktemp -d /opt/.kvas_restore_XXXXXX) || json_error 'Нет места для распаковки'
			if ! tar -xzf "$_post_file" -C "$_utmp" 2>/dev/null; then
				rm -rf "$_utmp" "$_post_file"
				json_error "archive extract failed (не tar.gz?)"
			fi
			rm -f "$_post_file"
			_dir=$(find "$_utmp" -maxdepth 3 -type d \( -name 'kvas_backup_*' -o -name kvas_uninstall_backup -o -name snapshot \) 2>/dev/null)
			if [ -z "$_dir" ]; then
				# архив без родительской папки — файлы прямо в _utmp
				if [ -f "$_utmp/kvas.conf" ] || [ -f "$_utmp/kvas.list" ] || [ -f "$_utmp/hysteria" ]; then
					_dir="$_utmp"
				fi
			fi
			[ -z "$_dir" ] && { rm -rf "$_utmp"; json_error "extract failed: нет kvas_backup_* и нет kvas.conf/kvas.list"; }
			# переименовываем в свежий /opt/kvas_backup_* чтобы restore нашёл его
			backup_verify "$_dir" >/dev/null 2>&1 || { rm -rf "$_utmp"; json_error 'Архив повреждён или не содержит файлов КВАС'; }
			chmod 700 "$_dir" || { rm -rf "$_utmp"; json_error 'Не удалось ограничить доступ к копии'; }
			start_restore "$_dir" "$_utmp"
			;;
		parental_list)
			check_token "$token"
			_out=""
			_now=$(date +%s)
			if [ -f "$PARENTAL_LIST" ]; then
				while IFS= read -r _d; do
					[ -z "$_d" ] && continue
					case "$_d" in \#*) continue ;; esac
					_e=$(parental_exp_epoch "$_d")
					if [ -z "$_e" ]; then
						_s="forever"; _t=0
					elif [ "$_now" -lt "$_e" ]; then
						_s="on"; _t=$_e
					else
						_s="expired"; _t=$_e
					fi
					_de=$(printf '%s' "$_d" | sed 's/\\/\\\\/g; s/"/\\"/g')
					_out="${_out}${_out:+,}{\"d\":\"${_de}\",\"t\":${_t},\"s\":\"${_s}\"}"
				done < "$PARENTAL_LIST"
			fi
			printf '{"ok":true,"sites":[%s]}\n' "$_out"
			;;
		parental_add)
			check_token "$token"
			domain=$(urldecode "$(echo "$QUERY_STRING" | sed 's/.*domain=//; s/&.*//' 2>/dev/null)")
			[ "$domain" = "$QUERY_STRING" ] && domain=""
			[ -z "$domain" ] && json_error "domain required"
			domain=$(echo "$domain" | sed 's|^[a-zA-Z][a-zA-Z0-9+.-]*://||; s|^www\.||; s|/.*$||; s|[[:space:]]||g; s|\.$||')
			[ -z "$domain" ] && json_error "domain required"
			until_hm=$(echo "$QUERY_STRING" | sed 's/.*until=//; s/&.*//' 2>/dev/null)
			[ "$until_hm" = "$QUERY_STRING" ] && until_hm=""
			[ -n "$until_hm" ] && until_hm=$(urldecode "$until_hm")
			_temp_until=""
			if echo "$until_hm" | grep -qE '^[0-9]{1,2}:[0-9]{2}$'; then
				_th=$(echo "$until_hm" | cut -d: -f1 | sed 's/^0*\([0-9]\)/\1/;s/^$/0/')
				_tm=$(echo "$until_hm" | cut -d: -f2 | sed 's/^0*\([0-9]\)/\1/;s/^$/0/')
				[ "$_th" -gt 23 ] 2>/dev/null && _th=23
				[ "$_tm" -gt 59 ] 2>/dev/null && _tm=59
				# Эпоха — без GNU date (busybox-совместимо)
				_now=$(date +%s)
				_now_s=$((_now % 86400))
				_t_s=$((_th * 3600 + _tm * 60))
				if [ "$_t_s" -le "$_now_s" ]; then
					_temp_until=$((_now + 86400 - _now_s + _t_s))
				else
					_temp_until=$((_now - _now_s + _t_s))
				fi
			fi
			mkdir -p /opt/etc/adblock
			touch "$PARENTAL_LIST"
			_dre=$(parental_re "$domain")
			# мастер-реестр: домен остаётся навсегда (не удаляется по expiry)
			grep -qxF "$domain" "$PARENTAL_LIST" || echo "$domain" >> "$PARENTAL_LIST"
			# upsert срока: пусто = навсегда (запись о сроке удаляем)
			[ -f /opt/etc/adblock/temporary.list ] && sed -i "/^${_dre}|/d" /opt/etc/adblock/temporary.list 2>/dev/null
			if [ -n "$_temp_until" ]; then
				echo "$domain|$_temp_until" >> /opt/etc/adblock/temporary.list
			fi
			parental_sync_ads "$domain"
			parental_regen
			parental_dns_apply
			if [ -f /opt/etc/AdGuardHome/AdGuardHome.yaml ] && grep -q 'kvas.ipset' /opt/etc/AdGuardHome/AdGuardHome.yaml 2>/dev/null; then
				if /opt/etc/init.d/S99adguardhome status 2>/dev/null | grep -qi alive; then
					if [ -f /opt/apps/kvas/bin/libs/vpn ]; then
						( . /opt/apps/kvas/bin/libs/main 2>/dev/null; . /opt/apps/kvas/bin/libs/vpn 2>/dev/null
						  type add_host_to_adguard >/dev/null 2>&1 && add_host_to_adguard "$domain" >/dev/null 2>&1
						) || true
					fi
				fi
			fi
			if [ -n "$_temp_until" ]; then
				_msg="$domain — до $(date -d "@${_temp_until}" '+%Y-%m-%d %H:%M' 2>/dev/null || echo "$until_hm") (блокируется домен и поддомены)"
			else
				_msg="$domain — навсегда (блокируется домен и поддомены)"
			fi
			tg_notify parental_add "$_msg"
			json_ok "$_msg"
		;;
		parental_del)
			check_token "$token"
			domain=$(urldecode "$(echo "$QUERY_STRING" | sed 's/.*domain=//; s/&.*//' 2>/dev/null)")
			[ "$domain" = "$QUERY_STRING" ] && domain=""
			# нормализация — один в один как в parental_add (scheme/www/путь/пробелы/конечная точка)
			domain=$(echo "$domain" | sed 's|^[a-zA-Z][a-zA-Z0-9+.-]*://||; s|^www\.||; s|/.*$||; s|[[:space:]]||g; s|\.$||')
			[ -z "$domain" ] && json_error "domain required"
			_found=false
			if [ -f "$PARENTAL_LIST" ] && grep -qxF "$domain" "$PARENTAL_LIST" 2>/dev/null; then
				_found=true
				# точное удаление строки без regex-сюрпризов (awk), затем верификация
				awk -v d="$domain" '$0!=d' "$PARENTAL_LIST" > "${PARENTAL_LIST}.$$" \
					&& cat "${PARENTAL_LIST}.$$" > "$PARENTAL_LIST"
				rm -f "${PARENTAL_LIST}.$$"
			fi
			if [ -f "$PARENTAL_TMP" ]; then
				awk -F'|' -v d="$domain" '$1!=d' "$PARENTAL_TMP" > "${PARENTAL_TMP}.$$" \
					&& cat "${PARENTAL_TMP}.$$" > "$PARENTAL_TMP"
				rm -f "${PARENTAL_TMP}.$$"
			fi
			[ "${_found}" = "false" ] && json_error "$domain не найден в реестре"
			if grep -qxF "$domain" "$PARENTAL_LIST" 2>/dev/null; then
				json_error "$domain: не удалось удалить из реестра"
			fi
			parental_unblock_exact "$domain"
			parental_regen
			parental_dns_apply
			tg_notify parental_del "$domain удалён из реестра"
			json_ok "$domain удалён из реестра"
		;;
		parental_expire_tick)
			check_token "$token"
			_removed=0
			_names=""
			if [ -f /opt/etc/adblock/temporary.list ]; then
				_now=$(date +%s)
				while IFS='|' read -r _d _exp; do
					[ -z "$_d" ] && continue
					case "$_exp" in
						''|*[!0-9]*) _exp_s=$(date -d "$_exp" +%s 2>/dev/null || echo 0) ;;
						*) _exp_s=$_exp ;;
					esac
					[ "$_exp_s" -gt 0 ] 2>/dev/null || continue
					[ "$_now" -ge "$_exp_s" ] || continue
					# снимаем блокировку, домен остаётся в реестре (status=expired)
					parental_unblock_exact "$_d"
					_removed=$((_removed+1))
					_names="${_names}${_names:+, }${_d}"
				done < /opt/etc/adblock/temporary.list
				if [ "$_removed" -gt 0 ]; then
					parental_regen
					parental_dns_apply
					tg_notify parental_expire "Истёк срок блокировки (${_removed}): ${_names}"
				fi
			fi
			printf '{"ok":true,"removed":%s}\n' "$_removed"
		;;
		adblock_status)
			check_token "$token"
			if grep -q "addn-hosts=/opt/etc/adblock/ads.kvas.list" /opt/etc/dnsmasq.conf 2>/dev/null; then
				echo '{"ok":true,"adblock":"on"}'
			else
				echo '{"ok":true,"adblock":"off"}'
			fi
			;;
		adblock_on)
			check_token "$token"
			mkdir -p /opt/etc/adblock/parental.d
			if ! grep -q "addn-hosts=/opt/etc/adblock/ads.kvas.list" /opt/etc/dnsmasq.conf 2>/dev/null; then
				echo "addn-hosts=/opt/etc/adblock/ads.kvas.list" >> /opt/etc/dnsmasq.conf
			fi
			if ! grep -q "hostsdir=/opt/etc/adblock/parental.d" /opt/etc/dnsmasq.conf 2>/dev/null; then
				echo "hostsdir=/opt/etc/adblock/parental.d" >> /opt/etc/dnsmasq.conf
			fi
			# первая сборка списков adblock + parental + restart dnsmasq — долго:
			# фоном + vpn_progress (task=adblock_on); конфиг правится синхронно выше
			rm -f /tmp/kvas_adblock_on.lock /tmp/kvas_adblock_on.rc /tmp/kvas_adblock_on.log 2>/dev/null || true
			(
				touch /tmp/kvas_adblock_on.lock
				{
					[ -f /opt/etc/adblock/ads.kvas.list ] || sh /opt/apps/kvas/bin/main/adblock
					parental_regen
					/opt/etc/init.d/S56dnsmasq restart >/dev/null 2>&1
					echo 0 > /tmp/kvas_adblock_on.rc
				} > /tmp/kvas_adblock_on.log 2>&1
				rm -f /tmp/kvas_adblock_on.lock 2>/dev/null || true
			) >/dev/null 2>&1 &
			printf '{"ok":true,"pending":true,"task":"adblock_on","msg":"Включение Adblock..."}\n'
		;;
adblock_off)
			check_token "$token"
			sed -i '/addn-hosts=\/opt\/etc\/adblock\/ads.kvas.list/d; /hostsdir=\/opt\/etc\/adblock\/parental.d/d' /opt/etc/dnsmasq.conf 2>/dev/null
			/opt/etc/init.d/S56dnsmasq restart >/dev/null 2>&1
			echo '{"ok":true,"msg":"Adblock выключен"}' 
		;;
		route_status)
			check_token "$token"
			route_full=$(grep "^route_full_ip=" "$KVAS_CONF_FILE" 2>/dev/null | cut -d= -f2 | tr '+' ' ')
			route_list=$(grep "^route_by_list_ip=" "$KVAS_CONF_FILE" 2>/dev/null | cut -d= -f2 | tr '+' ' ')
			route_exclude=$(grep "^route_excluded_ip=" "$KVAS_CONF_FILE" 2>/dev/null | cut -d= -f2 | tr '+' ' ')
			route_exclude_dom=$(grep "^route_excluded_domains=" "$KVAS_CONF_FILE" 2>/dev/null | cut -d= -f2 | tr '+' ' ')
			[ -n "$route_exclude_dom" ] && route_exclude="${route_exclude} ${route_exclude_dom}"
			route_guest=$(grep "^INFACE_GUEST_ENT=" "$KVAS_CONF_FILE" 2>/dev/null | cut -d= -f2)
			# Get device names from DHCP for descriptions
			devs=$(curl -s "127.0.0.1:79/rci/show/ip/dhcp/bindings" 2>/dev/null | jq -r '.lease[] | "\(.ip)|\(.name)"' 2>/dev/null)
			_resolve_names() {
				local result=""
				for _ip in $1; do
					_name=$(echo "$devs" | grep -F "${_ip}|" | head -1 | cut -d'|' -f2)
					[ -n "$_name" ] && result="$result $_ip ($_name)" || result="$result $_ip"
				done
				echo "$result" | sed 's/^ //'
			}
			route_full=$(_resolve_names "$route_full")
			route_list=$(_resolve_names "$route_list")
			route_exclude=$(_resolve_names "$route_exclude")
			printf '{"ok":true,"full":"%s","list":"%s","exclude":"%s","guest_nets":"%s"}\n' \
				"$(json_str "$route_full")" "$(json_str "$route_list")" "$(json_str "$route_exclude")" "$(json_str "$route_guest")"
			;;
		route_list)
			check_token "$token"
			route_full=$(grep "^route_full_ip=" "$KVAS_CONF_FILE" 2>/dev/null | cut -d= -f2 | tr '+' ' ')
			route_list=$(grep "^route_by_list_ip=" "$KVAS_CONF_FILE" 2>/dev/null | cut -d= -f2 | tr '+' ' ')
			route_exclude=$(grep "^route_excluded_ip=" "$KVAS_CONF_FILE" 2>/dev/null | cut -d= -f2 | tr '+' ' ')
			route_exclude_dom=$(grep "^route_excluded_domains=" "$KVAS_CONF_FILE" 2>/dev/null | cut -d= -f2 | tr '+' ' ')
			printf '{"ok":true,"routes":['
			first=1
			for ip in $route_full; do
				[ -z "$ip" ] && continue
				[ "$first" -eq 0 ] && printf ','
				first=0
				printf '{"type":"full","ip":"%s"}' "$ip"
			done
			for ip in $route_list; do
				[ -z "$ip" ] && continue
				[ "$first" -eq 0 ] && printf ','
				first=0
				printf '{"type":"list","ip":"%s"}' "$ip"
			done
			for ip in $route_exclude; do
				[ -z "$ip" ] && continue
				[ "$first" -eq 0 ] && printf ','
				first=0
				printf '{"type":"exclude","ip":"%s"}' "$ip"
			done
			for ip in $route_exclude_dom; do
				[ -z "$ip" ] && continue
				[ "$first" -eq 0 ] && printf ','
				first=0
				printf '{"type":"exclude","ip":"%s"}' "$ip"
			done
			echo ']}'
			;;
		route_add)
			check_token "$token"
			type=$(echo "$QUERY_STRING" | sed 's/.*type=//; s/&.*//' 2>/dev/null)
			ip=$(echo "$QUERY_STRING" | sed 's/.*ip=//; s/&.*//; s/+/ /g; s/%2B/+/gi; s/%2F/\//gi; s/%20/ /g' 2>/dev/null)
			[ -z "$ip" ] && json_error "ip required"
			case "$type" in
				full) key="route_full_ip" ;;
				list) key="route_by_list_ip" ;;
				exclude)
					# IP -> route_excluded_ip, домен -> route_excluded_domains
					# (домен генерирует ipset=/domain/KVAS_DESTINATION_EXCLUDED)
					if echo "$ip" | grep -qE '^([0-9]{1,3}\.){3}[0-9]{1,3}$'; then
						key="route_excluded_ip"
					else
						key="route_excluded_domains"
					fi
					;;
				*) json_error "type must be full, list, or exclude" ;;
			esac
			current=$(grep "^${key}=" "$KVAS_CONF_FILE" 2>/dev/null | cut -d= -f2)
			if echo "$current" | tr '+' '\n' | grep -Fxq "$ip"; then
				json_ok "already exists"
			else
				[ -n "$current" ] && current="${current}+${ip}" || current="$ip"
				sed -i "/^${key}=/d" "$KVAS_CONF_FILE" 2>/dev/null
				echo "${key}=${current}" >> "$KVAS_CONF_FILE"
				# defer=1 — отложить refresh (массовое добавление: один refresh в конце)
				_defer=0
				case "$QUERY_STRING" in *defer=1*) _defer=1;; esac
				if [ "$_defer" -eq 1 ] || $KVAS_BIN route refresh >> /tmp/kvas-route-refresh.log 2>&1; then
					json_ok "added $ip to $type"
				else
					json_error "route refresh failed, see /tmp/kvas-route-refresh.log"
				fi
			fi
			;;
		route_del)
			check_token "$token"
			type=$(echo "$QUERY_STRING" | sed 's/.*type=//; s/&.*//' 2>/dev/null)
			ip=$(echo "$QUERY_STRING" | sed 's/.*ip=//; s/&.*//; s/+/ /g; s/%2B/+/gi; s/%2F/\//gi; s/%20/ /g' 2>/dev/null)
			[ -z "$ip" ] && json_error "ip required"
			case "$type" in
				full) key="route_full_ip" ;;
				list) key="route_by_list_ip" ;;
				exclude)
					if echo "$ip" | grep -qE '^([0-9]{1,3}\.){3}[0-9]{1,3}$'; then
						key="route_excluded_ip"
					else
						key="route_excluded_domains"
					fi
					;;
				*) json_error "type must be full, list, or exclude" ;;
			esac
			current=$(grep "^${key}=" "$KVAS_CONF_FILE" 2>/dev/null | cut -d= -f2)
			if ! echo "$current" | tr '+' '\n' | grep -Fxq "$ip"; then
				json_ok "not found"
			else
				new_list=$(echo "$current" | tr '+' '\n' | grep -v "^${ip}$" | tr '\n' '+' | sed 's/+$//')
				sed -i "/^${key}=/d" "$KVAS_CONF_FILE" 2>/dev/null
				[ -n "$new_list" ] && echo "${key}=${new_list}" >> "$KVAS_CONF_FILE"
				if $KVAS_BIN route refresh >> /tmp/kvas-route-refresh.log 2>&1; then
					json_ok "removed $ip from $type"
				else
					json_error "route refresh failed, see /tmp/kvas-route-refresh.log"
				fi
			fi
			;;
		route_refresh)
			check_token "$token"
			# пересборка маршрутов — фоном + vpn_progress (task=route_refresh)
			rm -f /tmp/kvas_route_refresh.lock /tmp/kvas_route_refresh.rc /tmp/kvas_route_refresh.log 2>/dev/null || true
			(
				touch /tmp/kvas_route_refresh.lock
				{
					out=$($KVAS_BIN route refresh 2>&1); rc=$?
					echo "$out"
					echo $rc > /tmp/kvas_route_refresh.rc
				} > /tmp/kvas_route_refresh.log 2>&1
				rm -f /tmp/kvas_route_refresh.lock 2>/dev/null || true
			) >/dev/null 2>&1 &
			printf '{"ok":true,"pending":true,"task":"route_refresh","msg":"Обновление маршрутов..."}\n'
			;;
		list2_status)
			check_token "$token"
			_out=$($KVAS_BIN list2 status 2>/dev/null)
			_tunnel=$(echo "$_out" | sed -n 's/^tunnel=//p' | head -1)
			_iface=$(echo "$_out" | sed -n 's/^iface=//p' | head -1)
			_up=$(echo "$_out" | sed -n 's/^iface_up=//p' | head -1)
			_avail=$(echo "$_out" | sed -n 's/^available=//p' | head -1)
			_entries=$(echo "$_out" | sed -n 's/^entries=//p' | head -1)
			_table=$(echo "$_out" | sed -n 's/^table=//p' | head -1)
			_mark=$(echo "$_out" | sed -n 's/^mark=//p' | head -1)
			# v670: вкл/выкл Списка 2 (флаг list2.disabled); старый CLI без
			# поля enabled= считается включённым
			_enabled=$(echo "$_out" | sed -n 's/^enabled=//p' | head -1)
			[ -z "$_enabled" ] && _enabled=yes
			case "$_enabled" in no) ;; *) _enabled=yes ;; esac
			[ -z "$_tunnel" ] && _tunnel=current
			[ -z "$_up" ] && _up=no
			echo "$_entries" | grep -qE '^[0-9]+$' || _entries=0
			[ -z "$_table" ] && _table=201
			[ -z "$_mark" ] && _mark=0xd1001
			# подписи тоннелей (label.<токен>=<описание>) → JSON-объект names
			_names=''
			while IFS= read -r _ln ; do
				case "${_ln}" in
					label.*) ;;
					*) continue ;;
				esac
				_rest=${_ln#label.}
				_tk=${_rest%%=*}
				_lb=${_rest#*=}
				[ -z "${_tk}" ] && continue
				[ -n "${_names}" ] && _names="${_names},"
				_names="${_names}\"$(json_str "${_tk}")\":\"$(json_str "${_lb}")\""
			done <<EOL2
${_out}
EOL2
			printf '{"ok":true,"tunnel":"%s","iface":"%s","iface_up":"%s","available":"%s","entries":%s,"table":"%s","mark":"%s","enabled":"%s","names":{%s}}\n' \
				"$(json_str "$_tunnel")" "$(json_str "$_iface")" "$_up" "$(json_str "$_avail")" "$_entries" "$(json_str "$_table")" "$(json_str "$_mark")" "$_enabled" "$_names"
			;;
		list2_set)
			check_token "$token"
			_state=$(echo "$QUERY_STRING" | sed 's/.*state=//; s/&.*//')
			case "$_state" in
				on|off) ;;
				*) json_error "state must be on or off" ;;
			esac
			_out=$($KVAS_BIN list2 "$_state" 2>&1)
			_rc=$?
			if [ "$_rc" -eq 0 ]; then
				if [ "$_state" = "on" ]; then
					json_ok "Список 2 включён — правила применены"
				else
					json_ok "Список 2 выключен — перехват полосы снят (список и настройки сохранены)"
				fi
			else
				_out=$(echo "$_out" | tr -d '\033\r\n' | sed 's/\[[0-9][0-9;]*[a-zA-Z]//g; s/\[m//g')
				json_error "list2 ${_state} failed: ${_out}"
			fi
			;;
		list2_list)
			check_token "$token"
			printf '{"ok":true,"entries":['
			_first=1
			grep -vE '^[[:space:]]*(#|$)' /opt/etc/kvas2.list 2>/dev/null | while IFS= read -r _e; do
				[ -n "$_e" ] || continue
				[ "$_first" -eq 1 ] || printf ','
				printf '"%s"' "$(json_str "$_e")"
				_first=0
			done
			printf ']}'
			;;
		list2_add)
			check_token "$token"
			_host=$(echo "$QUERY_STRING" | sed 's/.*host=//; s/&.*//')
			_host=$(printf '%s' "$_host" | sed 's/%2[fF]/\//g; s/%20/ /g; s/+/ /g')
			[ -z "$_host" ] && json_error "host required"
			# добавление + резолв + пересборка dnsmasq — фоном + vpn_progress (task=list2_add)
			rm -f /tmp/kvas_list2_add.lock /tmp/kvas_list2_add.rc /tmp/kvas_list2_add.log 2>/dev/null || true
			(
				touch /tmp/kvas_list2_add.lock
				{
					out=$($KVAS_BIN list2 add "$_host" 2>&1); rc=$?
					echo "$out"
					echo $rc > /tmp/kvas_list2_add.rc
				} > /tmp/kvas_list2_add.log 2>&1
				rm -f /tmp/kvas_list2_add.lock 2>/dev/null || true
			) >/dev/null 2>&1 &
			printf '{"ok":true,"pending":true,"task":"list2_add","msg":"Добавление в Список 2..."}\n'
			;;
		list2_del)
			check_token "$token"
			_host=$(echo "$QUERY_STRING" | sed 's/.*host=//; s/&.*//')
			_host=$(printf '%s' "$_host" | sed 's/%2[fF]/\//g; s/%20/ /g; s/+/ /g')
			[ -z "$_host" ] && json_error "host required"
			rm -f /tmp/kvas_list2_del.lock /tmp/kvas_list2_del.rc /tmp/kvas_list2_del.log 2>/dev/null || true
			(
				touch /tmp/kvas_list2_del.lock
				{
					out=$($KVAS_BIN list2 del "$_host" 2>&1); rc=$?
					echo "$out"
					echo $rc > /tmp/kvas_list2_del.rc
				} > /tmp/kvas_list2_del.log 2>&1
				rm -f /tmp/kvas_list2_del.lock 2>/dev/null || true
			) >/dev/null 2>&1 &
			printf '{"ok":true,"pending":true,"task":"list2_del","msg":"Удаление из Списка 2..."}\n'
			;;
		list2_tunnel)
			check_token "$token"
			_tun=$(echo "$QUERY_STRING" | sed 's/.*tunnel=//; s/&.*//')
			# белый список: current|vless|hysteria|awg либо id тоннеля Keenetic из inface_equals
			echo "$_tun" | grep -qE '^[A-Za-z0-9._-]+$' || json_error "bad tunnel"
			out=$($KVAS_BIN list2 tunnel "$_tun" 2>&1)
			rc=$?
			[ $rc -ne 0 ] && json_error "$(printf '%s' "$out" | head -3)"
			json_ok "$out"
			;;
		route_devices)
			check_token "$token"
			_tmpdev="/tmp/kvas_route_devices.$$"
			: > "$_tmpdev"
			# DHCP bindings (приоритет — реальные имена)
			curl -s "127.0.0.1:79/rci/show/ip/dhcp/bindings" 2>/dev/null | \
				jq -r '.lease[] | "\(.ip)|\(.name)"' 2>/dev/null >> "$_tmpdev"
			# ARP-соседи (только IPv4)
			if command -v ip >/dev/null 2>&1; then
				ip neigh show 2>/dev/null | grep -E 'REACHABLE|STALE|DELAY' | \
					awk '$1 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ {print $1 "|" ($5 ? $5 : "arp")}' >> "$_tmpdev"
			elif [ -f /proc/net/arp ]; then
				tail -n +2 /proc/net/arp 2>/dev/null | awk '$2 != "0x0" {print $1 "|arp"}' >> "$_tmpdev"
			fi
			# Активные IP из conntrack — только частные диапазоны (RFC 1918)
			_priv_re='src=(10\.[0-9]+\.[0-9]+\.[0-9]+|172\.(1[6-9]|2[0-9]|3[01])\.[0-9]+\.[0-9]+|192\.168\.[0-9]+\.[0-9]+)'
			if [ -f /proc/net/nf_conntrack ]; then
				grep -oE "$_priv_re" /proc/net/nf_conntrack 2>/dev/null | cut -d= -f2 | sort -u | \
					awk '{print $1 "|conntrack"}' >> "$_tmpdev"
			elif command -v conntrack >/dev/null 2>&1; then
				conntrack -L 2>/dev/null | grep -oE "$_priv_re" | cut -d= -f2 | sort -u | \
					awk '{print $1 "|conntrack"}' >> "$_tmpdev"
			fi
			unset _priv_re
			# Вывод с дедупликацией (оставляем первую запись — у DHCP приоритет)
			awk -F'|' '!seen[$1]++{print $1 "\t" $2}' "$_tmpdev" 2>/dev/null | \
				jq -csR 'split("\n") | map(select(length>0) | split("\t") | {"ip":.[0],"name":.[1]}) | {ok:true,devices:.}' 2>/dev/null || printf '{"ok":true,"devices":[]}'
			rm -f "$_tmpdev"
			;;
		route_guest_networks)
			check_token "$token"
			_tmp="/tmp/kvas_guest_nets.$$"
			tunnel_iface=$(grep "^INFACE_ENT=" "$KVAS_CONF_FILE" 2>/dev/null | cut -d= -f2)
			internet_iface=$(/opt/sbin/ip route 2>/dev/null | grep default | awk '{print $5}' | head -1)
			# Если ip route не нашёл — пробуем через Keenetic API
			[ -z "$internet_iface" ] && internet_iface=$(curl -s "127.0.0.1:79/rci/show/interface" 2>/dev/null | jq -r '.[] | select(.defaultgw==true) | ."interface-name"' 2>/dev/null | head -1)
			# Get interface list from ip addr
			/opt/sbin/ip -o -f inet addr show 2>/dev/null | awk '{
				iface = $2; sub(/@.*/, "", iface)
				ip = $4; sub(/\/.*/, "", ip)
				print iface "|" ip
			}' | sort -u > "$_tmp"
			# Query Keenetic API for VPN server pools
			api_tags=$(curl -s "127.0.0.1:79/rci/show/tags/" 2>/dev/null)
			_iface_prefix_by_pool() {
				local pool_ip="$1"
				[ -z "$pool_ip" ] && return
				local iface
				iface=$(/opt/sbin/ip -o addr show to "$pool_ip" 2>/dev/null | awk '{print $2}' | sed 's/@.*//' | head -1)
				[ -z "$iface" ] && return
				echo "$iface" | sed 's/[0-9]*$//'
			}
			if echo "$api_tags" | grep -qF 'vpn-oc' 2>/dev/null; then
				oc_ip=$(curl -s "127.0.0.1:79/rci/oc-server" 2>/dev/null | jq -r '.config."pool-start"' 2>/dev/null)
				if [ -n "$oc_ip" ]; then
					prefix=$(_iface_prefix_by_pool "$oc_ip")
					[ -z "$prefix" ] && prefix="oc"
					echo "${prefix}+|$oc_ip" >> "$_tmp"
				fi
			fi
			if echo "$api_tags" | grep -qF 'sstp' 2>/dev/null; then
				sstp_ip=$(curl -s "127.0.0.1:79/rci/sstp-server" 2>/dev/null | jq -r '.config."pool-start"' 2>/dev/null)
				if [ -n "$sstp_ip" ]; then
					prefix=$(_iface_prefix_by_pool "$sstp_ip")
					[ -z "$prefix" ] && prefix="sstp"
					echo "${prefix}+|$sstp_ip" >> "$_tmp"
				fi
			fi
			if echo "$api_tags" | grep -qF 'ipsec-l2tp' 2>/dev/null; then
				l2tp_ip=$(curl -s "127.0.0.1:79/rci/crypto/l2tp-server" 2>/dev/null | jq -r '."pool-start"' 2>/dev/null)
				if [ -n "$l2tp_ip" ]; then
					prefix=$(_iface_prefix_by_pool "$l2tp_ip")
					[ -z "$prefix" ] && prefix="l2tp"
					echo "${prefix}+|$l2tp_ip" >> "$_tmp"
				fi
			fi
			if echo "$api_tags" | grep -qF 'ipsec-xauth' 2>/dev/null; then
				ikev2_ip=$(curl -s "127.0.0.1:79/rci/crypto/virtual-ip-server-ikev2" 2>/dev/null | jq -r '."pool-start"' 2>/dev/null)
				[ -n "$ikev2_ip" ] && echo "xfrms+|$ikev2_ip" >> "$_tmp"
			fi
			printf '{"ok":true,"networks":['
			sep=""
			while IFS='|' read -r iface ip; do
				case "$iface" in
					lo|Bridge0|br0|ezcfg0|eth*|GigabitEthernet*|Port*|AccessPoint*|WifiMaster*|WifiStation*) continue ;;
				esac
				[ "$iface" = "$internet_iface" ] && continue
				[ "$iface" = "$tunnel_iface" ] && continue
				case "$iface" in
					br*)        desc="Гостевая сеть" ;;
					oc*)        desc="VPN-сервер OpenConnect" ;;
					sstp*)      desc="VPN-сервер SSTP" ;;
					l2tp*)      desc="VPN-сервер L2TP/IPsec" ;;
					xfrms*)     desc="VPN-сервер IKEv2/IPsec" ;;
					nwg*)       desc="WireGuard" ;;
					t2s*)       desc="KVAS прокси" ;;
					*)          desc="" ;;
				esac
				[ -z "$desc" ] && desc="$iface"
				printf '%s{"id":"%s","name":"%s"}' "$sep" "$iface" "$(json_str "$desc")"
				sep=","
			done < "$_tmp"
			rm -f "$_tmp"
			echo ']}'
			;;
		route_guest_add)
			check_token "$token"
			net=$(echo "$QUERY_STRING" | sed 's/.*net=//; s/&.*//; s/+/ /g; s/%2B/+/gi; s/%2F/\//gi; s/%20/ /g' 2>/dev/null)
			[ -z "$net" ] && json_error "net required"
			current=$(grep "^INFACE_GUEST_ENT=" "$KVAS_CONF_FILE" 2>/dev/null | cut -d= -f2)
			if echo "$current" | tr ',' '\n' | grep -Fxq "$net"; then
				json_ok "already added"
			else
				# Добавляем в INFACE_GUEST_ENT
				[ -n "$current" ] && current="${current},${net}" || current="$net"
				sed -i "/^INFACE_GUEST_ENT=/d" "$KVAS_CONF_FILE" 2>/dev/null
				echo "INFACE_GUEST_ENT=${current}" >> "$KVAS_CONF_FILE"
				# v670: рестарт DNS-демона + route refresh в фоне (паттерн route_refresh):
				# раньше всё шло синхронно в CGI — httpd-таймаут обрывал apply посреди
				# пересборки цепочек, и сеть «не применялась» до ручного «Обновить».
				# Результат через vpn_progress (task=guest_add).
				rm -f /tmp/kvas_guest_add.lock /tmp/kvas_guest_add.rc /tmp/kvas_guest_add.log 2>/dev/null || true
				(
					touch /tmp/kvas_guest_add.lock
					{
						# Добавляем listen-address в dnsmasq.conf (или AdGuard)
						_guest_ip=$(/opt/sbin/ip a 2>/dev/null | grep global | grep -E " ${net}\$" | sed 's/inet \([0-9.]*\).*/\1/')
						[ -n "$_guest_ip" ] && {
							if [ -f /opt/etc/AdGuardHome/AdGuardHome.yaml ] && grep -q 'kvas.ipset' /opt/etc/AdGuardHome/AdGuardHome.yaml 2>/dev/null; then
								# AdGuard
								grep -q "\- ${_guest_ip}" /opt/etc/AdGuardHome/AdGuardHome.yaml || \
									sed -i '/bind_hosts/,/port/ s/.*\(port.*\)/    - '"${_guest_ip}"'\n  \1/' /opt/etc/AdGuardHome/AdGuardHome.yaml
								/opt/etc/init.d/S99adguardhome restart &>/dev/null
							else
								# dnsmasq
								grep -q "listen-address=${_guest_ip}" /opt/etc/dnsmasq.conf 2>/dev/null || \
									sed -i "/listen-address 127.0.0.1/a listen-address=${_guest_ip}" /opt/etc/dnsmasq.conf
								/opt/etc/init.d/S56dnsmasq restart &>/dev/null
							fi
						}
						# Пересоздаём iptables
						$KVAS_BIN route refresh >> /tmp/kvas-route-refresh.log 2>&1
						echo "Сеть ${net} добавлена и применена"
						echo 0 > /tmp/kvas_guest_add.rc
					} > /tmp/kvas_guest_add.log 2>&1
					rm -f /tmp/kvas_guest_add.lock 2>/dev/null || true
				) >/dev/null 2>&1 &
				printf '{"ok":true,"pending":true,"task":"guest_add","msg":"Добавление гостевой сети..."}\n'
			fi
			;;
		route_guest_del)
			check_token "$token"
			net=$(echo "$QUERY_STRING" | sed 's/.*net=//; s/&.*//; s/+/ /g; s/%2B/+/gi; s/%2F/\//gi; s/%20/ /g' 2>/dev/null)
			[ -z "$net" ] && json_error "net required"
			current=$(grep "^INFACE_GUEST_ENT=" "$KVAS_CONF_FILE" 2>/dev/null | cut -d= -f2)
			if ! echo "$current" | tr ',' '\n' | grep -Fxq "$net"; then
				json_ok "not found"
			else
				# Удаляем из INFACE_GUEST_ENT
				new_list=$(echo "$current" | tr ',' '\n' | grep -v "^${net}$" | tr '\n' ',' | sed 's/,$//')
				sed -i "/^INFACE_GUEST_ENT=/d" "$KVAS_CONF_FILE" 2>/dev/null
				[ -n "$new_list" ] && echo "INFACE_GUEST_ENT=${new_list}" >> "$KVAS_CONF_FILE"
				# v670: фоном — как и добавление (см. route_guest_add)
				rm -f /tmp/kvas_guest_del.lock /tmp/kvas_guest_del.rc /tmp/kvas_guest_del.log 2>/dev/null || true
				(
					touch /tmp/kvas_guest_del.lock
					{
						# Удаляем listen-address из dnsmasq.conf
						_guest_ip=$(/opt/sbin/ip a 2>/dev/null | grep global | grep -E " ${net}\$" | sed 's/inet \([0-9.]*\).*/\1/')
						[ -n "$_guest_ip" ] && {
							if [ -f /opt/etc/AdGuardHome/AdGuardHome.yaml ] && grep -q 'kvas.ipset' /opt/etc/AdGuardHome/AdGuardHome.yaml 2>/dev/null; then
								sed -i -e "/bind_hosts/,/port/{ /- ${_guest_ip}/d }" /opt/etc/AdGuardHome/AdGuardHome.yaml 2>/dev/null
								/opt/etc/init.d/S99adguardhome restart &>/dev/null
							else
								sed -i "/listen-address=${_guest_ip}/d" /opt/etc/dnsmasq.conf 2>/dev/null
								/opt/etc/init.d/S56dnsmasq restart &>/dev/null
							fi
						}
						# Пересоздаём iptables (без удалённой сети)
						$KVAS_BIN route refresh >> /tmp/kvas-route-refresh.log 2>&1
						echo "Сеть ${net} удалена и применено"
						echo 0 > /tmp/kvas_guest_del.rc
					} > /tmp/kvas_guest_del.log 2>&1
					rm -f /tmp/kvas_guest_del.lock 2>/dev/null || true
				) >/dev/null 2>&1 &
				printf '{"ok":true,"pending":true,"task":"guest_del","msg":"Удаление гостевой сети..."}\n'
			fi
			;;
		tags_list)
			check_token "$token"
			[ ! -f "$TAGS_FILE" ] && echo '{"ok":true,"tags":[]}' && return
			awk 'BEGIN{printf "{\"ok\":true,\"tags\":["; ft=1}
			FNR==NR { gsub(/[[:space:]]/,""); if($0!="") hosts[$0]=1; next }
			{
				line=$0; sub(/^[[:space:]]*/,"",line); sub(/[[:space:]]*$/,"",line)
				if (line=="" || line ~ /^#/) next
				if (line ~ /^\[/) {
					if (!ft) printf "]},"
					ft=0
					gsub(/\[/,"",line); gsub(/\]/,"",line)
					printf "{\"name\":\"%s\",\"domains\":[", line
					df=1
				} else {
					if (!df) printf ","
					df=0
					il = (line in hosts) ? "true" : "false"
					printf "{\"name\":\"%s\",\"in_list\":%s}", line, il
				}
			}
			END { if (!ft) printf "]}"; printf "]}" }
			' "${KVAS_LIST}" "${TAGS_FILE}"
			;;
		tags_add)
			check_token "$token"
			tag=$(echo "$QUERY_STRING" | sed 's/.*tag=//; s/&.*//' 2>/dev/null)
			[ "$tag" = "$QUERY_STRING" ] && tag=""
			[ -z "$tag" ] && json_error "tag required"
			grep -qF "[$tag]" "$TAGS_FILE" 2>/dev/null || json_error "tag not found"
			# add-protect + пересборка dnsmasq долгие: httpd убивает CGI раньше
			# браузера → «Failed to fetch». Как в vless_new/hysteria_new: фоном
			# + лок/rc/log, браузер опрашивает vpn_progress (task=tags_add).
			rm -f /tmp/kvas_tags_add.lock /tmp/kvas_tags_add.rc /tmp/kvas_tags_add.log 2>/dev/null || true
			(
				touch /tmp/kvas_tags_add.lock
				{
					out=$($KVAS_BIN tags add-protect "$tag" 2>&1); rc=$?
					echo "$out"
					if [ $rc -eq 0 ]; then
						/opt/apps/kvas/bin/main/dnsmasq >/dev/null 2>&1
						kill -HUP "$(pidof dnsmasq)" 2>/dev/null
					fi
					echo $rc > /tmp/kvas_tags_add.rc
				} > /tmp/kvas_tags_add.log 2>&1
				rm -f /tmp/kvas_tags_add.lock 2>/dev/null || true
			) >/dev/null 2>&1 &
			printf '{"ok":true,"pending":true,"task":"tags_add","msg":"Добавление закваски в тоннель..."}\n'
			;;
		tags_del)
			check_token "$token"
			tag=$(echo "$QUERY_STRING" | sed 's/.*tag=//; s/&.*//' 2>/dev/null)
			[ "$tag" = "$QUERY_STRING" ] && tag=""
			[ -z "$tag" ] && json_error "tag required"
			grep -qF "[$tag]" "$TAGS_FILE" 2>/dev/null || json_error "tag not found"
			# del-protect + ipset-flush/rebuild долгие (cmd_kvas_init): httpd
			# убивает CGI раньше браузера → «Failed to fetch». Фоном + лок/rc/log,
			# браузер опрашивает vpn_progress (task=tags_del).
			rm -f /tmp/kvas_tags_del.lock /tmp/kvas_tags_del.rc /tmp/kvas_tags_del.log 2>/dev/null || true
			(
				touch /tmp/kvas_tags_del.lock
				{
					out=$($KVAS_BIN tags del-protect "$tag" 2>&1); rc=$?
					echo "$out"
					if [ $rc -eq 0 ]; then
						/opt/apps/kvas/bin/main/dnsmasq >/dev/null 2>&1
						ipset flush "${IPSET_TABLE_NAME:-KVAS_LIST}" 2>/dev/null
						/opt/apps/kvas/bin/main/ipset >/dev/null 2>&1
						kill -HUP "$(pidof dnsmasq)" 2>/dev/null
					fi
					echo $rc > /tmp/kvas_tags_del.rc
				} > /tmp/kvas_tags_del.log 2>&1
				rm -f /tmp/kvas_tags_del.lock 2>/dev/null || true
			) >/dev/null 2>&1 &
			printf '{"ok":true,"pending":true,"task":"tags_del","msg":"Удаление закваски из тоннеля..."}\n'
			;;
		tags_status)
			check_token "$token"
			tag=$(echo "$QUERY_STRING" | sed 's/.*tag=//; s/&.*//' 2>/dev/null)
			[ "$tag" = "$QUERY_STRING" ] && tag=""
			[ -z "$tag" ] && json_error "tag required"
			grep -qF "[$tag]" "$TAGS_FILE" 2>/dev/null || json_error "tag not found"
			domains=$(get_tag_domain_list_from_file "$TAGS_FILE" "$tag")
			printf '{"ok":true,"tag":"%s","domains":[' "$(json_str "$tag")"
			first=1
			for d in $domains; do
				[ "$first" -eq 0 ] && printf ','
				first=0
				in_list="false"
				[ -f "$KVAS_LIST" ] && grep -qxF "$d" "$KVAS_LIST" 2>/dev/null && in_list="true"
				printf '{"name":"%s","in_list":%s}' "$(json_str "$d")" "$in_list"
			done
			echo ']}'
			;;
		tags_create)
			check_token "$token"
			name=$(echo "$QUERY_STRING" | sed 's/.*name=//; s/&.*//' 2>/dev/null)
			raw_domains=$(echo "$QUERY_STRING" | sed 's/.*domains=//; s/&.*//' 2>/dev/null)
			raw_domains=$(printf '%s' "$raw_domains" | sed 's/%0D%0A/ /g; s/%0A/ /g; s/%0D/ /g; s/%20/ /g; s/%2[fF]/\//g; s/+/ /g')
			domains=$(echo "$raw_domains" | sed 's/  */ /g; s/^ //; s/ $//')
			[ "$name" = "$QUERY_STRING" ] && name=""
			[ -z "$name" ] && json_error "name required"
			[ -z "$domains" ] && json_error "domains required"
			out=$($KVAS_BIN tags create "$name" $domains 2>&1)
			rc=$?
			[ $rc -ne 0 ] && json_error "create failed: $out"
			/opt/apps/kvas/bin/main/dnsmasq &>/dev/null
			kill -HUP "$(pidof dnsmasq)" 2>/dev/null
			json_ok "закваска «$name» создана"
			;;
		tags_trace_add)
			# Диалог «→ в закваску» из отслеживания: активирует домены в kvas.list
			# (путь host_add, ДО записи в секцию — иначе cmd_add_one_host может
			# уйти в интерактивный read_ynq по тегу) и группирует их в закваску.
			check_token "$token"
			tag=$(echo "$QUERY_STRING" | sed 's/.*tag=//; s/&.*//' 2>/dev/null)
			[ "$tag" = "$QUERY_STRING" ] && tag=""
			raw_domains=$(echo "$QUERY_STRING" | sed 's/.*domains=//; s/&.*//' 2>/dev/null)
			raw_domains=$(printf '%s' "$raw_domains" | sed 's/%0D%0A/ /g; s/%0A/ /g; s/%0D/ /g; s/%20/ /g; s/%2[fF]/\//g; s/+/ /g')
			domains=$(echo "$raw_domains" | sed 's/  */ /g; s/^ //; s/ $//')
			tag=$(printf '%s' "$tag" | sed 's/%20/ /g')
			[ -z "$tag" ] && json_error "tag required"
			[ -z "$domains" ] && json_error "domains required"
			case "$tag" in
				*'['*|*']'*|*'/'*|*' '*|*'
'*) json_error "bad tag name" ;;
			esac
			# 1) активация в kvas.list — пока домена ещё нет в секции тега
			list_added=0; list_already=0; list_failed=0
			for d in $domains; do
				if [ -f "$KVAS_LIST" ] && grep -qxF "$d" "$KVAS_LIST" 2>/dev/null; then
					list_already=$((list_already + 1))
					continue
				fi
				out=$($KVAS_BIN add "$d" 2>&1)
				if [ $? -eq 0 ]; then
					list_added=$((list_added + 1))
				else
					list_failed=$((list_failed + 1))
				fi
			done
			# 2) секция закваски: создать (create=1 или секции ещё нет) / дополнить
			created="false"
			tag_added=0; tag_already=0; tag_failed=0
			if ! grep -qF "[$tag]" "$TAGS_FILE" 2>/dev/null; then
				out=$($KVAS_BIN tags create "$tag" $domains 2>&1)
				[ $? -ne 0 ] && json_error "create failed: $out"
				created="true"
			else
				existing=$(get_tag_domain_list_from_file "$TAGS_FILE" "$tag")
				for d in $domains; do
					if echo "$existing" | grep -qxF "$d"; then
						tag_already=$((tag_already + 1))
						continue
					fi
					out=$($KVAS_BIN tags add "$tag" "$d" 2>&1)
					if [ $? -eq 0 ]; then
						tag_added=$((tag_added + 1))
					else
						tag_failed=$((tag_failed + 1))
					fi
				done
			fi
			printf '{"ok":true,"tag":"%s","created":%s,"list_added":%d,"list_already":%d,"list_failed":%d,"tag_added":%d,"tag_already":%d,"tag_failed":%d}\n' \
				"$(json_str "$tag")" "$created" \
				"$list_added" "$list_already" "$list_failed" \
				"$tag_added" "$tag_already" "$tag_failed"
			;;
		tags_delete)
			check_token "$token"
			tag=$(echo "$QUERY_STRING" | sed 's/.*tag=//; s/&.*//' 2>/dev/null)
			[ "$tag" = "$QUERY_STRING" ] && tag=""
			[ -z "$tag" ] && json_error "tag required"
			grep -q "\[$tag\]" "$TAGS_FILE" 2>/dev/null || json_error "tag not found"
			out=$($KVAS_BIN tags delete "$tag" 2>&1)
			rc=$?
			[ $rc -ne 0 ] && json_error "delete failed: $out"
			json_ok "закваска «$tag» удалена"
			;;
		tags_edit_save)
			check_token "$token"
			tag=$(echo "$QUERY_STRING" | sed 's/.*tag=//; s/&.*//' 2>/dev/null)
			[ "$tag" = "$QUERY_STRING" ] && tag=""
			[ -z "$tag" ] && json_error "tag required"
			grep -q "\[$tag\]" "$TAGS_FILE" 2>/dev/null || json_error "tag not found"
			raw_domains=$(echo "$QUERY_STRING" | sed 's/.*domains=//; s/&.*//' 2>/dev/null)
			raw_domains=$(printf '%s' "$raw_domains" | sed 's/%0D%0A/ /g; s/%0A/ /g; s/%0D/ /g; s/%20/ /g; s/%2[fF]/\//g; s/+/ /g')
			domains=$(echo "$raw_domains" | sed 's/  */ /g; s/^ //; s/ $//')
			out=$($KVAS_BIN tags edit-save "$tag" $domains 2>&1)
			rc=$?
			[ $rc -ne 0 ] && json_error "edit failed: $out"
			json_ok "закваска «$tag» обновлена"
			;;
		tags_download)
			check_token "$token"
			[ ! -f "$TAGS_FILE" ] && json_error "no tags"
			printf 'Content-Type: text/plain; charset=utf-8\r\n'
			printf 'Content-Disposition: attachment; filename="tags.list"\r\n\r\n'
			cat "$TAGS_FILE"
			exit 0
			;;
		tags_upload)
			check_token "$token"
			replace=$(echo "$QUERY_STRING" | sed 's/.*replace=//; s/&.*//' 2>/dev/null)
			[ "$replace" = "$QUERY_STRING" ] && replace="0"
			[ "$replace" != "1" ] && replace="0"
			[ ! -f "$TAGS_FILE" ] && touch "$TAGS_FILE"
			upload_tmp=$(mktemp)
			cat > "$upload_tmp"
			if [ "$replace" = "1" ]; then
				mv -f "$upload_tmp" "$TAGS_FILE"
				json_ok "tags replaced"
			else
				# merge: append uploaded tags to existing, skip first line if it's a section header
				merged_tmp=$(mktemp)
				cat "$TAGS_FILE" > "$merged_tmp"
				first=1
				while IFS= read -r line; do
					if [ $first -eq 1 ] && echo "$line" | grep -qE '^\['; then
						continue
					fi
					first=0
					echo "$line"
				done < "$upload_tmp" >> "$merged_tmp"
				mv -f "$merged_tmp" "$TAGS_FILE"
				rm -f "$upload_tmp"
				json_ok "tags merged"
			fi
			;;
		kvas_log)
			check_token "$token"
			log_type=$(echo "$QUERY_STRING" | sed 's/.*type=//; s/&.*//')
			[ "$log_type" = "$QUERY_STRING" ] && log_type="error"
			case "$log_type" in
				error)
					_log=$(tail -n 100 /opt/tmp/kvas_errors.log 2>/dev/null)
					[ -z "$_log" ] && _log="Лог ошибок пуст"
					;;
				info)
					# v642: основной источник — постоянный лог /opt/var/log/kvas.log
					# (logread в CGI-контексте Keenetic нередко отдаёт пусто — жалоба «Квас пуст»);
					# logread 'КВАС' — фоллбэк для старых записей до v642
					_log=$(tail -n 100 /opt/var/log/kvas.log 2>/dev/null)
					[ -z "$_log" ] && _log=$(logread 2>/dev/null | grep 'КВАС' | tail -50)
					[ -z "$_log" ] && _log="Лог пуст (записи появятся после операций КВАС; до v642 logread мог отдавать пустой вывод в CGI)"
					;;
				syslog)
					# v643: logread в CGI-контексте Keenetic (httpd) молчит —
					# сокет syslogd недоступен, хотя из SSH/cron работает.
					# v655: основной источник — /var/log/messages (доступен из CGI);
					# dmesg — дополнение; logread — фоллбэк
					_log=$(tail -n 100 /opt/var/log/kvas-syslog.log 2>/dev/null)
					# v654: symlink мог не создаться (postinst не прогнал) — создаём на месте
					if [ ! -e /opt/etc/cron.1min/syslog_snapshot ] && [ -x /opt/apps/kvas/bin/main/syslog_snapshot ]; then
						mkdir -p /opt/etc/cron.1min 2>/dev/null
						ln -sf /opt/apps/kvas/bin/main/syslog_snapshot /opt/etc/cron.1min/syslog_snapshot 2>/dev/null
					fi
					# снимок ещё не создан — запустить сразу
					if [ -z "$_log" ] && [ -x /opt/apps/kvas/bin/main/syslog_snapshot ]; then
						/opt/apps/kvas/bin/main/syslog_snapshot 2>/dev/null
						_log=$(tail -n 100 /opt/var/log/kvas-syslog.log 2>/dev/null)
					fi
					# прямые источники (если снимок пуст)
					[ -z "$_log" ] && [ -r /var/log/messages ] && _log=$(tail -n 100 /var/log/messages 2>/dev/null)
					[ -z "$_log" ] && _log=$(dmesg 2>/dev/null | tail -50)
					[ -z "$_log" ] && _log=$(logread 2>/dev/null | tail -100)
					[ -z "$_log" ] && [ -x /usr/sbin/logread ] && _log=$(/usr/sbin/logread 2>/dev/null | tail -100)
					[ -z "$_log" ] && _log="Системный лог пуст: /var/log/messages и dmesg недоступны из CGI"
					;;
				upgrade)
					# v637: лог установки/обновления (main/upgrade пишет сюда вывод opkg)
					_log=$(tail -n 100 /opt/var/log/kvas-upgrade.log 2>/dev/null)
					[ -z "$_log" ] && _log="Лог обновления пуст (записи появятся после kvas upgrade)"
					;;
				agg)
					# v643: лог последнего скана/чека агрегатора
					_log=$(tail -n 100 /opt/var/kvas/agg.last.log 2>/dev/null)
					[ -z "$_log" ] && _log="Лог агрегатора пуст (появится после scan/check в Web UI или kvas aggregator on/check)"
					;;
				*) _log="Неизвестный тип лога" ;;
			esac
			# v677: control-символы (ESC/BS/TAB/CR) из логов ломали
			# JSON.parse в браузере ("Bad control character in string literal")
			_log=$(printf '%s' "$_log" | tr -d '\000-\011\013-\037\177' | sed 's/\\/\\\\/g; s/"/\\"/g; s/$/\\n/' | tr -d '\n')
			printf '{"ok":true,"log":"%s"}\n' "$_log"
			;;
		kvas_log_clear)
			check_token "$token"
			> /opt/tmp/kvas_errors.log 2>/dev/null
			json_ok "лог ошибок очищен"
			;;
		uiconf)
			# v687: настройки Web UI на сервере (kvas.conf) — localStorage не переживает
			# чистку кэша/смену origin, из-за чего мобильный вид «слетал» после обновлений.
			check_token "$token"
			_ukey=$(echo "$QUERY_STRING" | sed 's/.*key=//; s/&.*//')
			[ "${_ukey}" = "$QUERY_STRING" ] && _ukey=""
			case "$_ukey" in
				mobile_view)
					if echo "$QUERY_STRING" | grep -q 'val='; then
						_uval=$(echo "$QUERY_STRING" | sed 's/.*val=//; s/&.*//')
						[ "${_uval}" = "1" ] || [ "${_uval}" = "0" ] || json_error "val must be 1|0"
						grep -q '^WEB_MOBILE_VIEW=' "${KVAS_CONF_FILE}" 2>/dev/null \
							&& sed -i "s|^WEB_MOBILE_VIEW=.*|WEB_MOBILE_VIEW=${_uval}|" "${KVAS_CONF_FILE}" \
							|| printf 'WEB_MOBILE_VIEW=%s\n' "${_uval}" >> "${KVAS_CONF_FILE}"
						printf '{"ok":true,"key":"mobile_view","val":"%s"}\n' "${_uval}"
					else
						_uval=$(sed -n 's/^WEB_MOBILE_VIEW=//p' "${KVAS_CONF_FILE}" 2>/dev/null | head -1)
						[ -z "${_uval}" ] && _uval="0"
						printf '{"ok":true,"key":"mobile_view","val":"%s"}\n' "${_uval}"
					fi
					;;
				*) json_error "unknown key" ;;
			esac
			;;
		kvas_test)
			check_token "$token"
			# kvas test — 10-30с: фоном + vpn_progress (task=kvas_test)
			rm -f /tmp/kvas_test.lock /tmp/kvas_test.rc /tmp/kvas_test.log 2>/dev/null || true
			(
				touch /tmp/kvas_test.lock
				{
					out=$(echo | $KVAS_BIN test auto 2>&1); rc=$?
					echo "$out"
					# Telegram P.8: test_err при проблемах в выводе
					if printf '%s' "$out" | grep -qE 'НЕ ОТВЕЧАЕТ|ОШИБКА|НЕ РАБОТАЕТ'; then
						tg_notify test_err "kvas test: $(printf '%s' "$out" | grep -E 'НЕ ОТВЕЧАЕТ|ОШИБКА|НЕ РАБОТАЕТ' | head -1 | cut -c1-120)"
					fi
					echo $rc > /tmp/kvas_test.rc
				} > /tmp/kvas_test.log 2>&1
				rm -f /tmp/kvas_test.lock 2>/dev/null || true
			) >/dev/null 2>&1 &
			printf '{"ok":true,"pending":true,"task":"kvas_test","msg":"Запуск kvas test..."}\n'
			;;
		tg_get)
			check_token "$token"
			_t=$(sed -n 's/^TG_BOT_TOKEN=//p' "$KVAS_CONF_FILE" 2>/dev/null | head -1)
			_c=$(sed -n 's/^TG_CHAT_ID=//p' "$KVAS_CONF_FILE" 2>/dev/null | head -1)
			_e=$(sed -n 's/^TG_EVENTS=//p' "$KVAS_CONF_FILE" 2>/dev/null | head -1)
			[ -n "$_e" ] || _e=all
			_en=$(sed -n 's/^TG_ENABLED=//p' "$KVAS_CONF_FILE" 2>/dev/null | head -1)
			[ "$_en" = "true" ] && _en=true || _en=false
			_qs=$(sed -n 's/^TG_QUIET_START=//p' "$KVAS_CONF_FILE" 2>/dev/null | head -1)
			_qe=$(sed -n 's/^TG_QUIET_END=//p' "$KVAS_CONF_FILE" 2>/dev/null | head -1)
			_mask=""; _set=false
			if [ -n "$_t" ]; then _set=true; _mask=$(printf '%s' "$_t" | sed 's/^\([^:]*\):.*/\1:…/'); fi
			# v627: жив ли поллер tg_bot.sh (для индикатора в меню уведомлений)
			_bp=false
			for _p in $(ps 2>/dev/null | grep 'tg_bot\.sh' | grep -v grep | awk '{print $1}'); do _bp=true; done
			printf '{"ok":true,"enabled":%s,"token_set":%s,"token_hint":"%s","chat":"%s","events":"%s","quiet_start":"%s","quiet_end":"%s","bot_running":%s}\n' \
				"$_en" "$_set" "$(json_str "$_mask")" "$(json_str "$_c")" "$(json_str "$_e")" "$(json_str "$_qs")" "$(json_str "$_qe")" "$_bp"
			;;
		tg_save)
			check_token "$token"
			_en=$(echo "$QUERY_STRING" | sed 's/.*enabled=//; s/&.*//'); [ "$_en" = "$QUERY_STRING" ] && _en=""
			_bt=$(echo "$QUERY_STRING" | sed 's/.*btoken=//; s/&.*//'); [ "$_bt" = "$QUERY_STRING" ] && _bt=""; _bt=$(urldecode "$_bt")
			_cg=$(echo "$QUERY_STRING" | sed 's/.*chat=//; s/&.*//'); [ "$_cg" = "$QUERY_STRING" ] && _cg=""; _cg=$(urldecode "$_cg")
			_ev=$(echo "$QUERY_STRING" | sed 's/.*events=//; s/&.*//'); [ "$_ev" = "$QUERY_STRING" ] && _ev=""; _ev=$(urldecode "$_ev")
			_qs=$(echo "$QUERY_STRING" | sed 's/.*quiet_start=//; s/&.*//'); [ "$_qs" = "$QUERY_STRING" ] && _qs=""; _qs=$(urldecode "$_qs")
			_qe=$(echo "$QUERY_STRING" | sed 's/.*quiet_end=//; s/&.*//'); [ "$_qe" = "$QUERY_STRING" ] && _qe=""; _qe=$(urldecode "$_qe")
			case "$_en" in true|false) ;; *) _en=false ;; esac
			[ -n "$_ev" ] || _ev=all
			case "$_ev" in *[^a-z_,]*) json_error "bad events" ;; esac
			# quiet hours: HH:MM или пусто
			_qs=$(printf '%s' "$_qs" | tr -cd '0-9:'); _qe=$(printf '%s' "$_qe" | tr -cd '0-9:')
			for _tq in "$_qs" "$_qe"; do
				[ -z "$_tq" ] && continue
				printf '%s' "$_tq" | grep -qE '^[0-2][0-9]:[0-5][0-9]$' || json_error "bad quiet time"
			done
			_have_t=$(sed -n 's/^TG_BOT_TOKEN=//p' "$KVAS_CONF_FILE" 2>/dev/null | head -1)
			[ -n "$_bt" ] && _have_t=$_bt
			[ -n "$_cg" ] || _cg=$(sed -n 's/^TG_CHAT_ID=//p' "$KVAS_CONF_FILE" 2>/dev/null | head -1)
			if [ "$_en" = "true" ]; then
				[ -n "$_have_t" ] || json_error "укажите токен бота"
				[ -n "$_cg" ] || json_error "укажите chat_id"
			fi
			tg_upsert TG_ENABLED "$_en"
			[ -n "$_bt" ] && tg_upsert TG_BOT_TOKEN "$_bt"
			[ -n "$_cg" ] && tg_upsert TG_CHAT_ID "$_cg"
			tg_upsert TG_EVENTS "$_ev"
			tg_upsert TG_QUIET_START "$_qs"
			tg_upsert TG_QUIET_END "$_qe"
			mkdir -p /opt/etc/cron.1min /opt/etc/cron.15min 2>/dev/null
			ln -sf /opt/apps/kvas/bin/tg_sender.sh /opt/etc/cron.1min/tg_sender 2>/dev/null
			ln -sf /opt/apps/kvas/bin/tg_health.sh /opt/etc/cron.15min/tg_health 2>/dev/null
			ln -sf /opt/apps/kvas/bin/main/aggregator_cron /opt/etc/cron.15min/aggregator 2>/dev/null
			# v652: syslog snapshot for Web UI
			ln -sf /opt/apps/kvas/bin/main/syslog_snapshot /opt/etc/cron.1min/syslog_snapshot 2>/dev/null
			# v658: fast-fail probe aggregator
			ln -sf /opt/apps/kvas/bin/main/aggregator_fastprobe /opt/etc/cron.1min/aggregator_fastprobe 2>/dev/null
			# v690: снапшот памяти + сторож failover-демона
			ln -sf /opt/apps/kvas/bin/main/memhistory /opt/etc/cron.15min/memhistory 2>/dev/null
			ln -sf /opt/apps/kvas/bin/main/failover_heal /opt/etc/cron.15min/failover_heal 2>/dev/null
			json_ok "Настройки уведомлений сохранены"
			;;
		tg_getchat)
			check_token "$token"
			_bt=$(echo "$QUERY_STRING" | sed 's/.*btoken=//; s/&.*//'); [ "$_bt" = "$QUERY_STRING" ] && _bt=""; _bt=$(urldecode "$_bt")
			[ -n "$_bt" ] || _bt=$(sed -n 's/^TG_BOT_TOKEN=//p' "$KVAS_CONF_FILE" 2>/dev/null | head -1)
			[ -n "$_bt" ] || json_error "сначала укажите токен бота"
			# Бот (tg_bot.sh) потребляет getUpdates по offset и пишет последнего
			# собеседника в tg_lastchat — UI берём оттуда (свежесть <= 10 мин)
			_lc=/opt/var/kvas/tg_lastchat
			_lc_used=false
			if [ -s "$_lc" ]; then
				_mt=$(stat -c %Y "$_lc" 2>/dev/null || echo 0)
				_now=$(date +%s)
				if [ -n "${_mt}" ] && [ $((_now - _mt)) -le 600 ] 2>/dev/null; then
					_cid=$(sed -n '1p' "$_lc")
					_uname=$(sed -n '2p' "$_lc" | sed 's/^@//')
					if [ -n "${_cid}" ]; then
						printf '{"ok":true,"chat_id":"%s","username":"%s"}\n' "$(json_str "$_cid")" "$(json_str "$_uname")"
						_lc_used=true
					fi
				fi
			fi
			if [ "${_lc_used}" = false ]; then
			# v640: tg_curl getUpdates до ~30с (SOCKS) — фон + vpn_progress (task=tg_chat),
			# лог = JSON {ok,chat_id,username} либо текст ошибки
			rm -f /tmp/kvas_tg_chat.lock /tmp/kvas_tg_chat.rc /tmp/kvas_tg_chat.log 2>/dev/null || true
			(
				touch /tmp/kvas_tg_chat.lock
				{
					# Telegram заблокирован напрямую — через SOCKS тоннеля (tg_curl)
					_gu=$(tg_curl "https://api.telegram.org/bot${_bt}/getUpdates")
					if [ -z "$_gu" ]; then
						printf 'нет ответа: Telegram недоступен напрямую и через SOCKS тоннеля (порт/тоннель живы?)\n'
						echo 1 > /tmp/kvas_tg_chat.rc
					elif ! echo "$_gu" | grep -q '"ok":true'; then
						_err=$(echo "$_gu" | jq -r '.description // empty' 2>/dev/null)
						[ -n "$_err" ] || _err="проверьте токен"
						printf 'Telegram: %s\n' "$_err"
						echo 1 > /tmp/kvas_tg_chat.rc
					else
						_cid=$(echo "$_gu" | jq -r '[.result[]? | (.message.chat.id // .my_chat_member.chat.id // .edited_message.chat.id // empty)] | last // empty' 2>/dev/null)
						if [ -z "$_cid" ] || [ "$_cid" = "null" ]; then
							printf 'сообщений нет — напишите боту /start и повторите\n'
							echo 1 > /tmp/kvas_tg_chat.rc
						else
							_uname=$(echo "$_gu" | jq -r '[.result[]? | (.message.from.username // empty)] | last // empty' 2>/dev/null)
							printf '{"ok":true,"chat_id":"%s","username":"%s"}\n' "$(json_str "$_cid")" "$(json_str "$_uname")"
							echo 0 > /tmp/kvas_tg_chat.rc
						fi
					fi
				} > /tmp/kvas_tg_chat.log 2>&1
				rm -f /tmp/kvas_tg_chat.lock 2>/dev/null || true
			) >/dev/null 2>&1 &
			printf '{"ok":true,"pending":true,"task":"tg_chat","msg":"Запрос chat_id из Telegram..."}\n'
			fi
			;;
		tg_test)
			check_token "$token"
			_bt=$(echo "$QUERY_STRING" | sed 's/.*btoken=//; s/&.*//'); [ "$_bt" = "$QUERY_STRING" ] && _bt=""; _bt=$(urldecode "$_bt")
			_cg=$(echo "$QUERY_STRING" | sed 's/.*chat=//; s/&.*//'); [ "$_cg" = "$QUERY_STRING" ] && _cg=""; _cg=$(urldecode "$_cg")
			[ -n "$_bt" ] || _bt=$(sed -n 's/^TG_BOT_TOKEN=//p' "$KVAS_CONF_FILE" 2>/dev/null | head -1)
			[ -n "$_cg" ] || _cg=$(sed -n 's/^TG_CHAT_ID=//p' "$KVAS_CONF_FILE" 2>/dev/null | head -1)
			[ -n "$_bt" ] || json_error "укажите токен бота"
			[ -n "$_cg" ] || json_error "укажите chat_id"
			# v640: фон (tg_curl через SOCKS до ~30с) + vpn_progress (task=tg_test),
			# лог = текст результата/ошибки
			rm -f /tmp/kvas_tg_test.lock /tmp/kvas_tg_test.rc /tmp/kvas_tg_test.log 2>/dev/null || true
			(
				touch /tmp/kvas_tg_test.lock
				{
					# Telegram заблокирован напрямую — через SOCKS тоннеля (tg_curl);
					# sendMessage — форма с --data-urlencode (JSON -d уходит как form и text теряется)
					_resp=$(tg_curl "https://api.telegram.org/bot${_bt}/sendMessage" \
						--data-urlencode "chat_id=${_cg}" \
						--data-urlencode "text=KVAS: тест уведомлений — OK")
					if [ -z "$_resp" ]; then
						printf 'нет ответа: Telegram недоступен напрямую и через SOCKS тоннеля\n'
						echo 1 > /tmp/kvas_tg_test.rc
					elif echo "$_resp" | grep -q '"ok":true'; then
						printf 'Тест отправлен — проверьте чат\n'
						echo 0 > /tmp/kvas_tg_test.rc
					else
						_err=$(echo "$_resp" | jq -r '.description // "ошибка Telegram"' 2>/dev/null)
						[ -n "$_err" ] && [ "$_err" != "null" ] || _err="нет ответа от Telegram"
						printf 'Telegram: %s\n' "$_err"
						echo 1 > /tmp/kvas_tg_test.rc
					fi
				} > /tmp/kvas_tg_test.log 2>&1
				rm -f /tmp/kvas_tg_test.lock 2>/dev/null || true
			) >/dev/null 2>&1 &
			printf '{"ok":true,"pending":true,"task":"tg_test","msg":"Отправка теста в Telegram..."}\n'
			;;
		tg_bot_restart)
			check_token "$token"
			[ "$(sed -n 's/^TG_ENABLED=//p' "$KVAS_CONF_FILE" 2>/dev/null | head -1)" = "true" ] || \
				json_error "уведомления выключены — включите «Включено»"
			# v627: кнопка «Перезапуск бота»: TERM (+ жёсткий докил), снятие
			# stale-lock, старт поллера, проверка что жив
			for _p in $(ps 2>/dev/null | grep 'tg_bot\.sh' | grep -v grep | awk '{print $1}'); do
				kill "${_p}" 2>/dev/null
			done
			sleep 1
			for _p in $(ps 2>/dev/null | grep 'tg_bot\.sh' | grep -v grep | awk '{print $1}'); do
				kill -9 "${_p}" 2>/dev/null
			done
			rm -rf /opt/var/kvas/tg_bot.lock 2>/dev/null
			rm -f /opt/var/kvas/tg_bot.pid 2>/dev/null
			( sh /opt/apps/kvas/bin/tg_bot.sh >>/opt/var/kvas/tg_bot.log 2>&1 & ) 2>/dev/null
			sleep 1
			_bp=false
			for _p in $(ps 2>/dev/null | grep 'tg_bot\.sh' | grep -v grep | awk '{print $1}'); do _bp=true; done
			if [ "${_bp}" = "true" ]; then
				json_ok "бот перезапущен — проверьте реакцию на /menu"
			else
				json_error "бот не стартовал — см. /opt/var/kvas/tg_bot.log"
			fi
			;;
		kvas_debug)
			check_token "$token"
			# kvas debug — 5-20с: фоном + vpn_progress (task=kvas_debug)
			rm -f /tmp/kvas_debug.lock /tmp/kvas_debug.rc /tmp/kvas_debug.log 2>/dev/null || true
			(
				touch /tmp/kvas_debug.lock
				{
					out=$($KVAS_BIN debug 2>&1); rc=$?
					echo "$out"
					echo $rc > /tmp/kvas_debug.rc
				} > /tmp/kvas_debug.log 2>&1
				rm -f /tmp/kvas_debug.lock 2>/dev/null || true
			) >/dev/null 2>&1 &
			printf '{"ok":true,"pending":true,"task":"kvas_debug","msg":"Сбор отладочной информации..."}\n'
			;;
		kvas_debug_dns)
			check_token "$token"
			rm -f /tmp/kvas_debug_dns.lock /tmp/kvas_debug_dns.rc /tmp/kvas_debug_dns.log 2>/dev/null || true
			(
				touch /tmp/kvas_debug_dns.lock
				{
					out=$($KVAS_BIN debug dns 2>&1); rc=$?
					echo "$out"
					echo $rc > /tmp/kvas_debug_dns.rc
				} > /tmp/kvas_debug_dns.log 2>&1
				rm -f /tmp/kvas_debug_dns.lock 2>/dev/null || true
			) >/dev/null 2>&1 &
			printf '{"ok":true,"pending":true,"task":"kvas_debug_dns","msg":"Диагностика DNS..."}\n'
			;;
		kvas_debug_iptables)
			check_token "$token"
			rm -f /tmp/kvas_debug_ipt.lock /tmp/kvas_debug_ipt.rc /tmp/kvas_debug_ipt.log 2>/dev/null || true
			(
				touch /tmp/kvas_debug_ipt.lock
				{
					out=$($KVAS_BIN debug iptables 2>&1); rc=$?
					echo "$out"
					echo $rc > /tmp/kvas_debug_ipt.rc
				} > /tmp/kvas_debug_ipt.log 2>&1
				rm -f /tmp/kvas_debug_ipt.lock 2>/dev/null || true
			) >/dev/null 2>&1 &
			printf '{"ok":true,"pending":true,"task":"kvas_debug_iptables","msg":"Диагностика iptables..."}\n'
			;;
		tunnel_test_site)
			check_token "$token"
			_iface=$(echo "$QUERY_STRING" | sed 's/.*iface=//; s/&.*//')
			_iface=$(echo "$_iface" | sed 's/+/ /g; s/%/\\x/g' | xargs -0 printf 2>/dev/null)
			_site=$(echo "$QUERY_STRING" | sed 's/.*site=//')
			_site=$(echo "$_site" | sed 's/+/ /g; s/%2[fF]/\//g; s/%3[aA]/:/g; s/%/\\x/g' | xargs -0 printf 2>/dev/null)
			[ -z "$_iface" ] && json_error "iface required"
			[ -z "$_site" ] && json_error "site required"
			# Определяем метод: SOCKS5 для Proxy21/41/42, --interface для остальных
			# v670: aggregator — тот же SOCKS-порт 1097 (раньше уходил в --interface
			# aggregator → «нет ответа» на тесте сайта)
			local _method=""
			local _socks_port=""
			local _curl_opt=""
			case "$_iface" in
				Proxy21|t2s21|vless|aggregator) _method="socks"; _socks_port="1097"; _curl_opt="-x socks5h://127.0.0.1:${_socks_port}" ;;
				Proxy41|t2s41|hysteria) _method="socks"; _socks_port="10808"; _curl_opt="-x socks5h://127.0.0.1:${_socks_port}" ;;
				Proxy42|awg)           _method="socks"; _socks_port="10818"; _curl_opt="-x socks5h://127.0.0.1:${_socks_port}" ;;
				*)
					_method="interface"
					_ent=$(grep "$_iface" /opt/etc/inface_equals 2>/dev/null | head -1 | cut -d'|' -f2)
					[ -z "$_ent" ] && _ent="$_iface"
					_curl_opt="--interface $_ent"
					;;
			esac
			# v640: фон — цепочка curl до ~50с обрывала httpd-таймаут (Failed to fetch),
			# результат — JSON одной строкой в логе, опрос через vpn_progress (task=site_test)
			rm -f /tmp/kvas_site_test.lock /tmp/kvas_site_test.rc /tmp/kvas_site_test.log 2>/dev/null || true
			(
				touch /tmp/kvas_site_test.lock
				{
					# 1. IP туннеля — через IP-сервис
					_tunnel_ip=$(curl -s --max-time 10 $_curl_opt "https://2ip.io" 2>/dev/null)
					[ -z "$_tunnel_ip" ] && _tunnel_ip=$(curl -s --max-time 15 $_curl_opt "https://ifconfig.me" 2>/dev/null)
					echo "$_tunnel_ip" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' || _tunnel_ip="нет ответа"
					# 2. HTTP код сайта через туннель
					_http=$(curl -s --max-time 10 $_curl_opt -o /dev/null -w '%{http_code}' "https://${_site}" 2>/dev/null)
					# 3. Время отклика
					_time=$(curl -s --max-time 10 $_curl_opt -o /dev/null -w '%{time_total}' "https://${_site}" 2>/dev/null)
					[ -z "$_http" ] && _http="000"
					[ -z "$_time" ] && _time="0"
					# 4. Скорость скачивания (KB/s)
					_speed=$(curl -s --max-time 15 $_curl_opt -o /dev/null -w '%{speed_download}' "https://speed.cloudflare.com/__down?bytes=1048576" 2>/dev/null)
					{ [ -z "$_speed" ] || [ "$_speed" = "0" ]; } && _speed=$(curl -s --max-time 15 $_curl_opt -o /dev/null -w '%{speed_download}' "https://nbg1-speed.hetzner.com/1MB.bin" 2>/dev/null)
					[ -z "$_speed" ] && _speed="0"
					_speed=$(echo "$_speed" | awk '{printf "%.0f", $1/1024}')
					printf '{"ok":true,"ip":"%s","http":"%s","time":"%s","speed":"%s","method":"%s"}\n' "$_tunnel_ip" "$_http" "$_time" "$_speed" "$_method"
					echo 0 > /tmp/kvas_site_test.rc
				} > /tmp/kvas_site_test.log 2>&1
				rm -f /tmp/kvas_site_test.lock 2>/dev/null || true
			) >/dev/null 2>&1 &
			printf '{"ok":true,"pending":true,"task":"site_test","msg":"Проверка сайта..."}\n'
			;;
		tunnel_speed_test)
			check_token "$token"
			_iface=$(echo "$QUERY_STRING" | sed 's/.*iface=//; s/&.*//')
			_iface=$(echo "$_iface" | sed 's/+/ /g; s/%/\\x/g' | xargs -0 printf 2>/dev/null)
			[ -z "$_iface" ] && json_error "iface required"
			local _url="https://nbg1-speed.hetzner.com/100MB.bin"
			local _curl_opt=""
			# v670: aggregator — тот же SOCKS 1097 (раньше тест скорости вёл на
			# несуществующий интерфейс)
			case "$_iface" in
				Proxy21|t2s21|vless|aggregator) _curl_opt="-x socks5h://127.0.0.1:1097" ;;
				Proxy41|t2s41|hysteria) _curl_opt="-x socks5h://127.0.0.1:10808" ;;
				Proxy42|awg)           _curl_opt="-x socks5h://127.0.0.1:10818" ;;
				*)
					_ent=$(grep "$_iface" /opt/etc/inface_equals 2>/dev/null | head -1 | cut -d'|' -f2)
					[ -z "$_ent" ] && _ent="$_iface"
					_curl_opt="--interface $_ent"
					;;
			esac
			# v640: фон — 100MB+IP-цепочка до ~70с обрывала httpd-таймаут (Failed to fetch),
			# результат — JSON в логе, опрос через vpn_progress (task=speed)
			rm -f /tmp/kvas_speed.lock /tmp/kvas_speed.rc /tmp/kvas_speed.log 2>/dev/null || true
			(
				touch /tmp/kvas_speed.lock
				{
					_tunnel_ip=$(curl -s --max-time 10 $_curl_opt "https://2ip.io" 2>/dev/null)
					[ -z "$_tunnel_ip" ] && _tunnel_ip="нет ответа"
					_result=$(curl -s --max-time 60 $_curl_opt -o /dev/null -w '%{speed_download} %{time_total}' "$_url" 2>/dev/null)
					_speed=$(echo "$_result" | awk '{print $1}')
					_time=$(echo "$_result" | awk '{print $2}')
					[ -z "$_speed" ] && _speed="0"
					[ -z "$_time" ] && _time="0"
					_speed=$(echo "$_speed" | awk '{printf "%.0f", $1/1024}')
					printf '{"ok":true,"ip":"%s","speed":"%s","time":"%s"}\n' "$_tunnel_ip" "$_speed" "$_time"
					echo 0 > /tmp/kvas_speed.rc
				} > /tmp/kvas_speed.log 2>&1
				rm -f /tmp/kvas_speed.lock 2>/dev/null || true
			) >/dev/null 2>&1 &
			printf '{"ok":true,"pending":true,"task":"speed","msg":"Тест скорости..."}\n'
			;;
		*)
			json_error "unknown action"
			;;
	esac
}



main "$@"
