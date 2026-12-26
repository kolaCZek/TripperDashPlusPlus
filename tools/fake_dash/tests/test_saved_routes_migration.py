"""The saved-route library: one file per route, and the take-over of the single
UserDefaults value that builds up to 2.0.0 (2) kept.

`Library` mirrors `SavedRoutesStore` (load / takeOverV1 / write / add / remove)
on real files, so a crash or a full disk can be put between any two writes; the
Swift side runs the same cases in `SavedRoutesStorageTests`. The guards at the
end pin the mirror to the source."""
import json
import uuid
from pathlib import Path

import pytest

from tests.swift_source import decl_body, strip_comments

APP = Path(__file__).resolve().parents[3] / "TripperDashPP"
MARKER = "v1-migrated.json"


class DiskFull(Exception):
    pass


class Killed(Exception):
    pass


class Disk:
    """Atomic writes; `fails(name, nth write)` may raise DiskFull or Killed."""

    def __init__(self, folder: Path):
        self.folder, self.writes, self.fails = folder, 0, lambda name, n: None

    def write(self, name: str, data: bytes) -> None:
        self.writes += 1
        self.fails(name, self.writes)
        (self.folder / name).write_bytes(data)


def _decode(data: bytes) -> list[dict]:
    """Route by route, like `SavedRoutesPayload.init(from:)`."""
    return [r for r in json.loads(data)["routes"] if isinstance(r.get("points"), list)]


class Library:
    def __init__(self, defaults: dict, disk: Disk):
        self.defaults, self.disk = defaults, disk
        self.routes: list[dict] = []
        self.pos: dict[str, int] = {}
        self.unsaved: set[str] = set()
        if self._load():
            self._take_over_v1()

    def _load(self) -> bool:
        all_read = True
        for f in self.disk.folder.glob("*.json"):
            try:
                data = f.read_bytes()
            except OSError:
                all_read = False
                continue
            if f.name == MARKER:
                continue
            try:
                stored = json.loads(data)
                self.pos[stored["route"]["id"]] = stored["position"]
                self.routes.append(stored["route"])
            except (ValueError, KeyError):
                pass    # stays on disk
        self._sort()
        return all_read

    def _sort(self) -> None:
        self.routes.sort(key=lambda r: self.pos[r["id"]])

    def _next(self) -> int:
        return max(self.pos.values(), default=-1) + 1

    def _write(self, r: dict) -> bool:
        try:
            self.disk.write(f"{r['id']}.json", json.dumps({"position": self.pos[r["id"]], "route": r}).encode())
            return True
        except DiskFull:
            return False

    def _take_over_v1(self) -> None:
        v1 = self.defaults.get("v1")
        marker = self.disk.folder / MARKER
        copy = marker.read_bytes() if marker.exists() else None
        if v1 is None or v1 == copy:
            return
        try:
            library = _decode(v1)
        except (ValueError, KeyError):
            return
        before = _decode(copy) if copy else []
        all_written = True
        for i, old in enumerate(library):
            if old in before:
                continue
            route = old
            here = next((r for r in self.routes if r["id"] == old["id"]), None)
            if here is not None:
                if copy is None or here == old:
                    continue
                same = ("name", "points")
                if any(r["id"] != old["id"] and all(r[k] == old[k] for k in same) for r in self.routes):
                    continue
                route = {**old, "id": str(uuid.uuid4())}
            f = self.disk.folder / f"{route['id']}.json"
            if f.exists():
                f.rename(f.with_name(f.name + ".unreadable"))
            self.pos[route["id"]] = i if copy is None else self._next()
            self.routes.append(route)
            if not self._write(route):
                self.unsaved.add(route["id"])
                all_written = False
        self._sort()
        if all_written:
            try:
                self.disk.write(MARKER, v1)
            except DiskFull:
                pass

    def _persist(self, rid: str) -> None:
        self.unsaved.add(rid)
        for r in self.routes:
            if r["id"] in self.unsaved and self._write(r):
                self.unsaved.discard(r["id"])

    def add(self, r: dict) -> None:
        self.pos[r["id"]] = self._next()
        self.routes.append(r)
        self._persist(r["id"])

    def rename(self, rid: str, name: str) -> None:
        for i, r in enumerate(self.routes):
            if r["id"] == rid:
                self.routes[i] = {**r, "name": name}
        self._persist(rid)

    def remove(self, rid: str) -> None:
        self.routes = [r for r in self.routes if r["id"] != rid]
        self.pos.pop(rid)
        (self.disk.folder / f"{rid}.json").unlink(missing_ok=True)

    @property
    def names(self) -> list[str]:
        return [r["name"] for r in self.routes]


def _route(name: str) -> dict:
    return {"id": str(uuid.uuid4()), "name": name, "points": [[50.0, 14.0], [50.1, 14.0]]}


def _v1(routes: list[dict]) -> bytes:
    return json.dumps({"schemaVersion": 1, "routes": routes}).encode()


@pytest.fixture
def lib():
    return [_route(n) for n in "CABD"]


def test_order_ids_and_the_old_value_survive(tmp_path, lib):
    d = {"v1": _v1(lib)}
    assert Library(d, Disk(tmp_path)).routes == lib
    assert d["v1"] == _v1(lib)
    del d["v1"]
    assert Library(d, Disk(tmp_path)).routes == lib      # the files alone will do


@pytest.mark.parametrize("nth", range(1, 6))
def test_killed_at_any_write_the_next_launch_finishes(tmp_path, lib, nth):
    d, disk = {"v1": _v1(lib)}, Disk(tmp_path)

    def kill(_, n):
        if n == nth:
            raise Killed
    disk.fails = kill
    with pytest.raises(Killed):
        Library(d, disk)
    assert d["v1"] == _v1(lib)
    assert Library(d, Disk(tmp_path)).routes == lib
    assert (tmp_path / MARKER).read_bytes() == _v1(lib)


@pytest.mark.parametrize("nth", range(1, 6))
def test_a_full_disk_hides_no_route_and_loses_no_later_edit(tmp_path, lib, nth):
    d, disk = {"v1": _v1(lib)}, Disk(tmp_path)

    def full(_, n):
        if n >= nth:
            raise DiskFull
    disk.fails = full
    first = Library(d, disk)
    assert first.routes == lib
    assert not (tmp_path / MARKER).exists()
    disk.fails = lambda name, n: None                    # space again, same launch
    first.rename(lib[0]["id"], "renamed")
    assert Library(d, Disk(tmp_path)).names == ["renamed", "A", "B", "D"]


def test_one_unreadable_route_costs_only_itself(tmp_path, lib):
    broken = [lib[0], {**lib[1], "points": "garbage"}, *lib[2:]]
    d = {"v1": _v1(broken)}
    s = Library(d, Disk(tmp_path))
    assert s.names == ["C", "B", "D"] and d["v1"] == _v1(broken)
    f = tmp_path / f"{lib[2]['id']}.json"
    f.write_bytes(b"garbage")
    s = Library(d, Disk(tmp_path))
    s.add(_route("E"))
    assert Library(d, Disk(tmp_path)).names == ["C", "D", "E"]
    assert f.read_bytes() == b"garbage"                  # not overwritten


def test_a_deleted_route_does_not_come_back(tmp_path, lib):
    d = {"v1": _v1(lib)}
    Library(d, Disk(tmp_path)).remove(lib[1]["id"])
    assert Library(d, Disk(tmp_path)).names == ["C", "B", "D"]


def test_downgrade_and_back_loses_nothing(tmp_path, lib):
    d = {"v1": _v1(lib)}
    Library(d, Disk(tmp_path)).rename(lib[0]["id"], "C here")
    # The older build renames C, deletes A and saves E.
    d["v1"] = _v1([{**lib[0], "name": "C there"}, *lib[2:], _route("E")])
    back = Library(d, Disk(tmp_path))
    assert back.names == ["C here", "A", "B", "D", "C there", "E"]
    assert len({r["id"] for r in back.routes}) == 6
    assert Library(d, Disk(tmp_path)).routes == back.routes


def test_a_failed_marker_write_adds_no_second_copy(tmp_path, lib):
    d = {"v1": _v1(lib)}
    Library(d, Disk(tmp_path))
    d["v1"] = _v1([{**lib[0], "name": "C there"}, *lib[1:]])      # edited in the older build
    disk = Disk(tmp_path)

    def no_marker(name, _):
        if name == MARKER:
            raise DiskFull
    disk.fails = no_marker
    for _ in range(4):
        assert Library(d, disk).names == ["C", "A", "B", "D", "C there"]


# --- the source does what the mirror does ---

def _src() -> str:
    return strip_comments((APP / "Navigation" / "SavedRoutesStore.swift").read_text("utf-8"))


def test_the_old_value_is_only_ever_read():
    src = _src()
    assert "defaults.data(forKey: v1Key)" in src
    assert "defaults.set(" not in src and "removeObject" not in src


def test_a_route_is_written_before_the_save_returns_and_the_marker_last():
    src = _src()
    write = decl_body(src, "private func write(_ route: SavedRoute)")
    assert "options: .atomic" in write
    assert write.index(".write(to: url") < write.index("Data(contentsOf: url) == data") < write.index("return true")
    assert "Task" not in src and "DispatchQueue" not in src     # nothing left to finish after the tap
    for f in ("func add(", "func replace(", "func rename(", "func updatePoints(", "func setRoadDistance("):
        assert "persist(" in decl_body(src, f), f
    over = decl_body(src, "private func takeOverV1()")
    assert over.index("if !write(route)") < over.index("guard allWritten else { return }") \
        < over.index("v1.write(to: v1CopyURL")
    assert "if load() { takeOverV1() }" in decl_body(src, "init(defaults: UserDefaults")
