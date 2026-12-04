"""Secure WPP node registry, API authentication and federation client."""
import base64
import hmac
import ipaddress
import json
import os
import re
import secrets
import socket
import tempfile
import urllib.error
import urllib.parse
import urllib.request

API_PREFIX = '/wpp-api/v1'
CONNECTION_TOKEN_PREFIX = 'wppnode1_'
MAX_NODES = 16
MAX_RESPONSE = 1024 * 1024

COUNTRY_NAMES = {
    'FI': 'Финляндия', 'DE': 'Германия', 'NL': 'Нидерланды', 'FR': 'Франция',
    'GB': 'Великобритания', 'US': 'США', 'CA': 'Канада', 'SE': 'Швеция',
    'NO': 'Норвегия', 'DK': 'Дания', 'PL': 'Польша', 'CZ': 'Чехия',
    'AT': 'Австрия', 'CH': 'Швейцария', 'ES': 'Испания', 'IT': 'Италия',
    'RO': 'Румыния', 'BG': 'Болгария', 'TR': 'Турция', 'KZ': 'Казахстан',
    'RU': 'Россия', 'UA': 'Украина', 'JP': 'Япония', 'SG': 'Сингапур',
    'HK': 'Гонконг', 'AE': 'ОАЭ', 'LT': 'Литва', 'LV': 'Латвия',
    'EE': 'Эстония', 'IS': 'Исландия', 'IE': 'Ирландия', 'BE': 'Бельгия',
}

CITY_NAMES = {
    'Helsinki': 'Хельсинки', 'Frankfurt am Main': 'Франкфурт',
    'Frankfurt': 'Франкфурт', 'Amsterdam': 'Амстердам', 'Stockholm': 'Стокгольм',
    'Warsaw': 'Варшава', 'Paris': 'Париж', 'London': 'Лондон',
    'Vienna': 'Вена', 'Prague': 'Прага', 'Bucharest': 'Бухарест',
    'Tallinn': 'Таллин', 'Riga': 'Рига', 'Vilnius': 'Вильнюс',
    'New York': 'Нью-Йорк', 'Los Angeles': 'Лос-Анджелес',
}


class NodeError(ValueError):
    pass


def atomic_json(path, value):
    directory = os.path.dirname(path)
    os.makedirs(directory, mode=0o700, exist_ok=True)
    fd, temporary = tempfile.mkstemp(prefix='.wpp-nodes-', dir=directory)
    try:
        with os.fdopen(fd, 'w', encoding='utf-8') as stream:
            json.dump(value, stream, ensure_ascii=True, indent=2)
            stream.flush()
            os.fsync(stream.fileno())
        os.chmod(temporary, 0o600)
        os.replace(temporary, path)
    finally:
        try:
            os.unlink(temporary)
        except FileNotFoundError:
            pass


def ensure_api_key(path):
    try:
        with open(path, encoding='ascii') as stream:
            value = stream.read().strip()
    except FileNotFoundError:
        value = ''
    if not re.fullmatch(r'[A-Za-z0-9_-]{43}', value):
        value = secrets.token_urlsafe(32)
        directory = os.path.dirname(path)
        os.makedirs(directory, mode=0o700, exist_ok=True)
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, 'w', encoding='ascii') as stream:
            stream.write(value + '\n')
        os.chmod(path, 0o600)
    return value


def make_connection_token(domain, key):
    domain = str(domain or '').strip().lower()
    url = normalize_url(domain if '://' in domain else 'https://' + domain)
    if not re.fullmatch(r'[A-Za-z0-9_-]{43}', str(key or '')):
        raise NodeError('Некорректный ключ API ноды.')
    packed = json.dumps({'url': url, 'key': key}, ensure_ascii=True,
                        separators=(',', ':')).encode('utf-8')
    return CONNECTION_TOKEN_PREFIX + base64.urlsafe_b64encode(packed).decode('ascii').rstrip('=')


def parse_connection_token(value):
    value = str(value or '').strip()
    if not value.startswith(CONNECTION_TOKEN_PREFIX):
        raise NodeError('Вставьте полный Node API token из устанавливаемой ноды.')
    encoded = value[len(CONNECTION_TOKEN_PREFIX):]
    if not re.fullmatch(r'[A-Za-z0-9_-]{32,512}', encoded):
        raise NodeError('Некорректный Node API token.')
    try:
        raw = base64.urlsafe_b64decode(encoded + '=' * (-len(encoded) % 4))
        data = json.loads(raw.decode('utf-8'))
    except (ValueError, UnicodeError, json.JSONDecodeError) as exc:
        raise NodeError('Некорректный Node API token.') from exc
    if not isinstance(data, dict) or not re.fullmatch(r'[A-Za-z0-9_-]{43}', str(data.get('key', ''))):
        raise NodeError('Некорректный Node API token.')
    return {'url': normalize_url(data.get('url')), 'token': str(data['key'])}


def bearer_valid(header, key):
    prefix = 'Bearer '
    if not isinstance(header, str) or not header.startswith(prefix):
        return False
    candidate = header[len(prefix):].strip()
    if candidate.startswith(CONNECTION_TOKEN_PREFIX):
        try:
            candidate = parse_connection_token(candidate)['token']
        except NodeError:
            return False
    return hmac.compare_digest(candidate, key)


def clean_text(value, label, maximum=80):
    value = str(value or '').strip()
    if not value or len(value) > maximum or any(ord(char) < 32 for char in value):
        raise NodeError('%s: от 1 до %d символов.' % (label, maximum))
    return value


def flag(code):
    code = str(code or '').strip().upper()
    if not re.fullmatch(r'[A-Z]{2}', code):
        raise NodeError('Код страны должен состоять из двух латинских букв, например DE.')
    return ''.join(chr(127397 + ord(char)) for char in code)


def location(value):
    value = value if isinstance(value, dict) else {}
    code = str(value.get('country_code', 'UN')).upper()
    if code == 'UN':
        country = 'Сервер'
    else:
        flag(code)
        country = clean_text(value.get('country_name') or COUNTRY_NAMES.get(code) or code, 'Страна')
    result = {'country_code': code, 'country_name': country, 'name': country}
    alias = node_alias(value.get('alias'))
    if alias:
        result['alias'] = alias
    return result


def node_alias(value):
    value = str(value or '').strip()
    return clean_text(value, 'Название ноды', maximum=40) if value else ''


def location_prefix(value):
    value = location(value)
    icon = '🌐' if value['country_code'] == 'UN' else flag(value['country_code'])
    return icon + ' ' + value['country_name']


def node_label(value):
    current = location(value)
    prefix = location_prefix(current)
    alias = current.get('alias')
    return prefix + ' · ' + alias if alias and alias != current['country_name'] else prefix


def node_connection_label(node, connection_name):
    label = node_label(node)
    if str(node.get('alias', '')).strip().casefold() == connection_name.strip().casefold():
        return label
    return label + ' · ' + connection_name


def relabel_node_link(node, link, protocol):
    """Set the visible name without rewriting the remote key or transport."""
    title = {'vless': 'VLESS', 'hysteria': 'Hysteria2'}.get(protocol)
    if not node.get('alias') or not title:
        return link
    # The fragment is a client-side label, while everything before it belongs
    # to the remote endpoint and must be kept byte-for-byte.
    return link.split('#', 1)[0] + '#' + urllib.parse.quote(node_connection_label(node, title), safe='')


def load_location(path):
    try:
        with open(path, encoding='utf-8') as stream:
            return location(json.load(stream))
    except (FileNotFoundError, ValueError, TypeError, json.JSONDecodeError):
        return location({})


def save_location(path, value):
    value = location(value)
    atomic_json(path, value)
    return value


def _location_json(url, timeout):
    request = urllib.request.Request(
        url,
        headers={'Accept': 'application/json', 'User-Agent': 'WEB-PANEL-PROXY/2.4'},
    )
    with urllib.request.urlopen(request, timeout=timeout) as response:
        payload = response.read(65537)
    if len(payload) > 65536:
        raise ValueError('Location response is too large')
    value = json.loads(payload.decode('utf-8'))
    if not isinstance(value, dict):
        raise ValueError('Location response is not an object')
    return value


def _country_code(value):
    code = str(value or '').strip().upper()
    return code if re.fullmatch(r'[A-Z]{2}', code) else ''


def _optional_location_text(value):
    value = str(value or '').strip()
    if not value or len(value) > 80 or any(ord(char) < 32 for char in value):
        return ''
    return value


def detect_location(current=None, timeout=8):
    """Resolve location from the public IPv4 without trusting one GeoIP database."""
    fallback = location(current or {})

    # api.ipify.org is IPv4-only.  Previously ipapi.co/json could observe IPv6
    # or a provider proxy and one erroneous GeoIP answer became authoritative.
    try:
        public = _location_json('https://api.ipify.org?format=json', timeout)
        address = ipaddress.ip_address(str(public.get('ip', '')).strip())
        if address.version != 4 or not address.is_global:
            return fallback
    except (OSError, ValueError, TypeError, json.JSONDecodeError, urllib.error.URLError):
        return fallback

    ip = str(address)
    registry_code = ''
    try:
        registry = _location_json('https://rdap.org/ip/' + ip, timeout)
        registry_code = _country_code(registry.get('country'))
    except (OSError, ValueError, TypeError, json.JSONDecodeError, urllib.error.URLError):
        pass

    candidates = []
    lookups = (
        ('https://ipapi.co/' + ip + '/json/', 'country_code', 'country_name'),
        ('https://ipwho.is/' + ip, 'country_code', 'country'),
    )
    for url, code_key, name_key in lookups:
        try:
            data = _location_json(url, timeout)
            if data.get('success') is False or data.get('error') is True:
                continue
            code = _country_code(data.get(code_key) or data.get('country'))
            if code:
                candidates.append((code, _optional_location_text(data.get(name_key))))
        except (OSError, ValueError, TypeError, json.JSONDecodeError, urllib.error.URLError):
            continue

    counts = {}
    for code, _country in candidates:
        counts[code] = counts.get(code, 0) + 1

    # Two agreeing GeoIP providers are accepted.  With only one answer, the
    # network registry must confirm it.  A 429/error can therefore never turn
    # a single stale GeoIP result into a wrong country.
    code = ''
    if registry_code:
        if not candidates or any(item[0] == registry_code for item in candidates):
            code = registry_code
        else:
            # Registration and GeoIP disagree: keeping the administrator's
            # current value is safer than displaying a confidently wrong flag.
            return fallback
    else:
        code = next((item for item, count in counts.items() if count >= 2), '')
    if not code:
        return fallback

    matching = [item for item in candidates if item[0] == code]
    country = COUNTRY_NAMES.get(code) or next((item[1] for item in matching if item[1]), 'Страна')
    return location({'country_code': code, 'country_name': country, 'alias': fallback.get('alias')})


def load_nodes(path):
    try:
        with open(path, encoding='utf-8') as stream:
            value = json.load(stream)
    except FileNotFoundError:
        return []
    if not isinstance(value, list):
        raise NodeError('Реестр нод повреждён.')
    return value


def save_nodes(path, nodes):
    atomic_json(path, nodes)


def public_node(node):
    return {key: value for key, value in node.items() if key != 'token'}


def rename_node(path, node_id, name):
    alias = node_alias(name)
    nodes = load_nodes(path)
    node = next((item for item in nodes if item.get('id') == node_id), None)
    if node is None:
        raise NodeError('Нода не найдена.')
    if alias:
        node['alias'] = alias
    else:
        node.pop('alias', None)
    save_nodes(path, nodes)


def normalize_url(value):
    try:
        parsed = urllib.parse.urlsplit(str(value or '').strip())
    except ValueError as exc:
        raise NodeError('Некорректный URL ноды.') from exc
    if (parsed.scheme != 'https' or not parsed.hostname or parsed.username or parsed.password or
            parsed.query or parsed.fragment or parsed.path not in ('', '/')):
        raise NodeError('URL ноды должен иметь вид https://node.example.com без пути, логина и параметров.')
    hostname = parsed.hostname.lower()
    if (len(hostname) > 253 or hostname.endswith('.') or
            any(not re.fullmatch(r'[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?', part)
                for part in hostname.split('.'))):
        raise NodeError('Укажите корректное публичное доменное имя ноды.')
    try:
        ipaddress.ip_address(parsed.hostname)
    except ValueError:
        pass
    else:
        raise NodeError('Для ноды используйте доменное имя с действующим HTTPS-сертификатом.')
    if '.' not in parsed.hostname or parsed.hostname.lower() == 'localhost':
        raise NodeError('Укажите публичное доменное имя ноды.')
    try:
        port = parsed.port
    except ValueError as exc:
        raise NodeError('Некорректный HTTPS-порт ноды.') from exc
    if port not in (None, 443):
        raise NodeError('API ноды доступен только через стандартный HTTPS-порт 443.')
    return 'https://' + hostname


def resolve_public(hostname):
    try:
        addresses = {item[4][0] for item in socket.getaddrinfo(hostname, 443, type=socket.SOCK_STREAM)}
    except OSError as exc:
        raise NodeError('Не удалось определить IP-адрес ноды.') from exc
    if not addresses or any(not ipaddress.ip_address(value).is_global for value in addresses):
        raise NodeError('Домен ноды должен указывать только на публичные IP-адреса.')


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, request, file_pointer, code, message, headers, new_url):
        return None


def request(node, method, path, payload=None, timeout=8):
    base = normalize_url(node.get('url'))
    parsed = urllib.parse.urlsplit(base)
    resolve_public(parsed.hostname)
    body = None if payload is None else json.dumps(payload, ensure_ascii=True).encode()
    req = urllib.request.Request(base + path, data=body, method=method,
        headers={'Authorization': 'Bearer ' + str(node.get('token', '')), 'Accept': 'application/json',
                 'Content-Type': 'application/json', 'User-Agent': 'WPP-Controller/2.2'})
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())
    try:
        with opener.open(req, timeout=timeout) as response:
            raw = response.read(MAX_RESPONSE + 1)
            if len(raw) > MAX_RESPONSE:
                raise NodeError('Ответ ноды слишком большой.')
            value = json.loads(raw.decode('utf-8'))
    except (urllib.error.URLError, urllib.error.HTTPError, TimeoutError, json.JSONDecodeError) as exc:
        raise NodeError('Нода не отвечает или отклонила API-токен.') from exc
    if not isinstance(value, dict) or not value.get('ok'):
        raise NodeError(str(value.get('message', 'Некорректный ответ ноды.')) if isinstance(value, dict) else 'Некорректный ответ ноды.')
    return value


def verified_node_metadata(candidate):
    status = request(candidate, 'GET', API_PREFIX + '/status')
    reported_url = normalize_url('https://' + str(status.get('domain', '')).strip().lower())
    if reported_url != candidate['url']:
        raise NodeError('Домен в токене не совпадает с доменом, который сообщила нода.')
    capabilities = status.get('capabilities')
    return {**location(status.get('location')), 'version': str(status.get('version', ''))[:32],
            'capabilities': [value for value in (capabilities if isinstance(capabilities, list) else [])
                             if isinstance(value, str) and len(value) < 64]}


def add_node(path, request_data):
    alias = node_alias(request_data.get('alias'))
    nodes = load_nodes(path)
    bundled = str(request_data.get('connection_token', '')).strip()
    if bundled:
        details = parse_connection_token(bundled)
        url, token = details['url'], details['token']
    else:
        # Backward compatibility for controllers configured before bundled tokens.
        url = normalize_url(request_data.get('url'))
        token = str(request_data.get('token', '')).strip()
    if not re.fullmatch(r'[A-Za-z0-9_-]{43}', token):
        raise NodeError('Некорректный API-токен ноды.')
    if any(node.get('url') == url for node in nodes):
        raise NodeError('Эта нода уже добавлена. Откройте её карточку и выберите «Обновить токен».')
    if len(nodes) >= MAX_NODES:
        raise NodeError('Достигнут лимит из %d нод.' % MAX_NODES)
    candidate = {'url': url, 'token': token}
    node = {'id': secrets.token_hex(8), **candidate, **verified_node_metadata(candidate), 'enabled': True}
    if alias:
        node['alias'] = alias
    nodes.append(node)
    save_nodes(path, nodes)
    return public_node(node)


def replace_node_token(path, node_id, connection_token):
    nodes = load_nodes(path)
    node = next((item for item in nodes if item.get('id') == node_id), None)
    if node is None:
        raise NodeError('Нода не найдена.')
    candidate = parse_connection_token(connection_token)
    if candidate['url'] != node['url']:
        raise NodeError('Новый токен должен быть выдан для домена этой ноды.')
    metadata = verified_node_metadata(candidate)
    metadata.pop('alias', None)
    node.update(metadata, token=candidate['token'])
    save_nodes(path, nodes)
    return public_node(node)


def sync_profile(node, external_id, name, protocols):
    if not re.fullmatch(r'[a-f0-9]{32,64}', external_id):
        raise NodeError('Некорректный идентификатор федеративного профиля.')
    return request(node, 'POST', API_PREFIX + '/federation/sync', {
        'external_id': external_id, 'name': clean_text(name, 'Имя профиля'),
        'protocols': list(protocols),
    }, timeout=20)


def delete_profile(node, external_id):
    if not re.fullmatch(r'[a-f0-9]{32,64}', external_id):
        raise NodeError('Некорректный идентификатор федеративного профиля.')
    return request(node, 'POST', API_PREFIX + '/federation/delete', {'external_id': external_id}, timeout=20)


def purge_profiles(node):
    """Remove profiles issued through the federation API on one managed node."""
    return request(node, 'POST', API_PREFIX + '/federation/purge', {}, timeout=30)
