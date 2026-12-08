#!/usr/bin/env bash
# deploy-kit v1.0.0
# 内网 Windows Git Bash：把 JAVA_HOME / MAVEN_HOME 写进 ~/.bashrc，
# 之后新开的 Git Bash 里 java、mvn 就能像 node、pnpm 一样直接用。
#
# 用法（仓库根，Git Bash）：
#   bash scripts/setup-gitbash-env.sh
# 路径自己指定（Windows 或 /c/... 都行）：
#   bash scripts/setup-gitbash-env.sh --java "C:\Program Files\Java\jdk1.8.0_xxx" --maven "D:\apache-maven-3.9.6"
#
# 写完后会尝试 source；仍 command not found 就关掉 Git Bash 重开。

if [ -z "${BASH_VERSION:-}" ]; then
  echo "请用 Git Bash 执行: bash scripts/setup-gitbash-env.sh" >&2
  exit 1
fi

set -eu

die() { echo "错误: $*" >&2; exit 1; }

if [[ "$(head -n 1 "$0")" == *$'\r' ]]; then
  die "脚本是 CRLF 换行。git checkout -- scripts && git config core.autocrlf false"
fi

JAVA_ARG=""
MAVEN_ARG=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --java)
      [[ $# -ge 2 ]] || die "--java 需要路径"
      JAVA_ARG="$2"; shift 2
      ;;
    --maven|--mvn)
      [[ $# -ge 2 ]] || die "--maven 需要路径"
      MAVEN_ARG="$2"; shift 2
      ;;
    -h|--help)
      awk 'NR==1{next} /^#/{print; next} {exit}' "$0"
      exit 0
      ;;
    *) die "未知参数 $1" ;;
  esac
done

case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*) ;;
  *) die "这是给 Windows Git Bash 用的。当前系统 $(uname -s)" ;;
esac

to_unix_path() {
  local p="${1:-}"
  [[ -n "$p" ]] || { echo ""; return 0; }
  if command -v cygpath >/dev/null 2>&1; then
    cygpath -u "$p" 2>/dev/null || echo "$p"
  else
    echo "$p"
  fi
}

win_cmd_var() {
  local name="$1" v
  command -v cmd.exe >/dev/null 2>&1 || { echo ""; return 0; }
  v="$(MSYS_NO_PATHCONV=1 cmd.exe /c "echo %${name}%" 2>/dev/null | tr -d '\r' | tail -n 1)"
  if [[ -z "$v" || "$v" == "%${name}%" ]]; then
    echo ""
  else
    echo "$v"
  fi
}

win_where() {
  local name="$1" line
  command -v cmd.exe >/dev/null 2>&1 || return 1
  line="$(MSYS_NO_PATHCONV=1 cmd.exe /c "where $name" 2>/dev/null | tr -d '\r' | head -n 1)"
  [[ -n "$line" ]] || return 1
  case "$line" in
    *"Could not find"*|*"INFO:"*|*"找不到"*) return 1 ;;
  esac
  echo "$line"
}

has_javac() {
  local dir
  dir="$(dirname "$1")"
  [[ -f "$dir/javac.exe" || -f "$dir/javac" ]]
}

home_of_bin() {
  (cd "$(dirname "$1")/.." && pwd)
}

pick_newest_dir() {
  local d newest=""
  for d in "$@"; do
    [[ -d "$d" ]] || continue
    if [[ -z "$newest" || "$d" > "$newest" ]]; then
      newest="$d"
    fi
  done
  [[ -n "$newest" ]] && echo "$newest"
}

resolve_java_home() {
  local p bin w jh
  if [[ -n "$JAVA_ARG" ]]; then
    p="$(to_unix_path "$JAVA_ARG")"
    [[ -d "$p/bin" ]] || p="$(cd "$p/.." && pwd)"
    [[ -f "$p/bin/java.exe" || -f "$p/bin/java" ]] || die "--java 不是 JDK 目录: $JAVA_ARG"
    echo "$p"
    return 0
  fi
  if [[ -n "${JAVA_HOME:-}" ]]; then
    p="$(to_unix_path "$JAVA_HOME")"
    if [[ -f "$p/bin/javac.exe" || -f "$p/bin/javac" ]]; then
      echo "$p"
      return 0
    fi
  fi
  jh="$(win_cmd_var JAVA_HOME)"
  if [[ -n "$jh" ]]; then
    p="$(to_unix_path "$jh")"
    if [[ -f "$p/bin/javac.exe" || -f "$p/bin/javac" ]]; then
      echo "$p"
      return 0
    fi
  fi
  if command -v javac >/dev/null 2>&1; then
    bin="$(command -v javac)"
    home_of_bin "$bin"
    return 0
  fi
  if w="$(win_where javac 2>/dev/null || true)"; then
    home_of_bin "$(to_unix_path "$w")"
    return 0
  fi

  local newest
  shopt -s nullglob
  newest="$(pick_newest_dir \
    /c/Program\ Files/Java/jdk1.8* \
    /c/Program\ Files/Java/jdk-1.8* \
    /c/Program\ Files/Java/jdk8* \
    /c/Program\ Files/Eclipse\ Adoptium/jdk-8* \
    /c/Program\ Files/Microsoft/jdk-1.8* \
    /c/Program\ Files/Zulu/zulu-8* \
    /c/Program\ Files/BellSoft/LibericaJDK-8* \
    /c/Java/jdk* \
    /c/jdk* \
    /d/jdk* \
    /d/java/jdk* \
    /d/Java/jdk* \
    /e/jdk* \
    "$HOME"/.jdks/* \
    "$(to_unix_path "${USERPROFILE:-}")"/.jdks/* \
    /c/Program\ Files/Java/jdk* \
    /c/Program\ Files/Eclipse\ Adoptium/jdk-* \
    /c/Program\ Files/Microsoft/jdk-* \
    /c/Program\ Files/Zulu/zulu-* )"
  shopt -u nullglob
  if [[ -n "$newest" && ( -f "$newest/bin/javac.exe" || -f "$newest/bin/javac" ) ]]; then
    echo "$newest"
    return 0
  fi
  return 1
}

resolve_maven_home() {
  local p bin w mh
  if [[ -n "$MAVEN_ARG" ]]; then
    p="$(to_unix_path "$MAVEN_ARG")"
    [[ -d "$p/bin" ]] || p="$(cd "$p/.." && pwd)"
    [[ -f "$p/bin/mvn" || -f "$p/bin/mvn.cmd" ]] || die "--maven 不是 Maven 目录: $MAVEN_ARG"
    echo "$p"
    return 0
  fi
  if [[ -n "${MAVEN_HOME:-}" ]]; then
    p="$(to_unix_path "$MAVEN_HOME")"
    if [[ -f "$p/bin/mvn" || -f "$p/bin/mvn.cmd" ]]; then
      echo "$p"
      return 0
    fi
  fi
  if [[ -n "${M2_HOME:-}" ]]; then
    p="$(to_unix_path "$M2_HOME")"
    if [[ -f "$p/bin/mvn" || -f "$p/bin/mvn.cmd" ]]; then
      echo "$p"
      return 0
    fi
  fi
  mh="$(win_cmd_var MAVEN_HOME)"
  if [[ -n "$mh" ]]; then
    p="$(to_unix_path "$mh")"
    if [[ -f "$p/bin/mvn" || -f "$p/bin/mvn.cmd" ]]; then
      echo "$p"
      return 0
    fi
  fi
  mh="$(win_cmd_var M2_HOME)"
  if [[ -n "$mh" ]]; then
    p="$(to_unix_path "$mh")"
    if [[ -f "$p/bin/mvn" || -f "$p/bin/mvn.cmd" ]]; then
      echo "$p"
      return 0
    fi
  fi
  if command -v mvn >/dev/null 2>&1; then
    bin="$(command -v mvn)"
    home_of_bin "$bin"
    return 0
  fi
  if command -v mvn.cmd >/dev/null 2>&1; then
    home_of_bin "$(command -v mvn.cmd)"
    return 0
  fi
  if w="$(win_where mvn.cmd 2>/dev/null || true)"; then
    home_of_bin "$(to_unix_path "$w")"
    return 0
  fi
  if w="$(win_where mvn 2>/dev/null || true)"; then
    home_of_bin "$(to_unix_path "$w")"
    return 0
  fi

  local newest
  shopt -s nullglob
  newest="$(pick_newest_dir \
    /c/apache-maven-* \
    /d/apache-maven-* \
    /c/maven \
    /c/tools/maven \
    /c/Program\ Files/Apache/maven \
    /c/ProgramData/chocolatey/lib/maven/apache-maven-* \
    "$HOME"/scoop/apps/maven/current \
    "$(to_unix_path "${USERPROFILE:-}")"/apache-maven-* \
    /c/Program\ Files/JetBrains/IntelliJ\ IDEA*/plugins/maven/lib/maven3 \
    /c/Program\ Files/JetBrains/IntelliJ\ IDEA\ Community\ Edition*/plugins/maven/lib/maven3 )"
  shopt -u nullglob
  if [[ -n "$newest" && ( -f "$newest/bin/mvn" || -f "$newest/bin/mvn.cmd" ) ]]; then
    echo "$newest"
    return 0
  fi
  return 1
}

upsert_block() {
  local file="$1"
  local begin="$2"
  local end="$3"
  local body="$4"
  local tmp
  mkdir -p "$(dirname "$file")"
  [[ -f "$file" ]] || : > "$file"
  tmp="${file}.tmp.$$"
  awk -v b="$begin" -v e="$end" '
    $0 == b {skip=1; next}
    $0 == e {skip=0; next}
    !skip {print}
  ' "$file" > "$tmp"
  printf '%s\n%s\n%s\n' "$begin" "$body" "$end" >> "$tmp"
  mv "$tmp" "$file"
}

JAVA_HOME_U="$(resolve_java_home || true)"
MAVEN_HOME_U="$(resolve_maven_home || true)"

if [[ -z "$JAVA_HOME_U" ]]; then
  echo "---- 诊断 ----" >&2
  echo "Git Bash JAVA_HOME=${JAVA_HOME:-<空>}" >&2
  echo "Windows JAVA_HOME=$(win_cmd_var JAVA_HOME)" >&2
  echo "cmd where javac: $(win_where javac 2>/dev/null || echo '<没有>')" >&2
  die "找不到 JDK。把 IDEA 里的 SDK 路径传进来：
  bash scripts/setup-gitbash-env.sh --java \"C:\\\\Program Files\\\\Java\\\\jdk1.8.0_xxx\""
fi
if [[ -z "$MAVEN_HOME_U" ]]; then
  echo "---- 诊断 ----" >&2
  echo "JAVA_HOME=$JAVA_HOME_U" >&2
  echo "Windows MAVEN_HOME=$(win_cmd_var MAVEN_HOME)" >&2
  echo "cmd where mvn: $(win_where mvn 2>/dev/null || echo '<没有>')" >&2
  die "找不到 Maven。IDEA：Settings → Build → Maven → Maven home path，然后：
  bash scripts/setup-gitbash-env.sh --maven \"D:\\\\apache-maven-3.9.6\""
fi

BASHRC="${HOME}/.bashrc"
BASH_PROFILE="${HOME}/.bash_profile"

# 单引号包路径（可能含 Program Files）；PATH 每次前置即可，重复无害
ENV_BODY="export JAVA_HOME='${JAVA_HOME_U}'
export MAVEN_HOME='${MAVEN_HOME_U}'
export M2_HOME=\"\$MAVEN_HOME\"
export PATH=\"\$JAVA_HOME/bin:\$MAVEN_HOME/bin:\$PATH\""

upsert_block "$BASHRC" "# >>> deploy-kit-env >>>" "# <<< deploy-kit-env <<<" "$ENV_BODY"

PROFILE_BODY='if [ -f "$HOME/.bashrc" ]; then
  . "$HOME/.bashrc"
fi'
upsert_block "$BASH_PROFILE" "# >>> deploy-kit-env-source >>>" "# <<< deploy-kit-env-source <<<" "$PROFILE_BODY"

export JAVA_HOME="$JAVA_HOME_U"
export MAVEN_HOME="$MAVEN_HOME_U"
export M2_HOME="$MAVEN_HOME_U"
export PATH="$JAVA_HOME/bin:$MAVEN_HOME/bin:$PATH"
hash -r 2>/dev/null || true

echo "已写入 $BASHRC"
echo "  JAVA_HOME=$JAVA_HOME"
echo "  MAVEN_HOME=$MAVEN_HOME"
echo
if command -v java >/dev/null 2>&1; then
  java -version 2>&1 | head -1
else
  echo "当前窗口还没有 java（PATH 未刷新）"
fi
if command -v mvn >/dev/null 2>&1 || command -v mvn.cmd >/dev/null 2>&1; then
  (mvn -v 2>/dev/null || mvn.cmd -v 2>/dev/null) | head -1
else
  echo "当前窗口还没有 mvn（PATH 未刷新）"
fi
echo
echo "关掉 Git Bash 再开一次，然后执行："
echo "  java -version"
echo "  mvn -v"
echo "  bash scripts/release.sh"
