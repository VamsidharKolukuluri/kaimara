'use strict';
// Linux only. Chromium's sandbox needs either a root-owned setuid helper (the .deb sets one up)
// or unprivileged user namespaces. An AppImage has neither on systems that restrict those
// (Ubuntu 23.10 and later), and the app would stop before showing a window. The program is
// therefore started through a small script that keeps the sandbox wherever it can work and
// turns it off only where it cannot. The page loads nothing from the network.
const fs = require('node:fs');
const path = require('node:path');

exports.default = async function afterPack(context) {
  if (context.electronPlatformName !== 'linux') return;
  const name = context.packager.executableName;
  const bin = path.join(context.appOutDir, name);
  const real = bin + '.bin';
  if (fs.existsSync(real)) return;
  fs.renameSync(bin, real);
  fs.writeFileSync(bin, `#!/bin/sh
HERE="$(dirname "$(readlink -f "$0")")"
BIN="$HERE/${name}.bin"
# The .deb installs the helper owned by root with the setuid bit: the sandbox works.
if [ "$(stat -c '%u %a' "$HERE/chrome-sandbox" 2>/dev/null)" = "0 4755" ]; then exec "$BIN" "$@"; fi
# Otherwise it needs user namespaces an ordinary program may create.
userns="$(cat /proc/sys/kernel/unprivileged_userns_clone 2>/dev/null || echo 1)"
restricted="$(cat /proc/sys/kernel/apparmor_restrict_unprivileged_userns 2>/dev/null || echo 0)"
if [ "$userns" = 1 ] && [ "$restricted" = 0 ]; then exec "$BIN" "$@"; fi
exec "$BIN" --no-sandbox "$@"
`, { mode: 0o755 });
};
