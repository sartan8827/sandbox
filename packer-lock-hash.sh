#!/usr/bin/env bash
# packer.lock 用の1行を出力する（12/5以前の既存環境のハッシュと必ず突き合わせること）
# 使い方: ./scripts/packer-lock-hash.sh <kind> <source> <version> <url>
set -euo pipefail
kind="$1" source="$2" version="$3" url="$4"
dir="$(mktemp -d)"; trap 'rm -rf "$dir"' EXIT
curl -fsSL -o "$dir/pkg.zip" "$url" && unzip -q "$dir/pkg.zip" -d "$dir"
[[ $kind == packer ]] && file="$dir/packer" || file="$(ls "$dir"/packer-plugin-*)"
echo "$kind  $source  $version  $url  $(sha256sum "$file" | cut -d' ' -f1)"
