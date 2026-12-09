# WireGuard через GOST (TCP/TLS) на двух Fedora

## Назначение

Эта инструкция описывает **надстройку GOST v3 над уже настроенным WireGuard**. Она не заменяет существующие ключи, IP-адреса и маршруты WireGuard.

Исходная ситуация: офисный ПК находится за NAT без публичного IP, дома есть публичный IP и проброс портов. Прямой UDP-транспорт WireGuard нестабилен. GOST передаёт UDP-пакеты WireGuard через исходящее **TCP/TLS** соединение из офиса домой.

Проверенная конфигурация (27.10.2026): GOST **v3.3.1**, Fedora на обеих сторонах, `500/500` ping без потерь, RTT min/avg/max `23.520/34.400/62.580 ms`. SSH и VNC работают. Настройка **`keepAlive: true` и `ttl: 60s` критична**: без неё наблюдались потери и большие задержки.

## Схема и параметры

```text
ОФИС (Fedora, за NAT)                       ИНТЕРНЕТ                    ДОМ (Fedora)
WireGuard wg-home                                                         WireGuard wg-home
  Peer Endpoint=127.0.0.1:51822                                           ListenPort=51821/UDP
        |                                                                       ^
        v                                                                       |
GOST UDP listener 127.0.0.1:51822 -> GOST SOCKS5+TLS клиент ==TCP/1080==> GOST SOCKS5+TLS сервер
                                                                          192.168.1.127:1080
                                                                                |
                                                                         UDP 127.0.0.1:51821
```

| Параметр | Значение |
| --- | --- |
| Домашний LAN IP | `192.168.1.127` (заменить при необходимости) |
| Домашний GOST | `192.168.1.127:1080/TCP` |
| Проброс домашнего роутера | внешний `1080/TCP` → `192.168.1.127:1080/TCP` |
| Домашний WireGuard | `wg-home`, `51821/UDP` |
| Офисный GOST | `127.0.0.1:51822/UDP` |
| Офисный WireGuard | peer `Endpoint = 127.0.0.1:51822` |
| Имя TLS-сервера | `gost-home` (SAN: `DNS:gost-home`) |
| Аутентификация GOST | SOCKS5, уникальные имя пользователя и пароль |

> **Безопасность:** внешне доступный GOST в этой схеме — SOCKS5-сервер. Не оставляйте тестовый пароль. Шифрование TLS защищает соединение, но SOCKS5 сам по себе допускает проксирование различных направлений: для постоянной работы желательно ограничить возможности прокси правилами GOST и/или сетевой фильтрацией. Если публичный IP офиса не фиксирован, ограничение по IP может быть неудобно. Закрывайте неиспользуемые пробросы. Не копируйте `key.pem` на офисный ПК.

## 0. Предусловия

- На обеих машинах уже работает WireGuard (`wg-home`); дома он слушает `51821/UDP`.
- Есть доступ к домашней Fedora и возможность пробросить TCP-порт на роутере.
- Выполнен резервный экспорт конфигурации WireGuard (например, `sudo cp -a /etc/wireguard/wg-home.conf /etc/wireguard/wg-home.conf.bak` на соответствующем узле).
- Из офиса доступен домашний публичный IP по TCP.
- В примерах путь GOST — `/usr/bin/gost`; проверить через `command -v gost`.

## 1. Установка GOST

Установить на **обеих Fedora** GOST **v3.3.1** из официального репозитория релизов проекта, предварительно проверив опубликованный файл и его контрольную сумму/подпись, если доступны. Для существующей установки:

```bash
gost -V
command -v gost
```

Ожидается `gost v3.3.1` и `/usr/bin/gost`. **Не следует слепо подставлять непроверенный URL RPM-файла:** название и доступность пакета проверяют на странице релиза: <https://github.com/go-gost/gost/releases>.

## 2. ДОМ: TLS-сертификат

Для TLS используется самоподписанный сертификат с SAN `DNS:gost-home`. При повторной настройке **создавайте новый ключ и сертификат**, а офису передавайте только публичный `cert.pem`.

```bash
mkdir -p ~/gost
cd ~/gost
openssl req -x509 -newkey rsa:3072 \
  -keyout key.pem -out cert.pem \
  -sha256 -days 365 -noenc \
  -subj '/CN=gost-home' \
  -addext 'subjectAltName=DNS:gost-home'
chmod 600 key.pem
openssl x509 -in cert.pem -noout -ext subjectAltName
```

Ожидается `DNS:gost-home`. Установить файлы для systemd:

```bash
sudo install -d -m 700 /etc/gost
sudo install -m 644 ~/gost/cert.pem /etc/gost/cert.pem
sudo install -m 600 ~/gost/key.pem /etc/gost/key.pem
```

## 3. ДОМ: `/etc/gost/config.yaml`

```yaml
services:
  - name: wireguard-tunnel
    addr: "192.168.1.127:1080"
    handler:
      type: socks5
      auth:
        username: wguser
        password: "ЗАМЕНИ_НА_СИЛЬНЫЙ_ПАРОЛЬ"
      metadata:
        udp: true
        notls: true
    listener:
      type: tls
      tls:
        certFile: /etc/gost/cert.pem
        keyFile: /etc/gost/key.pem
```

`notls: true` здесь относится к внутреннему режиму SOCKS5; внешняя защита реализована `listener.type: tls`. Этот YAML повторяет **работавшую домашнюю конфигурацию**. Защитить файл:

```bash
sudo chown root:root /etc/gost/config.yaml
sudo chmod 600 /etc/gost/config.yaml
```

Проверка TLS после запуска сервиса:

```bash
sudo openssl s_client -connect 192.168.1.127:1080 \
  -servername gost-home -CAfile /etc/gost/cert.pem \
  -verify_hostname gost-home </dev/null 2>&1 | grep 'Verify return code'
```

Ожидается `Verify return code: 0 (ok)`. Используем `sudo`, так как каталог `/etc/gost` имеет права `700`.

## 4. ДОМ: systemd

Файл `/etc/systemd/system/gost.service`:

```ini
[Unit]
Description=GOST TCP/TLS transport for WireGuard
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=root
ExecStart=/usr/bin/gost -C /etc/gost/config.yaml
Restart=always
RestartSec=3
LimitNOFILE=65535
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
```

```bash
sudo systemd-analyze verify /etc/systemd/system/gost.service
sudo systemctl daemon-reload
sudo systemctl enable --now gost.service
systemctl status gost.service --no-pager
sudo ss -ltnp 'sport = :1080'
```

Если до этого GOST уже запущен вручную, **остановить старый процесс** перед `enable --now`: порт не может слушаться одновременно двумя процессами.

На роутере настроить проброс `1080/TCP` → `192.168.1.127:1080/TCP`. Проверить зону firewalld: `sudo firewall-cmd --get-active-zones`. В использованной конфигурации зона `FedoraWorkstation` уже разрешала TCP-порты `1025-65535`, так что отдельное правило на 1080 не требовалось; в иной зоне это может отличаться.

## 5. ОФИС: сертификат домашнего сервера

Перенести **только** домашний `cert.pem`, предпочтительно по уже доверенному каналу. Например, если SSH на домашнюю Fedora доступен:

```bash
mkdir -p ~/gost
# При наличии доступного SSH: scp -P <SSH_PORT> user@<HOME_PUBLIC_IP>:~/gost/cert.pem ~/gost/
sudo install -d -m 700 /etc/gost
sudo install -m 644 ~/gost/cert.pem /etc/gost/cert.pem
openssl x509 -in ~/gost/cert.pem -noout -subject -ext subjectAltName
```

При первичной передаче дополнительно сравнить SHA-256 fingerprint сертификата на обеих машинах, например `openssl x509 -in ... -noout -fingerprint -sha256`. Имя SAN должно быть `DNS:gost-home`.

## 6. ОФИС: `/etc/gost/config.yaml`

```yaml
services:
  - name: wireguard-tunnel
    addr: "127.0.0.1:51822"
    handler:
      type: udp
      chain: chain-0
    listener:
      type: udp
      metadata:
        keepAlive: true
        ttl: 60s
    forwarder:
      nodes:
        - name: wireguard-home
          addr: "127.0.0.1:51821"

chains:
  - name: chain-0
    hops:
      - name: hop-0
        nodes:
          - name: home
            addr: "HOME_PUBLIC_IP:1080"
            connector:
              type: socks5
              auth:
                username: wguser
                password: "ТОТ_ЖЕ_ПАРОЛЬ_ЧТО_ДОМА"
            dialer:
              type: tls
              tls:
                secure: true
                serverName: gost-home
                caFile: /etc/gost/cert.pem
```

Заменить `HOME_PUBLIC_IP` и пароль. Важно: `chain: chain-0` принадлежит **`handler`**, не `listener`. Иначе сервис может успешно запуститься, но UDP не достигнет дома. Обязательно сохранить `keepAlive: true` и `ttl: 60s`: именно это исправило задержки и потери в тестах.

```bash
sudo chown root:root /etc/gost/config.yaml
sudo chmod 600 /etc/gost/config.yaml
```

## 7. ОФИС: systemd

Установить тот же unit `/etc/systemd/system/gost.service`, что и на домашней Fedora (раздел 4), затем:

```bash
sudo systemd-analyze verify /etc/systemd/system/gost.service
sudo systemctl daemon-reload
sudo systemctl enable --now gost.service
systemctl status gost.service --no-pager
sudo ss -lunp 'sport = :51822'
```

При уже работающем ручном GOST сначала остановить его. Если терминал с ручным процессом потерян:

```bash
sudo ss -lunp 'sport = :51822'
# Найти pid=... в выводе и выполнить:
sudo kill -TERM <PID>
```

Не использовать без необходимости `pkill gost` / `killall gost`.

## 8. ОФИС: Endpoint WireGuard

В **существующей** конфигурации `/etc/wireguard/wg-home.conf` у домашнего `[Peer]`:

```ini
Endpoint = 127.0.0.1:51822
PersistentKeepalive = 25
```

Другие настройки WireGuard оставить как были. Если интерфейс уже поднят, обновить Endpoint без перезапуска (при **единственном peer**):

```bash
PEER=$(sudo wg show wg-home peers | head -n 1)
sudo wg set wg-home peer "$PEER" endpoint 127.0.0.1:51822 persistent-keepalive 25
```

На **домашней** Fedora конфигурацию WireGuard для этой надстройки менять не потребовалось. Домашний WireGuard автоматически изучает адрес peer из валидного входящего пакета, обычно как локальный UDP-адрес GOST. Если после перезапуска на домашней стороне указан старый `Endpoint`, его необходимо оценить отдельно.

**Важно для маршрутизации:** поскольку GOST подключается к публичному IP дома, этот адрес должен оставаться достижимым через обычное интернет-подключение, а не маршрутизироваться обратно в WireGuard. При full-tunnel `AllowedIPs = 0.0.0.0/0` потребуется отдельный маршрут/исключение для домашнего публичного IP. Для текущего split-tunnel такой проблемы может не быть.

## 9. Проверки

На офисной Fedora:

```bash
systemctl is-active gost.service
sudo ss -lunp 'sport = :51822'
sudo wg show wg-home endpoints
ping -i 0.2 -c 100 10.0.0.2
```

На домашней Fedora:

```bash
systemctl is-active gost.service
sudo ss -ltnp 'sport = :1080'
sudo wg show wg-home listen-port
```

Тест UDP без переключения WireGuard (при необходимости):

```bash
# На домашней Fedora:
sudo tcpdump -ni lo -nn -A 'udp dst port 51821 and udp[4:2] = 23'
# На офисной Fedora:
echo 'GOST-YAML-TEST' | socat -u - UDP4-DATAGRAM:127.0.0.1:51822
```

Тестовый пакет содержит 15 байт данных вместе с переводом строки; фильтр `udp[4:2] = 23` учитывает 8-байтный UDP-заголовок. Не отправляйте тестовые пакеты на 51821 слишком часто — они не являются корректными пакетами WireGuard.

При проблемах:

```bash
sudo journalctl -u gost.service -n 100 --no-pager
sudo systemctl status gost.service --no-pager
sudo wg show wg-home
```

Проверить, что сертификат ещё действителен: `openssl x509 -in /etc/gost/cert.pem -noout -dates`. После обновления сертификата обновить его копию в офисе и перезапустить GOST поочерёдно.

## 10. Откат

Если GOST недоступен, **в офисе** вернуть домашнему WireGuard-peer прежний публичный `Endpoint = <HOME_PUBLIC_IP>:<WG_UDP_PORT>` (в рабочем интерфейсе через `wg set` и в `/etc/wireguard/wg-home.conf`). Для отката желательно заранее сохранить исходный endpoint и исходную конфигурацию. Затем можно остановить GOST:

```bash
sudo systemctl stop gost.service
```

Не отключайте возможность альтернативного управления до проверки после перезагрузки. Изменения `wg set` в рабочем интерфейсе не всегда сохраняются в постоянной конфигурации; обратное также верно: редактирование файла не меняет уже запущенный интерфейс до применения конфигурации.

## 11. Что важно помнить

- Решение основано на **настоящем TCP/TLS**, не FakeTCP; оно помогло там, где обычный UDP терял ~78% пакетов.
- Из-за вложения TCP в TCP при других сетевых условиях могут возникать задержки и просадки скорости. Проверяйте SSH, VNC и передачу файлов, а не только ping.
- Внешний TCP-порт `1080` и TLS сами по себе не обеспечивают нераспознаваемость DPI и не гарантируют работоспособность при будущих ограничениях.
- Для повторения с новой версией GOST проверьте синтаксис параметров и YAML по актуальной документации: <https://gost.run/>.
