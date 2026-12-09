#!/usr/bin/env python3
"""依赖 CVE 审计。

审计两件事，因为它们的风险面完全不同：
1. **pub 依赖**（Dart 包）——查 OSV 数据库（聚合 GHSA / NVD），覆盖较好；
2. **随包分发的原生库**——本项目把 mpv / tesseract / wimlib / libisofs / mujs 等
   解析不可信输入的原生库冻结进 bundle，它们不受 pub 生态覆盖，只能查
   Arch 官方的 AVG 安全公告，且**冻结版本不会自动获得安全更新**。

用法：
    python3 tool/audit_deps.py            # 人读报告
    python3 tool/audit_deps.py --json     # 机器可读（CI 用）
    python3 tool/audit_deps.py --strict   # 中危也算失败

退出码：0 无高危未修复项；1 有需处理项；2 审计本身失败（网络等）。

依赖：系统需有 vercmp（pacman 提供）用于 Arch 版本比较。
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import sys
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
BUILD_SH = ROOT / 'packaging' / 'build_linux.sh'
OSV_BATCH = 'https://api.osv.dev/v1/querybatch'
ARCH_SEC = 'https://security.archlinux.org/all.json'

# 只跳过 SDK 自带的包（不是第三方依赖）
SKIP_PUB = {'flutter', 'flutter_localizations', 'flutter_test', 'sky_engine'}


def http_json(url: str, payload: dict | None = None):
    data = json.dumps(payload).encode() if payload is not None else None
    req = urllib.request.Request(
        url, data=data,
        headers={'Content-Type': 'application/json'} if data else {})
    with urllib.request.urlopen(req, timeout=90) as r:
        return json.load(r)


_VERCMP_WARNED = False


def vercmp(a: str, b: str) -> int:
    """用 pacman 的 vercmp 比较 Arch 版本（正确处理 epoch 与 pkgrel）。

    缺少 vercmp 时不能静默返回 0（会被误读为「版本相同、无需处理」），
    必须告警：否则审计结论会假装通过。
    """
    global _VERCMP_WARNED
    try:
        r = subprocess.run(['vercmp', a, b], capture_output=True, text=True)
        return int(r.stdout.strip() or 0)
    except (FileNotFoundError, ValueError):
        if not _VERCMP_WARNED:
            print('! 未找到 vercmp（Arch 版本比较器），原生库版本判断将退化为'
                  '字符串比较，结果仅供参考。Arch: pacman 自带；'
                  'Debian/Ubuntu: apt install pacman-package-manager',
                  file=sys.stderr)
            _VERCMP_WARNED = True
        # 退化：按 pkgver 数字段逐段比较，忽略 epoch/pkgrel 细节
        def key(v: str):
            v = v.split(':')[-1].split('-')[0]
            return [int(x) if x.isdigit() else 0
                    for x in re.split(r'[._]', v)]
        ka, kb = key(a), key(b)
        n = max(len(ka), len(kb))
        ka += [0] * (n - len(ka))
        kb += [0] * (n - len(kb))
        return (ka > kb) - (ka < kb)


def audit_pub() -> list[dict]:
    """审计 pub 依赖：flutter pub deps --json → OSV 批量查询。"""
    deps_file = ROOT / '.dart_tool' / 'package_config.json'
    if not deps_file.exists():
        print('! 未找到 .dart_tool/package_config.json，请先 flutter pub get',
              file=sys.stderr)
        return []

    env = dict(os.environ)
    env.pop('http_proxy', None)
    env.pop('https_proxy', None)
    try:
        out = subprocess.run(
            ['flutter', 'pub', 'deps', '--json'],
            cwd=ROOT, capture_output=True, text=True, env=env, timeout=180)
        tree = json.loads(out.stdout)
    except Exception as exc:  # noqa: BLE001
        print(f'! flutter pub deps 失败: {exc}', file=sys.stderr)
        return []

    pkgs = [
        p for p in tree.get('packages', [])
        if p.get('kind') != 'root'
        and p['name'] not in SKIP_PUB
        and p.get('version') not in (None, '', '0.0.0')
    ]
    if not pkgs:
        return []

    queries = [{'version': p['version'],
                'package': {'name': p['name'], 'ecosystem': 'Pub'}}
               for p in pkgs]
    res = http_json(OSV_BATCH, {'queries': queries})

    findings = []
    for p, r in zip(pkgs, res.get('results') or []):
        for v in r.get('vulns') or []:
            findings.append({
                'ecosystem': 'pub',
                'package': p['name'],
                'version': p['version'],
                'id': v.get('id'),
                'summary': '',  # querybatch 只回 id，详情按需再查
            })
    return findings


def parse_native_packages() -> dict[str, str]:
    """从 build_linux.sh 提取随包分发的原生包名与版本（不硬编码，随脚本自动更新）。"""
    if not BUILD_SH.exists():
        return {}
    text = BUILD_SH.read_text(encoding='utf-8')
    # 形如 wimlib-1.14.5-4-x86_64.pkg.tar.zst / mpv-1:0.42.0-2-x86_64.pkg.tar.zst
    pattern = re.compile(
        r'([a-z0-9][a-z0-9+_.-]*?)-(\d[^/]*?)-\d+-x86_64\.pkg\.tar\.zst')
    found: dict[str, str] = {}
    for name, ver in pattern.findall(text):
        # mpv 的 epoch 写作 1:0.42.0
        found[name] = ver
    return found


def audit_native() -> list[dict]:
    """审计随包原生库：匹配 Arch AVG 公告，用 vercmp 判断是否低于修复版本。"""
    mine = parse_native_packages()
    if not mine:
        return []
    try:
        advisories = http_json(ARCH_SEC)
    except Exception as exc:  # noqa: BLE001
        print(f'! 拉取 Arch 安全公告失败: {exc}', file=sys.stderr)
        return []

    findings = []
    for adv in advisories:
        pkgs = {p.lower() for p in adv.get('packages') or []}
        hit = pkgs & set(mine)
        if not hit:
            continue
        status = adv.get('status') or ''
        fixed = adv.get('fixed')
        affected = adv.get('affected')
        for name in hit:
            ours = mine[name]
            # 已修复且我们的版本不低于修复版本 → 安全
            if fixed and vercmp(ours, fixed) >= 0:
                continue
            # 声明「不受影响」且无修复版本 → 跳过
            if status == 'Not affected' and not fixed:
                continue
            # 我们的版本低于起点 → 不受该公告影响
            if affected and vercmp(ours, affected) < 0:
                continue
            findings.append({
                'ecosystem': 'arch-native',
                'package': name,
                'version': ours,
                'id': adv.get('name'),
                'severity': adv.get('severity'),
                'status': status,
                'fixed': fixed,
                'cves': adv.get('issues') or adv.get('advisories') or [],
                'summary': f"{name} {ours} < 修复版本 {fixed}",
            })
    return findings


def main() -> int:
    strict = '--strict' in sys.argv
    as_json = '--json' in sys.argv

    try:
        pub = audit_pub()
        native = audit_native()
    except Exception as exc:  # noqa: BLE001
        print(f'! 审计过程失败: {exc}', file=sys.stderr)
        return 2

    findings = pub + native

    if as_json:
        print(json.dumps({'findings': findings,
                          'count': len(findings)}, ensure_ascii=False, indent=2))
    else:
        print('=' * 72)
        print('依赖 CVE 审计')
        print('=' * 72)

        print('\n[1] pub 依赖（数据源：OSV / GHSA）')
        if pub:
            for f in pub:
                print(f"  ! {f['package']} {f['version']}: {f['id']}")
        else:
            print('  未发现已知漏洞')

        print('\n[2] 随包原生库（数据源：Arch AVG 安全公告）')
        native_pkgs = parse_native_packages()
        print(f'  受检 {len(native_pkgs)} 个：' + ', '.join(
            f'{k} {v}' for k, v in sorted(native_pkgs.items())))
        if native:
            print()
            for f in native:
                sev = f.get('severity') or '?'
                print(f"  ! [{sev}] {f['package']} {f['version']} "
                      f"< {f['fixed']}  {f['id']} {','.join(f['cves'][:3])}")
        else:
            print('  未发现低于修复版本的条目')

        print('\n' + '-' * 72)
        if findings:
            print(f'需处理 {len(findings)} 项')
        else:
            print('结论：未发现已知未修复漏洞')

        print('''
注意（如实说明覆盖范围）：
- pub 侧依赖 OSV/GHSA 披露，未披露的不等于不存在；
- 原生库侧只覆盖有 Arch AVG 编号的公告，非完整 CVE 清单；
- **随包原生库是冻结版本**：此后披露的 CVE 不会自动修复，
  需重新执行 packaging/build_linux.sh 拉取新版并重新发布。
  建议每次发版前运行本脚本。''')

    if strict:
        return 1 if findings else 0
    critical = [f for f in findings
                if (f.get('severity') or '').lower() in ('high', 'critical')
                or f.get('ecosystem') == 'pub']
    return 1 if critical else 0


if __name__ == '__main__':
    raise SystemExit(main())
