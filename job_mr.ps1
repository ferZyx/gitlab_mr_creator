<#
  new-mr.ps1 — универсальный скрипт для создания GitLab Merge Request из любой поддиректории репозитория.

  ⚙️ Что делает автоматически:
  - Находит корень git-репозитория и origin URL (SSH/HTTPS)
  - Парсит хост GitLab и путь проекта (group[/subgroup]/project)
  - Находит текущую ветку и предлагает target из test и main/release/master (по наличию в origin)
  - Определяет тебя как assignee через /user (по твоему токену)
  - Использует сообщение последнего коммита как заголовок MR (если не указан параметр -Title)
  - Подбирает ревьюера:
      • берёт username из локального кэша per-host (см. ниже)
      • если нет — даёт интерактивный поиск по /users?search= и сохранение выбора в кэш
  - Показывает экран подтверждения и создаёт MR через GitLab API
  - Выводит ссылку на MR

  🔑 Требования (настройка при первом запуске):
    При первом запуске скрипт запросит и сохранит:
    • GitLab Personal Access Token (scope: api)
    • Ревьюера по умолчанию (опционально)
    • Ваш GitLab username для проверки токена (опционально)
    
    Все данные сохраняются в %USERPROFILE%\.gitlab-mr-helper\config.json

  🔄 Сброс настроек:
    ./new-mr.ps1 -ResetToken          # Сбросить только токен
    ./new-mr.ps1 -ResetReviewer       # Сбросить только ревьюера по умолчанию
    ./new-mr.ps1 -ResetUsername       # Сбросить только username
    ./new-mr.ps1 -ResetAll            # Сбросить все настройки

  🎯 Переопределение через переменные окружения (опционально):
    $env:GITLAB_TOKEN = "glpat_xxx"           # приоритет над сохраненным
    $env:GITLAB_REVIEWER = "username"         # приоритет над сохраненным
    $env:GITLAB_ASSIGNEE_USERNAME = "username"  # приоритет над сохраненным

  🗂️ Кэш ревьюера (перехостовой):
  %USERPROFILE%\.gitlab-mr-helper\config.json
  { "hosts": { "test.gitlab.sobes.kz": { "reviewer_username": "mikhail.smirnov" } } }

  ▶ Запуск:
    ./new-mr.ps1                        # обычный режим
    ./new-mr.ps1 -EnableDebug            # режим отладки с подробными логами
    ./new-mr.ps1 -Title "Мой MR" -Wip   # с заголовком и как Draft
    ./new-mr.ps1 -ResetToken             # сбросить только токен
    ./new-mr.ps1 -ResetAll               # сбросить все настройки

  📋 Параметры командной строки:
    -Title "текст"          # Заголовок MR (по умолчанию: сообщение последнего коммита)
    -Wip                    # Создать как Draft MR (добавляет префикс "Draft:")
    -RemoveSourceBranch     # Автоматически удалить исходную ветку после merge
    -Squash                 # Объединить все коммиты в один при слиянии
    -EnableDebug            # Включить подробные логи отладки
    -ResetToken             # Сбросить сохраненный GitLab токен
    -ResetReviewer          # Сбросить сохраненного ревьюера по умолчанию
    -ResetUsername          # Сбросить сохраненный username для проверки токена
    -ResetAll               # Сбросить все настройки

  💡 Примеры комбинирования:
    ./new-mr.ps1 -Title "Крутая фича" -Wip -Squash -RemoveSourceBranch -EnableDebug
    ./new-mr.ps1 -Squash -RemoveSourceBranch    # production-ready MR
    ./new-mr.ps1 -Wip -EnableDebug              # Draft для review с отладкой
    ./new-mr.ps1 -ResetReviewer -EnableDebug    # сбросить ревьюера и создать MR с отладкой
#>

[CmdletBinding()]
param(
  [string]$Title,
  [switch]$Wip,
  [switch]$RemoveSourceBranch,
  [switch]$Squash,
  [switch]$EnableDebug,
  [switch]$ResetToken,        # Сбросить сохраненный GitLab токен
  [switch]$ResetReviewer,     # Сбросить сохраненного ревьюера
  [switch]$ResetUsername,     # Сбросить сохраненный username
  [switch]$ResetAll          # Сбросить все настройки
)

# ========== КОНФИГУРАЦИЯ ==========
# Все настройки теперь сохраняются в конфигурационном файле
# и запрашиваются интерактивно при первом запуске
# ===================================

# Загрузка необходимых .NET сборок
Add-Type -AssemblyName System.Web

# Глобальные переменные для отладки
$Script:DebugMode = $EnableDebug.IsPresent
$Script:LogLevel = if ($Script:DebugMode) { "DEBUG" } else { "INFO" }

function Write-Log([string]$Message, [string]$Level = "INFO") {
  $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
  $logMessage = "[$timestamp] [$Level] $Message"
  
  switch ($Level) {
    "DEBUG" { if ($Script:DebugMode) { Write-Host $logMessage -ForegroundColor Gray } }
    "INFO"  { Write-Host $logMessage -ForegroundColor Green }
    "WARN"  { Write-Host $logMessage -ForegroundColor Yellow }
    "ERROR" { Write-Host $logMessage -ForegroundColor Red }
  }
}

function Write-DebugLog([string]$Message) {
  Write-Log $Message "DEBUG"
}

# Функции для работы с конфигурацией
function Get-ConfigPath() {
  $cfgDir = Join-Path $env:USERPROFILE ".gitlab-mr-helper"
  $cfgPath = Join-Path $cfgDir "config.json"
  if (-not (Test-Path $cfgDir)) { 
    New-Item -Path $cfgDir -ItemType Directory -Force | Out-Null 
  }
  return $cfgPath
}

function Get-Config() {
  $cfgPath = Get-ConfigPath
  if (-not (Test-Path $cfgPath)) { 
    $defaultConfig = @{
      hosts = @{}
      global = @{
        gitlab_token = ""
        default_reviewer = ""
        assignee_username = ""
      }
    }
    ($defaultConfig | ConvertTo-Json -Depth 10) | Out-File -FilePath $cfgPath -Encoding UTF8
    Write-DebugLog "Создан файл конфигурации: $cfgPath"
  }
  
  try { 
    $cfg = Get-Content $cfgPath -Raw | ConvertFrom-Json 
    # Обеспечиваем наличие всех необходимых секций
    if (-not $cfg.hosts) { $cfg | Add-Member -NotePropertyName hosts -NotePropertyValue (@{}) -Force }
    if (-not $cfg.global) { $cfg | Add-Member -NotePropertyName global -NotePropertyValue (@{}) -Force }
    if (-not $cfg.global.gitlab_token) { $cfg.global | Add-Member -NotePropertyName gitlab_token -NotePropertyValue "" -Force }
    if (-not $cfg.global.default_reviewer) { $cfg.global | Add-Member -NotePropertyName default_reviewer -NotePropertyValue "" -Force }
    if (-not $cfg.global.assignee_username) { $cfg.global | Add-Member -NotePropertyName assignee_username -NotePropertyValue "" -Force }
    return $cfg
  } catch { 
    Write-DebugLog "Ошибка при загрузке конфигурации: $($_.Exception.Message)"
    return @{ hosts = @{}; global = @{ gitlab_token = ""; default_reviewer = ""; assignee_username = "" } }
  }
}

function Save-Config($cfg) {
  $cfgPath = Get-ConfigPath
  try {
    ($cfg | ConvertTo-Json -Depth 10) | Out-File -FilePath $cfgPath -Encoding UTF8
    Write-DebugLog "Конфигурация сохранена: $cfgPath"
  } catch {
    Write-Log "Ошибка при сохранении конфигурации: $($_.Exception.Message)" "ERROR"
  }
}

function Reset-ConfigParams() {
  $cfg = Get-Config
  
  if ($ResetAll) {
    Write-Host "🔄 Сброс всех настроек..."
    $cfg.global.gitlab_token = ""
    $cfg.global.default_reviewer = ""
    $cfg.global.assignee_username = ""
    $cfg.hosts = @{}
    Save-Config $cfg
    Write-Host "✅ Все настройки сброшены"
    exit 0
  }
  
  $hasResets = $false
  
  if ($ResetToken) {
    Write-Host "🔄 Сброс GitLab токена..."
    $cfg.global.gitlab_token = ""
    $hasResets = $true
  }
  
  if ($ResetReviewer) {
    Write-Host "🔄 Сброс ревьюера по умолчанию..."
    $cfg.global.default_reviewer = ""
    $hasResets = $true
  }
  
  if ($ResetUsername) {
    Write-Host "🔄 Сброс username..."
    $cfg.global.assignee_username = ""
    $hasResets = $true
  }
  
  if ($hasResets) {
    Save-Config $cfg
    Write-Host "✅ Настройки сброшены. При следующем запуске будут запрошены заново."
    exit 0
  }
}

function Get-GitLabToken() {
  # Приоритет: переменная окружения > сохраненная в конфиге > интерактивный запрос
  if (-not [string]::IsNullOrWhiteSpace($env:GITLAB_TOKEN)) {
    Write-DebugLog "Токен получен из переменной окружения"
    return $env:GITLAB_TOKEN
  }
  
  $cfg = Get-Config
  Write-DebugLog "Проверка gitlab_token в конфиге: '$(if ($cfg.global.gitlab_token) { $cfg.global.gitlab_token.Substring(0, [Math]::Min(10, $cfg.global.gitlab_token.Length)) + "..." } else { "(пусто)" })'"
  
  if (-not [string]::IsNullOrWhiteSpace($cfg.global.gitlab_token)) {
    Write-DebugLog "Токен получен из конфигурации"
    return $cfg.global.gitlab_token
  }
  
  # Интерактивный запрос токена
  Write-Host ""
  Write-Host "🔑 Настройка GitLab токена"
  Write-Host "Для работы скрипта нужен Personal Access Token с правами 'api'"
  Write-Host "Получить можно в: GitLab → Settings → Access Tokens"
  Write-Host ""
  
  do {
    $token = Read-Host "Введите ваш GitLab токен (glpat-...)" -AsSecureString
    $tokenPlain = [Runtime.InteropServices.Marshal]::PtrToStringAuto([Runtime.InteropServices.Marshal]::SecureStringToBSTR($token))
    
    if ([string]::IsNullOrWhiteSpace($tokenPlain)) {
      Write-Host "❌ Токен не может быть пустым" -ForegroundColor Red
      continue
    }
    
    if (-not $tokenPlain.StartsWith("glpat-")) {
      Write-Host "⚠️ Токен должен начинаться с 'glpat-'" -ForegroundColor Yellow
      $confirm = Read-Host "Продолжить с этим токеном? [y/N]"
      if ($confirm -notin @('y','Y','yes','YES')) { continue }
    }
    
    break
  } while ($true)
  
  # Сохраняем токен
  $cfg.global.gitlab_token = $tokenPlain
  Save-Config $cfg
  Write-Host "✅ Токен сохранен"
  Write-DebugLog "Токен сохранен в конфигурации"
  
  return $tokenPlain
}

function Get-DefaultReviewer() {
  # Приоритет: переменная окружения > сохраненная в конфиге > интерактивный запрос
  if (-not [string]::IsNullOrWhiteSpace($env:GITLAB_REVIEWER)) {
    Write-DebugLog "Ревьюер получен из переменной окружения: $env:GITLAB_REVIEWER"
    return $env:GITLAB_REVIEWER
  }
  
  $cfg = Get-Config
  Write-DebugLog "Проверка default_reviewer в конфиге: '$($cfg.global.default_reviewer)'"
  
  if (-not [string]::IsNullOrWhiteSpace($cfg.global.default_reviewer)) {
    Write-DebugLog "Ревьюер получен из конфигурации: $($cfg.global.default_reviewer)"
    return $cfg.global.default_reviewer
  }
  
  # Интерактивный запрос
  Write-Host ""
  Write-Host "👤 Настройка ревьюера по умолчанию"
  Write-Host "Введите username пользователя, который обычно проверяет ваши MR"
  Write-Host "(можно оставить пустым и выбирать каждый раз)"
  Write-Host ""
  
  $reviewer = Read-Host "Username ревьюера по умолчанию"
  
  if (-not [string]::IsNullOrWhiteSpace($reviewer)) {
    $cfg.global.default_reviewer = $reviewer.Trim()
    Save-Config $cfg
    Write-Host "✅ Ревьюер по умолчанию сохранен: @$($cfg.global.default_reviewer)"
    Write-DebugLog "Ревьюер по умолчанию сохранен: $($cfg.global.default_reviewer)"
    return $cfg.global.default_reviewer
  }
  
  Write-DebugLog "Ревьюер по умолчанию не задан"
  return ""
}

function Get-AssigneeUsername() {
  # Приоритет: переменная окружения > сохраненная в конфиге > интерактивный запрос
  if (-not [string]::IsNullOrWhiteSpace($env:GITLAB_ASSIGNEE_USERNAME)) {
    Write-DebugLog "Username получен из переменной окружения: $env:GITLAB_ASSIGNEE_USERNAME"
    return $env:GITLAB_ASSIGNEE_USERNAME
  }
  
  $cfg = Get-Config
  Write-DebugLog "Проверка assignee_username в конфиге: '$($cfg.global.assignee_username)'"
  
  if (-not [string]::IsNullOrWhiteSpace($cfg.global.assignee_username)) {
    Write-DebugLog "Username получен из конфигурации: $($cfg.global.assignee_username)"
    return $cfg.global.assignee_username
  }
  
  # Интерактивный запрос
  Write-Host ""
  Write-Host "🆔 Настройка вашего username"
  Write-Host "Для проверки соответствия токена укажите ваш GitLab username"
  Write-Host "(можно оставить пустым)"
  Write-Host ""
  
  $username = Read-Host "Ваш GitLab username"
  
  if (-not [string]::IsNullOrWhiteSpace($username)) {
    $cfg.global.assignee_username = $username.Trim()
    Save-Config $cfg
    Write-Host "✅ Username сохранен: @$($cfg.global.assignee_username)"
    Write-DebugLog "Username сохранен: $($cfg.global.assignee_username)"
    return $cfg.global.assignee_username
  }
  
  Write-DebugLog "Username не задан"
  return ""
}

function Fail($msg) { 
  Write-Log $msg "ERROR"
  exit 1 
}

function ExecGit([string[]]$arguments) {
  Write-DebugLog "Выполняется команда git: git $($arguments -join ' ')"
  
  $pinfo = New-Object System.Diagnostics.ProcessStartInfo
  $pinfo.FileName = "git"
  $pinfo.RedirectStandardOutput = $true
  $pinfo.RedirectStandardError = $true
  $pinfo.UseShellExecute = $false
  $pinfo.CreateNoWindow = $true
  $pinfo.WorkingDirectory = (Get-Location).Path
  $pinfo.Arguments = ($arguments -join " ")
  $p = New-Object System.Diagnostics.Process
  $p.StartInfo = $pinfo
  $p.Start() | Out-Null
  $stdout = $p.StandardOutput.ReadToEnd()
  $stderr = $p.StandardError.ReadToEnd()
  $p.WaitForExit()
  
  Write-DebugLog "Git exit code: $($p.ExitCode)"
  if ($stdout) { Write-DebugLog "Git stdout: $stdout" }
  if ($stderr) { Write-DebugLog "Git stderr: $stderr" }
  
  if ($p.ExitCode -ne 0) { Fail "git $($arguments -join ' ') failed: $stderr" }
  return $stdout.Trim()
}

function Get-GitLabAPI($url, $qs=@{}) {
  $token = $env:GITLAB_TOKEN
  if ([string]::IsNullOrWhiteSpace($token)) { 
    Fail "❌ GitLab токен не настроен. Запустите скрипт еще раз для настройки."
  }
  
  $uriBuilder = [System.UriBuilder]$url
  if ($qs.Keys.Count -gt 0) {
    $pairs = $qs.Keys | ForEach-Object { "${([System.Web.HttpUtility]::UrlEncode($_))}=${([System.Web.HttpUtility]::UrlEncode([string]$qs[$_]))}" }
    $uriBuilder.Query = ($pairs -join "&")
  }
  
  Write-DebugLog "GET запрос: $($uriBuilder.Uri)"
  if ($qs.Keys.Count -gt 0) { Write-DebugLog "Query params: $($qs | ConvertTo-Json -Compress)" }
  
  $headers = @{ "PRIVATE-TOKEN" = $token }
  try { 
    $result = Invoke-RestMethod -Method GET -Uri $uriBuilder.Uri -Headers $headers -ErrorAction Stop 
    Write-DebugLog "GET успешно выполнен, получено объектов: $($result.Count)"
    return $result
  }
  catch { 
    Write-DebugLog "GET ошибка: $($_.Exception.Message)"
    Fail "GET $url ошибка: $($_.Exception.Message)" 
  }
}

function Post-GitLabAPI($url, $bodyObj) {
  $token = $env:GITLAB_TOKEN
  if ([string]::IsNullOrWhiteSpace($token)) { 
    Fail "❌ GitLab токен не настроен. Запустите скрипт еще раз для настройки."
  }
  
  $headers = @{ "PRIVATE-TOKEN" = $token; "Content-Type" = "application/json" }
  $json = $bodyObj | ConvertTo-Json -Depth 10
  
  Write-DebugLog "POST запрос: $url"
  Write-DebugLog "POST тело: $json"
  
  try { 
    $result = Invoke-RestMethod -Method POST -Uri $url -Headers $headers -Body $json -ErrorAction Stop 
    Write-DebugLog "POST успешно выполнен"
    return $result
  }
  catch { 
    Write-DebugLog "POST ошибка: $($_.Exception.Message)"
    Fail "POST $url ошибка: $($_.Exception.Message)`nТело: $json" 
  }
}

function RemoteHasBranch($name) {
  Write-DebugLog "Проверка наличия ветки '$name' в origin"
  try { 
    $out = ExecGit @("ls-remote","--heads","origin",$name)
    $exists = -not [string]::IsNullOrWhiteSpace($out)
    $statusText = if ($exists) { 'найдена' } else { 'не найдена' }
    Write-DebugLog "Ветка '$name' в origin: $statusText"
    return $exists
  } catch { 
    Write-DebugLog "Ошибка при проверке ветки '$name': $($_.Exception.Message)"
    return $false 
  }
}

# ---------- 1) Проверки и определение окружения ----------
Write-Log "🚀 Запуск скрипта создания MR" "INFO"
Write-DebugLog "Режим отладки включен"

# Обработка команд сброса настроек
Reset-ConfigParams

# Получение настроек (с интерактивным запросом при необходимости)
$env:GITLAB_TOKEN = Get-GitLabToken
$env:GITLAB_REVIEWER = Get-DefaultReviewer  
$env:GITLAB_ASSIGNEE_USERNAME = Get-AssigneeUsername

Write-Log "Проверка git-репозитория..." "INFO"
try { 
  $repoRoot = ExecGit @("rev-parse","--show-toplevel") 
  Write-DebugLog "Корень репозитория: $repoRoot"
} catch { 
  Fail "Не похоже на git-репозиторий" 
}
Set-Location $repoRoot | Out-Null

Write-Log "Определение текущей ветки..." "INFO"
$currentBranch = ExecGit @("rev-parse","--abbrev-ref","HEAD")
Write-DebugLog "Текущая ветка: $currentBranch"
if ($currentBranch -eq "HEAD") { Fail "Сейчас DETACHED HEAD. Переключись на ветку." }

Write-Log "Получение origin URL..." "INFO"
$originUrl = ExecGit @("remote","get-url","origin")
Write-DebugLog "Origin URL: $originUrl"

# Поддержка ssh и https
# ssh:  git@gitlab.example.com:group/subgroup/project.git
# https: https://gitlab.example.com/group/subgroup/project.git
Write-Log "Парсинг GitLab хоста и проекта..." "INFO"
$gitlabHost = $null; $projectPath = $null
if ($originUrl -match "^git@([^:]+):(.+)$") { 
  $gitlabHost = $Matches[1]; $projectPath = $Matches[2] 
  Write-DebugLog "SSH формат: хост=$gitlabHost, путь=$projectPath"
}
elseif ($originUrl -match "^https?://([^/]+)/(.+)$") { 
  $gitlabHost = $Matches[1]; $projectPath = $Matches[2] 
  Write-DebugLog "HTTPS формат: хост=$gitlabHost, путь=$projectPath"
}
else { Fail "Не удалось распарсить origin: $originUrl" }
$projectPath = $projectPath -replace "\.git$",""
$apiBase = "https://$gitlabHost/api/v4"
Write-DebugLog "Очищенный путь проекта: $projectPath"
Write-DebugLog "API base URL: $apiBase"

# --- защита от дебила :) проверяем, что ветка запушена на origin ---
function Test-BranchPushed([string]$branch) {
  Write-Log "Проверка наличия ветки '$branch' в origin..." "INFO"
  
  # есть ли upstream?
  $hasUpstream = $true
  try { 
    $null = ExecGit @("rev-parse","--abbrev-ref","--symbolic-full-name","@{u}") 
    Write-DebugLog "Upstream для ветки '$branch' настроен"
  } catch { 
    $hasUpstream = $false 
    Write-DebugLog "Upstream для ветки '$branch' не настроен"
  }

  if (-not $hasUpstream) {
    Write-Host "Для ветки '$branch' не настроен upstream и она, вероятно, не в origin."
    $pushAns = Read-Host "Запушить сейчас? (git push -u origin $branch) [y/N]"
    if ($pushAns -in @('y','Y','yes','YES')) {
      Write-Log "Отправка ветки в origin..." "INFO"
      $null = ExecGit @("push","-u","origin",$branch)
      return
    } else { Fail "Ветка не запушена — MR создавать нельзя." }
  }
  
  # проверим, что ветка реально существует на origin
  Write-DebugLog "Проверка существования ветки '$branch' на origin"
  $existsRemote = $false
  try { 
    $out = ExecGit @("ls-remote","--heads","origin",$branch)
    $existsRemote = -not [string]::IsNullOrWhiteSpace($out) 
    Write-DebugLog "Результат проверки ветки на origin: $existsRemote"
  } catch { 
    $existsRemote = $false 
    Write-DebugLog "Ошибка при проверке ветки на origin: $($_.Exception.Message)"
  }
  
  if (-not $existsRemote) {
    Write-Host "Ветка '$branch' не найдена на origin."
    $pushAns2 = Read-Host "Запушить сейчас? (git push -u origin $branch) [y/N]"
    if ($pushAns2 -in @('y','Y','yes','YES')) { 
      Write-Log "Отправка ветки в origin..." "INFO"
      $null = ExecGit @("push","-u","origin",$branch) 
    } else { 
      Fail "Ветка не запушена — MR создавать нельзя." 
    }
  }
}

Write-Log "Проверка состояния текущей ветки..." "INFO"
Test-BranchPushed $currentBranch

# ---------- 2) Получаем projectId, тебя, и (позже) ревьюера ----------
Write-Log "Получение информации о проекте и пользователе..." "INFO"
$encodedPath = [System.Web.HttpUtility]::UrlEncode($projectPath)
Write-DebugLog "Закодированный путь проекта: $encodedPath"

$project = Get-GitLabAPI "$apiBase/projects/$encodedPath"
$projectId = $project.id
Write-DebugLog "ID проекта: $projectId"
Write-DebugLog "Полное имя проекта: $($project.path_with_namespace)"
if (-not $projectId) { Fail "Не удалось получить projectId ($projectPath)" }

$me = Get-GitLabAPI "$apiBase/user"
$assigneeId = $me.id

# Отладочная информация о пользователе
Write-DebugLog "Ответ API /user: $($me | ConvertTo-Json -Compress)"
Write-DebugLog "me.username: '$($me.username)'"
Write-DebugLog "me.name: '$($me.name)'"

# Улучшенная логика формирования assigneeLabel
$assigneeLabel = ""
if ($me.username -and $me.username.Trim() -ne "") {
    $assigneeLabel = "@$($me.username)"
} elseif ($me.name -and $me.name.Trim() -ne "") {
    $assigneeLabel = $me.name
} else {
    $assigneeLabel = "ID:$assigneeId"
}

Write-DebugLog "Текущий пользователь: $assigneeLabel (ID: $assigneeId)"

# ---------- 3) Выбор целевой ветки ----------
Write-Log "Определение доступных целевых веток..." "INFO"
$preferredStable = if (RemoteHasBranch "main") { "main" }
  elseif (RemoteHasBranch "release") { "release" }
  elseif (RemoteHasBranch "master") { "master" }
  else { "main" }
Write-DebugLog "Предпочтительная стабильная ветка: $preferredStable"

$targets = @(); if (RemoteHasBranch "test") { $targets += "test" }; $targets += $preferredStable
$targets = $targets | Select-Object -Unique | Where-Object { $_ -ne $currentBranch }
Write-DebugLog "Доступные целевые ветки: $($targets -join ', ')"
if ($targets.Count -eq 0) { Fail "Нет подходящих target-веток (test/main/release/master), или совпадает с текущей." }

Write-Host "Текущая ветка: $currentBranch"
Write-Host "Выбери целевую ветку:"
for ($i=0; $i -lt $targets.Count; $i++) { Write-Host " [$($i+1)] $($targets[$i])" }
$choice = Read-Host "Номер"
if (-not ($choice -as [int]) -or $choice -lt 1 -or $choice -gt $targets.Count) { Fail "Неверный выбор" }
$targetBranch = $targets[$choice-1]
Write-DebugLog "Выбрана целевая ветка: $targetBranch"

# ---------- 4) Заголовок MR ----------
Write-Log "Формирование заголовка MR..." "INFO"
if ([string]::IsNullOrWhiteSpace($Title)) { 
  # Получаем сообщение последнего коммита в текущей ветке
  try {
    $lastCommitMessage = ExecGit @("log", "-1", "--pretty=format:%s")
    if (-not [string]::IsNullOrWhiteSpace($lastCommitMessage)) {
      $Title = $lastCommitMessage.Trim()
      Write-DebugLog "Использовано сообщение последнего коммита как заголовок: '$Title'"
    } else {
      $Title = "$currentBranch → $targetBranch"
      Write-DebugLog "Сообщение коммита пустое, использован заголовок по умолчанию"
    }
  } catch {
    $Title = "$currentBranch → $targetBranch"
    Write-DebugLog "Не удалось получить сообщение коммита, использован заголовок по умолчанию: $($_.Exception.Message)"
  }
}
if ($Wip) { $Title = "Draft: $Title" }
Write-DebugLog "Итоговый заголовок MR: '$Title'"

# ---------- 5) Кэш ревьюера per-host и интерактивный выбор ----------
Write-Log "Настройка ревьюера..." "INFO"
$cfg = Get-Config
$hostCfg = $cfg.hosts.$gitlabHost
$reviewerUsername = $null

# 0) приоритет: значение из конфигурации (уже загружено в $env:GITLAB_REVIEWER)
if (-not [string]::IsNullOrWhiteSpace($env:GITLAB_REVIEWER)) { 
  $reviewerUsername = [string]$env:GITLAB_REVIEWER 
  Write-DebugLog "Ревьюер задан через конфигурацию: $reviewerUsername"
}

# 1) если не задано глобально — читаем из кэша для хоста
if (-not $reviewerUsername -and $hostCfg -and $hostCfg.reviewer_username) { 
  $reviewerUsername = [string]$hostCfg.reviewer_username 
  Write-DebugLog "Ревьюер найден в кэше для хоста '$gitlabHost': $reviewerUsername"
}

# 2) если всё ещё пусто — интерактивный поиск
if (-not $reviewerUsername) {
  Write-Host "Ревьюер для хоста '$gitlabHost' не настроен. Поиск пользователя..."
  $query = Read-Host "Введите часть имени/логина ревьюера"
  if ([string]::IsNullOrWhiteSpace($query)) { 
    Write-Host "Пропуск настройки ревьюера. Можно настроить позже."
    $reviewerUsername = ""
    # НЕ возвращаемся, продолжаем выполнение скрипта
  } else {
    Write-DebugLog "Поиск пользователей по запросу: '$query'"

    $cands = Get-GitLabAPI "$apiBase/users" @{ search = $query }
    if (-not $cands -or $cands.Count -eq 0) { Fail "Никого не нашли по запросу '$query'" }
    Write-DebugLog "Найдено кандидатов: $($cands.Count)"

    $members = Get-GitLabAPI "$apiBase/projects/$projectId/members/all" @{ per_page = 100 }
    Write-DebugLog "Загружено участников проекта: $($members.Count)"
    $memberIds = @{}
    foreach ($m in $members) { $memberIds[[string]$m.id] = $true }
    $filtered = @(); foreach ($u in $cands) { if ($memberIds.ContainsKey([string]$u.id)) { $filtered += $u } }
    if ($filtered.Count -gt 0) { 
      $cands = $filtered 
      Write-DebugLog "Отфильтровано кандидатов (только участники проекта): $($cands.Count)"
    }

    Write-Host "Выберите ревьюера:"
    for ($i=0; $i -lt $cands.Count; $i++) { Write-Host " [$($i+1)] $($cands[$i].name) (@$($cands[$i].username)) id=$($cands[$i].id)" }
    $ri = Read-Host "Номер"
    if (-not ($ri -as [int]) -or $ri -lt 1 -or $ri -gt $cands.Count) { Fail "Неверный выбор" }
    $chosen = $cands[$ri-1]
    $reviewerUsername = $chosen.username
    Write-DebugLog "Выбран ревьюер: $reviewerUsername (ID: $($chosen.id))"

    if (-not $cfg.hosts.$gitlabHost) { $cfg.hosts | Add-Member -NotePropertyName $gitlabHost -NotePropertyValue (@{}) -Force }
    $cfg.hosts.$gitlabHost.reviewer_username = $reviewerUsername
    Save-Config $cfg
    Write-Host "Сохранено: $gitlabHost → reviewer_username=$reviewerUsername"
    Write-DebugLog "Конфигурация сохранена в файл"
  }
}

# Дополнительно: проверка соответствия токена ожидаемому пользователю
if ($env:GITLAB_ASSIGNEE_USERNAME) {
  Write-DebugLog "Проверка соответствия токена ожидаемому пользователю"
  if (-not $me.username -or $me.username.Trim() -eq "") {
    Write-Warning "API /user не вернул username. Получен: name='$($me.name)', id=$($me.id). Проверь токен или права доступа."
  } elseif ($me.username -ne $env:GITLAB_ASSIGNEE_USERNAME) {
    Write-Warning "Токен принадлежит @$($me.username), а ожидается @$($env:GITLAB_ASSIGNEE_USERNAME). Продолжаю, но проверь токен."
  } else {
    Write-DebugLog "Токен соответствует ожидаемому пользователю: @$($env:GITLAB_ASSIGNEE_USERNAME)"
  }
}

# Получим reviewer id по username
Write-DebugLog "Получение ID ревьюера по username: $reviewerUsername"

# Сначала получаем всех участников проекта
Write-DebugLog "Загрузка участников проекта для поиска ревьюера"
$members = Get-GitLabAPI "$apiBase/projects/$projectId/members/all" @{ per_page = 100 }
Write-DebugLog "Загружено участников проекта: $($members.Count)"

# Выводим список участников для отладки
if ($Script:DebugMode) {
  $membersList = ($members | ForEach-Object { "@$($_.username)" }) -join ', '
  Write-DebugLog "Участники проекта: $membersList"
}

# Ищем ревьюера среди участников проекта
$reviewerMember = $members | Where-Object { $_.username -eq $reviewerUsername }

if ($reviewerMember) {
  Write-DebugLog "✅ Найден ревьюер среди участников проекта: @$($reviewerMember.username) (ID: $($reviewerMember.id))"
  $reviewerIds = @($reviewerMember.id)
} else {
  Write-DebugLog "⚠️ Пользователь '$reviewerUsername' не найден среди участников проекта"
  
  # Если не найден среди участников, пробуем общий поиск (для отладки)
  Write-DebugLog "Попытка общего поиска пользователя '$reviewerUsername' для диагностики"
  $rev = Get-GitLabAPI "$apiBase/users" @{ search = $reviewerUsername }
  
  if ($rev -and $rev.Count -gt 0) {
    $exactMatch = $rev | Where-Object { $_.username -eq $reviewerUsername }
    if ($exactMatch) {
      Write-DebugLog "⚠️ Пользователь найден в системе (@$($exactMatch.username), ID: $($exactMatch.id)), но НЕ является участником проекта"
      Write-Warning "Пользователь @$reviewerUsername найден в GitLab, но не является участником проекта. Добавьте его в проект или выберите другого ревьюера."
    } else {
      Write-DebugLog "❌ Пользователь '$reviewerUsername' не найден в системе GitLab"
    }
  } else {
    Write-DebugLog "❌ Общий поиск не дал результатов для '$reviewerUsername'"
  }
  
  Write-Warning "Не удалось получить ревьюера @$reviewerUsername — продолжу без reviewer."
  Write-DebugLog "❌ Пользователь '$reviewerUsername' не найден среди участников проекта"
  $reviewerIds = @()
  $reviewerUsername = $null  # Очищаем username для корректного отображения
  Write-DebugLog "Ревьюер не найден, MR будет создан без ревьюера"
}

# ---------- 6) Подтверждение ----------
Write-Log "Подготовка к созданию MR..." "INFO"
Write-Host ""
Write-Host "Создать MR со следующими параметрами?"
Write-Host "  Проект:     $($project.path_with_namespace)"
Write-Host "  Source:     $currentBranch"
Write-Host "  Target:     $targetBranch"
Write-Host "  Title:      $Title"
Write-Host "  Assignee:   $assigneeLabel"
Write-Host "  Reviewer:   $(if ([string]::IsNullOrWhiteSpace($reviewerUsername)) { '(none)' } else { '@'+$reviewerUsername })"
Write-Host "  Squash:     $($Squash.IsPresent)"
Write-Host "  Auto-remove source: $($RemoveSourceBranch.IsPresent)"
$confirm = Read-Host "[y/N]"
if ($confirm -notin @('y','Y','yes','YES')) { 
  Write-Log "Создание MR отменено пользователем" "INFO"
  exit 0 
}

# ---------- 7) Создание MR ----------
Write-Log "Создание Merge Request..." "INFO"
$body = @{
  source_branch        = $currentBranch
  target_branch        = $targetBranch
  title                = $Title
  remove_source_branch = [bool]$RemoveSourceBranch
  squash               = [bool]$Squash
  assignee_id          = $assigneeId
  assignee_ids         = @($assigneeId)
}
if ($reviewerIds -and $reviewerIds.Count -gt 0) { 
  $body["reviewer_ids"] = $reviewerIds 
  Write-DebugLog "Добавлены reviewer_ids: $($reviewerIds -join ', ')"
} else {
  Write-DebugLog "⚠️ reviewer_ids пустой - ревьюер не будет назначен!"
}

Write-DebugLog "Тело запроса для создания MR: $($body | ConvertTo-Json -Compress)"

if ($reviewerIds -and $reviewerIds.Count -gt 0) {
  Write-DebugLog "✅ В запросе присутствуют reviewer_ids: $($reviewerIds -join ', ')"
} else {
  Write-DebugLog "⚠️ В запросе НЕТ reviewer_ids - MR будет создан без ревьюера!"
}

$mr = Post-GitLabAPI "$apiBase/projects/$projectId/merge_requests" $body

if ($mr.web_url) {
  Write-Host ""
  Write-Log "✅ MR успешно создан!" "INFO"
  Write-Host "✅ MR создан: $($mr.web_url)"
  Write-DebugLog "MR ID: $($mr.iid), Internal ID: $($mr.id)"
  
  # Проверим, что реально получилось с ревьюерами
  if ($mr.reviewers -and $mr.reviewers.Count -gt 0) {
    $reviewerNames = $mr.reviewers | ForEach-Object { "@$($_.username)" }
    Write-DebugLog "✅ Ревьюеры успешно назначены: $($reviewerNames -join ', ')"
    Write-Host "✅ Ревьюеры назначены: $($reviewerNames -join ', ')" -ForegroundColor Green
  } else {
    Write-DebugLog "⚠️ Ревьюеры НЕ назначены в созданном MR"
    Write-Host "⚠️ Ревьюеры НЕ назначены!" -ForegroundColor Yellow
  }
  
  try { 
    Start-Process $mr.web_url | Out-Null 
    Write-DebugLog "Открыта ссылка в браузере"
  } catch {
    Write-DebugLog "Не удалось открыть ссылку в браузере: $($_.Exception.Message)"
  }
} else {
  Write-Host ""
  Write-Log "⚠️ MR создан, но ссылка не получена" "WARN"
  Write-Warning "MR создан, но ссылка не получена. Ответ:"
  $mr | ConvertTo-Json -Depth 10
  Write-DebugLog "Полный ответ от API: $($mr | ConvertTo-Json -Depth 10)"
}

Write-Log "Скрипт завершен" "INFO"
