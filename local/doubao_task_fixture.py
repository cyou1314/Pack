"""Unregistered fixture for the public Doubao CLI's one-shot task shape.

NativeDoubaoAccountDetection.canDispatch remains false. Nothing here resolves
or starts an executable, accesses account state, or publishes to Pack. The
scope and response IDs are Pack-side fixture metadata, never CLI arguments or
a documented provider receipt. A working directory is not a sandbox.
"""

from dataclasses import dataclass
from enum import Enum
from pathlib import PurePosixPath
from uuid import UUID, uuid4


@dataclass(frozen=True)
class Scope:
    profile_id: UUID
    provider: str
    mode: str
    workspace: PurePosixPath
    workspace_lease: UUID
    room_id: int
    room_name: str
    hub_url: str
    room_generation: int
    client_generation: int


@dataclass(frozen=True)
class Invocation:
    id: UUID
    cwd: PurePosixPath
    arguments: tuple[str, str]


@dataclass(frozen=True)
class Preview:
    id: UUID
    scope: Scope
    text: str


class End(Enum):
    CANCELLED = "cancelled"
    FAILED = "failed"
    UNCERTAIN = "uncertain"
    DISCARDED = "discarded"


def _plain(text: str, limit: int) -> bool:
    if not isinstance(text, str) or not text.strip():
        return False
    try:
        size = len(text.encode("utf-8"))
    except UnicodeError:
        return False
    return size <= limit and all(
        char in "\t\n" or (ord(char) >= 32 and not 127 <= ord(char) <= 159)
        for char in text
    )


class DoubaoTaskFixture:
    """Serialize calls from one fixture owner. Each instance accepts one task."""

    def __init__(self, selected: Scope, prompt: str):
        if (selected.provider != "doubao" or selected.mode != "nativeAccount"
                or not isinstance(selected.profile_id, UUID)
                or not isinstance(selected.workspace_lease, UUID)
                or not isinstance(selected.workspace, PurePosixPath)
                or selected.workspace.root != "/" or selected.workspace == PurePosixPath("/")
                or ".." in selected.workspace.parts or not _plain(str(selected.workspace), 4096)
                or "\t" in str(selected.workspace) or "\n" in str(selected.workspace)
                or type(selected.room_id) is not int or selected.room_id <= 0
                or not _plain(selected.room_name, 256) or not _plain(selected.hub_url, 4096)
                or any(type(generation) is not int or generation < 0 for generation in
                       (selected.room_generation, selected.client_generation))
                or not _plain(prompt, 4096) or prompt.lstrip().startswith("-")):
            raise ValueError("Invalid synthetic Doubao task selection")
        self._scope = selected
        self._prompt = prompt
        self._attempt: UUID | None = None
        self._preview: Preview | None = None
        self._closed = False
        self._end: End | None = None

    @property
    def end(self) -> End | None:
        return self._end

    def start(self, current: Scope, *, synthetic: bool = False,
              approved: bool = False) -> Invocation | None:
        if self._closed or self._attempt is not None:
            return None
        if current != self._scope:
            self._stop(End.DISCARDED)
            return None
        if synthetic is not True or approved is not True:
            return None
        self._attempt = uuid4()
        return Invocation(self._attempt, self._scope.workspace, ("-p", self._prompt))

    def context_changed(self, current: Scope | None) -> None:
        if current != self._scope:
            self.cancel()

    def cancel(self) -> None:
        if self._closed:
            return
        if self._preview is not None:
            self._stop(End.DISCARDED)
        else:
            self._stop(End.UNCERTAIN if self._attempt is not None else End.CANCELLED)

    def finish(self, current: Scope, *, attempt_id: UUID, exit_code: int | None,
               stdout: bytes) -> Preview | None:
        if self._closed or self._attempt is None:
            return None
        if current != self._scope:
            self.cancel()
            return None
        if attempt_id != self._attempt or self._preview is not None:
            return None
        if type(exit_code) is int and exit_code > 0:
            self._stop(End.FAILED)
            return None
        if (type(exit_code) is not int or exit_code != 0 or not isinstance(stdout, bytes)
                or len(stdout) > 16_384):
            self._stop(End.UNCERTAIN)
            return None
        try:
            text = stdout.decode("utf-8")
        except UnicodeError:
            self._stop(End.UNCERTAIN)
            return None
        if not _plain(text, 16_384):
            self._stop(End.UNCERTAIN)
            return None
        self._preview = Preview(uuid4(), self._scope, text)
        return self._preview

    def confirm(self, current: Scope, preview_id: UUID) -> Preview | None:
        if self._closed:
            return None
        if current != self._scope:
            self.cancel()
            return None
        if self._preview is None or self._preview.id != preview_id:
            return None
        preview = self._preview
        self._stop(None)
        return preview

    def _stop(self, end: End | None) -> None:
        self._closed = True
        self._end = end
        self._preview = None
