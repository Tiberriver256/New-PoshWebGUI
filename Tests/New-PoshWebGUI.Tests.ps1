#Requires -Modules Pester
<#
.SYNOPSIS
    Behavioral and packaging tests for New-PoshWebGUI.
#>

BeforeAll {
    Add-Type -AssemblyName System.Net.Http

    $script:ModuleRoot = Split-Path -Path $PSScriptRoot -Parent
    $script:ManifestPath = Join-Path -Path $script:ModuleRoot -ChildPath 'New-PoshWebGUI.psd1'
    $script:MainScriptPath = Join-Path -Path $script:ModuleRoot -ChildPath 'New-PoshWebGUI.ps1'
    $script:ExamplePath = Join-Path -Path (Join-Path -Path $script:ModuleRoot -ChildPath 'Examples') -ChildPath 'SimpleTaskManager.ps1'
    $script:Learning4Path = Join-Path -Path (Join-Path -Path $script:ModuleRoot -ChildPath 'Learning') -ChildPath '4_GettingToTheGUI.ps1'

    Import-Module -Name $script:ManifestPath -Force

    function Get-FreeTcpPort {
        $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        try {
            $listener.Start()
            return ([System.Net.IPEndPoint]$listener.LocalEndpoint).Port
        }
        finally {
            $listener.Stop()
        }
    }

    function Invoke-TestHttp {
        param(
            [Parameter(Mandatory = $true)]
            [string]$Uri,

            [Parameter()]
            [int]$TimeoutSec = 10
        )

        $handler = [System.Net.Http.HttpClientHandler]::new()
        $handler.AllowAutoRedirect = $false
        $handler.UseProxy = $false
        $client = [System.Net.Http.HttpClient]::new($handler)
        $client.Timeout = [TimeSpan]::FromSeconds($TimeoutSec)
        $response = $null
        try {
            $response = $client.GetAsync($Uri).GetAwaiter().GetResult()
            $bytes = [byte[]]@()
            if ($null -ne $response.Content) {
                $bytes = $response.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult()
            }
            $contentType = ''
            if ($null -ne $response.Content -and $null -ne $response.Content.Headers.ContentType) {
                $contentType = $response.Content.Headers.ContentType.ToString()
            }
            $location = ''
            if ($null -ne $response.Headers.Location) {
                $location = $response.Headers.Location.OriginalString
            }

            return [PSCustomObject]@{
                StatusCode  = [int]$response.StatusCode
                ContentType = $contentType
                Location    = $location
                Content     = [System.Text.Encoding]::UTF8.GetString($bytes)
                RawBytes    = [byte[]]$bytes
            }
        }
        finally {
            if ($null -ne $response) { $response.Dispose() }
            $client.Dispose()
            $handler.Dispose()
        }
    }

    function Start-TestServer {
        [CmdletBinding(SupportsShouldProcess = $true)]
        param(
            [Parameter(Mandatory = $true)]
            [scriptblock]$ScriptBlock,

            [Parameter()]
            [string]$KillToken = ([System.Guid]::NewGuid().ToString('N'))
        )

        $port = Get-FreeTcpPort
        if (-not $PSCmdlet.ShouldProcess("http://localhost:$port/", 'Start test server')) {
            return $null
        }
        $runspace = [runspacefactory]::CreateRunspace()
        $runspace.Open()

        # Pass the handler as a literal { ... } scriptblock inside the caller runspace
        # so every live test exercises module-boundary InvokeWithContext resolution.
        $runnerSource = @"
param(`$ManifestPath, `$Port, `$KillToken)
Import-Module -Name `$ManifestPath -Force
Start-PoshWebGUI -Port `$Port -KillToken `$KillToken -NoGUI -ScriptBlock {
$($ScriptBlock.ToString())
}
"@

        $ps = [powershell]::Create()
        $ps.Runspace = $runspace
        [void]$ps.AddScript($runnerSource).AddArgument($script:ManifestPath).AddArgument($port).AddArgument($KillToken)
        $handle = $ps.BeginInvoke()

        $baseUrl = "http://localhost:$port"
        $deadline = (Get-Date).AddSeconds(10)
        $ready = $false

        while ((Get-Date) -lt $deadline) {
            if ($handle.IsCompleted) {
                $errors = @($ps.Streams.Error | ForEach-Object { $_.ToString() })
                try { [void]$ps.EndInvoke($handle) } catch { $errors += $_.Exception.Message }
                $ps.Dispose()
                $runspace.Close()
                $runspace.Dispose()
                throw "Test server exited before becoming ready on port ${port}: $($errors -join '; ')"
            }

            try {
                $probe = Invoke-TestHttp -Uri "$baseUrl/favicon.ico" -TimeoutSec 2
                if ($probe.StatusCode -eq 204) {
                    $ready = $true
                    break
                }
            }
            catch {
                Start-Sleep -Milliseconds 50
            }
        }

        if (-not $ready) {
            try { $ps.Stop() } catch { $null = $_ }
            $ps.Dispose()
            $runspace.Close()
            $runspace.Dispose()
            throw "Test server on port $port did not become ready within 10 seconds."
        }

        return [PSCustomObject]@{
            Port       = $port
            BaseUrl    = $baseUrl
            KillToken  = $KillToken
            PowerShell = $ps
            Runspace   = $runspace
            Handle     = $handle
        }
    }

    function Stop-TestServer {
        [CmdletBinding(SupportsShouldProcess = $true)]
        param(
            [Parameter()]
            [object]$Server
        )

        if ($null -eq $Server) { return }
        if (-not $PSCmdlet.ShouldProcess($Server.BaseUrl, 'Stop test server')) {
            return
        }

        try {
            $escaped = [System.Uri]::EscapeDataString($Server.KillToken)
            [void](Invoke-TestHttp -Uri "$($Server.BaseUrl)/kill?token=$escaped" -TimeoutSec 3)
        }
        catch {
            $null = $_
        }

        try {
            if (-not $Server.Handle.AsyncWaitHandle.WaitOne(5000)) {
                $Server.PowerShell.Stop()
            }
            [void]$Server.PowerShell.EndInvoke($Server.Handle)
        }
        catch {
            $null = $_
        }
        finally {
            $Server.PowerShell.Dispose()
            $Server.Runspace.Close()
            $Server.Runspace.Dispose()
        }
    }

    function Invoke-ExpectException {
        param(
            [Parameter(Mandatory = $true)]
            [string]$Code,

            [Parameter()]
            [int]$TimeoutMs = 5000
        )

        $runspace = [runspacefactory]::CreateRunspace()
        $runspace.Open()
        $ps = [powershell]::Create()
        $ps.Runspace = $runspace
        $wrapper = @"
param(`$ManifestPath)
Import-Module -Name `$ManifestPath -Force
try {
    $Code
    return `$null
}
catch {
    return `$_.Exception
}
"@
        $timedOut = $false
        try {
            [void]$ps.AddScript($wrapper).AddArgument($script:ManifestPath)
            $handle = $ps.BeginInvoke()
            if (-not $handle.AsyncWaitHandle.WaitOne($TimeoutMs)) {
                $timedOut = $true
                [void]$ps.BeginStop($null, $null)
                throw "Command did not fail within ${TimeoutMs}ms: $Code"
            }
            $output = $ps.EndInvoke($handle)
            if ($output.Count -gt 0) {
                return $output[0]
            }
            return $null
        }
        finally {
            if (-not $timedOut) {
                $ps.Dispose()
                $runspace.Close()
                $runspace.Dispose()
            }
        }
    }
}

Describe 'Packaging and hygiene' {
    It 'passes Test-ModuleManifest with expected exports and zero external dependencies' {
        $manifest = Test-ModuleManifest -Path $script:ManifestPath -ErrorAction Stop
        $manifest.RootModule | Should -Be 'New-PoshWebGUI.psm1'
        $manifest.ExportedFunctions.Keys | Should -Contain 'Start-PoshWebGUI'
        $manifest.ExportedFunctions.Keys | Should -Contain 'Get-PoshWebGUIQueryValue'
        $manifest.RequiredModules | Should -BeNullOrEmpty
        $manifest.RequiredAssemblies | Should -BeNullOrEmpty
    }

    It 'has no hardcoded machine paths or obsolete WPF/HTTP APIs in module and scripts' {
        $mainSource = Get-Content -Path $script:MainScriptPath -Raw
        $exampleSource = Get-Content -Path $script:ExamplePath -Raw
        $learningSource = Get-Content -Path $script:Learning4Path -Raw

        foreach ($text in @($mainSource, $exampleSource, $learningSource)) {
            $text | Should -Not -Match 'C:\\cms'
            $text | Should -Not -Match 'Haworth\.ico'
        }

        $mainSource | Should -Not -Match 'LoadWithPartialName'
        $mainSource | Should -Not -Match 'System\.Net\.WebClient'
        $mainSource | Should -Not -Match 'XamlReader'
        $mainSource | Should -Not -Match 'XmlNodeReader'
    }

    It 'wires WindowTitle cleanly in Learning/4 without undefined GUITitle' {
        $learningSource = Get-Content -Path $script:Learning4Path -Raw
        $learningSource | Should -Not -Match '\$GUITitle'
        $learningSource | Should -Match '\$form\.text = \$WindowTitle'
    }

    It 'uses valid HTML5 and safe escaping in Examples/SimpleTaskManager.ps1' {
        $exampleSource = Get-Content -Path $script:ExamplePath -Raw
        $exampleSource | Should -Match '<!DOCTYPE html>'
        $exampleSource | Should -Match 'charset=["'']?utf-8["'']?'
        $exampleSource | Should -Match 'X-UA-Compatible'
        $exampleSource | Should -Not -Match '</input>'
        $exampleSource | Should -Match 'HtmlEncode'
        $exampleSource | Should -Match 'WildcardPattern\]::Escape'
    }
}

Describe 'Parameter validation and platform guard' {
    It 'rejects out-of-range Port values' {
        Invoke-ExpectException -Code "Start-PoshWebGUI -ScriptBlock { 'ok' } -Port 0 -NoGUI" | Should -BeOfType ([System.Management.Automation.ParameterBindingException])
        Invoke-ExpectException -Code "Start-PoshWebGUI -ScriptBlock { 'ok' } -Port 65536 -NoGUI" | Should -BeOfType ([System.Management.Automation.ParameterBindingException])
    }

    It 'rejects empty or whitespace Title values' {
        Invoke-ExpectException -Code "Start-PoshWebGUI -ScriptBlock { 'ok' } -Title '' -NoGUI" | Should -BeOfType ([System.Management.Automation.ParameterBindingException])
        Invoke-ExpectException -Code "Start-PoshWebGUI -ScriptBlock { 'ok' } -Title '   ' -NoGUI" | Should -BeOfType ([System.Management.Automation.ParameterBindingException])
    }

    It 'rejects empty or whitespace KillToken values' {
        Invoke-ExpectException -Code "Start-PoshWebGUI -ScriptBlock { 'ok' } -KillToken '' -NoGUI" | Should -BeOfType ([System.Management.Automation.ParameterBindingException])
        Invoke-ExpectException -Code "Start-PoshWebGUI -ScriptBlock { 'ok' } -KillToken (' ' + [char]9 + ' ') -NoGUI" | Should -BeOfType ([System.Management.Automation.ParameterBindingException])
    }

    It 'rejects out-of-range StartupTimeoutSec values' {
        Invoke-ExpectException -Code "Start-PoshWebGUI -ScriptBlock { 'ok' } -StartupTimeoutSec 0 -NoGUI" | Should -BeOfType ([System.Management.Automation.ParameterBindingException])
        Invoke-ExpectException -Code "Start-PoshWebGUI -ScriptBlock { 'ok' } -StartupTimeoutSec 301 -NoGUI" | Should -BeOfType ([System.Management.Automation.ParameterBindingException])
    }

    It 'supports -WhatIf without binding a listener' {
        $port = Get-FreeTcpPort
        { Start-PoshWebGUI -ScriptBlock { 'ok' } -Port $port -NoGUI -WhatIf } | Should -Not -Throw
    }

    It 'throws PlatformNotSupportedException immediately on non-Windows without -NoGUI' -Skip:($PSVersionTable.PSVersion.Major -lt 6 -or $IsWindows) {
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $ex = Invoke-ExpectException -Code "Start-PoshWebGUI -ScriptBlock { 'ok' }" -TimeoutMs 5000
        $sw.Stop()
        $ex | Should -BeOfType ([System.PlatformNotSupportedException])
        $sw.Elapsed.TotalSeconds | Should -BeLessThan 5
    }
}

Describe 'Live HTTP response serialization, errors, and query helper' {
    BeforeAll {
        $script:MainServer = Start-TestServer -ScriptBlock {
            switch ($Context.Request.Url.LocalPath) {
                '/context-check' {
                    "$($Context.Request.HttpMethod):$($Context.Request.Url.LocalPath)"
                }
                '/html' {
                    "<h1>Hello caf$([char]0x00E9)</h1>"
                }
                '/empty' {
                    $null
                }
                '/json-nested' {
                    [PSCustomObject]@{
                        L1 = [PSCustomObject]@{
                            L2 = [PSCustomObject]@{
                                L3 = [PSCustomObject]@{
                                    L4 = [PSCustomObject]@{
                                        Value = 'deep-ok'
                                    }
                                }
                            }
                        }
                    }
                }
                '/json-empty-array' {
                    ,@()
                }
                '/binary-comma' {
                    ,[byte[]]@(0x00, 0x01, 0x02, 0xFF)
                }
                '/binary-raw' {
                    [byte[]]@(0x89, 0x50, 0x4E, 0x47)
                }
                '/custom-404' {
                    $Context.Response.StatusCode = 404
                    $Context.Response.ContentType = 'text/plain; charset=utf-8'
                    'Resource not found'
                }
                '/custom-302' {
                    $Context.Response.StatusCode = 302
                    $Context.Response.Headers.Add('Location', '/html')
                    ''
                }
                '/custom-plain' {
                    $Context.Response.ContentType = 'text/plain'
                    'plain-text-body'
                }
                '/throw-error' {
                    throw 'Boom <script>alert(1)</script>'
                }
                '/write-error' {
                    Write-Error 'Non-terminating <boom>'
                }
                '/silently-continue' {
                    Write-Error 'Ignored error' -ErrorAction SilentlyContinue
                    'recovered'
                }
                '/query' {
                    $val = Get-PoshWebGUIQueryValue -Context $Context -Name 'q'
                    [PSCustomObject]@{
                        Value  = $val
                        Length = $val.Length
                    }
                }
                '/query-max3' {
                    $val = Get-PoshWebGUIQueryValue -Context $Context -Name 'q' -MaxLength 3
                    [PSCustomObject]@{
                        Value  = $val
                        Length = $val.Length
                    }
                }
                '/query-max4' {
                    $val = Get-PoshWebGUIQueryValue -Context $Context -Name 'q' -MaxLength 4
                    [PSCustomObject]@{
                        Value  = $val
                        Length = $val.Length
                    }
                }
                '/query-validate' {
                    $outcomes = [ordered]@{}
                    foreach ($case in @(
                        @{ Key = 'EmptyName'; Action = { Get-PoshWebGUIQueryValue -Context $Context -Name '' } },
                        @{ Key = 'ZeroMax'; Action = { Get-PoshWebGUIQueryValue -Context $Context -Name 'q' -MaxLength 0 } },
                        @{ Key = 'OverMax'; Action = { Get-PoshWebGUIQueryValue -Context $Context -Name 'q' -MaxLength 4097 } }
                    )) {
                        try {
                            & $case.Action | Out-Null
                            $outcomes[$case.Key] = 'no-error'
                        }
                        catch [System.Management.Automation.ParameterBindingException] {
                            $outcomes[$case.Key] = 'ParameterBindingException'
                        }
                    }
                    [PSCustomObject]$outcomes
                }
                default {
                    'default-route'
                }
            }
        }
    }

    AfterAll {
        Stop-TestServer -Server $script:MainServer
    }

    It 'injects $Context across module boundary for literal scriptblocks' {
        $resp = Invoke-TestHttp -Uri "$($script:MainServer.BaseUrl)/context-check"
        $resp.StatusCode | Should -Be 200
        $resp.Content | Should -BeExactly 'GET:/context-check'
    }

    It 'returns HTTP 204 with empty body for /favicon.ico' {
        $resp = Invoke-TestHttp -Uri "$($script:MainServer.BaseUrl)/favicon.ico"
        $resp.StatusCode | Should -Be 204
        $resp.RawBytes.Length | Should -Be 0
    }

    It 'serializes a single string as UTF-8 text/html' {
        $resp = Invoke-TestHttp -Uri "$($script:MainServer.BaseUrl)/html"
        $resp.StatusCode | Should -Be 200
        $resp.ContentType | Should -Be 'text/html; charset=utf-8'
        $resp.Content | Should -BeExactly "<h1>Hello caf$([char]0x00E9)</h1>"
    }

    It 'serializes $null as HTTP 200 empty text/html' {
        $resp = Invoke-TestHttp -Uri "$($script:MainServer.BaseUrl)/empty"
        $resp.StatusCode | Should -Be 200
        $resp.ContentType | Should -Be 'text/html; charset=utf-8'
        $resp.RawBytes.Length | Should -Be 0
    }

    It 'serializes nested objects as compact JSON preserving depth beyond 2' {
        $resp = Invoke-TestHttp -Uri "$($script:MainServer.BaseUrl)/json-nested"
        $resp.StatusCode | Should -Be 200
        $resp.ContentType | Should -Be 'application/json; charset=utf-8'
        $resp.Content | Should -Not -Match '[\r\n]'
        $parsed = $resp.Content | ConvertFrom-Json
        $parsed.L1.L2.L3.L4.Value | Should -BeExactly 'deep-ok'
    }

    It 'serializes an empty array as [] without crashing' {
        $resp = Invoke-TestHttp -Uri "$($script:MainServer.BaseUrl)/json-empty-array"
        $resp.StatusCode | Should -Be 200
        $resp.ContentType | Should -Be 'application/json; charset=utf-8'
        $resp.Content | Should -BeExactly '[]'
    }

    It 'serializes comma-wrapped and unwrapped [byte[]] as raw application/octet-stream' {
        $comma = Invoke-TestHttp -Uri "$($script:MainServer.BaseUrl)/binary-comma"
        $comma.StatusCode | Should -Be 200
        $comma.ContentType | Should -Be 'application/octet-stream'
        [System.BitConverter]::ToString($comma.RawBytes) | Should -BeExactly '00-01-02-FF'

        $raw = Invoke-TestHttp -Uri "$($script:MainServer.BaseUrl)/binary-raw"
        $raw.StatusCode | Should -Be 200
        $raw.ContentType | Should -Be 'application/octet-stream'
        [System.BitConverter]::ToString($raw.RawBytes) | Should -BeExactly '89-50-4E-47'
    }

    It 'preserves custom StatusCode and ContentType set by the scriptblock' {
        $notFound = Invoke-TestHttp -Uri "$($script:MainServer.BaseUrl)/custom-404"
        $notFound.StatusCode | Should -Be 404
        $notFound.ContentType | Should -Be 'text/plain; charset=utf-8'
        $notFound.Content | Should -BeExactly 'Resource not found'

        $redirect = Invoke-TestHttp -Uri "$($script:MainServer.BaseUrl)/custom-302"
        $redirect.StatusCode | Should -Be 302
        $redirect.Location | Should -BeExactly '/html'

        $plain = Invoke-TestHttp -Uri "$($script:MainServer.BaseUrl)/custom-plain"
        $plain.StatusCode | Should -Be 200
        $plain.ContentType | Should -Be 'text/plain'
        $plain.Content | Should -BeExactly 'plain-text-body'
    }

    It 'returns HTML-encoded 500 on terminating errors' {
        $resp = Invoke-TestHttp -Uri "$($script:MainServer.BaseUrl)/throw-error"
        $resp.StatusCode | Should -Be 500
        $resp.ContentType | Should -Be 'text/html; charset=utf-8'
        $resp.Content | Should -Match '500 Server Error'
        $resp.Content | Should -Match '&lt;script&gt;alert\(1\)&lt;/script&gt;'
        $resp.Content | Should -Not -Match '<script>'
    }

    It 'returns HTML-encoded 500 on non-terminating Write-Error' {
        $resp = Invoke-TestHttp -Uri "$($script:MainServer.BaseUrl)/write-error"
        $resp.StatusCode | Should -Be 500
        $resp.ContentType | Should -Be 'text/html; charset=utf-8'
        $resp.Content | Should -Match 'Non-terminating &lt;boom&gt;'
        $resp.Content | Should -Not -Match '<boom>'
    }

    It 'succeeds when explicit -ErrorAction SilentlyContinue suppresses an error' {
        $resp = Invoke-TestHttp -Uri "$($script:MainServer.BaseUrl)/silently-continue"
        $resp.StatusCode | Should -Be 200
        $resp.Content | Should -BeExactly 'recovered'
    }

    It 'returns empty string for missing query parameter' {
        $resp = Invoke-TestHttp -Uri "$($script:MainServer.BaseUrl)/query"
        $resp.StatusCode | Should -Be 200
        $parsed = $resp.Content | ConvertFrom-Json
        $parsed.Value | Should -BeExactly ''
        $parsed.Length | Should -Be 0
    }

    It 'trims surrounding whitespace in query values' {
        $resp = Invoke-TestHttp -Uri "$($script:MainServer.BaseUrl)/query?q=%20%20hello%20world%20%20"
        $resp.StatusCode | Should -Be 200
        $parsed = $resp.Content | ConvertFrom-Json
        $parsed.Value | Should -BeExactly 'hello world'
    }

    It 'returns only the first value when duplicate query keys are sent' {
        $resp = Invoke-TestHttp -Uri "$($script:MainServer.BaseUrl)/query?q=first&q=second"
        $resp.StatusCode | Should -Be 200
        $parsed = $resp.Content | ConvertFrom-Json
        $parsed.Value | Should -BeExactly 'first'
    }

    It 'strips ASCII control characters including NUL from query values' {
        $resp = Invoke-TestHttp -Uri "$($script:MainServer.BaseUrl)/query?q=a%00b%07c%0Dd%0Ae%1Ff%7Fg"
        $resp.StatusCode | Should -Be 200
        $parsed = $resp.Content | ConvertFrom-Json
        $parsed.Value | Should -BeExactly 'abcdefg'
    }

    It 'truncates without splitting UTF-16 surrogate pairs' {
        $emoji = [char]::ConvertFromUtf32(0x1F600)
        $encoded = [System.Uri]::EscapeDataString("ab${emoji}cd")

        $max3 = (Invoke-TestHttp -Uri "$($script:MainServer.BaseUrl)/query-max3?q=$encoded").Content | ConvertFrom-Json
        $max3.Value | Should -BeExactly 'ab'
        $max3.Length | Should -Be 2

        $max4 = (Invoke-TestHttp -Uri "$($script:MainServer.BaseUrl)/query-max4?q=$encoded").Content | ConvertFrom-Json
        $max4.Value | Should -BeExactly "ab${emoji}"
        $max4.Length | Should -Be 4
    }

    It 'validates Get-PoshWebGUIQueryValue parameters on a live context' {
        $resp = Invoke-TestHttp -Uri "$($script:MainServer.BaseUrl)/query-validate"
        $resp.StatusCode | Should -Be 200
        $parsed = $resp.Content | ConvertFrom-Json
        $parsed.EmptyName | Should -BeExactly 'ParameterBindingException'
        $parsed.ZeroMax | Should -BeExactly 'ParameterBindingException'
        $parsed.OverMax | Should -BeExactly 'ParameterBindingException'
    }
}

Describe 'Scope isolation and control-flow safety' {
    It 'prevents handler from clobbering server state or exiting the loop via top-level break/continue' {
        $server = Start-TestServer -KillToken 'OriginalToken99' -ScriptBlock {
            $path = $Context.Request.Url.LocalPath
            if ($path -eq '/clobber') {
                $Context = $null
                $statusCode = 'bad'
                $KillToken = 'hijacked'
                $SimpleServer = $null
                [void]@($Context, $statusCode, $KillToken, $SimpleServer)
                return 'clobbered-ok'
            }
            if ($path -eq '/break') {
                break
            }
            if ($path -eq '/continue') {
                continue
            }
            if ($path -eq '/ping') {
                return 'alive'
            }
            return 'ok'
        }

        try {
            $clobber = Invoke-TestHttp -Uri "$($server.BaseUrl)/clobber"
            $clobber.StatusCode | Should -Be 200
            $clobber.Content | Should -BeExactly 'clobbered-ok'

            $hijack = Invoke-TestHttp -Uri "$($server.BaseUrl)/kill?token=hijacked"
            $hijack.StatusCode | Should -Be 403

            $breakResp = Invoke-TestHttp -Uri "$($server.BaseUrl)/break"
            $breakResp.StatusCode | Should -Be 200

            $continueResp = Invoke-TestHttp -Uri "$($server.BaseUrl)/continue"
            $continueResp.StatusCode | Should -Be 200

            $ping = Invoke-TestHttp -Uri "$($server.BaseUrl)/ping"
            $ping.StatusCode | Should -Be 200
            $ping.Content | Should -BeExactly 'alive'
        }
        finally {
            Stop-TestServer -Server $server
        }
    }
}

Describe 'Client disconnect resilience' {
    It 'keeps serving requests after a client resets the TCP connection mid-response' {
        $server = Start-TestServer -ScriptBlock {
            switch ($Context.Request.Url.LocalPath) {
                '/slow' {
                    Start-Sleep -Milliseconds 300
                    'slow-done'
                }
                '/ping' {
                    'still-alive'
                }
                default {
                    'ok'
                }
            }
        }

        try {
            $tcp = [System.Net.Sockets.TcpClient]::new()
            try {
                $tcp.Connect('localhost', $server.Port)
                $tcp.LingerState = [System.Net.Sockets.LingerOption]::new($true, 0)
                $stream = $tcp.GetStream()
                $request = [System.Text.Encoding]::ASCII.GetBytes("GET /slow HTTP/1.1`r`nHost: localhost`r`nConnection: close`r`n`r`n")
                $stream.Write($request, 0, $request.Length)
                $stream.Flush()
                Start-Sleep -Milliseconds 75
            }
            finally {
                $tcp.Close()
            }

            Start-Sleep -Milliseconds 400
            $ping = Invoke-TestHttp -Uri "$($server.BaseUrl)/ping"
            $ping.StatusCode | Should -Be 200
            $ping.Content | Should -BeExactly 'still-alive'
        }
        finally {
            Stop-TestServer -Server $server
        }
    }
}

Describe 'Kill endpoint authentication' {
    It 'enforces case-sensitive single-value token matching and supports URL-unsafe tokens' {
        $token = 'a+b&c#d%20e'
        $escaped = [System.Uri]::EscapeDataString($token)
        $wrongCase = [System.Uri]::EscapeDataString('A+b&c#d%20e')
        $server = Start-TestServer -KillToken $token -ScriptBlock { 'alive' }

        try {
            $missing = Invoke-TestHttp -Uri "$($server.BaseUrl)/kill"
            $missing.StatusCode | Should -Be 403
            $missing.ContentType | Should -Be 'text/plain; charset=utf-8'

            $wrong = Invoke-TestHttp -Uri "$($server.BaseUrl)/kill?token=wrong"
            $wrong.StatusCode | Should -Be 403
            $wrong.ContentType | Should -Be 'text/plain; charset=utf-8'

            $caseMismatch = Invoke-TestHttp -Uri "$($server.BaseUrl)/kill?token=$wrongCase"
            $caseMismatch.StatusCode | Should -Be 403
            $caseMismatch.ContentType | Should -Be 'text/plain; charset=utf-8'

            $dupExtra = Invoke-TestHttp -Uri "$($server.BaseUrl)/kill?token=$escaped&token=extra"
            $dupExtra.StatusCode | Should -Be 403
            $dupExtra.ContentType | Should -Be 'text/plain; charset=utf-8'

            $dupSame = Invoke-TestHttp -Uri "$($server.BaseUrl)/kill?token=$escaped&token=$escaped"
            $dupSame.StatusCode | Should -Be 403
            $dupSame.ContentType | Should -Be 'text/plain; charset=utf-8'

            $valid = Invoke-TestHttp -Uri "$($server.BaseUrl)/kill?token=$escaped"
            $valid.StatusCode | Should -Be 200
            $server.Handle.AsyncWaitHandle.WaitOne(5000) | Should -BeTrue
        }
        finally {
            Stop-TestServer -Server $server
        }
    }
}

Describe 'Example SimpleTaskManager live routes' {
    It 'serves HTML5 form on / and encodes XSS while escaping wildcards on /loadProcesses' {
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:ExamplePath, [ref]$null, [ref]$null)
        $sbAst = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.ScriptBlockExpressionAst] }, $true) | Select-Object -First 1
        $exampleSb = [scriptblock]::Create($sbAst.ScriptBlock.Extent.Text.Trim('{', '}'))
        $server = Start-TestServer -ScriptBlock $exampleSb

        try {
            $root = Invoke-TestHttp -Uri "$($server.BaseUrl)/"
            $root.StatusCode | Should -Be 200
            $root.Content | Should -Match '<!DOCTYPE html>'
            $root.Content | Should -Match '<form action="/loadProcesses">'

            $xss = [System.Uri]::EscapeDataString("<script>alert('x')</script>")
            $procXss = Invoke-TestHttp -Uri "$($server.BaseUrl)/loadProcesses?ProcessName=$xss"
            $procXss.StatusCode | Should -Be 200
            $procXss.Content | Should -Match '&lt;script&gt;alert\(&#39;x&#39;\)&lt;/script&gt;'
            $procXss.Content | Should -Not -Match '<script>'

            $procStar = Invoke-TestHttp -Uri "$($server.BaseUrl)/loadProcesses?ProcessName=*"
            $procStar.StatusCode | Should -Be 200
            $procStar.Content | Should -Not -Match '<tr>'
        }
        finally {
            Stop-TestServer -Server $server
        }
    }
}
