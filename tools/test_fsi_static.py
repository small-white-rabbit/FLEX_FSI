#!/usr/bin/env python3
"""Static integration checks for FSI v1 source wiring."""
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
checks = {
    "protocol source": ROOT / "Shared/Startup/FLEXingStartupProtocol.m",
    "store source": ROOT / "Shared/Startup/FLEXingStartupStore.m",
    "probe source": ROOT / "Patches/Startup/FLEXingStartupProbe.m",
    "manager UI": ROOT / "FLEXingManager/StartupExplorer/FLEXingStartupExplorerController.m",
    "report builder": ROOT / "Shared/Startup/FLEXingStartupReportBuilder.m",
}
for label, path in checks.items():
    assert path.is_file(), f"missing {label}: {path}"

makefile = (ROOT / "Makefile").read_text()
for path in [
    "Shared/Startup/FLEXingStartupProtocol.m",
    "Shared/Startup/FLEXingStartupStore.m",
    "Patches/Startup/FLEXingStartupProbe.m",
    "FLEXingManager/StartupExplorer/FLEXingStartupExplorerController.m",
    "Shared/Startup/FLEXingStartupReportBuilder.m",
]:
    assert path in makefile, f"not wired into Makefile: {path}"

tweak = (ROOT / "Tweak.xm").read_text()
probe_call = tweak.index("FLEXingStartupProbeStartIfConfigured()")
flex_gate = tweak.index("currentBundleAllowsFLEX = springBoardProcess")
assert probe_call < flex_gate, "FSI probe must start before FLEX admission"
assert "FLEXingInstallStartupProbeHooksOnce();" in tweak

patch_list = (ROOT / "FLEXingManager/FLEXingPatchListViewController.m").read_text()
assert "FLEXingStartupExplorerController.h" in patch_list, "FSI entry must be reachable from test bench"
assert "initWithTitle:@\"FSL\"" in patch_list, "test bench must expose the top-left FSL entry"
assert "explorer.initialBundleID = bundleID" in patch_list, "selected app must be the default FSI target"

tab_bar = (ROOT / "FLEXingManager/FLEXingTabBarController.m").read_text()
assert "FLEXingStartupExplorerController" not in tab_bar, "bottom FSI tab must be removed"
assert "title:@\"启动探索\"" not in tab_bar, "bottom FSI tab title must be removed"

probe = (ROOT / "Patches/Startup/FLEXingStartupProbe.m").read_text()
for token in ["PROCESS_START_OBSERVED", "DID_FINISH_LAUNCHING", "CANDIDATE_VIEW_VISIBLE", "NUMERIC_LABEL_CHANGED", "PROBE_FINISHED"]:
    assert token in probe, f"missing event type {token}"

report = (ROOT / "Shared/Startup/FLEXingStartupReportBuilder.m").read_text()
for token in ["关键发现", "建议优先尝试的 Hook 点", "时间线（同会话按时间正序", "视图簇", "FLEXingStartupEventKeySessionID"]:
    assert token in report, f"missing detailed summary section: {token}"
assert "countdownKey = [NSString stringWithFormat:@\"%@|%@\", sessionID, objectKey]" in report, \
    "countdown sequences must be keyed by session to avoid cross-launch token reuse"

print("FSI static integration checks: PASS")
