#requires -Version 5.1
<#
    ApexDialGuard FULL  v1.0
    ================================================================
    面向「拨号上网（PPPoE）」玩家的自动重连小工具。

    EA 的反作弊（Javelin）在游戏启动时会重置网络栈，把 PPPoE 会话打断；
    Windows 又不会自动重拨，于是表现为「网还连着但没有网」，
    必须手动断开再连一次。本工具做的就是你手动那套动作，并且自动化。

    功能：
      - 图形界面配置自己的拨号连接名、账号、密码
      - 守护进程：游戏运行中每 2 秒探测，断网 6 秒内自动断开重拨
      - 空闲时 45 秒阈值，避免误伤
      - 开机 / 登录后自动拨号
      - 凭据使用 Windows DPAPI 加密，仅本机当前用户可解密

    模式：
      -Mode GUI        图形界面（默认，双击启动.cmd 就是这个）
      -Mode Guard      后台守护（计划任务调用，不要手动开）
      -Mode Status     命令行状态
      -Mode Dial       立即确保联网
      -Mode Test       断开→重拨 自测
      -Mode Install    安装守护任务
      -Mode Uninstall  卸载
      -Mode Pause      暂停自动重拨
      -Mode Resume     恢复
#>
[CmdletBinding()]
param(
    [ValidateSet('GUI', 'Guard', 'Status', 'Dial', 'Test', 'Install', 'Uninstall', 'Pause', 'Resume', 'Toast')]
    [string]$Mode = 'GUI',
    [ValidateSet('down', 'ok', 'timeout')]
    [string]$Kind = 'down',
    [switch]$Yes
)

$ErrorActionPreference = 'Continue'
$Script:AppName = 'ApexDialGuard FULL'
$Script:Version = '1.1.1'
$Script:DataDir = Join-Path $env:LOCALAPPDATA 'ApexDialGuard'
$Script:ConfigFile = Join-Path $Script:DataDir 'config.json'
$Script:CredFile = Join-Path $Script:DataDir 'cred.dat'
$Script:LogFile = Join-Path $Script:DataDir 'guard.log'
$Script:PauseFile = Join-Path $Script:DataDir 'paused.flag'
$Script:TaskName = 'ApexDialGuard'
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
        if ((Test-Path -LiteralPath $Script:LogFile) -and ((Get-Item -LiteralPath $Script:LogFile).Length -gt 1MB)) {
            Move-Item -LiteralPath $Script:LogFile -Destination ($Script:LogFile + '.1') -Force
        }
        Add-Content -LiteralPath $Script:LogFile -Value $line -Encoding UTF8
    } catch { }
}

function Write-Both([string]$Message) {
    Write-Log $Message
    Write-Host ('  ' + $Message)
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
    # 优先用配置里的连接名判断：只要这个接口拿到了 IP，就算已连接。
    # 不依赖名字里的关键词，也不受系统语言影响。
    try {
        $cfg = Get-Config
        if ($cfg -and $cfg.ConnName) {
            $ip = Get-NetIPAddress -InterfaceAlias $cfg.ConnName -AddressFamily IPv4 -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($ip) { return $cfg.ConnName }
        }
    } catch { }

    # 兜底：扫一遍网络位置，按常见关键词猜
    try {
        foreach ($p in (Get-NetConnectionProfile -ErrorAction SilentlyContinue)) {
            if ($p.InterfaceAlias -and $p.InterfaceAlias -eq $p.Name) {
                if ($p.Name -match '宽带|拨号|连接|PPPoE|Broadband|Dial|ADSL|WAN|PPP') { return $p.Name }
            }
        }
    } catch { }
    return $null
}

function Get-DialConnections {
    $names = New-Object System.Collections.Generic.List[string]
    $pbks = @(
        (Join-Path $env:APPDATA 'Microsoft\Network\Connections\Pbk\rasphone.pbk'),
        (Join-Path $env:ProgramData 'Microsoft\Network\Connections\Pbk\rasphone.pbk')
    )
    foreach ($pbk in $pbks) {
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
    $name = ''
    $toast = $true
    if (Test-Path -LiteralPath $Script:ConfigFile) {
        try {
            $o = Get-Content -LiteralPath $Script:ConfigFile -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($o.ConnName) { $name = [string]$o.ConnName }
            if ($null -ne $o.Toast) { $toast = [bool]$o.Toast }
        } catch { }
    }
    if (-not $name) {
        $conns = Get-DialConnections
        $name = if ($conns.Count -gt 0) { $conns[0] } else { '宽带连接' }
    }
    return [pscustomobject]@{ ConnName = $name; Toast = $toast }
}

function Save-Config([string]$Name, $Toast) {
    Initialize-DataDir
    # 没显式传 Toast 就沿用配置文件里现有的值，避免保存连接名时把开关重置
    if ($null -eq $Toast) { $Toast = (Get-Config).Toast }
    [pscustomobject]@{ ConnName = $Name; Toast = [bool]$Toast } |
        ConvertTo-Json | Set-Content -LiteralPath $Script:ConfigFile -Encoding UTF8
}

function ConvertTo-Plain([Security.SecureString]$Secure) {
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($Secure)
    try { return [Runtime.InteropServices.Marshal]::PtrToStringAuto($bstr) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
}

function Save-Cred([string]$U, [string]$P) {
    Initialize-DataDir
    $sec = ConvertTo-SecureString $P -AsPlainText -Force
    $enc = ConvertFrom-SecureString $sec
    [pscustomobject]@{ User = $U; Pass = $enc; Saved = (Get-Date).ToString('s') } |
        ConvertTo-Json | Set-Content -LiteralPath $Script:CredFile -Encoding UTF8
}

function Get-Cred2 {
    if (-not (Test-Path -LiteralPath $Script:CredFile)) { return $null }
    try {
        $o = Get-Content -LiteralPath $Script:CredFile -Raw -Encoding UTF8 | ConvertFrom-Json
        $sec = ConvertTo-SecureString $o.Pass
        return [pscustomobject]@{ User = $o.User; Password = (ConvertTo-Plain $sec) }
    } catch { return $null }
}

# ================================================================ 拨号动作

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
    if (-not $c) { Write-Both '缺少账号密码，无法拨号'; return $false }
    for ($i = 1; $i -le $Attempts; $i++) {
        try {
            $out = (& rasdial $Name $c.User $c.Password 2>&1) -join ' '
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

function Show-Toast([string]$Kind) {
    try {
        $cfg = Get-Config
        if (-not $cfg.Toast) { return }
        $self = $PSCommandPath
        if (-not $self -or -not (Test-Path -LiteralPath $self)) { $self = Join-Path $Script:DataDir 'ApexDialGuard.ps1' }
        Start-Process 'powershell.exe' -WindowStyle Hidden -ArgumentList @(
            '-NoProfile', '-STA', '-ExecutionPolicy', 'Bypass', '-File', $self, '-Mode', 'Toast', '-Kind', $Kind
        ) | Out-Null
    } catch { }
}

function Ensure-Online([string]$Name, [switch]$KnownOffline) {
    # 守护已经确认断网时跳过重复探测，省掉最多 2.7 秒
    if (-not $KnownOffline -and (Test-Internet)) { return $true }
    Write-Log ('检测到断网，开始恢复（连接：' + $Name + '）')
    Show-Toast 'down'
    # 无条件断开：僵尸会话在 RAS 里仍显示已连接，但接口没有 IP，
    # 不显式断开的话，后面怎么拨都拿不到地址。
    Disconnect-Dial $Name
    Write-Log '已发送断开指令'
    if (Connect-Dial $Name) {
        for ($i = 0; $i -lt 10; $i++) {
            if (Test-Internet) {
                Write-Log '已恢复联网'
                Show-Toast 'ok'
                return $true
            }
            Start-Sleep -Milliseconds 500
        }
    }
    Write-Log '恢复失败，等待下次重试'
    Show-Toast 'timeout'
    return $false
}

# ================================================================ 守护

function Invoke-Guard {
    Initialize-DataDir
    $mutex = $null
    try {
        $mutex = New-Object System.Threading.Mutex($false, 'ApexDialGuard-Watch')
        if (-not $mutex.WaitOne(0)) { return }
    } catch { }

    $cfg = Get-Config
    $name = $cfg.ConnName
    Write-Log ('守护启动（连接：' + $name + '）')
    Start-Sleep -Seconds (10)

    $fail = 0
    $lastGame = Get-Date
    $lastRestore = (Get-Date).AddMinutes(-1)
    $probeTick = 0
    try {
        while ($true) {
            if (Test-Path -LiteralPath $Script:PauseFile) { Start-Sleep -Seconds 30; continue }

            # 每 0.5 秒醒一次，先看游戏在不在，再决定要不要探测网络。
            # 这样游戏刚启动时最多 0.5 秒就能切到快节奏，不会因为"睡 15 秒"漏掉断网。
            $inGame = Get-GameRunning
            if ($inGame) {
                $lastGame = Get-Date
                $probeEvery = 1
            } else {
                $probeEvery = if (((Get-Date) - $lastGame).TotalSeconds -lt 60) { 4 } else { 10 }
            }
            $threshold = 2

            $probeTick++
            if ($probeTick -ge $probeEvery) {
                $probeTick = 0
                if (Test-Internet) {
                    if ($fail -ge $threshold) { Write-Log '网络已恢复' }
                    $fail = 0
                } else {
                    $fail++
                    if ($fail -ge $threshold -and ((Get-Date) - $lastRestore).TotalSeconds -gt 8) {
                        $lastRestore = Get-Date
                        Write-Log ('连续 ' + $fail + ' 次探测失败（' + $(if ($inGame) { '游戏中' } else { '空闲' }) + '），执行断开重拨')
                        Ensure-Online $name -KnownOffline | Out-Null
                        $fail = 0
                    }
                }
            }
            Start-Sleep -Milliseconds 500
        }
    } finally {
        if ($mutex) { try { $mutex.ReleaseMutex() } catch { } }
    }
}

# ================================================================ 计划任务

function Test-TaskInstalled {
    return [bool](Get-ScheduledTask -TaskName $Script:TaskName -ErrorAction SilentlyContinue)
}

function Test-GuardRunning {
    foreach ($p in (Get-Process -Name powershell -ErrorAction SilentlyContinue)) {
        try {
            $c = Get-CimInstance Win32_Process -Filter ("ProcessId=" + $p.Id) -ErrorAction Stop
            if ($c.CommandLine -match 'ApexDialGuard\.ps1' -and $c.CommandLine -match '\-Mode\s+Guard') { return $true }
        } catch { }
    }
    return $false
}

function Install-Guard {
    Initialize-DataDir
    $self = $PSCommandPath
    $installed = Join-Path $Script:DataDir 'ApexDialGuard.ps1'
    if ($self -and ($self -ne $installed)) { Copy-Item -LiteralPath $self -Destination $installed -Force }

    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument ('-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $installed + '" -Mode Guard')
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User ($env:USERDOMAIN + '\' + $env:USERNAME)
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
        -MultipleInstances IgnoreNew -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1) -ExecutionTimeLimit ([TimeSpan]::Zero)
    $principal = New-ScheduledTaskPrincipal -UserId ($env:USERDOMAIN + '\' + $env:USERNAME) -LogonType Interactive -RunLevel Limited

    Register-ScheduledTask -TaskName $Script:TaskName -Action $action -Trigger $trigger -Settings $settings -Principal $principal -Force | Out-Null
    Start-ScheduledTask -TaskName $Script:TaskName
    Write-Log '守护任务已安装并启动'
    return $true
}

function Uninstall-Guard {
    try { Stop-ScheduledTask -TaskName $Script:TaskName -ErrorAction SilentlyContinue } catch { }
    try { Unregister-ScheduledTask -TaskName $Script:TaskName -Confirm:$false -ErrorAction SilentlyContinue | Out-Null } catch { }
    foreach ($p in (Get-Process -Name powershell -ErrorAction SilentlyContinue)) {
        try {
            $c = Get-CimInstance Win32_Process -Filter ("ProcessId=" + $p.Id) -ErrorAction Stop
            if ($c.CommandLine -match 'ApexDialGuard\.ps1' -and $c.CommandLine -match '\-Mode\s+Guard') { Stop-Process -Id $p.Id -Force }
        } catch { }
    }
    Write-Log '守护任务已卸载'
}

# ================================================================ 命令行

function Invoke-Cli {
    $cfg = Get-Config
    switch ($Mode) {
        'Status' {
            Write-Host ''
            Write-Host ('== ' + $Script:AppName + ' v' + $Script:Version + ' ==') -ForegroundColor Cyan
            Write-Host ('  连接名：' + $cfg.ConnName)
            Write-Host ('  当前在线连接：' + (Get-ConnectedDialName))
            Write-Host ('  外网可达：' + (Test-Internet))
            Write-Host ('  游戏运行：' + (Get-GameRunning))
            Write-Host ('  守护任务：' + (Test-TaskInstalled) + ' / 进程：' + (Test-GuardRunning))
            $c = Get-Cred2
            Write-Host ('  账号：' + $(if ($c) { $c.User } else { '(未保存)' }))
            Write-Host ''
        }
        'Dial' { if (Ensure-Online $cfg.ConnName) { Write-Host '  已联网' -ForegroundColor Green } else { Write-Host '  恢复失败' -ForegroundColor Red } }
        'Test' {
            $t0 = Get-Date
            Write-Both ('开始测试：' + $cfg.ConnName)
            Disconnect-Dial $cfg.ConnName
            $ok = Ensure-Online $cfg.ConnName
            $sec = ((Get-Date) - $t0).TotalSeconds
            Write-Both ('测试结束：' + $(if ($ok) { '成功' } else { '失败' }) + '，总耗时 ' + $sec.ToString('0.0') + ' 秒')
        }
        'Install' {
            if (-not (Get-Cred2)) { Write-Host '  先保存账号密码' -ForegroundColor Red; return }
            if (Install-Guard) { Write-Host '  已安装' -ForegroundColor Green }
        }
        'Uninstall' { Uninstall-Guard; Write-Host '  已卸载' -ForegroundColor Green }
        'Pause' { New-Item -ItemType File -Path $Script:PauseFile -Force | Out-Null; Write-Host '  自动重拨已暂停' }
        'Resume' { Remove-Item -LiteralPath $Script:PauseFile -Force -ErrorAction SilentlyContinue; Write-Host '  自动重拨已恢复' }
    }
}

# ================================================================ 界面

function Start-Gui {
    Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Xaml -ErrorAction Stop
    try {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public class DpiHelper {
    [DllImport("shcore.dll")] public static extern int SetProcessDpiAwareness(int value);
    public static void Enable() { try { SetProcessDpiAwareness(2); } catch { } }
}
'@ -ErrorAction SilentlyContinue
        [DpiHelper]::Enable()
    } catch { }

    $xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="ApexDialGuard FULL" Width="820" Height="744"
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
                    BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="7">
              <ContentPresenter Margin="{TemplateBinding Padding}" HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="bd" Property="Background" Value="#2A313D"/>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False">
                <Setter Property="Opacity" Value="0.45"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="Primary" TargetType="Button">
      <Setter Property="Foreground" Value="#FFFFFF"/>
      <Setter Property="Background" Value="#E23B2E"/>
      <Setter Property="BorderBrush" Value="#F0563F"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="Padding" Value="18,0"/>
      <Setter Property="FontSize" Value="12.5"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="bd" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}"
                    BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="7">
              <ContentPresenter Margin="{TemplateBinding Padding}" HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="bd" Property="Background" Value="#F0563F"/>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False">
                <Setter Property="Opacity" Value="0.45"/>
              </Trigger>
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
      <Setter Property="Padding" Value="9,7"/>
      <Setter Property="FontSize" Value="13"/>
      <Setter Property="CaretBrush" Value="#E23B2E"/>
    </Style>
    <Style TargetType="ToggleButton">
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ToggleButton">
            <Border x:Name="track" Width="46" Height="24" CornerRadius="12" Background="#2A303B" BorderBrush="#3A4250" BorderThickness="1">
              <Ellipse x:Name="knob" Width="18" Height="18" Fill="#8A919C" HorizontalAlignment="Left" Margin="3,0,0,0"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsChecked" Value="True">
                <Setter TargetName="track" Property="Background" Value="#2E9E6B"/>
                <Setter TargetName="track" Property="BorderBrush" Value="#3ECF8E"/>
                <Setter TargetName="knob" Property="Fill" Value="#FFFFFF"/>
                <Setter TargetName="knob" Property="HorizontalAlignment" Value="Right"/>
                <Setter TargetName="knob" Property="Margin" Value="0,0,3,0"/>
              </Trigger>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="track" Property="Opacity" Value="0.85"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style TargetType="PasswordBox">
      <Setter Property="Background" Value="#10131A"/>
      <Setter Property="Foreground" Value="#E7E9ED"/>
      <Setter Property="BorderBrush" Value="#2C3340"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="Padding" Value="9,7"/>
      <Setter Property="FontSize" Value="13"/>
      <Setter Property="CaretBrush" Value="#E23B2E"/>
    </Style>
  </Window.Resources>

  <Border x:Name="Shell" Margin="18" CornerRadius="14" Background="#0E1014" BorderBrush="#232A35" BorderThickness="1">
    <Border.Effect>
      <DropShadowEffect BlurRadius="28" ShadowDepth="0" Opacity="0.7" Color="#000000"/>
    </Border.Effect>
    <Grid>
      <Grid.RowDefinitions>
        <RowDefinition Height="84"/>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="*"/>
        <RowDefinition Height="Auto"/>
      </Grid.RowDefinitions>

      <!-- 标题栏 -->
      <Grid x:Name="TitleBar" Grid.Row="0" Background="Transparent">
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="*"/>
          <ColumnDefinition Width="Auto"/>
        </Grid.ColumnDefinitions>
        <StackPanel Grid.Column="0" Margin="24,0,0,0" VerticalAlignment="Center">
          <StackPanel Orientation="Horizontal">
            <Border Width="4" Height="22" CornerRadius="2" Background="#E23B2E" Margin="0,0,10,0" VerticalAlignment="Center"/>
            <TextBlock Text="ApexDialGuard FULL" Style="{StaticResource H1}"/>
            <Border Background="#1B2029" CornerRadius="4" Padding="6,2" Margin="10,0,0,0" VerticalAlignment="Center">
              <TextBlock Text="v1.1.1" Style="{StaticResource Muted}" FontSize="10"/>
            </Border>
          </StackPanel>
          <TextBlock Text="反作弊打断拨号后自动重连 · 开机自动拨号" Style="{StaticResource Muted}" Margin="14,6,0,0"/>
        </StackPanel>
        <Button x:Name="BtnClose" Grid.Column="1" Content="✕" Width="40" Height="32" Margin="0,18,18,0"
                VerticalAlignment="Top" FontSize="13" Padding="0"/>
      </Grid>

      <!-- 状态 -->
      <Border Grid.Row="1" Style="{StaticResource Card}" Margin="22,0,22,0">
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
              <TextBlock Text="拨号连接" Style="{StaticResource Muted}"/>
              <TextBlock x:Name="TxtDial" Text="检测中" FontSize="13.5" Margin="0,2,0,0"/>
            </StackPanel>
          </StackPanel>
          <StackPanel Grid.Column="1" Orientation="Horizontal">
            <Ellipse x:Name="DotNet" Width="9" Height="9" Fill="#5B6472" VerticalAlignment="Center"/>
            <StackPanel Margin="9,0,0,0">
              <TextBlock Text="外网" Style="{StaticResource Muted}"/>
              <TextBlock x:Name="TxtNet" Text="检测中" FontSize="13.5" Margin="0,2,0,0"/>
            </StackPanel>
          </StackPanel>
          <StackPanel Grid.Column="2" Orientation="Horizontal">
            <Ellipse x:Name="DotGame" Width="9" Height="9" Fill="#5B6472" VerticalAlignment="Center"/>
            <StackPanel Margin="9,0,0,0">
              <TextBlock Text="Apex" Style="{StaticResource Muted}"/>
              <TextBlock x:Name="TxtGame" Text="未运行" FontSize="13.5" Margin="0,2,0,0"/>
            </StackPanel>
          </StackPanel>
          <StackPanel Grid.Column="3" Orientation="Horizontal">
            <Ellipse x:Name="DotGuard" Width="9" Height="9" Fill="#5B6472" VerticalAlignment="Center"/>
            <StackPanel Margin="9,0,0,0">
              <TextBlock Text="守护" Style="{StaticResource Muted}"/>
              <TextBlock x:Name="TxtGuard" Text="未安装" FontSize="13.5" Margin="0,2,0,0"/>
            </StackPanel>
          </StackPanel>
        </Grid>
      </Border>

      <!-- 设置 -->
      <Border Grid.Row="2" Style="{StaticResource Card}" Margin="22,14,22,0">
        <StackPanel>
          <StackPanel Orientation="Horizontal" Margin="0,0,0,12">
            <TextBlock Text="拨号设置" FontWeight="SemiBold"/>
            <TextBlock Text="填写你自己的拨号账号，仅保存在本机" Style="{StaticResource Muted}" Margin="12,0,0,0" VerticalAlignment="Center"/>
          </StackPanel>
          <Grid>
            <Grid.ColumnDefinitions>
              <ColumnDefinition Width="Auto"/>
              <ColumnDefinition Width="*"/>
              <ColumnDefinition Width="Auto"/>
            </Grid.ColumnDefinitions>
            <Grid.RowDefinitions>
              <RowDefinition Height="Auto"/>
              <RowDefinition Height="Auto"/>
              <RowDefinition Height="Auto"/>
            </Grid.RowDefinitions>
            <TextBlock Grid.Row="0" Grid.Column="0" Text="连接名" VerticalAlignment="Center" Margin="0,0,12,10" Style="{StaticResource Muted}"/>
            <TextBox x:Name="TxtConn" Grid.Row="0" Grid.Column="1" Height="34" Margin="0,0,10,10"/>
            <Button x:Name="BtnDetect" Grid.Row="0" Grid.Column="2" Content="自动检测" Height="34" Margin="0,0,0,10"/>

            <TextBlock Grid.Row="1" Grid.Column="0" Text="账号" VerticalAlignment="Center" Margin="0,0,12,10" Style="{StaticResource Muted}"/>
            <TextBox x:Name="TxtUser" Grid.Row="1" Grid.Column="1" Grid.ColumnSpan="2" Height="34" Margin="0,0,0,10"/>

            <TextBlock Grid.Row="2" Grid.Column="0" Text="密码" VerticalAlignment="Center" Margin="0,0,12,0" Style="{StaticResource Muted}"/>
            <PasswordBox x:Name="TxtPass" Grid.Row="2" Grid.Column="1" Grid.ColumnSpan="2" Height="34"/>
          </Grid>
          <StackPanel Orientation="Horizontal" Margin="0,16,0,0">
            <TextBlock Text="断网提示" VerticalAlignment="Center" Style="{StaticResource Muted}" Width="60"/>
            <ToggleButton x:Name="TglToast" VerticalAlignment="Center"/>
            <TextBlock x:Name="TxtToastHint" Text="断网时在屏幕左上角提示" Style="{StaticResource Muted}" Margin="10,0,0,0" VerticalAlignment="Center"/>
          </StackPanel>
          <StackPanel Orientation="Horizontal" Margin="0,16,0,0">
            <Button x:Name="BtnInstall" Content="保存并安装守护" Style="{StaticResource Primary}" Height="36" Padding="18,0"/>
            <TextBlock x:Name="TxtHint" Text="" Style="{StaticResource Muted}" Margin="14,0,0,0" VerticalAlignment="Center"/>
          </StackPanel>
        </StackPanel>
      </Border>

      <!-- 操作 -->
      <StackPanel Grid.Row="3" Orientation="Horizontal" Margin="22,14,22,0">
        <Button x:Name="BtnDial" Content="立即重连" Height="34" Padding="16,0"/>
        <Button x:Name="BtnTest" Content="测试重连" Height="34" Padding="16,0" Margin="10,0,0,0"/>
        <Button x:Name="BtnPause" Content="暂停守护" Height="34" Padding="16,0" Margin="10,0,0,0"/>
        <Button x:Name="BtnLog" Content="打开日志" Height="34" Padding="16,0" Margin="10,0,0,0"/>
        <Button x:Name="BtnUninstall" Content="卸载" Height="34" Padding="16,0" Margin="10,0,0,0"/>
      </StackPanel>

      <!-- 日志 -->
      <Border Grid.Row="4" Style="{StaticResource Card}" Margin="22,14,22,0" Padding="14">
        <DockPanel>
          <TextBlock DockPanel.Dock="Top" Text="运行日志" Style="{StaticResource Muted}" Margin="2,0,0,8"/>
          <TextBox x:Name="TxtLog" IsReadOnly="True" Background="#0B0D11" BorderThickness="0"
                   FontFamily="Consolas" FontSize="11.5" Foreground="#9AA3AF"
                   VerticalScrollBarVisibility="Auto" TextWrapping="NoWrap" Padding="10"/>
        </DockPanel>
      </Border>

      <TextBlock Grid.Row="5" Style="{StaticResource Muted}" Margin="24,10,24,18" FontSize="11"
                 Text="凭据使用 Windows DPAPI 加密，仅本机当前用户可解密 · 不联网、不上传任何数据"/>
    </Grid>
  </Border>
</Window>
'@

    $window = [Windows.Markup.XamlReader]::Parse($xaml)
    $el = @{}
    foreach ($n in @('BtnClose', 'TitleBar', 'DotDial', 'TxtDial', 'DotNet', 'TxtNet', 'DotGame', 'TxtGame',
            'DotGuard', 'TxtGuard', 'TxtConn', 'BtnDetect', 'TxtUser', 'TxtPass', 'BtnInstall', 'TxtHint',
            'BtnDial', 'BtnTest', 'BtnPause', 'BtnLog', 'BtnUninstall', 'TxtLog')) {
        $el[$n] = $window.FindName($n)
    }

    $script:Online = $null
    $script:Probe = $null
    $script:ProbeIdx = 0
    $script:ProbeFails = 0
    $script:GuardOk = $false
    $script:Ticks = 0
    $script:BrushOk = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#3ECF8E'))
    $script:BrushBad = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#E5484D'))
    $script:BrushWarn = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#F5A524'))
    $script:BrushIdle = New-Object Windows.Media.SolidColorBrush ([Windows.Media.ColorConverter]::ConvertFromString('#5B6472'))

    $cfg = Get-Config
    $el['TxtConn'].Text = $cfg.ConnName
    $el['TxtUser'].Text = ''
    $user = Get-Cred2
    if ($user) { $el['TxtUser'].Text = $user.User }
    $el['TglToast'].IsChecked = [bool]$cfg.Toast
    if (-not $cfg.Toast) { $el['TxtToastHint'].Text = '已关闭，不再提示' }

    function Refresh-Log {
        if (Test-Path -LiteralPath $Script:LogFile) {
            $lines = Get-Content -LiteralPath $Script:LogFile -Tail 40 -Encoding UTF8
            $el['TxtLog'].Text = ($lines -join "`r`n")
            $el['TxtLog'].ScrollToEnd()
        }
    }

    function Set-Dot($dot, $state) {
        switch ($state) {
            'ok' { $dot.Fill = $script:BrushOk }
            'warn' { $dot.Fill = $script:BrushWarn }
            'bad' { $dot.Fill = $script:BrushBad }
            default { $dot.Fill = $script:BrushIdle }
        }
    }

    function Refresh-Status {
        $script:Ticks++

        # 拨号
        $dial = Get-ConnectedDialName
        if ($dial) { $el['TxtDial'].Text = $dial; Set-Dot $el['DotDial'] 'ok' }
        else { $el['TxtDial'].Text = '未连接'; Set-Dot $el['DotDial'] 'bad' }

        # 外网
        if ($script:Online -eq $true) { $el['TxtNet'].Text = '正常'; Set-Dot $el['DotNet'] 'ok' }
        elseif ($script:Online -eq $false) { $el['TxtNet'].Text = '断开'; Set-Dot $el['DotNet'] 'bad' }
        else { $el['TxtNet'].Text = '检测中'; Set-Dot $el['DotNet'] 'warn' }

        # 游戏
        if (Get-GameRunning) { $el['TxtGame'].Text = '运行中'; Set-Dot $el['DotGame'] 'ok' }
        else { $el['TxtGame'].Text = '未运行'; Set-Dot $el['DotGame'] 'warn' }

        # 守护（每 10 个 tick 查一次，避免卡顿）
        if (($script:Ticks % 10) -eq 1) { $script:GuardOk = (Test-GuardRunning) }
        if ($script:GuardOk) { $el['TxtGuard'].Text = '运行中'; Set-Dot $el['DotGuard'] 'ok' }
        elseif (Test-TaskInstalled) { $el['TxtGuard'].Text = '已装未运行'; Set-Dot $el['DotGuard'] 'warn' }
        else { $el['TxtGuard'].Text = '未安装'; Set-Dot $el['DotGuard'] 'bad' }

        # 暂停按钮文字
        $el['BtnPause'].Content = if (Test-Path -LiteralPath $Script:PauseFile) { '恢复守护' } else { '暂停守护' }
    }

    # 非阻塞连通性探测：避免界面卡住
    function Step-Probe {
        if ($script:Probe) {
            $p = $script:Probe
            if ($p.Task.IsCompleted) {
                $ok = $false
                try { $ok = (-not $p.Task.IsFaulted) -and $p.Client.Connected } catch { }
                try { $p.Client.Close() } catch { }
                $script:Probe = $null
                if ($ok) {
                    $script:Online = $true
                    $script:ProbeFails = 0
                } else {
                    $script:ProbeFails++
                    if ($script:ProbeFails -ge 2) { $script:Online = $false }
                }
            } elseif (((Get-Date) - $p.Start).TotalMilliseconds -gt 1500) {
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
            $t = $c.ConnectAsync($spec.Host, $spec.Port)
            $script:Probe = [pscustomobject]@{ Client = $c; Task = $t; Start = (Get-Date) }
        } catch {
            $script:Probe = $null
            $script:ProbeFails++
            if ($script:ProbeFails -ge 2) { $script:Online = $false }
        }
        $script:NextProbe = (Get-Date).AddMilliseconds(900)
    }

    # 事件
    $el['BtnClose'].Add_Click({ $window.Close() })
    $el['TitleBar'].Add_MouseLeftButtonDown({ try { $window.DragMove() } catch { } })

    $el['BtnDetect'].Add_Click({
            $conns = Get-DialConnections
            $dial = Get-ConnectedDialName
            if ($dial) { $el['TxtConn'].Text = $dial }
            elseif ($conns.Count -gt 0) { $el['TxtConn'].Text = $conns[0] }
            else { $el['TxtConn'].Text = '宽带连接' }
            $el['TxtHint'].Text = if ($conns.Count -gt 0) { '找到：' + ($conns -join '、') } else { '没找到 PPPoE 连接（可能是路由器拨号）' }
        })

    $el['BtnInstall'].Add_Click({
            $name = $el['TxtConn'].Text.Trim()
            $user = $el['TxtUser'].Text.Trim()
            $pass = $el['TxtPass'].Password
            if (-not $name) { $el['TxtHint'].Text = '请填写连接名'; return }
            if (-not $user) { $el['TxtHint'].Text = '请填写拨号账号'; return }
            if (-not $pass) {
                if (-not (Get-Cred2)) { $el['TxtHint'].Text = '请填写密码'; return }
            }
            try {
                Save-Config $name
                if ($user -and $pass) { Save-Cred $user $pass }
                Install-Guard | Out-Null
                $el['TxtHint'].Text = '已安装，下次开机自动拨号'
                $el['TxtPass'].Password = ''
                $script:GuardOk = (Test-GuardRunning)
                $el['TxtGuard'].Text = if ($script:GuardOk) { '运行中' } else { '已安装' }
            } catch {
                $el['TxtHint'].Text = '安装失败：' + $_.Exception.Message
            }
            Refresh-Log
        })

    $el['TglToast'].Add_Click({
            $on = [bool]$el['TglToast'].IsChecked
            $c = Get-Config
            Save-Config $c.ConnName $on
            $el['TxtToastHint'].Text = if ($on) { '断网时在屏幕左上角提示' } else { '已关闭，不再提示' }
            Write-Log ('断网提示：' + $(if ($on) { '开启' } else { '关闭' }))
            Refresh-Log
        })
    $el['BtnDial'].Add_Click({
            $name = $el['TxtConn'].Text.Trim()
            $el['TxtHint'].Text = '正在检查…'
            $ok = Ensure-Online $name
            $el['TxtHint'].Text = if ($ok) { '已联网' } else { '恢复失败，请看日志' }
            Refresh-Log
        })

    $script:TestProc = $null
    $el['BtnTest'].Add_Click({
            if ($script:TestProc -and -not $script:TestProc.HasExited) { return }
            if (-not (Get-Cred2)) { $el['TxtHint'].Text = '请先保存账号密码'; return }
            $installed = Join-Path $Script:DataDir 'ApexDialGuard.ps1'
            if (-not (Test-Path -LiteralPath $installed)) { $installed = $PSCommandPath }
            $script:TestProc = Start-Process 'powershell.exe' -PassThru -WindowStyle Hidden -ArgumentList @(
                '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $installed, '-Mode', 'Test', '-Yes'
            )
            $el['TxtHint'].Text = '测试中：会断开约 15 秒'
            $el['BtnTest'].IsEnabled = $false
            $el['BtnTest'].Content = '测试中…'
        })

    $el['BtnPause'].Add_Click({
            if (Test-Path -LiteralPath $Script:PauseFile) {
                Remove-Item -LiteralPath $Script:PauseFile -Force -ErrorAction SilentlyContinue
                $el['TxtHint'].Text = '已恢复自动重拨'
            } else {
                New-Item -ItemType File -Path $Script:PauseFile -Force | Out-Null
                $el['TxtHint'].Text = '已暂停自动重拨'
            }
            $el['BtnPause'].Content = if (Test-Path -LiteralPath $Script:PauseFile) { '恢复守护' } else { '暂停守护' }
        })

    $el['BtnLog'].Add_Click({
            if (Test-Path -LiteralPath $Script:LogFile) { Start-Process notepad.exe -ArgumentList ('"' + $Script:LogFile + '"') }
        })

    $el['BtnUninstall'].Add_Click({
            $r = [System.Windows.MessageBox]::Show('确定卸载守护？' + "`n" + '（账号密码会保留，下次可直接重装）', $Script:AppName,
                [System.Windows.MessageBoxButton]::YesNo, [System.Windows.MessageBoxImage]::Question)
            if ($r -eq 'Yes') {
                Uninstall-Guard
                $script:GuardOk = $false
                $el['TxtGuard'].Text = '未安装'
                $el['TxtHint'].Text = '已卸载'
                Refresh-Log
            }
        })

    $timer = New-Object System.Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromMilliseconds(400)
    $timer.Add_Tick({
            Step-Probe
            if ($script:TestProc) {
                try {
                    if ($script:TestProc.HasExited) {
                        $el['BtnTest'].IsEnabled = $true
                        $el['BtnTest'].Content = '测试重连'
                        $script:TestProc = $null
                        $el['TxtHint'].Text = '测试完成，详见日志'
                        Refresh-Log
                    }
                } catch { }
            }
        })
    $timer.Start()

    $timer2 = New-Object System.Windows.Threading.DispatcherTimer
    $timer2.Interval = [TimeSpan]::FromSeconds(2)
    $timer2.Add_Tick({ Refresh-Status })
    $timer2.Start()

    Refresh-Status | Out-Null
    Refresh-Log
    $null = $window.ShowDialog()
}

# ================================================================ 断网提示窗

function Show-ToastWindow([string]$Kind) {
    Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase -ErrorAction Stop
    try {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public class ToastNative {
    [DllImport("user32.dll")] public static extern int GetWindowLong(IntPtr hWnd, int nIndex);
    [DllImport("user32.dll")] public static extern int SetWindowLong(IntPtr hWnd, int nIndex, int dwNewLong);
    [DllImport("shcore.dll")] public static extern int SetProcessDpiAwareness(int value);
}
'@ -ErrorAction SilentlyContinue
        [ToastNative]::SetProcessDpiAwareness(2) | Out-Null
    } catch { }

    # 同一时间只显示一条：先把上一条关掉，避免叠在一起
    $pidFile = Join-Path $env:TEMP 'apex-toast.pid'
    if (Test-Path -LiteralPath $pidFile) {
        try {
            $old = (Get-Content -LiteralPath $pidFile -Raw).Trim()
            if ($old -and $old -ne [string]$PID) { Stop-Process -Id ([int]$old) -Force -ErrorAction SilentlyContinue }
        } catch { }
    }
    try { Set-Content -LiteralPath $pidFile -Value $PID -Encoding ASCII } catch { }

    $text = switch ($Kind) {
        'ok' { '连接已恢复' }
        'timeout' { '重连超时，稍后重试' }
        default { '拨号已断开，正在重连…' }
    }
    $accent = switch ($Kind) {
        'ok' { '#3ECF8E' }
        'timeout' { '#E5484D' }
        default { '#F5A524' }
    }

    $xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="ApexDialGuard" Width="380" Height="64"
        WindowStyle="None" AllowsTransparency="True" Background="Transparent"
        Topmost="True" ShowInTaskbar="False" ShowActivated="False"
        ResizeMode="NoResize" WindowStartupLocation="Manual"
        FontFamily="Microsoft YaHei UI" TextOptions.TextFormattingMode="Display">
  <Grid x:Name="Root" Background="#E6171A21" ClipToBounds="True">
    <TextBlock Text="Apex" FontSize="104" FontWeight="Bold" Foreground="#3A7D57" Opacity="0.32"
               HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0,-26,-14,0" IsHitTestVisible="False"/>
    <StackPanel Orientation="Horizontal" Margin="20,0,0,0" VerticalAlignment="Center">
      <Rectangle x:Name="Bar" Width="3" Height="28" Fill="#F5A524" VerticalAlignment="Center"/>
      <TextBlock x:Name="Msg" Text="" Foreground="#EDEFF2" FontSize="14" Margin="14,0,0,0" VerticalAlignment="Center"/>
    </StackPanel>
  </Grid>
</Window>
'@

    $w = [Windows.Markup.XamlReader]::Parse($xaml)
    $root = $w.FindName('Root')
    $w.FindName('Msg').Text = $text
    $w.FindName('Bar').Fill = [Windows.Media.SolidColorBrush]::new([Windows.Media.ColorConverter]::ConvertFromString($accent))

    $w.Left = 0
    $w.Top = 72
    $tt = New-Object Windows.Media.TranslateTransform(-380, 0)
    $root.RenderTransform = $tt

    $w.Show()
    try {
        $hwnd = (New-Object Windows.Interop.WindowInteropHelper($w)).Handle
        $ex = [ToastNative]::GetWindowLong($hwnd, -20)
        # WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW | WS_EX_TRANSPARENT
        [ToastNative]::SetWindowLong($hwnd, -20, ($ex -bor 0x08000000 -bor 0x00000080 -bor 0x00000020)) | Out-Null
    } catch { }

    # 0.25 秒滑入
    $slide = New-Object Windows.Media.Animation.DoubleAnimation
    $slide.From = -380
    $slide.To = 0
    $slide.Duration = [Windows.Duration]::new([TimeSpan]::FromMilliseconds(250))
    $slide.EasingFunction = New-Object Windows.Media.Animation.CubicEase
    $tt.BeginAnimation([Windows.Media.TranslateTransform]::XProperty, $slide)

    # 停留 3 秒后 0.4 秒淡出
    $timer = New-Object Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromMilliseconds(3000)
    $timer.Add_Tick({
        $timer.Stop()
        $fade = New-Object Windows.Media.Animation.DoubleAnimation
        $fade.From = 1
        $fade.To = 0
        $fade.Duration = [Windows.Duration]::new([TimeSpan]::FromMilliseconds(400))
        $fade.Add_Completed({
            try { $w.Close() } catch { }
            [Windows.Threading.Dispatcher]::CurrentDispatcher.InvokeShutdown()
        })
        $root.BeginAnimation([Windows.UIElement]::OpacityProperty, $fade)
    })
    $timer.Start()

    [Windows.Threading.Dispatcher]::Run()

    try {
        if ((Get-Content -LiteralPath $pidFile -Raw).Trim() -eq [string]$PID) { Remove-Item -LiteralPath $pidFile -Force -ErrorAction SilentlyContinue }
    } catch { }
}

# ================================================================ 入口

switch ($Mode) {
    'GUI' { Start-Gui }
    'Guard' { Invoke-Guard }
    'Toast' { Show-ToastWindow -Kind $Kind }
    default { Invoke-Cli }
}
