"""Loopback-only CGI -> BusyBox -> Xray integration test. Run in a Linux test container."""
import http.server, json, os, shutil, socket, subprocess, sys, tempfile, threading, time
from pathlib import Path

source = Path(sys.argv[1] if len(sys.argv)>1 else 'opt')
xray = Path(os.environ['XRAY']).resolve()
uid = '11111111-1111-4111-8111-111111111111'

class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b'192.0.2.1\n')

with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    app = root/'opt/apps/kvas'
    for folder in ['opt/bin','opt/etc','opt/var/kvas','tmp/kvas_web_tokens','tmp/log']:
        (root/folder).mkdir(parents=True,exist_ok=True)
    (root/'opt/bin/sh').symlink_to(shutil.which('busybox'))
    if os.environ.get('JQ'):
        (root/'opt/bin/jq').symlink_to(Path(os.environ['JQ']).resolve())
    (root/'tmp/kvas_web_tokens/test').write_text(str(int(time.time())))
    (root/'opt/etc/kvas.conf').write_text('INFACE_CLI=Proxy21\n')
    (root/'opt/etc/kvas.json').write_text('original')
    for rel in ['bin/monitor/www/cgi-bin/manage.sh','bin/main/tsfilter','bin/libs/aggregator','bin/libs/vless']:
        out=app/rel
        out.parent.mkdir(exist_ok=True,parents=True)
        code=(source/rel).read_text()
        if rel.endswith('vless'):
            code=code[code.index('_vless_query()'):code.index('set_cursor_to_line_above()')]
        out.write_text(code.replace('/tmp/',tmp+'/tmp/').replace('/opt/',tmp+'/opt/'))
        out.chmod(0o755)
    (app/'bin/libs/tgq').write_text('tg_notify(){ :; }\n')
    def cgi(action):
        env=dict(os.environ,QUERY_STRING='action='+action+'&token=test',NO_PROXY='',no_proxy='')
        raw=subprocess.check_output(['busybox','ash',app/'bin/monitor/www/cgi-bin/manage.sh'],env=env,timeout=12)
        return json.loads(raw)
    def finish(job):
        for _ in range(160):
            p=cgi('agg_progress')
            assert p.get('job')==job['job'],p
            if p['phase'] not in ['waiting','checking']:
                return p['phase']
            time.sleep(.2)
        raise TimeoutError(job)
    http=http.server.HTTPServer(('127.0.0.1',0),Handler)
    threading.Thread(target=http.serve_forever,daemon=True).start()
    ports=[]
    for _ in range(4):
        s=socket.socket();s.bind(('127.0.0.1',0));ports.append(s)
    port, live, test, closed=[s.getsockname()[1] for s in ports]
    # Exercise the fallback used when only ifconfig.me (probe 2) responds.
    first, second = http.server_port, closed
    if os.environ.get('ONLY_PROBE2') == '1':
        first, second = second, first
    for s in ports: s.close()
    server={'inbounds':[{'listen':'127.0.0.1','port':port,'protocol':'vless','settings':{'clients':[{'id':uid}],'decryption':'none'}}], 'outbounds':[{'protocol':'freedom'}]}
    (root/'server.json').write_text(json.dumps(server))
    pool=root/'opt/etc/pool'
    pool.write_text(''.join(f'vless://{uid}@127.0.0.1:{p}?security=none&type=tcp\n' for p in [closed,port]))
    with (app/'bin/libs/aggregator').open('a') as f:
        f.write(f'''
AGG_POOL_FILE={pool} AGG_STATE_FILE={root}/state AGG_MANUAL_FILE={root}/saved
VLESS_CONFIG_FILE={root}/opt/etc/kvas.json XRAY={xray}
AGG_SB_DEEP_PORT={test} PROXY_LOCAL_IP=127.0.0.1 PROXY_VLESS_PORT={live}
AGG_PROBE_URL1=http://127.0.0.1:{first}/ AGG_PROBE_URL2=http://127.0.0.1:{second}/ AGG_PROBE_URL3=http://127.0.0.1:{closed}/
IP_FILTER='192[.]0[.]2[.]1'
agg_wan_ok(){{ return 0; }}
agg_ensure_tcp_tools(){{ return 1; }}
agg_xray_restart_quiet(){{
    "$XRAY" run -c "$VLESS_CONFIG_FILE" </dev/null >{root}/run.log 2>&1 &
    echo $! >> {root}/pids
}}
''')
    # The test server must support loopback destinations (tested with 25.3.6).
    process=subprocess.Popen([os.environ.get('XRAY_SERVER',xray),'run','-c',root/'server.json'],stdout=subprocess.DEVNULL)
    try:
        status=cgi('agg_status');assert status['total']==2,status
        job=cgi('agg_set&n=2&rev='+status['revision'])
        assert 'error' in cgi('agg_auto')
        assert finish(job)=='ok'
        status=cgi('agg_status'); assert status['active']==2 and status['mode']=='manual',status
        assert finish(cgi('agg_set&n=1&rev='+status['revision']))=='unreachable'
        assert cgi('agg_status')['active']==2
        assert finish(cgi('agg_auto'))=='ok'
        status=cgi('agg_status'); assert status['mode']=='auto' and status['active']==2,status
        assert len((root/'pids').read_text().splitlines())==1
        print('PASS CGI to Xray: VLESS data transfer, busy, refused endpoint, Auto without restart')
    except Exception:
        for log in root.rglob('*.log'):
            print(log.name,log.read_text()[-700:])
        raise
    finally:
        process.terminate();process.wait()
        if (root/'pids').exists():
            for pid in (root/'pids').read_text().splitlines():
                try: os.kill(int(pid),15)
                except ProcessLookupError: pass
        http.shutdown();http.server_close()
