#!/usr/bin/env bash
# deploy-kit v1.0.0
# 执行环境守卫：紧跟 shebang，放在 set/空行之前——CRLF 下空行会变成一条 "\r" 命令干扰排查。
[ -n "${BASH_VERSION:-}" ] || { echo "请用 bash 执行: bash $0" >&2; exit 1; } # bash guard
grep -q $'\r' "$0" && { echo "脚本是 CRLF 换行，请 dos2unix 或 git checkout -- scripts" >&2; exit 1; } # CRLF guard

# ============================================================================
# 源码打包：把项目打成 tar.gz 带进内网（排除依赖、构建产物、本地配置）
#
#   bash scripts/package.sh
#   bash scripts/package.sh --out /d/transfer
#
# 产物：<输出目录>/<项目目录名>-YYYYMMDD.tar.gz
# 内网用 7-Zip 覆盖解压到已有工程目录。
# ============================================================================

set -euo pipefail

die() { echo "❌ 错误: $*" >&2; exit 1; }

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
NAME="$(basename "$ROOT")"

OUT_DIR=""
while [ $# -gt 0 ]; do
  case "$1" in
    --out) [ $# -ge 2 ] || die "--out 需要目录"; OUT_DIR="$2"; shift 2 ;;
    --) shift ;;
    -h|--help) sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "未知参数 $1" ;;
  esac
done
[ -n "$OUT_DIR" ] || OUT_DIR="$HOME/Desktop"
[ -d "$OUT_DIR" ] || die "输出目录不存在: $OUT_DIR"

OUTPUT="$OUT_DIR/${NAME}-$(date +%Y%m%d).tar.gz"

# macOS / Windows 垃圾文件（tar --exclude 在 BSD 上不一定递归匹配）
find . -name '.DS_Store' -delete 2>/dev/null || true
find . -name 'Thumbs.db' -delete 2>/dev/null || true

tar -czf "$OUTPUT" \
  --exclude='node_modules' \
  --exclude='web/dist' \
  --exclude='docs/.vitepress/cache' \
  --exclude='docs/.vitepress/dist' \
  --exclude='service/target' \
  --exclude='service/.flattened-pom.xml' \
  --exclude='service/lib' \
  --exclude='.release-stage' \
  --exclude='.git' \
  --exclude='.codegraph' \
  --exclude='.claude' \
  --exclude='.vscode' \
  --exclude='.idea' \
  --exclude='.DS_Store' \
  --exclude='Thumbs.db' \
  --exclude='*.tsbuildinfo' \
  --exclude='*.tar.gz' \
  --exclude='*-install-*.sh' \
  --exclude='web/pnpm-lock.yaml' \
  --exclude='web/.npmrc' \
  --exclude='web/.env*.local' \
  --exclude='web/e2e/.auth' \
  --exclude='web/e2e/playwright-report' \
  --exclude='web/e2e/test-results' \
  --exclude='web/test-results' \
  -C "$ROOT" .

echo "已生成: $OUTPUT"
echo "  $(ls -lh "$OUTPUT" | awk '{print $5}')"
echo
echo "内网：7-Zip 覆盖解压到已有工程目录（不会带 lockfile / .npmrc，本地配置不受影响）。"
echo "然后："
echo "  bash scripts/release.sh --test"
