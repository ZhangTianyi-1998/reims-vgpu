# Third-Party Notices

The build and packaging scripts were migrated from Reims-Go and are licensed
under the Apache License, Version 2.0 (see `LICENSE` alongside the scripts).
Local compatibility patches under `patches/` use terms compatible with their
target upstream projects (see `patches/LICENSE`).

The portable runtime bundle (`reims-runtime-win-x64-<commit>.tar.zst`) contains
precompiled binaries built from the following upstream open-source projects.
Each runtime release ships the matching source package, `NOTICE.md`, and
`licenses/`:

1. **reims-vgpu / reims-ctl**
   - Upstream: https://github.com/steelbrain/reims-vgpu
   - License: `GPL-2.0-or-later OR LGPL-3.0-or-later`
2. **metal2vulkan / metal2vulkan-runtime**
   - Upstream: https://github.com/steelbrain/metal2vulkan
   - License: `GPL-2.0-or-later OR LGPL-3.0-or-later`
3. **reims-util**
   - Upstream: https://github.com/steelbrain/reims-util
   - License: `GPL-2.0-or-later OR LGPL-3.0-or-later`
4. **QEMU (qemu-reims-vgpu fork)**
   - Upstream: https://github.com/steelbrain/qemu-reims-vgpu
   - License: `GPL-2.0-only` / `GPL-2.0-or-later` (and component licenses in QEMU)
5. **MSYS2 CLANG64 runtime libraries, libva, Mesa vaon12**
   - Upstream: https://github.com/msys2/MINGW-packages
   - License: Respective open-source licenses of each packaged DLL (bundled under `licenses/msys2/` in the runtime archive)

No Apple proprietary files, macOS installers, recovery images, or SMC keys are
included in this repository or in any runtime bundle.
