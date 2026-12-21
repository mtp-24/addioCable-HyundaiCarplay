#!/usr/bin/env python3
"""Desk test for the Owner menu QML patcher (third_party/ioniq5-mods/owner-menu/port-260319/mod_260319.py).

    python3 templates/test/mod_260319_test.py

Needs no firmware: the home screen and the two components are small hand-written stubs that carry
only the anchors the patcher looks for (no Kia/LG content). Checks that every anchor matches exactly
once (three times for the per-page ones), that the inserted lines are there, that the last-page-full
report is wired per page, and that a stub with a doubled or missing anchor is refused. The page
block is upstream's PAGE from ioniq5-mods/owner-menu/mod.py, patched by page_with_missing().
"""
import os, re, sys, tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
PORT = os.path.join(ROOT, "third_party", "ioniq5-mods", "owner-menu", "port-260319")
sys.dont_write_bytecode = True   # nothing written next to the port scripts
sys.path.insert(0, PORT)
import mod_260319 as m  # noqa: E402  (the module only acts under __main__)

fails = 0


def check(cond, what):
    global fails
    print(("PASS  " if cond else "FAIL  ") + what)
    if not cond:
        fails += 1


def refused(fn, what):
    try:
        fn()
    except AssertionError:
        check(True, what)
    else:
        check(False, what)


PAGE_STUB = """import QtQuick 2.0
GridView {
    id: root
    property var pageModel
    model: pageModel
    delegate: Item { }
}
"""
ITEM_STUB = """import QtQuick 2.0
Item {
    property string imgPath: ""
    property string iconN: ""
    property string iconP: ""
    property string iconF: ""
    property string iconD: ""
    property var iconSource: [imgPath+iconN,imgPath+iconP, imgPath+iconF, imgPath+iconD]
}
"""


def home_stub():
    page = """    Component {
        id: listPage%d
        Item {
            property int allMenuIndex: %d
            QMenuPageNoDrag {
                    pageIndex: allMenuIndex
                    pageModel: getPageDisplayListModel(allMenuIndex)
                    onItemClicked: {
                        QML_Handler.qmlSendEvtKey(HMIEVENTS.EVT_MAIN_LIST_ITEMCLICKED, _itemID)
                    }
            }
        }
    }
"""
    return ("import QtQuick 2.0\nimport AppHome_Enum 1.0\n\nItem {\n    id: root\n"
            "    property int totalPagesNormalMode: 0\n"
            "    function getPageDisplayListModel(i) { return null }\n"
            "    Item { id: homepage }\n"
            + "".join(page % (n, n - 1) for n in (1, 2, 3)) + "}\n")


# ---------------------------------------------------------------- page component
up = m.upstream_page_block()
for a in ("    property var extraEntries: []\n",
          "        extraModel.clear()\n        if (!extraEntries || extraEntries.length === 0 || !pageModel)\n            return\n",
          "            extraModel.append(e)\n        }\n    }\n"):
    check(up.count(a) == 1, "upstream PAGE anchor matches once: %r" % a.strip().splitlines()[0][:50])
pg = m.page_with_missing(up)
check(pg.count("property int extraMissing: 0") == 1, "page: extraMissing property added once")
sets = re.findall(r"^\s*extraMissing = (.*)$", pg, re.M)
check(sets == ["0", "extraEntries.length - next"],
      "page: extraMissing assigned once per path (early return 0, end N), never 0-then-N: %r" % sets)
body = pg[pg.index("function rebuildExtra"):]
body = body[:body.index("\n    }\n")]
check(body.index("extraModel.clear()") < body.index("extraMissing = 0") < body.index("return"),
      "page: the early return sets 0 inside its own block")
check("|| !pageModel || pageModel.getCount() === 0) {" in body,
      "page: a page model with no rows takes the early return (0, not 'full')")
page_out = m.patch_page(PAGE_STUB, up)
check(page_out.count("    model: pageModel\n") == 1 and "function rebuildExtra" in page_out, "patch_page: block inserted after model: pageModel")
m.check_qml(page_out, "page stub")
check(True, "patched page stub: balanced braces")
refused(lambda: m.patch_page(PAGE_STUB.replace("    model: pageModel\n", "    model: pageModel\n" * 2), up), "patch_page: a doubled anchor is refused")
refused(lambda: m.patch_page(PAGE_STUB.replace("    model: pageModel\n", ""), up), "patch_page: a missing anchor is refused")
refused(lambda: m.page_with_missing(up.replace("            return\n", "            return;\n", 1)), "page_with_missing: an upstream change in the early return is refused")

# ---------------------------------------------------------------- item component
item_out = m.patch_item(ITEM_STUB)
check("function iconUrl(name)" in item_out and "iconUrl(iconN)" in item_out, "patch_item: file: URL icons")
refused(lambda: m.patch_item(ITEM_STUB + ITEM_STUB), "patch_item: a doubled anchor is refused")

# ---------------------------------------------------------------- home screen
block = open(os.path.join(PORT, "home_260319.qml.in"), encoding="utf-8").read()
h = home_stub()
check(m.home_has_menu(h), "home stub: has the three menu pages (TAP x3, IDX x3, one import)")
out = m.patch_home(h, block)
check(out.count("import Qt.labs.folderlistmodel 2.1") == 1, "home: folderlistmodel import added once")
check(out.count("root.ownerMenuTapped(_itemID)") == 3 and m.TAP not in out, "home: all three taps go to ownerMenuTapped")
for line in ("extraEntries: allMenuIndex === totalPagesNormalMode - 1 ? root.ownerEntries : []",
             "property int ownerWho: 0",
             "onExtraMissingChanged: if (ownerWho > 0) root.ownerRoom(allMenuIndex, ownerWho, extraMissing)",
             "Component.onCompleted: { ownerWho = root.ownerNewWho(); root.ownerRoom(allMenuIndex, ownerWho, extraMissing) }",
             "Component.onDestruction: root.ownerGone(allMenuIndex, ownerWho)"):
    check(out.count(line) == 3, "home: on each of the 3 pages: " + line.split(":")[0])
check(out.count("function ownerRoom(page, who, n)") == 1 and out.count("function ownerGone(page, who)") == 1
      and out.count("function ownerNewWho()") == 1 and out.count("property int ownerSent: 0") == 1
      and "root.ownerMissingByPage[root.totalPagesNormalMode - 1]" in out and "if (!e) return" in out
      and "e.n === root.ownerSent" in out and out.count("onTotalPagesNormalModeChanged") == 1,
      "home block: per-instance counts, the current last page read when the timer fires, unknown left alone, a count sent once")
check(out.count("id: ownerRetry; interval: 60000") == 1 and 'text.indexOf("already") === 0' in out and "ownerRetry.restart()" in out,
      "home block: the report repeats every 60 s until the helper answers 'already'")
check(out.count("@OM_TOKEN@") == 1, "home: one token placeholder")
check(out.rstrip().endswith("}") and out.index(block) > out.index("id: listPage3"), "home: block inserted inside the root item, at its end")
m.check_qml(out, "home stub")
check(True, "patched home stub: balanced braces")
refused(lambda: m.patch_home(h.replace("import AppHome_Enum 1.0\n", "import AppHome_Enum 1.0\n" * 2), block), "patch_home: a doubled import anchor is refused")
refused(lambda: m.patch_home(h.replace("    Item { id: homepage }\n", "    Item { id: homepage }\n    onTotalPagesNormalModeChanged: {}\n"), block),
        "patch_home: a stock root that already has onTotalPagesNormalModeChanged is refused")
for hk in ("Component.onCompleted: {}", "Component.onDestruction: {}", "onExtraMissingChanged: {}"):
    refused(lambda: m.patch_home(h.replace("                    pageIndex: allMenuIndex\n",
                                           "                    pageIndex: allMenuIndex\n                    " + hk + "\n", 1), block),
            "patch_home: a page instance that already has " + hk.split(":")[0] + " is refused")
check(not m.home_has_menu(h.replace(m.IDX, "", 1)), "home_has_menu: two pages only -> not patched")
check(not m.home_has_menu(h + "// " + m.TAP + "\n"), "home_has_menu: a fourth tap anchor -> not patched")

# ---------------------------------------------------------------- Owner page: the phone-projection card
def card_block(src, ident):
    a = src.index("id: " + ident)
    a = src.rindex("Rectangle {", 0, a)
    depth, i = 0, a
    while True:
        c = src[i]
        if c == "{": depth += 1
        elif c == "}":
            depth -= 1
            if depth == 0: return src[a:i + 1]
        i += 1


def num(txt, key):
    if key == "pixelSize":
        key = r"font\.pixelSize"
    mm = re.search(r"(?<![A-Za-z.])" + key + r":\s*([0-9]+)(?![0-9]*\s*\*)", txt)
    return int(mm.group(1)) if mm else None


card = card_block(block, "projCard")
cw, ch = num(card, "width"), num(card, "height")
check((cw, ch) == (560, 360) and "height: 360; clip: true" in block, "Owner page: the phone-projection card is 560x360, as tall as the card strip")
inner = card[card.index("\n") + 1:]
items, lines = [], inner.splitlines()
for ln in lines:
    st = ln.strip()
    if not re.match(r"(Text|Rectangle) \{ x: 28; y: [0-9]+", st) and not re.match(r"x: 28( \+ index \* 172)?; y: [0-9]+", st):
        continue
    y = num(st, "y"); rh = num(st, "height")
    if rh is None:
        fs = num(st, "pixelSize")
        if fs is None:   # a Text whose font size is on the next line
            nxt = lines[lines.index(ln) + 1]
            fs = num(nxt, "pixelSize")
        rh = int(round((fs or 24) * 1.4))
    rw = num(st, "width") or 504
    items.append((y, y + rh, rw, st[:40]))
items.sort()
check(len(items) == 6, "phone-projection card: title, mode line, mode buttons, switch row, note, footer found (%d)" % len(items))
check(all(0 < y0 and y1 <= ch - 12 and 28 + iw <= cw - 28 for y0, y1, iw, _ in items),
      "phone-projection card: every row fits inside the card with its 28 px margins")
check(all(items[i][1] <= items[i + 1][0] for i in range(len(items) - 1)),
      "phone-projection card: rows do not overlap: " + ", ".join("%d-%d" % (a, b) for a, b, _, _ in items))
check(28 + 2 * 172 + 160 <= cw - 28 and 172 > 160, "phone-projection card: the three mode buttons fit side by side without touching")
for want in ('root.ownerCall("/mode", "m=" + k', 'root.ownerCall("/phoneui", on ? "on=1" : "on=0"', '{ k: "carplay", label: "CarPlay" }',
             '{ k: "aa", label: "Android Auto" }', '{ k: "both", label: "Both" }', 'text: "Phone-screen edits"',
             'st["modestick"]', 'st["phoneuiforced"] === "stick"', 'Forced off by iap2_noui on the USB stick.'):
    check(want in block, "Owner page block has: " + want)
# wrapped notes: an estimated line count (average glyph 0.55 em, line 1.2 em) fits their height
import math
wraps = re.findall(r"Text \{ x: 28; y: [0-9]+; width: ([0-9]+); height: ([0-9]+); wrapMode: Text.WordWrap;[^\n]*font.pixelSize: ([0-9]+)\n(?:[^\n]*\n)*?\s*text: ([^\n]+)", card)
fit_ok = len(wraps) == 2
for tw, th, fs, txt in wraps:
    longest = max(len(t) for t in re.findall(r'"([^"]*)"', txt))
    nl = math.ceil(longest * 0.55 * int(fs) / int(tw))
    fit_ok = fit_ok and nl * int(fs) * 1.2 <= int(th)
check(fit_ok, "phone-projection card: the two wrapped notes fit their boxes (%d found)" % len(wraps))
check('"Both apply at the next Start, or the next boot with Start at boot on."' in card, "phone-projection card footer: next Start, or next boot with Start at boot on")
check("property bool sel: root.stateSeen && root.wmode === modelData.k" in card and "root.stateSeen && root.phoneUiOn" in card,
      "phone-projection card: nothing highlighted until the first /state")
check(re.search(r"id: phoneUiArea; anchors.fill: parent; enabled: root.stateSeen", card) is not None,
      "phone-projection card: the phone-screen switch takes no tap before the first /state")
check(all(x in block for x in ('"Wireless mode", true)', '"Phone-screen edits", true)', '"Start at boot", true)', '"Start-up notice", true)'))
      and "if (resync) root.refreshToggles()" in block, "Owner page: mode, phone-screen, start-at-boot and notice switches re-read /state after their call")
check(block.index("id: projCard") > block.index('"WIRELESS CARPLAY"') and block.index("id: projCard") < block.index("STAR BUTTON"),
      "phone-projection card sits right after the wireless CarPlay card (visible without scrolling)")

# ---------------------------------------------------------------- the whole build on a stub tree
with tempfile.TemporaryDirectory() as t:
    src, dst = os.path.join(t, "fw"), os.path.join(t, "out")
    base = os.path.join(src, m.APP, "qml_new2.0")
    for rel, text in (("component/QMenuPageNoDrag.qml", PAGE_STUB), ("component/QMenuItemNoDragComp.qml", ITEM_STUB),
                      ("HomeScreen/QHMI_HomeScreenMain_Advanced.qml", h),
                      ("HomeScreen/QHMI_HomeScreenMain_Wide.qml", "import QtQuick 2.0\nItem { }\n")):
        os.makedirs(os.path.dirname(os.path.join(base, rel)), exist_ok=True)
        open(os.path.join(base, rel), "w").write(text)
    devnull = open(os.devnull, "w"); so = sys.stdout; sys.stdout = devnull
    try:
        m.main(["mod_260319.py", src, dst])
    finally:
        sys.stdout = so; devnull.close()
    tg = [l for l in open(os.path.join(dst, "targets.txt")).read().splitlines() if l and not l.startswith("#")]
    check(len(tg) == 3 and tg[-1].startswith("/app/share/AppHomeScreen/qml_new2.0/HomeScreen/QHMI_HomeScreenMain_Advanced.qml|"),
          "main(): 3 targets, the home file last, the Wide layout without menu pages left stock")

print("ALL PASS" if not fails else "%d FAILED" % fails)
sys.exit(1 if fails else 0)
