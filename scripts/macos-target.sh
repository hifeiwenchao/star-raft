# Shared by the native macOS build scripts.
STAR_RAFT_ARCH=${STAR_RAFT_ARCH:-$(uname -m)}
case "$STAR_RAFT_ARCH" in
  arm64|x86_64) ;;
  *) echo "不支持的 macOS 架构：$STAR_RAFT_ARCH" >&2; exit 2 ;;
esac
export STAR_RAFT_ARCH
mac_dist="$PROJECT_ROOT/dist"
if [[ "$STAR_RAFT_ARCH" == x86_64 ]]; then mac_dist="$mac_dist/x86_64"; fi
