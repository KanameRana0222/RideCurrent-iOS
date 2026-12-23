#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tag=${1:?请指定版本标签，例如 v1.0.0-beta.1}
[[ "$tag" =~ ^v[0-9][0-9A-Za-z.-]*$ ]] || { echo '版本标签格式错误' >&2; exit 1; }
[[ -z "$(git status --porcelain)" ]] || { echo '请先提交本地修改' >&2; exit 1; }
[[ "$(git rev-parse "refs/tags/$tag^{commit}")" == "$(git rev-parse HEAD)" ]] || {
  echo '本地版本标签与当前提交不一致' >&2; exit 1
}
repo=$(gh repo view --json nameWithOwner --jq .nameWithOwner)
remote=$(gh api "repos/$repo/commits/$tag" --jq .sha)
[[ "$remote" == "$(git rev-parse HEAD)" ]] || { echo '远端版本与当前提交不一致' >&2; exit 1; }
bash scripts/test.sh
bash scripts/build-ipa.sh
cd build
shasum -a 256 -c RideCurrent-unsigned.ipa.sha256
flags=(--verify-tag)
if [[ "$tag" == *-* ]]; then flags+=(--prerelease); fi
gh release create "$tag" --repo "$repo" "${flags[@]}" \
  --title "RideCurrent iOS $tag" \
  --notes "iOS 16+，未签名 IPA，需自行签名安装。仅在获授权且停稳的车辆上测试。兼容性待实车验证，请先阅读 README。" \
  RideCurrent-unsigned.ipa RideCurrent-unsigned.ipa.sha256
