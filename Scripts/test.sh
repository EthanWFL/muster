#!/usr/bin/env bash
# 在只装了 Command Line Tools（没有 Xcode）的机器上跑 swift test。
# CLT 自带 Swift Testing，但 SwiftPM 不会自动加 -F 和 rpath，这里手动补上。
# 使用完整 Xcode 时由 SwiftPM 选择对应测试运行时。
set -euo pipefail

DEV=/Library/Developer/CommandLineTools/Library/Developer
F="$DEV/Frameworks"
L="$DEV/usr/lib"

cd "$(dirname "$0")/.."

# 默认测试不显示真实窗口、不激活应用；只有显式 MUSTER_UI_TESTS=1 且串行运行时才启用真窗口验收。
if [[ "${MUSTER_UI_TESTS:-}" == "1" ]]; then
    case " $* " in
        *" --no-parallel "*) ;;
        *)
            echo "MUSTER_UI_TESTS=1 requires --no-parallel (real windows must run serially on an isolated desktop)." >&2
            exit 2
            ;;
    esac
    export MUSTER_UI_TESTS_ARMED=1
    echo "MUSTER_UI_TESTS=1: real-window UI acceptance enabled; windows will be shown." >&2
else
    unset MUSTER_UI_TESTS_ARMED
fi

if [[ "$(xcode-select -p)" != "/Library/Developer/CommandLineTools" ]]; then
    exec swift test "$@"
fi
exec swift test \
  -Xswiftc -F -Xswiftc "$F" \
  -Xlinker -F -Xlinker "$F" \
  -Xlinker -rpath -Xlinker "$F" \
  -Xlinker -rpath -Xlinker "$L" \
  "$@"
