# measure-rss.ps1 [-Warmup FILE] [-ReportPrefix PREFIX] PROGRAM [ARGS...]
#
# Start PROGRAM with standard input held open, wait for it to settle,
# and print its working set and private bytes in kB. MISER_PRELOAD is
# cleared, so that the REPL loads only what it is given.

[CmdletBinding(PositionalBinding = $false)]
param([Parameter(Mandatory = $true, Position = 0)][string] $Program,
      [string] $Warmup,
      [string] $ReportPrefix,
      [Parameter(ValueFromRemainingArguments = $true, Position = 1)][string[]] $Arguments)

$ErrorActionPreference = 'Stop'
$info = New-Object System.Diagnostics.ProcessStartInfo
$info.FileName = (Resolve-Path $Program).Path
$info.Arguments = (($Arguments | ForEach-Object {
    '"' + ($_ -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"'
}) -join ' ')
$info.UseShellExecute = $false
$info.EnvironmentVariables.Remove('MISER_PRELOAD')
$info.RedirectStandardInput = $true
$info.RedirectStandardOutput = $true
$info.RedirectStandardError = $true
$process = [System.Diagnostics.Process]::Start($info)
$errors = $process.StandardError.ReadToEndAsync()
$output = New-Object System.Text.StringBuilder
try {
    if ($Warmup) {
        $file = $Warmup.Replace('\', '\\').Replace('"', '\"')
        $process.StandardInput.WriteLine('(load "' + $file + '")')
        $process.StandardInput.WriteLine(':abort')
        $process.StandardInput.WriteLine('(progn (fresh-line) (write-line "MISER-RSS-READY"))')
        $process.StandardInput.Flush()
        $timer = [System.Diagnostics.Stopwatch]::StartNew()
        $complete = $false
        do {
            if ($timer.ElapsedMilliseconds -ge 10000) {
                throw 'measure-rss: REPL did not become ready'
            }
            $line = $process.StandardOutput.ReadLineAsync()
            $remaining = [math]::Max(1, 10000 - $timer.ElapsedMilliseconds)
            if (-not $line.Wait([int]$remaining) -or $null -eq $line.Result) {
                throw 'measure-rss: REPL did not become ready'
            }
            [void]$output.AppendLine($line.Result)
            if ($line.Result -eq 'MISER-WARMUP-COMPLETE') { $complete = $true }
        } until ($line.Result -eq '"MISER-RSS-READY"')
        if (-not $complete) { throw 'measure-rss: warm-up did not complete' }
    }
    Start-Sleep -Seconds 1
    $rest = $process.StandardOutput.ReadToEndAsync()
    $process.Refresh()
    if ($process.HasExited) {
        throw ('measure-rss: program exited before the measurement: ' + $errors.Result)
    }
    $workingSet = [math]::Round($process.WorkingSet64 / 1024)
    $private = [math]::Round($process.PrivateMemorySize64 / 1024)
    $process.StandardInput.Close()
    if (-not $process.WaitForExit(5000)) { throw 'measure-rss: program did not exit at EOF' }
    if ($process.ExitCode -ne 0) { throw ('measure-rss: program failed: ' + $errors.Result) }
    if ($ReportPrefix) {
        ($output.ToString() + $rest.Result + $errors.Result) |
            Set-Content -LiteralPath ($ReportPrefix + '.output')
    }
    "$workingSet kB working set, $private kB private (commit)  $Program"
} finally {
    if (-not $process.HasExited) {
        Stop-Process -Id $process.Id
        $process.WaitForExit()
    }
    $process.Dispose()
}
