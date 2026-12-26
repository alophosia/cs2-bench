#Requires -Version 5.1
<#
  cs2-bench のかんたん画面（CS2Bench.bat から開く）
  1. 準備・設定: 状態の確認。設定ごとに値を全部並べ、チェック1つ=その値で固定、2つ以上=その中だけ比べる、「全部」=全部試す
  2. 結果を選ぶ: 候補ごとの実測値（平均FPS・1% low・0.1% low・表示遅延）の表と棒グラフ、フレームタイムの推移・L字グラフを見て、使う設定を選ぶ
  実際の計測・適用・復元はすべて Run-CS2Bench.ps1 が行う。この画面は引数を組み立てて呼ぶだけ
#>
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[Windows.Forms.Application]::EnableVisualStyles()
# 画面なしで起動しているので、想定外のエラーはメッセージで出す
trap { [void][Windows.Forms.MessageBox]::Show("エラーが起きました。`n`n$($_.Exception.Message)`n$($_.InvocationInfo.PositionMessage)", 'cs2-bench', 'OK', 'Error'); break }

$Root = $PSScriptRoot
if (-not $Root) { $Root = Split-Path -Parent $MyInvocation.MyCommand.Definition }
$Engine = Join-Path $Root 'Run-CS2Bench.ps1'
$RunBat = Join-Path $Root 'Run.bat'
$SetupBat = Join-Path $Root 'Setup.bat'
$GuiCfg = Join-Path $Root 'gui-settings.json'
$Cfg = Get-Content -LiteralPath (Join-Path $Root 'profiles.json') -Raw -Encoding UTF8 | ConvertFrom-Json
$MinGain = [double]$Cfg.settings.minGainPct
$Inv = [Globalization.CultureInfo]::InvariantCulture

# ---------------------------------------------------------------- エンジン呼び出し
function Invoke-Hidden {
    # 画面を出さずに実行して、終了コードと出力を返す（状態の取得・適用・復元など短い処理）
    param([string[]]$EngineArgs)
    $out = [IO.Path]::GetTempFileName(); $err = [IO.Path]::GetTempFileName()
    $al = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"{0}"' -f $Engine)) + $EngineArgs
    $p = Start-Process -FilePath 'powershell.exe' -ArgumentList $al -WindowStyle Hidden -Wait -PassThru -RedirectStandardOutput $out -RedirectStandardError $err
    $r = [pscustomobject]@{ Code = $p.ExitCode; Out = [IO.File]::ReadAllText($out); Err = [IO.File]::ReadAllText($err) }
    Remove-Item -LiteralPath $out, $err -Force -ErrorAction SilentlyContinue
    return $r
}

$script:Running = $null
function Start-Visible {
    # 黒い画面で実行（計測・セットアップ）。終わったら状態を読み直す
    param([string]$Bat, [string]$ArgLine)
    if ($script:Running -and -not $script:Running.HasExited) { [void][Windows.Forms.MessageBox]::Show('実行中のウィンドウがあります。終わってから押してください。', 'cs2-bench'); return }
    $sp = @{ FilePath = $Bat; WorkingDirectory = $Root; PassThru = $true }
    if ($ArgLine) { $sp.ArgumentList = $ArgLine }
    $script:Running = Start-Process @sp
    $timer.Start()
}

function Show-Result {
    param($R, [string]$OkText)
    $msg = (($R.Out + "`n" + $R.Err) -replace '\x1b\[[0-9;]*m', '').Trim()
    if ($R.Code -eq 0 -and -not $R.Err.Trim()) { [void][Windows.Forms.MessageBox]::Show(($OkText + "`n`n" + $msg).Trim(), 'cs2-bench') }
    else { [void][Windows.Forms.MessageBox]::Show("うまくいきませんでした。`n`n$msg", 'cs2-bench', 'OK', 'Warning') }
}

# ---------------------------------------------------------------- 画面
$form = New-Object Windows.Forms.Form
$form.Text = 'cs2-bench  CS2 設定自動ベンチマーク'
$form.Size = New-Object Drawing.Size(1060, 900)
$form.StartPosition = 'CenterScreen'
$form.Font = New-Object Drawing.Font('Yu Gothic UI', 10)

$tabs = New-Object Windows.Forms.TabControl
$tabs.Dock = 'Fill'
$form.Controls.Add($tabs)
$tab1 = New-Object Windows.Forms.TabPage; $tab1.Text = '1. 準備・設定'; $tab1.Padding = New-Object Windows.Forms.Padding(10); $tab1.AutoScroll = $true
$tab2 = New-Object Windows.Forms.TabPage; $tab2.Text = '2. 結果を選ぶ'; $tab2.Padding = New-Object Windows.Forms.Padding(10)
$tabs.TabPages.AddRange(@($tab1, $tab2))

function New-Label([string]$Text, [int]$X, [int]$Y, [int]$W = 900, [int]$H = 24) {
    $l = New-Object Windows.Forms.Label; $l.Text = $Text; $l.Location = New-Object Drawing.Point($X, $Y); $l.Size = New-Object Drawing.Size($W, $H); return $l
}
function New-Button([string]$Text, [int]$X, [int]$Y, [int]$W = 180, [int]$H = 32) {
    $b = New-Object Windows.Forms.Button; $b.Text = $Text; $b.Location = New-Object Drawing.Point($X, $Y); $b.Size = New-Object Drawing.Size($W, $H); return $b
}

# --- 状態
$lblState = New-Label '状態を読み込み中…' 10 10 640 96
$btnSetup = New-Button 'セットアップ' 680 10 200
$btnReload = New-Button '状態を読み直す' 680 48 200
$tab1.Controls.AddRange(@($lblState, $btnSetup, $btnReload))

$pnlWarn = New-Object Windows.Forms.Panel
$pnlWarn.Location = New-Object Drawing.Point(10, 110); $pnlWarn.Size = New-Object Drawing.Size(900, 70); $pnlWarn.BackColor = [Drawing.Color]::FromArgb(255, 245, 220); $pnlWarn.Visible = $false
$lblWarn = New-Label '' 8 6 520 60
$btnSaveBase = New-Button '今の設定を基準にする' 540 6 170 28
$btnRestore1 = New-Button '保存した設定に戻す' 720 6 170 28
$pnlWarn.Controls.AddRange(@($lblWarn, $btnSaveBase, $btnRestore1))
$tab1.Controls.Add($pnlWarn)

# --- 設定ごとに値を全部並べる（今の値に「（今）」）。チェック1つ=その値で固定、2つ以上=その中だけ比べる、「全部」=全部の値を試す
$tab1.Controls.Add((New-Label '値にチェックを付けてください。1つだけならその値で固定、2つ以上ならその中だけを比べます。「全部」はすべての値を試します。' 10 188 1000 24))
$rowBoxes = @{}; $rowAll = @{}; $rowState = @{}; $rowPanel = @{}; $curId = @{}
$boldFont = New-Object Drawing.Font('Yu Gothic UI', 10, [Drawing.FontStyle]::Bold)

function Get-ResLabel([string]$Id) {
    if ($Id -notmatch '^(\d+)x(\d+)$') { return $Id }
    $w = [int]$Matches[1]; $h = [int]$Matches[2]; $r = $w / $h
    $an = if ([math]::Abs($r - 1.25) -lt 0.01) { '5:4' } elseif ($r -lt 1.45) { '4:3' } elseif ($r -lt 1.7) { '16:10' } elseif ($r -lt 1.85) { '16:9' } else { '{0:N2}:1' -f $r }
    return ('{0}×{1} ({2})' -f $w, $h, $an)
}

# モニター（メイン）が対応する解像度。取れなければ空（そのときは一覧をそのまま出す）
$script:Modes = @()
try {
    Add-Type -TypeDefinition @"
using System; using System.Runtime.InteropServices; using System.Collections.Generic;
public static class CS2BenchModes {
  [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
  public struct DEVMODE {
    [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmDeviceName;
    public short dmSpecVersion, dmDriverVersion, dmSize, dmDriverExtra; public int dmFields;
    public int dmPositionX, dmPositionY, dmDisplayOrientation, dmDisplayFixedOutput;
    public short dmColor, dmDuplex, dmYResolution, dmTTOption, dmCollate;
    [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmFormName;
    public short dmLogPixels; public int dmBitsPerPel, dmPelsWidth, dmPelsHeight, dmDisplayFlags, dmDisplayFrequency;
    public int dmICMMethod, dmICMIntent, dmMediaType, dmDitherType, dmReserved1, dmReserved2, dmPanningWidth, dmPanningHeight;
  }
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern bool EnumDisplaySettings(string dev, int mode, ref DEVMODE dm);
  public static string[] List() {
    var l = new List<string>(); var d = new DEVMODE(); d.dmSize = (short)Marshal.SizeOf(typeof(DEVMODE));
    for (int i = 0; EnumDisplaySettings(null, i, ref d); i++) { if (d.dmPelsWidth < 800) continue; string s = d.dmPelsWidth + "x" + d.dmPelsHeight; if (!l.Contains(s)) l.Add(s); }
    return l.ToArray();
  }
}
"@
    $script:Modes = @([CS2BenchModes]::List() | Sort-Object { [int]($_ -split 'x')[0] }, { [int]($_ -split 'x')[1] })
}
catch { $script:Modes = @() }

function Add-OptionBox {
    param([string]$Gid, [string]$Id, [string]$Label)
    $cb = New-Object Windows.Forms.CheckBox; $cb.Text = $Label; $cb.Tag = $Id; $cb.AutoSize = $true
    $cb.Add_CheckedChanged({ Update-Estimate })
    $fl = $rowPanel[$Gid]
    $btn = @($fl.Controls | Where-Object { $_ -is [Windows.Forms.Button] })
    $fl.Controls.Add($cb)
    if ($btn.Count) { $fl.Controls.SetChildIndex($btn[0], $fl.Controls.Count - 1) }   # 「その他…」は右端のまま
    [void]$rowBoxes[$Gid].Add($cb)
    return $cb
}

$y = 216
foreach ($g in $Cfg.groups) {
    $isRes = ($g.id -eq 'res')
    $h = if ($isRes) { 62 } else { 30 }
    $tab1.Controls.Add((New-Label $g.name 10 ($y + 4) 150))
    $st = New-Label '' 160 ($y + 5) 90 20; $st.ForeColor = [Drawing.Color]::DimGray; $st.Font = New-Object Drawing.Font('Yu Gothic UI', 9)
    $rowState[$g.id] = $st; $tab1.Controls.Add($st)
    $fl = New-Object Windows.Forms.FlowLayoutPanel
    $fl.Location = New-Object Drawing.Point(250, $y); $fl.Size = New-Object Drawing.Size(770, $h); $fl.WrapContents = $isRes
    $rowPanel[$g.id] = $fl; $rowBoxes[$g.id] = New-Object System.Collections.ArrayList
    $tab1.Controls.Add($fl)
    if (-not $isRes) {
        $all = New-Object Windows.Forms.CheckBox; $all.Text = '全部'; $all.AutoSize = $true; $all.ForeColor = [Drawing.Color]::DarkBlue
        $all.Margin = New-Object Windows.Forms.Padding(3, 3, 16, 3); $all.Add_CheckedChanged({ Update-Estimate })
        $fl.Controls.Add($all); $rowAll[$g.id] = $all
        foreach ($o in $g.options) { [void](Add-OptionBox $g.id ([string]$o.id) $o.label) }
    }
    else {
        $rowAll[$g.id] = $null
        foreach ($o in $g.options) { if (-not $script:Modes.Count -or $script:Modes -contains [string]$o.id) { [void](Add-OptionBox $g.id ([string]$o.id) $o.label) } }
        if ($script:Modes.Count) {
            $more = New-Object Windows.Forms.Button; $more.Text = 'その他…'; $more.AutoSize = $true
            $more.Add_Click({ Show-ResPicker })
            $fl.Controls.Add($more)
        }
    }
    $y += $h + 2
}
$tab1.Controls.Add((New-Label '垂直同期・Reflex・動的な影はいつも今の値のままです。今と違う値で固定した場合、自分の設定に反映されるのは結果から選んだときだけです。解像度を比べるときは、Steam の起動オプションの -w / -h を外してください。' 10 ($y + 2) 1010 40))
$yOpt = $y + 46

function Show-ResPicker {
    # モニターが対応する解像度から選んで、解像度の行に足す
    $d = New-Object Windows.Forms.Form; $d.Text = '解像度を追加'; $d.Size = New-Object Drawing.Size(320, 480); $d.StartPosition = 'CenterParent'; $d.Font = $form.Font
    $cl = New-Object Windows.Forms.CheckedListBox; $cl.Location = New-Object Drawing.Point(10, 10); $cl.Size = New-Object Drawing.Size(285, 370); $cl.CheckOnClick = $true
    $have = @($rowBoxes['res'] | ForEach-Object { [string]$_.Tag })
    $ids = @($script:Modes | Where-Object { $have -notcontains $_ })
    foreach ($m in $ids) { [void]$cl.Items.Add((Get-ResLabel $m)) }
    $ok = New-Object Windows.Forms.Button; $ok.Text = '追加'; $ok.Location = New-Object Drawing.Point(10, 390); $ok.Size = New-Object Drawing.Size(285, 34); $ok.DialogResult = 'OK'
    $d.Controls.AddRange(@($cl, $ok)); $d.AcceptButton = $ok
    if ($d.ShowDialog($form) -eq 'OK') {
        foreach ($i in $cl.CheckedIndices) { $cb = Add-OptionBox 'res' $ids[$i] (Get-ResLabel $ids[$i]); $cb.Checked = $true }
    }
}

# --- 計測のしかた
$gb = New-Object Windows.Forms.GroupBox; $gb.Text = '計測のしかた'; $gb.Location = New-Object Drawing.Point(10, $yOpt); $gb.Size = New-Object Drawing.Size(1000, 110)
$gb.Controls.Add((New-Label '各値を何回ずつ測るか' 10 26 250))
$cbRuns = New-Object Windows.Forms.ComboBox; $cbRuns.DropDownStyle = 'DropDownList'; $cbRuns.Location = New-Object Drawing.Point(10, 52); $cbRuns.Width = 220
[void]$cbRuns.Items.AddRange(@('2回（お試し・短い）', '3回（標準）', '5回（精密・長い）')); $cbRuns.SelectedIndex = 1
$gb.Controls.Add($cbRuns)
$chkComb = New-Object Windows.Forms.CheckBox; $chkComb.Text = '伸びた値の組み合わせも測る（1% low 基準と平均FPS 基準の2通り）'; $chkComb.Location = New-Object Drawing.Point(250, 26); $chkComb.Width = 430; $chkComb.Checked = $true
$gb.Controls.Add($chkComb)
$lblTime = New-Label '' 250 54 430 50
$gb.Controls.Add($lblTime)
$btnStart = New-Button '計測を始める' 720 30 260 60
$btnStart.Font = New-Object Drawing.Font('Yu Gothic UI', 12, [Drawing.FontStyle]::Bold)
$gb.Controls.Add($btnStart)
$tab1.Controls.Add($gb)
$tab1.Controls.Add((New-Label '計測中は PC に触らず、CS2 を前面に出したままにしてください。終わると（途中で止めても次回）自動で自分の設定に戻ります。解像度も含めて元に戻ります。' 10 ($yOpt + 116) 1010 22))

# --- 2. 結果を選ぶ
$tab2.Controls.Add((New-Label '結果' 10 12 50))
$cbResult = New-Object Windows.Forms.ComboBox; $cbResult.DropDownStyle = 'DropDownList'; $cbResult.Location = New-Object Drawing.Point(60, 10); $cbResult.Width = 300
$tab2.Controls.Add($cbResult)
$btnOpenMd = New-Button '詳しい表を開く' 380 8 160
$btnOpenDir = New-Button 'フォルダを開く' 550 8 140
$tab2.Controls.AddRange(@($btnOpenMd, $btnOpenDir))
$lblInfo = New-Label ("数字は中央値。( ) は基準（今の設定＋固定した値）との差で、±{0}% 未満は「ほぼ同じ」。「?」は周によって良い/悪いが入れ替わった差（ばらつきかも）。遅延は小さいほどよい。" -f $MinGain) 10 44 1010 40
$lblInfo.AutoSize = $true; $lblInfo.MaximumSize = New-Object Drawing.Size(1010, 0)
$tab2.Controls.Add($lblInfo)
$lblPc = New-Label '' 700 4 330 38; $lblPc.ForeColor = [Drawing.Color]::DimGray; $lblPc.Font = New-Object Drawing.Font('Yu Gothic UI', 8.5)
$tab2.Controls.Add($lblPc)
$lv = New-Object Windows.Forms.ListView
$lv.View = 'Details'; $lv.FullRowSelect = $true; $lv.MultiSelect = $true; $lv.HideSelection = $false
$lv.Location = New-Object Drawing.Point(10, 88); $lv.Size = New-Object Drawing.Size(1010, 234); $lv.ShowItemToolTips = $true
foreach ($c in @(@('候補', 170), @('変える内容', 200), @('平均FPS', 105), @('1% low', 105), @('0.1% low', 105), @('表示遅延', 100), @('ひとことで', 200))) { [void]$lv.Columns.Add($c[0], $c[1]) }
$tab2.Controls.Add($lv)
$tipPc = New-Object Windows.Forms.ToolTip
function Set-ListTop {
    # 説明文の行数は表示倍率やフォントで変わるので、実際の高さに合わせて表を下げる（表の下端は固定）
    $top = [math]::Max(88, $lblInfo.Bottom + 6); $bottom = 322
    $lv.Top = $top; $lv.Height = $bottom - $top
}
$tab2.Add_Layout({ Set-ListTop })
$btnApply = New-Button 'この設定にする' 10 330 200 36
$btnApply.Font = New-Object Drawing.Font('Yu Gothic UI', 11, [Drawing.FontStyle]::Bold)
$btnSaveBase2 = New-Button '今の設定を基準にする' 220 330 200 36
$btnRestore2 = New-Button '自分の設定に戻す' 430 330 200 36
$tab2.Controls.AddRange(@($btnApply, $btnSaveBase2, $btnRestore2))
$tab2.Controls.Add((New-Label 'Ctrl / Shift で複数選ぶと、下のグラフに重ねて表示します（「この設定にする」は1つだけ選んで押す）。' 640 336 390 40))

# --- グラフ（.NET 標準の Chart。追加のインストールは不要）
$script:ChartOk = $true
try { Add-Type -AssemblyName System.Windows.Forms.DataVisualization } catch { $script:ChartOk = $false }
$Palette = @('#1f77b4', '#d62728', '#2ca02c', '#ff7f0e', '#9467bd', '#8c564b') | ForEach-Object { [Drawing.ColorTranslator]::FromHtml($_) }
if ($script:ChartOk) {
    $tab2.Controls.Add((New-Label '比べる数字' 10 382 90))
    $cbMetric = New-Object Windows.Forms.ComboBox; $cbMetric.DropDownStyle = 'DropDownList'; $cbMetric.Location = New-Object Drawing.Point(100, 378); $cbMetric.Width = 150
    [void]$cbMetric.Items.AddRange(@('1% low', '0.1% low', '平均FPS', '表示遅延')); $cbMetric.SelectedIndex = 0
    $tab2.Controls.Add($cbMetric)
    $tab2.Controls.Add((New-Label 'グラフ' 470 382 60))
    $cbFt = New-Object Windows.Forms.ComboBox; $cbFt.DropDownStyle = 'DropDownList'; $cbFt.Location = New-Object Drawing.Point(530, 378); $cbFt.Width = 200
    [void]$cbFt.Items.AddRange(@('フレームタイムの推移', 'L字（パーセンタイル）', 'FPS の推移（1秒平均）')); $cbFt.SelectedIndex = 0
    $tab2.Controls.Add($cbFt)
    $tab2.Controls.Add((New-Label '周' 745 382 30))
    $cbRound = New-Object Windows.Forms.ComboBox; $cbRound.DropDownStyle = 'DropDownList'; $cbRound.Location = New-Object Drawing.Point(775, 378); $cbRound.Width = 80
    $tab2.Controls.Add($cbRound)

    $chBar = New-Object Windows.Forms.DataVisualization.Charting.Chart
    $chBar.Location = New-Object Drawing.Point(10, 410); $chBar.Size = New-Object Drawing.Size(450, 370)
    $a = New-Object Windows.Forms.DataVisualization.Charting.ChartArea 'a'
    $a.AxisX.Interval = 1; $a.AxisX.MajorGrid.Enabled = $false; $a.AxisY.MajorGrid.LineColor = [Drawing.Color]::Gainsboro
    $a.AxisX.LabelStyle.Font = New-Object Drawing.Font('Yu Gothic UI', 8); $a.AxisY.LabelStyle.Font = New-Object Drawing.Font('Yu Gothic UI', 8)
    $chBar.ChartAreas.Add($a); $tab2.Controls.Add($chBar)

    $chFt = New-Object Windows.Forms.DataVisualization.Charting.Chart
    $chFt.Location = New-Object Drawing.Point(470, 410); $chFt.Size = New-Object Drawing.Size(550, 370)
    $a2 = New-Object Windows.Forms.DataVisualization.Charting.ChartArea 'a'
    $a2.AxisX.MajorGrid.LineColor = [Drawing.Color]::Gainsboro; $a2.AxisY.MajorGrid.LineColor = [Drawing.Color]::Gainsboro
    $a2.AxisX.LabelStyle.Font = New-Object Drawing.Font('Yu Gothic UI', 8); $a2.AxisY.LabelStyle.Font = New-Object Drawing.Font('Yu Gothic UI', 8)
    $a2.CursorX.IsUserSelectionEnabled = $true; $a2.AxisX.ScaleView.Zoomable = $true
    $chFt.ChartAreas.Add($a2)
    $lg = New-Object Windows.Forms.DataVisualization.Charting.Legend 'l'; $lg.Docking = 'Top'; $lg.Font = New-Object Drawing.Font('Yu Gothic UI', 8)
    $chFt.Legends.Add($lg); $tab2.Controls.Add($chFt)
    $tab2.Controls.Add((New-Label '右のグラフはドラッグで拡大、ダブルクリックで元に戻ります。フレームタイムは小さいほど、L字は右端（まれな重いフレーム）が低いほどカクつきにくい。' 10 786 1010 22))
}
else { $tab2.Controls.Add((New-Label 'グラフの部品（.NET の Chart）を読み込めなかったため、グラフは表示できません。表と「詳しい表を開く」で確認してください。' 10 390 1000 40)) }

# ---------------------------------------------------------------- 処理
$script:State = $null
function Update-State {
    $tmp = [IO.Path]::GetTempFileName()
    $r = Invoke-Hidden @('-StateOut', ('"{0}"' -f $tmp))
    $script:State = $null
    if ($r.Code -eq 0 -and (Test-Path -LiteralPath $tmp) -and (Get-Item -LiteralPath $tmp).Length -gt 0) {
        $script:State = Get-Content -LiteralPath $tmp -Raw -Encoding UTF8 | ConvertFrom-Json
    }
    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    $s = $script:State
    if (-not $s) {
        $why = (($r.Err + $r.Out) -replace '\x1b\[[0-9;]*m', '').Trim()
        if ($why -match 'NEED_ACCOUNT') { $why = 'CS2 の設定があるアカウントが複数あります。「セットアップ」でアカウントを選んでください。' }
        $lblState.Text = "状態を読めませんでした。`n$why"
        $lblState.ForeColor = [Drawing.Color]::DarkRed
        $btnStart.Enabled = $false
        return
    }
    $ng = @()
    if (-not $s.presentMon) { $ng += 'PresentMon がありません' }
    if (-not $s.perfOk) { $ng += '計測の権限がありません（セットアップ後にサインインし直し）' }
    if (-not $s.accountMatch) { $ng += 'Steam にログイン中のアカウントが違います' }
    $lines = @("アカウント: $($s.account)", "PresentMon: $(if ($s.presentMon) { 'OK' } else { 'なし' })    権限: $(if ($s.perfOk) { 'OK' } else { '未設定' })")
    if ($ng.Count) { $lines += ('→ ' + ($ng -join ' / ') + '。「セットアップ」を押してください') }
    else { $lines += '準備OK' }
    $lblState.Text = $lines -join "`n"
    $lblState.ForeColor = $(if ($ng.Count) { [Drawing.Color]::DarkRed } else { [Drawing.Color]::DarkGreen })
    Update-CurrentMarks

    $warn = ''
    if ($s.interrupted) { $warn = '前回の計測が途中で止まっています。今の CS2 の設定は試し中のものかもしれません。「保存した設定に戻す」を押してください。' }
    elseif (@($s.mineDiffers).Count) { $warn = ('今の CS2 の設定が、保存した自分の設定（基準）と違います（{0} 項目）。今の設定を使うなら「今の設定を基準にする」、戻すなら「保存した設定に戻す」。' -f @($s.mineDiffers).Count) }
    $pnlWarn.Visible = [bool]$warn; $lblWarn.Text = $warn
    $script:Ready = (-not $ng.Count) -and (-not $warn)
    Update-Estimate
}

function Update-CurrentMarks {
    # 今の値に「（今）」を付ける。どの値にも当てはまらなければ「今の値」を足す（解像度は 幅×高さ で足す）
    foreach ($g in $Cfg.groups) {
        $list = $rowBoxes[$g.id]
        foreach ($cb in @($list | Where-Object { [string]$_.Tag -eq '__cur' })) { $rowPanel[$g.id].Controls.Remove($cb); $list.Remove($cb) }
        $hit = $null
        if ($g.id -eq 'res') { $hit = '{0}x{1}' -f $script:State.keys.'setting.defaultres', $script:State.keys.'setting.defaultresheight' }
        else {
            foreach ($o in $g.options) {
                $same = $true
                foreach ($pp in $o.set.PSObject.Properties) { if ([string]$script:State.keys.($pp.Name) -ne [string]$pp.Value) { $same = $false } }
                if ($same) { $hit = [string]$o.id }
            }
        }
        if ($hit -and -not @($list | Where-Object { [string]$_.Tag -eq $hit }).Count) {
            if ($g.id -eq 'res') { [void](Add-OptionBox 'res' $hit (Get-ResLabel $hit)) } else { $hit = $null }
        }
        if (-not $hit) {
            $raw = (@($g.keys | ForEach-Object { [string]$script:State.keys.$_ }) -join '/')
            $cb = Add-OptionBox $g.id '__cur' "今の値（$raw）"; $hit = '__cur'
        }
        $curId[$g.id] = $hit
        foreach ($cb in $list) {
            $t = [string]$cb.Text -replace '（今）$', ''
            if ([string]$cb.Tag -eq $hit) { $cb.Text = $t + '（今）'; $cb.Font = $boldFont } else { $cb.Text = $t; $cb.Font = $form.Font }
        }
    }
    Apply-Selection
}

function Get-Checked { param([string]$Gid) @($rowBoxes[$Gid] | Where-Object { $_.Checked } | ForEach-Object { [string]$_.Tag }) }
function Get-Plan {
    # グループごとの扱い: fixed（今の値）/ fix（別の値で固定）/ try（選んだ値を比べる）/ all（全部）
    param($G)
    $cur = $curId[$G.id]
    if ($rowAll[$G.id] -and $rowAll[$G.id].Checked) { return @{ Mode = 'all'; Ids = @(); Fix = $null } }
    $c = @(Get-Checked $G.id)
    if ($c.Count -eq 0) { return @{ Mode = 'fixed'; Ids = @(); Fix = $null } }
    if ($c.Count -eq 1) { if ($c[0] -eq $cur) { return @{ Mode = 'fixed'; Ids = @(); Fix = $null } } else { return @{ Mode = 'fix'; Ids = @(); Fix = $c[0] } } }
    $fix = if ($c -contains $cur) { $null } else { @($c | Where-Object { $_ -ne '__cur' })[0] }
    return @{ Mode = 'try'; Ids = @($c | Where-Object { $_ -ne '__cur' }); Fix = $fix }
}
function Get-TryArgs { @($Cfg.groups | ForEach-Object { $p = Get-Plan $_; if ($p.Mode -eq 'all') { '{0}=*' -f $_.id } elseif ($p.Mode -eq 'try') { '{0}={1}' -f $_.id, ($p.Ids -join '|') } }) }
function Get-FixList { @($Cfg.groups | ForEach-Object { $p = Get-Plan $_; if ($p.Fix) { '{0}={1}' -f $_.id, $p.Fix } }) }
function Get-OptSet {
    param([string]$Gid, [string]$Id)
    $g = @($Cfg.groups) | Where-Object { $_.id -eq $Gid } | Select-Object -First 1
    $o = @($g.options) | Where-Object { [string]$_.id -eq $Id } | Select-Object -First 1
    if ($o) { $h = @{}; foreach ($pp in $o.set.PSObject.Properties) { $h[$pp.Name] = [string]$pp.Value }; return $h }
    if ($Gid -eq 'res' -and $Id -match '^(\d+)x(\d+)$') {
        $w = [int]$Matches[1]; $hh = [int]$Matches[2]; $r = $w / $hh
        return @{ 'setting.defaultres' = [string]$w; 'setting.defaultresheight' = [string]$hh; 'setting.aspectratiomode' = $(if ($r -lt 1.45) { '0' } elseif ($r -lt 1.7) { '2' } else { '1' }) }
    }
    return @{}
}
function Get-Runs { @(2, 3, 5)[$cbRuns.SelectedIndex] }

function Update-Estimate {
    $n = 0
    foreach ($g in $Cfg.groups) {
        $p = Get-Plan $g
        $rowState[$g.id].Text = switch ($p.Mode) { 'all' { '全部試す' } 'try' { "比べる（$(@($p.Ids).Count)）" } 'fix' { '別の値で固定' } default { '今の値で固定' } }
        $rowState[$g.id].ForeColor = $(if ($p.Mode -eq 'all' -or $p.Mode -eq 'try') { [Drawing.Color]::DarkBlue } else { [Drawing.Color]::DimGray })
    }
    if ($script:State) {
        # 基準 = 今の値に、固定で選んだ値を重ねたもの。基準と同じ候補は飛ばす
        $base = @{}
        foreach ($pp in $script:State.keys.PSObject.Properties) { $base[$pp.Name] = [string]$pp.Value }
        foreach ($f in Get-FixList) { $gid, $oid = $f -split '=', 2; $h = Get-OptSet $gid $oid; foreach ($k in $h.Keys) { $base[$k] = $h[$k] } }
        foreach ($g in $Cfg.groups) {
            $p = Get-Plan $g
            $ids = if ($p.Mode -eq 'all') { @($g.options | ForEach-Object { [string]$_.id }) } elseif ($p.Mode -eq 'try') { $p.Ids } else { @() }
            foreach ($id in $ids) {
                $h = Get-OptSet $g.id $id
                if (@($h.Keys | Where-Object { -not $base.ContainsKey($_) }).Count) { continue }
                if (@($h.Keys | Where-Object { $base[$_] -ne $h[$_] }).Count) { $n++ }
            }
        }
    }
    $per = ([double]$Cfg.settings.estimatedRunSec + [double]$Cfg.settings.cooldownSec) / 60
    $r = Get-Runs
    $min = (($n + 1) * $r + [int]$Cfg.settings.warmupRuns) * $per
    $txt = "試す値: $n 個　目安: 約 {0:N0} 分" -f $min
    if ($chkComb.Checked -and $n -ge 2) { $txt += "（組み合わせで最大 +{0:N0} 分）" -f (3 * $r * $per) }
    if ($n -eq 0) { $txt = '比べる値がありません。迷っている設定で、値を2つ以上チェックするか「全部」を選んでください。' }
    $lblTime.Text = $txt
    if ($script:State) { $btnStart.Enabled = ($n -gt 0) -and $script:Ready }
}

function Save-GuiCfg {
    $sel = [ordered]@{}
    foreach ($g in $Cfg.groups) {
        $ids = @(Get-Checked $g.id | ForEach-Object { if ($_ -eq $curId[$g.id]) { 'current' } else { $_ } })
        $sel[$g.id] = [ordered]@{ all = [bool]($rowAll[$g.id] -and $rowAll[$g.id].Checked); ids = $ids }
    }
    $o = [ordered]@{ version = 3; runs = $cbRuns.SelectedIndex; combine = $chkComb.Checked; selection = $sel }
    [IO.File]::WriteAllText($GuiCfg, ($o | ConvertTo-Json -Depth 4), (New-Object System.Text.UTF8Encoding $false))
}
$script:Saved = $null; $script:SelApplied = $false
function Read-GuiCfg {
    if (-not (Test-Path -LiteralPath $GuiCfg)) { return }
    try {
        $o = Get-Content -LiteralPath $GuiCfg -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($null -ne $o.runs) { $cbRuns.SelectedIndex = [int]$o.runs }
        if ($null -ne $o.combine) { $chkComb.Checked = [bool]$o.combine }
        if ($o.version -eq 3) { $script:Saved = $o.selection }
    }
    catch {}
}
function Apply-Selection {
    # 初回: 前回の選択を戻す。なければ全部「今の値で固定」（今の値だけにチェック）
    if ($script:SelApplied) { return }
    $script:SelApplied = $true
    foreach ($g in $Cfg.groups) {
        foreach ($cb in $rowBoxes[$g.id]) { $cb.Checked = $false }
        $sv = if ($script:Saved) { $script:Saved.($g.id) } else { $null }
        if (-not $sv) { ($rowBoxes[$g.id] | Where-Object { [string]$_.Tag -eq $curId[$g.id] } | Select-Object -First 1).Checked = $true; continue }
        if ($rowAll[$g.id]) { $rowAll[$g.id].Checked = [bool]$sv.all }
        foreach ($id in @($sv.ids)) {
            $t = if ($id -eq 'current') { $curId[$g.id] } else { [string]$id }
            $cb = $rowBoxes[$g.id] | Where-Object { [string]$_.Tag -eq $t } | Select-Object -First 1
            if (-not $cb -and $g.id -eq 'res' -and $t -match '^\d+x\d+$') { $cb = Add-OptionBox 'res' $t (Get-ResLabel $t) }
            if ($cb) { $cb.Checked = $true }
        }
    }
    Update-Estimate
}

# --- 結果
function Update-ResultList {
    $cbResult.Items.Clear()
    $dirs = @(Get-ChildItem -LiteralPath (Join-Path $Root 'results') -Directory -ErrorAction SilentlyContinue |
        Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'summary.csv') } | Sort-Object Name -Descending)
    foreach ($d in $dirs) { [void]$cbResult.Items.Add($d.Name) }
    if ($cbResult.Items.Count) { $cbResult.SelectedIndex = 0 } else { $lv.Items.Clear() }
}

function Format-Cell {
    param($Value, $Pct, [bool]$LowerBetter = $false, [string]$Fmt = 'N0', [bool]$Sure = $true)
    $v = 0.0
    if (-not [double]::TryParse([string]$Value, [Globalization.NumberStyles]::Float, $Inv, [ref]$v)) { return '-' }
    $t = $v.ToString($Fmt, $Inv)
    $p = 0.0
    if ([double]::TryParse([string]$Pct, [Globalization.NumberStyles]::Float, $Inv, [ref]$p) -and $p -ne 0) { $t += ' ({0}%{1})' -f $p.ToString('+0.0;-0.0', $Inv), $(if ($Sure) { '' } else { '?' }) }
    return $t
}

function Test-Sure {
    # 全部の周で同じ向きだったか。古い結果（列なし）はそろっていた扱い
    param($Row, [string]$Col)
    $c = $Col -replace 'Pct$', 'Sure'
    if (-not $Row.PSObject.Properties[$c]) { return $true }
    return ([string]$Row.$c -eq '1')
}

function Get-Summary1 {
    # 「ひとことで」: しきい値を超えた差だけを言う（遅延は小さいほどよい）。周によって向きが違う差は「?」付きで別に出す
    param($Row)
    $good = @(); $bad = @(); $unsure = @()
    foreach ($m in @(@('P1Pct', '1%↑', '1%↓', 1), @('P01Pct', '0.1%↑', '0.1%↓', 1), @('AvgPct', '平均↑', '平均↓', 1), @('LatPct', '遅延↓', '遅延↑', -1))) {
        $p = 0.0
        if (-not [double]::TryParse([string]$Row.($m[0]), [Globalization.NumberStyles]::Float, $Inv, [ref]$p)) { continue }
        $p = $p * $m[3]
        $lab = if ($p -ge $MinGain) { $m[1] } elseif ($p -le -$MinGain) { $m[2] } else { $null }
        if (-not $lab) { continue }
        if (-not (Test-Sure $Row $m[0])) { $unsure += ($lab + '?') }
        elseif ($p -gt 0) { $good += $lab } else { $bad += $lab }
    }
    $t = @()
    if ($good.Count) { $t += ('良: ' + ($good -join ' ')) }
    if ($bad.Count) { $t += ('悪: ' + ($bad -join ' ')) }
    if ($unsure.Count) { $t += ('不確か: ' + ($unsure -join ' ')) }
    if (-not $t.Count) { return 'ほぼ同じ（見た目で選んでOK）' }
    return ($t -join ' / ')
}

function Get-SetText {
    # SetJson（cs2_video.txt のキーと値）を「影の品質: 最高」のような表示名にする。分からないキーはそのまま出す
    param([string]$Json)
    $set = @{}
    try { foreach ($pp in ($Json | ConvertFrom-Json).PSObject.Properties) { $set[$pp.Name] = [string]$pp.Value } } catch { return @() }
    $used = @{}; $out = @()
    if ($set.ContainsKey('setting.defaultres') -and $set.ContainsKey('setting.defaultresheight')) {
        $out += [pscustomobject]@{ Group = '解像度'; Value = ('{0}×{1}' -f $set['setting.defaultres'], $set['setting.defaultresheight']) }
        foreach ($k in 'setting.defaultres', 'setting.defaultresheight', 'setting.aspectratiomode') { $used[$k] = 1 }
    }
    foreach ($g in $Cfg.groups) {
        if ($g.id -eq 'res') { continue }
        foreach ($o in $g.options) {
            $keys = @($o.set.PSObject.Properties | ForEach-Object { $_.Name })
            if (-not $keys.Count) { continue }
            $hit = $true
            foreach ($k in $keys) { if (-not $set.ContainsKey($k) -or $set[$k] -ne [string]$o.set.$k) { $hit = $false; break } }
            if ($hit) { $out += [pscustomobject]@{ Group = $g.name; Value = $o.label }; foreach ($k in $keys) { $used[$k] = 1 }; break }
        }
    }
    foreach ($k in $set.Keys) { if (-not $used.ContainsKey($k)) { $out += [pscustomobject]@{ Group = ($k -replace '^setting\.', ''); Value = $set[$k] } } }
    return $out
}

function Show-ResultRows {
    $lv.Items.Clear()
    if ($cbResult.SelectedIndex -lt 0) { return }
    $dir = Join-Path $Root ('results\' + $cbResult.SelectedItem)
    $rows = @(Import-Csv -LiteralPath (Join-Path $dir 'summary.csv') -Encoding UTF8)
    $script:ResDir = $dir; $script:ResRows = $rows
    $lblPc.Text = ''; $tipPc.SetToolTip($lblPc, '')
    $pcf = Join-Path $dir 'pc.json'
    if (Test-Path -LiteralPath $pcf) {
        try {
            $pc = Get-Content -LiteralPath $pcf -Raw -Encoding UTF8 | ConvertFrom-Json
            $cpu = ([string]$pc.Processor -replace '\s+\d+-Core Processor\s*$', '' -replace '\s+with Radeon.*$', '').Trim()
            $lblPc.Text = ('{0}{1}{2}' -f $cpu, [Environment]::NewLine, $pc.GPU)
            $tipPc.SetToolTip($lblPc, (@($pc.Processor, $pc.GPU, $pc.SystemRam, $pc.OS, $pc.Motherboard) | Where-Object { $_ }) -join [Environment]::NewLine)
        } catch {}
    }
    $script:RunRows = @()
    if (Test-Path -LiteralPath (Join-Path $dir 'runs.csv')) { $script:RunRows = @(Import-Csv -LiteralPath (Join-Path $dir 'runs.csv') -Encoding UTF8) }
    $old = -not ($rows | Where-Object { $_.PSObject.Properties['SetJson'] })
    $hasFix = Test-Path -LiteralPath (Join-Path $dir 'fixed.json')
    foreach ($r in $rows) {
        $isBase = $r.Profile -like 'baseline*'
        $bn = if ($hasFix) { '固定した値だけ' } else { '今の設定' }
        $parts = @(); if (-not $isBase -and $r.PSObject.Properties['SetJson'] -and $r.SetJson) { $parts = @(Get-SetText $r.SetJson) }
        $chg = if ($isBase) { '-' } elseif ($parts.Count) { ($parts | ForEach-Object { '{0}: {1}' -f $_.Group, $_.Value }) -join ' / ' } else { $r.Changes -replace 'defaultres=(\d+); defaultresheight=(\d+); aspectratiomode=\d', '【解像度 $1×$2】' }
        $name = if ($isBase) { if ($r.Phase -like 'P2*') { "$bn（組み合わせ比較用）" } else { $bn } }
        elseif ($r.Profile -eq 'combined_1pct') { '組み合わせ（1% low 重視）' }
        elseif ($r.Profile -eq 'combined_avg') { '組み合わせ（平均FPS 重視）' }
        elseif ($r.Profile -like 'combined*') { '組み合わせ' }
        elseif ($parts.Count -eq 1) { '{0}: {1}' -f $parts[0].Group, $parts[0].Value }
        else { $r.Profile }
        if ($lv.Items.ContainsKey($name)) { $name = '{0}（{1}）' -f $name, $r.Profile }   # グラフの系列名は重ねられないので
        $it = New-Object Windows.Forms.ListViewItem($name)
        [void]$it.SubItems.Add($chg)
        [void]$it.SubItems.Add((Format-Cell $r.AvgMedian $r.AvgPct $false 'N0' (Test-Sure $r 'AvgPct')))
        [void]$it.SubItems.Add((Format-Cell $r.P1Median $r.P1Pct $false 'N0' (Test-Sure $r 'P1Pct')))
        [void]$it.SubItems.Add((Format-Cell $r.P01Median $r.P01Pct $false 'N0' (Test-Sure $r 'P01Pct')))
        [void]$it.SubItems.Add((Format-Cell $r.DispLatAvg $r.LatPct $true 'N2' (Test-Sure $r 'LatPct')))
        $one = if ($isBase) { '基準' } elseif ($old) { $r.Verdict } else { Get-Summary1 $r }
        [void]$it.SubItems.Add($one)
        $it.ToolTipText = ('{0}{1}変える内容: {2}{1}{3}' -f $name, [Environment]::NewLine, $chg, $one)
        $it.Tag = ('{0}|{1}' -f $r.Phase, $r.Profile)
        $it.Name = $name
        if ($isBase) { $it.ForeColor = [Drawing.Color]::DimGray }
        if ($r.Phase -like 'P2*') { $it.BackColor = [Drawing.Color]::FromArgb(235, 245, 255) }
        [void]$lv.Items.Add($it)
    }
    $btnApply.Enabled = -not $old
    if ($script:ChartOk) {
        $cbRound.Items.Clear()
        $maxR = (@($script:RunRows | ForEach-Object { [int]$_.Round }) + @(1) | Measure-Object -Maximum).Maximum
        for ($i = 1; $i -le $maxR; $i++) { [void]$cbRound.Items.Add([string]$i) }
        $cbRound.SelectedIndex = 0
        if ($lv.Items.Count -gt 1) { $lv.Items[1].Selected = $true }   # 最初の候補を選んでおく
        Update-Charts
    }
    if ($old) { [void][Windows.Forms.MessageBox]::Show('この結果は古い版で計測したため、ここから設定を選べません（表は見られます）。', 'cs2-bench') }
}

function Get-Num2 { param($x) $d = 0.0; if ([double]::TryParse([string]$x, [Globalization.NumberStyles]::Float, $Inv, [ref]$d)) { $d } else { [double]::NaN } }

function Get-FrametimeFile {
    # runs.csv の回番号から logs\<回>_<候補>(_retryN).frametimes.txt を探す（再計測した回は最後のもの）
    param([string]$Phase, [string]$Profile, [int]$Round)
    $run = $script:RunRows | Where-Object { $_.Phase -eq $Phase -and $_.Profile -eq $Profile -and [int]$_.Round -eq $Round } | Select-Object -First 1
    if (-not $run) { return $null }
    $pre = '{0:D3}_{1}' -f [int]$run.Run, $Profile
    $f = @(Get-ChildItem -LiteralPath (Join-Path $script:ResDir 'logs') -Filter "$pre*.frametimes.txt" -ErrorAction SilentlyContinue | Sort-Object Name)
    if (-not $f.Count) { return $null }
    return $f[-1].FullName
}

function Update-Charts {
    if (-not $script:ChartOk -or -not $script:ResRows) { return }
    $sel = @($lv.SelectedItems | ForEach-Object { [string]$_.Tag })
    # 棒グラフ: 全候補の中央値。選んだ候補は色付き、基準は灰色
    $chBar.Series.Clear(); $chBar.Titles.Clear()
    $col = @('P1Median', 'P01Median', 'AvgMedian', 'DispLatAvg')[$cbMetric.SelectedIndex]
    $unit = @('fps', 'fps', 'fps', 'ms（小さいほどよい）')[$cbMetric.SelectedIndex]
    [void]$chBar.Titles.Add(('{0}  [{1}]' -f $cbMetric.SelectedItem, $unit))
    $sr = New-Object Windows.Forms.DataVisualization.Charting.Series 's'
    $sr.ChartType = 'Bar'; $sr.IsValueShownAsLabel = $true; $sr.Font = New-Object Drawing.Font('Yu Gothic UI', 8)
    $items = @($lv.Items)
    for ($i = $items.Count - 1; $i -ge 0; $i--) {
        $it = $items[$i]
        $r = $script:ResRows | Where-Object { ('{0}|{1}' -f $_.Phase, $_.Profile) -eq $it.Tag } | Select-Object -First 1
        $v = Get-Num2 $r.$col
        if ([double]::IsNaN($v)) { continue }
        $pi = $sr.Points.AddXY($it.Name, [math]::Round($v, $(if ($col -eq 'DispLatAvg') { 2 } else { 0 })))
        $pt = $sr.Points[$pi]
        $k = [array]::IndexOf($sel, [string]$it.Tag)
        $pt.Color = $(if ($k -ge 0) { $Palette[$k % $Palette.Count] } elseif ($r.Profile -like 'baseline*') { [Drawing.Color]::Silver } else { [Drawing.Color]::LightSteelBlue })
    }
    $chBar.Series.Add($sr)
    $vals = @($sr.Points | ForEach-Object { $_.YValues[0] })
    if ($vals.Count) {
        # 差が見えるよう、縦軸を 0 からではなく最小値の少し下から
        $mn = ($vals | Measure-Object -Minimum).Minimum; $mx = ($vals | Measure-Object -Maximum).Maximum
        $pad = [math]::Max(($mx - $mn) * 0.3, $mx * 0.02)
        $chBar.ChartAreas[0].AxisY.Minimum = [math]::Floor([math]::Max(0, $mn - $pad)); $chBar.ChartAreas[0].AxisY.Maximum = [math]::Ceiling($mx + $pad / 3)
    }

    # 右: 選んだ候補のフレームタイム（同じ周の記録を重ねる）
    $chFt.Series.Clear(); $chFt.Titles.Clear()
    $a2 = $chFt.ChartAreas[0]; $a2.AxisX.ScaleView.ZoomReset(0)
    $mode = $cbFt.SelectedIndex
    $round = [int]$cbRound.SelectedItem
    $a2.AxisX.Title = @('時間 [秒]', 'パーセンタイル [%]', '時間 [秒]')[$mode]
    $a2.AxisY.Title = @('フレームタイム [ms]', 'フレームタイム [ms]', 'FPS')[$mode]
    $a2.AxisX.Minimum = [double]::NaN; $a2.AxisX.Maximum = [double]::NaN
    if ($mode -eq 1) { $a2.AxisX.Minimum = 90; $a2.AxisX.Maximum = 100 } else { $a2.AxisX.Minimum = 0 }
    $a2.AxisX.LabelStyle.Format = '0.##'; $a2.AxisX.IntervalAutoMode = 'VariableCount'; $a2.AxisX.IntervalOffset = 0
    $missing = @()
    for ($k = 0; $k -lt [math]::Min($sel.Count, $Palette.Count); $k++) {
        $ph, $pf = $sel[$k] -split '\|', 2
        $file = Get-FrametimeFile $ph $pf $round
        $nm = ($lv.Items | Where-Object { $_.Tag -eq $sel[$k] } | Select-Object -First 1).Name
        if (-not $file) { $missing += $nm; continue }
        $lines = [IO.File]::ReadAllLines($file); $ft = [double[]]($lines.Where({ $_ }))
        if (-not $ft.Count) { $missing += $nm; continue }
        $s = New-Object Windows.Forms.DataVisualization.Charting.Series $nm
        $s.ChartType = 'FastLine'; $s.Color = $Palette[$k]; $s.BorderWidth = 1
        if ($mode -eq 0) {
            # 6万点ほどあるので、配列を作ってまとめて渡す
            $xs = New-Object 'double[]' $ft.Length; $t = 0.0
            for ($j = 0; $j -lt $ft.Length; $j++) { $t += $ft[$j] / 1000; $xs[$j] = $t }
            $s.Points.DataBindXY($xs, $ft)
        }
        elseif ($mode -eq 1) {
            # L字: パーセンタイルごとのフレームタイム（右端ほどまれな重いフレーム）
            $srt = [double[]]$ft.Clone(); [Array]::Sort($srt)
            $s.ChartType = 'Line'; $s.BorderWidth = 2
            for ($q = 90.0; $q -le 99.99; $q += 0.05) { [void]$s.Points.AddXY($q, $srt[[math]::Min($srt.Length - 1, [int][math]::Floor($q / 100 * $srt.Length))]) }
            [void]$s.Points.AddXY(100, $srt[-1])
        }
        else {
            $s.ChartType = 'Line'; $s.BorderWidth = 2
            $t = 0.0; $sec = 1; $cnt = 0; $sum = 0.0
            foreach ($x in $ft) { $t += $x / 1000; $cnt++; $sum += $x; if ($t -ge $sec) { [void]$s.Points.AddXY($sec, [math]::Round(1000 * $cnt / $sum, 0)); $sec++; $cnt = 0; $sum = 0.0 } }
        }
        $chFt.Series.Add($s)
    }
    $msg = if (-not $sel.Count) { '表から候補を選ぶと、ここに表示します' } elseif ($missing.Count) { 'フレームタイムの記録がありません: ' + ($missing -join ', ') } else { '' }
    if ($msg) { [void]$chFt.Titles.Add($msg) }
}

# ---------------------------------------------------------------- イベント
$timer = New-Object Windows.Forms.Timer
$timer.Interval = 2000
$timer.Add_Tick({
        if ($script:Running -and $script:Running.HasExited) {
            $timer.Stop(); $script:Running = $null
            Update-State; Update-ResultList
        }
    })

$btnReload.Add_Click({ Update-State; Update-ResultList })
$btnSetup.Add_Click({ Start-Visible $SetupBat '' })
$cbRuns.Add_SelectedIndexChanged({ Update-Estimate })
$chkComb.Add_CheckedChanged({ Update-Estimate })

$btnStart.Add_Click({
        Save-GuiCfg
        $try = Get-TryArgs
        $fix = Get-FixList
        $a = @('-Try', ('"{0}"' -f ($try -join ',')), '-Runs', (Get-Runs))
        if ($fix.Count) { $a += @('-Fix', ('"{0}"' -f ($fix -join ','))) }
        if (-not $chkComb.Checked) { $a += '-SkipCombine' }
        $lab = { param($g, $id) $cb = $rowBoxes[$g.id] | Where-Object { [string]$_.Tag -eq $id } | Select-Object -First 1; if ($cb) { $cb.Text -replace '（今）$', '' } else { $id } }
        $lines = @(foreach ($g in $Cfg.groups) {
                $p = Get-Plan $g
                switch ($p.Mode) {
                    'all' { '・{0}: 全部試す' -f $g.name }
                    'try' { '・{0}: {1} を比べる{2}' -f $g.name, ((@($p.Ids | ForEach-Object { & $lab $g $_ })) -join ' / '), $(if ($p.Fix) { '（基準は ' + (& $lab $g $p.Fix) + '）' } else { '' }) }
                    'fix' { '・{0}: {1} で固定' -f $g.name, (& $lab $g $p.Fix) }
                }
            })
        $msg = "次の内容で計測を始めます（ほかの設定は今の値で固定）。`n`n$(if ($lines.Count) { $lines -join "`n" } else { '' })`n`n$($lblTime.Text)`n`n黒い画面が開きます。終わったら「2. 結果を選ぶ」で設定を選べます。"
        if ([Windows.Forms.MessageBox]::Show($msg, 'cs2-bench', 'OKCancel') -ne 'OK') { return }
        Start-Visible $RunBat ($a -join ' ')
    })

$saveBase = {
    if ([Windows.Forms.MessageBox]::Show('今の CS2 の設定を「自分の設定（基準）」として保存します。以前の基準は history に残ります。', 'cs2-bench', 'OKCancel') -ne 'OK') { return }
    Show-Result (Invoke-Hidden @('-SaveBaseline')) '保存しました。'
    Update-State
}
$restore = {
    Show-Result (Invoke-Hidden @('-Restore')) '自分の設定に戻しました。'
    Update-State
}
$btnSaveBase.Add_Click($saveBase); $btnSaveBase2.Add_Click($saveBase)
$btnRestore1.Add_Click($restore); $btnRestore2.Add_Click($restore)

$cbResult.Add_SelectedIndexChanged({ Show-ResultRows })
if ($script:ChartOk) {
    $script:ChartTimer = New-Object Windows.Forms.Timer; $script:ChartTimer.Interval = 250
    $script:ChartTimer.Add_Tick({ $script:ChartTimer.Stop(); Update-Charts })
    # 複数選択中に何度も描き直さないよう、選択が落ち着いてから描く
    $lv.Add_SelectedIndexChanged({ $script:ChartTimer.Stop(); $script:ChartTimer.Start() })
    $cbMetric.Add_SelectedIndexChanged({ Update-Charts }); $cbFt.Add_SelectedIndexChanged({ Update-Charts }); $cbRound.Add_SelectedIndexChanged({ Update-Charts })
    $chFt.Add_DoubleClick({ $chFt.ChartAreas[0].AxisX.ScaleView.ZoomReset(0) })
}
$btnOpenDir.Add_Click({ if ($cbResult.SelectedIndex -ge 0) { Start-Process (Join-Path $Root ('results\' + $cbResult.SelectedItem)) } })
$btnOpenMd.Add_Click({ if ($cbResult.SelectedIndex -ge 0) { Start-Process 'notepad.exe' -ArgumentList ('"{0}"' -f (Join-Path $Root ('results\' + $cbResult.SelectedItem + '\summary.md'))) } })
$btnApply.Add_Click({
        if ($lv.SelectedItems.Count -ne 1) { [void][Windows.Forms.MessageBox]::Show('表から候補を1つだけ選んでください。', 'cs2-bench'); return }
        if (Get-Process -Name cs2 -ErrorAction SilentlyContinue) { [void][Windows.Forms.MessageBox]::Show('CS2 を閉じてから押してください。', 'cs2-bench'); return }
        $it = $lv.SelectedItems[0]
        $r = Invoke-Hidden @('-ApplyFrom', ('"{0}"' -f (Join-Path $Root ('results\' + $cbResult.SelectedItem))), '-Pick', ('"{0}"' -f $it.Tag))
        Show-Result $r "「$($it.Text)」を CS2 の設定に反映しました。`n気に入ったら「今の設定を基準にする」、やめるなら「自分の設定に戻す」。"
        Update-State
    })

$form.Add_Shown({
        Read-GuiCfg
        $form.Refresh()
        Update-State
        Update-ResultList
    })
$form.Add_FormClosing({ Save-GuiCfg })
[void]$form.ShowDialog()
