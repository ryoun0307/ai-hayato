# AI の予想を発走前に記録して、システム予想・1番人気と比べる。
#   powershell -File ai_predict.ps1 -Mode data -R 11            … 今日の各場の11Rの出馬表（最新）とシステム予想を表示
#   powershell -File ai_predict.ps1 -Mode save -Race 20261205_中山_11 -Honmei 5 -Aite 3,7,1 [-Ana 9] -Confidence B -Summary "根拠" [-Changed "変えた理由"] [-Model "opus"]
#   powershell -File ai_predict.ps1 -Mode report                … weekend\AI_累計.md を作り直す
# 発走後の保存と、保存し直しはできない。Claude API は使わない。JRA には1回読むごとに 1 秒待つ。
param([ValidateSet("data", "save", "report")][string]$Mode = "data",
      [string]$Date = (Get-Date -Format "yyyyMMdd"), [string]$R = "11",
      [string]$Race, [int]$Honmei, [string]$Aite, [string]$Ana, [ValidateSet("A", "B", "C")][string]$Confidence = "B",
      [string]$Summary, [string]$Changed, [string]$Model)
$ErrorActionPreference = "Stop"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$sjis = [Text.Encoding]::GetEncoding(932)
$utf8 = New-Object Text.UTF8Encoding($false)
[Console]::OutputEncoding = $utf8
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$wk = Join-Path $root "weekend"
$aiDir = Join-Path $wk "ai"; $cardDir = Join-Path $aiDir "card"
New-Item -ItemType Directory -Force $cardDir | Out-Null
$VENUES = @{ "01"="札幌"; "02"="函館"; "03"="福島"; "04"="新潟"; "05"="東京"; "06"="中山"; "07"="中京"; "08"="京都"; "09"="阪神"; "10"="小倉" }

function Strip([string]$s) {
  $s = [regex]::Replace($s, '<img[^>]*alt="([^"]*)"[^>]*>', ' $1 ')
  $s = [regex]::Replace($s, '<[^>]+>', ' ')
  $s = [Net.WebUtility]::HtmlDecode($s)
  return ([regex]::Replace($s, '\s+', ' ')).Trim()
}
function Pick([string]$s, [string]$re) { $m = [regex]::Match($s, $re, 'Singleline'); if ($m.Success) { return (Strip $m.Groups[1].Value) } else { return "" } }
function Get-Jra([string]$Cname) {
  Start-Sleep -Milliseconds 1000
  for ($try = 1; $try -le 3; $try++) {
    try {
      $r = Invoke-WebRequest -Uri "https://www.jra.go.jp/JRADB/accessD.html" -Method Post -Body @{ cname = $Cname } -UseBasicParsing
      return $sjis.GetString($r.RawContentStream.ToArray())
    } catch { if ($try -eq 3) { throw }; Start-Sleep -Seconds (3 * $try) }
  }
}
function Read-Json([string]$Path) { return ([IO.File]::ReadAllText($Path, $utf8) | ConvertFrom-Json) }
function Nums([string]$s) { return @($s -split '[,、\s]+' | Where-Object { $_ } | ForEach-Object { [int]$_ }) }

# ================= 材料を表示 =================
if ($Mode -eq "data") {
  $list = Get-Jra "pw01dli00/F3"
  $meet = @{}
  foreach ($m in [regex]::Matches($list, '(pw01drl\d\d(\d\d)\d{4}\d{4}(\d{8})/[0-9A-F]{2})')) {
    if ($m.Groups[3].Value -eq $Date) { $meet[$VENUES[$m.Groups[2].Value]] = $m.Groups[1].Value }
  }
  if (-not $meet.Count) { Write-Output "NO_RACE: $Date は開催がありません"; exit 0 }
  $targets = Nums $R
  foreach ($venue in $meet.Keys) {
    $day = Get-Jra $meet[$venue]
    $rcs = @([regex]::Matches($day, 'pw01dde\d\d\d\d\d{4}\d{4}\d\d\d{8}/[0-9A-F]{2}') | ForEach-Object { $_.Value } | Select-Object -Unique)
    foreach ($rc in $rcs) {
      $rno = [int][regex]::Match($rc, '^pw01dde\d\d\d\d\d{4}\d{4}(\d\d)\d{8}').Groups[1].Value
      if ($targets -notcontains $rno) { continue }
      $name = "{0}_{1}_{2:00}" -f $Date, $venue, $rno
      if (Test-Path (Join-Path $aiDir ($name + ".json"))) { Write-Output "SKIP: $name は予想を記録済み"; continue }
      $html = Get-Jra $rc
      $tm = [regex]::Match($html, '発走時刻：\s*<strong>\s*(\d+)時(\d+)分')
      if (-not $tm.Success) { Write-Output "SKIP: $name 発走時刻が読めません"; continue }
      $start = [datetime]::ParseExact($Date + $tm.Groups[1].Value.PadLeft(2, '0') + $tm.Groups[2].Value.PadLeft(2, '0'), "yyyyMMddHHmm", $null)
      if (($start - (Get-Date)).TotalMinutes -lt 3) { Write-Output "SKIP: $name は発走まで3分未満か、発走済み"; continue }
      $cat = Pick $html '<div class="cell category">(.*?)</div>'
      if ($cat -like "障害*") { Write-Output "SKIP: $name は障害レース"; continue }
      $si = $html.IndexOf('<div id="syutsuba">'); $tb = $html.Substring($html.IndexOf("<tbody", $si)); $tb = $tb.Substring(0, $tb.IndexOf("</tbody>"))
      $hs = @()
      foreach ($tr in ($tb -split '<tr[\s>]' | Select-Object -Skip 1)) {
        $hname = Pick $tr '<div class="name">(.*?)</div>'; if (-not $hname) { continue }
        if (Pick $tr '<div class="(?:cancel|scratch)[^"]*">(.*?)</div>') { continue }
        $nm = [regex]::Match((Pick $tr '<td class="num">(.*?)</td>'), '^\s*(\d+)'); if (-not $nm.Success) { continue }
        $odds = Pick $tr '<div class="odds_line">(.*?)</div>'
        $pop = $null; $pm = [regex]::Match($odds, '(\d+)\s*番人気'); if ($pm.Success) { $pop = [int]$pm.Groups[1].Value }
        $bw = Pick $tr '<div class="cell weight">(.*?)</div>'
        $text = (Strip $tr) -replace '^(class="[^"]*"\s*)?>?\s*', '' -replace '勝負服：.*?勝負服の画像', ''
        $hs += [pscustomobject]@{ num = [int]$nm.Groups[1].Value; name = $hname; pop = $pop; weight = $bw; text = $text }
      }
      if (-not $hs.Count) { Write-Output "SKIP: $name 出馬表が読めません"; continue }
      $weighed = @($hs | Where-Object { $_.weight -match '\d{3}' }).Count -ge [math]::Ceiling($hs.Count / 2.0)
      $stage = if ($weighed) { "最終" } else { "仮" }
      $pops = @($hs | Where-Object { $null -ne $_.pop } | Sort-Object pop | Select-Object -First 4 | ForEach-Object { $_.num })
      $card = [ordered]@{ race = $name; name = (Pick $html '<span class="race_name">(.*?)</span>'); class = (Pick $html '<div class="cell class">(.*?)</div>'); start = $start.ToString("yyyy-MM-dd HH:mm"); stage = $stage; pop_order = $pops; nums = @($hs | ForEach-Object { $_.num }); fetched = (Get-Date -Format "yyyy-MM-dd HH:mm:ss") }
      [IO.File]::WriteAllText((Join-Path $cardDir ($name + ".json")), ($card | ConvertTo-Json -Depth 4), $utf8)
      Write-Output ""
      Write-Output ("=================== {0} {1}（{2}）{3} {4}発走 {5}頭 馬体重:{6}" -f $name, $card.name, $card.class, (Pick $html '<div class="cell course">(.*?)</div>\s*</div>'), $start.ToString("H:mm"), $hs.Count, $(if ($weighed) { "発表済み" } else { "未発表" }))
      $pf = Join-Path $wk ("pred\" + $name + ".json")
      if (Test-Path $pf) {
        $p = Read-Json $pf
        Write-Output ("【システム予想（{0} 時点）】判定:{1} 本命 {2}番{3}（{4}番人気・勝つ見込み約{5}%） 根拠:{6}" -f $p.fetched, $p.kind, $p.honmei.num, $p.honmei.name, $p.honmei.pop, $p.honmei.win_pct, $p.honmei.comment)
        Write-Output ("  相手: " + (@($p.aite | ForEach-Object { "{0}番{1}({2}人気)" -f $_.num, $_.name, $_.pop }) -join "、") + "  穴候補: " + (@($p.ana | ForEach-Object { "{0}番{1}({2}人気)" -f $_.num, $_.name, $_.pop }) -join "、"))
      } else { Write-Output "【システム予想】なし" }
      foreach ($h in $hs) { Write-Output ("--- {0}番 {1}" -f $h.num, $h.text) }
    }
  }
  exit 0
}

# ================= 予想を保存 =================
if ($Mode -eq "save") {
  $cf = Join-Path $cardDir ($Race + ".json")
  if (-not (Test-Path $cf)) { throw "$Race の出馬表を先に -Mode data で読んでください" }
  $out = Join-Path $aiDir ($Race + ".json")
  if (Test-Path $out) { throw "$Race は記録済みです（あとから変えない）" }
  $card = Read-Json $cf
  $now = Get-Date
  $start = [datetime]::ParseExact($card.start, "yyyy-MM-dd HH:mm", $null)
  if ($now -ge $start) { throw "$Race は発走済みなので記録できません" }
  $ai = Nums $Aite; $an = Nums $Ana
  foreach ($n in @($Honmei) + $ai + $an) { if (@($card.nums) -notcontains $n) { throw "$n 番は出走していません" } }
  if ($ai -contains $Honmei) { throw "相手に本命が入っています" }
  if ($ai.Count -lt 2 -or $ai.Count -gt 4) { throw "相手は2〜4頭にしてください" }
  $sys = $null; $pf = Join-Path $wk ("pred\" + $Race + ".json")
  if (Test-Path $pf) { $p = Read-Json $pf; $sys = [ordered]@{ honmei = [int]$p.honmei.num; aite = @($p.aite | ForEach-Object { [int]$_.num }) } }
  $o = [ordered]@{ race = $Race; name = $card.name; start = $card.start; saved = $now.ToString("yyyy-MM-dd HH:mm:ss"); stage = $card.stage; model = $Model
    ai = [ordered]@{ honmei = $Honmei; aite = $ai; ana = $an; confidence = $Confidence; summary = $Summary; changed = $Changed }
    system = $sys; pop_order = @($card.pop_order) }
  [IO.File]::WriteAllText($out, ($o | ConvertTo-Json -Depth 5), $utf8)
  Write-Output ("保存しました：{0} 本命{1}番（{2}・発走{3}分前）" -f $Race, $Honmei, $card.stage, [int]($start - $now).TotalMinutes)
  exit 0
}

# ================= 比較の表 =================
# ハヤトの記録（Cloudflare の /keiba-view）を読む。読めた分は weekend\ai\hayato に控える（180日で消えるため）。
$hayDir = Join-Path $aiDir "hayato"; New-Item -ItemType Directory -Force $hayDir | Out-Null
$hayNote = ""
try {
  $um = [regex]::Match([IO.File]::ReadAllText((Join-Path $wk "sync.txt"), $utf8), 'https?://[A-Za-z0-9\-]+\.[A-Za-z0-9.\-]+(?::\d+)?')
  if (-not $um.Success) { throw "weekend\sync.txt に中継の URL がありません" }
  $uri = $um.Value + "/keiba-view"
  function Get-View($body) {
    $r = Invoke-WebRequest -Uri $uri -Method Post -UseBasicParsing -TimeoutSec 30 -ContentType "application/json" -Headers @{ Origin = "https://ryoun0307.github.io" } -Body ($body | ConvertTo-Json -Compress)
    return $utf8.GetString($r.RawContentStream.ToArray())
  }
  foreach ($d in @((Get-View @{ action = "dates" } | ConvertFrom-Json).dates)) {
    if ("$d" -notmatch '^\d{8}$') { continue }
    [IO.File]::WriteAllText((Join-Path $hayDir "$d.json"), (Get-View @{ action = "get"; date = "$d" }), $utf8)
  }
} catch { $hayNote = "（今回はハヤトの記録を読めなかったので、前に控えた分で作っています：$($_.Exception.Message)）" }

function Horse-Num([string]$s) { $m = [regex]::Match($s.Normalize([Text.NormalizationForm]::FormKC), '\d+'); if ($m.Success) { return [int]$m.Value } else { return $null } }
function Get-Answer([string]$race) {
  $af = Join-Path $root ("data\weekend\a\" + $race + ".json")
  if (-not (Test-Path $af)) { return $null }
  $a = Read-Json $af
  if (-not @($a.results | Where-Object { "$($_.finish)" -eq "1" }).Count) { return $null }
  return $a
}
function Get-Score($a, [int]$h, $aite) {
  $fv = 99; foreach ($x in $a.results) { if ("$($x.number)" -eq "$h" -and "$($x.finish)" -match '^\d+$') { $fv = [int]$x.finish } }
  $tan = 0; foreach ($l in @($a.payouts.tansho)) { if ("$($l.combo)" -eq "$h") { $tan += [int]$l.yen } }
  $fuk = 0; foreach ($l in @($a.payouts.fukusho)) { if ("$($l.combo)" -eq "$h") { $fuk += [int]$l.yen } }
  $um = 0; $three = @($aite | Where-Object { $_ } | Select-Object -First 3)
  foreach ($x in $three) {
    $c = (@($h, [int]$x) | Sort-Object) -join "-"
    foreach ($l in @($a.payouts.umaren)) { if (((@("$($l.combo)" -split '-' | ForEach-Object { [int]$_ } | Sort-Object)) -join "-") -eq $c) { $um += [int]$l.yen } }
  }
  return @{ h = $h; fin = $fv; tan = $tan; fuk = $fuk; um = $um; bets = $three.Count }
}
function Fin-Text($s) { if ($s.fin -eq 99) { return "着外" } else { return "{0}着" -f $s.fin } }

# 自動で記録した AI の予想
$rows = @(); $waiting = 0
foreach ($f in Get-ChildItem $aiDir -Filter *.json | Sort-Object Name) {
  $o = Read-Json $f.FullName
  if (-not $o.system) { continue }
  $a = Get-Answer $o.race
  if (-not $a) { $waiting++; continue }
  $pop = @($o.pop_order)
  $rows += [pscustomobject]@{ race = $o.race; name = $o.name; stage = $o.stage; why = "$($o.ai.changed)"
    sys = (Get-Score $a ([int]$o.system.honmei) $o.system.aite)
    pick = (Get-Score $a ([int]$o.ai.honmei) $o.ai.aite)
    pop = (Get-Score $a ([int]$pop[0]) ($pop | Select-Object -Skip 1)) }
}

# ハヤトの予想（発走前に保存されたものだけ。最終があれば最終、なければ仮）
$hrows = @(); $hwaiting = 0; $late = 0
foreach ($f in Get-ChildItem $hayDir -Filter *.json | Sort-Object Name) {
  $day = Read-Json $f.FullName
  if (-not $day.races) { continue }
  foreach ($prop in $day.races.PSObject.Properties) {
    $venue, $rno = $prop.Name -split '_'
    $race = "{0}_{1}_{2:00}" -f $f.BaseName, $venue, [int]$rno
    $pf = Join-Path $wk ("pred\" + $race + ".json")
    if (-not (Test-Path $pf)) { continue }
    $p = Read-Json $pf
    if (-not $p.start) { continue }
    $start = [datetime]::ParseExact($f.BaseName + " " + $p.start, "yyyyMMdd H:mm", [Globalization.CultureInfo]::InvariantCulture)
    $v = $null
    foreach ($c in @($prop.Value.final, $prop.Value.provisional)) { if (-not $v -and $c -and ([datetime]::Parse($c.at)) -lt $start) { $v = $c } }
    if (-not $v) { $late++; continue }
    $hn = Horse-Num $v.honmei; if ($null -eq $hn) { continue }
    $a = Get-Answer $race
    if (-not $a) { $hwaiting++; continue }
    $pop = @($p.pop_order)
    $hrows += [pscustomobject]@{ race = $race; name = $p.name; stage = $v.stage; why = $(if ($v.reason) { "$($v.reason)" } else { "$($v.summary)" })
      sys = (Get-Score $a ([int]$p.honmei.num) @($p.aite | ForEach-Object { $_.num }))
      pick = (Get-Score $a $hn @($v.aite | ForEach-Object { Horse-Num $_ }))
      pop = (Get-Score $a ([int]$pop[0]) ($pop | Select-Object -Skip 1)) }
  }
}

$md = New-Object Text.StringBuilder
function Add-Line([string]$s) { [void]$md.AppendLine($s) }
function Add-Table($set, [string]$label) {
  Add-Line "| 方法 | 本命が1着 | 本命が3着以内 | 馬連流し的中 | 単勝の回収率 | 複勝の回収率 | 馬連流しの回収率 |"
  Add-Line "|---|---|---|---|---|---|---|"
  $n = @($set).Count
  foreach ($k in @("sys", "pick", "pop")) {
    $name = @{ sys = "システムだけ"; pick = $label; pop = "1番人気" }[$k]
    $v = @($set | ForEach-Object { $_.$k })
    $w1 = @($v | Where-Object { $_.fin -eq 1 }).Count; $w3 = @($v | Where-Object { $_.fin -le 3 }).Count; $u = @($v | Where-Object { $_.um -gt 0 }).Count
    $tan = 0; $fuk = 0; $um = 0; $bets = 0; foreach ($x in $v) { $tan += $x.tan; $fuk += $x.fuk; $um += $x.um; $bets += $x.bets }
    Add-Line ("| {0} | {1}/{7} | {2}/{7} | {3}/{7} | {4:0}% | {5:0}% | {6:0}% |" -f $name, $w1, $w3, $u, ($tan / $n), ($fuk / $n), ($um / [math]::Max(1, $bets)), $n)
  }
}
function Add-Section([string]$title, [string]$label, $set, [int]$wait) {
  $set = @($set)
  Add-Line ""; Add-Line "# $title"
  Add-Line ""; Add-Line ("答え合わせ済み {0}レース／結果待ち {1}レース" -f $set.Count, $wait)
  if (-not $set.Count) { return }
  Add-Line ""; Add-Line "## 全体"; Add-Table $set $label
  $chg = @($set | Where-Object { $_.pick.h -ne $_.sys.h })
  Add-Line ""; Add-Line ("## 本命をシステムから変えたレースだけ（{0}レース）" -f $chg.Count)
  if ($chg.Count) { Add-Table $chg $label } else { Add-Line "まだありません。" }
  Add-Line ""; Add-Line "## レースごと"
  Add-Line "| レース | 段階 | システムの本命（着順） | $label の本命（着順） | 理由 |"
  Add-Line "|---|---|---|---|---|"
  foreach ($r in $set) {
    $why = $r.why -replace '[\r\n|]', ' '; if ($why.Length -gt 80) { $why = $why.Substring(0, 80) + "…" }
    Add-Line ("| {0} {1} | {2} | {3}番（{4}） | {5}番（{6}） | {7} |" -f $r.race, $r.name, $r.stage, $r.sys.h, (Fin-Text $r.sys), $r.pick.h, (Fin-Text $r.pick), $why)
  }
}
Add-Line "予想の比較（発走前に保存したものだけ）。馬連流しは本命から相手（最大3頭）へ。レース数が少ないうちは、偶然で大きく上下します。"
Add-Line "ハヤト＝ハヤトに聞いて保存された予想（本番そのもの。1番人気は朝の時点）。AI自動＝PCの予約で記録した予想（1番人気はAIが予想した時点）。2つはレースが違うので、表どうしの数字は比べません。"
if ($hayNote) { Add-Line $hayNote }
if ($late) { Add-Line ("ハヤトの記録のうち、発走後に保存された {0}レースは数えていません。" -f $late) }
Add-Section "ハヤト" "ハヤト" $hrows $hwaiting
Add-Section "AI自動" "AI自動" $rows $waiting
[IO.File]::WriteAllText((Join-Path $wk "AI_累計.md"), $md.ToString(), (New-Object Text.UTF8Encoding($true)))
Write-Output ("weekend\AI_累計.md を作りました（ハヤト：済み{0}・待ち{1}／AI自動：済み{2}・待ち{3}）{4}" -f $hrows.Count, $hwaiting, $rows.Count, $waiting, $hayNote)
