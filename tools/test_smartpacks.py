#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
test_smartpacks.py — 智能扩展包（识别推理情报包）离线回归测试（纯 Python 标准库，无需 iOS SDK / Theos）

运行：python3 tools/test_smartpacks.py
覆盖：
  1. 全盘只有唯一 1 个扩展包 flexing-smart-pack-cn.fxpack（Packs/ 与 App 内置 SmartPacks/ 各一份相同字节副本），gzip 魔数与确定性重建；
  2. 每条方法/模板规则通过 Python 版 ObjC validationError 等价校验；deduplicationKey 无冲突；
  3. 无任何 VIP / 会员破解 / 授权日期类规则或备注残留；无系统 SpringBoard 目标；
  4. 越狱规则条件精度（subject=2 参数 1、cmp=4/5、显式 typeEncoding 不触发转发兜底、无弱 "jb" 子串）；
  5. intelligence Schema 白名单校验（selectorPriors / methodPatterns / bundleHints），全部精确线索经运行时签名
     适配后可被推理引擎接受；内置整合包 0 条广告拦截规则、0 网络规则，内置越狱规则严格限定农行 bundle；
  6. 留一交叉验证（Leave-One-App-Out）：对留出 App 排除其 bundleHints 与先验/类画像后，检验跨 App 泛化召回率；
     并用含本 App 线索的完整模型对比智能识别中心类内关键方法召回；
  7. 非广告 / VIP / 支付 / 埋点 / 生命周期 / 关闭广告负样本套件误报率必须为 0；
  8. 源码级隔离断言、推理引擎接线断言、ObjC 括号平衡与 #import 检查、Makefile 源文件存在。
"""

from __future__ import annotations

import collections
import gzip
import json
import re
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
sys.path.insert(0, str(HERE))

import build_smartpacks as bs  # noqa: E402
import inference_mirror as im  # noqa: E402


failures: list[str] = []
passed = 0


def check(cond: bool, msg: str) -> None:
    global passed
    if cond:
        passed += 1
    else:
        failures.append(msg)
        print(f"[FAIL] {msg}")


def strip_comments_and_strings(src: str) -> str:
    out: list[str] = []
    i = 0
    n = len(src)
    while i < n:
        c = src[i]
        if c == "/" and i + 1 < n and src[i + 1] == "/":
            j = src.find("\n", i + 2)
            i = n if j < 0 else j
            continue
        if c == "/" and i + 1 < n and src[i + 1] == "*":
            j = src.find("*/", i + 2)
            i = n if j < 0 else j + 2
            continue
        if c == '"':
            i += 1
            while i < n and src[i] != '"':
                if src[i] == "\\":
                    i += 2
                else:
                    i += 1
            i += 1
            out.append('""')
            continue
        if c == "'":
            i += 1
            while i < n and src[i] != "'":
                if src[i] == "\\":
                    i += 2
                else:
                    i += 1
            i += 1
            out.append("''")
            continue
        out.append(c)
        i += 1
    return "".join(out)


def assert_no_bad_nested_message(path: Path) -> None:
    """捕获 `[recv addObject:[NSBundle mainBundle] resourcePath]` 这类漏写外层方括号的嵌套消息。

    ObjC 消息参数若本身是消息发送，必须整体用方括号包住；`... : [a b] c]` 会让 clang 报
    `expected ':'`，在 Windows 静态阶段括号计数查不出来，这里补一道模式断言。
    """
    txt = strip_comments_and_strings(path.read_text(encoding="utf-8"))
    bad = re.search(r":\s*\[[^\[\]]*\]\s*[A-Za-z_]\w*\s*\]", txt)
    check(bad is None, f"{path.name}: 疑似嵌套消息缺少外层方括号（...: [a b] c]）")


def assert_no_primitive_generics(path: Path) -> None:
    """捕获 `NSMutableDictionary<NSString *, NSUInteger> *` 这类轻量泛型参数写成本地基本类型。

    ObjC lightweight generics 的类型参数必须是对象指针或 block，写 `NSUInteger` / `BOOL` 等
    会让 clang 报 `type argument ... is neither an Objective-C object nor a block type`；
    应改为 `NSNumber *` / `NSValue *` 装箱类型。
    """
    txt = strip_comments_and_strings(path.read_text(encoding="utf-8"))
    bad = re.search(
        r"\b(?:NSDictionary|NSMutableDictionary|NSArray|NSMutableArray|NSSet|NSMutableSet|"
        r"NSOrderedSet|NSMutableOrderedSet)\s*<[^>]*?\b(?:NSUInteger|NSInteger|BOOL|CGFloat|"
        r"double|float|int|long|short|unsigned|size_t)\b",
        txt,
    )
    check(bad is None, f"{path.name}: ObjC 轻量泛型参数不得为基本类型（应装箱为 NSNumber * 等）")


def assert_balanced(path: Path) -> None:
    txt = strip_comments_and_strings(path.read_text(encoding="utf-8"))
    pairs = {"}": "{", ")": "(", "]": "["}
    stack: list[str] = []
    for idx, ch in enumerate(txt):
        if ch in "{([":
            stack.append(ch)
        elif ch in pairs:
            if not stack or stack[-1] != pairs[ch]:
                line = txt[:idx].count("\n") + 1
                check(False, f"{path.name}: 括号不配对（{ch}，约第 {line} 行）")
                return
            stack.pop()
    check(not stack, f"{path.name}: 未闭合括号 {stack[-5:]}")


# ── 与 ObjC 运行时模型结构对齐的辅助 ──

PRIOR_GENERAL_SDK_PREFIXES = ["CSJ", "GDT", "KSAd", "MTG"]


def runtime_model(pack: dict, bundle: str, *, exclude_self_hints: bool = False,
                  loo_priors: dict | None = None) -> dict:
    """把包 JSON 的紧凑 intelligence 转成与 PackManager _knowledgeForBundle: 一致的运行时模型。"""
    intel = pack.get("intelligence") or {}
    km = pack.get("knowledge") or {}
    raw_hints = intel.get("bundleHints") or {}
    hint_by_class: dict[str, dict] = {}
    hint_types: dict[str, int] = {}
    if not exclude_self_hints:
        for hk in (bundle, "*"):
            hb = raw_hints.get(hk)
            if not isinstance(hb, dict):
                continue
            for r in hb.get("m") or []:
                cls, sel, is_cm, act, vt, val, w, src = r[:8]
                d = hint_by_class.setdefault(cls, {})
                mk = (1 if is_cm else 0, sel)
                if mk not in d or w > d[mk]["weight"]:
                    md = {
                        "className": cls, "selector": sel, "isClassMethod": bool(is_cm),
                        "action": act, "valueType": vt, "weight": w, "source": src,
                    }
                    if isinstance(val, str):
                        md["value"] = val
                    d[mk] = md
            for cls, t in (hb.get("c") or {}).items():
                hint_types[cls] = t

    raw_priors = loo_priors if loo_priors is not None else intel.get("selectorPriors") or {}
    priors = {}
    for sel, a in raw_priors.items():
        row = {"score": a[0], "action": a[1], "valueType": a[2], "support": a[4]}
        if isinstance(a[3], str):
            row["value"] = a[3]
        if not im.hard_blocked(sel):
            priors[sel] = row

    known_ad = set() if exclude_self_hints else set((km.get("adClasses") or {}).get(bundle) or [])
    launch = set() if exclude_self_hints else set((km.get("launchClasses") or {}).get(bundle) or [])
    sdk_exact = set()
    sdk_pre = list(PRIOR_GENERAL_SDK_PREFIXES)
    if not exclude_self_hints:
        for g in km.get("adSDKs") or []:
            sdk_exact.update(g.get("classes") or [])
            sdk_pre.extend(g.get("prefixes") or [])

    return {
        "priorBySelector": priors,
        "patterns": intel.get("methodPatterns") or [],
        "hintMethodsByClass": {c: list(d.values()) for c, d in hint_by_class.items()},
        "hintClassTypes": hint_types,
        "knownAdClasses": known_ad,
        "launchClasses": launch,
        "adPrefixes": [] if exclude_self_hints else ((km.get("adPrefixes") or {}).get(bundle) or []),
        "sdkExact": sdk_exact,
        "sdkPrefixes": sdk_pre,
    }


def is_clean_ground_truth(r: dict) -> bool:
    """从实测导出规则中筛出「真正的广告关键控制点」作为评估 ground truth。

    排除实测导出里常见的误 Hook 噪音：delegate 存取、回调通知、布局、纯视图高度与非控制属性。
    """
    sel = r.get("selector") or ""
    if r.get("layer") != 1 or r.get("isClassMethod"):
        return False
    if not bs.is_valid_bundle(r.get("bundleIdentifier")):
        return False
    if not bs.normalize_intel_rule(r, 95, "实测"):
        return False
    low = sel.lower()
    noise = ["delegate", "callback", "didfail", "didload", "willload", "didshow", "willshow",
             "diddisplay", "didreceive", "success", "cxx_destruct"]
    if any(n in low for n in noise):
        return False
    toks = im.infer_tokens(sel)
    has_ad_sem = bool(toks & {"ad", "ads", "advert", "splash", "interstitial", "guanggao", "kaiping"}) or "splash" in low
    p = im.parse_encoding(r.get("typeEncoding"))
    has_param_ad = False
    if p:
        for a in p[1]:
            ps, _ = im._param_ad_signal({"hintClassTypes": {}, "knownAdClasses": set()}, a)
            if ps >= 1:
                has_param_ad = True
    ctrl_sub = ["load", "request", "fetch", "preload", "show", "present", "display", "valid", "should", "can",
                "enable", "switch", "filter", "list", "array", "items", "countdown", "skip", "start", "open",
                "popup", "setup", "initad", "config"]
    is_ctrl = any(c in low for c in ctrl_sub) and not low.startswith(("close", "dismiss"))
    return (has_ad_sem or has_param_ad) and is_ctrl


ADS_PRESELECT_SUBSTRINGS = [
    "splash", "launchad", "startad", "openad", "admanager", "adloader", "adview", "admodel",
    "adcontroller", "adconfig", "bannerad", "interstitial", "nativead", "adhelper", "adcore",
    "adservice", "adengine", "rewardvideo", "guanggao",
]


def manifest_bundled_ids(packs_dir: Path) -> list[str]:
    manifest = json.loads((packs_dir / "build-manifest.json").read_text(encoding="utf-8"))
    return sorted(p["id"] for p in manifest.get("packs", []) if p.get("bundledInApp"))


def main() -> int:
    packs_dir = ROOT / "Packs"
    app_packs_dir = ROOT / "FLEXingManager" / "Resources" / "SmartPacks"
    fx_files = sorted(packs_dir.glob("*.fxpack"))
    check([p.name for p in fx_files] == ["flexing-smart-pack-cn.fxpack"],
          f"Packs/ 下应只有唯一 1 个 .fxpack 文件 flexing-smart-pack-cn.fxpack，实际 {[p.name for p in fx_files]}")
    expected_builtin = ["flexing-smart-pack-cn.fxpack"]
    actual_builtin = sorted(p.name for p in app_packs_dir.glob("*.fxpack"))
    check(actual_builtin == expected_builtin, f"App 内置 SmartPacks 应只有唯一 1 个整合包 {expected_builtin}，实际 {actual_builtin}")

    # 确定性重建：完整重跑一次构建脚本，要求所有产物字节级一致，且内置目录无多余残留
    snapshot_packs = {p.name: p.read_bytes() for p in fx_files}
    snapshot_app = {p.name: p.read_bytes() for p in app_packs_dir.glob("*.fxpack")}
    res2 = subprocess.run([sys.executable, str(HERE / "build_smartpacks.py")], capture_output=True, text=True)
    check(res2.returncode == 0, f"build_smartpacks.py 重建失败：{res2.stderr}")
    for name, blob in snapshot_packs.items():
        check((packs_dir / name).exists() and (packs_dir / name).read_bytes() == blob, f"{name} 两次构建字节不一致")
    check(sorted(p.name for p in app_packs_dir.glob("*.fxpack")) == actual_builtin,
          "重建后 App 内置目录出现额外 .fxpack 文件")
    for name, blob in snapshot_app.items():
        check((app_packs_dir / name).exists() and (app_packs_dir / name).read_bytes() == blob,
              f"内置 {name} 两次构建字节不一致")

    forbidden_re = re.compile(r"破解|解锁vip|vip破解|解锁会员|终身会员|授权日期|licenseDate|isVip\b|vipLevel\b|isVIPValid", re.I)
    jb_scheme_re = re.compile(r"^[a-z0-9][a-z0-9+.-]*://$", re.I)
    strategies = set(im.INTEL_STRATEGIES)

    total_method_rules = 0
    packs_by_id: dict[str, dict] = {}
    for fp in fx_files:
        raw_gz = fp.read_bytes()
        check(raw_gz[:2] == b"\x1f\x8b", f"{fp.name} 不是标准 gzip 魔数 1f8b")
        pack = json.loads(gzip.decompress(raw_gz).decode("utf-8"))
        packs_by_id[pack["id"]] = pack
        pid = fp.stem

        check(pack.get("format") == "FLEXing.Pack/v1", f"{pid}: format 错误")
        check(pack.get("id") == pid and bs.VALID_PACK_ID_RE.match(pack.get("id", "")) is not None,
              f"{pid}: 包 id 不合法或与文件名不一致")
        check(pack.get("category") in ("ad", "jailbreak", "mixed", "knowledge"), f"{pid}: category 非法")
        check(isinstance(pack.get("title"), str) and 0 < len(pack["title"]) <= 80, f"{pid}: title 非法")
        check(len(pack.get("summary", "")) <= 500, f"{pid}: summary 超 500 字")

        mrules = pack.get("methodRules") or []
        nrules = pack.get("networkRules") or []
        check(len(mrules) <= 12000 and len(nrules) <= 12000, f"{pid}: 规则数超过单类 12000 上限")
        check(any([mrules, nrules, pack.get("knowledge"), pack.get("jailbreak"), pack.get("intelligence")]),
              f"{pid}: 空包")

        keys = set()
        for idx, r in enumerate(mrules):
            total_method_rules += 1
            err = bs.validate_rule(r, is_template=False)
            check(err is None, f"{pid}[{idx}] 规则未通过校验：{err} ({r.get('className')} {r.get('selector')})")
            check(r.get("schemaVersion") == 1, f"{pid}[{idx}] schemaVersion != 1")
            check(r.get("enabled") is False, f"{pid}[{idx}] enabled 必须为 False")
            check("subscriptionID" not in r and "subscriptionName" not in r, f"{pid}[{idx}] 残留订阅归属字段")
            b = r.get("bundleIdentifier", "")
            check(not b.startswith("com.apple.") and b != "com.flex.systemwide", f"{pid}[{idx}] 混入系统目标 {b}")
            dk = bs.dedupe_key_for_rule(r)
            check(dk not in keys, f"{pid}[{idx}] 去重键冲突：{dk}")
            keys.add(dk)
            for field in ("className", "selector", "name", "note", "value"):
                val = str(r.get(field) or "")
                check(not forbidden_re.search(val), f"{pid}[{idx}] {field} 命中 VIP/破解审计：{val}")

        k = pack.get("knowledge") or {}
        for map_key in ("adClasses", "launchClasses", "adPrefixes"):
            mp = k.get(map_key) or {}
            check(isinstance(mp, dict) and len(mp) <= 2000, f"{pid}: knowledge.{map_key} 超限或类型错")
            for b, arr in mp.items():
                check(b == "*" or bs.is_valid_bundle(b), f"{pid}: knowledge.{map_key} 非法 bundle {b}")
                check(isinstance(arr, list) and len(arr) <= 1500, f"{pid}: {b} 列表超限")
                for item in arr:
                    check(isinstance(item, str) and len(item) >= 2, f"{pid}: 非法画像项 {item}")
                    if map_key != "adPrefixes":
                        check(bs.CLASS_NAME_RE.match(item) is not None, f"{pid}: 非类名形态画像 {item}")
                        check(item not in bs.NON_AD_EXACT_CLASSES, f"{pid}: 通用非广告类混入画像 {item}")
        for g in k.get("adSDKs") or []:
            check(0 < len(g.get("name", "")) <= 80, f"{pid}: SDK 组 name 非法")
            check(len(g.get("classes") or []) + len(g.get("prefixes") or []) > 0, f"{pid}: 空 SDK 组 {g}")

        # intelligence Schema 与逐条可用性
        intel = pack.get("intelligence") or {}
        if intel:
            priors = intel.get("selectorPriors") or {}
            pats = intel.get("methodPatterns") or []
            hints = intel.get("bundleHints") or {}
            check(isinstance(priors, dict) and 100 <= len(priors) <= 5000, f"{pid}: selectorPriors 规模异常 {len(priors)}")
            for sel, a in priors.items():
                check(2 <= len(sel) <= 160 and not sel.startswith("_"), f"{pid}: prior selector 非法 {sel}")
                check(not im.hard_blocked(sel), f"{pid}: prior selector 命中硬黑名单 {sel}")
                check(isinstance(a, list) and len(a) == 5, f"{pid}: prior 行不是 5 元数组 {sel}")
                score, act, vt, val, sup = a
                check(isinstance(score, int) and 10 <= score <= 100, f"{pid}: prior score 越界 {sel}={score}")
                check(act in im.INTEL_ALLOWED_ACTIONS, f"{pid}: prior action 不允许 {sel} act={act}")
                check(isinstance(vt, int) and 0 <= vt <= 10, f"{pid}: prior valueType 越界 {sel}={vt}")
                check(isinstance(sup, int) and sup >= 2, f"{pid}: prior support 应 >=2 {sel}={sup}")
                if act in (0, 2):
                    check(val is None or (isinstance(val, str) and len(val) <= 200), f"{pid}: prior value 类型错 {sel}")
                    check(not (isinstance(val, str) and forbidden_re.search(val)), f"{pid}: prior value VIP 审计 {sel}")

            check(isinstance(pats, list) and 5 <= len(pats) <= 100, f"{pid}: methodPatterns 数量异常 {len(pats)}")
            pat_ids = set()
            for p in pats:
                check(p["id"] not in pat_ids, f"{pid}: methodPatterns id 重复 {p['id']}")
                pat_ids.add(p["id"])
                check(p["strategy"] in strategies, f"{pid}: 未知 strategy {p['strategy']}")
                check(10 <= p["score"] <= 100 and 0 <= p["maxParams"] <= 3, f"{pid}: 模式分数/参数上限越界 {p['id']}")
                check(any([p["tokensAny"], p["tokensAll"], p["substringsAny"], p["paramTypeTokens"]]),
                      f"{pid}: 空匹配条件模式 {p['id']}")
                check(isinstance(p.get("tokensNot"), list), f"{pid}: 模式缺少 tokensNot 数组 {p['id']}")
                for t in p["tokensAny"] + p["tokensAll"] + p["tokensNot"] + p["substringsAny"] + p["paramTypeTokens"]:
                    check(t == t.lower() and len(t) >= 1, f"{pid}: 模式 token 未小写 {t}")

            check(isinstance(hints, dict) and 1 <= len(hints) <= 600, f"{pid}: bundleHints 数量异常")
            for b in sorted(hints.keys()):
                hb = hints[b]
                check(b == "*" or (bs.is_valid_bundle(b) and "." in b and not b.startswith("com.apple.")),
                      f"{pid}: bundleHints 非法 bundle {b}")
                check(b == "*" or b == b.lower(), f"{pid}: bundleHints 的 bundle 必须规范小写：{b}")
                rows = hb.get("m") or []
                check(len(rows) <= 4000, f"{pid}: {b} hint m 超上限")
                local_keys = set()
                for r in rows:
                    check(isinstance(r, list) and len(r) == 8, f"{pid}: {b} hint 行非 8 元组 {r}")
                    cls, sel, cm, act, vt, val, w, src = r
                    check(isinstance(cls, str) and 2 <= len(cls) <= 200, f"{pid}: hint 类名非法")
                    check(2 <= len(sel) <= 160 and not im.hard_blocked(sel) and not bs._is_close_or_dismiss(sel),
                          f"{pid}: hint selector 命中硬黑名单或关闭前缀 {cls}.{sel}")
                    check(act in im.INTEL_ALLOWED_ACTIONS and 30 <= w <= 100, f"{pid}: hint action/weight 越界")
                    check((cls, int(bool(cm)), sel) not in local_keys, f"{pid}: hint 重复 {b}|{cls}|{sel}")
                    local_keys.add((cls, int(bool(cm)), sel))
                for cls, t in (hb.get("c") or {}).items():
                    check(isinstance(t, int) and 1 <= t <= 6, f"{pid}: hintClassTypes 类型值非 1..6 {cls}={t}")

        # 越狱段检查
        jb = pack.get("jailbreak") or {}
        if jb:
            for p in jb.get("paths") or []:
                check(5 <= len(p) <= 300 and p not in bs.TOO_BROAD_PATHS, f"{pid}: 越狱路径过宽或长度不足 {p}")
            for s in jb.get("schemes") or []:
                check(jb_scheme_re.match(s) is not None, f"{pid}: scheme 格式不标准 {s}")
            for tmpl in jb.get("methodTemplates") or []:
                check(tmpl.get("bundleIdentifier") == "$target", f"{pid}: 模板 bundle 不是 $target")
                check(bs.validate_rule(tmpl, is_template=True) is None, f"{pid}: 越狱模板未通过校验")
            static_keys = {bs.dedupe_key_for_rule(r) for r in mrules}
            tmpl_keys: set[str] = set()
            for b in jb.get("autoBundles") or []:
                for t in jb.get("methodTemplates") or []:
                    mt = dict(t)
                    mt["bundleIdentifier"] = b
                    dk = bs.dedupe_key_for_rule(mt)
                    check(dk not in static_keys and dk not in tmpl_keys, f"{pid}: 模板与静态规则键冲突 {dk}")
                    tmpl_keys.add(dk)

    # 唯一内置整合包专项断言：广告推理情报 + 越狱兼容合并，0 广告规则、0 网络规则
    engine = packs_by_id.get("flexing-smart-pack-cn") or {}
    abc_bundle_id = "com.bankabc.iphonerelease"
    engine_rules = engine.get("methodRules") or []
    check(not engine.get("networkRules"), "flexing-smart-pack-cn 必须 0 网络规则")
    check(len(engine_rules) == 26 and all(r.get("bundleIdentifier") == abc_bundle_id for r in engine_rules),
          "整合包内静态 methodRules 只能有 26 条农行专项越狱规则，不得夹带广告规则")
    check(bool(engine.get("intelligence")) and bool(engine.get("knowledge")),
          "flexing-smart-pack-cn 必须同时带 intelligence 与 knowledge 画像")
    check(engine.get("category") == "mixed", "整合包 category 应为 mixed")
    check(manifest_bundled_ids(packs_dir) == ["flexing-smart-pack-cn"],
          "build-manifest.json 中 bundledInApp=true 的包必须恰好只有 flexing-smart-pack-cn")
    # 每条 bundleHint 在「其来源参考规则的真实 typeEncoding」下经 evaluate_method 后必须产出建议
    measured_all = bs.load_measured(Path(r"C:\Users\YH\Downloads\Flex_4\资料\_reverse"))
    enc_lookup: dict[tuple, str] = {}
    for r in measured_all:
        if r.get("layer") == 1 and r.get("className") and r.get("selector"):
            enc_lookup.setdefault((r["className"], r["selector"], 1 if r.get("isClassMethod") else 0), r.get("typeEncoding"))
    # 实测与 Flex3 纯规则不再落成独立 .fxpack 文件，仅在内存中重建并审计规则质量后用于提炼先验/LOO 对照
    reverse_dir_abs = Path(r"C:\Users\YH\Downloads\Flex_4\资料\_reverse")
    in_mem_flex3 = bs.build_pack_flex3(reverse_dir_abs / "patches.plist", collections.Counter())["methodRules"]
    in_mem_measured = bs.build_pack_measured(measured_all, collections.Counter())["methodRules"]
    for tag, rules in (("flex3-mem", in_mem_flex3), ("measured-mem", in_mem_measured)):
        seen_dk = set()
        for r in rules:
            check(bs.validate_rule(r, is_template=False) is None, f"{tag} 清洗规则未通过校验：{r.get('className')}.{r.get('selector')}")
            check(bs.dedupe_key_for_rule(r) not in seen_dk, f"{tag} 去重键冲突")
            seen_dk.add(bs.dedupe_key_for_rule(r))
            for field in ("className", "selector", "name", "note", "value"):
                check(not forbidden_re.search(str(r.get(field) or "")), f"{tag} 命中 VIP/破解审计")
    flex3_rules = in_mem_flex3
    for r in flex3_rules:
        enc_lookup.setdefault((r["className"], r["selector"], 1 if r.get("isClassMethod") else 0), r.get("typeEncoding"))

    hint_total = hint_accepted = 0
    hints_map = engine["intelligence"]["bundleHints"]
    for b, hb in hints_map.items():
        model = runtime_model(engine, b)
        for r in hb.get("m") or []:
            cls, sel, cm, act, vt, val, w, src = r
            hint_total += 1
            enc = enc_lookup.get((cls, sel, cm)) or ("v16@0:8" if act in (1, 17) else "@16@0:8")
            sug = im.evaluate_method(model, cls, sel, enc, bool(cm))
            if sug is not None:
                hint_accepted += 1
            else:
                check(False, f"精确线索未被引擎接受：{b} {cls}.{sel} act={act} enc={enc}")
    check(hint_total > 1000 and hint_accepted == hint_total,
          f"bundleHints 全量可用性 {hint_accepted}/{hint_total} 应 100%")

    # 专项断言：整合包内的通用越狱模板与 ABC 规则/画像作用域
    merged_jb = engine["jailbreak"]
    check(not merged_jb.get("autoBundles"), "整合包不应设 autoBundles（避免静默给未确认 App 绑定模板）")
    templates = merged_jb["methodTemplates"]
    check(len(templates) == 2, "整合包应有 fileExistsAtPath: 与 canOpenURL: 两个通用模板")
    for t in templates:
        conds = t["conditions"]
        check(2 <= len(conds) <= 8 and t.get("conditionsMatchAny") is True, f"越狱模板条件数/任一满足异常：{t['selector']}")
        tokens = bs.obj_c_type_tokens(t["typeEncoding"])
        check(len(tokens) > 3 and tokens[3].startswith("@"), f"{t['selector']} typeEncoding 会导致转发兜底")
        for c in conds:
            check(c.get("subject") == 2 and c.get("index") == 1, "越狱条件必须绑定参数 #1")
        if t["selector"] == "fileExistsAtPath:":
            for c in conds:
                check(len(c["value"]) >= 6 and c["value"] != "jb", f"文件路径子串过弱：{c['value']}")
        else:
            check(t["selector"] == "canOpenURL:", "第二模板应为 canOpenURL:")
            for c in conds:
                check(c.get("cmp") == bs.CMP_HAS_PREFIX and c.get("keyPath") == "absoluteString", "scheme 条件格式错")

    check("com.bankabc.iphonerelease" in (merged_jb.get("profiles") or {}), "整合包缺少 ABC 专属 profiles")
    check(len(merged_jb.get("paths") or []) >= 21, "整合包通用越狱隐藏路径不应少于 21 条")
    file_rules = [r for r in engine_rules if r["className"] == "NSFileManager" and r["selector"] == "fileExistsAtPath:"]
    check(len(file_rules) == 1, f"ABC fileExistsAtPath: 规则应恰好 1 条，实际 {len(file_rules)}")
    for r in file_rules:
        vals = [c.get("value") for c in (r.get("conditions") or [])]
        check("jb" not in vals and "Applications/" not in vals, f"ABC 仍残留弱子串：{vals}")
    check(any(r["selector"] == "canOpenURL:" for r in engine_rules), "整合包缺少 ABC canOpenURL: 规则")
    check(all(r.get("bundleIdentifier") == abc_bundle_id for r in engine_rules), "ABC 规则 bundleIdentifier 泄漏")

    # 内置资源与 Packs/ 对应文件字节一致
    for name in expected_builtin:
        check((app_packs_dir / name).read_bytes() == (packs_dir / name).read_bytes(), f"内置资源与 Packs 不一致：{name}")

    # ── 留一交叉验证（Leave-One-App-Out）与误报率评估 ──
    gt_by_b: dict[str, list] = collections.defaultdict(list)
    seen_gt = set()
    for r in measured_all:
        if not is_clean_ground_truth(r):
            continue
        b = r["bundleIdentifier"]
        k = (b, r["className"], r["selector"])
        if k in seen_gt:
            continue
        seen_gt.add(k)
        gt_by_b[b].append((r["className"], r["selector"], r["typeEncoding"]))

    loo_pre_gt = loo_pre_direct = loo_cls_total = loo_cls_hit = 0
    loo_act_compat = 0
    hint_gt = hint_found = 0
    per_bundle_loo = {}
    for b in sorted(gt_by_b):
        gts = gt_by_b[b]
        loo_priors_raw = bs.build_selector_priors(measured_all, flex3_rules, exclude_bundle=b)
        loo_model = runtime_model(engine, b, exclude_self_hints=True, loo_priors=loo_priors_raw)
        full_model = runtime_model(engine, b, exclude_self_hints=False)
        classes: dict[str, list] = collections.defaultdict(list)
        for cls, sel, enc in gts:
            classes[cls].append((sel, enc))
        pre_gt = pre_dir = pre_cls = pre_cls_hit = 0
        b_act_compat = 0
        for cls, methods in sorted(classes.items()):
            pre = any(s in cls.lower() for s in ADS_PRESELECT_SUBSTRINGS)
            best_b: dict[str, tuple] = {}
            for sel, enc in methods:
                s_loo = im.evaluate_method(loo_model, cls, sel, enc)
                if pre:
                    pre_gt += 1
                    if s_loo:
                        pre_dir += 1
                        # 与线索适配后的目标动作对比动作族（Skip/BoolNo/Filter/nil 等同属拦截族则兼容）
                        ref = im.evaluate_method(full_model, cls, sel, enc)
                        if ref and (s_loo["action"] == ref["action"] or
                                    {s_loo["action"], ref["action"]} <= {0, 1, 13, 17}):
                            b_act_compat += 1
                        bk = im.usage_bucket(sel, s_loo["action"])
                        old = best_b.get(bk)
                        if not old or s_loo["inferenceConfidence"] > old[0]["inferenceConfidence"]:
                            best_b[bk] = (s_loo, sel)
                s_full = im.evaluate_method(full_model, cls, sel, enc)
                if s_full:
                    hint_found += 1
                hint_gt += 1
            if pre:
                pre_cls += 1
                hit_sels = {s for _, s in best_b.values()}
                if any(sel in hit_sels for sel, _ in methods):
                    pre_cls_hit += 1
        loo_pre_gt += pre_gt
        loo_pre_direct += pre_dir
        loo_cls_total += pre_cls
        loo_cls_hit += pre_cls_hit
        loo_act_compat += b_act_compat
        per_bundle_loo[b] = {"cleanGT": len(gts), "adsPreselectGT": pre_gt, "adsPreselectRecall": pre_dir}

    loo_method_recall = loo_pre_direct / max(1, loo_pre_gt)
    loo_class_cov = loo_cls_hit / max(1, loo_cls_total)
    hint_recall = hint_found / max(1, hint_gt)
    loo_action_compat = loo_act_compat / max(1, loo_pre_direct)
    print(f"\n[LOO] 留出 App 的 ADS 预筛类 cleanGT 方法召回：{loo_pre_direct}/{loo_pre_gt} = {loo_method_recall*100:.1f}%")
    print(f"[LOO] 用途桶去重后关键类覆盖：{loo_cls_hit}/{loo_cls_total} = {loo_class_cov*100:.1f}%")
    print(f"[LOO] 推理候选与线索参考动作兼容率：{loo_act_compat}/{loo_pre_direct} = {loo_action_compat*100:.1f}%")
    print(f"[本App线索] 智能识别/ADS 关键控制点召回：{hint_found}/{hint_gt} = {hint_recall*100:.1f}%")
    for b, d in per_bundle_loo.items():
        print(f"   {b:32s} cleanGT={d['cleanGT']:3d} ADS预筛召回={d['adsPreselectRecall']}/{d['adsPreselectGT']}")

    check(loo_pre_gt >= 40, f"LOO 评估样本量不足：{loo_pre_gt}")
    check(loo_method_recall >= 0.75, f"LOO 泛化方法召回应 >=75%，实际 {loo_method_recall:.1%}")
    check(loo_class_cov >= 0.80, f"LOO 用途桶去重后类覆盖应 >=80%，实际 {loo_class_cov:.1%}")
    check(loo_action_compat >= 0.80, f"LOO 动作兼容率应 >=80%，实际 {loo_action_compat:.1%}")
    check(hint_recall >= 0.98, f"含本 App 线索时 cleanGT 召回应 >=98%，实际 {hint_recall:.1%}")

    # 负样本：常见非广告、生命周期、VIP/支付、埋点、音频静音、关闭广告方法，0 误报硬断言
    NEG = [
        ("showToast", "v24@0:8@16"), ("showLoading", "v16@0:8"), ("dismissToast", "v16@0:8"),
        ("layoutSubviews", "v16@0:8"), ("viewDidLoad", "v16@0:8"), ("viewWillAppear:", "v24@0:8B16"),
        ("setDelegate:", "v24@0:8@16"), ("setDataSource:", "v24@0:8@16"), ("setHidden:", "v20@0:8B16"),
        ("setFrame:", "v48@0:8{CGRect={CGPoint=dd}{CGSize=dd}}16"), ("dealloc", "v16@0:8"),
        ("initWithFrame:", "@48@0:8{CGRect={CGPoint=dd}{CGSize=dd}}16"),
        ("isVip", "B16@0:8"), ("isVIP", "B16@0:8"), ("isPremium", "B16@0:8"), ("vipLevel", "q16@0:8"),
        ("purchaseVip:", "v24@0:8@16"), ("inAppPurchase", "v16@0:8"), ("hasPaidContent", "B16@0:8"),
        ("paywallEnabled", "B16@0:8"), ("isPaidUser", "B16@0:8"),
        ("userToken", "@16@0:8"), ("loginWithPassword:", "v24@0:8@16"),
        ("trackAdImpression", "v16@0:8"), ("logEvent:", "v24@0:8@16"), ("reportAdClick:", "v24@0:8@16"),
        ("analyticsTrack:", "v24@0:8@16"), ("adImpressionReport", "v16@0:8"),
        ("isAdMuted", "B16@0:8"), ("setAdMuted:", "v20@0:8B16"), ("tick:", "v24@0:8@16"),
        ("countdownTimerTick", "v16@0:8"),
        ("closeAd", "v16@0:8"), ("dismissAd", "v16@0:8"), ("closeWindow", "v16@0:8"),
        ("dismissViewController", "v16@0:8"), ("removeAdView", "v16@0:8"),
        ("loadImageWithURL:", "v24@0:8@16"), ("fetchProfile", "v16@0:8"), ("isLoggedIn", "B16@0:8"),
        ("description", "@16@0:8"), ("hash", "Q16@0:8"),
    ]
    full_any_model = runtime_model(engine, "com.ucweb.iphone.lowversion")
    fp_list = []
    for cls in ("SomeAdManager", "BusinessFeedViewController", "CSJNativeExpressAdView"):
        for sel, enc in NEG:
            sug = im.evaluate_method(full_any_model, cls, sel, enc, is_uiview=False)
            if sug is not None:
                fp_list.append((cls, sel, sug["action"], round(sug["inferenceConfidence"])))
    check(not fp_list, f"负样本套件出现误报（要求 0%）：{fp_list}")

    # ── v2.1 门禁 / 线索清洗 / 引擎增强单测 ──
    # 1) 生命周期 / 通知 / 旋转 / 状态栏 / WebView 噪声方法必须被硬黑名单拦下；正常广告方法不受影响
    for noisy in ("shouldAutorotate", "supportedInterfaceOrientations", "applicationWillTerminateNotification:",
                  "sendLossNotificationWithInfo:", "addNotification", "webViewDidFinishLoad:",
                  "prefersStatusBarHidden", "setWebView:", "setOrientation:",
                  "splashAdApplicationWillEnterBackground:", "setPreferredOrientation:"):
        check(im.hard_blocked(noisy), f"v2.1 硬黑名单未拦截噪声方法：{noisy}")
    for legit in ("loadAd:", "showSplashAd", "loadBannerAdWithSize:", "insertAdItems:atIndex:"):
        check(not im.hard_blocked(legit), f"v2.1 硬黑名单误伤正常广告方法：{legit}")
    # 内置包线索体检：不允许再出现噪声语义，且不得含大小写混写 bundle
    suspicious_tokens = ("notification", "autorotate", "interfaceorientation", "statusbar",
                         "memorywarning", "webview", "terminate", "orientation")
    noisy_hits = []
    for b, hb in hints_map.items():
        for r in hb.get("m") or []:
            low = r[1].lower()
            if any(s in low for s in suspicious_tokens):
                noisy_hits.append(f"{b}:{r[0]}.{r[1]}")
    check(not noisy_hits, f"v2.1 内置包仍残留生命周期/通知/旋转/WebView 噪声线索：{noisy_hits[:5]}")
    check(all(b == "*" or b == b.lower() for b in hints_map), "v2.1 内置包 bundleHints 仍含大小写混写 bundle")
    check(bs.hint_bundle_of({"bundleIdentifier": "Com.Example.App"}) == "com.example.app" and
          not bs.bs_valid_hint_bundle("Com.Example.App"), "v2.1 hint_bundle_of 未规范化大小写 bundle")

    # 2) 模式 tokensNot 排除
    t_model = runtime_model(engine, "com.ucweb.iphone.lowversion")
    test_pat = {"id": "t", "label": "t", "score": 90, "tokensAny": ["ad"], "tokensNot": ["header"],
                "returnChars": ["v"], "maxParams": 1}
    check(im.match_pattern(test_pat, "loadad:", {"load", "ad"}, "v", [], 0, False, t_model)[0] > 0,
          "tokensNot：未命中排除词时模式应命中")
    check(im.match_pattern(test_pat, "loadadheader:", {"load", "ad", "header"}, "v", [], 0, False, t_model)[0] == 0,
          "tokensNot：命中排除词时模式应被拒绝")

    # 3) 类结构证据（父类继承 / ivar・签名引用已知广告类）提升上下文等级
    known_list = (engine.get("knowledge") or {}).get("adClasses", {}).get("com.ucweb.iphone.lowversion") or []
    check(bool(known_list), "v2.1 测试需要 com.ucweb.iphone.lowversion 的已知广告类画像")
    if known_list:
        known_ad = known_list[0]
        base = im.evaluate_method(t_model, "ZZObfuscatedContainer", "loadAd:", "v16@0:8")
        check(base is not None, "v2.1 基线：loadAd: 应被泛化推理命中")
        via_super = im.evaluate_method(t_model, "ZZObfuscatedContainer", "loadAd:", "v16@0:8",
                                       cls_meta={"superClasses": [known_ad]})
        via_ref = im.evaluate_method(t_model, "ZZObfuscatedContainer", "loadAd:", "v16@0:8",
                                     cls_meta={"referencedClasses": [known_ad]})
        check(base is not None and via_super is not None and
              via_super["inferenceConfidence"] > base["inferenceConfidence"],
              "v2.1 父类继承广告画像未提升置信度")
        check(base is not None and via_ref is not None and
              via_ref["inferenceConfidence"] > base["inferenceConfidence"],
              "v2.1 类结构引用已知广告类未提升置信度")

    # 4) 全参数扫描：广告模型作为第 2 个参数也能触发数据注入点
    enc_second_arg = 'v32@0:8@"NSString"16@"%s"24' % known_list[0]
    scan = im.evaluate_method(t_model, "BizFeedHelper", "updateWithContext:payload:", enc_second_arg)
    check(scan is not None and known_list[0] in scan["packEvidence"],
          f"v2.1 第二参数为已知广告类时 updateWithContext:payload: 应被识别为注入点，实际 {scan}")

    # 5) 规则检查反馈闭环（有效 +4 / 疑似无效 -18，下调后低于门槛丢弃）
    base_fb = im.evaluate_method(t_model, "ZZObfuscatedContainer", "loadAd:", "v16@0:8")
    eff_fb = im.evaluate_method(t_model, "ZZObfuscatedContainer", "loadAd:", "v16@0:8",
                                feedback=im.feedback_from_verdicts({"effective": 1}))
    sus_fb = im.evaluate_method(t_model, "ZZObfuscatedContainer", "loadAd:", "v16@0:8",
                                feedback=im.feedback_from_verdicts({"suspect": 1}))
    check(base_fb is not None and eff_fb is not None and
          eff_fb["inferenceConfidence"] == min(99, base_fb["inferenceConfidence"] + im.FEEDBACK_EFFECTIVE_DELTA) and
          "规则检查：有效" in eff_fb["packEvidence"],
          "v2.1 规则检查有效反馈未正确加分/写入依据")
    check(base_fb is not None and base_fb["inferenceConfidence"] + im.FEEDBACK_SUSPECT_DELTA < 62 and sus_fb is None,
          "v2.1 规则检查疑似无效反馈未将低分泛化候选压到门槛下并丢弃")
    fb_map = im.feedback_from_verdicts({"effective": 0, "probable": 1, "suspect": 0})
    check(fb_map and fb_map["delta"] == im.FEEDBACK_PROBABLE_DELTA, "v2.1 仅旁证有效反馈分档错误")

    # ── 源码级隔离、防自伤与推理引擎接线断言 ──
    store_m = (ROOT / "Patches/FLEXingRuleStore.m").read_text(encoding="utf-8")
    rp_start = store_m.index("- (NSDictionary<NSString *, NSNumber *> *)replacePackRules:")
    rp_end = store_m.index("- (BOOL)deleteSubscriptionRulesWithID:", rp_start)
    rp_body = store_m[rp_start:rp_end]
    check("[self reloadFromDisk];" in rp_body, "replacePackRules 写盘前未 reloadFromDisk")
    check("_recordDeletedMethodRuleKeys" not in rp_body, "replacePackRules 不应写网络订阅删除账本")
    check("FLEXingRuleSourceSubscription" in rp_body and "subscriptionID = subscriptionID" in rp_body,
          "replacePackRules 未强制 source=Subscription 与 pack: 归属")

    net_m = (ROOT / "Shared/FLEXingNetworkRuleStore.m").read_text(encoding="utf-8")
    ap_start = net_m.index("- (NSDictionary *)applyPackRules:")
    ap_end = net_m.index("- (BOOL)applyPackEnabledByBundle:", ap_start)
    ap_body = net_m[ap_start:ap_end]
    check("[removedSet intersectSet:ownedSet]" in ap_body, "applyPackRules 未限制只删本包 owned UUID")
    check("![ownedSet containsObject:existing.ruleUUID]" in ap_body, "applyPackRules 未跳过非本包同键本地规则")

    pm_m = (ROOT / "Shared/FLEXingPackManager.m").read_text(encoding="utf-8")
    check('strcasestr(path, "flexing")' in pm_m and 'strcasestr(path, "libflex")' in pm_m, "C 路径过滤缺少自身豁免")
    check("FLEXingIsBundleAdmittedForPatches(bundle)" in pm_m, "FLEXingPackRuntime 缺少注入准入门禁")
    check("removedUUIDs:ownedUUIDs" in pm_m, "PackManager 全量同步未清理缩减掉的旧网络规则 UUID")
    check("FLEXingPackNormalizeIntelligenceBlock" in pm_m and "FLEXingPackIntelligenceForBundle" in pm_m,
          "PackManager 未实现 intelligence 解析与查询接口")

    installer_m = (ROOT / "Patches/FLEXingRuleInstaller.m").read_text(encoding="utf-8")
    check("[FLEXingPackRuntime startForBundle:bundleID];" in installer_m and "[FLEXingPackRuntime stop];" in installer_m,
          "RuleInstaller 未接入 PackRuntime start/stop")
    data_m = (ROOT / "FLEXingManager/FLEXingDataViewController.m").read_text(encoding="utf-8")
    check("FLEXingExternalImportKindSmartPack" in data_m and 'isEqualToString:@"packs"' in data_m,
          "DataViewController 缺少 packs 路由或 SmartPack 防误路由分流")

    # 推理引擎接入 ADS 与智能识别中心断言
    scout_m = (ROOT / "Patches/FLEXingGlobalAdScoutController.m").read_text(encoding="utf-8")
    check('import "FLEXingAdIntelligenceEngine.h"' in scout_m and
          "inferGlobalControlPointsForBundle:suggestionBundleID" in scout_m and
          "assessKeyElementForClassName" in scout_m, "ADS 未接入推理引擎的方法点或关键元素评估")
    check("inferenceConfidence >= 90.0" in scout_m, "ADS 默认勾选未利用高置信推理阈值")
    report_m = (ROOT / "Patches/FLEXingSmartReport.m").read_text(encoding="utf-8")
    check('import "FLEXingAdIntelligenceEngine.h"' in report_m and
          "enhanceMethodCandidates:merged" in report_m and "forView:view" in report_m and
          "assessKeyElementForClassName" in report_m, "SmartReport 未接入推理候选与关键元素标注")
    bridge_m = (ROOT / "Patches/FLEXingRuleBridge.m").read_text(encoding="utf-8")
    check("FLEXingRuleActionSkipAdInsertion" in bridge_m and 'rule.value = @"nil"' in bridge_m,
          "RuleBridge 未支持 SkipAdInsertion 或 Object nil 兜底")
    center_m = (ROOT / "Patches/FLEXingSmartCenterController.m").read_text(encoding="utf-8")
    check("inferenceConfidence" in center_m and "拦截广告插入" in center_m, "SmartCenter 未展示推理置信度与新动作")
    pvc_m = (ROOT / "FLEXingManager/FLEXingPackViewController.m").read_text(encoding="utf-8")
    check("isInferencePack = (intelDict.count > 0)" in pvc_m and "isInferencePack ? @" in pvc_m,
          "PackViewController 安装内置/导入预览应以是否带 intelligence 决定自动开启推理")
    check('@"ad-intel-engine-cn", @"jailbreak-bypass-generic", @"jailbreak-bypass-abc"' in pvc_m and
          "uninstallPackWithID:legacyID" in pvc_m, "一键安装内置包未自动清理被合并取代的旧拆分内置包")

    eng_m = (ROOT / "Patches/FLEXingAdIntelligenceEngine.m").read_text(encoding="utf-8")
    check("FLEXingInferHardBlocked" in eng_m and "class_copyMethodList" in eng_m and
          "class_getSuperclass" in eng_m and "[probe validationError]" in eng_m and
          "unsupportedReasonForTypeEncoding" in eng_m, "推理引擎缺少硬黑名单/安全反射/规则预检")
    check("class_getInstanceMethod(" not in eng_m and "class_getClassMethod(" not in eng_m,
          "推理引擎禁止调用会触发 resolveInstanceMethod 的类方法查询 API")
    check("isSubclassOfClass:" not in eng_m, "推理引擎不得向宿主自定义 Class 发送 isSubclassOfClass:（触发 +initialize）")
    # v2.1 能力接线：结构证据（父类/ivar/签名引用）、dyld 镜像过滤、规则检查反馈闭环、tokensNot
    check("FLEXingInferStructuralContext" in eng_m and "class_copyIvarList" in eng_m and
          "objc_copyClassNamesForImage" in eng_m and "_dyld_image_count" in eng_m and
          "FLEXingInferAuditFeedback" in eng_m and "FLEXingRuleAudit snapshotForBundle" in eng_m and
          'pat[@"tokensNot"]' in eng_m,
          "推理引擎缺少 v2.1 结构证据 / 镜像过滤 / 反馈闭环 / tokensNot 接线")
    check('@"tokensNot": tokensNot' in pm_m, "PackManager 未解析 methodPatterns.tokensNot")
    mirror_src = (HERE / "inference_mirror.py").read_text(encoding="utf-8")
    check("BAD_PREFIXES_V21" in mirror_src and "feedback_from_verdicts" in mirror_src and
          "tokensNot" in mirror_src and "referencedClasses" in mirror_src,
          "推理镜像缺少 v2.1 门禁 / 反馈 / tokensNot / 结构上下文对齐")

    mk = (ROOT / "Makefile").read_text(encoding="utf-8")
    check(mk.count("Shared/FLEXingPackManager.m") == 2 and "FLEXingManager/FLEXingPackViewController.m" in mk,
          "Makefile 未在两个编译集中加入 PackManager / PackViewController")
    check(mk.count("Patches/FLEXingAdIntelligenceEngine.m") == 1,
          "Makefile 应只在 Tweak（宿主注入侧）编译集中加入 AdIntelligenceEngine.m 一次")
    # 免手动导入链路：Makefile 显式落 SmartPacks + postinst 预置共享索引 + Manager 启动自动对齐
    check("FLEXingManager.app/SmartPacks" in mk and "__BUILTIN_PACK_VERSION__" in mk,
          "Makefile 必须在打包前显式复制内置 SmartPacks 并向 postinst 注入包版本")
    appdel_m = (ROOT / "FLEXingManager/FLEXingAppDelegate.m").read_text(encoding="utf-8")
    check("FLEXingManagerAutoSyncBuiltInPacks" in appdel_m and "builtInPacks" in appdel_m and
          "installPackData:data enableImmediately:hasIntelligence" in appdel_m,
          "FLEXingAppDelegate 未接入内置包后台自动安装/升级")
    check("unified" in appdel_m and "uninstallPackWithID:legacyID" in appdel_m,
          "AppDelegate 自动同步未清理旧拆分内置包")

    postinst_src = (ROOT / "postinst").read_text(encoding="utf-8")
    check("flexing-smart-pack-cn" in postinst_src and "0.0.0-seeded" in postinst_src,
          "postinst 未预置内置整合包到共享 Preferences")
    import tempfile, shutil
    syn = subprocess.run(["bash", "-n", str(ROOT / "postinst")], capture_output=True, text=True)
    check(syn.returncode == 0, f"postinst shell 语法检查失败：{syn.stderr}")
    # 在沙箱工作区内模拟 postinst 全新安装预置段（改写 PREF_DIRS 与日志/权限命令，验证产出的 JSON 合法）
    with tempfile.TemporaryDirectory(dir=str(ROOT / "Packs"), prefix=".postinst_test_") as td:
        td_p = Path(td)
        app_dir = td_p / "FLEXingManager.app"
        (app_dir / "SmartPacks").mkdir(parents=True)
        shutil.copy2(ROOT / "FLEXingManager/Resources/SmartPacks/flexing-smart-pack-cn.fxpack",
                     app_dir / "SmartPacks/flexing-smart-pack-cn.fxpack")
        p1, p2 = td_p / "pref1", td_p / "pref2"
        p1s, p2s = str(p1).replace("\\", "/"), str(p2).replace("\\", "/")
        inner = postinst_src.split("if [ -n \"$PACK_SRC\" ]; then\n", 1)[1].split("\nelse\n    log \"built-in flexing-smart-pack-cn", 1)[0]
        inner = re.sub(r"PREF_DIRS=[^\n]+\n(?:    if \[ -n \"\$JBROOT\" \]; then\n        PREF_DIRS=[^\n]+\n    fi\n)?",
                       f'PREF_DIRS="{p1s} {p2s}"\n', inner, count=1)
        harness = (
            "set +e\n"
            "log() { :; }\n"
            f'PACK_SRC="{str(app_dir / "SmartPacks/flexing-smart-pack-cn.fxpack").replace(chr(92), "/")}"\n'
            + inner + "\n"
        )
        r = subprocess.run(["bash", "-c", harness], capture_output=True, text=True)
        check(r.returncode == 0, f"postinst 预置模拟执行失败：{r.stderr}")
        idx_files = list(p1.glob("com.github.devnoname120.flexing.packs.json"))
        check(len(idx_files) == 1 and (p2 / "com.github.devnoname120.flexing.packs.json").exists(),
              "postinst 模拟未在全部候选目录生成索引")
        idx_obj = json.loads(idx_files[0].read_text(encoding="utf-8"))
        entry = idx_obj["packs"].get("flexing-smart-pack-cn") or {}
        check(entry.get("enabled") is True and entry.get("version") == "0.0.0-seeded" and
              (p1 / "com.github.devnoname120.flexing.pack.flexing-smart-pack-cn.fxpack").exists(),
              "postinst 预置索引 entry 或 payload 不符合预期")

    raw_lines = [re.sub(r"#.*$", "", ln) for ln in mk.replace("\r\n", "\n").split("\n")]
    logical_lines: list[str] = []
    buf = ""
    for ln in raw_lines:
        stripped = ln.rstrip()
        if stripped.endswith("\\"):
            buf += stripped[:-1] + " "
        else:
            logical_lines.append(buf + ln)
            buf = ""
    target_vars = {"$(TWEAK_NAME)_FILES", "FLEXingManager_FILES"}
    sources_in_lists: list[str] = []
    for line in logical_lines:
        m_start = re.match(r"^([^\s=+]+)\s*(?:\+=|=)\s*(.*)$", line)
        if m_start and m_start.group(1) in target_vars:
            for tok in m_start.group(2).split():
                if tok.endswith((".m", ".mm", ".xm")) and not tok.startswith("$"):
                    sources_in_lists.append(tok)
    missing_sources = sorted({t for t in sources_in_lists if not (ROOT / t).exists()})
    check(len(sources_in_lists) > 50, f"Makefile 源文件列表解析异常（只匹配到 {len(sources_in_lists)} 个源文件）")
    check(not missing_sources, f"Makefile 引用了不存在的源文件：{missing_sources}")

    objc_files = [
        "Shared/FLEXingPackManager.h",
        "Shared/FLEXingPackManager.m",
        "FLEXingManager/FLEXingPackViewController.h",
        "FLEXingManager/FLEXingPackViewController.m",
        "FLEXingManager/FLEXingDataViewController.m",
        "Patches/FLEXingRuleStore.m",
        "Shared/FLEXingNetworkRuleStore.m",
        "Patches/FLEXingAdSDKPresets.m",
        "Patches/FLEXingElementPriors.m",
        "Patches/FLEXingGlobalAdScoutController.m",
        "Patches/FLEXingLaunchAdTerminator.m",
        "Patches/FLEXingRuleInstaller.m",
        "Patches/FLEXingAdControlHeuristics.h",
        "Patches/FLEXingMethodAnalyzer.h",
        "Patches/FLEXingAdIntelligenceEngine.h",
        "Patches/FLEXingAdIntelligenceEngine.m",
        "Patches/FLEXingSmartReport.m",
        "Patches/FLEXingSmartCenterController.m",
        "Patches/FLEXingRuleBridge.m",
    ]
    for rel in objc_files:
        p = ROOT / rel
        assert_balanced(p)
        assert_no_bad_nested_message(p)
        assert_no_primitive_generics(p)
        for imp in re.findall(r'#import\s+"([^"]+)"', p.read_text(encoding="utf-8")):
            local_target = (p.parent / imp).resolve()
            root_target = (ROOT / imp).resolve()
            if not local_target.exists() and not root_target.exists() and "/" in imp:
                check(False, f"{rel}: 找不到 #import \"{imp}\"")

    print(f"\n智能扩展包测试：通过 {passed} 项断言，失败 {len(failures)} 项；Packs/ 方法规则总数 {total_method_rules}（内置整合包仅含 26 条 ABC 越狱规则，0 广告规则）。")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
