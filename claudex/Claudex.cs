// Windows PowerShell host for the official CLI. Only handles stdin/out while
// the interactive foreground child is running. No service or clipboard access.
using System;
using System.Text;
using System.Runtime.InteropServices;
using System.Threading;
using System.ComponentModel;

namespace Claudex
{
public sealed class Terminal
{
    // Console flags and CreateProcess attribute from the Windows SDK.
    const uint VtInput = 0x0200, ExtendedFlags = 0x0080, ProcessedOutput = 1, VtOutput = 4;
    const uint ExtendedStartupInfo = 0x80000, Timeout = 258;
    const int PseudoConsoleAttribute = 0x20016;
    const string K = "kernel32.dll";
    [StructLayout(LayoutKind.Sequential)]
    struct Coord
    {
        public short x, y;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct Screen
    {
        public Coord size, cursor;
        public short attrs, left, top, right, bottom;
        public Coord max;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct Startup
    {
        public int cb;
        public IntPtr reserved, desktop, title;
        public int x, y, width, height, xChars, yChars, fill, flags;
        public short show, cbReserved;
        public IntPtr data, input, output, error, attrs;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct ProcessInfo
    {
        public IntPtr process, thread;
        public int pid, tid;
    }
    [DllImport(K)]
    static extern IntPtr GetStdHandle(int id);
    [DllImport(K, CharSet = CharSet.Unicode, SetLastError = true)]
    static extern IntPtr CreateFileW(string path, uint access, uint share, IntPtr security, uint disposition,
                                     uint flags, IntPtr template);
    [DllImport(K, SetLastError = true)]
    static extern bool GetConsoleMode(IntPtr h, out uint mode);
    [DllImport(K, SetLastError = true)]
    static extern bool SetConsoleMode(IntPtr h, uint mode);
    [DllImport(K, SetLastError = true)]
    static extern bool GetConsoleScreenBufferInfo(IntPtr h, out Screen info);
    [DllImport(K)]
    static extern uint GetConsoleOutputCP();
    [DllImport(K, SetLastError = true)]
    static extern bool SetConsoleOutputCP(uint cp);
    [DllImport(K, SetLastError = true)]
    static extern bool CreatePipe(out IntPtr r, out IntPtr w, IntPtr security, int size);
    [DllImport(K)]
    static extern int CreatePseudoConsole(Coord size, IntPtr input, IntPtr output, uint flags, out IntPtr pc);
    [DllImport(K)]
    static extern int ResizePseudoConsole(IntPtr pc, Coord size);
    [DllImport(K)]
    static extern void ClosePseudoConsole(IntPtr pc);
    [DllImport(K)]
    static extern bool CloseHandle(IntPtr h);
    [DllImport(K)]
    static extern bool CancelIoEx(IntPtr h, IntPtr overlapped);
    [DllImport(K, SetLastError = true)]
    static extern bool InitializeProcThreadAttributeList(IntPtr list, int count, int flags, ref IntPtr size);
    [DllImport(K, SetLastError = true)]
    static extern bool UpdateProcThreadAttribute(IntPtr list, uint flags, IntPtr attr, IntPtr value,
                                                 IntPtr size, IntPtr prev, IntPtr ret);
    [DllImport(K)]
    static extern void DeleteProcThreadAttributeList(IntPtr list);
    [DllImport(K, CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool CreateProcessW(string exe, StringBuilder args, IntPtr pa, IntPtr ta, bool inherit,
                                      uint flags, IntPtr env, string cwd, ref Startup si, out ProcessInfo pi);
    [DllImport(K, SetLastError = true)]
    static extern uint WaitForSingleObject(IntPtr h, uint ms);
    [DllImport(K, SetLastError = true)]
    static extern bool GetExitCodeProcess(IntPtr h, out int code);
    [DllImport(K, SetLastError = true)]
    static extern bool ReadConsoleW(IntPtr file, [Out] byte[] bytes, int count, out int n, IntPtr ctrl);
    [DllImport(K)]
    static extern bool ReadFile(IntPtr file, [Out] byte[] bytes, int count, out int n, IntPtr ov);
    [DllImport(K)]
    static extern bool WriteFile(IntPtr file, byte[] bytes, int count, out int n, IntPtr ov);

    static readonly IntPtr Nil = IntPtr.Zero;
    static void Check(bool success)
    {
        if (!success)
            throw new Win32Exception(Marshal.GetLastWin32Error());
    }
    static void Drop(ref IntPtr handle)
    {
        if (handle != Nil)
        {
            CloseHandle(handle);
            handle = Nil;
        }
    }
    IntPtr input, output = GetStdHandle(-11), send, receive;
    volatile bool stopping;
    Coord Size()
    {
        Screen s;
        Check(GetConsoleScreenBufferInfo(output, out s));
        return new Coord { x = (short)(s.right - s.left + 1), y = (short)(s.bottom - s.top + 1) };
    }
    static bool Write(IntPtr h, byte[] data, int len)
    {
        int n;
        while (len > 0)
        {
            if (!WriteFile(h, data, len, out n, Nil) || n <= 0)
                return false;
            len -= n;
            if (len > 0)
                Buffer.BlockCopy(data, n, data, 0, len);
        }
        return true;
    }
    void Input()
    {
        var b = new byte[8192];
        var utf8 = new byte[16384];
        var encoder = Encoding.UTF8.GetEncoder();
        var chars = new char[4096];
        int n;
        while (!stopping)
        {
            // Blocking permanently in ReadConsoleW would consume the first keystroke
            // after Codex exits. Wait for console input before starting a read.
            uint ready = WaitForSingleObject(input, 50);
            if (ready == Timeout)
                continue;
            if (ready != 0 || stopping)
                break;
            var ok = ReadConsoleW(input, b, 4096, out n, Nil);
            if (!ok || n == 0 || stopping)
                break;

            Buffer.BlockCopy(b, 0, chars, 0, n * 2);
            int k = encoder.GetBytes(chars, 0, n, utf8, 0, false);
            if (!Write(send, utf8, k))
                break;
        }
    }
    // With no OSC palette response, Codex draws its own borders and shaded prompts.
    static readonly byte[][] queries = { Encoding.ASCII.GetBytes("\x1b]10;?\x1b\\"),
                                         Encoding.ASCII.GetBytes("\x1b]11;?\x1b\\"),
                                         Encoding.ASCII.GetBytes("\x1b]10;?\a"),
                                         Encoding.ASCII.GetBytes("\x1b]11;?\a") };
    void Output()
    {
        // Retain a possible partial query between reads. Pass all other bytes unchanged.
        var b = new byte[32768];
        var dst = new byte[b.Length + 16];
        int n, tail = 0;
        while (ReadFile(receive, b, b.Length, out n, Nil) && n > 0)
        {
            Buffer.BlockCopy(b, 0, dst, tail, n);
            int end = tail + n, i = 0, j = 0;
            while (i < end)
            {
                if (dst[i] != 27)
                {
                    dst[j++] = dst[i++];
                    continue;
                }
                bool match = false, partial = false;
                foreach (var q in queries)
                {
                    int k = 0;
                    while (k < q.Length && i + k < end && q[k] == dst[i + k])
                        k++;
                    if (k == q.Length)
                    {
                        i += k;
                        match = true;
                        break;
                    }
                    if (i + k == end)
                        partial = true;
                }
                if (match)
                    continue;
                if (partial)
                    break;
                dst[j++] = dst[i++];
            }
            if (!Write(output, dst, j))
                break;
            tail = end - i;
            if (tail > 0)
                Buffer.BlockCopy(dst, i, dst, 0, tail);
        }
        if (tail > 0)
            Write(output, dst, tail);
    }
    // Standard Windows quoting, including quotes and trailing backslashes.
    static string Quote(string s)
    {
        var b = new StringBuilder("\"");
        int slashes = 0;
        foreach (char c in s)
        {
            if (c == '\\')
            {
                slashes++;
                continue;
            }
            b.Append('\\', c == '"' ? slashes * 2 + 1 : slashes).Append(c);
            slashes = 0;
        }
        return b.Append('\\', slashes * 2).Append('"').ToString();
    }
    public int Run(string exe, string[] args, string cwd)
    {
        // A cancelled read on PowerShell's shared stdin can swallow the first
        // keystrokes of the next session. Own a separate handle for each run.
        const uint readWrite = 0xc0000000, shareReadWrite = 3, openExisting = 3;
        input = CreateFileW("CONIN$", readWrite, shareReadWrite, Nil, openExisting, 0, Nil);
        Check(input != new IntPtr(-1));
        try
        {
            stopping = false;
            return RunSession(exe, args, cwd);
        }
        finally
        {
            Drop(ref input);
        }
    }
    int RunSession(string exe, string[] args, string cwd)
    {
        var line = new StringBuilder(Quote(exe));
        foreach (string arg in args)
            line.Append(' ').Append(Quote(arg));
        uint im, om, cp = GetConsoleOutputCP();
        Check(GetConsoleMode(input, out im));
        Check(GetConsoleMode(output, out om));
        IntPtr r = Nil, w = Nil, pc = Nil, mem = Nil;
        var si = new Startup();
        var pi = new ProcessInfo();
        Thread reader = null, writer = null;
        try
        {
            var size = Size();
            Check(SetConsoleOutputCP(65001));
            Check(SetConsoleMode(output, om | ProcessedOutput | VtOutput));
            Check(SetConsoleMode(input, VtInput | ExtendedFlags));
            Check(CreatePipe(out r, out send, Nil, 0));
            Check(CreatePipe(out receive, out w, Nil, 0));
            Marshal.ThrowExceptionForHR(CreatePseudoConsole(size, r, w, 0, out pc));
            Drop(ref r);
            Drop(ref w);
            reader = new Thread(Output) { IsBackground = true };
            reader.Start();
            IntPtr count = Nil;
            InitializeProcThreadAttributeList(Nil, 1, 0, ref count);
            mem = Marshal.AllocHGlobal(count);
            Check(InitializeProcThreadAttributeList(mem, 1, 0, ref count));
            si.attrs = mem;
            si.cb = Marshal.SizeOf(si);
            Check(UpdateProcThreadAttribute(mem, 0, (IntPtr)PseudoConsoleAttribute, pc, (IntPtr)IntPtr.Size,
                                            Nil, Nil));
            Check(CreateProcessW(exe, line, Nil, Nil, false, ExtendedStartupInfo, Nil, cwd, ref si, out pi));
            writer = new Thread(Input) { IsBackground = true };
            writer.Start();
            for (;;)
            {
                uint status = WaitForSingleObject(pi.process, 120);
                if (status == 0)
                    break;
                Check(status == Timeout);
                var next = Size();
                if ((next.x != size.x || next.y != size.y) && next.x > 0 && next.y > 0 &&
                    ResizePseudoConsole(pc, next) == 0)
                    size = next;
            }
            int code;
            Check(GetExitCodeProcess(pi.process, out code));
            return code;
        }
        finally
        {
            stopping = true;
            Drop(ref pi.thread);
            Drop(ref pi.process);
            if (si.attrs != Nil)
                DeleteProcThreadAttributeList(si.attrs);
            if (mem != Nil)
                Marshal.FreeHGlobal(mem);
            Drop(ref r);
            Drop(ref w);
            if (writer != null)
            {
                while (writer.IsAlive)
                {
                    CancelIoEx(input, Nil);
                    CancelIoEx(send, Nil);
                    writer.Join(30);
                }
            }
            Drop(ref send);
            if (pc != Nil)
                ClosePseudoConsole(pc);
            if (reader != null && reader.IsAlive)
                reader.Join();
            Drop(ref receive);
            SetConsoleOutputCP(cp);
            SetConsoleMode(input, im);
            SetConsoleMode(output, om);
        }
    }
}
}
