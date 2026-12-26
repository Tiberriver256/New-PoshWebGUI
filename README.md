# New-PoshWebGUI

Host a `localhost` `HttpListener` server from PowerShell and display responses in a WPF browser window. Zero external module dependencies.

GUI mode requires Windows (Windows PowerShell 5.1 or PowerShell 7 on Windows with `PresentationFramework`). Calling `Start-PoshWebGUI` without `-NoGUI` on Linux or macOS throws `System.PlatformNotSupportedException` immediately. Server-only mode (`-NoGUI`) runs on Windows, Linux, and macOS.

## Quick start

```powershell
Import-Module ./New-PoshWebGUI.psd1

Start-PoshWebGUI -ScriptBlock {
    '<!DOCTYPE html><html><body><h1>Hello World!</h1></body></html>'
}
```

`Start-PoshWebGUI` starts `HttpListener` before opening the WPF window. Closing the window sends an authenticated `/kill` request to stop the server.

## Runnable example

Run the bundled task manager on Windows:

```powershell
.\Examples\SimpleTaskManager.ps1
```

It serves an HTML5 form at `http://localhost:8000/` with `/loadProcesses?ProcessName=...` and `/loadServices?ServiceName=...` routes.

## Parameters for `Start-PoshWebGUI`

| Parameter | Default | Description |
|---|---|---|
| `ScriptBlock` | (mandatory) | Runs once per request with `$Context` (`System.Net.HttpListenerContext`) injected via `InvokeWithContext`. |
| `Port` | `8000` | Localhost TCP port (1 to 65535). |
| `Title` | `PowerShell HTML GUI` | WPF window title. Must contain a non-whitespace character. |
| `KillToken` | auto GUID (`N`) | Token required for `/kill?token=<value>`. Must contain a non-whitespace character. |
| `StartupTimeoutSec` | `30` | Timeout in seconds (1 to 300). |
| `NoGUI` | off | Runs the HTTP server loop without opening a WPF window. Stop the server with `/kill?token=<escaped-token>`. |

## Request handling and responses

Each request runs `-ScriptBlock` inside an isolated `InvokeWithContext` call with `$Context` and `$ErrorActionPreference = 'Stop'`. Literal `{ ... }` scriptblocks work after `Import-Module`. Handler code cannot overwrite server variables or exit the server loop with `break` or `continue`.

Response serialization follows the return value of `-ScriptBlock`:

- Empty output or `$null` returns HTTP 200 with an empty body and `text/html; charset=utf-8`.
- A single `[string]` returns UTF-8 bytes with `text/html; charset=utf-8`.
- A `[byte[]]` returns raw binary bytes with `application/octet-stream`.
- Objects and arrays serialize with `ConvertTo-Json -Compress -Depth 10` and `application/json; charset=utf-8`. An empty array `,@()` returns `[]`.

Custom `$Context.Response.StatusCode` (for example 404 or 302) and `$Context.Response.ContentType` (for example `text/plain`) set inside `-ScriptBlock` are preserved.

Unhandled terminating errors and non-terminating `Write-Error` calls return HTTP 500 (`text/html; charset=utf-8`) with an HTML-encoded error message. Passing `-ErrorAction SilentlyContinue` on a command suppresses its error as usual.

`/favicon.ico` returns HTTP 204. Client disconnects during a response do not crash the server loop.

## Safe query values (`Get-PoshWebGUIQueryValue`)

```powershell
$name = Get-PoshWebGUIQueryValue -Context $Context -Name 'ProcessName' -MaxLength 100
$safe = [System.Net.WebUtility]::HtmlEncode($name)
```

`Get-PoshWebGUIQueryValue` accepts `-Context` (`System.Net.HttpListenerContext`), `-Name` (non-empty string), and `-MaxLength` (1 to 4096, default 200). It:

- Returns `''` when the key is missing.
- Returns only the first URL-decoded value when duplicate keys appear in the query string.
- Strips ASCII control characters (`0x00` to `0x1F` and `0x7F`) and trims surrounding whitespace.
- Truncates safely without splitting UTF-16 surrogate pairs.

## Security model

- The listener binds to `localhost` only and requires no administrator privileges. Do not bind to external interfaces without adding authentication.
- `/kill` checks the `token` query parameter against `KillToken` using case-sensitive constant-time comparison. Missing, mismatched, case-mismatched, or duplicate `token` parameters return HTTP 403 (`text/plain; charset=utf-8`). URL-encode custom tokens with `[System.Uri]::EscapeDataString` when calling `/kill?token=...`.
- Treat all query input as untrusted. Read values with `Get-PoshWebGUIQueryValue`, encode output with `[System.Net.WebUtility]::HtmlEncode` before inserting into HTML, and escape wildcard characters with `[System.Management.Automation.WildcardPattern]::Escape` before passing input to cmdlets like `Get-Process`.

## Project layout

- `New-PoshWebGUI.ps1` defines `Start-PoshWebGUI` and `Get-PoshWebGUIQueryValue`.
- `New-PoshWebGUI.psm1` and `New-PoshWebGUI.psd1` package the module (v1.0.0).
- `Examples/SimpleTaskManager.ps1` provides a runnable Windows demo.
- `Learning/` contains the original 2016 step-by-step tutorials.
- `Tests/New-PoshWebGUI.Tests.ps1` contains the Pester v5 behavioral test suite.
- `.github/workflows/ci.yml` runs PSScriptAnalyzer and Pester on Windows and Ubuntu.

## Development

Run static analysis (zero errors and zero warnings):

```powershell
$files = @(
    './New-PoshWebGUI.ps1',
    './New-PoshWebGUI.psm1',
    './New-PoshWebGUI.psd1',
    './Examples/SimpleTaskManager.ps1',
    './Tests/New-PoshWebGUI.Tests.ps1'
)
$files | ForEach-Object { Invoke-ScriptAnalyzer -Path $_ -Severity Error, Warning }
```

Run the Pester v5 test suite:

```powershell
Import-Module -Name Pester -MinimumVersion 5.0.0 -Force
Invoke-Pester ./Tests -Output Detailed
```

## License

MIT. See [LICENSE](./LICENSE).
