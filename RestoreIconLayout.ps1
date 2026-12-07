#Requires -Version 5.1
<#
    RestoreIconLayout.ps1
    SaveIconLayout.ps1で保存したJSONファイルを読み込み、アイコンを保存した位置に戻す

    使い方
      .\RestoreIconLayout.ps1                     スクリプトと同じ場所のicons.jsonから戻す
      .\RestoreIconLayout.ps1 -Path D:\work.json  読み込むファイルを指定して戻す
#>
[CmdletBinding()]
param(
    [string]$Path = (Join-Path $PSScriptRoot 'icons.json')
)

$ErrorActionPreference = 'Stop'

# 32bit版PowerShellからは64bitのエクスプローラーを正しく操作できないため止める
if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess) {
    throw '32bit版のPowerShellで起動されています。64bit版のPowerShellで実行してください。'
}

# デスクトップのアイコンを読み書きするC#コード (Add-Typeでメモリ上にコンパイルする)
$csharp = @'
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;

public class DesktopIconItem
{
    public string Name;
    public int X;
    public int Y;
}

public static class DesktopIcons
{
    const uint LVM_FIRST = 0x1000;
    const uint LVM_GETITEMCOUNT = LVM_FIRST + 4;
    const uint LVM_GETITEMPOSITION = LVM_FIRST + 16;
    const uint LVM_SETITEMPOSITION32 = LVM_FIRST + 49;
    const uint LVM_GETITEMTEXTW = LVM_FIRST + 115;
    const int LVS_AUTOARRANGE = 0x0100;
    const int GWL_STYLE = -16;

    const uint PROCESS_VM_OPERATION = 0x0008;
    const uint PROCESS_VM_READ = 0x0010;
    const uint PROCESS_VM_WRITE = 0x0020;
    const uint PROCESS_QUERY_INFORMATION = 0x0400;
    const uint MEM_COMMIT = 0x1000;
    const uint MEM_RESERVE = 0x2000;
    const uint MEM_RELEASE = 0x8000;
    const uint PAGE_READWRITE = 0x04;

    // エクスプローラー側に確保する作業領域のレイアウト
    const int BUF_SIZE = 0x1000;
    const int OFS_ITEM = 0x000;
    const int OFS_POINT = 0x100;
    const int OFS_TEXT = 0x200;
    const int TEXT_CHARS = 1000;

    delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    static extern IntPtr FindWindow(string lpClassName, string lpWindowName);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    static extern IntPtr FindWindowEx(IntPtr hParent, IntPtr hChildAfter, string lpClassName, string lpWindowName);
    [DllImport("user32.dll")]
    static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);
    [DllImport("user32.dll")]
    static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint processId);
    [DllImport("user32.dll")]
    static extern IntPtr SendMessage(IntPtr hWnd, uint msg, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll")]
    static extern int GetWindowLong(IntPtr hWnd, int nIndex);
    [DllImport("user32.dll")]
    static extern bool InvalidateRect(IntPtr hWnd, IntPtr lpRect, bool bErase);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern IntPtr OpenProcess(uint access, bool inherit, uint processId);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern IntPtr VirtualAllocEx(IntPtr hProcess, IntPtr address, UIntPtr size, uint allocType, uint protect);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool VirtualFreeEx(IntPtr hProcess, IntPtr address, UIntPtr size, uint freeType);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool ReadProcessMemory(IntPtr hProcess, IntPtr address, byte[] buffer, IntPtr size, out IntPtr bytesRead);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool WriteProcessMemory(IntPtr hProcess, IntPtr address, byte[] buffer, IntPtr size, out IntPtr bytesWritten);
    [DllImport("kernel32.dll")]
    static extern bool CloseHandle(IntPtr handle);

    public static IntPtr FindListView()
    {
        IntPtr progman = FindWindow("Progman", null);
        IntPtr defView = FindWindowEx(progman, IntPtr.Zero, "SHELLDLL_DefView", null);
        if (defView == IntPtr.Zero)
        {
            // 壁紙のスライドショー使用時などはWorkerWの下にある
            IntPtr found = IntPtr.Zero;
            EnumWindows(delegate (IntPtr h, IntPtr l)
            {
                IntPtr dv = FindWindowEx(h, IntPtr.Zero, "SHELLDLL_DefView", null);
                if (dv != IntPtr.Zero) { found = dv; return false; }
                return true;
            }, IntPtr.Zero);
            defView = found;
        }
        if (defView == IntPtr.Zero) return IntPtr.Zero;
        return FindWindowEx(defView, IntPtr.Zero, "SysListView32", null);
    }

    public static bool IsAutoArrange()
    {
        IntPtr lv = FindListView();
        if (lv == IntPtr.Zero) return false;
        return (GetWindowLong(lv, GWL_STYLE) & LVS_AUTOARRANGE) != 0;
    }

    sealed class Remote : IDisposable
    {
        public IntPtr ListView;
        public IntPtr Process;
        public IntPtr Memory;

        public Remote()
        {
            ListView = FindListView();
            if (ListView == IntPtr.Zero)
                throw new InvalidOperationException("Desktop icon view was not found.");
            uint pid;
            GetWindowThreadProcessId(ListView, out pid);
            Process = OpenProcess(PROCESS_VM_OPERATION | PROCESS_VM_READ | PROCESS_VM_WRITE | PROCESS_QUERY_INFORMATION, false, pid);
            if (Process == IntPtr.Zero)
                throw new Win32Exception(Marshal.GetLastWin32Error());
            Memory = VirtualAllocEx(Process, IntPtr.Zero, (UIntPtr)BUF_SIZE, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
            if (Memory == IntPtr.Zero)
            {
                int err = Marshal.GetLastWin32Error();
                CloseHandle(Process);
                throw new Win32Exception(err);
            }
        }

        public IntPtr At(int offset) { return IntPtr.Add(Memory, offset); }

        public byte[] Read(int offset, int length)
        {
            byte[] buf = new byte[length];
            if (length == 0) return buf;
            IntPtr done;
            if (!ReadProcessMemory(Process, At(offset), buf, (IntPtr)length, out done))
                throw new Win32Exception(Marshal.GetLastWin32Error());
            return buf;
        }

        public void Write(int offset, byte[] data)
        {
            IntPtr done;
            if (!WriteProcessMemory(Process, At(offset), data, (IntPtr)data.Length, out done))
                throw new Win32Exception(Marshal.GetLastWin32Error());
        }

        public void Dispose()
        {
            VirtualFreeEx(Process, Memory, UIntPtr.Zero, MEM_RELEASE);
            CloseHandle(Process);
        }
    }

    static List<DesktopIconItem> ReadIcons(Remote r)
    {
        List<DesktopIconItem> result = new List<DesktopIconItem>();
        int count = SendMessage(r.ListView, LVM_GETITEMCOUNT, IntPtr.Zero, IntPtr.Zero).ToInt32();
        bool is64 = IntPtr.Size == 8;
        int ofsText = is64 ? 24 : 20;
        int ofsCch = is64 ? 32 : 24;
        IntPtr textAddr = r.At(OFS_TEXT);

        for (int i = 0; i < count; i++)
        {
            // LVITEMW構造体を組み立ててエクスプローラー側へ書き込む
            byte[] item = new byte[88];
            BitConverter.GetBytes((uint)1).CopyTo(item, 0);
            BitConverter.GetBytes(i).CopyTo(item, 4);
            if (is64) BitConverter.GetBytes(textAddr.ToInt64()).CopyTo(item, ofsText);
            else BitConverter.GetBytes(textAddr.ToInt32()).CopyTo(item, ofsText);
            BitConverter.GetBytes(TEXT_CHARS).CopyTo(item, ofsCch);
            r.Write(OFS_ITEM, item);

            int len = SendMessage(r.ListView, LVM_GETITEMTEXTW, (IntPtr)i, r.At(OFS_ITEM)).ToInt32();
            string name = len > 0 ? Encoding.Unicode.GetString(r.Read(OFS_TEXT, len * 2)) : "";

            SendMessage(r.ListView, LVM_GETITEMPOSITION, (IntPtr)i, r.At(OFS_POINT));
            byte[] pt = r.Read(OFS_POINT, 8);

            DesktopIconItem it = new DesktopIconItem();
            it.Name = name;
            it.X = BitConverter.ToInt32(pt, 0);
            it.Y = BitConverter.ToInt32(pt, 4);
            result.Add(it);
        }
        return result;
    }

    // 同じ名前のアイコンが複数ある場合に備えて出現順の番号を付けたキーにする
    static string MakeKey(string name, Dictionary<string, int> seen)
    {
        if (name == null) name = "";
        int n;
        seen.TryGetValue(name, out n);
        seen[name] = n + 1;
        return name + "\u0001" + n;
    }

    public static DesktopIconItem[] GetIcons()
    {
        using (Remote r = new Remote())
        {
            return ReadIcons(r).ToArray();
        }
    }

    // 戻せなかったアイコン名の配列を返す
    public static string[] SetIcons(string[] names, int[] xs, int[] ys)
    {
        List<string> missing = new List<string>();
        using (Remote r = new Remote())
        {
            List<DesktopIconItem> current = ReadIcons(r);
            Dictionary<string, int> index = new Dictionary<string, int>();
            Dictionary<string, int> seen = new Dictionary<string, int>();
            for (int i = 0; i < current.Count; i++)
                index[MakeKey(current[i].Name, seen)] = i;

            seen.Clear();
            for (int j = 0; j < names.Length; j++)
            {
                int idx;
                if (!index.TryGetValue(MakeKey(names[j], seen), out idx))
                {
                    missing.Add(names[j]);
                    continue;
                }
                byte[] pt = new byte[8];
                BitConverter.GetBytes(xs[j]).CopyTo(pt, 0);
                BitConverter.GetBytes(ys[j]).CopyTo(pt, 4);
                r.Write(OFS_POINT, pt);
                SendMessage(r.ListView, LVM_SETITEMPOSITION32, (IntPtr)idx, r.At(OFS_POINT));
            }
            InvalidateRect(r.ListView, IntPtr.Zero, true);
        }
        return missing.ToArray();
    }
}
'@

if (-not ('DesktopIcons' -as [type])) {
    Add-Type -TypeDefinition $csharp -Language CSharp
}
Add-Type -AssemblyName System.Windows.Forms

function Get-ScreenSignature {
    $parts = foreach ($s in [System.Windows.Forms.Screen]::AllScreens) {
        '{0}x{1}' -f $s.Bounds.Width, $s.Bounds.Height
    }
    return ($parts -join ' + ')
}

if (-not (Test-Path -LiteralPath $Path)) {
    throw "保存ファイルが見つかりません。先にSaveIconLayout.ps1で保存してください。($Path)"
}

$data = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
# 座標だけを配列で保存した簡易形式のファイルにも対応する
if ($null -ne $data.Icons) { $icons = @($data.Icons) } else { $icons = @($data) }

[string[]]$names = @($icons | ForEach-Object { [string]$_.Name })
[int[]]$xs = @($icons | ForEach-Object { [int]$_.X })
[int[]]$ys = @($icons | ForEach-Object { [int]$_.Y })
$missing = @([DesktopIcons]::SetIcons($names, $xs, $ys))

Write-Host "$($names.Count - $missing.Count) 個のアイコンを保存した位置に戻しました。"
if ($missing.Count -gt 0) {
    Write-Host "見つからなかったアイコンが $($missing.Count) 個あります。" -ForegroundColor Yellow
    $missing | ForEach-Object { Write-Host "  $_" -ForegroundColor Yellow }
}
if ($data.Screens -and $data.Screens -ne (Get-ScreenSignature)) {
    Write-Host '保存したときと画面の解像度や台数が違うため、位置がずれることがあります。' -ForegroundColor Yellow
}
if ([DesktopIcons]::IsAutoArrange()) {
    Write-Host '「アイコンの自動整列」がオンです。デスクトップを右クリックし、表示から自動整列を外してから、もう一度実行してください。' -ForegroundColor Yellow
}
