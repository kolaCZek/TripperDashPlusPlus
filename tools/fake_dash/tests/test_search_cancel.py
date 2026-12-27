"""Closing Search calls off a pick that is still being looked up.

A tapped place takes a network call to resolve. The sheet's Cancel only closed
the sheet: the place was still applied seconds later (a new destination, a stop,
a favourite). Every picker mode goes through the one `finishPick`.
"""
import asyncio
from pathlib import Path

import pytest

from tests.swift_source import decl_body, strip_comments

APP = Path(__file__).resolve().parents[3] / "TripperDashPP"


def _src(*p: str) -> str:
    return strip_comments(APP.joinpath(*p).read_text("utf-8"))


class Search:
    def __init__(self, query):
        self.query = query

    async def resolve_unless_edited(self, resolve):
        """Mirror of LocalSearchService.resolveUnlessEdited."""
        typed = self.query
        try:
            place = await resolve()
        except OSError:
            if self.query != typed:
                return None
            raise
        return place if self.query == typed else None


async def _pick(new_text, fails=False):
    search, answer = Search("cafe"), asyncio.Event()

    async def lookup():
        await answer.wait()
        if fails:
            raise OSError("no signal")
        return "Cafe"

    pick = asyncio.create_task(search.resolve_unless_edited(lookup))
    await asyncio.sleep(0)
    search.query = new_text
    answer.set()
    return await pick


@pytest.mark.parametrize("text", ["", "caf"])       # Cancel, or the rider typed on
def test_a_pick_called_off_does_nothing_not_even_an_alert(text):
    assert asyncio.run(_pick(text)) is None
    assert asyncio.run(_pick(text, fails=True)) is None


def test_an_untouched_pick_still_counts():
    assert asyncio.run(_pick("cafe")) == "Cafe"
    with pytest.raises(OSError):
        asyncio.run(_pick("cafe", fails=True))


def test_swift_resolver_compares_the_text_after_the_lookup():
    body = decl_body(_src("Navigation", "LocalSearchService.swift"), "func resolveUnlessEdited(")
    assert body.index("let typed = query") < body.index("try await resolve()") \
        < body.index("return query == typed ? dest : nil")
    assert body.index("guard query == typed else { return nil }") < body.index("throw error")


def test_the_sheet_applies_only_what_still_counts():
    sheet = _src("UI", "Navigation", "DestinationSearchSheet.swift")
    pick = decl_body(sheet, "func finishPick(")
    guard = "guard let dest = try await search.resolveUnlessEdited(resolve) else { return }"
    assert pick.index(guard) < pick.index("onPick(")
    # The other three have the place at the tap (recent, OSM hit, pasted link);
    # a new one that waits for a lookup belongs in finishPick.
    assert sheet.count("onPick(") == 4
    cancel = decl_body(sheet, 'Button("Cancel")')
    assert cancel.index('search.query = ""') < cancel.index("dismiss()")
