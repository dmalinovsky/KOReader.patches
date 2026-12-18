#!/usr/bin/env bash
set -euo pipefail

FBC_VERSION="${FBC_VERSION:-v2.1.2}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
OUT_ZIP="${1:-$(pwd)/fbc-linux-armv7.zip}"
mkdir -p "$(dirname "$OUT_ZIP")"
OUT_ZIP="$(cd "$(dirname "$OUT_ZIP")" && pwd)/$(basename "$OUT_ZIP")"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

git clone --depth 1 --branch "$FBC_VERSION" https://github.com/rupor-github/fb2cng.git "$tmp/fb2cng"

cd "$tmp/fb2cng"
git_hash="$(git rev-list -1 HEAD)"
mkdir -p misc
cat > misc/version.go <<EOF
package misc

func GetAppName() string {
	return "fbc"
}

func GetVersion() string {
	return "${FBC_VERSION#v}"
}

func GetGitHash() string {
	return "$git_hash"
}
EOF

go tool go-enum --output-suffix _code --file common/enums.go --names --nocase --marshal --mustparse

# Keep content/text/sentences/*.json.gz as-is (Kobo KEPUB only) and satisfy
# //go:embed dictionaries/*.gz without downloading full CTAN patterns.
: > content/text/dictionaries/stub.gz

# Omit unused KFX (modernc.org/sqlite) and PDF (go-text/typesetting + Noto fonts)
# engines so the ARMv7 binary stays small and zips under 8 MiB.
# Keep convert/pdf/structure/ intact (imported by convert/textout).
for pkg in kfx pdf; do
    rm -f "convert/${pkg}"/*.go
    cat > "convert/${pkg}/stub.go" <<EOF
package ${pkg}

import (
	"context"
	"errors"

	"go.uber.org/zap"

	"fbc/config"
	"fbc/content"
)

func Generate(context.Context, *content.Content, string, string, *config.DocumentConfig, *zap.Logger) error {
	return errors.New("${pkg} output is omitted from this slim EPUB build")
}
EOF
done

mkdir -p "$tmp/pkg/bin"
GOOS=linux GOARCH=arm GOARM=7 CGO_ENABLED=0 \
    go build -mod=vendor -trimpath -ldflags="-s -w" -o "$tmp/pkg/bin/fbc" ./cmd/fbc
chmod 0755 "$tmp/pkg/bin/fbc"
install -m 0644 "$SCRIPT_DIR/fbc.yaml" "$tmp/pkg/bin/fbc.yaml"

file "$tmp/pkg/bin/fbc"

rm -f "$OUT_ZIP"
(cd "$tmp/pkg" && zip -9 -q -r "$OUT_ZIP" bin)

bin_bytes="$(wc -c < "$tmp/pkg/bin/fbc" | tr -d ' ')"
zip_bytes="$(wc -c < "$OUT_ZIP" | tr -d ' ')"
echo "Built $OUT_ZIP (bin/fbc: ${bin_bytes} bytes, zip: ${zip_bytes} bytes)"
