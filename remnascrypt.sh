#!/bin/bash

# ==============================================================================
# REMNASCRYPT MANAGER v2.2
# Автоматизированный скрипт для развертывания и управления нодой + Telemt WEB-Proxy
# ==============================================================================

# --- КОНФИГУРАЦИЯ И СИСТЕМНЫЕ ПУТИ ---
REPO_URL="https://raw.githubusercontent.com/imdeist/remnascrypt/main/remnascrypt.sh"
DIR="/opt/remnascrypt"                                     # Основная директория ноды
WEBROOT_DIR="/var/www/remnascrypt"                         # Директория для фейк-сайта (cap)
NGINX_SITE="/etc/nginx/sites-available/remnascrypt.conf"   # Конфиг веб-сервера ноды
CONFIG_FILE="$DIR/docker-compose.yml"                      # Конфиг Docker-контейнера ноды
SCRIPT_PATH="/usr/local/bin/remnascrypt"                   # Путь для системной команды

# --- ПУТИ ДЛЯ TELEMT WEB-PROXY ---
TELEMT_DIR="$DIR/telemt"
TELEMT_COMPOSE="$TELEMT_DIR/docker-compose.yml"
TELEMT_CONFIG="$TELEMT_DIR/telemt.toml"
TELEMT_META="$TELEMT_DIR/meta.env"
TELEMT_IMAGE="ghcr.io/telemt/telemt:latest"
TELEMT_PORT="18080"

# --- ЦВЕТА И ЭСТЕТИКА (ANSI Escape-коды) ---
RESET=$'\033[0m'
BOLD=$'\033[1m'
DIM=$'\033[2m'
RED=$'\033[31m'
GREEN=$'\033[32m'
YELLOW=$'\033[33m'
BLUE=$'\033[34m'
MAGENTA=$'\033[35m'
CYAN=$'\033[36m'
WHITE=$'\033[37m'

# --- ФУНКЦИИ ВЫВОДА ЛОГОВ ---
info() { echo -e "${CYAN}➜ ${RESET}${BOLD}$1${RESET}"; }
success() { echo -e "${GREEN}✔ ${RESET}${BOLD}$1${RESET}"; }
warn() { echo -e "${YELLOW}⚠ ${RESET}${BOLD}$1${RESET}"; }
error() { echo -e "${RED}✖ ${RESET}${BOLD}$1${RESET}"; }

# --- ОТРИСОВКА ЗАГОЛОВКА ---
draw_banner() {
    clear
    echo -e "${MAGENTA}${BOLD}╭────────────────────────────────────────────────────╮"
    echo -e "│               R E M N A S C R Y P T                │"
    echo -e "│                 Node Manager v2.2                  │"
    echo -e "╰────────────────────────────────────────────────────╯${RESET}"
}

# ==============================================================================
# ВСПОМОГАТЕЛЬНЫЕ ФУНКЦИИ (NGINX И СТАТУС TELEMT)
# ==============================================================================

get_node_domain() {
    grep -oP "live/\K[^/]+" "$CONFIG_FILE" 2>/dev/null | head -1
}

get_sni_port() {
    grep -oP 'listen 127\.0\.0\.1:\K\d+' "$NGINX_SITE" 2>/dev/null | head -1
}

# Генерация конфига Nginx (mode: "standard" или "telemt")
write_nginx_config() {
    local domain="$1"
    local sport="$2"
    local mode="${3:-standard}"

    if [[ "$mode" == "telemt" ]]; then
        cat > "$NGINX_SITE" <<EOF
server {
    listen 80;
    listen [::]:80;
    server_name $domain;
    root $WEBROOT_DIR;
    location /.well-known/acme-challenge/ { allow all; }
    location / { return 301 https://\$host\$request_uri; }
}

server {
    listen 443 ssl http2;
    listen [::]:443 ssl http2;
    server_name $domain;

    ssl_certificate /etc/letsencrypt/live/$domain/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/$domain/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    keepalive_timeout 300s;

    location / {
        proxy_pass http://127.0.0.1:$TELEMT_PORT;
        proxy_http_version 1.1;
        proxy_buffering off;
        proxy_request_buffering off;
        proxy_read_timeout 600s;
        proxy_send_timeout 600s;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
    }
}

server {
    listen 127.0.0.1:$sport ssl http2 proxy_protocol;
    server_name $domain;
    ssl_certificate /etc/letsencrypt/live/$domain/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/$domain/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    real_ip_header proxy_protocol;
    set_real_ip_from 127.0.0.1;

    location / { return 404; }
}
EOF
    else
        cat > "$NGINX_SITE" <<EOF
server {
    listen 80;
    listen [::]:80;
    server_name $domain;
    root $WEBROOT_DIR;
    location /.well-known/acme-challenge/ { allow all; }
    location / { return 301 https://\$host\$request_uri; }
}

server {
    listen 443 ssl http2;
    listen [::]:443 ssl http2;
    server_name $domain;
    root $WEBROOT_DIR;

    ssl_certificate /etc/letsencrypt/live/$domain/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/$domain/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;

    location / { try_files \$uri \$uri/ =404; }
}

server {
    listen 127.0.0.1:$sport ssl http2 proxy_protocol;
    server_name $domain;
    ssl_certificate /etc/letsencrypt/live/$domain/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/$domain/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    real_ip_header proxy_protocol;
    set_real_ip_from 127.0.0.1;

    location / { return 404; }
}
EOF
    fi
}

# Возвращает статус Telemt: "not_installed", "active", "error"
get_telemt_state() {
    if [[ ! -f "$TELEMT_COMPOSE" ]]; then
        echo "not_installed"
        return
    fi

    local state=$(docker inspect -f '{{.State.Status}}' telemt-webproxy 2>/dev/null)
    if [[ "$state" == "running" ]]; then
        echo "active"
    else
        echo "error"
    fi
}

# Возвращает версию Telemt
get_telemt_version() {
    local state=$(get_telemt_state)
    if [[ "$state" == "not_installed" ]]; then
        echo "—"
        return
    fi

    local ver=$(docker logs telemt-webproxy 2>&1 | grep -oP 'Telemt MTProxy \Kv[0-9]+\.[0-9]+\.[0-9]+' | tail -n 1)
    if [[ -z "$ver" ]]; then
        ver=$(docker exec telemt-webproxy telemt --version 2>/dev/null | grep -oP '[0-9]+\.[0-9]+\.[0-9]+' | head -n 1)
        [[ -n "$ver" ]] && ver="v$ver"
    fi

    if [[ -n "$ver" ]]; then
        echo "$ver"
    else
        echo "Не определена"
    fi
}

# ==============================================================================
# СИСТЕМНЫЕ ФУНКЦИИ И УТИЛИТЫ
# ==============================================================================

check_deps() {
    local deps=(curl nginx certbot git jq unzip wget nano openssl)
    info "Проверка системных зависимостей..."
    
    export DEBIAN_FRONTEND=noninteractive
    for dep in "${deps[@]}"; do
        if ! command -v "$dep" &> /dev/null; then
            echo -e "   ${DIM}Установка пакета: $dep...${RESET}"
            apt-get update >/dev/null 2>&1
            apt-get install -yq "$dep" >/dev/null 2>&1
        fi
    done

    if ! command -v docker &> /dev/null; then
        echo -e "   ${DIM}Установка Docker Engine...${RESET}"
        curl -fsSL https://get.docker.com | bash >/dev/null 2>&1
    fi
    success "Все зависимости успешно проверены и установлены!"
}

uninstall_all() {
    draw_banner
    echo -e "${RED}${BOLD}⚠️  ВНИМАНИЕ: АБСОЛЮТНОЕ УДАЛЕНИЕ СИСТЕМЫ ⚠️${RESET}"
    echo -e "${DIM}Будут безвозвратно удалены следующие компоненты:${RESET}"
    echo -e "  ${RED}1.${RESET} Docker Engine, все контейнеры (Remnawave, Telemt), образы и сети"
    echo -e "  ${RED}2.${RESET} Nginx веб-сервер и все его конфигурации"
    echo -e "  ${RED}3.${RESET} Certbot, логи и выпущенные SSL-сертификаты"
    echo -e "  ${RED}4.${RESET} Рабочие директории (/opt/remnascrypt, /var/www/remnascrypt)"
    echo -e "  ${RED}5.${RESET} Системные симлинки и команда вызова (remnascrypt)"
    echo -e "  ${RED}6.${RESET} Оптимизация сети (BBR)\n"
    
    read -r -p "Ты абсолютно уверен, что хочешь выжечь всё это? (y/n): " confirm
    if [[ "$confirm" != "y" ]]; then warn "Процесс удаления отменен."; sleep 1.5; return; fi

    info "Запущен процесс полной очистки сервера..."
    export DEBIAN_FRONTEND=noninteractive

    # Шаг 1: Docker
    if command -v docker &> /dev/null; then
        echo -e "   ${DIM}Остановка контейнеров и удаление Docker...${RESET}"
        if [[ -n "$(docker ps -aq 2>/dev/null)" ]]; then
            docker stop $(docker ps -aq) >/dev/null 2>&1
        fi
        apt-get purge -yq docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin docker-ce-rootless-extras docker docker.io </dev/null>/dev/null 2>&1
        rm -rf /var/lib/docker /var/lib/containerd /etc/docker ~/.docker
    fi

    # Шаг 2: Nginx
    echo -e "   ${DIM}Удаление веб-сервера Nginx...${RESET}"
    systemctl stop nginx >/dev/null 2>&1
    apt-get purge -yq nginx nginx-common nginx-full </dev/null>/dev/null 2>&1
    rm -rf /etc/nginx /var/www/remnascrypt /var/log/nginx

    # Шаг 3: Certbot
    echo -e "   ${DIM}Удаление Certbot и SSL-сертификатов...${RESET}"
    apt-get purge -yq certbot python3-certbot-nginx </dev/null>/dev/null 2>&1
    rm -rf /etc/letsencrypt /var/lib/letsencrypt /var/log/letsencrypt

    # Шаг 4: Настройки сети
    echo -e "   ${DIM}Откат сетевых настроек...${RESET}"
    rm -f /etc/sysctl.d/99-vpn-optim.conf
    sysctl -w net.ipv4.tcp_congestion_control=cubic >/dev/null 2>&1
    sysctl -w net.core.default_qdisc=fq_codel >/dev/null 2>&1
    sysctl --system >/dev/null 2>&1

    # Шаг 5: Файлы и кэш
    echo -e "   ${DIM}Удаление локальных файлов и очистка кэша APT...${RESET}"
    rm -rf "$DIR" "$WEBROOT_DIR"
    rm -f "/usr/local/bin/remnascrypt" "/usr/bin/remnascrypt" "/bin/remnascrypt"
    rm -f "/usr/local/bin/run.sh" "$SCRIPT_PATH"
    apt-get autoremove -yq </dev/null>/dev/null 2>&1
    apt-get autoclean -yq </dev/null>/dev/null 2>&1

    success "Система абсолютно чиста. Увидимся!"
    exit 0
}

update_script() {
    draw_banner
    info "Загрузка последней версии скрипта из репозитория..."
    if curl -fsSL "$REPO_URL" -o "$DIR/remnascrypt.sh"; then
        chmod +x "$DIR/remnascrypt.sh"
        success "Скрипт успешно обновлен!"
        sleep 1.5
        exec bash "$DIR/remnascrypt.sh"
    else
        error "Ошибка при скачивании обновления. Проверьте соединение."
        sleep 2
    fi
}

# ==============================================================================
# УПРАВЛЕНИЕ КОМПОНЕНТАМИ НОДЫ
# ==============================================================================

select_xray_version() {
    draw_banner
    check_deps
    info "Запрос актуальных версий Xray с серверов GitHub..."
    
    local releases_json=$(curl -s --max-time 10 "https://api.github.com/repos/XTLS/Xray-core/releases")
    if [[ -z "$releases_json" ]]; then error "Ошибка сети или лимит запросов к GitHub API."; sleep 2; return; fi
    
    mapfile -t versions < <(echo "$releases_json" | jq -r '.[0:10] | .[] | "\(.tag_name)|\(.prerelease)"')
    
    echo -e "\n${BOLD}Доступные версии для установки:${RESET}"
    for i in "${!versions[@]}"; do
        IFS='|' read -r tag pre <<< "${versions[$i]}"
        local status="${GREEN}[STABLE]${RESET}"
        [[ "$pre" == "true" ]] && status="${YELLOW}[BETA]  ${RESET}"
        printf "  %-2s %-10s %s\n" "$((i+1)))" "$tag" "$status"
    done
    
    echo ""
    read -r -p "Выберите номер версии [1-10] (0 - отмена): " choice
    if [[ ! "$choice" =~ ^[0-9]+$ ]] || [ "$choice" -eq 0 ] || [ "$choice" -gt 10 ]; then return; fi
    
    IFS='|' read -r tag pre <<< "${versions[$choice-1]}"
    info "Скачивание и интеграция ядра $tag..."

    rm -rf "$DIR/xray"
    mkdir -p "$DIR/xray"
    curl -sL "https://github.com/XTLS/Xray-core/releases/download/${tag}/Xray-linux-64.zip" -o /tmp/xray.zip
    unzip -q -o /tmp/xray.zip -d "$DIR/xray" && chmod +x "$DIR/xray/xray" && rm /tmp/xray.zip
    
    if ! grep -q "\./xray/xray" "$CONFIG_FILE"; then
        sed -i '/volumes:/a \      - ./xray/xray:/usr/local/bin/xray' "$CONFIG_FILE"
    fi
    
    cd "$DIR" && docker compose down >/dev/null 2>&1 && docker compose up -d >/dev/null 2>&1
    success "Ядро Xray успешно обновлено до версии $tag!"
    sleep 2
}

select_template() {
    draw_banner
    info "Запрос доступных шаблонов из репозитория capsite..."
    
    local API_URL="https://api.github.com/repos/imdeist/capsite/contents/caps"
    local RAW_URL="https://raw.githubusercontent.com/imdeist/capsite/main/caps"
    
    local files_json=$(curl -s --max-time 10 "$API_URL")
    if [[ -z "$files_json" ]] || echo "$files_json" | grep -q "API rate limit"; then 
        error "Ошибка сети или лимит запросов к GitHub API."
        sleep 2
        return
    fi

    mapfile -t templates < <(echo "$files_json" | jq -r '.[]?.name' | grep "\.html$" | sort -V)
    
    if [ ${#templates[@]} -eq 0 ]; then
        warn "HTML шаблоны не найдены в репозитории!"
        sleep 2
        return
    fi

    echo -e "\n${BOLD}Доступные заглушки:${RESET}"
    for i in "${!templates[@]}"; do 
        printf "  %-2s %s\n" "$((i+1)))" "${templates[$i]}"
    done
    
    echo ""
    read -r -p "Выберите номер [1-${#templates[@]}] (0 - отмена): " choice
    if [[ "$choice" -eq 0 ]]; then return; fi
    if [[ ! "$choice" =~ ^[0-9]+$ ]] || [ "$choice" -lt 1 ] || [ "$choice" -gt "${#templates[@]}" ]; then
        warn "Неверный выбор. Отмена операции."
        sleep 1.5
        return
    fi

    local selected_file="${templates[$choice-1]}"
    info "Загрузка и установка шаблона: $selected_file..."
    
    find "$WEBROOT_DIR" -maxdepth 1 -name "*.html" -delete
    
    if curl -fsSL "$RAW_URL/$selected_file" -o "$WEBROOT_DIR/index.html"; then
        systemctl reload nginx >/dev/null 2>&1
        success "Сайт-заглушка успешно обновлена!"
    else
        error "Ошибка скачивания файла $selected_file."
    fi
    sleep 2
}

toggle_network_optim() {
    draw_banner
    if [[ -f "/etc/sysctl.d/99-vpn-optim.conf" ]]; then
        info "Откат сетевых настроек на стандартные..."
        rm -f /etc/sysctl.d/99-vpn-optim.conf
        sysctl -w net.ipv4.tcp_congestion_control=cubic >/dev/null 2>&1
        sysctl -w net.core.default_qdisc=fq_codel >/dev/null 2>&1
        sysctl --system >/dev/null 2>&1
        success "Оптимизация BBR отключена."
    else
        info "Включение оптимизации сети (BBR, TCP буферы)..."
        cat > /etc/sysctl.d/99-vpn-optim.conf <<EOF
net.core.rmem_max = 67108864
net.core.wmem_max = 67108864
net.ipv4.tcp_rmem = 4096 87380 67108864
net.ipv4.tcp_wmem = 4096 65536 67108864
net.ipv4.tcp_congestion_control = bbr
net.core.default_qdisc = fq
net.core.netdev_max_backlog = 5000
EOF
        sysctl -p /etc/sysctl.d/99-vpn-optim.conf >/dev/null 2>&1
        success "Сетевые параметры ядра оптимизированы!"
    fi
    sleep 1.5
}

# ==============================================================================
# УПРАВЛЕНИЕ TELEGRAM WEB-PROXY (TELEMT В DOCKER НА ОСНОВНОМ ДОМЕНЕ)
# ==============================================================================

install_telemt() {
    draw_banner
    local T_DOMAIN=$(get_node_domain)
    local SPORT=$(get_sni_port)

    if [[ -z "$T_DOMAIN" || -z "$SPORT" ]]; then
        error "Не удалось определить домен ноды или порт SelfSNI из конфигов."
        sleep 2.5
        return
    fi

    echo -e "${BOLD}УСТАНОВКА / ПЕРЕНАСТРОЙКА TELEGRAM WEB-PROXY (Telemt)${RESET}\n"
    echo -e " 🌐 Основной домен:  ${BOLD}$T_DOMAIN${RESET}"
    echo -e " 🚪 Порт SelfSNI:    ${YELLOW}$SPORT${RESET} (остаётся без изменений)"
    echo -e " 🔌 Локальный порт:  ${CYAN}127.0.0.1:$TELEMT_PORT${RESET}\n"

    local PUBLIC_IP=$(curl -4 -fsSL --max-time 5 https://api.ipify.org 2>/dev/null || hostname -I | awk '{print $1}')
    read -r -p "🖥️  Публичный IPv4 сервера [$PUBLIC_IP]: " INPUT_IP
    PUBLIC_IP="${INPUT_IP:-$PUBLIC_IP}"

    local T_SECRET=$(openssl rand -hex 16)
    mkdir -p "$TELEMT_DIR" "$WEBROOT_DIR"

    info "Создание конфигурации Telemt..."
    cat > "$TELEMT_CONFIG" <<EOF
[general]
links_show = ["webuser"]

[access.users]
webuser = "$T_SECRET"

[[server.listeners]]
ip = "127.0.0.1"
port = $TELEMT_PORT
transport = "web"
proxy_protocol = false
reuse_allow = false
web_client_ip_source = "x_forwarded_for"
web_trusted_proxy_cidrs = ["127.0.0.1/32"]

[web]
enabled = true
carrier = "websocket"
carriers = ["websocket", "https"]

[[web.vhosts]]
host = "$T_DOMAIN"
public_addr = "$PUBLIC_IP:443"

[web.vhosts.decoy]
mode = "static_directory"
directory = "$WEBROOT_DIR"

[[web.vhosts.profiles]]
user = "webuser"
secret_mode = "dd"
EOF

    cat > "$TELEMT_META" <<EOF
T_DOMAIN="$T_DOMAIN"
T_SECRET="$T_SECRET"
EOF

    cat > "$TELEMT_COMPOSE" <<EOF
services:
  telemt:
    container_name: telemt-webproxy
    image: $TELEMT_IMAGE
    network_mode: host
    restart: always
    command: ["/etc/telemt.toml"]
    volumes:
      - '$TELEMT_CONFIG:/etc/telemt.toml:ro'
      - '$WEBROOT_DIR:$WEBROOT_DIR:ro'
EOF

    info "Обновление конфига Nginx для $T_DOMAIN..."
    cp "$NGINX_SITE" "${NGINX_SITE}.bak" 2>/dev/null
    write_nginx_config "$T_DOMAIN" "$SPORT" "telemt"

    if ! nginx -t >/dev/null 2>&1; then
        error "Ошибка в конфигурации Nginx! Откатываем изменения..."
        mv "${NGINX_SITE}.bak" "$NGINX_SITE" 2>/dev/null
        systemctl reload nginx >/dev/null 2>&1
        sleep 3
        return
    fi
    rm -f "${NGINX_SITE}.bak"
    systemctl reload nginx >/dev/null 2>&1

    info "Загрузка образа и запуск контейнера Telemt..."
    cd "$TELEMT_DIR" && docker compose pull >/dev/null 2>&1 && docker compose up -d --force-recreate >/dev/null 2>&1

    success "Telegram WEB-Proxy успешно запущен!"
    sleep 1.5
}

update_telemt() {
    draw_banner
    if [[ ! -f "$TELEMT_COMPOSE" ]]; then
        warn "Telemt не установлен. Сначала выполните установку."
        sleep 2
        return
    fi

    local old_ver=$(get_telemt_version)
    info "Проверка и загрузка свежего образа Telemt ($TELEMT_IMAGE)..."
    cd "$TELEMT_DIR" || return
    if docker compose pull >/dev/null 2>&1 && docker compose up -d --force-recreate >/dev/null 2>&1; then
        docker image prune -f >/dev/null 2>&1
        sleep 1.5
        local new_ver=$(get_telemt_version)
        success "Telemt успешно обновлён! ($old_ver → $new_ver)"
    else
        error "Ошибка при обновлении образа Telemt."
    fi
    sleep 2.5
}

remove_telemt() {
    draw_banner
    if [[ ! -f "$TELEMT_COMPOSE" ]]; then
        warn "Telemt не установлен."
        sleep 1.5
        return
    fi

    read -r -p "Полностью удалить Telemt (контейнер, образ, конфиги) и вернуть Nginx в исходный вид? (y/n): " confirm
    if [[ "$confirm" != "y" ]]; then warn "Удаление отменено."; sleep 1.5; return; fi

    info "Остановка и полное удаление Telemt..."
    cd "$TELEMT_DIR" && docker compose down --rmi all --volumes --remove-orphans >/dev/null 2>&1
    rm -rf "$TELEMT_DIR"

    local T_DOMAIN=$(get_node_domain)
    local SPORT=$(get_sni_port)
    if [[ -n "$T_DOMAIN" && -n "$SPORT" ]]; then
        info "Восстановление стандартной конфигурации Nginx..."
        write_nginx_config "$T_DOMAIN" "$SPORT" "standard"
        nginx -t >/dev/null 2>&1 && systemctl reload nginx >/dev/null 2>&1
    fi

    success "Telemt полностью удалён. Nginx и Xray работают в штатном режиме."
    sleep 2
}

telemt_menu() {
    while true; do
        draw_banner
        local state=$(get_telemt_state)
        local ver=$(get_telemt_version)
        local t_status=""

        case "$state" in
            active)        t_status="${GREEN}АКТИВЕН${RESET} (${BOLD}$ver${RESET})" ;;
            error)         t_status="${RED}ОШИБКА${RESET}" ;;
            not_installed) t_status="${DIM}НЕ УСТАНОВЛЕН${RESET}" ;;
        esac

        echo -e "${BOLD}УПРАВЛЕНИЕ TELEGRAM WEB-PROXY (Telemt Docker)${RESET}\n"
        echo -e " Статус: $t_status"

        if [[ "$state" != "not_installed" && -f "$TELEMT_META" ]]; then
            source "$TELEMT_META"
            echo -e " 🔗 Ссылка: ${CYAN}tg://webproxy?server=${T_DOMAIN}&secret=dd${T_SECRET}${RESET}"
        fi

        echo ""
        echo -e "  1) 📥 Установить / Перенастроить Telemt"
        echo -e "  2) ⬆️  Обновить Telemt до последней версии"
        echo -e "  3) 🔄 Перезапустить контейнер Telemt"
        echo -e "  4) ${RED}🗑️  Полностью удалить Telemt${RESET}"
        echo -e "  0) 🔙 Назад в главное меню\n"
        read -r -p " Выберите действие: " t_act

        case "$t_act" in
            1) install_telemt ;;
            2) update_telemt ;;
            3)
                if [[ -f "$TELEMT_COMPOSE" ]]; then
                    info "Перезапуск Telemt..."
                    cd "$TELEMT_DIR" && docker compose restart >/dev/null 2>&1
                    success "Контейнер Telemt перезапущен!"
                else
                    warn "Telemt не установлен."
                fi
                sleep 1.5
                ;;
            4) remove_telemt ;;
            0) break ;;
            *) warn "Неверный ввод."; sleep 1 ;;
        esac
    done
}

# ==============================================================================
# ПАНЕЛЬ ИНФОРМАЦИИ (ДАШБОРД)
# ==============================================================================

show_info() {
    draw_banner
    info "Анализ конфигурации и статуса служб..."
    
    local domain=$(get_node_domain)
    [[ -z "$domain" ]] && domain="Не найден"

    local node_ver=""
    local pkg_ver=$(docker exec remnascrypt sh -c 'cat /app/package.json 2>/dev/null || cat package.json 2>/dev/null' | grep -m 1 '"version":' | awk -F'"' '{print $4}')
    
    if [[ -n "$pkg_ver" ]]; then
        node_ver="v$pkg_ver"
    else
        local build_date=$(docker inspect remnascrypt --format '{{.Created}}' 2>/dev/null | cut -d'T' -f1)
        [[ -n "$build_date" ]] && node_ver="build $build_date" || node_ver="Unknown"
    fi
    
    local raw_xray=$(docker exec remnascrypt xray -version 2>/dev/null | head -n 1 | awk '{print $2}')
    local xray_ver=$([[ -n "$raw_xray" ]] && echo "v$raw_xray" || echo "Не найдено")
    
    local port_sni=$(get_sni_port)
    [[ -z "$port_sni" ]] && port_sni="Не найден"
    local port_node=$(grep -oP 'NODE_PORT=\K\d+' "$CONFIG_FILE" 2>/dev/null || echo "Не найден")
    
    local status_docker=$(docker inspect -f '{{.State.Running}}' remnascrypt 2>/dev/null)
    local status_nginx=$(systemctl is-active nginx)

    local txt_docker=$([[ "$status_docker" == "true" ]] && echo -e "${GREEN}РАБОТАЕТ${RESET}" || echo -e "${RED}ОСТАНОВЛЕН${RESET}")
    local txt_nginx=$([[ "$status_nginx" == "active" ]] && echo -e "${GREEN}РАБОТАЕТ${RESET}" || echo -e "${RED}ОСТАНОВЛЕН${RESET}")

    local telemt_state=$(get_telemt_state)
    local telemt_ver=$(get_telemt_version)
    local txt_telemt=""
    case "$telemt_state" in
        active)        txt_telemt="${GREEN}АКТИВЕН${RESET}" ;;
        error)         txt_telemt="${RED}ОШИБКА${RESET}" ;;
        not_installed) txt_telemt="${DIM}НЕ УСТАНОВЛЕН${RESET}" ;;
    esac

    clear
    draw_banner
    echo -e " 🌐 Домен:           ${BOLD}$domain${RESET}"
    echo -e " 📦 Remnanode:       ${BOLD}$node_ver${RESET}"
    echo -e " ⚡ Xray Core:       ${BOLD}$xray_ver${RESET}"
    echo -e " ✈️  Telemt Core:     ${BOLD}$telemt_ver${RESET}"
    echo -e " -----------------------------------"
    echo -e " 🚪 SelfSNI Порт:    ${YELLOW}$port_sni${RESET}"
    echo -e " ⚙️  Порт ноды:       ${YELLOW}$port_node${RESET}"
    echo -e " -----------------------------------"
    echo -e " 🐳 Remnanode:       $txt_docker"
    echo -e " ✈️  Telemt Proxy:    $txt_telemt"
    echo -e " 🌐 Nginx:           $txt_nginx"
    echo -e ""
    
    read -n 1 -s -r -p "Нажмите любую клавишу для возврата в меню..."
}

# ==============================================================================
# ПРОЦЕСС ПЕРВИЧНОЙ УСТАНОВКИ
# ==============================================================================

install_process() {
    draw_banner
    info "Инициализация мастера первичной установки"
    
    read -r -p "🌐 Введите целевой домен: " DOMAIN
    read -r -p "🚪 Порт SelfSNI [9000]: " SPORT; SPORT="${SPORT:-9000}"
    read -r -p "⚙️  Порт ноды [2272]: " NODE_PORT; NODE_PORT="${NODE_PORT:-2272}"
    read -r -s -p "🔑 Установите SECRET_KEY: " SECRET_KEY; echo
    
    echo ""
    check_deps
    
    mkdir -p "$DIR" "$WEBROOT_DIR"

    info "Конфигурация временного веб-сервера для SSL проверки..."
    cat > "$NGINX_SITE" <<EOF
server {
    listen 80; server_name $DOMAIN; root $WEBROOT_DIR;
    location /.well-known/acme-challenge/ { allow all; }
    location / { return 301 https://\$host\$request_uri; }
}
EOF
    ln -sf "$NGINX_SITE" /etc/nginx/sites-enabled/remnascrypt.conf
    systemctl restart nginx >/dev/null 2>&1
    
    info "Генерация действительного SSL сертификата (Certbot)..."
    certbot certonly --webroot -w "$WEBROOT_DIR" -d "$DOMAIN" --agree-tos -m "admin@$DOMAIN" --non-interactive >/dev/null 2>&1
    if [[ $? -ne 0 ]]; then
        error "Критическая ошибка выпуска SSL. Проверьте статус DNS A-записи домена!"
        exit 1
    fi
    success "SSL-сертификаты успешно получены и активированы!"
    
    info "Развертывание финальной конфигурации Nginx..."
    write_nginx_config "$DOMAIN" "$SPORT" "standard"
    systemctl restart nginx >/dev/null 2>&1
    
    info "Сборка контейнера Remnascrypt через Docker Compose..."
    cat > "$CONFIG_FILE" <<EOF
services:
  remnascrypt:
    container_name: remnascrypt
    image: remnawave/node:latest
    network_mode: host
    restart: always
    cap_add: [NET_ADMIN]
    environment:
      - NODE_PORT=$NODE_PORT
      - SECRET_KEY=$SECRET_KEY
    volumes:
      - '/etc/letsencrypt/live/$DOMAIN/fullchain.pem:/etc/letsencrypt/live/fullchain.pem:ro'
      - '/etc/letsencrypt/live/$DOMAIN/privkey.pem:/etc/letsencrypt/live/privkey.pem:ro'
EOF
    cd "$DIR" && docker compose up -d >/dev/null 2>&1
    
    info "Создание глобальных команд вызова менеджера..."
    curl -fsSL "$REPO_URL" -o "$DIR/remnascrypt.sh" >/dev/null 2>&1
    chmod +x "$DIR/remnascrypt.sh"
    echo -e "#!/bin/bash\nbash $DIR/remnascrypt.sh" > "$DIR/run.sh"
    chmod +x "$DIR/run.sh"
    ln -sf "$DIR/run.sh" "$SCRIPT_PATH"
    
    echo ""
    success "ПРОЦЕСС УСТАНОВКИ УСПЕШНО ЗАВЕРШЕН!"
    echo -e "Вызывайте панель управления из любой точки системы командой: ${CYAN}${BOLD}remnascrypt${RESET}"
    exit 0
}

# ==============================================================================
# ГЛАВНОЕ МЕНЮ (МАРШРУТИЗАЦИЯ)
# ==============================================================================

main_menu() {
    while true; do
        draw_banner
        
        local bbr_status="${RED}[ВЫКЛ]${RESET}"
        if [[ -f "/etc/sysctl.d/99-vpn-optim.conf" ]]; then
            bbr_status="${GREEN}[ВКЛ]${RESET}"
        fi

        local telemt_state=$(get_telemt_state)
        local telemt_status=""
        case "$telemt_state" in
            active)        telemt_status="${GREEN}[АКТИВЕН]${RESET}" ;;
            error)         telemt_status="${RED}[ОШИБКА]${RESET}" ;;
            not_installed) telemt_status="${DIM}[НЕ УСТАНОВЛЕН]${RESET}" ;;
        esac

        echo -e "  1)  📊 Статус"
        echo -e "  2)  ⚡ Обновить ядро Xray"
        echo -e "  3)  🔄 Перезагрузить Docker"
        echo -e "  4)  🚪 Изменить SelfSNI порт"
        echo -e "  5)  ⚙️  Изменить порт ноды"
        echo -e "  6)  🔑 Изменить SECRET_KEY"
        echo -e "  7)  🌐 Выбрать cap"
        echo -e "  8)  🚀 Оптимизация сети (BBR) $bbr_status"
        echo -e "  9)  ✈️  Telegram WEB-Proxy (Telemt) $telemt_status"
        echo -e "  10) 📥 Обновить скрипт"
        echo -e "  11) ${RED}🗑️  Удалить ноду${RESET}"
        echo -e "  0)  🚪 Выход\n"
        
        read -r -p " Выберите действие [0-11]: " act

        case "$act" in
            1) show_info ;;
            2) select_xray_version ;;
            3) 
                info "Перезапуск контейнера приложений..."
                cd "$DIR" && docker compose restart >/dev/null 2>&1
                success "Все службы успешно перезапущены!"
                sleep 1.5
                ;;
            4) 
                draw_banner
                read -r -p " Введите новый порт SelfSNI: " NP
                if [[ "$NP" =~ ^[0-9]+$ ]]; then
                    sed -i "s/listen 127.0.0.1:[0-9]\+/listen 127.0.0.1:$NP/" "$NGINX_SITE"
                    systemctl restart nginx >/dev/null 2>&1
                    success "Порт SelfSNI успешно изменен на $NP"
                else warn "Ошибка: Вводить можно исключительно цифры!"; fi
                sleep 2
                ;;
            5) 
                draw_banner
                read -r -p " Введите новый внутренний порт ноды: " NP
                if [[ "$NP" =~ ^[0-9]+$ ]]; then
                    sed -i "s/NODE_PORT=.*/NODE_PORT=$NP/" "$CONFIG_FILE"
                    info "Применение конфигурации и рестарт ноды..."
                    cd "$DIR" && docker compose up -d >/dev/null 2>&1
                    success "Порт ноды успешно изменен на $NP"
                else warn "Ошибка: Вводить можно исключительно цифры!"; fi
                sleep 2
                ;;
            6) 
                draw_banner
                read -r -p " Введите новый SECRET_KEY: " NK
                if [[ -n "$NK" ]]; then
                    sed -i "s/SECRET_KEY=.*/SECRET_KEY=$NK/" "$CONFIG_FILE"
                    info "Перезапуск контейнера с новым секретным ключом..."
                    cd "$DIR" && docker compose up -d >/dev/null 2>&1
                    success "Секретный ключ авторизации успешно обновлен!"
                else warn "Ошибка: Ключ безопасности не может быть пустым!"; fi
                sleep 2
                ;;
            7) select_template ;;
            8) toggle_network_optim ;;
            9) telemt_menu ;;
            10) update_script ;;
            11) uninstall_all ;;
            0) clear; exit 0 ;;
            *) warn "Неверный ввод, выберите пункт от 0 до 11."; sleep 1 ;;
        esac
    done
}

# ==============================================================================
# ТОЧКА ВХОДА
# ==============================================================================

if [[ "$EUID" -ne 0 ]]; then 
    echo -e "${RED}✖ Ошибка: Этот скрипт требует привилегий суперпользователя (root). Запустите через sudo.${RESET}"
    exit 1
fi

if [[ -f "$CONFIG_FILE" ]]; then 
    main_menu
else 
    install_process
fi
