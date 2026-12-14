#!/usr/bin/env python3
"""Hold a fixture until its controller releases it, preserving inherited locks."""
import os
import stat
import sys

if sys.argv[1] == "--release":
    descriptor = os.open(sys.argv[2], os.O_WRONLY | os.O_NONBLOCK)
    try:
        os.write(descriptor, b"release\n")
    finally:
        os.close(descriptor)
else:
    events, label, gate = sys.argv[1:]
    descriptor = None
    if gate != "immediate":
        if not stat.S_ISFIFO(os.stat(gate).st_mode):
            sys.exit("fixture release gate is not a FIFO")
        # Opening both ends publishes a ready reader before the event. Allocate
        # a fresh descriptor so the adapter's inherited kernel lock stays open.
        descriptor = os.open(gate, os.O_RDWR)
    with open(events, "a") as output:
        output.write(label + "\n")
    if descriptor is not None:
        with os.fdopen(descriptor, "rb") as release:
            if release.readline() != b"release\n":
                sys.exit("invalid fixture release")
