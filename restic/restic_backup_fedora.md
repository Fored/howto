# Restic backup Fedora → TrueNAS SCALE

Эта инструкция описывает текущую схему автоматического резервного копирования Fedora на TrueNAS SCALE через Restic REST Server.

## 1. Схема

```text
Fedora
  ↓
restic
  ↓ HTTP
Restic REST Server на TrueNAS SCALE
  ↓
ZFS dataset: mainpool/restic
```

Репозиторий пользователя:

```text
rest:http://192.168.1.191:30248/backup/dmitry
```

Каталог на Fedora, который бэкапится:

```text
/mnt/D/for_backup
```

## 2. Установка restic на Fedora

```bash
sudo dnf install restic
```

Проверка:

```bash
restic version
```

## 3. Пароли

Создать каталог:

```bash
mkdir -p ~/.config/restic
chmod 700 ~/.config/restic
```

Пароль пользователя `backup` на Restic REST Server:

```bash
nano ~/.config/restic/rest-server-password
```

В файл записать только пароль одной строкой.

Пароль шифрования restic-репозитория:

```bash
nano ~/.config/restic/repository-password
```

В файл записать только пароль одной строкой.

Ограничить права:

```bash
chmod 600 ~/.config/restic/rest-server-password
chmod 600 ~/.config/restic/repository-password
```

**Важно:** пароль `repository-password` нельзя терять. Без него резервные копии restic расшифровать нельзя.

## 4. Инициализация репозитория

В текущей shell-сессии:

```bash
export RESTIC_REPOSITORY="rest:http://192.168.1.191:30248/backup/dmitry"
export RESTIC_REST_USERNAME="backup"
export RESTIC_REST_PASSWORD="$(cat "$HOME/.config/restic/rest-server-password")"
export RESTIC_PASSWORD_FILE="$HOME/.config/restic/repository-password"
```

Первичная инициализация:

```bash
restic init
```

Проверка:

```bash
restic snapshots
```

## 5. Ручной backup

```bash
restic backup /mnt/D/for_backup
```

Проверка snapshots:

```bash
restic snapshots
```

Проверка репозитория:

```bash
restic check
```

## 6. Восстановление

Посмотреть содержимое snapshot:

```bash
restic ls latest
```

Восстановить весь последний snapshot:

```bash
mkdir -p /tmp/restic-restore
restic restore latest --target /tmp/restic-restore
```

Восстановить отдельный файл или каталог:

```bash
restic restore latest   --target /tmp/restic-restore   --include /путь/в/snapshot
```

## 7. Скрипт автоматического backup

Файл:

```text
~/.local/bin/restic-backup
```

Создание:

```bash
mkdir -p ~/.local/bin
nano ~/.local/bin/restic-backup
```

Содержимое:

```bash
#!/bin/bash

set -u

SOURCE="/mnt/D/for_backup"

export RESTIC_REPOSITORY="rest:http://192.168.1.191:30248/backup/dmitry"
export RESTIC_REST_USERNAME="backup"
export RESTIC_REST_PASSWORD="$(cat "$HOME/.config/restic/rest-server-password")"
export RESTIC_PASSWORD_FILE="$HOME/.config/restic/repository-password"

# Если диск D не смонтирован — ничего не делаем.
if ! mountpoint -q /mnt/D; then
    exit 0
fi

# Получаем snapshots.
# Если TrueNAS выключен, rest-server не запущен или repository недоступен —
# просто выходим.
SNAPSHOTS="$(
    restic snapshots         --host "$(hostname)"         --path "$SOURCE"         --json 2>/dev/null
)" || exit 0

# Сколько секунд прошло с последнего snapshot этого каталога.
LAST_AGE="$(
    printf '%s' "$SNAPSHOTS" |
    python3 -c '
import json
import sys
from datetime import datetime, timezone

data = json.load(sys.stdin)

if not data:
    sys.exit(0)

latest = max(
    datetime.fromisoformat(s["time"].replace("Z", "+00:00"))
    for s in data
)

print(int((datetime.now(timezone.utc) - latest).total_seconds()))
'
)"

# Если backup был менее 12 часов назад — ничего не делаем.
if [[ -n "$LAST_AGE" ]] && (( LAST_AGE < 43200 )); then
    exit 0
fi

restic backup "$SOURCE"
```

Сделать исполняемым:

```bash
chmod +x ~/.local/bin/restic-backup
```

Ручной тест:

```bash
~/.local/bin/restic-backup
```

Отладочный запуск:

```bash
bash -x ~/.local/bin/restic-backup
```

Логика скрипта:

```text
раз в час systemd запускает скрипт
    ↓
смонтирован ли /mnt/D?
    нет → выход
    да
    ↓
доступен ли restic repository?
    нет → выход
    да
    ↓
прошло ли 12 часов с предыдущего backup?
    нет → выход
    да → restic backup
```

## 8. systemd user service

Создать каталог:

```bash
mkdir -p ~/.config/systemd/user
```

Файл:

```text
~/.config/systemd/user/restic-backup.service
```

Содержимое:

```ini
[Unit]
Description=Restic backup

[Service]
Type=oneshot
ExecStart=%h/.local/bin/restic-backup
```

## 9. systemd timer

Файл:

```text
~/.config/systemd/user/restic-backup.timer
```

Содержимое:

```ini
[Unit]
Description=Check Restic backup hourly

[Timer]
OnBootSec=10min
OnUnitActiveSec=1h
Persistent=true

[Install]
WantedBy=timers.target
```

Применить конфигурацию:

```bash
systemctl --user daemon-reload
systemctl --user enable --now restic-backup.timer
```

Проверить таймер:

```bash
systemctl --user list-timers
systemctl --user status restic-backup.timer
```

Ручной запуск через systemd:

```bash
systemctl --user start restic-backup.service
```

Посмотреть журнал:

```bash
journalctl --user -u restic-backup.service
```

## 10. Очистка старых snapshots

Пример политики хранения:

```bash
restic forget   --keep-daily 7   --keep-weekly 4   --keep-monthly 12   --dry-run
```

Сначала использовать `--dry-run`, чтобы посмотреть, что будет удалено.

Когда политика проверена:

```bash
restic forget   --keep-daily 7   --keep-weekly 4   --keep-monthly 12   --prune
```

`forget` удаляет лишние точки восстановления, а `prune` физически освобождает блоки, которые больше ни одному snapshot не нужны.

## 11. TrueNAS

Текущая схема на TrueNAS SCALE:

```text
mainpool/restic
```

Приложение:

```text
Restic REST Server
```

Настройки:

```text
Private Repositories: ON
No Authentication: OFF
```

Пользователь:

```text
backup
```

Порт:

```text
30248
```

Host Path:

```text
/mnt/mainpool/restic
```

Репозитории планируется разделять по владельцам данных:

```text
/backup/dmitry
/backup/wife
```

## 12. ZFS snapshots

Дополнительно стоит настроить periodic snapshots dataset:

```text
mainpool/restic
```

Это отдельный уровень защиты:

```text
restic snapshots
    → история пользовательских файлов

ZFS snapshots
    → история самого restic-репозитория
```

Например, можно хранить ZFS snapshots этого dataset 7–14 дней.

## 13. Важные замечания

- Restic backup — не синхронизация. Если файл удалить на ПК, он останется в старых snapshots.
- Данные в repository restic зашифрованы.
- Пароль restic-репозитория нужно хранить отдельно и надёжно.
- Restic REST Server — только транспорт до repository.
- Если TrueNAS выключен, автоматический скрипт просто завершится без ошибки.
- Когда TrueNAS будет включён, ближайший запуск timer сделает backup, если предыдущий старше 12 часов.
- ZFS RAID/snapshots не заменяют вторую физическую копию. Для защиты от полной потери NAS нужен внешний диск, другой NAS или другое независимое хранилище.
