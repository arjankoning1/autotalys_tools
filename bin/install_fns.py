#!/usr/bin/env python3
"""Install only the original CoNDERC FNS measurements, decks and spectra.

No FISPACT calculations, TENDL-2017 calculated results, or OpenMC installation
are needed. The future OpenMC depletion adapter reads the preserved source data.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import urllib.request
import zipfile

URL = "https://nds.iaea.org/conderc/fusion/files/fns.zip"
ARCHIVE_SHA256 = "ba1dd6cb150a4aa3e0d81461054aec7d415ef19d946aba8b9886b31de218252d"
LIMIT = 64 * 1024 * 1024
MEMBER_LIMIT = 1024 * 1024
BASE = Path("jade_open_benchmarks")
INPUTS = BASE / "inputs/FNS-DecayHeat"
EXPERIMENTS = BASE / "exp_results/FNS-DecayHeat"
MANIFEST = INPUTS / "conderc_manifest.json"
SCHEMA = "conderc-fns-source-2"


def sha(data):
    return hashlib.sha256(data).hexdigest()


def read_archive(path, expected):
    if path.stat().st_size > LIMIT:
        raise ValueError(f"Unexpectedly large archive: {path}")
    if sha(path.read_bytes()) != expected:
        raise ValueError("CoNDERC archive SHA256 differs from the expected version; review before changing the pinned hash.")


def download(path):
    request = urllib.request.Request(URL, headers={"User-Agent": "AUTOTALYS FNS dataset installer/1.0"})
    try:
        with urllib.request.urlopen(request, timeout=60) as source, path.open("wb") as target:
            size = 0
            while True:
                block = source.read(1024 * 1024)
                if not block:
                    break
                size += len(block)
                if size > LIMIT:
                    raise ValueError("CoNDERC download exceeds size limit")
                target.write(block)
    except Exception as exc:
        raise RuntimeError(f"Download failed: {exc}. Download {URL} manually and set FNS_ARCHIVE=/path/to/fns.zip.") from exc


def collect(archive):
    """Return exact bytes for each paired input and measurement. Never extract ZIP paths."""
    payload = {}
    cases = []
    with zipfile.ZipFile(archive) as source:
        entries = source.namelist()
        if len(entries) != len(set(entries)):
            raise ValueError("Duplicate archive member names")
        names = set(entries)

        def member(name):
            info = source.getinfo(name)
            if info.is_dir() or info.file_size < 1 or info.file_size > MEMBER_LIMIT:
                raise ValueError(f"Invalid source member size: {name}")
            return source.read(info)

        for measurement in sorted(n for n in names if n.startswith("fns/") and n.endswith(".exp")):
            match = re.fullmatch(r"fns/([A-Za-z0-9_+.-]+)/([0-9]{4})exp_([A-Za-z0-9]+)\.exp", measurement)
            if not match:
                raise ValueError(f"Unrecognized experimental member: {measurement}")
            material, year, irradiation = match.groups()
            if material in (".", ".."):
                raise ValueError(f"Invalid material name: {material}")
            case = f"{material}-{year}-{irradiation}"
            prefix = f"fns/{material}/{year}exp_{irradiation}"
            deck = f"fns/{material}/TENDL-2017_{year}exp_{irradiation}.i"
            flux = prefix + "_fluxes"
            selection = {
                INPUTS / case / "conderc" / f"input_{year}exp_{irradiation}.i": deck,
                INPUTS / case / "conderc" / Path(flux).name: flux,
                EXPERIMENTS / f"{case} Decay heat.exp": measurement,
            }
            record = {"case": case, "files": []}
            for destination, original in selection.items():
                if destination in payload:
                    raise ValueError(f"Duplicate destination: {destination}")
                if original not in names:
                    raise ValueError(f"Missing companion source for {case}: {original}")
                data = member(original)
                payload[destination] = data
                record["files"].append({"path": destination.as_posix(),
                                        "source_member": original, "sha256": sha(data)})
            cases.append(record)
    if not cases:
        raise ValueError("No CoNDERC FNS experimental cases found")
    return payload, cases


def valid_path(repo, relative):
    path = repo / relative
    if not path.resolve().is_relative_to(repo):
        raise ValueError(f"Destination escapes repository: {path}")
    return path


def verify_existing(repo, payload):
    """Do not modify existing upstream data or local changes."""
    for relative, data in payload.items():
        path = valid_path(repo, relative)
        if path.exists() or path.is_symlink():
            if path.is_symlink() or not path.is_file() or path.read_bytes() != data:
                raise ValueError(f"Refusing to overwrite an existing different file: {path}")


def install_files(repo, payload):
    verify_existing(repo, payload)
    for relative, data in payload.items():
        path = valid_path(repo, relative)
        if path.exists():
            continue
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open("xb") as target:
            target.write(data)


def local_excludes(repo, relative_paths):
    """Ignore only generated local files, never a whole benchmark directory."""
    result = subprocess.run(["git", "-C", str(repo), "rev-parse", "--show-toplevel"],
                            capture_output=True, text=True)
    if result.returncode or Path(result.stdout.strip()).resolve() != repo:
        return
    tracked = set(subprocess.check_output(
        ["git", "-C", str(repo), "ls-files", "-z"]).decode().split("\0"))
    exclusion = subprocess.check_output(
        ["git", "-C", str(repo), "rev-parse", "--git-path", "info/exclude"], text=True).strip()
    path = repo / exclusion
    original = path.read_text() if path.exists() else ""
    existing = set(original.splitlines())
    lines = []
    for relative in sorted(relative_paths, key=str):
        name = relative.as_posix()
        if name not in tracked and "/" + name not in existing:
            # Generated relative names are safe ASCII with internal spaces only.
            lines.append("/" + name)
    if lines:
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open("a", encoding="utf-8") as f:
            if original and not original.endswith("\n"):
                f.write("\n")
            f.write("\n# AUTOTALYS local CoNDERC FNS data\n" + "\n".join(lines) + "\n")


def already_installed(repo, expected):
    path = repo / MANIFEST
    if not path.is_file():
        return None
    data = json.loads(path.read_text())
    if data.get("archive_sha256") != expected or not data.get("cases"):
        return None
    paths = [MANIFEST]
    for case in data["cases"]:
        for item in case["files"]:
            relative = Path(item["path"])
            p = valid_path(repo, relative)
            if not p.is_file() or sha(p.read_bytes()) != item["sha256"]:
                return None
            paths.append(relative)
    return data, paths


def migrate_v1(repo, expected, track):
    """Rename verified old local generated files; never edit a tracked file.

    A fresh install does not need migration. If v1 was already installed, use
    its verified original source bytes and update just the local manifest.
    """
    previous = already_installed(repo, expected)
    if not previous or previous[0].get("schema") != "conderc-fns-source-1":
        return False
    data, _ = previous
    git_root = subprocess.check_output(
        ["git", "-C", str(repo), "rev-parse", "--show-toplevel"], text=True).strip()
    if Path(git_root).resolve() != repo or (repo / MANIFEST).is_symlink():
        raise ValueError("Migration requires the actual Git checkout and a local regular manifest.")
    tracked = set(subprocess.check_output(
        ["git", "-C", str(repo), "ls-files", "-z"]).decode().split("\0"))
    if MANIFEST.as_posix() in tracked:
        raise ValueError("The old manifest is tracked in Git; rename and review the files in an upstream change instead.")
    payload = {}
    obsolete = []
    for case in data["cases"]:
        for item in case["files"]:
            old = Path(item["path"])
            original = Path(item["source_member"]).name
            if old.name == "input.i":
                if not re.fullmatch(r"TENDL-2017_[0-9]{4}exp_[A-Za-z0-9]+\.i", original):
                    raise ValueError(f"Unexpected v1 input source: {original}")
                new = old.with_name(original.replace("TENDL-2017_", "input_", 1))
            elif old.name == "fluxes":
                if not re.fullmatch(r"[0-9]{4}exp_[A-Za-z0-9]+_fluxes", original):
                    raise ValueError(f"Unexpected v1 flux source: {original}")
                new = old.with_name(original)
            else:
                continue
            if old.as_posix() in tracked:
                raise ValueError(f"The old input is tracked in Git; not renaming: {old}")
            old_path = valid_path(repo, old)
            if old_path.is_symlink() or new in payload:
                raise ValueError(f"Unexpected symlink or duplicate v1 destination: {old}")
            payload[new] = old_path.read_bytes()
            if sha(payload[new]) != item["sha256"]:
                raise ValueError(f"Changed old generated file: {old}")
            obsolete.append((old, item["sha256"]))
            item["path"] = new.as_posix()
    verify_existing(repo, payload)
    if not track:
        local_excludes(repo, [*payload, MANIFEST])
    install_files(repo, payload)
    data["schema"] = SCHEMA
    data["preferred_for_autotalys"] = True
    manifest = valid_path(repo, MANIFEST)
    with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=manifest.parent,
                                     prefix=".conderc-manifest-", delete=False) as temp:
        temp.write(json.dumps(data, indent=2) + "\n")
        temp_path = Path(temp.name)
    os.replace(temp_path, manifest)
    for old, digest in obsolete:
        path = valid_path(repo, old)
        if path.is_file() and not path.is_symlink() and sha(path.read_bytes()) == digest:
            path.unlink()
    print(f"CoNDERC FNS: migrated {len(data['cases'])} verified local cases to experiment-specific filenames")
    return True


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("repository", type=Path, help="Local IAEA open-benchmarks checkout")
    parser.add_argument("--archive", type=Path, default=os.environ.get("FNS_ARCHIVE"),
                        help="Previously downloaded fns.zip (otherwise download temporarily)")
    parser.add_argument("--sha256", default=ARCHIVE_SHA256,
                        help="Expected archive SHA256; change only for a reviewed new release")
    parser.add_argument("--track", action="store_true",
                        help="Leave files visible to Git, for contributing them upstream")
    args = parser.parse_args()
    repo = args.repository.expanduser().resolve()
    if not (repo / BASE / "inputs").is_dir():
        parser.error(f"Not an IAEA open-benchmarks checkout: {repo}")
    if not re.fullmatch(r"[a-fA-F0-9]{64}", args.sha256):
        parser.error("Expected SHA256 must contain exactly 64 hexadecimal digits")
    expected = args.sha256.lower()
    if args.archive is not None:
        read_archive(args.archive.expanduser().resolve(), expected)
    if migrate_v1(repo, expected, args.track):
        return
    if args.archive is None:
        previous = already_installed(repo, expected)
        if previous and previous[0].get("schema") == SCHEMA:
            data, paths = previous
            if not args.track:
                local_excludes(repo, paths)
            print(f"CoNDERC FNS: {len(data['cases'])} cases already installed and verified")
            return
    with tempfile.TemporaryDirectory(prefix="autotalys-fns-") as directory:
        archive = args.archive.expanduser().resolve() if args.archive else Path(directory) / "fns.zip"
        if args.archive is None:
            download(archive)
        read_archive(archive, expected)
        payload, cases = collect(archive)
    manifest = {"schema": SCHEMA, "archive_url": URL,
                "archive_sha256": expected,
                "source_data_only": True, "preferred_for_autotalys": True, "cases": cases}
    payload[MANIFEST] = (json.dumps(manifest, indent=2) + "\n").encode()
    verify_existing(repo, payload)
    # List the exact prospective files before installation so a partial local
    # installation never makes the checkout look like an edited source tree.
    if not args.track:
        local_excludes(repo, payload)
    install_files(repo, payload)
    print(f"CoNDERC FNS: installed {len(cases)} cases, {3*len(cases)} original data files")
    if expected == ARCHIVE_SHA256 and len(cases) != 132:
        print("WARNING: case count differs from the published 132-case benchmark; review the manifest.", file=sys.stderr)


if __name__ == "__main__":
    try:
        main()
    except Exception as exc:
        print(f"FNS installation error: {exc}", file=sys.stderr)
        sys.exit(1)
