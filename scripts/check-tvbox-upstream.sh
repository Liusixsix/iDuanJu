#!/bin/bash
# 在 keep-tvbox 上执行 git fetch upstream 后运行。只检查已提交的修改。
set -euo pipefail
export LC_ALL=C
cd "$(git rev-parse --show-toplevel)"
upstream=${1:-upstream/main}
ours=$(git rev-parse --verify 'HEAD^{commit}')
theirs=$(git rev-parse --verify --end-of-options "${upstream}^{commit}")
base=$(git merge-base "$ours" "$theirs")
if [[ -n $(git status --porcelain) ]]; then
    echo '注意，以下结果不包含未提交的本地改动。' >&2
fi
printf '共同基线 %.10s   本地 %.10s   上游 %.10s\n' "$base" "$ours" "$theirs"
if [[ $base == "$theirs" ]]; then
    echo "本地已包含 $upstream 的全部提交。"
    exit 0
fi

# Include both sides of renames. Git itself performs the rename-aware merge below.
paths() { git diff --no-renames --name-only "$base" "$1" | sort; }
overlap=$(comm -12 <(paths "$ours") <(paths "$theirs"))
if [[ -n $overlap ]]; then
    printf '双方均有修改，更新后请复核这些文件\n%s\n' "$overlap"
else
    echo '双方没有修改同一路径。'
fi
# merge-tree uses a temporary index internally and does not update HEAD, refs or the worktree.
if result=$(git merge-tree --write-tree --name-only "$ours" "$theirs"); then
    echo 'Git 试合并通过。更新后仍需回归验证 TVBox 和苹果 CMS。'
else
    status=$?
    printf '试合并未通过，请检查以下输出\n%s\n' "$result" >&2
    exit "$status"
fi
