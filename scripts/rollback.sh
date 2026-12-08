#!/usr/bin/env bash
# deploy-kit v1.0.0
# 执行环境守卫：紧跟 shebang，放在 set/空行之前——CRLF 下空行会变成一条 "\r" 命令干扰排查。
[ -n "${BASH_VERSION:-}" ] || { echo "请用 bash 执行: bash $0" >&2; exit 1; } # bash guard
grep -q $'\r' "$0" && { echo "脚本是 CRLF 换行: $(basename "$0")。请执行 dos2unix，或重新二进制拷贝" >&2; exit 1; } # CRLF guard

# ============================================================================
# 服务器端一键回滚（前端 + 后端）
#
# 正常不手动拷：deploy.sh 会把它固化到
#   <部署根>/rollback/<app>-rollback.sh
# 参数（部署根、目录、profile、Consul、端口）已写进文件头，直接执行即可：
#
#   bash <部署根>/rollback/<app>-rollback.sh            # 回到最近一次备份
#   bash <部署根>/rollback/<app>-rollback.sh --list     # 看有哪些备份
#   bash <部署根>/rollback/<app>-rollback.sh --to 20261208-163800
#   bash <部署根>/rollback/<app>-rollback.sh --no-start # 只还原文件，不启动
#
# 回滚范围：前端目录 + 后端目录。文档只备份不回滚（错版手动处理）。
# upload/ 永不参与。
#
# 选项：
#   --list, -l            只列出历史备份
#   --to <时间戳|目录>    回滚到指定备份，默认最近一份
#   --no-start            只还原文件，不启动服务
#   --keep <n>            备份保留份数，默认 3
#   --root <目录>         部署根，覆盖固化值
#   --web-dir/--svc-dir/--backup-dir/--profile/--consul-ip/--consul-port/--port
#   -h, --help            显示帮助
# ============================================================================

set -euo pipefail

die() { echo "❌ 错误: $*" >&2; exit 1; }

APP_NAME="${APP_NAME:-${DEPLOYED_APP_NAME:-}}"
APP_TITLE="${APP_TITLE:-${DEPLOYED_APP_TITLE:-$APP_NAME}}"
DEPLOY_ROOT="${DEPLOY_ROOT:-${DEPLOYED_DEPLOY_ROOT:-}}"
WEB_DIRNAME="${WEB_DIRNAME:-${DEPLOYED_WEB_DIRNAME:-}}"
SVC_DIRNAME="${SVC_DIRNAME:-${DEPLOYED_SVC_DIRNAME:-}}"
WEB_DIR="${WEB_DIR:-${DEPLOYED_WEB_DIR:-}}"
SVC_DIR="${SVC_DIR:-${DEPLOYED_SVC_DIR:-}}"
BACKUP_DIR="${BACKUP_DIR:-${DEPLOYED_BACKUP_DIR:-}}"
PROFILE="${PROFILE:-${DEPLOYED_PROFILE:-}}"
CONSUL_IP="${CONSUL_IP:-${DEPLOYED_CONSUL_IP:-}}"
CONSUL_PORT="${CONSUL_PORT:-${DEPLOYED_CONSUL_PORT:-8500}}"
APP_PORT="${APP_PORT:-${DEPLOYED_APP_PORT:-}}"
KEEP_BACKUPS="${KEEP_BACKUPS:-${DEPLOYED_KEEP_BACKUPS:-3}}"
WAIT_SECS="${WAIT_SECS:-60}"
DEPLOY_ENV="${DEPLOY_ENV:-${DEPLOYED_ENV:-}}"

START_SERVICE=1
LIST_ONLY=0
TARGET=""
WEB_SET=0
SVC_SET=0
BACKUP_SET=0

usage() {
  cat <<'USAGE'
用法: bash <app>-rollback.sh [选项]
  --list, -l            只列出历史备份
  --to <时间戳|目录>    回滚到指定备份（默认最近一份）
  --no-start            只还原文件，不启动服务
  --keep <n>            备份保留份数，默认 3
  --root <目录>         部署根，覆盖固化值
  --web-dir <目录>      前端目录
  --svc-dir <目录>      后端目录
  --backup-dir <目录>   备份根目录
  --profile <p>         Spring profile
  --consul-ip <ip>      Consul 地址
  --consul-port <port>  Consul 端口
  --port <port>         健康检查端口
  -h, --help            显示帮助
USAGE
}

while [ $# -gt 0 ]; do
  case "$1" in
    --list|-l)       LIST_ONLY=1; shift ;;
    --to)            [ $# -ge 2 ] || die "--to 需要参数";            TARGET="$2";       shift 2 ;;
    --no-start)      START_SERVICE=0; shift ;;
    --keep)          [ $# -ge 2 ] || die "--keep 需要参数";          KEEP_BACKUPS="$2"; shift 2 ;;
    --root)          [ $# -ge 2 ] || die "--root 需要参数";          DEPLOY_ROOT="$2";  shift 2 ;;
    --web-dir)       [ $# -ge 2 ] || die "--web-dir 需要参数";       WEB_DIR="$2"; WEB_SET=1;      shift 2 ;;
    --svc-dir)       [ $# -ge 2 ] || die "--svc-dir 需要参数";       SVC_DIR="$2"; SVC_SET=1;      shift 2 ;;
    --backup-dir)    [ $# -ge 2 ] || die "--backup-dir 需要参数";    BACKUP_DIR="$2"; BACKUP_SET=1; shift 2 ;;
    --profile)       [ $# -ge 2 ] || die "--profile 需要参数";       PROFILE="$2";      shift 2 ;;
    --consul-ip)     [ $# -ge 2 ] || die "--consul-ip 需要参数";     CONSUL_IP="$2";    shift 2 ;;
    --consul-port)   [ $# -ge 2 ] || die "--consul-port 需要参数";   CONSUL_PORT="$2";  shift 2 ;;
    --port)          [ $# -ge 2 ] || die "--port 需要参数";          APP_PORT="$2";     shift 2 ;;
    --)              shift ;;
    -h|--help)       usage; exit 0 ;;
    *) die "未知参数 $1（--help 查看用法）" ;;
  esac
done

[ -n "$APP_NAME" ] || die "APP_NAME 未定义：请用 deploy.sh 生成的回滚脚本，或加 --root 后手工指定目录"
[ -n "$DEPLOY_ROOT" ] || DEPLOY_ROOT="$(dirname "$(dirname "$(dirname "$SVC_DIR")")")"
[ -n "$WEB_DIRNAME" ] || WEB_DIRNAME="web/${APP_NAME}-data-web"
[ -n "$SVC_DIRNAME" ] || SVC_DIRNAME="service/${APP_NAME}-data-service"
[ -n "$BACKUP_DIR" ] || BACKUP_DIR="${DEPLOY_ROOT}/backup"
[ "$WEB_SET" -eq 0 ] && WEB_DIR="${WEB_DIR:-${DEPLOY_ROOT}/${WEB_DIRNAME}}"
[ "$SVC_SET" -eq 0 ] && SVC_DIR="${SVC_DIR:-${DEPLOY_ROOT}/${SVC_DIRNAME}}"
[ "$BACKUP_SET" -eq 0 ] && BACKUP_DIR="${BACKUP_DIR:-${DEPLOY_ROOT}/backup}"
PROFILE="${PROFILE:-prod}"

WEB_NAME="$(basename "$WEB_DIR")"
SVC_NAME="$(basename "$SVC_DIR")"
WEB_CAT="${WEB_DIRNAME%%/*}"
SVC_CAT="${SVC_DIRNAME%%/*}"

case "$KEEP_BACKUPS" in
  ''|*[!0-9]*) die "--keep 必须是数字: $KEEP_BACKUPS" ;;
esac
[[ -n "$APP_PORT" ]] || die "APP_PORT 未定义：请用 --port 指定"

case "$(uname -s)" in
  Linux*) ;;
  *) die "rollback.sh 需在服务器（银河麒麟/Linux）执行，当前系统 $(uname -s)" ;;
esac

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
  [[ -n "$extra" ]] || return 0
  echo "$extra" | while IFS= read -r p; do
    [[ -n "$p" ]] || continue
    echo "  清理旧备份 $p"
    rm -rf "$p"
  done
}

fix_perms() {
  local dir="$1" owner="${2:-}" p
  [[ -d "$dir" ]] || return 0
  chmod 755 "$dir" 2>/dev/null || true
  chmod -R a+rX "$dir" 2>/dev/null || true

  p="$(dirname "$dir")"
  while [[ "$p" != "/" && -n "$p" ]]; do
    chmod a+rx "$p" 2>/dev/null || true
    p="$(dirname "$p")"
  done

  if command -v chcon >/dev/null 2>&1; then
    chcon -Rt httpd_sys_content_t "$dir" 2>/dev/null ||
      chcon -Rt svirt_sandbox_file_t "$dir" 2>/dev/null || true
  fi

  if [[ "$(id -u)" -eq 0 && -n "$owner" && "$owner" != "root" ]]; then
    chown -R "$owner:" "$dir" 2>/dev/null || true
    [[ -f "$dir/nohup.out" ]] && chown "$owner:" "$dir/nohup.out" 2>/dev/null || true
  fi
}

# ============================================================
# --list
# ============================================================
if [[ "$LIST_ONLY" -eq 1 ]]; then
  echo "备份列表（${BACKUP_DIR}）："
  found=0
  while IFS= read -r b; do
    [[ -n "$b" ]] || continue
    found=1
    ts="${b##*.bak.}"
    tag="[仅后端]"
    [[ -d "$BACKUP_DIR/web/${WEB_NAME}.bak.${ts}" ]] && tag="[前端+后端]"
    env=""
    [[ -f "$b/env" ]] && env=" env=$(tr -d ' \n\r' < "$b/env")"
    echo "  $ts  $tag$env"
  done < <(ls -dt "$BACKUP_DIR/service/${SVC_NAME}.bak."* 2>/dev/null || true)
  [[ "$found" -eq 1 ]] || echo "  （暂无备份）"
  exit 0
fi

# ============================================================
# 定位备份
# ============================================================
if [[ -n "$TARGET" ]]; then
  if [[ -d "$TARGET" ]]; then
    BACKUP_SVC="$TARGET"
    TS="${TARGET##*.bak.}"
  else
    TS="$TARGET"
    BACKUP_SVC="$BACKUP_DIR/service/${SVC_NAME}.bak.${TS}"
  fi
else
  BACKUP_SVC="$(ls -dt "$BACKUP_DIR/service/${SVC_NAME}.bak."* 2>/dev/null | head -1 || true)"
  TS="${BACKUP_SVC##*.bak.}"
fi
[[ -n "$BACKUP_SVC" && -d "$BACKUP_SVC" ]] || die "未找到后端备份（--list 查看可用备份）"

BACKUP_WEB="$BACKUP_DIR/web/${WEB_NAME}.bak.${TS}"
HAS_WEB=0
[[ -d "$BACKUP_WEB" ]] && HAS_WEB=1

# 未显式指定环境时沿用该备份部署时的环境，避免测试机回滚成正式配置
if [[ -z "$DEPLOY_ENV" && -f "$BACKUP_SVC/env" ]]; then
  DEPLOY_ENV="$(tr -d ' \n\r' < "$BACKUP_SVC/env")"
fi

echo "========================================================"
echo "↩️  回滚 $APP_TITLE"
echo "🌐 前端: $WEB_DIR"
echo "⚙️  后端: $SVC_DIR"
echo "💾 备份: $BACKUP_DIR"
echo "📦 后端备份: $BACKUP_SVC"
if [[ "$HAS_WEB" -eq 1 ]]; then
  echo "📦 前端备份: $BACKUP_WEB"
else
  echo "⚠️  该版本没有前端备份，只恢复后端"
fi
echo "🌍 env: ${DEPLOY_ENV:-未知}   profile: ${PROFILE}   port: ${APP_PORT}"
echo "========================================================"

# ============================================================
# [1/3] 停止服务
# ============================================================
echo
echo "== [1/3] 停止服务 =="
if [[ -f "$SVC_DIR/stop.sh" ]]; then
  bash "$SVC_DIR/stop.sh" || true
fi
java_running && die "旧 Java 仍在运行，终止回滚（ps -ef | grep ${APP_NAME}-data-service 后 kill）"

# ============================================================
# [2/3] 还原文件
# ============================================================
echo "== [2/3] 还原文件 =="
FAILED_TS="$(date +%Y%m%d-%H%M%S)"
CUR_OWNER_SVC="$(stat -c '%U' "$SVC_DIR" 2>/dev/null || echo '')"
CUR_OWNER_WEB="$(stat -c '%U' "$WEB_DIR" 2>/dev/null || echo '')"

if [[ -d "$SVC_DIR" ]]; then
  FAILED_SVC="$BACKUP_DIR/${SVC_CAT}/${SVC_NAME}.failed.${FAILED_TS}"
  mkdir -p "$(dirname "$FAILED_SVC")"
  mv "$SVC_DIR" "$FAILED_SVC"
  echo "  当前后端移入: $FAILED_SVC"
fi
mkdir -p "$(dirname "$SVC_DIR")"
mv "$BACKUP_SVC" "$SVC_DIR"

if [[ "$HAS_WEB" -eq 1 ]]; then
  if [[ -d "$WEB_DIR" ]]; then
    FAILED_WEB="$BACKUP_DIR/${WEB_CAT}/${WEB_NAME}.failed.${FAILED_TS}"
    mkdir -p "$(dirname "$FAILED_WEB")"
    mv "$WEB_DIR" "$FAILED_WEB"
    echo "  当前前端移入: $FAILED_WEB"
  fi
  mkdir -p "$(dirname "$WEB_DIR")"
  mv "$BACKUP_WEB" "$WEB_DIR"
fi

fix_perms "$WEB_DIR" "$CUR_OWNER_WEB"
fix_perms "$SVC_DIR" "$CUR_OWNER_SVC"

for d in "$BACKUP_DIR"/*/*.bak."$TS"; do
  [[ -d "$d" ]] || continue
  case "$d" in
    "$BACKUP_DIR/web/"*|"$BACKUP_DIR/service/"*) ;;
    *) echo "  提示: 同批次还有 ${d}（不在回滚范围，需要时手动还原）" ;;
  esac
done

# ============================================================
# [3/3] 启动 + 健康检查
# ============================================================
if [[ "$START_SERVICE" -eq 1 ]]; then
  echo "== [3/3] 启动（profile=${PROFILE}）=="
  if ! ( cd "$SVC_DIR" && bash ./start.sh "$CONSUL_IP" "$CONSUL_PORT" "" "$PROFILE" ); then
    echo "❌ start.sh 执行失败，请人工介入" >&2
    tail -n 40 "$SVC_DIR/nohup.out" 2>/dev/null || true
    exit 1
  fi

  ready=0
  i=0
  while [[ "$i" -lt "$WAIT_SECS" ]]; do
    if (exec 3<>"/dev/tcp/127.0.0.1/${APP_PORT}") 2>/dev/null; then ready=1; break; fi
    sleep 1
    i=$((i + 1))
  done
  if [[ "$ready" -ne 1 ]]; then
    echo "❌ 回滚后端口 ${APP_PORT} 未监听，请人工介入" >&2
    tail -n 40 "$SVC_DIR/nohup.out" 2>/dev/null || echo "(无日志)" >&2
    exit 1
  fi
  echo "✅ 服务已监听 ${APP_PORT}"
else
  echo "== [3/3] --no-start：跳过启动与健康检查 =="
fi

keep_backups "$BACKUP_DIR/${SVC_CAT}/${SVC_NAME}.bak."
keep_backups "$BACKUP_DIR/${WEB_CAT}/${WEB_NAME}.bak."
keep_backups "$BACKUP_DIR/${SVC_CAT}/${SVC_NAME}.failed."
keep_backups "$BACKUP_DIR/${WEB_CAT}/${WEB_NAME}.failed."

echo
echo "========================================================"
echo "✅ 回滚完成（备份时间 ${TS}）"
echo "   前端: $WEB_DIR"
echo "   后端: $SVC_DIR"
echo "========================================================"
