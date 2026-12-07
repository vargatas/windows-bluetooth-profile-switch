[CmdletBinding()]
param(
    [ValidateSet('Home', 'Work')]
    [string]$Computer = 'Home',

    [ValidateSet('Status', 'Follow', 'SwitchMouse')]
    [string]$Mode = 'Status',

    [ValidatePattern('^F(?:[1-9]|1[0-9]|2[0-4])$')]
    [string]$ArmKey = 'F13',

    [switch]$ArmNow
)

$ErrorActionPreference = 'Stop'
if ($ArmNow -and $Mode -ne 'Follow') {
    throw '-ArmNow is only available in Follow mode.'
}
$isHome = $Computer -eq 'Home'
$keyboardPattern = 'VID&[0-9A-F]{2}35EF_PID&0021'
$mousePattern = if ($isHome) { 'VID_046D&PID_C548&MI_02' } else { 'VID&[0-9A-F]{2}046D_PID&' }
$otherKeyboard = if ($isHome) { 5 } else { 2 }
$otherMouse = if ($isHome) { 2 } else { 1 }

function Get-HidPaths([string]$Pattern) {
    Get-PnpDevice -Class HIDClass -PresentOnly |
        Where-Object InstanceId -Match "^HID\\.*(?:$Pattern)" |
        ForEach-Object { '\\?\' + ($_.InstanceId -replace '\\', '#') + '#{4d1e55b2-f16f-11cf-88cb-001111000030}' }
}

$source = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using Microsoft.Win32.SafeHandles;

public static class NativeProfileSwitch
{
    const string MouseName = "MX Ergo S";
    const int BluetoothIndex = 0xff;
    const int BoltSlot = 2;
    const int FocusReport = 5;

    // HIDP_CAPS is 64 bytes. Only the leading report descriptor fields are used.
    [StructLayout(LayoutKind.Sequential, Size = 64)] struct HidCaps
    {
        public ushort Usage, Page, InputSize, OutputSize;
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern SafeFileHandle CreateFile(string path, uint access, uint share, IntPtr security,
        uint mode, uint flags, IntPtr template);
    [DllImport("kernel32.dll")] static extern bool CancelIoEx(SafeFileHandle handle, IntPtr overlapped);
    [DllImport("hid.dll")] static extern bool HidD_GetPreparsedData(SafeFileHandle handle, out IntPtr data);
    [DllImport("hid.dll")] static extern bool HidD_FreePreparsedData(IntPtr data);
    [DllImport("hid.dll")] static extern int HidP_GetCaps(IntPtr data, out HidCaps caps);

    sealed class Hid : IDisposable
    {
        public readonly int Usage, InputSize, OutputSize;
        readonly SafeFileHandle handle;
        readonly FileStream stream;
        bool usable = true;
        public Hid(string path)
        {
            handle = CreateFile(path, 0xc0000000, 3, IntPtr.Zero, 3, 0x40000000, IntPtr.Zero);
            try {
                IntPtr data;
                if (handle.IsInvalid || !HidD_GetPreparsedData(handle, out data))
                    throw new IOException("The HID device or its report descriptor is unavailable.");
                HidCaps caps;
                try {
                    if (HidP_GetCaps(data, out caps) != 0x00110000) throw new IOException("Invalid HID report descriptor.");
                } finally { HidD_FreePreparsedData(data); }
                if (caps.Page != 0xff00 || caps.InputSize < 7 || caps.OutputSize < 7)
                    throw new IOException("The collection does not carry vendor input and output reports.");
                Usage = caps.Usage;
                InputSize = caps.InputSize;
                OutputSize = caps.OutputSize;
                stream = new FileStream(handle, FileAccess.ReadWrite, 1, true);
            } catch {
                handle.Dispose();
                throw;
            }
        }

        public bool Write(byte[] report)
        {
            if (!usable || report.Length > OutputSize) return false;
            var payload = new byte[OutputSize];
            Array.Copy(report, payload, report.Length);
            try { return Complete(stream.WriteAsync(payload, 0, payload.Length), 500); }
            catch (IOException) { return false; }
        }

        public byte[] Read(int timeout)
        {
            if (!usable) return null;
            var buffer = new byte[InputSize];
            try {
                var read = stream.ReadAsync(buffer, 0, buffer.Length);
                if (!Complete(read, timeout)) return null;
                int count = read.Result;
                if (count < 5) return null;
                Array.Resize(ref buffer, count);
                return buffer;
            } catch (IOException) { return null; }
        }

        bool Complete(Task operation, int timeout)
        {
            var pending = new[] { operation };
            if (Task.WaitAny(pending, timeout) >= 0) {
                if (operation.IsCanceled) return false;
                operation.GetAwaiter().GetResult();
                return true;
            }
            CancelIoEx(handle, IntPtr.Zero);
            usable = Task.WaitAny(pending, 300) >= 0;
            return false;
        }

        public void Dispose() { stream.Dispose(); }
    }

    sealed class Mouse : IDisposable
    {
        readonly List<Hid> devices = new List<Hid>();
        readonly int index;
        int ticket = 8;
        int feature, report;
        public readonly int Current;

        public Mouse(string[] paths, bool home)
        {
            index = home ? BoltSlot : BluetoothIndex;
            try {
                foreach (string path in paths) {
                    try { devices.Add(new Hid(path)); }
                    catch (IOException) { }
                }
                foreach (int candidate in new[] { 0x10, 0x11 }) {
                    report = candidate;
                    feature = Find(0x1814);
                    if (feature == 0) continue;
                    if (!String.Equals(ReadName(), MouseName, StringComparison.OrdinalIgnoreCase)) continue;
                    byte[] current = Request(feature, 0, 0, 0);
                    if (current == null || current.Length < 6 || current[4] != 2 || current[5] > 1) continue;
                    Current = current[5] + 1;
                    return;
                }
                throw new IOException("MX Ergo S did not answer on the expected connection. Move it, check its current profile, and retry.");
            } catch {
                Dispose();
                throw;
            }
        }

        int Find(int featureId)
        {
            byte[] value = Request(0, 0, featureId >> 8, featureId & 255);
            return value == null ? 0 : value[4];
        }

        byte[] Send(int address, int action, int a, int b)
        {
            int expected = report == 0x10 ? 7 : 20;
            ticket = ticket == 15 ? 8 : ticket + 1;
            var frame = new byte[expected];
            frame[0] = (byte)report;
            frame[1] = (byte)index;
            frame[2] = (byte)address;
            frame[3] = (byte)((action << 4) | ticket);
            frame[4] = (byte)a;
            frame[5] = (byte)b;
            foreach (var device in devices.OrderBy(d => Math.Abs(d.OutputSize - expected)))
                if (device.Write(frame)) return frame;
            return null;
        }

        byte[] Request(int address, int action, int a, int b)
        {
            byte[] frame = Send(address, action, a, b);
            byte[] response = ReadReply(frame, 900);
            return IsError(response) ? null : response;
        }

        static bool IsError(byte[] response)
        {
            return response != null && (response[2] == 0x8f || response[2] == 0xff);
        }

        byte[] ReadReply(byte[] frame, int timeout)
        {
            if (frame == null) return null;
            int address = frame[2];
            var clock = Stopwatch.StartNew();
            do {
                foreach (var device in devices) {
                    byte[] response = device.Read(60);
                    if (response == null || (response[0] != 0x10 && response[0] != 0x11))
                        continue;
                    if (response[1] != index && !(index == BluetoothIndex && response[1] == 0)) continue;
                    if (response[2] == address && response[3] == frame[3]) return response;
                    if (IsError(response) && response[3] == address && response[4] == frame[3])
                        return response;
                }
            } while (clock.ElapsedMilliseconds < timeout);
            return null;
        }

        string ReadName()
        {
            int name = Find(0x0005);
            if (name == 0) return null;
            byte[] size = Request(name, 0, 0, 0);
            if (size == null || size[4] == 0 || size[4] > 48) return null;
            var bytes = new List<byte>();
            while (bytes.Count < size[4]) {
                byte[] part = Request(name, 1, bytes.Count, 0);
                if (part == null) return null;
                bytes.AddRange(part.Skip(4).Take(size[4] - bytes.Count));
            }
            return Encoding.UTF8.GetString(bytes.ToArray()).TrimEnd('\0');
        }

        public void Change(int profile)
        {
            if (Current == profile) return;
            byte[] command = Send(feature, 1, profile - 1, 0);
            if (command == null) throw new IOException("The mouse rejected the output report.");
            // This connection can drop before the mouse acknowledges the profile change.
            byte[] reply = ReadReply(command, 500);
            if (IsError(reply) && reply.Length >= 6)
                throw new IOException(String.Format("The mouse rejected the profile change (HID++ error 0x{0:X2}).", reply[5]));
            Thread.Sleep(700);
            byte[] current = Request(feature, 0, 0, 0);
            if (current != null && current.Length >= 6 && current[5] + 1 != profile)
                throw new IOException("The mouse still reports the old profile.");
        }

        public void Dispose() { foreach (Hid device in devices) device.Dispose(); }
    }

    public static bool KeyboardAnswers(string[] paths)
    {
        foreach (string path in paths) {
            try {
                using (var hid = new Hid(path)) {
                    if (hid.Usage != 1 || hid.OutputSize < 16) continue;
                    byte[] message = Encoding.ASCII.GetBytes("\x05version\n");
                    if (!hid.Write(message)) continue;
                    byte[] response = hid.Read(350);
                    if (response != null && response[0] == FocusReport && response[1] == (byte)'v')
                        return true;
                }
            } catch (IOException) { }
        }
        return false;
    }

    public static int MouseProfile(string[] paths, bool home, int target)
    {
        using (var mouse = new Mouse(paths, home)) {
            if (target != 0) mouse.Change(target);
            return target == 0 ? mouse.Current : target;
        }
    }

    [StructLayout(LayoutKind.Sequential)]
    struct Message
    {
        public IntPtr Window;
        public uint Id;
        public UIntPtr WParam;
        public IntPtr LParam;
        public uint Time;
        public int X, Y;
        public uint Private;
    }
    [DllImport("user32.dll", SetLastError = true)] static extern bool RegisterHotKey(IntPtr window, int id, uint modifiers, uint key);
    [DllImport("user32.dll")] static extern bool UnregisterHotKey(IntPtr window, int id);
    [DllImport("user32.dll")] static extern bool PeekMessage(out Message message, IntPtr window, uint min, uint max, uint remove);

    public static void Register(int key)
    {
        if (!RegisterHotKey(IntPtr.Zero, 1, 0x4000, (uint)key))
            throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
    }

    public static bool TakeHotkey()
    {
        Message message;
        return PeekMessage(out message, IntPtr.Zero, 0x0312, 0x0312, 1);
    }

    public static void Unregister() { UnregisterHotKey(IntPtr.Zero, 1); }
}
'@

if (-not ('NativeProfileSwitch' -as [type])) {
    Add-Type -TypeDefinition $source
}
function Switch-LocalMouse {
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        try {
            [void][NativeProfileSwitch]::MouseProfile(@(Get-HidPaths $mousePattern), $isHome, $otherMouse)
            Write-Host "Sent MX Ergo S the command to select profile $otherMouse."
            return
        } catch {
            if ($attempt -eq 3) { throw }
            Start-Sleep -Milliseconds 300
        }
    }
}

function Follow-WhenArmed([int]$Seconds) {
    $paths = [string[]]@(Get-HidPaths $keyboardPattern)
    if (-not [NativeProfileSwitch]::KeyboardAnswers($paths)) {
        Write-Warning 'Connect the Dygma to this computer before arming.'
        return
    }
    Write-Host "Armed for $Seconds seconds. Select Dygma profile $otherKeyboard now."
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $connection = [Diagnostics.Stopwatch]::StartNew()
    while ($clock.Elapsed.TotalSeconds -lt $Seconds) {
        Start-Sleep -Milliseconds 240
        if ([NativeProfileSwitch]::KeyboardAnswers($paths)) {
            $connection.Restart()
        } elseif ($connection.ElapsedMilliseconds -ge 1200) {
            $paths = [string[]]@(Get-HidPaths $keyboardPattern)
            if ([NativeProfileSwitch]::KeyboardAnswers($paths)) {
                $connection.Restart()
                continue
            }
            Write-Host 'Dygma disconnected.'
            Switch-LocalMouse
            return
        }
    }
    Write-Host 'No Dygma profile change detected.'
}

switch ($Mode) {
    Status {
        Write-Host "Dygma responding: $([NativeProfileSwitch]::KeyboardAnswers(@(Get-HidPaths $keyboardPattern)))"
        $profile = [NativeProfileSwitch]::MouseProfile(@(Get-HidPaths $mousePattern), $isHome, 0)
        Write-Host "MX Ergo S: profile $profile of 2"
    }
    SwitchMouse { Switch-LocalMouse }
    Follow {
        [NativeProfileSwitch]::Register(0x6F + [int]$ArmKey.Substring(1))
        try {
            Write-Host "Ready. Press $ArmKey, then select Dygma profile $otherKeyboard. Ctrl+C stops."
            $armSeconds = if ($ArmNow) { 60 } else { 0 }
            while ($true) {
                if ($armSeconds) {
                    try { Follow-WhenArmed $armSeconds }
                    catch { Write-Warning $_.Exception.GetBaseException().Message }
                    while ([NativeProfileSwitch]::TakeHotkey()) { }
                }
                $armSeconds = if ([NativeProfileSwitch]::TakeHotkey()) { 15 } else { 0 }
                if (-not $armSeconds) { Start-Sleep -Milliseconds 100 }
            }
        } finally { [NativeProfileSwitch]::Unregister() }
    }
}
