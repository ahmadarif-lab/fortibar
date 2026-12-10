#!/bin/sh
# Installs (or removes) the FortiBar privileged helper as a root LaunchDaemon.
# Needs root: the app runs it through the system admin prompt (Touch ID), or:
#   sudo Scripts/install-helper.sh install <path-to-FortiBarHelper> <uid> [<app>]
#
# <app> is the FortiBar.app (or executable) the helper will serve; its
# designated requirement is recorded in $CLIENT_REQ. Ad-hoc signed, that pins
# this exact build; certificate signed, any build with that certificate.
# Without it the helper serves only root.
#   sudo Scripts/install-helper.sh uninstall
#
# `install` also builds the VPN engine: a root-owned copy of Homebrew's strongSwan
# (charon, its libraries and plugins, and the OpenSSL library it links) in
# $ENGINE, with every load path rewritten to point inside that copy. The helper
# runs as root and only ever starts this copy: Homebrew's own files are owned by
# the user, so running them as root would let any process of that user become
# root. Run `install` again after `brew upgrade strongswan` to pick up the new version.
set -eu

LABEL=com.fortibar.helper
BIN=/Library/PrivilegedHelperTools/$LABEL
PLIST=/Library/LaunchDaemons/$LABEL.plist
CLIENT_REQ=/Library/PrivilegedHelperTools/$LABEL.client   # HelperProtocol.clientRequirementFile
# Keep in sync with HelperProtocol.engineDirectory. Its plugins path must not be
# longer than the plugin path compiled into Homebrew's strongSwan (patched in place).
ENGINE=/Library/PrivilegedHelperTools/fortibar
# Plugins the helper never loads (see ViciConfig.plugins); not copied either.
SKIP_PLUGINS="stroke updown pkcs11 curl"

[ "$(id -u)" = 0 ] || { echo "harus dijalankan sebagai root" >&2; exit 1; }
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH

stop() {
  launchctl bootout "system/$LABEL" >/dev/null 2>&1 || true
}

# Load paths a Mach-O file takes from outside the system (Homebrew).
foreign_deps() {
  otool -L "$1" | tail -n +2 | awk '{print $1}' | grep -vE '^(/usr/lib/|/System/)' || true
}

macho_files() {
  find "$1" -type f \( -name charon -o -name '*.dylib' -o -name '*.so' \)
}

build_engine() {
  KEG=""
  for candidate in /opt/homebrew/opt/strongswan /usr/local/opt/strongswan; do
    if [ -x "$candidate/libexec/ipsec/charon" ]; then KEG="$(cd "$candidate" && pwd -P)"; break; fi
  done
  if [ -z "$KEG" ]; then
    echo "peringatan: strongSwan Homebrew tidak ditemukan; jalankan brew install strongswan lalu pasang ulang helper" >&2
    rm -rf "$ENGINE"
    return 0
  fi

  STAGE="$(mktemp -d /Library/PrivilegedHelperTools/.fortibar-engine.XXXXXX)"
  trap 'rm -rf "$STAGE"' EXIT
  mkdir -p "$STAGE/lib" "$STAGE/plugins" "$STAGE/ossl-modules"

  cp "$KEG/libexec/ipsec/charon" "$STAGE/charon"
  for plugin in "$KEG"/lib/ipsec/plugins/libstrongswan-*.so; do
    name="$(basename "$plugin" .so)"; name="${name#libstrongswan-}"
    case " $SKIP_PLUGINS " in *" $name "*) continue ;; esac
    cp "$plugin" "$STAGE/plugins/"
  done

  # Copy every non-system library the engine links, until nothing new turns up.
  while :; do
    added=0
    for file in $(macho_files "$STAGE"); do
      for dep in $(foreign_deps "$file"); do
        leaf="$(basename "$dep")"
        [ -e "$STAGE/lib/$leaf" ] && continue
        source="$(realpath "$dep")" || { echo "library tidak ditemukan: $dep" >&2; exit 1; }
        cp "$source" "$STAGE/lib/$leaf"
        added=1
      done
    done
    [ "$added" = 0 ] && break
  done

  # Point every load path at the copy.
  for file in $(macho_files "$STAGE"); do
    chmod u+w "$file"
    case "$file" in
      "$STAGE"/lib/*) install_name_tool -id "$ENGINE/lib/$(basename "$file")" "$file" 2>/dev/null ;;
    esac
    for dep in $(foreign_deps "$file"); do
      install_name_tool -change "$dep" "$ENGINE/lib/$(basename "$dep")" "$file" 2>/dev/null
    done
  done

  # libstrongswan dlopen()s plugins from a directory compiled into it; it cannot
  # be configured, so rewrite the string in place (same length, NUL-padded).
  OLD_PLUGINDIR="$(strings "$STAGE/lib/libstrongswan.0.dylib" | grep -E '^/.*/lib/ipsec/plugins$' | head -1)"
  NEW_PLUGINDIR="$ENGINE/plugins"
  [ -n "$OLD_PLUGINDIR" ] || { echo "path plugin strongSwan tidak ditemukan" >&2; exit 1; }
  [ "${#NEW_PLUGINDIR}" -le "${#OLD_PLUGINDIR}" ] || { echo "path engine terlalu panjang" >&2; exit 1; }
  for file in $(macho_files "$STAGE"); do
    OLD="$OLD_PLUGINDIR" NEW="$NEW_PLUGINDIR" perl -0777 -pi -e '
      my $pad = "\0" x (length($ENV{OLD}) - length($ENV{NEW}));
      s/\Q$ENV{OLD}\E\0/$ENV{NEW}$pad\0/g' "$file"
  done
  if strings "$STAGE/lib/libstrongswan.0.dylib" | grep -qxF "$OLD_PLUGINDIR"; then
    echo "gagal menulis ulang path plugin" >&2; exit 1
  fi

  # Nothing may still load from outside the copy.
  for file in $(macho_files "$STAGE"); do
    if otool -l "$file" | grep -E '^ *(name|path) ' | awk '{print $2}' | grep -vE "^(/usr/lib/|/System/|$ENGINE/)" | grep -q .; then
      echo "masih ada load path di luar engine: $file" >&2; exit 1
    fi
  done

  # OpenSSL reads its config (which can load arbitrary modules) from Homebrew's
  # etc/ by default; the helper points OPENSSL_CONF here instead.
  printf '# FortiBar: intentionally empty, no providers or engines are loaded from config.\n' > "$STAGE/openssl.cnf"
  basename "$KEG" > "$STAGE/VERSION"

  for file in $(macho_files "$STAGE"); do
    codesign --force --sign - "$file" >/dev/null 2>&1
  done

  chown -R root:wheel "$STAGE"
  chmod -R go-w "$STAGE"
  chmod 755 "$STAGE"
  rm -rf "$ENGINE"
  mv "$STAGE" "$ENGINE"
  trap - EXIT
  echo "engine strongSwan $(cat "$ENGINE/VERSION") terpasang di $ENGINE"
}

case "${1:-}" in
  install)
    SRC="${2:?path helper}"; UID_ALLOWED="${3:?uid}"; CLIENT="${4:-}"
    case "$UID_ALLOWED" in ''|*[!0-9]*) echo "uid tidak valid" >&2; exit 1 ;; esac
    [ -x "$SRC" ] || { echo "helper tidak ditemukan: $SRC" >&2; exit 1; }
    stop
    install -d -o root -g wheel -m 755 /Library/PrivilegedHelperTools
    install -o root -g wheel -m 755 "$SRC" "$BIN"
    build_engine
    if [ -n "$CLIENT" ]; then
      REQ="$(codesign -d -r- "$CLIENT" 2>&1 | sed -n 's/^.*designated => //p' | head -1)"
      [ -n "$REQ" ] || { echo "app tidak bertanda tangan: $CLIENT" >&2; exit 1; }
      printf '%s\n' "$REQ" > "$CLIENT_REQ"
      chown root:wheel "$CLIENT_REQ"; chmod 644 "$CLIENT_REQ"
    else
      rm -f "$CLIENT_REQ"
    fi
    cat > "$PLIST" <<PLISTEOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key><string>$LABEL</string>
	<key>ProgramArguments</key>
	<array><string>$BIN</string><string>--uid</string><string>$UID_ALLOWED</string></array>
	<key>RunAtLoad</key><true/>
	<key>KeepAlive</key><true/>
	<key>StandardErrorPath</key><string>/var/log/fortibar-helper.log</string>
	<key>StandardOutPath</key><string>/var/log/fortibar-helper.log</string>
</dict>
</plist>
PLISTEOF
    chown root:wheel "$PLIST"; chmod 644 "$PLIST"
    launchctl bootstrap system "$PLIST"
    echo "helper terpasang"
    ;;
  uninstall)
    stop
    rm -f "$PLIST" "$BIN" "$CLIENT_REQ" /var/run/fortibar-helper.sock
    rm -rf "$ENGINE"
    echo "helper dihapus"
    ;;
  *)
    echo "usage: $0 install <helper> <uid> | uninstall" >&2; exit 2 ;;
esac
