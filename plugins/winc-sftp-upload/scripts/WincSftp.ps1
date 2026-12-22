# Winc SFTP：读取配置、计算远程路径、调用 pscp 上传。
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
$script:WincSftpLiveLog = $false
$script:WincSftpLiveCapture = $null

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
        [string]$BaseDir,
        [switch]$AllowSame,
        [string]$OutsideMessage = '文件不在配置的本地基准目录内，已拒绝上传。'
    )
    $fileFull = (Get-WincSftpFullPath $FilePath).TrimEnd('\', '/')
    $baseFull = (Get-WincSftpFullPath $BaseDir).TrimEnd('\', '/')
    if ($AllowSame -and $fileFull.Equals($baseFull, [System.StringComparison]::OrdinalIgnoreCase)) {
        return ''
    }
    if (-not (Test-WincSftpSameOrInside -Child $fileFull -Parent $baseFull)) {
        throw $OutsideMessage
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

    $ignorePatterns = @(Get-WincSftpConfigIgnorePatterns -ConfigObject $parsed -ProjectRoot $root)

    return [pscustomobject]@{
        Host       = $hostName.Trim()
        Port       = $port
        Username   = $username.Trim()
        Password   = $password
        RemotePath = $remotePath.Trim()
        Context    = $context
        ProjectRoot = $root
        ConfigPath = $configPath
        IgnorePatterns = $ignorePatterns
    }
}

function ConvertTo-WincSftpIgnorePatternList {
    param($Value)

    $list = New-Object System.Collections.Generic.List[string]
    if ($null -eq $Value) {
        return @()
    }
    if ($Value -is [string]) {
        if (-not [string]::IsNullOrWhiteSpace($Value)) {
            [void]$list.Add($Value)
        }
        return $list.ToArray()
    }
    foreach ($item in @($Value)) {
        if ($null -eq $item) { continue }
        if ($item -isnot [string]) {
            throw '配置中的 ignore 必须是字符串列表。'
        }
        [void]$list.Add([string]$item)
    }
    return $list.ToArray()
}

function Resolve-WincSftpIgnoreFilePath {
    param(
        [string]$ProjectRoot,
        [string]$IgnoreFile
    )

    $raw = $IgnoreFile.Trim()
    if ([string]::IsNullOrWhiteSpace($raw)) {
        return $null
    }

    $candidates = New-Object System.Collections.Generic.List[string]
    if ([System.IO.Path]::IsPathRooted($raw)) {
        [void]$candidates.Add((Get-WincSftpFullPath $raw))
        $trimmed = $raw.TrimStart('/', '\')
        if (-not [string]::IsNullOrWhiteSpace($trimmed) -and $trimmed -ne $raw) {
            [void]$candidates.Add((Get-WincSftpFullPath (Join-Path $ProjectRoot $trimmed)))
        }
    } else {
        [void]$candidates.Add((Get-WincSftpFullPath (Join-Path $ProjectRoot $raw)))
    }

    foreach ($candidate in $candidates) {
        if (Test-Path -LiteralPath $candidate -PathType Leaf) {
            return $candidate
        }
    }
    return $null
}

function Get-WincSftpConfigIgnorePatterns {
    param(
        $ConfigObject,
        [string]$ProjectRoot
    )

    $patterns = New-Object System.Collections.Generic.List[string]
    if (Test-WincSftpHasProperty $ConfigObject 'ignore') {
        foreach ($item in @(ConvertTo-WincSftpIgnorePatternList (Get-WincSftpProperty $ConfigObject 'ignore'))) {
            [void]$patterns.Add($item)
        }
    }

    if (-not (Test-WincSftpHasProperty $ConfigObject 'ignoreFile')) {
        return $patterns.ToArray()
    }

    $ignoreFileValue = Get-WincSftpProperty $ConfigObject 'ignoreFile'
    if ($null -eq $ignoreFileValue -or [string]::IsNullOrWhiteSpace([string]$ignoreFileValue)) {
        return $patterns.ToArray()
    }

    $ignorePath = Resolve-WincSftpIgnoreFilePath -ProjectRoot $ProjectRoot -IgnoreFile ([string]$ignoreFileValue)
    if ([string]::IsNullOrWhiteSpace($ignorePath)) {
        return $patterns.ToArray()
    }

    $text = Get-WincSftpText $ignorePath
    foreach ($line in @($text -split '\r?\n')) {
        [void]$patterns.Add([string]$line)
    }
    return $patterns.ToArray()
}

function ConvertTo-WincSftpGitIgnoreRule {
    param([string]$Pattern)

    if ($null -eq $Pattern) { return $null }
    $raw = $Pattern.TrimEnd()
    if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
    if ($raw.StartsWith('#')) { return $null }

    $negate = $false
    if ($raw.StartsWith('!')) {
        $negate = $true
        $raw = $raw.Substring(1)
        if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
    } elseif ($raw.StartsWith('\#') -or $raw.StartsWith('\!')) {
        $raw = $raw.Substring(1)
    }

    $directoryOnly = $false
    if ($raw.EndsWith('/')) {
        $directoryOnly = $true
        $raw = $raw.TrimEnd('/')
        if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
    }

    $anchored = $false
    if ($raw.StartsWith('/')) {
        $anchored = $true
        $raw = $raw.TrimStart('/')
    }
    if ($raw.Contains('/')) {
        $anchored = $true
    }
    if ([string]::IsNullOrWhiteSpace($raw)) { return $null }

    $regex = ConvertTo-WincSftpGitIgnoreRegex -Glob $raw -Anchored:$anchored
    return [pscustomobject]@{
        Negate        = $negate
        DirectoryOnly = $directoryOnly
        Regex         = $regex
    }
}

function ConvertTo-WincSftpGitIgnoreRegex {
    param(
        [string]$Glob,
        [switch]$Anchored
    )

    $sb = New-Object System.Text.StringBuilder
    if ($Anchored) {
        [void]$sb.Append('^')
    } else {
        [void]$sb.Append('^(?:.*/)?')
    }

    $i = 0
    $chars = $Glob.ToCharArray()
    while ($i -lt $chars.Length) {
        $ch = $chars[$i]
        if ($ch -eq [char]'*') {
            $doubleStar = (($i + 1) -lt $chars.Length -and $chars[$i + 1] -eq [char]'*')
            if ($doubleStar) {
                $i += 2
                $atSlash = ($i -lt $chars.Length -and $chars[$i] -eq [char]'/')
                if ($atSlash) {
                    [void]$sb.Append('(?:.*/)?')
                    $i++
                } else {
                    [void]$sb.Append('.*')
                }
                continue
            }
            [void]$sb.Append('[^/]*')
            $i++
            continue
        }
        if ($ch -eq [char]'?') {
            [void]$sb.Append('[^/]')
            $i++
            continue
        }
        if ($ch -eq [char]'[') {
            $end = $Glob.IndexOf(']', $i + 1)
            if ($end -gt $i) {
                [void]$sb.Append($Glob.Substring($i, $end - $i + 1))
                $i = $end + 1
                continue
            }
        }
        if ($ch -eq [char]'.' -or $ch -eq [char]'(' -or $ch -eq [char]')' -or $ch -eq [char]'+' -or $ch -eq [char]'|' -or $ch -eq [char]'^' -or $ch -eq [char]'$' -or $ch -eq [char]'{' -or $ch -eq [char]'}' -or $ch -eq [char]'\' ) {
            [void]$sb.Append('\')
        }
        [void]$sb.Append($ch)
        $i++
    }
    [void]$sb.Append('$')
    return $sb.ToString()
}

function Test-WincSftpIgnoreRuleMatch {
    param(
        [string]$RelativeUnix,
        [bool]$IsDirectory,
        $Rule
    )

    if ($null -eq $Rule) { return $false }
    if ($Rule.DirectoryOnly -and -not $IsDirectory) { return $false }
    $path = (ConvertTo-WincSftpUnixPath $RelativeUnix).Trim('/')
    if ([string]::IsNullOrWhiteSpace($path)) { return $false }
    return [regex]::IsMatch($path, [string]$Rule.Regex)
}

function Test-WincSftpIgnoredRelativePath {
    param(
        [string]$RelativeUnix,
        [bool]$IsDirectory,
        $Patterns
    )

    $rules = New-Object System.Collections.Generic.List[object]
    foreach ($pattern in @($Patterns)) {
        $rule = ConvertTo-WincSftpGitIgnoreRule -Pattern ([string]$pattern)
        if ($null -ne $rule) {
            [void]$rules.Add($rule)
        }
    }
    if ($rules.Count -eq 0) { return $false }

    $path = (ConvertTo-WincSftpUnixPath $RelativeUnix).Trim('/')
    if ([string]::IsNullOrWhiteSpace($path)) { return $false }

    $parts = @($path.Split('/') | Where-Object { $_ -ne '' })
    $current = ''
    for ($i = 0; $i -lt $parts.Count; $i++) {
        if ([string]::IsNullOrEmpty($current)) {
            $current = $parts[$i]
        } else {
            $current = $current + '/' + $parts[$i]
        }
        $partIsDir = $IsDirectory -or ($i -lt ($parts.Count - 1))
        $ignored = $false
        $matched = $false
        foreach ($rule in $rules) {
            if (Test-WincSftpIgnoreRuleMatch -RelativeUnix $current -IsDirectory $partIsDir -Rule $rule) {
                $matched = $true
                $ignored = -not [bool]$rule.Negate
            }
        }
        if ($matched -and $ignored) {
            return $true
        }
    }
    return $false
}

function Test-WincSftpIgnoredLocalPath {
    param(
        [string]$LocalPath,
        [string]$LocalBase,
        [bool]$IsDirectory,
        $Patterns
    )

    if ($null -eq $Patterns -or @($Patterns).Count -eq 0) {
        return $false
    }
    $relative = Get-WincSftpRelativeUnixPath -FilePath $LocalPath -BaseDir $LocalBase -AllowSame -OutsideMessage '路径不在配置的本地基准目录内，已拒绝上传。'
    return Test-WincSftpIgnoredRelativePath -RelativeUnix $relative -IsDirectory $IsDirectory -Patterns $Patterns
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
        throw '这个命令只上传单个文件，不能上传文件夹。'
    }
    if (Test-WincSftpSamePath -Left $fileFull -Right $config.ConfigPath) {
        throw '拒绝上传 .vscode/sftp.json，避免把密码传到服务器。'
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

function Enable-WincSftpLiveLog {
    $script:WincSftpLiveLog = $true
}

function Write-WincSftpLiveLine {
    param(
        [string]$Message,
        [string]$Password = ''
    )
    if (-not $script:WincSftpLiveLog) { return }
    $text = Protect-WincSftpText -Text $Message -Password $Password
    if ([string]::IsNullOrWhiteSpace($text)) { return }
    if ($null -ne $script:WincSftpLiveCapture) {
        [void]$script:WincSftpLiveCapture.Add($text)
    }
    # 过程行写到标准错误并立刻刷新。Winc 0.3.978 的后台记录只在运行途中写入以换行结束的行；
    # 成功通知只取标准输出，因此这里不写标准输出。
    try { [Console]::Error.WriteLine($text) } catch { }
    try { [Console]::Error.Flush() } catch { }
}

function New-WincSftpPscpProgressState {
    return @{
        Pending     = ''
        LastLine    = ''
        LastPercent = ''
    }
}

function Test-WincSftpPscpStatsLine {
    param([string]$Line)
    if ([string]::IsNullOrWhiteSpace($Line)) { return $false }
    return ($Line -match '\|') -and ($Line -match '(\d+)\s*%\s*$')
}

function Add-WincSftpPscpProgressChunk {
    param(
        [hashtable]$State,
        [string]$Chunk,
        [switch]$Flush
    )

    $lines = New-Object System.Collections.Generic.List[string]
    if ($null -eq $State) { return @() }
    if ($null -eq $Chunk) { $Chunk = '' }
    $State.Pending = [string]$State.Pending + $Chunk

    while ($true) {
        $pending = [string]$State.Pending
        $cr = $pending.IndexOf([char]13)
        $lf = $pending.IndexOf([char]10)
        if ($cr -lt 0 -and $lf -lt 0) { break }
        if ($lf -ge 0 -and ($cr -lt 0 -or $lf -lt $cr)) {
            $piece = $pending.Substring(0, $lf)
            $State.Pending = $pending.Substring($lf + 1)
        } else {
            $piece = $pending.Substring(0, $cr)
            $rest = $pending.Substring($cr + 1)
            if ($rest.StartsWith([string][char]10)) {
                $rest = $rest.Substring(1)
            }
            $State.Pending = $rest
        }
        $piece = $piece.Trim()
        if ([string]::IsNullOrWhiteSpace($piece)) { continue }
        if (-not (Test-WincSftpPscpStatsLine $piece)) { continue }
        $percent = ''
        if ($piece -match '(\d+)\s*%\s*$') {
            $percent = $Matches[1]
        }
        if ($piece -eq [string]$State.LastLine) { continue }
        if ($percent -ne '' -and $percent -eq [string]$State.LastPercent) { continue }
        $State.LastLine = $piece
        $State.LastPercent = $percent
        [void]$lines.Add($piece)
    }

    if ($Flush) {
        $tail = ([string]$State.Pending).Trim()
        $State.Pending = ''
        if ((Test-WincSftpPscpStatsLine $tail) -and ($tail -ne [string]$State.LastLine)) {
            $State.LastLine = $tail
            if ($tail -match '(\d+)\s*%\s*$') {
                $State.LastPercent = $Matches[1]
            }
            [void]$lines.Add($tail)
        }
    }

    return $lines.ToArray()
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

function New-WincSftpProcessPipe {
    param(
        [System.IO.Stream]$Stream,
        [System.Text.Encoding]$Encoding
    )
    return @{
        Stream  = $Stream
        Buffer  = New-Object byte[] 4096
        Task    = $null
        Eof     = $false
        Decoder = $Encoding.GetDecoder()
        Chars   = New-Object char[] 8192
        Raw     = New-Object System.IO.MemoryStream
    }
}

function Read-WincSftpProcessPipe {
    param($Pipe)

    if ($Pipe.Eof) { return $null }
    if ($null -eq $Pipe.Task) {
        $Pipe.Task = $Pipe.Stream.ReadAsync($Pipe.Buffer, 0, $Pipe.Buffer.Length)
    }
    if (-not $Pipe.Task.Wait(20)) {
        return $null
    }
    $count = [int]$Pipe.Task.Result
    $Pipe.Task = $null
    if ($count -le 0) {
        $Pipe.Eof = $true
        $flushed = $Pipe.Decoder.GetChars([byte[]]@(), 0, 0, $Pipe.Chars, 0, $true)
        if ($flushed -le 0) { return '' }
        return (New-Object string ($Pipe.Chars, 0, $flushed))
    }
    $Pipe.Raw.Write($Pipe.Buffer, 0, $count)
    $decoded = $Pipe.Decoder.GetChars($Pipe.Buffer, 0, $count, $Pipe.Chars, 0, $false)
    if ($decoded -le 0) { return '' }
    return (New-Object string ($Pipe.Chars, 0, $decoded))
}

function Get-WincSftpProcessPipeText {
    param(
        $Pipe,
        [System.Text.Encoding]$Encoding
    )
    if ($null -eq $Pipe -or $Pipe.Raw.Length -le 0) { return '' }
    return $Encoding.GetString($Pipe.Raw.ToArray())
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
    $encoding = [System.Text.Encoding]::Default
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

    $stdoutPipe = New-WincSftpProcessPipe -Stream $process.StandardOutput.BaseStream -Encoding $encoding
    $stderrPipe = New-WincSftpProcessPipe -Stream $process.StandardError.BaseStream -Encoding $encoding
    $stdoutProgress = New-WincSftpPscpProgressState
    $stderrProgress = New-WincSftpPscpProgressState
    $deadline = [datetime]::UtcNow.AddSeconds($TimeoutSeconds)
    $timedOut = $false

    while ($true) {
        $got = $false
        $stdoutChunk = Read-WincSftpProcessPipe $stdoutPipe
        if ($null -ne $stdoutChunk) {
            $got = $true
            if ($script:WincSftpLiveLog -and $stdoutChunk.Length -gt 0) {
                foreach ($stat in @(Add-WincSftpPscpProgressChunk -State $stdoutProgress -Chunk $stdoutChunk)) {
                    Write-WincSftpLiveLine -Message ('上传进度：' + (Protect-WincSftpText -Text $stat -Password $Password)) -Password $Password
                }
            }
        }
        $stderrChunk = Read-WincSftpProcessPipe $stderrPipe
        if ($null -ne $stderrChunk) {
            $got = $true
            if ($script:WincSftpLiveLog -and $stderrChunk.Length -gt 0) {
                foreach ($stat in @(Add-WincSftpPscpProgressChunk -State $stderrProgress -Chunk $stderrChunk)) {
                    Write-WincSftpLiveLine -Message ('上传进度：' + (Protect-WincSftpText -Text $stat -Password $Password)) -Password $Password
                }
            }
        }

        if ($process.HasExited -and $stdoutPipe.Eof -and $stderrPipe.Eof) {
            break
        }
        if (-not $timedOut -and -not $process.HasExited -and [datetime]::UtcNow -ge $deadline) {
            try { $process.Kill() } catch { }
            $timedOut = $true
        }
        if (-not $got) {
            Start-Sleep -Milliseconds 20
        }
    }

    if ($script:WincSftpLiveLog) {
        foreach ($stat in @(Add-WincSftpPscpProgressChunk -State $stdoutProgress -Chunk '' -Flush)) {
            Write-WincSftpLiveLine -Message ('上传进度：' + (Protect-WincSftpText -Text $stat -Password $Password)) -Password $Password
        }
        foreach ($stat in @(Add-WincSftpPscpProgressChunk -State $stderrProgress -Chunk '' -Flush)) {
            Write-WincSftpLiveLine -Message ('上传进度：' + (Protect-WincSftpText -Text $stat -Password $Password)) -Password $Password
        }
    }

    if ($timedOut) {
        throw '连接服务器超时。'
    }

    try { [void]$process.WaitForExit(1000) } catch { }
    $stdout = Get-WincSftpProcessPipeText -Pipe $stdoutPipe -Encoding $encoding
    $stderr = Get-WincSftpProcessPipeText -Pipe $stderrPipe -Encoding $encoding
    $combined = (($stdout, $stderr) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) -join [Environment]::NewLine
    $exitCode = 1
    try { $exitCode = $process.ExitCode } catch { $exitCode = 1 }
    return [pscustomobject]@{
        ExitCode = $exitCode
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

function Invoke-WincSftpResolvedUpload {
    param(
        $Target,
        [string]$PscpPath,
        [string]$PsftpPath,
        [string]$PasswordFile,
        [switch]$AcceptHostKeyOnce
    )

    $acceptOnce = [bool]$AcceptHostKeyOnce
    $upload = Invoke-WincSftpPscpUpload -Target $Target -PscpPath $PscpPath -PasswordFile $PasswordFile -AcceptHostKeyOnce:$acceptOnce
    if ($upload.ExitCode -eq 0) {
        return [pscustomobject]@{
            Ok         = $true
            Message    = ('上传成功：' + $Target.Relative + ' -> ' + $Target.RemotePath)
            Relative   = $Target.Relative
            RemotePath = $Target.RemotePath
        }
    }

    if (Test-WincSftpHostKeyFailure $upload.Output) {
        $trust = Assert-WincSftpHostKeyTrusted -HostName $Target.Config.Host -Port $Target.Config.Port -Username $Target.Config.Username -PscpPath $PscpPath -VerifyLive
        $acceptOnce = [bool]$trust.AcceptHostKeyOnce
        $upload = Invoke-WincSftpPscpUpload -Target $Target -PscpPath $PscpPath -PasswordFile $PasswordFile -AcceptHostKeyOnce:$acceptOnce
        if ($upload.ExitCode -eq 0) {
            return [pscustomobject]@{
                Ok         = $true
                Message    = ('上传成功：' + $Target.Relative + ' -> ' + $Target.RemotePath)
                Relative   = $Target.Relative
                RemotePath = $Target.RemotePath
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
        $mkdir = New-WincSftpRemoteDirectories -Target $Target -PsftpPath $PsftpPath -PasswordFile $PasswordFile -AcceptHostKeyOnce:$acceptOnce
        if ($mkdir.HostKeyFailure) {
            $mkdirMismatch = $false
            if ($mkdir.PSObject.Properties['HostKeyMismatch']) {
                $mkdirMismatch = [bool]$mkdir.HostKeyMismatch
            }
            if ($mkdirMismatch) {
                $trust = Assert-WincSftpHostKeyTrusted -HostName $Target.Config.Host -Port $Target.Config.Port -Username $Target.Config.Username -PscpPath $PscpPath -VerifyLive
                $acceptOnce = [bool]$trust.AcceptHostKeyOnce
                $mkdir = New-WincSftpRemoteDirectories -Target $Target -PsftpPath $PsftpPath -PasswordFile $PasswordFile -AcceptHostKeyOnce:$acceptOnce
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
        $upload = Invoke-WincSftpPscpUpload -Target $Target -PscpPath $PscpPath -PasswordFile $PasswordFile -AcceptHostKeyOnce:$acceptOnce
        if ($upload.ExitCode -eq 0) {
            return [pscustomobject]@{
                Ok         = $true
                Message    = ('上传成功：' + $Target.Relative + ' -> ' + $Target.RemotePath)
                Relative   = $Target.Relative
                RemotePath = $Target.RemotePath
            }
        }
        if (Test-WincSftpHostKeyFailure $upload.Output) {
            $trust = Assert-WincSftpHostKeyTrusted -HostName $Target.Config.Host -Port $Target.Config.Port -Username $Target.Config.Username -PscpPath $PscpPath -VerifyLive
            $acceptOnce = [bool]$trust.AcceptHostKeyOnce
            $upload = Invoke-WincSftpPscpUpload -Target $Target -PscpPath $PscpPath -PasswordFile $PasswordFile -AcceptHostKeyOnce:$acceptOnce
            if ($upload.ExitCode -eq 0) {
                return [pscustomobject]@{
                    Ok         = $true
                    Message    = ('上传成功：' + $Target.Relative + ' -> ' + $Target.RemotePath)
                    Relative   = $Target.Relative
                    RemotePath = $Target.RemotePath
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

    Write-WincSftpLiveLine -Message ('开始上传：' + $target.Relative) -Password $target.Config.Password

    $passwordFile = $null
    try {
        $trust = Assert-WincSftpHostKeyTrusted -HostName $target.Config.Host -Port $target.Config.Port -Username $target.Config.Username -PscpPath $PscpPath
        $passwordFile = New-WincSftpPasswordFile -Password $target.Config.Password
        return Invoke-WincSftpResolvedUpload -Target $target -PscpPath $PscpPath -PsftpPath $PsftpPath -PasswordFile $passwordFile -AcceptHostKeyOnce:([bool]$trust.AcceptHostKeyOnce)
    } finally {
        Remove-WincSftpPasswordFile -Path $passwordFile
    }
}

function Read-WincSftpUploadOnSave {
    param([string]$ProjectRoot)

    $root = Get-WincSftpFullPath $ProjectRoot
    if (-not (Test-Path -LiteralPath $root -PathType Container)) {
        throw '项目根目录不存在。'
    }

    $configPath = Join-Path $root '.vscode\sftp.json'
    if (-not (Test-Path -LiteralPath $configPath -PathType Leaf)) {
        return [pscustomobject]@{
            Present    = $false
            Enabled    = $false
            ConfigPath = $configPath
            ProjectRoot = $root
        }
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

    $enabled = $false
    if (Test-WincSftpHasProperty $parsed 'uploadOnSave') {
        $flag = Get-WincSftpProperty $parsed 'uploadOnSave'
        if ($flag -isnot [bool]) {
            throw '配置中的 uploadOnSave 不是布尔值，配置无效。'
        }
        $enabled = [bool]$flag
    }

    return [pscustomobject]@{
        Present    = $true
        Enabled    = $enabled
        ConfigPath = $configPath
        ProjectRoot = $root
    }
}

function Test-WincSftpSamePath {
    param(
        [string]$Left,
        [string]$Right
    )
    if ([string]::IsNullOrWhiteSpace($Left) -or [string]::IsNullOrWhiteSpace($Right)) {
        return $false
    }
    $leftFull = (Get-WincSftpFullPath $Left).TrimEnd('\', '/')
    $rightFull = (Get-WincSftpFullPath $Right).TrimEnd('\', '/')
    return $leftFull.Equals($rightFull, [System.StringComparison]::OrdinalIgnoreCase)
}

function Resolve-WincSftpFolderTarget {
    param(
        [string]$ProjectRoot,
        [string]$FolderPath
    )

    if ([string]::IsNullOrWhiteSpace($FolderPath)) {
        throw '没有指定要上传的文件夹。'
    }

    $config = Read-WincSftpConfig -ProjectRoot $ProjectRoot
    $folderFull = Get-WincSftpFullPath $FolderPath
    if (-not (Test-Path -LiteralPath $folderFull)) {
        throw '要上传的文件夹不存在。'
    }
    if (-not (Test-Path -LiteralPath $folderFull -PathType Container)) {
        throw '这个命令只上传文件夹，不能上传文件。'
    }

    $base = Resolve-WincSftpLocalBase -Config $config
    $relative = Get-WincSftpRelativeUnixPath -FilePath $folderFull -BaseDir $base -AllowSame -OutsideMessage '文件夹不在配置的本地基准目录内，已拒绝上传。'
    $remote = Join-WincSftpRemotePath -RemotePath $config.RemotePath -RelativePath $relative

    return [pscustomobject]@{
        Config     = $config
        LocalFolder = $folderFull
        LocalBase  = $base
        Relative   = $relative
        RemotePath = $remote
    }
}

function Test-WincSftpReparsePoint {
    param([string]$Path)
    $item = Get-Item -LiteralPath $Path -Force
    return [bool]($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint)
}

function Get-WincSftpFolderEntries {
    param(
        [string]$FolderPath,
        [string]$ConfigPath,
        [string]$LocalBase,
        $IgnorePatterns
    )

    $files = New-Object System.Collections.Generic.List[string]
    $dirs = New-Object System.Collections.Generic.List[string]
    $pending = New-Object System.Collections.Generic.Stack[string]
    $root = Get-WincSftpFullPath $FolderPath
    [void]$dirs.Add($root)
    $pending.Push($root)

    while ($pending.Count -gt 0) {
        $current = $pending.Pop()
        foreach ($child in [System.IO.Directory]::EnumerateFileSystemEntries($current)) {
            if (Test-WincSftpReparsePoint $child) {
                continue
            }
            if (Test-Path -LiteralPath $child -PathType Container) {
                $full = Get-WincSftpFullPath $child
                if ($LocalBase -and (Test-WincSftpIgnoredLocalPath -LocalPath $full -LocalBase $LocalBase -IsDirectory $true -Patterns $IgnorePatterns)) {
                    continue
                }
                [void]$dirs.Add($full)
                $pending.Push($full)
                continue
            }
            if (Test-WincSftpSamePath -Left $child -Right $ConfigPath) {
                continue
            }
            $fullFile = Get-WincSftpFullPath $child
            if ($LocalBase -and (Test-WincSftpIgnoredLocalPath -LocalPath $fullFile -LocalBase $LocalBase -IsDirectory $false -Patterns $IgnorePatterns)) {
                continue
            }
            [void]$files.Add($fullFile)
        }
    }

    return [pscustomobject]@{
        Files = @($files)
        Dirs  = @($dirs)
    }
}

function ConvertTo-WincSftpPsftpQuoted {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) {
        throw '路径为空。'
    }
    if ($Path -match '["\r\n]') {
        throw '路径含有不支持的字符。'
    }
    return ('"' + $Path + '"')
}

function Invoke-WincSftpPsftpBatch {
    param(
        $Config,
        [string]$PsftpPath,
        [string]$PasswordFile,
        [string[]]$Commands,
        [switch]$ContinueOnError,
        [int]$TimeoutSeconds = 0
    )

    $batch = Join-Path ([System.IO.Path]::GetTempPath()) ('winc-sftp-batch-' + [guid]::NewGuid().ToString('N') + '.txt')
    try {
        $lines = New-Object System.Collections.Generic.List[string]
        foreach ($command in @($Commands)) {
            [void]$lines.Add([string]$command)
        }
        [void]$lines.Add('bye')
        $utf8 = New-Object System.Text.UTF8Encoding $false
        [System.IO.File]::WriteAllLines($batch, $lines.ToArray(), $utf8)

        $hostTarget = Format-WincSftpHostTarget -Username $Config.Username -HostName $Config.Host
        $args = @(
            '-batch'
        )
        if ($ContinueOnError) {
            $args += '-be'
        }
        $args += @(
            '-P', [string]$Config.Port,
            '-pwfile', $PasswordFile,
            '-b', $batch,
            $hostTarget
        )
        if ($TimeoutSeconds -le 0) {
            $TimeoutSeconds = [int]$script:WincSftpUploadTimeoutSeconds
        }
        $result = Invoke-WincSftpProcess -FilePath $PsftpPath -ArgumentList $args -Password $Config.Password -TimeoutSeconds $TimeoutSeconds
        if (Test-WincSftpHostKeyMismatch $result.Output) {
            return [pscustomobject]@{
                Ok = $false
                HostKeyFailure = $true
                HostKeyMismatch = $true
                ExitCode = $result.ExitCode
                Output = $result.Output
            }
        }
        if (Test-WincSftpHostKeyFailure $result.Output) {
            return [pscustomobject]@{
                Ok = $false
                HostKeyFailure = $true
                HostKeyMismatch = $false
                ExitCode = $result.ExitCode
                Output = '主机指纹尚未被 PuTTY 信任，已取消上传。'
            }
        }
        $ok = ($result.ExitCode -eq 0) -or $ContinueOnError
        return [pscustomobject]@{
            Ok = [bool]$ok
            HostKeyFailure = $false
            HostKeyMismatch = $false
            ExitCode = $result.ExitCode
            Output = $result.Output
        }
    } finally {
        Remove-Item -LiteralPath $batch -Force -ErrorAction SilentlyContinue
    }
}

function Get-WincSftpPsftpSucceededPuts {
    param(
        [string]$Output,
        [string[]]$RemotePaths
    )

    $succeeded = New-Object System.Collections.Generic.List[string]
    if ([string]::IsNullOrWhiteSpace($Output)) {
        return @()
    }
    foreach ($remote in @($RemotePaths)) {
        if ([string]::IsNullOrWhiteSpace($remote)) { continue }
        $escaped = [regex]::Escape($remote)
        if ($Output -match ('(?i)(=>\s*' + $escaped + ')|(' + $escaped + '\s+.*100%)|(uploaded\s+' + $escaped + ')')) {
            [void]$succeeded.Add($remote)
        }
    }
    return $succeeded.ToArray()
}

function New-WincSftpRemoteDirectoryList {
    param(
        $Config,
        [string[]]$RemoteDirs,
        [string]$PsftpPath,
        [string]$PasswordFile
    )

    $unique = New-Object System.Collections.Generic.List[string]
    $seen = @{}
    foreach ($dir in @($RemoteDirs)) {
        foreach ($ancestor in @(Get-WincSftpRemoteAncestors -RemoteDir $dir)) {
            $key = $ancestor.ToLowerInvariant()
            if ($seen.ContainsKey($key)) { continue }
            $seen[$key] = $true
            [void]$unique.Add($ancestor)
        }
    }
    if ($unique.Count -eq 0) {
        return [pscustomobject]@{ Ok = $true; HostKeyFailure = $false; HostKeyMismatch = $false; Output = '' }
    }

    $batch = Join-Path ([System.IO.Path]::GetTempPath()) ('winc-sftp-mkdir-' + [guid]::NewGuid().ToString('N') + '.txt')
    try {
        $lines = New-Object System.Collections.Generic.List[string]
        foreach ($dir in $unique) {
            if ($dir -match '["\r\n]') {
                return [pscustomobject]@{ Ok = $false; HostKeyFailure = $false; HostKeyMismatch = $false; Output = '远程目录路径含有不支持的字符。' }
            }
            [void]$lines.Add(('mkdir "' + $dir + '"'))
        }
        [void]$lines.Add('bye')
        $utf8 = New-Object System.Text.UTF8Encoding $false
        [System.IO.File]::WriteAllLines($batch, $lines.ToArray(), $utf8)

        $hostTarget = Format-WincSftpHostTarget -Username $Config.Username -HostName $Config.Host
        $args = @(
            '-batch',
            '-be',
            '-P', [string]$Config.Port,
            '-pwfile', $PasswordFile,
            '-b', $batch,
            $hostTarget
        )
        $result = Invoke-WincSftpProcess -FilePath $PsftpPath -ArgumentList $args -Password $Config.Password -TimeoutSeconds $script:WincSftpUploadTimeoutSeconds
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

function Invoke-WincSftpFolderMkdir {
    param(
        $Config,
        [string[]]$RemoteDirs,
        [string]$PsftpPath,
        [string]$PasswordFile,
        [string]$PscpPath
    )

    $mkdir = New-WincSftpRemoteDirectoryList -Config $Config -RemoteDirs @($RemoteDirs) -PsftpPath $PsftpPath -PasswordFile $PasswordFile
    if ($mkdir.HostKeyFailure) {
        $mkdirMismatch = $false
        if ($mkdir.PSObject.Properties['HostKeyMismatch']) {
            $mkdirMismatch = [bool]$mkdir.HostKeyMismatch
        }
        if ($mkdirMismatch -or -not $mkdir.Ok) {
            $null = Assert-WincSftpHostKeyTrusted -HostName $Config.Host -Port $Config.Port -Username $Config.Username -PscpPath $PscpPath -VerifyLive
            $mkdir = New-WincSftpRemoteDirectoryList -Config $Config -RemoteDirs @($RemoteDirs) -PsftpPath $PsftpPath -PasswordFile $PasswordFile
        }
    }
    if ($mkdir.HostKeyFailure -or -not $mkdir.Ok) {
        $mkdirMismatch = $false
        if ($mkdir.PSObject.Properties['HostKeyMismatch']) {
            $mkdirMismatch = [bool]$mkdir.HostKeyMismatch
        }
        if ($mkdirMismatch) {
            throw '主机指纹仍与已保存记录不一致，已取消上传。'
        }
        if ([string]::IsNullOrWhiteSpace([string]$mkdir.Output)) {
            throw '创建远程目录失败。'
        }
        throw $mkdir.Output
    }
}

function Invoke-WincSftpFolderUpload {
    param(
        [string]$ProjectRoot,
        [string]$FolderPath,
        [string]$PscpPath,
        [string]$PsftpPath
    )

    $folder = Resolve-WincSftpFolderTarget -ProjectRoot $ProjectRoot -FolderPath $FolderPath
    $entries = Get-WincSftpFolderEntries -FolderPath $folder.LocalFolder -ConfigPath $folder.Config.ConfigPath -LocalBase $folder.LocalBase -IgnorePatterns $folder.Config.IgnorePatterns

    if ([string]::IsNullOrWhiteSpace($PscpPath)) {
        $PscpPath = Find-WincSftpPscp
    }
    if ([string]::IsNullOrWhiteSpace($PscpPath) -or -not (Test-Path -LiteralPath $PscpPath -PathType Leaf)) {
        throw '找不到 pscp.exe。请安装 PuTTY，或确认存在 C:\Program Files\PuTTY\pscp.exe。'
    }
    if ([string]::IsNullOrWhiteSpace($PsftpPath)) {
        $PsftpPath = Find-WincSftpPsftp -PscpPath $PscpPath
    }
    $psftpReady = -not [string]::IsNullOrWhiteSpace($PsftpPath) -and (Test-Path -LiteralPath $PsftpPath -PathType Leaf)

    $emptyDirs = New-Object System.Collections.Generic.List[string]
    $neededDirs = New-Object System.Collections.Generic.List[string]
    foreach ($dir in @($entries.Dirs)) {
        $relativeDir = Get-WincSftpRelativeUnixPath -FilePath $dir -BaseDir $folder.LocalBase -AllowSame -OutsideMessage '文件夹不在配置的本地基准目录内，已拒绝上传。'
        $remoteDir = Join-WincSftpRemotePath -RemotePath $folder.Config.RemotePath -RelativePath $relativeDir
        [void]$neededDirs.Add($remoteDir)
        $hasFile = $false
        foreach ($file in @($entries.Files)) {
            if (Test-WincSftpSameOrInside -Child $file -Parent $dir -AllowSame) {
                $hasFile = $true
                break
            }
        }
        if (-not $hasFile) {
            [void]$emptyDirs.Add($remoteDir)
        }
    }

    $fileTargets = New-Object System.Collections.Generic.List[object]
    foreach ($file in @($entries.Files)) {
        $relative = Get-WincSftpRelativeUnixPath -FilePath $file -BaseDir $folder.LocalBase -AllowSame
        $remote = Join-WincSftpRemotePath -RemotePath $folder.Config.RemotePath -RelativePath $relative
        [void]$fileTargets.Add([pscustomobject]@{
            Config     = $folder.Config
            LocalFile  = $file
            LocalBase  = $folder.LocalBase
            Relative   = $relative
            RemotePath = $remote
        })
    }

    $fileTotal = $fileTargets.Count
    $folderLabel = $folder.Relative
    if ([string]::IsNullOrWhiteSpace($folderLabel)) {
        $folderLabel = '.'
    }
    Write-WincSftpLiveLine -Message ('开始上传文件夹：' + $folderLabel + '（' + $fileTotal + ' 个文件）') -Password $folder.Config.Password

    $passwordFile = $null
    $uploaded = 0
    try {
        $trust = Assert-WincSftpHostKeyTrusted -HostName $folder.Config.Host -Port $folder.Config.Port -Username $folder.Config.Username -PscpPath $PscpPath
        $acceptOnce = [bool]$trust.AcceptHostKeyOnce
        $passwordFile = New-WincSftpPasswordFile -Password $folder.Config.Password

        if ($psftpReady -and ($fileTotal -gt 0 -or $neededDirs.Count -gt 0)) {
            if ($neededDirs.Count -gt 0) {
                if ($emptyDirs.Count -gt 0) {
                    Write-WincSftpLiveLine -Message ('正在创建空目录（' + $emptyDirs.Count + ' 个）') -Password $folder.Config.Password
                }
                Invoke-WincSftpFolderMkdir -Config $folder.Config -RemoteDirs @($neededDirs) -PsftpPath $PsftpPath -PasswordFile $passwordFile -PscpPath $PscpPath
            }

            if ($fileTotal -gt 0) {
                $putCommands = New-Object System.Collections.Generic.List[string]
                $remoteOrder = New-Object System.Collections.Generic.List[string]
                foreach ($target in $fileTargets) {
                    $localQuoted = ConvertTo-WincSftpPsftpQuoted -Path $target.LocalFile
                    $remoteQuoted = ConvertTo-WincSftpPsftpQuoted -Path $target.RemotePath
                    [void]$putCommands.Add(('put ' + $localQuoted + ' ' + $remoteQuoted))
                    [void]$remoteOrder.Add($target.RemotePath)
                }
                $timeout = [int]$script:WincSftpUploadTimeoutSeconds
                if ($timeout -le 0) { $timeout = 180 }
                $timeout = [Math]::Min(3600, $timeout * [Math]::Max(1, $fileTotal))
                $put = Invoke-WincSftpPsftpBatch -Config $folder.Config -PsftpPath $PsftpPath -PasswordFile $passwordFile -Commands $putCommands.ToArray() -TimeoutSeconds $timeout
                if ($put.HostKeyFailure) {
                    $null = Assert-WincSftpHostKeyTrusted -HostName $folder.Config.Host -Port $folder.Config.Port -Username $folder.Config.Username -PscpPath $PscpPath -VerifyLive
                    $put = Invoke-WincSftpPsftpBatch -Config $folder.Config -PsftpPath $PsftpPath -PasswordFile $passwordFile -Commands $putCommands.ToArray() -TimeoutSeconds $timeout
                }
                if ($put.HostKeyFailure) {
                    if ($put.HostKeyMismatch) {
                        throw '主机指纹仍与已保存记录不一致，已取消上传。'
                    }
                    throw $put.Output
                }

                $succeededRemotes = @()
                if ($put.Ok) {
                    $succeededRemotes = @($remoteOrder)
                } else {
                    $succeededRemotes = @(Get-WincSftpPsftpSucceededPuts -Output $put.Output -RemotePaths $remoteOrder.ToArray())
                }

                foreach ($target in $fileTargets) {
                    if ($succeededRemotes -contains $target.RemotePath) {
                        $uploaded++
                        Write-WincSftpLiveLine -Message ('已完成 ' + $uploaded + '/' + $fileTotal + '：' + $target.Relative) -Password $folder.Config.Password
                    }
                }

                if (-not $put.Ok -or $uploaded -lt $fileTotal) {
                    $failedRelative = $fileTargets[0].Relative
                    foreach ($target in $fileTargets) {
                        if ($succeededRemotes -notcontains $target.RemotePath) {
                            $failedRelative = $target.Relative
                            break
                        }
                    }
                    $reason = '上传失败。'
                    if (-not [string]::IsNullOrWhiteSpace([string]$put.Output)) {
                        $reason = [string]$put.Output
                    }
                    throw ('文件夹上传失败：已成功 ' + $uploaded + ' 个文件，失败文件：' + $failedRelative + [Environment]::NewLine + $reason)
                }
            }

            if ($emptyDirs.Count -gt 0) {
                Write-WincSftpLiveLine -Message ('已创建空目录（' + $emptyDirs.Count + ' 个）') -Password $folder.Config.Password
            }
        } else {
            foreach ($target in $fileTargets) {
                try {
                    Write-WincSftpLiveLine -Message ('开始上传：' + $target.Relative) -Password $folder.Config.Password
                    $null = Invoke-WincSftpResolvedUpload -Target $target -PscpPath $PscpPath -PsftpPath $PsftpPath -PasswordFile $passwordFile -AcceptHostKeyOnce:$acceptOnce
                    $uploaded++
                    Write-WincSftpLiveLine -Message ('已完成 ' + $uploaded + '/' + $fileTotal + '：' + $target.Relative) -Password $folder.Config.Password
                } catch {
                    $reason = $_.Exception.Message
                    if ([string]::IsNullOrWhiteSpace($reason)) {
                        $reason = '上传失败。'
                    }
                    throw ('文件夹上传失败：已成功 ' + $uploaded + ' 个文件，失败文件：' + $target.Relative + [Environment]::NewLine + $reason)
                }
            }

            if ($emptyDirs.Count -gt 0) {
                Write-WincSftpLiveLine -Message ('正在创建空目录（' + $emptyDirs.Count + ' 个）') -Password $folder.Config.Password
                if (-not $psftpReady) {
                    throw '文件夹里有空目录，并且找不到 psftp.exe，无法创建远程目录。'
                }
                Invoke-WincSftpFolderMkdir -Config $folder.Config -RemoteDirs @($emptyDirs) -PsftpPath $PsftpPath -PasswordFile $passwordFile -PscpPath $PscpPath
                Write-WincSftpLiveLine -Message ('已创建空目录（' + $emptyDirs.Count + ' 个）') -Password $folder.Config.Password
            }
        }
    } finally {
        Remove-WincSftpPasswordFile -Path $passwordFile
    }

    $label = $folder.Relative
    if ([string]::IsNullOrWhiteSpace($label)) {
        $label = '.'
    }
    return [pscustomobject]@{
        Ok         = $true
        Message    = ('上传成功：' + $label + ' -> ' + $folder.RemotePath + '（' + $uploaded + ' 个文件）')
        RemotePath = $folder.RemotePath
        FileCount  = $uploaded
    }
}

function Invoke-WincSftpUploadOnSave {
    param(
        [string]$ProjectRoot,
        [string]$FilePath,
        [string]$PscpPath,
        [string]$PsftpPath
    )

    $state = Read-WincSftpUploadOnSave -ProjectRoot $ProjectRoot
    if (-not $state.Enabled) {
        return [pscustomobject]@{
            Ok      = $true
            Skipped = $true
            Message = ''
        }
    }

    if ([string]::IsNullOrWhiteSpace($FilePath)) {
        throw '没有指定要上传的文件。'
    }
    if (Test-WincSftpSamePath -Left $FilePath -Right $state.ConfigPath) {
        return [pscustomobject]@{
            Ok      = $true
            Skipped = $true
            Message = ''
        }
    }

    $result = Invoke-WincSftpUpload -ProjectRoot $ProjectRoot -FilePath $FilePath -PscpPath $PscpPath -PsftpPath $PsftpPath
    $relative = ''
    if ($result.PSObject.Properties['Relative']) {
        $relative = [string]$result.Relative
    }
    if ([string]::IsNullOrWhiteSpace($relative)) {
        $relative = [string]$result.RemotePath
    }
    return [pscustomobject]@{
        Ok         = [bool]$result.Ok
        Skipped    = $false
        Message    = ('已上传 ' + $relative)
        Relative   = $relative
        RemotePath = [string]$result.RemotePath
    }
}
