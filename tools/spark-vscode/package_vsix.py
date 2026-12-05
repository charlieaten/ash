#!/usr/bin/env python3
"""Package the local grammar without npm dependencies."""

import argparse
import json
import shutil
import subprocess
import sys
from pathlib import Path
from xml.etree import ElementTree as ET
from zipfile import ZIP_DEFLATED, ZipFile

def editor_cli(editor: str):
    command = shutil.which(editor)
    if command or sys.platform != "darwin":
        return command

    app_name = {"code": "Visual Studio Code.app", "cursor": "Cursor.app"}[editor]
    for directory in (Path("/Applications"), Path.home() / "Applications"):
        bundled_cli = directory / app_name / "Contents/Resources/app/bin" / editor
        command = shutil.which(str(bundled_cli))
        if command:
            return command

    return None


parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--install", choices=["code", "cursor"], help="Install into the selected editor")
args = parser.parse_args()

root = Path(__file__).resolve().parent
package = json.loads((root / "package.json").read_text(encoding="utf-8"))

manifest = ET.Element(
    "PackageManifest",
    {"Version": "2.0.0", "xmlns": "http://schemas.microsoft.com/developer/vsx-schema/2011"},
)
metadata = ET.SubElement(manifest, "Metadata")
ET.SubElement(
    metadata,
    "Identity",
    {
        "Id": package["name"],
        "Version": package["version"],
        "Publisher": package["publisher"],
        "Language": "en-US",
    },
)
ET.SubElement(metadata, "DisplayName").text = package["displayName"]
ET.SubElement(metadata, "Description", {"xml:space": "preserve"}).text = package["description"]
ET.SubElement(metadata, "Categories").text = "Programming Languages"
properties = ET.SubElement(metadata, "Properties")
ET.SubElement(
    properties,
    "Property",
    {"Id": "Microsoft.VisualStudio.Code.Engine", "Value": package["engines"]["vscode"]},
)
targets = ET.SubElement(manifest, "Installation")
ET.SubElement(targets, "InstallationTarget", {"Id": "Microsoft.VisualStudio.Code"})
ET.SubElement(manifest, "Dependencies")
assets = ET.SubElement(manifest, "Assets")
ET.SubElement(
    assets,
    "Asset",
    {
        "Type": "Microsoft.VisualStudio.Code.Manifest",
        "Path": "extension/package.json",
        "Addressable": "true",
    },
)

types = ET.Element("Types", {"xmlns": "http://schemas.openxmlformats.org/package/2006/content-types"})
for extension, content_type in [
    ("vsixmanifest", "text/xml"),
    ("json", "application/json"),
    ("md", "text/markdown"),
    ("cjs", "application/javascript"),
]:
    ET.SubElement(types, "Default", {"Extension": extension, "ContentType": content_type})

output = root / f"{package['name']}-{package['version']}.vsix"
with ZipFile(output, "w", compression=ZIP_DEFLATED) as archive:
    archive.writestr("extension.vsixmanifest", ET.tostring(manifest, encoding="utf-8"))
    archive.writestr("[Content_Types].xml", ET.tostring(types, encoding="utf-8"))
    for path in [
        "README.md",
        "package.json",
        "language-configuration.json",
        "extension.cjs",
        "block-edit.cjs",
        "lsp-server.cjs",
        "lsp-transport.cjs",
        "project-lsp.cjs",
    ]:
        archive.write(root / path, f"extension/{path}")
    for grammar in package["contributes"]["grammars"]:
        path = Path(grammar["path"])
        archive.write(root / path, f"extension/{path}")

print(output)

if args.install:
    command = editor_cli(args.install)
    if not command:
        parser.exit(
            1,
            f"Could not find the {args.install} command. Add it to PATH or use "
            f"'Extensions: Install from VSIX…' to install {output}.\n",
        )

    subprocess.run([command, "--install-extension", str(output), "--force"], check=True)
