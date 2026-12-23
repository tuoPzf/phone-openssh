#!/bin/sh
# 从源清单派生"手机端发布包清单"（只含下发的模块文件），写到指定的空目录。
# 源清单 MANIFEST.sha256 覆盖仓库全部源文件（含 tests），**不是**发布包清单。
# 用法: sh tests/make-package-manifest.sh <outdir>
set -eu
[ $# -eq 1 ] || { echo "usage: $0 <outdir>" >&2; exit 2; }
OUT=$1
SRC=$(cd "$(dirname "$0")/.." && pwd)
[ -f "$SRC/MANIFEST.sha256" ] || { echo "missing $SRC/MANIFEST.sha256" >&2; exit 1; }
mkdir -p "$OUT"
OUT=$(cd "$OUT" && pwd)
[ "$OUT" != "$SRC" ] || { echo "outdir must not be the source directory" >&2; exit 1; }
PKG='module.prop service.sh sshd_config README.md LICENSE conf.example install.sh rollback.sh'
: > "$OUT/PKG-MANIFEST.sha256"
for f in $PKG; do
    [ -f "$SRC/$f" ] || { echo "missing package file: $f" >&2; exit 1; }
    line=$(awk -v f="./$f" '$2==f {print; exit}' "$SRC/MANIFEST.sha256")
    [ -n "$line" ] || { echo "package file not in source manifest: $f" >&2; exit 1; }
    printf '%s\n' "$line" >> "$OUT/PKG-MANIFEST.sha256"
    cp "$SRC/$f" "$OUT/$f"
    case "$f" in service.sh|install.sh|rollback.sh) chmod 755 "$OUT/$f" ;; *) chmod 644 "$OUT/$f" ;; esac
done
echo "package manifest: $OUT/PKG-MANIFEST.sha256 ($(wc -l < "$OUT/PKG-MANIFEST.sha256") files)"
( cd "$OUT" && sha256sum -c PKG-MANIFEST.sha256 )
