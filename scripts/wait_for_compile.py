"""Wait for any Linux compile gate to exit. Only the shell can claim a slot."""

import os
import select
import sys


def snapshot(root, count):
    owners = []
    for index in range(count):
        with open(f"{root}/slot{index}/pid", "rb") as record:
            owners.append(int(record.readline(32)))
    return owners


def wait_for_release(root, count):
    # This short-lived process owns the pidfds until exit.
    owners = snapshot(root, count)
    poller = select.poll()
    for pid in owners:
        poller.register(os.pidfd_open(pid), select.POLLIN)

    # A previous claimant may still be publishing a replacement for a
    # zombie. Polling that same readable pidfd repeatedly would busy-loop.
    if poller.poll(0):
        sys.exit(1)

    # Also notice a slot that changed hands while its old PID is still live.
    while not poller.poll(1000):
        if snapshot(root, count) != owners:
            break


if __name__ == "__main__":
    if not hasattr(os, "pidfd_open"):
        sys.exit(1)
    try:
        wait_for_release(sys.argv[1], int(sys.argv[2]))
    except FileNotFoundError as error:
        # A vanished slot is a normal release. If the directory remains,
        # its owner may still be publishing the PID. Avoid a busy retry.
        if os.path.isdir(os.path.dirname(error.filename)):
            sys.exit(1)
    except (OSError, ValueError, OverflowError):
        # Unsupported kernel or invalid record. Recheck and use polling.
        sys.exit(1)
