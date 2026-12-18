using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

/// C entry points for NSPiOS: the same arguments the dmsh_xlate executable takes (without the program name).
static unsafe class NSPiOSXlateExports
{
    static bool s_console;
    static readonly object s_init = new object();
    static readonly UTF8Encoding s_utf8 = new UTF8Encoding(false);
    static readonly AsyncLocal<TextWriter> s_out = new AsyncLocal<TextWriter>();
    static readonly AsyncLocal<TextWriter> s_err = new AsyncLocal<TextWriter>();

    /// On iOS, .NET sends Console output to NSLog (with a timestamp prefix). The packer reads the translator's plain
    /// stdout/stderr: Console goes to a writer that follows the current call (its own descriptors, so several calls can
    /// run at the same time on different threads), else straight to file descriptors 1 and 2.
    static void PlainConsole()
    {
        lock (s_init)
        {
            if (s_console) return;
            s_console = true;
            var fd1 = new StreamWriter(new FdStream(1), s_utf8) { AutoFlush = true };
            var fd2 = new StreamWriter(new FdStream(2), s_utf8) { AutoFlush = true };
            Console.SetOut(new RoutingWriter(() => s_out.Value ?? fd1));
            Console.SetError(new RoutingWriter(() => s_err.Value ?? fd2));
        }
    }

    static int Invoke(int argc, byte** argv)
    {
        var args = new string[argc];
        for (int i = 0; i < argc; i++) args[i] = Marshal.PtrToStringUTF8((IntPtr)argv[i]) ?? "";
        try
        {
            int rc = SwshXlate.Main(args);
            Console.Out.Flush(); Console.Error.Flush();
            return rc;
        }
        catch (Exception e)
        {
            Console.Error.WriteLine("[RED] dmsh_xlate: " + e.GetType().Name + ": " + e.Message);
            Console.Error.Flush();
            return 70;
        }
    }

    [UnmanagedCallersOnly(EntryPoint = "nspios_dmsh_xlate_main")]
    static int Run(int argc, byte** argv)
    {
        PlainConsole();
        return Invoke(argc, argv);
    }

    /// Like nspios_dmsh_xlate_main, but this call's output goes to the given descriptors: calls can run in parallel.
    [UnmanagedCallersOnly(EntryPoint = "nspios_dmsh_xlate_run")]
    static int RunTo(int argc, byte** argv, int outFd, int errFd)
    {
        PlainConsole();
        var o = new StreamWriter(new FdStream(outFd), s_utf8) { AutoFlush = true };
        var e = new StreamWriter(new FdStream(errFd), s_utf8) { AutoFlush = true };
        s_out.Value = o; s_err.Value = e;
        try { return Invoke(argc, argv); }
        finally { s_out.Value = null; s_err.Value = null; o.Flush(); e.Flush(); }
    }
}

/// Console writer that hands every write to the writer of the current call.
sealed class RoutingWriter : TextWriter
{
    readonly Func<TextWriter> _target;
    public RoutingWriter(Func<TextWriter> target) { _target = target; }
    public override Encoding Encoding => Encoding.UTF8;
    public override void Write(char value) => _target().Write(value);
    public override void Write(char[] buffer, int index, int count) => _target().Write(buffer, index, count);
    public override void Write(ReadOnlySpan<char> buffer) => _target().Write(buffer);
    public override void Write(string value) => _target().Write(value);
    public override void WriteLine(string value) => _target().WriteLine(value);
    public override void WriteLine() => _target().WriteLine();
    public override void Flush() => _target().Flush();
}

/// Write-only stream on a raw file descriptor (write(2)); no position of its own, so the descriptor may be redirected
/// between calls.
sealed unsafe class FdStream : Stream
{
    readonly int _fd;
    public FdStream(int fd) { _fd = fd; }

    [DllImport("/usr/lib/libSystem.B.dylib", EntryPoint = "write")]
    static extern nint SysWrite(int fd, byte* buffer, nint count);

    public override void Write(byte[] buffer, int offset, int count) => Write(new ReadOnlySpan<byte>(buffer, offset, count));

    public override void Write(ReadOnlySpan<byte> data)
    {
        fixed (byte* start = data)
        {
            byte* p = start;
            nint left = data.Length;
            while (left > 0)
            {
                nint n = SysWrite(_fd, p, left);
                if (n <= 0) return;
                p += n;
                left -= n;
            }
        }
    }

    public override bool CanRead => false;
    public override bool CanSeek => false;
    public override bool CanWrite => true;
    public override long Length => throw new NotSupportedException();
    public override long Position { get => throw new NotSupportedException(); set => throw new NotSupportedException(); }
    public override void Flush() { }
    public override int Read(byte[] buffer, int offset, int count) => throw new NotSupportedException();
    public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();
    public override void SetLength(long value) => throw new NotSupportedException();
}
