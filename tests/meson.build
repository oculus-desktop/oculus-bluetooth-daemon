# Built only for `meson test`
src = meson.project_source_root() / 'src'

configure_file(
    input: meson.project_source_root() / 'data' / 'gschema.xml',
    output: 'io.elementary.bluetooth.gschema.xml',
    copy: true,
)
schemas = custom_target(
    'test-schemas',
    output: 'gschemas.compiled',
    command: [find_program('glib-compile-schemas'), '--strict', '--targetdir=@OUTDIR@', meson.current_build_dir()],
    build_by_default: false,
)

test('bluetooth', executable(
    'test-bluetooth',
    'BluetoothTest.vala',
    'Fakes.vala',
    'Helpers.vala',
    src / 'Application.vala',
    src / 'Services' / 'Adapter.vala',
    src / 'Services' / 'Device.vala',
    src / 'Services' / 'Manager.vala',
    src / 'Services' / 'ObexAgent.vala',
    src / 'Services' / 'RFKill.vala',
    src / 'Services' / 'Session.vala',
    src / 'Services' / 'Transfer.vala',
    src / 'Dialog' / 'ReceiverDialog.vala',
    src / 'Dialog' / 'SenderDialog.vala',
    src / 'Dialog' / 'ScanDialog.vala',
    src / 'Dialog' / 'DeviceRow.vala',
    dependencies: [granite_dep, gtk_dep, posix_dep],
    build_by_default: false,
), env: {'GSETTINGS_SCHEMA_DIR': meson.current_build_dir(), 'GSETTINGS_BACKEND': 'memory'}, depends: schemas)
