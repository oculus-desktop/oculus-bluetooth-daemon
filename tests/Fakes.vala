// Stand-ins for BlueZ, obexd and AccountsService, answering from a thread of their own because the program makes
// blocking calls

void announce (DBusConnection bus, string path, string iface, string name, Variant value) {
    var changed = new VariantBuilder (new VariantType ("a{sv}"));
    changed.add ("{sv}", name, value);
    try {
        bus.emit_signal (
            null, path, "org.freedesktop.DBus.Properties", "PropertiesChanged",
            new Variant ("(sa{sv}as)", iface, changed, null)
        );
    } catch (Error e) {
        error ("%s", e.message);
    }
}

[DBus (name = "org.bluez.Adapter1")]
public class FakeAdapter : Object {
    public bool powered { get; set; default = true; }
    public bool discoverable { get; set; default = false; }
    public bool discovering { get; private set; default = false; }

    [DBus (visible = false)]
    public DBusConnection bus;
    [DBus (visible = false)]
    public string path;

    construct {
        notify["powered"].connect (() => announce (bus, path, "org.bluez.Adapter1", "Powered", powered));
    }

    public void start_discovery () throws Error {
        discovering = true;
        announce (bus, path, "org.bluez.Adapter1", "Discovering", true);
    }

    public void stop_discovery () throws Error {
        discovering = false;
        announce (bus, path, "org.bluez.Adapter1", "Discovering", false);
    }
}

[DBus (name = "org.bluez.Device1")]
public class FakeDevice : Object {
    [DBus (visible = false)]
    public DBusConnection bus;
    [DBus (visible = false)]
    public string path;
    [DBus (visible = false)]
    public HashTable<string, Variant> properties = new HashTable<string, Variant> (str_hash, str_equal);
    [DBus (visible = false)]
    public bool disconnected = false;

    public void disconnect () throws Error {
        disconnected = true;
    }

    [DBus (visible = false)]
    public void change (string name, Variant value) {
        properties.insert (name, value);
        announce (bus, path, "org.bluez.Device1", name, value);
    }
}

[DBus (name = "org.freedesktop.DBus.ObjectManager")]
public class FakeBluez : Object {
    public signal void interfaces_added (
        ObjectPath path, HashTable<string, HashTable<string, Variant>> interfaces
    );
    public signal void interfaces_removed (ObjectPath path, string[] interfaces);

    [DBus (visible = false)]
    public DBusConnection bus;
    [DBus (visible = false)]
    public FakeAdapter? adapter = null;
    [DBus (visible = false)]
    public HashTable<string, FakeDevice> devices = new HashTable<string, FakeDevice> (str_hash, str_equal);
    private uint adapter_id = 0;
    private HashTable<string, uint> device_ids = new HashTable<string, uint> (str_hash, str_equal);

    private HashTable<string, HashTable<string, Variant>> adapter_interfaces () {
        var properties = new HashTable<string, Variant> (str_hash, str_equal);
        properties.insert ("Powered", adapter.powered);
        properties.insert ("Discovering", adapter.discovering);
        properties.insert ("Discoverable", adapter.discoverable);
        var interfaces = new HashTable<string, HashTable<string, Variant>> (str_hash, str_equal);
        interfaces.insert ("org.bluez.Adapter1", properties);
        return interfaces;
    }

    public HashTable<ObjectPath, HashTable<string, HashTable<string, Variant>>> get_managed_objects () throws Error {
        var objects = new HashTable<ObjectPath, HashTable<string, HashTable<string, Variant>>> (str_hash, str_equal);
        if (adapter != null) {
            objects.insert (new ObjectPath (adapter.path), adapter_interfaces ());
        }
        devices.foreach ((path, device) => {
            var interfaces = new HashTable<string, HashTable<string, Variant>> (str_hash, str_equal);
            interfaces.insert ("org.bluez.Device1", device.properties);
            objects.insert (new ObjectPath (path), interfaces);
        });
        return objects;
    }

    [DBus (visible = false)]
    public void add_adapter () {
        adapter = new FakeAdapter ();
        adapter.bus = bus;
        adapter.path = "/org/bluez/hci0";
        try {
            adapter_id = bus.register_object (adapter.path, adapter);
        } catch (IOError e) {
            error ("%s", e.message);
        }
        interfaces_added (new ObjectPath (adapter.path), adapter_interfaces ());
    }

    [DBus (visible = false)]
    public void remove_adapter () {
        var path = adapter.path;
        bus.unregister_object (adapter_id);
        adapter = null;
        interfaces_removed (new ObjectPath (path), { "org.bluez.Adapter1" });
    }

    [DBus (visible = false)]
    public FakeDevice add_device (
        string address, string? name, string icon, bool paired, bool connected
    ) {
        var device = new FakeDevice ();
        device.bus = bus;
        device.path = "/org/bluez/hci0/dev_" + address.replace (":", "_");
        device.properties.insert ("Address", address);
        device.properties.insert ("Adapter", new Variant.object_path ("/org/bluez/hci0"));
        device.properties.insert ("Icon", icon);
        device.properties.insert ("Paired", paired);
        device.properties.insert ("Connected", connected);
        if (name != null) {
            device.properties.insert ("Name", name);
            device.properties.insert ("Alias", name);
        }
        if (device.path in device_ids) {
            bus.unregister_object (device_ids[device.path]);
        }
        try {
            device_ids[device.path] = bus.register_object (device.path, device);
        } catch (IOError e) {
            error ("%s", e.message);
        }
        devices.insert (device.path, device);
        var interfaces = new HashTable<string, HashTable<string, Variant>> (str_hash, str_equal);
        interfaces.insert ("org.bluez.Device1", device.properties);
        interfaces_added (new ObjectPath (device.path), interfaces);
        return device;
    }

    [DBus (visible = false)]
    public void remove_device (FakeDevice device) {
        devices.remove (device.path);
        interfaces_removed (new ObjectPath (device.path), { "org.bluez.Device1" });
    }
}

[DBus (name = "org.bluez.obex.Transfer1")]
public class FakeTransfer : Object {
    public string status { owned get { return current_status; } }
    public ObjectPath session { owned get { return new ObjectPath ("/org/bluez/obex/session0"); } }
    public string name { owned get { return file_name; } }
    public uint64 size { get { return 2000000; } }
    public uint64 transferred { get { return done; } }
    public string filename { owned get { return received; } }

    [DBus (visible = false)]
    public DBusConnection bus;
    [DBus (visible = false)]
    public string path;
    [DBus (visible = false)]
    public string file_name = "photo.jpg";
    [DBus (visible = false)]
    public string received = "";
    [DBus (visible = false)]
    public bool cancelled = false;

    private string current_status = "queued";
    private uint64 done = 0;

    public void cancel () throws Error {
        cancelled = true;
    }

    [DBus (visible = false)]
    public void progress (string status, uint64 transferred) {
        current_status = status;
        done = transferred;
        var changed = new VariantBuilder (new VariantType ("a{sv}"));
        changed.add ("{sv}", "Status", new Variant.string (status));
        changed.add ("{sv}", "Transferred", new Variant.uint64 (transferred));
        try {
            bus.emit_signal (
                null, path, "org.freedesktop.DBus.Properties", "PropertiesChanged",
                new Variant ("(sa{sv}as)", "org.bluez.obex.Transfer1", changed, null)
            );
        } catch (Error e) {
            error ("%s", e.message);
        }
    }
}

[DBus (name = "org.bluez.obex.AgentManager1")]
public class FakeAgentManager : Object {
    [DBus (visible = false)]
    public string calls = "";

    public void register_agent (ObjectPath agent) throws Error {
        calls += "+";
    }

    public void unregister_agent (ObjectPath agent) throws Error {
        calls += "-";
    }
}

[DBus (name = "org.bluez.obex.Client1")]
public class FakeClient : Object {
    [DBus (visible = false)]
    public string destination = "";
    [DBus (visible = false)]
    public string removed = "";
    [DBus (visible = false)]
    public bool refuse = false;

    public ObjectPath create_session (string destination, HashTable<string, Variant> args) throws Error {
        if (refuse) {
            throw new DBusError.ACCESS_DENIED ("Not allowed");
        }
        this.destination = destination;
        return new ObjectPath ("/org/bluez/obex/session0");
    }

    public void remove_session (ObjectPath session) throws Error {
        removed = session;
    }
}

[DBus (name = "org.bluez.obex.ObjectPush1")]
public class FakePush : Object {
    [DBus (visible = false)]
    public GenericArray<string> sent = new GenericArray<string> ();

    public void send_file (
        string file, out ObjectPath transfer, out HashTable<string, Variant> properties
    ) throws Error {
        sent.add (file);
        transfer = new ObjectPath ("/org/bluez/obex/session0/transfer0");
        properties = new HashTable<string, Variant> (str_hash, str_equal);
    }
}

[DBus (name = "org.bluez.obex.Session1")]
public class FakeSession : Object {
    public string destination { owned get { return "AA:00:00:00:00:01"; } }
}

// Granite asks AccountsService about the look
[DBus (name = "org.freedesktop.Accounts")]
public class FakeAccounts : Object {
    public ObjectPath find_user_by_name (string name) throws Error {
        return new ObjectPath ("/org/freedesktop/Accounts/User1000");
    }
}

// Granite reads the look from the desktop portal, and warns when there is none
[DBus (name = "org.freedesktop.portal.Settings")]
public class FakePortal : Object {
    public Variant read (string namespace, string key) throws Error {
        var value = key == "accent-color" ? new Variant ("(ddd)", -1.0, -1.0, -1.0) : new Variant.uint32 (0);
        return new Variant.variant (value);
    }
}

public class Fakes : Object {
    public FakeBluez bluez;
    public FakeAgentManager agents;
    public FakeClient client;
    public FakePush push;
    public FakeTransfer transfer;
    private MainContext context;

    public delegate void Task ();

    private void own (DBusConnection bus, string name) throws Error {
        bus.call_sync (
            "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "RequestName",
            new Variant ("(su)", name, (uint32) 4), null, DBusCallFlags.NONE, -1
        );
    }

    public Fakes (string address) {
        var ready = new AsyncQueue<string> ();
        new Thread<void*> ("fake-services", () => {
            context = new MainContext ();
            context.push_thread_default ();
            try {
                var bus = new DBusConnection.for_address_sync (
                    address,
                    DBusConnectionFlags.AUTHENTICATION_CLIENT | DBusConnectionFlags.MESSAGE_BUS_CONNECTION
                );
                bluez = new FakeBluez ();
                bluez.bus = bus;
                agents = new FakeAgentManager ();
                client = new FakeClient ();
                push = new FakePush ();
                transfer = new FakeTransfer ();
                transfer.bus = bus;
                transfer.path = "/org/bluez/obex/session0/transfer0";
                bus.register_object ("/", bluez);
                bus.register_object ("/org/bluez/obex", agents);
                bus.register_object ("/org/bluez/obex", client);
                bus.register_object ("/org/bluez/obex/session0", push);
                bus.register_object ("/org/bluez/obex/session0", new FakeSession ());
                bus.register_object (transfer.path, transfer);
                bus.register_object ("/org/freedesktop/Accounts", new FakeAccounts ());
                bus.register_object ("/org/freedesktop/portal/desktop", new FakePortal ());
                own (bus, "org.freedesktop.portal.Desktop");
                own (bus, "org.bluez");
                own (bus, "org.bluez.obex");
                own (bus, "org.freedesktop.Accounts");
            } catch (Error e) {
                error ("%s", e.message);
            }
            ready.push ("ready");
            new MainLoop (context).run ();
            return null;
        });
        ready.pop ();
    }

    // Runs on the stand-ins' thread and waits for it
    public void run (owned Task task) {
        var done = new AsyncQueue<string> ();
        var source = new IdleSource ();
        source.set_callback (() => {
            task ();
            done.push ("done");
            return Source.REMOVE;
        });
        source.attach (context);
        done.pop ();
    }
}
