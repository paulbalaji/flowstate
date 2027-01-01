#!/usr/bin/env python3
"""Check how much stack the engine needs to prepare RAW photos.

    Scripts/stack.py PROGRAM [KB]

Photos are read on worker threads, which macOS gives 512 KB, and a frame that
is too large ends the app. Tests only reach the paths of the files they have.
This adds up the frames under each RAW entry point listed below in
the machine code of a linked program, so it knows all cameras. Calls into macOS
count as nothing.
"""
import re
import subprocess
import sys

LIMIT = 128
ROOTS = {"_sg_raw_prepare": "Opening a photo", "_sg_raw_clean": "Cleaning it of noise",
         "_sg_raw_restore": "Restoring a preview", "_sg_raw_colour": "Reducing colour noise",
         "_sg_raw_reduce": "Reducing a photo"}


def run(*command):
    return subprocess.run(command, capture_output=True, text=True, check=True).stdout.splitlines()


def functions(program):
    """The frame of each function in bytes, and the functions it calls or hands on."""
    names, addresses = {}, {}
    for line in run("nm", "-n", program):
        address, kind, name = ([""] + line.split(maxsplit=2))[-3:]
        if kind in "tT" and address:
            names.setdefault(int(address, 16), name)
            addresses[name] = int(address, 16)
    frame, calls, here, count, page = {}, {}, None, 0, {}
    for line in run("otool", "-tv", program):
        at, _, code = line.partition("\t")
        # otool breaks a line in two when it can't read a class it refers to.
        if not at or not code:
            continue
        address = int(at, 16)
        if address in names:
            here, count, page = address, 0, {}
            frame[here], calls[here] = 0, set()
        if here is None:
            continue
        count += 1
        # The registers and the locals, at the top of the function.
        if count < 40 and (m := re.match(r"sub\tsp, sp, #(\w+)(?:, lsl #(\d+))?", code)):
            frame[here] += int(m[1], 0) << int(m[2] or 0)
        elif count < 40 and (m := re.match(r"st[pr]\t.*\[sp, #-(\w+)\]!", code)):
            frame[here] += int(m[1], 0)
        elif (m := re.match(r"bl?\t(.+)", code)) and m[1] in addresses:
            calls[here].add(addresses[m[1]])
        # Work shared between cores goes to macOS as an address.
        elif m := re.match(r"adrp\t(\w+), .*; 0x(\w+)", code):
            page[m[1]] = int(m[2], 16)
        elif (m := re.match(r"add\t\w+, (\w+), #(\w+)$", code)) and m[1] in page:
            calls[here].add(page[m[1]] + int(m[2], 0))
    # A failed safety check ends the app anyway.
    ends = {a for a, name in names.items() if "_debug." in name}
    return names, addresses, frame, {f: {c for c in to if c in frame and c != f and c not in ends} for f, to in calls.items()}


def deepest(root, frame, calls):
    """The path that takes the most stack."""
    known = {}

    def walk(f, above):
        if f not in known:
            below = [walk(c, above | {c}) for c in calls[f] if c not in above]
            total, path = max(below, default=(0, ()))
            known[f] = (frame[f] + total, (f, *path))
        return known[f]

    return walk(root, {root})


def main():
    program, limit = sys.argv[1], int(sys.argv[2]) if len(sys.argv) > 2 else LIMIT
    sys.setrecursionlimit(10000)
    names, addresses, frame, calls = functions(program)
    over = False
    for root, work in ROOTS.items():
        total, path = deepest(addresses[root], frame, calls)
        print(f"{work} takes up to {total / 1024:.0f} KB of stack, {limit} allowed")
        if total <= limit * 1024:
            continue
        over = True
        for f in path:
            print(f"{frame[f]:8} {names[f]}")
    if over:
        print("Move the largest to the heap. Workers have 512 KB for this and everything above it.")
    return over


if __name__ == "__main__":
    sys.exit(main())
