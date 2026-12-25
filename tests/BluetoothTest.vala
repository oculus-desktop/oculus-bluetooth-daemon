// The Bluetooth agent against stand-in services. The private bus doubles as the system bus, and a plain file stands
// in for /dev/rfkill.

private Fakes fakes;
private BluetoothApp app;
private Gtk.Application windows;
private Bluetooth.ObjectManager manager;
private Bluetooth.ObjectManager early_manager;
private Settings settings;
private string home;
private string rfkill_path;

private const uint8[] RFKILL_EVENTS = {
    3, 0, 0, 0, 2, 0, 0, 0, // add Bluetooth radio 3
    4, 0, 0, 0, 1, 0, 0, 1, // add Wi-Fi radio 4, blocked by a hardware switch
    3, 0, 0, 0, 2, 2, 1, 0, // radio 3 gets blocked
    4, 0, 0, 0, 1, 1, 0, 0  // radio 4 goes away
};

private void write_rfkill () {
    try {
        File.new_for_path (rfkill_path).replace_contents (
            RFKILL_EVENTS, null, false, FileCreateFlags.NONE, null
        );
    } catch (Error e) {
        error ("%s", e.message);
    }
}

private uint8[] rfkill_written () {
    uint8[] data;
    try {
        File.new_for_path (rfkill_path).load_contents (null, out data, null);
    } catch (Error e) {
        error ("%s", e.message);
    }
    return data[RFKILL_EVENTS.length:data.length];
}

private void settle (uint ms = 200) {
    var until = get_monotonic_time () + ms * 1000;
    while (get_monotonic_time () < until) {
        MainContext.default ().iteration (false);
        Thread.usleep (2000);
    }
}

private string[] row_names (Gtk.Widget dialog) {
    var list = (Gtk.ListBox) all (dialog, typeof (Gtk.ListBox))[0];
    string[] names = {};
    for (int i = 0; list.get_row_at_index (i) != null; i++) {
        var device = ((DeviceRow) list.get_row_at_index (i)).device;
        names += device.alias ?? device.address;
    }
    return names;
}

private Gtk.Window? window_of (Type type) {
    foreach (var window in Gtk.Window.list_toplevels ()) {
        if (window.get_type ().is_a (type) && window.visible) {
            return (Gtk.Window) window;
        }
    }
    return null;
}

private Granite.MessageDialog? message () {
    return (Granite.MessageDialog?) window_of (typeof (Granite.MessageDialog));
}

private bool label_contains (Gtk.Widget root, string text) {
    var labels = all (root, typeof (Gtk.Label));
    for (int i = 0; i < labels.length; i++) {
        if (((Gtk.Label) labels[i]).label.contains (text)) {
            return true;
        }
    }
    return false;
}

private void follows_the_radios () {
    write_rfkill ();
    var rfkill = new RFKillManager ();
    var seen = "";
    rfkill.device_added.connect ((d) => seen += "+%d".printf ((int) d.device_type));
    rfkill.device_changed.connect ((d) => seen += "~%s".printf (d.software_lock.to_string ()));
    rfkill.device_deleted.connect ((d) => seen += "-%s".printf (d.hardware_lock.to_string ()));
    rfkill.open ();

    assert_cmpstr (seen, EQ, "+2+1~true-true");
    var devices = rfkill.get_devices ();
    assert_cmpuint (devices.length (), EQ, 1);
    assert_true (devices.data.software_lock);
    assert_false (devices.data.hardware_lock);

    // Unblocking one radio writes a change for that radio; blocking a kind writes a change for all of it
    devices.data.software_lock = false;
    rfkill.set_software_lock (RFKillDeviceType.BLUETOOTH, true);
    var written = rfkill_written ();
    assert_cmpint (written.length, EQ, 16);
    assert_true (written[0] == 3 && written[5] == 2 && written[6] == 0);
    assert_true (written[12] == 2 && written[13] == 3 && written[14] == 1);
}

private void manager_tracks_adapters_and_devices () {
    write_rfkill ();
    settings.set_boolean ("enabled", false);
    fakes.run (() => {
        fakes.bluez.add_adapter ();
        fakes.bluez.add_device ("AA:00:00:00:00:01", "Phone", "phone", true, true);
    });
    manager = new Bluetooth.ObjectManager ();
    wait_for (() => manager.ready);
    assert_true (manager.has_adapter);
    assert_cmpint (manager.get_adapters ().size, EQ, 1);
    assert_cmpstr (manager.get_device ("AA:00:00:00:00:01").alias, EQ, "Phone");
    assert_null (manager.get_device ("FF:FF:FF:FF:FF:FF"));
    // A powered adapter means Bluetooth is on
    wait_for (() => settings.get_boolean ("enabled"));
    assert_null (manager.get_adapter_from_path ("/org/bluez/nothing"));

    var added = 0;
    var removed = 0;
    var add_id = manager.device_added.connect (() => added++);
    var remove_id = manager.device_removed.connect (() => removed++);
    FakeDevice? mouse = null;
    fakes.run (() => mouse = fakes.bluez.add_device ("AA:00:00:00:00:02", "Mouse", "input-mouse", false, false));
    wait_for (() => added == 1);
    assert_cmpint (manager.get_devices ().size, EQ, 2);
    fakes.run (() => fakes.bluez.remove_device (mouse));
    wait_for (() => removed == 1);
    manager.disconnect (add_id);
    manager.disconnect (remove_id);
}

private void switching_bluetooth_off_disconnects_and_blocks () {
    var before = rfkill_written ().length;
    settings.set_boolean ("enabled", false);
    wait_for (() => !fakes.bluez.adapter.powered && rfkill_written ().length >= before + 8);
    wait_for (() => !manager.get_adapters ().first ().powered);
    fakes.bluez.devices.foreach ((path, device) => assert_true (device.disconnected));
    var written = rfkill_written ();
    // Everything of the Bluetooth kind, software-blocked
    assert_true (written[before + 4] == 2 && written[before + 5] == 3 && written[before + 6] == 1);

    settings.set_boolean ("enabled", true);
    wait_for (() => fakes.bluez.adapter.powered && rfkill_written ().length >= before + 16);
    assert_true (rfkill_written ()[before + 14] == 0);
    wait_for (() => manager.get_adapters ().first ().powered);
}

private void sharing_registers_the_file_agent () {
    wait_for (() => fakes.agents.calls != "");
    fakes.run (() => fakes.agents.calls = "");
    settings.set_boolean ("sharing", false);
    wait_for (() => fakes.agents.calls == "-");
    settings.set_boolean ("sharing", true);
    wait_for (() => fakes.agents.calls == "-+");
}

private void scan_lists_the_likely_devices_first () {
    fakes.run (() => {
        fakes.bluez.add_device ("AA:00:00:00:00:03", null, "audio-card", false, false);
        fakes.bluez.add_device ("AA:00:00:00:00:04", "Zed", "input-keyboard", false, false);
        fakes.bluez.add_device ("AA:00:00:00:00:05", "Tablet", "input-tablet", false, false);
    });
    wait_for (() => manager.get_devices ().size == 4);

    var dialog = new ScanDialog (windows, manager);
    Bluetooth.Device? chosen = null;
    dialog.send_file.connect ((device) => chosen = device);
    dialog.init ();
    wait_for (() => dialog.visible && manager.check_discovering ());
    // Paired first, then named devices by name, then the nameless
    assert_cmpstr (string.joinv (",", row_names (dialog)), EQ, "Phone,Tablet,Zed,AA:00:00:00:00:03");

    var row = (DeviceRow) ((Gtk.ListBox) all (dialog, typeof (Gtk.ListBox))[0]).get_row_at_index (0);
    var image = (Gtk.Image) all (row, typeof (Gtk.Image))[1];
    assert_cmpstr (image.icon_name, EQ, "emblem-enabled");
    FakeDevice? phone = null;
    fakes.bluez.devices.foreach ((path, device) => {
        if (path.has_suffix ("_01")) {
            phone = device;
        }
    });
    fakes.run (() => phone.change ("Connected", false));
    wait_for (() => image.icon_name == "emblem-disabled");

    FakeDevice? extra = null;
    fakes.run (() => extra = fakes.bluez.add_device ("AA:00:00:00:00:06", "Car", "audio-card", false, false));
    wait_for (() => row_names (dialog).length == 5);
    fakes.run (() => fakes.bluez.remove_device (extra));
    wait_for (() => row_names (dialog).length == 4);

    button_labelled (row, "Send").clicked ();
    assert_cmpstr (chosen.address, EQ, "AA:00:00:00:00:01");
    wait_for (() => !manager.check_discovering ());
}

private void receiving_shows_progress_and_saves_the_file () {
    var downloads = Environment.get_user_special_dir (UserDirectory.DOWNLOAD);
    DirUtils.create_with_parents (downloads, 0700);
    var incoming = Path.build_filename (home, "incoming", "photo.jpg");
    var existing = Path.build_filename (downloads, "photo.jpg");
    DirUtils.create_with_parents (Path.get_dirname (incoming), 0700);
    try {
        FileUtils.set_contents (incoming, "new");
        FileUtils.set_contents (existing, "old");
    } catch (FileError e) {
        error ("%s", e.message);
    }
    fakes.run (() => {
        fakes.transfer.received = incoming;
        fakes.transfer.progress ("queued", 0);
    });

    var dialog = new ReceiverDialog (windows);
    dialog.set_transfer ("Phone <1>", "phone", fakes.transfer.path);
    dialog.present ();
    assert_cmpstr (dialog.session, EQ, "/org/bluez/obex/session0");
    assert_true (label_contains (dialog, "Phone &lt;1&gt;"));
    assert_true (label_contains (dialog, "photo.jpg"));

    var bar = (Gtk.ProgressBar) all (dialog, typeof (Gtk.ProgressBar))[0];
    fakes.run (() => fakes.transfer.progress ("active", 500000));
    wait_for (() => bar.fraction == 0.25);
    assert_true (dialog.hide_on_close);

    fakes.run (() => fakes.transfer.progress ("complete", 2000000));
    wait_for (() => !FileUtils.test (incoming, FileTest.EXISTS));
    // The file that was already there is kept; the new one gets the time added to its name
    string contents = "";
    var renamed = 0;
    try {
        FileUtils.get_contents (existing, out contents);
        var dir = Dir.open (downloads);
        unowned string? name;
        while ((name = dir.read_name ()) != null) {
            if (name.has_prefix ("photo (") && name.has_suffix (").jpg")) {
                renamed++;
                FileUtils.unlink (Path.build_filename (downloads, name));
            }
        }
    } catch (FileError e) {
        error ("%s", e.message);
    }
    assert_cmpstr (contents, EQ, "old");
    assert_cmpint (renamed, EQ, 1);
    dialog.destroy ();
}

private void rejecting_cancels_the_transfer () {
    fakes.run (() => fakes.transfer.progress ("queued", 0));
    var dialog = new ReceiverDialog (windows);
    dialog.set_transfer ("Phone", "phone", fakes.transfer.path);
    dialog.present ();
    dialog.response (Gtk.ResponseType.ACCEPT);
    assert_true (fakes.transfer.cancelled);
}

private void sends_each_file_in_turn () {
    var first = Path.build_filename (home, "one.txt");
    var second = Path.build_filename (home, "two.txt");
    var files = new Gee.ArrayList<File> ();
    files.add (File.new_for_path (first));
    files.add (File.new_for_path (second));
    fakes.run (() => {
        fakes.transfer.progress ("queued", 0);
        fakes.transfer.cancelled = false;
        fakes.client.removed = "";
    });

    var dialog = new SenderDialog (windows);
    dialog.add_files (files, manager.get_device ("AA:00:00:00:00:01"));
    dialog.present ();
    wait_for (() => fakes.push.sent.length == 1 && label_contains (dialog, "photo.jpg"));
    assert_cmpstr (fakes.client.destination, EQ, "AA:00:00:00:00:01");
    assert_cmpstr (fakes.push.sent[0], EQ, first);
    assert_true (label_contains (dialog, "Waiting for acceptance on Phone"));
    settle ();

    var bar = (Gtk.ProgressBar) all (dialog, typeof (Gtk.ProgressBar))[0];
    fakes.run (() => fakes.transfer.progress ("active", 1000000));
    wait_for (() => bar.fraction == 0.5);

    fakes.run (() => fakes.transfer.progress ("complete", 2000000));
    wait_for (() => fakes.push.sent.length == 2);
    assert_cmpstr (fakes.push.sent[1], EQ, second);
    assert_cmpstr (fakes.client.removed, EQ, "");
    settle ();

    fakes.run (() => fakes.transfer.progress ("complete", 2000000));
    wait_for (() => fakes.client.removed == "/org/bluez/obex/session0");
    dialog.destroy ();
}

private void a_declined_send_offers_a_retry () {
    var files = new Gee.ArrayList<File> ();
    files.add (File.new_for_path (Path.build_filename (home, "one.txt")));
    fakes.run (() => {
        fakes.transfer.progress ("queued", 0);
        fakes.push.sent.length = 0;
    });
    var dialog = new SenderDialog (windows);
    dialog.add_files (files, manager.get_device ("AA:00:00:00:00:01"));
    dialog.present ();
    wait_for (() => fakes.push.sent.length == 1);
    settle ();

    fakes.run (() => fakes.transfer.progress ("error", 0));
    wait_for (() => message () != null);
    assert_false (dialog.visible);
    assert_true (message ().secondary_text.contains ("declined by Phone"));
    fakes.run (() => fakes.transfer.progress ("queued", 0));
    message ().response (Gtk.ResponseType.ACCEPT);
    wait_for (() => fakes.push.sent.length == 2 && dialog.visible);
    settle ();
    dialog.destroy ();
}

// An error that is not one of obexd's own is shown as it is
private void a_refused_session_says_why () {
    var files = new Gee.ArrayList<File> ();
    files.add (File.new_for_path (Path.build_filename (home, "one.txt")));
    fakes.run (() => fakes.client.refuse = true);
    var dialog = new SenderDialog (windows);
    Test.expect_message (null, LogLevelFlags.LEVEL_WARNING, "*Not allowed*");
    dialog.add_files (files, manager.get_device ("AA:00:00:00:00:01"));
    wait_for (() => message () != null);
    wait_for (() => label_contains (dialog, "Not allowed"));
    Test.assert_expected_messages ();
    assert_false (label_contains (dialog, "GDBus.Error"));
    message ().response (Gtk.ResponseType.CANCEL);
    fakes.run (() => fakes.client.refuse = false);
}

// A radio can change before BlueZ has been read. A FIFO stands in for /dev/rfkill, to send the event then.
private void a_radio_change_before_bluez_is_read_is_left_alone () {
    var fifo = Path.build_filename (home, "rfkill-fifo");
    assert_cmpint (Posix.mkfifo (fifo, 0600), EQ, 0);
    Environment.set_variable ("BLUETOOTH_DAEMON_RFKILL", fifo, true);
    early_manager = new Bluetooth.ObjectManager ();
    Environment.set_variable ("BLUETOOTH_DAEMON_RFKILL", rfkill_path, true);

    var fd = Posix.open (fifo, Posix.O_WRONLY);
    assert_cmpint ((int) Posix.write (fd, RFKILL_EVENTS, 8), EQ, 8);
    wait_for (() => early_manager.ready);
    Posix.close (fd);
}

private void losing_the_adapter_is_noticed () {
    fakes.run (() => fakes.bluez.remove_adapter ());
    wait_for (() => !manager.has_adapter);
    wait_for (() => !settings.get_boolean ("enabled"));
}

// The program as a whole: run in the background, offered a file, and told to accept it
private void the_app_offers_the_contract_and_receives () {
    write_rfkill ();
    fakes.run (() => {
        fakes.bluez.devices.remove_all ();
        fakes.bluez.add_adapter ();
        fakes.bluez.add_device ("AA:00:00:00:00:01", "Phone", "phone", true, true);
        fakes.transfer.progress ("queued", 0);
        fakes.transfer.cancelled = false;
    });
    // The earlier tests' manager hears of the adapter first, so it does not change the setting under the new one
    wait_for (() => manager.has_adapter && settings.get_boolean ("enabled"));
    var contract = Path.build_filename (home, ".local", "share", "contractor");
    DirUtils.create_with_parents (contract, 0700);
    Environment.set_application_name ("test-bluetooth");
    contract = Path.build_filename (contract, "test-bluetooth.contract");

    app = new BluetoothApp ();
    GLib.Application.set_default (app);
    var receiver_seen = false;
    var step = 0;
    var finished = false;
    var deadline = get_monotonic_time () + 20 * TimeSpan.SECOND;
    Timeout.add (50, () => {
        if (get_monotonic_time () >= deadline) {
            error ("stuck at step %d, finished %s, contract %s, agent %s", step, finished.to_string (),
                FileUtils.test (contract, FileTest.EXISTS).to_string (), (app.agent_obex != null).to_string ());
        }
        if (step == 0 && FileUtils.test (contract, FileTest.EXISTS) && app.agent_obex != null
            && app.object_manager.get_device ("AA:00:00:00:00:01") != null) {
            step = 1;
            // What obexd does when a device offers a file
            Timeout.add (300, () => {
                app.agent_obex.authorize_push.begin (new ObjectPath (fakes.transfer.path), (obj, res) => {
                    try {
                        assert_cmpstr (app.agent_obex.authorize_push.end (res), EQ, "photo.jpg");
                        finished = true;
                    } catch (Error e) {
                        error ("%s", e.message);
                    }
                });
                step = 2;
                return Source.REMOVE;
            });
        } else if (step == 2 && app.has_action ("btaccept")) {
            app.activate_action ("btaccept", new Variant.string ("Accept"));
            step = 3;
        } else if (step == 3 && finished && app.bt_receivers.length () == 1) {
            // The window stays in the background until obexd says the transfer is being looked at
            assert_null (window_of (typeof (ReceiverDialog)));
            try {
                app.agent_obex.transfer_active ("/org/bluez/obex/session0");
            } catch (Error e) {
                error ("%s", e.message);
            }
            receiver_seen = true;
            window_of (typeof (ReceiverDialog)).destroy ();
            fakes.run (() => fakes.bluez.remove_adapter ());
            step = 4;
        } else if (step == 4 && !FileUtils.test (contract, FileTest.EXISTS)) {
            app.release ();
            app.quit ();
            return Source.REMOVE;
        }
        return Source.CONTINUE;
    });

    string[] args = { "io.elementary.bluetooth", "--silent" };
    assert_cmpint (app.run (args), EQ, 0);
    assert_true (receiver_seen);
}

public static int main (string[] args) {
    try {
        home = DirUtils.make_tmp ("bluetooth-test-XXXXXX");
        DirUtils.create_with_parents (Path.build_filename (home, "config"), 0700);
        FileUtils.set_contents (
            Path.build_filename (home, "config", "user-dirs.dirs"), "XDG_DOWNLOAD_DIR=\"$HOME/Downloads\"\n"
        );
    } catch (FileError e) {
        error ("%s", e.message);
    }
    // Before anything asks GLib for these
    Environment.set_variable ("HOME", home, true);
    Environment.set_variable ("XDG_CONFIG_HOME", Path.build_filename (home, "config"), true);
    Environment.set_variable ("XDG_DATA_HOME", Path.build_filename (home, ".local", "share"), true);
    rfkill_path = Path.build_filename (home, "rfkill");
    Environment.set_variable ("BLUETOOTH_DAEMON_RFKILL", rfkill_path, true);
    write_rfkill ();

    if (!start_display_and_bus ()) {
        return 77;
    }
    Environment.set_variable ("DBUS_SYSTEM_BUS_ADDRESS", test_bus.get_bus_address (), true);

    Test.init (ref args);
    Log.set_always_fatal (LogLevelFlags.LEVEL_ERROR | LogLevelFlags.LEVEL_CRITICAL);
    fakes = new Fakes (test_bus.get_bus_address ());
    settings = new Settings ("io.elementary.desktop.bluetooth");
    try {
        windows = new Gtk.Application ("io.elementary.bluetooth.test", ApplicationFlags.NON_UNIQUE);
        windows.register ();
    } catch (Error e) {
        error ("%s", e.message);
    }

    Test.add_func ("/rfkill/events", follows_the_radios);
    Test.add_func ("/manager/devices", manager_tracks_adapters_and_devices);
    Test.add_func ("/manager/power", switching_bluetooth_off_disconnects_and_blocks);
    Test.add_func ("/manager/sharing", sharing_registers_the_file_agent);
    Test.add_func ("/scan/order", scan_lists_the_likely_devices_first);
    Test.add_func ("/receive/saves", receiving_shows_progress_and_saves_the_file);
    Test.add_func ("/receive/reject", rejecting_cancels_the_transfer);
    Test.add_func ("/send/queue", sends_each_file_in_turn);
    Test.add_func ("/send/retry", a_declined_send_offers_a_retry);
    Test.add_func ("/send/refused", a_refused_session_says_why);
    Test.add_func ("/later/adapter-gone", losing_the_adapter_is_noticed);
    // Last: it runs the whole program, which takes over as the default application. GTest runs a suite together, so
    // these two have suites of their own to stay at the end.
    Test.add_func ("/app/background", the_app_offers_the_contract_and_receives);
    // Makes a manager of its own, which the app test must not have to share the settings with
    Test.add_func ("/starting/radio-change", a_radio_change_before_bluez_is_read_is_left_alone);
    var result = Test.run ();
    test_bus.stop ();
    return result;
}
