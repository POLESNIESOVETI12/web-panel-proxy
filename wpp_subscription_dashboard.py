"""Read-only public dashboard shown when a subscription URL opens in a browser."""

import datetime
import html
from urllib.parse import urlparse

import wpp_access
from wpp_external_subscriptions import configured as has_external_sources
from wpp_subscriptions import IMPORT_PROTOCOLS, PROTOCOL_NAMES
from wpp_ui import PANEL_THEME_CSS, THEME_INIT, THEME_TOGGLE_JS, icon, theme_button


SUBSCRIPTION_CSS = """
:root{color-scheme:dark}
:root[data-theme=light]{color-scheme:light}
*{box-sizing:border-box}
[hidden]{display:none!important}
body{margin:0;min-height:100vh;color:var(--text);font:14px/1.5 "Segoe UI",system-ui,sans-serif}
h1,h2,h3,p{margin:0}
button,input{font:inherit}
button{cursor:pointer}
button:disabled{opacity:.55;cursor:wait}
a:focus-visible,button:focus-visible,input:focus-visible{outline:2px solid var(--accent);outline-offset:3px}
.ico{width:16px;height:16px;flex:none}
.wrap{width:min(1120px,calc(100% - 40px));margin:auto;padding:24px 0 36px}
.top,.brand,.top-actions,.status,.actions,.app-actions,.config-actions,.device-actions,.device-actions form{
 display:flex;align-items:center;gap:10px
}
.top{justify-content:space-between;margin-bottom:16px}
.brand{font-weight:650}
.mark,.sub-icon{
 display:grid;place-items:center;flex:none;width:36px;height:36px;border-radius:8px;
 background:var(--tint);color:var(--accent);font-size:11px;font-weight:700;overflow:hidden
}
.mark img{display:block;width:100%;height:100%;object-fit:cover}
.status{gap:7px;padding:6px 10px;border:1px solid var(--line);border-radius:999px;background:var(--surface);font-size:12px}
.dot,.failover-note i{width:7px;height:7px;flex:none;border-radius:50%;background:var(--green)}
.status.off .dot{background:var(--red)}
.hero,.block{border:1px solid var(--line);background:var(--surface);border-radius:14px;padding:22px}
.hero{display:grid;gap:16px}
.eyebrow,.subline,.stat span,.connection>span,.connection-traffic small,.row span,.sub-value code,
.qr-copy p,.app-recommend span,.config-main>span,.config-note,.device-copy small,.foot,.empty{
 color:var(--muted)
}
.eyebrow{margin-bottom:4px;font-size:12px;font-weight:600}
h1{font-size:clamp(24px,4vw,34px);line-height:1.2;letter-spacing:-.025em;overflow-wrap:anywhere}
.subline{margin-top:6px}
.actions,.app-actions{flex-wrap:wrap}
.button,.mini,.theme-toggle,.modal-close{
 display:inline-flex;align-items:center;justify-content:center;
 border:1px solid var(--line);border-radius:8px;background:var(--raised);color:var(--text);
 min-height:38px;padding:7px 12px;font:inherit;font-weight:600
}
.button{background:var(--v3-primary);border-color:transparent;color:#fff}
.button.secondary{background:var(--raised);border-color:var(--line);color:var(--text)}
.button-link{text-decoration:none;text-align:center}
.button:hover,.mini:hover,.theme-toggle:hover,.modal-close:hover{filter:brightness(1.1);border-color:var(--accent)}
.button.done,.mini.done{border-color:var(--green);background:var(--raised);color:var(--green)}
.mini,.status{white-space:nowrap}
.mini{min-height:34px;font-size:12px}
.mini.danger{color:var(--red)}
.theme-toggle,.modal-close{width:36px;min-height:36px;padding:0}
:root[data-theme=light] .theme-sun,:root:not([data-theme=light]) .theme-moon{display:none}
.stats{display:grid;grid-template-columns:repeat(3,minmax(0,1fr));gap:8px}
.stat,.connection,.subscription-row,.qr-box,.app-recommend,.config-row,.device-card{
 min-width:0;border:1px solid var(--line);border-radius:10px;background:var(--input);padding:12px
}
.stat span,.stat strong{display:block}
.stat span{font-size:12px}
.stat strong{margin-top:4px;font-size:15px;overflow-wrap:anywhere}
.tabs{
 display:grid;grid-template-columns:repeat(3,minmax(0,1fr));gap:4px;margin-top:14px;
 padding:4px;border:1px solid var(--line);border-radius:11px;background:var(--surface)
}
.tab{
 display:flex;align-items:center;justify-content:center;gap:7px;min-height:40px;padding:6px;
 border:1px solid transparent;border-radius:7px;background:transparent;color:var(--muted);font-weight:600
}
.tab:hover{background:var(--raised);color:var(--text)}
.tab.active{background:var(--tint);border-color:color-mix(in srgb,var(--accent) 40%,var(--line));color:var(--text)}
.tab.active .ico{color:var(--accent)}
.panel{display:none;margin-top:14px}
.panel.active{display:block}
.layout{display:grid;grid-template-columns:minmax(0,1.55fr) minmax(0,1fr);gap:12px;align-items:start}
.block h2{margin:0 0 14px;font-size:17px;font-weight:650}
.connections,.config-list,.devices{display:grid;gap:8px}
.connection{display:grid;grid-template-columns:minmax(0,1fr) auto;align-items:center;gap:4px 8px}
.connection>strong{grid-column:1;grid-row:1}
.connection>span{grid-column:1/-1;font-size:12px}
.connection strong,.config-main strong,.device-copy strong,.row strong{overflow-wrap:anywhere}
.protocol,.config-main>div b{width:fit-content;padding:3px 7px;border-radius:6px;background:var(--tint);color:var(--accent);font-size:11px;font-weight:650}
.protocol{grid-column:2;grid-row:1}
.connection-traffic{grid-column:1/-1;margin-top:7px;padding-top:8px;border-top:1px solid var(--line)}
.connection-traffic,.row,.app-recommend,.device-card{display:flex;justify-content:space-between;align-items:center;gap:12px}
.row{padding:11px 0;border-bottom:1px solid var(--line)}
.row:first-child{padding-top:0}
.row:last-child{border:0;padding-bottom:0}
.row strong{text-align:right;min-width:0}
.subscription-row,.qr-box,.config-row{display:flex;align-items:center;gap:12px}
.sub-value,.config-main{min-width:0;flex:1}
.sub-value strong,.sub-value code,.config-main>strong,.config-main>span,.device-copy strong,.device-copy small{display:block}
.sub-value code{margin-top:3px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;font-size:12px}
.qr-box,.app-recommend,.failover-note{margin-top:12px}
.qr-box img,.qr-empty,.qr-dialog img{display:block;background:#fff;border-radius:8px;padding:10px;object-fit:contain}
.qr-box img,.qr-empty{width:148px;height:148px;flex:none}
.qr-empty{display:grid;place-items:center;color:#202631;font-weight:700}
.qr-copy p,.app-recommend span{display:block;margin-top:4px}
.failover-note{display:flex;align-items:center;gap:8px;color:var(--muted);font-size:12px}
.config-main>div{display:flex;gap:5px;margin-bottom:5px}
.config-main>span,.config-note,.device-copy small{margin-top:3px;font-size:12px}
.device-state{color:var(--green);font-size:12px}
.revoked .device-state{color:var(--red)}
.device-copy,.device-actions form{min-width:0}
.device-actions input{width:min(165px,100%);min-width:0;border:1px solid var(--line);border-radius:8px;background:var(--surface);color:var(--text);padding:7px 9px}
.qr-modal{position:fixed;inset:0;z-index:50;display:grid;place-items:center;padding:16px;background:#101419aa}
.qr-dialog{position:relative;width:min(390px,100%);max-height:100%;overflow:auto;border:1px solid var(--line);border-radius:14px;background:var(--surface);padding:24px;text-align:center}
.qr-dialog h3{padding-inline:26px;overflow-wrap:anywhere}
.qr-dialog img{width:min(232px,100%);aspect-ratio:1;margin:14px auto}
.qr-dialog p{color:var(--muted)}
.modal-close{position:absolute;top:9px;right:9px;font-size:20px}
.notice{margin-top:14px;padding:12px 16px;border:1px solid var(--line);border-left:3px solid var(--accent);border-radius:10px;background:var(--surface)}
.notice p{margin-top:3px;color:var(--muted)}
.foot{margin-top:14px;font-size:12px;text-align:center}
@media(max-width:740px){
 .layout{grid-template-columns:minmax(0,1fr)}
 .app-recommend,.device-card{align-items:stretch;flex-direction:column}
 .device-actions form,.device-actions input{flex:1}
}
@media(max-width:540px){
 .wrap{width:calc(100% - 24px);padding-top:14px}
 .top,.top-actions,.brand{gap:6px}
 .brand{font-size:12px}
 .status{padding:5px 7px;font-size:11px}
 .hero,.block{padding:14px}
 .stats{grid-template-columns:repeat(2,minmax(0,1fr))}
 .tab{gap:5px;font-size:13px}
 .tab .ico{width:14px;height:14px}
 .config-row,.qr-box{align-items:flex-start;flex-direction:column}
 .subscription-row{flex-wrap:wrap}
 .sub-value{flex-basis:calc(100% - 48px)}
 .connection{grid-template-columns:minmax(0,1fr)}
 .protocol,.connection>strong{grid-column:1;grid-row:auto}
 .row{align-items:flex-start}
}
"""


def _esc(value):
    return html.escape(str(value), quote=True)


def _bytes(value):
    try:
        size = max(0, int(value or 0))
    except (TypeError, ValueError):
        size = 0
    units = ("Б", "КБ", "МБ", "ГБ", "ТБ")
    number = float(size)
    for unit in units:
        if number < 1024 or unit == units[-1]:
            return (("%.0f" % number) if unit == "Б" else ("%.1f" % number)) + " " + unit
        number /= 1024


def _date(value, empty="Нет данных"):
    try:
        stamp = int(value or 0)
    except (TypeError, ValueError):
        stamp = 0
    if stamp <= 0:
        return empty
    return datetime.datetime.fromtimestamp(stamp, datetime.timezone.utc).strftime("%d.%m.%Y · %H:%M UTC")


def _connection_meta(connection):
    protocol = str(connection.get("protocol", "")).lower()
    if protocol not in IMPORT_PROTOCOLS:
        return PROTOCOL_NAMES.get(protocol, protocol), "Отдельный ключ"
    if protocol == "hysteria":
        return "Hysteria2", "UDP · прямое подключение"
    cdn = connection.get("cdn") if isinstance(connection.get("cdn"), dict) else None
    if not cdn:
        return "VLESS XHTTP", "Прямое подключение"
    provider = str(cdn.get("provider") or cdn.get("provider_name") or "CDN").strip()
    mode = str(cdn.get("mode") or "XHTTP").strip()
    return "VLESS XHTTP", provider + " · " + mode


def render(subscription, profiles, traffic_state, public_url="", qr_data_uri="", config_items=None,
           logo_data_uri="", action_url="", action_token=""):
    """Render public information without issuing keys or mutating device state."""
    sid = str(subscription.get("id", ""))
    profiles = [p for p in profiles if isinstance(p, dict) and str(p.get("subscription_id", "")) == sid]
    traffic_state = traffic_state if isinstance(traffic_state, dict) else {}
    uploaded = 0
    downloaded = 0
    connection_traffic = {}
    for profile in profiles:
        counters = traffic_state.get(str(profile.get("id", "")), {})
        counters = counters if isinstance(counters, dict) else {}
        up = max(0, int(counters.get("up", 0) or 0))
        down = max(0, int(counters.get("down", 0) or 0))
        uploaded += up
        downloaded += down
        connection_id = str(profile.get("connection_id", ""))
        if connection_id:
            item = connection_traffic.setdefault(connection_id, {"up": 0, "down": 0})
            item["up"] += up
            item["down"] += down

    all_devices = [d for d in subscription.get("devices", []) if isinstance(d, dict)]
    devices = [d for d in all_devices if not d.get("revoked")]
    last_seen = max([int(d.get("last_seen", 0) or 0) for d in devices] + [0])
    max_devices = max(0, int(subscription.get("max_devices", 0) or 0))
    device_value = (str(len(devices)) + " / " + str(max_devices)) if max_devices else "Общий профиль"
    device_hint = "Привязка по X-HWID" if max_devices else "Без привязки к устройству"
    device_cards = []
    if max_devices:
        for device in all_devices:
            revoked = bool(device.get("revoked"))
            did = _esc(device.get("id", ""))
            name = _esc(device.get("name", "Устройство"))
            state = "Доступ отозван" if revoked else "Подключено"
            state_class = " revoked" if revoked else ""
            last_seen_text = _date(device.get("last_seen", 0), "Ещё не использовалось")
            created_text = _date(device.get("created_at", 0), "Нет данных")
            controls = ""
            if not revoked and action_url and action_token:
                controls = ('<div class="device-actions"><form data-device-action="rename-device">'
                            '<input type="hidden" name="device_id" value="%s"><input name="name" value="%s" '
                            'maxlength="40" aria-label="Имя устройства"><button class="mini">Сохранить</button></form>'
                            '<button class="mini danger" data-revoke-device="%s">Отозвать</button></div>'
                            % (did, name, did))
            device_cards.append('<article class="device-card%s"><div class="device-copy"><span class="device-state">%s</span>'
                                '<strong>%s</strong><small>Добавлено: %s · последняя активность: %s</small></div>%s</article>'
                                % (state_class, state, name, _esc(created_text), _esc(last_seen_text), controls))
        if not device_cards:
            device_cards.append('<div class="empty">Устройства появятся после добавления подписки в Happ.</div>')

    period=wpp_access.period_totals(subscription,{'up':uploaded,'down':downloaded})
    uploaded=period['up'];downloaded=period['down']
    expires_at = int(subscription.get("expires_at", 0) or 0)
    expires_value = _date(expires_at, "Ожидает первого трафика" if subscription.get("start_on_first_use") else "Без срока")
    total_limit = max(0, int(subscription.get("traffic_limit_bytes",subscription.get("traffic_limit",0)) or 0))
    total_used = uploaded + downloaded
    limit_value = (_bytes(total_used) + " / " + _bytes(total_limit)) if total_limit else "Без лимита"

    config_by_connection = {
        str(item.get("connection_id", "")): item for item in (config_items or []) if isinstance(item, dict)
    }
    connection_cards = []
    config_cards = []
    import_available = False
    for connection in subscription.get("connections", []):
        if not isinstance(connection, dict):
            continue
        protocol, detail = _connection_meta(connection)
        auto_import = connection.get("protocol") in IMPORT_PROTOCOLS
        import_available = import_available or auto_import
        counters = connection_traffic.get(str(connection.get("id", "")), {"up": 0, "down": 0})
        up = counters["up"]
        down = counters["down"]
        connection_cards.append(
            '<div class="connection"><div class="protocol">%s</div><strong>%s</strong><span>%s</span>'
            '<div class="connection-traffic"><b>%s</b><small>↑ %s&nbsp;&nbsp;·&nbsp;&nbsp;↓ %s</small></div></div>'
            % (_esc(protocol), _esc(connection.get("name", "Подключение")), _esc(detail),
               _esc(_bytes(up + down)), _esc(_bytes(up)), _esc(_bytes(down)))
        )
        config = config_by_connection.get(str(connection.get("id", "")), {})
        link = str(config.get("link", ""))
        qr = str(config.get("qr", ""))
        if link and qr:
            controls = ('<button class="mini" data-copy-config data-link="%s">Копировать</button>'
                        '<button class="mini" data-qr-config data-name="%s" data-qr="%s">QR</button>'
                        % (_esc(link), _esc(connection.get("name", "Конфиг")), _esc(qr)))
        else:
            controls = '<span class="config-note">%s</span>' % (
                'Импортируйте подписку в приложение' if auto_import else 'Ключ доступен у администратора')
        config_cards.append(
            '<div class="config-row"><div class="config-main"><div><b>%s</b> <b>%s</b></div>'
            '<strong>%s</strong><span>%s</span></div><div class="config-actions">%s</div></div>'
            % (_esc(protocol), _esc("Импорт" if auto_import else "Отдельный ключ"), _esc(connection.get("name", "Подключение")),
               _esc(_bytes(up + down) + " · ↑ " + _bytes(up) + " · ↓ " + _bytes(down)), controls)
        )
    has_external = has_external_sources(subscription)
    if has_external:
        connection_cards.append('<div class="connection"><div class="protocol">Импорт</div><strong>Внешние подключения</strong>'
                                '<span>Трафик учитывает поставщик внешних ключей.</span></div>')
        config_cards.append('<div class="config-row"><div class="config-main"><strong>Внешние подключения</strong>'
                            '<span>Обновите подписку в приложении, чтобы получить список.</span></div></div>')
    if not connection_cards:
        connection_cards.append('<div class="empty">В подписке пока нет доступных подключений.</div>')
        config_cards.append('<div class="empty">В подписке пока нет доступных конфигов.</div>')

    safe_host = urlparse(public_url).hostname or "сервер подписки"
    title = _esc(subscription.get("name", "Подписка"))
    created = _date(subscription.get("created_at", 0))
    activity = _date(last_seen, "Ещё не использовалась")
    state_text = "Доступна" if subscription.get("enabled", True) else "Отключена"
    state_class = "ok" if subscription.get("enabled", True) else "off"
    display_url = public_url or "https://" + safe_host + "/wpp-sub/…"
    happ_url = "happ://add/" + display_url
    qr_markup = ('<img src="%s" alt="QR-код подписки">' % _esc(qr_data_uri)) if qr_data_uri else '<div class="qr-empty">QR</div>'
    logo_markup = ('<img src="%s" alt="">' % _esc(logo_data_uri)) if logo_data_uri else "WPP"
    app_visibility = "" if import_available or has_external else " hidden"
    local_json_note = ''
    if has_external and import_available:
        local_json_note = ('<div class="failover-note"><div>Для маршрутизации и автовыбора локальных подключений используйте Xray JSON.</div>'
                           '<button class="mini" data-copy-config data-link="%s">Копировать Xray JSON</button></div>'
                           % _esc(display_url + "?format=xray"))

    return """<!doctype html>
<html lang="ru"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>%s · подписка</title>
%s<style>%s%s</style></head><body class="panel-v3"><main class="wrap">
<header class="top"><div class="brand"><div class="mark">%s</div><span>WEB PANEL PROXY</span></div>
<div class="top-actions"><div class="status %s"><i class="dot"></i>%s</div>%s</div></header>
<section class="hero"><div><div class="eyebrow">Ваша подписка</div><h1>%s</h1><p class="subline">Все подключения и состояние доступа в одном месте.</p></div>
<div class="actions"><button class="button" data-copy-sub>Скопировать ссылку</button><button class="button secondary" data-open-tab="subscription">Показать QR</button><button class="button secondary" onclick="location.reload()">Обновить данные</button></div>
<div class="stats"><div class="stat"><span>Использовано</span><strong>%s</strong></div><div class="stat"><span>Получено</span><strong>↓ %s</strong></div><div class="stat"><span>Отправлено</span><strong>↑ %s</strong></div><div class="stat"><span>Устройства</span><strong>%s</strong></div><div class="stat"><span>Срок действия</span><strong>%s</strong></div><div class="stat"><span>Лимит трафика</span><strong>%s</strong></div></div></section>
<nav class="tabs" aria-label="Разделы подписки">
<button class="tab active" data-tab="overview" aria-pressed="true">%sОбзор</button>
<button class="tab" data-tab="subscription" aria-pressed="false">%sПодписка</button>
<button class="tab" data-tab="configs" aria-pressed="false">%sКонфиги</button></nav>
<section class="panel active" data-panel="overview"><div class="layout"><section class="block"><h2>Доступные подключения</h2><div class="connections">%s</div></section>
<aside class="block"><h2>Информация</h2><div class="details"><div class="row"><span>Создана</span><strong>%s</strong></div><div class="row"><span>Последняя активность</span><strong>%s</strong></div><div class="row"><span>Режим устройств</span><strong>%s</strong></div><div class="row"><span>Сервер</span><strong>%s</strong></div></div></aside></div></section>
<section class="panel" data-panel="subscription"><div class="block"><h2>Ссылка подписки</h2><div class="subscription-row"><div class="sub-icon">SUB</div><div class="sub-value"><strong>Подписка</strong><code>%s</code></div><button class="button secondary" data-copy-sub>Копировать</button></div><div class="qr-box">%s<div class="qr-copy"><h3>Сканируйте телефоном</h3><p>Откройте сканер QR-кода в VPN-приложении, чтобы добавить подписку без ручного копирования.</p></div></div><div class="app-recommend"%s><div><strong id="app-title">Добавить в Happ</strong><span id="app-hint">Подходящая версия будет определена по вашему устройству.</span></div><div class="app-actions"><a class="button button-link" href="%s">Открыть в Happ</a><a class="button secondary button-link" href="https://happ.info/" target="_blank" rel="noopener">Скачать приложение</a></div></div>%s</div></section>
<section class="panel" data-panel="configs"><div class="block"><h2>Конфиги в подписке</h2><div class="config-list">%s</div></div></section>
%s
<div class="notice"><strong>Как подключиться</strong><p>Скопируйте ссылку и добавьте её в приложение как подписку. Эта страница не регистрирует новое устройство и не расходует доступный лимит.</p></div>
<div class="foot">HWID устройств не отображаются. Переименование и отзыв устройства не меняют ссылку подписки.</div>
<div class="qr-modal" id="config-qr-modal" hidden><div class="qr-dialog"><button class="modal-close" type="button" aria-label="Закрыть">×</button><h3 id="config-qr-title">QR конфигурации</h3><img id="config-qr-image" alt="QR-код конфигурации"><p>Отсканируйте код в VPN-приложении.</p></div></div>
</main><script>
%s
const activate=name=>{document.querySelectorAll('[data-tab]').forEach(x=>{const active=x.dataset.tab===name;x.classList.toggle('active',active);x.setAttribute('aria-pressed',String(active))});document.querySelectorAll('[data-panel]').forEach(x=>x.classList.toggle('active',x.dataset.panel===name))};document.querySelectorAll('[data-tab]').forEach(x=>x.addEventListener('click',()=>activate(x.dataset.tab)));document.querySelectorAll('[data-open-tab]').forEach(x=>x.addEventListener('click',()=>{activate(x.dataset.openTab);document.querySelector('.tabs').scrollIntoView({behavior:'smooth'})}));const copyText=async(button,text)=>{const old=button.textContent;try{await navigator.clipboard.writeText(text);button.textContent='Скопировано';button.classList.add('done')}catch(_){prompt('Скопируйте конфигурацию',text)}setTimeout(()=>{button.textContent=old;button.classList.remove('done')},2200)};document.querySelectorAll('[data-copy-sub]').forEach(x=>x.addEventListener('click',()=>copyText(x,document.querySelector('.sub-value code').textContent)));document.querySelectorAll('[data-copy-config]').forEach(x=>x.addEventListener('click',()=>copyText(x,x.dataset.link)));const modal=document.getElementById('config-qr-modal'),modalImage=document.getElementById('config-qr-image'),modalTitle=document.getElementById('config-qr-title');document.querySelectorAll('[data-qr-config]').forEach(x=>x.addEventListener('click',()=>{modalImage.src=x.dataset.qr;modalTitle.textContent=x.dataset.name;modal.hidden=false}));const closeModal=()=>{modal.hidden=true;modalImage.removeAttribute('src')};modal.querySelector('.modal-close').addEventListener('click',closeModal);modal.addEventListener('click',e=>{if(e.target===modal)closeModal()});document.addEventListener('keydown',e=>{if(e.key==='Escape'&&!modal.hidden)closeModal()});
const ua=navigator.userAgent.toLowerCase(),appTitle=document.getElementById('app-title'),appHint=document.getElementById('app-hint');if(/iphone|ipad|ipod/.test(ua)){appTitle.textContent='Happ для iPhone и iPad';appHint.textContent='Нажмите кнопку — подписка откроется сразу в приложении.'}else if(/android/.test(ua)){appTitle.textContent='Happ для Android';appHint.textContent='Подписка будет передана установленному приложению Happ.'}else if(/windows/.test(ua)){appTitle.textContent='Happ Desktop для Windows';appHint.textContent='Если Happ уже установлен, импорт откроется автоматически.'}else if(/macintosh|mac os/.test(ua)){appTitle.textContent='Happ для macOS';appHint.textContent='Откройте подписку в установленном приложении Happ.'}
const actionUrl=%s,actionToken=%s;async function deviceAction(operation,values){const body=new URLSearchParams({operation,token:actionToken,...values});const response=await fetch(actionUrl,{method:'POST',headers:{'Content-Type':'application/x-www-form-urlencoded','X-WPP-Dashboard':'1'},body});let result={};try{result=await response.json()}catch(_){throw new Error('Сервер вернул некорректный ответ.')}if(!response.ok||!result.ok)throw new Error(result.message||'Изменение не применено.');location.reload()}document.querySelectorAll('[data-device-action]').forEach(form=>form.addEventListener('submit',async event=>{event.preventDefault();const button=form.querySelector('button');button.disabled=true;try{await deviceAction(form.dataset.deviceAction,Object.fromEntries(new FormData(form)))}catch(error){alert(error.message);button.disabled=false}}));document.querySelectorAll('[data-revoke-device]').forEach(button=>button.addEventListener('click',async()=>{if(!confirm('Отозвать доступ этого устройства? Оно перестанет получать конфигурации подписки.'))return;button.disabled=true;try{await deviceAction('revoke',{device_id:button.dataset.revokeDevice})}catch(error){alert(error.message);button.disabled=false}}));
</script></body></html>""" % (
        title, THEME_INIT, PANEL_THEME_CSS, SUBSCRIPTION_CSS, logo_markup, state_class, _esc(state_text), theme_button(), title, _esc(_bytes(total_used)), _esc(_bytes(downloaded)),
        _esc(_bytes(uploaded)), _esc(device_value), _esc(expires_value), _esc(limit_value),
        icon("chart"), icon("link"), icon("grid"), "".join(connection_cards), _esc(created), _esc(activity), _esc(device_hint), _esc(safe_host),
        _esc(display_url), qr_markup, app_visibility, _esc(happ_url),
        (local_json_note or ('<div class="failover-note"><i></i>Автоматическое переключение между доступными подключениями включено</div>'
         if import_available and subscription.get("failover_enabled", True) and not has_external else '')),
        "".join(config_cards),
        ('<section class="block" style="margin-top:14px"><h2>Устройства</h2><div class="devices">%s</div></section>' % "".join(device_cards)) if max_devices else '',
        THEME_TOGGLE_JS, repr(str(action_url)), repr(str(action_token))
    )
