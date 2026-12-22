# 主机指纹：读取 PuTTY 信任记录、探测当前指纹、询问用户、确认后写入。
# 不读取、不传递登录密码。

Set-StrictMode -Version Latest

$script:WincSftpHostKeyProbeHandler = $null
$script:WincSftpHostKeyConfirmHandler = $null
$script:WincSftpHostKeyMismatchConfirmHandler = $null
$script:WincSftpHostKeyMemoryStore = $null
$script:WincSftpHostKeyStorePath = $null
$script:WincSftpHostKeyDialogTimeoutSeconds = 600
$script:WincSftpHostKeyLiveFetchHandler = $null

$hostKeyFetchLib = Join-Path $PSScriptRoot 'HostKeyFetch.ps1'
. $hostKeyFetchLib

function ConvertTo-WincSftpRegistryHostName {
    param([string]$HostName)
    $candot = $false
    $builder = New-Object System.Text.StringBuilder
    foreach ($ch in $HostName.ToCharArray()) {
        $code = [int]$ch
        $escape = ($ch -eq ' ' -or $ch -eq '*' -or $ch -eq '?' -or $ch -eq '%' -or $ch -eq '~' -or $code -lt 32 -or ($ch -eq '.' -and -not $candot))
        if ($escape) {
            [void]$builder.AppendFormat('%{0:X2}', $code)
        } else {
            [void]$builder.Append($ch)
        }
        $candot = $true
    }
    return $builder.ToString()
}

function Get-WincSftpHostKeyStoreId {
    param(
        [string]$KeyType,
        [int]$Port,
        [string]$HostName
    )
    return ($KeyType + '@' + $Port + ':' + (ConvertTo-WincSftpRegistryHostName $HostName))
}

function ConvertFrom-WincSftpBigEndianBytes {
    param([byte[]]$Bytes)
    if ($null -eq $Bytes -or $Bytes.Length -eq 0) {
        return [System.Numerics.BigInteger]::Zero
    }
    $le = New-Object byte[] ($Bytes.Length + 1)
    for ($i = 0; $i -lt $Bytes.Length; $i++) {
        $le[$i] = $Bytes[$Bytes.Length - 1 - $i]
    }
    return [System.Numerics.BigInteger]::new($le)
}

function ConvertFrom-WincSftpLittleEndianBytes {
    param([byte[]]$Bytes)
    if ($null -eq $Bytes -or $Bytes.Length -eq 0) {
        return [System.Numerics.BigInteger]::Zero
    }
    $le = New-Object byte[] ($Bytes.Length + 1)
    [Array]::Copy($Bytes, $le, $Bytes.Length)
    return [System.Numerics.BigInteger]::new($le)
}

function ConvertTo-WincSftpPuTTYHex {
    param([System.Numerics.BigInteger]$Value)
    if ($Value.Sign -lt 0) {
        throw '主机公钥包含无效数值。'
    }
    if ($Value.IsZero) {
        return '0x0'
    }
    $bytes = $Value.ToByteArray()
    $end = $bytes.Length - 1
    while ($end -gt 0 -and $bytes[$end] -eq 0) {
        $end--
    }
    $hex = New-Object System.Text.StringBuilder
    for ($i = $end; $i -ge 0; $i--) {
        [void]$hex.Append($bytes[$i].ToString('x2'))
    }
    $text = $hex.ToString().TrimStart('0')
    if ([string]::IsNullOrEmpty($text)) { $text = '0' }
    return ('0x' + $text)
}

function Read-WincSftpSshBlobFields {
    param([byte[]]$Blob)
    $fields = New-Object System.Collections.Generic.List[byte[]]
    $offset = 0
    while ($offset -lt $Blob.Length) {
        if ($offset + 4 -gt $Blob.Length) {
            throw '主机公钥格式无效。'
        }
        $len = ([int]$Blob[$offset] -shl 24) -bor ([int]$Blob[$offset + 1] -shl 16) -bor ([int]$Blob[$offset + 2] -shl 8) -bor [int]$Blob[$offset + 3]
        $offset += 4
        if ($len -lt 0 -or $offset + $len -gt $Blob.Length) {
            throw '主机公钥格式无效。'
        }
        $data = New-Object byte[] $len
        if ($len -gt 0) {
            [Array]::Copy($Blob, $offset, $data, 0, $len)
        }
        [void]$fields.Add($data)
        $offset += $len
    }
    return $fields
}

function Get-WincSftpSha256Fingerprint {
    param([byte[]]$Blob)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hash = $sha.ComputeHash($Blob)
    } finally {
        $sha.Dispose()
    }
    return ('SHA256:' + [Convert]::ToBase64String($hash).TrimEnd('='))
}

function ConvertFrom-WincSftpPuTTYHexValue {
    param([string]$Hex)
    $text = [string]$Hex
    $text = $text.Trim()
    if ($text.StartsWith('0x', [System.StringComparison]::OrdinalIgnoreCase)) {
        $text = $text.Substring(2)
    }
    if ([string]::IsNullOrEmpty($text)) {
        return [System.Numerics.BigInteger]::Zero
    }
    if (($text.Length % 2) -eq 1) {
        $text = '0' + $text
    }
    $bytes = New-Object byte[] ([int]($text.Length / 2))
    for ($i = 0; $i -lt $bytes.Length; $i++) {
        $bytes[$i] = [Convert]::ToByte($text.Substring($i * 2, 2), 16)
    }
    return ConvertFrom-WincSftpBigEndianBytes $bytes
}

function ConvertTo-WincSftpUnsignedBigEndianBytes {
    param([System.Numerics.BigInteger]$Value)
    if ($Value.Sign -lt 0) {
        throw '主机公钥包含无效数值。'
    }
    if ($Value.IsZero) {
        return [byte[]]@(0)
    }
    $le = $Value.ToByteArray()
    $end = $le.Length - 1
    while ($end -gt 0 -and $le[$end] -eq 0) {
        $end--
    }
    $be = New-Object byte[] ($end + 1)
    for ($i = 0; $i -le $end; $i++) {
        $be[$i] = $le[$end - $i]
    }
    return $be
}

function ConvertTo-WincSftpFixedBigEndianBytes {
    param(
        [System.Numerics.BigInteger]$Value,
        [int]$Length
    )
    $raw = ConvertTo-WincSftpUnsignedBigEndianBytes $Value
    if ($Value.IsZero) {
        $raw = [byte[]]@()
    }
    while ($raw.Length -gt $Length -and $raw[0] -eq 0) {
        $trimmed = New-Object byte[] ($raw.Length - 1)
        if ($trimmed.Length -gt 0) {
            [Array]::Copy($raw, 1, $trimmed, 0, $trimmed.Length)
        }
        $raw = $trimmed
    }
    if ($raw.Length -gt $Length) {
        throw '主机公钥格式无效。'
    }
    $out = New-Object byte[] $Length
    if ($raw.Length -gt 0) {
        [Array]::Copy($raw, 0, $out, $Length - $raw.Length, $raw.Length)
    }
    return $out
}

function ConvertTo-WincSftpFixedLittleEndianBytes {
    param(
        [System.Numerics.BigInteger]$Value,
        [int]$Length
    )
    $be = ConvertTo-WincSftpFixedBigEndianBytes -Value $Value -Length $Length
    $le = New-Object byte[] $Length
    for ($i = 0; $i -lt $Length; $i++) {
        $le[$i] = $be[$Length - 1 - $i]
    }
    return $le
}

function ConvertTo-WincSftpSshStringBlob {
    param([byte[]]$Data)
    if ($null -eq $Data) {
        $Data = [byte[]]@()
    }
    $len = $Data.Length
    $out = New-Object byte[] (4 + $len)
    $out[0] = [byte](($len -shr 24) -band 0xFF)
    $out[1] = [byte](($len -shr 16) -band 0xFF)
    $out[2] = [byte](($len -shr 8) -band 0xFF)
    $out[3] = [byte]($len -band 0xFF)
    if ($len -gt 0) {
        [Array]::Copy($Data, 0, $out, 4, $len)
    }
    return $out
}

function ConvertTo-WincSftpSshMpintBlob {
    param([System.Numerics.BigInteger]$Value)
    if ($Value.Sign -lt 0) {
        throw '主机公钥包含无效数值。'
    }
    if ($Value.IsZero) {
        return ConvertTo-WincSftpSshStringBlob -Data ([byte[]]@())
    }
    $bytes = ConvertTo-WincSftpUnsignedBigEndianBytes $Value
    if (($bytes[0] -band 0x80) -ne 0) {
        $padded = New-Object byte[] ($bytes.Length + 1)
        [Array]::Copy($bytes, 0, $padded, 1, $bytes.Length)
        $bytes = $padded
    }
    return ConvertTo-WincSftpSshStringBlob -Data $bytes
}

function Join-WincSftpByteArrays {
    param([byte[][]]$Parts)
    $total = 0
    foreach ($part in $Parts) {
        if ($null -ne $part) {
            $total += $part.Length
        }
    }
    $out = New-Object byte[] $total
    $offset = 0
    foreach ($part in $Parts) {
        if ($null -ne $part -and $part.Length -gt 0) {
            [Array]::Copy($part, 0, $out, $offset, $part.Length)
            $offset += $part.Length
        }
    }
    return $out
}

function Get-WincSftpEcdsaCoordLength {
    param([string]$Curve)
    switch ($Curve) {
        'nistp256' { return 32 }
        'nistp384' { return 48 }
        'nistp521' { return 66 }
        default { throw '暂不支持这种主机公钥曲线参数。' }
    }
}

function ConvertFrom-WincSftpStoredHostKey {
    param(
        [string]$PuttyType,
        [string]$PuttyValue
    )

    $sshType = $PuttyType
    if ($PuttyType -eq 'rsa2') { $sshType = 'ssh-rsa' }
    if ($PuttyType -eq 'dss') { $sshType = 'ssh-dss' }

    $parts = @(([string]$PuttyValue).Split(','))
    $blob = $null

    if ($sshType -eq 'ssh-rsa') {
        if ($parts.Count -lt 2) { throw '主机公钥格式无效。' }
        $e = ConvertFrom-WincSftpPuTTYHexValue $parts[0]
        $n = ConvertFrom-WincSftpPuTTYHexValue $parts[1]
        $blob = Join-WincSftpByteArrays -Parts @(
            (ConvertTo-WincSftpSshStringBlob -Data ([System.Text.Encoding]::ASCII.GetBytes('ssh-rsa'))),
            (ConvertTo-WincSftpSshMpintBlob -Value $e),
            (ConvertTo-WincSftpSshMpintBlob -Value $n)
        )
    } elseif ($sshType -eq 'ssh-dss') {
        if ($parts.Count -lt 4) { throw '主机公钥格式无效。' }
        $blob = ConvertTo-WincSftpSshStringBlob -Data ([System.Text.Encoding]::ASCII.GetBytes('ssh-dss'))
        foreach ($part in $parts[0..3]) {
            $blob = Join-WincSftpByteArrays -Parts @(
                $blob,
                (ConvertTo-WincSftpSshMpintBlob -Value (ConvertFrom-WincSftpPuTTYHexValue $part))
            )
        }
    } elseif ($sshType -like 'ecdsa-sha2-*') {
        if ($parts.Count -lt 3) { throw '主机公钥格式无效。' }
        $curve = $parts[0]
        $coordLen = Get-WincSftpEcdsaCoordLength -Curve $curve
        $xBytes = ConvertTo-WincSftpFixedBigEndianBytes -Value (ConvertFrom-WincSftpPuTTYHexValue $parts[1]) -Length $coordLen
        $yBytes = ConvertTo-WincSftpFixedBigEndianBytes -Value (ConvertFrom-WincSftpPuTTYHexValue $parts[2]) -Length $coordLen
        $point = New-Object byte[] (1 + $coordLen + $coordLen)
        $point[0] = 4
        [Array]::Copy($xBytes, 0, $point, 1, $coordLen)
        [Array]::Copy($yBytes, 0, $point, 1 + $coordLen, $coordLen)
        $blob = Join-WincSftpByteArrays -Parts @(
            (ConvertTo-WincSftpSshStringBlob -Data ([System.Text.Encoding]::ASCII.GetBytes($sshType))),
            (ConvertTo-WincSftpSshStringBlob -Data ([System.Text.Encoding]::ASCII.GetBytes($curve))),
            (ConvertTo-WincSftpSshStringBlob -Data $point)
        )
    } elseif ($sshType -eq 'ssh-ed25519' -or $sshType -eq 'ssh-ed448') {
        if ($parts.Count -lt 2) { throw '主机公钥格式无效。' }
        $x = ConvertFrom-WincSftpPuTTYHexValue $parts[0]
        $y = ConvertFrom-WincSftpPuTTYHexValue $parts[1]
        $keyLen = 32
        $signBitIndex = 31
        if ($sshType -eq 'ssh-ed448') {
            $keyLen = 57
            $signBitIndex = 56
        }
        $keyBytes = ConvertTo-WincSftpFixedLittleEndianBytes -Value $y -Length $keyLen
        if ([int]($x % 2) -eq 1) {
            $keyBytes[$signBitIndex] = [byte]($keyBytes[$signBitIndex] -bor 0x80)
        }
        $blob = Join-WincSftpByteArrays -Parts @(
            (ConvertTo-WincSftpSshStringBlob -Data ([System.Text.Encoding]::ASCII.GetBytes($sshType))),
            (ConvertTo-WincSftpSshStringBlob -Data $keyBytes)
        )
    } else {
        throw ('暂不支持的主机公钥类型：' + $PuttyType)
    }

    $fingerprint = Get-WincSftpSha256Fingerprint -Blob $blob
    return [pscustomobject]@{
        SshType     = $sshType
        PuttyType   = $PuttyType
        PuttyValue  = $PuttyValue
        Fingerprint = $fingerprint
        Display     = ($sshType + ' ' + $fingerprint)
    }
}

function Get-WincSftpModInverse {
    param(
        [System.Numerics.BigInteger]$Value,
        [System.Numerics.BigInteger]$Modulus
    )
    $a = $Value % $Modulus
    if ($a.Sign -lt 0) { $a += $Modulus }
    $t = [System.Numerics.BigInteger]::Zero
    $newT = [System.Numerics.BigInteger]::One
    $r = $Modulus
    $newR = $a
    while ($newR -ne 0) {
        $q = $r / $newR
        $tmpT = $t - $q * $newT
        $t = $newT
        $newT = $tmpT
        $tmpR = $r - $q * $newR
        $r = $newR
        $newR = $tmpR
    }
    if ($r -ne 1) {
        throw '无法计算主机公钥。'
    }
    if ($t.Sign -lt 0) { $t += $Modulus }
    return $t
}

function Get-WincSftpModSqrt {
    param(
        [System.Numerics.BigInteger]$Value,
        [System.Numerics.BigInteger]$Modulus
    )
    $a = $Value % $Modulus
    if ($a.Sign -lt 0) { $a += $Modulus }
    if ($Modulus -eq 2) { return $a }

    # p % 4 == 3
    if (($Modulus % 4) -eq 3) {
        $root = [System.Numerics.BigInteger]::ModPow($a, (($Modulus + 1) / 4), $Modulus)
        if ((($root * $root) % $Modulus) -ne $a) {
            throw '无法还原主机公钥坐标。'
        }
        return $root
    }

    # p % 8 == 5，例如 Ed25519
    if (($Modulus % 8) -eq 5) {
        $root = [System.Numerics.BigInteger]::ModPow($a, (($Modulus + 3) / 8), $Modulus)
        if ((($root * $root) % $Modulus) -eq $a) {
            return $root
        }
        $factor = [System.Numerics.BigInteger]::ModPow(2, (($Modulus - 1) / 4), $Modulus)
        $root = ($root * $factor) % $Modulus
        if ((($root * $root) % $Modulus) -ne $a) {
            throw '无法还原主机公钥坐标。'
        }
        return $root
    }

    throw '暂不支持这种主机公钥曲线参数。'
}

function ConvertTo-WincSftpPuttyHostKey {
    param(
        [string]$SshKeyType,
        [string]$Base64Blob
    )

    $blob = [Convert]::FromBase64String($Base64Blob)
    $fields = @(Read-WincSftpSshBlobFields -Blob $blob)
    if ($fields.Count -lt 2) {
        throw '主机公钥格式无效。'
    }
    $embedded = [System.Text.Encoding]::ASCII.GetString($fields[0])
    if ($embedded -ne $SshKeyType) {
        throw '主机公钥类型不一致。'
    }

    $puttyType = $null
    $puttyValue = $null

    if ($SshKeyType -eq 'ssh-rsa') {
        if ($fields.Count -lt 3) { throw '主机公钥格式无效。' }
        $puttyType = 'rsa2'
        $e = ConvertFrom-WincSftpBigEndianBytes $fields[1]
        $n = ConvertFrom-WincSftpBigEndianBytes $fields[2]
        $puttyValue = (ConvertTo-WincSftpPuTTYHex $e) + ',' + (ConvertTo-WincSftpPuTTYHex $n)
    } elseif ($SshKeyType -eq 'ssh-dss') {
        if ($fields.Count -lt 5) { throw '主机公钥格式无效。' }
        $puttyType = 'dss'
        $parts = foreach ($field in $fields[1..4]) {
            ConvertTo-WincSftpPuTTYHex (ConvertFrom-WincSftpBigEndianBytes $field)
        }
        $puttyValue = ($parts -join ',')
    } elseif ($SshKeyType -like 'ecdsa-sha2-*') {
        if ($fields.Count -lt 3) { throw '主机公钥格式无效。' }
        $curve = [System.Text.Encoding]::ASCII.GetString($fields[1])
        $point = $fields[2]
        if ($point.Length -lt 3 -or $point[0] -ne 4) {
            throw '暂不支持压缩的 ECDSA 主机公钥。'
        }
        $rest = $point.Length - 1
        if (($rest % 2) -ne 0) { throw '主机公钥格式无效。' }
        $half = [int]($rest / 2)
        $xBytes = New-Object byte[] $half
        $yBytes = New-Object byte[] $half
        [Array]::Copy($point, 1, $xBytes, 0, $half)
        [Array]::Copy($point, 1 + $half, $yBytes, 0, $half)
        $puttyType = $SshKeyType
        $puttyValue = $curve + ',' + (ConvertTo-WincSftpPuTTYHex (ConvertFrom-WincSftpBigEndianBytes $xBytes)) + ',' + (ConvertTo-WincSftpPuTTYHex (ConvertFrom-WincSftpBigEndianBytes $yBytes))
    } elseif ($SshKeyType -eq 'ssh-ed25519' -or $SshKeyType -eq 'ssh-ed448') {
        $y = ConvertFrom-WincSftpLittleEndianBytes $fields[1]
        if ($SshKeyType -eq 'ssh-ed25519') {
            $p = [System.Numerics.BigInteger]::Pow(2, 255) - 19
            $d = [System.Numerics.BigInteger]::Parse('52036cee2b6ffe738cc740797779e89800700a4d4141d8ab75eb4dca135978a3', [System.Globalization.NumberStyles]::HexNumber)
            $a = [System.Numerics.BigInteger]::MinusOne
            $signBit = 255
        } else {
            $p = [System.Numerics.BigInteger]::Pow(2, 448) - [System.Numerics.BigInteger]::Pow(2, 224) - 1
            $d = [System.Numerics.BigInteger]::Parse('-39081')
            $a = [System.Numerics.BigInteger]::One
            $signBit = 455
        }
        $sign = [int](($y -shr $signBit) -band 1)
        $mask = ([System.Numerics.BigInteger]::One -shl $signBit) - 1
        $y = $y -band $mask
        $y2 = ($y * $y) % $p
        $xx = (($y2 - 1) * (Get-WincSftpModInverse -Value (($d * $y2 - $a) % $p) -Modulus $p)) % $p
        if ($xx.Sign -lt 0) { $xx += $p }
        $x = Get-WincSftpModSqrt -Value $xx -Modulus $p
        if ([int]($x % 2) -ne $sign) {
            $x = $p - $x
        }
        $puttyType = $SshKeyType
        $puttyValue = (ConvertTo-WincSftpPuTTYHex $x) + ',' + (ConvertTo-WincSftpPuTTYHex $y)
    } else {
        throw ('暂不支持的主机公钥类型：' + $SshKeyType)
    }

    $fingerprint = Get-WincSftpSha256Fingerprint -Blob $blob
    return [pscustomobject]@{
        SshType      = $SshKeyType
        PuttyType    = $puttyType
        PuttyValue   = $puttyValue
        Fingerprint  = $fingerprint
        Display      = ($SshKeyType + ' ' + $fingerprint)
        Base64Blob   = $Base64Blob
    }
}

function ConvertFrom-WincSftpKeyscanOutput {
    param(
        [string]$Output,
        [string]$HostName,
        [int]$Port,
        [switch]$AcceptAnyHost
    )
    $keys = New-Object System.Collections.Generic.List[object]
    if ([string]::IsNullOrWhiteSpace($Output)) {
        return @()
    }
    $normalizedHost = $HostName
    if ($normalizedHost.StartsWith('[') -and $normalizedHost.EndsWith(']')) {
        $normalizedHost = $normalizedHost.Substring(1, $normalizedHost.Length - 2)
    }
    foreach ($line in ($Output -split '\r?\n')) {
        $trim = $line.Trim()
        if ([string]::IsNullOrWhiteSpace($trim) -or $trim.StartsWith('#')) { continue }
        $parts = $trim -split '\s+', 3
        if ($parts.Count -lt 3) { continue }
        $hostField = $parts[0]
        $matched = [bool]$AcceptAnyHost
        if (-not $matched) {
            if ($hostField -eq $HostName -or $hostField -eq $normalizedHost) { $matched = $true }
            if ($hostField -eq ('[' + $normalizedHost + ']:' + $Port)) { $matched = $true }
            if ($hostField -eq ($normalizedHost + ':' + $Port)) { $matched = $true }
            foreach ($alias in @($hostField.Split(','))) {
                if ($alias -eq $HostName -or $alias -eq $normalizedHost) { $matched = $true }
                if ($alias -eq ('[' + $normalizedHost + ']:' + $Port)) { $matched = $true }
            }
        }
        if (-not $matched) { continue }
        try {
            [void]$keys.Add((ConvertTo-WincSftpPuttyHostKey -SshKeyType $parts[1] -Base64Blob $parts[2].Split(' ')[0]))
        } catch {
            # 跳过无法转换的类型，后面若一个可用指纹都没有再失败。
        }
    }
    return $keys.ToArray()
}

function Find-WincSftpSshKeyscan {
    $command = Get-Command 'ssh-keyscan.exe' -ErrorAction SilentlyContinue
    if (-not $command) {
        $command = Get-Command 'ssh-keyscan' -ErrorAction SilentlyContinue
    }
    if ($command -and $command.Source -and (Test-Path -LiteralPath $command.Source -PathType Leaf)) {
        return $command.Source
    }
    $roots = @()
    if ($env:SystemRoot) { $roots += $env:SystemRoot }
    if ($env:WINDIR -and $roots -notcontains $env:WINDIR) { $roots += $env:WINDIR }
    foreach ($root in $roots) {
        foreach ($relative in @('System32\OpenSSH\ssh-keyscan.exe', 'Sysnative\OpenSSH\ssh-keyscan.exe')) {
            $windows = Join-Path $root $relative
            if (Test-Path -LiteralPath $windows -PathType Leaf) {
                return $windows
            }
        }
    }
    return $null
}

function Get-WincSftpHostKeyStoreMap {
    if ($null -ne $script:WincSftpHostKeyMemoryStore) {
        return $script:WincSftpHostKeyMemoryStore
    }
    if (-not [string]::IsNullOrWhiteSpace($script:WincSftpHostKeyStorePath)) {
        $map = @{}
        if (Test-Path -LiteralPath $script:WincSftpHostKeyStorePath -PathType Leaf) {
            $raw = [System.IO.File]::ReadAllText($script:WincSftpHostKeyStorePath)
            if (-not [string]::IsNullOrWhiteSpace($raw)) {
                $parsed = $raw | ConvertFrom-Json
                foreach ($prop in $parsed.PSObject.Properties) {
                    $map[$prop.Name] = [string]$prop.Value
                }
            }
        }
        return $map
    }
    return $null
}

function Save-WincSftpHostKeyStoreMap {
    param($Map)
    if ($null -ne $script:WincSftpHostKeyMemoryStore) {
        $script:WincSftpHostKeyMemoryStore = $Map
        return
    }
    if (-not [string]::IsNullOrWhiteSpace($script:WincSftpHostKeyStorePath)) {
        $obj = [ordered]@{}
        foreach ($key in ($Map.Keys | Sort-Object)) {
            $obj[$key] = $Map[$key]
        }
        $json = ($obj | ConvertTo-Json -Compress)
        $utf8 = New-Object System.Text.UTF8Encoding $false
        [System.IO.File]::WriteAllText($script:WincSftpHostKeyStorePath, $json, $utf8)
    }
}

function Test-WincSftpWindowsRegistryAvailable {
    try {
        return [bool](Get-Item -LiteralPath 'HKCU:\Software' -ErrorAction Stop)
    } catch {
        return $false
    }
}

function Get-WincSftpStoredHostKeys {
    param(
        [string]$HostName,
        [int]$Port
    )

    $escaped = ConvertTo-WincSftpRegistryHostName $HostName
    $suffix = '@' + $Port + ':' + $escaped
    $result = New-Object System.Collections.Generic.List[object]
    $map = Get-WincSftpHostKeyStoreMap
    if ($null -ne $map) {
        foreach ($name in @($map.Keys)) {
            if ($name.EndsWith($suffix, [System.StringComparison]::OrdinalIgnoreCase)) {
                $type = $name.Substring(0, $name.Length - $suffix.Length)
                [void]$result.Add([pscustomobject]@{
                    Name       = $name
                    PuttyType  = $type
                    PuttyValue = [string]$map[$name]
                })
            }
        }
        return $result.ToArray()
    }

    if (-not (Test-WincSftpWindowsRegistryAvailable)) {
        return @()
    }

    $regPath = 'HKCU:\Software\SimonTatham\PuTTY\SshHostKeys'
    if (-not (Test-Path -LiteralPath $regPath)) {
        return @()
    }
    $item = Get-Item -LiteralPath $regPath
    foreach ($name in $item.GetValueNames()) {
        if ($name.EndsWith($suffix, [System.StringComparison]::OrdinalIgnoreCase)) {
            $type = $name.Substring(0, $name.Length - $suffix.Length)
            [void]$result.Add([pscustomobject]@{
                Name       = $name
                PuttyType  = $type
                PuttyValue = [string]$item.GetValue($name)
            })
        }
    }
    return $result.ToArray()
}

function Save-WincSftpStoredHostKey {
    param(
        [string]$HostName,
        [int]$Port,
        [string]$PuttyType,
        [string]$PuttyValue
    )

    $name = Get-WincSftpHostKeyStoreId -KeyType $PuttyType -Port $Port -HostName $HostName
    $map = Get-WincSftpHostKeyStoreMap
    if ($null -ne $map) {
        $map[$name] = $PuttyValue
        Save-WincSftpHostKeyStoreMap -Map $map
        return
    }

    if (-not (Test-WincSftpWindowsRegistryAvailable)) {
        throw '当前环境无法写入 PuTTY 主机指纹信任记录。'
    }

    $regPath = 'HKCU:\Software\SimonTatham\PuTTY\SshHostKeys'
    if (-not (Test-Path -LiteralPath $regPath)) {
        New-Item -Path $regPath -Force | Out-Null
    }
    New-ItemProperty -LiteralPath $regPath -Name $name -Value $PuttyValue -PropertyType String -Force | Out-Null
}

function Remove-WincSftpStoredHostKeyName {
    param([string]$Name)

    if ([string]::IsNullOrWhiteSpace($Name)) { return }

    $map = Get-WincSftpHostKeyStoreMap
    if ($null -ne $map) {
        if ($map.ContainsKey($Name)) {
            $map.Remove($Name)
            Save-WincSftpHostKeyStoreMap -Map $map
        }
        return
    }

    if (-not (Test-WincSftpWindowsRegistryAvailable)) {
        throw '当前环境无法写入 PuTTY 主机指纹信任记录。'
    }

    $regPath = 'HKCU:\Software\SimonTatham\PuTTY\SshHostKeys'
    if (Test-Path -LiteralPath $regPath) {
        Remove-ItemProperty -LiteralPath $regPath -Name $Name -ErrorAction SilentlyContinue
    }
}

function Remove-WincSftpStoredHostKey {
    param(
        [string]$HostName,
        [int]$Port,
        [string]$PuttyType
    )

    $name = Get-WincSftpHostKeyStoreId -KeyType $PuttyType -Port $Port -HostName $HostName
    Remove-WincSftpStoredHostKeyName -Name $name
}

function Remove-WincSftpStoredHostKeyEntry {
    param(
        $Entry,
        [string]$HostName,
        [int]$Port
    )

    if ($null -eq $Entry) { return }
    if ($Entry.PSObject.Properties['Name'] -and -not [string]::IsNullOrWhiteSpace([string]$Entry.Name)) {
        Remove-WincSftpStoredHostKeyName -Name ([string]$Entry.Name)
        return
    }
    if ($Entry.PSObject.Properties['PuttyType'] -and $Entry.PuttyType) {
        Remove-WincSftpStoredHostKey -HostName $HostName -Port $Port -PuttyType ([string]$Entry.PuttyType)
    }
}

function ConvertFrom-WincSftpPscpHostKeyOutput {
    param([string]$Output)

    $fingerprints = New-Object System.Collections.Generic.List[string]
    if (-not [string]::IsNullOrWhiteSpace($Output)) {
        $matches = [regex]::Matches($Output, '(?im)(?:ssh-[^\s]+|ecdsa-sha2-[^\s]+)\s+\d+\s+(?:SHA256:[A-Za-z0-9+/=]+|(?:[0-9a-f]{2}:){15}[0-9a-f]{2})')
        foreach ($match in $matches) {
            $text = $match.Value.Trim()
            if (-not $fingerprints.Contains($text)) {
                [void]$fingerprints.Add($text)
            }
        }
        if ($fingerprints.Count -eq 0) {
            $sha = [regex]::Matches($Output, 'SHA256:[A-Za-z0-9+/=]+')
            foreach ($match in $sha) {
                if (-not $fingerprints.Contains($match.Value)) {
                    [void]$fingerprints.Add($match.Value)
                }
            }
        }
    }

    $status = 'Error'
    if ($Output -match '(?i)POTENTIAL SECURITY BREACH|does not match the one PuTTY has|host key did not match') {
        $status = 'Mismatch'
    } elseif ($Output -match '(?i)host key is not cached|not cached in the registry|cannot confirm a host key in batch mode|Host key not in manually configured') {
        $status = 'Unknown'
    } elseif ($Output -match '(?i)network error|connection refused|timed out|host does not exist|unable to resolve|connection reset') {
        $status = 'Error'
    } elseif ($Output -match '(?i)access denied|authentication fail|password|Unable to authenticate|server refused our key|wrong password|Authenticated|login as|Remote working directory|Sending file|upload|KB/s|Opened|Connected') {
        $status = 'Trusted'
    } elseif ([string]::IsNullOrWhiteSpace($Output)) {
        $status = 'Trusted'
    }

    return [pscustomobject]@{
        Status       = $status
        Fingerprints = $fingerprints.ToArray()
        Output       = $Output
    }
}

function Invoke-WincSftpHostKeyPscpProbe {
    param(
        [string]$HostName,
        [int]$Port,
        [string]$Username,
        [string]$PscpPath
    )

    if ([string]::IsNullOrWhiteSpace($PscpPath) -or -not (Test-Path -LiteralPath $PscpPath -PathType Leaf)) {
        throw '找不到 pscp.exe，无法读取主机指纹。'
    }

    $dummy = Join-Path ([System.IO.Path]::GetTempPath()) ('winc-sftp-probe-' + [guid]::NewGuid().ToString('N') + '.txt')
    try {
        $utf8 = New-Object System.Text.UTF8Encoding $false
        [System.IO.File]::WriteAllText($dummy, 'probe', $utf8)
        $hostTarget = Format-WincSftpHostTarget -Username $Username -HostName $HostName
        $remoteSpec = $hostTarget + ':winc-sftp-hostkey-probe'
        $args = @(
            '-batch',
            '-sftp',
            '-P', [string]$Port,
            $dummy,
            $remoteSpec
        )
        $result = Invoke-WincSftpProcess -FilePath $PscpPath -ArgumentList $args -Password '' -TimeoutSeconds 20
        return ConvertFrom-WincSftpPscpHostKeyOutput -Output $result.Output
    } finally {
        Remove-Item -LiteralPath $dummy -Force -ErrorAction SilentlyContinue
    }
}

function Invoke-WincSftpSshKeyscan {
    param(
        [string]$Tool,
        [string]$HostName,
        [int]$Port,
        [switch]$UseTimeoutFlag
    )
    $scanHost = $HostName
    if ($scanHost.StartsWith('[') -and $scanHost.EndsWith(']')) {
        $scanHost = $scanHost.Substring(1, $scanHost.Length - 2)
    }
    $argumentList = @('-p', [string]$Port)
    if ($UseTimeoutFlag) {
        $argumentList = @('-T', '8') + $argumentList
    }
    $argumentList += $scanHost
    return Invoke-WincSftpProcess -FilePath $Tool -ArgumentList $argumentList -Password '' -TimeoutSeconds 12
}

function Test-WincSftpKeyscanTimeoutFlagRejected {
    param([string]$Output)
    if ([string]::IsNullOrWhiteSpace($Output)) { return $false }
    return $Output -match '(?i)unknown option|illegal option|invalid option|unrecognized option|usage:.*ssh-keyscan'
}

function Get-WincSftpLiveHostKeysFromKeyscan {
    param(
        [string]$HostName,
        [int]$Port
    )
    $tool = Find-WincSftpSshKeyscan
    if ([string]::IsNullOrWhiteSpace($tool)) {
        return @()
    }
    $useTimeout = $true
    for ($i = 0; $i -lt 2; $i++) {
        try {
            $result = Invoke-WincSftpSshKeyscan -Tool $tool -HostName $HostName -Port $Port -UseTimeoutFlag:$useTimeout
            $parsed = @(ConvertFrom-WincSftpKeyscanOutput -Output $result.Output -HostName $HostName -Port $Port -AcceptAnyHost)
            if ($parsed.Count -gt 0) {
                return $parsed
            }
            if ($useTimeout -and (Test-WincSftpKeyscanTimeoutFlagRejected -Output $result.Output)) {
                $useTimeout = $false
                continue
            }
            return @()
        } catch {
            $message = [string]$_.Exception.Message
            if ($useTimeout -and ($message -match '(?i)unknown option|illegal option|invalid option|unrecognized option')) {
                $useTimeout = $false
                continue
            }
            return @()
        }
    }
    return @()
}

function Get-WincSftpLiveHostKeys {
    param(
        [string]$HostName,
        [int]$Port
    )
    if ($null -ne $script:WincSftpHostKeyLiveFetchHandler) {
        return @(& $script:WincSftpHostKeyLiveFetchHandler $HostName $Port)
    }
    $liveKeys = @(Get-WincSftpLiveHostKeysFromKeyscan -HostName $HostName -Port $Port)
    if ($liveKeys.Count -gt 0) {
        return $liveKeys
    }
    return @(Get-WincSftpLiveHostKeysFromSsh -HostName $HostName -Port $Port)
}

function Get-WincSftpStoredHostKeyDisplays {
    param($StoredKeys)
    $displays = New-Object System.Collections.Generic.List[string]
    foreach ($item in @($StoredKeys)) {
        if ($null -eq $item) { continue }
        $puttyType = [string]$item.PuttyType
        $puttyValue = [string]$item.PuttyValue
        try {
            $converted = ConvertFrom-WincSftpStoredHostKey -PuttyType $puttyType -PuttyValue $puttyValue
            [void]$displays.Add([string]$converted.Display)
        } catch {
            if ([string]::IsNullOrWhiteSpace($puttyType) -and [string]::IsNullOrWhiteSpace($puttyValue)) {
                continue
            }
            [void]$displays.Add(($puttyType + ' ' + $puttyValue).Trim())
        }
    }
    return $displays.ToArray()
}

function Format-WincSftpHostKeyLines {
    param(
        [string]$Title,
        [string[]]$Items
    )
    $lines = New-Object System.Collections.Generic.List[string]
    [void]$lines.Add($Title)
    if ($Items -and $Items.Count -gt 0) {
        foreach ($item in $Items) {
            [void]$lines.Add('  ' + $item)
        }
    } else {
        [void]$lines.Add('  （未能解析指纹文本，请取消并核对服务器。）')
    }
    return $lines.ToArray()
}

function Format-WincSftpHostKeyPrompt {
    param(
        [string]$HostName,
        [int]$Port,
        [string[]]$Fingerprints
    )
    $lines = New-Object System.Collections.Generic.List[string]
    [void]$lines.Add('首次连接该服务器，或 PuTTY 尚未保存其主机指纹。')
    [void]$lines.Add('')
    [void]$lines.Add('主机：' + $HostName)
    [void]$lines.Add('端口：' + $Port)
    foreach ($line in @(Format-WincSftpHostKeyLines -Title '指纹：' -Items $Fingerprints)) {
        [void]$lines.Add($line)
    }
    [void]$lines.Add('')
    [void]$lines.Add('请核对这些信息。确认后才会写入 PuTTY 的信任记录并继续上传。')
    [void]$lines.Add('关闭此窗口或选择取消，都不会保存指纹。')
    return ($lines -join [Environment]::NewLine)
}

function Format-WincSftpChangedHostKeyPrompt {
    param(
        [string]$HostName,
        [int]$Port,
        [string[]]$SavedFingerprints,
        [string[]]$CurrentFingerprints
    )
    $lines = New-Object System.Collections.Generic.List[string]
    [void]$lines.Add('该服务器的主机指纹与 PuTTY 已保存的记录不一致。')
    [void]$lines.Add('')
    [void]$lines.Add('主机：' + $HostName)
    [void]$lines.Add('端口：' + $Port)
    foreach ($line in @(Format-WincSftpHostKeyLines -Title '已保存指纹：' -Items $SavedFingerprints)) {
        [void]$lines.Add($line)
    }
    foreach ($line in @(Format-WincSftpHostKeyLines -Title '当前指纹：' -Items $CurrentFingerprints)) {
        [void]$lines.Add($line)
    }
    [void]$lines.Add('')
    [void]$lines.Add('请核对这些信息。确认替换后，才会改写 PuTTY 的信任记录并继续上传。')
    [void]$lines.Add('关闭此窗口或选择取消，都不会改写已保存的指纹。')
    return ($lines -join [Environment]::NewLine)
}

function Get-WincSftpPowerShellPath {
    try {
        $current = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
        if (-not [string]::IsNullOrWhiteSpace($current) -and (Test-Path -LiteralPath $current -PathType Leaf)) {
            return $current
        }
    } catch {
    }
    $command = Get-Command 'powershell.exe' -ErrorAction SilentlyContinue
    if ($command -and $command.Source -and (Test-Path -LiteralPath $command.Source -PathType Leaf)) {
        return $command.Source
    }
    $command = Get-Command 'powershell' -ErrorAction SilentlyContinue
    if ($command -and $command.Source -and (Test-Path -LiteralPath $command.Source -PathType Leaf)) {
        return $command.Source
    }
    throw '找不到 PowerShell，无法显示主机指纹确认窗口。'
}

function Show-WincSftpHostKeyDialog {
    param(
        [string]$Title,
        [string]$Message,
        [string]$OkText,
        [int]$Width = 620,
        [int]$Height = 360
    )

    $isWindows = $false
    try {
        $isWindows = [System.Runtime.InteropServices.RuntimeInformation]::IsOSPlatform([System.Runtime.InteropServices.OSPlatform]::Windows)
    } catch {
        $isWindows = ($env:OS -eq 'Windows_NT')
    }
    if (-not $isWindows) {
        throw '当前环境无法显示主机指纹确认窗口。'
    }

    $dialogScript = Join-Path $PSScriptRoot 'HostKeyDialog.ps1'
    if (-not (Test-Path -LiteralPath $dialogScript -PathType Leaf)) {
        throw '找不到主机指纹确认窗口脚本。'
    }

    $token = [guid]::NewGuid().ToString('N')
    $messageFile = Join-Path ([System.IO.Path]::GetTempPath()) ('winc-sftp-dialog-' + $token + '.txt')
    $resultFile = Join-Path ([System.IO.Path]::GetTempPath()) ('winc-sftp-dialog-' + $token + '.result')
    $utf8Bom = New-Object System.Text.UTF8Encoding $true
    [System.IO.File]::WriteAllText($messageFile, $Message, $utf8Bom)

    $timeoutSeconds = 600
    if ($null -ne $script:WincSftpHostKeyDialogTimeoutSeconds -and [int]$script:WincSftpHostKeyDialogTimeoutSeconds -gt 0) {
        $timeoutSeconds = [int]$script:WincSftpHostKeyDialogTimeoutSeconds
    }

    try {
        $powershellPath = Get-WincSftpPowerShellPath
        $argumentList = @(
            '-NoProfile',
            '-STA',
            '-ExecutionPolicy', 'Bypass',
            '-File', $dialogScript,
            '-Title', $Title,
            '-MessageFile', $messageFile,
            '-OkText', $OkText,
            '-ResultFile', $resultFile,
            '-Width', [string]$Width,
            '-Height', [string]$Height
        )
        $quoted = foreach ($arg in $argumentList) {
            ConvertTo-WincSftpWindowsArgument $arg
        }
        $start = New-Object System.Diagnostics.ProcessStartInfo
        $start.FileName = $powershellPath
        $start.Arguments = ($quoted -join ' ')
        $start.UseShellExecute = $false
        $start.RedirectStandardOutput = $true
        $start.RedirectStandardError = $true
        $start.CreateNoWindow = $false
        $process = New-Object System.Diagnostics.Process
        $process.StartInfo = $start
        [void]$process.Start()
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit($timeoutSeconds * 1000)) {
            try { $process.Kill() } catch { }
            try { $process.WaitForExit() } catch { }
            throw '主机指纹确认窗口超时，已取消上传。'
        }
        $stdout = $stdoutTask.Result
        $stderr = $stderrTask.Result
        $detail = (($stderr, $stdout) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) -join [Environment]::NewLine

        $resultText = ''
        if (Test-Path -LiteralPath $resultFile -PathType Leaf) {
            $resultText = [System.IO.File]::ReadAllText($resultFile).Trim()
        }
        if ($resultText -eq 'OK') {
            return $true
        }
        if ($resultText -eq 'CANCEL') {
            return $false
        }
        if ($resultText.StartsWith('ERROR:')) {
            $reason = $resultText.Substring(6).Trim()
            if ([string]::IsNullOrWhiteSpace($reason)) {
                $reason = '无法显示主机指纹确认窗口。'
            }
            throw $reason
        }
        if ($process.ExitCode -ne 0) {
            $reason = '主机指纹确认窗口异常退出。'
            if (-not [string]::IsNullOrWhiteSpace($detail)) {
                $reason = $reason + [Environment]::NewLine + $detail
            }
            throw $reason
        }
        throw '主机指纹确认窗口没有返回结果，已取消上传。'
    } finally {
        Remove-Item -LiteralPath $messageFile -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $resultFile -Force -ErrorAction SilentlyContinue
    }
}

function Confirm-WincSftpUnknownHostKey {
    param(
        [string]$HostName,
        [int]$Port,
        [string[]]$Fingerprints
    )

    if ($null -ne $script:WincSftpHostKeyConfirmHandler) {
        return [bool](& $script:WincSftpHostKeyConfirmHandler $HostName $Port $Fingerprints)
    }

    $message = Format-WincSftpHostKeyPrompt -HostName $HostName -Port $Port -Fingerprints $Fingerprints
    return Show-WincSftpHostKeyDialog -Title '确认主机指纹' -Message $message -OkText '信任并上传' -Width 620 -Height 360
}

function Confirm-WincSftpChangedHostKey {
    param(
        [string]$HostName,
        [int]$Port,
        [string[]]$SavedFingerprints,
        [string[]]$CurrentFingerprints
    )

    if ($null -ne $script:WincSftpHostKeyMismatchConfirmHandler) {
        return [bool](& $script:WincSftpHostKeyMismatchConfirmHandler $HostName $Port $SavedFingerprints $CurrentFingerprints)
    }

    $message = Format-WincSftpChangedHostKeyPrompt -HostName $HostName -Port $Port -SavedFingerprints $SavedFingerprints -CurrentFingerprints $CurrentFingerprints
    return Show-WincSftpHostKeyDialog -Title '主机指纹不一致' -Message $message -OkText '替换并上传' -Width 680 -Height 480
}

function Compare-WincSftpHostKeys {
    param(
        $StoredKeys,
        $LiveKeys
    )
    $stored = @($StoredKeys)
    $live = @($LiveKeys)
    if ($stored.Count -eq 0) {
        return 'Unknown'
    }
    if ($live.Count -eq 0) {
        return 'Unknown'
    }
    foreach ($item in $stored) {
        $match = $live | Where-Object { $_.PuttyType -eq $item.PuttyType } | Select-Object -First 1
        if ($null -eq $match) {
            return 'Mismatch'
        }
        if (-not ([string]$match.PuttyValue).Equals([string]$item.PuttyValue, [System.StringComparison]::OrdinalIgnoreCase)) {
            return 'Mismatch'
        }
    }
    return 'Trusted'
}

function Get-WincSftpHostKeyProbe {
    param(
        [string]$HostName,
        [int]$Port,
        [string]$Username,
        [string]$PscpPath
    )

    if ($null -ne $script:WincSftpHostKeyProbeHandler) {
        return & $script:WincSftpHostKeyProbeHandler $HostName $Port $Username $PscpPath
    }

    $liveKeys = @(Get-WincSftpLiveHostKeys -HostName $HostName -Port $Port)
    $stored = @(Get-WincSftpStoredHostKeys -HostName $HostName -Port $Port)

    if ($liveKeys.Count -gt 0) {
        $fingerprints = @($liveKeys | ForEach-Object { $_.Display })
        if ($stored.Count -eq 0) {
            return [pscustomobject]@{
                Status       = 'Unknown'
                Fingerprints = $fingerprints
                LiveKeys     = $liveKeys
                Output       = ''
            }
        }
        $cmp = Compare-WincSftpHostKeys -StoredKeys $stored -LiveKeys $liveKeys
        return [pscustomobject]@{
            Status       = $cmp
            Fingerprints = $fingerprints
            LiveKeys     = $liveKeys
            Output       = ''
        }
    }

    $pscpProbe = Invoke-WincSftpHostKeyPscpProbe -HostName $HostName -Port $Port -Username $Username -PscpPath $PscpPath
    return [pscustomobject]@{
        Status       = $pscpProbe.Status
        Fingerprints = $pscpProbe.Fingerprints
        LiveKeys     = @()
        Output       = $pscpProbe.Output
    }
}

function Get-WincSftpLiveHostKeysAfterConfirm {
    param(
        $Probe,
        [string]$HostName,
        [int]$Port
    )

    $liveKeys = @()
    if ($Probe.PSObject.Properties['LiveKeys'] -and $Probe.LiveKeys) {
        $liveKeys = @($Probe.LiveKeys | Where-Object { $null -ne $_ -and $_.PuttyType -and $_.PuttyValue })
    }
    if ($liveKeys.Count -eq 0) {
        # 确认前若只从 pscp 读到展示用指纹，这里必须再用与首次相同的完整公钥读取办法。
        if ($null -ne $script:WincSftpHostKeyLiveFetchHandler) {
            $liveKeys = @(Get-WincSftpLiveHostKeys -HostName $HostName -Port $Port)
        } elseif ($null -eq $script:WincSftpHostKeyProbeHandler) {
            $liveKeys = @(Get-WincSftpLiveHostKeys -HostName $HostName -Port $Port)
        }
    }
    return $liveKeys
}

function Complete-WincSftpConfirmedHostKeys {
    param(
        [string]$HostName,
        [int]$Port,
        $LiveKeys,
        $StoredKeys,
        [switch]$ReplaceExisting
    )

    $live = @($LiveKeys)
    if ($live.Count -eq 0) {
        throw '确认后无法读取当前主机指纹，未能改写信任记录，已取消上传。未能取得可写入 PuTTY 的主机公钥。'
    }

    $wroteTypes = @{}
    $wrote = $false
    foreach ($key in $live) {
        if ($key.PuttyType -and $key.PuttyValue) {
            Save-WincSftpStoredHostKey -HostName $HostName -Port $Port -PuttyType $key.PuttyType -PuttyValue $key.PuttyValue
            $wroteTypes[[string]$key.PuttyType] = $true
            $wrote = $true
        }
    }
    if (-not $wrote) {
        throw '确认后无法写入主机指纹信任记录，已取消上传。'
    }

    if ($ReplaceExisting) {
        foreach ($old in @($StoredKeys)) {
            if ($null -eq $old) { continue }
            if ($old.PuttyType -and -not $wroteTypes.ContainsKey([string]$old.PuttyType)) {
                Remove-WincSftpStoredHostKeyEntry -Entry $old -HostName $HostName -Port $Port
            }
        }
    }

    $storedAfter = @(Get-WincSftpStoredHostKeys -HostName $HostName -Port $Port)
    $cmp = Compare-WincSftpHostKeys -StoredKeys $storedAfter -LiveKeys $live
    if ($cmp -ne 'Trusted') {
        throw '确认后未能写入主机指纹信任记录，已取消上传。'
    }

    return [pscustomobject]@{ AcceptHostKeyOnce = $false }
}

function ConvertTo-WincSftpAfterConfirmError {
    param([string]$Message)
    if ([string]::IsNullOrWhiteSpace($Message)) {
        return '确认窗口返回后失败：上传没有完成。'
    }
    if ($Message.StartsWith('确认窗口返回后失败：') -or $Message.StartsWith('确认后')) {
        return $Message
    }
    return ('确认窗口返回后失败：' + $Message)
}

function Assert-WincSftpHostKeyTrusted {
    param(
        [string]$HostName,
        [int]$Port,
        [string]$Username,
        [string]$PscpPath,
        [switch]$VerifyLive
    )

    # 已有 PuTTY 信任记录时，先交给随后的 pscp -batch 核对。
    # 只有未知指纹，或上传时发现需要核对，才额外连服务器读取指纹。
    if (-not $VerifyLive) {
        $storedQuick = @(Get-WincSftpStoredHostKeys -HostName $HostName -Port $Port)
        if ($storedQuick.Count -gt 0) {
            return [pscustomobject]@{ AcceptHostKeyOnce = $false }
        }
    }

    $probe = Get-WincSftpHostKeyProbe -HostName $HostName -Port $Port -Username $Username -PscpPath $PscpPath
    $status = [string]$probe.Status
    $fingerprints = @()
    if ($probe.PSObject.Properties['Fingerprints'] -and $probe.Fingerprints) {
        $fingerprints = @($probe.Fingerprints)
    }

    if ($status -eq 'Trusted') {
        return [pscustomobject]@{ AcceptHostKeyOnce = $false }
    }

    if ($status -eq 'Mismatch') {
        $stored = @(Get-WincSftpStoredHostKeys -HostName $HostName -Port $Port)
        $savedFingerprints = @(Get-WincSftpStoredHostKeyDisplays -StoredKeys $stored)
        $currentFingerprints = $fingerprints
        if ($currentFingerprints.Count -eq 0 -and $probe.PSObject.Properties['LiveKeys'] -and $probe.LiveKeys) {
            $currentFingerprints = @($probe.LiveKeys | ForEach-Object { $_.Display })
        }

        # 确认前不得改写已保存指纹。
        $accepted = Confirm-WincSftpChangedHostKey -HostName $HostName -Port $Port -SavedFingerprints $savedFingerprints -CurrentFingerprints $currentFingerprints
        if (-not $accepted) {
            throw '未确认替换主机指纹，已取消上传。已保存的指纹保持不变。'
        }

        try {
            $liveKeys = @(Get-WincSftpLiveHostKeysAfterConfirm -Probe $probe -HostName $HostName -Port $Port)
            if (-not (Test-WincSftpConfirmedFingerprintsMatch -ConfirmedFingerprints $currentFingerprints -LiveKeys $liveKeys)) {
                throw '确认后主机指纹已变化，已取消上传。'
            }
            return Complete-WincSftpConfirmedHostKeys -HostName $HostName -Port $Port -LiveKeys $liveKeys -StoredKeys $stored -ReplaceExisting
        } catch {
            throw (ConvertTo-WincSftpAfterConfirmError -Message $_.Exception.Message)
        }
    }

    if ($status -ne 'Unknown') {
        $reason = '无法读取主机指纹。'
        if ($probe.PSObject.Properties['Output'] -and -not [string]::IsNullOrWhiteSpace([string]$probe.Output)) {
            $reason = $reason + [Environment]::NewLine + [string]$probe.Output
        }
        throw $reason
    }

    $accepted = Confirm-WincSftpUnknownHostKey -HostName $HostName -Port $Port -Fingerprints $fingerprints
    if (-not $accepted) {
        throw '未确认主机指纹，已取消上传。'
    }

    try {
        $liveKeys = @(Get-WincSftpLiveHostKeysAfterConfirm -Probe $probe -HostName $HostName -Port $Port)
        if (-not (Test-WincSftpConfirmedFingerprintsMatch -ConfirmedFingerprints $fingerprints -LiveKeys $liveKeys)) {
            throw '确认后主机指纹已变化，已取消上传。'
        }
        return Complete-WincSftpConfirmedHostKeys -HostName $HostName -Port $Port -LiveKeys $liveKeys -StoredKeys @()
    } catch {
        throw (ConvertTo-WincSftpAfterConfirmError -Message $_.Exception.Message)
    }
}
