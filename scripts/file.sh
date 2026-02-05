#!/usr/bin/env bash
# Based on raine/tmux-file-picker (MIT).

CURRENT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$CURRENT_DIR/.envs"

_select_zoxide_dir() {
    if ! command -v zoxide >/dev/null 2>&1; then
        echo "Error: Required command 'zoxide' not found. Please install it." >&2
        exit 1
    fi

    local zoxide_preview_cmd='ls -ap --color=always {}'
    if command -v tree >/dev/null 2>&1; then
        zoxide_preview_cmd='tree -C {} | head -n 30'
    fi

    local dirs
    dirs=$(zoxide query -l | eval "$TMUX_FZF_BIN $TMUX_FZF_OPTIONS --multi --reverse --preview \"$zoxide_preview_cmd\"" || true)
    echo "$dirs"
}

main() {
    if [[ -z "${TMUX-}" ]]; then
        echo "Error: This script must be run inside a tmux session." >&2
        exit 1
    fi

    local pane_id
    local pane_dir
    local pane_pid
    pane_id=$(tmux display-message -p '#{pane_id}')
    pane_dir=$(tmux display-message -p '#{pane_current_path}')
    pane_pid=$(tmux display-message -p '#{pane_pid}')

    local use_git_root=false
    local use_zoxide=false
    local dir_only=false
    local select_directories=false
    local path_arg="${TMUX_FZF_FILE_PATH:-}"

    [[ -n "${TMUX_FZF_FILE_GIT_ROOT:-}" ]] && use_git_root=true
    [[ -n "${TMUX_FZF_FILE_ZOXIDE:-}" ]] && use_zoxide=true
    [[ -n "${TMUX_FZF_FILE_DIR_ONLY:-}" ]] && dir_only=true
    [[ -n "${TMUX_FZF_FILE_DIRECTORIES:-}" ]] && select_directories=true

    if $use_zoxide && [[ -n "$path_arg" ]]; then
        echo "Error: TMUX_FZF_FILE_ZOXIDE cannot be used with TMUX_FZF_FILE_PATH." >&2
        exit 1
    fi

    if $dir_only && ! $use_zoxide; then
        echo "Error: TMUX_FZF_FILE_DIR_ONLY can only be used with TMUX_FZF_FILE_ZOXIDE." >&2
        exit 1
    fi

    local search_dirs=()

    if $use_zoxide; then
        local zoxide_output
        zoxide_output=$(_select_zoxide_dir)
        [[ -z "$zoxide_output" ]] && exit 0
        while IFS= read -r line; do
            [[ -n "$line" ]] && search_dirs+=("$line")
        done <<< "$zoxide_output"
    else
        local search_dir="${path_arg:-$pane_dir}"

        if [[ ! "$search_dir" = /* ]]; then
            search_dir="$pane_dir/$search_dir"
        fi

        local realpath_cmd="realpath"
        [[ "$OSTYPE" == "darwin"* ]] && realpath_cmd="grealpath"

        if command -v "$realpath_cmd" >/dev/null 2>&1; then
            search_dir=$("$realpath_cmd" -m "$search_dir")
        fi
        search_dirs=("$search_dir")
    fi

    for dir in "${search_dirs[@]}"; do
        if [[ ! -d "$dir" ]]; then
            echo "Error: Directory '$dir' does not exist." >&2
            exit 1
        fi
    done

    local at_prefix_mode=false
    if pgrep -P "$pane_pid" -f ".*claude.*|node.*gemini|codex" >/dev/null; then
        at_prefix_mode=true
    fi

    local git_root
    git_root=$(git rev-parse --show-toplevel 2>/dev/null || true)
    if $use_git_root && [[ -z "$git_root" ]]; then
        echo "Error: TMUX_FZF_FILE_GIT_ROOT is set, but not inside a git repository." >&2
        exit 1
    fi

    if $dir_only; then
        local output_str=""
        if $at_prefix_mode; then
            printf -v output_str "@%s " "${search_dirs[@]}"
        else
            local escaped_paths=()
            for dir in "${search_dirs[@]}"; do
                local escaped
                printf -v escaped "%q" "$dir"
                escaped_paths+=("$escaped")
            done
            output_str=$(printf "%s " "${escaped_paths[@]}")
        fi
        tmux send-keys -t "$pane_id" "$output_str"
        exit 0
    fi

    local fd_cmd
    if command -v fd >/dev/null 2>&1; then
        fd_cmd="fd"
    elif command -v fdfind >/dev/null 2>&1; then
        fd_cmd="fdfind"
    else
        echo "Error: Required command 'fd' or 'fdfind' not found. Please install it." >&2
        exit 1
    fi

    local fd_flags
    local preview_cmd
    if $select_directories; then
        fd_flags="${TMUX_FILE_PICKER_FD_FLAGS:--H --follow --type d --exclude .git}"
        if command -v tree >/dev/null 2>&1; then
            preview_cmd='tree -C {} | head -n 30'
        else
            preview_cmd='ls -ap --color=always {}'
        fi
        FZF_DEFAULT_OPTS="$FZF_DEFAULT_OPTS --header='Select directories.'"
    else
        fd_flags="${TMUX_FILE_PICKER_FD_FLAGS:--H --follow --type f --exclude .git}"
        if command -v bat >/dev/null 2>&1; then
            preview_cmd="bat --style=numbers --color=always {}"
        elif command -v batcat >/dev/null 2>&1; then
            preview_cmd="batcat --style=numbers --color=always {}"
        else
            preview_cmd="cat {}"
        fi
        FZF_DEFAULT_OPTS="$FZF_DEFAULT_OPTS --header='Select files.'"
    fi

    # Toggle git ignore with alt-i
    # -I: no-ignore (show files ignored by .gitignore, but still exclude .git dir)
    local fd_flags_ignore="$fd_flags -I"

    local header_normal header_ignore
    if $select_directories; then
        header_normal="Select directories."
        header_ignore="Select directories. [no-ignore]"
    else
        header_normal="Select files."
        header_ignore="Select files. [no-ignore]"
    fi

    # Use temp file to track toggle state
    local toggle_state_file
    toggle_state_file=$(mktemp)
    echo "0" > "$toggle_state_file"

    local selected_files_str
    if [[ ${#search_dirs[@]} -eq 1 ]]; then
        # Properly escape the directory path for shell interpolation
        local escaped_dir
        printf -v escaped_dir "%q" "${search_dirs[0]}"
        local fd_normal="cd $escaped_dir && $fd_cmd $fd_flags"
        local fd_ignore="cd $escaped_dir && $fd_cmd $fd_flags_ignore"
        selected_files_str=$(cd "${search_dirs[0]}" && $fd_cmd $fd_flags | eval "$TMUX_FZF_BIN $TMUX_FZF_OPTIONS --multi --reverse --preview \"$preview_cmd\" \
            --bind \"alt-i:transform:if [ \\\$(cat $toggle_state_file) = 0 ]; then echo 1 > $toggle_state_file; echo 'reload($fd_ignore)+change-header($header_ignore)'; else echo 0 > $toggle_state_file; echo 'reload($fd_normal)+change-header($header_normal)'; fi\"" || true)
    else
        # Properly quote each directory path to handle spaces and meta-characters
        local search_dirs_str
        printf -v search_dirs_str "%q " "${search_dirs[@]}"
        local fd_normal="$fd_cmd $fd_flags $search_dirs_str"
        local fd_ignore="$fd_cmd $fd_flags_ignore $search_dirs_str"
        selected_files_str=$($fd_cmd $fd_flags "${search_dirs[@]}" | eval "$TMUX_FZF_BIN $TMUX_FZF_OPTIONS --multi --reverse --preview \"$preview_cmd\" \
            --bind \"alt-i:transform:if [ \\\$(cat $toggle_state_file) = 0 ]; then echo 1 > $toggle_state_file; echo 'reload($fd_ignore)+change-header($header_ignore)'; else echo 0 > $toggle_state_file; echo 'reload($fd_normal)+change-header($header_normal)'; fi\"" || true)
    fi

    rm -f "$toggle_state_file"

    if [[ -z "$selected_files_str" ]]; then
        if ! $use_zoxide; then
            exit 0
        fi
    fi

    local selected_files=()
    while IFS= read -r line; do
        if [[ -n "$line" ]]; then
            selected_files+=("$line")
        fi
    done <<<"$selected_files_str"

    local relative_paths=()

    if $use_zoxide || [[ -n "$path_arg" ]]; then
        if [[ ${#selected_files[@]} -eq 0 ]]; then
            relative_paths=("${search_dirs[@]}")
        elif [[ ${#search_dirs[@]} -eq 1 ]]; then
            relative_paths=("${selected_files[@]/#/${search_dirs[0]}\/}")
        else
            relative_paths=("${selected_files[@]}")
        fi
    else
        local search_dir="${search_dirs[0]}"
        local base_dir_for_relativization=""

        if $use_git_root; then
            base_dir_for_relativization="$git_root"
        fi

        if [[ -n "$base_dir_for_relativization" ]]; then
            local realpath_cmd="realpath"
            [[ "$OSTYPE" == "darwin"* ]] && realpath_cmd="grealpath"
            local full_paths=("${selected_files[@]/#/$search_dir\/}")

            while IFS= read -r line; do
                if [[ -n "$line" ]]; then
                    relative_paths+=("$line")
                fi
            done < <("$realpath_cmd" --relative-to="$base_dir_for_relativization" "${full_paths[@]}")
        else
            relative_paths=("${selected_files[@]}")
        fi
    fi

    local files_oneline
    if $at_prefix_mode; then
        printf -v files_oneline "@%s " "${relative_paths[@]}"
    else
        local escaped_paths=()
        for path in "${relative_paths[@]}"; do
            printf -v escaped_path "%q" "$path"
            escaped_paths+=("$escaped_path")
        done
        files_oneline=$(printf "%s " "${escaped_paths[@]}")
    fi

    tmux send-keys -t "$pane_id" "$files_oneline"
}

main "$@"
