#!/usr/bin/env bash
# Lambent Auto HDR on Apple TV, iPhone, iPad and Mac: copies its two light networks' weights, with their notices and HDRTVNet's licence,
# from a Lambent checkout (or, with `--git <ref>`, from that ref of it) into Runner/Shaders (git-ignored; the apps bundle that folder):
#   - autohdr: the bank of sixteen colour tables (companion/shaders/lutg; Runner/Playback/Lambent/LambentAutoHDR.swift). Without them the
#     device has no Auto HDR and reports none (getLambentCapabilities).
#   - salutu: the spatial-aware tables + U-Net (companion/shaders/salutu; LambentSpatialHDR.swift), which the Apple TV takes where it keeps
#     up. Its U-Net is built for the Neural Engine here (build_salutu_unet.py; coremltools from the checkout's
#     companion/shaders/vsr/.venv-coreml, made when missing). Without them the sixteen tables lift there too.
#
#   tvos/scripts/copy_autohdr_weights.sh <Lambent checkout> [--git origin/main]
set -euo pipefail
lambent="${1:?usage: copy_autohdr_weights.sh <Lambent checkout> [--git <ref>]}"
ref="${3:-}"
[ "${2:-}" = "--git" ] || ref=""
here="$(cd "$(dirname "$0")" && pwd)"
copy() {  # <file under companion/shaders> <to>
  if [ -n "$ref" ]; then
    git -C "$lambent" show "$ref:companion/shaders/$1" > "$2"
  else
    cp "$lambent/companion/shaders/$1" "$2"
  fi
}
for pair in lutg:autohdr salutu:salutu; do
  out="$here/../Runner/Shaders/${pair#*:}"
  rm -rf "$out"
  mkdir -p "$out"
  for f in agcm.json agcm.bin NOTICE.txt; do copy "${pair%:*}/$f" "$out/$f"; done
  copy lutg/LICENSE-HDRTVNet.txt "$out/LICENSE-HDRTVNet.txt"
  echo "$out"
  ls -l "$out"
done

# salutu's U-Net as Core ML models.
venv="$lambent/companion/shaders/vsr/.venv-coreml"
if [ ! -x "$venv/bin/python" ]; then
  python3 -m venv "$venv"
  "$venv/bin/pip" install -q --disable-pip-version-check coremltools==9.0 "numpy<2.4"
fi
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
salutu="$here/../Runner/Shaders/salutu"
"$venv/bin/python" "$here/build_salutu_unet.py" "$salutu" "$work" > /dev/null
for package in "$work"/*.mlpackage; do xcrun coremlcompiler compile "$package" "$salutu" > /dev/null; done
ls -d "$salutu"/*.mlmodelc
