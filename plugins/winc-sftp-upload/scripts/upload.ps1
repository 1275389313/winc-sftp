param(
    [Parameter(Mandatory = $true)]
    [string]$ProjectRoot,

    [Parameter(Mandatory = $true)]
    [string]$FilePath,

    [switch]$ResolveOnly
)

$ErrorActionPreference = 'Stop'
try {
    [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding $false
} catch {
}

function Write-WincSftpRawFailure {
    param([string]$Message)
    $text = $Message
    if ([string]::IsNullOrWhiteSpace($text)) {
        $text = '上传失败。'
    }
    try { [Console]::Error.WriteLine($text) } catch { }
    try { [Console]::Out.WriteLine($text) } catch { }
    try { [Console]::Out.Flush() } catch { }
    try { [Console]::Error.Flush() } catch { }
}

$lib = Join-Path $PSScriptRoot 'WincSftp.ps1'
try {
    . $lib
} catch {
    Write-WincSftpRawFailure ('无法加载上传脚本：' + $_.Exception.Message)
    exit 1
}

function Write-WincSftpFailure {
    param([string]$Message)
    $text = $Message
    try {
        $text = Protect-WincSftpText -Text $Message -Password ''
    } catch {
        $text = $Message
    }
    Write-WincSftpRawFailure $text
    exit 1
}

trap {
    $message = $_.Exception.Message
    if ([string]::IsNullOrWhiteSpace($message)) {
        $message = '上传失败。'
    }
    Write-WincSftpFailure $message
}

try {
    if ($ResolveOnly) {
        $target = Resolve-WincSftpUploadTarget -ProjectRoot $ProjectRoot -FilePath $FilePath
        Write-Output $target.RemotePath
        exit 0
    }

    $result = Invoke-WincSftpUpload -ProjectRoot $ProjectRoot -FilePath $FilePath
    if (-not $result.Ok) {
        Write-WincSftpFailure '上传失败。'
    }
    if ([string]::IsNullOrWhiteSpace([string]$result.Message)) {
        Write-Output '上传成功。'
    } else {
        Write-Output $result.Message
    }
    exit 0
} catch {
    $message = $_.Exception.Message
    if ([string]::IsNullOrWhiteSpace($message)) {
        $message = '上传失败。'
    }
    Write-WincSftpFailure $message
}
