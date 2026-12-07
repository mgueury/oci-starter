#!/usr/bin/env bash

if [[ "${PROJECT_DIR:-}" == "" ]]; then
    echo "ERROR: PROJECT_DIR not set" >&2
    exit 1
fi

TARGET_DIR="$PROJECT_DIR/target"

# -- cleanup_destroyed_project -----------------------------------------------
cleanup_destroyed_project() {
    local directory response
    local destroy_archive=""
    local terraform_cache="$PROJECT_DIR/src/terraform/.terraform"
    local directories=()

    if [[ -e "$TARGET_DIR" || -L "$TARGET_DIR" ]]; then
        echo "ERROR: Cleanup requires target to be absent." >&2
        return 1
    fi

    for directory in "$PROJECT_DIR"/target.*; do
        [[ -d "$directory" && ! -L "$directory" ]] || continue
        if [[ "$destroy_archive" == "" && ${directory##*/} =~ ^target\.[0-9]{8}-[0-9]{6}$ ]]; then
            destroy_archive="$directory"
        else
            directories+=("$directory")
        fi
    done
    if [[ "$destroy_archive" == "" ]]; then
        echo "ERROR: No timestamped destroy archive found. Run ./starter.sh destroy first." >&2
        return 1
    fi

    if [[ -d "$terraform_cache" && ! -L "$terraform_cache" &&
          ! -L "$PROJECT_DIR/src" && ! -L "$PROJECT_DIR/src/terraform" ]]; then
        directories+=("$terraform_cache")
    fi
    # Keep one destroy archive until the other removals succeed so cleanup can be retried.
    directories+=("$destroy_archive")

    echo "The following directories will be deleted:"
    for directory in "${directories[@]}"; do
        printf '  %q\n' "${directory#"$PROJECT_DIR"/}"
    done
    printf 'Do you want to proceed? (yes/no) '
    if ! IFS= read -r response || [[ "$response" != yes ]]; then
        printf '\nCleanup cancelled.\n'
        return 1
    fi

    if [[ -e "$TARGET_DIR" || -L "$TARGET_DIR" ]]; then
        printf '\nERROR: Cleanup stopped because target now exists.\n' >&2
        return 1
    fi
    for directory in "${directories[@]}"; do
        if [[ "$directory" == "$terraform_cache" &&
              ( -L "$PROJECT_DIR/src" || -L "$PROJECT_DIR/src/terraform" ) ]]; then
            echo "ERROR: The Terraform cache path now traverses a symlink." >&2
            return 1
        fi
        [[ -d "$directory" && ! -L "$directory" ]] || continue
        rm -rf -- "$directory" || return 1
    done
    printf '\nCleanup complete.\n'
}

cleanup_destroyed_project
