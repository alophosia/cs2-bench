#Requires -Version 5.1
<#
  CS2 設定自動ベンチマーク
  - cs2_video.txt を1項目ずつ書き換え → ベンチマークマップを自動起動 → console.log から Avg / P1 を取得
  - プロファイルを順番に回す（ラウンドロビン）ことで温度・ドリフトの偏りを抑える
  - 判定は「同じ周の baseline に対する比」の中央値（途中でPCの状態が変わっても影響を受けにくい）
  - 改善した項目を組み合わせて再検証し、最良設定を提示（-ApplyBest で適用）
  - -Reanalyze <結果フォルダ名> で、過去の runs.csv を今の判定方法で集計し直す（CS2 は起動しない）
  - -Setup で初回セットアップ（アカウント選択・ベンチマークマップの確認・PresentMon・権限）
  - -SelectAccount で計測する Steam アカウントを選び直す
  - -Allow aa,shadow で「変えてよい」グループだけを試す（profiles.json の groups。ほかのグループは今の値で固定）
  - -Try "aa=msaa4x|msaa8x,res=1280x960|1920x1080" で、グループごとに選んだ値だけを試す（gid=* で全部。res は 幅x高さ を自由に書ける）
  - -Fix aa=msaa4x,shadow=high で、そのグループを指定の値に固定して計測（自分の設定は変えない。結果から選んだときに反映される）
  - -ApplyFrom <結果フォルダ> -Pick "<Phase>|<Profile>" で、その結果の候補を自分の設定（基準）に重ねて適用する
  - -StateOut <ファイル> で今の状態（アカウント・現在の値など）を JSON に書いて終了（CS2Bench.bat の画面用）
  終了時（Ctrl+C 含む）は元の cs2_video.txt に必ず戻す
#>
[CmdletBinding()]
param(
    [string]$Config = '',
    [int]$Runs = 0,
    [switch]$ListKeys,
    [switch]$DryRun,
    [switch]$ApplyBest,
    [switch]$SkipCombine,
    [switch]$Restore,
    [switch]$SaveBaseline,
    [string]$Reanalyze = '',
    [string[]]$Only,
    [switch]$Setup,
    [switch]$SelectAccount,
    [string[]]$Allow,
    [string[]]$Fix,
    [string[]]$Try,
    [string]$Metric = '',
    [string]$StateOut = '',
    [string]$ApplyFrom = '',
    [string]$Pick = ''
)

$ErrorActionPreference = 'Stop'

# スクリプトの置き場所（Windows PowerShell 5.1 では param の既定値で $PSScriptRoot が空になるため、ここで解決）
$script:Root = $PSScriptRoot
if (-not $script:Root) { $script:Root = Split-Path -Parent $MyInvocation.MyCommand.Definition }
if (-not $Config) { $Config = Join-Path $script:Root 'profiles.json' }

# 書き込めるフォルダか確認（Program Files などは管理者権限が必要）
try {
    $probe = Join-Path $script:Root ('.write_test_{0}.tmp' -f $PID)
    [IO.File]::WriteAllText($probe, 'x')
    Remove-Item -LiteralPath $probe -Force
}
catch {
    Write-Host "このフォルダには書き込めません: $($script:Root)" -ForegroundColor Yellow
    Write-Host 'Program Files の中などは管理者権限が必要です。cs2-bench フォルダごと「ドキュメント」などに移してから実行してください。' -ForegroundColor Yellow
    exit 1
}
$script:LogFile = $null
$Inv = [Globalization.CultureInfo]::InvariantCulture

# ---------------------------------------------------------------- utils
function Write-Log {
    param([string]$Message, [string]$Color = 'Gray')
    $line = '[{0}] {1}' -f (Get-Date -Format 'HH:mm:ss'), $Message
    Write-Host $line -ForegroundColor $Color
    if ($script:LogFile) { Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8 }
}

function ConvertTo-OrderedHash {
    param($Object)
    $h = [ordered]@{}
    if ($null -ne $Object) {
        foreach ($p in $Object.PSObject.Properties) { $h[$p.Name] = [string]$p.Value }
    }
    return $h
}

function Get-Median {
    param([double[]]$Values)
    $s = @($Values | Where-Object { -not [double]::IsNaN($_) } | Sort-Object)
    $n = $s.Count
    if ($n -eq 0) { return [double]::NaN }
    if ($n % 2 -eq 1) { return [double]$s[[int](($n - 1) / 2)] }
    return ([double]$s[[int]($n / 2 - 1)] + [double]$s[[int]($n / 2)]) / 2
}

function Format-Changes {
    param($Set)
    if ($Set.Count -eq 0) { return '(現在の設定)' }
    return (@($Set.Keys | ForEach-Object { '{0}={1}' -f ($_ -replace '^setting\.', ''), $Set[$_] }) -join '; ')
}

# ---------------------------------------------------------------- paths
function Get-SteamPath {
    param($S)
    if ($S.steamPath) { return $S.steamPath }
    $p = (Get-ItemProperty -Path 'HKCU:\Software\Valve\Steam' -Name SteamPath -ErrorAction SilentlyContinue).SteamPath
    if (-not $p) { throw 'Steam のインストール先が見つかりません。profiles.json の steamPath を設定してください。' }
    return ($p -replace '/', '\')
}

function Get-CS2Path {
    param($S, [string]$Steam)
    if ($S.cs2Path) { return $S.cs2Path }
    $libs = @($Steam)
    $vdf = Join-Path $Steam 'steamapps\libraryfolders.vdf'
    if (Test-Path -LiteralPath $vdf) {
        foreach ($m in [regex]::Matches((Get-Content -LiteralPath $vdf -Raw), '"path"\s+"([^"]+)"')) {
            $libs += ($m.Groups[1].Value -replace '\\\\', '\')
        }
    }
    foreach ($l in ($libs | Select-Object -Unique)) {
        $c = Join-Path $l 'steamapps\common\Counter-Strike Global Offensive'
        if (Test-Path -LiteralPath (Join-Path $c 'game\bin\win64\cs2.exe')) { return $c }
    }
    throw 'CS2 のインストール先が見つかりません。profiles.json の cs2Path を設定してください。'
}

function Get-SteamAccounts {
    # userdata\<アカウントID>\730\local\cfg\cs2_video.txt があるアカウントを列挙。表示名は config\loginusers.vdf から
    param([string]$Steam)
    $names = @{}; $recent = ''
    $vdf = Join-Path $Steam 'config\loginusers.vdf'
    if (Test-Path -LiteralPath $vdf) {
        $txt = [IO.File]::ReadAllText($vdf)
        foreach ($m in [regex]::Matches($txt, '"(7656\d{13})"\s*\{([^}]*)\}')) {
            $acc = [string]([uint64]$m.Groups[1].Value - 76561197960265728)
            $body = $m.Groups[2].Value
            $names[$acc] = [regex]::Match($body, '(?i)"PersonaName"\s+"([^"]*)"').Groups[1].Value
            if ([regex]::IsMatch($body, '(?i)"MostRecent"\s+"1"')) { $recent = $acc }
        }
    }
    $ud = Join-Path $Steam 'userdata'
    @(Get-ChildItem -LiteralPath $ud -Directory -ErrorAction SilentlyContinue | ForEach-Object {
            $f = Join-Path $_.FullName '730\local\cfg\cs2_video.txt'
            if (Test-Path -LiteralPath $f) {
                [pscustomobject]@{
                    Id = $_.Name; Name = [string]$names[$_.Name]; Cfg = $f
                    Updated = (Get-Item -LiteralPath $f).LastWriteTime; Recent = ($_.Name -eq $recent)
                }
            }
        } | Sort-Object Updated -Descending)
}

function Get-ActiveSteamUser {
    # 今 Steam にログインしているアカウントID（Steam が動いていなければ空）
    $v = (Get-ItemProperty -Path 'HKCU:\Software\Valve\Steam\ActiveProcess' -Name ActiveUser -ErrorAction SilentlyContinue).ActiveUser
    if ($v -and [string]$v -ne '0') { return [string]$v }
    return ''
}

function Format-Account {
    param($A)
    if (-not $A) { return '' }
    $n = if ($A.Name) { $A.Name } else { '(名前不明)' }
    return '{0}（ID {1}）' -f $n, $A.Id
}

function Get-VideoCfgPath {
    param($S, [string]$Steam)
    $script:Account = $null
    $script:AccountId = 'custom'
    if ($S.videoCfgPath) { return [Environment]::ExpandEnvironmentVariables([string]$S.videoCfgPath) }
    $accs = @(Get-SteamAccounts $Steam)
    if ($accs.Count -eq 0) { throw 'cs2_video.txt が見つかりません。CS2 を一度起動して設定画面を開いてから実行してください（それでもだめなら profiles.json の videoCfgPath を設定）。' }
    $active = Get-ActiveSteamUser
    $accFile = Join-Path $script:Root 'account.txt'
    $pick = $null; $why = ''
    $want = [string](Get-Setting 'steamAccountId' '')
    if ($want) { $why = 'profiles.json の steamAccountId' }
    elseif (-not $SelectAccount -and (Test-Path -LiteralPath $accFile)) { $want = ([IO.File]::ReadAllText($accFile)).Trim(); $why = '前回選んだアカウント（account.txt）' }
    if ($want) {
        $pick = $accs | Where-Object { $_.Id -eq $want } | Select-Object -First 1
        if (-not $pick) { Write-Log "$why の ID $want には cs2_video.txt がありません。選び直します" 'Yellow' }
    }
    if (-not $pick -and -not $SelectAccount -and $active) {
        $pick = $accs | Where-Object { $_.Id -eq $active } | Select-Object -First 1
        if ($pick) { $why = 'Steam にログイン中のアカウント' }
    }
    if (-not $pick -and -not $SelectAccount -and $accs.Count -eq 1) { $pick = $accs[0]; $why = 'CS2 の設定があるアカウントが1つだけ' }
    if (-not $pick -and $StateOut) { throw 'NEED_ACCOUNT' }
    if (-not $pick) {
        Write-Host ''
        Write-Host 'CS2 の設定があるアカウントが複数あります。計測に使うアカウントを選んでください:' -ForegroundColor Cyan
        $def = 0
        for ($i = 0; $i -lt $accs.Count; $i++) {
            $a = $accs[$i]
            $tag = @()
            if ($a.Id -eq $active) { $tag += 'ログイン中'; $def = $i }
            elseif ($a.Recent -and -not $active) { $tag += '最後にログイン'; $def = $i }
            Write-Host ('  [{0}] {1}  設定の更新: {2:yyyy-MM-dd HH:mm} {3}' -f ($i + 1), (Format-Account $a), $a.Updated, $(if ($tag) { '← ' + ($tag -join ', ') } else { '' }))
        }
        while (-not $pick) {
            $ans = Read-Host ('番号を入力（Enter で {0}）' -f ($def + 1))
            if (-not $ans) { $pick = $accs[$def] }
            elseif ($ans -match '^\d+$' -and [int]$ans -ge 1 -and [int]$ans -le $accs.Count) { $pick = $accs[[int]$ans - 1] }
        }
        [IO.File]::WriteAllText($accFile, $pick.Id)
        $why = '選択（account.txt に保存。選び直すときは Run.bat -SelectAccount）'
    }
    $script:Account = $pick
    $script:AccountId = $pick.Id
    $script:AccountWhy = $why
    return $pick.Cfg
}

function Test-AccountMatch {
    # CS2 は Steam にログイン中のアカウントの cs2_video.txt を読むので、選んだアカウントと違うと計測が無意味になる
    if (-not $script:Account) { return $true }
    $active = Get-ActiveSteamUser
    if (-not $active -or $active -eq $script:Account.Id) { return $true }
    $other = Get-SteamAccounts (Get-SteamPath $script:S) | Where-Object { $_.Id -eq $active } | Select-Object -First 1
    Write-Log ('Steam にログイン中のアカウント（{0}）と、計測に選んだアカウント（{1}）が違います。' -f $(if ($other) { Format-Account $other } else { "ID $active" }), (Format-Account $script:Account)) 'Yellow'
    Write-Log '  Steam で選んだアカウントにログインし直すか、Run.bat -SelectAccount で選び直してください' 'White'
    return $false
}

function Find-PresentMon {
    # PresentMon 2.x を探す: profiles.json → tools\ → CapFrameX の同梱版 → PATH
    param($S)
    $c = New-Object System.Collections.ArrayList
    if ($S.presentMonPath) { [void]$c.Add([Environment]::ExpandEnvironmentVariables([string]$S.presentMonPath)) }
    foreach ($f in @(Get-ChildItem -LiteralPath (Join-Path $script:Root 'tools') -Filter 'PresentMon*.exe' -ErrorAction SilentlyContinue | Sort-Object Name -Descending)) { [void]$c.Add($f.FullName) }
    $cfx = @(@(${env:ProgramFiles(x86)}, $env:ProgramFiles) | Where-Object { $_ } | ForEach-Object { Join-Path $_ 'CapFrameX' })
    foreach ($k in 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*') {
        foreach ($e in @(Get-ItemProperty -Path $k -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -like 'CapFrameX*' -and $_.InstallLocation })) { $cfx += $e.InstallLocation }
    }
    foreach ($d in ($cfx | Where-Object { $_ } | Select-Object -Unique)) {
        foreach ($f in @(Get-ChildItem -LiteralPath (Join-Path $d 'PresentMon') -Filter 'PresentMon*.exe' -ErrorAction SilentlyContinue | Sort-Object Name -Descending)) { [void]$c.Add($f.FullName) }
    }
    foreach ($g in @(Get-Command 'PresentMon*.exe' -CommandType Application -ErrorAction SilentlyContinue)) { [void]$c.Add($g.Source) }
    foreach ($p in $c) {
        if (-not (Test-Path -LiteralPath $p)) { continue }
        # 引数と CSV の列名は 2.x 前提。1.x（CapFrameX の古い同梱版など）は使わない
        $ver = (Get-Item -LiteralPath $p).VersionInfo.ProductVersion
        $major = if ((Split-Path -Leaf $p) -match 'PresentMon-(\d+)\.') { [int]$Matches[1] } elseif ($ver -match '^\s*(\d+)') { [int]$Matches[1] } else { 0 }
        if ($major -ge 2) { return $p }
    }
    return ''
}

# PresentMon 公式リリース（MIT License, Intel）。Setup で tools\ に無いときだけダウンロードし、SHA256 を確かめる
$script:PmUrl = 'https://github.com/GameTechDev/PresentMon/releases/download/v2.2.0/PresentMon-2.2.0-x64.exe'
$script:PmSha256 = '0AB15984223E84B2AA17BE4A5A63B8097F006A74A281968CDDC60F85F2149438'

# ---------------------------------------------------------------- cs2_video.txt
function Get-VideoKeys {
    param([string]$Text)
    $h = [ordered]@{}
    foreach ($m in [regex]::Matches($Text, '(?m)^\s*"([^"]+)"\s+"([^"]*)"')) {
        $h[$m.Groups[1].Value] = $m.Groups[2].Value
    }
    return $h
}

function Set-VideoKeys {
    param([string]$Text, $Set)
    foreach ($k in @($Set.Keys)) {
        $pattern = '(?m)^(\s*"' + [regex]::Escape($k) + '"\s+")[^"]*(")'
        $Text = [regex]::Replace($Text, $pattern, ('${1}' + $Set[$k] + '${2}'))
    }
    return $Text
}

function Write-VideoCfg {
    param([string]$Path, [string]$Text)
    $item = Get-Item -LiteralPath $Path
    if ($item.IsReadOnly) { $item.IsReadOnly = $false }
    [IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding $false))
}

# ---------------------------------------------------------------- run
function Stop-CS2 {
    $p = Get-Process -Name cs2 -ErrorAction SilentlyContinue
    if ($p) {
        $p | Stop-Process -Force -ErrorAction SilentlyContinue
        $sw = [Diagnostics.Stopwatch]::StartNew()
        while ((Get-Process -Name cs2 -ErrorAction SilentlyContinue) -and $sw.Elapsed.TotalSeconds -lt 30) {
            Start-Sleep -Milliseconds 500
        }
    }
}

function Read-LogText {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    $fs = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try { $sr = New-Object IO.StreamReader($fs); return $sr.ReadToEnd() } finally { $fs.Dispose() }
}

# ---------------------------------------------------------------- telemetry（GPU / CPU / 他プロセス）
# CS2 のプロセスは開かない。GPU は nvidia-smi、CPU とプロセス別の使用率は Windows のパフォーマンスカウンターだけを読む
function Get-Setting {
    param([string]$Name, $Default)
    $p = $script:S.PSObject.Properties[$Name]
    if ($null -eq $p -or $null -eq $p.Value -or ([string]$p.Value) -eq '') { return $Default }
    return $p.Value
}

function Initialize-Telemetry {
    $script:TeleOn = [bool](Get-Setting 'telemetry' $true)
    $script:SmiPath = $null; $script:CpuPerf = $null; $script:CpuTime = $null; $script:ProcCat = $null
    $script:SmiProc = $null
    if (-not $script:TeleOn) { Write-Log '記録  : オフ（profiles.json の telemetry）'; return }
    $cmd = Get-Command 'nvidia-smi.exe' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { $script:SmiPath = $cmd.Source } else { Write-Log 'nvidia-smi が見つからないため GPU の記録は省略します' 'Yellow' }
    try {
        $script:CpuPerf = New-Object Diagnostics.PerformanceCounter 'Processor Information', '% Processor Performance', '_Total', $true
        $script:CpuTime = New-Object Diagnostics.PerformanceCounter 'Processor Information', '% Processor Time', '_Total', $true
        [void]$script:CpuPerf.NextValue(); [void]$script:CpuTime.NextValue()
        $script:CpuBaseMHz = [double](@(Get-CimInstance Win32_Processor)[0].MaxClockSpeed)
    }
    catch { $script:CpuPerf = $null; Write-Log "CPU カウンターを読めないため CPU の記録は省略します: $($_.Exception.Message)" 'Yellow' }
    try {
        $script:ProcCat = New-Object Diagnostics.PerformanceCounterCategory 'Process'
        [void]$script:ProcCat.ReadCategory()
    }
    catch { $script:ProcCat = $null; Write-Log "プロセス別カウンターを読めないため他プロセスの記録は省略します: $($_.Exception.Message)" 'Yellow' }
    Write-Log ('記録  : GPU={0} / CPU={1} / 他プロセス={2}（{3}秒ごと、計測と同じ区間）' -f `
            $(if ($script:SmiPath) { 'あり' } else { 'なし' }), $(if ($script:CpuPerf) { 'あり' } else { 'なし' }), `
            $(if ($script:ProcCat) { 'あり' } else { 'なし' }), (Get-Setting 'telemetryIntervalSec' 0.5))
}

function Stop-Smi {
    # 自分で起動した nvidia-smi だけを止める
    if ($script:SmiProc) {
        try { if (-not $script:SmiProc.HasExited) { $script:SmiProc.Kill(); [void]$script:SmiProc.WaitForExit(3000) } } catch {}
        $script:SmiProc = $null
        Remove-Item -LiteralPath (Join-Path $script:Root 'running.smi') -Force -ErrorAction SilentlyContinue
    }
}

function Clear-OrphanSmi {
    # 強制終了などで残った自分の nvidia-smi を止める（PID と起動時刻が一致するものだけ）
    $f = Join-Path $script:Root 'running.smi'
    if (-not (Test-Path -LiteralPath $f)) { return }
    try {
        $id, $ticks = ([IO.File]::ReadAllText($f)).Trim() -split '\|'
        $p = Get-Process -Id ([int]$id) -ErrorAction SilentlyContinue
        if ($p -and $p.ProcessName -eq 'nvidia-smi' -and [string]$p.StartTime.Ticks -eq $ticks) {
            $p.Kill(); Write-Log '前回の計測で残っていた nvidia-smi を終了しました' 'Yellow'
        }
    }
    catch {}
    Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue
}

function Start-Telemetry {
    param([string]$Prefix, [datetime]$From, [double]$Seconds, [int[]]$ToolPids)
    if (-not $script:TeleOn) { return $null }
    $t = [pscustomobject]@{
        Prefix = $Prefix; From = $From; To = $From.AddSeconds($Seconds); Raw = "$Prefix.gpu.raw"
        CpuRows = (New-Object System.Collections.ArrayList); ProcPrev = $null; ProcSum = @{}
        ProcFirstAt = $null; ProcLastAt = $null; NextCpu = $null; NextProc = $null; Done = $false
        ToolPids = @($ToolPids) + @($PID)
    }
    if ($script:SmiPath) {
        try {
            $ms = [int](1000 * [double](Get-Setting 'telemetryIntervalSec' 0.5))
            $a = '-i {0} --query-gpu=timestamp,clocks.gr,clocks.mem,temperature.gpu,power.draw,utilization.gpu,memory.used --format=csv,noheader,nounits -lms {1}' -f (Get-Setting 'gpuIndex' 0), $ms
            $script:SmiProc = Start-Process -FilePath $script:SmiPath -ArgumentList $a -RedirectStandardOutput $t.Raw -WindowStyle Hidden -PassThru
            $t.ToolPids += $script:SmiProc.Id
            [IO.File]::WriteAllText((Join-Path $script:Root 'running.smi'), ('{0}|{1}' -f $script:SmiProc.Id, $script:SmiProc.StartTime.Ticks))
        }
        catch { Write-Log "nvidia-smi を起動できませんでした: $($_.Exception.Message)" 'Yellow' }
    }
    return $t
}

function Add-ProcSnapshot {
    param($T)
    if (-not $script:ProcCat) { return }
    $d = $script:ProcCat.ReadCategory()
    $ids = $d['ID Process']
    $cur = @{}
    foreach ($i in $d['% Processor Time'].Values) {
        $n = $i.InstanceName
        if ($n -eq '_Total' -or $n -eq 'Idle') { continue }
        $idd = $ids[$n]
        if (-not $idd) { continue }
        $key = ($n -replace '#\d+$', '') + '|' + $idd.RawValue
        $raw = $i.RawValue
        $cur[$key] = $raw
        if ($null -ne $T.ProcPrev) {
            # 途中で起動したプロセスは、起動してからの全 CPU 時間が区間内の分
            $delta = if ($T.ProcPrev.ContainsKey($key)) { $raw - $T.ProcPrev[$key] } else { $raw }
            if ($delta -gt 0) { $T.ProcSum[$key] = [double]$T.ProcSum[$key] + $delta }
        }
    }
    $T.ProcPrev = $cur
    $T.ProcLastAt = Get-Date
    if (-not $T.ProcFirstAt) { $T.ProcFirstAt = $T.ProcLastAt }
}

function Add-CpuSample {
    param($T, [datetime]$Now)
    if (-not $script:CpuPerf) { return }
    $perf = $script:CpuPerf.NextValue(); $load = $script:CpuTime.NextValue()
    [void]$T.CpuRows.Add([pscustomobject]@{
            Time = $Now.ToString('yyyy-MM-ddTHH:mm:ss.fff'); ClockMHz = [math]::Round($script:CpuBaseMHz * $perf / 100, 0)
            PerfPct = [math]::Round($perf, 1); UtilPct = [math]::Round($load, 1)
        })
}

function Update-Telemetry {
    # 待ちループから呼ばれる。記録の失敗で計測そのものは止めない
    param($T)
    if (-not $T -or $T.Done) { return }
    $now = Get-Date
    if ($now -lt $T.From) { return }
    try {
        if (-not $T.NextCpu) {
            if ($script:CpuPerf) { [void]$script:CpuPerf.NextValue(); [void]$script:CpuTime.NextValue() }
            Add-ProcSnapshot $T
            $T.NextCpu = $now.AddSeconds([double](Get-Setting 'telemetryIntervalSec' 0.5)); $T.NextProc = $now.AddSeconds(5)
            return
        }
        if ($now -ge $T.To) {
            $T.Done = $true
            Stop-Smi
            Add-CpuSample $T $now
            Add-ProcSnapshot $T
            return
        }
        if ($now -ge $T.NextCpu) {
            Add-CpuSample $T $now
            $T.NextCpu = $T.NextCpu.AddSeconds([double](Get-Setting 'telemetryIntervalSec' 0.5))
            if ($T.NextCpu -lt $now) { $T.NextCpu = $now }
        }
        if ($now -ge $T.NextProc) { Add-ProcSnapshot $T; $T.NextProc = $now.AddSeconds(5) }
    }
    catch {
        $T.Done = $true; Stop-Smi
        Write-Log "計測中の記録を中断しました（ベンチは続行）: $($_.Exception.Message)" 'Yellow'
    }
}

function Get-Stat {
    param($Rows, [string]$Prop, [string]$Kind)
    $v = @($Rows | ForEach-Object { $_.$Prop } | Where-Object { $null -ne $_ -and -not [double]::IsNaN([double]$_) })
    if ($v.Count -eq 0) { return [double]::NaN }
    $m = $v | Measure-Object -Average -Minimum -Maximum
    return [math]::Round([double]$m.$Kind, 1)
}

function Complete-Telemetry {
    param($T)
    $nan = [double]::NaN
    $r = [pscustomobject]@{
        GpuClkAvg = $nan; GpuClkMin = $nan; MemClkAvg = $nan; MemClkMin = $nan; GpuTempAvg = $nan; GpuTempMax = $nan
        GpuPowerAvg = $nan; GpuUtilAvg = $nan; VramMaxMB = $nan; CpuClkAvg = $nan; CpuClkMin = $nan; CpuUtilAvg = $nan
        TopProcs = ''; BgWarn = ''
    }
    if (-not $T) { return $r }
    try {
        if (-not $T.Done) { if ($T.NextCpu) { Add-ProcSnapshot $T }; $T.Done = $true }
        Stop-Smi
        if (Test-Path -LiteralPath $T.Raw) {
            $num = { param($s) $x = 0.0; if ([double]::TryParse($s, [Globalization.NumberStyles]::Float, $Inv, [ref]$x)) { $x } else { [double]::NaN } }
            $gpu = @(foreach ($line in (Read-LogText $T.Raw) -split "`r?`n") {
                    $c = @($line.Split(',') | ForEach-Object { $_.Trim() })
                    if ($c.Count -lt 7) { continue }
                    $ts = [datetime]::MinValue
                    if (-not [datetime]::TryParseExact($c[0], 'yyyy/MM/dd HH:mm:ss.fff', $Inv, [Globalization.DateTimeStyles]::None, [ref]$ts)) { continue }
                    if ($ts -lt $T.From -or $ts -gt $T.To) { continue }
                    [pscustomobject]@{ Time = $ts.ToString('yyyy-MM-ddTHH:mm:ss.fff'); CoreMHz = (& $num $c[1]); MemMHz = (& $num $c[2])
                        TempC = (& $num $c[3]); PowerW = (& $num $c[4]); UtilPct = (& $num $c[5]); VramMB = (& $num $c[6])
                    }
                })
            Remove-Item -LiteralPath $T.Raw -Force -ErrorAction SilentlyContinue
            if ($gpu.Count) {
                $gpu | Export-Csv -LiteralPath "$($T.Prefix).gpu.csv" -NoTypeInformation -Encoding UTF8
                $r.GpuClkAvg = Get-Stat $gpu 'CoreMHz' 'Average'; $r.GpuClkMin = Get-Stat $gpu 'CoreMHz' 'Minimum'
                $r.MemClkAvg = Get-Stat $gpu 'MemMHz' 'Average'; $r.MemClkMin = Get-Stat $gpu 'MemMHz' 'Minimum'
                $r.GpuTempAvg = Get-Stat $gpu 'TempC' 'Average'; $r.GpuTempMax = Get-Stat $gpu 'TempC' 'Maximum'
                $r.GpuPowerAvg = Get-Stat $gpu 'PowerW' 'Average'; $r.GpuUtilAvg = Get-Stat $gpu 'UtilPct' 'Average'
                $r.VramMaxMB = Get-Stat $gpu 'VramMB' 'Maximum'
            }
        }
        if ($T.CpuRows.Count) {
            $T.CpuRows | Export-Csv -LiteralPath "$($T.Prefix).cpu.csv" -NoTypeInformation -Encoding UTF8
            $r.CpuClkAvg = Get-Stat $T.CpuRows 'ClockMHz' 'Average'; $r.CpuClkMin = Get-Stat $T.CpuRows 'ClockMHz' 'Minimum'
            $r.CpuUtilAvg = Get-Stat $T.CpuRows 'UtilPct' 'Average'
        }
        if ($T.ProcSum.Count -and $T.ProcLastAt -gt $T.ProcFirstAt) {
            $den = ($T.ProcLastAt - $T.ProcFirstAt).TotalSeconds * 1e7 * [Environment]::ProcessorCount
            $procs = @(foreach ($k in $T.ProcSum.Keys) {
                    $n, $id = $k -split '\|'
                    $kind = if ($n -eq 'cs2') { 'cs2' } elseif ($T.ToolPids -contains [int]$id) { '計測ツール' } else { '' }
                    [pscustomobject]@{ Process = $n; ProcessId = [int]$id; CpuPct = [math]::Round(100 * $T.ProcSum[$k] / $den, 3); Kind = $kind }
                }) | Sort-Object CpuPct -Descending
            $procs | Export-Csv -LiteralPath "$($T.Prefix).procs.csv" -NoTypeInformation -Encoding UTF8
            # 同じ名前のプロセスは合計して上位5つ（CPU全体を100%とした割合）
            $top = @($procs | Where-Object { -not $_.Kind } | Group-Object Process | ForEach-Object {
                    [pscustomobject]@{ Name = $_.Name; Pct = ($_.Group | Measure-Object CpuPct -Sum).Sum }
                } | Sort-Object Pct -Descending | Select-Object -First 5)
            $r.TopProcs = (@($top | ForEach-Object { '{0} {1:N2}%' -f $_.Name, $_.Pct }) -join ' / ')
            $lim = [double](Get-Setting 'bgCpuWarnPct' 3)
            $r.BgWarn = (@($top | Where-Object { $_.Pct -ge $lim } | ForEach-Object { '{0} {1:N1}%' -f $_.Name, $_.Pct }) -join ' / ')
        }
    }
    catch { Write-Log "計測中の記録を集計できませんでした（FPS の結果は有効）: $($_.Exception.Message)" 'Yellow' }
    return $r
}

function Get-ForegroundPid {
    # 前面のウィンドウのプロセスID（CS2 が裏に回っていないかの確認用）
    try {
        if (-not ('CS2Bench.Fg' -as [type])) {
            Add-Type -Namespace CS2Bench -Name Fg -MemberDefinition '[DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow(); [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);'
        }
        $fpid = [uint32]0
        [void][CS2Bench.Fg]::GetWindowThreadProcessId([CS2Bench.Fg]::GetForegroundWindow(), [ref]$fpid)
        return [int]$fpid
    }
    catch { return -1 }
}

function Invoke-BenchRun {
    param([string]$Label, [string]$RunLogCopy, [string]$CfxName = '')
    $consoleLog = Join-Path $script:Cs2Dir 'game\csgo\console.log'
    if (Test-Path -LiteralPath $consoleLog) { Remove-Item -LiteralPath $consoleLog -Force }

    $argLine = '-applaunch 730 -condebug {0} {1}' -f $script:S.extraLaunchArgs, $script:MapLaunch
    Start-Process -FilePath $script:SteamExe -ArgumentList $argLine

    $sw = [Diagnostics.Stopwatch]::StartNew()
    while (-not (Get-Process -Name cs2 -ErrorAction SilentlyContinue)) {
        if ($sw.Elapsed.TotalSeconds -gt 180) { Write-Log 'CS2 が起動しませんでした（Steam のダイアログが出ていないか確認）' 'Red'; return $null }
        Start-Sleep -Seconds 2
    }

    $res = $null
    $usePm = ($script:S.captureMode -eq 'presentmon')
    $pm = $null; $pmCsv = $null; $tele = $null; $benchSeen = $false
    $benchAt = $null; $endAt = $null; $cs2Pids = @(); $bgTicks = 0; $fgTicks = 0; $died = $false
    $delay = [int](Get-Setting 'captureDelaySec' 6); $dur = [int](Get-Setting 'captureDurationSec' 108)
    $rx = 'FPS:\s*Avg\s*=\s*([\d.]+)\s*,\s*P1\s*=\s*([\d.]+)'
    while ($sw.Elapsed.TotalSeconds -lt [int]$script:S.timeoutSec) {
        Start-Sleep -Milliseconds 250
        $text = Read-LogText $consoleLog
        # ベンチ開始（VProfLite started）を合図に、毎回同じ区間を PresentMon で計測
        if (-not $benchSeen -and $text.Contains('VProfLite started')) {
            $benchSeen = $true
            $benchAt = Get-Date
            $cs2Pids = @(Get-Process -Name cs2 -ErrorAction SilentlyContinue | ForEach-Object { $_.Id })
            $toolPids = @()
            if ($usePm) {
                $pmCsv = [IO.Path]::ChangeExtension($RunLogCopy, '.pm.csv')
                $pmArgs = '--process_name cs2.exe --output_file "{0}" --delay {1} --timed {2} --terminate_after_timed --no_console_stats --stop_existing_session --session_name cs2bench' -f `
                    $pmCsv, $delay, $dur
                $pm = Start-Process -FilePath $script:S.presentMonPath -ArgumentList $pmArgs -WindowStyle Hidden -PassThru
                $toolPids += $pm.Id
                Write-Log ('    PresentMon: {0}秒後から{1}秒間計測' -f $delay, $dur) 'DarkGray'
            }
            $tele = Start-Telemetry ($RunLogCopy -replace '\.log$', '') ((Get-Date).AddSeconds($delay)) $dur $toolPids
        }
        Update-Telemetry $tele
        if ($benchAt) {
            $fp = Get-ForegroundPid
            if ($fp -ge 0) { if ($cs2Pids -contains $fp) { $fgTicks++ } else { $bgTicks++ } }
        }
        $m = [regex]::Match($text, $rx)
        if ($m.Success) {
            $endAt = Get-Date
            $fm = [regex]::Match($text, 'Summary of (\d+) frames')
            $frames = ''
            if ($fm.Success) { $frames = $fm.Groups[1].Value }
            $res = [pscustomobject]@{
                Avg = [double]::Parse($m.Groups[1].Value, $Inv); P1 = [double]::Parse($m.Groups[2].Value, $Inv)
                P02 = [double]::NaN; P01 = [double]::NaN; Frames = $frames
                VAvg = [double]::Parse($m.Groups[1].Value, $Inv); VP1 = [double]::Parse($m.Groups[2].Value, $Inv)
                Pm = $null; Tele = $null
            }
            break
        }
        if (-not (Get-Process -Name cs2 -ErrorAction SilentlyContinue)) { $died = $true; Write-Log 'CS2 が途中で終了しました' 'Red'; break }
    }

    $teleRes = Complete-Telemetry $tele
    Start-Sleep -Seconds 2
    Stop-CS2
    if (Test-Path -LiteralPath $consoleLog) { Copy-Item -LiteralPath $consoleLog -Destination $RunLogCopy -Force }

    if ($usePm) {
        if ($pm) {
            if (-not $pm.WaitForExit(20000)) { try { $pm.Kill() } catch {} }
            $opt = @{ Csv = $pmCsv }
            if ($script:S.keepFrametimes) { $opt.FrametimeOut = [IO.Path]::ChangeExtension($RunLogCopy, '.frametimes.txt') }
            $keep = @(Get-Setting 'keepCsvColumns' @())
            if ($keep.Count) { $opt.KeepColumns = $keep; $opt.KeepOut = [IO.Path]::ChangeExtension($RunLogCopy, '.pm.min.csv') }
            if ($CfxName -and $script:CfxDir) { $opt.CfxOut = Join-Path $script:CfxDir "$CfxName.csv"; $opt.CfxComment = $CfxName }
            $st = Get-PmStats @opt
            if (Test-Path -LiteralPath $pmCsv) { Remove-Item -LiteralPath $pmCsv -Force }   # 生CSVは大きいので削除（必要な分だけ残す）
            if ($st) {
                # VProf の行が取れなくても PresentMon の結果は使う
                $va = [double]::NaN; $v1 = [double]::NaN
                if ($res) { $va = $res.VAvg; $v1 = $res.VP1 }
                $res = [pscustomobject]@{ Avg = $st.Avg; P1 = $st.P1; P02 = $st.P02; P01 = $st.P01; Frames = $st.Frames; VAvg = $va; VP1 = $v1; Pm = $st; Tele = $null }
            }
            else { Write-Log 'PresentMon の結果を読めませんでした' 'Red'; $res = $null }
        }
        else { Write-Log 'ベンチ開始（VProfLite started）を検出できず、PresentMon を起動できませんでした' 'Red'; $res = $null }
    }
    # 途中で落ちた回は、PresentMon に途中までのデータが残っていても使わない
    if ($died) { $res = $null }
    # 計測区間（ベンチ開始の delay 秒後から dur 秒間）が終わる前にベンチが終わった回は無効にする
    # 例: CS2 が裏に回っているとベンチ開始（VProfLite started）が遅れる一方、マップの終了時刻は変わらないため、計測が短くなり終了後の画面も混ざる
    if ($res -and $usePm -and $benchAt -and $endAt) {
        $span = ($endAt - $benchAt).TotalSeconds
        if ($span -lt ($delay + $dur - 1)) {
            Write-Log ('    ベンチが計測区間より先に終わりました（ベンチ開始から終了まで {0:N0} 秒、必要 {1} 秒）。この回は無効にします' -f $span, ($delay + $dur)) 'Red'
            $res = $null
        }
    }
    $bgSec = $bgTicks * 0.25
    if ($bgSec -ge 1) { Write-Log ('    CS2 が前面になかった時間: 約 {0:N0} 秒。計測中は他のウィンドウを触らないでください' -f $bgSec) 'Yellow' }
    if ($res) { $res.Tele = $teleRes }
    else { Write-Log "結果を取得できませんでした: $Label（ログ: $RunLogCopy）" 'Red' }
    return $res
}

function Test-PerfLogAccess {
    # PresentMon は管理者権限、または Performance Log Users グループ (S-1-5-32-559) が必要
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $pr = New-Object Security.Principal.WindowsPrincipal($id)
    if ($pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { return $true }
    foreach ($g in $id.Groups) { if ($g.Value -eq 'S-1-5-32-559') { return $true } }
    return $false
}

function Get-PctValue {
    # 昇順に並んだ配列の q パーセンタイル（CapFrameX と同じ数え方）
    param([double[]]$Sorted, [double]$Q)
    $n = $Sorted.Length
    if ($n -eq 0) { return [double]::NaN }
    $i = [int][math]::Ceiling($Q * $n) - 1
    if ($i -lt 0) { $i = 0 }; if ($i -ge $n) { $i = $n - 1 }
    return $Sorted[$i]
}

function Get-PmStats {
    # PresentMon の CSV からフレームタイム(ms)を読み、CapFrameX と同じ「パーセンタイル FPS」と GPUBusy 比・遅延を計算
    param([string]$Csv, [string]$FrametimeOut, [string]$KeepOut, [string[]]$KeepColumns, [string]$CfxOut, [string]$CfxComment)
    if (-not (Test-Path -LiteralPath $Csv)) { return $null }
    $list = New-Object 'System.Collections.Generic.List[double]'
    $lat = New-Object 'System.Collections.Generic.List[double]'
    $glat = New-Object 'System.Collections.Generic.List[double]'
    $busySum = 0.0; $busyFt = 0.0
    $float = [Globalization.NumberStyles]::Float
    $utf8 = New-Object System.Text.UTF8Encoding $false
    $kw = $null; $cw = $null
    $sr = New-Object IO.StreamReader($Csv)
    try {
        $hdr = $sr.ReadLine()
        if (-not $hdr) { return $null }
        $cols = $hdr.Split(',')
        $find = { param([string[]]$names) foreach ($x in $names) { $j = [Array]::IndexOf($cols, $x); if ($j -ge 0) { return $j } }; return -1 }
        $idx = & $find @('FrameTime', 'msBetweenPresents')
        if ($idx -lt 0) { return $null }
        $iBusy = & $find @('GPUBusy', 'msGPUActive')
        $iLat = & $find @('DisplayLatency', 'msUntilDisplayed')
        $iGLat = & $find @('GPULatency')

        $kIdx = @()
        if ($KeepOut) {
            $kIdx = [int[]]@($KeepColumns | ForEach-Object { [Array]::IndexOf($cols, $_) } | Where-Object { $_ -ge 0 })
            $miss = @($KeepColumns | Where-Object { [Array]::IndexOf($cols, $_) -lt 0 })
            if ($miss.Count) { Write-Log ('keepCsvColumns の列が CSV にありません: {0}' -f ($miss -join ', ')) 'Yellow' }
            if ($kIdx.Count) {
                $kw = New-Object IO.StreamWriter($KeepOut, $false, $utf8)
                $kw.WriteLine(($cols[$kIdx] -join ','))
            }
        }
        $cIdx = @()
        if ($CfxOut) {
            # CapFrameX の CSV 読み込みは PresentMon 1.x の列名を見るので、2.x の列をその名前に並べ替えて書く
            $want = 'Application,ProcessID,SwapChainAddress,PresentRuntime,SyncInterval,PresentFlags,CPUStartTime,CPUWait,FrameTime,AllowsTearing,PresentMode,DisplayLatency,DisplayedTime,GPUBusy'.Split(',')
            $cIdx = [int[]]@($want | ForEach-Object { [Array]::IndexOf($cols, $_) })
            if ($cIdx -contains -1) { Write-Log 'CSV の列が想定と違うため CapFrameX 用の書き出しは省略します' 'Yellow' }
            else {
                try {
                    $cw = New-Object IO.StreamWriter($CfxOut, $false, $utf8)
                    foreach ($x in '//GameName=Counter-Strike 2', '//ProcessName=cs2.exe', ('//CreationDate=' + (Get-Date -Format 'yyyy-MM-dd')), ('//CreationTime=' + (Get-Date -Format 'HH:mm:ss')), "//Comment=$CfxComment") { $cw.WriteLine($x) }
                    $cw.WriteLine('Application,ProcessID,SwapChainAddress,Runtime,SyncInterval,PresentFlags,Dropped,TimeInSeconds,msInPresentAPI,msBetweenPresents,AllowsTearing,PresentMode,msUntilDisplayed,msBetweenDisplayChange,msGPUActive')
                }
                catch { $cw = $null; Write-Log "CapFrameX 用ファイルを書けません: $($_.Exception.Message)" 'Yellow' }
            }
        }
        $v = 0.0; $b = 0.0
        while ($null -ne ($line = $sr.ReadLine())) {
            $c = $line.Split(',')
            if ($c.Length -le $idx) { continue }
            if (-not [double]::TryParse($c[$idx], $float, $Inv, [ref]$v) -or $v -le 0) { continue }
            $list.Add($v)
            if ($c.Length -lt $cols.Length) { continue }
            if ($iBusy -ge 0 -and [double]::TryParse($c[$iBusy], $float, $Inv, [ref]$b)) { $busySum += $b; $busyFt += $v }
            # 画面に出なかったフレームは NA（旧形式は 0）なので遅延の計算から除く
            if ($iLat -ge 0 -and [double]::TryParse($c[$iLat], $float, $Inv, [ref]$b) -and $b -gt 0) { $lat.Add($b) }
            if ($iGLat -ge 0 -and [double]::TryParse($c[$iGLat], $float, $Inv, [ref]$b)) { $glat.Add($b) }
            if ($kw) { $kw.WriteLine(($c[$kIdx] -join ',')) }
            if ($cw) {
                $f = $c[$cIdx]
                $drop = '0'
                if ($f[12] -eq 'NA') { $drop = '1'; $f[11] = '0'; $f[12] = '0' }   # 画面に出なかったフレーム
                if ($f[11] -eq 'NA') { $f[11] = '0' }
                if (-not [double]::TryParse($f[6], $float, $Inv, [ref]$b)) { continue }
                $cw.WriteLine(($f[0..5] -join ',') + ',' + $drop + ',' + ($b / 1000).ToString('0.0000000', $Inv) + ',' + ($f[7..13] -join ','))
            }
        }
    }
    finally { $sr.Dispose(); if ($kw) { $kw.Dispose() }; if ($cw) { $cw.Dispose() } }
    $n = $list.Count
    if ($n -lt 100) {
        foreach ($x in $KeepOut, $CfxOut) { if ($x -and (Test-Path -LiteralPath $x)) { Remove-Item -LiteralPath $x -Force } }
        return $null
    }
    $arr = $list.ToArray()
    $sum = 0.0; foreach ($x in $arr) { $sum += $x }
    $sorted = [double[]]$arr.Clone(); [Array]::Sort($sorted)
    if ($FrametimeOut) {
        $lines = New-Object 'System.Collections.Generic.List[string]' $n
        foreach ($x in $arr) { $lines.Add($x.ToString('0.####', $Inv)) }
        [IO.File]::WriteAllLines($FrametimeOut, $lines)
    }
    $nan = [double]::NaN
    $la = $lat.ToArray(); [Array]::Sort($la); $ga = $glat.ToArray(); [Array]::Sort($ga)
    return [pscustomobject]@{
        Avg        = 1000.0 * $n / $sum
        P1         = 1000.0 / (Get-PctValue $sorted 0.99)
        P02        = 1000.0 / (Get-PctValue $sorted 0.998)
        P01        = 1000.0 / (Get-PctValue $sorted 0.999)
        Frames     = $n
        GpuBusyPct = $(if ($busyFt -gt 0) { [math]::Round(100 * $busySum / $busyFt, 1) } else { $nan })
        DispLatAvg = $(if ($la.Length) { [math]::Round(($la | Measure-Object -Average).Average, 2) } else { $nan })
        DispLatP99 = [math]::Round((Get-PctValue $la 0.99), 2)
        GpuLatAvg  = $(if ($ga.Length) { [math]::Round(($ga | Measure-Object -Average).Average, 2) } else { $nan })
        GpuLatP99  = [math]::Round((Get-PctValue $ga 0.99), 2)
    }
}

# 各回の追加記録（runs.csv の列。PresentMon 由来 / 計測中の記録由来）
$script:PmCols = 'GpuBusyPct', 'DispLatAvg', 'DispLatP99', 'GpuLatAvg', 'GpuLatP99'
$script:TeleCols = 'GpuClkAvg', 'GpuClkMin', 'MemClkAvg', 'MemClkMin', 'GpuTempAvg', 'GpuTempMax', 'GpuPowerAvg', 'GpuUtilAvg', 'VramMaxMB', 'CpuClkAvg', 'CpuClkMin', 'CpuUtilAvg', 'TopProcs', 'BgWarn'

function New-Profile {
    param([string]$Name, $Set, [string]$Changes = '')
    if (-not $Changes) { $Changes = Format-Changes $Set }
    return [pscustomobject]@{
        Name    = $Name
        Set     = $Set
        Changes = $Changes
        Results = (New-Object System.Collections.ArrayList)   # 周ごとの結果（runs.csv の1行と同じ）
    }
}

function Invoke-Rounds {
    param($List, [int]$Rounds, [string]$Phase)
    for ($r = 1; $r -le $Rounds; $r++) {
        foreach ($p in $List) {
            $script:RunNo++
            Write-Log ('[{0}] round {1}/{2}  {3}  (#{4}/{5})' -f $Phase, $r, $Rounds, $p.Name, $script:RunNo, $script:TotalRuns) 'Cyan'
            Write-VideoCfg $script:VideoCfg (Set-VideoKeys $script:OrigText $p.Set)
            $logCopy = Join-Path $script:OutDir ('logs\{0:D3}_{1}.log' -f $script:RunNo, $p.Name)
            $cfx = 'cs2bench_{0}_{1}_{2}_R{3}' -f $script:Stamp, $Phase, $p.Name, $r
            $res = Invoke-BenchRun $p.Name $logCopy $cfx
            $maxRetry = [int](Get-Setting 'maxRetries' 2)
            for ($k = 1; -not $res -and $k -le $maxRetry; $k++) {
                Write-Log ('再試行します（{0}/{1}）' -f $k, $maxRetry) 'Yellow'
                Start-Sleep -Seconds ([int]$script:S.cooldownSec)
                $res = Invoke-BenchRun $p.Name ($logCopy -replace '\.log$', "_retry$k.log") $cfx
            }
            $nan = [double]::NaN
            $row = [ordered]@{
                Run = $script:RunNo; Phase = $Phase; Round = $r; Profile = $p.Name; Changes = $p.Changes
                Avg = $nan; P1 = $nan; P02 = $nan; P01 = $nan; VProfAvg = $nan; VProfP1 = $nan
                Frames = ''; Source = [string]$script:S.captureMode; Time = (Get-Date -Format 's')
            }
            foreach ($c in $script:PmCols) { $row[$c] = $nan }
            foreach ($c in $script:TeleCols) { $row[$c] = $(if ($c -eq 'TopProcs' -or $c -eq 'BgWarn') { '' } else { $nan }) }
            if ($res) {
                $row.Avg = $res.Avg; $row.P1 = $res.P1; $row.P02 = $res.P02; $row.P01 = $res.P01; $row.Frames = $res.Frames
                $row.VProfAvg = $res.VAvg; $row.VProfP1 = $res.VP1
                if ($res.Pm) { foreach ($c in $script:PmCols) { $row[$c] = $res.Pm.$c } }
                if ($res.Tele) { foreach ($c in $script:TeleCols) { $row[$c] = $res.Tele.$c } }
                if ($script:S.captureMode -eq 'presentmon') {
                    Write-Log ('    Avg={0:N1}  1%={1:N1}  0.2%={2:N1}  0.1%={3:N1}   (VProf Avg={4:N1} P1={5:N1})' -f $res.Avg, $res.P1, $res.P02, $res.P01, $res.VAvg, $res.VP1) 'Green'
                    Write-Log ('    GPUBusy比={0}%  表示遅延 平均={1}ms 99%={2}ms' -f $row.GpuBusyPct, $row.DispLatAvg, $row.DispLatP99) 'DarkGray'
                }
                else { Write-Log ('    Avg={0:N1}  P1={1:N1}' -f $res.Avg, $res.P1) 'Green' }
                if ($script:TeleOn) {
                    Write-Log ('    GPU {0}MHz(最低{1}) {2}℃ {3}W  CPU {4}MHz(最低{5}) {6}%' -f $row.GpuClkAvg, $row.GpuClkMin, $row.GpuTempAvg, $row.GpuPowerAvg, $row.CpuClkAvg, $row.CpuClkMin, $row.CpuUtilAvg) 'DarkGray'
                    if ($row.BgWarn) { Write-Log "    他のプロセスが CPU を使っていました: $($row.BgWarn)" 'Yellow' }
                }
            }
            $obj = [pscustomobject]$row
            [void]$p.Results.Add($obj)
            $obj | Export-Csv -LiteralPath $script:RunsCsv -Append -NoTypeInformation -Encoding UTF8
            Start-Sleep -Seconds ([int]$script:S.cooldownSec)
        }
    }
}

function Get-Num {
    # runs.csv から読み直した文字列も、実行中の数値も同じように扱う。空・列なしは NaN
    param($Value)
    $x = 0.0
    if ($null -eq $Value) { return [double]::NaN }
    if ($Value -is [double] -or $Value -is [int]) { return [double]$Value }
    if ([double]::TryParse([string]$Value, [Globalization.NumberStyles]::Float, $Inv, [ref]$x)) { return $x }
    return [double]::NaN
}

function Get-Verdict {
    param([double]$Pct)
    $minGain = [double]$script:S.minGainPct
    if ([double]::IsNaN($Pct)) { return '計測失敗' }
    if ($Pct -ge $minGain) { return '改善' }
    if ($Pct -le -$minGain) { return '悪化' }
    return '誤差内（見た目・視認性で選んでOK）'
}

function Get-Summary {
    # 判定: 同じ周の baseline に対する比（%）を周ごとに出し、その中央値で決める
    param($List, [string]$Phase)
    $prop = if ([string]$script:S.scoreMetric -eq 'avg') { 'Avg' } else { 'P1' }
    $minGain = [double]$script:S.minGainPct
    $baseP = $List | Where-Object { $_.Name -like 'baseline*' } | Select-Object -First 1
    $baseBy = @{}
    if ($baseP) { foreach ($x in $baseP.Results) { $v = Get-Num $x.$prop; if ($v -gt 0) { $baseBy[[int]$x.Round] = $v } } }

    foreach ($p in $List) {
        $isBase = ($p -eq $baseP)
        $vals = @($p.Results | ForEach-Object { Get-Num $_.$prop } | Where-Object { $_ -gt 0 })
        $med = { param($name) Get-Median ([double[]]@($p.Results | ForEach-Object { Get-Num $_.$name })) }
        $score = & $med $prop
        $spread = [double]::NaN
        if ($vals.Count -ge 2) { $mm = $vals | Measure-Object -Maximum -Minimum; $spread = ($mm.Maximum - $mm.Minimum) / $score * 100 }

        $ratio = @{}
        foreach ($x in $p.Results) {
            $v = Get-Num $x.$prop; $rd = [int]$x.Round
            if ($v -gt 0 -and $baseBy.ContainsKey($rd)) { $ratio[$rd] = ($v / $baseBy[$rd] - 1) * 100 }
        }
        $rv = [double[]]@($ratio.Values | Sort-Object)
        $delta = [double]::NaN; $width = [double]::NaN; $trim = [double]::NaN; $trimVerdict = ''; $notes = @()
        if ($rv.Count) { $delta = [math]::Round((Get-Median $rv), 1); $width = [math]::Round($rv[-1] - $rv[0], 1) }
        $verdict = if ($isBase) { '基準' } else { Get-Verdict $delta }
        if (-not $isBase -and $rv.Count) {
            if ($rv.Count -ge 5) {
                # 中央値は両端を除いても変わらないので、外れ値対策は「両端を除いた平均」で見る
                $trim = [math]::Round(($rv[1..($rv.Count - 2)] | Measure-Object -Average).Average, 1)
                $trimVerdict = Get-Verdict $trim
                if ($trimVerdict -ne $verdict) { $notes += ('最大・最小を除くと{0}' -f ($trimVerdict -replace '（.*', '')) }
            }
            $lo, $hi = if ($rv.Count -ge 5) { $rv[1], $rv[-2] } else { $rv[0], $rv[-1] }
            if ($lo -le -$minGain -and $hi -ge $minGain) { $notes += '周によって改善と悪化が逆転' }
            # 中央値がしきい値を超えても、周によって向き（良い/悪い）が違うなら差があるとは言い切らない
            if (($verdict -eq '改善' -and $rv[0] -le 0) -or ($verdict -eq '悪化' -and $rv[-1] -ge 0)) {
                $notes += ('中央値は{0}% だが、周ごとの差は {1}〜{2}%（幅 {3}pt）' -f (Format-Signed $delta), (Format-Signed $rv[0]), (Format-Signed $rv[-1]), $width)
                $verdict = '差は不確か（周によって向きが違う）'
            }
            if ($rv.Count -lt $p.Results.Count) { $notes += ('有効な周 {0}/{1}' -f $rv.Count, $p.Results.Count) }
        }
        $tele = @{}
        foreach ($c in ($script:PmCols + $script:TeleCols | Where-Object { $_ -ne 'TopProcs' -and $_ -ne 'BgWarn' })) { $tele[$c] = & $med $c }
        # 指標ごとの「同じ周の baseline 比」の中央値（画面で候補を比べて選ぶため）
        $pct = {
            param($name)
            if ($isBase) { return 0 }
            $bb = @{}
            if ($baseP) { foreach ($x in $baseP.Results) { $v = Get-Num $x.$name; if ($v -gt 0) { $bb[[int]$x.Round] = $v } } }
            $rr = @(foreach ($x in $p.Results) { $v = Get-Num $x.$name; $rd = [int]$x.Round; if ($v -gt 0 -and $bb.ContainsKey($rd)) { ($v / $bb[$rd] - 1) * 100 } })
            if ($rr.Count) { return [math]::Round((Get-Median ([double[]]$rr)), 1) }
            return [double]::NaN
        }
        $sure = {
            # どの周でも同じ向きか（1 = 全部の周で良い/悪いがそろっている、0 = 周によって向きが違う）
            param($name)
            if ($isBase) { return 1 }
            $bb = @{}
            if ($baseP) { foreach ($x in $baseP.Results) { $v = Get-Num $x.$name; if ($v -gt 0) { $bb[[int]$x.Round] = $v } } }
            $rr = @(foreach ($x in $p.Results) { $v = Get-Num $x.$name; $rd = [int]$x.Round; if ($v -gt 0 -and $bb.ContainsKey($rd)) { $v / $bb[$rd] - 1 } })
            if (-not $rr.Count) { return 0 }
            if (@($rr | Where-Object { $_ -gt 0 }).Count -eq $rr.Count -or @($rr | Where-Object { $_ -lt 0 }).Count -eq $rr.Count) { return 1 }
            return 0
        }
        [pscustomobject]@{ Phase = $Phase; Profile = $p.Name; Changes = $p.Changes; N = $(if ($isBase) { $vals.Count } else { $rv.Count })
            AvgPct = (& $pct 'Avg'); P1Pct = (& $pct 'P1'); P01Pct = (& $pct 'P01'); LatPct = (& $pct 'DispLatAvg')
            AvgSure = (& $sure 'Avg'); P1Sure = (& $sure 'P1'); P01Sure = (& $sure 'P01'); LatSure = (& $sure 'DispLatAvg'); SetJson = $(if ($p.Set) { ConvertTo-Json -InputObject $p.Set -Compress } else { '{}' })
            AvgMedian = [math]::Round((& $med 'Avg'), 1); P1Median = [math]::Round((& $med 'P1'), 1); P01Median = [math]::Round((& $med 'P01'), 1)
            SpreadPct = [math]::Round($spread, 1); DeltaPct = $(if ($isBase) { 0 } else { $delta }); RatioWidthPt = $width
            Verdict = $verdict; TrimmedPct = $trim; TrimmedVerdict = $trimVerdict; Note = ($notes -join '、')
            Adopt = ($verdict -eq '改善' -and ($trimVerdict -eq '' -or $trimVerdict -eq '改善'))
            IsBase = $isBase; Ratio = $ratio; BaseBy = $baseBy; Tele = $tele; Ref = $p }
    }
}

function Get-Warnings {
    param($Summary)
    $lim = [double](Get-Setting 'baselineDriftWarnPct' 5)
    foreach ($b in @($Summary | Where-Object { $_.IsBase })) {
        if ($b.SpreadPct -ge $lim) {
            $vals = @($b.BaseBy.Keys | Sort-Object | ForEach-Object { 'R{0}={1:N1}' -f $_, $b.BaseBy[$_] }) -join ' / '
            '{0}: baseline が周ごとに {1}% ずれています（{2}）。PCの状態が途中で変わった可能性があるので、差が小さい項目は計測し直してください' -f $b.Phase, $b.SpreadPct, $vals
        }
    }
    foreach ($s in $Summary) {
        foreach ($x in @($s.Ref.Results | Where-Object { $_.BgWarn })) { '{0} R{1} {2}: 計測中に他のプロセスが CPU を使用（{3}）' -f $s.Phase, $x.Round, $s.Profile, $x.BgWarn }
    }
}

function Format-Cell { param($v) if ($null -eq $v -or ($v -is [double] -and [double]::IsNaN($v))) { '-' } else { [string]$v } }
function Format-Signed { param([double]$v) if ([double]::IsNaN($v)) { '-' } else { $v.ToString('+0.0;-0.0;0.0', $Inv) } }

function Write-Summary {
    # summary.md / summary.csv を書き、画面にも表を出す。推奨（なければ $null）を返す
    param($All, [string]$Title, [int]$Rounds, [string]$MdPath, [string]$CsvPath)
    $All = @($All)
    $best = $All | Where-Object { $_.Adopt } | Sort-Object DeltaPct -Descending | Select-Object -First 1
    $warn = @(Get-Warnings $All)
    $maxR = 1
    foreach ($s in $All) { foreach ($x in $s.Ref.Results) { if ([int]$x.Round -gt $maxR) { $maxR = [int]$x.Round } } }
    $hasTrim = @($All | Where-Object { $_.TrimmedVerdict }).Count -gt 0

    $All | ForEach-Object {
        $o = [ordered]@{}
        foreach ($c in 'Phase', 'Profile', 'Changes', 'N', 'AvgMedian', 'P1Median', 'P01Median', 'SpreadPct', 'DeltaPct', 'Verdict', 'TrimmedPct', 'TrimmedVerdict', 'RatioWidthPt', 'Note', 'AvgPct', 'P1Pct', 'P01Pct', 'LatPct', 'AvgSure', 'P1Sure', 'P01Sure', 'LatSure', 'SetJson') { $o[$c] = $_.$c }
        for ($i = 1; $i -le $maxR; $i++) { $o["R$i"] = $(if ($_.Ratio.ContainsKey($i)) { [math]::Round($_.Ratio[$i], 1) } else { '' }) }
        foreach ($c in ($script:PmCols + $script:TeleCols | Where-Object { $_ -ne 'TopProcs' -and $_ -ne 'BgWarn' })) { $o[$c] = $_.Tele[$c] }
        [pscustomobject]$o
    } | Export-Csv -LiteralPath $CsvPath -NoTypeInformation -Encoding UTF8

    $md = New-Object System.Collections.Generic.List[string]
    $md.Add("# CS2 ベンチ結果 $Title"); $md.Add('')
    $md.Add("計測: $($script:S.captureMode) / 指標: $($script:S.scoreMetric) / 判定: 同じ周の baseline 比（%）の中央値、しきい値 ±$($script:S.minGainPct)% / 各 $Rounds 回"); $md.Add('')
    $pcf = Join-Path (Split-Path -Parent $MdPath) 'pc.json'
    if (Test-Path -LiteralPath $pcf) {
        try { $pc = Get-Content -LiteralPath $pcf -Raw -Encoding UTF8 | ConvertFrom-Json; $md.Add(('PC: {0} / {1} / {2} / {3}' -f $pc.Processor, $pc.GPU, $pc.SystemRam, $pc.OS)); $md.Add('') } catch {}
    }
    $md.Add('判定の「差は不確か」は、中央値はしきい値を超えたが周によって良い/悪いの向きが違ったもの（ばらつきの範囲かもしれない）。'); $md.Add('')
    if ($warn.Count) { $md.Add('## 警告'); $md.Add(''); foreach ($w in $warn) { $md.Add("- $w") }; $md.Add('') }
    $md.Add('## 判定'); $md.Add('')
    $th = if ($hasTrim) { ' 両端除外% | 両端除外の判定 |' } else { '' }
    $md.Add("| Phase | Profile | 変更 | N | Avg | 1% low | 0.1% low | baseline比% | 周の幅pt | 判定 |$th 注意 |")
    $md.Add('|---|---|---|---|---|---|---|---|---|---|' + $(if ($hasTrim) { '---|---|' } else { '' }) + '---|')
    foreach ($r in $All) {
        $tc = if ($hasTrim) { ' {0} | {1} |' -f (Format-Signed $r.TrimmedPct), ($r.TrimmedVerdict -replace '（.*', '') } else { '' }
        $dl = if ($r.IsBase) { '0' } else { Format-Signed $r.DeltaPct }
        $wd = if ($r.IsBase) { '-' } else { Format-Cell $r.RatioWidthPt }
        $md.Add(('| {0} | {1} | {2} | {3} | {4} | {5} | {6} | {7} | {8} | {9} |' -f $r.Phase, $r.Profile, $r.Changes, $r.N, (Format-Cell $r.AvgMedian), (Format-Cell $r.P1Median), (Format-Cell $r.P01Median), $dl, $wd, $r.Verdict) + $tc + " $($r.Note) |")
    }
    $md.Add('')
    $mname = if ([string]$script:S.scoreMetric -eq 'avg') { '平均FPS' } else { '1% low' }
    if ($best) { $md.Add("**参考（$mname が全部の周でそろって伸びた中で最大）:** $($best.Profile) → $($best.Changes)（$(Format-Signed $best.DeltaPct)%）" + $(if ($best.Note) { " ※ $($best.Note)" } else { '' })) }
    else { $md.Add("**参考:** $mname が全部の周でそろって伸びた候補はありません（差がないか、ばらつきの範囲）") }
    $md.Add('どれを使うかは、数字を見て自分で選んでください（CS2Bench.bat の「2. 結果を選ぶ」）。')
    $md.Add('')

    $md.Add('## 周ごとの baseline 比（%）'); $md.Add('')
    foreach ($ph in @($All | ForEach-Object { $_.Phase } | Select-Object -Unique)) {
        $set = @($All | Where-Object { $_.Phase -eq $ph })
        $md.Add("### $ph"); $md.Add('')
        $md.Add('| Profile | ' + (@(1..$maxR | ForEach-Object { "R$_" }) -join ' | ') + ' | 中央値 |')
        $md.Add('|---|' + ('---|' * ($maxR + 1)))
        foreach ($r in $set) {
            $cells = foreach ($i in 1..$maxR) {
                if ($r.IsBase) { if ($r.BaseBy.ContainsKey($i)) { '{0:N1} fps' -f $r.BaseBy[$i] } else { '計測失敗' } }
                elseif ($r.Ratio.ContainsKey($i)) { Format-Signed $r.Ratio[$i] } else { '-' }
            }
            $md.Add(('| {0} | {1} | {2} |' -f $r.Profile, (@($cells) -join ' | '), $(if ($r.IsBase) { '基準' } else { Format-Signed $r.DeltaPct })))
        }
        $md.Add('')
    }

    if (@($All | Where-Object { -not [double]::IsNaN($_.Tele.GpuClkAvg) -or -not [double]::IsNaN($_.Tele.CpuClkAvg) -or -not [double]::IsNaN($_.Tele.GpuBusyPct) }).Count) {
        $md.Add('## 計測中の状態（各周の値の中央値）'); $md.Add('')
        $md.Add('| Phase | Profile | GPUBusy比% | 限界の目安 | 表示遅延 平均/99% ms | GPU待ち 平均/99% ms | GPU MHz 平均/最低 | メモリ MHz | 温度 ℃ | 電力 W | GPU使用率% | VRAM MB | CPU MHz 平均/最低 | CPU使用率% |')
        $md.Add('|---|---|---|---|---|---|---|---|---|---|---|---|---|---|')
        foreach ($r in $All) {
            $t = $r.Tele; $q = { param($n) Format-Cell $t[$n] }
            $bound = if ([double]::IsNaN($t.GpuBusyPct)) { '-' } elseif ($t.GpuBusyPct -ge 95) { 'GPU' } elseif ($t.GpuBusyPct -lt 85) { 'CPU' } else { '中間' }
            $md.Add(('| {0} | {1} | {2} | {3} | {4} / {5} | {6} / {7} | {8} / {9} | {10} | {11} | {12} | {13} | {14} | {15} / {16} | {17} |' -f $r.Phase, $r.Profile, (& $q 'GpuBusyPct'), $bound,
                    (& $q 'DispLatAvg'), (& $q 'DispLatP99'), (& $q 'GpuLatAvg'), (& $q 'GpuLatP99'), (& $q 'GpuClkAvg'), (& $q 'GpuClkMin'), (& $q 'MemClkAvg'), (& $q 'GpuTempAvg'), (& $q 'GpuPowerAvg'),
                    (& $q 'GpuUtilAvg'), (& $q 'VramMaxMB'), (& $q 'CpuClkAvg'), (& $q 'CpuClkMin'), (& $q 'CpuUtilAvg')))
        }
        $md.Add('')
    }
    $md.Add('※ 「周によって改善と悪化が逆転」「周の幅」が大きい項目は Runs を増やして再計測推奨')
    [IO.File]::WriteAllLines($MdPath, $md, (New-Object System.Text.UTF8Encoding $true))

    Write-Host ''
    Write-Log ('{0,-12} {1,-20} {2,8} {3,8} {4,8} {5,7} {6,7}  {7}' -f 'Phase', 'Profile', 'Avg', '1%', '0.1%', '周の幅', '比%', '判定') 'White'
    foreach ($r in $All) {
        $c = switch -Wildcard ($r.Verdict) { '改善' { 'Green' } '悪化' { 'Red' } '計測失敗' { 'Red' } '基準' { 'White' } default { 'Gray' } }
        $note = if ($r.Note) { "  ※$($r.Note)" } else { '' }
        Write-Log ('{0,-12} {1,-20} {2,8} {3,8} {4,8} {5,7} {6,7}  {7}{8}' -f $r.Phase, $r.Profile, (Format-Cell $r.AvgMedian), (Format-Cell $r.P1Median), (Format-Cell $r.P01Median), $(if ($r.IsBase) { '-' } else { Format-Cell $r.RatioWidthPt }), $(if ($r.IsBase) { '0' } else { Format-Signed $r.DeltaPct }), $r.Verdict, $note) $c
    }
    foreach ($w in $warn) { Write-Log "警告: $w" 'Yellow' }
    if ($best) { Write-Log ("参考: {0} → {1}（{2}%、全部の周でそろって伸びた中で最大）" -f $best.Profile, $best.Changes, (Format-Signed $best.DeltaPct)) 'Green' }
    else { Write-Log '参考: 全部の周でそろって伸びた候補はありません（差がないか、ばらつきの範囲）' 'Green' }
    return $best
}

function Resolve-Option {
    # グループの値 id から {id, label, set} を返す。解像度（res）は 幅x高さ なら一覧になくても作る
    param([string]$Gid, [string]$Oid)
    $g = @($cfgObj.groups) | Where-Object { $_.id -eq $Gid } | Select-Object -First 1
    if (-not $g) { return $null }
    $o = @($g.options) | Where-Object { [string]$_.id -eq $Oid } | Select-Object -First 1
    if ($o) { return $o }
    if ($Gid -eq 'res' -and $Oid -match '^(\d{3,5})x(\d{3,5})$') {
        $w = [int]$Matches[1]; $h = [int]$Matches[2]; $r = $w / $h
        # aspectratiomode: 0 = 4:3（5:4 も含む）、1 = 16:9、2 = 16:10
        $a = if ($r -lt 1.45) { '0' } elseif ($r -lt 1.7) { '2' } else { '1' }
        $an = @{ '0' = '4:3'; '1' = '16:9'; '2' = '16:10' }[$a]
        return [pscustomobject]@{ id = $Oid; label = ('{0}×{1} ({2})' -f $w, $h, $an); set = [pscustomobject]@{ 'setting.defaultres' = [string]$w; 'setting.defaultresheight' = [string]$h; 'setting.aspectratiomode' = $a } }
    }
    return $null
}

# ================================================================ main
if (-not (Test-Path -LiteralPath $Config)) { throw "設定ファイルがありません: $Config" }
$cfgObj = Get-Content -LiteralPath $Config -Raw -Encoding UTF8 | ConvertFrom-Json
$script:S = $cfgObj.settings
if ($Runs -gt 0) { $script:S.runsPerProfile = $Runs }
if ($Metric) { $script:S | Add-Member -NotePropertyName scoreMetric -NotePropertyValue $(if ($Metric -eq 'avg') { 'avg' } else { 'p1' }) -Force }

if ($Reanalyze) {
    $dir = if (Test-Path -LiteralPath $Reanalyze) { (Resolve-Path -LiteralPath $Reanalyze).ProviderPath } else { Join-Path $script:Root ('results\' + $Reanalyze) }
    $csv = Join-Path $dir 'runs.csv'
    if (-not (Test-Path -LiteralPath $csv)) { throw "runs.csv がありません: $csv" }
    $data = @(Import-Csv -LiteralPath $csv -Encoding UTF8)
    if (-not $data.Count) { throw "runs.csv が空です: $csv" }
    if ($data[0].Source) { $script:S | Add-Member -NotePropertyName captureMode -NotePropertyValue $data[0].Source -Force }
    $all = @(foreach ($g in ($data | Group-Object Phase)) {
            $plist = @(foreach ($n in @($g.Group | ForEach-Object { $_.Profile } | Select-Object -Unique)) {
                    $rows = @($g.Group | Where-Object { $_.Profile -eq $n })
                    $p = New-Profile $n ([ordered]@{}) $rows[0].Changes
                    foreach ($x in $rows) { [void]$p.Results.Add($x) }
                    $p
                })
            Get-Summary $plist $g.Name
        })
    $rmax = ($data | ForEach-Object { [int]$_.Round } | Measure-Object -Maximum).Maximum
    [void](Write-Summary $all ((Split-Path -Leaf $dir) + '（再集計）') $rmax (Join-Path $dir 'summary.reanalyzed.md') (Join-Path $dir 'summary.reanalyzed.csv'))
    Write-Log "再集計: $(Join-Path $dir 'summary.reanalyzed.md')（元の summary はそのまま）" 'White'
    return
}

$steam = Get-SteamPath $script:S
$script:SteamExe = Join-Path $steam 'steam.exe'
$script:Cs2Dir = Get-CS2Path $script:S $steam
$script:VideoCfg = Get-VideoCfgPath $script:S $steam
if (-not $script:S.captureMode) { $script:S | Add-Member -NotePropertyName captureMode -NotePropertyValue 'vprof' -Force }
$script:S | Add-Member -NotePropertyName presentMonPath -NotePropertyValue (Find-PresentMon $script:S) -Force
$script:MapArg = ('{0} {1}' -f $script:S.workshopId, $script:S.workshopMap).Trim()
# マップの起動コマンド。mapLaunchArgs があればそれを使う（Workshop メニューから起動したときと同じ形）
$script:MapLaunch = if ($script:S.mapLaunchArgs) { [string]$script:S.mapLaunchArgs } else { '+map_workshop ' + $script:MapArg }

$currentText = [IO.File]::ReadAllText($script:VideoCfg)

if ($StateOut) {
    # 画面（CS2Bench.bat）用に今の状態を書き出す。CS2 も設定ファイルも触らない
    $mf = Join-Path $script:Root ('baseline\' + $script:AccountId + '\cs2_video.mine.txt')
    $ck = Get-VideoKeys $currentText
    $differs = @()
    if (Test-Path -LiteralPath $mf) {
        $mk = Get-VideoKeys ([IO.File]::ReadAllText($mf))
        $differs = @(@($mk.Keys) + @($ck.Keys) | Select-Object -Unique | Where-Object { $mk[$_] -ne $ck[$_] })
    }
    $lf = Join-Path $script:Root ('baseline\' + $script:AccountId + '\running.lock')
    $state = [ordered]@{
        ok = $true
        account = $(if ($script:Account) { Format-Account $script:Account } else { $script:VideoCfg })
        videoCfg = $script:VideoCfg
        accountMatch = [bool](Test-AccountMatch)
        presentMon = [string]$script:S.presentMonPath
        perfOk = $(try { [bool](Test-PerfLogAccess) } catch { $false })
        mineExists = [bool](Test-Path -LiteralPath $mf)
        mineDiffers = @($differs)
        interrupted = [bool](Test-Path -LiteralPath $lf)
        keys = $ck
    }
    [IO.File]::WriteAllText($StateOut, ($state | ConvertTo-Json -Depth 4), (New-Object System.Text.UTF8Encoding $false))
    return
}

if ($ListKeys) {
    $ck = Get-VideoKeys $currentText
    Write-Host "cs2_video.txt: $($script:VideoCfg)" -ForegroundColor Cyan
    foreach ($k in $ck.Keys) { '{0,-45} {1}' -f $k, $ck[$k] }
    return
}


if ($Setup) {
    # ---- 初回セットアップ（何度実行してもよい）
    $ok = $true
    Write-Host ''
    Write-Log '=== cs2-bench セットアップ ===' 'Cyan'
    # zip から展開したファイルの「インターネットから取得」マークを外す（PresentMon が警告で止まらないように）
    Get-ChildItem -LiteralPath $script:Root -Recurse -File -ErrorAction SilentlyContinue | Unblock-File -ErrorAction SilentlyContinue
    Write-Log "Steam    : $steam" 'Green'
    Write-Log "CS2      : $($script:Cs2Dir)" 'Green'
    if ($script:Account) { Write-Log ('アカウント: {0} ← {1}' -f (Format-Account $script:Account), $script:AccountWhy) 'Green' }
    Write-Log "設定      : $($script:VideoCfg)" 'Green'
    if (-not (Test-AccountMatch)) { $ok = $false }

    # 1) ベンチマークマップ（Angel 氏 CS2 FPS BENCHMARK DUST2）
    $wsId = [string]$script:S.workshopId
    $wsDir = Join-Path (Split-Path -Parent (Split-Path -Parent $script:Cs2Dir)) ('workshop\content\730\' + $wsId)
    if (Test-Path -LiteralPath $wsDir) { Write-Log "マップ    : ダウンロード済み（Workshop $wsId）" 'Green' }
    else {
        $ok = $false
        Write-Log "マップ    : 見つかりません（Workshop $wsId）" 'Yellow'
        Write-Log '  Steam で Workshop のページを開きます。「サブスクライブ」してから、CS2 で一度マップを起動してください（シェーダー生成のため）' 'White'
        Start-Process ('steam://url/CommunityFilePage/' + $wsId)
    }

    # 2) PresentMon
    if (-not $script:S.presentMonPath) {
        $dst = Join-Path $script:Root ('tools\' + (Split-Path -Leaf $script:PmUrl))
        Write-Log "PresentMon: 見つからないので公式リリースをダウンロードします（$($script:PmUrl)）" 'Yellow'
        try {
            New-Item -ItemType Directory -Path (Split-Path -Parent $dst) -Force | Out-Null
            [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
            $tmp = "$dst.download"
            Invoke-WebRequest -Uri $script:PmUrl -OutFile $tmp -UseBasicParsing
            $h = (Get-FileHash -LiteralPath $tmp -Algorithm SHA256).Hash
            if ($h -ne $script:PmSha256) { Remove-Item -LiteralPath $tmp -Force; throw "SHA256 が一致しません（$h）" }
            Move-Item -LiteralPath $tmp -Destination $dst -Force
            $script:S.presentMonPath = $dst
        }
        catch { $ok = $false; Write-Log "  ダウンロードに失敗しました: $($_.Exception.Message)" 'Red'; Write-Log "  手動で上の URL から入手して tools フォルダに置いてください" 'White' }
    }
    if ($script:S.presentMonPath) { Write-Log "PresentMon: $($script:S.presentMonPath)" 'Green' }

    # 3) PresentMon を管理者なしで動かすための権限（Performance Log Users）
    if (Test-PerfLogAccess) { Write-Log '権限      : OK（Performance Log Users または管理者）' 'Green' }
    else {
        $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        $inGroup = $false
        try { $inGroup = [bool](Get-LocalGroupMember -SID 'S-1-5-32-559' -ErrorAction Stop | Where-Object { $_.SID.Value -eq $sid }) } catch {}
        if ($inGroup) {
            $ok = $false
            Write-Log '権限      : グループには追加済み。サインアウト → サインインし直すと有効になります' 'Yellow'
        }
        else {
            Write-Log '権限      : PresentMon の計測には「Performance Log Users」グループへの追加が必要です（初回のみ・管理者の確認が出ます）' 'Yellow'
            $ans = Read-Host '  今追加しますか？ [Y/n]'
            if ($ans -eq '' -or $ans -match '^[Yy]') {
                $cmd = "Add-LocalGroupMember -SID 'S-1-5-32-559' -Member '$sid' -ErrorAction Stop"
                try {
                    $pr = Start-Process powershell -Verb RunAs -Wait -PassThru -WindowStyle Hidden -ArgumentList '-NoProfile', '-Command', $cmd
                    if ($pr.ExitCode -eq 0) { Write-Log '  追加しました。サインアウト → サインインし直してから Run.bat を使ってください' 'Green' }
                    else { Write-Log "  追加できませんでした（終了コード $($pr.ExitCode)）。Run.bat を右クリック →「管理者として実行」でも計測できます" 'Red' }
                }
                catch { Write-Log '  キャンセルされました。Run.bat を右クリック →「管理者として実行」でも計測できます' 'Yellow' }
            }
            # 自動で追加できない PC（Smart App Control など）向けに、手で打つコマンドを出す。SID で指定するので別の管理者で昇格しても本人が入る
            if (-not (Test-PerfLogAccess)) {
                Write-Log '  手で追加する場合:「ターミナル（管理者）」を開いて次の1行を実行 → サインアウト → サインイン' 'White'
                Write-Log "    Add-LocalGroupMember -SID S-1-5-32-559 -Member $sid" 'White'
            }
            $ok = $false
        }
    }

    # 4) その他
    if (Get-Process -Name cs2 -ErrorAction SilentlyContinue) { Write-Log 'CS2 が起動中です。計測の前に閉じてください' 'Yellow' }
    Write-Log 'Steam の「起動時にアカウントを確認する」はオフにしておいてください（毎回の自動起動が止まるため）' 'White'
    Write-Host ''
    if ($ok) { Write-Log 'セットアップ完了。次は Run.bat -DryRun で対象と所要時間を確認 → Run.bat で計測' 'Green' }
    else { Write-Log '上の黄色・赤の項目を済ませてから、もう一度 Setup.bat を実行してください' 'Yellow' }
    return
}

if (Get-Process -Name cs2 -ErrorAction SilentlyContinue) { throw 'CS2 が起動中です。閉じてから実行してください。' }

# ---- 基準設定（自分の設定）の保存・復元
# アカウントごとに分ける（baseline\<アカウントID>\）
$baseDir = Join-Path $script:Root ('baseline\' + $script:AccountId)
$mineFile = Join-Path $baseDir 'cs2_video.mine.txt'
$lockFile = Join-Path $baseDir 'running.lock'
New-Item -ItemType Directory -Path (Join-Path $baseDir 'history') -Force | Out-Null

function Restore-Mine {
    $ro = (Get-Item -LiteralPath $script:VideoCfg).IsReadOnly
    Write-VideoCfg $script:VideoCfg ([IO.File]::ReadAllText($mineFile))
    if ($ro) { (Get-Item -LiteralPath $script:VideoCfg).IsReadOnly = $true }
}

Clear-OrphanSmi

if ($Restore) {
    if (-not (Test-Path -LiteralPath $mineFile)) { throw '保存済みの基準設定がありません（まだ一度も実行していません）。' }
    Restore-Mine
    if (Test-Path -LiteralPath $lockFile) { Remove-Item -LiteralPath $lockFile -Force }
    Write-Log "基準設定に戻しました: $mineFile → $($script:VideoCfg)" 'Green'
    return
}

if ($ApplyFrom) {
    # 結果の候補を選んで適用（画面の「この設定にする」）。基準ファイルはそのままなので Restore.bat で戻せる
    if (-not (Test-Path -LiteralPath $mineFile)) { throw '保存済みの基準設定がありません（まだ一度も計測していません）。' }
    if (Test-Path -LiteralPath $lockFile) { throw '計測が途中で止まっています。先に Restore.bat で戻してください。' }
    $dir = if (Test-Path -LiteralPath $ApplyFrom) { (Resolve-Path -LiteralPath $ApplyFrom).ProviderPath } else { Join-Path $script:Root ('results\' + $ApplyFrom) }
    $csv = Join-Path $dir 'summary.csv'
    if (-not (Test-Path -LiteralPath $csv)) { throw "summary.csv がありません: $csv" }
    $row = Import-Csv -LiteralPath $csv -Encoding UTF8 | Where-Object { ('{0}|{1}' -f $_.Phase, $_.Profile) -eq $Pick } | Select-Object -First 1
    if (-not $row -or -not $row.SetJson) { throw "結果に候補がありません: $Pick（この結果は古い版で計測したため選べません）" }
    $set = [ordered]@{}
    $fj = Join-Path $dir 'fixed.json'
    if (Test-Path -LiteralPath $fj) { foreach ($pp in ((Get-Content -LiteralPath $fj -Raw -Encoding UTF8) | ConvertFrom-Json).PSObject.Properties) { $set[$pp.Name] = [string]$pp.Value } }
    foreach ($pp in ($row.SetJson | ConvertFrom-Json).PSObject.Properties) { $set[$pp.Name] = [string]$pp.Value }
    $ro = (Get-Item -LiteralPath $script:VideoCfg).IsReadOnly
    Write-VideoCfg $script:VideoCfg (Set-VideoKeys ([IO.File]::ReadAllText($mineFile)) $set)
    if ($ro) { (Get-Item -LiteralPath $script:VideoCfg).IsReadOnly = $true }
    Write-Log ('適用しました: {0}（{1}）' -f $row.Profile, $(if ($set.Count) { Format-Changes $set } else { '自分の設定のまま' })) 'Green'
    Write-Log '  このまま使うなら「今の設定を基準にする」（Run.bat -SaveBaseline）、やめるなら Restore.bat' 'White'
    return
}

if ($SaveBaseline) {
    if (Test-Path -LiteralPath $lockFile) { Write-Log '前回の計測が途中で止まっています（今の設定は試し中の可能性あり）。先に Restore.bat で戻してください。' 'Yellow'; exit 1 }
    if (Test-Path -LiteralPath $mineFile) {
        $hist = Join-Path $baseDir ('history\cs2_video.mine.{0}.txt' -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
        Move-Item -LiteralPath $mineFile -Destination $hist
        Write-Log "以前の基準は履歴に移しました: $hist"
    }
    Copy-Item -LiteralPath $script:VideoCfg -Destination $mineFile
    Write-Log "今の設定を新しい基準として保存しました: $mineFile" 'Green'
    return
}

if (-not (Test-AccountMatch) -and -not $DryRun) { exit 1 }

if (-not (Test-Path -LiteralPath $mineFile)) {
    Copy-Item -LiteralPath $script:VideoCfg -Destination $mineFile
    Write-Log "今の設定を基準として保存しました: $mineFile（Restore.bat でいつでもこれに戻せます）" 'Green'
}
elseif (Test-Path -LiteralPath $lockFile) {
    Restore-Mine
    Remove-Item -LiteralPath $lockFile -Force
    Write-Log '前回の計測が途中で止まっていたので、基準設定に戻してから始めます' 'Yellow'
}
else {
    $mk = Get-VideoKeys ([IO.File]::ReadAllText($mineFile))
    $ck = Get-VideoKeys ([IO.File]::ReadAllText($script:VideoCfg))
    $diffKeys = @(@($mk.Keys) + @($ck.Keys) | Select-Object -Unique | Where-Object { $mk[$_] -ne $ck[$_] })
    if ($diffKeys.Count) {
        foreach ($k in $diffKeys) { Write-Log ('  {0}: 基準={1} / 今={2}' -f $k, $mk[$k], $ck[$k]) 'Yellow' }
        Write-Log '今の設定が保存済みの基準と違います（上の項目）。' 'Yellow'
        Write-Log '  今の設定を新しい基準にする → Run.bat -SaveBaseline' 'White'
        Write-Log '  保存済みの基準に戻す     → Restore.bat' 'White'
        exit 1
    }
}

$script:MineText = [IO.File]::ReadAllText($mineFile)
$script:OrigText = $script:MineText
# -Fix: グループを選んだ値に固定。計測の基準（baseline）はこの値を反映したもの。終わったら自分の設定（MineText）に戻す
$script:FixSet = [ordered]@{}
foreach ($f in @($Fix | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })) {
    $gid, $oid = $f -split '=', 2
    $opt = Resolve-Option $gid $oid
    if (-not $opt) { throw "-Fix の指定が分かりません: $f（グループ=値の id。profiles.json の groups を参照）" }
    foreach ($pp in $opt.set.PSObject.Properties) { $script:FixSet[$pp.Name] = [string]$pp.Value }
}
if ($script:FixSet.Count) { $script:OrigText = Set-VideoKeys $script:OrigText $script:FixSet }
$baseKeys = Get-VideoKeys $script:OrigText

$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$script:Stamp = $stamp
$script:OutDir = Join-Path $script:Root ('results\' + $stamp)
New-Item -ItemType Directory -Path (Join-Path $script:OutDir 'logs') -Force | Out-Null
$script:LogFile = Join-Path $script:OutDir 'run.log'
$script:RunsCsv = Join-Path $script:OutDir 'runs.csv'
$script:RunNo = 0
if ($script:FixSet.Count) { [IO.File]::WriteAllText((Join-Path $script:OutDir 'fixed.json'), (ConvertTo-Json -InputObject $script:FixSet -Compress), (New-Object System.Text.UTF8Encoding $false)) }

Write-Log "Steam : $steam"
Write-Log "CS2   : $($script:Cs2Dir)"
if ($script:Account) { Write-Log ('User  : {0} ← {1}' -f (Format-Account $script:Account), $script:AccountWhy) }
Write-Log "Video : $($script:VideoCfg)"
Write-Log "Map   : $($script:MapLaunch)"
if ($script:S.captureMode -eq 'presentmon') {
    if (-not $script:S.presentMonPath) {
        Write-Log 'PresentMon 2.x が見つかりません。Setup.bat を実行してください（tools フォルダに入ります）' 'Yellow'; if (-not $DryRun) { exit 1 }
    }
    if (-not (Test-PerfLogAccess)) {
        Write-Log 'PresentMon の計測には権限が必要です。次のどちらかをしてから実行してください:' 'Yellow'
        Write-Log '  1) Setup.bat を実行 → いったんサインアウトして再サインイン（初回のみ）' 'White'
        Write-Log '  2) Run.bat を右クリック →「管理者として実行」' 'White'
        if (-not $DryRun) { exit 1 }
    }
    if ($script:S.presentMonPath) { Write-Log ("計測  : PresentMon（{0}）ベンチ開始の{1}秒後から{2}秒間" -f $script:S.presentMonPath, $script:S.captureDelaySec, $script:S.captureDurationSec) }
    if (Get-Process -Name CapFrameX -ErrorAction SilentlyContinue) { Write-Log 'CapFrameX が起動中です。計測が重なるので閉じておくのがおすすめです' 'Yellow' }
}
else { Write-Log '計測  : ベンチマークマップの VProf（Avg / P1）' }
Initialize-Telemetry
# PC の情報（CPU・GPU・メモリ・OS）。結果フォルダの pc.json と summary.md に残す（別の PC の結果を見たり変換したりするとき用）
$script:Pc = [ordered]@{ Processor = ''; GPU = ''; SystemRam = ''; OS = ''; Motherboard = '' }
try { $script:Pc.Processor = ((Get-CimInstance Win32_Processor -ErrorAction Stop | Select-Object -First 1).Name).Trim() } catch {}
try { $script:Pc.GPU = (@(Get-CimInstance Win32_VideoController -ErrorAction Stop | Where-Object { $_.Name -match 'NVIDIA|AMD|Radeon|Intel\(R\) Arc' } | ForEach-Object { $_.Name.Trim() }) -join ' / ') } catch {}
try {
    $mem = @(Get-CimInstance Win32_PhysicalMemory -ErrorAction Stop)
    if ($mem.Count) { $spd = ($mem | Select-Object -First 1).ConfiguredClockSpeed; $script:Pc.SystemRam = ('{0} GB' -f [math]::Round((($mem | Measure-Object -Property Capacity -Sum).Sum) / 1GB)) + $(if ($spd) { " $spd MT/s" } else { '' }) }
} catch {}
try { $o = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop; $script:Pc.OS = ('{0} {1}' -f $o.Caption, $o.BuildNumber).Trim() } catch {}
try { $b = Get-CimInstance Win32_BaseBoard -ErrorAction Stop | Select-Object -First 1; $script:Pc.Motherboard = ('{0} {1}' -f $b.Manufacturer, $b.Product).Trim() } catch {}
Write-Log ('PC    : {0} / {1} / {2}' -f $(if ($script:Pc.Processor) { $script:Pc.Processor } else { 'CPU 不明' }), $(if ($script:Pc.GPU) { $script:Pc.GPU } else { 'GPU 不明' }), $script:Pc.SystemRam)
if (-not $DryRun) { [IO.File]::WriteAllText((Join-Path $script:OutDir 'pc.json'), ($script:Pc | ConvertTo-Json), (New-Object System.Text.UTF8Encoding $false)) }

# CapFrameX 用の書き出し（既定はオフ）
$script:CfxDir = $null
if (Get-Setting 'capFrameXExport' $false) {
    $script:CfxDir = [Environment]::ExpandEnvironmentVariables([string](Get-Setting 'capFrameXExportDir' (Join-Path $script:OutDir 'capframex')))
    if ($script:S.captureMode -ne 'presentmon') { Write-Log 'CapFrameX 用の書き出しは captureMode = presentmon のときだけ使えます' 'Yellow'; $script:CfxDir = $null }
    elseif (-not $DryRun) { New-Item -ItemType Directory -Path $script:CfxDir -Force | Out-Null }
    if ($script:CfxDir) { Write-Log "書き出し: CapFrameX 用 CSV → $($script:CfxDir)" }
}

# プロファイル構築（現在の設定 = baseline、各 variant は baseline から差分だけ変更）
$locked = @($script:S.lockedKeys)
$locked += @($script:FixSet.Keys)
# -Try / -Allow: グループごとに試す値を決める。どちらかを指定したときは、指定しなかったグループは今の値（か -Fix の値）で固定
$tryMap = [ordered]@{}
foreach ($a in @($Allow | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ -and $_ -ne 'none' })) { $tryMap[$a] = @('*') }
foreach ($t in @($Try | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })) {
    $gid, $ids = $t -split '=', 2
    $tryMap[$gid] = @($ids -split '\|' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}
$useGroups = ($tryMap.Count -gt 0) -or ($Allow -contains 'none')
$variantList = @($cfgObj.variants)
if ($useGroups) {
    $groups = @($cfgObj.groups)
    $knownG = @($groups | ForEach-Object { $_.id })
    $unknownG = @($tryMap.Keys | Where-Object { $knownG -notcontains $_ })
    if ($unknownG.Count) { throw ('知らないグループがあります: {0}（使える名前: {1}）' -f ($unknownG -join ', '), ($knownG -join ', ')) }
    $variantList = New-Object System.Collections.ArrayList
    foreach ($g in $groups) {
        if (-not $tryMap.Contains($g.id)) { $locked += @($g.keys); continue }
        # 試すグループは lockedKeys（解像度など）より優先する。-Fix の値は基準に入っているので、同じ値の候補は下で飛ばす
        $locked = @($locked | Where-Object { @($g.keys) -notcontains $_ })
        $ids = @($tryMap[$g.id])
        if ($ids -contains '*') { $ids = @($g.options | ForEach-Object { [string]$_.id }) }
        foreach ($id in $ids) {
            $o = Resolve-Option $g.id $id
            if (-not $o) { throw "試す値が分かりません: $($g.id)=$id" }
            [void]$variantList.Add([pscustomobject]@{ name = ('{0}_{1}' -f $g.id, $o.id); set = $o.set; label = $o.label })
        }
    }
    $variantList = @($variantList)
    Write-Log ('試す    : {0}' -f ((@($groups | Where-Object { $tryMap.Contains($_.id) } | ForEach-Object { $g = $_; '{0}（{1}）' -f $g.name, $(if (@($tryMap[$g.id]) -contains '*') { '全部' } else { (@($tryMap[$g.id] | ForEach-Object { (Resolve-Option $g.id $_).label }) -join '/') }) }) -join ' / '))) 'White'
    Write-Log ('固定    : {0}' -f ((@($groups | Where-Object { -not $tryMap.Contains($_.id) } | ForEach-Object { $_.name }) -join ' / '))) 'White'
    if ($tryMap.Contains('res') -or @($script:FixSet.Keys) -contains 'setting.defaultres') {
        Write-Log '解像度を変えて比べます。Steam の起動オプションに -w / -h があると解像度が変わらないので外してください。リフレッシュレートは今のままです' 'Yellow'
    }
}
$allowList = @($tryMap.Keys)
if ($script:FixSet.Count) { Write-Log ('固定する値: {0}' -f (Format-Changes $script:FixSet)) 'White' }
$onlyList = @($Only | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
if ($onlyList.Count) {
    $known = @($variantList | ForEach-Object { $_.name })
    $unknown = @($onlyList | Where-Object { $known -notcontains $_ })
    if ($unknown.Count) { throw ('-Only に知らない名前があります: {0}（使える名前: {1}）' -f ($unknown -join ', '), ($known -join ', ')) }
}
$profiles = New-Object System.Collections.ArrayList
[void]$profiles.Add((New-Profile 'baseline' ([ordered]@{})))
foreach ($v in $variantList) {
    if ($onlyList.Count -and ($onlyList -notcontains $v.name)) { continue }
    $set = ConvertTo-OrderedHash $v.set
    $missing = @($set.Keys | Where-Object { -not $baseKeys.Contains($_) })
    $lockHit = @($set.Keys | Where-Object { $locked -contains $_ })
    $diff = @($set.Keys | Where-Object { $baseKeys.Contains($_) -and $baseKeys[$_] -ne $set[$_] })
    if ($missing.Count) { Write-Log ("skip {0}: cs2_video.txt にキーなし ({1})" -f $v.name, ($missing -join ', ')) 'Yellow'; continue }
    if ($lockHit.Count) { if (-not $allowList.Count) { Write-Log ("skip {0}: lockedKeys に含まれる ({1})" -f $v.name, ($lockHit -join ', ')) 'DarkGray' }; continue }
    if ($diff.Count -eq 0) { Write-Log ("skip {0}: 現在の設定と同じ" -f $v.name) 'DarkGray'; continue }
    [void]$profiles.Add((New-Profile $v.name $set))
}

$rounds = [int]$script:S.runsPerProfile
$perRun = [int]$script:S.estimatedRunSec + [int]$script:S.cooldownSec
$script:TotalRuns = $profiles.Count * $rounds + [int]$script:S.warmupRuns
Write-Log ('対象プロファイル {0} 個 × {1} 回 + ウォームアップ {2} 回 = {3} 回、目安 {4:N0} 分（組み合わせ検証は別）' -f `
        $profiles.Count, $rounds, $script:S.warmupRuns, $script:TotalRuns, ($script:TotalRuns * $perRun / 60)) 'White'
foreach ($p in $profiles) { Write-Log ('  - {0,-20} {1}' -f $p.Name, (Format-Changes $p.Set)) }

if ($DryRun) { Write-Log 'DryRun のため終了します'; return }

Copy-Item -LiteralPath $script:VideoCfg -Destination (Join-Path $script:OutDir 'cs2_video.original.txt')
$origReadOnly = (Get-Item -LiteralPath $script:VideoCfg).IsReadOnly
$applied = $false
Set-Content -LiteralPath $lockFile -Value $script:OutDir -Encoding UTF8
$consoleLogPath = Join-Path $script:Cs2Dir 'game\csgo\console.log'
if (Test-Path -LiteralPath $consoleLogPath) {
    Copy-Item -LiteralPath $consoleLogPath -Destination (Join-Path $script:OutDir 'console.before.log') -Force
}

try {
    # ウォームアップ（シェーダーキャッシュ等。結果は捨てる）
    for ($i = 1; $i -le [int]$script:S.warmupRuns; $i++) {
        $script:RunNo++
        Write-Log ("[warmup] {0}/{1}（結果は使いません）" -f $i, $script:S.warmupRuns) 'Cyan'
        Write-VideoCfg $script:VideoCfg $script:OrigText
        [void](Invoke-BenchRun 'warmup' (Join-Path $script:OutDir ('logs\{0:D3}_warmup.log' -f $script:RunNo)))
        Start-Sleep -Seconds ([int]$script:S.cooldownSec)
    }

    # Phase 1: 1項目ずつ
    Invoke-Rounds $profiles $rounds 'P1-single'
    $sum1 = Get-Summary $profiles 'P1-single'
    $allSummary = @($sum1)

    # Phase 2: 改善した項目を組み合わせて再検証（同じキーが衝突したら改善幅の大きい方を採用）
    # 1% low で伸びた項目の組み合わせと、平均FPSで伸びた項目の組み合わせを両方作る（同じなら1つ）。どちらを使うかは結果を見て選ぶ
    if (-not $SkipCombine) {
        $minGain = [double]$script:S.minGainPct
        $p2 = New-Object System.Collections.ArrayList
        $seen = @()
        foreach ($mt in @(@{ Col = 'P1Pct'; Name = 'combined_1pct'; Label = '1% low' }, @{ Col = 'AvgPct'; Name = 'combined_avg'; Label = '平均FPS' })) {
            $winners = @($sum1 | Where-Object { -not $_.IsBase -and $_.($mt.Col) -ge $minGain -and $_.($mt.Col -replace 'Pct$', 'Sure') -eq 1 } | Sort-Object { $_.($mt.Col) } -Descending)
            $combSet = [ordered]@{}; $used = @()
            foreach ($w in $winners) {
                $clash = @($w.Ref.Set.Keys | Where-Object { $combSet.Contains($_) })
                if ($clash.Count) { continue }
                foreach ($k in $w.Ref.Set.Keys) { $combSet[$k] = $w.Ref.Set[$k] }
                $used += $w.Profile
            }
            $sig = (@($combSet.Keys | Sort-Object | ForEach-Object { "$_=$($combSet[$_])" }) -join ';')
            if ($used.Count -ge 2 -and $seen -notcontains $sig) {
                $seen += $sig
                Write-Log ("組み合わせ検証（{0}で伸びた項目）: {1}" -f $mt.Label, ($used -join ' + ')) 'White'
                [void]$p2.Add((New-Profile $mt.Name $combSet))
            }
        }
        if ($p2.Count) {
            $p2.Insert(0, (New-Profile 'baseline_p2' ([ordered]@{})))
            $script:TotalRuns += $p2.Count * $rounds
            Invoke-Rounds $p2 $rounds 'P2-combined'
            $allSummary += @(Get-Summary $p2 'P2-combined')
        }
        else { Write-Log '改善項目が2つ未満のため組み合わせ検証は省略' 'DarkGray' }
    }

    # 集計・出力
    $best = Write-Summary $allSummary $stamp $rounds (Join-Path $script:OutDir 'summary.md') (Join-Path $script:OutDir 'summary.csv')
    if ($ApplyBest -and $best) {
        Write-VideoCfg $script:VideoCfg (Set-VideoKeys $script:OrigText $best.Ref.Set)
        $applied = $true
        Write-Log '参考の候補を cs2_video.txt に適用しました。気に入ったら「Run.bat -SaveBaseline」で新しい基準に、戻すなら「Restore.bat」' 'Green'
    }
    Write-Log "結果フォルダ: $($script:OutDir)" 'White'
}
finally {
    Stop-Smi
    Stop-CS2
    if (-not $applied) {
        Write-VideoCfg $script:VideoCfg $script:MineText
        Write-Log '基準設定（baseline\cs2_video.mine.txt）に戻しました'
    }
    if ($origReadOnly) { (Get-Item -LiteralPath $script:VideoCfg).IsReadOnly = $true }
    if (Test-Path -LiteralPath $lockFile) { Remove-Item -LiteralPath $lockFile -Force }
}
