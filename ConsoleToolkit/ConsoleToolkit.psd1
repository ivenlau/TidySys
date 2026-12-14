@{
    RootModule           = 'ConsoleToolkit.psm1'
    ModuleVersion        = '1.0.0'
    GUID                 = '7c2f9a4e-1d3b-4e8a-b6c5-9a0f2e8d4b71'
    Author               = 'ivenlau'
    Copyright            = '(c) ivenlau. All rights reserved.'
    Description          = '控制台美化输出工具库：真彩色日志徽章、信息框、分隔线、进度条、中文全角宽度排版。Import-Module 后即可直接使用 Write-Box / Log / Write-Step 等方法。'
    PowerShellVersion    = '5.1'
    CompatiblePSEditions = @('Desktop', 'Core')

    FunctionsToExport    = @(
        # 初始化 / 配置
        'Initialize-UiConsole',
        'Enable-UiDebug', 'Disable-UiDebug',
        'Set-UiPalette', 'Reset-UiPalette',
        # 颜色底层
        'Enable-RgbColor', 'Get-ColorHex',
        'Get-FgSequence', 'Get-BgSequence',
        'ConvertTo-ConsoleColor', 'Write-ColorHost',
        # 基础排版
        'Format-RepeatChar', 'Get-DisplayWidth', 'Format-Pad',
        # 日志
        'Log', 'Debug', 'Warning', 'Error', 'Success',
        # 美化显示
        'Write-Separator', 'Write-Section', 'Write-Box',
        'Write-KeyValue', 'Write-Bullet', 'Write-Step',
        'Write-Alert', 'Write-ProgressCustom', 'Show-AsciiLogo',
        # 交互
        'Wait-Continue', 'Exit-Program'
    )
    CmdletsToExport      = @()
    VariablesToExport    = @()
    AliasesToExport      = @('Repeat-Char', 'Convert-To-ConsoleColor')

    PrivateData          = @{
        PSData = @{
            Tags = @('console', 'ui', 'color', 'logging', 'progress', 'utf8', 'chinese')
        }
    }
}
