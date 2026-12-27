#!/usr/bin/env python3
"""Failure -> next song invariants for the lossless download chain.

A failed download must leave nothing behind that can stall or crash the next
track: progress is throttled off the main queue's back, delegate state rides
on its own task, the Soulseek transfer thread is waited for before its .part
file is removed, and auto-download re-checks the song now playing.
"""
import pathlib, sys
root = pathlib.Path(__file__).resolve().parents[2]
def read(p): return (root / p).read_text()
checks = [
    ("tweak/Sources/Shared/Lossless/SLMultiSources.m", "now - _lastProgressReport < 0.25"),
    ("tweak/Sources/Shared/Lossless/SLMultiSources.m", 'objc_setAssociatedObject(task, "slState"'),
    ("tweak/Sources/Shared/Lossless/SLMultiSources.m", "[finished.completions removeAllObjects]"),
    ("tweak/Sources/Shared/Lossless/SLSoulseek.m", "p.transferring = NO"),
    ("tweak/Sources/Shared/Lossless/SLSoulseek.m", "[self stopped] || p.state >= 2"),
    ("tweak/Sources/Shared/Lossless/SLAutoDownload.x", "![SGURIString(now.track.URI) isEqualToString:uri]"),
    ("tweak/Sources/Shared/Lossless/SLDownloadToast.m", "if (_gone || _finished || !_view) return;"),
    ("tweak/Sources/Shared/Lossless/SLDownloadToast.m", "view.userInteractionEnabled = NO;"),
]
bad = [f"{p}: missing {needle}" for p, needle in checks if needle not in read(p)]
# The old shared delegate state must not come back.
multi = read("tweak/Sources/Shared/Lossless/SLMultiSources.m")
for gone in ("_downloadSem", "_downloadOK", "_sourceLabel"):
    if gone in multi: bad.append(f"SLMultiSources.m: shared delegate state {gone} is back")
if bad:
    print("\n".join(bad)); sys.exit(1)
print("lossless-download: failure cleanup invariants hold")
