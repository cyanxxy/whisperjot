"""One Windows late index write racing Delete, with restart at each cut.

A checked row is held inside BeginWrite through commit. Directory moves
can run while the writer is occupied. Crash recovery discards uncommitted
work and reconciles the index from the surviving folder.
"""

from itertools import combinations


def orders():
    # M moves the folder. D deletes the row. B acquires the index writer,
    # C checks the folder and W commits the upsert if the check succeeded.
    for delete in combinations(range(5), 2):
        operation = iter("MD")
        writer = iter("BCW")
        yield "".join(next(operation if i in delete else writer) for i in range(5))


def check(hold_writer):
    complete = cuts = 0
    failed = []
    for order in orders():
        if hold_writer and order.index("B") < order.index("D") < order.index("W"):
            continue
        complete += 1
        for stop in range(6):
            cuts += 1
            folder, indexed, staged = True, True, False
            for event in order[:stop]:
                if event == "M":
                    folder = False
                elif event == "D":
                    indexed = False
                elif event == "C":
                    staged = folder
                elif event == "W":
                    indexed = indexed or staged
            if stop == 5 and indexed:
                failed.append(order)
            # Launch adds present rows and prunes missing folders. No live
            # writer survives the restart, including its staged decision.
            if folder:
                indexed = True
            if indexed and not folder:
                indexed = False
            if indexed != ("M" not in order[:stop]):
                raise RuntimeError(f"restart mismatch {order[:stop]}")
    return complete, cuts, failed


if __name__ == "__main__":
    orders_checked, cuts, bad = check(True)
    _, _, witnesses = check(False)
    if bad or not witnesses:
        raise RuntimeError((bad, witnesses))
    print(f"History writer: {orders_checked} orders and {cuts} restart cuts. Early unlock restores {witnesses}")
