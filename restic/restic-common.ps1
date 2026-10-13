# Общие функции для Windows PowerShell 5.1 и PowerShell 7.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$script:Secrets = @()
$script:LogFile = $null
$script:ResticExitCode = 1

function Protect-LogText([string]$Text) {
    foreach ($secret in $script:Secrets) {
        if ($secret) {
            $Text = $Text.Replace($secret, '[ПАРОЛЬ СКРЫТ]')
            $Text = $Text.Replace([uri]::EscapeDataString($secret), '[ПАРОЛЬ СКРЫТ]')
        }
    }
    return $Text
}

function Write-Log([string]$Message) {
    $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), (Protect-LogText $Message)
    Write-Host $line
    if ($script:LogFile) {
        try { Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8 }
        catch {
            Write-Host (Protect-LogText "ОШИБКА записи лога: $($_.Exception.Message). Дальнейший вывод сохраните из консоли.")
            $script:LogFile = $null
        }
    }
}

function Start-Log([string]$Kind) {
    $directory = Join-Path $env:LOCALAPPDATA 'restic\logs'
    New-Item -ItemType Directory -Path $directory -Force | Out-Null
    $script:LogFile = Join-Path $directory ('{0}-{1}-{2}.log' -f $Kind, (Get-Date -Format 'yyyyMMdd-HHmmss'), $PID)
    Write-Log "Лог: $script:LogFile"
    Write-Log "Система: $([Environment]::OSVersion.VersionString); PowerShell: $($PSVersionTable.PSVersion); ПК: $env:COMPUTERNAME"
}

function Invoke-Restic {
    param([string[]]$Arguments, [switch]$Capture)
    return Invoke-LoggedProcess -Executable $script:ResticExe -Arguments $Arguments -Capture:$Capture
}

function Invoke-LoggedProcess {
    param([string]$Executable, [string[]]$Arguments, [switch]$Capture)
    Write-Log ($Executable + ' ' + ($Arguments -join ' '))
    $lines = New-Object 'System.Collections.Generic.List[string]'
    # Разделяем stdout и stderr, чтобы диагностика не портила JSON snapshots.
    $start = New-Object Diagnostics.ProcessStartInfo
    $start.FileName = $Executable
    $quoted = foreach ($argument in $Arguments) {
        # Экранирование кавычек и завершающих обратных слешей по правилам Windows.
        '"' + [regex]::Replace([regex]::Replace($argument, '(\\*)"', '$1$1\"'), '(\\+)$', '$1$1') + '"'
    }
    $start.Arguments = $quoted -join ' '
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardOutputEncoding = [Text.Encoding]::UTF8
    $start.StandardErrorEncoding = [Text.Encoding]::UTF8
    $process = New-Object Diagnostics.Process
    $process.StartInfo = $start
    try {
        if (-not $process.Start()) { throw "Не удалось запустить $Executable" }
        $stdout = $process.StandardOutput.ReadLineAsync()
        $stderr = $process.StandardError.ReadLineAsync()
        # Читаем оба потока одновременно: заполненный stderr не блокирует backup.
        while ($null -ne $stdout -or $null -ne $stderr) {
            if ($null -ne $stdout -and $stdout.IsCompleted) {
                $line = $stdout.GetAwaiter().GetResult()
                if ($null -eq $line) { $stdout = $null }
                else {
                    Write-Log $line
                    if ($Capture) { $lines.Add($line) }
                    $stdout = $process.StandardOutput.ReadLineAsync()
                }
            }
            if ($null -ne $stderr -and $stderr.IsCompleted) {
                $line = $stderr.GetAwaiter().GetResult()
                if ($null -eq $line) { $stderr = $null }
                else { Write-Log "stderr: $line"; $stderr = $process.StandardError.ReadLineAsync() }
            }
            if (($null -ne $stdout -and -not $stdout.IsCompleted) -or ($null -ne $stderr -and -not $stderr.IsCompleted)) {
                [Threading.Thread]::Sleep(25)
            }
        }
        $process.WaitForExit()
        $code = $process.ExitCode
    }
    finally { $process.Dispose() }
    Write-Log "Код завершения процесса: $code"
    return [pscustomobject]@{ ExitCode = $code; Output = ($lines -join [Environment]::NewLine) }
}

function Assert-ResticResult($Result) {
    if ($Result.ExitCode -ne 0) {
        $script:ResticExitCode = $Result.ExitCode
        $hint = switch ($Result.ExitCode) {
            3 { 'Часть исходных файлов не прочитана: копия неполная.' }
            10 { 'Репозиторий не существует. Проверьте адрес; для нового используйте -InitRepository.' }
            11 { 'Репозиторий заблокирован. Проверьте другие запуски restic.' }
            12 { 'Неверный пароль шифрования репозитория.' }
            default { 'Проверьте сообщение restic выше: адрес, доступность сервера и пароли.' }
        }
        throw "Ошибка restic ($($Result.ExitCode)). $hint"
    }
}

function Get-ResticCACert {
    $Path = Join-Path $PSScriptRoot 'restic_https.crt'
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "Не найден сертификат доверия: $Path" }
    $resolved = (Get-Item -LiteralPath $Path).FullName
    $pem = [IO.File]::ReadAllText($resolved)
    $certificates = [regex]::Matches($pem, '-----BEGIN CERTIFICATE-----\s*(.*?)\s*-----END CERTIFICATE-----', [Text.RegularExpressions.RegexOptions]::Singleline)
    if ($certificates.Count -eq 0) { throw "Файл должен содержать сертификат в формате PEM: $resolved" }
    foreach ($match in $certificates) {
        $certificate = $null
        try {
            $bytes = [Convert]::FromBase64String($match.Groups[1].Value)
            $certificate = New-Object Security.Cryptography.X509Certificates.X509Certificate2 -ArgumentList (,$bytes)
            Write-Log "Сертификат доверия: $($certificate.Subject); SHA-1: $($certificate.Thumbprint); действует до: $($certificate.NotAfter.ToString('o'))"
        }
        catch { throw "Не удалось прочитать сертификат ${resolved}: $($_.Exception.Message)" }
        finally { if ($null -ne $certificate) { $certificate.Dispose() } }
    }
    return $resolved
}

function Resolve-ResticSources([string[]]$Sources) {
    if ($null -eq $Sources -or $Sources.Count -eq 0) { throw 'Список каталогов для бэкапа пуст.' }
    $resolved = @()
    foreach ($source in $Sources) {
        if ([string]::IsNullOrWhiteSpace($source)) { throw 'В списке каталогов для бэкапа есть пустой путь.' }
        if (-not (Test-Path -LiteralPath $source -PathType Container)) {
            throw "Исходный каталог недоступен: $source. Проверьте диск и путь."
        }
        $item = Get-Item -LiteralPath $source
        if ($item.PSProvider.Name -ne 'FileSystem') { throw "Укажите каталог файловой системы: $source" }
        if ($resolved -notcontains $item.FullName) { $resolved += $item.FullName }
    }
    return $resolved
}

function Test-ResticSnapshotPaths([string[]]$SnapshotPaths, [string[]]$Sources) {
    # Сравниваем весь набор путей: копия одной папки не заменяет копию двух.
    # Порядок, регистр Windows и направление разделителей значения не имеют.
    $expected = @($Sources | ForEach-Object { $_.Replace('\', '/').TrimEnd('/').ToLowerInvariant() } | Sort-Object -Unique)
    $actual = @($SnapshotPaths | ForEach-Object { $_.Replace('\', '/').TrimEnd('/').ToLowerInvariant() } | Sort-Object -Unique)
    if ($expected.Count -ne $actual.Count) { return $false }
    foreach ($path in $expected) {
        if ($actual -notcontains $path) { return $false }
    }
    return $true
}

function Set-ResticConnection($Config, [string]$ConfigDirectory) {
    $script:ResticExe = $Config.ResticExe
    if (-not (Test-Path -LiteralPath $script:ResticExe -PathType Leaf)) {
        throw "Не найден restic: $script:ResticExe. Повторите настройку."
    }
    $passwordFile = Join-Path $ConfigDirectory 'repository-password'
    $serverPasswordFile = Join-Path $ConfigDirectory 'rest-server-password'
    # Сначала запоминаем оба секрета для маскирования любых следующих сообщений.
    $repositoryPassword = [IO.File]::ReadAllText($passwordFile).TrimEnd("`r", "`n")
    $script:Secrets += $repositoryPassword
    $serverPassword = [IO.File]::ReadAllText($serverPasswordFile).TrimEnd("`r", "`n")
    $script:Secrets += $serverPassword
    if (-not $repositoryPassword -or -not $serverPassword) { throw 'Файл пароля пуст.' }
    $env:RESTIC_REPOSITORY = $Config.Repository
    $env:RESTIC_REPOSITORY_FILE = $null
    $env:RESTIC_REST_USERNAME = $Config.Username
    $env:RESTIC_REST_PASSWORD = $serverPassword
    $env:RESTIC_PASSWORD_FILE = $passwordFile
    $env:RESTIC_PASSWORD = $null
    $env:RESTIC_PASSWORD_COMMAND = $null
    # Обязательный сертификат берём только из папки со скриптами.
    $env:RESTIC_CACERT = $null
    if ($Config.Repository -notmatch '^rest:https://') { throw 'Укажите HTTPS-адрес вида rest:https://сервер:порт/репозиторий. Повторите настройку.' }
    $env:RESTIC_CACERT = Get-ResticCACert
    Write-Log "RESTIC_CACERT: $env:RESTIC_CACERT"
    Write-Log "Исполняемый файл restic: $script:ResticExe"
    Write-Log "Репозиторий: $($Config.Repository); пользователь REST: $($Config.Username)"
    foreach ($source in @($Config.Source)) { Write-Log "Исходный каталог: $source" }
    Assert-ResticResult (Invoke-Restic -Arguments @('version'))
}

function Write-Failure($Record) {
    Write-Log "ОШИБКА: $($Record.Exception.Message)"
    Write-Log "Место: $($Record.InvocationInfo.PositionMessage)"
    Write-Log "Стек: $($Record.ScriptStackTrace)"
    $help = if ($script:LogFile) { "Пришлите вывод консоли или этот лог: $script:LogFile" } else { 'Пришлите вывод консоли; файл лога недоступен.' }
    Write-Log "Итог: сбой, код $script:ResticExitCode. $help"
}
