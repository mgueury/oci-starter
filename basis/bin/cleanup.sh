#!/usr/bin/env bash

if [[ "${PROJECT_DIR:-}" == "" ]]; then
    echo "ERROR: PROJECT_DIR not set" >&2
    exit 1
fi

PROJECT_DIR=$(cd -- "$PROJECT_DIR" && pwd -P) || exit 1
TARGET_DIR="$PROJECT_DIR/target"

find_development_caches() {
    local path
    local roots=() depth=()
    if [[ "$1" == direct ]]; then
        depth=(-maxdepth 0)
    fi
    shift
    for path in "$@"; do
        if [[ -e "$path" ]] && ! path_has_symlink "$path"; then
            roots+=("$path")
        fi
    done
    [[ ${#roots[@]} -gt 0 ]] || return 0

    find "${roots[@]}" "${depth[@]}" \
        \( -type d \( -name .git -o -name .terraform -o -name .venv -o -name venv \) -prune \) -o \
        \( -type d \( -name node_modules -o -name __pycache__ -o -name .pytest_cache \
            -o -name .mypy_cache -o -name .ruff_cache -o -path '*/.angular/cache' \
            -o \( -name target -exec bash -c 'test -f "${1%/*}/pom.xml"' bash {} \; \) \
            -o \( \( -name .gradle -o -name build \) -exec bash -c \
                'test -f "${1%/*}/build.gradle" || test -f "${1%/*}/build.gradle.kts"' bash {} \; \) \
        \) -prune -print0 \) -o \( -type f -name '*.pyc' -print0 \)
}

scan_project_caches() {
    local root="$1"
    shift
    find_development_caches recursive "$@" || return 1
    find_development_caches direct \
        "$root"/{node_modules,__pycache__,.pytest_cache,.mypy_cache,.ruff_cache,.angular/cache,.gradle,build,target} \
        "$root"/*.pyc
}

path_has_symlink() {
    local path="$1"
    while [[ -n "$path" ]]; do
        [[ ! -L "$path" ]] || return 0
        path=${path%/*}
    done
    return 1
}

remove_cleanup_path() {
    local path="$1" type="$2"
    if path_has_symlink "$path"; then
        printf 'ERROR: Cleanup path now traverses a symlink: %q\n' "$path" >&2
        return 1
    fi
    if [[ "$type" == directory && -d "$path" ]]; then
        rm -rf -- "$path" || return 1
    elif [[ "$type" == file && -f "$path" ]]; then
        rm -f -- "$path" || return 1
    fi
}

cleanup_project() (
    local path response cache_list disk_usage size_kb
    local destroy_archive=""
    local terraform_cache="$PROJECT_DIR/src/terraform/.terraform"
    local paths=() file_paths=()

    if [[ -e "$TARGET_DIR" || -L "$TARGET_DIR" ]]; then
        echo "ERROR: Cleanup requires target to be absent." >&2
        return 1
    fi

    for path in "$PROJECT_DIR"/target.*; do
        [[ -d "$path" && ! -L "$path" ]] || continue
        if [[ "$destroy_archive" == "" && ${path##*/} =~ ^target\.[0-9]{8}-[0-9]{6}$ ]]; then
            destroy_archive="$path"
        else
            paths+=("$path")
        fi
    done
    if [[ -d "$terraform_cache" ]] && ! path_has_symlink "$terraform_cache"; then
        paths+=("$terraform_cache")
    fi

    cache_list=$(mktemp "${TMPDIR:-/tmp}/oci-starter-cleanup.XXXXXXXX") || return 1
    trap 'rm -f -- "$cache_list"' EXIT
    scan_project_caches "$PROJECT_DIR" "$PROJECT_DIR"/{src,bin} > "$cache_list" || return 1
    if [[ -n "${OCI_STARTER_APP_DIR:-}" && "$PROJECT_DIR" == "$OCI_STARTER_APP_DIR/.starter" ]]; then
        scan_project_caches "$OCI_STARTER_APP_DIR" "$OCI_STARTER_APP_DIR"/{app,src,db,ui} >> "$cache_list" || return 1
    fi
    while IFS= read -r -d '' path; do
        if [[ "$path" == *.pyc ]]; then
            file_paths+=("$path")
        else
            paths+=("$path")
        fi
    done < "$cache_list"

    # Remove the last destroy archive after the other paths, if one exists.
    if [[ -n "$destroy_archive" ]]; then
        paths+=("$destroy_archive")
    fi
    if [[ ${#file_paths[@]} -eq 0 && ${#paths[@]} -eq 0 ]]; then
        echo "Nothing to clean up."
        return 0
    fi

    echo "The following files and directories will be deleted:"
    for path in "${file_paths[@]}" "${paths[@]}"; do
        printf '  %q\n' "$path"
    done
    if disk_usage=$(du -skc -- "${file_paths[@]}" "${paths[@]}"); then
        IFS=$' \t' read -r size_kb _ <<< "${disk_usage##*$'\n'}"
        printf 'Estimated disk space to free: %s KB\n' "$size_kb"
    else
        echo 'Estimated disk space to free: unavailable'
    fi
    printf 'Do you want to proceed? (yes/no or y/n) '
    if ! IFS= read -r response || [[ "$response" != yes && "$response" != y ]]; then
        printf '\nCleanup cancelled.\n'
        return 1
    fi

    if [[ -e "$TARGET_DIR" || -L "$TARGET_DIR" ]]; then
        printf '\nERROR: Cleanup stopped because target now exists.\n' >&2
        return 1
    fi
    for path in "${file_paths[@]}"; do
        remove_cleanup_path "$path" file || return 1
    done
    for path in "${paths[@]}"; do
        remove_cleanup_path "$path" directory || return 1
    done
    printf '\nCleanup complete.\n'
)

cleanup_project
