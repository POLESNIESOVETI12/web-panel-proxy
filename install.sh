#!/usr/bin/env bash
# GitHub installer entry point for WEB PANEL PROXY.
set -Eeuo pipefail
umask 077

REPOSITORY="https://github.com/POLESNIESOVETI12/web-panel-proxy.git"

die() { printf 'Ошибка: %s\n' "$*" >&2; exit 1; }
usage() { printf 'Использование: bash install.sh [vX.Y.Z]\nБез аргументов устанавливается последний стабильный релиз.\n'; }

git_release() {
    GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=/bin/false \
        GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_COUNT=0 \
        git -c credential.helper= "$@"
}

main() {
    local ref tags install_dir
    if [[ $# == 1 && ( "$1" == --help || "$1" == -h ) ]]; then
        usage
        return
    fi
    [[ $# -le 1 ]] || { usage >&2; exit 1; }
    ref="${1:-${WEB_PANEL_PROXY_REF:-}}"
    if [[ -n "$ref" && ! "$ref" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        die 'Укажите стабильный тег в формате vX.Y.Z, например v3.0.3.'
    fi
    [[ ${EUID:-1} -eq 0 ]] || die 'Запустите установщик от root.'

    if ! command -v git >/dev/null 2>&1; then
        export DEBIAN_FRONTEND=noninteractive
        apt-get -o DPkg::Lock::Timeout=600 update
        apt-get -o DPkg::Lock::Timeout=600 install -y --no-install-recommends git ca-certificates
    fi

    if [[ -z "$ref" ]]; then
        tags="$(git_release ls-remote --tags --refs "$REPOSITORY" 'v[0-9]*')" ||
            die 'Не удалось прочитать список релизов GitHub.'
        ref="$(printf '%s\n' "$tags" | awk -F/ '$3 ~ /^v[0-9]+\.[0-9]+\.[0-9]+$/ {print $3}' | sort -V | tail -n 1)"
        [[ -n "$ref" ]] || die 'На GitHub не найдено стабильных релизов.'
    fi

    printf 'WEB PANEL PROXY %s — загрузка с GitHub…\n' "$ref"
    install_dir="$(mktemp -d "${TMPDIR:-/var/tmp}/web-panel-proxy-install.XXXXXX")"
    # Expand the quoted path when setting the EXIT trap, while it is in scope.
    trap "rm -rf -- $(printf '%q' "$install_dir")" EXIT
    git_release -c init.defaultBranch=main init -q "$install_dir"
    git_release -C "$install_dir" fetch --quiet --no-tags --depth 1 "$REPOSITORY" "refs/tags/$ref" ||
        die "Не удалось скачать тег $ref. Проверьте версию и доступ к GitHub."
    git_release -C "$install_dir" checkout --quiet --detach FETCH_HEAD
    [[ -s "$install_dir/install-final.sh" ]] ||
        die "Тег $ref не содержит полный установщик."
    bash "$install_dir/install-final.sh"
}

main "$@"
