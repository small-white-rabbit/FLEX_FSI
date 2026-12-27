#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
inference_mirror.py — 与 Patches/FLEXingAdIntelligenceEngine.m 对齐的纯 Python 推理镜像。

用途：
  1. 构建脚本（build_smartpacks.py）离线清洗 selectorPriors / bundleHints（硬黑名单、签名兼容、ABI 预检）；
  2. 离线回归测试（test_smartpacks.py）做留一交叉验证（LOO）与误报率断言。

只依赖 Python 标准库；逻辑与 ObjC C 函数一一对应，修改 ObjC 推理规则时需同步修改本文件。
"""

from __future__ import annotations

import json
from typing import Any, Dict, List, Optional, Set, Tuple

# FLEXingRuleValueType
VT_VOID, VT_OBJECT, VT_BOOL, VT_INT, VT_FLOAT, VT_STRING, VT_NULL, VT_CLASS, VT_CGRECT, VT_JSON = range(10)
# 本模块用到的 FLEXingRuleAction
ACT_RETURN, ACT_SKIP, ACT_SET_ARG, ACT_FILTER_ITEMS, ACT_SKIP_INSERT = 0, 1, 2, 13, 17

SCALAR_CHARS = {"B", "c", "q", "i", "I", "Q", "l", "L", "s", "S", "f", "d", "C"}
INT_CHARS = {"q", "i", "I", "Q", "l", "L", "s", "S", "C"}

BAD_PREFIXES = [
    "init", "dealloc", "setframe", "setbounds", "setcenter", "sethidden", "setalpha",
    "settransform", "setuserinteractionenabled", "setcontentmode", "setopaque",
    "addsubview", "insertsubview", "removefromsuperview", "bringsubviewtofront", "sendsubviewtoback",
    "layout", "drawrect", "setneeds", "sizetofit", "awake", "encode", "initwith",
    "loadview", "viewdid", "viewwill", "willmoveto", "didmoveto", "willtransition",
    "viewsafearea", "viewlayoutmargins", "updateviewconstraints",
    "traitcollection", "prepareforsegue", "shouldperformsegue",
    "setdelegate", "setdatasource", "constraintsvisualformat", "addconstraint", "removeconstraint",
    "observevalue", "willchangevalue", "didchangevalue",
    "methodsignature", "forwardinvocation", "resolvesinstance", "resolveinstance",
    "setvalueforkey", "setcustom", "register", "unregister", "addobserver", "removeobserver",
    "notificationcenter", "defaultcenter", "postnotification",
]
# 与 ObjC 保持一致：bringSubviewToFront / sendSubviewToBack 在 ObjC lower 后也会被 lower 前缀匹配
BAD_PREFIXES_LOWER = [b.lower() for b in BAD_PREFIXES]

# v2.1 追加：生命周期 / 通知 / 旋转 / 状态栏 / WebView / 前后台切换 语义一律不进入候选。
# 仅靠前缀挡不住 shouldAutorotate / supportedInterfaceOrientations / applicationWillTerminateNotification:
# 这类方法，这里统一改为「前缀 + 子串 + token」三重拦截（与 ObjC FLEXingInferHardBlocked 逐条对齐）。
BAD_PREFIXES_V21 = [
    "application", "addnotification", "removenotification", "shouldautorotate", "supportedinterface",
    "sendwin", "sendloss", "enterbackground", "enterforeground", "becomeactive", "resignactive",
    "webview", "setwebview", "statusbar", "memorywarning", "prefersstatusbar",
    "viewwilltransition", "viewwilllayout", "viewdidlayout",
]
BAD_PREFIXES_LOWER = BAD_PREFIXES_LOWER + BAD_PREFIXES_V21
BAD_CONTAINS_V21 = [
    "webview", "notification", "autorotate", "interfaceorientation", "statusbar",
    "memorywarning", "terminate", "enterbackground", "enterforeground",
    "becomeactive", "resignactive", "keyboard",
]
BAD_TOKENS_V21 = {
    "notification", "notifications", "observer", "observers", "terminate",
    "background", "foreground", "becomeactive", "resignactive",
    "autorotate", "orientation", "orientations", "statusbar", "memorywarning",
    "webview", "keyboard", "application",
}

# 运行期「规则检查」反馈的置信度修正（与 ObjC 引擎 FLEXingInferApplyFeedback 对齐）
FEEDBACK_EFFECTIVE_DELTA = 4
FEEDBACK_PROBABLE_DELTA = 2
FEEDBACK_SUSPECT_DELTA = -18

BAD_EXACT_LOWER = {
    "hash", "self", "class", "superclass", "description", "debugdescription", "isequal",
    "iskindofclass", "ismemberofclass", "respondstoselector", "conformstoprotocol",
    "retain", "release", "autorelease", "retaincount", "lock", "unlock", "trylock",
    "valueforkey", "intrinsiccontentsize", "systemlayoutsizetofittingsize",
}
VIP_PAY_TOKENS = {
    "vip", "svip", "premium", "member", "membership", "subscribe", "subscription",
    "purchase", "iap", "pay", "payment", "receipt", "trial", "order", "recharge",
    "billing", "storekit", "productid", "sku", "paid", "paywall",
}
RISK_TOKENS = {
    "password", "passwd", "credential", "captcha", "login", "logout", "signin",
    "token", "auth", "account", "risk", "securitycheck", "mute", "muted",
}
ANALYTICS_TOKENS = {
    "track", "tracking", "log", "logger", "report", "analytics", "metric", "metrics",
    "telemetry", "monitor", "monitoring", "impression", "exposure",
}
AD_CORE_TOKENS = {
    "ad", "ads", "advert", "adview", "admodel", "adinfo", "addata", "admanager",
    "splash", "splashad", "interstitial", "bannerad", "nativead", "guanggao", "kaiping",
}

# 信息流「关键类 → 源头方法」深挖（与 FLEXingAdIntelligenceEngine.m 对齐）：
# 先决条件是关键类因果门禁（强广告画像 ctxLevel==2，或类名自身带 ad 核心 token 的 ctxLevel==1），
# 普通业务类（UserManager / HomeFeedManager / 任意 ViewController）即使方法同名也不触发。
FEED_SOURCE_VERBS = {"load", "fetch", "request", "refresh", "pull", "start", "begin", "prepare"}
FEED_SOURCE_OBJECTS = {"session", "feed", "feeds", "data", "material", "creative", "inventory", "slot"}
FEED_SOURCE_EXCLUDE_TOKENS = {
    "image", "images", "icon", "url", "uri", "html", "web", "webview",
    "user", "profile", "avatar", "font", "skin", "audio", "video", "player",
    "view", "cell", "page", "tab", "menu", "push", "message", "chat",
    "completion", "callback", "handler", "block", "success", "fail", "failure",
}

# 模式内允许的 action（与 PackManager FLEXingPackIntelligenceActionAllowed 对齐）
INTEL_ALLOWED_ACTIONS = {0, 1, 2, 13, 17}
INTEL_STRATEGIES = {
    "skipOrBoolNo", "returnBoolNo", "returnZero", "returnNilObject", "emptyArrayOrFilter",
    "returnEmptyDict", "setBoolArgSafe", "setNumericArgSafe", "skipVoid", "filterAdItems",
    "skipAdInsertion", "safeByReturn",
}

# ── 关闭/退出类动作保护（与 ObjC FLEXingSelectorIsCloseOrExitAction 严格对齐）──────────────
# 这些 selector 负责把广告/开屏窗口从屏幕上关掉或结束会话。泛化 Skip 或改写返回值会让关闭
# 流程不执行，广告一直留在屏幕上（用户实测：加入 adClose 方法后广告不会自动关闭）。
CLOSE_EXIT_TOKENS = {
    "close", "closed", "closing", "dismiss", "dismissed", "dismissing", "dismissal",
    "remove", "removed", "removing", "destroy", "destroyed", "destroying",
    "exit", "quit", "hide", "hidden", "cleanup", "clear", "skip",
}
# 首个 token 是查询 / 配置 / 展示动词时，是「关于关闭状态的 getter / 开关」而非关闭动作本身
# （isClosed / showCloseBtn / checkShowWithCloseKey:CloseType: / getCloseRightMargin / setOnAdClosed:）。
CLOSE_QUERY_FIRST_TOKENS = {
    "is", "are", "has", "have", "can", "could", "should", "will", "would", "do", "does",
    "need", "needs", "allow", "allows", "show", "shows", "get", "gets", "fetch", "check",
    "set", "add", "adds", "config", "configure", "enable", "enables", "update", "updates",
    "use", "uses", "contains", "find", "query", "display",
}

Plan = Tuple[int, int, Optional[str], int, bool]  # action, valueType, value, argumentIndex, ok
NO_PLAN: Plan = (0, 0, None, 1, False)


def skip_qualifiers(s: str, p: int) -> int:
    n = len(s)
    while p < n and (s[p] in "rnNoORV" or s[p].isdigit()):
        p += 1
    return p


def skip_one_type(s: str, p: int) -> int:
    p = skip_qualifiers(s, p)
    if p >= len(s):
        return p
    c = s[p]
    if c == "^":
        return skip_one_type(s, p + 1)
    if c == "@":
        p += 1
        if p < len(s) and s[p] == "?":
            return p + 1
        if p < len(s) and s[p] == '"':
            p += 1
            while p < len(s) and s[p] != '"':
                p += 1
            return p + 1 if p < len(s) else p
        return p
    if c in "{([":
        close = {"{": "}", "(": ")", "[": "]"}[c]
        depth = 1
        p += 1
        while p < len(s) and depth > 0:
            if s[p] == '"':
                p += 1
                while p < len(s) and s[p] != '"':
                    p += 1
                if p < len(s):
                    p += 1
                continue
            if s[p] == close:
                depth -= 1
            elif s[p] == c:
                depth += 1
            p += 1
        return p
    if c == "b":
        p += 1
        while p < len(s) and s[p].isdigit():
            p += 1
        return p
    return p + 1


def is_block_return(enc: Any) -> bool:
    """返回类型是否为 block（@?）。

    返回 block 的 getter（successCompletionBlock / callbackAdShowBlock / willGetAdBlock 等）
    不能生成任何规则：ReturnValue 返回 nil/[] 后调用方执行 block() 会直接崩溃
    （与 FLEXingTypeEncoding 门禁同源，精确线索同样不例外）。
    """
    if not isinstance(enc, str) or not enc:
        return False
    p = skip_qualifiers(enc, 0)
    return enc[p:p + 2] == "@?"


def parse_encoding(enc: Any) -> Optional[Tuple[str, List[str]]]:
    if not isinstance(enc, str) or not enc or "..." in enc:
        return None
    p = skip_qualifiers(enc, 0)
    if p >= len(enc):
        return None
    ret = enc[p]
    if ret in "{([b\0":
        return None
    p = skip_one_type(enc, p)
    for _ in range(2):
        p = skip_one_type(enc, p)
        while p < len(enc) and enc[p].isdigit():
            p += 1
    args: List[str] = []
    while p < len(enc) and enc[p] != "\0" and len(args) < 16:
        st = p
        end = skip_one_type(enc, p)
        if end <= st:
            break
        args.append(enc[st:end])
        p = end
        while p < len(enc) and enc[p].isdigit():
            p += 1
        if len(args) >= 12:
            break
    return ret, args


def arg_char(arg_type: str) -> str:
    p = skip_qualifiers(arg_type or "", 0)
    return arg_type[p] if p < len(arg_type) else ""


def object_class_from_type(arg_type: str) -> Optional[str]:
    p = skip_qualifiers(arg_type or "", 0)
    if arg_type[p:p + 2] != '@"':
        return None
    rest = arg_type[p + 2:]
    q = rest.find('"')
    if q <= 0:
        return None
    name = rest[:q].split("<")[0]
    return name if len(name) >= 2 else None


def infer_token_list(text: Optional[str]) -> List[str]:
    """与 FLEXingInferTokens 完全一致的手写 camelCase 分词，按出现顺序返回 token 列表。"""
    text = text or ""
    toks: List[str] = []
    cur: List[str] = []
    prev = ""
    for i, ch in enumerate(text):
        ok = ("a" <= ch <= "z") or ("A" <= ch <= "Z") or ("0" <= ch <= "9") or ord(ch) >= 0x80
        if not ok:
            if cur:
                toks.append("".join(cur).lower())
                cur = []
            prev = ch
            continue
        cu = "A" <= ch <= "Z"
        pl = ("a" <= prev <= "z") or ("0" <= prev <= "9")
        pu = "A" <= prev <= "Z"
        nl = i + 1 < len(text) and ("a" <= text[i + 1] <= "z")
        if cur and ((cu and pl) or (cu and pu and nl)):
            toks.append("".join(cur).lower())
            cur = []
        cur.append(ch)
        prev = ch
    if cur:
        toks.append("".join(cur).lower())
    return toks


def infer_tokens(text: Optional[str]) -> Set[str]:
    """与 FLEXingInferTokens 完全一致的手写 camelCase 分词（集合视图）。"""
    return set(infer_token_list(text))


def is_close_or_exit_action(sel: str) -> bool:
    """关闭/退出类动作 selector：adClose / closeAd / dismissAd / splashAdClosed: / handleSkipVideo 等。

    跳过（Skip）或改写返回值会让广告关闭流程不执行，广告留在屏幕上。倒计时结束动作
    （skipCountdown / endCountdown / countdownTimeup）是合法的「立刻结束」控制点，不在其列；
    首个 token 为查询/配置动词（isClosed / showCloseBtn / getCloseRightMargin / setOnAdClosed:）也不算。
    """
    if not isinstance(sel, str) or not sel:
        return False
    ordered = infer_token_list(sel)
    if not ordered:
        return False
    toks = set(ordered)
    timer_like = bool(toks & {"countdown", "timer", "duration"})
    if timer_like and (toks & {"skip", "end", "finish", "complete", "timeup"}):
        return False
    if not (toks & CLOSE_EXIT_TOKENS):
        return False
    if ordered[0] in CLOSE_QUERY_FIRST_TOKENS:
        return False
    return True


def has_ad_core_token(tokens: Set[str]) -> bool:
    return bool(tokens & AD_CORE_TOKENS)


def hard_blocked(sel: str) -> bool:
    if not isinstance(sel, str) or len(sel) < 3:
        return True
    low = sel.lower()
    if any(low.startswith(b) for b in BAD_PREFIXES_LOWER):
        return True
    if low in BAD_EXACT_LOWER:
        return True
    toks = infer_tokens(sel)
    if toks & (VIP_PAY_TOKENS | RISK_TOKENS | ANALYTICS_TOKENS | BAD_TOKENS_V21):
        return True
    if any(s in low for s in BAD_CONTAINS_V21):
        return True
    if "vip" in low or "subscription" in low or "inapppurchase" in low or "paywall" in low:
        return True
    return False


def unsupported_encoding(enc: str) -> bool:
    """对齐 FLEXingTypeEncoding unsupportedReasonForTypeEncoding: 的现行实际行为。

    注意：ObjC 中 FLEXingAIReturnTypeLength 对非结构体返回返回整串长度，导致后面的参数循环
    从不执行；这里忠实复现「只检查 enc[0] 返回类型」的现行口径（不擅自改变公共函数行为）。
    参数与变参的结构安全由 parse_encoding + passes_signature_gate 兜底。
    """
    if not isinstance(enc, str) or not enc:
        return True
    c = enc[0]
    if is_block_return(enc):
        return True
    if c == "{":
        return not enc.startswith("{CGRect")
    supported_ret = {"v", "@", "B", "#", "i", "l", "q", "I", "L", "Q", "c", "C", "s", "S", "f", "d"}
    return c not in supported_ret


def passes_type_engine_support(enc: str) -> bool:
    """FLEXingInferValidatePlan 中 unsupportedReasonForTypeEncoding == nil 的部分。"""
    return not unsupported_encoding(enc)


def bool_literal_for_selector(sel: str) -> str:
    low = (sel or "").lower()
    if any(x in low for x in ("hide", "hidden", "block", "disable", "close", "skip", "forbid", "notallow")):
        return "YES"
    return "NO"


def plan_for_strategy(strategy: str, sel: str, ret: str, args: List[str],
                      ins_elig: bool, filt_elig: bool, prefer_filter: bool = True) -> Plan:
    n = len(args)
    a1 = arg_char(args[0]) if n >= 1 else ""

    def rv(vt: int, v: str) -> Plan:
        return (ACT_RETURN, vt, v, 1, True)

    def pv(vt: int, v: str) -> Plan:
        return (ACT_SET_ARG, vt, v, 1, True)

    def skip_p() -> Plan:
        return (ACT_SKIP, VT_VOID, None, 1, True)

    if strategy == "filterAdItems":
        return (ACT_FILTER_ITEMS, VT_VOID, None, 1, True) if filt_elig else NO_PLAN
    if strategy == "skipAdInsertion":
        return (ACT_SKIP_INSERT, VT_VOID, None, 1, True) if ins_elig else NO_PLAN
    if strategy == "emptyArrayOrFilter":
        if ret != "@":
            return NO_PLAN
        if prefer_filter and filt_elig:
            return (ACT_FILTER_ITEMS, VT_VOID, None, 1, True)
        return rv(VT_JSON, "[]")
    if strategy == "returnBoolNo":
        return rv(VT_BOOL, "NO") if ret in ("B", "c") else NO_PLAN
    if strategy == "returnZero":
        if ret not in SCALAR_CHARS:
            return NO_PLAN
        if ret in ("B", "c"):
            return rv(VT_BOOL, "NO")
        if ret in ("f", "d"):
            return rv(VT_FLOAT, "0")
        return rv(VT_INT, "0")
    if strategy == "returnNilObject":
        return rv(VT_OBJECT, "nil") if ret == "@" else NO_PLAN
    if strategy == "returnEmptyDict":
        # 空容器而非 nil：调用方随后做 [dict objectForKey:] / count 时行为与真实空字典一致
        return rv(VT_JSON, "{}") if ret == "@" else NO_PLAN
    if strategy == "setBoolArgSafe":
        if ret == "v" and n == 1 and a1 in ("B", "c"):
            return pv(VT_BOOL, bool_literal_for_selector(sel))
        return NO_PLAN
    if strategy == "setNumericArgSafe":
        if ret == "v" and n == 1 and a1 in SCALAR_CHARS and a1 not in ("B", "c"):
            return pv(VT_FLOAT if a1 in ("f", "d") else VT_INT, "0")
        return NO_PLAN
    if strategy == "skipVoid":
        return skip_p() if ret == "v" else NO_PLAN
    if strategy == "skipOrBoolNo":
        if ret == "v":
            return skip_p()
        if ret in ("B", "c"):
            return rv(VT_BOOL, "NO")
        return NO_PLAN

    # safeByReturn
    if ret == "v":
        return skip_p()
    if ret == "@":
        if prefer_filter and filt_elig:
            return (ACT_FILTER_ITEMS, VT_VOID, None, 1, True)
        return rv(VT_OBJECT, "nil")
    if ret in ("B", "c"):
        return rv(VT_BOOL, bool_literal_for_selector(sel))
    if ret in SCALAR_CHARS:
        return rv(VT_FLOAT if ret in ("f", "d") else VT_INT, "0")
    return NO_PLAN


def _objc_bool_value(raw: Optional[str]) -> bool:
    s = str(raw or "").strip().upper()
    return s in ("YES", "1", "TRUE")


def adapt_hint_plan(action: int, value_type: int, raw_value: Optional[str],
                    sel: str, ret: str, args: List[str],
                    ins_elig: bool, filt_elig: bool) -> Plan:
    fb = plan_for_strategy("safeByReturn", sel, ret, args, ins_elig, filt_elig, False)
    if ret not in SCALAR_CHARS and ret != "v" and ret != "@":
        return fb

    def rv(vt: int, v: str) -> Plan:
        return (ACT_RETURN, vt, v, 1, True)

    def pv(vt: int, v: str) -> Plan:
        return (ACT_SET_ARG, vt, v, 1, True)

    if action == ACT_FILTER_ITEMS:
        return (ACT_FILTER_ITEMS, VT_VOID, None, 1, True) if filt_elig else fb
    if action == ACT_SKIP_INSERT:
        return (ACT_SKIP_INSERT, VT_VOID, None, 1, True) if ins_elig else fb
    if action == ACT_SKIP:
        return (ACT_SKIP, VT_VOID, None, 1, True) if ret == "v" else fb
    if action == ACT_SET_ARG:
        if ret != "v" or not args:
            return fb
        a1 = arg_char(args[0])
        if value_type == VT_BOOL and a1 in ("B", "c"):
            return pv(VT_BOOL, "YES" if _objc_bool_value(raw_value) else "NO")
        if value_type == VT_INT and a1 in INT_CHARS:
            return pv(VT_INT, str(raw_value) if raw_value else "0")
        if value_type == VT_FLOAT and a1 in ("f", "d"):
            return pv(VT_FLOAT, str(raw_value) if raw_value else "0")
        return fb
    if action == ACT_RETURN:
        if ret == "@":
            if value_type in (VT_OBJECT, VT_NULL):
                return rv(VT_OBJECT, "nil")
            if value_type == VT_JSON:
                return rv(VT_JSON, raw_value if raw_value else "[]")
            if value_type == VT_STRING and raw_value and len(raw_value) <= 200:
                return rv(VT_STRING, raw_value)
            return fb
        if ret in ("B", "c") and value_type == VT_BOOL:
            return rv(VT_BOOL, "YES" if _objc_bool_value(raw_value) else "NO")
        if ret in SCALAR_CHARS and ret not in ("B", "c"):
            if value_type == VT_INT and ret in INT_CHARS:
                return rv(VT_INT, str(raw_value) if raw_value else "0")
            if value_type == VT_FLOAT and ret in ("f", "d"):
                return rv(VT_FLOAT, str(raw_value) if raw_value else "0")
        return fb
    return fb


def passes_signature_gate(p: Plan, ret: str, args: List[str], cls_name: str, enc: str) -> bool:
    if not p[4] or not enc:
        return False
    if is_block_return(enc):
        return False
    act, vt, _val, idx, _ = p
    if ret not in ("v", "@") and ret not in SCALAR_CHARS:
        return False
    if act == ACT_FILTER_ITEMS:
        if ret != "@" or len(args) > 1 or (len(args) == 1 and arg_char(args[0]) != "@"):
            return False
    elif act == ACT_SKIP_INSERT:
        if cls_name.startswith(("UI", "_UI", "WK", "NS")):
            return False
        if ret not in ("v", "B", "c") or not (1 <= len(args) <= 2):
            return False
        has_obj = False
        for at in args:
            c = arg_char(at)
            if c == "@":
                has_obj = True
            elif c not in SCALAR_CHARS:
                return False
        if not has_obj:
            return False
    elif act == ACT_SET_ARG:
        if not (1 <= idx <= len(args)):
            return False
        ac = arg_char(args[idx - 1])
        if vt == VT_BOOL and ac not in ("B", "c"):
            return False
        if vt == VT_INT and ac not in INT_CHARS:
            return False
        if vt == VT_FLOAT and ac not in ("f", "d"):
            return False
        if vt not in (VT_BOOL, VT_INT, VT_FLOAT):
            return False
    elif act == ACT_SKIP:
        if ret != "v":
            return False
    elif act == ACT_RETURN:
        if vt == VT_BOOL and ret not in ("B", "c"):
            return False
        if vt in (VT_OBJECT, VT_NULL) and ret != "@":
            return False
        if vt == VT_JSON and ret != "@":
            return False
        if vt == VT_STRING and ret != "@":
            return False
        if vt == VT_INT and ret not in INT_CHARS:
            return False
        if vt == VT_FLOAT and ret not in ("f", "d"):
            return False
        if vt not in (VT_BOOL, VT_OBJECT, VT_NULL, VT_JSON, VT_STRING, VT_INT, VT_FLOAT):
            return False
    return True


def validate_plan(p: Plan, cls_name: str, enc: str) -> bool:
    parsed = parse_encoding(enc)
    if not parsed:
        return False
    ret, args = parsed
    if not passes_signature_gate(p, ret, args, cls_name, enc):
        return False
    if p[0] == ACT_RETURN and p[1] == VT_JSON:
        try:
            j = json.loads(p[2] or "")
        except Exception:
            return False
        if not isinstance(j, (list, dict)):
            return False
    if not passes_type_engine_support(enc):
        return False
    return True


def normalize_action_value(action: int, value_type: int, raw_value: Any) -> Optional[str]:
    """与 PackManager FLEXingPackNormalizeActionValue 对齐。"""
    v = raw_value if isinstance(raw_value, str) else None
    vb = _objc_bool_value(v)
    if action in (ACT_SKIP, ACT_FILTER_ITEMS, ACT_SKIP_INSERT):
        return None
    if action == ACT_SET_ARG:
        if value_type == VT_BOOL:
            return "YES" if vb else "NO"
        if value_type in (VT_INT, VT_FLOAT):
            return v if v else "0"
        return None
    # ReturnValue
    if value_type == VT_VOID:
        return None
    if value_type == VT_BOOL:
        return "YES" if vb else "NO"
    if value_type in (VT_OBJECT, VT_NULL, 7):
        return "nil"
    if value_type == VT_JSON:
        return v if v else "[]"
    return v if (v and len(v) <= 200) else "0"


def _is_known_ad_class(model: Dict[str, Any], cls_name: str) -> bool:
    if cls_name in (model.get("hintClassTypes") or {}):
        return True
    if cls_name in (model.get("knownAdClasses") or set()):
        return True
    for p in model.get("adPrefixes") or []:
        if p and cls_name.startswith(p):
            return True
    if cls_name in (model.get("sdkExact") or set()):
        return True
    for p in model.get("sdkPrefixes") or []:
        if p and len(p) >= 2 and cls_name.startswith(p):
            return True
    return False


def _is_launch_class(model: Dict[str, Any], cls_name: str) -> bool:
    return cls_name in (model.get("launchClasses") or set())


def _is_strong_ad_class(model: Dict[str, Any], cls_name: str) -> bool:
    return _is_known_ad_class(model, cls_name) or _is_launch_class(model, cls_name)


def _weak_ad_name(cls_name: str) -> bool:
    if not cls_name:
        return False
    toks = infer_tokens(cls_name)
    low = cls_name.lower()
    if has_ad_core_token(toks):
        return True
    return any(x in low for x in ("splash", "launchad", "startad", "openad", "bannerview", "adloader", "admanager"))


def _class_ad_context_level(model: Dict[str, Any], cls_name: str, cls_tokens: Set[str],
                            meta: Optional[Dict[str, Any]] = None) -> int:
    """类级广告上下文等级（2 强画像 / 1 弱名字线索 / 0 无）。

    meta 为可选的运行时结构证据（ObjC 端通过 class_copyIvarList / 父类链读取，离线镜像可显式传入）：
      - superClasses: 父类链类名列表（含混淆子类继承已知广告类的情况）
      - referencedClasses: 属性/ivar/方法签名里出现的对象类名列表
    """
    if _is_strong_ad_class(model, cls_name):
        return 2
    if meta:
        for sup in meta.get("superClasses") or []:
            if _is_strong_ad_class(model, sup):
                return 2
        for ref in meta.get("referencedClasses") or []:
            if _is_strong_ad_class(model, ref):
                return 2
        for ref in meta.get("referencedClasses") or []:
            if _weak_ad_name(ref):
                return 1
        for sup in meta.get("superClasses") or []:
            if _weak_ad_name(sup):
                return 1
    if _weak_ad_name(cls_name):
        return 1
    return 0


def _param_ad_signal(model: Dict[str, Any], arg_type: str) -> Tuple[int, Optional[str]]:
    p_cls = object_class_from_type(arg_type)
    if p_cls:
        if p_cls in (model.get("hintClassTypes") or {}) or _is_known_ad_class(model, p_cls):
            return 2, p_cls
    src = (p_cls or arg_type).lower()
    if any(s in src for s in (
            "admodel", "adinfo", "addata", "aditem", "adentity", "adconfig",
            "splashad", "nativead", "adrequest", "advert", "adparam")):
        return 1, p_cls
    return 0, p_cls


def _contains_any(low: str, needles: List[str]) -> bool:
    return any(n in low for n in needles)


def match_pattern(pat: Dict[str, Any], sel_lower: str, sel_tokens: Set[str],
                  ret: str, args: List[str], ctx_level: int, is_uiview: bool,
                  model: Dict[str, Any]) -> Tuple[int, str, int, Optional[str]]:
    ret_chars = pat.get("returnChars") or []
    if ret_chars and ret not in ret_chars:
        return 0, "", 0, None
    max_params = int(pat.get("maxParams", 2))
    if len(args) > max_params:
        return 0, "", 0, None
    if pat.get("excludeUIView") and is_uiview:
        return 0, "", 0, None
    if pat.get("needAdContext") and ctx_level == 0:
        return 0, "", 0, None

    for t in pat.get("tokensAll") or []:
        if t in sel_tokens:
            continue
        if t == "ad" and "ads" in sel_tokens:
            continue
        if t == "ads" and "ad" in sel_tokens:
            continue
        return 0, "", 0, None
    for t in pat.get("tokensNot") or []:
        if t in sel_tokens:
            return 0, "", 0, None
    tokens_any = pat.get("tokensAny") or []
    if tokens_any:
        hit = any((t in sel_tokens or (t == "ad" and "ads" in sel_tokens) or (t == "ads" and "ad" in sel_tokens))
                  for t in tokens_any)
        if not hit:
            return 0, "", 0, None
    sub_any = pat.get("substringsAny") or []
    if sub_any and not _contains_any(sel_lower, sub_any):
        return 0, "", 0, None

    param_toks = pat.get("paramTypeTokens") or []
    p_signal = 0
    p_class = None
    if param_toks:
        p_idx = int(pat.get("paramIndex", 1)) or 1
        if p_idx < 1:
            p_idx = 1
        if p_idx > len(args):
            return 0, "", 0, None
        arg_l = args[p_idx - 1].lower()
        if not any(pt in arg_l for pt in param_toks):
            return 0, "", 0, None
        p_signal, p_class = _param_ad_signal(model, args[p_idx - 1])

    if param_toks:
        pc = p_class or "广告数据模型"
        evidence = f"参数类型为已知广告类 {pc}" if p_signal == 2 else f"参数类型含广告数据特征（{pc}）"
    elif sub_any:
        evidence = f"命中「{pat.get('label') or pat.get('id') or ''}」模式"
    else:
        evidence = f"方法语义命中「{pat.get('label') or ''}」"
    return int(pat.get("score", 0)), evidence, p_signal, p_class


def usage_bucket(sel: str, action: int) -> str:
    low = (sel or "").lower()
    if action in (ACT_FILTER_ITEMS, ACT_SKIP_INSERT) or _contains_any(low, ["numberof", "array", "list", "items", "datasource", "insert", "append"]):
        return "data"
    if _contains_any(low, ["countdown", "remain", "lefttime", "duration", "skiptime"]):
        return "time"
    if _contains_any(low, ["load", "request", "fetch", "preload", "prepare", "init"]):
        return "load"
    if _contains_any(low, ["show", "present", "display", "render"]):
        return "show"
    if action == ACT_SET_ARG or low.startswith("set"):
        return "config"
    if _contains_any(low, ["close", "dismiss", "skip", "finish", "end"]):
        return "end"
    return "other"


def feedback_from_verdicts(verdicts: Optional[Dict[str, int]]) -> Optional[Dict[str, Any]]:
    """把规则检查的聚合计数转成 evaluate_method(feedback=...) 入参（与 ObjC 端取值口径一致）。

    verdicts: {"effective": n, "probable": n, "suspect": n}
    优先级：直接有效(+4) > 疑似无效(-18) > 仅旁证有效(+2)。
    """
    if not isinstance(verdicts, dict):
        return None
    eff = int(verdicts.get("effective", 0) or 0)
    prob = int(verdicts.get("probable", 0) or 0)
    sus = int(verdicts.get("suspect", 0) or 0)
    if eff > 0:
        return {"delta": FEEDBACK_EFFECTIVE_DELTA, "label": "规则检查：有效"}
    if sus > 0:
        return {"delta": FEEDBACK_SUSPECT_DELTA, "label": "规则检查：疑似无效"}
    if prob > 0:
        return {"delta": FEEDBACK_PROBABLE_DELTA, "label": "规则检查：有效旁证"}
    return None


def _apply_feedback(conf: float, evidence: str, feedback: Optional[Dict[str, Any]]) -> Tuple[float, str]:
    if not isinstance(feedback, dict):
        return conf, evidence
    delta = int(feedback.get("delta", 0) or 0)
    label = feedback.get("label")
    if delta:
        conf = min(99, max(1, conf + delta))
    if isinstance(label, str) and label:
        evidence = f"{evidence} · {label}" if evidence else label
    return conf, evidence


def _has_block_arg(args: List[str]) -> bool:
    return any("@?" in at for at in args)


def is_exit_critical_callback(cls_name: str, sel: str) -> bool:
    """与 ObjC FLEXingLaunchAdTerminatorSelectorIsExitCriticalCallback 严格一一对应（纯子串口径）。

    仅用于拦截「泛化 Skip」作用于倒计时结束 / 计时 fire / 开屏失败关闭转发回调（Skip 它们会焊死
    SDK 关开屏窗口的状态机出口）。不碰信息流有效的 didFinishLoad 数据分发拦截与用户 skip 动作。
    """
    if not isinstance(sel, str) or len(sel) == 0:
        return False
    lower = sel.lower()
    cls_lower = (cls_name or "").lower()
    timer_like = ("countdown" in lower) or ("timer" in lower) or ("duration" in lower)
    finish_like = (("finish" in lower) or ("complete" in lower) or ("timeup" in lower)
                   or lower.endswith("end") or lower.endswith("end:"))
    if timer_like and finish_like and "skip" not in lower:
        return True
    if "fire" in lower and "timer" in lower:
        return True
    if lower.startswith("noti") and (
        "fail" in lower or "error" in lower or "finish" in lower or "loaded" in lower or "complete" in lower
    ):
        return True
    fail_exit = any(x in lower for x in ("didfail", "failtodisplay", "failloading", "failtopresent"))
    launch_cls = any(x in cls_lower for x in ("splash", "launchad", "kaiping", "openscreen"))
    if fail_exit and launch_cls:
        return True
    if launch_cls and "viewdisplay" in lower:
        return True
    if "didfinishloading" in lower or "didcompleteloading" in lower:
        return True
    # 5) 关闭/退出类动作（adClose / closeAd / dismissAd / splashAdClosed: / handleSkipVideo 等）：
    #    Skip 它们会让广告关闭流程不执行，广告留在屏幕上（用户实测 adClose 反馈）。
    if is_close_or_exit_action(sel):
        return True
    return False


LAUNCH_SHOW_ENTRY_TOKENS = (
    "startad", "launchad", "splashad", "splashview", "kaipingad", "openscreenad", "startsplash",
)
# 展示/状态编排动词（setupLaunchAd 属构建期安全 Skip 点，不在此列）。
LAUNCH_SHOW_ENTRY_VERBS = ("show", "present", "display", "start", "prepare")
# 请求/加载动词：跳过它们时广告从未进入展示/计时状态机，属于「请求层拦截」。
LAUNCH_REQUEST_ENTRY_VERBS = ("load", "request", "preload", "fetch", "download")


def is_launch_request_entry(sel: str) -> bool:
    """与 ObjC FLEXingLaunchAdTerminatorSelectorIsLaunchRequestEntry 严格对齐。

    开屏请求/加载入口（loadStartAdInfo / requestSplashAd / preloadStartAd 等）：
    启动广告词 + load/request/preload/fetch/download，且不含 show/present/display。
    在完整启动链路上这类 Skip 属于用户要优先尝试的「请求层拦截」：广告从未进入
    「展示 → 计时 → 撤启动图」状态机，不会卡在开屏 logo。
    """
    if not isinstance(sel, str) or len(sel) < 8:
        return False
    low = sel.lower()
    if not any(t in low for t in LAUNCH_SHOW_ENTRY_TOKENS):
        return False
    if any(v in low for v in ("show", "present", "display")):
        return False
    return any(v in low for v in LAUNCH_REQUEST_ENTRY_VERBS)


def is_launch_show_entry(sel: str) -> bool:
    """与 ObjC FLEXingLaunchAdTerminatorSelectorIsLaunchShowEntry 严格对齐（纯子串口径）。

    识别开屏展示/状态入口及状态 setter（showStartADView / setShowingStartADView: /
    setShowingStartAD: / showLaunchAd / showSplashAd 等）；请求/加载入口
    （loadStartAdInfo 等）由 is_launch_request_entry 判定，不算展示入口。
    是否真的与宿主启动状态机耦合，须再结合 launch_state_machine_signals /
    ObjC FLEXingLaunchAdTerminatorClassHasLaunchStateMachine 的类方法链路证据。
    耦合类上的展示/状态入口与 setter 不自动推荐 Skip / 写 NO（会卡开屏 logo），
    但请求/加载入口仍保留为 Skip 建议（请求层拦截）；简单开关型 App 照常放行。
    """
    if not isinstance(sel, str) or len(sel) < 8:
        return False
    if is_launch_request_entry(sel):
        return False
    low = sel.lower()
    if not any(t in low for t in LAUNCH_SHOW_ENTRY_TOKENS):
        return False
    return any(v in low for v in LAUNCH_SHOW_ENTRY_VERBS)


# 启动链路耦合判据（与 ObjC FLEXingLaunchAdTerminatorClassHasLaunchStateMachine 对齐）：
# 只有「同类既有开屏展示/请求入口，又有广告语境下的计时/跳过或撤容器/收尾伴随方法」才算
# 完整链路（如淘股吧 GBAdManager：showStartADView: / loadStartAdInfo + adTimerOperate: /
# removeAdContainerView:）。此前用 timer/finish/request 三类宽信号 >=2 类，会让
# UIViewController / AFURLSessionManager / FMDatabase 等普通类凭 completion/request/close
# 被误判为耦合，把 ADS 大量有效建议排除掉（用户实测识别骤减）。
LAUNCH_SM_AD_SCOPE = (
    "startad", "launchad", "splashad", "splashview", "startsplash", "kaiping", "openscreen",
    "flashscreen", "adcontainer", "adtimer", "adtime", "adinterval", "adview", "admanager",
    "adcontroller", "adcell", "adslot", "removead", "closead", "dismissad", "hidead",
    "skipad", "adclose", "addismiss", "adskip", "adsplash",
)
LAUNCH_SM_COMPANION = (
    "timer", "countdown", "dismiss", "skip", "remove", "close", "finish",
    "complete", "timeup", "cleanup", "enterapp", "enterhome", "hide", "destroy",
)


def launch_state_machine_signals(methods) -> dict:
    """与 ObjC FLEXingLaunchAdTerminatorClassHasLaunchStateMachine 严格对齐的纯函数判据。

    返回 {"entry", "companion", "coupled"}：同类方法里既命中开屏展示/请求入口
    （is_launch_show_entry 或 is_launch_request_entry），又命中「广告语境 token +
    计时/跳过/收尾伴随信号」时，认定该类处于完整启动状态机链路（coupled=True）。
    此时 Skip 展示入口或把展示开关写 NO 会打断结束回调、卡在开屏 logo；
    请求/加载入口（loadStartAdInfo）仍允许 Skip（请求层拦截）。
    简单开关型 App（只有 isShowingStartAD / setShowingStartAD:）coupled=False，
    允许用 ReturnValue NO / SetArgument NO 干净关闭。
    """
    lows = [str(m).lower() for m in (methods or [])]
    entry = any(is_launch_show_entry(str(m)) or is_launch_request_entry(str(m))
                for m in (methods or []))
    companion = any(any(a in s for a in LAUNCH_SM_AD_SCOPE) and
                    any(t in s for t in LAUNCH_SM_COMPANION) for s in lows)
    return {
        "entry": entry,
        "companion": companion,
        "coupled": entry and companion,
    }


LAUNCH_ORCHESTRATION_VERBS = (
    "show", "present", "display", "load", "start", "request",
    "prepare", "open", "run", "begin", "launch", "attemp",
)
LAUNCH_ORCHESTRATION_EXCLUDES = (
    "timer", "countdown", "tick", "duration", "timeout",
    "finish", "complete", "timeup", "setup", "build",
    "create", "make", "construct", "assemble",
)


def is_launch_orchestration(sel: str) -> bool:
    """与 ObjC FLEXingLaunchAdTerminatorSelectorIsLaunchOrchestration 严格对齐。

    仅识别启动/开屏「运行时编排动词」，排除关闭/结束、倒计时/计时与构建期 setup/build/create。
    必须与 launch_state_machine_signals(methods)["coupled"] 组合判断，不能单独用于封禁
    （简单开关型 App 上 Skip 这类方法可能是有效去广告手段）。
    """
    if not isinstance(sel, str) or len(sel) < 4:
        return False
    low = sel.lower()
    if any(x in low for x in LAUNCH_ORCHESTRATION_EXCLUDES):
        return False
    if is_close_or_exit_action(sel):
        return False
    return any(v in low for v in LAUNCH_ORCHESTRATION_VERBS)


def is_setter_selector(sel: str) -> bool:
    """与 ObjC FLEXingLaunchAdTerminatorSelectorIsSetterName 一致：set 前缀 + 第 4 字符大写。

    setter 只允许用 SetArgument（action=2）改参数，泛化 Skip（action=1）会跳过整个赋值破坏状态机。
    """
    return isinstance(sel, str) and len(sel) >= 4 and sel.startswith("set") and "A" <= sel[3] <= "Z"


def _is_feed_source_selector(sel_tokens: Set[str]) -> bool:
    """信息流会话/源头加载方法语义（只针对不带 ad token 的方法；带 ad 的由 methodPatterns 处理）。"""
    if has_ad_core_token(sel_tokens) or (sel_tokens & FEED_SOURCE_EXCLUDE_TOKENS):
        return False
    if not (sel_tokens & FEED_SOURCE_VERBS):
        return False
    objs = sel_tokens & FEED_SOURCE_OBJECTS
    if not objs:
        return False
    # session 是用户实测源头锚点；data/feed 等泛宾语额外限制 token 数，避免长业务方法名误命中
    if "session" not in objs and len(sel_tokens) > 4:
        return False
    return True


def _feed_source_class_gate(cls_name: str, ctx_level: int, is_uiview: bool, vc_like: bool) -> bool:
    """因果门禁：规则挂在哪个类上必须该类本身是广告关键类，普通业务类同名方法不触发。"""
    if is_uiview or vc_like or not cls_name:
        return False
    if cls_name.startswith(("UI", "_UI", "NS", "WK", "FLEX")):
        return False
    if ctx_level == 2:
        return True
    return ctx_level == 1 and has_ad_core_token(infer_tokens(cls_name))


def evaluate_method(model: Dict[str, Any], cls_name: str, sel: str, enc: str,
                    is_cm: bool = False, is_uiview: bool = False,
                    min_general_conf: float = 62.0,
                    cls_meta: Optional[Dict[str, Any]] = None,
                    feedback: Optional[Dict[str, Any]] = None,
                    is_vc: bool = False) -> Optional[Dict[str, Any]]:
    """与 FLEXingInferEvaluateMethod 对齐的单方法推理。返回 None 或候选字典。

    cls_meta: 可选结构证据（superClasses / referencedClasses，ObjC 端由运行时读取）。
    feedback: 可选规则检查反馈（{delta, label}，ObjC 端由 FLEXingRuleAudit 快照生成）。
    is_vc: 可选显式标记类为 UIViewController 子类（默认同时按 ViewController 后缀兜底）。
    """
    parsed = parse_encoding(enc)
    if not parsed or not sel:
        return None
    if is_block_return(enc):
        return None
    ret, args = parsed
    sel_tokens = infer_tokens(sel)
    sel_lower = sel.lower()
    if hard_blocked(sel):
        return None
    # 关闭/退出类动作（adClose / closeAd / dismissAd / splashAdClosed: / handleSkipVideo 等）：
    # 跳过或改写返回值会阻止广告关闭流程执行，广告一直留在屏幕上（用户实测 adClose 反馈）；
    # 这类方法一律不作为推理候选（精确线索同样不豁免，旧包残留线索也拦得住）。
    if is_close_or_exit_action(sel):
        return None

    ctx_level = _class_ad_context_level(model, cls_name, infer_tokens(cls_name), cls_meta)
    ins_elig, filt_elig = eligibility(cls_name, ret, args, is_uiview)
    vc_like = bool(is_vc) or cls_name.endswith("ViewController")
    has_block = _has_block_arg(args)

    def make_sug(pl: Plan, confidence: float, evidence: str, source_kind: str) -> Optional[Dict[str, Any]]:
        # 与 ObjC 出口门禁一致：只拦泛化 Skip 的退出收尾回调与 setter（精确 matched_hint 是已验证线索）。
        # 展示入口 / 运行时编排动词是否排除取决于运行期类是否具备完整启动状态机链路
        # （ObjC FLEXingLaunchAdTerminatorClassHasLaunchStateMachine + is_launch_orchestration）；
        # 离线镜像无类表，不做无条件拦截，以免误伤简单开关型 App 的有效建议。
        if matched_hint is None and pl[0] == ACT_SKIP and (
            is_exit_critical_callback(cls_name, sel) or is_setter_selector(sel)
        ):
            return None
        return {
            "className": cls_name,
            "selector": sel,
            "typeEncoding": enc,
            "isClassMethod": is_cm,
            "action": pl[0],
            "valueType": pl[1],
            "value": pl[2],
            "argumentIndex": pl[3],
            "inferenceConfidence": confidence,
            "packEvidence": evidence,
            "sourceKind": source_kind,
        }

    matched_hint = None
    for h in (model.get("hintMethodsByClass") or {}).get(cls_name, []):
        if h.get("selector") == sel and bool(h.get("isClassMethod")) == bool(is_cm):
            matched_hint = h
            break

    if matched_hint:
        w = int(matched_hint.get("weight", 85))
        h_act = int(matched_hint.get("action", 1))
        h_vt = int(matched_hint.get("valueType", 0))
        h_val = matched_hint.get("value") if isinstance(matched_hint.get("value"), str) else None
        plan = adapt_hint_plan(h_act, h_vt, h_val, sel, ret, args, ins_elig, filt_elig)
        if not validate_plan(plan, cls_name, enc):
            plan = plan_for_strategy("safeByReturn", sel, ret, args, ins_elig, filt_elig, False)
            if not validate_plan(plan, cls_name, enc):
                return None
        conf = min(99, w + (3 if ctx_level == 2 else 0))
        evidence = f"{matched_hint.get('source') or '本 App 历史线索'} · 已核验当前类存在该 selector"
        conf, evidence = _apply_feedback(conf, evidence, feedback)
        kind = "hint"
    else:
        # 防倒计时冻结只约束泛化猜测；精确 bundleHints 是已验证线索，不在此拦截。
        countdown_word = _contains_any(sel_lower, ["countdown", "remain", "lefttime", "skiptime", "tick", "timerfire"])
        if countdown_word and ret == "v":
            is_end_action = _contains_any(sel_lower, ["skip", "end", "finish", "complete", "stop", "timeup"])
            if not is_end_action:
                return None
        best_score = 0
        best_strategy = None
        best_ev = None
        best_psig = 0
        best_pcls = None
        pats = sorted(model.get("patterns") or [], key=lambda p: (-int(p.get("score", 0)), str(p.get("id", ""))))
        for pat in pats:
            score, ev, psig, pcls = match_pattern(pat, sel_lower, sel_tokens, ret, args, ctx_level, is_uiview, model)
            if score <= 0:
                continue
            # setter 绝不能用 skipVoid（会被 show-ad-void 91 分抢走并 Skip 掉赋值）：交给 setBoolArgSafe 参数改写。
            if is_setter_selector(sel) and pat.get("strategy") == "skipVoid":
                continue
            if score > best_score:
                best_score = score
                best_strategy = pat.get("strategy")
                best_ev = ev
                best_psig = psig
                best_pcls = pcls

        if best_psig == 0 and 1 <= len(args) <= 2:
            # 扫描全部参数（≤2 个），取广告信号最强者：广告模型常作为第二参数传入
            ps, pc = 0, None
            for arg_t in args:
                s_val, c_val = _param_ad_signal(model, arg_t)
                if s_val > ps:
                    ps, pc = s_val, c_val
            if ps >= 1:
                plausible = (sel_lower.startswith(("set", "update", "bind", "render", "config", "fill", "load", "apply", "show"))
                             or len(args) == 1)
                if plausible and ret in ("v", "B", "c"):
                    sig_score = 92 if ps == 2 else 80
                    if sig_score > best_score:
                        best_score = sig_score
                        best_strategy = "skipVoid" if ret == "v" else "returnBoolNo"
                        best_ev = f"参数类型为已知广告类 {pc}，属广告数据注入点" if ps == 2 else f"参数类型含广告数据特征（{pc}），切断参数即阻断广告"
                        best_psig = ps
                        best_pcls = pc

        prior = (model.get("priorBySelector") or {}).get(sel)
        p_score = int(prior.get("score", 0)) if prior else 0
        p_support = int(prior.get("support", 0)) if prior else 0
        pa = int(prior.get("action", 1)) if prior else -1
        pvt = int(prior.get("valueType", 0)) if prior else 0
        pval = prior.get("value") if (prior and isinstance(prior.get("value"), str)) else None

        if best_score <= 0 or not best_strategy:
            # 分支 B1：强画像类内的实战先验直通（此前先验被绑死在模式命中之后，loadSession 无 ad token 永远无法触发）
            if (prior and p_support >= 2 and p_score >= 60 and pa in (ACT_RETURN, ACT_SKIP, ACT_FILTER_ITEMS)
                    and ctx_level == 2 and not is_uiview and not vc_like and not has_block
                    and not cls_name.startswith(("UI", "_UI", "NS", "WK", "FLEX"))):
                cand = adapt_hint_plan(pa, pvt, pval, sel, ret, args, ins_elig, filt_elig)
                if validate_plan(cand, cls_name, enc):
                    c_pd = min(88, 52 + (p_score * 34) // 100 + min(4, max(0, p_support - 2)) * 3)
                    ev_pd = (f"实战先验直通（资料支持度 {p_support}） · 强广告画像类因果门禁通过，"
                             "仅在广告关键类内生效，非广告业务类同名方法不推荐")
                    c_pd, ev_pd = _apply_feedback(c_pd, ev_pd, feedback)
                    if c_pd < min_general_conf:
                        return None
                    return make_sug(cand, c_pd, ev_pd, "priorDirect")

            # 分支 B2：信息流广告关键基类的源头会话/数据加载入口（如 CQAdBaseAd 的 loadSession）
            if _feed_source_class_gate(cls_name, ctx_level, is_uiview, vc_like) and _is_feed_source_selector(sel_tokens):
                if not has_block:
                    if ret == "@":
                        cand = plan_for_strategy("returnNilObject", sel, ret, args, ins_elig, filt_elig, False)
                    elif ret in ("B", "c"):
                        cand = plan_for_strategy("returnBoolNo", sel, ret, args, ins_elig, filt_elig, False)
                    else:
                        cand = plan_for_strategy("skipVoid", sel, ret, args, ins_elig, filt_elig, False)
                    if validate_plan(cand, cls_name, enc):
                        c_fs = (72 if ret in ("@", "B", "c") else 70) + (10 if ctx_level == 2 else 0) + (3 if (prior and p_score >= 60 and p_support >= 2) else 0)
                        c_fs = min(86, c_fs)
                        ev_fs = ("信息流源头推理 · 广告关键类/基类因果门禁通过 · 会话或数据加载源头（"
                                 "返回 nil/NO 或中断加载，普通业务类与带 block 回调方法不生效）")
                        c_fs, ev_fs = _apply_feedback(c_fs, ev_fs, feedback)
                        if c_fs < min_general_conf:
                            return None
                        return make_sug(cand, c_fs, ev_fs, "feedSource")
            return None

        plan = plan_for_strategy(best_strategy, sel, ret, args, ins_elig, filt_elig, True)
        if prior and p_support >= 2:
            same_dir = (plan[0] == pa) or (plan[0] == ACT_SKIP and pa == ACT_RETURN and ret == "@") or (best_strategy == "safeByReturn")
            if same_dir or pa == plan[0]:
                cand = adapt_hint_plan(pa, pvt, pval, sel, ret, args, ins_elig, filt_elig)
                if validate_plan(cand, cls_name, enc):
                    plan = cand

        if not validate_plan(plan, cls_name, enc):
            plan = plan_for_strategy("safeByReturn", sel, ret, args, ins_elig, filt_elig, False)
            if not validate_plan(plan, cls_name, enc):
                return None

        c = best_score * 0.78
        if ctx_level == 2:
            c += 14
        elif ctx_level == 1:
            c += 8
        if best_psig == 2:
            c += 10
        elif best_psig == 1:
            c += 4
        if p_score > 0:
            c += (p_score - 50) * 0.16
        c = min(97, max(0, round(c)))
        ev_parts = [best_ev or "扩展包方法模式命中"]
        if ctx_level == 2:
            ev_parts.append("类命中广告画像")
        if p_support >= 2:
            ev_parts.append(f"同类方法在资料中 {p_support} 次用于去广告")
        evidence = " · ".join(ev_parts)
        c, evidence = _apply_feedback(c, evidence, feedback)
        if c < min_general_conf:
            return None
        conf = c
        kind = "pattern"

    return make_sug(plan, conf, evidence, kind)


def eligibility(cls_name: str, ret: str, args: List[str], is_uiview: bool = False) -> Tuple[bool, bool]:
    """返回 (insertionEligible, filterEligible)。"""
    filt = (ret == "@" and len(args) <= 1 and (len(args) == 0 or arg_char(args[0]) == "@")) \
        and not is_uiview and not cls_name.startswith(("UI", "NS"))
    ins = False
    if ret in ("v", "B", "c") and 1 <= len(args) <= 2 and not cls_name.startswith(("UI", "NS", "WK")):
        has_obj = False
        all_white = True
        for at in args:
            ac = arg_char(at)
            if ac == "@":
                has_obj = True
            elif ac not in SCALAR_CHARS:
                all_white = False
        ins = has_obj and all_white
    return ins, filt
