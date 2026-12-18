<#
.SYNOPSIS
  Interactive wizard that fills backend/.env and frontend/.env.local.

.DESCRIPTION
  Asks for your Supabase and Clerk values, checks their format, and writes
  them into both env files (creating them from the .example templates if
  needed). Secrets are typed with masked input and are never printed.
  Press Enter at any prompt to keep the value already in the file.

  For each value it explains where to find it and opens that dashboard page
  in your browser (-NoBrowser prints the links instead). If the Supabase CLI
  is already logged in, it fetches the project URL and secret key itself
  (`supabase projects api-keys --reveal`); -Manual skips that.

  After writing the files it offers the rest of the setup, each step optional:
  the Clerk session-token claim (opens the page), creating the tables
  (`supabase login` / `link` / `db push`; you type the DB password), and
  `make up`. -SkipSetup stops after the env files.

  CLERK_ISSUER is derived from the Clerk publishable key, so you don't need
  to look up the Frontend API host yourself.

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File scripts\env-wizard.ps1
#>
[CmdletBinding()]
param(
    # Optional: pass values directly instead of being prompted (useful for CI/tests).
    [string]$SupabaseUrl,
    [string]$SupabaseSecretKey,
    [string]$ClerkPublishableKey,
    [string]$ClerkSecretKey,
    [string]$AdminEmails,
    # Optional: Supabase project ref to fetch the URL and secret key from (skips the project picker).
    [string]$SupabaseProjectRef,
    # Skip the Supabase CLI lookup and type the Supabase values by hand.
    [switch]$Manual,
    # Print dashboard links instead of opening them in the browser.
    [switch]$NoBrowser,
    # Only fill the env files; skip the Clerk claim, db push and make up steps.
    [switch]$SkipSetup,
    # Optional: override target files (defaults to the repo's env files).
    [string]$BackendEnv,
    [string]$FrontendEnv
)

$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
if (-not $BackendEnv)  { $BackendEnv  = Join-Path $repo 'backend\.env' }
if (-not $FrontendEnv) { $FrontendEnv = Join-Path $repo 'frontend\.env.local' }
$utf8 = New-Object System.Text.UTF8Encoding($false)

function Read-EnvFile([string]$path, [string]$template) {
    if (-not (Test-Path $path)) {
        if (-not (Test-Path $template)) { throw "Missing $path and template $template" }
        Copy-Item $template $path
        Write-Host "  created $path from template" -ForegroundColor DarkGray
    }
    return [System.Collections.Generic.List[string]]([IO.File]::ReadAllLines($path, $utf8))
}

function Get-EnvValue($lines, [string]$key) {
    foreach ($l in $lines) { if ($l -match "^\s*$([regex]::Escape($key))=(.*)$") { return $Matches[1].Trim() } }
    return ''
}

function Set-EnvValue($lines, [string]$key, [string]$value) {
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match "^\s*$([regex]::Escape($key))=") { $lines[$i] = "$key=$value"; return }
    }
    $lines.Add("$key=$value")
}

function Test-Placeholder([string]$v) {
    return (-not $v) -or $v -match '<|xxx|your-|example\.com'
}

function Read-Value {
    param([string]$Label, [string]$Current, [string]$Pattern, [string]$Hint, [switch]$Secret, [switch]$Optional)
    $has = -not (Test-Placeholder $Current)
    while ($true) {
        $suffix = if ($has) { if ($Secret) { ' [Enter = keep current]' } else { " [Enter = keep $Current]" } } elseif ($Optional) { ' [optional]' } else { '' }
        if ($Secret) {
            $ss = Read-Host -AsSecureString "$Label$suffix"
            $ptr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($ss)
            try { $v = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($ptr) } finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ptr) }
        } else {
            $v = Read-Host "$Label$suffix"
        }
        $v = "$v".Trim()
        if (-not $v) {
            if ($has) { return $Current }
            if ($Optional) { return $Current }
            Write-Host "  required" -ForegroundColor Yellow; continue
        }
        if ($Pattern -and $v -notmatch $Pattern) { Write-Host "  doesn't look right: $Hint" -ForegroundColor Yellow; continue }
        return $v
    }
}

function Assert-Format([string]$name, [string]$v, [string]$pattern, [string]$hint) {
    if ($v -notmatch $pattern) { throw "$name doesn't look right: $hint" }
}

function Get-ClerkIssuer([string]$pk) {
    $b64 = $pk -replace '^pk_(test|live)_', ''
    $b64 = $b64.PadRight($b64.Length + (4 - $b64.Length % 4) % 4, '=')
    $hostName = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($b64)).TrimEnd('$')
    if ($hostName -notmatch '^[a-z0-9.-]+$') { throw "Could not read the Frontend API host from the publishable key" }
    return "https://$hostName"
}

function Invoke-Supabase([string[]]$cliArgs) {
    # Runs the Supabase CLI quietly; returns @{ Ok; Out } with stdout+stderr as one string.
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { $out = & supabase @cliArgs 2>&1 | Out-String; $ok = ($LASTEXITCODE -eq 0) }
    finally { $ErrorActionPreference = $prev }
    return @{ Ok = $ok; Out = $out }
}

function Open-Page([string]$url, [string]$what) {
    # Offers to open a dashboard page in the default browser; the user does the clicking there.
    if ($NoBrowser) { Write-Host "  open: $url" -ForegroundColor DarkGray; return }
    $null = Read-Host "  Press Enter to open $what in your browser"
    try { Start-Process $url } catch { Write-Host "  couldn't open the browser; go to $url" -ForegroundColor Yellow }
    Write-Host "  ($url)" -ForegroundColor DarkGray
}

function Get-SupabaseFromCli([string]$ref) {
    # Only used when the Supabase CLI is already logged in and has projects; returns @{ Url; Key } or $null.
    if (-not (Get-Command supabase -ErrorAction SilentlyContinue)) { return $null }
    $list = Invoke-Supabase @('projects', 'list', '-o', 'json')
    if (-not $list.Ok) {
        # Not logged in (or the CLI failed): fall back to the guided browser steps.
        return $null
    }

    if (-not $ref) {
        $json = $list.Out.Substring([Math]::Max(0, $list.Out.IndexOf('[')))
        $projects = @(($json | ConvertFrom-Json) | ForEach-Object {
            $r = if ($_.ref) { $_.ref } else { $_.id }
            [pscustomobject]@{ Ref = $r; Name = $_.name; Region = $_.region }
        } | Where-Object { $_.Ref })
        if ($projects.Count -eq 0) { return $null }
        if ($projects.Count -eq 1) {
            $ref = $projects[0].Ref
            Write-Host "  using your only project: $($projects[0].Name) ($ref)"
        } else {
            for ($i = 0; $i -lt $projects.Count; $i++) {
                Write-Host ("  [{0}] {1}  ({2}, {3})" -f ($i + 1), $projects[$i].Name, $projects[$i].Ref, $projects[$i].Region)
            }
            while ($true) {
                $pick = (Read-Host "Project number (1-$($projects.Count))").Trim()
                $n = 0
                if ([int]::TryParse($pick, [ref]$n) -and $n -ge 1 -and $n -le $projects.Count) { $ref = $projects[$n - 1].Ref; break }
                Write-Host '  pick one of the numbers above' -ForegroundColor Yellow
            }
        }
    }

    $keys = Invoke-Supabase @('projects', 'api-keys', "--remote=$ref", '--reveal', '-o', 'json')
    $m = [regex]::Match($keys.Out, 'sb_secret_[A-Za-z0-9_\-]+')
    if (-not $keys.Ok -or -not $m.Success) {
        Write-Host "  Could not read a secret key for $ref (create one under Settings > API Keys if none exists)." -ForegroundColor Yellow
        return @{ Url = "https://$ref.supabase.co"; Key = $null }
    }
    Write-Host "  fetched URL and secret key for $ref" -ForegroundColor Green
    return @{ Url = "https://$ref.supabase.co"; Key = $m.Value }
}

$urlPattern = '^https://[a-z0-9-]+\.supabase\.co/?$'
$urlHint    = 'expected https://<project-ref>.supabase.co'
$sbPattern  = '^sb_secret_\S+$'
$sbHint     = 'expected sb_secret_... (Settings > API > Secret keys)'
$pkPattern  = '^pk_(test|live)_\S+$'
$pkHint     = 'expected pk_test_... or pk_live_...'
$skPattern  = '^sk_(test|live)_\S+$'
$skHint     = 'expected sk_test_... or sk_live_...'

Write-Host ''
Write-Host 'Basar AI env wizard' -ForegroundColor Cyan
Write-Host "  backend : $BackendEnv"
Write-Host "  frontend: $FrontendEnv"
Write-Host ''

$be = Read-EnvFile $BackendEnv  (Join-Path $repo 'backend\.env.example')
$fe = Read-EnvFile $FrontendEnv (Join-Path $repo 'frontend\.env.local.example')

Write-Host 'You do the clicking in the browser; this wizard opens each page and tells you what to copy.'
Write-Host 'Pasted secrets stay hidden in the terminal: paste, then press Enter.' -ForegroundColor DarkGray
Write-Host ''

# --- Supabase ---
Write-Host 'Step 1/3  Supabase (database + storage)' -ForegroundColor Cyan
if (-not $Manual -and -not ($SupabaseUrl -and $SupabaseSecretKey)) {
    $cli = Get-SupabaseFromCli $SupabaseProjectRef
    if ($cli) {
        if (-not $SupabaseUrl) { $SupabaseUrl = $cli.Url }
        if (-not $SupabaseSecretKey -and $cli.Key) { $SupabaseSecretKey = $cli.Key }
    }
}
if ($SupabaseUrl) { Assert-Format 'SupabaseUrl' $SupabaseUrl $urlPattern $urlHint }
else {
    $cur = Get-EnvValue $be 'SUPABASE_URL'
    if (Test-Placeholder $cur) {
        Write-Host '  1. Sign in (or sign up, it is free) and create a New project. Any name and region is fine.'
        Write-Host '     Save the database password somewhere: `supabase db push` asks for it later.'
        Write-Host '  2. When the project is ready, copy the Project URL from the Project Overview page'
        Write-Host '     (it looks like https://abcd1234.supabase.co).'
        Open-Page 'https://supabase.com/dashboard/projects' 'Supabase'
    }
    $SupabaseUrl = Read-Value -Label 'Project URL' -Current $cur -Pattern $urlPattern -Hint $urlHint
}
$SupabaseUrl = $SupabaseUrl.TrimEnd('/')
$ref = ([uri]$SupabaseUrl).Host.Split('.')[0]

if ($SupabaseSecretKey) { Assert-Format 'SupabaseSecretKey' $SupabaseSecretKey $sbPattern $sbHint }
else {
    $cur = Get-EnvValue $be 'SUPABASE_SECRET_KEY'
    if (Test-Placeholder $cur) {
        Write-Host '  3. On the API Keys page, under "Secret keys", click Reveal and copy the key (sb_secret_...).'
        Write-Host '     If the list is empty, create a new secret key first.'
        Open-Page "https://supabase.com/dashboard/project/$ref/settings/api-keys" 'the API Keys page'
    }
    $SupabaseSecretKey = Read-Value -Label 'Secret key' -Current $cur -Pattern $sbPattern -Hint $sbHint -Secret
}

# --- Clerk ---
Write-Host ''
Write-Host 'Step 2/3  Clerk (login)' -ForegroundColor Cyan
if ($ClerkPublishableKey) { Assert-Format 'ClerkPublishableKey' $ClerkPublishableKey $pkPattern $pkHint }
else {
    $cur = Get-EnvValue $fe 'NEXT_PUBLIC_CLERK_PUBLISHABLE_KEY'
    if (Test-Placeholder $cur) {
        Write-Host '  1. Sign in (or sign up) and create an application; turn on Email (and Username/Password if you like).'
        Write-Host '  2. Open Configure > API Keys and copy the Publishable key (pk_test_...), then the Secret key (sk_test_...).'
        Open-Page 'https://dashboard.clerk.com/last-active?path=api-keys' 'Clerk'
    }
    $ClerkPublishableKey = Read-Value -Label 'Publishable key' -Current $cur -Pattern $pkPattern -Hint $pkHint
}

if ($ClerkSecretKey) { Assert-Format 'ClerkSecretKey' $ClerkSecretKey $skPattern $skHint }
else { $ClerkSecretKey = Read-Value -Label 'Secret key' -Current (Get-EnvValue $be 'CLERK_SECRET_KEY') -Pattern $skPattern -Hint $skHint -Secret }

$issuer = Get-ClerkIssuer $ClerkPublishableKey
Write-Host "  issuer (from publishable key): $issuer" -ForegroundColor DarkGray
if (($ClerkPublishableKey -like 'pk_test_*') -ne ($ClerkSecretKey -like 'sk_test_*')) {
    Write-Host '  warning: publishable and secret keys are from different environments (test vs live)' -ForegroundColor Yellow
}

# --- Admin ---
Write-Host ''
Write-Host 'Step 3/3  Admin' -ForegroundColor Cyan
Write-Host '  Logging in with this email shows the admin page. Use the email you will sign in to Basar with.'
if (-not $PSBoundParameters.ContainsKey('AdminEmails')) {
    $AdminEmails = Read-Value -Label 'Admin email(s), comma-separated' -Current (Get-EnvValue $be 'ADMIN_EMAILS') -Optional
}

# --- Write ---
Set-EnvValue $be 'SUPABASE_URL'        $SupabaseUrl
Set-EnvValue $be 'SUPABASE_SECRET_KEY' $SupabaseSecretKey
Set-EnvValue $be 'CLERK_SECRET_KEY'    $ClerkSecretKey
Set-EnvValue $be 'CLERK_ISSUER'        $issuer
if ($AdminEmails -and -not (Test-Placeholder $AdminEmails)) { Set-EnvValue $be 'ADMIN_EMAILS' $AdminEmails }

Set-EnvValue $fe 'NEXT_PUBLIC_SUPABASE_URL'          $SupabaseUrl
Set-EnvValue $fe 'NEXT_PUBLIC_CLERK_PUBLISHABLE_KEY' $ClerkPublishableKey
Set-EnvValue $fe 'CLERK_SECRET_KEY'                  $ClerkSecretKey

[IO.File]::WriteAllLines($BackendEnv,  $be, $utf8)
[IO.File]::WriteAllLines($FrontendEnv, $fe, $utf8)

Write-Host ''
Write-Host 'Done. Both env files are filled in.' -ForegroundColor Green
if ($SkipSetup) { return }

# --- Optional setup: Clerk claim, database tables, start the app ---
function Read-YesNo([string]$q) {
    while ($true) {
        $a = (Read-Host "$q [Y/n]").Trim().ToLower()
        if ($a -in @('', 'y', 'yes')) { return $true }
        if ($a -in @('n', 'no')) { return $false }
    }
}
$agentTerminal = [bool]($env:CLAUDECODE -or $env:AI_AGENT)
$supabaseCmd = @('link', "--project-ref", $ref)

Write-Host ''
Write-Host 'Setup 1/3  Clerk admin claim' -ForegroundColor Cyan
Write-Host '  In Clerk: Configure > Sessions > Customize session token > Edit, paste this and Save:'
Write-Host '       { "email": "{{user.primary_email_address}}" }' -ForegroundColor Yellow
Write-Host '  (the backend reads the admin email from it)'
if (Read-YesNo '  Open that Clerk page now?') {
    Open-Page 'https://dashboard.clerk.com/last-active?path=sessions' 'Clerk Sessions'
    $null = Read-Host '  Press Enter once you have saved the claim'
}

Write-Host ''
Write-Host 'Setup 2/3  Database tables (supabase db push)' -ForegroundColor Cyan
$dbDone = $false
if (-not (Get-Command supabase -ErrorAction SilentlyContinue)) {
    Write-Host '  Supabase CLI not found; install it, then run: supabase login / supabase link / supabase db push' -ForegroundColor Yellow
} elseif (Read-YesNo '  Create the tables in your Supabase project now?') {
    $loggedIn = (Invoke-Supabase @('projects', 'list', '-o', 'json')).Ok
    if (-not $loggedIn -and $agentTerminal) {
        Write-Host '  `supabase login` does not work inside the Claude app terminal. In a VS Code (or Windows) terminal run:' -ForegroundColor Yellow
        Write-Host '       supabase login'
        Write-Host '  then run this wizard again (press Enter at every prompt to keep your values).'
    } else {
        if (-not $loggedIn) {
            Write-Host '  Logging in: a browser opens; approve it, then paste the code back here if asked.'
            & supabase login
            $loggedIn = $LASTEXITCODE -eq 0
        }
        if ($loggedIn) {
            Write-Host '  Linking the project: type the database password you saved when creating it.'
            Write-Host '  (forgot it? Supabase > Project Settings > Database > Reset database password)' -ForegroundColor DarkGray
            & supabase @supabaseCmd --agent no
            if ($LASTEXITCODE -eq 0) {
                Write-Host '  Pushing the migrations (answer Y to confirm)...'
                # Supabase CLI 3.x targets the local stack by default; --remote pushes to the linked project.
                & supabase db push --remote --agent no
                $dbDone = $LASTEXITCODE -eq 0
            }
            if ($dbDone) { Write-Host '  tables created' -ForegroundColor Green }
            else { Write-Host '  db push did not finish; fix the error above and run: supabase db push --remote' -ForegroundColor Yellow }
        }
    }
}

Write-Host ''
Write-Host 'Setup 3/3  Start the app (make up)' -ForegroundColor Cyan
$hasMake = [bool](Get-Command make -ErrorAction SilentlyContinue)
$prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
$dockerOk = [bool](Get-Command docker -ErrorAction SilentlyContinue) -and ((& docker info 2>&1 | Out-String) -notmatch 'error|failed to connect')
$ErrorActionPreference = $prev
if (-not $hasMake) {
    Write-Host '  make not found. Install it with: winget install ezwinports.make  (then open a new terminal)' -ForegroundColor Yellow
} elseif (-not $dockerOk) {
    Write-Host '  Docker is not running. Start Docker Desktop, wait for "Engine running", then run: make up' -ForegroundColor Yellow
} elseif (Read-YesNo '  Build and start the app now? (first build takes a few minutes)') {
    Push-Location $repo
    try {
        & make down | Out-Null
        & make up
        if ($LASTEXITCODE -eq 0) {
            Write-Host ''
            Write-Host '  App is starting at http://localhost:3001  (logs: make logs, stop: make down)' -ForegroundColor Green
        } else { Write-Host '  make up failed; see the error above.' -ForegroundColor Yellow }
    } finally { Pop-Location }
}

if (-not $dbDone) {
    Write-Host ''
    Write-Host "Reminder: the app needs its tables. Run: supabase login; supabase link --project-ref $ref; supabase db push --remote" -ForegroundColor DarkGray
}
