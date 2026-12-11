#!/usr/bin/env bash
# Мониторинг на уже установленном стенде: Grafana, Prometheus, Loki, node-exporter, cAdvisor, Promtail.
#
#   bash monitoring.sh up       включить профили metrics/agents в .env и поднять сервисы
#   bash monitoring.sh down     остановить сервисы мониторинга (тома и данные не трогаются)
#   bash monitoring.sh status   состояние контейнеров и ответы Grafana, Prometheus, Loki
#   bash monitoring.sh logs     журналы сервисов мониторинга
#
# Скрипт дополняет install.sh и не переустанавливает стенд: остальные контейнеры (Pilot,
# PostgreSQL, GitLab, админка) он не запускает и не пересоздаёт. Повторный запуск безопасен.
# Подробности - в docs/monitoring.md.
set -euo pipefail
export MSYS_NO_PATHCONV=1

cd "$(dirname "$0")"

SERVICES="prometheus loki promtail node-exporter cadvisor grafana"
OVERRIDE="docker-compose.monitoring-rootless.yml"
CHANGED=0

step() { printf '\n==> %s\n' "$*"; }
fail() { printf '%s\n' "$*" >&2; exit 1; }
warn() { printf '! %s\n' "$*" >&2; }
gen_key() { head -c "${1:-20}" /dev/urandom | od -An -tx1 | tr -d ' \n'; }

# .env не исполняем через «. ./.env»: в значениях бывает «;» (ENV_MAP), shell принял бы это за команды.
cfg_from() { [ -f "$2" ] && sed -n "s/^$1=//p" "$2" | tail -1 | tr -d '\r' || true; }
cfg() { cfg_from "$1" .env; }
# Новый файл создаётся с правами 600 (umask 077): mv подменяет .env и не должен сбрасывать права.
env_set() {
  (umask 077; K="$1" V="$2" awk 'BEGIN{k=ENVIRON["K"];v=ENVIRON["V"]} index($0,k"=")==1{print k"="v;f=1;next} {print} END{if(!f)print k"="v}' .env > .env.tmp)
  mv .env.tmp .env
}
# Списки ролей и профилей через запятую: дополняем без дублей, порядок сохраняем.
merge_csv() {
  { printf '%s\n' "$1" | tr ',' '\n'; printf '%s\n' "$2" | tr ',' '\n'; } | tr -d '\r' |
    grep -v '^$' | awk '!seen[$0]++' | paste -sd, -
}
# Добавляет файл в COMPOSE_FILE с тем же разделителем, что уже используется в .env.
compose_file_add() {
  f="$1"; cur="$(cfg COMPOSE_FILE)"
  case "$cur" in
    *"$f"*) return 0 ;;
    "") env_set COMPOSE_FILE "$f"; return 0 ;;
    *,*) sep=',' ;;
    *:*) sep=':' ;;
    *)   sep=','; env_set COMPOSE_PATH_SEPARATOR ',' ;;
  esac
  env_set COMPOSE_FILE "$cur$sep$f"
}
compose_file_remove() {
  f="$1"; cur="$(cfg COMPOSE_FILE)"
  [ -n "$cur" ] || return 0
  case "$cur" in *,*) sep=',' ;; *:*) sep=':' ;; *) sep=',' ;; esac
  env_set COMPOSE_FILE "$(printf '%s' "$cur" | tr "$sep" '\n' | grep -vxF "$f" | paste -sd"$sep" - || true)"
}

# --- проверки окружения ---
command -v docker >/dev/null 2>&1 || fail "Docker не найден в PATH."
[ -f .env ] || fail "Рядом со скриптом нет .env. Установите стенд install.sh или верните .env прежней установки."
docker compose version >/dev/null 2>&1 || fail "Нужен Docker Compose v2 (docker compose)."

# --- monitoring/: в комплекте её готовит stack/build/build.ps1, в репозитории берём из stack/metrics ---
ensure_monitoring() {
  [ -f monitoring/prometheus/prometheus.yml ] &&
    [ -f monitoring/loki/loki-config.yml ] &&
    [ -f monitoring/grafana/provisioning/datasources/datasources.yml ] && return 0
  src="$(cd .. && pwd)/metrics/config"
  [ -f "$src/prometheus/prometheus.yml" ] ||
    fail "Нет папки monitoring/ и рядом нет stack/metrics/config. Возьмите установочный комплект, собранный stack/build/build.ps1."
  step "Готовлю monitoring/ из stack/metrics/config"
  mkdir -p monitoring/prometheus monitoring/loki monitoring/promtail monitoring/grafana/provisioning/datasources monitoring/grafana/dashboards
  # Содержимое папок, а не сами папки: частично готовая monitoring/ не должна дать вложенные копии.
  cp -R "$src/prometheus/." monitoring/prometheus/
  cp -R "$src/loki/." monitoring/loki/
  cp -R "$src/promtail/." monitoring/promtail/
  cp -R "$src/grafana/." monitoring/grafana/
  # build.ps1 дополнительно кладёт дашборды сборщиков: без них статистика автоматизаций и отчётов не видна.
  extra="$(cd .. && pwd)/metrics"
  [ -f "$extra/automation-collector/grafana_dashboard_pilot_automation.json" ] &&
    cp "$extra/automation-collector/grafana_dashboard_pilot_automation.json" monitoring/grafana/dashboards/pilot-automation.json
  [ -f "$extra/report-collector/grafana/dashboard-pilot-reports.json" ] &&
    cp "$extra/report-collector/grafana/dashboard-pilot-reports.json" monitoring/grafana/dashboards/pilot-reports.json
  chmod -R a+rX monitoring
}

# --- rootless Docker: promtail и cAdvisor должны видеть сокет пользовательского демона ---
is_rootless() {
  [ "$(docker context show 2>/dev/null || true)" = "rootless" ] && return 0
  docker info --format '{{json .SecurityOptions}}' 2>/dev/null | grep -q rootless
}
rootless_socket() {
  s="$(cfg ROOTLESS_DOCKER_SOCKET)"
  [ -n "$s" ] || s="${ROOTLESS_DOCKER_SOCKET:-}"
  if [ -z "$s" ] && [ -n "${XDG_RUNTIME_DIR:-}" ] && [ -S "$XDG_RUNTIME_DIR/docker.sock" ]; then
    s="$XDG_RUNTIME_DIR/docker.sock"
  fi
  [ -n "$s" ] || s="/run/user/$(id -u)/docker.sock"
  printf '%s' "$s"
}
# Файл создаётся заново при каждом up: пути к сокетам зависят от машины и пользователя.
write_rootless_override() {
  dsock="$(rootless_socket)"
  if [ ! -S "$dsock" ]; then
    warn "Сокет rootless Docker не найден ($dsock): Promtail и cAdvisor не увидят контейнеры."
    return 1
  fi
  csock="$(dirname "$dsock")/docker/containerd/containerd.sock"
  {
    echo "# Сгенерировано stack/Install/monitoring.sh для rootless Docker. Правки затрутся при следующем up."
    echo "services:"
    echo "  promtail:"
    echo "    volumes:"
    echo "      - $dsock:/var/run/docker.sock"
    echo "  cadvisor:"
    echo "    volumes:"
    echo "      - $dsock:/var/run/docker.sock"
    # Docker 29 с containerd-хранилищем: cAdvisor читает контейнеры через containerd, а не только через API Docker.
    if [ -S "$csock" ]; then echo "      - $csock:/containerd.sock"; fi
    echo "    command:"
    echo "      - \"--docker=unix:///var/run/docker.sock\""
    if [ -S "$csock" ]; then
      echo "      - \"--containerd=/containerd.sock\""
      echo "      - \"--containerd-namespace=moby\""
    fi
  } > "$OVERRIDE.tmp"
  mv "$OVERRIDE.tmp" "$OVERRIDE"
  chmod 644 "$OVERRIDE"
  compose_file_add "$OVERRIDE"
  return 0
}

# --- порт Prometheus: 9090 часто занят Cockpit (веб-консоль Ubuntu) ---
port_busy() {
  [ -n "$1" ] && (ss -ltn 2>/dev/null || netstat -ltn 2>/dev/null) | awk '{print $4}' | grep -qE "[:.]$1$"
}
pick_prometheus_port() {
  p="$(cfg PROMETHEUS_PORT)"; [ -n "$p" ] || p=9090
  port_busy "$p" || { [ "$p" = 9090 ] || env_set PROMETHEUS_PORT "$p"; return 0; }
  # Свой уже запущенный Prometheus на этом порту - не конфликт.
  if docker ps --format '{{.Names}} {{.Ports}}' 2>/dev/null | grep -q "prometheus .*:$p->"; then return 0; fi
  n=9095
  while [ "$n" -le 9115 ]; do
    if ! port_busy "$n"; then
      warn "Порт $p занят (обычно это Cockpit). Prometheus будет на 127.0.0.1:$n, порт записан в PROMETHEUS_PORT."
      env_set PROMETHEUS_PORT "$n"
      return 0
    fi
    n=$((n + 1))
  done
  fail "Нет свободного порта для Prometheus в диапазоне 9090-9115."
}

wait_grafana() {
  command -v curl >/dev/null 2>&1 || return 0
  port="$(cfg GRAFANA_PORT)"; [ -n "$port" ] || port=3000
  n=0
  until curl -fsS "http://127.0.0.1:$port/api/health" >/dev/null 2>&1; do
    n=$((n + 1))
    [ "$n" -le 60 ] || { warn "Grafana не ответила за 120 с: docker compose logs grafana"; return 1; }
    sleep 2
  done
}

up() {
  ensure_monitoring

  # Копию .env сохраняем только если скрипт действительно что-то в нём изменил.
  cp .env .env.before-monitoring

  step "Включаю профили metrics и agents в .env"
  env_set ROLES "$(merge_csv "$(cfg ROLES)" 'metrics')"
  env_set COMPOSE_PROFILES "$(merge_csv "$(cfg COMPOSE_PROFILES)" 'metrics,agents')"

  # Compose требует эти ключи для всех сервисов файла, даже если сборщики статистики не запускаются.
  for k in GRAFANA_ADMIN_PASSWORD METRICS_READER_PASSWORD METRICS_WRITER_PASSWORD; do
    if [ -z "$(cfg "$k")" ]; then
      env_set "$k" "$(gen_key 24)"
      echo "  Сгенерирован $k (значение - в .env). Если метрики Pilot уже писались в pilot_metrics,
   пароль роли в PostgreSQL должен совпадать: сверьтесь с install.sh и shared/rotate-contour-secrets."
    fi
  done

  step "Rootless Docker"
  if is_rootless; then
    echo "  Контекст rootless: добавляю сокеты пользовательского демона для promtail и cAdvisor."
    write_rootless_override || true
  elif [ -f "$OVERRIDE" ]; then
    echo "  Обычный демон Docker: убираю $OVERRIDE из COMPOSE_FILE."
    compose_file_remove "$OVERRIDE"
    rm -f "$OVERRIDE"
  fi

  pick_prometheus_port

  step "Проверяю конфигурацию compose"
  docker compose config --quiet || fail "docker compose config завершился с ошибкой - проверьте .env и файлы в monitoring/."

  step "Скачиваю недостающие образы и запускаю мониторинг"
  # Перечисляем сервисы явно: Pilot, GitLab и админку команда не трогает.
  docker compose up -d --pull missing $SERVICES

  step "Жду ответа Grafana"
  wait_grafana || true

  port="$(cfg GRAFANA_PORT)"; [ -n "$port" ] || port=3000
  user="$(cfg GRAFANA_ADMIN_USER)"; [ -n "$user" ] || user=admin
  addr="$(hostname -I 2>/dev/null | awk '{print $1}')"; [ -n "$addr" ] || addr="<адрес машины>"

  # .env меняли только при необходимости: если изменений нет, копия не нужна.
  if cmp -s .env.before-monitoring .env; then
    rm -f .env.before-monitoring
  else
    mv .env.before-monitoring ".env.bak-monitoring-$(date +%Y%m%d-%H%M%S)"
    CHANGED=1
  fi

  step "Готово"
  docker compose ps $SERVICES
  echo
  echo "Grafana:    http://$addr:$port  (логин $user, пароль - GRAFANA_ADMIN_PASSWORD в .env)"
  echo "Prometheus: http://127.0.0.1:$(cfg PROMETHEUS_PORT)  (только с самой машины)"
  echo "Loki:       http://127.0.0.1:3100  (только с самой машины)"
  echo
  echo "Дашборды «Нагрузка хоста», «Нагрузка контейнеров» и «Логи и авторизация» работают сразу."
  echo "Дашборды автоматизаций, отчётов и модулей используют базу pilot_metrics контура prod:"
  echo "без prod на этой машине их панели пустые. Подробности - docs/monitoring.md."
  if [ "$CHANGED" = 1 ]; then echo "В .env были изменения, копия прежнего файла лежит рядом (.env.bak-monitoring-*)."; fi
}

down() {
  docker compose stop $SERVICES
  echo "Сервисы мониторинга остановлены. Тома и данные Grafana, Prometheus и Loki сохранены."
}

status() {
  docker compose ps $SERVICES
  echo
  gport="$(cfg GRAFANA_PORT)"; [ -n "$gport" ] || gport=3000
  printf 'Grafana:    '
  curl -fsS "http://127.0.0.1:$gport/api/health" 2>/dev/null | tr -d '\n' || printf 'нет ответа'
  echo
  printf 'Prometheus: '
  curl -fsS "http://127.0.0.1:$(cfg PROMETHEUS_PORT)/-/healthy" 2>/dev/null || printf 'нет ответа'
  echo
  printf 'Loki:       '
  curl -fsS "http://127.0.0.1:3100/ready" 2>/dev/null || printf 'нет ответа'
  echo
}

case "${1:-up}" in
  up)     up ;;
  down)   down ;;
  status) status ;;
  logs)   shift; docker compose logs --tail=100 -f $SERVICES ;;
  *)      fail "Неизвестная команда: $1. Допустимо: up, down, status, logs." ;;
esac
