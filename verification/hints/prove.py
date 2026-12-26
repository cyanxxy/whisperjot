"""Finite rank for nested Gemini retries and the selection of hint profiles.

One counted event is a call to the HTTP transport. Integers and Booleans
abstract text to the presence of distinct Dictionary and window terms.
"""

import json
from pathlib import Path
import re

from z3 import And, Bool, Bools, If, Implies, Ints, Not, Or

from verification.audio.prove import verify


def rank():
    # Coordinates are never advanced by the inner retry at a higher
    # level. Moving to an outer alternative resets all inner coordinates.
    p, v, h, r, a = Ints("pass vocabulary locale round attempt")

    def index(p, v, h, r, a):
        return ((((p * 3 + v) * 2 + h) * 5 + r) * 2 + a)

    def valid(p, v, h, r, a):
        return And(0 <= p, p < 3, 0 <= v, v < 3, 0 <= h, h < 2,
                   0 <= r, r < 5, 0 <= a, a < 2)

    legal = valid(p, v, h, r, a)
    current = index(p, v, h, r, a)
    verify("one audio part has 180 possible upload positions", legal, And(0 <= current, current < 180))
    for label, guard, dest in [
        ("one inline wait", a == 0, (p, v, h, r, 1)),
        ("another continuation", r < 4, (p, v, h, r + 1, 0)),
        ("drop language hints", h == 0, (p, v, 1, 0, 0)),
        ("reduce vocabulary", v < 2, (p, v + 1, 0, 0, 0)),
        ("one transient retry", p == 0, (1, 0, 0, 0, 0)),
        ("second chance", p < 2, (2, 0, 0, 0, 0)),
    ]:
        verify(f"{label} strictly advances the upload position", And(legal, guard),
               And(valid(*dest), current < index(*dest)))
    q, w, k, s, b = Ints("other_pass other_vocabulary other_locale other_round other_attempt")
    verify("two distinct retry positions cannot share a rank", And(legal, valid(q, w, k, s, b)),
           Implies(current == index(q, w, k, s, b), And(p == q, v == w, h == k, r == s, a == b)))
    verify("allowing a second inline wait collides with the next continuation",
           And(legal, r < 4, a == 1), index(p, v, h, r, a + 1) < index(p, v, h, r + 1, 0), negative=True)
    verify("retrying the second chance can exceed the global bound",
           And(legal, p == 2), index(p + 1, 0, 0, 0, 0) < 180, negative=True)


def hints():
    own, extra, smart, locale = Bools("own extra smart mapped")
    # Assume the Dictionary and the screen each add at least one distinct
    # term when present. The snapshot stays fixed while the service retries.
    choices = 1 + If(own, 1, 0) + If(extra, 1, 0)
    width = If(And(locale, Not(smart)), 2, 1)
    i, j = Ints("i j")
    valid = And(i >= 0, i < choices * width)

    def profile(position):
        row = position / width
        return (And(own, row < choices - 1), And(extra, row == 0),
                And(width == 2, position % width == 0))

    d, e, language = profile(i)
    verify("at most six distinct hint profiles in one pass", valid, And(i < 6, choices * width <= 6))
    verify("the first profile contains every available term", And(valid, i == 0), And(d == own, e == extra))
    verify("no language in smart mode", And(valid, smart), Not(language))
    verify("the last profile has no terms or language hints",
           And(valid, i == choices * width - 1), Not(Or(d, e, language)))
    verify("a mixed profile never drops the Dictionary before window terms",
           And(valid, own, extra), Implies(e, d))
    verify("no two profiles repeat an upload in the same pass",
           And(valid, i < j, j < choices * width), Or(*[x != y for x, y in zip(profile(i), profile(j))]))
    verify("a language-only retry without a mapped hint duplicates the request",
           And(valid, Not(smart), Not(locale), i == 0), language, negative=True)

    refused, success = Bools("dictionary_refused bare_success")
    original, next_key = Ints("original next_key")
    same = original == next_key
    # A generic failure is not evidence against the Dictionary. A completed
    # empty response still counts as a successful transport at this layer.
    blocked = And(own, refused, success)
    applies = And(blocked, same)
    verify("a successful Dictionary-only reply cannot suppress its terms",
           And(valid, own, Not(refused)), Not(applies))
    verify("a failed vocabulary-free request leaves hints enabled", And(valid, Not(success)), Not(applies))
    verify("a changed snapshot is eligible again", And(valid, next_key != original), Not(applies))
    verify("suppressing on refusal alone blocks terms without successful evidence",
           And(own, refused, same, Not(success)), And(own, refused, same) == applies, negative=True)


def locales():
    # The Swift and C# vector tests bind the picker to this catalogue.
    # Fail closed if either production mapping moves or changes shape.
    root = Path(__file__).resolve().parents[2]
    choices = json.loads((root / "shared/vectors/spoken-languages.json").read_text())["catalog"]
    selected = {row["code"]: Bool("pick_" + row["code"]) for row in choices}
    if len(choices) != 64 or len(selected) != len(choices):
        raise RuntimeError("Review the language catalogue and update the set of cases")

    def mapping(path, start, end):
        body = (root / path).read_text().split(start)[1].split(end)[0]
        pairs = re.findall(r'"([a-z]{2})"(?:\] = |: )"([A-Za-z0-9-]+)"', body)
        tags = dict(pairs)
        if len(pairs) != 60 or len(tags) != 60 or not tags.keys() <= selected.keys():
            raise RuntimeError(f"Review the locale extraction for {path}")
        return tags

    swift = mapping("macos/JotCore/Sources/TranscriptionClient/SpokenLanguages.swift",
                    "let geminiTags = [", "static func geminiLocales")
    windows = mapping("windows/src/WhisperJot.Core/Transcription/GeminiClient.cs",
                      "GeminiLocales = new", "};")
    if swift != windows or len(set(swift.values())) != len(swift):
        raise RuntimeError("The apps must agree on distinct locale assignments")
    any_selected = Or(*selected.values())
    mapped = Or(*[selected[code] for code in swift])
    unsupported = {"cy", "si", "ta", "ur"}
    only_unmapped = And(any_selected, *[Not(pick) for code, pick in selected.items() if code not in unsupported])
    verify("only the fifteen unmapped subsets lose all selected hints", any_selected,
           Not(mapped) == only_unmapped)
    verify("all remaining nonempty subsets retain a usable code", And(any_selected, Not(only_unmapped)),
           Or(*[selected[code] for code in windows]))
    verify("raw preferences can trigger a retry with no serialized hint", any_selected,
           any_selected == mapped, negative=True)


if __name__ == "__main__":
    rank()
    hints()
    locales()
