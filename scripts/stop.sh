#!/bin/bash
# deploy-kit v1.0.0
# 服务器服务目录里执行：停掉本目录的 jar 进程（只匹配 java -jar ...<jar 名>，不会误杀别的项目）

[ -n "${BASH_VERSION:-}" ] || { echo "请用 bash 执行: bash $0" >&2; exit 1; }

set -u

cd "$(dirname "$0")"

build_val() {
  [ -f BUILD.txt ] || return 0
  awk -F= -v k="$1" '$1==k {sub(/^[^=]*=/,""); print; exit}' BUILD.txt | tr -d '\r'
}

JAR_NAME="${JAR_NAME:-$(build_val jar_name)}"
if [ -z "$JAR_NAME" ] || [ ! -f "$JAR_NAME" ]; then
  JAR_NAME="$(ls -1 ./*.jar 2>/dev/null | grep -v -e original -e sources | head -1 || true)"
  JAR_NAME="$(basename "${JAR_NAME:-}")"
fi
NAME="${JAR_NAME%.jar}"
[ -n "$NAME" ] || { echo "找不到 jar，无法确定进程名" >&2; exit 1; }

wait_for_process_exit() {
  local pidKilled=$1 begin end
  begin=$(date +%s)
  while kill -0 "$pidKilled" >/dev/null 2>&1; do
    echo -n "."
    sleep 1
    end=$(date +%s)
    if [ $((end - begin)) -gt 60 ]; then
      echo
      echo "等待超时，改为 kill -9 $pidKilled"
      kill -9 "$pidKilled" 2>/dev/null || true
      break
    fi
  done
  echo
}

pids=$(ps -ef | grep "[j]ava.*${NAME}" | awk '{print $2}' || true)

if [ -z "$pids" ]; then
  echo "程序未运行"
  exit 0
fi

echo "程序正在运行: $pids"
for pid in $pids; do
  kill -15 "$pid" 2>/dev/null || true
  wait_for_process_exit "$pid"
done

if ps -ef | grep -q "[j]ava.*${NAME}"; then
  echo "仍有进程残留"
  exit 1
fi
echo "进程已经停止"
