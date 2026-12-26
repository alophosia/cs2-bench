#Requires -Version 5.1
<#
  cs2-bench の結果を CapFrameX のキャプチャ（JSON）に変換する
  - 入力: results\<日時>\logs\*.frametimes.txt（1行1フレームの ms）と runs.csv（周・プロファイル・時刻）
  - 出力: CapFrameX が自分で保存するのと同じ形式の JSON（Info + Runs[].CaptureData）
          既定の出力先は「ドキュメント\CapFrameX\Captures\cs2-bench\<日時>\」。CapFrameX のフォルダツリーにそのまま出る
  - 元のファイルは読むだけで、変更・削除しない

  使い方:
    Convert-CapFrameX.bat                         # 最新の結果フォルダを変換
    Convert-CapFrameX.bat 20261220-071639         # 指定した結果フォルダ（名前 or フルパス、複数可）
    Convert-CapFrameX.bat -All                    # frametimes がある結果フォルダを全部
    Convert-CapFrameX.bat -Combine                # 1回ごとに加えて「フェーズ×プロファイル」で全周をまとめた JSON も作る
    Convert-CapFrameX.bat -OutDir D:\cfx          # 出力先を変える（この下に <日時>\ を作る）
    Convert-CapFrameX.bat -IncludeWarmup          # ウォームアップ回も含める（既定は除外）
    Convert-CapFrameX.bat -Force                  # 既にある JSON も作り直す（既定はスキップ）

  frametimes.txt には PresentMon の FrameTime（= MsBetweenPresents）しか残っていないため、それだけだと
  GPUBusy・CPUBusy・表示遅延などは入らない（0）。同じ名前の .pm.min.csv（profiles.json の keepCsvColumns）があれば、
  その列（CPUBusy / GPUBusy / DisplayLatency / DisplayedTime / PresentMode など）も入れる。
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0, ValueFromRemainingArguments = $true)]
    [string[]]$Path,
    [string]$OutDir = '',
    [switch]$All,
    [switch]$Combine,
    [switch]$IncludeWarmup,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
$Inv = [Globalization.CultureInfo]::InvariantCulture
$Root = $PSScriptRoot
if (-not $Root) { $Root = Split-Path -Parent $MyInvocation.MyCommand.Definition }
$ResultsRoot = Join-Path $Root 'results'
$Utf8 = New-Object System.Text.UTF8Encoding $false

# ---------------------------------------------------------------- helpers
function Get-CfxCaptureDir {
    # CapFrameX の既定の保存先（ドキュメント\CapFrameX\Captures）。OneDrive に移したドキュメントもこれで取れる
    $docs = [Environment]::GetFolderPath('MyDocuments')
    if (-not $docs) { return $null }
    return (Join-Path $docs 'CapFrameX\Captures')
}

function Get-Sha1Hex([byte[]]$Bytes) {
    $sha = [Security.Cryptography.SHA1]::Create()
    try { return (-join ($sha.ComputeHash($Bytes) | ForEach-Object { $_.ToString('x2') })) } finally { $sha.Dispose() }
}

function Get-StableGuid([string]$Key) {
    # 同じ回を何度変換しても同じ Id にする（CapFrameX 側で重複扱いにならないように）
    $md5 = [Security.Cryptography.MD5]::Create()
    try { return (New-Object Guid (, $md5.ComputeHash([Text.Encoding]::UTF8.GetBytes($Key)))).ToString() } finally { $md5.Dispose() }
}

function ConvertTo-JsonString([string]$s) {
    if ($null -eq $s) { return 'null' }
    $sb = New-Object System.Text.StringBuilder ($s.Length + 2)
    [void]$sb.Append('"')
    foreach ($ch in $s.ToCharArray()) {
        switch ($ch) {
            '"' { [void]$sb.Append('\"') }
            '\' { [void]$sb.Append('\\') }
            "`n" { [void]$sb.Append('\n') }
            "`r" { [void]$sb.Append('\r') }
            "`t" { [void]$sb.Append('\t') }
            default {
                if ([int]$ch -lt 0x20) { [void]$sb.AppendFormat('\u{0:x4}', [int]$ch) } else { [void]$sb.Append($ch) }
            }
        }
    }
    [void]$sb.Append('"')
    return $sb.ToString()
}

function Read-Frametimes([string]$File) {
    # 1行1値（ms、小数点は .）。空行・0以下・数値でない行は捨てる
    $list = New-Object 'System.Collections.Generic.List[double]' 80000
    $float = [Globalization.NumberStyles]::Float
    $v = 0.0
    foreach ($line in [IO.File]::ReadLines($File)) {
        $t = $line.Trim()
        if ($t.Length -eq 0) { continue }
        if ([double]::TryParse($t, $float, $Inv, [ref]$v) -and $v -gt 0) { $list.Add($v) }
    }
    return , $list.ToArray()
}

function Get-SystemInfo([string]$ResultDir) {
    # CapFrameX の Info 欄に出す PC 情報。取れないものは空のまま
    $info = [ordered]@{ Processor = ''; GPU = ''; SystemRam = ''; Motherboard = ''; OS = ''; GPUDriverVersion = ''; ApiInfo = ''; ResolutionInfo = '' }
    try { $info.Processor = ((Get-CimInstance Win32_Processor -ErrorAction Stop | Select-Object -First 1).Name).Trim() } catch {}
    try {
        $gpu = Get-CimInstance Win32_VideoController -ErrorAction Stop | Where-Object { $_.Name -match 'NVIDIA|AMD|Radeon|Intel\(R\) Arc' } | Select-Object -First 1
        if ($gpu) { $info.GPU = $gpu.Name.Trim() }
    } catch {}
    try {
        $mem = @(Get-CimInstance Win32_PhysicalMemory -ErrorAction Stop)
        if ($mem.Count) {
            $gb = [math]::Round((($mem | Measure-Object -Property Capacity -Sum).Sum) / 1GB)
            $spd = ($mem | Select-Object -First 1).ConfiguredClockSpeed
            $info.SystemRam = ('{0} GB' -f $gb) + $(if ($spd) { " $spd MT/s" } else { '' })
        }
    } catch {}
    try { $b = Get-CimInstance Win32_BaseBoard -ErrorAction Stop | Select-Object -First 1; $info.Motherboard = ('{0} {1}' -f $b.Manufacturer, $b.Product).Trim() } catch {}
    try { $o = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop; $info.OS = ('{0} {1}' -f $o.Caption, $o.BuildNumber).Trim() } catch {}

    # CS2 のログ（GPU 名・ドライバー・API）
    $log = Get-ChildItem -LiteralPath (Join-Path $ResultDir 'logs') -Filter '*.log' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($log) {
        $text = [IO.File]::ReadAllText($log.FullName)
        $m = [regex]::Match($text, "Creating render device for graphics adapter \d+ '([^']+)'")
        if ($m.Success -and -not $info.GPU) { $info.GPU = $m.Groups[1].Value }
        $m = [regex]::Match($text, 'Determined driver version[^:]*:\s*(\d+)\.(\d+)\.(\d+)\.(\d+)')
        if ($m.Success) {
            # Windows のドライバー番号 32.0.16.1088 → NVIDIA 表記 610.88（下5桁）
            $tail = ($m.Groups[3].Value + $m.Groups[4].Value.PadLeft(4, '0'))
            if ($info.GPU -match 'NVIDIA' -and $tail.Length -ge 5) {
                $t5 = $tail.Substring($tail.Length - 5)
                $info.GPUDriverVersion = '{0}.{1}' -f [int]$t5.Substring(0, 3), $t5.Substring(3)
            }
            else { $info.GPUDriverVersion = '{0}.{1}.{2}.{3}' -f $m.Groups[1].Value, $m.Groups[2].Value, $m.Groups[3].Value, $m.Groups[4].Value }
        }
        $m = [regex]::Match($text, 'Successfully created (dx\d+|vulkan) swap chain', 'IgnoreCase')
        if ($m.Success) { $info.ApiInfo = $m.Groups[1].Value.ToUpper() }
    }
    # 解像度（計測前に保存した cs2_video.txt）
    $vid = Join-Path $ResultDir 'cs2_video.original.txt'
    if (Test-Path -LiteralPath $vid) {
        $t = [IO.File]::ReadAllText($vid)
        $w = [regex]::Match($t, '"setting\.defaultres"\s+"(\d+)"'); $h = [regex]::Match($t, '"setting\.defaultresheight"\s+"(\d+)"')
        if ($w.Success -and $h.Success) { $info.ResolutionInfo = '{0}x{1}' -f $w.Groups[1].Value, $h.Groups[1].Value }
    }
    return $info
}

function Read-PmMin([string]$File) {
    # Run-CS2Bench.ps1 の keepCsvColumns で残した PresentMon 2.x の列（.pm.min.csv）を CapFrameX の配列にする
    $float = [Globalization.NumberStyles]::Float
    $sr = New-Object IO.StreamReader($File)
    try {
        $hdr = $sr.ReadLine()
        if (-not $hdr) { return $null }
        $cols = $hdr.TrimStart([char]0xFEFF).Split(',')
        $find = { param([string[]]$names) foreach ($nm in $names) { $j = [Array]::IndexOf($cols, $nm); if ($j -ge 0) { return $j } }; return -1 }
        $iFt = & $find @('FrameTime', 'msBetweenPresents')
        if ($iFt -lt 0) { return $null }
        $map = [ordered]@{
            CpuActive = (& $find @('CPUBusy', 'MsCPUBusy')); GpuActive = (& $find @('GPUBusy', 'msGPUActive'))
            MsUntilDisplayed = (& $find @('DisplayLatency', 'msUntilDisplayed')); MsBetweenDisplayChange = (& $find @('DisplayedTime', 'msBetweenDisplayChange'))
            MsInPresentAPI = (& $find @('PresentRuntime', 'msInPresentAPI')); AnimationError = (& $find @('AnimationError', 'MsAnimationError'))
            AllowsTearing = (& $find @('AllowsTearing')); SyncInterval = (& $find @('SyncInterval')); PresentMode = (& $find @('PresentMode'))
        }
        $pmNames = @{ 'Hardware: Legacy Flip' = 1; 'Hardware: Legacy Copy to front buffer' = 2; 'Hardware: Independent Flip' = 3; 'Composed: Flip' = 4
            'Composed: Copy with GPU GDI' = 5; 'Composed: Copy with CPU GDI' = 6; 'Composed: Composition Atlas' = 7; 'Hardware Composed: Independent Flip' = 8 }
        $ft = New-Object 'System.Collections.Generic.List[double]' 80000
        $lists = @{}
        foreach ($k in $map.Keys) { if ($map[$k] -ge 0) { $lists[$k] = New-Object 'System.Collections.Generic.List[string]' 80000 } }
        $iLat = $map['MsUntilDisplayed']
        $drop = $null
        if ($iLat -ge 0) { $drop = New-Object 'System.Collections.Generic.List[string]' 80000 }
        $v = 0.0
        while ($null -ne ($line = $sr.ReadLine())) {
            $c = $line.Split(',')
            if ($c.Length -lt $cols.Length) { continue }
            if (-not [double]::TryParse($c[$iFt], $float, $Inv, [ref]$v) -or $v -le 0) { continue }
            $ft.Add($v)
            foreach ($k in $lists.Keys) {
                $raw = $c[$map[$k]]
                if ($k -eq 'PresentMode') { $pm = $pmNames[$raw]; if (-not $pm) { $pm = 9 }; $lists[$k].Add([string]$pm); continue }
                if ($k -eq 'AnimationError') { if ([double]::TryParse($raw, $float, $Inv, [ref]$v)) { $lists[$k].Add($v.ToString('R', $Inv)) } else { $lists[$k].Add('"NaN"') }; continue }
                if ([double]::TryParse($raw, $float, $Inv, [ref]$v)) { $lists[$k].Add($v.ToString('R', $Inv)) } else { $lists[$k].Add('0') }
            }
            # 画面に出なかったフレームは DisplayLatency が NA
            if ($null -ne $drop) { if ($c[$iLat] -eq 'NA') { $drop.Add('true') } else { $drop.Add('false') } }
        }
    }
    finally { $sr.Dispose() }
    $extra = @{}
    foreach ($k in $lists.Keys) { $extra[$k] = ($lists[$k] -join ',') }
    if ($null -ne $drop) { $extra['Dropped'] = ($drop -join ',') }
    return [pscustomobject]@{ Frametimes = $ft.ToArray(); Extra = $extra; Columns = @($lists.Keys) }
}

function Write-RepeatArray($sb, [string]$Name, [string]$Value, [int]$Count) {
    [void]$sb.Append('"').Append($Name).Append('":[').Append(((@($Value) * $Count) -join ',')).Append('],')
}

function Write-CfxSession {
    # CapFrameX.Data.Session の Session / SessionInfo / SessionRun / SessionCaptureData と同じ形で書く。
    # CapFrameX は全配列をフレーム数ぶん読むので、値がない列も 0 で埋める（CSV 読み込み時と同じ既定値）
    param([string]$OutFile, [System.Collections.IDictionary]$Info, [object[]]$Runs, [string]$Hash)
    $sb = New-Object System.Text.StringBuilder (4MB * [math]::Max(1, $Runs.Count))
    [void]$sb.Append('{"Hash":').Append((ConvertTo-JsonString $Hash)).Append(',"Info":{')
    $first = $true
    foreach ($k in $Info.Keys) {
        if (-not $first) { [void]$sb.Append(',') }; $first = $false
        [void]$sb.Append((ConvertTo-JsonString $k)).Append(':').Append((ConvertTo-JsonString ([string]$Info[$k])))
    }
    [void]$sb.Append('},"Runs":[')
    $t0 = 0.0   # 複数周をまとめるときは CapFrameX と同じく時間を通しでつなぐ
    for ($r = 0; $r -lt $Runs.Count; $r++) {
        $ft = [double[]]$Runs[$r].Frametimes
        $n = $ft.Length
        if ($r) { [void]$sb.Append(',') }
        [void]$sb.Append('{"Hash":').Append((ConvertTo-JsonString $Runs[$r].Hash)).Append(',"PresentMonRuntime":"DXGI","SampleTime":0,"CaptureData":{')
        # TimeInSeconds（各フレームの開始時刻）
        [void]$sb.Append('"TimeInSeconds":[')
        $t = $t0
        for ($i = 0; $i -lt $n; $i++) {
            if ($i) { [void]$sb.Append(',') }
            [void]$sb.Append($t.ToString('0.0######', $Inv))
            $t += $ft[$i] / 1000.0
        }
        $t0 = $t
        [void]$sb.Append('],"MsBetweenPresents":[')
        for ($i = 0; $i -lt $n; $i++) { if ($i) { [void]$sb.Append(',') }; [void]$sb.Append($ft[$i].ToString('R', $Inv)) }
        [void]$sb.Append('],')
        # .pm.min.csv があればその列（GPUBusy / CPUBusy / 表示遅延など）、なければ既定値
        $x = $Runs[$r].Extra
        if (-not $x) { $x = @{} }
        # 既定: AllowTear で画面に出るのは全フレームなので、表示間隔 = フレームタイム
        if (-not $x.Contains('MsBetweenDisplayChange')) { $x['MsBetweenDisplayChange'] = (($ft | ForEach-Object { $_.ToString('R', $Inv) }) -join ',') }
        $defaults = [ordered]@{
            MsBetweenDisplayChange = $null; MsInPresentAPI = '0'; MsUntilRenderComplete = '0'; MsUntilDisplayed = '0'; QPCTime = '0'
            PresentMode = '0'; SyncInterval = '0'; PcLatency = '0'; GpuActive = '0'; CpuActive = '0'
            AllowsTearing = '1'; Dropped = 'false'; FrameType = '""'; AnimationError = '"NaN"'
        }
        foreach ($z in $defaults.Keys) {
            if ($x.Contains($z)) { [void]$sb.Append('"').Append($z).Append('":[').Append($x[$z]).Append('],') }
            else { Write-RepeatArray $sb $z $defaults[$z] $n }
        }
        [void]$sb.Append('"LayerIndex":[]}}')
    }
    [void]$sb.Append(']}')
    $tmp = "$OutFile.tmp"
    [IO.File]::WriteAllText($tmp, $sb.ToString(), $Utf8)
    Move-Item -LiteralPath $tmp -Destination $OutFile -Force
}

function Get-Pct([double[]]$Sorted, [double]$Q) {
    # Run-CS2Bench.ps1 の Get-PctValue と同じ数え方（CapFrameX と同じ）
    $n = $Sorted.Length
    if ($n -eq 0) { return [double]::NaN }
    $i = [int][math]::Ceiling($Q * $n) - 1
    if ($i -lt 0) { $i = 0 }; if ($i -ge $n) { $i = $n - 1 }
    return $Sorted[$i]
}

# ---------------------------------------------------------------- 対象フォルダ
$targets = @()
if ($Path -and $Path.Count) {
    foreach ($p in $Path) {
        $p = $p.Trim('"').TrimEnd('\')
        if (-not $p) { continue }
        $d = if (Test-Path -LiteralPath $p -PathType Container) { (Resolve-Path -LiteralPath $p).Path } else { Join-Path $ResultsRoot $p }
        if ((Split-Path -Leaf $d) -eq 'logs') { $d = Split-Path -Parent $d }
        if (-not (Test-Path -LiteralPath (Join-Path $d 'logs'))) { Write-Host "結果フォルダが見つかりません: $p" -ForegroundColor Yellow; continue }
        $targets += $d
    }
}
else {
    $withFt = @(Get-ChildItem -LiteralPath $ResultsRoot -Directory -ErrorAction SilentlyContinue | Sort-Object Name |
        Where-Object { Get-ChildItem -LiteralPath (Join-Path $_.FullName 'logs') -Filter '*.frametimes.txt' -ErrorAction SilentlyContinue | Select-Object -First 1 })
    if ($All) { $targets = @($withFt | ForEach-Object { $_.FullName }) }
    elseif ($withFt.Count) { $targets = @($withFt[-1].FullName) }
}
if (-not $targets.Count) { Write-Host 'frametimes.txt がある結果フォルダがありません（profiles.json の captureMode = presentmon / keepFrametimes = true で計測した結果だけ変換できます）' -ForegroundColor Yellow; exit 1 }

if (-not $OutDir) {
    $cfx = Get-CfxCaptureDir
    if ($cfx -and (Test-Path -LiteralPath (Split-Path -Parent $cfx))) { $OutDir = Join-Path $cfx 'cs2-bench' }
    else {
        $OutDir = ''
        Write-Host 'CapFrameX のフォルダ（ドキュメント\CapFrameX）が見つからないので、各結果フォルダの capframex\ に出力します' -ForegroundColor Yellow
    }
}

$sys = $null
$totalFiles = 0
foreach ($dir in $targets) {
    $stamp = Split-Path -Leaf $dir
    $dest = if ($OutDir) { Join-Path $OutDir $stamp } else { Join-Path $dir 'capframex' }
    New-Item -ItemType Directory -Path $dest -Force | Out-Null
    Write-Host ''
    Write-Host "[$stamp] → $dest" -ForegroundColor Cyan
    # PC 情報は結果ごとに取る。計測時に保存した pc.json があればそれを優先（別の PC の結果を変換しても、計測した PC の CPU/GPU が入る）
    $sys = Get-SystemInfo $dir
    $pcf = Join-Path $dir 'pc.json'
    if (Test-Path -LiteralPath $pcf) {
        try { $pc = Get-Content -LiteralPath $pcf -Raw -Encoding UTF8 | ConvertFrom-Json; foreach ($k in 'Processor', 'GPU', 'SystemRam', 'OS', 'Motherboard') { if ($pc.$k) { $sys[$k] = [string]$pc.$k } } } catch {}
    }

    # runs.csv（Run 番号 → フェーズ・周・プロファイル・変更内容・時刻・集計値）
    $rows = @{}
    $csv = Join-Path $dir 'runs.csv'
    if (Test-Path -LiteralPath $csv) { foreach ($r in (Import-Csv -LiteralPath $csv -Encoding UTF8)) { $rows[[int]$r.Run] = $r } }

    # 同じ番号に _retry があれば、そちら（成功した方）を使う
    $files = @{}
    foreach ($f in (Get-ChildItem -LiteralPath (Join-Path $dir 'logs') -Filter '*.frametimes.txt' | Sort-Object Name)) {
        $m = [regex]::Match($f.Name, '^(\d+)_(.+?)(_retry)?\.frametimes\.txt$')
        if (-not $m.Success) { continue }
        $no = [int]$m.Groups[1].Value
        if ($files.ContainsKey($no) -and -not $m.Groups[3].Success) { continue }
        $files[$no] = [pscustomobject]@{ No = $no; Name = $m.Groups[2].Value; File = $f.FullName }
    }

    $groups = [ordered]@{}
    foreach ($no in ($files.Keys | Sort-Object)) {
        $e = $files[$no]
        $row = $rows[$no]
        if (-not $row -and $e.Name -eq 'warmup' -and -not $IncludeWarmup) { continue }
        $phase = if ($row) { $row.Phase } else { 'warmup' }
        $round = if ($row) { $row.Round } else { '0' }
        $prof = if ($row) { $row.Profile } else { $e.Name }
        $base = '{0:D3}_{1}_{2}_R{3}' -f $no, $phase, $prof, $round
        $out = Join-Path $dest "$base.json"

        $ft = Read-Frametimes $e.File
        if ($ft.Length -lt 100) { Write-Host "  スキップ（フレームが少ない）: $($e.File)" -ForegroundColor Yellow; continue }
        $hash = Get-Sha1Hex ([IO.File]::ReadAllBytes($e.File))
        $extra = $null; $extraNote = ''
        $min = $e.File -replace '\.frametimes\.txt$', '.pm.min.csv'
        if (Test-Path -LiteralPath $min) {
            $pmm = Read-PmMin $min
            if ($pmm -and $pmm.Frametimes.Length -eq $ft.Length) {
                $extra = $pmm.Extra; $extraNote = '+ ' + ((@($pmm.Columns | Where-Object { $_ -in 'CpuActive', 'GpuActive', 'MsUntilDisplayed' }) | ForEach-Object { @{ CpuActive = 'CPUBusy'; GpuActive = 'GPUBusy'; MsUntilDisplayed = 'DisplayLatency' }[$_] }) -join '/')
            }
            elseif ($pmm) { Write-Host "  .pm.min.csv のフレーム数が frametimes と違うので使いません: $min" -ForegroundColor Yellow }
        }
        $run = [pscustomobject]@{ Frametimes = $ft; Hash = $hash; Extra = $extra }
        $key = "$phase|$prof"
        if (-not $groups.Contains($key)) { $groups[$key] = New-Object System.Collections.ArrayList }
        [void]$groups[$key].Add([pscustomobject]@{ Run = $run; Row = $row; Round = $round })

        if ((Test-Path -LiteralPath $out) -and -not $Force) { Write-Host "  あり（スキップ）: $base.json" -ForegroundColor DarkGray; continue }

        $created = (Get-Item -LiteralPath $e.File).LastWriteTime
        if ($row -and $row.Time) { [void][datetime]::TryParse($row.Time, $Inv, [Globalization.DateTimeStyles]::AssumeLocal, [ref]$created) }
        $changes = if ($row) { $row.Changes } else { '' }
        $info = [ordered]@{
            AppVersion = '0.0'; Id = (Get-StableGuid "$stamp|$no"); Processor = $sys.Processor
            GameName = 'Counter-Strike 2'; ProcessName = 'cs2'; CreationDate = $created.ToString('yyyy-MM-ddTHH:mm:sszzz', $Inv)
            Motherboard = $sys.Motherboard; OS = $sys.OS; SystemRam = $sys.SystemRam; GPUDriverVersion = $sys.GPUDriverVersion; GPU = $sys.GPU
            Comment = ('{0} {1} R{2} #{3:D3} {4} {5}' -f $stamp, $phase, $round, $no, $prof, $changes).Trim()
            ApiInfo = $sys.ApiInfo; ResolutionInfo = $sys.ResolutionInfo; PresentationMode = 'Hardware: Independent Flip (AllowTear)'
        }
        Write-CfxSession -OutFile $out -Info $info -Runs @($run) -Hash $hash
        $totalFiles++

        # runs.csv の値と照合（変換ミスがないか）
        $sorted = [double[]]$ft.Clone(); [Array]::Sort($sorted)
        $sum = 0.0; foreach ($x in $ft) { $sum += $x }
        $avg = 1000.0 * $ft.Length / $sum; $p1 = 1000.0 / (Get-Pct $sorted 0.99)
        $chk = ''
        if ($row -and $row.P1) {
            $ok = ([math]::Abs($p1 - [double]::Parse($row.P1, $Inv)) -lt 0.05) -and ([int]$row.Frames -eq $ft.Length)
            $chk = if ($ok) { 'runs.csv と一致' } else { 'runs.csv と不一致' }
        }
        Write-Host ('  {0}.json  {1} frames  Avg {2:N1}  1% {3:N1}  {4} {5}' -f $base, $ft.Length, $avg, $p1, $chk, $extraNote) -ForegroundColor $(if ($chk -eq 'runs.csv と不一致') { 'Yellow' } else { 'Gray' })
    }

    if ($Combine) {
        $cdir = Join-Path $dest 'combined'
        New-Item -ItemType Directory -Path $cdir -Force | Out-Null
        foreach ($key in $groups.Keys) {
            $g = $groups[$key]
            $phase, $prof = $key -split '\|', 2
            $base = '{0}_{1}_x{2}' -f $phase, $prof, $g.Count
            $out = Join-Path $cdir "$base.json"
            if ((Test-Path -LiteralPath $out) -and -not $Force) { Write-Host "  あり（スキップ）: combined\$base.json" -ForegroundColor DarkGray; continue }
            $runsArr = @($g | ForEach-Object { $_.Run })
            $hash = Get-Sha1Hex ([Text.Encoding]::ASCII.GetBytes((($runsArr | ForEach-Object { $_.Hash }) -join '')))
            $r0 = $g[0].Row
            $created = Get-Date
            if ($r0 -and $r0.Time) { [void][datetime]::TryParse($r0.Time, $Inv, [Globalization.DateTimeStyles]::AssumeLocal, [ref]$created) }
            $info = [ordered]@{
                AppVersion = '0.0'; Id = (Get-StableGuid "$stamp|$key|combined"); Processor = $sys.Processor
                GameName = 'Counter-Strike 2'; ProcessName = 'cs2'; CreationDate = $created.ToString('yyyy-MM-ddTHH:mm:sszzz', $Inv)
                Motherboard = $sys.Motherboard; OS = $sys.OS; SystemRam = $sys.SystemRam; GPUDriverVersion = $sys.GPUDriverVersion; GPU = $sys.GPU
                Comment = ('{0} {1} {2} 全{3}周 {4}' -f $stamp, $phase, $prof, $g.Count, $(if ($r0) { $r0.Changes } else { '' })).Trim()
                ApiInfo = $sys.ApiInfo; ResolutionInfo = $sys.ResolutionInfo; PresentationMode = 'Hardware: Independent Flip (AllowTear)'
            }
            Write-CfxSession -OutFile $out -Info $info -Runs $runsArr -Hash $hash
            $totalFiles++
            Write-Host "  combined\$base.json（$($g.Count)周）" -ForegroundColor Gray
        }
    }
}

Write-Host ''
Write-Host "完了: $totalFiles ファイルを書き出しました" -ForegroundColor Green
if ($OutDir) { Write-Host "CapFrameX の「Captures」フォルダツリーの cs2-bench から開けます: $OutDir" -ForegroundColor Green }
