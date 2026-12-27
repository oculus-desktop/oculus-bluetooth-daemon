// The Bluetooth agent against stand-in services. The private bus doubles as the system bus, and a plain file stands
// in for /dev/rfkill.
//
// The program's manager lives as long as its process and listens to the settings and the buses all that time, so every
// case runs in a process of its own, with a home and stand-ins made for it and removed afterwards, on a bus its parent
// puts up for it and takes down.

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

// True in the parent, which only waits for the case to pass in its own process
private bool ran_apart () {
    if (Test.subprocess ()) {
        return false;
    }
    Test.trap_subprocess (null, 60 * TimeSpan.SECOND, TestSubprocessFlags.STDERR);
    Test.trap_assert_passed ();
    return true;
}

private void remove_tree (File file) {
    if (!file.query_exists ()) {
        return;
    }
    try {
        if (file.query_file_type (FileQueryInfoFlags.NOFOLLOW_SYMLINKS) == FileType.DIRECTORY) {
            var children = file.enumerate_children (FileAttribute.STANDARD_NAME, FileQueryInfoFlags.NOFOLLOW_SYMLINKS);
            FileInfo? info;
            while ((info = children.next_file ()) != null) {
                remove_tree (file.get_child (info.get_name ()));
            }
        }
        file.delete ();
    } catch (Error e) {
        error ("%s", e.message);
    }
}

// The stand-ins with nothing in BlueZ yet, a radio file, settings and an application for the windows
private void set_up_stand_ins (void* fixture) {
    if (!Test.subprocess ()) {
        // The case's process finds the bus in its environment. Here, because the helper GTestDBus forks would keep the
        // case's output open, and the parent waiting for it.
        assert_true (start_display_and_bus ());
        return;
    }
    write_rfkill ();
    var address = Environment.get_variable ("DBUS_SESSION_BUS_ADDRESS");
    Environment.set_variable ("DBUS_SYSTEM_BUS_ADDRESS", address, true);
    fakes = new Fakes (address);
    settings = new Settings ("io.elementary.desktop.bluetooth");
    try {
        windows = new Gtk.Application ("io.elementary.bluetooth.test", ApplicationFlags.NON_UNIQUE);
        windows.register ();
    } catch (Error e) {
        error ("%s", e.message);
    }
}

// Also an adapter with a paired phone, and the manager that has read them
private void set_up_manager (void* fixture) {
    set_up_stand_ins (fixture);
    if (!Test.subprocess ()) {
        return;
    }
    settings.set_boolean ("enabled", false);
    fakes.run (() => {
        fakes.bluez.add_adapter ();
        fakes.bluez.add_device ("AA:00:00:00:00:01", "Phone", "phone", true, true);
    });
    manager = new Bluetooth.ObjectManager ();
    wait_for (() => manager.ready && settings.get_boolean ("enabled"));
}

// Taking a bus down clears the display along with the bus address
private void stop_bus () {
    var display = Environment.get_variable ("DISPLAY");
    var runtime = Environment.get_variable ("XDG_RUNTIME_DIR");
    test_bus.down ();
    test_bus = null;
    if (display != null) {
        Environment.set_variable ("DISPLAY", display, true);
    }
    if (runtime != null) {
        Environment.set_variable ("XDG_RUNTIME_DIR", runtime, true);
    }
}

private void tear_down (void* fixture) {
    if (Test.subprocess ()) {
        foreach (var window in Gtk.Window.list_toplevels ()) {
            ((Gtk.Window) window).destroy ();
        }
        // Lets the windows be freed, with what they hold
        settle ();
    } else {
        stop_bus ();
    }
    remove_tree (File.new_for_path (home));
}

private void follows_the_radios (void* fixture) {
    if (ran_apart ()) {
        return;
    }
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

private void manager_tracks_adapters_and_devices (void* fixture) {
    if (ran_apart ()) {
        return;
    }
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

private void switching_bluetooth_off_disconnects_and_blocks (void* fixture) {
    if (ran_apart ()) {
        return;
    }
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

private void sharing_registers_the_file_agent (void* fixture) {
    if (ran_apart ()) {
        return;
    }
    wait_for (() => fakes.agents.calls != "");
    fakes.run (() => fakes.agents.calls = "");
    settings.set_boolean ("sharing", false);
    wait_for (() => fakes.agents.calls == "-");
    settings.set_boolean ("sharing", true);
    wait_for (() => fakes.agents.calls == "-+");
}

private void scan_lists_the_likely_devices_first (void* fixture) {
    if (ran_apart ()) {
        return;
    }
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
    // A nameless one arriving goes after the named ones
    fakes.run (() => extra = fakes.bluez.add_device ("AA:00:00:00:00:07", null, "audio-card", false, false));
    wait_for (() => row_names (dialog).length == 5);
    assert_cmpstr (row_names (dialog)[2], EQ, "Zed");
    fakes.run (() => fakes.bluez.remove_device (extra));
    wait_for (() => row_names (dialog).length == 4);

    button_labelled (row, "Send").clicked ();
    assert_cmpstr (chosen.address, EQ, "AA:00:00:00:00:01");
    wait_for (() => !manager.check_discovering ());
}

private void receiving_shows_progress_and_saves_the_file (void* fixture) {
    if (ran_apart ()) {
        return;
    }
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

private void rejecting_cancels_the_transfer (void* fixture) {
    if (ran_apart ()) {
        return;
    }
    fakes.run (() => fakes.transfer.progress ("queued", 0));
    var dialog = new ReceiverDialog (windows);
    dialog.set_transfer ("Phone", "phone", fakes.transfer.path);
    dialog.present ();
    dialog.response (Gtk.ResponseType.ACCEPT);
    assert_true (fakes.transfer.cancelled);
}

private void sends_each_file_in_turn (void* fixture) {
    if (ran_apart ()) {
        return;
    }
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

private void a_declined_send_offers_a_retry (void* fixture) {
    if (ran_apart ()) {
        return;
    }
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

// Through the program, as a file manager starts it: a failed send that was given up on leaves nothing behind, so
// sending to the same device again starts over
private void a_cancelled_retry_leaves_the_device_free (void* fixture) {
    if (ran_apart ()) {
        return;
    }
    var file = Path.build_filename (home, "one.txt");
    try {
        FileUtils.set_contents (file, "one");
    } catch (FileError e) {
        error ("%s", e.message);
    }
    DirUtils.create_with_parents (Path.build_filename (home, ".local", "share", "contractor"), 0700);
    Environment.set_application_name ("test-bluetooth");
    fakes.run (() => {
        fakes.transfer.progress ("queued", 0);
        fakes.push.sent.length = 0;
    });

    app = new BluetoothApp ();
    GLib.Application.set_default (app);
    var finished = false;
    Timeout.add (50, () => {
        wait_for (() => window_of (typeof (ScanDialog)) != null);
        var scan = window_of (typeof (ScanDialog));
        var send = button_labelled (all (scan, typeof (DeviceRow))[0], "Send");
        send.clicked ();
        wait_for (() => fakes.push.sent.length == 1 && window_of (typeof (SenderDialog)) != null);
        var first = window_of (typeof (SenderDialog));
        settle ();

        fakes.run (() => fakes.transfer.progress ("error", 0));
        wait_for (() => message () != null);
        fakes.run (() => fakes.transfer.progress ("queued", 0));
        message ().response (Gtk.ResponseType.CANCEL);
        wait_for (() => message () == null);

        send.clicked ();
        wait_for (() => window_of (typeof (SenderDialog)) != null);
        assert_true (window_of (typeof (SenderDialog)) != first);
        wait_for (() => fakes.push.sent.length == 2);
        assert_cmpuint (app.bt_senders.length (), EQ, 1);
        finished = true;
        app.release ();
        app.quit ();
        return Source.REMOVE;
    });

    string[] args = { "io.elementary.bluetooth", "--silent", "-f", file };
    assert_cmpint (app.run (args), EQ, 0);
    assert_true (finished);
}

// An error that is not one of obexd's own is shown as it is
private void a_refused_session_says_why (void* fixture) {
    if (ran_apart ()) {
        return;
    }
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
private void a_radio_change_before_bluez_is_read_is_left_alone (void* fixture) {
    if (ran_apart ()) {
        return;
    }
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

private void losing_the_adapter_is_noticed (void* fixture) {
    if (ran_apart ()) {
        return;
    }
    fakes.run (() => fakes.bluez.remove_adapter ());
    wait_for (() => !manager.has_adapter);
    wait_for (() => !settings.get_boolean ("enabled"));
}

// The program as a whole: run in the background, offered a file, and told to accept it
private void the_app_offers_the_contract_and_receives (void* fixture) {
    if (ran_apart ()) {
        return;
    }
    write_rfkill ();
    fakes.run (() => {
        fakes.bluez.devices.remove_all ();
        fakes.bluez.add_adapter ();
        fakes.bluez.add_device ("AA:00:00:00:00:01", "Phone", "phone", true, true);
        fakes.transfer.progress ("queued", 0);
        fakes.transfer.cancelled = false;
    });
    // A download of the same name but another size is already there, so the offer is still taken
    var downloads = Path.build_filename (home, "Downloads");
    DirUtils.create_with_parents (downloads, 0700);
    try {
        FileUtils.set_contents (Path.build_filename (downloads, "photo.jpg"), "older");
    } catch (FileError e) {
        error ("%s", e.message);
    }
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

// A finished file's window is gone for good: the panel's TransferActive must not bring it back
private void the_app_forgets_a_finished_receive (void* fixture) {
    if (ran_apart ()) {
        return;
    }
    write_rfkill ();
    fakes.run (() => {
        fakes.bluez.devices.remove_all ();
        fakes.bluez.add_adapter ();
        fakes.bluez.add_device ("AA:00:00:00:00:01", "Phone", "phone", true, true);
        fakes.transfer.progress ("queued", 0);
        // Nothing to move when it completes
        fakes.transfer.received = Path.build_filename (home, "received.bin");
    });
    try {
        FileUtils.set_contents (fakes.transfer.received, "new");
    } catch (FileError e) {
        error ("%s", e.message);
    }
    DirUtils.create_with_parents (Path.build_filename (home, "Downloads"), 0700);
    DirUtils.create_with_parents (Path.build_filename (home, ".local", "share", "contractor"), 0700);
    Environment.set_application_name ("test-bluetooth");

    app = new BluetoothApp ();
    GLib.Application.set_default (app);
    var step = 0;
    var finished = false;
    var deadline = get_monotonic_time () + 20 * TimeSpan.SECOND;
    Timeout.add (50, () => {
        if (get_monotonic_time () >= deadline) {
            error ("stuck at step %d with %u receivers", step, app.bt_receivers.length ());
        }
        if (step == 0 && app.agent_obex != null && app.object_manager.get_device ("AA:00:00:00:00:01") != null) {
            step = 1;
            Timeout.add (300, () => {
                app.agent_obex.authorize_push.begin (new ObjectPath (fakes.transfer.path));
                step = 2;
                return Source.REMOVE;
            });
        } else if (step == 2 && app.has_action ("btaccept")) {
            app.activate_action ("btaccept", new Variant.string ("Accept"));
            step = 3;
        } else if (step == 3 && app.bt_receivers.length () == 1) {
            fakes.run (() => fakes.transfer.progress ("active", 1000000));
            step = 4;
        } else if (step == 4) {
            try {
                // Closed during the transfer, it can still be brought back
                app.agent_obex.transfer_active ("/org/bluez/obex/session0");
                var window = window_of (typeof (ReceiverDialog));
                if (window != null && window.hide_on_close) {
                    window.close ();
                    assert_cmpuint (app.bt_receivers.length (), EQ, 1);
                    app.agent_obex.transfer_active ("/org/bluez/obex/session0");
                    assert_nonnull (window_of (typeof (ReceiverDialog)));
                    fakes.run (() => fakes.transfer.progress ("complete", 2000000));
                    step = 5;
                }
            } catch (Error e) {
                error ("%s", e.message);
            }
        } else if (step == 5 && app.bt_receivers.length () == 0) {
            // Another file of the session, whose window is never shown
            fakes.run (() => fakes.transfer.progress ("queued", 0));
            app.agent_obex.authorize_push.begin (new ObjectPath (fakes.transfer.path));
            step = 6;
        } else if (step == 6 && app.bt_receivers.length () == 1) {
            fakes.run (() => fakes.transfer.progress ("error", 0));
            step = 7;
        } else if (step == 7 && app.bt_receivers.length () == 0) {
            try {
                app.agent_obex.transfer_active ("/org/bluez/obex/session0");
            } catch (Error e) {
                error ("%s", e.message);
            }
            assert_null (window_of (typeof (ReceiverDialog)));
            finished = true;
            app.release ();
            app.quit ();
            return Source.REMOVE;
        }
        return Source.CONTINUE;
    });

    string[] args = { "io.elementary.bluetooth", "--silent" };
    assert_cmpint (app.run (args), EQ, 0);
    assert_true (finished);
}

private void add (TestSuite suite, string name, TestFixtureFunc set_up, TestFixtureFunc body) {
    suite.add (new TestCase (name, set_up, body, tear_down));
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

    Test.init (ref args);
    // A first bus before GTK starts its threads: GTestDBus forks a helper at that point and keeps it, and a helper
    // forked from a threaded process can hang with the test's output open
    if (!Test.subprocess ()) {
        if (!start_display_and_bus ()) {
            remove_tree (File.new_for_path (home));
            return 77;
        }
        stop_bus ();
    }
    Log.set_always_fatal (LogLevelFlags.LEVEL_ERROR | LogLevelFlags.LEVEL_CRITICAL);

    var suite = new TestSuite ("bluetooth");
    add (suite, "rfkill-events", set_up_stand_ins, follows_the_radios);
    add (suite, "manager-devices", set_up_stand_ins, manager_tracks_adapters_and_devices);
    add (suite, "manager-power", set_up_manager, switching_bluetooth_off_disconnects_and_blocks);
    add (suite, "manager-sharing", set_up_manager, sharing_registers_the_file_agent);
    add (suite, "scan-order", set_up_manager, scan_lists_the_likely_devices_first);
    add (suite, "receive-saves", set_up_stand_ins, receiving_shows_progress_and_saves_the_file);
    add (suite, "receive-reject", set_up_stand_ins, rejecting_cancels_the_transfer);
    add (suite, "send-queue", set_up_manager, sends_each_file_in_turn);
    add (suite, "send-retry", set_up_manager, a_declined_send_offers_a_retry);
    add (suite, "send-after-cancel", set_up_manager, a_cancelled_retry_leaves_the_device_free);
    add (suite, "send-refused", set_up_manager, a_refused_session_says_why);
    add (suite, "adapter-gone", set_up_manager, losing_the_adapter_is_noticed);
    add (suite, "radio-change-while-starting", set_up_stand_ins, a_radio_change_before_bluez_is_read_is_left_alone);
    add (suite, "app-receive-finished", set_up_stand_ins, the_app_forgets_a_finished_receive);
    add (suite, "app-background", set_up_stand_ins, the_app_offers_the_contract_and_receives);
    TestSuite.get_root ().add_suite ((owned) suite);
    return Test.run ();
}
