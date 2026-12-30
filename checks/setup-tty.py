"""Exercise postinst and wizard input with a foreground BusyBox shell on a PTY."""
import os
import pty
import re
import select
import sys
import tempfile
import time
from pathlib import Path

app = Path(sys.argv[1] if len(sys.argv) > 1 else 'opt')
post = (app / 'postinst').read_text()
setup = (app / 'bin/main/setup').read_text()
main = (app / 'bin/libs/main').read_text()
post = post[post.index('    _kvas_need_setup=""'):post.index('    # Web UI —')]
post = post.replace('/opt/apps/kvas/bin/kvas', 'busybox ash ./wizard')


def function(source, name):
    return re.search(r'^' + name + r'\(\)\s*\{.*?^\}', source, re.M | re.S)[0]


with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    (root / 'post').write_text('kvas_conf=conf\n' + post + '\necho POST_DONE\n')
    (root / 'wizard').write_text('\n'.join([
        'KVAS_CONF_FILE=conf', 'print_line(){ :; }', 'warning(){ echo "$1"; }',
        function(main, 'get_config_value'), function(main, 'set_config_value'),
        function(setup, 'setup_wizard_select'),
        'echo "MODE:$1:${KVAS_POSTINST:-0}"', 'setup_wizard_select',
        'echo "RESULT:$WIZ_RAN:$WIZ_CONNECTIONS!"',
    ]))
    for keys, expected in [('1 4', 'vless aggregator'), ('1,2,5', 'vless hysteria awg'), ('S', '')]:
        (root / 'conf').write_text('SETUP_FINISHED=\nSETUP_CONNECTIONS=\n')
        pid, fd = pty.fork()
        if not pid:
            os.chdir(tmp)
            os.execlp('busybox', 'busybox', 'ash', '-c', 'busybox ash post; echo SHELL_READY; read -r cmd; echo "SHELL:$cmd!"')
        data = bytearray()

        def wait(marker):
            deadline = time.monotonic() + 4
            while marker.encode() not in data:
                assert select.select([fd], [], [], max(0, deadline - time.monotonic()))[0], data.decode()
                data.extend(os.read(fd, 4096))

        try:
            wait('Ваш выбор:')
            assert b'MODE:setup:1' in data, data.decode()
            for key in keys:
                os.write(fd, key.encode())
                until = time.monotonic() + 0.25
                while select.select([fd], [], [], max(0, until - time.monotonic()))[0]:
                    data.extend(os.read(fd, 4096))
                assert b'POST_DONE' not in data and b'RESULT:' not in data, data.decode()
            os.write(fd, b'\n')
            wait('SHELL_READY')
            assert f'RESULT:1:{expected}!'.encode() in data, data.decode()
            assert data.index(b'RESULT:') < data.index(b'POST_DONE')
            os.write(fd, b'next\n')
            wait('SHELL:next!')
            assert f'SETUP_CONNECTIONS={expected}\n' in (root / 'conf').read_text()
            print('PASS', keys, '->', expected or 'skip')
        finally:
            os.close(fd)
            os.waitpid(pid, 0)
