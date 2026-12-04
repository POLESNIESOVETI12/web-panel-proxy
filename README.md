<p align="center">
  <img src="panel-logo.png" alt="WEB PANEL PROXY" width="190">
</p>

<h1 align="center">WEB PANEL PROXY 3.0.0</h1>

## Возможности

- Подписки и отдельные подключения с QR-кодами, ссылками и конфигурациями.
- VLESS XHTTP и REALITY, Hysteria2, AmneziaWG 2.0/3.1, NaiveProxy, Mieru, MTProto и Telegram Web Proxy. OpenFlux доступен в экспериментальном режиме.
- Каскад AmneziaWG 2.0/3.1 и Hysteria2 по SSH, в том числе при установке по IP. Для VLESS REALITY также доступен SSH-каскад. С доменом VLESS XHTTP и Hysteria2 можно связать через несколько панелей.
- Управление пользователями, ключами, трафиком и лимитами устройств. Объединение нескольких VPS в одну подписку через раздел «Ноды».
- Резервные копии настроек и обновление с автоматическим откатом при ошибке.

## Установка

Нужен чистый VPS `x86_64` с Ubuntu 22.04 или новее либо Debian 12 или новее, доступом `root` и открытым `443/tcp`. Подойдёт домен с A-записью на VPS или публичный IPv4 сервера. [Аренда VPS](https://play2go.cloud/?ref_id=m1o4quWG0sE)

Скачайте `WEB-PANEL-PROXY-V-3.0.0-RELEASE-AWG-QR.zip` со страницы релиза [GitHub](https://github.com/POLESNIESOVETI12/web-panel-proxy/releases/tag/v3.0.0) или [GitLab](https://gitlab.com/POLESNIESOVETI12/web-panel-proxy/-/releases/v3.0.0). Загрузите архив в `/root` и выполните от `root`.

```bash
apt-get -o DPkg::Lock::Timeout=600 install -y unzip &&
cd /root &&
d=$(mktemp -d /root/wpp-3.0.0-install.XXXXXX) &&
unzip -q WEB-PANEL-PROXY-V-3.0.0-RELEASE-AWG-QR.zip -d "$d" &&
cd "$d" &&
bash install-final.sh
```

В режиме по IP для VLESS REALITY откройте `8443/tcp`. CDN, NaiveProxy, «Ноды» и каскад между панелями требуют домен. Чтобы подключить его позже, направьте A-запись на VPS и откройте **Настройки → Домен панели**.

## Обновление

### Через GitHub

На сервере с установленной панелью выполните от `root`.

```bash
/usr/local/sbin/web-panel-proxy-update --ref v3.0.0
```

Команда загружает исходники тега [v3.0.0](https://github.com/POLESNIESOVETI12/web-panel-proxy/tree/v3.0.0) и подходит для повторной установки версии 3.0.0 поверх более ранней сборки с тем же номером.

### Из ZIP

На сервере с установленной панелью загрузите тот же ZIP в `/root` и выполните от `root`.

```bash
cd /root &&
d=$(mktemp -d /root/wpp-3.0.0-update.XXXXXX) &&
unzip -q WEB-PANEL-PROXY-V-3.0.0-RELEASE-AWG-QR.zip -d "$d" &&
cd "$d" &&
bash update.sh --local
```

## Проверка каскада AmneziaWG

В списке клиентов кнопка QR открывает конфигурацию выданного профиля AmneziaWG и скачивание `.conf`. Если профилей несколько, выберите нужный во вкладке «Ключи».

Откройте **Каскад**, выберите подключение AWG 2.0 или 3.1, настройте вход по SSH и примените маршрут. Откройте выбранный UDP-порт на входном VPS и порт подключения на выходном VPS из диапазона `52000–52999/udp`.

Скачайте свежий `.conf` либо отсканируйте QR-код и подключитесь. В профиле `Endpoint` — адрес входного VPS. Кнопка **Проверить интернет** показывает результат теста и отдельно последнее рукопожатие клиентского профиля. При проверке IP на подключённом устройстве ожидается публичный адрес выходного VPS.

## Проект

- [GitHub](https://github.com/POLESNIESOVETI12/web-panel-proxy)
- [GitLab](https://gitlab.com/POLESNIESOVETI12/web-panel-proxy)
- [YouTube](https://www.youtube.com/@POLESNIESOVETI12)
- [Лицензия MIT](LICENSE) и [лицензии компонентов](THIRD-PARTY-NOTICES.md)

<details>
<summary>❤️</summary>

**Поддержать разработку — USDT, сеть TRON (TRC20)**

`TZHWxNszqmwjXbpYiH4wDHmJPGXkn8F9D9`

<img src="assets/donation-usdt-trc20.png" alt="QR адреса USDT в сети TRON TRC20" width="232">

</details>
