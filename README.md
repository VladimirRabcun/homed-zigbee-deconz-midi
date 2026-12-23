# HOMEd ZigBee: Яндекс Станция Миди (deCONZ)

В Яндекс Станции Миди есть встроенный ZigBee-модуль. Штатно им управляет стек Яндекса, но модуль можно забрать себе при помощи сервиса `zigbee_service` из проекта [pulsar](https://github.com/Morvex885/pulsar): он работает с радио напрямую и отдаёт сеть по deCONZ-совместимому протоколу (порт 6638).

Официальный _HOMEd ZigBee_ ([u236/homed-service-zigbee](https://github.com/u236/homed-service-zigbee)) поддерживает адаптеры `znp` (Z-Stack), `ezsp`, `zigate`, `zboss` — адаптера для pulsar в нём нет. Патч из этого репозитория добавляет такой адаптер (`deconz`), а установщик ставит на колонку сам _HOMEd_ и весь нужный ZigBee-обвяз.

> [!WARNING]
> Для установки нужен **root** на колонке — неофициально, на свой риск.
>
> Инструкция по получению root: [yandex-station-extended](https://github.com/Marker284/yandex-station-extended/blob/main/docs/start/root.md)
>
> После установки штатный ZigBee Яндекса отключается — в том числе для сценариев Алисы.

## Что ставится

Установщик разворачивает на колонке:

| Что | Где |
|-----|-----|
| Сервисы _HOMEd_: `homed-zigbee` (с адаптером `deconz`), `homed-web` и выбранные дополнительные | `/data/homed` |
| Сервис pulsar `zigbee_service` и прошивки радиомодуля `zigbee-coordinator.ybl`, `zigbee-router.ybl` | `/data/zigbee` |
| Скрипты ZigBee: `run.sh`, `start_coord.sh`, `rollback.sh`, `boot.sh` | `/data/zigbee` |
| HTTPS-хелпер для скачивания пакетов: `homed-https-get` | `/data/homed` |
| Автозапуск: init-хук `/etc/init.d/S96zzz-zigbee-rollback` | системный раздел |
| Копия исходного `quasar.cfg` | `/data/zigbee/quasar.cfg.before-zigbee` |

Доступные компоненты _HOMEd_ (по умолчанию — `zigbee,web`):

| Компонент | Описание |
|-----------|----------|
| `zigbee`  | _HOMEd ZigBee_ — работа с ZigBee-устройствами |
| `web`     | _HOMEd Web_ — веб-интерфейс, порт 8080 |
| `automation` | _HOMEd Automation_ — автоматизации |
| `custom`  | _HOMEd Custom_ — виртуальные устройства |
| `recorder` | _HOMEd Recorder_ — история в SQLite |
| `modbus`  | _HOMEd Modbus_ — устройства Modbus RTU/TCP |
| `display` | _HOMEd Display_ — панели openHASP |
| `mcp`     | _HOMEd MCP_ — MCP-сервер, порт 8086 |
| `cloud`   | _HOMEd Cloud_ — Алиса через homed.dev (нужен токен) |
| `camera`  | _HOMEd Camera_ — камеры через go2rtc (нужен внешний go2rtc) |

### Что происходит с ZigBee

1. Штатный ZigBee Яндекса отключается в `/system/vendor/quasar/quasar.cfg` (`zigbee.zbControl=false`, `iot.providers.Zigbee=false`). Перед правкой сохраняется копия `quasar.cfg`; если после загрузки колонки нет файла `/data/zigbee/ok`, `/etc/init.d/S96zzz-zigbee-rollback` возвращает конфиг обратно (`/data/zigbee/rollback.sh`).
2. Устройства `/dev/ttyS2` и `/dev/zigbee-tty` разводятся так, чтобы радио досталось `zigbee_service`, а не `maind` Яндекса.
3. `zigbee_service` запускается в роли координатора и открывает TCP-порт 6638.
4. Если в радиомодуле стоит другая прошивка (штатная Яндекс, роутерная и т. п.), `zigbee_service` при запуске сам прошивает её через загрузчик модуля (20–30 секунд), сверяя версию с `zigbee-coordinator.ybl` (`0x51094001`). Сеть ZigBee хранится в модуле и не теряется.

> [!NOTE]
> `zigbee_service` пишет лог в `/data/zigbee/zigbee_service.log`.
>
> - строка `coordinator: PAN 0x…, channel …` — координатор поднялся;
> - строка `flash failed_version=0` — не ошибка, а «прошивка совпала».

## Установка

### Автоматическая установка (Windows, PowerShell)

Колонка должна быть в той же сети, что и компьютер. `adb` (Android Platform Tools) скрипт скачает сам, если его нет в `PATH`.

```powershell
irm https://raw.githubusercontent.com/VladimirRabcun/homed-zigbee-deconz-midi/main/install-pc.ps1 | iex
```

При выборе состава `zigbee_service` ставится всегда и принимает через порт `6638` только одного клиента:

- **HOMEd ZigBee + HOMEd Web** — компоненты `zigbee,web` (по умолчанию); HOMEd подключается к `tcp://127.0.0.1:6638`.
- **ZHA / Zigbee2MQTT** — вариант «Только ZigBee-сервис для ZHA/Zigbee2MQTT» (`HOMED_COMPONENTS=zigbee-service`). В ZHA используйте `socket://<IP колонки>:6638` с радио **deCONZ**, в Zigbee2MQTT — `serial.port: tcp://<IP колонки>:6638` и `adapter: deconz`.

При первом подключении ZHA/Zigbee2MQTT создают новую сеть ZigBee; выбирайте клиент до сопряжения устройств.

Скрипт:

1. находит колонку в локальной сети (скан порта 5555; если Миди несколько — предложит выбрать);
2. если _HOMEd_ ещё не установлен — предлагает базовый состав (`HOMEd ZigBee + HOMEd Web` или `Только ZigBee-сервис для ZHA/Zigbee2MQTT`) и дополнительные компоненты;
3. если выбран HOMEd — сканирует MQTT-брокер (порт 1883), спрашивает хост, порт, логин, пароль и префикс. Для нового префикса по умолчанию предлагается `homed-midi-<суффикс hostname>`; занятость имени проверяется в брокере, при занятости скрипт сообщает об этом и предлагает ввести своё имя или оставить предложенное свободное;
4. для режима «только ZigBee-сервис» MQTT-настройки не запрашиваются;
5. скачивает `install.sh` и базовый `homed-midi-bundle.tar.gz` с GitHub, отправляет их на колонку через `adb push`, запускает установку и перезагружает колонку. На колонке `install.sh` скачивает пропатченный `homed-zigbee` из GitHub Release и `armhf`-пакеты остальных сервисов _HOMEd_ (включая `homed-common` и `homed-qt`) с `apt.homed.dev`; загрузка пакетов выполняется с автоповтором (до 3 попыток).

Если _HOMEd_ уже установлен, скрипт покажет список компонентов и версию и предложит:

```
1) Обновить (конфиги и базы сохранятся)
2) Добавить компоненты
3) Удалить HOMEd и ZigBee с колонки
0) Выход
```

> [!NOTE]
> `homed-midi-bundle.tar.gz` — базовый комплект: `zigbee/zigbee_service`, прошивки `zigbee/*.ybl`, HTTPS-хелпер `homed-https-get`, хелпер проверки MQTT-префикса `homed-mqtt-check`, утилита `zstd` с библиотеками для распаковки `.deb` на колонке.
>
> `homed-zigbee` скачивается из GitHub Release (`releases/latest`) этого репозитория, остальные сервисы _HOMEd_ и Qt — из `apt.homed.dev` (`armhf .deb`). Установщик раскладывает _HOMEd_ в `/data/homed`, создаёт конфиги только отсутствующих компонентов (существующие не изменяет) и настраивает автозапуск через `/data/zigbee/boot.sh`.

### Обновление

Повторный запуск установщика выполняет обновление: он загружает свежий `homed-zigbee` из последнего GitHub Release и свежие `armhf .deb` с `apt.homed.dev`, заменяет бинарники и share-файлы; конфиги и базы не трогаются, состав компонентов сохраняется (список хранится в `/data/homed/components.txt`). Повторный запуск обновляет выбранные компоненты. После успешного обновления через Windows-установщик колонка перезагружается, даже если версии компонентов не изменились.

### Удаление

- в меню установщика: пункт `3) Удалить HOMEd и ZigBee с колонки`.

Скрипт останавливает сервисы, восстанавливает исходный `quasar.cfg` и `/dev/ttyS2`, удаляет `/data/homed`, `/data/zigbee`, `/data/share`, init-хук и временные файлы. Повторный запуск на уже очищенной колонке безопасен.

### Обновление комплекта

Бинарники остальных сервисов _HOMEd_ установщик загружает напрямую с `apt.homed.dev`. `homed-zigbee` собирается автоматически: GitHub Actions ([`.github/workflows/build-homed-zigbee.yml`](.github/workflows/build-homed-zigbee.yml)) по расписанию (ежедневно в 04:00 UTC) проверяет последний релиз `u236/homed-service-zigbee` и последний тег `u236/homed-service-common`. Если релиза `zigbee-v<версия>` в нашем репозитории ещё нет, workflow применяет `homed-zigbee-midi-deconz.patch`, собирает armhf-бинарник и публикует GitHub Release с ассетами `homed-zigbee-linux-armhf`, архивом, версией и sha256. Если релиз уже есть, сборка пропускается.

Базовый `homed-midi-bundle.tar.gz` содержит `zigbee_service`, прошивки, helper-скрипты и `zstd`; его обновляют при изменении состава pulsar-ассетов или helper-скриптов.

## Что дальше?

Для варианта HOMEd откройте веб-интерфейс `http://<IP колонки>:8080` (логин `homed`, пароль `homed`) и добавьте устройства в сеть ZigBee через _HOMEd Web_ ([ZigBee: Команды](https://wiki.homed.dev/zigbee/commands/)).

Состояние сервисов и устройств смотрите в `/data/homed/stdout.log` и `/data/homed/homed.log`.

Для варианта Zigbee2MQTT/ZHA сопрягайте устройства в интерфейсе выбранного клиента.

## Что внутри патча

`homed-zigbee-midi-deconz.patch` содержит:

| Файл | Что сделано |
|------|-------------|
| `deconz.cpp`, `deconz.h` | новый адаптер deCONZ поверх интерфейса `Adapter` из `homed-service-common`; протокол — deCONZ-совместимый (dresden elektronik, как у ConBee/RaspBee) |
| `adapter.h` | добавлен виртуальный `busy()` (по умолчанию `false`): `handleRequests` проверяет, занят ли адаптер, и откладывает новый запрос до завершения предыдущего; deCONZ переопределяет метод, остальные адаптеры не меняют поведение |
| `zigbee.cpp` | подключение адаптера `deconz` в списке адаптеров (`case 4: new Deconz(...)`) |
| `homed-zigbee.pro` | `deconz.h` / `deconz.cpp` в `HEADERS`/`SOURCES` |

Патч применяется на чистое дерево без конфликтов (`patch -p1`).

## Конфигурация

Установщик пишет `homed-zigbee.conf`; секция `[zigbee]` отличается от штатной:

| Параметр | Значение | Описание |
|----------|----------|----------|
| `adapter` | `deconz` | тип адаптера |
| `port` | `tcp://127.0.0.1:6638` | адрес deCONZ-сервера (`zigbee_service` на этой же колонке) |
| `baudrate` | `115200` | не используется адаптером (сеть, а не UART) |
| `panid`, `channel` | `0x4660`, `11` | используются только при первой настройке сети; дальше сеть хранится в модуле |
| `reset` | `soft` | мягкий сброс координатора |
| `write` | `false` | запись параметров в координатор выключена |

Остальные секции (`[log]`, `[mqtt]`, `[homeassistant]`, `[default]`, `[device]`, `[gpio]`, `[security]`, `[debug]`) — как у официального _HOMEd ZigBee_, см. [ZigBee: Конфигурация](https://wiki.homed.dev/zigbee/configuration/).

## Сторонние компоненты

| Компонент | Автор и лицензия | Что используется |
|-----------|------------------|------------------|
| _HOMEd ZigBee_ и сервисы _HOMEd_ | [u236/homed-service-zigbee](https://github.com/u236/homed-service-zigbee), GPL-3.0 | исходники, к которым применяется патч; `homed-zigbee` — GitHub Release этого репозитория, остальные сервисы — пакеты из `apt.homed.dev`; описания устройств `share/homed-zigbee/*.json` и `share/homed-mcp/*.json` |
| pulsar | [Morvex885/pulsar](https://github.com/Morvex885/pulsar) v0.9.0, AGPL-3.0-only | прошивки радиомодуля `zigbee-coordinator.ybl` / `zigbee-router.ybl` (без изменений, SHA256 `ab621e2f…` / `17372391…`) и библиотека `pulsar-zigbee`, из которой собран `zigbee_service`. Наша часть — только `zigbee_service.rs` (`main` поверх их крейта) |
| deCONZ | dresden elektronik | протокол обмена (ConBee/RaspBee), формат сообщений в `deconz.cpp` |
| Qt 5.15 | LGPL-3.0 | библиотеки `libQt5*.so` и плагин `libqsqlite.so` из пакета `homed-qt` (`apt.homed.dev`) |

## Лицензия

GPL-3.0 (как у _HOMEd ZigBee_); `zigbee_service.rs` — AGPL-3.0-only (производная от pulsar).
