#!/usr/bin/env bash
set -Eeuo pipefail

# ============================================================
# AO3 反向代理一键部署脚本
# 支持: Ubuntu / Debian (apt) 与 CentOS / RHEL (yum/dnf)
# 上游: archiveofourown.org + media.archiveofourown.org
# 功能:
#   - 分步交互提示 + 输入校验 + 自动纠正常见格式
#   - 可选 Let's Encrypt SSL 开关（Y/n）
#   - 兼容 curl | sudo bash（强制从 /dev/tty 读取输入）
#   - 行级错误捕获 / 预检 / 部署后自检 / 证书有效期检查
# ============================================================

UPSTREAM_MAIN="archiveofourown.org"
UPSTREAM_MEDIA="media.archiveofourown.org"
NGINX_CONF_DIR="/etc/nginx/conf.d"
SITE_CONF="${NGINX_CONF_DIR}/ao3-proxy.conf"
MAP_CONF="${NGINX_CONF_DIR}/00-websocket-map.conf"
WEBROOT="/var/www/html"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

log()  { echo -e "${GREEN}[OK]${NC} $*" >&2; }
info() { echo -e "${CYAN}[INFO]${NC} $*" >&2; }
warn() { echo -e "${YELLOW}[WARN]${NC} $*" >&2; }
err()  { echo -e "${RED}[ERR]${NC} $*" >&2; }

banner() {
    echo >&2
    echo -e "${GREEN}============================================================${NC}" >&2
    echo -e "${GREEN} $*${NC}" >&2
    echo -e "${GREEN}============================================================${NC}" >&2
}

# ---------- 0. 全局错误捕获 ----------
on_error() {
    local exit_code=$?
    local line_no=$1
    local cmd="${BASH_COMMAND:-unknown}"
    echo >&2
    echo -e "${RED}[FATAL]${NC} 脚本在第 ${line_no} 行失败 (exit=${exit_code})" >&2
    echo -e "${RED}[FATAL]${NC} 失败命令: ${cmd}" >&2
    echo -e "${YELLOW}[HINT]${NC} 配置文件路径: ${SITE_CONF}" >&2
    echo -e "${YELLOW}[HINT]${NC} 可手动执行 nginx -t 查看语法错误。" >&2
    exit "${exit_code}"
}
trap 'on_error ${LINENO}' ERR

# ---------- 1. root 检查 ----------
if [[ $EUID -ne 0 ]]; then
    err "请以 root 或 sudo 运行此脚本。"
    exit 1
fi

# ---------- 2. 终端安全读取 ----------
# 兼容 curl ... | sudo bash：强制从 /dev/tty 读取键盘输入
open_tty() {
    if ! { exec 3</dev/tty; } 2>/dev/null; then
        err "无法打开交互终端 /dev/tty。"
        err "请改用“先下载再执行”的方式："
        err "  curl -fsSL -o /tmp/ao3-proxy-install.sh https://raw.githubusercontent.com/chen-blip777/ao3/main/install.sh"
        err "  sudo bash /tmp/ao3-proxy-install.sh"
        exit 1
    fi
}
close_tty() {
    { exec 3<&-; } 2>/dev/null || true
}
trap 'close_tty' EXIT

open_tty

ask_tty() {
    local prompt="$1"
    local var_name="$2"
    local default_val="${3:-}"
    local input=""

    while true; do
        printf "%s" "$prompt" >&2
        if ! IFS= read -r input <&3; then
            err "读取输入失败（终端已关闭或收到 EOF）。"
            exit 1
        fi

        input="$(printf '%s' "$input" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"

        if [[ -z "$input" && -n "$default_val" ]]; then
            input="$default_val"
        fi

        if [[ -n "$input" ]]; then
            printf -v "$var_name" '%s' "$input"
            return 0
        fi

        warn "输入不能为空，请重新输入。"
    done
}

normalize_domain() {
    local d="$1"
    d="${d,,}"
    d="${d#http://}"
    d="${d#https://}"
    d="${d%%/*}"
    d="${d%%:*}"
    d="${d%.}"
    printf '%s' "$d"
}

valid_domain() {
    local d="$1"
    [[ "$d" =~ ^([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,63}$ ]]
}

# ---------- 3. 分步交互输入 ----------
banner "步骤 1/4：配置反向代理主域名"
info "用途：用户访问 AO3 反代时使用的域名。"
info "要求：填写已解析到本服务器 IP 的域名，例如：ao3.example.com"
info "注意：只需填写域名本身，不要带 http://、https:// 或路径。"
info "提示：如果误填了 https://ao3.example.com/，脚本会自动帮你去掉前后缀。"
echo >&2

while true; do
    ask_tty "请输入反代域名: " RAW_DOMAIN
    PROXY_DOMAIN="$(normalize_domain "$RAW_DOMAIN")"
    if [[ "$PROXY_DOMAIN" != "$RAW_DOMAIN" ]]; then
        info "已自动整理输入为: ${PROXY_DOMAIN}"
    fi
    if valid_domain "$PROXY_DOMAIN"; then
        log "主域名配置为: ${PROXY_DOMAIN}"
        break
    fi
    warn "域名格式不合法: ${PROXY_DOMAIN}"
    warn "正确示例: ao3.example.com（不能含空格、中文、下划线、端口或路径）"
done

echo >&2
banner "步骤 2/4：配置媒体域名（可选）"
info "用途：AO3 图片/静态媒体资源使用的域名。"
info "默认：直接按回车，复用主域名 ${PROXY_DOMAIN}"
info "如果单独配置，请填写如 media.ao3.example.com 并确保已解析到本机。"
echo >&2

while true; do
    ask_tty "请输入媒体域名 [直接回车复用 ${PROXY_DOMAIN}]: " RAW_MEDIA_DOMAIN "$PROXY_DOMAIN"
    MEDIA_DOMAIN="$(normalize_domain "$RAW_MEDIA_DOMAIN")"
    if [[ "$MEDIA_DOMAIN" != "$RAW_MEDIA_DOMAIN" ]]; then
        info "已自动整理输入为: ${MEDIA_DOMAIN}"
    fi
    if valid_domain "$MEDIA_DOMAIN"; then
        log "媒体域名配置为: ${MEDIA_DOMAIN}"
        break
    fi
    warn "媒体域名格式不合法: ${MEDIA_DOMAIN}"
    warn "正确示例: media.ao3.example.com，或直接回车复用主域名。"
done

echo >&2
banner "步骤 3/4：是否申请 Let's Encrypt SSL 证书"
info "选择 Y（默认）：自动申请免费 HTTPS 证书，需要域名已解析到本机且放行 80/443 端口。"
info "选择 n         ：仅启用 HTTP 反向代理，不安装证书，也不启用 443 端口。"
info "说明：证书申请由 Certbot 完成，后续会自动续期。"
echo >&2

while true; do
    ask_tty "是否为域名 ${PROXY_DOMAIN} 申请 SSL 证书? [Y/n]: " SSL_ANSWER "Y"
    case "${SSL_ANSWER,,}" in
        y|yes)
            ENABLE_SSL="yes"
            log "已选择：启用 HTTPS（申请 Let's Encrypt 证书）"
            break
            ;;
        n|no)
            ENABLE_SSL="no"
            warn "已选择：仅启用 HTTP 反向代理（不申请 SSL）"
            break
            ;;
        *)
            warn "请输入 Y 或 n。"
            ;;
    esac
done

SSL_EMAIL=""
if [[ "$ENABLE_SSL" == "yes" ]]; then
    echo >&2
    banner "步骤 4/4：填写 Let's Encrypt 证书通知邮箱"
    info "用途：证书到期提醒/紧急通知，不会公开显示。"
    info "示例：admin@example.com"
    echo >&2

    while true; do
        ask_tty "请输入证书通知邮箱: " SSL_EMAIL
        if [[ "$SSL_EMAIL" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]]; then
            log "通知邮箱配置为: ${SSL_EMAIL}"
            break
        fi
        warn "邮箱格式不合法，请重新输入。示例: admin@example.com"
    done
else
    echo >&2
    info "步骤 4/4：已跳过 SSL，因此无需填写证书邮箱。"
fi
# ---------- 安装前确认 ----------
echo >&2
banner "安装前配置确认"
echo "  1. 反向代理域名 : ${PROXY_DOMAIN}" >&2
echo "  2. 媒体域名     : ${MEDIA_DOMAIN}" >&2
echo "  3. SSL 证书     : ${ENABLE_SSL}" >&2
if [[ "$ENABLE_SSL" == "yes" ]]; then
    echo "  4. 证书通知邮箱 : ${SSL_EMAIL}" >&2
    echo "  5. 最终访问地址 : https://${PROXY_DOMAIN}" >&2
else
    echo "  4. 最终访问地址 : http://${PROXY_DOMAIN}" >&2
fi
echo >&2

while true; do
    ask_tty "确认以上配置并开始安装? [Y/n]: " CONFIRM_ANSWER "Y"
    case "${CONFIRM_ANSWER,,}" in
        y|yes) break ;;
        n|no)
            warn "已取消安装。"
            exit 0
            ;;
        *) warn "请输入 Y 或 n。" ;;
    esac
done

# ---------- 4. 包管理器检测 ----------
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
log "检测到包管理器: ${PKG_MGR}"

install_base_deps() {
    if [[ "$PKG_MGR" == "apt" ]]; then
        export DEBIAN_FRONTEND=noninteractive
        apt-get update -qq </dev/null
        apt-get install -y -qq curl openssl ca-certificates </dev/null
    else
        if ! rpm -q epel-release >/dev/null 2>&1; then
            "$PKG_MGR" install -y epel-release </dev/null || true
        fi
        "$PKG_MGR" install -y curl openssl ca-certificates </dev/null
    fi
}

install_nginx_deps() {
    if [[ "$PKG_MGR" == "apt" ]]; then
        export DEBIAN_FRONTEND=noninteractive
        apt-get install -y -qq nginx </dev/null
        if [[ "$ENABLE_SSL" == "yes" ]]; then
            apt-get install -y -qq certbot python3-certbot-nginx </dev/null
        fi
    else
        "$PKG_MGR" install -y nginx </dev/null
        if [[ "$ENABLE_SSL" == "yes" ]]; then
            "$PKG_MGR" install -y certbot python3-certbot-nginx </dev/null
        fi
    fi
}

banner "开始安装基础依赖"
log "安装基础依赖 (curl / openssl)..."
install_base_deps

# ---------- 5. 预检 ----------
banner "环境预检"

log "预检 1/3：检查磁盘空间..."
avail_mb=$(df -Pm /etc | awk 'NR==2 {print $4}')
if [[ "${avail_mb:-0}" -lt 200 ]]; then
    warn "/etc 所在分区可用空间不足 200MB（当前 ${avail_mb}MB）。"
else
    log "/etc 分区可用空间: ${avail_mb}MB"
fi

log "预检 2/3：检查域名解析..."
check_dns() {
    local d="$1"
    local ip
    ip=$(getent ahostsv4 "$d" 2>/dev/null | awk 'NR==1 {print $1}' || true)
    if [[ -z "$ip" ]]; then
        warn "域名 ${d} 当前无法解析，请确认 A 记录已生效。"
    else
        log "域名 ${d} 解析到 ${ip}"
    fi
}
check_dns "$PROXY_DOMAIN"
if [[ "$MEDIA_DOMAIN" != "$PROXY_DOMAIN" ]]; then
    check_dns "$MEDIA_DOMAIN"
fi

log "预检 3/3：测试到 AO3 上游的连通性..."
code_main=$(curl -sS --max-time 15 -o /dev/null -w "%{http_code}" "https://${UPSTREAM_MAIN}" 2>/dev/null) || code_main="000"
if [[ "$code_main" == "000" ]]; then
    err "服务器无法建立到 https://${UPSTREAM_MAIN} 的连接。"
    err "反代前提是这台服务器本身能直连 AO3，请检查网络/DNS/出口限制。"
    exit 1
fi
log "上游 ${UPSTREAM_MAIN} 可达（HTTP ${code_main}）。"

code_media=$(curl -sS --max-time 15 -o /dev/null -w "%{http_code}" "https://${UPSTREAM_MEDIA}" 2>/dev/null) || code_media="000"
if [[ "$code_media" == "000" ]]; then
    warn "无法连接 https://${UPSTREAM_MEDIA}，媒体子域反代可能不可用。"
else
    log "上游 ${UPSTREAM_MEDIA} 可达（HTTP ${code_media}）。"
fi

# ---------- 6. 安装 Nginx / Certbot ----------
banner "安装 Nginx 与 SSL 组件"
install_nginx_deps

systemctl enable --now nginx </dev/null
log "Nginx 已启动并设为开机自启。"

# ---------- 7. 端口占用检查 ----------
check_port_conflict() {
    local port="$1"
    if command -v ss >/dev/null 2>&1; then
        local line
        line=$(ss -ltnp 2>/dev/null | grep ":${port} " || true)
        if [[ -n "$line" && "$line" != *nginx* ]]; then
            warn "端口 ${port} 可能被非 Nginx 进程占用: ${line}"
        fi
    fi
}
check_port_conflict 80
if [[ "$ENABLE_SSL" == "yes" ]]; then
    check_port_conflict 443
fi

# ---------- 8. WebSocket map ----------
cat > "$MAP_CONF" <<'EOF'
map $http_upgrade $connection_upgrade {
    default upgrade;
    ''      close;
}
EOF

mkdir -p "$WEBROOT"

# ---------- 9. 准备 SSL 证书 ----------
declare -A CERT_MODE_MAP=()

prepare_ssl_for_domain() {
    local domain="$1"
    if [[ -f "/etc/letsencrypt/live/${domain}/fullchain.pem" && -f "/etc/letsencrypt/live/${domain}/privkey.pem" ]]; then
        log "检测到 ${domain} 已有 Let's Encrypt 证书，将直接复用。"
        CERT_MODE_MAP["$domain"]="live"
        return
    fi

    local tmp_dir="/etc/nginx/ssl/${domain}"
    mkdir -p "$tmp_dir"
    openssl req -x509 -nodes -newkey rsa:2048 -days 1 \
        -keyout "${tmp_dir}/privkey.pem" \
        -out "${tmp_dir}/fullchain.pem" \
        -subj "/CN=${domain}" >/dev/null 2>&1
    warn "已为 ${domain} 生成临时自签证书（Certbot 将替换）。"
    CERT_MODE_MAP["$domain"]="temp"
}

if [[ "$ENABLE_SSL" == "yes" ]]; then
    prepare_ssl_for_domain "$PROXY_DOMAIN"
    if [[ "$MEDIA_DOMAIN" != "$PROXY_DOMAIN" ]]; then
        prepare_ssl_for_domain "$MEDIA_DOMAIN"
    fi
fi

cert_path_for() {
    local domain="$1"
    local kind="$2"
    if [[ "${CERT_MODE_MAP[$domain]:-temp}" == "live" ]]; then
        if [[ "$kind" == "cert" ]]; then
            echo "/etc/letsencrypt/live/${domain}/fullchain.pem"
        else
            echo "/etc/letsencrypt/live/${domain}/privkey.pem"
        fi
    else
        if [[ "$kind" == "cert" ]]; then
            echo "/etc/nginx/ssl/${domain}/fullchain.pem"
        else
            echo "/etc/nginx/ssl/${domain}/privkey.pem"
        fi
    fi
}
# ---------- 10. Nginx 配置辅助函数 ----------
emit_proxy_common() {
    local up_name="$1"
    local up_host="$2"
    cat <<EOF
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
        proxy_redirect https://${up_host}/ \$scheme://\$host/;
        proxy_redirect http://${up_host}/ \$scheme://\$host/;
EOF
}

emit_location_static() {
    local up_name="$1"
    local up_host="$2"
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
        proxy_set_header Cookie \$http_cookie;
        set \$has_cookie 0;
        if (\$http_cookie) { set \$has_cookie 1; }
        proxy_cache_bypass \$has_cookie;
        proxy_no_cache \$has_cookie;
        expires 7d;
        add_header Cache-Control "public, max-age=604800";
    }
EOF
}

emit_location_root() {
    local up_name="$1"
    local up_host="$2"
    echo "    location / {"
    emit_proxy_common "$up_name" "$up_host"
    echo "    }"
}

# ---------- 11. 写入主配置 ----------
banner "生成 Nginx 反向代理配置"
: > "$SITE_CONF"

cat >> "$SITE_CONF" <<EOF
# ============================================================
# AO3 反向代理 — 自动生成
# 模式: $([[ "$ENABLE_SSL" == "yes" ]] && echo "HTTPS" || echo "HTTP-only")
# 上游: ${UPSTREAM_MAIN} / ${UPSTREAM_MEDIA}
# ============================================================

upstream ao3_main  { server ${UPSTREAM_MAIN}:443; }
upstream ao3_media { server ${UPSTREAM_MEDIA}:443; }
EOF

if [[ "$ENABLE_SSL" == "yes" ]]; then
    MAIN_CERT=$(cert_path_for "$PROXY_DOMAIN" cert)
    MAIN_KEY=$(cert_path_for "$PROXY_DOMAIN" key)

    cat >> "$SITE_CONF" <<EOF

server {
    listen 80;
    listen [::]:80;
    server_name ${PROXY_DOMAIN};

    location ^~ /.well-known/acme-challenge/ {
        root ${WEBROOT};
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

    ssl_certificate     ${MAIN_CERT};
    ssl_certificate_key ${MAIN_KEY};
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
    emit_location_static ao3_main "$UPSTREAM_MAIN" >> "$SITE_CONF"
    emit_location_root   ao3_main "$UPSTREAM_MAIN" >> "$SITE_CONF"
    echo "}" >> "$SITE_CONF"
else
    cat >> "$SITE_CONF" <<EOF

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
    emit_location_static ao3_main "$UPSTREAM_MAIN" >> "$SITE_CONF"
    emit_location_root   ao3_main "$UPSTREAM_MAIN" >> "$SITE_CONF"
    echo "}" >> "$SITE_CONF"
fi

if [[ "$MEDIA_DOMAIN" != "$PROXY_DOMAIN" ]]; then
    if [[ "$ENABLE_SSL" == "yes" ]]; then
        MEDIA_CERT=$(cert_path_for "$MEDIA_DOMAIN" cert)
        MEDIA_KEY=$(cert_path_for "$MEDIA_DOMAIN" key)

        cat >> "$SITE_CONF" <<EOF

server {
    listen 80;
    listen [::]:80;
    server_name ${MEDIA_DOMAIN};

    location ^~ /.well-known/acme-challenge/ {
        root ${WEBROOT};
        default_type "text/plain";
    }
    location / {
        return 301 https://\$host\$request_uri;
    }
}

server {
    listen 443 ssl http2;
    listen [::]:443 ssl http2;
    server_name ${MEDIA_DOMAIN};

    ssl_certificate     ${MEDIA_CERT};
    ssl_certificate_key ${MEDIA_KEY};
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_prefer_server_ciphers off;

    proxy_buffering off;
    proxy_request_buffering off;
    proxy_http_version 1.1;
    proxy_connect_timeout 30s;
    proxy_read_timeout 120s;
    proxy_send_timeout 120s;
EOF
        emit_location_root ao3_media "$UPSTREAM_MEDIA" >> "$SITE_CONF"
        echo "}" >> "$SITE_CONF"
    else
        cat >> "$SITE_CONF" <<EOF

server {
    listen 80;
    listen [::]:80;
    server_name ${MEDIA_DOMAIN};

    proxy_buffering off;
    proxy_request_buffering off;
    proxy_http_version 1.1;
EOF
        emit_location_root ao3_media "$UPSTREAM_MEDIA" >> "$SITE_CONF"
        echo "}" >> "$SITE_CONF"
    fi
fi

log "Nginx 配置文件已写入: ${SITE_CONF}"

# ---------- 12. 测试并重载 ----------
nginx -t </dev/null
systemctl reload nginx </dev/null
log "Nginx 配置测试通过并已重载。"

# ---------- 13. 申请正式证书 ----------
if [[ "$ENABLE_SSL" == "yes" ]]; then
    banner "申请 Let's Encrypt SSL 证书"
    for d in "$PROXY_DOMAIN" "$MEDIA_DOMAIN"; do
        [[ -z "${CERT_MODE_MAP[$d]:-}" ]] && continue
        [[ "${CERT_MODE_MAP[$d]}" != "temp" ]] && continue

        log "正在为 ${d} 申请正式证书..."
        if ! certbot certonly --webroot -w "$WEBROOT" -d "$d" \
            --non-interactive --agree-tos -m "$SSL_EMAIL" </dev/null; then
            err "为 ${d} 申请证书失败。"
            err "请检查：1) 域名 A 记录是否指向本机 2) 防火墙/安全组是否放行 80 端口。"
            err "当前仍保留临时自签证书，修复后可重新运行本脚本。"
            exit 1
        fi

        sed -i "s|/etc/nginx/ssl/${d}/fullchain.pem|/etc/letsencrypt/live/${d}/fullchain.pem|g" "$SITE_CONF"
        sed -i "s|/etc/nginx/ssl/${d}/privkey.pem|/etc/letsencrypt/live/${d}/privkey.pem|g" "$SITE_CONF"
        CERT_MODE_MAP["$d"]="live"
        log "${d} 正式证书申请成功。"
    done

    nginx -t </dev/null
    systemctl reload nginx </dev/null
    log "正式证书已配置，HTTPS 已生效。"
else
    info "已跳过 Certbot 证书申请（当前为 HTTP-only 模式）。"
fi
# ---------- 14. 部署后自检 ----------
banner "部署后自检"

SCHEME="http"
PORT="80"
if [[ "$ENABLE_SSL" == "yes" ]]; then
    SCHEME="https"
    PORT="443"
fi

if ! systemctl is-active --quiet nginx; then
    err "Nginx 服务未处于 active 状态。"
    systemctl status nginx --no-pager -l | tail -20 >&2 || true
else
    log "Nginx 服务运行正常。"
fi

url="${SCHEME}://${PROXY_DOMAIN}"
code="000"
for attempt in 1 2 3; do
    code=$(curl -sS -k -o /dev/null -w "%{http_code}" -L --max-time 25 \
        --resolve "${PROXY_DOMAIN}:${PORT}:127.0.0.1" \
        "$url" 2>/dev/null) || code="000"
    if [[ "$code" =~ ^(200|301|302|403)$ ]]; then
        break
    fi
    warn "第 ${attempt} 次探测返回 ${code}，5 秒后重试..."
    sleep 5
done

case "$code" in
    200|301|302)
        log "反代入口返回 HTTP ${code}，基本可用。"
        ;;
    403)
        warn "返回 403。反代链路已通，但 AO3 侧 Cloudflare 可能对代理 IP 发起挑战。"
        warn "浏览通常可用；登录等动态请求可能不稳定。"
        ;;
    502|503|504)
        err "返回 ${code}：Nginx 可达上游但上游响应失败。"
        err "常见原因：服务器出口 IP 被限流，或上游 TLS 握手失败。"
        journalctl -u nginx -n 20 --no-pager | grep -i "upstream\|error" >&2 || true
        ;;
    000)
        err "无法建立连接。请检查防火墙 80/443 及 Nginx 监听状态。"
        ss -ltnp | grep -E ':80|:443' || true
        ;;
    *)
        warn "返回未预期的 HTTP ${code}，请手动检查。"
        ;;
esac

check_cert_expiry() {
    local domain="$1"
    local cert="/etc/letsencrypt/live/${domain}/fullchain.pem"
    [[ -f "$cert" ]] || return 0

    local end_date days_left
    end_date=$(openssl x509 -enddate -noout -in "$cert" 2>/dev/null | cut -d= -f2 || true)
    [[ -z "$end_date" ]] && return 0

    days_left=$(( ( $(date -d "$end_date" +%s) - $(date +%s) ) / 86400 ))
    if [[ "$days_left" -lt 7 ]]; then
        warn "证书 ${domain} 仅剩 ${days_left} 天过期，请检查 certbot renew 定时任务。"
    else
        log "证书 ${domain} 有效期剩余 ${days_left} 天。"
    fi
}

if [[ "$ENABLE_SSL" == "yes" ]]; then
    check_cert_expiry "$PROXY_DOMAIN"
    if [[ "$MEDIA_DOMAIN" != "$PROXY_DOMAIN" ]]; then
        check_cert_expiry "$MEDIA_DOMAIN"
    fi
fi
# ---------- 15. 输出摘要 ----------
banner "部署完成"
echo "  访问入口 : ${SCHEME}://${PROXY_DOMAIN}" >&2
if [[ "$MEDIA_DOMAIN" != "$PROXY_DOMAIN" ]]; then
    echo "  媒体入口 : ${SCHEME}://${MEDIA_DOMAIN}" >&2
fi
echo "  SSL 模式 : ${ENABLE_SSL}" >&2
echo "  配置文件 : ${SITE_CONF}" >&2
echo "  Map 文件 : ${MAP_CONF}" >&2
echo "------------------------------------------------------------" >&2
echo "提示：" >&2
echo "  - 若日后想从 HTTP-only 升级为 HTTPS，重新运行本脚本并选 Y。" >&2
echo "  - 若启用 SSL，请确认 certbot renew 定时任务正常。" >&2
echo "============================================================" >&2
