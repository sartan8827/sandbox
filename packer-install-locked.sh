#!/usr/bin/env bash
# packer.lock に記載された Packer 本体とプラグインを取得し、
# 展開後バイナリの SHA256 を照合してからインストールする。
# 1つでも不一致があれば、どのバイナリも実行せずに失敗する。
set -euo pipefail

LOCK_FILE="${PACKER_LOCK_FILE:-packer.lock}"
INSTALL_DIR="${PACKER_INSTALL_DIR:-$PWD/.packer-bin}"
: "${PACKER_PLUGIN_PATH:?PACKER_PLUGIN_PATH を設定してください}"

for cmd in curl unzip sha256sum awk; do
  command -v "$cmd" >/dev/null || { echo "ERROR: $cmd が見つかりません" >&2; exit 1; }
done
[[ -f "$LOCK_FILE" ]] || { echo "ERROR: $LOCK_FILE がありません" >&2; exit 1; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$INSTALL_DIR" "$PACKER_PLUGIN_PATH"

# コメント・空行を除いたエントリ
entries() { grep -vE '^[[:space:]]*(#|$)' "$LOCK_FILE"; }

if entries | grep -q '<'; then
  echo "ERROR: $LOCK_FILE にプレースホルダー（<...>）が残っています" >&2; exit 1
fi

fetch_and_extract() { # url destdir
  local url="$1" dest="$2"
  mkdir -p "$dest"
  curl -fsSL --retry 3 -o "$dest/pkg.zip" "$url"
  unzip -q -o "$dest/pkg.zip" -d "$dest"
  rm -f "$dest/pkg.zip"
}

verify() { # file expected-sha256
  local actual
  actual="$(sha256sum "$1" | awk '{print $1}')"
  if [[ "$actual" != "$2" ]]; then
    echo "ERROR: checksum mismatch: $(basename "$1")" >&2
    echo "  expected: $2" >&2
    echo "  actual  : $actual" >&2
    exit 1
  fi
  echo "OK  $(basename "$1")  $actual"
}

# --- 1. 照合（この段階ではバイナリを一切実行しない） ---
n_packer="$(entries | awk '$1=="packer"' | wc -l)"
[[ "$n_packer" -eq 1 ]] || { echo "ERROR: packer 行はちょうど1行必要です（現在 $n_packer 行）" >&2; exit 1; }

i=0
declare -a PLUGIN_BINS=() PLUGIN_SOURCES=()
while read -r kind source version url sha; do
  i=$((i+1))
  dest="$WORK/$i"
  fetch_and_extract "$url" "$dest"
  case "$kind" in
    packer)
      bin="$dest/packer"
      [[ -f "$bin" ]] || { echo "ERROR: $url に packer バイナリがありません" >&2; exit 1; }
      verify "$bin" "$sha"
      PACKER_BIN="$bin"
      ;;
    plugin)
      mapfile -t found < <(find "$dest" -maxdepth 1 -type f -name 'packer-plugin-*')
      [[ "${#found[@]}" -eq 1 ]] || { echo "ERROR: $url のプラグインバイナリを特定できません" >&2; exit 1; }
      verify "${found[0]}" "$sha"
      PLUGIN_BINS+=("${found[0]}"); PLUGIN_SOURCES+=("$source")
      ;;
    *)
      echo "ERROR: 不明な kind: $kind" >&2; exit 1 ;;
  esac
done < <(entries)

# --- 2. すべて一致した場合のみインストール ---
install -m 0755 "$PACKER_BIN" "$INSTALL_DIR/packer"
for idx in "${!PLUGIN_BINS[@]}"; do
  "$INSTALL_DIR/packer" plugins install --path "${PLUGIN_BINS[$idx]}" "${PLUGIN_SOURCES[$idx]}"
done

echo "すべてのハッシュが一致し、インストールしました"
