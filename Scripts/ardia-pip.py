"""Moves the video playing in Ardia to Picture in Picture while another workspace is active.

Ardia starts automatic PiP only when its window is gone. It's a floating app, so FlashSpace
never hides it, and hiding doesn't work either: opening PiP shows the whole app again,
which makes Ardia close PiP right away.

FlashSpace > Settings > Integrations > Run script after workspace change:
/usr/bin/python3 -I ~/Developer/flashspace/Scripts/ardia-pip.py "$WORKSPACE"
"""

import json
import os
import subprocess
import sys

BROWSER_WORKSPACE = "Browser"
ARDIA = os.path.expanduser("~/.local/bin/ardia")
ENV = {**os.environ, "PATH": "/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"}

# The flag prevents opening PiP again after it was closed by hand in another workspace
OPEN = """(async () => {
  if (window.__flashspacePip || document.pictureInPictureElement) return "skipped";
  const area = v => v.clientWidth * v.clientHeight;
  const video = [...document.querySelectorAll("video")]
    .filter(v => !v.paused && !v.ended && !v.muted && area(v) > 0)
    .sort((a, b) => area(b) - area(a))[0];
  if (!video) return "no video";
  await video.requestPictureInPicture();
  window.__flashspacePip = true;
  return "opened";
})()"""

CLOSE = """(async () => {
  if (!window.__flashspacePip) return "skipped";
  delete window.__flashspacePip;
  if (document.pictureInPictureElement) await document.exitPictureInPicture();
  return "closed";
})()"""


def run(*args):
    return subprocess.run(args, capture_output=True, text=True, timeout=5, env=ENV).stdout


def main(workspace):
    if not run("/usr/bin/pgrep", "-x", "Ardia"):
        return print("Ardia is not running")

    script = CLOSE if workspace == BROWSER_WORKSPACE else OPEN

    # Don't bother Ardia when no video is playing
    if script is OPEN and not any(
        "(Ardia)" in line and "Video Wake Lock" in line
        for line in run("/usr/bin/pmset", "-g", "assertions").splitlines()
    ):
        return print("no video playing")

    params = json.dumps({"expression": script, "userGesture": True, "awaitPromise": True, "returnByValue": True})
    for window in json.loads(run(ARDIA, "windows", "--json") or "[]"):
        for tab in window["tabs"]:
            if tab["active"] and tab["targetId"]:
                output = run(ARDIA, "browse", "cdp", "Runtime.evaluate", params, "--target", tab["id"])
                print(tab["id"], next((r for r in ("opened", "closed", "no video", "skipped") if f'"{r}"' in output), output))


if __name__ == "__main__":
    main(sys.argv[1])
