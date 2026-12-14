#!/usr/bin/env bash

native_localization_stage() {
  local project_root="$1"
  local resources="$2"
  local source="${project_root}/Sources/BurinApp/Resources/Localization"
  local localization
  local count=0
  if [ ! -s "${source}/en.lproj/Localizable.strings" ]; then
    echo "Native localization source is missing its English catalog" >&2
    return 1
  fi
  for localization in "${source}/"*.lproj; do
    if [ ! -s "${localization}/Localizable.strings" ]; then
      echo "Native localization catalog is absent or empty: ${localization}" >&2
      return 1
    fi
    cp -R "${localization}" "${resources}/"
    count=$((count + 1))
  done
  echo "Staged ${count} native language catalogs; 0 missing"
}
