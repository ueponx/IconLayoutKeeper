#Requires -Version 5.1
<#
    IconLayoutKeeper
    デスクトップのアイコン位置を保存して、あとで元の位置に戻すツール
    インストール不要で、Windows標準のPowerShell 5.1と.NET Frameworkだけで動作する

    使い方
      引数なしで起動するとウィンドウが開く
      -Mode Save    -Name 名前   現在の配置を保存する
      -Mode Restore -Name 名前   指定した配置に戻す (名前を省略すると最新の配置)
      -Mode List                 保存済みの配置を一覧表示する
#>
[CmdletBinding()]
param(
    [ValidateSet('Gui', 'Save', 'Restore', 'List')]
    [string]$Mode = 'Gui',
    [string]$Name
)

$ErrorActionPreference = 'Stop'
$LayoutDir = Join-Path $PSScriptRoot 'layouts'

# 32bit版PowerShellからは64bitのエクスプローラーを正しく操作できないため止める
if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess) {
    throw '32bit版のPowerShellで起動されています。64bit版のPowerShellで実行してください。'
}

# デスクトップのリストビューを操作するC#コード (Add-Typeでメモリ上にコンパイルする)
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
Add-Type -AssemblyName System.Windows.Forms, System.Drawing

function Get-ScreenSignature {
    $parts = foreach ($s in [System.Windows.Forms.Screen]::AllScreens) {
        '{0}x{1}' -f $s.Bounds.Width, $s.Bounds.Height
    }
    return ($parts -join ' + ')
}

function Save-IconLayout([string]$Title) {
    if (-not (Test-Path -LiteralPath $LayoutDir)) {
        New-Item -ItemType Directory -Path $LayoutDir | Out-Null
    }
    $now = Get-Date
    if ([string]::IsNullOrWhiteSpace($Title)) {
        $Title = '保存 ' + $now.ToString('yyyy/MM/dd HH:mm')
    }
    $icons = foreach ($i in [DesktopIcons]::GetIcons()) {
        [pscustomobject]@{ Name = $i.Name; X = $i.X; Y = $i.Y }
    }
    $data = [pscustomobject]@{
        Title   = $Title
        Created = $now.ToString('yyyy/MM/dd HH:mm:ss')
        Screens = Get-ScreenSignature
        Icons   = @($icons)
    }
    $file = Join-Path $LayoutDir ($now.ToString('yyyyMMdd_HHmmss_fff') + '.json')
    $data | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $file -Encoding UTF8
    return [pscustomobject]@{ Title = $Title; Count = @($icons).Count }
}

function Get-IconLayouts {
    if (-not (Test-Path -LiteralPath $LayoutDir)) { return @() }
    $files = Get-ChildItem -LiteralPath $LayoutDir -Filter '*.json' | Sort-Object Name -Descending
    foreach ($f in $files) {
        try {
            $d = Get-Content -LiteralPath $f.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
            [pscustomobject]@{
                Path    = $f.FullName
                Title   = $d.Title
                Created = $d.Created
                Screens = $d.Screens
                Count   = @($d.Icons).Count
                Data    = $d
            }
        } catch {
            # 壊れたファイルは読み飛ばす
        }
    }
}

function Restore-IconLayout($Layout) {
    $icons = @($Layout.Data.Icons)
    [string[]]$names = @($icons | ForEach-Object { [string]$_.Name })
    [int[]]$xs = @($icons | ForEach-Object { [int]$_.X })
    [int[]]$ys = @($icons | ForEach-Object { [int]$_.Y })
    $missing = @([DesktopIcons]::SetIcons($names, $xs, $ys))
    [pscustomobject]@{
        Moved         = $names.Count - $missing.Count
        Missing       = $missing
        ScreenChanged = ($Layout.Screens -ne (Get-ScreenSignature))
        AutoArrange   = [DesktopIcons]::IsAutoArrange()
    }
}

function Format-RestoreMessage($Result) {
    $lines = @("$($Result.Moved) 個のアイコンを元の位置に戻しました。")
    if ($Result.Missing.Count -gt 0) {
        $shown = ($Result.Missing | Select-Object -First 10) -join '、'
        $lines += "見つからなかったアイコンが $($Result.Missing.Count) 個あります ($shown)"
    }
    if ($Result.ScreenChanged) {
        $lines += '保存したときと画面の解像度や台数が違うため、位置がずれることがあります。'
    }
    if ($Result.AutoArrange) {
        $lines += '「アイコンの自動整列」がオンになっています。デスクトップを右クリックし、表示から自動整列を外してから、もう一度戻してください。'
    }
    return ($lines -join "`r`n")
}

# コマンドライン実行
switch ($Mode) {
    'Save' {
        $r = Save-IconLayout $Name
        Write-Host "「$($r.Title)」として $($r.Count) 個のアイコン位置を保存しました。"
        return
    }
    'List' {
        Get-IconLayouts | Format-Table Title, Created, Screens, Count -AutoSize
        return
    }
    'Restore' {
        $layouts = @(Get-IconLayouts)
        if ($Name) { $layouts = @($layouts | Where-Object { $_.Title -eq $Name }) }
        if ($layouts.Count -eq 0) { throw '戻せる配置が見つかりません。' }
        $r = Restore-IconLayout $layouts[0]
        Write-Host "「$($layouts[0].Title)」"
        Write-Host (Format-RestoreMessage $r)
        return
    }
}

# 画面での操作
[System.Windows.Forms.Application]::EnableVisualStyles()

$form = New-Object System.Windows.Forms.Form
$form.Text = 'アイコン位置の保存と復元'
$form.ClientSize = New-Object System.Drawing.Size(600, 400)
$form.StartPosition = 'CenterScreen'
$form.FormBorderStyle = 'FixedSingle'
$form.MaximizeBox = $false
$form.Font = New-Object System.Drawing.Font('Yu Gothic UI', 10)

$lblName = New-Object System.Windows.Forms.Label
$lblName.Text = '名前'
$lblName.Location = New-Object System.Drawing.Point(12, 16)
$lblName.AutoSize = $true

$txtName = New-Object System.Windows.Forms.TextBox
$txtName.Location = New-Object System.Drawing.Point(60, 12)
$txtName.Size = New-Object System.Drawing.Size(340, 26)

$btnSave = New-Object System.Windows.Forms.Button
$btnSave.Text = '今の配置を保存'
$btnSave.Location = New-Object System.Drawing.Point(410, 10)
$btnSave.Size = New-Object System.Drawing.Size(178, 30)

$list = New-Object System.Windows.Forms.ListView
$list.Location = New-Object System.Drawing.Point(12, 52)
$list.Size = New-Object System.Drawing.Size(576, 260)
$list.View = 'Details'
$list.FullRowSelect = $true
$list.MultiSelect = $false
$list.HideSelection = $false
[void]$list.Columns.Add('名前', 220)
[void]$list.Columns.Add('保存日時', 150)
[void]$list.Columns.Add('画面', 130)
[void]$list.Columns.Add('個数', 60)

$btnRestore = New-Object System.Windows.Forms.Button
$btnRestore.Text = '選んだ配置に戻す'
$btnRestore.Location = New-Object System.Drawing.Point(12, 322)
$btnRestore.Size = New-Object System.Drawing.Size(180, 32)

$btnDelete = New-Object System.Windows.Forms.Button
$btnDelete.Text = '削除'
$btnDelete.Location = New-Object System.Drawing.Point(200, 322)
$btnDelete.Size = New-Object System.Drawing.Size(90, 32)

$btnFolder = New-Object System.Windows.Forms.Button
$btnFolder.Text = '保存フォルダを開く'
$btnFolder.Location = New-Object System.Drawing.Point(408, 322)
$btnFolder.Size = New-Object System.Drawing.Size(180, 32)

$status = New-Object System.Windows.Forms.Label
$status.Location = New-Object System.Drawing.Point(12, 364)
$status.Size = New-Object System.Drawing.Size(576, 28)
$status.Text = '配置を選んで「選んだ配置に戻す」を押すか、一覧をダブルクリックしてください。'

$form.Controls.AddRange(@($lblName, $txtName, $btnSave, $list, $btnRestore, $btnDelete, $btnFolder, $status))

function Update-LayoutList {
    $list.BeginUpdate()
    $list.Items.Clear()
    foreach ($l in Get-IconLayouts) {
        $item = New-Object System.Windows.Forms.ListViewItem([string]$l.Title)
        [void]$item.SubItems.Add([string]$l.Created)
        [void]$item.SubItems.Add([string]$l.Screens)
        [void]$item.SubItems.Add([string]$l.Count)
        $item.Tag = $l
        [void]$list.Items.Add($item)
    }
    $list.EndUpdate()
    if ($list.Items.Count -gt 0) { $list.Items[0].Selected = $true }
}

function Show-Error($e) {
    [void][System.Windows.Forms.MessageBox]::Show($form, "処理できませんでした。`r`n$($e.Exception.Message)", 'エラー', 'OK', 'Error')
}

$doRestore = {
    if ($list.SelectedItems.Count -eq 0) { $status.Text = '戻したい配置を一覧から選んでください。'; return }
    try {
        $layout = $list.SelectedItems[0].Tag
        $r = Restore-IconLayout $layout
        $status.Text = "「$($layout.Title)」に戻しました。"
        [void][System.Windows.Forms.MessageBox]::Show($form, (Format-RestoreMessage $r), '復元', 'OK', 'Information')
    } catch { Show-Error $_ }
}

$btnSave.Add_Click({
    try {
        $r = Save-IconLayout $txtName.Text
        $txtName.Text = ''
        Update-LayoutList
        $status.Text = "「$($r.Title)」として $($r.Count) 個のアイコン位置を保存しました。"
    } catch { Show-Error $_ }
})

$btnRestore.Add_Click($doRestore)
$list.Add_DoubleClick($doRestore)

$btnDelete.Add_Click({
    if ($list.SelectedItems.Count -eq 0) { return }
    $layout = $list.SelectedItems[0].Tag
    $ans = [System.Windows.Forms.MessageBox]::Show($form, "「$($layout.Title)」を削除しますか。", '削除の確認', 'YesNo', 'Question')
    if ($ans -eq 'Yes') {
        Remove-Item -LiteralPath $layout.Path
        Update-LayoutList
        $status.Text = "「$($layout.Title)」を削除しました。"
    }
})

$btnFolder.Add_Click({
    if (-not (Test-Path -LiteralPath $LayoutDir)) { New-Item -ItemType Directory -Path $LayoutDir | Out-Null }
    Start-Process explorer.exe -ArgumentList "`"$LayoutDir`""
})

$form.Add_Shown({ Update-LayoutList; $txtName.Focus() })
[void]$form.ShowDialog()
