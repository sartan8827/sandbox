#!/usr/bin/env bash
# packer.lock のハッシュを照合し、全一致した場合のみインストールする
set -euo pipefail
LOCK="${PACKER_LOCK_FILE:-packer.lock}"
BIN="${PACKER_INSTALL_DIR:-$PWD/.packer-bin}"
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
mkdir -p "$BIN"

# 1. 取得・照合（バイナリは実行しない）
plugins=()
while read -r kind source _ url sha; do
  dir="$(mktemp -d -p "$WORK")"
  curl -fsSL -o "$dir/pkg.zip" "$url" && unzip -q "$dir/pkg.zip" -d "$dir"
  [[ $kind == packer ]] && file="$dir/packer" || file="$(ls "$dir"/packer-plugin-*)"
  echo "$sha  $file" | sha256sum -c --quiet || { echo "checksum mismatch: $file" >&2; exit 1; }
  [[ $kind == packer ]] && packer="$file" || plugins+=("$file" "$source")
done < <(grep -vE '^\s*(#|$)' "$LOCK")

# 2. インストール
install -m 0755 "$packer" "$BIN/packer"
for ((i = 0; i < ${#plugins[@]}; i += 2)); do
  "$BIN/packer" plugins install --path "${plugins[i]}" "${plugins[i+1]}"
done
