# 3x-ui (VLESS Encryption + XTLS Vision + XHTTP) + Caddy

Готовая схема для 3x-ui с XHTTP: Caddy принимает HTTPS на `:443`, завершает TLS и передаёт XHTTP-трафик в Xray через Unix Domain Socket `@uds_xhttp`. При установке создаётся один inbound, включается **VLESS Encryption**, а первый клиент получает `flow: "xtls-rprx-vision"`. Установщик также собирает и запускает Lampac (Lampa) с QR-авторизацией через Telegram (QRAuth); Caddy отдаёт его на корне домена.


## Требования

- Зарегистрированный и делегированный домен, например `mydomain.com`, который указывает на ваш VPS.
- VPS с root-доступом и свободными портами `80` и `443`.
- Docker и Docker Compose.
- Токен и username Telegram-бота от [@BotFather](https://t.me/BotFather), минимум один Telegram ID администратора — установщик требует их для QRAuth.
- Серверная часть: **3x-ui v3.13.5** (собственный образ `serv-3xui` на базе upstream, закреплённого по digest) с **Xray-core v26.12.22** (поддержка `vlessenc`; ядро в v3.13.5 то же, что в v3.13.0).
- Клиент должен быть совместим с **Xray-core v26.6.22+**: это минимум для полного профиля, потому что поля XHTTP `sessionIDTable`/`sessionIDLength` появились только в v26.6.22. Клиент должен поддерживать:
  - **VLESS Encryption**;
  - **XHTTP**;
  - **XTLS Vision** (`flow: xtls-rprx-vision`);
  - поля XHTTP `sessionIDTable` и `sessionIDLength`.


## Установка

### 1. Подготовьте SSH-доступ

Если сервер уже настроен и вход по ключу работает, этот шаг можно пропустить.

<details>
<summary>Настройка SSH</summary>

#### Генерация ключа

```bash
ssh-keygen -t ed25519
```

Команда предложит изменить место хранения ключа и добавить пароль. Путь можно оставить стандартным, пароль лучше добавить для безопасности.

#### Копирование публичного ключа на VPS

**Linux:**

```bash
ssh-copy-id -i ~/.ssh/id_ed25519.pub ваш_пользователь@ваша_vps
```

**Windows PowerShell:**

```powershell
ssh-copy-id -i $env:USERPROFILE\.ssh\id_ed25519.pub ваш_пользователь@ваша_vps
```

Если `ssh-copy-id` не работает на Windows:

```powershell
type $env:USERPROFILE\.ssh\id_ed25519.pub | ssh ваш_пользователь@ваша_vps "cat >> .ssh/authorized_keys"
```

#### Отключение входа по паролю

Создайте файл конфигурации:

```bash
sudo nano /etc/ssh/sshd_config.d/00-disable-password.conf
```

Добавьте:

```text
PasswordAuthentication no
```

Перезапустите SSH:

```bash
sudo systemctl restart ssh
```

</details>

### 2. Установите Docker

Официальная инструкция: <https://docs.docker.com/engine/install/>

<details>
<summary>Быстрая установка Docker</summary>

```bash
bash <(wget -qO- https://get.docker.com)
```

#### Запуск Docker без root

```bash
sudo usermod -aG docker $USER
newgrp docker
```

</details>

### 3. Запустите установщик

> [!NOTE]
> Скрипт нужно запускать от `root`: он ставит системные пакеты, настраивает BBR и firewall, пишет в `/opt`.

```bash
bash <(curl -sL https://raw.githubusercontent.com/w3struk/serv/main/setup.sh)
```

Или:

```bash
bash <(wget -qO- https://raw.githubusercontent.com/w3struk/serv/main/setup.sh)
```

Что делает установщик:

- создаёт единый inbound `VLESS-XHTTP-Backend`;
- настраивает XHTTP: `network: "xhttp"`, `security: "none"`, UDS/h2c;
- завершает публичный TLS в Caddy;
- включает VLESS Encryption через API 3x-ui;
- создаёт первого клиента с `flow: "xtls-rprx-vision"`;
- включает подписки VLESS, JSON и Clash/Mihomo;
- прячет панель за Caddy Basic Auth и случайным путём;
- собирает и запускает Lampac с QR-авторизацией через Telegram (QRAuth);
- настраивает BBR (`fq` + `tcp_bbr` через `sysctl.d` и `modules-load.d`, с проверкой в ядре) и firewall.

## Управление

Команды выполняются из каталога `/opt/serv`:

```bash
./setup.sh                  # первоначальная установка, интерактивный режим
./setup.sh add-client       # добавление нового клиента к существующей установке
./setup.sh exit-ip          # выход в интернет через второй IP сервера
./setup.sh bbr              # включить BBR + fq и проверить, что ядро реально их использует
./setup.sh status           # статус контейнеров, ссылки, inbound-ы, настройки и состояние BBR
./setup.sh help             # справка по командам скрипта
```

Для inbound будет показано `vlessenc=on`.

### BBR на существующем сервере

`./setup.sh bbr` включает BBR без переустановки и без перезапуска контейнеров:

- подгружает модуль `tcp_bbr` через `modprobe` и прописывает его в `/etc/modules-load.d/serv-bbr.conf`, чтобы модуль загружался при каждой загрузке **до** `systemd-sysctl` (иначе `bbr` отсутствует в `tcp_available_congestion_control` и sysctl не может переключить алгоритм);
- пишет `net.core.default_qdisc = fq` и `net.ipv4.tcp_congestion_control = bbr` в `/etc/sysctl.d/99-serv-bbr.conf` (в Debian 13 `systemd-sysctl` при загрузке читает `/etc/sysctl.d/*.conf`, а не `/etc/sysctl.conf`, поэтому одной записи в `/etc/sysctl.conf` недостаточно);
- сразу применяет оба параметра через `sysctl -w` и проверяет чтением из ядра, что `net.ipv4.tcp_congestion_control` стал `bbr`, а `net.core.default_qdisc` — `fq`. Если ядро не поддерживает BBR или значение не применилось, команда завершается ошибкой, а не печатает ложное «BBR enabled».

После этого BBR используется новыми TCP-соединениями клиентов (уже установленные соединения переключатся при переподключении). Текущее состояние видно и в `./setup.sh status` (строка `Kernel TCP`).

### Docker-команды

<details>
<summary>Полезные команды Docker</summary>

```bash
# Перезапуск всех сервисов и просмотр логов
docker compose down && docker compose up -d && docker compose logs -f

# Обновление 3x-ui до версии, закреплённой в docker-compose.yml
# (локальный serv-3xui собирается из upstream; pull его не обновляет)
git pull && docker compose build --pull 3xui && docker compose up -d 3xui

# Обновление Lampac (локальный serv-lampac из pinned upstream + QRAuth)
git pull && docker compose build --pull lampac && docker compose up -d lampac

docker ps               # список контейнеров
docker system prune -a  # очистка всех неиспользуемых данных Docker
docker volume ls        # список томов

watch -n 1 'ss -Htn state established | wc -l' # количество активных TCP-подключений
```

</details>

## Второй IP: подключение и выход на разных адресах

Схема «один сервер, два IP»: клиенты подключаются к основному IP (на него указывает A-запись домена), а трафик в интернет уходит со второго купленного IP. Российские приложения и IP-чекеры видят выходной адрес, входной остаётся свободным от них.

### 1. Поднимите второй IP на сервере

Хостер прикрепляет адрес по-своему, но в гостевой системе он должен появиться на сетевом интерфейсе и пережить перезагрузку. Проверка:

```bash
ip -4 -o addr show   # дополнительный IP должен быть в списке
```

`ip addr add 203.0.113.10/32 dev eth0` действует до перезагрузки. Постоянная настройка зависит от дистрибутива и хостера:

- адрес из той же `/24`, что и основной, — добавляется на тот же интерфейс (алиас), например через netplan (`/etc/netplan/*.yaml`) или `nmcli connection modify`;
- отдельный `/32`, маршрутизированный на сервер, — адрес навешивается на `lo` или основной интерфейс, а маршрут к нему уже настроен хостером;
- если адрес приходит по DHCP, дополнительный IP обычно включается в панели хостера.

### 2. Настройте выход

```bash
cd /opt/serv
./setup.sh exit-ip
```

Скрипт спросит второй IP, проверит, что адрес присвоен интерфейсу и с него реально ходит трафик (`curl --interface`), затем через API 3x-ui пропишет исходящему `freedom` поле `sendThrough`, включит у него `sockopt.domainStrategy: UseIPv4` и перезапустит Xray. После рестарта проверяются и сгенерированный runtime-конфиг, и живой процесс Xray — если `sendThrough` не появился или Xray не поднялся, команда завершится ошибкой.

`domainStrategy` перезаписывается на `UseIPv4` (прежнее значение, например `UseIP`, не сохраняется). Если у `freedom` уже был свой `domainStrategy`, который нужен и дальше, верните его в панели вручную после `exit-ip`.

Вернуть поведение по умолчанию:

```bash
./setup.sh exit-ip --clear
```

`--clear` снимает `sendThrough` и добавленный скриптом `sockopt.domainStrategy: UseIPv4`; другие значения `domainStrategy` остаются как есть.

Эквивалент без скрипта: панель 3x-ui → Xray Settings → Outbounds → исходящий `direct`: `sendThrough` = второй IP и `streamSettings.sockopt.domainStrategy` = `UseIPv4`. A-запись домена при этом остаётся на входном IP.

### 3. Проверка

- С клиента откройте `https://ipwho.is/` — должен показать второй IP, а не входной.
- `./setup.sh status` печатает строку `Egress: direct → <ip>`.
- Домен по-прежнему должен резолвиться во входной IP.

### Ограничения

- Если оба IP в одной подсети, бан подсети уносит оба адреса.
- `sendThrough` задаёт IPv4-источник, а `domainStrategy: UseIPv4` резолвит домены в A-записи. Цели, которые клиент присылает уже как IPv6-литерал, с IPv4-источником не соединятся. Если на сервере включён IPv6, выключайте его на уровне системы или уводите IPv6 отдельным правилом.
- Российский трафик и IP-чекеры видны с выходного адреса так же, как раньше с единственного. Чтобы поберечь и выходной IP, такой трафик уводят на WireGuard-выход (WARP, Proton) или в `blackhole` — это отдельная настройка `routing` в шаблоне Xray.

## Lampac (Lampa)

Установщик собирает локальный образ `serv-lampac` из официального [Lampac NextGen](https://github.com/lampac-nextgen/lampac) `1.93.2`, закреплённого по digest. `Dockerfile.lampac` — тонкий derived-образ: он включает модули [QRAuth](https://docs.lampac.dev/modules/qr-auth) и `AdminPanel`, которые в upstream по умолчанию выключены. Сабмодуля и форка больше нет. `OidcAuth` намеренно не включается (остаётся `"enable": false` в манифесте и входит в `BaseModule.SkipModules` в `init.conf`): он перезаписывает тот же `plugins/override/deny.js`, что и QRAuth, а ключи его админ-сессий лежат в немонтируемом у нас `/lampac/data`.

Контейнер `lampac` слушает `127.0.0.1:9118`. Caddy отдаёт его на корне домена: всё, что не совпало с маршрутами панели, подписок и XHTTP, уходит в Lampac. `/adminpanel*` закрыт тем же Basic Auth, что и панель 3x-ui.

Вход в Lampa — через QR-код и Telegram-бота QRAuth: пользователь сканирует QR, подтверждает вход в боте, ТВ входит сам. Новые пользователи нажимают «Запросить доступ», админ из `admin_ids` выдаёт доступ или банит через `/users`.

Установщик спрашивает токен и username бота от [@BotFather](https://t.me/BotFather), а также Telegram ID администратора — минимум один, массивом `admin_ids`. Без admin ID бот ответит «Администратор не настроен» и выдать доступ будет некому. Для QRAuth нужен отдельный бот: не используйте один токен с `SeriesNotify`.

Конфиг лежит в `lampac/config/init.conf` с правами `600`; `users.json` и `passwd` — тоже `600`, каталог `lampac` принадлежит UID/GID `1000`. `accsdb.shared_passwd` — отдельный recovery-пароль, не root-пароль:

```bash
jq -r '.accsdb.shared_passwd' lampac/config/init.conf
```

При миграции со старого TelegramAuth-конфига установщик делает backup в `/root/serv-lampac-backup-*`, сбрасывает `users.json` и переключает вход на QRAuth. Обновление Lampac — только пересборкой локального образа; `docker compose pull` его не обновляет:

```bash
git pull && docker compose build --pull lampac && docker compose up -d lampac
```

В `Dockerfile.lampac` также включён upstream `AdminPanel`. Веб-панель доступна на `/adminpanel` и защищена двумя паролями: Caddy Basic Auth и root-паролем Lampac из `lampac/config/passwd` (не `accsdb.shared_passwd`). Управление пользователями QRAuth при этом остаётся в Telegram-боте.

В `init.conf` включён `openstat.enable: true`: веб-статистика `/stats`, `/stats/request`, `/stats/threadpool` и остальные `/stats/*` доступна после входа в AdminPanel (root-cookie `accspasswd`) или с заголовком `lcrqpasswd`. Без root-доступа upstream отдаёт `404`.

## Технические детали / Advanced

### Основные свойства конфигурации

- **Единый inbound:** создаётся только `VLESS-XHTTP-Backend` (`network: "xhttp"`, `security: "none"`, UDS/h2c).
- **VLESS Encryption по умолчанию:** `setup.sh` после логина вызывает нативный API 3x-ui `GET /panel/api/server/getNewVlessEnc` и сохраняет пару в inbound settings: `settings.decryption` для сервера и `settings.encryption` для подписок и клиентов.
- **XTLS Vision для клиентов:** клиент получает `flow: "xtls-rprx-vision"`; flow оптимизирует работу с VLESS Encryption.
- **Безопасность панели:** панель спрятана за Basic Auth и случайным путём, `webListen` привязан к `127.0.0.1`.
- **Host group:** запись `public` с адресом домена, портом `443`, TLS, ALPN `h2`/`http/1.1` и fingerprint `chrome` — из неё подписки берут публичный host.
- **Подписки:** глобально включаются endpoints и форматы VLESS, JSON и Clash/Mihomo. У каждого клиента свой UUID и URL подписки по `subId`.

В VLESS URI параметры `path`, `host` и `mode` передаются отдельно, `xPaddingBytes` дополнительно доступен как `x_padding_bytes`, а полный набор клиентских XHTTP-полей находится в URL-кодированном JSON-параметре `extra`.

### Импорт подписки в podkop

Отдельный конвертер из Xray JSON в sing-box не нужен:

- **podkop-experimental** читает JSON-подписку 3x-ui напрямую: берёт серверы из `outbounds` вместе с VLESS Encryption, XHTTP, `xmux` и `downloadSettings`.
- **podkop 0.7.x** с [podkop-engine](https://github.com/podkop-net/podkop-engine) `1.14.4-r26+` принимает VLESS-ссылку из подписки: `encryption` и полный набор XHTTP-полей в `extra` уже входят в неё.
- **Стоковый sing-box** без VLESS Encryption и XHTTP не подключится ни по ссылке, ни по outbound JSON — нужен движок с поддержкой профиля.

### Sponsor-блокировка

Панель 3x-ui сама запрашивает `sponsors.json` и логотипы спонсоров с GitHub raw; выключателя в настройках нет. Наш `3xui`-образ собирается локально из закреплённого upstream-образа (`Dockerfile.3xui`), а `scripts/patch-3xui-sponsors.py` на этапе сборки заменяет оба URL на такую же по длине заглушку в зарезервированной зоне `.invalid` (RFC 2606). Запрос падает на DNS, панель штатно показывает «рекламы нет»; остальные запросы — обновление панели, проверка Xray, geo-базы — не затрагиваются.

Сборка fail-closed: если upstream сменит URL, `docker compose build --pull 3xui` завершится ошибкой, а не соберёт непропатченную панель. Поэтому обновление 3x-ui — это `git pull && docker compose build --pull 3xui && docker compose up -d 3xui`, а не `docker compose pull` (локальный образ не тянется из реестра). В `Dockerfile.lampac` URL спонсоров не используются: он только включает `QRAuth` и `AdminPanel` в их `manifest.json`.

### Что важно при обновлении до 3x-ui v3.13.5 (и v3.13.0) и Lampac 1.93.2

Совместимость проверена по исходникам `v3.12.0...v3.13.0` (Xray-core `26.11.9...26.12.22`) и `1.91.1...1.93.2`, а также на живом стенде upgrade-in-place поверх существующей БД и `init.conf`: миграции SQLite прошли (`integrity_check: ok`), выдаваемые подписки raw/JSON/Clash совпали байт-в-байт с v3.12.0, а тестовый клиент Xray `26.12.22` прошёл туннель (VLESS Encryption + Vision + XHTTP через Caddy/UDS/PROXY v2) и вышел через настроенный `exit-ip`.

Про v3.13.5 поверх v3.13.0:

- **Панельный релиз без смены ядра:** Xray-core остался тем же `v26.12.22` (тот же коммит в `go.mod`), изменений в `internal/database` в сравнении `v3.13.0...v3.13.5` нет — миграций схемы не ожидается. Бэкап БД перед обновлением (см. ниже) обязателен как обычно.
- **Issue #7855 закрыт (PR #7864):** в форме inbound появился селектор режима клиента VLESS Encryption `0-RTT / 1-RTT`. Переключение на сохранённом inbound переписывает только третий сегмент `settings.encryption` и не меняет ключи; `Generate` применяет выбранный режим и больше не затирает вручную выставленный `.1rtt.` в `.0rtt.`. Бэкенд `getNewVlessEnc` не изменился (всегда отдаёт `0rtt`), поэтому `setup.sh` сам переписывает третий сегмент клиентской строки в `1rtt` (`force_client_encryption_1rtt`: только сегмент режима, ключи и серверный `decryption` не трогаются) — свежие установки скриптом сразу получают `1rtt`, как на боевом сервере.
- **Логин за reverse-proxy снова отдаёт 200** (в v3.13.0 был 401). На `setup.sh` не влияет: он ходит локально на `:2053`.
- **JSON-подписки больше не несут неиспользуемые security-настройки**, куда мог попасть приватный ключ сервера; `h2Params` по-прежнему вырезается из клиентского JSON (`delete(xhttp, "h2Params")`), поэтому серверные `h2Params` из `setup.sh` в подписки клиентам не попадают, как и раньше.
- **В Docker панель отказывает в in-place обновлении** и предлагает тянуть новый образ — обновляйте как раньше: `git pull && docker compose build --pull 3xui && docker compose up -d 3xui`. Кнопку обновления панели в Docker не использовать.
- **Поле Routing Script убрано** апстримом (сохранённый скрипт удаляется один раз); мы его не используем. Трафик за время, прошедшее с последнего опроса перед рестартом Xray/панели, теперь досчитывается, а не теряется.

- **Бэкап БД перед обновлением 3x-ui.** В v3.13.0 одноразовые миграции (например, `client_inbounds.incarnation` и owner-guard триггеры) идут на старте панели, и ошибка в них останавливает старт до следующего запуска. Перед `up -d 3xui` сделайте консистентный бэкап:
  ```bash
  sqlite3 3x-ui/db/x-ui.db ".backup '/root/x-ui.db.pre-3.13'"
  ```
- **Наш профиль не затронут ломающими изменениями ядра 26.12.22.** Мы используем `VLESS + XHTTP (stream-up)` через abstract UDS `@uds_xhttp` с PROXY protocol v2, VLESS Encryption и `xtls-rprx-vision` — XDRIVE и маска `xmc` (у которых сменился wire-формат) не используются, а плоский формат Trojan/Shadowsocks в JSON-подписках на VLESS не влияет (`genVless` уже плоский, `subJsonMux` у нас пустой). Минимум клиента `v26.6.22+` остаётся достаточным. PostgreSQL lock тоже не касается нас: используется SQLite.
- **API и контракты `setup.sh` совместимы.** `/csrf-token`, `/login`, `getNewVlessEnc`, `inbounds/add`, `hosts/*`, `clients/add`, `setting/all|update|updateUser`, `/panel/api/xray/` и `xray/update` работают как в 3.12.0 (CSRF, cookie-сессия, ответы `Host` group и VLESS Encryption без изменений). Анонимный запрос страницы панели теперь получает `401` + форму входа вместо редиректа — на `curl` в `setup.sh` это не влияет.
- **Новый цикл перезапуска Xray безопаснее и дольше.** Панель тестирует конфиг до остановки старого ядра, проверяет готовность слушателей (abstract UDS `@uds_xhttp` распознаётся корректно) и при неудаче поднимает предыдущий конфиг. Поэтому в `exit-ip` вместо фиксированных 3 секунд теперь опрос процесса Xray и `sendThrough` в `bin/config.json` до 30 секунд. В Xray 26.12.22 на один XHTTP session-id разрешён только один GET (`duplicate GET` → 403) — обычный XHTTP/xmux-клиент этого не нарушает.
- **Warnings `finalRules` и `blackhole` при старте Xray — ожидаемы.** Дефолтный шаблон самого 3x-ui v3.13.0 всё ещё содержит `finalRules` и `blackhole`; ядро 26.12.22 печатает `deprecated`-предупреждение и внутренне преобразует их в `firewall`/блокирующий `freedom`. На работу прокси и `exit-ip` (`sendThrough` на `freedom`) это не влияет.
- **Geo-базы.** Базовые `geoip.dat`/`geosite.dat` (включая `geoip:private` из дефолтного шаблона и `geoip:ru` из `geoip.dat`) в образе остались. Региональные `geoip_RU`/`geosite_RU`/`geoip_IR`/`geosite_IR` убраны из образа. Правила вида `ext:geoip_RU.dat:...` / `ext:geosite_RU.dat:...` в v3.13.0 вызывают on-demand загрузку этих файлов с GitHub: на старте панель сначала отклоняет кандидат (`config refused: downloading geo database ...`), скачивает файлы и сама запускает Xray (`origin=geodata_update`). Проверено на живом стенде: с такими `ext:`-правилами в шаблоне `geoip_RU.dat` (~18 МБ) и `geosite_RU.dat` (~97 МБ) скачались автоматически, Xray поднялся за секунды. Два следствия: серверу нужен доступ к GitHub, а скачанные `.dat` лежат в `/app/bin` внутри слоя контейнера (не в смонтированном `./3x-ui/db`), поэтому при каждом пересоздании контейнера скачиваются заново и занимают память Xray. Если `ext:`-правила с региональными базами не нужны, уберите их из шаблона в панели — старт будет мгновенным без загрузок. `setup.sh` сам никаких `ext:`-правил не добавляет.
- **Lampac 1.93.2.** В `init.conf` ничего менять не нужно: схема `QRAuthBot`, `DenyPage`, `accsdb`, `openstat`, `SkipModules`, права UID/GID `1000` и `current.conf` (только выходной снимок, при старте пересоздаётся из `base.conf` + `init.conf`) совместимы. `QRAuth` и его маршруты `/tgbot/qr/*` не изменились; `AdminPanel` продолжает использовать root-cookie `accspasswd` (добавился лишь `returnUrl` при редиректе на логин). Из заметного в релизах `1.92.0`–`1.93.2`:
  - security-фиксы `1.93.0`: экранирование на bind-страницах `OnlinePaid`, сериализация тела `PidTor`, удаление лишних роутов унаследованных методов контроллеров (наши `/tgbot/qr/*`, `/adminpanel`, `/stats`, `/proxy*` объявлены явно и не затронуты), `Content-Security-Policy: sandbox` на ответах `/proxy*` и очистка серверных cookie (`accspasswd`, `aesgcmkey`, `loguser_session`) при проксировании в `CubProxy`;
  - `HEAD`, `If-Range`, `Range` и ответы `206`/`416` в ProxyAPI и TorrServer — корректная перемотка и HLS/DASH/MP4;
  - исправления Spectre (HLS-токены, WS-сессии, параллельный playback), Kinobase (проксирование каждого зеркала и Linux User-Agent), Videoseed (перевод по audioId), CDNvideohub и Gencit (корректный отказ вместо 500 при пустом плейлисте);
  - новый источник `Lift` (в upstream включён по умолчанию; если не нужен, добавьте `"Lift"` в `BaseModule.SkipModules` в `lampac/config/init.conf`).
- **Обновление `Caddyfile` на существующем сервере.** `git pull` не трогает локальный `Caddyfile` (он в `.gitignore`). Если переносите правки из `Caddyfile.template` (например, `import strip_real_ip` или `timeouts`), сохраните домен, все секретные пути (`ADMIN_PATH`, `SUB_PATH`, `JSON_PATH`, `CLASH_PATH`, `XHTTP_PATH`) и текущий bcrypt-хеш Basic Auth, проверьте `caddy validate` и пересоздайте контейнер: `docker compose up -d --force-recreate caddy`. Это надёжнее `reload`: после `mv`/`sed -i` inode файла меняется, а file bind-mount контейнера продолжает указывать на старый inode, пока контейнер не пересоздан. Отдельные handle `/lampainit.js` в Caddyfile не нужны — Lampac сам отдаёт `Cache-Control: no-cache, no-store, must-revalidate`.

## Архитектура

`$XHTTP_PATH` — путь XHTTP; `setup.sh` генерирует его как `api/vN`, поэтому публичный маршрут выглядит как `/api/vN/*`.

```text
Клиент
  VLESS UUID + flow=xtls-rprx-vision
  VLESS Encryption: settings.encryption из подписки
  XHTTP: mode=stream-up, xmux
       │
       │ TLS :443, /$XHTTP_PATH/*
       ▼
┌──────────────────────────────────────────────┐
│ Caddy  (public TLS termination)              │
│   /admin-xxxx/* → 3x-ui panel      :2053     │
│   /sub-xxxx/*   → 3x-ui sub service :2096    │
│   /json-xxxx/*  → 3x-ui sub service :2096    │
│   /clash-xxxx/* → 3x-ui sub service :2096    │
│   /adminpanel*  → Lampac admin     :9118     │
│   /tgbot/qr/*   → Lampac QRAuth     :9118     │
│   /* (остальное) → Lampac          :9118     │
│   /$XHTTP_PATH/* → Xray XHTTP over UDS       │
└─────────────────────┬────────────────────────┘
                      │ PROXY v2 (real client IP)
                      ▼
┌──────────────────────────────────────────────┐
│ Xray inbound VLESS-XHTTP-Backend             │
│  settings.decryption = server vlessenc       │
│  settings.encryption = client/sub vlessenc   │
│  streamSettings.sockopt:                     │
│    acceptProxyProtocol: true                 │
│  listen: @uds_xhttp  (Unix Domain Socket)    │
│  network: xhttp, mode: stream-up             │
│  security: none  (TLS уже завершён в Caddy)  │
│  xmux: six explicit fields                   │
└──────────────────────────────────────────────┘
```

PROXY v2 и XHTTP-маршрут относятся только к Xray. Панель, подписки и Lampac Caddy проксирует в свои upstream без PROXY protocol.

Вне `xhttpSettings` установщик задаёт:

- `network: "xhttp"`;
- UDS `@uds_xhttp`, `port: 0`;
- `security: "none"`;
- `sockopt.acceptProxyProtocol: true`;
- `sockopt.trustedXForwardedFor: ["127.0.0.1/32"]`;
- `sniffing` для `http`/`tls` с `routeOnly`;
- Host group `public` (домен, `443`, TLS, ALPN, fingerprint `chrome`);
- в Caddy — h2c + PROXY v2.

## Справочник XHTTP

3x-ui хранит все параметры XHTTP в inbound, чтобы передавать их клиентам через подписки. `StripInboundXhttpClientFields` вырезает клиентские поля перед отправкой в xray-core runtime: сервер их не видит, но подписки их получают.

Серверный параметр **`h2Params`** — наоборот: нужен ядру на сервере и **не** передаётся клиентам (`internal/sub/json_service.go` вырезает его из JSON-подписок, а `StripInboundXhttpClientFields` оставляет в runtime). `setup.sh` задаёт `maxReceiveBufferPerStream` = 6 МиБ и `maxReceiveBufferPerConnection` = 64 МиБ вместо дефолтного окна Go HTTP/2 в 1 МиБ на поток и 1 МиБ на соединение. Это снижает риск взаимной блокировки параллельных `stream-up` upload, когда Caddy мультиплексирует запросы нескольких клиентов в общие h2c-соединения к UDS `@uds_xhttp` ([Xray #7719](https://github.com/XTLS/Xray-core/issues/7719)). Окна `h2Params` влияют только на буферы HTTP/2 между Caddy и Xray: они **не устраняют потери или шейпинг TCP на внешнем пути клиент↔сервер**. На существующем inbound установщик при `git pull` параметр не пересоздаёт — добавьте его в JSON `streamSettings` через панель/API/MCP (сохраняя остальные ключи `streamSettings` и `settings` без изменений) и перезапустите Xray.

Легенда: `нет` в колонке `setup.sh` означает «не задаёт установщик», а не «не поддерживается». `опц.` — включается только при advanced XHTTP padding obfuscation.

<details>
<summary>Параметры XHTTP: сервер и клиент</summary>

| Параметр | Сторона | Режимы | 3x-ui UI | setup.sh | Описание |
|---|---|---|---|---|---|
| `path` | Оба | Все | Path | да: `/$XHTTP_PATH` | Сервер проверяет, клиент отправляет |
| `host` | Оба | Все | Host | нет в `xhttpSettings`; Host group: hosts/inboundIds/SNI/port/TLS/fingerprint | Публичный host для подписок задаётся через Host group |
| `mode` | Оба | Все | Mode | да: `stream-up` | Режим XHTTP |
| `xPaddingBytes` | Оба | Все | Padding Bytes | да: `100-1000` | Размер случайного padding (диапазон, default: `"100-1000"`) |
| `xPaddingObfsMode` | Оба | Все | Padding Obfs Mode | опц.: `true` | Включает обфускацию padding (bool) |
| `xPaddingKey` | Оба | Все | Padding Key | опц.: `trace` | Ключ обфускации при включённом obfsMode |
| `xPaddingHeader` | Оба | Все | Padding Header | опц.: `X-Trace-ID` | Имя заголовка для padding |
| `xPaddingPlacement` | Оба | Все | Padding Placement | опц.: `queryInHeader` | Размещение padding: `queryInHeader`, `header`, `cookie`, `query` |
| `xPaddingMethod` | Оба | Все | Padding Method | опц.: `tokenish` | Метод обфускации: `repeat-x`, `tokenish` |
| `scMaxEachPostBytes` | Оба | packet-up | Max Upload Size (Byte) | нет | Максимальный объём данных в одном POST. Default: 1000000 (1 МБ). Сервер отклоняет POST > лимита; клиент ограничивает размер. Диапазон `"100000-500000"` снижает фингерпринт |
| `scMinPostsIntervalMs` | Клиент | packet-up | Min upload interval (ms) | нет | Минимальный интервал между POST. Default: 30 мс — **DPI-фингерпринт!** Используйте `"50-150"` |
| `scMaxBufferedPosts` | Сервер | packet-up, stream-up | Max Buffered Upload | да: `30` | Максимум буферизованных POST на соединение. Default: 30. Используется в packet-up и stream-up |
| `scStreamUpServerSecs` | Сервер | stream-up | Stream-Up Server | да: `20-80` | Keepalive padding в stream-up (default: `"20-80"`) |
| `serverMaxHeaderBytes` | Сервер | Все | Server Max Header Bytes | опц.: `16384` при advanced obfs | Лимит размера заголовков (default: 8192) |
| `h2Params` | Сервер | Все | только JSON в `streamSettings` (нет поля в UI) | да: `6 / 64` МиБ | Окна приёма HTTP/2 сервера: `maxReceiveBufferPerStream: 6291456` и `maxReceiveBufferPerConnection: 67108864` |
| `noSSEHeader` | Сервер | Все | No SSE Header | нет | Подавляет SSE-заголовок в ответе |
| `uplinkHTTPMethod` | Клиент | Все | Uplink HTTP Method | нет | HTTP-метод для загрузки: `POST`, `PUT`, `GET` (только packet-up) |
| `sessionIDPlacement` | Оба | packet-up, stream-up | Session ID Placement | нет | Размещение session ID: `path`, `header`, `cookie`, `query`. Не используется в stream-one |
| `sessionIDKey` | Оба | packet-up, stream-up | Session ID Key | нет | Имя ключа session ID, если placement ≠ path |
| `sessionIDTable` | Оба | packet-up, stream-up | Session ID Table | да: `Base62` | Алфавит session ID |
| `sessionIDLength` | Оба | packet-up, stream-up | Session ID Length | да: `16-32` | Длина session ID |
| `seqPlacement` | Оба | packet-up | Sequence Placement | нет | Размещение sequence number: `path`, `header`, `cookie`, `query` |
| `seqKey` | Оба | packet-up | Sequence Key | нет | Имя ключа sequence, если placement ≠ path |
| `uplinkDataPlacement` | Клиент | packet-up | Uplink Data Placement | нет | Размещение данных upload: `body`, `header`, `cookie`, `query` |
| `uplinkDataKey` | Клиент | packet-up | Uplink Data Key | нет | Имя ключа данных, если placement ≠ body |
| `uplinkChunkSize` | Клиент | packet-up | Uplink Chunk Size | нет | Размер чанка при размещении в header/cookie |
| `noGRPCHeader` | Клиент | stream-up, stream-one | No gRPC Header | нет | Подавляет маскировку под gRPC |
| `xmux` | Клиент | packet-up, stream-up | XMUX (toggle) | да: `maxConcurrency=""`; `maxConnections="3"`; `cMaxReuseTimes=0`; `hMaxRequestTimes="600-900"`; `hMaxReusableSecs="1800-3000"`; `hKeepAlivePeriod=0` | Мультиплексирование H2/H3. `maxConcurrency: ""` — без лимита одновременных запросов на соединение; `maxConnections: "3"` — лимит соединений; `cMaxReuseTimes: 0` — без клиентского лимита переиспользований; `hMaxRequestTimes` и `hMaxReusableSecs` — диапазоны числа запросов и времени жизни соединения; `hKeepAlivePeriod: 0` — keepalive выключен. |
| `downloadSettings` | Клиент | stream-up | — (не в UI) | нет | Разделение upstream/downstream |
| `headers` | Клиент | Все | Headers | частично: `User-Agent=chrome`; остальное — нет | Произвольные заголовки запроса |

</details>

`sessionIDPlacement` и `sessionIDKey` намеренно не задаются: установщик оставляет default-размещение в path и меняет только таблицу и длину session ID.

## Благодарности

- [Akiyamov](https://github.com/Akiyamov/xray-vps-setup)
- [MHSanaei](https://github.com/MHSanaei/3x-ui)
- [API 3x-ui](https://documenter.getpostman.com/view/5146551/2sBXwnsBko)
- [Lampac NextGen](https://github.com/lampac-nextgen/lampac)
- [lxhao61](https://github.com/lxhao61/integrated-examples)
- [Xray-core](https://github.com/XTLS/Xray-core)
- [NotDev](https://github.com/EikeiDev/vless-xtls-converter)
- [Some examples of uses for Xray-core](https://github.com/XTLS/Xray-examples)
- [Browser Dialer](https://xtls.github.io/en/config/features/browser_dialer.html)
- [Xray Checker](https://xray-checker.kutovoy.dev/ru/)
- [Параметры транспортного уровня xhttp](https://wiki.metacubex.one/ru/config/proxies/transport/#xhttp-opts)
