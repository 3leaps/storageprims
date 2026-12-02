#!/usr/bin/env python3
# SPDX-License-Identifier: MIT OR Apache-2.0
"""Reference K+1-slot bounded-window lexical DFS listing oracle (DDR-0012)."""

from __future__ import annotations

import random


class BudgetExhausted(Exception):
    def __init__(self, consumed: int) -> None:
        super().__init__(consumed)
        self.consumed = consumed


def page(
    tree: dict[str, object],
    k: int,
    prefix: str = "",
    after: str = "",
    limit: int = 100_000,
) -> tuple[list[str], str | None, int, int]:
    output: list[str] = []
    examined = 0
    peak = 0

    def walk(node: dict[str, object], path: str) -> None:
        nonlocal examined, peak
        last = ""
        while True:
            capacity = k + 1 - len(output)
            window: list[str] = []
            later = False
            for name, child in node.items():
                examined += 1
                if examined > limit:
                    raise BudgetExhausted(examined)
                is_dir = isinstance(child, dict)
                label = name + ("/" if is_dir else "")
                key = path + label
                relevant = key.startswith(prefix) or (is_dir and prefix.startswith(key))
                resumable = key > after or (is_dir and after.startswith(key))
                if label <= last or not relevant or not resumable:
                    continue
                if len(window) == capacity:
                    later = True
                    if label >= window[-1]:
                        continue
                    window.pop()
                window.append(label)
                window.sort()
                peak = max(peak, len(output) + len(window))
            if not window:
                return
            descended = False
            while window:
                label = window.pop(0)
                last = label
                if label.endswith("/"):
                    window.clear()
                    sub = node[label[:-1]]
                    assert isinstance(sub, dict)
                    walk(sub, path + label)
                    descended = True
                    break
                output.append(path + label)
                if len(output) == k + 1:
                    return
            if len(output) == k + 1 or (not descended and not later):
                return

    walk(tree, "")
    token = output[k - 1] if len(output) > k else None
    return output[:k], token, examined, peak


def flatten(tree: dict[str, object], path: str = "") -> list[str]:
    out: list[str] = []
    for name, child in tree.items():
        if isinstance(child, dict):
            out.extend(flatten(child, f"{path}{name}/"))
        else:
            out.append(f"{path}{name}")
    return out


def verify_tree(tree: dict[str, object]) -> int:
    count = 0
    for prefix in ("", "a", "a/", "a/b", "missing", "z/"):
        expected = sorted(x for x in flatten(tree) if x.startswith(prefix))
        for k in (1, 2, 3, 1000):
            actual: list[str] = []
            cursor = ""
            while True:
                items, token, _, peak = page(tree, k, prefix, cursor)
                assert peak <= k + 1, f"peak {peak} > {k + 1}"
                actual.extend(items)
                count += 1
                if token is None:
                    break
                assert token > cursor
                cursor = token
            assert actual == expected, (prefix, k, actual, expected)
    return count


def main() -> None:
    rng = random.Random(3020)

    def generate(depth: int) -> dict[str, object]:
        names = ["a", "a-b", "a.txt", "a0", "b", "z", "é"]
        rng.shuffle(names)
        return {
            name: generate(depth - 1) if depth and rng.random() < 0.4 else None
            for name in names[: rng.randrange(8)]
        }

    pages = verify_tree(
        {
            "a0": None,
            "a": {"z": None, "b": None},
            "a.txt": None,
            "a-b": None,
            "empty": {},
        }
    )
    for _ in range(150):
        pages += verify_tree(generate(3))

    assert page({"a": None, "b": None}, 2, limit=2)[1] is None
    try:
        page({"a": None, "b": None, "c": None}, 2, limit=2)
        raise AssertionError("expected BudgetExhausted")
    except BudgetExhausted as exc:
        assert exc.consumed == 3

    print(
        f"[ok] listing-oracle: {pages} synthetic pages verified (ordering, resume, K+1 slots, exact budget boundary)"
    )


if __name__ == "__main__":
    main()
