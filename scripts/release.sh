#!/usr/bin/env bash
# deploy-kit v1.0.0
# 执行环境守卫：紧跟 shebang，放在 set/空行之前——CRLF 下空行会变成一条 "\r" 命令干扰排查。
[ -n "${BASH_VERSION:-}" ] || { echo "请用 bash 执行（Git Bash）: bash scripts/release.sh" >&2; exit 1; } # bash guard
grep -q $'\r' "$0" && { echo "脚本是 CRLF 换行，请 dos2unix 或 git checkout -- scripts" >&2; exit 1; } # CRLF guard

# ============================================================================
# 一键构建 + 自解压安装包（前端 + 文档 + 后端）
#
# 在构建机（内网 Windows Git Bash / 银河麒麟）执行：
#   bash scripts/release.sh --test
#   bash scripts/release.sh --prod
#   bash scripts/release.sh --test --skip-web      # 用已有 web/dist
#   bash scripts/release.sh --test --skip-docs     # 不出文档
#
# 产物：<输出目录>/<app>-install-<test|prod>-YYYYMMDD-HHMM.sh
# 拷到服务器直接执行，参数原样传给 deploy.sh：
#   bash <app>-install-test-20261208-1638.sh
#   sudo bash <app>-install-test-20261208-1638.sh   # 需要写 nginx 片段时
#
# 项目差异来自：
#   scripts/conf/project.env  目录名、jar 名、是否有文档
#   scripts/conf/<env>.env    profile、Consul、端口、BUILD_OVERLAY
#   scripts/hooks/after-build.sh  可选，构建后打包前（见 deploy-kit README）
# ============================================================================

set -euo pipefail

die() { echo "❌ 错误: $*" >&2; exit 1; }

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

KIT_VERSION="1.0.0"

# ============================================================
# 参数
# ============================================================
ENV_LABEL=""
SKIP_WEB=0
SKIP_DOCS=0
OUT_DIR_OVERRIDE=""

for arg in "$@"; do
  case "$arg" in
    --test)      [ "$ENV_LABEL" = "prod" ] && die "--test 和 --prod 只能选一个"; ENV_LABEL="test" ;;
    --prod)      [ "$ENV_LABEL" = "test" ] && die "--test 和 --prod 只能选一个"; ENV_LABEL="prod" ;;
    --skip-web)  SKIP_WEB=1 ;;
    --skip-docs) SKIP_DOCS=1 ;;
    --)          ;;
    -h|--help)
      sed -n '/^# =====/,/^# =====/p' "$0" | head -20 | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *) die "未知参数 ${arg}（只支持 --test / --prod / --skip-web / --skip-docs）" ;;
  esac
done
[ -n "$ENV_LABEL" ] || die "必须指定环境：
  bash scripts/release.sh --test
  bash scripts/release.sh --prod"

# ============================================================
# 配置
# ============================================================
CONF_DIR="$ROOT/scripts/conf"
PROJ_CONF="$CONF_DIR/project.env"
ENV_CONF="$CONF_DIR/${ENV_LABEL}.env"
[ -f "$PROJ_CONF" ] || die "缺少 ${PROJ_CONF}（从 deploy-kit 的 conf/project.env.example 拷一份）"
[ -f "$ENV_CONF" ]  || die "缺少 $ENV_CONF"

load_conf() {
  local f="$1" tmp
  tmp="$(mktemp "${TMPDIR:-/tmp}/dk-conf.XXXXXX")"
  tr -d '\r' < "$f" > "$tmp"
  # shellcheck disable=SC1090
  . "$tmp"
  rm -f "$tmp"
}

APP_NAME=""; APP_TITLE=""; JAR_NAME=""; WEB_DIRNAME=""; SVC_DIRNAME=""; DOC_DIRNAME=""
HAS_DOC=1; HAS_NGINX=1; NGINX_CONF=""; NGINX_SRC=""; DEFAULT_ROOT=""
WEB_DIST="web/dist"; DOC_DIST="docs/.vitepress/dist"
load_conf "$PROJ_CONF"

SPRING_PROFILE=""; CONSUL_IP=""; CONSUL_PORT="8500"; APP_PORT=""; BUILD_OVERLAY=0
load_conf "$ENV_CONF"

[ -n "$APP_NAME" ]  || die "project.env 缺 APP_NAME"
[ -n "$JAR_NAME" ]  || die "project.env 缺 JAR_NAME"
[ -n "$WEB_DIRNAME" ] || die "project.env 缺 WEB_DIRNAME"
[ -n "$SVC_DIRNAME" ] || die "project.env 缺 SVC_DIRNAME"
[ -n "$DEFAULT_ROOT" ] || die "project.env 缺 DEFAULT_ROOT"
case "$DEFAULT_ROOT" in
  *CHANGE_ME*) die "project.env 的 DEFAULT_ROOT 还是占位符: ${DEFAULT_ROOT}（填服务器部署根，如 /home/<用户>）" ;;
esac
[ -n "$APP_PORT" ]  || die "$ENV_CONF 缺 APP_PORT"
[ -n "$CONSUL_IP" ] || die "$ENV_CONF 缺 CONSUL_IP（空着不出包，避免测试/正式连错 Consul）"
[ -n "$SPRING_PROFILE" ] || die "$ENV_CONF 缺 SPRING_PROFILE"
case "$APP_PORT" in ''|*[!0-9]*) die "APP_PORT 必须是数字: $APP_PORT" ;; esac

# BUILD_OVERLAY=1：SDK 硬编码读 classpath（如 H4A 的 config/sdk-config.yml），
# 必须按环境打包，所以要校验 application.yml 的 active 与 --test/--prod 一致
if [ "$BUILD_OVERLAY" = "1" ]; then
  APP_YML="$ROOT/service/src/main/resources/application.yml"
  [ -f "$APP_YML" ] || die "BUILD_OVERLAY=1 但找不到 $APP_YML"
  ACTIVE_LINE="$(tr -d '\r' < "$APP_YML" | grep -n '^[[:space:]]*active:' | head -1 || true)"
  [ -n "$ACTIVE_LINE" ] || die "$APP_YML 里找不到 spring.profiles.active"
  ACTIVE_LINE_NO="${ACTIVE_LINE%%:*}"
  ACTIVE="$(printf '%s' "$ACTIVE_LINE" | sed 's/^[0-9]*:[[:space:]]*active:[[:space:]]*//; s/[[:space:]#].*//')"
  if [ "$ACTIVE" != "$SPRING_PROFILE" ]; then
    die "BUILD_OVERLAY=1：application.yml 的 active 是「${ACTIVE}」，但 $ENV_CONF 的 SPRING_PROFILE 是「${SPRING_PROFILE}」。
  文件: service/src/main/resources/application.yml:$ACTIVE_LINE_NO
  两者必须一致，否则打出来的 jar 里 classpath 配置是另一个环境的。"
  fi
fi

if [ "$HAS_DOC" = "1" ] && [ "$SKIP_DOCS" -eq 0 ]; then
  [ -n "$DOC_DIRNAME" ] || die "HAS_DOC=1 但 project.env 缺 DOC_DIRNAME"
fi

echo "========================================================"
echo "🚀 构建 ${APP_TITLE:-$APP_NAME}（deploy-kit v${KIT_VERSION}）"
echo "🌍 环境: $ENV_LABEL   profile: $SPRING_PROFILE   port: $APP_PORT"
echo "🌐 Consul: ${CONSUL_IP}:${CONSUL_PORT}"
echo "🏠 默认部署根: $DEFAULT_ROOT"
echo "📂 项目根: $ROOT"
echo "⏰ $(date '+%Y-%m-%d %H:%M:%S')"
echo "========================================================"

# ============================================================
# 工具：Git Bash 下 .cmd 要走 cmd.exe，否则丢参数
# ============================================================
to_unix_path() {
  local p="${1:-}"
  [ -n "$p" ] || { echo ""; return 0; }
  if command -v cygpath >/dev/null 2>&1; then
    cygpath -u "$p" 2>/dev/null || echo "$p"
  else
    echo "$p"
  fi
}

[ -n "${JAVA_HOME:-}" ]  && PATH="$(to_unix_path "$JAVA_HOME")/bin:$PATH"
[ -n "${MAVEN_HOME:-}" ] && PATH="$(to_unix_path "$MAVEN_HOME")/bin:$PATH"
[ -z "${MAVEN_HOME:-}" ] && [ -n "${M2_HOME:-}" ] && PATH="$(to_unix_path "$M2_HOME")/bin:$PATH"
export PATH
hash -r 2>/dev/null || true

resolve_bin() {
  local n="$1"
  for c in "$n" "${n}.cmd" "${n}.exe"; do
    if command -v "$c" >/dev/null 2>&1; then command -v "$c"; return 0; fi
  done
  return 1
}

run_maybe_cmd() {
  local bin="$1"; shift
  case "$bin" in
    *.cmd|*.bat)
      MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*' cmd.exe /c "$(cygpath -w "$bin" 2>/dev/null || echo "$bin")" "$@"
      ;;
    *) "$bin" "$@" ;;
  esac
}

MVN_BIN="$(resolve_bin mvn)" || die "找不到 mvn。内网 Windows 先跑一次 bash scripts/setup-gitbash-env.sh"
PNPM_BIN="$(resolve_bin pnpm || true)"
if [ -z "$PNPM_BIN" ]; then
  command -v corepack >/dev/null 2>&1 && PNPM_BIN="corepack pnpm" || die "找不到 pnpm"
fi
run_pnpm() {
  if [ "$PNPM_BIN" = "corepack pnpm" ]; then corepack pnpm "$@"; else run_maybe_cmd "$PNPM_BIN" "$@"; fi
}

# ============================================================
# [1/4] 前端
# ============================================================
echo
if [ "$SKIP_WEB" -eq 1 ]; then
  echo "📦 [1/4] 前端：使用现有 ${WEB_DIST}（跳过构建）"
  [ -f "$ROOT/$WEB_DIST/index.html" ] || die "--skip-web 需要已有 ${WEB_DIST}（先在外网 pnpm build）"
else
  echo "📦 [1/4] 构建前端"
  [ -f "$ROOT/web/package.json" ] || die "缺少 web/package.json"
  ( cd "$ROOT/web" && { [ -d node_modules ] || run_pnpm install; } && rm -rf dist && run_pnpm build )
  [ -f "$ROOT/$WEB_DIST/index.html" ] || die "前端构建失败：$WEB_DIST/index.html 未生成"
fi

# ============================================================
# [2/4] 文档
# ============================================================
echo
if [ "$HAS_DOC" != "1" ] || [ "$SKIP_DOCS" -eq 1 ]; then
  echo "📦 [2/4] 文档：跳过"
else
  echo "📦 [2/4] 构建文档"
  [ -f "$ROOT/docs/package.json" ] || die "缺少 docs/package.json"
  # VitePress 增量缓存会打出旧 HTML，必须删
  ( cd "$ROOT/docs" && { [ -d node_modules ] || run_pnpm install; } && rm -rf .vitepress/cache .vitepress/dist && run_pnpm build )
  [ -f "$ROOT/$DOC_DIST/index.html" ] || die "文档构建失败：$DOC_DIST/index.html 未生成"
fi

# ============================================================
# [3/4] 后端
# ============================================================
echo
echo "📦 [3/4] 构建后端"
# 用 maven.test.skip 而不是 -DskipTests：项目 pom 里可能显式写了 <skipTests>false</skipTests>
# 盖住父 POM，POM 的显式值优先级高于命令行 -DskipTests，那个参数会失效。
( cd "$ROOT/service" && run_maybe_cmd "$MVN_BIN" -Dmaven.test.skip=true clean package )

shopt -s nullglob
JARS=("$ROOT/service/target"/*.jar)
shopt -u nullglob
BUILT_JAR=""
for f in "${JARS[@]}"; do
  case "$f" in *.original|*-sources.jar|*-javadoc.jar) continue ;; esac
  BUILT_JAR="$f"
  break
done
[ -n "$BUILT_JAR" ] && [ -f "$BUILT_JAR" ] || die "找不到后端 jar（service/target/*.jar）"

# ============================================================
# [4/4] 组装 + 打包
# ============================================================
echo
echo "📦 [4/4] 组装发布包"
STAMP="$(date +%Y%m%d-%H%M)"
STAGE="$ROOT/.release-stage"
rm -rf "$STAGE"
mkdir -p "$STAGE/web" "$STAGE/service"

cp -R "$ROOT/$WEB_DIST/." "$STAGE/web/"
if [ "$HAS_DOC" = "1" ] && [ "$SKIP_DOCS" -eq 0 ]; then
  mkdir -p "$STAGE/docs"
  cp -R "$ROOT/$DOC_DIST/." "$STAGE/docs/"
fi

cp "$BUILT_JAR" "$STAGE/service/$JAR_NAME"

copy_lf() {
  tr -d '\r' < "$1" > "$2"
  chmod 755 "$2"
}
copy_lf "$ROOT/scripts/start.sh" "$STAGE/service/start.sh"
copy_lf "$ROOT/scripts/stop.sh"  "$STAGE/service/stop.sh"
copy_lf "$ROOT/scripts/deploy.sh"   "$STAGE/deploy.sh"
copy_lf "$ROOT/scripts/rollback.sh" "$STAGE/rollback.sh"

# 项目钩子：随包走，deploy.sh / after-build 用
if [ -d "$ROOT/scripts/hooks" ]; then
  mkdir -p "$STAGE/hooks"
  cp -R "$ROOT/scripts/hooks/." "$STAGE/hooks/"
fi

# nginx 片段：只覆盖本项目那一个文件，绝不碰主配置
if [ "$HAS_NGINX" = "1" ] && [ -n "${NGINX_SRC:-}" ] && [ -f "$ROOT/$NGINX_SRC" ]; then
  copy_lf "$ROOT/$NGINX_SRC" "$STAGE/$NGINX_SRC"
fi

# 构建指纹：线上出问题时可确认跑的是哪一版
file_sha256() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1" | awk '{print $1}'
  else echo unavailable; fi
}

{
  echo "built_at=$(date '+%Y-%m-%d %H:%M:%S')"
  echo "kit=v$KIT_VERSION"
  echo "env=$ENV_LABEL"
  echo "profile=$SPRING_PROFILE"
  echo "consul_ip=$CONSUL_IP"
  echo "consul_port=$CONSUL_PORT"
  echo "app_port=$APP_PORT"
  echo "app_name=$APP_NAME"
  echo "app_title=${APP_TITLE:-$APP_NAME}"
  echo "jar_name=$JAR_NAME"
  echo "web_dirname=$WEB_DIRNAME"
  echo "svc_dirname=$SVC_DIRNAME"
  echo "doc_dirname=${DOC_DIRNAME:-}"
  echo "has_doc=$HAS_DOC"
  echo "has_nginx=$HAS_NGINX"
  echo "nginx_src=${NGINX_SRC:-}"
  echo "nginx_conf=${NGINX_CONF:-}"
  echo "default_root=$DEFAULT_ROOT"
  echo "git=$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown)"
  echo "jar_sha256=$(file_sha256 "$STAGE/service/$JAR_NAME")"
} > "$STAGE/BUILD.txt"

# after-build 钩子：改前端产物、往 service/ 里塞额外文件等
if [ -f "$ROOT/scripts/hooks/after-build.sh" ]; then
  echo
  echo "== 钩子: after-build.sh =="
  ROOT="$ROOT" STAGE="$STAGE" DEPLOY_ENV="$ENV_LABEL" PROFILE="$SPRING_PROFILE" \
  CONSUL_IP="$CONSUL_IP" CONSUL_PORT="$CONSUL_PORT" APP_PORT="$APP_PORT" \
    bash "$ROOT/scripts/hooks/after-build.sh" || die "钩子 after-build.sh 失败"
fi

# ---- 自解压头 ----
PAYLOAD_ITEMS="web service deploy.sh rollback.sh BUILD.txt"
[ -d "$STAGE/docs" ] && PAYLOAD_ITEMS="$PAYLOAD_ITEMS docs"
[ -d "$STAGE/hooks" ] && PAYLOAD_ITEMS="$PAYLOAD_ITEMS hooks"
[ -n "${NGINX_SRC:-}" ] && [ -f "$STAGE/$NGINX_SRC" ] && PAYLOAD_ITEMS="$PAYLOAD_ITEMS $NGINX_SRC"

PAYLOAD="$STAGE/payload.tar.gz"
# shellcheck disable=SC2086
tar -czf "$PAYLOAD" -C "$STAGE" $PAYLOAD_ITEMS
gzip -t "$PAYLOAD" 2>/dev/null || die "payload.tar.gz 生成失败"

HEADER="$STAGE/install-header.sh"
cat > "$HEADER" <<'HEADER_EOF'
#!/usr/bin/env bash
[ -n "${BASH_VERSION:-}" ] || { echo "请用 bash 执行: bash $0" >&2; exit 1; }
head -n 1 "$0" | grep -q $'\r' && { echo "安装包是 CRLF 换行（被文本方式转换过）。请重新二进制拷贝原文件" >&2; exit 1; }

# ============================================================================
# 自解压安装包
# built_at=@STAMP@   env=@ENV@
#
#   bash @NAME@                 # 部署
#   sudo bash @NAME@            # 部署 + 写 nginx 片段
#   bash @NAME@ --web-only      # 只换前端
#   参数原样传给 deploy.sh（--help 看全部）
# ============================================================================

set -eu

die() { echo "❌ 错误: $*" >&2; exit 1; }

case "$(uname -s)" in
  Linux*) ;;
  *) die "请在服务器（银河麒麟/Linux）执行，不要在 Windows Git Bash / macOS 上跑安装包" ;;
esac

command -v tar  >/dev/null 2>&1 || die "找不到 tar"
command -v gzip >/dev/null 2>&1 || die "找不到 gzip"

TMP="/tmp/@APP@-install-@STAMP@-$$"
rm -rf "$TMP"
mkdir -p "$TMP"
trap 'rm -rf "$TMP"' EXIT

LINE="$(awk '/^__DK_PAYLOAD_BELOW__\r?$/ {print NR+1; exit}' "$0")"
[ -n "${LINE:-}" ] || die "安装包损坏：找不到 payload 标记"
tail -n +"${LINE}" "$0" > "$TMP/payload.tar.gz"
gzip -t "$TMP/payload.tar.gz" 2>/dev/null || die "payload 不是 gzip（安装包未完整拷贝，或被文本编辑器打开后保存过）"
tar -xzf "$TMP/payload.tar.gz" -C "$TMP" || die "解压失败"
[ -f "$TMP/deploy.sh" ] || die "解压后缺少 deploy.sh"
[ -f "$TMP/web/index.html" ] || die "解压后缺少 web/index.html"

echo "===== 安装包 ====="
[ -f "$TMP/BUILD.txt" ] && cat "$TMP/BUILD.txt"
echo "=================="

status=0
bash "$TMP/deploy.sh" "$@" || status=$?
exit "$status"
__DK_PAYLOAD_BELOW__
HEADER_EOF

esc_sed() { printf '%s' "$1" | sed -e 's/[\\&|]/\\&/g'; }
INSTALLER_NAME="${APP_NAME}-install-${ENV_LABEL}-${STAMP}.sh"
sed -e "s|@STAMP@|$STAMP|g" \
    -e "s|@ENV@|$ENV_LABEL|g" \
    -e "s|@APP@|$(esc_sed "$APP_NAME")|g" \
    -e "s|@NAME@|$(esc_sed "$INSTALLER_NAME")|g" \
    "$HEADER" | tr -d '\r' > "$STAGE/install-header.lf.sh"
bash -n "$STAGE/install-header.lf.sh" || die "自解压头脚本语法错误"

pick_outdir() {
  local d
  for d in "$(to_unix_path "${USERPROFILE:-}")/Desktop" "${HOME:-}/Desktop" "${HOME:-}/桌面" "$ROOT/dist"; do
    [ -n "$d" ] && [ -d "$d" ] && { echo "$d"; return 0; }
  done
  echo "$ROOT"
}
OUT_DIR="${OUTPUT_DIR:-$(pick_outdir)}"
mkdir -p "$OUT_DIR"
OUT="$OUT_DIR/$INSTALLER_NAME"

cat "$STAGE/install-header.lf.sh" "$PAYLOAD" > "$OUT"
chmod 755 "$OUT"
rm -rf "$STAGE"

echo
echo "========================================================"
echo "✅ 安装包: $OUT"
echo "   $(ls -lh "$OUT" | awk '{print $5}')   env=$ENV_LABEL   profile=$SPRING_PROFILE"
echo
echo "   拷到服务器（二进制方式）后："
echo "     bash $(basename "$OUT")"
echo "     sudo bash $(basename "$OUT")        # 需要写 nginx 片段时"
echo "   回滚：bash ${DEFAULT_ROOT}/rollback/${APP_NAME}-rollback.sh"
echo "========================================================"
