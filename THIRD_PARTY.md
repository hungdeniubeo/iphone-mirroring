# Third-party software

This project is licensed under GPL-3.0 (see LICENSE). It uses [pymobiledevice3](https://github.com/doronz88/pymobiledevice3) version 11.64.0 and Apple's macOS frameworks. The bridge extends the pinned upstream HTTP server at runtime without modifying its installed source files. Upstream source is available at [v11.64.0](https://github.com/doronz88/pymobiledevice3/tree/v11.64.0). The distributed Python package includes its source and metadata.

Portable builds use [CPython](https://github.com/python/cpython) from [python-build-standalone](https://github.com/astral-sh/python-build-standalone), installed through [uv](https://github.com/astral-sh/uv). Bundled packages retain their original license and distribution metadata in `Contents/Resources/runtime`. The exact installed versions are recorded in `Contents/Resources/requirements-resolved.txt`; corresponding package source distributions are available from [PyPI](https://pypi.org/). Python and native dependency licenses remain separate from this project's license. The build scripts and corresponding bridge/viewer source are provided in this repository.

iPhone, macOS, and related marks belong to Apple Inc. This independent project is not affiliated with Apple.

## In-app Apple Accounts preview

Full builds install [sideload](https://github.com/darkamenosa/sideload/tree/f014cf0254dc7b61133c5a676577f15b1cd42038) (MIT) at the pinned source commit. Its [license](https://github.com/darkamenosa/sideload/blob/f014cf0254dc7b61133c5a676577f15b1cd42038/LICENSE) is included in the installed distribution. The account backend uses its Apple authentication, Keychain, developer-service, certificate and provisioning helpers. It uses Requests, PyObjC, cryptography and macOS system services. Local Anisette remains the default; Remote Anisette v3 is optional and requires explicit selection. This is an unofficial client and is independent of Apple. Review these dependencies before using an Apple Account.

### Remote Anisette v3

The v3 protocol adapter follows [isideload’s public implementation](https://github.com/nab138/isideload/tree/aa13fece9b77eee5f16c682a1e36d3306a9befc9/isideload/src/anisette/remote_v3) (MIT, copyright 2025 nab138). The protocol reference license is included below. The Python implementation uses the bundled websockets library and Requests. The selected third-party service receives provisioning identifiers and provisioning material, but not the Apple account password, verification code or developer token. TLS remains enabled. The remote operators are independent, and their availability or privacy practices are not guaranteed.

MIT License

Copyright (c) 2025 nab138

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.

