// aistvm-monitor: endpoint /metrics nhẹ cho bot AISTVM đọc qua Tailscale.
// Chỉ dùng mscorlib + System.dll để biên dịch được bằng csc.exe của .NET Framework
// (csc trong image GitHub chỉ có C# 5, không string interpolation).
// Dùng: aistvm-monitor.exe <ip-tailscale> <port>
using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Net;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

internal static class Monitor
{
    [StructLayout(LayoutKind.Sequential)]
    private struct FileTime
    {
        public uint Low;
        public uint High;

        public ulong Value
        {
            get { return ((ulong)High << 32) | Low; }
        }
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct MemoryStatus
    {
        public uint Length;
        public uint MemoryLoad;
        public ulong TotalPhys;
        public ulong AvailPhys;
        public ulong TotalPageFile;
        public ulong AvailPageFile;
        public ulong TotalVirtual;
        public ulong AvailVirtual;
        public ulong AvailExtendedVirtual;
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetSystemTimes(out FileTime idle, out FileTime kernel, out FileTime user);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GlobalMemoryStatusEx(ref MemoryStatus status);

    private static readonly object Sync = new object();
    private static double _cpuPercent;
    private static bool _sampling = true;

    private static void SampleCpu()
    {
        FileTime idle, kernel, user;
        if (!GetSystemTimes(out idle, out kernel, out user))
        {
            return;
        }

        ulong prevIdle = idle.Value;
        ulong prevKernel = kernel.Value;
        ulong prevUser = user.Value;
        while (_sampling)
        {
            Thread.Sleep(1000);
            FileTime idle2, kernel2, user2;
            if (!GetSystemTimes(out idle2, out kernel2, out user2))
            {
                continue;
            }

            ulong idleDelta = idle2.Value - prevIdle;
            ulong totalDelta = (kernel2.Value - prevKernel) + (user2.Value - prevUser);
            prevIdle = idle2.Value;
            prevKernel = kernel2.Value;
            prevUser = user2.Value;
            if (totalDelta == 0)
            {
                continue;
            }

            double busy = 100.0 * (double)(totalDelta - Math.Min(idleDelta, totalDelta)) / (double)totalDelta;
            lock (Sync)
            {
                _cpuPercent = Math.Round(busy, 1);
            }
        }
    }

    private static double Gb(ulong bytes)
    {
        return Math.Round((double)bytes / 1073741824.0, 1);
    }

    private static string MetricsJson()
    {
        MemoryStatus status = new MemoryStatus();
        status.Length = (uint)Marshal.SizeOf(typeof(MemoryStatus));
        ulong totalRam = 0;
        ulong availRam = 0;
        if (GlobalMemoryStatusEx(ref status))
        {
            totalRam = status.TotalPhys;
            availRam = status.AvailPhys;
        }

        long freeDisk = 0;
        long totalDisk = 0;
        try
        {
            string root = Path.GetPathRoot(Environment.SystemDirectory);
            DriveInfo drive = new DriveInfo(root);
            freeDisk = drive.TotalFreeSpace;
            totalDisk = drive.TotalSize;
        }
        catch (Exception)
        {
            // Đĩa không đọc được: trả 0 để bot vẫn nhận được phản hồi hợp lệ.
        }

        double cpu;
        lock (Sync)
        {
            cpu = _cpuPercent;
        }

        double ramUsed = Gb(totalRam - Math.Min(availRam, totalRam));
        double ramTotal = Gb(totalRam);
        double diskFree = Gb((ulong)Math.Max(0, freeDisk));
        double diskTotal = Gb((ulong)Math.Max(0, totalDisk));
        double ramPercent = ramTotal <= 0 ? 0 : Math.Round(100.0 * ramUsed / ramTotal, 1);
        double diskPercent = diskTotal <= 0 ? 0 : Math.Round(100.0 * (diskTotal - diskFree) / diskTotal, 1);

        CultureInfo c = CultureInfo.InvariantCulture;
        StringBuilder json = new StringBuilder();
        json.Append('{');
        json.AppendFormat(c, "\"cpu_percent\":{0},", cpu.ToString("0.0", c));
        json.AppendFormat(c, "\"ram_used_gb\":{0},", ramUsed.ToString("0.0", c));
        json.AppendFormat(c, "\"ram_total_gb\":{0},", ramTotal.ToString("0.0", c));
        json.AppendFormat(c, "\"ram_percent\":{0},", ramPercent.ToString("0.0", c));
        json.AppendFormat(c, "\"disk_free_gb\":{0},", diskFree.ToString("0.0", c));
        json.AppendFormat(c, "\"disk_total_gb\":{0},", diskTotal.ToString("0.0", c));
        json.AppendFormat(c, "\"disk_percent\":{0},", diskPercent.ToString("0.0", c));
        json.AppendFormat(c, "\"uptime_seconds\":{0},", (long)(Environment.TickCount / 1000));
        json.AppendFormat(c, "\"timestamp\":\"{0}\"", DateTime.UtcNow.ToString("o", c));
        json.Append('}');
        return json.ToString();
    }

    private static void Reply(HttpListenerContext context, int code, string body, string contentType)
    {
        byte[] data = Encoding.UTF8.GetBytes(body);
        context.Response.StatusCode = code;
        context.Response.ContentType = contentType;
        context.Response.ContentLength64 = data.Length;
        context.Response.OutputStream.Write(data, 0, data.Length);
        context.Response.OutputStream.Close();
    }

    public static int Main(string[] args)
    {
        if (args.Length < 2)
        {
            Console.Error.WriteLine("usage: aistvm-monitor <ip> <port>");
            return 2;
        }

        string host = args[0];
        int port;
        if (!int.TryParse(args[1], NumberStyles.Integer, CultureInfo.InvariantCulture, out port))
        {
            Console.Error.WriteLine("port không hợp lệ");
            return 2;
        }

        Thread sampler = new Thread(SampleCpu);
        sampler.IsBackground = true;
        sampler.Start();
        Thread.Sleep(1200); // lấy mẫu CPU đầu tiên trước khi phục vụ request

        HttpListener listener = new HttpListener();
        string prefix = String.Format(CultureInfo.InvariantCulture, "http://{0}:{1}/", host, port);
        listener.Prefixes.Add(prefix);
        try
        {
            listener.Start();
        }
        catch (Exception exc)
        {
            Console.Error.WriteLine("không mở được " + prefix + ": " + exc.Message);
            return 1;
        }

        Console.WriteLine("aistvm-monitor nghe tại " + prefix);
        while (true)
        {
            HttpListenerContext context;
            try
            {
                context = listener.GetContext();
            }
            catch (Exception)
            {
                break;
            }

            try
            {
                string path = context.Request.Url.AbsolutePath.TrimEnd('/');
                if (path == "/metrics")
                {
                    Reply(context, 200, MetricsJson(), "application/json; charset=utf-8");
                }
                else if (path == "" || path == "/healthz")
                {
                    Reply(context, 200, "ok", "text/plain; charset=utf-8");
                }
                else
                {
                    Reply(context, 404, "not found", "text/plain; charset=utf-8");
                }
            }
            catch (Exception)
            {
                // Một request lỗi không được làm chết agent.
            }
        }

        _sampling = false;
        try
        {
            listener.Stop();
        }
        catch (Exception)
        {
        }

        return 0;
    }
}
