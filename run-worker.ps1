param(
    [Parameter(Mandatory = $true)]
    [string] $Connection,
    [ValidateRange(1, 3600)]
    [int] $IntervalSeconds = 5
)

# Use a login granted lab03_worker. Configure the password in pgpass.
$psql = (Get-Command psql -ErrorAction Stop).Source
while ($true) {
    & $psql --dbname=$Connection --no-password --no-psqlrc --set=ON_ERROR_STOP=1 `
        --tuples-only --command='SELECT library03.run_due_returns(20);'
    if ($LASTEXITCODE -ne 0) {
        Write-Warning 'Batch did not complete. Pending jobs will be retried.'
    }
    Start-Sleep -Seconds $IntervalSeconds
}
