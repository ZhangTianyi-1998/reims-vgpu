# Forward a Windows USB device to a Reims guest

The experimental Windows helper selects one USB composite device or USB Bluetooth HCI radio and forwards it to a running x86-64 guest through QEMU `usb-redir`. It reads the USB configurations and endpoint information from the selected device. Composite-device recovery operates on the original Windows port. Bluetooth recovery restores the original `BTHUSB` package and driver binding.

## Prepare the host and guest

- Start the guest with a Windows QEMU build that lists `usb-redir` in `-device help` and has an `xhci` controller.
- Use 64-bit PowerShell 7, 64-bit Python 3.10 or later with PyUSB 1.3.1, and Go to build the QMP relay.
- Extract the signed [libusb-win32 1.4.0.2 binary release](https://github.com/mcuee/libusb-win32/releases/tag/release_1.4.0.2) and use its `bin/amd64` directory. The helper uses its `libusb0.dll`, and checks the SYS and DLL hashes when installing a composite filter.
- Windows must recognize a composite parent through `usbccgp`, or a Bluetooth HCI controller through `BTHUSB`. Release the selected device in usbipd-win before starting.

Bluetooth driver-package generation requires an x64 build of [libwdi](https://github.com/pbatard/libwdi) 1.5.1 named `wdi-simple.exe`. A runtime bundle can place it at `scripts/deps/libwdi/wdi-simple.exe`. Otherwise pass its local path with `--wdi-simple`. The driver worker checks a fixed file size and SHA-256 before execution.

List devices from an ordinary PowerShell window at the repository root.

```powershell
py -3 -m venv .\build\windows-usb\venv
.\build\windows-usb\venv\Scripts\python.exe -m pip install PyUSB==1.3.1
.\build\windows-usb\venv\Scripts\python.exe .\scripts\windows-usb\attach.py --list
```

The list shows a device key, USB vendor and product ID, and the port number. When multiple devices are listed, copy the key for the selected device. Bluetooth radios always require an explicit key.

```powershell
go build -o .\build\windows-usb\qmp-relay.exe .\scripts\windows-usb\qmp-relay.go
.\build\windows-usb\venv\Scripts\python.exe .\scripts\windows-usb\attach.py `
  --device '<device key from --list>' `
  --vm-dir 'C:\path\to\vm' `
  --relay .\build\windows-usb\qmp-relay.exe `
  --driver-dir 'C:\path\to\libusb-win32\bin\amd64' `
  --wdi-simple 'C:\path\to\wdi-simple.exe'
```

Use the VM directory shown by `reims-ctl list`. If the live QMP socket is elsewhere, pass its path with `--qmp`. Omit `--wdi-simple` for composite devices or when the runtime bundle contains the pinned helper.

## Bluetooth driver transaction

Windows Bluetooth peripherals disconnect while the selected radio is rebound. After UAC approval, the driver worker uses `wdi-simple.exe --extract` to create a device-specific libusb-win32 package under `%ProgramData%\Reims\WindowsUsb\<random session id>`. libwdi signs the package with a temporary self-signed certificate and adds that certificate to the `Root` and `TrustedPublisher` stores. The worker verifies the catalog signature, stages the INF with `pnputil`, and uses SetupAPI and `DiInstallDevice` to bind only the selected PnP instance.

On release, the worker deletes only the package and certificate created by that journal. It removes a remaining `libusb0` device node, scans for the device, and waits until Windows reports `BTHUSB` with the original OEM INF. It then deletes the temporary package directory and signing certificate.

If a session stops before recovery completes, keep the radio connected and run the recovery command in an elevated PowerShell 7 window.

```powershell
pwsh -File .\scripts\windows-usb\driver-session.ps1 -Recover
```

The host currently verifies the Intel Bluetooth sample through USB enumeration and a guest read of the device descriptor. HCI command and event traffic, pairing, guest driver initialization, and macOS Bluetooth audio remain pending verification. Bluetooth voice audio requires isochronous transfers, which this helper does not implement.

## Composite devices

After UAC approval, follow the prompt to unplug the selected composite device and reconnect it to its original port. The helper reports when the guest reads the device descriptor. At the final prompt, leave the device disconnected until Windows restoration completes.

## Wi-Fi coverage

The USB helper does not forward a built-in PCIe Wi-Fi controller. Windows exposes built-in Intel Wi-Fi through a PCIe function, so it never appears as a forwardable USB parent. Use the VM network path for that hardware.

A USB Wi-Fi adapter can be considered only when Windows presents it as a supported USB composite parent and the macOS guest has a compatible driver and firmware. Forwarding the USB device does not make an unsupported chipset work and does not bridge the Windows Wi-Fi connection into the guest. This path remains unverified.

## Use from a Windows plugin

Use `--list-json` to read device keys and compatibility results. Run a selected device with `--session-dir` pointing to a per-session directory. The helper writes the current phase and descriptor-read result to `state.json`. Create `cancel.request` in that directory to release it through the Windows driver transaction.

The driver transaction uses the same capture mutex as the community USB/IP controller. Release the active session and wait for its recovery before starting another one.

## Preview coverage

The current forwarding layer handles control, bulk and interrupt transfers.
USB hubs, storage and boot keyboards or mice require a separate host handoff
before capture. Isochronous transfers and bulk streams remain out of scope
for this helper.

When the guest switches an Apple device's USB mode, the device re-enumerates
at a new address. The helper then waits up to 20 seconds for it to return to
the same port and attaches it to the guest once more, retrying the filtered
device's opening for 15 seconds while libusb0 still exposes the old and new
instances. For an Apple device, the hub's address picks between them; every
other device must match the hub's descriptor exactly. A second address change,
or an error while the device stays at its address, ends the session. While
the device is away, the elevated driver session holds the temporary filter
for 30 seconds, and accepts a re-enumeration in the first 60. Set
`REIMS_USB_DEBUG_LOG` to a file path to log how each filtered device was
matched.

The Air M3 was the physical sample in the [initial enumeration test](https://github.com/reims-go/reims-vgpu/pull/6). Tests cover selection, non-default configuration values, duplicate models, composite recovery, Bluetooth journal validation and Bluetooth driver recovery. Broader physical device coverage and Xcode wired debugging are pending.

The driver transaction and forwarding protocol are adapted from [MonchiLin's Windows iPad contribution](https://github.com/MonchiLin/reims-vgpu/tree/5e69f1ba9d0f0267a670a1fb836b794184ec36bf/scripts/windows-ipad) under this repository's [dual license](../LICENSE). The libwdi path follows the single-instance flow used by [fili](https://github.com/PyLuke73/fili).

If a public runtime distributes `wdi-simple.exe`, its build must record the libwdi source commit and build recipe and include the LGPL, GPL, libusb-win32 notices, complete corresponding source, license texts, and a checksum manifest. Do not commit the local development binary to this repository.
