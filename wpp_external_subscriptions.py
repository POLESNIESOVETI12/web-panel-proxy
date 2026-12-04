"""Merge trusted third-party URI lists into a client's existing subscription."""
import base64
import concurrent.futures
import ipaddress
import re
import socket
import subprocess
import threading
import time
from collections import OrderedDict
from urllib.parse import urlsplit

LINK_SCHEMES = frozenset(('vless', 'vmess', 'trojan', 'ss', 'hysteria2', 'hy2', 'socks', 'socks5'))
MAX_URI = 2048
MAX_LINKS = 8
MAX_FEEDS = 3
MAX_RESULT_LINKS = 64
MAX_BYTES = 192 * 1024
REFRESH_SECONDS = 300
RETRY_SECONDS = 45
STALE_SECONDS = 3600


class ExternalError(ValueError):
    pass


def _split(value):
    if not isinstance(value, str) or not value or len(value.encode('utf-8')) > MAX_URI or any(
            ch.isspace() or ord(ch) < 32 or ord(ch) == 127 for ch in value):
        raise ExternalError('Каждая ссылка должна занимать одну строку и не превышать 2048 байт.')
    try:
        return urlsplit(value)
    except ValueError:
        raise ExternalError('Некорректный адрес ссылки.') from None


def clean_link(value):
    parts = _split(value)
    if parts.scheme not in LINK_SCHEMES or not parts.netloc or not re.match(r'^[a-z][a-z0-9]+://', value):
        raise ExternalError('Поддерживаются ссылки VLESS, VMess, Trojan, Shadowsocks, Hysteria2 и SOCKS.')
    # VMess and some Shadowsocks formats use a base64 payload in the authority.
    if parts.scheme not in ('vmess', 'ss'):
        try:
            if not parts.hostname or not parts.port or (parts.scheme not in ('socks', 'socks5') and not parts.username):
                raise ValueError()
        except ValueError:
            raise ExternalError('В ссылке подключения нужен сервер, порт и данные доступа.') from None
    return value


def _public(address):
    if address.version == 6 and (address.ipv4_mapped or address.sixtofour or address.teredo or address.is_site_local):
        return False
    return address.is_global and not (address.is_multicast or address.is_reserved or address.is_loopback)


def feed_target(value, own_host=''):
    parts = _split(value)
    if not value.isascii() or any(ch in value for ch in ('"', '\\', '#')) or not value.startswith('https://'):
        raise ExternalError('Введите прямую HTTPS-ссылку на внешнюю подписку.')
    try:
        port = parts.port if parts.port is not None else 443
    except ValueError:
        raise ExternalError('Некорректный порт внешней подписки.') from None
    host = parts.hostname or ''
    authority = host if parts.port is None else f'{host}:{port}'
    if (parts.netloc.lower() != authority or host == own_host.lower().rstrip('.')
            or not (port == 443 or 1024 <= port <= 65535)):
        raise ExternalError('Укажите внешний HTTPS-сервер без логина в адресе.')
    # Require a public DNS name or an unambiguous public IPv4 literal.
    try:
        literal = ipaddress.ip_address(host)
    except ValueError:
        labels = host.split('.')
        if (len(host) > 253 or len(labels) < 2 or not re.fullmatch(r'[a-z][a-z0-9-]*', labels[-1])
                or any(not re.fullmatch(r'[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?', label) for label in labels)):
            raise ExternalError('Укажите публичное DNS-имя источника.') from None
    else:
        if literal.version != 4 or not _public(literal) or host != str(literal):
            raise ExternalError('Укажите публичное DNS-имя или публичный IPv4 источника.')
    return host, port


def clean_entries(links, feeds, own_host=''):
    result = []
    for values, maximum, validator in (
            (links, MAX_LINKS, clean_link), (feeds, MAX_FEEDS, lambda url: feed_target(url, own_host))):
        if not isinstance(values, list) or len(values) > maximum:
            raise ExternalError(f'Допускается до {MAX_LINKS} ссылок и {MAX_FEEDS} внешних подписок.')
        for value in values:
            validator(value)
        result.append(list(dict.fromkeys(values)))
    return tuple(result)


def form_request(form, own_host):
    if form.get('external_present') != '1':
        return {}
    def entries(name):
        return [line.strip() for line in form.get(name, '').splitlines() if line.strip()]
    links, feeds = clean_entries(entries('external_links'), entries('external_feeds'), own_host)
    return {'external_links': links, 'external_feeds': feeds}


def configured(subscription):
    return bool(subscription.get('external_links') or subscription.get('external_feeds'))


def parse_feed(body):
    def scan(raw):
        result = {}
        for line in raw.decode('utf-8-sig').splitlines():
            try:
                result[clean_link(line.strip())] = None
            except ExternalError:
                continue
            if len(result) >= MAX_RESULT_LINKS:
                break
        return list(result)

    if len(body) > MAX_BYTES:
        return []
    try:
        links = scan(body)
        if links:
            return links
        encoded = b''.join(body.split())
        decoded = base64.b64decode(encoded + b'=' * (-len(encoded) % 4), altchars=b'-_', validate=True)
        return scan(decoded)
    except ValueError:
        return []


def fetch_feed(url, own_host=''):
    host, port = feed_target(url, own_host)
    addresses = list(dict.fromkeys(ipaddress.ip_address(info[4][0]) for info in
                                   socket.getaddrinfo(host, port, type=socket.SOCK_STREAM)))
    if not addresses or any(not _public(address) for address in addresses):
        raise ExternalError('Источник должен разрешаться только в публичные адреса.')
    pinned = ','.join(str(addr) if addr.version == 4 else f'[{addr}]' for addr in addresses[:8])
    # URL tokens are passed on stdin. No user curl config, redirects or proxy.
    process = subprocess.run(
        ['curl', '-q', '--silent', '--globoff', '--noproxy', '*', '--proto', '=https',
         '--connect-timeout', '2', '--max-time', '4', '--max-filesize', str(MAX_BYTES),
         '--limit-rate', '128k', '--resolve', f'{host}:{port}:{pinned}',
         '--user-agent', 'WPP-Subscription/1.0', '--header', 'Accept: text/plain, */*;q=0.1',
         '--write-out', '\n%{http_code}', '--config', '-'],
        input=f'url = "{url}"\n'.encode('ascii'), stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
        timeout=5, check=False,
    )
    body, _, status = process.stdout.rpartition(b'\n')
    if process.returncode or status != b'200':
        raise ExternalError('Внешняя подписка недоступна.')
    links = parse_feed(body)
    if not links:
        raise ExternalError('В подписке нет ссылок поддерживаемых протоколов.')
    return links


class FeedCache:
    """Bound remote work independently of the panel's subscription request slots."""

    def __init__(self):
        self.lock = threading.Lock()
        self.pool = concurrent.futures.ThreadPoolExecutor(max_workers=3, thread_name_prefix='wpp-feed')
        self.pending = {}
        self.cache = OrderedDict()

    def _refresh(self, key):
        try:
            links = fetch_feed(*key)
        except (ValueError, OSError, subprocess.SubprocessError):
            links = None
        with self.lock:
            now = time.monotonic()
            previous, fetched, _ = self.cache.pop(key, ([], 0, 0))
            self.cache[key] = ((links, now, now + REFRESH_SECONDS) if links
                               else (previous, fetched, now + RETRY_SECONDS))
            if len(self.cache) > 192:
                self.cache.popitem(last=False)
            self.pending.pop(key, None)

    def get(self, feeds, own_host):
        keys = [(url, own_host) for url in feeds[:MAX_FEEDS]]
        cold = []
        for key in keys:
            with self.lock:
                now = time.monotonic()
                links, fetched, refresh = self.cache.get(key, ([], 0, 0))
                current = self.pending.get(key)
                if current is None and now >= refresh and len(self.pending) < 3:
                    current = self.pool.submit(self._refresh, key)
                    self.pending[key] = current
                if current and (not links or now - fetched > STALE_SECONDS):
                    cold.append(current)
        if cold:
            concurrent.futures.wait(cold, timeout=3)
        with self.lock:
            now = time.monotonic()
            return [link for key in keys for links, fetched, _ in [self.cache.get(key, ([], 0, 0))]
                    if now - fetched <= STALE_SECONDS for link in links]


FEED_CACHE = FeedCache()


def combined_links(subscription, own_host):
    links = []
    for value in subscription.get('external_links', [])[:MAX_LINKS]:
        try:
            links.append(clean_link(value))
        except ExternalError:
            continue
    links.extend(FEED_CACHE.get(subscription.get('external_feeds', []), own_host))
    return list(dict.fromkeys(links))[:MAX_RESULT_LINKS]
