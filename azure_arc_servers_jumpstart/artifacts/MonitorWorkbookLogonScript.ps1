param([switch]$ObserveOnly, $Witness)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'ArcBox.Host.ps1')

function Read-ArcBoxWorkbookArm([string]$Id, [string]$Query, [securestring]$Token) {
    $code = 0
    $value = Invoke-RestMethod -Uri "https://management.azure.com${Id}?${Query}" -Method Get `
        -Authentication Bearer -Token $Token -MaximumRedirection 0 -TimeoutSec 20 `
        -SkipHttpErrorCheck -StatusCodeVariable code -ErrorAction Stop
    @{Status=[int]$code; Value=$value}
}

function ConvertTo-ArcBoxWorkbookShape($Value) {
    if ($Value -is [System.Collections.IDictionary]) {
        $result = [ordered]@{}
        foreach ($key in $Value.Keys | Sort-Object -CaseSensitive) {
            $result[$key] = ConvertTo-ArcBoxWorkbookShape $Value[$key]
        }
        return $result
    }
    if ($Value -is [array]) { return ,@($Value | ForEach-Object { ConvertTo-ArcBoxWorkbookShape $_ }) }
    return ,$Value
}

function Get-ArcBoxWorkbookState($Intent, [securestring]$Token, $Template) {
    $deployment = Read-ArcBoxWorkbookArm $Intent.deployment 'api-version=2022-09-01' $Token
    if ($deployment.Status -eq 404 -and $deployment.Value.error.code -ceq 'DeploymentNotFound') {
        $item = Read-ArcBoxWorkbookArm $Intent.workbook 'api-version=2021-08-01' $Token
        if ($item.Status -eq 404 -and $item.Value.error.code -cin 'ResourceNotFound','WorkbookNotFound') { return 'absent' }
        Stop-ArcBoxHostStep workbook 'Workbook absence is not confirmed independently of the deployment.'
    }
    if ($deployment.Status -ne 200 -or $deployment.Value.id -ine $Intent.deployment) {
        Stop-ArcBoxHostStep workbook 'The exact workbook deployment could not be read.'
    }
    $properties = $deployment.Value.properties
    $parameters = $properties.parameters
    $active = $properties.provisioningState -cin 'Accepted','Running','Ready','Creating','Updating'
    if ($active -and !$parameters) { return 'active' }
    if ($parameters.workbookId.value -ine $Intent.guid -or $parameters.workbookResourceId.value -ine $Intent.workspace) {
        Stop-ArcBoxHostStep workbook 'The deployment inputs do not match the workbook intent.'
    }
    if ($active) { return 'active' }
    if ($properties.provisioningState -cne 'Succeeded') {
        Stop-ArcBoxHostStep workbook 'The exact workbook deployment returned a failed or unrecognized state.'
    }
    $item = Read-ArcBoxWorkbookArm $Intent.workbook 'api-version=2021-08-01&canFetchContent=true' $Token
    if ($item.Status -eq 404 -and $item.Value.error.code -cin 'ResourceNotFound','WorkbookNotFound') { return 'active' }
    if ($item.Status -ne 200 -or $item.Value.id -ine $Intent.workbook -or $item.Value.kind -ine 'shared' -or
        $item.Value.properties.sourceId -ine $Intent.workspace -or
        $item.Value.properties.displayName -cne $Template.parameters.workbookDisplayName.defaultValue -or
        $item.Value.properties.category -cne $Template.parameters.workbookType.defaultValue) {
        Stop-ArcBoxHostStep workbook 'The exact workbook resource or its workspace does not match the intent.'
    }
    $actual = $item.Value.properties.serializedData | ConvertFrom-Json -AsHashtable -DateKind String -ErrorAction Stop
    $expectedShape = ConvertTo-ArcBoxWorkbookShape $Template.variables.workbookContent
    $actualShape = ConvertTo-ArcBoxWorkbookShape $actual
    if ((ConvertTo-Json -InputObject $actualShape -Depth 100 -Compress) -cne
        (ConvertTo-Json -InputObject $expectedShape -Depth 100 -Compress)) {
        Stop-ArcBoxHostStep workbook 'The workbook content differs from the intended template.'
    }
    'verified'
}

function Stop-ArcBoxWorkbookPending {
    $errorRecord = [InvalidOperationException]::new('Workbook completion is not verified; observe the same deployment, do not submit again.')
    $errorRecord.Data['ArcBoxReason'] = 'workbook'
    $errorRecord.Data['ArcBoxRecoveryPending'] = $true
    throw $errorRecord
}

function Complete-ArcBoxWorkbookIntent {
    param([string]$Work, $Expected, $Template, [securestring]$Token, [string]$TemplateText,
        [switch]$ObserveOnly, [int]$ReadSeconds = 180, $Witness)
    $intentPath = Join-Path $Work 'workbook.intent.json'
    $dispatchPath = Join-Path $Work 'workbook.dispatch.json'
    $okPath = Join-Path $Work 'workbook.ok'
    $intent = Read-ArcBoxPrivateRecord $intentPath
    $dispatch = Read-ArcBoxPrivateRecord $dispatchPath
    $completed = Read-ArcBoxPrivateRecord $okPath
    if (!$intent -and ($ObserveOnly -or $dispatch -or $completed)) { Stop-ArcBoxWorkbookPending }
    foreach ($record in $intent,$dispatch,$completed) {
        if (!$record) { continue }
        foreach ($key in $Expected.Keys) {
            if ($record[$key] -cne $Expected[$key]) { Stop-ArcBoxHostStep workbook 'Workbook private state does not match this intent.' }
        }
    }
    if (!$dispatch -and $completed) { Stop-ArcBoxHostStep workbook 'Workbook completion has no matching dispatch claim.' }
    $state = Get-ArcBoxWorkbookState $Expected $Token $Template
    if (!$dispatch) {
        if ($ObserveOnly) { Stop-ArcBoxWorkbookPending }
        if (!$Witness -or $Witness.tuple.run -cne $Expected.run -or $Witness.tuple.attempt -cne $Expected.attempt -or
            $Witness.tuple.revision -cne $Expected.release -or $Witness.tuple.workbookDeployment -cne $Expected.deploymentName) {
            throw 'foreign-witness-tuple'
        }
        $null = @(Get-ArcBoxWitnessWriterFrames $Witness ([datetimeoffset]::UtcNow))
        if ($state -cne 'absent') { Stop-ArcBoxHostStep workbook 'Workbook state already exists without the matching dispatch claim.' }
        if (!$intent) { Write-ArcBoxPrivateRecord $intentPath $Expected }
        $parameterSource = [IO.File]::ReadAllText((Join-Path $Work 'mgmtMonitorWorkbook.parameters.json')) |
            ConvertFrom-Json -AsHashtable -ErrorAction Stop
        $parameterSource.parameters.workbookResourceId.value = $Expected.workspace
        $parameterSource.parameters['workbookId'] = @{value=$Expected.guid}
        $templatePath = Join-Path $Work 'workbook.json'
        $parameterPath = Join-Path $Work 'workbook.parameters.json'
        [IO.File]::WriteAllText($templatePath,$TemplateText)
        [IO.File]::WriteAllText($parameterPath,(ConvertTo-Json -InputObject $parameterSource -Depth 10))
        Write-ArcBoxPrivateRecord $dispatchPath $Expected
        Write-ArcBoxWitnessAttempt -Witness $Witness -Site 'workbook-submit'
        try {
            Invoke-ArcBoxAz @('deployment','group','create','--name',$Expected.deploymentName,'--subscription',$Expected.subscription,
                '--resource-group',$Expected.group,'--template-file',$templatePath,'--parameters',$parameterPath,
                '--no-wait','--output','none','--only-show-errors')
        } catch {
            Write-ArcBoxJournal workbook WARNING 'Workbook submission response is uncertain; reading the exact deployment without replay.' -Durable
        }
    }
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while ($state -cne 'verified') {
        if ($ObserveOnly -or $clock.Elapsed.TotalSeconds -ge $ReadSeconds) { Stop-ArcBoxWorkbookPending }
        $state = Get-ArcBoxWorkbookState $Expected $Token $Template
        if ($state -cne 'verified') { Start-Sleep -Seconds 5 }
    }
    if (!$ObserveOnly -and !$completed) { Write-ArcBoxPrivateRecord $okPath $Expected }
    Write-ArcBoxJournal workbook INFO 'Named deployment and exact workbook verified; no second submission.' `
        -Owner 'MonitorWorkbookLogonScript.ps1' -Durable
}

function Invoke-ArcBoxWorkbook([string]$Work, [switch]$ObserveOnly, [int]$ReadSeconds = 180, $Witness) {
    $attempt = [Environment]::GetEnvironmentVariable('ArcBoxAttemptId','Machine')
    $run = [Environment]::GetEnvironmentVariable('ArcBoxRunId','Machine')
    $base = [Environment]::GetEnvironmentVariable('templateBaseUrl','Machine')
    if ($attempt -cnotmatch '\A[a-f0-9]{32}\z' -or $run -cnotmatch '\A[a-f0-9]{32}\z' -or
        $base -cnotmatch '\Ahttps://raw\.githubusercontent\.com/folkenne/arc_jumpstart/([a-f0-9]{40})/azure_arc_servers_jumpstart/\z') {
        Stop-ArcBoxHostStep workbook 'Workbook attempt or release identity is invalid.'
    }
    $release = $Matches[1]
    $subscription = $env:subscriptionId
    $group = $env:resourceGroup
    $name = $env:workspaceName
    if ($subscription -notmatch '\A[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}\z' -or
        $group -notmatch '\A[A-Za-z0-9._()-]{1,90}\z' -or $name -notmatch '\A[A-Za-z0-9-]{1,63}\z') {
        Stop-ArcBoxHostStep workbook 'Workbook scope is invalid.'
    }
    $scope = "/subscriptions/$subscription/resourceGroups/$group/providers"
    $workspaceId = "$scope/Microsoft.OperationalInsights/workspaces/$name"
    $deploymentName = "arcbox-workbook-$attempt"
    $intentPath = Join-Path $Work 'workbook.intent.json'
    $intent = Read-ArcBoxPrivateRecord $intentPath
    if (!$intent -and $ObserveOnly) { Stop-ArcBoxWorkbookPending }

    $raw = ([IO.File]::ReadAllText((Join-Path $Work 'mgmtMonitorWorkbook.json'))).
        Replace('<subscriptionId>',$subscription).Replace('<resourceGroup>',$group).Replace('<workspaceName>',$name)
    $template = $raw | ConvertFrom-Json -AsHashtable -DateKind String -ErrorAction Stop
    $templateHash = Get-ArcBoxDevLiveHash ([Text.Encoding]::UTF8.GetBytes($raw))
    $previous = $env:AZURE_CONFIG_DIR
    $token = $null
    try {
        $env:AZURE_CONFIG_DIR = [IO.Directory]::CreateDirectory((Join-Path $Work 'workbook-cli')).FullName
        Invoke-ArcBoxAz @('login','--identity','--output','none')
        $workspace = @(Invoke-ArcBoxAz @('monitor','log-analytics','workspace','show','--subscription',$subscription,
            '--resource-group',$group,'--workspace-name',$name,'--query','id','-o','tsv','--only-show-errors'))
        if ($workspace.Count -ne 1 -or $workspace[0] -ine $workspaceId) {
            Stop-ArcBoxHostStep workbook 'The configured workspace did not resolve at the expected ID.'
        }
        $access = Invoke-ArcBoxAz @('account','get-access-token','--subscription',$subscription,'--resource','https://management.azure.com/',
            '-o','json','--only-show-errors') | Out-String | ConvertFrom-Json -ErrorAction Stop
        if ($access.tenant -ine $env:spnTenantId -or $access.subscription -ine $subscription -or !$access.accessToken) {
            Stop-ArcBoxHostStep workbook 'Managed identity token scope is not the expected tenant and subscription.'
        }
        $token = ConvertTo-SecureString -String $access.accessToken -AsPlainText -Force
        $access = $null
        $guid = if ($intent) { $intent.guid } else { [guid]::NewGuid().ToString('D') }
        if ($guid -cnotmatch '\A[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}\z') {
            Stop-ArcBoxHostStep workbook 'Invalid stable workbook identifier.'
        }
        $expected = [ordered]@{run=$run; attempt=$attempt; release=$release; workspace=$workspaceId; guid=$guid;
            subscription=$subscription; group=$group; deploymentName=$deploymentName;
            deployment="$scope/Microsoft.Resources/deployments/$deploymentName"; workbook="$scope/Microsoft.Insights/workbooks/$guid";
            templateHash=$templateHash}
        Complete-ArcBoxWorkbookIntent -Work $Work -Expected $expected -Template $template -Token $token `
            -TemplateText $raw -ObserveOnly:$ObserveOnly -ReadSeconds $ReadSeconds -Witness $Witness
    } finally {
        if ($token) { $token.Dispose() }
        $env:AZURE_CONFIG_DIR = $previous
    }
}

if (!$ObserveOnly) { Start-Transcript -Path 'C:\ArcBox\Logs\MonitorWorkbookLogonScript.log' -Append | Out-Null }
try {
    Invoke-ArcBoxWorkbook -Work $PSScriptRoot -ObserveOnly:$ObserveOnly -Witness $Witness
} finally {
    if (!$ObserveOnly) {
        try { Stop-Transcript | Out-Null }
        catch { Write-Warning 'Workbook setup could not close its transcript; check the administrator journal.' }
    }
}
