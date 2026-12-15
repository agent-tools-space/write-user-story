# ユーザーストーリーを整形しているエージェントの実行情報を取得する。

[CmdletBinding()]
param(
    [string]$HomePath,
    [string]$SessionId
)

# 日本語を含むJSONをWindows nativeでもUTF-8で受け渡す。
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$Unknown = "不明"

function Get-WorkfileOwner {
    param([string]$ExplicitSessionId)

    if ($ExplicitSessionId -ceq '${CLAUDE_SESSION_ID}') {
        $ExplicitSessionId = $null
    }
    if ($env:CLAUDECODE -eq "1" -or -not [string]::IsNullOrEmpty($ExplicitSessionId)) {
        $namespace = "claude"
        $identifier = if (-not [string]::IsNullOrEmpty($ExplicitSessionId)) {
            $ExplicitSessionId
        } else {
            $env:CLAUDE_CODE_SESSION_ID
        }
    } else {
        $namespace = "codex"
        $identifier = $env:CODEX_THREAD_ID
    }
    if (-not [string]::IsNullOrWhiteSpace($identifier)) {
        $sha256 = [System.Security.Cryptography.SHA256]::Create()
        try {
            $digest = $sha256.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($identifier))
            return $namespace + "-" + ([System.BitConverter]::ToString($digest).Replace("-", "").ToLowerInvariant())
        } finally {
            $sha256.Dispose()
        }
    }
    return "run-" + [guid]::NewGuid().ToString("N")
}

$workfileOwner = Get-WorkfileOwner $SessionId

if ([string]::IsNullOrWhiteSpace($HomePath)) {
    $HomePath = if (-not [string]::IsNullOrWhiteSpace($env:USERPROFILE)) {
        $env:USERPROFILE
    } else {
        [Environment]::GetFolderPath("UserProfile")
    }
}

function Test-SafeSessionId {
    param([string]$SessionId)

    return (-not [string]::IsNullOrWhiteSpace($SessionId)) -and $SessionId -match '^[0-9A-Za-z._-]+$'
}

function Get-NewestFile {
    param(
        [string[]]$Roots,
        [string]$Filter
    )

    $candidates = New-Object System.Collections.Generic.List[System.IO.FileInfo]
    foreach ($root in $Roots) {
        if (-not (Test-Path -LiteralPath $root -PathType Container)) {
            continue
        }
        try {
            foreach ($file in Get-ChildItem -LiteralPath $root -Filter $Filter -File -Recurse -ErrorAction SilentlyContinue) {
                $candidates.Add($file)
            }
        } catch {
            continue
        }
    }

    return $candidates | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1
}

function Read-JsonLines {
    param([string]$Path)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return
    }
    try {
        foreach ($line in Get-Content -LiteralPath $Path -Encoding UTF8 -ErrorAction Stop) {
            try {
                $line | ConvertFrom-Json -ErrorAction Stop
            } catch {
                continue
            }
        }
    } catch {
        return
    }
}

function Get-ClaudeModel {
    param([string]$TranscriptPath)

    $model = $Unknown
    foreach ($record in Read-JsonLines $TranscriptPath) {
        if ($record.type -ne "assistant") {
            continue
        }
        $candidate = $record.message.model
        if ($candidate -is [string] -and -not [string]::IsNullOrWhiteSpace($candidate) -and $candidate -ne "<synthetic>") {
            $model = $candidate
        }
    }
    return $model
}

function Get-CodexContext {
    param([string]$TranscriptPath)

    $model = $Unknown
    $reasoningLevel = $Unknown

    foreach ($record in Read-JsonLines $TranscriptPath) {
        if ($record.type -eq "turn_context") {
            if ($record.payload.model -is [string] -and -not [string]::IsNullOrWhiteSpace($record.payload.model)) {
                $model = $record.payload.model
            }
            if ($record.payload.effort -is [string] -and -not [string]::IsNullOrWhiteSpace($record.payload.effort)) {
                $reasoningLevel = $record.payload.effort
            }
            continue
        }

        if ($record.type -ne "event_msg" -or $record.payload.type -ne "thread_settings_applied") {
            continue
        }
        $settings = $record.payload.thread_settings
        if ($settings.model -is [string] -and -not [string]::IsNullOrWhiteSpace($settings.model)) {
            $model = $settings.model
        }
        if ($settings.reasoning_effort -is [string] -and -not [string]::IsNullOrWhiteSpace($settings.reasoning_effort)) {
            $reasoningLevel = $settings.reasoning_effort
        }
    }

    return [ordered]@{
        model = $model
        reasoning_level = $reasoningLevel
    }
}

$executionEnvironment = $Unknown
$model = $Unknown
$reasoningLevel = $Unknown

if ($env:CLAUDECODE -eq "1") {
    $executionEnvironment = "Claude Code"
    $sessionId = $env:CLAUDE_CODE_SESSION_ID
    if (Test-SafeSessionId $sessionId) {
        $transcript = Get-NewestFile `
            -Roots @((Join-Path $HomePath ".claude\projects")) `
            -Filter "$sessionId.jsonl"
        if ($null -ne $transcript) {
            $model = Get-ClaudeModel $transcript.FullName
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($env:CLAUDE_EFFORT)) {
        $reasoningLevel = $env:CLAUDE_EFFORT
    }
} elseif (-not [string]::IsNullOrWhiteSpace($env:CODEX_THREAD_ID)) {
    $executionEnvironment = "Codex"
    $sessionId = $env:CODEX_THREAD_ID
    if (Test-SafeSessionId $sessionId) {
        $codexHome = if (-not [string]::IsNullOrWhiteSpace($env:CODEX_HOME)) {
            $env:CODEX_HOME
        } else {
            Join-Path $HomePath ".codex"
        }
        $transcript = Get-NewestFile `
            -Roots @(
                (Join-Path $codexHome "sessions"),
                (Join-Path $codexHome "archived_sessions")
            ) `
            -Filter "*$sessionId.jsonl"
        if ($null -ne $transcript) {
            $codexContext = Get-CodexContext $transcript.FullName
            $model = $codexContext.model
            $reasoningLevel = $codexContext.reasoning_level
        }
    }
}

[ordered]@{
    execution_environment = $executionEnvironment
    model = $model
    reasoning_level = $reasoningLevel
    workfile_owner = $workfileOwner
} | ConvertTo-Json -Compress
