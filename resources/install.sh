#!/usr/bin/env bash
# Install the Linux preview from this source tree for the current user.
set -euo pipefail

die() { printf '错误：%s\n' "$*" >&2; exit 1; }
usage() {
    cat <<'HELP'
用法：bash resources/install.sh [--desktop auto|generic|kde|tokamak] [--dry-run]
      bash resources/install.sh --uninstall [--dry-run]
  -u, --uninstall   卸载当前用户的 emcl 和本脚本创建的桌面启动器
  --desktop-entry   添加桌面启动器（交互时默认是）
  --no-desktop-entry 只安装 emcl，不改动已有桌面启动器
  auto      检测桌面并询问是否采用推荐配置（默认）
  generic   通用 OpenGL，适合 GNOME、Xfce、X11、WSLg 等环境
  kde       启用 KDE Plasma Wayland 的 KWin 模糊与对比度协议
  tokamak   实验桌面专用，要求该桌面的私有协议 XML
  --dry-run 只显示安装或卸载计划，不执行变更
HELP
}
confirm() {
    local reply
    while true; do
        printf '%s %s ' "$1" "$2" >&2
        IFS= read -r reply || die '未收到回答，已取消。可用 --desktop 指定模式。'
        case ${reply,,} in
            y|yes|是) return 0 ;;
            n|no|否) return 1 ;;
            '') [[ $2 == '[Y/n]' ]]; return ;;
            *) printf '请输入 y 或 n。\n' >&2 ;;
        esac
    done
}

mode=auto
entry=ask
uninstall=false
dry_run=false
while (( $# )); do
    case $1 in
        --desktop) (( $# >= 2 )) || die '--desktop 缺少参数'; mode=$2; shift ;;
        --desktop=*) mode=${1#*=} ;;
        --desktop-entry) entry=true ;;
        --no-desktop-entry) entry=false ;;
        -u|--uninstall) uninstall=true ;;
        --dry-run) dry_run=true ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; die "不认识的参数 $1" ;;
    esac
    shift
done
case $mode in auto|generic|kde|tokamak) ;; *) die "不支持的桌面模式 $mode" ;; esac
[[ $(uname -s) == Linux ]] || die '此脚本仅适用于 Linux。'
[[ ${HOME:-} == /* ]] || die 'HOME 必须是绝对路径。'
bin="$HOME/.local/bin/emcl"
data=${XDG_DATA_HOME:-$HOME/.local/share}
[[ $data == /* ]] || data="$HOME/.local/share"
desktop_file="$data/applications/ezminecraftlauncher.desktop"
icon="$data/icons/hicolor/scalable/apps/ezminecraftlauncher.svg"
record="$data/ezminecraftlauncher/install-linux.sha256"

# The record contains hashes only. Paths always come from the current user's
# fixed install locations, never from the contents of the record.
digest() {
    local sum
    sum=$(sha256sum < "$1") || return 1
    printf '%s' "${sum%% *}"
}
paths=("$bin" "$desktop_file" "$icon")
hashes=(- - -)
if [[ -L $record ]]; then die "安装记录不能是符号链接 $record"; fi
if [[ -f $record ]]; then
    read -r -a hashes < "$record" || die '安装记录不可读。'
    (( ${#hashes[@]} == 3 )) || die '安装记录不完整。'
    for checksum in "${hashes[@]}"; do
        [[ $checksum == - || $checksum =~ ^[a-f0-9]{64}$ ]] || die '安装记录格式错误。'
    done
fi
owned_file() {
    local path=${paths[$1]}
    [[ -f $path && ! -L $path && ${hashes[$1]} != - && $(digest "$path") == "${hashes[$1]}" ]]
}
if $uninstall; then
    if [[ ! -f $record ]]; then printf '当前用户没有 emcl 安装记录，无需卸载。\n'; exit 0; fi
    for i in "${!paths[@]}"; do
        path=${paths[$i]}
        [[ ${hashes[$i]} != - && ( -e $path || -L $path ) ]] || continue
        if owned_file "$i"; then
            printf '移除 %s\n' "$path"
            if ! $dry_run; then rm -- "$path"; fi
        else
            printf '保留已变更的文件 %s\n' "$path"
        fi
    done
    if ! $dry_run; then rm -- "$record"; printf 'emcl 卸载完成。\n'; fi
    exit 0
fi

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
cd -- "$root"
[[ -f build.zig && -f src/ui/examples/plasma.zig && -f resources/icon.svg ]] ||
    die '请在完整的 EzMinecraftLauncher 源码目录中运行 resources/install.sh。'
protocol_dir=${KWIN_PROTOCOLS_DIR:-/usr/share/plasma-wayland-protocols}
surface=${TOKAMAK_PROTOCOL:-/opt/tokamak/share/plasma-wayland-protocols/org-kde-plasma-surface-effects-v1.xml}

desktop=${XDG_CURRENT_DESKTOP:-${XDG_SESSION_DESKTOP:-${DESKTOP_SESSION:-}}}
if [[ -z $desktop ]]; then
    if [[ ${KDE_FULL_SESSION:-} == true || -n ${KDE_SESSION_VERSION:-} ]]; then desktop=KDE
    elif [[ -n ${GNOME_DESKTOP_SESSION_ID:-} ]]; then desktop=GNOME
    elif [[ -n ${WSL_DISTRO_NAME:-} || -d /mnt/wslg ]]; then desktop=WSLg
    else desktop=未知桌面
    fi
fi
session=${XDG_SESSION_TYPE:-}
if [[ -z $session ]]; then
    if [[ -n ${WAYLAND_DISPLAY:-} ]]; then session=wayland
    elif [[ -n ${DISPLAY:-} ]]; then session=x11
    else session=未知会话
    fi
fi
recommended=generic
if [[ ${session,,} == wayland ]]; then
    case ${desktop,,} in
        *tokamak*) recommended=kde; [[ ! -r $surface ]] || recommended=tokamak ;;
        *kde*|*plasma*) recommended=kde ;;
    esac
    if [[ $recommended == kde && -r $surface ]]; then
        case ${XDG_SESSION_DESKTOP:-}:${DESKTOP_SESSION:-} in
            *[Tt]okamak*) recommended=tokamak ;;
        esac
    fi
fi

printf 'EzMinecraftLauncher · Linux 七页交互预览（模拟数据）\n'
printf '桌面 %s，显示会话 %s。仅配置应用的桌面集成，不更换系统桌面。\n' "$desktop" "$session"
if [[ $mode == auto ]]; then
    case $recommended in
        generic) description='通用 OpenGL（窗口内绘制）' ;;
        kde) description='KDE Plasma（启用 KWin Wayland 集成）' ;;
        tokamak) description='Tokamak 实验桌面（启用私有 Wayland 协议）' ;;
    esac
    mode=$recommended
    if ! $dry_run && ! confirm "是否采用检测到的桌面配置 $description？" '[Y/n]'; then
        printf '请选择 1) 通用 OpenGL  2) KDE Plasma  3) Tokamak 实验桌面  0) 取消\n' >&2
        IFS= read -r choice || die '已取消。'
        case $choice in
            1|generic) mode=generic ;;
            2|kde) mode=kde ;;
            3|tokamak) mode=tokamak ;;
            0|q|'') printf '已取消。\n'; exit 0 ;;
            *) die '无效选项，未安装。' ;;
        esac
    fi
fi
flags=(linux-gl -Dlinux-gl=true -Doptimize=small)
if [[ $mode == generic ]]; then
    flags+=(-Dkwin=false)
else
    [[ $protocol_dir == /* ]] || die 'KWIN_PROTOCOLS_DIR 必须是绝对路径。'
    flags+=(-Dkwin=true "-Dkwin-protocols=$protocol_dir")
    if [[ $mode == tokamak ]]; then
        [[ $surface == /* && -f $surface && -r $surface ]] ||
            die '缺少 Tokamak 私有协议 XML。请指定 TOKAMAK_PROTOCOL 或选择 kde。'
        flags+=("-Dtokamak-protocol=$surface")
    fi
fi
if [[ $entry == ask ]]; then
    if $dry_run || confirm '是否添加桌面启动器到应用菜单？' '[Y/n]'; then entry=true; else entry=false; fi
fi
printf '模式 %s\n程序 %s\n' "$mode" "$bin"
targets=(0)
if $entry; then
    targets+=(1 2)
    printf '桌面启动器 %s\n图标 %s\n' "$desktop_file" "$icon"
fi
for i in "${targets[@]}"; do
    path=${paths[$i]}
    if [[ -e $path || -L $path ]] && ! owned_file "$i"; then
        die "已有同名文件或文件已被修改，请先另行保留 $path"
    fi
done

# Match the minimum release in the source tree, including its patch version.
minimum=$(sed -n 's/.*\.minimum_zig_version = "\([0-9.]*\)".*/\1/p' build.zig.zon)
[[ $minimum =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die '无法读取 Zig 最低版本。'
version=$(zig version 2>/dev/null || true)
need_zig=true
if [[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] &&
    [[ $(printf '%s\n' "$minimum" "$version" | sort -V | head -n 1) == "$minimum" ]]; then
    need_zig=false
fi

# GLFW opens several display libraries dynamically, outside pkg-config.
have_libraries() {
    local library dir found
    local -a paths
    IFS=: read -ra paths <<< "${LD_LIBRARY_PATH:-}"
    for library in "$@"; do
        found=false
        for dir in "${paths[@]}"; do
            if [[ -n $dir && -r $dir/$library ]]; then found=true; break; fi
        done
        if ! $found && [[ $loader_cache != *" $library "* ]]; then return 1; fi
    done
}
detect_missing() {
    missing=()
    local loader_cache
    loader_cache=$(/sbin/ldconfig -p 2>/dev/null | tr '\t' ' ' || true)
    if ! command -v pkg-config >/dev/null || ! pkg-config --exists 'glfw3 >= 3.3' gl fontconfig freetype2 harfbuzz; then
        missing+=(build)
    fi
    if ! command -v fc-list >/dev/null || [[ -z $(fc-list ':lang=zh-cn' family 2>/dev/null) ]]; then
        missing+=(fonts)
    fi
    if [[ $mode != generic ]] && { ! command -v wayland-scanner >/dev/null ||
        ! pkg-config --exists wayland-client 'glfw3 >= 3.4' 2>/dev/null ||
        [[ ! -r $protocol_dir/blur.xml || ! -r $protocol_dir/contrast.xml ]]; }; then
        missing+=(kwin)
    fi
    if [[ ${session,,} == wayland || $mode != generic || -n ${WAYLAND_DISPLAY:-} ]]; then
        have_libraries libwayland-client.so.0 libwayland-cursor.so.0 libwayland-egl.so.1 libxkbcommon.so.0 libEGL.so.1 || missing+=(wayland)
    fi
    if [[ ${session,,} != wayland || -n ${DISPLAY:-} ]]; then
        have_libraries libX11.so.6 libXi.so.6 libXcursor.so.1 libXfixes.so.3 libXinerama.so.1 libXrandr.so.2 libXrender.so.1 || missing+=(x11)
    fi
    if $need_zig; then
        command -v python3 >/dev/null || missing+=(python)
        command -v xz >/dev/null || missing+=(xz)
    fi
}

install_packages() {
    local group
    local -a build fonts kwin wayland x11 python xz
    local -a command packages=() elevate=()
    if command -v zypper >/dev/null; then
        command=(zypper install)
        build=(pkgconf-pkg-config glfw-devel Mesa-libGL-devel fontconfig-devel freetype2-devel harfbuzz-devel)
        fonts=(fontconfig google-noto-sans-sc-fonts)
        kwin=(glfw-devel wayland-devel plasma-wayland-protocols)
        wayland=(libwayland-client0 libwayland-cursor0 libwayland-egl1 libxkbcommon0 Mesa-libEGL1)
        x11=(libX11-6 libXi6 libXcursor1 libXfixes3 libXinerama1 libXrandr2 libXrender1)
        python=(python3); xz=(xz)
    elif command -v apt-get >/dev/null; then
        command=(apt-get install)
        build=(pkg-config libglfw3-dev libgl-dev libfontconfig-dev libfreetype-dev libharfbuzz-dev)
        fonts=(fontconfig fonts-noto-cjk)
        kwin=(libglfw3-dev libwayland-dev libwayland-bin plasma-wayland-protocols)
        wayland=(libwayland-client0 libwayland-cursor0 libwayland-egl1 libxkbcommon0 libegl1)
        x11=(libx11-6 libxi6 libxcursor1 libxfixes3 libxinerama1 libxrandr2 libxrender1)
        python=(python3); xz=(xz-utils)
    elif command -v dnf >/dev/null; then
        command=(dnf install)
        build=(pkgconf-pkg-config glfw-devel libglvnd-devel fontconfig-devel freetype-devel harfbuzz-devel)
        fonts=(fontconfig google-noto-sans-cjk-vf-fonts)
        kwin=(glfw-devel wayland-devel /usr/bin/wayland-scanner /usr/share/plasma-wayland-protocols/blur.xml)
        wayland=(libwayland-client libwayland-cursor libwayland-egl libxkbcommon libglvnd-egl)
        x11=(libX11 libXi libXcursor libXfixes libXinerama libXrandr libXrender)
        python=(python3); xz=(xz)
    elif command -v pacman >/dev/null; then
        command=(pacman -S --needed)
        build=(pkgconf glfw libglvnd fontconfig freetype2 harfbuzz)
        fonts=(fontconfig noto-fonts-cjk)
        kwin=(glfw wayland plasma-wayland-protocols)
        wayland=(wayland libxkbcommon libglvnd)
        x11=(libx11 libxi libxcursor libxfixes libxinerama libxrandr libxrender)
        python=(python); xz=(xz)
    else
        die "缺少 ${missing[*]}。请按 docs/linux/root.md 安装依赖后重试。"
    fi
    for group in "${missing[@]}"; do
        local -n names=$group
        packages+=("${names[@]}")
    done
    if (( EUID != 0 )); then elevate=(sudo); fi
    printf '补装依赖需要执行以下命令\n'
    printf ' %q' "${elevate[@]}" "${command[@]}" "${packages[@]}"
    printf '\n'
    if $dry_run; then return; fi
    confirm '允许通过系统包管理器安装这些依赖吗？' '[y/N]' || die '已取消依赖安装。'
    if (( EUID != 0 )); then command -v sudo >/dev/null || die '请由管理员执行上面的依赖安装命令。'; fi
    "${elevate[@]}" "${command[@]}" "${packages[@]}"
    detect_missing
    (( ${#missing[@]} == 0 )) || die "依赖仍不满足：${missing[*]}。KWin 需要 GLFW 3.4+，可改用 --desktop generic。"
}

detect_missing
if (( ${#missing[@]} )); then install_packages; fi
if $need_zig; then printf '需要临时下载 Zig %s，当前版本 %s。\n' "$minimum" "${version:-未安装}"; fi
if $dry_run; then
    printf '构建命令  zig build'
    printf ' %q' "${flags[@]}"
    printf '\n'
    exit 0
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/emcl-install.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
if $need_zig; then
    confirm "允许从 ziglang.org 下载 Zig $minimum 并校验后用于本次构建吗？" '[y/N]' ||
        die "请自行准备 Zig $minimum 或更高版本。"
    python3 - "$minimum" "$work/zig.tar.xz" <<'PY'
import hashlib, json, platform, sys, urllib.request

version, dest = sys.argv[1:]
arch = {"arm64": "aarch64", "amd64": "x86_64"}.get(platform.machine(), platform.machine())
with urllib.request.urlopen("https://ziglang.org/download/index.json", timeout=30) as response:
    release = json.load(response).get(version, {}).get(arch + "-linux")
if not release or not release["tarball"].startswith("https://ziglang.org/"):
    sys.exit("当前架构没有对应的 Zig 官方归档，请手动安装 Zig。")
digest = hashlib.sha256()
with urllib.request.urlopen(release["tarball"], timeout=90) as response, open(dest, "wb") as output:
    while True:
        chunk = response.read(1024 * 1024)
        if not chunk:
            break
        digest.update(chunk)
        output.write(chunk)
if digest.hexdigest() != release["shasum"]:
    sys.exit("Zig 下载校验失败。")
PY
    mkdir "$work/zig"
    tar -xJf "$work/zig.tar.xz" -C "$work/zig" --strip-components=1
    export PATH="$work/zig:$PATH"
fi
export ZIG_LOCAL_CACHE_DIR=${ZIG_LOCAL_CACHE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/ezminecraftlauncher/zig}
zig build "${flags[@]}" --prefix "$work/out"
[[ -x $work/out/bin/emcl-linux-gl ]] || die '构建未生成 emcl-linux-gl。'

if $entry; then
# Quote the absolute executable as one Desktop Entry Exec argument.
exec_path=${bin//\\/\\\\\\\\}
exec_path=${exec_path//\"/\\\\\"}
exec_path=${exec_path//\$/\\\\\$}
exec_path=${exec_path//\`/\\\\\`}
exec_path=${exec_path//%/%%}
cat > "$work/ezminecraftlauncher.desktop" <<ENTRY
[Desktop Entry]
Type=Application
Name=EzMinecraftLauncher (Preview)
Name[zh_CN]=EzMinecraftLauncher（预览）
Exec="$exec_path"
Icon=ezminecraftlauncher
Terminal=false
Categories=Game;
ENTRY
if command -v desktop-file-validate >/dev/null; then
    desktop-file-validate "$work/ezminecraftlauncher.desktop"
fi
fi
sources=("$work/out/bin/emcl-linux-gl" "$work/ezminecraftlauncher.desktop" resources/icon.svg)
permissions=(755 644 644)
for i in "${targets[@]}"; do
    hashes[$i]=$(digest "${sources[$i]}")
done
printf '%s %s %s\n' "${hashes[@]}" > "$work/record"
install -Dm600 "$work/record" "$record"
for i in "${targets[@]}"; do
    install -DTm"${permissions[$i]}" "${sources[$i]}" "${paths[$i]}"
done
printf '安装完成。启动命令为 emcl，完整路径为 %q。\n' "$bin"
case ":${PATH}:" in
    *":$HOME/.local/bin:"*) ;;
    *) printf '当前 PATH 未包含 ~/.local/bin，可执行 export PATH="$HOME/.local/bin:$PATH"\n' ;;
esac
