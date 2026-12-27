#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""build_repo.py — 生成 Sileo / Zebra / Cydia 可直接刷新的扁平 APT 源。

由 tools/publish_repo.sh 调用（CI 每次成功构建后自动执行），也可以本地单独跑：

    python3 tools/build_repo.py --repo-dir /tmp/flexing-repo --add packages/xxx.deb \
        --repo-url https://small-white-rabbit.github.io/FLEX_FSI/

做的事：
  1. 把 --add 指定的 .deb 复制进 <repo-dir>/debs/；
  2. 扫描 debs/ 里全部 .deb，按 (Package, Architecture) 分组，只保留最新 --keep 个版本
     （旧版本文件直接删除，控制 gh-pages 分支体积）；
  3. 生成 Packages / Packages.gz / Packages.bz2 / Release（含 MD5/SHA1/SHA256）；
  4. 生成入口页 index.html 与 .nojekyll。

只依赖 Python 标准库：.deb 的 ar 容器与 control.tar 由本脚本自己解析，不要求
dpkg-deb（本地 Windows / macOS 都能跑）；解析失败时才回退到 dpkg-deb -f。
输出是确定性的（不写时间戳、gzip/bz2 mtime 归零），没有新包时重复执行不会产生 diff。
"""

from __future__ import annotations

import argparse
import bz2
import gzip
import hashlib
import html
import io
import os
import shutil
import subprocess
import sys
import tarfile
from collections import OrderedDict, defaultdict
from dataclasses import dataclass, field
from functools import cmp_to_key
from pathlib import Path
from typing import Dict, List, Tuple

DEBS_SUBDIR = "debs"
INDEX_FILES = ("Packages", "Packages.gz", "Packages.bz2")


# ─── .deb 解析（ar + control.tar，纯 Python） ────────────────────────────────


def _iter_ar_members(data: bytes):
    """遍历 ar 归档成员（.deb 就是 ar 容器）。"""
    if not data.startswith(b"!<arch>\n"):
        raise ValueError("not an ar archive")
    pos = 8
    while pos + 60 <= len(data):
        header = data[pos:pos + 60]
        if header[58:60] != b"`\n":
            raise ValueError("corrupt ar member header")
        name = header[0:16].decode("ascii", "replace").strip()
        # GNU ar 的长文件名：name 字段是 "//"，真正的名字在字符串表里；deb 用不到，忽略即可
        if name.endswith("/") and name not in ("/", "//"):
            name = name[:-1]
        size_text = header[48:58].decode("ascii", "replace").strip()
        if not size_text:
            break
        size = int(size_text)
        start = pos + 60
        end = start + size
        if end > len(data):
            raise ValueError("truncated ar member: %s" % name)
        yield name, data[start:end]
        pos = end + (size % 2)


def extract_control_text(deb_path: Path) -> str:
    """从 .deb 中取出 control 文件原文。"""
    data = deb_path.read_bytes()
    for name, payload in _iter_ar_members(data):
        if not name.startswith("control.tar"):
            continue
        mode = "r:*"
        if name.endswith(".zst"):
            # Python 3.14 之前的 tarfile 不支持 zstd；交给调用方回退 dpkg-deb
            raise ValueError("control.tar.zst requires dpkg-deb fallback")
        with tarfile.open(fileobj=io.BytesIO(payload), mode=mode) as tar:
            for member in tar.getmembers():
                base = member.name.lstrip("./")
                if base == "control" and member.isfile():
                    fh = tar.extractfile(member)
                    if fh is None:
                        continue
                    return fh.read().decode("utf-8", "replace")
    raise ValueError("control file not found in %s" % deb_path.name)


def parse_control_fields(text: str) -> List[Tuple[str, str]]:
    """解析 deb822 控制段，保留字段顺序与续行（Description 多行）。"""
    fields: List[Tuple[str, str]] = []
    for raw in text.replace("\r\n", "\n").replace("\r", "\n").split("\n"):
        if not raw.strip():
            continue
        if raw[0] in " \t" and fields:
            key, value = fields[-1]
            fields[-1] = (key, value + "\n" + raw)
            continue
        if ":" not in raw:
            continue
        key, value = raw.split(":", 1)
        fields.append((key.strip(), value.strip()))
    return fields


def read_control_fields(deb_path: Path) -> List[Tuple[str, str]]:
    try:
        return parse_control_fields(extract_control_text(deb_path))
    except Exception as first_error:  # noqa: BLE001 - 回退 dpkg-deb
        dpkg_deb = shutil.which("dpkg-deb")
        if not dpkg_deb:
            raise SystemExit("[repo] cannot parse %s: %s (dpkg-deb not found)" % (deb_path, first_error))
        out = subprocess.run(
            [dpkg_deb, "-f", str(deb_path)],
            check=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        ).stdout.decode("utf-8", "replace")
        return parse_control_fields(out)


# ─── dpkg 版本比较 ───────────────────────────────────────────────────────────


def _order(ch: str) -> int:
    if not ch:
        return 0
    if ch.isdigit():
        return 0
    if ("a" <= ch <= "z") or ("A" <= ch <= "Z"):
        return ord(ch)
    if ch == "~":
        return -1
    return ord(ch) + 256


def _verrevcmp(a: str, b: str) -> int:
    i = j = 0
    la, lb = len(a), len(b)
    while i < la or j < lb:
        first_diff = 0
        while (i < la and not a[i].isdigit()) or (j < lb and not b[j].isdigit()):
            ac = _order(a[i]) if i < la else 0
            bc = _order(b[j]) if j < lb else 0
            if ac != bc:
                return ac - bc
            i += 1
            j += 1
        while i < la and a[i] == "0":
            i += 1
        while j < lb and b[j] == "0":
            j += 1
        while i < la and a[i].isdigit() and j < lb and b[j].isdigit():
            if not first_diff:
                first_diff = ord(a[i]) - ord(b[j])
            i += 1
            j += 1
        if i < la and a[i].isdigit():
            return 1
        if j < lb and b[j].isdigit():
            return -1
        if first_diff:
            return first_diff
    return 0


def _split_version(version: str) -> Tuple[int, str, str]:
    epoch = 0
    rest = version
    if ":" in rest:
        head, rest = rest.split(":", 1)
        try:
            epoch = int(head)
        except ValueError:
            epoch = 0
    if "-" in rest:
        upstream, revision = rest.rsplit("-", 1)
    else:
        upstream, revision = rest, ""
    return epoch, upstream, revision


def version_compare(a: str, b: str) -> int:
    """dpkg 版本比较：a>b 返回 >0，a<b 返回 <0。"""
    ea, ua, ra = _split_version(a)
    eb, ub, rb = _split_version(b)
    if ea != eb:
        return -1 if ea < eb else 1
    rc = _verrevcmp(ua, ub)
    if rc:
        return rc
    return _verrevcmp(ra, rb)


# ─── 数据模型 ────────────────────────────────────────────────────────────────


@dataclass
class DebEntry:
    path: Path
    fields: List[Tuple[str, str]] = field(repr=False)
    package: str
    version: str
    arch: str
    size: int = 0
    hashes: Dict[str, str] = field(default_factory=dict, repr=False)

    @property
    def field_map(self) -> Dict[str, str]:
        return {k.lower(): v for k, v in self.fields}

    @property
    def display_name(self) -> str:
        m = self.field_map
        return m.get("name") or m.get("package", self.package)

    @property
    def description(self) -> str:
        return self.field_map.get("description", "")


def load_entry(deb_path: Path) -> DebEntry:
    fields = read_control_fields(deb_path)
    mapping = {k.lower(): v for k, v in fields}
    package = mapping.get("package")
    version = mapping.get("version")
    arch = mapping.get("architecture")
    if not package or not version or not arch:
        raise SystemExit(
            "[repo] %s is missing Package/Version/Architecture in control" % deb_path.name
        )
    return DebEntry(path=deb_path, fields=fields, package=package, version=version, arch=arch)


def compute_hashes(path: Path) -> Tuple[int, Dict[str, str]]:
    md5 = hashlib.md5()
    sha1 = hashlib.sha1()
    sha256 = hashlib.sha256()
    sha512 = hashlib.sha512()
    size = 0
    with path.open("rb") as fh:
        while True:
            chunk = fh.read(1024 * 1024)
            if not chunk:
                break
            size += len(chunk)
            md5.update(chunk)
            sha1.update(chunk)
            sha256.update(chunk)
            sha512.update(chunk)
    return size, {
        "md5": md5.hexdigest(),
        "sha1": sha1.hexdigest(),
        "sha256": sha256.hexdigest(),
        "sha512": sha512.hexdigest(),
    }


# ─── 索引生成 ────────────────────────────────────────────────────────────────


def format_stanza(entry: DebEntry, rel_path: str) -> str:
    lines: List[str] = []
    skip = {"filename", "size", "md5sum", "sha1", "sha256", "sha512"}
    for key, value in entry.fields:
        if key.lower() in skip:
            continue
        lines.append("%s: %s" % (key, value))
    lines.append("Filename: %s" % rel_path)
    lines.append("Size: %d" % entry.size)
    lines.append("MD5sum: %s" % entry.hashes["md5"])
    lines.append("SHA1: %s" % entry.hashes["sha1"])
    lines.append("SHA256: %s" % entry.hashes["sha256"])
    lines.append("SHA512: %s" % entry.hashes["sha512"])
    return "\n".join(lines)


def build_release(
    repo_dir: Path,
    archs: List[str],
    origin: str,
    label: str,
    suite: str,
    codename: str,
    description: str,
) -> str:
    lines = [
        "Origin: %s" % origin,
        "Label: %s" % label,
        "Suite: %s" % suite,
        "Version: 1.0",
        "Codename: %s" % codename,
        "Architectures: %s" % " ".join(archs),
        "Components: main",
        "Description: %s" % description,
    ]
    for algorithm, header in (("md5", "MD5Sum"), ("sha1", "SHA1"), ("sha256", "SHA256")):
        lines.append("%s:" % header)
        for name in INDEX_FILES:
            data = (repo_dir / name).read_bytes()
            digest = hashlib.new(algorithm, data).hexdigest()
            lines.append(" %s %d %s" % (digest, len(data), name))
    return "\n".join(lines) + "\n"


INDEX_HTML_TEMPLATE = """<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>{title}</title>
<style>
:root {{
  color-scheme: light dark;
  --bg: #f4f5f8; --card: #ffffff; --text: #17191f; --muted: #5f6672;
  --line: #e2e5ea; --accent: #2f6fed; --accent-ink: #ffffff; --code-bg: #eef1f5;
  --ok: #1a7f37;
}}
@media (prefers-color-scheme: dark) {{
  :root {{
    --bg: #0f1115; --card: #171a21; --text: #e8eaee; --muted: #9aa2ae;
    --line: #272c36; --accent: #5b8cff; --accent-ink: #0b1020; --code-bg: #1e232c;
    --ok: #4cc46a;
  }}
}}
* {{ box-sizing: border-box; }}
body {{
  margin: 0; background: var(--bg); color: var(--text);
  font: 15px/1.65 -apple-system, BlinkMacSystemFont, "Segoe UI", "PingFang SC",
        "Hiragino Sans GB", "Microsoft YaHei", sans-serif;
  -webkit-text-size-adjust: 100%;
}}
main {{ max-width: 720px; margin: 0 auto; padding: 36px 18px 56px; }}
header {{ margin-bottom: 20px; }}
h1 {{ margin: 0 0 6px; font-size: 28px; letter-spacing: -0.01em; }}
header p {{ margin: 0; color: var(--muted); }}
.card {{
  background: var(--card); border: 1px solid var(--line); border-radius: 14px;
  padding: 18px 18px 16px; margin-bottom: 16px;
}}
.card h2 {{ margin: 0 0 12px; font-size: 15px; color: var(--muted); font-weight: 600; }}
.url-row {{ display: flex; gap: 8px; align-items: stretch; }}
.url-row code {{
  flex: 1 1 auto; min-width: 0; background: var(--code-bg); border-radius: 10px;
  padding: 11px 12px; font: 13px/1.4 ui-monospace, SFMono-Regular, Menlo, Consolas, monospace;
  overflow-x: auto; white-space: nowrap; display: flex; align-items: center;
}}
button.copy {{
  flex: 0 0 auto; border: 0; border-radius: 10px; padding: 0 16px; cursor: pointer;
  background: var(--accent); color: var(--accent-ink); font-size: 14px; font-weight: 600;
}}
button.copy.ok {{ background: var(--ok); color: #fff; }}
.buttons {{ display: flex; flex-wrap: wrap; gap: 8px; margin-top: 12px; }}
a.btn {{
  display: inline-block; text-decoration: none; border-radius: 10px; padding: 9px 14px;
  font-size: 14px; font-weight: 600; border: 1px solid var(--line); color: var(--text);
}}
a.btn.primary {{ background: var(--accent); border-color: var(--accent); color: var(--accent-ink); }}
.hint {{ margin: 12px 0 0; color: var(--muted); font-size: 13.5px; }}
.pkg + .pkg {{ border-top: 1px solid var(--line); margin-top: 14px; padding-top: 14px; }}
.pkg-head {{ display: flex; flex-wrap: wrap; align-items: baseline; gap: 8px; }}
.pkg-head h3 {{ margin: 0; font-size: 17px; }}
.ver {{ font-weight: 600; color: var(--accent); }}
.meta {{ margin-top: 4px; color: var(--muted); font-size: 13px; display: flex; flex-wrap: wrap; gap: 6px; align-items: center; }}
.tag {{
  border: 1px solid var(--line); border-radius: 999px; padding: 1px 8px;
  font-size: 12px; color: var(--muted);
}}
.pkg p.desc {{ margin: 8px 0 10px; color: var(--text); }}
.files {{ display: flex; flex-direction: column; gap: 4px; font-size: 13px; }}
.files a {{ color: var(--accent); text-decoration: none; word-break: break-all; }}
.files span.size {{ color: var(--muted); margin-left: 6px; }}
ul.notes {{ margin: 0; padding-left: 20px; color: var(--muted); }}
ul.notes li + li {{ margin-top: 4px; }}
code {{ background: var(--code-bg); border-radius: 5px; padding: 1px 5px; font-size: 0.92em; }}
footer {{ color: var(--muted); font-size: 13px; text-align: center; margin-top: 22px; }}
footer a {{ color: var(--accent); text-decoration: none; }}
</style>
</head>
<body>
<main>
  <header>
    <h1>{title}</h1>
    <p>{subtitle}</p>
  </header>

  <section class="card">
    <h2>源地址</h2>
    <div class="url-row">
      <code id="repo-url">{repo_url}</code>
      <button class="copy" id="copy" type="button">复制</button>
    </div>
    <div class="buttons">
      <a class="btn primary" href="{sileo_link}">在 Sileo 中添加</a>
      <a class="btn" href="{zebra_link}">在 Zebra 中添加</a>
    </div>
    <p class="hint">手动添加：Sileo →「源」→ 右上角 + → 粘贴源地址；Zebra →「源」→ + → 输入源地址。之后在源里刷新，点「更新 / 升级」即可直接安装新版本，无需再用浏览器下载 deb。</p>
  </section>

  <section class="card">
    <h2>包</h2>
{packages_html}
  </section>

{subsources_html}
  <section class="card">
    <h2>说明</h2>
    <ul class="notes">
      <li>本页与 Packages / Release 索引由 GitHub Actions 在每次构建成功后自动重建，刷新源即可拿到新版本。</li>
      <li>roothide 设备安装 <code>iphoneos-arm64e</code> 包，rootless 设备安装 <code>iphoneos-arm64</code> 包，rootful 设备安装 <code>iphoneos-arm</code> 包，源会按设备架构自动匹配。</li>
      <li>安装或更新后请 respring；首次使用请打开桌面上的「FLEXing」App，按首页引导添加需要加载 FLEX 的应用。</li>
    </ul>
  </section>

  <footer>{footer_html}</footer>
</main>
<script>
(function () {{
  var btn = document.getElementById("copy");
  var code = document.getElementById("repo-url");
  if (!btn || !code) return;
  function flash(ok) {{
    var old = btn.getAttribute("data-label") || btn.textContent;
    btn.setAttribute("data-label", old);
    btn.textContent = ok ? "已复制" : "复制失败";
    btn.classList.toggle("ok", ok);
    setTimeout(function () {{
      btn.textContent = old;
      btn.classList.remove("ok");
    }}, 1600);
  }}
  function fallbackCopy(text) {{
    var ta = document.createElement("textarea");
    ta.value = text;
    ta.setAttribute("readonly", "");
    ta.style.position = "fixed";
    ta.style.opacity = "0";
    document.body.appendChild(ta);
    ta.select();
    var ok = false;
    try {{ ok = document.execCommand("copy"); }} catch (e) {{}}
    document.body.removeChild(ta);
    return ok;
  }}
  btn.addEventListener("click", function () {{
    var text = code.textContent.replace(/\\s+$/g, "");
    if (navigator.clipboard && navigator.clipboard.writeText) {{
      navigator.clipboard.writeText(text).then(function () {{ flash(true); }}, function () {{ flash(fallbackCopy(text)); }});
    }} else {{
      flash(fallbackCopy(text));
    }}
  }});
}})();
</script>
</body>
</html>
"""


def _human_size(num: int) -> str:
    value = float(num)
    for unit in ("B", "KB", "MB", "GB"):
        if value < 1024 or unit == "GB":
            if unit == "B":
                return "%d B" % int(value)
            return "%.1f %s" % (value, unit)
        value /= 1024.0
    return "%d B" % num


def detect_sub_repos(repo_dir: Path) -> List[Tuple[str, str]]:
    """发现同一站点下独立维护的子源（含 Packages + Release 的子目录），返回 (目录名, Label)。"""
    found: List[Tuple[str, str]] = []
    for child in sorted(repo_dir.iterdir()):
        if not child.is_dir() or child.name.startswith(".") or child.name == DEBS_SUBDIR:
            continue
        if not ((child / "Packages").is_file() and (child / "Release").is_file()):
            continue
        label = child.name
        try:
            for line in (child / "Release").read_text(encoding="utf-8", errors="replace").splitlines():
                if line.startswith("Label:"):
                    label = line.split(":", 1)[1].strip() or child.name
                    break
        except OSError:
            pass
        found.append((child.name, label))
    return found


def render_index(
    entries: List[DebEntry],
    repo_url: str,
    source_url: str,
    title: str,
    subtitle: str,
    subsources: List[Tuple[str, str]] = None,
) -> str:
    by_pkg: "OrderedDict[str, List[DebEntry]]" = OrderedDict()
    for entry in sorted(entries, key=lambda e: e.package):
        by_pkg.setdefault(entry.package, []).append(entry)

    blocks: List[str] = []
    for package, items in by_pkg.items():
        latest = items[0]
        for candidate in items[1:]:
            if version_compare(candidate.version, latest.version) > 0:
                latest = candidate
        archs = []
        for item in items:
            if item.arch not in archs:
                archs.append(item.arch)
        arch_html = " ".join('<span class="tag">%s</span>' % html.escape(a) for a in archs)
        desc_first_line = latest.description.split("\n")[0] if latest.description else ""
        desc_html = html.escape(desc_first_line)
        def _file_cmp(a: DebEntry, b: DebEntry) -> int:
            if a.arch != b.arch:
                return -1 if a.arch < b.arch else 1
            rc = version_compare(b.version, a.version)
            if rc:
                return rc
            if a.path.name == b.path.name:
                return 0
            return -1 if a.path.name < b.path.name else 1

        file_links = []
        for item in sorted(items, key=cmp_to_key(_file_cmp)):
            rel = "%s/%s" % (DEBS_SUBDIR, item.path.name)
            file_links.append(
                '      <div><a href="%s">%s</a><span class="size">%s</span></div>'
                % (html.escape(rel), html.escape(item.path.name), _human_size(item.size))
            )
        blocks.append(
            """    <article class="pkg">
      <div class="pkg-head">
        <h3>{name}</h3>
        <span class="ver">v{version}</span>
      </div>
      <div class="meta"><code>{package}</code>{archs}</div>
      <p class="desc">{desc}</p>
      <div class="files">
{files}
      </div>
    </article>""".format(
                name=html.escape(latest.display_name),
                version=html.escape(latest.version),
                package=html.escape(package),
                archs=(" " + arch_html) if arch_html else "",
                desc=desc_html,
                files="\n".join(file_links),
            )
        )

    if not blocks:
        blocks.append('    <p class="hint">暂无包。</p>')

    subsources_html = ""
    if subsources:
        sub_links = []
        sub_urls = []
        for sub_name, sub_label in subsources:
            sub_links.append(
                '      <a class="btn" href="%s/">%s</a>'
                % (html.escape(sub_name, quote=True), html.escape(sub_label))
            )
            sub_urls.append(
                "      <div><code>%s%s/</code></div>"
                % (html.escape(repo_url), html.escape(sub_name))
            )
        subsources_html = (
            '  <section class="card">\n'
            '    <h2>其他源</h2>\n'
            '    <p class="hint">同一站点下还有独立维护的其他源，在 Sileo / Zebra 里单独添加：</p>\n'
            '    <div class="buttons">\n'
            + "\n".join(sub_links)
            + "\n    </div>\n"
            '    <div class="files" style="margin-top:10px">\n'
            + "\n".join(sub_urls)
            + "\n    </div>\n"
            "  </section>\n"
        )

    escaped_url = html.escape(repo_url, quote=True)
    sileo_link = "sileo://source/%s" % escaped_url
    zebra_link = "zbra://sources/add/%s" % escaped_url
    if source_url:
        footer_html = '自动生成 · <a href="%s">源码与 Releases</a>' % html.escape(source_url, quote=True)
    else:
        footer_html = "自动生成"

    return INDEX_HTML_TEMPLATE.format(
        title=html.escape(title),
        subtitle=html.escape(subtitle),
        repo_url=html.escape(repo_url),
        sileo_link=sileo_link,
        zebra_link=zebra_link,
        packages_html="\n".join(blocks),
        subsources_html=subsources_html,
        footer_html=footer_html,
    )


# ─── 主流程 ──────────────────────────────────────────────────────────────────


def sync_repo(args: argparse.Namespace) -> Tuple[List[DebEntry], List[str], int]:
    repo_dir = Path(args.repo_dir).resolve()
    repo_dir.mkdir(parents=True, exist_ok=True)
    debs_dir = repo_dir / DEBS_SUBDIR
    debs_dir.mkdir(parents=True, exist_ok=True)

    for raw in args.add:
        src = Path(raw).resolve()
        if not src.is_file():
            raise SystemExit("[repo] deb not found: %s" % raw)
        if src.suffix != ".deb":
            raise SystemExit("[repo] not a .deb: %s" % raw)
        dst = debs_dir / src.name
        if dst.exists() and dst.resolve() == src:
            continue
        tmp = debs_dir / (".%s.tmp" % src.name)
        shutil.copyfile(src, tmp)
        os.replace(tmp, dst)

    entries: List[DebEntry] = []
    for deb in sorted(debs_dir.glob("*.deb")):
        if deb.name.startswith("."):
            continue
        entry = load_entry(deb)
        entry.size, entry.hashes = compute_hashes(deb)
        entries.append(entry)

    if not entries:
        raise SystemExit("[repo] no .deb found in %s" % debs_dir)

    keep = int(args.keep)
    if keep < 0:
        raise SystemExit("[repo] --keep must be >= 0 (0 keeps every version)")
    groups: Dict[Tuple[str, str], List[DebEntry]] = defaultdict(list)
    for entry in entries:
        groups[(entry.package, entry.arch)].append(entry)

    kept: List[DebEntry] = []
    removed: List[str] = []
    for key in sorted(groups):
        group = groups[key]

        def _cmp(a: DebEntry, b: DebEntry) -> int:
            rc = version_compare(b.version, a.version)  # 版本高的排前面
            if rc:
                return rc
            # 同版本按文件名倒序，保证结果稳定
            if a.path.name == b.path.name:
                return 0
            return -1 if a.path.name > b.path.name else 1

        group.sort(key=cmp_to_key(_cmp))
        if keep > 0:
            kept.extend(group[:keep])
            stale_group = group[keep:]
        else:
            kept.extend(group)
            stale_group = []
        for stale in stale_group:
            try:
                stale.path.unlink()
            except OSError:
                pass
            removed.append(stale.path.name)

    kept.sort(key=lambda e: (e.package, e.arch, e.path.name))

    stanzas = [
        format_stanza(entry, "%s/%s" % (DEBS_SUBDIR, entry.path.name))
        for entry in kept
    ]
    packages_bytes = ("\n\n".join(stanzas) + "\n\n").encode("utf-8")
    (repo_dir / "Packages").write_bytes(packages_bytes)
    (repo_dir / "Packages.gz").write_bytes(gzip.compress(packages_bytes, 9, mtime=0))
    (repo_dir / "Packages.bz2").write_bytes(bz2.compress(packages_bytes, 9))

    archs = sorted({entry.arch for entry in kept})
    release = build_release(
        repo_dir,
        archs=archs,
        origin=args.origin,
        label=args.label,
        suite=args.suite,
        codename=args.codename,
        description=args.description,
    )
    (repo_dir / "Release").write_text(release, encoding="utf-8", newline="\n")

    (repo_dir / ".nojekyll").write_text("", encoding="utf-8")

    repo_url = args.repo_url.strip()
    if repo_url and not repo_url.endswith("/"):
        repo_url += "/"
    subsources = detect_sub_repos(repo_dir)
    index_html = render_index(
        kept,
        repo_url=repo_url,
        source_url=args.source_url.strip(),
        title=args.page_title,
        subtitle=args.page_subtitle,
        subsources=subsources,
    )
    (repo_dir / "index.html").write_text(index_html, encoding="utf-8", newline="\n")

    return kept, removed, keep


def main(argv: List[str] = None) -> int:
    parser = argparse.ArgumentParser(description="Build a flat Sileo/Zebra APT repository")
    parser.add_argument("--repo-dir", required=True, help="repo root (gh-pages checkout)")
    parser.add_argument("--add", action="append", default=[], help=".deb to publish (repeatable)")
    parser.add_argument("--keep", type=int, default=2, help="versions kept per (package, arch)")
    parser.add_argument("--repo-url", default="", help="public repo URL shown on index.html")
    parser.add_argument("--source-url", default="", help="GitHub source URL for the footer link")
    parser.add_argument("--origin", default="FlexPatch")
    parser.add_argument("--label", default="FlexPatch")
    parser.add_argument("--suite", default="stable")
    parser.add_argument("--codename", default="ios")
    parser.add_argument(
        "--description",
        default="FlexPatch (FLEX 4 Beta): FLEX4 UI explorer + Flex3-style method hooks + ad blocking (roothide / rootless / rootful)",
    )
    parser.add_argument("--page-title", default="FlexPatch 越狱源")
    parser.add_argument(
        "--page-subtitle",
        default="FLEX4 UI 探查 × Flex3 式方法 Hook × 去广告 · iOS 15+ · roothide / rootless / rootful",
    )
    args = parser.parse_args(argv)

    kept, removed, keep = sync_repo(args)
    keep_text = "all" if keep == 0 else str(keep)
    print("[repo] kept %d package file(s) (keep=%s per package/arch), pruned %d old file(s)"
          % (len(kept), keep_text, len(removed)))
    for entry in kept:
        print("  - %s %s %s (%s)" % (entry.package, entry.version, entry.arch, entry.path.name))
    for name in removed:
        print("  x removed old: %s" % name)
    return 0


if __name__ == "__main__":
    sys.exit(main())
