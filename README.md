# Мониторинг транков FreePBX 14 через Zabbix agent

Скрипт и шаблон для мониторинга состояния транков на сервере телефонии
(FreePBX 14.0.16.11 / Asterisk 13) с помощью классического **Zabbix agent** (`zabbix_agentd`)
и **Zabbix server 6.0**.

## Состав

| Файл | Назначение |
|------|------------|
| `asterisk_trunks.sh` | Скрипт сбора данных, выводит JSON по всем транкам |
| `userparameter_asterisk_trunks.conf` | UserParameter для агента |
| `template_asterisk_freepbx_trunks.yaml` | Шаблон Zabbix 6.0 (LLD, элементы, триггеры) |

## Как это работает

1. Список транков берётся из БД FreePBX (таблица `trunks`). Параметры подключения
   скрипт читает из `/etc/freepbx.conf`.
2. Состояние определяется по CLI Asterisk:
   - **chan_sip**: `sip show registry`, `sip show peers`
   - **PJSIP**: `pjsip show registrations`, `pjsip show contacts`
   - **IAX2**: `iax2 show peers`
   - активные каналы: `core show channels concise`
3. Если у транка есть регистрация, статус определяется по ней. Если регистрации нет
   (авторизация по IP), статус определяется по qualify.
4. Агент раз в минуту отдаёт один JSON (`asterisk.trunks.get`). Обнаружение транков и
   все метрики в Zabbix строятся на зависимых элементах из этого JSON, поэтому нагрузка
   на Asterisk минимальна.

### Значения статуса

| Значение | Смысл |
|----------|-------|
| 0 | Down: не зарегистрирован или недоступен |
| 1 | Up: Registered или qualify OK |
| 2 | Unknown: qualify выключен, нет данных, тип транка не поддерживается |
| 3 | Disabled: транк отключён в FreePBX |

### Метрики на каждый транк

- `asterisk.trunk.status[<channelid>]`: числовой статус
- `asterisk.trunk.state[<channelid>]`: текстовое состояние (Registered, Rejected, Unreachable, Avail и т.д.)
- `asterisk.trunk.latency[<channelid>]`: задержка qualify, мс
- `asterisk.trunk.calls[<channelid>]`: число активных каналов

## Требования

- FreePBX 14 (Asterisk 13), доступ root к серверу
- Zabbix agent 1 (`zabbix_agentd`) 6.0 или совместимый, режим passive
- Zabbix server 6.0
- Клиент `mysql`, `sudo`, `awk`, `sed`, `timeout` (на FreePBX есть по умолчанию)

## Установка

### 1. Скрипт

```bash
mkdir -p /etc/zabbix/scripts
cp asterisk_trunks.sh /etc/zabbix/scripts/
chown root:root /etc/zabbix/scripts/asterisk_trunks.sh
chmod 750 /etc/zabbix/scripts/asterisk_trunks.sh
```

### 2. UserParameter

```bash
cp userparameter_asterisk_trunks.conf /etc/zabbix/zabbix_agentd.d/
```

В `/etc/zabbix/zabbix_agentd.conf` увеличьте таймаут (по умолчанию 3 с мало):

```
Timeout=30
```

### 3. sudo

Скрипту нужен root: он читает `/etc/freepbx.conf` и подключается к CLI Asterisk.
Создайте файл `/etc/sudoers.d/zabbix_asterisk` с правами `440`:

```
Defaults:zabbix !requiretty
zabbix ALL=(root) NOPASSWD: /etc/zabbix/scripts/asterisk_trunks.sh
```

Скрипт должен принадлежать root и не быть доступным на запись пользователю `zabbix`.

### 4. Перезапуск и проверка

```bash
systemctl restart zabbix-agent

# таблица для ручной проверки (от root)
/etc/zabbix/scripts/asterisk_trunks.sh table

# JSON так, как его увидит агент
sudo -u zabbix sudo -n /etc/zabbix/scripts/asterisk_trunks.sh

# с Zabbix-сервера
zabbix_get -s <ip_pbx> -k asterisk.trunks.get
```

Пример вывода `table`:

```
NAME                     TECH   STATUS CALLS  LAT_MS   DISABL STATE
ProvA                    sip    1      1      23       off    Registered
ProvB                    sip    0      0      -1       off    Unreachable
PjTrunk                  pjsip  0      1      12.345   off    Rejected
```

### 5. Zabbix server

1. *Data collection → Templates → Import*: загрузите `template_asterisk_freepbx_trunks.yaml`.
2. Привяжите шаблон **Asterisk FreePBX Trunks by Zabbix agent** к хосту АТС.
3. Через 1-2 минуты в *Latest data* появятся элементы по каждому транку.

## Триггеры

| Триггер | Важность | Условие |
|---------|----------|---------|
| `Asterisk: Trunk X is down` | High | статус 0 три проверки подряд (около 3 минут) |
| `Asterisk: Trunk X high latency` | Warning | задержка выше `{$TRUNK.LATENCY.WARN}` три проверки подряд; зависит от триггера «is down» |
| `Asterisk: no data about trunks for 5 minutes` | Warning | нет данных от мастер-элемента |

## Макросы шаблона

| Макрос | По умолчанию | Описание |
|--------|--------------|----------|
| `{$TRUNK.LATENCY.WARN}` | `500` | Порог задержки qualify, мс |
| `{$TRUNK.LLD.FILTER.NAME.MATCHES}` | `.*` | Regex: какие транки обнаруживать |
| `{$TRUNK.LLD.FILTER.NAME.NOT_MATCHES}` | `^$` | Regex: какие транки исключить |

Макросы можно переопределять на уровне хоста, например исключить тестовый транк:
`{$TRUNK.LLD.FILTER.NAME.NOT_MATCHES}` = `^test.*`.

## Диагностика

| Симптом | Что проверить |
|---------|---------------|
| Мастер-элемент Unsupported: `ZBX_NOTSUPPORTED: script must be run as root` | Не настроен sudo или путь в UserParameter не совпадает с sudoers |
| `ZBX_NOTSUPPORTED: asterisk is not running or CLI is unavailable` | Asterisk остановлен или недоступен CLI |
| `ZBX_NOTSUPPORTED: cannot read trunks from FreePBX database` | Проверьте `/etc/freepbx.conf` и подключение к БД: `mysql -u <user> -p asterisk` |
| `Timeout while executing a shell script` | Увеличьте `Timeout` в `zabbix_agentd.conf` (до 30) |
| Состояние `Registry entry not found; peer: ...` | Скрипт не смог сопоставить транк со строкой `sip show registry`; статус взят по qualify. Сравните register-строку транка с выводом `sip show registry` |
| Состояние `Registration not found; contact: ...` | Для PJSIP-транка не найден объект регистрации в `pjsip show registrations`; проверьте имя объекта (ожидается `<channelid>` или `<channelid>-reg`) |
| Статус 2 `Unmonitored` / `NonQual` | Qualify выключен. Включите qualify в настройках транка |
| Статус 2 `Unsupported tech: ...` | Тип транка (DAHDI, custom) не поддерживается. Добавьте обработку в `case "$tech"` скрипта |
| Новый транк не появился | Обнаружение выполняется по расписанию мастер-элемента; проверьте фильтр `{$TRUNK.LLD.FILTER.NAME.*}` |
| Удалённый транк остался | Потерянные ресурсы удаляются через 7 дней (lifetime в LLD) |

## Ограничения

- Отключённые в FreePBX транки получают статус 3, триггеры на них не срабатывают.
- Скрипт опрашивает `sip show peers` целиком, на АТС с очень большим числом расширений это занимает заметное время. В этом случае увеличьте интервал мастер-элемента.
- Скрипт проверен на заглушках вывода Asterisk и MySQL. На реальной АТС сначала запустите `asterisk_trunks.sh table` и сверьте результат с `sip show registry` / `pjsip show registrations`.
