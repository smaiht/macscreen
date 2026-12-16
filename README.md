# macscreen

Экран MacBook в браузере телефона через свой VPS, с управлением мышью и клавиатурой.

- Аппаратный H.264 (VideoToolbox), пиксели 1:1, зум на телефоне. Мак шлёт только видимый кусок экрана.
- Поток подстраивается под сеть: около 30 к/с даже при пинге 0.5 с, очередь не копится.
- Жесты: тап — клик, удержание — правый клик или перетаскивание, два пальца — скролл. Есть режим тачпада, живая клавиатура (буквы уходят на мак сразу) и кнопка `📋` для копирования буфера обмена мака на телефон.
- HTTP API `/api/*` для AI-агентов и скриптов по тому же туннелю (`Authorization: Bearer <PASSWORD>`): фоновое выполнение команд (`/api/exec`, без открытия терминала), скриншот экрана (`/api/screenshot`), ввод (`/api/input`), буфер обмена (`/api/clipboard`) и статус (`/api/status`).
- Один Swift-бинарник без зависимостей и одна страница на ванильном JS. На VPS только nginx: мак сам держит туннель `ssh -R`.

```
телефон ─https/wss─▶ nginx на VPS ─▶ 127.0.0.1:PORT ══ ssh -R ══▶ мак 127.0.0.1:PORT
```

## Что нужно
- Мак с Xcode или Command Line Tools (`xcode-select --install`).
- VPS на Ubuntu или Debian, вход по ssh-ключу (root или sudo без пароля).
- Домен или поддомен, A-запись которого смотрит на VPS.
- Телефон с браузером, где есть WebCodecs (Safari на iPhone).

## Установка
```sh
git clone <этот репо> macscreen && cd macscreen
cp .env.example .env     # заполнить: домен, VPS, пароль (openssl rand -hex 16)
./deploy.sh              # один раз: nginx и сертификат на VPS
./run.sh                 # сборка, QR для телефона, запуск
```
При первом запуске macOS попросит для Терминала доступ к записи экрана и «Универсальный доступ» (без него можно только смотреть). Выдать и перезапустить.

Телефоном отсканировать QR. Пароль сохранится в браузере, ссылку можно добавить «На экран Домой».

## Команды
- `./run.sh` — запуск. Закрыть окно или Ctrl+C — стоп.
- `./macscreen qr` / `./macscreen url` — ссылка с паролем для телефона.
- `./macscreen --local` — без туннеля, только `http://localhost:PORT`.
- `./macscreen --help` — остальное (`--fps`, `--quality`, `--no-awake`…).

## HTTP API для агента на VPS (или локально)
Все ручки `/api/*` требуют заголовок `Authorization: Bearer <PASSWORD>` (или `X-Password: <PASSWORD>`), работают и локально (`http://127.0.0.1:PORT`, в т.ч. прямо с VPS через туннель), и снаружи (`https://DOMAIN`).

```sh
# 1. Статус, размеры экрана и позиция курсора
curl -H "Authorization: Bearer $PASSWORD" http://127.0.0.1:8787/api/status

# 2. Выполнить команду в фоне (без окна Терминала; timeout до 300 с, убийство всей группы процессов)
curl -X POST -H "Authorization: Bearer $PASSWORD" -H "Content-Type: application/json" \
  -d '{"cmd":"ls -la ~/Desktop","timeout":30}' http://127.0.0.1:8787/api/exec

# 3. Скриншот экрана (jpeg/png, опционально crop x/y/w/h и maxWidth)
curl -H "Authorization: Bearer $PASSWORD" \
  "http://127.0.0.1:8787/api/screenshot?format=jpeg&maxWidth=1280" -o screen.jpg

# 4. Ввод (клики/текст/клавиши, не выкидывает зрителя с телефона)
curl -X POST -H "Authorization: Bearer $PASSWORD" -H "Content-Type: application/json" \
  -d '{"steps":[{"t":"click","x":500,"y":300,"b":0,"n":1},{"t":"wait","ms":200},{"t":"text","s":"hi","enter":true}]}' \
  http://127.0.0.1:8787/api/input

# 5. Буфер обмена мака (чтение / запись)
curl -H "Authorization: Bearer $PASSWORD" http://127.0.0.1:8787/api/clipboard
curl -X POST -H "Authorization: Bearer $PASSWORD" -H "Content-Type: application/json" \
  -d '{"text":"hello"}' http://127.0.0.1:8787/api/clipboard
```

## Безопасность
- Вход по паролю из `.env`. Попытки не ограничены, поэтому пароль должен быть длинным и случайным. У кого пароль, тот управляет маком.
- Пароль стоит в ссылке после `#`: браузер не отправляет его серверу, в логи nginx он не попадает.
- Мак и VPS слушают порт только на `127.0.0.1`, снаружи доступен лишь nginx по https.
- Пока macscreen запущен, мак не засыпает и не блокируется (`--no-awake` отключает).

Подробно — устройство, протокол, жесты, замеры и почему так сделано: [HANDOFF.md](HANDOFF.md).
