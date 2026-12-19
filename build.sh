#!/usr/bin/env bash
# 在上游 komari-agent 源码目录里运行，编出路由器用的两个文件
#
# 需要的环境变量
#   TAG                 上游版本号，写进程序，面板显示的就是它
#   GITHUB_REPOSITORY   本仓库（owner/name），写进程序作为自更新的来源
#   OUT_DIR             成品放哪
#   SELF_UPDATE_ASSETS  'true' 时多放 komari-agent-linux-arm / komari-agent-linux-mipsle 两个副本
#
# 版本号写到哪个变量里，是从上游自己的发版脚本里读出来的，
# 上游以后要是把这个变量改名或挪了位置，这里会跟着走；读不出来就用 DEFAULT_VERSION_VAR
set -euo pipefail

: "${TAG:?}" "${GITHUB_REPOSITORY:?}" "${OUT_DIR:?}"
SELF_UPDATE_ASSETS="${SELF_UPDATE_ASSETS:-false}"
DEFAULT_VERSION_VAR="github.com/komari-monitor/komari-agent/update.CurrentVersion"

# 1. 从上游的发版脚本里找 -X <包路径>.<变量>=<版本>
#    只接受字母、数字和 . / _ - 组成的路径，别的一律不认
found=""
for recipe in .github/workflows/release.yml build_all.sh; do
  [ -f "$recipe" ] || continue
  found=$(grep -oE -- '-X[[:space:]]+[A-Za-z0-9_./-]+=\$\{?VERSION\}?' "$recipe" \
    | sed -E 's/^-X[[:space:]]+//; s/=.*$//' | sort -u || true)
  [ -n "$found" ] && break
done
if [ "$(printf '%s\n' "$found" | grep -c .)" = "1" ] \
  && printf '%s' "$found" | grep -Eq '^[A-Za-z0-9_./-]+\.[A-Za-z_][A-Za-z0-9_]*$'; then
  VERSION_VAR="$found"
  echo "Version variable taken from upstream's ${recipe}: ${VERSION_VAR}"
else
  VERSION_VAR="$DEFAULT_VERSION_VAR"
  echo "::warning::Could not read the version variable from upstream's release recipe, using ${VERSION_VAR}"
fi
PKG="${VERSION_VAR%.*}"
VAR="${VERSION_VAR##*.}"

# 2. 找到这个包在源码里的目录和包名
if [ "$PKG" = "main" ]; then
  PKG_PATTERN="."
else
  PKG_PATTERN="$PKG"
fi
PKG_INFO=$(go list -f '{{.Dir}}|{{.Name}}' "$PKG_PATTERN")
PKG_DIR="${PKG_INFO%|*}"
PKG_NAME="${PKG_INFO##*|}"

# 3. 自更新的来源是同一个包里的 Repo 变量，必须指向本仓库：
#    上游的 arm 包是按 ARMv7 编的，ARMv5 设备装上就起不来
if ! grep -Eqs '^[[:space:]]*(var[[:space:]]+)?Repo[[:space:]]+string' "$PKG_DIR"/*.go; then
  echo "::error::${PKG} no longer declares Repo; the self-update source cannot be pointed at ${GITHUB_REPOSITORY}. build.sh needs a fix before new versions are published"
  exit 1
fi

LDFLAGS="-s -w -buildid= -X ${PKG}.${VAR}=${TAG} -X ${PKG}.Repo=${GITHUB_REPOSITORY}"
echo "ldflags: ${LDFLAGS}"

# 4. 用同一套参数跑一个小测试，确认两个值真的写进去了
TEST_FILE="${PKG_DIR}/zz_injected_version_test.go"
cat > "$TEST_FILE" <<GOEOF
package ${PKG_NAME}

import (
    "os"
    "testing"
)

func TestZZInjectedVersion(t *testing.T) {
    if want := os.Getenv("WANT_VERSION"); ${VAR} != want {
        t.Fatalf("${VAR} = %q, want %q", ${VAR}, want)
    }
    if want := os.Getenv("WANT_REPO"); Repo != want {
        t.Fatalf("Repo = %q, want %q", Repo, want)
    }
}
GOEOF
trap 'rm -f "$TEST_FILE"' EXIT
WANT_VERSION="$TAG" WANT_REPO="$GITHUB_REPOSITORY" \
  go test -count=1 -ldflags="$LDFLAGS" -run '^TestZZInjectedVersion$' "$PKG_PATTERN"
rm -f "$TEST_FILE"

# 5. 编译
mkdir -p "$OUT_DIR"
CGO_ENABLED=0 GOOS=linux GOARCH=arm GOARM=5 \
  go build -trimpath -ldflags="$LDFLAGS" -o "$OUT_DIR/komari-agent-linux-armv5" .
CGO_ENABLED=0 GOOS=linux GOARCH=mipsle GOMIPS=softfloat \
  go build -trimpath -ldflags="$LDFLAGS" -o "$OUT_DIR/komari-agent-linux-mipsle-softfloat" .

# 成品里也要能找到写进去的仓库名
for f in "$OUT_DIR"/komari-agent-linux-armv5 "$OUT_DIR"/komari-agent-linux-mipsle-softfloat; do
  if ! grep -aFq "$GITHUB_REPOSITORY" "$f"; then
    echo "::error::$f does not contain the injected values"
    exit 1
  fi
done

if [ "$SELF_UPDATE_ASSETS" = "true" ]; then
  cp "$OUT_DIR/komari-agent-linux-armv5" "$OUT_DIR/komari-agent-linux-arm"
  cp "$OUT_DIR/komari-agent-linux-mipsle-softfloat" "$OUT_DIR/komari-agent-linux-mipsle"
fi

ls -l "$OUT_DIR"
(cd "$OUT_DIR" && sha256sum -- *)
