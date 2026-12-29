# HEIC and AVIF pictures

This folder lets the Flutter app, the Windows app, the Linux app and the server open HEIC and AVIF
pictures. The native Mac, iPhone and iPad apps don't need it, because Apple's systems can already
open them.

These libraries do the work:

| Library | Version | Licence | What it does |
| --- | --- | --- | --- |
| libheif | 1.23.7 | LGPL-3.0-or-later | opens the file |
| libde265 | 1.1.3 | LGPL-3.0-or-later | decodes HEIC |
| dav1d | 1.5.3 | BSD-2-Clause | decodes AVIF |

There is nothing to install by hand for them. The build downloads their source code, checks that it
is the expected one, and builds it into the app.

To update a library, change its version and checksum in `fetch.cmake`, its version in
`core/build.rs`, and the table above.
