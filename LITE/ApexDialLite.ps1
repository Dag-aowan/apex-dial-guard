#requires -Version 5.1
<#
    APEX 拨号助手 · 轻量版  v1.1
    ================================================================
    三个功能，互相独立：
      1. 开机自动拨号   —— 登录后自动拨一次
      2. 游戏中自动重连 —— 后台守着你玩，断网就重拨
      3. 立即重连       —— 随时手动拨一次

    常驻方式：托盘图标（右下角可见，右键可退出）
    不使用 Windows 计划任务、不写注册表、不装服务。
    开关状态保存在本机配置文件里，关机重启后自动恢复。

    -Mode GUI      打开面板（默认）
    -Mode Auto     开机自启入口：按开关决定拨号/监控，然后进托盘
    -Mode Tray     只进托盘（不弹面板）
    -Mode Dial     命令行拨一次
    -Mode Status   命令行看状态
    -Mode BootOn/BootOff  命令行开关开机自启（调试用）
#>
[CmdletBinding()]
param(
    [ValidateSet('GUI', 'Auto', 'Tray', 'Dial', 'Status', 'BootOn', 'BootOff', 'Install', 'Uninstall')]
    [string]$Mode = 'GUI',
    [switch]$AssumeOffline
)

$ErrorActionPreference = 'Continue'
$Script:AppName = 'ApexDialGuard LITE'
$Script:Version = '1.0.1'
$Script:DataDir = Join-Path $env:LOCALAPPDATA 'ApexDialLite'
$Script:ConfigFile = Join-Path $Script:DataDir 'config.json'
$Script:CredFile = Join-Path $Script:DataDir 'cred.dat'
$Script:LogFile = Join-Path $Script:DataDir 'app.log'
$Script:LegacyCred = Join-Path $env:LOCALAPPDATA 'ApexDialGuard\cred.dat'
$Script:StartupDir = [Environment]::GetFolderPath('Startup')
$Script:StartupLnk = Join-Path $Script:StartupDir 'APEX拨号助手.lnk'
$Script:DesktopLnk = Join-Path ([Environment]::GetFolderPath('Desktop')) 'APEX 拨号助手.lnk'
$Script:Probes = @(
    @{ Host = '223.5.5.5'; Port = 443 },
    @{ Host = '114.114.114.114'; Port = 53 },
    @{ Host = '119.29.29.29'; Port = 53 }
)

# ================================================================ 基础

function Initialize-DataDir {
    if (-not (Test-Path -LiteralPath $Script:DataDir)) {
        New-Item -ItemType Directory -Path $Script:DataDir -Force | Out-Null
    }
}

function Write-Log([string]$Message) {
    Initialize-DataDir
    $line = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') + '  ' + $Message
    try {
        if ((Test-Path -LiteralPath $Script:LogFile) -and ((Get-Item -LiteralPath $Script:LogFile).Length -gt 512KB)) {
            Move-Item -LiteralPath $Script:LogFile -Destination ($Script:LogFile + '.1') -Force
        }
        Add-Content -LiteralPath $Script:LogFile -Value $line -Encoding UTF8
    } catch { }
}

function Test-Internet {
    foreach ($p in $Script:Probes) {
        $client = $null
        try {
            $client = New-Object System.Net.Sockets.TcpClient
            $iar = $client.BeginConnect($p.Host, $p.Port, $null, $null)
            if ($iar.AsyncWaitHandle.WaitOne(500) -and $client.Connected) { return $true }
        } catch { } finally { if ($client) { try { $client.Close() } catch { } } }
    }
    return $false
}

function Get-ConnectedDialName {
    try {
        foreach ($p in (Get-NetConnectionProfile -ErrorAction SilentlyContinue)) {
            if ($p.InterfaceAlias -and $p.InterfaceAlias -eq $p.Name) {
                if ($p.Name -match '宽带|拨号|连接|PPPoE|Broadband|Dial') { return $p.Name }
            }
        }
    } catch { }
    return $null
}

function Get-DialConnections {
    $names = New-Object System.Collections.Generic.List[string]
    foreach ($pbk in @(
            (Join-Path $env:APPDATA 'Microsoft\Network\Connections\Pbk\rasphone.pbk'),
            (Join-Path $env:ProgramData 'Microsoft\Network\Connections\Pbk\rasphone.pbk'))) {
        if (-not (Test-Path -LiteralPath $pbk)) { continue }
        try {
            $bytes = [System.IO.File]::ReadAllBytes($pbk)
            $txt = $null
            foreach ($enc in @([System.Text.Encoding]::Unicode, [System.Text.Encoding]::UTF8, [System.Text.Encoding]::Default)) {
                $s = $enc.GetString($bytes)
                if ($s -match '(?m)^DEVICE=') { $txt = $s; break }
            }
            if (-not $txt) { continue }
            foreach ($b in ([regex]::Split($txt, '(?m)^\[') | Select-Object -Skip 1)) {
                $name = (($b -split '\r?\n')[0]).Trim().TrimEnd(']')
                if (-not $name) { continue }
                if ($b -match '(?m)^DEVICE=PPPoE' -or $b -match 'PreferredDevice=WAN Miniport \(PPPOE\)') {
                    if (-not $names.Contains($name)) { $names.Add($name) }
                }
            }
        } catch { }
    }
    return $names
}

function Get-GameRunning {
    return [bool](Get-Process -Name 'r5apex', 'r5apex_dx12', 'r5apex_dx11' -ErrorAction SilentlyContinue)
}

# ================================================================ 配置 / 凭据

function Get-Config {
    $o = [pscustomobject]@{ ConnName = ''; BootDial = $false; AutoReconnect = $false }
    if (Test-Path -LiteralPath $Script:ConfigFile) {
        try {
            $j = Get-Content -LiteralPath $Script:ConfigFile -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($j.ConnName) { $o.ConnName = [string]$j.ConnName }
            $o.BootDial = [bool]$j.BootDial
            $o.AutoReconnect = [bool]$j.AutoReconnect
        } catch { }
    }
    if (-not $o.ConnName) {
        $cs = Get-DialConnections
        $o.ConnName = if ($cs.Count -gt 0) { $cs[0] } else { '宽带连接' }
    }
    return $o
}

function Save-Config([string]$Name, [bool]$BootDial, [bool]$AutoReconnect) {
    Initialize-DataDir
    [pscustomobject]@{ ConnName = $Name; BootDial = $BootDial; AutoReconnect = $AutoReconnect } |
        ConvertTo-Json | Set-Content -LiteralPath $Script:ConfigFile -Encoding UTF8
}

function ConvertTo-Plain([Security.SecureString]$Secure) {
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($Secure)
    try { return [Runtime.InteropServices.Marshal]::PtrToStringAuto($bstr) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
}

function Save-Cred([string]$U, [string]$P) {
    Initialize-DataDir
    $enc = ConvertFrom-SecureString (ConvertTo-SecureString $P -AsPlainText -Force)
    [pscustomobject]@{ User = $U; Pass = $enc; Saved = (Get-Date).ToString('s') } |
        ConvertTo-Json | Set-Content -LiteralPath $Script:CredFile -Encoding UTF8
}

function Get-Cred2 {
    foreach ($path in @($Script:CredFile, $Script:LegacyCred)) {
        if (-not (Test-Path -LiteralPath $path)) { continue }
        try {
            $o = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
            return [pscustomobject]@{ User = $o.User; Password = (ConvertTo-Plain (ConvertTo-SecureString $o.Pass)) }
        } catch { }
    }
    return $null
}

# ================================================================ 拨号

function Get-DialIp([string]$Name) {
    $a = Get-NetIPAddress -InterfaceAlias $Name -AddressFamily IPv4 -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($a -and $a.IPAddress) { return $a.IPAddress }
    return $null
}

function Disconnect-Dial([string]$Name) {
    # 幂等：没有会话时只会报错，不产生副作用
    try { (& rasdial $Name /disconnect 2>&1) | Out-Null } catch { }
    Start-Sleep -Milliseconds 800
}

function Connect-Dial([string]$Name, [int]$Attempts = 3, [int]$Delay = 2) {
    $c = Get-Cred2
    if (-not $c) { Write-Log '缺少账号密码，无法拨号'; return $false }
    for ($i = 1; $i -le $Attempts; $i++) {
        try {
            (& rasdial $Name $c.User $c.Password 2>&1) | Out-Null
            if ($LASTEXITCODE -eq 0) {
                # 必须真的拿到 IP 才算成功：僵尸会话会"拨号成功"但没有 IP
                for ($j = 0; $j -lt 8; $j++) {
                    if (Get-DialIp $Name) {
                        Write-Log ('拨号成功（第 ' + $i + ' 次）')
                        return $true
                    }
                    Start-Sleep -Milliseconds 300
                }
                Write-Log ('拨号返回成功但没拿到 IP（第 ' + $i + ' 次），视为失败')
            } else {
                Write-Log ('拨号失败（' + $i + '/' + $Attempts + '，错误码 ' + $LASTEXITCODE + '）')
            }
        } catch {
            Write-Log ('拨号异常：' + $_.Exception.Message)
        }
        if ($i -lt $Attempts) { Start-Sleep -Seconds $Delay }
    }
    return $false
}

function Ensure-Online([string]$Name, [switch]$KnownOffline) {
    # 已确认断网时跳过重复探测，省掉最多 2.7 秒
    if (-not $KnownOffline -and (Test-Internet)) { return $true }
    Write-Log '检测到断网，开始恢复'
    # 无条件断开：僵尸会话在 RAS 里仍显示已连接，但接口没有 IP，
    # 不显式断开的话，后面怎么拨都拿不到地址。
    Disconnect-Dial $Name
    Write-Log '已发送断开指令'
    if (Connect-Dial $Name) {
        for ($i = 0; $i -lt 10; $i++) {
            if (Test-Internet) { Write-Log '已恢复联网'; return $true }
            Start-Sleep -Milliseconds 500
        }
    }
    Write-Log '恢复失败'
    return $false
}

# ================================================================ 开机自启（启动文件夹）

function Test-StartupOn { return (Test-Path -LiteralPath $Script:StartupLnk) }

function Enable-Startup {
    $self = $PSCommandPath
    if (-not $self) { throw '无法获取脚本路径' }
    $ws = New-Object -ComObject WScript.Shell
    $lnk = $ws.CreateShortcut($Script:StartupLnk)
    $lnk.TargetPath = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $lnk.Arguments = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $self + '" -Mode Auto'
    $lnk.WorkingDirectory = Split-Path $self
    $lnk.WindowStyle = 7
    $lnk.Description = 'ApexDialGuard LITE：开机自动拨号与断线重连'
    $lnk.Save()
    Write-Log '已开启开机自启（-Mode Auto）'
}

function Disable-Startup {
    if (Test-Path -LiteralPath $Script:StartupLnk) { Remove-Item -LiteralPath $Script:StartupLnk -Force }
    Write-Log '已关闭开机自启'
}

function New-DesktopShortcut {
    $self = $PSCommandPath
    if (-not $self) { return }
    $ws = New-Object -ComObject WScript.Shell
    $lnk = $ws.CreateShortcut($Script:DesktopLnk)
    $lnk.TargetPath = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $lnk.Arguments = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $self + '" -Mode GUI'
    $lnk.WorkingDirectory = Split-Path $self
    $lnk.Description = 'ApexDialGuard LITE'
    $lnk.Save()
    Write-Log '已创建桌面快捷方式'
}

# ================================================================ 命令行模式

if ($Mode -eq 'Dial') {
    $cfg = Get-Config
    if (Ensure-Online $cfg.ConnName -KnownOffline:$AssumeOffline) { Write-Host '已联网' } else { Write-Host '恢复失败' }
    exit
}
if ($Mode -eq 'Status') {
    $cfg = Get-Config
    Write-Host ('连接名：' + $cfg.ConnName)
    Write-Host ('当前拨号：' + (Get-ConnectedDialName))
    Write-Host ('外网：' + (Test-Internet))
    Write-Host ('开机自启：' + (Test-StartupOn))
    Write-Host ('开机自动拨号：' + $cfg.BootDial)
    Write-Host ('游戏中自动重连：' + $cfg.AutoReconnect)
    exit
}
if ($Mode -eq 'BootOn') {
    Enable-Startup
    $c = Get-Config
    Save-Config $c.ConnName $true $c.AutoReconnect
    Write-Host '开机自启已开启'
    exit
}
if ($Mode -eq 'BootOff') {
    Disable-Startup
    $c = Get-Config
    Save-Config $c.ConnName $false $c.AutoReconnect
    Write-Host '开机自启已关闭'
    exit
}
if ($Mode -eq 'Install') {
    $c = Get-Config
    Save-Config $c.ConnName $true $true
    Enable-Startup
    New-DesktopShortcut
    Write-Host '已安装：开机自启 + 开机拨号 + 游戏中自动重连'
    exit
}
if ($Mode -eq 'Uninstall') {
    $c = Get-Config
    Save-Config $c.ConnName $false $false
    Disable-Startup
    if (Test-Path -LiteralPath $Script:DesktopLnk) { Remove-Item -LiteralPath $Script:DesktopLnk -Force -ErrorAction SilentlyContinue }
    Write-Host '已卸载：自启与自动重连已关闭'
    exit
}

# ================================================================ 单实例

$Script:Mutex = $null
try {
    $Script:Mutex = New-Object System.Threading.Mutex($false, 'ApexDialLite-Single')
    if (-not $Script:Mutex.WaitOne(0)) {
        Write-Log '已有一个实例在运行，本次退出'
        if ($Mode -eq 'GUI') {
            Add-Type -AssemblyName PresentationFramework -ErrorAction SilentlyContinue
            [System.Windows.MessageBox]::Show('程序已经在托盘里运行了，右下角找一下它。', 'APEX 拨号助手') | Out-Null
        }
        exit
    }
} catch { }

# ================================================================ Auto：开机入口

if ($Mode -eq 'Auto') {
    $cfg = Get-Config
    Start-Sleep -Seconds 8
    if ($cfg.BootDial -or -not (Test-Internet)) {
        if (-not (Test-Internet)) {
            Write-Log '开机自动拨号：开始'
            if (Connect-Dial $cfg.ConnName) { Write-Log '开机自动拨号：成功' } else { Write-Log '开机自动拨号：失败' }
        }
    }
    if (-not $cfg.AutoReconnect) {
        Write-Log '未开启游戏中自动重连，退出'
        exit
    }
    $Mode = 'Tray'
}

# ================================================================ 界面

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase -ErrorAction Stop
Add-Type -AssemblyName System.Windows.Forms, System.Drawing -ErrorAction Stop
try {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public class DpiHelper3 {
    [DllImport("shcore.dll")] public static extern int SetProcessDpiAwareness(int value);
    public static void Enable() { try { SetProcessDpiAwareness(2); } catch { } }
}
'@ -ErrorAction SilentlyContinue
    [DpiHelper3]::Enable()
} catch { }

$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="ApexDialGuard LITE" Width="900" Height="780"
        WindowStyle="None" AllowsTransparency="True" Background="Transparent"
        ResizeMode="CanMinimize" WindowStartupLocation="CenterScreen"
        FontFamily="Microsoft YaHei UI" TextOptions.TextFormattingMode="Display">
  <Window.Resources>
    <Style x:Key="Card" TargetType="Border">
      <Setter Property="Background" Value="#161A21"/>
      <Setter Property="BorderBrush" Value="#252B36"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="CornerRadius" Value="10"/>
      <Setter Property="Padding" Value="16"/>
    </Style>
    <Style TargetType="TextBlock">
      <Setter Property="Foreground" Value="#E7E9ED"/>
      <Setter Property="FontSize" Value="13"/>
    </Style>
    <Style x:Key="Muted" TargetType="TextBlock">
      <Setter Property="Foreground" Value="#8A919C"/>
      <Setter Property="FontSize" Value="12"/>
    </Style>
    <Style x:Key="H1" TargetType="TextBlock">
      <Setter Property="Foreground" Value="#FFFFFF"/>
      <Setter Property="FontSize" Value="18"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
    </Style>
    <Style TargetType="Button">
      <Setter Property="Foreground" Value="#D8DCE3"/>
      <Setter Property="Background" Value="#20252E"/>
      <Setter Property="BorderBrush" Value="#2C3340"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="Padding" Value="14,8"/>
      <Setter Property="FontSize" Value="12.5"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="bd" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}"
                    BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="8">
              <ContentPresenter Margin="{TemplateBinding Padding}" HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="bd" Property="Opacity" Value="0.85"/></Trigger>
              <Trigger Property="IsEnabled" Value="False"><Setter Property="Opacity" Value="0.4"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style TargetType="TextBox">
      <Setter Property="Background" Value="#10131A"/>
      <Setter Property="Foreground" Value="#E7E9ED"/>
      <Setter Property="BorderBrush" Value="#2C3340"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="Padding" Value="9,6"/>
      <Setter Property="FontSize" Value="12.5"/>
      <Setter Property="CaretBrush" Value="#E23B2E"/>
    </Style>
    <Style TargetType="PasswordBox">
      <Setter Property="Background" Value="#10131A"/>
      <Setter Property="Foreground" Value="#E7E9ED"/>
      <Setter Property="BorderBrush" Value="#2C3340"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="Padding" Value="9,6"/>
      <Setter Property="FontSize" Value="12.5"/>
      <Setter Property="CaretBrush" Value="#E23B2E"/>
    </Style>
    <Style TargetType="ToggleButton">
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ToggleButton">
            <Border x:Name="track" Width="52" Height="28" CornerRadius="14" Background="#2A303B" BorderBrush="#3A4250" BorderThickness="1">
              <Ellipse x:Name="knob" Width="20" Height="20" Fill="#8A919C" HorizontalAlignment="Left" Margin="4,0,0,0"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsChecked" Value="True">
                <Setter TargetName="track" Property="Background" Value="#2E9E6B"/>
                <Setter TargetName="track" Property="BorderBrush" Value="#3ECF8E"/>
                <Setter TargetName="knob" Property="Fill" Value="#FFFFFF"/>
                <Setter TargetName="knob" Property="HorizontalAlignment" Value="Right"/>
                <Setter TargetName="knob" Property="Margin" Value="0,0,4,0"/>
              </Trigger>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="track" Property="Opacity" Value="0.85"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
  </Window.Resources>

  <Border x:Name="Shell" Margin="18" CornerRadius="14" Background="#0E1014" BorderBrush="#232A35" BorderThickness="1">
    <Border.Effect><DropShadowEffect BlurRadius="28" ShadowDepth="0" Opacity="0.7" Color="#000000"/></Border.Effect>
    <Grid>
      <Grid.RowDefinitions>
        <RowDefinition Height="82"/>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="*"/>
      </Grid.RowDefinitions>

      <Grid x:Name="TitleBar" Grid.Row="0" Background="Transparent">
        <StackPanel Margin="24,0,0,0" VerticalAlignment="Center">
          <StackPanel Orientation="Horizontal">
            <Border Width="4" Height="22" CornerRadius="2" Background="#E23B2E" Margin="0,0,10,0" VerticalAlignment="Center"/>
            <TextBlock Text="ApexDialGuard LITE" Style="{StaticResource H1}"/>
            <Border Background="#1B2029" CornerRadius="4" Padding="6,2" Margin="10,0,0,0" VerticalAlignment="Center">
              <TextBlock Text="轻量版" Style="{StaticResource Muted}" FontSize="10"/>
            </Border>
          </StackPanel>
          <TextBlock Text="安装后开机自动运行 · 托盘常驻 · 关窗口只隐藏" Style="{StaticResource Muted}" Margin="14,5,0,0"/>
        </StackPanel>
        <Button x:Name="BtnClose" Content="✕" Width="40" Height="32" HorizontalAlignment="Right" VerticalAlignment="Top"
                Margin="0,18,18,0" FontSize="13" Padding="0"/>
      </Grid>

      <Border Grid.Row="1" Style="{StaticResource Card}" Margin="22,0,22,0" Padding="14">
        <Grid>
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width="*"/>
            <ColumnDefinition Width="*"/>
            <ColumnDefinition Width="*"/>
            <ColumnDefinition Width="*"/>
          </Grid.ColumnDefinitions>
          <StackPanel Grid.Column="0" Orientation="Horizontal">
            <Ellipse x:Name="DotDial" Width="9" Height="9" Fill="#5B6472" VerticalAlignment="Center"/>
            <StackPanel Margin="9,0,0,0">
              <TextBlock Text="拨号" Style="{StaticResource Muted}"/>
              <TextBlock x:Name="TxtDial" Text="检测中" FontSize="13" Margin="0,2,0,0"/>
            </StackPanel>
          </StackPanel>
          <StackPanel Grid.Column="1" Orientation="Horizontal">
            <Ellipse x:Name="DotNet" Width="9" Height="9" Fill="#5B6472" VerticalAlignment="Center"/>
            <StackPanel Margin="9,0,0,0">
              <TextBlock Text="外网" Style="{StaticResource Muted}"/>
              <TextBlock x:Name="TxtNet" Text="检测中" FontSize="13" Margin="0,2,0,0"/>
            </StackPanel>
          </StackPanel>
          <StackPanel Grid.Column="2" Orientation="Horizontal">
            <Ellipse x:Name="DotGame" Width="9" Height="9" Fill="#5B6472" VerticalAlignment="Center"/>
            <StackPanel Margin="9,0,0,0">
              <TextBlock Text="Apex" Style="{StaticResource Muted}"/>
              <TextBlock x:Name="TxtGame" Text="未运行" FontSize="13" Margin="0,2,0,0"/>
            </StackPanel>
          </StackPanel>
          <StackPanel Grid.Column="3" Orientation="Horizontal">
            <Ellipse x:Name="DotState" Width="9" Height="9" Fill="#5B6472" VerticalAlignment="Center"/>
            <StackPanel Margin="9,0,0,0">
              <TextBlock Text="监控" Style="{StaticResource Muted}"/>
              <TextBlock x:Name="TxtState" Text="已关闭" FontSize="13" Margin="0,2,0,0"/>
            </StackPanel>
          </StackPanel>
        </Grid>
      </Border>

      <Grid Grid.Row="2" Margin="22,14,22,0">
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="*"/>
          <ColumnDefinition Width="14"/>
          <ColumnDefinition Width="*"/>
        </Grid.ColumnDefinitions>

        <Border x:Name="CardBoot" Grid.Column="0" Style="{StaticResource Card}">
          <StackPanel>
            <Grid>
              <TextBlock Text="开机自动拨号" FontSize="14" FontWeight="SemiBold"/>
              <TextBlock x:Name="TxtBootState" Text="已关闭" HorizontalAlignment="Right" FontWeight="SemiBold" Foreground="#8A919C"/>
            </Grid>
            <TextBlock Text="登录后自动拨一次，没连上会重试" Style="{StaticResource Muted}" Margin="0,6,0,0" TextWrapping="Wrap"/>
            <StackPanel Orientation="Horizontal" Margin="0,14,0,0">
              <ToggleButton x:Name="TglBoot" VerticalAlignment="Center"/>
              <TextBlock x:Name="TxtBootHint" Text="重启后依然有效" Style="{StaticResource Muted}" Margin="12,0,0,0" VerticalAlignment="Center"/>
            </StackPanel>
          </StackPanel>
        </Border>

        <Border x:Name="CardAuto" Grid.Column="2" Style="{StaticResource Card}">
          <StackPanel>
            <Grid>
              <TextBlock Text="游戏中自动重连" FontSize="14" FontWeight="SemiBold"/>
              <TextBlock x:Name="TxtAutoState" Text="已关闭" HorizontalAlignment="Right" FontWeight="SemiBold" Foreground="#8A919C"/>
            </Grid>
            <TextBlock Text="托盘里守着，Apex 运行中断网自动重拨" Style="{StaticResource Muted}" Margin="0,6,0,0" TextWrapping="Wrap"/>
            <StackPanel Orientation="Horizontal" Margin="0,14,0,0">
              <ToggleButton x:Name="TglAuto" VerticalAlignment="Center"/>
              <TextBlock x:Name="TxtAutoHint" Text="重启后依然有效" Style="{StaticResource Muted}" Margin="12,0,0,0" VerticalAlignment="Center"/>
            </StackPanel>
          </StackPanel>
        </Border>
      </Grid>

      <Grid Grid.Row="3" Margin="22,14,22,0">
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="*"/>
          <ColumnDefinition Width="14"/>
          <ColumnDefinition Width="*"/>
        </Grid.ColumnDefinitions>
        <Button x:Name="BtnReconnect" Grid.Column="0" Height="52" FontSize="15" FontWeight="SemiBold"
                Background="#E23B2E" BorderBrush="#F0563F" Foreground="#FFFFFF" Content="⚡  立即重连"/>
        <Grid Grid.Column="2">
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width="*"/>
            <ColumnDefinition Width="10"/>
            <ColumnDefinition Width="*"/>
          </Grid.ColumnDefinitions>
          <Button x:Name="BtnInstall" Grid.Column="0" Height="52" FontSize="14" FontWeight="SemiBold"
                  Content="安装" Background="#1F3A2C" BorderBrush="#2E9E6B" Foreground="#7FE3B0"/>
          <Button x:Name="BtnUninstall" Grid.Column="2" Height="52" FontSize="14" FontWeight="SemiBold"
                  Content="卸载" Background="#3A1F22" BorderBrush="#B3444A" Foreground="#F09A9E"/>
        </Grid>
      </Grid>

      <Border Grid.Row="4" Style="{StaticResource Card}" Margin="22,14,22,0" Padding="14">
        <Grid>
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width="Auto"/>
            <ColumnDefinition Width="180"/>
            <ColumnDefinition Width="Auto"/>
            <ColumnDefinition Width="*"/>
            <ColumnDefinition Width="Auto"/>
            <ColumnDefinition Width="150"/>
            <ColumnDefinition Width="Auto"/>
          </Grid.ColumnDefinitions>
          <TextBlock Grid.Column="0" Text="连接名" Style="{StaticResource Muted}" VerticalAlignment="Center" Margin="0,0,8,0"/>
          <TextBox x:Name="TxtConn" Grid.Column="1" Height="32" Margin="0,0,14,0"/>
          <TextBlock Grid.Column="2" Text="账号" Style="{StaticResource Muted}" VerticalAlignment="Center" Margin="0,0,8,0"/>
          <TextBox x:Name="TxtUser" Grid.Column="3" Height="32" Margin="0,0,14,0"/>
          <TextBlock Grid.Column="4" Text="密码" Style="{StaticResource Muted}" VerticalAlignment="Center" Margin="0,0,8,0"/>
          <PasswordBox x:Name="TxtPass" Grid.Column="5" Height="32" Margin="0,0,12,0"/>
          <Button x:Name="BtnSave" Grid.Column="6" Content="保存" Height="32" Padding="18,0"/>
        </Grid>
      </Border>

      <Border Grid.Row="5" Style="{StaticResource Card}" Margin="22,14,22,18" Padding="12">
        <DockPanel>
          <Grid DockPanel.Dock="Top" Margin="2,0,0,6">
            <TextBlock Text="日志" Style="{StaticResource Muted}"/>
            <TextBlock x:Name="TxtHint" Text="" HorizontalAlignment="Right" Style="{StaticResource Muted}" Foreground="#7FE3B0"/>
          </Grid>
          <TextBox x:Name="TxtLog" IsReadOnly="True" Background="#0B0D11" BorderThickness="0"
                   FontFamily="Consolas" FontSize="11" Foreground="#9AA3AF"
                   VerticalScrollBarVisibility="Auto" TextWrapping="NoWrap" Padding="8"/>
        </DockPanel>
      </Border>
    </Grid>
  </Border>
</Window>
'@

$window = [Windows.Markup.XamlReader]::Parse($xaml)
$el = @{}
foreach ($n in @('BtnClose', 'TitleBar', 'DotDial', 'TxtDial', 'DotNet', 'TxtNet', 'DotGame', 'TxtGame', 'DotState', 'TxtState',
        'CardBoot', 'TxtBootState', 'TglBoot', 'TxtBootHint',
        'CardAuto', 'TxtAutoState', 'TglAuto', 'TxtAutoHint',
        'BtnReconnect', 'BtnInstall', 'BtnUninstall',
        'TxtConn', 'TxtUser', 'TxtPass', 'BtnSave', 'TxtLog', 'TxtHint')) {
    $el[$n] = $window.FindName($n)
}

function B([string]$hex) { New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString($hex)) }
$script:Ok = B '#3ECF8E'
$script:Bad = B '#E5484D'
$script:Warn = B '#F5A524'
$script:Idle = B '#5B6472'
$script:Muted2 = B '#8A919C'

$cfg = Get-Config
$el['TxtConn'].Text = $cfg.ConnName
$cred = Get-Cred2
if ($cred) { $el['TxtUser'].Text = $cred.User }

$script:BootOn = $cfg.BootDial
$script:AutoOn = $cfg.AutoReconnect
$script:Online = $null
$script:Probe = $null
$script:ProbeIdx = 0
$script:ProbeFails = 0
$script:NextProbe = $null
$script:GameSeen = (Get-Date).AddMinutes(-10)
$script:Reconnects = 0
$script:Busy = $false
$script:LastAttempt = (Get-Date).AddMinutes(-5)
$script:Child = $null
$script:ReallyExit = $false
$script:Shown = ($Mode -eq 'GUI')

function Refresh-Log {
    if (Test-Path -LiteralPath $Script:LogFile) {
        $el['TxtLog'].Text = (Get-Content -LiteralPath $Script:LogFile -Tail 60 -Encoding UTF8) -join "`r`n"
        $el['TxtLog'].ScrollToEnd()
    }
}

function Set-Text($tb, $text, $brush) { $tb.Text = $text; $tb.Foreground = $brush }

function Update-FeatureCards {
    if ($script:BootOn) {
        $el['CardBoot'].Background = B '#12241C'
        $el['CardBoot'].BorderBrush = $script:Ok
        Set-Text $el['TxtBootState'] '已开启' $script:Ok
        Set-Text $el['TxtBootHint'] '重启后依然有效' $script:Ok
    } else {
        $el['CardBoot'].Background = B '#161A21'
        $el['CardBoot'].BorderBrush = B '#252B36'
        Set-Text $el['TxtBootState'] '已关闭' $script:Idle
        Set-Text $el['TxtBootHint'] '重启后依然有效' $script:Muted2
    }
    if ($script:AutoOn) {
        $el['CardAuto'].Background = B '#12241C'
        $el['CardAuto'].BorderBrush = $script:Ok
        Set-Text $el['TxtAutoState'] '已开启' $script:Ok
        Set-Text $el['TxtAutoHint'] '重启后依然有效' $script:Ok
        Set-Text $el['TxtState'] '运行中' $script:Ok
        $el['DotState'].Fill = $script:Ok
    } else {
        $el['CardAuto'].Background = B '#161A21'
        $el['CardAuto'].BorderBrush = B '#252B36'
        Set-Text $el['TxtAutoState'] '已关闭' $script:Idle
        Set-Text $el['TxtAutoHint'] '重启后依然有效' $script:Muted2
        Set-Text $el['TxtState'] '已关闭' $script:Idle
        $el['DotState'].Fill = $script:Idle
    }
    $el['TglBoot'].IsChecked = [bool]$script:BootOn
    $el['TglAuto'].IsChecked = [bool]$script:AutoOn
}

function Refresh-Status {
    $dial = Get-ConnectedDialName
    if ($dial) { $el['TxtDial'].Text = $dial; $el['DotDial'].Fill = $script:Ok }
    else { $el['TxtDial'].Text = '未连接'; $el['DotDial'].Fill = $script:Bad }

    if ($script:Online -eq $true) { $el['TxtNet'].Text = '正常'; $el['DotNet'].Fill = $script:Ok }
    elseif ($script:Online -eq $false) { $el['TxtNet'].Text = '断开'; $el['DotNet'].Fill = $script:Bad }
    else { $el['TxtNet'].Text = '检测中'; $el['DotNet'].Fill = $script:Warn }

    if (Get-GameRunning) { $script:GameSeen = Get-Date; $el['TxtGame'].Text = '运行中'; $el['DotGame'].Fill = $script:Ok }
    else { $el['TxtGame'].Text = '未运行'; $el['DotGame'].Fill = $script:Idle }
}

function Step-Probe {
    if ($script:Probe) {
        $p = $script:Probe
        if ($p.Task.IsCompleted) {
            $ok = $false
            try { $ok = (-not $p.Task.IsFaulted) -and $p.Client.Connected } catch { }
            try { $p.Client.Close() } catch { }
            $script:Probe = $null
            if ($ok) { $script:Online = $true; $script:ProbeFails = 0 }
            else { $script:ProbeFails++; if ($script:ProbeFails -ge 2) { $script:Online = $false } }
        } elseif (((Get-Date) - $p.Start).TotalMilliseconds -gt 1400) {
            try { $p.Client.Close() } catch { }
            $script:Probe = $null
            $script:ProbeFails++
            if ($script:ProbeFails -ge 2) { $script:Online = $false }
        }
        return
    }
    if ($script:NextProbe -and ((Get-Date) -lt $script:NextProbe)) { return }
    $spec = $Script:Probes[$script:ProbeIdx % $Script:Probes.Count]
    $script:ProbeIdx++
    try {
        $c = New-Object System.Net.Sockets.TcpClient
        $script:Probe = [pscustomobject]@{ Client = $c; Task = $c.ConnectAsync($spec.Host, $spec.Port); Start = (Get-Date) }
    } catch { $script:Probe = $null }
    $script:NextProbe = (Get-Date).AddMilliseconds(500)
}

function Start-ReconnectWorker([switch]$AssumeOffline) {
    if ($script:Busy) { return }
    if (-not (Get-Cred2)) { $el['TxtHint'].Text = '先保存账号密码'; return }
    $script:Busy = $true
    $script:LastAttempt = Get-Date
    $el['TxtHint'].Text = '重连中…'
    $el['BtnReconnect'].IsEnabled = $false
    try {
        $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath, '-Mode', 'Dial')
        if ($AssumeOffline) { $argList += '-AssumeOffline' }
        $script:Child = Start-Process 'powershell.exe' -PassThru -WindowStyle Hidden -ArgumentList $argList
    } catch { $script:Busy = $false }
}

# ---- 托盘

$script:Tray = New-Object System.Windows.Forms.NotifyIcon
$script:Tray.Icon = [System.Drawing.SystemIcons]::Application
$script:Tray.Text = 'ApexDialGuard LITE'
$script:Tray.Visible = $true

$script:Menu = New-Object System.Windows.Forms.ContextMenuStrip
$itemOpen = $script:Menu.Items.Add('打开面板')
$itemDial = $script:Menu.Items.Add('立即重连')
$itemPause = $script:Menu.Items.Add('暂停自动重连')
$itemPause.CheckOnClick = $true
$itemPause.Checked = -not $script:AutoOn
$null = $script:Menu.Items.Add('-')
$itemExit = $script:Menu.Items.Add('退出')
$script:Tray.ContextMenuStrip = $script:Menu

$itemOpen.Add_Click({
        $window.Show()
        $window.WindowState = 'Normal'
        $window.Activate()
        $script:Shown = $true
    })
$itemDial.Add_Click({ Start-ReconnectWorker })
$itemPause.Add_Click({
        $script:AutoOn = -not $itemPause.Checked
        $itemPause.Checked = -not $script:AutoOn
        Save-Config $el['TxtConn'].Text.Trim() $script:BootOn $script:AutoOn
        Update-FeatureCards
        $script:Tray.ShowBalloonTip(2000, $Script:AppName, $(if ($script:AutoOn) { '自动重连已恢复' } else { '自动重连已暂停' }), 'Info')
    })
$itemExit.Add_Click({
        $script:ReallyExit = $true
        Write-Log '用户退出程序'
        $script:Tray.Visible = $false
        $script:Tray.Dispose()
        $window.Close()
        [Windows.Threading.Dispatcher]::CurrentDispatcher.InvokeShutdown()
    })

# ---- 事件

$window.Add_Closing({
        param($s, $e)
        if (-not $script:ReallyExit) {
            $e.Cancel = $true
            $window.Hide()
            $script:Shown = $false
            $script:Tray.ShowBalloonTip(2500, $Script:AppName, '已隐藏到托盘，仍在后台检测。右键托盘图标可退出。', 'Info')
        }
    })
$window.Add_StateChanged({
        if ($window.WindowState -eq 'Minimized') { $window.Hide(); $script:Shown = $false }
    })

$el['BtnClose'].Add_Click({ $window.Hide(); $script:Shown = $false; $script:Tray.ShowBalloonTip(2500, $Script:AppName, '已隐藏到托盘，仍在后台检测', 'Info') })
$el['TitleBar'].Add_MouseLeftButtonDown({ try { $window.DragMove() } catch { } })

$el['TglBoot'].Add_Click({
        $script:BootOn = [bool]$el['TglBoot'].IsChecked
        try {
            if ($script:BootOn -or $script:AutoOn) { Enable-Startup } else { Disable-Startup }
            Save-Config $el['TxtConn'].Text.Trim() $script:BootOn $script:AutoOn
            Write-Log ('开机自动拨号：' + $(if ($script:BootOn) { '开启' } else { '关闭' }))
            $el['TxtHint'].Text = $(if ($script:BootOn) { '开机自动拨号已开启，重启后依然有效' } else { '开机自动拨号已关闭' })
        } catch { $el['TxtHint'].Text = '操作失败：' + $_.Exception.Message }
        Update-FeatureCards
        Refresh-Log
    })

$el['TglAuto'].Add_Click({
        $script:AutoOn = [bool]$el['TglAuto'].IsChecked
        try {
            if ($script:BootOn -or $script:AutoOn) { Enable-Startup } else { Disable-Startup }
            Save-Config $el['TxtConn'].Text.Trim() $script:BootOn $script:AutoOn
            Write-Log ('游戏中自动重连：' + $(if ($script:AutoOn) { '开启' } else { '关闭' }))
            $el['TxtHint'].Text = $(if ($script:AutoOn) { '自动重连已开启，重启后依然有效' } else { '自动重连已关闭' })
        } catch { $el['TxtHint'].Text = '操作失败：' + $_.Exception.Message }
        $itemPause.Checked = -not $script:AutoOn
        Update-FeatureCards
        Refresh-Log
    })

$el['BtnSave'].Add_Click({
        $name = $el['TxtConn'].Text.Trim()
        $user = $el['TxtUser'].Text.Trim()
        $pass = $el['TxtPass'].Password
        if (-not $name) { $el['TxtHint'].Text = '请填连接名'; return }
        if (-not $user) { $el['TxtHint'].Text = '请填账号'; return }
        if ($pass) { Save-Cred $user $pass; $el['TxtPass'].Password = ''; $el['TxtHint'].Text = '账号密码已保存（仅本机）' }
        elseif (-not (Get-Cred2)) { $el['TxtHint'].Text = '请填密码'; return }
        Save-Config $name $script:BootOn $script:AutoOn
        Write-Log ('设置已保存：' + $name)
        Refresh-Log
    })

$el['BtnReconnect'].Add_Click({ Start-ReconnectWorker })

$el['BtnInstall'].Add_Click({
        $name = $el['TxtConn'].Text.Trim()
        $user = $el['TxtUser'].Text.Trim()
        $pass = $el['TxtPass'].Password
        if (-not $name) { $el['TxtHint'].Text = '请先填连接名'; return }
        if (-not (Get-Cred2) -and -not ($user -and $pass)) { $el['TxtHint'].Text = '请先填账号密码'; return }
        if ($user -and $pass) { Save-Cred $user $pass; $el['TxtPass'].Password = '' }
        $script:BootOn = $true
        $script:AutoOn = $true
        Save-Config $name $true $true
        try {
            Enable-Startup
            New-DesktopShortcut
            $el['TxtHint'].Text = '已安装：开机自启 + 自动重连，重启后依然有效'
        } catch {
            $el['TxtHint'].Text = '安装失败：' + $_.Exception.Message
        }
        $itemPause.Checked = $false
        Update-FeatureCards
        Refresh-Log
        $script:Tray.ShowBalloonTip(3000, $Script:AppName, '已安装。以后开机自动运行，关窗口只是隐藏到托盘。', 'Info')
    })

$el['BtnUninstall'].Add_Click({
        $r = [System.Windows.MessageBox]::Show("确定卸载？`n`n两个自动功能都会关闭，开机不再自动运行，桌面快捷方式也会删除（账号密码保留）。", $Script:AppName,
            [System.Windows.MessageBoxButton]::YesNo, [System.Windows.MessageBoxImage]::Question)
        if ($r -ne 'Yes') { return }
        $script:BootOn = $false
        $script:AutoOn = $false
        Disable-Startup
        Save-Config $el['TxtConn'].Text.Trim() $false $false
        if (Test-Path -LiteralPath $Script:DesktopLnk) { Remove-Item -LiteralPath $Script:DesktopLnk -Force -ErrorAction SilentlyContinue }
        Write-Log '已卸载：关闭自启与自动重连'
        $itemPause.Checked = $true
        $el['TxtHint'].Text = '已卸载，开机不再自动运行'
        Update-FeatureCards
        Refresh-Log
    })

# ---- 定时器

$timer = New-Object System.Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromMilliseconds(400)
$timer.Add_Tick({
        Step-Probe
        if ($script:Child) {
            try {
                if ($script:Child.HasExited) {
                    $script:Child = $null
                    $script:Busy = $false
                    $el['BtnReconnect'].IsEnabled = $true
                    $el['TxtHint'].Text = '重连完成'
                    Refresh-Log
                }
            } catch { }
        }
        if ($script:AutoOn -and -not $script:Busy -and $script:Online -eq $false -and $script:ProbeFails -ge 2 -and ((Get-Date) - $script:LastAttempt).TotalSeconds -gt 8) {
            if (((Get-Date) - $script:GameSeen).TotalSeconds -lt 120) {
                $script:Reconnects++
                Write-Log ('自动重连触发（第 ' + $script:Reconnects + ' 次）')
                Start-ReconnectWorker -AssumeOffline
            }
        }
    })
$timer.Start()

$timer2 = New-Object System.Windows.Threading.DispatcherTimer
$timer2.Interval = [TimeSpan]::FromSeconds(2)
$timer2.Add_Tick({ Refresh-Status })
$timer2.Start()

Update-FeatureCards
Refresh-Status
Refresh-Log

if ($Mode -eq 'GUI') {
    Write-Log '面板已打开'
    $script:Shown = $true
    $null = $window.ShowDialog()
} else {
    Write-Log '已在托盘后台运行'
    $script:Tray.ShowBalloonTip(3000, $Script:AppName, '后台运行中：游戏断网会自动重连，右键托盘可退出。', 'Info')
    [Windows.Threading.Dispatcher]::Run()
}
