#!/usr/bin/env bash
set -Eeuo pipefail

# ============================================================
# AO3 反向代理一键部署脚本
# 支持: Ubuntu / Debian (apt) 与 CentOS / RHEL (yum/dnf)
# 上游: archiveofourown.org + media.archiveofourown.org
# 功能:
#   - 交互式域名输入 + 格式校验（支持 curl | bash 管道模式）
#   - 可选 Let's Encrypt SSL 开关（Y/n）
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
NC='\033[0m'

log()  { echo -e "${GREEN}[OK]${NC} $*"; }
warn() { echo -e "${YELLOW}[WARN]${NC} $*"; }
err()  { echo -e "${RED}[ERR]${NC} $*" >&2; }

# ---------- 0. 全局错误捕获 ----------
on_error() {
    local exit_code=$?
    local line_no=$1
    local cmd="${BASH_COMMAND:-unknown}"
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

# ---------- 2. 终端安全读取函数 ----------
# 说明: 当通过 curl | sudo bash 执行时，stdin 是脚本管道，
# 普通 read 会读到 EOF。这里强制从 /dev/tty 读取交互输入。
ask_tty() {
    local prompt="$1"
    local var_name="$2"
    local default_val="${3:-}"
    local input=""

    if ! exec 3</dev/tty 2>/dev/null; then
        err "无法访问交互终端 /dev/tty。"
        err "请改用先下载再执行的命令："
        err "curl -fsSL -o /tmp/install.sh https://raw.githubusercontent.com/chen-blip777/ao3/main/install.sh"
        err "sudo bash /tmp/install.sh"
        exit 1
    fi

    while true; do
        printf "%s" "$prompt" >&2
        if ! IFS= read -r input <&3; then
            exec 3<&- 2>/dev/null || true
            err "读取输入失败（终端已关闭或收到 EOF）。"
            exit 1
        fi

        # 去掉首尾空白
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

valid_domain() {
    local d="$1"
    [[ "$d" =~ ^([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,63}$ ]]
}

# ---------- 3. 交互输入 ----------
while true; do
    ask_tty "反代域名（如 ao3.example.com）: " PROXY_DOMAIN
    if valid_domain "$PROXY_DOMAIN"; then
        break
    fi
    warn "域名格式不合法: ${PROXY_DOMAIN}，请重新输入。"
done

ask_tty "媒体域名（直接回车复用 ${PROXY_DOMAIN}）: " MEDIA_DOMAIN "$PROXY_DOMAIN"
while ! valid_domain "$MEDIA_DOMAIN"; do
    warn "媒体域名格式不合法: ${MEDIA_DOMAIN}"
    ask_tty "请重新输入媒体域名（回车复用 ${PROXY_DOMAIN}）: " MEDIA_DOMAIN "$PROXY_DOMAIN"
done

while true; do
    ask_tty "是否为该域名申请 Let's Encrypt SSL 证书? [Y/n]: " SSL_ANSWER "Y"
    case "$SSL_ANSWER" in
        [Yy]|[Yy][Ee][Ss])
            ENABLE_SSL="yes"
            break
            ;;
        [Nn]|[Nn][Oo])
            ENABLE_SSL="no"
            break
            ;;
        *)
            warn "请输入 Y 或 n。"
            ;;
    esac
done

SSL_EMAIL=""
if [[ "$ENABLE_SSL" == "yes" ]]; then
    while true; do
        ask_tty "Let's Encrypt 通知邮箱: " SSL_EMAIL
        if [[ "$SSL_EMAIL" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]]; then
            break
        fi
        warn "邮箱格式不合法，请重新输入。"
    done
else
    warn "已选择不申请 SSL，仅启用 HTTP 反代。"
fi

echo >&2
log "配置摘要："
echo "    反代域名 : ${PROXY_DOMAIN}" >&2
echo "    媒体域名 : ${MEDIA_DOMAIN}" >&2
echo "    SSL      : ${ENABLE_SSL}" >&2
if [[ "$ENABLE_SSL" == "yes" ]]; then
    echo "    证书邮箱 : ${SSL_EMAIL}" >&2
fi
echo >&2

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
log "包管理器: ${PKG_MGR}"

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

log "安装基础依赖 (curl / openssl)..."
install_base_deps

# ---------- 5. 预检 ----------
preflight_check() {
    log "预检：检查磁盘空间..."
    local avail_mb
    avail_mb=$(df -Pm /etc | awk 'NR==2 {print $4}')
    if [[ "${avail_mb:-0}" -lt 200 ]]; then
        warn "/etc 所在分区可用空间不足 200MB（当前 ${avail_mb}MB）。"
    fi

    log "预检：检查域名解析..."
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

    log "预检：测试到 AO3 上游的连通性..."
    local code_main code_media
    code_main=$(curl -sS --max-time 15 -o /dev/null -w "%{http_code}" "https://${UPSTREAM_MAIN}" 2>/dev/null || echo "000")
    if [[ "$code_main" == "000" ]]; then
        err "服务器无法建立到 https://${UPSTREAM_MAIN} 的连接。"
        err "反代前提是这台服务器本身能直连 AO3，请检查网络/DNS/出口限制。"
        exit 1
    fi
    log "上游 ${UPSTREAM_MAIN} 可达（HTTP ${code_main}）。"

    code_media=$(curl -sS --max-time 15 -o /dev/null -w "%{http_code}" "https://${UPSTREAM_MEDIA}" 2>/dev/null || echo "000")
    if [[ "$code_media" == "000" ]]; then
        warn "无法连接 https://${UPSTREAM_MEDIA}，媒体子域反代可能不可用。"
    else
        log "上游 ${UPSTREAM_MEDIA} 可达（HTTP ${code_media}）。"
    fi
}
preflight_check

# ---------- 6. 安装 Nginx / Certbot ----------
log "安装 Nginx 及 SSL 依赖..."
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

# ---------- 9. 准备 SSL 证书（临时自签或复用已有） ----------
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

# 根据证书模式返回证书路径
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

# ---------- 10. 生成 Nginx 配置辅助函数 ----------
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
        proxy_set_header
