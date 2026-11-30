"""Read, verify and back up regular archived source trees."""
import hashlib
import json
import os
from pathlib import Path
import re
import stat
from tempfile import TemporaryDirectory

MAX_BYTES = 16 * 1024 * 1024
MAX_ENTRIES = 2048
MAX_DEPTH = 32


def copy_genome(source: Path, dest: Path | None = None) -> str:
    """Copy regular source and return a digest of paths, contents and executable bits."""
    digest = hashlib.sha256()
    entries, total = 0, 0

    def visit(path, relative, depth):
        nonlocal entries, total
        entries += 1
        if entries > MAX_ENTRIES or depth > MAX_DEPTH:
            raise ValueError("genome has too many entries or is too deeply nested")
        info = path.lstat()
        target = dest / relative if dest is not None else None
        name = bytes(relative)
        if stat.S_ISDIR(info.st_mode):
            digest.update(b"D" + len(name).to_bytes(4, "big") + name)
            if target is not None:
                target.mkdir()
            with os.scandir(path) as directory:
                children = []
                for index, item in enumerate(directory):
                    if index >= MAX_ENTRIES:
                        raise ValueError("genome directory has too many entries")
                    if not item.name.startswith(".") and item.name != "__pycache__" and not item.name.endswith(".fasl"):
                        children.append(item.name)
            for child in sorted(children):
                visit(path / child, relative / child, depth + 1)
            return
        if depth == 0 or not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
            raise ValueError(f"not a regular genome entry: {relative}")
        if total + info.st_size > MAX_BYTES:
            raise ValueError("genome is too large")
        with path.open("rb") as stream:
            contents = stream.read(info.st_size + 1)
        if len(contents) != info.st_size:
            raise ValueError(f"genome changed while importing {relative}")
        total += len(contents)
        executable = bool(info.st_mode & 0o111)
        digest.update(b"X" if executable else b"F")
        digest.update(len(name).to_bytes(4, "big") + name + len(contents).to_bytes(8, "big"))
        digest.update(contents)
        if target is not None:
            target.write_bytes(contents)
            target.chmod(0o755 if executable else 0o644)

    visit(source, Path(), 0)
    return digest.hexdigest()


def checked_id(name):
    if not isinstance(name, str) or not re.fullmatch(r"seed|g[1-9][0-9]{0,11}-[a-z]", name):
        raise ValueError(f"invalid genome ID: {name!r}")
    return name


def read_record(path, name):
    if path.is_symlink() or path.parent.is_symlink():
        raise ValueError(f"linked genome record: {name}")
    record = json.loads(path.read_text(encoding="utf-8"))
    generation = 0 if name == "seed" else int(name[1:].partition("-")[0])
    if (not isinstance(record, dict) or record.get("id") != name or record.get("generation") != generation
            or not isinstance(record.get("digest"), str) or not re.fullmatch(r"[0-9a-f]{64}", record["digest"])):
        raise ValueError(f"invalid genome record: {name}")
    if record.get("parent") is not None:
        checked_id(record["parent"])
    return record


def copy_verified(source, record, dest=None):
    if (source.parent.is_symlink() or not (source / "load.lisp").is_file()
            or copy_genome(source, dest) != record["digest"]):
        raise ValueError(f"archived genome does not match its saved digest: {record['id']}")


def export_genome(archive, backups, name):
    """Stage only source and identity for human review before a Git commit."""
    name = checked_id(name)
    source = archive / name
    meta = read_record(source / "meta.json", name)
    record = {key: meta.get(key) for key in ("id", "parent", "generation", "digest")}
    index = backups / f"{name}.json"
    if (index.exists() or index.is_symlink()) and read_record(index, name) != record:
        raise ValueError(f"refusing to overwrite a different backup for {name}")
    body = backups / record["digest"]
    backups.mkdir(parents=True, exist_ok=True)
    with TemporaryDirectory(prefix=".export-", dir=backups) as temporary:
        pending = Path(temporary)
        if body.exists():
            copy_verified(source / "src", record)
            copy_verified(body / "src", record)
        else:
            (pending / "body").mkdir()
            copy_verified(source / "src", record, pending / "body/src")
            # Git drops empty directories; the genome digest includes them but ignores hidden markers.
            for directory, dirs, files in os.walk(pending / "body/src"):
                if not dirs and not files:
                    (Path(directory) / ".gitkeep").touch()
            (pending / "body").rename(body)
        manifest = pending / "record.json"
        manifest.write_text(json.dumps(record, indent=2) + "\n", encoding="utf-8")
        manifest.replace(index)
    return record


def import_genome(backups, archive, name):
    """Restore a Git-backed genome without replacing an existing local snapshot."""
    name = checked_id(name)
    record = read_record(backups / f"{name}.json", name)
    source = backups / record["digest"] / "src"
    dest = archive / name
    if dest.exists() or dest.is_symlink():
        raise FileExistsError(f"local archive already exists: {name}")
    with TemporaryDirectory(prefix=".restore-", dir=archive) as temporary:
        pending = Path(temporary)
        copy_verified(source, record, pending / "src")
        (pending / "meta.json").write_text(
            json.dumps({**record, "status": "seed" if name == "seed" else "restored"}, indent=2) + "\n",
            encoding="utf-8")
        pending.rename(dest)
    return record
