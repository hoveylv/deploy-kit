#!/usr/bin/env bash
# 执行环境守卫：紧跟 shebang，放在 set/空行之前——CRLF 下空行会变成一条 "\r" 命令干扰排查。
[ -n "${BASH_VERSION:-}" ] || { echo "请用 bash 执行: bash $0" >&2; exit 1; } # bash guard
grep -q $'\r' "$0" && { echo "脚本是 CRLF 换行，请 dos2unix $(basename "$0")" >&2; exit 1; } # CRLF guard

# ============================================================================
# 新项目落地：把 deploy-kit 的脚本和配置骨架放进项目里
#
#   bash scaffold.sh <项目目录> [选项]
#   bash scaffold.sh /path/to/myapp
#   bash scaffold.sh /path/to/myapp --port 17006 --doc 0 --nginx 0
#
# 做的事：
#   1. 拷 scripts/*.sh、scripts/conf/ 到 <项目>/scripts/
#   2. 生成 conf/project.env、test.env、prod.env（已存在不覆盖）
#   3. 打印还要手填的项
#
# 不做的事：不碰业务代码、不改 pom/package.json、不提交 git
#
# 选项：
#   --port <端口>     写进 test.env / prod.env 的 APP_PORT（默认留空待填）
#   --doc <0|1>       是否有文档（默认 1）
#   --nginx <0|1>     是否管理 nginx 片段（默认 1）
#   --force           已存在的脚本也覆盖（升级用）
#   -h, --help        显示帮助
# ============================================================================

set -euo pipefail

die() { echo "❌ 错误: $*" >&2; exit 1; }

KIT="$(cd "$(dirname "$0")" && pwd)"
# 版本号唯一来源：scripts/deploy.sh 头部的 `# deploy-kit vX.Y.Z`
KIT_VERSION="$(sed -n 's/.*deploy-kit v\([0-9][0-9.]*\).*/\1/p' "$KIT/scripts/deploy.sh" | head -1)"
[ -n "$KIT_VERSION" ] || KIT_VERSION="unknown"

usage() {
  cat <<'USAGE'
用法: bash scaffold.sh <项目目录> [选项]
  --port <端口>     APP_PORT，默认留空
  --doc <0|1>       是否有文档，默认 1
  --nginx <0|1>     是否管理 nginx 片段，默认 1
  --force           覆盖已存在的脚本（升级用；conf 永不覆盖）
  -h, --help        显示帮助
USAGE
}

PROJ=""
APP_PORT=""
HAS_DOC=1
HAS_NGINX=1
FORCE=0

while [ $# -gt 0 ]; do
  case "$1" in
    --port)   [ $# -ge 2 ] || die "--port 需要参数";  APP_PORT="$2"; shift 2 ;;
    --doc)    [ $# -ge 2 ] || die "--doc 需要参数";   HAS_DOC="$2"; shift 2 ;;
    --nginx)  [ $# -ge 2 ] || die "--nginx 需要参数"; HAS_NGINX="$2"; shift 2 ;;
    --force)  FORCE=1; shift ;;
    --)       shift ;;
    -h|--help) usage; exit 0 ;;
    -*)       die "未知参数 $1（--help 查看用法）" ;;
    *)        [ -z "$PROJ" ] || die "只能指定一个项目目录"; PROJ="$1"; shift ;;
  esac
done

[ -n "$PROJ" ] || { usage; die "缺少项目目录"; }
[ -d "$PROJ" ] || die "目录不存在: $PROJ"
PROJ="$(cd "$PROJ" && pwd)"

case "$HAS_DOC" in 0|1) ;; *) die "--doc 只能是 0 或 1" ;; esac
case "$HAS_NGINX" in 0|1) ;; *) die "--nginx 只能是 0 或 1" ;; esac
if [ -n "$APP_PORT" ]; then
  case "$APP_PORT" in ''|*[!0-9]*) die "--port 必须是数字" ;; esac
fi

APP_NAME="$(basename "$PROJ" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9_-]/-/g')"
[ -n "$APP_NAME" ] || die "无法从目录名推断 APP_NAME"
[ "$APP_NAME" != "deploy-kit" ] || die "不要往 deploy-kit 自己身上套脚手架"

echo "========================================================"
echo "🔧 deploy-kit v$KIT_VERSION → $PROJ"
echo "📛 APP_NAME: $APP_NAME"
echo "📄 文档: $([ "$HAS_DOC" -eq 1 ] && echo 有 || echo 无)   nginx: $([ "$HAS_NGINX" -eq 1 ] && echo 管 || echo 不管)"
echo "========================================================"

mkdir -p "$PROJ/scripts/conf"

# 1) 脚本
for f in "$KIT"/scripts/*.sh; do
  [ -f "$f" ] || continue
  base="$(basename "$f")"
  dst="$PROJ/scripts/$base"
  if [ -f "$dst" ] && [ "$FORCE" -eq 0 ]; then
    echo "  跳过已存在: scripts/${base}（升级请加 --force）"
    continue
  fi
  cp "$f" "$dst"
  chmod 755 "$dst"
  echo "  写入 scripts/$base"
done

# 2) 钩子示例（带 .example，不改名不生效）
mkdir -p "$PROJ/scripts/hooks"
for f in "$KIT"/hooks/*.example; do
  [ -f "$f" ] || continue
  base="$(basename "$f")"
  dst="$PROJ/scripts/hooks/$base"
  if [ -f "$dst" ] && [ "$FORCE" -eq 0 ]; then
    echo "  跳过已存在: scripts/hooks/${base}（升级请加 --force）"
    continue
  fi
  cp "$f" "$dst"
  chmod 755 "$dst"
  echo "  写入 scripts/hooks/$base"
done

# 3) 配置骨架（已存在不覆盖）
render() {
  local src="$1" dst="$2"
  if [ -f "$dst" ]; then
    echo "  跳过已存在: ${dst#"$PROJ"/}（不覆盖）"
    return 0
  fi
  sed -e "s|__APP_NAME__|$APP_NAME|g" \
      -e "s|__APP_TITLE__|$APP_NAME|g" \
      -e "s|__HAS_DOC__|$HAS_DOC|g" \
      -e "s|__HAS_NGINX__|$HAS_NGINX|g" \
      -e "s|__APP_PORT__|$APP_PORT|g" \
      "$src" > "$dst"
  echo "  写入 ${dst#"$PROJ"/}"
}

render "$KIT/conf/project.env.example" "$PROJ/scripts/conf/project.env"
render "$KIT/conf/test.env.example"    "$PROJ/scripts/conf/test.env"
render "$KIT/conf/prod.env.example"    "$PROJ/scripts/conf/prod.env"

echo
echo "========================================================"
echo "✅ 骨架已就位，还要手填："
echo "   1. scripts/conf/project.env"
echo "      - APP_TITLE        中文名"
echo "      - JAR_NAME         后端打出来的 jar 名"
echo "      - *_DIRNAME        服务器目录名"
echo "      - NGINX_CONF       nginx 片段路径（HAS_NGINX=1 时）"
echo "      - DEFAULT_ROOT     服务器部署根"
echo "   2. scripts/conf/test.env、prod.env"
echo "      - CONSUL_IP        必填，空着 release.sh 会拒绝出包"
echo "      - APP_PORT         端口，各项目自己分配"
echo "      - SPRING_PROFILE   test 一般 dev，prod 一般 prod"
echo "      - BUILD_OVERLAY    H4A 这类硬编码 classpath 配置的填 1"
echo
echo "   然后：bash scripts/release.sh --test"
echo "========================================================"
