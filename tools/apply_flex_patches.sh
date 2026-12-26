#!/usr/bin/env bash
# 按 Makefile 规定顺序给 libflex/FLEX 打本地补丁（幂等、可重复调用、并发安全）。
#
# 为什么不用 `git apply --check || git apply --reverse --check`：
# 1) Makefile 会被解析多次（make clean package、子 make、多架构子 make），
#    后面的补丁（如 flex-detail-trace）会改动前面补丁相邻的上下文行，导致
#    前序补丁的 --reverse --check 失败，误判成「未应用」并中止构建。
# 2) 并行子 make 同时解析时，`--check` 与 `apply` 之间存在竞态。
#
# 这里改为：
# - mkdir 原子目录锁串行化同一工作副本上的所有补丁操作；
# - 每个补丁用「只由它引入、后续补丁不改、位于指定文件」的标记行判重；
# - 无标记时才 --check + apply，应用后再次核对标记；任一步失败均非零退出。

set -u

FLEX_DIR="${1:-}"
if [ -z "$FLEX_DIR" ] || [ ! -d "$FLEX_DIR/Classes" ]; then
    echo "apply_flex_patches: invalid FLEX submodule directory: '${FLEX_DIR}'" >&2
    exit 1
fi
# 统一规范化为当前 shell 的 POSIX 绝对路径，避免 Windows Git Bash 传入反斜杠路径影响 find/rmdir。
FLEX_DIR="$(cd "$FLEX_DIR" && pwd)"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOCK_DIR="$FLEX_DIR/.flex-patch.lock"

# 原子目录锁：macOS 没有 flock，mkdir 在所有目标平台都是原子的。
LOCK_HELD=0
for _ in $(seq 1 250); do
    if mkdir "$LOCK_DIR" 2>/dev/null; then
        LOCK_HELD=1
        break
    fi
    # 兜底清理异常中断残留的锁目录（超过 5 分钟才视为陈旧）。
    if [ -d "$LOCK_DIR" ] && [ -z "$(find "$LOCK_DIR" -prune -mmin -5 2>/dev/null)" ]; then
        rmdir "$LOCK_DIR" 2>/dev/null || true
    fi
    sleep 0.2
done
if [ "$LOCK_HELD" -ne 1 ]; then
    echo "apply_flex_patches: timed out waiting for lock $LOCK_DIR" >&2
    exit 1
fi
trap 'rmdir "$LOCK_DIR" 2>/dev/null || true' EXIT
trap 'exit 1' INT TERM HUP

apply_one() {
    patch_name="$1"
    rel_target="$2"
    marker="$3"
    patch_path="$SCRIPT_DIR/$patch_name"
    target_path="$FLEX_DIR/$rel_target"

    if [ ! -f "$patch_path" ]; then
        echo "apply_flex_patches: missing patch file: $patch_path" >&2
        exit 1
    fi

    if [ -f "$target_path" ] && LC_ALL=C grep -qF -- "$marker" "$target_path"; then
        return 0
    fi

    if git -C "$FLEX_DIR" apply --check "$patch_path" 2>/dev/null; then
        if git -C "$FLEX_DIR" apply "$patch_path" && \
           [ -f "$target_path" ] && LC_ALL=C grep -qF -- "$marker" "$target_path"; then
            return 0
        fi
    fi

    echo "apply_flex_patches: FAILED applying $patch_name (marker missing in $rel_target)" >&2
    exit 1
}

apply_one "flex-batch-add.patch" \
    "Classes/ObjectExplorers/FLEXObjectExplorerViewController.m" \
    '[self flexpatchSetupBatchAdd];'
apply_one "flex-snapshot-nil-fix.patch" \
    "Classes/ViewHierarchy/FLEXHierarchyViewController.m" \
    'if (self.snapshotViewController) {'
apply_one "flex-hierarchy-layout.patch" \
    "Classes/ViewHierarchy/TreeExplorer/FLEXHierarchyTableViewController.m" \
    'self.carousel.items = @[@"Full Hierarchy", @"Views at Tap"];'
apply_one "flex-snapshot-texture-i18n.patch" \
    "Classes/ViewHierarchy/SnapshotExplorer/FHSView.m" \
    'static CGFloat FHSClampedSnapshotScale(CGSize size) {'
apply_one "flex-global-ad-scout.patch" \
    "Classes/ExplorerInterface/FLEXExplorerViewController.m" \
    'NSStringFromSelector(@selector(globalAdsButtonTapped:)):     toolbar.globalAdsItem,'
apply_one "flex-network-monitor.patch" \
    "Classes/Toolbar/FLEXExplorerToolbar.h" \
    '/// Toolbar item for the network monitor (FlexPatch).'
apply_one "flex-swipe-back.patch" \
    "Classes/Core/Controllers/FLEXNavigationController.m" \
    'self.interactivePopGestureRecognizer.delegate = self;'
apply_one "flex-preview-safety.patch" \
    "Classes/ObjectExplorers/FLEXObjectExplorer.m" \
    'NSClassFromString(@"FLEXingRuleBridge") != Nil &&'
apply_one "flex-class-detail-safety.patch" \
    "Classes/Utility/Runtime/Objc/FLEXTypeEncodingParser.m" \
    'len > scan.string.length - scan.scanLocation) {'
apply_one "flex-metadata-safety.patch" \
    "Classes/ObjectExplorers/FLEXObjectExplorer.m" \
    'if (superclass && class_getInstanceMethod(superclass, [obj likelyGetter]) != NULL) {'
apply_one "flex-protocol-safety.patch" \
    "Classes/Utility/Runtime/Objc/Reflection/FLEXProtocol.m" \
    '- (NSArray *)flexProperties:(objc_property_t *)properties count:(unsigned int)count onClass:(Class)cls {'
apply_one "flex-detail-trace.patch" \
    "Classes/ObjectExplorers/FLEXObjectExplorerFactory.m" \
    'void FLEXPatchDetailTrace(NSString *event, NSString *detail) {'
apply_one "flex-carousel-safety.patch" \
    "Classes/Core/Views/Carousel/FLEXScopeCarousel.m" \
    'layout.estimatedItemSize = CGSizeZero;'

exit 0
