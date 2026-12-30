"""Run the package's shell functions against synthetic files in an isolated tree."""
import os, re, subprocess, sys, tempfile
from pathlib import Path

app = Path(sys.argv[1] if len(sys.argv) > 1 else 'opt').resolve()
paths = '''etc/kvas.conf etc/kvas.list etc/kvas2.list etc/tags.list etc/kvas.aggregator
etc/xray/kvas.json etc/xray/kvas.json.manual var/kvas/aggregator.state etc/awg/awg.conf apps/kvas/awg/etc/conf/env.sh
etc/hysteria/config.yaml apps/kvas/hysteria/etc/conf/env.sh etc/shadowsocks.json
etc/dnsmasq.conf etc/dnsmasq.d/kvas.dnsmasq etc/dnscrypt-proxy.toml etc/kvas.failover.conf
etc/AdGuardHome/AdGuardHome.yaml etc/AdGuardHome/kvas.ipset etc/AdGuardHome/data/filters/test
etc/adblock/ads.kvas.list etc/adblock/sources.list etc/adblock/block.list etc/adblock/exception.list
etc/adblock/temporary.list etc/adblock/parental.d/parental.list etc/dnsmasq.d/kvas-parental.dnsmasq
etc/hosts etc/kvas-monitor-web-enabled etc/kvas-failover-enabled etc/inface_equals kvas_web_pass
var/kvas/list2.disabled var/kvas/svc.awg.disabled var/kvas/svc.hysteria.disabled var/kvas/svc.vless.disabled
etc/init.d/S99adguardhome apps/kvas/hysteria/bin/hysteria apps/kvas/awg/bin/wireproxy sbin/xray bin/AdGuardHome'''.split()
cli = (app/'bin/kvas').read_text()
main = (app/'bin/libs/main').read_text()
setup = (app/'bin/main/setup').read_text()
vpn = (app/'bin/libs/vpn').read_text()
vless = (app/'bin/libs/vless').read_text()
def fn(src, name):
    return re.search(r'^'+name+r'\(\)\s*\{.*?^\}',src,re.S|re.M)[0]

def assignments(src):
    return '\n'.join(re.findall(r'^[A-Z0-9_]+=(?:/opt/|\$\{KVAS_BACKUP_PATH\})[^\s;]+$',src,re.M))

def run(mode, *args, success=True):
    r = subprocess.run(['busybox','ash','./run',mode,*args],cwd=root,capture_output=True,text=True)
    assert (r.returncode == 0) == success, (mode,r.stdout,r.stderr)
    return r.stdout

missing = []
for mode in ('backup','save','full'):
    with tempfile.TemporaryDirectory() as tmp:
        root=Path(tmp); opt=root/'opt'; opt.mkdir()
        lib=app/'bin/libs/backup'
        src='\n'.join([assignments(main),fn(main,'get_config_value'),fn(main,'set_config_value'),
            lib.read_text() if lib.exists() else '',
            'if [ "$1" != backup ]; then',assignments(vless),'fi',
            'get_hook_dir(){ echo iflayerchanged.d; }; install_vpn_hook(){ :; }; cmd_kvas_init(){ test ! -f init.fail; }',
            '''curl(){
                if [ "$4" = -d ]; then
                    printf '%s\\n' "$5" >> posts
                    jq -c '.[0].interface | {id:.name}' <<EOF >> interfaces
$5
EOF
                    echo '[]'
                else jq -s . interfaces; fi
            }
            mv(){
                if [ -f fail ] && [ "$2" = /opt/etc/hosts ]; then rm fail; return 1; fi
                command mv "$@"
            }''',
            'ready(){ :; }; when_ok(){ :; }; when_bad(){ :; }; log_in_file(){ :; }; print_line(){ :; }',
            fn(main,'backup_copy') if 'backup_copy()' in main else '',fn(setup,'restore_backup'),fn(setup,'restore_backups'),fn(setup,'save_backups'),
            fn(setup,'cmd_install'),fn(setup,'rm_previous_version_files'),fn(vpn,'dnsmasq_install'),fn(vpn,'dns_crypt_install'),
            '''rm_file(){ rm -f "$1"; }; rm_dir(){ rm -rf "$1"; }
            KVAS_POSTINST=1; INSTALL_LOG=install.log; ERROR_LOG_FILE=error.log
            read_ynq_timer(){ _kvas_do_restore=y; }; log_warning(){ :; }; log_info(){ :; }
            list__backup(){ :; }; clear_previous_version_net_rules(){ :; }; ip4__ipset__create_list(){ :; }
            check_crypto_ssr_libs(){ :; }; get_router_ip(){ echo 192.168.1.1; }
            setup_wizard_run(){ WIZ_RAN=1; }; cmd_vpn_status(){ :; }; hint__if_dns_ipv6(){ :; }; hint__if_ndnproxy_disabled(){ :; }
            case "$1" in
            full) save_backups /opt/kvas_uninstall_backup ;;
            install) cmd_install ;;
            save) save_backups ;; load) restore_backups ;;''',
            cli[cli.index('\n\tbackup)\n'):cli.index('\n\ttags)\n')],'esac'])
        (root/'run').write_text(src.replace('/tmp/',tmp+'/tmp/').replace('/opt/',str(opt)+'/'))
        files={opt/p: (b'\x7fELF' if '/bin/' in p or p.startswith(('bin/','sbin/')) else b'')+p.encode()+b'\n' for p in paths}
        files[opt/'etc/kvas.conf']=b'APP_VERSION=test\nAPP_RELEASE=705\nSETUP_FINISHED=true\nEXTRA=x,y\n'
        (root/'interfaces').write_text('{"id":"Proxy21"}\n')
        for name,num in [('awg',42),('hysteria',41)]:
            files[opt/f'apps/kvas/{name}/etc/conf/env.sh']=f'KEENETIC_PROXY_NAME="Proxy{num}"\nPROXY_LOCAL_PORT_SOCKS=108{num}\n'.encode()
            init=opt/f'apps/kvas/{name}/etc/init.d/S99{name}'
            init.parent.mkdir(parents=True); init.write_text('#!/bin/sh\nexit 0\n'); init.chmod(0o755)
        for f,b in files.items():
            f.parent.mkdir(parents=True,exist_ok=True); f.write_bytes(b)
        run(mode)
        folder=next(opt.glob('kvas_backup_*')) if mode=='backup' else opt/'etc/.kvas/backup/snapshot'
        for f in files: f.unlink()
        if mode=='full':
            folder=opt/'kvas_uninstall_backup'
            for name in ['S56dnsmasq','S09dnscrypt-proxy2','S96kvas']:
                s=opt/'etc/init.d'/name;s.write_text('#!/bin/sh\nexit 0\n');s.chmod(0o755)
            conf=opt/'etc/kvas.conf';conf.write_text('APP_VERSION=test\nAPP_RELEASE=705\n')
            (folder/'unexpected').touch();run('install',success=False)
            assert conf.read_text()=='APP_VERSION=test\nAPP_RELEASE=705\n'
            (folder/'unexpected').unlink();run('install')
            files[conf]+=b'SETUP_WIZARD_TODO=\n'
        elif mode=='backup': run('restore',str(folder))
        else: run('load')
        bad=[str(f.relative_to(opt)) for f,b in files.items() if not f.exists() or f.read_bytes()!=b]
        print(mode,len(files)-len(bad),'/',len(files),'missing or changed:',bad)
        missing+=bad
        for link in ['etc/init.d/S99awg','etc/init.d/S99hysteria','bin/hysteria','bin/wireproxy']:
            assert (opt/link).is_symlink() and os.access(opt/link,os.X_OK),link
        if mode=='backup' and not bad:
            posts=(root/'posts').read_text()
            assert 'Proxy21' not in posts and 'Proxy41' in posts and 'Proxy42' in posts
            conf=opt/'etc/kvas.conf'; conf.write_text('APP_RELEASE=706\n')
            (root/'fail').touch(); run('restore',str(folder),success=False)
            assert conf.read_text()=='APP_RELEASE=706\n' and not (root/'fail').exists()
            (root/'init.fail').touch(); run('restore',str(folder),success=False)
            assert 'APP_RELEASE=706\n' in conf.read_text() and 'x,y' in conf.read_text()
            (root/'init.fail').unlink()
            assert (root/'posts').read_text()==posts
            print('PASS links, proxy creation/idempotence, mid-write rollback, init failure, installed version')
            legacy=root/'legacy'; legacy.mkdir(); (legacy/'kvas.conf').write_bytes(b'APP_RELEASE=701\r\nTEST=1\r\n')
            run('restore',str(legacy)); assert conf.read_bytes().splitlines()==[b'APP_RELEASE=706',b'TEST=1',b'APP_VERSION=test'] and b'\r' not in conf.read_bytes()
            (folder/'extra').touch(); run('restore',str(folder),success=False); (folder/'extra').unlink()
            (folder/'SHA256SUMS').rename(folder/'sums'); run('restore',str(folder),success=False); (folder/'sums').rename(folder/'SHA256SUMS')
            (folder/'kvas.list').unlink()
            (opt/'etc/kvas.conf').write_text('keep\n')
            run('restore',str(folder),success=False)
            assert (opt/'etc/kvas.conf').read_text()=='keep\n'
            print('PASS incomplete snapshot rejected before writes')
assert not missing
