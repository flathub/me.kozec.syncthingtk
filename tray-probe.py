#!/usr/bin/python3
"""
Minimal StatusNotifierWatcher for the smoke test.

Owns org.kde.StatusNotifierWatcher on the session bus, waits for an
application to register a StatusNotifierItem and writes the item's icon
properties as JSON, so that the test can check that the host would be able to
find the icon.

Usage: tray-probe.py OUTPUT.json [TIMEOUT_SECONDS]
"""
import json
import sys

import gi

gi.require_version("Gio", "2.0")
from gi.repository import Gio, GLib

WATCHER_XML = """
<node>
  <interface name="org.kde.StatusNotifierWatcher">
    <method name="RegisterStatusNotifierItem"><arg type="s" direction="in"/></method>
    <method name="RegisterStatusNotifierHost"><arg type="s" direction="in"/></method>
    <property name="RegisteredStatusNotifierItems" type="as" access="read"/>
    <property name="IsStatusNotifierHostRegistered" type="b" access="read"/>
    <property name="ProtocolVersion" type="i" access="read"/>
    <signal name="StatusNotifierItemRegistered"><arg type="s"/></signal>
  </interface>
</node>
"""

out = sys.argv[1]
timeout = int(sys.argv[2]) if len(sys.argv) > 2 else 60
loop = GLib.MainLoop()
items = []
conn = None


def read_item(sender, spec):
    # spec is "/path" or "bus.name" or "bus.name/path"
    path = "/StatusNotifierItem"
    if spec.startswith("/"):
        path = spec
    elif "/" in spec:
        sender, path = spec.split("/", 1)
        path = "/" + path
    else:
        sender = spec
    props = {}
    for iface in ("org.kde.StatusNotifierItem", "org.ayatana.StatusNotifierItem"):
        try:
            res = conn.call_sync(
                sender, path, "org.freedesktop.DBus.Properties", "GetAll",
                GLib.Variant("(s)", (iface,)), None, Gio.DBusCallFlags.NONE, 5000, None,
            )
            props = res.unpack()[0]
            break
        except GLib.Error:
            continue
    with open(out, "w") as f:
        json.dump({"sender": sender, "path": path, "properties": props}, f, indent=2, default=str)
    loop.quit()


def on_call(conn_, sender, path, iface, method, params, invocation):
    if method == "RegisterStatusNotifierItem":
        spec = params.unpack()[0]
        invocation.return_value(None)
        # Give the application a moment to export its properties.
        GLib.timeout_add(500, lambda: read_item(sender, spec) or False)
    else:
        invocation.return_value(None)


def on_get(conn_, sender, path, iface, prop):
    return {
        "RegisteredStatusNotifierItems": GLib.Variant("as", items),
        "IsStatusNotifierHostRegistered": GLib.Variant("b", True),
        "ProtocolVersion": GLib.Variant("i", 0),
    }[prop]


def on_bus(c, name):
    global conn
    conn = c
    node = Gio.DBusNodeInfo.new_for_xml(WATCHER_XML)
    c.register_object(
        "/StatusNotifierWatcher", node.interfaces[0], on_call, on_get, None
    )


Gio.bus_own_name(
    Gio.BusType.SESSION, "org.kde.StatusNotifierWatcher", Gio.BusNameOwnerFlags.NONE,
    on_bus, None, lambda *a: (print("could not own watcher name", file=sys.stderr), loop.quit()),
)
GLib.timeout_add_seconds(timeout, loop.quit)
loop.run()
