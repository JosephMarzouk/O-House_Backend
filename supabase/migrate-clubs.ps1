# Brings every club's database up to the migrations in supabase/migrations.
#
# Every club runs the same API and portal code, so every club's database must be on the
# same schema. Run this BEFORE pushing code that needs a new migration: one push deploys
# all three clubs' Railways at once.
#
#   .\supabase\migrate-clubs.ps1              # check only: what each club is missing
#   .\supabase\migrate-clubs.ps1 -Apply       # then run the missing migrations
#   .\supabase\migrate-clubs.ps1 -Apply -Only ryze
#
# Run it from o-house-api in a normal PowerShell window. It asks for each club's database
# password (nothing shows as you type; it is never saved). For a script run, set
# $env:PGPASSWORD_<CLUB> (e.g. PGPASSWORD_RYZE) instead.
#
# How it works:
#   * clubs.json lists each club's database address (no passwords).
#   * A migration counts as applied when its version is in the club's
#     supabase_migrations.schema_migrations (the same table the Supabase CLI and
#     baseline.sql use).
#   * -Apply goes club by club, in clubs.json order, migration by migration (oldest first).
#     Each file runs as written (the files open and close their own transactions); its
#     version is recorded only if the whole file succeeded. The first error stops
#     everything: the clubs before it are migrated, the rest untouched. Fix forward with a
#     new migration, never by editing one that ran somewhere.
#   * A version a club has that this folder doesn't (drift) stops the script before
#     anything runs.

param(
    [switch]$Apply,
    [switch]$Yes,   # skip the "Type YES" question (scripted runs only)
    [string]$Only,
    [string]$ClubsFile = (Join-Path $PSScriptRoot 'clubs.json'),
    [string]$MigrationsDir = (Join-Path $PSScriptRoot 'migrations'),
    [string]$Psql = 'C:\Users\JosephMarzouk\pgsql\bin\psql.exe'
)

$ErrorActionPreference = 'Stop'

if (-not (Test-Path $Psql)) { throw "psql not found at $Psql (pg_dump 17's zip has it)." }

# The clubs
$json = Get-Content $ClubsFile -Raw -Encoding UTF8 | ConvertFrom-Json
$clubs = [ordered]@{}
foreach ($p in $json.PSObject.Properties) {
    if ($p.Name.StartsWith('_')) { continue }
    if ($Only -and $p.Name -ne $Only) { continue }
    $clubs[$p.Name] = [string]$p.Value
}
if ($clubs.Count -eq 0) { throw "No club to run (check $ClubsFile and -Only)." }

# The migrations, oldest first
$migrations = @()
foreach ($f in Get-ChildItem $MigrationsDir -Filter '*.sql' | Sort-Object Name) {
    if ($f.Name -notmatch '^(\d{14})_([a-z0-9_]+)\.sql$') {
        throw "Unexpected file name in migrations: $($f.Name) (expected <14 digits>_<name>.sql)."
    }
    $migrations += [pscustomobject]@{ Version = $Matches[1]; Name = $Matches[2]; Path = $f.FullName }
}
$known = @{}
foreach ($m in $migrations) { $known[$m.Version] = $true }

function Get-Password([string]$club) {
    $fromEnv = [Environment]::GetEnvironmentVariable('PGPASSWORD_' + $club.ToUpper())
    if ($fromEnv) { return $fromEnv }
    $secure = Read-Host "Database password for $club (nothing shows as you type)" -AsSecureString
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
    try { return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
}

function Invoke-Psql([string]$url, [string]$password, [string[]]$extra) {
    $env:PGPASSWORD = $password
    # Windows PowerShell 5.1 turns a native program's stderr into error records, and
    # under 'Stop' the first one would end the script before we could report it. Let
    # psql finish, then judge it by its exit code.
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & $Psql $url -X -q -v ON_ERROR_STOP=1 @extra 2>&1 | ForEach-Object { "$_" }
        return [pscustomobject]@{ Ok = ($LASTEXITCODE -eq 0); Output = ($out -join "`n").Trim() }
    } finally {
        $ErrorActionPreference = $previous
        Remove-Item Env:PGPASSWORD -ErrorAction SilentlyContinue
    }
}

# 1. Check every club
$plan = [ordered]@{}
$passwords = @{}
$drift = $false
foreach ($club in $clubs.Keys) {
    $passwords[$club] = Get-Password $club
    $r = Invoke-Psql $clubs[$club] $passwords[$club] @('-At', '-c',
        "select version from supabase_migrations.schema_migrations order by version")
    if (-not $r.Ok) {
        Write-Host "[$club] can't read its migration history:" -ForegroundColor Red
        Write-Host $r.Output
        exit 1
    }
    $applied = @{}
    foreach ($v in ($r.Output -split "`r?`n")) { if ($v.Trim()) { $applied[$v.Trim()] = $true } }

    $unknown = @($applied.Keys | Where-Object { -not $known.ContainsKey($_) } | Sort-Object)
    if ($unknown.Count -gt 0) {
        $drift = $true
        Write-Host "[$club] has migrations this folder doesn't: $($unknown -join ', ')" -ForegroundColor Red
    }
    $pending = @($migrations | Where-Object { -not $applied.ContainsKey($_.Version) })
    $plan[$club] = $pending
    if ($pending.Count -eq 0) {
        Write-Host "[$club] up to date ($($applied.Count) migrations)." -ForegroundColor Green
    } else {
        Write-Host "[$club] missing $($pending.Count):" -ForegroundColor Yellow
        foreach ($m in $pending) { Write-Host "    $($m.Version)_$($m.Name)" }
    }
}

if ($drift) {
    Write-Host ''
    Write-Host 'Stopped: a database has a migration that is not in supabase/migrations.' -ForegroundColor Red
    Write-Host 'Pull or add that file first, so every club and this folder agree.'
    exit 1
}

$total = 0
foreach ($club in $plan.Keys) { $total += $plan[$club].Count }
if ($total -eq 0) { Write-Host ''; Write-Host 'Every club is up to date.' -ForegroundColor Green; exit 0 }
if (-not $Apply) {
    Write-Host ''
    Write-Host 'Nothing was changed. Run again with -Apply to run the missing migrations.'
    exit 0
}

# 2. Apply, club by club
Write-Host ''
if (-not $Yes) {
    $answer = Read-Host "Run $total migration(s) on $($plan.Keys.Count) club(s)? Type YES to go on"
    if ($answer -cne 'YES') { Write-Host 'Nothing was changed.'; exit 0 }
}

$done = @()
foreach ($club in $plan.Keys) {
    foreach ($m in $plan[$club]) {
        Write-Host "[$club] $($m.Version)_$($m.Name) ... " -NoNewline
        $record = "insert into supabase_migrations.schema_migrations (version, name) " +
                  "values ('$($m.Version)', '$($m.Name)') on conflict (version) do nothing;"
        $r = Invoke-Psql $clubs[$club] $passwords[$club] @('-f', $m.Path, '-c', $record)
        if (-not $r.Ok) {
            Write-Host 'FAILED' -ForegroundColor Red
            Write-Host $r.Output
            Write-Host ''
            if ($done.Count -gt 0) { Write-Host "Already migrated: $($done -join ', ')." }
            Write-Host "Stopped at $club. Clubs after it were not touched. Don't push code that needs this migration." -ForegroundColor Red
            exit 1
        }
        Write-Host 'ok' -ForegroundColor Green
    }
    $done += $club
}
Write-Host ''
Write-Host "Done: $($done -join ', ') up to date. Now push the code." -ForegroundColor Green
