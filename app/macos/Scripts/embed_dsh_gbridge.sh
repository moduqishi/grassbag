#!/bin/sh
set -eu

# Bundles GrassBag's zero-dependency `dsh-gbridge` runtime & macOS headless DSH launcher
# into `GrassBag.app/Contents/Resources/dsh-gbridge/` so distributed macOS builds require
# zero separate `dsh-gbridge` plugin installation or manual configuration.

SRC_DIR="${SRCROOT}/../../packages/dsh-gbridge"
DST_DIR="${BUILT_PRODUCTS_DIR}/${CONTENTS_FOLDER_PATH}/Resources/dsh-gbridge"

if [ ! -f "${SRC_DIR}/lib/index.js" ]; then
  if [ "${CONFIGURATION:-}" = "Release" ] || [ "${CI:-}" = "true" ]; then
    echo "error: dsh-gbridge source not found at ${SRC_DIR}/lib/index.js (CONFIGURATION=${CONFIGURATION:-}, CI=${CI:-})" >&2
    exit 1
  fi
  echo "warning: dsh-gbridge source not found at ${SRC_DIR}; skipping macOS bundle embed"
  exit 0
fi

mkdir -p "${DST_DIR}"
rm -rf "${DST_DIR}/lib" "${DST_DIR}/locale" "${DST_DIR}/presets" "${DST_DIR}/scripts" "${DST_DIR}/skills"

cp -f "${SRC_DIR}/package.json" "${DST_DIR}/package.json"
cp -f "${SRC_DIR}/cordis.patch.yml" "${DST_DIR}/cordis.patch.yml"
[ -f "${SRC_DIR}/icon.svg" ] && cp -f "${SRC_DIR}/icon.svg" "${DST_DIR}/icon.svg"

for sub in lib locale presets scripts skills; do
  if [ -d "${SRC_DIR}/${sub}" ]; then
    cp -R "${SRC_DIR}/${sub}" "${DST_DIR}/${sub}"
  fi
done

find "${DST_DIR}" -type f -name "*.test.mjs" -delete 2>/dev/null || true
find "${DST_DIR}" -name ".DS_Store" -delete 2>/dev/null || true

REQUIRED_SKILL="${DST_DIR}/skills/grassbag-miniapp-builder/SKILL.md"
if [ ! -f "${REQUIRED_SKILL}" ]; then
  echo "error: missing required miniapp builder skill in macOS bundle: ${REQUIRED_SKILL}" >&2
  exit 1
fi

echo "Embedded dsh-gbridge into ${DST_DIR}"
