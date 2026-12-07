[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('Info', 'Source', 'Target')]
    [string]$Mode,

    [ValidatePattern('^(?:[0-9A-Fa-f]{12}|[0-9A-Fa-f]{2}(?::[0-9A-Fa-f]{2}){5}|[0-9A-Fa-f]{2}(?:-[0-9A-Fa-f]{2}){5})$')]
    [string]$Peer,

    [ValidateRange(1, 30)]
    [int]$Channel = 21,

    [ValidatePattern('^F(?:[1-9]|1[0-9]|2[0-4])$')]
    [string]$SwitchKey = 'F13'
)

$ErrorActionPreference = 'Stop'
if ($Mode -ne 'Info' -and -not $Peer) {
    throw 'Set -Peer to the Bluetooth address shown by -Mode Info on the other computer.'
}

$source = @'
using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Threading;

public static class BluetoothInputSwitch
{
    const AddressFamily Bluetooth = (AddressFamily)32;
    const int SolRfcomm = 3;
    const int Authenticate = unchecked((int)0x80000001);
    const int Encrypt = 2;
    const int KeyUp = 2, ScanCode = 8, Extended = 1;
    const int MouseMove = 1, LeftDown = 2, LeftUp = 4, RightDown = 8, RightUp = 16;
    const int MiddleDown = 32, MiddleUp = 64, XDown = 128, XUp = 256, Wheel = 512, HWheel = 4096;
    const int Quit = 0x8001, Status = 0x8002, Pause = 0x13;
    const long Protocol = 0x3148435449575342L;

    sealed class BluetoothEndPoint : EndPoint
    {
        public readonly ulong Address;
        readonly int channel;
        public BluetoothEndPoint(ulong address, int channel)
        {
            Address = address;
            this.channel = channel;
        }

        public override AddressFamily AddressFamily { get { return Bluetooth; } }

        public override SocketAddress Serialize()
        {
            var result = new SocketAddress(Bluetooth, 30);
            for (int i = 0; i < 8; i++) result[2 + i] = (byte)(Address >> (8 * i));
            for (int i = 0; i < 4; i++) result[26 + i] = (byte)(channel >> (8 * i));
            return result;
        }

        public override EndPoint Create(SocketAddress source)
        {
            ulong address = 0;
            int port = 0;
            for (int i = 0; i < 8; i++) address |= (ulong)source[2 + i] << (8 * i);
            for (int i = 0; i < 4; i++) port |= source[26 + i] << (8 * i);
            return new BluetoothEndPoint(address, port);
        }
    }

    [StructLayout(LayoutKind.Sequential)] struct RadioParams { public uint Size; }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct RadioInfo
    {
        public uint Size;
        public ulong Address;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 248)] public string Name;
        public uint Class;
        public ushort Subversion, Manufacturer;
    }

    [DllImport("bthprops.cpl", SetLastError = true)]
    static extern IntPtr BluetoothFindFirstRadio(ref RadioParams parameters, out IntPtr radio);
    [DllImport("bthprops.cpl")] static extern bool BluetoothFindRadioClose(IntPtr find);
    [DllImport("bthprops.cpl")] static extern uint BluetoothGetRadioInfo(IntPtr radio, ref RadioInfo info);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr handle);
    [DllImport("ws2_32.dll")] static extern int WSAGetLastError();
    [DllImport("ws2_32.dll")]
    static extern int setsockopt(IntPtr socket, int level, int name, ref uint value, int size);

    public static void Info()
    {
        var parameters = new RadioParams { Size = (uint)Marshal.SizeOf(typeof(RadioParams)) };
        IntPtr radio;
        IntPtr find = BluetoothFindFirstRadio(ref parameters, out radio);
        if (find == IntPtr.Zero)
            throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
        try {
            var info = new RadioInfo { Size = (uint)Marshal.SizeOf(typeof(RadioInfo)) };
            uint error = BluetoothGetRadioInfo(radio, ref info);
            if (error != 0) throw new System.ComponentModel.Win32Exception((int)error);
            Console.WriteLine("{0} Bluetooth address: {1:X12}", info.Name, info.Address);
        } finally {
            CloseHandle(radio);
            BluetoothFindRadioClose(find);
        }
    }

    static Socket OpenSocket()
    {
        var socket = new Socket(Bluetooth, SocketType.Stream, (ProtocolType)3);
        try {
            uint on = 1;
            foreach (int option in new[] { Authenticate, Encrypt })
                if (setsockopt(socket.Handle, SolRfcomm, option, ref on, 4) != 0)
                    throw new SocketException(WSAGetLastError());
            return socket;
        } catch {
            socket.Dispose();
            throw;
        }
    }

    public static void Source(ulong peer, int channel, int switchKey)
    {
        using (var listener = OpenSocket()) {
            listener.Bind(new BluetoothEndPoint(0, channel));
            listener.Listen(1);
            Console.WriteLine("Waiting for the paired laptop on Bluetooth RFCOMM channel {0}.", channel);
            while (true) {
                using (var connection = listener.Accept()) {
                    var remote = (BluetoothEndPoint)connection.RemoteEndPoint;
                    if (remote.Address != peer) continue;
                    connection.SendTimeout = 3000;
                    using (var stream = new NetworkStream(connection)) {
                        byte[] header = BitConverter.GetBytes(Protocol);
                        stream.Write(header, 0, header.Length);
                        var session = new Sender(stream, switchKey);
                        session.Run();
                    }
                    return;
                }
            }
        }
    }

    public static void Target(ulong peer, int channel)
    {
        using (var socket = OpenSocket()) {
            socket.ReceiveTimeout = 6000;
            socket.Connect(new BluetoothEndPoint(peer, channel));
            using (var stream = new NetworkStream(socket)) {
                var header = new byte[8];
                ReadFrame(stream, header);
                if (BitConverter.ToInt64(header, 0) != Protocol)
                    throw new InvalidOperationException("The Bluetooth peer is not running this input switch.");
                Console.WriteLine("Connected. Use the switch key on the source PC. Pause on the source ends the session.");
                var receiver = new Receiver();
                var frame = new byte[16];
                try {
                    while (true) {
                        try { ReadFrame(stream, frame); }
                        catch (System.IO.EndOfStreamException) { break; }
                        receiver.Receive(BitConverter.ToInt32(frame, 0), BitConverter.ToInt32(frame, 4),
                            BitConverter.ToInt32(frame, 8), BitConverter.ToInt32(frame, 12));
                    }
                } finally { receiver.Reset(); }
                Console.WriteLine("The source PC ended the Bluetooth session.");
            }
        }
    }

    static void ReadFrame(NetworkStream stream, byte[] buffer)
    {
        int start = 0;
        while (start < buffer.Length) {
            int count = stream.Read(buffer, start, buffer.Length - start);
            if (count == 0) throw new System.IO.EndOfStreamException("The Bluetooth peer disconnected.");
            start += count;
        }
    }

    [StructLayout(LayoutKind.Sequential)] struct Point { public int X, Y; }
    [StructLayout(LayoutKind.Sequential)] struct KeyEvent { public int Virtual, Scan, Flags, Time; public UIntPtr Extra; }
    [StructLayout(LayoutKind.Sequential)] struct MouseEvent { public Point Point; public int Data, Flags, Time; public UIntPtr Extra; }
    [StructLayout(LayoutKind.Sequential)]
    struct Message { public IntPtr Window; public uint Id; public UIntPtr WParam; public IntPtr LParam; public uint Time; public Point Point; public uint Private; }
    [StructLayout(LayoutKind.Sequential)]
    struct MouseInput { public int X, Y, Data, Flags, Time; public UIntPtr Extra; }
    [StructLayout(LayoutKind.Sequential)]
    struct KeyboardInput { public ushort Virtual, Scan; public int Flags, Time; public UIntPtr Extra; }
    [StructLayout(LayoutKind.Explicit)]
    struct InputData {
        [FieldOffset(0)] public MouseInput Mouse;
        [FieldOffset(0)] public KeyboardInput Keyboard;
    }
    [StructLayout(LayoutKind.Sequential)] struct Input { public int Type; public InputData Data; }
    delegate IntPtr Hook(int code, IntPtr message, IntPtr data);

    [DllImport("user32.dll", SetLastError = true)]
    static extern IntPtr SetWindowsHookEx(int type, Hook hook, IntPtr module, uint thread);
    [DllImport("user32.dll")] static extern IntPtr CallNextHookEx(IntPtr handle, int code, IntPtr message, IntPtr data);
    [DllImport("user32.dll")] static extern bool UnhookWindowsHookEx(IntPtr handle);
    [DllImport("user32.dll")] static extern int GetMessage(out Message message, IntPtr window, uint min, uint max);
    [DllImport("user32.dll")] static extern bool PeekMessage(out Message message, IntPtr window, uint min, uint max, uint remove);
    [DllImport("user32.dll")] static extern bool PostThreadMessage(uint thread, uint message, UIntPtr w, IntPtr l);
    [DllImport("user32.dll")] static extern int GetSystemMetrics(int index);
    [DllImport("user32.dll")] static extern short GetAsyncKeyState(int key);
    [DllImport("user32.dll")] static extern bool GetCursorPos(out Point point);
    [DllImport("user32.dll")] static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll", SetLastError = true)] static extern uint SendInput(uint count, ref Input input, int size);
    [DllImport("kernel32.dll")] static extern uint GetCurrentThreadId();
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern IntPtr GetModuleHandle(string name);

    sealed class Sender
    {
        readonly NetworkStream stream;
        readonly int switchKey;
        readonly BlockingCollection<int[]> frames = new BlockingCollection<int[]>(256);
        readonly HashSet<int> localKeys = new HashSet<int>();
        uint threadId;
        volatile bool disconnected;
        bool remote, switchDown;
        Point anchor, home;

        public Sender(NetworkStream stream, int switchKey) { this.stream = stream; this.switchKey = switchKey; }

        public void Run()
        {
            Hook keyboard = Keyboard, mouse = Mouse;
            IntPtr module = GetModuleHandle(null);
            threadId = GetCurrentThreadId();
            Message message;
            PeekMessage(out message, IntPtr.Zero, 0, 0, 0);
            IntPtr keyHook = IntPtr.Zero, mouseHook = IntPtr.Zero;
            var writer = new Thread(WriteFrames) { IsBackground = true };
            try {
                keyHook = SetWindowsHookEx(13, keyboard, module, 0);
                if (keyHook == IntPtr.Zero)
                    throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
                mouseHook = SetWindowsHookEx(14, mouse, module, 0);
                if (mouseHook == IntPtr.Zero)
                    throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
                writer.Start();
                Console.WriteLine("Connected. F{0} switches control. Pause ends the session.", switchKey - 0x6f);
                while (GetMessage(out message, IntPtr.Zero, 0, 0) > 0 && message.Id != Quit)
                    if (message.Id == Status)
                        Console.WriteLine(remote ? "Control: laptop" : "Control: local PC");
            } finally {
                if (mouseHook != IntPtr.Zero) UnhookWindowsHookEx(mouseHook);
                if (keyHook != IntPtr.Zero) UnhookWindowsHookEx(keyHook);
                if (remote) SetCursorPos(home.X, home.Y);
                frames.CompleteAdding();
                if (writer.IsAlive) writer.Join(500);
                GC.KeepAlive(keyboard);
                GC.KeepAlive(mouse);
            }
        }

        void WriteFrames()
        {
            try {
                while (!frames.IsCompleted) {
                    int[] frame;
                    if (!frames.TryTake(out frame, 1000)) frame = new int[4];
                    var bytes = new byte[16];
                    Buffer.BlockCopy(frame, 0, bytes, 0, bytes.Length);
                    stream.Write(bytes, 0, bytes.Length);
                }
            } catch (Exception error) {
                disconnected = true;
                PostThreadMessage(threadId, Quit, UIntPtr.Zero, IntPtr.Zero);
                Console.Error.WriteLine("Bluetooth disconnected: " + error.Message);
            }
        }

        bool Queue(int type, int first = 0, int second = 0, int third = 0)
        {
            if (!disconnected && frames.TryAdd(new[] { type, first, second, third })) return true;
            disconnected = true;
            PostThreadMessage(threadId, Quit, UIntPtr.Zero, IntPtr.Zero);
            return false;
        }

        IntPtr Keyboard(int code, IntPtr message, IntPtr data)
        {
            if (code >= 0 && !disconnected) {
                var key = (KeyEvent)Marshal.PtrToStructure(data, typeof(KeyEvent));
                if ((key.Flags & 16) == 0) {
                    bool up = (key.Flags & 128) != 0;
                    if (key.Virtual == Pause) {
                        if (!up) PostThreadMessage(threadId, Quit, UIntPtr.Zero, IntPtr.Zero);
                        return new IntPtr(1);
                    }
                    if (key.Virtual == switchKey) {
                        if (!up && !switchDown && (remote || CanLeaveLocal()) && Queue(4)) {
                            if (remote) {
                                remote = false;
                                SetCursorPos(home.X, home.Y);
                            } else if (GetCursorPos(out home)) {
                                anchor = new Point { X = GetSystemMetrics(0) / 2, Y = GetSystemMetrics(1) / 2 };
                                remote = SetCursorPos(anchor.X, anchor.Y);
                            }
                            PostThreadMessage(threadId, Status, UIntPtr.Zero, IntPtr.Zero);
                        }
                        switchDown = !up;
                        return new IntPtr(1);
                    }
                    if (remote && Queue(1, key.Virtual, key.Scan, (key.Flags & 1) | (up ? KeyUp : 0)))
                        return new IntPtr(1);
                    if (up) localKeys.Remove(key.Virtual);
                    else localKeys.Add(key.Virtual);
                }
            }
            return CallNextHookEx(IntPtr.Zero, code, message, data);
        }

        bool CanLeaveLocal()
        {
            if (localKeys.Count != 0) return false;
            foreach (int button in new[] { 1, 2, 4, 5, 6 })
                if (GetAsyncKeyState(button) < 0) return false;
            return true;
        }

        IntPtr Mouse(int code, IntPtr message, IntPtr data)
        {
            if (code >= 0 && remote && !disconnected) {
                var mouse = (MouseEvent)Marshal.PtrToStructure(data, typeof(MouseEvent));
                if ((mouse.Flags & 1) == 0) {
                    int value = message.ToInt32();
                    if (value == 0x200) {
                        int x = mouse.Point.X - anchor.X, y = mouse.Point.Y - anchor.Y;
                        if ((x == 0 && y == 0) || Queue(2, x, y)) return new IntPtr(1);
                    } else {
                        int flag;
                        switch (value) {
                            case 0x201: flag = LeftDown; break;
                            case 0x202: flag = LeftUp; break;
                            case 0x204: flag = RightDown; break;
                            case 0x205: flag = RightUp; break;
                            case 0x207: flag = MiddleDown; break;
                            case 0x208: flag = MiddleUp; break;
                            case 0x20a: flag = Wheel; break;
                            case 0x20b: flag = XDown; break;
                            case 0x20c: flag = XUp; break;
                            case 0x20e: flag = HWheel; break;
                            default: flag = 0; break;
                        }
                        if (flag != 0 && Queue(3, flag, (short)(mouse.Data >> 16))) return new IntPtr(1);
                    }
                }
            }
            return CallNextHookEx(IntPtr.Zero, code, message, data);
        }
    }

    sealed class Receiver
    {
        readonly Dictionary<int, KeyboardInput> keys = new Dictionary<int, KeyboardInput>();
        readonly Dictionary<int, int[]> buttons = new Dictionary<int, int[]>();
        bool reportedInputFailure;

        bool Inject(Input input)
        {
            if (SendInput(1, ref input, Marshal.SizeOf(typeof(Input))) == 1) return true;
            if (!reportedInputFailure) {
                reportedInputFailure = true;
                Console.Error.WriteLine("Windows rejected input. Use a normal, unlocked app on the laptop.");
            }
            return false;
        }

        bool InjectMouse(int flags, int data = 0, int x = 0, int y = 0)
        {
            return Inject(new Input { Data = new InputData {
                Mouse = new MouseInput { X = x, Y = y, Flags = flags, Data = data } } });
        }

        public void Receive(int type, int first, int second, int third)
        {
            switch (type) {
                case 0: return;
                case 1:
                    if (first < 1 || first > 254 || second < 0 || second > 255 || (third & ~3) != 0)
                        throw new System.IO.InvalidDataException("Invalid keyboard input.");
                    var key = new KeyboardInput {
                        Virtual = (ushort)(second == 0 ? first : 0),
                        Scan = (ushort)second, Flags = third | (second == 0 ? 0 : ScanCode) };
                    int id = (second == 0 ? first + 256 : second) * 2 + (third & Extended);
                    if (Inject(new Input { Type = 1, Data = new InputData { Keyboard = key } })) {
                        if ((third & KeyUp) == 0) keys[id] = key;
                        else keys.Remove(id);
                    }
                    return;
                case 2: InjectMouse(MouseMove, 0, first, second); return;
                case 3: ReceiveButton(first, second); return;
                case 4: Reset(); return;
                default: throw new System.IO.InvalidDataException("Unknown Bluetooth input frame.");
            }
        }

        void ReceiveButton(int flags, int data)
        {
            switch (flags) {
                case Wheel: case HWheel: InjectMouse(flags, data); return;
                case LeftDown: case RightDown: case MiddleDown: data = 0; break;
                case LeftUp: case RightUp: case MiddleUp: data = 0; break;
                case XDown: case XUp:
                    if (data != 1 && data != 2) throw new System.IO.InvalidDataException("Invalid mouse button.");
                    break;
                default: throw new System.IO.InvalidDataException("Invalid mouse input.");
            }
            if (!InjectMouse(flags, data)) return;
            if (flags == LeftDown || flags == RightDown || flags == MiddleDown || flags == XDown)
                buttons[flags * 4 + data] = new[] { flags << 1, data };
            else buttons.Remove((flags >> 1) * 4 + data);
        }

        public void Reset()
        {
            foreach (var pressed in keys.Values) {
                var up = pressed;
                up.Flags |= KeyUp;
                Inject(new Input { Type = 1, Data = new InputData { Keyboard = up } });
            }
            keys.Clear();
            foreach (var button in buttons.Values) InjectMouse(button[0], button[1]);
            buttons.Clear();
        }
    }
}
'@

if (-not ('BluetoothInputSwitch' -as [type])) {
    Add-Type -TypeDefinition $source
}

if ($Mode -eq 'Info') {
    [BluetoothInputSwitch]::Info()
    return
}

$peerAddress = [Convert]::ToUInt64(($Peer -replace '[:-]'), 16)
if ($Mode -eq 'Source') {
    $virtualKey = 0x6F + [int]$SwitchKey.Substring(1)
    [BluetoothInputSwitch]::Source($peerAddress, $Channel, $virtualKey)
} else {
    [BluetoothInputSwitch]::Target($peerAddress, $Channel)
}
