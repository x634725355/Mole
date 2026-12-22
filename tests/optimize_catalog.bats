#!/usr/bin/env bats

load helpers/common

setup_file() {
    mole_test_setup_project_root
}

@test "optimize exposes no manual memory purge task (#1309)" {
	run env PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/optimize/catalog.sh"
source "$PROJECT_ROOT/lib/optimize/tasks.sh"

for action in "${MOLE_OPTIMIZE_ACTIONS[@]}"; do
    [[ "$action" != "memory_pressure_relief" ]] || exit 1
done
if declare -F is_memory_pressure_high > /dev/null 2>&1; then
    exit 2
fi
if declare -F opt_memory_pressure_relief > /dev/null 2>&1; then
    exit 3
fi
if command grep -nE '(^|[^[:alnum:]_])(/usr/sbin/)?purge([[:space:]]|$)' "$PROJECT_ROOT/lib/optimize/tasks.sh"; then
    exit 4
fi
EOF

	[ "$status" -eq 0 ] || return 1
}

@test "default optimize never rebuilds LaunchServices" {
    # `lsregister -r -f` re-registered every app and extension on each run:
    # a running Network Extension VPN (Karing, Shadowrocket) was read as
    # reinstalled and its tunnel dropped, and Siri / Apple Intelligence
    # re-indexed every app at high CPU. `-gc` alone prunes nothing on
    # current macOS, so the task was removed rather than reduced.
    run env PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/optimize/catalog.sh"

optimize_catalog_handler_for cache_refresh >/dev/null
if optimize_catalog_handler_for launch_services_rebuild >/dev/null 2>&1; then
    echo "LaunchServices rebuild is still registered"
    exit 1
fi
matched=$(grep -rnE '"\$lsregister"[^#]*[[:space:]]-r[[:space:]]' "$PROJECT_ROOT/lib" "$PROJECT_ROOT/bin" || true)
if [[ -n "$matched" ]]; then
    echo "a code path still passes lsregister -r: $matched"
    exit 1
fi
EOF

    [[ "$status" -eq 0 ]] || { echo "$output"; return 1; }
}

@test "default optimize catalog never restarts Dock (#1300)" {
    run env PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/optimize/catalog.sh"

optimize_catalog_handler_for cache_refresh >/dev/null
if optimize_catalog_handler_for dock_refresh >/dev/null 2>&1; then
    echo "Dock refresh is still registered"
    exit 1
fi
if grep -nE 'killall[[:space:]]+Dock' "$PROJECT_ROOT/lib/optimize/tasks.sh"; then
    echo "Optimize still terminates Dock"
    exit 1
fi
EOF

    [[ "$status" -eq 0 ]] || { echo "$output"; return 1; }
}

@test "optimize catalog preserves the complete public task contract" {
    run env PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/optimize/catalog.sh"

expected=$(cat <<'CONTRACT'
cache_refresh|opt_cache_refresh|访达缓存刷新|Finder Cache Refresh|刷新快速查看缩略图和图标服务缓存|true
saved_state_cleanup|opt_saved_state_cleanup|应用状态清理|App State Cleanup|删除超过 30 天的应用保存状态|true
fix_broken_configs|opt_fix_broken_configs|损坏配置修复|Broken Config Repair|修复损坏的偏好设置文件|true
network_optimization|opt_network_optimization|网络缓存刷新|Network Cache Refresh|刷新 DNS 缓存|true
sqlite_vacuum|opt_sqlite_vacuum|数据库优化|Database Optimization|压缩邮件、Safari 和信息的 SQLite 数据库（应用正在运行时跳过）|true
prevent_network_dsstore|opt_prevent_network_dsstore|阻止访达写入 .DS_Store|Prevent Finder .DS_Store|设置持久的访达偏好，停止在 SMB/AFP/NFS 和 USB 卷上写入 .DS_Store|true
legacy_overrides_audit|opt_legacy_overrides_audit|旧版覆盖项|Legacy Overrides|移除旧调整工具留下的隐藏 App Nap 和磁盘映像验证覆盖项|true
network_stack_optimize|opt_network_stack_optimize|网络栈刷新|Network Stack Refresh|刷新路由表和 ARP 缓存以解决网络问题|true
disk_permissions_repair|opt_disk_permissions_repair|权限修复|Permission Repair|修复用户目录权限问题|true
spotlight_index_optimize|opt_spotlight_index_optimize|Spotlight 优化|Spotlight Optimization|搜索变慢时重建索引（智能检测）|true
spotlight_orphan_rules_cleanup|opt_prune_spotlight_orphan_rules|Spotlight 孤立规则|Spotlight Orphan Rules|移除已卸载应用的 Spotlight 搜索规则|true
periodic_maintenance|opt_periodic_maintenance|定期维护|Periodic Maintenance|若已过期则运行 macOS 每日/每周/每月维护脚本|true
shared_file_list_repair|opt_shared_file_list_repair|共享文件列表|Shared File Lists|修复损坏的访达个人收藏和最近文稿|true
disk_verify|opt_disk_verify|磁盘健康|Disk Health|验证文件系统完整性|true
login_items_audit|opt_login_items_audit|登录项|Login Items Audit|检查登录项中的损坏条目|true
quarantine_cleanup|opt_quarantine_cleanup|隔离数据库清理|Quarantine Database Cleanup|清除 Gatekeeper 下载跟踪记录|true
launch_agents_cleanup|opt_launch_agents_cleanup|启动代理清理|Launch Agents Cleanup|报告二进制文件已不存在的 LaunchAgents|true
notification_cleanup|opt_notification_cleanup|通知|Notifications|清理过期已送达通知以减小数据库体积|true
coreduet_cleanup|opt_coreduet_cleanup|使用数据|Usage Data|清理过期的使用跟踪数据|true
CONTRACT
)

actual=""
for ((index = 0; index < ${#MOLE_OPTIMIZE_ACTIONS[@]}; index++)); do
    printf -v row '%s|%s|%s|%s|%s|%s' \
        "${MOLE_OPTIMIZE_ACTIONS[$index]}" \
        "${MOLE_OPTIMIZE_HANDLERS[$index]}" \
        "${MOLE_OPTIMIZE_HEALTH_NAMES[$index]}" \
        "${MOLE_OPTIMIZE_WHITELIST_NAMES[$index]}" \
        "${MOLE_OPTIMIZE_DESCRIPTIONS[$index]}" \
        "${MOLE_OPTIMIZE_SAFE_VALUES[$index]}"
    actual+="${actual:+$'\n'}$row"
done

[[ "$actual" == "$expected" ]] || { diff -u <(printf '%s\n' "$expected") <(printf '%s\n' "$actual"); exit 1; }
optimize_catalog_validate || exit 1
EOF

    [[ "$status" -eq 0 ]] || { echo "$output"; return 1; }
}

@test "optimize catalog resolves handler and display ownership together" {
    run env PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/optimize/catalog.sh"

[[ "$(optimize_catalog_handler_for cache_refresh)" == "opt_cache_refresh" ]] || exit 1
[[ "$(optimize_catalog_health_name_for cache_refresh)" == "访达缓存刷新" ]] || exit 1
if optimize_catalog_health_name_for unknown_action; then
    exit 1
fi
EOF

    [[ "$status" -eq 0 ]] || { echo "$output"; return 1; }
}

@test "health JSON preserves the exact optimization contract" {
    run env PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/check/health_json.sh"

contract_hash=$(
    generate_health_json |
        sed -n '/  "optimizations": \[/,$p' |
        shasum -a 256 |
        awk '{print $1}'
)
expected_hash="18f8c4bdd57b83ba60e32c90e76661d0f359fac3a14af3ba4b6d0b04f9663d3d"
if [[ "$contract_hash" != "$expected_hash" ]]; then
    echo "health optimization contract hash: expected $expected_hash, got $contract_hash"
    exit 1
fi
EOF

    [[ "$status" -eq 0 ]] || { echo "$output"; return 1; }
}

@test "optimize whitelist preserves every public task label and action" {
    run env HOME="$BATS_TEST_TMPDIR/home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/manage/whitelist.sh"

contract_hash=$(get_optimize_whitelist_items | shasum -a 256 | awk '{print $1}')
expected_hash="dd847a5ef1c88ce56526b5dfda7d7c459db4259641e038a9778fe9e1461e6376"
if [[ "$contract_hash" != "$expected_hash" ]]; then
    echo "优化白名单 contract hash: expected $expected_hash, got $contract_hash"
    exit 1
fi
EOF

    [[ "$status" -eq 0 ]] || { echo "$output"; return 1; }
}

@test "optimize catalog rejects duplicate identities and unsafe tasks" {
    run env PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail

if /bin/bash --noprofile --norc < <(
    awk '!changed && /opt_cache_refresh/ {sub(/opt_cache_refresh/, "opt_saved_state_cleanup"); changed=1} {print}' \
        "$PROJECT_ROOT/lib/optimize/catalog.sh"
); then
    echo "duplicate handler passed validation"
    exit 1
fi

if /bin/bash --noprofile --norc < <(
    awk '!changed && / true$/ {sub(/ true$/, " false"); changed=1} {print}' \
        "$PROJECT_ROOT/lib/optimize/catalog.sh"
); then
    echo "unsafe task passed validation"
    exit 1
fi
EOF

    [[ "$status" -eq 0 ]] || { echo "$output"; return 1; }
    [[ "$output" == *"重复的优化任务处理函数: opt_saved_state_cleanup"* ]] || return 1
    [[ "$output" == *"优化任务不能自动执行: cache_refresh"* ]] || return 1
}

@test "optimize catalog resolves handlers by exact action id" {
    run env PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/optimize/catalog.sh"

if ! handler=$(optimize_catalog_handler_for spotlight_orphan_rules_cleanup); then
    echo "known action did not resolve"
    exit 1
fi
[[ "$handler" == "opt_prune_spotlight_orphan_rules" ]] || exit 1
if optimize_catalog_handler_for unknown_action; then
    echo "unknown action resolved"
    exit 1
fi
EOF

    [[ "$status" -eq 0 ]] || { echo "$output"; return 1; }
}

@test "optimization task module implements every catalog handler" {
    run env HOME="$BATS_TEST_TMPDIR/home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/optimize/tasks.sh"

[[ ${#MOLE_OPTIMIZE_ACTIONS[@]} -eq 19 ]] || exit 1
for handler in "${MOLE_OPTIMIZE_HANDLERS[@]}"; do
    if ! declare -F "$handler" >/dev/null; then
        echo "missing handler: $handler"
        exit 1
    fi
done
EOF

    [[ "$status" -eq 0 ]] || { echo "$output"; return 1; }
}

@test "optimize catalog consumers can be sourced repeatedly" {
    run env HOME="$BATS_TEST_TMPDIR/home" PROJECT_ROOT="$PROJECT_ROOT" /bin/bash --noprofile --norc <<'EOF'
set -euo pipefail
source "$PROJECT_ROOT/lib/core/common.sh"
source "$PROJECT_ROOT/lib/optimize/tasks.sh"
source "$PROJECT_ROOT/lib/optimize/tasks.sh"
source "$PROJECT_ROOT/lib/check/health_json.sh"
source "$PROJECT_ROOT/lib/check/health_json.sh"

declare -F execute_optimization >/dev/null || exit 1
declare -F generate_health_json >/dev/null || exit 1
EOF

    [[ "$status" -eq 0 ]] || { echo "$output"; return 1; }
}
