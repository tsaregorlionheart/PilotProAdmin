# Мониторинг: Grafana, Prometheus, Loki

Мониторинг входит в стек как роли `metrics` и `agents`. При обычной установке его включает ключ `--roles` (Linux) или `-Roles` (Windows), например `sudo bash install.sh --roles admin,metrics`. На уже работающем стенде, который ставили без этих ролей, добавьте его командой `bash monitoring.sh up` — переустановка не нужна, остальные контейнеры команда не трогает.

## Что запускается

| Сервис | Что делает | Порт на хосте |
|---|---|---|
| `grafana` | дашборды, источники данных | `${GRAFANA_PORT:-3000}` на всех интерфейсах |
| `prometheus` | метрики, хранение 30 дней | `${PROMETHEUS_PORT:-9090}` только с самой машины |
| `loki` | журналы контейнеров и хоста, 30 дней | `3100` только с самой машины |
| `node-exporter` | нагрузка хоста (CPU, память, диск, сеть) | `9100` только с самой машины |
| `cadvisor` | нагрузка и память по каждому контейнеру | `9101` только с самой машины |
| `promtail` | отправляет журналы контейнеров в Loki | - |

Данные Grafana, Prometheus и Loki лежат в именованных томах `<проект>_grafana_data`, `<проект>_prometheus_data`, `<проект>_loki_data` (проект задаёт `COMPOSE_PROJECT_NAME`, по умолчанию `cicd`). Копия `DATA_ROOT` их не содержит: это учитывают бэкап и восстановление.

## Быстрый старт

```bash
cd ~/PilotProAdmin-1.2.0-linux/stack/Install
bash monitoring.sh up
```

Запускайте от того же пользователя, который работает с Docker: для rootless-демона это его владелец (sudo не нужен), для обычного демона — пользователь с доступом к `/var/run/docker.sock`.

Команда:

1. проверяет, что рядом есть `.env` и Docker Compose v2;
2. готовит папку `monitoring/`, если её нет в комплекте (берёт конфиги из `stack/metrics/config` в репозитории, как `stack/build/build.ps1`);
3. дописывает в `.env` `ROLES` и `COMPOSE_PROFILES` значения `metrics` и `agents`, сохраняя прежние роли;
4. создаёт пустые `GRAFANA_ADMIN_PASSWORD`, `METRICS_READER_PASSWORD` и `METRICS_WRITER_PASSWORD`, если их нет: без них compose не запускается;
5. подбирает свободный порт для Prometheus, если `9090` занят;
6. для rootless Docker добавляет сокеты демона Promtail и cAdvisor (см. ниже);
7. запускает только сервисы мониторинга и ждёт ответа Grafana;
8. печатает адрес Grafana: `http://<адрес машины>:3000`, логин `admin`, пароль - `GRAFANA_ADMIN_PASSWORD` в `.env`.

Перед изменениями `.env` скрипт кладёт рядом копию `.env.bak-monitoring-<дата>`.

Проверить состояние и остановить:

```bash
bash monitoring.sh status
bash monitoring.sh logs
bash monitoring.sh down
```

`down` останавливает только контейнеры мониторинга, тома и данные сохраняются. `logs` показывает журналы всех сервисов мониторинга.

## Rootless Docker

В rootless-режиме у пользователя свой демон: API доступен по `$XDG_RUNTIME_DIR/docker.sock` (`/run/user/<uid>/docker.sock`), а не по `/var/run/docker.sock`. Без этой подмены Promtail не видит контейнеры, а cAdvisor - только нагрузку хоста.

Если `docker context show` возвращает `rootless`, скрипт создаёт `docker-compose.monitoring-rootless.yml` и дописывает его в `COMPOSE_FILE`. В файле:

- `promtail` и `cadvisor` монтируют сокет пользовательского демона;
- `cadvisor` получает `--docker` и, если рядом есть сокет containerd (`<каталог сокета>/docker/containerd/containerd.sock`), `--containerd` с namespace `moby`. Docker 29 с containerd-хранилищем отдаёт список контейнеров только так.

Файл пересоздаётся при каждом `up`: пути к сокетам зависят от машины и пользователя, ручные правки в нём затрутся. При возврате к обычному демону скрипт убирает файл из `COMPOSE_FILE` и удаляет его.

Ограничения rootless: cAdvisor в пользовательском демоне не видит события OOM и часть cgroup-метрик хоста; этого достаточно для дашборда «Нагрузка контейнеров», но абсолютные значения памяти могут отличаться от `docker stats`.

## Порт Prometheus и Cockpit

На Ubuntu порт `9090` по умолчанию занимает Cockpit (веб-консоль, `https://<машина>:9090`). Если порт занят не нашим Prometheus, скрипт выбирает первый свободный из диапазона `9095-9115`, пишет его в `PROMETHEUS_PORT` и предупреждает. Порт служебный: Grafana обращается к Prometheus по имени контейнера, менять ничего не нужно. Чтобы вернуть другой порт, задайте `PROMETHEUS_PORT` в `.env` и выполните `bash monitoring.sh up`.

## Дашборды

Дашборды подключаются сами в папку **CI/CD Pilot**:

| Дашборд | Источник | Работает без контура prod |
|---|---|---|
| Нагрузка хоста (Node Exporter) | Prometheus, node-exporter | да |
| Нагрузка контейнеров (cAdvisor) | Prometheus, cAdvisor | да |
| Логи и авторизация (Loki) | Loki, Promtail | да |
| Pilot - клиентские модули | PostgreSQL, `pilot_metrics` | нет |
| Pilot - серверные модули | PostgreSQL, `pilot_metrics` | нет |
| Pilot - автоматизации | PostgreSQL, `pilot_metrics` | нет |
| Pilot - отчёты | PostgreSQL, `pilot_metrics` | нет |

Статистика модулей, автоматизаций и отчётов пишется сборщиками в базу `pilot_metrics` контура prod. На машине без роли `prod` источник `Pilot metrics (prod)` отвечает ошибкой `lookup postgres-prod ... no such host`, а панели этих четырёх дашбордов пустые. Это ожидаемо: подключать их к пустой базе смысла нет. Если prod стоит на другой машине, её адрес задаёт `PROD_HOST`, а установщик добавляет профиль `link-prod`.

## Доступ и HTTPS

Grafana по умолчанию слушает все интерфейсы по HTTP: пароль и ключи видны в сети тому, кто её слушает. Prometheus, Loki, node-exporter и cAdvisor открыты только на `127.0.0.1`; `INTERNAL_BIND` в `.env` расширяет их на сеть, если к ним обращаются другие машины стенда (тогда закройте порты брандмауэром).

HTTPS для Grafana включается без правки файлов: положите в комплект `certs/tls.crt` и `certs/tls.key` (PEM, ключ без пароля) и запустите `install.sh` — установка подключит `docker-compose.tls.yml`, и Grafana начнёт отвечать по HTTPS на том же порту. Один `monitoring.sh` HTTPS не включает и не выключает.

## Ограничения

- На Docker Desktop (Windows, macOS) node-exporter и cAdvisor показывают виртуальную машину WSL, а не сам компьютер; журнал входов хоста не собирается. Настоящая нагрузка машины видна только на Linux.
- Promtail читает `/var/log/auth.log` и `/var/log/secure`. На SELinux в режиме `enforcing` контейнеру нужны дополнительные права, иначе этих файлов он не увидит. Установщик сам такие системы не проверяет.
- Loki отвергает записи старше 7 дней (`reject_old_samples_max_age: 168h`), хотя хранит журналы 30 дней: при долгой задержке доставки старые строки теряются.
