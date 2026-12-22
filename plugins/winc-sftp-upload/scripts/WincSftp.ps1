# Winc SFTP 第一期：读取配置、计算远程路径、调用 pscp 上传。
# 提示和日志不得包含密码。

Set-StrictMode -Version Latest

$hostKeyLib = Join-Path $PSScriptRoot 'HostKey.ps1'
. $hostKeyLib
try {
    Add-Type -AssemblyName System.Numerics -ErrorAction Stop
} catch {
    # PowerShell 已加载该程序集时可以继续。
}

$script:WincSftpProcessHandler = $null
$script:WincSftpUploadTimeoutSeconds = 180

function Get-WincSftpText {
    param([string]$Path)
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
        return [System.Text.Encoding]::UTF8.GetString($bytes, 3, $bytes.Length - 3)
    }
    return [System.Text.Encoding]::UTF8.GetString($bytes)
}

function Get-WincSftpFullPath {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) {
        throw '路径为空。'
    }
    if (-not [System.IO.Path]::IsPathRooted($Path)) {
        $Path = Join-Path (Get-Location).Path $Path
    }
    return [System.IO.Path]::GetFullPath($Path)
}

function Test-WincSftpSameOrInside {
    param(
        [string]$Child,
        [string]$Parent,
        [switch]$AllowSame
    )
    $childFull = (Get-WincSftpFullPath $Child).TrimEnd('\', '/')
    $parentFull = (Get-WincSftpFullPath $Parent).TrimEnd('\', '/')
    if ($childFull.Equals($parentFull, [System.StringComparison]::OrdinalIgnoreCase)) {
        return [bool]$AllowSame
    }
    $prefix = $parentFull + [System.IO.Path]::DirectorySeparatorChar
    return $childFull.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)
}

function Get-WincSftpProperty {
    param(
        $Object,
        [string]$Name
    )
    if ($null -eq $Object) { return $null }
    $prop = $Object.PSObject.Properties[$Name]
    if ($null -eq $prop) { return $null }
    return $prop.Value
}

function Test-WincSftpHasProperty {
    param(
        $Object,
        [string]$Name
    )
    if ($null -eq $Object) { return $false }
    return $null -ne $Object.PSObject.Properties[$Name]
}

function ConvertTo-WincSftpUnixPath {
    param([string]$Path)
    if ($null -eq $Path) { return '' }
    return ($Path -replace '\\', '/')
}

function Join-WincSftpRemotePath {
    param(
        [string]$RemotePath,
        [string]$RelativePath
    )
    $base = ConvertTo-WincSftpUnixPath $RemotePath
    $rel = (ConvertTo-WincSftpUnixPath $RelativePath).TrimStart('/')
    if ([string]::IsNullOrWhiteSpace($base) -or $base -eq '/') {
        return '/' + $rel
    }
    $base = $base.TrimEnd('/')
    if ([string]::IsNullOrWhiteSpace($rel)) {
        return $base
    }
    return ($base + '/' + $rel)
}

function Get-WincSftpRelativeUnixPath {
    param(
        [string]$FilePath,
        [string]$BaseDir
    )
    $fileFull = Get-WincSftpFullPath $FilePath
    $baseFull = (Get-WincSftpFullPath $BaseDir).TrimEnd('\', '/')
    if (-not (Test-WincSftpSameOrInside -Child $fileFull -Parent $baseFull)) {
        throw '文件不在配置的本地基准目录内，已拒绝上传。'
    }
    $prefix = $baseFull + [System.IO.Path]::DirectorySeparatorChar
    $relative = $fileFull.Substring($prefix.Length)
    return (ConvertTo-WincSftpUnixPath $relative)
}

function Read-WincSftpConfig {
    param([string]$ProjectRoot)

    $root = Get-WincSftpFullPath $ProjectRoot
    if (-not (Test-Path -LiteralPath $root -PathType Container)) {
        throw '项目根目录不存在。'
    }

    $configPath = Join-Path $root '.vscode\sftp.json'
    if (-not (Test-Path -LiteralPath $configPath -PathType Leaf)) {
        throw '缺少配置文件 .vscode/sftp.json。'
    }

    $raw = Get-WincSftpText $configPath
    if ([string]::IsNullOrWhiteSpace($raw)) {
        throw '.vscode/sftp.json 是空文件，不是合法 JSON。'
    }

    $trimmed = $raw.TrimStart()
    if ($trimmed.StartsWith('[')) {
        throw '.vscode/sftp.json 是配置数组。第一期暂不支持多配置。'
    }

    try {
        $parsed = $raw | ConvertFrom-Json
    } catch {
        throw '.vscode/sftp.json 不是合法 JSON。'
    }

    if ($parsed -is [System.Array]) {
        throw '.vscode/sftp.json 是配置数组。第一期暂不支持多配置。'
    }
    if ($parsed -isnot [System.Management.Automation.PSCustomObject]) {
        throw '.vscode/sftp.json 必须是单个配置对象。'
    }
    if (Test-WincSftpHasProperty $parsed 'profiles') {
        throw '.vscode/sftp.json 含有 profiles。第一期暂不支持 profiles。'
    }

    $protocol = Get-WincSftpProperty $parsed 'protocol'
    if ($null -ne $protocol -and -not [string]::IsNullOrWhiteSpace([string]$protocol)) {
        if (-not ([string]$protocol).Equals('sftp', [System.StringComparison]::OrdinalIgnoreCase)) {
            throw '配置中的 protocol 不是 sftp，已拒绝上传。'
        }
    }

    $missing = New-Object System.Collections.Generic.List[string]
    foreach ($name in @('host', 'username', 'remotePath', 'password')) {
        $value = Get-WincSftpProperty $parsed $name
        if ($null -eq $value -or [string]::IsNullOrWhiteSpace([string]$value)) {
            [void]$missing.Add($name)
        }
    }
    if ($missing.Count -gt 0) {
        throw ('配置缺少字段：' + ($missing -join '、') + '。')
    }

    $portValue = Get-WincSftpProperty $parsed 'port'
    $port = 22
    if ($null -ne $portValue -and -not [string]::IsNullOrWhiteSpace([string]$portValue)) {
        $parsedPort = 0
        if (-not [int]::TryParse([string]$portValue, [ref]$parsedPort)) {
            throw '配置中的 port 不是有效端口号。'
        }
        if ($parsedPort -lt 1 -or $parsedPort -gt 65535) {
            throw '配置中的 port 超出有效范围。'
        }
        $port = $parsedPort
    }

    $hostName = [string](Get-WincSftpProperty $parsed 'host')
    $username = [string](Get-WincSftpProperty $parsed 'username')
    $remotePath = [string](Get-WincSftpProperty $parsed 'remotePath')
    $password = [string](Get-WincSftpProperty $parsed 'password')

    if ($hostName -match '[\s@]') {
        throw '配置中的 host 含有空格或 @，已拒绝上传。'
    }
    if ($username -match '[\s@]') {
        throw '配置中的 username 含有空格或 @，已拒绝上传。'
    }
    if ($remotePath -match '[\r\n"]') {
        throw '配置中的 remotePath 含有不支持的字符。'
    }

    $context = $null
    if (Test-WincSftpHasProperty $parsed 'context') {
        $contextValue = Get-WincSftpProperty $parsed 'context'
        if ($null -ne $contextValue -and -not [string]::IsNullOrWhiteSpace([string]$contextValue)) {
            $context = [string]$contextValue
        }
    }

    return [pscustomobject]@{
        Host       = $hostName.Trim()
        Port       = $port
        Username   = $username.Trim()
        Password   = $password
        RemotePath = $remotePath.Trim()
        Context    = $context
        ProjectRoot = $root
        ConfigPath = $configPath
    }
}

function Resolve-WincSftpLocalBase {
    param($Config)

    $root = $Config.ProjectRoot
    if ([string]::IsNullOrWhiteSpace($Config.Context)) {
        return $root
    }

    $context = [string]$Config.Context
    if ([System.IO.Path]::IsPathRooted($context)) {
        $base = Get-WincSftpFullPath $context
    } else {
        $base = Get-WincSftpFullPath (Join-Path $root $context)
    }

    if (-not (Test-WincSftpSameOrInside -Child $base -Parent $root -AllowSame)) {
        throw '配置中的 context 不在当前项目内，已拒绝上传。'
    }
    if (-not (Test-Path -LiteralPath $base -PathType Container)) {
        throw '配置中的 context 目录不存在。'
    }
    return $base
}

function Resolve-WincSftpUploadTarget {
    param(
        [string]$ProjectRoot,
        [string]$FilePath
    )

    if ([string]::IsNullOrWhiteSpace($FilePath)) {
        throw '没有指定要上传的文件。'
    }

    $config = Read-WincSftpConfig -ProjectRoot $ProjectRoot
    $fileFull = Get-WincSftpFullPath $FilePath

    if (-not (Test-Path -LiteralPath $fileFull)) {
        throw '要上传的文件不存在。'
    }
    if (Test-Path -LiteralPath $fileFull -PathType Container) {
        throw '第一期只上传单个文件，不能上传文件夹。'
    }

    $base = Resolve-WincSftpLocalBase -Config $config
    $relative = Get-WincSftpRelativeUnixPath -FilePath $fileFull -BaseDir $base
    $remote = Join-WincSftpRemotePath -RemotePath $config.RemotePath -RelativePath $relative

    return [pscustomobject]@{
        Config     = $config
        LocalFile  = $fileFull
        LocalBase  = $base
        Relative   = $relative
        RemotePath = $remote
    }
}

function Find-WincSftpTool {
    param(
        [string]$Name,
        [string[]]$ExtraPaths
    )

    $command = Get-Command $Name -ErrorAction SilentlyContinue
    if ($command -and $command.Source -and (Test-Path -LiteralPath $command.Source -PathType Leaf)) {
        return $command.Source
    }

    $defaults = @("C:\Program Files\PuTTY\$Name")
    if (-not [string]::IsNullOrWhiteSpace(${env:ProgramFiles})) {
        $defaults = @((Join-Path ${env:ProgramFiles} "PuTTY\$Name")) + $defaults
    }
    if (-not [string]::IsNullOrWhiteSpace(${env:ProgramFiles(x86)})) {
        $defaults += (Join-Path ${env:ProgramFiles(x86)} "PuTTY\$Name")
    }
    $candidates = @()
    if ($ExtraPaths) { $candidates += $ExtraPaths }
    $candidates += $defaults

    foreach ($candidate in $candidates) {
        if ([string]::IsNullOrWhiteSpace($candidate)) { continue }
        if (Test-Path -LiteralPath $candidate -PathType Leaf) {
            return (Get-WincSftpFullPath $candidate)
        }
    }
    return $null
}

function Find-WincSftpPscp {
    param([string[]]$ExtraPaths)
    return Find-WincSftpTool -Name 'pscp.exe' -ExtraPaths $ExtraPaths
}

function Find-WincSftpPsftp {
    param(
        [string]$PscpPath,
        [string[]]$ExtraPaths
    )
    if ($PscpPath) {
        $sibling = Join-Path (Split-Path -Parent $PscpPath) 'psftp.exe'
        if (Test-Path -LiteralPath $sibling -PathType Leaf) {
            return $sibling
        }
    }
    return Find-WincSftpTool -Name 'psftp.exe' -ExtraPaths $ExtraPaths
}

function Protect-WincSftpText {
    param(
        [string]$Text,
        [string]$Password
    )
    if ([string]::IsNullOrEmpty($Text)) { return '' }
    if ([string]::IsNullOrEmpty($Password)) { return $Text }
    return $Text.Replace($Password, '***')
}

function New-WincSftpPasswordFile {
    param([string]$Password)

    $path = Join-Path ([System.IO.Path]::GetTempPath()) ('winc-sftp-' + [guid]::NewGuid().ToString('N') + '.pw')
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($path, $Password + [Environment]::NewLine, $utf8)
    try {
        $acl = Get-Acl -LiteralPath $path
        $acl.SetAccessRuleProtection($true, $false)
        $rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
            [System.Security.Principal.WindowsIdentity]::GetCurrent().Name,
            'FullControl',
            'Allow'
        )
        $acl.AddAccessRule($rule)
        Set-Acl -LiteralPath $path -AclObject $acl
    } catch {
        # 权限收紧失败时仍继续，上传结束后会删除临时文件。
    }
    return $path
}

function Remove-WincSftpPasswordFile {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return }
    if (Test-Path -LiteralPath $Path) {
        Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    }
}

function Format-WincSftpHostTarget {
    param(
        [string]$Username,
        [string]$HostName
    )
    $hostPart = $HostName
    if ($HostName.Contains(':') -and -not $HostName.StartsWith('[')) {
        $hostPart = '[' + $HostName + ']'
    }
    return ($Username + '@' + $hostPart)
}

function ConvertTo-WincSftpWindowsArgument {
    param([string]$Argument)
    if ($null -eq $Argument) { return '""' }
    if ($Argument -notmatch '[\s"]') { return $Argument }
    $escaped = $Argument -replace '(\\*)"', '$1$1\"'
    $escaped = $escaped -replace '(\\+)$', '$1$1'
    return '"' + $escaped + '"'
}

function Invoke-WincSftpProcess {
    param(
        [string]$FilePath,
        [string[]]$ArgumentList,
        [string]$Password,
        [int]$TimeoutSeconds = 0,
        [string]$StandardInput
    )

    if ($null -ne $script:WincSftpProcessHandler) {
        return & $script:WincSftpProcessHandler $FilePath $ArgumentList $Password $TimeoutSeconds $StandardInput
    }

    if ($TimeoutSeconds -le 0) {
        $TimeoutSeconds = [int]$script:WincSftpUploadTimeoutSeconds
        if ($TimeoutSeconds -le 0) { $TimeoutSeconds = 180 }
    }

    $quoted = foreach ($arg in $ArgumentList) {
        ConvertTo-WincSftpWindowsArgument $arg
    }
    $start = New-Object System.Diagnostics.ProcessStartInfo
    $start.FileName = $FilePath
    $start.Arguments = ($quoted -join ' ')
    $start.UseShellExecute = $false
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.RedirectStandardInput = -not [string]::IsNullOrEmpty($StandardInput)
    $start.CreateNoWindow = $true
    $process = New-Object System.Diagnostics.Process
    $process.StartInfo = $start
    [void]$process.Start()
    if (-not [string]::IsNullOrEmpty($StandardInput)) {
        $process.StandardInput.Write($StandardInput)
        $process.StandardInput.Close()
    }
    $stdoutTask = $process.StandardOutput.ReadToEndAsync()
    $stderrTask = $process.StandardError.ReadToEndAsync()
    if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
        try { $process.Kill() } catch { }
        try { $process.WaitForExit() } catch { }
        throw '连接服务器超时。'
    }
    $stdout = $stdoutTask.Result
    $stderr = $stderrTask.Result
    $combined = (($stdout, $stderr) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) -join [Environment]::NewLine
    return [pscustomobject]@{
        ExitCode = $process.ExitCode
        Output   = (Protect-WincSftpText -Text $combined -Password $Password)
    }
}

function Test-WincSftpHostKeyMismatch {
    param([string]$Output)
    if ([string]::IsNullOrWhiteSpace($Output)) { return $false }
    return $Output -match '(?i)POTENTIAL SECURITY BREACH|does not match the one PuTTY has|host key did not match'
}

function Test-WincSftpHostKeyFailure {
    param([string]$Output)
    if ([string]::IsNullOrWhiteSpace($Output)) { return $false }
    if (Test-WincSftpHostKeyMismatch $Output) { return $true }
    return $Output -match '(?i)host key is not cached|host key not in manually configured|Host key did not appear|cannot confirm a host key in batch mode'
}

function Test-WincSftpMissingRemotePath {
    param([string]$Output)
    if ([string]::IsNullOrWhiteSpace($Output)) { return $false }
    return $Output -match '(?i)no such file|not found|cannot open|unable to open|no such directory'
}

function Get-WincSftpRemoteParent {
    param([string]$RemoteFile)
    $unix = ConvertTo-WincSftpUnixPath $RemoteFile
    $index = $unix.LastIndexOf('/')
    if ($index -le 0) {
        if ($unix.StartsWith('/')) { return '/' }
        return ''
    }
    return $unix.Substring(0, $index)
}

function Get-WincSftpRemoteAncestors {
    param([string]$RemoteDir)
    $unix = (ConvertTo-WincSftpUnixPath $RemoteDir).TrimEnd('/')
    if ([string]::IsNullOrWhiteSpace($unix) -or $unix -eq '/') {
        return @()
    }
    $parts = $unix.TrimStart('/').Split('/') | Where-Object { $_ -ne '' }
    $current = ''
    $result = New-Object System.Collections.Generic.List[string]
    $absolute = $unix.StartsWith('/')
    foreach ($part in $parts) {
        if ($absolute) {
            $current = $current + '/' + $part
        } elseif ([string]::IsNullOrEmpty($current)) {
            $current = $part
        } else {
            $current = $current + '/' + $part
        }
        [void]$result.Add($current)
    }
    return $result
}

function New-WincSftpRemoteDirectories {
    param(
        $Target,
        [string]$PsftpPath,
        [string]$PasswordFile,
        [switch]$AcceptHostKeyOnce
    )

    $parent = Get-WincSftpRemoteParent -RemoteFile $Target.RemotePath
    $dirs = @(Get-WincSftpRemoteAncestors -RemoteDir $parent)
    if ($dirs.Count -eq 0) {
        return [pscustomobject]@{ Ok = $true; HostKeyFailure = $false; HostKeyMismatch = $false; Output = '' }
    }

    $batch = Join-Path ([System.IO.Path]::GetTempPath()) ('winc-sftp-mkdir-' + [guid]::NewGuid().ToString('N') + '.txt')
    try {
        $lines = New-Object System.Collections.Generic.List[string]
        foreach ($dir in $dirs) {
            if ($dir -match '["\r\n]') {
                return [pscustomobject]@{ Ok = $false; HostKeyFailure = $false; Output = '远程目录路径含有不支持的字符。' }
            }
            [void]$lines.Add(('mkdir "' + $dir + '"'))
        }
        [void]$lines.Add('bye')
        $utf8 = New-Object System.Text.UTF8Encoding $false
        [System.IO.File]::WriteAllLines($batch, $lines.ToArray(), $utf8)

        $hostTarget = Format-WincSftpHostTarget -Username $Target.Config.Username -HostName $Target.Config.Host
        $args = @(
            '-batch',
            '-be',
            '-P', [string]$Target.Config.Port,
            '-pwfile', $PasswordFile,
            '-b', $batch,
            $hostTarget
        )
        $result = Invoke-WincSftpProcess -FilePath $PsftpPath -ArgumentList $args -Password $Target.Config.Password -TimeoutSeconds $script:WincSftpUploadTimeoutSeconds
        if (Test-WincSftpHostKeyMismatch $result.Output) {
            return [pscustomobject]@{
                Ok = $false
                HostKeyFailure = $true
                HostKeyMismatch = $true
                Output = $result.Output
            }
        }
        if (Test-WincSftpHostKeyFailure $result.Output) {
            return [pscustomobject]@{
                Ok = $false
                HostKeyFailure = $true
                HostKeyMismatch = $false
                Output = '主机指纹尚未被 PuTTY 信任，已取消上传。'
            }
        }
        return [pscustomobject]@{ Ok = $true; HostKeyFailure = $false; HostKeyMismatch = $false; Output = $result.Output }
    } finally {
        Remove-Item -LiteralPath $batch -Force -ErrorAction SilentlyContinue
    }
}

function Invoke-WincSftpPscpUpload {
    param(
        $Target,
        [string]$PscpPath,
        [string]$PasswordFile,
        [switch]$AcceptHostKeyOnce
    )

    $hostTarget = Format-WincSftpHostTarget -Username $Target.Config.Username -HostName $Target.Config.Host
    $remoteSpec = $hostTarget + ':' + $Target.RemotePath
    $args = @(
        '-batch',
        '-sftp',
        '-P', [string]$Target.Config.Port,
        '-pwfile', $PasswordFile,
        $Target.LocalFile,
        $remoteSpec
    )
    return Invoke-WincSftpProcess -FilePath $PscpPath -ArgumentList $args -Password $Target.Config.Password -TimeoutSeconds $script:WincSftpUploadTimeoutSeconds
}

function Invoke-WincSftpUpload {
    param(
        [string]$ProjectRoot,
        [string]$FilePath,
        [string]$PscpPath,
        [string]$PsftpPath
    )

    $target = Resolve-WincSftpUploadTarget -ProjectRoot $ProjectRoot -FilePath $FilePath

    if ([string]::IsNullOrWhiteSpace($PscpPath)) {
        $PscpPath = Find-WincSftpPscp
    }
    if ([string]::IsNullOrWhiteSpace($PscpPath) -or -not (Test-Path -LiteralPath $PscpPath -PathType Leaf)) {
        throw '找不到 pscp.exe。请安装 PuTTY，或确认存在 C:\Program Files\PuTTY\pscp.exe。'
    }

    $passwordFile = $null
    try {
        $trust = Assert-WincSftpHostKeyTrusted -HostName $target.Config.Host -Port $target.Config.Port -Username $target.Config.Username -PscpPath $PscpPath
        $acceptOnce = [bool]$trust.AcceptHostKeyOnce
        $passwordFile = New-WincSftpPasswordFile -Password $target.Config.Password
        $upload = Invoke-WincSftpPscpUpload -Target $target -PscpPath $PscpPath -PasswordFile $passwordFile -AcceptHostKeyOnce:$acceptOnce
        if ($upload.ExitCode -eq 0) {
            return [pscustomobject]@{
                Ok         = $true
                Message    = ('上传成功：' + $target.Relative + ' -> ' + $target.RemotePath)
                RemotePath = $target.RemotePath
            }
        }

        if (Test-WincSftpHostKeyFailure $upload.Output) {
            $trust = Assert-WincSftpHostKeyTrusted -HostName $target.Config.Host -Port $target.Config.Port -Username $target.Config.Username -PscpPath $PscpPath -VerifyLive
            $acceptOnce = [bool]$trust.AcceptHostKeyOnce
            $upload = Invoke-WincSftpPscpUpload -Target $target -PscpPath $PscpPath -PasswordFile $passwordFile -AcceptHostKeyOnce:$acceptOnce
            if ($upload.ExitCode -eq 0) {
                return [pscustomobject]@{
                    Ok         = $true
                    Message    = ('上传成功：' + $target.Relative + ' -> ' + $target.RemotePath)
                    RemotePath = $target.RemotePath
                }
            }
            if (Test-WincSftpHostKeyMismatch $upload.Output) {
                throw '主机指纹仍与已保存记录不一致，已取消上传。'
            }
            if (Test-WincSftpHostKeyFailure $upload.Output) {
                throw '主机指纹尚未被 PuTTY 信任，已取消上传。'
            }
        }

        $created = $false
        if (Test-WincSftpMissingRemotePath $upload.Output) {
            if ([string]::IsNullOrWhiteSpace($PsftpPath)) {
                $PsftpPath = Find-WincSftpPsftp -PscpPath $PscpPath
            }
            if ([string]::IsNullOrWhiteSpace($PsftpPath) -or -not (Test-Path -LiteralPath $PsftpPath -PathType Leaf)) {
                throw ('远程父目录可能不存在，并且找不到 psftp.exe，无法创建目录。' + [Environment]::NewLine + $upload.Output)
            }
            $mkdir = New-WincSftpRemoteDirectories -Target $target -PsftpPath $PsftpPath -PasswordFile $passwordFile -AcceptHostKeyOnce:$acceptOnce
            if ($mkdir.HostKeyFailure) {
                $mkdirMismatch = $false
                if ($mkdir.PSObject.Properties['HostKeyMismatch']) {
                    $mkdirMismatch = [bool]$mkdir.HostKeyMismatch
                }
                if ($mkdirMismatch) {
                    $trust = Assert-WincSftpHostKeyTrusted -HostName $target.Config.Host -Port $target.Config.Port -Username $target.Config.Username -PscpPath $PscpPath -VerifyLive
                    $acceptOnce = [bool]$trust.AcceptHostKeyOnce
                    $mkdir = New-WincSftpRemoteDirectories -Target $target -PsftpPath $PsftpPath -PasswordFile $passwordFile -AcceptHostKeyOnce:$acceptOnce
                }
            }
            if ($mkdir.HostKeyFailure) {
                $mkdirMismatch = $false
                if ($mkdir.PSObject.Properties['HostKeyMismatch']) {
                    $mkdirMismatch = [bool]$mkdir.HostKeyMismatch
                }
                if ($mkdirMismatch) {
                    throw '主机指纹仍与已保存记录不一致，已取消上传。'
                }
                throw $mkdir.Output
            }
            $created = $true
            $upload = Invoke-WincSftpPscpUpload -Target $target -PscpPath $PscpPath -PasswordFile $passwordFile -AcceptHostKeyOnce:$acceptOnce
            if ($upload.ExitCode -eq 0) {
                return [pscustomobject]@{
                    Ok         = $true
                    Message    = ('上传成功：' + $target.Relative + ' -> ' + $target.RemotePath)
                    RemotePath = $target.RemotePath
                }
            }
            if (Test-WincSftpHostKeyFailure $upload.Output) {
                $trust = Assert-WincSftpHostKeyTrusted -HostName $target.Config.Host -Port $target.Config.Port -Username $target.Config.Username -PscpPath $PscpPath -VerifyLive
                $acceptOnce = [bool]$trust.AcceptHostKeyOnce
                $upload = Invoke-WincSftpPscpUpload -Target $target -PscpPath $PscpPath -PasswordFile $passwordFile -AcceptHostKeyOnce:$acceptOnce
                if ($upload.ExitCode -eq 0) {
                    return [pscustomobject]@{
                        Ok         = $true
                        Message    = ('上传成功：' + $target.Relative + ' -> ' + $target.RemotePath)
                        RemotePath = $target.RemotePath
                    }
                }
                if (Test-WincSftpHostKeyMismatch $upload.Output) {
                    throw '主机指纹仍与已保存记录不一致，已取消上传。'
                }
                if (Test-WincSftpHostKeyFailure $upload.Output) {
                    throw '主机指纹尚未被 PuTTY 信任，已取消上传。'
                }
            }
        }

        $reason = '上传失败。'
        if ($upload.Output -match '(?i)access denied|authentication fail|password') {
            $reason = '上传失败：认证未通过。'
        } elseif ($upload.Output -match '(?i)network error|connection refused|timed out|host does not exist|unable to resolve') {
            $reason = '上传失败：无法连接服务器。'
        } elseif ($created) {
            $reason = '已尝试创建远程目录，但上传仍然失败。'
        }
        $detail = $upload.Output
        if ([string]::IsNullOrWhiteSpace($detail)) {
            throw $reason
        }
        throw ($reason + [Environment]::NewLine + $detail)
    } finally {
        Remove-WincSftpPasswordFile -Path $passwordFile
    }
}
