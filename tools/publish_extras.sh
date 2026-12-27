#!/usr/bin/env bash
# publish_extras.sh — 把本地 extras/ 文件夹里搜集到的 .deb 镜像发布到 gh-pages 的 extras/ 子源。
#
# 用法:
#   tools/publish_extras.sh [--dir <本地文件夹>] [--subdir <子源目录>] [--allow-empty] [--no-push]
#
# 默认本地文件夹: <repo>/extras（已 gitignore，deb 不进 main 分支）
# 默认子源目录:   extras
# 源地址:         https://<owner>.github.io/<repo>/extras/
#
# 行为：
#   · 递归收集 <本地文件夹> 下所有 .deb（忽略隐藏文件），镜像到 gh-pages 的 <子源目录>/debs/：
#     文件夹里有什么源里就有什么，删掉本地文件再跑一次即从源下架；
#   · 保留每个插件的全部版本（--keep 0），方便在 Sileo / Zebra 里降级；
#   · 推送令牌取 REPO_PUSH_TOKEN，未设置时尝试 `gh auth token`（本机已登录 gh 即可）。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC_DIR="$ROOT/extras"
SUBDIR="extras"
ALLOW_EMPTY=0
NO_PUSH=0

usage() { sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; }

while [ $# -gt 0 ]; do
  case "$1" in
    --dir) shift; SRC_DIR="${1:-}" ;;
    --subdir) shift; SUBDIR="${1:-}" ;;
    --allow-empty) ALLOW_EMPTY=1 ;;
    --no-push) NO_PUSH=1 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "[extras] unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done

if [ -z "$SRC_DIR" ] || [ ! -d "$SRC_DIR" ]; then
  echo "[extras] folder not found: ${SRC_DIR:-<empty>}" >&2
  echo "[extras] create it and drop the .deb files you collected inside, then re-run" >&2
  exit 2
fi
SRC_DIR="$(cd "$SRC_DIR" && pwd)"

debs=()
# find 结果按路径排序；排除隐藏文件 / 隐藏目录（如 .DS_Store 所在目录）
while IFS= read -r line; do
  if [ -n "$line" ]; then
    debs+=("$line")
  fi
done < <(find "$SRC_DIR" -type f -name '*.deb' ! -name '.*' ! -path '*/.*' | LC_ALL=C sort)

# 不同子目录里同名 deb 在镜像到 debs/ 时会互相覆盖，提前报错
if [ "${#debs[@]}" -gt 1 ]; then
  bases="$(for d in "${debs[@]}"; do basename "$d"; done | LC_ALL=C sort)"
  dups="$(printf '%s\n' "$bases" | uniq -d)"
  if [ -n "$dups" ]; then
    echo "[extras] duplicate deb filename(s) under ${SRC_DIR}; rename one of each pair:" >&2
    printf '  %s\n' "$dups" >&2
    exit 2
  fi
fi

if [ "${#debs[@]}" -eq 0 ] && [ "$ALLOW_EMPTY" -eq 0 ]; then
  echo "[extras] no .deb found under ${SRC_DIR}" >&2
  echo "[extras] drop .deb files into it and re-run; pass --allow-empty to remove the extras sub-source entirely" >&2
  exit 2
fi

if [ -z "${REPO_PUSH_TOKEN:-}" ] && command -v gh >/dev/null 2>&1; then
  REPO_PUSH_TOKEN="$(gh auth token 2>/dev/null || true)"
fi
export REPO_PUSH_TOKEN="${REPO_PUSH_TOKEN:-}"

export REPO_KEEP=0
export REPO_PAGE_TITLE="${REPO_PAGE_TITLE:-FlexPatch 额外插件源}"
export REPO_PAGE_SUBTITLE="${REPO_PAGE_SUBTITLE:-个人搜集的插件 · 由本地 extras/ 文件夹镜像发布}"
if [ -z "${REPO_COMMIT_MESSAGE:-}" ]; then
  if [ "${#debs[@]}" -eq 0 ]; then
    REPO_COMMIT_MESSAGE="Sync ${SUBDIR}: empty mirror (remove sub-source)"
  elif [ "${#debs[@]}" -le 5 ]; then
    names=""
    for d in "${debs[@]}"; do
      names="${names:+$names, }$(basename "$d")"
    done
    REPO_COMMIT_MESSAGE="Sync ${SUBDIR}: ${names}"
  else
    REPO_COMMIT_MESSAGE="Sync ${SUBDIR}: ${#debs[@]} deb(s)"
  fi
fi
export REPO_COMMIT_MESSAGE

args=(--subdir "$SUBDIR" --mirror "$SRC_DIR")
if [ "$ALLOW_EMPTY" -eq 1 ]; then
  args+=(--allow-empty)
fi
if [ "$NO_PUSH" -eq 1 ]; then
  args+=(--no-push)
fi
if [ "${#debs[@]}" -gt 0 ]; then
  for d in "${debs[@]}"; do
    args+=("$d")
  done
fi

echo "[extras] mirroring ${#debs[@]} deb(s) from ${SRC_DIR} -> ${SUBDIR}/"
bash "$ROOT/tools/publish_repo.sh" "${args[@]}"

# 顺带刷新主源入口页的「其他源」卡片（失败不影响 extras 发布；CI 下次构建也会刷新）
if [ "$NO_PUSH" -eq 0 ]; then
  if env -u REPO_KEEP -u REPO_PAGE_TITLE -u REPO_PAGE_SUBTITLE -u REPO_COMMIT_MESSAGE \
      bash "$ROOT/tools/publish_repo.sh" --refresh >/dev/null 2>&1; then
    echo "[extras] main source index refreshed"
  else
    echo "[extras] note: main source index refresh failed; CI will refresh it on the next build" >&2
  fi
fi
