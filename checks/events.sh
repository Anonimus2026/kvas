#!/bin/sh
# BusyBox ash + jq. Run against an unpacked opt/apps/kvas or the repository opt.
set -e
src=${1:-opt}
w=$(mktemp -d)
trap 'rm -rf "$w"' EXIT
mkdir -p "$w/opt/etc/ndm/netfilter.d" "$w/backup" "$w/opt/apps"
ln -s "$(cd "$src" && pwd)" "$w/opt/apps/kvas"
KVAS_BACKUP_PATH=$w/backup
INFACE_NAMES_FILE=$w/names PROXY_VLESS_NAME=Proxy21
ndm=$w/opt/etc/ndm
{
 sed -n '/^get_firmware_version()/,/^}/p; /^get_hook_dir()/,/^}/p; /^install_vpn_hook()/,/^}/p; /^reset_connection()/,/^}/p' "$src/bin/libs/main"
 sed -n '/^cmd_pause_kvas()/,/^}/p; /^cmd_unpause_kvas()/,/^}/p' "$src/bin/main/setup"
 sed -n '/^update_interface_name_list()/,/^}/p' "$src/bin/libs/vpn"
} | sed "s@/opt/@$w/opt/@g" > "$w/lib"
. "$w/lib"
curl(){ printf '{"title":"KeeneticOS %s.1.3"}' "$major"; }
major=3
test "$(get_hook_dir)" = ifstatechanged.d
install_vpn_hook "$(get_hook_dir)"
for major in 4 5 10; do test "$(get_hook_dir)" = iflayerchanged.d; done
install_vpn_hook "$(get_hook_dir)"
test ! -L "$ndm/ifstatechanged.d/100-kvas-vpn"
touch "$ndm/iflayerchanged.d/kvas-ips-reset" "$ndm/netfilter.d/100-vpn-mark"
ready(){ :; }; when_ok(){ :; }; when_bad(){ exit 1; }; ip4__flush(){ :; }
cmd_kvas_init(){ :; }; restart_all_services(){ :; }
for dir in iflayerchanged.d ifstatechanged.d; do
 install_vpn_hook "$dir"
 cmd_pause_kvas
 test ! -e "$ndm/$dir/100-kvas-vpn"
 test ! -e "$ndm/iflayerchanged.d/kvas-ips-reset"
 cmd_unpause_kvas
 test -f "$ndm/$dir/100-kvas-vpn"
 test -f "$ndm/iflayerchanged.d/kvas-ips-reset"
done
echo 'PASS firmware, hook migration and pause/resume'
inface_cli(){ echo Proxy2; }; logger(){ :; }
link_reboot(){ echo "restart:$1" >> "$w/actions"; }
cmd_vpn_iptable_reset(){ echo rules >> "$w/actions"; }
layer=ctrl
for level in disabled running; do
 for id in Proxy21 Proxy2; do
  for h in "$src"/etc/ndm/iflayerchanged.d/*; do
   sed '/^\. /d' "$h" > "$w/hook"
   (set -- hook; . "$w/hook")
  done
 done
done
test "$(cat "$w/actions")" = "$(printf 'restart:Proxy2\nrules')"
echo 'PASS exact event matching, one action per change'
curl(){
 case "$*" in
  *version*) echo '{"title":"5.1.1"}' ;;
  *-d*) echo post >> "$w/requests" ;;
  *) echo get >> "$w/requests"; echo '[{"id":"Proxy21","type":"Proxy","state":"up","description":"A & B/C"},{"id":"Proxy2","type":"Proxy","state":"up","interface-name":"two"}]' ;;
 esac
}
sleep(){ :; }; warning(){ :; }; print_line(){ :; }; get_ssr_entware_interface(){ echo ss; }
reset_connection Proxy2 0
test "$(cat "$w/requests")" = "$(printf 'get\npost\npost')"
if reset_connection '' 0; then exit 1; fi
: > "$w/requests"
reset_connection(){ id=$1 system_name=tun$1 busybox ash "$HOOK_INFACE_FILE"; }
update_interface_name_list
test "$(cat "$w/requests")" = get
grep -Fxq 'Proxy21|tunProxy21|A & B/C [vless]' "$INFACE_NAMES_FILE"
grep -Fxq 'Proxy2|tunProxy2|two' "$INFACE_NAMES_FILE"
echo 'PASS interface snapshot, names, request counts'
sed -n '/# Sort and add status\/activity/,/while IFS=/p' "$src/bin/monitor/www/cgi-bin/data.sh" > "$w/sort"
echo 'printf "%s|%s\n" "$_kvas_ip" "$_kvas_name"; done' >> "$w/sort"
_kvas_list='192.168.1.10|Anna
192.168.1.2|Zed'
_kvas_sort=name
test "$(. "$w/sort")" = "$_kvas_list"
_kvas_sort=ip
test "$(. "$w/sort")" = "$(printf '192.168.1.2|Zed\n192.168.1.10|Anna')"
echo 'PASS Web UI name and numeric IP order'
sed -n '/^cmd_manual_gateway_set()/,/^}/p' "$src/bin/libs/vpn" | sed 's@/opt/sbin/ip a@fake_ip@' > "$w/gw"
. "$w/gw"
IP_FILTER='[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}'
fake_ip(){ printf 'inet 192.168.1.10/24 dev test10\ninet 192.168.1.1/24 dev test1\n'; }
ndm_gateway_change(){ test "$1" = 192.168.1.1; }
switch_vpn_on(){ test "$1" = test1; echo selected > "$w/selected"; }
cmd_manual_gateway_set 192.168.1.1 </dev/null
test -f "$w/selected"
echo 'PASS manual gateway argument and exact address'
sed -n '/^package_url=$(curl/,/^esac/p' "$src/bin/main/upgrade" > "$w/upgrade"
curl(){
 case "$*" in *latest*) echo '{"assets":[{"browser_download_url":"https://example.org/kvas_1_beta-10-999_all.ipk"},{"browser_download_url":"https://example.org/kvas_1_beta-10-1000_all.ipk"},{"browser_download_url":"https://example.org/other"}]}' ;; *) echo '[]' ;; esac
}
. "$w/upgrade"
test "$package_url" = https://example.org/kvas_1_beta-10-1000_all.ipk
echo 'PASS upgrade fallback numeric order'
