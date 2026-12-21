$ErrorActionPreference = "Stop"

New-Item -ItemType Directory -Force -Path "src" | Out-Null

@'
<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <OutputType>WinExe</OutputType>
    <TargetFramework>net8.0-windows</TargetFramework>
    <UseWindowsForms>true</UseWindowsForms>
    <ImplicitUsings>enable</ImplicitUsings>
    <Nullable>disable</Nullable>
    <AllowUnsafeBlocks>true</AllowUnsafeBlocks>
    <AssemblyName>HypershotLite</AssemblyName>
  </PropertyGroup>
</Project>
'@ | Set-Content "src/HypershotLite.csproj" -Encoding UTF8

@'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Linq;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Windows.Forms;

internal static class Program
{
    [STAThread]
    private static void Main()
    {
        Application.SetHighDpiMode(HighDpiMode.PerMonitorV2);
        Application.EnableVisualStyles();
        Application.SetCompatibleTextRenderingDefault(false);
        Application.Run(new MainForm());
    }
}

internal static class Native
{
    public const uint VmRead = 0x0010;
    public const uint QueryInformation = 0x0400;

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern IntPtr OpenProcess(
        uint access, bool inherit, int pid);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool ReadProcessMemory(
        IntPtr process,
        UIntPtr address,
        byte[] buffer,
        UIntPtr size,
        out UIntPtr read);

    [DllImport("kernel32.dll")]
    public static extern bool CloseHandle(IntPtr handle);

    [DllImport("user32.dll")]
    public static extern short GetAsyncKeyState(int key);

    [DllImport("user32.dll")]
    public static extern IntPtr GetForegroundWindow();

    [DllImport("user32.dll")]
    public static extern uint GetWindowThreadProcessId(
        IntPtr window, out uint pid);

    [DllImport("user32.dll")]
    public static extern bool GetClientRect(
        IntPtr window, out RECT rect);

    [DllImport("user32.dll")]
    public static extern bool ClientToScreen(
        IntPtr window, ref POINT point);

    [DllImport("user32.dll")]
    public static extern void mouse_event(
        uint flags, int dx, int dy, uint data, UIntPtr extra);

    [DllImport("user32.dll")]
    public static extern int GetWindowLong(
        IntPtr window, int index);

    [DllImport("user32.dll")]
    public static extern int SetWindowLong(
        IntPtr window, int index, int value);

    [StructLayout(LayoutKind.Sequential)]
    public struct RECT
    {
        public int Left;
        public int Top;
        public int Right;
        public int Bottom;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct POINT
    {
        public int X;
        public int Y;
    }

    public static bool IsRobloxForeground(uint pid)
    {
        IntPtr window = GetForegroundWindow();
        GetWindowThreadProcessId(window, out uint foregroundPid);
        return foregroundPid == pid;
    }
}

/*
    These are client-profile values, not permanent universal offsets.
    Roblox updates can require updated profiles.
*/
internal static class Offsets
{
    public const ulong Children = 0x70;
    public const ulong ClassDescriptor = 0x18;
    public const ulong ClassName = 0x08;
    public const ulong Name = 0x88;

    public const ulong LocalPlayer = 0x128;
    public const ulong Character = 0x348;
    public const ulong Team = 0x108;

    public const ulong Primitive = 0x150;
    public const ulong Position = 0x12C;

    public const ulong Health = 0x19C;
    public const ulong MaxHealth = 0x1BC;

    public const ulong CameraMatrix = 0x100;
    public const ulong CameraPosition = 0x124;
    public const ulong CameraFov = 0x160;
}

internal sealed class Memory : IDisposable
{
    private IntPtr handle;

    public bool Open(int pid)
    {
        handle = Native.OpenProcess(
            Native.VmRead | Native.QueryInformation,
            false,
            pid);

        return handle != IntPtr.Zero;
    }

    public byte[] Read(ulong address, int size)
    {
        if (address < 0x10000 || size <= 0 || size > 1048576)
            return null;

        byte[] bytes = new byte[size];

        if (!Native.ReadProcessMemory(
            handle,
            (UIntPtr)address,
            bytes,
            (UIntPtr)size,
            out UIntPtr count))
        {
            return null;
        }

        if ((int)count != size)
            Array.Resize(ref bytes, (int)count);

        return bytes;
    }

    public bool R<T>(ulong address, out T value)
        where T : unmanaged
    {
        unsafe
        {
            byte[] bytes = Read(address, sizeof(T));

            if (bytes == null || bytes.Length != sizeof(T))
            {
                value = default;
                return false;
            }

            value = MemoryMarshal.Read<T>(bytes);
            return true;
        }
    }

    public ulong Ptr(ulong address)
    {
        R(address, out ulong value);
        return value;
    }

    public static bool PointerOkay(ulong value)
    {
        return value >= 0x10000 &&
               value < 0x0000800000000000;
    }

    public string ReadString(ulong address)
    {
        if (!PointerOkay(address))
            return "";

        if (!R(address + 0x18, out ulong capacity) ||
            capacity > 4096)
            return "";

        if (!R(address + 0x10, out ulong length) ||
            length == 0 ||
            length > 160)
            return "";

        ulong characters = address;

        if (capacity >= 16)
        {
            characters = Ptr(address);

            if (!PointerOkay(characters))
                return "";
        }

        byte[] bytes = Read(characters, (int)length);

        if (bytes == null || bytes.Length != (int)length)
            return "";

        foreach (byte value in bytes)
        {
            if (value < 0x20 || value > 0x7E)
                return "";
        }

        return Encoding.ASCII.GetString(bytes);
    }

    public string Name(ulong instance)
    {
        return ReadString(Ptr(instance + Offsets.Name));
    }

    public string ClassName(ulong instance)
    {
        ulong descriptor = Ptr(
            instance + Offsets.ClassDescriptor);

        return ReadString(Ptr(
            descriptor + Offsets.ClassName));
    }

    public List<ulong> Children(ulong instance)
    {
        var result = new List<ulong>();

        ulong container = Ptr(instance + Offsets.Children);

        if (!PointerOkay(container))
            return result;

        ulong current = Ptr(container);
        ulong end = Ptr(container + 8);

        if (!PointerOkay(current) || end <= current)
            return result;

        ulong count = (end - current) / 0x10;

        if (count == 0 || count > 512)
            return result;

        for (ulong i = 0; i < count; i++)
        {
            ulong child = Ptr(current + i * 0x10);

            if (PointerOkay(child))
                result.Add(child);
        }

        return result;
    }

    public void Dispose()
    {
        if (handle != IntPtr.Zero)
        {
            Native.CloseHandle(handle);
            handle = IntPtr.Zero;
        }
    }
}

internal sealed class EnemyBox
{
    public RectangleF Bounds;
    public string Name;
    public float HealthFraction;
    public float Distance;
    public bool Target;
}

internal sealed class FrameData
{
    public readonly List<EnemyBox> Enemies = new();
    public Rectangle Window;
    public bool Valid;
}

internal sealed class Roblox : IDisposable
{
    public Process Game;
    public readonly Memory Memory = new();

    private ulong dataModel;
    private ulong workspace;
    private ulong players;
    private ulong localPlayer;
    private ulong camera;

    public void Attach()
    {
        Process found = Process.GetProcessesByName(
            "RobloxPlayerBeta").FirstOrDefault(p =>
        {
            try
            {
                return p.MainWindowHandle != IntPtr.Zero;
            }
            catch
            {
                return false;
            }
        });

        if (found == null)
        {
            throw new Exception(
                "Open normal Roblox Player and join Hypershot first.");
        }

        Game = found;

        if (!Memory.Open(found.Id))
        {
            throw new Exception(
                "Read access denied. Try running as administrator.");
        }

        ulong imageBase;

        try
        {
            imageBase = (ulong)found.MainModule.BaseAddress;
        }
        catch
        {
            throw new Exception(
                "Could not read Roblox's main module.");
        }

        ulong[] pointerCandidates =
        {
            0x67D7F60,
            0x68C8EA0,
            0x6CD8BD0,
            0x6D8D5E0,
            0x74C2AA8,
            0x77459C8,
            0x76A9978,
            0x7854F28
        };

        (ulong first, ulong second)[] chains =
        {
            (0x700, 0x1C0),
            (0x700, 0x1B8),
            (0x710, 0x1C0)
        };

        foreach (ulong candidate in pointerCandidates)
        {
            ulong visualEngine = Memory.Ptr(
                imageBase + candidate);

            if (!Memory.PointerOkay(visualEngine))
                continue;

            foreach (var chain in chains)
            {
                ulong fakeDataModel = Memory.Ptr(
                    visualEngine + chain.first);

                ulong model = Memory.Ptr(
                    fakeDataModel + chain.second);

                if (!ValidateModel(model))
                    continue;

                dataModel = model;
                break;
            }

            if (dataModel != 0)
                break;
        }

        if (dataModel == 0)
        {
            throw new Exception(
                "This Roblox version needs an offset update (DM1). " +
                "Nothing was modified.");
        }

        workspace = FindChild(
            dataModel, "Workspace", "Workspace");

        players = FindChild(
            dataModel, "Players", "Players");

        if (workspace == 0 || players == 0)
        {
            throw new Exception(
                "Roblox services could not be validated (DM2).");
        }

        localPlayer = Memory.Ptr(
            players + Offsets.LocalPlayer);

        if (!Memory.PointerOkay(localPlayer))
        {
            List<ulong> list = Memory.Children(players);

            if (list.Count != 0)
                localPlayer = list[0];
        }
    }

    private bool ValidateModel(ulong model)
    {
        if (!Memory.PointerOkay(model))
            return false;

        if (Memory.ClassName(model) != "DataModel")
            return false;

        return FindChild(model, "Players", "Players") != 0 &&
               FindChild(model, "Workspace", "Workspace") != 0;
    }

    private ulong FindChild(
        ulong parent,
        string className,
        string name)
    {
        foreach (ulong child in Memory.Children(parent))
        {
            if (Memory.ClassName(child) == className)
                return child;

            if (!string.IsNullOrEmpty(name) &&
                Memory.Name(child) == name)
                return child;
        }

        return 0;
    }

    private ulong FindNamedChild(ulong parent, string name)
    {
        foreach (ulong child in Memory.Children(parent))
        {
            if (Memory.Name(child) == name)
                return child;
        }

        return 0;
    }

    private ulong CharacterOf(ulong player, string playerName)
    {
        ulong character = Memory.Ptr(
            player + Offsets.Character);

        if (Memory.PointerOkay(character) &&
            Memory.Children(character).Count != 0)
            return character;

        return FindNamedChild(workspace, playerName);
    }

    private bool PartPosition(ulong part, out Vector3 position)
    {
        position = default;

        if (!Memory.PointerOkay(part))
            return false;

        ulong primitive = Memory.Ptr(
            part + Offsets.Primitive);

        if (!Memory.PointerOkay(primitive))
            return false;

        float x = 0;
        float y = 0;
        float z = 0;

        bool okay =
            Memory.R(primitive + Offsets.Position, out x) &&
            Memory.R(primitive + Offsets.Position + 4, out y) &&
            Memory.R(primitive + Offsets.Position + 8, out z);

        if (!okay ||
            !Finite(x) ||
            !Finite(y) ||
            !Finite(z) ||
            MathF.Abs(x) > 10000000 ||
            MathF.Abs(y) > 10000000 ||
            MathF.Abs(z) > 10000000)
            return false;

        position = new Vector3(x, y, z);
        return true;
    }

    private void UpdateCamera()
    {
        if (Memory.PointerOkay(camera))
            return;

        camera = FindChild(workspace, "Camera", "Camera");

        if (camera == 0)
            camera = FindNamedChild(workspace, "Camera");
    }

    private static bool WorldToScreen(
        Vector3 point,
        float[] matrix,
        Vector3 cameraPosition,
        float fov,
        int width,
        int height,
        out Vector2 result)
    {
        result = default;

        if (matrix == null || matrix.Length != 12)
            return false;

        Vector3 right = new(
            matrix[0], matrix[1], matrix[2]);

        Vector3 up = new(
            matrix[3], matrix[4], matrix[5]);

        Vector3 back = new(
            matrix[6], matrix[7], matrix[8]);

        Vector3 relative = point - cameraPosition;
        Vector3 forward = -back;
        float depth = Vector3.Dot(relative, forward);

        if (depth < 0.05f)
            return false;

        float tangent = MathF.Tan(
            fov * MathF.PI / 360.0f);

        if (tangent <= 0.001f)
            return false;

        float focal = height / (2.0f * tangent);

        float x = Vector3.Dot(relative, right);
        float y = Vector3.Dot(relative, up);

        result = new Vector2(
            width * 0.5f + x * focal / depth,
            height * 0.5f - y * focal / depth);

        return Finite(result.X) &&
               Finite(result.Y) &&
               result.X > -500 &&
               result.X < width + 500 &&
               result.Y > -500 &&
               result.Y < height + 500;
    }

    private float[] CameraMatrix()
    {
        float[] matrix = new float[12];

        for (int i = 0; i < matrix.Length; i++)
        {
            if (!Memory.R(
                camera + Offsets.CameraMatrix + (ulong)(i * 4),
                out matrix[i]))
                return null;
        }

        return matrix;
    }

    public FrameData ReadFrame(
        bool showEsp,
        bool teamCheck,
        float maximumDistance,
        out Vector2? aimPoint)
    {
        var frame = new FrameData();
        aimPoint = null;

        IntPtr window = Game.MainWindowHandle;

        if (window == IntPtr.Zero)
            return frame;

        if (!Native.GetClientRect(
            window, out Native.RECT client))
            return frame;

        int width = client.Right - client.Left;
        int height = client.Bottom - client.Top;

        var point = new Native.POINT
        {
            X = client.Left,
            Y = client.Top
        };

        if (!Native.ClientToScreen(window, ref point))
            return frame;

        frame.Window = new Rectangle(
            point.X, point.Y, width, height);

        if (width < 100 || height < 100)
            return frame;

        UpdateCamera();

        if (!Memory.PointerOkay(camera))
            return frame;

        float[] matrix = CameraMatrix();

        if (matrix == null)
        {
            camera = 0;
            return frame;
        }

        float cx = 0;
        float cy = 0;
        float cz = 0;

        bool cameraRead =
            Memory.R(
                camera + Offsets.CameraPosition,
                out cx) &&
            Memory.R(
                camera + Offsets.CameraPosition + 4,
                out cy) &&
            Memory.R(
                camera + Offsets.CameraPosition + 8,
                out cz);

        if (!cameraRead)
            return frame;

        var cameraPosition = new Vector3(cx, cy, cz);

        float fov;

        if (!Memory.R(
            camera + Offsets.CameraFov,
            out fov) ||
            fov < 10 ||
            fov > 170)
            fov = 70;

        ulong localTeam = Memory.Ptr(
            localPlayer + Offsets.Team);

        float bestAimDistance = float.MaxValue;

        foreach (ulong player in
            Memory.Children(players).Take(48))
        {
            if (player == localPlayer)
                continue;

            string name = Memory.Name(player);

            if (string.IsNullOrWhiteSpace(name))
                continue;

            if (teamCheck && localTeam != 0)
            {
                ulong team = Memory.Ptr(
                    player + Offsets.Team);

                if (team != 0 && team == localTeam)
                    continue;
            }

            ulong character = CharacterOf(player, name);

            if (character == 0)
                continue;

            ulong head = FindNamedChild(character, "Head");
            ulong root = FindNamedChild(
                character, "HumanoidRootPart");

            if (root == 0)
                root = FindNamedChild(character, "Torso");

            ulong humanoid = FindChild(
                character, "Humanoid", "");

            if (head == 0 || root == 0)
                continue;

            if (!PartPosition(root, out Vector3 rootPosition) ||
                !PartPosition(head, out Vector3 headPosition))
                continue;

            float distance = Vector3.Distance(
                cameraPosition, rootPosition);

            if (distance > maximumDistance)
                continue;

            float health = 100;
            float maximumHealth = 100;

            if (humanoid != 0)
            {
                Memory.R(
                    humanoid + Offsets.Health,
                    out health);

                Memory.R(
                    humanoid + Offsets.MaxHealth,
                    out maximumHealth);
            }

            if (!Finite(health) || health <= 0)
                continue;

            if (!Finite(maximumHealth) || maximumHealth <= 0)
                maximumHealth = 100;

            if (!WorldToScreen(
                headPosition,
                matrix,
                cameraPosition,
                fov,
                width,
                height,
                out Vector2 headScreen))
                continue;

            if (!WorldToScreen(
                rootPosition,
                matrix,
                cameraPosition,
                fov,
                width,
                height,
                out Vector2 rootScreen))
                continue;

            Vector2 crosshair = new(
                width * 0.5f,
                height * 0.5f);

            float aimDistance =
                Vector2.Distance(headScreen, crosshair);

            if (aimDistance < bestAimDistance)
            {
                bestAimDistance = aimDistance;
                aimPoint = headScreen;
            }

            if (!showEsp)
                continue;

            Vector3 topWorld =
                headPosition + new Vector3(0, 0.65f, 0);

            Vector3 bottomWorld =
                rootPosition - new Vector3(0, 2.8f, 0);

            if (!WorldToScreen(
                topWorld,
                matrix,
                cameraPosition,
                fov,
                width,
                height,
                out Vector2 top))
                continue;

            if (!WorldToScreen(
                bottomWorld,
                matrix,
                cameraPosition,
                fov,
                width,
                height,
                out Vector2 bottom))
                continue;

            float boxHeight = MathF.Abs(bottom.Y - top.Y);

            if (boxHeight < 12 || boxHeight > height * 2)
                continue;

            float boxWidth = Math.Clamp(
                boxHeight * 0.52f, 12, 180);

            float boxX = top.X - boxWidth * 0.5f;
            float boxY = Math.Min(top.Y, bottom.Y);

            frame.Enemies.Add(new EnemyBox
            {
                Bounds = new RectangleF(
                    boxX,
                    boxY,
                    boxWidth,
                    boxHeight),

                Name = name,

                HealthFraction = Math.Clamp(
                    health / maximumHealth, 0, 1),

                Distance = distance
            });
        }

        frame.Valid = true;
        return frame;
    }

    private static bool Finite(float value)
    {
        return !float.IsNaN(value) &&
               !float.IsInfinity(value);
    }

    public void Dispose()
    {
        Memory.Dispose();

        try
        {
            Game?.Dispose();
        }
        catch
        {
        }
    }
}

internal sealed class OverlayForm : Form
{
    private FrameData frame;
    private float aimFov;

    public OverlayForm()
    {
        FormBorderStyle = FormBorderStyle.None;
        ShowInTaskbar = false;
        StartPosition = FormStartPosition.Manual;
        BackColor = Color.FromArgb(1, 1, 1);
        TransparencyKey = BackColor;
        TopMost = true;
        DoubleBuffered = true;
    }

    protected override bool ShowWithoutActivation => true;

    protected override CreateParams CreateParams
    {
        get
        {
            const int WsExTransparent = 0x20;
            const int WsExToolWindow = 0x80;
            const int WsExLayered = 0x80000;
            const int WsExNoActivate = 0x08000000;

            CreateParams parameters = base.CreateParams;

            parameters.ExStyle |=
                WsExTransparent |
                WsExToolWindow |
                WsExLayered |
                WsExNoActivate;

            return parameters;
        }
    }

    public void UpdateFrame(
        FrameData value,
        bool showFov,
        float fov)
    {
        frame = value;
        aimFov = showFov ? fov : 0;

        if (value == null || value.Window.IsEmpty)
        {
            Visible = false;
            return;
        }

        if (Bounds != value.Window)
            Bounds = value.Window;

        if (!Visible)
        {
            Visible = true;

            Native.SetWindowLong(
                Handle,
                -20,
                Native.GetWindowLong(Handle, -20) | 0x20);
        }

        Invalidate();
    }

    protected override void OnPaint(PaintEventArgs e)
    {
        base.OnPaint(e);

        e.Graphics.SmoothingMode = SmoothingMode.AntiAlias;
        e.Graphics.Clear(BackColor);

        if (frame == null || !frame.Valid)
            return;

        using var outline = new Pen(Color.Black, 3);
        using var normal = new Pen(
            Color.FromArgb(105, 255, 145), 1.5f);

        using var target = new Pen(
            Color.FromArgb(255, 218, 90), 2);

        using var font = new Font(
            "Segoe UI", 9, FontStyle.Bold);

        using var nameBrush =
            new SolidBrush(Color.White);

        using var informationBrush =
            new SolidBrush(Color.Gainsboro);

        foreach (EnemyBox enemy in frame.Enemies)
        {
            RectangleF bounds = enemy.Bounds;

            e.Graphics.DrawRectangle(
                outline,
                bounds.X,
                bounds.Y,
                bounds.Width,
                bounds.Height);

            e.Graphics.DrawRectangle(
                enemy.Target ? target : normal,
                bounds.X,
                bounds.Y,
                bounds.Width,
                bounds.Height);

            SizeF nameSize = e.Graphics.MeasureString(
                enemy.Name, font);

            e.Graphics.DrawString(
                enemy.Name,
                font,
                nameBrush,
                bounds.X +
                    (bounds.Width - nameSize.Width) / 2,
                bounds.Y - nameSize.Height - 2);

            string information =
                $"{enemy.HealthFraction * 100:0}%  " +
                $"{enemy.Distance:0}m";

            e.Graphics.DrawString(
                information,
                font,
                informationBrush,
                bounds.X,
                bounds.Bottom + 2);

            float health = Math.Clamp(
                enemy.HealthFraction, 0, 1);

            float barHeight = bounds.Height * health;

            e.Graphics.FillRectangle(
                Brushes.DarkRed,
                bounds.X - 5,
                bounds.Y,
                2,
                bounds.Height);

            using var healthBrush = new SolidBrush(
                Color.FromArgb(
                    (int)(255 * (1 - health)),
                    (int)(220 * health),
                    70));

            e.Graphics.FillRectangle(
                healthBrush,
                bounds.X - 5,
                bounds.Bottom - barHeight,
                2,
                barHeight);
        }

        if (aimFov > 0)
        {
            using var circle = new Pen(
                Color.FromArgb(145, 255, 255, 255), 1);

            e.Graphics.DrawEllipse(
                circle,
                ClientSize.Width / 2f - aimFov,
                ClientSize.Height / 2f - aimFov,
                aimFov * 2,
                aimFov * 2);
        }
    }
}

internal sealed class MainForm : Form
{
    private readonly Label title = new();
    private readonly Label subtitle = new();
    private readonly Label status = new();
    private readonly Button action = new();
    private readonly CheckBox aim = new();
    private readonly CheckBox esp = new();
    private readonly CheckBox teams = new();
    private readonly NumericUpDown fov = new();
    private readonly NumericUpDown smoothing = new();
    private readonly NumericUpDown distance = new();
    private readonly TextBox log = new();
    private readonly Label help = new();

    private OverlayForm overlay;
    private Roblox roblox;
    private Thread worker;

    private volatile bool running;
    private volatile bool aimEnabled = true;
    private volatile bool espEnabled = true;
    private volatile bool teamCheck = true;

    private bool f1Down;
    private bool f2Down;
    private bool f3Down;

    private volatile int fovValue = 150;
    private volatile int smoothingValue = 6;
    private volatile int distanceValue = 650;

    public MainForm()
    {
        Text = "HypershotLite";
        ClientSize = new Size(570, 570);
        FormBorderStyle = FormBorderStyle.FixedSingle;
        MaximizeBox = false;
        StartPosition = FormStartPosition.CenterScreen;
        BackColor = Color.FromArgb(18, 20, 26);
    } || MathF.Abs(cz) > 1e7f)
                return frame;

            var cameraPosition = new Vector3(cx, cy, cz);
            float fov = Memory.R(camera + Offsets.CameraFov, out float f) && f > 10 && f <= 160 ? f : 70f;
            var localTeam = Memory.Ptr(localPlayer + Offsets.Team);
            var center = new Vector2(width * 0.5f, height * 0.5f);
            float best = float.MaxValue;
            string localName = Memory.Name(localPlayer);

            foreach (var player in Memory.Children(players).Take(48))
            {
                try
                {
                    if (player == localPlayer) continue;
                    string name = Memory.Name(player);
                    if (name.Length == 0 || (!string.IsNullOrEmpty(localName) && name == localName)) continue;

                    if (teamCheck && localTeam != 0 && Memory.Ptr(player + Offsets.Team) == localTeam) continue;
                    ulong character = CharacterOf(player, name);
                    if (character == 0) continue;

                    ulong head = FindChild(character, "Head", null);
                    if (head == 0) head = FindChild(character, "Head", "");
                    if (head == 0) head = FindNamed(character, "Head");
                    ulong h = FindNamed(character, "Humanoid");
                    ulong root = FindNamed(character, "HumanoidRootPart");
                    if (root == 0) root = FindNamed(character, "Torso");
                    if (head == 0 || root == 0) continue;

                    if (!PositionOf(head, out var hp) || !PositionOf(root, out var rp)) continue;
                    float playerDistance = Vector3.Distance(cameraPosition, rp);
                    if (playerDistance > maxDistance) continue;

                    float health = 100, maxHealth = 100;
                    if (h != 0) { Memory.R(h + Offsets.Health, out health); Memory.R(h + Offsets.MaxHealth, out maxHealth); }
                    if (!IsFinite(health) || health <= 0) continue;
                    if (!IsFinite(maxHealth) || maxHealth <= 0) maxHealth = 100;

                    if (!Project(hp, mat, cam, fov, width, height, out var screen)) continue;
                    float aimDistance = Vector2.Distance(screen, center);
                    if (aimDistance < best) { best = aimDistance; aimPoint = screen; TargetName = name; }

                    if (!esp) continue;
                    if (!Project(hp + new Vector3(0, .7f, 0), mat, cam, fov, width, height, out var top)) continue;
                    if (!Project(rp - new Vector3(0, 2.8f, 0), mat, cam, fov, width, height, out var bottom)) continue;
                    float bh = MathF.Abs(bottom.Y - top.Y);
                    if (bh < 12 || bh > height * 2) continue;
                    float bw = Math.Clamp(bh * .52f, 12, 180);
                    output.Enemies.Add(new EnemyBox
                    {
                        Bounds = new RectangleF(top.X - bw / 2, MathF.Min(top.Y, bottom.Y), bw, bh),
                        Name = name,
                        HealthFraction = Math.Clamp(health / maxHealth, 0, 1),
                        Distance = playerDistance
                    });
                }
                catch { }
            }

            output.Valid = true;
        }
        catch (Exception ex) { LastError = ex.Message; }
        return output;
    }

    public void Dispose()
    {
        Memory.Dispose();
        try { Game?.Dispose(); } catch { }
    }
}

internal sealed class OverlayForm : Form
{
    private FrameData frame;
    private float fov;

    public OverlayForm()
    {
        FormBorderStyle = FormBorderStyle.None;
        ShowInTaskbar = false;
        StartPosition = FormStartPosition.Manual;
        BackColor = Color.FromArgb(1, 1, 1);
        TransparencyKey = BackColor;
        TopMost = true;
        DoubleBuffered = true;
        Width = 100; Height = 100;
    }

    protected override bool ShowWithoutActivation => true;

    protected override CreateParams CreateParams
    {
        get
        {
            var p = base.CreateParams;
            p.ExStyle |= 0x20 | 0x80 | 0x80000 | 0x08000000;
            return p;
        }
    }

    public void RenderFrame(FrameData value, float fovPixels)
    {
        frame = value;
        fov = fovPixels;
        if (value == null || value.Window.IsEmpty) { Hide(); return; }
        if (Bounds != value.Window) Bounds = value.Window;
        if (!Visible) Show();
        Invalidate();
    }

    protected override void OnPaint(PaintEventArgs e)
    {
        e.Graphics.Clear(BackColor);
        e.Graphics.SmoothingMode = SmoothingMode.AntiAlias;
        if (frame == null || !frame.Valid) return;

        using var black = new Pen(Color.Black, 3);
        using var green = new Pen(Color.FromArgb(110, 255, 150), 1.5f);
        using var selected = new Pen(Color.FromArgb(255, 220, 85), 2);
        using var text = new Font("Segoe UI", 9, FontStyle.Bold);
        using var white = new SolidBrush(Color.White);

        foreach (var enemy in frame.Enemies)
        {
            var r = enemy.Bounds;
            var pen = enemy.Target ? selected : green;
            e.Graphics.DrawRectangle(black, r.X, r.Y, r.Width, r.Height);
            e.Graphics.DrawRectangle(pen, r.X, r.Y, r.Width, r.Height);
            var size = e.Graphics.MeasureString(enemy.Name, text);
            e.Graphics.DrawString(enemy.Name, text, white, r.X + (r.Width - size.Width) / 2, r.Y - size.Height - 2);
            e.Graphics.DrawString($"{enemy.HealthFraction * 100:0}%  {enemy.Distance:0}m", text, white, r.X, r.Bottom + 2);
            float health = Math.Clamp(enemy.HealthFraction, 0, 1);
            e.Graphics.FillRectangle(Brushes.DarkRed, r.X - 5, r.Y, 2, r.Height);
            using var hb = new SolidBrush(Color.FromArgb((int)(255 * (1-health)), (int)(220 * health), 70));
            e.Graphics.FillRectangle(hb, r.X - 5, r.Bottom - r.Height * health, 2, r.Height * health);
        }

        if (fov > 0)
        {
            using var circle = new Pen(Color.FromArgb(150, 255, 255, 255), 1);
            e.Graphics.DrawEllipse(circle, Width / 2f - fov, Height / 2f - fov, fov * 2, fov * 2);
        }
    }
}

internal sealed class MainForm : Form
{
    private readonly Button action = new();
    private readonly Label status = new();
    private readonly CheckBox aim = new();
    private readonly CheckBox esp = new();
    private readonly CheckBox teams = new();
    private readonly NumericUpDown fov = new();
    private readonly NumericUpDown smoothing = new();
    private readonly NumericUpDown distance = new();
    private readonly TextBox log = new();
    private OverlayForm overlay;
    private RobloxGame game;
    private Thread worker;
    private volatile bool running = false;
    private bool aimEnabled = true, espEnabled = true, teamsEnabled = true;
    private bool f1, f2, f3;

    public MainForm()
    {
        Text = "HypershotLite - Clean Build";
        ClientSize = new Size(570, 520);
        FormBorderStyle = FormBorderStyle.FixedSingle;
        MaximizeBox = false;
        BackColor = Color.FromArgb(18, 20, 26);
        ForeColor = Color.White;
        StartPosition = FormStartPosition.CenterScreen;
        Font = new Font("Segoe UI", 10);

        var title = new Label { Text = "HYPERSHOT LITE", Font = new Font("Segoe UI Semibold", 22), ForeColor = Color.FromArgb(110,255,165), AutoSize = true };
        title.SetBounds(28, 20, 450, 45);
        status.SetBounds(30, 90, 510, 40);
        status.Text = "Join Hypershot, then click LOAD.";

        action.SetBounds(30, 140, 510, 42);
        action.Text = "LOAD";
        action.BackColor = Color.FromArgb(45, 155, 95);
        action.FlatStyle = FlatStyle.Flat;
        action.Click += (_, _) => { if (running) Unload(); else LoadCheat(); };

        aim.SetBounds(32, 210, 330, 24); aim.Text = "Aim assist (hold right mouse)"; aim.Checked = true;
        esp.SetBounds(32, 242, 300, 24); esp.Text = "Enemy ESP"; esp.Checked = true;
        teams.SetBounds(32, 274, 300, 24); teams.Text = "Team check"; teams.Checked = true;
        aim.CheckedChanged += (_, _) => aimEnabled = aim.Checked;
        esp.CheckedChanged += (_, _) => espEnabled = esp.Checked;
        teams.CheckedChanged += (_, _) => teamsEnabled = teams.Checked;

        LabelSetting("Aim FOV", 32, 320);
        Number(fov, 30, 400, 150, 175, 315);
        LabelSetting("Smoothing", 32, 360);
        Number(smoothing, 1, 20, 6, 175, 355);
        LabelSetting("Distance", 32, 400);
        Number(distance, 50, 1500, 650, 175, 395);

        log.SetBounds(30, 445, 510, 50); log.Multiline = true; log.ReadOnly = true; log.BackColor = Color.FromArgb(8,10,14); log.ForeColor = Color.LightGray;
        log.Text = "F1 Aim  |  F2 ESP  |  F3 Teams  |  END disables both\r\nTest on an alternate account.";

        Controls.AddRange(new Control[] { title, status, action, aim, esp, teams, fov, smoothing, distance, log });
        FormClosing += (_, _) => { running = false; if (worker != null && worker != Thread.CurrentThread) worker.Join(1500); game?.Dispose(); };
    }

    private void LabelSetting(string text, int x, int y)
    {
        var label = new Label { Text = text, AutoSize = true, ForeColor = Color.Gainsboro };
        label.SetBounds(x, y, 140, 25); Controls.Add(label);
    }

    private void Number(NumericUpDown number, int min, int max, int value, int x, int y)
    {
        number.Minimum = min; number.Maximum = max; number.Value = value;
        number.BackColor = Color.FromArgb(35,38,47); number.ForeColor = Color.White;
        number.SetBounds(x, y, 110, 28);
    }

    private void LoadCheat()
    {
        try
        {
            Unload();
            game = new RobloxGame();
            foreach (var error in game.Attach()) log.AppendText(error + "\r\n");
            overlay = new OverlayForm(); overlay.Show();
            running = true;
            action.Text = "UNLOAD";
            status.Text = "Attached. Test ESP in a live match.";
            worker = new Thread(Worker) { IsBackground = true, Name = "HypershotLite" };
            worker.Start();
        }
        catch (Exception ex) { status.Text = ex.Message; log.AppendText(ex.Message + "\r\n"); running = false; }
    }

    private void Unload()
    {
        running = false;
        if (worker != null && worker != Thread.CurrentThread) worker.Join(1500);
        worker = null;
        game?.Dispose(); game = null;
        overlay?.Hide(); overlay?.Close(); overlay = null;
        action.Text = "LOAD";
        status.Text = "Unloaded.";
    }

    private void OnUi(Action work)
    {
        try { if (!IsDisposed && IsHandleCreated) BeginInvoke(work); } catch { }
    }
