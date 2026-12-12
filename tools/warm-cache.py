#!/usr/bin/env python3
"""Pre-fill the plugin's cache from a Calibre-Web server.

The plugin fills its own cache the first time it runs, which costs a few
seconds on a slow device. This script does the same work on a computer and
writes the result straight into the Kindle's cache directory, so the first
open is instant.

It writes exactly the shapes the plugin reads:

    getbooks/feeds/<md5 of feed url>.lua    a returnable Lua table
    getbooks/covers/<md5 of image url>.jpg  artwork, resized

Usage:

    python3 warm-cache.py --base http://192.168.0.10:8083 \\
        --user reader --password secret --out /mnt/kindle/koreader/cache/getbooks

Point --out at the Kindle's mounted volume (or scp the result across). The
covers are resized to 320px wide because Calibre-Web serves full-size art,
and eight full-size covers on a low-RAM Kindle is a lot of decoded memory.
"""

import argparse
import base64
import hashlib
import io
import os
import re
import sys
import time
import urllib.request

from PIL import Image

MAX_W = 320
FEEDS = [("new", 999), ("rated", 999), ("discover", 999)]


def lua_str(s):
    return '"' + s.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n") + '"'


def unescape(s):
    for a, b in (("&lt;", "<"), ("&gt;", ">"), ("&quot;", '"'), ("&#39;", "'"),
                 ("&apos;", "'"), ("&amp;", "&")):
        s = s.replace(a, b)
    return s


class Fetcher:
    def __init__(self, base, user, password):
        self.base = base.rstrip("/") + "/opds/"
        self.origin = base.rstrip("/")
        token = base64.b64encode(f"{user}:{password}".encode()).decode()
        self.auth = "Basic " + token

    def get(self, url):
        req = urllib.request.Request(url)
        req.add_header("Authorization", self.auth)
        with urllib.request.urlopen(req, timeout=30) as r:
            return r.read()

    def entries(self, url):
        xml = self.get(url).decode("utf-8", "replace")
        out = []
        for m in re.finditer(r"<entry>(.*?)</entry>", xml, re.S):
            e = m.group(1)
            t = re.search(r"<title>(.*?)</title>", e, re.S)
            if not t:
                continue
            a = re.search(r"<author>\s*<name>(.*?)</name>", e, re.S)
            pub = re.search(r"<publisher>\s*<name>(.*?)</name>", e, re.S)
            body = re.search(r"<content[^>]*>(.*?)</content>", e, re.S)
            summary = ""
            if body:
                summary = re.sub(r"<[^>]+>", " ", body.group(1))
                summary = unescape(re.sub(r"\s+", " ", summary)).strip()
            img = re.search(r'href="([^"]+)"\s*rel="http://opds-spec\.org/image/thumbnail"', e)
            acqs = re.findall(r'rel="http://opds-spec\.org/acquisition"\s*href="([^"]+)"', e)
            acq = next((h for h in acqs if "/epub/" in h), acqs[0] if acqs else None)
            out.append({
                "title": unescape(t.group(1).strip()),
                "author": unescape(a.group(1).strip()) if a else "",
                "publisher": unescape(pub.group(1).strip()) if pub else "",
                "summary": summary,
                "image": self.origin + img.group(1) if img else "",
                "url": self.origin + acq if acq else "",
            })
        return out


def shrink(raw, target):
    try:
        im = Image.open(io.BytesIO(raw))
        im.load()
        if im.width > MAX_W:
            h = max(1, round(im.height * MAX_W / im.width))
            im = im.convert("RGB").resize((MAX_W, h), Image.LANCZOS)
        else:
            im = im.convert("RGB")
        im.save(target, "JPEG", quality=82, optimize=True)
        return True
    except Exception:
        return False


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--base", required=True, help="Calibre-Web root, e.g. http://host:8083")
    ap.add_argument("--user", required=True)
    ap.add_argument("--password", required=True)
    ap.add_argument("--out", required=True, help="target cache/getbooks directory")
    args = ap.parse_args()

    f = Fetcher(args.base, args.user, args.password)
    os.makedirs(os.path.join(args.out, "feeds"), exist_ok=True)
    os.makedirs(os.path.join(args.out, "covers"), exist_ok=True)

    entries = covers = 0
    for path, want in FEEDS:
        url = f.base + path
        try:
            items = f.entries(url)
        except Exception as exc:
            print(f"{path}: skipped ({exc})", file=sys.stderr)
            continue
        lines = ["return {", f"  ts = {int(time.time())},", "  items = {"]
        for it in items:
            lines.append("    { title=%s, author=%s, url=%s, image=%s, publisher=%s, summary=%s },"
                         % (lua_str(it["title"]), lua_str(it["author"]), lua_str(it["url"]),
                            lua_str(it["image"]), lua_str(it["publisher"]), lua_str(it["summary"])))
        lines += ["  },", "}"]
        name = hashlib.md5(url.encode()).hexdigest()
        with open(os.path.join(args.out, "feeds", name + ".lua"), "w", encoding="utf-8") as fh:
            fh.write("\n".join(lines) + "\n")
        entries += len(items)
        print(f"{path}: {len(items)} entries")
        for it in items[:want]:
            if not it["image"]:
                continue
            target = os.path.join(args.out, "covers",
                                  hashlib.md5(it["image"].encode()).hexdigest() + ".jpg")
            if os.path.exists(target):
                continue
            try:
                raw = f.get(it["image"])
                if not shrink(raw, target):
                    with open(target, "wb") as fh:
                        fh.write(raw)
                covers += 1
            except Exception as exc:
                print(f"  cover failed: {it['title']} ({exc})", file=sys.stderr)
    print(f"done: {entries} entries, {covers} covers -> {args.out}")


if __name__ == "__main__":
    main()
