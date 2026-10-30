#!/usr/bin/env python3
"""Generate native Installer metadata and both prerequisite checks from one config."""
from __future__ import annotations
import argparse
import json
from pathlib import Path
import plistlib
import shlex
import shutil
import xml.etree.ElementTree as ET


def prepare(project: Path, output: Path, architectures: str, requirements_path: Path | None = None):
    config = json.loads((requirements_path or project / "installer/requirements.json").read_text())
    if not config["directories"] or not config["tools"]:
        raise ValueError("ArgyllCMS dependency requirements must not be empty")
    if any(not Path(path).is_absolute() for path in config["directories"]):
        raise ValueError("ArgyllCMS directories must be absolute paths")
    if any(not tool.replace("-", "").isalnum() for tool in config["tools"]):
        raise ValueError("Invalid ArgyllCMS executable name")
    app = project / "dist/Argyll Studio.app"
    with (app / "Contents/Info.plist").open("rb") as stream:
        info = plistlib.load(stream)
    version = info["CFBundleShortVersionString"]
    scripts = output / "scripts"
    scripts.mkdir(parents=True, exist_ok=True)
    shutil.copy2(project / "installer/scripts/preinstall", scripts / "preinstall")
    (scripts / "preinstall").chmod(0o755)
    shell = "#!/bin/bash\n# Generated from installer/requirements.json.\n"
    shell += "ARGYLL_CANDIDATES=(" + " ".join(shlex.quote(p) for p in config["directories"]) + ")\n"
    shell += "ARGYLL_REQUIRED_TOOLS=(" + " ".join(shlex.quote(p) for p in config["tools"]) + ")\n"
    shell += '''
argyll_find_directory() {
    local directory tool complete
    local candidates=("${ARGYLL_CANDIDATES[@]}")
    if [[ "$#" -gt 0 ]]; then candidates=("$@"); fi
    for directory in "${candidates[@]}"; do
        complete=true
        for tool in "${ARGYLL_REQUIRED_TOOLS[@]}"; do
            if [[ ! -f "$directory/$tool" || ! -x "$directory/$tool" ]]; then
                complete=false
                break
            fi
        done
        if [[ "$complete" == true ]]; then
            printf '%s\\n' "$directory"
            return 0
        fi
    done
    return 1
}
'''
    (scripts / "argyll-requirements.sh").write_text(shell)
    (scripts / "argyll-requirements.sh").chmod(0o644)
    javascript = "var argyllRequirements = " + json.dumps(config) + ";\n"
    javascript += (project / "installer/installation-check.js").read_text()
    (output / "installation-check.js").write_text(javascript)

    identifier = "local.argyllstudio.pkg"
    distribution = ET.Element("installer-gui-script", {"minSpecVersion": "2"})
    ET.SubElement(distribution, "title").text = "Argyll Studio"
    ET.SubElement(distribution, "options", {
        "customize": "never", "require-scripts": "true", "allow-external-scripts": "false",
        "hostArchitectures": architectures,
    })
    ET.SubElement(distribution, "domains", {"enable_anywhere": "false", "enable_currentUserHome": "false", "enable_localSystem": "true"})
    for tag, filename in [("welcome", "welcome.html"), ("readme", "readme.html"), ("conclusion", "conclusion.html")]:
        ET.SubElement(distribution, tag, {"file": filename, "mime-type": "text/html"})
    ET.SubElement(distribution, "installation-check", {"script": "installationCheck()"})
    volume = ET.SubElement(distribution, "volume-check")
    os_versions = ET.SubElement(volume, "allowed-os-versions")
    ET.SubElement(os_versions, "os-version", {"min": config["minimum_macos"]})
    ET.SubElement(distribution, "script").text = javascript
    outline = ET.SubElement(distribution, "choices-outline")
    ET.SubElement(outline, "line", {"choice": "argyll-studio"})
    choice = ET.SubElement(distribution, "choice", {"id": "argyll-studio", "title": "Argyll Studio", "visible": "false"})
    ET.SubElement(choice, "pkg-ref", {"id": identifier})
    package = ET.SubElement(distribution, "pkg-ref", {"id": identifier, "version": version, "onConclusion": "None"})
    package.text = "ArgyllStudio-component.pkg"
    must_close = ET.SubElement(package, "must-close")
    ET.SubElement(must_close, "app", {"id": info["CFBundleIdentifier"]})
    ET.ElementTree(distribution).write(output / "Distribution.xml", encoding="utf-8", xml_declaration=True)
    components = [{
        "RootRelativeBundlePath": "Applications/Argyll Studio.app",
        "BundleIsRelocatable": False,
        "BundleIsVersionChecked": True,
        "BundleHasStrictIdentifier": True,
        "BundleOverwriteAction": "upgrade",
    }]
    with (output / "components.plist").open("wb") as stream:
        plistlib.dump(components, stream)
    return version


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--project", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--architectures", required=True)
    args = parser.parse_args()
    print(prepare(args.project, args.output, args.architectures))
