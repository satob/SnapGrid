#Requires -Version 5.1
<#
.SYNOPSIS
    画面を 3x3 のグリッドに分割し、選択したウィンドウ 1 つを指定区画にぴったりはめ込む対話型ツール。

.DESCRIPTION
    - 追加ソフト不要。Windows 標準の PowerShell だけで動作します (PowerToys 等は不要)。
    - まず矢印キーで 3x3 グリッドの配置先を選び、次にウィンドウ一覧から
      はめ込みたいウィンドウを 1 つだけ矢印キーで選びます。
    - 選択したウィンドウ以外のサイズ・位置は一切変更しません。

.PARAMETER MonitorIndex
    使用するモニターの番号 (0 始まり)。既定はプライマリモニター。

.PARAMETER WholeScreen
    作業領域 (タスクバーを除く) ではなく画面全体を 3x3 に分割します。

.PARAMETER IncludeMinimized
    最小化中のウィンドウも一覧に含めます。

.PARAMETER ListWindows
    操作対象になり得るウィンドウを一覧表示して終了します (確認用)。

.PARAMETER Preview
    3x3 グリッドを文字でプレビュー表示して終了します (確認用)。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\SnapGrid.ps1

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\SnapGrid.ps1 -MonitorIndex 1 -WholeScreen
#>
[CmdletBinding()]
param(
    [int]$MonitorIndex = -1,
    [switch]$WholeScreen,
    [switch]$IncludeMinimized,
    [switch]$ListWindows,
    [switch]$Preview
)

$ErrorActionPreference = 'Stop'

# コンソール出力を UTF-8 にする。日本語環境の既定 (CP932) では
# ウィンドウタイトルの絵文字や記号が「?」に化けるため (例: ? Claude Code)。
# Windows Terminal / conhost の両方で安全。
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

# ---------------------------------------------------------------------------
# Win32 (P/Invoke) ヘルパー
# ---------------------------------------------------------------------------
$csharp = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Text;

public static class SnapGridNative
{
    private const uint CT_CTYPE3 = 4;
    private const ushort C3_HIRAGANA = 0x0020;
    private const ushort C3_FULLWIDTH = 0x0080;
    private const ushort C3_IDEOGRAPH = 0x0100;
    private const ushort C3_WIDE_MASK = C3_HIRAGANA | C3_FULLWIDTH | C3_IDEOGRAPH;

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, EntryPoint = "GetStringTypeW")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetStringType(uint dwInfoType, string lpSrcStr, int cchSrc, [Out] ushort[] lpCharType);

    private static ushort[] GetCharacterTypes(string text)
    {
        var types = new ushort[text.Length];
        if (text.Length > 0 && !GetStringType(CT_CTYPE3, text, text.Length, types))
            Array.Clear(types, 0, types.Length);
        return types;
    }

    private static bool IsZeroWidthCategory(UnicodeCategory category)
    {
        return category == UnicodeCategory.NonSpacingMark ||
            category == UnicodeCategory.SpacingCombiningMark ||
            category == UnicodeCategory.EnclosingMark ||
            category == UnicodeCategory.Format;
    }

    private static bool IsWideSupplementary(int codePoint)
    {
        return (codePoint >= 0x1F000 && codePoint <= 0x1FAFF) ||
            (codePoint >= 0x20000 && codePoint <= 0x3FFFD);
    }

    private static int CountDisplayCells(string text, ushort[] types)
    {
        int width = 0;
        for (int i = 0; i < text.Length;)
        {
            int length = char.IsHighSurrogate(text[i]) && i + 1 < text.Length && char.IsLowSurrogate(text[i + 1]) ? 2 : 1;
            UnicodeCategory category = CharUnicodeInfo.GetUnicodeCategory(text, i);
            if (!IsZeroWidthCategory(category))
            {
                ushort type = types[i];
                if (length == 2) type |= types[i + 1];
                int codePoint = length == 2 ? char.ConvertToUtf32(text, i) : text[i];
                width += ((type & C3_WIDE_MASK) != 0 || (length == 2 && IsWideSupplementary(codePoint))) ? 2 : 1;
            }
            i += length;
        }
        return width;
    }

    public static int GetDisplayCellWidth(string text)
    {
        if (string.IsNullOrEmpty(text)) return 0;
        return CountDisplayCells(text, GetCharacterTypes(text));
    }

    public static string TruncateDisplayCells(string text, int maxWidth, string suffix)
    {
        if (string.IsNullOrEmpty(text) || maxWidth <= 0) return string.Empty;
        ushort[] types = GetCharacterTypes(text);
        if (CountDisplayCells(text, types) <= maxWidth) return text;

        int suffixWidth = GetDisplayCellWidth(suffix);
        int textWidth = Math.Max(0, maxWidth - suffixWidth);
        int width = 0;
        int length = 0;
        for (int i = 0; i < text.Length;)
        {
            int charLength = char.IsHighSurrogate(text[i]) && i + 1 < text.Length && char.IsLowSurrogate(text[i + 1]) ? 2 : 1;
            UnicodeCategory category = CharUnicodeInfo.GetUnicodeCategory(text, i);
            int charWidth = 0;
            if (!IsZeroWidthCategory(category))
            {
                ushort type = types[i];
                if (charLength == 2) type |= types[i + 1];
                int codePoint = charLength == 2 ? char.ConvertToUtf32(text, i) : text[i];
                charWidth = ((type & C3_WIDE_MASK) != 0 || (charLength == 2 && IsWideSupplementary(codePoint))) ? 2 : 1;
            }
            if (width + charWidth > textWidth) break;
            width += charWidth;
            length = i + charLength;
            i += charLength;
        }
        return text.Substring(0, length) + (suffixWidth <= maxWidth ? suffix : string.Empty);
    }

    public struct RECT { public int Left; public int Top; public int Right; public int Bottom; }

    public class WindowInfo
    {
        public IntPtr Handle;
        public string Title;
        public string ProcessName;
        public uint ProcessId;
        public int Left, Top, Right, Bottom;
        public bool Minimized;
        public string ClassName;
    }

    private delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

    [DllImport("user32.dll")]
    private static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int GetWindowText(IntPtr hWnd, StringBuilder lpString, int nMaxCount);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int GetClassName(IntPtr hWnd, StringBuilder lpClassName, int nMaxCount);

    [DllImport("user32.dll")]
    private static extern int GetWindowTextLength(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern bool IsWindowVisible(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern bool IsIconic(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern bool IsZoomed(IntPtr hWnd);

    [DllImport("user32.dll")]
    private static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);

    [DllImport("user32.dll")]
    private static extern int GetWindowLong(IntPtr hWnd, int nIndex);

    [DllImport("user32.dll")]
    private static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);

    [DllImport("user32.dll")]
    public static extern bool SetWindowPos(IntPtr hWnd, IntPtr hWndInsertAfter, int X, int Y, int cx, int cy, uint uFlags);

    [DllImport("user32.dll")]
    public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);

    [DllImport("user32.dll")]
    public static extern bool MoveWindow(IntPtr hWnd, int X, int Y, int nWidth, int nHeight, bool bRepaint);

    [DllImport("user32.dll")]
    public static extern bool SetForegroundWindow(IntPtr hWnd);

    [DllImport("kernel32.dll")]
    private static extern bool SetProcessDPIAware();

    [DllImport("kernel32.dll")]
    private static extern IntPtr OpenProcess(uint dwDesiredAccess, bool bInheritHandle, uint dwProcessId);

    [DllImport("kernel32.dll")]
    private static extern bool CloseHandle(IntPtr hObject);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, EntryPoint = "GetPackageFamilyName")]
    private static extern int GetPackageFamilyName(IntPtr hProcess, ref uint packageFamilyNameLength, StringBuilder packageFamilyName);

    [DllImport("user32.dll")]
    private static extern bool SetProcessDpiAwarenessContext(IntPtr value);

    [DllImport("dwmapi.dll")]
    private static extern int DwmGetWindowAttribute(IntPtr hwnd, int dwAttribute, out int pvAttribute, int cbAttribute);

    [DllImport("kernel32.dll")]
    private static extern IntPtr GetConsoleWindow();

    private const int GWL_EXSTYLE = -20;
    private const long WS_EX_TOOLWINDOW = 0x00000080L;
    private const long WS_EX_APPWINDOW  = 0x00040000L;
    private const int DWMWA_CLOAKED = 14;

    private static readonly HashSet<string> SkipClasses = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
    {
        "Progman", "WorkerW", "Shell_TrayWnd", "Shell_SecondaryTrayWnd",
        "Windows.UI.Core.CoreWindow", "ApplicationManager_DesktopShellWindow",
        "ForegroundStaging", "MultitaskingViewFrame", "XamlExplorerHostIslandWindow"
    };

    private const uint PROCESS_QUERY_LIMITED_INFORMATION = 0x1000;
    private const int ERROR_INSUFFICIENT_BUFFER = 122;

    private static readonly Dictionary<string, string> SkipProcessPackageFamilies = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase)
    {
        { "WDADesktopService", "Microsoft.SurfaceWirelessDisplayAdapter_8wekyb3d8bbwe" }
    };

    private static string GetProcessPackageFamilyName(uint processId)
    {
        IntPtr process = IntPtr.Zero;
        try
        {
            process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, processId);
            if (process == IntPtr.Zero) return null;

            uint length = 0;
            int result = GetPackageFamilyName(process, ref length, null);
            if (result != ERROR_INSUFFICIENT_BUFFER || length == 0) return null;

            var familyName = new StringBuilder((int)length);
            result = GetPackageFamilyName(process, ref length, familyName);
            if (result != 0) return null;
            return familyName.ToString();
        }
        catch
        {
            return null;
        }
        finally
        {
            if (process != IntPtr.Zero) CloseHandle(process);
        }
    }

    // 高 DPI 環境でも物理ピクセル座標で扱えるようにする。
    // SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2) = -4
    public static void EnableDpiAwareness()
    {
        try { if (SetProcessDpiAwarenessContext(new IntPtr(-4))) return; } catch { }
        try { SetProcessDPIAware(); } catch { }
    }

    // 画面上部の「ユーザーが切り替えられる」トップレベルウィンドウを列挙する。
    public static List<WindowInfo> GetWindows(bool includeMinimized)
    {
        var list = new List<WindowInfo>();
        IntPtr self = GetConsoleWindow();
        EnumWindows((hWnd, lParam) =>
        {
            if (hWnd == self) return true;
            if (!IsWindowVisible(hWnd)) return true;

            int len = GetWindowTextLength(hWnd);
            if (len <= 0) return true;

            long ex = (uint)GetWindowLong(hWnd, GWL_EXSTYLE);
            bool isTool = (ex & WS_EX_TOOLWINDOW) != 0;
            bool isApp  = (ex & WS_EX_APPWINDOW) != 0;
            if (isTool && !isApp) return true;

            var clsBuf = new StringBuilder(256);
            GetClassName(hWnd, clsBuf, clsBuf.Capacity);
            string className = clsBuf.ToString();
            if (SkipClasses.Contains(className)) return true;

            int cloaked = 0;
            try { DwmGetWindowAttribute(hWnd, DWMWA_CLOAKED, out cloaked, sizeof(int)); } catch { }
            if (cloaked != 0) return true;

            RECT r;
            if (!GetWindowRect(hWnd, out r)) return true;
            if (r.Right - r.Left <= 1 || r.Bottom - r.Top <= 1) return true;

            bool minimized = IsIconic(hWnd);
            if (minimized && !includeMinimized) return true;

            var sb = new StringBuilder(len + 1);
            GetWindowText(hWnd, sb, sb.Capacity);
            string title = sb.ToString().Trim();
            if (title.Length == 0) return true;

            uint pid;
            GetWindowThreadProcessId(hWnd, out pid);
            string pname = "";
            try { pname = Process.GetProcessById((int)pid).ProcessName; } catch { }

            string excludedPackageFamily;
            if (SkipProcessPackageFamilies.TryGetValue(pname, out excludedPackageFamily))
            {
                string packageFamily = GetProcessPackageFamilyName(pid);
                if (packageFamily != null && string.Equals(packageFamily, excludedPackageFamily, StringComparison.OrdinalIgnoreCase)) return true;
            }

            list.Add(new WindowInfo {
                Handle = hWnd, Title = title, ProcessName = pname, ProcessId = pid,
                Left = r.Left, Top = r.Top, Right = r.Right, Bottom = r.Bottom,
                Minimized = minimized, ClassName = className
            });
            return true;
        }, IntPtr.Zero);
        return list;
    }

    // 指定ウィンドウだけを移動・リサイズする。最大化・最小化中なら先に復元する。
    // MoveWindow を試し、失敗時は SetWindowPos でフォールバック
    public static bool PlaceWindow(IntPtr hWnd, int x, int y, int w, int h)
    {
        if (IsIconic(hWnd) || IsZoomed(hWnd)) ShowWindow(hWnd, 9); // SW_RESTORE
        if (w <= 0 || h <= 0) return false;
        bool ok = MoveWindow(hWnd, x, y, w, h, true);
        if (!ok)
        {
            const uint SWP_NOZORDER   = 0x0004;
            const uint SWP_SHOWWINDOW = 0x0040;
            ok = SetWindowPos(hWnd, IntPtr.Zero, x, y, w, h, SWP_NOZORDER | SWP_SHOWWINDOW);
        }
        SetForegroundWindow(hWnd);
        return ok;
    }

    // 診断用: ウィンドウの現在位置とサイズを文字列で取得
    public static string GetWindowRectString(IntPtr hWnd)
    {
        RECT r;
        if (GetWindowRect(hWnd, out r))
            return string.Format("({0},{1}) {2}x{3}", r.Left, r.Top, r.Right - r.Left, r.Bottom - r.Top);
        return "(failed)";
    }
}
'@

Add-Type -TypeDefinition $csharp -Language CSharp
[SnapGridNative]::EnableDpiAwareness() | Out-Null
Add-Type -AssemblyName System.Windows.Forms

# ---------------------------------------------------------------------------
# 画面描画用の小さなヘルパー
# ---------------------------------------------------------------------------
function New-Seg {
    param([string]$Text, $Fg = $null, $Bg = $null)
    return @{ T = $Text; F = $Fg; B = $Bg }
}

function Get-Cells {
    param($B)
    # 幅・高さが正の値でなければエラー
    if ($B.Width -le 0 -or $B.Height -le 0) {
        throw ("Invalid bounds: Width={0} Height={1}" -f $B.Width, $B.Height)
    }
    # 注意: 配列リテラル内で算術式を混在させると PowerShell が誤解釈するため、
    #       各座標は明示的に変数へ計算してから配列化する。
    $w1 = [int][math]::Round($B.Width / 3.0)
    $w2 = [int][math]::Round(2 * $B.Width / 3.0)
    $h1 = [int][math]::Round($B.Height / 3.0)
    $h2 = [int][math]::Round(2 * $B.Height / 3.0)

    $x0 = $B.X
    $x1 = $B.X + $w1
    $x2 = $B.X + $w2
    $x3 = $B.X + $B.Width
    $y0 = $B.Y
    $y1 = $B.Y + $h1
    $y2 = $B.Y + $h2
    $y3 = $B.Y + $B.Height

    $xs = @($x0, $x1, $x2, $x3)
    $ys = @($y0, $y1, $y2, $y3)

    $cells = New-Object System.Collections.Generic.List[object]
    for ($r = 0; $r -lt 3; $r++) {
        for ($c = 0; $c -lt 3; $c++) {
            $cells.Add([pscustomobject]@{
                X = $xs[$c] - 7
                Y = $ys[$r]
                W = $xs[$c + 1] - $xs[$c] + 15
                H = $ys[$r + 1] - $ys[$r] + 8
            })
        }
    }
    return $cells
}

function Build-GridFrame {
    param([int]$Sel, [int]$CellW = 10)
    $cw = $CellW
    $top    = [string]::Concat('┌', ((('─' * $cw) + '┬') * 2), ('─' * $cw), '┐')
    $mid    = [string]::Concat('├', ((('─' * $cw) + '┼') * 2), ('─' * $cw), '┤')
    $bottom = [string]::Concat('└', ((('─' * $cw) + '┴') * 2), ('─' * $cw), '┘')

    $lines = New-Object System.Collections.Generic.List[object]
    $lines.Add(@((New-Seg '  Windows 3x3 Snap Grid')))
    $lines.Add(@((New-Seg '  矢印キー : 区画を選ぶ    Enter : 決定    Esc / Ctrl+C : 中止' ([ConsoleColor]::DarkGray))))
    $lines.Add(@((New-Seg $top ([ConsoleColor]::DarkGray))))

    for ($r = 0; $r -lt 3; $r++) {
        for ($rowInCell = 0; $rowInCell -lt 3; $rowInCell++) {
            $segs = New-Object System.Collections.Generic.List[object]
            $segs.Add((New-Seg '│' ([ConsoleColor]::DarkGray)))
            for ($c = 0; $c -lt 3; $c++) {
                $idx = $r * 3 + $c
                $inner = ' ' * $cw
                if ($rowInCell -eq 1) {
                    $num = [string]($idx + 1)
                    $padLeft = [int][math]::Floor(($cw - $num.Length) / 2)
                    $inner = (' ' * $padLeft) + $num + (' ' * ($cw - $padLeft - $num.Length))
                }
                if ($idx -eq $Sel) {
                    $segs.Add((New-Seg $inner ([ConsoleColor]::Black) ([ConsoleColor]::Cyan)))
                } else {
                    $segs.Add((New-Seg $inner))
                }
                $segs.Add((New-Seg '│' ([ConsoleColor]::DarkGray)))
            }
            $lines.Add($segs.ToArray())
        }
        if ($r -lt 2) { $lines.Add(@((New-Seg $mid ([ConsoleColor]::DarkGray)))) }
    }

    $lines.Add(@((New-Seg $bottom ([ConsoleColor]::DarkGray))))
    $lines.Add(@((New-Seg '')))
    $lines.Add(@((New-Seg ("  選択中 : 区画 {0}  (行 {1}, 列 {2})" -f ($Sel + 1), ([int][math]::Floor($Sel / 3) + 1), (($Sel % 3) + 1)) ([ConsoleColor]::Cyan))))
    return $lines.ToArray()
}

function Build-ListFrame {
    param($Windows, [int]$Sel, [int]$Offset, [int]$VisibleRows, [int]$CellIndex)
    $maxw = [Console]::WindowWidth - 5
    $lines = New-Object System.Collections.Generic.List[object]
    $lines.Add(@((New-Seg '  Windows 3x3 Snap Grid  -  ウィンドウ選択')))
    $lines.Add(@((New-Seg '  ↑↓ / PgUp PgDn / Home End : 移動    Enter : 決定    Esc : 区画選択へ戻る' ([ConsoleColor]::DarkGray))))
    $lines.Add(@((New-Seg '')))
    $lines.Add(@((New-Seg ("  区画 {0} にはめ込むウィンドウを選んでください" -f ($CellIndex + 1)) ([ConsoleColor]::Cyan))))
    $lines.Add(@((New-Seg '')))

    $end = [Math]::Min($Windows.Count, $Offset + $VisibleRows)
    for ($i = $Offset; $i -lt $end; $i++) {
        $w = $Windows[$i]
        $text = "{0,4}. {1}  ({2})" -f ($i + 1), $w.Title, $w.ProcessName
        $text = [SnapGridNative]::TruncateDisplayCells($text, $maxw, '…')
        if ($i -eq $Sel) {
            $lines.Add(@((New-Seg ('> ' + $text) ([ConsoleColor]::Black) ([ConsoleColor]::Cyan))))
        } else {
            $lines.Add(@((New-Seg ('  ' + $text))))
        }
    }

    $footerIndex = $script:FrameHeight - 1
    while ($lines.Count -lt $footerIndex) { $lines.Add(@((New-Seg ''))) }
    $lines.Add(@((New-Seg ("  {0} / {1} 件   (↑↓ で移動)" -f ($Sel + 1), $Windows.Count) ([ConsoleColor]::DarkGray))))
    return $lines.ToArray()
}

function Show-Frame {
    param($Lines)
    $h = [Console]::WindowHeight
    $w = [Console]::WindowWidth
    $target = [Math]::Min($Lines.Count, [Math]::Min(24, $h - 1))
    if ($target -lt $script:LastFrameRows) { [Console]::Clear() }
    [Console]::SetCursorPosition(0, 0)
    for ($i = 0; $i -lt $target; $i++) {
        $segs = $Lines[$i]
        $col = 0
        foreach ($seg in $segs) {
            if ($col -ge ($w - 1)) { break }
            $t = [string]$seg.T
            $remain = ($w - 1) - $col
            $t = [SnapGridNative]::TruncateDisplayCells($t, $remain, '')
            if ($t.Length -gt 0) {
                if ($null -ne $seg.F) { [Console]::ForegroundColor = $seg.F }
                if ($null -ne $seg.B) { [Console]::BackgroundColor = $seg.B }
                [Console]::Write($t)
                [Console]::ResetColor()
                $col += [SnapGridNative]::GetDisplayCellWidth($t)
            }
        }
        if ($col -lt ($w - 1)) { [Console]::Write(' ' * (($w - 1) - $col)) }
        if ($i -lt $target - 1) { [Console]::Write("`r`n") }
    }
    $script:LastFrameRows = $target
}

function Invoke-GridSelector {
    $sel = 4  # 中央から開始
    while ($true) {
        Show-Frame -Lines (Build-GridFrame -Sel $sel)
        $k = [Console]::ReadKey($true)
        if (($k.Modifiers -band [ConsoleModifiers]::Control) -and $k.Key -eq [ConsoleKey]::C) { return -1 }
        switch ([string]$k.Key) {
            'LeftArrow'  { if (($sel % 3) -gt 0) { $sel-- } }
            'RightArrow' { if (($sel % 3) -lt 2) { $sel++ } }
            'UpArrow'    { if ($sel -ge 3) { $sel -= 3 } }
            'DownArrow'  { if ($sel -le 5) { $sel += 3 } }
            'Enter'      { return $sel }
            'Escape'     { return -1 }
        }
    }
}

function Invoke-WindowSelector {
    param($Windows, [int]$CellIndex)
    [Console]::Clear()
    $sel = 0
    $offset = 0
    $count = $Windows.Count
    while ($true) {
        $h = [Math]::Min(24, [Console]::WindowHeight - 1)
        $visible = [Math]::Max(3, $h - 7)
        if ($sel -lt $offset) { $offset = $sel }
        if ($sel -ge ($offset + $visible)) { $offset = $sel - $visible + 1 }
        if ($offset -lt 0) { $offset = 0 }

        Show-Frame -Lines (Build-ListFrame -Windows $Windows -Sel $sel -Offset $offset -VisibleRows $visible -CellIndex $CellIndex)
        $k = [Console]::ReadKey($true)
        if (($k.Modifiers -band [ConsoleModifiers]::Control) -and $k.Key -eq [ConsoleKey]::C) { return -1 }
        switch ([string]$k.Key) {
            'UpArrow'   { if ($sel -gt 0) { $sel-- } }
            'DownArrow' { if ($sel -lt ($count - 1)) { $sel++ } }
            'PageUp'    { $sel = [Math]::Max(0, $sel - $visible) }
            'PageDown'  { $sel = [Math]::Min($count - 1, $sel + $visible) }
            'Home'      { $sel = 0 }
            'End'       { $sel = $count - 1 }
            'Enter'     { return $sel }
            'Escape'    { return -1 }
        }
    }
}

# ---------------------------------------------------------------------------
# 確認用オプション
# ---------------------------------------------------------------------------
if ($ListWindows) {
    $wins = [SnapGridNative]::GetWindows($IncludeMinimized.IsPresent)
    Write-Host ("{0} 個のウィンドウ:" -f $wins.Count)
    $i = 0
    foreach ($w in $wins) {
        $i++
        Write-Host ("{0,3}. {1}  [{2}]  ({3},{4}) {5}x{6}" -f $i, $w.Title, $w.ProcessName, $w.Left, $w.Top, ($w.Right - $w.Left), ($w.Bottom - $w.Top))
    }
    return
}

if ($Preview) {
    foreach ($line in (Build-GridFrame -Sel 4)) {
        $s = ''
        foreach ($seg in $line) { $s += $seg.T }
        Write-Host $s
    }
    return
}

# ---------------------------------------------------------------------------
# 対象モニターとグリッドの計算
# ---------------------------------------------------------------------------
$screens = [System.Windows.Forms.Screen]::AllScreens
if ($MonitorIndex -lt 0) {
    $screen = [System.Windows.Forms.Screen]::PrimaryScreen
} else {
    if ($MonitorIndex -ge $screens.Count) {
        throw "MonitorIndex $MonitorIndex は範囲外です (0..$($screens.Count - 1))"
    }
    $screen = $screens[$MonitorIndex]
}

# タスクバー除く作業領域、または画面全体
$bounds = if ($WholeScreen) { $screen.Bounds } else { $screen.WorkingArea }

if ($bounds.Width -le 0 -or $bounds.Height -le 0) {
    throw ("画面サイズが不正です (W={0}, H={1})。モニター設定を確認してください。" -f $bounds.Width, $bounds.Height)
}

$cells = Get-Cells $bounds

# ---------------------------------------------------------------------------
# 対話型 UI
# ---------------------------------------------------------------------------
if ([Console]::IsInputRedirected) {
    Write-Host 'このツールは対話型コンソールで実行してください (標準入力のリダイレクトには対応していません)。' -ForegroundColor Red
    return
}

$script:FrameHeight = [Math]::Min(24, [Console]::WindowHeight - 1)
$script:LastFrameRows = 0
if ($script:FrameHeight -lt 17 -or [Console]::WindowWidth -lt 40) {
    Write-Host 'コンソールウィンドウを広げてください (最低 高さ 18 行 / 幅 40 桁)。' -ForegroundColor Yellow
    return
}

$placed = $false
$resultTitle = ''
$resultCell = $null
$resultCellIndex = -1

[Console]::CursorVisible = $false
try {
    [Console]::Clear()
    while (-not $placed) {
        $cellIndex = Invoke-GridSelector
        if ($cellIndex -lt 0) { break }

        $wins = [SnapGridNative]::GetWindows($IncludeMinimized.IsPresent)
        if ($wins.Count -eq 0) {
            [Console]::Clear()
            Write-Host '対象となるウィンドウが見つかりません。' -ForegroundColor Yellow
            Start-Sleep -Seconds 2
            continue
        }

        $winIndex = Invoke-WindowSelector -Windows $wins -CellIndex $cellIndex
        if ($winIndex -lt 0) { continue }  # 区画選択へ戻る

        $win = $wins[$winIndex]
        $cell = $cells[$cellIndex]

        # セルの幅・高さが正の値かチェック
        if ($cell.W -le 0 -or $cell.H -le 0) {
            [Console]::Clear()
            Write-Host ("エラー: 区画 {0} のサイズが不正です (W={1}, H={2})" -f ($cellIndex + 1), $cell.W, $cell.H) -ForegroundColor Red
            Write-Host "モニター設定を確認してください。" -ForegroundColor Yellow
            Start-Sleep -Seconds 3
            continue
        }

        # 配置前のウィンドウ位置を取得
        $rectBefore = @"
($($win.Left),$($win.Top)) $($($win.Right-$win.Left))x$($($win.Bottom-$win.Top))
"@

        $ok = [SnapGridNative]::PlaceWindow($win.Handle, $cell.X, $cell.Y, $cell.W, $cell.H)
        if (-not $ok) {
            [Console]::Clear()
            Write-Host ("エラー: ウィンドウ '{0}' の配置に失敗しました。" -f $win.Title) -ForegroundColor Red
            Write-Host "別のウィンドウを選択するか、Esc で中止してください。" -ForegroundColor Yellow
            Start-Sleep -Seconds 2
            continue
        }
        $placed = $true

        # 配置後のウィンドウ位置を取得 (数ms待ってから)
        Start-Sleep -Milliseconds 150
        $rectAfter = [SnapGridNative]::GetWindowRectString($win.Handle)

        $resultTitle = $win.Title
        $resultCell = $cell
        $resultCellIndex = $cellIndex
    }
}
finally {
    [Console]::ResetColor()
    [Console]::CursorVisible = $true
}

[Console]::Clear()
if ($placed) {
    Write-Host '配置しました。' -ForegroundColor Green
    Write-Host ("  ウィンドウ  : {0}" -f $resultTitle)
    Write-Host ("  区画        : {0}  (行 {1}, 列 {2})" -f ($resultCellIndex + 1), ([int][math]::Floor($resultCellIndex / 3) + 1), (($resultCellIndex % 3) + 1))
    Write-Host ("  位置/サイズ : X={0}  Y={1}  W={2}  H={3}" -f $resultCell.X, $resultCell.Y, $resultCell.W, $resultCell.H)
    Write-Host ("  配置前      : {0}" -f $rectBefore)
    Write-Host ("  配置後      : {0}" -f $rectAfter)
} else {
    Write-Host '中止しました。' -ForegroundColor Yellow
}
