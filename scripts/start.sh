#!/bin/bash
# deploy-kit v1.0.0
# 服务器服务目录里执行。jar 名优先读同目录 BUILD.txt，其次取唯一的 *.jar。
#
# 用法: bash start.sh [consul_ip] [consul_port] [consul_acl_token] [profile]
#   profile 缺省取 BUILD.txt 的 profile，再缺省 prod
#   已在跑则先停，避免双进程抢端口

[ -n "${BASH_VERSION:-}" ] || { echo "请用 bash 执行: bash $0" >&2; exit 1; }

set -eu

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
[ -n "$JAR_NAME" ] && [ -f "$JAR_NAME" ] || { echo "找不到 jar（本目录没有 *.jar）" >&2; exit 1; }

command -v java >/dev/null 2>&1 || {
  echo "找不到 java，请确认 PATH / JAVA_HOME" >&2
  exit 1
}

consul_ip="${1:-${CONSUL_IP:-}}"
consul_port="${2:-${CONSUL_PORT:-8500}}"
consul_acl_token="${3:-${CONSUL_ACL_TOKEN:-}}"
profile="${4:-${SPRING_PROFILES_ACTIVE:-$(build_val profile)}}"
profile="${profile:-prod}"

if [ -z "$consul_ip" ]; then
  echo "⚠️  未指定 Consul 地址：正常部署由 deploy.sh 从 BUILD.txt 传入；" >&2
  echo "    手工启动请传第 1 个参数，或先 export CONSUL_IP" >&2
fi

echo "jar=$JAR_NAME"
echo "consul_ip=$consul_ip"
echo "consul_port=$consul_port"
echo "profile=$profile"

# 已在跑则先停，避免双进程抢端口。杀不掉就不要再起一份（旧进程会继续对外提供旧 class）
if [ -f ./stop.sh ]; then
  bash ./stop.sh || true
fi
if ps -ef | grep -q "[j]ava.*${JAR_NAME%.jar}"; then
  echo "旧进程仍在，拒绝启动。ps -ef | grep ${JAR_NAME%.jar}" >&2
  exit 1
fi

# nohup.out 追加写：文件不存在时会以当前用户创建；已存在但属主不是当前用户会直接失败
nohup java -Dfile.encoding=UTF-8 -Dloader.path=./lib \
  -Dtsf_consul_ip="$consul_ip" -Dtsf_consul_port="$consul_port" \
  -Dspring.cloud.consul.config.acl-token="$consul_acl_token" \
  -Dspring.profiles.active="$profile" \
  -jar "$JAR_NAME" >>nohup.out 2>&1 &

echo "start $JAR_NAME pid=$!"
echo "日志: $(pwd)/nohup.out"
