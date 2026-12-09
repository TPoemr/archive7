#!/usr/bin/env python3
"""从上游获取工具包可信摘要，生成 Ed25519 签名的摘要清单。

为什么需要这个工具：
- 硬编码在代码里的摘要会随上游版本更新而失效；
- 但清单若可随意修改，就等于绕过全部完整性校验；
- 因此清单必须由发布私钥签名，客户端用同一把公钥（ReleaseConfig.publicKeyHex）
  验签，一套信任根同时保护「应用更新」与「工具下载」。

摘要的可信来源（按优先级）：
1. Arch 官方仓库包：下载 `<pkg>.sig`，用 archlinux keyring 做 PGP 验签，
   验签通过才采用其 SHA-256 —— 这是密码学证明，不是「我们算了一遍」。
2. 无签名的上游（如 rarlab 的 rar）：只能标记为 TOFU，客户端首次下载后自行锚定。

用法：
    python3 tool/pin_tools.py                # 验签并生成 + 签名清单
    python3 tool/pin_tools.py --no-sign      # 只生成摘要（本地调试）
    python3 tool/pin_tools.py --out FILE     # 指定输出路径

产物：
    tool/tool_pin_manifest.json  +  tool/tool_pin_manifest.sig
部署：把两个文件复制到
    ~/.local/share/com.archive7.studio/tools/manifest.json
    ~/.local/share/com.archive7.studio/tools/manifest.sig
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
KEYRING = Path('/usr/share/pacman/keyrings/archlinux.gpg')
PRIVATE_KEY = Path(os.path.expanduser(
    os.environ.get(
        'A7_RELEASE_KEY',
        '~/.local/share/com.archive7.studio/release-ed25519.pem',
    )
))

ARCH_MIRROR = 'https://mirrors.ustc.edu.cn/archlinux/extra/os/x86_64'

# 需要锚定摘要的工具：Arch 官方包（有 PGP 签名）。
ARCH_PACKAGES = {
    'arj': 'arj-3.10.22-14-x86_64.pkg.tar.zst',
    'dpkg-deb': 'dpkg-1.23.11-1-x86_64.pkg.tar.zst',
    'lha': 'lhasa-0.6.0-1-x86_64.pkg.tar.zst',
}

# 无上游签名、只能 TOFU 的工具（摘要留空，客户端首次下载后锚定）。
TOFU_TOOLS = {
    'rar': 'https://www.rarlab.com/rar/rarlinux-x64-723.tar.gz',
}


def download(url: str, dest: Path) -> None:
    req = urllib.request.Request(url, headers={'User-Agent': 'archive7-pin/1.0'})
    with urllib.request.urlopen(req, timeout=120) as resp, open(dest, 'wb') as f:
        shutil.copyfileobj(resp, f)


def verify_pgp(pkg: Path, sig: Path) -> bool:
    """用 archlinux keyring 验证分离签名；成功返回 True。"""
    if not KEYRING.exists():
        print(f'  ! 缺少 keyring: {KEYRING}', file=sys.stderr)
        return False
    gnupg = Path(tempfile.mkdtemp(prefix='a7_gnupg_'))
    os.chmod(gnupg, 0o700)
    env = dict(os.environ, GNUPGHOME=str(gnupg))
    try:
        subprocess.run(['gpg', '--batch', '--quiet', '--import', str(KEYRING)],
                       env=env, check=True, capture_output=True)
        r = subprocess.run(['gpg', '--batch', '--verify', str(sig), str(pkg)],
                           env=env, capture_output=True, text=True)
        return r.returncode == 0
    except (subprocess.CalledProcessError, FileNotFoundError) as exc:
        print(f'  ! 验签失败: {exc}', file=sys.stderr)
        return False
    finally:
        shutil.rmtree(gnupg, ignore_errors=True)


def collect_pins(workdir: Path) -> list[dict]:
    pins: list[dict] = []

    for name, filename in ARCH_PACKAGES.items():
        print(f'==> {name}: {filename}')
        pkg = workdir / filename
        sig = workdir / f'{filename}.sig'
        try:
            download(f'{ARCH_MIRROR}/{filename}', pkg)
            download(f'{ARCH_MIRROR}/{filename}.sig', sig)
        except Exception as exc:  # noqa: BLE001
            print(f'  ! 下载失败（可能上游已升级）: {exc}', file=sys.stderr)
            continue
        if not verify_pgp(pkg, sig):
            print('  ! PGP 验签未通过，跳过（绝不采用未签名摘要）', file=sys.stderr)
            continue
        data = pkg.read_bytes()
        digest = hashlib.sha256(data).hexdigest()
        print(f'  OK  size={len(data)} sha256={digest[:16]}…')
        pins.append({
            'name': name,
            'version': filename.split('-x86_64')[0].split('-', 1)[1],
            'url': f'{ARCH_MIRROR}/{filename}',
            'sha256': digest,
            'size': len(data),
            'trust': 'pgpVerified',
            'note': 'Arch 官方仓库包，PGP 签名已验证',
        })

    for name, url in TOFU_TOOLS.items():
        print(f'==> {name}: TOFU（上游无签名）')
        pins.append({
            'name': name,
            'version': '',
            'url': url,
            'sha256': '',
            'size': 0,
            'trust': 'tofu',
            'note': '上游未提供签名，采用首次下载信任（TOFU）',
        })

    return pins


def canonical_payload(version: str, pins: list[dict]) -> bytes:
    """必须与 Dart 端 ToolPinManifest.canonicalPayload 完全一致。"""
    ordered = sorted(pins, key=lambda p: p['name'])
    lines = [
        f"{p['name']}|{p['version']}|{p['url']}|{p['sha256']}|"
        f"{p['size']}|{p['trust']}"
        for p in ordered
    ]
    return (f'a7-toolpins-v1\n{version}\n' + '\n'.join(lines)).encode('utf-8')


def sign(payload: bytes) -> str:
    """用 openssl CLI 做 Ed25519 签名，免 Python 加密库依赖。

    Ed25519 是「纯」签名算法（无预哈希），因此必须加 `-rawin`。
    """
    with tempfile.NamedTemporaryFile(suffix='.bin', delete=False) as f:
        f.write(payload)
        payload_path = f.name
    try:
        r = subprocess.run(
            ['openssl', 'pkeyutl', '-sign', '-inkey', str(PRIVATE_KEY),
             '-rawin', '-in', payload_path],
            capture_output=True,
        )
    finally:
        os.unlink(payload_path)
    if r.returncode != 0:
        raise RuntimeError(f'openssl 签名失败: {r.stderr.decode(errors="replace")}')
    if len(r.stdout) != 64:
        raise RuntimeError(f'签名长度异常: {len(r.stdout)}（Ed25519 应为 64）')
    return r.stdout.hex()


def main() -> int:
    ap = argparse.ArgumentParser(description='生成工具摘要清单')
    ap.add_argument('--out', default=str(ROOT / 'tool' / 'tool_pin_manifest.json'))
    ap.add_argument('--version', default='2026-11-22')
    ap.add_argument('--no-sign', action='store_true')
    args = ap.parse_args()

    workdir = Path(tempfile.mkdtemp(prefix='a7_pin_'))
    try:
        pins = collect_pins(workdir)
    finally:
        shutil.rmtree(workdir, ignore_errors=True)

    if not pins:
        print('! 没有任何可信摘要，放弃生成', file=sys.stderr)
        return 1

    payload = canonical_payload(args.version, pins)
    manifest = {
        'version': args.version,
        'pins': sorted(pins, key=lambda p: p['name']),
        'signature': '',
    }

    if args.no_sign:
        print('! 跳过签名（--no-sign），该清单无法被客户端接受')
    else:
        if not PRIVATE_KEY.exists():
            print(f'! 私钥不存在: {PRIVATE_KEY}', file=sys.stderr)
            return 1
        signature = sign(payload)
        manifest['signature'] = signature
        out = Path(args.out)
        out.parent.mkdir(parents=True, exist_ok=True)
        out.write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + '\n')
        sig_path = out.with_suffix('.sig')
        sig_path.write_text(signature + '\n')
        print(f'\n已写入 {out}\n已写入 {sig_path}')
        return 0

    out = Path(args.out)
    out.write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + '\n')
    print(f'\n已写入 {out}')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
