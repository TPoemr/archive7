# mkudffs 预编译资产

`mkudffs`（别名 `mkfs.udf`）来自 udftools 2.3，GPL-2.0，用于创建 UDF 文件系统
（非引导盘模式，蓝光/超大单文件场景）。

## 来源（可复现）

```bash
curl -O https://mirrors.ustc.edu.cn/archlinux/extra/os/x86_64/udftools-2.3-3-x86_64.pkg.tar.zst
bsdtar -xf udftools-2.3-3-x86_64.pkg.tar.zst usr/bin/mkudffs
cp usr/bin/mkudffs <repo>/tool/udf/
```

静态性：仅依赖 libc（`ldd` 无 not found）。x86_64。
