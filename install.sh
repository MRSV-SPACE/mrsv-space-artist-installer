#!/usr/bin/env bash
# MRSV*Space Artist Plugin - installer / updater / rebuilder (macOS)
#
# One interactive entry point for the three things an artist does:
#   1. Install    clone the plugin into <Project>/Plugins/UEArtistPlugin
#   2. Update     update or switch branch and re-apply the compatibility fixes
#   3. Rebuild    build the project's Editor target with Unreal Engine
#
# This file is also published verbatim as the public bootstrap script, so it
# must work both from a clone and from a curl one-liner:
#
#   bash -c "$(curl -fsSL https://raw.githubusercontent.com/MRSV-SPACE/mrsv-space-artist-installer/main/install.sh)"
#
# Windows uses the PowerShell twin, install.ps1.
#
# Flags (all optional; without one the interactive menu is shown):
#   install|update|rebuild      action (or --install / --update / --rebuild)
#   --project <dir|.uproject>   Unreal project
#   --engine <dir>              Unreal Engine root (contains Engine/)
#   --branch <name>             plugin branch (default: development)
#   --repo <url>                plugin repository URL
#   --yes                       accept defaults, never prompt (CI)
#   --no-patch                  skip the Modio/ModioUGC compatibility patch
#   --no-color                  disable ANSI colour
#   --help
#
# Bash 3.2 compatible (the macOS system bash).

set -u

DEFAULT_BRANCH="development"
INSTALL_DIR_NAME="UEArtistPlugin"
REPO_HTTPS="https://github.com/MRSV-SPACE/UEArtistPlugin.git"
REPO_SSH="git@github.com:MRSV-SPACE/UEArtistPlugin.git"
PATCH_MARKER="Modio/ModioUGC compatibility patches"

# ---------------------------------------------------------------------------
# Re-exec from a temporary copy.
#
# Update replaces this file (git pull / checkout). bash reads a script
# incrementally, so a running copy must not live inside the repository. The
# copy is tiny and removed on exit.
# ---------------------------------------------------------------------------
if [ -z "${MRSV_TOOLKIT_ACTIVE:-}" ] && [ -f "$0" ] && [ -r "$0" ]; then
    _tmp="${TMPDIR:-/tmp}/mrsv-toolkit.$$.sh"
    if cp "$0" "$_tmp" 2>/dev/null; then
        chmod +x "$_tmp" 2>/dev/null || true
        MRSV_TOOLKIT_ACTIVE="$_tmp" MRSV_TOOLKIT_ORIGIN="$(cd "$(dirname "$0")" && pwd)" \
            exec bash "$_tmp" "$@"
    fi
fi

if [ -n "${MRSV_TOOLKIT_ACTIVE:-}" ]; then
    trap 'rm -f "$MRSV_TOOLKIT_ACTIVE" 2>/dev/null || true' EXIT
    SCRIPT_DIR="${MRSV_TOOLKIT_ORIGIN:-$(cd "$(dirname "$0")" && pwd)}"
else
    SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
fi

# ---------------------------------------------------------------------------
# Globals
# ---------------------------------------------------------------------------
MODE=""
PROJECT_ARG=""
ENGINE_ARG=""
BRANCH_ARG=""
REPO_ARG=""
ASSUME_YES=0
DO_PATCH=1
SHOW_HELP=0
NO_COLOR="${NO_COLOR:-}"

UPROJECT=""
PROJECT_DIR=""
ENGINE=""
REPO_URL=""
REPO_ROOT=""

# ---------------------------------------------------------------------------
# Output helpers
# ---------------------------------------------------------------------------
if [ -t 1 ] && [ -z "$NO_COLOR" ]; then
    C_BOLD="$(printf '\033[1m')"
    C_DIM="$(printf '\033[2m')"
    C_RED="$(printf '\033[31m')"
    C_YELLOW="$(printf '\033[33m')"
    C_GREEN="$(printf '\033[32m')"
    C_RESET="$(printf '\033[0m')"
else
    C_BOLD="" C_DIM="" C_RED="" C_YELLOW="" C_GREEN="" C_RESET=""
fi

say()  { printf '%s\n' "$*"; }
bold() { printf '%s%s%s\n' "$C_BOLD" "$*" "$C_RESET"; }
warn() { printf '%s%s%s\n' "$C_YELLOW" "warning: $*" "$C_RESET" >&2; }
ok()   { printf '%s%s%s\n' "$C_GREEN" "$*" "$C_RESET"; }
die()  { printf '%s%s%s\n' "$C_RED" "error: $*" "$C_RESET" >&2; exit 1; }

# ---------------------------------------------------------------------------
# Input helpers. curl | bash leaves stdin as a pipe; prompts must come from
# the terminal instead.
# ---------------------------------------------------------------------------
read_line() {
    if have_tty; then
        if [ -t 0 ]; then
            IFS= read -r "$1" || printf -v "$1" '%s' ""
        else
            IFS= read -r "$1" </dev/tty || printf -v "$1" '%s' ""
        fi
    else
        printf -v "$1" '%s' ""
    fi
}

read_secret() {
    if have_tty; then
        if [ -t 0 ]; then
            IFS= read -r -s "$1" || printf -v "$1" '%s' ""
        else
            IFS= read -r -s "$1" </dev/tty || printf -v "$1" '%s' ""
        fi
    else
        printf -v "$1" '%s' ""
    fi
    printf '\n' >&2
}

have_tty() {
    [ -t 0 ] && return 0
    { : </dev/tty; } 2>/dev/null
}

ask_yn() { # prompt default(y|n)
    local prompt="$1" def="$2" suffix ans
    if [ "$ASSUME_YES" -eq 1 ]; then
        [ "$def" = "y" ]
        return $?
    fi
    if [ "$def" = "y" ]; then suffix="[Y/n]"; else suffix="[y/N]"; fi
    printf '%s %s ' "$prompt" "$suffix" >&2
    read_line ans
    [ -n "$ans" ] || ans="$def"
    case "$ans" in
        y|Y|yes|YES) return 0 ;;
        *) return 1 ;;
    esac
}

ask_value() { # prompt default varname
    local prompt="$1" def="$2" var="$3" ans
    if [ "$ASSUME_YES" -eq 1 ]; then
        printf -v "$var" '%s' "$def"
        return 0
    fi
    if [ -n "$def" ]; then
        printf '%s [%s]: ' "$prompt" "$def" >&2
    else
        printf '%s: ' "$prompt" >&2
    fi
    read_line ans
    [ -n "$ans" ] || ans="$def"
    printf -v "$var" '%s' "$ans"
}

# ---------------------------------------------------------------------------
# Project discovery
# ---------------------------------------------------------------------------
has_uproject() {
    local f
    for f in "$1"/*.uproject; do
        [ -f "$f" ] && return 0
    done
    return 1
}

normalize_project_dir() {
    local input="$1"
    case "$input" in
        "~") input="$HOME" ;;
        "~/"*) input="$HOME/${input#~/}" ;;
    esac
    if [ -f "$input" ]; then
        case "$input" in
            *.uproject) (cd "$(dirname "$input")" && pwd); return $? ;;
            *) return 1 ;;
        esac
    fi
    if [ -d "$input" ]; then
        (cd "$input" && pwd)
        return 0
    fi
    return 1
}

pick_uproject_in_dir() { # dir -> chosen .uproject
    local dir="$1" f n=0 i=0 choice list
    list=""
    for f in "$dir"/*.uproject; do
        [ -f "$f" ] || continue
        n=$((n + 1))
        list="$list$f
"
    done
    [ "$n" -gt 0 ] || return 1
    if [ "$n" -eq 1 ]; then
        printf '%s\n' "$f"
        return 0
    fi

    say "Multiple .uproject files found in $dir:" >&2
    while IFS= read -r f; do
        [ -n "$f" ] || continue
        i=$((i + 1))
        say "  $i) $(basename "$f")" >&2
    done <<EOF
$list
EOF
    ask_value "Select project number" "1" choice
    case "$choice" in ''|*[!0-9]*) choice=1 ;; esac
    f="$(printf '%s' "$list" | sed -n "${choice}p")"
    [ -n "$f" ] || return 1
    printf '%s\n' "$f"
}

walk_up_project() {
    local dir="$PWD"
    while :; do
        if has_uproject "$dir"; then
            printf '%s\n' "$dir"
            return 0
        fi
        [ "$dir" = "/" ] && return 1
        dir="$(dirname "$dir")"
    done
}

read_engine_association() {
    [ -f "$1" ] || return 1
    sed -n 's/.*"EngineAssociation"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$1" | head -1
}

resolve_project() {
    local candidate="" assoc
    if [ -n "$UPROJECT" ] && [ -n "$PROJECT_DIR" ]; then
        return 0
    fi
    if [ -n "$PROJECT_ARG" ]; then
        candidate="$(normalize_project_dir "$PROJECT_ARG")" || \
            die "Not an Unreal project: $PROJECT_ARG"
    else
        candidate="$(walk_up_project)" || candidate=""
    fi

    while :; do
        if [ -z "$candidate" ]; then
            if [ "$ASSUME_YES" -eq 1 ]; then
                die "No .uproject found. Pass --project <dir>."
            fi
            say "No Unreal Engine project found in or above $PWD."
            ask_value "Path to your Unreal project directory" "" PROJECT_ARG
            [ -n "$PROJECT_ARG" ] || die "No project selected."
            candidate="$(normalize_project_dir "$PROJECT_ARG")" || {
                warn "Not an Unreal project: $PROJECT_ARG"
                candidate=""
                PROJECT_ARG=""
                continue
            }
        fi

        PROJECT_DIR="$candidate"
        UPROJECT="$(pick_uproject_in_dir "$PROJECT_DIR")" || {
            warn "No .uproject file in $PROJECT_DIR"
            candidate=""
            continue
        }

        if [ ! -d "$PROJECT_DIR/Source" ]; then
            die "$PROJECT_DIR has no Source/ folder. This plugin needs a C++ Unreal project."
        fi

        say ""
        bold "Project"
        say "  file:   $UPROJECT"
        say "  folder: $PROJECT_DIR"
        assoc="$(read_engine_association "$UPROJECT")"
        [ -n "$assoc" ] && say "  engine: $assoc (from EngineAssociation)"
        if ask_yn "Is this the project you want to use?" y; then
            return 0
        fi

        PROJECT_ARG=""
        candidate=""
        if [ "$ASSUME_YES" -eq 1 ]; then
            die "Project confirmation declined."
        fi
    done
}

# ---------------------------------------------------------------------------
# Engine discovery
# ---------------------------------------------------------------------------
engine_version_string() {
    local file="$1/Engine/Build/Build.version" major minor
    [ -f "$file" ] || return 1
    major="$(sed -n 's/.*"MajorVersion"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$file" | head -1)"
    minor="$(sed -n 's/.*"MinorVersion"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$file" | head -1)"
    [ -n "$major" ] || return 1
    printf '%s.%s\n' "$major" "$minor"
}

engine_candidates() {
    local assoc dat
    [ -n "$ENGINE_ARG" ] && printf '%s\n' "$ENGINE_ARG"
    [ -n "${UE_ENGINE_PATH:-}" ] && printf '%s\n' "$UE_ENGINE_PATH"

    dat="$HOME/Library/Application Support/Epic/UnrealEngineLauncher/LauncherInstalled.dat"
    if [ -f "$dat" ]; then
        grep -o '"InstallLocation"[[:space:]]*:[[:space:]]*"[^"]*"' "$dat" \
            | sed 's/.*"\([^"]*\)"$/\1/'
    fi

    assoc="$(read_engine_association "$UPROJECT")"
    case "$assoc" in
        ""|*[!0-9.]*) ;;
        *)
            printf '%s\n' "/Users/Shared/Epic Games/UE_$assoc"
            printf '%s\n' "/Applications/UE_$assoc"
            ;;
    esac
}

resolve_engine() {
    local list n choice e version assoc cached
    [ -n "$ENGINE" ] && return 0

    if [ -n "$ENGINE_ARG" ]; then
        ENGINE="$ENGINE_ARG"
        [ -f "$ENGINE/Engine/Build/Build.version" ] || \
            die "No Unreal Engine found at $ENGINE (missing Engine/Build/Build.version)."
    else
        cached="$(config_get engine 2>/dev/null || true)"
        list=""
        [ -n "$cached" ] && list="$cached
"
        list="$list$(engine_candidates)"
        list="$(printf '%s\n' "$list" | while IFS= read -r e; do
            [ -n "$e" ] || continue
            [ -f "$e/Engine/Build/Build.version" ] && printf '%s\n' "$e"
        done | awk '!seen[$0]++')"

        n="$(printf '%s\n' "$list" | sed '/^$/d' | wc -l | tr -d ' ')"
        if [ "$n" -eq 0 ]; then
            if [ "$ASSUME_YES" -eq 1 ]; then
                die "No Unreal Engine found. Pass --engine <path>."
            fi
            say "Could not find an Unreal Engine installation automatically."
            while :; do
                ask_value "Path to your Unreal Engine folder (contains Engine/)" "" ENGINE_ARG
                [ -n "$ENGINE_ARG" ] || die "No engine selected."
                if [ -f "$ENGINE_ARG/Engine/Build/Build.version" ]; then
                    ENGINE="$ENGINE_ARG"
                    break
                fi
                warn "No Unreal Engine at $ENGINE_ARG"
                ENGINE_ARG=""
            done
        elif [ "$n" -eq 1 ]; then
            ENGINE="$(printf '%s\n' "$list" | head -1)"
        else
            say "Found these Unreal Engine installations:"
            while IFS= read -r e; do
                [ -n "$e" ] || continue
                say "  $e ($(engine_version_string "$e"))"
            done <<EOF
$list
EOF
            ask_value "Path or number of the engine to use" "1" choice
            case "$choice" in
                ''|*[!0-9]*) ENGINE="$choice" ;;
                *) ENGINE="$(printf '%s\n' "$list" | sed -n "${choice}p")" ;;
            esac
            [ -n "$ENGINE" ] || die "Invalid engine selection."
            [ -f "$ENGINE/Engine/Build/Build.version" ] || die "No Unreal Engine at $ENGINE"
        fi
    fi

    ENGINE="$(cd "$ENGINE" && pwd)"
    version="$(engine_version_string "$ENGINE")"
    say ""
    bold "Unreal Engine"
    say "  folder:  $ENGINE"
    say "  version: $version"

    assoc="$(read_engine_association "$UPROJECT")"
    case "$assoc" in
        ""|*[!0-9.]*) ;;
        *)
            if [ "$version" != "$assoc" ] && [ "${version%.*}" != "$assoc" ]; then
                warn "Engine $version does not match EngineAssociation $assoc in the .uproject."
            fi
            ;;
    esac

    if ! ask_yn "Use this Unreal Engine installation?" y; then
        if [ "$ASSUME_YES" -eq 1 ]; then
            die "Engine confirmation declined."
        fi
        ENGINE=""
        while :; do
            ask_value "Path to your Unreal Engine folder (contains Engine/)" "" ENGINE_ARG
            [ -n "$ENGINE_ARG" ] || die "No engine selected."
            if [ -f "$ENGINE_ARG/Engine/Build/Build.version" ]; then
                ENGINE="$(cd "$ENGINE_ARG" && pwd)"
                version="$(engine_version_string "$ENGINE")"
                break
            fi
            warn "No Unreal Engine at $ENGINE_ARG"
            ENGINE_ARG=""
        done
    fi

    config_set engine "$ENGINE"
}

# ---------------------------------------------------------------------------
# Repository / branch
# ---------------------------------------------------------------------------
probe_repo() {
    if [ "$ASSUME_YES" -eq 1 ]; then
        GIT_TERMINAL_PROMPT=0 git ls-remote --heads "$1" >/dev/null 2>&1
    else
        git ls-remote --heads "$1" >/dev/null 2>&1
    fi
}

auth_guidance() {
    say ""
    bold "Could not read the plugin repository"
    say "Check that your Git account can access:"
    say "  $REPO_HTTPS"
    say ""
    say "macOS:"
    say "  - SSH:   ssh -T git@github.com   (add the key to GitHub Settings > SSH keys)"
    say "  - HTTPS: git config --global credential.helper osxkeychain"
    say "  - or run: gh auth login   (only if the GitHub CLI is installed)"
    say ""
}

resolve_repo() {
    local candidate cached
    [ -n "$REPO_URL" ] && return 0
    if [ -n "$REPO_ARG" ]; then
        REPO_URL="$REPO_ARG"
        probe_repo "$REPO_URL" || warn "Repository did not answer: $REPO_URL"
        return 0
    fi

    cached="$(config_get repo 2>/dev/null || true)"
    for candidate in "$cached" "$REPO_HTTPS" "$REPO_SSH"; do
        [ -n "$candidate" ] || continue
        if probe_repo "$candidate"; then
            REPO_URL="$candidate"
            return 0
        fi
    done

    auth_guidance
    if [ "$ASSUME_YES" -eq 1 ]; then
        return 1
    fi
    while :; do
        ask_value "Repository URL (leave empty to quit)" "$REPO_HTTPS" REPO_ARG
        [ -n "$REPO_ARG" ] || return 1
        if probe_repo "$REPO_ARG"; then
            REPO_URL="$REPO_ARG"
            return 0
        fi
        warn "Still could not read $REPO_ARG"
        REPO_ARG=""
    done
}

list_branches_full() {
    local branches=""
    if [ -n "$REPO_URL" ]; then
        branches="$(git ls-remote --heads "$REPO_URL" 2>/dev/null | sed -n 's#.*refs/heads/##p')"
    fi
    if [ -z "$branches" ] && [ -n "$REPO_ROOT" ] && [ -e "$REPO_ROOT/.git" ]; then
        branches="$(git -C "$REPO_ROOT" branch -r 2>/dev/null \
            | sed 's#^[[:space:]]*origin/##' | grep -v '^HEAD' || true)"
    fi
    printf '%s\n' "$branches" | sed '/^$/d' | sort -u
}

choose_branch() {
    local branches default n=0 choice line list
    branches="$(list_branches_full)"
    if [ -z "$branches" ]; then
        warn "No branches found."
        return 1
    fi

    if [ -n "$BRANCH_ARG" ]; then
        printf '%s\n' "$branches" | grep -qx "$BRANCH_ARG" || \
            warn "Branch '$BRANCH_ARG' is not in the remote branch list."
        printf '%s\n' "$BRANCH_ARG"
        return 0
    fi

    default="$(config_get branch 2>/dev/null || true)"
    [ -n "$default" ] || default="$DEFAULT_BRANCH"
    if ! printf '%s\n' "$branches" | grep -qx "$default"; then
        default="$(printf '%s\n' "$branches" | head -1)"
    fi

    if [ "$ASSUME_YES" -eq 1 ]; then
        printf '%s\n' "$default"
        return 0
    fi

    say "" >&2
    bold "Branch" >&2
    list="$branches"
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        n=$((n + 1))
        if [ "$line" = "$default" ]; then
            say "  $n) $line (default)" >&2
        else
            say "  $n) $line" >&2
        fi
    done <<EOF
$list
EOF
    choice="$(printf '%s\n' "$branches" | grep -n "^$default$" | cut -d: -f1)"
    [ -n "$choice" ] || choice=1
    ask_value "Select branch" "$choice" choice
    case "$choice" in ''|*[!0-9]*) choice=1 ;; esac
    line="$(printf '%s\n' "$branches" | sed -n "${choice}p")"
    [ -n "$line" ] || line="$default"
    printf '%s\n' "$line"
}

# ---------------------------------------------------------------------------
# Per-project config cache
# ---------------------------------------------------------------------------
config_file() {
    printf '%s/Saved/ArtistPlugin/config.ini\n' "$PROJECT_DIR"
}

config_get() {
    local file
    file="$(config_file)"
    [ -f "$file" ] || return 1
    sed -n "s/^$1=//p" "$file" | head -1
}

config_set() {
    local dir file tmp
    dir="$PROJECT_DIR/Saved/ArtistPlugin"
    file="$dir/config.ini"
    mkdir -p "$dir" || return 0
    tmp="$file.tmp.$$"
    if [ -f "$file" ]; then
        awk -v k="$1" -v v="$2" '
            BEGIN { done = 0 }
            index($0, k "=") == 1 { print k "=" v; done = 1; next }
            { print }
            END { if (!done) print k "=" v }
        ' "$file" > "$tmp" && mv "$tmp" "$file"
    else
        printf '%s=%s\n' "$1" "$2" > "$file"
    fi
}

# ---------------------------------------------------------------------------
# Python (required by the compatibility patch)
# ---------------------------------------------------------------------------
detect_python() {
    local candidate
    for candidate in python3 python; do
        command -v "$candidate" >/dev/null 2>&1 || continue
        if "$candidate" -c 'import sys; raise SystemExit(0 if sys.version_info[:2] >= (3, 8) else 1)' \
                >/dev/null 2>&1; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    return 1
}

python_guidance() {
    say ""
    bold "Python 3.8+ is required for the compatibility patch"
    say "macOS:"
    say "  xcode-select --install          # installs the Command Line Tools (includes python3)"
    say "  or download it from https://www.python.org/downloads/macos/"
    say ""
    say "Then run this script again, or re-run it with --no-patch to skip patching."
    say ""
}

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
target_for_project() {
    printf '%s/Plugins/%s\n' "$PROJECT_DIR" "$INSTALL_DIR_NAME"
}

check_plugin_collisions() {
    local name existing
    existing=""
    for name in Modio ModioUGC MRSVSpaceArtistPlugin; do
        if [ -e "$PROJECT_DIR/Plugins/$name" ]; then
            existing="$existing $name"
        fi
    done
    if [ -n "$existing" ]; then
        warn "This project already has:$existing under $PROJECT_DIR/Plugins."
        warn "Unreal cannot load two plugins with the same name; remove the old copy first."
        if ! ask_yn "Continue anyway?" n; then
            die "Aborted to avoid a plugin name collision."
        fi
    fi
}


is_git_repo() {
    [ -e "$1/.git" ]
}

installed_repo() {
    local target
    target="$(target_for_project)"
    if is_git_repo "$target"; then
        printf '%s\n' "$target"
        return 0
    fi
    if [ -n "$REPO_ROOT" ] && is_git_repo "$REPO_ROOT"; then
        printf '%s\n' "$REPO_ROOT"
        return 0
    fi
    return 1
}

ensure_env_ignored() {
    local gitignore="$PROJECT_DIR/.gitignore"
    [ -e "$PROJECT_DIR/.git" ] || return 0
    if git -C "$PROJECT_DIR" check-ignore -q .env 2>/dev/null; then
        return 0
    fi
    if ask_yn "Add .env to the project's .gitignore?" y; then
        printf '.env\n' >> "$gitignore"
        ok "Added .env to $gitignore"
    fi
}

setup_env() {
    local env_file="$PROJECT_DIR/.env" example="$REPO_ROOT/.env.example" key tmp
    if [ ! -f "$env_file" ] && [ -f "$example" ]; then
        cp "$example" "$env_file" || { warn "could not create $env_file"; return 0; }
        chmod 600 "$env_file" 2>/dev/null || true
        ok "Created $env_file"
        if [ "$ASSUME_YES" -eq 0 ] && ask_yn "Set your mod.io API key now?" y; then
            printf 'MODIO_API_KEY: '
            read_secret key
            if [ -n "$key" ]; then
                tmp="${TMPDIR:-/tmp}/mrsv-env.$$"
                awk -v k="$key" '
                    BEGIN { done = 0 }
                    /^MODIO_API_KEY=/ { print "MODIO_API_KEY=" k; done = 1; next }
                    { print }
                    END { if (!done) print "MODIO_API_KEY=" k }
                ' "$env_file" > "$tmp" && mv "$tmp" "$env_file"
                chmod 600 "$env_file" 2>/dev/null || true
                ok "Stored MODIO_API_KEY in $env_file"
            else
                warn "No key entered; edit $env_file later."
            fi
        fi
    elif [ -f "$env_file" ]; then
        say "Found existing $env_file (left untouched)."
    fi
    ensure_env_ignored
}

maybe_patch() {
    local patch_script="$REPO_ROOT/scripts/patch-modio.py" py
    if [ "$DO_PATCH" -eq 0 ]; then
        warn "Compatibility patches skipped (--no-patch)."
        return 0
    fi
    say ""
    bold "$PATCH_MARKER"
    say "This will edit:"
    say "  - Modio/ and ModioUGC/ source files (macOS SDK 26, -Werror, include case)"
    say "  - Config/DefaultGame.ini (exclude ModioUGC ActionRPG demo widgets from cook)"
    if ! ask_yn "Apply the patches?" y; then
        warn "Patches skipped. The macOS build will most likely fail."
        return 0
    fi
    if [ ! -f "$patch_script" ]; then
        warn "Patch script not found: $patch_script"
        return 1
    fi
    py="$(detect_python)" || { python_guidance; return 1; }
    say "Running $patch_script"
    "$py" "$patch_script" --project "$UPROJECT"
    return $?
}

generate_project_files() {
    say "Generating project files..."
    case "$(uname -s)" in
        Darwin)
            local tool="$ENGINE/Engine/Build/BatchFiles/Mac/GenerateProjectFiles.sh"
            if [ ! -x "$tool" ]; then
                warn "GenerateProjectFiles.sh not found in $ENGINE; skipping."
                return 0
            fi
            "$tool" "$UPROJECT"
            ;;
        *)
            warn "Project file generation is not supported on $(uname -s); skipping."
            ;;
    esac
}

# ---------------------------------------------------------------------------
# Actions
# ---------------------------------------------------------------------------
do_install() {
    local target branch

    resolve_project
    target="$(target_for_project)"

    if [ -e "$target" ]; then
        if is_git_repo "$target"; then
            say "Plugin is already installed at $target."
            if ask_yn "Run Update instead?" y; then
                do_update "$target"
                return $?
            fi
            say "Nothing to do."
            return 0
        fi
        die "Target exists but is not a git clone: $target (move it away first)."
    fi

    check_plugin_collisions

    resolve_repo || die "No plugin repository available."
    branch="$(choose_branch)" || die "No branch selected."
    resolve_engine

    mkdir -p "$PROJECT_DIR/Plugins" || die "Could not create $PROJECT_DIR/Plugins"

    say ""
    bold "Installing"
    say "  repository: $REPO_URL"
    say "  branch:     $branch"
    say "  target:     $target"
    if ! git clone --branch "$branch" --recurse-submodules "$REPO_URL" "$target"; then
        warn "Clone with submodules failed; retrying submodule initialisation separately."
        rm -rf "$target"
        git clone --branch "$branch" "$REPO_URL" "$target" || die "git clone failed."
        git -C "$target" submodule update --init --recursive || die "Submodule init failed."
    fi
    ok "Cloned into $target"

    REPO_ROOT="$target"
    config_set engine "$ENGINE"
    config_set repo "$REPO_URL"
    config_set branch "$branch"

    setup_env
    maybe_patch || warn "The compatibility patch step did not complete."

    if ask_yn "Generate IDE project files now?" y; then
        generate_project_files
    fi
    if ask_yn "Build the editor target now?" n; then
        do_rebuild
    fi

    say ""
    ok "Installation complete."
    say "Open the project: $UPROJECT"
}

do_update() {
    local repo="${1:-}" current dirty branch switch=0

    resolve_project

    if [ -z "$repo" ]; then
        repo="$(installed_repo)" || \
            die "No installation found at $(target_for_project). Run Install first."
    fi
    is_git_repo "$repo" || die "Not a git checkout: $repo"
    REPO_ROOT="$repo"

    resolve_repo || warn "Could not contact the remote; using locally known branches."
    resolve_engine

    current="$(git -C "$repo" rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
    if [ -n "$BRANCH_ARG" ]; then
        branch="$BRANCH_ARG"
        switch=1
    elif [ "$ASSUME_YES" -eq 1 ] && [ -n "$current" ]; then
        branch="$current"
    elif [ -n "$current" ] && ask_yn "Update '$current' from origin?" y; then
        branch="$current"
    else
        branch="$(choose_branch)" || die "No branch selected."
        switch=1
    fi
    if [ -n "$current" ] && [ "$branch" = "$current" ]; then
        switch=0
    fi

    dirty="$(git -C "$repo" status --porcelain --ignore-submodules=all 2>/dev/null || true)"
    if [ -n "$dirty" ]; then
        say ""
        bold "Local changes in $repo"
        printf '%s\n' "$dirty"
        if ask_yn "Stash them and continue?" y; then
            git -C "$repo" stash push -u -m "mrsv-installer $(date +%Y%m%d-%H%M%S)" || \
                die "git stash failed."
        elif ask_yn "Discard local changes?" n; then
            git -C "$repo" checkout -- . || die "git checkout failed."
        else
            die "Aborted; the working tree has local changes."
        fi
    fi

    say ""
    bold "Updating"
    say "  repository: $repo"
    say "  branch:     $branch"
    git -C "$repo" fetch --all --prune --tags || die "git fetch failed."

    if [ "$switch" -eq 1 ]; then
        git -C "$repo" checkout -B "$branch" "origin/$branch" || \
            die "Could not check out origin/$branch."
    else
        if ! git -C "$repo" merge --ff-only "origin/$branch"; then
            if ask_yn "Local branch has diverged. Reset to origin/$branch?" n; then
                git -C "$repo" reset --hard "origin/$branch" || die "git reset failed."
            else
                die "Update aborted."
            fi
        fi
    fi

    say "Re-syncing submodules..."
    git -C "$repo" submodule sync --recursive || warn "submodule sync reported an error."
    git -C "$repo" submodule foreach --recursive 'git reset --hard --quiet' || \
        warn "submodule reset reported an error."
    git -C "$repo" submodule update --init --recursive || die "Submodule update failed."

    config_set branch "$branch"
    maybe_patch || warn "The compatibility patch step did not complete."

    if ask_yn "Rebuild the editor target now?" n; then
        do_rebuild
    fi

    say ""
    ok "Update complete."
}

do_rebuild() {
    local name log_dir log code assoc

    resolve_project
    resolve_engine

    if pgrep -x UnrealEditor >/dev/null 2>&1; then
        die "Unreal Editor is running. Close it and run Rebuild again."
    fi

    # If the plugin submodules were updated outside the installer, the
    # compatibility patches may be missing. Detect and offer to apply them.
    if [ -z "$REPO_ROOT" ]; then
        REPO_ROOT="$(installed_repo 2>/dev/null || true)"
    fi
    if [ "$DO_PATCH" -eq 1 ] && [ -n "$REPO_ROOT" ] && [ -f "$REPO_ROOT/scripts/patch-modio.py" ]; then
        local py
        py="$(detect_python || true)"
        if [ -n "$py" ] && ! "$py" "$REPO_ROOT/scripts/patch-modio.py" --project "$UPROJECT" --check >/dev/null 2>&1; then
            warn "The Modio/ModioUGC compatibility patches are not applied."
            if ask_yn "Apply them before building?" y; then
                "$py" "$REPO_ROOT/scripts/patch-modio.py" --project "$UPROJECT" || \
                    die "Compatibility patch failed."
            fi
        fi
    fi

    name="$(basename "$UPROJECT" .uproject)"
    log_dir="$PROJECT_DIR/Saved/Logs"
    mkdir -p "$log_dir"
    log="$log_dir/ArtistPlugin-build-$(date +%Y%m%d-%H%M%S).log"

    export MODIO_DEVELOPMENT_MODE=1

    say ""
    bold "Building ${name}Editor"
    say "  engine:  $ENGINE"
    say "  project: $UPROJECT"
    say "  log:     $log"
    say ""

    case "$(uname -s)" in
        Darwin)
            "$ENGINE/Engine/Build/BatchFiles/Mac/Build.sh" \
                "${name}Editor" Mac Development \
                "-project=$UPROJECT" -WaitMutex -NoHotReload -Progress \
                2>&1 | tee "$log"
            code="${PIPESTATUS[0]}"
            ;;
        *)
            die "Rebuild is not supported on $(uname -s). Use rebuild.ps1 on Windows."
            ;;
    esac

    if [ "$code" -ne 0 ]; then
        die "Build failed (exit $code). See $log"
    fi

    if ! grep -Eqi 'MRSVSpaceArtistPlugin|MRSVSpaceEditorPlugin' "$log"; then
        warn "Build succeeded, but the plugin is not mentioned in the log."
        warn "Check that $UPROJECT enables MRSVSpaceArtistPlugin."
    fi

    say ""
    ok "Build complete."
    say "Log: $log"
}

# ---------------------------------------------------------------------------
# Menu / arguments
# ---------------------------------------------------------------------------
menu_select() {
    local target choice
    target="$(target_for_project)"
    say ""
    bold "MRSV*Space Artist Plugin"
    say "  project: $PROJECT_DIR"
    if is_git_repo "$target"; then
        say "  status:  installed at $target"
    else
        say "  status:  not installed in this project"
    fi
    say ""
    say "  1) Install"
    say "  2) Update"
    say "  3) Rebuild"
    say "  q) Quit"
    ask_value "Select an option" "1" choice
    case "$choice" in
        1|install) MODE=install ;;
        2|update) MODE=update ;;
        3|rebuild) MODE=rebuild ;;
        q|Q|quit) exit 0 ;;
        *) die "Invalid option: $choice" ;;
    esac
}

usage() {
    cat <<'EOF'
MRSV*Space Artist Plugin installer / updater / rebuilder

Usage: install.sh [install|update|rebuild] [options]

  install|update|rebuild      action (omit for the interactive menu)
  --project <dir|.uproject>   Unreal project
  --engine <dir>              Unreal Engine root (contains Engine/)
  --branch <name>             plugin branch (default: development)
  --repo <url>                plugin repository URL
  --yes                       accept defaults, never prompt (CI)
  --no-patch                  skip the Modio/ModioUGC compatibility patch
  --no-color                  disable ANSI colour
  --help
EOF
}

parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            install|update|rebuild) MODE="$1"; shift ;;
            --install) MODE=install; shift ;;
            --update) MODE=update; shift ;;
            --rebuild) MODE=rebuild; shift ;;
            --project|--engine|--branch|--repo)
                [ $# -ge 2 ] || die "Missing value for $1"
                case "$1" in
                    --project) PROJECT_ARG="$2" ;;
                    --engine) ENGINE_ARG="$2" ;;
                    --branch) BRANCH_ARG="$2" ;;
                    --repo) REPO_ARG="$2" ;;
                esac
                shift 2
                ;;
            --project=*) PROJECT_ARG="${1#*=}"; shift ;;
            --engine=*) ENGINE_ARG="${1#*=}"; shift ;;
            --branch=*) BRANCH_ARG="${1#*=}"; shift ;;
            --repo=*) REPO_ARG="${1#*=}"; shift ;;
            -y|--yes) ASSUME_YES=1; shift ;;
            --no-patch) DO_PATCH=0; shift ;;
            --no-color) NO_COLOR=1; shift ;;
            -h|--help) SHOW_HELP=1; shift ;;
            *) die "Unknown argument: $1" ;;
        esac
    done
}

main() {
    parse_args "$@"

    if [ "$SHOW_HELP" -eq 1 ]; then
        usage
        exit 0
    fi

    if [ -t 1 ] && [ -n "$NO_COLOR" ]; then
        C_BOLD="" C_DIM="" C_RED="" C_YELLOW="" C_GREEN="" C_RESET=""
    fi

    command -v git >/dev/null 2>&1 || die "git is required but was not found in PATH."

    say ""
    bold "MRSV*Space Artist Plugin"

    if [ -z "$MODE" ]; then
        resolve_project
        menu_select
    fi

    case "$MODE" in
        install) do_install ;;
        update) do_update ;;
        rebuild) do_rebuild ;;
        *) usage; exit 1 ;;
    esac
}

main "$@"
