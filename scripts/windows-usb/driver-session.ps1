#requires -Version 7.0
# Based on MonchiLin/reims-vgpu@5e69f1ba9d0f0267a670a1fb836b794184ec36bf.
# Only the selected device's filter transaction runs elevated.
[CmdletBinding(DefaultParameterSetName = 'Session')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Session')][string]$DriverDir,
    [Parameter(Mandatory, ParameterSetName = 'Session')][ValidateRange(1, 2147483647)][int]$OwnerPid,
    [Parameter(Mandatory, ParameterSetName = 'Session')][ValidatePattern('\A[a-f0-9]{32}\z', Options = 'CultureInvariant')][string]$Token,
    [Parameter(ParameterSetName = 'Session')][string]$WdiSimple,
    [Parameter(ParameterSetName = 'Session')][switch]$ManagedSession,
    [Parameter(Mandatory, ParameterSetName = 'Recover')][switch]$Recover,
    [Parameter(Mandatory, ParameterSetName = 'ListDevices')][switch]$ListDevices
)

$ErrorActionPreference = 'Stop'
$script:settings = @('UpperFilters')
$script:idPattern = '\AUSB\\VID_[0-9a-f]{4}&PID_[0-9a-f]{4}\\[a-z0-9_&.-]{1,200}\z'
$script:hardwarePattern = '\AUSB\\VID_[0-9a-f]{4}&PID_[0-9a-f]{4}&REV_[0-9a-f]{4}\z'
$script:driverPattern = '\A\{[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\}\\[0-9]{4}\z'
$script:bluetoothDriverPattern = '\A\{e0cbf06c-cd8b-4647-bb8a-263b43f0f974\}\\[0-9]{4}\z'
$script:legacyHardwareId = 'USB\VID_05AC&PID_12AB&REV_1503'
$script:legacyDriverPattern = '\A\{88bae032-5a81-49f0-bc3d-a4ff138216d6\}\\[0-9]{4}\z'
$script:control = 'SYSTEM\CurrentControlSet'
# Keep the journal location so -Recover can restore an earlier preview session.
$script:journalName = 'SOFTWARE\Reims.WindowsIpadAirM3AttachLab'
$script:replugTimeoutSeconds = 90
$script:unplugTimeoutSeconds = 90
$script:activeTimeoutSeconds = 180
# From libusb-win32-bin-1.4.0.2.zip, bin/amd64/libusb0.sys.
$script:driverSha256 = 'CDA0070FE4F7C5DE5D3BB06FA6D7E29E6F6740C0F2FA319FB5C1AF235D78D616'
$script:wdiSha256 = 'E13085AEC8B2DF45460AB6E6814C9982895EF2E424C3DB577EE7FBBC8F4DCEF0'

function Refuse([string]$Message) { throw [System.ApplicationException]::new($Message) }

function Lock-DriverMutex([Threading.Mutex]$Mutex, [string]$BusyMessage) {
    try { $acquired = $Mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { return }
    if (-not $acquired) { Refuse $BusyMessage }
}

function Initialize-Native {
    if ('ReimsUsb' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Diagnostics;
using System.IO.Pipes;
using System.Runtime.InteropServices;
using System.Security.Principal;
using Microsoft.Win32.SafeHandles;

[assembly: DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
public static class ReimsUsb {
    [DllImport("cfgmgr32.dll", ExactSpelling=true, CharSet=CharSet.Unicode)]
    static extern uint CM_Locate_DevNodeW(out uint node, string id, uint flags);
    [DllImport("cfgmgr32.dll", ExactSpelling=true)]
    static extern uint CM_Get_Parent(out uint parent, uint node, uint flags);
    [DllImport("cfgmgr32.dll", ExactSpelling=true, CharSet=CharSet.Unicode)]
    static extern uint CM_Get_Device_IDW(uint node, System.Text.StringBuilder id, uint size, uint flags);
    [DllImport("cfgmgr32.dll", ExactSpelling=true)]
    static extern uint CM_Set_DevNode_Registry_PropertyW(uint node, uint property, byte[] data, uint length, uint flags);
    [DllImport("cfgmgr32.dll", ExactSpelling=true)]
    static extern uint CM_Get_DevNode_Status(out uint status, out uint problem, uint node, uint flags);
    [StructLayout(LayoutKind.Sequential)]
    struct PropertyKey { public Guid Format; public uint Id; }
    [DllImport("cfgmgr32.dll", ExactSpelling=true)]
    static extern uint CM_Get_DevNode_PropertyW(uint node, ref PropertyKey key, out uint type,
        out long value, ref uint size, uint flags);
    [DllImport("cfgmgr32.dll", ExactSpelling=true, EntryPoint="CM_Get_DevNode_PropertyW")]
    static extern uint ReadProperty(uint node, ref PropertyKey key, out uint type,
        [Out] byte[] value, ref uint size, uint flags);
    [DllImport("advapi32.dll", SetLastError=true)]
    static extern bool OpenProcessToken(SafeProcessHandle process, uint access, out SafeAccessTokenHandle token);
    [DllImport("advapi32.dll", SetLastError=true)]
    static extern bool GetTokenInformation(SafeAccessTokenHandle token, int kind, IntPtr buffer, int size, out int length);
    [DllImport("kernel32.dll", SetLastError=true)]
    static extern bool GetNamedPipeClientProcessId(SafePipeHandle pipe, out uint pid);
    [DllImport("kernel32.dll", SetLastError=true)]
    static extern bool PeekNamedPipe(SafePipeHandle pipe, IntPtr buffer, uint bufferSize,
        IntPtr bytesRead, out uint bytesAvailable, IntPtr bytesLeft);

    // CM_LOCATE_DEVNODE_NORMAL only finds present nodes. A phantom keeps its registry values.
    public static bool Present(string id) {
        uint rc = CM_Locate_DevNodeW(out uint node, id, 0);
        if (rc == 0x0d) return false; // CR_NO_SUCH_DEVNODE
        if (rc != 0) throw new ApplicationException("Windows could not query the USB device node.");
        return true;
    }
    public static bool Started(string id) {
        return CM_Locate_DevNodeW(out uint n, id, 0) == 0 &&
            CM_Get_DevNode_Status(out uint flags, out uint problem, n, 0) == 0 && (flags & 8) != 0 && problem == 0;
    }
    public sealed class UsbLocation {
        public string Hub, Driver;
        public int Port;
    }
    public static UsbLocation Location(string id) {
        var parentId = new System.Text.StringBuilder(200); // MAX_DEVICE_ID_LEN
        if (CM_Locate_DevNodeW(out uint node, id, 0) != 0 || CM_Get_Parent(out uint parent, node, 0) != 0 ||
            CM_Get_Device_IDW(parent, parentId, (uint)parentId.Capacity, 0) != 0) return null;
        var key = new PropertyKey { Format = new Guid("a45c254e-df1c-4efd-8020-67d146a850e0"), Id = 30 }; // Address
        byte[] address = new byte[4];
        uint size = (uint)address.Length;
        if (ReadProperty(node, ref key, out uint type, address, ref size, 0) != 0 || type != 7 || size != 4) return null;
        key.Id = 11; // Driver (software key)
        byte[] driver = new byte[256];
        size = (uint)driver.Length;
        if (ReadProperty(node, ref key, out type, driver, ref size, 0) != 0 || type != 18 || size < 2 || size % 2 != 0) return null;
        return new UsbLocation { Hub = parentId.ToString(), Port = BitConverter.ToInt32(address, 0),
            Driver = System.Text.Encoding.Unicode.GetString(driver, 0, (int)size).TrimEnd('\0') };
    }
    public static long Arrival(string id) {
        var key = new PropertyKey { Format = new Guid("83da6326-97a6-4088-9453-a1923f573b29"), Id = 102 };
        uint size = 8;
        if (CM_Locate_DevNodeW(out uint node, id, 0) != 0) return 0;
        if (CM_Get_DevNode_PropertyW(node, ref key, out uint type, out long value, ref size, 0) != 0 ||
            type != 0x10 || size != 8) throw new ApplicationException("Windows could not read the USB device arrival time.");
        return value;
    }
    public static uint SetFilters(string id, uint property, byte[] data) {
        uint rc = CM_Locate_DevNodeW(out uint n, id, 1); // includes disconnected devices
        return rc == 0 ? CM_Set_DevNode_Registry_PropertyW(n, property, data, (uint)(data?.Length ?? 0), 0) : rc;
    }
    static string[] StringListProperty(string id, PropertyKey key, bool allowAbsent) {
        uint rc = CM_Locate_DevNodeW(out uint node, id, 0);
        if (rc == 0x0d) return null;
        if (rc != 0) throw new ApplicationException("Windows could not query the USB device node.");
        uint size = 0;
        rc = ReadProperty(node, ref key, out uint type, null, ref size, 0);
        if (allowAbsent && rc == 0x25) return Array.Empty<string>(); // CR_NO_SUCH_VALUE
        if (rc != 0x1a || size == 0 || size > 65536 || (size & 1) != 0)
            throw new ApplicationException("Could not read the USB device properties.");
        var bytes = new byte[size];
        if (ReadProperty(node, ref key, out type, bytes, ref size, 0) != 0 || type != 0x2012)
            throw new ApplicationException("Unexpected USB device property type.");
        return System.Text.Encoding.Unicode.GetString(bytes, 0, (int)size).Split(new char[]{'\0'}, StringSplitOptions.RemoveEmptyEntries);
    }
    public static string[] Filters(string id) {
        var key = new PropertyKey { Format = new Guid("a45c254e-df1c-4efd-8020-67d146a850e0"), Id = 19 };
        return StringListProperty(id, key, true);
    }
    public static string[] Stack(string id) {
        var key = new PropertyKey { Format = new Guid("540b947e-8b40-45bc-a8a2-6a0b894cbda2"), Id = 14 };
        return StringListProperty(id, key, false);
    }
    public static bool HasPipeInput(NamedPipeServerStream pipe) {
        if (!PeekNamedPipe(pipe.SafePipeHandle, IntPtr.Zero, 0, IntPtr.Zero, out uint available, IntPtr.Zero))
            throw new Win32Exception();
        return available != 0;
    }
    public static SecurityIdentifier LogonSid(Process owner) {
        if (!OpenProcessToken(owner.SafeHandle, 8, out var token)) throw new Win32Exception();
        using (token) {
            GetTokenInformation(token, 28, IntPtr.Zero, 0, out int size); // TokenLogonSid, TOKEN_GROUPS
            if (size <= 0) throw new Win32Exception();
            IntPtr data = Marshal.AllocHGlobal(size);
            try {
                if (!GetTokenInformation(token, 28, data, size, out size) || Marshal.ReadInt32(data) != 1)
                    throw new Win32Exception();
                return new SecurityIdentifier(Marshal.ReadIntPtr(data, IntPtr.Size));
            } finally { Marshal.FreeHGlobal(data); }
        }
    }
    [StructLayout(LayoutKind.Sequential)]
    struct DeviceInfoData {
        public uint Size;
        public Guid ClassGuid;
        public uint DevInst;
        public UIntPtr Reserved;
    }
    [StructLayout(LayoutKind.Sequential, Pack=1, CharSet=CharSet.Unicode)]
    struct DriverInfoData {
        public uint Size;
        public uint DriverType;
        public UIntPtr Reserved;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst=256)] public string Description;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst=256)] public string Manufacturer;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst=256)] public string Provider;
        public long DriverDate;
        public ulong DriverVersion;
    }
    [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)]
    struct InstallParameters {
        public uint Size, Flags, FlagsEx;
        public IntPtr Parent;
        public IntPtr MessageHandler, MessageContext, FileQueue, ClassInstallReserved;
        public uint Reserved;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst=260)] public string DriverPath;
    }
    [DllImport("setupapi.dll", SetLastError=true)]
    static extern IntPtr SetupDiCreateDeviceInfoList(IntPtr classGuid, IntPtr owner);
    [DllImport("setupapi.dll", SetLastError=true)]
    static extern bool SetupDiDestroyDeviceInfoList(IntPtr set);
    [DllImport("setupapi.dll", SetLastError=true, CharSet=CharSet.Unicode)]
    static extern bool SetupDiOpenDeviceInfoW(IntPtr set, string id, IntPtr parent, uint flags,
        ref DeviceInfoData device);
    [DllImport("setupapi.dll", SetLastError=true, CharSet=CharSet.Unicode)]
    static extern bool SetupDiGetDeviceInstallParamsW(IntPtr set, ref DeviceInfoData device,
        ref InstallParameters parameters);
    [DllImport("setupapi.dll", SetLastError=true, CharSet=CharSet.Unicode)]
    static extern bool SetupDiSetDeviceInstallParamsW(IntPtr set, ref DeviceInfoData device,
        ref InstallParameters parameters);
    [DllImport("setupapi.dll", SetLastError=true)]
    static extern bool SetupDiBuildDriverInfoList(IntPtr set, ref DeviceInfoData device, uint type);
    [DllImport("setupapi.dll", SetLastError=true, CharSet=CharSet.Unicode)]
    static extern bool SetupDiEnumDriverInfoW(IntPtr set, ref DeviceInfoData device, uint type,
        uint index, ref DriverInfoData driver);
    [DllImport("newdev.dll", SetLastError=true)]
    static extern bool DiInstallDevice(IntPtr parent, IntPtr set, ref DeviceInfoData device,
        ref DriverInfoData driver, uint flags, out bool reboot);

    // DI_ENUMSINGLEINF limits setup to the selected INF. DiInstallDevice then
    // binds that package to one PnP instance instead of every matching device.
    public static string InstallDriver(string id, string inf) {
        IntPtr set = SetupDiCreateDeviceInfoList(IntPtr.Zero, IntPtr.Zero);
        if (set == new IntPtr(-1)) throw new Win32Exception();
        try {
            var device = new DeviceInfoData { Size = (uint)Marshal.SizeOf<DeviceInfoData>() };
            if (!SetupDiOpenDeviceInfoW(set, id, IntPtr.Zero, 0, ref device))
                throw new Win32Exception();
            var parameters = new InstallParameters { Size = (uint)Marshal.SizeOf<InstallParameters>() };
            if (!SetupDiGetDeviceInstallParamsW(set, ref device, ref parameters))
                throw new Win32Exception();
            parameters.Flags |= 0x00010000;
            parameters.DriverPath = inf;
            if (!SetupDiSetDeviceInstallParamsW(set, ref device, ref parameters))
                throw new Win32Exception();
            const uint compatible = 2; // SPDIT_COMPATDRIVER
            if (!SetupDiBuildDriverInfoList(set, ref device, compatible))
                throw new Win32Exception();
            var driver = new DriverInfoData { Size = (uint)Marshal.SizeOf<DriverInfoData>() };
            if (!SetupDiEnumDriverInfoW(set, ref device, compatible, 0, ref driver))
                throw new ApplicationException("The staged driver does not match the selected device.");
            if (!DiInstallDevice(IntPtr.Zero, set, ref device, ref driver, 0, out bool reboot))
                throw new Win32Exception();
            if (reboot) throw new ApplicationException("Windows requires a restart to switch this driver.");
            return driver.Description;
        } finally {
            SetupDiDestroyDeviceInfoList(set);
        }
    }
    public static bool IsClient(NamedPipeServerStream pipe, int expected) {
        return GetNamedPipeClientProcessId(pipe.SafePipeHandle, out uint pid) && pid == expected;
    }
    public static NamedPipeServerStream CreateAsOwner(Process owner, Func<NamedPipeServerStream> create) {
        if (!OpenProcessToken(owner.SafeHandle, 10, out var token)) throw new Win32Exception(); // QUERY | DUPLICATE
        using (token) return WindowsIdentity.RunImpersonated(token, create);
    }
}
'@
}

function Open-SessionPipe($Owner, [string]$Token) {
    if ($Owner.SessionId -ne [Diagnostics.Process]::GetCurrentProcess().SessionId -or $Owner.HasExited) {
        Refuse 'The requesting process left this Windows session.'
    }
    $logon = [ReimsUsb]::LogonSid($Owner).Value
    $security = [IO.Pipes.PipeSecurity]::new()
    # The client requests GENERIC_READ | GENERIC_WRITE. The logon SID identifies its session,
    # and both endpoints verify the other's process ID. Create at the caller's integrity level.
    $security.SetSecurityDescriptorSddlForm("D:P(D;;GA;;;NU)(A;;GA;;;BA)(A;;GA;;;SY)(A;;GRGW;;;$logon)")
    $options = [IO.Pipes.PipeOptions]::Asynchronous
    if ('FirstPipeInstance' -in [IO.Pipes.PipeOptions].GetEnumNames()) { $options = $options -bor [IO.Pipes.PipeOptions]::FirstPipeInstance }
    [ReimsUsb]::CreateAsOwner($Owner, {
        [IO.Pipes.NamedPipeServerStreamAcl]::Create("reims-usb-$Token", 'InOut', 1, 'Byte', $options, 256, 4096, $security)
    })
}

function Send-Status($Pipe, [string]$State, $Fields = @{}) {
    $Fields.state = $State
    $line = (ConvertTo-Json -InputObject $Fields -Compress) + [char]10
    $data = [Text.Encoding]::UTF8.GetBytes($line)
    $Pipe.Write($data, 0, $data.Length)
}

function Read-DeviceSelection($Pipe, $Owner, [int]$TimeoutSeconds = 45) {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $line = [Collections.Generic.List[byte]]::new()
    $buffer = [byte[]]::new(1)
    while ($line.Count -le 256) {
        if ($Owner.HasExited -or $clock.Elapsed.TotalSeconds -ge $TimeoutSeconds) {
            Refuse 'The USB helper did not select a device in time.'
        }
        $read = $Pipe.ReadAsync($buffer, 0, 1)
        while (-not $read.Wait(250)) {
            if ($Owner.HasExited -or $clock.Elapsed.TotalSeconds -ge $TimeoutSeconds) {
                Refuse 'The USB helper did not select a device in time.'
            }
        }
        if ($read.Result -ne 1) { Refuse 'The USB helper disconnected before selecting a device.' }
        if ($buffer[0] -eq 10) {
            $id = [Text.Encoding]::ASCII.GetString($line.ToArray())
            if ($id -notmatch $script:idPattern) { Refuse 'Select a physical USB device.' }
            return $id
        }
        if ($buffer[0] -lt 32 -or $buffer[0] -gt 126) { Refuse 'Invalid USB device selection.' }
        $line.Add($buffer[0])
    }
    Refuse 'The USB device selection is too long.'
}

function Wait-Signal($Pipe, $Owner, [char]$Expected, [string]$DeviceId = '', [long]$Arrival = 0, [int]$ActiveTimeoutSeconds = $script:activeTimeoutSeconds) {
    $buffer = [byte[]]::new(1)
    $read = $Pipe.ReadAsync($buffer, 0, 1)
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $lastPresent = $clock.Elapsed
    $switched = $false
    while (-not $read.Wait(250)) {
        if ($Owner.HasExited) { return 'R' }
        if ($DeviceId) {
            if ($ActiveTimeoutSeconds -ge 0 -and $clock.Elapsed.TotalSeconds -ge $ActiveTimeoutSeconds) { return 'R' }
            # Apple's requested mode switch re-enumerates once. Monitor subsequent arrivals,
            # including a rapid unplug/replug between two polls.
            $now = [ReimsUsb]::Arrival($DeviceId)
            if ($now -ne 0) {
                if ($arrival -ne $now) {
                    if ($switched -or $clock.Elapsed.TotalSeconds -gt 60) { return 'R' }
                    $switched = $true
                    $arrival = $now
                }
                $lastPresent = $clock.Elapsed
            } elseif (($clock.Elapsed - $lastPresent).TotalSeconds -ge 30) { return 'R' }
        } elseif ($clock.Elapsed.TotalSeconds -ge 60) { Refuse 'The USB helper timed out during preparation.' }
    }
    if ($read.Result -eq 0 -or $Owner.HasExited -or $buffer[0] -eq [byte][char]'R') { return 'R' }
    if ($buffer[0] -ne [byte]$Expected) { Refuse 'Unexpected USB helper request.' }
    return [char]$buffer[0]
}

function Read-KeyValue($Key, [string]$Name) {
    if ($Key.GetValueNames() -notcontains $Name) { return @{ Kind = 'Absent'; Value = $null } }
    return @{
        Kind = $Key.GetValueKind($Name).ToString()
        Value = $Key.GetValue($Name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
    }
}

function Test-SameValue($A, $B) {
    if ($A.Kind -cne $B.Kind) { return $false }
    if ($A.Kind -ceq 'Absent') { return $true }
    $left = @($A.Value)
    $right = @($B.Value)
    if ($left.Count -ne $right.Count) { return $false }
    for ($i = 0; $i -lt $left.Count; $i++) {
        if (-not [string]::Equals([string]$left[$i], [string]$right[$i], [StringComparison]::Ordinal)) { return $false }
    }
    return $true
}

function Read-DeviceValue($Journal, $Name) {
    $key = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey("$script:control\Enum\$($Journal.Id)")
    if (-not $key) { Refuse 'The original device registry key is missing. Reconnect the same USB device and retry.' }
    try { Read-KeyValue $key $Name } finally { $key.Dispose() }
}

function Write-KeyValue($Key, $Name, $Setting) {
    if ($Setting.Kind -eq 'Absent') { $Key.DeleteValue($Name, $false); return }
    if ($Setting.Kind -ne 'MultiString') { Refuse 'Invalid USB upper filter type.' }
    $Key.SetValue($Name, [string[]]$Setting.Value, [Microsoft.Win32.RegistryValueKind]::MultiString)
}

function Write-DeviceValue($Journal, $Name, $Setting) {
    if ($Name -cne 'UpperFilters') { Refuse 'The probe may change only the selected USB device upper filters.' }
    [byte[]]$data = $null
    if ($Setting.Kind -ne 'Absent') {
        $data = [Text.Encoding]::Unicode.GetBytes(($Setting.Value -join [char]0) + [char]0 + [char]0)
    }
    $rc = [ReimsUsb]::SetFilters($Journal.Id, 0x12, $data)
    $alreadyAbsent = $rc -eq 0x25 -and $Setting.Kind -eq 'Absent'
    if ($rc -ne 0 -and -not $alreadyAbsent -and [ReimsUsb]::Present($Journal.Id)) { Refuse "Windows rejected the USB upper filter change ($rc)." }
    # Some stacks retain the raw value after Configuration Manager removes a PnP property.
    # Read it back. Open for writing only if an explicit raw restore is still necessary.
    if (-not (Test-SameValue (Read-DeviceValue $Journal $Name) $Setting)) {
        $key = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey("$script:control\Enum\$($Journal.Id)", $true)
        try { Write-KeyValue $key $Name $Setting; $key.Flush() } finally { if ($key) { $key.Dispose() } }
    }
    if (-not (Test-SameValue (Read-DeviceValue $Journal $Name) $Setting)) { Refuse "Windows did not retain the USB device $Name value." }
}

function Get-SettingsPlan($Journal) {
    $upper = @($Journal.Original.UpperFilters.Value | Where-Object { $null -ne $_ }) + 'libusb0'
    return [ordered]@{ UpperFilters = @{ Kind = 'MultiString'; Value = $upper } }
}

function Set-ProbeFilter($Journal) {
    $actual = Read-DeviceValue $Journal 'UpperFilters'
    if (-not (Test-SameValue $actual $Journal.Original.UpperFilters)) { Refuse 'The USB device upper filters changed outside this session.' }
    $target = Get-SettingsPlan $Journal
    Write-DeviceValue $Journal 'UpperFilters' $target.UpperFilters
}

function Test-ParentHardwareId([string]$Id, [string]$HardwareId) {
    if ($Id -notmatch $script:idPattern -or $HardwareId -notmatch $script:hardwarePattern) { return $false }
    $parent = $Id.Substring(0, $Id.LastIndexOf('\'))
    return $HardwareId.StartsWith("$parent&REV_", [StringComparison]::OrdinalIgnoreCase)
}

function Test-DeviceDriver($Service, $Driver, $CompatibleIds) {
    if ($Driver -match $script:bluetoothDriverPattern) {
        return $Service -eq 'BTHUSB' -and $CompatibleIds -contains 'USB\Class_E0&SubClass_01&Prot_01'
    }
    return $Service -eq 'usbccgp' -and $Driver -match $script:driverPattern
}

function Read-DeviceIdentity([string]$Id) {
    if ($Id -notmatch $script:idPattern) { return }
    $key = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey("$script:control\Enum\$Id")
    if (-not $key) { return }
    try {
        $driver = $key.GetValue('Driver')
        if (-not (Test-DeviceDriver $key.GetValue('Service') $driver $key.GetValue('CompatibleIDs'))) { return }
        $hardwareIds = @($key.GetValue('HardwareID') | Where-Object { Test-ParentHardwareId $Id $_ } | Sort-Object -Unique)
        if ($hardwareIds.Count -ne 1) { return }
        return @{ HardwareId = $hardwareIds[0].ToUpperInvariant(); Driver = $driver }
    } finally { $key.Dispose() }
}

function Get-JournalHardwareId($Journal) {
    if ($Journal.Version -eq 1) {
        if ($Journal.Driver -match $script:legacyDriverPattern -and (Test-ParentHardwareId $Journal.Id $script:legacyHardwareId)) {
            return $script:legacyHardwareId
        }
    } elseif ($Journal.Version -in 2, 3 -and (Test-ParentHardwareId $Journal.Id $Journal.HardwareId)) {
        return $Journal.HardwareId
    }
}

function Assert-DeviceIdentity($Journal) {
    $expected = Get-JournalHardwareId $Journal
    $identity = Read-DeviceIdentity $Journal.Id
    if (-not $expected -or -not $identity -or $identity.HardwareId -ne $expected -or $identity.Driver -ne $Journal.Driver) {
        Refuse 'The USB device or its Windows driver no longer matches the saved device.'
    }
}

function Read-UsbLocation([string]$Id) { [ReimsUsb]::Location($Id) }

function Get-UsbCandidate($Device) {
    $id = $Device.InstanceId
    if ($Device.Status -ne 'OK') { return }
    $identity = Read-DeviceIdentity $id
    if (-not $identity) { return }
    $location = Read-UsbLocation $id
    $hub = $location.Hub
    $port = $location.Port
    $driver = $location.Driver
    if (-not $hub -or $port -lt 1 -or $port -gt 255 -or $driver -ne $identity.Driver) { return }
    $name = if ($Device.FriendlyName) { $Device.FriendlyName } else { 'USB composite device' }
    return @{ Id = $id; Name = $name; Hub = $hub; Port = [int]$port; Driver = $driver
        HardwareId = $identity.HardwareId; Inf = (Get-DriverInfPath $id) }
}

function Get-UsbDeviceList {
    Initialize-Native
    $devices = @(foreach ($device in (Get-PnpDevice -PresentOnly)) {
        try { $candidate = Get-UsbCandidate $device } catch { continue }
        if ($candidate) {
            [ordered]@{ id = $candidate.Id; name = $candidate.Name; hardware_id = $candidate.HardwareId; hub_instance = $candidate.Hub; hub_port = $candidate.Port; bluetooth = ($candidate.Driver -match $script:bluetoothDriverPattern) }
        }
    })
    ConvertTo-Json -InputObject $devices -Compress
}

function Get-SelectedDevice([string]$Id) {
    if ($Id -notmatch $script:idPattern) { Refuse 'Select a physical USB device.' }
    $parents = @(Get-PnpDevice -PresentOnly -InstanceId $Id -ErrorAction SilentlyContinue | Where-Object InstanceId -EQ $Id)
    if ($parents.Count -ne 1 -or -not ($selected = Get-UsbCandidate $parents[0])) {
        Refuse 'The selected USB composite device or USB Bluetooth radio is unavailable.'
    }
    $shared = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('SOFTWARE\usbipd-win\Devices')
    if ($shared) {
        try {
            foreach ($name in $shared.GetSubKeyNames()) {
                $device = $shared.OpenSubKey($name)
                if (-not $device) { continue }
                try {
                    if ($device.GetValue('InstanceId') -eq $selected.Id) { Refuse 'Unshare this device in usbipd-win before using it here.' }
                } finally { $device.Dispose() }
            }
        } finally { $shared.Dispose() }
    }
    return $selected
}

# Check class filters and *all* registered device instances, including unplugged devices.
# Do not start if any other device or class could own the temporary libusb0 service.
function Assert-NoOtherReference($Key, [int]$Depth, $Journal, [string]$Path = '') {
    if ($Depth -eq 0) {
        if ($Path -eq $Journal.Id) { return }
        foreach ($name in 'Service', 'UpperFilters', 'LowerFilters') {
            if ($Key.GetValue($name) -contains 'libusb0') { Refuse 'Another Windows device or class uses libusb0.' }
        }
        return
    }
    foreach ($name in $Key.GetSubKeyNames()) {
        $child = $Key.OpenSubKey($name)
        if (-not $child) { continue }
        $next = if ($Path) { "$Path\$name" } else { $name }
        try { Assert-NoOtherReference $child ($Depth - 1) $Journal $next } finally { $child.Dispose() }
    }
}

function Assert-ExclusiveUse($Journal) {
    foreach ($entry in @(@('Enum', 3), @('Control\Class', 1))) {
        $root = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey("$script:control\$($entry[0])")
        try { Assert-NoOtherReference $root $entry[1] $Journal } finally { $root.Dispose() }
    }
}

function Invoke-SystemTool([string]$Name, [string[]]$Arguments, [int[]]$Allowed = @(0)) {
    $info = [Diagnostics.ProcessStartInfo]::new()
    $info.FileName = [IO.Path]::Combine([Environment]::SystemDirectory, $Name)
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    foreach ($argument in $Arguments) { $info.ArgumentList.Add($argument) }
    $process = [Diagnostics.Process]::Start($info)
    try {
        # Native diagnostics can contain serial numbers. Only the tool and exit code reach the client.
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(20000)) { $process.Kill(); Refuse "$Name timed out." }
        if ($process.ExitCode -notin $Allowed) { Refuse "$Name failed with Windows error $($process.ExitCode)." }
    } finally { $process.Dispose() }
}

function Get-DeviceArrival($Journal) { [ReimsUsb]::Arrival($Journal.Id) }
function Test-DevicePresent($Journal) { [ReimsUsb]::Present($Journal.Id) }
function Test-DeviceStarted($Journal) { [ReimsUsb]::Started($Journal.Id) }
function Get-EffectiveStack($Journal) { [ReimsUsb]::Stack($Journal.Id) }

function Assert-SameDevice($Expected, $Current) {
    if ($Current.Id -ne $Expected.Id -or $Current.HardwareId -ne $Expected.HardwareId -or $Current.Driver -ne $Expected.Driver -or
        $Current.Hub -ne $Expected.Hub -or $Current.Port -ne $Expected.Port) {
        Refuse 'Reconnect the same device to its original USB port.'
    }
}

function Read-DeviceHardwareId([string]$Id) {
    if ($Id -notmatch $script:idPattern) { return }
    $key = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey("$script:control\Enum\$Id")
    if (-not $key) { return }
    try {
        $ids = @($key.GetValue('HardwareID') | Where-Object { Test-ParentHardwareId $Id $_ } | Sort-Object -Unique)
        if ($ids.Count -eq 1) { return $ids[0].ToUpperInvariant() }
    } finally { $key.Dispose() }
}

function Get-RadioDriverState($Journal) {
    $device = @(Get-PnpDevice -PresentOnly -InstanceId $Journal.Id -ErrorAction SilentlyContinue |
        Where-Object InstanceId -EQ $Journal.Id)
    if ($device.Count -ne 1) { return }
    $location = Read-UsbLocation $Journal.Id
    if (-not $location -or $location.Hub -ne $Journal.Hub -or $location.Port -ne $Journal.Port) { return }
    if ((Read-DeviceHardwareId $Journal.Id) -ne $Journal.HardwareId) { return }
    return @{
        Status = $device[0].Status
        Service = $device[0].Service
        Inf = Get-DriverInfPath $Journal.Id
        HardwareId = $Journal.HardwareId
        Hub = $location.Hub
        Port = [int]$location.Port
    }
}

function Assert-RadioDriverBound($Journal) {
    $state = Get-RadioDriverState $Journal
    if (-not $state -or $state.Status -ne 'OK' -or $state.Service -ne 'libusb0' -or
        -not $Journal.Package -or $state.Inf -ne $Journal.Package) {
        Refuse 'Windows did not bind the selected Bluetooth radio to the expected driver package.'
    }
}

function Wait-ForRadioDriverBound($Journal, [int]$TimeoutSeconds = 30) {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while ($clock.Elapsed.TotalSeconds -lt $TimeoutSeconds) {
        $state = Get-RadioDriverState $Journal
        if ($state -and $state.Status -eq 'OK' -and $state.Service -eq 'libusb0' -and
            $state.Inf -eq $Journal.Package) {
            return
        }
        Start-Sleep -Milliseconds 250
    }
    Refuse 'Windows did not bind the selected Bluetooth radio to the expected driver package.'
}

function Wait-ForReplug($Pipe, $Owner, $Journal, [long]$Before, [int]$TimeoutSeconds = $script:replugTimeoutSeconds) {
    if ($Before -eq 0) { Refuse 'The selected USB device disconnected before filter preparation.' }
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $left = $false
    while ($clock.Elapsed.TotalSeconds -lt $TimeoutSeconds) {
        if ($Owner.HasExited) { return $false }
        if ([ReimsUsb]::HasPipeInput($Pipe)) {
            if ($Pipe.ReadByte() -eq [byte][char]'R') { return $false }
            Refuse 'Unexpected USB helper request while waiting for the USB device to be replugged.'
        }
        $arrival = Get-DeviceArrival $Journal
        if ($arrival -eq 0) {
            $left = $true
        } elseif ($left -and $arrival -ne $Before -and (Test-DeviceStarted $Journal)) {
            Assert-SameDevice $Journal (Get-SelectedDevice $Journal.Id)
            Assert-FilterStack $Journal (Get-SettingsPlan $Journal)
            $stack = @(Get-EffectiveStack $Journal)
            if ($stack -notcontains '\Driver\libusb0' -or $stack -notcontains '\Driver\usbccgp') {
                Refuse 'Windows did not attach the temporary filter to the replugged USB device.'
            }
            return $true
        }
        Start-Sleep -Milliseconds 250
    }
    Refuse 'Timed out waiting for the USB device to be unplugged and reconnected to its original USB port.'
}

function Wait-ForFilterRelease($Journal, [scriptblock]$NotifyUnplug, [int]$TimeoutSeconds = $script:unplugTimeoutSeconds) {
    if (-not (Test-DevicePresent $Journal)) { return }
    try { $stack = @(Get-EffectiveStack $Journal) } catch { $stack = @() }
    if ($stack -contains '\Driver\usbccgp' -and $stack -notcontains '\Driver\libusb0') { return }

    if ($NotifyUnplug) { & $NotifyUnplug }
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while (Test-DevicePresent $Journal) {
        if ($clock.Elapsed.TotalSeconds -ge $TimeoutSeconds) { Refuse 'Timed out waiting for the USB device to be unplugged. The driver recovery record was kept.' }
        Start-Sleep -Milliseconds 250
    }
}

function Assert-FilterStack($Journal, $Expected, [switch]$AllowAbsent) {
    $actual = [ReimsUsb]::Filters($Journal.Id)
    if ($null -eq $actual) {
        if ($AllowAbsent -and -not [ReimsUsb]::Present($Journal.Id)) { return }
        Refuse 'The selected USB device disconnected during its Windows driver change.'
    }
    $wanted = [string[]]@($Expected.UpperFilters.Value | Where-Object { $null -ne $_ })
    if (-not (Test-SameValue @{ Kind = 'MultiString'; Value = $actual } @{ Kind = 'MultiString'; Value = $wanted })) {
        Refuse 'The active Windows upper filters differ from the requested USB device filters.'
    }
}

function Read-FilterService {
    $key = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey("$script:control\Services\libusb0")
    if (-not $key) { return }
    try { return @{ ImagePath = $key.GetValue('ImagePath'); Type = $key.GetValue('Type'); Start = $key.GetValue('Start') } }
    finally { $key.Dispose() }
}

function Get-ImagePath($Journal) {
    if ($Journal.Cookie -cnotmatch '\A[a-f0-9]{32}\z') { Refuse 'Invalid saved session identifier.' }
    return "System32\drivers\reims-ipad-m3-attach-$($Journal.Cookie).sys"
}

function Get-ImageFile($Journal) {
    return [IO.Path]::Combine([Environment]::GetFolderPath('Windows'), (Get-ImagePath $Journal))
}

function Read-DriverBytes([string]$Directory) {
    if ($Directory -notmatch '\A[A-Za-z]:[\\/]' -or $Directory.Substring(2).Contains(':')) { Refuse 'Use a local driver directory.' }
    $path = [IO.Path]::GetFullPath([IO.Path]::Combine($Directory, 'libusb0.sys'))
    $drive = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($path))
    if ($drive.DriveType -notin 'Fixed', 'Removable') { Refuse 'Use an extracted driver on a local disk.' }
    for ($part = $path; $part; $part = [IO.Path]::GetDirectoryName($part)) {
        if (([IO.File]::GetAttributes($part) -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            Refuse 'Extract the driver into a directory without symbolic links or junctions.'
        }
    }
    $file = [IO.File]::OpenRead($path)
    try {
        if ($file.Length -ne 99224) { Refuse 'Expected the amd64 libusb-win32 1.4.0.2 driver.' }
        $reader = [IO.BinaryReader]::new($file)
        try { $bytes = $reader.ReadBytes([int]$file.Length) } finally { $reader.Dispose() }
    } finally { $file.Dispose() }
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $hash = [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '') } finally { $sha.Dispose() }
    if ($hash -cne $script:driverSha256) { Refuse 'The supplied driver differs from the released amd64 libusb-win32 1.4.0.2 file.' }
    return ,$bytes
}

function Read-WdiSimple([string]$Path) {
    if (-not $Path -or $Path -notmatch '\A[A-Za-z]:[\\/]' -or $Path.Substring(2).Contains(':')) {
        Refuse 'The Bluetooth driver helper is missing.'
    }
    $path = [IO.Path]::GetFullPath($Path)
    $drive = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($path))
    if ($drive.DriveType -notin 'Fixed', 'Removable') { Refuse 'Use the pinned driver helper from a local disk.' }
    for ($part = $path; $part; $part = [IO.Path]::GetDirectoryName($part)) {
        if (([IO.File]::GetAttributes($part) -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            Refuse 'The Bluetooth driver helper is reached through a symbolic link or junction.'
        }
    }
    $file = [IO.File]::OpenRead($path)
    try {
        if ($file.Length -ne 1116160) { Refuse 'The Bluetooth driver helper has an unexpected size.' }
        $reader = [IO.BinaryReader]::new($file)
        try { $bytes = $reader.ReadBytes([int]$file.Length) } finally { $reader.Dispose() }
    } finally { $file.Dispose() }
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $hash = [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '') } finally { $sha.Dispose() }
    if ($hash -cne $script:wdiSha256) { Refuse 'The Bluetooth driver helper differs from the pinned libwdi build.' }
    return $path
}

function Get-RadioIds([string]$HardwareId) {
    if ($HardwareId -notmatch '\AUSB\\VID_([0-9a-f]{4})&PID_([0-9a-f]{4})&REV_[0-9a-f]{4}\z') {
        Refuse 'The Bluetooth radio hardware identifier is invalid.'
    }
    return @{ Vendor = $Matches[1]; Product = $Matches[2] }
}

function Get-PublishedPackages {
    $names = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($line in @(& pnputil.exe /enum-drivers)) {
        foreach ($match in [regex]::Matches($line, '\boem\d+\.inf\b', 'IgnoreCase')) {
            [void]$names.Add($match.Value.ToLowerInvariant())
        }
    }
    return @($names)
}

function Test-PackageText([string]$Text, $Ids) {
    $device = [regex]::Escape("VID_$($Ids.Vendor)&PID_$($Ids.Product)")
    return $Text -match ('(?im)^\s*DeviceID\s*=\s*"' + $device + '"\s*$') -and
        $Text -match '(?im)^\s*CatalogFile\s*=\s*reims-usb\.cat\s*$'
}

function Test-OwnedPackage([string]$Name, $Ids) {
    if ($Name -notmatch '\Aoem\d+\.inf\z') { return $false }
    $path = [IO.Path]::Combine([Environment]::GetFolderPath('Windows'), 'INF', $Name)
    if (-not [IO.File]::Exists($path)) { return $false }
    return Test-PackageText ([IO.File]::ReadAllText($path)) $Ids
}

function Get-OwnedPackages($Journal) {
    $ids = Get-RadioIds $Journal.HardwareId
    $before = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($name in @($Journal.PackagesBefore)) { [void]$before.Add($name) }
    return @(Get-PublishedPackages | Where-Object { -not $before.Contains($_) -and (Test-OwnedPackage $_ $ids) } | Sort-Object)
}

function Get-DriverInfPath([string]$Id) {
    $property = Get-PnpDeviceProperty -InstanceId $Id -KeyName 'DEVPKEY_Device_DriverInfPath' -ErrorAction Stop
    if ($property.Data -notmatch '\Aoem\d+\.inf\z') { return }
    return $property.Data.ToLowerInvariant()
}

function Get-CertificateStores {
    return @('Cert:\LocalMachine\Root', 'Cert:\LocalMachine\TrustedPublisher',
        'Cert:\CurrentUser\Root', 'Cert:\CurrentUser\TrustedPublisher')
}

function Get-CertificateThumbprints {
    $items = foreach ($store in Get-CertificateStores) {
        Get-ChildItem -LiteralPath $store -ErrorAction Stop
    }
    return @($items.Thumbprint | Sort-Object -Unique)
}

function Get-LibwdiCertificatesBySubject($Journal) {
    $ids = Get-RadioIds $Journal.HardwareId
    $subject = "CN=USB\VID_$($ids.Vendor)&PID_$($ids.Product) (libwdi autogenerated)"
    $thumbprints = foreach ($store in Get-CertificateStores) {
        foreach ($certificate in Get-ChildItem -LiteralPath $store -ErrorAction Stop |
            Where-Object { $_.Subject -eq $subject }) {
            $certificate.Thumbprint
        }
    }
    return @($thumbprints | Sort-Object -Unique)
}

function Get-LibwdiCertificates($Journal) {
    $before = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($thumbprint in @($Journal.CertificatesBefore)) { [void]$before.Add($thumbprint) }
    return @(Get-LibwdiCertificatesBySubject $Journal | Where-Object { -not $before.Contains($_) })
}

function Get-PackageDirectory($Journal) {
    if ($Journal.Cookie -cnotmatch '\A[a-f0-9]{32}\z') { Refuse 'Invalid saved session identifier.' }
    $base = [Environment]::GetFolderPath('CommonApplicationData')
    $root = [IO.Path]::Combine($base, 'Reims', 'WindowsUsb')
    $path = [IO.Path]::Combine($root, $Journal.Cookie)
    foreach ($part in @([IO.Path]::Combine($base, 'Reims'), $root, $path)) {
        if ([IO.Directory]::Exists($part) -and
            (([IO.File]::GetAttributes($part) -band [IO.FileAttributes]::ReparsePoint) -ne 0)) {
            Refuse 'The temporary Bluetooth driver directory is a reparse point.'
        }
    }
    return $path
}

function Remove-PackageDirectory($Journal) {
    $path = Get-PackageDirectory $Journal
    if ([IO.Directory]::Exists($path)) { [IO.Directory]::Delete($path, $true) }
}

function Remove-LibwdiCertificates($Journal) {
    $thumbprints = @(@($Journal.Certificates) + @(Get-LibwdiCertificates $Journal) |
        Where-Object { $_ -match '\A[0-9A-F]{40}\z' } |
        Sort-Object -Unique)
    if (-not $thumbprints.Count) { return }
    foreach ($store in Get-CertificateStores) {
        foreach ($certificate in @(Get-ChildItem -LiteralPath $store -ErrorAction SilentlyContinue |
            Where-Object { $_.Thumbprint -in $thumbprints })) {
            Remove-Item -LiteralPath $certificate.PSPath -Force
        }
    }
}

function Invoke-LibwdiExtract($Journal, [string]$WdiSimple) {
    $ids = Get-RadioIds $Journal.HardwareId
    $directory = Get-PackageDirectory $Journal
    if ([IO.Directory]::Exists($directory)) { Refuse 'The temporary Bluetooth driver directory already exists.' }
    $args = @(
        '--name', "USB $($ids.Vendor):$($ids.Product)",
        '--manufacturer', 'Reims',
        '--vid', "0x$($ids.Vendor)",
        '--pid', "0x$($ids.Product)",
        '--type', '1',
        '--dest', $directory,
        '--inf', 'reims-usb.inf',
        '--silent',
        '--timeout', '120000',
        '--extract'
    )
    $info = [Diagnostics.ProcessStartInfo]::new()
    $info.FileName = $WdiSimple
    $info.WorkingDirectory = [Environment]::SystemDirectory
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    foreach ($arg in $args) { $info.ArgumentList.Add($arg) }
    $process = [Diagnostics.Process]::Start($info)
    try {
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(120000)) { $process.Kill(); Refuse 'The Bluetooth driver helper timed out.' }
        if ($process.ExitCode -ne 0) { Refuse "The Bluetooth driver helper failed with code $($process.ExitCode)." }
    } finally { $process.Dispose() }
    foreach ($name in 'reims-usb.inf', 'reims-usb.cat') {
        if (-not [IO.File]::Exists([IO.Path]::Combine($directory, $name))) {
            Refuse 'The Bluetooth driver helper did not create its signed package.'
        }
    }
    $Journal.Certificates = @(Get-LibwdiCertificates $Journal)
    if (-not $Journal.Certificates.Count) { Refuse 'The Bluetooth driver helper did not publish its signing certificate.' }
    $signature = Get-AuthenticodeSignature -LiteralPath ([IO.Path]::Combine($directory, 'reims-usb.cat'))
    if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Thumbprint -notin $Journal.Certificates) {
        Refuse 'The Bluetooth driver helper did not create a trusted signed package.'
    }
    Save-Journal $Journal
}

function Install-LibwdiPackage($Journal) {
    $directory = Get-PackageDirectory $Journal
    $inf = [IO.Path]::Combine($directory, 'reims-usb.inf')
    if (-not [IO.File]::Exists($inf)) { Refuse 'The prepared Bluetooth driver package is missing.' }
    Invoke-SystemTool 'pnputil.exe' @('/add-driver', $inf) @(0, 3010)
    $owned = @(Get-OwnedPackages $Journal)
    if ($owned.Count -ne 1) { Refuse 'Windows did not add exactly one matching Bluetooth driver package.' }
    $Journal.Package = $owned[0]
    Save-Journal $Journal
    $systemInf = [IO.Path]::Combine([Environment]::GetFolderPath('Windows'), 'INF', $Journal.Package)
    $description = [ReimsUsb]::InstallDriver($Journal.Id, $systemInf)
    if ([string]::IsNullOrWhiteSpace($description)) { Refuse 'Windows did not report the installed Bluetooth driver.' }
}

function Install-Filter($Journal, [byte[]]$Bytes) {
    $image = Get-ImageFile $Journal
    # CreateNew inside the protected drivers directory. The pinned bytes we verified are the bytes we write.
    $file = [IO.File]::Open($image, 'CreateNew', 'Write', 'None')
    try { $file.Write($Bytes, 0, $Bytes.Length); $file.Flush($true) } finally { $file.Dispose() }
    if ((Get-AuthenticodeSignature -LiteralPath $image).Status -ne 'Valid') { Refuse 'Windows could not validate the libusb-win32 driver signature.' }
    Invoke-SystemTool 'sc.exe' @('create', 'libusb0', 'type=', 'kernel', 'start=', 'demand', 'binPath=', (Get-ImagePath $Journal))
}

function Remove-FilterService {
    # 1062 is already stopped, 1072 is marked for deletion, and 1060 is already gone.
    Invoke-SystemTool 'sc.exe' @('stop', 'libusb0') @(0, 1062, 1072, 1060)
    Invoke-SystemTool 'sc.exe' @('delete', 'libusb0') @(0, 1072, 1060)
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while (Read-FilterService) {
        if ($clock.Elapsed.TotalSeconds -ge 10) { Refuse 'Windows is still unloading libusb0. Retry recovery after it unloads.' }
        Start-Sleep -Milliseconds 250
    }
}

function Remove-SessionImage($Journal) {
    # Only the random, journal-owned image can be removed, including a partial copy after a crash.
    [IO.File]::Delete((Get-ImageFile $Journal))
}

function Remove-OwnedDriver($Journal) {
    $service = Read-FilterService
    if ($service) {
        if ($service.ImagePath -ne (Get-ImagePath $Journal) -or $service.Type -ne 1 -or $service.Start -ne 3) {
            Refuse 'The libusb0 service belongs to another installation. Its configuration was preserved.'
        }
        Assert-ExclusiveUse $Journal
        Remove-FilterService
    }
    Remove-SessionImage $Journal
}

function Open-JournalKey([switch]$Create) {
    $root = [Microsoft.Win32.Registry]::LocalMachine
    if ($Create) {
        $acl = [Security.AccessControl.RegistrySecurity]::new()
        $acl.SetSecurityDescriptorSddlForm('O:BAG:BAD:P(A;;KA;;;BA)(A;;KA;;;SY)')
        $key = $root.CreateSubKey($script:journalName, [Microsoft.Win32.RegistryKeyPermissionCheck]::ReadWriteSubTree, $acl)
    } else { $key = $root.OpenSubKey($script:journalName, $true) }
    if (-not $key) { return }
    $acl = $key.GetAccessControl()
    $trusted = @('S-1-5-32-544', 'S-1-5-18')
    $rules = @($acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]))
    if (-not $acl.AreAccessRulesProtected -or $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value -notin $trusted -or
        @($rules | Where-Object { $_.IdentityReference.Value -notin $trusted }).Count) {
        $key.Dispose()
        Refuse 'Windows driver recovery storage has unexpected permissions.'
    }
    return $key
}

function Read-Journal {
    $key = Open-JournalKey
    if (-not $key) { return }
    try { $saved = $key.GetValue('Session') } finally { $key.Dispose() }
    if ($null -ne $saved) {
        $journal = [Management.Automation.PSSerializer]::Deserialize($saved)
        if ($journal.Stage -notin 'prepared', 'device', 'restored' -or
            -not (Get-JournalHardwareId $journal) -or $journal.Driver -notmatch $script:driverPattern -or
            -not $journal.Hub -or $journal.Port -lt 1 -or $journal.Port -gt 255 -or
            $journal.Cookie -cnotmatch '\A[a-f0-9]{32}\z') {
            Refuse 'The Windows driver recovery record has an unexpected format.'
        }
        if ($journal.Version -eq 3) {
            if ($journal.Kind -notin 'filter', 'driver' -or -not $journal.Original -or
                $journal.Original.Count -ne $script:settings.Count) {
                Refuse 'The Windows driver recovery record has an unexpected format.'
            }
            foreach ($name in $script:settings) {
                if ($journal.Original[$name].Kind -notin 'Absent', 'MultiString') {
                    Refuse 'The Windows driver recovery record contains an invalid upper filter value.'
                }
            }
            if ($journal.Kind -eq 'driver') {
                if ($journal.OriginalInf -notmatch '\Aoem\d+\.inf\z' -or
                    $null -eq $journal.PackagesBefore -or $null -eq $journal.CertificatesBefore -or
                    $null -eq $journal.Certificates -or
                    ($journal.Package -and $journal.Package -notmatch '\Aoem\d+\.inf\z') -or
                    @($journal.Certificates | Where-Object { $_ -notmatch '\A[0-9A-F]{40}\z' }).Count) {
                    Refuse 'The Bluetooth driver recovery record has an unexpected format.'
                }
            }
        } elseif ($journal.Version -eq 2 -and $journal.Original.Count -ne $script:settings.Count) {
            Refuse 'The Windows driver recovery record has an unexpected format.'
        }
        return $journal
    }
}

function Save-Journal($Journal) {
    $key = Open-JournalKey -Create
    try {
        # Preserve array types, unexpanded strings, and strings that resemble timestamps.
        $key.SetValue('Session', [Management.Automation.PSSerializer]::Serialize($Journal, 8), 'String')
        $key.Flush() # A single durable value before any associated operation.
    } finally { $key.Dispose() }
}

function Clear-Journal {
    $key = Open-JournalKey
    if ($key) {
        try { $key.DeleteValue('Session', $false); $key.Flush() } finally { $key.Dispose() }
    }
}

function Assert-NoOriginalRecovery($Registry = [Microsoft.Win32.Registry]::LocalMachine) {
    foreach ($name in 'SOFTWARE\Reims.WindowsIpad', 'SOFTWARE\Reims.WindowsIpadAirM3Lab') {
        $key = $Registry.OpenSubKey($name)
        if (-not $key) { continue }
        try {
            if ($key.GetValueNames() -contains 'Session') {
                Refuse 'Another Reims iPad driver session is pending recovery. Restore it with its original helper first.'
            }
        } finally { $key.Dispose() }
    }
}

function New-Journal($Selected) {
    if ((Read-FilterService) -or [IO.File]::Exists([IO.Path]::Combine([Environment]::SystemDirectory, 'drivers\libusb0.sys'))) {
        Refuse 'This host already has libusb0 installed. Its existing driver was preserved.'
    }
    Assert-ExclusiveUse $Selected
    $kind = if ($Selected.Driver -match $script:bluetoothDriverPattern) { 'driver' } else { 'filter' }
    $journal = @{
        Version = 3; Kind = $kind; Cookie = [guid]::NewGuid().ToString('N'); Stage = 'prepared'
        Id = $Selected.Id; HardwareId = $Selected.HardwareId; Driver = $Selected.Driver
        Hub = $Selected.Hub; Port = $Selected.Port; Original = [ordered]@{}
    }
    if ([IO.File]::Exists((Get-ImageFile $journal))) { Refuse 'The temporary driver image already exists.' }
    foreach ($name in $script:settings) { $journal.Original[$name] = Read-DeviceValue $journal $name }
    $lower = Read-DeviceValue $journal 'LowerFilters'
    if ($journal.Original.UpperFilters.Kind -notin 'Absent', 'MultiString' -or
        $journal.Original.UpperFilters.Value -contains 'libusb0' -or $lower.Value -contains 'libusb0') {
        Refuse 'The USB device has an unsupported Windows filter configuration.'
    }
    if ($kind -eq 'driver') {
        if ($Selected.Inf -notmatch '\Aoem\d+\.inf\z') {
            Refuse 'The Bluetooth radio does not have an OEM Windows driver package.'
        }
        if (@(Get-LibwdiCertificatesBySubject $Selected).Count) {
            Refuse 'A previous libwdi certificate exists for this Bluetooth radio. Remove it before retrying.'
        }
        $journal.OriginalInf = $Selected.Inf
        $journal.PackagesBefore = @(Get-PublishedPackages)
        $journal.CertificatesBefore = @(Get-CertificateThumbprints)
        $journal.Certificates = @()
        $journal.Package = ''
    }
    return $journal
}

function Remove-RadioDriverPackages($Journal) {
    $packages = @()
    if ($Journal.Package) { $packages += $Journal.Package }
    $packages += @(Get-OwnedPackages $Journal)
    $available = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($name in @(Get-PublishedPackages)) { [void]$available.Add($name) }
    foreach ($package in @($packages | Sort-Object -Unique)) {
        if ($package -notmatch '\Aoem\d+\.inf\z') { Refuse 'The Bluetooth driver recovery record contains an invalid package name.' }
        if ($available.Contains($package)) {
            Invoke-SystemTool 'pnputil.exe' @('/delete-driver', $package, '/uninstall', '/force') @(0, 3010)
        }
    }
}

function Wait-ForWindowsRadioDriver($Journal) {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while ($clock.Elapsed.TotalSeconds -lt 30) {
        $state = Get-RadioDriverState $Journal
        if ($state -and $state.Status -eq 'OK' -and $state.Service -eq 'BTHUSB' -and
            $state.Inf -eq $Journal.OriginalInf) {
            return
        }
        Start-Sleep -Milliseconds 250
    }
    Refuse 'The Bluetooth radio did not return to its original Windows driver.'
}

function Restore-DriverTransaction($Journal) {
    $state = Get-RadioDriverState $Journal
    $owned = @(Get-OwnedPackages $Journal)
    if ($state -and $state.Service -eq 'BTHUSB') {
        if ($state.Inf -ne $Journal.OriginalInf) {
            Refuse 'The Bluetooth radio returned with an unexpected Windows driver.'
        }
    } elseif ($state -and $state.Service -eq 'libusb0') {
        $expected = if ($Journal.Package) { $Journal.Package } else { $owned -contains $state.Inf }
        if (-not $expected) {
            Refuse 'The Bluetooth radio or its active driver changed outside this session.'
        }
    } elseif ($state) {
        Refuse 'The Bluetooth radio or its active driver changed outside this session.'
    }

    Remove-RadioDriverPackages $Journal
    $state = Get-RadioDriverState $Journal
    if ($state -and $state.Service -eq 'libusb0') {
        Invoke-SystemTool 'pnputil.exe' @('/remove-device', $Journal.Id) @(0, 3010)
    }
    Invoke-SystemTool 'pnputil.exe' @('/scan-devices') @(0, 3010)
    if (Read-FilterService) { Remove-FilterService }
    Wait-ForWindowsRadioDriver $Journal
    Remove-LibwdiCertificates $Journal
    Remove-PackageDirectory $Journal
}

function Restore-Transaction($Journal, [scriptblock]$NotifyUnplug) {
    if ($Journal.Version -eq 3 -and $Journal.Kind -eq 'driver') {
        Restore-DriverTransaction $Journal
        Clear-Journal
        return
    }
    if ($Journal.Stage -eq 'device') {
        Assert-DeviceIdentity $Journal
        Assert-ExclusiveUse $Journal
        $probe = Get-SettingsPlan $Journal
        foreach ($name in $script:settings) {
            $actual = Read-DeviceValue $Journal $name
            if (Test-SameValue $actual $Journal.Original[$name]) { continue }
            if (-not (Test-SameValue $actual $probe[$name])) {
                Refuse "The USB device $name value changed outside this session. The recovery record was kept."
            }
            Write-DeviceValue $Journal $name $Journal.Original[$name]
        }
        foreach ($name in $script:settings) {
            if (-not (Test-SameValue (Read-DeviceValue $Journal $name) $Journal.Original[$name])) { Refuse "The USB device $name value was not restored." }
        }
        Assert-FilterStack $Journal $Journal.Original -AllowAbsent
        Wait-ForFilterRelease $Journal $NotifyUnplug
        $Journal.Stage = 'restored'
        Save-Journal $Journal
    }
    Remove-OwnedDriver $Journal
    Clear-Journal
}

function Get-PublicMessage($ErrorRecord) {
    $cause = $ErrorRecord.Exception
    while ($cause) {
        if ($cause.GetType() -eq [System.ApplicationException]) { return $cause.Message }
        $cause = $cause.InnerException
    }
    # Built-in error messages can carry a serial number, local path or account name.
    return "Windows could not complete the driver operation ($($ErrorRecord.Exception.GetType().Name))."
}

function Invoke-DriverSession {
    $identity = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
    if (-not $identity.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { Refuse 'Windows administrator approval is required.' }
    if ($PSVersionTable.PSEdition -ne 'Core' -or $PSVersionTable.PSVersion.Major -ne 7 -or
        [Runtime.InteropServices.RuntimeInformation]::OSArchitecture -ne 'X64' -or
        [Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture -ne 'X64') { Refuse 'Use 64-bit PowerShell 7 on x64 Windows.' }
    $env:PSModulePath = [IO.Path]::Combine($PSHOME, 'Modules') + ';' + [IO.Path]::Combine([Environment]::SystemDirectory, 'WindowsPowerShell\v1.0\Modules')
    Set-Location -LiteralPath ([Environment]::SystemDirectory)
    Initialize-Native
    $owner = $null
    $pipe = $null
    $mutex = $null
    $locked = $false
    $communityMutex = $null
    $communityLocked = $false
    $trustedPeer = $false
    $recoveryPending = $false
    $journal = $null
    $result = 0
    $notifyUnplug = {
        if ($trustedPeer) {
            try { Send-Status $pipe 'unplug' @{ timeout_seconds = $script:unplugTimeoutSeconds }; return } catch {}
        }
        [Console]::Error.WriteLine('Unplug the USB device now to release the temporary driver.')
    }
    try {
        if (-not $Recover) {
            $owner = [Diagnostics.Process]::GetProcessById($OwnerPid)
            $pipe = Open-SessionPipe $owner $Token
            $connected = $pipe.WaitForConnectionAsync()
            $clock = [Diagnostics.Stopwatch]::StartNew()
            while (-not $connected.Wait(250)) {
                if ($owner.HasExited -or $clock.Elapsed.TotalSeconds -ge 45) { Refuse 'The requesting USB helper did not connect.' }
            }
            $trustedPeer = [ReimsUsb]::IsClient($pipe, $OwnerPid) -and -not $owner.HasExited
            if (-not $trustedPeer) { Refuse 'The connected process is not the requesting USB helper.' }
            $selectedId = Read-DeviceSelection $pipe $owner
        }
        $security = [Security.AccessControl.MutexSecurity]::new()
        $security.SetSecurityDescriptorSddlForm('D:P(A;;GA;;;BA)(A;;GA;;;SY)')
        $created = $false
        $mutex = [Threading.MutexAcl]::Create($false, 'Global\Reims.WindowsIpad.DriverSession', [ref]$created, $security)
        Lock-DriverMutex $mutex 'Another Windows USB driver session is active.'
        $locked = $true
        # The community controller uses this same mutex to protect libusb0.
        $communityMutex = [Threading.Mutex]::new($false, 'Global\ReimsGoIPhoneUsb')
        Lock-DriverMutex $communityMutex 'A community USB passthrough session is active. Release it first.'
        $communityLocked = $true
        Assert-NoOriginalRecovery
        $recoveryPending = $true
        $stale = Read-Journal
        if ($stale) {
            if (-not $Recover) { Refuse 'A USB driver recovery is pending. Unplug the device and run this helper with -Recover.' }
            Restore-Transaction $stale $notifyUnplug
        }
        $recoveryPending = $false
        if (-not $Recover) {
            $device = Get-SelectedDevice $selectedId
            $radio = $device.Driver -match $script:bluetoothDriverPattern
            if ($radio) { $wdiPath = Read-WdiSimple $WdiSimple }
            else { $bytes = Read-DriverBytes $DriverDir }
            Send-Status $pipe 'selected' @{ instance_id = $device.Id; hardware_id = $device.HardwareId; hub_instance = $device.Hub; hub_port = $device.Port }
            if ((Wait-Signal $pipe $owner 'B') -eq 'B') {
                Assert-SameDevice $device (Get-SelectedDevice $device.Id)
                $before = Get-DeviceArrival $device
                if ($before -eq 0) { Refuse 'The selected USB device disconnected before filter preparation.' }
                $baselineStack = @(Get-EffectiveStack $device)
                $functionDriver = if ($radio) { '\Driver\BTHUSB' } else { '\Driver\usbccgp' }
                if ($baselineStack -notcontains $functionDriver -or $baselineStack -contains '\Driver\libusb0') {
                    Refuse 'The USB device does not have its expected Windows device stack.'
                }
                $prepared = New-Journal $device
                Save-Journal $prepared
                $journal = $prepared
                if ($radio) {
                    Invoke-LibwdiExtract $journal $wdiPath
                    Install-LibwdiPackage $journal
                    Wait-ForRadioDriverBound $journal
                    $journal.Stage = 'device'
                    Save-Journal $journal
                    Send-Status $pipe 'replug' @{ timeout_seconds = $script:replugTimeoutSeconds; restarting_radio = $true }
                    Send-Status $pipe 'probe'
                    if ((Wait-Signal $pipe $owner 'P') -eq 'P') {
                        Assert-RadioDriverBound $journal
                        $arrival = Get-DeviceArrival $journal
                        # Managed sessions end on release, process exit or device loss.
                        $activeTimeout = if ($ManagedSession) { -1 } else { $script:activeTimeoutSeconds }
                        Send-Status $pipe 'switch' @{ timeout_seconds = $activeTimeout }
                        $null = Wait-Signal $pipe $owner 'R' $journal.Id $arrival -ActiveTimeoutSeconds $activeTimeout
                    }
                } else {
                    Install-Filter $journal $bytes
                    Assert-SameDevice $journal (Get-SelectedDevice $journal.Id)
                    $journal.Stage = 'device'
                    Save-Journal $journal
                    Set-ProbeFilter $journal
                    Send-Status $pipe 'replug' @{ timeout_seconds = $script:replugTimeoutSeconds; restarting_radio = $false }
                    if (Wait-ForReplug $pipe $owner $journal $before) {
                        Send-Status $pipe 'probe'
                        if ((Wait-Signal $pipe $owner 'P') -eq 'P') {
                            Assert-SameDevice $journal (Get-SelectedDevice $journal.Id)
                            $arrival = Get-DeviceArrival $journal
                            # Managed sessions end on release, process exit or device loss.
                            $activeTimeout = if ($ManagedSession) { -1 } else { $script:activeTimeoutSeconds }
                            Send-Status $pipe 'switch' @{ timeout_seconds = $activeTimeout }
                            $null = Wait-Signal $pipe $owner 'R' $journal.Id $arrival -ActiveTimeoutSeconds $activeTimeout
                        }
                    }
                }
            }
        }
    } catch {
        $result = 1
        $message = Get-PublicMessage $_
        if ($trustedPeer) { try { Send-Status $pipe 'error' @{ message = $message } } catch {} }
        else { [Console]::Error.WriteLine($message) }
    } finally {
        try {
            if ($journal) { Restore-Transaction $journal $notifyUnplug }
            if ($trustedPeer -and -not $recoveryPending) { try { Send-Status $pipe 'restored' } catch {} }
        } catch {
            $result = 1
            $message = 'USB driver recovery is pending. Reconnect the same device and run -Recover. ' + (Get-PublicMessage $_)
            if ($trustedPeer) { try { Send-Status $pipe 'error' @{ message = $message } } catch {} }
            else { [Console]::Error.WriteLine($message) }
        } finally {
            if ($communityLocked) { $communityMutex.ReleaseMutex() }
            if ($communityMutex) { $communityMutex.Dispose() }
            if ($locked) { $mutex.ReleaseMutex() }
            if ($mutex) { $mutex.Dispose() }
            if ($pipe) { $pipe.Dispose() }
            if ($owner) { $owner.Dispose() }
        }
    }
    return $result
}

if ($MyInvocation.InvocationName -ne '.') {
    try {
        if ($ListDevices) { Get-UsbDeviceList; exit 0 }
        exit (Invoke-DriverSession)
    }
    catch { [Console]::Error.WriteLine((Get-PublicMessage $_)); exit 1 }
}
