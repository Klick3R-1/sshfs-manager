"""Textual input validators for the Add mount form."""

from __future__ import annotations

import os
import re
from pathlib import Path

from textual.validation import ValidationResult, Validator


def expand_local_path(value: str) -> Path:
    """Expand ~ and $VARS and make the path absolute (relative to cwd)."""
    return Path(os.path.expandvars(os.path.expanduser(value.strip()))).absolute()


_NAME_MAX = 100


def looks_like_path(value: str) -> bool:
    value = value.strip()
    return "/" in value or value.startswith("~")


def normalize_mount_name(value: str) -> str:
    """Turn free text — including a path like ~/Data/projects/app — into a
    name usable as a systemd unit instance, config file and directory name.

    The home prefix is dropped, path separators and other unsupported
    characters become "-", and leading dots/dashes are stripped:
    "~/projects/example.org/app" → "projects-example.org-app".
    """
    name = value.strip()
    home = str(Path.home())
    if name in ("~", home):
        name = Path(home).name
    elif name.startswith("~/"):
        name = name[2:]
    elif name.startswith(home + "/"):
        name = name[len(home) + 1:]
    name = re.sub(r"[^A-Za-z0-9._-]+", "-", name)
    name = re.sub(r"-{2,}", "-", name).strip("-.")
    return name[:_NAME_MAX].rstrip("-.")


class MountNameValidator(Validator):
    """Any text that normalizes to a non-empty mount name."""

    def validate(self, value: str) -> ValidationResult:
        if not value.strip():
            return self.failure("Required")
        if not normalize_mount_name(value):
            return self.failure("Needs at least one letter or digit")
        return self.success()


class AbsolutePathValidator(Validator):
    def validate(self, value: str) -> ValidationResult:
        if not value:
            return self.failure("Required")
        if not value.startswith("/"):
            return self.failure("Must be an absolute path")
        return self.success()


class OptionalPortValidator(Validator):
    """Blank (use the default port) or an integer in 1–65535."""

    def validate(self, value: str) -> ValidationResult:
        if not value.strip():
            return self.success()
        try:
            if 1 <= int(value) <= 65535:
                return self.success()
        except ValueError:
            pass
        return self.failure("Must be blank or a port number (1-65535)")


class LocalDirValidator(Validator):
    """An existing local directory; ~, $VARS and relative paths are accepted."""

    def validate(self, value: str) -> ValidationResult:
        if not value.strip():
            return self.failure("Required")
        path = expand_local_path(value)
        if not path.exists():
            return self.failure(f"{path} does not exist")
        if not path.is_dir():
            return self.failure(f"{path} is not a directory")
        return self.success()


class OptionalKeyFileValidator(Validator):
    """Blank (default keys / agent) or an existing private key file."""

    def validate(self, value: str) -> ValidationResult:
        if not value.strip():
            return self.success()
        path = expand_local_path(value)
        if not path.is_file():
            return self.failure(f"{path} is not a file")
        if not os.access(path, os.R_OK):
            return self.failure(f"{path} is not readable")
        return self.success()


class PositiveIntValidator(Validator):
    def __init__(self, minimum: int = 1) -> None:
        super().__init__()
        self.minimum = minimum

    def validate(self, value: str) -> ValidationResult:
        try:
            if int(value) < self.minimum:
                return self.failure(f"Must be >= {self.minimum}")
            return self.success()
        except ValueError:
            return self.failure("Must be an integer")
