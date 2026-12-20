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

function Get-Grid {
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

    return [pscustomobject]@{
        X = @($x0, $x1, $x2, $x3)
        Y = @($y0, $y1, $y2, $y3)
    }
}

function New-Region {
    param([int]$AnchorIndex, [int]$FocusIndex)
    $ar = [int][math]::Floor($AnchorIndex / 3.0)
    $ac = $AnchorIndex % 3
    $fr = [int][math]::Floor($FocusIndex / 3.0)
    $fc = $FocusIndex % 3
    $row = [math]::Min($ar, $fr)
    $col = [math]::Min($ac, $fc)
    return [pscustomobject]@{
        Row = $row
        Col = $col
        RowSpan = ([math]::Max($ar, $fr) - $row + 1)
        ColSpan = ([math]::Max($ac, $fc) - $col + 1)
    }
}

function Get-RegionRect {
    param($Grid, $Region)
    $x0 = $Grid.X[$Region.Col]
    $x1 = $Grid.X[$Region.Col + $Region.ColSpan]
    $y0 = $Grid.Y[$Region.Row]
    $y1 = $Grid.Y[$Region.Row + $Region.RowSpan]
    return [pscustomobject]@{
        X = $x0 - 7
        Y = $y0
        W = $x1 - $x0 + 15
        H = $y1 - $y0 + 8
    }
}

function Get-RegionCells {
    param($Region)
    $cells = New-Object System.Collections.Generic.List[string]
    for ($r = $Region.Row; $r -lt ($Region.Row + $Region.RowSpan); $r++) {
        for ($c = $Region.Col; $c -lt ($Region.Col + $Region.ColSpan); $c++) {
            $cells.Add([string]($r * 3 + $c + 1))
        }
    }
    return ($cells -join ',')
}

function Get-RegionLabel {
    param($Region)
    return ('区画 ' + (Get-RegionCells $Region))
}

function Get-RegionSpanText {
    param($Region)
    $rowPart = if ($Region.RowSpan -eq 1) { [string]($Region.Row + 1) } else { '{0}-{1}' -f ($Region.Row + 1), ($Region.Row + $Region.RowSpan) }
    $colPart = if ($Region.ColSpan -eq 1) { [string]($Region.Col + 1) } else { '{0}-{1}' -f ($Region.Col + 1), ($Region.Col + $Region.ColSpan) }
    return ('(行 {0}, 列 {1})' -f $rowPart, $colPart)
}

function Get-RegionText {
    param($Region)
    return ((Get-RegionLabel $Region) + '  ' + (Get-RegionSpanText $Region))
}

function Build-GridFrame {
    param($Region, [switch]$Expanding, [int]$AnchorIndex = -1, [int]$CellW = 10)
    $cw = $CellW
    $top    = [string]::Concat('┌', ((('─' * $cw) + '┬') * 2), ('─' * $cw), '┐')
    $mid    = [string]::Concat('├', ((('─' * $cw) + '┼') * 2), ('─' * $cw), '┤')
    $bottom = [string]::Concat('└', ((('─' * $cw) + '┴') * 2), ('─' * $cw), '┘')

    $r0 = $Region.Row
    $c0 = $Region.Col
    $r1 = $Region.Row + $Region.RowSpan
    $c1 = $Region.Col + $Region.ColSpan

    $lines = New-Object System.Collections.Generic.List[object]
    $lines.Add(@((New-Seg '  Windows 3x3 Snap Grid')))
    $help = if ($Expanding) { '  矢印 : 範囲指定   Space / Enter : 決定   Esc : 単一選択へ戻る' } else { '  矢印 : 区画選択   Space : 拡張選択   Enter : 決定   Esc / Ctrl+C : 中止' }
    $lines.Add(@((New-Seg $help ([ConsoleColor]::DarkGray))))
    $lines.Add(@((New-Seg $top ([ConsoleColor]::DarkGray))))

    for ($r = 0; $r -lt 3; $r++) {
        $inRow = ($r -ge $r0 -and $r -lt $r1)
        for ($rowInCell = 0; $rowInCell -lt 3; $rowInCell++) {
            $segs = New-Object System.Collections.Generic.List[object]
            $segs.Add((New-Seg '│' ([ConsoleColor]::DarkGray)))
            for ($c = 0; $c -lt 3; $c++) {
                $idx = $r * 3 + $c
                $inner = ' ' * $cw
                if ($rowInCell -eq 1) {
                    $num = if ($Expanding -and $idx -eq $AnchorIndex) { '[' + ($idx + 1) + ']' } else { [string]($idx + 1) }
                    $padLeft = [int][math]::Floor(($cw - $num.Length) / 2)
                    $inner = (' ' * $padLeft) + $num + (' ' * ($cw - $padLeft - $num.Length))
                }
                if ($inRow -and $c -ge $c0 -and $c -lt $c1) {
                    $segs.Add((New-Seg $inner ([ConsoleColor]::Black) ([ConsoleColor]::Cyan)))
                    if ($c -lt ($c1 - 1)) {
                        $segs.Add((New-Seg ' ' ([ConsoleColor]::Black) ([ConsoleColor]::Cyan)))
                    } else {
                        $segs.Add((New-Seg '│' ([ConsoleColor]::DarkGray)))
                    }
                } else {
                    $segs.Add((New-Seg $inner))
                    $segs.Add((New-Seg '│' ([ConsoleColor]::DarkGray)))
                }
            }
            $lines.Add($segs.ToArray())
        }
        if ($r -lt 2) {
            if ($r -ge $r0 -and ($r + 1) -lt $r1) {
                $segs = New-Object System.Collections.Generic.List[object]
                $segs.Add((New-Seg '├' ([ConsoleColor]::DarkGray)))
                for ($c = 0; $c -lt 3; $c++) {
                    if ($c -ge $c0 -and $c -lt $c1) {
                        $segs.Add((New-Seg (' ' * $cw) ([ConsoleColor]::Black) ([ConsoleColor]::Cyan)))
                    } else {
                        $segs.Add((New-Seg ('─' * $cw) ([ConsoleColor]::DarkGray)))
                    }
                    if ($c -lt 2) {
                        if ($c -ge $c0 -and ($c + 1) -lt $c1) {
                            $segs.Add((New-Seg ' ' ([ConsoleColor]::Black) ([ConsoleColor]::Cyan)))
                        } else {
                            $segs.Add((New-Seg '┼' ([ConsoleColor]::DarkGray)))
                        }
                    }
                }
                $segs.Add((New-Seg '┤' ([ConsoleColor]::DarkGray)))
                $lines.Add($segs.ToArray())
            } else {
                $lines.Add(@((New-Seg $mid ([ConsoleColor]::DarkGray))))
            }
        }
    }

    $lines.Add(@((New-Seg $bottom ([ConsoleColor]::DarkGray))))
    $lines.Add(@((New-Seg '')))
    if ($Expanding) {
        $status = '  拡張モード : {0}  起点 区画 {1}' -f (Get-RegionText $Region), ($AnchorIndex + 1)
    } else {
        $status = '  選択中 : {0}' -f (Get-RegionText $Region)
    }
    $lines.Add(@((New-Seg $status ([ConsoleColor]::Cyan))))
    return $lines.ToArray()
}

function Build-ListFrame {
    param($Windows, [int]$Sel, [int]$Offset, [int]$VisibleRows, $Region)
    $maxw = [Console]::WindowWidth - 5
    $lines = New-Object System.Collections.Generic.List[object]
    $lines.Add(@((New-Seg '  Windows 3x3 Snap Grid  -  ウィンドウ選択')))
    $lines.Add(@((New-Seg '  ↑↓ / PgUp PgDn / Home End : 移動    Enter : 決定    Esc : 区画選択へ戻る' ([ConsoleColor]::DarkGray))))
    $lines.Add(@((New-Seg '')))
    $lines.Add(@((New-Seg ("  {0} にはめ込むウィンドウを選んでください" -f (Get-RegionLabel $Region)) ([ConsoleColor]::Cyan))))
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
    $anchor = 4  # 中央から開始
    $focus = 4
    $expanding = $false
    while ($true) {
        if ($expanding) {
            $region = New-Region -AnchorIndex $anchor -FocusIndex $focus
            $anchorIndex = $anchor
        } else {
            $region = New-Region -AnchorIndex $focus -FocusIndex $focus
            $anchorIndex = -1
        }
        Show-Frame -Lines (Build-GridFrame -Region $region -Expanding:$expanding -AnchorIndex $anchorIndex)
        $k = [Console]::ReadKey($true)
        if (($k.Modifiers -band [ConsoleModifiers]::Control) -and $k.Key -eq [ConsoleKey]::C) { return $null }
        switch ([string]$k.Key) {
            'LeftArrow'  { if (($focus % 3) -gt 0) { $focus-- } }
            'RightArrow' { if (($focus % 3) -lt 2) { $focus++ } }
            'UpArrow'    { if ($focus -ge 3) { $focus -= 3 } }
            'DownArrow'  { if ($focus -le 5) { $focus += 3 } }
            'Spacebar'   {
                if ($expanding) { return (New-Region -AnchorIndex $anchor -FocusIndex $focus) }
                $expanding = $true
                $anchor = $focus
            }
            'Enter'      { return (New-Region -AnchorIndex $anchor -FocusIndex $focus) }
            'Escape'     {
                if ($expanding) {
                    $expanding = $false
                    $focus = $anchor
                } else {
                    return $null
                }
            }
        }
        if (-not $expanding) { $anchor = $focus }
    }
}

function Invoke-WindowSelector {
    param($Windows, $Region)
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

        Show-Frame -Lines (Build-ListFrame -Windows $Windows -Sel $sel -Offset $offset -VisibleRows $visible -Region $Region)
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
    $region = New-Region -AnchorIndex 4 -FocusIndex 4
    foreach ($line in (Build-GridFrame -Region $region)) {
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

$grid = Get-Grid $bounds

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
$resultRect = $null
$resultRegion = $null

[Console]::CursorVisible = $false
try {
    [Console]::Clear()
    while (-not $placed) {
        $region = Invoke-GridSelector
        if ($null -eq $region) { break }

        $wins = [SnapGridNative]::GetWindows($IncludeMinimized.IsPresent)
        if ($wins.Count -eq 0) {
            [Console]::Clear()
            Write-Host '対象となるウィンドウが見つかりません。' -ForegroundColor Yellow
            Start-Sleep -Seconds 2
            continue
        }

        $winIndex = Invoke-WindowSelector -Windows $wins -Region $region
        if ($winIndex -lt 0) { continue }  # 区画選択へ戻る

        $win = $wins[$winIndex]
        $rect = Get-RegionRect -Grid $grid -Region $region

        # 領域の幅・高さが正の値かチェック
        if ($rect.W -le 0 -or $rect.H -le 0) {
            [Console]::Clear()
            Write-Host ("エラー: {0} のサイズが不正です (W={1}, H={2})" -f (Get-RegionLabel $region), $rect.W, $rect.H) -ForegroundColor Red
            Write-Host "モニター設定を確認してください。" -ForegroundColor Yellow
            Start-Sleep -Seconds 3
            continue
        }

        # 配置前のウィンドウ位置を取得
        $rectBefore = @"
($($win.Left),$($win.Top)) $($($win.Right-$win.Left))x$($($win.Bottom-$win.Top))
"@

        $ok = [SnapGridNative]::PlaceWindow($win.Handle, $rect.X, $rect.Y, $rect.W, $rect.H)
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
        $resultRect = $rect
        $resultRegion = $region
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
    Write-Host ("  区画        : {0}  {1}" -f (Get-RegionCells $resultRegion), (Get-RegionSpanText $resultRegion))
    Write-Host ("  位置/サイズ : X={0}  Y={1}  W={2}  H={3}" -f $resultRect.X, $resultRect.Y, $resultRect.W, $resultRect.H)
    Write-Host ("  配置前      : {0}" -f $rectBefore)
    Write-Host ("  配置後      : {0}" -f $rectAfter)
} else {
    Write-Host '中止しました。' -ForegroundColor Yellow
}
