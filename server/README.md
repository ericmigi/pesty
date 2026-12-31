# Sync with iPad, iPhone and Android

The Mac app, the iOS app (`ios/`) and the Android app (`android/`) share clips
through a small server that you run yourself. Clips are encrypted on the device
with AES-256-GCM. The server only sees random record ids, sizes and times; it
has neither the key nor a way to read a clip.

Only clips copied after pairing are synced. Images over 30 MB and copied files
other than images stay on the Mac. A clip deleted on one device is deleted on
all of them.

## Server

Needs Python 3 and nothing else. It listens on 127.0.0.1:8787, so put HTTPS in
front of it. With Tailscale only your own devices can reach it:

```bash
# On your Mac: creates the key. The link opens everything, so keep the file private.
python3 server/new_link.py https://<host>.<tailnet>.ts.net ~/pesty-link   # prints a hash

# On the server
install -D pesty_sync.py /opt/pesty-sync/pesty_sync.py
install pesty-sync.service /etc/systemd/system/
echo PESTY_TOKEN_SHA256=<the hash> > /etc/pesty-sync.env
systemctl enable --now pesty-sync
tailscale serve --bg 8787
```

To sync at home without Tailscale as well, copy `setup_lan.sh` to the server and
run it with the name of its network interface, such as `eth0`. The apps try the
address in the link first, then `https://<first part of the host name>.local:8443`
on the network they are in. They accept only the certificate of the paired host.

Anyone with the link can read and delete all synced clips. To revoke a lost
device, create a new link, replace the hash, delete
`/var/lib/pesty-sync/records.db*`, restart the service, and pair again.

## Devices

- **Mac**: `open "$(cat ~/pesty-link)"`, then confirm. Settings then has a
  section "iPad and Android" with a QR code for the other devices.
- **iPad, iPhone**: needs Xcode and [XcodeGen](https://github.com/yonaskolb/XcodeGen).
  Run `xcodegen` in `ios/`, set your team and bundle ids, and run the app. Scan
  the code with the Camera app.
- **Android**: `./gradlew assembleRelease` in `android/`. It is signed with the
  debug key, for your own devices. Scan the code or paste the link.

iOS and Android do not let apps watch the clipboard in the background. New clips
from the Mac show up when the app is open; to send one, use the paste button
("Save clipboard" on Android) or share to Pesty from any app.

On Android 12 and later, adb's shell user may watch it. `android/watch.sh <adb serial>`
lends Pesty that permission until the phone restarts or Pesty is updated or
force-stopped; run it again then. Every copy is then sent at once, also while
Pesty is closed. Copies that password managers mark as sensitive are left out.
Pesty stays in memory for this, but does nothing between copies: no polling, no
wake locks, no connection.

## Tests

```bash
python3 server/test_pesty_sync.py
swift test --filter DeviceSyncTests
(cd android && ./gradlew testDebugUnitTest)
```

`ios/Tests` needs a running server and its link in `TEST_RUNNER_PESTY_LINK`.
