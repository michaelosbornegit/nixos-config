"""unlock-keyring: unlock the GNOME "login" keyring from a terminal.

GDM autologin leaves that keyring locked (no password was typed at login), and
its unlock prompt only appears on the machine's own screen, so gh and git hang
over Rex or SSH. This asks for the password with getpass (never echoed, never
stored) and hands it to gnome-keyring's internal UnlockWithMasterPassword call.

Usage: unlock-keyring [collection-path]
"""
import getpass
import sys

from jeepney import DBusAddress, MessageType, Properties, new_method_call
from jeepney.io.blocking import open_dbus_connection

COLLECTION = sys.argv[1] if len(sys.argv) > 1 else "/org/freedesktop/secrets/collection/login"
svc = DBusAddress("/org/freedesktop/secrets", bus_name="org.freedesktop.secrets",
                  interface="org.freedesktop.Secret.Service")
internal = DBusAddress("/org/freedesktop/secrets", bus_name="org.freedesktop.secrets",
                       interface="org.gnome.keyring.InternalUnsupportedGuiltRiddenInterface")
coll = DBusAddress(COLLECTION, bus_name="org.freedesktop.secrets",
                   interface="org.freedesktop.Secret.Collection")


def call(conn, msg):
    reply = conn.send_and_get_reply(msg)
    if reply.header.message_type == MessageType.error:
        sys.exit(f"error: {reply.body[0] if reply.body else reply.header}")
    return reply.body


conn = open_dbus_connection(bus="SESSION")
locked = call(conn, Properties(coll).get("Locked"))[0][1]
if not locked:
    print(f"{COLLECTION} is already unlocked")
    sys.exit(0)

# A plain (unencrypted) session: fine, the bus is a local per-user socket.
_, session = call(conn, new_method_call(svc, "OpenSession", "sv", ("plain", ("s", ""))))
pw = getpass.getpass("Keyring password (usually your stratus login password): ")
call(conn, new_method_call(internal, "UnlockWithMasterPassword", "o(oayays)",
                           (COLLECTION, (session, b"", pw.encode(), "text/plain"))))
locked = call(conn, Properties(coll).get("Locked"))[0][1]
print("still locked: wrong password?" if locked else "unlocked")
sys.exit(1 if locked else 0)
