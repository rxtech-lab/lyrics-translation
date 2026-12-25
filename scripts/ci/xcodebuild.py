"""Run Xcode with approval for SwiftTerm's build-info generator only during CI."""
import json
from pathlib import Path
import signal
import subprocess
import sys
import tempfile


# SwiftTerm v1.99.6, pulled in by RxAgentSDK. Review the plugin before updating.
PLUGIN = {
    "packageIdentity": "swiftterm",
    "targetName": "SwiftTermBuildInfoPlugin",
    "fingerprint": "2ac12e98beadedc67cd56e622285a38f369075b8",
}


def replace_file(path, data):
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as temp:
        temp.write(data)
    Path(temp.name).replace(path)


def main():
    path = Path.home() / "Library/org.swift.swiftpm/security/plugins.json"
    path.parent.mkdir(parents=True, exist_ok=True)
    original = path.read_bytes() if path.exists() else None
    plugins = json.loads(original) if original is not None else []
    command = ["xcodebuild", *sys.argv[1:]]
    if PLUGIN in plugins:
        return subprocess.call(command)

    approved = json.dumps([*plugins, PLUGIN]).encode()
    try:
        replace_file(path, approved)
        return subprocess.call(command)
    finally:
        # Avoid overwriting unrelated changes on a shared runner.
        if path.exists() and path.read_bytes() == approved:
            if original is None:
                path.unlink()
            else:
                replace_file(path, original)


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, lambda sig, frame: sys.exit(128 + sig))
    sys.exit(main())
