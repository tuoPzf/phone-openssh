#!/bin/sh
# 生成手机端新包：独占的新输出目录 -> tar.gz（顶目录 phone_openssh/，8 个文件 + PKG-MANIFEST.sha256）
# 外层 SHA256SUM 独立可校验。不生成也不伪造 Magisk zip（本模块是目录模块，没有 META-INF 安装器）。
# 用法: sh tests/make-package.sh <new-outdir>
set -eu
[ $# -eq 1 ] || { echo "usage: $0 <new-outdir>" >&2; exit 2; }
OUT=$1
SRC=$(cd "$(dirname "$0")/.." && pwd)
[ -f "$SRC/MANIFEST.sha256" ] || { echo "missing $SRC/MANIFEST.sha256" >&2; exit 1; }
# 独占：目录必须不存在；父目录必须存在且可写。
[ -e "$OUT" ] && { echo "refusing: output path already exists: $OUT" >&2; exit 1; }
mkdir -m 700 "$OUT" || { echo "cannot create $OUT" >&2; exit 1; }
OUT=$(cd "$OUT" && pwd)
STAGE=$OUT/phone_openssh
mkdir -m 755 "$STAGE"
PKG='module.prop service.sh sshd_config README.md LICENSE conf.example install.sh rollback.sh'
: > "$STAGE/PKG-MANIFEST.sha256"
for f in $PKG; do
    [ -f "$SRC/$f" ] || { echo "missing package file: $f" >&2; exit 1; }
    line=$(awk -v f="./$f" '$2==f {print; exit}' "$SRC/MANIFEST.sha256")
    [ -n "$line" ] || { echo "not in source manifest: $f" >&2; exit 1; }
    printf '%s\n' "$line" >> "$STAGE/PKG-MANIFEST.sha256"
    cp "$SRC/$f" "$STAGE/$f"
    case "$f" in service.sh|install.sh|rollback.sh) chmod 755 "$STAGE/$f" ;; *) chmod 644 "$STAGE/$f" ;; esac
done
( cd "$STAGE" && sha256sum -c PKG-MANIFEST.sha256 >/dev/null ) || { echo "package manifest check failed" >&2; exit 1; }
TGZ="$OUT/phone_openssh-3.1.0.tar.gz"
tar -czf "$TGZ" -C "$OUT" phone_openssh
rm -rf "$STAGE"
( cd "$OUT" && sha256sum "$(basename "$TGZ")" > SHA256SUM )
( cd "$OUT" && sha256sum -c SHA256SUM >/dev/null ) || { echo "outer checksum failed" >&2; exit 1; }
echo "package: $TGZ"
echo "outer:   $OUT/SHA256SUM"
cat "$OUT/SHA256SUM"
