#!/usr/bin/env python3
"""Checks the String Catalogs: every text in every language, with the placeholders and plural forms it needs.

The languages are those in CFBundleLocalizations (Resources/Info.plist). Without this, a missing translation
silently shows up in English. Runs in CI and as a pre-commit hook; needs nothing but Python.
"""

import json
import pathlib
import plistlib
import re
import sys

RESOURCES = pathlib.Path(__file__).resolve().parent.parent / "Resources"
# The plural forms of whole numbers below a million (Unicode CLDR). Add a language here with its first translation.
PLURALS = {
    "de": {"one", "other"},
    "en": {"one", "other"},
    "es": {"one", "other"},
    "fr": {"one", "other"},
    "it": {"one", "other"},
    "ja": {"other"},
    "pt-BR": {"one", "other"},
    "zh-Hans": {"other"},
}
PLACEHOLDER = re.compile(r"%(?:(\d+)\$)?(lld|@)|(\$\{\w+\})")
# "(⌘D)", also in full-width parentheses
KEY = re.compile(r"[(（]([⌘↩←→]\w?)[)）]")


def placeholders(text):
    """Argument number → kind, also if the text has them in another order ("%2$@ %1$lld"). None if they aren't valid."""
    found = list(PLACEHOLDER.finditer(text))
    numbered = [m for m in found if m[1]]
    arguments = [m for m in found if m[2]]
    if numbered and len(numbered) != len(arguments):
        return None
    if "%" in PLACEHOLDER.sub("", text).replace("%%", ""):
        return None
    pairs = [(int(m[1] or i), m[2]) for i, m in enumerate(arguments, 1)]
    return sorted(pairs), sorted(m[3] for m in found if m[3])


def texts(localization):
    """Plural form (None without any) → its string unit."""
    plural = localization.get("variations", {}).get("plural")
    if plural is None:
        return {None: localization.get("stringUnit", {})}
    return {form: variation.get("stringUnit", {}) for form, variation in plural.items()}


def check(catalog, languages):
    content = json.loads((RESOURCES / catalog).read_text(encoding="utf-8"))
    source = content["sourceLanguage"]
    errors = []
    for key, entry in content["strings"].items():
        if entry.get("shouldTranslate") is False:
            continue
        if entry.get("extractionState") == "stale":
            errors.append(f"{key!r}: no longer used, remove it")
            continue
        localizations = entry.get("localizations", {})
        errors += [f"{key!r}: {extra} isn't in CFBundleLocalizations" for extra in sorted(set(localizations) - set(languages))]
        has_plurals = any("variations" in localization for localization in localizations.values())
        for language in languages:
            # English texts are their own keys, but the phrases need an entry once there is an en.lproj
            if language == source and not has_plurals and catalog != "AppShortcuts.xcstrings":
                continue
            where = f"{key!r}, {language}"
            if language not in localizations:
                errors.append(f"{where}: no translation")
                continue
            forms = texts(localizations[language])
            if has_plurals and set(forms) != PLURALS[language]:
                errors.append(f"{where}: needs the plural forms {', '.join(sorted(PLURALS[language]))}")
            for unit in forms.values():
                value = unit.get("value", "")
                if unit.get("state") != "translated" or not value.strip():
                    errors.append(f"{where}: not translated")
                elif placeholders(value) != placeholders(key):
                    errors.append(f"{where}: other placeholders in {value!r}")
                elif KEY.findall(value) != KEY.findall(key) or value.endswith("…") != key.endswith("…"):
                    errors.append(f"{where}: another key or ending in {value!r}")
    return errors


def main():
    with open(RESOURCES / "Info.plist", "rb") as file:
        languages = plistlib.load(file)["CFBundleLocalizations"]
    errors = [f"{language}: add its plural forms to PLURALS in {__file__}" for language in languages if language not in PLURALS]
    if not errors:
        for catalog in ["Localizable.xcstrings", "AppShortcuts.xcstrings"]:
            errors += [f"{catalog}: {error}" for error in check(catalog, languages)]
    for error in errors:
        print(f"error: {error}", file=sys.stderr)
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
