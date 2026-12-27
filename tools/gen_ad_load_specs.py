#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
gen_ad_load_specs.py — 从 Packs/ad_load_specs.json 生成 Patches/FLEXingAdLoadSpecsData.inc

数据来源：玄屏NOAD 0.4.1（RootHide）ADShieldInstallHookSpecs 逆向还原的
「广告 SDK 加载方法 → 失败回调」规格表（53 个类 / 68 条）。

用途：ADS 与智能识别中心的「SDK 加载方法指纹」只读情报（类是否在场、加载方法是否存在），
不生成任何 Hook 规则。JSON 是唯一数据源，.inc 为生成物：

    python3 tools/gen_ad_load_specs.py            # 重新生成 .inc
    python3 tools/gen_ad_load_specs.py --check    # 只校验 .inc 与 JSON 是否一致（CI / 测试用）

脚本只依赖 Python 标准库。
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
JSON_PATH = ROOT / "Packs" / "ad_load_specs.json"
INC_PATH = ROOT / "Patches" / "FLEXingAdLoadSpecsData.inc"

FORMAT = "FLEXing.AdLoadSpecs/v1"
MAX_KIND = 9
MAX_SIGNATURE = 4


def cstr(s: str) -> str:
    """C 字符串字面量（数据仅含 ASCII 可打印字符，这里仍做最小转义）。"""
    out = []
    for ch in s:
        if ch == "\\":
            out.append("\\\\")
        elif ch == '"':
            out.append('\\"')
        elif ch == "\n":
            out.append("\\n")
        elif ch == "\t":
            out.append("\\t")
        elif ord(ch) >= 32 and ord(ch) != 127:
            # 非 ASCII（中文展示名）原样写入 UTF-8 字面量；clang 支持 UTF-8 源文件。
            out.append(ch)
        else:
            raise ValueError(f"不支持的字符 {ch!r}（{s!r}）")
    return '"' + "".join(out) + '"'


def load_and_validate() -> dict:
    data = json.loads(JSON_PATH.read_text(encoding="utf-8"))
    if data.get("format") != FORMAT:
        raise ValueError(f"ad_load_specs.json format 应为 {FORMAT}")
    sdk_keys = [g["sdkKey"] for g in data.get("sdkGroups", [])]
    if len(sdk_keys) != len(set(sdk_keys)) or not sdk_keys:
        raise ValueError("sdkGroups 为空或 sdkKey 重复")
    specs = data.get("specs", [])
    if not specs:
        raise ValueError("specs 为空")
    seen = set()
    for i, sp in enumerate(specs):
        key = (sp["className"], sp["selector"])
        if key in seen:
            raise ValueError(f"specs[{i}] 重复：{key}")
        seen.add(key)
        if sp["sdkKey"] not in sdk_keys:
            raise ValueError(f"specs[{i}] sdkKey 未在 sdkGroups 登记：{sp['sdkKey']}")
        sig = sp["signature"]
        if not isinstance(sig, int) or not (0 <= sig <= MAX_SIGNATURE):
            raise ValueError(f"specs[{i}] signature 越界：{sig}")
        if not (0 <= sp.get("completionArgumentIndex", 0) <= 8):
            raise ValueError(f"specs[{i}] completionArgumentIndex 越界")
        for cb in sp.get("failureCallbacks", []):
            if not isinstance(cb.get("kind"), int) or not (0 <= cb["kind"] <= MAX_KIND):
                raise ValueError(f"specs[{i}] 失败回调 kind 越界：{cb.get('kind')}")
            if not cb.get("selector"):
                raise ValueError(f"specs[{i}] 失败回调缺少 selector")
        # 签名与参数个数一致性：sig 0/1/2 只能 0 或 1 个用户参数，completionArgumentIndex 不得越界。
        max_user_args = {0: 0, 1: 1, 2: 1, 3: 2, 4: 3}[sig]
        if sp.get("completionArgumentIndex", 0) > max_user_args:
            raise ValueError(f"specs[{i}] completionArgumentIndex 超过签名参数个数")
    return data


def render(data: dict) -> str:
    specs = data["specs"]
    callbacks: list[dict] = []
    rows: list[str] = []

    for sp in specs:
        start = len(callbacks)
        for cb in sp.get("failureCallbacks", []):
            callbacks.append(cb)
        rows.append(
            "    { %s, %s, %s, %d, %d, %d, %s, %d, %d },"
            % (
                cstr(sp["sdkKey"]),
                cstr(sp["className"]),
                cstr(sp["selector"]),
                sp["signature"],
                1 if sp.get("classMethod") else 0,
                sp.get("completionArgumentIndex", 0),
                cstr(sp.get("delegateGetter") or ""),
                start,
                len(sp.get("failureCallbacks", [])),
            )
        )

    cb_rows = [
        "    { %s, %d }," % (cstr(cb["selector"]), cb["kind"])
        for cb in callbacks
    ]
    sdk_rows = [
        "    { %s, %s }," % (cstr(g["sdkKey"]), cstr(g.get("displayName") or g["sdkKey"]))
        for g in data["sdkGroups"]
    ]

    lines = [
        "// FLEXingAdLoadSpecsData.inc",
        "// 由 tools/gen_ad_load_specs.py 从 Packs/ad_load_specs.json 生成，请勿手改。",
        "// 来源：玄屏NOAD 0.4.1（RootHide）ADShieldInstallHookSpecs 逆向还原。",
        "// 只读情报：ADS / 智能识别中心用于核验「SDK 类是否在场、加载方法是否存在」，不生成 Hook 规则。",
        "",
        "typedef struct {",
        "    const char *selector;",
        "    unsigned char kind;",
        "} FLEXingAdLoadCallbackRaw;",
        "",
        "typedef struct {",
        "    const char *sdkKey;",
        "    const char *className;",
        "    const char *selector;",
        "    unsigned char signature;",
        "    unsigned char classMethod;",
        "    unsigned char completionArgumentIndex;",
        "    const char *delegateGetter;",
        "    unsigned short callbackStart;",
        "    unsigned short callbackCount;",
        "} FLEXingAdLoadSpecRaw;",
        "",
        "typedef struct {",
        "    const char *sdkKey;",
        "    const char *displayName;",
        "} FLEXingAdLoadSdkRaw;",
        "",
        "static const FLEXingAdLoadCallbackRaw kFLEXingAdLoadCallbacksRaw[] = {",
        *cb_rows,
        "};",
        "",
        "static const FLEXingAdLoadSdkRaw kFLEXingAdLoadSdksRaw[] = {",
        *sdk_rows,
        "};",
        "",
        "static const FLEXingAdLoadSpecRaw kFLEXingAdLoadSpecsRaw[] = {",
        *rows,
        "};",
        "",
        "static const unsigned int kFLEXingAdLoadSpecCount = %d;" % len(specs),
        "static const unsigned int kFLEXingAdLoadSdkCount = %d;" % len(data["sdkGroups"]),
        "",
    ]
    return "\n".join(lines)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--check", action="store_true", help="只校验 .inc 与 JSON 是否一致")
    args = ap.parse_args()

    data = load_and_validate()
    out = render(data)
    if args.check:
        if not INC_PATH.exists():
            print(f"[FAIL] 缺少生成物 {INC_PATH.relative_to(ROOT)}")
            return 1
        cur = INC_PATH.read_text(encoding="utf-8").replace("\r\n", "\n")
        if cur != out:
            print(f"[FAIL] {INC_PATH.relative_to(ROOT)} 与 Packs/ad_load_specs.json 不一致，"
                  f"请运行 python3 tools/gen_ad_load_specs.py")
            return 1
        print(f"[OK] {INC_PATH.relative_to(ROOT)} 与 JSON 一致（{len(data['specs'])} 条 / "
              f"{len({s['className'] for s in data['specs']})} 个类）")
        return 0

    INC_PATH.write_text(out, encoding="utf-8", newline="\n")
    print(f"[OK] 已生成 {INC_PATH.relative_to(ROOT)}（{len(data['specs'])} 条 / "
          f"{len({s['className'] for s in data['specs']})} 个类）")
    return 0


if __name__ == "__main__":
    sys.exit(main())
