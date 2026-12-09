# Debian / Ubuntu 打包

```bash
./packaging/deb/build_deb.sh
# 产物：packaging/deb/out/archive7_<版本>_amd64.deb（约 12 MB）
```

安装 / 卸载：

```bash
sudo apt install ./archive7_7.7.7+34_amd64.deb
sudo apt remove archive7
```

## 核心决策：不打包 libmpv

这是让 deb 能跨发行版的关键，改动前请先读懂原因：

bundle 里自带的 `libmpv.so.2` 是 **Arch 用 ffmpeg 9.x** 编的，依赖 `libavcodec.so.63`。
而：

| 发行版 | ffmpeg | libavcodec |
|---|---|---|
| Debian 12 | 5.1 | `so.59` |
| Debian 13 | 7.1 | `so.61` |
| Ubuntu 24.04 | 6.1 | `so.60` |

**没有任何 Debian/Ubuntu 提供 `so.63`**，连过去会直接 `cannot open shared object file`。

反过来看：我们的 `libmedia_kit_video_plugin.so` 只依赖稳定 soname **`libmpv.so.2`**，
而发行版的 `libmpv2` 包正好提供它，并由该包自己携带匹配版本的 ffmpeg。
所以打 deb 时**删掉 libmpv**，改在 `Depends` 里要求 `libmpv2 (>= 0.37)`——
版本一致性交给发行版保证。

## 验证过的依赖边界

打了 `libmpv` 之外的全部内容后，二进制**直接** NEEDED 的只有：

```
libgtk-3.so.0  libgdk-3.so.0  libpangocairo-1.0.so.0  libcairo-gobject.so.2
libgdk_pixbuf-2.0.so.0  libatk-1.0.so.0  libpango-1.0.so.0  ...（GTK3 标准栈）
libmpv.so.2（由系统 libmpv2 提供）
```

这些 soname 在各发行版长期稳定，因此 `Depends` 只需声明 GTK3 栈 + `libmpv2`。

**注意**：`ldd` 递归展开时会显示 `libcrypto.so.4`、`libicu*.so.78` 等，
那是 **Arch 系统库的传递依赖**，我们的文件并不直接需要——在 Debian 上
会被 Debian 自己的 `libarchive`/`libgtk` 依赖的 `libcrypto.so.3`、`libicu72` 替代。
判断"是否需要声明"要看 `readelf -d <file> | grep NEEDED`，不要看 `ldd` 展开结果。

## 尚未验证

- **未在真实 Debian/Ubuntu 上安装运行过**（构建环境是 Arch）。
  `libmpv2 >= 0.37` 是按 API 兼容性推断的下限，建议在目标发行版实测一次。
- `glibc` 下限 2.34（Debian 12 是 2.36、Ubuntu 22.04 是 2.35，均满足）。

## 为什么用 ar 而不是 dpkg-deb

本机（Arch）没有 `dpkg-deb`。deb 就是 ar 归档，内含
`debian-binary` + `control.tar.xz` + `data.tar.xz`，用 `ar rcD` 手工组装即可，
且 `-D` 保证确定性（不写入时间戳/属主）。注意成员顺序：
**`debian-binary` 必须第一个**。

## 已知环境限制

- `STAGE` 建在 `mktemp -d`（临时目录）而非仓库内：本环境有 safe-delete 保护，
  单次删除超过阈值会被中断并隔离目标。
- `cp -a` 需加 `--no-preserve=timestamps`：受限环境无法设置文件时间戳，
  否则 cp 返回非 0 会让 `set -e` 中断。
