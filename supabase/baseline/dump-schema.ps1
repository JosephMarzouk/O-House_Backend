# Dumps the structure (no data) of O House's live database into schema-dump.sql,
# next to this script. Asks for the database password; nothing shows as you type,
# and the password is forgotten when the script ends (never saved to a file).
#
# Run it: right-click this file in File Explorer -> "Run with PowerShell".
# Needs pg_dump 17 at C:\Users\JosephMarzouk\pgsql\bin.

$pgDump = 'C:\Users\JosephMarzouk\pgsql\bin\pg_dump.exe'
$url    = 'postgresql://postgres.ptonujazlljpkgpfrkpw@aws-1-eu-west-1.pooler.supabase.com:5432/postgres?sslmode=require'
$out    = Join-Path $PSScriptRoot 'schema-dump.sql'

$secure = Read-Host 'Paste the database password (right-click to paste; nothing shows), then press Enter' -AsSecureString
$bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
try {
    $env:PGPASSWORD = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
    & $pgDump $url --schema-only --schema=public --schema=private --no-owner `
        --exclude-table='private.pilot_backup_*' --exclude-table='public._backup_pre_ohouse_*' `
        -f $out
    if ($LASTEXITCODE -eq 0) {
        Write-Host ''
        Write-Host "Done. Saved: $out" -ForegroundColor Green
        Write-Host 'Go back to Claude and say it is done.'
    } else {
        Write-Host ''
        Write-Host "The dump failed (see the message above). Check the password and try again." -ForegroundColor Red
    }
} finally {
    Remove-Item Env:PGPASSWORD -ErrorAction SilentlyContinue
    [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
}
Read-Host 'Press Enter to close this window'
