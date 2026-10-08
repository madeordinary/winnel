"""Maintain the English table from Swift compiler .stringsdata, without local paths."""
import json
from pathlib import Path
import sys

root = Path(__file__).resolve().parent.parent
entries = {"winnel.localization.probe": "Winnel localization resources loaded"}
sources = set()
for path in sorted((root / "build/localization").glob("*.stringsdata")):
    data = json.loads(path.read_text())
    source = Path(data["source"])
    if not source.is_absolute():
        source = root / source
    if not source.is_file() or not source.is_relative_to(root / "Sources/WinnelApp"):
        continue
    sources.add(source)
    for entry in data.get("tables", {}).get("Localizable", []):
        entries[entry["key"]] = entry.get("value", entry["key"])
if len(sources) < 8 or len(entries) < 100:
    raise SystemExit("Incomplete compiler extraction; refusing to replace the English table.")
quote = lambda value: json.dumps(value, ensure_ascii=False)
text = "/* English source strings. Regenerate with bash scripts/update-localizations.sh. */\n"
text += "\n".join(f"{quote(key)} = {quote(value)};" for key, value in sorted(entries.items())) + "\n"
target = root / "Sources/WinnelApp/Resources/en.lproj/Localizable.strings"
if sys.argv[1:] == ["--check"]:
    if target.read_text() != text:
        raise SystemExit("English localization table is stale. Run bash scripts/update-localizations.sh.")
elif sys.argv[1:] == ["--write"]:
    target.write_text(text)
else:
    raise SystemExit("Usage: localization-catalog.py --check|--write")
print(f"English localization table: {len(entries)} keys from {len(sources)} source files.")
