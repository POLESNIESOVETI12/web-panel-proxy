"""Installation by public IPv4, a managed VLESS REALITY listener and domain setup."""
import ipaddress
import json
import os
from pathlib import Path
import re
import secrets
import socket
import subprocess
import sys
import tempfile
import time
from urllib.parse import quote, urlencode
from uuid import uuid4


CADDY = Path('/etc/caddy/Caddyfile')
HOST_UNIT = Path('/etc/systemd/system/caddy.service.d/tproxy.conf')
PANEL_UNIT = Path('/etc/systemd/system/tproxy-panel.service')
RELAY_CONFIG = Path('/etc/tproxy-server/config.json')
REALITY = Path('/etc/web-proxy-panel/reality.json')
XRAY = '/opt/web-panel-proxy/xray/xray'
PORT = 8443
FLOW = 'xtls-rprx-vision'
TARGET = 'www.cloudflare.com'
DOMAIN_RE = re.compile(r'(?=.{1,253}$)(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?')
KEY_RE = re.compile(r'[A-Za-z0-9_-]{43}')


def is_ip(value):
    try:
        candidate = ipaddress.ip_address(value)
    except ValueError:
        return False
    return candidate.version == 4 and candidate.is_global and not candidate.is_multicast


def read_env(text, key):
    match = re.search(r'^Environment=' + re.escape(key) + r'=([^\r\n]+)$', text, re.M)
    return match[1] if match else ''


def host():
    try:
        return read_env(HOST_UNIT.read_text(encoding='utf-8'), 'TPROXY_HOSTNAME')
    except FileNotFoundError:
        return ''


def ip_mode():
    return is_ip(host())


def atomic(path, data, mode=0o600):
    previous = path.stat() if path.exists() else None
    fd, temporary = tempfile.mkstemp(prefix='.wpp-', dir=path.parent)
    try:
        with os.fdopen(fd, 'wb') as stream:
            if previous is not None and hasattr(os, 'fchown'):
                os.fchown(stream.fileno(), previous.st_uid, previous.st_gid)
            stream.write(data)
            stream.flush()
            os.fsync(stream.fileno())
        os.chmod(temporary, previous.st_mode & 0o777 if previous else mode)
        os.replace(temporary, path)
    finally:
        Path(temporary).unlink(missing_ok=True)


def load_reality(path=None):
    path = REALITY if path is None else path
    config = json.loads(path.read_text(encoding='utf-8'))
    if not (isinstance(config, dict) and is_ip(config.get('address', ''))
            and isinstance(config.get('server_name'), str) and DOMAIN_RE.fullmatch(config['server_name'])
            and all(isinstance(config.get(key), str) and KEY_RE.fullmatch(config[key]) for key in ('private_key', 'public_key'))
            and re.fullmatch(r'[0-9a-f]{16}', str(config.get('short_id', '')))):
        raise ValueError('Повреждены настройки REALITY.')
    probes = config.get('probes', {})
    if not isinstance(probes, dict) or any(
        not re.fullmatch(r'[a-z0-9][a-z0-9_-]{2,63}', cid)
        or not isinstance(key, str)
        or not re.fullmatch(r'[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}', key)
        for cid, key in probes.items()
    ):
        raise ValueError('Повреждены служебные ключи REALITY.')
    return config


def ensure_reality(address, path=None, xray=XRAY):
    path = REALITY if path is None else path
    if path.exists():
        return load_reality(path)
    if not is_ip(address):
        raise ValueError('Для REALITY укажите публичный IPv4.')
    result = subprocess.run([xray, 'x25519'], capture_output=True, text=True, timeout=15)
    fields = dict(re.findall(r'^([A-Za-z ()]+):[ \t]*([A-Za-z0-9_-]{43})[ \t]*$', result.stdout, re.M))
    private = fields.get('PrivateKey') or fields.get('Private key')
    public = fields.get('Password') or fields.get('PublicKey') or fields.get('Public key') or fields.get('Password (PublicKey)')
    if result.returncode or not private or not public:
        raise ValueError('Xray не смог создать ключи REALITY.')
    config = {'address': address, 'server_name': TARGET, 'private_key': private,
              'public_key': public, 'short_id': secrets.token_hex(8)}
    atomic(path, (json.dumps(config) + '\n').encode())
    return config


def is_reality(connection):
    return bool(connection and connection.get('protocol') == 'vless' and connection.get('config', {}).get('route') == 'reality')


def reality_clients(registry):
    return {row['id'] for row in registry['connections'] if is_reality(row) and row.get('enabled', True)}


def reality_probe_clients(registry):
    enabled = reality_clients(registry)
    if not enabled or not REALITY.is_file():
        return []
    probes = load_reality(REALITY).get('probes', {})
    return [{'id': key, 'email': 'health-reality:' + cid, 'level': 0}
            for cid, key in probes.items() if cid in enabled]


def ensure_probe(registry, cid, apply_runtime):
    enabled = reality_clients(registry)
    if cid not in enabled:
        raise ValueError('Включите подключение VLESS REALITY перед проверкой каскада.')
    old = REALITY.read_bytes()
    config = load_reality(REALITY)
    probes = config.get('probes', {})
    if cid in probes:
        return config, probes[cid]
    key = str(uuid4())
    config['probes'] = {name: value for name, value in probes.items() if name in enabled}
    config['probes'][cid] = key
    atomic(REALITY, (json.dumps(config) + '\n').encode())
    try:
        apply_runtime()
    except Exception:
        atomic(REALITY, old)
        apply_runtime()
        raise
    return config, key


def active_ports(registry, users):
    if reality_probe_clients(registry):
        return {PORT}
    connection_ids = reality_clients(registry)
    return {PORT} if any(u.get('enabled', True) and u.get('protocol') == 'vless' and u.get('connection_id') in connection_ids for u in users) else set()


def inbound(config, clients):
    return {'tag': 'vless-reality', 'listen': '0.0.0.0', 'port': PORT, 'protocol': 'vless',
            'settings': {'decryption': 'none', 'clients': [{**entry, 'flow': FLOW} for entry in clients]},
            'streamSettings': {'network': 'raw', 'security': 'reality', 'realitySettings': {
                'target': config['server_name'] + ':443', 'serverNames': [config['server_name']],
                'privateKey': config['private_key'], 'shortIds': [config['short_id']]}}}


def link(config, uuid, label, route=None):
    route = route or {'address': config['address'], 'port': PORT}
    params = {'encryption': 'none', 'security': 'reality', 'sni': config['server_name'], 'fp': 'chrome',
              'type': 'tcp', 'flow': FLOW, 'pbk': config['public_key'], 'sid': config['short_id']}
    return f'vless://{quote(uuid, safe="-")}@{route["address"]}:{route["port"]}?{urlencode(params)}#{label}'


def cert_settings(text, address):
    """Use a publicly trusted short-lived ACME IP certificate in IP mode."""
    text = re.sub(r'(?m)^[ \t]*# WPP IP CERT (SNI|PROFILE) BEGIN\n[^\n]*\n[ \t]*# WPP IP CERT \1 END\n', '', text)
    if not is_ip(address):
        return text
    if re.search(r'(?m)^\s*default_sni\s', text):
        raise ValueError('В Caddy уже настроен default_sni. Проверьте конфигурацию перед установкой по IP.')
    text, count = re.subn(r'(?m)^\{[ \t]*\n', '{\n    # WPP IP CERT SNI BEGIN\n    default_sni ' + address + '\n    # WPP IP CERT SNI END\n', text, count=1)
    if count != 1:
        raise ValueError('Не найден общий блок Caddy.')
    marker = r'(?s)(# WPP TLS WITHOUT PORT 80 BEGIN\n.*?)([ \t]+disable_http_challenge\n)'
    extra = '\t\t\t# WPP IP CERT PROFILE BEGIN\n\t\t\tprofile shortlived\n\t\t\t# WPP IP CERT PROFILE END\n'
    text, count = re.subn(marker, lambda match: match[1] + match[2] + extra, text, count=1)
    if count != 1:
        raise ValueError('Не найден блок сертификата WEB PANEL PROXY.')
    return text


def replace_env(text, key, old, new):
    line = f'Environment={key}={old}'
    text, count = re.subn(r'^' + re.escape(line) + r'$', f'Environment={key}={new}', text, flags=re.M)
    if count != 1:
        raise ValueError('Не найдена настройка ' + key)
    return text


def migrate_configs(files, domain):
    """Produce the domain config without rewriting unrelated Caddy sites."""
    old = read_env(files[HOST_UNIT], 'TPROXY_HOSTNAME')
    panel_path = read_env(files[PANEL_UNIT], 'WEBPROXY_PANEL_PATH')
    if not is_ip(old) or not re.fullmatch(r'/panel-[a-z0-9-]{3,64}', panel_path):
        raise ValueError('Команда рассчитана на установленную панель в режиме публичного IPv4.')
    if not DOMAIN_RE.fullmatch(domain) or re.fullmatch(r'[0-9.]+', domain):
        raise ValueError('Укажите домен без https:// и пути.')
    text = files[CADDY]
    if re.search(r'(?m)^[ \t]*' + re.escape(domain) + r'(?:[\s:{,]|$)', text):
        raise ValueError('Этот домен уже используется в Caddyfile.')
    text, count = re.subn(r'(?m)^([ \t]*)' + re.escape(old) + r'([ \t]*\{)[ \t]*$', r'\g<1>' + domain + r'\g<2>', text)
    if count != 1:
        raise ValueError('Не найден отдельный сайт WEB PANEL PROXY для прежнего IP.')
    import wpp_extra_protocols
    relay = json.loads(files[RELAY_CONFIG])
    if relay.get('public_hostname') != old:
        raise ValueError('Адрес реле не совпадает с адресом панели.')
    relay['public_hostname'] = domain
    return {CADDY: wpp_extra_protocols.naive_ingress(cert_settings(text, domain), domain),
            HOST_UNIT: replace_env(files[HOST_UNIT], 'TPROXY_HOSTNAME', old, domain),
            PANEL_UNIT: replace_env(files[PANEL_UNIT], 'WEBPROXY_DOMAIN', old, domain),
            RELAY_CONFIG: json.dumps(relay, indent=2) + '\n'}, panel_path


def command(*args):
    subprocess.run(args, check=True, timeout=50, stdout=subprocess.DEVNULL)


def wait_https(domain, panel_path):
    deadline = time.monotonic() + 120
    while time.monotonic() < deadline:
        result = subprocess.run(['curl', '-fsS', '--noproxy', '*', '--max-time', '5', '--resolve',
                                 domain + ':443:127.0.0.1', f'https://{domain}{panel_path}/__health'],
                                 capture_output=True, timeout=8)
        if not result.returncode and result.stdout == b'OK':
            return
        time.sleep(2)
    raise ValueError('Новый домен не прошёл проверку HTTPS. Проверьте DNS и журнал Caddy.')


def normalize_domain(domain):
    domain = domain.strip().lower().removesuffix('.')
    if not DOMAIN_RE.fullmatch(domain) or re.fullmatch(r'[0-9.]+', domain):
        raise ValueError('Укажите домен без https://, порта и пути.')
    return domain


def staging_site(original, domain, panel_path):
    return original.rstrip() + f'''

{domain} {{
    tls {{
        issuer acme {{
            disable_http_challenge
        }}
    }}
    handle {panel_path}/__health {{
        reverse_proxy 127.0.0.1:8090
    }}
    handle {{
        respond 503
    }}
}}
'''


def validate_caddy(text):
    fd, draft = tempfile.mkstemp(prefix='.wpp-domain-', dir=CADDY.parent)
    try:
        with os.fdopen(fd, 'w', encoding='utf-8') as stream:
            stream.write(text)
        command('caddy', 'validate', '--config', draft, '--adapter', 'caddyfile')
    finally:
        Path(draft).unlink(missing_ok=True)


def attach_domain(domain, report=lambda message: None):
    import fcntl
    if os.geteuid() != 0:
        raise ValueError('Запустите команду от root.')
    domain = normalize_domain(domain)
    with (open('/run/lock/web-panel-proxy.lock', 'a', encoding='ascii') as lock,
          open('/etc/web-proxy-panel/manager.lock', 'a', encoding='ascii') as manager_lock):
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        fcntl.flock(manager_lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        before = {path: path.read_bytes() for path in (CADDY, HOST_UNIT, PANEL_UNIT, RELAY_CONFIG)}
        revised, panel_path = migrate_configs({path: data.decode('utf-8') for path, data in before.items()}, domain)
        current_ip = read_env(before[HOST_UNIT].decode('utf-8'), 'TPROXY_HOSTNAME')
        try:
            addresses = {entry[4][0] for entry in socket.getaddrinfo(domain, 443, socket.AF_INET, socket.SOCK_STREAM)}
        except socket.gaierror as error:
            raise ValueError('A-запись ещё не найдена. Укажите адрес VPS ' + current_ip) from error
        if addresses != {current_ip}:
            raise ValueError('A-запись домена должна указывать напрямую на ' + current_ip)
        stage = staging_site(before[CADDY].decode('utf-8'), domain, panel_path)
        validate_caddy(revised[CADDY])
        validate_caddy(stage)
        changed = []
        try:
            report('Выпускаем HTTPS-сертификат. Панель пока доступна по IP.')
            atomic(CADDY, stage.encode())
            changed.append(CADDY)
            command('systemctl', 'restart', 'caddy.service')
            wait_https(domain, panel_path)
            report('Сертификат готов. Переключаем панель на домен…')
            atomic(CADDY, revised[CADDY].encode())
            for path in (HOST_UNIT, PANEL_UNIT, RELAY_CONFIG):
                atomic(path, revised[path].encode())
                changed.append(path)
            command('systemctl', 'daemon-reload')
            command('systemctl', 'restart', 'caddy.service', 'tproxy-server.service', 'tproxy-panel.service')
            command('/usr/local/sbin/web-panel-proxy-sync-tls')
            wait_https(domain, panel_path)
        except BaseException:
            for path in changed:
                atomic(path, before[path])
            if len(changed) > 1:
                command('systemctl', 'daemon-reload')
                command('systemctl', 'restart', 'caddy.service', 'tproxy-server.service', 'tproxy-panel.service')
                command('/usr/local/sbin/web-panel-proxy-sync-tls')
            elif changed:
                command('systemctl', 'restart', 'caddy.service')
            raise
        print(f'Новый адрес панели: https://{domain}{panel_path}/login')
        try:
            command('systemctl', 'enable', '--now', 'web-panel-proxy-cascade-monitor.timer')
        except (OSError, subprocess.SubprocessError) as error:
            print(f'Мониторинг каскада не запустился: {error}', file=sys.stderr)


if __name__ == '__main__':
    try:
        operation, value = sys.argv[1:]
        if operation == 'is-ip':
            raise SystemExit(0 if is_ip(value) else 1)
        if operation == 'attach-domain':
            attach_domain(value)
        else:
            raise ValueError('Неизвестная операция.')
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        raise SystemExit(f'ERROR: {error}') from None
