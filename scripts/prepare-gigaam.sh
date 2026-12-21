#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
mkdir -p .build/gigaam-v4
cd .build/gigaam-v4

# Keep large weights out of Git. Only package the verified files listed below.
base=https://huggingface.co/ai-babai/gigaam-v4-onnx/resolve/d39e2a200f596315acef7003d246b65a73e9a327
ort=https://raw.githubusercontent.com/microsoft/onnxruntime/v1.28.2
tmp="$(mktemp -d ./download.XXXXXX)"
trap 'rm -rf -- "$tmp"' EXIT

fetch() {
    local file="$1" digest="$2" url="$3"
    if [[ ! -f "$file" ]] || ! echo "$digest  $file" | shasum -a 256 -c - >/dev/null 2>&1; then
        print "Загрузка GigaAM v4 · $file"
        curl -fsSL --retry 3 "$url" -o "$tmp/$file"
        echo "$digest  $tmp/$file" | shasum -a 256 -c -
        mv "$tmp/$file" "$file"
    fi
    if [[ -n "$destination" ]]; then
        cp "$file" "$destination/"
    fi
}

destination="${1:-}"
if [[ -n "$destination" ]]; then mkdir -p "$destination"; fi
fetch model.int8.onnx 0f61ec8ca69517cb68e24531c5000053b80ab84cf7071cc294571edfae493462 "$base/ctc-e2e/model.int8.onnx"
fetch tokens.txt c6a37fab667d53c37e66835c90083808daa116c3993c5e93ce518b5a3896de6e "$base/ctc-e2e/tokens.txt"
fetch LICENSE d02ed0afc408cb4ed5eb34b233096ad8c3db8b6751cd9385276a6725dbf92925 "$base/ctc-e2e/LICENSE"
fetch NOTICE 3c8a3a8477970a4306a9af076b85fd2f0064a3bb59466a3fe7f9114fbba7f412 "$base/NOTICE"
# Apache 2.0 covers both sherpa-onnx and parts of the upstream GigaAM encoder.
fetch LICENSE-APACHE-2.0 cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30 "$base/LICENSE-APACHE-2.0"
fetch LICENSE-onnxruntime 2f07c72751aed99790b8a4869cf2311df85a860b22ded05fa22803587a48922c "$ort/LICENSE"
fetch ThirdPartyNotices.txt 0e07b95f3a8d6230037707c5c4a2b554d12c4cb67369669ac255635528ffcee2 "$ort/ThirdPartyNotices.txt"
