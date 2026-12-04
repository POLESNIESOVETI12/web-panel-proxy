"""Local subscription/device registry. HWID is client-supplied, not attested hardware."""
import copy
import hashlib
import re
import secrets
import time
import uuid
import wpp_access
import wpp_external_subscriptions as external

PREFIX = '/wpp-sub/'
CUSTOM_ID_PATTERN = r'[A-Za-z0-9][A-Za-z0-9_\-]{0,63}'
TOKEN_PATTERN = r'[a-f0-9]{64}'
MAX_ACCOUNTS = 64
MAX_PROFILES = 256
IMPORT_PROTOCOLS = ('vless', 'hysteria')
MANUAL_PROTOCOLS = ('web', 'mtproto', 'awg20', 'awg31', 'naive', 'mieru')
SUBSCRIPTION_PROTOCOLS = IMPORT_PROTOCOLS + MANUAL_PROTOCOLS
CREDENTIAL_LABELS = {'vless': 'UUID', 'hysteria': 'Hysteria Auth', 'naive': 'Пароль',
                     'mieru': 'Пароль', 'mtproto': 'Секрет MTProto'}
ROTATABLE_PROTOCOLS = tuple(CREDENTIAL_LABELS)
PROTOCOL_NAMES = {'vless': 'VLESS XHTTP', 'hysteria': 'Hysteria2', 'web': 'WEB Proxy',
                  'mtproto': 'MTProto', 'awg20': 'AWG 2.0', 'awg31': 'AWG 3.1',
                  'naive': 'NaiveProxy', 'mieru': 'Mieru'}


class SubscriptionError(ValueError):
    def __init__(self, message, status=400, code='invalid'):
        super().__init__(message)
        self.status, self.code = status, code


def public_url(domain, sub):
    custom = sub.get('custom_id', '')
    segment = custom + '/' if isinstance(custom,str) and re.fullmatch(CUSTOM_ID_PATTERN,custom) else ''
    return 'https://' + domain + PREFIX + segment + sub['token']


def public_locator(value):
    custom, separator, token = value.rpartition('/')
    if not re.fullmatch(TOKEN_PATTERN,token) or (separator and not re.fullmatch(CUSTOM_ID_PATTERN,custom)):
        return None
    return token, custom


def active_public_subscription(rows, token, custom=''):
    return next((sub for sub in rows if sub.get('enabled') and
                 secrets.compare_digest(str(sub.get('token','')),token) and
                 (not custom or str(sub.get('custom_id','')).casefold()==custom.casefold())),None)


def set_custom_id(data, sub, value):
    if not isinstance(value,str):
        raise SubscriptionError('Некорректный ID подписки.')
    value=value.strip()
    if not value:
        sub.pop('custom_id',None)
        return
    if not re.fullmatch(CUSTOM_ID_PATTERN,value):
        raise SubscriptionError('ID подписки — до 64 символов: латиница, цифры, дефис и подчёркивание. Начните с буквы или цифры.')
    if any(other['id']!=sub['id'] and str(other.get('custom_id','')).casefold()==value.casefold()
           for other in accounts(data)):
        raise SubscriptionError('Этот ID подписки уже используется.')
    sub['custom_id']=value


def accounts(data):
    value = data.setdefault('subscriptions', [])
    if not isinstance(value, list):
        raise SubscriptionError('Повреждён реестр подписок.', 503, 'storage')
    return value


def find_account(data, sid):
    value = next((s for s in accounts(data) if s['id'] == sid), None)
    if value is None:
        raise SubscriptionError('Подписка не найдена.', 404, 'not_found')
    return value


def clean_name(value, maximum=80):
    value = str(value).strip()
    if not value or len(value) > maximum or any(ord(c) < 32 for c in value):
        raise SubscriptionError('Укажите имя длиной от 1 до %d символов.' % maximum)
    return value


def clean_email(value):
    value = str(value).strip()
    if value and (len(value) > 254 or not re.fullmatch(r'[^@\s\x00-\x1f]+@[^@\s\x00-\x1f]+', value)):
        raise SubscriptionError('Укажите корректный Email или оставьте поле пустым.')
    return value


def limits(value):
    try:
        number = int(value)
    except (ValueError, TypeError):
        raise SubscriptionError('Лимит должен быть целым числом от 0 до 20.')
    if not 0 <= number <= 20:
        raise SubscriptionError('Лимит должен быть от 0 до 20; 0 — без HWID-привязки.')
    return number


def protocols(value):
    supported = ('vless', 'hysteria')
    if not isinstance(value, list) or not value or any(p not in supported for p in value):
        raise SubscriptionError('Выберите хотя бы один поддерживаемый протокол.')
    return list(dict.fromkeys(value))


def connection_specs(value, fallback_protocols=None, allow_empty=False):
    """Validate the inbound list stored on a client subscription."""
    if value is None:
        value=[{'id':('vless-direct' if p=='vless' else 'hysteria-primary'),
                'name':('VLESS XHTTP · напрямую' if p=='vless' else 'Hysteria2 · основной'),
                'protocol':p} for p in protocols(fallback_protocols or ['vless','hysteria'])]
    if value == [] and allow_empty:
        return []
    if not isinstance(value,list) or not value or len(value)>16:
        raise SubscriptionError('Выберите от 1 до 16 подключений клиента.')
    result=[]; seen=set()
    for raw in value:
        if not isinstance(raw,dict): raise SubscriptionError('Некорректное подключение клиента.')
        cid=str(raw.get('id',''))
        protocol=str(raw.get('protocol',''))
        if not re.fullmatch(r'[a-z0-9][a-z0-9_-]{2,63}',cid) or protocol not in SUBSCRIPTION_PROTOCOLS:
            raise SubscriptionError('Выбрано неподдерживаемое подключение подписки.')
        if cid in seen: continue
        seen.add(cid)
        item={'id':cid,'name':clean_name(raw.get('name','Подключение')),'protocol':protocol}
        if protocol=='vless' and isinstance(raw.get('cdn'),dict): item['cdn']=copy.deepcopy(raw['cdn'])
        result.append(item)
    if not result: raise SubscriptionError('Выберите хотя бы одно подключение.')
    return result


def normalize_account(sub):
    specs=connection_specs(sub.get('connections'),sub.get('protocols',['vless','hysteria']),external.configured(sub))
    sub['connections']=specs
    sub['protocols']=list(dict.fromkeys(item['protocol'] for item in specs))
    # Existing subscriptions gain seamless client-side failover without a
    # token/key rotation.  It can be disabled in the client editor.
    sub['failover_enabled']=bool(sub.get('failover_enabled',True))
    return sub


def prioritize_connections(specs, primary='', previous=()):
    """Keep the existing order of reserves; put the chosen connection first."""
    by_id = {item['id']: item for item in specs}
    if primary and (primary not in by_id or by_id[primary]['protocol'] not in IMPORT_PROTOCOLS):
        raise SubscriptionError('Основным подключением должно быть отмеченное VLESS или Hysteria2.')
    order = dict.fromkeys([primary, *(item['id'] for item in previous), *by_id])
    return [by_id[cid] for cid in order if cid in by_id]


def drop_profiles(data, sid, did=None):
    data['users'] = [u for u in data['users'] if not (
        u.get('subscription_id') == sid and (did is None or u.get('device_id') == did))]


def validate_selection(data, sub):
    specs = sub['connections']
    if sub['max_devices'] and not (external.configured(sub) or any(item['protocol'] in IMPORT_PROTOCOLS for item in specs)):
        raise SubscriptionError('Для HWID-привязки добавьте импортируемое подключение или укажите 0 устройств.')
    awg_ids = {item['id'] for item in specs if item['protocol'] in ('awg20', 'awg31')}
    if awg_ids and sub['max_devices'] > 1:
        raise SubscriptionError('AWG-подключение выдаёт один ключ. Укажите 0 или 1 устройство либо уберите AWG.')
    occupied = {u.get('connection_id') for u in data['users'] if u.get('subscription_id') != sub['id']}
    occupied.update(item.get('id') for other in accounts(data) if other['id'] != sub['id']
                    for item in other.get('connections', []) if isinstance(item, dict))
    if awg_ids & occupied:
        raise SubscriptionError('Это AWG-подключение уже используется. Создайте или скопируйте отдельное AWG-подключение.')


def initial_keys(data, sub, draft):
    """Validate credentials before allocating ports or changing services."""
    if not isinstance(draft, dict) or (draft and sub['max_devices']):
        raise SubscriptionError('Предварительные ключи доступны для подписки без HWID.')
    protocols_by_id = {item['id']: item['protocol'] for item in sub['connections']}
    occupied = set()
    for user in data['users']:
        values = user.get('device_secrets')
        for value in [user.get('secret'), *(values if isinstance(values,list) else [])]:
            value = str(value).lower()
            if user.get('protocol','web') in ('mtproto','web') and re.fullmatch(r'dd[0-9a-f]{32}',value):
                value = value[2:]
            occupied.add(value)
    for cid, value in draft.items():
        protocol = protocols_by_id.get(cid)
        pattern = (r'[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}' if protocol in IMPORT_PROTOCOLS
                   else r'[a-f0-9]{32}')
        if protocol not in ROTATABLE_PROTOCOLS or not isinstance(value, str) or not re.fullmatch(pattern, value):
            raise SubscriptionError('Некорректный ключ выбранного подключения.')
        if value in occupied:
            raise SubscriptionError('Ключ уже используется. Сгенерируйте новый.')
        occupied.add(value)
    return draft


def apply_key(profile, value):
    profile['secret'] = value
    if isinstance(profile.get('device_secrets'), list) and profile['device_secrets']:
        profile['device_secrets'][0] = value


def provision(data, sub, device, provision_manual=None, keys=None):
    normalize_account(sub)
    for connection in sub['connections']:
        protocol=connection['protocol']; connection_id=connection['id']
        if any(u.get('subscription_id') == sub['id'] and u.get('device_id') == device['id']
               and u.get('connection_id') == connection_id for u in data['users']):
            continue
        if sum(bool(u.get('subscription_id')) for u in data['users']) >= MAX_PROFILES:
            raise SubscriptionError('Достигнут общий лимит профилей подписок.', 503, 'capacity')
        uid = secrets.token_hex(8)
        sub.setdefault('profile_ids', []).append(uid)
        profile = {
            'id': uid, 'name': sub['name'] + ' / ' + device['name'],
            'protocol': protocol, 'enabled': sub['enabled'],
            'connection_id': connection_id,
            'subscription_id': sub['id'], 'device_id': device['id'],
            'created_at': int(time.time()),
        }
        if protocol in IMPORT_PROTOCOLS:
            profile.update(secret=str(uuid.uuid4()), backend_port=443 if protocol == 'vless' else 8443)
        elif provision_manual is None:
            raise SubscriptionError('Не удалось подготовить отдельный ключ.', 503, 'backend')
        else:
            profile.update(provision_manual(data, profile))
        if keys and connection_id in keys:
            apply_key(profile,keys[connection_id])
        if protocol=='vless' and isinstance(connection.get('cdn'),dict):
            profile['cdn']=copy.deepcopy(connection['cdn'])
        data['users'].append(profile)


def set_external(sub, request):
    if 'external_links' not in request and 'external_feeds' not in request:
        return
    links, feeds = external.clean_entries(request.get('external_links', sub.get('external_links', [])),
                                         request.get('external_feeds', sub.get('external_feeds', [])))
    for key, values in (('external_links', links), ('external_feeds', feeds)):
        if values:
            sub[key] = values
        else:
            sub.pop(key, None)


def mutate(data, request, traffic=None, provision_manual=None):
    """Pure state transition. Caller serializes and commits config + data atomically."""
    data = copy.deepcopy(data)
    operation = request.get('operation')
    before_update = None
    if operation == 'create':
        if len(accounts(data)) >= MAX_ACCOUNTS:
            raise SubscriptionError('Достигнут лимит подписок.')
        sources={}
        set_external(sources,request)
        specs=connection_specs(request.get('connections'),request.get('protocols'),external.configured(sources))
        token=request.get('initial_token') or secrets.token_hex(32)
        if not isinstance(token,str) or not re.fullmatch(TOKEN_PATTERN,token):
            raise SubscriptionError('Некорректный ID подписки.')
        if any(item.get('token')==token for item in accounts(data)):
            raise SubscriptionError('ID подписки уже используется. Сгенерируйте новый.')
        sub = {'id': secrets.token_hex(8), 'token': token,
               'name': clean_name(request.get('name', '')), 'enabled': True,
               'max_devices': limits(request.get('max_devices', 0)),
               'failover_enabled': bool(request.get('failover_enabled',True)),
               'connections':specs,
               'protocols':list(dict.fromkeys(item['protocol'] for item in specs)), 'devices': [],
               'created_at': int(time.time())}
        if request.get('email'):
            sub['email'] = clean_email(request['email'])
        sub.update(sources)
        set_custom_id(data,sub,request.get('custom_id',''))
        accounts(data).append(sub)
        validate_selection(data, sub)
    else:
        sub = find_account(data, request.get('id'))
        if operation == 'delete':
            drop_profiles(data, sub['id'])
            data['subscriptions'].remove(sub)
            return data, {'ok': True}
        if operation == 'update':
            before_update = copy.deepcopy(normalize_account(sub))
            limit = limits(request.get('max_devices', sub['max_devices']))
            active = [d for d in sub['devices'] if not d.get('revoked')]
            if bool(limit) != bool(sub['max_devices']):
                # Switching to/from a shared subscription must revoke the old keys.
                drop_profiles(data, sub['id'])
                sub['devices'] = []
            elif limit and len(active) > limit:
                raise SubscriptionError('Сначала отзовите лишние устройства, затем уменьшите лимит.')
            sub['name'] = clean_name(request.get('name', sub['name']))
            if 'email' in request:
                email = clean_email(request['email'])
                if email:
                    sub['email'] = email
                else:
                    sub.pop('email', None)
            sub['max_devices'] = limit
            if 'failover_enabled' in request:
                sub['failover_enabled'] = bool(request['failover_enabled'])
            set_external(sub,request)
            specs=connection_specs(request.get('connections',sub.get('connections')),
                                   request.get('protocols',sub.get('protocols')),external.configured(sub))
            specs=prioritize_connections(specs,request.get('primary_connection',''),before_update['connections'])
            sub['connections']=specs
            sub['protocols']=list(dict.fromkeys(item['protocol'] for item in specs))
            validate_selection(data, sub)
            if not wpp_access.counters_supported(sub['protocols']) and (
                    before_update.get('traffic_limit_bytes') or before_update.get('start_on_first_use')
                    or before_update.get('traffic_reset','never')!='never'):
                raise SubscriptionError('Сначала уберите лимит, сброс и старт по трафику, затем добавьте NaiveProxy или Mieru.')
            selected={item['id'] for item in specs}
            data['users'] = [u for u in data['users'] if u.get('subscription_id') != sub['id']
                             or u.get('connection_id') in selected]
            for device in sub['devices']:
                if not device.get('revoked'):
                    provision(data, sub, device, provision_manual)
            for user in data['users']:
                if user.get('subscription_id') == sub['id']:
                    device = next(d for d in sub['devices'] if d['id'] == user['device_id'])
                    user['name'] = sub['name'] + ' / ' + device['name']
        elif operation in ('toggle', 'set-enabled'):
            if operation == 'set-enabled' and not isinstance(request.get('enabled'), bool):
                raise SubscriptionError('Некорректное состояние доступа.')
            enabled=request['enabled'] if operation == 'set-enabled' else not sub['enabled']
            wpp_access.set_enabled(sub,enabled,wpp_access.totals(wpp_access.subscription_ids(data,sub),traffic or {}))
            for user in data['users']:
                if user.get('subscription_id') == sub['id']:
                    user['enabled'] = sub['enabled']
        elif operation == 'set-custom-id':
            set_custom_id(data,sub,request.get('custom_id',''))
        elif operation == 'rotate-key':
            profile = next((u for u in data['users'] if u.get('id') == request.get('profile_id')
                            and u.get('subscription_id') == sub['id']), None)
            if profile is None or profile.get('protocol') not in ROTATABLE_PROTOCOLS:
                raise SubscriptionError('Ключ клиента не найден или для него нет ротации.', 404, 'not_found')
            protocol=profile['protocol']
            value=(str(uuid.uuid4()) if protocol in IMPORT_PROTOCOLS else
                   secrets.token_hex(16) if protocol=='mtproto' else secrets.token_urlsafe(24))
            apply_key(profile,value)
        elif operation == 'rotate':
            sub['token'] = secrets.token_hex(32)
            sub['devices'] = []
            drop_profiles(data, sub['id'])
        elif operation in ('revoke', 'allow', 'rename-device'):
            device = next((d for d in sub['devices'] if d['id'] == request.get('device_id')), None)
            if device is None:
                raise SubscriptionError('Устройство не найдено.', 404, 'not_found')
            if operation == 'rename-device':
                device['name'] = clean_name(request.get('name',''),40)
                for user in data['users']:
                    if user.get('subscription_id') == sub['id'] and user.get('device_id') == device['id']:
                        user['name'] = sub['name'] + ' / ' + device['name']
                return data, {'ok': True, 'id': sub['id']}
            drop_profiles(data, sub['id'], device['id'])
            if operation == 'revoke':
                device['revoked'] = True
            elif not device.get('revoked'):
                raise SubscriptionError('Устройство уже разрешено.')
            else:
                sub['devices'].remove(device)
        else:
            raise SubscriptionError('Неизвестная операция.')
    if operation in ('create','update'):
        previous=sub.get('enabled',True)
        wpp_access.update(sub,request,wpp_access.totals(wpp_access.subscription_ids(data,sub),traffic or {}),sub['protocols'])
        if not sub['connections'] and (sub.get('start_on_first_use') or sub.get('traffic_limit_bytes')
                                       or sub.get('traffic_reset','never')!='never'):
            raise SubscriptionError('Для квоты и старта по трафику добавьте локальное подключение со счётчиками.')
        if sub.get('enabled',True)!=previous:
            for user in data['users']:
                if user.get('subscription_id')==sub['id']:user['enabled']=sub['enabled']
    result = {'ok': True, 'id': sub['id']}
    if before_update is not None:
        def remote_settings(account):
            settings = {key: value for key, value in account.items()
                        if key not in ('connections', 'protocols', 'failover_enabled', 'email', 'external_links', 'external_feeds')}
            settings['connections'] = {item['id']: item for item in account['connections']}
            return settings
        # A preference change doesn't revoke remote profiles. Their sync
        # requests and the access policy are unaffected by the local order.
        result['purge_remote_profiles'] = remote_settings(before_update) != remote_settings(sub)
    return data, result


def issue(data, request, provision_manual=None, draft_keys=None):
    """Issue per-device keys on first fetch, or return the same existing keys."""
    data = copy.deepcopy(data)
    token = str(request.get('token', ''))
    if not re.fullmatch(r'[a-f0-9]{64}', token):
        raise SubscriptionError('Подписка не найдена.', 404, 'not_found')
    sub = next((s for s in accounts(data) if secrets.compare_digest(s['token'], token)), None)
    if sub is None or not sub['enabled']:
        raise SubscriptionError('Подписка не найдена или отключена.', 404, 'not_found')
    if sub.get('expires_at') and time.time()>=int(sub['expires_at']):
        raise SubscriptionError('Срок действия подписки истёк.',403,'expired')
    keys=initial_keys(data,normalize_account(sub),draft_keys) if draft_keys is not None else None
    if sub['max_devices']:
        hwid = str(request.get('hwid', '')).strip()
        if not 8 <= len(hwid) <= 256 or any(ord(c) < 33 or ord(c) > 126 for c in hwid):
            raise SubscriptionError('Нужен клиент, передающий X-HWID (например, Happ).', 403, 'hwid_required')
        # Do not store raw HWIDs; salt by account so records cannot be correlated.
        digest = hashlib.sha256((sub['id'] + ':' + hwid).encode()).hexdigest()
    else:
        digest = 'shared'
    device = next((d for d in sub['devices'] if d['hwid_hash'] == digest), None)
    if device is not None and device.get('revoked'):
        raise SubscriptionError('Доступ этого устройства отозван.', 403, 'revoked')
    if device is None:
        active = sum(not d.get('revoked') for d in sub['devices'])
        if sub['max_devices'] and active >= sub['max_devices']:
            raise SubscriptionError('Лимит устройств исчерпан. Обратитесь к администратору.', 403, 'device_limit')
        if len(sub['devices']) >= 100:
            raise SubscriptionError('Нужна ротация подписки: слишком много отозванных устройств.', 403, 'device_limit')
        did = secrets.token_hex(8)
        suggested=str(request.get('device_name','')).strip()
        if not suggested or len(suggested)>40 or any(ord(c)<32 for c in suggested):
            suggested='Устройство ' + did[:6]
        device = {'id': did, 'hwid_hash': digest,
                  'name': 'Общий профиль' if digest == 'shared' else suggested,
                  'created_at': int(time.time()), 'last_seen': 0, 'revoked': False}
        sub['devices'].append(device)
        provision(data, sub, device, provision_manual, keys)
    device['last_seen'] = int(time.time())
    users = [u for u in data['users'] if u.get('subscription_id') == sub['id']
             and u.get('device_id') == device['id'] and u.get('enabled', True)]
    normalize_account(sub)
    by_connection = {u.get('connection_id'): u for u in users}
    if len(users) != len(sub['connections']) or set(by_connection) != {c['id'] for c in sub['connections']}:
        raise SubscriptionError('Профили устройства повреждены. Обратитесь к администратору.', 503, 'storage')
    ordered = [by_connection[c['id']] for c in sub['connections']]
    return data, {'ok': True, 'name': sub['name'], 'limited': bool(sub['max_devices']), 'users': ordered,
                  'access_policy':{key:sub.get(key,0) for key in ('expires_at','traffic_limit_bytes','traffic_quota_base','traffic_quota_base_up','traffic_quota_base_down')}}
