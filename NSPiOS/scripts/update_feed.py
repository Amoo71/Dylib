#!/usr/bin/env python3
"""Scrambles the address the app asks for updates (Info.plist NSPiOSUpdateFeed, read by UpdateManager.decodeFeed).
Usage: update_feed.py <numeric repository id>. The address uses the id, not the owner or the name of the repository.
This only keeps the address out of plain sight; it is not encryption."""
import base64, sys

def encode(text):
    return base64.b64encode(bytes(b ^ ((0x5A + 31 * i) & 0xFF) for i, b in enumerate(text.encode()))).decode()

if __name__ == '__main__':
    repo = sys.argv[1]
    assert repo.isdigit(), 'numeric repository id expected'
    print(encode('https://api.github.com/repositories/' + repo))
