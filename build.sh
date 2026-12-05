#!/usr/bin/env bash
# Build LE<n>PauseAnytime.asi for each game picked with the Visual Studio Build Tools, inside this repo's own checkout
# of ME3Tweaks/LExASIs on the Windows disk (it provides the SDK, the ASI loader interface and the CMake helpers), build
# and run the checks of the rules the threads race for (src/tests), then stage it in MELE_STAGE.
#   ./build.sh                  build and stage the games in MELE_GAMES, else the released ones (scripts/games.sh)
#   ./build.sh --game LE2 ...   build and stage these games instead: LE1, LE2, LE3 or all (the ones src/CMakeLists.txt
#                               lists in GAMES), one --game for each
#   ./build.sh ... --install    also copy each into its game's ASI folder (the games must be closed)
#   ./build.sh ... --uninstall  remove each from its game's ASI folder (the games must be closed)
# Runs in WSL, or in Git Bash on Windows, as the GitHub workflow does. Settings come from the environment or from build.env
# (not in git, see build.env.example); a variable the caller set wins over build.env. All are optional:
#   MELE_GAMES    the games to build when no --game is given, separated by spaces, e.g. 'LE1 LE2' or all
#                 (default: RELEASED_GAMES)
#   MELE_LE_DIR   the Legendary Edition folder, as a Windows path; only --install and --uninstall use it
#                 (default: the install folder in the registry)
#   MELE_VS       the Visual Studio or Build Tools folder with the C++ tools and CMake (default: found with vswhere)
#   MELE_LEXASIS  the LExASIs checkout, cloned on the first build; Dear ImGui goes next to it in third_party. Keep it on
#                 the Windows disk: CMake and MSBuild do not work well on \\wsl.localhost paths
#                 (default: %LOCALAPPDATA%\mele-asi-build\PauseAnytime\LExASIs)
#   MELE_STAGE    where LE<n>PauseAnytime.asi and its .pdb are copied (default: dist/ next to this script)
#   MELE_GENERATOR  ninja (default when VS's ninja.exe and vcvars64.bat exist; skips LExASIs's 18 unrelated upstream ASIs
#                   via a sibling wrapper, leaving LExASIs git-clean) or vs (Visual Studio generator fallback)
# Inside the game install, this tool writes and deletes only LE<n>PauseAnytime.asi in Game\ME<n>\Binaries\Win64\ASI. It
# never writes the ASI loader.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# The caller's values are put back after build.env, so a test can override one of them.
if [[ -f "$HERE/build.env" ]]; then
    saved="$(declare -p MELE_GAMES MELE_LE_DIR MELE_VS MELE_LEXASIS MELE_STAGE MELE_GENERATOR 2>/dev/null || true)"
    . "$HERE/build.env"
    eval "$saved"
fi

LEXASIS_COMMIT=aaad03ab6e5112e27ff5528f7b08c3bcf3870c31
IMGUI_COMMIT=c1aaac65e896a45f81f47a4d68f9959e0f86c859      # v1.93.0

die() { echo "build.sh: $*" >&2; exit 1; }
. "$HERE/scripts/games.sh"

# Git Bash has cygpath in place of wslpath, and would turn MSBuild's /m into a path without MSYS_NO_PATHCONV.
IS_WSL=1
if ! command -v wslpath > /dev/null; then
    IS_WSL=0
    wslpath() { cygpath "$@"; }
    export MSYS_NO_PATHCONV=1
fi

USAGE="usage: ./build.sh [--game LE1|LE2|LE3|all]... [--install | --uninstall]"
names=()
action=build
while (( $# > 0 )); do
    case "$1" in
        --game)
            (( $# > 1 )) || die "--game needs LE1, LE2, LE3 or all ($USAGE)"
            names+=("$2")
            shift 2 ;;
        --install|--uninstall)
            [[ "$action" == build ]] || die "--install or --uninstall, not both ($USAGE)"
            action="${1#--}"
            shift ;;
        *) die "unknown argument '$1' ($USAGE)" ;;
    esac
done
pick_games "${names[@]}"

# A Windows environment variable as a WSL path; empty if it is not set. Uses UTF-16LE cmd.exe (/u) on WSL (~40 ms vs
# PowerShell's ~260 ms, lossless for non-ASCII usernames) and direct env lookup on Git Bash.
win_env() {
    local v=""
    if (( IS_WSL == 0 )); then
        v="$(printenv "$1" 2>/dev/null || true)"
    else
        v="$(cd /mnt/c && cmd.exe /d /u /c "echo %$1%" 2>/dev/null \
            | iconv -f UTF-16LE -t UTF-8 2>/dev/null | tr -d '\r\n' || true)"
        [[ "$v" == "%$1%" ]] && v=""
    fi
    if [[ -n "$v" ]]; then wslpath -u "$v" 2>/dev/null || true; fi
}

# The Legendary Edition folder as a WSL path: MELE_LE_DIR, else the two registry entries LegendaryExplorerCore reads
# (LEDirectory.LookupDefaultPath): "Install Dir" of HKLM\SOFTWARE\BioWare\*Legendary Edition, then Steam's uninstall entry.
le_dir() {
    local win="${MELE_LE_DIR:-}" dir
    if [[ -z "$win" ]]; then
        win="$(reg.exe query 'HKLM\SOFTWARE\BioWare' /s /v 'Install Dir' 2>/dev/null | tr -d '\r' \
            | awk '/^HKEY_/ { le = /Legendary Edition$/ } le && sub(/^ +Install Dir +REG_SZ +/, "") { print; exit }' || true)"
    fi
    if [[ -z "$win" ]]; then
        win="$(reg.exe query 'HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\Steam App 1328670' /v InstallLocation \
            2>/dev/null | tr -d '\r' | sed -n 's/^ *InstallLocation *REG_SZ *//p' || true)"
    fi
    [[ -n "$win" ]] || die "Legendary Edition not found in the registry: set MELE_LE_DIR to its folder, as a Windows path"
    win="${win%\\}"
    dir="$(wslpath -u "$win" 2>/dev/null || true)"
    [[ -n "$dir" && -d "$dir/Game" ]] || die "no Game folder in '$win': set MELE_LE_DIR to the Legendary Edition folder"
    echo "$dir"
}

# Every check for every game picked, before anything in the game install changes: the ASI loader and the ASI folder
# (--install only: this tool never writes the loader, and --uninstall has nothing to remove without the folder), and the
# game closed (one batched tasklist.exe call for all games). $1 ends a refusal.
check_games() {
    local g win64 tasks
    tasks="$(tasklist.exe /FO CSV /NH 2>/dev/null)" || die "tasklist.exe failed: cannot confirm games are closed$1"
    for g in "${GAMES[@]}"; do
        game_info "$g"
        win64="$LE_DIR/Game/$GAME_ME/Binaries/Win64"
        [[ "$action" != install || -f "$win64/bink2w64_original.dll" ]] \
            || die "no ASI loader in Game\\$GAME_ME: install one with ME3Tweaks Mod Manager first$1"
        [[ "$action" != install || -d "$win64/ASI" ]] || die "no ASI folder in Game\\$GAME_ME\\Binaries\\Win64$1"
        ! grep -qiF "\"$GAME_EXE\"" <<< "$tasks" || die "$GAME_EXE is running: close the game first$1"
    done
}

# Deletes the file $1 if it is there, and says so.
remove() {
    if [[ -f "$1" ]]; then
        rm -f "$1"
        echo "removed $1"
    fi
}

# The checks come before the build too, so a missing loader or a running game costs no build.
if [[ "$action" != build ]]; then
    LE_DIR="$(le_dir)"
    check_games ""
fi

if [[ "$action" == uninstall ]]; then
    for g in "${GAMES[@]}"; do
        game_info "$g"
        ASI_DIR="$LE_DIR/Game/$GAME_ME/Binaries/Win64/ASI"
        if [[ ! -d "$ASI_DIR" ]]; then echo "no ASI folder in Game\\$GAME_ME\\Binaries\\Win64: nothing to remove"; continue; fi
        [[ -f "$ASI_DIR/$GAME_ASI" ]] || echo "no $GAME_ASI in $ASI_DIR"
        remove "$ASI_DIR/$GAME_ASI"
    done
    exit 0
fi

# Visual Studio 18 (2026) with the C++ x64 tools: LExASIs' preset uses the "Visual Studio 18 2026" generator, which the
# CMake of older versions does not know.
VS="${MELE_VS:-}"
if [[ -z "$VS" ]]; then
    NEED_VS="the Visual Studio 18 (2026) Build Tools with C++ are needed (or set MELE_VS)"
    VSWHERE="/mnt/c/Program Files (x86)/Microsoft Visual Studio/Installer/vswhere.exe"
    if [[ ! -f "$VSWHERE" ]]; then
        VSWHERE="/c/Program Files (x86)/Microsoft Visual Studio/Installer/vswhere.exe"
    fi
    if [[ ! -f "$VSWHERE" ]]; then
        VSWHERE="$(win_env 'ProgramFiles(x86)')/Microsoft Visual Studio/Installer/vswhere.exe"
    fi
    [[ -f "$VSWHERE" ]] || die "no vswhere.exe: $NEED_VS"
    VS="$("$VSWHERE" -latest -products '*' -version '[18.0,19.0)' \
        -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath | tr -d '\r')"
    [[ -n "$VS" ]] || die "vswhere found no Visual Studio 18 (2026) with the C++ x64 tools: $NEED_VS"
    VS="$(wslpath -u "$VS")"
fi
CMAKE="$VS/Common7/IDE/CommonExtensions/Microsoft/CMake/CMake/bin/cmake.exe"
[[ -f "$CMAKE" ]] || die "no CMake in $VS: add its \"C++ CMake tools for Windows\" component, or set MELE_VS"
NINJA="$VS/Common7/IDE/CommonExtensions/Microsoft/CMake/Ninja/ninja.exe"
VCVARS="$VS/VC/Auxiliary/Build/vcvars64.bat"

GEN="${MELE_GENERATOR:-}"
if [[ -z "$GEN" ]]; then
    if [[ -f "$NINJA" && -f "$VCVARS" ]]; then GEN=ninja; else GEN=vs; fi
fi
[[ "$GEN" == ninja || "$GEN" == vs ]] || die "MELE_GENERATOR='$GEN': use ninja or vs"
if [[ "$GEN" == ninja ]]; then
    [[ -f "$NINJA" && -f "$VCVARS" ]] || die "MELE_GENERATOR=ninja needs ninja.exe and vcvars64.bat in $VS"
fi

LEXASIS="${MELE_LEXASIS:-}"
if [[ -z "$LEXASIS" ]]; then
    LOCAL="$(win_env LOCALAPPDATA)"
    [[ -n "$LOCAL" ]] || die "no %LOCALAPPDATA%: set MELE_LEXASIS to a folder on the Windows disk"
    LEXASIS="$LOCAL/mele-asi-build/PauseAnytime/LExASIs"
fi
ROOT_BUILD="$(dirname "$LEXASIS")"
# Dear ImGui (MIT, see THIRD_PARTY.md) for the pause screen, next to the LExASIs checkout.
THIRD_PARTY="$ROOT_BUILD/third_party"
STAGE="${MELE_STAGE:-$HERE/dist}"

# One build of the tree at a time (two runs, or two worktrees with the same MELE_LEXASIS, would write the same objects
# and PDB). Held until the script exits. Git Bash has no flock, and a GitHub runner builds alone.
mkdir -p "$ROOT_BUILD"
if command -v flock > /dev/null; then
    exec 9> "$ROOT_BUILD/.lexasis-build.lock"
    flock -n 9 || { echo "another build of $LEXASIS is running: waiting for it" >&2; flock 9; }
fi

# Fast signature of LExASIs + submodules + third_party HEAD files (<2 ms vs ~1.25 s of git.exe + submodule status).
lexasis_state_hash() {
    [[ -f "$LEXASIS/.git/HEAD" && -f "$LEXASIS/.gitmodules" \
        && -f "$LEXASIS/External/LExSDKv2/CMakeLists.txt" \
        && -f "$LEXASIS/External/spdlog/CMakeLists.txt" \
        && -f "$LEXASIS/External/simdutf/CMakeLists.txt" \
        && -f "$THIRD_PARTY/imgui/.git/HEAD" && -f "$THIRD_PARTY/imgui/imgui.h" ]] || return 1
    {
        printf 'pins:%s:%s\n' "$LEXASIS_COMMIT" "$IMGUI_COMMIT"
        cat "$LEXASIS/.git/HEAD" "$LEXASIS/.gitmodules" "$THIRD_PARTY/imgui/.git/HEAD"
        for h in "$LEXASIS/.git/modules/External/LExSDKv2/HEAD" \
                 "$LEXASIS/.git/modules/External/spdlog/HEAD" \
                 "$LEXASIS/.git/modules/External/simdutf/HEAD"; do
            [[ -f "$h" ]] && cat "$h"
        done
    } 2>/dev/null | sha256sum | cut -d' ' -f1
}

LEXASIS_STAMP="$ROOT_BUILD/.lexasis-ok.stamp"
lexasis_git() { git.exe -C "$(wslpath -w "$LEXASIS")" "$@"; }

cur_state="$(lexasis_state_hash 2>/dev/null || true)"
if [[ -z "$cur_state" || ! -f "$LEXASIS_STAMP" || "$(cat "$LEXASIS_STAMP" 2>/dev/null || true)" != "$cur_state" ]]; then
    if [[ ! -d "$LEXASIS/.git" ]]; then
        mkdir -p "$LEXASIS"
        git.exe -C "$(wslpath -w "$LEXASIS")" init -q
        lexasis_git remote add origin https://github.com/ME3Tweaks/LExASIs.git
        if lexasis_git fetch -q --depth 1 origin "$LEXASIS_COMMIT" 2>/dev/null; then
            lexasis_git checkout -q --detach FETCH_HEAD
            lexasis_git submodule update -q --init --recursive --depth 1 --jobs 8 \
                || lexasis_git submodule update -q --init --recursive
        else
            rm -rf "$LEXASIS"
            git.exe clone https://github.com/ME3Tweaks/LExASIs.git "$(wslpath -w "$LEXASIS")"
        fi
    fi
    pinned="$(lexasis_git rev-parse -q --verify "$LEXASIS_COMMIT^{commit}" 2>/dev/null | tr -d '\r' || true)"
    current="$(lexasis_git rev-parse -q --verify HEAD 2>/dev/null | tr -d '\r' || true)"
    # A submodule line that starts with - is not checked out, + is at another commit, U has a conflict.
    subs="$(lexasis_git submodule status --recursive 2>/dev/null)" || subs=-
    if [[ -z "$pinned" || "$current" != "$pinned" ]] || grep -q '^[-+U]' <<< "$subs"; then
        echo "checking out LExASIs $LEXASIS_COMMIT and its submodules in $LEXASIS" >&2
        CML="$LEXASIS/CMakeLists.txt"
        if [[ -f "$CML" ]]; then
            sed -i -e '/^if (EXISTS "${CMAKE_CURRENT_SOURCE_DIR}\/\(Mele[A-Za-z]*\|PauseAnytime\)")$/,/^endif ()$/d' \
                -e '/^add_subdirectory ("\(Mele[A-Za-z]*\|PauseAnytime\)")$/d' "$CML"
            lexasis_git diff --quiet -- CMakeLists.txt \
                || die "CMakeLists.txt in $LEXASIS has changes of your own: commit or stash them, then build again"
        fi
        { [[ -n "$pinned" ]] || lexasis_git fetch -q --depth 1 origin "$LEXASIS_COMMIT" || lexasis_git fetch -q origin; } \
            && lexasis_git checkout -q --recurse-submodules "$LEXASIS_COMMIT" \
            && { lexasis_git submodule update -q --init --recursive --depth 1 --jobs 8 \
                 || lexasis_git submodule update -q --init --recursive; } \
            || die "could not check out LExASIs $LEXASIS_COMMIT in $LEXASIS (git says why above): commit or stash your own changes there; with none, delete that folder and build again"
    fi

    # A source checkout at an exact commit; fetched again if the pin moved.
    fetch_pinned() {
        local url="$1" dir="$2" commit="$3"
        if [[ ! -d "$dir/.git" ]]; then
            mkdir -p "$dir"
            git.exe -C "$(wslpath -w "$dir")" init -q
            git.exe -C "$(wslpath -w "$dir")" remote add origin "$url"
        fi
        if [[ "$(git.exe -C "$(wslpath -w "$dir")" rev-parse HEAD 2>/dev/null | tr -d '\r')" != "$commit" ]]; then
            git.exe -C "$(wslpath -w "$dir")" fetch -q --depth 1 origin "$commit"
            git.exe -C "$(wslpath -w "$dir")" checkout -q --detach FETCH_HEAD
        fi
    }
    fetch_pinned https://github.com/ocornut/imgui.git "$THIRD_PARTY/imgui" "$IMGUI_COMMIT"

    new_state="$(lexasis_state_hash 2>/dev/null || true)"
    if [[ -n "$new_state" ]]; then
        printf '%s\n' "$new_state" > "$LEXASIS_STAMP.tmp" && mv -f "$LEXASIS_STAMP.tmp" "$LEXASIS_STAMP"
    fi
fi

# The copy takes the working tree, files git doesn't track included, and GitHub's build has only what is committed: a
# local build can pass on a file a commit left out. Said, not refused, since a file is new before it is added.
untracked="$(git -C "$HERE" ls-files --others --exclude-standard -- src 2> /dev/null || true)"
if [[ -n "$untracked" ]]; then
    echo "build.sh: warning: these files in src are not in git, and GitHub's build won't have them (git add them before you commit):" >&2
    sed 's/^/  /' <<< "$untracked" >&2
fi

# Content-hash source sync: hashes src/ locally and copies only files whose content changed (or whose destination was
# modified/removed), writing fresh mtime so Ninja/MSBuild never keeps an object compiled from another checkout's newer copy.
PYTHON=""
for p in python3 python; do
    if "$p" -c '' >/dev/null 2>&1; then PYTHON="$p"; break; fi
done

# A path for a $PYTHON argument. Git Bash's python is a Windows program, and MSYS_NO_PATHCONV (above) stops Git Bash from
# turning /d/a/... into D:/a/... for it, so it would open D:\d\a\... instead.
py_path() { if (( IS_WSL )); then printf '%s' "$1"; else cygpath -m "$1"; fi; }

sync_src() {
    local src="$1" dst="$2" manifest="$3"
    mkdir -p "$dst"
    if [[ -n "$PYTHON" ]]; then
        "$PYTHON" -I - "$(py_path "$src")" "$(py_path "$dst")" "$(py_path "$manifest")" <<'PY'
import hashlib, json, os, shutil, sys

src, dst, manifest = sys.argv[1], sys.argv[2], sys.argv[3]
# os.walk of a folder python cannot see yields nothing: say so, or the build would run on whatever the copy holds.
for d in (src, dst):
    if not os.path.isdir(d):
        sys.exit(f"build.sh: python sees no folder {d}")
prev = {}
if os.path.isfile(manifest):
    try:
        prev = json.load(open(manifest, encoding="utf-8"))
    except Exception:
        prev = {}

cur_files = {}
for dp, dns, fns in os.walk(src):
    dns.sort()
    for fn in sorted(fns):
        sp = os.path.join(dp, fn)
        rel = os.path.relpath(sp, src).replace(os.sep, "/")
        with open(sp, "rb") as f:
            h = hashlib.sha256(f.read()).hexdigest()
        cur_files[rel] = (sp, h)

for dp, dns, fns in os.walk(dst, topdown=False):
    for fn in fns:
        p = os.path.join(dp, fn)
        rel = os.path.relpath(p, dst).replace(os.sep, "/")
        if rel not in cur_files:
            os.unlink(p)
    if dp != dst and not os.listdir(dp):
        os.rmdir(dp)

next_manifest = {}
for rel, (sp, h) in cur_files.items():
    dp = os.path.join(dst, rel.replace("/", os.sep))
    old = prev.get(rel)
    need_copy = True
    if old and old[0] == h and os.path.isfile(dp):
        st = os.stat(dp)
        if st.st_size == old[1] and st.st_mtime_ns == old[2]:
            need_copy = False
    if need_copy:
        os.makedirs(os.path.dirname(dp), exist_ok=True)
        shutil.copyfile(sp, dp)
    st = os.stat(dp)
    next_manifest[rel] = [h, st.st_size, st.st_mtime_ns]

tmp = manifest + ".tmp"
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(next_manifest, f, separators=(",", ":"))
os.replace(tmp, manifest)
PY
    elif command -v rsync > /dev/null; then
        rsync -rlc --delete "$src/" "$dst/"
    else
        rm -rf "$dst"
        cp -r "$src" "$dst"
    fi
}

sync_src "$HERE/src" "$LEXASIS/PauseAnytime" "$ROOT_BUILD/.sync-PauseAnytime.json"

# Cache vcvars64.bat environment once per Visual Studio install (saves ~1.8 s on every Ninja build).
load_msvc_env() {
    local cache="$1" key vcvars_win
    key="$VS|$(stat -c '%Y:%s' "$VCVARS" 2>/dev/null || echo 0)|v2"
    if [[ ! -f "$cache" || "$(head -n 1 "$cache" 2>/dev/null || true)" != "# key=$key" ]]; then
        [[ -n "$PYTHON" ]] || die "python3/python is needed to cache the MSVC environment for Ninja (or use MELE_GENERATOR=vs)"
        vcvars_win="$(wslpath -w "$VCVARS")"
        "$PYTHON" -I - "$vcvars_win" "$(py_path "$cache")" "$key" "$IS_WSL" <<'PY'
import os, shlex, subprocess, sys

vcvars_win, cache_path, key, is_wsl = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4] == "1"
bat = f'@chcp 65001 >nul\r\n@call "{vcvars_win}" >nul 2>&1\r\n@set\r\n@exit /b 0\r\n'
cwd = "/mnt/c" if is_wsl else "/c"
if not os.path.isdir(cwd):
    cwd = None
p = subprocess.run(["cmd.exe", "/d", "/q", "/k"], input=bat.encode("utf-8"), cwd=cwd,
                   stdout=subprocess.PIPE, stderr=subprocess.PIPE)
if p.returncode != 0:
    sys.exit(f"vcvars64.bat failed (rc={p.returncode}): {p.stderr.decode('utf-8', 'replace')}")
env_map = {}
for ln in p.stdout.decode("utf-8", "replace").splitlines():
    k, sep, v = ln.partition("=")
    if sep:
        env_map[k.upper()] = v

keep = ("INCLUDE", "LIB", "LIBPATH", "WINDOWSSDKDIR", "WINDOWSSDKVERSION", "UCRTVERSION", "VCTOOLSINSTALLDIR")
missing = [k for k in ("INCLUDE", "LIB", "PATH") if k not in env_map]
if missing:
    sys.exit(f"vcvars64.bat did not export {missing}")

tool_conv = "wslpath" if is_wsl else "cygpath"
extra_paths = []
win_tool_paths = []
for entry in env_map["PATH"].split(";"):
    e = entry.strip()
    if not e:
        continue
    low = e.lower()
    if "visual studio" in low or "windows kits" in low or "msbuild" in low:
        win_tool_paths.append(e)
        u = subprocess.check_output([tool_conv, "-u", e], text=True).strip()
        if u and u not in extra_paths:
            extra_paths.append(u)

def find_win_tool(exe):
    for d_u, d_w in zip(extra_paths, win_tool_paths):
        # A Windows python (Git Bash) opens the Windows path; WSL's python the /mnt/c one.
        cand = os.path.join(d_w if os.name == "nt" else d_u, exe)
        if os.path.isfile(cand):
            return d_w.rstrip("\\") + "\\" + exe
    return ""

lines = [f"# key={key}"]
lines.append("MELE_MSVC_PATH=" + shlex.quote(":".join(extra_paths)))
lines.append("MELE_CL_WIN=" + shlex.quote(find_win_tool("cl.exe")))
lines.append("MELE_RC_WIN=" + shlex.quote(find_win_tool("rc.exe")))
lines.append("MELE_MT_WIN=" + shlex.quote(find_win_tool("mt.exe")))
canon = {
    "INCLUDE": "INCLUDE", "LIB": "LIB", "LIBPATH": "LIBPATH",
    "WINDOWSSDKDIR": "WindowsSdkDir", "WINDOWSSDKVERSION": "WindowsSDKVersion",
    "UCRTVERSION": "UCRTVersion", "VCTOOLSINSTALLDIR": "VCToolsInstallDir",
}
for ku in keep:
    if ku in env_map:
        name = canon[ku]
        lines.append(f"export {name}={shlex.quote(env_map[ku])}")
tmp = cache_path + ".tmp"
os.makedirs(os.path.dirname(cache_path), exist_ok=True)
with open(tmp, "w", encoding="utf-8", newline="\n") as f:
    f.write("\n".join(lines) + "\n")
os.replace(tmp, cache_path)
PY
    fi
    . "$cache"
    if (( IS_WSL )); then
        # Never prepend /mnt/c/... to Linux PATH: Windows exes ignore Linux PATH anyway, and drvfs PATH entries slow every Linux command.
        export WSLENV="${WSLENV:+$WSLENV:}INCLUDE:LIB:LIBPATH:WindowsSdkDir:WindowsSDKVersion:UCRTVersion:VCToolsInstallDir"
    else
        export PATH="$MELE_MSVC_PATH:$PATH"
    fi
}

# Clean sibling Ninja wrapper: compiles only External + Common + PauseAnytime (skips LExASIs's 18 unrelated upstream
# ASIs) while keeping LExASIs git-clean and preserving exact RELEASE flags and /d1trimfile root.
write_ninja_wrapper() {
    local wrapper_dir="$1"
    mkdir -p "$wrapper_dir"
    cat > "$wrapper_dir/CMakeLists.txt.tmp" <<'CMAKE'
cmake_minimum_required (VERSION 3.27)
project (LExASIsNinja VERSION 0.1.0 LANGUAGES CXX)

cmake_policy (SET CMP0057 NEW)
cmake_policy (SET CMP0077 NEW)

set (CMAKE_CXX_STANDARD 20)
set (CMAKE_CXX_STANDARD_REQUIRED ON)
set_property (GLOBAL PROPERTY USER_FOLDERS ON)

option (LEASI_BUILD_LE1 "Build LE1 targets?" ON)
option (LEASI_BUILD_LE2 "Build LE2 targets?" ON)
option (LEASI_BUILD_LE3 "Build LE3 targets?" ON)
option (LEASI_BUILD_LEL "Build LEL targets?" OFF)

foreach (var IN ITEMS LEASI_GAME1_WIN64 LEASI_GAME2_WIN64 LEASI_GAME3_WIN64 LEASI_GAMEL_WIN64)
  if (DEFINED ENV{${var}})
    message (FATAL_ERROR "User-provided Mass Effect variable ${var} is set in the Windows environment")
  endif ()
endforeach ()

set (LEASI_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/RELEASE")
set (CMAKE_LIBRARY_OUTPUT_DIRECTORY "${LEASI_OUTPUT_DIRECTORY}")
set (CMAKE_ARCHIVE_OUTPUT_DIRECTORY "${LEASI_OUTPUT_DIRECTORY}")
set (CMAKE_RUNTIME_OUTPUT_DIRECTORY "${LEASI_OUTPUT_DIRECTORY}")

set (CMAKE_CXX_FLAGS_RELEASE "/MD /O1 /Ob1 /DNDEBUG" CACHE STRING "" FORCE)
add_compile_definitions ("_CRT_SECURE_NO_WARNINGS" "NOMINMAX")
add_compile_options ("/utf-8" "/Zi" "/FS")
add_link_options ("/DEBUG" "/OPT:REF" "/OPT:ICF" "/INCREMENTAL:NO")

set (LEASI_COMPILE_DEFINITIONS "SPDLOG_ACTIVE_LEVEL=0")
set (LEASI_COMPILE_OPTIONS
  "/W4" "/WX" "/permissive"
  "/wd4121"
  "/wd4127"
  "/wd4702"
)
set (LEASI_LINK_OPTIONS)

function (_ASI_TARGET_IMPL PROJ_TARGET PROJ_TYPE)
  cmake_parse_arguments (PROJ "LE1;LE2;LE3;LEL" "" "SOURCES;LINKS;VLINKS" ${ARGN})
  set (LIBRARY_LINKS ${PROJ_LINKS})
  if (PROJ_LE1)
    set (PROJ_SUFFIX "LE1")
  elseif (PROJ_LE2)
    set (PROJ_SUFFIX "LE2")
  elseif (PROJ_LE3)
    set (PROJ_SUFFIX "LE3")
  elseif (PROJ_LEL)
    set (PROJ_SUFFIX "LEL")
  endif ()
  foreach (PROJ_VLINK IN LISTS PROJ_VLINKS)
    list (APPEND LIBRARY_LINKS "${PROJ_VLINK}-${PROJ_SUFFIX}")
  endforeach ()
  set (ORIG_TARGET "${PROJ_TARGET}")
  set (PROJ_TARGET "${PROJ_TARGET}-${PROJ_SUFFIX}")
  if (PROJ_TYPE STREQUAL "STATIC")
    add_library (${PROJ_TARGET} STATIC ${PROJ_SOURCES})
  elseif (PROJ_TYPE STREQUAL "SHARED")
    add_library (${PROJ_TARGET} SHARED ${PROJ_SOURCES})
  endif ()
  if (PROJ_LEL)
    target_compile_definitions (${PROJ_TARGET} PUBLIC ${LEASI_COMPILE_DEFINITIONS} SDK_TARGET_LEL)
  else ()
    target_compile_definitions (${PROJ_TARGET} PUBLIC ${LEASI_COMPILE_DEFINITIONS})
  endif ()
  target_compile_options (${PROJ_TARGET} PUBLIC ${LEASI_COMPILE_OPTIONS})
  target_include_directories (${PROJ_TARGET} PUBLIC ${CMAKE_CURRENT_SOURCE_DIR}/..)
  target_link_libraries (${PROJ_TARGET} PUBLIC ${LIBRARY_LINKS})
  target_link_options (${PROJ_TARGET} PUBLIC ${LEASI_LINK_OPTIONS})
  if (PROJ_TYPE STREQUAL "SHARED")
    set_target_properties (${PROJ_TARGET} PROPERTIES
      OUTPUT_NAME "${PROJ_SUFFIX}${ORIG_TARGET}" SUFFIX ".asi")
  endif ()
endfunction ()

function (ASI_TARGET PROJ_TARGET PROJ_TYPE)
  cmake_parse_arguments (PROJ "" "" "GAMES;SOURCES;LINKS;VLINKS" ${ARGN})
  list (TRANSFORM PROJ_SOURCES PREPEND "${CMAKE_CURRENT_SOURCE_DIR}/")
  foreach (PROJ_GAME IN LISTS PROJ_GAMES)
    if (LEASI_BUILD_${PROJ_GAME})
      _asi_target_impl (${PROJ_TARGET} ${PROJ_TYPE} ${PROJ_GAME} SOURCES ${PROJ_SOURCES} LINKS ${PROJ_LINKS} VLINKS ${PROJ_VLINKS})
    endif ()
  endforeach ()
endfunction ()

add_subdirectory ("${MELE_LEXASIS_DIR}/External" "${CMAKE_BINARY_DIR}/External")
add_subdirectory ("${MELE_LEXASIS_DIR}/Common" "${CMAKE_BINARY_DIR}/Common")
add_subdirectory ("${MELE_LEXASIS_DIR}/PauseAnytime" "${CMAKE_BINARY_DIR}/PauseAnytime")
CMAKE
    if [[ ! -f "$wrapper_dir/CMakeLists.txt" ]] || ! cmp -s "$wrapper_dir/CMakeLists.txt.tmp" "$wrapper_dir/CMakeLists.txt"; then
        mv -f "$wrapper_dir/CMakeLists.txt.tmp" "$wrapper_dir/CMakeLists.txt"
    else
        rm -f "$wrapper_dir/CMakeLists.txt.tmp"
    fi
}

log="$(mktemp)"
trap 'rm -f "$log"' EXIT

targets=()
for g in "${GAMES[@]}"; do targets+=("PauseAnytime-$g"); done
# The checks of the rules the threads race for (src/tests: the keys, a movie's pause and its Wwise event, the overlay's
# gate and swap chain), built alongside the ASIs in ONE parallel invocation and run on every build.
targets+=(PauseAnytimeTests)

if [[ "$GEN" == ninja ]]; then
    WRAPPER="$ROOT_BUILD/ninja-wrapper-PauseAnytime"
    BUILD_DIR="$ROOT_BUILD/Build-Ninja-PauseAnytime"
    write_ninja_wrapper "$WRAPPER"
    load_msvc_env "$BUILD_DIR/.vcvars64.env"

    cfg_hash="$({ printf 'ninja|%s|%s|%s\n' "$VS" "$LEXASIS" "$THIRD_PARTY"; cat "$WRAPPER/CMakeLists.txt" "$LEXASIS/PauseAnytime/CMakeLists.txt"; } | sha256sum | cut -d' ' -f1)"
    if [[ ! -f "$BUILD_DIR/build.ninja" || "$(cat "$BUILD_DIR/.configure.stamp" 2>/dev/null || true)" != "$cfg_hash" ]]; then
        if ! (cd "$ROOT_BUILD" && env -u LEASI_GAME1_WIN64 -u LEASI_GAME2_WIN64 -u LEASI_GAME3_WIN64 -u LEASI_GAMEL_WIN64 "$CMAKE" \
            -G Ninja -DCMAKE_BUILD_TYPE=RELEASE \
            -S "$(wslpath -m "$WRAPPER")" -B "$(wslpath -m "$BUILD_DIR")" \
            "-DCMAKE_MAKE_PROGRAM=$(wslpath -m "$NINJA")" \
            "-DCMAKE_CXX_COMPILER=${MELE_CL_WIN//\\//}" \
            "-DCMAKE_RC_COMPILER=${MELE_RC_WIN//\\//}" \
            "-DCMAKE_MT=${MELE_MT_WIN//\\//}" \
            -DLEASI_BUILD_LE1=ON -DLEASI_BUILD_LE2=ON -DLEASI_BUILD_LE3=ON -DLEASI_BUILD_LEL=OFF \
            "-DMELE_LEXASIS_DIR=$(wslpath -m "$LEXASIS")" \
            "-DMELE_THIRD_PARTY=$(wslpath -m "$THIRD_PARTY")" > "$log" 2>&1); then
            if grep -q 'User-provided Mass Effect' "$log"; then
                die "a LEASI_GAME*_WIN64 variable is set in the Windows environment, and it makes the build copy itself into the game: remove it (System Properties, Environment Variables), then open a new terminal and build again"
            fi
            tr -d '\r' < "$log" >&2
            die "cmake configure (Ninja) failed in $BUILD_DIR"
        fi
        printf '%s\n' "$cfg_hash" > "$BUILD_DIR/.configure.stamp.tmp" && mv -f "$BUILD_DIR/.configure.stamp.tmp" "$BUILD_DIR/.configure.stamp"
    fi

    for g in "${GAMES[@]}"; do
        grep -qE "^build PauseAnytime-$g: phony" "$BUILD_DIR/build.ninja" \
            || die "no PauseAnytime-$g project: src/CMakeLists.txt does not build $g yet (asi_target's GAMES)"
    done
    if ! (cd "$BUILD_DIR" && "$NINJA" "${targets[@]}" > "$log" 2>&1); then
        tr -d '\r' < "$log" | grep -E 'error|warning|FAILED' | sed -E 's|^.*LExASIs\\||' | sort -u
        die "${targets[*]} did not build"
    fi
    OUT_REL="$BUILD_DIR/RELEASE"
else
    # Visual Studio generator fallback: configures all 3 games once, caches configure by hash, builds all targets in one MSBuild call.
    CML="$LEXASIS/CMakeLists.txt"
    if grep -qx 'add_subdirectory ("PauseAnytime")' "$CML"; then sed -i '/^add_subdirectory ("PauseAnytime")$/d' "$CML"; fi
    grep -qF 'EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/PauseAnytime"' "$CML" \
        || printf '%s\n' 'if (EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/PauseAnytime")' '  add_subdirectory ("PauseAnytime")' 'endif ()' >> "$CML"

    cd "$LEXASIS"
    cfg_hash="$({ printf 'vs|%s|%s\n' "$VS" "$THIRD_PARTY"; cat "$CML" "$LEXASIS/PauseAnytime/CMakeLists.txt"; } | sha256sum | cut -d' ' -f1)"
    need_cfg=0
    if [[ ! -f "Build/LExASIs.slnx" || "$(cat "Build/.configure-PauseAnytime.stamp" 2>/dev/null || true)" != "$cfg_hash" ]]; then
        need_cfg=1
    else
        for g in "${GAMES[@]}"; do
            [[ -f "Build/PauseAnytime/PauseAnytime-$g.vcxproj" ]] || need_cfg=1
        done
    fi
    if (( need_cfg )); then
        if ! env -u LEASI_GAME1_WIN64 -u LEASI_GAME2_WIN64 -u LEASI_GAME3_WIN64 -u LEASI_GAMEL_WIN64 "$CMAKE" \
            --preset VisualStudio -DLEASI_BUILD_LE1=ON -DLEASI_BUILD_LE2=ON -DLEASI_BUILD_LE3=ON -DLEASI_BUILD_LEL=OFF \
            "-DMELE_THIRD_PARTY=$(wslpath -m "$THIRD_PARTY")" > "$log" 2>&1; then
            die "cmake configure failed: run it by hand in $LEXASIS"
        fi
        if grep -q 'User-provided Mass Effect' "$log"; then
            die "a LEASI_GAME*_WIN64 variable is set in the Windows environment, and it makes the build copy itself into the game: remove it (System Properties, Environment Variables), then open a new terminal and build again"
        fi
        printf '%s\n' "$cfg_hash" > "Build/.configure-PauseAnytime.stamp.tmp" && mv -f "Build/.configure-PauseAnytime.stamp.tmp" "Build/.configure-PauseAnytime.stamp"
    fi
    for g in "${GAMES[@]}"; do
        if [[ ! -f "Build/PauseAnytime/PauseAnytime-$g.vcxproj" ]] || ! grep -q "PauseAnytime-$g\.vcxproj" Build/LExASIs.slnx; then
            die "no PauseAnytime-$g project: src/CMakeLists.txt does not build $g yet (asi_target's GAMES)"
        fi
    done
    if ! "$CMAKE" --build Build --config RELEASE --target "${targets[@]}" -- /m /v:minimal /nologo > "$log" 2>&1; then
        tr -d '\r' < "$log" | grep -E 'error|warning' | sed -E 's| \[[^]]*vcxproj\]||; s|^.*LExASIs\\||' | sort -u
        die "${targets[*]} did not build"
    fi
    OUT_REL="$LEXASIS/Build/RELEASE"
fi

TESTS="$OUT_REL/PauseAnytimeTests.exe"
[[ -f "$TESTS" ]] || die "no $TESTS after its build"
"$TESTS" | tr -d '\r' || die "the rules' checks failed (the lines above): nothing staged"
# docs/strings.tsv lists every string id the ASI asks for, with its English text, for translation mods
# (docs/translating.md). It must say what the code says: the test program prints the code's list.
ids_code="$("$TESTS" --strings | tr -d '\r')" || die "$TESTS --strings failed"
ids_doc="$(tr -d '\r' < "$HERE/docs/strings.tsv" | grep -v -e '^#' -e '^$')" || die "docs/strings.tsv lists no string"
if [[ "$ids_code" != "$ids_doc" ]]; then
    diff <(echo "$ids_doc") <(echo "$ids_code") | sed 's/^/  /'
    die "docs/strings.tsv differs from the code (< the file, > the code): fix it, nothing staged"
fi

mkdir -p "$STAGE" "$ROOT_BUILD/.stage-stamps"
stage_file() {
    local src="$1" dst="$2" key sig stamp
    key="$(printf '%s' "$dst" | sha256sum | cut -c1-16)"
    stamp="$ROOT_BUILD/.stage-stamps/$key.stamp"
    sig="$(stat -c '%Y:%s' "$src" 2>/dev/null || echo 0)"
    if [[ -f "$dst" && -f "$stamp" && "$(cat "$stamp" 2>/dev/null || true)" == "$sig:$(stat -c '%Y:%s' "$dst" 2>/dev/null || echo 0)" ]]; then
        return 0
    fi
    cp "$src" "$dst"
    printf '%s:%s\n' "$sig" "$(stat -c '%Y:%s' "$dst" 2>/dev/null || echo 0)" > "$stamp.tmp" && mv -f "$stamp.tmp" "$stamp"
}
for g in "${GAMES[@]}"; do
    game_info "$g"
    stage_file "$OUT_REL/$GAME_ASI" "$STAGE/$GAME_ASI"
    stage_file "$OUT_REL/${GAME_ASI%.asi}.pdb" "$STAGE/${GAME_ASI%.asi}.pdb"
    echo "built $STAGE/$GAME_ASI"
done

if [[ "$action" == install ]]; then
    check_games " (built, not installed)"
    for g in "${GAMES[@]}"; do
        game_info "$g"
        ASI_DIR="$LE_DIR/Game/$GAME_ME/Binaries/Win64/ASI"
        cp "$STAGE/$GAME_ASI" "$ASI_DIR/$GAME_ASI"
        echo "installed $ASI_DIR/$GAME_ASI"
    done
fi
