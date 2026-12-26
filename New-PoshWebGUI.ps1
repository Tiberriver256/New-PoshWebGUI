Function Test-PoshWebGUITokenMatch {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter()]
        [AllowNull()]
        [AllowEmptyString()]
        [string]$Provided,

        [Parameter(Mandatory = $true)]
        [string]$Expected
    )

    if ($null -eq $Provided) {
        return $false
    }

    $providedBytes = [System.Text.Encoding]::UTF8.GetBytes($Provided)
    $expectedBytes = [System.Text.Encoding]::UTF8.GetBytes($Expected)

    $diff = $providedBytes.Length -bxor $expectedBytes.Length
    $maxLen = [System.Math]::Max($providedBytes.Length, $expectedBytes.Length)
    for ($i = 0; $i -lt $maxLen; $i++) {
        $a = if ($i -lt $providedBytes.Length) { $providedBytes[$i] } else { 0 }
        $b = if ($i -lt $expectedBytes.Length) { $expectedBytes[$i] } else { 0 }
        $diff = $diff -bor ($a -bxor $b)
    }

    return ($diff -eq 0)
}

Function Send-PoshWebGUIResponse {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.Net.HttpListenerContext]$Context,

        [Parameter()]
        [AllowEmptyCollection()]
        [byte[]]$Buffer = ([byte[]]::new(0))
    )

    try {
        $Context.Response.ContentLength64 = $Buffer.Length
        if ($Buffer.Length -gt 0) {
            $Context.Response.OutputStream.Write($Buffer, 0, $Buffer.Length)
        }
    }
    catch [System.Net.HttpListenerException], [System.IO.IOException] {
        Write-Verbose "Client disconnected: $_"
    }
    finally {
        try {
            $Context.Response.Close()
        }
        catch {
            Write-Verbose "Response close error: $_"
        }
    }
}

Function Start-PoshWebGUI {
    <#
    .SYNOPSIS
        Hosts a localhost HttpListener and renders responses in a WPF browser window.
    .DESCRIPTION
        Starts an HttpListener on localhost:Port, invokes ScriptBlock once per
        request (with $Context injected into scope), and shows the result in a WPF window.
        Closing the window shuts the server down via an authenticated /kill URL.

        GUI mode requires Windows WPF (PresentationFramework), i.e. Windows PowerShell 5.1
        or PowerShell 7 on Windows. Use -NoGUI for headless localhost HTTP server mode.
    .PARAMETER ScriptBlock
        Code run per request. $Context (HttpListenerContext) is injected into scope.
        Return a [string] for raw HTML, [byte[]] for raw binary bytes, or any other
        object (converted to compact JSON with depth 10). Custom StatusCode and
        ContentType values set on $Context.Response are preserved on non-error responses.
    .PARAMETER Port
        Localhost TCP port to listen on. Default 8000. Range 1-65535.
    .PARAMETER Title
        Window title. Default 'PowerShell HTML GUI'. Must contain non-whitespace characters.
    .PARAMETER KillToken
        Token required to hit /kill?token=<value>. Auto-generated (GUID) if omitted.
        Must contain non-whitespace characters.
    .PARAMETER StartupTimeoutSec
        Backward-compatible timeout parameter in seconds. Bounds the GUI shutdown wait
        (capped at 5 seconds). Default 30.
    .PARAMETER NoGUI
        Start the server loop without opening the WPF window (useful for tests/automation).
        The caller must request /kill?token=<KillToken> to stop the server.
    .EXAMPLE
        Start-PoshWebGUI -ScriptBlock { "<html><body>Hello World!</body></html>" }
    .EXAMPLE
        Start-PoshWebGUI -Port 8080 -Title "Task Manager" -ScriptBlock {
            switch ($Context.Request.Url.LocalPath) {
                "/loadProcesses" {
                    $name = Get-PoshWebGUIQueryValue -Context $Context -Name "ProcessName" -MaxLength 100
                    $pattern = [System.Management.Automation.WildcardPattern]::Escape($name) + '*'
                    Get-Process -Name $pattern -ErrorAction SilentlyContinue |
                        Select-Object Name, CPU | ConvertTo-Html | Out-String
                }
                default { "<h1>Simple Task Manager</h1>" }
            }
        }
    #>
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [Parameter(Mandatory = $true, Position = 0)]
        [scriptblock]$ScriptBlock,

        [Parameter()]
        [ValidateRange(1, 65535)]
        [int]$Port = 8000,

        [Parameter()]
        [ValidateNotNullOrEmpty()]
        [ValidatePattern('\S')]
        [string]$Title = 'PowerShell HTML GUI',

        [Parameter()]
        [ValidateNotNullOrEmpty()]
        [ValidatePattern('\S')]
        [string]$KillToken = ([System.Guid]::NewGuid().ToString('N')),

        [Parameter()]
        [ValidateRange(1, 300)]
        [int]$StartupTimeoutSec = 30,

        [Parameter()]
        [switch]$NoGUI
    )

    if (-not $NoGUI -and $PSVersionTable.PSVersion.Major -ge 6 -and -not $IsWindows) {
        throw [System.PlatformNotSupportedException]::new('Start-PoshWebGUI GUI mode requires Windows WPF (PresentationFramework). Use -NoGUI for headless HTTP server mode.')
    }

    $BaseUrl = "http://localhost:$Port/"

    if (-not $PSCmdlet.ShouldProcess($BaseUrl, 'Start localhost HttpListener')) {
        return
    }

    # Run the WPF window in an STA runspace so the server loop can block on GetContext().
    $UserWindow = {
        param($BaseUrl, $KillToken, $WindowTitle)

        $WebBrowser = $null
        try {
            Add-Type -AssemblyName PresentationFramework -ErrorAction Stop
            $WebBrowser = [System.Windows.Controls.WebBrowser]::new()
            $Form = [System.Windows.Window]::new()
            $Form.Title = $WindowTitle
            $Form.WindowStartupLocation = 'CenterScreen'
            $Form.Content = $WebBrowser
            $WebBrowser.Navigate($BaseUrl)
            [void]$Form.ShowDialog()
        }
        finally {
            if ($null -ne $WebBrowser) {
                try {
                    $WebBrowser.Dispose()
                }
                catch {
                    Write-Verbose "WebBrowser dispose error: $_"
                }
            }

            # Always signal /kill so GetContext() does not deadlock if WPF creation or ShowDialog fails.
            try {
                Invoke-WebRequest -Uri ("{0}kill?token={1}" -f $BaseUrl, [System.Uri]::EscapeDataString($KillToken)) -UseBasicParsing -TimeoutSec 5 | Out-Null
            }
            catch {
                Write-Verbose "Shutdown request failed (server may already be stopped): $_"
            }
        }
    }

    $RunspacePool = $null
    $guiPowerShell = $null
    $guiHandle = $null
    $SimpleServer = $null

    try {
        # Start the listener before launching the GUI runspace to avoid port races and polling loops.
        $SimpleServer = [System.Net.HttpListener]::new()
        $SimpleServer.Prefixes.Add($BaseUrl)
        $SimpleServer.Start()

        if (-not $NoGUI) {
            $RunspacePool = [runspacefactory]::CreateRunspacePool()
            $RunspacePool.ApartmentState = 'STA'
            $RunspacePool.Open()

            $guiPowerShell = [powershell]::Create()
            $guiPowerShell.RunspacePool = $RunspacePool
            [void]$guiPowerShell.AddScript($UserWindow).AddArgument($BaseUrl).AddArgument($KillToken).AddArgument($Title)
            $guiHandle = $guiPowerShell.BeginInvoke()
        }

        Write-Verbose "Listening on $BaseUrl"
        while ($SimpleServer.IsListening) {
            Write-Verbose 'Listening for request'
            $Context = $SimpleServer.GetContext()
            Write-Verbose 'Context has been captured'

            if ($Context.Request.Url.LocalPath -eq '/favicon.ico') {
                $Context.Response.StatusCode = 204
                Send-PoshWebGUIResponse -Context $Context
                continue
            }

            if ($Context.Request.Url.LocalPath -eq '/kill') {
                $tokens = $Context.Request.QueryString.GetValues('token')
                $tokenValid = ($null -ne $tokens -and $tokens.Length -eq 1 -and (Test-PoshWebGUITokenMatch -Provided $tokens[0] -Expected $KillToken))
                if (-not $tokenValid) {
                    $denied = [System.Text.Encoding]::UTF8.GetBytes('Forbidden')
                    $Context.Response.StatusCode = 403
                    $Context.Response.ContentType = 'text/plain; charset=utf-8'
                    Send-PoshWebGUIResponse -Context $Context -Buffer $denied
                    continue
                }

                $Context.Response.StatusCode = 200
                Send-PoshWebGUIResponse -Context $Context
                $SimpleServer.Stop()
                break
            }

            $rawOutput = $null
            $handlerError = $null
            try {
                $vars = [System.Collections.Generic.List[psvariable]]::new()
                $vars.Add([psvariable]::new('Context', $Context))
                $vars.Add([psvariable]::new('ErrorActionPreference', 'Stop'))
                # Trap break/continue from user scriptblocks so they cannot exit the server loop.
                do {
                    $rawOutput = $ScriptBlock.InvokeWithContext($null, $vars)
                } while ($false)
            }
            catch {
                $handlerError = $_
            }

            $buffer = $null
            if ($null -eq $handlerError) {
                try {
                    $defaultContentType = 'text/html; charset=utf-8'
                    if ($null -eq $rawOutput -or $rawOutput.Count -eq 0) {
                        $buffer = [byte[]]::new(0)
                    }
                    elseif ($rawOutput.Count -eq 1 -and $null -eq $rawOutput[0]) {
                        $buffer = [byte[]]::new(0)
                    }
                    elseif ($rawOutput.Count -eq 1 -and $rawOutput[0].psobject.BaseObject -is [string]) {
                        Write-Verbose 'A [string] object was returned. Writing it directly to the response stream.'
                        $buffer = [System.Text.Encoding]::UTF8.GetBytes([string]$rawOutput[0].psobject.BaseObject)
                    }
                    elseif ($rawOutput.Count -eq 1 -and $rawOutput[0].psobject.BaseObject -is [byte[]]) {
                        $buffer = [byte[]]$rawOutput[0].psobject.BaseObject
                        $defaultContentType = 'application/octet-stream'
                    }
                    else {
                        $allBytes = $true
                        foreach ($item in $rawOutput) {
                            if ($null -eq $item -or $item.psobject.BaseObject -isnot [byte]) {
                                $allBytes = $false
                                break
                            }
                        }

                        if ($allBytes) {
                            $buffer = [byte[]]::new($rawOutput.Count)
                            for ($i = 0; $i -lt $rawOutput.Count; $i++) {
                                $buffer[$i] = [byte]$rawOutput[$i].psobject.BaseObject
                            }
                            $defaultContentType = 'application/octet-stream'
                        }
                        else {
                            Write-Verbose 'Converting PS Objects into JSON objects'
                            if ($rawOutput.Count -eq 1) {
                                $json = ConvertTo-Json -InputObject $rawOutput[0] -Compress -Depth 10
                            }
                            else {
                                $json = ConvertTo-Json -InputObject ([object[]]$rawOutput) -Compress -Depth 10
                            }
                            if ($null -eq $json) {
                                $json = 'null'
                            }
                            $buffer = [System.Text.Encoding]::UTF8.GetBytes($json)
                            $defaultContentType = 'application/json; charset=utf-8'
                        }
                    }

                    if ([string]::IsNullOrEmpty($Context.Response.ContentType)) {
                        $Context.Response.ContentType = $defaultContentType
                    }
                }
                catch {
                    $handlerError = $_
                }
            }

            if ($null -ne $handlerError) {
                $errorMessage = if ($handlerError.Exception -is [System.Management.Automation.MethodInvocationException] -and $null -ne $handlerError.Exception.InnerException) {
                    $handlerError.Exception.InnerException.Message
                }
                else {
                    $handlerError.Exception.Message
                }
                $msg = [System.Net.WebUtility]::HtmlEncode($errorMessage)
                $errorHtml = "<html><body><h1>500 Server Error</h1><p>$msg</p></body></html>"
                $buffer = [System.Text.Encoding]::UTF8.GetBytes($errorHtml)
                $Context.Response.StatusCode = 500
                $Context.Response.ContentType = 'text/html; charset=utf-8'
            }

            if ($VerbosePreference -ne 'SilentlyContinue') {
                Write-Verbose "Sending response ($($buffer.Length) bytes, status $($Context.Response.StatusCode))"
            }

            Send-PoshWebGUIResponse -Context $Context -Buffer $buffer
        }
    }
    finally {
        try {
            if ($null -ne $SimpleServer) {
                if ($SimpleServer.IsListening) { $SimpleServer.Stop() }
                $SimpleServer.Close()
            }
        }
        catch {
            Write-Verbose "Listener cleanup: $_"
        }

        $guiTimedOut = $false
        try {
            if ($null -ne $guiHandle -and $null -ne $guiPowerShell) {
                $shutdownWaitMs = [System.Math]::Min($StartupTimeoutSec * 1000, 5000)
                if ($guiHandle.AsyncWaitHandle.WaitOne($shutdownWaitMs)) {
                    try {
                        [void]$guiPowerShell.EndInvoke($guiHandle)
                    }
                    catch {
                        Write-Error -ErrorRecord $_
                    }

                    if ($guiPowerShell.Streams.Error.Count -gt 0) {
                        foreach ($guiError in $guiPowerShell.Streams.Error) {
                            Write-Error -ErrorRecord $guiError
                        }
                    }
                }
                else {
                    $guiTimedOut = $true
                    [void]$guiPowerShell.BeginStop($null, $null)
                }
            }
        }
        finally {
            if (-not $guiTimedOut) {
                if ($null -ne $guiPowerShell) { $guiPowerShell.Dispose() }
                if ($null -ne $RunspacePool) { $RunspacePool.Close(); $RunspacePool.Dispose() }
            }
            else {
                if ($null -ne $RunspacePool) { [void]$RunspacePool.BeginClose($null, $null) }
            }
        }
    }
}

Function Get-PoshWebGUIQueryValue {
    <#
    .SYNOPSIS
        Safely read a single query-string value (URL-decoded, length-capped).
    .DESCRIPTION
        Treats all query input as untrusted. Returns '' when missing.
        Reads only the first occurrence of duplicate keys, strips ASCII control
        characters, trims whitespace, and truncates safely without splitting a
        UTF-16 surrogate pair. Pair with [System.Net.WebUtility]::HtmlEncode
        before reflecting into HTML.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory = $true)]
        [System.Net.HttpListenerContext]$Context,

        [Parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string]$Name,

        [Parameter()]
        [ValidateRange(1, 4096)]
        [int]$MaxLength = 200
    )

    $values = $Context.Request.QueryString.GetValues($Name)
    if ($null -eq $values -or $values.Length -eq 0 -or $null -eq $values[0]) {
        return ''
    }

    $value = $values[0] -replace '[\x00-\x1F\x7F]', ''
    $value = $value.Trim()
    if ($value.Length -gt $MaxLength) {
        $cut = $MaxLength
        if ($cut -gt 0 -and [char]::IsHighSurrogate($value[$cut - 1])) {
            $cut--
        }
        $value = $value.Substring(0, $cut)
    }

    return $value
}
