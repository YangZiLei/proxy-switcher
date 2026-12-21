# ============================================================
# proxy-switcher - unified launcher
# Reads config.json + marker file, injects proxy env vars when
# the marker exists, then launches the requested app.
#
# Usage:
#   pwsh -File launch.ps1 -App opencode -Mode desktop
#   pwsh -File launch.ps1 -App antigravity -Mode cli
#
# Design notes:
#   * opencode desktop: Electron shell, but its core traffic goes
#     through a bundled Node service that honors HTTPS_PROXY.
#   * Antigravity desktop: Electron UI only loads a LOCAL page
#     (https://127.0.0.1:<port>) served by language_server.exe.
#     Do NOT pass --proxy-server here - it hijacks the local
#     loopback request and white-screens the UI. The
#     language_server subprocess (a Go binary) honors the
#     HTTPS_PROXY env vars we set below.
#     We ALSO set NO_PROXY=127.0.0.1,localhost so the Electron UI's
#     local page is fetched directly. Injecting HTTPS_PROXY alone makes
#     Chromium route even loopback requests through the proxy, which
#     white-screens the UI when the proxy is down and can export
#     loopback traffic off-host. The subprocess still uses HTTPS_PROXY.
#   * Electron is single-instance: a second start forwards to the old
#     process and exits. If an instance is already running, quit it and
#     wait so the new process actually inherits the env for this marker.
# ============================================================

param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('opencode', 'antigravity', 'gemini', 'grok')]
    [string]$App,

    [Parameter(Mandatory = $true)]
    [ValidateSet('desktop', 'cli')]
    [string]$Mode,

    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$CommandArgs
)

$ErrorActionPreference = 'Stop'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $scriptDir '..\scripts\ProxySwitcher.ps1')

$cfg = Get-ProxySwitcherConfig
$appCfg = $cfg.apps.$App
$marker = Get-ProxySwitcherMarkerPath -App $App

function Get-DesktopMainProcessId {
    param([string]$ExePath)
    $full = [System.IO.Path]::GetFullPath($ExePath)
    # Match the whole install directory, not a single file. Self-updating apps
    # ship a root stub that launches a versioned subfolder (Google Gemini runs
    # ...\Google\Gemini\app-<version>\Gemini.exe while config records
    # ...\Google\Gemini\Gemini.exe), so an exact ExecutablePath match finds
    # nothing, the old instance survives, and the new proxy env is discarded
    # when the single-instance lock hands off to it.
    $root = [System.IO.Path]::GetDirectoryName($full)
    Get-CimInstance -ClassName Win32_Process |
        Where-Object {
            $_.ExecutablePath -and
            $_.ExecutablePath.StartsWith($root, [System.StringComparison]::OrdinalIgnoreCase) -and
            $_.CommandLine -and
            ($_.CommandLine -notmatch '--type=')
        } |
        Select-Object -ExpandProperty ProcessId
}

function Stop-DesktopInstance {
    param([string]$ExePath)
    $ids = @(Get-DesktopMainProcessId -ExePath $ExePath)
    if ($ids.Count -eq 0) { return }
    Write-Host "Stopping running instance so the new env takes effect..."
    foreach ($id in $ids) {
        $gp = Get-Process -Id $id -ErrorAction SilentlyContinue
        # A windowless helper (Gemini ships GeminiAppLauncher.exe as a tray/
        # hotkey daemon) can never answer CloseMainWindow, so waiting out the
        # full 12s for it only to force-kill is wasted time. Ask politely only
        # for processes that actually own a window.
        if ($gp -and $gp.MainWindowHandle -ne 0) { $null = $gp.CloseMainWindow() }
        elseif ($gp) { Stop-Process -Id $id -Force -ErrorAction SilentlyContinue }
    }
    $waited = 0
    while ($waited -lt 12) {
        if (@(Get-DesktopMainProcessId -ExePath $ExePath).Count -eq 0) { return }
        Start-Sleep -Seconds 1
        $waited++
    }
    Write-Host "Old instance did not exit in time, forcing stop..."
    foreach ($id in @(Get-DesktopMainProcessId -ExePath $ExePath)) {
        Stop-Process -Id $id -Force -ErrorAction SilentlyContinue
    }
    Start-Sleep -Seconds 1
}

switch ($Mode) {
    'desktop' {
        if (-not (Test-Path -LiteralPath $appCfg.desktop)) {
            Write-Host "Desktop executable not found: $($appCfg.desktop)" -ForegroundColor Red
            exit 1
        }
        Stop-DesktopInstance -ExePath $appCfg.desktop
        # NOTE: do NOT name this local var $mode — it collides with the $Mode
        # parameter (PowerShell is case-insensitive), and assigning to a
        # [ValidateSet] parameter re-runs validation and throws.
        $injectMode = if (Test-Path -LiteralPath $marker) { 'inject' } else { 'clear' }
        $effUrl = ''
        if ($injectMode -eq 'inject') {
            $eff = Get-ProxySwitcherEffectiveProxyUrl -App $App
            $effUrl = $eff.Url
            Write-Host "Marker on, launching with proxy: $effUrl (来源: $($eff.Source))"
        }
        else {
            Write-Host "Marker off, launching direct (no proxy env)."
        }
        if ($App -eq 'gemini') {
            # Gemini's native curl layer ignores env proxies unless its Proxy
            # Resolver is enabled; mirror the marker into sys_preferences.json.
            $pref = Set-ProxySwitcherGeminiProxyResolver -Mode $injectMode
            if (-not $pref.Ok) {
                Write-Host "Gemini Proxy Resolver 配置失败: $($pref.Message)" -ForegroundColor Yellow
            }
            elseif ($pref.Changed) {
                $prefState = if ($injectMode -eq 'inject') { '开启' } else { '关闭' }
                Write-Host "Gemini 原生层 Proxy Resolver 已${prefState}: $($pref.Path)"
            }
            if ($injectMode -eq 'inject' -and [string]::IsNullOrWhiteSpace((Get-ProxySwitcherSystemProxy))) {
                Write-Host "提示: 未检测到 Windows 系统代理；Gemini 原生登录/续期只跟随系统代理，请开启代理软件的「系统代理」或 TUN，否则仍会超时。" -ForegroundColor Yellow
            }
        }
        Invoke-WithProxySwitcherEnv -Mode $injectMode -Action {
            param($Desktop, $DesktopArgs)
            if ($DesktopArgs -and @($DesktopArgs).Count -gt 0) { Start-Process -FilePath $Desktop -ArgumentList @($DesktopArgs) } else { Start-Process -FilePath $Desktop }
        } -ArgumentList @($appCfg.desktop, @($appCfg.desktop_args | Where-Object { $_ })) -ProxyUrl $effUrl
    }
    'cli' {
        $cli = Resolve-ProxySwitcherCli -App $App
        Invoke-ProxySwitcherCommand -App $App -CommandPath $cli @CommandArgs
    }
}
