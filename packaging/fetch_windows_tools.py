#!/usr/bin/env python3
"""Fetch, verify, and assemble pinned ARCHIVE 7 Windows sidecar tools."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import time
import urllib.parse
import urllib.request
import zipfile

ROOT = Path(__file__).resolve().parent.parent
LOCK_PATH = Path(__file__).with_name("windows_tools.lock.json")
MANIFEST = ".a7-windows-tools.json"
SWAP_JOURNAL = ".a7-windows-tools-swap.json"


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def safe_member(name: str) -> bool:
    if not name or "\x00" in name or "\\" in name:
        return False
    normalized = name.replace("\\", "/")
    path = PurePosixPath(normalized)
    return (
        not path.is_absolute()
        and not re.match(r"^[A-Za-z]:", normalized)
        and ".." not in path.parts
    )


def glob_regex(pattern: str) -> re.Pattern[str]:
    parts = []
    index = 0
    while index < len(pattern):
        char = pattern[index]
        if char == "*":
            if index + 1 < len(pattern) and pattern[index + 1] == "*":
                parts.append(".*")
                index += 2
            else:
                parts.append("[^/]*")
                index += 1
        elif char == "?":
            parts.append("[^/]")
            index += 1
        else:
            parts.append(re.escape(char))
            index += 1
    return re.compile("^" + "".join(parts) + "$")


def download(artifact: dict, cache: Path, offline: bool) -> Path:
    url = urllib.parse.urlparse(artifact["url"])
    if url.scheme != "https":
        raise RuntimeError(f"{artifact['id']}: only HTTPS downloads are allowed")
    downloads = cache / "downloads"
    downloads.mkdir(parents=True, exist_ok=True)
    filename = PurePosixPath(url.path).name
    if not filename:
        raise RuntimeError(f"{artifact['id']}: download URL has no filename")
    target = downloads / f"{artifact['id']}-{filename}"
    if not target.exists():
        if offline:
            raise RuntimeError(f"{artifact['id']}: cached download is missing")
        temporary = target.with_suffix(target.suffix + ".part")
        last_error = None
        for attempt in range(3):
            try:
                request = urllib.request.Request(
                    artifact["url"],
                    headers={"User-Agent": "ARCHIVE7-Windows-Toolchain"},
                )
                with urllib.request.urlopen(request, timeout=120) as response, temporary.open(
                    "wb"
                ) as output:
                    shutil.copyfileobj(response, output, length=1024 * 1024)
                temporary.replace(target)
                last_error = None
                break
            except Exception as error:
                last_error = error
                temporary.unlink(missing_ok=True)
                if attempt < 2:
                    time.sleep(attempt + 1)
        if last_error is not None:
            raise RuntimeError(f"{artifact['id']}: download failed: {last_error}")
    actual = sha256_file(target)
    if actual != artifact["sha256"]:
        target.unlink(missing_ok=True)
        raise RuntimeError(
            f"{artifact['id']}: SHA-256 mismatch (expected {artifact['sha256']}, got {actual})"
        )
    return target


def run(command: list[str]) -> str:
    result = subprocess.run(command, capture_output=True, text=True, check=False)
    if result.returncode != 0:
        raise RuntimeError(
            f"command failed ({result.returncode}): {command[0]}\n{result.stderr.strip()}"
        )
    return result.stdout


def sevenzip_executable(staged_output: Path | None = None) -> str:
    if staged_output is not None:
        full = staged_output / "bootstrap" / "7z.exe"
        if full.exists():
            return str(full)
    for name in ("7z", "7zz"):
        executable = shutil.which(name)
        if executable:
            return executable
    if staged_output is not None:
        standalone = staged_output / "bin" / "7za.exe"
        if standalone.exists():
            return str(standalone)
    for name in ("7za",):
        executable = shutil.which(name)
        if executable:
            return executable
    if staged_output is not None:
        bootstrap = staged_output / "bootstrap" / "7zr.exe"
        if bootstrap.exists():
            return str(bootstrap)
    raise RuntimeError("7-Zip extraction requires 7z/7zz/7za or Windows 7zr.exe")


def list_7z(archive: Path, executable: str) -> list[str]:
    output = run([executable, "l", "-slt", "-ba", str(archive)])
    paths = []
    for line in output.splitlines():
        if line.startswith("Path = "):
            paths.append(line[7:].replace("\\", "/"))
        if line.startswith("Attributes = ") and re.search(
            r"(?:^|\s)l[rwxstST-]{9}(?:\s|$)", line
        ):
            raise RuntimeError(f"symbolic links are not allowed in {archive.name}")
    return paths


def extract_7z(archive: Path, destination: Path, executable: str) -> None:
    run([executable, "x", "-y", f"-o{destination}", str(archive)])


def extract_msi(archive: Path, destination: Path) -> None:
    if os.name != "nt":
        raise RuntimeError("MSI extraction requires Windows Installer")
    run([
        "msiexec.exe",
        "/a",
        str(archive),
        "/qn",
        "/norestart",
        f"TARGETDIR={destination}",
    ])


def list_tar(archive: Path) -> list[str]:
    return [line for line in run(["tar", "-tf", str(archive)]).splitlines() if line]


def validate_tar_members(archive: Path) -> None:
    for line in run(["tar", "-tvf", str(archive)]).splitlines():
        stripped = line.lstrip()
        if stripped and stripped[0] not in "-d":
            raise RuntimeError(
                f"links and special files are not allowed in {archive.name}: {stripped}"
            )


def extract_tar(archive: Path, destination: Path) -> None:
    run(["tar", "-xf", str(archive), "-C", str(destination)])


def extract_artifact(
    artifact: dict,
    archive: Path,
    destination: Path,
    staged_output: Path,
) -> None:
    archive_format = artifact["format"]
    if archive_format == "raw":
        shutil.copyfile(archive, destination / "payload")
        return
    if archive_format == "zip":
        with zipfile.ZipFile(archive) as handle:
            members = handle.infolist()
            for member in members:
                if not safe_member(member.filename):
                    raise RuntimeError(
                        f"{artifact['id']}: unsafe archive path {member.filename!r}"
                    )
                mode = member.external_attr >> 16
                if stat.S_ISLNK(mode):
                    raise RuntimeError(
                        f"{artifact['id']}: symbolic links are not allowed"
                    )
            handle.extractall(destination)
        return
    if archive_format == "7z":
        executable = sevenzip_executable(staged_output)
        members = list_7z(archive, executable)
        if any(not safe_member(member) for member in members):
            raise RuntimeError(f"{artifact['id']}: unsafe archive path")
        extract_7z(archive, destination, executable)
        return
    if archive_format == "msi":
        extract_msi(archive, destination)
        return
    if archive_format == "pkg":
        validate_tar_members(archive)
        members = list_tar(archive)
        if any(not safe_member(member) for member in members):
            raise RuntimeError(f"{artifact['id']}: unsafe archive path")
        extract_tar(archive, destination)
        return
    raise RuntimeError(f"{artifact['id']}: unsupported format {archive_format}")


def apply_rules(artifact: dict, extracted: Path, output: Path) -> list[str]:
    files = [
        path for path in extracted.rglob("*")
        if path.is_file() and not path.is_symlink()
    ]
    written = []
    for rule in artifact["rules"]:
        source = rule["from"]
        target = rule["to"]
        rule_type = rule["type"]
        if rule_type == "exact":
            matches = [path for path in files if path.relative_to(extracted).as_posix() == source]
        elif rule_type == "glob":
            pattern = glob_regex(source)
            matches = [
                path
                for path in files
                if pattern.fullmatch(path.relative_to(extracted).as_posix())
            ]
        elif rule_type == "tree":
            source_path = extracted / source
            matches = [
                path for path in source_path.rglob("*")
                if path.is_file() and not path.is_symlink()
            ] if source_path.is_dir() else []
        else:
            raise RuntimeError(f"{artifact['id']}: unsupported rule {rule_type}")
        if not matches:
            raise RuntimeError(f"{artifact['id']}: rule matched no files: {source}")
        for path in matches:
            relative = path.relative_to(extracted).as_posix()
            if rule_type == "tree":
                suffix = path.relative_to(extracted / source).as_posix()
                destination = output / target / suffix
            elif "*" in target:
                wildcard = glob_regex(source)
                match = wildcard.fullmatch(relative)
                if match is None or match.groups():
                    raise RuntimeError(f"{artifact['id']}: unsupported wildcard rule")
                destination = output / target.replace("*", path.name)
            else:
                destination = output / target
            if not safe_member(destination.relative_to(output).as_posix()):
                raise RuntimeError(f"{artifact['id']}: unsafe output path")
            destination.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(path, destination)
            written.append(destination.relative_to(output).as_posix())
    return written


def required_files() -> dict[str, str]:
    return {
        "bin/7za.exe": "sevenzip",
        "bin/syncthing.exe": "syncthing",
        "bin/syncthing.exe.sha256": "syncthing",
        "bin/wimlib-imagex.exe": "wimlib",
        "lib/wimlib/libwim-15.dll": "wimlib",
        "bin/pdftotext.exe": "poppler",
        "bin/pdftoppm.exe": "poppler",
        "lib/poppler/poppler.dll": "poppler",
        "bin/tesseract.exe": "tesseract",
        "lib/tesseract/libtesseract-5.dll": "tesseract",
        "tessdata/eng.traineddata": "tesseract",
        "bin/antiword.exe": "antiword",
        "bin/xorriso.exe": "xorriso",
        "bin/gcab.exe": "gcab",
        "lib/gcab/libgcab-1.0-0.dll": "gcab",
        "lib/gcab/libgio-2.0-0.dll": "gcab-glib2",
        "lib/gcab/libglib-2.0-0.dll": "gcab-glib2",
        "lib/gcab/zlib1.dll": "gcab-zlib",
        "lib/xorriso/msys-2.0.dll": "xorriso-msys2-runtime",
        "lib/xorriso/msys-ncursesw6.dll": "xorriso-ncurses",
        "share/antiword/UTF-8.txt": "antiword",
        "share/poppler/COPYING": "poppler",
    }


def recover_swap(output: Path) -> None:
    journal_path = output.parent / SWAP_JOURNAL
    if not journal_path.exists():
        return
    journal = json.loads(journal_path.read_text(encoding="utf-8"))
    recorded_output = Path(journal["output"]).resolve()
    if recorded_output != output.resolve():
        raise RuntimeError("Windows tool swap journal belongs to another output")
    backup = Path(journal["backup"])
    staging = Path(journal["staging"])
    for candidate in (backup, staging):
        if candidate.parent != output.parent or not candidate.name.startswith(
            output.name + "."
        ):
            raise RuntimeError("unsafe Windows tool swap journal path")
    if backup.exists() and not (backup / MANIFEST).is_file():
        raise RuntimeError("refusing to recover an unmanaged Windows tool backup")
    if not output.exists() and backup.exists():
        backup.rename(output)
    if staging.exists():
        shutil.rmtree(staging)
    if output.exists() and backup.exists():
        shutil.rmtree(backup)
    journal_path.unlink()


def check_output(output: Path, lock: dict) -> None:
    manifest_path = output / MANIFEST
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    expected_artifacts = [
        {key: artifact[key] for key in ("id", "version", "url", "sha256")}
        for artifact in lock["artifacts"]
    ]
    if manifest.get("artifacts") != expected_artifacts:
        raise RuntimeError("Windows tool manifest does not match the pinned lock")
    for relative, artifact_id in required_files().items():
        path = output / relative
        if not path.is_file():
            raise RuntimeError(f"missing required tool file: {relative}")
        expected = manifest["files"][relative]["sha256"]
        if sha256_file(path) != expected:
            raise RuntimeError(f"tool file hash mismatch: {relative}")
        if manifest["files"][relative]["artifact"] != artifact_id:
            raise RuntimeError(f"tool file provenance mismatch: {relative}")
    syncthing = output / "bin" / "syncthing.exe"
    sidecar = (output / "bin" / "syncthing.exe.sha256").read_text().strip()
    if sidecar.split()[0].lower() != sha256_file(syncthing):
        raise RuntimeError("Syncthing sidecar hash does not match syncthing.exe")


def assemble(lock: dict, cache: Path, output: Path, offline: bool) -> None:
    output = output.resolve()
    output.parent.mkdir(parents=True, exist_ok=True)
    recover_swap(output)
    staging = Path(tempfile.mkdtemp(prefix=output.name + ".new-", dir=output.parent))
    backup = output.with_name(output.name + ".old")
    provenance = {}
    try:
        for artifact in lock["artifacts"]:
            archive = download(artifact, cache, offline)
            extracted = staging / "extract" / artifact["id"]
            extracted.mkdir(parents=True)
            extract_artifact(artifact, archive, extracted, staging)
            for relative in apply_rules(artifact, extracted, staging):
                provenance[relative] = artifact["id"]
        syncthing = staging / "bin" / "syncthing.exe"
        syncthing_hash = sha256_file(syncthing)
        (staging / "bin" / "syncthing.exe.sha256").write_text(
            f"{syncthing_hash}  syncthing.exe\n", encoding="ascii"
        )
        provenance["bin/syncthing.exe.sha256"] = "syncthing"
        for artifact in lock["artifacts"]:
            source_url = artifact.get("sourceUrl")
            if source_url:
                relative = f"licenses/{artifact['id']}-SOURCE.txt"
                (staging / relative).write_text(
                    f"Binary: {artifact['url']}\nSource: {source_url}\n",
                    encoding="utf-8",
                )
                provenance[relative] = artifact["id"]
        shutil.rmtree(staging / "bootstrap", ignore_errors=True)
        shutil.rmtree(staging / "extract", ignore_errors=True)
        files = {}
        for path in sorted(staging.rglob("*")):
            if not path.is_file() or "extract" in path.relative_to(staging).parts:
                continue
            relative = path.relative_to(staging).as_posix()
            files[relative] = {
                "sha256": sha256_file(path),
                "artifact": provenance[relative],
            }
        manifest = {
            "schema": lock["schema"],
            "artifacts": [
                {key: artifact[key] for key in ("id", "version", "url", "sha256")}
                for artifact in lock["artifacts"]
            ],
            "files": files,
        }
        (staging / MANIFEST).write_text(
            json.dumps(manifest, ensure_ascii=False, indent=2, sort_keys=True) + "\n",
            encoding="utf-8",
        )
        check_output(staging, lock)
        shutil.rmtree(staging / "extract", ignore_errors=True)
        journal_path = output.parent / SWAP_JOURNAL
        journal_tmp = journal_path.with_suffix(".tmp")
        journal_tmp.write_text(
            json.dumps({
                "output": str(output),
                "backup": str(backup),
                "staging": str(staging),
            }),
            encoding="utf-8",
        )
        journal_tmp.replace(journal_path)
        if output.exists():
            if not (output / MANIFEST).is_file():
                raise RuntimeError(
                    f"refusing to replace unmanaged output directory: {output}"
                )
            if backup.exists():
                if not (backup / MANIFEST).is_file():
                    raise RuntimeError("refusing to replace an unmanaged tool backup")
                shutil.rmtree(backup)
            output.rename(backup)
        try:
            staging.rename(output)
        except Exception:
            if backup.exists() and not output.exists():
                backup.rename(output)
            raise
        if backup.exists():
            shutil.rmtree(backup)
        journal_path.unlink(missing_ok=True)
    finally:
        if staging.exists():
            shutil.rmtree(staging, ignore_errors=True)


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--cache", type=Path, default=ROOT / ".cache" / "windows-tools")
    parser.add_argument("--output", type=Path, default=ROOT / ".cache" / "windows-tools" / "root")
    parser.add_argument("--offline", action="store_true")
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    lock = json.loads(LOCK_PATH.read_text(encoding="utf-8"))
    if lock.get("schema") != 1:
        raise RuntimeError("unsupported Windows tools lock schema")
    if args.check:
        recover_swap(args.output.resolve())
        check_output(args.output, lock)
        print(f"Windows tools verified: {args.output}")
        return 0
    assemble(lock, args.cache, args.output, args.offline)
    check_output(args.output, lock)
    print(f"Windows tools assembled: {args.output}")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except Exception as error:
        print(f"windows tools: {error}", file=sys.stderr)
        raise SystemExit(1)
