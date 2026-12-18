#!/usr/bin/env bash
# LumaFlow Linux 交互式安装/卸载（独立脚本，不改动构建脚本）。
# 安全约定：
#   1. 任何取消（含逐项询问）都不写入系统；
#   2. 同名目标文件绝不静默覆盖，需明确确认；
#   3. 系统级安装也能写入卸载清单；
#   4. sudo 仅在用户明确同意后使用。
# 用法: scripts/install.sh [--no-build] | scripts/install.sh uninstall [--all] | --help

set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NO_BUILD=0
UNINSTALL_ALL=0
ACTION=install
while [ "$#" -gt 0 ]; do
  case "$1" in
    --no-build) NO_BUILD=1; shift ;;
    uninstall|-u) ACTION=uninstall; shift ;;
    --all) UNINSTALL_ALL=1; shift ;;
    -h|--help)
      cat <<'EOF'
用法: scripts/install.sh [命令] [选项]
  (无参数)          交互式安装
  uninstall, -u     按清单卸载（逐项确认）
    --all            卸载时不再逐项确认
  --no-build        跳过构建检查，直接安装已有产物
  --help            显示本帮助
EOF
      exit 0 ;;
    *) echo "未知参数: $1" >&2; exit 2 ;;
  esac
done

CLI_SRC="$ROOT/target/debug/lumaflow"
STUDIO_SRC="$ROOT/apps/studio/src-tauri/target/desktop/debug/lumaflow-studio"
ICON_SRC="$ROOT/apps/studio/src-tauri/icons/128x128.png"
# 用户级指针：始终指向本次安装的清单，便于普通用户找到系统级安装。
MANIFEST_POINTER="$HOME/.local/share/lumaflow/install-manifest"

bold="" green="" yellow="" red="" cyan="" reset=""
if [ -t 1 ]; then
  bold=$'\033[1m'; green=$'\033[32m'; yellow=$'\033[33m'
  red=$'\033[31m'; cyan=$'\033[36m'; reset=$'\033[0m'
fi
info() { echo -e "${cyan}$*${reset}"; }
ok()   { echo -e "${green}$*${reset}"; }
warn() { echo -e "${yellow}$*${reset}"; }
fail() { echo -e "${red}安装失败: $*${reset}" >&2; exit 1; }

ask_yn() { # question, default(y|n) -> 0=yes；Ctrl-D/空串用默认值
  local q="$1" d="${2:-n}" a
  printf '%s [%s]: ' "$q" "$d"
  IFS= read -r a || a=""
  [ -z "$a" ] && a="$d"
  case "$a" in [Yy]*) return 0 ;; *) return 1 ;; esac
}
ask_text() {
  local q="$1" d="${2:-}" a
  if [ -n "$d" ]; then printf '%s [%s]: ' "$q" "$d"; else printf '%s: ' "$q"; fi
  IFS= read -r a || a=""
  REPLY="${a:-$d}"
}
expand_path() {
  local p="$1"
  p="${p/#\~/$HOME}"
  case "$p" in /*) ;; *) p="$PWD/$p" ;; esac
  printf '%s' "$p"
}
path_has() { case ":${PATH:-}:" in *":$1:"*) return 0 ;; *) return 1 ;; esac; }

# 提权工具函数：所有写操作都经显式 USE_SUDO 判断，绝不隐式 sudo。
as_root()  { if [ "$USE_SUDO" = 1 ]; then sudo "$@"; else "$@"; fi; }
write_file() { local dst="$1"; if [ "$USE_SUDO" = 1 ]; then sudo tee "$dst" >/dev/null; else tee "$dst" >/dev/null; fi; }
install_bin() { local src="$1" dst="$2"; as_root install -m 755 "$src" "$dst"; }
make_dir() { as_root mkdir -p "$1"; }
rm_path() { local p="$1"; if [ -L "$p" ] || [ -f "$p" ]; then as_root rm -f "$p"; fi; }
rm_dir_empty() { local d="$1"; [ -d "$d" ] || return 0; [ -z "$(ls -A "$d" 2>/dev/null)" ] && as_root rmdir "$d" 2>/dev/null && ok "已清理空目录 $d"; return 0; }

# 若目标已存在且内容不同，先询问；用户拒绝则跳过该文件（绝不静默覆盖）。
install_checked() { # src dst label -> 0=已安装/跳过, 非0=失败
  local src="$1" dst="$2" label="$3"
  if [ -e "$dst" ] || [ -L "$dst" ]; then
    if [ -f "$dst" ] && [ ! -L "$dst" ] && cmp -s "$src" "$dst"; then
      ok "$label 已是最新，跳过: $dst"; return 0
    fi
    warn "目标已存在: $dst"
    ask_yn "覆盖 $label？" n || { ok "跳过 $label（保留原文件）"; return 0; }
  fi
  install_bin "$src" "$dst" || return 1
  ok "已安装 $label → $dst"
}

# ---- 卸载 -----------------------------------------------------------------
find_manifest() { # 回显清单路径；优先指针，其次默认位置
  if [ -f "$MANIFEST_POINTER" ]; then
    local p
    p="$(sed -n 's/^MANIFEST=//p' "$MANIFEST_POINTER" | head -n1)"
    [ -n "$p" ] && [ -f "$p" ] && { printf '%s' "$p"; return 0; }
  fi
  [ -f "$HOME/.local/share/lumaflow/install-manifest" ] && { printf '%s' "$HOME/.local/share/lumaflow/install-manifest"; return 0; }
  return 1
}

do_uninstall() {
  local manifest
  manifest="$(find_manifest)" || fail "未找到安装清单，无法自动回滚"
  info "读取安装清单: $manifest"
  local key value rc="" line="" tmp="" sudo_flag=0
  local files=() dirs=()
  while IFS='=' read -r key value; do
    case "$key" in
      BIN|DESKTOP|SHORTCUT|ICON) [ -n "$value" ] && files+=("$value") ;;
      DIR) [ -n "$value" ] && dirs+=("$value") ;;
      RC) rc="$value" ;;
      PATHLINE) line="$value" ;;
      SUDO) sudo_flag="$value" ;;
    esac
  done < "$manifest"
  USE_SUDO="$sudo_flag"
  if [ "$USE_SUDO" = 1 ] && [ "${EUID:-$(id -u)}" -ne 0 ]; then
    command -v sudo >/dev/null 2>&1 || fail "该安装需要 sudo 回滚，但未找到 sudo"
    info "验证 sudo 权限..."; sudo -v || fail "sudo 验证失败"
  fi

  echo "清单: ${#files[@]} 个文件、${#dirs[@]} 个目录，shell 配置: ${rc:-无}"
  if [ "$UNINSTALL_ALL" -eq 0 ]; then
    ask_yn "确认按清单卸载全部组件？" n || { echo "已取消，未做任何改动"; exit 0; }
  fi

  local f d
  for f in "${files[@]}"; do
    if [ -L "$f" ] || [ -f "$f" ]; then
      rm_path "$f" && ok "已删除 $f" || warn "未能删除 $f"
    else
      warn "跳过（不存在）: $f"
    fi
  done
  if [ -n "$rc" ] && [ -n "$line" ] && [ -f "$rc" ]; then
    tmp="$(mktemp)"
    grep -F -v -- "$line" "$rc" > "$tmp" || true
    if cmp -s "$tmp" "$rc"; then
      rm -f "$tmp"; warn "PATH 行不在 $rc 中（可能已手动移除）"
    else
      as_root cp -p "$rc" "$rc.lumaflow.bak" 2>/dev/null || true
      as_root tee "$rc" >/dev/null < "$tmp" && rm -f "$tmp"
      ok "已移除 $rc 中的 PATH 配置（备份 $rc.lumaflow.bak）"
    fi
  fi
  for d in "${dirs[@]}"; do rm_dir_empty "$d"; done
  as_root rm -f "$manifest"
  [ "$manifest" != "$MANIFEST_POINTER" ] && rm -f "$MANIFEST_POINTER"
  ok "卸载完成。如需刷新菜单: update-desktop-database"
}

# ---- 安装 -----------------------------------------------------------------
echo -e "${bold}LumaFlow Linux 交互安装器${reset}"
if [ "$ACTION" = uninstall ]; then do_uninstall; exit 0; fi

# 1) 产物检查（取消则不构建、不写入）
if [ "$NO_BUILD" -eq 0 ] && { [ ! -f "$CLI_SRC" ] || [ ! -f "$STUDIO_SRC" ]; }; then
  warn "未找到构建产物。"
  ask_yn "现在运行 ./Studio.sh build？" y || fail "缺少产物；可先构建或用 --no-build"
  "$ROOT/Studio.sh" build || fail "构建失败"
fi

# 2) 安装位置
echo; info "① 安装位置（二进制目录）"
echo "  1) ~/.local/bin              用户级（推荐）"
echo "  2) /usr/local/bin            系统全局"
echo "  3) ~/.local/opt/lumaflow/bin 用户级独立目录"
echo "  4) /opt/lumaflow/bin         系统级独立目录"
echo "  5) 手动输入"
ask_text "请选择 [1-5]" 1
case "$REPLY" in
  1) BIN_DIR="$HOME/.local/bin"; DATA_DIR="$HOME/.local/share/lumaflow" ;;
  2) BIN_DIR="/usr/local/bin"; DATA_DIR="/usr/local/share/lumaflow" ;;
  3) BIN_DIR="$HOME/.local/opt/lumaflow/bin"; DATA_DIR="$HOME/.local/opt/lumaflow/share" ;;
  4) BIN_DIR="/opt/lumaflow/bin"; DATA_DIR="/opt/lumaflow/share" ;;
  5) ask_text "二进制目录（绝对路径）" ""; [ -n "$REPLY" ] || fail "路径不能为空"
     BIN_DIR="$(expand_path "$REPLY")"
     ask_text "数据/图标目录" "$(dirname "$BIN_DIR")/share/lumaflow"
     DATA_DIR="$(expand_path "$REPLY")" ;;
  *) fail "无效选择" ;;
esac
ICON_DST="$DATA_DIR/icons/lumaflow.png"
DESKTOP_DST="" SHORTCUT_DST=""

# 3) sudo 判断（需用户明确同意）
USE_SUDO=0
if [ -d "$BIN_DIR" ] && [ -w "$BIN_DIR" ]; then
  :
elif [ -e "$BIN_DIR" ]; then
  warn "目录不可写: $BIN_DIR"
  ask_yn "使用 sudo 写入？" n && USE_SUDO=1 || fail "无写入权限，请更换位置"
elif [ -d "$(dirname "$BIN_DIR")" ] && [ -w "$(dirname "$BIN_DIR")" ]; then
  :
else
  warn "需要创建目录: $BIN_DIR"
  ask_yn "使用 sudo 创建并写入？" n && USE_SUDO=1 || fail "无写入权限，请更换位置"
fi
if [ "$USE_SUDO" = 1 ]; then
  command -v sudo >/dev/null 2>&1 || fail "未找到 sudo"
  sudo -v || fail "sudo 验证失败"
fi

# 4) 可选组件
echo; info "② 可选组件"
if ask_yn "创建桌面菜单项？" y; then
  if [ "$USE_SUDO" = 1 ]; then APPS_DIR="/usr/share/applications"; else APPS_DIR="$HOME/.local/share/applications"; fi
  DESKTOP_DST="$APPS_DIR/lumaflow-studio.desktop"
fi
if ask_yn "创建桌面快捷方式？" n; then
  DESK="$(xdg-user-dir DESKTOP 2>/dev/null || echo "$HOME/Desktop")"
  if [ -d "$DESK" ]; then SHORTCUT_DST="$DESK/lumaflow-studio.desktop"; else warn "桌面目录不存在，跳过快捷方式"; fi
fi
ADD_PATH=0
if path_has "$BIN_DIR"; then
  ok "$BIN_DIR 已在 PATH"
else
  ask_yn "把 $BIN_DIR 加入 PATH（当前用户 shell 配置）？" y && ADD_PATH=1
fi

# 5) 计划 + 最终确认（此前零写入）
echo; echo -e "${bold}安装计划${reset}"
echo "  二进制 : $BIN_DIR/{lumaflow,lumaflow-studio}"
echo "  数据   : $DATA_DIR"
echo "  菜单   : ${DESKTOP_DST:-不创建}"
echo "  快捷   : ${SHORTCUT_DST:-不创建}"
echo "  PATH   : $([ "$ADD_PATH" -eq 1 ] && echo 是 || echo 否)"
echo "  sudo   : $([ "$USE_SUDO" -eq 1 ] && echo 是 || echo 否)"
echo "  清单   : $DATA_DIR/lumaflow-manifest"
echo
ask_yn "确认安装？" y || { echo "已取消，未做任何改动"; exit 0; }

# 6) 执行（同名文件逐一确认，不静默覆盖）
MANIFEST="$DATA_DIR/lumaflow-manifest"
make_dir "$BIN_DIR" || fail "无法创建 $BIN_DIR"
make_dir "$DATA_DIR/icons" || fail "无法创建 $DATA_DIR/icons"
install_checked "$CLI_SRC" "$BIN_DIR/lumaflow" "CLI" || fail "安装 CLI 失败"
install_checked "$STUDIO_SRC" "$BIN_DIR/lumaflow-studio" "Studio" || fail "安装 Studio 失败"
if [ -f "$ICON_SRC" ]; then
  install_checked "$ICON_SRC" "$ICON_DST" "图标" || fail "安装图标失败"
else
  warn "未找到图标，菜单可能无图标"
fi

if [ -n "$DESKTOP_DST" ]; then
  make_dir "$(dirname "$DESKTOP_DST")" || fail "无法创建菜单目录"
  write_desktop=1
  if [ -e "$DESKTOP_DST" ]; then
    warn "菜单项已存在: $DESKTOP_DST"
    if ask_yn "覆盖菜单项？" n; then
      : # 用户确认覆盖
    else
      ok "跳过菜单项（保留原文件）"
      write_desktop=0
    fi
  fi
  if [ "$write_desktop" -eq 1 ]; then
    {
      echo "[Desktop Entry]"; echo "Type=Application"; echo "Version=1.0"
      echo "Name=LumaFlow Studio"; echo "Comment=Parametric lightstick choreography editor"
      echo "Exec=$BIN_DIR/lumaflow-studio"; echo "Icon=$ICON_DST"
      echo "Terminal=false"; echo "Categories=AudioVideo;Graphics;"
      echo "StartupNotify=true"
    } | write_file "$DESKTOP_DST" || fail "创建菜单失败"
    as_root chmod 644 "$DESKTOP_DST"
    ok "已创建菜单项: $DESKTOP_DST"
  else
    DESKTOP_DST="" # 被跳过的项不写入清单，卸载时不会删用户原文件
  fi
fi

if [ -n "$SHORTCUT_DST" ]; then
  if [ -e "$SHORTCUT_DST" ] || [ -L "$SHORTCUT_DST" ]; then
    warn "快捷方式已存在: $SHORTCUT_DST"
    ask_yn "覆盖快捷方式？" n || SHORTCUT_DST=""
  fi
  if [ -n "$SHORTCUT_DST" ]; then
    link_target="$DESKTOP_DST"
    [ -n "$link_target" ] || link_target="$DATA_DIR/lumaflow-studio.desktop"
    ln -sfn "$link_target" "$SHORTCUT_DST" || fail "创建快捷方式失败"
    ok "已创建快捷方式: $SHORTCUT_DST"
  fi
fi

RC="" PATHLINE=""
if [ "$ADD_PATH" -eq 1 ]; then
  case "${SHELL:-}" in
    */zsh*) RC="$HOME/.zshrc" ;;
    */fish*) RC="$HOME/.config/fish/config.fish" ;;
    *) RC="$HOME/.bashrc" ;;
  esac
  [ -f "$RC" ] || { mkdir -p "$(dirname "$RC")"; touch "$RC"; }
  if grep -F -q -- "$BIN_DIR" "$RC"; then
    warn "$RC 已含该目录，跳过"
    RC=""
  else
    if [[ "$RC" == *fish* ]]; then PATHLINE="set -gx PATH \"$BIN_DIR\" \$PATH"
    else PATHLINE="export PATH=\"$BIN_DIR:\$PATH\""; fi
    cp -p "$RC" "$RC.lumaflow.bak" 2>/dev/null || true
    printf '\n# Added by LumaFlow installer\n%s\n' "$PATHLINE" >> "$RC" || fail "写入 PATH 失败"
    ok "已写入 PATH 到 $RC（备份 $RC.lumaflow.bak）"
    warn "新开终端或 source $RC 后生效"
  fi
fi

# 7) 清单写到安装目录（系统级也能写），并在用户级留指针
{
  echo "# LumaFlow install manifest"
  echo "SUDO=$USE_SUDO"
  echo "BIN=$BIN_DIR/lumaflow"
  echo "BIN=$BIN_DIR/lumaflow-studio"
  [ -f "$ICON_DST" ] && echo "ICON=$ICON_DST"
  [ -n "$DESKTOP_DST" ] && echo "DESKTOP=$DESKTOP_DST"
  [ -n "$SHORTCUT_DST" ] && echo "SHORTCUT=$SHORTCUT_DST"
  [ -n "$RC" ] && { echo "RC=$RC"; echo "PATHLINE=$PATHLINE"; }
  echo "DIR=$(dirname "$ICON_DST")"; echo "DIR=$DATA_DIR"; echo "DIR=$BIN_DIR"
} | write_file "$MANIFEST" || fail "写入清单失败"
mkdir -p "$(dirname "$MANIFEST_POINTER")"
printf 'MANIFEST=%s\n' "$MANIFEST" > "$MANIFEST_POINTER" || fail "写入清单指针失败"
ok "安装清单: $MANIFEST"

echo; ok "安装完成！"
echo "  lumaflow --version       # 验证 CLI"
echo "  卸载: scripts/install.sh uninstall"
