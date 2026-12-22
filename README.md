<!-- written by publish-public.mjs; edits here are overwritten -->
# Atlas releases

Official signed builds of Atlas, a personal workspace and assistant that runs on your own computer.
Each release `u-<commit>` holds `manifest.json` and the files it lists. The source code is not published here.

## What is included

| Platform | Files |
|---|---|
| Windows x86_64 | `xpanel.exe` (desktop app), `xp.exe` (server and command line) |
| Linux x86_64 | `xp` |
| Linux ARM64 | `linux-aarch64-xp` |
| macOS Apple silicon | `Atlas-<ver>-arm64.dmg` (installer with bundled pinned Node.js and dsh runtime, and matching `.sha256`), `macos-aarch64-xpanel` (desktop app), `macos-aarch64-xp` (server and command line) |
| Debian / Ubuntu | `atlas_<ver>_arm64.deb`, `atlas_<ver>_amd64.deb` (and matching `.sha256` files) |
| Any | `scripts.tar.gz` (runtime scripts), `manifest.json` (signed list of all files) |

A release may miss a platform for a while; it is added to the same release later.

## Updates

Automatic updates are off until you turn them on: Settings → search "自动升级" (automatic update), or ask Atlas.
When on, Atlas checks every few minutes, downloads the build for its platform, verifies the signature and hashes
against `manifest.json`, swaps it in and restarts; if the new build does not come up it goes back to the old one.
Your data stays where it is.

## Debian / Ubuntu (apt)

One-time setup for automatic upgrades via `apt` from the signed flat repository:

```bash
sudo install -d -m 0755 /etc/apt/keyrings
curl -fsSL https://github.com/OSKernelTech/atlas-releases/releases/download/apt/atlas.gpg | sudo tee /etc/apt/keyrings/atlas.gpg >/dev/null
echo "deb [signed-by=/etc/apt/keyrings/atlas.gpg] https://github.com/OSKernelTech/atlas-releases/releases/download/apt/ ./" | sudo tee /etc/apt/sources.list.d/atlas.list >/dev/null
sudo apt update && sudo apt install atlas
```

The repository metadata (`InRelease` / `Release.gpg`) is verified against `atlas.gpg` via `signed-by=/etc/apt/keyrings/atlas.gpg`. Stored `.deb` filenames use `-` in place of `+` to avoid URL-encoding mismatches, while the package `Version:` inside each `.deb` stays intact for accurate `apt` comparisons.

## How to verify a build

1. Download `manifest.json` and the file you want from the same release.
2. Its SHA-256 must equal the file's `sha256` in `manifest.json` (`sha256sum xp`; on Windows `Get-FileHash xpanel.exe`).
3. `sig` in `manifest.json` is an Ed25519 signature (base64) over this text, every line ending in a newline:

   ```
   xpanel-release-v1
   <commit>
   <commitTime>
   <title>
   <schema>
   <platform>\t<path>\t<kind>\t<sha256>\t<size>     (one line per file, in manifest order)
   ```

4. It must verify against one of these public keys (base64):
   - `K8aOkAMW54eqlSpGPt9JlyyfpR3SpjYd8X+iwdPjULA=`
   - `9vduCD3gDrgqVF/P8jNkTIN6r/b7l3xFd/+W35Vft54=`

```python
import base64, json
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey
KEYS = ["K8aOkAMW54eqlSpGPt9JlyyfpR3SpjYd8X+iwdPjULA=","9vduCD3gDrgqVF/P8jNkTIN6r/b7l3xFd/+W35Vft54="]
m = json.load(open("manifest.json", encoding="utf-8"))
text = "xpanel-release-v1\n%s\n%d\n%s\n%d\n" % (m["commit"], m["commitTime"], m["title"], m["schema"])
for f in m["files"]:
    text += "%s\t%s\t%s\t%s\t%d\n" % (f["platform"], f["path"], f["kind"], f["sha256"], f["size"])
for k in KEYS:
    try:
        Ed25519PublicKey.from_public_bytes(base64.b64decode(k)).verify(base64.b64decode(m["sig"]), text.encode())
        print("signature ok"); break
    except Exception:
        pass
else:
    print("signature NOT ok")
```

Asset names are flat: a file's name is the last part of its manifest `path`, except `xp` / `xpanel` for
platforms other than linux-x86_64, which are named `<platform>-xp` / `<platform>-xpanel`.

## Downloading in mainland China

Where GitHub downloads are slow, Atlas fetches the same release files through public GitHub download proxies
(the proxy wraps the GitHub file URL), and falls back to GitHub directly. The list of proxies is a setting, so a
dead one can be replaced without a new release. A proxy cannot change what you install: every file is still
checked against the signed `manifest.json` as described above.
