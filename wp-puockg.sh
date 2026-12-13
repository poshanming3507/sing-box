#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# wp-puock.sh —— 在已部署好的 WordPress（Docker Compose + Caddy）站点上
#                 安装 Puock 主题，并完成随笔站需要的基础配置
#
# 用法：
#   bash wp-puock.sh -l /opt/wp/blog.example.com -d blog.example.com
#   bash wp-puock.sh -l /opt/wp/blog.example.com -d blog.example.com \
#        -t "山居笔记" -s "读一点书，走一点路" -y
#
# 说明：只改 WordPress 层面的设置；主题自身的开关（明暗模式、PJAX、
#       页脚文案等）留在后台「外观 → 自定义」里设，脚本不动。
# ---------------------------------------------------------------------------
set -Eeuo pipefail

PUOCK_VER="${PUOCK_VER:-2.12.0}"
SITE_DIR=""
DOMAIN=""
TITLE=""
TAGLINE=""
ASSUME_YES=0
DO_BACKUP=1
FORCE=0
ZIP="/tmp/Puock-V${PUOCK_VER}.zip"

info() { printf '\033[36m==>\033[0m %s\n' "$*"; }
ok()   { printf '\033[32m  ✓\033[0m %s\n' "$*"; }
warn() { printf '\033[33m  !\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[31m  x\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
用法: bash wp-puock.sh -l <站点目录> [-d 域名] [-t 站点标题] [-s 副标题] [选项]

  -l, --site-dir <路径>   站点目录（含 docker-compose.yml 与 .env）
  -d, --domain <域名>     用于安装后连通性检查，可省略
  -t, --title <文字>      改站点标题（不改则保留原值）
  -s, --tagline <文字>    改副标题
  -y, --yes               不询问，直接执行
      --no-backup         跳过安装前的数据库备份（不建议）
      --force             已安装时强制重装/升级到指定版本
      --version <x.y.z>   指定 Puock 版本，默认 2.12.0
  -h, --help              显示本帮助
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    -l|--site-dir) SITE_DIR="${2:-}"; shift 2 ;;
    -d|--domain)   DOMAIN="${2:-}";   shift 2 ;;
    -t|--title)    TITLE="${2:-}";    shift 2 ;;
    -s|--tagline)  TAGLINE="${2:-}";  shift 2 ;;
    -y|--yes)      ASSUME_YES=1;      shift ;;
    --no-backup)   DO_BACKUP=0;       shift ;;
    --force)       FORCE=1;           shift ;;
    --version)     PUOCK_VER="${2:-}"; ZIP="/tmp/Puock-V${PUOCK_VER}.zip"; shift 2 ;;
    -h|--help)     usage; exit 0 ;;
    *) die "未知参数：$1（用 -h 看帮助）" ;;
  esac
done

[ -n "$SITE_DIR" ] || { usage; die "缺少 -l 站点目录"; }
SITE_DIR="$(cd "$SITE_DIR" 2>/dev/null && pwd)" || die "目录不存在：$SITE_DIR"
[ -f "$SITE_DIR/docker-compose.yml" ] || die "$SITE_DIR 下没有 docker-compose.yml"
[ -f "$SITE_DIR/.env" ] || die "$SITE_DIR 下没有 .env（站点不是本脚本生成的？）"

DC=(docker compose)
cd "$SITE_DIR"

command -v docker >/dev/null || die "找不到 docker"
docker compose version >/dev/null 2>&1 || die "docker compose v2 不可用"

env_get() { sed -n "s/^$1=//p" "$SITE_DIR/.env" | head -1; }
TLS_MODE="$(env_get TLS_MODE)"; TLS_MODE="${TLS_MODE:-le}"

# ---------------------------------------------------------------- wp-cli 通道
# 优先用 compose 里的 wpcli 服务；没有就起一个临时容器挂同一数据卷，
# 这样别的 compose 写法（服务叫 cli，或者干脆没写）也能用。
WPCLI_IMAGE="$(env_get WPCLI_IMAGE)"; WPCLI_IMAGE="${WPCLI_IMAGE:-wordpress:cli-php8.3}"
WP_MODE=""
WP_CONTAINER=""
WP_NETWORK=""

detect_wpcli() {
  local svc err cid
  err="$(mktemp)"
  svc="$("${DC[@]}" config --services 2>"$err" || true)"
  if ! printf '%s\n' "$svc" | grep -qx wpcli; then
    svc="$("${DC[@]}" --profile tools config --services 2>>"$err" || true)"
  fi
  if printf '%s\n' "$svc" | grep -qx wpcli; then
    WP_MODE="compose"
    rm -f "$err"
    return 0
  fi

  warn "compose 里没找到 wpcli 服务，实际服务：$(printf '%s' "$svc" | tr '\n' ' ')"
  if [ -s "$err" ]; then
    warn "docker compose 自己的报错（常见于 YAML 缩进/变量未定义）："
    sed 's/^/      /' "$err" >&2
  fi
  rm -f "$err"

  cid="$("${DC[@]}" ps -q wordpress 2>/dev/null | head -1 || true)"
  if [ -n "$cid" ]; then
    WP_CONTAINER="$cid"
    WP_NETWORK="$(docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' "$cid" 2>/dev/null | awk '{print $1}')"
    WP_MODE="container"
    warn "改用临时 wp-cli 容器（镜像 $WPCLI_IMAGE，--volumes-from ${cid:0:12}），不会改动站点本身"
    return 0
  fi
  return 1
}

info "站点：$SITE_DIR"
detect_wpcli \
  || die "这个目录既没有 wpcli 服务，也没有运行中的 wordpress 容器；请先用 docker compose ps 看看站点是否起来了"

CURL_OPTS=(-sS -m 20)
[ "$TLS_MODE" = "internal" ] && CURL_OPTS+=(-k)

wp_cli() {
  if [ "$WP_MODE" = "compose" ]; then
    ( cd "$SITE_DIR" && "${DC[@]}" --profile tools run --rm --no-deps -T wpcli "$@" )
  else
    docker run --rm -T --volumes-from "$WP_CONTAINER" \
      ${WP_NETWORK:+--network "$WP_NETWORK"} \
      -u 33:33 -w /var/www/html "$WPCLI_IMAGE" "$@"
  fi
}

# ---------------------------------------------------------------- 前置确认
CUR_THEME="$(wp_cli option get stylesheet 2>/dev/null || echo '?')"
ok "当前主题：$CUR_THEME"

if [ "$ASSUME_YES" = "0" ]; then
  printf '将安装并启用 Puock v%s，并设置固定链接、时区、每页篇数等。继续？[y/N] ' "$PUOCK_VER"
  read -r ans
  case "$ans" in y|Y|yes|YES) ;; *) die "已取消" ;; esac
fi

# ---------------------------------------------------------------- 数据库备份
if [ "$DO_BACKUP" = "1" ]; then
  info "备份数据库"
  BK="/tmp/wp-db-$(date +%Y%m%d-%H%M%S).sql"
  ROOT_PW="$(env_get DB_ROOT_PASSWORD)"
  set +e
  ( cd "$SITE_DIR" && "${DC[@]}" exec -T -e MYSQL_PWD="$ROOT_PW" db \
      sh -c 'mariadb-dump -uroot --single-transaction --quick --all-databases 2>/dev/null \
             || mysqldump -uroot --single-transaction --quick --all-databases' ) > "$BK" 2>/dev/null
  rc=$?
  set -e
  if [ "$rc" = "0" ] && [ -s "$BK" ]; then
    ok "备份完成：$BK（$(du -h "$BK" | cut -f1)）"
  else
    rm -f "$BK"
    warn "自动备份没成功（数据库服务名可能不叫 db）。继续执行，但这次请自行备份"
  fi
else
  warn "已按要求跳过数据库备份"
fi

# ---------------------------------------------------------------- 是否已装
SLUG="$(wp_cli theme list --field=name 2>/dev/null | grep -i '^puock$' | head -1 || true)"

if [ -n "$SLUG" ] && [ "$FORCE" = "0" ]; then
  ok "检测到已安装：$SLUG，跳过下载与安装（升级：加 --version x.y.z --force）"
else
  if [ -n "$SLUG" ]; then info "按 --force 重装/升级到 v$PUOCK_VER"; fi
  # ---------------------------------------------------------------- 下载
  info "下载 Puock v$PUOCK_VER"
  URL="https://github.com/Licoy/wordpress-theme-puock/releases/download/v${PUOCK_VER}/Puock-V${PUOCK_VER}.zip"
  if [ -f "$ZIP" ] && [ "$(stat -c%s "$ZIP" 2>/dev/null || echo 0)" -gt 1000000 ]; then
    ok "已存在：$ZIP"
  else
    curl -fL --retry 3 --retry-delay 2 -o "$ZIP" "$URL" || die "下载失败：$URL"
  fi
  SZ="$(stat -c%s "$ZIP")"
  [ "$SZ" -gt 1000000 ] || die "安装包异常（$SZ 字节），可能下载到了错误页面"
  ok "安装包 $(awk -v s="$SZ" 'BEGIN{printf "%.1f", s/1048576}') MB"

  # ---------------------------------------------------------------- 安装
  info "安装主题"
  INSTALL_FLAG=""
  if [ "$FORCE" = "1" ]; then INSTALL_FLAG="--force"; fi
  if [ "$WP_MODE" = "compose" ]; then
    ( cd "$SITE_DIR" && "${DC[@]}" --profile tools run --rm --no-deps -T \
        -v "$ZIP:/tmp/puock.zip:ro" wpcli theme install /tmp/puock.zip $INSTALL_FLAG )
  else
    docker run --rm -T --volumes-from "$WP_CONTAINER" \
      ${WP_NETWORK:+--network "$WP_NETWORK"} \
      -u 33:33 -w /var/www/html -v "$ZIP:/tmp/puock.zip:ro" \
      "$WPCLI_IMAGE" theme install /tmp/puock.zip $INSTALL_FLAG
  fi || die "主题安装失败"

  SLUG="$(wp_cli theme list --field=name 2>/dev/null | grep -i '^puock$' | head -1 || true)"
  [ -n "$SLUG" ] || die "安装后没找到主题目录（预期为 Puock），请检查 wp-cli 输出"
fi

info "启用主题"
wp_cli theme activate "$SLUG"
ok "已启用：$(wp_cli theme list --status=active --field=name | tr '\n' ' ')"

# ---------------------------------------------------------------- 基础配置
info "配置随笔站常用项"
wp_cli rewrite structure '/%postname%/' >/dev/null
wp_cli rewrite flush >/dev/null
ok "固定链接：/%postname%/"

wp_cli option update timezone_string 'Asia/Shanghai' >/dev/null
wp_cli option update date_format 'Y年n月j日' >/dev/null
wp_cli option update time_format 'H:i' >/dev/null
wp_cli option update start_of_week 1 >/dev/null
ok "时区 Asia/Shanghai，日期 2026年12月13日 式，周一为周首"

wp_cli option update posts_per_page 10 >/dev/null
wp_cli option update default_ping_status closed >/dev/null
wp_cli option update default_pingback_flag 0 >/dev/null
ok "每页 10 篇；默认关闭 pingback（防反射滥用）"

if [ -n "$TITLE" ]; then
  wp_cli option update blogname "$TITLE" >/dev/null
  ok "站点标题：$TITLE"
fi
if [ -n "$TAGLINE" ]; then
  wp_cli option update blogdescription "$TAGLINE" >/dev/null
  ok "副标题：$TAGLINE"
fi

# 示例内容只提示，不删
SAMPLE_IDS="$(wp_cli post list --post_type=post,page --post_status=publish --format=ids 2>/dev/null || true)"
if [ -n "$SAMPLE_IDS" ]; then
  warn "站内已有内容：$SAMPLE_IDS（脚本不删）。要清空示例文章可执行："
  echo "    docker compose --profile tools run --rm --no-deps -T wpcli post delete $SAMPLE_IDS --force"
fi

# ---------------------------------------------------------------- 检查与验证
info "检查重写规则能否生效"
if grep -qE 'php_fastcgi|try_files' "$SITE_DIR/Caddyfile"; then
  ok "Caddyfile 含 php_fastcgi/try_files，固定链接可用"
else
  warn "Caddyfile 里没有 try_files 也没有 php_fastcgi，文章页可能 404。"
  echo "    给站点块加上："
  echo "        try_files {path} {path}/ /index.php?{query}"
  echo "    改完执行：docker compose exec -T caddy caddy reload --config /etc/caddy/Caddyfile"
fi

if [ -n "$DOMAIN" ]; then
  info "连通性检查 https://$DOMAIN"
  HOME_CODE="$(curl "${CURL_OPTS[@]}" -o /dev/null -w '%{http_code}' "https://$DOMAIN/" || true)"
  echo "    首页 HTTP $HOME_CODE"
  SLUG1="$(wp_cli post list --post_type=post --posts_per_page=1 --field=post_name 2>/dev/null | head -1 || true)"
  if [ -n "$SLUG1" ]; then
    POST_CODE="$(curl "${CURL_OPTS[@]}" -o /dev/null -w '%{http_code}' "https://$DOMAIN/$SLUG1/" || true)"
    echo "    文章页 /$SLUG1/ HTTP $POST_CODE"
    case "$POST_CODE" in
      200) ok "固定链接正常" ;;
      404) warn "文章页 404 —— 多半是 Caddy 缺少 try_files，见上一条" ;;
      *)   warn "文章页返回 $POST_CODE，看 docker compose logs --tail=50 caddy" ;;
    esac
  fi
  case "$HOME_CODE" in
    200|301|302) ok "首页可访问" ;;
    000|'')      warn "首页连不上（DNS 未生效、证书未签发，或不是本机）" ;;
    *)           warn "首页返回 $HOME_CODE" ;;
  esac
fi

# ---------------------------------------------------------------- 收尾
cat <<EOF

完成。还需要在后台点两下（只能手动设）：
  1. 外观 → 自定义 → Puock 选项：明暗模式、侧边栏、页脚文案、社交链接
  2. 设置 → 讨论：按需开启/关闭评论；设置 → 阅读：首页显示篇数

建议接着做的两件事：
  · 若打算开 PJAX 无刷新加载，先关掉页面缓存插件或做排除，否则容易出现翻页异常
  · 上传一张站点图标（外观 → 自定义 → 站点身份），Puock 的浏览器标签页会好看很多
EOF
