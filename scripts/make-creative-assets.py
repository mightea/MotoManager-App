#!/usr/bin/env python3
"""Draw the App Store header and search result images (iOS 27 product page).

    appstore/creative/<locale>/PRODUCT_PAGE_HEADER_ASSET.png      3840x1646
    appstore/creative/<locale>/APP_STORE_SEARCH_RESULTS_ASSET.png 3840x2560

The file name is App Store Connect's placement type; scripts/appstore_assets.py
uploads them. Both share the app icon's colours: its stripe is the road. The
search image shows cards cut from the committed iPhone 17 Pro screenshots, so
run this again after scripts/make-screenshots.sh and look at the result.
Everything that matters stays inside Apple's safe areas (--guides draws them).

Needs Google Chrome. Usage: make-creative-assets.py [--guides] [--out DIR]
"""

import argparse
import math
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CHROME = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
STRIPE = ["#1E5BFF", "#5B1D7A", "#E8A341", "#FF4124"]
TEXT = {
    "de-DE": {"header": ["Deine Garage.", "Im Griff."],
              "search": ["Tanken.", "Wartung.", "Teile."]},
}
# Apple's art safe areas: x, y, width, height
SAFE = {"header": (1097, 493, 1646, 661), "search": (836, 765, 2168, 1030)}


def wheel(cx, cy, r, opacity=1.0):
    """A laced spoke wheel with a drum hub."""
    hub, rim = r * 0.20, r * 0.775
    out = [f'<g opacity="{opacity}" fill="none">',
           f'<circle cx="{cx}" cy="{cy}" r="{r * .91}" stroke="#05040c" stroke-width="{r * .18}"/>',
           f'<circle cx="{cx}" cy="{cy}" r="{r * .992}" stroke="#4a4560" stroke-width="{r * .016}"/>',
           f'<circle cx="{cx}" cy="{cy}" r="{r * .865}" stroke="#2c2840" stroke-width="{r * .010}"/>',
           f'<circle cx="{cx}" cy="{cy}" r="{rim}" stroke="url(#metal)" stroke-width="{r * .055}"/>']
    n = 40
    for i in range(n):
        a = 2 * math.pi * i / n
        lean = (1 if i % 2 else -1) * math.radians(48)
        x1, y1 = cx + hub * math.cos(a + lean), cy + hub * math.sin(a + lean)
        x2, y2 = cx + rim * .97 * math.cos(a), cy + rim * .97 * math.sin(a)
        out.append(f'<line x1="{x1:.1f}" y1="{y1:.1f}" x2="{x2:.1f}" y2="{y2:.1f}" '
                   f'stroke="#c9cbd8" stroke-width="{r * .008}"/>')
    out += [f'<circle cx="{cx}" cy="{cy}" r="{hub * 1.12}" fill="#1a1530" stroke="url(#metal)" stroke-width="{r * .03}"/>',
            f'<circle cx="{cx}" cy="{cy}" r="{hub * .72}" stroke="#6d6985" stroke-width="{r * .010}"/>',
            f'<circle cx="{cx}" cy="{cy}" r="{hub * .30}" fill="url(#metal)"/></g>']
    return "".join(out)


def road(y, h, w):
    return "".join(f'<rect x="{w / 4 * i}" y="{y}" width="{w / 4 + 1}" height="{h}" fill="{c}"/>'
                   for i, c in enumerate(STRIPE)) + \
        f'<rect x="0" y="{y}" width="{w}" height="4" fill="#fff" opacity=".28"/>'


DEFS = ('<defs><linearGradient id="metal" x1="0" y1="0" x2="1" y2="1">'
        '<stop offset="0" stop-color="#ffffff"/><stop offset=".5" stop-color="#9b9db0"/>'
        '<stop offset="1" stop-color="#e6e9f0"/></linearGradient></defs>')


def page(kind, w, h, body, guides):
    x, y, sw, sh = SAFE[kind]
    guide = (f'<div style="position:absolute;left:{x}px;top:{y}px;width:{sw}px;height:{sh}px;'
             'outline:6px dashed #0f0"></div>') if guides else ""
    return f"""<!DOCTYPE html><meta charset="utf-8"><style>
*{{margin:0;box-sizing:border-box}}
body{{width:{w}px;height:{h}px;overflow:hidden;position:relative;color:#fff;
 font-family:-apple-system,system-ui;font-weight:900;letter-spacing:-.035em;
 background:radial-gradient(circle at 34% 26%,rgba(255,255,255,.17),transparent 46%),
 linear-gradient(135deg,#241c44,#0e0a1c 62%,#080612)}}
svg{{position:absolute;inset:0}}
.t{{position:absolute;white-space:nowrap}}
.card{{position:absolute;background-repeat:no-repeat;box-shadow:0 40px 110px rgba(0,0,0,.55)}}
</style>{body}{guide}"""


def header(locale, guides):
    w, h = 3840, 1646
    r, ground = 312, 1120
    cx = 1097 + r
    streaks = "".join(
        f'<rect x="{x}" y="{y}" width="{l}" height="7" rx="3" fill="#fff" opacity="{o}"/>'
        for x, y, l, o in [(300, 560, 640, .10), (560, 700, 440, .16), (120, 850, 860, .09),
                           (640, 985, 380, .14)])
    svg = (f'<svg width="{w}" height="{h}">{DEFS}{streaks}'
           f'<ellipse cx="{cx}" cy="{ground + 4}" rx="{r * .8}" ry="16" fill="#000" opacity=".6"/>'
           f'{road(ground, 32, w)}{wheel(cx, ground - r, r)}</svg>')
    lines = "<br>".join(TEXT[locale]["header"])
    return page("header", w, h, svg +
                f'<div class="t" style="left:1808px;top:{ground - r - 140}px;font-size:138px;line-height:1.02">{lines}</div>',
                guides), w, h


def card(shot, box, x, y, width):
    """A rectangle (left, top, right, bottom) of a 1206x2622 screenshot."""
    l, t, r, b = box
    s = width / (r - l)
    return (f'<div class="card" style="left:{x}px;top:{y}px;width:{width}px;height:{(b - t) * s:.0f}px;'
            f'border-radius:{62 * s:.0f}px;background-image:url({shot.as_uri()});'
            f'background-size:{1206 * s:.1f}px auto;background-position:{-l * s:.1f}px {-t * s:.1f}px"></div>')


def search(locale, guides):
    w, h = 3840, 2560
    shots = ROOT / "appstore/screenshots" / locale / "APP_IPHONE_61"
    svg = (f'<svg width="{w}" height="{h}">{DEFS}{wheel(700, 1280, 1010, .16)}'
           f'{road(2290, 74, w)}</svg>')
    lines = "<br>".join(TEXT[locale]["search"])
    x, cw = 2004, 1000
    cards = (card(shots / "01-tanken.png", (37, 892, 1169, 1464), x, 767, cw)
             + card(shots / "03-wartung.png", (37, 892, 1169, 1201), x, 1312, cw)
             + card(shots / "05-teile.png", (37, 1185, 1169, 1376), x, 1625, cw))
    return page("search", w, h, svg +
                f'<div class="t" style="left:836px;top:822px;font-size:256px;line-height:1.2">{lines}</div>'
                + cards, guides), w, h


def render(html, w, h, out):
    with tempfile.TemporaryDirectory() as tmp:
        src = Path(tmp) / "page.html"
        src.write_text(html, encoding="utf-8")
        subprocess.run([CHROME, "--headless=new", "--disable-gpu", "--hide-scrollbars",
                        "--allow-file-access-from-files", "--force-device-scale-factor=1",
                        f"--user-data-dir={tmp}/profile", f"--window-size={w},{h}",
                        f"--screenshot={out}", src.as_uri()],
                       check=True, capture_output=True, timeout=60)


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--guides", action="store_true", help="outline the safe areas")
    ap.add_argument("--out", type=Path, default=ROOT / "appstore/creative")
    args = ap.parse_args()
    for locale in TEXT:
        target = (args.out / locale).resolve()
        target.mkdir(parents=True, exist_ok=True)
        for draw, name in ((header, "PRODUCT_PAGE_HEADER_ASSET"),
                           (search, "APP_STORE_SEARCH_RESULTS_ASSET")):
            html, w, h = draw(locale, args.guides)
            render(html, w, h, target / f"{name}.png")
            print(target / f"{name}.png")


if __name__ == "__main__":
    main()
