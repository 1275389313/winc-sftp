param(
    [Parameter(Mandatory = $true)]
    [string]$ProjectRoot,

    [Parameter(Mandatory = $true)]
    [string]$FilePath,

    [switch]$ResolveOnly
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = New-Object System.Text.UTF8Encoding $false

$lib = Join-Path $PSScriptRoot 'WincSftp.ps1'
. $lib

function Write-WincSftpFailure {
    param([string]$Message)
    $text = Protect-WincSftpText -Text $Message -Password ''
    [Console]::Error.WriteLine($text)
    exit 1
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
    Write-Output $result.Message
    exit 0
} catch {
    $message = $_.Exception.Message
    if ([string]::IsNullOrWhiteSpace($message)) {
        $message = '上传失败。'
    }
    Write-WincSftpFailure $message
}
