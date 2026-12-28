#requires -Version 5.1
<#
    S.T.A.L.K.E.R. 2 — Менеджер модов
    Локальный менеджер модов для версии игры без Steam/GOG Galaxy/Game Pass-клиентов.
    Работает с папкой игры напрямую. Ничего не скачивает и не отправляет в интернет.
#>
param(
    [switch]$NoUi,
    [switch]$ShowConsole,
    [string]$DataDir = ''
)

$ErrorActionPreference = 'Stop'
$script:AppVersion = '1.3.1'
$script:AppTitle = 'S.T.A.L.K.E.R. 2 — Менеджер модов'
$script:IsWin = ($env:OS -eq 'Windows_NT')
$script:Sep = [IO.Path]::DirectorySeparatorChar
$script:ScriptDir = $PSScriptRoot
if (-not $script:ScriptDir) { $script:ScriptDir = (Get-Location).Path }
$script:SelfPath = $PSCommandPath
$script:ShowConsole = [bool]$ShowConsole

# ---- язык интерфейса. Строки в коде написаны по-русски; T переводит их по словарю $script:EN (он заполняется ниже, в блоке словаря)
$script:Lang = 'ru'
$script:EN = New-Object 'System.Collections.Generic.Dictionary[string,string]'
$script:PluralEn = @{}

function T([string]$s) {
    if ($script:Lang -ne 'en' -or [string]::IsNullOrEmpty($s)) { return $s }
    $v = $null
    if ($script:EN.TryGetValue($s, [ref]$v)) { return $v }
    return $s
}

function Get-DefaultLang {
    try { $c = [Globalization.CultureInfo]::CurrentUICulture.TwoLetterISOLanguageName } catch { $c = 'ru' }
    if (@('ru', 'uk', 'be', 'kk') -contains $c) { return 'ru' }
    return 'en'
}

function Set-Lang([string]$lang) {
    if (@('ru', 'en') -notcontains $lang) { return }
    $script:Lang = $lang
    $st = $script:Db.Settings
    if ($st.PSObject.Properties['Lang']) { $st.Lang = $lang } else { $st | Add-Member -NotePropertyName Lang -NotePropertyValue $lang }
    Save-Db
}

function Get-ModName($m) {
    # названия, которые менеджер придумал сам (например «UE4SS (загрузчик скриптов)»), показываем на языке интерфейса
    if ($m.NameAuto) { return (T ([string]$m.Name)) }
    return [string]$m.Name
}

# Windows PowerShell 5.1 иначе может сохранять массивы в JSON как {"value":[...],"Count":N}
if ($PSVersionTable.PSVersion.Major -le 5) { try { Remove-TypeData System.Array -ErrorAction Stop } catch { } }

foreach ($asm in @('System.IO.Compression', 'System.IO.Compression.FileSystem', 'Microsoft.VisualBasic')) {
    try { Add-Type -AssemblyName $asm } catch { }
}

if (-not $DataDir) {
    $base = $env:LOCALAPPDATA
    if (-not $base) { $base = [Environment]::GetFolderPath('LocalApplicationData') }
    if (-not $base) { $base = $script:ScriptDir }
    $DataDir = Join-Path $base 'STALKER2ModManager'
}
$script:DataRoot = $DataDir
$script:DbPath = Join-Path $DataDir 'mods.json'
$script:OldConfigPath = Join-Path $DataDir 'config.json'
$script:CacheDir = Join-Path $DataDir 'cache'
$script:BackupRoot = Join-Path $DataDir 'Backups'
$script:TempRoot = Join-Path $DataDir 'tmp'
$script:LogPath = Join-Path $DataDir 'log.txt'

# ---------------------------------------------------------------- базовые утилиты

function Ensure-Dir([string]$path) {
    if ($path -and -not (Test-Path -LiteralPath $path -PathType Container)) {
        [void][IO.Directory]::CreateDirectory($path)
    }
}

function Get-InnerException($ex) {
    while ($ex.InnerException -and ($ex -is [System.Management.Automation.MethodInvocationException] -or $ex -is [System.Management.Automation.RuntimeException])) { $ex = $ex.InnerException }
    return $ex
}

function Get-FriendlyIoError($ex, [string]$fileName) {
    $e = Get-InnerException $ex
    $hr = 0
    try { $hr = $e.HResult -band 0xFFFF } catch { }
    if ($e -is [UnauthorizedAccessException] -or $hr -eq 5) {
        return ((T 'Нет прав на изменение файла ') + $fileName + (T '. Если игра установлена в Program Files — запусти менеджер от имени администратора.'))
    }
    if ($hr -eq 32 -or $hr -eq 33) {
        return ((T 'Файл ') + $fileName + (T ' занят другой программой — скорее всего, запущена игра. Закрой её и попробуй ещё раз.'))
    }
    if ($hr -eq 112 -or $hr -eq 39) { return ((T 'Не хватает места на диске для ') + $fileName + '.') }
    return ($fileName + ': ' + $e.Message)
}

$script:PumpUi = $null    # UI подставляет сюда «дай окну перерисоваться», чтобы не было «Не отвечает»
$script:LastPump = [datetime]::MinValue

function Invoke-PumpUi([switch]$Force) {
    if (-not $script:PumpUi) { return }
    $now = [datetime]::Now
    if (-not $Force -and ($now - $script:LastPump).TotalMilliseconds -lt 150) { return }
    $script:LastPump = $now
    try { & $script:PumpUi } catch { }
}

function Start-ProcessSafe([string]$file, [string]$arguments = '', [string]$workDir = '', [string]$verb = '', [switch]$Hidden, [switch]$Wait) {
    # Start-Process в Windows PowerShell спотыкается о [ ] в путях — запускаем напрямую
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $file
    $psi.Arguments = $arguments
    $psi.UseShellExecute = $true
    if ($workDir) { $psi.WorkingDirectory = $workDir }
    if ($verb) { $psi.Verb = $verb }
    if ($Hidden) { $psi.WindowStyle = [Diagnostics.ProcessWindowStyle]::Hidden }
    $p = [Diagnostics.Process]::Start($psi)
    if ($Wait) {
        if (-not $p) { return -1 }
        while (-not $p.WaitForExit(100)) { Invoke-PumpUi }
        return $p.ExitCode
    }
    return $p
}

function Copy-StreamPumped($in, $out) {
    $buf = New-Object byte[] (4MB)
    while ($true) {
        $n = $in.Read($buf, 0, $buf.Length)
        if ($n -le 0) { break }
        $out.Write($buf, 0, $n)
        Invoke-PumpUi
    }
}

function Copy-FileSafe([string]$src, [string]$dst) {
    Ensure-Dir (Split-Path -Parent $dst)
    try {
        $len = (New-Object IO.FileInfo($src)).Length
        if ($len -lt 32MB -or -not $script:PumpUi) {
            [IO.File]::Copy($src, $dst, $true)
        } else {
            $in = [IO.File]::OpenRead($src)
            try {
                $out = New-Object IO.FileStream($dst, [IO.FileMode]::Create, [IO.FileAccess]::Write, [IO.FileShare]::None)
                try { Copy-StreamPumped $in $out } finally { $out.Dispose() }
            } finally { $in.Dispose() }
        }
    } catch { throw (Get-FriendlyIoError $_.Exception ([IO.Path]::GetFileName($dst))) }
    Invoke-PumpUi
}

function Move-PathAcross([string]$src, [string]$dst) {
    # переносит файл или папку, в том числе на другой диск
    if (Test-Path -LiteralPath $src -PathType Container) {
        foreach ($f in @(Get-ChildItem -LiteralPath $src -File -Recurse -Force -ErrorAction SilentlyContinue)) {
            $rel = $f.FullName.Substring($src.TrimEnd('\', '/').Length).TrimStart('\', '/')
            Copy-FileSafe $f.FullName ([IO.Path]::Combine($dst, $rel))
        }
        [IO.Directory]::Delete($src, $true)
        return
    }
    Ensure-Dir (Split-Path -Parent $dst)
    if (Test-Path -LiteralPath $dst -PathType Leaf) { [IO.File]::Delete($dst) }
    try { [IO.File]::Move($src, $dst) }
    catch { throw (Get-FriendlyIoError $_.Exception ([IO.Path]::GetFileName($src))) }
}

function Write-Log([string]$msg) {
    try {
        Ensure-Dir $script:DataRoot
        if ((Test-Path -LiteralPath $script:LogPath) -and ((Get-Item -LiteralPath $script:LogPath).Length -gt 1MB)) {
            if (Test-Path -LiteralPath ($script:LogPath + '.old')) { [IO.File]::Delete($script:LogPath + '.old') }
            [IO.File]::Move($script:LogPath, $script:LogPath + '.old')
        }
        $line = '{0:yyyy-MM-dd HH:mm:ss}  {1}' -f (Get-Date), $msg
        [IO.File]::AppendAllText($script:LogPath, $line + [Environment]::NewLine, (New-Object Text.UTF8Encoding($false)))
    } catch { }
}

function To-Native([string]$rel) {
    if ($script:Sep -eq '\') { return $rel }
    return $rel.Replace('\', '/')
}

function Join-Rel([string]$a, [string]$b) {
    if (-not $a) { return $b }
    if (-not $b) { return $a }
    return ($a.TrimEnd('\') + '\' + $b.TrimStart('\'))
}

function Get-RelDir([string]$rel) {
    $i = $rel.LastIndexOf('\')
    if ($i -lt 0) { return '' }
    return $rel.Substring(0, $i)
}

function Get-AbsIn([string]$root, [string]$rel) {
    if (-not $rel) { return $root }
    return [IO.Path]::Combine($root, (To-Native $rel))
}

function Get-Abs([string]$rel) { return (Get-AbsIn $script:Game.Root $rel) }

function Get-RelIn([string]$root, [string]$abs) {
    $r = $root.TrimEnd('\', '/')
    if ($abs.StartsWith($r, [StringComparison]::OrdinalIgnoreCase)) {
        $abs = $abs.Substring($r.Length)
    }
    return $abs.TrimStart('\', '/').Replace('/', '\')
}

function Get-Rel([string]$abs) { return (Get-RelIn $script:Game.Root $abs) }

function Test-File([string]$p) { return (Test-Path -LiteralPath $p -PathType Leaf) }
function Test-Dir([string]$p) { return (Test-Path -LiteralPath $p -PathType Container) }

function New-ShortId { return ([guid]::NewGuid().ToString('N')).Substring(0, 10) }

function Format-Size([double]$bytes) {
    if ($bytes -ge 1GB) { return ((T '{0:0.0} ГБ') -f ($bytes / 1GB)) }
    if ($bytes -ge 1MB) { return ((T '{0:0.0} МБ') -f ($bytes / 1MB)) }
    if ($bytes -ge 1KB) { return ((T '{0:0} КБ') -f ($bytes / 1KB)) }
    return ((T '{0:0} Б') -f $bytes)
}

function Get-Plural([int]$n, [string]$one, [string]$few, [string]$many) {
    if ($script:Lang -eq 'en' -and $script:PluralEn.ContainsKey($one)) {
        $pe = $script:PluralEn[$one]
        if ($n -eq 1) { return $pe[0] }
        return $pe[1]
    }
    $n10 = $n % 10; $n100 = $n % 100
    if ($n10 -eq 1 -and $n100 -ne 11) { return $one }
    if ($n10 -ge 2 -and $n10 -le 4 -and ($n100 -lt 12 -or $n100 -gt 14)) { return $few }
    return $many
}

function Get-Sha1Hex([string]$text) {
    $sha = [Security.Cryptography.SHA1]::Create()
    try {
        $bytes = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($text))
        return ([BitConverter]::ToString($bytes)).Replace('-', '').ToLowerInvariant()
    } finally { $sha.Dispose() }
}

function Get-Cp1251 {
    try { return [Text.Encoding]::GetEncoding(1251) } catch { }
    try {
        [Text.Encoding]::RegisterProvider([Text.CodePagesEncodingProvider]::Instance)
        return [Text.Encoding]::GetEncoding(1251)
    } catch { return [Text.Encoding]::Default }
}

function Read-TextSmart([string]$path, [int]$maxChars = 4000) {
    $bytes = [IO.File]::ReadAllBytes($path)
    if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
        $text = [Text.Encoding]::UTF8.GetString($bytes, 3, $bytes.Length - 3)
    } elseif ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFF -and $bytes[1] -eq 0xFE) {
        $text = [Text.Encoding]::Unicode.GetString($bytes, 2, $bytes.Length - 2)
    } elseif ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFE -and $bytes[1] -eq 0xFF) {
        $text = [Text.Encoding]::BigEndianUnicode.GetString($bytes, 2, $bytes.Length - 2)
    } else {
        try {
            $strict = New-Object Text.UTF8Encoding($false, $true)
            $text = $strict.GetString($bytes)
        } catch {
            $text = (Get-Cp1251).GetString($bytes)
        }
    }
    $text = $text.Replace("`r`n", "`n").Replace("`r", "`n").Trim()
    if ($text.Length -gt $maxChars) { $text = $text.Substring(0, $maxChars).TrimEnd() + ' …' }
    return $text
}

function Write-TextUtf8([string]$path, [string]$text) {
    [IO.File]::WriteAllText($path, $text, (New-Object Text.UTF8Encoding($false)))
}

# ---------------------------------------------------------------- маленькие помощники на C# (компилируются Windows один раз при запуске)

$script:HelpersCs = @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

namespace S2MM
{
    public static class Native
    {
        [DllImport("dwmapi.dll")]
        public static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int value, int size);
        [DllImport("kernel32.dll")]
        public static extern IntPtr GetConsoleWindow();
        [DllImport("user32.dll")]
        public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    }

    public static class Recycle
    {
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct SHFILEOPSTRUCT
        {
            public IntPtr hwnd;
            public uint wFunc;
            public string pFrom;
            public string pTo;
            public ushort fFlags;
            public bool fAnyOperationsAborted;
            public IntPtr hNameMappings;
            public string lpszProgressTitle;
        }

        [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
        private static extern int SHFileOperation(ref SHFILEOPSTRUCT op);

        // В корзину без вопросов; если файл нельзя положить в корзину, Windows спросит про безвозвратное удаление.
        public static int ToRecycleBin(string path, ref bool aborted)
        {
            SHFILEOPSTRUCT op = new SHFILEOPSTRUCT();
            op.wFunc = 3;
            op.pFrom = path + "\0\0";
            op.fFlags = (ushort)(0x0040 | 0x0010 | 0x0004 | 0x4000);
            int r = SHFileOperation(ref op);
            aborted = op.fAnyOperationsAborted;
            return r;
        }
    }

    public static class Conflicts
    {
        // keysPerUnit[i] — нормализованные пути файлов i-го мода.
        // Возвращает массив { ключ, int[] номера модов, int позиция ключа у первого мода }.
        public static object[] Find(string[][] keysPerUnit)
        {
            Dictionary<string, int[]> first = new Dictionary<string, int[]>(StringComparer.Ordinal);
            Dictionary<string, List<int>> coll = new Dictionary<string, List<int>>(StringComparer.Ordinal);
            for (int i = 0; i < keysPerUnit.Length; i++)
            {
                string[] ks = keysPerUnit[i];
                if (ks == null) continue;
                for (int p = 0; p < ks.Length; p++)
                {
                    string k = ks[p];
                    if (k == null) continue;
                    int[] o;
                    if (first.TryGetValue(k, out o))
                    {
                        List<int> l;
                        if (!coll.TryGetValue(k, out l))
                        {
                            l = new List<int>();
                            l.Add(o[0]);
                            coll[k] = l;
                        }
                        l.Add(i);
                    }
                    else
                    {
                        first[k] = new int[] { i, p };
                    }
                }
            }
            List<object> res = new List<object>();
            foreach (KeyValuePair<string, List<int>> kv in coll)
            {
                res.Add(new object[] { kv.Key, kv.Value.ToArray(), first[kv.Key][1] });
            }
            return res.ToArray();
        }

        // Returns the items of 'small' that also exist in 'big'.
        public static string[] Common(string[] small, string[] big)
        {
            List<string> res = new List<string>();
            if (small == null || big == null || small.Length == 0 || big.Length == 0) return res.ToArray();
            HashSet<string> set = new HashSet<string>(big, StringComparer.Ordinal);
            for (int i = 0; i < small.Length; i++)
            {
                if (small[i] != null && set.Contains(small[i])) res.Add(small[i]);
            }
            return res.ToArray();
        }
    }
}
'@

function Initialize-Helpers {
    if (('S2MM.Conflicts' -as [type]) -and ([S2MM.Conflicts].GetMethod('Common'))) { return }
    try { Add-Type -TypeDefinition $script:HelpersCs -ErrorAction Stop }
    catch { Write-Log ('Помощники C# не скомпилировались (будет медленнее, но всё работает): ' + $_.Exception.Message) }
}

# ---------------------------------------------------------------- папка игры

$script:Game = $null

function Resolve-GameRoot([string]$path) {
    if ([string]::IsNullOrWhiteSpace($path)) { return $null }
    try { $p = [IO.Path]::GetFullPath($path.Trim().Trim('"')) } catch { return $null }
    if (Test-File $p) { $p = Split-Path -Parent $p }
    if (-not (Test-Dir $p)) { return $null }
    $cur = $p
    for ($i = 0; $i -lt 8 -and $cur; $i++) {
        if (Test-Dir (Get-AbsIn $cur 'Stalker2\Content\Paks')) { return $cur.TrimEnd('\', '/') }
        if (Test-Dir (Get-AbsIn $cur 'Content\Stalker2\Content\Paks')) { return (Get-AbsIn $cur 'Content').TrimEnd('\', '/') }
        $parent = Split-Path -Parent $cur
        if (-not $parent -or $parent -eq $cur) { break }
        $cur = $parent
    }
    # пользователь мог выбрать папку, внутри которой лежит игра
    try {
        foreach ($c in @(Get-ChildItem -LiteralPath $p -Directory -ErrorAction SilentlyContinue)) {
            if (Test-Dir (Get-AbsIn $c.FullName 'Stalker2\Content\Paks')) { return $c.FullName.TrimEnd('\', '/') }
            if (Test-Dir (Get-AbsIn $c.FullName 'Content\Stalker2\Content\Paks')) { return (Get-AbsIn $c.FullName 'Content').TrimEnd('\', '/') }
        }
    } catch { }
    return $null
}

function New-GameLayout([string]$root) {
    $g = [ordered]@{
        Root     = $root
        PaksRel  = 'Stalker2\Content\Paks'
        ModsRel  = 'Stalker2\Content\Paks\~mods'
        LogicRel = 'Stalker2\Content\Paks\LogicMods'
        BinRel   = 'Stalker2\Binaries\Win64'
        Platform = 'Win64'
        Exe      = ''
        IsGamePass = $false
    }
    foreach ($plat in @('Win64', 'WinGDK')) {
        $b = "Stalker2\Binaries\$plat"
        if (Test-Dir (Get-AbsIn $root $b)) { $g.BinRel = $b; $g.Platform = $plat; break }
    }
    if ($g.Platform -eq 'WinGDK') { $g.IsGamePass = $true }
    foreach ($c in @('Stalker2.exe', "$($g.BinRel)\Stalker2-$($g.Platform)-Shipping.exe")) {
        if (Test-File (Get-AbsIn $root $c)) { $g.Exe = $c; break }
    }
    return [pscustomobject]$g
}

function Test-GameWritable {
    $g = $script:Game
    if (-not $g) { return $false }
    $dir = Get-Abs $g.PaksRel
    $probe = Join-Path $dir ('.s2mm-write-test-' + [guid]::NewGuid().ToString('N').Substring(0, 6))
    try {
        [IO.File]::WriteAllText($probe, 'test')
        [IO.File]::Delete($probe)
        return $true
    } catch { return $false }
}

function Set-Game([string]$root) {
    if (-not $root) { $script:Game = $null; return }
    $script:Game = New-GameLayout $root
    $script:Game | Add-Member -NotePropertyName Writable -NotePropertyValue (Test-GameWritable)
}

function Find-GameInstalls {
    $found = New-Object System.Collections.ArrayList
    $seen = @{}
    $try = {
        param($p)
        try {
            $r = Resolve-GameRoot $p
            if ($r -and -not $seen.ContainsKey($r.ToLowerInvariant())) { $seen[$r.ToLowerInvariant()] = 1; [void]$found.Add($r) }
        } catch { }
    }
    # 1) менеджер положили внутрь папки игры
    & $try $script:ScriptDir
    if ($script:IsWin) {
        # 2) записи установщиков (в т.ч. установки «с диска»)
        $keys = @(
            'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
            'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
            'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
        )
        foreach ($k in $keys) {
            try {
                foreach ($e in @(Get-ItemProperty -Path $k -ErrorAction SilentlyContinue)) {
                    $dn = [string]$e.DisplayName
                    if ($dn -match '(?i)s\.?t\.?a\.?l\.?k\.?e\.?r\.?\s*2|сталкер\s*2') {
                        if ($e.InstallLocation) { & $try ([string]$e.InstallLocation) }
                        if ($e.InstallDir) { & $try ([string]$e.InstallDir) }
                    }
                }
            } catch { }
        }
        foreach ($k in @('HKLM:\SOFTWARE\WOW6432Node\GOG.com\Games\*', 'HKLM:\SOFTWARE\GOG.com\Games\*')) {
            try {
                foreach ($e in @(Get-ItemProperty -Path $k -ErrorAction SilentlyContinue)) {
                    if ([string]$e.gameName -match '(?i)s\.?t\.?a\.?l\.?k\.?e\.?r\.?\s*2') { & $try ([string]$e.path) }
                }
            } catch { }
        }
    }
    # 3) типичные папки на всех дисках
    $drives = @()
    try {
        $drives = @([IO.DriveInfo]::GetDrives() | Where-Object {
                try { ($_.DriveType -eq 'Fixed' -or $_.DriveType -eq 'Removable') -and $_.IsReady } catch { $false }
            } | ForEach-Object { $_.RootDirectory.FullName })
    } catch { }
    $subs = @('', 'Games', 'Game', 'Игры', 'GOG Games', 'GOG', 'Program Files', 'Program Files (x86)',
        'Program Files (x86)\GOG Galaxy\Games', 'Program Files\GOG Galaxy\Games', 'XboxGames',
        'SteamLibrary\steamapps\common', 'Steam\steamapps\common', 'Program Files (x86)\Steam\steamapps\common',
        'Epic Games', 'Torrent', 'Torrents', 'Downloads')
    foreach ($d in $drives) {
        if (-not $script:IsWin) { continue }
        foreach ($s in $subs) {
            $parent = $d
            if ($s) { $parent = Join-Path $d (To-Native $s) }
            if (-not (Test-Dir $parent)) { continue }
            foreach ($c in @(Get-ChildItem -LiteralPath $parent -Directory -ErrorAction SilentlyContinue)) {
                if ($c.Name -match '(?i)stalker|сталкер|chornobyl|chernobyl') { & $try $c.FullName }
            }
        }
    }
    return @($found)
}

# ---------------------------------------------------------------- чтение .pak (индекс файлов)

$script:PakMagic = [uint32]0x5A6F12E1

function Read-FString([IO.BinaryReader]$r) {
    $len = $r.ReadInt32()
    if ($len -eq 0) { return '' }
    if ($len -gt 0) {
        if ($len -gt 65536) { throw 'bad string length' }
        $b = $r.ReadBytes($len)
        if ($b.Length -ne $len) { throw 'unexpected end of data' }
        $n = $len
        if ($b[$n - 1] -eq 0) { $n-- }
        return [Text.Encoding]::UTF8.GetString($b, 0, $n)
    }
    if ($len -lt -65536) { throw 'bad string length' }
    $cnt = - $len
    $b = $r.ReadBytes($cnt * 2)
    if ($b.Length -ne $cnt * 2) { throw 'unexpected end of data' }
    return ([Text.Encoding]::Unicode.GetString($b)).TrimEnd([char]0)
}

function Open-ReadShared([string]$path) {
    return (New-Object IO.FileStream($path, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete)))
}

function Normalize-MountPoint([string]$mount) {
    $mp = $mount.Replace('\', '/')
    while ($mp.StartsWith('../')) { $mp = $mp.Substring(3) }
    $mp = $mp.TrimStart('/')
    if ($mp -and -not $mp.EndsWith('/')) { $mp += '/' }
    return $mp
}

function Read-PakIndex([string]$path) {
    $res = @{ Status = 'error'; Files = @(); Version = 0; Message = '' }
    $fs = $null
    try {
        $fs = Open-ReadShared $path
        $br = New-Object IO.BinaryReader($fs)
        $len = $fs.Length
        $found = $null
        foreach ($c in @(@(221, 17), @(222, 17), @(189, 17), @(61, 17), @(45, 1), @(44, 0))) {
            $size = $c[0]; $mo = $c[1]
            if ($len -lt $size) { continue }
            $fs.Position = $len - $size + $mo
            $magic = $br.ReadUInt32()
            if ($magic -ne $script:PakMagic) { continue }
            $ver = [int]$br.ReadUInt32()
            $ok = $false
            switch ($size) {
                221 { $ok = ($ver -eq 8 -or $ver -eq 10 -or $ver -eq 11) }
                222 { $ok = ($ver -eq 9) }
                189 { $ok = ($ver -eq 8) }
                61 { $ok = ($ver -eq 7) }
                45 { $ok = ($ver -ge 4 -and $ver -le 6) }
                44 { $ok = ($ver -ge 1 -and $ver -le 3) }
            }
            if (-not $ok) { continue }
            $idxOff = $br.ReadInt64()
            $idxLen = $br.ReadInt64()
            $enc = $false
            if ($mo -ge 1) {
                $fs.Position = $len - $size + $mo - 1
                $enc = ($br.ReadByte() -ne 0)
            }
            $found = @{ Ver = $ver; Off = $idxOff; Len = $idxLen; Enc = $enc; V8A = ($size -eq 189) }
            break
        }
        if (-not $found) { $res.Status = 'unknown'; $res.Message = 'не похоже на .pak'; return $res }
        $res.Version = $found.Ver
        if ($found.Enc) { $res.Status = 'encrypted'; $res.Message = 'список файлов зашифрован'; return $res }
        if ($found.Off -lt 0 -or $found.Len -le 0 -or ($found.Off + $found.Len) -gt $len -or $found.Len -gt 256MB) {
            $res.Message = 'повреждённый индекс'; return $res
        }
        $fs.Position = $found.Off
        $idx = $br.ReadBytes([int]$found.Len)
        $ir = New-Object IO.BinaryReader((New-Object IO.MemoryStream(, $idx)))
        $mount = Normalize-MountPoint (Read-FString $ir)
        $count = $ir.ReadUInt32()
        $files = New-Object System.Collections.Generic.List[string]
        if ($found.Ver -ge 10) {
            [void]$ir.ReadUInt64()
            if ($ir.ReadUInt32() -ne 0) { [void]$ir.ReadBytes(36) }
            if ($ir.ReadUInt32() -ne 0) {
                $fdiOff = $ir.ReadInt64(); $fdiLen = $ir.ReadInt64(); [void]$ir.ReadBytes(20)
                if ($fdiOff -lt 0 -or $fdiLen -lt 0 -or ($fdiOff + $fdiLen) -gt $len -or $fdiLen -gt 256MB) { throw 'bad directory index' }
                $fs.Position = $fdiOff
                $fdi = $br.ReadBytes([int]$fdiLen)
                $fr = New-Object IO.BinaryReader((New-Object IO.MemoryStream(, $fdi)))
                $dirCount = $fr.ReadUInt32()
                if ($dirCount -gt 2000000) { throw 'bad directory count' }
                for ($d = 0; $d -lt $dirCount; $d++) {
                    $dn = (Read-FString $fr).TrimStart('/')
                    $fc = $fr.ReadUInt32()
                    if ($fc -gt 2000000) { throw 'bad file count' }
                    for ($k = 0; $k -lt $fc; $k++) {
                        $fn = Read-FString $fr
                        $loc = $fr.ReadInt32()
                        if ($loc -eq [int]::MinValue) { continue }
                        $files.Add($mount + $dn + $fn)
                    }
                }
            } else {
                $res.Status = 'noindex'; $res.Message = 'в архиве нет списка имён файлов'
                return $res
            }
        } else {
            if ($count -gt 2000000) { throw 'bad entry count' }
            for ($i = 0; $i -lt $count; $i++) {
                $fn = Read-FString $ir
                $files.Add($mount + $fn.TrimStart('/'))
                [void]$ir.ReadBytes(24)
                if ($found.V8A) { $comp = [uint32]$ir.ReadByte() } else { $comp = $ir.ReadUInt32() }
                if ($found.Ver -eq 1) { [void]$ir.ReadInt64() }
                [void]$ir.ReadBytes(20)
                if ($found.Ver -ge 3) {
                    if ($comp -ne 0) {
                        $bc = $ir.ReadUInt32()
                        if ($bc -gt 10000000) { throw 'bad block count' }
                        [void]$ir.ReadBytes([int]($bc * 16))
                    }
                    [void]$ir.ReadByte()
                    [void]$ir.ReadUInt32()
                }
            }
        }
        $res.Files = $files.ToArray()
        $res.Status = 'ok'
        return $res
    } catch {
        $res.Status = 'error'
        $res.Message = $_.Exception.Message
        return $res
    } finally {
        if ($fs) { $fs.Dispose() }
    }
}

function Read-UtocIndex([string]$path) {
    $res = @{ Status = 'error'; Files = @(); Version = 0; Message = '' }
    $fs = $null
    try {
        $fs = Open-ReadShared $path
        $br = New-Object IO.BinaryReader($fs)
        $h = $br.ReadBytes(144)
        if ($h.Length -lt 144) { $res.Status = 'unknown'; return $res }
        if ([Text.Encoding]::ASCII.GetString($h, 0, 16) -ne '-==--==--==--==-') { $res.Status = 'unknown'; $res.Message = 'не похоже на .utoc'; return $res }
        $ver = [int]$h[16]
        $res.Version = $ver
        $hdrSize = [long][BitConverter]::ToUInt32($h, 20)
        $entryCount = [long][BitConverter]::ToUInt32($h, 24)
        $blockCount = [long][BitConverter]::ToUInt32($h, 28)
        $methodCount = [long][BitConverter]::ToUInt32($h, 36)
        $methodLen = [long][BitConverter]::ToUInt32($h, 40)
        $dirIdxSize = [long][BitConverter]::ToUInt32($h, 48)
        $flags = [int]$h[80]
        $seeds = [long][BitConverter]::ToUInt32($h, 84)
        $noHash = [long][BitConverter]::ToUInt32($h, 96)
        if ($flags -band 2) { $res.Status = 'encrypted'; $res.Message = 'список файлов зашифрован'; return $res }
        if (-not ($flags -band 8) -or $dirIdxSize -le 0) { $res.Status = 'noindex'; $res.Message = 'в контейнере нет списка имён файлов'; return $res }
        $off = $hdrSize + $entryCount * 12 + $entryCount * 10
        if ($ver -ge 5) { $off += $seeds * 4 + $noHash * 4 } elseif ($ver -ge 4) { $off += $seeds * 4 }
        $off += $blockCount * 12 + $methodCount * $methodLen
        if ($flags -band 4) {
            $fs.Position = $off
            $hs = [long]$br.ReadInt32()
            $off += 4 + $hs * 2 + $blockCount * 20
        }
        if ($off + $dirIdxSize -gt $fs.Length -or $dirIdxSize -gt 256MB) { throw 'bad directory index' }
        $fs.Position = $off
        $buf = $br.ReadBytes([int]$dirIdxSize)
        $r = New-Object IO.BinaryReader((New-Object IO.MemoryStream(, $buf)))
        $mount = Normalize-MountPoint (Read-FString $r)
        $dc = $r.ReadInt32()
        if ($dc -lt 0 -or $dc -gt 5000000) { throw 'bad dir count' }
        $dName = New-Object 'uint32[]' $dc; $dChild = New-Object 'uint32[]' $dc; $dNext = New-Object 'uint32[]' $dc; $dFile = New-Object 'uint32[]' $dc
        for ($i = 0; $i -lt $dc; $i++) { $dName[$i] = $r.ReadUInt32(); $dChild[$i] = $r.ReadUInt32(); $dNext[$i] = $r.ReadUInt32(); $dFile[$i] = $r.ReadUInt32() }
        $fc = $r.ReadInt32()
        if ($fc -lt 0 -or $fc -gt 10000000) { throw 'bad file count' }
        $fName = New-Object 'uint32[]' $fc; $fNext = New-Object 'uint32[]' $fc
        for ($i = 0; $i -lt $fc; $i++) { $fName[$i] = $r.ReadUInt32(); $fNext[$i] = $r.ReadUInt32(); [void]$r.ReadUInt32() }
        $sc = $r.ReadInt32()
        if ($sc -lt 0 -or $sc -gt 10000000) { throw 'bad string count' }
        $strs = New-Object 'string[]' $sc
        for ($i = 0; $i -lt $sc; $i++) { $strs[$i] = Read-FString $r }
        $none = [uint32]::MaxValue
        $files = New-Object System.Collections.Generic.List[string]
        if ($dc -gt 0) {
            $stack = New-Object System.Collections.Stack
            $stack.Push(@([uint32]0, ''))
            $guard = 0
            while ($stack.Count -gt 0) {
                $guard++
                if ($guard -gt 5000000) { throw 'directory loop' }
                $item = $stack.Pop()
                $di = [int]$item[0]; $prefix = [string]$item[1]
                if ($di -ge $dc) { continue }
                $nm = $dName[$di]
                if ($nm -ne $none -and $nm -lt $sc) { $prefix = $prefix + $strs[$nm] + '/' }
                $fi = $dFile[$di]
                $fguard = 0
                while ($fi -ne $none -and $fi -lt $fc -and $fguard -lt 10000000) {
                    $fguard++
                    $fnm = $fName[$fi]
                    if ($fnm -lt $sc) { $files.Add($mount + $prefix + $strs[$fnm]) }
                    $fi = $fNext[$fi]
                }
                $ci = $dChild[$di]
                $cguard = 0
                while ($ci -ne $none -and $ci -lt $dc -and $cguard -lt 5000000) {
                    $cguard++
                    $stack.Push(@($ci, $prefix))
                    $ci = $dNext[$ci]
                }
            }
        }
        $res.Files = $files.ToArray()
        $res.Status = 'ok'
        return $res
    } catch {
        $res.Status = 'error'
        $res.Message = $_.Exception.Message
        return $res
    } finally {
        if ($fs) { $fs.Dispose() }
    }
}

# ---------------------------------------------------------------- что мод меняет (по путям внутри архива)

# Порядок важен: первое совпадение побеждает. Пути сравниваются в нижнем регистре со слэшем '/'.
$script:IgnorePattern = '(^|/)(assetregistry\.bin|shaderarchive-[^/]*|shaderassetinfo-[^/]*)$|\.(ushaderbytecode|upipelinecache|ushadercode)$'
$script:AssetPattern = '\.(uasset|uexp|ubulk|uptnl|umap|bnk|wem|locres|locmeta|ufont|ttf|otf|png|bik|bk2|mp4)$'

# ассеты движка (модели, текстуры, звук…): классифицируем по типу ассета
$script:AssetRules = @(
    @('Интерфейс', '/ui/|/hud|widget|/wbp_|/icons?/|/fonts?/|\.(ufont|ttf|otf)$|/menus?/|crosshair|compass|minimap|/umg/'),
    @('Тексты и перевод', 'localization|\.(locres|locmeta)$|stringtable'),
    @('Звук', '\.(bnk|wem)$|wwise|/audio|/sounds?/|/music|/sfx'),
    @('Анимации', '/anim|/a_[^/]*$|/am_[^/]*$|/abp_[^/]*$|montage'),
    @('Визуальные эффекты', '/vfx|/fx/|niagara|/particles|/ps_[^/]*$'),
    @('Освещение и цвет', 'postprocess|lighting|/luts?/|colorgrad|exposure|bloom'),
    @('Мир и локации', '\.umap$|/maps?/|/levels?/|worldmap|landscape|/world'),
    @('Видео', '\.(bik|bk2|mp4)$|/movies?/'),
    @('Текстуры', '/textures?/|/t_[^/]*$|\.png$'),
    @('Материалы', '/materials?/|/m_[^/]*$|/mi_[^/]*$|/mf_[^/]*$'),
    @('Модели', '/meshes/|/mesh/|/sm_[^/]*$|/sk_[^/]*$|/skeletal'),
    @('Игровая логика', '/blueprints?/|/bp_[^/]*$|/b_[^/]*$'),
    @('Прочие ассеты', '.')
)

# конфиги игры (GameData/*.cfg и т.п.): классифицируем по смыслу
$script:CfgRules = @(
    @('Патроны', 'ammo|cartridge|bullet'),
    @('Оружие', 'weapon|grenade|melee|knife|/scopes?/|silencer|muzzle|attachprototypes|/attach'),
    @('Броня', 'armor|armour|outfit|helmet|exoskeleton|backpack'),
    @('Апгрейды', 'upgrade'),
    @('Артефакты', 'artifact'),
    @('Медицина и еда', 'consumable|medkit|/food|drink|bandage|/drugs?/'),
    @('Торговля', 'trade|trader|barter|/prices?|economy'),
    @('Лут и тайники', 'itemgenerator|loot|dropprototypes|/drop|stash|reward'),
    @('Износ и ремонт', 'durab|repair|qualityprototypes|/condition'),
    @('Фракции и отношения', 'relation|faction'),
    @('Поведение ИИ', '/ai/|aiprototypes|/ai[a-z]*prototypes|behavio|combat|tactic|perception|smartobject|/aiglobal'),
    @('Спавн и A-Life', 'spawn|alife|a-life|lair|squad|population|scenario'),
    @('Мутанты и НПС', 'mutant|creature|monster|npcprototypes|npcobj|/npcs?/|/characters?/'),
    @('Персонажи и игрок', 'objprototypes|player|stamina|/pawn'),
    @('Сложность', 'difficult'),
    @('Эффекты и урон', 'effectprototypes|/effects?/|bleed|radiation|hitprototypes|damage|protection|immun'),
    @('Аномалии и выбросы', 'anomal|emission|psy'),
    @('Погода', 'weather|/sky|fog|climate|/rain'),
    @('Квесты', 'quest|journal|marker'),
    @('Диалоги', 'dialog'),
    @('Общие параметры', 'corevariables|globalvariables|gameconstants|/core/'),
    @('Интерфейс', '/ui/|/hud|widget|crosshair|compass|minimap'),
    @('Звук', '/audio|/sounds?/|/music'),
    @('Настройки движка', '\.ini$|/config/'),
    @('Игровые параметры', '\.(cfg|json|xml|txt|lua)$')
)

$script:AreaToCategory = @{
    'Патроны' = 'Оружие'; 'Оружие' = 'Оружие'
    'Броня' = 'Снаряжение'; 'Апгрейды' = 'Снаряжение'
    'Артефакты' = 'Предметы и лут'; 'Медицина и еда' = 'Предметы и лут'; 'Лут и тайники' = 'Предметы и лут'; 'Износ и ремонт' = 'Предметы и лут'
    'Торговля' = 'Торговля'
    'Фракции и отношения' = 'НПС и мутанты'; 'Поведение ИИ' = 'НПС и мутанты'; 'Спавн и A-Life' = 'НПС и мутанты'; 'Мутанты и НПС' = 'НПС и мутанты'
    'Персонажи и игрок' = 'Геймплей'; 'Сложность' = 'Геймплей'; 'Эффекты и урон' = 'Геймплей'; 'Общие параметры' = 'Геймплей'; 'Игровые параметры' = 'Геймплей'; 'Игровая логика' = 'Геймплей'
    'Аномалии и выбросы' = 'Мир и погода'; 'Погода' = 'Мир и погода'; 'Мир и локации' = 'Мир и погода'
    'Квесты' = 'Квесты и диалоги'; 'Диалоги' = 'Квесты и диалоги'
    'Тексты и перевод' = 'Интерфейс и тексты'; 'Интерфейс' = 'Интерфейс и тексты'
    'Звук' = 'Звук'
    'Анимации' = 'Анимации'
    'Текстуры' = 'Графика'; 'Материалы' = 'Графика'; 'Модели' = 'Графика'; 'Визуальные эффекты' = 'Графика'; 'Освещение и цвет' = 'Графика'; 'Видео' = 'Графика'; 'Прочие ассеты' = 'Другое'
    'Настройки движка' = 'Производительность'
}

$script:Categories = @('Оружие', 'Снаряжение', 'Предметы и лут', 'Торговля', 'НПС и мутанты', 'Мир и погода', 'Геймплей',
    'Графика', 'Интерфейс и тексты', 'Звук', 'Анимации', 'Квесты и диалоги', 'Производительность', 'Исправления',
    'Скрипты и утилиты', 'Другое')

# ключевые слова в названии мода -> категория (проверяются по словам)
$script:NameRules = @(
    @('Скрипты и утилиты', @('ue4ss', 'framework', 'loader', 'lua', 'asi', 'reshade', 'скрипт')),
    @('Производительность', @('performance', 'fps', 'stutter', 'optimization', 'optimized', 'optimizer', 'optimize', 'dlss', 'fsr', 'fsr3', 'xess', 'upscaler', 'framegen', 'optiscaler', 'производительность', 'оптимизация')),
    @('Оружие', @('weapon', 'weapons', 'gun', 'guns', 'rifle', 'rifles', 'pistol', 'pistols', 'shotgun', 'sniper', 'recoil', 'ballistic', 'ballistics', 'scope', 'scopes', 'ammo', 'reload', 'firearm', 'firearms', 'grenade', 'grenades', 'оружие', 'оружия', 'ствол', 'стволы', 'патроны', 'отдача')),
    @('Снаряжение', @('armor', 'armour', 'armors', 'outfit', 'outfits', 'suit', 'suits', 'helmet', 'helmets', 'exo', 'exoskeleton', 'backpack', 'gear', 'upgrade', 'upgrades', 'броня', 'брони', 'костюм', 'костюмы', 'шлем', 'апгрейд', 'апгрейды')),
    @('Торговля', @('trade', 'trader', 'traders', 'trading', 'price', 'prices', 'economy', 'money', 'vendor', 'vendors', 'barter', 'торговля', 'торговцы', 'цены', 'экономика')),
    @('Предметы и лут', @('loot', 'item', 'items', 'artifact', 'artifacts', 'stash', 'stashes', 'drop', 'drops', 'consumable', 'consumables', 'medkit', 'medkits', 'food', 'repair', 'durability', 'лут', 'тайник', 'тайники', 'артефакт', 'артефакты', 'предметы', 'ремонт')),
    @('НПС и мутанты', @('ai', 'npc', 'npcs', 'enemy', 'enemies', 'mutant', 'mutants', 'faction', 'factions', 'spawn', 'spawns', 'alife', 'squad', 'squads', 'stalkers', 'bandit', 'bandits', 'monolith', 'нпс', 'мутанты', 'мутант', 'спавн', 'группировки', 'враги')),
    @('Мир и погода', @('weather', 'rain', 'storm', 'fog', 'sky', 'night', 'nights', 'emission', 'emissions', 'anomaly', 'anomalies', 'blowout', 'погода', 'аномалии', 'выброс', 'выбросы', 'ночь', 'ночи')),
    @('Графика', @('graphic', 'graphics', 'visual', 'visuals', 'texture', 'textures', 'lighting', 'light', 'shader', 'shaders', 'color', 'colour', 'lut', '4k', 'hd', 'sharpen', 'sharpening', 'retexture', 'графика', 'текстуры', 'освещение')),
    @('Интерфейс и тексты', @('ui', 'hud', 'interface', 'inventory', 'map', 'minimap', 'crosshair', 'reticle', 'menu', 'font', 'fonts', 'icon', 'icons', 'compass', 'marker', 'markers', 'localization', 'translation', 'русификатор', 'перевод', 'интерфейс', 'худ', 'прицел', 'карта')),
    @('Звук', @('sound', 'sounds', 'audio', 'music', 'ambient', 'voice', 'voices', 'radio', 'sfx', 'звук', 'звуки', 'музыка', 'озвучка')),
    @('Анимации', @('animation', 'animations', 'anim', 'anims', 'анимации', 'анимация')),
    @('Квесты и диалоги', @('quest', 'quests', 'dialog', 'dialogue', 'dialogues', 'story', 'квест', 'квесты', 'диалоги')),
    @('Исправления', @('fix', 'fixes', 'fixed', 'bugfix', 'bugfixes', 'bug', 'bugs', 'patch', 'hotfix', 'unofficial', 'фикс', 'исправление', 'исправления', 'патч')),
    @('Геймплей', @('gameplay', 'hardcore', 'realistic', 'realism', 'survival', 'balance', 'rebalance', 'weight', 'carry', 'stamina', 'health', 'hunger', 'sleep', 'bleed', 'bleeding', 'difficulty', 'overhaul', 'immersion', 'immersive', 'геймплей', 'хардкор', 'реализм', 'вес', 'выносливость', 'баланс'))
)

$script:RxOpt = [System.Text.RegularExpressions.RegexOptions]::Compiled
$script:IgnoreRx = New-Object System.Text.RegularExpressions.Regex($script:IgnorePattern, $script:RxOpt)
$script:AssetRx = New-Object System.Text.RegularExpressions.Regex($script:AssetPattern, $script:RxOpt)
$script:AssetRxList = @()
foreach ($rule in $script:AssetRules) { $script:AssetRxList += , @($rule[0], (New-Object System.Text.RegularExpressions.Regex($rule[1], $script:RxOpt))) }
$script:CfgRxList = @()
foreach ($rule in $script:CfgRules) { $script:CfgRxList += , @($rule[0], (New-Object System.Text.RegularExpressions.Regex($rule[1], $script:RxOpt))) }

function Get-AreaForPath([string]$p) {
    $s = '/' + $p.ToLowerInvariant().Replace('\', '/')
    if ($script:IgnoreRx.IsMatch($s)) { return '-' }
    $list = $script:CfgRxList
    if ($script:AssetRx.IsMatch($s)) { $list = $script:AssetRxList }
    foreach ($rule in $list) {
        if ($rule[1].IsMatch($s)) { return $rule[0] }
    }
    return 'Прочее'
}

function Get-AssetKey([string]$path) {
    $k = $path.ToLowerInvariant().Replace('\', '/')
    return [regex]::Replace($k, '\.(uasset|uexp|ubulk|uptnl)$', '')
}

function Test-IgnoredAsset([string]$p) {
    return $script:IgnoreRx.IsMatch('/' + $p.ToLowerInvariant().Replace('\', '/'))
}

function Get-NameTokens([string]$name) {
    if (-not $name) { return @() }
    $s = [regex]::Replace($name, '([a-z])([A-Z])', '$1 $2')
    $s = [regex]::Replace($s, '([A-Z]+)([A-Z][a-z])', '$1 $2')
    $parts = [regex]::Split($s.ToLowerInvariant(), '[^a-zа-яё0-9]+')
    return @($parts | Where-Object { $_ })
}

function Get-CategoryFromName([string]$name) {
    $tokens = Get-NameTokens $name
    if ($tokens.Count -eq 0) { return $null }
    foreach ($rule in $script:NameRules) {
        foreach ($t in $tokens) {
            if ($rule[1] -contains $t) { return $rule[0] }
        }
    }
    return $null
}

function Get-AreaCounts([string[]]$files) {
    $counts = @{}
    $seen = @{}
    foreach ($f in $files) {
        $k = Get-AssetKey $f
        if ($seen.ContainsKey($k)) { continue }
        $seen[$k] = 1
        $a = Get-AreaForPath $f
        if ($a -eq '-') { continue }
        if (-not $counts.ContainsKey($a)) { $counts[$a] = 0 }
        $counts[$a] = $counts[$a] + 1
    }
    return $counts
}

function Get-AreaStats($counts) {
    # из словаря «область -> число файлов» делает упорядоченный список @{ Name; Count; Category }
    $list = @()
    foreach ($k in $counts.Keys) {
        $cat = $script:AreaToCategory[$k]
        if (-not $cat) { $cat = 'Другое' }
        $list += [pscustomobject]@{ Name = $k; Count = [int]$counts[$k]; Category = $cat }
    }
    return @($list | Sort-Object -Property @{ Expression = 'Count'; Descending = $true }, @{ Expression = 'Name'; Descending = $false })
}

function Get-CategoryFromAreas($areas) {
    $areas = @($areas)
    if ($areas.Count -eq 0) { return $null }
    $byCat = @{}
    $total = 0
    foreach ($a in $areas) {
        if ($a.Name -eq 'Прочее') { continue }
        if (-not $byCat.ContainsKey($a.Category)) { $byCat[$a.Category] = 0 }
        $byCat[$a.Category] += $a.Count
        $total += $a.Count
    }
    if ($total -eq 0) { return $null }
    $best = $null; $bestN = -1
    foreach ($k in $byCat.Keys) { if ($byCat[$k] -gt $bestN) { $best = $k; $bestN = $byCat[$k] } }
    if ($bestN / $total -ge 0.5) { return $best }
    if ($byCat.Count -ge 3) { return 'Геймплей' }
    return $best
}

function Get-AreaSummary($areas, [int]$max = 4) {
    $names = @(@($areas) | Where-Object { $_.Name -ne 'Прочее' -and $_.Name -ne 'Прочие ассеты' } | Select-Object -First $max | ForEach-Object { if ($script:Lang -eq 'en') { T $_.Name } else { $_.Name.ToLowerInvariant() } })
    if ($names.Count -eq 0) { return '' }
    $more = @($areas).Count - $names.Count
    $s = ($names -join ', ')
    if ($more -gt 1) { $s += (T ' и др.') }
    return $s.Substring(0, 1).ToUpperInvariant() + $s.Substring(1)
}

# ---------------------------------------------------------------- кэш содержимого архивов

$script:ContentMem = @{}

function Get-UnitContents($unit) {
    # Возвращает @{ Status; Files[]; Message } для pak-юнита: список путей внутри .pak и .utoc
    $result = @{ Status = 'none'; Files = @(); Message = ''; Areas = @{} }
    if ($unit.Kind -ne 'pak') { return $result }
    $pak = $null; $utoc = $null
    foreach ($f in $unit.Files) {
        if ($f.Ext -eq 'pak') { $pak = $f }
        elseif ($f.Ext -eq 'utoc') { $utoc = $f }
    }
    $keyParts = @($unit.Key)
    foreach ($f in @($pak, $utoc)) { if ($f) { $keyParts += ('{0}|{1}' -f $f.Size, $f.Mtime.Ticks) } }
    $key = $keyParts -join '|'
    if ($script:ContentMem.ContainsKey($key)) { return $script:ContentMem[$key] }
    $result.Key = $key

    $cacheFile = Join-Path $script:CacheDir ((Get-Sha1Hex $key) + '.txt')
    if (Test-File $cacheFile) {
        try {
            $lines = [IO.File]::ReadAllLines($cacheFile, [Text.Encoding]::UTF8)
            if ($lines.Length -ge 4 -and $lines[0] -eq 'S2MM-CONTENT-3') {
                $result = @{ Status = $lines[1]; Message = $lines[2]; Files = @(); Areas = @{}; Key = $key }
                foreach ($pair in $lines[3].Split('|')) {
                    $kv = $pair.Split('=')
                    if ($kv.Length -eq 2 -and $kv[0]) { $result.Areas[$kv[0]] = [int]$kv[1] }
                }
                if ($lines.Length -gt 4) { $result.Files = $lines[4..($lines.Length - 1)] }
                $script:ContentMem[$key] = $result
                return $result
            }
        } catch { }
    }

    $all = New-Object System.Collections.Generic.List[string]
    $statuses = @()
    $msgs = @()
    if ($pak) {
        $r = Read-PakIndex (Get-Abs $pak.DiskRel)
        $statuses += $r.Status
        if ($r.Message) { $msgs += ('.pak: ' + $r.Message) }
        foreach ($x in $r.Files) { $all.Add($x) }
    }
    if ($utoc) {
        $r = Read-UtocIndex (Get-Abs $utoc.DiskRel)
        $statuses += $r.Status
        if ($r.Message) { $msgs += ('.utoc: ' + $r.Message) }
        foreach ($x in $r.Files) { $all.Add($x) }
    }
    $status = 'none'
    if ($statuses -contains 'ok') { $status = 'ok' }
    elseif ($statuses -contains 'encrypted') { $status = 'encrypted' }
    elseif ($statuses.Count -gt 0) { $status = $statuses[0] }
    $uniq = New-Object System.Collections.Generic.List[string]
    $seen = @{}
    foreach ($x in $all) {
        $lk = $x.ToLowerInvariant()
        if (-not $seen.ContainsKey($lk)) { $seen[$lk] = 1; $uniq.Add($x) }
    }
    $uniq.Sort([StringComparer]::OrdinalIgnoreCase)
    $result = @{ Status = $status; Files = $uniq.ToArray(); Message = ($msgs -join '; '); Key = $key }
    $result.Areas = Get-AreaCounts $result.Files
    try {
        Ensure-Dir $script:CacheDir
        $out = New-Object System.Collections.Generic.List[string]
        $out.Add('S2MM-CONTENT-3'); $out.Add($status); $out.Add(($result.Message -replace "[`r`n]", ' '))
        $out.Add((@($result.Areas.Keys | ForEach-Object { $_ + '=' + $result.Areas[$_] }) -join '|'))
        foreach ($x in $result.Files) { $out.Add($x) }
        [IO.File]::WriteAllLines($cacheFile, $out.ToArray(), (New-Object Text.UTF8Encoding($false)))
    } catch { }
    $script:ContentMem[$key] = $result
    return $result
}

$script:KeysMem = @{}
$script:AssetExtRx = New-Object System.Text.RegularExpressions.Regex('\.(uasset|uexp|ubulk|uptnl)$', [System.Text.RegularExpressions.RegexOptions]::Compiled)

function Get-UnitAssetKeys($unit) {
    # Нормализованные «ключи ассетов» мода для поиска конфликтов. Считаются один раз за сеанс.
    $c = Get-UnitContents $unit
    $ck = [string]$c.Key
    if ($ck -and $script:KeysMem.ContainsKey($ck)) { return $script:KeysMem[$ck] }
    $seen = New-Object 'System.Collections.Generic.HashSet[string]'
    $keys = New-Object 'System.Collections.Generic.List[string]'
    $paths = New-Object 'System.Collections.Generic.List[string]'
    $cfg = New-Object 'System.Collections.Generic.List[string]'
    $cfgSeen = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($f in $c.Files) {
        $low = $f.ToLowerInvariant().Replace('\', '/')
        if ($low.EndsWith('.cfg')) {
            $base = ($f.Replace('\', '/') -split '/')[-1]
            $base = $base.Substring(0, $base.Length - 4)
            if ($cfgSeen.Add($base.ToLowerInvariant())) { $cfg.Add($base) }
        }
        if ($script:IgnoreRx.IsMatch('/' + $low)) { continue }
        $k = $script:AssetExtRx.Replace($low, '')
        if ($seen.Add($k)) { $keys.Add($k); $paths.Add($f) }
    }
    $r = @{ AKeys = $keys.ToArray(); Paths = $paths.ToArray(); Cfg = $cfg.ToArray() }
    if ($ck) { $script:KeysMem[$ck] = $r }
    return $r
}

# ---------------------------------------------------------------- сканирование диска

$script:Ue4ssBuiltin = @('actordumpermod', 'bpml_genericfunctions', 'bpmodloadermod', 'cheatmanagerenablermod', 'consolecommandsmod',
    'consoleenablermod', 'jsbluaprofilermod', 'keybinds', 'linetracemod', 'splitscreenmod', 'shared')

$script:ProxyDlls = @('dxgi.dll', 'd3d11.dll', 'd3d12.dll', 'd3d9.dll', 'dinput8.dll', 'winmm.dll', 'version.dll', 'dsound.dll',
    'wininet.dll', 'winhttp.dll', 'nvngx.dll', 'xinput1_3.dll', 'xinput1_4.dll', 'dwmapi.dll', 'opengl32.dll')

function Split-PakName([string]$name) {
    $m = [regex]::Match($name, '^(?<stem>.+)\.(?<ext>pak|utoc|ucas|sig)(?<dis>\.disabled)?$', 'IgnoreCase')
    if (-not $m.Success) { return $null }
    return @{ Stem = $m.Groups['stem'].Value; Ext = $m.Groups['ext'].Value.ToLowerInvariant(); ExtRaw = $m.Groups['ext'].Value; Disabled = $m.Groups['dis'].Success }
}

function New-Unit([string]$kind, [string]$key, [string]$label, [string]$dirRel) {
    return [pscustomobject]@{
        Key = $key; Kind = $kind; Label = $label; Dir = $dirRel
        Files = (New-Object System.Collections.ArrayList)
        Extras = (New-Object System.Collections.ArrayList)
        State = 'off'; Size = [long]0; Mtime = [datetime]::MinValue; Ctime = [datetime]::MaxValue
        PakRel = ''; Ue4ssName = ''; Ue4ssModsTxt = ''; Warn = ''; Product = ''
    }
}

function Add-UnitFile($unit, [string]$canonRel, [string]$ext, [bool]$disabled, [long]$size, [datetime]$mtime, $ctime = $null) {
    if ($ctime -is [datetime] -and $ctime.Year -gt 2000 -and $ctime -lt $unit.Ctime) { $unit.Ctime = $ctime }
    foreach ($f in $unit.Files) {
        if ($f.Rel -eq $canonRel) {
            if (-not $disabled) { $f.Disabled = $false; $f.DiskRel = $canonRel }
            $unit.Warn = 'dup'
            return
        }
    }
    $diskRel = $canonRel
    if ($disabled) { $diskRel = $canonRel + '.disabled' }
    [void]$unit.Files.Add([pscustomobject]@{ Rel = $canonRel; DiskRel = $diskRel; Ext = $ext; Disabled = $disabled; Size = $size; Mtime = $mtime })
    $unit.Size += $size
    if ($mtime -gt $unit.Mtime) { $unit.Mtime = $mtime }
}

function Get-UnitKeyForRel([string]$rel) {
    # По относительному пути файла определяет, к какому «юниту» (единице вкл/выкл) он относится.
    $g = $script:Game
    $r = $rel -replace '(?i)\.disabled$', ''
    $low = $r.ToLowerInvariant()
    $paks = $g.PaksRel.ToLowerInvariant() + '\'
    $bin = $g.BinRel.ToLowerInvariant() + '\'
    $name = [IO.Path]::GetFileName($r.Replace('\', '/'))
    if ($low.StartsWith($paks)) {
        $pn = Split-PakName $name
        if ($pn) {
            $dir = ''
            $i = $r.LastIndexOf('\')
            if ($i -ge 0) { $dir = $r.Substring(0, $i) }
            return ('pak:' + $dir + '\' + $pn.Stem).ToLowerInvariant()
        }
        return $null
    }
    if ($low.StartsWith($bin)) {
        $sub = $low.Substring($bin.Length)
        $m = [regex]::Match($sub, '^(ue4ss\\)?mods\\([^\\]+)\\')
        if ($m.Success) {
            if ($script:Ue4ssBuiltin -contains $m.Groups[2].Value) { return $null }
            return ('ue4ss:' + $bin + $m.Groups[1].Value + 'mods\' + $m.Groups[2].Value)
        }
        if ($sub -match '\.asi$') { return ('asi:' + ($low -replace '\.asi$', '')) }
        if ($sub -eq 'dwmapi.dll' -or $sub -eq 'ue4ss\ue4ss.dll' -or $sub -eq 'ue4ss.dll') { return ('ue4ss-core:' + $g.BinRel.ToLowerInvariant()) }
        if ($sub -notmatch '\\' -and ($script:ProxyDlls -contains $sub)) { return ('dll:' + $low) }
        return $null
    }
    return $null
}

function Get-Ue4ssInfo {
    $g = $script:Game
    $bin = Get-Abs $g.BinRel
    $info = @{ Present = $false; ModsRel = ''; ModsTxtRel = ''; ProxyRel = ''; ProxyDisabled = $false; Layout = '' }
    if (-not (Test-Dir $bin)) { return $info }
    $newLayout = Test-File (Join-Path $bin (To-Native 'ue4ss\UE4SS.dll'))
    $oldLayout = Test-File (Join-Path $bin 'UE4SS.dll')
    if (-not ($newLayout -or $oldLayout)) {
        # нет самого UE4SS, но мог остаться пустой каталог Mods
        if (Test-Dir (Join-Path $bin (To-Native 'ue4ss\Mods'))) { $info.ModsRel = Join-Rel $g.BinRel 'ue4ss\Mods' }
        return $info
    }
    $info.Present = $true
    if ($newLayout) { $info.Layout = 'new'; $info.ModsRel = Join-Rel $g.BinRel 'ue4ss\Mods' } else { $info.Layout = 'old'; $info.ModsRel = Join-Rel $g.BinRel 'Mods' }
    $info.ModsTxtRel = Join-Rel $info.ModsRel 'mods.txt'
    foreach ($p in @('dwmapi.dll', 'xinput1_3.dll')) {
        if (Test-File (Join-Path $bin $p)) { $info.ProxyRel = Join-Rel $g.BinRel $p; $info.ProxyDisabled = $false; break }
        if (Test-File (Join-Path $bin ($p + '.disabled'))) { $info.ProxyRel = Join-Rel $g.BinRel $p; $info.ProxyDisabled = $true; break }
    }
    return $info
}

function Read-ModsTxt([string]$path) {
    $res = @{ Exists = $false; Lines = (New-Object System.Collections.ArrayList); Map = @{}; Newline = "`r`n" }
    if (-not (Test-File $path)) { return $res }
    $res.Exists = $true
    $text = [IO.File]::ReadAllText($path)
    if ($text.Length -gt 0 -and $text[0] -eq [char]0xFEFF) { $text = $text.Substring(1) }
    if ($text -notmatch "`r`n") { $res.Newline = "`n" }
    $lines = $text.Replace("`r`n", "`n").Split("`n")
    for ($i = 0; $i -lt $lines.Length; $i++) {
        [void]$res.Lines.Add($lines[$i])
        $m = [regex]::Match($lines[$i], '^\s*([^:;#]+?)\s*:\s*([01])\s*$')
        if ($m.Success) { $res.Map[$m.Groups[1].Value.ToLowerInvariant()] = @{ Index = $i; Name = $m.Groups[1].Value; Value = $m.Groups[2].Value } }
    }
    return $res
}

function Write-ModsTxt([string]$path, $mt) {
    $text = ($mt.Lines -join $mt.Newline)
    Write-TextUtf8 $path $text
}

function Get-DllProduct([string]$path) {
    try {
        $vi = [Diagnostics.FileVersionInfo]::GetVersionInfo($path)
        $s = (@($vi.ProductName, $vi.FileDescription, $vi.InternalName, $vi.OriginalFilename) -join ' ')
        if ($s -match '(?i)reshade') { return 'ReShade' }
        if ($s -match '(?i)optiscaler') { return 'OptiScaler' }
        if ($s -match '(?i)asi\s*loader') { return 'Ultimate ASI Loader' }
        if ($s -match '(?i)special\s*k') { return 'Special K' }
        if ($s -match '(?i)dlssg|fsr\s*3|frame\s*gen') { return 'Генерация кадров (FSR3/DLSSG)' }
        if ($s -match '(?i)ue4ss') { return 'UE4SS' }
    } catch { }
    return ''
}

function Get-DiskUnits {
    $units = [ordered]@{}
    $g = $script:Game
    if (-not $g) { return $units }

    # --- .pak / .utoc / .ucas моды
    $paksAbs = Get-Abs $g.PaksRel
    if (Test-Dir $paksAbs) {
        $files = @()
        foreach ($sub in @('~mods', 'LogicMods')) {
            $d = Join-Path $paksAbs $sub
            if (Test-Dir $d) { $files += @(Get-ChildItem -LiteralPath $d -File -Recurse -Force -ErrorAction SilentlyContinue) }
        }
        # моды, по ошибке положенные прямо в Paks (у них почти всегда суффикс _P)
        foreach ($f in @(Get-ChildItem -LiteralPath $paksAbs -File -Force -ErrorAction SilentlyContinue)) {
            $pn = Split-PakName $f.Name
            if ($pn -and $pn.Stem -match '(?i)_p$' -and $pn.Stem -notmatch '(?i)^pakchunk\d+(_s\d+)?-') { $files += $f }
        }
        foreach ($f in $files) {
            $pn = Split-PakName $f.Name
            if (-not $pn) { continue }
            $relDir = Get-Rel $f.DirectoryName
            $key = ('pak:' + $relDir + '\' + $pn.Stem).ToLowerInvariant()
            if (-not $units.Contains($key)) { $units[$key] = New-Unit 'pak' $key $pn.Stem $relDir }
            $u = $units[$key]
            Add-UnitFile $u ($relDir + '\' + $pn.Stem + '.' + $pn.ExtRaw) $pn.Ext $pn.Disabled $f.Length $f.LastWriteTimeUtc $f.CreationTime
        }
        foreach ($u in @($units.Values)) {
            foreach ($f in $u.Files) { if ($f.Ext -eq 'pak') { $u.PakRel = $f.Rel } }
            if (-not $u.PakRel -and $u.Warn -eq '') { $u.Warn = 'nopak' }
        }
    }

    $binAbs = Get-Abs $g.BinRel
    if (Test-Dir $binAbs) {
        # --- UE4SS: сам загрузчик
        $ue = Get-Ue4ssInfo
        if ($ue.Present -and $ue.ProxyRel) {
            $key = 'ue4ss-core:' + $g.BinRel.ToLowerInvariant()
            $u = New-Unit 'ue4ss-core' $key 'UE4SS' $g.BinRel
            $fi = Get-Item -LiteralPath (Get-Abs ($ue.ProxyRel + $(if ($ue.ProxyDisabled) { '.disabled' } else { '' }))) -Force
            Add-UnitFile $u $ue.ProxyRel 'dll' $ue.ProxyDisabled $fi.Length $fi.LastWriteTimeUtc $fi.CreationTime
            $units[$key] = $u
        }
        # --- UE4SS: Lua/C++ моды
        if ($ue.ModsRel -and (Test-Dir (Get-Abs $ue.ModsRel))) {
            $mt = Read-ModsTxt (Get-Abs (Join-Rel $ue.ModsRel 'mods.txt'))
            foreach ($d in @(Get-ChildItem -LiteralPath (Get-Abs $ue.ModsRel) -Directory -Force -ErrorAction SilentlyContinue)) {
                if ($script:Ue4ssBuiltin -contains $d.Name.ToLowerInvariant()) { continue }
                $hasCode = (Test-File (Join-Path $d.FullName (To-Native 'Scripts\main.lua'))) -or (Test-File (Join-Path $d.FullName (To-Native 'scripts\main.lua'))) -or
                (Test-File (Join-Path $d.FullName (To-Native 'dlls\main.dll'))) -or (Test-File (Join-Path $d.FullName 'enabled.txt')) -or
                (Test-File (Join-Path $d.FullName 'enabled.txt.disabled')) -or $mt.Map.ContainsKey($d.Name.ToLowerInvariant())
                if (-not $hasCode) { continue }
                $rel = Get-Rel $d.FullName
                $key = ('ue4ss:' + $rel).ToLowerInvariant()
                $u = New-Unit 'ue4ss' $key $d.Name $rel
                $u.Ue4ssName = $d.Name
                if ($d.CreationTime.Year -gt 2000) { $u.Ctime = $d.CreationTime }
                $u.Ue4ssModsTxt = Join-Rel $ue.ModsRel 'mods.txt'
                $size = [long]0
                foreach ($x in @(Get-ChildItem -LiteralPath $d.FullName -File -Recurse -Force -ErrorAction SilentlyContinue)) {
                    $size += $x.Length
                    [void]$u.Extras.Add((Get-Rel $x.FullName))
                    if ($x.LastWriteTimeUtc -gt $u.Mtime) { $u.Mtime = $x.LastWriteTimeUtc }
                }
                $u.Size = $size
                $on = $false
                $entry = $mt.Map[$d.Name.ToLowerInvariant()]
                if ($entry -and $entry.Value -eq '1') { $on = $true }
                if (Test-File (Join-Path $d.FullName 'enabled.txt')) { $on = $true }
                $u.State = $(if ($on) { 'on' } else { 'off' })
                if (-not $ue.Present) { $u.Warn = 'noue4ss' }
                elseif ($ue.ProxyDisabled) { $u.Warn = 'ue4ssoff' }
                $units[$key] = $u
            }
        }
        # --- ASI-плагины
        foreach ($sub in @('', 'plugins', 'scripts')) {
            $d = $binAbs
            if ($sub) { $d = Join-Path $binAbs $sub }
            if (-not (Test-Dir $d)) { continue }
            foreach ($f in @(Get-ChildItem -LiteralPath $d -File -Force -ErrorAction SilentlyContinue)) {
                $m = [regex]::Match($f.Name, '^(?<stem>.+)\.asi(?<dis>\.disabled)?$', 'IgnoreCase')
                if (-not $m.Success) { continue }
                $relDir = Get-Rel $f.DirectoryName
                $stem = $m.Groups['stem'].Value
                $key = ('asi:' + $relDir + '\' + $stem).ToLowerInvariant()
                if (-not $units.Contains($key)) { $units[$key] = New-Unit 'asi' $key $stem $relDir }
                $u = $units[$key]
                Add-UnitFile $u ($relDir + '\' + $stem + '.asi') 'asi' $m.Groups['dis'].Success $f.Length $f.LastWriteTimeUtc $f.CreationTime
                foreach ($x in @(Get-ChildItem -LiteralPath $f.DirectoryName -File -Force -ErrorAction SilentlyContinue)) {
                    if ($x.Name -ne $f.Name -and [IO.Path]::GetFileNameWithoutExtension($x.Name) -ieq $stem) { [void]$u.Extras.Add((Get-Rel $x.FullName)) }
                }
            }
        }
        # --- внедряемые DLL известных инструментов (ReShade, OptiScaler…)
        foreach ($f in @(Get-ChildItem -LiteralPath $binAbs -File -Force -ErrorAction SilentlyContinue)) {
            $nm = $f.Name -replace '(?i)\.disabled$', ''
            if (-not ($script:ProxyDlls -contains $nm.ToLowerInvariant())) { continue }
            $rel = Join-Rel $g.BinRel $nm
            if ($ue.Present -and $ue.ProxyRel -and ($rel -ieq $ue.ProxyRel)) { continue }
            $product = Get-DllProduct $f.FullName
            if (-not $product -or $product -eq 'UE4SS') { continue }
            $key = ('dll:' + $rel).ToLowerInvariant()
            $u = New-Unit 'dll' $key $product $g.BinRel
            $u.Product = $product
            Add-UnitFile $u $rel 'dll' ($f.Name -match '(?i)\.disabled$') $f.Length $f.LastWriteTimeUtc $f.CreationTime
            foreach ($x in @('ReShade.ini', 'ReShade.log', 'OptiScaler.ini', 'OptiScaler.log')) {
                if (Test-File (Join-Path $binAbs $x)) { [void]$u.Extras.Add((Join-Rel $g.BinRel $x)) }
            }
            $units[$key] = $u
        }
    }

    # состояние каждого юнита по файлам
    foreach ($u in @($units.Values)) {
        if ($u.Kind -eq 'ue4ss') { continue }
        $on = 0; $off = 0
        foreach ($f in $u.Files) { if ($f.Disabled) { $off++ } else { $on++ } }
        if ($on -gt 0 -and $off -eq 0) { $u.State = 'on' }
        elseif ($on -eq 0) { $u.State = 'off' }
        else { $u.State = 'partial' }
    }
    return $units
}

# ---------------------------------------------------------------- порядок загрузки .pak

function Get-PakPriority([string]$stem) {
    $m = [regex]::Match($stem, '_(\d+)_p$', 'IgnoreCase')
    if ($m.Success) {
        $n = 0
        if ([int]::TryParse($m.Groups[1].Value, [ref]$n) -and $n -ge 1) { return 100 * ($n + 1) }
        return 100
    }
    if ($stem -match '(?i)_p$') { return 100 }
    return 0
}

function Get-PakSortPath($unit) {
    $p = $unit.PakRel
    if (-not $p) { $p = $unit.Key }
    $pr = $script:Game.PaksRel + '\'
    if ($p.StartsWith($pr, [StringComparison]::OrdinalIgnoreCase)) { $p = $p.Substring($pr.Length) }
    return $p.Replace('\', '/').ToLowerInvariant()
}

function Compare-PakOrder($a, $b) {
    # >0 если a загружается позже (и значит перекрывает b)
    $pa = Get-PakPriority $a.Label; $pb = Get-PakPriority $b.Label
    if ($pa -ne $pb) { return ($pa - $pb) }
    return [string]::CompareOrdinal((Get-PakSortPath $a), (Get-PakSortPath $b))
}

# ---------------------------------------------------------------- база (mods.json)

$script:Db = $null

function New-Db {
    return [pscustomobject]@{ Format = 2; GamePath = ''; Mods = @(); Profiles = @(); Settings = [pscustomobject]@{ Sort = 'name'; ShowHints = $true } }
}

function New-ModRecord([string]$name) {
    return [pscustomobject]@{
        Id = (New-ShortId); Name = $name; NameAuto = $true
        Description = ''; Category = ''; CategoryAuto = $true
        Version = ''; Url = ''; Notes = ''; Source = ''
        Units = @(); Added = (Get-Date).ToString('s'); Updated = ''; UpdatedFiles = ''
    }
}

function Get-JsonArray($v) {
    # защита от старого формата Windows PowerShell: {"value":[...],"Count":N}
    if ($null -eq $v) { return @() }
    if ($v -is [System.Management.Automation.PSCustomObject] -and $v.PSObject.Properties['value']) { return @($v.value) }
    return @($v)
}

function Repair-ModRecord($m) {
    $tpl = New-ModRecord ''
    foreach ($p in $tpl.PSObject.Properties) {
        if ($null -eq $m.PSObject.Properties[$p.Name]) { $m | Add-Member -NotePropertyName $p.Name -NotePropertyValue $p.Value }
    }
    $m.Units = @(Get-JsonArray $m.Units | Where-Object { $_ } | ForEach-Object { ([string]$_).ToLowerInvariant() })
    if (-not $m.Id) { $m.Id = New-ShortId }
    foreach ($p in @('Name', 'Description', 'Category', 'Version', 'Url', 'Notes', 'Source')) { if ($null -eq $m.$p) { $m.$p = '' } else { $m.$p = [string]$m.$p } }
    $m.NameAuto = [bool]$m.NameAuto
    $m.CategoryAuto = [bool]$m.CategoryAuto
}

function Save-Db {
    Ensure-Dir $script:DataRoot
    $script:Db.Mods = @($script:Db.Mods)
    $script:Db.Profiles = @($script:Db.Profiles)
    $json = ConvertTo-Json -InputObject $script:Db -Depth 8
    $tmp = $script:DbPath + '.tmp'
    Write-TextUtf8 $tmp $json
    if (Test-File $script:DbPath) { [IO.File]::Copy($script:DbPath, $script:DbPath + '.bak', $true) }
    [IO.File]::Copy($tmp, $script:DbPath, $true)
    [IO.File]::Delete($tmp)
}

function Convert-OldCategory([string]$c) {
    switch ($c) {
        'Броня и экипировка' { return 'Снаряжение' }
        'Фракции и AI' { return 'НПС и мутанты' }
        'Mod Framework / UE4SS' { return 'Скрипты и утилиты' }
        'Погода' { return 'Мир и погода' }
        'Фиксы' { return 'Исправления' }
        'Интерфейс' { return 'Интерфейс и тексты' }
    }
    return $c
}

function Import-OldConfig {
    # Перенос данных из версии 0.2 (config.json)
    try {
        $old = Get-Content -Raw -LiteralPath $script:OldConfigPath -Encoding UTF8 | ConvertFrom-Json
    } catch { Write-Log ('Не удалось прочитать старый config.json: ' + $_.Exception.Message); return }
    $db = New-Db
    $db.GamePath = [string]$old.GamePath
    $root = Resolve-GameRoot $db.GamePath
    if ($root) { $db.GamePath = $root }
    $oldAuto = @('Графика', 'Погода', 'Оружие', 'Броня и экипировка', 'Фракции и AI', 'Геймплей', 'Интерфейс', 'Звук', 'Анимации', 'Фиксы', 'Производительность', 'Mod Framework / UE4SS', 'Без категории', '')
    foreach ($om in @(Get-JsonArray $old.Mods)) {
        if (-not $om) { continue }
        try {
        $m = New-ModRecord ([string]$om.Name)
        $m.NameAuto = $false
        $firstFile = @($om.Files | Where-Object { $_ }) | Select-Object -First 1
        if ($firstFile) {
            $fpn = Split-PakName ([string]$firstFile)
            if ($fpn -and ([string]$om.Name -eq $fpn.Stem -or -not [string]$om.Name)) { $m.Name = Clean-ModName $fpn.Stem }
        }
        $m.Version = [string]$om.Version
        $m.Url = [string]$om.Url
        $notes = [string]$om.Notes
        if ($notes -match '^Автоматически найден') { $notes = '' }
        if ($notes -match '^Импортировано из:\s*(.+)$') { $m.Source = (($matches[1].Trim()) -split '[\\/]')[-1]; $notes = '' }
        $m.Notes = $notes
        $cat = [string]$om.Category
        if ($oldAuto -contains $cat) { $m.CategoryAuto = $true; $m.Category = '' } else { $m.CategoryAuto = $false; $m.Category = Convert-OldCategory $cat }
        $keys = @()
        foreach ($f in @($om.Files)) {
            $pn = Split-PakName ([string]$f)
            if ($pn) { $keys += ('pak:stalker2\content\paks\~mods\' + $pn.Stem).ToLowerInvariant() }
        }
        $m.Units = @($keys | Select-Object -Unique)
        if ($m.Units.Count -gt 0) { $db.Mods += $m }
        } catch { Write-Log ('Перенос записи 0.2 пропущен: ' + $_.Exception.Message) }
    }
    $script:Db = $db
    Save-Db
    try { Move-PathAcross $script:OldConfigPath ($script:OldConfigPath + '.v02-backup') } catch { }
    Write-Log ('Перенесены данные из версии 0.2: модов ' + $db.Mods.Count)
}

function Load-Db {
    Ensure-Dir $script:DataRoot
    $script:Db = $null
    if (Test-File $script:DbPath) {
        try {
            $raw = [IO.File]::ReadAllText($script:DbPath, [Text.Encoding]::UTF8)
            $script:Db = ConvertFrom-Json -InputObject $raw
        } catch {
            Write-Log ('mods.json повреждён: ' + $_.Exception.Message)
            if (Test-File ($script:DbPath + '.bak')) {
                try { $script:Db = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($script:DbPath + '.bak', [Text.Encoding]::UTF8)) } catch { $script:Db = $null }
            }
        }
    } elseif (Test-File $script:OldConfigPath) {
        try { Import-OldConfig }
        catch {
            Write-Log ('Не удалось перенести данные версии 0.2: ' + $_.Exception.Message)
            try { Move-PathAcross $script:OldConfigPath ($script:OldConfigPath + '.v02-failed') } catch { }
            $script:Db = $null
        }
    }
    if (-not $script:Db) { $script:Db = New-Db }
    $tpl = New-Db
    foreach ($p in $tpl.PSObject.Properties) {
        if ($null -eq $script:Db.PSObject.Properties[$p.Name]) { $script:Db | Add-Member -NotePropertyName $p.Name -NotePropertyValue $p.Value }
    }
    if ($null -eq $script:Db.Settings.PSObject.Properties['Sort']) { $script:Db.Settings | Add-Member -NotePropertyName Sort -NotePropertyValue 'name' }
    if ($null -eq $script:Db.Settings.PSObject.Properties['ShowHints']) { $script:Db.Settings | Add-Member -NotePropertyName ShowHints -NotePropertyValue $true }
    $lang = ''
    if ($script:Db.Settings.PSObject.Properties['Lang']) { $lang = [string]$script:Db.Settings.Lang }
    elseif ($script:Db.GamePath -or @($script:Db.Mods | Where-Object { $_ }).Count -gt 0) { $lang = 'ru' }   # данные прошлых версий: они были только на русском
    if (@('ru', 'en') -notcontains $lang) { $lang = Get-DefaultLang }
    $script:Lang = $lang
    $script:Db.Mods = @(Get-JsonArray $script:Db.Mods | Where-Object { $_ })
    foreach ($m in $script:Db.Mods) { Repair-ModRecord $m }
    $script:Db.Profiles = @(Get-JsonArray $script:Db.Profiles | Where-Object { $_ -and $_.Name })
    foreach ($p in $script:Db.Profiles) {
        if ($null -eq $p.PSObject.Properties['On']) { $p | Add-Member -NotePropertyName On -NotePropertyValue @() }
        $p.On = @(Get-JsonArray $p.On | Where-Object { $_ } | ForEach-Object { [string]$_ })
    }
}

function Get-ModById([string]$id) {
    foreach ($m in $script:Db.Mods) { if ($m.Id -eq $id) { return $m } }
    return $null
}

function Clean-ModName([string]$stem) {
    $s = $stem
    $s = $s -replace '(?i)(_\d+)?_p$', ''
    $s = $s -replace '(?i)(Stalker2)?-Windows(NoEditor)?(-[A-Za-z]*Content)?$', ''
    $s = $s -replace '^[~!z]{2,}[_\-\s]*', ''
    $s = $s -replace '(?i)^z_', ''
    $s = $s -replace '^[0-9]{1,3}[_\-\s]+(?=[A-Za-zА-Яа-я])', ''
    $s = [regex]::Replace($s, '([a-zа-я])([A-ZА-Я])', '$1 $2')
    $s = $s.Replace('_', ' ').Replace('-', ' ')
    $s = ($s -replace '\s+', ' ').Trim()
    if (-not $s) { $s = $stem }
    return $s
}

# ---------------------------------------------------------------- синхронизация базы с диском

$script:Units = [ordered]@{}
$script:RT = @{}          # Id -> runtime-информация
$script:LoadOrder = @()   # pak-юниты включённых модов по порядку загрузки

function Get-KindLabel([string]$kind) {
    switch ($kind) {
        'pak' { return 'PAK' }
        'ue4ss' { return 'UE4SS' }
        'ue4ss-core' { return 'UE4SS' }
        'asi' { return 'ASI' }
        'dll' { return 'DLL' }
        'mixed' { return (T 'НАБОР') }
    }
    return '—'
}

function Get-FolderGroup($unit) {
    # Мод, который лежит «папкой» внутри ~mods (например ~mods\SurvivalHUD\Windows\...\x.pak), считаем одним модом.
    # Файлы прямо в подпапке первого уровня (~mods\Оружие\a.pak) не объединяем — это может быть просто папка-категория.
    if ($unit.Kind -ne 'pak' -or -not $unit.Dir) { return $null }
    $g = $script:Game
    foreach ($base in @($g.ModsRel, $g.LogicRel)) {
        $pre = $base + '\'
        if ($unit.Dir.StartsWith($pre, [StringComparison]::OrdinalIgnoreCase)) {
            $parts = $unit.Dir.Substring($pre.Length).Split('\')
            if ($parts.Length -ge 2) { return ($pre + $parts[0]) }
        }
    }
    return $null
}

function Get-FolderModName([string]$folderRel) {
    $leaf = ($folderRel -split '\\')[-1]
    $n = Clean-ModName $leaf
    if (-not $n) { $n = $leaf }
    return $n
}

# ---- «не склеивать»: юниты, которые пользователь разделил или отказался объединять.
# Хранятся в Settings.ApartGroups строками «ключ|ключ|…» (ключи файлов стабильны между запусками, в отличие от Id записей).

function Get-ApartIndex {
    $idx = @{}
    $s = $script:Db.Settings
    if (-not $s.PSObject.Properties['ApartGroups']) { return $idx }
    $i = 0
    foreach ($g in @(Get-JsonArray $s.ApartGroups)) {
        $i++
        foreach ($k in ([string]$g -split '\|')) {
            if (-not $k) { continue }
            if (-not $idx.ContainsKey($k)) { $idx[$k] = @() }
            $idx[$k] += $i
        }
    }
    return $idx
}

function Test-ModsApart($a, $b, $idx) {
    # true, если части этих двух записей пользователь уже разводил
    if (-not $idx -or $idx.Count -eq 0) { return $false }
    $ga = @{}
    foreach ($k in @($a.Units)) { if ($idx.ContainsKey($k)) { foreach ($n in $idx[$k]) { $ga[$n] = 1 } } }
    if ($ga.Count -eq 0) { return $false }
    foreach ($k in @($b.Units)) { if ($idx.ContainsKey($k)) { foreach ($n in $idx[$k]) { if ($ga.ContainsKey($n)) { return $true } } } }
    return $false
}

function Add-ApartGroup([string[]]$keys) {
    $keys = @($keys | Where-Object { $_ } | ForEach-Object { $_.ToLowerInvariant() } | Select-Object -Unique | Sort-Object)
    if ($keys.Count -lt 2) { return }
    $sig = $keys -join '|'
    $s = $script:Db.Settings
    $cur = @()
    if ($s.PSObject.Properties['ApartGroups']) { $cur = @(Get-JsonArray $s.ApartGroups | ForEach-Object { [string]$_ }) }
    if ($cur -contains $sig) { return }
    $all = @(@($cur) + $sig)
    if ($all.Count -gt 300) { $all = @($all | Select-Object -Last 300) }
    if ($s.PSObject.Properties['ApartGroups']) { $s.ApartGroups = $all } else { $s | Add-Member -NotePropertyName ApartGroups -NotePropertyValue $all }
}

function Select-NotApart($list, $idx) {
    # из списка записей оставляет те, которые можно склеить с первой (и между собой)
    $list = @($list)
    if ($list.Count -lt 2 -or -not $idx -or $idx.Count -eq 0) { return $list }
    $keep = @($list[0])
    foreach ($o in @($list | Select-Object -Skip 1)) {
        $ok = $true
        foreach ($kp in $keep) { if (Test-ModsApart $kp $o $idx) { $ok = $false; break } }
        if ($ok) { $keep += $o }
    }
    return $keep
}

function Get-ModCtime($m) {
    $min = [datetime]::MaxValue
    foreach ($k in @($m.Units)) { if ($script:Units.Contains($k) -and $script:Units[$k].Ctime -lt $min) { $min = $script:Units[$k].Ctime } }
    return $min
}

function Merge-AutoFolderMods {
    # Найденные на диске «папочные» моды, разбитые на несколько строк, собираем в одну строку на папку.
    $changed = $false
    $groups = @{}
    foreach ($m in $script:Db.Mods) {
        if (-not $m.NameAuto -or $m.Source -ne 'найден в папке игры') { continue }
        $fgs = @()
        foreach ($k in @($m.Units)) {
            if (-not $script:Units.Contains($k)) { $fgs += '?'; continue }
            $fgs += [string](Get-FolderGroup $script:Units[$k])
        }
        $fgs = @($fgs | Select-Object -Unique)
        if ($fgs.Count -ne 1 -or -not $fgs[0] -or $fgs[0] -eq '?') { continue }
        $key = $fgs[0].ToLowerInvariant()
        if (-not $groups.ContainsKey($key)) { $groups[$key] = @{ Folder = $fgs[0]; Mods = @() } }
        $groups[$key].Mods += $m
    }
    $apart = Get-ApartIndex
    foreach ($gk in $groups.Keys) {
        $grp = $groups[$gk]
        $main = $grp.Mods[0]
        $want = Get-FolderModName $grp.Folder
        $join = @(Select-NotApart $grp.Mods $apart)
        if ($join.Count -lt $grp.Mods.Count) { continue }   # папку разделили вручную — оставляем как есть
        if ($grp.Mods.Count -gt 1) {
            Merge-ModRecords $main @($grp.Mods | Select-Object -Skip 1)
            $changed = $true
        }
        if ($main.Name -ne $want) { $main.Name = $want; $changed = $true }
    }
    return $changed
}

function Test-AutoRecord($m) {
    return ($m.NameAuto -and $m.Source -eq 'найден в папке игры')
}

function Merge-ModRecords($main, $others) {
    $ids = @($others | ForEach-Object { $_.Id })
    $units = @($main.Units)
    foreach ($o in $others) { $units += @($o.Units) }
    $main.Units = @($units | Select-Object -Unique)
    $script:Db.Mods = @($script:Db.Mods | Where-Object { $ids -notcontains $_.Id })
    foreach ($p in $script:Db.Profiles) {
        $had = @(@($p.On) | Where-Object { $ids -contains $_ }).Count -gt 0
        $p.On = @(@($p.On) | Where-Object { $ids -notcontains $_ })
        if ($had -and @($p.On) -notcontains $main.Id) { $p.On = @($p.On) + $main.Id }
    }
}

function Get-PartKey([string]$label) {
    # имя файла без хвоста частей Zone Kit (Stalker2-Windows-NewContent / -OverrideContent) и без _P / _2_P
    $s = $label -replace '(?i)\.(pak|utoc|ucas)$', ''
    $s = $s -replace '(?i)(Stalker2)?-Windows(NoEditor)?(-[A-Za-z]*Content)?$', ''
    $s = $s -replace '(?i)(_\d+)?_P$', ''
    return $s.ToLowerInvariant()
}

function Merge-AutoSameName {
    # Части Zone Kit-мода (…-NewContent / …-OverrideContent) и другие файлы с одинаковым «чистым» именем
    # в одной папке — это один мод.
    $changed = $false
    $groups = [ordered]@{}
    foreach ($m in @($script:Db.Mods)) {
        if (-not (Test-AutoRecord $m)) { continue }
        $keys = @()
        foreach ($k in @($m.Units)) {
            if (-not $script:Units.Contains($k)) { $keys += '?'; continue }
            $u = $script:Units[$k]
            if ($u.Kind -ne 'pak') { $keys += '?'; continue }
            $keys += ($u.Dir + '|' + (Get-PartKey $u.Label)).ToLowerInvariant()
        }
        $keys = @($keys | Select-Object -Unique)
        if ($keys.Count -ne 1 -or $keys[0] -eq '?') { continue }
        if (-not $groups.Contains($keys[0])) { $groups[$keys[0]] = @() }
        $groups[$keys[0]] += $m
    }
    $apart = Get-ApartIndex
    foreach ($gk in $groups.Keys) {
        $list = @(Select-NotApart @($groups[$gk]) $apart)
        if ($list.Count -lt 2) { continue }
        Merge-ModRecords $list[0] @($list | Select-Object -Skip 1)
        $changed = $true
    }
    # имена автонайденных модов приводим к «чистому» виду (без Stalker2-Windows-NewContent и т.п.)
    foreach ($m in $script:Db.Mods) {
        if ((Test-AutoRecord $m) -and @($m.Units).Count -eq 1 -and $apart.ContainsKey([string]@($m.Units)[0]) -and $script:Units.Contains([string]@($m.Units)[0])) {
            # отдельная часть мода, которую пользователь отделил сам: оставляем в имени, какая это часть
            $want = Get-UnitsName @($m.Units) -ByFile
            if ($want -and $m.Name -ne $want) { $m.Name = $want; $changed = $true }
            continue
        }
        if (-not (Test-AutoRecord $m)) { continue }
        $units = @(@($m.Units) | Where-Object { $script:Units.Contains($_) } | ForEach-Object { $script:Units[$_] })
        if ($units.Count -eq 0) { continue }
        $fgs = @($units | ForEach-Object { [string](Get-FolderGroup $_) } | Select-Object -Unique)
        if ($fgs.Count -eq 1 -and $fgs[0]) { continue }
        $u = $units[0]
        $want = $u.Label
        if ($u.Kind -eq 'pak' -or $u.Kind -eq 'asi' -or $u.Kind -eq 'ue4ss') { $want = Clean-ModName $u.Label }
        elseif ($u.Kind -eq 'ue4ss-core') { $want = 'UE4SS (загрузчик скриптов)' }
        if ($want -and $m.Name -ne $want) { $m.Name = $want; $changed = $true }
    }
    return $changed
}

$script:MergeStopTokens = @('stalker', 'stalker2', 's2', '2', 'mod', 'mods', 'the', 'z', 'zz', 'zzz', 'p', 'a', 'an', 'of', 'and', 'by', 'for', 'in', 'to', 'мод')

$script:MergeTimeWindow = [TimeSpan]::FromMinutes(15)

function Get-MergeSuggestions([switch]$IncludeDismissed) {
    # Подсказки «похоже, это части одного мода»: общее начало названия (минимум 2 значимых слова)
    # и файлы появились в папке примерно в одно время (части одного архива распаковываются вместе;
    # разные моды обычно скачаны в разные дни). -IncludeDismissed (ручной поиск) не смотрит на время.
    # То, что пользователь разделил или отказался объединять, не предлагается никогда.
    $cands = @()
    foreach ($m in $script:Db.Mods) {
        # и найденные в папке, и установленные через менеджер: это только подсказка, решает пользователь
        $rt = $script:RT[$m.Id]
        if (-not $rt -or $rt.Kind -ne 'pak') { continue }
        $words = @(($m.Name -split '\s+') | Where-Object { $_ })
        $toks = @($words | ForEach-Object { $_.ToLowerInvariant() })
        if ($toks.Count -lt 2) { continue }
        $cands += , @{ Mod = $m; Words = $words; Toks = $toks; Ctime = (Get-ModCtime $m) }
    }
    $byKey = [ordered]@{}
    foreach ($c in $cands) {
        $mean = @($c.Toks | Where-Object { $script:MergeStopTokens -notcontains $_ -and $_ -notmatch '^v?\d+$' })
        if ($mean.Count -lt 2) { continue }
        $k = $c.Toks[0] + ' ' + $c.Toks[1]
        if (-not $byKey.Contains($k)) { $byKey[$k] = @() }
        $byKey[$k] += , $c
    }
    $apart = Get-ApartIndex
    # кластеры: одинаковое начало названия, а дальше — по времени появления файлов
    $clusters = @()
    foreach ($k in $byKey.Keys) {
        $list = @($byKey[$k])
        if ($list.Count -lt 2) { continue }
        if ($IncludeDismissed) { $clusters += , $list; continue }
        $known = @($list | Where-Object { $_.Ctime -lt [datetime]::MaxValue } | Sort-Object { $_.Ctime })
        $cur = @()
        foreach ($c in $known) {
            if ($cur.Count -gt 0 -and ($c.Ctime - $cur[$cur.Count - 1].Ctime) -gt $script:MergeTimeWindow) {
                if ($cur.Count -ge 2) { $clusters += , $cur }
                $cur = @()
            }
            $cur += , $c
        }
        if ($cur.Count -ge 2) { $clusters += , $cur }
    }
    $res = @()
    foreach ($list in $clusters) {
        # убираем тех, кого пользователь уже разводил с остальными
        $mods = @(Select-NotApart @($list | ForEach-Object { $_.Mod }) $apart)
        $list = @($list | Where-Object { $mods -contains $_.Mod })
        if ($list.Count -lt 2) { continue }
        $n = $list[0].Toks.Count
        foreach ($c in $list) {
            $i = 0
            while ($i -lt $n -and $i -lt $c.Toks.Count -and $list[0].Toks[$i] -eq $c.Toks[$i]) { $i++ }
            $n = $i
        }
        $prefix = @($list[0].Toks | Select-Object -First $n)
        $mean = @($prefix | Where-Object { $script:MergeStopTokens -notcontains $_ -and $_ -notmatch '^v?\d+$' })
        if ($mean.Count -lt 2 -or ($prefix -join ' ').Length -lt 8) { continue }
        $ids = @($list | ForEach-Object { $_.Mod.Id } | Sort-Object)
        $keys = @($list | ForEach-Object { @($_.Mod.Units) } | Where-Object { $_ } | ForEach-Object { $_.ToLowerInvariant() } | Select-Object -Unique | Sort-Object)
        $res += [pscustomobject]@{ Name = (@($list[0].Words | Select-Object -First $n) -join ' '); Ids = $ids; Sig = ($keys -join '|'); Names = @($list | ForEach-Object { $_.Mod.Name }) }
    }
    return $res
}

function Set-MergeDismissed([string[]]$sigs) {
    # «не объединять»: запоминаем по файлам, чтобы не спрашивать снова после перезапуска
    foreach ($sig in @($sigs)) { Add-ApartGroup @(([string]$sig) -split '\|') }
    Save-Db
}

function Invoke-MergeSuggestion($sug) {
    $mods = @($sug.Ids | ForEach-Object { Get-ModById $_ } | Where-Object { $_ })
    if ($mods.Count -lt 2) { return }
    Merge-ModRecords $mods[0] @($mods | Select-Object -Skip 1)
    $mods[0].Name = $sug.Name
    $mods[0].NameAuto = $false
    Save-Db
}

function Sync-Db {
    $script:Units = Get-DiskUnits
    $owner = @{}
    foreach ($m in $script:Db.Mods) {
        foreach ($k in @($m.Units)) { if (-not $owner.ContainsKey($k)) { $owner[$k] = $m } }
    }
    $changed = $false
    $newFolder = @{}
    foreach ($u in @($script:Units.Values)) {
        if ($owner.ContainsKey($u.Key)) { continue }
        $fg = Get-FolderGroup $u
        if ($fg) {
            $fk = $fg.ToLowerInvariant()
            if ($newFolder.ContainsKey($fk)) {
                $fm = $newFolder[$fk]
                $fm.Units = @($fm.Units) + $u.Key
                if ($u.Ctime -lt [datetime]::MaxValue) { $d = [datetime]::MinValue; if ([datetime]::TryParse([string]$fm.Added, [ref]$d) -and $u.Ctime -lt $d) { $fm.Added = $u.Ctime.ToString('s') } }
                $owner[$u.Key] = $fm
                continue
            }
        }
        $name = $u.Label
        if ($u.Kind -eq 'pak' -or $u.Kind -eq 'asi') { $name = Clean-ModName $u.Label }
        elseif ($u.Kind -eq 'ue4ss-core') { $name = 'UE4SS (загрузчик скриптов)' }
        elseif ($u.Kind -eq 'ue4ss') { $name = Clean-ModName $u.Label }
        if ($fg) { $name = Get-FolderModName $fg }
        $m = New-ModRecord $name
        $m.Units = @($u.Key)
        $m.Source = 'найден в папке игры'
        if ($u.Ctime -lt [datetime]::MaxValue) { $m.Added = $u.Ctime.ToString('s') }
        $script:Db.Mods += $m
        $owner[$u.Key] = $m
        if ($fg) { $newFolder[$fg.ToLowerInvariant()] = $m }
        $changed = $true
    }
    if (Merge-AutoFolderMods) { $changed = $true }
    if (Merge-AutoSameName) { $changed = $true }
    # для найденных на диске модов «добавлен» = когда файлы появились в папке игры
    foreach ($m in $script:Db.Mods) {
        if ($m.Source -ne 'найден в папке игры') { continue }
        $min = [datetime]::MaxValue
        foreach ($k in @($m.Units)) { if ($script:Units.Contains($k) -and $script:Units[$k].Ctime -lt $min) { $min = $script:Units[$k].Ctime } }
        if ($min -lt [datetime]::MaxValue) {
            $d = [datetime]::MinValue
            if (-not [datetime]::TryParse([string]$m.Added, [ref]$d) -or $min -lt $d.AddSeconds(-1)) { $m.Added = $min.ToString('s'); $changed = $true }
        }
    }
    if ($changed) { Save-Db }
    Update-Runtime
}

function Update-Runtime {
    $script:RT = @{}
    $pakAll = @()
    foreach ($m in $script:Db.Mods) {
        Invoke-PumpUi
        $units = @()
        foreach ($k in @($m.Units)) { if ($script:Units.Contains($k)) { $units += $script:Units[$k] } }
        $rt = @{
            Units = $units; State = 'missing'; Kind = '—'; Size = [long]0; Areas = @(); Contents = @(); ContentStatus = 'none'; ContentMessage = ''
            AutoCategory = 'Другое'; Category = 'Другое'; Summary = ''; Conflicts = @(); ActiveConflicts = 0; Warn = @(); LoadPos = 0; Mtime = [datetime]::MinValue; CfgNames = @()
            MissingUnits = (@($m.Units).Count - $units.Count)
        }
        if ($units.Count -gt 0) {
            $on = @($units | Where-Object { $_.State -eq 'on' }).Count
            $off = @($units | Where-Object { $_.State -eq 'off' }).Count
            if ($on -eq $units.Count) { $rt.State = 'on' } elseif ($off -eq $units.Count) { $rt.State = 'off' } else { $rt.State = 'partial' }
            $kinds = @($units | ForEach-Object { $_.Kind } | Select-Object -Unique)
            if ($kinds.Count -eq 1) { $rt.Kind = $kinds[0] } else { $rt.Kind = 'mixed' }
            $all = New-Object System.Collections.Generic.List[string]
            $cfgNames = @()
            $areaCounts = @{}
            $statuses = @()
            $msgs = @()
            foreach ($u in $units) {
                $rt.Size += $u.Size
                if ($u.Mtime -gt $rt.Mtime) { $rt.Mtime = $u.Mtime }
                if ($u.Kind -eq 'pak') {
                    $c = Get-UnitContents $u
                    $statuses += $c.Status
                    if ($c.Message) { $msgs += $c.Message }
                    if (@($c.Files).Count -gt 0) { $all.AddRange([string[]]$c.Files) }
                    foreach ($cn in (Get-UnitAssetKeys $u).Cfg) { if (-not ($cfgNames -contains $cn)) { $cfgNames += $cn } }
                    foreach ($ak in $c.Areas.Keys) {
                        if (-not $areaCounts.ContainsKey($ak)) { $areaCounts[$ak] = 0 }
                        $areaCounts[$ak] = $areaCounts[$ak] + $c.Areas[$ak]
                    }
                    $pakAll += , @($m, $u)
                }
                if ($u.Warn -eq 'nopak') { $rt.Warn += (T 'Нет файла .pak — игра не загрузит эти .utoc/.ucas.') }
                if ($u.Warn -eq 'dup') { $rt.Warn += (T 'Есть одновременно включённая и выключенная копия файла — лишнюю лучше удалить.') }
                if ($u.Warn -eq 'noue4ss') { $rt.Warn += (T 'Для этого мода нужен UE4SS — он не установлен.') }
                if ($u.Warn -eq 'ue4ssoff') { $rt.Warn += (T 'UE4SS выключен — скрипт не будет работать, пока не включишь UE4SS.') }
            }
            $rt.Contents = $all.ToArray()
            $rt.CfgNames = $cfgNames
            if ($statuses -contains 'ok') { $rt.ContentStatus = 'ok' } elseif ($statuses -contains 'encrypted') { $rt.ContentStatus = 'encrypted' } elseif ($statuses.Count -gt 0) { $rt.ContentStatus = $statuses[0] }
            $rt.ContentMessage = (@($msgs | ForEach-Object { T ([string]$_) }) | Select-Object -Unique) -join '; '
            $rt.Areas = @(Get-AreaStats $areaCounts)
            # категория: сначала по названию, потом по содержимому, потом по типу
            $cat = $null
            if ($rt.Kind -eq 'ue4ss' -or $rt.Kind -eq 'ue4ss-core' -or $rt.Kind -eq 'asi') { $cat = 'Скрипты и утилиты' }
            if ($rt.Kind -eq 'dll') {
                $cat = 'Скрипты и утилиты'
                foreach ($u in $units) { if ($u.Product -eq 'ReShade') { $cat = 'Графика' } elseif ($u.Product -match 'OptiScaler|FSR3|Генерация') { $cat = 'Производительность' } }
            }
            $byName = Get-CategoryFromName $m.Name
            if (-not $byName) { foreach ($u in $units) { if (-not $byName) { $byName = Get-CategoryFromName $u.Label } } }
            if ($byName -and $byName -ne 'Скрипты и утилиты') { $cat = $byName }
            if (-not $cat) { $cat = $byName }
            if (-not $cat) { $cat = Get-CategoryFromAreas $rt.Areas }
            if (-not $cat) { $cat = 'Другое' }
            $rt.AutoCategory = $cat
            if ($rt.MissingUnits -gt 0) { $rt.Warn += (T 'Часть файлов мода не найдена на диске.') }
        } else {
            $rt.Warn += (T 'Файлы мода не найдены. Возможно, их удалили или переместили вручную.')
        }
        if ($m.CategoryAuto -or -not $m.Category) { $rt.Category = $rt.AutoCategory } else { $rt.Category = $m.Category }
        $rt.Summary = Get-ModSummary $m $rt
        $script:RT[$m.Id] = $rt
    }
    Update-Conflicts $pakAll
}

function Get-ModSummary($m, $rt) {
    switch ($rt.Kind) {
        'ue4ss-core' { return (T 'Загрузчик Lua-скриптов. Без него UE4SS-моды не работают.') }
        'ue4ss' { return (T 'Скрипт UE4SS (Lua).') }
        'asi' { return (T 'ASI-плагин — подгружается загрузчиком ASI Loader при запуске игры.') }
        'dll' {
            $p = ''
            foreach ($u in $rt.Units) { if ($u.Product) { $p = $u.Product } }
            return ((T 'Внедряемая библиотека: ') + (T $p) + '.')
        }
    }
    if ($rt.State -eq 'missing') { return (T 'Файлы не найдены') }
    $isLogic = $false
    foreach ($u in $rt.Units) { if ($u.Dir -match '(?i)\\LogicMods(\\|$)') { $isLogic = $true } }
    if ($isLogic) { return (T 'Блюпринт-мод (LogicMods) — работает через UE4SS / BPModLoader.') }
    $s = Get-AreaSummary $rt.Areas
    if ($s -and $script:Lang -eq 'en') { return ((T 'Меняет: ') + $s) }
    if ($s) { return ((T 'Меняет: ') + $s.Substring(0, 1).ToLowerInvariant() + $s.Substring(1)) }
    if ($rt.ContentStatus -eq 'encrypted') { return (T 'Содержимое зашифровано автором') }
    if ($rt.ContentStatus -eq 'noindex') { return (T 'Список файлов внутри недоступен') }
    return ''
}

$script:ConflictCache = @{ Sig = $null; Pairs = @() }

function Build-ConflictPairs($list) {
    # Ищет файлы, которые есть сразу в нескольких модах. Возвращает пары «мод — другой мод» с общими файлами.
    $first = New-Object 'System.Collections.Generic.Dictionary[string,int]'
    $firstPath = New-Object 'System.Collections.Generic.Dictionary[string,string]'
    $coll = New-Object 'System.Collections.Generic.Dictionary[string,object]'
    if ('S2MM.Conflicts' -as [type]) {
        # быстрый путь: сравнение делает скомпилированный код
        $aks = New-Object 'System.Collections.Generic.List[object]'
        $arr = New-Object 'string[][]' $list.Count
        for ($i = 0; $i -lt $list.Count; $i++) {
            $ak = Get-UnitAssetKeys $list[$i][1]
            $aks.Add($ak)
            $arr[$i] = [string[]]$ak.AKeys
            Invoke-PumpUi
        }
        foreach ($item in [S2MM.Conflicts]::Find($arr)) {
            $key = [string]$item[0]
            $idx = New-Object 'System.Collections.Generic.List[int]'
            foreach ($n in $item[1]) { $idx.Add([int]$n) }
            $coll[$key] = $idx
            $firstPath[$key] = $aks[$idx[0]].Paths[[int]$item[2]]
        }
    } else {
    for ($i = 0; $i -lt $list.Count; $i++) {
        $ak = Get-UnitAssetKeys $list[$i][1]
        $keys = $ak.AKeys
        for ($k = 0; $k -lt $keys.Length; $k++) {
            $key = $keys[$k]
            $o = 0
            if ($first.TryGetValue($key, [ref]$o)) {
                $l = $null
                if (-not $coll.TryGetValue($key, [ref]$l)) {
                    $l = New-Object 'System.Collections.Generic.List[int]'
                    $l.Add($o)
                    $coll[$key] = $l
                }
                $l.Add($i)
            } else {
                $first[$key] = $i
                $firstPath[$key] = $ak.Paths[$k]
            }
        }
        Invoke-PumpUi
    }
    }
    # порядок загрузки юнитов считаем один раз (а не для каждого общего файла)
    $sorted = New-Object System.Collections.ArrayList
    for ($i = 0; $i -lt $list.Count; $i++) {
        $pos = 0
        while ($pos -lt $sorted.Count -and (Compare-PakOrder $list[$sorted[$pos]][1] $list[$i][1]) -lt 0) { $pos++ }
        $sorted.Insert($pos, $i)
    }
    $rank = New-Object 'int[]' $list.Count
    for ($r = 0; $r -lt $sorted.Count; $r++) { $rank[$sorted[$r]] = $r }
    # общие файлы группируем по набору модов, в которых они встречаются
    $combos = @{}
    foreach ($key in $coll.Keys) {
        $idx = $coll[$key]
        $ck = [string]::Join(',', $idx.ToArray())
        $cb = $combos[$ck]
        if (-not $cb) { $cb = @{ Idx = $idx.ToArray(); Paths = (New-Object 'System.Collections.Generic.List[string]') }; $combos[$ck] = $cb }
        $cb.Paths.Add($firstPath[$key])
    }
    $pairs = @{}
    foreach ($cb in $combos.Values) {
        $idx = $cb.Idx
        for ($x = 0; $x -lt $idx.Length; $x++) {
            for ($y = 0; $y -lt $idx.Length; $y++) {
                if ($x -eq $y) { continue }
                $a = $list[$idx[$x]]; $b = $list[$idx[$y]]
                if ($a[0].Id -eq $b[0].Id) { continue }
                $pk = $a[0].Id + '|' + $b[0].Id
                if (-not $pairs.ContainsKey($pk)) { $pairs[$pk] = @{ SelfId = $a[0].Id; OtherId = $b[0].Id; Files = (New-Object 'System.Collections.Generic.List[string]'); Wins = 0; Loses = 0 } }
                $rec = $pairs[$pk]
                $rec.Files.AddRange($cb.Paths)
                if ($rank[$idx[$x]] -gt $rank[$idx[$y]]) { $rec.Wins = $rec.Wins + $cb.Paths.Count } else { $rec.Loses = $rec.Loses + $cb.Paths.Count }
            }
        }
    }
    $out = @()
    foreach ($rec in $pairs.Values) {
        $winner = 'self'
        if ($rec.Loses -gt 0 -and $rec.Wins -eq 0) { $winner = 'other' } elseif ($rec.Loses -gt 0) { $winner = 'mixed' }
        $hs = New-Object 'System.Collections.Generic.HashSet[string]'
        foreach ($f in $rec.Files) { [void]$hs.Add($f) }
        $files = New-Object 'string[]' $hs.Count
        $hs.CopyTo($files)
        [Array]::Sort($files)
        $out += [pscustomobject]@{ SelfId = $rec.SelfId; OtherId = $rec.OtherId; Files = $files; Winner = $winner }
    }
    return $out
}

function Update-Conflicts($pakAll) {
    # pakAll: массив пар (мод, юнит) для всех pak-юнитов.
    # Тяжёлый поиск общих файлов кэшируется: при включении/выключении состав модов не меняется.
    $list = @($pakAll)
    $sigParts = New-Object 'System.Collections.Generic.List[string]'
    foreach ($pair in $list) { $sigParts.Add($pair[0].Id + '>' + [string](Get-UnitContents $pair[1]).Key) }
    $sig = [string]::Join('|', $sigParts.ToArray())
    if ($script:ConflictCache.Sig -ne $sig) {
        $script:ConflictCache = @{ Sig = $sig; Pairs = @(Build-ConflictPairs $list) }
    }
    foreach ($rec in $script:ConflictCache.Pairs) {
        $rtA = $script:RT[$rec.SelfId]; $rtB = $script:RT[$rec.OtherId]
        if (-not $rtA -or -not $rtB) { continue }
        $other = Get-ModById $rec.OtherId
        $otherName = ''
        if ($other) { $otherName = (Get-ModName $other) }
        $active = ($rtA.State -ne 'off' -and $rtA.State -ne 'missing' -and $rtB.State -ne 'off' -and $rtB.State -ne 'missing')
        $rtA.Conflicts += [pscustomobject]@{ OtherId = $rec.OtherId; OtherName = $otherName; Files = $rec.Files; Active = $active; Winner = $rec.Winner }
        if ($active) { $rtA.ActiveConflicts = $rtA.ActiveConflicts + 1 }
    }
    # порядок загрузки включённых pak-модов
    $enabled = @()
    foreach ($pair in @($pakAll)) {
        if ($pair[1].State -ne 'off') { $enabled += $pair[1] }
    }
    $sorted = New-Object System.Collections.ArrayList
    foreach ($u in $enabled) {
        $pos = 0
        while ($pos -lt $sorted.Count -and (Compare-PakOrder $sorted[$pos] $u) -lt 0) { $pos++ }
        $sorted.Insert($pos, $u)
    }
    $script:LoadOrder = @($sorted)
    foreach ($m in $script:Db.Mods) {
        $rt = $script:RT[$m.Id]
        $best = 0
        foreach ($u in $rt.Units) {
            $idx = $sorted.IndexOf($u)
            if ($idx -ge 0 -and ($idx + 1) -gt $best) { $best = $idx + 1 }
        }
        $rt.LoadPos = $best
    }
}

# ---------------------------------------------------------------- включение / выключение

function Test-GameRunning {
    foreach ($n in @('Stalker2-Win64-Shipping', 'Stalker2-WinGDK-Shipping', 'Stalker2')) {
        try {
            $p = [Diagnostics.Process]::GetProcessesByName($n)
            $found = ($p.Length -gt 0)
            foreach ($x in $p) { $x.Dispose() }
            if ($found) { return $true }
        } catch { }
    }
    return $false
}

function Move-FileSafe([string]$fromAbs, [string]$toAbs, $ops) {
    if (Test-Path -LiteralPath $toAbs) { throw ((T 'Файл уже существует: ') + [IO.Path]::GetFileName($toAbs) + (T '. Удали лишнюю копию вручную.')) }
    try {
        [IO.File]::Move($fromAbs, $toAbs)
    } catch {
        throw (Get-FriendlyIoError $_.Exception ([IO.Path]::GetFileName($fromAbs)))
    }
    [void]$ops.Add(@{ Type = 'move'; From = $fromAbs; To = $toAbs })
}

function Undo-Ops($ops) {
    for ($i = $ops.Count - 1; $i -ge 0; $i--) {
        $op = $ops[$i]
        try {
            if ($op.Type -eq 'move') { [IO.File]::Move($op.To, $op.From) }
            elseif ($op.Type -eq 'text') { Write-TextUtf8 $op.Path $op.Old }
        } catch { Write-Log ('Откат не удался: ' + $_.Exception.Message) }
    }
}

function Set-UnitState($unit, [bool]$on, $ops) {
    if ($unit.Kind -eq 'ue4ss') {
        $mtPath = Get-Abs $unit.Ue4ssModsTxt
        $dirAbs = Get-Abs $unit.Dir
        $en = Join-Path $dirAbs 'enabled.txt'
        $enOff = Join-Path $dirAbs 'enabled.txt.disabled'
        $mt = Read-ModsTxt $mtPath
        $old = $null
        if ($mt.Exists) { $old = [IO.File]::ReadAllText($mtPath) }
        $entry = $mt.Map[$unit.Ue4ssName.ToLowerInvariant()]
        $changedTxt = $false
        if ($on) {
            if (Test-File $enOff) { Move-FileSafe $enOff $en $ops }
            if ($entry) {
                if ($entry.Value -ne '1') { $mt.Lines[$entry.Index] = ('{0} : 1' -f $entry.Name); $changedTxt = $true }
            } elseif (-not (Test-File $en)) {
                $line = ('{0} : 1' -f $unit.Ue4ssName)
                $insertAt = $mt.Lines.Count
                for ($i = 0; $i -lt $mt.Lines.Count; $i++) { if ($mt.Lines[$i] -match '^\s*;.*keybinds|^\s*Keybinds\s*:') { $insertAt = $i; break } }
                while ($insertAt -gt 0 -and $insertAt -eq $mt.Lines.Count -and $mt.Lines[$insertAt - 1] -eq '') { $insertAt-- }
                $mt.Lines.Insert($insertAt, $line)
                $changedTxt = $true
            }
        } else {
            if (Test-File $en) { Move-FileSafe $en $enOff $ops }
            if ($entry -and $entry.Value -ne '0') { $mt.Lines[$entry.Index] = ('{0} : 0' -f $entry.Name); $changedTxt = $true }
        }
        if ($changedTxt) {
            [void]$ops.Add(@{ Type = 'text'; Path = $mtPath; Old = $(if ($null -ne $old) { $old } else { '' }) })
            Write-ModsTxt $mtPath $mt
        }
        return
    }
    foreach ($f in $unit.Files) {
        if ($on -and $f.Disabled) { Move-FileSafe (Get-Abs $f.DiskRel) (Get-Abs $f.Rel) $ops }
        elseif (-not $on -and -not $f.Disabled) { Move-FileSafe (Get-Abs $f.DiskRel) (Get-Abs ($f.Rel + '.disabled')) $ops }
    }
}

function Set-ModState($mod, [bool]$on) {
    $rt = $script:RT[$mod.Id]
    if (-not $rt -or $rt.Units.Count -eq 0) { throw (T 'Файлы этого мода не найдены на диске.') }
    $ops = New-Object System.Collections.ArrayList
    try {
        foreach ($u in $rt.Units) { Set-UnitState $u $on $ops }
    } catch {
        Undo-Ops $ops
        throw
    }
    Write-Log (('{0}: {1}' -f $(if ($on) { 'Включён' } else { 'Выключен' }), $mod.Name))
}

function Set-ModsState($mods, [bool]$on) {
    # возвращает список ошибок
    $errors = @()
    foreach ($m in @($mods)) {
        $rt = $script:RT[$m.Id]
        if (-not $rt -or $rt.State -eq 'missing') { continue }
        if ($on -and $rt.State -eq 'on') { continue }
        if (-not $on -and $rt.State -eq 'off') { continue }
        try { Set-ModState $m $on } catch { $errors += ($m.Name + ': ' + $_.Exception.Message) }
    }
    Sync-Db
    return @($errors)
}

# ---------------------------------------------------------------- «сделать главным» (порядок загрузки)

function Get-StemBase([string]$stem) {
    return ($stem -replace '(?i)(_\d+)?_p$', '')
}

function Get-StemNumber([string]$stem) {
    $m = [regex]::Match($stem, '_(\d+)_p$', 'IgnoreCase')
    if ($m.Success) { return [int]$m.Groups[1].Value }
    if ($stem -match '(?i)_p$') { return 0 }
    return -1
}

function Set-ModTopPriority($mod) {
    # Переименовывает .pak/.utoc/.ucas мода в Имя_N_P, чтобы он грузился позже конфликтующих модов.
    $rt = $script:RT[$mod.Id]
    $pakUnits = @($rt.Units | Where-Object { $_.Kind -eq 'pak' })
    if ($pakUnits.Count -eq 0) { throw (T 'У этого мода нет .pak файлов.') }
    $others = @()
    foreach ($c in $rt.Conflicts) {
        $ort = $script:RT[$c.OtherId]
        if ($ort) { $others += @($ort.Units | Where-Object { $_.Kind -eq 'pak' }) }
    }
    if ($others.Count -eq 0) { throw (T 'У мода нет конфликтов — менять порядок не нужно.') }
    $maxN = 0
    foreach ($u in $others) { $n = Get-StemNumber $u.Label; if ($n -gt $maxN) { $maxN = $n } }
    $target = $maxN + 1
    $ops = New-Object System.Collections.ArrayList
    $renames = @()
    try {
        foreach ($u in $pakUnits) {
            $newStem = (Get-StemBase $u.Label) + '_' + $target + '_P'
            if ($newStem -ceq $u.Label) { continue }
            $newKey = ('pak:' + $u.Dir + '\' + $newStem).ToLowerInvariant()
            foreach ($f in $u.Files) {
                $newRel = $u.Dir + '\' + $newStem + '.' + ([IO.Path]::GetExtension($f.Rel).TrimStart('.'))
                $newDisk = $newRel
                if ($f.Disabled) { $newDisk = $newRel + '.disabled' }
                Move-FileSafe (Get-Abs $f.DiskRel) (Get-Abs $newDisk) $ops
            }
            $renames += , @($u.Key, $newKey)
        }
    } catch {
        Undo-Ops $ops
        throw
    }
    $keys = @($mod.Units)
    foreach ($r in $renames) { $keys = @($keys | ForEach-Object { if ($_ -eq $r[0]) { $r[1] } else { $_ } }) }
    $mod.Units = $keys
    $mod.Updated = (Get-Date).ToString('s')
    Save-Db
    Write-Log ('Приоритет повышен: ' + $mod.Name + ' -> _' + $target + '_P')
    Sync-Db
    return $target
}

# ---------------------------------------------------------------- удаление

function Remove-ToBackup([string]$abs, [string]$bucket) {
    $rel = Get-Rel $abs
    $dest = Get-AbsIn $bucket $rel
    Move-PathAcross $abs $dest
}

function Remove-PathSoft([string]$abs, [string]$bucket) {
    # В корзину Windows. Если корзина недоступна (флешка, слишком большой файл) или что-то пошло не так —
    # переносим в папку резервных копий менеджера, чтобы ничего не пропало безвозвратно.
    if ($script:IsWin -and ('S2MM.Recycle' -as [type])) {
        try {
            $aborted = $false
            $r = [S2MM.Recycle]::ToRecycleBin($abs, [ref]$aborted)
            if ($r -eq 0 -and -not $aborted -and -not (Test-Path -LiteralPath $abs)) { return 'recycle' }
        } catch { }
    }
    if (Test-Path -LiteralPath $abs) { Remove-ToBackup $abs $bucket }
    return 'backup'
}

function Remove-Mod($mod) {
    $rt = $script:RT[$mod.Id]
    $bucket = Join-Path $script:BackupRoot ('удалено_' + (Get-Date -Format 'yyyy-MM-dd_HH-mm-ss'))
    $where = @()
    $wholeFolder = $null
    if ($rt -and @($rt.Units).Count -gt 0) {
        $fgs = @($rt.Units | ForEach-Object { [string](Get-FolderGroup $_) } | Select-Object -Unique)
        if ($fgs.Count -eq 1 -and $fgs[0]) {
            $shared = $false
            foreach ($om in $script:Db.Mods) {
                if ($om.Id -eq $mod.Id) { continue }
                $ort = $script:RT[$om.Id]
                if ($ort) { foreach ($ou in $ort.Units) { if ([string](Get-FolderGroup $ou) -ieq $fgs[0]) { $shared = $true } } }
            }
            if (-not $shared -and (Test-Dir (Get-Abs $fgs[0]))) { $wholeFolder = $fgs[0] }
        }
    }
    if ($wholeFolder) {
        $where += Remove-PathSoft (Get-Abs $wholeFolder) $bucket
    } elseif ($rt) {
        foreach ($u in $rt.Units) {
            if ($u.Kind -eq 'ue4ss') {
                $mtPath = Get-Abs $u.Ue4ssModsTxt
                $mt = Read-ModsTxt $mtPath
                $e = $mt.Map[$u.Ue4ssName.ToLowerInvariant()]
                if ($e) { $mt.Lines.RemoveAt($e.Index); Write-ModsTxt $mtPath $mt }
                $where += Remove-PathSoft (Get-Abs $u.Dir) $bucket
                continue
            }
            foreach ($f in $u.Files) {
                $abs = Get-Abs $f.DiskRel
                if (Test-File $abs) { $where += Remove-PathSoft $abs $bucket }
            }
            foreach ($x in $u.Extras) {
                $abs = Get-Abs $x
                if (Test-File $abs) { $where += Remove-PathSoft $abs $bucket }
            }
        }
    }
    $script:Db.Mods = @($script:Db.Mods | Where-Object { $_.Id -ne $mod.Id })
    foreach ($p in $script:Db.Profiles) { $p.On = @($p.On | Where-Object { $_ -ne $mod.Id }) }
    Save-Db
    Write-Log ('Удалён мод: ' + $mod.Name)
    Sync-Db
    if ($where -contains 'backup') { return $bucket }
    return ''
}

function Remove-ModEntry($mod) {
    $script:Db.Mods = @($script:Db.Mods | Where-Object { $_.Id -ne $mod.Id })
    foreach ($p in $script:Db.Profiles) { $p.On = @($p.On | Where-Object { $_ -ne $mod.Id }) }
    Save-Db
    Sync-Db
}

function Merge-Mods($mods) {
    $mods = @($mods)
    if ($mods.Count -lt 2) { throw (T 'Выбери хотя бы два мода.') }
    $main = $mods[0]
    $units = @($main.Units)
    for ($i = 1; $i -lt $mods.Count; $i++) {
        $units += @($mods[$i].Units)
        if (-not $main.Description -and $mods[$i].Description) { $main.Description = $mods[$i].Description }
        if (-not $main.Url -and $mods[$i].Url) { $main.Url = $mods[$i].Url }
    }
    $main.Units = @($units | Select-Object -Unique)
    $ids = @($mods | Select-Object -Skip 1 | ForEach-Object { $_.Id })
    $script:Db.Mods = @($script:Db.Mods | Where-Object { $ids -notcontains $_.Id })
    Save-Db
    Sync-Db
    return $main
}

function Get-PartSuffix([string]$label) {
    # «NewContent» / «OverrideContent» из имени файла Zone Kit, иначе пусто
    if ($label -match '(?i)-Windows(?:NoEditor)?-([A-Za-z]*Content)$') { return $matches[1] }
    return ''
}

function Get-UnitsName($keys, [switch]$ByFile) {
    # название для набора файлов: по папке мода или по имени файла
    foreach ($k in @($keys)) {
        if (-not $script:Units.Contains($k)) { continue }
        $u = $script:Units[$k]
        $fg = Get-FolderGroup $u
        if ($fg -and -not $ByFile) { return (Get-FolderModName $fg) }
        if ($u.Kind -eq 'ue4ss-core') { return 'UE4SS (загрузчик скриптов)' }
        if ($u.Kind -eq 'pak' -or $u.Kind -eq 'asi' -or $u.Kind -eq 'ue4ss') {
            $n = Clean-ModName $u.Label
            if ($n) {
                $sfx = Get-PartSuffix $u.Label
                if ($ByFile -and $sfx) { $n += ' (' + $sfx + ')' }
                return $n
            }
        }
        return [string]$u.Label
    }
    return [string](@($keys)[0])
}

function Split-Mod($mod) {
    # Разбить мод на части. Части одного мода (одна папка-мод или …-NewContent + …-OverrideContent
    # с одним именем) остаются вместе; если такая часть одна — делим по файлам.
    # Разделённое запоминается, чтобы менеджер не склеивал и не предлагал склеить это снова.
    $units = @($mod.Units)
    if ($units.Count -lt 2) { throw (T 'Этот мод состоит из одной части.') }
    $groups = [ordered]@{}
    foreach ($k in $units) {
        $gk = 'unit:' + $k
        if ($script:Units.Contains($k)) {
            $u = $script:Units[$k]
            $fg = Get-FolderGroup $u
            if ($fg) { $gk = 'folder:' + $fg.ToLowerInvariant() }
            elseif ($u.Kind -eq 'pak') { $gk = 'part:' + ($u.Dir + '|' + (Get-PartKey $u.Label)).ToLowerInvariant() }
        }
        if (-not $groups.Contains($gk)) { $groups[$gk] = @() }
        $groups[$gk] += $k
    }
    $parts = @()
    if ($groups.Count -ge 2) { foreach ($gk in $groups.Keys) { $parts += , @($groups[$gk]) } }
    else { foreach ($k in $units) { $parts += , @($k) } }
    Add-ApartGroup $units
    $found = ($mod.Source -eq 'найден в папке игры')
    $byFile = ($groups.Count -lt 2)
    $mod.Units = @($parts[0])
    $mod.Name = Get-UnitsName $parts[0] -ByFile:$byFile
    $mod.NameAuto = $true
    for ($i = 1; $i -lt $parts.Count; $i++) {
        $n = New-ModRecord (Get-UnitsName $parts[$i] -ByFile:$byFile)
        $n.Units = @($parts[$i])
        $n.Source = $mod.Source
        if (-not $found -and $mod.Added) { $n.Added = $mod.Added }
        $script:Db.Mods += $n
    }
    Save-Db
    Sync-Db
}

# ---------------------------------------------------------------- наборы (профили)

function Save-Profile([string]$name) {
    $name = $name.Trim()
    if (-not $name) { throw (T 'Пустое имя набора.') }
    $on = @($script:Db.Mods | Where-Object { $r = $script:RT[$_.Id]; $r -and ($r.State -eq 'on' -or $r.State -eq 'partial') } | ForEach-Object { $_.Id })
    $existing = $null
    foreach ($p in $script:Db.Profiles) { if ($p.Name -eq $name) { $existing = $p } }
    if ($existing) { $existing.On = $on }
    else { $script:Db.Profiles += [pscustomobject]@{ Name = $name; On = $on; Created = (Get-Date).ToString('s') } }
    Save-Db
}

function Apply-Profile($profile) {
    $want = @{}
    foreach ($id in @($profile.On)) { $want[$id] = 1 }
    $toOn = @(); $toOff = @()
    foreach ($m in $script:Db.Mods) {
        $rt = $script:RT[$m.Id]
        if (-not $rt -or $rt.State -eq 'missing') { continue }
        if ($want.ContainsKey($m.Id)) { if ($rt.State -ne 'on') { $toOn += $m } }
        else { if ($rt.State -ne 'off') { $toOff += $m } }
    }
    $errors = @()
    foreach ($m in $toOff) { try { Set-ModState $m $false } catch { $errors += ($m.Name + ': ' + $_.Exception.Message) } }
    foreach ($m in $toOn) { try { Set-ModState $m $true } catch { $errors += ($m.Name + ': ' + $_.Exception.Message) } }
    Sync-Db
    return @($errors)
}

function Remove-Profile([string]$name) {
    $script:Db.Profiles = @($script:Db.Profiles | Where-Object { $_.Name -ne $name })
    Save-Db
}

# ---------------------------------------------------------------- импорт архивов

$script:ChooseVariants = $null    # колбэк UI: param($groups, $name, $multi) -> выбранные Id групп ('__ALL__' = отменить всё)
$script:ConfirmUpdate = $null     # колбэк UI: param($info) -> 'replace' | 'skip' | 'all'
$script:ConfirmConflict = $null   # колбэк UI: param($info) -> 'install' | 'disabled' | 'skip' | 'all'

$script:GenericFolderNames = @('desktop', 'рабочий стол', 'downloads', 'загрузки', 'новая папка', 'new folder', '~mods', 'mods', 'paks',
    'windows', 'temp', 'tmp', 'documents', 'документы', 'stalker2', 'content')

function Group-ImportPaths([string[]]$paths) {
    # Несколько файлов .pak/.ucas/.utoc из одной папки — это один мод, а не несколько.
    $order = New-Object System.Collections.ArrayList
    $loose = @{}
    foreach ($p in @($paths)) {
        if (-not $p) { continue }
        $p = $p.Trim().Trim('"')
        if ((Test-File $p) -and ([IO.Path]::GetExtension($p).ToLowerInvariant() -in @('.pak', '.utoc', '.ucas', '.sig', '.asi'))) {
            $dir = Split-Path -Parent $p
            $k = $dir.ToLowerInvariant()
            if (-not $loose.ContainsKey($k)) {
                $loose[$k] = @{ Path = $dir; Files = (New-Object System.Collections.ArrayList) }
                [void]$order.Add($loose[$k])
            }
            [void]$loose[$k].Files.Add($p)
            continue
        }
        [void]$order.Add(@{ Path = $p; Files = $null })
    }
    $res = @()
    foreach ($o in $order) {
        $files = $null
        if ($o.Files) { $files = @($o.Files) }
        $res += , @{ Path = $o.Path; Files = $files }
    }
    return $res
}

function Get-LooseGroupName([string[]]$files) {
    $names = @()
    foreach ($f in $files) {
        $leaf = [IO.Path]::GetFileName($f)
        $pn = Split-PakName $leaf
        if ($pn) { $n = Clean-ModName $pn.Stem } else { $n = Clean-ModName ([IO.Path]::GetFileNameWithoutExtension($leaf)) }
        if ($names -notcontains $n) { $names += $n }
    }
    if ($names.Count -eq 1) { return $names[0] }
    $prefix = $names[0]
    foreach ($n in $names) {
        $i = 0
        while ($i -lt $prefix.Length -and $i -lt $n.Length -and [char]::ToLowerInvariant($prefix[$i]) -eq [char]::ToLowerInvariant($n[$i])) { $i++ }
        $prefix = $prefix.Substring(0, $i)
    }
    $prefix = $prefix.Trim(' ', '-', '_', '.')
    if ($prefix.Length -ge 4) { return $prefix }
    $folder = Split-Path -Leaf (Split-Path -Parent @($files)[0])
    if ($folder -and ($script:GenericFolderNames -notcontains $folder.ToLowerInvariant())) { return (Clean-ModName $folder) }
    return $names[0]
}

function Get-NameSquash([string]$s) {
    $t = @(Get-NameTokens $s | Where-Object { $_ -notmatch '^\d+$' -and @('p', 'mod', 'mods', 'the', 'v', 'ver', 'version', 'stalker', 'stalker2', 's2', 'windows', 'pak', 'and', 'for', 'by', 'of', 'мод') -notcontains $_ })
    return $t
}

function Test-SimilarName([string]$a, [string[]]$others) {
    # «Похоже ли это на тот же мод?» — сравнение названий по словам
    $ta = @(Get-NameSquash $a)
    $sa = ($ta -join '')
    foreach ($b in @($others)) {
        if (-not $b) { continue }
        $tb = @(Get-NameSquash $b)
        $sb = ($tb -join '')
        if ($sa.Length -ge 4 -and $sb.Length -ge 4 -and ($sa.Contains($sb) -or $sb.Contains($sa))) { return $true }
        if ($ta.Count -gt 0 -and $tb.Count -gt 0) {
            $common = @($ta | Where-Object { $tb -contains $_ }).Count
            $union = @($ta + $tb | Select-Object -Unique).Count
            if ($union -gt 0 -and ($common / $union) -ge 0.5) { return $true }
        }
    }
    return $false
}

function Get-StagedPakKeys($items) {
    # Читает списки файлов внутри ещё не установленных .pak/.utoc (из распакованного архива).
    $byStem = [ordered]@{}
    foreach ($it in @($items)) {
        $destName = ($it.Dest -split '\\')[-1]
        $pn = Split-PakName $destName
        if (-not $pn -or ($pn.Ext -ne 'pak' -and $pn.Ext -ne 'utoc')) { continue }
        $destDir = Get-RelDir $it.Dest
        $k = ($destDir + '\' + $pn.Stem).ToLowerInvariant()
        if (-not $byStem.Contains($k)) {
            $byStem[$k] = @{ Label = $pn.Stem; PakRel = ''; Key = ('pak:' + $k); Set = (New-Object 'System.Collections.Generic.HashSet[string]'); First = @{} }
        }
        $g = $byStem[$k]
        if ($pn.Ext -eq 'pak') { $g.PakRel = $destDir + '\' + $pn.Stem + '.pak'; $r = Read-PakIndex $it.Src } else { $r = Read-UtocIndex $it.Src }
        foreach ($f in $r.Files) {
            $low = $f.ToLowerInvariant().Replace('\', '/')
            if ($script:IgnoreRx.IsMatch('/' + $low)) { continue }
            $key = $script:AssetExtRx.Replace($low, '')
            if ($g.Set.Add($key)) { $g.First[$key] = $f }
        }
    }
    $res = @()
    foreach ($g in $byStem.Values) {
        $arr = New-Object 'string[]' $g.Set.Count
        $g.Set.CopyTo($arr)
        $g.AKeys = $arr
        $res += , $g
    }
    return $res
}

function Find-ImportConflicts($staged, $excludeIds) {
    # С какими уже установленными модами новый мод делит файлы игры (до установки).
    $res = @()
    $staged = @($staged | Where-Object { $_.AKeys.Length -gt 0 })
    if ($staged.Count -eq 0) { return $res }
    $fast = [bool](('S2MM.Conflicts' -as [type]) -and ([S2MM.Conflicts].GetMethod('Common')))
    foreach ($m in $script:Db.Mods) {
        if (@($excludeIds) -contains $m.Id) { continue }
        $rt = $script:RT[$m.Id]
        if (-not $rt) { continue }
        $files = New-Object 'System.Collections.Generic.List[string]'
        $newWins = 0; $oldWins = 0
        foreach ($u in $rt.Units) {
            if ($u.Kind -ne 'pak') { continue }
            $ak = Get-UnitAssetKeys $u
            if ($ak.AKeys.Length -eq 0) { continue }
            foreach ($s in $staged) {
                if ($fast) { $common = [S2MM.Conflicts]::Common([string[]]$s.AKeys, [string[]]$ak.AKeys) }
                else { $common = @($ak.AKeys | Where-Object { $s.Set.Contains($_) }) }
                if (@($common).Count -eq 0) { continue }
                foreach ($ck in $common) { $files.Add($s.First[$ck]) }
                if ((Compare-PakOrder $s $u) -gt 0) { $newWins += @($common).Count } else { $oldWins += @($common).Count }
            }
            Invoke-PumpUi
        }
        if ($files.Count -gt 0) {
            $winner = 'new'
            if ($oldWins -gt 0 -and $newWins -eq 0) { $winner = 'old' } elseif ($oldWins -gt 0) { $winner = 'mixed' }
            $names = @($files | ForEach-Object { ($_ -split '/')[-1] } | Select-Object -Unique)
            $res += [pscustomobject]@{ ModId = $m.Id; Name = $m.Name; Count = $names.Count; Sample = @($names | Select-Object -First 4); Winner = $winner; Enabled = ($rt.State -ne 'off' -and $rt.State -ne 'missing') }
        }
    }
    return $res
}

function Find-7Zip {
    $c = @()
    try { $cmd = Get-Command 7z.exe -ErrorAction SilentlyContinue; if ($cmd) { $c += $cmd.Source } } catch { }
    if ($script:IsWin) {
        foreach ($k in @('HKLM:\SOFTWARE\7-Zip', 'HKCU:\SOFTWARE\7-Zip', 'HKLM:\SOFTWARE\WOW6432Node\7-Zip')) {
            try {
                $p = Get-ItemProperty -Path $k -ErrorAction SilentlyContinue
                foreach ($v in @($p.Path64, $p.Path)) { if ($v) { $c += (Join-Path $v '7z.exe') } }
            } catch { }
        }
    }
    foreach ($b in @($env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramW6432, (Join-Path ([string]$env:LOCALAPPDATA) 'Programs'))) {
        if ($b) { $c += (Join-Path $b (To-Native '7-Zip\7z.exe')) }
    }
    foreach ($p in $c) { if ($p -and (Test-File $p)) { return $p } }
    return $null
}

function Find-WinRar {
    $c = @()
    if ($script:IsWin) {
        try { $p = Get-ItemProperty -Path 'HKLM:\SOFTWARE\WinRAR' -ErrorAction SilentlyContinue; if ($p.exe64) { $c += $p.exe64 }; if ($p.exe32) { $c += $p.exe32 } } catch { }
    }
    foreach ($b in @($env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramW6432)) { if ($b) { $c += (Join-Path $b (To-Native 'WinRAR\WinRAR.exe')) } }
    foreach ($p in $c) { if ($p -and (Test-File $p)) { return $p } }
    return $null
}

function Get-SafeName([string]$name) {
    foreach ($ch in [IO.Path]::GetInvalidFileNameChars()) { $name = $name.Replace([string]$ch, '_') }
    foreach ($ch in @(':', '*', '?', '"', '<', '>', '|')) { $name = $name.Replace($ch, '_') }
    return $name.Trim()
}

function Expand-ZipSafe([string]$archive, [string]$dest) {
    $zip = [IO.Compression.ZipFile]::OpenRead($archive)
    try {
        foreach ($e in $zip.Entries) {
            $name = $e.FullName.Replace('\', '/')
            if ($name.EndsWith('/') -or -not $e.Name) { continue }
            $parts = @($name.Split('/') | Where-Object { $_ -and $_ -ne '.' -and $_ -ne '..' } | ForEach-Object { Get-SafeName $_ } | Where-Object { $_ })
            if ($parts.Count -eq 0) { continue }
            $target = [IO.Path]::Combine([string[]](@($dest) + $parts))
            Ensure-Dir (Split-Path -Parent $target)
            $in = $e.Open()
            try {
                $out = New-Object IO.FileStream($target, [IO.FileMode]::Create, [IO.FileAccess]::Write, [IO.FileShare]::None)
                try { Copy-StreamPumped $in $out } finally { $out.Dispose() }
            } finally { $in.Dispose() }
            Invoke-PumpUi
        }
    } finally { $zip.Dispose() }
}

function Expand-ModArchive([string]$archive, [string]$dest) {
    $ext = [IO.Path]::GetExtension($archive).ToLowerInvariant()
    Ensure-Dir $dest
    $errors = @()
    if ($ext -eq '.zip') {
        try { Expand-ZipSafe $archive $dest; return } catch { $errors += $_.Exception.Message }
    }
    $seven = Find-7Zip
    if ($seven) {
        $code = Start-ProcessSafe $seven ('x "-o' + $dest.TrimEnd('\') + '" -y -- "' + $archive + '"') -Hidden -Wait
        if ($code -eq 0) { return }
        $errors += ((T '7-Zip: код ') + $code)
    }
    $rar = Find-WinRar
    if ($rar) {
        $code = Start-ProcessSafe $rar ('x -ibck -y -o+ "' + $archive + '" "' + $dest.TrimEnd('\') + '\"') -Hidden -Wait
        if ($code -eq 0) { return }
        $errors += ((T 'WinRAR: код ') + $code)
    }
    if ($script:IsWin) {
        $tar = Join-Path $env:SystemRoot (To-Native 'System32\tar.exe')
        if (Test-File $tar) {
            $code = Start-ProcessSafe $tar ('-xf "' + $archive + '" -C "' + $dest.TrimEnd('\') + '"') -Hidden -Wait
            if ($code -eq 0) { return }
            $errors += ((T 'tar: код ') + $code)
        }
    }
    if ($ext -ne '.zip' -and -not $seven -and -not $rar) {
        throw (T 'Не получилось распаковать архив. Для .7z и .rar установи бесплатный 7-Zip (7-zip.org) или WinRAR — менеджер найдёт их сам.')
    }
    throw ((T 'Не получилось распаковать архив. ') + ($errors -join '; '))
}

function Parse-ArchiveName([string]$fileName) {
    # Nexus: "Name-123-1-2-3-1700000000"
    $base = [IO.Path]::GetFileNameWithoutExtension($fileName)
    $r = @{ Name = $base; Version = ''; NexusId = ''; Url = '' }
    $m = [regex]::Match($base, '^(?<name>.+?)-(?<id>\d{1,7})-(?<ver>[0-9a-zA-Z]+(?:-[0-9a-zA-Z]+)*?)-(?<ts>\d{9,11})$')
    if ($m.Success) {
        $r.Name = $m.Groups['name'].Value
        $r.NexusId = $m.Groups['id'].Value
        $r.Version = $m.Groups['ver'].Value.Replace('-', '.')
        $r.Url = 'https://www.nexusmods.com/stalker2heartofchornobyl/mods/' + $r.NexusId
    }
    $n = $r.Name.Replace('_', ' ')
    if ($n -notmatch '\s') { $n = [regex]::Replace($n, '([a-zа-я])([A-ZА-Я])', '$1 $2') }
    $n = ($n -replace '\s+', ' ').Trim()
    if ($n) { $r.Name = $n }
    return $r
}

function Find-Readme([string]$root) {
    $files = @(Get-ChildItem -LiteralPath $root -File -Recurse -Force -ErrorAction SilentlyContinue | Where-Object {
            ($_.Extension -match '(?i)^\.(txt|md)$') -and $_.Length -lt 200KB -and $_.Length -gt 10 -and
            $_.Name -notmatch '(?i)^(enabled|mods|license|licence|changelog|credits|ue4ss)'
        })
    if ($files.Count -eq 0) { return '' }
    $best = $files | Sort-Object -Property @{ Expression = { if ($_.Name -match '(?i)readme|read me|описание|description|info|инструкция|install') { 0 } else { 1 } } }, @{ Expression = { $_.FullName.Length } } | Select-Object -First 1
    try { return (Read-TextSmart $best.FullName 3000) } catch { return '' }
}

function Get-ImportPlan([string]$srcRoot, [string]$defaultName) {
    # Определяет, какие файлы и куда ставить. Возвращает @{ Items; Groups; Notes; HasUe4ssMods; HasUe4ssCore }
    $g = $script:Game
    $plan = @{ Items = (New-Object System.Collections.ArrayList); Groups = @(); Notes = @(); HasUe4ssMods = $false; HasUe4ssCore = $false; FolderNames = @() }
    $all = @(Get-ChildItem -LiteralPath $srcRoot -File -Recurse -Force -ErrorAction SilentlyContinue)
    $rels = @{}
    foreach ($f in $all) { $rels[$f.FullName] = (Get-RelIn $srcRoot $f.FullName) }
    $used = @{}
    $binRel = $g.BinRel

    # 1) архив повторяет структуру папки игры: .../Stalker2/Content/... или .../Stalker2/Binaries/...
    $mirrorBase = $null
    foreach ($f in $all) {
        $low = '\' + $rels[$f.FullName].ToLowerInvariant()
        $i = $low.IndexOf('\stalker2\content\')
        if ($i -lt 0) { $i = $low.IndexOf('\stalker2\binaries\') }
        if ($i -ge 0) { $mirrorBase = $rels[$f.FullName].Substring(0, $i); break }
    }
    if ($null -ne $mirrorBase) {
        $prefix = ''
        if ($mirrorBase) { $prefix = $mirrorBase.TrimEnd('\') + '\' }
        $pakGroups = [ordered]@{}
        foreach ($f in $all) {
            $rel = $rels[$f.FullName]
            if (-not $rel.StartsWith($prefix + 'Stalker2\', [StringComparison]::OrdinalIgnoreCase)) { continue }
            $dest = $rel.Substring($prefix.Length)
            $dest = 'Stalker2' + $dest.Substring(8)
            if ($g.Platform -eq 'WinGDK') { $dest = $dest -replace '(?i)^Stalker2\\Binaries\\Win64\\', 'Stalker2\Binaries\WinGDK\' }
            if ($g.Platform -eq 'Win64') { $dest = $dest -replace '(?i)^Stalker2\\Binaries\\WinGDK\\', 'Stalker2\Binaries\Win64\' }
            $grp = ''
            if (Split-PakName $f.Name) {
                $dd = Get-RelDir $dest
                if ($dd -ine $g.ModsRel -and $dd -ine $g.LogicRel -and $dd -ine $g.PaksRel) {
                    $grp = $dd
                    if (-not $pakGroups.Contains($dd)) { $pakGroups[$dd] = @{ Id = $dd; Label = $dd.Substring([Math]::Min($dd.Length, $g.PaksRel.Length)).TrimStart('\'); Files = @() } }
                    $pakGroups[$dd].Files += ($f.Name -replace '(?i)\.disabled$', '')
                }
            }
            [void]$plan.Items.Add(@{ Src = $f.FullName; Dest = $dest; Group = $grp })
            $used[$f.FullName] = 1
        }
        $plan.Groups = @($pakGroups.Values)
        if ($plan.Items.Count -gt 0) {
            foreach ($it in $plan.Items) {
                if ($it.Dest -match '(?i)\\ue4ss\\mods\\[^\\]+\\') { $plan.HasUe4ssMods = $true }
                if ($it.Dest -match '(?i)\\ue4ss\.dll$') { $plan.HasUe4ssCore = $true }
            }
            return $plan
        }
    }

    # 1b) «папочные» моды из Zone Kit / mod.io: <Папка>\Windows\...\Stalker2\Mods\<Имя>\Content\Paks\...
    #     такую папку целиком кладём в ~mods, как делают вручную
    $folderMods = [ordered]@{}
    foreach ($f in $all) {
        if (-not (Split-PakName $f.Name)) { continue }
        $s = '\' + $rels[$f.FullName]
        $folderRel = $null
        # корень такого мода — папка прямо перед первым «Windows\…\Stalker2\Mods\<Имя>\Content\Paks»
        # (внутри бывают части NewContent и OverrideContent — это половинки ОДНОГО мода)
        if ($s -match '(?i)^\\windows\\(?:[^\\]+\\){0,3}?stalker2\\mods\\[^\\]+\\content\\paks\\') { $folderRel = '' }
        else {
            $m1 = [regex]::Match($s, '(?i)\\(?<folder>[^\\]+)\\windows\\(?:[^\\]+\\){0,3}?stalker2\\mods\\[^\\]+\\content\\paks\\')
            if ($m1.Success) { $folderRel = $s.Substring(1, $m1.Groups['folder'].Index + $m1.Groups['folder'].Length - 1) }
            elseif ($s -match '(?i)^\\stalker2\\mods\\[^\\]+\\content\\paks\\') { $folderRel = '' }
            else {
                $m2 = [regex]::Match($s, '(?i)\\(?<folder>[^\\]+)\\stalker2\\mods\\[^\\]+\\content\\paks\\')
                if ($m2.Success) { $folderRel = $s.Substring(1, $m2.Groups['folder'].Index + $m2.Groups['folder'].Length - 1) }
            }
        }
        if ($null -ne $folderRel -and -not $folderMods.Contains($folderRel)) { $folderMods[$folderRel] = 1 }
    }
    $fmGroups = @()
    foreach ($folderRel in @($folderMods.Keys)) {
        if ($folderRel) {
            $folderAbs = Get-AbsIn $srcRoot $folderRel
            $folderName = ($folderRel -split '\\')[-1]
        } else {
            $folderAbs = $srcRoot
            $folderName = Split-Path -Leaf $srcRoot.TrimEnd('\', '/')
            if ($srcRoot.StartsWith($script:TempRoot, [StringComparison]::OrdinalIgnoreCase)) { $folderName = ($defaultName -replace '\s+', '') }
        }
        $folderName = Get-SafeName $folderName
        $prefixAbs = $folderAbs.TrimEnd('\', '/') + $script:Sep
        $paksInFolder = @()
        foreach ($f in $all) {
            if ($used.ContainsKey($f.FullName)) { continue }
            if ($folderRel -and -not $f.FullName.StartsWith($prefixAbs, [StringComparison]::OrdinalIgnoreCase)) { continue }
            $inner = Get-RelIn $folderAbs $f.FullName
            [void]$plan.Items.Add(@{ Src = $f.FullName; Dest = (Join-Rel (Join-Rel $g.ModsRel $folderName) $inner); Group = ('folder:' + $folderRel) })
            $used[$f.FullName] = 1
            if (Split-PakName $f.Name) { $paksInFolder += $f.Name }
        }
        $fmGroups += , @{ Id = ('folder:' + $folderRel); Label = ($folderName + (T '  (папка мода)')); Files = $paksInFolder }
        $plan.FolderNames += $folderName
    }
    $coreDll = $all | Where-Object { $_.Name -ieq 'UE4SS.dll' } | Select-Object -First 1
    if ($coreDll) {
        $base = $coreDll.DirectoryName
        if ((Split-Path -Leaf $base) -ieq 'ue4ss') { $base = Split-Path -Parent $base }
        foreach ($f in $all) {
            if (-not $f.FullName.StartsWith($base, [StringComparison]::OrdinalIgnoreCase)) { continue }
            $rel = Get-RelIn $base $f.FullName
            [void]$plan.Items.Add(@{ Src = $f.FullName; Dest = (Join-Rel $binRel $rel); Group = '' })
            $used[$f.FullName] = 1
        }
        $plan.HasUe4ssCore = $true
    }

    # 3) UE4SS-моды: папка с Scripts\main.lua или dlls\main.dll
    $ue = Get-Ue4ssInfo
    $modsRel = $ue.ModsRel
    if (-not $modsRel) { $modsRel = Join-Rel $binRel 'ue4ss\Mods' }
    $modDirs = @{}
    foreach ($f in $all) {
        if ($used.ContainsKey($f.FullName)) { continue }
        if ($f.Name -ieq 'main.lua' -and (Split-Path -Leaf $f.DirectoryName) -ieq 'scripts') { $modDirs[(Split-Path -Parent $f.DirectoryName)] = 1 }
        if ($f.Name -ieq 'main.dll' -and (Split-Path -Leaf $f.DirectoryName) -ieq 'dlls') { $modDirs[(Split-Path -Parent $f.DirectoryName)] = 1 }
    }
    foreach ($md in $modDirs.Keys) {
        $modName = Split-Path -Leaf $md
        if ($md.TrimEnd('\', '/') -eq $srcRoot.TrimEnd('\', '/')) { $modName = Get-SafeName ($defaultName -replace '\s+', '') }
        foreach ($f in $all) {
            if ($used.ContainsKey($f.FullName)) { continue }
            if (-not $f.FullName.StartsWith($md.TrimEnd('\', '/') + $script:Sep, [StringComparison]::OrdinalIgnoreCase)) { continue }
            $rel = Get-RelIn $md $f.FullName
            [void]$plan.Items.Add(@{ Src = $f.FullName; Dest = (Join-Rel (Join-Rel $modsRel $modName) $rel); Group = '' })
            $used[$f.FullName] = 1
        }
        $plan.HasUe4ssMods = $true
    }

    # 4) .pak / .utoc / .ucas
    $groups = [ordered]@{}
    foreach ($f in $all) {
        if ($used.ContainsKey($f.FullName)) { continue }
        $pn = Split-PakName $f.Name
        if (-not $pn) { continue }
        $relDir = Get-RelDir $rels[$f.FullName]
        $destDir = $g.ModsRel
        if (('\' + $relDir.ToLowerInvariant() + '\').Contains('\logicmods\')) { $destDir = $g.LogicRel }
        $name = $f.Name -replace '(?i)\.disabled$', ''
        if (-not $groups.Contains($relDir)) { $groups[$relDir] = @{ Id = $relDir; Label = $relDir; Files = @() } }
        $groups[$relDir].Files += $name
        [void]$plan.Items.Add(@{ Src = $f.FullName; Dest = (Join-Rel $destDir $name); Group = $relDir })
        $used[$f.FullName] = 1
    }
    $plan.Groups = @($fmGroups) + @($groups.Values)

    # 5) ASI-плагины (с их .ini и загрузчиком из той же папки)
    $asiDirs = @{}
    foreach ($f in $all) { if (-not $used.ContainsKey($f.FullName) -and $f.Extension -ieq '.asi') { $asiDirs[$f.DirectoryName] = 1 } }
    foreach ($d in $asiDirs.Keys) {
        foreach ($f in $all) {
            if ($used.ContainsKey($f.FullName) -or $f.DirectoryName -ne $d) { continue }
            if ($f.Extension -notmatch '(?i)^\.(asi|ini|dll|json|toml)$') { continue }
            [void]$plan.Items.Add(@{ Src = $f.FullName; Dest = (Join-Rel $binRel $f.Name); Group = '' })
            $used[$f.FullName] = 1
        }
    }
    return $plan
}

function Import-ModSource([string]$path, $files = $null, [bool]$multi = $false) {
    # Ставит мод из архива, папки или набора файлов из одной папки.
    # Возвращает @{ Mod; Updated; Notes; Files; Disabled } или @{ Cancel = 'skip' | 'all' }.
    if (-not $script:Game) { throw (T 'Сначала укажи папку с игрой.') }
    $path = $path.Trim().Trim('"')
    if (-not $files -and (Test-File $path) -and ([IO.Path]::GetExtension($path).ToLowerInvariant() -in @('.pak', '.utoc', '.ucas', '.sig', '.asi'))) {
        $files = @($path)
        $path = Split-Path -Parent $path
    }
    $tmp = $null
    $srcRoot = $null
    $displayName = ''
    $sourceLabel = [IO.Path]::GetFileName($path.TrimEnd('\', '/'))
    $meta = @{ Name = ''; Version = ''; Url = ''; NexusId = '' }
    try {
        if ($files) {
            # выбранные файлы (и их «пары» .pak/.ucas/.utoc с тем же именем) из одной папки
            $tmp = Join-Path $script:TempRoot ([guid]::NewGuid().ToString('N').Substring(0, 8))
            Ensure-Dir $tmp
            $stems = @{}
            foreach ($f in @($files)) {
                $leaf = [IO.Path]::GetFileName($f)
                $pn = Split-PakName $leaf
                if ($pn) { $stems[$pn.Stem.ToLowerInvariant()] = 'pak' } else { $stems[[IO.Path]::GetFileNameWithoutExtension($leaf).ToLowerInvariant()] = 'other' }
            }
            foreach ($sib in @(Get-ChildItem -LiteralPath $path -File -Force -ErrorAction SilentlyContinue)) {
                $spn = Split-PakName $sib.Name
                $take = $false
                if ($spn -and $stems[$spn.Stem.ToLowerInvariant()] -eq 'pak') { $take = $true }
                elseif ($stems[[IO.Path]::GetFileNameWithoutExtension($sib.Name).ToLowerInvariant()] -eq 'other') { $take = $true }
                if ($take) { Copy-FileSafe $sib.FullName (Join-Path $tmp ($sib.Name -replace '(?i)\.disabled$', '')) }
            }
            $meta = Parse-ArchiveName ((Get-LooseGroupName @($files)) + '.x')
            $srcRoot = $tmp
            $sourceLabel = (@($files | ForEach-Object { [IO.Path]::GetFileName($_) } | Select-Object -First 3) -join ', ')
            if (@($files).Count -gt 3) { $sourceLabel += ' …' }
        } elseif (Test-Dir $path) {
            $srcRoot = $path
            $meta = Parse-ArchiveName ((Split-Path -Leaf $path.TrimEnd('\', '/')) + '.dir')
        } elseif (Test-File $path) {
            $ext = [IO.Path]::GetExtension($path).ToLowerInvariant()
            $tmp = Join-Path $script:TempRoot ([guid]::NewGuid().ToString('N').Substring(0, 8))
            Ensure-Dir $tmp
            if ($ext -in @('.zip', '.7z', '.rar')) {
                Expand-ModArchive $path $tmp
                $meta = Parse-ArchiveName ([IO.Path]::GetFileName($path))
            } else {
                throw ((T 'Неподдерживаемый файл: ') + [IO.Path]::GetFileName($path) + (T '. Подойдут архивы .zip/.7z/.rar, папки или файлы .pak.'))
            }
            $srcRoot = $tmp
        } else {
            throw ((T 'Не найден путь: ') + $path)
        }
        $displayName = $meta.Name

        $plan = Get-ImportPlan $srcRoot $displayName
        # папка с безликим именем («Новая папка», «Загрузки»…), а внутри один «папочный» мод — называем по нему
        if (@($plan.FolderNames).Count -eq 1 -and -not $files -and (Test-Dir $path)) {
            $leafLow = (Split-Path -Leaf $path.TrimEnd('\', '/')).ToLowerInvariant()
            if ($script:GenericFolderNames -contains $leafLow) {
                $displayName = Clean-ModName $plan.FolderNames[0]
                $sourceLabel = $plan.FolderNames[0]
            }
        }
        if ($plan.Items.Count -eq 0) {
            throw (T 'В архиве не найдено файлов мода (.pak / .utoc / .ucas, UE4SS-скриптов или .asi).')
        }
        # несколько частей в разных папках: если они меняют одни и те же файлы игры — это взаимоисключающие
        # варианты (x2 / x5) и нужно спросить; если не пересекаются — это части одного мода, ставим всё
        if ($plan.Groups.Count -gt 1) {
            $gItems = @{}
            foreach ($it in $plan.Items) { if ($it.Group) { if (-not $gItems.ContainsKey($it.Group)) { $gItems[$it.Group] = @() }; $gItems[$it.Group] += , $it } }
            $gKeys = @{}; $gNames = @{}
            foreach ($gr in $plan.Groups) {
                $set = New-Object 'System.Collections.Generic.HashSet[string]'
                $nameSet = New-Object 'System.Collections.Generic.HashSet[string]'
                foreach ($it in @($gItems[$gr.Id])) {
                    $leaf = ($it.Dest -split '\\')[-1].ToLowerInvariant()
                    if (Split-PakName $leaf) { [void]$nameSet.Add($it.Dest.ToLowerInvariant()) }
                }
                try { foreach ($st in @(Get-StagedPakKeys @($gItems[$gr.Id]))) { foreach ($k in $st.AKeys) { [void]$set.Add($k) } } } catch { }
                $gKeys[$gr.Id] = $set; $gNames[$gr.Id] = $nameSet
            }
            $overlaps = @{}
            for ($x = 0; $x -lt $plan.Groups.Count; $x++) {
                for ($y = $x + 1; $y -lt $plan.Groups.Count; $y++) {
                    $a = $plan.Groups[$x].Id; $b = $plan.Groups[$y].Id
                    $hit = $false
                    foreach ($k in $gNames[$a]) { if ($gNames[$b].Contains($k)) { $hit = $true; break } }
                    if (-not $hit) { foreach ($k in $gKeys[$a]) { if ($gKeys[$b].Contains($k)) { $hit = $true; break } } }
                    if ($hit) {
                        if (-not $overlaps.ContainsKey($a)) { $overlaps[$a] = @() }; $overlaps[$a] += $b
                        if (-not $overlaps.ContainsKey($b)) { $overlaps[$b] = @() }; $overlaps[$b] += $a
                    }
                }
            }
        }
        if ($plan.Groups.Count -gt 1 -and $overlaps.Count -gt 0) {
            # отмечаем по умолчанию: всё, что не пересекается, и первый из каждого набора вариантов
            $checked = @()
            foreach ($gr in $plan.Groups) {
                $clash = $false
                foreach ($o in @($overlaps[$gr.Id])) { if ($checked -contains $o) { $clash = $true } }
                $gr.Checked = (-not $clash)
                if (-not $clash) { $checked += $gr.Id }
                $gr.Note = ''
                if ($overlaps.ContainsKey($gr.Id)) {
                    $others = @($plan.Groups | Where-Object { @($overlaps[$gr.Id]) -contains $_.Id } | ForEach-Object { $_.Label })
                    $gr.Note = ($others -join ', ')
                }
            }
            $chosen = @()
            if ($script:ChooseVariants) { $chosen = @(& $script:ChooseVariants $plan.Groups $displayName $multi) } else { $chosen = @($plan.Groups | ForEach-Object { $_.Id }) }
            if ($chosen -contains '__ALL__') { return @{ Cancel = 'all' } }
            if ($chosen.Count -eq 0) { return @{ Cancel = 'skip' } }
            $keep = New-Object System.Collections.ArrayList
            foreach ($it in $plan.Items) { if ($it.Group -eq '' -or ($chosen -contains $it.Group)) { [void]$keep.Add($it) } }
            $plan.Items = $keep
        }
        # одинаковые имена файлов из разных папок — берём первое
        $byDest = [ordered]@{}
        foreach ($it in $plan.Items) { $k = $it.Dest.ToLowerInvariant(); if (-not $byDest.Contains($k)) { $byDest[$k] = $it } }
        $items = @($byDest.Values)

        # что уже стоит и чьё это
        $owners = @{}
        $existing = @()
        foreach ($it in $items) {
            $abs = Get-Abs $it.Dest
            if ((Test-File $abs) -or (Test-File ($abs + '.disabled'))) {
                $existing += $it.Dest
                $uk = Get-UnitKeyForRel $it.Dest
                if ($uk) { foreach ($m in $script:Db.Mods) { if (@($m.Units) -contains $uk) { $owners[$m.Id] = $m } } }
            }
        }
        $updated = $false
        if ($existing.Count -gt 0) {
            # те же имена файлов: это новая версия того же мода или другой мод с совпадающими именами?
            $ownerNames = @($owners.Values | ForEach-Object { $_.Name })
            $compare = @($ownerNames)
            foreach ($o in $owners.Values) { $ort = $script:RT[$o.Id]; if ($ort) { foreach ($u in $ort.Units) { $compare += $u.Label } } }
            $similar = ($ownerNames.Count -eq 0) -or (Test-SimilarName $displayName $compare) -or (Test-SimilarName $sourceLabel $compare)
            $info = @{ ModName = $displayName; Owners = $ownerNames; Files = @($existing | ForEach-Object { ($_ -split '\\')[-1] }); Similar = $similar; Multi = $multi }
            $ans = 'replace'
            if ($script:ConfirmUpdate) { $ans = [string](& $script:ConfirmUpdate $info) }
            if ($ans -eq 'all') { return @{ Cancel = 'all' } }
            if ($ans -ne 'replace') { return @{ Cancel = 'skip' } }
            $updated = $true
        }

        # конфликты с другими модами (одинаковые файлы игры внутри .pak) — проверяем ДО установки
        $installDisabled = $false
        $conflicts = @()
        try { $conflicts = @(Find-ImportConflicts (Get-StagedPakKeys $items) @($owners.Keys)) } catch { Write-Log ('Проверка конфликтов перед установкой: ' + $_.Exception.Message) }
        # спрашиваем, только если мешает хотя бы один ВКЛЮЧЁННЫЙ мод (с выключенными конфликт будет виден в списке)
        if (@($conflicts | Where-Object { $_.Enabled }).Count -gt 0) {
            $ans = 'install'
            if ($script:ConfirmConflict) { $ans = [string](& $script:ConfirmConflict @{ ModName = $displayName; Conflicts = $conflicts; Multi = $multi }) }
            if ($ans -eq 'all') { return @{ Cancel = 'all' } }
            if ($ans -eq 'skip' -or -not $ans) { return @{ Cancel = 'skip' } }
            if ($ans -eq 'disabled') { $installDisabled = $true }
        }

        if ($updated) {
            $bucket = Join-Path $script:BackupRoot ('обновление_' + (Get-Date -Format 'yyyy-MM-dd_HH-mm-ss'))
            foreach ($rel in $existing) {
                foreach ($p in @((Get-Abs $rel), ((Get-Abs $rel) + '.disabled'))) {
                    if (Test-File $p) { Remove-ToBackup $p $bucket }
                }
            }
        }

        # копируем
        $installed = @()
        foreach ($it in $items) {
            $abs = Get-Abs $it.Dest
            Copy-FileSafe $it.Src $abs
            $installed += $it.Dest
        }

        # запись в базе
        $scan = Get-DiskUnits
        $keys = @($installed | ForEach-Object { Get-UnitKeyForRel $_ } | Where-Object { $_ -and $scan.Contains($_) } | Select-Object -Unique)
        $mod = $null
        if ($owners.Count -gt 0) { $mod = @($owners.Values)[0] }
        if (-not $mod) {
            foreach ($m in $script:Db.Mods) { foreach ($k in $keys) { if (@($m.Units) -contains $k) { $mod = $m } } }
        }
        $isNew = $false
        if (-not $mod) { $mod = New-ModRecord $displayName; $isNew = $true; $mod.NameAuto = $false }
        foreach ($m in @($script:Db.Mods)) {
            if ($m.Id -eq $mod.Id) { continue }
            $rest = @(@($m.Units) | Where-Object { $keys -notcontains $_ })
            if ($rest.Count -ne @($m.Units).Count) { $m.Units = $rest }
        }
        $script:Db.Mods = @($script:Db.Mods | Where-Object { $_.Id -eq $mod.Id -or @($_.Units).Count -gt 0 })
        $mod.Units = @(@($mod.Units) + $keys | Select-Object -Unique)
        if ($mod.NameAuto -and $displayName) { $mod.Name = $displayName; $mod.NameAuto = $false }
        if ($meta.Version) { $mod.Version = $meta.Version }
        if ($meta.Url -and -not $mod.Url) { $mod.Url = $meta.Url }
        $readme = Find-Readme $srcRoot
        if ($readme -and -not $mod.Description) { $mod.Description = $readme }
        $mod.Source = $sourceLabel
        $mod.Updated = (Get-Date).ToString('s')
        if ($updated -and -not $isNew) { $mod.UpdatedFiles = (Get-Date).ToString('s') }
        if ($isNew) { $script:Db.Mods += $mod }
        Save-Db

        # UE4SS-моды: включаем в mods.txt, если в архиве не было enabled.txt
        $notes = @()
        if ($plan.HasUe4ssMods) {
            $ue = Get-Ue4ssInfo
            if (-not $ue.Present -and -not $plan.HasUe4ssCore) { $notes += (T 'Для этого мода нужен UE4SS. Скачай UE4SS для STALKER 2 и перетащи его архив сюда же.') }
        }
        Sync-Db
        if ($plan.HasUe4ssMods) {
            $rt = $script:RT[$mod.Id]
            foreach ($u in @($rt.Units | Where-Object { $_.Kind -eq 'ue4ss' -and $_.State -ne 'on' })) {
                try { $ops = New-Object System.Collections.ArrayList; Set-UnitState $u $true $ops } catch { $notes += $_.Exception.Message }
            }
            Sync-Db
        }
        if ($installDisabled) {
            try { Set-ModState $mod $false } catch { $notes += ((T 'Не удалось выключить: ') + $_.Exception.Message) }
            Sync-Db
        }
        Write-Log (('{0}: {1} ({2} файлов){3}' -f $(if ($updated) { 'Обновлён' } else { 'Установлен' }), $mod.Name, $installed.Count, $(if ($installDisabled) { ', выключенным' } else { '' })))
        return @{ Mod = $mod; Updated = $updated; Notes = $notes; Files = $installed; Disabled = $installDisabled; Conflicts = $conflicts }
    } finally {
        if ($tmp) { try { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue } catch { } }
    }
}

# ---------------------------------------------------------------- резервная копия всех модов

function Get-ModFoldersForBackup {
    $g = $script:Game
    $res = @()
    foreach ($rel in @($g.ModsRel, $g.LogicRel)) { if (Test-Dir (Get-Abs $rel)) { $res += $rel } }
    $ue = Get-Ue4ssInfo
    if ($ue.ModsRel -and (Test-Dir (Get-Abs $ue.ModsRel))) { $res += $ue.ModsRel }
    return $res
}

function Get-BackupSize {
    $total = [long]0
    foreach ($rel in (Get-ModFoldersForBackup)) {
        foreach ($f in @(Get-ChildItem -LiteralPath (Get-Abs $rel) -File -Recurse -Force -ErrorAction SilentlyContinue)) { $total += $f.Length }
    }
    return $total
}

function New-FullBackup {
    $dest = Join-Path $script:BackupRoot ('копия_' + (Get-Date -Format 'yyyy-MM-dd_HH-mm-ss'))
    Ensure-Dir $dest
    foreach ($rel in (Get-ModFoldersForBackup)) {
        $src = Get-Abs $rel
        foreach ($f in @(Get-ChildItem -LiteralPath $src -File -Recurse -Force -ErrorAction SilentlyContinue)) {
            $t = Get-AbsIn $dest (Get-Rel $f.FullName)
            Copy-FileSafe $f.FullName $t
        }
    }
    if (Test-File $script:DbPath) { Copy-FileSafe $script:DbPath (Join-Path $dest 'mods.json') }
    $lines = @()
    foreach ($m in $script:Db.Mods) {
        $rt = $script:RT[$m.Id]
        $st = '?'
        if ($rt) { $st = $rt.State }
        $lines += ('[{0}] {1}  ({2})' -f $st, $m.Name, (@($m.Units) -join ', '))
    }
    Write-TextUtf8 (Join-Path $dest 'список_модов.txt') ($lines -join [Environment]::NewLine)
    Write-Log ('Резервная копия: ' + $dest)
    return $dest
}

# ---------------------------------------------------------------- запуск игры

function Start-Game {
    $g = $script:Game
    if (-not $g) { throw (T 'Не указана папка игры.') }
    if ($g.IsGamePass -and -not $g.Exe) { throw (T 'Версию из Xbox / Game Pass нужно запускать через приложение Xbox.') }
    if (-not $g.Exe) { throw (T 'Не найден Stalker2.exe в папке игры.') }
    $exe = Get-Abs $g.Exe
    [void](Start-ProcessSafe $exe '' (Split-Path -Parent $exe))
    Write-Log 'Запуск игры'
}
# ================================================================ ENGLISH
# Словарь: русская строка из кода -> английская. Создаётся из i18n/en.py (tools/gen_lang.py), руками не править.
$script:EnPairs = @(
    '   (авто)', '   (auto)',
    '   ·   нет прав на запись', '   ·   no write access',
    ' · выкл', ' · off',
    ' · работает локально, без Steam и интернета', ' · runs locally, no Steam or internet needed',
    ' · режим администратора', ' · administrator mode',
    ' · с конфликтами: {0}', ' · with conflicts: {0}',
    ' и др.', ' and more',
    ' и ещё ', ' and ',
    ' перестанет работать (его файлы уйдут в резервную копию).', ' will stop working (its files will be moved to the backup folder).',
    '(корень архива)', '(archive root)',
    ') в папку резервных копий менеджера.', ') to the manager''s backup folder.',
    '+   ДОБАВИТЬ МОД', '+   ADD MOD',
    ', и побеждает (грузится позже).', ', and wins (it loads later).',
    '. Если включить оба: ', '. If both are enabled: ',
    '. Подробности и решение — справа.', '. Details and a fix are on the right.',
    '. Этот мод сейчас выключен.', '. That mod is currently disabled.',
    ': файлы с такими же именами уже установлены —', ': files with the same names are already installed —',
    'ASI-плагин. Работает, только если установлен ASI Loader (обычно dinput8.dll, dsound.dll или winmm.dll рядом с игрой).', 'ASI plugin. Works only if an ASI Loader is installed (usually dinput8.dll, dsound.dll or winmm.dll next to the game).',
    'Lua-скрипт для UE4SS. Включается и выключается через mods.txt / enabled.txt — менеджер делает это сам.', 'Lua script for UE4SS. It is switched on and off through mods.txt / enabled.txt — the manager does this for you.',
    'S.T.A.L.K.E.R. 2 (Stalker2*.exe)|Stalker2*.exe|Любой файл в папке игры|*.*', 'S.T.A.L.K.E.R. 2 (Stalker2*.exe)|Stalker2*.exe|Any file in the game folder|*.*',
    'UE4SS: установлен', 'UE4SS: installed',
    'UE4SS: установлен, выключен', 'UE4SS: installed, disabled',
    'В «{0}» есть варианты на выбор', '«{0}» has options to choose from',
    '» исчезнет из списка. Файлов на диске у него уже нет.', '» will be removed from the list. Its files are already gone from the disk.',
    '» меняет те же файлы игры, что и уже установленные моды:', '» changes the same game files as these installed mods:',
    '» называются так же, как файлы уже установленного мода ', '» have the same names as the files of the installed mod ',
    '» теперь загружается позже конфликтующих модов', '» now loads after the conflicting mods',
    'Автоматически (', 'Automatic (',
    'Автор зашифровал список файлов внутри архива — что именно меняет мод, узнать нельзя. Ориентируйся на описание.', 'The author encrypted the file list inside the archive, so it is impossible to tell what the mod changes. Rely on its description.',
    'Архив или файлы мода (.zip, .7z, .rar, .pak)…', 'Archive or mod files (.zip, .7z, .rar, .pak)…',
    'Без файлов', 'Missing files',
    'Библиотека, которую игра подгружает при запуске. Выключение переименовывает её в .disabled.', 'A library the game loads at startup. Disabling renames it to .disabled.',
    'В архиве мода нет списка имён файлов — подробности недоступны.', 'The mod archive has no file-name list, so details are unavailable.',
    'В разметке нет элемента ', 'Missing UI element ',
    'ВКЛ / ВЫКЛ. Выключенный мод никуда не пропадает: к его файлам просто дописывается .disabled, и игра их не видит. Включение возвращает имя обратно.', 'ON / OFF. A disabled mod does not go anywhere: ".disabled" is added to its file names, so the game does not see them. Enabling restores the names.',
    'Версия: Xbox / Game Pass', 'Version: Xbox / Game Pass',
    'Включаю', 'Enabling',
    'Включаю моды…', 'Enabling mods…',
    'Включено', 'Enabled',
    'Включено: {0}', 'Enabled: {0}',
    'Включить «', 'Enable «',
    'Включить все моды', 'Enable all mods',
    'Включён', 'Enabled',
    'Включён частично', 'Partly enabled',
    'Включён: ', 'Enabled: ',
    'Включённые', 'Enabled',
    'Внимание, сталкер!', 'Attention, stalker!',
    'Внимание, сталкер! Возможен конфликт', 'Attention, stalker! Possible conflict',
    'Внутри только служебные файлы.', 'Only service files inside.',
    'Все моды', 'All mods',
    'Все моды включены', 'All mods enabled',
    'Все моды выключены', 'All mods disabled',
    'Выбери архив(ы) или файлы мода. Можно выбрать сразу несколько', 'Choose mod archive(s) or files. You can pick several at once',
    'Выбери папку с модом (например, папку SurvivalHUD — ту, которую обычно кидают в ~mods целиком)', 'Choose the mod folder (for example the SurvivalHUD folder — the one you would normally drop into ~mods as a whole)',
    'Выбери, с какой работать:', 'Choose which one to use:',
    'Выбранные моды станут одной строкой и будут включаться и выключаться вместе. Как назвать?', 'The selected mods will become one entry and will be switched on and off together. What should it be called?',
    'Выбрано: {0} {1}', 'Selected: {0} {1}',
    'Выбрать', 'Select',
    'Выключаю', 'Disabling',
    'Выключаю моды…', 'Disabling mods…',
    'Выключен', 'Disabled',
    'Выключен: ', 'Disabled: ',
    'Выключенные', 'Disabled',
    'Выключено', 'Disabled',
    'Выключить все', 'Disable all',
    'Выключить все моды (чистая игра)', 'Disable all mods (vanilla game)',
    'Выключить все моды?', 'Disable all mods?',
    'Где установлена игра?', 'Where is the game installed?',
    'Готово', 'Done',
    'Готово, но есть нюанс', 'Done, with a note',
    'Да', 'Yes',
    'Данные менеджера: ', 'Manager data: ',
    'Загрузчик скриптов UE4SS (dwmapi.dll). Если его выключить — перестанут работать все UE4SS-моды и блюпринт-моды из LogicMods.', 'The UE4SS script loader (dwmapi.dll). If you disable it, all UE4SS mods and blueprint mods from LogicMods stop working.',
    'Закрыть', 'Close',
    'Заменить', 'Replace',
    'Запомню, какие моды сейчас включены. Потом можно вернуться к этому набору в один клик.', 'I will remember which mods are enabled right now. Later you can return to this set in one click.',
    'Запуск с правами администратора отменён.', 'Starting as administrator was cancelled.',
    'Запускаю игру… Удачной охоты, сталкер.', 'Launching the game… Good hunting, stalker.',
    'ИГРА ЗАПУЩЕНА', 'GAME IS RUNNING',
    'ИГРАТЬ', 'PLAY',
    'Игра загрузит этот мод при следующем запуске.', 'The game will load this mod next time it starts.',
    'Игра запущена — включать и выключать моды лучше после её закрытия · ', 'The game is running — better to switch mods after closing it · ',
    'Игра не выбрана', 'No game selected',
    'Игра не найдена', 'Game not found',
    'Игра сейчас запущена', 'The game is running',
    'Игра уже запущена', 'The game is already running',
    'Импорт ', 'Import ',
    'Ищу игру на дисках…', 'Looking for the game on your drives…',
    'КОНФЛИКТ', 'CONFLICT',
    'КОНФЛИКТ ×', 'CONFLICT ×',
    'КОНФЛИКТЫ. Если два мода содержат один и тот же файл игры, сработает только один — тот, что грузится позже (по алфавиту и по номеру _N_P в конце имени). Кнопка «Сделать главным» меняет порядок.', 'CONFLICTS. If two mods contain the same game file, only one of them works — the one that loads later (alphabetically, and by the _N_P number at the end of the name). The "Make this mod the main one" button changes the order.',
    'Мод разделится на отдельные строки. Части одного мода (например …-NewContent и …-OverrideContent) останутся вместе. Файлы на диске не меняются, и менеджер больше не будет сам склеивать эти части.', 'The mod will be split into separate entries. Parts of one mod (for example …-NewContent and …-OverrideContent) stay together. Files on disk do not change, and the manager will not glue these parts back by itself.',
    'Как это работает', 'How it works',
    'Конфликтов: {0}', 'Conflicts: {0}',
    'Копирую моды…', 'Copying mods…',
    'Копия лежит здесь:', 'The backup is here:',
    'Мод «', 'Mod «',
    'Мод есть в списке, но его файлов на диске нет.', 'The mod is listed, but its files are not on the disk.',
    'Модов пока нет', 'No mods yet',
    'Модов: {0} · включено: {1}', 'Mods: {0} · enabled: {1}',
    'Моды (*.zip, *.7z, *.rar, *.pak)|*.zip;*.7z;*.rar;*.pak;*.utoc;*.ucas;*.asi|Все файлы|*.*', 'Mods (*.zip, *.7z, *.rar, *.pak)|*.zip;*.7z;*.rar;*.pak;*.utoc;*.ucas;*.asi|All files|*.*',
    'НЕТ ФАЙЛОВ', 'NO FILES',
    'Набор ', 'Set ',
    'Набор включён: ', 'Set enabled: ',
    'Набор сохранён: ', 'Set saved: ',
    'Наборы удалены', 'Sets deleted',
    'Нажми кнопку ниже и выбери архив с модом (.zip, .7z, .rar). Менеджер сам разложит файлы по нужным папкам.', 'Press the button below and choose a mod archive (.zip, .7z, .rar). The manager puts the files where they belong.',
    'Найти игру автоматически', 'Find the game automatically',
    'Напиши, что делает мод — пригодится через месяц.', 'Write down what the mod does — it will help a month from now.',
    'Нашлось несколько копий игры', 'Several copies of the game found',
    'Не получилось', 'Something went wrong',
    'Не получилось найти S.T.A.L.K.E.R. 2 автоматически. Укажи папку вручную: выбери Stalker2.exe.', 'Could not find S.T.A.L.K.E.R. 2 automatically. Point to the folder manually: choose Stalker2.exe.',
    'Не получилось найти S.T.A.L.K.E.R. 2 автоматически. Укажи папку с игрой — ту, где лежат Stalker2.exe и папка Stalker2.', 'Could not find S.T.A.L.K.E.R. 2 automatically. Point to the game folder — the one with Stalker2.exe and the Stalker2 folder.',
    'Не удалось открыть выбор папки. Просто перетащи папку с модом в окно менеджера.', 'Could not open the folder picker. Just drag the mod folder into the manager window.',
    'Не удалось перезапустить менеджер: ', 'Could not restart the manager: ',
    'Не удалось прочитать архив мода: ', 'Could not read the mod archive: ',
    'Некоторые части архива меняют одни и те же файлы игры — значит, это взаимоисключающие варианты (например, x2 / x5). Менеджер уже отметил по одному из каждого набора и всё остальное; поменяй выбор, если нужно.', 'Some parts of the archive change the same game files, so they are alternative options (for example x2 / x5). The manager has already ticked one of each set and everything else; change the selection if needed.',
    'Необработанная ошибка: ', 'Unhandled error: ',
    'Ничего не найдено', 'Nothing found',
    'Нужны права администратора', 'Administrator rights needed',
    'Обновить', 'Update',
    'Обновить мод?', 'Update the mod?',
    'Обновлено: ', 'Updated: ',
    'Объединено в «', 'Merged into «',
    'Объединить', 'Merge',
    'Объединить моды', 'Merge mods',
    'Открыть настройки и сохранения игры', 'Open game settings and saves',
    'Открыть папку', 'Open folder',
    'Открыть папку ~mods', 'Open the ~mods folder',
    'Открыть папку игры', 'Open the game folder',
    'Открыть папку резервных копий', 'Open the backup folder',
    'Отмена', 'Cancel',
    'Отменить всё', 'Cancel everything',
    'Отметь наборы, которые больше не нужны. Сами моды не трогаю.', 'Tick the sets you no longer need. The mods themselves are not touched.',
    'Ошибка: ', 'Error: ',
    'ПОКАЗАТЬ ВСЕ', 'SHOW ALL',
    'ПОКАЗАТЬ СОДЕРЖИМОЕ АРХИВА ({0} {1})', 'SHOW ARCHIVE CONTENTS ({0} {1})',
    'Папка игры не выбрана — нажми, чтобы указать', 'Game folder not set — click to choose',
    'Папка игры: ', 'Game folder: ',
    'Папку с модом…', 'Mod folder…',
    'Перед отключением', 'Before disabling',
    'Перезапустить', 'Restart',
    'Перезапустить от имени администратора', 'Restart as administrator',
    'Переключаю', 'Switching',
    'Пересекается с: ', 'Overlaps with: ',
    'Пересканировать (F5)', 'Rescan (F5)',
    'Перетащи архив с модом (.zip, .7z, .rar) прямо в это окно или нажми кнопку ниже. Менеджер сам разложит файлы по нужным папкам.', 'Drag a mod archive (.zip, .7z, .rar) right into this window or press the button below. The manager puts the files where they belong.',
    'По имени', 'By name',
    'По категории', 'By category',
    'По порядку загрузки', 'By load order',
    'Позже', 'Later',
    'Понятно', 'Got it',
    'Попробовать всё равно', 'Try anyway',
    'Попробуй другой запрос или выбери «Все моды» слева.', 'Try a different search or pick "All mods" on the left.',
    'Похоже, это новая версия мода ', 'This looks like a new version of the mod ',
    'Правит настройки игры: ', 'Edits game settings: ',
    'Правит те же файлы, что и ', 'Edits the same files as ',
    'Применяю набор «', 'Applying set «',
    'Пропустить', 'Skip',
    'Пропустить этот мод', 'Skip this mod',
    'Пропущено: ', 'Skipped: ',
    'Путь не найден: ', 'Path not found: ',
    'Разделить', 'Split',
    'Разделить мод?', 'Split the mod?',
    'Резервная копия всех модов…', 'Back up all mods…',
    'Резервная копия готова', 'Backup is ready',
    'С конфликтами', 'With conflicts',
    'С модом «{0}» — {1} {2}', 'With «{0}» — {1} {2}',
    'СКРЫТЬ СОДЕРЖИМОЕ ({0})', 'HIDE CONTENTS ({0})',
    'Сбой: ', 'Failure: ',
    'Сделать главным', 'Make it the main one',
    'Сделать мод главным?', 'Make this mod the main one?',
    'Сделать резервную копию?', 'Make a backup?',
    'Сейчас не мешают друг другу: один из модов выключен.', 'They do not interfere right now: one of the mods is disabled.',
    'Скопировать', 'Copy',
    'Скопирую папки ~mods, LogicMods и моды UE4SS (', 'I will copy the ~mods and LogicMods folders and the UE4SS mods (',
    'Сначала включённые', 'Enabled first',
    'Сначала новые', 'Newest first',
    'Сначала укажи папку с игрой.', 'Set the game folder first.',
    'Сохранить', 'Save',
    'Сохранить набор модов', 'Save the mod set',
    'Сохранить текущий набор…', 'Save the current set…',
    'Список обновлён', 'List refreshed',
    'Сработает «{0}» — изменения этого мода в общих файлах не применятся.', '«{0}» wins — this mod''s changes to the shared files will not apply.',
    'Сработает этот мод — он загружается позже.', 'This mod wins — it loads later.',
    'Ссылка должна начинаться с http:// или https://', 'The link must start with http:// or https://',
    'Текущий набор сохранится как «Перед отключением», чтобы вернуть всё одним кликом.', 'The current set will be saved as "Before disabling" so you can bring everything back in one click.',
    'УДАЛЕНИЕ. Файлы уходят в корзину Windows. При обновлении мода старые файлы сохраняются в резервной копии.', 'DELETING. Files go to the Windows Recycle Bin. When a mod is updated, the old files are kept in a backup.',
    'УКАЗАТЬ ПАПКУ ИГРЫ', 'CHOOSE GAME FOLDER',
    'УСТАНОВКА. Перетащи архив в окно: .pak попадут в ~mods, скрипты UE4SS — в ue4ss\Mods, .asi — к exe игры. «Папочные» моды (например SurvivalHUD) кладутся в ~mods целиком, как в инструкции автора. Если в архиве есть взаимоисключающие варианты, менеджер спросит, какой ставить.', 'INSTALLING. Drop an archive into the window: .pak files go to ~mods, UE4SS scripts to ue4ss\Mods, .asi next to the game exe. Folder mods (for example SurvivalHUD) are placed in ~mods as a whole folder, just like the author''s instructions say. If the archive has mutually exclusive options, the manager asks which one to install.',
    'ЧАСТИ ОДНОГО МОДА. Если мод состоит из нескольких файлов (например …-NewContent и …-OverrideContent), он показывается одной строкой. Моды с почти одинаковыми названиями менеджер предложит объединить; объединить и разделить можно и вручную.', 'PARTS OF ONE MOD. If a mod consists of several files (for example …-NewContent and …-OverrideContent), it is shown as one entry. The manager offers to merge mods with almost the same names; you can also merge and split them by hand.',
    'ЯЗЫК. Переключатель RU / EN — вверху окна.', 'LANGUAGE. The RU / EN switch is at the top of the window.',
    'Убрать', 'Remove',
    'Убрать из списка?', 'Remove from the list?',
    'Удалено: ', 'Deleted: ',
    'Удалить', 'Delete',
    'Удалить ', 'Delete ',
    'Удалить мод?', 'Delete the mod?',
    'Удалить наборы', 'Delete sets',
    'Удалить наборы…', 'Delete sets…',
    'Укажи Stalker2.exe в папке с игрой', 'Choose Stalker2.exe in the game folder',
    'Укажи папку с игрой, чтобы начать.', 'Choose the game folder to start.',
    'Указать папку игры…', 'Choose the game folder…',
    'Устанавливаю: ', 'Installing: ',
    'Установить', 'Install',
    'Установить выключенным', 'Install disabled',
    'Установить мод из архива (.zip, .7z, .rar) или .pak. В режиме администратора Windows не даёт перетаскивать файлы из Проводника — пользуйся этой кнопкой.', 'Install a mod from an archive (.zip, .7z, .rar) or .pak. In administrator mode Windows does not allow dragging files from Explorer — use this button.',
    'Установка отменена', 'Installation cancelled',
    'Установлено выключенным: ', 'Installed disabled: ',
    'Установлено: ', 'Installed: ',
    'Файлы лежат на месте, но игра их не видит.', 'The files stay in place, but the game does not see them.',
    'Файлы мода «', 'The files of «',
    'Файлы мода не найдены на диске.', 'The mod files were not found on the disk.',
    'Файлы не найдены', 'Files not found',
    'ЧАСТЬ ВЫКЛЮЧЕНА', 'PARTLY OFF',
    'ЧТО МЕНЯЕТ. Менеджер заглядывает внутрь .pak / .utoc и по путям файлов определяет, что правит мод: оружие, торговлю, лут, погоду и т.д.', 'WHAT IT CHANGES. The manager looks inside .pak / .utoc files and works out from the file paths what the mod edits: weapons, trading, loot, weather and so on.',
    'Часть изменений этого мода не работает: те же файлы берутся из ', 'Some of this mod''s changes do not apply: the same files are taken from ',
    'Часть общих файлов возьмётся из этого мода, часть — из другого.', 'Some shared files will come from this mod, some from the other.',
    'Часть файлов выключена. Переключатель включит всё.', 'Some files are disabled. The switch will enable everything.',
    'Часть файлов мода выключена — обычно это значит, что мод работает не полностью. Переключатель включит всё.', 'Some of the mod''s files are disabled — usually this means the mod only partly works. The switch will enable everything.',
    'Читаю моды…', 'Reading mods…',
    'версия ', 'version ',
    'вкл', 'on',
    'выкл', 'off',
    'добавлен ', 'added ',
    'доп. файл', 'extra file',
    'модов: ', 'mods: ',
    'нет на диске', 'not on disk',
    'обновлён ', 'updated ',
    'сработает «{0}»', '«{0}» wins',
    'сработает новый мод', 'the new mod wins',
    'часть файлов из одного, часть из другого', 'some files from one, some from the other',
    '…и ещё ', '…and ',
    '№ {0} в порядке загрузки', '#{0} in load order',
    'Похоже, это части одних и тех же модов', 'These look like parts of the same mods',
    'Эти файлы называются почти одинаково — скорее всего, каждый набор это один мод из нескольких частей. Объединённый мод включается и выключается одним переключателем, разделить его обратно можно в любой момент. То, что не отметишь, менеджер больше предлагать не будет.', 'These files have almost the same names, so each set is most likely one mod made of several parts. A merged mod is switched on and off with one switch, and you can split it back at any time. Whatever you leave unticked will not be suggested again.',
    'Объединить отмеченные', 'Merge selected',
    'Не объединять', 'Don''t merge',
    'Похожих частей одного мода не нашлось.', 'No parts of the same mod were found.',
    'Найти части одного мода…', 'Find parts of the same mod…',
    'Объединено: ', 'Merged: ',
    'ЯЗЫК', 'LANGUAGE',
    'Архивы .zip / .7z / .rar, папки или файлы .pak', 'Archives .zip / .7z / .rar, folders or .pak files',
    'ВКЛЮЧИТЬ ВЫБРАННЫЕ', 'ENABLE SELECTED',
    'ВЫКЛЮЧИТЬ ВЫБРАННЫЕ', 'DISABLE SELECTED',
    'Версия', 'Version',
    'Включить / выключить (пробел)', 'Enable / disable (space)',
    'Выбери мод в списке', 'Pick a mod in the list',
    'ДОБАВИТЬ МОД', 'ADD MOD',
    'Действия сразу для всех выбранных модов.', 'Actions for all selected mods at once.',
    'ЕЩЁ', 'MORE',
    'Если мод состоит из нескольких .pak — объедини их, чтобы включать и выключать одной кнопкой.', 'If a mod consists of several .pak files, merge them so they switch on and off with one button.',
    'ЗАМЕТКИ', 'NOTES',
    'Запустить игру', 'Launch the game',
    'Здесь будет видно, что он меняет, из каких файлов состоит и с чем конфликтует.', 'Here you will see what it changes, which files it consists of and what it conflicts with.',
    'Источник', 'Source',
    'КАТЕГОРИИ', 'CATEGORIES',
    'КОНФЛИКТЫ', 'CONFLICTS',
    'Категория', 'Category',
    'МЕНЕДЖЕР МОДОВ', 'MOD MANAGER',
    'НАБОРЫ', 'SETS',
    'Нажми, чтобы переименовать', 'Click to rename',
    'ОБЪЕДИНИТЬ В ОДИН МОД', 'MERGE INTO ONE MOD',
    'ОПИСАНИЕ', 'DESCRIPTION',
    'ОТКРЫТЬ', 'OPEN',
    'ОТПУСТИ, ЧТОБЫ УСТАНОВИТЬ', 'DROP TO INSTALL',
    'Открыть страницу мода в браузере', 'Open the mod page in your browser',
    'ПАПКА', 'FOLDER',
    'ПЕРЕКРЫВАЕТ', 'OVERRIDES',
    'ПОКАЗАТЬ', 'SHOW',
    'ПОКАЗАТЬ СОДЕРЖИМОЕ', 'SHOW CONTENTS',
    'Папка игры не выбрана', 'Game folder not set',
    'Папка игры. Нажми, чтобы указать другую.', 'Game folder. Click to choose another one.',
    'Переименует файлы мода (добавит номер приоритета), чтобы игра загружала его после конфликтующих модов.', 'Renames the mod files (adds a priority number) so the game loads it after the conflicting mods.',
    'Подсказка: Ctrl+клик или Shift+клик выбирают несколько модов.', 'Tip: Ctrl+click or Shift+click selects several mods.',
    'Поиск: название, описание, файл (например WeaponPrototypes)', 'Search: name, description, file (e.g. WeaponPrototypes)',
    'Показать файлы мода в проводнике', 'Show the mod files in Explorer',
    'Показывать каждый файл мода отдельной строкой', 'Show every file of the mod as a separate entry',
    'РАЗДЕЛИТЬ НА ЧАСТИ', 'SPLIT INTO PARTS',
    'Работаю…', 'Working…',
    'СВЕДЕНИЯ', 'DETAILS',
    'СДЕЛАТЬ ЭТОТ МОД ГЛАВНЫМ', 'MAKE THIS MOD THE MAIN ONE',
    'Сменить категорию', 'Change category',
    'Сортировка', 'Sorting',
    'Сохранить или включить набор модов', 'Save or enable a set of mods',
    'Страница', 'Page',
    'УБРАТЬ ИЗ СПИСКА', 'REMOVE FROM LIST',
    'УДАЛИТЬ МОД', 'DELETE MOD',
    'Установить мод из архива, файлов .pak или папки. Можно просто перетащить в окно.', 'Install a mod from an archive, .pak files or a folder. You can also just drag it into the window.',
    'ФАЙЛЫ МОДА', 'MOD FILES',
    'Файлы мода уйдут в корзину Windows', 'The mod files will go to the Windows Recycle Bin',
    'ЧТО МЕНЯЕТ В ИГРЕ', 'WHAT IT CHANGES',
    'S.T.A.L.K.E.R. 2 — Менеджер модов', 'S.T.A.L.K.E.R. 2 — Mod Manager',
    '  (папка мода)', '  (mod folder)',
    ' занят другой программой — скорее всего, запущена игра. Закрой её и попробуй ещё раз.', ' is being used by another program — most likely the game is running. Close it and try again.',
    '. Если игра установлена в Program Files — запусти менеджер от имени администратора.', '. If the game is installed in Program Files, run the manager as administrator.',
    '. Подойдут архивы .zip/.7z/.rar, папки или файлы .pak.', '. Archives .zip/.7z/.rar, folders or .pak files are supported.',
    '. Удали лишнюю копию вручную.', '. Delete the extra copy manually.',
    '7-Zip: код ', '7-Zip: code ',
    'WinRAR: код ', 'WinRAR: code ',
    'tar: код ', 'tar: code ',
    'ASI-плагин — подгружается загрузчиком ASI Loader при запуске игры.', 'ASI plugin — loaded by the ASI Loader when the game starts.',
    'UE4SS (загрузчик скриптов)', 'UE4SS (script loader)',
    'UE4SS выключен — скрипт не будет работать, пока не включишь UE4SS.', 'UE4SS is disabled — the script will not work until you enable UE4SS.',
    'Блюпринт-мод (LogicMods) — работает через UE4SS / BPModLoader.', 'Blueprint mod (LogicMods) — works through UE4SS / BPModLoader.',
    'В архиве не найдено файлов мода (.pak / .utoc / .ucas, UE4SS-скриптов или .asi).', 'No mod files found in the archive (.pak / .utoc / .ucas, UE4SS scripts or .asi).',
    'Версию из Xbox / Game Pass нужно запускать через приложение Xbox.', 'The Xbox / Game Pass version has to be launched from the Xbox app.',
    'Внедряемая библиотека: ', 'Injected library: ',
    'Выбери хотя бы два мода.', 'Select at least two mods.',
    'Генерация кадров (FSR3/DLSSG)', 'Frame generation (FSR3/DLSSG)',
    'Для этого мода нужен UE4SS — он не установлен.', 'This mod needs UE4SS — it is not installed.',
    'Для этого мода нужен UE4SS. Скачай UE4SS для STALKER 2 и перетащи его архив сюда же.', 'This mod needs UE4SS. Download UE4SS for STALKER 2 and drop its archive here too.',
    'Есть одновременно включённая и выключенная копия файла — лишнюю лучше удалить.', 'There is both an enabled and a disabled copy of a file — better delete the extra one.',
    'Загрузчик Lua-скриптов. Без него UE4SS-моды не работают.', 'Lua script loader. UE4SS mods do not work without it.',
    'Меняет: ', 'Changes: ',
    'Не найден Stalker2.exe в папке игры.', 'Stalker2.exe was not found in the game folder.',
    'Не найден путь: ', 'Path not found: ',
    'Не получилось распаковать архив. ', 'Could not unpack the archive. ',
    'Не получилось распаковать архив. Для .7z и .rar установи бесплатный 7-Zip (7-zip.org) или WinRAR — менеджер найдёт их сам.', 'Could not unpack the archive. For .7z and .rar install the free 7-Zip (7-zip.org) or WinRAR — the manager finds them by itself.',
    'Не удалось выключить: ', 'Could not disable: ',
    'Не указана папка игры.', 'The game folder is not set.',
    'Не хватает места на диске для ', 'Not enough disk space for ',
    'Неподдерживаемый файл: ', 'Unsupported file: ',
    'Нет прав на изменение файла ', 'No permission to change the file ',
    'Нет файла .pak — игра не загрузит эти .utoc/.ucas.', 'There is no .pak file — the game will not load these .utoc/.ucas.',
    'Пустое имя набора.', 'The set name is empty.',
    'Скрипт UE4SS (Lua).', 'UE4SS script (Lua).',
    'Содержимое зашифровано автором', 'Contents encrypted by the author',
    'Список файлов внутри недоступен', 'The file list inside is unavailable',
    'У мода нет конфликтов — менять порядок не нужно.', 'The mod has no conflicts — no need to change the order.',
    'У этого мода нет .pak файлов.', 'This mod has no .pak files.',
    'Файл ', 'The file ',
    'Файл уже существует: ', 'The file already exists: ',
    'Файлы мода не найдены. Возможно, их удалили или переместили вручную.', 'The mod files were not found. They may have been deleted or moved manually.',
    'Файлы этого мода не найдены на диске.', 'This mod''s files were not found on the disk.',
    'Часть файлов мода не найдена на диске.', 'Some of the mod files are not on the disk.',
    'Этот мод состоит из одной части.', 'This mod consists of one part.',
    'найден в папке игры', 'found in the game folder',
    '{0:0.0} ГБ', '{0:0.0} GB',
    '{0:0.0} МБ', '{0:0.0} MB',
    '{0:0} КБ', '{0:0} KB',
    '{0:0} Б', '{0:0} B',
    'НАБОР', 'SET',
    'не похоже на .pak', 'does not look like a .pak file',
    'список файлов зашифрован', 'the file list is encrypted',
    'повреждённый индекс', 'damaged index',
    'в архиве нет списка имён файлов', 'the archive has no file-name list',
    'не похоже на .utoc', 'does not look like a .utoc file',
    'в контейнере нет списка имён файлов', 'the container has no file-name list',
    'Оружие', 'Weapons',
    'Снаряжение', 'Gear',
    'Предметы и лут', 'Items & loot',
    'Торговля', 'Trading',
    'НПС и мутанты', 'NPCs & mutants',
    'Мир и погода', 'World & weather',
    'Геймплей', 'Gameplay',
    'Графика', 'Graphics',
    'Интерфейс и тексты', 'UI & text',
    'Звук', 'Sound',
    'Анимации', 'Animations',
    'Квесты и диалоги', 'Quests & dialogue',
    'Производительность', 'Performance',
    'Исправления', 'Fixes',
    'Скрипты и утилиты', 'Scripts & tools',
    'Другое', 'Other',
    'Патроны', 'Ammo',
    'Броня', 'Armor',
    'Апгрейды', 'Upgrades',
    'Артефакты', 'Artifacts',
    'Медицина и еда', 'Medicine & food',
    'Лут и тайники', 'Loot & stashes',
    'Износ и ремонт', 'Durability & repair',
    'Фракции и отношения', 'Factions & relations',
    'Поведение ИИ', 'AI behavior',
    'Спавн и A-Life', 'Spawns & A-Life',
    'Мутанты и НПС', 'Mutants & NPCs',
    'Персонажи и игрок', 'Characters & player',
    'Сложность', 'Difficulty',
    'Эффекты и урон', 'Effects & damage',
    'Аномалии и выбросы', 'Anomalies & emissions',
    'Погода', 'Weather',
    'Квесты', 'Quests',
    'Диалоги', 'Dialogue',
    'Общие параметры', 'Core variables',
    'Интерфейс', 'UI',
    'Тексты и перевод', 'Text & translation',
    'Текстуры', 'Textures',
    'Материалы', 'Materials',
    'Модели', 'Models',
    'Визуальные эффекты', 'Visual effects',
    'Освещение и цвет', 'Lighting & color',
    'Мир и локации', 'World & locations',
    'Видео', 'Video',
    'Настройки движка', 'Engine settings',
    'Игровая логика', 'Game logic',
    'Игровые параметры', 'Game parameters',
    'Прочие ассеты', 'Other assets',
    'Прочее', 'Other',
    'Менеджер модов не смог запуститься:', 'The mod manager could not start:',
    'Подробности записаны в файл:', 'Details were written to the file:',
    'Файлы уйдут в корзину Windows — при необходимости их можно восстановить.', 'The files will go to the Windows Recycle Bin — you can restore them if needed.',
    'Без прав администратора менеджер не сможет включать, выключать и устанавливать моды. Перезапустить менеджер с правами администратора?', 'Without administrator rights the manager cannot enable, disable or install mods. Restart the manager as administrator?',
    'В общих файлах работает только один мод — тот, что загружается позже. Можно установить новый мод выключенным и потом решить, какой из них оставить.', 'Only one mod works in the shared files — the one that loads later. You can install the new mod disabled and decide later which one to keep.',
    'Заменить их новыми? Старые файлы сохранятся в резервной копии.', 'Replace them with the new ones? The old files will be kept in a backup.',
    'Названия модов не похожи — возможно, это ДРУГОЙ мод. Если заменить, ', 'The mod names are not alike — this may be a DIFFERENT mod. If you replace them, ',
    '» (например, Mod_P.pak → Mod_2_P.pak), и в общих файлах сработает именно он. Сами файлы не меняются.', '» (for example Mod_P.pak → Mod_2_P.pak), and it will win in the shared files. The file contents are not changed.',
    'В этой папке не нашлась игра.', 'The game was not found in this folder.',
    'Нужна папка, внутри которой есть Stalker2\Content\Paks (обычно там же лежит Stalker2.exe).', 'You need the folder that contains Stalker2\Content\Paks (usually Stalker2.exe is there too).',
    'Игра загружает моды по алфавиту и по номеру в конце имени файла — побеждает тот, что грузится позже.', 'The game loads mods alphabetically and by the number at the end of the file name — the one that loads later wins.',
    'Менеджер переименует файлы «', 'The manager will rename the files of «',
    'Игра лежит в защищённой папке:', 'The game is in a protected folder:',
    'Пока игра работает, Windows обычно не даёт переименовывать её файлы, а включение или выключение мода всё равно сработает только после перезапуска игры.', 'While the game is running, Windows usually does not allow renaming its files, and enabling or disabling a mod only takes effect after the game restarts anyway.',
    'Лучше закрой игру и переключи мод потом.', 'Better close the game and switch the mod afterwards.'
)
for ($i = 0; $i -lt $script:EnPairs.Count; $i += 2) { $script:EN[$script:EnPairs[$i]] = $script:EnPairs[$i + 1] }
$script:PluralEn = @{
    'мод' = @('mod', 'mods')
    'файл' = @('file', 'files')
    'общий файл' = @('shared file', 'shared files')
    'часть' = @('part', 'parts')
}

# ================================================================ ИНТЕРФЕЙС (WPF)

$script:ResXaml = @'
  <SolidColorBrush x:Key="Bg" Color="#0F100D"/>
  <SolidColorBrush x:Key="Top" Color="#12130F"/>
  <SolidColorBrush x:Key="Panel" Color="#141510"/>
  <SolidColorBrush x:Key="Panel2" Color="#1A1B15"/>
  <SolidColorBrush x:Key="Hover" Color="#1D1E17"/>
  <SolidColorBrush x:Key="Sel" Color="#24221A"/>
  <SolidColorBrush x:Key="Field" Color="#10110D"/>
  <SolidColorBrush x:Key="Line" Color="#272821"/>
  <SolidColorBrush x:Key="Line2" Color="#3A3B31"/>
  <SolidColorBrush x:Key="Text" Color="#E4DFD0"/>
  <SolidColorBrush x:Key="Text2" Color="#A39F91"/>
  <SolidColorBrush x:Key="Text3" Color="#6F6C61"/>
  <SolidColorBrush x:Key="Accent" Color="#D9B24C"/>
  <SolidColorBrush x:Key="AccentHi" Color="#EBC965"/>
  <SolidColorBrush x:Key="AccentDim" Color="#7E6A33"/>
  <SolidColorBrush x:Key="AccentBg" Color="#2A2414"/>
  <SolidColorBrush x:Key="Danger" Color="#D46A52"/>
  <SolidColorBrush x:Key="DangerText" Color="#EC9A84"/>
  <SolidColorBrush x:Key="DangerLine" Color="#61322A"/>
  <SolidColorBrush x:Key="DangerBg" Color="#24140F"/>
  <SolidColorBrush x:Key="Ok" Color="#8FAE63"/>

  <Style TargetType="ScrollBar">
    <Setter Property="Background" Value="Transparent"/>
    <Setter Property="Width" Value="10"/>
    <Setter Property="MinWidth" Value="10"/>
    <Setter Property="Template">
      <Setter.Value>
        <ControlTemplate TargetType="ScrollBar">
          <Grid Background="{TemplateBinding Background}">
            <Track x:Name="PART_Track" IsDirectionReversed="True">
              <Track.Thumb>
                <Thumb>
                  <Thumb.Template>
                    <ControlTemplate TargetType="Thumb">
                      <Border x:Name="T" Background="#34352C" Margin="3"/>
                      <ControlTemplate.Triggers>
                        <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="T" Property="Background" Value="#4A4B3F"/></Trigger>
                        <Trigger Property="IsDragging" Value="True"><Setter TargetName="T" Property="Background" Value="#7E6A33"/></Trigger>
                      </ControlTemplate.Triggers>
                    </ControlTemplate>
                  </Thumb.Template>
                </Thumb>
              </Track.Thumb>
            </Track>
          </Grid>
          <ControlTemplate.Triggers>
            <Trigger Property="Orientation" Value="Horizontal">
              <Setter TargetName="PART_Track" Property="IsDirectionReversed" Value="False"/>
            </Trigger>
          </ControlTemplate.Triggers>
        </ControlTemplate>
      </Setter.Value>
    </Setter>
    <Style.Triggers>
      <Trigger Property="Orientation" Value="Horizontal">
        <Setter Property="Width" Value="Auto"/>
        <Setter Property="MinWidth" Value="0"/>
        <Setter Property="Height" Value="10"/>
        <Setter Property="MinHeight" Value="10"/>
      </Trigger>
    </Style.Triggers>
  </Style>

  <Style x:Key="Btn" TargetType="Button">
    <Setter Property="Foreground" Value="{StaticResource Text}"/>
    <Setter Property="Background" Value="Transparent"/>
    <Setter Property="BorderBrush" Value="{StaticResource Line2}"/>
    <Setter Property="BorderThickness" Value="1"/>
    <Setter Property="Padding" Value="14,7"/>
    <Setter Property="FontSize" Value="12"/>
    <Setter Property="Cursor" Value="Hand"/>
    <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
    <Setter Property="HorizontalContentAlignment" Value="Center"/>
    <Setter Property="Template">
      <Setter.Value>
        <ControlTemplate TargetType="Button">
          <Border Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="{TemplateBinding BorderThickness}" Padding="{TemplateBinding Padding}" SnapsToDevicePixels="True">
            <ContentPresenter HorizontalAlignment="{TemplateBinding HorizontalContentAlignment}" VerticalAlignment="Center" RecognizesAccessKey="False"/>
          </Border>
          <ControlTemplate.Triggers>
            <Trigger Property="IsMouseOver" Value="True">
              <Setter Property="BorderBrush" Value="{StaticResource Accent}"/>
              <Setter Property="Foreground" Value="{StaticResource Accent}"/>
            </Trigger>
            <Trigger Property="IsPressed" Value="True">
              <Setter Property="Background" Value="{StaticResource AccentBg}"/>
            </Trigger>
            <Trigger Property="IsEnabled" Value="False">
              <Setter Property="Opacity" Value="0.35"/>
            </Trigger>
          </ControlTemplate.Triggers>
        </ControlTemplate>
      </Setter.Value>
    </Setter>
  </Style>

  <Style x:Key="BtnAccent" TargetType="Button" BasedOn="{StaticResource Btn}">
    <Setter Property="Background" Value="{StaticResource Accent}"/>
    <Setter Property="BorderBrush" Value="{StaticResource Accent}"/>
    <Setter Property="Foreground" Value="#15140F"/>
    <Setter Property="FontWeight" Value="SemiBold"/>
    <Style.Triggers>
      <Trigger Property="IsMouseOver" Value="True">
        <Setter Property="Background" Value="{StaticResource AccentHi}"/>
        <Setter Property="BorderBrush" Value="{StaticResource AccentHi}"/>
        <Setter Property="Foreground" Value="#15140F"/>
      </Trigger>
      <Trigger Property="IsPressed" Value="True">
        <Setter Property="Background" Value="#C29C3E"/>
      </Trigger>
    </Style.Triggers>
  </Style>

  <Style x:Key="BtnGhost" TargetType="Button" BasedOn="{StaticResource Btn}">
    <Setter Property="BorderThickness" Value="0"/>
    <Setter Property="Foreground" Value="{StaticResource Text2}"/>
    <Setter Property="Padding" Value="8,6"/>
  </Style>

  <Style x:Key="BtnDanger" TargetType="Button" BasedOn="{StaticResource Btn}">
    <Setter Property="Foreground" Value="{StaticResource Danger}"/>
    <Setter Property="BorderBrush" Value="{StaticResource DangerLine}"/>
    <Style.Triggers>
      <Trigger Property="IsMouseOver" Value="True">
        <Setter Property="Foreground" Value="{StaticResource DangerText}"/>
        <Setter Property="BorderBrush" Value="{StaticResource Danger}"/>
        <Setter Property="Background" Value="{StaticResource DangerBg}"/>
      </Trigger>
    </Style.Triggers>
  </Style>

  <Style x:Key="BtnMenu" TargetType="Button" BasedOn="{StaticResource Btn}">
    <Setter Property="Template">
      <Setter.Value>
        <ControlTemplate TargetType="Button">
          <Border Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="{TemplateBinding BorderThickness}" Padding="{TemplateBinding Padding}" SnapsToDevicePixels="True">
            <DockPanel>
              <Path DockPanel.Dock="Right" Data="M0,0 L4,4 L8,0" Stroke="{TemplateBinding Foreground}" StrokeThickness="1.4" Width="8" Height="5" Margin="9,1,0,0" VerticalAlignment="Center" Stretch="None"/>
              <ContentPresenter HorizontalAlignment="{TemplateBinding HorizontalContentAlignment}" VerticalAlignment="Center" RecognizesAccessKey="False"/>
            </DockPanel>
          </Border>
          <ControlTemplate.Triggers>
            <Trigger Property="IsMouseOver" Value="True">
              <Setter Property="BorderBrush" Value="{StaticResource Accent}"/>
              <Setter Property="Foreground" Value="{StaticResource Accent}"/>
            </Trigger>
            <Trigger Property="IsPressed" Value="True">
              <Setter Property="Background" Value="{StaticResource AccentBg}"/>
            </Trigger>
            <Trigger Property="IsEnabled" Value="False">
              <Setter Property="Opacity" Value="0.35"/>
            </Trigger>
          </ControlTemplate.Triggers>
        </ControlTemplate>
      </Setter.Value>
    </Setter>
  </Style>

  <Style x:Key="BtnMenuGhost" TargetType="Button" BasedOn="{StaticResource BtnMenu}">
    <Setter Property="BorderThickness" Value="0"/>
    <Setter Property="Foreground" Value="{StaticResource Text2}"/>
    <Setter Property="Padding" Value="8,6"/>
  </Style>

  <Style x:Key="FilterBtn" TargetType="Button">
    <Setter Property="Foreground" Value="{StaticResource Text2}"/>
    <Setter Property="Background" Value="Transparent"/>
    <Setter Property="Cursor" Value="Hand"/>
    <Setter Property="FontSize" Value="13"/>
    <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
    <Setter Property="HorizontalContentAlignment" Value="Stretch"/>
    <Setter Property="Template">
      <Setter.Value>
        <ControlTemplate TargetType="Button">
          <Grid Background="{TemplateBinding Background}">
            <Border x:Name="Bar" Width="2" HorizontalAlignment="Left" Background="{StaticResource Accent}" Visibility="Collapsed"/>
            <ContentPresenter Margin="18,7,14,7" HorizontalAlignment="Stretch" VerticalAlignment="Center" RecognizesAccessKey="False"/>
          </Grid>
          <ControlTemplate.Triggers>
            <Trigger Property="IsMouseOver" Value="True">
              <Setter Property="Foreground" Value="{StaticResource Text}"/>
              <Setter Property="Background" Value="{StaticResource Hover}"/>
            </Trigger>
            <Trigger Property="Tag" Value="active">
              <Setter TargetName="Bar" Property="Visibility" Value="Visible"/>
              <Setter Property="Foreground" Value="{StaticResource Accent}"/>
              <Setter Property="Background" Value="{StaticResource Sel}"/>
            </Trigger>
          </ControlTemplate.Triggers>
        </ControlTemplate>
      </Setter.Value>
    </Setter>
  </Style>

  <Style x:Key="LangBtn" TargetType="Button">
    <Setter Property="Foreground" Value="{StaticResource Text3}"/>
    <Setter Property="Background" Value="Transparent"/>
    <Setter Property="Cursor" Value="Hand"/>
    <Setter Property="FontSize" Value="11.5"/>
    <Setter Property="FontWeight" Value="SemiBold"/>
    <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
    <Setter Property="Template">
      <Setter.Value>
        <ControlTemplate TargetType="Button">
          <Border Background="{TemplateBinding Background}" Padding="10,7" SnapsToDevicePixels="True">
            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center" RecognizesAccessKey="False"/>
          </Border>
          <ControlTemplate.Triggers>
            <Trigger Property="IsMouseOver" Value="True">
              <Setter Property="Foreground" Value="{StaticResource Text}"/>
              <Setter Property="Background" Value="{StaticResource Hover}"/>
            </Trigger>
            <Trigger Property="Tag" Value="active">
              <Setter Property="Foreground" Value="#15140F"/>
              <Setter Property="Background" Value="{StaticResource Accent}"/>
            </Trigger>
          </ControlTemplate.Triggers>
        </ControlTemplate>
      </Setter.Value>
    </Setter>
  </Style>

  <Style TargetType="TextBox">
    <Setter Property="Background" Value="{StaticResource Field}"/>
    <Setter Property="Foreground" Value="{StaticResource Text}"/>
    <Setter Property="BorderBrush" Value="{StaticResource Line2}"/>
    <Setter Property="BorderThickness" Value="1"/>
    <Setter Property="Padding" Value="7,5"/>
    <Setter Property="FontSize" Value="13"/>
    <Setter Property="CaretBrush" Value="{StaticResource Accent}"/>
    <Setter Property="SelectionBrush" Value="{StaticResource Accent}"/>
    <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
    <Setter Property="Template">
      <Setter.Value>
        <ControlTemplate TargetType="TextBox">
          <Border x:Name="Bd" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="{TemplateBinding BorderThickness}" SnapsToDevicePixels="True">
            <ScrollViewer x:Name="PART_ContentHost" Focusable="False" HorizontalScrollBarVisibility="Hidden" VerticalScrollBarVisibility="Hidden"/>
          </Border>
          <ControlTemplate.Triggers>
            <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Bd" Property="BorderBrush" Value="{StaticResource AccentDim}"/></Trigger>
            <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="Bd" Property="BorderBrush" Value="{StaticResource Accent}"/></Trigger>
          </ControlTemplate.Triggers>
        </ControlTemplate>
      </Setter.Value>
    </Setter>
  </Style>

  <Style x:Key="TitleBox" TargetType="TextBox" BasedOn="{StaticResource {x:Type TextBox}}">
    <Setter Property="Background" Value="Transparent"/>
    <Setter Property="BorderBrush" Value="Transparent"/>
    <Setter Property="FontSize" Value="21"/>
    <Setter Property="FontWeight" Value="SemiBold"/>
    <Setter Property="Padding" Value="0,2"/>
    <Setter Property="TextWrapping" Value="Wrap"/>
    <Setter Property="ToolTip" Value="Нажми, чтобы переименовать"/>
  </Style>

  <Style x:Key="SideHeader" TargetType="TextBlock">
    <Setter Property="Foreground" Value="{StaticResource Text3}"/>
    <Setter Property="FontSize" Value="11"/>
    <Setter Property="FontWeight" Value="SemiBold"/>
    <Setter Property="Margin" Value="18,0,0,6"/>
  </Style>

  <Style x:Key="H" TargetType="TextBlock">
    <Setter Property="Foreground" Value="{StaticResource Text3}"/>
    <Setter Property="FontSize" Value="11"/>
    <Setter Property="FontWeight" Value="SemiBold"/>
    <Setter Property="Margin" Value="0,22,0,8"/>
  </Style>

  <Style x:Key="Lbl" TargetType="TextBlock">
    <Setter Property="Foreground" Value="{StaticResource Text3}"/>
    <Setter Property="FontSize" Value="12"/>
    <Setter Property="VerticalAlignment" Value="Center"/>
    <Setter Property="Margin" Value="0,8,0,0"/>
  </Style>

  <Style x:Key="Switch" TargetType="CheckBox">
    <Setter Property="Cursor" Value="Hand"/>
    <Setter Property="Focusable" Value="False"/>
    <Setter Property="Template">
      <Setter.Value>
        <ControlTemplate TargetType="CheckBox">
          <Grid Width="36" Height="18" Background="Transparent">
            <Border x:Name="Trk" Background="#1C1D17" BorderBrush="#4A4B40" BorderThickness="1"/>
            <Border x:Name="Knob" Width="12" Height="12" Background="#6B695E" HorizontalAlignment="Left" Margin="3,0,0,0"/>
          </Grid>
          <ControlTemplate.Triggers>
            <Trigger Property="IsMouseOver" Value="True">
              <Setter TargetName="Trk" Property="BorderBrush" Value="{StaticResource AccentDim}"/>
            </Trigger>
            <Trigger Property="IsChecked" Value="True">
              <Setter TargetName="Trk" Property="Background" Value="#3A3118"/>
              <Setter TargetName="Trk" Property="BorderBrush" Value="{StaticResource Accent}"/>
              <Setter TargetName="Knob" Property="Background" Value="{StaticResource Accent}"/>
              <Setter TargetName="Knob" Property="HorizontalAlignment" Value="Right"/>
              <Setter TargetName="Knob" Property="Margin" Value="0,0,3,0"/>
            </Trigger>
            <Trigger Property="IsEnabled" Value="False">
              <Setter Property="Opacity" Value="0.35"/>
            </Trigger>
          </ControlTemplate.Triggers>
        </ControlTemplate>
      </Setter.Value>
    </Setter>
  </Style>

  <Style x:Key="Check" TargetType="CheckBox">
    <Setter Property="Foreground" Value="{StaticResource Text}"/>
    <Setter Property="Cursor" Value="Hand"/>
    <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
    <Setter Property="Template">
      <Setter.Value>
        <ControlTemplate TargetType="CheckBox">
          <Grid Background="Transparent">
            <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
            <Border x:Name="Box" Width="16" Height="16" BorderBrush="{StaticResource Line2}" BorderThickness="1" Background="{StaticResource Field}" VerticalAlignment="Top" Margin="0,2,10,0">
              <Rectangle x:Name="Mark" Width="8" Height="8" Fill="{StaticResource Accent}" Visibility="Collapsed"/>
            </Border>
            <ContentPresenter Grid.Column="1" VerticalAlignment="Top" RecognizesAccessKey="False"/>
          </Grid>
          <ControlTemplate.Triggers>
            <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Box" Property="BorderBrush" Value="{StaticResource Accent}"/></Trigger>
            <Trigger Property="IsChecked" Value="True"><Setter TargetName="Mark" Property="Visibility" Value="Visible"/><Setter TargetName="Box" Property="BorderBrush" Value="{StaticResource Accent}"/></Trigger>
          </ControlTemplate.Triggers>
        </ControlTemplate>
      </Setter.Value>
    </Setter>
  </Style>

  <Style x:Key="ModItem" TargetType="ListBoxItem">
    <Setter Property="Padding" Value="0"/>
    <Setter Property="Margin" Value="0,0,0,1"/>
    <Setter Property="HorizontalContentAlignment" Value="Stretch"/>
    <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
    <Setter Property="Foreground" Value="{StaticResource Text}"/>
    <Setter Property="Template">
      <Setter.Value>
        <ControlTemplate TargetType="ListBoxItem">
          <Grid>
            <Border x:Name="Bd" Background="{StaticResource Panel2}"/>
            <Border x:Name="Bar" Width="3" HorizontalAlignment="Left" Background="{StaticResource Accent}" Visibility="Collapsed"/>
            <ContentPresenter/>
          </Grid>
          <ControlTemplate.Triggers>
            <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Bd" Property="Background" Value="{StaticResource Hover}"/></Trigger>
            <Trigger Property="IsSelected" Value="True">
              <Setter TargetName="Bd" Property="Background" Value="{StaticResource Sel}"/>
              <Setter TargetName="Bar" Property="Visibility" Value="Visible"/>
            </Trigger>
          </ControlTemplate.Triggers>
        </ControlTemplate>
      </Setter.Value>
    </Setter>
  </Style>

  <Style x:Key="PlainItem" TargetType="ListBoxItem">
    <Setter Property="Foreground" Value="{StaticResource Text2}"/>
    <Setter Property="FontSize" Value="11.5"/>
    <Setter Property="FocusVisualStyle" Value="{x:Null}"/>
    <Setter Property="Template">
      <Setter.Value>
        <ControlTemplate TargetType="ListBoxItem">
          <Border x:Name="Bd" Background="Transparent" Padding="8,3">
            <ContentPresenter/>
          </Border>
          <ControlTemplate.Triggers>
            <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Bd" Property="Background" Value="{StaticResource Hover}"/></Trigger>
            <Trigger Property="IsSelected" Value="True"><Setter TargetName="Bd" Property="Background" Value="{StaticResource Sel}"/></Trigger>
          </ControlTemplate.Triggers>
        </ControlTemplate>
      </Setter.Value>
    </Setter>
  </Style>

  <Style x:Key="CtxMenu" TargetType="ContextMenu">
    <Setter Property="Foreground" Value="{StaticResource Text}"/>
    <Setter Property="FontFamily" Value="Bahnschrift, Segoe UI"/>
    <Setter Property="FontSize" Value="13"/>
    <Setter Property="OverridesDefaultStyle" Value="True"/>
    <Setter Property="Template">
      <Setter.Value>
        <ControlTemplate TargetType="ContextMenu">
          <Border Background="#191A14" BorderBrush="{StaticResource Line2}" BorderThickness="1" Padding="0,5" MinWidth="230">
            <StackPanel IsItemsHost="True"/>
          </Border>
        </ControlTemplate>
      </Setter.Value>
    </Setter>
  </Style>

  <Style x:Key="CtxItem" TargetType="MenuItem">
    <Setter Property="Foreground" Value="{StaticResource Text}"/>
    <Setter Property="Cursor" Value="Hand"/>
    <Setter Property="OverridesDefaultStyle" Value="True"/>
    <Setter Property="Template">
      <Setter.Value>
        <ControlTemplate TargetType="MenuItem">
          <Border x:Name="Bd" Background="Transparent" Padding="16,7,22,7">
            <ContentPresenter ContentSource="Header" RecognizesAccessKey="False"/>
          </Border>
          <ControlTemplate.Triggers>
            <Trigger Property="IsHighlighted" Value="True">
              <Setter TargetName="Bd" Property="Background" Value="{StaticResource AccentBg}"/>
              <Setter Property="Foreground" Value="{StaticResource Accent}"/>
            </Trigger>
            <Trigger Property="IsEnabled" Value="False"><Setter Property="Foreground" Value="{StaticResource Text3}"/></Trigger>
          </ControlTemplate.Triggers>
        </ControlTemplate>
      </Setter.Value>
    </Setter>
  </Style>

  <Style x:Key="CtxSep" TargetType="Separator">
    <Setter Property="OverridesDefaultStyle" Value="True"/>
    <Setter Property="Template">
      <Setter.Value>
        <ControlTemplate TargetType="Separator">
          <Border Height="1" Background="{StaticResource Line2}" Margin="0,5"/>
        </ControlTemplate>
      </Setter.Value>
    </Setter>
  </Style>

  <Style TargetType="ToolTip">
    <Setter Property="Background" Value="#1D1E18"/>
    <Setter Property="Foreground" Value="{StaticResource Text}"/>
    <Setter Property="BorderBrush" Value="{StaticResource Line2}"/>
    <Setter Property="FontSize" Value="12"/>
    <Setter Property="Template">
      <Setter.Value>
        <ControlTemplate TargetType="ToolTip">
          <Border Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="1" Padding="9,6" MaxWidth="460">
            <ContentPresenter>
              <ContentPresenter.Resources>
                <Style TargetType="TextBlock"><Setter Property="TextWrapping" Value="Wrap"/></Style>
              </ContentPresenter.Resources>
            </ContentPresenter>
          </Border>
        </ControlTemplate>
      </Setter.Value>
    </Setter>
  </Style>

  <DataTemplate x:Key="ModTemplate">
    <Grid Margin="16,10,14,10" Background="Transparent">
      <Grid.ColumnDefinitions>
        <ColumnDefinition Width="Auto"/>
        <ColumnDefinition Width="*"/>
        <ColumnDefinition Width="Auto"/>
      </Grid.ColumnDefinitions>
      <CheckBox Style="{StaticResource Switch}" IsChecked="{Binding IsOn, Mode=OneWay}" Tag="{Binding Id}" VerticalAlignment="Center" Margin="0,0,16,0" ToolTip="Включить / выключить (пробел)"/>
      <StackPanel Grid.Column="1" VerticalAlignment="Center">
        <TextBlock x:Name="N" Text="{Binding Name}" FontSize="14.5" Foreground="{StaticResource Text}" TextTrimming="CharacterEllipsis"/>
        <TextBlock x:Name="S" Text="{Binding Subtitle}" FontSize="12" Foreground="{StaticResource Text3}" TextTrimming="CharacterEllipsis" Margin="0,3,0,0"/>
      </StackPanel>
      <StackPanel Grid.Column="2" Orientation="Horizontal" VerticalAlignment="Center" Margin="12,0,0,0">
        <Border x:Name="Warn" BorderBrush="{StaticResource AccentDim}" BorderThickness="1" Padding="6,1" Margin="0,0,6,0" Visibility="Collapsed" ToolTip="{Binding WarnTip}">
          <TextBlock Text="{Binding WarnText}" Foreground="{StaticResource Accent}" FontSize="10.5"/>
        </Border>
        <Border x:Name="Conf" Background="{StaticResource DangerBg}" BorderBrush="{StaticResource DangerLine}" BorderThickness="1" Padding="6,1" Margin="0,0,6,0" Visibility="Collapsed" ToolTip="{Binding ConflictTip}">
          <TextBlock Text="{Binding ConflictText}" Foreground="{StaticResource DangerText}" FontSize="10.5"/>
        </Border>
        <Border x:Name="Over" BorderBrush="{StaticResource Line2}" BorderThickness="1" Padding="6,1" Margin="0,0,6,0" Visibility="Collapsed" ToolTip="{Binding ConflictTip}">
          <TextBlock Text="ПЕРЕКРЫВАЕТ" Foreground="{StaticResource Text2}" FontSize="10.5"/>
        </Border>
        <TextBlock Text="{Binding Meta}" Foreground="{StaticResource Text3}" FontSize="11.5" Margin="4,0,10,0" VerticalAlignment="Center"/>
        <Border BorderBrush="{StaticResource Line2}" BorderThickness="1" Padding="5,1" MinWidth="46">
          <TextBlock Text="{Binding Kind}" Foreground="{StaticResource Text2}" FontSize="10.5" HorizontalAlignment="Center"/>
        </Border>
      </StackPanel>
    </Grid>
    <DataTemplate.Triggers>
      <DataTrigger Binding="{Binding IsOn}" Value="False">
        <Setter TargetName="N" Property="Foreground" Value="{StaticResource Text2}"/>
      </DataTrigger>
      <DataTrigger Binding="{Binding HasConflict}" Value="True">
        <Setter TargetName="Conf" Property="Visibility" Value="Visible"/>
      </DataTrigger>
      <DataTrigger Binding="{Binding Overrides}" Value="True">
        <Setter TargetName="Over" Property="Visibility" Value="Visible"/>
      </DataTrigger>
      <DataTrigger Binding="{Binding HasWarn}" Value="True">
        <Setter TargetName="Warn" Property="Visibility" Value="Visible"/>
      </DataTrigger>
    </DataTemplate.Triggers>
  </DataTemplate>

  <DataTemplate x:Key="ChipTemplate">
    <Border BorderBrush="{StaticResource Line2}" BorderThickness="1" Background="{StaticResource Panel2}" Padding="8,3" Margin="0,0,6,6">
      <StackPanel Orientation="Horizontal">
        <TextBlock Text="{Binding Name}" Foreground="{StaticResource Text}" FontSize="12"/>
        <TextBlock Text="{Binding CountText}" Foreground="{StaticResource Text3}" FontSize="12" Margin="6,0,0,0"/>
      </StackPanel>
    </Border>
  </DataTemplate>

  <DataTemplate x:Key="ConflictTemplate">
    <Border x:Name="Bd" Background="{StaticResource Panel2}" BorderBrush="{StaticResource Line2}" BorderThickness="1" Padding="11,9" Margin="0,0,0,8">
      <StackPanel>
        <TextBlock Text="{Binding Title}" Foreground="{StaticResource Text}" TextWrapping="Wrap"/>
        <TextBlock x:Name="V" Text="{Binding Verdict}" Foreground="{StaticResource Text2}" FontSize="12" Margin="0,4,0,0" TextWrapping="Wrap"/>
        <TextBlock Text="{Binding FilesText}" Foreground="{StaticResource Text3}" FontSize="11.5" Margin="0,5,0,0" TextWrapping="Wrap"/>
      </StackPanel>
    </Border>
    <DataTemplate.Triggers>
      <DataTrigger Binding="{Binding Bad}" Value="True">
        <Setter TargetName="Bd" Property="BorderBrush" Value="{StaticResource DangerLine}"/>
        <Setter TargetName="V" Property="Foreground" Value="{StaticResource DangerText}"/>
      </DataTrigger>
      <DataTrigger Binding="{Binding Active}" Value="False">
        <Setter TargetName="Bd" Property="Opacity" Value="0.55"/>
      </DataTrigger>
    </DataTemplate.Triggers>
  </DataTemplate>

  <DataTemplate x:Key="FileTemplate">
    <Grid Margin="0,0,0,6" ToolTip="{Binding Full}" Background="Transparent">
      <Grid.ColumnDefinitions>
        <ColumnDefinition Width="Auto"/>
        <ColumnDefinition Width="*"/>
        <ColumnDefinition Width="Auto"/>
      </Grid.ColumnDefinitions>
      <Rectangle x:Name="Dot" Width="6" Height="6" Fill="{StaticResource Accent}" Margin="0,0,10,0" VerticalAlignment="Center"/>
      <TextBlock Grid.Column="1" Text="{Binding Name}" Foreground="{StaticResource Text}" FontSize="12.5" TextTrimming="CharacterEllipsis"/>
      <TextBlock Grid.Column="2" Text="{Binding Info}" Foreground="{StaticResource Text3}" FontSize="11.5" Margin="10,0,0,0"/>
    </Grid>
    <DataTemplate.Triggers>
      <DataTrigger Binding="{Binding On}" Value="False">
        <Setter TargetName="Dot" Property="Fill" Value="#55534A"/>
      </DataTrigger>
    </DataTemplate.Triggers>
  </DataTemplate>
'@

$script:MainXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="S.T.A.L.K.E.R. 2 — Менеджер модов" Width="1300" Height="820" MinWidth="1020" MinHeight="620"
        WindowStartupLocation="CenterScreen" Background="#0F100D" Foreground="#E4DFD0"
        FontFamily="Bahnschrift, Segoe UI" FontSize="13" UseLayoutRounding="True" SnapsToDevicePixels="True"
        TextOptions.TextFormattingMode="Display" AllowDrop="True">
  <Window.Resources>
__RES__
  </Window.Resources>
  <Grid x:Name="Root" Background="#0F100D">
    <Grid.RowDefinitions>
      <RowDefinition Height="66"/>
      <RowDefinition Height="*"/>
      <RowDefinition Height="30"/>
    </Grid.RowDefinitions>

    <Border Grid.Row="0" Background="{StaticResource Top}" BorderBrush="{StaticResource Line}" BorderThickness="0,0,0,1">
      <Grid Margin="20,0,16,0">
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="Auto"/>
          <ColumnDefinition Width="*"/>
          <ColumnDefinition Width="Auto"/>
        </Grid.ColumnDefinitions>
        <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
          <Viewbox Width="28" Height="28" Margin="0,0,13,0" VerticalAlignment="Center">
            <Canvas Width="24" Height="24">
              <Path Fill="{StaticResource Accent}" Data="M10.30,9.06 L6.70,2.82 A10.6,10.6 0 0 1 17.30,2.82 L13.70,9.06 A3.4,3.4 0 0 0 10.30,9.06 Z M15.40,12.00 L22.60,12.00 A10.6,10.6 0 0 1 17.30,21.18 L13.70,14.94 A3.4,3.4 0 0 0 15.40,12.00 Z M10.30,14.94 L6.70,21.18 A10.6,10.6 0 0 1 1.40,12.00 L8.60,12.00 A3.4,3.4 0 0 0 10.30,14.94 Z M14.10,12.00 A2.1,2.1 0 1 1 9.90,12.00 A2.1,2.1 0 1 1 14.10,12.00 Z"/>
            </Canvas>
          </Viewbox>
          <StackPanel VerticalAlignment="Center">
            <TextBlock Text="S.T.A.L.K.E.R. 2" FontSize="19" FontWeight="Bold" Foreground="{StaticResource Text}"/>
            <TextBlock Text="МЕНЕДЖЕР МОДОВ" FontSize="10.5" Foreground="{StaticResource Text3}" Margin="1,0,0,0"/>
          </StackPanel>
        </StackPanel>

        <Button x:Name="BtnGamePath" Grid.Column="1" Style="{StaticResource BtnGhost}" HorizontalAlignment="Left" VerticalAlignment="Center" Margin="34,0,12,0" ToolTip="Папка игры. Нажми, чтобы указать другую.">
          <StackPanel Orientation="Horizontal">
            <Rectangle x:Name="GameDot" Width="7" Height="7" Fill="{StaticResource Ok}" Margin="0,0,9,0" VerticalAlignment="Center"/>
            <TextBlock x:Name="TxtGamePath" Text="Папка игры не выбрана" TextTrimming="CharacterEllipsis" MaxWidth="520" Foreground="{StaticResource Text2}"/>
          </StackPanel>
        </Button>

        <StackPanel Grid.Column="2" Orientation="Horizontal" VerticalAlignment="Center">
          <Border BorderBrush="{StaticResource Line2}" BorderThickness="1" Margin="0,0,14,0" VerticalAlignment="Center" ToolTip="Язык интерфейса / Interface language">
            <StackPanel Orientation="Horizontal">
              <Button x:Name="BtnLangRu" Style="{StaticResource LangBtn}" Content="RU"/>
              <Button x:Name="BtnLangEn" Style="{StaticResource LangBtn}" Content="EN"/>
            </StackPanel>
          </Border>
          <Button x:Name="BtnAdd" Style="{StaticResource BtnMenu}" Content="+   ДОБАВИТЬ МОД" Margin="0,0,8,0" ToolTip="Установить мод из архива, файлов .pak или папки. Можно просто перетащить в окно."/>
          <Button x:Name="BtnMore" Style="{StaticResource BtnMenu}" Content="ЕЩЁ" Margin="0,0,8,0"/>
          <Button x:Name="BtnPlay" Style="{StaticResource BtnAccent}" Content="ИГРАТЬ" Padding="26,8" ToolTip="Запустить игру"/>
        </StackPanel>
      </Grid>
    </Border>

    <Grid Grid.Row="1">
      <Grid.ColumnDefinitions>
        <ColumnDefinition Width="214"/>
        <ColumnDefinition Width="*"/>
        <ColumnDefinition Width="392"/>
      </Grid.ColumnDefinitions>

      <Border Grid.Column="0" Background="{StaticResource Panel}" BorderBrush="{StaticResource Line}" BorderThickness="0,0,1,0">
        <DockPanel>
          <Border DockPanel.Dock="Bottom" BorderBrush="{StaticResource Line}" BorderThickness="0,1,0,0" Padding="18,12,14,14">
            <TextBlock x:Name="TxtStats" Foreground="{StaticResource Text3}" FontSize="11.5" TextWrapping="Wrap" LineHeight="18"/>
          </Border>
          <ScrollViewer VerticalScrollBarVisibility="Auto">
            <StackPanel Margin="0,16,0,10">
              <TextBlock Text="ПОКАЗАТЬ" Style="{StaticResource SideHeader}"/>
              <StackPanel x:Name="PnlFilters"/>
              <TextBlock x:Name="TxtCatsHeader" Text="КАТЕГОРИИ" Style="{StaticResource SideHeader}" Margin="18,20,0,6"/>
              <StackPanel x:Name="PnlCats"/>
            </StackPanel>
          </ScrollViewer>
        </DockPanel>
      </Border>

      <Grid Grid.Column="1">
        <Grid.RowDefinitions>
          <RowDefinition Height="Auto"/>
          <RowDefinition Height="*"/>
        </Grid.RowDefinitions>
        <Grid Margin="16,14,16,12">
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width="*"/>
            <ColumnDefinition Width="Auto"/>
            <ColumnDefinition Width="Auto"/>
          </Grid.ColumnDefinitions>
          <Grid>
            <TextBox x:Name="TxtSearch" Padding="30,7,8,7" VerticalContentAlignment="Center"/>
            <Viewbox Width="13" Height="13" HorizontalAlignment="Left" Margin="10,0,0,0" IsHitTestVisible="False">
              <Canvas Width="16" Height="16">
                <Path Stroke="#6F6C61" StrokeThickness="1.8" Data="M6.5,1.5 A5,5 0 1 1 6.49,1.5 Z M10.2,10.2 L14.5,14.5"/>
              </Canvas>
            </Viewbox>
            <TextBlock x:Name="TxtSearchHint" Text="Поиск: название, описание, файл (например WeaponPrototypes)" IsHitTestVisible="False" Foreground="{StaticResource Text3}" Margin="31,0,8,0" VerticalAlignment="Center" TextTrimming="CharacterEllipsis"/>
          </Grid>
          <Button x:Name="BtnSort" Grid.Column="1" Style="{StaticResource BtnMenuGhost}" Margin="10,0,0,0" Content="По имени" ToolTip="Сортировка"/>
          <Button x:Name="BtnProfiles" Grid.Column="2" Style="{StaticResource BtnMenu}" Margin="6,0,0,0" Content="НАБОРЫ" ToolTip="Сохранить или включить набор модов"/>
        </Grid>
        <Border x:Name="WorkBar" Grid.Row="1" Height="2" VerticalAlignment="Top" Margin="16,-7,16,0" Background="{StaticResource Accent}" Visibility="Collapsed" Panel.ZIndex="5"/>
        <ListBox x:Name="LstMods" Grid.Row="1" Margin="16,0,16,14" Background="Transparent" BorderThickness="0" Foreground="{StaticResource Text}"
                 ItemContainerStyle="{StaticResource ModItem}" ItemTemplate="{StaticResource ModTemplate}" SelectionMode="Extended"
                 ScrollViewer.HorizontalScrollBarVisibility="Disabled" VirtualizingPanel.IsVirtualizing="True" FocusVisualStyle="{x:Null}"/>
        <StackPanel x:Name="PnlEmpty" Grid.Row="1" VerticalAlignment="Center" HorizontalAlignment="Center" Visibility="Collapsed" MaxWidth="440" Margin="20,0,20,60">
          <TextBlock x:Name="TxtEmptyTitle" Text="Модов пока нет" FontSize="19" HorizontalAlignment="Center" Foreground="{StaticResource Text}"/>
          <TextBlock x:Name="TxtEmptyText" TextWrapping="Wrap" TextAlignment="Center" Foreground="{StaticResource Text3}" Margin="0,10,0,18" LineHeight="20"/>
          <Button x:Name="BtnEmptyAction" Style="{StaticResource Btn}" HorizontalAlignment="Center" Content="ДОБАВИТЬ МОД"/>
        </StackPanel>
      </Grid>

      <Border Grid.Column="2" Background="{StaticResource Panel}" BorderBrush="{StaticResource Line}" BorderThickness="1,0,0,0">
        <Grid>
          <ScrollViewer x:Name="ScrDetails" VerticalScrollBarVisibility="Auto">
            <StackPanel x:Name="PnlDetails" Margin="24,20,22,26">
              <TextBox x:Name="DName" Style="{StaticResource TitleBox}"/>
              <TextBlock x:Name="DMeta" Foreground="{StaticResource Text3}" FontSize="12" Margin="0,3,0,0" TextWrapping="Wrap"/>

              <Border Background="{StaticResource Panel2}" BorderBrush="{StaticResource Line}" BorderThickness="1" Padding="14,12" Margin="0,16,0,0">
                <Grid>
                  <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="Auto"/>
                    <ColumnDefinition Width="*"/>
                    <ColumnDefinition Width="Auto"/>
                  </Grid.ColumnDefinitions>
                  <CheckBox x:Name="DSwitch" Style="{StaticResource Switch}" VerticalAlignment="Center"/>
                  <StackPanel Grid.Column="1" Margin="14,0,8,0" VerticalAlignment="Center">
                    <TextBlock x:Name="DStateTitle" Text="Включён" FontSize="14" Foreground="{StaticResource Text}"/>
                    <TextBlock x:Name="DStateText" Text="" FontSize="11.5" Foreground="{StaticResource Text3}" TextWrapping="Wrap" Margin="0,2,0,0"/>
                  </StackPanel>
                  <Button x:Name="DFolder" Grid.Column="2" Style="{StaticResource Btn}" Content="ПАПКА" Padding="10,6" VerticalAlignment="Center" ToolTip="Показать файлы мода в проводнике"/>
                </Grid>
              </Border>

              <Border x:Name="DWarnBox" Background="{StaticResource DangerBg}" BorderBrush="{StaticResource DangerLine}" BorderThickness="1" Padding="12,9" Margin="0,10,0,0" Visibility="Collapsed">
                <TextBlock x:Name="DWarn" Foreground="{StaticResource DangerText}" TextWrapping="Wrap" FontSize="12"/>
              </Border>

              <TextBlock Style="{StaticResource H}" Text="ОПИСАНИЕ"/>
              <Grid>
                <TextBox x:Name="DDesc" TextWrapping="Wrap" AcceptsReturn="True" MinHeight="64" MaxHeight="240" VerticalScrollBarVisibility="Auto" FontSize="12.5"/>
                <TextBlock x:Name="DDescHint" IsHitTestVisible="False" Foreground="{StaticResource Text3}" Margin="9,6,9,0" TextWrapping="Wrap" FontSize="12.5"/>
              </Grid>

              <TextBlock Style="{StaticResource H}" Text="ЧТО МЕНЯЕТ В ИГРЕ"/>
              <ItemsControl x:Name="DAreas" ItemTemplate="{StaticResource ChipTemplate}">
                <ItemsControl.ItemsPanel>
                  <ItemsPanelTemplate><WrapPanel/></ItemsPanelTemplate>
                </ItemsControl.ItemsPanel>
              </ItemsControl>
              <TextBlock x:Name="DAreasNote" Foreground="{StaticResource Text3}" FontSize="12" TextWrapping="Wrap" LineHeight="18"/>

              <StackPanel x:Name="DConfBlock">
                <TextBlock x:Name="DConfHeader" Style="{StaticResource H}" Text="КОНФЛИКТЫ"/>
                <ItemsControl x:Name="DConflicts" ItemTemplate="{StaticResource ConflictTemplate}"/>
                <Button x:Name="DMakeMain" Style="{StaticResource Btn}" Content="СДЕЛАТЬ ЭТОТ МОД ГЛАВНЫМ" HorizontalAlignment="Left" Margin="0,2,0,0"
                        ToolTip="Переименует файлы мода (добавит номер приоритета), чтобы игра загружала его после конфликтующих модов."/>
              </StackPanel>

              <TextBlock Style="{StaticResource H}" Text="ФАЙЛЫ МОДА"/>
              <ItemsControl x:Name="DFiles" ItemTemplate="{StaticResource FileTemplate}"/>
              <Button x:Name="DContentToggle" Style="{StaticResource BtnGhost}" Content="ПОКАЗАТЬ СОДЕРЖИМОЕ" HorizontalAlignment="Left" Margin="-8,4,0,0"/>
              <ListBox x:Name="DContent" Visibility="Collapsed" MaxHeight="280" Margin="0,4,0,0" Background="{StaticResource Field}" BorderBrush="{StaticResource Line}" BorderThickness="1"
                       ItemContainerStyle="{StaticResource PlainItem}" ScrollViewer.HorizontalScrollBarVisibility="Disabled" VirtualizingPanel.IsVirtualizing="True"/>

              <TextBlock Style="{StaticResource H}" Text="СВЕДЕНИЯ"/>
              <Grid>
                <Grid.ColumnDefinitions>
                  <ColumnDefinition Width="96"/>
                  <ColumnDefinition Width="*"/>
                </Grid.ColumnDefinitions>
                <Grid.RowDefinitions>
                  <RowDefinition Height="Auto"/>
                  <RowDefinition Height="Auto"/>
                  <RowDefinition Height="Auto"/>
                  <RowDefinition Height="Auto"/>
                </Grid.RowDefinitions>
                <TextBlock Grid.Row="0" Text="Категория" Style="{StaticResource Lbl}" Margin="0,0,0,0"/>
                <Button x:Name="DCategory" Grid.Row="0" Grid.Column="1" Style="{StaticResource BtnMenu}" HorizontalContentAlignment="Left" Padding="8,6,10,6" Content="—" ToolTip="Сменить категорию"/>
                <TextBlock Grid.Row="1" Text="Версия" Style="{StaticResource Lbl}"/>
                <TextBox x:Name="DVersion" Grid.Row="1" Grid.Column="1" Margin="0,8,0,0"/>
                <TextBlock Grid.Row="2" Text="Страница" Style="{StaticResource Lbl}"/>
                <Grid Grid.Row="2" Grid.Column="1" Margin="0,8,0,0">
                  <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="*"/>
                    <ColumnDefinition Width="Auto"/>
                  </Grid.ColumnDefinitions>
                  <TextBox x:Name="DUrl"/>
                  <Button x:Name="DOpenUrl" Grid.Column="1" Style="{StaticResource Btn}" Content="ОТКРЫТЬ" Padding="10,4" Margin="6,0,0,0" ToolTip="Открыть страницу мода в браузере"/>
                </Grid>
                <TextBlock Grid.Row="3" Text="Источник" Style="{StaticResource Lbl}" VerticalAlignment="Top"/>
                <TextBlock x:Name="DSource" Grid.Row="3" Grid.Column="1" Foreground="{StaticResource Text2}" FontSize="12" TextWrapping="Wrap" Margin="0,9,0,0"/>
              </Grid>

              <TextBlock Style="{StaticResource H}" Text="ЗАМЕТКИ"/>
              <TextBox x:Name="DNotes" TextWrapping="Wrap" AcceptsReturn="True" MinHeight="56" MaxHeight="180" VerticalScrollBarVisibility="Auto" FontSize="12.5"/>

              <WrapPanel Margin="0,24,0,0">
                <Button x:Name="DDelete" Style="{StaticResource BtnDanger}" Content="УДАЛИТЬ МОД" Margin="0,0,8,8" ToolTip="Файлы мода уйдут в корзину Windows"/>
                <Button x:Name="DRemoveEntry" Style="{StaticResource Btn}" Content="УБРАТЬ ИЗ СПИСКА" Margin="0,0,8,8"/>
                <Button x:Name="DSplit" Style="{StaticResource BtnGhost}" Content="РАЗДЕЛИТЬ НА ЧАСТИ" Margin="0,0,8,8" ToolTip="Показывать каждый файл мода отдельной строкой"/>
              </WrapPanel>
            </StackPanel>
          </ScrollViewer>

          <StackPanel x:Name="PnlMulti" Margin="24,22,22,20" Visibility="Collapsed">
            <TextBlock x:Name="TxtMultiTitle" FontSize="21" FontWeight="SemiBold" Foreground="{StaticResource Text}"/>
            <TextBlock Text="Действия сразу для всех выбранных модов." Foreground="{StaticResource Text3}" Margin="0,4,0,18" TextWrapping="Wrap"/>
            <Button x:Name="MOn" Style="{StaticResource BtnAccent}" Content="ВКЛЮЧИТЬ ВЫБРАННЫЕ" Margin="0,0,0,8"/>
            <Button x:Name="MOff" Style="{StaticResource Btn}" Content="ВЫКЛЮЧИТЬ ВЫБРАННЫЕ" Margin="0,0,0,8"/>
            <Button x:Name="MMerge" Style="{StaticResource Btn}" Content="ОБЪЕДИНИТЬ В ОДИН МОД" Margin="0,0,0,8"
                    ToolTip="Если мод состоит из нескольких .pak — объедини их, чтобы включать и выключать одной кнопкой."/>
            <TextBlock Text="Подсказка: Ctrl+клик или Shift+клик выбирают несколько модов." Foreground="{StaticResource Text3}" FontSize="12" Margin="0,14,0,0" TextWrapping="Wrap"/>
          </StackPanel>

          <StackPanel x:Name="PnlNoSel" VerticalAlignment="Center" HorizontalAlignment="Center" Margin="30,0,30,80" Visibility="Collapsed">
            <TextBlock Text="Выбери мод в списке" FontSize="16" Foreground="{StaticResource Text2}" HorizontalAlignment="Center"/>
            <TextBlock Text="Здесь будет видно, что он меняет, из каких файлов состоит и с чем конфликтует." Foreground="{StaticResource Text3}" TextWrapping="Wrap" TextAlignment="Center" Margin="0,8,0,0" LineHeight="19"/>
          </StackPanel>
        </Grid>
      </Border>
    </Grid>

    <Border Grid.Row="2" Background="{StaticResource Top}" BorderBrush="{StaticResource Line}" BorderThickness="0,1,0,0">
      <DockPanel Margin="18,0,16,0">
        <TextBlock x:Name="TxtVersion" DockPanel.Dock="Right" Foreground="{StaticResource Text3}" VerticalAlignment="Center" FontSize="11"/>
        <TextBlock x:Name="TxtStatus" Foreground="{StaticResource Text2}" VerticalAlignment="Center" FontSize="11.5" TextTrimming="CharacterEllipsis"/>
      </DockPanel>
    </Border>

    <Border x:Name="Toast" Grid.Row="1" VerticalAlignment="Bottom" HorizontalAlignment="Center" Margin="0,0,0,26" Background="#23241C" BorderBrush="{StaticResource AccentDim}" BorderThickness="1" Padding="18,10" Visibility="Collapsed" IsHitTestVisible="False">
      <TextBlock x:Name="TxtToast" Foreground="{StaticResource Text}" FontSize="13" TextWrapping="Wrap" MaxWidth="560"/>
    </Border>

    <Grid x:Name="DropOverlay" Grid.RowSpan="3" Background="#D90F100D" Visibility="Collapsed" IsHitTestVisible="False">
      <Rectangle Margin="36" Stroke="#D9B24C" StrokeThickness="2" StrokeDashArray="5 4"/>
      <StackPanel VerticalAlignment="Center" HorizontalAlignment="Center">
        <TextBlock Text="ОТПУСТИ, ЧТОБЫ УСТАНОВИТЬ" FontSize="24" Foreground="{StaticResource Accent}" HorizontalAlignment="Center"/>
        <TextBlock Text="Архивы .zip / .7z / .rar, папки или файлы .pak" Foreground="{StaticResource Text2}" HorizontalAlignment="Center" Margin="0,10,0,0"/>
      </StackPanel>
    </Grid>

    <Grid x:Name="BusyOverlay" Grid.RowSpan="3" Background="#B80F100D" Visibility="Collapsed">
      <Border Background="#191A14" BorderBrush="{StaticResource Line2}" BorderThickness="1" Padding="30,20" HorizontalAlignment="Center" VerticalAlignment="Center" MinWidth="320">
        <StackPanel>
          <TextBlock x:Name="TxtBusy" Text="Работаю…" FontSize="15" Foreground="{StaticResource Text}" TextWrapping="Wrap" MaxWidth="460"/>
          <Border Height="2" Background="{StaticResource Accent}" Margin="0,14,0,0" HorizontalAlignment="Left" Width="60"/>
        </StackPanel>
      </Border>
    </Grid>
  </Grid>
</Window>
'@

$script:DialogXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="S.T.A.L.K.E.R. 2 — Менеджер модов" Width="500" SizeToContent="Height" WindowStyle="None" ResizeMode="NoResize"
        WindowStartupLocation="CenterOwner" ShowInTaskbar="False" Background="#16170F" Foreground="#E4DFD0"
        FontFamily="Bahnschrift, Segoe UI" FontSize="13" UseLayoutRounding="True" SnapsToDevicePixels="True" TextOptions.TextFormattingMode="Display">
  <Window.Resources>
__RES__
  </Window.Resources>
  <Border BorderBrush="#4A4B40" BorderThickness="1" Background="#16170F">
    <Grid>
      <Border Height="2" VerticalAlignment="Top" Background="{StaticResource Accent}" x:Name="TopLine"/>
      <StackPanel Margin="26,24,26,22">
        <TextBlock x:Name="DlgTitle" FontSize="17" FontWeight="SemiBold" Foreground="{StaticResource Text}" TextWrapping="Wrap"/>
        <TextBlock x:Name="DlgText" Foreground="{StaticResource Text2}" TextWrapping="Wrap" Margin="0,10,0,0" LineHeight="20"/>
        <TextBox x:Name="DlgInput" Margin="0,16,0,0" Visibility="Collapsed"/>
        <ScrollViewer x:Name="DlgScroll" MaxHeight="340" VerticalScrollBarVisibility="Auto" Margin="0,16,0,0" Visibility="Collapsed">
          <StackPanel x:Name="DlgItems"/>
        </ScrollViewer>
        <WrapPanel x:Name="DlgButtons" HorizontalAlignment="Right" Margin="0,16,0,0"/>
      </StackPanel>
    </Grid>
  </Border>
</Window>
'@

$script:Ui = @{}
$script:Win = $null
$script:Filter = 'all'
$script:Refreshing = $false
$script:DetailId = $null
$script:ContentShown = $false
$script:LastDragOver = [datetime]::MinValue
$script:Busy = $false
$script:Working = $false
$script:PendingToggle = $null
$script:GameRunning = $false
$script:PendingDrop = @()
$script:IsElevated = $false
try {
    if ($env:OS -eq 'Windows_NT') {
        $script:IsElevated = (New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    }
} catch { }

function Initialize-Wpf {
    Add-Type -AssemblyName PresentationFramework
    Add-Type -AssemblyName PresentationCore
    Add-Type -AssemblyName WindowsBase
    try { Add-Type -AssemblyName System.Windows.Forms } catch { }
    Initialize-Helpers
}

function Convert-XamlLang([string]$x) {
    # переводит видимые надписи в разметке (Text, Content, ToolTip, Title, Value) на язык интерфейса
    if ($script:Lang -ne 'en') { return $x }
    return [regex]::Replace($x, '(?<=\b(?:Text|Content|ToolTip|Title|Value)=")([^"]*)(?=")', {
            param($mm)
            $raw = $mm.Value
            if ($raw -notmatch '[\u0400-\u04FF]') { return $raw }
            $plain = [Net.WebUtility]::HtmlDecode($raw)
            $tr = T $plain
            if ($tr -ceq $plain) { return $raw }
            return [Security.SecurityElement]::Escape($tr)
        })
}

function New-XamlObject([string]$xaml) {
    $x = Convert-XamlLang ($xaml.Replace('__RES__', $script:ResXaml))
    return [Windows.Markup.XamlReader]::Parse($x)
}

function Set-DarkTitleBar($window) {
    try {
        $h = (New-Object System.Windows.Interop.WindowInteropHelper($window)).Handle
        if ($h -eq [IntPtr]::Zero) { return }
        $one = 1
        [void][S2MM.Native]::DwmSetWindowAttribute($h, 20, [ref]$one, 4)
        [void][S2MM.Native]::DwmSetWindowAttribute($h, 19, [ref]$one, 4)
        $color = 0x000F1312   # COLORREF 0x00BBGGRR для #12130F
        [void][S2MM.Native]::DwmSetWindowAttribute($h, 35, [ref]$color, 4)
    } catch { }
}

function Hide-Console {
    if ($script:ShowConsole) { return }
    try {
        $h = [S2MM.Native]::GetConsoleWindow()
        if ($h -ne [IntPtr]::Zero) { [void][S2MM.Native]::ShowWindow($h, 0) }
    } catch { }
}

function New-AppIcon {
    try {
        $geo = [Windows.Media.Geometry]::Parse('M10.30,9.06 L6.70,2.82 A10.6,10.6 0 0 1 17.30,2.82 L13.70,9.06 A3.4,3.4 0 0 0 10.30,9.06 Z M15.40,12.00 L22.60,12.00 A10.6,10.6 0 0 1 17.30,21.18 L13.70,14.94 A3.4,3.4 0 0 0 15.40,12.00 Z M10.30,14.94 L6.70,21.18 A10.6,10.6 0 0 1 1.40,12.00 L8.60,12.00 A3.4,3.4 0 0 0 10.30,14.94 Z M14.10,12.00 A2.1,2.1 0 1 1 9.90,12.00 A2.1,2.1 0 1 1 14.10,12.00 Z')
        $dv = New-Object Windows.Media.DrawingVisual
        $dc = $dv.RenderOpen()
        $dc.DrawRectangle((New-Object Windows.Media.SolidColorBrush([Windows.Media.Color]::FromRgb(0x14, 0x15, 0x10))), $null, (New-Object Windows.Rect(0, 0, 64, 64)))
        $dc.PushTransform((New-Object Windows.Media.MatrixTransform(2.3, 0, 0, 2.3, 4.4, 4.4)))
        $dc.DrawGeometry((New-Object Windows.Media.SolidColorBrush([Windows.Media.Color]::FromRgb(0xD9, 0xB2, 0x4C))), $null, $geo)
        $dc.Pop()
        $dc.Close()
        $bmp = New-Object Windows.Media.Imaging.RenderTargetBitmap(64, 64, 96, 96, [Windows.Media.PixelFormats]::Pbgra32)
        $bmp.Render($dv)
        $bmp.Freeze()
        return $bmp
    } catch { return $null }
}

# ---------------------------------------------------------------- диалоги

function Show-Dialog {
    param(
        [string]$Title,
        [string]$Text = '',
        [string[]]$Buttons = @('OK'),
        $Items = $null,
        $InputText = $null,
        [switch]$Danger,
        [switch]$Single,
        [int]$Width = 500,
        [string]$Tone = 'normal',
        [int[]]$DangerIndex = @()
    )
    $dlg = New-XamlObject $script:DialogXaml
    $dlg.Width = $Width
    if ($script:Win -and $script:Win.IsVisible) { $dlg.Owner = $script:Win } else { $dlg.WindowStartupLocation = 'CenterScreen' }
    $dlg.FindName('DlgTitle').Text = $Title
    $t = $dlg.FindName('DlgText')
    if ($Text) { $t.Text = $Text } else { $t.Visibility = 'Collapsed' }
    if ($Danger -or $Tone -eq 'warning') { $dlg.FindName('TopLine').Background = $dlg.FindResource('Danger') }
    if ($Tone -eq 'warning') { $dlg.FindName('DlgTitle').Foreground = $dlg.FindResource('DangerText') }
    $result = @{ Button = -1; Checked = @(); Text = $null }
    $inputBox = $dlg.FindName('DlgInput')
    $hasInput = ($null -ne $InputText)
    if ($hasInput) { $inputBox.Visibility = 'Visible'; $inputBox.Text = [string]$InputText }
    $checks = @()
    if ($Items) {
        $dlg.FindName('DlgScroll').Visibility = 'Visible'
        $panel = $dlg.FindName('DlgItems')
        foreach ($it in @($Items)) {
            $cb = New-Object Windows.Controls.CheckBox
            $cb.Style = $dlg.FindResource('Check')
            $cb.Margin = '0,0,0,10'
            $cb.Tag = $it.Id
            $cb.IsChecked = [bool]$it.Checked
            $sp = New-Object Windows.Controls.StackPanel
            $l1 = New-Object Windows.Controls.TextBlock
            $l1.Text = [string]$it.Label
            $l1.TextWrapping = 'Wrap'
            $l1.Foreground = $dlg.FindResource('Text')
            [void]$sp.Children.Add($l1)
            if ($it.Sub) {
                $l2 = New-Object Windows.Controls.TextBlock
                $l2.Text = [string]$it.Sub
                $l2.TextWrapping = 'Wrap'
                $l2.FontSize = 11.5
                $l2.Margin = '0,2,0,0'
                $l2.Foreground = $dlg.FindResource('Text3')
                [void]$sp.Children.Add($l2)
            }
            $cb.Content = $sp
            if ($Single) {
                $cb.Add_Click({
                        param($s, $e)
                        foreach ($o in $s.Parent.Children) { if ($o -ne $s) { $o.IsChecked = $false } }
                        $s.IsChecked = $true
                    })
            }
            [void]$panel.Children.Add($cb)
            $checks += $cb
        }
    }
    $bp = $dlg.FindName('DlgButtons')
    for ($i = 0; $i -lt $Buttons.Count; $i++) {
        $b = New-Object Windows.Controls.Button
        $b.Content = $Buttons[$i]
        $b.Tag = $i
        $b.Margin = '8,8,0,0'
        $b.MinWidth = 96
        if ($i -eq 0) {
            if ($Danger) { $b.Style = $dlg.FindResource('BtnDanger') } else { $b.Style = $dlg.FindResource('BtnAccent') }
            $b.IsDefault = $true
        } elseif ($DangerIndex -contains $i) { $b.Style = $dlg.FindResource('BtnDanger') }
        else { $b.Style = $dlg.FindResource('Btn') }
        $b.Add_Click({
                param($s, $e)
                $w = [Windows.Window]::GetWindow($s)
                $w.Tag = [int]$s.Tag
                $w.Close()
            })
        [void]$bp.Children.Add($b)
    }
    $dlg.Add_MouseLeftButtonDown({ param($s, $e) try { $s.DragMove() } catch { } })
    $dlg.Add_PreviewKeyDown({ param($s, $e) if ($e.Key -eq 'Escape') { $e.Handled = $true; $s.Tag = -1; $s.Close() } })
    $dlg.Add_ContentRendered({ param($s, $e) $ib = $s.FindName('DlgInput'); if ($ib.Visibility -eq 'Visible') { [void]$ib.Focus(); $ib.SelectAll() } })
    [void]$dlg.ShowDialog()
    if ($null -ne $dlg.Tag) { $result.Button = [int]$dlg.Tag }
    if ($checks.Count -gt 0) { $result.Checked = @($checks | Where-Object { $_.IsChecked } | ForEach-Object { $_.Tag }) }
    if ($hasInput) { $result.Text = $inputBox.Text }
    return $result
}

function Show-Error([string]$msg) {
    Write-Log ('Ошибка: ' + $msg)
    try { [void](Show-Dialog -Title (T 'Не получилось') -Text $msg -Buttons @((T 'Понятно')) -Danger) }
    catch { [System.Windows.MessageBox]::Show($msg, (T $script:AppTitle)) | Out-Null }
}

function Show-Info([string]$title, [string]$msg) {
    [void](Show-Dialog -Title $title -Text $msg -Buttons @('OK'))
}

function Confirm-Action([string]$title, [string]$msg, [string]$yes = (T 'Да'), [string]$no = (T 'Отмена'), [switch]$Danger) {
    $r = Show-Dialog -Title $title -Text $msg -Buttons @($yes, $no) -Danger:$Danger
    return ($r.Button -eq 0)
}

function Invoke-UiSafe([scriptblock]$action) {
    try { & $action }
    catch {
        Hide-Busy
        $msg = $_.Exception.Message
        Write-Log ('Сбой: ' + $_.Exception.ToString() + ' @ ' + $_.InvocationInfo.PositionMessage)
        Show-Error $msg
    }
}

function Show-Busy([string]$text) {
    if (-not $script:Win) { return }
    $script:Busy = $true
    $script:Ui.TxtBusy.Text = $text
    $script:Ui.BusyOverlay.Visibility = 'Visible'
    Invoke-PumpUi -Force
}

function Hide-Busy {
    $script:Busy = $false
    if ($script:Ui.BusyOverlay) { $script:Ui.BusyOverlay.Visibility = 'Collapsed' }
}

function Show-Toast([string]$text) {
    if (-not $script:Win) { return }
    $script:Ui.TxtToast.Text = $text
    $script:Ui.Toast.Visibility = 'Visible'
    $script:ToastTimer.Stop()
    $script:ToastTimer.Start()
    Set-Status $text
}

function Set-Status([string]$text) { if ($script:Ui.TxtStatus) { $script:Ui.TxtStatus.Text = $text } }

function New-Menu {
    $cm = New-Object Windows.Controls.ContextMenu
    $cm.Style = $script:Win.FindResource('CtxMenu')
    return $cm
}

function Add-MenuItem($menu, [string]$header, [scriptblock]$action, [bool]$enabled = $true, $tag = $null) {
    $mi = New-Object Windows.Controls.MenuItem
    $mi.Style = $script:Win.FindResource('CtxItem')
    $mi.Header = $header
    $mi.IsEnabled = $enabled
    $mi.Tag = @{ Action = $action; Data = $tag }
    $mi.Add_Click({
            param($s, $e)
            $t = $s.Tag
            $script:MenuData = $t.Data
            Invoke-UiSafe $t.Action
        })
    [void]$menu.Items.Add($mi)
}

function Add-MenuSep($menu) {
    $sep = New-Object Windows.Controls.Separator
    $sep.Style = $script:Win.FindResource('CtxSep')
    [void]$menu.Items.Add($sep)
}

function Open-Menu($menu, $button) {
    $menu.PlacementTarget = $button
    $menu.Placement = [Windows.Controls.Primitives.PlacementMode]::Bottom
    $menu.IsOpen = $true
}

# ---------------------------------------------------------------- данные для списка

function Get-SelectedMods {
    $res = @()
    foreach ($it in @($script:Ui.LstMods.SelectedItems)) {
        $m = Get-ModById ([string]$it.Id)
        if ($m) { $res += $m }
    }
    return $res
}

function Get-ModRow($m) {
    $rt = $script:RT[$m.Id]
    $sub = ''
    if ($m.Description) {
        $sub = ($m.Description -split "`n")[0].Trim()
        $sub = $sub.TrimStart('#', ' ', '*', '-')
    }
    if (-not $sub) { $sub = $rt.Summary }
    if (-not $sub) { $sub = ' ' }
    $losing = @($rt.Conflicts | Where-Object { $_.Active -and $_.Winner -ne 'self' })
    $winning = @($rt.Conflicts | Where-Object { $_.Active -and $_.Winner -eq 'self' })
    $conf = $losing.Count
    $confTip = ''
    if ($losing.Count -gt 0) {
        $names = @($losing | ForEach-Object { '«' + $_.OtherName + '»' })
        $confTip = (T 'Часть изменений этого мода не работает: те же файлы берутся из ') + ($names -join ', ') + (T '. Подробности и решение — справа.')
    } elseif ($winning.Count -gt 0) {
        $names = @($winning | ForEach-Object { '«' + $_.OtherName + '»' })
        $confTip = (T 'Правит те же файлы, что и ') + ($names -join ', ') + (T ', и побеждает (грузится позже).')
    }
    $warnText = ''; $warnTip = ''
    if ($rt.State -eq 'partial') { $warnText = (T 'ЧАСТЬ ВЫКЛЮЧЕНА'); $warnTip = (T 'Часть файлов мода выключена — обычно это значит, что мод работает не полностью. Переключатель включит всё.') }
    elseif ($rt.State -eq 'missing') { $warnText = (T 'НЕТ ФАЙЛОВ'); $warnTip = (T 'Файлы мода не найдены на диске.') }
    elseif (@($rt.Warn).Count -gt 0) { $warnText = '!'; $warnTip = (@($rt.Warn) -join ' ') }
    $meta = (T $rt.Category)
    if ($script:Db.Settings.Sort -eq 'order') {
        if ($rt.LoadPos -gt 0) { $meta = '№ ' + $rt.LoadPos } else { $meta = '' }
    }
    return [pscustomobject]@{
        Id = $m.Id
        Name = (Get-ModName $m)
        Subtitle = $sub
        IsOn = ($rt.State -eq 'on' -or $rt.State -eq 'partial')
        Kind = (Get-KindLabel $rt.Kind)
        Meta = $meta
        HasConflict = ($conf -gt 0)
        Overrides = ($conf -eq 0 -and $winning.Count -gt 0)
        ConflictText = $(if ($conf -gt 1) { (T 'КОНФЛИКТ ×') + $conf } else { (T 'КОНФЛИКТ') })
        ConflictTip = $confTip
        HasWarn = [bool]$warnText
        WarnText = $warnText
        WarnTip = $warnTip
    }
}

function Test-ModMatches($m, [string]$needle) {
    $rt = $script:RT[$m.Id]
    switch -regex ($script:Filter) {
        '^on$' { if ($rt.State -ne 'on' -and $rt.State -ne 'partial') { return $false } }
        '^off$' { if ($rt.State -ne 'off') { return $false } }
        '^conflicts$' { if ($rt.ActiveConflicts -eq 0) { return $false } }
        '^missing$' { if ($rt.State -ne 'missing') { return $false } }
        '^cat:(.+)$' { if ($rt.Category -ne $matches[1]) { return $false } }
    }
    if ($needle) {
        $hay = @($m.Name, (Get-ModName $m), $m.Description, $m.Notes, $rt.Category, (T $rt.Category), $rt.Summary, $m.Source, $m.Version) -join ' '
        foreach ($u in $rt.Units) { $hay += ' ' + $u.Label; foreach ($f in $u.Files) { $hay += ' ' + $f.Rel } }
        if ($hay.IndexOf($needle, [StringComparison]::OrdinalIgnoreCase) -ge 0) { return $true }
        foreach ($c in $rt.Contents) { if ($c.IndexOf($needle, [StringComparison]::OrdinalIgnoreCase) -ge 0) { return $true } }
        return $false
    }
    return $true
}

function Get-SortedMods($mods) {
    $mods = @($mods)
    switch ($script:Db.Settings.Sort) {
        'order' {
            return @($mods | Sort-Object -Property @{ Expression = { $r = $script:RT[$_.Id]; if ($r.LoadPos -gt 0) { $r.LoadPos } else { 100000 } } }, @{ Expression = { $_.Name } })
        }
        'category' {
            return @($mods | Sort-Object -Property @{ Expression = { $script:RT[$_.Id].Category } }, @{ Expression = { $_.Name } })
        }
        'date' {
            return @($mods | Sort-Object -Property @{ Expression = { $d = [datetime]::MinValue; [void][datetime]::TryParse([string]$_.Added, [ref]$d); $d2 = [datetime]::MinValue; if ($_.PSObject.Properties['UpdatedFiles']) { [void][datetime]::TryParse([string]$_.UpdatedFiles, [ref]$d2) }; if ($d2 -gt $d) { $d2 } else { $d } }; Descending = $true }, @{ Expression = { $_.Name } })
        }
        'state' {
            return @($mods | Sort-Object -Property @{ Expression = { $s = $script:RT[$_.Id].State; if ($s -eq 'on' -or $s -eq 'partial') { 0 } elseif ($s -eq 'off') { 1 } else { 2 } } }, @{ Expression = { $_.Name } })
        }
    }
    return @($mods | Sort-Object -Property @{ Expression = { $_.Name } })
}

$script:SortNames = [ordered]@{ name = 'По имени'; state = 'Сначала включённые'; category = 'По категории'; order = 'По порядку загрузки'; date = 'Сначала новые' }

# ---------------------------------------------------------------- обновление экрана

function Get-ListScrollViewer {
    try {
        $lst = $script:Ui.LstMods
        if ([Windows.Media.VisualTreeHelper]::GetChildrenCount($lst) -eq 0) { return $null }
        $border = [Windows.Media.VisualTreeHelper]::GetChild($lst, 0)
        if ([Windows.Media.VisualTreeHelper]::GetChildrenCount($border) -eq 0) { return $null }
        $sv = [Windows.Media.VisualTreeHelper]::GetChild($border, 0)
        if ($sv -is [Windows.Controls.ScrollViewer]) { return $sv }
    } catch { }
    return $null
}

function Restart-AsAdmin {
    $ps = Join-Path $PSHOME 'powershell.exe'
    if (-not (Test-Path -LiteralPath $ps)) { $ps = 'powershell.exe' }
    $argLine = '-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "' + $script:SelfPath + '" -DataDir "' + $script:DataRoot.TrimEnd('\') + '"'
    try {
        [void](Start-ProcessSafe $ps $argLine $env:SystemRoot 'runas')
    } catch {
        $ie = Get-InnerException $_.Exception
        if ($ie -is [ComponentModel.Win32Exception] -and $ie.NativeErrorCode -eq 1223) { Show-Error (T 'Запуск с правами администратора отменён.') }
        else { Show-Error ((T 'Не удалось перезапустить менеджер: ') + $ie.Message) }
        return
    }
    Save-DetailFields
    $script:Win.Close()
}

function Invoke-OfferAdmin {
    if (-not $script:Game -or $script:Game.Writable) { return }
    $ok = Confirm-Action (T 'Нужны права администратора') ((T 'Игра лежит в защищённой папке:') + "`n" + $script:Game.Root + "`n`n" + (T 'Без прав администратора менеджер не сможет включать, выключать и устанавливать моды. Перезапустить менеджер с правами администратора?')) (T 'Перезапустить') (T 'Позже')
    if ($ok) { Restart-AsAdmin }
}

function Invoke-MergeSuggestions([switch]$Manual) {
    # «Похоже, это части одного мода» — по почти одинаковым названиям файлов
    if (-not $script:Game) { return }
    $sugs = @(Get-MergeSuggestions -IncludeDismissed:$Manual)
    if ($sugs.Count -eq 0) {
        if ($Manual) { Show-Toast (T 'Похожих частей одного мода не нашлось.') }
        return
    }
    $items = @()
    foreach ($sg in $sugs) {
        $cnt = @($sg.Ids).Count
        $lines = @()
        foreach ($id in @($sg.Ids)) {
            $mm = Get-ModById $id
            if (-not $mm) { continue }
            $labels = @(@($mm.Units) | Where-Object { $script:Units.Contains($_) } | ForEach-Object { $script:Units[$_].Label } | Select-Object -Unique)
            $lines += ('•  ' + (Get-ModName $mm) + $(if ($labels.Count) { '   (' + ($labels -join ', ') + ')' } else { '' }))
        }
        $sub = ($lines -join "`n")
        $items += @{ Id = $sg.Sig; Label = ('«' + $sg.Name + '»  —  ' + $cnt + ' ' + (Get-Plural $cnt 'часть' 'части' 'частей')); Sub = $sub; Checked = $true }
    }
    $r = Show-Dialog -Title (T 'Похоже, это части одних и тех же модов') -Text (T 'Эти файлы называются почти одинаково — скорее всего, каждый набор это один мод из нескольких частей. Объединённый мод включается и выключается одним переключателем, разделить его обратно можно в любой момент. То, что не отметишь, менеджер больше предлагать не будет.') -Items $items -Buttons @((T 'Объединить отмеченные'), (T 'Не объединять')) -Width 620
    $chosen = @()
    if ($r.Button -eq 0) { $chosen = @($r.Checked) }
    # то, что не объединили, запоминаем по файлам и больше не предлагаем (объединить вручную можно всегда)
    $rest = @($sugs | Where-Object { $chosen -notcontains $_.Sig } | ForEach-Object { $_.Sig })
    if ($rest.Count -gt 0) { Set-MergeDismissed $rest }
    $merged = @()
    foreach ($sg in $sugs) {
        if ($chosen -contains $sg.Sig) { Invoke-MergeSuggestion $sg; $merged += ('«' + $sg.Name + '»') }
    }
    if ($merged.Count -gt 0) {
        Show-Busy (T 'Читаю моды…')
        try { Sync-Db } finally { Hide-Busy }
        Refresh-All
        Show-Toast ((T 'Объединено: ') + ($merged -join ', '))
    }
}

function Update-GameHeader {
    if ($script:Game -and -not $script:Game.Writable) {
        $script:Ui.TxtGamePath.Text = $script:Game.Root + (T '   ·   нет прав на запись')
        $script:Ui.GameDot.Fill = $script:Win.FindResource('Accent')
        $script:Ui.BtnAdd.IsEnabled = $true
    } elseif ($script:Game) {
        $script:Ui.TxtGamePath.Text = $script:Game.Root
        $script:Ui.GameDot.Fill = $script:Win.FindResource('Ok')
        $script:Ui.BtnAdd.IsEnabled = $true
    } else {
        $script:Ui.TxtGamePath.Text = (T 'Папка игры не выбрана — нажми, чтобы указать')
        $script:Ui.GameDot.Fill = $script:Win.FindResource('Danger')
        $script:Ui.BtnAdd.IsEnabled = $false
    }
    Update-PlayButton
}

function New-FilterButton([string]$label, [int]$count, [string]$key) {
    $b = New-Object Windows.Controls.Button
    $b.Style = $script:Win.FindResource('FilterBtn')
    $dp = New-Object Windows.Controls.DockPanel
    $c = New-Object Windows.Controls.TextBlock
    $c.Text = [string]$count
    $c.Opacity = 0.65
    $c.FontSize = 12
    $c.VerticalAlignment = 'Center'
    [Windows.Controls.DockPanel]::SetDock($c, 'Right')
    [void]$dp.Children.Add($c)
    $n = New-Object Windows.Controls.TextBlock
    $n.Text = $label
    $n.TextTrimming = 'CharacterEllipsis'
    [void]$dp.Children.Add($n)
    $b.Content = $dp
    $b.ToolTip = $null
    $b.Tag = $(if ($script:Filter -eq $key) { 'active' } else { $key })
    $b.DataContext = $key
    $b.Add_Click({
            param($s, $e)
            $script:Filter = [string]$s.DataContext
            Invoke-UiSafe { Update-Sidebar; Update-List }
        })
    return $b
}

function Update-Sidebar {
    $f = $script:Ui.PnlFilters
    $f.Children.Clear()
    $all = @($script:Db.Mods)
    $nOn = 0; $nOff = 0; $nConf = 0; $nMiss = 0
    $cats = @{}
    foreach ($m in $all) {
        $rt = $script:RT[$m.Id]
        if ($rt.State -eq 'on' -or $rt.State -eq 'partial') { $nOn++ }
        elseif ($rt.State -eq 'off') { $nOff++ }
        elseif ($rt.State -eq 'missing') { $nMiss++ }
        if ($rt.ActiveConflicts -gt 0) { $nConf++ }
        if (-not $cats.ContainsKey($rt.Category)) { $cats[$rt.Category] = 0 }
        $cats[$rt.Category] = $cats[$rt.Category] + 1
    }
    [void]$f.Children.Add((New-FilterButton (T 'Все моды') $all.Count 'all'))
    [void]$f.Children.Add((New-FilterButton (T 'Включённые') $nOn 'on'))
    [void]$f.Children.Add((New-FilterButton (T 'Выключенные') $nOff 'off'))
    if ($nConf -gt 0 -or $script:Filter -eq 'conflicts') { [void]$f.Children.Add((New-FilterButton (T 'С конфликтами') $nConf 'conflicts')) }
    if ($nMiss -gt 0 -or $script:Filter -eq 'missing') { [void]$f.Children.Add((New-FilterButton (T 'Без файлов') $nMiss 'missing')) }
    $c = $script:Ui.PnlCats
    $c.Children.Clear()
    $order = @($script:Categories) + @($cats.Keys | Where-Object { $script:Categories -notcontains $_ } | Sort-Object)
    foreach ($cat in $order) {
        if ($cats.ContainsKey($cat)) { [void]$c.Children.Add((New-FilterButton (T $cat) $cats[$cat] ('cat:' + $cat))) }
    }
    $script:Ui.TxtCatsHeader.Visibility = $(if ($c.Children.Count -gt 0) { 'Visible' } else { 'Collapsed' })
    # блок статистики внизу
    $size = [long]0
    foreach ($m in $all) { $size += $script:RT[$m.Id].Size }
    $lines = @()
    if ($script:Game) {
        $lines += ('{0} {1} · {2}' -f $all.Count, (Get-Plural $all.Count 'мод' 'мода' 'модов'), (Format-Size $size))
        $lines += ((T 'Включено: {0}') -f $nOn)
        if ($nConf -gt 0) { $lines += ((T 'Конфликтов: {0}') -f $nConf) }
        $ue = Get-Ue4ssInfo
        if ($ue.Present) { $lines += $(if ($ue.ProxyDisabled) { (T 'UE4SS: установлен, выключен') } else { (T 'UE4SS: установлен') }) }
        if ($script:Game.IsGamePass) { $lines += (T 'Версия: Xbox / Game Pass') }
    } else {
        $lines += (T 'Игра не выбрана')
    }
    $script:Ui.TxtStats.Text = ($lines -join "`n")
}

function Update-List {
    $script:Refreshing = $true
    try {
        $lst = $script:Ui.LstMods
        $selIds = @{}
        foreach ($it in @($lst.SelectedItems)) { $selIds[[string]$it.Id] = 1 }
        if ($selIds.Count -eq 0 -and $script:DetailId) { $selIds[$script:DetailId] = 1 }
        $sv = Get-ListScrollViewer
        $offset = 0
        if ($sv) { $offset = $sv.VerticalOffset }
        $needle = $script:Ui.TxtSearch.Text.Trim()
        $mods = @($script:Db.Mods | Where-Object { Test-ModMatches $_ $needle })
        $rows = @(Get-SortedMods $mods | ForEach-Object { Get-ModRow $_ })
        $lst.ItemsSource = $rows
        foreach ($r in $rows) { if ($selIds.ContainsKey([string]$r.Id)) { [void]$lst.SelectedItems.Add($r) } }
        if ($sv) {
            $lst.UpdateLayout()
            $sv.ScrollToVerticalOffset($offset)
        }
        # пустые состояния
        $empty = $script:Ui.PnlEmpty
        if ($rows.Count -eq 0) {
            $empty.Visibility = 'Visible'
            $lst.Visibility = 'Collapsed'
            if (-not $script:Game) {
                $script:Ui.TxtEmptyTitle.Text = (T 'Где установлена игра?')
                $script:Ui.TxtEmptyText.Text = (T 'Не получилось найти S.T.A.L.K.E.R. 2 автоматически. Укажи папку с игрой — ту, где лежат Stalker2.exe и папка Stalker2.')
                $script:Ui.BtnEmptyAction.Content = (T 'УКАЗАТЬ ПАПКУ ИГРЫ')
                $script:Ui.BtnEmptyAction.Tag = 'game'
                $script:Ui.BtnEmptyAction.Visibility = 'Visible'
            } elseif ($script:Db.Mods.Count -eq 0) {
                $script:Ui.TxtEmptyTitle.Text = (T 'Модов пока нет')
                $script:Ui.TxtEmptyText.Text = $(if ($script:IsElevated) { (T 'Нажми кнопку ниже и выбери архив с модом (.zip, .7z, .rar). Менеджер сам разложит файлы по нужным папкам.') } else { (T 'Перетащи архив с модом (.zip, .7z, .rar) прямо в это окно или нажми кнопку ниже. Менеджер сам разложит файлы по нужным папкам.') })
                $script:Ui.BtnEmptyAction.Content = (T '+   ДОБАВИТЬ МОД')
                $script:Ui.BtnEmptyAction.Tag = 'add'
                $script:Ui.BtnEmptyAction.Visibility = 'Visible'
            } else {
                $script:Ui.TxtEmptyTitle.Text = (T 'Ничего не найдено')
                $script:Ui.TxtEmptyText.Text = (T 'Попробуй другой запрос или выбери «Все моды» слева.')
                $script:Ui.BtnEmptyAction.Content = (T 'ПОКАЗАТЬ ВСЕ')
                $script:Ui.BtnEmptyAction.Tag = 'reset'
                $script:Ui.BtnEmptyAction.Visibility = 'Visible'
            }
        } else {
            $empty.Visibility = 'Collapsed'
            $lst.Visibility = 'Visible'
        }
    } finally {
        $script:Refreshing = $false
    }
    Update-Details
    Update-StatusLine
}

function Update-StatusLine {
    if (-not $script:Game) { Set-Status (T 'Укажи папку с игрой, чтобы начать.'); return }
    $on = 0; $conf = 0
    foreach ($m in $script:Db.Mods) { $r = $script:RT[$m.Id]; if ($r.State -eq 'on' -or $r.State -eq 'partial') { $on++ }; if ($r.ActiveConflicts -gt 0) { $conf++ } }
    $s = ((T 'Модов: {0} · включено: {1}') -f $script:Db.Mods.Count, $on)
    if ($conf -gt 0) { $s += ((T ' · с конфликтами: {0}') -f $conf) }
    if ($script:GameRunning) { $s = (T 'Игра запущена — включать и выключать моды лучше после её закрытия · ') + $s }
    Set-Status $s
}

function Get-StateText($rt) {
    switch ($rt.State) {
        'on' { return @((T 'Включён'), (T 'Игра загрузит этот мод при следующем запуске.')) }
        'off' { return @((T 'Выключен'), (T 'Файлы лежат на месте, но игра их не видит.')) }
        'partial' { return @((T 'Включён частично'), (T 'Часть файлов выключена. Переключатель включит всё.')) }
        'missing' { return @((T 'Файлы не найдены'), (T 'Мод есть в списке, но его файлов на диске нет.')) }
    }
    return @('', '')
}

function Format-DiskRel([string]$rel) {
    $g = $script:Game
    foreach ($p in @($g.PaksRel, $g.BinRel)) {
        if ($rel.StartsWith($p + '\', [StringComparison]::OrdinalIgnoreCase)) { return $rel.Substring($p.Length + 1) }
    }
    return $rel
}

function Save-DetailFields {
    if (-not $script:DetailId) { return }
    $m = Get-ModById $script:DetailId
    if (-not $m) { return }
    $changed = $false; $nameChanged = $false
    $name = $script:Ui.DName.Text.Trim()
    if ($name -and $name -ne $m.Name -and $name -ne (Get-ModName $m)) { $m.Name = $name; $m.NameAuto = $false; $changed = $true; $nameChanged = $true }
    $desc = $script:Ui.DDesc.Text.Trim()
    if ($desc -ne $m.Description) { $m.Description = $desc; $changed = $true; $nameChanged = $true }
    $ver = $script:Ui.DVersion.Text.Trim()
    if ($ver -ne $m.Version) { $m.Version = $ver; $changed = $true }
    $url = $script:Ui.DUrl.Text.Trim()
    if ($url -ne $m.Url) { $m.Url = $url; $changed = $true }
    $notes = $script:Ui.DNotes.Text.Trim()
    if ($notes -ne $m.Notes) { $m.Notes = $notes; $changed = $true }
    if ($changed) {
        $m.Updated = (Get-Date).ToString('s')
        Save-Db
        if ($nameChanged -and -not $script:Refreshing) {
            $rt = $script:RT[$m.Id]
            $rt.Summary = Get-ModSummary $m $rt
            Update-List
        }
    }
}

function Update-Details {
    if ($script:Refreshing) { return }
    $ui = $script:Ui
    $sel = @(Get-SelectedMods)
    $ui.ScrDetails.Visibility = 'Collapsed'
    $ui.PnlMulti.Visibility = 'Collapsed'
    $ui.PnlNoSel.Visibility = 'Collapsed'
    if ($sel.Count -gt 1) {
        $script:DetailId = $null
        $ui.PnlMulti.Visibility = 'Visible'
        $ui.TxtMultiTitle.Text = ((T 'Выбрано: {0} {1}') -f $sel.Count, (Get-Plural $sel.Count 'мод' 'мода' 'модов'))
        return
    }
    if ($sel.Count -eq 0) {
        $script:DetailId = $null
        if ($script:Db.Mods.Count -gt 0) { $ui.PnlNoSel.Visibility = 'Visible' }
        return
    }
    $m = $sel[0]
    $rt = $script:RT[$m.Id]
    if ($script:DetailId -ne $m.Id) {
        $script:ContentShown = $false
        $ui.ScrDetails.ScrollToTop()
    }
    $script:DetailId = $m.Id
    $ui.ScrDetails.Visibility = 'Visible'

    $ui.DName.Text = (Get-ModName $m)
    $meta = @((Get-KindLabel $rt.Kind))
    if ($rt.Size -gt 0) { $meta += (Format-Size $rt.Size) }
    if ($m.Version) { $meta += ((T 'версия ') + $m.Version) }
    if ($rt.LoadPos -gt 0) { $meta += ((T '№ {0} в порядке загрузки') -f $rt.LoadPos) }
    $ui.DMeta.Text = ($meta -join '  ·  ')

    $st = Get-StateText $rt
    $ui.DStateTitle.Text = $st[0]
    $ui.DStateText.Text = $st[1]
    $ui.DSwitch.IsChecked = ($rt.State -eq 'on' -or $rt.State -eq 'partial')
    $ui.DSwitch.IsEnabled = ($rt.State -ne 'missing')
    $ui.DFolder.IsEnabled = ($rt.Units.Count -gt 0)

    $warns = @($rt.Warn | Select-Object -Unique)
    if ($warns.Count -gt 0) { $ui.DWarn.Text = ($warns -join "`n"); $ui.DWarnBox.Visibility = 'Visible' } else { $ui.DWarnBox.Visibility = 'Collapsed' }

    $ui.DDesc.Text = $m.Description
    $hint = (T 'Напиши, что делает мод — пригодится через месяц.')
    if ($rt.Summary) { $hint = $rt.Summary }
    $ui.DDescHint.Text = $hint
    $ui.DDescHint.Visibility = $(if ($m.Description) { 'Collapsed' } else { 'Visible' })

    # что меняет
    $chips = @()
    foreach ($a in @($rt.Areas | Select-Object -First 14)) {
        $chips += [pscustomobject]@{ Name = (T $a.Name); CountText = [string]$a.Count }
    }
    $ui.DAreas.ItemsSource = $chips
    $note = ''
    switch ($rt.Kind) {
        'ue4ss' { $note = (T 'Lua-скрипт для UE4SS. Включается и выключается через mods.txt / enabled.txt — менеджер делает это сам.') }
        'ue4ss-core' { $note = (T 'Загрузчик скриптов UE4SS (dwmapi.dll). Если его выключить — перестанут работать все UE4SS-моды и блюпринт-моды из LogicMods.') }
        'asi' { $note = (T 'ASI-плагин. Работает, только если установлен ASI Loader (обычно dinput8.dll, dsound.dll или winmm.dll рядом с игрой).') }
        'dll' { $note = (T 'Библиотека, которую игра подгружает при запуске. Выключение переименовывает её в .disabled.') }
        default {
            if ($rt.State -eq 'missing') { $note = '' }
            elseif ($rt.ContentStatus -eq 'encrypted') { $note = (T 'Автор зашифровал список файлов внутри архива — что именно меняет мод, узнать нельзя. Ориентируйся на описание.') }
            elseif ($rt.ContentStatus -eq 'noindex') { $note = (T 'В архиве мода нет списка имён файлов — подробности недоступны.') }
            elseif ($rt.ContentStatus -eq 'error' -or $rt.ContentStatus -eq 'unknown') { $note = (T 'Не удалось прочитать архив мода: ') + $rt.ContentMessage }
            elseif ($chips.Count -eq 0) { $note = (T 'Внутри только служебные файлы.') }
            else {
                $cfg = @($rt.CfgNames)
                if ($cfg.Count -gt 0) {
                    $shown = @($cfg | Select-Object -First 6)
                    $note = (T 'Правит настройки игры: ') + ($shown -join ', ')
                    if ($cfg.Count -gt 6) { $note += ((T ' и ещё ') + ($cfg.Count - 6)) }
                    $note += '.'
                }
            }
        }
    }
    $ui.DAreasNote.Text = $note
    $ui.DAreasNote.Visibility = $(if ($note) { 'Visible' } else { 'Collapsed' })
    $ui.DAreasNote.Margin = $(if ($chips.Count -gt 0) { '0,4,0,0' } else { '0,0,0,0' })

    # конфликты
    $confRows = @()
    foreach ($c in @($rt.Conflicts | Sort-Object -Property @{ Expression = { -not $_.Active } }, @{ Expression = { $_.OtherName } })) {
        $n = @($c.Files).Count
        $title = ((T 'С модом «{0}» — {1} {2}') -f $c.OtherName, $n, (Get-Plural $n 'общий файл' 'общих файла' 'общих файлов'))
        $bad = $false
        if (-not $c.Active) { $verdict = (T 'Сейчас не мешают друг другу: один из модов выключен.') }
        elseif ($c.Winner -eq 'self') { $verdict = (T 'Сработает этот мод — он загружается позже.') }
        elseif ($c.Winner -eq 'other') { $verdict = ((T 'Сработает «{0}» — изменения этого мода в общих файлах не применятся.') -f $c.OtherName); $bad = $true }
        else { $verdict = (T 'Часть общих файлов возьмётся из этого мода, часть — из другого.'); $bad = $true }
        $fn = @($c.Files | ForEach-Object { ($_ -split '/')[-1] } | Select-Object -Unique)
        $ft = (@($fn | Select-Object -First 5) -join ', ')
        if ($fn.Count -gt 5) { $ft += ((T ' и ещё ') + ($fn.Count - 5)) }
        $confRows += [pscustomobject]@{ Title = $title; Verdict = $verdict; FilesText = $ft; Bad = $bad; Active = [bool]$c.Active }
    }
    $ui.DConflicts.ItemsSource = $confRows
    $ui.DConfBlock.Visibility = $(if ($confRows.Count -gt 0) { 'Visible' } else { 'Collapsed' })
    $canMain = (@($confRows | Where-Object { $_.Bad -and $_.Active }).Count -gt 0)
    $ui.DMakeMain.Visibility = $(if ($canMain) { 'Visible' } else { 'Collapsed' })

    # файлы
    $fileRows = @()
    foreach ($u in $rt.Units) {
        if ($u.Kind -eq 'ue4ss') {
            $fileRows += [pscustomobject]@{ Name = (Format-DiskRel $u.Dir) + '\'; Info = ('{0} · {1}' -f (Format-Size $u.Size), $(if ($u.State -eq 'on') { (T 'вкл') } else { (T 'выкл') })); Full = (Get-Abs $u.Dir); On = ($u.State -eq 'on') }
            continue
        }
        foreach ($f in $u.Files) {
            $info = Format-Size $f.Size
            if ($f.Disabled) { $info += (T ' · выкл') }
            $fileRows += [pscustomobject]@{ Name = (Format-DiskRel $f.DiskRel); Info = $info; Full = (Get-Abs $f.DiskRel); On = (-not $f.Disabled) }
        }
        foreach ($x in $u.Extras) {
            if ($u.Kind -eq 'ue4ss') { continue }
            $fileRows += [pscustomobject]@{ Name = (Format-DiskRel $x); Info = (T 'доп. файл'); Full = (Get-Abs $x); On = $true }
        }
    }
    foreach ($k in @($m.Units)) {
        if (-not $script:Units.Contains($k)) {
            $fileRows += [pscustomobject]@{ Name = ($k -replace '^[a-z0-9\-]+:', ''); Info = (T 'нет на диске'); Full = ''; On = $false }
        }
    }
    $ui.DFiles.ItemsSource = $fileRows

    $cnt = @($rt.Contents).Count
    if ($cnt -gt 0) {
        $ui.DContentToggle.Visibility = 'Visible'
        if ($script:ContentShown) {
            $ui.DContentToggle.Content = ((T 'СКРЫТЬ СОДЕРЖИМОЕ ({0})') -f $cnt)
            $items = @($rt.Contents | Select-Object -First 3000)
            $ui.DContent.ItemsSource = $items
            $ui.DContent.Visibility = 'Visible'
        } else {
            $ui.DContentToggle.Content = ((T 'ПОКАЗАТЬ СОДЕРЖИМОЕ АРХИВА ({0} {1})') -f $cnt, (Get-Plural $cnt 'файл' 'файла' 'файлов'))
            $ui.DContent.ItemsSource = $null
            $ui.DContent.Visibility = 'Collapsed'
        }
    } else {
        $ui.DContentToggle.Visibility = 'Collapsed'
        $ui.DContent.Visibility = 'Collapsed'
    }

    # сведения
    $catText = (T $rt.Category)
    if ($m.CategoryAuto -or -not $m.Category) { $catText += (T '   (авто)') }
    $ui.DCategory.Content = $catText
    $ui.DVersion.Text = $m.Version
    $ui.DUrl.Text = $m.Url
    $src = @()
    if ($m.Source) { $src += (T $m.Source) }
    $d = [datetime]::MinValue
    if ([datetime]::TryParse([string]$m.Added, [ref]$d)) { $src += ((T 'добавлен ') + $d.ToString('dd.MM.yyyy HH:mm')) }
    $d2 = [datetime]::MinValue
    if ($m.PSObject.Properties['UpdatedFiles'] -and [datetime]::TryParse([string]$m.UpdatedFiles, [ref]$d2)) { $src += ((T 'обновлён ') + $d2.ToString('dd.MM.yyyy HH:mm')) }
    $ui.DSource.Text = $(if ($src.Count -gt 0) { $src -join ' · ' } else { '—' })
    $ui.DNotes.Text = $m.Notes

    $ui.DRemoveEntry.Visibility = $(if ($rt.State -eq 'missing') { 'Visible' } else { 'Collapsed' })
    $ui.DDelete.Visibility = $(if ($rt.Units.Count -gt 0) { 'Visible' } else { 'Collapsed' })
    $ui.DSplit.Visibility = $(if (@($m.Units).Count -gt 1) { 'Visible' } else { 'Collapsed' })
}

function Refresh-All([switch]$Rescan) {
    if ($Rescan -and $script:Game) { Sync-Db }
    Update-GameHeader
    Update-Sidebar
    Update-List
}

# ---------------------------------------------------------------- действия

function Select-ModInList([string]$id) {
    $lst = $script:Ui.LstMods
    foreach ($it in @($lst.ItemsSource)) {
        if ([string]$it.Id -eq $id) {
            $lst.SelectedItems.Clear()
            $lst.SelectedItem = $it
            $lst.ScrollIntoView($it)
            return
        }
    }
}

function Invoke-ToggleMods($mods, [bool]$on) {
    $mods = @($mods)
    if ($mods.Count -eq 0) { return }
    $errors = @(Set-ModsState $mods $on)
    Refresh-All
    if ($errors.Count -gt 0) { Show-Error ($errors -join "`n`n") }
    else {
        if ($mods.Count -eq 1) { Show-Toast ($(if ($on) { (T 'Включён: ') } else { (T 'Выключен: ') }) + $mods[0].Name) }
        else { Show-Toast (('{0}: {1} {2}' -f $(if ($on) { (T 'Включено') } else { (T 'Выключено') }), $mods.Count, (Get-Plural $mods.Count 'мод' 'мода' 'модов'))) }
    }
}

function Invoke-ToggleOne([string]$id) {
    $m = Get-ModById $id
    if (-not $m) { return }
    $rt = $script:RT[$m.Id]
    if ($rt.State -eq 'missing') { Refresh-All; return }
    $on = ($rt.State -ne 'on')
    Invoke-ToggleMods @($m) $on
}

function Start-Work([string]$text) {
    $script:Working = $true
    $script:Ui.WorkBar.Visibility = 'Visible'
    Set-Status $text
    try { [Windows.Input.Mouse]::OverrideCursor = [Windows.Input.Cursors]::AppStarting } catch { }
}

function End-Work {
    $script:Working = $false
    $script:Ui.WorkBar.Visibility = 'Collapsed'
    try { [Windows.Input.Mouse]::OverrideCursor = $null } catch { }
}

function Request-Toggle([string[]]$ids, $on = $null) {
    # Переключатель уже сдвинулся на экране; работа выполняется сразу после перерисовки окна,
    # поэтому видно, что нажатие сработало.
    if ($script:Working -or $script:Busy) { return }
    $mods = @($ids | ForEach-Object { Get-ModById $_ } | Where-Object { $_ })
    if ($mods.Count -eq 0) { return }
    if (Test-GameRunning) {
        $go = Confirm-Action (T 'Игра сейчас запущена') ((T 'Пока игра работает, Windows обычно не даёт переименовывать её файлы, а включение или выключение мода всё равно сработает только после перезапуска игры.') + "`n`n" + (T 'Лучше закрой игру и переключи мод потом.')) (T 'Попробовать всё равно') (T 'Отмена')
        if (-not $go) { Refresh-All; return }
    }
    $verb = (T 'Переключаю')
    if ($null -ne $on) { $verb = $(if ($on) { (T 'Включаю') } else { (T 'Выключаю') }) }
    elseif ($mods.Count -eq 1) { $verb = $(if ($script:RT[$mods[0].Id].State -eq 'on') { (T 'Выключаю') } else { (T 'Включаю') }) }
    $what = $(if ($mods.Count -eq 1) { '«' + $mods[0].Name + '»' } else { [string]$mods.Count + ' ' + (Get-Plural $mods.Count 'мод' 'мода' 'модов') })
    Start-Work ($verb + ' ' + $what + '…')
    $script:PendingToggle = @{ Ids = @($mods | ForEach-Object { $_.Id }); On = $on }
    [void]$script:Win.Dispatcher.BeginInvoke([Action] {
            try {
                Invoke-UiSafe {
                    $pt = $script:PendingToggle
                    $list = @($pt.Ids | ForEach-Object { Get-ModById $_ } | Where-Object { $_ })
                    if ($null -eq $pt.On -and $list.Count -eq 1) { Invoke-ToggleOne $list[0].Id }
                    else {
                        $want = $pt.On
                        if ($null -eq $want) { $want = (@($list | Where-Object { $script:RT[$_.Id].State -eq 'off' }).Count -gt 0) }
                        Invoke-ToggleMods $list ([bool]$want)
                    }
                }
            } finally { End-Work }
        }, [Windows.Threading.DispatcherPriority]::Background)
}

function Update-PlayButton {
    if (-not $script:Ui.BtnPlay) { return }
    if ($script:GameRunning) {
        $script:Ui.BtnPlay.Content = (T 'ИГРА ЗАПУЩЕНА')
        $script:Ui.BtnPlay.IsEnabled = $false
    } else {
        $script:Ui.BtnPlay.Content = (T 'ИГРАТЬ')
        $script:Ui.BtnPlay.IsEnabled = ($script:Game -and [bool]$script:Game.Exe)
    }
}

function Invoke-ChooseGame {
    $dlg = New-Object Microsoft.Win32.OpenFileDialog
    $dlg.Title = (T 'Укажи Stalker2.exe в папке с игрой')
    $dlg.Filter = (T 'S.T.A.L.K.E.R. 2 (Stalker2*.exe)|Stalker2*.exe|Любой файл в папке игры|*.*')
    $dlg.CheckFileExists = $true
    if ($script:Game) { try { $dlg.InitialDirectory = $script:Game.Root } catch { } }
    if (-not $dlg.ShowDialog($script:Win)) { return }
    $root = Resolve-GameRoot $dlg.FileName
    if (-not $root) {
        Show-Error ((T 'В этой папке не нашлась игра.') + "`n`n" + (T 'Нужна папка, внутри которой есть Stalker2\Content\Paks (обычно там же лежит Stalker2.exe).'))
        return
    }
    Set-GameRoot $root
}

function Set-GameRoot([string]$root) {
    Save-DetailFields
    $script:DetailId = $null
    $script:Db.GamePath = $root
    Save-Db
    Set-Game $root
    Show-Busy (T 'Читаю моды…')
    try { Sync-Db } finally { Hide-Busy }
    $script:Filter = 'all'
    Refresh-All
    Show-Toast ((T 'Папка игры: ') + $root)
    Invoke-OfferAdmin
}

function Invoke-AutoFind([switch]$Quiet) {
    Show-Busy (T 'Ищу игру на дисках…')
    $found = @()
    try { $found = @(Find-GameInstalls) } finally { Hide-Busy }
    if ($found.Count -eq 0) {
        if (-not $Quiet) { Show-Info (T 'Игра не найдена') (T 'Не получилось найти S.T.A.L.K.E.R. 2 автоматически. Укажи папку вручную: выбери Stalker2.exe.') }
        return $false
    }
    if ($found.Count -eq 1) { Set-GameRoot $found[0]; return $true }
    $items = @()
    for ($i = 0; $i -lt $found.Count; $i++) { $items += @{ Id = $found[$i]; Label = $found[$i]; Checked = ($i -eq 0) } }
    $r = Show-Dialog -Title (T 'Нашлось несколько копий игры') -Text (T 'Выбери, с какой работать:') -Items $items -Single -Buttons @((T 'Выбрать'), (T 'Отмена'))
    if ($r.Button -eq 0 -and $r.Checked.Count -gt 0) { Set-GameRoot ([string]$r.Checked[0]); return $true }
    return $false
}

function Invoke-ImportPaths([string[]]$paths) {
    if (-not $script:Game) { Show-Error (T 'Сначала укажи папку с игрой.'); return }
    Save-DetailFields
    $done = @(); $updatedNames = @(); $disabledNames = @(); $skipped = @(); $errors = @(); $notes = @()
    $lastId = $null
    $cancelledAll = $false
    $queue = @(Group-ImportPaths $paths)
    $multi = ($queue.Count -gt 1)
    foreach ($q in $queue) {
        if ($q.Files) { $name = (@($q.Files | ForEach-Object { [IO.Path]::GetFileName($_) } | Select-Object -First 2) -join ', '); if (@($q.Files).Count -gt 2) { $name += ' …' } }
        else { $name = [IO.Path]::GetFileName(([string]$q.Path).TrimEnd('\', '/')) }
        Show-Busy ((T 'Устанавливаю: ') + $name)
        try {
            $r = Import-ModSource ([string]$q.Path) $q.Files $multi
            if ($r -and $r.Cancel -eq 'all') { $cancelledAll = $true }
            elseif ($r -and $r.Cancel) { $skipped += $name }
            elseif ($r) {
                if ($r.Updated) { $updatedNames += ('«' + $r.Mod.Name + '»') }
                elseif ($r.Disabled) { $disabledNames += ('«' + $r.Mod.Name + '»') }
                else { $done += ('«' + $r.Mod.Name + '»') }
                $lastId = $r.Mod.Id
                foreach ($n in @($r.Notes)) { $notes += ($r.Mod.Name + ': ' + $n) }
            }
        } catch {
            $errors += ($name + ': ' + $_.Exception.Message)
            Write-Log ('Импорт ' + $name + ': ' + $_.Exception.ToString())
        } finally { Hide-Busy }
        if ($cancelledAll) { break }
    }
    $script:Filter = 'all'
    Refresh-All
    if ($lastId) { Select-ModInList $lastId }
    $okParts = @()
    if ($done.Count -gt 0) { $okParts += ((T 'Установлено: ') + ($done -join ', ')) }
    if ($disabledNames.Count -gt 0) { $okParts += ((T 'Установлено выключенным: ') + ($disabledNames -join ', ')) }
    if ($updatedNames.Count -gt 0) { $okParts += ((T 'Обновлено: ') + ($updatedNames -join ', ')) }
    if ($skipped.Count -gt 0) { $okParts += ((T 'Пропущено: ') + $skipped.Count) }
    if ($cancelledAll) { $okParts += (T 'Установка отменена') }
    if ($errors.Count -gt 0 -or $notes.Count -gt 0) {
        $msg = ''
        if ($okParts.Count -gt 0) { $msg += (($okParts -join "`n") + "`n`n") }
        if ($notes.Count -gt 0) { $msg += (($notes -join "`n") + "`n`n") }
        if ($errors.Count -gt 0) { $msg += ($errors -join "`n`n") }
        if ($errors.Count -gt 0) { Show-Error $msg.Trim() } else { Show-Info (T 'Готово, но есть нюанс') $msg.Trim() }
    } elseif ($okParts.Count -gt 0) {
        Show-Toast ($okParts -join ' · ')
    }
}

function Get-LastImportDir {
    $s = $script:Db.Settings
    if ($s.PSObject.Properties['LastImportDir'] -and $s.LastImportDir -and (Test-Dir ([string]$s.LastImportDir))) { return [string]$s.LastImportDir }
    return ''
}

function Set-LastImportDir([string]$dir) {
    if (-not $dir) { return }
    $s = $script:Db.Settings
    if ($s.PSObject.Properties['LastImportDir']) { $s.LastImportDir = $dir } else { $s | Add-Member -NotePropertyName LastImportDir -NotePropertyValue $dir }
    try { Save-Db } catch { }
}

function Invoke-AddMenu($button) {
    $menu = New-Menu
    Add-MenuItem $menu (T 'Архив или файлы мода (.zip, .7z, .rar, .pak)…') { Invoke-AddDialog }
    Add-MenuItem $menu (T 'Папку с модом…') { Invoke-AddFolder }
    Open-Menu $menu $button
}

function Invoke-AddDialog {
    $dlg = New-Object Microsoft.Win32.OpenFileDialog
    $dlg.Title = (T 'Выбери архив(ы) или файлы мода. Можно выбрать сразу несколько')
    $dlg.Multiselect = $true
    $dlg.Filter = (T 'Моды (*.zip, *.7z, *.rar, *.pak)|*.zip;*.7z;*.rar;*.pak;*.utoc;*.ucas;*.asi|Все файлы|*.*')
    $last = Get-LastImportDir
    if ($last) { try { $dlg.InitialDirectory = $last } catch { } }
    if ($dlg.ShowDialog($script:Win)) {
        Set-LastImportDir (Split-Path -Parent $dlg.FileNames[0])
        Invoke-ImportPaths $dlg.FileNames
    }
}

function Invoke-AddFolder {
    $selected = $null
    try {
        $fb = New-Object System.Windows.Forms.FolderBrowserDialog
        $fb.Description = (T 'Выбери папку с модом (например, папку SurvivalHUD — ту, которую обычно кидают в ~mods целиком)')
        $fb.ShowNewFolderButton = $false
        $last = Get-LastImportDir
        if ($last) { $fb.SelectedPath = $last }
        $owner = $null
        try {
            $owner = New-Object System.Windows.Forms.NativeWindow
            $owner.AssignHandle((New-Object System.Windows.Interop.WindowInteropHelper($script:Win)).Handle)
        } catch { $owner = $null }
        if ($owner) { $res = $fb.ShowDialog($owner); $owner.ReleaseHandle() } else { $res = $fb.ShowDialog() }
        if ($res -eq [System.Windows.Forms.DialogResult]::OK) { $selected = $fb.SelectedPath }
    } catch { Show-Error (T 'Не удалось открыть выбор папки. Просто перетащи папку с модом в окно менеджера.'); return }
    if ($selected) {
        Set-LastImportDir (Split-Path -Parent $selected)
        Invoke-ImportPaths @($selected)
    }
}

function Invoke-ConfirmUpdate($info) {
    $busyText = $script:Ui.TxtBusy.Text
    Hide-Busy
    $files = (@($info.Files | Select-Object -First 4) -join ', ')
    if (@($info.Files).Count -gt 4) { $files += ((T ' и ещё ') + (@($info.Files).Count - 4)) }
    $owner = (@($info.Owners | ForEach-Object { '«' + $_ + '»' }) -join ', ')
    if ($info.Similar -or -not $owner) {
        $title = (T 'Обновить мод?')
        $text = ((T 'Похоже, это новая версия мода ') + $(if ($owner) { $owner } else { '«' + $info.ModName + '»' }) + (T ': файлы с такими же именами уже установлены —') + "`n" + $files + "`n`n" + (T 'Заменить их новыми? Старые файлы сохранятся в резервной копии.'))
        $tone = 'normal'; $primary = (T 'Обновить')
    } else {
        $title = (T 'Внимание, сталкер!')
        $text = ((T 'Файлы мода «') + $info.ModName + (T '» называются так же, как файлы уже установленного мода ') + $owner + ':' + "`n" + $files + "`n`n" + (T 'Названия модов не похожи — возможно, это ДРУГОЙ мод. Если заменить, ') + $owner + (T ' перестанет работать (его файлы уйдут в резервную копию).'))
        $tone = 'warning'; $primary = (T 'Заменить')
    }
    if ($info.Multi) { $buttons = @($primary, (T 'Пропустить этот мод'), (T 'Отменить всё')); $map = @('replace', 'skip', 'all'); $di = @(2) }
    else { $buttons = @($primary, (T 'Отмена')); $map = @('replace', 'skip'); $di = @() }
    $r = Show-Dialog -Title $title -Text $text -Buttons $buttons -Tone $tone -DangerIndex $di -Width 600
    $ans = 'skip'
    if ($r.Button -ge 0) { $ans = $map[$r.Button] }
    if ($ans -eq 'replace') { Show-Busy $busyText }
    return $ans
}

function Invoke-ConfirmConflict($info) {
    $busyText = $script:Ui.TxtBusy.Text
    Hide-Busy
    $lines = @()
    foreach ($c in @($info.Conflicts | Select-Object -First 6)) {
        $who = $(switch ($c.Winner) { 'new' { (T 'сработает новый мод') } 'old' { ((T 'сработает «{0}»') -f $c.Name) } default { (T 'часть файлов из одного, часть из другого') } })
        $sample = (@($c.Sample) -join ', ')
        if ($c.Count -gt @($c.Sample).Count) { $sample += ' …' }
        $line = ('•  «' + $c.Name + '» — ' + $c.Count + ' ' + (Get-Plural $c.Count 'общий файл' 'общих файла' 'общих файлов') + ' (' + $sample + ')')
        if ($c.Enabled) { $line += ((T '. Если включить оба: ') + $who + '.') } else { $line += (T '. Этот мод сейчас выключен.') }
        $lines += $line
    }
    if (@($info.Conflicts).Count -gt 6) { $lines += ((T '…и ещё ') + (@($info.Conflicts).Count - 6)) }
    $text = ('«' + $info.ModName + (T '» меняет те же файлы игры, что и уже установленные моды:') + "`n`n" + ($lines -join "`n") + "`n`n" + (T 'В общих файлах работает только один мод — тот, что загружается позже. Можно установить новый мод выключенным и потом решить, какой из них оставить.'))
    if ($info.Multi) { $buttons = @((T 'Установить'), (T 'Установить выключенным'), (T 'Пропустить'), (T 'Отменить всё')); $map = @('install', 'disabled', 'skip', 'all'); $di = @(3) }
    else { $buttons = @((T 'Установить'), (T 'Установить выключенным'), (T 'Отмена')); $map = @('install', 'disabled', 'skip'); $di = @() }
    $r = Show-Dialog -Title (T 'Внимание, сталкер! Возможен конфликт') -Text $text -Buttons $buttons -Tone 'warning' -DangerIndex $di -Width 660
    $ans = 'skip'
    if ($r.Button -ge 0) { $ans = $map[$r.Button] }
    if ($ans -eq 'install' -or $ans -eq 'disabled') { Show-Busy $busyText }
    return $ans
}

function Invoke-ChooseVariants($groups, [string]$modName, $multi = $false) {
    $items = @()
    foreach ($g in @($groups)) {
        $files = @($g.Files)
        $sub = (@($files | Select-Object -First 4) -join ', ')
        if ($files.Count -gt 4) { $sub += ((T ' и ещё ') + ($files.Count - 4)) }
        $label = $g.Label
        if (-not $label) { $label = (T '(корень архива)') }
        if ($g.Note) { $sub += ("`n" + (T 'Пересекается с: ') + $g.Note) }
        $items += @{ Id = $g.Id; Label = $label; Sub = $sub; Checked = [bool]$g.Checked }
    }
    $buttons = @((T 'Установить'), (T 'Отмена'))
    $di = @()
    if ($multi) { $buttons = @((T 'Установить'), (T 'Пропустить этот мод'), (T 'Отменить всё')); $di = @(2) }
    $busyText = $script:Ui.TxtBusy.Text
    Hide-Busy
    while ($true) {
        $r = Show-Dialog -Title ((T 'В «{0}» есть варианты на выбор') -f $modName) -Text (T 'Некоторые части архива меняют одни и те же файлы игры — значит, это взаимоисключающие варианты (например, x2 / x5). Менеджер уже отметил по одному из каждого набора и всё остальное; поменяй выбор, если нужно.') -Items $items -Buttons $buttons -DangerIndex $di -Width 600
        if ($multi -and $r.Button -eq 2) { return @('__ALL__') }
        if ($r.Button -ne 0) { return @() }
        if ($r.Checked.Count -gt 0) { Show-Busy $busyText; return @($r.Checked) }
    }
}

function Invoke-OpenInExplorer([string]$abs) {
    if (-not $abs) { return }
    if (Test-Path -LiteralPath $abs -PathType Leaf) { [void](Start-ProcessSafe 'explorer.exe' ('/select,"' + $abs + '"')) }
    elseif (Test-Path -LiteralPath $abs -PathType Container) { [void](Start-ProcessSafe 'explorer.exe' ('"' + $abs + '"')) }
    else { Show-Error ((T 'Путь не найден: ') + $abs) }
}

function Invoke-ModFolder {
    $m = Get-ModById $script:DetailId
    if (-not $m) { return }
    $rt = $script:RT[$m.Id]
    foreach ($u in $rt.Units) {
        if ($u.Kind -eq 'ue4ss') { Invoke-OpenInExplorer (Get-Abs $u.Dir); return }
        foreach ($f in $u.Files) { Invoke-OpenInExplorer (Get-Abs $f.DiskRel); return }
    }
}

function Invoke-MakeMain {
    $m = Get-ModById $script:DetailId
    if (-not $m) { return }
    $ok = Confirm-Action (T 'Сделать мод главным?') ((T 'Игра загружает моды по алфавиту и по номеру в конце имени файла — побеждает тот, что грузится позже.') + "`n`n" + (T 'Менеджер переименует файлы «') + $m.Name + (T '» (например, Mod_P.pak → Mod_2_P.pak), и в общих файлах сработает именно он. Сами файлы не меняются.')) (T 'Сделать главным')
    if (-not $ok) { return }
    $n = Set-ModTopPriority $m
    Refresh-All
    Show-Toast ('«' + $m.Name + (T '» теперь загружается позже конфликтующих модов'))
}

function Invoke-CategoryMenu {
    $m = Get-ModById $script:DetailId
    if (-not $m) { return }
    $rt = $script:RT[$m.Id]
    $menu = New-Menu
    Add-MenuItem $menu ((T 'Автоматически (') + (T $rt.AutoCategory) + ')') {
        $mm = Get-ModById $script:DetailId
        $mm.CategoryAuto = $true; $mm.Category = ''
        Save-Db; Update-Runtime; Refresh-All
    }
    Add-MenuSep $menu
    foreach ($c in $script:Categories) {
        Add-MenuItem $menu (T $c) {
            $mm = Get-ModById $script:DetailId
            $mm.CategoryAuto = $false; $mm.Category = [string]$script:MenuData
            Save-Db; Update-Runtime; Refresh-All
        } $true $c
    }
    Open-Menu $menu $script:Ui.DCategory
}

function Invoke-SortMenu {
    $menu = New-Menu
    foreach ($k in $script:SortNames.Keys) {
        $label = (T $script:SortNames[$k])
        if ($script:Db.Settings.Sort -eq $k) { $label = '•  ' + $label } else { $label = '    ' + $label }
        Add-MenuItem $menu $label {
            $script:Db.Settings.Sort = [string]$script:MenuData
            Save-Db
            $script:Ui.BtnSort.Content = (T $script:SortNames[$script:Db.Settings.Sort])
            Update-List
        } $true $k
    }
    Open-Menu $menu $script:Ui.BtnSort
}

function Invoke-ProfilesMenu {
    $menu = New-Menu
    $has = ($script:Db.Mods.Count -gt 0)
    Add-MenuItem $menu (T 'Сохранить текущий набор…') {
        $r = Show-Dialog -Title (T 'Сохранить набор модов') -Text (T 'Запомню, какие моды сейчас включены. Потом можно вернуться к этому набору в один клик.') -InputText ((T 'Набор ') + (Get-Date -Format 'dd.MM HH:mm')) -Buttons @((T 'Сохранить'), (T 'Отмена'))
        if ($r.Button -eq 0 -and $r.Text.Trim()) { Save-Profile $r.Text.Trim(); Show-Toast ((T 'Набор сохранён: ') + $r.Text.Trim()) }
    } $has
    $profiles = @($script:Db.Profiles)
    if ($profiles.Count -gt 0) {
        Add-MenuSep $menu
        foreach ($p in $profiles) {
            Add-MenuItem $menu ((T 'Включить «') + $p.Name + '»  (' + @($p.On).Count + ')') {
                $p2 = $script:MenuData
                Show-Busy ((T 'Применяю набор «') + $p2.Name + '»…')
                $errs = @()
                try { $errs = @(Apply-Profile $p2) } finally { Hide-Busy }
                Refresh-All
                if ($errs.Count -gt 0) { Show-Error ($errs -join "`n`n") } else { Show-Toast ((T 'Набор включён: ') + $p2.Name) }
            } $true $p
        }
    }
    Add-MenuSep $menu
    Add-MenuItem $menu (T 'Выключить все моды (чистая игра)') {
        if (-not (Confirm-Action (T 'Выключить все моды?') (T 'Текущий набор сохранится как «Перед отключением», чтобы вернуть всё одним кликом.') (T 'Выключить все'))) { return }
        Save-Profile (T 'Перед отключением')
        Show-Busy (T 'Выключаю моды…')
        $errs = @()
        try { $errs = @(Set-ModsState $script:Db.Mods $false) } finally { Hide-Busy }
        Refresh-All
        if ($errs.Count -gt 0) { Show-Error ($errs -join "`n`n") } else { Show-Toast (T 'Все моды выключены') }
    } $has
    Add-MenuItem $menu (T 'Включить все моды') {
        Show-Busy (T 'Включаю моды…')
        $errs = @()
        try { $errs = @(Set-ModsState $script:Db.Mods $true) } finally { Hide-Busy }
        Refresh-All
        if ($errs.Count -gt 0) { Show-Error ($errs -join "`n`n") } else { Show-Toast (T 'Все моды включены') }
    } $has
    if ($profiles.Count -gt 0) {
        Add-MenuSep $menu
        Add-MenuItem $menu (T 'Удалить наборы…') {
            $items = @($script:Db.Profiles | ForEach-Object { @{ Id = $_.Name; Label = $_.Name; Sub = ((T 'модов: ') + @($_.On).Count); Checked = $false } })
            $r = Show-Dialog -Title (T 'Удалить наборы') -Text (T 'Отметь наборы, которые больше не нужны. Сами моды не трогаю.') -Items $items -Buttons @((T 'Удалить'), (T 'Отмена')) -Danger
            if ($r.Button -eq 0) { foreach ($n in $r.Checked) { Remove-Profile ([string]$n) }; if ($r.Checked.Count -gt 0) { Show-Toast (T 'Наборы удалены') } }
        }
    }
    Open-Menu $menu $script:Ui.BtnProfiles
}

function Get-GameConfigDir {
    $base = Join-Path ([string]$env:LOCALAPPDATA) (To-Native 'Stalker2\Saved')
    if (Test-Dir $base) { return $base }
    return $null
}

function Invoke-MoreMenu {
    $menu = New-Menu
    $hasGame = [bool]$script:Game
    Add-MenuItem $menu (T 'Пересканировать (F5)') { Show-Busy (T 'Читаю моды…'); try { Sync-Db } finally { Hide-Busy }; Refresh-All; Show-Toast (T 'Список обновлён') } $hasGame
    Add-MenuItem $menu (T 'Найти части одного мода…') { Invoke-MergeSuggestions -Manual } ($hasGame -and $script:Game.Writable)
    Add-MenuSep $menu
    Add-MenuItem $menu (T 'Открыть папку ~mods') {
        $p = Get-Abs $script:Game.ModsRel
        Ensure-Dir $p
        Invoke-OpenInExplorer $p
    } $hasGame
    Add-MenuItem $menu (T 'Открыть папку игры') { Invoke-OpenInExplorer $script:Game.Root } $hasGame
    $cfg = Get-GameConfigDir
    Add-MenuItem $menu (T 'Открыть настройки и сохранения игры') { Invoke-OpenInExplorer (Get-GameConfigDir) } ([bool]$cfg)
    Add-MenuSep $menu
    Add-MenuItem $menu (T 'Резервная копия всех модов…') {
        $size = Get-BackupSize
        if (-not (Confirm-Action (T 'Сделать резервную копию?') ((T 'Скопирую папки ~mods, LogicMods и моды UE4SS (') + (Format-Size $size) + (T ') в папку резервных копий менеджера.')) (T 'Скопировать'))) { return }
        Show-Busy (T 'Копирую моды…')
        $d = $null
        try { $d = New-FullBackup } finally { Hide-Busy }
        Show-Toast (T 'Резервная копия готова')
        if (Confirm-Action (T 'Готово') ((T 'Копия лежит здесь:') + "`n" + $d) (T 'Открыть папку') (T 'Закрыть')) { Invoke-OpenInExplorer $d }
    } $hasGame
    Add-MenuItem $menu (T 'Открыть папку резервных копий') { Ensure-Dir $script:BackupRoot; Invoke-OpenInExplorer $script:BackupRoot }
    Add-MenuSep $menu
    if ($script:Game -and -not $script:Game.Writable) {
        Add-MenuItem $menu (T 'Перезапустить от имени администратора') { Restart-AsAdmin }
    }
    Add-MenuItem $menu (T 'Указать папку игры…') { Invoke-ChooseGame }
    Add-MenuItem $menu (T 'Найти игру автоматически') { [void](Invoke-AutoFind) }
    Add-MenuSep $menu
    Add-MenuItem $menu (T 'Как это работает') { Show-Help }
    Open-Menu $menu $script:Ui.BtnMore
}

function Show-Help {
    $t = @(
        (T 'ВКЛ / ВЫКЛ. Выключенный мод никуда не пропадает: к его файлам просто дописывается .disabled, и игра их не видит. Включение возвращает имя обратно.'),
        '',
        (T 'ЧТО МЕНЯЕТ. Менеджер заглядывает внутрь .pak / .utoc и по путям файлов определяет, что правит мод: оружие, торговлю, лут, погоду и т.д.'),
        '',
        (T 'КОНФЛИКТЫ. Если два мода содержат один и тот же файл игры, сработает только один — тот, что грузится позже (по алфавиту и по номеру _N_P в конце имени). Кнопка «Сделать главным» меняет порядок.'),
        '',
        (T 'УСТАНОВКА. Перетащи архив в окно: .pak попадут в ~mods, скрипты UE4SS — в ue4ss\Mods, .asi — к exe игры. «Папочные» моды (например SurvivalHUD) кладутся в ~mods целиком, как в инструкции автора. Если в архиве есть взаимоисключающие варианты, менеджер спросит, какой ставить.'),
        '',
        (T 'ЧАСТИ ОДНОГО МОДА. Если мод состоит из нескольких файлов (например …-NewContent и …-OverrideContent), он показывается одной строкой. Моды с почти одинаковыми названиями менеджер предложит объединить; объединить и разделить можно и вручную.'),
        '',
        (T 'УДАЛЕНИЕ. Файлы уходят в корзину Windows. При обновлении мода старые файлы сохраняются в резервной копии.'),
        '',
        (T 'ЯЗЫК. Переключатель RU / EN — вверху окна.'),
        '',
        ((T 'Данные менеджера: ') + $script:DataRoot)
    ) -join "`n"
    [void](Show-Dialog -Title (T 'Как это работает') -Text $t -Buttons @((T 'Понятно')) -Width 600)
}

function Invoke-DeleteMods($mods) {
    $mods = @($mods)
    if ($mods.Count -eq 0) { return }
    $names = (@($mods | Select-Object -First 5 | ForEach-Object { '«' + $_.Name + '»' }) -join ', ')
    if ($mods.Count -gt 5) { $names += (T ' и др.') }
    $ok = Confirm-Action (T 'Удалить мод?') ((T 'Удалить ') + $names + "?`n`n" + (T 'Файлы уйдут в корзину Windows — при необходимости их можно восстановить.')) (T 'Удалить') (T 'Отмена') -Danger
    if (-not $ok) { return }
    $script:DetailId = $null
    foreach ($m in $mods) { [void](Remove-Mod $m) }
    Refresh-All
    Show-Toast ((T 'Удалено: ') + $names)
}

# ---------------------------------------------------------------- окно

function Start-App {
    Initialize-Wpf
    # окно пересоздаётся при смене языка: так все надписи гарантированно меняются
    do {
        $script:RestartUi = $false
        Show-MainWindow
    } while ($script:RestartUi)
}

function Switch-Lang([string]$lang) {
    if ($lang -eq $script:Lang -or $script:Busy -or $script:Working) { return }
    Save-DetailFields
    $script:ReselectId = $script:DetailId
    if ($script:Win.WindowState -ne 'Maximized') { $script:RestartBounds = @{ Left = $script:Win.Left; Top = $script:Win.Top } }
    Set-Lang $lang
    $script:RestartUi = $true
    $script:Win.Close()
}

function Show-MainWindow {
    $script:DetailId = $null
    $script:Win = New-XamlObject $script:MainXaml
    $win = $script:Win
    $names = @('BtnGamePath', 'GameDot', 'TxtGamePath', 'BtnAdd', 'BtnMore', 'BtnPlay', 'TxtStats', 'PnlFilters', 'TxtCatsHeader', 'PnlCats',
        'TxtSearch', 'TxtSearchHint', 'BtnSort', 'BtnProfiles', 'LstMods', 'PnlEmpty', 'TxtEmptyTitle', 'TxtEmptyText', 'BtnEmptyAction',
        'ScrDetails', 'PnlDetails', 'DName', 'DMeta', 'DSwitch', 'DStateTitle', 'DStateText', 'DFolder', 'DWarnBox', 'DWarn', 'DDesc', 'DDescHint',
        'DAreas', 'DAreasNote', 'DConfBlock', 'DConfHeader', 'DConflicts', 'DMakeMain', 'DFiles', 'DContentToggle', 'DContent', 'DCategory', 'DVersion',
        'DUrl', 'DOpenUrl', 'DSource', 'DNotes', 'DDelete', 'DRemoveEntry', 'DSplit', 'PnlMulti', 'TxtMultiTitle', 'MOn', 'MOff', 'MMerge', 'PnlNoSel',
        'TxtVersion', 'TxtStatus', 'Toast', 'TxtToast', 'DropOverlay', 'BusyOverlay', 'TxtBusy', 'WorkBar', 'BtnLangRu', 'BtnLangEn')
    foreach ($n in $names) {
        $el = $win.FindName($n)
        if ($null -eq $el) { throw ((T 'В разметке нет элемента ') + $n) }
        $script:Ui[$n] = $el
    }
    $ui = $script:Ui
    $ui.TxtVersion.Text = ('v' + $script:AppVersion + (T ' · работает локально, без Steam и интернета'))
    if ($script:IsElevated) {
        $ui.TxtVersion.Text = ('v' + $script:AppVersion + (T ' · режим администратора'))
        $ui.BtnAdd.ToolTip = (T 'Установить мод из архива (.zip, .7z, .rar) или .pak. В режиме администратора Windows не даёт перетаскивать файлы из Проводника — пользуйся этой кнопкой.')
    }
    $icon = New-AppIcon
    if ($icon) { $win.Icon = $icon }
    try {
        $s = $script:Db.Settings
        if ($s.PSObject.Properties['Width'] -and [double]$s.Width -ge 1020) { $win.Width = [double]$s.Width }
        if ($s.PSObject.Properties['Height'] -and [double]$s.Height -ge 620) { $win.Height = [double]$s.Height }
        if ($s.PSObject.Properties['Maximized'] -and $s.Maximized) { $win.WindowState = 'Maximized' }
        # маленький экран или крупное масштабирование — ужимаем окно под рабочую область
        $wa = [System.Windows.SystemParameters]::WorkArea
        if ($wa.Width -gt 0 -and $win.Width -gt $wa.Width - 20) { $win.Width = [Math]::Max(900, $wa.Width - 20); $win.MinWidth = [Math]::Min($win.MinWidth, $win.Width) }
        if ($wa.Height -gt 0 -and $win.Height -gt $wa.Height - 20) { $win.Height = [Math]::Max(560, $wa.Height - 20); $win.MinHeight = [Math]::Min($win.MinHeight, $win.Height) }
        if ($script:RestartBounds) {
            $win.WindowStartupLocation = 'Manual'
            $win.Left = [double]$script:RestartBounds.Left; $win.Top = [double]$script:RestartBounds.Top
        }
    } catch { }
    $script:RestartBounds = $null
    $ui.BtnLangRu.Tag = $(if ($script:Lang -eq 'ru') { 'active' } else { $null })
    $ui.BtnLangEn.Tag = $(if ($script:Lang -eq 'en') { 'active' } else { $null })
    if (-not $script:SortNames.Contains([string]$script:Db.Settings.Sort)) { $script:Db.Settings.Sort = 'name' }
    $ui.BtnSort.Content = (T $script:SortNames[[string]$script:Db.Settings.Sort])

    $script:ToastTimer = New-Object Windows.Threading.DispatcherTimer
    $script:ToastTimer.Interval = [TimeSpan]::FromMilliseconds(2800)
    $script:ToastTimer.Add_Tick({ $script:ToastTimer.Stop(); $script:Ui.Toast.Visibility = 'Collapsed'; if (-not $script:Working) { try { Update-StatusLine } catch { } } })
    # следим, запущена ли игра: кнопка «Играть» и строка состояния обновляются сами
    $script:GameTimer = New-Object Windows.Threading.DispatcherTimer
    $script:GameTimer.Interval = [TimeSpan]::FromSeconds(2)
    $script:GameTimer.Add_Tick({
            try {
                $r = Test-GameRunning
                if ($r -ne $script:GameRunning) {
                    $script:GameRunning = $r
                    Update-PlayButton
                    if (-not $script:Working -and $script:Ui.Toast.Visibility -ne 'Visible') { Update-StatusLine }
                }
            } catch { }
        })
    $script:GameTimer.Start()
    $script:SearchTimer = New-Object Windows.Threading.DispatcherTimer
    $script:SearchTimer.Interval = [TimeSpan]::FromMilliseconds(220)
    $script:SearchTimer.Add_Tick({ $script:SearchTimer.Stop(); if ($script:Busy) { $script:SearchTimer.Start(); return }; Invoke-UiSafe { Update-List } })
    $script:DragTimer = New-Object Windows.Threading.DispatcherTimer
    $script:DragTimer.Interval = [TimeSpan]::FromMilliseconds(250)
    $script:DragTimer.Add_Tick({
            if (([datetime]::Now - $script:LastDragOver).TotalMilliseconds -gt 300) { $script:Ui.DropOverlay.Visibility = 'Collapsed'; $script:DragTimer.Stop() }
        })

    # --- верхняя панель
    $ui.BtnGamePath.Add_Click({ Invoke-UiSafe { Invoke-ChooseGame } })
    $ui.BtnAdd.Add_Click({ Invoke-UiSafe { Invoke-AddMenu $script:Ui.BtnAdd } })
    $ui.BtnMore.Add_Click({ Invoke-UiSafe { Invoke-MoreMenu } })
    $ui.BtnPlay.Add_Click({
            Invoke-UiSafe {
                Save-DetailFields
                if (Test-GameRunning) { Show-Toast (T 'Игра уже запущена'); return }
                Start-Game
                Show-Toast (T 'Запускаю игру… Удачной охоты, сталкер.')
                $script:GameRunning = $true
                Update-PlayButton
            }
        })
    $ui.BtnEmptyAction.Add_Click({
            Invoke-UiSafe {
                switch ([string]$script:Ui.BtnEmptyAction.Tag) {
                    'game' { if (-not (Invoke-AutoFind -Quiet)) { Invoke-ChooseGame } }
                    'add' { Invoke-AddMenu $script:Ui.BtnEmptyAction }
                    default { $script:Filter = 'all'; $script:Ui.TxtSearch.Text = ''; Update-Sidebar; Update-List }
                }
            }
        })
    $ui.BtnSort.Add_Click({ Invoke-UiSafe { Invoke-SortMenu } })
    $ui.BtnLangRu.Add_Click({ Invoke-UiSafe { Switch-Lang 'ru' } })
    $ui.BtnLangEn.Add_Click({ Invoke-UiSafe { Switch-Lang 'en' } })
    $ui.BtnProfiles.Add_Click({ Invoke-UiSafe { Invoke-ProfilesMenu } })

    # --- поиск
    $ui.TxtSearch.Add_TextChanged({
            $script:Ui.TxtSearchHint.Visibility = $(if ($script:Ui.TxtSearch.Text) { 'Collapsed' } else { 'Visible' })
            $script:SearchTimer.Stop(); $script:SearchTimer.Start()
        })

    # --- список
    $ui.LstMods.Add_SelectionChanged({
            if ($script:Refreshing) { return }
            Invoke-UiSafe { Save-DetailFields; Update-Details }
        })
    $toggleHandler = [System.Windows.RoutedEventHandler] {
        param($s, $e)
        $src = $e.OriginalSource
        if ($src -is [System.Windows.Controls.CheckBox]) {
            $id = [string]$src.Tag
            $e.Handled = $true
            Invoke-UiSafe { Request-Toggle @($id) }
        }
    }
    $ui.LstMods.AddHandler([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent, $toggleHandler)
    $ui.LstMods.Add_KeyDown({
            param($s, $e)
            if ($e.Key -eq 'Space') {
                $e.Handled = $true
                Invoke-UiSafe {
                    $sel = @(Get-SelectedMods)
                    if ($sel.Count -gt 0) { Request-Toggle @($sel | ForEach-Object { $_.Id }) }
                }
            } elseif ($e.Key -eq 'Delete') {
                $e.Handled = $true
                Invoke-UiSafe { Invoke-DeleteMods (Get-SelectedMods) }
            }
        })

    # --- панель деталей
    $ui.DSwitch.Add_Click({ Invoke-UiSafe { if ($script:DetailId) { Save-DetailFields; Request-Toggle @($script:DetailId) } } })
    $ui.DFolder.Add_Click({ Invoke-UiSafe { Invoke-ModFolder } })
    $ui.DMakeMain.Add_Click({ Invoke-UiSafe { Invoke-MakeMain } })
    $ui.DCategory.Add_Click({ Invoke-UiSafe { Invoke-CategoryMenu } })
    $ui.DContentToggle.Add_Click({ Invoke-UiSafe { $script:ContentShown = -not $script:ContentShown; Update-Details } })
    $ui.DOpenUrl.Add_Click({
            Invoke-UiSafe {
                $u = $script:Ui.DUrl.Text.Trim()
                if ($u -match '^(?i)https?://') { [void](Start-ProcessSafe $u) }
                elseif ($u) { Show-Error (T 'Ссылка должна начинаться с http:// или https://') }
            }
        })
    foreach ($tb in @($ui.DName, $ui.DDesc, $ui.DVersion, $ui.DUrl, $ui.DNotes)) {
        $tb.Add_LostKeyboardFocus({ Invoke-UiSafe { Save-DetailFields } })
    }
    $ui.DDesc.Add_TextChanged({ $script:Ui.DDescHint.Visibility = $(if ($script:Ui.DDesc.Text) { 'Collapsed' } else { 'Visible' }) })
    $ui.DName.Add_KeyDown({ param($s, $e) if ($e.Key -eq 'Return') { $e.Handled = $true; [void]$script:Ui.LstMods.Focus() } })
    $ui.DVersion.Add_KeyDown({ param($s, $e) if ($e.Key -eq 'Return') { $e.Handled = $true; [void]$script:Ui.LstMods.Focus() } })
    $ui.DUrl.Add_KeyDown({ param($s, $e) if ($e.Key -eq 'Return') { $e.Handled = $true; [void]$script:Ui.LstMods.Focus() } })
    $ui.DDelete.Add_Click({ Invoke-UiSafe { $m = Get-ModById $script:DetailId; if ($m) { Invoke-DeleteMods @($m) } } })
    $ui.DRemoveEntry.Add_Click({
            Invoke-UiSafe {
                $m = Get-ModById $script:DetailId
                if ($m -and (Confirm-Action (T 'Убрать из списка?') ((T 'Мод «') + $m.Name + (T '» исчезнет из списка. Файлов на диске у него уже нет.')) (T 'Убрать'))) {
                    $script:DetailId = $null; Remove-ModEntry $m; Refresh-All
                }
            }
        })
    $ui.DSplit.Add_Click({
            Invoke-UiSafe {
                $m = Get-ModById $script:DetailId
                if ($m -and (Confirm-Action (T 'Разделить мод?') (T 'Мод разделится на отдельные строки. Части одного мода (например …-NewContent и …-OverrideContent) останутся вместе. Файлы на диске не меняются, и менеджер больше не будет сам склеивать эти части.') (T 'Разделить'))) {
                    Save-DetailFields; Split-Mod $m; Refresh-All
                }
            }
        })
    $ui.MOn.Add_Click({ Invoke-UiSafe { Request-Toggle @(Get-SelectedMods | ForEach-Object { $_.Id }) $true } })
    $ui.MOff.Add_Click({ Invoke-UiSafe { Request-Toggle @(Get-SelectedMods | ForEach-Object { $_.Id }) $false } })
    $ui.MMerge.Add_Click({
            Invoke-UiSafe {
                $sel = @(Get-SelectedMods)
                if ($sel.Count -lt 2) { return }
                $r = Show-Dialog -Title (T 'Объединить моды') -Text (T 'Выбранные моды станут одной строкой и будут включаться и выключаться вместе. Как назвать?') -InputText $sel[0].Name -Buttons @((T 'Объединить'), (T 'Отмена'))
                if ($r.Button -ne 0) { return }
                $main = Merge-Mods $sel
                if ($r.Text.Trim()) { $main.Name = $r.Text.Trim(); $main.NameAuto = $false; Save-Db }
                $script:DetailId = $null
                Refresh-All
                Select-ModInList $main.Id
                Show-Toast ((T 'Объединено в «') + $main.Name + '»')
            }
        })

    # --- перетаскивание файлов
    $win.Add_PreviewDragOver({
            param($s, $e)
            if ($e.Data.GetDataPresent([Windows.DataFormats]::FileDrop)) {
                $e.Effects = [Windows.DragDropEffects]::Copy
                $script:LastDragOver = [datetime]::Now
                if ($script:Ui.DropOverlay.Visibility -ne 'Visible') { $script:Ui.DropOverlay.Visibility = 'Visible'; $script:DragTimer.Start() }
            } else { $e.Effects = [Windows.DragDropEffects]::None }
            $e.Handled = $true
        })
    $win.Add_PreviewDrop({
            param($s, $e)
            $script:Ui.DropOverlay.Visibility = 'Collapsed'
            if (-not $e.Data.GetDataPresent([Windows.DataFormats]::FileDrop)) { return }
            $e.Handled = $true
            if ($script:Busy) { return }
            $script:PendingDrop = @($e.Data.GetData([Windows.DataFormats]::FileDrop))
            # импорт запускаем после возврата из обработчика, чтобы не подвешивать Проводник
            [void]$script:Win.Dispatcher.BeginInvoke([Action] { Invoke-UiSafe { Invoke-ImportPaths $script:PendingDrop } }, [Windows.Threading.DispatcherPriority]::Background)
        })

    # --- клавиатура окна
    $win.Add_PreviewKeyDown({
            param($s, $e)
            if ($script:Busy -or $script:Working) { $e.Handled = $true; return }
            if ($e.Key -eq 'F5') { $e.Handled = $true; Invoke-UiSafe { Show-Busy (T 'Читаю моды…'); try { if ($script:Game) { Sync-Db } } finally { Hide-Busy }; Refresh-All } }
            elseif ($e.Key -eq 'F' -and ([Windows.Input.Keyboard]::Modifiers -band [Windows.Input.ModifierKeys]::Control)) { $e.Handled = $true; [void]$script:Ui.TxtSearch.Focus() }
        })

    $win.Add_SourceInitialized({ param($s, $e) Set-DarkTitleBar $s })
    # последняя линия обороны: любая необработанная ошибка в окне не должна его закрывать
    $win.Dispatcher.Add_UnhandledException({
            param($s, $e)
            $e.Handled = $true
            try {
                Hide-Busy
                Write-Log ('Необработанная ошибка: ' + $e.Exception.ToString())
                Show-Error ((Get-InnerException $e.Exception).Message)
            } catch { }
        })
    $win.Add_Closing({
            param($s, $e)
            if ($script:Busy -or $script:Working) { $e.Cancel = $true; return }
            try {
                Save-DetailFields
                $st = $script:Db.Settings
                $max = ($script:Win.WindowState -eq 'Maximized')
                $w = $script:Win.RestoreBounds.Width; $h = $script:Win.RestoreBounds.Height
                if (-not $max) { $w = $script:Win.ActualWidth; $h = $script:Win.ActualHeight }
                foreach ($kv in @(@('Width', [int]$w), @('Height', [int]$h), @('Maximized', $max))) {
                    if ($st.PSObject.Properties[$kv[0]]) { $st.($kv[0]) = $kv[1] } else { $st | Add-Member -NotePropertyName $kv[0] -NotePropertyValue $kv[1] }
                }
                Save-Db
            } catch { }
        })
    $win.Add_ContentRendered({
            Hide-Console
            Invoke-UiSafe {
                if ($script:Game -and $script:UiStarted) {
                    # окно пересоздано после смены языка: пересчитываем подписи, диск заново не читаем
                    Show-Busy (T 'Читаю моды…')
                    try { Update-Runtime } finally { Hide-Busy }
                    Refresh-All
                    if ($script:ReselectId) { Select-ModInList $script:ReselectId; $script:ReselectId = $null }
                    if (@($script:Ui.LstMods.ItemsSource).Count -gt 0 -and @($script:Ui.LstMods.SelectedItems).Count -eq 0) { $script:Ui.LstMods.SelectedIndex = 0 }
                } elseif ($script:Game) {
                    $script:UiStarted = $true
                    Show-Busy (T 'Читаю моды…')
                    try { Sync-Db } finally { Hide-Busy }
                    Refresh-All
                    if (@($script:Ui.LstMods.ItemsSource).Count -gt 0 -and @($script:Ui.LstMods.SelectedItems).Count -eq 0) { $script:Ui.LstMods.SelectedIndex = 0 }
                    Invoke-OfferAdmin
                    if ($script:Game.Writable) { Invoke-MergeSuggestions }
                } else {
                    $script:UiStarted = $true
                    Refresh-All
                    [void](Invoke-AutoFind -Quiet)
                }
            }
        })

    # колбэки ядра
    $script:PumpUi = { if ($script:Busy) { $script:Win.Dispatcher.Invoke([Action] {}, [Windows.Threading.DispatcherPriority]::Background) } }
    $script:ChooseVariants = { param($groups, $name, $multi) return @(Invoke-ChooseVariants $groups $name $multi) }
    $script:ConfirmUpdate = { param($info) return (Invoke-ConfirmUpdate $info) }
    $script:ConfirmConflict = { param($info) return (Invoke-ConfirmConflict $info) }

    $script:GameRunning = Test-GameRunning
    Update-GameHeader
    [void]$win.ShowDialog()
    foreach ($t in @($script:ToastTimer, $script:GameTimer, $script:SearchTimer, $script:DragTimer)) { try { $t.Stop() } catch { } }
}

# ================================================================ ЗАПУСК

if ($NoUi) { return }

try {
    Write-Log ('Запуск v' + $script:AppVersion + ', PowerShell ' + $PSVersionTable.PSVersion)
    if ($script:IsWin -and $env:SystemRoot) { try { Set-Location -LiteralPath $env:SystemRoot } catch { } }
    Load-Db
    if ($script:Db.GamePath) {
        $r = Resolve-GameRoot $script:Db.GamePath
        if ($r) {
            Set-Game $r
            if ($r -ne $script:Db.GamePath) { $script:Db.GamePath = $r; Save-Db }
        }
    }
    Start-App
} catch {
    $msg = $_.Exception.Message
    Write-Log ('КРИТИЧЕСКАЯ ОШИБКА: ' + $_.Exception.ToString() + ' @ ' + $_.InvocationInfo.PositionMessage)
    try { Add-Type -AssemblyName PresentationFramework } catch { }
    try {
        [System.Windows.MessageBox]::Show(((T 'Менеджер модов не смог запуститься:') + "`n`n" + $msg + "`n`n" + (T 'Подробности записаны в файл:') + "`n" + $script:LogPath), (T $script:AppTitle), 'OK', 'Error') | Out-Null
    } catch { Write-Host $msg }
    exit 1
}
