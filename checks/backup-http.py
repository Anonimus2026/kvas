"""Feed HTTP requests to the socat handler and BusyBox CGI in a temporary filesystem."""
import io, json, re, subprocess, sys, tarfile, tempfile, time
from pathlib import Path

app=Path(sys.argv[1] if len(sys.argv)>1 else 'opt').resolve()/'bin'
def fn(lib,name):
    return re.search(r'^'+name+r'\(\)\s*\{.*?^\}',(app/'libs'/lib).read_text(),re.S|re.M)[0]

with tempfile.TemporaryDirectory() as tmp:
    root=Path(tmp); opt=root/'opt'; etc=opt/'etc'; base=opt/'apps/kvas/bin'
    def write(path,src):
        path.parent.mkdir(parents=True,exist_ok=True)
        path.write_text(src.replace('#!/bin/sh','#!/bin/busybox ash').replace('/tmp/',tmp+'/tmp/').replace('/opt/',str(opt)+'/').replace('-C /opt ',f'-C {opt} '))
        path.chmod(0o755)
    handler=(app/'monitor/httpd.sh').read_text().split("<< 'HANDLER_EOF'\n")[1].split('\nHANDLER_EOF')[0]
    write(root/'handler',handler)
    write(base/'monitor/www/cgi-bin/manage.sh',(app/'monitor/www/cgi-bin/manage.sh').read_text())
    write(base/'libs/tgq',':'); write(base/'libs/backup',(app/'libs/backup').read_text())
    write(root/'tmp/kvas_web_tokens/test',str(int(time.time())))
    cli=(app/'kvas').read_text()
    write(base/'kvas','\n'.join(['#!/bin/sh','KVAS_CONF_FILE=/opt/etc/kvas.conf','. /opt/apps/kvas/bin/libs/backup',
        fn('main','get_config_value'),fn('main','install_vpn_hook'),fn('vpn','cmd_kvas_init'),fn('vpn','all_services_restart'),
        '''get_hook_dir(){ echo iflayerchanged.d; }
warning(){ :; }; print_line(){ :; }; log_info(){ :; }; log_warning(){ :; }
has_adguard_enable(){ return 1; }; is_shadowsocks_enabled(){ return 1; }; is_vless_over_proxy_enabled(){ return 1; }
update_iptables(){ echo firewall >> calls; }; update_ipset(){ echo ipset >> calls; }; update_adblock(){ :; }
service_restart(){ echo "$2" >> calls; [ ! -f failure ] || [ "$2" != S56dnsmasq ]; }
case "$1" in''',cli[cli.index('\n\tbackup)\n'):cli.index('\n\ttags)\n')],'esac']))
    write(etc/'kvas.conf','APP_RELEASE=706\nINFACE_CLI=Proxy42\n'); write(etc/'kvas.list','example.org\n')
    for svc,b in [('awg','wireproxy'),('hysteria','hysteria')]:
        write(base.parent/svc/'bin'/b,'\x7fELFtest');write(base.parent/svc/'etc/init.d'/('S99'+svc),'#!/bin/sh\n[ "$1" != status ] || [ -f "$0.running" ]\n')
    def request(action,data=None,auth=True,length=None,raw=False):
        query='action='+action+('&token=test' if auth else '')
        method='POST' if data is not None else 'GET'
        wire=f'{method} /cgi-bin/manage.sh?{query} HTTP/1.0\r\nContent-Length: {length if length is not None else len(data or b"")}\r\n\r\n'.encode()+(data or b'')
        proc=subprocess.run(['busybox','ash','handler'],cwd=root,input=wire,capture_output=True,timeout=15)
        assert b'\r\n\r\n' in proc.stdout,(action,proc)
        headers,body=proc.stdout.split(b'\r\n\r\n',1)
        if raw: return headers,body
        try: return json.loads(body)
        except ValueError: raise AssertionError((action,proc))
    def finish(job,rc='0'):
        assert job.get('pending'),job
        for _ in range(100):
            p=request('vpn_progress&task='+job['task'])
            if not p['running']:
                assert p['rc']==rc,p
                return p['log']
            time.sleep(.03)
        raise AssertionError('timeout')
    finish(request('backup'))
    info=json.loads(finish(request('backup_download')))
    url=info['url'].split('action=')[1]
    assert 'error' in request(url,auth=False)
    h,archive=request(url,raw=True)
    assert b'application/gzip' in h and b'Content-Length: '+str(len(archive)).encode() in h
    with tarfile.open(fileobj=io.BytesIO(archive)) as tf:
        assert tf.extractfile(info['name']+'/kvas.list').read()==b'example.org\n'
    print('PASS backup, download, auth, gzip headers and contents')
    (etc/'kvas.list').write_text('changed')
    for data,length in [(b'bad',None),(archive,len(archive)+1),(b'x',268435457),(archive[:100],None)]:
        assert 'error' in request('restore_upload',data,length=length)
    lock=root/'tmp/kvas_restore.lock';lock.touch()
    assert 'error' in request('restore_upload',archive) and 'error' in request('restore');lock.unlink()
    assert (etc/'kvas.list').read_text()=='changed' and not list(opt.glob('.kvas_post*'))
    finish(request('restore_upload',archive));assert (etc/'kvas.list').read_text()=='example.org\n'
    assert (root/'calls').read_text().splitlines()==['firewall','ipset','S56dnsmasq','S09dnscrypt-proxy2','S99awg']
    assert (etc/'ndm/iflayerchanged.d/100-kvas-vpn').is_symlink()
    write(etc/'kvas.conf','APP_RELEASE=706\nINFACE_CLI=Proxy41\n')
    finish(request('backup'));finish(request('restore'))
    assert (root/'calls').read_text().splitlines()[-1]=='S99hysteria',(root/'calls').read_text()
    (etc/'init.d/S99awg.running').touch();finish(request('backup'));finish(request('restore'))
    assert (root/'calls').read_text().splitlines()[-2:]==['S99hysteria','S99awg']
    (etc/'init.d/S99awg.running').unlink()
    write(opt/'var/kvas/svc.hysteria.disabled','')
    finish(request('backup'));(opt/'var/kvas/svc.hysteria.disabled').unlink();finish(request('restore'))
    assert (root/'calls').read_text().splitlines()[-1]=='S09dnscrypt-proxy2'
    (root/'failure').touch();finish(request('restore'), '1');(root/'failure').unlink()
    print('PASS invalid/truncated/oversize/busy, upload, restore, hook, service dispatch and DNS failure')
    assert request('backup_cleanup&id='+info['name'])['ok'] and 'error' in request(url)
    (etc/'kvas.conf').unlink();finish(request('backup_download'),'1');finish(request('backup'),'1')
    print('PASS cleanup and backup error propagation')
