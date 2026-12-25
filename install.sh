#!/usr/bin/env bash
# ============================================================
# AO3 反向代理一键部署脚本
# 功能:
#   - 交互输入反代域名 / 媒体域名 / 是否申请 SSL
#   - 自动安装 Nginx, 可选 Certbot
#   - 生成反向代理配置 (含 SNI / Cookie / 静态缓存隔离)
#   - 部署前预检 (上游连通性 / DNS / 磁盘) 与部署后自检
#   - 全局 ERR trap 输出失败行号与命令
#   - 可选安装 cron 健康检查脚本 (带可选 webhook)
# 支持: Ubuntu / Debian (apt), CentOS / RHEL (yum/dnf)
# 上游: archiveofourown.org + media.archiveofourown.org
# ============================================================

set -Eeuo pipefail

UPSTREAM_MAIN="archiveofourown.org"
UPSTREAM_MEDIA="media.archiveofourown.org"
NGINX_CONF_DIR="/etc/nginx/conf.d"
SITE_CONF="${NGINX_CONF_DIR}/ao3-proxy.conf"
MAP_CONF="${NGINX_CONF_DIR}/00-websocket-map.conf"
HEALTHCHECK_PATH="/usr/local/bin/ao3-proxy-healthcheck.sh"
CRON_LINE="*/5 * * * * ${HEALTHCHECK_PATH}"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
log()  { echo -e "${GREEN}[OK]${NC} $*"; }
warn() { echo -e "${YELLOW}[WARN]${NC} $*"; }
err()  { echo -e "${RED}[ERR]${NC} $*" >&2; }

# ---------- 全局 ERR trap ----------
on_error() {
    local line_no="$1"
    local exit_code=$?
    local cmd="${BASH_COMMAND}"
    echo >&2
    err "脚本在第 ${line_no} 行失败 (exit=${exit_code})"
    err "失败命令: ${cmd}"
    echo -e "${YELLOW}[HINT]${NC} Nginx 配置: ${SITE_CONF}" >&2
    echo -e "${YELLOW}[HINT]${NC} 如配置已写入但未生效, 可手动执行: nginx -t" >&2
    echo -e "${YELLOW}[HINT]${NC} Nginx 日志: journalctl -u nginx -n 50 --no-pager" >&2
    exit "${exit_code}"
}
trap 'on_error "$LINENO"' ERR

# ---------- root 检查 ----------
if [[ $EUID -ne 0 ]]; then
    err "请以 root 或 sudo 运行此脚本。"
    exit 1
fi

# ---------- 域名格式校验 ----------
valid_domain() {
    [[ "$1" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(\.[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)+$ ]]
}

ask_domain() {
    local prompt="$1" default="${2:-}" varname="$3"
    local input
    while true; do
        if ! read -rp "${prompt}" input; then
            err "读取输入失败（stdin 已关闭）。"
            exit 1
        fi
        input="${input:-$default}"
        if valid_domain "$input"; then
            printf -v "$varname" '%s' "$input"
            return 0
        fi
        warn "域名格式不合法，请重新输入。"
    done
}

# ---------- 交互输入 ----------
ask_domain "反代域名 (如 ao3.example.com): " "" PROXY_DOMAIN
ask_domain "媒体域名 (直接回车复用 ${PROXY_DOMAIN}): " "${PROXY_DOMAIN}" MEDIA_DOMAIN

read -rp "是否为该域名申请 Let's Encrypt SSL 证书? [Y/n]: " SSL_ANSWER || SSL_ANSWER=""
SSL_ANSWER="${SSL_ANSWER:-Y}"
if [[ "$SSL_ANSWER" =~ ^[Yy]([Ee][Ss])?$ ]]; then
    ENABLE_SSL=yes
    while true; do
        if ! read -rp "Let's Encrypt 通知邮箱: " SSL_EMAIL; then
            err "读取输入失败。"
            exit 1
        fi
        if [[ "$SSL_EMAIL" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]]; then
            break
        fi
        warn "邮箱格式不合法，请重新输入。"
    done
else
    ENABLE_SSL=no
    SSL_EMAIL=""
    warn "已选择不申请 SSL，仅启用 HTTP 反代。"
fi

read -rp "是否安装定时健康检查 (cron + 可选 webhook)? [y/N]: " HC_ANSWER || HC_ANSWER=""
HC_ANSWER="${HC_ANSWER:-N}"
if [[ "$HC_ANSWER" =~ ^[Yy]([Ee][Ss])?$ ]]; then
    ENABLE_HEALTHCHECK=yes
    read -rp "可选: webhook URL (留空则不推送): " ALERT_WEBHOOK || ALERT_WEBHOOK=""
else
    ENABLE_HEALTHCHECK=no
    ALERT_WEBHOOK=""
fi

echo
log "配置摘要："
echo "    反代域名 : ${PROXY_DOMAIN}"
echo "    媒体域名 : ${MEDIA_DOMAIN}"
echo "    SSL      : ${ENABLE_SSL}"
[[ "$ENABLE_SSL" == "yes" ]] && echo "    证书邮箱 : ${SSL_EMAIL}"
echo "    健康检查 : ${ENABLE_HEALTHCHECK}"
[[ "$ENABLE_HEALTHCHECK" == "yes" && -n "$ALERT_WEBHOOK" ]] && echo "    Webhook  : ${ALERT_WEBHOOK}"
echo

# ---------- 包管理器 ----------
if command -v apt-get >/dev/null 2>&1; then
    PKG_MGR="apt"
elif command -v dnf >/dev/null 2>&1; then
    PKG_MGR="dnf"
elif command -v yum >/dev/null 2>&1; then
    PKG_MGR="yum"
else
    err "未识别的包管理器（需要 apt / dnf / yum）。"
    exit 1
fi
log "包管理器: ${PKG_MGR}"

# ---------- 预检：上游连通性 ----------
preflight_upstream() {
    log "预检：测试到 AO3 上游的连通性..."
    local code
    code=$(curl -sS -o /dev/null -w "%{http_code}" --max-time 15 \
        "https://${UPSTREAM_MAIN}" 2>/dev/null || echo "000")
    if [[ "$code" == "000" ]]; then
        err "服务器无法访问 https://${UPSTREAM_MAIN} (curl 无响应)"
        err "反代的前提是这台服务器本身能直连 AO3。请检查网络、DNS 或出口限制。"
        exit 1
    fi
    log "主站上游可达 (HTTP ${code})"

    code=$(curl -sS -o /dev/null -w "%{http_code}" --max-time 15 \
        "https://${UPSTREAM_MEDIA}" 2>/dev/null || echo "000")
    if [[ "$code" == "000" ]]; then
        warn "无法访问 https://${UPSTREAM_MEDIA}，媒体子域反代可能不可用。"
    else
        log "媒体上游可达 (HTTP ${code})"
    fi
}

# ---------- 预检：磁盘 ----------
check_disk() {
    local avail_mb
    avail_mb=$(df -Pm /etc 2>/dev/null | awk 'NR==2 {print $4}')
    if [[ -n "${avail_mb:-}" && "$avail_mb" =~ ^[0-9]+$ && "$avail_mb" -lt 200 ]]; then
        warn "/etc 所在分区可用空间不足 200MB（当前 ${avail_mb}MB），配置或证书写入可能失败。"
    fi
}

# ---------- 预检：DNS ----------
check_dns() {
    local domain="$1"
    local ip=""
    if command -v getent >/dev/null 2>&1; then
        ip=$(getent ahostsv4 "$domain" 2>/dev/null | awk 'NR==1 {print $1}')
    fi
    if [[ -z "$ip" ]]; then
        warn "域名 ${domain} 当前无法解析，A 记录可能尚未生效。配置仍会写入，但访问将失败。"
    else
        log "域名 ${domain} 解析到 ${ip}"
    fi
}

# ---------- 预检：端口占用 ----------
check_port() {
    local port="$1"
    if ! command -v ss >/dev/null 2>&1; then return; fi
    local owners
    owners=$(ss -ltnp 2>/dev/null | grep ":${port} " || true)
    if [[ -n "$owners" ]] && ! echo "$owners" | grep -q "nginx"; then
        warn "端口 ${port} 已被非 Nginx 进程占用，后续配置可能冲突："
        echo "$owners" >&2
    fi
}

preflight_upstream
check_disk
check_dns "$PROXY_DOMAIN"
[[ "$MEDIA_DOMAIN" != "$PROXY_DOMAIN" ]] && check_dns "$MEDIA_DOMAIN"
check_port 80
[[ "$ENABLE_SSL" == "yes" ]] && check_port 443

# ---------- 安装依赖 ----------
if [[ "$PKG_MGR" == "apt" ]]; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq nginx curl openssl
    if [[ "$ENABLE_SSL" == "yes" ]]; then
        apt-get install -y -qq certbot python3-certbot-nginx
    fi
else
    if ! rpm -q epel-release >/dev/null 2>&1; then
        "$PKG_MGR" install -y epel-release
    fi
    "$PKG_MGR" install -y nginx curl openssl
    if [[ "$ENABLE_SSL" == "yes" ]]; then
        "$PKG_MGR" install -y certbot python3-certbot-nginx
    fi
fi

systemctl enable --now nginx
log "Nginx 已启动并设为开机自启。"

# ---------- WebSocket map ----------
cat > "$MAP_CONF" <<'EOF'
map $http_upgrade $connection_upgrade {
    default upgrade;
    ''      close;
}
EOF

# ---------- location 生成函数 ----------
emit_location_root() {
    local up_name="$1" up_host="$2"
    cat <<EOF
    location / {
        proxy_pass https://${up_name};
        proxy_ssl_server_name on;
        proxy_ssl_name ${up_host};
        proxy_ssl_protocols TLSv1.2 TLSv1.3;
        proxy_ssl_verify off;
        proxy_set_header Host ${up_host};
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header X-Forwarded-Host \$host;
        proxy_set_header Cookie \$http_cookie;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection \$connection_upgrade;
    }
EOF
}

emit_location_static() {
    local up_name="$1" up_host="$2"
    cat <<EOF
    location ~* \.(gif|png|jpg|jpeg|webp|svg|ico|css|js|woff|woff2|ttf|eot)\$ {
        proxy_pass https://${up_name};
        proxy_ssl_server_name on;
        proxy_ssl_name ${up_host};
        proxy_ssl_verify off;
        proxy_set_header Host ${up_host};
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        set \$has_cookie 0;
        if (\$http_cookie) { set \$has_cookie 1; }
        proxy_cache_bypass \$has_cookie;
        proxy_no_cache \$has_cookie;
        expires 7d;
        add_header Cache-Control "public, max-age=604800";
    }
EOF
}

# ---------- 生成 Nginx 配置 ----------
: > "$SITE_CONF"

{
cat <<EOF
# ============================================================
# AO3 反向代理 — 由自动化脚本生成
# 模式: $([[ "$ENABLE_SSL" == "yes" ]] && echo "HTTPS" || echo "HTTP-only")
# 上游: ${UPSTREAM_MAIN} / ${UPSTREAM_MEDIA}
# ============================================================

upstream ao3_main  { server ${UPSTREAM_MAIN}:443; }
upstream ao3_media { server ${UPSTREAM_MEDIA}:443; }
EOF

if [[ "$ENABLE_SSL" == "yes" ]]; then
    cat <<EOF

server {
    listen 80;
    listen [::]:80;
    server_name ${PROXY_DOMAIN};

    location ^~ /.well-known/acme-challenge/ {
        root /var/www/html;
        default_type "text/plain";
    }
    location / {
        return 301 https://\$host\$request_uri;
    }
}

server {
    listen 443 ssl http2;
    listen [::]:443 ssl http2;
    server_name ${PROXY_DOMAIN};

    ssl_certificate     /etc/letsencrypt/live/${PROXY_DOMAIN}/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/${PROXY_DOMAIN}/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_prefer_server_ciphers off;
    ssl_session_cache shared:SSL:10m;
    ssl_session_timeout 1d;

    proxy_buffering off;
    proxy_request_buffering off;
    proxy_http_version 1.1;
    proxy_connect_timeout 30s;
    proxy_read_timeout 120s;
    proxy_send_timeout 120s;
EOF
    emit_location_static ao3_main "$UPSTREAM_MAIN"
    emit_location_root   ao3_main "$UPSTREAM_MAIN"
    echo "}"
else
    cat <<EOF

server {
    listen 80;
    listen [::]:80;
    server_name ${PROXY_DOMAIN};

    proxy_buffering off;
    proxy_request_buffering off;
    proxy_http_version 1.1;
    proxy_connect_timeout 30s;
    proxy_read_timeout 120s;
    proxy_send_timeout 120s;
EOF
    emit_location_static ao3_main "$UPSTREAM_MAIN"
    emit_location_root   ao3_main "$UPSTREAM_MAIN"
    echo "}"
fi

if [[ "$MEDIA_DOMAIN" != "$PROXY_DOMAIN" ]]; then
    if [[ "$ENABLE_SSL" == "yes" ]]; then
        cat <<EOF

server {
    listen 80;
    listen [::]:80
