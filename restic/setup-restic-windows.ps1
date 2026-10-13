# Настройка выполняется под тем пользователем, чьи данные нужно копировать.
#requires -Version 5.1
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][ValidateNotNullOrEmpty()][string]$Repository,
    [Parameter(Mandatory = $true)][ValidateNotNullOrEmpty()][string]$Username,
    [Parameter(Mandatory = $true)][ValidateNotNullOrEmpty()][string[]]$Source,
    [ValidateRange(1, 8760)][int]$MinimumBackupHours = 12,
    [switch]$InitRepository
)

. (Join-Path $PSScriptRoot 'restic-common.ps1')
try {
    Start-Log 'setup'
    if ($env:OS -ne 'Windows_NT') { throw 'Этот установщик предназначен для Windows.' }
    if ($Repository -notmatch '^rest:https://') { throw 'Укажите HTTPS-адрес вида rest:https://сервер:порт/репозиторий.' }
    $uri = [uri]$Repository.Substring(5)
    if (-not $uri.Host -or $uri.UserInfo -or $uri.Query -or $uri.Fragment) {
        throw 'Адрес должен содержать сервер и путь, без встроенных паролей, query и fragment.'
    }
    if ([string]::IsNullOrWhiteSpace($Username)) { throw 'Имя пользователя REST не должно быть пустым.' }
    $null = Get-ResticCACert
    $Source = @(Resolve-ResticSources $Source)
    foreach ($name in @('restic-common.ps1', 'restic-backup.ps1')) {
        if (-not (Test-Path -LiteralPath (Join-Path $PSScriptRoot $name))) { throw "Рядом с установщиком отсутствует $name" }
    }

    $restic = Get-Command restic.exe -ErrorAction SilentlyContinue
    if (-not $restic) {
        $winget = Get-Command winget.exe -ErrorAction SilentlyContinue
        if (-not $winget) { throw 'Не найдены restic и winget. Установите restic >= 0.17 и добавьте его в PATH.' }
        Write-Log 'Установка restic через winget...'
        $install = Invoke-LoggedProcess -Executable $winget.Source -Arguments @('install', '--id', 'restic.restic', '--exact', '--source', 'winget', '--accept-package-agreements', '--accept-source-agreements')
        if ($install.ExitCode -ne 0) { throw "winget завершился с кодом $($install.ExitCode). Установите restic вручную и повторите запуск." }
        # Обновляем PATH после установки, перезапуск консоли обычно не нужен.
        $env:PATH = [Environment]::GetEnvironmentVariable('PATH', 'Machine') + ';' + [Environment]::GetEnvironmentVariable('PATH', 'User')
        $restic = Get-Command restic.exe -ErrorAction SilentlyContinue
        if (-not $restic) { throw 'restic установлен, но пока не найден. Откройте новую PowerShell и повторите запуск.' }
    }

    $configDirectory = Join-Path $env:USERPROFILE '.config\restic'
    $binDirectory = Join-Path $env:USERPROFILE '.local\bin'
    New-Item -ItemType Directory -Path $configDirectory -Force | Out-Null
    New-Item -ItemType Directory -Path $binDirectory -Force | Out-Null
    # Ограничиваем доступ до записи секретов: текущий пользователь, SYSTEM, администраторы.
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User
    $acl = New-Object Security.AccessControl.DirectorySecurity
    $acl.SetOwner($sid)
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($identity in @($sid.Value, 'S-1-5-18', 'S-1-5-32-544')) {
        $rule = New-Object Security.AccessControl.FileSystemAccessRule(
            (New-Object Security.Principal.SecurityIdentifier($identity)), 'FullControl',
            'ContainerInherit, ObjectInherit', 'None', 'Allow')
        $acl.AddAccessRule($rule)
    }
    Set-Acl -LiteralPath $configDirectory -AclObject $acl
    foreach ($name in @('rest-server-password', 'repository-password')) {
        $path = Join-Path $configDirectory $name
        if (Test-Path -LiteralPath $path) {
            Write-Log "Используется существующий файл: $path"
            # У старого файла мог быть собственный ACL: заменяем его наследованием.
            $fileAcl = New-Object Security.AccessControl.FileSecurity
            $fileAcl.SetOwner($sid)
            $fileAcl.SetAccessRuleProtection($false, $false)
            Set-Acl -LiteralPath $path -AclObject $fileAcl
            continue
        }
        $prompt = if ($name -eq 'rest-server-password') { "Пароль пользователя $Username от REST Server" } else { 'Пароль шифрования репозитория (сохраните его отдельно!)' }
        $secure = Read-Host $prompt -AsSecureString
        $pointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
        try {
            $plain = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($pointer)
            $script:Secrets += $plain
            if ([string]::IsNullOrEmpty($plain) -or $plain.Contains("`n") -or $plain.Contains("`r")) { throw 'Пароль должен быть непустым и однострочным.' }
            if ($name -eq 'repository-password') {
                $confirmation = Read-Host 'Повторите пароль шифрования' -AsSecureString
                $checkPointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($confirmation)
                try {
                    if ($plain -cne [Runtime.InteropServices.Marshal]::PtrToStringBSTR($checkPointer)) { throw 'Пароли шифрования не совпадают.' }
                }
                finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($checkPointer) }
            }
            [IO.File]::WriteAllText($path, $plain, (New-Object Text.UTF8Encoding($false)))
        }
        finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer); $plain = $null }
    }
    $config = [pscustomobject]@{
        Repository = $Repository; Username = $Username; Source = @($Source)
        MinimumBackupHours = $MinimumBackupHours; ResticExe = $restic.Source
    }
    Set-ResticConnection $config $configDirectory
    $probe = Invoke-Restic -Arguments @('cat', 'config')
    if ($probe.ExitCode -eq 10 -and $InitRepository) {
        Write-Log 'Создание нового репозитория (указан -InitRepository).'
        Assert-ResticResult (Invoke-Restic -Arguments @('init'))
    }
    else { Assert-ResticResult $probe }
    Assert-ResticResult (Invoke-Restic -Arguments @('snapshots'))
    Write-Log 'Первая проверочная копия. Настройка задачи продолжится только при успешном бэкапе.'
    $failureMarker = Join-Path $configDirectory 'backup-incomplete'
    Set-Content -LiteralPath $failureMarker -Value (Get-Date -Format o) -Encoding UTF8
    Assert-ResticResult (Invoke-Restic -Arguments (@('backup', '--host', $env:COMPUTERNAME, '--') + $Source))
    Remove-Item -LiteralPath $failureMarker

    $config | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $configDirectory 'config.json') -Encoding UTF8
    # Сертификат всегда лежит рядом со скриптами, включая установленную копию.
    foreach ($name in @('restic-common.ps1', 'restic-backup.ps1', 'restic_https.crt')) {
        $sourceFile = Join-Path $PSScriptRoot $name
        $destinationFile = Join-Path $binDirectory $name
        if ($sourceFile -ne $destinationFile) {
            Copy-Item -LiteralPath $sourceFile -Destination $destinationFile -Force
        }
    }
    $runner = Join-Path $binDirectory 'restic-backup.ps1'
    $wrapper = Join-Path $binDirectory 'restic-backup.vbs'
    # VBS ждёт дочерний процесс и передаёт его код планировщику.
    $command = '"' + (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') + '" -NoProfile -ExecutionPolicy Bypass -File "' + $runner + '"'
    $vbs = 'Set shell = CreateObject("WScript.Shell")' + "`r`n" +
        'WScript.Quit shell.Run("' + $command.Replace('"', '""') + '", 0, True)' + "`r`n"
    # Unicode поддерживает русские имена профилей Windows.
    [IO.File]::WriteAllText($wrapper, $vbs, [Text.Encoding]::Unicode)
    $action = New-ScheduledTaskAction -Execute (Join-Path $env:SystemRoot 'System32\wscript.exe') -Argument ('"' + $wrapper + '"')
    $trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(5) -RepetitionInterval (New-TimeSpan -Hours 1) -RepetitionDuration (New-TimeSpan -Days 10950)
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero)
    $principal = New-ScheduledTaskPrincipal -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Limited
    Register-ScheduledTask -TaskName 'Restic Backup' -Action $action -Trigger $trigger -Settings $settings -Principal $principal -Description "Резервное копирование restic, интервал $MinimumBackupHours часов, логи в LOCALAPPDATA\restic\logs" -Force | Out-Null
    $info = Get-ScheduledTaskInfo -TaskName 'Restic Backup'
    Write-Log "Задача Restic Backup создана для текущего пользователя. Ближайший запуск: $($info.NextRunTime)."
    Write-Log 'Итог: настройка и первая копия успешны. Задача работает, пока пользователь вошёл в Windows.'
    exit 0
}
catch {
    Write-Failure $_
    exit $script:ResticExitCode
}
