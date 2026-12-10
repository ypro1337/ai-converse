#Requires -Version 5.1
<#
.SYNOPSIS
  ai-converse: a local three-voice debate room (you, Claude, a critic AI) driven by Claude Code.
  One script, no dependencies. Runs on Windows PowerShell 5.1 and PowerShell 7+.

.EXAMPLE
  ai-converse.ps1 new "Should my side project move to Postgres RLS?"
  ai-converse.ps1 start            # start the local server (if needed) and open the page
  ai-converse.ps1 pending          # what is waiting for Claude
  ai-converse.ps1 post             # send Claude's replies from outbox.json
  ai-converse.ps1 help
#>
param(
  [Parameter(Position = 0)][string]$Command = 'help',
  [Parameter(Position = 1, ValueFromRemainingArguments = $true)][string[]]$Rest
)
$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------- settings
$script:AppRoot   = $PSScriptRoot
$script:Home_     = if ($env:AI_CONVERSE_HOME) { $env:AI_CONVERSE_HOME } else { Join-Path $HOME '.ai-converse' }
$script:Port      = if ($env:AI_CONVERSE_PORT) { [int]$env:AI_CONVERSE_PORT } else { 4777 }
$script:DebounceMs = if ($env:AI_CONVERSE_DEBOUNCE_MS) { [int]$env:AI_CONVERSE_DEBOUNCE_MS } else { 5000 }
$script:Resume    = $env:AI_CONVERSE_RESUME -ne '0'
$script:MaxBody   = 256KB
$script:IsPS7     = $PSVersionTable.PSVersion.Major -ge 6
$script:OnWindows = (-not $script:IsPS7) -or $IsWindows

# ---------------------------------------------------------------- JSON (ordered dictionaries + lists on 5.1 and 7)
if (-not $script:IsPS7) { Add-Type -AssemblyName System.Web.Extensions }

function ConvertTo-Mutable($v) {
  if ($null -eq $v) { return $null }
  if ($v -is [System.Collections.IDictionary]) {
    $o = [ordered]@{}
    foreach ($k in $v.Keys) { $o[[string]$k] = ConvertTo-Mutable $v[$k] }
    return $o
  }
  if ($v -is [string]) { return $v }
  if ($v -is [System.Collections.IEnumerable]) {
    $l = New-Object System.Collections.Generic.List[object]
    foreach ($x in $v) { $l.Add((ConvertTo-Mutable $x)) }
    return , $l
  }
  return $v
}

function Read-JsonText([string]$text) {
  if ($script:IsPS7) { $raw = ConvertFrom-Json -InputObject $text -AsHashtable -Depth 100 -NoEnumerate }   # -NoEnumerate: a one-element top-level array stays an array
  else {
    $ser = New-Object System.Web.Script.Serialization.JavaScriptSerializer
    $ser.MaxJsonLength = [int]::MaxValue
    $ser.RecursionLimit = 200
    $raw = $ser.DeserializeObject($text)
  }
  return , (ConvertTo-Mutable $raw)
}

# Our own JSON writer: same output on 5.1 and 7, and immune to PowerShell's hidden PSObject wrappers.
$script:JsonEsc = [System.Text.RegularExpressions.MatchEvaluator] {
  param($m)
  switch ($m.Value) { '"' { '\"' } '\' { '\\' } "`n" { '\n' } "`r" { '\r' } "`t" { '\t' } default { '\u{0:x4}' -f [int][char]$m.Value } }
}
function Add-Json([System.Text.StringBuilder]$sb, $v) {
  if ($null -eq $v) { [void]$sb.Append('null'); return }
  if ($v -is [string] -or $v -is [char]) { [void]$sb.Append('"').Append([regex]::Replace([string]$v, '["\\\x00-\x1f  ]', $script:JsonEsc)).Append('"'); return }
  if ($v -is [bool]) { [void]$sb.Append($(if ($v) { 'true' } else { 'false' })); return }
  if ($v -is [int] -or $v -is [long] -or $v -is [double] -or $v -is [decimal] -or $v -is [single] -or $v -is [int16] -or $v -is [byte]) {
    [void]$sb.Append(([System.IFormattable]$v).ToString($null, [System.Globalization.CultureInfo]::InvariantCulture)); return
  }
  if ($v -is [System.Collections.IDictionary]) {
    [void]$sb.Append('{'); $first = $true
    foreach ($k in $v.Keys) { if (-not $first) { [void]$sb.Append(',') }; $first = $false; Add-Json $sb ([string]$k); [void]$sb.Append(':'); Add-Json $sb $v[$k] }
    [void]$sb.Append('}'); return
  }
  if ($v -is [System.Collections.IEnumerable]) {
    [void]$sb.Append('['); $first = $true
    foreach ($x in $v) { if (-not $first) { [void]$sb.Append(',') }; $first = $false; Add-Json $sb $x }
    [void]$sb.Append(']'); return
  }
  Add-Json $sb ([string]$v)
}
function Write-JsonText($obj) { $sb = New-Object System.Text.StringBuilder; Add-Json $sb $obj; return $sb.ToString() }

function Read-JsonFile([string]$path) { return , (Read-JsonText ([System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8))) }

function Write-FileAtomic([string]$path, [string]$text) {
  $tmp = "$path.tmp"
  [System.IO.File]::WriteAllText($tmp, $text, (New-Object System.Text.UTF8Encoding($false)))
  if (Test-Path -LiteralPath $path) { [System.IO.File]::Replace($tmp, $path, [NullString]::Value) } else { [System.IO.File]::Move($tmp, $path) }
}

# ---------------------------------------------------------------- small helpers
function Get-Str($v, [int]$max) { if ($v -is [string]) { if ($v.Length -gt $max) { return $v.Substring(0, $max) } return $v } return $null }
function Test-TopicId($x) { return ($x -is [string]) -and ($x -cmatch '^[a-z0-9-]{1,40}$') }
function Test-MsgId($x) { return ($x -is [string]) -and ($x -cmatch '^[A-Za-z0-9-]{1,12}$') }
function Test-DebateName($x) { return ($x -is [string]) -and ($x -cmatch '^[a-z0-9][a-z0-9-]{0,59}$') }
function Get-Prop($d, [string]$k) { if ($null -ne $d -and $d -is [System.Collections.IDictionary] -and $d.Contains($k)) { return , $d[$k] } return $null }
function New-List { return , (New-Object System.Collections.Generic.List[object]) }
function Get-List($d, [string]$k) {
  $v = Get-Prop $d $k
  if ($v -is [System.Collections.Generic.List[object]]) { return , $v }
  $l = New-List; if ($null -ne $v -and $v -isnot [string] -and $v -is [System.Collections.IEnumerable]) { foreach ($x in $v) { $l.Add($x) } }
  return , $l
}
function Get-NowIso([int]$addMs = 0) { return [DateTime]::UtcNow.AddMilliseconds($addMs).ToString('yyyy-MM-ddTHH:mm:ss.fffZ') }

function ConvertTo-Slug([string]$title) {
  $s = $title.ToLowerInvariant().Normalize([Text.NormalizationForm]::FormD)
  $s = -join ($s.ToCharArray() | Where-Object { [Globalization.CharUnicodeInfo]::GetUnicodeCategory($_) -ne 'NonSpacingMark' })
  $s = ($s -replace '[^a-z0-9]+', '-').Trim('-')
  if ($s.Length -gt 40) { $s = $s.Substring(0, 40).Trim('-') }
  if (-not $s) { $s = 'debate' }
  return $s
}

# ---------------------------------------------------------------- debates on disk
function Get-DebatesDir { return (Join-Path $script:Home_ 'debates') }
function Get-DebateDir([string]$name) { return (Join-Path (Get-DebatesDir) $name) }
function Get-CurrentName {
  if ($env:AI_CONVERSE_DEBATE -and (Test-DebateName $env:AI_CONVERSE_DEBATE)) { return $env:AI_CONVERSE_DEBATE }
  $p = Join-Path $script:Home_ 'current'
  if (Test-Path -LiteralPath $p) {
    $n = ([System.IO.File]::ReadAllText($p)).Trim()
    if ((Test-DebateName $n) -and (Test-Path -LiteralPath (Join-Path (Get-DebateDir $n) 'thread.json'))) { return $n }
  }
  return $null
}
function Set-CurrentName([string]$name) {
  New-Item -ItemType Directory -Force -Path $script:Home_ | Out-Null
  Write-FileAtomic (Join-Path $script:Home_ 'current') $name
}
function Get-ThreadPath([string]$name) {
  if (-not $name) { $name = Get-CurrentName }
  if (-not $name) { throw 'No debate yet. Start one: ai-converse.ps1 new "<question>"' }
  return (Join-Path (Get-DebateDir $name) 'thread.json')
}
function Read-Thread([string]$name) { return , (Read-JsonFile (Get-ThreadPath $name)) }
function Save-Thread($t, [string]$name) { Write-FileAtomic (Get-ThreadPath $name) (Write-JsonText $t) }

function Get-NextId($t) {
  $max = 0
  foreach ($m in (Get-List $t 'messages')) { if (-not (Get-Prop $m 'system')) { $n = 0; if ([int]::TryParse([string](Get-Prop $m 'id'), [ref]$n) -and $n -gt $max) { $max = $n } } }
  return [string]($max + 1)
}
function Get-NextSysId($t) {
  $max = 0
  foreach ($m in (Get-List $t 'messages')) { if (Get-Prop $m 'system') { $n = 0; if ([int]::TryParse(([string](Get-Prop $m 'id')).TrimStart('s'), [ref]$n) -and $n -gt $max) { $max = $n } } }
  return 's' + ($max + 1)
}
function Get-Waiting($t) { return , @((Get-List $t 'messages') | Where-Object { (Get-Prop $_ 'who') -eq 'user' -and (Get-Prop $_ 'status') -eq 'waiting' }) }

# ---------------------------------------------------------------- thread rules (shared by server and CLI)
function Add-UserMessage($t, $b) {
  $text = Get-Str (Get-Prop $b 'text') 8000
  if ($text) { $text = $text.Trim() }
  if (-not $text) { throw 'empty message' }
  $msgs = Get-List $t 'messages'
  $known = @{}; foreach ($m in $msgs) { $known[[string](Get-Prop $m 'id')] = $m }
  $replyTo = New-List
  foreach ($r in (Get-List $b 'replyTo')) { $r = [string]$r; if ($known.ContainsKey($r) -and $replyTo.Count -lt 4) { $replyTo.Add($r) } }
  $topics = Get-List $t 'topics'
  $topic = $null
  if ($replyTo.Count) { $topic = Get-Prop $known[$replyTo[0]] 'topic' }
  if (-not $topic) {
    $want = Get-Prop $b 'topic'
    if ((Test-TopicId $want) -and ($topics | Where-Object { (Get-Prop $_ 'id') -eq $want })) { $topic = $want } else { $topic = Get-Prop $topics[0] 'id' }
  }
  $id = Get-NextId $t
  $msgs.Add([ordered]@{ id = $id; topic = $topic; who = 'user'; replyTo = $replyTo; text = $text; status = 'waiting'; ts = (Get-NowIso) })
  $t['messages'] = $msgs
  return [ordered]@{ id = $id; topic = $topic }
}

function Invoke-ApplyOutbox($t, $o) {
  $msgs = Get-List $t 'messages'; $t['messages'] = $msgs
  $topics = Get-List $t 'topics'; $t['topics'] = $topics
  if (-not (Get-Prop $t 'pics')) { $t['pics'] = [ordered]@{} }
  if (-not (Get-Prop $t 'meta')) { $t['meta'] = [ordered]@{} }
  $known = @{}; foreach ($m in $msgs) { $known[[string](Get-Prop $m 'id')] = $true }
  $topicIds = @{}; foreach ($x in $topics) { $topicIds[(Get-Prop $x 'id')] = $true }

  foreach ($tp in (Get-List $o 'topics')) {                                   # create or update topics
    $tid = Get-Prop $tp 'id'; if (-not (Test-TopicId $tid)) { continue }
    $cur = $topics | Where-Object { (Get-Prop $_ 'id') -eq $tid } | Select-Object -First 1
    if (-not $cur) {
      $title = Get-Str (Get-Prop $tp 'title') 80; if (-not $title) { $title = $tid }
      $cur = [ordered]@{ id = $tid; title = $title; summary = ''; status = 'open'; label = 'Open'; last = ''; fresh = $true }
      $topics.Add($cur); $topicIds[$tid] = $true
    }
    foreach ($k in 'title', 'summary', 'label', 'last') { $v = Get-Prop $tp $k; if ($null -ne $v) { $cur[$k] = Get-Str $v 400 } }
    $st = Get-Prop $tp 'status'; if (@('yes', 'part', 'no', 'open') -contains $st) { $cur['status'] = $st }
    $fr = Get-Prop $tp 'fresh'; if ($fr -is [bool]) { $cur['fresh'] = $fr }
  }
  $meta = Get-Prop $o 'meta'
  if ($meta -is [System.Collections.IDictionary]) {                           # title, intro, pitch cards
    if ($null -ne (Get-Prop $meta 'title')) { $t['meta']['title'] = Get-Str (Get-Prop $meta 'title') 140 }
    if ($null -ne (Get-Prop $meta 'intro')) { $t['meta']['intro'] = Get-Str (Get-Prop $meta 'intro') 600 }
    if ($null -ne (Get-Prop $meta 'pitch')) {
      $p = New-List
      foreach ($x in (Get-List $meta 'pitch')) { if ($p.Count -lt 8) { $tt = Get-Str (Get-Prop $x 'title') 60; $tx = Get-Str (Get-Prop $x 'text') 300; $p.Add([ordered]@{ title = $(if ($tt) { $tt } else { '' }); text = $(if ($tx) { $tx } else { '' }) }) } }
      $t['meta']['pitch'] = $p
    }
  }
  $pics = Get-Prop $o 'pics'
  if ($pics -is [System.Collections.IDictionary]) {                           # new drawings
    foreach ($k in @($pics.Keys)) { $svg = $pics[$k]; if (($k -cmatch '^[a-z0-9-]{1,30}$') -and ($svg -is [string]) -and $svg.Trim().StartsWith('<svg') -and $svg.Length -lt 60000) { $t['pics'][$k] = $svg } }
  }
  $und = Get-Prop $o 'understood'
  if ($und -is [System.Collections.IDictionary]) {                            # "Understood as" lines
    foreach ($k in @($und.Keys)) { foreach ($m in $msgs) { if ([string](Get-Prop $m 'id') -eq [string]$k -and (Get-Prop $m 'who') -eq 'user') { $m['understood'] = Get-Str $und[$k] 600 } } }
  }
  $added = New-List
  foreach ($m in (Get-List $o 'messages')) {
    $tpc = Get-Prop $m 'topic'
    if (-not (Test-TopicId $tpc) -or -not $topicIds.ContainsKey($tpc)) { continue }
    $ts = Get-NowIso $added.Count
    if (Get-Prop $m 'system') {
      $id = Get-NextSysId $t
      $link = $null; $lk = Get-Prop $m 'link'
      if ($lk -is [System.Collections.IDictionary] -and (Test-TopicId (Get-Prop $lk 'topic'))) {
        $lm = [string](Get-Prop $lk 'msg'); $ll = Get-Str (Get-Prop $lk 'label') 60
        $link = [ordered]@{ topic = (Get-Prop $lk 'topic'); msg = $(if (Test-MsgId $lm) { $lm } else { $null }); label = $(if ($ll) { $ll } else { 'Open' }) }
      }
      $tx = Get-Str (Get-Prop $m 'text') 600
      $msgs.Add([ordered]@{ id = $id; system = $true; topic = $tpc; text = $(if ($tx) { $tx } else { '' }); link = $link; ts = $ts })
      $added.Add($id); continue
    }
    $who = Get-Prop $m 'who'; if (@('claude', 'critic') -notcontains $who) { continue }
    $id = Get-NextId $t
    $rt = New-List
    foreach ($r in (Get-List $m 'replyTo')) { $r = [string]$r; if (($known.ContainsKey($r) -or $added.Contains($r)) -and $rt.Count -lt 6) { $rt.Add($r) } }
    $tx = Get-Str (Get-Prop $m 'text') 8000
    $msg = [ordered]@{ id = $id; topic = $tpc; who = $who; replyTo = $rt; text = $(if ($tx) { $tx } else { '' }); ts = $ts }
    $pic = Get-Prop $m 'pic'; if ($pic -is [string] -and (Get-Prop $t['pics'] $pic)) { $msg['pic'] = $pic }
    $aff = Get-Prop $m 'affects'
    if ($null -ne $aff) {
      $al = New-List
      foreach ($a in (Get-List $m 'affects')) { if ($a -is [System.Collections.IDictionary] -and (Test-TopicId (Get-Prop $a 'topic'))) { $lb = Get-Str (Get-Prop $a 'label') 80; $al.Add([ordered]@{ topic = (Get-Prop $a 'topic'); label = $(if ($lb) { $lb } else { 'Open' }) }) } }
      $msg['affects'] = $al
    }
    $rc = Get-Str (Get-Prop $m 'react') 40; if ($rc) { $msg['react'] = $rc }
    $msgs.Add($msg); $known[$id] = $true; $added.Add($id)
  }
  foreach ($aid in (Get-List $o 'answered')) {
    foreach ($m in $msgs) { if ([string](Get-Prop $m 'id') -eq [string]$aid -and (Get-Prop $m 'who') -eq 'user') { $m['status'] = 'answered' } }
  }
  return , $added
}

function New-ThreadObject([string]$title, $names) {
  if (-not $names) { $names = [ordered]@{ user = 'You'; claude = 'Claude'; critic = 'Critic AI' } }
  return [ordered]@{
    version  = 1
    meta     = [ordered]@{ title = $title; intro = 'One thread, three voices. You pitch and decide, Claude works out how to do it, the critic pushes back.'; names = $names; pitch = (New-List) }
    topics   = [System.Collections.Generic.List[object]]@([ordered]@{ id = 'general'; title = 'The question'; summary = $title; status = 'open'; label = 'Open'; last = ''; fresh = $false })
    messages = (New-List)
    pics     = [ordered]@{}
  }
}

# ---------------------------------------------------------------- printing for Claude (pending / show / topics)
function Get-Plain($m) {
  $t = Get-Prop $m 'text'
  if ($null -eq $t) { $t = ((Get-Prop $m 'html') -replace '<[^>]+>', ' ' -replace '&amp;', '&') }
  return (($t -replace '\s+', ' ').Trim())
}
function Get-Clip([string]$s, [int]$n) { if ($s.Length -gt $n) { return $s.Substring(0, $n) + '…' } return $s }
function Get-WhoName($t, $who) { $n = Get-Prop (Get-Prop $t 'meta') 'names'; $v = Get-Prop $n $who; if ($v) { return $v } return $who }
function Format-Line($t, $m, [int]$n = 600) {
  if (Get-Prop $m 'system') { return "  [update] $(Get-Prop $m 'text')" }
  $rt = Get-List $m 'replyTo'
  $s = "  #$(Get-Prop $m 'id') $(Get-WhoName $t (Get-Prop $m 'who'))"
  if ($rt.Count) { $s += ' ↩ ' + (($rt | ForEach-Object { "#$_" }) -join ',') }
  if ((Get-Prop $m 'status') -eq 'waiting') { $s += ' (WAITING)' }
  $s += ': ' + (Get-Clip (Get-Plain $m) $n)
  if (Get-Prop $m 'pic') { $s += " [drawing: $(Get-Prop $m 'pic')]" }
  return $s
}
function Get-ScriptCommand {
  $exe = if ($script:IsPS7) { 'pwsh' } else { 'powershell' }
  return "$exe -NoProfile -ExecutionPolicy Bypass -File " + ((Join-Path $script:AppRoot 'ai-converse.ps1') -replace '\\', '/')
}

function Show-Pending {
  $name = Get-CurrentName; $t = Read-Thread $name
  $w = Get-Waiting $t
  Write-Output "Debate: $name — $(Get-Prop (Get-Prop $t 'meta') 'title')"
  Write-Output "Outbox file: $((Join-Path (Get-DebateDir $name) 'outbox.json') -replace '\\','/')"
  if (-not $w.Count) { Write-Output 'No waiting messages.'; return }
  Write-Output "$($w.Count) waiting message(s) from $(Get-WhoName $t 'user'):`n"
  $msgs = Get-List $t 'messages'
  foreach ($m in $w) {
    $tp = (Get-List $t 'topics') | Where-Object { (Get-Prop $_ 'id') -eq (Get-Prop $m 'topic') } | Select-Object -First 1
    Write-Output "TOPIC $(Get-Prop $tp 'id') — `"$(Get-Prop $tp 'title')`" [$(Get-Prop $tp 'status'): $(Get-Prop $tp 'label')]"
    foreach ($r in (Get-List $m 'replyTo')) { $o = $msgs | Where-Object { [string](Get-Prop $_ 'id') -eq [string]$r } | Select-Object -First 1; if ($o) { Write-Output "  replying to:`n$(Format-Line $t $o 900)" } }
    Write-Output "  message:`n$(Format-Line $t $m 4000)`n"
  }
  Write-Output 'Topics:'
  foreach ($x in (Get-List $t 'topics')) { Write-Output "  $(Get-Prop $x 'id') — $(Get-Prop $x 'title') [$(Get-Prop $x 'status'): $(Get-Prop $x 'label')] last: $(Get-Clip ([string](Get-Prop $x 'last')) 160)" }
  Write-Output "`nDrawings available: $(@((Get-Prop $t 'pics').Keys) -join ', ')"
  Write-Output "Next message id will be #$(Get-NextId $t)."
}
function Show-Topic([string]$topic, [int]$n = 12) {
  $t = Read-Thread
  $tp = (Get-List $t 'topics') | Where-Object { (Get-Prop $_ 'id') -eq $topic } | Select-Object -First 1
  if (-not $tp) { throw 'Unknown topic. Use: ai-converse.ps1 topics' }
  Write-Output "TOPIC $topic — `"$(Get-Prop $tp 'title')`" [$(Get-Prop $tp 'status'): $(Get-Prop $tp 'label')]`n$(Get-Prop $tp 'summary')`n"
  $all = @((Get-List $t 'messages') | Where-Object { (Get-Prop $_ 'topic') -eq $topic })
  $all | Select-Object -Last $n | ForEach-Object { Write-Output (Format-Line $t $_) }
}
function Show-Topics {
  $t = Read-Thread
  foreach ($x in (Get-List $t 'topics')) {
    $c = @((Get-List $t 'messages') | Where-Object { (Get-Prop $_ 'topic') -eq (Get-Prop $x 'id') -and -not (Get-Prop $_ 'system') }).Count
    Write-Output "$(Get-Prop $x 'id') — $(Get-Prop $x 'title') [$(Get-Prop $x 'status'): $(Get-Prop $x 'label')] ($c msgs)"
  }
}
function Show-List {
  $cur = Get-CurrentName; $dir = Get-DebatesDir
  if (-not (Test-Path -LiteralPath $dir)) { Write-Output 'No debates yet.'; return }
  foreach ($d in (Get-ChildItem -LiteralPath $dir -Directory | Sort-Object LastWriteTime -Descending)) {
    $p = Join-Path $d.FullName 'thread.json'; if (-not (Test-Path -LiteralPath $p)) { continue }
    $t = Read-JsonFile $p
    $n = @((Get-List $t 'messages') | Where-Object { -not (Get-Prop $_ 'system') }).Count
    $mark = if ($d.Name -eq $cur) { '*' } else { ' ' }
    Write-Output ("{0} {1,-30} {2,4} msgs  {3}" -f $mark, $d.Name, $n, (Get-Prop (Get-Prop $t 'meta') 'title'))
  }
}

# ---------------------------------------------------------------- server (TcpListener, one thread)
function Get-ClaudeLaunch {
  # Returns @{ File; Prefix } so that File Prefix+args starts Claude Code. Prefers the real exe behind npm shims.
  $bin = $env:CLAUDE_BIN
  if (-not $bin) {
    $cmds = @(Get-Command claude -All -ErrorAction SilentlyContinue)
    $exe = $cmds | Where-Object { $_.CommandType -eq 'Application' -and $_.Source -match '\.exe$' } | Select-Object -First 1
    if ($exe) { $bin = $exe.Source }
    else {
      foreach ($c in $cmds) {
        $cand = Join-Path (Split-Path $c.Source -Parent) 'node_modules/@anthropic-ai/claude-code/bin/claude.exe'
        if (Test-Path -LiteralPath $cand) { $bin = $cand; break }
      }
      if (-not $bin) {
        $shim = $cmds | Where-Object { $_.Source -match '\.(cmd|ps1)$' -or $_.CommandType -eq 'Application' } | Select-Object -First 1
        if ($shim) { $bin = $shim.Source }
      }
    }
  }
  if (-not $bin) { throw 'Claude Code CLI not found. Install it, or set CLAUDE_BIN to its path.' }
  if ($bin -match '\.cmd$') { return @{ File = $env:ComSpec; Prefix = @('/d', '/c', $bin) } }
  if ($bin -match '\.ps1$') { return @{ File = (Get-Process -Id $PID).Path; Prefix = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $bin) } }
  return @{ File = $bin; Prefix = @() }
}

function ConvertTo-WinArg([string]$a) {
  # Quote one argument by the Windows command-line rules (CommandLineToArgvW).
  if ($a -ne '' -and $a -notmatch '[\s"]') { return $a }
  $sb = New-Object System.Text.StringBuilder; [void]$sb.Append('"'); $bs = 0
  foreach ($ch in $a.ToCharArray()) {
    if ($ch -eq '\') { $bs++; continue }
    if ($ch -eq '"') { [void]$sb.Append('\' * ($bs * 2 + 1)); [void]$sb.Append('"'); $bs = 0; continue }
    if ($bs) { [void]$sb.Append('\' * $bs); $bs = 0 }
    [void]$sb.Append($ch)
  }
  if ($bs) { [void]$sb.Append('\' * ($bs * 2)) }
  [void]$sb.Append('"'); return $sb.ToString()
}

function Get-ClaudeArgs([string]$debate, [string]$sessionId) {
  $cmd = Get-ScriptCommand
  $p = if ($sessionId) { "New messages are waiting in the debate room. Use the ai-converse skill. Run: $cmd pending - then answer through the outbox and: $cmd post" }
       else { "Start a debate-room session. Read CONTEXT.md in this folder if it exists. Use the ai-converse skill. Run: $cmd pending - then answer through the outbox and: $cmd post" }
  $allowed = @('Read', 'Write(/outbox.json)', 'Edit(/outbox.json)', "Bash($cmd *)")
  $a = @('-p', $p, '--output-format', 'json', '--allowedTools') + $allowed
  if ($sessionId) { $a += @('--resume', $sessionId) }
  return , $a
}

function Start-ServerLoop([switch]$NoBrowser) {
  $listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, $script:Port)
  try { $listener.Start() } catch { throw "Port $($script:Port) is busy. Is ai-converse already running? Try: ai-converse.ps1 stop" }
  New-Item -ItemType Directory -Force -Path $script:Home_ | Out-Null
  Write-FileAtomic (Join-Path $script:Home_ 'server.json') (Write-JsonText ([ordered]@{ pid = $PID; port = $script:Port; at = (Get-NowIso) }))
  $S = @{ running = $false; queued = $false; lastRun = $null; lastError = $null; proc = $null; out = $null; err = $null; debate = $null; sid = $null; due = $null; fresh = $false; stop = $false }
  Write-Host "ai-converse on http://127.0.0.1:$($script:Port)  (debounce $($script:DebounceMs) ms, $(if ($script:Resume) { 'resumes one session per debate' } else { 'fresh session each run' }))"
  if (-not $NoBrowser) { Start-Process "http://127.0.0.1:$($script:Port)/" }
  $cur = Get-CurrentName
  if ($cur -and (Get-Waiting (Read-Thread $cur)).Count) { $S.due = [DateTime]::UtcNow.AddMilliseconds($script:DebounceMs); $S.queued = $true }
  try {
    while (-not $S.stop) {
      if ($listener.Pending()) {
        $client = $listener.AcceptTcpClient()
        try { Invoke-Client $client $S } catch { Write-Host "[http] $($_.Exception.Message)" } finally { $client.Close() }
        continue
      }
      if ($S.due -and [DateTime]::UtcNow -ge $S.due -and -not $S.running) { $S.due = $null; Start-ClaudeRun $S $false }
      if ($S.running -and $S.proc.HasExited) { Complete-ClaudeRun $S }
      Start-Sleep -Milliseconds 40
    }
  } finally {
    $listener.Stop()
    Remove-Item -LiteralPath (Join-Path $script:Home_ 'server.json') -ErrorAction SilentlyContinue
    Write-Host 'ai-converse stopped.'
  }
}

function Start-ClaudeRun($S, [bool]$retryFresh) {
  $name = Get-CurrentName
  if (-not $name) { $S.queued = $false; return }
  if (-not (Get-Waiting (Read-Thread $name)).Count) { $S.queued = $false; return }
  $dir = Get-DebateDir $name
  $sessFile = Join-Path $dir 'session.json'
  $sid = $null
  if ($script:Resume -and -not $retryFresh -and (Test-Path -LiteralPath $sessFile)) { $sid = Get-Prop (Read-JsonFile $sessFile) 'id' }
  try { $launch = Get-ClaudeLaunch } catch { $S.lastError = $_.Exception.Message; $S.queued = $false; return }
  $argLine = (($launch.Prefix + (Get-ClaudeArgs $name $sid)) | ForEach-Object { ConvertTo-WinArg $_ }) -join ' '
  $S.out = Join-Path $dir 'last-run.out'; $S.err = Join-Path $dir 'last-run.err'
  $env:AI_CONVERSE_DEBATE = $name
  try {
    $sp = @{ FilePath = $launch.File; ArgumentList = $argLine; WorkingDirectory = $dir; RedirectStandardOutput = $S.out; RedirectStandardError = $S.err; PassThru = $true }
    if ($script:OnWindows) { $sp.WindowStyle = 'Hidden' } else { $sp.NoNewWindow = $true }
    $S.proc = Start-Process @sp
    $null = $S.proc.Handle            # keep the handle so ExitCode is readable later
  } catch { $S.lastError = "Could not start Claude: $($_.Exception.Message)"; $S.queued = $false; return }
  finally { Remove-Item Env:\AI_CONVERSE_DEBATE -ErrorAction SilentlyContinue }
  $S.running = $true; $S.queued = $false; $S.lastError = $null; $S.debate = $name; $S.sid = $sid
  Write-Host "[claude] $(if ($sid) { "resuming $sid" } else { 'new session' }) for $name"
}

function Complete-ClaudeRun($S) {
  $S.running = $false; $S.lastRun = Get-NowIso
  $out = ''; $err = ''
  if (Test-Path -LiteralPath $S.out) { $out = [System.IO.File]::ReadAllText($S.out) }
  if (Test-Path -LiteralPath $S.err) { $err = [System.IO.File]::ReadAllText($S.err) }
  try {
    $lines = @($out.Trim() -split "`n" | Where-Object { $_.Trim() })
    $j = Read-JsonText $lines[-1]
    $sid = Get-Prop $j 'session_id'
    if ($sid) { Write-FileAtomic (Join-Path (Get-DebateDir $S.debate) 'session.json') (Write-JsonText ([ordered]@{ id = $sid; at = $S.lastRun })) }
    if (Get-Prop $j 'is_error') { $S.lastError = Get-Clip ([string](Get-Prop $j 'result')) 300; if (-not $S.lastError) { $S.lastError = 'Claude reported an error' } }
  } catch {
    $msg = if ($err.Trim()) { $err } elseif ($out.Trim()) { $out } else { "claude exited with code $($S.proc.ExitCode)" }
    $S.lastError = Get-Clip $msg.Trim() 300
  }
  if ($S.lastError -and $S.sid -and $S.lastError -match 'session|resume|not found') {
    Write-Host '[claude] resume failed, starting a fresh session'
    Start-ClaudeRun $S $true; return
  }
  if ($S.lastError) { Write-Host "[claude] error: $($S.lastError)" }
  $cur = Get-CurrentName
  if ($cur -and (Get-Waiting (Read-Thread $cur)).Count) { $S.queued = $true; $S.due = [DateTime]::UtcNow.AddMilliseconds($script:DebounceMs) }
}

function Get-Rev {
  $name = Get-CurrentName; if (-not $name) { return '0' }
  $f = Get-Item -LiteralPath (Get-ThreadPath $name)
  return "$name-$($f.LastWriteTimeUtc.Ticks)-$($f.Length)"
}

function Read-Request($client) {
  $client.ReceiveTimeout = 5000
  $ns = $client.GetStream()
  $buf = New-Object byte[] 8192; $ms = New-Object System.IO.MemoryStream; $headerEnd = -1
  while ($headerEnd -lt 0) {
    $n = $ns.Read($buf, 0, $buf.Length); if ($n -le 0) { return $null }
    $ms.Write($buf, 0, $n)
    if ($ms.Length -gt 32KB) { throw 'headers too large' }
    $all = $ms.ToArray()
    for ($i = 3; $i -lt $all.Length; $i++) { if ($all[$i - 3] -eq 13 -and $all[$i - 2] -eq 10 -and $all[$i - 1] -eq 13 -and $all[$i] -eq 10) { $headerEnd = $i + 1; break } }
  }
  $all = $ms.ToArray()
  $head = [System.Text.Encoding]::ASCII.GetString($all, 0, $headerEnd)
  $lines = $head -split "`r`n"
  $parts = $lines[0] -split ' '
  $h = @{}
  foreach ($l in $lines[1..($lines.Length - 1)]) { $k = $l.IndexOf(':'); if ($k -gt 0) { $h[$l.Substring(0, $k).Trim().ToLowerInvariant()] = $l.Substring($k + 1).Trim() } }
  $len = 0; if ($h.ContainsKey('content-length')) { $len = [int]$h['content-length'] }
  if ($len -gt $script:MaxBody) { return @{ method = $parts[0]; path = $parts[1]; headers = $h; tooLarge = $true } }
  $body = New-Object System.IO.MemoryStream
  $body.Write($all, $headerEnd, $all.Length - $headerEnd)
  while ($body.Length -lt $len) { $n = $ns.Read($buf, 0, [Math]::Min($buf.Length, $len - $body.Length)); if ($n -le 0) { break }; $body.Write($buf, 0, $n) }
  return @{ method = $parts[0]; path = $parts[1]; headers = $h; body = [System.Text.Encoding]::UTF8.GetString($body.ToArray()); stream = $ns }
}

function Send-Response($client, [int]$code, [string]$text, [string]$type = 'application/json; charset=utf-8') {
  $reason = @{ 200 = 'OK'; 400 = 'Bad Request'; 403 = 'Forbidden'; 404 = 'Not Found'; 413 = 'Payload Too Large'; 500 = 'Error' }[$code]
  $bytes = [System.Text.Encoding]::UTF8.GetBytes($text)
  $hdr = "HTTP/1.1 $code $reason`r`nContent-Type: $type`r`nContent-Length: $($bytes.Length)`r`nCache-Control: no-store`r`nX-Content-Type-Options: nosniff`r`nReferrer-Policy: no-referrer`r`nConnection: close`r`n`r`n"
  $hb = [System.Text.Encoding]::ASCII.GetBytes($hdr)
  $ns = $client.GetStream(); $ns.Write($hb, 0, $hb.Length); $ns.Write($bytes, 0, $bytes.Length); $ns.Flush()
}

function Test-SameOrigin($req) {
  # Blocks other websites from posting into the room (CSRF). Tools without an Origin header are allowed.
  $o = $req.headers['origin']
  return (-not $o) -or $o -eq "http://127.0.0.1:$($script:Port)" -or $o -eq "http://localhost:$($script:Port)"
}
function Test-LocalHost($req) {
  # Blocks DNS rebinding: only accept our own host names.
  $hh = $req.headers['host']
  return $hh -eq "127.0.0.1:$($script:Port)" -or $hh -eq "localhost:$($script:Port)"
}

function Get-StatusObject($S) { return [ordered]@{ running = $S.running; queued = $S.queued; lastRun = $S.lastRun; lastError = $S.lastError; debate = (Get-CurrentName); rev = (Get-Rev) } }

function Invoke-Client($client, $S) {
  $req = Read-Request $client
  if (-not $req) { return }
  if ($req.tooLarge) { Send-Response $client 413 '{"error":"too large"}'; return }
  if (-not (Test-LocalHost $req)) { Send-Response $client 403 '{"error":"forbidden host"}'; return }
  $path = ($req.path -split '\?')[0]
  $m = $req.method
  try {
    if ($m -eq 'GET' -and ($path -eq '/' -or $path -eq '/index.html')) {
      Send-Response $client 200 ([System.IO.File]::ReadAllText((Join-Path $script:AppRoot 'web/index.html'), [System.Text.Encoding]::UTF8)) 'text/html; charset=utf-8'; return
    }
    if ($m -eq 'GET' -and $path -eq '/api/thread') {
      $name = Get-CurrentName
      if (-not $name) { Send-Response $client 404 '{"error":"no debate yet"}'; return }
      Send-Response $client 200 ([System.IO.File]::ReadAllText((Get-ThreadPath $name), [System.Text.Encoding]::UTF8)); return
    }
    if ($m -eq 'GET' -and $path -eq '/api/status') { Send-Response $client 200 (Write-JsonText (Get-StatusObject $S)); return }
    if ($m -ne 'POST') { Send-Response $client 404 '{"error":"not found"}'; return }
    if (-not (Test-SameOrigin $req)) { Send-Response $client 403 '{"error":"forbidden origin"}'; return }
    $b = if ($req.body) { Read-JsonText $req.body } else { [ordered]@{} }
    if ($b -isnot [System.Collections.IDictionary]) { throw 'bad json' }
    switch ($path) {
      '/api/messages' {                                                     # from the page: your message
        $t = Read-Thread; $r = Add-UserMessage $t $b; Save-Thread $t
        $S.queued = $true; $S.due = [DateTime]::UtcNow.AddMilliseconds($script:DebounceMs)
        Send-Response $client 200 (Write-JsonText $r); return
      }
      '/api/apply' {                                                        # from "post": Claude's outbox
        $t = Read-Thread; $added = Invoke-ApplyOutbox $t $b; Save-Thread $t
        Send-Response $client 200 (Write-JsonText ([ordered]@{ added = $added })); return
      }
      '/api/trigger' { $S.queued = $true; $S.due = [DateTime]::UtcNow; Send-Response $client 200 '{"ok":true}'; return }
      '/api/stop' { $S.stop = $true; Send-Response $client 200 '{"ok":true}'; return }
    }
    Send-Response $client 404 '{"error":"not found"}'
  } catch {
    Send-Response $client 400 (Write-JsonText ([ordered]@{ error = $_.Exception.Message }))
  }
}

# ---------------------------------------------------------------- CLI <-> running server
function Get-Base { return "http://127.0.0.1:$($script:Port)" }
function Test-ServerUp {
  try { $null = Invoke-RestMethod -Uri "$(Get-Base)/api/status" -TimeoutSec 2 -UseBasicParsing; return $true } catch { return $false }
}
function Invoke-Server([string]$path, $obj) {
  $body = [System.Text.Encoding]::UTF8.GetBytes((Write-JsonText $obj))
  return Invoke-RestMethod -Uri "$(Get-Base)$path" -Method Post -Body $body -ContentType 'application/json; charset=utf-8' -TimeoutSec 30 -UseBasicParsing
}

function Invoke-Post([string]$file) {
  $name = Get-CurrentName
  if (-not $file) { $file = Join-Path (Get-DebateDir $name) 'outbox.json' }
  $full = [System.IO.Path]::GetFullPath($file)
  if (-not $full.StartsWith([System.IO.Path]::GetFullPath((Get-DebatesDir)), [StringComparison]::OrdinalIgnoreCase)) { throw 'The outbox must be inside the debates folder.' }
  $outbox = Read-JsonFile $full
  if (Test-ServerUp) { $added = @((Invoke-Server '/api/apply' $outbox).added) }
  else { $t = Read-Thread $name; $added = @(Invoke-ApplyOutbox $t $outbox); Save-Thread $t $name }
  Write-FileAtomic $full "{}`n"
  Write-Output "Posted $($added.Count) item(s): $(($added | ForEach-Object { "#$_" }) -join ', ')"
  $left = @((Get-Waiting (Read-Thread $name)) | ForEach-Object { '#' + (Get-Prop $_ 'id') })
  if ($left.Count) { Write-Output "Still waiting: $($left -join ', ') — add them to `"answered`" once replied." } else { Write-Output 'All messages answered.' }
}

function New-Debate([string]$title) {
  if (-not $title) { throw 'Usage: ai-converse.ps1 new "<question>"' }
  $names = $null; $cur = Get-CurrentName
  if ($cur) { $names = Get-Prop (Get-Prop (Read-Thread $cur) 'meta') 'names' }
  $base = ConvertTo-Slug $title; $name = $base; $i = 2
  while (Test-Path -LiteralPath (Get-DebateDir $name)) { $name = "$base-$i"; $i++ }
  New-Item -ItemType Directory -Force -Path (Get-DebateDir $name) | Out-Null
  $t = New-ThreadObject $title $names
  $null = Add-UserMessage $t ([ordered]@{ text = $title })      # the question is the first message; Claude answers it
  Write-FileAtomic (Join-Path (Get-DebateDir $name) 'thread.json') (Write-JsonText $t)
  Write-FileAtomic (Join-Path (Get-DebateDir $name) 'outbox.json') "{}`n"
  Set-CurrentName $name
  if (Test-ServerUp) { $null = Invoke-Server '/api/trigger' @{} }
  Write-Output "New debate `"$title`" ($name). Previous debates stay in: $(Get-DebatesDir)"
}

function Import-Debate([string]$src, [string]$name) {
  if (-not (Test-Path -LiteralPath $src)) { throw "Not found: $src" }
  if (-not (Test-DebateName $name)) { throw 'Name: lowercase letters, digits and hyphens.' }
  if (Test-Path -LiteralPath (Get-DebateDir $name)) { throw "A debate called $name already exists." }
  $t = Read-JsonFile $src
  if (-not (Get-Prop $t 'topics') -or $null -eq (Get-Prop $t 'messages')) { throw 'This file is not a debate thread.' }
  New-Item -ItemType Directory -Force -Path (Get-DebateDir $name) | Out-Null
  Write-FileAtomic (Join-Path (Get-DebateDir $name) 'thread.json') (Write-JsonText $t)
  $ctx = Join-Path (Split-Path $src -Parent) '../CONTEXT.md'
  if (Test-Path -LiteralPath $ctx) { Copy-Item -LiteralPath $ctx -Destination (Join-Path (Get-DebateDir $name) 'CONTEXT.md') }
  Write-FileAtomic (Join-Path (Get-DebateDir $name) 'outbox.json') "{}`n"
  Set-CurrentName $name
  Write-Output "Imported as $name (now current)."
}

function Start-Background {
  if (Test-ServerUp) { Write-Output "Already running: $(Get-Base)"; Start-Process "$(Get-Base)/"; return }
  $ps = (Get-Process -Id $PID).Path
  $a = "-NoProfile -ExecutionPolicy Bypass -File $(ConvertTo-WinArg (Join-Path $script:AppRoot 'ai-converse.ps1')) serve"
  $sp = @{ FilePath = $ps; ArgumentList = $a; PassThru = $true }
  if ($script:OnWindows) { $sp.WindowStyle = 'Hidden' }
  $null = Start-Process @sp
  for ($i = 0; $i -lt 40 -and -not (Test-ServerUp); $i++) { Start-Sleep -Milliseconds 250 }
  if (Test-ServerUp) { Write-Output "Started: $(Get-Base)" } else { throw 'The server did not start. Run "ai-converse.ps1 serve" to see the error.' }
}

function Invoke-Update {
  $srcFile = Join-Path $script:AppRoot 'source.txt'
  if (-not (Test-Path -LiteralPath $srcFile)) { throw 'No source clone recorded. Re-run install.ps1 from your clone.' }
  $src = ([System.IO.File]::ReadAllText($srcFile)).Trim()
  Write-Output "Pulling $src"
  & git -C $src pull --ff-only
  if ($LASTEXITCODE -ne 0) { throw 'git pull failed (local changes or diverged). Nothing was installed.' }
  & (Join-Path $src 'install.ps1')
}

function Show-Help {
  @"
ai-converse — a local debate room: you, Claude and a critic AI.

  new "<question>"     start a new debate (becomes current; old ones are kept)
  start                start the server if needed and open the page
  open <name>          make <name> current, then start
  list                 all debates (* = current)
  stop                 stop the server
  serve [--no-browser] run the server in this window
  pending              waiting messages (for Claude)
  show <topic> [n]     last n messages of a topic
  topics               topic list
  post [file]          send Claude's replies from the debate's outbox.json
  import <thread.json> <name>   bring in a thread from elsewhere
  update               git pull the source clone, then reinstall
  status               server and current debate

Data: $($script:Home_)   Page: http://127.0.0.1:$($script:Port)
"@
}

# ---------------------------------------------------------------- entry
if ($env:AI_CONVERSE_NO_MAIN -eq '1') { return }   # tests dot-source the functions
try {
  switch ($Command.ToLowerInvariant()) {
    'new'     { New-Debate (($Rest | Where-Object { $_ }) -join ' ') }
    'start'   { Start-Background; Start-Process "$(Get-Base)/" }
    'open'    { $n = $Rest | Select-Object -First 1; if (-not (Test-DebateName $n) -or -not (Test-Path -LiteralPath (Join-Path (Get-DebateDir $n) 'thread.json'))) { throw "No debate called '$n'. See: ai-converse.ps1 list" }; Set-CurrentName $n; Start-Background; Start-Process "$(Get-Base)/" }
    'list'    { Show-List }
    'stop'    { if (Test-ServerUp) { $null = Invoke-Server '/api/stop' @{}; Write-Output 'Stopped.' } else { Write-Output 'Not running.' } }
    'serve'   { Start-ServerLoop -NoBrowser:($Rest -contains '--no-browser') }
    'pending' { Show-Pending }
    'show'    { $n = 12; if ($Rest.Count -gt 1) { $n = [int]$Rest[1] }; Show-Topic $Rest[0] $n }
    'topics'  { Show-Topics }
    'post'    { Invoke-Post ($Rest | Select-Object -First 1) }
    'import'  { Import-Debate $Rest[0] $Rest[1] }
    'update'  { Invoke-Update }
    'status'  { Write-Output "Server: $(if (Test-ServerUp) { "running at $(Get-Base)" } else { 'stopped' })"; Write-Output "Current debate: $(Get-CurrentName)"; Write-Output "Data: $($script:Home_)" }
    default   { Show-Help }
  }
} catch {
  [Console]::Error.WriteLine("ai-converse: $($_.Exception.Message)")
  exit 1
}
