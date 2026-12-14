#!/usr/bin/env python3
"""Shared Linux handle census: stdout is busy, idle, or unknown.

A valid census result exits successfully, including unknown. Invocation errors
remain nonzero so a denied privileged read cannot masquerade as measured idle.
"""
import os
import sys


def main(proc_root="/proc"):
    roots = tuple(os.path.realpath(path).rstrip("/") for path in sys.argv[1:])
    if not roots:
        return "unknown"
    unknown = False
    try:
        processes = [entry for entry in os.scandir(proc_root) if entry.name.isdecimal()]
    except OSError:
        return "unknown"
    if not processes:
        return "unknown"
    for process in processes:
        links = [process.path + "/cwd"]
        try:
            with os.scandir(process.path + "/fd") as descriptors:
                links.extend(entry.path for entry in descriptors)
        except FileNotFoundError:
            # A process that exited has no handles that can keep the tree live.
            continue
        except OSError:
            unknown = True
        for link in links:
            try:
                path = os.readlink(link)
            except FileNotFoundError:
                # Closing a descriptor during the census is a measured release.
                continue
            except OSError:
                unknown = True
                continue
            if any(path == root or path.startswith(root + "/") for root in roots):
                return "busy"
    return "unknown" if unknown else "idle"


if __name__ == "__main__":
    print(main())
