#!/usr/bin/env bash
# LumaFlow Linux 发行打包：.deb 与 .tar.gz 压缩包（独立脚本，不改动构建脚本）。
# 只打包显式列出的产物，绝不递归归档仓库或陈旧暂存目录。
# 用法: scripts/package-linux.sh [--no-build] [--out DIR] [--arch amd64|arm64]
#       scripts/package-linux.sh --help

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STUDIO="$ROOT/apps/studio"
OUT="$ROOT/target/distribution"
ARCH="$(dpkg --print-architecture 2>/dev/null || echo amd64)"
NO_BUILD=0
ONLY=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --no-build) NO_BUILD=1; shift ;;
    --out) OUT="${2:?--out 需要目录}"; shift 2 ;;
    --arch) ARCH="${2:?--arch 需要值}"; shift 2 ;;
    --deb) ONLY=deb; shift ;;
    --tar) ONLY=tar; shift ;;
    -h|--help)
      cat <<'EOF'
用法: scripts/package-linux.sh [选项]
  --no-build       跳过构建检查，使用已有产物
  --out DIR        输出目录（默认 target/distribution）
  --arch NAME      .deb 架构（默认 dpkg --print-architecture）
  --deb            只打 .deb
  --tar            只打 .tar.gz
  --help           显示本帮助
EOF
      exit 0 ;;
    *) echo "未知参数: $1" >&2; exit 2 ;;
  esac
done

# 版本：优先 Cargo.toml（workspace），回退 tauri.conf.json。
VERSION="$(sed -n 's/^version[[:space:]]*=[[:space:]]*"\([^"]*\)"/\1/p' "$ROOT/Cargo.toml" | head -n1)"
[ -n "$VERSION" ] || VERSION="$(sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$STUDIO/src-tauri/tauri.conf.json" | head -n1)"
[ -n "$VERSION" ] || { echo "无法确定版本号" >&2; exit 1; }
ARCHIVE_ARCH="$ARCH"
case "$ARCH" in amd64) ARCHIVE_ARCH="x86_64" ;; arm64|aarch64) ARCHIVE_ARCH="aarch64" ;; esac
PKG_NAME="LumaFlow-Studio-${VERSION}-linux-${ARCHIVE_ARCH}"

CLI_SRC="$ROOT/target/debug/lumaflow"
STUDIO_SRC="$ROOT/apps/studio/src-tauri/target/desktop/debug/lumaflow-studio"
ICON_SRC="$ROOT/apps/studio/src-tauri/icons/128x128.png"
DESKTOP_SRC="$ROOT/scripts/assets/lumaflow-studio.desktop"

bold="" green="" reset=""
if [ -t 1 ]; then bold=$'\033[1m'; green=$'\033[32m'; reset=$'\033[0m'; fi
info() { echo -e "${green}$*${reset}"; }
fail() { echo -e "${bold}打包失败: $*${reset}" >&2; exit 1; }

# 构建检查
if [ "$NO_BUILD" -eq 0 ] && { [ ! -f "$CLI_SRC" ] || [ ! -f "$STUDIO_SRC" ]; }; then
  echo "未找到产物，运行 ./Studio.sh build ..."
  "$ROOT/Studio.sh" build || fail "构建失败"
fi
[ -f "$CLI_SRC" ] || fail "缺少 $CLI_SRC"
[ -f "$STUDIO_SRC" ] || fail "缺少 $STUDIO_SRC"

# 生成 .desktop（若没有随仓库的模板则内联生成）
if [ ! -f "$DESKTOP_SRC" ]; then
  DESKTOP_SRC="$OUT/.desktop.tmp"
  mkdir -p "$OUT"
  {
    echo "[Desktop Entry]"; echo "Type=Application"; echo "Version=1.0"
    echo "Name=LumaFlow Studio"; echo "Comment=Parametric lightstick choreography editor"
    echo "Exec=/usr/bin/lumaflow-studio"; echo "Icon=lumaflow"
    echo "Terminal=false"; echo "Categories=AudioVideo;Graphics;"
    echo "StartupNotify=true"
  } > "$DESKTOP_SRC"
fi

OUT="$(cd "$(dirname "$OUT")" 2>/dev/null && pwd)/$(basename "$OUT")" || OUT="$ROOT/target/distribution"
mkdir -p "$OUT"
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT

pack_deb() {
  info "打包 .deb ($ARCH) ..."
  command -v dpkg-deb >/dev/null 2>&1 || fail "缺少 dpkg-deb（Debian/Ubuntu 的 dpkg 包）"
  local root="$STAGE/deb"
  mkdir -p "$root/DEBIAN" "$root/usr/bin" "$root/usr/share/applications" "$root/usr/share/icons/hicolor/128x128/apps"
  install -m 755 "$CLI_SRC" "$root/usr/bin/lumaflow"
  install -m 755 "$STUDIO_SRC" "$root/usr/bin/lumaflow-studio"
  [ -f "$ICON_SRC" ] && install -m 644 "$ICON_SRC" "$root/usr/share/icons/hicolor/128x128/apps/lumaflow.png"
  install -m 644 "$DESKTOP_SRC" "$root/usr/share/applications/lumaflow-studio.desktop"
  # 依赖按 Tauri v2 + serialport 声明；版本化的具体依赖由系统解析。
  cat > "$root/DEBIAN/control" <<EOF
Package: lumaflow-studio
Version: ${VERSION#v}
Section: graphics
Priority: optional
Architecture: ${ARCH}
Depends: libwebkit2gtk-4.1-0, libayatana-appindicator3-1, libudev1, libc6
Maintainer: Ltyridium <gongjingtong163@163.com>
Description: LumaFlow Studio - parametric lightstick choreography
 Compose and preview parameterized lightstick shows on a musical timeline.
 Includes the lumaflow CLI for validation, evaluation and AI collaboration.
Homepage: https://github.com/ltyridium/LumaFlow
EOF
  dpkg-deb --build --root-owner-group "$root" "$OUT/${PKG_NAME}.deb" || fail "dpkg-deb 失败"
  info "  → $OUT/${PKG_NAME}.deb"
}

pack_tar() {
  info "打包 .tar.gz ..."
  local root="$STAGE/tar/$PKG_NAME"
  mkdir -p "$root/bin" "$root/share/icons" "$root/share/applications"
  install -m 755 "$CLI_SRC" "$root/bin/lumaflow"
  install -m 755 "$STUDIO_SRC" "$root/bin/lumaflow-studio"
  [ -f "$ICON_SRC" ] && install -m 644 "$ICON_SRC" "$root/share/icons/lumaflow.png"
  install -m 644 "$DESKTOP_SRC" "$root/share/applications/lumaflow-studio.desktop"
  cat > "$root/README.txt" <<EOF
LumaFlow Studio $VERSION (linux-$ARCHIVE_ARCH)

便携包：把 bin/ 加入 PATH 后运行 lumaflow-studio，或直接用发行版安装器
（scripts/install.sh）交互式安装到 ~/ 或系统目录并创建菜单/快捷方式。
卸载：scripts/install.sh uninstall（按安装清单回滚）。

依赖：Tauri v2 需要 WebKit2GTK 4.1、AppIndicator3、libudev；
音频分析需要 ffmpeg/ffprobe。串口实机需将用户加入 dialout 组。
源码与许可：https://github.com/ltyridium/LumaFlow
EOF
  cp "$ROOT/LICENSE" "$root/LICENSE" 2>/dev/null || true
  tar -czf "$OUT/${PKG_NAME}.tar.gz" -C "$STAGE/tar" "$PKG_NAME" || fail "tar 失败"
  info "  → $OUT/${PKG_NAME}.tar.gz"
}

case "$ONLY" in
  deb) pack_deb ;;
  tar) pack_tar ;;
  *)   pack_deb; pack_tar ;;
esac

# 校验和：只对实际生成的包求和
SUMS="$OUT/SHA256SUMS-${VERSION}-${ARCHIVE_ARCH}.txt"
: > "$SUMS"
( cd "$OUT" && sha256sum "${PKG_NAME}.deb" >> "$SUMS" ) 2>/dev/null || true
( cd "$OUT" && [ -f "${PKG_NAME}.tar.gz" ] && sha256sum "${PKG_NAME}.tar.gz" >> "$SUMS" ) || true
info "校验和: $SUMS"
rm -f "$OUT/.desktop.tmp"

info "完成。输出目录: $OUT"
ls -lh "$OUT" | tail -n 8
