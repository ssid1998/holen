# Third-Party Notices

Stow builds on open-source software and respects all upstream licenses and attributions.

## MDM (Mac Download Manager)
- **Repository:** https://github.com/rizaardiyanto1412/mdm
- **License:** MIT License
- **Copyright:** Copyright (c) 2026 Riza Ardiyanto
- **Usage:** Core multi-connection download engine (`Sources/MDMCore`) and initial app/extension scaffold.

## yt-dlp (Optional Media Downloads)
- **Repository:** https://github.com/yt-dlp/yt-dlp
- **License:** The Unlicense
- **Usage:** Optional runtime download only when the user enables Media downloads in Settings (off by default). Verified via SHA-256 against `SHA2-256SUMS` before unpacking.

## Planned Isolated Helper Runtimes (Bundled in `Contents/Helpers/` when enabled)

### libtorrent-rasterbar
- **Repository:** https://github.com/arvidn/libtorrent
- **License:** BSD-3-Clause
- **Usage:** Planned isolated BitTorrent helper binary (`Contents/Helpers/holen-torrentd`) driven over JSON-lines IPC by `SubprocessTorrentEngine`.

### Boost C++ Libraries
- **Repository:** https://github.com/boostorg/boost
- **License:** Boost Software License 1.0 (BSL-1.0)
- **Usage:** C++ networking/utility dependency of the isolated `libtorrent-rasterbar` helper binary.

### OpenSSL 3.x
- **Repository:** https://github.com/openssl/openssl
- **License:** Apache License 2.0
- **Usage:** TLS/crypto dependency of the isolated `libtorrent-rasterbar` helper binary.

### llama.cpp
- **Repository:** https://github.com/ggml-org/llama.cpp
- **License:** MIT License
- **Usage:** Planned isolated local AI inference helper (`Contents/Helpers/llama-cli`) for direct on-device GGUF classification on macOS 14+ without requiring Ollama.

## Google Sans
- **Repository:** https://github.com/googlefonts/googlesans
- **License:** SIL Open Font License, Version 1.1
- **Copyright:** Copyright 2025 The Google Sans Project Authors
- **Usage:** Bundled in `Sources/Stow/Resources/Fonts/GoogleSans.ttf` for section and modal headings.

### SIL Open Font License 1.1
Copyright 2025 The Google Sans Project Authors (https://github.com/googlefonts/googlesans)

This Font Software is licensed under the SIL Open Font License, Version 1.1.
This license is copied below, and is also available with a FAQ at:
https://openfontlicense.org

-----------------------------------------------------------
SIL OPEN FONT LICENSE Version 1.1 - 26 February 2007
-----------------------------------------------------------

PREAMBLE
The goals of the Open Font License (OFL) are to stimulate worldwide
development of collaborative font projects, to support the font creation
efforts of academic and linguistic communities, and to provide a free and
open framework in which fonts may be shared and improved in partnership
with others.

The OFL allows the licensed fonts to be used, studied, modified and
redistributed freely as long as they are not sold by themselves. The
fonts, including any derivative works, can be bundled, embedded,
redistributed and/or sold with any software provided that any reserved
names are not used by derivative works. The fonts and documents must not
be sold by themselves. The fonts and derivative works cannot be
distributed under any other license. The requirement for fonts to remain
under this license does not apply to any document created using the
fonts or their derivatives.

DEFINITIONS
"Font Software" refers to the set of files released by the Copyright
Holder(s) under this license and clearly marked as such. This may
include source files, build scripts and documentation.

"Reserved Font Name" refers to any names specified as such after the
copyright statement(s).

"Original Version" refers to the collection of Font Software components as
distributed by the Copyright Holder(s).

"Modified Version" refers to any derivative made by adding to, deleting,
or substituting -- in part or in whole -- any of the components of the
Original Version, by changing formats or by porting the Font Software to a
new environment.

"Author" refers to any designer, engineer, programmer, technical
writer or other person who contributes to the Font Software.

PERMISSION & CONDITIONS
Permission is hereby granted, free of charge, to any person obtaining
a copy of the Font Software, to use, study, copy, merge, embed, modify,
redistribute, and sell modified and unmodified copies of the Font
Software, subject to the following conditions:

1) Neither the Font Software nor any of its individual components,
in Original or Modified Versions, may be sold by themselves.

2) Original or Modified Versions of the Font Software may be bundled,
redistributed and/or sold with any software, provided that each copy
contains the above copyright notice and this license. These can be
included either as stand-alone text files, human-readable headers or
in the appropriate machine-readable metadata fields within text or
binary files as long as those fields can be easily viewed by the user.

3) No Modified Version of the Font Software may use the Reserved Font
Name(s) unless explicit written permission is granted by the Copyright
Holder. This restriction applies only to the original placeholder
name as presented to the user in the Original Version.

4) The name(s) of the Copyright Holder(s) or the Author(s) of the Font
Software shall not be used to endorse or promote products derived from
the Font Software without specific written prior permission.

5) The Font Software, modified or unmodified, in part or in whole,
must be distributed entirely under this license, and must not be
distributed under any other license. The requirement for fonts to remain
under this license does not apply to any document created using the
fonts or their derivatives.

TERMINATION
This license becomes null and void if any of the above conditions are
not met.

DISCLAIMER
THE FONT SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,
EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO WARRANTIES OF
MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT
OF COPYRIGHT, PATENT, TRADE MARK, OR OTHER RIGHT. IN NO EVENT SHALL THE
COPYRIGHT HOLDER BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY,
INCLUDING ANY ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF
OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
