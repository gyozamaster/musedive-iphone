"""Validate the device payload before handing it to a signing tool."""
import plistlib
import sys
from pathlib import PurePosixPath
from zipfile import ZipFile

root = "Payload/AdvPilot.app/"
targets = {
    root: "gg.neighbor.advpilot",
    root + "PlugIns/AdvPilotWidgets.appex/": "gg.neighbor.advpilot.widgets",
    root + "PlugIns/AgentFlickKeyboard.appex/": "gg.neighbor.advpilot.keyboard",
}
with ZipFile(sys.argv[1]) as archive:
    names = archive.namelist()
    if len(names) != len(set(names)) or archive.testzip():
        sys.exit("Corrupt or duplicate ZIP entries")
    for name in names:
        path = PurePosixPath(name)
        if name != "Payload/" and not name.startswith(root):
            sys.exit("Unexpected payload root")
        if ".." in path.parts or "\\" in name or archive.getinfo(name).is_dir() is False and (
            name.lower().endswith((".mobileprovision", ".p12", ".p8", ".pem", ".xcconfig", ".env", "pairing.json"))
            or archive.getinfo(name).external_attr >> 28 == 10
        ):
            sys.exit("Unsafe or private payload entry")
    for folder, identifier in targets.items():
        info = plistlib.loads(archive.read(folder + "Info.plist"))
        if info["CFBundleIdentifier"] != identifier or info["CFBundleSupportedPlatforms"] != ["iPhoneOS"]:
            sys.exit("Unexpected bundle or platform")
        if not archive.getinfo(folder + info["CFBundleExecutable"]).file_size:
            sys.exit("Empty executable")
        print(identifier, info["MinimumOSVersion"])
