"""Import a stopped organism's visible source without following links."""
import hashlib
import os
from pathlib import Path
import stat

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
