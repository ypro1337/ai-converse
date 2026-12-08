#Requires -Version 5.1
# Plain test runner: no modules needed. Usage: powershell -NoProfile -ExecutionPolicy Bypass -File tests/run.ps1
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$script:fails = 0; $script:passes = 0
function It([string]$name, [scriptblock]$body) {
  try { & $body; $script:passes++; Write-Host "  ok   $name" -ForegroundColor Green }
  catch { $script:fails++; Write-Host "  FAIL $name`n       $($_.Exception.Message)`n       $(($_.ScriptStackTrace -split "`n")[0])" -ForegroundColor Red }
}
function Eq($actual, $expected, [string]$what = 'value') { if ("$actual" -ne "$expected") { throw "$what expected <$expected> got <$actual>" } }
function Throws([scriptblock]$b, [string]$like) { try { & $b } catch { if ($like -and $_.Exception.Message -notlike "*$like*") { throw "threw '$($_.Exception.Message)', expected *$like*" }; return }; throw 'expected an error' }

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("aic-test-" + [guid]::NewGuid().ToString('n').Substring(0, 8))
New-Item -ItemType Directory -Path $tmp | Out-Null
$env:AI_CONVERSE_HOME = $tmp
$env:AI_CONVERSE_NO_MAIN = '1'
. (Join-Path $root 'ai-converse.ps1')
Remove-Item Env:\AI_CONVERSE_NO_MAIN

Write-Host "PowerShell $($PSVersionTable.PSVersion)"
Write-Host 'JSON'
It 'round-trips nested data and keeps one-element arrays as arrays' {
  $o = Read-JsonText '{"a":[1],"b":{"c":"x<y"},"d":[]}'
  $o['a'].Add(2)
  $back = Read-JsonText (Write-JsonText $o)
  Eq $back['a'].Count 2 'a.Count'; Eq $back['b']['c'] 'x<y'; Eq $back['d'].Count 0 'd.Count'
  $one = Read-JsonText (Write-JsonText ([ordered]@{ l = (Read-JsonText '[5]') }))
  Eq ($one['l'] -is [System.Collections.IEnumerable]) $true 'is list'; Eq $one['l'][0] 5
}
It 'keeps key order' { Eq (@((Read-JsonText '{"z":1,"a":2,"m":3}').Keys) -join ',') 'z,a,m' }

Write-Host 'Debates'
It 'new creates a debate, makes it current, and slugs the title' {
  $null = New-Debate 'Should my side project move to Postgres RLS?'
  Eq (Get-CurrentName) 'should-my-side-project-move-to-postgres'
  $t = Read-Thread
  Eq $t['topics'][0]['id'] 'general'; Eq $t['meta']['names']['user'] 'You'
  Eq $t['messages'][0]['text'] 'Should my side project move to Postgres RLS?' 'question is message #1'
  Eq $t['messages'][0]['status'] 'waiting'
}
It 'a second debate with the same title gets a suffix' { $null = New-Debate 'Should my side project move to Postgres RLS?'; Eq (Get-CurrentName) 'should-my-side-project-move-to-postgres-2' }
It 'slug strips accents and symbols' { Eq (ConvertTo-Slug 'Éte & Hiver: 2026!') 'ete-hiver-2026' }

Write-Host 'User messages'
It 'rejects an empty message' { $t = Read-Thread; Throws { Add-UserMessage $t ([ordered]@{ text = '   ' }) } 'empty' }
It 'adds a waiting message with the next id in the first topic' {
  $t = Read-Thread; $r = Add-UserMessage $t ([ordered]@{ text = 'First'; replyTo = (Read-JsonText '["99"]') }); Save-Thread $t
  Eq $r['id'] '2'; Eq $r['topic'] 'general'; $m = (Read-Thread)['messages'][1]
  Eq $m['status'] 'waiting'; Eq $m['replyTo'].Count 0 'unknown replyTo dropped'
}

Write-Host 'Outbox'
It 'applies replies, a new topic, a system note, understood and answered' {
  $t = Read-Thread
  $o = Read-JsonText @'
{"understood":{"1":"You're asking X."},
 "topics":[{"id":"cost","title":"Cost","status":"part","label":"Limits","last":"x"},{"id":"BAD ID","title":"no"}],
 "messages":[
  {"topic":"general","who":"claude","replyTo":["1"],"text":"Answer"},
  {"topic":"general","who":"critic","replyTo":["3","404"],"text":"Push back","pic":"nope"},
  {"topic":"cost","system":true,"text":"Update","link":{"topic":"general","msg":"3","label":"Open"}},
  {"topic":"general","who":"user","text":"forged"},
  {"topic":"missing","who":"claude","text":"lost"}],
 "pics":{"ok-pic":"<svg class=\"pic\"></svg>","bad":"<script>"},
 "meta":{"pitch":[{"title":"a"},{"title":"b"},{"title":"c"},{"title":"d"},{"title":"e"},{"title":"f"},{"title":"g"},{"title":"h"},{"title":"i"}]},
 "answered":["1"]}
'@
  $added = Invoke-ApplyOutbox $t $o; Save-Thread $t
  Eq ($added -join ',') '3,4,s1' 'added ids'
  $t = Read-Thread
  $u = $t['messages'] | Where-Object { $_['id'] -eq '1' }
  Eq $u['status'] 'answered'; Eq $u['understood'] "You're asking X."
  $c = $t['messages'] | Where-Object { $_['id'] -eq '4' }
  Eq ($c['replyTo'] -join ',') '3' 'reply to a message created in the same outbox'
  Eq $c.Contains('pic') $false 'unknown pic dropped'
  Eq (($t['topics'] | Where-Object { $_['id'] -eq 'cost' })['fresh']) $true 'new topic is fresh'
  $topicCount = $t['topics'].Count
  Eq $topicCount 2 'invalid topic id skipped'
  Eq $t['pics'].Contains('ok-pic') $true; Eq $t['pics'].Contains('bad') $false
  Eq $t['meta']['pitch'].Count 8 'pitch capped at 8'
  $users = @($t['messages'] | Where-Object { $_['who'] -eq 'user' }).Count
  Eq $users 2 'Claude cannot write as the user'
}
It 'cuts over-long text' {
  $t = Read-Thread
  $o = [ordered]@{ messages = [System.Collections.Generic.List[object]]@([ordered]@{ topic = 'general'; who = 'claude'; text = ('x' * 9000) }) }
  $null = Invoke-ApplyOutbox $t $o
  Eq $t['messages'][-1]['text'].Length 8000
}

Write-Host 'Command line quoting'
It 'quotes spaces, quotes and trailing backslashes' {
  Eq (ConvertTo-WinArg 'plain') 'plain'
  Eq (ConvertTo-WinArg 'a b') '"a b"'
  Eq (ConvertTo-WinArg 'say "hi"') '"say \"hi\""'
  Eq (ConvertTo-WinArg 'C:\dir with space\') '"C:\dir with space\\"'
  Eq (ConvertTo-WinArg '') '""'
}

Write-Host 'HTTP server (real process, fake Claude)'
$port = 47000 + (Get-Random -Maximum 900)
$fake = Join-Path $tmp 'fake-claude.ps1'
Set-Content -LiteralPath $fake -Encoding UTF8 -Value @'
$cmd = $args[1]
Set-Content -LiteralPath (Join-Path (Get-Location) 'fake-args.txt') -Value ($args -join "`n")
Write-Output '{"type":"result","is_error":false,"result":"ok","session_id":"fake-session-1"}'
'@
$ps = (Get-Process -Id $PID).Path
$env:AI_CONVERSE_PORT = "$port"; $env:AI_CONVERSE_DEBOUNCE_MS = '300'; $env:CLAUDE_BIN = $fake
$script:Port = $port   # the dot-sourced CLI functions talk to this server
$serverArgs = "-NoProfile -ExecutionPolicy Bypass -File `"$(Join-Path $root 'ai-converse.ps1')`" serve --no-browser"
$sp = @{ FilePath = $ps; ArgumentList = $serverArgs; PassThru = $true; RedirectStandardOutput = (Join-Path $tmp 'srv.out'); RedirectStandardError = (Join-Path $tmp 'srv.err') }
if ($PSVersionTable.PSVersion.Major -lt 6 -or $IsWindows) { $sp.WindowStyle = 'Hidden' }
$proc = Start-Process @sp
$base = "http://127.0.0.1:$port"
for ($i = 0; $i -lt 60; $i++) { try { $null = Invoke-RestMethod "$base/api/status" -TimeoutSec 1 -UseBasicParsing; break } catch { Start-Sleep -Milliseconds 200 } }
function Raw([string]$method, [string]$path, [string]$body, [hashtable]$headers = @{}) {
  $p = @{ Uri = "$base$path"; Method = $method; Headers = $headers; UseBasicParsing = $true; TimeoutSec = 10 }
  if ($body) { $p.Body = $body; $p.ContentType = 'application/json' }
  try { $r = Invoke-WebRequest @p; return @{ code = [int]$r.StatusCode; text = $r.Content } }
  catch { $resp = $_.Exception.Response; if ($resp) { return @{ code = [int]$resp.StatusCode; text = '' } }; throw }
}
try {
  It 'serves the page and the thread' { Eq (Raw GET '/' $null).code 200; Eq ((Raw GET '/api/thread' $null).text -match '"topics"') $true 'thread json' }
  It 'refuses a POST from another website (Origin check)' { Eq (Raw POST '/api/messages' '{"text":"x"}' @{ Origin = 'https://evil.example' }).code 403 }
  It 'refuses a body over 256 KB' { Eq (Raw POST '/api/messages' ('{"text":"' + ('a' * 300000) + '"}')).code 413 }
  It 'returns 400 on bad JSON' { Eq (Raw POST '/api/messages' '{nope').code 400 }
  It 'takes a message, runs Claude after the debounce, and saves the session id' {
    $rev0 = (Invoke-RestMethod "$base/api/status" -UseBasicParsing).rev
    $r = Invoke-RestMethod "$base/api/messages" -Method Post -Body '{"text":"Hello room"}' -ContentType 'application/json' -UseBasicParsing
    Eq ($r.id -match '^\d+$') $true 'id'
    Eq ((Invoke-RestMethod "$base/api/status" -UseBasicParsing).rev -ne $rev0) $true 'rev changes on write'
    $sess = Join-Path (Get-DebateDir (Get-CurrentName)) 'session.json'
    for ($i = 0; $i -lt 50 -and -not (Test-Path $sess); $i++) { Start-Sleep -Milliseconds 200 }
    Eq (Test-Path $sess) $true 'session.json written'
    Eq (Read-JsonFile $sess)['id'] 'fake-session-1'
    $argsSeen = Get-Content (Join-Path (Get-DebateDir (Get-CurrentName)) 'fake-args.txt') -Raw
    Eq ($argsSeen -match 'Write\(/outbox\.json\)') $true 'outbox-only write permission'
    Eq ($argsSeen -match '--allowedTools') $true 'allowedTools passed'
  }
  It 'post goes through the running server' {
    $name = Get-CurrentName
    Set-Content -LiteralPath (Join-Path (Get-DebateDir $name) 'outbox.json') -Encoding UTF8 -Value '{"messages":[{"topic":"general","who":"claude","text":"via server"}]}'
    $out = Invoke-Post | Out-String
    Eq ($out -match 'Posted 1 item') $true 'post output'
    Eq ((Read-Thread)['messages'][-1]['text']) 'via server'
  }
  It 'refuses an outbox outside the debates folder' { Throws { Invoke-Post (Join-Path $tmp 'x.json') } 'inside the debates folder' }
} finally {
  try { $null = Invoke-RestMethod "$base/api/stop" -Method Post -UseBasicParsing -TimeoutSec 3 } catch {}
  if (-not $proc.WaitForExit(5000)) { $proc.Kill() }
  Remove-Item Env:\AI_CONVERSE_PORT, Env:\AI_CONVERSE_DEBOUNCE_MS, Env:\CLAUDE_BIN, Env:\AI_CONVERSE_HOME -ErrorAction SilentlyContinue
  Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host "`n$($script:passes) passed, $($script:fails) failed"
if ($script:fails) { exit 1 }
