#!/bin/bash
set -euo pipefail

# Script de instalacao inicial do Petrvs PGD adaptado para Easypanel e Docker Compose v2.
# Uso:
#   ./install.sh              # Ambiente Docker Compose local/VPS
#   ./install.sh --easypanel  # Containers ja iniciados pelo Easypanel (pula up/pull)

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

ENV_FILE="$SCRIPT_DIR/petrvs_php/.env"
APP_SCHEME="https://"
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

sed_in_place() {
    local expr="$1"
    local file="$2"
    local tmp_file
    tmp_file="$(mktemp)"
    sed "$expr" "$file" > "$tmp_file"
    mv "$tmp_file" "$file"
}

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

prepare_directories() {
    mkdir -p \
        "$SCRIPT_DIR/mariadb/data" \
        "$SCRIPT_DIR/petrvs_php/storage/app/public" \
        "$SCRIPT_DIR/petrvs_php/storage/logs" \
        "$SCRIPT_DIR/petrvs_queue/logs" \
        "$SCRIPT_DIR/petrvs_redis/data"

    if [ ! -f "$SCRIPT_DIR/mariadb/my.cnf" ]; then
        cat <<'EOF' > "$SCRIPT_DIR/mariadb/my.cnf"
[mysqld]
character-set-server = utf8mb4
collation-server = utf8mb4_general_ci
max_allowed_packet=64M
EOF
    fi

    if [ ! -f "$SCRIPT_DIR/petrvs_php/php.ini" ]; then
        echo "memory_limit = 512M" > "$SCRIPT_DIR/petrvs_php/php.ini"
    fi

    if [ "$(id -u)" -eq 0 ]; then
        chown -R 33:33 "$SCRIPT_DIR/petrvs_php/storage" "$SCRIPT_DIR/petrvs_queue/logs"
    fi
}

create_default_env() {
    if [ ! -f "$ENV_FILE" ]; then
        cat <<'EOF' > "$ENV_FILE"
APP_NAME=Petrvs
APP_ENV=production
APP_KEY=base64:U3I8G1vro0qdHqYIlHfQYPSTr8dqZIOrLt5Xrd8zE0U=
APP_DEBUG=false
APP_URL=https://pgd.ifnmg.edu.br

CENTRAL_DOMAINS=pgd.ifnmg.edu.br

LOG_CHANNEL=stack
LOG_LEVEL=debug

DB_CONNECTION=mysql
DB_HOST=mariadb
DB_PORT=3306
DB_DATABASE=ifnmg_db
DB_USERNAME=root
DB_PASSWORD=rootpgd

LOG_CONNECTION=log
LOG_HOST=mariadb
LOG_PORT=3306
LOG_DATABASE=ifnmg_logs_db
LOG_USERNAME=root
LOG_PASSWORD=rootpgd
LOG_TRAFFIC=true
LOG_CHANGES=true
LOG_ERRORS=true

BROADCAST_DRIVER=log
CACHE_DRIVER=redis
FILESYSTEM_DRIVER=local
QUEUE_CONNECTION=redis
SESSION_LIFETIME=1200
SESSION_DRIVER=custom-database
SESSION_CONNECTION=mysql
SESSION_DOMAIN=pgd.ifnmg.edu.br
SESSION_SAME_SITE=none
SESSION_SECURE_COOKIE=true
SESSION_HTTP_ONLY=true
SANCTUM_STATEFUL_DOMAINS=pgd.ifnmg.edu.br,pgd.ifnmg.edu.br:80,pgd.ifnmg.edu.br:443

MEMCACHED_HOST=127.0.0.1

REDIS_HOST=petrvs_redis
REDIS_PASSWORD=null
REDIS_PORT=6379

MAIL_MAILER=smtp
MAIL_HOST=
MAIL_PORT=465
MAIL_USERNAME=
MAIL_PASSWORD=
MAIL_ENCRYPTION=ssl
MAIL_FROM_ADDRESS=
MAIL_FROM_NAME="${APP_NAME}"

AWS_ACCESS_KEY_ID=
AWS_SECRET_ACCESS_KEY=
AWS_DEFAULT_REGION=us-east-1
AWS_BUCKET=
AWS_USE_PATH_STYLE_ENDPOINT=false

PUSHER_APP_ID=
PUSHER_APP_KEY=
PUSHER_APP_SECRET=
PUSHER_APP_CLUSTER=mt1

MIX_PUSHER_APP_KEY="${PUSHER_APP_KEY}"
MIX_PUSHER_APP_CLUSTER="${PUSHER_APP_CLUSTER}"
EOF
        echo "Arquivo $ENV_FILE criado."
    else
        echo "Arquivo $ENV_FILE ja existe; mantendo configuracoes atuais."
    fi
}

update_env_var() {
    local prompt="$1"
    local var_name="$2"
    local copy_var="${3:-}"
    local value

    printf "%s\n" "$prompt"
    read -r -p "=> " value
    if [ -z "$value" ]; then
        return 0
    fi

    if [ "$var_name" = "CENTRAL_DOMAINS" ]; then
        value="${value#https://}"
        value="${value#http://}"
        value="${value%/}"
    fi

    local escaped_val="${value//\\/\\\\}"
    escaped_val="${escaped_val//&/\\&}"
    escaped_val="${escaped_val//|/\\|}"

    if [ "$var_name" = "CENTRAL_DOMAINS" ]; then
        sed_in_place "s|^CENTRAL_DOMAINS=.*|CENTRAL_DOMAINS=$escaped_val|" "$ENV_FILE"
        sed_in_place "s|^SESSION_DOMAIN=.*|SESSION_DOMAIN=$escaped_val|" "$ENV_FILE"
        sed_in_place "s|^APP_URL=.*|APP_URL=${APP_SCHEME}${escaped_val}|" "$ENV_FILE"
        sed_in_place "s|^SANCTUM_STATEFUL_DOMAINS=.*|SANCTUM_STATEFUL_DOMAINS=$escaped_val,$escaped_val:80,$escaped_val:443|" "$ENV_FILE"
    else
        sed_in_place "s|^${var_name}=.*|${var_name}=${escaped_val}|" "$ENV_FILE"
        if [ -n "$copy_var" ]; then
            sed_in_place "s|^${copy_var}=.*|${copy_var}=${escaped_val}|" "$ENV_FILE"
        fi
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

get_input() {
    local prompt="$1"
    local input=""
    while [ -z "$input" ]; do
        read -r -p "$prompt: " input
        if [ -z "$input" ]; then
            echo "Entrada invalida. Por favor, tente novamente." >&2
        fi
    done
    printf '%s' "$input"
}

echo "=== Instalacao / Configuracao do Petrvs PGD (Easypanel / Compose) ==="

if ! command -v docker >/dev/null 2>&1; then
    echo "Erro: Docker nao esta instalado neste servidor."
    exit 1
fi
detect_compose_cmd
prepare_directories
create_default_env

if [ "$EASYPANEL_MODE" = false ]; then
    echo "Os containers ja estao gerenciados e em execucao pelo Easypanel?"
    select is_ep in "Sim (Easypanel)" "Nao (subir com docker compose)"; do
        case "$is_ep" in
            "Sim (Easypanel)")
                EASYPANEL_MODE=true
                break
                ;;
            "Nao (subir com docker compose)")
                EASYPANEL_MODE=false
                break
                ;;
            *)
                echo "Opcao invalida."
                ;;
        esac
    done
fi

echo "Deseja reconfigurar variaveis do $ENV_FILE agora?"
select reconfig in "Nao (manter atual)" "Sim"; do
    case "$reconfig" in
        "Nao (manter atual)")
            break
            ;;
        "Sim")
            echo "Ambiente da URL:"
            select env_proto in "Producao (https://)" "Local (http://)"; do
                case "$env_proto" in
                    "Producao (https://)")
                        APP_SCHEME="https://"
                        sed_in_place "s|^APP_ENV=.*|APP_ENV=production|" "$ENV_FILE"
                        sed_in_place "s|^APP_DEBUG=.*|APP_DEBUG=false|" "$ENV_FILE"
                        break
                        ;;
                    "Local (http://)")
                        APP_SCHEME="http://"
                        sed_in_place "s|^APP_ENV=.*|APP_ENV=local|" "$ENV_FILE"
                        sed_in_place "s|^APP_DEBUG=.*|APP_DEBUG=true|" "$ENV_FILE"
                        break
                        ;;
                    *)
                        echo "Opcao invalida."
                        ;;
                esac
            done
            update_env_var "Host do banco de dados (deixe vazio para manter)" "DB_HOST" "LOG_HOST"
            update_env_var "Porta do banco de dados (deixe vazio para manter)" "DB_PORT" "LOG_PORT"
            update_env_var "Nome do banco principal (deixe vazio para manter)" "DB_DATABASE"
            update_env_var "Nome do banco de logs (deixe vazio para manter)" "LOG_DATABASE"
            update_env_var "Usuario do banco (deixe vazio para manter)" "DB_USERNAME" "LOG_USERNAME"
            update_env_var "Senha do banco (deixe vazio para manter)" "DB_PASSWORD" "LOG_PASSWORD"
            update_env_var "Dominio do sistema, ex: pgd.ifnmg.edu.br (deixe vazio para manter)" "CENTRAL_DOMAINS"
            break
            ;;
        *)
            echo "Opcao invalida."
            ;;
    esac
done

if [ "$EASYPANEL_MODE" = false ]; then
    echo "--- INICIANDO CONTAINERS ---"
    "${COMPOSE_CMD[@]}" pull
    "${COMPOSE_CMD[@]}" up -d
else
    echo "--- MODO EASYPANEL: usando containers ja gerenciados pelo painel ---"
fi

PHP_CONTAINER="$(find_service_container petrvs_php)"
QUEUE_CONTAINER="$(find_service_container petrvs_queue)"

echo "Ajustando permissoes de /var/www/storage..."
docker exec "$PHP_CONTAINER" bash -c \
    'mkdir -p /var/www/storage/app/public /var/www/storage/logs && touch /var/www/storage/logs/laravel.log && chown -R www-data:www-data /var/www/storage && chmod -R 775 /var/www/storage'

echo "Aguardando banco de dados..."
docker exec "$PHP_CONTAINER" php -r '
for ($i = 0; $i < 30; $i++) {
    $c = @fsockopen("mariadb", 3306);
    if ($c) { fclose($c); exit(0); }
    sleep(2);
}
fwrite(STDERR, "Timeout aguardando mariadb:3306\n");
exit(1);
'

echo "Executando migrations e seeders (producao)..."
docker exec "$PHP_CONTAINER" php artisan migrate --force
docker exec "$PHP_CONTAINER" php artisan tenants:migrate
docker exec "$PHP_CONTAINER" php artisan tenants:seed --class=DeployPRODSeeder

echo "Atualizando caches e link simbolico..."
docker exec "$PHP_CONTAINER" php artisan optimize:clear
docker exec "$PHP_CONTAINER" php artisan config:cache
docker exec "$PHP_CONTAINER" php artisan storage:link || true

echo "Reiniciando fila (Horizon) e garantindo cron ativo..."
docker restart "$QUEUE_CONTAINER" >/dev/null
docker exec "$PHP_CONTAINER" bash -c 'service cron status >/dev/null 2>&1 || service cron start'

echo "Deseja criar ou atualizar o usuario administrador do Painel SaaS?"
select create_admin in "Sim" "Nao (ja restaurado via dump)"; do
    case "$create_admin" in
        "Sim")
            ADMIN_NAME="$(get_input "Digite o nome do administrador")"
            ADMIN_CPF="$(get_input "Digite o CPF do administrador")"
            ADMIN_EMAIL="$(get_input "Digite o email do administrador")"
            ADMIN_PASSWORD="$(get_input "Digite a senha do administrador")"

            docker exec -e ADMIN_NAME="$ADMIN_NAME" \
                        -e ADMIN_CPF="$ADMIN_CPF" \
                        -e ADMIN_EMAIL="$ADMIN_EMAIL" \
                        -e ADMIN_PASSWORD="$ADMIN_PASSWORD" \
                        "$PHP_CONTAINER" php -r '
require "/var/www/vendor/autoload.php";
$app = require "/var/www/bootstrap/app.php";
$app->make(Illuminate\Contracts\Console\Kernel::class)->bootstrap();
App\Models\PainelUsuario::updateOrCreate(
    ["email" => getenv("ADMIN_EMAIL")],
    [
        "nome" => getenv("ADMIN_NAME"),
        "cpf" => getenv("ADMIN_CPF"),
        "password" => md5(getenv("ADMIN_PASSWORD")),
        "email_verified_at" => now(),
    ]
);
echo "Administrador salvo: " . getenv("ADMIN_EMAIL") . PHP_EOL;
'
            break
            ;;
        "Nao (ja restaurado via dump)")
            break
            ;;
        *)
            echo "Opcao invalida."
            ;;
    esac
done

APP_URL_CLEAN="$(grep '^APP_URL=' "$ENV_FILE" | head -n 1 | cut -d'=' -f2- | sed 's:/*$::')"
echo ""
echo "=== Configuracao concluida ==="
echo "URL do painel:  ${APP_URL_CLEAN}/panel"
echo "URL do sistema: ${APP_URL_CLEAN}/login"
