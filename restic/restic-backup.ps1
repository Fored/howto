# Запуск резервного копирования и проверок с диагностикой.
#requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateSet('Backup', 'Snapshots', 'Check')][string]$Operation = 'Backup',
    [switch]$Force,
    [string]$ConfigDirectory = (Join-Path $env:USERPROFILE '.config\restic')
)

. (Join-Path $PSScriptRoot 'restic-common.ps1')
try {
    Start-Log $Operation.ToLowerInvariant()
    $config = Get-Content -LiteralPath (Join-Path $ConfigDirectory 'config.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    Set-ResticConnection $config $ConfigDirectory
    if ($Operation -eq 'Snapshots') {
        Assert-ResticResult (Invoke-Restic -Arguments @('snapshots'))
    }
    elseif ($Operation -eq 'Check') {
        Assert-ResticResult (Invoke-Restic -Arguments @('check'))
    }
    else {
        # Поддерживаем и новый массив, и строку из старой конфигурации.
        $sources = @(Resolve-ResticSources @($config.Source))
        $failureMarker = Join-Path $ConfigDirectory 'backup-incomplete'
        if (Test-Path -LiteralPath $failureMarker) { Write-Log 'Предыдущая попытка бэкапа не завершилась успешно. Повторяем без проверки возраста.' }
        if (-not $Force -and -not (Test-Path -LiteralPath $failureMarker)) {
            $result = Invoke-Restic -Arguments @('snapshots', '--host', $env:COMPUTERNAME, '--json') -Capture
            Assert-ResticResult $result
            $snapshots = @($result.Output | ConvertFrom-Json)
            $latest = $snapshots | Where-Object { $null -ne $_ } |
                Where-Object { Test-ResticSnapshotPaths $_.paths $sources } |
                ForEach-Object { [datetimeoffset]$_.time } | Sort-Object -Descending | Select-Object -First 1
            if ($null -ne $latest) {
                $age = [datetimeoffset]::Now - $latest
                Write-Log "Последняя копия: $($latest.ToString('o')); возраст: $([math]::Round($age.TotalHours, 2)) ч."
                if ($age.TotalHours -lt 0) { throw 'Дата snapshot в будущем. Проверьте часы Windows и сервера.' }
                if ($age.TotalHours -lt $config.MinimumBackupHours) {
                    Write-Log "Итог: копия ещё свежая, запуск пропущен (интервал $($config.MinimumBackupHours) ч.)."
                    exit 0
                }
            }
        }
        # Неполный snapshot не должен откладывать следующую попытку на 12 часов.
        Set-Content -LiteralPath $failureMarker -Value (Get-Date -Format o) -Encoding UTF8
        Assert-ResticResult (Invoke-Restic -Arguments (@('backup', '--host', $env:COMPUTERNAME, '--') + $sources))
        Remove-Item -LiteralPath $failureMarker
    }
    Write-Log 'Итог: успешно, код 0.'
    exit 0
}
catch {
    Write-Failure $_
    exit $script:ResticExitCode
}
