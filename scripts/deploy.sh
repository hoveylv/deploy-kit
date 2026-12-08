#!/usr/bin/env bash
# deploy-kit v1.0.0
# 执行环境守卫：紧跟 shebang，放在 set/空行之前——CRLF 下空行会变成一条 "\r" 命令干扰排查。
[ -n "${BASH_VERSION:-}" ] || { echo "请用 bash 执行: bash $0" >&2; exit 1; } # bash guard
grep -q $'\r' "$0" && { echo "脚本是 CRLF 换行: $(basename "$0")。请执行 dos2unix，或重新二进制拷贝" >&2; exit 1; } # CRLF guard

# ============================================================================
# 服务器端部署
#
# 正常不手动跑：release.sh 打出的自解压安装包会调用本脚本。
#   bash <app>-install-<test|prod>-YYYYMMDD-HHMM.sh
#
# 流程：
#   预检 → 停服务 → 备份（整目录）→ 替换 → 权限 → 生成回滚脚本
#        → 启动 → 健康检查 → after-start 钩子 → 清理旧备份
#   健康检查失败自动回滚到本次备份（--no-auto-rollback 可关）。
#
# 项目差异不放这里：
#   scripts/conf/*.env    目录名、端口、Consul、profile
#   scripts/hooks/*.sh    pre-check / after-start（见 deploy-kit README）
#
# 目录（<部署根> 默认取 BUILD.txt 的 default_root）：
#   web/<app>-data-web   service/<app>-data-service   doc/<app>-docs   upload/
#   backup/{web,service,doc}/   rollback/<app>-rollback.sh
# ============================================================================

set -euo pipefail

die() { echo "❌ 错误: $*" >&2; exit 1; }

PKG="$(cd "$(dirname "$0")" && pwd)"

# ============================================================
# 读 BUILD.txt（安装包自带）；同名环境变量优先
# ============================================================
BUILD_FILE="$PKG/BUILD.txt"
build_val() {
  [ -f "$BUILD_FILE" ] || return 0
  awk -F= -v k="$1" '$1==k {sub(/^[^=]*=/,""); print; exit}' "$BUILD_FILE" | tr -d '\r'
}

APP_NAME="${APP_NAME:-$(build_val app_name)}"
APP_TITLE="${APP_TITLE:-$(build_val app_title)}"
JAR_NAME="${JAR_NAME:-$(build_val jar_name)}"
WEB_DIRNAME="${WEB_DIRNAME:-$(build_val web_dirname)}"
SVC_DIRNAME="${SVC_DIRNAME:-$(build_val svc_dirname)}"
DOC_DIRNAME="${DOC_DIRNAME:-$(build_val doc_dirname)}"
HAS_DOC="${HAS_DOC:-$(build_val has_doc)}"
HAS_NGINX="${HAS_NGINX:-$(build_val has_nginx)}"
NGINX_SRC="${NGINX_SRC:-$(build_val nginx_src)}"
NGINX_CONF="${NGINX_CONF:-$(build_val nginx_conf)}"
NGINX_BIN="${NGINX_BIN:-/usr/local/nginx/sbin/nginx}"
DEFAULT_ROOT="${DEFAULT_ROOT:-$(build_val default_root)}"
DEPLOY_ENV="${DEPLOY_ENV:-$(build_val env)}"
PROFILE="${PROFILE:-$(build_val profile)}"
CONSUL_IP="${CONSUL_IP:-$(build_val consul_ip)}"
CONSUL_PORT="${CONSUL_PORT:-$(build_val consul_port)}"
APP_PORT="${APP_PORT:-$(build_val app_port)}"
KEEP_BACKUPS="${KEEP_BACKUPS:-${DEPLOYED_KEEP_BACKUPS:-3}}"
# 健康检查最多等多少秒（启动慢的项目可以调大）
WAIT_SECS="${WAIT_SECS:-60}"
HAS_NGINX="${HAS_NGINX:-0}"

# ============================================================
# 参数
# ============================================================
DEPLOY_ROOT="${DEPLOY_ROOT:-$DEFAULT_ROOT}"
WEB_DIR=""
DOC_DIR=""
SVC_DIR=""
BACKUP_DIR=""
ROLLBACK_DIR=""
START_SERVICE=1
AUTO_ROLLBACK=1
SKIP_NGINX=0
DO_WEB=1
DO_DOC=1
DO_SVC=1
ENV_ARG=""

usage() {
  cat <<'USAGE'
用法: bash deploy.sh [选项]
  --test | --prod        环境（与包内 BUILD.txt 不一致则拒绝）
  --profile <p>          Spring profile
  --root <目录>          部署根
  --web-dir/--svc-dir/--doc-dir
  --backup-dir <目录>    备份根，默认 <部署根>/backup
  --rollback-dir <目录>  回滚脚本目录，默认 <部署根>/rollback
  --port <port>          健康检查端口
  --keep <n>             备份保留份数，默认 3
  --no-start             只替换文件，不启动
  --no-auto-rollback     健康检查失败不自动回滚
  --skip-nginx           不覆盖 nginx 片段、不 reload
  --web-only / --docs-only / --svc-only
  -h, --help             显示帮助
USAGE
}

while [ $# -gt 0 ]; do
  case "$1" in
    --test)            ENV_ARG="test"; shift ;;
    --prod)            ENV_ARG="prod"; shift ;;
    --profile)         [ $# -ge 2 ] || die "--profile 需要参数";      PROFILE="$2";       shift 2 ;;
    --root)            [ $# -ge 2 ] || die "--root 需要参数";         DEPLOY_ROOT="$2";   shift 2 ;;
    --web-dir)         [ $# -ge 2 ] || die "--web-dir 需要参数";      WEB_DIR="$2";       shift 2 ;;
    --svc-dir)         [ $# -ge 2 ] || die "--svc-dir 需要参数";      SVC_DIR="$2";       shift 2 ;;
    --doc-dir)         [ $# -ge 2 ] || die "--doc-dir 需要参数";      DOC_DIR="$2";       shift 2 ;;
    --backup-dir)      [ $# -ge 2 ] || die "--backup-dir 需要参数";   BACKUP_DIR="$2";    shift 2 ;;
    --rollback-dir)    [ $# -ge 2 ] || die "--rollback-dir 需要参数"; ROLLBACK_DIR="$2";  shift 2 ;;
    --port)            [ $# -ge 2 ] || die "--port 需要参数";         APP_PORT="$2";      shift 2 ;;
    --keep)            [ $# -ge 2 ] || die "--keep 需要参数";         KEEP_BACKUPS="$2";  shift 2 ;;
    --no-start)        START_SERVICE=0; shift ;;
    --no-auto-rollback) AUTO_ROLLBACK=0; shift ;;
    --skip-nginx)      SKIP_NGINX=1; shift ;;
    --web-only)        DO_WEB=1; DO_DOC=0; DO_SVC=0; shift ;;
    --docs-only)       DO_WEB=0; DO_DOC=1; DO_SVC=0; shift ;;
    --svc-only|--jar-only) DO_WEB=0; DO_DOC=0; DO_SVC=1; shift ;;
    --)                shift ;;
    -h|--help)         usage; exit 0 ;;
    *) die "未知参数 $1（--help 查看用法）" ;;
  esac
done

# ============================================================
# 环境一致性：安装包记的 env 和命令行必须一致
# ============================================================
[ -n "$DEPLOY_ENV" ] || die "包内 BUILD.txt 没有 env。请在项目根重新执行 release.sh --test / --prod"
case "$DEPLOY_ENV" in test|prod) ;; *) die "BUILD.txt 的 env 非法: $DEPLOY_ENV" ;; esac
if [ -n "$ENV_ARG" ] && [ "$ENV_ARG" != "$DEPLOY_ENV" ]; then
  die "环境不一致：安装包是 ${DEPLOY_ENV}，命令行传的是 ${ENV_ARG}。
  正式包不要发到测试机，测试包也不要发到正式机。"
fi
[ -f "$BUILD_FILE" ] || echo "⚠️  没有 BUILD.txt：说明 deploy.sh 是手工跑的，环境和目录按参数推断"

# ============================================================
# 必填项
# ============================================================
[ -n "$APP_NAME" ]     || die "APP_NAME 未定义（BUILD.txt / scripts/conf/project.env）"
[ -n "$WEB_DIRNAME" ]  || die "WEB_DIRNAME 未定义"
[ -n "$SVC_DIRNAME" ]  || die "SVC_DIRNAME 未定义"
[ -n "$DEPLOY_ROOT" ]  || die "部署根未定义（--root 或 BUILD.txt 的 default_root）"
[ -n "$PROFILE" ]      || die "PROFILE 未定义（--profile 或 BUILD.txt 的 profile）"
[ -n "$APP_PORT" ]     || die "APP_PORT 未定义（--port 或 BUILD.txt 的 app_port）"
case "$KEEP_BACKUPS" in ''|*[!0-9]*) die "--keep 必须是数字: $KEEP_BACKUPS" ;; esac
[ "$HAS_DOC" = "0" ] && DO_DOC=0

[ -n "$WEB_DIR" ] || WEB_DIR="$DEPLOY_ROOT/$WEB_DIRNAME"
[ -n "$SVC_DIR" ] || SVC_DIR="$DEPLOY_ROOT/$SVC_DIRNAME"
[ -n "$DOC_DIR" ] || DOC_DIR="$DEPLOY_ROOT/${DOC_DIRNAME:-doc/unused}"
[ -n "$BACKUP_DIR" ] || BACKUP_DIR="$DEPLOY_ROOT/backup"
[ -n "$ROLLBACK_DIR" ] || ROLLBACK_DIR="$DEPLOY_ROOT/rollback"
UPLOAD_DIR="$DEPLOY_ROOT/upload"

WEB_NAME="$(basename "$WEB_DIR")"
DOC_NAME="$(basename "$DOC_DIR")"
SVC_NAME="$(basename "$SVC_DIR")"
WEB_CAT="${WEB_DIRNAME%%/*}"
DOC_CAT="${DOC_DIRNAME%%/*}"
SVC_CAT="${SVC_DIRNAME%%/*}"
[ -n "$WEB_CAT" ] || WEB_CAT="web"
[ -n "$SVC_CAT" ] || SVC_CAT="service"
[ -n "$DOC_CAT" ] || DOC_CAT="doc"

# ============================================================
# 路径守卫
# ============================================================
check_path() {
  local p="$1" what="$2"
  [ -n "$p" ] || die "${what}为空"
  case "$p" in
    /*) ;;
    *) die "${what}必须是绝对路径: $p" ;;
  esac
  case "$p" in
    /|/home|/usr|/usr/local|/tmp|/var|/opt|/etc)
      die "拒绝把 ${p} 当${what}" ;;
  esac
  case "${BACKUP_DIR%/}/" in
    "${WEB_DIR%/}/"*|"${SVC_DIR%/}/"*|"${DOC_DIR%/}/"*)
      die "备份目录不能放在部署目录内: $BACKUP_DIR" ;;
  esac
}
check_path "$WEB_DIR" "前端目录"
check_path "$SVC_DIR" "后端目录"
check_path "$DOC_DIR" "文档目录"
check_path "$BACKUP_DIR" "备份目录"
check_path "$ROLLBACK_DIR" "回滚脚本目录"

[ "$WEB_DIR" != "$SVC_DIR" ] || die "前端目录和后端目录不能相同"
[ "$WEB_NAME" != "$SVC_NAME" ] || die "前端和后端目录名不能相同（备份会重名）: $WEB_NAME"

case "$(uname -s)" in
  Linux*) ;;
  *) die "deploy.sh 需在服务器（银河麒麟/Linux）执行，当前系统 $(uname -s)" ;;
esac

# ============================================================
# 包内容
# ============================================================
need_file() { [ -e "$1" ] || die "发布包缺少 $1"; }
[ "$DO_WEB" -eq 1 ] && need_file "$PKG/web/index.html"
[ "$DO_DOC" -eq 1 ] && need_file "$PKG/docs/index.html"
if [ "$DO_SVC" -eq 1 ]; then
  need_file "$PKG/service/start.sh"
  need_file "$PKG/service/stop.sh"
  [ -n "$JAR_NAME" ] || die "JAR_NAME 未定义"
  [ -f "$PKG/service/$JAR_NAME" ] || die "发布包缺少 service/$JAR_NAME"
fi

# ============================================================
# 运行用户（必须在停服务之前定下来）
# ============================================================
IS_ROOT=0
[ "$(id -u)" -eq 0 ] && IS_ROOT=1

dir_owner() {
  local p="$1"
  if [ -d "$p" ]; then
    stat -c '%U' "$p"
  elif [ -d "$(dirname "$p")" ]; then
    stat -c '%U' "$(dirname "$p")"
  else
    id -un
  fi
}

OWNER="$(dir_owner "$SVC_DIR")"
if [ "$OWNER" = "root" ] && [ "${ALLOW_ROOT:-0}" != "1" ]; then
  if [ -n "${SUDO_USER:-}" ] && [ "${SUDO_USER}" != "root" ]; then
    OWNER="$SUDO_USER"
    echo "服务目录属主是 root，改用 sudo 调用者 $OWNER 运行 Java（可用 RUN_USER 指定）"
  else
    die "服务目录 $SVC_DIR 属主是 root。为避免以 root 运行 Java（此时服务未动，仍按原状运行）：
  指定 RUN_USER=<运行用户>，或先 chown -R <运行用户> $SVC_DIR
  确实要用 root 跑，设 ALLOW_ROOT=1"
  fi
fi
[ -n "${RUN_USER:-}" ] && OWNER="$RUN_USER"
id "$OWNER" >/dev/null 2>&1 || die "运行用户不存在: ${OWNER}"
if [ "$IS_ROOT" -eq 1 ] && [ "$OWNER" != "root" ] && ! command -v su >/dev/null 2>&1; then
  die "找不到 su，无法以 $OWNER 身份启动 Java"
fi

# ============================================================
# 目录：不存在就建，属主交给运行用户
# ============================================================
ensure_dir() {
  local dir="$1" owner="${2:-}" p
  [ -d "$dir" ] && return 0
  mkdir -p "$dir" || die "无法创建目录 ${dir}（需要 sudo）"
  if [ "$IS_ROOT" -eq 1 ] && [ -n "$owner" ] && [ "$owner" != "root" ]; then
    p="$dir"
    while [ "$p" != "/" ]; do
      chown "$owner:" "$p" 2>/dev/null || true
      [ "$p" = "$DEPLOY_ROOT" ] && break
      p="$(dirname "$p")"
    done
  fi
}

check_writable() {
  local p="$1" what="$2"
  [ -w "$p" ] || die "没有写权限: ${p}（${what}；请用 sudo 或用 --root 指定可写目录）"
}

echo "========================================================"
echo "🚀 部署 ${APP_TITLE:-$APP_NAME}"
echo "📂 发布包: $PKG"
echo "🌍 环境: $DEPLOY_ENV   profile: $PROFILE   port: $APP_PORT"
echo "🏠 部署根: $DEPLOY_ROOT"
echo "🌐 前端: $WEB_DIR"
[ "$HAS_DOC" = "1" ] && echo "📄 文档: $DOC_DIR"
echo "⚙️  后端: $SVC_DIR"
echo "💾 备份: $BACKUP_DIR"
echo "↩️  回滚: $ROLLBACK_DIR/${APP_NAME}-rollback.sh"
echo "👤 运行用户: $OWNER"
if [ -f "$BUILD_FILE" ]; then
  sed 's/^/🔖 /' "$BUILD_FILE"
fi
echo "========================================================"

ensure_dir "$DEPLOY_ROOT" "$OWNER"
ensure_dir "$UPLOAD_DIR" "$OWNER"
ensure_dir "$BACKUP_DIR" "$OWNER"
ensure_dir "$ROLLBACK_DIR" "$OWNER"
[ "$DO_WEB" -eq 1 ] && ensure_dir "$BACKUP_DIR/$WEB_CAT" "$OWNER"
[ "$DO_SVC" -eq 1 ] && ensure_dir "$BACKUP_DIR/$SVC_CAT" "$OWNER"
[ "$DO_DOC" -eq 1 ] && ensure_dir "$BACKUP_DIR/$DOC_CAT" "$OWNER"
[ "$DO_WEB" -eq 1 ] && mkdir -p "$(dirname "$WEB_DIR")"
[ "$DO_SVC" -eq 1 ] && mkdir -p "$(dirname "$SVC_DIR")"
[ "$DO_DOC" -eq 1 ] && mkdir -p "$(dirname "$DOC_DIR")"
true

[ "$DO_WEB" -eq 1 ] && check_writable "$(dirname "$WEB_DIR")" "前端父目录"
[ "$DO_DOC" -eq 1 ] && check_writable "$(dirname "$DOC_DIR")" "文档父目录"
[ "$DO_SVC" -eq 1 ] && check_writable "$(dirname "$SVC_DIR")" "后端父目录"
check_writable "$BACKUP_DIR" "备份目录"
check_writable "$ROLLBACK_DIR" "回滚脚本目录"

# ============================================================
# pre-check 钩子：停服务之前的最后一次机会
# ============================================================
# 本次部署统一时间戳：前端、后端、文档、回滚都用它，避免跨秒错位
TS="$(date +%Y%m%d-%H%M%S)"

run_hook() {
  local name="$1" hook="$PKG/hooks/$1"
  [ -f "$hook" ] || return 0
  echo
  echo "== 钩子: $name =="
  DEPLOY_ROOT="$DEPLOY_ROOT" DEPLOY_ENV="$DEPLOY_ENV" PROFILE="$PROFILE" \
  PKG="$PKG" TS="${TS:-}" BACKUP_DIR="$BACKUP_DIR" OWNER="$OWNER" \
    bash "$hook" || die "钩子 $name 失败（服务未改动）"
}

run_hook "pre-check.sh"

# ============================================================
# 工具
# ============================================================
java_running() {
  ps -eo pid=,comm=,args= 2>/dev/null | LC_ALL=C awk -v name="${APP_NAME}-data-service" '
    ($2=="java" || $2 ~ /\/java$/) && index($0,"-jar")>0 && index($0,name)>0 {f=1}
    END{exit(f?0:1)}'
}

keep_backups() {
  local prefix="$1" extra
  extra="$(ls -dt "${prefix}"* 2>/dev/null | tail -n +$((KEEP_BACKUPS + 1)) || true)"
  [ -n "$extra" ] || return 0
  echo "$extra" | while IFS= read -r p; do
    [ -n "$p" ] || continue
    echo "  清理旧备份 $p"
    rm -rf "$p"
  done
}

fix_perms() {
  local dir="$1" owner="${2:-}" p
  [ -d "$dir" ] || return 0
  chmod 755 "$dir" 2>/dev/null || true
  chmod -R a+rX "$dir" 2>/dev/null || true

  p="$(dirname "$dir")"
  while [ "$p" != "/" ] && [ -n "$p" ]; do
    chmod a+rx "$p" 2>/dev/null || true
    p="$(dirname "$p")"
  done

  if command -v chcon >/dev/null 2>&1; then
    chcon -Rt httpd_sys_content_t "$dir" 2>/dev/null ||
      chcon -Rt svirt_sandbox_file_t "$dir" 2>/dev/null || true
  fi

  if [ "$IS_ROOT" -eq 1 ] && [ -n "$owner" ] && [ "$owner" != "root" ]; then
    chown -R "$owner:" "$dir" 2>/dev/null || true
    [ -f "$dir/nohup.out" ] && chown "$owner:" "$dir/nohup.out" 2>/dev/null || true
  fi
}

# 整目录备份：mv 到 backup/<类别>/<名字>.bak.<TS>，并写入 env 标记
backup_dir() {
  local dir="$1" cat="$2"
  [ -d "$dir" ] || return 0
  local name bak
  name="$(basename "$dir")"
  bak="$BACKUP_DIR/$cat/${name}.bak.$TS"
  ensure_dir "$BACKUP_DIR/$cat" "$OWNER"
  mv "$dir" "$bak" || die "备份失败: $dir -> $bak"
  # 只有后端备份写 env 标记，回滚时据此沿用原环境
  if [ "$cat" = "$SVC_CAT" ]; then
    printf '%s\n' "$DEPLOY_ENV" > "$bak/env"
  fi
  echo "  备份 $dir -> $bak"
}

# 从包里放目录到目标（先拷到同盘临时目录，再 mv，失败可回退）
place_dir() {
  local src="$1" dst="$2" marker="$3"
  local tmp="${dst}.new.$$"
  rm -rf "$tmp"
  mkdir -p "$tmp"
  cp -R "$src/." "$tmp/" || { rm -rf "$tmp"; die "复制失败: $src -> $dst"; }
  if [ -n "$marker" ] && [ ! -e "$tmp/$marker" ]; then
    rm -rf "$tmp"
    die "包内缺少 ${marker}（${src}）"
  fi
  mkdir -p "$(dirname "$dst")"
  mv "$tmp" "$dst" || { rm -rf "$tmp"; die "替换失败: $dst"; }
  echo "  已替换 $dst"
}

run_in_svc() {
  local cmd="$1"
  if [ "$IS_ROOT" -eq 1 ] && [ "$OWNER" != "root" ]; then
    local qdir qpath qjava
    printf -v qdir '%q' "$SVC_DIR"
    printf -v qpath '%q' "$PATH"
    printf -v qjava '%q' "${JAVA_HOME:-}"
    su - "$OWNER" -s /bin/bash -c "command -v java >/dev/null 2>&1 || { export PATH=$qpath; export JAVA_HOME=$qjava; }; cd $qdir && $cmd"
  else
    ( cd "$SVC_DIR" && bash -c "$cmd" )
  fi
}

wait_port() {
  local i=0
  while [ "$i" -lt "$WAIT_SECS" ]; do
    if (exec 3<>"/dev/tcp/127.0.0.1/${APP_PORT}") 2>/dev/null; then return 0; fi
    sleep 1
    i=$((i + 1))
  done
  return 1
}

# nginx：只覆盖本项目那一个片段，绝不碰主配置（主配置里还有别的项目）
# 先备份 → 覆盖 → nginx -t → 失败回滚 → reload
deploy_nginx() {
  if [ "$HAS_NGINX" != "1" ]; then
    echo "== Nginx：HAS_NGINX=0，跳过 =="
    return 0
  fi
  if [ "$SKIP_NGINX" -eq 1 ]; then
    echo "== Nginx：--skip-nginx，跳过 =="
    return 0
  fi
  if [ -z "$NGINX_SRC" ] || [ ! -f "$PKG/$NGINX_SRC" ]; then
    echo "== Nginx：包内没有 ${NGINX_SRC:-片段文件}，跳过 =="
    return 0
  fi
  [ -n "$NGINX_CONF" ] || die "NGINX_CONF 未配置（scripts/conf/project.env）"

  local src="$PKG/$NGINX_SRC" conf_dir bdir bak
  conf_dir="$(dirname "$NGINX_CONF")"

  if [ ! -w "$conf_dir" ] && [ "$(id -u)" -ne 0 ]; then
    echo "== Nginx：无权限写 ${conf_dir}，跳过 =="
    echo "  手工执行："
    echo "    sudo mkdir -p $conf_dir"
    echo "    sudo cp $src $NGINX_CONF"
    echo "    sudo $NGINX_BIN -t && sudo $NGINX_BIN -s reload"
    return 0
  fi
  mkdir -p "$conf_dir" || die "无法创建 ${conf_dir}（需要 sudo）"

  bdir="$BACKUP_DIR/nginx"
  bak=""
  if [ -f "$NGINX_CONF" ]; then
    mkdir -p "$bdir" || die "无法创建 $bdir"
    bak="$bdir/$(basename "$NGINX_CONF").bak.$TS"
    cp "$NGINX_CONF" "$bak" || die "备份 nginx 片段失败: $NGINX_CONF"
    echo "  备份 $NGINX_CONF -> $bak"
    keep_backups "$bdir/$(basename "$NGINX_CONF").bak."
  fi

  cp "$src" "$NGINX_CONF" || die "覆盖 nginx 片段失败: $NGINX_CONF"

  if [ ! -x "$NGINX_BIN" ]; then
    echo "  ⚠️  找不到 ${NGINX_BIN}，请手动 nginx -t && nginx -s reload"
    return 0
  fi
  if ! "$NGINX_BIN" -t; then
    if [ -n "$bak" ] && [ -f "$bak" ]; then
      cp "$bak" "$NGINX_CONF"
      echo "  ❌ nginx -t 失败，已回滚 ${NGINX_CONF}（备份 ${bak}）" >&2
    else
      rm -f "$NGINX_CONF"
      echo "  ❌ nginx -t 失败，已删除新增的 $NGINX_CONF" >&2
    fi
    die "nginx 配置校验失败，未 reload（服务本身已部署成功）"
  fi
  if ! "$NGINX_BIN" -s reload; then
    echo "  ⚠️  nginx -t 通过，但 reload 失败（master 可能是 root）。手动：sudo $NGINX_BIN -s reload"
  else
    echo "  ✅ nginx 片段已更新并 reload"
  fi
}

ROLLBACK_SCRIPT="$ROLLBACK_DIR/${APP_NAME}-rollback.sh"

generate_rollback() {
  local src="$PKG/rollback.sh"
  if [ ! -f "$src" ]; then
    echo "⚠️  包内没有 rollback.sh，跳过生成回滚脚本"
    return 0
  fi
  ensure_dir "$ROLLBACK_DIR" "$OWNER"
  local dst="$ROLLBACK_SCRIPT"
  {
    head -n 1 "$src"
    printf 'DEPLOYED_APP_NAME=%q\n'   "$APP_NAME"
    printf 'DEPLOYED_APP_TITLE=%q\n'  "${APP_TITLE:-$APP_NAME}"
    printf 'DEPLOYED_DEPLOY_ROOT=%q\n' "$DEPLOY_ROOT"
    printf 'DEPLOYED_WEB_DIRNAME=%q\n' "$WEB_DIRNAME"
    printf 'DEPLOYED_SVC_DIRNAME=%q\n' "$SVC_DIRNAME"
    printf 'DEPLOYED_WEB_DIR=%q\n'     "$WEB_DIR"
    printf 'DEPLOYED_SVC_DIR=%q\n'     "$SVC_DIR"
    printf 'DEPLOYED_BACKUP_DIR=%q\n'  "$BACKUP_DIR"
    printf 'DEPLOYED_ENV=%q\n'         "$DEPLOY_ENV"
    printf 'DEPLOYED_PROFILE=%q\n'     "$PROFILE"
    printf 'DEPLOYED_CONSUL_IP=%q\n'   "$CONSUL_IP"
    printf 'DEPLOYED_CONSUL_PORT=%q\n' "$CONSUL_PORT"
    printf 'DEPLOYED_APP_PORT=%q\n'    "$APP_PORT"
    printf 'DEPLOYED_KEEP_BACKUPS=%q\n' "$KEEP_BACKUPS"
    tail -n +2 "$src"
  } > "$dst.tmp"
  mv "$dst.tmp" "$dst"
  chmod 755 "$dst"
  echo "  已生成回滚脚本: $dst"
}

# ============================================================
# [1/6] 停止服务
# ============================================================
if [ "$DO_SVC" -eq 1 ]; then
  echo
  echo "== [1/6] 停止服务 =="
  if [ -f "$PKG/service/stop.sh" ]; then
    JAR_NAME="$JAR_NAME" bash "$PKG/service/stop.sh" || true
  elif [ -f "$SVC_DIR/stop.sh" ]; then
    bash "$SVC_DIR/stop.sh" || true
  fi
  java_running && die "旧 Java 仍在运行，终止部署（ps -ef | grep ${APP_NAME}-data-service 后 kill）"
  echo "  已停止"
else
  echo
  echo "== [1/6] 跳过（只替换前端/文档）=="
fi

# ============================================================
# [2/6] 备份当前版本（同一时间戳）
# ============================================================
echo
echo "== [2/6] 备份当前版本（TS=${TS}）=="
[ "$DO_WEB" -eq 1 ] && backup_dir "$WEB_DIR" "$WEB_CAT"
[ "$DO_DOC" -eq 1 ] && backup_dir "$DOC_DIR" "$DOC_CAT"
[ "$DO_SVC" -eq 1 ] && backup_dir "$SVC_DIR" "$SVC_CAT"
echo "  完成"

# ============================================================
# [3/6] 替换文件
# ============================================================
echo
echo "== [3/6] 替换文件 =="
[ "$DO_WEB" -eq 1 ] && place_dir "$PKG/web" "$WEB_DIR" index.html
[ "$DO_DOC" -eq 1 ] && place_dir "$PKG/docs" "$DOC_DIR" index.html
if [ "$DO_SVC" -eq 1 ]; then
  SVC_STAGE="$BACKUP_DIR/.stage.$$"
  rm -rf "$SVC_STAGE"
  mkdir -p "$SVC_STAGE"
  cp -R "$PKG/service/." "$SVC_STAGE/" || { rm -rf "$SVC_STAGE"; die "复制后端文件失败"; }
  [ -f "$BUILD_FILE" ] && cp "$BUILD_FILE" "$SVC_STAGE/BUILD.txt"
  chmod 755 "$SVC_STAGE/start.sh" "$SVC_STAGE/stop.sh" 2>/dev/null || true
  place_dir "$SVC_STAGE" "$SVC_DIR" start.sh
  rm -rf "$SVC_STAGE"
fi

# ============================================================
# [4/6] 权限 / 属主 / 回滚脚本
# ============================================================
echo
echo "== [4/6] 权限 / 回滚脚本 =="
[ "$DO_WEB" -eq 1 ] && fix_perms "$WEB_DIR" "$OWNER"
[ "$DO_DOC" -eq 1 ] && fix_perms "$DOC_DIR" "$OWNER"
[ "$DO_SVC" -eq 1 ] && fix_perms "$SVC_DIR" "$OWNER"
# nohup.out 必须可写，否则非 root 启动会因重定向失败而根本起不来
if [ "$DO_SVC" -eq 1 ] && [ "$IS_ROOT" -eq 1 ] && [ "$OWNER" != "root" ]; then
  touch "$SVC_DIR/nohup.out" && chown "$OWNER:" "$SVC_DIR/nohup.out" || true
fi
generate_rollback

# ============================================================
# [5/6] 启动 + 健康检查
# ============================================================
if [ "$DO_SVC" -eq 1 ] && [ "$START_SERVICE" -eq 1 ]; then
  echo
  echo "== [5/6] 启动（profile=${PROFILE}）=="
  if ! run_in_svc "bash ./start.sh $(printf '%q' "$CONSUL_IP") $(printf '%q' "$CONSUL_PORT") '' $(printf '%q' "$PROFILE")"; then
    echo "❌ start.sh 执行失败" >&2
    tail -n 40 "$SVC_DIR/nohup.out" 2>/dev/null || true
    START_OK=0
  elif wait_port; then
    echo "  ✅ 已监听 ${APP_PORT}"
    START_OK=1
  else
    echo "❌ ${WAIT_SECS}s 内端口 ${APP_PORT} 未监听" >&2
    tail -n 40 "$SVC_DIR/nohup.out" 2>/dev/null || echo "(无日志)" >&2
    START_OK=0
  fi

  if [ "$START_OK" -ne 1 ]; then
    if [ "$AUTO_ROLLBACK" -eq 1 ] && [ -d "$BACKUP_DIR/$SVC_CAT/${SVC_NAME}.bak.$TS" ]; then
      echo
      echo "↩️  自动回滚到 $TS ..."
      bash "$ROLLBACK_SCRIPT" --to "$TS" || echo "❌ 自动回滚失败，请人工介入" >&2
    else
      echo "回滚命令: bash $ROLLBACK_SCRIPT --to $TS" >&2
    fi
    die "部署失败"
  fi
else
  echo
  echo "== [5/6] 跳过启动 =="
fi

# ============================================================
# nginx 片段（HAS_NGINX=1 才执行；只动本项目那一个文件）
# ============================================================
echo
deploy_nginx

# ============================================================
# [6/6] after-start 钩子 + 清理
# ============================================================
run_hook "after-start.sh"

echo
echo "== [6/6] 清理旧备份（保留最近 $KEEP_BACKUPS 份）=="
keep_backups "$BACKUP_DIR/$WEB_CAT/${WEB_NAME}.bak."
keep_backups "$BACKUP_DIR/$SVC_CAT/${SVC_NAME}.bak."
keep_backups "$BACKUP_DIR/$DOC_CAT/${DOC_NAME}.bak."
keep_backups "$BACKUP_DIR/$WEB_CAT/${WEB_NAME}.failed."
keep_backups "$BACKUP_DIR/$SVC_CAT/${SVC_NAME}.failed."
keep_backups "$BACKUP_DIR/$DOC_CAT/${DOC_NAME}.failed."

echo
echo "========================================================"
echo "✅ 部署完成（TS=${TS}）"
echo "   前端: $WEB_DIR"
echo "   后端: $SVC_DIR"
echo "   回滚: bash $ROLLBACK_SCRIPT"
echo "   jar 和前端 dist 必须同一次发布，否则会话提示会对不上"
echo "========================================================"
