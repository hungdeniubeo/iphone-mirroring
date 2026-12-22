# Third-party software

This project is licensed under GPL-3.0 (see LICENSE). It uses [pymobiledevice3](https://github.com/doronz88/pymobiledevice3) version 11.64.0 and Apple's macOS frameworks. The bridge extends the pinned upstream HTTP server at runtime without modifying its installed source files. Upstream source is available at [v11.64.0](https://github.com/doronz88/pymobiledevice3/tree/v11.64.0). The distributed Python package includes its source and metadata.

Portable builds use [CPython](https://github.com/python/cpython) from [python-build-standalone](https://github.com/astral-sh/python-build-standalone), installed through [uv](https://github.com/astral-sh/uv). Bundled packages retain their original license and distribution metadata in `Contents/Resources/runtime`. The exact installed versions are recorded in `Contents/Resources/requirements-resolved.txt`; corresponding package source distributions are available from [PyPI](https://pypi.org/). Python and native dependency licenses remain separate from this project's license. The build scripts and corresponding bridge/viewer source are provided in this repository.

iPhone, macOS, and related marks belong to Apple Inc. This independent project is not affiliated with Apple.

## In-app Apple Accounts preview

Full builds install [sideload](https://github.com/darkamenosa/sideload/tree/f014cf0254dc7b61133c5a676577f15b1cd42038) (MIT) at the pinned source commit. Its [license](https://github.com/darkamenosa/sideload/blob/f014cf0254dc7b61133c5a676577f15b1cd42038/LICENSE) is included in the installed distribution. The account backend uses its Apple authentication, Keychain, developer-service, certificate and provisioning helpers. It uses Requests, PyObjC, cryptography and macOS system services. No external anisette provider is configured. This is an unofficial client and is independent of Apple. Review these dependencies before using an Apple Account.
