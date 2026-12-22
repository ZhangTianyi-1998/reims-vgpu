#!/usr/bin/env bash
# Exercise the batched queries and their failure handling without a package database.
set -euo pipefail
helper="$(dirname "$0")/read-msys2-package-metadata.sh"
mode=ok

pacman() {
    case "$*" in
        '-Qo -- /clang64/bin/a.dll /clang64/bin/local.dll /clang64/bin/b.dll')
            echo '/clang64/bin/a.dll is owned by same-package 2:1.0-3'
            echo 'error: No package owns /clang64/bin/local.dll' >&2
            echo '/clang64/bin/b.dll is owned by same-package 2:1.0-3'
            case $mode in
                query-failure) echo 'error: invalid local database' >&2; return 2 ;;
                wrong-status) return 0 ;;
            esac
            return 1
            ;;
        '-Ql -- same-package')
            echo 'same-package /clang64/bin/a.dll'
            echo 'same-package /clang64/share/licenses/example/'
            echo 'same-package /clang64/share/licenses/example/<LICENSE> text'
            if [[ $mode == list-failure ]]; then
                echo 'error: failed to read package file list' >&2
                return 1
            fi
            ;;
        *)
            printf 'Unexpected pacman invocation: %s\n' "$*" >&2
            return 255
            ;;
    esac
}

read_metadata() (
    source "$helper" "$@"
)

paths=(/clang64/bin/a.dll /clang64/bin/local.dll /clang64/bin/b.dll)
expected=$'owned\t/clang64/bin/a.dll\tsame-package\t2:1.0-3\nunowned\t/clang64/bin/local.dll\nowned\t/clang64/bin/b.dll\tsame-package\t2:1.0-3\nlicense\tsame-package\t/clang64/share/licenses/example/<LICENSE> text'
actual=$(read_metadata "${paths[@]}")
if [[ $actual != "$expected" ]]; then
    printf 'Metadata did not match:\n%s\n' "$actual" >&2
    exit 1
fi
[[ -z $(read_metadata) ]]
for mode in query-failure wrong-status list-failure; do
    if read_metadata "${paths[@]}" >/dev/null 2>&1; then
        printf 'Accepted an unexpected pacman failure: %s\n' "$mode" >&2
        exit 1
    fi
done
printf 'MSYS2 package metadata checks passed\n'
