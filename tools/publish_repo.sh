#!/usr/bin/env bash
# publish_repo.sh — 把构建好的 .deb 发布到 gh-pages 分支，作为 Sileo / Zebra 越狱源。
#
# 用法:
#   tools/publish_repo.sh [--no-push] [--branch <分支>] [--keep <N>] <deb> [<deb> ...]
#
# 环境变量:
#   REPO_BRANCH         发布分支，默认 gh-pages
#   REPO_KEEP           每个 (Package, Architecture) 保留的最新版本数，默认 2
#   REPO_PUSH_TOKEN     CI 里的 github.token；本地留空则用 origin URL / git 凭据
#   REPO_REPOSITORY     owner/repo；默认 GITHUB_REPOSITORY，其次从 origin 解析
#   REPO_PAGE_URL       源地址（写进入口页）；默认由 REPO_REPOSITORY 推导为 GitHub Pages
#   REPO_COMMIT_MESSAGE 自定义提交信息
#
# 流程：在临时目录里 fetch 发布分支 → 用 tools/build_repo.py 合并新 deb、重建
# Packages / Release / index.html → commit → push；push 被并发发布顶掉时自动
# 重新 fetch 后重试（最多 4 次）。没有变化时不产生空提交。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

BRANCH="${REPO_BRANCH:-gh-pages}"
KEEP="${REPO_KEEP:-2}"
PUSH=1
DEBS=()

usage() {
  sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
  case "$1" in
    --no-push) PUSH=0 ;;
    --branch) shift; BRANCH="${1:-}" ;;
    --keep) shift; KEEP="${1:-}" ;;
    -h|--help) usage; exit 0 ;;
    --) shift; while [ $# -gt 0 ]; do DEBS+=("$1"); shift; done ;;
    -*) echo "[repo] unknown option: $1" >&2; exit 2 ;;
    *) DEBS+=("$1") ;;
  esac
  shift
done

if [ "${#DEBS[@]}" -eq 0 ]; then
  echo "[repo] usage: $0 [--no-push] [--branch B] [--keep N] <deb> [<deb> ...]" >&2
  exit 2
fi

# ─── 解析仓库与地址 ──────────────────────────────────────────────────────────
origin_url="$(git -C "$ROOT" remote get-url origin 2>/dev/null || true)"
repo_slug="${REPO_REPOSITORY:-${GITHUB_REPOSITORY:-}}"
if [ -z "$repo_slug" ] && [ -n "$origin_url" ]; then
  repo_slug="$(printf '%s' "$origin_url" | sed -E 's#^.*github\.com[:/]##; s#\.git$##; s#/$##')"
  case "$repo_slug" in
    */*/*) repo_slug="" ;;
    */*) ;;
    *) repo_slug="" ;;
  esac
fi

if [ -n "${REPO_PUSH_TOKEN:-}" ]; then
  if [ -z "$repo_slug" ]; then
    echo "[repo] REPO_PUSH_TOKEN is set but owner/repo cannot be resolved (set REPO_REPOSITORY)" >&2
    exit 2
  fi
  push_url="https://x-access-token:${REPO_PUSH_TOKEN}@github.com/${repo_slug}.git"
elif [ -n "$repo_slug" ]; then
  push_url="https://github.com/${repo_slug}.git"
else
  push_url="$origin_url"
fi

page_url="${REPO_PAGE_URL:-}"
if [ -z "$page_url" ] && [ -n "$repo_slug" ]; then
  owner="${repo_slug%%/*}"
  name="${repo_slug#*/}"
  if [ "$name" = "${owner}.github.io" ]; then
    page_url="https://${owner}.github.io/"
  else
    page_url="https://${owner}.github.io/${name}/"
  fi
fi
if [ -n "$page_url" ]; then
  page_url="${page_url%/}/"
fi
source_url=""
if [ -n "$repo_slug" ]; then
  source_url="https://github.com/${repo_slug}"
fi

PYTHON_BIN="${PYTHON_BIN:-python3}"
if ! command -v "$PYTHON_BIN" >/dev/null 2>&1; then
  PYTHON_BIN=python
fi

# ─── 校验输入 ────────────────────────────────────────────────────────────────
abs_debs=()
deb_names=""
for raw in "${DEBS[@]}"; do
  if [ ! -f "$raw" ]; then
    echo "[repo] deb not found: $raw" >&2
    exit 2
  fi
  case "$raw" in
    *.deb) ;;
    *) echo "[repo] not a .deb: $raw" >&2; exit 2 ;;
  esac
  dir="$(cd "$(dirname "$raw")" && pwd)"
  abs_debs+=("$dir/$(basename "$raw")")
  deb_names="${deb_names:+$deb_names, }$(basename "$raw")"
done

commit_msg="${REPO_COMMIT_MESSAGE:-Publish ${deb_names}}"

# ─── 临时工作区 ──────────────────────────────────────────────────────────────
work="$(mktemp -d "${TMPDIR:-/tmp}/flexing-repo.XXXXXX")"
cleanup() {
  if [ -n "${work:-}" ] && [ -d "$work" ]; then
    rm -rf "$work" 2>/dev/null || true
  fi
}
trap cleanup EXIT

git -C "$work" init -q
git -C "$work" config user.name "FLEXing Repo Bot"
git -C "$work" config user.email "41898282+github-actions[bot]@users.noreply.github.com"
git -C "$work" config commit.gpgsign false
# 发布分支里的 Packages / Release / index.html 必须是 LF 且逐字节等于生成结果；
# Windows 本机 core.autocrlf=true 会把工作区转成 CRLF 并触发换行警告。
git -C "$work" config core.autocrlf false
git -C "$work" config core.safecrlf false
export GIT_TERMINAL_PROMPT=0

fetch_branch() {
  git -C "$work" fetch -q "$push_url" "refs/heads/${BRANCH}:refs/remotes/origin/${BRANCH}" 2>/dev/null
}

sync_worktree() {
  if fetch_branch; then
    git -C "$work" checkout -q -B "$BRANCH" "refs/remotes/origin/${BRANCH}"
    git -C "$work" reset -q --hard "refs/remotes/origin/${BRANCH}"
    git -C "$work" clean -q -fdx
  else
    # 远端还没有发布分支：在空仓库里建孤儿分支（首次发布会自动创建）
    git -C "$work" checkout -q -B "$BRANCH" 2>/dev/null || git -C "$work" symbolic-ref HEAD "refs/heads/${BRANCH}"
    git -C "$work" clean -q -fdx
  fi
}

build_args=()
for deb in "${abs_debs[@]}"; do
  build_args+=(--add "$deb")
done
if [ -n "$page_url" ]; then
  build_args+=(--repo-url "$page_url")
fi
if [ -n "$source_url" ]; then
  build_args+=(--source-url "$source_url")
fi

attempt=1
max_attempts=4
while :; do
  sync_worktree

  "$PYTHON_BIN" "$ROOT/tools/build_repo.py" \
    --repo-dir "$work" \
    --keep "$KEEP" \
    "${build_args[@]}"

  git -C "$work" add -A
  if git -C "$work" diff --cached --quiet; then
    echo "[repo] no changes to publish (deb already up to date in ${BRANCH})"
    exit 0
  fi
  git -C "$work" commit -q -m "$commit_msg"

  if [ "$PUSH" -eq 0 ]; then
    trap - EXIT
    echo "[repo] --no-push: repo generated at $work"
    echo "[repo] branch=${BRANCH} url=${page_url:-<unset>}"
    exit 0
  fi

  if git -C "$work" push -q "$push_url" "HEAD:refs/heads/${BRANCH}"; then
    echo "[repo] published ${deb_names} to branch ${BRANCH}"
    echo "[repo] jailbreak repo: ${page_url:-${push_url}}"
    exit 0
  fi

  if [ "$attempt" -ge "$max_attempts" ]; then
    echo "[repo] push failed after ${max_attempts} attempts" >&2
    exit 1
  fi
  attempt=$((attempt + 1))
  echo "[repo] push rejected (concurrent publish?), refetching and retrying (${attempt}/${max_attempts})" >&2
  sleep 2
done
