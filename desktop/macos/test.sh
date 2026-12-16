#!/bin/bash
# 核心测试 + 隔离控制器端到端演练。
# 演练使用 Tests/fixtures/controller.py（假 mihomo 控制器，Unix Socket），
# 不触碰真实 Clash、不改系统代理、不发真实外网请求。
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p out

xcrun swiftc Sources/{Antigravity,ClashTakeover,DirectLink,GoogleExit,GuardCore,IntranetGuard,Mihomo,Monitor,Shell}.swift \
    Tests/main.swift -o out/guard-tests

if [ "$#" -eq 0 ]; then
    out/guard-tests
    exit 0
fi

SOCKET="$(mktemp -u /tmp/clash-guard-exercise.XXXXXX.sock)"
LOG="$(mktemp /tmp/clash-guard-antigravity.XXXXXX.log)"
python3 Tests/fixtures/controller.py "$SOCKET" &
CONTROLLER=$!
cleanup() {
    kill "$CONTROLLER" 2>/dev/null || true
    wait "$CONTROLLER" 2>/dev/null || true
    rm -f "$SOCKET" "$LOG"
}
trap cleanup EXIT
for _ in $(seq 1 50); do
    [ -S "$SOCKET" ] && break
    sleep 0.1
done
out/guard-tests --exercise-socket "$SOCKET" "$LOG"
