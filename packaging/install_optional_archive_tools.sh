#!/usr/bin/env bash
set -euo pipefail

target_root="${XDG_DATA_HOME:-${HOME}/.local/share}/com.archive7.studio/tools/optional"
temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/a7-optional-tools.XXXXXX")"
trap 'rm -rf "${temp_dir}"' EXIT

install -d "${target_root}/bin"
install -d "${target_root}/lib"
while read -r tool url; do
  [[ -z "${tool}" ]] && continue
  package="${temp_dir}/${tool}.pkg.tar.zst"
  curl -L --fail --retry 3 -o "${package}" "${url}"
  mkdir -p "${temp_dir}/${tool}"
  bsdtar -xf "${package}" -C "${temp_dir}/${tool}"
  install -m755 "${temp_dir}/${tool}/usr/bin/${tool}" "${target_root}/bin/${tool}"
  if [[ -d "${temp_dir}/${tool}/usr/lib" ]]; then
    find "${temp_dir}/${tool}/usr/lib" -maxdepth 1 -name '*.so*' \
      -exec cp -a {} "${target_root}/lib/" \;
  fi
done <<'TOOLS'
arj https://mirrors.ustc.edu.cn/archlinux/extra/os/x86_64/arj-3.10.22-14-x86_64.pkg.tar.zst
dpkg-deb https://mirrors.ustc.edu.cn/archlinux/extra/os/x86_64/dpkg-1.23.11-1-x86_64.pkg.tar.zst
lha https://mirrors.ustc.edu.cn/archlinux/extra/os/x86_64/lhasa-0.6.0-1-x86_64.pkg.tar.zst
TOOLS

echo "Optional archive tools installed: ${target_root}/bin"
