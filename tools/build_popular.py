"""Save a copy of the Storefront catalog inside the getting-started page.

The page ranks plugins itself. When it is served from GitHub Pages it loads the
live catalog; anywhere it can't (offline, file://, hosts that block the fetch)
it falls back to the copy this script writes between <!--POPULAR--> and
<!--/POPULAR--> in index.html. Ranking and grouping rules live in index.html.

Usage:
    python tools/build_popular.py                 # fetch the live catalog
    python tools/build_popular.py path/to/catalog.json
"""
import json
import re
import sys
import urllib.request
from pathlib import Path

LIVE_URL = "https://ultimatejimmy.github.io/storefront.koplugin/catalog.json"
PAGE = Path(__file__).resolve().parent.parent / "index.html"
KEEP = ("name", "owner", "description", "stars", "user_thumbs_up",
        "user_thumbs_down", "html_url", "pushed_at")


def num(v):
    try:
        return int(float(v))
    except (TypeError, ValueError):
        return 0


def main():
    if len(sys.argv) > 1:
        data = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
    else:
        with urllib.request.urlopen(LIVE_URL, timeout=60) as r:
            data = json.loads(r.read().decode("utf-8"))

    # Only plugins with some following can rank, so drop the long tail to keep the page small.
    plugins = [
        {k: p.get(k) for k in KEEP}
        for p in data.get("plugins", [])
        if num(p.get("stars")) >= 20 or num(p.get("user_thumbs_up")) >= 2
    ]
    snap = {"generated_at": data.get("generated_at", ""), "plugins": plugins}
    payload = json.dumps(snap, ensure_ascii=False, separators=(",", ":")).replace("</", "<\\/")

    html = PAGE.read_text(encoding="utf-8")
    block = '<!--POPULAR--><script id="popular-data" type="application/json">' + payload + "</script><!--/POPULAR-->"
    html, n = re.subn(r"<!--POPULAR-->.*?<!--/POPULAR-->", lambda m: block, html, flags=re.S)
    if n != 1:
        sys.exit("index.html has no <!--POPULAR--> block")
    PAGE.write_text(html, encoding="utf-8")
    print(f"Saved {len(plugins)} plugins ({len(payload) // 1024} KB) from the catalog of {snap['generated_at']}")


if __name__ == "__main__":
    main()
