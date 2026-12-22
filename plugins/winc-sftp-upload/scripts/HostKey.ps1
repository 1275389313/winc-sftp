# 主机指纹：读取 PuTTY 信任记录、探测当前指纹、询问用户、确认后写入。
# 不读取、不传递登录密码。

Set-StrictMode -Version Latest

$script:WincSftpHostKeyProbeHandler = $null
$script:WincSftpHostKeyConfirmHandler = $null
$script:WincSftpHostKeyMemoryStore = $null
$script:WincSftpHostKeyStorePath = $null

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
        [int]$Port
    )
    $keys = New-Object System.Collections.Generic.List[object]
    if ([string]::IsNullOrWhiteSpace($Output)) {
        return @()
    }
    foreach ($line in ($Output -split '\r?\n')) {
        $trim = $line.Trim()
        if ([string]::IsNullOrWhiteSpace($trim) -or $trim.StartsWith('#')) { continue }
        $parts = $trim -split '\s+', 3
        if ($parts.Count -lt 3) { continue }
        $hostField = $parts[0]
        $matched = $false
        if ($hostField -eq $HostName) { $matched = $true }
        if ($hostField -eq ('[' + $HostName + ']:' + $Port)) { $matched = $true }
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
    $windows = Join-Path $env:SystemRoot 'System32\OpenSSH\ssh-keyscan.exe'
    if ($env:SystemRoot -and (Test-Path -LiteralPath $windows -PathType Leaf)) {
        return $windows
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

function Get-WincSftpLiveHostKeysFromKeyscan {
    param(
        [string]$HostName,
        [int]$Port
    )
    $tool = Find-WincSftpSshKeyscan
    if ([string]::IsNullOrWhiteSpace($tool)) {
        return @()
    }
    try {
        $result = Invoke-WincSftpProcess -FilePath $tool -ArgumentList @('-T', '8', '-p', [string]$Port, $HostName) -Password '' -TimeoutSeconds 12
    } catch {
        return @()
    }
    return @(ConvertFrom-WincSftpKeyscanOutput -Output $result.Output -HostName $HostName -Port $Port)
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
    [void]$lines.Add('指纹：')
    if ($Fingerprints -and $Fingerprints.Count -gt 0) {
        foreach ($fp in $Fingerprints) {
            [void]$lines.Add('  ' + $fp)
        }
    } else {
        [void]$lines.Add('  （未能解析指纹文本，请取消并核对服务器。）')
    }
    [void]$lines.Add('')
    [void]$lines.Add('请核对这些信息。确认后才会写入 PuTTY 的信任记录并继续上传。')
    [void]$lines.Add('关闭此窗口或选择取消，都不会保存指纹。')
    return ($lines -join [Environment]::NewLine)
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
    $isWindows = $false
    try {
        $isWindows = [System.Runtime.InteropServices.RuntimeInformation]::IsOSPlatform([System.Runtime.InteropServices.OSPlatform]::Windows)
    } catch {
        $isWindows = ($env:OS -eq 'Windows_NT')
    }
    if (-not $isWindows) {
        throw '当前环境无法显示主机指纹确认窗口。'
    }

    $code = {
        param($Text)
        Add-Type -AssemblyName System.Windows.Forms
        Add-Type -AssemblyName System.Drawing
        $form = New-Object System.Windows.Forms.Form
        $form.Text = '确认主机指纹'
        $form.StartPosition = 'CenterScreen'
        $form.FormBorderStyle = 'FixedDialog'
        $form.MaximizeBox = $false
        $form.MinimizeBox = $false
        $form.ShowInTaskbar = $true
        $form.TopMost = $true
        $form.Width = 620
        $form.Height = 360
        $form.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)

        $box = New-Object System.Windows.Forms.TextBox
        $box.Multiline = $true
        $box.ReadOnly = $true
        $box.ScrollBars = 'Vertical'
        $box.BorderStyle = 'None'
        $box.BackColor = $form.BackColor
        $box.Left = 16
        $box.Top = 16
        $box.Width = 570
        $box.Height = 240
        $box.Text = $Text
        $form.Controls.Add($box)

        $ok = New-Object System.Windows.Forms.Button
        $ok.Text = '信任并上传'
        $ok.Left = 330
        $ok.Top = 270
        $ok.Width = 120
        $ok.DialogResult = [System.Windows.Forms.DialogResult]::OK
        $form.AcceptButton = $ok
        $form.Controls.Add($ok)

        $cancel = New-Object System.Windows.Forms.Button
        $cancel.Text = '取消'
        $cancel.Left = 466
        $cancel.Top = 270
        $cancel.Width = 120
        $cancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
        $form.CancelButton = $cancel
        $form.Controls.Add($cancel)

        $result = $form.ShowDialog()
        $form.Dispose()
        return ($result -eq [System.Windows.Forms.DialogResult]::OK)
    }

    if ([System.Threading.Thread]::CurrentThread.GetApartmentState() -eq 'STA') {
        return [bool](& $code $message)
    }

    $runspace = [runspacefactory]::CreateRunspace()
    $runspace.ApartmentState = 'STA'
    $runspace.Open()
    try {
        $ps = [powershell]::Create()
        $ps.Runspace = $runspace
        [void]$ps.AddScript($code).AddArgument($message)
        $output = $ps.Invoke()
        if ($ps.HadErrors) {
            throw '无法显示主机指纹确认窗口。'
        }
        return [bool]($output | Select-Object -Last 1)
    } finally {
        $runspace.Close()
        $runspace.Dispose()
    }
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

    $liveKeys = @(Get-WincSftpLiveHostKeysFromKeyscan -HostName $HostName -Port $Port)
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

function Assert-WincSftpHostKeyTrusted {
    param(
        [string]$HostName,
        [int]$Port,
        [string]$Username,
        [string]$PscpPath
    )

    $probe = Get-WincSftpHostKeyProbe -HostName $HostName -Port $Port -Username $Username -PscpPath $PscpPath
    $status = [string]$probe.Status
    $fingerprints = @()
    if ($probe.PSObject.Properties['Fingerprints'] -and $probe.Fingerprints) {
        $fingerprints = @($probe.Fingerprints)
    }

    if ($status -eq 'Mismatch') {
        $detail = '主机指纹与 PuTTY 已保存的记录不一致，已拒绝上传。不会改写已保存的指纹。'
        $detail += [Environment]::NewLine + '主机：' + $HostName + '  端口：' + $Port
        if ($fingerprints.Count -gt 0) {
            $detail += [Environment]::NewLine + '当前指纹：' + ($fingerprints -join '；')
        }
        throw $detail
    }

    if ($status -eq 'Trusted') {
        return [pscustomobject]@{ AcceptHostKeyOnce = $false }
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

    $liveKeys = @()
    if ($probe.PSObject.Properties['LiveKeys'] -and $probe.LiveKeys) {
        $liveKeys = @($probe.LiveKeys)
    }
    if ($liveKeys.Count -eq 0) {
        $liveKeys = @(Get-WincSftpLiveHostKeysFromKeyscan -HostName $HostName -Port $Port)
    }

    $wrote = $false
    foreach ($key in $liveKeys) {
        if ($key.PuttyType -and $key.PuttyValue) {
            Save-WincSftpStoredHostKey -HostName $HostName -Port $Port -PuttyType $key.PuttyType -PuttyValue $key.PuttyValue
            $wrote = $true
        }
    }

    if ($wrote) {
        return [pscustomobject]@{ AcceptHostKeyOnce = $false }
    }

    # 没法直接写入注册表时，交给随后的 pscp 在用户已确认后保存指纹。
    return [pscustomobject]@{ AcceptHostKeyOnce = $true }
}
