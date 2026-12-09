# hivex 预编译资产

`hivexsh` / `hivexget` 为 LGPL-2.1 组件，用于离线编辑 Windows 注册表 hive
（BCD 与系统注册表修补）。它们**不从系统依赖**取用，随应用分发以便在任意
Linux 桌面可用。

## 构建（可复现）

```bash
curl -O https://download.libguestfs.org/hivex/hivex-1.3.24.tar.gz
tar xzf hivex-1.3.24.tar.gz && cd hivex-1.3.24
# 容器内 utime 被禁用时需剥离 cp -p（否则 libtool 报错）
sed -i 's/^LN_S="cp -pR"/LN_S="cp -R"/' libtool   # configure 后执行
./configure --without-libxml2 --without-readline \
            --disable-shared --enable-static
make -C lib && make -C generator && make -C sh
cp sh/hivexsh sh/hivexget <repo>/tool/hivex/
```

产物为静态链接（仅依赖 libc），x86_64。
