#!/usr/bin/env python3
"""Owner menu for the Kia Sportage NQ5 (Gen5W_L 260319): patch the home screen QML.

    mod_260319.py <firmware-root> <out-dir> [--theme qml_new2.0] ...

Reads the stock AppHomeScreen QML below <firmware-root> (the owner's own dump; never shipped) and
writes patched copies to <out-dir>/qml/<theme>/<relative path>, plus <out-dir>/targets.txt:
    <path on the unit>|<staged file name>|<sha256 of the stock file>
iap2_bridge.sh menu-on binds a staged copy over its target only while the unit's file still has
that sha256 (a different firmware is left alone), after baking the per-install token into the
@OM_TOKEN@ placeholder. Nothing here is written to the firmware.

Which files: the 260319 Kia runs the NEW GUI theme (qml_new2.0; the car's DLT logs name only
qml_new2.0 files) with the Advanced home layout (isAdvancedMode true). The Advanced home file
carries the menu pages (QMenuPageNoDrag); QHMI_HomeScreenMain_Wide.qml has none - it is checked
and left alone when the anchors are not there. The page/entry patches are upstream's
(ioniq5-mods/owner-menu/mod.py, read from that file so there is one copy); the home-screen block
(home_260319.qml.in) is ours: no pre-conditioning / EV / camera / fast-confirm cards, a CarPlay
card that drives addioCable's iap2_bridge.sh, a star-button card, the token on every request.
"""
import ast, base64, hashlib, os, re, sys

HERE = os.path.dirname(os.path.abspath(__file__))
UP = os.path.dirname(HERE)                      # ioniq5-mods/owner-menu (upstream)
APP = "app/share/AppHomeScreen"


def upstream_page_block():
    """PAGE from upstream mod.py, without running mod.py (it acts at import)."""
    tree = ast.parse(open(os.path.join(UP, "mod.py"), encoding="utf-8").read())
    for node in tree.body:
        if isinstance(node, ast.Assign) and any(getattr(t, "id", "") == "PAGE" for t in node.targets):
            return ast.literal_eval(node.value)
    raise SystemExit("PAGE not found in upstream mod.py")


def once(s, old, new, what):
    n = s.count(old)
    assert n == 1, "%s: anchor found %dx: %r" % (what, n, old[:70])
    return s.replace(old, new)


def page_with_missing(page):
    """upstream's PAGE plus `extraMissing`: how many extra entries found no free cell (0 when all fit)"""
    page = once(page, "    property var extraEntries: []\n", "    property var extraEntries: []\n"
                "    property int extraMissing: 0   // MOD 260319: extra entries with no free cell on this page\n", "PAGE extraEntries")
    # set once per rebuild (no 0-then-N pair of change signals): the early return reports 0, also for
    # a page model with no rows yet (not "full")
    page = once(page, "        extraModel.clear()\n        if (!extraEntries || extraEntries.length === 0 || !pageModel)\n            return\n",
                "        extraModel.clear()\n        if (!extraEntries || extraEntries.length === 0 || !pageModel || pageModel.getCount() === 0) {\n"
                "            extraMissing = 0\n            return\n        }\n", "PAGE early return")
    page = once(page, "            extraModel.append(e)\n        }\n    }\n",
                "            extraModel.append(e)\n        }\n        extraMissing = extraEntries.length - next\n    }\n", "PAGE loop end")
    return page


def patch_page(s, page):
    return once(s, "    model: pageModel\n", "    model: pageModel\n" + page_with_missing(page), "QMenuPageNoDrag")


def patch_item(s):
    return once(s,
        "property var iconSource: [imgPath+iconN,imgPath+iconP, imgPath+iconF, imgPath+iconD]",
        "// MOD owner-menu: an icon name that is a file: URL is used as it is\n"
        "    function iconUrl(name) { return name.indexOf(\"file:\") === 0 ? name : imgPath + name }\n"
        "    property var iconSource: [iconUrl(iconN), iconUrl(iconP), iconUrl(iconF), iconUrl(iconD)]",
        "QMenuItemNoDragComp")


TAP = "QML_Handler.qmlSendEvtKey(HMIEVENTS.EVT_MAIN_LIST_ITEMCLICKED, _itemID)"
IDX = "pageIndex: allMenuIndex\n"


def home_has_menu(s):
    return s.count(TAP) == 3 and s.count(IDX) == 3 and s.count("import AppHome_Enum 1.0\n") == 1


def page_instances(s):
    """the bodies of the QMenuPageNoDrag { ... } instances in a home file (brace matched)"""
    out = []
    for m in re.finditer(r"\bQMenuPageNoDrag\s*\{", s):
        i, depth = m.end(), 1
        while i < len(s) and depth:
            depth += {"{": 1, "}": -1}.get(s[i], 0)
            i += 1
        out.append(s[m.end():i - 1])
    return out


def patch_home(s, block):
    # what the patch adds must not be there already (a different firmware is refused here, not at load)
    assert "onTotalPagesNormalModeChanged" not in s, "home: the stock root already handles totalPagesNormalMode changes"
    assert len(page_instances(s)) == 3, "home: not three QMenuPageNoDrag instances"
    for inst in page_instances(s):
        for h in ("Component.onCompleted", "Component.onDestruction", "onExtraMissingChanged", "ownerWho"):
            assert h not in inst, "home: a QMenuPageNoDrag instance already has " + h
    s = once(s, "import AppHome_Enum 1.0\n", "import AppHome_Enum 1.0\n"
             "import Qt.labs.folderlistmodel 2.1      // MOD owner-menu: Run from USB lists the stick\n", "home imports")
    s = s.replace(TAP, "root.ownerMenuTapped(_itemID)   // MOD owner-menu")
    s = s.replace(IDX, IDX + "                    extraEntries: allMenuIndex === totalPagesNormalMode - 1"
                             " ? root.ownerEntries : []   // MOD owner-menu\n"
                             "                    property int ownerWho: 0   // MOD owner-menu: this instance, for the last-page-full report\n"
                             "                    onExtraMissingChanged: if (ownerWho > 0) root.ownerRoom(allMenuIndex, ownerWho, extraMissing)   // MOD owner-menu\n"
                             "                    Component.onCompleted: { ownerWho = root.ownerNewWho(); root.ownerRoom(allMenuIndex, ownerWho, extraMissing) }   // MOD owner-menu\n"
                             "                    Component.onDestruction: root.ownerGone(allMenuIndex, ownerWho)   // MOD owner-menu\n")
    assert "id: root" in s and "id: homepage" in s and "function getPageDisplayListModel" in s, "home layout differs"
    i = s.rstrip().rfind("}")
    return s[:i] + block + s[i:]


def check_qml(text, what):
    """Cheap sanity: balanced braces/brackets outside strings and comments, one token placeholder max."""
    depth = {"{": 0, "[": 0, "(": 0}
    pair = {"}": "{", "]": "[", ")": "("}
    i, n, quote = 0, len(text), None
    while i < n:
        c = text[i]
        if quote:
            if c == "\\":
                i += 2
                continue
            if c == quote:
                quote = None
        elif c in "\"'":
            quote = c
        elif text.startswith("//", i):
            j = text.find("\n", i)
            i = n if j < 0 else j
            continue
        elif text.startswith("/*", i):
            j = text.find("*/", i + 2)
            assert j >= 0, what + ": unterminated comment"
            i = j + 2
            continue
        elif c in depth:
            depth[c] += 1
        elif c in pair:
            depth[pair[c]] -= 1
            assert depth[pair[c]] >= 0, "%s: unbalanced %s at offset %d" % (what, c, i)
        i += 1
    assert all(v == 0 for v in depth.values()), "%s: unbalanced %r" % (what, depth)
    assert text.count("@OM_TOKEN@") <= 1, what + ": more than one token placeholder"


def icons_pil(out):
    """With Pillow: upstream's own artwork (owner.b64, logs.b64) fitted into 72x72 inside 99x99."""
    try:
        from PIL import Image
    except ImportError:
        return False
    import io
    for src, name in (("owner.b64", "owner_99.png"), ("logs.b64", "logs_99.png")):
        im = Image.open(io.BytesIO(base64.b64decode(open(os.path.join(UP, src), "rb").read()))).convert("RGBA")
        box = im.getchannel("A").point(lambda a: 255 if a > 24 else 0).getbbox()
        if box:
            im = im.crop(box)
        im.thumbnail((72, 72), Image.LANCZOS)
        canvas = Image.new("RGBA", (99, 99), (0, 0, 0, 0))
        canvas.paste(im, ((99 - im.width) // 2, (99 - im.height) // 2), im)
        canvas.save(os.path.join(out, name))
        print("  icon    ", name, "from", src)
    return True


def icons(out):
    """The 99x99 icons: upstream's artwork with Pillow, else the prebuilt one its installer carries."""
    if icons_pil(out):
        return
    t = open(os.path.join(UP, "install_menu.sh.in"), encoding="utf-8").read()
    for marker, name in (("ICON_B64", "owner_99.png"), ("LOGS_B64", "logs_99.png")):
        m = re.search(r"<<'" + marker + r"'\n(.*?)\n" + marker + r"\n", t, re.DOTALL)
        assert m, "icon heredoc %s not found in install_menu.sh.in" % marker
        png = base64.b64decode(m.group(1))
        assert png[:8] == b"\x89PNG\r\n\x1a\n", name + " is not a PNG"
        open(os.path.join(out, name), "wb").write(png)
        print("  icon    ", name, len(png), "bytes (prebuilt; install Pillow for the separate Logs icon)")


def main(argv):
    if len(argv) < 3:
        raise SystemExit(__doc__)
    src, out = argv[1], argv[2]
    themes = [argv[i + 1] for i in range(3, len(argv) - 1) if argv[i] == "--theme"] or ["qml_new2.0"]
    page = upstream_page_block()
    block = open(os.path.join(HERE, "home_260319.qml.in"), encoding="utf-8").read()
    assert block.count("@OM_TOKEN@") == 1
    os.makedirs(os.path.join(out, "qml"), exist_ok=True)
    targets = []

    def emit(theme, rel, fn):
        p = os.path.join(src, APP, theme, rel)
        raw = open(p, "rb").read()
        stock = raw.decode("utf-8")
        assert "\r" not in stock, rel + ": CRLF line ends - not handled"
        new = fn(stock)
        assert new != stock, rel + ": nothing changed"
        check_qml(new, theme + "/" + rel)
        name = theme.replace("qml_", "") + "_" + os.path.basename(rel)
        open(os.path.join(out, "qml", name), "w", encoding="utf-8", newline="\n").write(new)
        sha = hashlib.sha256(raw).hexdigest()
        targets.append("/%s/%s/%s|%s|%s" % (APP, theme, rel, name, sha))
        print("  patched ", theme + "/" + rel, "->", name)

    # order matters: the two components first, the home file last - a home screen that loads while
    # menu-boot is binding then sees new components with the stock home (compatible), never the reverse
    for theme in themes:
        base = os.path.join(src, APP, theme)
        assert os.path.isdir(base), "no theme dir " + base
        homes = []
        for layout in ("Advanced", "Wide"):
            rel = "HomeScreen/QHMI_HomeScreenMain_%s.qml" % layout
            p = os.path.join(base, rel)
            if not os.path.exists(p):
                print("  absent  ", theme + "/" + rel)
                continue
            if home_has_menu(open(p, encoding="utf-8").read()):
                homes.append(rel)
            else:
                print("  skipped ", theme + "/" + rel, "(no menu pages in this layout - left stock)")
        assert homes, theme + ": no home layout with the three menu pages"
        emit(theme, "component/QMenuPageNoDrag.qml", lambda s: patch_page(s, page))
        emit(theme, "component/QMenuItemNoDragComp.qml", patch_item)
        for rel in homes:
            emit(theme, rel, lambda s: patch_home(s, block))

    with open(os.path.join(out, "targets.txt"), "w") as f:
        f.write("# <path on the unit>|<staged file in menu/qml>|<sha256 of the stock file it may replace>\n")
        f.write("\n".join(targets) + "\n")
    icons(out)
    print("  wrote    targets.txt (%d files)" % len(targets))


if __name__ == "__main__":
    main(sys.argv)
