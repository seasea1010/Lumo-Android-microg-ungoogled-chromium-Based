#!/usr/bin/env python3
"""Lumo Android systematic branding pass.

Replaces the Chrome/Chromium product-name slot with "Lumo" in every
user-visible string that ships in the Android build, at build time
(after all patches are applied, before gn gen).  Adapted from the
desktop systematic pass in thorium-browser/scripts/ci/stage.py.

Why build-time instead of a patch: the string surface is ~1000 GRD
messages plus their translations in 81 locales.  A patch that size
would conflict on every Chromium rebase; this pass re-derives the
edits from whatever tree it is given, is idempotent (a re-run edits
nothing), and fails loudly if an unprotected product-name string
survives, so a silently broken pass cannot ship Chrome strings.

What is touched:
  * GRD/GRDP <message> text nodes under chrome/, components/, ui/,
    extensions/, content/, android_webview/ (test/iOS/ChromeOS trees
    and the Google-Chrome-branded string files, which do not ship in
    this Chromium-flavor build, are skipped).  <ph> placeholder
    spans stay byte-identical.
  * Every XTB translation file under the same roots: entries whose
    grit id changed are re-keyed to the new id and the brand word
    inside the translation is replaced the same way, so no locale
    falls back to English.
  * Android values XML (<string> bodies under res*/values*/), e.g.
    the bookmark/search widget titles in channel_constants.xml.

What is protected (real names, not this app's product slot):
  Chrome Web Store, Google Chrome (except a small name list where
  it plainly means this app), Chrome Apps/App, Chrome Refresh,
  Chrome Enterprise, Chrome for Testing, Gemini in Chrome,
  Chromium attribution ("The Chromium Authors", "the Chromium
  open source project" and its ja form), terms-of-service names,
  and promos for the real Chrome on other platforms.
  Identifiers, class names, pref keys, histogram names, URLs, the
  user agent and the chrome:// scheme are never touched: only
  message/string text nodes are edited.
  One message is rewritten wholesale (NAME_REWRITES): the About
  screen legal-information summary, from Google LLC copyright to
  the Lumo copyright line plus a pointer to the open-source
  license list.

Usage: brand_pass.py <chromium-src-dir>
Prints a summary; exits non-zero on any inconsistency.
"""

import hashlib
import re
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

ROOTS = ("chrome", "components", "ui", "extensions", "content",
         "android_webview")

SKIP_DIR_PARTS = {"test", "tests", "ios", "chromeos", "third_party",
                  "testdata"}
SKIP_FILE_NAMES = {
    # Google-Chrome-branded string files: not part of this
    # Chromium-flavor build (branding_path_product="chromium").
    "google_chrome_strings.grd",
    "components_google_chrome_strings.grd",
    "settings_google_chrome_strings.grdp",
    "locale_settings_google_chromeos.grd",
    "locale_settings_chromiumos.grd",
}

# Messages that name the real Chrome / a real Google service even
# though the word looks like the product slot.
NAME_EXCLUDES = frozenset({
    "IDS_DOWNLOAD_CHROME",
    "IDS_NTP_MOBILE_PROMO_TITLE",
    "IDS_NTP_MOBILE_PROMO_DESCRIPTION",
    "IDS_NTP_MOBILE_PROMO_BODY",
    "IDS_TOS_NOTIFICATION_TITLE",
    "IDS_CHROME_ADDITIONAL_TERMS_OF_SERVICE_TITLE",
    "IDS_ABOUT_VERSION_COPYRIGHT",
    "IDS_VERSION_UI_LICENSE",
})

# Messages rewritten wholesale rather than brand-swapped.  The
# legal-information summary on the About screen must not claim
# Google LLC copyright for this app: it carries the Lumo line
# (same as desktop) and points at the open-source license list,
# where the Chromium/base attributions stay untouched.  The year
# placeholder is kept so the existing format call still works.
# Translations get the same English legal line (legal text is not
# machine-translated here).
NAME_REWRITES = {
    "IDS_LEGAL_INFORMATION_SUMMARY": (
        "\n        Copyright \u00a9 2025\u2013"
        '<ph name="year">%1$d<ex>2026</ex></ph> seasea1010. '
        "All rights reserved. Chromium and other open-source "
        "components are used under their respective licenses; "
        "see Open source licenses.\n      ",
        "Copyright \u00a9 2025\u2013"
        '<ph name="YEAR" /> seasea1010. All rights reserved. '
        "Chromium and other open-source components are used "
        "under their respective licenses; see Open source "
        "licenses.",
    ),
}

# "Google Chrome" that plainly means this app (Android strings are
# written for the Google flavor, so a few product-slot strings say
# the full name).  Everywhere else Google Chrome stays.
GOOGLE_CHROME_AS_PRODUCT = frozenset({
    "IDS_SIGNIN_FRE_SAFETY_TITLE",
    "IDS_ACCESSIBILITY_TOOLBAR_BTN_MENU",
    "IDS_ACCESSIBILITY_CUSTOM_TAB_MENU_WITH_DOT",
    "IDS_KEYBOARD_SHORTCUT_CHROME_FEATURE_GROUP_HEADER",
    "IDS_CHROME_REENGAGEMENT_NOTIFICATION_2_DESCRIPTION",
})

# The (?<=\\n) alternative: Android strings embed literal "\n"
# escapes, and a brand word right after one ("...\n\nChrome
# crashes") must still count as a word start.
_CHROMIUM_RE = re.compile(
    r"(?:(?<![A-Za-z0-9])|(?<=\\n))Chromium(?![A-Za-z0-9])"
    r"(?!(?:<[^>]*>)?\s*(?:Authors|open source|"
    r"オープンソース|プロジェクト|project))")
_CHROME_RE = re.compile(
    r"(?:(?<![A-Za-z0-9])|(?<=\\n))"
    r"(?<!Google )(?<!Gemini in )(?<!Gemini use )"
    r"Chrome(?![A-Za-z0-9])"
    r"(?! Web Store)(?!\s*ウェブストア)(?! Refresh)"
    r"(?! Apps)(?! App)(?! apps)(?! app)(?! Browser Cloud)"
    r"(?! Enterprise)(?! for Testing)(?! Policies)"
    r"(?!'s Terms of Service)(?! Additional Terms)")
_GOOGLE_CHROME_RE = re.compile(r"(?<![A-Za-z0-9])Google Chrome(?![A-Za-z0-9])")


class BrandError(Exception):
    pass


def _has_brand(text):
    return bool(_CHROMIUM_RE.search(text) or _CHROME_RE.search(text))


def _grit_fingerprint(text):
    value = int(hashlib.md5(text.encode("utf-8")).hexdigest()[:16], 16)
    if value & 0x8000000000000000:
        value = -((~value & 0xFFFFFFFFFFFFFFFF) + 1)
    return value


def _grit_message_id(content, meaning=""):
    fp = _grit_fingerprint(content)
    if meaning:
        fp = (_grit_fingerprint(meaning) + (fp << 1)
              + (1 if fp < 0 else 0))
    return str(fp & 0x7FFFFFFFFFFFFFFF)


def _presentable(elem):
    parts = [elem.text or ""]
    for child in elem:
        if child.tag != "ph":
            raise BrandError(
                f"unexpected <{child.tag}> inside message "
                f"{elem.get('name')!r}")
        parts.append((child.get("name") or "").upper())
        parts.append(child.tail or "")
    return "".join(parts).strip()


def _text_nodes(elem):
    nodes = [elem.text or ""]
    for child in elem:
        nodes.append(child.tail or "")
    return nodes


def _xml_tag_end(text, start, desc):
    quote = None
    j = start
    while j < len(text):
        ch = text[j]
        if quote:
            if ch == quote:
                quote = None
        elif ch in "\"'":
            quote = ch
        elif ch == ">":
            return j
        j += 1
    raise BrandError(f"{desc}: unterminated tag at offset {start}")


def _message_spans(text, desc):
    spans = []
    i = 0
    n = len(text)
    while i < n:
        comment = text.find("<!--", i)
        match = re.search(r"<message(?=[\s>])", text[i:])
        mpos = i + match.start() if match else -1
        if comment != -1 and (mpos == -1 or comment < mpos):
            end = text.find("-->", comment)
            if end == -1:
                raise BrandError(f"{desc}: unterminated XML comment")
            i = end + 3
            continue
        if mpos == -1:
            break
        tag_end = _xml_tag_end(text, mpos, desc)
        if text[tag_end - 1] == "/":
            i = tag_end + 1
            continue
        close = text.find("</message>", tag_end)
        if close == -1:
            raise BrandError(f"{desc}: <message> without close")
        spans.append((mpos, close + len("</message>"), tag_end + 1))
        i = close + len("</message>")
    return spans


def _is_attribution(raw):
    return "Chromium" in raw and (
        "open source project" in raw or "オープンソース" in raw)


def _replace_brand(raw, google_chrome_too=False):
    """Replace the product slot in text segments outside <ph>."""
    out = []
    count = 0
    i = 0
    while i < len(raw):
        match = re.search(r"<ph(?=[\s/>])", raw[i:])
        end = i + match.start() if match else len(raw)
        seg = raw[i:end]
        if google_chrome_too:
            seg, k = _GOOGLE_CHROME_RE.subn("Lumo", seg)
            count += k
        seg, k = _CHROMIUM_RE.subn("Lumo", seg)
        count += k
        seg, k = _CHROME_RE.subn("Lumo", seg)
        count += k
        out.append(seg)
        if not match:
            break
        start = end
        tag_end = _xml_tag_end(raw, start, "ph")
        if raw[tag_end - 1] == "/":
            out.append(raw[start:tag_end + 1])
            i = tag_end + 1
        else:
            close = raw.find("</ph>", tag_end)
            if close == -1:
                raise BrandError("unterminated <ph> element")
            out.append(raw[start:close + len("</ph>")])
            i = close + len("</ph>")
    return "".join(out), count


def _iter_files(src, suffixes):
    for root in ROOTS:
        base = src / root
        if not base.is_dir():
            continue
        for path in sorted(base.rglob("*")):
            if path.suffix not in suffixes or not path.is_file():
                continue
            rel = path.relative_to(src)
            if SKIP_DIR_PARTS & set(rel.parts):
                continue
            if path.name in SKIP_FILE_NAMES:
                continue
            yield rel, path


def brand_grd_files(src):
    """Edit GRD/GRDP messages; return (edited, id_ops, final_ids)."""
    id_ops = {}     # old grit id -> (new grit id, google_chrome_too)
    known_ids = {}  # grit id -> presentable content (pre-edit)
    final_ids = set()
    total = 0
    name_re = re.compile(r'\bname\s*=\s*"([^"]+)"')
    for rel, path in _iter_files(src, {".grd", ".grdp"}):
        text = path.read_text(encoding="utf-8")
        if "Chrome" not in text and "Chromium" not in text:
            continue
        try:
            root = ET.fromstring(text.encode("utf-8"))
        except ET.ParseError as exc:
            raise BrandError(f"{rel}: cannot parse: {exc}")
        elems = [e for e in root.iter("message")]
        spans = _message_spans(text, str(rel))
        if len(spans) != len(elems):
            raise BrandError(
                f"{rel}: {len(spans)} raw spans for {len(elems)} "
                "parsed messages; refusing to edit by position")
        edits = []
        for elem, (start, end, body_start) in zip(elems, spans):
            name = elem.get("name") or ""
            seg_name = name_re.search(text[start:body_start])
            if not seg_name or seg_name.group(1) != name:
                raise BrandError(f"{rel}: span/name mismatch {name!r}")
            try:
                content = _presentable(elem)
            except BrandError:
                # A message with non-<ph> children (rare); leave it
                # and let the invariant check judge it.
                continue
            meaning = elem.get("meaning") or ""
            old_id = _grit_message_id(content, meaning)
            prev = known_ids.setdefault(old_id, content)
            if prev != content:
                raise BrandError(
                    f"{rel}: grit id collision for {name}")
            nodes = _text_nodes(elem)
            google_too = name in GOOGLE_CHROME_AS_PRODUCT
            candidate = any(_has_brand(t) for t in nodes) or (
                google_too and any(
                    _GOOGLE_CHROME_RE.search(t) for t in nodes)) or (
                name in NAME_REWRITES)
            if not candidate or name in NAME_EXCLUDES or (
                    _is_attribution("".join(nodes))
                    and not any(_CHROME_RE.search(t) for t in nodes)):
                final_ids.add(old_id)
                continue
            body = text[body_start:end - len("</message>")]
            if name in NAME_REWRITES:
                new_body = NAME_REWRITES[name][0]
                n = 0 if new_body == body else 1
            else:
                new_body, n = _replace_brand(body, google_too)
            if n == 0:
                final_ids.add(old_id)
                continue
            new_seg = text[start:body_start] + new_body + "</message>"
            new_elem = ET.fromstring(new_seg.encode("utf-8"))
            new_content = _presentable(new_elem)
            new_id = _grit_message_id(new_content, meaning)
            op = (new_id, google_too,
                  NAME_REWRITES[name][1]
                  if name in NAME_REWRITES else None)
            if old_id in id_ops and id_ops[old_id] != op:
                raise BrandError(
                    f"{rel}: {name} re-keyed inconsistently")
            id_ops[old_id] = op
            final_ids.add(new_id)
            edits.append((start, end, new_seg))
        if edits:
            for start, end, new_seg in sorted(edits, reverse=True):
                text = text[:start] + new_seg + text[end:]
            path.write_bytes(text.encode("utf-8"))
            total += len(edits)
    for old_id, (new_id, _g, _r) in id_ops.items():
        if new_id in known_ids and old_id != new_id:
            # New id already belongs to a different pre-existing
            # message; re-keying would steal its translations.
            # Only fatal if that message stays at the id.
            if new_id in final_ids and new_id not in id_ops:
                raise BrandError(
                    f"new grit id {new_id} collides with an "
                    "unchanged message; refusing to re-key")
    return total, id_ops, final_ids


_TRANSLATION_RE = re.compile(
    r'<translation id="(\d+)">(.*?)</translation>', re.S)


def brand_xtb_files(src, id_ops, final_ids):
    """Re-key XTB entries for edited messages, all locales."""
    total = 0
    files_changed = 0
    if not id_ops:
        return total, files_changed
    dest_ids = {v[0] for v in id_ops.values()}
    for rel, path in _iter_files(src, {".xtb"}):
        text = path.read_text(encoding="utf-8")
        if not any(f'id="{old}"' in text for old in id_ops):
            continue
        existing = {}
        for m in _TRANSLATION_RE.finditer(text):
            existing.setdefault(m.group(1), m.group(2))
        out = []
        last = 0
        changed = 0
        claimed = set()
        for m in _TRANSLATION_RE.finditer(text):
            old_id, body = m.group(1), m.group(2)
            if old_id not in id_ops:
                # An unedited entry whose id is the destination of
                # a re-keying: its body may still carry the brand
                # word (the edited English now equals this
                # message's English), so brand-replace it in place.
                if old_id in dest_ids:
                    new_body, n = _replace_brand(body)
                    if n:
                        out.append(text[last:m.start()])
                        out.append(f'<translation id="{old_id}">'
                                   f"{new_body}</translation>")
                        last = m.end()
                        changed += 1
                continue
            new_id, google_too, rewrite_xtb = id_ops[old_id]
            if rewrite_xtb is not None:
                new_body = rewrite_xtb
            else:
                new_body, _ = _replace_brand(body, google_too)
            out.append(text[last:m.start()])
            if old_id in final_ids:
                # An unedited twin still uses the old id; keep the
                # old entry and add the re-keyed one next to it.
                out.append(m.group(0))
                if new_id not in existing and new_id not in claimed:
                    out.append(f'\n<translation id="{new_id}">'
                               f"{new_body}</translation>")
                    claimed.add(new_id)
                    changed += 1
            else:
                if new_id in claimed or (
                        new_id in existing and new_id != old_id
                        and new_id not in id_ops):
                    # Destination already served: either two edited
                    # messages merged into one English string
                    # ("Chrome" and "Chromium" both -> "Lumo", first
                    # translation wins) or an unedited message
                    # already owns the destination id.  Drop the
                    # stale entry; the merged message keeps a
                    # translation either way.
                    changed += 1
                else:
                    out.append(f'<translation id="{new_id}">'
                               f"{new_body}</translation>")
                    claimed.add(new_id)
                    changed += 1
            last = m.end()
        if changed:
            out.append(text[last:])
            path.write_bytes("".join(out).encode("utf-8"))
            total += changed
            files_changed += 1
    return total, files_changed


_STRING_RE = re.compile(
    r'(<string\b[^>]*\bname="([^"]+)"[^>]*>)(.*?)(</string>)', re.S)


def brand_values_xml(src):
    """Android values XML <string> bodies (widget titles etc.)."""
    total = 0
    for root in ROOTS:
        base = src / root
        if not base.is_dir():
            continue
        for path in sorted(base.rglob("*.xml")):
            rel = path.relative_to(src)
            if SKIP_DIR_PARTS & set(rel.parts):
                continue
            if not any(p.startswith("values") for p in rel.parts):
                continue
            if not any(p.startswith("res") for p in rel.parts):
                continue
            text = path.read_text(encoding="utf-8", errors="strict")
            if "Chrome" not in text and "Chromium" not in text:
                continue

            def repl(m):
                nonlocal total
                body = m.group(3)
                if "<" in body:
                    return m.group(0)
                new_body, n = _replace_brand(body)
                if n:
                    total += 1
                    return m.group(1) + new_body + m.group(4)
                return m.group(0)

            new_text = _STRING_RE.sub(repl, text)
            if new_text != text:
                path.write_bytes(new_text.encode("utf-8"))
    return total


def brand_flag_descriptions(src):
    """chrome://flags entry names/descriptions are C++ string
    literals in flag_descriptions.h, outside the GRD system."""
    path = src / "chrome/browser/flag_descriptions.h"
    if not path.is_file():
        return 0
    text = path.read_text(encoding="utf-8")
    total = 0

    def repl(m):
        nonlocal total
        body = m.group(1)
        new_body, n = _replace_brand(body)
        if n:
            total += n
            return '"' + new_body + '"'
        return m.group(0)

    new_text = re.sub(r'"((?:[^"\\]|\\.)*)"', repl, text)
    if new_text != text:
        path.write_bytes(new_text.encode("utf-8"))
    return total


def brand_ntp_tiles(src):
    """Default NTP tiles added by the Remove-ntp-sites patch point
    at chrome://flags and chrome://version; only their titles are
    product slot (the URLs and the external Ungoogled Chromium
    tile stay)."""
    path = src / ("components/ntp_tiles/resources/"
                  "default_popular_sites.json")
    if not path.is_file():
        return 0
    text = path.read_text(encoding="utf-8")
    total = 0
    for old, new in (('"title": "Chrome Flags"',
                      '"title": "Lumo Flags"'),
                     ('"title": "Chrome Version"',
                      '"title": "Lumo Version"')):
        if old in text:
            text = text.replace(old, new)
            total += 1
    if total:
        path.write_bytes(text.encode("utf-8"))
    return total


def check_invariant(src):
    """No unprotected product-slot string may survive in GRD."""
    remaining = []
    for rel, path in _iter_files(src, {".grd", ".grdp"}):
        text = path.read_text(encoding="utf-8")
        if "Chrome" not in text and "Chromium" not in text:
            continue
        root = ET.fromstring(text.encode("utf-8"))
        for elem in root.iter("message"):
            name = elem.get("name") or ""
            if name in NAME_EXCLUDES:
                continue
            try:
                nodes = _text_nodes(elem)
            except BrandError:
                continue
            if _is_attribution("".join(nodes)) and not any(
                    _CHROME_RE.search(t) for t in nodes):
                continue
            google_too = name in GOOGLE_CHROME_AS_PRODUCT
            if name in NAME_REWRITES and (
                    "Google LLC" in "".join(nodes)
                    or "seasea1010" not in "".join(nodes)):
                remaining.append(f"{rel}: {name} (unrewritten)")
            elif name not in NAME_REWRITES and (
                    any(_has_brand(t) for t in nodes) or (
                        google_too and any(
                            _GOOGLE_CHROME_RE.search(t)
                            for t in nodes))):
                remaining.append(f"{rel}: {name}")
    return remaining


def main(argv):
    if len(argv) != 2:
        print(__doc__)
        return 2
    src = Path(argv[1])
    if not (src / "chrome").is_dir():
        print(f"brand_pass: {src} does not look like a Chromium "
              "src tree", file=sys.stderr)
        return 1
    try:
        grd_edited, id_ops, final_ids = brand_grd_files(src)
        xtb_edited, xtb_files = brand_xtb_files(src, id_ops, final_ids)
        xml_edited = brand_values_xml(src)
        flag_edited = brand_flag_descriptions(src)
        tile_edited = brand_ntp_tiles(src)
        remaining = check_invariant(src)
    except BrandError as exc:
        print(f"brand_pass: FATAL: {exc}", file=sys.stderr)
        return 1
    print(f"brand_pass: GRD messages edited: {grd_edited}")
    print(f"brand_pass: XTB entries re-keyed: {xtb_edited} "
          f"in {xtb_files} files")
    print(f"brand_pass: values XML strings edited: {xml_edited}")
    print(f"brand_pass: flag description words edited: "
          f"{flag_edited}")
    print(f"brand_pass: NTP tile titles edited: {tile_edited}")
    if remaining:
        print(f"brand_pass: FATAL: {len(remaining)} unprotected "
              "product-slot strings remain:", file=sys.stderr)
        for item in remaining[:50]:
            print(f"  {item}", file=sys.stderr)
        return 1
    print("brand_pass: invariant OK (no unprotected Chrome/"
          "Chromium product-slot strings remain)")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
