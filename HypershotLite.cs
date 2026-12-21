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
        Application.Run(new LoaderForm());
    }
}

internal static class WinApi
{
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern IntPtr OpenProcess(
        uint access, bool inheritHandle, int processId);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool ReadProcessMemory(
        IntPtr process,
        UIntPtr address,
        byte[] buffer,
        UIntPtr size,
        out UIntPtr bytesRead);

    [DllImport("kernel32.dll")]
    public static extern bool CloseHandle(IntPtr handle);

    [DllImport("user32.dll")]
    public static extern short GetAsyncKeyState(int key);

    [DllImport("user32.dll")]
    public static extern IntPtr GetForegroundWindow();

    [DllImport("user32.dll")]
    public static extern uint GetWindowThreadProcessId(
        IntPtr window, out uint processId);

    [DllImport("user32.dll")]
    public static extern bool GetClientRect(
        IntPtr window, out RECT rectangle);

    [DllImport("user32.dll")]
    public static extern bool ClientToScreen(
        IntPtr window, ref POINT point);

    [DllImport("user32.dll")]
    public static extern void mouse_event(
        uint flags,
        int deltaX,
        int deltaY,
        uint data,
        UIntPtr extraInfo);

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

    public static bool RobloxIsFocused(uint processId)
    {
        GetWindowThreadProcessId(
            GetForegroundWindow(),
            out uint foregroundProcess);

        return foregroundProcess == processId;
    }
}

/*
    Roblox client-profile offsets.
    These can change after a Roblox update.
*/
internal static class Offset
{
    public const ulong Children = 0x70;
    public const ulong Name = 0x88;
    public const ulong ClassDescriptor = 0x18;
    public const ulong DescriptorName = 0x08;

    public const ulong LocalPlayer = 0x128;
    public const ulong Character = 0x348;
    public const ulong Team = 0x108;

    public const ulong Primitive = 0x150;
    public const ulong Position = 0x12C;

    public const ulong Health = 0x19C;
    public const ulong MaximumHealth = 0x1BC;

    public const ulong CameraMatrix = 0x100;
    public const ulong CameraPosition = 0x124;
    public const ulong CameraFov = 0x160;
}

internal sealed class ProcessMemory : IDisposable
{
    private IntPtr handle;

    public bool Open(int processId)
    {
        handle = WinApi.OpenProcess(
            0x0010 | 0x0400,
            false,
            processId);

        return handle != IntPtr.Zero;
    }

    public bool ReadBytes(
        ulong address,
        int size,
        out byte[] bytes)
    {
        bytes = null;

        if (address < 0x10000 ||
            size <= 0 ||
            size > 1048576)
            return false;

        bytes = new byte[size];

        if (!WinApi.ReadProcessMemory(
            handle,
            (UIntPtr)address,
            bytes,
            (UIntPtr)size,
            out UIntPtr count))
        {
            bytes = null;
            return false;
        }

        if ((int)count != size)
            Array.Resize(ref bytes, (int)count);

        return bytes.Length == size;
    }

    public bool Read<T>(
        ulong address,
        out T value)
        where T : unmanaged
    {
        unsafe
        {
            value = default;

            if (!ReadBytes(
                address,
                sizeof(T),
                out byte[] bytes))
                return false;

            value = MemoryMarshal.Read<T>(bytes);
            return true;
        }
    }

    public ulong Pointer(ulong address)
    {
        return Read(address, out ulong value)
            ? value
            : 0;
    }

    public static bool ValidPointer(ulong pointer)
    {
        return pointer >= 0x10000 &&
               pointer < 0x0000800000000000;
    }

    public string ReadString(ulong address)
    {
        if (!ValidPointer(address))
            return "";

        if (!Read(address + 0x10,
            out ulong length) ||
            length == 0 ||
            length > 160)
            return "";

        if (!Read(address + 0x18,
            out ulong capacity) ||
            capacity > 4096)
            return "";

        ulong characters = address;

        if (capacity >= 16)
        {
            characters = Pointer(address);

            if (!ValidPointer(characters))
                return "";
        }

        if (!ReadBytes(
            characters,
            (int)length,
            out byte[] bytes))
            return "";

        foreach (byte value in bytes)
        {
            if (value < 0x20 ||
                value > 0x7E)
                return "";
        }

        return Encoding.ASCII.GetString(bytes);
    }

    public string Name(ulong instance)
    {
        return ReadString(
            Pointer(instance + Offset.Name));
    }

    public string ClassName(ulong instance)
    {
        ulong descriptor = Pointer(
            instance + Offset.ClassDescriptor);

        return ReadString(
            Pointer(descriptor +
                Offset.DescriptorName));
    }

    public List<ulong> Children(ulong instance)
    {
        var children = new List<ulong>();

        ulong container = Pointer(
            instance + Offset.Children);

        if (!ValidPointer(container))
            return children;

        ulong current = Pointer(container);
        ulong end = Pointer(container + 8);

        if (!ValidPointer(current) ||
            end <= current)
            return children;

        ulong count = (end - current) / 0x10;

        if (count == 0 ||
            count > 512)
            return children;

        for (ulong index = 0;
            index < count;
            index++)
        {
            ulong child = Pointer(
                current + index * 0x10);

            if (ValidPointer(child))
                children.Add(child);
        }

        return children;
    }

    public void Dispose()
    {
        if (handle != IntPtr.Zero)
        {
            WinApi.CloseHandle(handle);
            handle = IntPtr.Zero;
        }
    }
}

internal sealed class EspPlayer
{
    public RectangleF Box;
    public string Name = "";
    public float Health = 1;
    public float Distance;
    public bool Selected;
}

internal sealed class EspFrame
{
    public Rectangle Window;
    public bool Valid;
    public readonly List<EspPlayer> Players = new();
}

internal sealed class RobloxReader : IDisposable
{
    public Process Game { get; private set; }
    public string LastProblem { get; private set; } = "";

    public readonly ProcessMemory Memory = new();

    private ulong dataModel;
    private ulong workspace;
    private ulong players;
    private ulong localPlayer;
    private ulong camera;

    public void Attach()
    {
        Process process = Process.GetProcessesByName(
            "RobloxPlayerBeta").FirstOrDefault(candidate =>
        {
            try
            {
                return candidate.MainWindowHandle != IntPtr.Zero;
            }
            catch
            {
                return false;
            }
        });

        if (process == null)
        {
            throw new Exception(
                "Open normal Roblox Player and join Hypershot first.");
        }

        Game = process;

        if (!Memory.Open(process.Id))
        {
            throw new Exception(
                "Could not read Roblox. Try running as administrator.");
        }

        ulong imageBase;

        try
        {
            imageBase = (ulong)process.MainModule.BaseAddress;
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
            ulong visualEngine = Memory.Pointer(
                imageBase + candidate);

            if (!ProcessMemory.ValidPointer(
                visualEngine))
                continue;

            foreach (var chain in chains)
            {
                ulong fakeDataModel = Memory.Pointer(
                    visualEngine + chain.first);

                ulong possibleModel = Memory.Pointer(
                    fakeDataModel + chain.second);

                if (ValidDataModel(possibleModel))
                {
                    dataModel = possibleModel;
                    break;
                }
            }

            if (dataModel != 0)
                break;
        }

        if (dataModel == 0)
        {
            throw new Exception(
                "DM1: this Roblox version needs current offsets.");
        }

        players = FindClass(dataModel, "Players");
        workspace = FindClass(dataModel, "Workspace");

        if (players == 0 || workspace == 0)
        {
            throw new Exception(
                "DM2: Roblox services could not be validated.");
        }

        localPlayer = Memory.Pointer(
            players + Offset.LocalPlayer);

        if (!ProcessMemory.ValidPointer(localPlayer))
        {
            var allPlayers = Memory.Children(players);

            if (allPlayers.Count != 0)
                localPlayer = allPlayers[0];
        }

        LastProblem = "Attached";
    }

    private bool ValidDataModel(ulong instance)
    {
        if (!ProcessMemory.ValidPointer(instance))
            return false;

        if (Memory.ClassName(instance) != "DataModel")
            return false;

        return FindClass(instance, "Players") != 0 &&
               FindClass(instance, "Workspace") != 0;
    }

    private ulong FindClass(ulong parent, string className)
    {
        foreach (ulong child in Memory.Children(parent))
        {
            if (Memory.ClassName(child) == className)
                return child;
        }

        return 0;
    }

    private ulong FindName(ulong parent, string name)
    {
        foreach (ulong child in Memory.Children(parent))
        {
            if (Memory.Name(child) == name)
                return child;
        }

        return 0;
    }

    private ulong CharacterFor(
        ulong player,
        string name)
    {
        ulong character = Memory.Pointer(
            player + Offset.Character);

        if (ProcessMemory.ValidPointer(character) &&
            Memory.Children(character).Count != 0)
            return character;

        return FindName(workspace, name);
    }

    private bool ReadPartPosition(
        ulong part,
        out Vector3 position)
    {
        position = default;

        ulong primitive = Memory.Pointer(
            part + Offset.Primitive);

        if (!ProcessMemory.ValidPointer(primitive))
            return false;

        float x = 0;
        float y = 0;
        float z = 0;

        bool readOkay =
            Memory.Read(
                primitive + Offset.Position,
                out x) &&
            Memory.Read(
                primitive + Offset.Position + 4,
                out y) &&
            Memory.Read(
                primitive + Offset.Position + 8,
                out z);

        if (!readOkay ||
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

    private float[] ReadCameraMatrix()
    {
        if (camera == 0)
            camera = FindClass(workspace, "Camera");

        if (camera == 0)
            camera = FindName(workspace, "Camera");

        if (camera == 0)
            return null;

        float[] matrix = new float[12];

        for (int index = 0;
            index < matrix.Length;
            index++)
        {
            if (!Memory.Read(
                camera +
                    Offset.CameraMatrix +
                    (ulong)(index * 4),
                out matrix[index]))
            {
                camera = 0;
                return null;
            }
        }

        return matrix;
    }

    private static bool Project(
        Vector3 point,
        float[] matrix,
        Vector3 cameraPosition,
        float fov,
        int width,
        int height,
        out Vector2 screen)
    {
        screen = default;

        var right = new Vector3(
            matrix[0],
            matrix[1],
            matrix[2]);

        var up = new Vector3(
            matrix[3],
            matrix[4],
            matrix[5]);

        var back = new Vector3(
            matrix[6],
            matrix[7],
            matrix[8]);

        Vector3 relative = point - cameraPosition;
        float depth = Vector3.Dot(relative, -back);

        if (depth <= 0.05f)
            return false;

        float tangent = MathF.Tan(
            fov * MathF.PI / 360.0f);

        if (tangent <= 0.001f)
            return false;

        float focal = height / (2.0f * tangent);

        float horizontal = Vector3.Dot(
            relative,
            right);

        float vertical = Vector3.Dot(
            relative,
            up);

        screen = new Vector2(
            width * 0.5f +
                horizontal * focal / depth,

            height * 0.5f -
                vertical * focal / depth);

        return Finite(screen.X) &&
               Finite(screen.Y) &&
               screen.X > -500 &&
               screen.X < width + 500 &&
               screen.Y > -500 &&
               screen.Y < height + 500;
    }

    public EspFrame ReadFrame(
        bool showEsp,
        bool teamCheck,
        float maximumDistance,
        out Vector2? aimPoint)
    {
        var frame = new EspFrame();
        aimPoint = null;

        try
        {
            IntPtr window = Game.MainWindowHandle;

            if (window == IntPtr.Zero ||
                !WinApi.GetClientRect(
                    window,
                    out WinApi.RECT client))
                return frame;

            int width = client.Right - client.Left;
            int height = client.Bottom - client.Top;

            var corner = new WinApi.POINT
            {
                X = client.Left,
                Y = client.Top
            };

            if (!WinApi.ClientToScreen(
                window,
                ref corner))
                return frame;

            frame.Window = new Rectangle(
                corner.X,
                corner.Y,
                width,
                height);

            if (width < 100 || height < 100)
                return frame;

            float[] matrix = ReadCameraMatrix();

            if (matrix == null)
                return frame;

            float cameraX = 0;
            float cameraY = 0;
            float cameraZ = 0;

            bool cameraOkay =
                Memory.Read(
                    camera + Offset.CameraPosition,
                    out cameraX) &&
                Memory.Read(
                    camera + Offset.CameraPosition + 4,
                    out cameraY) &&
                Memory.Read(
                    camera + Offset.CameraPosition + 8,
                    out cameraZ);

            if (!cameraOkay)
                return frame;

            if (!Finite(cameraX) ||
                !Finite(cameraY) ||
                !Finite(cameraZ))
                return frame;

            var cameraPosition = new Vector3(
                cameraX,
                cameraY,
                cameraZ);

            float fov = 70;

            if (!Memory.Read(
                camera + Offset.CameraFov,
                out fov) ||
                fov < 10 ||
                fov > 170)
                fov = 70;

            ulong localTeam = Memory.Pointer(
                localPlayer + Offset.Team);

            string localName = Memory.Name(
                localPlayer);

            var screenCenter = new Vector2(
                width * 0.5f,
                height * 0.5f);

            float nearest = float.MaxValue;
            string selectedName = "";

            foreach (ulong player in
                Memory.Children(players).Take(48))
            {
                try
                {
                    if (player == localPlayer)
                        continue;

                    string name = Memory.Name(player);

                    if (string.IsNullOrEmpty(name))
                        continue;

                    if (!string.IsNullOrEmpty(localName) &&
                        name == localName)
                        continue;

                    if (teamCheck &&
                        localTeam != 0 &&
                        Memory.Pointer(
                            player + Offset.Team) ==
                            localTeam)
                        continue;

                    ulong character = CharacterFor(
                        player,
                        name);

                    if (character == 0)
                        continue;

                    ulong head = FindClass(
                        character,
                        "Head");

                    if (head == 0)
                        head = FindName(
                            character,
                            "Head");

                    ulong root = FindName(
                        character,
                        "HumanoidRootPart");

                    if (root == 0)
                        root = FindName(
                            character,
                            "Torso");

                    if (head == 0 || root == 0)
                        continue;

                    if (!ReadPartPosition(
                        head,
                        out Vector3 headPosition) ||
                        !ReadPartPosition(
                            root,
                            out Vector3 rootPosition))
                        continue;

                    float playerDistance =
                        Vector3.Distance(
                            cameraPosition,
                            rootPosition);

                    if (playerDistance > maximumDistance)
                        continue;

                    float health = 100;
                    float maximumHealth = 100;

                    ulong humanoid = FindName(
                        character,
                        "Humanoid");

                    if (humanoid != 0)
                    {
                        Memory.Read(
                            humanoid + Offset.Health,
                            out health);

                        Memory.Read(
                            humanoid + Offset.MaximumHealth,
                            out maximumHealth);
                    }

                    if (!Finite(health) ||
                        health <= 0)
                        continue;

                    if (!Finite(maximumHealth) ||
                        maximumHealth <= 0)
                        maximumHealth = 100;

                    if (!Project(
                        headPosition,
                        matrix,
                        cameraPosition,
                        fov,
                        width,
                        height,
                        out Vector2 headScreen))
                        continue;

                    float aimDistance = Vector2.Distance(
                        headScreen,
                        screenCenter);

                    if (aimDistance < nearest)
                    {
                        nearest = aimDistance;
                        aimPoint = headScreen;
                        selectedName = name;
                    }

                    if (!showEsp)
                        continue;

                    Vector3 topWorld =
                        headPosition +
                        new Vector3(0, 0.7f, 0);

                    Vector3 bottomWorld =
                        rootPosition -
                        new Vector3(0, 2.8f, 0);

                    if (!Project(
                        topWorld,
                        matrix,
                        cameraPosition,
                        fov,
                        width,
                        height,
                        out Vector2 top) ||
                        !Project(
                            bottomWorld,
                            matrix,
                            cameraPosition,
                            fov,
                            width,
                            height,
                            out Vector2 bottom))
                        continue;

                    float boxHeight = MathF.Abs(
                        bottom.Y - top.Y);

                    if (boxHeight < 12 ||
                        boxHeight > height * 2)
                        continue;

                    float boxWidth = Math.Clamp(
                        boxHeight * 0.52f,
                        12,
                        180);

                    frame.Players.Add(new EspPlayer
                    {
                        Box = new RectangleF(
                            top.X - boxWidth * 0.5f,
                            MathF.Min(top.Y, bottom.Y),
                            boxWidth,
                            boxHeight),

                        Name = name,

                        Health = Math.Clamp(
                            health / maximumHealth,
                            0,
                            1),

                        Distance = playerDistance,

                        Selected = name == selectedName
                    });
                }
                catch
                {
                }
            }

            if (!string.IsNullOrEmpty(selectedName))
            {
                foreach (EnemyBoxSelection(
                    frame.Players,
                    selectedName))
                {
                }
            }

            frame.Valid = true;
            LastProblem = "Reading";
        }
        catch (Exception error)
        {
            LastProblem = error.Message;
        }

        return frame;
    }

    private static IEnumerable<bool> EnemyBoxSelection(
        List<EspPlayer> players,
        string selectedName)
    {
        foreach (EspPlayer player in players)
        {
            player.Selected = player.Name == selectedName;
            yield return true;
        }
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

internal sealed class EspOverlay : Form
{
    private EspFrame frame;
    private float aimFov;

    public EspOverlay()
    {
        FormBorderStyle = FormBorderStyle.None;
        StartPosition = FormStartPosition.Manual;
        ShowInTaskbar = false;
        TopMost = true;
        DoubleBuffered = true;

        BackColor = Color.FromArgb(1, 1, 1);
        TransparencyKey = BackColor;

        Width = 100;
        Height = 100;
    }

    protected override bool ShowWithoutActivation => true;

    protected override CreateParams CreateParams
    {
        get
        {
            CreateParams parameters = base.CreateParams;

            parameters.ExStyle |=
                0x00000020 |
                0x00000080 |
                0x00080000 |
                0x08000000;

            return parameters;
        }
    }

    public void UpdateDisplay(
        EspFrame value,
        float fov)
    {
        frame = value;
        aimFov = fov;

        if (value == null ||
            value.Window.IsEmpty)
        {
            Hide();
            return;
        }

        if (Bounds != value.Window)
            Bounds = value.Window;

        if (!Visible)
            Show();

        Invalidate();
    }

    protected override void OnPaint(
        PaintEventArgs arguments)
    {
        arguments.Graphics.Clear(BackColor);
        arguments.Graphics.SmoothingMode =
            SmoothingMode.AntiAlias;

        if (frame == null || !frame.Valid)
            return;

        using var outline = new Pen(
            Color.Black,
            3);

        using var normal = new Pen(
            Color.FromArgb(105, 255, 145),
            1.5f);

        using var selected = new Pen(
            Color.FromArgb(255, 218, 90),
            2);

        using var font = new Font(
            "Segoe UI",
            9,
            FontStyle.Bold);

        using var white = new SolidBrush(
            Color.White);

        foreach (EspPlayer player in frame.Players)
        {
            RectangleF box = player.Box;

            arguments.Graphics.DrawRectangle(
                outline,
                box.X,
                box.Y,
                box.Width,
                box.Height);

            arguments.Graphics.DrawRectangle(
                player.Selected ? selected : normal,
                box.X,
                box.Y,
                box.Width,
                box.Height);

            SizeF nameSize =
                arguments.Graphics.MeasureString(
                    player.Name,
                    font);

            arguments.Graphics.DrawString(
                player.Name,
                font,
                white,
                box.X +
                    (box.Width - nameSize.Width) / 2,
                box.Y - nameSize.Height - 2);

            string information =
                $"{player.Health * 100:0}%  " +
                $"{player.Distance:0}m";

            arguments.Graphics.DrawString(
                information,
                font,
                white,
                box.X,
                box.Bottom + 2);

            float health = Math.Clamp(
                player.Health,
                0,
                1);

            arguments.Graphics.FillRectangle(
                Brushes.DarkRed,
                box.X - 5,
                box.Y,
                2,
                box.Height);

            using var healthBrush = new SolidBrush(
                Color.FromArgb(
                    (int)(255 * (1 - health)),
                    (int)(220 * health),
                    70));

            arguments.Graphics.FillRectangle(
                healthBrush,
                box.X - 5,
                box.Bottom - box.Height * health,
                2,
                box.Height * health);
        }

        if (aimFov > 0)
        {
            using var circle = new Pen(
                Color.FromArgb(
                    145,
                    255,
                    255,
                    255),
                1);

            arguments.Graphics.DrawEllipse(
                circle,
                Width * 0.5f - aimFov,
                Height * 0.5f - aimFov,
                aimFov * 2,
                aimFov * 2);
        }
    }
}

internal sealed class LoaderForm : Form
{
    private readonly Label status = new();
    private readonly Button action = new();
    private readonly CheckBox aim = new();
    private readonly CheckBox esp = new();
    private readonly CheckBox teams = new();
    private readonly NumericUpDown fov = new();
    private readonly NumericUpDown smoothing = new();
    private readonly NumericUpDown distance = new();
    private readonly TextBox log = new();

    private RobloxReader reader;
    private EspOverlay overlay;
    private Thread worker;

    private volatile bool running;
    private volatile bool aimEnabled = true;
    private volatile bool espEnabled = true;
    private volatile bool teamCheck = true;

    private bool f1WasDown;
    private bool f2WasDown;
    private bool f3WasDown;

    public LoaderForm()
    {
        Text = "HypershotLite - Clean External Build";
        ClientSize = new Size(580, 520);
        FormBorderStyle = FormBorderStyle.FixedSingle;
        MaximizeBox = false;
        StartPosition = FormStartPosition.CenterScreen;
        BackColor = Color.FromArgb(18, 20, 26);
        ForeColor = Color.White;
        Font = new Font("Segoe UI", 10);

        var title = new Label
        {
            Text = "HYPERSHOT LITE",
            Font = new Font(
                "Segoe UI Semibold",
                22),
            ForeColor = Color.FromArgb(
                110,
                255,
                165),
            AutoSize = true
        };

        title.SetBounds(28, 20, 500, 45);

        status.Text =
            "Join Hypershot, then click LOAD.";

        status.SetBounds(30, 90, 520, 40);

        action.Text = "LOAD";
        action.BackColor = Color.FromArgb(
            45,
            155,
            95);

        action.FlatStyle = FlatStyle.Flat;
        action.SetBounds(30, 140, 520, 42);

        action.Click += (_, _) =>
        {
            if (running)
                Unload();
            else
                LoadCheat();
        };

        aim.Text =
            "Aim assist (hold right mouse)";

        aim.Checked = true;
        aim.SetBounds(32, 210, 390, 24);
        aim.CheckedChanged += (_, _) =>
            aimEnabled = aim.Checked;

        esp.Text = "Enemy ESP";
        esp.Checked = true;
        esp.SetBounds(32, 242, 300, 24);
        esp.CheckedChanged += (_, _) =>
            espEnabled = esp.Checked;

        teams.Text = "Team check";
        teams.Checked = true;
        teams.SetBounds(32, 274, 300, 24);
        teams.CheckedChanged += (_, _) =>
            teamCheck = teams.Checked;

        AddSettingLabel(
            "Aim FOV",
            32,
            320);

        ConfigureNumber(
            fov,
            30,
            400,
            150,
            180,
            315);

        AddSettingLabel(
            "Smoothing",
            32,
            360);

        ConfigureNumber(
            smoothing,
            1,
            20,
            6,
            180,
            355);

        AddSettingLabel(
            "Distance",
            32,
            400);

        ConfigureNumber(
            distance,
            50,
            1500,
            650,
            180,
            395);

        log.Multiline = true;
        log.ReadOnly = true;
        log.BackColor = Color.FromArgb(
            8,
            10,
            14);

        log.ForeColor = Color.LightGray;
        log.SetBounds(30, 445, 520, 50);

        log.Text =
            "F1 Aim | F2 ESP | F3 Teams | END disables both\r\n" +
            "Test on an alternate account. External build: no DLL.";

        Controls.AddRange(new Control[]
        {
            title,
            status,
            action,
            aim,
            esp,
            teams,
            fov,
            smoothing,
            distance,
            log
        });

        FormClosing += (_, _) =>
        {
            running = false;

            if (worker != null &&
                worker != Thread.CurrentThread)
                worker.Join(1500);

            reader?.Dispose();
        };
    }

    private void AddSettingLabel(
        string text,
        int x,
        int y)
    {
        var label = new Label
        {
            Text = text,
            AutoSize = true,
            ForeColor = Color.Gainsboro
        };

        label.SetBounds(x, y, 140, 25);
        Controls.Add(label);
    }

    private static void ConfigureNumber(
        NumericUpDown number,
        int minimum,
        int maximum,
        int value,
        int x,
        int y)
    {
        number.Minimum = minimum;
        number.Maximum = maximum;
        number.Value = value;

        number.BackColor = Color.FromArgb(
            35,
            38,
            47);

        number.ForeColor = Color.White;
        number.SetBounds(x, y, 110, 28);
    }

    private void LoadCheat()
    {
        try
        {
            Unload();

            reader = new RobloxReader();
            reader.Attach();

            overlay = new EspOverlay();
            overlay.Show();

            running = true;
            action.Text = "UNLOAD";

            status.Text =
                "Attached. Test ESP in a live match.";

            worker = new Thread(Worker)
            {
                IsBackground = true,
                Name = "HypershotLite"
            };

            worker.Start();
        }
        catch (Exception error)
        {
            status.Text = error.Message;
            log.AppendText(
                error.Message + "\r\n");

            running = false;
        }
    }

    private void Unload()
    {
        running = false;

        if (worker != null &&
            worker != Thread.CurrentThread)
            worker.Join(1500);

        worker = null;

        reader?.Dispose();
        reader = null;

        overlay?.Hide();
        overlay?.Close();
        overlay?.Dispose();
        overlay = null;

        action.Text = "LOAD";
        status.Text = "Unloaded.";
    }

    private void OnUi(Action callback)
    {
        try
        {
            if (!IsDisposed && IsHandleCreated)
                BeginInvoke(callback);
        }
        catch
        {
        }
    }

    private static bool KeyPressed(
        int key,
        ref bool wasDown)
    {
        bool down =
            (WinApi.GetAsyncKeyState(key) &
                0x8000) != 0;

        bool pressed = down && !wasDown;
        wasDown = down;
        return pressed;
    }

    private decimal ReadNumber(
        NumericUpDown number)
    {
        decimal value = number.Minimum;

        try
        {
            if (!IsDisposed && IsHandleCreated)
            {
                Invoke(() =>
                {
                    value = number.Value;
                });
            }
        }
        catch
        {
        }

        return value;
    }

    private void Worker()
    {
        while (running)
        {
            try
            {
                if (reader == null)
                    break;

                if (KeyPressed(
                    0x70,
                    ref f1WasDown))
                {
                    bool value = !aimEnabled;
                    aimEnabled = value;

                    OnUi(() =>
                        aim.Checked = value);
                }

                if (KeyPressed(
                    0x71,
                    ref f2WasDown))
                {
                    bool value = !espEnabled;
                    espEnabled = value;

                    OnUi(() =>
                        esp.Checked = value);
                }

                if (KeyPressed(
                    0x72,
                    ref f3WasDown))
                {
                    bool value = !teamCheck;
                    teamCheck = value;

                    OnUi(() =>
                        teams.Checked = value);
                }

                if ((WinApi.GetAsyncKeyState(
                    0x23) & 1) != 0)
                {
                    aimEnabled = false;
                    espEnabled = false;

                    OnUi(() =>
                    {
                        aim.Checked = false;
                        esp.Checked = false;
                    });
                }

                int aimFov = (int)ReadNumber(fov);
                int smooth = (int)ReadNumber(smoothing);
                int maxDistance = (int)ReadNumber(distance);

                bool focused = WinApi.RobloxIsFocused(
                    (uint)reader.Game.Id);

                if (!focused)
                {
                    var empty = new EspFrame();

                    OnUi(() =>
                        overlay?.UpdateDisplay(
                            empty,
                            0));

                    Thread.Sleep(60);
                    continue;
                }

                EspFrame frame = reader.ReadFrame(
                    espEnabled,
                    teamCheck,
                    maxDistance,
                    out Vector2? target);

                foreach (EspPlayer player
                    in frame.Players)
                {
                    player.Selected = false;
                }

                Vector2? selectedLocation = null;
                float nearestSelection = float.MaxValue;

                if (target.HasValue)
                {
                    selectedLocation = target;
                }

                foreach (EspPlayer player
                    in frame.Players)
                {
                    float dx =
                        player.Box.X +
                        player.Box.Width * 0.5f -
                        selectedLocation.GetValueOrDefault().X;

                    float dy =
                        player.Box.Y -
                        selectedLocation.GetValueOrDefault().Y;

                    float selectionDistance =
                        MathF.Sqrt(dx * dx + dy * dy);

                    if (selectionDistance <
                        nearestSelection)
                    {
                        nearestSelection =
                            selectionDistance;

                        foreach (EspPlayer other
                            in frame.Players)
                        {
                            other.Selected = false;
                        }

                        player.Selected = true;
                    }
                }

                bool displayAimFov = aimEnabled;

                OnUi(() =>
                    overlay?.UpdateDisplay(
                        frame,
                        displayAimFov
                            ? aimFov
                            : 0));

                if (aimEnabled &&
                    target.HasValue &&
                    (WinApi.GetAsyncKeyState(
                        0x02) & 0x8000) != 0)
                {
                    float deltaX =
                        target.Value.X -
                        frame.Window.Width * 0.5f;

                    float deltaY =
                        target.Value.Y -
                        frame.Window.Height * 0.5f;

                    float length = MathF.Sqrt(
                        deltaX * deltaX +
                        deltaY * deltaY);

                    if (length <= aimFov)
                    {
                        float divisor = Math.Max(
                            1,
                            smooth);

                        int moveX = (int)Math.Clamp(
                            deltaX * 0.48f / divisor,
                            -45,
                            45);

                        int moveY = (int)Math.Clamp(
                            deltaY * 0.48f / divisor,
                            -45,
                            45);

                        WinApi.mouse_event(
                            0x0001,
                            moveX,
                            moveY,
                            0,
                            UIntPtr.Zero);
                    }
                }
            }
            catch
            {
                Thread.Sleep(100);
            }

            Thread.Sleep(5);
        }
    }
}
