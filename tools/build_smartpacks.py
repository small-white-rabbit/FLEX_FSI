#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
build_smartpacks.py — 构建 FLEXing 智能扩展包（FLEXing.Pack/v1，.fxpack = gzip(JSON)）

定位：把 Flex3 补丁、逆向画像与项目实测规则当作「参考资料」提炼成识别先验（intelligence），
运行时驱动多证据推理引擎提升 ADS 全局广告探索与智能识别中心的关键元素 / 关键方法发现能力，
而不是往 App 里塞几千条写死的预置拦截规则；绝不生成 VIP / 会员 / 破解 / 授权绕过规则。

产物（全盘只生成 1 个 .fxpack：Packs/ 与 App 内置 SmartPacks/ 各放同一份字节一致的副本）：
  flexing-smart-pack-cn.fxpack        【唯一扩展包，App 内置】广告识别推理（intelligence + knowledge）
                                      + 通用越狱绑定模板（手动绑定 App 才生效）+ 农行 ABC 专项越狱规则（仅作用于农行 bundle）；
                                      0 条广告拦截规则、0 网络规则，安装即自动开启识别推理。
  实测规则与 Flex3 补丁只在内存中清洗提炼为 intelligence 先验/线索/模式与画像，不再额外输出独立的纯规则包 .fxpack 文件。

全部输出确定性 gzip（mtime=0），方便离线测试比对。脚本只依赖 Python 标准库。
"""

from __future__ import annotations

import argparse
import base64
import collections
import gzip
import json
import os
import plistlib
import re
import sys
import uuid
from pathlib import Path
from typing import Any, Dict, Iterable, List, Optional, Tuple

sys.path.insert(0, str(Path(__file__).resolve().parent))
import inference_mirror as im  # noqa: E402

PACK_FORMAT = "FLEXing.Pack/v1"
BUILT_AT = "2026-12-27T00:00:00Z"
SCHEMA_VERSION = 1

# ObjC FLEXingRuleAction 中的下线/旧动作：10/11/12 (L3) 与 16 (BlockAdHosts) 永不进包。
SUPERSEDED_ACTIONS = {10, 11, 12, 16}
MAX_CONDITIONS = 8

# 条件比较 cmp 枚举（与 FLEXingRuleModel.h FLEXingConditionComparison 一一对应）
CMP_TRUTHY, CMP_FALSY, CMP_EQUALS, CMP_NOT_EQUALS = 0, 1, 2, 3
CMP_CONTAINS, CMP_HAS_PREFIX, CMP_HAS_SUFFIX = 4, 5, 6
CMP_GREATER, CMP_GTE, CMP_LESS, CMP_LTE = 7, 8, 9, 10
CMP_IS_NIL, CMP_NOT_NIL, CMP_KIND_OF_CLASS = 11, 12, 13
CMP_NEEDS_VALUE = {2, 3, 4, 5, 6, 7, 8, 9, 10, 13}
CMP_NUMERIC = {7, 8, 9, 10}

# 值类型（与 FLEXingRuleValueType 一一对应）
VT_VOID, VT_OBJECT, VT_BOOL, VT_INT, VT_FLOAT, VT_STRING, VT_NULL, VT_CLASS, VT_CGRECT, VT_JSON = range(10)

# 对齐 PackManager.m 中的校验常量
TOO_BROAD_PATHS = {"/var", "/usr", "/etc", "/Library", "/Applications", "/private", "/tmp", "/var/jb"}
SENTINEL_KEYPATH = "__flexing_requires_conditions_v2__"

VALID_BUNDLE_RE = re.compile(r"^[A-Za-z0-9._-]{1,200}$")
VALID_PACK_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,79}$")
CLASS_NAME_RE = re.compile(r"^[A-Z_][A-Za-z0-9_]{1,119}$")
CAMEL_TOKENS_RE = re.compile(r"[A-Z]+(?=[A-Z][a-z])|[A-Z]?[a-z]+|[A-Z]+|\d+")

# 明显非广告 / 会员权益 / 破解 / 通用容器类名：不进入精确 adClasses，防止误标普通控件。
NON_AD_EXACT_CLASSES = {
    "AppDelegate", "SceneDelegate", "QadAppDelegate", "ViewController", "RootViewController",
    "MainViewController", "BaseViewController", "UIView", "UIWindow", "UIViewController",
    "UITableView", "UITableViewCell", "UICollectionView", "UICollectionViewCell", "UIButton",
    "UILabel", "UIView", "WindowHelper", "Window", "View", "Button", "SwitchView", "BaseCell",
    "JDMainPageSearchLabel", "JDTabBarNPBadgeView", "JDTabBarBadgeItem", "JDTabBarBadgeView",
    "JDFlexCubeCanvasView", "AliCheckNewVersion", "BBPhoneDownloadModel", "JDTFUpgradeToastView",
    "JDLTLaunchImageModel", "MTGSenderModel", "MTGAutoDaolOperation", "MTGCampaignExpUrlParamUnitItem",
    "ABUDeviceInfo", "ABUDevice", "BUDeviceHelper", "CSJAPIClient", "CSJWKWebViewClient",
    "CSJWKURLSchemeTaskHandlerManager", "GDTNetClientContextInfo", "GDTDeviceManager",
    "GDTSDKConfig", "GDTADConfiguration", "GDTBasePresenter", "GDTBaseIMP", "GDTBaseViewModel",
}
NON_AD_CLASS_SUFFIXES = ("AppDelegate", "BadgeView", "BadgeItem", "SearchLabel", "LaunchImageModel", "ToastView")

# SDK / 广告框架指纹前缀：精确类会优先归入全局 adSDKs（运行时存在该类才算集成，不污染 App 业务候选）。
SDK_FAMILY_PREFIXES: List[Tuple[str, str, str, Tuple[str, ...]]] = [
    ("csj", "穿山甲 / 巨量引擎（逆向补充）", "csj", ("CSJ", "BUAd", "BUNative", "BUSplash", "BUVideo", "BUReward", "BUInterstitial", "BUFull")),
    ("gdt", "优量汇 / 腾讯广告（逆向补充）", "gdt", ("GDT", "QAD", "Qad")),
    ("abu", "ABU / 聚合广告适配（逆向）", "abu", ("ABU",)),
    ("ksad", "快手广告（逆向补充）", "ks", ("KSAd", "KSSplash", "KSFeedAd", "KSInterstitial", "KSReward", "KSNative", "KSFullscreen")),
    ("baidu", "百度广告（逆向补充）", "baidu", ("BaiduMob", "BDM")),
    ("mtg", "Mintegral 汇量（逆向补充）", "mtg", ("MTG",)),
    ("mediation", "第三方聚合适配器（WH / TopOn / Tanx / SigMob 等，仅精确类）", "mediation", ("WHAD", "WH_", "WHTanx", "WHBase", "WHTan", "WHTanx", "WHTan", "Tanx", "TANX", "Sigmob", "WindAd", "WindSplash", "QS", "AQY")),
]

SDK_EXACT_ONLY_PREFIXES = ("WH", "QS", "AQY", "ZH", "ZAD")


def is_valid_bundle(bundle: Any) -> bool:
    if not isinstance(bundle, str) or not bundle:
        return False
    if bundle in ("*", "$target"):
        return False
    return bool(VALID_BUNDLE_RE.match(bundle))


def obj_c_type_tokens(encoding: str) -> List[str]:
    """等价于 FLEXingTypeEncoding typeTokensForTypeEncoding:（跳过类型限定符与尾部偏移数字）。"""
    out: List[str] = []
    p = 0
    n = len(encoding or "")
    quals = set("rnNoORVA")
    while p < n:
        while p < n and encoding[p] in quals:
            p += 1
        while p < n and (encoding[p].isdigit() or encoding[p] == "-"):
            p += 1
        if p >= n:
            break
        start = p
        ch = encoding[p]
        if ch == "@":
            if p + 1 < n and encoding[p + 1] == "?":
                p += 2
            elif p + 1 < n and encoding[p + 1] == '"':
                endq = encoding.find('"', p + 2)
                p = n if endq < 0 else endq + 1
            else:
                p += 1
        elif ch in "{([":
            close = {"{": "}", "(": ")", "[": "]"}[ch]
            depth = 1
            p += 1
            while p < n and depth > 0:
                if encoding[p] == ch:
                    depth += 1
                elif encoding[p] == close:
                    depth -= 1
                p += 1
        elif ch == "b":
            p += 1
            while p < n and encoding[p].isdigit():
                p += 1
        elif ch == "^":
            p += 1
            if p < n:
                p += 1  # 指针指向的类型只影响首字符判断；精确消费交给后续循环也无碍
        else:
            p += 1
        if p <= start:
            p = start + 1
        out.append(encoding[start:p])
        while p < n and (encoding[p].isdigit() or encoding[p] == "-"):
            p += 1
    return out


def dedupe_key_for_rule(r: Dict[str, Any]) -> str:
    b = r.get("bundleIdentifier") or ""
    cls = r.get("className") or "*"
    sel = r.get("selector") or "*"
    layer = r.get("layer")
    if layer == 1:
        return f"{b}|L1:{cls}.{sel}"
    if layer == 2:
        if r.get("preciseTargeting"):
            suffix = r.get("ancestorSignature") or "-"
            if r.get("siblingIndexTargeting"):
                suffix = f"{suffix}#{int(r.get('sameClassIndex') or 0)}"
            return f"{b}|L2:{cls}#{suffix}"
        return f"{b}|L2:{cls}"
    return f"{b}|L3:{cls}"


def validate_condition(cond: Any, type_encoding: str) -> bool:
    if not isinstance(cond, dict):
        return False
    subject = cond.get("subject", 0)
    if subject not in (0, 1, 2):
        return False
    cmp_ = cond.get("cmp", 0)
    if not isinstance(cmp_, int) or isinstance(cmp_, bool) or cmp_ < 0 or cmp_ > 13:
        return False
    key_path = cond.get("keyPath")
    if key_path is not None and not isinstance(key_path, str):
        return False
    if subject == 0 and not key_path:
        return False
    if isinstance(key_path, str) and key_path:
        if any(c.isspace() for c in key_path) or key_path.count(".") + 1 > 4:
            return False
    val = cond.get("value")
    if val is not None and not isinstance(val, (str, int, float)):
        return False
    val_str = "" if val is None else str(val)
    if cmp_ in CMP_NEEDS_VALUE and len(val_str) == 0:
        return False
    if cmp_ in CMP_NUMERIC and val_str:
        try:
            float(val_str)
        except ValueError:
            return False
    tokens = obj_c_type_tokens(type_encoding)
    if subject == 2:
        idx = cond.get("index", 0)
        if not isinstance(idx, int) or isinstance(idx, bool) or idx < 1:
            return False
        if len(tokens) >= 3:
            if idx > len(tokens) - 3:
                return False
            tok = tokens[idx + 2]
            lead = tok[0] if tok else ""
            if lead in "{([^*:":
                return False
            if key_path and lead != "@":
                return False
    return True


def validate_rule(r: Dict[str, Any], is_template: bool = False) -> Optional[str]:
    """返回 None 表示通过；否则返回剔除原因（与 FLEXingRule validationError + PackManager 过滤对齐）。"""
    if not isinstance(r, dict):
        return "not-dict"
    layer = r.get("layer")
    if layer not in (1, 2) or r.get("action") in SUPERSEDED_ACTIONS:
        return "superseded-or-l3"
    b = r.get("bundleIdentifier")
    if is_template:
        if b != "$target":
            return "bad-template-bundle"
    elif not is_valid_bundle(b):
        return "bad-bundle"
    action = r.get("action")
    if not isinstance(action, int) or isinstance(action, bool):
        return "bad-action"
    cls = r.get("className")
    if not isinstance(cls, str) or not cls:
        return "missing-class"
    enc = r.get("typeEncoding") or ""
    if layer == 1:
        sel = r.get("selector")
        if not isinstance(sel, str) or not sel:
            return "missing-selector"
        if not isinstance(enc, str) or not enc:
            return "empty-type-encoding"
        ret = enc[0]
        if ret in "([" or ret == "b":
            return "unsupported-ret-type"
        if ret == "{" and not enc.startswith("{CGRect"):
            return "struct-return"
        if not r.get("abiValidated", True):
            return "abi-not-validated"
        vt = r.get("valueType", 0)
        val = r.get("value")
        if vt == VT_JSON:
            if ret not in ("@", "?"):
                return "json-ret-mismatch"
            try:
                parsed = json.loads(val) if isinstance(val, str) else val
            except Exception:
                return "bad-json-literal"
            if not isinstance(parsed, (dict, list)):
                return "bad-json-literal"
        if vt == VT_CLASS and ret != "#":
            return "class-ret-mismatch"
        if vt == VT_CGRECT and not enc.startswith("{CGRect"):
            return "cgrect-ret-mismatch"
        conds = r.get("conditions") or []
        if not isinstance(conds, list) or len(conds) > MAX_CONDITIONS:
            return "too-many-conditions"
        for c in conds:
            if not validate_condition(c, enc):
                return "invalid-condition"
        if conds and r.get("conditionsMatchAny") is not None and not isinstance(r.get("conditionsMatchAny"), bool):
            return "bad-match-any"
        # 字符串哨兵保护：非多条件规则不能带哨兵 keyPath（否则永远失效）
        if r.get("conditionKeyPath") == SENTINEL_KEYPATH and not conds:
            return "sentinel-without-conditions"
    elif layer == 2:
        if not isinstance(cls, str) or not cls:
            return "missing-l2-class"
    if action == 19:  # CollapseAdCell 硬门禁
        if layer != 2 or int(r.get("detectionConfidence") or 0) < 80 or not r.get("recoverable"):
            return "collapse-admission"
    if action == 18:  # InvokeAdFinish 硬门禁
        v = r.get("value") or ""
        if not v or ":" in v or v == r.get("selector"):
            return "invoke-finish-admission"
    return None


def safe_flex3_rule(bundle: str, cls: str, sel: str, is_class_method: bool,
                    enc: str, action: int, vt: int, value: Optional[str],
                    arg_index: int, name: str, note: str) -> Optional[Dict[str, Any]]:
    """在 ObjC 转换结果之上补一层 ABI 安全性护栏，避免错误 override 类型拼接导致返回值错位。"""
    ret = enc[0] if enc else ""
    tokens = obj_c_type_tokens(enc)
    if action == 2:  # SetArgument
        if arg_index < 1:
            return None
        if len(tokens) >= 3 and arg_index > len(tokens) - 3:
            return None
        if len(tokens) >= 4:
            pchar = tokens[2 + arg_index][:1]
            if vt == VT_STRING and pchar != "@":
                try:
                    float(value or "0")
                    vt = VT_INT
                except Exception:
                    return None
    if action == 0:  # ReturnValue
        if vt == VT_BOOL and ret not in "BCciqs":
            # 对象返回值不能返回 0x1：若原意是 false/nil，安全转成 nil。
            if str(value).upper() in ("NO", "0", "FALSE"):
                return make_l1(bundle, cls, sel, is_class_method, enc, 0, VT_NULL, None, 0, name, note)
            return None
        if vt == VT_STRING and ret not in "@?":
            # 非对象返回字符串字面量没有意义；数值可转数字，否则跳过。
            try:
                float(value or "")
                vt = VT_INT
            except Exception:
                return None
        if vt == VT_INT:
            try:
                int(value or "0", 0)
            except Exception:
                try:
                    float(value or "")
                except Exception:
                    return None
    return make_l1(bundle, cls, sel, is_class_method, enc, action, vt, value, arg_index, name, note)


def make_l1(bundle: str, cls: str, sel: str, is_class_method: bool, enc: str,
            action: int, vt: int, value: Optional[str], arg_index: int,
            name: str, note: str, conditions: Optional[List[Dict[str, Any]]] = None,
            match_any: bool = False, install_phase: str = "onClassLoad") -> Dict[str, Any]:
    r: Dict[str, Any] = {
        "schemaVersion": SCHEMA_VERSION,
        "bundleIdentifier": bundle,
        "layer": 1,
        "className": cls,
        "selector": sel,
        "isClassMethod": bool(is_class_method),
        "typeEncoding": enc or "?",
        "abiValidated": True,
        "action": action,
        "valueType": vt,
        "enabled": False,
        "source": 0,
        "installPhase": install_phase,
        "scope": "persistent",
        "name": name[:120] if name else f"{'+' if is_class_method else '-'}{sel}",
    }
    if note:
        r["note"] = note[:300]
    if value is not None and action != 1:
        r["value"] = str(value)
    if action == 2:
        r["argumentIndex"] = int(arg_index)
    if conditions:
        r["conditions"] = conditions
        if match_any:
            r["conditionsMatchAny"] = True
    return r


def flex3_value_string(override: Dict[str, Any], object_value: bool) -> str:
    vd = override.get("value") if isinstance(override.get("value"), dict) else {}
    v = vd.get("value") if isinstance(vd, dict) else None
    if isinstance(v, bool):
        return "1" if v else "0"
    if isinstance(v, str):
        return v
    if isinstance(v, (int, float)):
        return str(int(v)) if isinstance(v, float) and v.is_integer() else str(v)
    if v is None:
        return "(FLNULL)" if object_value else "0"
    return str(v)


def flex3_value_type(override: Dict[str, Any], type_encoding: str, for_argument: bool) -> int:
    td = override.get("type") if isinstance(override.get("type"), dict) else {}
    t = td.get("type")
    t = int(t) if isinstance(t, (int, float)) and not isinstance(t, bool) else 0
    if t == 6:
        return VT_BOOL
    if t == 1:
        return VT_STRING
    if not for_argument and type_encoding:
        ret = type_encoding[0]
        if ret in "BC":
            return VT_BOOL
        if ret in ("f", "d"):
            return VT_FLOAT
        if ret == "@":
            return VT_STRING
        if ret == "v":
            return VT_VOID
    if t == 14:
        return VT_FLOAT
    return VT_INT


def convert_flex3_unit(bundle: str, unit: Dict[str, Any], patch_name: str) -> Tuple[Optional[Dict[str, Any]], str]:
    method = unit.get("methodObjc") if isinstance(unit.get("methodObjc"), dict) else None
    if not method:
        return None, "no-method-objc"
    cls = method.get("className") or ""
    sel = method.get("selector") or ""
    if not cls or not sel:
        return None, "missing-class-or-selector"
    is_class = method.get("prefix") == "+"
    enc = method.get("typeEncoding") if isinstance(method.get("typeEncoding"), str) else ""
    overrides = [o for o in (unit.get("overrides") or []) if isinstance(o, dict)]
    ret_ov = None
    arg_ov = None
    for ov in overrides:
        a = int(ov.get("argument") or 0)
        if a == 0:
            ret_ov = ov
        elif arg_ov is None:
            arg_ov = ov
    name = unit.get("name") if isinstance(unit.get("name"), str) and unit.get("name") else f"{'+' if is_class else '-'}{sel}"
    # 混合补丁原名称常含「破解VIP/会员/解锁」等字样，不写入纯广告规则的备注，避免误导与审计混淆。
    if patch_name and re.search(r"vip|破解|会员|解锁|无限看", patch_name, re.I):
        note = "Flex3 去广告补丁精选（混合补丁，仅保留去广告单元）"
    else:
        note = f"Flex3：{patch_name}" if patch_name else "Flex3 补丁"

    if ret_ov:
        vt = flex3_value_type(ret_ov, enc, False)
        if vt == VT_VOID:
            action, vt, value, arg = 1, VT_VOID, None, 0
        else:
            action = 0
            value = flex3_value_string(ret_ov, vt == VT_STRING)
            arg = 0
    elif arg_ov:
        action = 2
        arg = int(arg_ov.get("argument") or 0)
        vt = flex3_value_type(arg_ov, enc, True)
        value = flex3_value_string(arg_ov, vt == VT_STRING)
    else:
        action, vt, value, arg = 1, VT_VOID, None, 0

    # Flex3 空字符串 typeEncoding 不能进 L1：转成通配 "?" 仅供无参数条件的返回值覆盖，否则丢弃。
    if not enc:
        if action == 0:
            # 无参数条件时 "?" 通配返回类型由 UnitEngine 原生解析；其余无编码情况保守放弃。
            enc = "?@0:8"
        else:
            return None, "empty-encoding-nonreturn"

    rule = safe_flex3_rule(bundle, cls, sel, is_class, enc, action, vt, value, arg, name, note)
    if not rule:
        return None, "unsafe-override-type"
    rule["installPhase"] = "onClassLoad"
    err = validate_rule(rule)
    if err:
        return None, err
    return rule, "ok"


def deterministic_uuid(seed: str) -> str:
    return str(uuid.uuid5(uuid.NAMESPACE_URL, seed)).upper()


def finalize_method_rules(rules: Iterable[Dict[str, Any]], pack_id: str,
                          dedupe_first: bool = True) -> Tuple[List[Dict[str, Any]], int]:
    """包级去重（按引擎 mergedSnapshot 同口径 deduplicationKey）并写入确定性 ruleUUID / enabled=NO。"""
    seen = set()
    out: List[Dict[str, Any]] = []
    dropped = 0
    for r in rules:
        err = validate_rule(r, is_template=False)
        if err:
            dropped += 1
            continue
        key = dedupe_key_for_rule(r)
        if key in seen:
            dropped += 1
            continue
        seen.add(key)
        r = dict(r)
        r["ruleUUID"] = deterministic_uuid(f"{pack_id}:{key}")
        r["enabled"] = False
        r["schemaVersion"] = SCHEMA_VERSION
        r["source"] = 0
        r.pop("subscriptionID", None)
        r.pop("subscriptionName", None)
        r.pop("pinned", None)
        out.append(r)
    return out, dropped


def gzip_deterministic(data: bytes) -> bytes:
    import io
    buf = io.BytesIO()
    with gzip.GzipFile(filename="", mode="wb", fileobj=buf, compresslevel=9, mtime=0) as f:
        f.write(data)
    return buf.getvalue()


def write_pack(pack_dir: Path, app_res_dir: Optional[Path], pack: Dict[str, Any]) -> Tuple[Path, int, int]:
    # 清理未用的空数组 / 空字典，减小包体；schemaVersion 恒为规则级字段（包级为 FLEXing.Pack/v1）。
    for key in ("methodRules", "networkRules"):
        if not pack.get(key):
            pack[key] = []
    if not pack.get("networkRules"):
        pack.pop("networkRules", None)
    raw = json.dumps(pack, ensure_ascii=False, sort_keys=True, separators=(",", ":")).encode("utf-8")
    gz = gzip_deterministic(raw)
    pid = pack["id"]
    pack_dir.mkdir(parents=True, exist_ok=True)
    out_path = pack_dir / f"{pid}.fxpack"
    out_path.write_bytes(gz)
    app_len = 0
    if app_res_dir is not None:
        app_res_dir.mkdir(parents=True, exist_ok=True)
        (app_res_dir / f"{pid}.fxpack").write_bytes(gz)
        app_len = (app_res_dir / f"{pid}.fxpack").stat().st_size
    # 自检：写出的包必须可 gunzip 且 JSON 往返一致
    assert gzip.decompress(out_path.read_bytes()) == raw
    return out_path, len(raw), app_len or len(gz)


def write_embedded_baseline_header(project_root: Path, gz: bytes, pack: Dict[str, Any]) -> Path:
    """把内置整合包的 gzip 字节写成 base64 头文件，编译进注入侧与管理端二进制。

    运行时 PackManager 直接解析这份基线提供 intelligence / knowledge，
    不依赖管理端安装或开关扩展包；.fxpack 资源仍用于管理页安装、落盘规则与越狱绑定。
    """
    b64 = base64.b64encode(gz).decode("ascii")
    lines = [b64[i:i + 96] for i in range(0, len(b64), 96)]
    quoted = "\n".join(f'    @"{ln}"' for ln in lines)
    header = (
        "//\n"
        "//  FLEXingBuiltInPackData.h\n"
        "//  FlexPatch — 内置识别情报基线（由 tools/build_smartpacks.py 自动生成，请勿手改）\n"
        "//\n"
        "//  源：FLEXingManager/Resources/SmartPacks/%s.fxpack（FLEXing.Pack/v1，gzip）。\n"
        "//  PackManager 把它解析成常驻的 intelligence / knowledge 基线，供 ADS 与智能识别中心\n"
        "//  始终读取，不依赖管理端安装或开启扩展包。\n"
        "//\n\n"
        "#pragma once\n\n"
        '#define FLEXING_BUILTIN_PACK_ID @"%s"\n'
        '#define FLEXING_BUILTIN_PACK_VERSION @"%s"\n\n'
        "static NSString * const kFLEXingBuiltInPackBase64 =\n"
        "%s;\n"
    ) % (pack["id"], pack["id"], pack["version"], quoted)
    out = project_root / "Shared" / "FLEXingBuiltInPackData.h"
    out.write_text(header, encoding="utf-8")
    return out


def camel_tokens(s: str) -> List[str]:
    return [t.lower() for t in CAMEL_TOKENS_RE.findall(s or "")]


# ─────────────────────────────────────────────────────────────────────────────
# Pack 1：逆向广告识别知识画像包（纯 knowledge）
# ─────────────────────────────────────────────────────────────────────────────

SDK_SAFE_PREFIXES_FOR_GROUP: Dict[str, List[str]] = {
    "csj": ["CSJ"],  # BU 前缀过长歧义，BU* 只走精确类
    "gdt": ["GDT"],
    "abu": ["ABUAd", "ABUBanner", "ABUNative", "ABUSplash", "ABUInterstitial", "ABUDraw"],
    "ksad": ["KSAd", "KSSplash"],
    "baidu": ["BaiduMob"],
    "mtg": ["MTG"],
    "mediation": [],  # 聚合适配器只用精确类，绝不拿 WH / QS / AQY 等短前缀乱匹配业务类
}


def sdk_group_for_class(cls: str) -> Optional[str]:
    for gid, _name, _key, prefixes in SDK_FAMILY_PREFIXES:
        for p in prefixes:
            if cls.startswith(p):
                # QS / AQY 仅接受带 Adapter/Ad/Splash 语义的类，避免普通 QS 类
                if p in ("QS", "AQY"):
                    if not any(w in cls for w in ("Adapter", "AdView", "Splash", "AdSlot", "Reward", "Interstitial", "Feed")):
                        return None
                return gid
    return None


def build_pack_knowledge(reverse_dir: Path, measured: List[Dict[str, Any]], stats: Dict[str, Any]) -> Dict[str, Any]:
    final_rules = json.loads((reverse_dir / "final_rules.json").read_text(encoding="utf-8"))
    rules_meta = json.loads((reverse_dir / "rules.json").read_text(encoding="utf-8"))
    per_dylib = final_rules.get("per_dylib") or []

    # 1) 全局 SDK 指纹分组（精确类集合，运行时类表命中才算集成）
    sdk_classes: Dict[str, set] = collections.defaultdict(set)
    ad_token_classes = set(rules_meta.get("ad_classes") or {})

    # 2) 每 App 非 SDK 的精确广告类画像 + 开屏专用类画像
    bundle_ad_classes: Dict[str, set] = collections.defaultdict(set)
    bundle_launch_classes: Dict[str, set] = collections.defaultdict(set)

    def consider_class(cls: str, bundles: List[str]) -> None:
        if not isinstance(cls, str) or not CLASS_NAME_RE.match(cls):
            stats["knowledge_reject_shape"] += 1
            return
        if cls in NON_AD_EXACT_CLASSES or cls.endswith(NON_AD_CLASS_SUFFIXES):
            stats["knowledge_reject_generic"] += 1
            return
        gid = sdk_group_for_class(cls)
        # 明确的广告 SDK 精确类归入全局 SDK 分组（不直接灌进 App 的静态候选列表）
        sdk_hit = (cls in ad_token_classes or any(w in cls for w in ("Ad", "AD", "Splash", "Banner", "Adapter", "Interstitial", "Reward")))
        if gid == "mediation":
            sdk_hit = bool(re.search(r"Adapter|Ad[A-Z]|AD[A-Z]|Splash|Interstitial|Reward|Banner|Tanx", cls))
        if gid and sdk_hit:
            if len(cls) >= 4:
                sdk_classes[gid].add(cls)
        is_launch = bool(re.search(r"splash|kaiping|openscreenad|launchad", cls, re.I))
        toks = set(camel_tokens(cls))
        has_ad_semantic = bool(toks & {"ad", "ads", "qad", "adv", "adx", "buad", "splash", "banner", "interstitial", "advert", "promo", "commercial"})
        has_ad_semantic = has_ad_semantic or bool(re.search(r"Ad[A-Z]|ADView|ADView|AdView|AdModel|AdCell|AdsManager", cls))
        good_bundles = [b for b in bundles if is_valid_bundle(b) and not b.startswith("com.apple.")]
        if not good_bundles:
            return
        for b in good_bundles:
            if is_launch and not cls.endswith(("Service", "DataManager", "Model", "Helper")):
                bundle_launch_classes[b].add(cls)
            # 非 SDK 专属前缀的 App 广告类进 per-bundle adClasses（避免 SDK 类把 220 静态候选位撑满）
            if has_ad_semantic and (not gid or gid == "mediation"):
                bundle_ad_classes[b].add(cls)

    for item in per_dylib:
        bs = [b for b in (item.get("bundles") or []) if isinstance(b, str)]
        for cls in (item.get("ad_classes") or []):
            consider_class(cls, bs)

    # 3) 项目实测规则派生的 ground-truth 广告类与开屏类（按真实 bundle 归属）
    for r in measured:
        b = r.get("bundleIdentifier")
        cls = r.get("className")
        if not is_valid_bundle(b) or not isinstance(cls, str) or not CLASS_NAME_RE.match(cls):
            continue
        if cls in NON_AD_EXACT_CLASSES or cls.endswith(NON_AD_CLASS_SUFFIXES):
            continue
        ad_type = r.get("adType") or 0
        if int(ad_type) == 1 or re.search(r"splash|kaiping", cls, re.I):
            bundle_launch_classes[b].add(cls)
        if r.get("layer") == 2 or re.search(r"ad|splash|banner|promo", cls, re.I):
            if not sdk_group_for_class(cls):
                bundle_ad_classes[b].add(cls)

    # 汇总 knowledge（各列表截断到 PackManager 上限以内：adClasses 单 App 上限 1500）
    knowledge: Dict[str, Any] = {}
    ad_map = {b: sorted(s)[:1200] for b, s in sorted(bundle_ad_classes.items()) if s}
    launch_map = {b: sorted(s)[:600] for b, s in sorted(bundle_launch_classes.items()) if s}
    knowledge["adClasses"] = ad_map
    if launch_map:
        knowledge["launchClasses"] = launch_map

    sdk_groups: List[Dict[str, Any]] = []
    group_names = {g[0]: g[1] for g in SDK_FAMILY_PREFIXES}
    for gid in sorted(sdk_classes.keys()):
        classes = sorted(sdk_classes[gid])[:1200]
        if not classes:
            continue
        sdk_groups.append({
            "sdkKey": f"reverse.{gid}",
            "name": group_names.get(gid, gid)[:80],
            "prefixes": SDK_SAFE_PREFIXES_FOR_GROUP.get(gid, [])[:50],
            "classes": classes,
            "frameworkHints": [],
        })
    # 补充一组「实测开屏 SDK 外常见类前缀外的广告适配器」聚合指纹（精确类，防误报）
    if sdk_groups:
        knowledge["adSDKs"] = sdk_groups

    stats["knowledge_ad_classes_total"] = sum(len(v) for v in ad_map.values())
    stats["knowledge_launch_classes_total"] = sum(len(v) for v in launch_map.values())
    stats["knowledge_sdk_groups"] = len(sdk_groups)

    return {
        "format": PACK_FORMAT,
        "id": "ad-intel-profiles-cn",
        "version": "1.0.0",
        "title": "国内广告与开屏识别画像库（逆向精选）",
        "summary": (
            f"来自 241 个去广告 tweak 逆向与 8 个 App 实测规则整理的类级画像：{stats['knowledge_ad_classes_total']} 个 App 专属广告类引用、"
            f"{stats['knowledge_launch_classes_total']} 个开屏类引用、{len(sdk_groups)} 组广告 SDK 精确类指纹。开启后只影响对应 App 的识别先验与静态候选排序，"
            "不会自动生成 Hook，不修改任何已有规则。"
        ),
        "category": "knowledge",
        "author": "FLEXing 内置情报",
        "builtAt": BUILT_AT,
        "knowledge": knowledge,
    }


# ─────────────────────────────────────────────────────────────────────────────
# Pack 2：项目实测规则精选包（8 个 App 的 1142 条真实规则）
# ─────────────────────────────────────────────────────────────────────────────

def build_pack_measured(measured: List[Dict[str, Any]], stats: Dict[str, Any]) -> Dict[str, Any]:
    cleaned: List[Dict[str, Any]] = []
    reason_counts: collections.Counter = collections.Counter()
    for r in measured:
        if not isinstance(r, dict):
            reason_counts["not-dict"] += 1
            continue
        cp = dict(r)
        # 包导入时由 PackManager 统一置 enabled=NO、source=Local，这里只保留内容与校验必需字段
        cp["enabled"] = False
        cp["source"] = 0
        cp["schemaVersion"] = 1
        cp.pop("subscriptionID", None)
        cp.pop("subscriptionName", None)
        note = cp.get("note") or ""
        src_tag = "实测导出精选"
        if src_tag not in note:
            cp["note"] = (note + " · " + src_tag).strip(" ·")
        err = validate_rule(cp)
        if err:
            reason_counts[err] += 1
            continue
        cleaned.append(cp)

    rules, dedup_dropped = finalize_method_rules(cleaned, "measured-ad-rules-cn")
    stats["measured_skipped"] = dict(reason_counts)
    stats["measured_dedup_dropped"] = dedup_dropped

    # 附带 L2 精确广告视图类画像，帮助 ads 静态候选发现同类容器
    ad_by_bundle: Dict[str, set] = collections.defaultdict(set)
    for r in rules:
        cls = r.get("className") or ""
        b = r.get("bundleIdentifier") or ""
        if CLASS_NAME_RE.match(cls) and (r.get("layer") == 2 or re.search(r"Ad|Adview|Advert|Splash", cls)):
            if not sdk_group_for_class(cls) and cls not in NON_AD_EXACT_CLASSES:
                ad_by_bundle[b].add(cls)
    knowledge = {"adClasses": {b: sorted(v) for b, v in sorted(ad_by_bundle.items()) if v}}

    bundles = sorted({r["bundleIdentifier"] for r in rules})
    return {
        "format": PACK_FORMAT,
        "id": "measured-ad-rules-cn",
        "version": "1.0.0",
        "title": "实测去广告规则精选（UC / 我爱卡 / 虎扑等 8 个 App）",
        "summary": (
            f"来自项目实测导出的 {len(measured)} 条规则清洗去重后保留 {len(rules)} 条，覆盖 {len(bundles)} 个 Bundle ID。"
            "包含开屏跳过、返回空数组/字典（JSON 字面量）、广告数组过滤、元素隐藏等已验证组合。安装默认关闭，请按 App 单独开启测试。"
        ),
        "category": "ad",
        "author": "项目实测用户导出",
        "builtAt": BUILT_AT,
        "methodRules": rules,
        "knowledge": knowledge,
    }


# ─────────────────────────────────────────────────────────────────────────────
# Pack 3：Flex3 去广告精选规则包
# ─────────────────────────────────────────────────────────────────────────────

FLEX3_SKIP_BUNDLE_PREFIXES = ("com.apple.", "com.flex.")
FLEX3_SKIP_BUNDLES = {"com.tencent.xin"}  # 微信屏蔽越狱+防撤回：非纯广告，防撤回不进广告包
FLEX3_BAD_UNIT_TOKENS = [
    "vip", "svip", "会员", "破解", "解锁", "无限看", "特权", "权益", "付费", "购买解锁",
    "防撤回", "撤回", "revoke", "水印", "watermark", "画质", "清晰度", "帧率", "倍速解锁",
    "快门", "shutter", "文件夹", "folder", "角标", "badge", "dock", "手电筒", "flashlight",
    "去限制", "越狱", "jailbreak",
]
FLEX3_AD_TOKENS = {"ad", "ads", "advert", "advertise", "advertisement", "splash", "banner", "interstitial", "guanggao"}


def flex3_unit_is_ad_relevant(cls: str, sel: str, name: str) -> bool:
    s = f"{cls} {sel} {name}".lower()
    if any(tok in s for tok in FLEX3_BAD_UNIT_TOKENS):
        return False
    full = f"{cls} {sel} {name}"
    if "广告" in full or "开屏" in full:
        return True
    for part in (cls, sel, name):
        toks = set(camel_tokens(part or ""))
        if toks & FLEX3_AD_TOKENS:
            return True
        low = (part or "").lower()
        if "splash" in low or "guanggao" in low:
            return True
    return False


def build_pack_flex3(patches_plist_path: Path, stats: Dict[str, Any]) -> Dict[str, Any]:
    root = plistlib.loads(patches_plist_path.read_bytes())
    patches = root.get("patches") or []
    reason_counts: collections.Counter = collections.Counter()
    converted: List[Dict[str, Any]] = []
    source_patch_names: set = set()

    for pt in patches:
        if not isinstance(pt, dict):
            continue
        bid = pt.get("appIdentifier") or ""
        pname = pt.get("name") if isinstance(pt.get("name"), str) else ""
        if not isinstance(bid, str) or "." not in bid or bid.startswith(FLEX3_SKIP_BUNDLE_PREFIXES) or bid in FLEX3_SKIP_BUNDLES:
            reason_counts["non-ad-or-system-bundle-patch"] += 1
            continue
        if not is_valid_bundle(bid):
            reason_counts["invalid-bundle"] += 1
            continue
        patch_kept = 0
        for u in pt.get("units") or []:
            if not isinstance(u, dict):
                reason_counts["unit-not-dict"] += 1
                continue
            m = u.get("methodObjc") if isinstance(u.get("methodObjc"), dict) else {}
            cls, sel, uname = m.get("className") or "", m.get("selector") or "", u.get("name") or ""
            if not flex3_unit_is_ad_relevant(cls, sel, uname):
                reason_counts["vip-or-non-ad-unit"] += 1
                continue
            rule, st = convert_flex3_unit(bid, u, pname)
            if not rule:
                reason_counts[st] += 1
                continue
            converted.append(rule)
            patch_kept += 1
        if patch_kept > 0:
            source_patch_names.add(pname or bid)

    rules, dedup_dropped = finalize_method_rules(converted, "flex3-ad-patches-cn")
    stats["flex3_filter_counts"] = dict(reason_counts)
    stats["flex3_pre_dedup"] = len(converted)
    stats["flex3_dedup_dropped"] = dedup_dropped
    bundles = sorted({r["bundleIdentifier"] for r in rules})

    return {
        "format": PACK_FORMAT,
        "id": "flex3-ad-patches-cn",
        "version": "1.0.0",
        "title": f"Flex3 经典去广告补丁精选（{len(source_patch_names)} 个补丁来源）",
        "summary": (
            f"由社区 Flex3 patches.plist 转换并严选：{len(converted)} 条候选去重后 {len(rules)} 条 L1 规则，覆盖 {len(bundles)} 个 Bundle ID。"
            "已剔除 SpringBoard/相机/系统设置等非广告补丁、非标准别名（如 youdaoPro）、全部 VIP/破解/防撤回/水印类单元及结构体返回方法。"
            "规则年代跨度大（2019–2026），请只在对应 App 上小批量开启验证。"
        ),
        "category": "ad",
        "author": "Flex3 社区补丁整理",
        "builtAt": BUILT_AT,
        "methodRules": rules,
    }


# ─────────────────────────────────────────────────────────────────────────────
# Pack 4 / 5：越狱检测兼容包
# ─────────────────────────────────────────────────────────────────────────────

# 高信号越狱路径子串（供 ObjC fileExistsAtPath: 与 C 层 stat/lstat/access/fopen/opendir 共用）
JB_PATH_SUBSTRINGS = [
    "/Applications/Cydia.app",
    "/Applications/Sileo.app",
    "/Applications/Zebra.app",
    "/Applications/Filza.app",
    "checkproxybypass",
    "/var/binpack",
    ".jbroot",
    "/usr/sbin/sshd",
    "/etc/apt",
    "libhooker",
    "libsubstitute",
    "ellekit",
    "Serotonin",
    "serotonin",
    "Dopamine",
    "dopamine",
    "TweakInject",
    "Substrate.framework",
    "/var/jb/Applications",
    "/var/jb/Library/MobileSubstrate",
    "/Library/MobileSubstrate",
]

# 顶层 fileExistsAtPath: 单规则最多 8 个「任一满足」条件（同一 class+selector 只能存在一条 L1 规则）
JB_OBJC_FILE_TOP8 = [
    "/Applications/Cydia.app",
    "/Applications/Sileo.app",
    "/Applications/Zebra.app",
    "/Applications/Filza.app",
    "checkproxybypass",
    "/var/binpack",
    ".jbroot",
    "/usr/sbin/sshd",
]

# URL Scheme 前缀（避开 TrollStore 等可能仅用于侧载而未越狱的场景，降低误伤）
JB_SCHEME_PREFIXES = ["cydia://", "sileo://", "zbra://", "zebra://", "filza://", "installer://"]


def make_jb_file_rule(bundle: str, is_template: bool, top_substrings: List[str], title: str) -> Dict[str, Any]:
    conds = [{"subject": 2, "index": 1, "cmp": CMP_CONTAINS, "value": v} for v in top_substrings[:MAX_CONDITIONS]]
    return make_l1(
        bundle, "NSFileManager", "fileExistsAtPath:", False, "B24@0:8@16",
        0, VT_BOOL, "NO", 0, title,
        "命中高信号越狱路径子串时返回 NO（不区分大小写包含）；未命中走原实现。",
        conditions=conds, match_any=True,
    )


def make_jb_scheme_rule(bundle: str, schemes: List[str], title: str) -> Dict[str, Any]:
    conds = [
        {"subject": 2, "index": 1, "keyPath": "absoluteString", "cmp": CMP_HAS_PREFIX, "value": s}
        for s in schemes[:MAX_CONDITIONS]
    ]
    return make_l1(
        bundle, "UIApplication", "canOpenURL:", False, "B24@0:8@16",
        0, VT_BOOL, "NO", 0, title,
        "目标 URL 以常见越狱工具 scheme 开头时返回 NO；其余 URL 原样放行。",
        conditions=conds, match_any=True,
    )


def build_pack_jb_generic(stats: Dict[str, Any]) -> Dict[str, Any]:
    file_rule = make_jb_file_rule("$target", True, JB_OBJC_FILE_TOP8, "越狱文件探测拦截（参数1任一命中）")
    scheme_rule = make_jb_scheme_rule("$target", JB_SCHEME_PREFIXES, "越狱 URL Scheme 探测拦截")
    for r in (file_rule, scheme_rule):
        assert validate_rule(r, is_template=True) is None, validate_rule(r, is_template=True)

    return {
        "format": PACK_FORMAT,
        "id": "jailbreak-bypass-generic",
        "version": "1.0.0",
        "title": "通用越狱检测兼容包（按 App 绑定）",
        "summary": (
            "提供两层互补防护：① 绑定后自动生成 NSFileManager fileExistsAtPath:（8 组高信号路径任一命中即 NO）与 "
            "UIApplication canOpenURL:（6 组越狱 scheme 前缀命中即 NO）L1 条件规则；② 为该 App 开启底层 C 函数 "
            "stat/lstat/access/fopen/opendir 的越狱路径隐藏与 getenv(DYLD_INSERT_LIBRARIES) 清空。"
            "仅对绑定且已授权注入的 App 生效，FLEXing 自身路径已豁免。sysctl / dyld 镜像枚举不在通用包自动 Hook 范围内。"
        ),
        "category": "jailbreak",
        "author": "FLEXing 内置",
        "builtAt": BUILT_AT,
        "jailbreak": {
            "paths": JB_PATH_SUBSTRINGS,
            "schemes": JB_SCHEME_PREFIXES,
            "methodTemplates": [file_rule, scheme_rule],
            "notes": [
                "在「智能扩展包」详情页点「从已安装 App 中选择绑定」即可应用到指定 App；绑定会立即开启该 App 的覆盖开关。",
                "不自动开启 autoBundles，避免未确认的应用被静默修改越狱检测结果。",
                "C 层路径隐藏只匹配以 / 开头的绝对路径，并自动放行含 flexing/libflex 等关键词的自身文件路径。",
            ],
        },
    }


def build_pack_jb_abc(abc_dir: Path, stats: Dict[str, Any]) -> Dict[str, Any]:
    abc_bundle = "com.bankabc.iphonerelease"
    raw_rules = json.loads((abc_dir / "rules.json").read_text(encoding="utf-8"))
    cleaned: List[Dict[str, Any]] = []
    reason_counts: collections.Counter = collections.Counter()

    for r in raw_rules:
        cp = dict(r)
        cp["bundleIdentifier"] = abc_bundle
        cp["enabled"] = False
        cp["source"] = 0
        cp["schemaVersion"] = 1
        cp["abiValidated"] = True
        cp.pop("subscriptionID", None)
        cp.pop("subscriptionName", None)
        # 原规则首条 fileExistsAtPath: 含弱子串 "jb"（会误伤正常含 jb 文件名）和过泛 "Applications/"、"sshd"：换为高信号子串。
        if cp.get("className") == "NSFileManager" and cp.get("selector") == "fileExistsAtPath:":
            cp = make_jb_file_rule(abc_bundle, False, JB_OBJC_FILE_TOP8, "农行文件路径越狱检测拦截（高信号 8 条件）")
            cp["installPhase"] = "onClassLoad"
        # presentViewController 等带条件规则必须保留显式编码（已有 v48@0:8@16B24@?32，不会落入 conditionsNeedForwarding）
        note = cp.get("note") or ""
        tag = "农行 ABC 专项逆向"
        if tag not in note:
            cp["note"] = (note + " · " + tag).strip(" ·")
        err = validate_rule(cp)
        if err:
            reason_counts[err] += 1
            continue
        cleaned.append(cp)

    # 补充 canOpenURL: scheme 规则（原 25 条没有覆盖 URL Scheme 探测）
    cleaned.append(make_jb_scheme_rule(abc_bundle, JB_SCHEME_PREFIXES, "农行 URL Scheme 越狱探测拦截"))
    rules, dedup_dropped = finalize_method_rules(cleaned, "jailbreak-bypass-abc")
    stats["abc_filter_counts"] = dict(reason_counts)
    stats["abc_dedup_dropped"] = dedup_dropped

    clean_paths = [p for p in JB_PATH_SUBSTRINGS if len(p) >= 5 and p not in TOO_BROAD_PATHS]
    return {
        "format": PACK_FORMAT,
        "id": "jailbreak-bypass-abc",
        "version": "1.0.0",
        "title": "农业银行（ABC）越狱与风控弹窗兼容包",
        "summary": (
            f"基于农行 iOS 客户端实测逆向报告整理：{len(rules)} 条针对 {abc_bundle} 的 L1 规则"
            "（isJailbroken 系列返回 NO、dangerousEnvs/Images 返回空数组或空字典、代理检测返回值、越狱弹窗 message/title 条件跳过、"
            "文件路径与 URL Scheme 检测），并预置农行专属底层 C 路径隐藏画像。安装后默认开启对农行的自动绑定但包总开关关闭，确认开启后生效。"
        ),
        "category": "jailbreak",
        "author": "ABC 逆向分析",
        "builtAt": BUILT_AT,
        "methodRules": rules,
        "jailbreak": {
            "paths": clean_paths,
            "schemes": JB_SCHEME_PREFIXES,
            "autoBundles": [abc_bundle],
            "profiles": {
                abc_bundle: {
                    "paths": clean_paths,
                    "schemes": JB_SCHEME_PREFIXES,
                    "cPathFilter": True,
                }
            },
            "notes": [
                "已对「包启用」的 com.bankabc.iphonerelease 自动启用 profiles 路径隐藏（无需手动绑定模板）。",
                "install 时通过 autoBundles 预写越狱绑定记录，使详情页可直接查看/解绑该 App。",
            ],
        },
    }


def load_measured(reverse_dir: Path) -> List[Dict[str, Any]]:
    data = json.loads((reverse_dir / "FLEXingRules-8个应用-20261216-1511.json").read_text(encoding="utf-8"))
    if not isinstance(data, list):
        raise ValueError("实测规则文件顶层应为数组")
    return data


# ─────────────────────────────────────────────────────────────────────────────
# Pack 6（旗舰）：识别与推理情报包（intelligence + knowledge，0 条预置拦截规则）
# ─────────────────────────────────────────────────────────────────────────────

# 非控制点 / 易把广告留在屏幕上的关闭类 selector，不进入泛化先验与精确线索。
CLOSE_OR_DISMISS_PREFIXES = ("close", "dismiss", "removefrom", "dismissview")

# 属性/视觉样板 setter、delegate 存取与编译器生成函数不是广告「控制点」，不进先验与线索。
BOILERPLATE_SELECTORS = {
    "backgroundcolor", "setbackgroundcolor:", "backgroundimage", "setbackgroundimage:",
    "delegate", "setdelegate:", "datasource", "setdatasource:", "carddelegate", "setcarddelegate:",
    "mediator", "setmediator:", "toolbaritems", "ecpm", "ecpmlevel", "fetchdelay", "setfetchdelay:",
    "toleratetimeout", "settoleratetimeout:", "splashzoomoutview", "adid",
}


def _is_close_or_dismiss(sel: str) -> bool:
    low = (sel or "").lower()
    if "." in sel or low in BOILERPLATE_SELECTORS or "fontsize" in low:
        return True
    # 关闭/退出类动作（adClose/closeAd/dismissAd/splashAdClosed:/handleSkipVideo 等）不进入先验与线索：
    # Skip 它们会让广告关闭流程不执行，广告一直留在屏幕上（用户实测 adClose 反馈）。
    if im.is_close_or_exit_action(sel):
        return True
    return any(low.startswith(p) for p in CLOSE_OR_DISMISS_PREFIXES + ("decrypt",))


def ad_type_for_class_name(cls: str) -> int:
    """对齐 FLEXingInferAdTypeForClass 的 1~6 分类（None=0）。"""
    low = (cls or "").lower()
    if any(s in low for s in ("splash", "launchad", "startad", "openad", "kaiping", "coldstart")):
        return 1  # Launch
    if "interstitial" in low or "fullscreenad" in low or "reward" in low:
        return 4  # Interstitial
    if "banner" in low:
        return 3  # Banner
    if "float" in low:
        return 5  # Floating
    if im.has_ad_core_token(im.infer_tokens(cls)):
        return 2  # Feed
    return 0


def curated_method_patterns() -> List[Dict[str, Any]]:
    """精调的高确定性方法模式（非数据驱动黑盒，全部可在详情页审计）。

    语义：非空字段之间 AND；tokensAll 全部命中、tokensAny 命中其一、substringsAny 命中其一、
    paramTypeTokens 指定参数类型子串命中其一。needAdContext=True 要求类本身已有广告上下文。
    """
    out: List[Dict[str, Any]] = []

    def add(pid: str, label: str, strategy: str, score: int,
            tokens_all: Optional[List[str]] = None, tokens_any: Optional[List[str]] = None,
            sub: Optional[List[str]] = None, ptype: Optional[List[str]] = None,
            pidx: int = 1, ret: Optional[List[str]] = None, maxp: int = 2,
            ctx: bool = False, uiview_ex: bool = False, not_toks: Optional[List[str]] = None) -> None:
        out.append({
            "id": pid,
            "label": label,
            "strategy": strategy,
            "score": int(score),
            "tokensAll": [t.lower() for t in (tokens_all or [])],
            "tokensAny": [t.lower() for t in (tokens_any or [])],
            "tokensNot": [t.lower() for t in (not_toks or [])],
            "substringsAny": [s.lower() for s in (sub or [])],
            "paramTypeTokens": [s.lower() for s in (ptype or [])],
            "paramIndex": int(pidx),
            "returnChars": list(ret or []),
            "maxParams": int(maxp),
            "needAdContext": bool(ctx),
            "excludeUIView": bool(uiview_ex),
        })

    model_toks = ["admodel", "adinfo", "addata", "aditem", "adentity", "adconfig", "nativead", "splashad"]
    # 1) 参数类型铁证：传入广告模型即高概率是数据注入点
    add("bind-ad-model-void", "参数为广告数据模型（void 注入点）", "skipVoid", 94, ptype=model_toks, ret=["v"], maxp=2)
    add("bind-ad-model-bool", "参数为广告数据模型（BOOL 绑定返回）", "returnBoolNo", 92, ptype=model_toks, ret=["B", "c"], maxp=2)
    add("bind-ad-model-obj", "参数为广告数据模型（对象产出）", "returnNilObject", 88,
        ptype=["admodel", "adinfo", "addata", "aditem", "adentity"], ret=["@"], maxp=2)

    # 2) 插入点（优先 F0 条件拦截：只拦广告条目，普通内容照常）
    add("f0-ad-param-insert", "向列表插入广告模型参数", "skipAdInsertion", 90,
        tokens_any=["insert", "append", "add"], ptype=["admodel", "adinfo", "addata", "aditem"], ret=["v", "B", "c"], maxp=2)
    add("f0-ad-named-insert", "广告条目插入方法", "skipAdInsertion", 86,
        tokens_any=["ad", "ads"], sub=["insert", "append"], ret=["v", "B", "c"], maxp=3)

    # 3) 数据层：广告数组过滤 / 广告模型获取
    add("ad-array-filter", "广告数据数组获取（优先过滤而非清空）", "emptyArrayOrFilter", 88,
        tokens_any=["ad", "ads"], sub=["list", "array", "items", "ads", "models", "datasource"], ret=["@"], maxp=1)
    add("ad-data-model-getter", "广告模型获取器", "returnNilObject", 86,
        tokens_any=["admodel", "adinfo", "splashad"], sub=["get", "fetch", "current", "model", "info"], ret=["@"], maxp=1)

    # 4) 加载 / 请求（selector 自带 ad/splash 等广告 token，不需要类上下文）
    ad_sel_tokens = ["ad", "ads", "splash", "advert", "guanggao", "kaiping"]
    add("load-ad-void", "广告加载/请求方法", "skipVoid", 92, tokens_any=ad_sel_tokens,
        sub=["load", "request", "fetch", "preload", "prepare"], ret=["v"], maxp=3)
    add("load-ad-bool", "广告加载/请求返回判断", "returnBoolNo", 90, tokens_any=ad_sel_tokens,
        sub=["load", "request", "fetch", "preload", "prepare"], ret=["B", "c"], maxp=3)
    add("load-ad-obj", "广告对象加载获取", "returnNilObject", 86, tokens_any=["ad", "ads", "splash", "advert"],
        sub=["load", "request", "fetch", "getad"], ret=["@"], maxp=2)

    # 5) 展示 / 弹出（不含 close/dismiss：跳过关闭会把广告留在屏幕上）
    add("show-ad-void", "广告展示/弹出方法", "skipVoid", 91, tokens_any=["ad", "ads", "splash", "advert"],
        sub=["show", "present", "display", "popup"], ret=["v"], maxp=3)
    add("show-ad-bool", "广告展示条件返回", "returnBoolNo", 90, tokens_any=["ad", "ads", "splash", "advert"],
        sub=["show", "present", "display", "popup"], ret=["B", "c"], maxp=3)

    # 6) 开关 / 有效性 / 启动与配置
    add("can-should-ad-bool", "广告展示/有效/可用条件判断", "returnBoolNo", 93,
        tokens_any=["ad", "ads", "splash", "advert"],
        sub=["canshow", "shouldshow", "hasad", "enablead", "adenable", "advalid", "adready",
             "isadvalid", "isadready", "isadenable", "isadshow",
             "canload", "shouldload", "canrequest", "shouldrequest", "canshowsplash", "shouldshowsplash"],
        ret=["B", "c"], maxp=2)
    add("ad-enable-setter", "广告开关 setter 参数改写", "setBoolArgSafe", 90,
        tokens_all=["set"], tokens_any=["ad", "ads", "splash"],
        sub=["enable", "show", "display", "visible", "open", "allow", "hidden"], ret=["v"], maxp=1)
    add("start-ad-void", "启动广告流程方法", "skipVoid", 88, tokens_any=["ad", "ads", "splash", "advert"],
        sub=["startad", "startsplash", "beginsplash"], ret=["v"], maxp=2)
    add("setup-ad-void", "初始化/配置广告流程方法", "skipVoid", 86,
        sub=["setupad", "initad", "configad", "preparead"], ret=["v"], maxp=2)

    # 7) 倒计时：数值归零（仅广告类上下文）；禁止 Skip 普通 tick/倒计时驱动 void 方法（引擎已硬拦）
    add("ad-countdown-value", "广告倒计时剩余数值", "returnZero", 84,
        sub=["countdown", "remaintime", "lefttime", "skiptime"], ret=["q", "i", "d", "f", "I"], maxp=1, ctx=True)
    add("ad-skip-countdown-end", "跳过广告倒计时结束动作", "skipVoid", 88,
        sub=["skipcountdown", "skipadcountdown", "countdowntimeup"], ret=["v"], maxp=1)

    # 8) 广告上下文兜底（needAdContext=True，普通业务类不会命中）
    add("ctx-ad-config-getter", "广告上下文中的广告开关判断", "returnBoolNo", 84,
        tokens_any=["ad", "ads"], sub=["enable", "should", "allow", "switch"], ret=["B", "c"], maxp=1, ctx=True)

    # 按 score 降序输出（与 PackManager 合并后的排序一致）
    out.sort(key=lambda p: (-p["score"], p["id"]))
    return out


def normalize_intel_rule(r: Dict[str, Any], weight: int, source: str) -> Optional[Tuple[Any, ...]]:
    """把一条参考 L1 规则清洗成可用于 selectorPriors / bundleHints 的标准化元组。

    元组：(cls, sel, isCM(0/1), action, valueType, valueOrNone, weight, source)
    保证在当前签名编码上经 adapt + validate_plan 后一定能安装，不含硬黑名单 / 关闭广告方法。
    """
    if not isinstance(r, dict) or r.get("layer") != 1:
        return None
    cls = r.get("className") or ""
    sel = r.get("selector") or ""
    enc = r.get("typeEncoding") or ""
    act = r.get("action")
    vt = r.get("valueType", 0)
    raw_val = r.get("value")
    if act not in im.INTEL_ALLOWED_ACTIONS:
        return None
    if not isinstance(cls, str) or len(cls) < 2 or len(cls) > 200 or " " in cls:
        return None
    if not isinstance(sel, str) or len(sel) < 2 or len(sel) > 160 or sel.startswith("_"):
        return None
    if im.hard_blocked(sel) or _is_close_or_dismiss(sel):
        return None
    parsed = im.parse_encoding(enc)
    if not parsed or im.unsupported_encoding(enc):
        return None
    ret, args = parsed
    ins_elig, filt_elig = im.eligibility(cls, ret, args)
    plan = im.adapt_hint_plan(int(act), int(vt), raw_val if isinstance(raw_val, str) else None,
                              sel, ret, args, ins_elig, filt_elig)
    if not im.validate_plan(plan, cls, enc):
        return None
    val = im.normalize_action_value(plan[0], plan[1], plan[2])
    if plan[0] in (0, 2) and val is None:
        return None
    is_cm = 1 if r.get("isClassMethod") else 0
    return (cls, sel, is_cm, plan[0], plan[1], val, int(weight), source[:40])


def build_selector_priors(measured: List[Dict[str, Any]], flex3_rules: List[Dict[str, Any]],
                          exclude_bundle: Optional[str] = None) -> Dict[str, List[Any]]:
    """统计 selector 在参考资料中的主导动作、纯度与支持度。

    实测规则每次出现权重 3（用户验证），Flex3 权重 1；只保留支持度 >=2 且主导项 >=2 的 selector，
    避免一次性噪音污染先验。行格式与 PackManager 约定一致：[score, action, vt, value, support]。
    """
    combos: Dict[str, collections.Counter] = collections.defaultdict(collections.Counter)
    for r in measured:
        if not isinstance(r, dict) or r.get("layer") != 1:
            continue
        b = hint_bundle_of(r)
        if not b or (exclude_bundle and b.lower() == exclude_bundle.lower()):
            continue
        e = normalize_intel_rule(r, 95, "实测规则验证")
        if e:
            combos[e[1]][(e[3], e[4], e[5] or "")] += 3
    for r in flex3_rules:
        b = hint_bundle_of(r)
        if not b or (exclude_bundle and b.lower() == exclude_bundle.lower()):
            continue
        e = normalize_intel_rule(r, 85, "Flex3 补丁线索")
        if e:
            combos[e[1]][(e[3], e[4], e[5] or "")] += 1

    rows: List[Tuple[float, str, List[Any]]] = []
    for sel, cnt in combos.items():
        total = sum(cnt.values())
        (act, vt, val), top = cnt.most_common(1)[0]
        if total < 2 or top < 2:
            continue
        purity = top / total
        score = int(round(min(98, 42 + purity * 36 + min(16, top * 1.5))))
        score = max(10, min(100, score))
        row: List[Any] = [score, int(act), int(vt), val, min(9999, total)]
        rank = score * (1.0 + min(4.0, (total / 4.0)))
        rows.append((-rank, sel, row))
    rows.sort(key=lambda x: (x[0], x[1]))
    return {sel: row for _rk, sel, row in rows[:1500]}


def bs_valid_hint_bundle(b: Any) -> bool:
    """线索/先验允许的 bundle：合法、含点、非系统，保留真实大小写（iOS bundleID 区分大小写）。"""
    return isinstance(b, str) and b == b.strip() and is_valid_bundle(b) and "." in b \
        and not b.lower().startswith(("com.apple.", "com.flex."))


def hint_bundle_of(r: Any) -> str:
    """取一条参考规则的真实 bundleID：只去首尾空白、不转小写（如 com.feng.New.WPForumClient），不合法返回空串。"""
    if not isinstance(r, dict):
        return ""
    b = r.get("bundleIdentifier")
    if not isinstance(b, str):
        return ""
    b = b.strip()
    return b if bs_valid_hint_bundle(b) else ""


def build_bundle_hints(measured: List[Dict[str, Any]], flex3_rules: List[Dict[str, Any]],
                       exclude_bundle: Optional[str] = None) -> Dict[str, Dict[str, Any]]:
    """按 Bundle 聚合精确方法地图 m 与类广告类型地图 c（只作推理线索，不直接物化成规则）。"""
    best_m: Dict[str, Dict[Tuple[str, str, int], Tuple[int, List[Any]]]] = collections.defaultdict(dict)
    class_sets: Dict[str, set] = collections.defaultdict(set)

    def ingest(rules: List[Dict[str, Any]], weight: int, source: str) -> None:
        for r in rules:
            b = hint_bundle_of(r)
            if not b:
                continue
            if exclude_bundle and b.lower() == exclude_bundle.lower():
                continue
            e = normalize_intel_rule(r, weight, source)
            if not e:
                continue
            cls, sel, is_cm, act, vt, val, w, src = e
            row: List[Any] = [cls, sel, is_cm, act, vt, val, w, src]
            key = (cls, sel, is_cm)
            old = best_m[b].get(key)
            if not old or w > old[0]:
                best_m[b][key] = (w, row)
            class_sets[b].add(cls)

    # Flex3 先喂入（weight 85），实测后喂入（weight 95）覆盖更高优先级
    ingest(flex3_rules, 85, "Flex3 补丁线索")
    ingest(measured, 95, "实测规则验证")

    out: Dict[str, Dict[str, Any]] = {}
    for b in sorted(best_m.keys()):
        rows = sorted((v[1] for v in best_m[b].values()),
                      key=lambda r: (-int(r[6]), r[0], r[1], r[2]))[:2000]
        ctypes: Dict[str, int] = {}
        for cls in sorted(class_sets[b]):
            t = ad_type_for_class_name(cls)
            if 1 <= t <= 6:
                ctypes[cls] = t
        hb: Dict[str, Any] = {}
        if rows:
            hb["m"] = rows
        if ctypes:
            hb["c"] = ctypes
        if hb:
            out[b] = hb
    return out


def curated_launch_flow() -> Dict[str, Any]:
    """启动广告「流程级跳过」通用模式（intelligence.launchFlow）。

    扩展包只负责提供「如何定位四类关键方法」的情报，不伪造未验证的 App 精确路由：
      - adGate：开屏准入/素材有效性判断（返回 B/c，运行期返回 NO，让宿主走原生无广告分支）；
      - stageEntry：开屏流程阶段入口（多为 void，跳过原实现并推进状态机；精确线索与上下文门禁共同决定）。
      - homeTransition：回首页路由方法（严格 0 参数 void，宿主未自行推进时调用）；
      - completion：delegate 完成/关闭/失败回调特征（不 hook 这些回调，用来在 delegate 上找匹配 selector）。
    bundleProfiles 预留给第三方/学习包提供精确 App 方法地图，格式为紧凑数组
    [className, selector, isClassMethod(0/1), weight(30~100)]。
    """
    flow_noise = [
        "close", "dismiss", "skip", "timer", "countdown", "tick", "click", "tap",
        "delegate", "callback", "analytics", "track", "report", "layout", "observer", "notif",
    ]
    gate_noise = flow_noise + ["interstitial", "reward", "rewarded", "banner", "native", "feed"]
    # flow_noise 16 项 + 回调汇报噪声 4 项 = 20 项（不超过 PackManager tokensNot 20 项上限）
    stage_cb_noise = flow_noise + ["success", "fail", "did", "will"]
    pats: List[Dict[str, Any]] = [
        {
            "id": "lf-gate-splash-bool",
            "label": "开屏/启动广告准入判断",
            "role": "adGate",
            "score": 92,
            "tokensAny": ["splash", "kaiping", "launchad"],
            "tokensAll": [],
            "tokensNot": gate_noise,
            "substringsAny": [],
            "returnChars": ["B", "c"],
            "maxParams": 1,
        },
        {
            "id": "lf-gate-ad-can-should",
            "label": "广告展示条件判断（限定开屏类上下文）",
            "role": "adGate",
            "score": 88,
            "tokensAny": ["ad", "ads", "advert"],
            "tokensAll": [],
            "tokensNot": gate_noise,
            "substringsAny": ["canshow", "shouldshow", "canlaunch", "shouldlaunch", "allowshow", "candisplay", "shoulddisplay"],
            "returnChars": ["B", "c"],
            "maxParams": 2,
        },
        {
            "id": "lf-stage-show-splash",
            "label": "展示/启动开屏流程入口",
            "role": "stageEntry",
            "score": 93,
            "tokensAny": ["splash", "kaiping", "launchad", "openscreen"],
            "tokensAll": [],
            "tokensNot": stage_cb_noise,
            "substringsAny": ["show", "present", "display", "start", "open", "run", "play", "setup", "begin"],
            "returnChars": ["v"],
            "maxParams": 5,
        },
        {
            "id": "lf-stage-start-launchad",
            "label": "启动广告阶段入口（startAd / showStartAd 等）",
            "role": "stageEntry",
            "score": 90,
            "tokensAny": ["ad", "ads", "advert"],
            "tokensAll": [],
            "tokensNot": stage_cb_noise,
            "substringsAny": ["startad", "showstartad", "showlaunchad", "presentlaunchad", "displaylaunchad",
                              "launchad", "loadandshow", "loadanddisplay", "startrouterad"],
            "returnChars": ["v"],
            "maxParams": 5,
        },
        {
            "id": "lf-stage-kai-ping",
            "label": "KaiPing 拆词阶段入口（showKaiPingAd 等）",
            "role": "stageEntry",
            "score": 91,
            "tokensAny": [],
            "tokensAll": ["kai", "ping"],
            "tokensNot": stage_cb_noise,
            "substringsAny": ["show", "present", "display", "start", "open", "load", "begin"],
            "returnChars": ["v"],
            "maxParams": 5,
        },
        {
            "id": "lf-stage-generic-ad-verb",
            "label": "开屏类上下文内的通用广告加载/展示入口（loadAd / showAd / loadAdData 等）",
            "role": "stageEntry",
            "score": 80,
            "tokensAny": ["ad", "ads", "advert"],
            "tokensAll": [],
            "tokensNot": stage_cb_noise,
            "substringsAny": ["load", "show", "display", "present", "request", "fetch", "start", "preload", "open"],
            "returnChars": ["v"],
            "maxParams": 5,
        },
        {
            "id": "lf-gate-is-ad-valid",
            "label": "开屏素材有效性判断（isAdValid，仅开屏类上下文生效）",
            "role": "adGate",
            "score": 85,
            "tokensAny": [],
            "tokensAll": ["is", "ad", "valid"],
            "tokensNot": [],
            "substringsAny": [],
            "returnChars": ["B", "c"],
            "maxParams": 1,
        },
        {
            "id": "lf-home-enter",
            "label": "直达首页/主界面路由（0 参数 void）",
            "role": "homeTransition",
            "score": 88,
            "tokensAny": [],
            "tokensAll": [],
            "tokensNot": ["ad", "ads", "splash", "interstitial", "reward", "banner"],
            "substringsAny": ["entermain", "enterhome", "gotohome", "switchtohome", "switchtomain",
                              "gotomain", "jumptomain", "maininterface", "tomainpage", "showmainpage"],
            "returnChars": ["v"],
            "maxParams": 0,
        },
        {
            "id": "lf-completion-ad-end",
            "label": "开屏广告结束/关闭/失败 delegate 回调",
            "role": "completion",
            "score": 80,
            "tokensAny": ["ad", "ads", "splash", "advert"],
            "tokensAll": [],
            "tokensNot": ["will", "should", "render", "click", "countdown", "timer", "loadstart"],
            "substringsAny": ["finish", "didclose", "didend", "complete", "fail", "error", "dismiss", "timeup", "skip"],
            "returnChars": ["v"],
            "maxParams": 2,
        },
    ]
    pats.sort(key=lambda p: (-p["score"], p["id"]))
    return {
        "version": 1,
        "windowSeconds": 12,
        "maxStageSkips": 8,
        "patterns": pats,
        "bundleProfiles": {},
    }


def build_cross_app_patterns(collected: Optional[Dict[str, Any]],
                             stats: Dict[str, Any]) -> List[Dict[str, Any]]:
    """跨 App 通用知识模式：同类事件复用，不按 bundle 约束。

    来源两条：
      1) 农行 ABC 逆向规则抽象为「越狱检测形态 → 通用解法」，任何 App 出现同类
         isJailbroken / dangerousEnvs / proxy 检测签名时优先复用；
      2) 新收集 226 个 App 逆向语料中「多个 App 反复 Hook 且已有先验支撑」的 selector，
         提炼为跨 App 方法家族模式（关联 / 发散推荐），供任意 App 命中时参考。
    全部走现有 methodPatterns 全局匹配通道，不物化任何规则。
    """
    patterns: List[Dict[str, Any]] = []
    seen_ids: set = set()

    def add(pid: str, label: str, strategy: str, substrings: List[str],
            score: int, return_chars: Optional[List[str]] = None,
            max_params: int = 2, tokens_not: Optional[List[str]] = None,
            need_ad_context: bool = False, tokens_all: Optional[List[str]] = None) -> None:
        if pid in seen_ids or not (substrings or tokens_all):
            return
        seen_ids.add(pid)
        patterns.append({
            "id": pid[:60], "label": label[:80], "strategy": strategy,
            "tokensAny": [], "tokensAll": [t.lower() for t in (tokens_all or [])],
            "tokensNot": tokens_not or [],
            "substringsAny": [s.lower()[:40] for s in (substrings or [])[:30]],
            "paramTypeTokens": [], "paramIndex": 1,
            "returnChars": return_chars or [], "maxParams": min(3, max(0, max_params)),
            "score": max(10, min(100, score)),
            "needAdContext": need_ad_context, "excludeUIView": False,
        })

    # 1) 越狱检测形态 → 通用解法（农行已验证案例，跨 App 复用）
    # 分数下限 80：引擎置信度 = score*0.78，80 → 62.4 才能在「类名无广告/越狱上下文」的任意 App 类上过 62 门槛。
    jb_noise = ["close", "dismiss", "skip", "click", "tap", "report", "track", "present", "alert"]
    add("xapp-jb-bool-isjailbroken",
        "跨 App 复用 · 越狱检测布尔判定返回 NO（农行/讯飞等已验证）",
        "returnBoolNo",
        ["isjailbroken", "checkisjailbreak", "phoneisjailbreak", "checkprisonbreak",
         "p_checkprisonbreak", "jailbreaktools", "isjailbreak", "jailbreakstatus"],
        84, ["B", "c"], 1, jb_noise)
    add("xapp-jb-env-empty-array",
        "跨 App 复用 · 越狱环境/镜像列表返回空数组（农行已验证）",
        "emptyArrayOrFilter",
        ["dangerousenvs", "dangerouslinkfiles", "dangerousimages", "jailbreakimages"],
        82, ["@"], 1, jb_noise)
    add("xapp-jb-info-empty-dict",
        "跨 App 复用 · 越狱取证信息返回空字典（农行已验证，空容器非 nil）",
        "returnEmptyDict",
        ["getjailbreakinfos", "jailbreakinfo", "riskinfo"],
        82, ["@"], 1, jb_noise)
    add("xapp-jb-proxy-zero",
        "跨 App 复用 · 代理/VPN 检测归零（农行 RYTConfig/RiskStub 已验证）",
        "returnZero",
        ["getproxystatus", "abcgetproxystatus", "checkhttpproxystatus", "checkvpnproxystatus"],
        82, ["B", "c", "i", "q"], 2, jb_noise)
    add("xapp-jb-risk-alert-skip",
        "跨 App 复用 · 风险/代理弹窗展示跳过（农行已验证）",
        "skipVoid",
        ["proxydetectionandshowalert", "showjailbreakalert", "showriskalert"],
        80, ["v"], 3, ["login", "pay", "purchase", "order"])

    # 2) 新逆向语料中跨 App 重复出现的广告控制点 selector（关联/发散）
    if collected and isinstance(collected.get("bundles"), dict):
        priors = (stats.get("_priors_snapshot") or {})
        sel_bundles: Dict[str, set] = collections.defaultdict(set)
        for b, e in collected["bundles"].items():
            if not isinstance(e, dict):
                continue
            for s in (e.get("selectors") or []):
                if isinstance(s, str) and s in priors:
                    sel_bundles[s].add(b)
            for h in (e.get("hookPairs") or []):
                s = None
                if isinstance(h, (list, tuple)) and len(h) >= 2:
                    s = h[1]
                elif isinstance(h, dict):
                    s = h.get("selector")
                if isinstance(s, str) and s:
                    sel_bundles[s].add(b)
        # 只收明确广告语义的整词 token（不含 toast/dialog/popup 这类泛 UI 词，避免误伤普通业务方法）
        strong_ad_tokens = {"ad", "ads", "advert", "advertise", "advertising", "splash", "splashad",
                            "interstitial", "bannerad", "nativead", "guanggao", "kaiping",
                            "launchad", "openad", "startad"}
        curated = curated_method_patterns()
        probe = {"priorBySelector": {}, "patterns": curated, "hintMethodsByClass": {},
                 "hintClassTypes": {}, "knownAdClasses": set(), "launchClasses": set(),
                 "adPrefixes": [], "sdkExact": [], "sdkPrefixes": []}
        candidates = [(s, len(bs)) for s, bs in sel_bundles.items() if len(bs) >= 2]
        candidates.sort(key=lambda x: (-x[1], x[0]))
        for sel, support in candidates:
            toks = im.infer_tokens(sel)
            # 至少两个 token：load/show/view/setupViews 这类单词泛化 selector 不提炼
            if not (toks & strong_ad_tokens) or len(toks) < 2 or len(toks) > 5:
                continue
            # 关闭/退出类动作、setter、硬黑名单不进跨 App 模式（Skip 它们会阻止广告关闭/破坏状态机）
            if im.hard_blocked(sel) or _is_close_or_dismiss(sel) or im.is_setter_selector(sel):
                continue
            row = priors.get(sel)
            if row:
                act, vt, val = int(row[1]), int(row[2]), row[3]
            else:
                # 仅出现在逆向 hookPairs、未进实测先验：只收加载/展示类 void 动作
                if not (toks & {"load", "request", "fetch", "preload", "show", "present", "display"}):
                    continue
                act, vt, val = 1, 0, None
            if act == 1:
                strategy, ret_chars = "skipVoid", ["v"]
            elif act == 0:
                if vt == 2:
                    strategy, ret_chars = "returnBoolNo", ["B", "c"]
                elif vt in (3, 4):
                    strategy, ret_chars = "returnZero", ["B", "c", "i", "q", "f", "d"]
                elif vt in (9, 1) and val == "[]":
                    strategy, ret_chars = "emptyArrayOrFilter", ["@"]
                elif vt == 9 and val == "{}":
                    strategy, ret_chars = "returnEmptyDict", ["@"]
                else:
                    strategy, ret_chars = "returnNilObject", ["@"]
            else:
                continue
            # 与既有策展模式同策略重复（策展模式分数更高、覆盖更全）不再重复物化
            probe_ret = {"skipVoid": "v", "returnBoolNo": "B", "returnZero": "q"}.get(strategy, "@")
            if any(im.match_pattern(pat, sel.lower(), toks, probe_ret, [], 0, False, probe)[0] > 0 and
                   pat.get("strategy") == strategy for pat in curated):
                continue
            # 词元全匹配（tokensAll）而非裸子串：adModel 只匹配 token 含 ad+model 的 selector，
            # 不会误伤 downloadModel / threadType / showAddressBook / downloadAdaptorType。
            score = min(92, 80 + support)
            label = f"跨 App 复用 · {sel}（{support} 个 App 案例）"
            add(f"xapp-ad-{re.sub(r'[^a-z0-9]+', '-', sel.lower().rstrip(':'))[:40]}",
                label, strategy, [], score, ret_chars, max(2, min(3, sel.count(":"))),
                ["login", "pay", "purchase", "vip", "set",
                 "close", "closed", "dismiss", "remove", "destroy", "exit", "quit", "skip"],
                tokens_all=sorted(toks))
    stats["cross_app_patterns"] = len(patterns)
    return patterns


def build_intelligence_block(measured: List[Dict[str, Any]], flex3_rules: List[Dict[str, Any]],
                             exclude_bundle: Optional[str] = None,
                             collected: Optional[Dict[str, Any]] = None,
                             stats: Optional[Dict[str, Any]] = None) -> Dict[str, Any]:
    pats = curated_method_patterns()
    if stats is not None:
        pats.extend(build_cross_app_patterns(collected, stats))
    intel: Dict[str, Any] = {
        "version": 1,
        "selectorPriors": build_selector_priors(measured, flex3_rules, exclude_bundle),
        "methodPatterns": pats,
        "bundleHints": build_bundle_hints(measured, flex3_rules, exclude_bundle),
        "launchFlow": curated_launch_flow(),
    }
    return intel


def build_pack_ad_intelligence_engine(knowledge_pack: Dict[str, Any], measured: List[Dict[str, Any]],
                                      flex3_pack: Dict[str, Any], stats: Dict[str, Any],
                                      collected: Optional[Dict[str, Any]] = None) -> Dict[str, Any]:
    """旗舰纯识别推理包：0 条 methodRules / networkRules，只有 intelligence + knowledge。"""
    stats["_priors_snapshot"] = build_selector_priors(measured, flex3_pack.get("methodRules") or [])
    intel = build_intelligence_block(measured, flex3_pack.get("methodRules") or [],
                                     collected=collected, stats=stats)
    stats.pop("_priors_snapshot", None)
    priors = intel["selectorPriors"]
    pats = intel["methodPatterns"]
    hints = intel["bundleHints"]
    hint_m_total = sum(len(h.get("m") or []) for h in hints.values())
    hint_c_total = sum(len(h.get("c") or {}) for h in hints.values())

    stats["intel_selector_priors"] = len(priors)
    stats["intel_method_patterns"] = len(pats)
    stats["intel_hint_bundles"] = len(hints)
    stats["intel_hint_methods"] = hint_m_total
    stats["intel_hint_class_types"] = hint_c_total
    stats["intel_launch_flow_patterns"] = len(intel["launchFlow"]["patterns"])

    return {
        "format": PACK_FORMAT,
        "id": "ad-intel-engine-cn",
        "version": "1.1.0",
        "title": "广告关键元素与关键方法识别推理包（旗舰）",
        "summary": (
            f"把实测去广告规则、Flex3 补丁与 241 个逆向画像提炼为「识别先验」而非写死的规则："
            f"{len(priors)} 个 selector 实战先验、{len(pats)} 条高确定性方法模式、{len(hints)} 个 App 的 {hint_m_total} 条方法线索、"
            f"{hint_c_total} 个广告类画像。开启后不写入任何拦截规则，只增强 ADS 全局广告探索与智能识别中心的关键元素 / 关键方法推理。"
        ),
        "category": "ad",
        "author": "FLEXing 内置推理情报",
        "builtAt": BUILT_AT,
        "intelligence": intel,
        "knowledge": knowledge_pack.get("knowledge") or {},
    }


def build_pack_unified_builtin(engine_pack: Dict[str, Any], jb_generic: Dict[str, Any],
                               jb_abc: Dict[str, Any], stats: Dict[str, Any]) -> Dict[str, Any]:
    """唯一 App 内置整合包：纯跨 App 通用知识（0 预置规则、0 网络规则、0 按 App 约束）。

    知识化保证：
    - 所有识别与越狱检测解法都在 intelligence.methodPatterns 中以「事件/特征形态 → 通用解法」
      表达（xapp-*），按真实类/方法签名在任意 App 命中复用，不按 bundleId 锁死；
    - methodRules / networkRules 为 0，jailbreak.profiles 为 {}，不设 autoBundles；
    - 保留通用越狱 methodTemplates 定义供外部包引用，不自动实例化；
    - ABC 逆向已抽象为跨 App 越狱检测知识模式（含已验证案例来源），不再是农行专属规则。
    """
    jb_g = jb_generic.get("jailbreak") or {}
    jb_a = jb_abc.get("jailbreak") or {}
    paths: List[str] = []
    for p in (jb_g.get("paths") or []) + (jb_a.get("paths") or []):
        if p not in paths and p not in TOO_BROAD_PATHS:
            paths.append(p)
    schemes: List[str] = []
    for s in (jb_g.get("schemes") or []) + (jb_a.get("schemes") or []):
        if s not in schemes:
            schemes.append(s)

    intel = engine_pack["intelligence"]
    knowledge = engine_pack["knowledge"]
    priors = len(intel.get("selectorPriors") or {})
    pats = len(intel.get("methodPatterns") or [])
    xapp_pats = sum(1 for p in (intel.get("methodPatterns") or []) if str(p.get("id") or "").startswith("xapp-"))
    hints = intel.get("bundleHints") or {}
    hint_m_total = sum(len(h.get("m") or []) for h in hints.values())
    lf = intel.get("launchFlow") or {}
    lf_pats = len(lf.get("patterns") or [])
    lf_profiles = len(lf.get("bundleProfiles") or {})

    stats["unified_builtin_method_rules"] = 0
    stats["unified_builtin_templates"] = len(jb_g.get("methodTemplates") or [])
    stats["unified_builtin_jb_paths"] = len(paths)

    return {
        "format": PACK_FORMAT,
        "id": "flexing-smart-pack-cn",
        "version": "2.5.1",
        "title": "FLEXing 智能增强包（跨 App 通用知识 + 启动流程跳过 + 越狱检测复用）",
        "summary": (
            f"内置唯一整合包（0 条拦截规则、0 网络规则、0 按 App 约束）：① 跨 App 通用知识（{xapp_pats} 条 xapp-* 复用模式，"
            f"含农行越狱检测形态抽象与 226 个 App 逆向语料提炼的广告控制点模式，按真实类/方法签名命中即复用或发散推荐）与识别推理情报"
            f"（{priors} 个 selector 先验、{pats} 条方法模式、{len(hints)} 个 App 的 {hint_m_total} 条方法线索）及广告/开屏类画像、SDK 指纹；"
            f"② 启动流程跳过情报 launchFlow（{lf_pats} 条 adGate/stageEntry/homeTransition/completion 模式、{lf_profiles} 个精确 App 画像）；"
            "③ 通用越狱路径/scheme 特征与模板定义（不自动落盘、不绑定特定 App）。"
        ),
        "category": "mixed",
        "author": "FLEXing 内置",
        "builtAt": BUILT_AT,
        "intelligence": intel,
        "knowledge": knowledge,
        "methodRules": [],
        "networkRules": [],
        "jailbreak": {
            "paths": paths,
            "schemes": schemes,
            "methodTemplates": jb_g.get("methodTemplates") or [],
            "profiles": {},
            "notes": [
                "知识默认对所有已授权注入的 App 生效：intelligence.methodPatterns 中的 xapp-* 模式按真实运行时类/方法/签名命中，同类事件跨 App 复用，不按 bundleId 设限。",
                "intelligence.launchFlow 提供启动流程关键方法定位模式，在单 App 开启「启动广告处理」（AdSkipFallbackEnabled）时生效，不写入常驻规则，时间窗外自动停用。",
                "本包不预置任何方法/网络规则，也不含按 App 专属越狱绑定；通用越狱路径与模板仅作为知识/模板定义保留，不自动改写宿主越狱检测结果。",
                "C 层路径隐藏只匹配以 / 开头的绝对路径并放行 flexing/libflex 等自身文件；不自动 Hook sysctl 或 dyld 镜像枚举。",
            ],
        },
    }


# ─────────────────────────────────────────────────────────────────────────────
# New batch: collected deb / dylib / json / plist reverse-engineering corpus
# ─────────────────────────────────────────────────────────────────────────────

COLLECTED_AD_CLASS_TOKENS = {
    "ad", "ads", "qad", "adv", "adx", "buad", "splash", "banner", "interstitial",
    "advert", "promo", "commercial", "popup", "prompt", "remind", "dialog", "toast",
    "launchad", "openad", "startad", "kaiping",
}
COLLECTED_FRAMEWORK_PREFIXES = ("NS", "UI", "CA", "CG", "CF", "CT", "AV", "SK", "WK", "GL", "CI", "CL", "MK", "PH", "CN", "SF", "OS", "MTL")


def load_collected_intel(path: Path) -> Optional[Dict[str, Any]]:
    if not path.is_file():
        return None
    obj = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(obj, dict) or obj.get("format") != "FLEXing.CollectedIntel/v1":
        raise ValueError(f"非法逆向情报语料格式：{path}")
    return obj


def _collected_class_semantics(cls: str, candidate: bool = False) -> Tuple[bool, bool]:
    """判断逆向类名的广告语义与开屏语义；保守过滤通用容器/短词，防止污染画像。"""
    if not isinstance(cls, str) or not CLASS_NAME_RE.match(cls):
        return False, False
    if cls in NON_AD_EXACT_CLASSES or cls.endswith(NON_AD_CLASS_SUFFIXES):
        return False, False
    if cls.startswith(COLLECTED_FRAMEWORK_PREFIXES):
        return False, False
    if candidate and ("_" in cls or len(cls) < 6):
        return False, False
    toks = set(camel_tokens(cls))
    has_ad = bool(toks & COLLECTED_AD_CLASS_TOKENS) or bool(
        re.search(r"Ad[A-Z]|ADView|AdView|AdModel|AdCell|AdsManager|Splash|LaunchAd|OpenAD", cls))
    if not has_ad:
        return False, False
    is_launch = bool(re.search(r"splash|kaiping|openscreenad|launchad|appopenad|bootad|startad|openad", cls, re.I))
    return True, is_launch


def has_ad_semantic_for_collected(cls: str) -> bool:
    toks = set(camel_tokens(cls))
    return bool(toks & COLLECTED_AD_CLASS_TOKENS) or bool(
        re.search(r"Ad[A-Z]|ADView|AdView|AdModel|AdCell|AdsManager|Splash|LaunchAd|OpenAD", cls))


def apply_collected_intel(engine_pack: Dict[str, Any], collected: Optional[Dict[str, Any]],
                          stats: Dict[str, Any]) -> None:
    """把新一批逆向情报合并进内置整合包的 knowledge / intelligence（只补先验与线索，不物化规则）。

    - adClasses / launchClasses / adSDKs：仅收有明确广告语义的精确类名；
    - bundleHints.c：按 ad_type_for_class_name 补类广告类型；
    - bundleHints.m：仅收「精确 hookPairs 且 selector 已有实测/Flex3 先验支撑」的动作，绝不臆造动作；
    - selectorPriors：只对已有先验做支持度佐证，不改动作/分值。
    """
    if not collected:
        stats["collected_intel_loaded"] = 0
        return
    knowledge = engine_pack.setdefault("knowledge", {})
    intel = engine_pack.setdefault("intelligence", {})
    ad_map: Dict[str, set] = collections.defaultdict(set)
    for b, arr in (knowledge.get("adClasses") or {}).items():
        ad_map[b].update(arr or [])
    launch_map: Dict[str, set] = collections.defaultdict(set)
    for b, arr in (knowledge.get("launchClasses") or {}).items():
        launch_map[b].update(arr or [])
    sdk_groups: Dict[str, set] = collections.defaultdict(set)
    group_names = {g[0]: g[1] for g in SDK_FAMILY_PREFIXES}
    for grp in (knowledge.get("adSDKs") or []):
        sdk_groups[grp.get("sdkKey") or ""].update(grp.get("classes") or [])

    priors: Dict[str, List[Any]] = intel.get("selectorPriors") or {}
    hints: Dict[str, Dict[str, Any]] = intel.get("bundleHints") or {}

    added_ad = added_launch = added_sdk = added_m = added_c = 0
    collected_selectors: set = set()

    def ingest_class(cls: str, bundles: Iterable[str], candidate: bool) -> None:
        nonlocal added_ad, added_launch, added_sdk
        is_ad, is_launch = _collected_class_semantics(cls, candidate)
        if not is_ad:
            return
        gid = sdk_group_for_class(cls)
        sdk_hit = bool(re.search(r"Ad[A-Z]|ADView|AdView|AdModel|AdCell|AdsManager|Splash", cls))
        if gid == "mediation":
            sdk_hit = bool(re.search(r"Adapter|Ad[A-Z]|AD[A-Z]|Splash|Interstitial|Reward|Banner|Tanx", cls))
        if gid and sdk_hit and len(cls) >= 4:
            gid_key = f"reverse.{gid}"
            if cls not in sdk_groups[gid_key]:
                sdk_groups[gid_key].add(cls)
                added_sdk += 1
        for b in bundles:
            if not bs_valid_hint_bundle(b):
                continue
            if is_launch and not cls.endswith(("Service", "DataManager", "Model", "Helper")):
                if cls not in launch_map[b]:
                    launch_map[b].add(cls)
                    added_launch += 1
            if has_ad_semantic_for_collected(cls) and (not gid or gid == "mediation"):
                if cls not in ad_map[b]:
                    ad_map[b].add(cls)
                    added_ad += 1

    for b, e in sorted((collected.get("bundles") or {}).items()):
        if not isinstance(e, dict) or not bs_valid_hint_bundle(b):
            continue
        classes = list(e.get("classes") or [])
        candidates = list(e.get("candidateClasses") or [])
        for cls in classes + candidates:
            ingest_class(cls, [b], cls in candidates)
            if cls not in candidates and ad_type_for_class_name(cls):
                hb = hints.setdefault(b, {})
                ctypes = hb.setdefault("c", {})
                if cls not in ctypes:
                    ctypes[cls] = ad_type_for_class_name(cls)
                    added_c += 1
        collected_selectors.update(e.get("selectors") or [])
        # 精确 hookPairs 仅在 selector 已有先验支撑时补 action，绝不臆造
        for pair in (e.get("hookPairs") or []):
            if not isinstance(pair, list) or len(pair) != 2:
                continue
            cls, sel = pair
            if not isinstance(cls, str) or not isinstance(sel, str):
                continue
            prior = priors.get(sel)
            if not isinstance(prior, list) or len(prior) < 4:
                continue
            score, act, vt, val = int(prior[0]), int(prior[1]), int(prior[2]), prior[3]
            enc = "v16@0:8" if act in (1, 17) else "@16@0:8"
            if not CLASS_NAME_RE.match(cls) or cls.startswith(COLLECTED_FRAMEWORK_PREFIXES):
                continue
            synth = {
                "layer": 1, "className": cls, "selector": sel, "isClassMethod": False,
                "typeEncoding": enc, "action": act, "valueType": vt, "value": val,
            }
            e_row = normalize_intel_rule(synth, 72, "逆向去广告包")
            if not e_row:
                continue
            _, _, _, p_act, p_vt, p_val, weight, src = e_row
            hb = hints.setdefault(b, {})
            rows = hb.setdefault("m", [])
            key = (cls, sel, 0)
            if any(r[0] == cls and r[1] == sel and int(r[2]) == 0 for r in rows):
                continue
            if len(rows) >= 2000:
                continue
            rows.append([cls, sel, 0, p_act, p_vt, p_val, weight, src])
            ctypes = hb.setdefault("c", {})
            t = ad_type_for_class_name(cls)
            if t and cls not in ctypes:
                ctypes[cls] = t
                added_c += 1
            added_m += 1

    # 精确 hookPairs 中的类名 / selector 也补全局类画像与先验支持度
    for sel in sorted(collected_selectors):
        prior = priors.get(sel)
        if isinstance(prior, list) and len(prior) >= 5:
            try:
                sup = int(prior[4])
                if 1 <= sup < 9999:
                    prior[4] = min(9999, sup + 1)
            except (TypeError, ValueError):
                pass

    # 回写 knowledge
    knowledge["adClasses"] = {b: sorted(s)[:1200] for b, s in sorted(ad_map.items()) if s}
    knowledge["launchClasses"] = {b: sorted(s)[:600] for b, s in sorted(launch_map.items()) if s}
    sdk_out = []
    for gid in sorted(sdk_groups.keys()):
        classes = sorted(sdk_groups[gid])[:1200]
        if not classes:
            continue
        key = gid.split(".", 1)[-1]
        sdk_out.append({
            "sdkKey": gid,
            "name": group_names.get(key, key)[:80],
            "prefixes": SDK_SAFE_PREFIXES_FOR_GROUP.get(key, [])[:50],
            "classes": classes,
            "frameworkHints": [],
        })
    if sdk_out:
        knowledge["adSDKs"] = sdk_out
    intel["selectorPriors"] = priors
    intel["bundleHints"] = hints

    stats["collected_intel_loaded"] = len(collected.get("bundles") or {})
    stats["collected_dylibs"] = int(collected.get("dylibCount") or 0)
    stats["collected_bundles"] = int(collected.get("bundleCount") or 0)
    stats["collected_ad_classes_added"] = added_ad
    stats["collected_launch_classes_added"] = added_launch
    stats["collected_sdk_classes_added"] = added_sdk
    stats["collected_hint_methods_added"] = added_m
    stats["collected_hint_class_types_added"] = added_c
    stats["knowledge_ad_classes_total"] = sum(len(v) for v in knowledge["adClasses"].values())
    stats["knowledge_launch_classes_total"] = sum(len(v) for v in knowledge["launchClasses"].values())
    stats["knowledge_sdk_groups"] = len(sdk_out)
    stats["intel_selector_priors"] = len(priors)
    stats["intel_hint_bundles"] = len(hints)
    stats["intel_hint_methods"] = sum(len(h.get("m") or []) for h in hints.values())
    stats["intel_hint_class_types"] = sum(len(h.get("c") or {}) for h in hints.values())


def main() -> int:
    script_root = Path(__file__).resolve().parents[1]
    default_reverse = Path(r"C:\Users\YH\Downloads\Flex_4\资料\_reverse")

    ap = argparse.ArgumentParser(description="构建 FLEXing 智能扩展包 (.fxpack)")
    ap.add_argument("--project-root", type=Path, default=script_root)
    ap.add_argument("--reverse-dir", type=Path, default=default_reverse)
    ap.add_argument("--abc-dir", type=Path, default=None, help="默认 <project-root>/_re_abc")
    ap.add_argument("--collected-intel", type=Path, default=None, help="默认 <project-root>/Packs/collected_intel.json")
    ap.add_argument("--no-app-bundle", action="store_true", help="只写 Packs/，不复制到 Manager Resources/SmartPacks")
    args = ap.parse_args()

    project_root = args.project_root.resolve()
    reverse_dir = args.reverse_dir.resolve()
    abc_dir = (args.abc_dir or (project_root / "_re_abc")).resolve()
    collected_path = (args.collected_intel or (project_root / "Packs" / "collected_intel.json")).resolve()
    if not reverse_dir.is_dir():
        print(f"找不到逆向资料目录：{reverse_dir}（可用 --reverse-dir 指定）", file=sys.stderr)
        return 2
    if not abc_dir.is_dir():
        print(f"找不到 ABC 逆向目录：{abc_dir}（可用 --abc-dir 指定）", file=sys.stderr)
        return 2

    out_dir = project_root / "Packs"
    app_res_dir = None if args.no_app_bundle else project_root / "FLEXingManager" / "Resources" / "SmartPacks"
    # 清理两个目录下的旧扩展包，避免调整内置集合或重命名 id 后残留旧文件
    for d in (out_dir, app_res_dir):
        if d is not None and d.exists():
            for old in d.glob("*.fxpack"):
                old.unlink()

    measured = load_measured(reverse_dir)
    stats: Dict[str, Any] = collections.Counter()  # type: ignore[assignment]
    knowledge_pack = build_pack_knowledge(reverse_dir, measured, stats)
    measured_pack = build_pack_measured(measured, stats)
    flex3_pack = build_pack_flex3(reverse_dir / "patches.plist", stats)
    collected = load_collected_intel(collected_path)
    engine_pack = build_pack_ad_intelligence_engine(knowledge_pack, measured, flex3_pack, stats,
                                                     collected=collected)
    apply_collected_intel(engine_pack, collected, stats)
    jb_generic = build_pack_jb_generic(stats)
    jb_abc = build_pack_jb_abc(abc_dir, stats)
    unified_pack = build_pack_unified_builtin(engine_pack, jb_generic, jb_abc, stats)

    # 全盘只产出 1 个整合包（识别推理 + 越狱兼容合并），同时放入 Packs/ 与 App 内置 SmartPacks/。
    # measured_pack / flex3_pack 仅保留内存中的清洗统计（stats），不写独立 .fxpack 文件。
    built_in_ids = {"flexing-smart-pack-cn"}
    packs = [unified_pack]

    manifest = {
        "format": PACK_FORMAT,
        "builtAt": BUILT_AT,
        "packs": [],
        "buildStats": {k: (dict(v) if isinstance(v, collections.Counter) else v) for k, v in stats.items()},
    }
    for p in packs:
        pid = p["id"]
        if not VALID_PACK_ID_RE.match(pid):
            raise ValueError(f"非法包 id：{pid}")
        bundled = pid in built_in_ids
        path, raw_len, gz_len = write_pack(out_dir, app_res_dir if bundled else None, p)
        if bundled:
            write_embedded_baseline_header(project_root, path.read_bytes(), p)
        km = p.get("knowledge") or {}
        intel = p.get("intelligence") or {}
        bh = intel.get("bundleHints") or {}
        ad_map = km.get("adClasses") or {}
        lc_map = km.get("launchClasses") or {}
        summary = {
            "id": pid,
            "file": path.name,
            "version": p["version"],
            "category": p["category"],
            "bundledInApp": bundled,
            "methodRules": len(p.get("methodRules") or []),
            "networkRules": len(p.get("networkRules") or []),
            "adClassBundles": len(ad_map),
            "adClasses": sum(len(v) for v in ad_map.values()),
            "launchClasses": sum(len(v) for v in lc_map.values()),
            "sdkGroups": len(km.get("adSDKs") or []),
            "selectorPriors": len(intel.get("selectorPriors") or {}),
            "methodPatterns": len(intel.get("methodPatterns") or []),
            "hintBundles": len(bh),
            "hintMethods": sum(len(h.get("m") or []) for h in bh.values()),
            "launchFlowPatterns": len((intel.get("launchFlow") or {}).get("patterns") or []),
            "launchFlowProfiles": len((intel.get("launchFlow") or {}).get("bundleProfiles") or {}),
            "rawBytes": raw_len,
            "gzipBytes": gz_len,
        }
        manifest["packs"].append(summary)
        print(f"[built] {pid:28s} gz={gz_len:8d}B raw={raw_len:8d}B  builtIn={str(bundled):5s}  method={summary['methodRules']}  "
              f"prior={summary['selectorPriors']}  hintM={summary['hintMethods']}")

    (out_dir / "build-manifest.json").write_text(
        json.dumps(manifest, ensure_ascii=False, indent=2, sort_keys=True) + "\n", encoding="utf-8"
    )
    print(f"\n输出目录：{out_dir}")
    if app_res_dir is not None:
        print(f"App 内置资源：{app_res_dir}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
