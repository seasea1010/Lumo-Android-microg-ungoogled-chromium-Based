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
    falls back to English.  A translation may say "Google Chrome"
    where the English only says "Chrome" (e.g. ja "Google Chrome
    をデフォルトのブラウザにする" for "Make Chrome your default
    browser"); that is still this app's product slot, so re-keyed
    translations get the Google-Chrome replacement too unless the
    English itself contains "Google Chrome" as a real name.
  * chrome://flags display strings (flag_descriptions.h and
    friends, about_flags.cc choice labels), translated to
    Japanese from lumo_flag_translations.json after the brand
    replacement above, with full-coverage checks.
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
import json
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
    # Biometric re-auth prompts ("Google Chrome is trying to ...")
    # and the Pix value-prop line name this app, not the real
    # Chrome; they ship on Android in components strings.
    "IDS_PAYMENTS_AUTOFILL_FILLING_MANDATORY_REAUTH",
    "IDS_PAYMENTS_AUTOFILL_SETTINGS_TOGGLE_MANDATORY_REAUTH",
    "IDS_PAYMENTS_AUTOFILL_SETTINGS_EDIT_MANDATORY_REAUTH",
    "IDS_AUTOFILL_AI_FILLING_REAUTH",
    "IDS_AUTOFILL_AI_VIEWING_REAUTH",
    "IDS_AUTOFILL_AI_UPDATE_REAUTH_REQUIREMENT",
    "IDS_PASSWORD_MANAGER_FILLING_REAUTH",
    "IDS_PASSWORD_MANAGER_TURN_ON_FILLING_REAUTH_WIN",
    "IDS_PASSWORD_MANAGER_TURN_OFF_FILLING_REAUTH_WIN",
    "IDS_PIX_ACCOUNT_LINKING_SUCCESS_SCREEN_VALUE_PROP_MESSAGE_1",
    # Translation-only "Google Chrome": the English says "Chrome"
    # (default-browser promo) or no brand at all (media-router
    # "About", uk "About Google Chrome"), but a locale names this
    # app in full.  Listing a name also forces its translations
    # through the XTB cleanup even when a conditional English
    # variant carries no brand word to edit (re-auth variants).
    "IDS_DEFAULT_BROWSER_PROMO_CARD_TITLE",
    "IDS_MEDIA_ROUTER_ABOUT",
})

# "Gemini in Chrome" is a Google service name and stays, but
# "let Gemini use Chrome auto browse" names this app and must
# become Lumo (no "Gemini use" lookbehind).
# The (?<=\\n) alternative: Android strings embed literal "\n"
# escapes, and a brand word right after one ("...\n\nChrome
# crashes") must still count as a word start.
_CHROMIUM_RE = re.compile(
    r"(?:(?<![A-Za-z0-9])|(?<=\\n))Chromium(?![A-Za-z0-9])"
    r"(?!(?:<[^>]*>)?\s*(?:Authors|open source|"
    r"オープンソース|プロジェクト|project))")
_CHROME_RE = re.compile(
    r"(?:(?<![A-Za-z0-9])|(?<=\\n))"
    r"(?<!Google )(?<!Gemini in )"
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
    known_ids = {}  # grit id -> (content, meaning, name) pre-edit
    dest_info = {}  # new grit id -> (content, meaning, name) post-edit
    final_ids = set()
    total = 0
    name_re = re.compile(r'\bname\s*=\s*"([^"]+)"')
    for rel, path in _iter_files(src, {".grd", ".grdp"}):
        text = path.read_text(encoding="utf-8")
        if "Chrome" not in text and "Chromium" not in text and not any(
                name in text for name in GOOGLE_CHROME_AS_PRODUCT):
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
            prev = known_ids.setdefault(
                old_id, (content, meaning, name))
            if prev[:2] != (content, meaning):
                raise BrandError(
                    f"{rel}: grit id collision for {name}")
            nodes = _text_nodes(elem)
            google_too = name in GOOGLE_CHROME_AS_PRODUCT
            # A listed name is a candidate even when this English
            # variant carries no brand word: its translations may
            # still say "Google Chrome" and need the XTB cleanup.
            candidate = any(_has_brand(t) for t in nodes) or (
                google_too) or (name in NAME_REWRITES)
            if not candidate or name in NAME_EXCLUDES or (
                    not google_too
                    and _is_attribution("".join(nodes))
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
                if google_too and name not in NAME_REWRITES:
                    # English unchanged, so the grit id stays; a
                    # self-mapping op still routes the translations
                    # through the Google-Chrome cleanup in place.
                    prev_op = id_ops.get(old_id)
                    if prev_op is None or prev_op[0] == old_id:
                        id_ops[old_id] = (old_id, True, None)
                continue
            new_seg = text[start:body_start] + new_body + "</message>"
            new_elem = ET.fromstring(new_seg.encode("utf-8"))
            new_content = _presentable(new_elem)
            new_id = _grit_message_id(new_content, meaning)
            # XTB flag, wider than the GRD flag: when the English
            # has no "Google Chrome" of its own, a translation that
            # says it is naming this app in full (the product slot
            # was plain "Chrome"/"Chromium"), so replace it there
            # too.  When the English does contain "Google Chrome"
            # and the name is not listed, it is a real-name mention
            # (terms-of-service titles etc.) and stays.
            xtb_google_too = google_too or not any(
                _GOOGLE_CHROME_RE.search(t) for t in nodes)
            op = (new_id, xtb_google_too,
                  NAME_REWRITES[name][1]
                  if name in NAME_REWRITES else None)
            if old_id in id_ops:
                prev_new, prev_google, prev_rewrite = id_ops[old_id]
                if prev_new != new_id or prev_rewrite != op[2]:
                    raise BrandError(
                        f"{rel}: {name} re-keyed inconsistently")
                # Same source text under two names, only one of
                # them in GOOGLE_CHROME_AS_PRODUCT (e.g. the
                # payments re-auth prompt): the shared translation
                # may say "Google Chrome", so keep the wider
                # replacement for the XTB body.
                op = (new_id, prev_google or xtb_google_too, op[2])
            id_ops[old_id] = op
            dest_info.setdefault(
                new_id, (new_content, meaning, name))
            final_ids.add(new_id)
            edits.append((start, end, new_seg))
        if edits:
            for start, end, new_seg in sorted(edits, reverse=True):
                text = text[:start] + new_seg + text[end:]
            path.write_bytes(text.encode("utf-8"))
            total += len(edits)
    for old_id, (new_id, _g, _r) in id_ops.items():
        if new_id in known_ids and old_id != new_id:
            # New id already belongs to a pre-existing message.
            # That is a legitimate merge when the edited English
            # now equals that message's English exactly (content
            # and meaning): e.g. the single-word "Chrome" /
            # "Chromium" product name becomes "Lumo", which an
            # Own message (IDS_LUMO_HUB_TITLE) already says.
            # Grit itself dedupes identical messages onto one id,
            # and brand_xtb_files already merges the translations
            # (the destination entry wins).  Only a destination
            # whose content or meaning differs would steal another
            # message's translations, so only that stays fatal,
            # and only if that message stays at the id.
            if new_id in final_ids and new_id not in id_ops:
                known_content, known_meaning, known_name = \
                    known_ids[new_id]
                new_content, new_meaning, new_name = \
                    dest_info[new_id]
                if (known_content, known_meaning) != (
                        new_content, new_meaning):
                    raise BrandError(
                        f"new grit id {new_id} for {new_name} "
                        f"({new_content!r}) collides with "
                        f"unchanged {known_name} "
                        f"({known_content!r}); refusing to "
                        "re-key")
    return total, id_ops, final_ids


_TRANSLATION_RE = re.compile(
    r'<translation id="(?P<id>\d+)"(?P<attrs>[^>]*)>'
    r'(?P<body>.*?)</translation>', re.S)
_GENDER_RE = re.compile(r'\bgender="([^"]*)"')


def _translation_key(match):
    """Grit's clique key within one XTB file: (id, gender).

    Two entries with the same key make grit assert in clique.py
    (``(language, gender) not in self.clique``), so every path
    below treats the key, not the bare id, as the identity of an
    entry.  Gender variants of one id are distinct entries and
    must both survive (and both be re-keyed)."""
    gender = _GENDER_RE.search(match.group("attrs"))
    return (match.group("id"),
            gender.group(1) if gender else "")


def brand_xtb_files(src, id_ops, final_ids):
    """Re-key XTB entries for edited messages, all locales.

    Also removes duplicate (id, gender) entries.  Patch-added
    translations are the usual source: an Own patch appending a
    ja entry for a generic word ("Save", "Cancel", "Password",
    "Turn off") reuses the content-hash id an upstream message
    with the same English already has in the same XTB, and grit
    then asserts on the duplicate clique key.  The first entry
    (the upstream one) wins; later duplicates are dropped.
    The same claiming discipline covers re-key merges: a
    destination already served by a kept entry (unedited owner,
    self-mapped listed name, or an unedited twin kept under the
    old id) or by an earlier merged source drops the stale
    entry instead of emitting a second copy of the destination.
    """
    total = 0
    files_changed = 0
    dest_ids = {v[0] for v in id_ops.values()}
    # Destinations whose translation must not keep "Google Chrome"
    # (see xtb_google_too in brand_grd_files).  Applying it by
    # destination as well as by source covers merged messages,
    # where the first translation to claim the destination wins
    # and may come from the narrower-flagged twin.
    dest_google_ids = {v[0] for v in id_ops.values() if v[1]}
    for rel, path in _iter_files(src, {".xtb"}):
        text = path.read_text(encoding="utf-8")
        matches = list(_TRANSLATION_RE.finditer(text))
        if not matches:
            continue
        keys = [_translation_key(m) for m in matches]
        has_dup = len(set(keys)) < len(keys)
        relevant = any(m.group("id") in id_ops
                       or m.group("id") in dest_ids
                       for m in matches)
        if not has_dup and not relevant:
            continue
        # Keys whose entry stays in the file under its own id:
        # unedited entries, self-mapped listed names, and old-id
        # copies kept for an unedited twin.  A re-keyed entry
        # landing on one of these keys is already served.
        claimed = set()
        for m, key in zip(matches, keys):
            old_id = m.group("id")
            if (old_id not in id_ops
                    or id_ops[old_id][0] == old_id
                    or old_id in final_ids):
                claimed.add(key)
        out = []
        last = 0
        changed = 0
        seen = set()
        for m, key in zip(matches, keys):
            old_id = m.group("id")
            attrs = m.group("attrs")
            body = m.group("body")
            gender = key[1]
            if key in seen:
                # Duplicate (id, gender) entry: grit asserts on
                # this, so drop every copy after the first.
                out.append(text[last:m.start()])
                last = m.end()
                changed += 1
                continue
            seen.add(key)
            if old_id not in id_ops:
                # An unedited entry whose id is the destination of
                # a re-keying: its body may still carry the brand
                # word (the edited English now equals this
                # message's English), so brand-replace it in place.
                if old_id in dest_ids:
                    new_body, n = _replace_brand(
                        body, old_id in dest_google_ids)
                    if n:
                        out.append(text[last:m.start()])
                        out.append(f'<translation id="{old_id}"'
                                   f"{attrs}>{new_body}"
                                   "</translation>")
                        last = m.end()
                        changed += 1
                continue
            new_id, google_too, rewrite_xtb = id_ops[old_id]
            if rewrite_xtb is not None:
                new_body = rewrite_xtb
            else:
                new_body, _ = _replace_brand(
                    body, google_too or new_id in dest_google_ids)
            out.append(text[last:m.start()])
            if new_id == old_id:
                # Listed name whose English variant had no brand
                # word to edit: clean the translation in place,
                # counting only a real change so a re-run is 0.
                if new_body != body:
                    out.append(f'<translation id="{old_id}"'
                               f"{attrs}>{new_body}</translation>")
                    changed += 1
                else:
                    out.append(m.group(0))
            elif old_id in final_ids:
                # An unedited twin still uses the old id; keep the
                # old entry and add the re-keyed one next to it,
                # unless the destination is already served.
                out.append(m.group(0))
                if (new_id, gender) not in claimed:
                    out.append(f'\n<translation id="{new_id}"'
                               f"{attrs}>{new_body}</translation>")
                    claimed.add((new_id, gender))
                    changed += 1
            else:
                if (new_id, gender) in claimed:
                    # Destination already served: two edited
                    # messages merged into one English string
                    # ("Chrome" and "Chromium" both -> "Lumo",
                    # first translation wins), or a kept entry
                    # already owns the destination key.  Drop the
                    # stale entry; the merged message keeps a
                    # translation either way.
                    changed += 1
                else:
                    out.append(f'<translation id="{new_id}"'
                               f"{attrs}>{new_body}</translation>")
                    claimed.add((new_id, gender))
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


# ---------------------------------------------------------------------------
# Flag display string translation to Japanese.
#
# chrome://flags shows flag names, descriptions and choice labels
# straight from C++ string constants - they are NOT XTB resources
# (flag_descriptions.h itself says "These messages are not
# translated").  A patch rewriting ~3,900 literals would be
# unreviewable and fragile on every rebase, so the translations
# live in a data table next to this script,
# lumo_flag_translations.json, mapping "<relpath>|<identifier>"
# -> {"en": ..., "ja": ...} with stable identifiers (constant
# name, or variation array + index), the same format as the
# desktop Lumo flag dictionary.
#
# This pass runs AFTER brand_flag_descriptions: the table's "en"
# values for flag_descriptions.h are the post-brand-pass strings
# (product name already "Lumo"), which is the state this pass
# sees.  The other sources are not brand-passed, so their "en"
# values are as written in the tree.
#
# Three-way check per string, so drift fails loudly instead of
# silently shipping English:
#   current == en            -> replace with the Japanese literal;
#   current == ja            -> already translated, skip;
#   current == brand(ja)     -> a re-run's brand step renamed a
#                               kept proper name inside the
#                               Japanese text; restore ja;
#   anything else            -> BrandError (the tree drifted).
# A table key the tree does not contain, and a tree identifier
# the table does not cover, are likewise BrandErrors, so full
# coverage holds by construction.  A replaced literal group
# becomes a single UTF-8 literal; only backslash and
# double-quote are escaped, and a translation containing a
# control character is rejected at load time.
# ---------------------------------------------------------------------------

_FLAG_STR = r'"(?:[^"\\]|\\.)*"'
_FLAG_LITERAL_RE = re.compile(_FLAG_STR)
_FLAG_CONST_DEF_RE = re.compile(
    r"(?:inline\s+constexpr|const)\s+char\s+(k\w+)\[\]\s*=\s*"
    r"((?:" + _FLAG_STR + r"\s*)+);", re.S)

_FLAG_TRANSLATION_SOURCES = (
    ("chrome/browser/flag_descriptions.h", "const"),
    ("components/commerce/core/flag_descriptions.cc", "const"),
    ("components/enterprise/net/core/flag_descriptions.cc", "const"),
    ("components/contextual_tasks/public/features.cc", "const"),
    ("components/omnibox/common/omnibox_features.cc", "const"),
    ("chrome/browser/ui/tabs/tab_group_home/constants.cc", "const"),
    ("chrome/browser/about_flags.cc", "variation"),
)


def _flag_unquote(lit):
    body = lit[1:-1]
    out = []
    i = 0
    while i < len(body):
        c = body[i]
        if c == "\\" and i + 1 < len(body):
            n = body[i + 1]
            out.append({"n": "\n", "t": "\t", "r": "\r", "\\": "\\",
                        '"': '"', "'": "'", "0": "\0"}.get(n, "\\" + n))
            i += 2
        else:
            out.append(c)
            i += 1
    return "".join(out)


def _flag_join(text):
    return "".join(_flag_unquote(m.group(0))
                   for m in _FLAG_LITERAL_RE.finditer(text))


def _flag_brace_span(text, open_idx):
    """(body_start, body_end, close_idx) for the brace opened at
    open_idx, skipping string literals and // comments."""
    depth = 0
    i = open_idx
    while i < len(text):
        c = text[i]
        if c == '"':
            m = _FLAG_LITERAL_RE.match(text, i)
            i = m.end() if m else i + 1
            continue
        if c == "/" and i + 1 < len(text) and text[i + 1] == "/":
            j = text.find("\n", i)
            i = len(text) if j < 0 else j
            continue
        if c == "{":
            depth += 1
        elif c == "}":
            depth -= 1
            if depth == 0:
                return open_idx + 1, i, i
        i += 1
    raise BrandError("flag translation pass: unbalanced braces")


def _flag_const_spans(text):
    """{constant name: (start, end, value)} for the flag string
    constants defined inside namespace flag_descriptions."""
    out = {}
    for m in re.finditer(
            r"namespace\s+(?:\w+::)?flag_descriptions\s*\{", text):
        start, end, _ = _flag_brace_span(text, m.end() - 1)
        for mm in _FLAG_CONST_DEF_RE.finditer(text, start, end):
            out[mm.group(1)] = (mm.start(2), mm.end(2),
                                _flag_join(mm.group(2)))
    return out


def _flag_variation_spans(text):
    """{"<array>[<index>]": (start, end, value)} for the first
    literal of each FeatureVariation / Choice element in
    about_flags.cc."""
    out = {}
    for am in re.finditer(
            r"(?:FeatureVariation|Choice)\s+(k\w+)\[\]\s*=\s*\{",
            text):
        arr = am.group(1)
        body_start, body_end, _ = _flag_brace_span(text, am.end() - 1)
        idx = 0
        i = body_start
        while i < body_end:
            if text[i] == "{":
                es, ee, close = _flag_brace_span(text, i)
                m = re.match(r"\s*((?:" + _FLAG_STR + r"\s*)+)",
                             text[es:ee])
                if m:
                    out[f"{arr}[{idx}]"] = (
                        es + m.start(1), es + m.end(1),
                        _flag_join(m.group(1)))
                idx += 1
                i = close + 1
            elif text[i] == '"':
                m = _FLAG_LITERAL_RE.match(text, i)
                i = m.end() if m else i + 1
            else:
                i += 1
    return out


_FLAG_EXTRACTORS = {
    "const": _flag_const_spans,
    "variation": _flag_variation_spans,
}


def _flag_escape(value):
    return '"' + value.replace("\\", "\\\\").replace(
        '"', '\\"') + '"'


def translate_flag_descriptions(src):
    """Translate every chrome://flags display string to Japanese,
    driven by lumo_flag_translations.json next to this script.
    Returns the number of literals replaced; idempotent (a second
    run replaces nothing, apart from restoring any proper name a
    re-run's brand step renamed inside a Japanese string)."""
    mapping_path = (Path(__file__).resolve().parent
                    / "lumo_flag_translations.json")
    try:
        data = json.loads(mapping_path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as exc:
        raise BrandError(
            f"flag translation pass: cannot load the translation "
            f"table {mapping_path}: {exc}")
    if data.get("version") != 1 or not isinstance(
            data.get("entries"), dict):
        raise BrandError(
            "flag translation pass: the translation table has an "
            "unexpected shape (expected {'version': 1, 'entries': "
            "{...}})")
    entries = data["entries"]
    for key, ent in entries.items():
        if (not isinstance(ent, dict)
                or not isinstance(ent.get("en"), str)
                or not isinstance(ent.get("ja"), str)
                or any(ord(c) < 0x20 for c in ent["ja"])):
            raise BrandError(
                f"flag translation pass: malformed entry for "
                f"{key!r} in the translation table")

    found = {}
    texts = {}
    for rel, kind in _FLAG_TRANSLATION_SOURCES:
        path = src / rel
        if not path.is_file():
            raise BrandError(
                f"flag translation pass: file missing: {path}")
        text = path.read_text(encoding="utf-8")
        texts[rel] = text
        for ident, span in _FLAG_EXTRACTORS[kind](text).items():
            found[f"{rel}|{ident}"] = (rel,) + span
    missing = sorted(set(entries) - set(found))
    if missing:
        raise BrandError(
            f"flag translation pass: {len(missing)} translation "
            f"table key(s) not found in the tree (first: "
            f"{missing[0]}); the tree may have drifted.")
    uncovered = sorted(set(found) - set(entries))
    if uncovered:
        raise BrandError(
            f"flag translation pass: {len(uncovered)} flag "
            f"string(s) in the tree have no translation (first: "
            f"{uncovered[0]}); refusing to leave English flag "
            f"strings behind.")

    replacements = {}
    for key, ent in entries.items():
        rel, start, end, current = found[key]
        if current == ent["ja"]:
            continue
        if current != ent["en"] and current != _replace_brand(
                ent["ja"])[0]:
            raise BrandError(
                f"flag translation pass: {key} holds neither the "
                f"expected English nor the Japanese text; the "
                f"tree may have drifted.")
        replacements.setdefault(rel, []).append(
            (start, end, _flag_escape(ent["ja"])))
    total = 0
    for rel, reps in replacements.items():
        text = texts[rel]
        for start, end, new in sorted(reps, reverse=True):
            text = text[:start] + new + text[end:]
        (src / rel).write_bytes(text.encode("utf-8"))
        total += len(reps)
    return total


def check_invariant(src):
    """No unprotected product-slot string may survive, in GRD
    English or as a translation-only "Google Chrome" in XTB."""
    remaining = []
    # grit id -> names, for messages whose English is already
    # branded Lumo (or listed) and contains no real-name
    # "Google Chrome": a translation of one of these must not
    # say "Google Chrome" either.
    branded_ids = {}
    for rel, path in _iter_files(src, {".grd", ".grdp"}):
        text = path.read_text(encoding="utf-8")
        if "Chrome" not in text and "Chromium" not in text \
                and "Lumo" not in text and not any(
                    name in text
                    for name in GOOGLE_CHROME_AS_PRODUCT):
            continue
        root = ET.fromstring(text.encode("utf-8"))
        for elem in root.iter("message"):
            name = elem.get("name") or ""
            if name in NAME_EXCLUDES:
                continue
            try:
                nodes = _text_nodes(elem)
                content = _presentable(elem)
            except BrandError:
                continue
            if ("Lumo" in content
                    or name in GOOGLE_CHROME_AS_PRODUCT) and not any(
                    _GOOGLE_CHROME_RE.search(t) for t in nodes):
                mid = _grit_message_id(
                    content, elem.get("meaning") or "")
                branded_ids.setdefault(mid, set()).add(name)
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
    for rel, path in _iter_files(src, {".xtb"}):
        text = path.read_text(encoding="utf-8")
        seen = set()
        for m in _TRANSLATION_RE.finditer(text):
            # A duplicate (id, gender) key is what grit asserts
            # on in clique.py; brand_xtb_files removes them, so
            # any survivor here means a shape it did not handle
            # and must fail in prep, not in a later grit step.
            key = _translation_key(m)
            if key in seen:
                remaining.append(
                    f"{rel}: duplicate translation id {key[0]}"
                    + (f" gender={key[1]}" if key[1] else ""))
            seen.add(key)
            if (branded_ids and "Google Chrome" in text
                    and m.group("id") in branded_ids
                    and _GOOGLE_CHROME_RE.search(m.group("body"))):
                names = ",".join(
                    sorted(branded_ids[m.group("id")]))
                remaining.append(
                    f"{rel}: {names} (translation still "
                    "says Google Chrome)")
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
        flag_translated = translate_flag_descriptions(src)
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
    print(f"brand_pass: flag display strings translated to "
          f"Japanese: {flag_translated}")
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
