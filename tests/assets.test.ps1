#Requires -Version 7.0
# Lane briefs, agent definitions, the OpenCode flow and the Zed tasks: grammar, safety wording, and that every data file parses.
. (Join-Path $PSScriptRoot 'lib/check.ps1')
$root = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$lanes = 'discover', 'score', 'tailor', 'apply-run', 'verify', 'followup', 'interview-prep', 'review'
$agents = 'scout', 'grunt', 'heavy', 'reviewer', 'browser'

# One python process parses every YAML/JSON asset and prints PARSED:<path> or FAILED:<path>:<why>.
$py = Get-Command python3, python -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
$yamlOk = $false
if ($py) { & $py.Source -I -c 'import yaml' 2>$null; $yamlOk = ($LASTEXITCODE -eq 0) }
Check 'PyYAML is available for the YAML checks (pip install pyyaml)' { $yamlOk } True

foreach ($l in $lanes) {
  $f = Join-Path $root "lanes/$l.md"
  $text = if (Test-Path -LiteralPath $f) { Get-Content -Raw -LiteralPath $f } else { '' }
  $first = ($text -split "`n")[0].TrimEnd("`r")
  Check "lane brief $l first line matches the brief grammar" { $first -match "^LANE BRIEF $([regex]::Escape($l)) current as of \d{4}-\d{2}-\d{2}$" } True
  Check "lane brief $l has Does, Never, Inputs, Output and Handover sections" { @('Does', 'Never', 'Inputs', 'Output', 'Handover' | Where-Object { $text -notmatch "(?m)^## $_\s*$" }).Count } 0
  Check "lane brief $l states a Never list with items" { $text -match '(?s)## Never\s*\r?\n- Never' } True
  $does = if ($text -match '(?s)## Does\s*\r?\n(.*?)\r?\n## ') { $Matches[1] } else { 'MISSING' }
  Check "lane brief $l does not use the word submit in an allowed action (the submit runner, a code job outside the lanes, is allowed)" { ($does -replace '(?i)submit runner', 'runner') -match '(?i)submit' } False
  Check "lane brief $l has no line that would stop the lane (NO WORK, STAND DOWN at line start)" { $text -cmatch '(?m)^\*{0,2}(NO WORK|STAND DOWN)' } False
}
$apply = Get-Content -Raw -LiteralPath (Join-Path $root 'lanes/apply-run.md')
Check 'apply-run is dry-run only and lists validated rows for the submit runner' { ($apply -match 'dry-run') -and ($apply -match 'List every validated row') -and ($apply -match 'submit runner') } True
Check 'apply-run says nothing is sent from the lane' { $apply -match 'Nothing is sent' } True
Check 'apply-run parks a click-gated form as needs-human and moves on (no click tool is granted)' { ($apply -match 'needs a click') -and ($apply -match 'move on') } True

# No lane brief, agent or flow waits for an owner's approval any more; they hand the item to the door's automatic checks and never submit themselves.
$waiting = '(?i)APPROVAL-READY|the owner decides|approval is the owner|owner approves|waiting for the owner|first submission'
$files = @($lanes | ForEach-Object { "lanes/$_.md" }) + @($agents | ForEach-Object { "agents/$_.md"; ".opencode/agent/$_.md" }) + @('.opencode/flows/job-loop.yaml', 'engine/standing-frame.md')
foreach ($rel in $files) { Check "$rel has no approval-waiting wording" { (Get-Content -Raw -LiteralPath (Join-Path $root $rel)) -match $waiting } False }
foreach ($l in 'apply-run', 'verify', 'review', 'followup') { Check "lane brief $l still says it never submits or sends anything itself" { (Get-Content -Raw -LiteralPath (Join-Path $root "lanes/$l.md")) -match '(?i)never (press the final send control|apply|send)' } True }
$frame = Get-Content -Raw -LiteralPath (Join-Path $root 'engine/standing-frame.md')
Check 'standing frame: lanes list validated items and the submit runner submits them through the door when the gates allow' { $frame.Contains('list validated items (the submit runner submits them through the door when the gates allow)') } True
Check 'standing frame: a lane still never submits an application, and the door is the only path' { ($frame -match 'You never submit an application') -and ($frame -match 'only path that submits') } True
Check 'standing frame: human gates park ONE item as needs-human with the exact question, move on and never wait' { ($frame -match '(?s)## Human gates stay human gates.*Park that ONE item as `needs-human`.*never wait') } True
Check 'standing frame: the human gates are legal attestations, identity, background-check consent, money, SMS or passkey 2FA and image CAPTCHAs' { $g = [regex]::Match($frame, '(?s)## Human gates stay human gates(.*?)## END OF RUN').Groups[1].Value; @('Legal attestations', 'identity checks', 'background-check consent', 'costs money', 'two-factor', 'image CAPTCHAs' | Where-Object { $g -notmatch [regex]::Escape($_) }).Count } 0
Check 'standing frame: the first submission to a new job site is no longer a human gate' { $frame -match '(?i)first submission|new job site' } False
Check 'standing frame: gated questions are still answered only from an explicit stored value, and an unanswered one is needs-answer' { ($frame -match 'only from an explicit value the user has stored') -and ($frame -match 'needs-human: needs-answer') } True
Check 'standing frame: no click or key-press tool is granted, and the lane parks the item instead' { $frame -match '(?i)click or key-press' } True
$ip = Get-Content -Raw -LiteralPath (Join-Path $root 'lanes/interview-prep.md')
Check 'interview-prep writes only under staging, uses the profile tool and never invents or gives a legal conclusion' { ($ip -match 'staging/<job id>/') -and ($ip -match 'get_resume') -and ($ip -match '(?m)^- Never invent') -and ($ip -match '(?m)^- Never give a legal conclusion') -and ($ip -match 'ask a lawyer') } True
Check 'interview-prep runs on a local model only and sends nothing' { ($ip -match 'local model only') -and ($ip -match '(?m)^- Never send, reply, schedule or contact anyone') } True
Check 'interview-prep files the debrief from three typed lines, and writes the offer brief at stage offer' { ($ip -match 'debrief\.txt') -and ($ip -match 'three lines') -and ($ip -match 'offer-brief\.md') } True
Check 'review posts SHIP, FIX-FIRST or RETHINK and is read-only' { $r = Get-Content -Raw -LiteralPath (Join-Path $root 'lanes/review.md'); ($r -match 'SHIP') -and ($r -match 'FIX-FIRST') -and ($r -match 'RETHINK') -and ($r -match 'read-only') } True

foreach ($a in $agents) {
  $f1 = Join-Path $root "agents/$a.md"; $f2 = Join-Path $root ".opencode/agent/$a.md"
  Check "agent $a exists in both places" { (Test-Path -LiteralPath $f1) -and (Test-Path -LiteralPath $f2) } True
  Check "agent $a is identical in agents/ and .opencode/agent/" { (Get-Content -Raw -LiteralPath $f1) -eq (Get-Content -Raw -LiteralPath $f2) } True
  Check "agent $a has frontmatter with a description" { (Get-Content -Raw -LiteralPath $f1) -match '(?sm)\A---\r?\n.*?^description: .+?^---' } True
  Check "agent $a carries a VERIFY note" { (Get-Content -Raw -LiteralPath $f1) -match '# VERIFY' } True
}
$heavy = Get-Content -Raw -LiteralPath (Join-Path $root 'agents/heavy.md')
Check 'heavy names no paid model' { $heavy -match '(?i)\b(opus|sonnet|haiku|gpt-?[0-9o]|gemini|grok|o[13]-)\b' } False
Check 'heavy says it runs on a pool entry' { $heavy -match 'pool entry' } True
Check 'heavy has no model line' { $heavy -match '(?m)^model:' } False
foreach ($a in 'reviewer', 'scout', 'browser') {
  Check "agent $a cannot write, edit or run a shell" { $t = Get-Content -Raw -LiteralPath (Join-Path $root "agents/$a.md"); ($t -match '(?m)^  write: false') -and ($t -match '(?m)^  edit: false') -and ($t -match '(?m)^  bash: false') } True
}
Check 'browser is limited to an allowlist and has no webfetch' { $t = Get-Content -Raw -LiteralPath (Join-Path $root 'agents/browser.md'); ($t -match 'browser-allowlist') -and ($t -match '(?m)^  webfetch: false') } True

$flow = Get-Content -Raw -LiteralPath (Join-Path $root '.opencode/flows/job-loop.yaml')
Check 'flow states that invoking it is the authorization' { $flow -match 'invoking the flow is the authorization' } True
Check 'flow says flows run non-interactively with all permissions auto-approved' { $flow -match 'non-interactively with all permissions auto-approved' } True
Check 'flow heal is capped at 3 passes and ends in heal-exhausted' { ($flow -match 'max_passes: 3') -and ($flow -match 'id: heal-exhausted') } True
Check 'flow has park-blocked and parked' { ($flow -match 'id: park-blocked') -and ($flow -match 'id: parked') } True
Check 'flow carries a VERIFY note' { $flow -match '# VERIFY' } True

# Parse every data asset (PyYAML for YAML; JSON natively).
$parse = @'
import sys, json, yaml
bad = 0
for p in sys.argv[1:]:
    try:
        t = open(p, encoding="utf-8").read()
        if p.endswith(".json"):
            json.loads(t); print("PARSED:" + p)
        elif p.endswith(".yaml"):
            yaml.safe_load(t); print("PARSED:" + p)
        else:  # markdown frontmatter
            assert t.startswith("---\n"), "no frontmatter"
            d = yaml.safe_load(t.split("---\n", 2)[1]); assert isinstance(d, dict) and d.get("description"), "frontmatter has no description"
            print("PARSED:" + p)
    except Exception as e:
        bad += 1; print("FAILED:%s:%s" % (p, e))
sys.exit(1 if bad else 0)
'@
$files = @((Join-Path $root '.opencode/flows/job-loop.yaml'), (Join-Path $root '.zed/tasks.json')) + @($agents | ForEach-Object { Join-Path $root "agents/$_.md" })
if ($yamlOk) {
  $out = & $py.Source -I -c $parse @files 2>&1
  foreach ($f in $files) { Check "parses: $(Split-Path -Leaf $f)" { @($out | Where-Object { "$_" -eq "PARSED:$f" }).Count } 1 }
}
$tasks = Get-Content -Raw -LiteralPath (Join-Path $root '.zed/tasks.json') | ConvertFrom-Json
Check 'zed tasks: status, dry-run apply, kill switch on and off, tests' { ($tasks.label | Sort-Object) -join '|' } 'engine: dry-run apply|engine: kill switch off|engine: kill switch on|engine: status|test: run all'
Check 'zed tasks use $ZED_WORKTREE_ROOT' { @($tasks | Where-Object { "$($_.cwd)" -eq '$ZED_WORKTREE_ROOT' }).Count } 5
Check 'zed dry-run task runs the apply-run lane with -DryRun' { $d = $tasks | Where-Object label -eq 'engine: dry-run apply'; ($d.args -contains '-DryRun') -and ($d.args -contains 'apply-run') } True
if ($yamlOk) {
  $ids = & $py.Source -I -c "import yaml,sys; d=yaml.safe_load(open(sys.argv[1],encoding='utf-8')); ids={s['id'] for s in d['steps']}; t={s.get(k) for s in d['steps'] for k in ('on_ok','on_fail') if s.get(k)}; print(','.join(sorted(t-ids-{'retry-failed-step'})))" (Join-Path $root '.opencode/flows/job-loop.yaml')
  Check 'every flow target is a step (or the reserved retry-failed-step)' { "$ids".Trim() } ''
}
# first-run setup files (setup.ps1, setup.sh, init-home, start-browser, the dependency-free YAML reader and the starter templates)
foreach ($rel in 'setup.ps1', 'setup.sh', 'engine/init-home.ps1', 'engine/start-browser.ps1', 'engine/tools/miniyaml.py', 'engine/tools/requirements.txt',
  'templates/README.md', 'templates/.gitignore', 'templates/profile/answers.example.yaml', 'templates/profile/preferences.example.yaml', 'templates/profile/resume.example.md',
  'tests/setup.test.ps1', 'tests/py/test_miniyaml.py') {
  Check "first-run file exists: $rel" { Test-Path -LiteralPath (Join-Path $root $rel) -PathType Leaf } True
}
Check 'setup.sh uses LF line endings only' { [IO.File]::ReadAllText((Join-Path $root 'setup.sh')).Contains("`r") } False
Check 'requirements.txt keeps the PyYAML pin and says PyYAML is optional' { $r = Get-Content -Raw -LiteralPath (Join-Path $root 'engine/tools/requirements.txt'); ($r -match '(?m)^PyYAML==\d') -and ($r -match '(?im)^#.*optional') } True

# docs/OPENCLAW.md says this repo ships no OpenClaw configuration. Any file or folder whose NAME holds "openclaw" (openclaw.json, openclaw.yaml, .openclaw/ ...) fails, except that one page.
# The walk skips .git only. The same function runs on a fixture tree first, so the check is known to be able to fail.
function Get-OpenClawPaths([string]$Tree, [string]$Allowed) {
  $stack = [Collections.Generic.Stack[string]]::new(); $stack.Push($Tree); $hits = [Collections.Generic.List[string]]::new()
  while ($stack.Count) {
    foreach ($e in [IO.Directory]::EnumerateFileSystemEntries($stack.Pop())) {
      $n = [IO.Path]::GetFileName($e)
      if ($n -like '*openclaw*' -and [IO.Path]::GetFullPath($e) -ne $Allowed) { $hits.Add($e.Substring($Tree.Length).TrimStart('\', '/').Replace('\', '/')) }
      if ([IO.Directory]::Exists($e) -and $n -ne '.git') { $stack.Push($e) }
    }
  }
  ($hits | Sort-Object) -join ','
}
$ocFix = New-TestScratch 'oc'
try {
  foreach ($d in 'docs', '.openclaw', 'sub/dir') { $null = New-Item -ItemType Directory -Path (Join-Path $ocFix $d) -Force }
  foreach ($f in 'docs/OPENCLAW.md', 'openclaw.json', 'sub/dir/OpenClaw.yaml', '.openclaw/state.txt', 'sub/readme.md') { Set-Content -LiteralPath (Join-Path $ocFix $f) -Value 'x' }
  Check 'openclaw scan (fixture): finds openclaw.json, a .openclaw folder and a differently-cased openclaw.yaml, and lets only docs/OPENCLAW.md through' { Get-OpenClawPaths $ocFix ([IO.Path]::GetFullPath((Join-Path $ocFix 'docs/OPENCLAW.md'))) } '.openclaw,openclaw.json,sub/dir/OpenClaw.yaml'
} finally { Remove-TestScratch $ocFix }
Check 'no OpenClaw configuration anywhere in the repo: nothing is named *openclaw* except docs/OPENCLAW.md' { Get-OpenClawPaths $root ([IO.Path]::GetFullPath((Join-Path $root 'docs/OPENCLAW.md'))) } ''
Complete-Test
