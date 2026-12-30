#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VENDOR_DIR="${REPO_ROOT}/Vendor/neutts"

mkdir -p "${REPO_ROOT}/Vendor"

if [[ -d "${VENDOR_DIR}/.git" ]]; then
  echo "Updating existing neuphonic/neutts checkout at ${VENDOR_DIR}..."
  git -C "${VENDOR_DIR}" pull --ff-only
  git -C "${VENDOR_DIR}" submodule update --init --recursive
else
  echo "Cloning neuphonic/neutts into ${VENDOR_DIR}..."
  git clone --recurse-submodules https://github.com/neuphonic/neutts.git "${VENDOR_DIR}"
fi

echo "Building Apple XCFramework via runtime/scripts/build_apple.sh..."
cd "${VENDOR_DIR}/runtime"
bash scripts/build_apple.sh

cat <<EOF

NeuTTS Apple runtime built successfully.
Next steps to enable native NeuTTS synthesis inside Magpie Reader:
1. Add the local Swift package in project.yml under packages:
     NeuTTS:
       path: Vendor/neutts/runtime
2. Add "- package: NeuTTS" under targets.MagpieReader.dependencies (Packages/MagpieCore/Package.swift picks up Vendor/neutts/runtime automatically).
3. Run: xcodegen generate
4. In Magpie Reader Settings, save your Hugging Face Read token (after accepting terms on neuphonic/neutts-mini-1) and download NeuTTS Mini 1.
EOF
