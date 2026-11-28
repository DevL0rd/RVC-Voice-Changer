#!/usr/bin/env bash

UPDATE_ID="linux-rvc-voice-changer"
UPDATE_TITLE="RVC Voice Changer"
UPDATE_UNIT="$UPDATE_ID-update.service"
UPDATE_LOGIN_UNIT="$UPDATE_ID-login-update.service"
UPDATE_LIB_DIR="/usr/lib/$UPDATE_ID"
UPDATE_STATE_DIR="/var/lib/$UPDATE_ID"
UPDATE_LEGACY_HOOK="/etc/pacman.d/hooks/$UPDATE_ID-update.hook"
USER_STATE_DIR="$HOME/.local/state/$UPDATE_ID"
UPDATE_PENDING="$USER_STATE_DIR/update-pending"
UPDATE_USER_SOURCE="$USER_STATE_DIR/source"
UPDATE_USER_DIR="$HOME/.local/lib/$UPDATE_ID"
RVC_CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/Linux-RVC-Voice-Changer"
RVC_DATA_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/Linux-RVC-Voice-Changer"
RVC_RUNTIME_DIR="$RVC_DATA_DIR/runtime"
RVC_VENV_DIR="$RVC_DATA_DIR/venv"
RVC_ASSETS_DIR="$RVC_DATA_DIR/assets"
UPDATE_SOURCE_DIR="$RVC_DATA_DIR/source"
UPDATE_GIT_ENV=(GIT_TERMINAL_PROMPT=0 GIT_ASKPASS= GIT_SSH_COMMAND="ssh -o BatchMode=yes -o ConnectTimeout=15")
declare -A UPDATE_HOOKS=(
    [pacman]="$UPDATE_ID-update.hook /usr/share/libalpm/hooks/$UPDATE_ID-update.hook 644"
    [dnf]="$UPDATE_ID-update.actions /etc/dnf/libdnf5-plugins/actions.d/$UPDATE_ID-update.actions 644"
    [zypper]="$UPDATE_ID-update.zypp /usr/lib/zypp/plugins/commit/$UPDATE_ID-update 755"
    [apt-get]="$UPDATE_ID-update.apt /etc/apt/apt.conf.d/99$UPDATE_ID-update 644"
)
UPDATE_HOOK_FILE="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/$UPDATE_ID-update.hook"
RVC_OS_ID=$(. /etc/os-release && printf '%s' "$ID")
RVC_ATOMIC=false
if [[ -e /run/ostree-booted || $RVC_OS_ID == steamos ]]; then
    RVC_ATOMIC=true
fi

pacman_dependency_packages() {
    sed -n 's/^Target = //p' "$UPDATE_HOOK_FILE"
}

run_root() {
    if [[ $EUID -eq 0 ]]; then
        "$@"
    else
        sudo "$@"
    fi
}

package_manager() {
    local manager
    for manager in pacman dnf zypper apt-get; do
        if command -v "$manager" >/dev/null; then
            printf '%s\n' "$manager"
            return 0
        fi
    done
    return 1
}

user_unit_dir() {
    printf '%s\n' "${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
}

voice_models_dir() {
    python3 - "$RVC_CONFIG_DIR/config.json" "$RVC_DATA_DIR" "${1:-}" <<'PY'
import json
import os
import sys
from pathlib import Path

config, data_dir, checkout = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3]
settings = json.loads(config.read_text(encoding="utf-8")) if config.is_file() else {}
value = str(settings.get("models_dir") or "models")
path = Path(os.path.expandvars(os.path.expanduser(value)))
if checkout and path.is_absolute():
    real_path, real_checkout = Path(os.path.realpath(path)), Path(os.path.realpath(checkout))
    legacy = real_checkout / "models"
    if real_path == legacy or legacy in real_path.parents:
        settings["models_dir"] = str(Path("models") / real_path.relative_to(legacy))
        temporary = config.with_suffix(".tmp")
        temporary.write_text(json.dumps(settings, indent=2) + "\n", encoding="utf-8")
        temporary.chmod(0o600)
        temporary.replace(config)
        path = data_dir / settings["models_dir"]
        print(f"Changed models_dir in {config} from {value} to {path}", file=sys.stderr)
    elif real_path == real_checkout or real_checkout in real_path.parents:
        print(f"models_dir in {config} points into the checkout ({value}); move that folder out and update models_dir", file=sys.stderr)
print(path if path.is_absolute() else data_dir / path)
PY
}

enable_user_unit() {
    local checkout="$1" unit="$2" units
    units=$(user_unit_dir)
    mkdir -p "$units"
    sed "s|@UPDATER_DIR@|$UPDATE_USER_DIR|g" "$checkout/packaging/$unit.in" >"$units/$unit"
    systemctl --user daemon-reload
    systemctl --user enable "$unit" >/dev/null 2>&1
}

disable_user_unit() {
    local unit
    unit="$(user_unit_dir)/$1"
    [[ -e $unit ]] || return 0
    systemctl --user disable "$1" >/dev/null 2>&1 || true
    rm -f "$unit"
    systemctl --user daemon-reload
}

remove_legacy_hook() {
    [[ -e $UPDATE_LEGACY_HOOK ]] || return 0
    run_root rm -f "$UPDATE_LEGACY_HOOK"
    local directory
    directory=$(dirname "$UPDATE_LEGACY_HOOK")
    if [[ -z $(ls -A "$directory") ]] && ! pacman -Qoq "$directory" >/dev/null 2>&1; then
        run_root rmdir "$directory"
    fi
}

install_update_hooks() {
    local checkout="$1" update_source="$2" owner="$3" manager="$4" source target mode
    read -r source target mode <<<"${UPDATE_HOOKS[$manager]}"
    run_root install -Dm755 "$checkout/packaging/system-update" "$UPDATE_LIB_DIR/system-update"
    run_root install -Dm644 "$checkout/packaging/lib.sh" "$UPDATE_LIB_DIR/lib.sh"
    run_root install -Dm644 "$checkout/packaging/$UPDATE_ID-update.hook" "$UPDATE_LIB_DIR/$UPDATE_ID-update.hook"
    run_root install -Dm"$mode" "$checkout/packaging/$source" "$target"
    if [[ $manager == pacman ]] && grep -qa 'NetworkAccess' /usr/lib/libalpm.so.*; then
        run_root sed -i '/^Exec = /a NetworkAccess = allowed' "$target"
    fi
    printf '%s\n%s\n' "$update_source" "$owner" | run_root install -Dm644 /dev/stdin "$UPDATE_STATE_DIR/source"
    run_root rm -f "$UPDATE_STATE_DIR/update-failed"
    run_root "$UPDATE_LIB_DIR/system-update" --record-built
    remove_legacy_hook
}

install_user_updater() {
    local checkout="$1" update_source="$2"
    install -Dm755 "$checkout/packaging/system-update" "$UPDATE_USER_DIR/system-update"
    install -Dm644 "$checkout/packaging/lib.sh" "$UPDATE_USER_DIR/lib.sh"
    install -Dm644 "$checkout/packaging/$UPDATE_ID-update.hook" "$UPDATE_USER_DIR/$UPDATE_ID-update.hook"
    mkdir -p "$USER_STATE_DIR"
    printf '%s\n%s\n' "$update_source" "$(id -un)" >"$UPDATE_USER_SOURCE"
    rm -f "$USER_STATE_DIR/update-failed"
    "$UPDATE_USER_DIR/system-update" --record-built
    if $RVC_ATOMIC; then
        enable_user_unit "$checkout" "$UPDATE_LOGIN_UNIT"
    else
        enable_user_unit "$checkout" "$UPDATE_UNIT"
    fi
}

update_source_url() {
    local checkout="$1" url rest
    url=$(git -C "$checkout" remote get-url origin 2>/dev/null) || return 1
    case $url in
    git@*:*)
        rest=${url#git@}
        url="https://${rest/://}"
        ;;
    ssh://git@*) url="https://${url#ssh://git@}" ;;
    esac
    printf '%s\n' "$url"
}

prepare_update_source() {
    local checkout="$1" url branch
    [[ $checkout -ef $UPDATE_SOURCE_DIR ]] && return 0
    if ! url=$(update_source_url "$checkout"); then
        echo "$checkout has no origin remote to keep an update copy of $UPDATE_TITLE from."
        exit 1
    fi
    echo "Keeping a copy of $UPDATE_TITLE in $UPDATE_SOURCE_DIR for updates..."
    if ! git -C "$UPDATE_SOURCE_DIR" rev-parse --git-dir >/dev/null 2>&1; then
        rm -rf "$UPDATE_SOURCE_DIR"
        mkdir -p "$(dirname "$UPDATE_SOURCE_DIR")"
        if ! env "${UPDATE_GIT_ENV[@]}" git clone --quiet --recurse-submodules "$url" "$UPDATE_SOURCE_DIR"; then
            echo "Could not clone $url into $UPDATE_SOURCE_DIR."
            exit 1
        fi
        return 0
    fi
    git -C "$UPDATE_SOURCE_DIR" remote set-url origin "$url"
    branch=$(git -C "$UPDATE_SOURCE_DIR" symbolic-ref --short HEAD)
    if ! env "${UPDATE_GIT_ENV[@]}" git -C "$UPDATE_SOURCE_DIR" fetch --quiet origin; then
        echo "Could not fetch $url into $UPDATE_SOURCE_DIR."
        exit 1
    fi
    git -C "$UPDATE_SOURCE_DIR" checkout --quiet --force -B "$branch" "origin/$branch"
    env "${UPDATE_GIT_ENV[@]}" git -C "$UPDATE_SOURCE_DIR" submodule update --init --recursive --quiet
}

remove_update_source() {
    [[ -d $UPDATE_SOURCE_DIR ]] || return 0
    rm -rf "$UPDATE_SOURCE_DIR"
    rmdir --ignore-fail-on-non-empty "$(dirname "$UPDATE_SOURCE_DIR")"
}

register_system_updates() {
    local checkout="$1" aur="$2" manager
    if [[ $aur == true ]] || ! git -C "$checkout" rev-parse --git-dir >/dev/null 2>&1; then
        unregister_system_updates
        return 0
    fi
    if $RVC_ATOMIC; then
        prepare_update_source "$checkout"
        echo "Registering $UPDATE_TITLE to update at login after system updates..."
        install_user_updater "$checkout" "$UPDATE_SOURCE_DIR"
        return 0
    fi
    if ! manager=$(package_manager); then
        echo "No supported package manager to hook updates into. Update with: git pull && ./install.sh"
        unregister_system_updates
        return 0
    fi
    prepare_update_source "$checkout"
    echo "Registering $UPDATE_TITLE with system updates..."
    install_update_hooks "$checkout" "$UPDATE_SOURCE_DIR" "$(id -un)" "$manager"
    install_user_updater "$checkout" "$UPDATE_SOURCE_DIR"
}

remove_system_update_files() {
    local entry source target mode
    for entry in "${UPDATE_HOOKS[@]}"; do
        read -r source target mode <<<"$entry"
        if [[ -e $target ]]; then
            run_root rm -f "$target"
        fi
    done
    remove_legacy_hook
    if [[ -e $UPDATE_STATE_DIR || -e $UPDATE_LIB_DIR ]]; then
        run_root rm -rf "$UPDATE_STATE_DIR" "$UPDATE_LIB_DIR"
    fi
}

remove_user_update_files() {
    disable_user_unit "$UPDATE_UNIT"
    disable_user_unit "$UPDATE_LOGIN_UNIT"
    rm -rf "$UPDATE_USER_DIR"
    rm -f "$UPDATE_PENDING" "$UPDATE_USER_SOURCE" "$USER_STATE_DIR/update-failed" "$USER_STATE_DIR/update.log" "$USER_STATE_DIR/built-inputs" "$USER_STATE_DIR/update.lock"
    rmdir --ignore-fail-on-non-empty "$USER_STATE_DIR" 2>/dev/null || true
}

unregister_system_updates() {
    remove_system_update_files
    remove_user_update_files
    remove_update_source
}

remove_installed_runtime() {
    rm -rf "$RVC_RUNTIME_DIR" "$RVC_VENV_DIR" "$RVC_ASSETS_DIR" "$RVC_DATA_DIR"/.runtime.*
    if [[ -d $RVC_DATA_DIR/models ]]; then
        rmdir --ignore-fail-on-non-empty "$RVC_DATA_DIR/models"
    fi
    if [[ -d $RVC_DATA_DIR ]]; then
        rmdir --ignore-fail-on-non-empty "$RVC_DATA_DIR"
    fi
}

notification_runner() {
    "$@"
}

send_notification() {
    local title=$1 body=$2 icon=$3 hints=$4 timeout=$5 error
    if ! error=$(notification_runner gdbus call --session --dest org.freedesktop.Notifications --object-path /org/freedesktop/Notifications \
        --method org.freedesktop.Notifications.Notify "$UPDATE_TITLE" 0 "$icon" "$title" "$body" '[]' "$hints" "$timeout" 2>&1 >/dev/null); then
        printf '%s: could not send the "%s" desktop notification: %s\n' "$UPDATE_ID" "$title" "$error" >&2
    fi
    return 0
}

notify_updated() {
    rm -f "$UPDATE_PENDING"
    send_notification "$UPDATE_TITLE updated" "$1" system-software-update '{}' 10000
}

notify_update_failed() {
    send_notification "$UPDATE_TITLE update failed" \
        "The automatic update after a system update failed, so $UPDATE_TITLE may be broken. Read the log in $2, then run ./install.sh in $1 to retry." \
        dialog-error "{'urgency': <byte 2>}" 0
}

notify_update_skipped() {
    send_notification "$UPDATE_TITLE update skipped" \
        "The last automatic update failed for the current system and sources, so it was not tried again and $UPDATE_TITLE may be broken. Read the log in $2, then run ./install.sh in $1 to retry." \
        dialog-error "{'urgency': <byte 2>}" 0
}
