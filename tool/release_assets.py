#!/usr/bin/env python3
"""生成 ARCHIVE 7 本地自建发布服务的真实资产。

产物（tool/release_out/）：
  archive7-bundle.tar.gz  当前 Linux bundle 的真实归档
  latest.json             Ed25519 + SHA-256 双校验的更新清单
  presets.json            schema 2 市场索引（随后由 market_sign.dart 签名）

私钥从环境变量 A7_RELEASE_KEY 读取，默认
~/.local/share/com.archive7.studio/release-ed25519.pem；私钥绝不进仓库。
"""
import hashlib
import json
import os
import re
import subprocess
import tarfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
OUT = ROOT / 'tool' / 'release_out'
BUNDLE = Path(os.environ.get(
    'A7_RELEASE_BUNDLE',
    str(ROOT / 'build' / 'linux' / 'x64' / 'release' / 'bundle'),
)).expanduser()
KEY = Path(os.environ.get(
    'A7_RELEASE_KEY',
    '~/.local/share/com.archive7.studio/release-ed25519.pem',
)).expanduser()
BASE = os.environ.get('A7_RELEASE_BASE', 'http://127.0.0.1:8765')
KEY_ID = 'a7-local-release'


def version():
    text = (ROOT / 'pubspec.yaml').read_text(encoding='utf-8')
    m = re.search(r'^version:\s*(\S+)', text, re.M)
    if not m:
        raise SystemExit('pubspec.yaml 缺少 version')
    return m.group(1)


def main():
    if not BUNDLE.exists():
        raise SystemExit(f'找不到构建产物：{BUNDLE}，请先 flutter build linux --release')
    if not KEY.exists():
        raise SystemExit(f'找不到签名私钥：{KEY}')
    OUT.mkdir(parents=True, exist_ok=True)

    archive = OUT / 'archive7-bundle.tar.gz'
    base_archive = OUT / 'base-bundle.tar.gz'
    base_version_file = OUT / 'base-version.txt'
    manifest_file = OUT / 'latest.json'
    # 保留上一份已发布包作为增量基准（只保留一份）。
    if archive.exists() and not base_archive.exists():
        (OUT / 'base-bundle.tar.gz').write_bytes(archive.read_bytes())
        if manifest_file.exists():
            try:
                old_manifest = json.loads(manifest_file.read_text(encoding='utf-8'))
                base_version_file.write_text(
                    old_manifest.get('version', ''), encoding='utf-8')
            except Exception:
                pass
    # 可复现打包：固定 mtime/uid/gid、稳定排序，且把易变文件放最后，
    # 让块级增量补丁只覆盖尾部而不是整包。
    import gzip
    entries = sorted(
        (p for p in BUNDLE.rglob('*') if p.is_file() or p.is_symlink()),
        key=lambda p: (p.relative_to(BUNDLE).as_posix().startswith('lib/libapp.so')
                       or p.relative_to(BUNDLE).as_posix() == 'archive7',
                       p.relative_to(BUNDLE).as_posix()),
    )
    with open(archive, 'wb') as raw:
        with gzip.GzipFile(fileobj=raw, mode='wb', mtime=0) as gz:
            with tarfile.open(fileobj=gz, mode='w') as tar:
                for item in entries:
                    info = tar.gettarinfo(str(item), arcname=item.relative_to(BUNDLE).as_posix())
                    info.mtime = 0
                    info.uid = 0
                    info.gid = 0
                    info.uname = ''
                    info.gname = ''
                    if item.is_symlink():
                        info.type = tarfile.SYMTYPE
                        info.linkname = os.readlink(item)
                        tar.addfile(info)
                    else:
                        with open(item, 'rb') as fh:
                            tar.addfile(info, fh)
    data = archive.read_bytes()
    digest = hashlib.sha256(data).hexdigest()
    import tempfile
    with tempfile.NamedTemporaryFile(dir=OUT, delete=False) as tmp:
        tmp.write(data)
        tmp_path = tmp.name
    try:
        sig = subprocess.run(
            ['openssl', 'pkeyutl', '-sign', '-rawin', '-in', tmp_path,
             '-inkey', str(KEY)],
            check=True, stdout=subprocess.PIPE,
        ).stdout.hex()
    finally:
        Path(tmp_path).unlink(missing_ok=True)

    # 若上一版本基准可用，生成纯 Dart 块级增量补丁并同样签名。
    delta_obj = None
    if base_archive.exists() and base_version_file.exists():
        from_version = base_version_file.read_text(encoding='utf-8').strip()
        patch_file = OUT / 'delta.bin'
        dart = ROOT / 'sdk' / 'flutter' / 'bin' / 'cache' / 'dart-sdk' / 'bin' / 'dart'
        if not dart.exists():
            dart = Path(os.environ.get('DART_BIN', 'dart'))
        made = subprocess.run(
            [str(dart), 'run', 'tool/make_delta.dart',
             str(base_archive), str(archive), str(patch_file)],
            cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        )
        if made.returncode == 0 and patch_file.exists():
            pdata = patch_file.read_bytes()
            with tempfile.NamedTemporaryFile(dir=OUT, delete=False) as tmp:
                tmp.write(pdata)
                tmp_path = tmp.name
            try:
                psig = subprocess.run(
                    ['openssl', 'pkeyutl', '-sign', '-rawin', '-in', tmp_path,
                     '-inkey', str(KEY)],
                    check=True, stdout=subprocess.PIPE,
                ).stdout.hex()
            finally:
                Path(tmp_path).unlink(missing_ok=True)
            delta_obj = {
                'fromVersion': from_version,
                'url': f'{BASE}/delta.bin',
                'size': len(pdata),
                'sha256': hashlib.sha256(pdata).hexdigest(),
                'signature': psig,
            }

    manifest = {
        'version': version(),
        'releasedAt': None,
        'notes': '本地自建发布服务测试包（已通过 SHA-256 与 Ed25519 校验）',
        'keyId': KEY_ID,
        'artifacts': [{
            'platform': 'linux',
            'arch': 'x64',
            'url': f'{BASE}/archive7-bundle.tar.gz',
            'size': len(data),
            'sha256': digest,
            'signature': sig,
            'format': 'tar.gz',
            **({'delta': delta_obj} if delta_obj else {}),
        }],
    }
    (OUT / 'latest.json').write_text(
        json.dumps(manifest, ensure_ascii=False, indent=2), encoding='utf-8')

    presets = {
        'schema': 2,
        'publisher': 'ARCHIVE 7 本地市场',
        'categories': {'backup': '备份归档', 'media': '媒体'},
        'presets': [
            {'id': 'local-source', 'name': '源码归档', 'description': '7z L6，保留目录结构',
             'format': '7z', 'level': 6, 'category': 'backup', 'version': '1.0.0',
             'tags': ['7z', 'LZMA2']},
            {'id': 'local-photo', 'name': '照片备份', 'description': 'zip L3，通用无损',
             'format': 'zip', 'level': 3, 'category': 'media', 'version': '1.0.0',
             'tags': ['ZIP', '无损']},
            {'id': 'local-secret', 'name': '机密文档', 'description': '7z L9，AES-256 且隐藏文件名',
             'format': '7z', 'level': 9, 'category': 'backup', 'version': '1.0.0',
             'encryptContent': True, 'encryptNames': True, 'tags': ['AES-256']},
        ],
    }
    (OUT / 'presets.json').write_text(
        json.dumps(presets, ensure_ascii=False, indent=2), encoding='utf-8')

    dart = ROOT / 'sdk' / 'flutter' / 'bin' / 'cache' / 'dart-sdk' / 'bin' / 'dart'
    if not dart.exists():
        dart = Path(os.environ.get('DART_BIN', 'dart'))
    subprocess.run(
        [str(dart), 'run', 'tool/market_sign.dart', str(OUT / 'presets.json')],
        cwd=ROOT, check=True,
    )
    print(f'已生成：{archive.name} ({len(data)} 字节, sha256={digest})')
    print(f'已生成：latest.json / presets.json（keyId={KEY_ID}）')


if __name__ == '__main__':
    main()
