<#
.SYNOPSIS
    Configure OpenTelemetry startup for one WinSW service.
.DESCRIPTION
    Enable and Disable edit the specified service XML. Restart the named service
    to apply either change. Prepare the runtime and the OpenTelemetry
    packages as part of the application deployment.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('Enable', 'Disable')]
    [string]$Action,

    [Parameter(Mandatory)]
    [string]$ConfigPath,

    [Parameter(Mandatory)]
    [string]$WindowsServiceName,

    [ValidateSet('Python', 'Java', 'DotNet', 'Node')]
    [string]$Runtime,

    [string]$AgentPath,

    [string]$OTelServiceName,

    [uri]$OtlpEndpoint = 'http://127.0.0.1:4318'
)

$ErrorActionPreference = 'Stop'
$path = (Get-Item -LiteralPath $ConfigPath).FullName
$originalHash = (Get-FileHash -LiteralPath $path).Hash
$xml = [xml]::new()
$xml.PreserveWhitespace = $true
$readerOptions = [System.Xml.XmlReaderSettings]::new()
$readerOptions.DtdProcessing = [System.Xml.DtdProcessing]::Prohibit
$reader = [System.Xml.XmlReader]::Create($path, $readerOptions)
try {
    $xml.Load($reader)
}
finally {
    $reader.Dispose()
}

$service = $xml.DocumentElement
if ($service.get_LocalName() -cne 'service' -or $service.get_NamespaceURI() -or
    $service.SelectNodes('id').Count -ne 1 -or
    $service.SelectSingleNode('id').InnerText -ne $WindowsServiceName) {
    throw "The selected WinSW XML does not match service '$WindowsServiceName'."
}

$markerPrefix = 'Coralogix WinSW OpenTelemetry: '
$markers = @($service.SelectNodes('comment()') | Where-Object { $_.Value.StartsWith($markerPrefix) })
if ($markers.Count -gt 1) {
    throw 'Multiple instrumentation ownership records were found.'
}

$owned = @()
if ($markers.Count -eq 1) {
    $record = $markers[0].Value.Substring($markerPrefix.Length)
    $decoded = ConvertFrom-Json ([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($record)))
    $owned = @($decoded)
}
$envNodes = @($service.SelectNodes('env'))

if ($Action -eq 'Disable') {
    if ($markers.Count -eq 0) {
        Write-Output "Service '$WindowsServiceName' has no Coralogix instrumentation settings to remove."
        return
    }

    foreach ($entry in $owned) {
        $matches = @($envNodes | Where-Object { $_.GetAttribute('name') -eq $entry.name })
        if ($matches.Count -eq 1 -and $matches[0].GetAttribute('value') -ceq $entry.value) {
            [void]$service.RemoveChild($matches[0])
        }
    }
    [void]$service.RemoveChild($markers[0])
}
else {
    if (-not $Runtime) {
        throw 'Specify -Runtime when enabling instrumentation.'
    }
    if ($service.SelectNodes('executable').Count -ne 1 -or $service.SelectNodes('startexecutable').Count -ne 0) {
        throw 'WinSW must declare a single executable that launches the runtime directly.'
    }
    $executable = $service.SelectSingleNode('executable').InnerText.Trim()
    if ($executable -match '^(?i:%BASE%)[\\/]') {
        $executable = Join-Path (Split-Path -Parent $path) $executable.Substring(7)
    }
    if (-not [IO.Path]::IsPathRooted($executable) -or $executable -match '[%;"]' -or
        -not (Test-Path -LiteralPath $executable -PathType Leaf)) {
        throw 'Specify a direct absolute or %BASE%-relative executable path in the WinSW XML.'
    }
    $binary = [IO.Path]::GetFileName($executable)
    $arguments = ($service.SelectNodes('arguments|startarguments') | ForEach-Object InnerText) -join ' '
    $startup = [ordered]@{}
    $runtimeConflicts = ''
    if ($Runtime -ne 'Python') {
        if (-not $AgentPath -or -not [IO.Path]::IsPathRooted($AgentPath) -or $AgentPath -match '[%;"\r\n]') {
            throw 'Specify an absolute -AgentPath to the OpenTelemetry runtime package.'
        }
        $AgentPath = (Get-Item -LiteralPath $AgentPath).FullName
    }
    switch ($Runtime) {
        Python {
            if ($binary -ine 'python.exe' -or (Split-Path -Leaf (Split-Path -Parent $executable)) -ine 'Scripts') {
                throw 'Specify the virtual environment Scripts\python.exe in the WinSW XML.'
            }
            $venv = Split-Path -Parent (Split-Path -Parent $executable)
            $sitePackages = Join-Path $venv 'Lib/site-packages'
            $bootstrap = Join-Path $sitePackages 'opentelemetry/instrumentation/auto_instrumentation'
            foreach ($required in @((Join-Path $venv 'pyvenv.cfg'),
                    (Join-Path $bootstrap 'sitecustomize.py'),
                    (Join-Path $sitePackages 'opentelemetry/distro/__init__.py'),
                    (Join-Path $sitePackages 'opentelemetry/exporter/otlp/proto/http/trace_exporter/__init__.py'))) {
                if (-not (Test-Path -LiteralPath $required -PathType Leaf)) {
                    throw "Missing '$required'. Install OpenTelemetry in the service virtual environment first."
                }
            }
            if (Test-Path -LiteralPath (Join-Path $sitePackages 'sitecustomize.py')) {
                throw 'The virtual environment already has sitecustomize.py.'
            }
            if ($arguments -cmatch '(?:^|\s)-[a-zA-Z]*[EISs][a-zA-Z]*(?=\s|$)') {
                throw 'The launch arguments include Python options that can interfere with its startup environment.'
            }
            $runtimeConflicts = 'PYTHON(?:PATH|HOME|NOUSERSITE)$'
            $startup['PYTHONPATH'] = $bootstrap
        }
        Java {
            if ($binary -inotmatch '^javaw?\.exe$' -or [IO.Path]::GetExtension($AgentPath) -ine '.jar' -or
                -not (Test-Path -LiteralPath $AgentPath -PathType Leaf)) {
                throw 'WinSW must launch java.exe or javaw.exe and -AgentPath must select the OpenTelemetry Java agent JAR.'
            }
            if ($arguments -match '(?:^|\s|")-(?:javaagent|agentlib|agentpath|Xrun)') {
                throw 'Java already has an agent launch argument.'
            }
            $runtimeConflicts = '(?:JAVA_TOOL_OPTIONS|JDK_JAVA_OPTIONS|_JAVA_OPTIONS)$'
            $startup['JAVA_TOOL_OPTIONS'] = '-javaagent:"{0}"' -f $AgentPath
        }
        DotNet {
            if ($binary -ine 'dotnet.exe' -or $arguments -notmatch '\.dll(?:["\s]|$)') {
                throw 'WinSW must launch x64 dotnet.exe with a framework-dependent application DLL.'
            }
            # Read the COFF machine field without starting the service executable.
            $image = [IO.BinaryReader]::new([IO.File]::OpenRead($executable))
            try {
                [void]$image.BaseStream.Seek(0x3c, [IO.SeekOrigin]::Begin)
                $offset = $image.ReadUInt32()
                [void]$image.BaseStream.Seek($offset, [IO.SeekOrigin]::Begin)
                if ($image.ReadUInt32() -ne 0x4550 -or $image.ReadUInt16() -ne 0x8664) {
                    throw 'The .NET executable must be an x64 Windows binary.'
                }
            }
            finally {
                $image.Dispose()
            }
            $profiler = Join-Path $AgentPath 'win-x64/OpenTelemetry.AutoInstrumentation.Native.dll'
            $hook = Join-Path $AgentPath 'net/OpenTelemetry.AutoInstrumentation.StartupHook.dll'
            foreach ($required in @($profiler, $hook)) {
                if (-not (Test-Path -LiteralPath $required -PathType Leaf)) {
                    throw "Missing .NET auto-instrumentation file '$required'."
                }
            }
            $runtimeConflicts = '(?:COR_|CORECLR_|COMPlus_|DOTNET_(?:.*PROFIL|.*STARTUP|.*DIAGNOSTIC|ADDITIONAL_DEPS$|SHARED_STORE$))'
            $startup['CORECLR_ENABLE_PROFILING'] = '1'
            $startup['CORECLR_PROFILER'] = '{918728DD-259F-4A6A-AC2B-B85E1B658318}'
            $startup['CORECLR_PROFILER_PATH_64'] = $profiler
            $startup['DOTNET_STARTUP_HOOKS'] = $hook
            $startup['OTEL_DOTNET_AUTO_HOME'] = $AgentPath
        }
        Node {
            if ($binary -ine 'node.exe' -or [IO.Path]::GetFileName($AgentPath) -notin @('register.cjs', 'register.js') -or
                -not (Test-Path -LiteralPath $AgentPath -PathType Leaf)) {
                throw 'WinSW must launch node.exe and -AgentPath must select the Node auto-instrumentation preload file.'
            }
            if ($arguments -match '(?:^|\s|")(?:-r\S*|--require|--import|--loader|--experimental-loader)') {
                throw 'Node already has a preload or loader launch argument.'
            }
            $runtimeConflicts = 'NODE_OPTIONS$'
            # NODE_OPTIONS treats backslashes as escapes inside quoted paths.
            $startup['NODE_OPTIONS'] = '--require "{0}"' -f $AgentPath.Replace('\', '/')
        }
    }
    if (-not $OtlpEndpoint.IsAbsoluteUri -or $OtlpEndpoint.Scheme -notin @('http', 'https') -or
        $OtlpEndpoint.UserInfo -or $OtlpEndpoint.Query -or $OtlpEndpoint.Fragment -or
        $OtlpEndpoint.AbsolutePath -ne '/') {
        throw 'Specify an HTTP or HTTPS Collector endpoint without credentials, query, fragment or path.'
    }
    if (-not $OTelServiceName) {
        $OTelServiceName = $WindowsServiceName
    }
    if ($OTelServiceName -match '[%\r\n]') {
        throw 'The OpenTelemetry service name cannot contain % or a line break.'
    }

    $settings = [ordered]@{
        OTEL_SERVICE_NAME            = $OTelServiceName
        OTEL_EXPORTER_OTLP_PROTOCOL  = 'http/protobuf'
        OTEL_EXPORTER_OTLP_ENDPOINT  = $OtlpEndpoint.GetLeftPart([UriPartial]::Authority)
        OTEL_PROPAGATORS             = 'tracecontext,baggage'
        OTEL_TRACES_EXPORTER         = 'otlp'
        OTEL_METRICS_EXPORTER        = 'none'
        OTEL_LOGS_EXPORTER           = 'none'
    }

    foreach ($name in $startup.Keys) {
        $settings.Add($name, $startup[$name])
    }

    if ($markers.Count -eq 1) {
        if ($owned.Count -ne $settings.Count) {
            throw 'Instrumentation settings changed. Disable and re-enable the helper to reconfigure.'
        }
        foreach ($entry in $owned) {
            $matches = @($envNodes | Where-Object { $_.GetAttribute('name') -eq $entry.name })
            if ($matches.Count -ne 1 -or $matches[0].GetAttribute('value') -cne $entry.value -or
                $settings[$entry.name] -cne $entry.value) {
                throw 'Instrumentation settings changed. Disable and re-enable the helper to reconfigure.'
            }
        }
        Write-Output "OpenTelemetry is already configured for '$WindowsServiceName'."
        return
    }

    $existingNames = @($envNodes | ForEach-Object { $_.GetAttribute('name') })
    $existingNames += @([Environment]::GetEnvironmentVariables([EnvironmentVariableTarget]::Machine).Keys)
    if ($env:OS -eq 'Windows_NT') {
        $serviceKey = 'HKLM:\SYSTEM\CurrentControlSet\Services\' + $WindowsServiceName
        $serviceEnv = Get-ItemProperty -LiteralPath $serviceKey -Name Environment -ErrorAction SilentlyContinue
        $existingNames += @($serviceEnv.Environment | ForEach-Object { ($_ -split '=', 2)[0] })
    }
    $conflicts = '^(?:OTEL_|DD_|DT_|NEW_RELIC_|NEWRELIC_|APPDYNAMICS_|ELASTIC_APM_|APPLICATIONINSIGHTS_|APPINSIGHTS_|SPLUNK_|' + $runtimeConflicts + ')'
    foreach ($name in $existingNames) {
        if ($name -match $conflicts) {
            throw "Existing service or machine startup setting '$name' conflicts with OpenTelemetry."
        }
    }

    $owned = @(foreach ($name in $settings.Keys) {
        $node = $xml.CreateElement('env')
        $node.SetAttribute('name', $name)
        $node.SetAttribute('value', $settings[$name])
        [void]$service.AppendChild($node)
        [pscustomobject]@{ name = $name; value = $settings[$name] }
    })
    $record = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $owned -Compress)))
    [void]$service.AppendChild($xml.CreateComment($markerPrefix + $record))
}

$temporary = Join-Path (Split-Path -Parent $path) ('.coralogix-instrumentation-' + [guid]::NewGuid().ToString('N') + '.tmp')
try {
    $xml.Save($temporary)
    if ((Get-FileHash -LiteralPath $path).Hash -cne $originalHash) {
        throw 'WinSW XML changed while it was being read. Retry with the updated configuration.'
    }
    [IO.File]::Replace($temporary, $path, [NullString]::Value)
}
finally {
    if (Test-Path -LiteralPath $temporary) {
        Remove-Item -LiteralPath $temporary -Force
    }
}
Write-Output "Updated WinSW configuration for '$WindowsServiceName'. Restart this service to apply the change."
