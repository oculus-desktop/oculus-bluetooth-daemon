
Name:           oculus-bluetooth-daemon
Version:        27.0
Release:        %autorelease -b 10
Summary:        Send and receive files over Bluetooth
License:        GPL-3.0-or-later
URL:            https://github.com/oculus-desktop/oculus-bluetooth-daemon
# This spec lives in the source repository; the archive is "git archive" of the released commit
Source0:        %{name}-%{version}.tar.gz

BuildRequires:  meson
BuildRequires:  xorg-x11-server-Xvfb
BuildRequires:  dbus-daemon
BuildRequires:  gcc
BuildRequires:  vala
BuildRequires:  gettext
BuildRequires:  desktop-file-utils
BuildRequires:  libappstream-glib
BuildRequires:  sassc
BuildRequires:  git
BuildRequires:  pkgconfig(granite-9)
BuildRequires:  pkgconfig(gtk4)
BuildRequires:  pkgconfig(systemd)
BuildRequires:  systemd-rpm-macros

%description
The service and window that send files to Bluetooth devices and receive them.

It originated at elementary OS (https://github.com/elementary/bluetooth-daemon)
and is now maintained by Oculus Desktop.

%prep
%autosetup

%build
%meson 
%meson_build

%install
%meson_install
%find_lang io.elementary.bluetooth

%check
# as the repositories' CI runs them: a virtual X display, no accessibility bus, software rendering
export LANG=C.UTF-8 NO_AT_BRIDGE=1 GTK_A11Y=none GSK_RENDERER=cairo GSETTINGS_BACKEND=memory GDK_BACKEND=x11
export XDG_RUNTIME_DIR="$(mktemp -d)"
xvfb-run -a -s '-screen 0 1280x800x24' dbus-run-session -- meson test -C %{_vpath_builddir} --print-errorlogs --timeout-multiplier 3

%post
%systemd_user_post io.elementary.bluetooth.service

%preun
%systemd_user_preun io.elementary.bluetooth.service

%postun
%systemd_user_postun io.elementary.bluetooth.service

%files -f io.elementary.bluetooth.lang
%license LICENSE
%{_bindir}/io.elementary.bluetooth
%{_userunitdir}/io.elementary.bluetooth.service
%{_datadir}/applications/io.elementary.bluetooth.desktop
%{_datadir}/glib-2.0/schemas/io.elementary.bluetooth.gschema.xml
%{_datadir}/icons/hicolor/32x32/apps/io.elementary.bluetooth.svg
%{_datadir}/icons/hicolor/32x32@2/apps/io.elementary.bluetooth.svg
%{_datadir}/icons/hicolor/48x48/apps/io.elementary.bluetooth.svg
%{_datadir}/icons/hicolor/48x48@2/apps/io.elementary.bluetooth.svg
%{_datadir}/icons/hicolor/64x64/apps/io.elementary.bluetooth.svg
%{_datadir}/icons/hicolor/64x64@2/apps/io.elementary.bluetooth.svg
%{_metainfodir}/io.elementary.bluetooth.metainfo.xml

%changelog
%autochangelog
