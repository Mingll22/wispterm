using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;

public static class WispTermPreviewWindows
{
    private static readonly IntPtr Icon = new IntPtr(3);       // RT_ICON
    private static readonly IntPtr IconGroup = new IntPtr(14); // RT_GROUP_ICON
    private static readonly IntPtr MainIcon = new IntPtr(1);
    private const ushort PreviewImage = 12001;

    private delegate bool EnumLanguage(IntPtr module, IntPtr type, IntPtr name, ushort language, IntPtr param);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr LoadLibraryEx(string name, IntPtr file, uint flags);

    [DllImport("kernel32.dll")]
    private static extern bool FreeLibrary(IntPtr module);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool EnumResourceLanguages(IntPtr module, IntPtr type, IntPtr name, EnumLanguage func, IntPtr param);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr BeginUpdateResource(string name, bool deleteExisting);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool UpdateResource(IntPtr update, IntPtr type, IntPtr name, ushort language, byte[] data, uint length);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool EndUpdateResource(IntPtr update, bool discard);

    [StructLayout(LayoutKind.Sequential)]
    private struct StartupInfo
    {
        public uint Size;
        public IntPtr Reserved, Desktop, Title;
        public uint X, Y, Width, Height, Columns, Rows, Fill, Flags;
        public ushort ShowWindow, ReservedSize;
        public IntPtr ReservedData, Input, Output, Error;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct ProcessInfo
    {
        public IntPtr Process, Thread;
        public uint ProcessId, ThreadId;
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool CreateProcess(string executable, StringBuilder command,
        IntPtr processAttributes, IntPtr threadAttributes, bool inheritHandles, uint creationFlags,
        IntPtr environment, string currentDirectory, ref StartupInfo start, out ProcessInfo info);

    [DllImport("kernel32.dll")]
    private static extern bool CloseHandle(IntPtr handle);

    public static uint StartMinimized(string executable, string config, string directory)
    {
        var start = new StartupInfo();
        start.Size = (uint)Marshal.SizeOf(typeof(StartupInfo));
        start.Flags = 1;      // STARTF_USESHOWWINDOW
        start.ShowWindow = 7; // SW_SHOWMINNOACTIVE
        var command = new StringBuilder("\"" + executable + "\" --config \"" + config + "\"");
        ProcessInfo info;
        const uint NoConsole = 0x08000000; // CREATE_NO_WINDOW
        if (!CreateProcess(executable, command, IntPtr.Zero, IntPtr.Zero, false,
            NoConsole, IntPtr.Zero, directory, ref start, out info))
            throw new Win32Exception();

        CloseHandle(info.Thread);
        CloseHandle(info.Process);
        return info.ProcessId;
    }

    private delegate bool EnumWindow(IntPtr hwnd, IntPtr param);

    [DllImport("user32.dll")]
    private static extern bool EnumWindows(EnumWindow visit, IntPtr param);

    [DllImport("user32.dll")]
    private static extern uint GetWindowThreadProcessId(IntPtr hwnd, out uint processId);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int GetClassName(IntPtr hwnd, StringBuilder name, int capacity);

    [DllImport("user32.dll")]
    private static extern bool IsWindowVisible(IntPtr hwnd);

    public static IntPtr FindPreviewWindow(uint previewProcessId)
    {
        return FindPreviewWindow(previewProcessId, false);
    }

    public static IntPtr FindPreviewWindow(uint previewProcessId, bool includeHidden)
    {
        var result = IntPtr.Zero;
        var name = new StringBuilder(64);
        EnumWindows((hwnd, ignored) =>
        {
            uint owner;
            GetWindowThreadProcessId(hwnd, out owner);
            if (owner != previewProcessId || (!includeHidden && !IsWindowVisible(hwnd))) return true;
            if (GetClassName(hwnd, name, name.Capacity) == 0 || name.ToString() != "WispTermWindowClass") return true;
            result = hwnd;
            return false;
        }, IntPtr.Zero);
        return result;
    }

    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool SetWindowText(IntPtr hwnd, string title);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool ShowWindowAsync(IntPtr hwnd, int command);

    public static void ApplyTaskbarLabel(IntPtr window, string title)
    {
        if (!SetWindowText(window, title)) throw new Win32Exception();
        const int ShowMinimizedNoActivate = 7;
        if (!IsWindowVisible(window) && !ShowWindowAsync(window, ShowMinimizedNoActivate))
            throw new Win32Exception();
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct WindowPlacement
    {
        public uint Length, Flags, ShowCommand;
        public int MinX, MinY, MaxX, MaxY, Left, Top, Right, Bottom;
    }

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool GetWindowPlacement(IntPtr hwnd, ref WindowPlacement placement);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool SetWindowPlacement(IntPtr hwnd, ref WindowPlacement placement);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool SetWindowPos(IntPtr hwnd, IntPtr after, int x, int y, int width, int height, uint flags);

    [DllImport("user32.dll")]
    private static extern bool IsIconic(IntPtr hwnd);

    [DllImport("user32.dll")]
    private static extern IntPtr SetThreadDpiAwarenessContext(IntPtr context);

    public static void ApplySavedSize(IntPtr window, int width, int height)
    {
        var oldContext = SetThreadDpiAwarenessContext(new IntPtr(-4)); // per-monitor DPI-aware v2
        try
        {
            if (IsIconic(window))
            {
                var placement = new WindowPlacement();
                placement.Length = (uint)Marshal.SizeOf(typeof(WindowPlacement));
                if (!GetWindowPlacement(window, ref placement)) throw new Win32Exception();
                placement.Right = placement.Left + width;
                placement.Bottom = placement.Top + height;
                placement.ShowCommand = 7; // SW_SHOWMINNOACTIVE
                if (!SetWindowPlacement(window, ref placement)) throw new Win32Exception();
            }
            else
            {
                const uint KeepPositionAndFocus = 0x16; // NOMOVE | NOZORDER | NOACTIVATE
                if (!SetWindowPos(window, IntPtr.Zero, 0, 0, width, height, KeepPositionAndFocus))
                    throw new Win32Exception();
            }
        }
        finally
        {
            if (oldContext != IntPtr.Zero) SetThreadDpiAwarenessContext(oldContext);
        }
    }

    public static void Apply(string executable, byte[] png, byte size)
    {
        var languages = new List<ushort>();
        IntPtr module = LoadLibraryEx(executable, IntPtr.Zero, 0x22); // data file + image resource
        if (module == IntPtr.Zero) throw new Win32Exception();
        try
        {
            EnumLanguage collect = (handle, type, name, language, param) => { languages.Add(language); return true; };
            if (!EnumResourceLanguages(module, IconGroup, MainIcon, collect, IntPtr.Zero))
                throw new Win32Exception();
        }
        finally { FreeLibrary(module); }

        byte[] directory;
        using (var stream = new MemoryStream())
        using (var writer = new BinaryWriter(stream))
        {
            writer.Write((ushort)0); // reserved
            writer.Write((ushort)1); // icon group
            writer.Write((ushort)1); // one frame
            writer.Write(size);
            writer.Write(size);
            writer.Write((ushort)0); // color count and reserved
            writer.Write((ushort)1); // planes
            writer.Write((ushort)32);
            writer.Write((uint)png.Length);
            writer.Write(PreviewImage);
            directory = stream.ToArray();
        }

        IntPtr update = BeginUpdateResource(executable, false);
        if (update == IntPtr.Zero) throw new Win32Exception();
        bool complete = false;
        try
        {
            foreach (ushort language in languages)
            {
                if (!UpdateResource(update, Icon, new IntPtr(PreviewImage), language, png, (uint)png.Length))
                    throw new Win32Exception();
                if (!UpdateResource(update, IconGroup, MainIcon, language, directory, (uint)directory.Length))
                    throw new Win32Exception();
            }
            complete = true;
        }
        finally
        {
            if (!EndUpdateResource(update, !complete) && complete) throw new Win32Exception();
        }
    }
}
