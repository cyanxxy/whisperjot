"""Generate bounded GGUF response traces. One unit is 1,024 fixture bytes."""

from itertools import product


def expected(seed, script):
    # A range accepted at its requested start makes progress. Any other
    # exchange returns to the origin and uses up one consecutive failure.
    have, errors, route = seed, 0, "O"
    requests, progress = [], [str(have)]
    for action in script:
        if have == 4 or errors == 3:
            break
        requests.append(route + str(have))
        if action in "PRF":
            have = have + 1 if action == "P" else 4
            errors, route = 0, "C"
            progress.append(str(have))
        else:
            errors, route = errors + 1, "O"
    if have == 4:
        progress.append("4")
    return seed, script, "".join(requests), "".join(progress), have


if __name__ == "__main__":
    # P = one correct piece. W = wrong offset. M = missing offset.
    # Z = empty 206. O = overlong. N = 503. R = finish by range.
    # F = ignore the range, return the whole object from zero.
    for seed, actions, end in product((0, 2), product("PWMZON", repeat=3), "RF"):
        print(*expected(seed, "".join(actions) + end))
