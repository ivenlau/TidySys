# encoding: utf-8
<#
.SYNOPSIS
    TidySys.ps1 —— 主目录瘦身工具
    将 $HOME / AppData 下占用大的目录迁移到 D 盘，并用 NTFS 目录联接(Junction)
    保持原路径继续可用：系统与应用仍访问 C 盘原路径，数据实际存储在 D 盘。

.DESCRIPTION
    迁移原理（以 C:\Users\admin\.codex 为例）：
        1. 复制 C:\Users\admin\.codex  ->  D:\Users\admin\.codex
        2. 校验文件数量与字节数一致
        3. 原目录改名留作备份（可选立即删除以释放空间）
        4. 在原路径创建目录联接 C:\Users\admin\.codex -> D:\Users\admin\.codex
        5. 通过联接做读写自检，失败自动回滚

    探测方式（逐层选择）：
        启动后先选择扫描范围——主目录 / AppData\Local / AppData\Roaming /
        AppData\LocalLow / ProgramData / Program Files / Program Files (x86)
        / 自定义路径（列出其子目录及其本身），随后只扫描该范围并按占用排序
        列出可迁移目录，输入编号进入迁移向导。运行中可按 s 换扫描范围、
        d 换数据盘、r 重扫当前范围。

    安全设计：
        - 系统关键目录自动排除（AppData 三兄弟本体、Packages、Microsoft\Windows
          系统缓存、开始菜单/Recent 等），不允许迁移
        - 只处理目录；目录联接对应用透明，无需修改任何软件配置
        - 复制->校验->改名备份->建联接->自检，任一步失败自动回滚，数据不丢
        - 删除联接使用 rmdir（只删联接本身）；清理大目录使用 robocopy 镜像清空，
          绝不对联接做递归删除（否则会删掉 D 盘真实数据）
        - 兼容 Windows PowerShell 5.1 与 PowerShell 7+，无需第三方依赖

.NOTES
    用法：
        powershell -ExecutionPolicy Bypass -File .\TidySys.ps1          # 交互迁移
        powershell -ExecutionPolicy Bypass -File .\TidySys.ps1 -SelfTest # 自检
        pwsh -File .\TidySys.ps1 -TargetDrive E                          # 迁到 E 盘
    界面风格参考 ConsoleToolkit（脚本同目录优先，其次已安装模块，均无则使用内置回退界面）
#>
[CmdletBinding()]
param(
    # 数据迁移到的目标盘符（默认 D）
    [string]$TargetDrive = 'D',
    # 自检模式：用临时目录完整演练一遍迁移/回滚/清理流程
    [switch]$SelfTest
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

# ==================== 全局配置 ====================

$script:TargetDrive = $TargetDrive.Substring(0, 1).ToUpper()
$script:TargetDriveFromCli = $PSBoundParameters.ContainsKey('TargetDrive')
$script:ScriptDir   = Split-Path -Parent $PSCommandPath
$script:Results     = New-Object System.Collections.Generic.List[object]
$script:BackupSuffixPattern = '__TidySys_bak_'

# 禁止迁移的目录（正则，匹配完整路径；迁移这些会导致系统或应用异常）
$script:DenyPatterns = @(
    # AppData 三个本体
    '\\AppData$',
    '\\AppData\\(Local|Roaming|LocalLow)$',
    # 系统组件（UWP 包、系统缓存、临时目录：常被系统占用或随系统重建）
    '\\AppData\\Local\\Microsoft\\Windows($|\\)',
    '\\AppData\\Local\\Packages($|\\)',
    '\\AppData\\Local\\Temp($|\\)',
    '\\AppData\\(Roaming|LocalLow)\\Microsoft($|\\)',
    # 用户配置文件根目录下的系统壳目录
    '\\Users\\[^\\]+\\(Cookies|SendTo|Start Menu|Recent|Favorites|PrintHood|NetHood|Templates|Searches|Links|Contacts|AppData|OneDrive[^\\]*|Application Data|Local Settings)$',
    # 程序目录中的系统组件（高级模式）
    '\\WindowsApps($|\\)',
    '\\ModifiableWindowsApps($|\\)',
    '\\Windows Defender($|\\)',
    # 本工具自身的备份目录
    '__TidySys_bak_',
    '__ReduceHome_bak_'   # 遗留兼容：旧版（ReduceHome）迁移产生的备份目录
)

# ==================== 界面引导（ConsoleToolkit，找不到则内置回退） ====================

$script:UiModuleLoaded = $false
$localModule = Join-Path $PSScriptRoot 'ConsoleToolkit\ConsoleToolkit.psd1'
if ($PSScriptRoot -and (Test-Path -LiteralPath $localModule)) {
    try { Import-Module $localModule -Force -ErrorAction Stop; $script:UiModuleLoaded = $true } catch { }
}
if (-not $script:UiModuleLoaded) {
    $mod = Get-Module -ListAvailable -Name ConsoleToolkit -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($mod) {
        try { Import-Module $mod.Path -Force -ErrorAction Stop; $script:UiModuleLoaded = $true } catch { }
    }
}

if (-not $script:UiModuleLoaded) {
    # ---------- 内置回退界面（与 ConsoleToolkit 同名函数签名一致） ----------
    $script:FbHex    = @{ Primary = '#E3A44B'; Green = '#86B878'; Red = '#C6574B'; Taupe = '#A09B93' }
    $script:FbLegacy = @{ Primary = 'Yellow'; Green = 'Green'; Red = 'Red'; Taupe = 'DarkGray' }
    $script:FbRgb    = $null

    function Enable-RgbColor {
        if ($null -eq $script:FbRgb) {
            $script:FbRgb = $false
            try {
                if ($env:WT_SESSION -or $env:ConEmuANSI -eq 'ON' -or $env:COLORTERM -match 'truecolor|24bit' -or $Host.UI.SupportsVirtualTerminal) {
                    $script:FbRgb = $true
                }
            } catch { }
        }
        return $script:FbRgb
    }

    function Get-ColorHex {
        param([string]$Name = 'Primary')
        if ($script:FbHex.ContainsKey($Name)) { return $script:FbHex[$Name] }
        return $script:FbHex['Taupe']
    }

    function Write-ColorHost {
        param([string]$Text = '', [string]$fg = 'Taupe', [string]$bg = '', [switch]$NoNewline)
        if (Enable-RgbColor) {
            $esc = [string][char]27
            $pre = ''
            if ($fg -ne '') {
                $hex = Get-ColorHex $fg; $r = [Convert]::ToInt32($hex.Substring(1, 2), 16); $g = [Convert]::ToInt32($hex.Substring(3, 2), 16); $b = [Convert]::ToInt32($hex.Substring(5, 2), 16)
                $pre += $esc + "[38;2;$r;$g;$b" + 'm'
            }
            if ($bg -ne '') {
                $hex = Get-ColorHex $bg; $r = [Convert]::ToInt32($hex.Substring(1, 2), 16); $g = [Convert]::ToInt32($hex.Substring(3, 2), 16); $b = [Convert]::ToInt32($hex.Substring(5, 2), 16)
                $pre += $esc + "[48;2;$r;$g;$b" + 'm'
            }
            $out = $pre + $Text
            if ($pre -ne '') { $out += $esc + '[0m' }
            if ($NoNewline) { Write-Host $out -NoNewline } else { Write-Host $out }
        } else {
            $fc = 'Gray'; if ($script:FbLegacy.ContainsKey($fg)) { $fc = $script:FbLegacy[$fg] }
            if ($bg -ne '' -and $script:FbLegacy.ContainsKey($bg)) {
                if ($NoNewline) { Write-Host $Text -ForegroundColor $fc -BackgroundColor $script:FbLegacy[$bg] -NoNewline }
                else { Write-Host $Text -ForegroundColor $fc -BackgroundColor $script:FbLegacy[$bg] }
            } else {
                if ($NoNewline) { Write-Host $Text -ForegroundColor $fc -NoNewline }
                else { Write-Host $Text -ForegroundColor $fc }
            }
        }
    }

    function Format-RepeatChar {
        param([string]$Char = '-', [int]$Count = 1)
        if ($Count -le 0) { return '' }
        $sb = New-Object System.Text.StringBuilder
        for ($i = 0; $i -lt $Count; $i++) { [void]$sb.Append($Char) }
        return $sb.ToString()
    }

    function Get-DisplayWidth {
        param([string]$Text = '')
        $w = 0
        foreach ($c in $Text.ToCharArray()) {
            $cp = [int]$c
            if (($cp -ge 0x1100 -and $cp -le 0x115F) -or ($cp -ge 0x2E80 -and $cp -le 0xA4CF) -or
                ($cp -ge 0xAC00 -and $cp -le 0xD7A3) -or ($cp -ge 0xF900 -and $cp -le 0xFAFF) -or
                ($cp -ge 0xFE30 -and $cp -le 0xFE4F) -or ($cp -ge 0xFF00 -and $cp -le 0xFF60) -or
                ($cp -ge 0xFFE0 -and $cp -le 0xFFE6)) { $w += 2 } else { $w += 1 }
        }
        return $w
    }

    function Format-Pad {
        param([string]$Text = '', [int]$Width = 10, [string]$Align = 'Left')
        $pad = [Math]::Max(0, $Width - (Get-DisplayWidth $Text))
        switch ($Align.ToLower()) {
            'center' { $left = [int][Math]::Floor($pad / 2); return (Format-RepeatChar ' ' $left) + $Text + (Format-RepeatChar ' ' ($pad - $left)) }
            'right'  { return (Format-RepeatChar ' ' $pad) + $Text }
            default  { return $Text + (Format-RepeatChar ' ' $pad) }
        }
    }

    function Initialize-UiConsole {
        param([switch]$ClearHost)
        try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
        if ($ClearHost) { Clear-Host }
    }

    function Log {
        param([string]$Message = '', [string]$level = 'INFO')
        Write-ColorHost ('  [' + (Get-Date -Format 'HH:mm:ss') + ']') -fg 'Taupe' -NoNewline
        Write-ColorHost (' [' + $level + '] ') -fg 'Primary' -NoNewline
        Write-ColorHost $Message -fg 'Taupe'
    }
    function Debug   { param([string]$Message = '') Log $Message -level 'DEBUG' }
    function Success { param([string]$Message = '') Write-ColorHost ('  √ ' + $Message) -fg 'Green' }
    function Warning { param([string]$Message = '') Write-ColorHost ('  ▲ ' + $Message) -fg 'Primary' }
    function Error   { param([string]$Message = '') Write-ColorHost ('  × ' + $Message) -fg 'Red' }

    function Write-Section {
        param([string]$title = '')
        Write-Host ''
        $fill = 52 - (Get-DisplayWidth $title)
        if ($fill -lt 4) { $fill = 4 }
        Write-ColorHost ('  ━━ ' + $title + ' ') -fg 'Primary' -NoNewline
        Write-ColorHost (Format-RepeatChar '━' $fill) -fg 'Taupe'
    }

    function Write-Separator {
        param([string]$label = '', [int]$width = 60)
        Write-Host ''
        if ($label -ne '') {
            $fill = $width - (Get-DisplayWidth $label) - 6
            if ($fill -lt 2) { $fill = 2 }
            Write-ColorHost ('  ─── ' + $label + ' ') -fg 'Taupe' -NoNewline
            Write-ColorHost (Format-RepeatChar '─' $fill) -fg 'Taupe'
        } else {
            Write-ColorHost ('  ' + (Format-RepeatChar '─' $width)) -fg 'Taupe'
        }
    }

    function Write-Box {
        param([string]$title = '', [string[]]$lines = @())
        $inner = 0
        foreach ($l in $lines) { $w = Get-DisplayWidth $l; if ($w -gt $inner) { $inner = $w } }
        if ($title -ne '') { $tw = (Get-DisplayWidth $title) + 4; if ($tw -gt $inner) { $inner = $tw } }
        if ($title -ne '') {
            Write-ColorHost ('  ┌─ ' + $title + ' ' + (Format-RepeatChar '─' ([Math]::Max(1, $inner - (Get-DisplayWidth $title) - 1))) + '┐') -fg 'Taupe'
        } else {
            Write-ColorHost ('  ┌' + (Format-RepeatChar '─' ($inner + 2)) + '┐') -fg 'Taupe'
        }
        foreach ($l in $lines) {
            Write-ColorHost '  │ ' -fg 'Taupe' -NoNewline
            Write-ColorHost (Format-Pad $l $inner) -fg 'Taupe' -NoNewline
            Write-ColorHost ' │' -fg 'Taupe'
        }
        Write-ColorHost ('  └' + (Format-RepeatChar '─' ($inner + 2)) + '┘') -fg 'Taupe'
    }

    function Write-Alert {
        param([string]$message = '', [string]$type = 'INFO')
        $badge = @{ INFO = ' 信息 '; WARNING = ' 警告 '; SUCCESS = ' 完成 '; ERROR = ' 错误 ' }
        $color = @{ INFO = 'Primary'; WARNING = 'Primary'; SUCCESS = 'Green'; ERROR = 'Red' }
        $tag = ' 信息 '
        if ($badge.ContainsKey($type)) { $tag = $badge[$type] }
        $col = 'Primary'
        if ($color.ContainsKey($type)) { $col = $color[$type] }
        Write-Host '  ' -NoNewline
        Write-ColorHost $tag -fg 'Taupe' -bg $col -NoNewline
        Write-ColorHost (' ' + $message) -fg $col
    }

    function Write-KeyValue {
        param([string]$key = '', [string]$value = '')
        Write-Host '  ' -NoNewline
        Write-ColorHost (Format-Pad $key 12) -fg 'Primary' -NoNewline
        Write-ColorHost ('：' + $value) -fg 'Taupe'
    }

    function Write-Bullet {
        param([string]$message = '', [string]$icon = '•', [string]$iconColor = 'Taupe', [string]$color = 'Taupe')
        Write-Host '  ' -NoNewline
        Write-ColorHost ($icon + ' ') -fg $iconColor -NoNewline
        Write-ColorHost $message -fg $color
    }

    function Write-Step {
        param([int]$current = 1, [int]$total = 1, [string]$message = '')
        Write-Host '  ' -NoNewline
        Write-ColorHost ('[' + $current + '/' + $total + '] ') -fg 'Primary' -NoNewline
        Write-ColorHost $message -fg 'Taupe'
    }

    function Write-ProgressCustom {
        param([string]$message = '', [int]$percent = 0, [string]$color = 'Primary')
        if ($percent -gt 100) { $percent = 100 }
        if ($percent -lt 0) { $percent = 0 }
        $filled = [int]($percent / 5)
        $bar = (Format-RepeatChar '█' $filled) + (Format-RepeatChar '░' (20 - $filled))
        $line = '  [' + $bar + '] ' + (Format-Pad ([string]$percent + '%') 5 'Right') + ' ' + $message
        Write-ColorHost ($line + (Format-RepeatChar ' ' 8)) -fg $color -NoNewline
        if ($percent -ge 100) { Write-Host '' } else { Write-Host ([string][char]13) -NoNewline }
    }

    function Wait-Continue {
        param([string]$message = '按回车继续...')
        Read-Host ('  ' + $message) | Out-Null
    }

    function Exit-Program {
        param([string]$message = '按回车退出...', [int]$exitCode = 0)
        Wait-Continue $message
        exit $exitCode
    }
}

# ==================== 环境检测结果表（自绘表格，与 demo.ps1 同款） ====================

function Write-EnvTable {
    param([object[]]$rows)

    $wItem = 8
    $wStatus = 8
    foreach ($r in $rows) {
        $w = Get-DisplayWidth $r.Item
        if ($w -gt $wItem) { $wItem = $w }
        $w = Get-DisplayWidth ('√ ' + $r.Status)
        if ($w -gt $wStatus) { $wStatus = $w }
    }

    Write-Host '  ' -NoNewline
    Write-ColorHost (Format-Pad '检测项' $wItem) -fg 'Taupe' -NoNewline
    Write-ColorHost ('  ' + (Format-Pad '状态' $wStatus 'Center')) -fg 'Taupe' -NoNewline
    Write-ColorHost '  详情' -fg 'Taupe'
    Write-ColorHost ('  ' + (Format-RepeatChar '─' $wItem) + '  ' + (Format-RepeatChar '─' $wStatus) + '  ' + (Format-RepeatChar '─' 20)) -fg 'Taupe'

    foreach ($r in $rows) {
        switch ($r.Level) {
            'OK'    { $color = 'Green';   $icon = '√' }
            'WARN'  { $color = 'Primary'; $icon = '▲' }
            default { $color = 'Red';     $icon = '×' }
        }
        Write-Host '  ' -NoNewline
        Write-ColorHost (Format-Pad $r.Item $wItem) -fg 'Primary' -NoNewline
        Write-ColorHost ('  ' + (Format-Pad ('' + $icon + ' ' + $r.Status) $wStatus 'Center')) -fg $color -NoNewline
        Write-ColorHost ('  ' + $r.Detail) -fg 'Taupe'
    }
}

# ==================== 核心工具函数 ====================

function Format-Size {
    param([double]$Bytes = 0)
    if ($Bytes -ge 1GB) { return ('{0:N2} GB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N1} MB' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N0} KB' -f ($Bytes / 1KB)) }
    return ('{0:N0} B' -f $Bytes)
}

function Format-FixedWidth {
    # 定宽格式化：超宽截断加 …，不足补空格。
    # 进度条是单行 \r 重绘，消息必须定宽——否则上一条的长名字会拖影到下一条
    #（如上条 1234567、本条 321，显示成 3214567）
    param([string]$Text = '', [int]$Width = 56)
    if ($Width -lt 2) { $Width = 2 }
    if ((Get-DisplayWidth $Text) -gt $Width) {
        while ((Get-DisplayWidth $Text) -gt ($Width - 1) -and $Text.Length -gt 1) {
            $Text = $Text.Substring(0, $Text.Length - 1)
        }
        $Text = $Text + '…'
    }
    return (Format-Pad $Text $Width)
}

function Write-ScanProgress {
    # 进度显示统一入口：消息定宽，兼容 ConsoleToolkit（其消息字段只补空格不截断）与内置回退界面
    param([string]$Message = '', [double]$Percent = 0, [string]$Color = 'Primary')
    Write-ProgressCustom -message (Format-FixedWidth $Message 56) -percent $Percent -color $Color
}

function Test-IsAdmin {
    try {
        $id = [Security.Principal.WindowsIdentity]::GetCurrent()
        $p = New-Object Security.Principal.WindowsPrincipal($id)
        return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch { return $false }
}

function Test-ReparsePoint {
    param([string]$Path)
    try {
        $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        return (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)
    } catch { return $false }
}

function Get-JunctionTarget {
    # 解析目录联接的目标路径（PS 5.1 的 .Target 返回 String[]，需取首元素）；失败返回 ''
    param([string]$LinkPath)
    try {
        $item = Get-Item -LiteralPath $LinkPath -Force -ErrorAction Stop
        $t = $item.Target
        if ($null -ne $t) {
            $s = ''
            if ($t -is [System.Array]) { if ($t.Length -gt 0) { $s = [string]$t[0] } }
            else { $s = [string]$t }
            if (-not [string]::IsNullOrWhiteSpace($s)) { return $s.Trim() }
        }
    } catch { }
    try {
        $leaf = Split-Path $LinkPath -Leaf
        $parent = Split-Path $LinkPath -Parent
        $out = (cmd /c dir /al "$parent" 2>$null | Out-String)
        $pattern = '<JUNCTION>\s+' + [regex]::Escape($leaf) + '\s+\[(.+?)\]\s*$'
        $m = [regex]::Match($out, $pattern, [System.Text.RegularExpressions.RegexOptions]::Multiline)
        if ($m.Success) { return $m.Groups[1].Value.Trim() }
    } catch { }
    return ''
}

function Get-DirectorySizeInfo {
    param([string]$Path)
    $count = 0
    $bytes = 0.0
    try {
        $m = Get-ChildItem -LiteralPath $Path -Recurse -Force -File -ErrorAction SilentlyContinue |
             Measure-Object -Property Length -Sum
        $count = $m.Count
        if ($null -ne $m.Sum) { $bytes = [double]$m.Sum }
    } catch { }
    return New-Object PSObject -Property @{ Files = $count; Bytes = $bytes }
}

function Get-MirrorPath {
    # 映射规则：C:\Users\admin\.codex  ->  <目标盘>:\Users\admin\.codex
    param([string]$SourcePath)
    $rel = $SourcePath.Substring(2).TrimStart('\')
    return ('{0}:\{1}' -f $script:TargetDrive, $rel)
}

function Test-Denied {
    param([string]$Path)
    $p = $Path.TrimEnd('\')
    # 脚本自身所在目录及其祖先不可迁移（脚本/日志正在其中运行）
    if ($script:ScriptDir) {
        $sd = $script:ScriptDir.TrimEnd('\')
        if ($p -ieq $sd) { return $true }
        if ($sd.StartsWith($p + '\', [StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    foreach ($rule in $script:DenyPatterns) {
        if ($p -match $rule) { return $true }
    }
    return $false
}

function Start-Robocopy {
    # 统一入口：输出重定向到日志文件（robocopy 删除文件时的清单不受 /NFL /NDL 抑制，会污染界面）
    param([string]$ArgLine, [switch]$Wait)
    $script:RobocopyLog = Join-Path $env:TEMP 'TidySys_robocopy_last.log'
    $errLog = Join-Path $env:TEMP 'TidySys_robocopy_last.err'
    $p = Start-Process -FilePath 'robocopy.exe' -ArgumentList $ArgLine -NoNewWindow -PassThru `
        -RedirectStandardOutput $script:RobocopyLog -RedirectStandardError $errLog
    if ($Wait) { $p.WaitForExit() }
    return $p
}

function Invoke-Robocopy {
    param([string]$Source, [string]$Destination, [double]$TotalBytes = 0, [switch]$Mirror, [string]$Label = '复制中')
    $flags = '/E /COPY:DAT /XJ /R:2 /W:2 /MT:8 /NFL /NDL /NJH /NJS /NP /NS /NC'
    if ($Mirror) { $flags = '/MIR /COPY:DAT /XJ /R:2 /W:2 /MT:8 /NFL /NDL /NJH /NJS /NP /NS /NC' }
    $argLine = $flags + ' "' + $Source + '" "' + $Destination + '"'
    $proc = Start-Robocopy -ArgLine $argLine
    if ($TotalBytes -gt 200MB) {
        while (-not $proc.HasExited) {
            Start-Sleep -Seconds 5
            try {
                $dstInfo = Get-DirectorySizeInfo $Destination
                $pct = [int][Math]::Min(99, ($dstInfo.Bytes / $TotalBytes) * 100)
                Write-ScanProgress -Message $Label -Percent $pct
            } catch { }
        }
    } else {
        while (-not $proc.HasExited) { Start-Sleep -Milliseconds 400 }
    }
    Write-ScanProgress -Message $Label -Percent 100 -Color 'Green'
    return $proc.ExitCode
}

function New-Junction {
    # 在 LinkPath 创建目录联接指向 TargetPath（目录联接不需要管理员权限）
    param([string]$LinkPath, [string]$TargetPath)
    try {
        New-Item -ItemType Junction -Path $LinkPath -Target $TargetPath -ErrorAction Stop | Out-Null
    } catch {
        # 老版本 PowerShell 兼容：退回 cmd mklink /J
        cmd /c mklink /J "$LinkPath" "$TargetPath" | Out-Null
    }
    return (Test-ReparsePoint $LinkPath)
}

function Remove-Junction {
    # 安全要点：只能用 rmdir 删除联接本身。
    # 绝不能对联接做递归删除（如 Remove-Item -Recurse），那会穿透删掉 D 盘真实数据！
    param([string]$LinkPath)
    cmd /c rmdir "$LinkPath" | Out-Null
    return ($null -eq (Get-Item -LiteralPath $LinkPath -Force -ErrorAction SilentlyContinue))
}

function Remove-DirectoryPurge {
    # 长路径安全地清空并删除一个【真实目录】（禁止对联接使用）
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $true }
    if (Test-ReparsePoint $Path) { return $false }
    $empty = Join-Path $env:TEMP 'TidySys_empty_dir'
    if (-not (Test-Path -LiteralPath $empty)) { New-Item -ItemType Directory -Path $empty -Force | Out-Null }
    $argLine = '/MIR "' + $empty + '" "' + $Path + '" /R:1 /W:1 /NFL /NDL /NJH /NJS /NP /NS /NC'
    Start-Robocopy -ArgLine $argLine -Wait | Out-Null
    cmd /c rd /s /q "$Path" 2>$null | Out-Null
    return ($null -eq (Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue))
}

# ==================== 目标盘选择 ====================

function Get-DataDriveList {
    # 枚举本地盘：只有 NTFS 支持目录联接（Junction），网络盘/非 NTFS 不可作目标
    $list = New-Object System.Collections.Generic.List[object]
    foreach ($d in [System.IO.DriveInfo]::GetDrives()) {
        $item = New-Object PSObject -Property @{
            Letter = ''; Label = ''; Format = ''; DriveType = ''
            IsReady = $false; FreeBytes = 0.0; TotalBytes = 0.0
            Eligible = $false; Reason = ''
        }
        $item.Letter = $d.Name.Substring(0, 1)
        $item.DriveType = [string]$d.DriveType
        try {
            if ($d.IsReady) {
                $item.IsReady = $true
                $item.Label = $d.VolumeLabel
                $item.Format = $d.DriveFormat
                $item.FreeBytes = [double]$d.AvailableFreeSpace
                $item.TotalBytes = [double]$d.TotalSize
            }
        } catch { }

        $isFixed = ($d.DriveType -eq [System.IO.DriveType]::Fixed)
        $isRemovable = ($d.DriveType -eq [System.IO.DriveType]::Removable)
        if ($item.Letter -eq 'C') { $item.Reason = '源盘（存放原数据），不可作目标' }
        elseif (-not $item.IsReady) { $item.Reason = '未就绪' }
        elseif ($item.Format -ne 'NTFS') { $item.Reason = ('不支持联接（' + $item.Format + '）') }
        elseif (-not ($isFixed -or $isRemovable)) { $item.Reason = '非本地盘，不可作联接目标' }
        elseif ($isRemovable) { $item.Eligible = $true; $item.Reason = '⚠ 可移动盘，盘符可能漂移' }
        else { $item.Eligible = $true; $item.Reason = '推荐' }
        $list.Add($item)
    }
    return $list
}

function Select-DataDrive {
    # 交互选盘：返回盘符字母（大写）或 $null（取消）
    param([string]$Current = '')
    $drives = @(Get-DataDriveList)
    Write-Section -title '选择数据盘'
    Write-ColorHost '  目录联接仅支持 NTFS 本地盘；数据将存放于 <盘>:\ 下与 C 盘相同的路径' -fg 'Taupe'
    Write-Host ''
    $i = 0
    foreach ($d in $drives) {
        $i++
        $tag = ''
        if ($d.Letter -eq $Current) { $tag = '（当前）' }
        $label = $d.Label; if ($label -eq '') { $label = '(无卷标)' }
        $base = '[' + $i + '] ' + $d.Letter + ':  ' + (Format-Pad $label 14) + (Format-Pad $d.Format 8)
        if (-not $d.Eligible) {
            Write-Bullet -message ($base + '  ' + $d.Reason + $tag) -icon '×' -iconColor 'Red' -color 'Taupe'
        } elseif ($d.Reason -like '*可移动*') {
            Write-Bullet -message ($base + '  剩余 ' + (Format-Size $d.FreeBytes) + ' / ' + (Format-Size $d.TotalBytes) + '  ' + $d.Reason + $tag) -icon '▲' -iconColor 'Primary' -color 'Primary'
        } else {
            Write-Bullet -message ($base + '  剩余 ' + (Format-Size $d.FreeBytes) + ' / ' + (Format-Size $d.TotalBytes) + '  ' + $d.Reason + $tag) -icon '√' -iconColor 'Green' -color 'Green'
        }
    }
    $choice = Read-Host '  » 输入编号选择数据盘（回车保持当前）'
    $choice = $choice.Trim()
    if ($choice -eq '') { return $null }
    if ($choice -notmatch '^\d+$') { Warning '未识别的选择'; return $null }
    $idx = [int]$choice
    if ($idx -lt 1 -or $idx -gt $drives.Count) { Warning '编号超出范围'; return $null }
    $picked = $drives[$idx - 1]
    if (-not $picked.Eligible) { Warning ('该盘不可用：' + $picked.Reason); return $null }
    if ($picked.Reason -like '*可移动*') {
        $ok = Read-Host '  » 可移动盘盘符可能变化导致联接失效，确认选择？[y/N]'
        if ($ok -notmatch '^[Yy]') { return $null }
    }
    return $picked.Letter.ToUpper()
}

# ==================== 扫描范围选择（逐层第一步） ====================

function Select-ScanScope {
    # 选择要扫描的目录范围（只扫该范围，速度快）；返回 @{Path;Group;IncludeSelf}
    while ($true) {
        Write-Section -title '选择扫描范围'
        Write-ColorHost '  先选择要探测的目录范围，随后只扫描该范围并按占用列出可迁移目录' -fg 'Taupe'
        Write-Host ''
        Write-Bullet -message ('[1] ' + (Format-Pad '主目录' 20) + $env:USERPROFILE) -iconColor 'Green' -color 'Green'
        Write-Bullet -message ('[2] ' + (Format-Pad 'AppData\Local' 20) + '应用缓存和数据') -iconColor 'Green' -color 'Green'
        Write-Bullet -message ('[3] ' + (Format-Pad 'AppData\Roaming' 20) + '应用配置') -iconColor 'Green' -color 'Green'
        Write-Bullet -message ('[4] ' + (Format-Pad 'AppData\LocalLow' 20) + '低权限应用数据') -iconColor 'Green' -color 'Green'
        Write-Bullet -message ('[5] ' + (Format-Pad 'ProgramData' 20) + '程序共享数据（迁移需管理员）') -iconColor 'Primary' -color 'Primary'
        Write-Bullet -message ('[6] ' + (Format-Pad 'Program Files' 20) + '程序安装目录（迁移需管理员）') -iconColor 'Primary' -color 'Primary'
        Write-Bullet -message ('[7] ' + (Format-Pad 'Program Files (x86)' 20) + '32 位程序目录（迁移需管理员）') -iconColor 'Primary' -color 'Primary'
        Write-Bullet -message ('[8] ' + (Format-Pad '自定义路径…' 20) + '输入系统盘任意目录路径')
        $choice = Read-Host '  » 请选择要扫描的范围 [1]'
        $choice = $choice.Trim()
        if ($choice -eq '') { $choice = '1' }

        if ($choice -eq '8') {
            $p = Read-Host '  » 输入要扫描的目录路径（如 C:\Users\admin\.cache）'
            $p = $p.Trim().Trim('"')
            if (-not (Test-Path -LiteralPath $p -PathType Container)) { Warning ('目录不存在：' + $p); continue }
            $full = (Get-Item -LiteralPath $p -Force).FullName
            if ($full.Substring(0, 2).ToUpper() -eq ($script:TargetDrive + ':')) {
                Warning ('不能扫描数据盘（' + $script:TargetDrive + ':）上的目录——迁移目标不能与源相同'); continue
            }
            return @{ Path = $full; Group = '自定义'; IncludeSelf = $true }
        }

        $preset = $null
        switch ($choice) {
            '1' { $preset = @{ Path = $env:USERPROFILE;                                Group = '主目录';          IncludeSelf = $false } }
            '2' { $preset = @{ Path = (Join-Path $env:USERPROFILE 'AppData\Local');    Group = 'AppData\Local';   IncludeSelf = $false } }
            '3' { $preset = @{ Path = (Join-Path $env:USERPROFILE 'AppData\Roaming');  Group = 'AppData\Roaming'; IncludeSelf = $false } }
            '4' { $preset = @{ Path = (Join-Path $env:USERPROFILE 'AppData\LocalLow'); Group = 'AppData\LocalLow'; IncludeSelf = $false } }
            '5' { $preset = @{ Path = 'C:\ProgramData';         Group = 'ProgramData';         IncludeSelf = $false } }
            '6' { $preset = @{ Path = 'C:\Program Files';       Group = 'Program Files';       IncludeSelf = $false } }
            '7' { $preset = @{ Path = 'C:\Program Files (x86)'; Group = 'Program Files (x86)'; IncludeSelf = $false } }
        }
        if ($null -ne $preset) {
            if (-not (Test-Path -LiteralPath $preset.Path)) { Warning ('目录不存在：' + $preset.Path); continue }
            return $preset
        }
        Warning '未识别的选择'
    }
}

# ==================== 目录探测 ====================

function Get-ScanRoots {
    # 构造扫描根目录列表（独立成函数，便于自检覆盖此路径）
    # 注意：禁止使用 $home 作变量名——它是 PowerShell 内置只读自动变量（$HOME），赋值会直接抛异常
    param([switch]$Advanced)
    $userHome = $env:USERPROFILE
    $roots = New-Object System.Collections.Generic.List[object]
    $roots.Add(@{ Path = $userHome;                                    Group = '主目录' })
    $roots.Add(@{ Path = (Join-Path $userHome 'AppData\Local');        Group = 'AppData\Local' })
    $roots.Add(@{ Path = (Join-Path $userHome 'AppData\Roaming');      Group = 'AppData\Roaming' })
    $roots.Add(@{ Path = (Join-Path $userHome 'AppData\LocalLow');     Group = 'AppData\LocalLow' })
    if ($Advanced) {
        $roots.Add(@{ Path = 'C:\ProgramData';         Group = 'ProgramData' })
        $roots.Add(@{ Path = 'C:\Program Files';       Group = 'Program Files' })
        $roots.Add(@{ Path = 'C:\Program Files (x86)'; Group = 'Program Files (x86)' })
    }
    return $roots
}

function Get-Candidates {
    param([switch]$Advanced, [object[]]$Roots = $null, [switch]$IncludeSelf)

    if ($null -eq $Roots) { $Roots = Get-ScanRoots -Advanced:$Advanced }

    $candidates = New-Object System.Collections.Generic.List[object]
    $deniedCount = 0
    $allDirs = New-Object System.Collections.Generic.List[object]
    foreach ($r in $roots) {
        if (-not (Test-Path -LiteralPath $r.Path)) { continue }
        foreach ($d in (Get-ChildItem -LiteralPath $r.Path -Directory -Force -ErrorAction SilentlyContinue)) {
            $allDirs.Add(@{ Dir = $d; Group = $r.Group })
        }
    }

    $i = 0
    foreach ($entry in $allDirs) {
        $i++
        $d = $entry.Dir
        $pct = [int](($i / [Math]::Max(1, $allDirs.Count)) * 100)
        # 封顶 99%：保持进度行处于刷新态，让最后的"扫描完成"用 \r 覆盖同一行，而不是各占一行
        if ($pct -gt 99) { $pct = 99 }
        Write-ScanProgress -Message ('扫描 ' + $d.Name) -Percent $pct

        if (Test-Denied $d.FullName) { $deniedCount++; continue }
        if ($d.Name -like ($script:BackupSuffixPattern + '*')) { $deniedCount++; continue }

        if (Test-ReparsePoint $d.FullName) {
            $candidates.Add((New-Object PSObject -Property @{
                Name = $d.Name; Path = $d.FullName; Group = $entry.Group
                Bytes = 0.0; Files = 0; State = '已关联'
            }))
            continue
        }

        $info = Get-DirectorySizeInfo $d.FullName
        $candidates.Add((New-Object PSObject -Property @{
            Name = $d.Name; Path = $d.FullName; Group = $entry.Group
            Bytes = $info.Bytes; Files = $info.Files; State = 'OK'
        }))
    }

    # 自定义范围模式：把范围目录本身也列为候选（如直接迁移 C:\Users\admin\.cache）
    if ($IncludeSelf) {
        foreach ($r in $Roots) {
            if (-not (Test-Path -LiteralPath $r.Path)) { continue }
            if (Test-Denied $r.Path) { continue }
            if (Test-ReparsePoint $r.Path) { continue }
            $selfInfo = Get-DirectorySizeInfo $r.Path
            $candidates.Add((New-Object PSObject -Property @{
                Name = ((Split-Path $r.Path -Leaf) + '（范围本身）'); Path = $r.Path; Group = $r.Group
                Bytes = $selfInfo.Bytes; Files = $selfInfo.Files; State = 'OK'
            }))
        }
    }
    Write-ScanProgress -Message '扫描完成' -Percent 100 -Color 'Green'
    Log ('探测完成：候选 ' + $candidates.Count + ' 个，已排除系统/受保护目录 ' + $deniedCount + ' 个')

    return ($candidates | Sort-Object -Property Bytes -Descending)
}

function Write-CandidateTable {
    param([object[]]$Rows, [int]$StartIndex = 1)
    $wIdx = 4; $wSize = 10; $wFiles = 9; $wGroup = 18
    foreach ($r in $Rows) {
        $w = Get-DisplayWidth $r.Group; if ($w -gt $wGroup) { $wGroup = $w }
    }
    Write-Host '  ' -NoNewline
    Write-ColorHost (Format-Pad '序号' $wIdx) -fg 'Taupe' -NoNewline
    Write-ColorHost ('  ' + (Format-Pad '大小' $wSize 'Right')) -fg 'Taupe' -NoNewline
    Write-ColorHost ('  ' + (Format-Pad '文件数' $wFiles 'Right')) -fg 'Taupe' -NoNewline
    Write-ColorHost ('  ' + (Format-Pad '分组' $wGroup)) -fg 'Taupe' -NoNewline
    Write-ColorHost '  目录' -fg 'Taupe'
    Write-ColorHost ('  ' + (Format-RepeatChar '─' $wIdx) + '  ' + (Format-RepeatChar '─' $wSize) + '  ' + (Format-RepeatChar '─' $wFiles) + '  ' + (Format-RepeatChar '─' $wGroup) + '  ' + (Format-RepeatChar '─' 24)) -fg 'Taupe'

    $n = $StartIndex
    foreach ($r in $Rows) {
        Write-Host '  ' -NoNewline
        Write-ColorHost (Format-Pad ([string]$n) $wIdx) -fg 'Primary' -NoNewline
        Write-ColorHost ('  ' + (Format-Pad (Format-Size $r.Bytes) $wSize 'Right')) -fg 'Primary' -NoNewline
        Write-ColorHost ('  ' + (Format-Pad ([string]$r.Files) $wFiles 'Right')) -fg 'Taupe' -NoNewline
        Write-ColorHost ('  ' + (Format-Pad $r.Group $wGroup)) -fg 'Taupe' -NoNewline
        Write-ColorHost ('  ' + $r.Name) -fg 'Taupe' -NoNewline
        if ($r.State -ne 'OK') {
            Write-ColorHost ('  [' + $r.State + ']') -fg 'Green'
        } else {
            Write-Host ''
        }
        $n++
    }
}

function ConvertTo-Selection {
    # 解析 "1,3,5-8" 形式的选择串
    param([string]$InputText, [int]$MaxIndex)
    $picked = New-Object System.Collections.Generic.List[int]
    foreach ($part in ($InputText -split ',')) {
        $part = $part.Trim()
        if ($part -eq '') { continue }
        if ($part -match '^\d+$') {
            $n = [int]$part
            if ($n -ge 1 -and $n -le $MaxIndex) { $picked.Add($n) }
        } elseif ($part -match '^(\d+)\s*-\s*(\d+)$') {
            $a = [int]$matches[1]; $b = [int]$matches[2]
            if ($a -gt $b) { $t = $a; $a = $b; $b = $t }
            for ($k = $a; $k -le $b; $k++) {
                if ($k -ge 1 -and $k -le $MaxIndex) { $picked.Add($k) }
            }
        }
    }
    $unique = $picked | Select-Object -Unique | Sort-Object
    return @($unique)
}

# ==================== 迁移向导 ====================

function Invoke-MigrateDirectory {
    param(
        [Parameter(Mandatory = $true)][string]$SourcePath,
        [string]$TargetPath = '',
        [switch]$AutoDeleteBackup,
        [switch]$Quiet
    )

    $result = New-Object PSObject -Property @{
        Success = $false; Source = $SourcePath; Target = ''
        FreedBytes = 0.0; BackupPath = ''; Message = ''
    }

    # ---- 0. 前置检查 ----
    if (-not (Test-Path -LiteralPath $SourcePath)) { $result.Message = '源目录不存在'; return $result }
    if (Test-ReparsePoint $SourcePath) { $result.Message = '源目录已是目录联接，无需迁移'; return $result }
    if ($TargetPath -eq '') { $TargetPath = Get-MirrorPath $SourcePath }
    $result.Target = $TargetPath
    if ($TargetPath -ieq $SourcePath) {
        $result.Message = '目标路径与源路径相同（不允许迁回源盘），已跳过'
        return $result
    }

    $srcInfo = Get-DirectorySizeInfo $SourcePath
    $drive = Get-PSDrive -Name $script:TargetDrive -ErrorAction SilentlyContinue
    if ($drive -and (($srcInfo.Bytes + 200MB) -gt $drive.Free)) {
        $result.Message = ('目标盘剩余空间不足：需 ' + (Format-Size $srcInfo.Bytes) + '，剩余 ' + (Format-Size $drive.Free))
        return $result
    }

    # ---- 1. 目标已存在的处理 ----
    $mode = 'merge'
    if (Test-Path -LiteralPath $TargetPath) {
        $tInfo = Get-DirectorySizeInfo $TargetPath
        if ($tInfo.Files -gt 0) {
            if ($Quiet) {
                $mode = 'merge'
            } else {
                Write-Alert -message ('目标已存在且非空：' + $TargetPath) -type 'WARNING'
                Write-Bullet -message '[1] 跳过该目录'
                Write-Bullet -message '[2] 合并复制（保留目标已有文件，同名以源为准）' -iconColor 'Primary' -color 'Primary'
                Write-Bullet -message '[3] 镜像覆盖（以源为准，删除目标多余文件）'
                $choice = Read-Host '  » 请选择 [2]'
                switch ($choice) {
                    '1' { $result.Message = '用户跳过'; return $result }
                    '3' { $mode = 'mirror' }
                    default { $mode = 'merge' }
                }
            }
        }
    } else {
        New-Item -ItemType Directory -Force -Path $TargetPath | Out-Null
    }

    # ---- 2. 复制数据到目标盘 ----
    Write-Step -current 1 -total 4 -message ('复制数据 → ' + $TargetPath)
    $rc = Invoke-Robocopy -Source $SourcePath -Destination $TargetPath -TotalBytes $srcInfo.Bytes -Mirror:($mode -eq 'mirror') -Label ('复制 ' + (Split-Path $SourcePath -Leaf))
    if ($rc -ge 8) {
        $result.Message = ('robocopy 复制失败（退出码 ' + $rc + '），文件可能被占用；D 盘复制件已保留，可关闭程序后重试（选合并）。日志：' + (Join-Path $env:TEMP 'TidySys_robocopy_last.log'))
        return $result
    }
    Success '数据复制完成'

    # ---- 3. 校验 ----
    Write-Step -current 2 -total 4 -message '校验数据完整性'
    $dstInfo = Get-DirectorySizeInfo $TargetPath
    if (($dstInfo.Files -lt $srcInfo.Files) -or ($dstInfo.Bytes -lt $srcInfo.Bytes)) {
        $detail = ('源 ' + $srcInfo.Files + ' 个文件/' + (Format-Size $srcInfo.Bytes) + '，目标 ' + $dstInfo.Files + ' 个文件/' + (Format-Size $dstInfo.Bytes))
        if ($Quiet) {
            $result.Message = '校验不一致：' + $detail
            return $result
        }
        Write-Alert -message ('校验不一致：' + $detail) -type 'WARNING'
        $go = Read-Host '  » 是否仍继续（不推荐）？[y/N]'
        if ($go -notmatch '^[Yy]') {
            $result.Message = '校验不一致，用户取消；D 盘复制件已保留'
            return $result
        }
    } else {
        Success ('校验通过（' + $dstInfo.Files + ' 个文件，' + (Format-Size $dstInfo.Bytes) + '）')
    }

    # ---- 4. 原目录改名备份 + 创建目录联接 ----
    Write-Step -current 3 -total 4 -message '建立目录联接（C 路径 → D 数据）'
    $leaf = Split-Path $SourcePath -Leaf
    $backupName = $leaf + $script:BackupSuffixPattern + (Get-Date -Format 'yyyyMMdd_HHmmss')
    $backupPath = Join-Path (Split-Path $SourcePath -Parent) $backupName
    # 改名需重试：安全软件/索引器可能短暂占用目录内文件，导致改名报"拒绝访问"
    $renamed = $false
    $renameErr = ''
    for ($try = 1; $try -le 5; $try++) {
        try {
            Rename-Item -LiteralPath $SourcePath -NewName $backupName -ErrorAction Stop
            $renamed = $true
            break
        } catch {
            $renameErr = $_.Exception.Message
            if ($try -lt 5) { Start-Sleep -Milliseconds 1500 }
        }
    }
    if (-not $renamed) {
        $result.Message = ('原目录被占用，无法改名备份（' + $renameErr + '）。请关闭相关程序后重试（选合并）；D 盘复制件已保留')
        return $result
    }
    $result.BackupPath = $backupPath

    if (-not (New-Junction -LinkPath $SourcePath -TargetPath $TargetPath)) {
        $backOk = $false
        try { Rename-Item -LiteralPath $backupPath -NewName $leaf -ErrorAction Stop; $backOk = $true } catch { }
        if ($backOk) {
            $result.BackupPath = ''
            $result.Message = '创建目录联接失败，已回滚原目录'
        } else {
            $result.Message = ('创建目录联接失败且回滚改名未成功；原数据保留在备份目录：' + $backupPath)
        }
        return $result
    }

    # ---- 5. 穿透读写自检 ----
    Write-Step -current 4 -total 4 -message '联接读写自检'
    $probe = Join-Path $SourcePath '__TidySys_probe.tmp'
    $probeOk = $false
    try {
        Set-Content -LiteralPath $probe -Value 'reducehome-probe' -ErrorAction Stop
        $probeOk = ((Get-Content -LiteralPath $probe -ErrorAction Stop) -eq 'reducehome-probe')
        Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue
    } catch { $probeOk = $false }

    if (-not $probeOk) {
        Remove-Junction $SourcePath | Out-Null
        $backOk = $false
        try { Rename-Item -LiteralPath $backupPath -NewName $leaf -ErrorAction Stop; $backOk = $true } catch { }
        if ($backOk) {
            $result.BackupPath = ''
            $result.Message = '联接读写自检失败，已回滚原目录'
        } else {
            $result.Message = ('联接读写自检失败且回滚改名未成功；原数据保留在备份目录：' + $backupPath)
        }
        return $result
    }
    Success '联接工作正常（系统继续使用 C 盘路径，数据实际存储在 D 盘）'

    # ---- 6. 备份处置 ----
    $deleteBackup = $false
    if ($AutoDeleteBackup) {
        $deleteBackup = $true
    } else {
        $ans = Read-Host ('  » 是否删除 C 盘备份以立即释放 ' + (Format-Size $srcInfo.Bytes) + '？[Y/n]')
        $deleteBackup = -not ($ans -match '^[Nn]')
    }
    if ($deleteBackup) {
        if (Remove-DirectoryPurge $backupPath) {
            $result.BackupPath = ''
            $result.FreedBytes = $srcInfo.Bytes
            Success ('已释放 C 盘空间 ' + (Format-Size $srcInfo.Bytes))
        } else {
            Warning ('备份删除不完整，可稍后手动清理：' + $backupPath)
        }
    } else {
        Warning ('备份保留在 C 盘：' + $backupPath + '（确认无误后请手动删除）')
    }

    $result.Success = $true
    $result.Message = '完成'
    return $result
}

function Invoke-RestoreDirectory {
    # 恢复已迁移目录：把目录联接替换回真实目录（数据从数据盘复制回 C 盘）。
    # 与迁移对称的安全链：复制回暂存区 → 校验 → rmdir 删联接（绝不递归）→ 暂存区改名回原路径 → 自检，
    # 任一步失败自动回滚；全程不需要用户手动碰联接，杜绝误删数据盘数据。
    param(
        [Parameter(Mandatory = $true)][string]$LinkPath,
        [switch]$AutoDeleteTarget,
        [switch]$Quiet
    )

    $result = New-Object PSObject -Property @{
        Success = $false; Source = $LinkPath; Target = ''
        RestoredBytes = 0.0; FreedBytes = 0.0; Message = ''
    }

    # ---- 0. 前置检查 ----
    if (-not (Test-Path -LiteralPath $LinkPath)) { $result.Message = '路径不存在'; return $result }
    if (-not (Test-ReparsePoint $LinkPath)) { $result.Message = '路径不是目录联接（可能已恢复）'; return $result }
    $targetPath = Get-JunctionTarget $LinkPath
    if ($targetPath -ne '' -and -not (Test-Path -LiteralPath $targetPath)) {
        $result.Message = ('联接目标不存在：' + $targetPath); return $result
    }
    $result.Target = $targetPath

    # 通过联接测量真实数据量（.Target 解析失败也能恢复——复制走联接本身）
    $info = Get-DirectorySizeInfo $LinkPath
    $cDrive = Get-PSDrive -Name 'C' -ErrorAction SilentlyContinue
    if ($cDrive -and (($info.Bytes + 200MB) -gt $cDrive.Free)) {
        $result.Message = ('C 盘剩余空间不足：需 ' + (Format-Size $info.Bytes) + '，剩余 ' + (Format-Size $cDrive.Free))
        return $result
    }

    $leaf = Split-Path $LinkPath -Leaf
    $parent = Split-Path $LinkPath -Parent
    $staging = Join-Path $parent ($leaf + '__TidySys_restore_' + (Get-Date -Format 'yyyyMMdd_HHmmss'))

    # ---- 1. 通过联接把数据复制回 C 盘暂存区（联接本身不受影响） ----
    Write-Step -current 1 -total 4 -message ('复制数据回 C 盘 → ' + $staging)
    $rc = Invoke-Robocopy -Source $LinkPath -Destination $staging -TotalBytes $info.Bytes -Label ('恢复 ' + $leaf)
    if ($rc -ge 8) {
        $result.Message = ('robocopy 复制失败（退出码 ' + $rc + '）；联接与数据盘数据均未改动。日志：' + (Join-Path $env:TEMP 'TidySys_robocopy_last.log'))
        return $result
    }
    Success '数据复制完成'

    # ---- 2. 校验暂存区 ----
    Write-Step -current 2 -total 4 -message '校验数据完整性'
    $stInfo = Get-DirectorySizeInfo $staging
    if (($stInfo.Files -lt $info.Files) -or ($stInfo.Bytes -lt $info.Bytes)) {
        $detail = ('源 ' + $info.Files + ' 个文件/' + (Format-Size $info.Bytes) + '，暂存 ' + $stInfo.Files + ' 个文件/' + (Format-Size $stInfo.Bytes))
        if ($Quiet) {
            Remove-DirectoryPurge $staging | Out-Null
            $result.Message = '校验不一致：' + $detail
            return $result
        }
        Write-Alert -message ('校验不一致：' + $detail) -type 'WARNING'
        $go = Read-Host '  » 是否仍继续（不推荐）？[y/N]'
        if ($go -notmatch '^[Yy]') {
            Remove-DirectoryPurge $staging | Out-Null
            $result.Message = '校验不一致，用户取消；联接与数据盘数据均未改动'
            return $result
        }
    } else {
        Success ('校验通过（' + $stInfo.Files + ' 个文件，' + (Format-Size $stInfo.Bytes) + '）')
    }

    # ---- 3. 删除联接（rmdir 只删联接本身），暂存区改名回原路径 ----
    Write-Step -current 3 -total 4 -message '替换联接为真实目录'
    if (-not (Remove-Junction $LinkPath)) {
        Remove-DirectoryPurge $staging | Out-Null
        $result.Message = '删除联接失败（可能被占用）；联接与数据盘数据均未改动'
        return $result
    }
    # 改名需重试：杀毒/终端安全软件/索引器常短暂扫描锁定刚复制的文件，改名报"拒绝访问"，稍候即恢复
    $renamed = $false
    $renameErr = ''
    for ($try = 1; $try -le 5; $try++) {
        try {
            Rename-Item -LiteralPath $staging -NewName $leaf -ErrorAction Stop
            $renamed = $true
            break
        } catch {
            $renameErr = $_.Exception.Message
            if ($try -lt 5) { Start-Sleep -Milliseconds 1500 }
        }
    }
    if (-not $renamed) {
        $rolledBack = $false
        if ($targetPath -ne '') {
            try { $rolledBack = New-Junction -LinkPath $LinkPath -TargetPath $targetPath } catch { }
        }
        if ($rolledBack) {
            Remove-DirectoryPurge $staging | Out-Null
            $result.Message = ('原路径改名失败（' + $renameErr + '），已回滚联接原状；数据盘数据完好，暂存区已清理')
        } else {
            $result.Message = ('原路径改名失败（' + $renameErr + '），且联接回滚未成功；数据完好，位于暂存区 ' + $staging + ' 与数据盘 ' + $targetPath)
        }
        return $result
    }

    # ---- 4. 恢复结果自检 ----
    Write-Step -current 4 -total 4 -message '恢复结果自检'
    $probe = Join-Path $LinkPath '__TidySys_probe.tmp'
    $probeOk = $false
    try {
        Set-Content -LiteralPath $probe -Value 'tidysys-probe' -ErrorAction Stop
        $probeOk = ((Get-Content -LiteralPath $probe -ErrorAction Stop) -eq 'tidysys-probe')
        Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue
    } catch { $probeOk = $false }
    if (-not $probeOk) { Warning '自检写入异常，请手动检查目录内容（数据已就位）' }
    Success '恢复完成（C 盘原路径已是真实目录）'

    # ---- 5. 数据盘副本处置（默认保留，更安全） ----
    $deleteTarget = $false
    if ($AutoDeleteTarget) {
        $deleteTarget = $true
    } elseif (-not $Quiet) {
        if ($targetPath -ne '') {
            $ans = Read-Host ('  » 是否删除数据盘副本以释放 ' + (Format-Size $info.Bytes) + '？[y/N]（保留更安全）')
            $deleteTarget = ($ans -match '^[Yy]')
        }
    }
    if ($targetPath -eq '') {
        Warning '未能解析联接目标路径，请手动检查数据盘是否残留副本'
    } elseif ($deleteTarget) {
        if (Remove-DirectoryPurge $targetPath) {
            $result.FreedBytes = $info.Bytes
            Success ('已删除数据盘副本，释放 ' + (Format-Size $info.Bytes))
        } else {
            Warning ('数据盘副本删除不完整，可稍后手动清理：' + $targetPath)
        }
    } else {
        Warning ('数据盘副本保留在：' + $targetPath + '（确认无误后可手动删除）')
    }

    $result.Success = $true
    $result.RestoredBytes = $info.Bytes
    $result.Message = '完成'
    return $result
}

# ==================== 自检模式 ====================

function Invoke-SelfTest {
    Write-Section -title 'TidySys 自检'
    Log ('PowerShell ' + $PSVersionTable.PSVersion.ToString() + ' / ' + $PSVersionTable.PSEdition)
    $pass = 0; $fail = 0

    # 用例 1：镜像路径映射
    $m = Get-MirrorPath 'C:\Users\admin\.codex'
    if ($m -eq ($script:TargetDrive + ':\Users\admin\.codex')) { $pass++; Success ('路径映射 C:\Users\admin\.codex → ' + $m) }
    else { $fail++; Error ('路径映射错误：' + $m) }

    # 用例 2：保护目录识别
    $denyOk = (Test-Denied (Join-Path $env:USERPROFILE 'AppData')) -and
              (Test-Denied (Join-Path $env:USERPROFILE 'AppData\Local\Packages')) -and
              (Test-Denied (Join-Path $env:USERPROFILE 'AppData\Local\Temp')) -and
              (-not (Test-Denied (Join-Path $env:USERPROFILE '.codex')))
    if ($denyOk) { $pass++; Success '保护目录识别正确' } else { $fail++; Error '保护目录识别错误' }

    # 用例 3：扫描根构造 + 目录探测（覆盖扫描路径，防止 $HOME 等只读变量撞名回归）
    # 注意：夹具不能放 %TEMP%——它位于 AppData\Local\Temp（保护名单内），会被正确拒绝
    $scanOk = $true
    $scanErr = ''
    $miniRoot = $script:TargetDrive + ':\__TidySys_SelfTest_scan'
    try {
        $roots = @(Get-ScanRoots)
        if ($roots.Count -lt 4) { $scanOk = $false; $scanErr = '扫描根数量不足' }
        foreach ($rt in $roots) { if (-not (Test-Path -LiteralPath $rt.Path)) { $scanOk = $false; $scanErr = ('扫描根不存在：' + $rt.Path) } }

        if (Test-Path -LiteralPath $miniRoot) { Remove-DirectoryPurge $miniRoot | Out-Null }
        New-Item -ItemType Directory -Force -Path (Join-Path $miniRoot 'app-test') | Out-Null
        Set-Content -LiteralPath (Join-Path $miniRoot 'app-test\f.bin') -Value 'scan-test-data'
        $scanned = @(Get-Candidates -Roots @(@{ Path = $miniRoot; Group = '自检' }))
        if ($scanned.Count -ne 1) { $scanOk = $false; $scanErr = ('候选数应为 1，实际 ' + $scanned.Count) }
        elseif ($scanned[0].Bytes -le 0) { $scanOk = $false; $scanErr = '大小计算异常' }
        elseif ($scanned[0].Name -ne 'app-test') { $scanOk = $false; $scanErr = ('名称异常：' + $scanned[0].Name) }

        # 自定义范围模式：范围本身应作为候选列出
        $scannedSelf = @(Get-Candidates -Roots @(@{ Path = $miniRoot; Group = '自检' }) -IncludeSelf)
        if ($scannedSelf.Count -ne 2) { $scanOk = $false; $scanErr = ('含范围本身应 2 个候选，实际 ' + $scannedSelf.Count) }
    } catch { $scanOk = $false; $scanErr = $_.Exception.Message }
    finally {
        if (Test-Path -LiteralPath $miniRoot) { Remove-DirectoryPurge $miniRoot | Out-Null }
    }
    if ($scanOk) { $pass++; Success '扫描根构造与目录探测正确' } else { $fail++; Error ('扫描根/目录探测异常：' + $scanErr) }

    # 用例 4：完整迁移流程（临时目录 → 目标盘 → 联接 → 自检 → 清理）
    $src = Join-Path $env:TEMP 'TidySys_SelfTest_src'
    $dst = $script:TargetDrive + ':\__TidySys_SelfTest'
    foreach ($p in @($src, $dst)) {
        if (Test-Path -LiteralPath $p) {
            if (Test-ReparsePoint $p) { Remove-Junction $p | Out-Null }
            else { Remove-DirectoryPurge $p | Out-Null }
        }
    }
    try {
        New-Item -ItemType Directory -Force -Path (Join-Path $src 'sub\deep') | Out-Null
        Set-Content -LiteralPath (Join-Path $src 'a.txt') -Value 'hello'
        Set-Content -LiteralPath (Join-Path $src 'sub\deep\中文文件.txt') -Value 'unicode'
        Set-Content -LiteralPath (Join-Path $src 'sub\hidden.txt') -Value 'h' -Force
        (Get-Item -LiteralPath (Join-Path $src 'sub\hidden.txt')).Attributes = 'Hidden'

        $r = Invoke-MigrateDirectory -SourcePath $src -TargetPath $dst -AutoDeleteBackup -Quiet
        if ($r.Success) {
            $isJunction = Test-ReparsePoint $src
            $readOk = ((Get-Content -LiteralPath (Join-Path $src 'sub\deep\中文文件.txt') -ErrorAction SilentlyContinue) -eq 'unicode')
            $realDataOnD = (Test-Path -LiteralPath (Join-Path $dst 'sub\deep\中文文件.txt'))
            if ($isJunction -and $readOk -and $realDataOnD) {
                $pass++
                Success '迁移流程：联接创建、穿透读取、D 盘落盘 全部通过'
            } else {
                $fail++
                Error ('迁移流程异常：junction=' + $isJunction + ' read=' + $readOk + ' onD=' + $realDataOnD)
            }
        } else {
            $fail++
            Error ('迁移失败：' + $r.Message)
        }
    } catch {
        $fail++
        Error ('自检异常：' + $_.Exception.Message)
    } finally {
        if (Test-ReparsePoint $src) { Remove-Junction $src | Out-Null }
        elseif (Test-Path -LiteralPath $src) { Remove-DirectoryPurge $src | Out-Null }
        if (Test-Path -LiteralPath $dst) { Remove-DirectoryPurge $dst | Out-Null }
    }

    # 用例 5：数据盘枚举（NTFS/本地盘校验逻辑）
    $driveOk = $true
    $drives = @()
    try {
        $drives = @(Get-DataDriveList)
        if ($drives.Count -lt 2) { $driveOk = $false }
        foreach ($d in $drives) {
            if ($d.IsReady -and $d.Format -eq '') { $driveOk = $false }
        }
        $hasEligible = $false
        foreach ($d in $drives) {
            if ($d.Eligible) { $hasEligible = $true }
            if ($d.Letter -eq 'C' -and $d.Eligible) { $driveOk = $false }   # 源盘绝不可作目标
        }
        if (-not $hasEligible) { $driveOk = $false }
    } catch { $driveOk = $false }
    if ($driveOk) { $pass++; Success ('数据盘枚举正确（' + $drives.Count + ' 个驱动器）') } else { $fail++; Error '数据盘枚举异常' }

    # 用例 6：选择串解析 + 进度条消息定宽（防拖影）
    $selOk = $true
    try {
        if (@(ConvertTo-Selection -InputText '2' -MaxIndex 5).Count -ne 1) { $selOk = $false }
        if (@(ConvertTo-Selection -InputText '1,3' -MaxIndex 5).Count -ne 2) { $selOk = $false }
        if (@(ConvertTo-Selection -InputText '2-4' -MaxIndex 5).Count -ne 3) { $selOk = $false }
        if (@(ConvertTo-Selection -InputText '9' -MaxIndex 5).Count -ne 0) { $selOk = $false }
        if (@(ConvertTo-Selection -InputText '1,3,5-8' -MaxIndex 20).Count -ne 6) { $selOk = $false }
        # 进度条消息必须定宽：长名字后接短名字不能留拖影
        if ((Get-DisplayWidth (Format-FixedWidth '扫描 1234567' 56)) -ne 56) { $selOk = $false }
        if ((Get-DisplayWidth (Format-FixedWidth '扫描 321' 56)) -ne 56) { $selOk = $false }
        if ((Get-DisplayWidth (Format-FixedWidth '扫描这是一个非常非常长的目录名称' 20)) -gt 20) { $selOk = $false }
    } catch { $selOk = $false }
    if ($selOk) { $pass++; Success '选择串解析与进度定宽正确（单选/多选/区间/防拖影）' } else { $fail++; Error '选择串解析/进度定宽异常' }

    # 用例 7：迁移摘要渲染（曾因 数值+字符串 拼接在真实迁移后崩溃）
    $sumOk = $true
    $savedResults = $script:Results
    try {
        $script:Results = New-Object System.Collections.Generic.List[object]
        $script:Results.Add((New-Object PSObject -Property @{ Success = $true; Source = 'C:\Users\admin\.demo'; Target = 'D:\Users\admin\.demo'; FreedBytes = 1048576.0; BackupPath = ''; Message = '完成' }))
        $script:Results.Add((New-Object PSObject -Property @{ Success = $false; Source = 'C:\Users\admin\.demo2'; Target = ''; FreedBytes = 0.0; BackupPath = ''; Message = '测试失败项' }))
        Write-MigrationSummary
    } catch { $sumOk = $false; $sumErr = $_.Exception.Message } finally {
        $script:Results = $savedResults
    }
    if ($sumOk) { $pass++; Success '迁移摘要渲染正确（含成功/失败项）' } else { $fail++; Error ('迁移摘要渲染异常：' + $sumErr) }

    # 用例 8：恢复功能（迁移 → 恢复 往返：联接移除、数据完好、数据盘副本已清）
    $rsOk = $true
    $rsErr = ''
    $rsSrc = Join-Path $env:TEMP 'TidySys_SelfTest_restore'
    $rsDst = $script:TargetDrive + ':\__TidySys_SelfTest_restore'
    try {
        foreach ($p in @($rsSrc, $rsDst)) {
            if (Test-Path -LiteralPath $p) {
                if (Test-ReparsePoint $p) { Remove-Junction $p | Out-Null }
                else { Remove-DirectoryPurge $p | Out-Null }
            }
        }
        New-Item -ItemType Directory -Force -Path (Join-Path $rsSrc 'sub') | Out-Null
        Set-Content -LiteralPath (Join-Path $rsSrc 'a.txt') -Value 'hello'
        Set-Content -LiteralPath (Join-Path $rsSrc 'sub\b.txt') -Value 'world'
        $m = Invoke-MigrateDirectory -SourcePath $rsSrc -TargetPath $rsDst -AutoDeleteBackup -Quiet
        if (-not $m.Success) {
            $rsOk = $false; $rsErr = ('迁移阶段：' + $m.Message)
        } else {
            $r = Invoke-RestoreDirectory -LinkPath $rsSrc -AutoDeleteTarget -Quiet
            if (-not $r.Success) { $rsOk = $false; $rsErr = ('恢复阶段：' + $r.Message) }
            elseif (Test-ReparsePoint $rsSrc) { $rsOk = $false; $rsErr = '恢复后仍是指向联接' }
            elseif ((Get-Content -LiteralPath (Join-Path $rsSrc 'a.txt') -ErrorAction SilentlyContinue) -ne 'hello') { $rsOk = $false; $rsErr = '恢复后内容不一致' }
            elseif (Test-Path -LiteralPath $rsDst) { $rsOk = $false; $rsErr = '数据盘副本未按要求删除' }
            else {
                Write-RestoreSummary -Results @($r)   # 顺带覆盖恢复摘要渲染
            }
        }
    } catch { $rsOk = $false; $rsErr = $_.Exception.Message } finally {
        if (Test-ReparsePoint $rsSrc) { Remove-Junction $rsSrc | Out-Null }
        elseif (Test-Path -LiteralPath $rsSrc) { Remove-DirectoryPurge $rsSrc | Out-Null }
        if (Test-Path -LiteralPath $rsDst) { Remove-DirectoryPurge $rsDst | Out-Null }
    }
    if ($rsOk) { $pass++; Success '恢复功能正常（迁移→恢复往返，数据完好）' } else { $fail++; Error ('恢复功能异常：' + $rsErr) }

    Write-Separator
    if ($fail -eq 0) {
        Write-Alert -message ('自检全部通过（' + $pass + ' 项）') -type 'SUCCESS'
    } else {
        Write-Alert -message ('自检存在失败：通过 ' + $pass + ' 项，失败 ' + $fail + ' 项') -type 'ERROR'
    }
    if ($fail -eq 0) { return 0 } else { return 1 }
}

# ==================== 迁移摘要 ====================

function Write-MigrationSummary {
    # 渲染迁移摘要。独立成函数以便自检覆盖——这段只在真实迁移完成后才会执行。
    Write-Separator -label '迁移摘要' -width 48
    $okCount = 0; $freeTotal = 0.0
    foreach ($r in $script:Results) {
        if ($r.Success) { $okCount++; $freeTotal += $r.FreedBytes }
    }
    $lines = @()
    foreach ($r in $script:Results) {
        if ($r.Success) { $lines += ('√ ' + (Split-Path $r.Source -Leaf) + '  释放 ' + (Format-Size $r.FreedBytes)) }
        else { $lines += ('× ' + (Split-Path $r.Source -Leaf) + '  ' + $r.Message) }
    }
    if ($lines.Count -eq 0) { $lines = @('本次没有执行任何迁移') }
    Write-Box -title '迁移摘要' -lines $lines
    # 注意：数值在左、字符串在右的 + 会触发数值转换（'个'→Int32 抛异常），字符串必须放左侧或用插值
    Write-KeyValue -key '成功' -value ("$okCount 个")
    Write-KeyValue -key '释放空间' -value (Format-Size $freeTotal)
    Write-Host ''
    Write-Bullet -message '已迁移目录对应用完全透明，无需修改任何软件配置' -icon '√' -iconColor 'Green' -color 'Green'
    Write-Bullet -message '如需还原：菜单按 u 进入恢复模式，自动校验回滚，避免手动误删联接' -iconColor 'Primary' -color 'Primary'
}

function Write-RestoreSummary {
    param([Parameter(Mandatory = $true)][object[]]$Results)
    Write-Separator -label '恢复摘要' -width 48
    $okCount = 0; $backBytes = 0.0; $freedBytes = 0.0
    $lines = @()
    foreach ($r in $Results) {
        if ($r.Success) {
            $okCount++; $backBytes += $r.RestoredBytes; $freedBytes += $r.FreedBytes
            $lines += ('√ ' + (Split-Path $r.Source -Leaf) + '  恢复 ' + (Format-Size $r.RestoredBytes))
        } else {
            $lines += ('× ' + (Split-Path $r.Source -Leaf) + '  ' + $r.Message)
        }
    }
    if ($lines.Count -eq 0) { $lines = @('本次没有执行任何恢复') }
    Write-Box -title '恢复摘要' -lines $lines
    Write-KeyValue -key '成功' -value ("$okCount 个")
    Write-KeyValue -key '恢复数据' -value (Format-Size $backBytes)
    Write-KeyValue -key '释放数据盘' -value (Format-Size $freedBytes)
    Write-Host ''
    Write-Bullet -message 'C 盘原路径已是真实目录；数据盘副本如保留，可确认无误后手动删除' -icon '√' -iconColor 'Green' -color 'Green'
}

# ==================== 迁移轮次 ====================

function Invoke-MigrationRound {
    # 确认迁移计划 → 逐个迁移 → 摘要。返回 $false 表示用户在计划处取消
    param([Parameter(Mandatory = $true)][object[]]$Items)

    $totalBytes = 0.0
    foreach ($s in $Items) { $totalBytes += $s.Bytes }
    $tDrive = Get-PSDrive -Name $script:TargetDrive -ErrorAction SilentlyContinue
    $freeText = '未知'
    if ($tDrive) { $freeText = Format-Size $tDrive.Free }

    Write-Separator -label '迁移计划' -width 48
    foreach ($s in $Items) {
        Write-Bullet -message ((Format-Size $s.Bytes).PadLeft(10) + '  ' + $s.Path)
    }
    Write-Host ''
    Write-KeyValue -key '合计' -value (Format-Size $totalBytes)
    Write-KeyValue -key '数据盘' -value ($script:TargetDrive + ': 剩余 ' + $freeText)
    Write-Alert -message '请确认相关应用已全部关闭！' -type 'WARNING'
    $go = Read-Host '  » 开始迁移？[Y/n]'
    if ($go -match '^[Nn]') { Log '已取消'; return $false }

    foreach ($s in $Items) {
        Write-Separator -label $s.Name -width 48
        if (($s.Path -notlike 'C:\Users\*') -and (-not (Test-IsAdmin))) {
            Warning ('跳过（迁移 ' + $s.Group + ' 需要管理员权限，请以管理员身份重新运行）')
            $script:Results.Add((New-Object PSObject -Property @{ Success = $false; Source = $s.Path; Target = ''; FreedBytes = 0.0; BackupPath = ''; Message = '需要管理员权限' }))
            continue
        }
        $r = Invoke-MigrateDirectory -SourcePath $s.Path
        $script:Results.Add($r)
        if ($r.Success) { Success ($s.Path + '  →  ' + $r.Target) }
        else { Error ($s.Path + '  迁移失败：' + $r.Message) }
    }

    Write-MigrationSummary
    return $true
}

# ==================== 主程序 ====================

function Main {
    Initialize-UiConsole -ClearHost

    # ==================== 欢迎 ====================
    Write-Box -title 'TidySys' -lines @(
        '主目录瘦身工具 —— 大目录迁移到数据盘',
        '原理：复制到 D 盘同路径 + NTFS 目录联接保持原路径可用',
        '例：C:\Users\admin\.codex → D:\Users\admin\.codex（联接）'
    )
    Write-Alert -message '迁移前请关闭相关应用（浏览器、Docker、WSL、编辑器等），否则可能因文件占用而失败' -type 'WARNING'

    # ==================== 环境检查 ====================
    Write-Section -title '环境检查'
    $cDrive = Get-PSDrive -Name 'C' -ErrorAction SilentlyContinue
    $tDrive = Get-PSDrive -Name $script:TargetDrive -ErrorAction SilentlyContinue
    if (-not $tDrive) {
        Error ('目标盘 ' + $script:TargetDrive + ': 不存在')
        Exit-Program -message '无法继续，按回车退出...' -exitCode 1
    }
    $isAdmin = Test-IsAdmin
    $rows = @(
        @{ Item = '操作系统';   Status = '通过'; Level = 'OK';   Detail = [System.Environment]::OSVersion.VersionString },
        @{ Item = 'PowerShell'; Status = '通过'; Level = 'OK';   Detail = ($PSVersionTable.PSVersion.ToString() + ' / ' + $PSVersionTable.PSEdition) },
        @{ Item = '界面组件';   Status = $(if ($script:UiModuleLoaded) { '通过' } else { '回退' }); Level = $(if ($script:UiModuleLoaded) { 'OK' } else { 'WARN' }); Detail = $(if ($script:UiModuleLoaded) { 'ConsoleToolkit 已加载' } else { '未找到 ConsoleToolkit，使用内置界面' }) },
        @{ Item = 'C 盘空间';   Status = '通过'; Level = 'OK';   Detail = ('剩余 ' + (Format-Size $cDrive.Free)) },
        @{ Item = '数据盘空间'; Status = '通过'; Level = 'OK';   Detail = ($script:TargetDrive + ': 剩余 ' + (Format-Size $tDrive.Free)) },
        @{ Item = '管理员权限'; Status = $(if ($isAdmin) { '是' } else { '否' }); Level = $(if ($isAdmin) { 'OK' } else { 'WARN' }); Detail = $(if ($isAdmin) { '完整模式' } else { '迁移到程序目录时需要管理员权限' }) }
    )
    Write-EnvTable -rows $rows
    Write-Host ''
    Success '环境检查通过'

    # ==================== 数据盘确认 ====================
    if ($script:TargetDriveFromCli) {
        $detail = $null
        foreach ($d in @(Get-DataDriveList)) { if ($d.Letter -eq $script:TargetDrive) { $detail = $d } }
        $reason = '不存在'
        if ($null -ne $detail) { $reason = $detail.Reason }
        if ($null -eq $detail -or -not $detail.Eligible) {
            Error ('目标盘不可用：' + $script:TargetDrive + ': ' + $reason)
            Exit-Program -message '无法继续，按回车退出...' -exitCode 1
        }
        if ($reason -like '*可移动*') { Warning '目标盘为可移动盘，盘符可能漂移导致联接失效' }
    } else {
        $picked = Select-DataDrive -Current $script:TargetDrive
        if ($picked) { $script:TargetDrive = $picked }
        Log ('数据盘：' + $script:TargetDrive + ':')
    }

    # ==================== 逐层选择：扫描范围 ====================
    $scope = Select-ScanScope

    # ==================== 目录探测与选择 ====================
    $running = $true
    $needScan = $true   # 扫描很慢：仅首次/重扫(r)/换范围(s)/迁移后重扫，取消计划或切盘(d)保留结果
    while ($running) {
        if ($needScan) {
            Write-Section -title '目录探测'
            Log ('正在扫描 ' + $scope.Path + ' ...')
            $candidates = @(Get-Candidates -Roots @($scope) -IncludeSelf:$scope.IncludeSelf)

            $okItems = @($candidates | Where-Object { $_.State -eq 'OK' })
            $linkedItems = @($candidates | Where-Object { $_.State -ne 'OK' })
            $showCount = 40
            $shown = $okItems
            if ($okItems.Count -gt $showCount) { $shown = $okItems[0..($showCount - 1)] }
            $needScan = $false
        }

        Write-Host ''
        Write-ColorHost ('  可迁移目录（按占用排序，显示前 ' + $shown.Count + ' 个）：') -fg 'Taupe'
        Write-CandidateTable -Rows $shown
        if ($linkedItems.Count -gt 0) {
            Write-Bullet -message '已关联目录（按 u 可恢复）：' -icon '√' -iconColor 'Green' -color 'Green'
            foreach ($l in $linkedItems) {
                $lt = Get-JunctionTarget $l.Path
                if ($lt -eq '') { $lt = '(目标未知)' }
                Write-Bullet -message ((Format-FixedWidth $l.Name 24) + $l.Path + '  →  ' + $lt) -icon '•' -color 'Taupe'
            }
        }
        Write-Host ''

        $sel = Read-Host '  » 输入编号迁移（如 1,3,5-8 或 all）；u=恢复  s=换扫描范围  d=数据盘  r=重扫  q=退出'
        $sel = $sel.Trim()

        if ($sel -match '^[Qq]') { break }
        if ($sel -match '^[Uu]$') {
            if ($linkedItems.Count -eq 0) { Warning '当前扫描范围内没有已关联目录'; continue }
            Write-Separator -label '恢复已迁移目录' -width 48
            Write-ColorHost '  恢复 = 数据复制回 C 盘并移除联接，自动校验回滚，杜绝手动误删数据' -fg 'Taupe'
            Write-Host ''
            $li = 0
            foreach ($l in $linkedItems) {
                $li++
                $lt = Get-JunctionTarget $l.Path
                if ($lt -eq '') { $lt = '(目标未知)' }
                Write-Bullet -message ('[' + $li + '] ' + (Format-FixedWidth $l.Name 22) + $l.Path + '  →  ' + $lt) -iconColor 'Green' -color 'Green'
            }
            $pick = Read-Host '  » 输入编号恢复（如 1,3 或 all），回车取消'
            $pick = $pick.Trim()
            if ($pick -eq '') { continue }
            $rIdx = @()
            if ($pick -match '^(?i)all$') { $rIdx = @(1..$linkedItems.Count) }
            else { $rIdx = @(ConvertTo-Selection -InputText $pick -MaxIndex $linkedItems.Count) }
            if ($rIdx.Count -eq 0) { Warning '未识别到有效编号'; continue }

            $restoreList = @()
            foreach ($k in $rIdx) { $restoreList += $linkedItems[$k - 1] }

            Write-Separator -label '恢复计划' -width 48
            foreach ($l in $restoreList) {
                $sz = Get-DirectorySizeInfo $l.Path
                Write-Bullet -message ((Format-Size $sz.Bytes).PadLeft(10) + '  ' + $l.Path)
            }
            Write-Alert -message '恢复过程请勿中断；建议相关应用保持关闭' -type 'WARNING'
            $go = Read-Host '  » 开始恢复？[Y/n]'
            if ($go -match '^[Nn]') { Log '已取消'; continue }

            $restoreResults = @()
            foreach ($l in $restoreList) {
                Write-Separator -label $l.Name -width 48
                $r = Invoke-RestoreDirectory -LinkPath $l.Path
                $restoreResults += $r
                if ($r.Success) { Success ($l.Path + '  已恢复为真实目录') }
                else { Error ($l.Path + '  恢复失败：' + $r.Message) }
            }
            Write-RestoreSummary -Results $restoreResults
            $needScan = $true
            continue
        }
        if ($sel -match '^[Ss]$') {
            $newScope = Select-ScanScope
            if ($null -ne $newScope) { $scope = $newScope; $needScan = $true }
            continue
        }
        if ($sel -match '^[Rr]$') { $needScan = $true; continue }
        if ($sel -match '^[Dd]$') {
            $pickedDrive = Select-DataDrive -Current $script:TargetDrive
            if ($pickedDrive) { $script:TargetDrive = $pickedDrive; Log ('数据盘已切换为 ' + $pickedDrive + ':') }
            continue
        }

        # 构建选择列表
        $selected = @()
        if ($sel -match '^(?i)all$') {
            $selected = $okItems
        } else {
            # 注意：必须用 @() 包裹——单选时函数返回标量，StrictMode 下标量没有 .Count
            $indices = @(ConvertTo-Selection -InputText $sel -MaxIndex $shown.Count)
            if ($indices.Count -eq 0) { Warning '未识别到有效编号'; continue }
            foreach ($k in $indices) { $selected += $shown[$k - 1] }
        }
        if ($selected.Count -eq 0) { Warning '未选择任何目录'; continue }

        if (-not (Invoke-MigrationRound -Items $selected)) { continue }
        $needScan = $true
        $again = Read-Host '  » 是否继续迁移其他目录？[y/N]'
        if ($again -notmatch '^[Yy]') { $running = $false }
    }

    Exit-Program -message '按回车退出...' -exitCode 0
}

# ==================== 入口 ====================

Initialize-UiConsole   # 确保输出编码正确（SelfTest 模式下也会用到）

$logPath = Join-Path $env:TEMP ('TidySys-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.log')
$transcribing = $false
try { Start-Transcript -Path $logPath -ErrorAction SilentlyContinue | Out-Null; $transcribing = $true } catch { }

$exitCode = 0
try {
    if ($SelfTest) {
        $exitCode = Invoke-SelfTest
        Wait-Continue -message '自检结束，按回车退出...'
    } else {
        Main
    }
} catch {
    Write-Host ''
    Error ('发生未预期错误：' + $_.Exception.Message)
    Error ('行号 ' + $_.InvocationInfo.ScriptLineNumber + '：' + $_.InvocationInfo.Line)
    $exitCode = 1
    try { Wait-Continue -message '按回车退出...' } catch { }
} finally {
    if ($transcribing) { try { Stop-Transcript | Out-Null } catch { } }
}
exit $exitCode
