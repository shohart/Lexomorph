"""The personal speech model, received from the device that learns.

One device of the account trains the two small layers of GigaAM v3 on the
user's dictations (macOS for now); this one only fetches the result through
the account and puts it next to its own copy of the encoder. Nothing is
recorded here. Format and roles: docs/specs/personal-model-learning-spec.md §8,
``PersonalModelSync.swift`` writes the files.

Every received model gets a folder of its own, named after its checksum: the
host keeps the files of the running one open, and Windows would not let them
be replaced.
"""

from __future__ import annotations

import hashlib
import json
import os
import shutil
from pathlib import Path
from typing import Callable, Optional

from . import onnx_models
from .logging_setup import get as get_logger

log = get_logger("personal_model")

BASE_MODEL_ID = onnx_models.GIGAAM_V3_MODEL_ID
MAGIC = b"LXPM1\n"
MAX_BYTES = 16 << 20


class PackageError(ValueError):
    """The received file is damaged or is not ours."""


def unpack(data: bytes) -> tuple[dict, bytes, bytes]:
    """``(header, decoder, joiner)``, checked."""
    end = data.find(b"\n", len(MAGIC))
    if len(data) > MAX_BYTES or not data.startswith(MAGIC) or end < 0:
        raise PackageError("not a personal model")
    try:
        header = json.loads(data[len(MAGIC):end])
        sizes = [int(header[role]["size"]) for role in ("decoder", "joiner")]
        digests = [header[role]["sha256"] for role in ("decoder", "joiner")]
        base = header["base"]
    except (ValueError, KeyError, TypeError) as exc:
        raise PackageError("unreadable header") from exc
    body = data[end + 1:]
    if min(sizes) < 0 or sum(sizes) != len(body) or not isinstance(base, str):
        raise PackageError("wrong size")
    parts = body[:sizes[0]], body[sizes[0]:]
    if [hashlib.sha256(part).hexdigest() for part in parts] != digests:
        raise PackageError("checksum mismatch")
    return header, parts[0], parts[1]


def _manifest(directory: Path) -> dict:
    try:
        document = json.loads((directory / "manifest.json").read_text(encoding="utf-8"))
        return document if isinstance(document, dict) else {}
    except (OSError, ValueError):
        return {}


def base_directory() -> Path:
    return onnx_models.model_directory(BASE_MODEL_ID)


def directory_for(sha256: str) -> Path:
    base = base_directory()
    return base.with_name(f"{base.name}-personal-{sha256[:12]}")


def install(data: bytes, sha256: str) -> Path:
    """A complete model folder: this device's encoder, the received layers."""
    if hashlib.sha256(data).hexdigest() != sha256:
        raise PackageError("checksum mismatch")
    header, decoder, joiner = unpack(data)
    base, target = base_directory(), directory_for(sha256)
    manifest = _manifest(base)
    if not manifest or manifest.get("revision") != header["base"]:
        raise PackageError("trained from another revision of the model")
    incoming = target.with_name(target.name + ".tmp")
    shutil.rmtree(incoming, ignore_errors=True)
    incoming.mkdir(parents=True)
    try:
        for role, entry in manifest["files"].items():
            if role in ("decoder", "joiner") or "path" not in entry:  # bundled with the app
                continue
            onnx_models._check_relative(entry["path"])
            try:
                os.link(base / entry["path"], incoming / entry["path"])
            except OSError:  # another file system: a second copy
                shutil.copyfile(base / entry["path"], incoming / entry["path"])
        for role, name, content in (("decoder", "decoder.onnx", decoder), ("joiner", "joint.onnx", joiner)):
            (incoming / name).write_bytes(content)
            manifest["files"][role] = {"path": name, "size": len(content),
                                       "sha256": hashlib.sha256(content).hexdigest()}
        manifest["personal"] = {"lessons": header.get("lessons", 0),
                                "created_at": header.get("createdAt", ""), "received": True}
        (incoming / "manifest.json").write_text(
            json.dumps(manifest, ensure_ascii=False, indent=1), encoding="utf-8")
        shutil.rmtree(target, ignore_errors=True)
        os.replace(incoming, target)
    finally:
        shutil.rmtree(incoming, ignore_errors=True)
    return target


def active_directory(settings) -> Optional[Path]:
    """The personal model to load, or None for the original one."""
    sha256 = settings.personal_model_sha256
    if not settings.personal_model_receive or not sha256:
        return None
    directory = directory_for(sha256)
    mine = _manifest(directory)
    if not mine.get("personal") or mine.get("revision") != _manifest(base_directory()).get("revision"):
        return None
    return directory


def remove_unused(settings) -> None:
    """Drop the folders no longer in use; one still open goes next time."""
    keep = directory_for(settings.personal_model_sha256).name if settings.personal_model_sha256 else ""
    base = base_directory()
    for folder in base.parent.glob(base.name + "-personal-*"):
        if folder.name != keep:
            shutil.rmtree(folder, ignore_errors=True)


class PersonalModelSync:
    """Runs at the end of each account sync pass."""

    def __init__(self, settings, on_changed: Callable[[], None]) -> None:
        self._settings = settings
        self._on_changed = on_changed

    def run(self, get: Callable[[str], bytes]) -> None:
        """``get(path)`` fetches from the account's server."""
        settings = self._settings
        if not settings.personal_model_receive:
            return
        state = json.loads(get("/v1/speech-model"))
        learner, model = state.get("learner") or {}, state.get("model")
        name = str(learner.get("name") or "")
        if name != settings.personal_model_learner_name:
            settings.update_runtime({"personal_model_learner_name": name})
        current = settings.personal_model_sha256
        if model is None:
            if current:
                log.info("Personal model: withdrawn by the learning device")
                self._switch("")
            return
        sha256 = str(model.get("sha256") or "")
        if sha256 == current and directory_for(sha256).is_dir():
            return
        if _manifest(base_directory()).get("revision") != model.get("base"):
            return  # GigaAM v3 is not installed here, or is another revision
        directory = install(get("/v1/speech-model/file"), sha256)
        log.info("Personal model: received into %s", directory.name)
        self._switch(sha256)

    def _switch(self, sha256: str) -> None:
        self._settings.update_runtime({"personal_model_sha256": sha256})
        self._on_changed()
