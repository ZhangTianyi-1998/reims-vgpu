#!/usr/bin/env bash
# Run the workflow's actual resolver with a local Git reference advertisement.
# The test uses Python 3 and PyYAML to read the workflow.
set -euo pipefail
workflow="$(dirname "$0")/../../../.gitea/workflows/windows-runtime-preview.yml"
resolver="$("${PYTHON:-python3}" - "$workflow" <<'PY'
import sys
import yaml

with open(sys.argv[1], encoding="utf-8") as file:
    steps = yaml.safe_load(file)["jobs"]["resolve"]["steps"]
print(next(step["run"] for step in steps if step.get("id") == "refs"))
PY
)"

tip=1111111111111111111111111111111111111111
master=2222222222222222222222222222222222222222
wire2=d9c9bbb7e87844d1a1981440c10e453c6eda56a9
tag=refs/tags/build/wire2-graphics-compat-1
runtime_ref=refs/heads/intel-vm-suspend
master_ref=refs/heads/master
export GITHUB_REPOSITORY=reims-go/reims-vgpu GITHUB_SERVER_URL=https://example.test
export GITHUB_OUTPUT=/dev/stdout

git() {
    [[ $1 == ls-remote && $2 == --exit-code && $3 == "$GITHUB_SERVER_URL/$GITHUB_REPOSITORY.git" ]] || return 1
    case $4 in
        refs/heads/intel-vm-suspend) printf '%s\t%s\n' "$tip" "$4" ;;
        refs/heads/master) printf '%s\t%s\n' "$master" "$4" ;;
        refs/tags/build/wire2-graphics-compat-1)
            [[ -n "$direct" ]] || return 2
            printf '%s\t%s\n' "$direct" "$4"
            if [[ -n "$peeled" && ${5:-} == "$4^{}" ]]; then
                printf '%s\t%s^{}\n' "$peeled" "$4"
            fi ;;
        *) return 2 ;;
    esac
}

# event, workflow ref, triggering SHA, requested SHA, tag object, peeled commit, expected runtime
check() {
    local GITHUB_EVENT_NAME=$1 GITHUB_REF=$2 GITHUB_SHA=$3 REQUESTED_COMMIT=$4 direct=$5 peeled=$6 expected=$7
    local result status
    set +e
    result=$(eval "$resolver" 2>&1)
    status=$?
    set -e
    if [[ $expected == reject ]]; then
        if [[ $status -ne 0 ]]; then return; fi
    elif [[ $status -eq 0 && "$result" == *"runtime=$expected"$'\n'"packaging=$master"* ]]; then
        return
    fi
    printf 'Unexpected resolution for %s %s (requested %s), expected %s: %s\n' "$1" "$2" "$4" "$expected" "$result" >&2
    exit 1
}

check push              "$runtime_ref" "$tip"    ""          ""        ""       "$tip"
check workflow_dispatch "$master_ref"  "$master" ""          ""        ""       "$tip"
check workflow_dispatch "$master_ref"  "$master" "$tip"      ""        ""       "$tip"
check workflow_dispatch "$master_ref"  "$master" "$wire2"    "$wire2"  ""       "$wire2"
check workflow_dispatch "$master_ref"  "$master" "$wire2"    "$master" "$wire2" "$wire2"
check workflow_dispatch "$master_ref" "$master" "89ea5866ac5eefafd96266f0293161cb7048e8ea" "$wire2" "" reject
check workflow_dispatch "$master_ref"  "$master" "$wire2"    ""        ""       reject
check workflow_dispatch "$master_ref"  "$master" "$wire2"    "$tip"    ""       reject
check workflow_dispatch "$master_ref"  "$master" "$wire2"    "$master" "$tip"   reject
check workflow_dispatch "$master_ref"  "$master" "$master"   "$wire2"  ""       reject
check workflow_dispatch "$master_ref"  "$master" "$tag"      "$wire2"  ""       reject
check workflow_dispatch "$runtime_ref" "$tip"    "$wire2"    "$wire2"  ""       reject
check push              "$runtime_ref" "$wire2"  "$wire2"    "$wire2"  ""       reject
echo 'Gitea runtime preview ref checks passed'
