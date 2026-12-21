#!/bin/bash
set -eu
umask 077
build=$(cd "${1:?usage: bash run.sh BUILD_DIRECTORY NEW_LOG_DIRECTORY}" && pwd -P)
mkdir "${2:?missing NEW_LOG_DIRECTORY}"
logs=$(cd "$2" && pwd -P)
unset VGMTL_ENABLE
export VGMTL_LOG=1
cp "$build/build.txt" "$logs/"
{
    date -u
    sw_vers
    cd "$build"
    shasum -a 256 control/triangle {cli.bundle,triangle.app}/Contents/{Info.plist,MacOS/triangle}
} > "$logs/guest.txt"
cli="$build/cli.bundle/Contents/MacOS/triangle"
cmp "$cli" "$build/triangle.app/Contents/MacOS/triangle"

incomplete=0
status=0
VGMTL_ENABLE=1 "$build/control/triangle" > "$logs/control.log" 2>&1 || status=$?
printf 'control exit=%d\n' "$status" > "$logs/results.txt"
if (( status > 1 )); then incomplete=1; fi
for mode in unset 1; do
    args=(-n -W)
    if [[ $mode == 1 ]]; then
        export VGMTL_ENABLE=1
        if /usr/bin/open 2>&1 | grep -q -- '--env'; then
            args+=(--env VGMTL_ENABLE=1)
        fi
    fi
    status=0
    "$cli" > "$logs/cli-$mode.log" 2>&1 || status=$?
    printf 'cli-%s exit=%d\n' "$mode" "$status" >> "$logs/results.txt"
    if (( status > 1 )); then incomplete=1; fi
    status=0
    /usr/bin/open "${args[@]}" "$build/triangle.app" --args "$logs/app-$mode.log" \
        > "$logs/open-$mode.log" 2>&1 || status=$?
    printf 'open-%s exit=%d\n' "$mode" "$status" >> "$logs/results.txt"
    if (( status != 0 )); then incomplete=1; fi
done

for context in cli app; do
    for mode in unset 1; do
        file="$logs/$context-$mode.log"
        printf '%s-%s\n' "$context" "$mode" >> "$logs/results.txt"
        if [[ -f $file ]] && grep -qx "context=$context VGMTL_ENABLE=$mode" "$file" &&
            grep -Eq '^probe_exit=[01]$' "$file"; then
            grep -E '^(selector=|registryID|probe_exit=|Inside |Outside )' "$file" >> "$logs/results.txt"
        else
            printf 'INCOMPLETE or wrong environment\n' >> "$logs/results.txt"
            incomplete=1
        fi
    done
done
exit "$incomplete"
