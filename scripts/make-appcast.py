"""Create and verify Winnel's signed Sparkle feed for the notarized, stapled release disk image.

Usage: make-appcast.py <release folder> [<outputs folder>]. The app is read from the release folder;
the disk image and SHA256SUMS are read from, and appcast.xml written to, the outputs folder
(default: the release folder)."""
import os
import plistlib
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET
from pathlib import Path


def main():
    root = Path(__file__).resolve().parents[1]
    release = Path(sys.argv[1]).resolve()
    outputs = Path(sys.argv[2]).resolve() if len(sys.argv) > 2 else release
    info = plistlib.loads((release / "Winnel.app" / "Contents" / "Info.plist").read_bytes())
    version, build = info["CFBundleShortVersionString"], info["CFBundleVersion"]
    archive = outputs / f"Winnel-{version}.dmg"
    matches = sorted((root / ".build" / "artifacts").glob("*/Sparkle/bin"))
    if len(matches) != 1:
        raise SystemExit("Expected one resolved Sparkle artifact under .build/artifacts.")
    tools = matches[0]
    account = ["--account", info["CFBundleIdentifier"]]
    reviewed_key = (root / "scripts" / "sparkle-public-key.txt").read_text().strip()
    public_key = subprocess.check_output([tools / "generate_keys", *account, "-p"], text=True).strip()
    if not (public_key == info["SUPublicEDKey"] == reviewed_key):
        raise SystemExit("The Keychain update key, the app's SUPublicEDKey and scripts/sparkle-public-key.txt must all match.")
    subprocess.run(["shasum", "-a", "256", "-c", "SHA256SUMS"], cwd=outputs, check=True)
    subprocess.run(["xcrun", "stapler", "validate", archive], check=True)
    signer = [tools / "sign_update", *account]
    signature = subprocess.check_output([*signer, "-p", archive], text=True).strip()
    subprocess.run([*signer, "--verify", archive, signature], check=True)

    ns = "http://www.andymatuschak.org/xml-namespaces/sparkle"
    ET.register_namespace("sparkle", ns)
    rss = ET.Element("rss", version="2.0")
    channel = ET.SubElement(rss, "channel")
    ET.SubElement(channel, "title").text = "Winnel"
    item = ET.SubElement(channel, "item")
    ET.SubElement(item, "title").text = f"Winnel {version}"
    ET.SubElement(item, f"{{{ns}}}version").text = build
    ET.SubElement(item, f"{{{ns}}}shortVersionString").text = version
    ET.SubElement(item, f"{{{ns}}}minimumSystemVersion").text = info["LSMinimumSystemVersion"]
    ET.SubElement(item, "enclosure", {
        "url": f"https://github.com/madeordinary/winnel/releases/download/v{version}/Winnel-{version}.dmg",
        "length": str(archive.stat().st_size), "type": "application/octet-stream",
        f"{{{ns}}}edSignature": signature,
    })
    with tempfile.TemporaryDirectory(dir=outputs) as scratch:
        feed = Path(scratch) / "appcast.xml"
        ET.indent(rss)
        ET.ElementTree(rss).write(feed, encoding="utf-8", xml_declaration=True)
        # SURequireSignedFeed: the feed itself carries an EdDSA signature too.
        subprocess.run([*signer, feed], check=True)
        subprocess.run([*signer, "--verify", feed], check=True)
        os.replace(feed, outputs / "appcast.xml")


if __name__ == "__main__":
    main()
