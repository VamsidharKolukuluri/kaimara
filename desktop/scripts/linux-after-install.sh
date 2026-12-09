#!/bin/bash
# Runs after the .deb is installed.

if type update-alternatives >/dev/null 2>&1; then
    if [ -L /usr/bin/kaimara ] && [ -e /usr/bin/kaimara ] && [ "$(readlink /usr/bin/kaimara)" != /etc/alternatives/kaimara ]; then
        rm -f /usr/bin/kaimara
    fi
    update-alternatives --install /usr/bin/kaimara kaimara /opt/Kaimara/kaimara 100 || ln -sf /opt/Kaimara/kaimara /usr/bin/kaimara
else
    ln -sf /opt/Kaimara/kaimara /usr/bin/kaimara
fi

# Chromium's sandbox helper, owned by root with the setuid bit, so the sandbox works on every
# system. (The usual script skips this where `unshare --user` succeeds, and it does succeed on
# Ubuntu 23.10 and later although ordinary programs there may not create user namespaces: the
# app was then left without a working sandbox.)
chown root:root /opt/Kaimara/chrome-sandbox || true
chmod 4755 /opt/Kaimara/chrome-sandbox || true

if hash update-mime-database 2>/dev/null; then update-mime-database /usr/share/mime || true; fi
if hash update-desktop-database 2>/dev/null; then update-desktop-database /usr/share/applications || true; fi
