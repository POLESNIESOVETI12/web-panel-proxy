"""Run an administrator's domain change outside the panel's service."""
import json
import re
import secrets
import subprocess
import sys
import time
from pathlib import Path

import wpp_ip_mode as mode


STATE = Path('/run/web-panel-proxy-domain.json')
LOCK = Path('/run/lock/web-panel-proxy-domain.lock')
UNIT = 'web-panel-proxy-domain-attach.service'
JOB_LIFETIME = 600


def current():
    try:
        return json.loads(STATE.read_text(encoding='utf-8'))
    except FileNotFoundError:
        return {}


def save(job):
    mode.atomic(STATE, json.dumps(job, ensure_ascii=False).encode())


def status():
    job = current()
    if job.get('state') == 'running' and time.time() - job['started'] > JOB_LIFETIME:
        return {**job, 'state': 'error', 'message': 'Не получен результат переноса. Проверьте адрес панели и повторите попытку.'}
    return job


def start(value, address):
    import fcntl
    domain = mode.normalize_domain(value)
    if not mode.is_ip(address) or mode.host() != address:
        raise ValueError('Панель уже работает на домене. Обновите страницу.')
    with LOCK.open('a', encoding='ascii') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if status().get('state') == 'running':
            raise ValueError('Домен уже подключается. Дождитесь результата.')
        if subprocess.run(['systemctl', 'is-active', '--quiet', UNIT], timeout=10).returncode == 0:
            raise ValueError('Перенос ещё выполняется. Дождитесь результата.')
        job = {'id': secrets.token_hex(16), 'domain': domain, 'previous': address,
               'state': 'running', 'message': 'Проверяем DNS…', 'started': time.time()}
        save(job)
        try:
            subprocess.run(['systemd-run', '--quiet', '--collect', '--no-block', '--unit='+UNIT,
                            '/usr/bin/python3', '-B', str(Path(__file__).resolve()), job['id']],
                           check=True, timeout=10)
        except (OSError, subprocess.SubprocessError):
            save({**job, 'state': 'error', 'message': 'Не удалось запустить перенос. Попробуйте снова.'})
            raise
        return job


def finish(job_id):
    job = current()
    if job.get('id') != job_id or job.get('state') != 'running':
        return

    def report(message):
        job['message'] = message
        save(job)

    try:
        mode.attach_domain(job['domain'], report=report)
    except (ValueError, BlockingIOError) as error:
        job['state'] = 'error'
        job['message'] = ('Сейчас выполняется обновление или перенос. Повторите попытку позже.'
                          if isinstance(error, BlockingIOError) else str(error))
        print(f'Перенос не завершён: {error}', file=sys.stderr)
    except Exception as error:
        job['state'] = 'error'
        job['message'] = 'Перенос не завершился. Проверьте журнал службы подключения домена.'
        print(f'Перенос не завершён: {error}', file=sys.stderr)
    else:
        job['state'] = 'done'
        job['message'] = 'Домен подключён. Войдите в панель по новому адресу.'
    save(job)


def ready(job_id, origin, configured_domain):
    job = current()
    return (re.fullmatch(r'[0-9a-f]{32}', job_id) is not None
            and job.get('state') == 'done' and job.get('id') == job_id
            and time.time() - job['started'] < JOB_LIFETIME
            and configured_domain == job['domain']
            and origin == 'https://' + job['previous'])


if __name__ == '__main__':
    finish(sys.argv[1])
