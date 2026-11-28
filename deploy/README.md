# Деплой на sg-files-prod (Hetzner)

Второй сайт на уже существующем сервере `sg-files-prod` (78.47.166.130),
без своего домена — через бесплатный псевдодомен
[sslip.io](https://sslip.io): `78-47-166-130.sslip.io` резолвится сам в
78.47.166.130.

Уже работает старая схема (pm2 под root, деплой из GitHub Actions по SSH)? Сразу к
разделу [«Миграция со старой схемы»](#миграция-со-старой-схемы).

## Модель прав

| Что | Где | Владелец, права | Кто может писать |
|---|---|---|---|
| Код, `node_modules/`, `dist/`, `server/dist/` | `/var/www/calorie-tracker` | `caldeploy`, 755 | только деплой |
| Секреты backend (`ANTHROPIC_API_KEY`, `AUTH_*`) | `/etc/calorie-tracker/server.env` | `root`, 600 | root |
| Доверенные ключи подписи коммитов | `/etc/calorie-tracker/allowed_signers` | `root`, 644 | root |
| Скрипт деплоя | `/usr/local/bin/calorie-pull` | `root`, 755 | root |

- Backend (`calorie-api.service`) работает от `calorie`: код может только читать,
  писать не может никуда, слушает только `127.0.0.1:3002`.
- Деплой (`calorie-deploy.timer`) работает от `caldeploy`: раз в 2 минуты забирает
  `master` из публичного репозитория по HTTPS. SSH-ключей и секретов в GitHub нет.
- В прод попадают только коммиты, подписанные ключом из `allowed_signers`.

## 0. Что нужно на сервере

```bash
node -v; nginx -v; ss -tlnp | grep -E ':(3001|3002)\b'
```

Если Node.js/nginx нет — поставить:

```bash
curl -fsSL https://deb.nodesource.com/setup_lts.x | sudo bash -
sudo apt install -y nodejs nginx
```

Порт **3002** (backend calorie-tracker) должен быть свободен. Если занят — поменять
порт в `/etc/calorie-tracker/server.env` и в `deploy/nginx-calorie-tracker.conf`
(`proxy_pass`).

## 1. Пользователи и код

```bash
sudo useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin calorie
sudo useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin caldeploy
sudo install -d -m 755 -o caldeploy -g caldeploy /var/www/calorie-tracker
sudo install -d -m 755 -o caldeploy -g caldeploy /var/cache/calorie-deploy
sudo install -d -m 755 -o root -g root /etc/calorie-tracker

sudo -u caldeploy git clone https://github.com/Otec-S/calorie-tracker.git /var/www/calorie-tracker
```

## 2. Первая сборка

```bash
cd /var/www/calorie-tracker
sudo -u caldeploy env HUSKY=0 npm_config_cache=/var/cache/calorie-deploy sh -c '
  npm ci --no-audit --no-fund && npm run build &&
  npm --prefix server ci --no-audit --no-fund && npm --prefix server run build'
```

## 3. Секреты backend

```bash
sudo install -m 600 -o root -g root server/.env.example /etc/calorie-tracker/server.env
sudo nano /etc/calorie-tracker/server.env
```

```env
ANTHROPIC_API_KEY=sk-ant-...
PORT=3002
ALLOWED_ORIGIN=https://78-47-166-130.sslip.io

# Логин на сайт — свои значения, не эти
AUTH_USER=changeme
AUTH_PASSWORD=changeme
AUTH_COOKIE_SECRET=<результат `openssl rand -hex 32`>
```

Файл читает systemd (`EnvironmentFile`) до сброса прав; ни `calorie`, ни
`caldeploy` прочитать его не могут. Формат — `KEY=value`, без `export`.

## 4. systemd-юнит backend

```bash
sudo cp deploy/calorie-api.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now calorie-api
systemctl status calorie-api
curl -s http://127.0.0.1:3002/api/health     # {"status":"ok"}
ss -tlnp | grep ':3002'                      # должно быть 127.0.0.1:3002, не *:3002
```

Логи: `journalctl -u calorie-api -f`.

## 5. nginx + HTTPS

Вход на сайт защищён не Basic Auth, а cookie-сессией (год жизни) — логин
проверяется бэкендом через `auth_request`, страница входа — `/login.html`.
Это надёжнее переживает переустановку/перезапуск PWA, чем Basic Auth,
которую браузеры (особенно в standalone-режиме на телефоне) не всегда
кешируют между запусками. Логин/пароль задаются переменными
`AUTH_USER`/`AUTH_PASSWORD` из шага 3.

> Маршруты `/api/analyze`, `/api/summarize-day`, `/api/diet-chat` проверяют сессию
> дважды: `auth_request` в nginx и сам backend. Backend всё равно слушает только
> `127.0.0.1` (`HOST=127.0.0.1` в юните). **`API_REQUIRE_SESSION=false` в
> `server.env` на сервере не ставить** — это флаг только для локальной разработки.

`deploy/nginx-calorie-tracker.conf` уже содержит блок с путями к
Let's Encrypt сертификату (`ssl_certificate ...`) — на уже задеплоенном
хосте, где сертификат существует, достаточно просто скопировать файл:

```bash
sudo cp deploy/nginx-calorie-tracker.conf /etc/nginx/sites-available/calorie-tracker
sudo ln -s /etc/nginx/sites-available/calorie-tracker /etc/nginx/sites-enabled/
sudo nginx -t && sudo systemctl reload nginx
```

На **полностью свежем хосте**, где сертификата ещё нет, `nginx -t` не
пройдёт (пути к несуществующим файлам сертификата) — сертификат нужно
получить заранее, ещё до того как этот файл окажется в
`sites-available`:

```bash
sudo apt install -y certbot
sudo systemctl stop nginx
sudo certbot certonly --standalone -d 78-47-166-130.sslip.io
sudo systemctl start nginx
# и только теперь — cp / ln -s / nginx -t / reload, как выше
```

Сайт будет на `https://78-47-166-130.sslip.io`.

## 6. Автодеплой по подписанным коммитам

Коммиты подписываются SSH-ключом на ноутбуке (`gpg.format ssh`,
`commit.gpgsign true`). На сервер кладётся строка
`<email> namespaces="git" ssh-ed25519 AAAA...` для каждого доверенного ключа:

```bash
echo '<email> namespaces="git" ssh-ed25519 AAAA... comment' | sudo tee /etc/calorie-tracker/allowed_signers
sudo chmod 644 /etc/calorie-tracker/allowed_signers

sudo install -m 755 -o root -g root deploy/auto-pull.sh /usr/local/bin/calorie-pull
sudo cp deploy/calorie-deploy.service deploy/calorie-deploy.timer /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now calorie-deploy.timer
```

Раз в 2 минуты скрипт:
1. `git fetch`; нет новых коммитов — тихо выходит.
2. Отказывается деплоить, если новый `master` — не потомок текущего `HEAD` (force-push).
3. Проверяет подпись **каждого** нового коммита по `allowed_signers`.
4. `git reset --hard`, затем `npm ci` + сборка фронтенда и backend. Если сборка
   упала — откатывает код на предыдущий коммит и пересобирает его.
5. Ставит маркер, по которому systemd от root рестартует `calorie-api.service`.

Коммит, не прошедший проверку, логируется один раз и дальше не мешает до следующего пуша.
Коммиты, сделанные через веб-интерфейс GitHub, на сервер **не попадут** (они подписаны
ключом GitHub, а не вашим) — так и задумано.

**Изменения самого `auto-pull.sh` и юнитов не применяются автоматически.** После пуша:
```bash
cd /var/www/calorie-tracker && git diff HEAD@{1} -- deploy/
sudo install -m 755 -o root -g root deploy/auto-pull.sh /usr/local/bin/calorie-pull
sudo cp deploy/*.service deploy/*.timer /etc/systemd/system/ && sudo systemctl daemon-reload
```
`nginx`-конфиг и `server.env` деплой тоже не трогает — их обновлять руками (шаги 3 и 5).

**Уведомления о падениях.** `calorie-api.service` и `calorie-deploy.service` содержат
`OnFailure=notify-failure@%n.service`: при падении приходит сообщение в Telegram через бота
tg-monitor. Сам `notify-failure@.service` ставится из репозитория tg-monitor
(`deploy/README.md`, п. 8). Пока он не установлен, `OnFailure` просто пишет в журнал, что
юнит не найден, — на работу деплоя это не влияет.

**Проверка:**
```bash
systemctl list-timers calorie-deploy.timer
sudo systemctl start calorie-deploy.service      # запустить прямо сейчас
journalctl -u calorie-deploy -n 50               # что произошло при пуле
```

---

## Миграция со старой схемы

Старая схема: код и `server/.env` (права 644!) в `/var/www/calorie-tracker` под root,
backend под `pm2-root`, деплой — GitHub Actions по SSH-ключу root с принудительной
командой `./deploy/deploy.sh` из репозитория.

```bash
# 1. Отозвать старый доступ GitHub Actions — ДО пуша новой версии.
#    (Новый коммит удаляет workflow, но ключ root лучше убрать в любом случае.)
cp -p /root/.ssh/authorized_keys /root/.ssh/authorized_keys.bak-calorie
sed -i '/github-actions-deploy-calorie-tracker/d' /root/.ssh/authorized_keys
ssh-keygen -lf /root/.ssh/authorized_keys
#    + в GitHub: Settings → Secrets and variables → Actions — удалить DEPLOY_SSH_KEY,
#      DEPLOY_HOST, DEPLOY_USER

# 2. Запушить новую версию с ноутбука (git push)

# 3. Пользователи, каталоги
useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin calorie
useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin caldeploy
install -d -m 755 -o root -g root /etc/calorie-tracker
install -d -m 755 -o caldeploy -g caldeploy /var/cache/calorie-deploy

# 4. Секреты → /etc (старый файл был читаем всеми)
install -m 600 -o root -g root /var/www/calorie-tracker/server/.env /etc/calorie-tracker/server.env
shred -u /var/www/calorie-tracker/server/.env

# 5. Код → caldeploy, remote → HTTPS (репозиторий публичный), без husky-хуков
cd /var/www/calorie-tracker
rm -f openssl
chown -R caldeploy:caldeploy /var/www/calorie-tracker
chmod 755 /var/www/calorie-tracker
sudo -u caldeploy git remote set-url origin https://github.com/Otec-S/calorie-tracker.git
sudo -u caldeploy git config --unset core.hooksPath
sudo -u caldeploy git fetch origin master
sudo -u caldeploy git log --oneline -5 origin/master      # сверить с `git log` на ноутбуке
sudo -u caldeploy git reset --hard origin/master

# 6. Сборка новой версии (старый backend пока работает)
sudo -u caldeploy env HUSKY=0 npm_config_cache=/var/cache/calorie-deploy sh -c '
  npm ci --no-audit --no-fund && npm run build &&
  npm --prefix server ci --no-audit --no-fund && npm --prefix server run build'

# 7. Переключение pm2 → systemd (простой ~несколько секунд)
cp deploy/calorie-api.service deploy/calorie-deploy.service deploy/calorie-deploy.timer /etc/systemd/system/
systemctl daemon-reload
pm2 delete calorie-api && pm2 save --force
systemctl disable --now pm2-root
systemctl enable --now calorie-api
sleep 3; systemctl status calorie-api --no-pager | head -5
curl -s http://127.0.0.1:3002/api/health; echo
ss -tlnp | grep ':3002'                                  # 127.0.0.1:3002

# 8. Автодеплой
echo '<email> namespaces="git" ssh-ed25519 AAAA...' > /etc/calorie-tracker/allowed_signers
chmod 644 /etc/calorie-tracker/allowed_signers
install -m 755 -o root -g root deploy/auto-pull.sh /usr/local/bin/calorie-pull
systemctl start calorie-deploy.service && journalctl -u calorie-deploy -n 10 --no-pager
systemctl enable --now calorie-deploy.timer

# 9. Подчистить остатки старой схемы
#    /root/.ssh/calorie_tracker_deploy{,.pub} — старый ключ для git pull по SSH:
#    удалить и его, и соответствующий Deploy key в GitHub (Settings → Deploy keys)
grep -n calorie /root/.ssh/config
```
