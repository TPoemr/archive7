#!/usr/bin/env bash
set -euo pipefail

url='https://www.rarlab.com/rar/rarlinux-x64-723.tar.gz'
target_root="${XDG_DATA_HOME:-${HOME}/.local/share}/com.archive7.studio/tools/rar"
temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/a7-rar-install.XXXXXX")"
trap 'rm -rf "${temp_dir}"' EXIT

curl -L --fail --retry 3 -o "${temp_dir}/rar.tar.gz" "${url}"
tar -xzf "${temp_dir}/rar.tar.gz" -C "${temp_dir}"
install -d "${target_root}/bin"
install -m755 "${temp_dir}/rar/rar" "${target_root}/bin/rar"
for file in license.txt readme.txt technote.txt; do
  if [[ -f "${temp_dir}/rar/${file}" ]]; then
    install -m644 "${temp_dir}/rar/${file}" "${target_root}/${file}"
  fi
done

echo "RAR backend installed: ${target_root}/bin/rar"
