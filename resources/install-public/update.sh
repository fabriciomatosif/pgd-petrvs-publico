#!/bin/bash
set -euo pipefail

# Script de atualizacao / pos-deploy do Petrvs PGD adaptado para Easypanel e Docker Compose v2.
# Uso:
#   ./update.sh              # Atualiza imagens e reinicia stack via docker compose
#   ./update.sh --easypanel  # Executa apenas pos-deploy nos containers ja atualizados pelo Easypanel

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

EASYPANEL_MODE=false

for arg in "$@"; do
    case "$arg" in
        --easypanel)
            EASYPANEL_MODE=true
            ;;
        *)
            echo "Argumento desconhecido: $arg"
            echo "Uso: $0 [--easypanel]"
            exit 1
            ;;
    esac
done

detect_compose_cmd() {
    if docker compose version >/dev/null 2>&1; then
        COMPOSE_CMD=(docker compose)
    elif command -v docker-compose >/dev/null 2>&1; then
        COMPOSE_CMD=(docker-compose)
    else
        echo "Erro: nem 'docker compose' (v2) nem 'docker-compose' (v1) foram encontrados."
        exit 1
    fi
}

find_service_container() {
    local service="$1"
    local cid=""

    if [ -n "${COMPOSE_PROJECT_NAME:-}" ]; then
        cid="$(docker ps -q \
            --filter "label=com.docker.compose.project=${COMPOSE_PROJECT_NAME}" \
            --filter "label=com.docker.compose.service=${service}" | head -n 1)"
    fi

    if [ -z "$cid" ] && [ -f "$SCRIPT_DIR/docker-compose.yml" ]; then
        cid="$("${COMPOSE_CMD[@]}" ps -q "$service" 2>/dev/null | head -n 1 || true)"
    fi

    if [ -z "$cid" ]; then
        local matches
        matches="$(docker ps -q --filter "label=com.docker.compose.service=${service}")"
        local count
        count="$(printf '%s\n' "$matches" | sed '/^$/d' | wc -l | tr -d ' ')"
        if [ "$count" -eq 1 ]; then
            cid="$matches"
        elif [ "$count" -gt 1 ]; then
            echo "Erro: multiplos containers encontrados para o servico '$service'. Defina COMPOSE_PROJECT_NAME." >&2
            exit 1
        fi
    fi

    if [ -z "$cid" ]; then
        echo "Erro: container do servico '$service' nao encontrado em execucao." >&2
        exit 1
    fi

    echo "$cid"
}

detect_compose_cmd

if [ "$EASYPANEL_MODE" = false ]; then
    echo "Puxando novas imagens..."
    "${COMPOSE_CMD[@]}" pull

    echo "Aplicando containers atualizados..."
    "${COMPOSE_CMD[@]}" up -d --remove-orphans
    sleep 5
else
    echo "Modo Easypanel: pulando pull/up (gerenciado pelo painel)."
fi

PHP_CONTAINER="$(find_service_container petrvs_php)"
QUEUE_CONTAINER="$(find_service_container petrvs_queue)"

echo "Ajustando permissoes de /var/www/storage (sem apagar logs existentes)..."
docker exec "$PHP_CONTAINER" bash -c \
    'mkdir -p /var/www/storage/app/public /var/www/storage/logs && touch /var/www/storage/logs/laravel.log && chown -R www-data:www-data /var/www/storage && chmod -R 775 /var/www/storage'

echo "Limpando caches..."
docker exec "$PHP_CONTAINER" php artisan optimize:clear

echo "Executando migrations e seeders..."
docker exec "$PHP_CONTAINER" php artisan migrate --force
docker exec "$PHP_CONTAINER" php artisan tenants:migrate
docker exec "$PHP_CONTAINER" php artisan tenants:seed --class=DeployPRODSeeder

echo "Recriando cache de configuracao e link de storage..."
docker exec "$PHP_CONTAINER" php artisan config:cache
docker exec "$PHP_CONTAINER" php artisan storage:link || true

echo "Reiniciando ambiente de JOBS (Horizon)..."
docker restart "$QUEUE_CONTAINER" >/dev/null

echo "Garantindo CRON ativo..."
docker exec "$PHP_CONTAINER" bash -c 'service cron status >/dev/null 2>&1 || service cron start'

echo "---- Script concluido. ----"
