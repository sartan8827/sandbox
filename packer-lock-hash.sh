#!/usr/bin/env bash
# packer.lock に追記する行を生成する（ロック作成・バージョン更新時に手元で実行）
# 使い方: ./scripts/packer-lock-hash.sh <kind> <source> <version> <url>
# 例   : ./scripts/packer-lock-hash.sh plugin github.com/hashicorp/amazon 1.3.2 \
#          https://github.com/hashicorp/packer-plugin-amazon/releases/download/v1.3.2/packer-plugin-amazon_v1.3.2_x5.0_linux_amd64.zip
#
# 注意: 出力されたハッシュは「いま配布されているもの」のハッシュにすぎない。
#       2026-12-05 より前に入手した既存環境のハッシュと必ず突き合わせること。
set -euo pipefail
[[ $# -eq 4 ]] || { sed -n '2,4p' "$0"; exit 1; }
kind="$1" source="$2" version="$3" url="$4"

WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
curl -fsSL --retry 3 -o "$WORK/pkg.zip" "$url"
unzip -q "$WORK/pkg.zip" -d "$WORK/x"

if [[ "$kind" == "packer" ]]; then
  bin="$WORK/x/packer"
else
  bin="$(find "$WORK/x" -maxdepth 1 -type f -name 'packer-plugin-*' | head -n1)"
fi
[[ -f "$bin" ]] || { echo "ERROR: バイナリが見つかりません" >&2; exit 1; }

sha="$(sha256sum "$bin" | awk '{print $1}')"
printf '%s  %s  %s  %s  %s\n' "$kind" "$source" "$version" "$url" "$sha"
