#!/usr/bin/env bash
#
# wp-oneclick.sh —— 一键部署 WordPress（含域名绑定 + Let's Encrypt 免费证书）
#
#   组成：WordPress(Apache+PHP8.3) + MariaDB 11 + Caddy 2 + WP-CLI，全部 Docker 化
#   证书：由 Caddy 自动向 Let's Encrypt 申请、自动续期、自动 80→443 跳转
#
#   用法示例：
#     ./wp-oneclick.sh install -d blog.example.com -e me@example.com
#     ./wp-oneclick.sh add-domain www.blog.example.com
#     ./wp-oneclick.sh status
#
#   说明：需在 Linux 服务器（root）上执行；本机需能访问 Docker Hub。
#

set -Eeuo pipefail
umask 022

SCRIPT_NAME="$(basename "$0")"
DEFAULT_ROOT="/opt/wp"
STAGING_CA="https://acme-staging-v02.api.letsencrypt.org/directory"

# ---------------------------------------------------------------- 输出样式
if [ -t 1 ]; then
  R=$'\033[31m'; G=$'\033[32m'; Y=$'\033[33m'; B=$'\033[36m'; D=$'\033[2m'; N=$'\033[0m'
else
  R=''; G=''; Y=''; B=''; D=''; N=''
fi
info() { printf '%s[ … ]%s %s\n' "$B" "$N" "$*"; }
ok()   { printf '%s[ ok ]%s %s\n' "$G" "$N" "$*"; }
warn() { printf '%s[ !! ]%s %s\n' "$Y" "$N" "$*" >&2; }
die()  { printf '%s[ xx ]%s %s\n' "$R" "$N" "$*" >&2; exit 1; }
step() { printf '\n%s==>%s %s\n' "$B" "$N" "$*"; }

on_error() {
  local code=$?
  printf '\n%s部署中断（退出码 %s）。%s\n' "$R" "$code" "$N" >&2
  printf '排查：%s logs%s 查看日志；%s status%s 查看容器状态。\n' "$SCRIPT_NAME" "" "$SCRIPT_NAME" "" >&2
  exit "$code"
}
trap on_error ERR

usage() {
  cat <<EOF
${B}wp-oneclick.sh${N} —— 一键 WordPress（自动域名 + 免费证书）

用法：
  $SCRIPT_NAME <命令> [选项]

命令：
  install              部署新站点（默认命令）
  add-domain <域名>     给已有站点追加域名（自动重签证书）
  status               查看容器状态与证书有效期
  logs [服务名]         查看日志（默认全部；服务名 caddy|wordpress|db）
  restart | stop | start
  wp <参数...>          直接调用 WP-CLI，如：$SCRIPT_NAME wp plugin list
  backup               备份数据库与站点文件到 <安装目录>/backups
  destroy [--purge]    停止并删除容器（--purge 一并删除数据卷与目录）
  help

install 选项：
  -d, --domain <域名>       主域名，多个用逗号分隔（自动补 www，可 --no-www 关闭）
  -e, --email <邮箱>        ACME 通知邮箱（申请证书必填）
  -t, --title <标题>        站点标题（默认 "My WordPress"）
  -u, --admin-user <用户名> 管理员账号（默认 admin）
  -p, --admin-pass <密码>   管理员密码（默认随机生成）
      --admin-email <邮箱>  管理员邮箱（默认同 -e）
  -l, --dir <目录>          安装目录（默认 $DEFAULT_ROOT/<主域名>）
      --lang <语言>         后台语言（默认 zh_CN，留空则英文）
      --db-prefix <前缀>    数据表前缀（默认 wp_）
      --no-www             不自动附加 www 子域
      --no-dns-check       跳过 DNS 校验（域名走了 CDN / 反向代理时用）
      --staging            使用 Let's Encrypt 测试环境（调试用，浏览器会不信任）
      --self-signed        先签自签证书（DNS 未生效时试跑；之后可 add-domain 或重装转正式）
      --force              安装目录已存在时覆盖重建（不清库）
  -y, --yes                跳过交互确认

示例：
  $SCRIPT_NAME install -d blog.example.com -e me@example.com
  $SCRIPT_NAME install -d example.com,shop.example.com -e me@example.com --force
  $SCRIPT_NAME add-domain www.example.com
  $SCRIPT_NAME wp core version

提示：
  · 执行前把域名 A 记录指向本机公网 IP；脚本会先校验，不匹配则中止。
  · Let's Encrypt 同一域名每小时最多失败 5 次，调试请用 --staging。
EOF
}

# ---------------------------------------------------------------- 小工具
need_root() { [ "$(id -u)" -eq 0 ] || die "请用 root 执行（sudo -i 后再运行）。"; }

rand_hex() { openssl rand -hex "${1:-12}"; }

# 域名规范化：去协议/路径/端口，转小写
norm_domain() {
  local d="$1"
  d="${d#*://}"; d="${d%%/*}"; d="${d%%:*}"
  printf '%s' "$d" | tr '[:upper:]' '[:lower:]'
}

valid_domain() {
  printf '%s' "$1" | grep -Eq '^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,}$'
}

# 主域名 = 去掉 www. 前缀的那个（若全部带 www 则取第一个）
primary_of() {
  local list="$1" first="" d
  for d in ${list//,/ }; do
    [ -z "$first" ] && first="$d"
    case "$d" in www.*) ;; *) printf '%s' "$d"; return 0 ;; esac
  done
  printf '%s' "$first"
}

compose_detect() {
  if docker compose version >/dev/null 2>&1; then
    DC=(docker compose)
  elif command -v docker-compose >/dev/null 2>&1; then
    DC=(docker-compose)
  else
    die "未找到 docker compose 插件，请先安装 Docker（脚本可自动安装，见 install）。"
  fi
}

# ---------------------------------------------------------------- Docker
install_docker() {
  if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    ok "Docker 已就绪：$(docker --version)"
  else
    step "安装 Docker"
    command -v curl >/dev/null 2>&1 || die "缺少 curl，请先安装：apt install -y curl"
    local url="${DOCKER_INSTALL_URL:-https://get.docker.com}"
    info "使用官方脚本：$url"
    curl -fsSL "$url" | sh || die "Docker 安装失败；国内网络可改用镜像源，例如 DOCKER_INSTALL_URL=https://mirrors.aliyun.com/docker-ce/linux/static/stable.sh（或手动安装 docker-ce）"
    systemctl enable --now docker >/dev/null 2>&1 || true
    docker info >/dev/null 2>&1 || die "Docker 已安装但服务未启动，请检查 systemctl status docker"
    ok "Docker 安装完成：$(docker --version)"
  fi

  compose_detect
  ok "Compose：$("${DC[@]}" version --short 2>/dev/null || echo "${DC[*]}")"

  # 配置加速器（仅当用户显式提供）
  if [ -n "${DOCKER_REGISTRY_MIRROR:-}" ] && [ -f /etc/docker/daemon.json ]; then
    grep -q "$DOCKER_REGISTRY_MIRROR" /etc/docker/daemon.json || warn "daemon.json 未包含镜像加速地址，如需加速请手动配置"
  fi
}

# ---------------------------------------------------------------- 环境检查
check_ports() {
  local p
  for p in 80 443; do
    if ss -lntH "sport = :$p" 2>/dev/null | grep -q .; then
      # 已被本项目占用则允许（重复部署）
      if docker ps --format '{{.Names}} {{.Ports}}' 2>/dev/null | grep -q ":$p->"; then
        continue
      fi
      die "端口 $p 已被占用：$(ss -lntpH "sport = :$p" | head -1)。请先停用占用它的服务（如 nginx/apache）。"
    fi
  done
}

open_firewall() {
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw allow 80/tcp >/dev/null 2>&1 || true
    ufw allow 443/tcp >/dev/null 2>&1 || true
    ok "已放行 ufw 80/443"
  elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    firewall-cmd --permanent --add-service=http >/dev/null 2>&1 || true
    firewall-cmd --permanent --add-service=https >/dev/null 2>&1 || true
    firewall-cmd --reload >/dev/null 2>&1 || true
    ok "已放行 firewalld http/https"
  fi
}

public_ip() {
  curl -fsS --max-time 6 https://api.ipify.org 2>/dev/null \
    || curl -fsS --max-time 6 https://ipv4.icanhazip.com 2>/dev/null | tr -d '\n' \
    || true
}

check_dns() {
  local d="$1" want="$2" got
  got="$(getent ahostsv4 "$d" 2>/dev/null | awk '{print $1; exit}')"
  if [ -z "$got" ]; then
    warn "$d 暂未解析到任何 A 记录"
    return 1
  fi
  if [ -n "$want" ] && [ "$got" != "$want" ]; then
    warn "$d 解析到 $got，但本机公网 IP 是 $want"
    return 1
  fi
  ok "$d → $got"
  return 0
}

# ---------------------------------------------------------------- 站点文件
write_compose() {
  cat > "$SITE_DIR/docker-compose.yml" <<'YAML'
services:
  db:
    image: mariadb:11.4
    restart: unless-stopped
    command:
      - --character-set-server=utf8mb4
      - --collation-server=utf8mb4_unicode_ci
    environment:
      MARIADB_DATABASE: ${DB_NAME}
      MARIADB_USER: ${DB_USER}
      MARIADB_PASSWORD: ${DB_PASSWORD}
      MARIADB_ROOT_PASSWORD: ${DB_ROOT_PASSWORD}
    volumes:
      - db_data:/var/lib/mysql
    healthcheck:
      test: ["CMD", "healthcheck.sh", "--connect", "--innodb_initialized"]
      interval: 10s
      timeout: 5s
      retries: 15
      start_period: 40s
    logging: { driver: json-file, options: { max-size: "10m", max-file: "3" } }

  wordpress:
    image: ${WP_IMAGE}
    restart: unless-stopped
    depends_on:
      db:
        condition: service_healthy
    environment:
      WORDPRESS_DB_HOST: db:3306
      WORDPRESS_DB_NAME: ${DB_NAME}
      WORDPRESS_DB_USER: ${DB_USER}
      WORDPRESS_DB_PASSWORD: ${DB_PASSWORD}
      WORDPRESS_TABLE_PREFIX: ${DB_PREFIX}
      WORDPRESS_CONFIG_EXTRA: |
        define('WP_MEMORY_LIMIT', '256M');
        define('FS_METHOD', 'direct');
        define('DISALLOW_FILE_EDIT', true);
        define('WP_AUTO_UPDATE_CORE', 'minor');
    volumes:
      - wp_data:/var/www/html
      - ./php.ini:/usr/local/etc/php/conf.d/zz-wp-oneclick.ini:ro
    logging: { driver: json-file, options: { max-size: "20m", max-file: "3" } }

  caddy:
    image: caddy:2-alpine
    restart: unless-stopped
    depends_on:
      - wordpress
    ports:
      - "80:80"
      - "443:443"
      - "443:443/udp"
    volumes:
      - ./Caddyfile:/etc/caddy/Caddyfile:ro
      - caddy_data:/data
      - caddy_config:/config
    logging: { driver: json-file, options: { max-size: "20m", max-file: "3" } }

  wpcli:
    image: ${WPCLI_IMAGE}
    profiles: ["tools"]
    depends_on:
      db:
        condition: service_healthy
    user: "33:33"
    environment:
      WORDPRESS_DB_HOST: db:3306
      WORDPRESS_DB_NAME: ${DB_NAME}
      WORDPRESS_DB_USER: ${DB_USER}
      WORDPRESS_DB_PASSWORD: ${DB_PASSWORD}
      WORDPRESS_TABLE_PREFIX: ${DB_PREFIX}
      WP_CLI_CACHE_DIR: /tmp/wp-cli-cache
      WP_CLI_PACKAGES_DIR: /tmp/wp-cli-packages
    volumes:
      - wp_data:/var/www/html
    entrypoint: ["wp"]

volumes:
  db_data:
  wp_data:
  caddy_data:
  caddy_config:
YAML
}

write_caddyfile() {
  local domains="$1" addrs
  # Caddy 的站点地址以空格分隔（逗号后必须带空格，直接空格最稳）
  addrs="$(printf '%s' "$domains" | tr ',' '\n' | tr -d ' \t' | grep -v '^$' | paste -sd' ' -)"
  {
    echo "# 由 wp-oneclick.sh 自动生成，请勿手改（改用 add-domain）"
    echo "{"
    echo "	email ${ACME_EMAIL}"
    if [ "${TLS_MODE:-le}" = "staging" ]; then
      echo "	acme_ca ${STAGING_CA}"
    fi
    echo "}"
    echo ""
    echo "${addrs} {"
    [ "${TLS_MODE:-le}" = "internal" ] && echo "	tls internal"
    echo "	encode zstd gzip"
    echo ""
    echo "	reverse_proxy wordpress:80 {"
    echo "		header_up X-Real-IP {remote_host}"
    echo "		header_up X-Forwarded-Proto {scheme}"
    echo "	}"
    echo ""
    echo "	header {"
    echo "		-Server"
    echo "		X-Content-Type-Options nosniff"
    echo "		X-Frame-Options SAMEORIGIN"
    echo "		Referrer-Policy strict-origin-when-cross-origin"
    [ "${TLS_MODE:-le}" = "le" ] && echo "		Strict-Transport-Security \"max-age=31536000; includeSubDomains\""
    echo "	}"
    echo ""
    echo "	@static path *.css *.js *.mjs *.png *.jpg *.jpeg *.gif *.svg *.webp *.avif *.ico *.woff *.woff2 *.ttf"
    echo "	header @static Cache-Control \"public, max-age=2592000\""
    echo ""
    echo "	log {"
    echo "		output file /data/access.log {"
    echo "			roll_size 20mb"
    echo "			roll_keep 5"
    echo "		}"
    echo "		format console"
    echo "	}"
    echo "}"
  } > "$SITE_DIR/Caddyfile"
}

write_php_ini() {
  cat > "$SITE_DIR/php.ini" <<'INI'
upload_max_filesize = 64M
post_max_size = 80M
memory_limit = 256M
max_execution_time = 300
max_input_vars = 5000
INI
}

# Caddyfile 是 bind mount，改动后必须 reload 才生效（Caddy 默认不监听文件变化）
reload_caddy() {
  local i
  for i in 1 2 3 4 5 6; do
    if ( cd "$SITE_DIR" && "${DC[@]}" exec -T caddy caddy reload \
          --config /etc/caddy/Caddyfile --adapter caddyfile >/dev/null 2>&1 ); then
      return 0
    fi
    sleep 2
  done
  return 1
}

# ---------------------------------------------------------------- WP-CLI 封装
wp_cli() {
  ( cd "$SITE_DIR" && "${DC[@]}" --profile tools run --rm --no-deps -T wpcli "$@" )
}

wait_db_ready() {
  local i
  info "等待 WordPress 容器与数据库就绪"
  for i in $(seq 1 45); do
    if ( cd "$SITE_DIR" && "${DC[@]}" exec -T wordpress test -f /var/www/html/wp-config.php >/dev/null 2>&1 ); then
      if ( cd "$SITE_DIR" && "${DC[@]}" --profile tools run --rm --no-deps -T wpcli db check >/dev/null 2>&1 ); then
        ok "数据库可用"
        return 0
      fi
    fi
    sleep 2
  done
  warn "90 秒内未就绪，继续安装（失败请查看：$SCRIPT_NAME logs db / logs wordpress）"
}

# ---------------------------------------------------------------- 命令：install
cmd_install() {
  local DOMAINS="" EMAIL="" TITLE="My WordPress" ADMIN_USER="admin" ADMIN_PASS="" ADMIN_EMAIL=""
  local SITE_DIR_OPT="" LANG_CODE="zh_CN" DB_PREFIX="wp_" ADD_WWW=1 FORCE=0 ASSUME_YES=0 DNS_CHECK=1

  while [ $# -gt 0 ]; do
    case "$1" in
      -d|--domain)      DOMAINS="${2// /}"; shift 2 ;;
      -e|--email)       EMAIL="$2"; shift 2 ;;
      -t|--title)       TITLE="$2"; shift 2 ;;
      -u|--admin-user)  ADMIN_USER="$2"; shift 2 ;;
      -p|--admin-pass)  ADMIN_PASS="$2"; shift 2 ;;
      --admin-email)    ADMIN_EMAIL="$2"; shift 2 ;;
      -l|--dir)         SITE_DIR_OPT="$2"; shift 2 ;;
      --lang)           LANG_CODE="$2"; shift 2 ;;
      --db-prefix)      DB_PREFIX="$2"; shift 2 ;;
      --no-www)         ADD_WWW=0; shift ;;
      --no-dns-check)   DNS_CHECK=0; shift ;;
      --staging)        TLS_MODE="staging"; shift ;;
      --self-signed)    TLS_MODE="internal"; shift ;;
      --force)          FORCE=1; shift ;;
      -y|--yes)         ASSUME_YES=1; shift ;;
      -h|--help)        usage; exit 0 ;;
      *) die "未知参数：$1（$SCRIPT_NAME help 查看用法）" ;;
    esac
  done
  TLS_MODE="${TLS_MODE:-le}"
  need_root

  [ -n "$DOMAINS" ] || die "缺少域名，用 -d 指定，例如：-d blog.example.com"
  [ -n "$EMAIL" ]   || die "缺少邮箱，用 -e 指定（申请 Let's Encrypt 证书需要）"
  [ -n "$ADMIN_EMAIL" ] || ADMIN_EMAIL="$EMAIL"
  local PASS_GIVEN=0
  [ -n "$ADMIN_PASS" ] && PASS_GIVEN=1 || ADMIN_PASS="$(rand_hex 9)Aa1!"

  # 域名规范化 + 自动 www
  local norm="" d p
  for d in ${DOMAINS//,/ }; do
    d="$(norm_domain "$d")"
    valid_domain "$d" || die "域名格式不正确：$d"
    norm="$norm,$d"
    if [ "$ADD_WWW" = "1" ]; then
      case "$d" in
        www.*) ;;
        # 只给主域（example.com）补 www；blog.example.com 这类子域不补
        *) if [ "$(printf '%s' "$d" | awk -F. '{print NF}')" -eq 2 ]; then norm="$norm,www.$d"; fi ;;
      esac
    fi
  done
  norm="$(printf '%s' "${norm#,}" | tr ',' '\n' | awk '!seen[$0]++' | paste -sd, -)"
  p="$(primary_of "$norm")"

  SITE_DIR="${SITE_DIR_OPT:-$DEFAULT_ROOT/$p}"
  export PROJECT="wp-$(printf '%s' "$p" | tr '.' '-' | tr -cd 'a-z0-9-')"

  # 已有站点：沿用数据库凭据，否则 --force 重写 .env 后连不上旧数据卷
  local OLD_DB_NAME="" OLD_DB_USER="" OLD_DB_PASS="" OLD_ROOT_PASS="" OLD_ADMIN_PASS=""
  if [ -f "$SITE_DIR/.env" ]; then
    local _snap
    _snap="$( set +u; . "$SITE_DIR/.env" >/dev/null 2>&1 || true; \
              printf '%s|%s|%s|%s|%s' "${DB_NAME:-}" "${DB_USER:-}" "${DB_PASSWORD:-}" \
                                        "${DB_ROOT_PASSWORD:-}" "${ADMIN_PASS:-}" )"
    IFS='|' read -r OLD_DB_NAME OLD_DB_USER OLD_DB_PASS OLD_ROOT_PASS OLD_ADMIN_PASS <<<"$_snap"
    if [ -n "$OLD_DB_NAME" ]; then
      info "检测到已有配置，将沿用数据库凭据"
      if [ "$PASS_GIVEN" = "0" ] && [ -n "$OLD_ADMIN_PASS" ]; then ADMIN_PASS="$OLD_ADMIN_PASS"; fi
    fi
  fi

  step "部署计划"
  printf '  域名      %s\n' "$norm"
  printf '  主域名    https://%s\n' "$p"
  printf '  证书      %s\n' "$([ "$TLS_MODE" = le ] && echo "Let's Encrypt（正式）" || ([ "$TLS_MODE" = staging ] && echo "Let's Encrypt 测试环境" || echo "自签证书"))"
  printf '  安装目录  %s\n' "$SITE_DIR"
  printf '  管理员    %s\n' "$ADMIN_USER"
  printf '  语言      %s\n' "$LANG_CODE"

  if [ "$ASSUME_YES" != "1" ]; then
    read -r -p "确认继续？[y/N] " ans
    case "$ans" in y|Y|yes|YES) ;; *) die "已取消" ;; esac
  fi

  step "检查环境"
  install_docker
  check_ports
  open_firewall

  local ip; ip="$(public_ip || true)"
  local dns_ok=1
  if [ "$DNS_CHECK" = "1" ]; then
    for d in ${norm//,/ }; do
      check_dns "$d" "$ip" || dns_ok=0
    done
  else
    ok "已跳过 DNS 校验（CDN / 反代场景）"
  fi
  if [ "$dns_ok" = "0" ]; then
    if [ "$TLS_MODE" = "le" ]; then
      warn "DNS 未就绪，申请正式证书会失败并占用 Let's Encrypt 限流额度。"
      warn "建议：① 先改好解析再跑；② 或加 --staging 测试；③ 或加 --self-signed 先起站。"
      if [ "$ASSUME_YES" != "1" ]; then
        read -r -p "仍然继续？[y/N] " ans2
        case "$ans2" in y|Y|yes|YES) ;; *) die "已取消" ;; esac
      fi
    else
      warn "DNS 未就绪；当前为调试模式（$TLS_MODE），可继续。"
    fi
  fi

  step "生成配置文件"
  mkdir -p "$SITE_DIR/backups"
  if [ -f "$SITE_DIR/docker-compose.yml" ] && [ "$FORCE" != "1" ]; then
    die "目录已存在：$SITE_DIR。确需重建请加 --force（不会清除数据库卷）。"
  fi

  ACME_EMAIL="$EMAIL"
  SITE_DOMAINS="$norm"

  local DB_NAME_V DB_USER_V DB_PASS_V DB_ROOT_V
  if [ -n "$OLD_DB_NAME" ]; then
    DB_NAME_V="$OLD_DB_NAME"; DB_USER_V="$OLD_DB_USER"
    DB_PASS_V="$OLD_DB_PASS"; DB_ROOT_V="$OLD_ROOT_PASS"
  else
    DB_NAME_V="wp_$(printf '%s' "$p" | tr '.' '_' | cut -c1-20)"
    DB_USER_V="wp_$(rand_hex 4)"
    DB_PASS_V="$(rand_hex 16)"
    DB_ROOT_V="$(rand_hex 16)"
  fi

  cat > "$SITE_DIR/.env" <<ENV
# 由 wp-oneclick.sh 生成，含敏感信息，请勿提交到版本库
COMPOSE_PROJECT_NAME="${PROJECT}"
PROJECT="${PROJECT}"
SITE_DOMAINS="${norm}"
PRIMARY_DOMAIN="${p}"
ACME_EMAIL="${EMAIL}"

WP_IMAGE="wordpress:php8.3-apache"
WPCLI_IMAGE="wordpress:cli-php8.3"

DB_NAME="${DB_NAME_V}"
DB_USER="${DB_USER_V}"
DB_PASSWORD="${DB_PASS_V}"
DB_ROOT_PASSWORD="${DB_ROOT_V}"
DB_PREFIX="${DB_PREFIX}"

ADMIN_USER="${ADMIN_USER}"
ADMIN_PASS="${ADMIN_PASS}"
ADMIN_EMAIL="${ADMIN_EMAIL}"
SITE_TITLE="${TITLE}"
TLS_MODE="${TLS_MODE}"
CREATED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
ENV
  chmod 600 "$SITE_DIR/.env"

  write_compose
  write_caddyfile "$norm"
  write_php_ini
  ok "已写入：$SITE_DIR/{docker-compose.yml, Caddyfile, php.ini, .env}"

  step "启动容器"
  ( cd "$SITE_DIR" && "${DC[@]}" up -d db wordpress )
  ( cd "$SITE_DIR" && "${DC[@]}" up -d caddy )

  wait_db_ready
  reload_caddy && ok "Caddy 配置已生效" || warn "Caddy reload 失败，请查看：$SCRIPT_NAME logs caddy"

  step "安装 WordPress"
  if wp_cli core is-installed >/dev/null 2>&1; then
    ok "检测到 WordPress 已安装，跳过"
  else
    local try
    for try in 1 2 3; do
      if wp_cli core install \
           --url="https://${p}" \
           --title="${TITLE}" \
           --admin_user="${ADMIN_USER}" \
           --admin_password="${ADMIN_PASS}" \
           --admin_email="${ADMIN_EMAIL}" \
           --skip-email >/dev/null 2>&1; then
        ok "WordPress 安装完成"
        break
      fi
      warn "第 $try 次安装未成功，5 秒后重试（常见于容器刚启动、文件权限未就绪）"
      sleep 5
      if [ "$try" = "3" ]; then
        die "WordPress 安装失败，请查看：$SCRIPT_NAME logs wordpress"
      fi
    done

    wp_cli rewrite structure '/%postname%/' --hard >/dev/null 2>&1 || warn "固定链接设置失败，可稍后在后台「设置-固定链接」设为「文章名」"
    wp_cli option update timezone_string 'Asia/Shanghai' >/dev/null 2>&1 || true
    wp_cli option update blogdescription '' >/dev/null 2>&1 || true
    wp_cli plugin delete akismet hello >/dev/null 2>&1 || true
    if [ -n "$LANG_CODE" ]; then
      wp_cli language core install "$LANG_CODE" --activate >/dev/null 2>&1 \
        && ok "后台语言：$LANG_CODE" || warn "语言包安装失败，可后台手动切换"
    fi
  fi

  step "完成"
  cat <<EOF
  站点首页   https://${p}
  后台管理   https://${p}/wp-admin
  管理员     ${ADMIN_USER} / ${ADMIN_PASS}
  安装目录   ${SITE_DIR}
  凭据文件   ${SITE_DIR}/.env（chmod 600）

常用：
  $SCRIPT_NAME status                # 容器与证书状态
  $SCRIPT_NAME logs caddy            # 查看证书申请日志
  $SCRIPT_NAME add-domain 新域名       # 加域名并重签证书
  $SCRIPT_NAME wp plugin list        # 运行 WP-CLI
EOF

  if [ "$TLS_MODE" = "le" ]; then
    info "证书在首次访问时签发，通常 5~30 秒；查看进度：$SCRIPT_NAME logs caddy"
  elif [ "$TLS_MODE" = "staging" ]; then
    warn "当前是测试证书，浏览器会提示不安全。DNS 就绪后：删掉本目录的 Caddyfile 里的 acme_ca 行并重启，或重装（加 --force）走正式环境。"
  else
    warn "当前是自签证书。DNS 就绪后重跑本命令并加 --force（保留数据卷，仅重写配置）即可转正式证书。"
  fi
}

# ---------------------------------------------------------------- 命令：add-domain
cmd_add_domain() {
  local new="${1:-}"
  [ -n "$new" ] || die "用法：$SCRIPT_NAME add-domain <域名>"
  need_root
  new="$(norm_domain "$new")"
  valid_domain "$new" || die "域名格式不正确：$new"

  SITE_DIR="$(current_site_dir)" || die "未找到已部署站点，请先执行 install"
  load_env
  compose_detect

  local list="$SITE_DOMAINS"
  case ",$list," in *",$new,"*) ok "$new 已在站点域名中，无需重复添加"; return 0 ;; esac
  list="$list,$new"

  ACEM_EMAIL_SAFE="$ACME_EMAIL"
  SITE_DOMAINS="$list"
  write_caddyfile "$list"
  sed -i "s|^SITE_DOMAINS=.*|SITE_DOMAINS=\"${list}\"|" "$SITE_DIR/.env"

  local ip; ip="$(public_ip || true)"
  check_dns "$new" "$ip" || warn "DNS 未就绪时证书签发会失败；配置已写入，解析生效后再执行：docker compose exec caddy caddy reload --config /etc/caddy/Caddyfile"

  step "重载 Caddy（将自动为新域名签发证书）"
  reload_caddy || die "Caddy 重载失败，配置可能有语法错误：$SITE_DIR/Caddyfile"

  ok "域名已添加：$new"
  cat <<EOF

  当前域名：$list
  · WordPress 站点地址仍为主域名，若要改用 $new 作为主站：
      $SCRIPT_NAME wp option update home "https://$new"
      $SCRIPT_NAME wp option update siteurl "https://$new"
  · 证书状态：$SCRIPT_NAME status
EOF
}

# ---------------------------------------------------------------- 站点定位
find_sites() {
  local base="${WP_ROOT:-$DEFAULT_ROOT}"
  [ -d "$base" ] || return 0
  find "$base" -maxdepth 2 -name docker-compose.yml -printf '%h\n' 2>/dev/null | sort
}

current_site_dir() {
  local sites n
  sites="$(find_sites)"
  [ -n "$sites" ] || return 1
  n="$(printf '%s\n' "$sites" | wc -l)"
  if [ "$n" -eq 1 ]; then
    printf '%s' "$sites"
    return 0
  fi
  if [ -n "${WP_SITE_DIR:-}" ]; then
    printf '%s' "$WP_SITE_DIR"
    return 0
  fi
  warn "检测到多个站点，请用环境变量指定：" >&2
  printf '  WP_SITE_DIR=<目录> %s %s\n' "$SCRIPT_NAME" "${CURRENT_CMD:-status}" >&2
  printf '%s\n' "$sites" | sed 's/^/    /' >&2
  return 1
}

load_env() {
  [ -f "$SITE_DIR/.env" ] || die "缺少 .env：$SITE_DIR"
  set -a
  # shellcheck disable=SC1090
  . "$SITE_DIR/.env"
  set +a
  : "${SITE_DOMAINS:=}" "${ACME_EMAIL:=}"
  TLS_MODE="${TLS_MODE:-le}"
  PRIMARY_DOMAIN="${PRIMARY_DOMAIN:-$(primary_of "$SITE_DOMAINS")}"
}

# ---------------------------------------------------------------- 命令：status
cmd_status() {
  need_root
  SITE_DIR="$(current_site_dir)" || exit 1
  load_env
  compose_detect
  step "站点 $PRIMARY_DOMAIN（$SITE_DIR）"
  ( cd "$SITE_DIR" && "${DC[@]}" ps )

  step "证书"
  local d out
  for d in ${SITE_DOMAINS//,/ }; do
    if command -v openssl >/dev/null 2>&1; then
      out="$(echo | timeout 8 openssl s_client -connect "${d}:443" -servername "$d" 2>/dev/null | openssl x509 -noout -subject -issuer -dates 2>/dev/null || true)"
      if [ -n "$out" ]; then
        printf '  %s\n' "$d"
        printf '%s\n' "$out" | sed 's/^/      /'
      else
        printf '  %s  %s未取到证书%s（可能尚在签发，或 DNS 未指向本机）\n' "$d" "$Y" "$N"
      fi
    else
      printf '  %s  （缺 openssl，跳过检测）\n' "$d"
    fi
  done

  step "站点响应"
  local code
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "https://$PRIMARY_DOMAIN" 2>/dev/null || true)"
  printf '  https://%s → HTTP %s\n' "$PRIMARY_DOMAIN" "${code:-无响应}"
}

# ---------------------------------------------------------------- 命令：logs 等
cmd_logs() {
  need_root
  SITE_DIR="$(current_site_dir)" || exit 1
  compose_detect
  local args=(-f --tail=100)
  [ -n "${1:-}" ] && args+=("$1")
  ( cd "$SITE_DIR" && "${DC[@]}" logs "${args[@]}" )
}

cmd_lifecycle() {
  local action="$1"
  need_root
  SITE_DIR="$(current_site_dir)" || exit 1
  load_env
  compose_detect
  case "$action" in
    restart) ( cd "$SITE_DIR" && "${DC[@]}" up -d --force-recreate caddy wordpress ) ;;
    stop)    ( cd "$SITE_DIR" && "${DC[@]}" stop ) ;;
    start)   ( cd "$SITE_DIR" && "${DC[@]}" up -d ) ;;
  esac
  ok "$action 完成"
}

cmd_wp() {
  need_root
  SITE_DIR="$(current_site_dir)" || exit 1
  load_env
  compose_detect
  wp_cli "$@"
}

cmd_backup() {
  need_root
  SITE_DIR="$(current_site_dir)" || exit 1
  load_env
  compose_detect
  local ts dir
  ts="$(date +%Y%m%d-%H%M%S)"
  dir="$SITE_DIR/backups"
  mkdir -p "$dir"

  step "备份数据库"
  ( cd "$SITE_DIR" && "${DC[@]}" exec -T db sh -c 'exec mariadb-dump -uroot -p"$MARIADB_ROOT_PASSWORD" --single-transaction --quick "$MARIADB_DATABASE"' ) \
    | gzip > "$dir/db-$ts.sql.gz"
  ok "db-$ts.sql.gz（$(du -h "$dir/db-$ts.sql.gz" | cut -f1)）"

  step "备份站点文件"
  ( cd "$SITE_DIR" && docker run --rm -v "${PROJECT}_wp_data:/data:ro" -v "$dir:/backup" alpine \
      tar czf "/backup/files-$ts.tar.gz" -C /data . )
  ok "files-$ts.tar.gz（$(du -h "$dir/files-$ts.tar.gz" | cut -f1)）"

  printf '\n  备份目录：%s\n  恢复数据库：gunzip -c db-%s.sql.gz | docker compose exec -T db mariadb -uroot -p"$MARIADB_ROOT_PASSWORD" wp\n' "$dir" "$ts"
}

cmd_destroy() {
  need_root
  SITE_DIR="$(current_site_dir)" || exit 1
  load_env
  compose_detect
  local purge=0
  [ "${1:-}" = "--purge" ] && purge=1

  step "停止并删除容器：$PRIMARY_DOMAIN"
  ( cd "$SITE_DIR" && "${DC[@]}" down --remove-orphans ) || true

  if [ "$purge" = "1" ]; then
    warn "将删除数据卷与目录：$SITE_DIR（不可恢复）"
    read -r -p "输入域名 $PRIMARY_DOMAIN 确认删除：" ans
    [ "$ans" = "$PRIMARY_DOMAIN" ] || die "输入不匹配，已取消"
    ( cd "$SITE_DIR" && "${DC[@]}" down -v --remove-orphans ) || true
    rm -rf "$SITE_DIR"
    ok "已彻底删除"
  else
    ok "容器已删除，数据卷保留。彻底删除请加 --purge"
  fi
}

# ---------------------------------------------------------------- 入口
main() {
  local cmd="${1:-install}"
  [ $# -gt 0 ] && shift || true
  case "$cmd" in
    install|up)   cmd_install "$@" ;;
    add-domain)   CURRENT_CMD=add-domain cmd_add_domain "$@" ;;
    status)       CURRENT_CMD=status cmd_status ;;
    logs)         cmd_logs "$@" ;;
    restart|stop|start) cmd_lifecycle "$cmd" ;;
    wp)           cmd_wp "$@" ;;
    backup)       cmd_backup ;;
    destroy)      CURRENT_CMD=destroy cmd_destroy "$@" ;;
    help|-h|--help) usage ;;
    *) die "未知命令：$cmd（$SCRIPT_NAME help 查看用法）" ;;
  esac
}

main "$@"
