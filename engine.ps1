#__PS__START
<#
  Equicord Plugin Hub — установка и автообновление плагинов для Equicord (Discord), всё в одном файле.
  Плагины берутся из репозитория https://github.com/mancer1033/plugins
  Всё остальное (Git, Node.js, pnpm, Equicord) скачивается автоматически. Права администратора не нужны.
  Тихий режим для планировщика: -Auto
#>
param(
    [string]$Source = "",        # свой источник плагинов: папка / архив / GitHub-репозиторий / zip-ссылка
    [string]$EquicordPath = "",  # куда скачать Equicord (по умолчанию C:\Users\<вы>\Equicord)
    [string]$Proxy = "",         # прокси, например http://127.0.0.1:8080
    [switch]$Auto,
    [string]$Action = ""
)

$ErrorActionPreference = "Stop"
[Console]::OutputEncoding = [Text.Encoding]::UTF8
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 -bor ([Net.SecurityProtocolType]12288)
} catch {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
}
try {
    [Net.WebRequest]::DefaultWebProxy = [Net.WebRequest]::GetSystemWebProxy()
    [Net.WebRequest]::DefaultWebProxy.Credentials = [Net.CredentialCache]::DefaultCredentials
} catch { }
try { $Host.UI.RawUI.WindowTitle = "Equicord Plugin Hub" } catch { }

# без цветовых кодов в выводе pnpm/Equilotl (иначе в консоли «каракули»)
$env:NO_COLOR = "1"
$env:FORCE_COLOR = "0"
$env:npm_config_fetch_retries = "5"
$env:npm_config_fetch_timeout = "120000"
$env:npm_config_fetch_retry_mintimeout = "20000"
$env:GIT_TERMINAL_PROMPT = "0"
$env:GCM_INTERACTIVE = "Never"

$SelfPath   = $env:EQ_SELF
$DataDir    = Join-Path $env:LOCALAPPDATA "EquicordInstaller"
$ToolsDir   = Join-Path $DataDir "tools"
$ConfigFile = Join-Path $DataDir "config.json"
$LogFile    = Join-Path $DataDir "update.log"
$RepoUrl    = "https://github.com/Equicord/Equicord.git"
$DefaultSource = "https://github.com/mancer1033/plugins"
$TaskName   = "EquicordPluginsAutoUpdate"
$script:TempDirs = @()
New-Item -ItemType Directory -Path $DataDir -Force | Out-Null

# ---------- утилиты ----------
function Info($m) { Write-Host "Инфо: $m" -ForegroundColor Cyan }
function Ok($m)   { Write-Host "Готово: $m" -ForegroundColor Green }
function Warn($m) { Write-Host "Внимание: $m" -ForegroundColor Yellow }
function Err($m)  { Write-Host "ОШИБКА: $m" -ForegroundColor Red }

# системные сообщения .NET/Windows приходят по-английски — переводим понятными фразами
function Get-RuReason([string]$msg) {
    if ($msg -match 'underlying connection was closed|secure channel|SSL|TLS|unexpected error occurred on a send|handshake|forcibly closed') {
        return "соединение с сервером оборвано или заблокировано (возможно, мешает VPN, антивирус, фаервол или провайдер)"
    }
    if ($msg -match 'remote name could not be resolved|No such host|name or service') { return "не удаётся найти сервер — проверьте интернет и DNS" }
    if ($msg -match 'timed out|timeout')                  { return "превышено время ожидания ответа сервера" }
    if ($msg -match '403|Forbidden')                      { return "доступ к серверу запрещён (403)" }
    if ($msg -match '404|Not Found')                      { return "файл на сервере не найден (404)" }
    if ($msg -match '429|rate limit')                     { return "слишком много запросов к серверу, повторите позже" }
    if ($msg -match 'proxy|407')                          { return "проблема с прокси-сервером" }
    if ($msg -match 'denied|not have permission|UnauthorizedAccess') { return "нет доступа к файлу или папке" }
    if ($msg -match 'not enough space|disk')              { return "не хватает места на диске" }
    return "непредвиденная ошибка (подробности в файле $DataDir\error.log)"
}

function Get-RuError($e) {
    $msg = if ($e.Exception) { $e.Exception.Message } else { [string]$e }
    try { Add-Content (Join-Path $DataDir "error.log") ("{0}  {1}" -f (Get-Date), $msg) -Encoding UTF8 } catch { }
    if ($msg -match '[А-Яа-яЁё]') { return $msg }      # наши собственные сообщения уже по-русски
    return (Get-RuReason $msg)
}

function Test-Cmd($name) { [bool](Get-Command $name -ErrorAction SilentlyContinue) }

# Проверяет наличие диска до обращения к путям вида D:\folder.
function Test-PathDriveAvailable([string]$path) {
    if ([string]::IsNullOrWhiteSpace($path)) { return $false }
    if ($path -match '^[A-Za-z]:[\\/]') {
        $driveName = $path.Substring(0, 1)
        return [bool](Get-PSDrive -Name $driveName -PSProvider FileSystem -ErrorAction SilentlyContinue)
    }
    return $true
}

# Безопасная проверка путей: отсутствующий диск не должен останавливать весь скрипт.
function Test-PathSafe([string]$path, [string]$type = "") {
    if ([string]::IsNullOrWhiteSpace($path)) { return $false }
    try {
        if ($type) { return [bool](Test-Path -LiteralPath $path -PathType $type -ErrorAction Stop) }
        return [bool](Test-Path -LiteralPath $path -ErrorAction Stop)
    } catch { return $false }
}

# добавляет в начало PATH программы, которые установщик скачал сам
function Use-LocalTools {
    $dirs = @(
        (Join-Path $ToolsDir "pnpm"),
        (Join-Path $ToolsDir "node"),
        (Join-Path $ToolsDir "git\cmd")
    )
    foreach ($d in $dirs) {
        if ((Test-Path $d) -and (($env:Path -split ';') -notcontains $d)) { $env:Path = "$d;$env:Path" }
    }
}

# запуск внешней команды; вывод только на экран, при ошибке — исключение
function Run([string]$exe, [string[]]$arguments, [string]$cwd = $null) {
    $old = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    if ($cwd) { Push-Location $cwd }
    try {
        & $exe @arguments | Out-Host
        $code = $LASTEXITCODE
    } finally {
        if ($cwd) { Pop-Location }
        $ErrorActionPreference = $old
    }
    if ($code -ne 0) { throw "Команда '$exe $($arguments -join ' ')' завершилась с кодом $code" }
}

# git с возвратом текста (или $null при ошибке)
function GitOut([string]$cwd, [string[]]$a) {
    $old = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $o = & git -C $cwd @a 2>$null
        if ($LASTEXITCODE -ne 0) { return $null }
        return ($o | Out-String).Trim()
    } finally { $ErrorActionPreference = $old }
}

function Notify([string]$title, [string]$text) {
    if (-not $Auto) { return }
    try {
        Add-Type -AssemblyName System.Windows.Forms, System.Drawing
        $n = New-Object System.Windows.Forms.NotifyIcon
        $n.Icon = [System.Drawing.SystemIcons]::Information
        $n.BalloonTipTitle = $title
        $n.BalloonTipText = $text
        $n.Visible = $true
        $n.ShowBalloonTip(10000)
        Start-Sleep -Seconds 10
        $n.Dispose()
    } catch { }
}

function New-TempDir {
    $d = Join-Path $env:TEMP ("eqinst_" + [guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Path $d | Out-Null
    $script:TempDirs += $d
    return $d
}

function Remove-TempDirs {
    foreach ($d in $script:TempDirs) { Remove-Item $d -Recurse -Force -ErrorAction SilentlyContinue }
    $script:TempDirs = @()
}

# ---------- шрифт консоли ----------
# Растровый шрифт консоли не умеет русские буквы и рисует вместо них «каракули».
# Переключаем окно на TrueType-шрифт Consolas (в Windows Terminal ничего не меняется).
function Set-ConsoleFont {
    try {
        if (-not ("ConsoleFontHelper" -as [type])) {
            Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class ConsoleFontHelper {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct CONSOLE_FONT_INFOEX {
        public uint cbSize;
        public uint nFont;
        public short X;
        public short Y;
        public int FontFamily;
        public int FontWeight;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)]
        public string FaceName;
    }
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern IntPtr GetStdHandle(int nStdHandle);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool GetCurrentConsoleFontEx(IntPtr h, bool max, ref CONSOLE_FONT_INFOEX i);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool SetCurrentConsoleFontEx(IntPtr h, bool max, ref CONSOLE_FONT_INFOEX i);
    public static bool Apply(string face, short height) {
        IntPtr h = GetStdHandle(-11);
        CONSOLE_FONT_INFOEX i = new CONSOLE_FONT_INFOEX();
        i.cbSize = (uint)Marshal.SizeOf(typeof(CONSOLE_FONT_INFOEX));
        if (!GetCurrentConsoleFontEx(h, false, ref i)) return false;
        i.FaceName = face;
        i.FontFamily = 54;
        i.FontWeight = 400;
        i.X = 0;
        i.Y = height;
        return SetCurrentConsoleFontEx(h, false, ref i);
    }
}
"@
        }
        if (-not [ConsoleFontHelper]::Apply("Consolas", 16)) { [void][ConsoleFontHelper]::Apply("Lucida Console", 16) }
    } catch { }
}

# ---------- скачивание ----------
# сначала встроенный способ PowerShell, при неудаче — curl.exe (есть в Windows 10/11)
function Download-File([string]$url, [string]$out) {
    $currentUri = $null
    try { $currentUri = [uri]$url } catch { throw "Некорректная ссылка для загрузки." }
    if (-not $currentUri.IsAbsoluteUri -or $currentUri.Scheme -ne "https") {
        throw "Загрузка разрешена только по защищённому HTTPS-соединению."
    }

    # Обрабатываем перенаправления вручную: ни один переход не может понизить HTTPS до HTTP.
    $reason = ""
    for ($redirect = 0; $redirect -le 5; $redirect++) {
        $response = $null
        try {
            $request = [Net.HttpWebRequest]::Create($currentUri)
            $request.AllowAutoRedirect = $false
            $request.UserAgent = "EquicordInstaller"
            $request.Timeout = 120000
            $request.ReadWriteTimeout = 120000
            $response = $request.GetResponse()
            $status = [int]$response.StatusCode

            if ($status -ge 300 -and $status -lt 400) {
                $location = $response.Headers["Location"]
                if ([string]::IsNullOrWhiteSpace($location)) {
                    throw "Сервер вернул перенаправление без адреса."
                }
                $nextUri = [uri]::new($currentUri, $location)
                if ($nextUri.Scheme -ne "https") {
                    throw "Сервер попытался перенаправить загрузку на незашифрованное HTTP-соединение."
                }
                $currentUri = $nextUri
                continue
            }

            if ($status -lt 200 -or $status -ge 300) {
                throw "Сервер вернул HTTP $status."
            }

            $inputStream = $response.GetResponseStream()
            $outputStream = [IO.File]::Open($out, [IO.FileMode]::Create, [IO.FileAccess]::Write, [IO.FileShare]::None)
            try {
                $inputStream.CopyTo($outputStream)
            } finally {
                $outputStream.Dispose()
                $inputStream.Dispose()
            }

            if ((Test-Path -LiteralPath $out) -and (Get-Item -LiteralPath $out).Length -gt 0) { return }
            throw "Сервер вернул пустой файл."
        } catch {
            $reason = $_.Exception.Message
            if ($_.Exception.Response) {
                try { $_.Exception.Response.Close() } catch { }
            }
            break
        } finally {
            if ($response) { $response.Dispose() }
        }
    }

    # Резервный клиент сохраняет прежнюю совместимость, но также запрещает HTTP-перенаправления.
    Remove-Item -LiteralPath $out -Force -ErrorAction SilentlyContinue
    $curl = Get-Command curl.exe -ErrorAction SilentlyContinue
    if ($curl) {
        $oldPreference = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        try {
            & $curl.Source -L --fail --silent --show-error --retry 2 --proto "=https" --proto-redir "=https" -A "EquicordInstaller" -o $out $url 2>$null
            if ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $out) -and (Get-Item -LiteralPath $out).Length -gt 0) { return }
        } finally { $ErrorActionPreference = $oldPreference }
        Remove-Item -LiteralPath $out -Force -ErrorAction SilentlyContinue
    }

    throw "Не удалось скачать файл с сайта $($currentUri.Host): $(Get-RuReason $reason)."
}
function Download-Any([string[]]$urls, [string]$out) {
    $last = $null
    foreach ($u in $urls) {
        try { Download-File $u $out; return } catch { $last = $_; Warn "Не получилось с $(([uri]$u).Host), пробую другой адрес..." }
    }
    throw $last
}

function Get-Json([string]$url) {
    $tmp = New-TempDir
    $f = Join-Path $tmp "data.json"
    Download-File $url $f
    return (Get-Content $f -Raw -Encoding UTF8 | ConvertFrom-Json)
}

function Expand-Zip([string]$zip, [string]$dest) {
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    New-Item -ItemType Directory -Path $dest -Force | Out-Null
    [IO.Compression.ZipFile]::ExtractToDirectory($zip, $dest)
}

# ---------- сеть: прокси и проверка доступности ----------
function Apply-Proxy($cfg) {
    if ($Proxy) { $cfg.proxy = $Proxy; Save-Config $cfg }
    $p = $cfg.proxy
    if (-not $p) { return }
    $env:HTTP_PROXY = $p; $env:HTTPS_PROXY = $p; $env:http_proxy = $p; $env:https_proxy = $p
    try { [Net.WebRequest]::DefaultWebProxy = New-Object Net.WebProxy($p, $true) } catch { }
    Info "Использую прокси-сервер: $p"
}

function Set-Proxy($cfg) {
    Write-Host ""
    Write-Host "Прокси нужен, если сайты (GitHub, npm) не открываются. Формат: http://адрес:порт"
    $p = (Read-Host "Прокси (Enter = не менять, минус - = отключить)").Trim()
    if (-not $p) { return }
    if ($p -eq "-") {
        $cfg.proxy = ""
        Remove-Item Env:HTTP_PROXY, Env:HTTPS_PROXY, Env:http_proxy, Env:https_proxy -ErrorAction SilentlyContinue
        Save-Config $cfg
        Ok "Прокси отключён."
        return
    }
    $cfg.proxy = $p
    Save-Config $cfg
    Apply-Proxy $cfg
    Ok "Прокси сохранён."
}

function Test-Host([string]$h, [int]$port = 443, [int]$ms = 6000) {
    try {
        $c = New-Object Net.Sockets.TcpClient
        $iar = $c.BeginConnect($h, $port, $null, $null)
        $ok = $iar.AsyncWaitHandle.WaitOne($ms, $false) -and $c.Connected
        $c.Close()
        return $ok
    } catch { return $false }
}

# ---------- установка нужных программ (без прав администратора) ----------
function Install-Git {
    Info "Git не найден — скачиваю портативную версию (MinGit)..."
    $release = $null
    try {
        $release = Get-Json "https://api.github.com/repos/git-for-windows/git/releases/latest"
    } catch {
        throw "Не удалось получить официальный манифест Git for Windows. Загрузка MinGit отменена без проверки SHA-256."
    }
    $arch = if ($env:PROCESSOR_ARCHITECTURE -eq "ARM64") { "arm64" } else { "64-bit" }
    $assetPattern = if ($arch -eq "arm64") { '^MinGit-[\d\.]+-arm64\.zip
    $dest = Join-Path $ToolsDir "git"
    if (Test-Path $dest) { Remove-Item $dest -Recurse -Force }
    New-Item -ItemType Directory -Path $dest -Force | Out-Null
    Expand-Zip $zip $dest
    Use-LocalTools
    if (-not (Test-Cmd git)) { throw "Git скачан, но не запускается. Установите его вручную: https://git-scm.com" }
    Ok "Git установлен: $(& git --version)"
}

function Get-NodeMajor {
    try {
        $v = ((& node --version) -replace '^v', '').Trim()
        return [int]($v.Split('.')[0])
    } catch { return 0 }
}

function Install-Node {
    $arch = if ($env:PROCESSOR_ARCHITECTURE -eq "ARM64") { "arm64" } else { "x64" }
    Info "Node.js 22+ не найден — скачиваю портативную версию..."
    $bases = @("https://nodejs.org/dist", "https://cdn.npmmirror.com/binaries/node")

    # узнаём последнюю LTS-версию; если не вышло — берём известную
    $ver = $null
    foreach ($b in $bases) {
        try {
            $idx = Get-Json "$b/index.json"
            $lts = $idx | Where-Object { $_.lts } | Select-Object -First 1
            if ($lts) { $ver = $lts.version; break }
        } catch { Warn "Не удалось получить список версий Node.js с $(([uri]$b).Host)." }
    }
    if (-not $ver) { $ver = "v22.12.0"; Warn "Беру проверенную версию Node.js $ver." }
    $name = "node-$ver-win-$arch"

    $tmp = New-TempDir
    $zip = Join-Path $tmp "node.zip"
    $ex = Join-Path $tmp "x"
    $verified = $false
    $lastDownloadError = $null
    foreach ($base in $bases) {
        try {
            $checksums = Join-Path $tmp "SHASUMS256.txt"
            Download-File "$base/$ver/$name.zip" $zip
            Download-File "$base/$ver/SHASUMS256.txt" $checksums
            $checksumLine = Select-String -Path $checksums -Pattern ("^([a-fA-F0-9]{64})\s+\*?" + [regex]::Escape($name + ".zip") + "$") |
                            Select-Object -First 1
            if (-not $checksumLine) { throw "В манифесте Node.js отсутствует SHA-256 для $name.zip." }
            $hashMatch = [regex]::Match($checksumLine.Line, '^([a-fA-F0-9]{64})\s+\*?')
            if (-not $hashMatch.Success) { throw "Не удалось разобрать SHA-256 для $name.zip." }
            $expectedHash = $hashMatch.Groups[1].Value.ToLowerInvariant()
            $actualHash = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash.ToLowerInvariant()
            if ($actualHash -ne $expectedHash) { throw "Контрольная сумма архива Node.js не совпала." }
            $verified = $true
            break
        } catch {
            $lastDownloadError = $_
            Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $checksums -Force -ErrorAction SilentlyContinue
            Warn "Не удалось проверить Node.js через $(([uri]$base).Host); пробую следующий официальный/зеркальный источник."
        }
    }
    if (-not $verified) { throw "Не удалось скачать и проверить архив Node.js: $lastDownloadError" }

    Info "Распаковываю Node.js $ver (это может занять минуту)..."
    $ex = Join-Path $tmp "x"
    Expand-Zip $zip $ex
    $dest = Join-Path $ToolsDir "node"
    if (Test-Path $dest) { Remove-Item $dest -Recurse -Force }
    New-Item -ItemType Directory -Path $ToolsDir -Force | Out-Null
    Move-Item (Join-Path $ex $name) $dest
    Use-LocalTools
    if (-not (Test-Cmd node) -or (Get-NodeMajor) -lt 22) { throw "Не удалось установить Node.js 22+. Установите его вручную: https://nodejs.org" }
    Ok "Node.js установлен: $(& node --version)"
}

function Install-Pnpm {
    Info "pnpm не найден — устанавливаю..."
    $dir = Join-Path $ToolsDir "pnpm"
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    try {
        Run npm @("install", "-g", "pnpm", "--prefix", $dir)
    } catch {
        Warn "Основной реестр npm недоступен, пробую зеркало..."
        Run npm @("install", "-g", "pnpm", "--prefix", $dir, "--registry", "https://registry.npmmirror.com")
    }
    Use-LocalTools
    if (-not (Test-Cmd pnpm)) { throw "pnpm установлен, но не найден. Перезапустите установщик." }
    Ok "pnpm установлен: $(& pnpm --version)"
}

function Ensure-Prereqs {
    Use-LocalTools
    if (-not (Test-Cmd git)) { Install-Git }
    if (-not (Test-Cmd node) -or (Get-NodeMajor) -lt 22) { Install-Node }
    if (-not (Test-Cmd pnpm)) { Install-Pnpm }
    Ok "Git, Node.js и pnpm готовы."
}

# ---------- конфиг ----------
function Load-Config {
    $cfg = @{ equicordPath = ""; equicordMode = "git"; equicordSha = ""; pluginSource = ""; discordVersion = ""; proxy = ""; devBadgeBuilt = ""; injected = $false; autoNew = $false; cfgVersion = 0; hashes = @{} }
    if (Test-Path $ConfigFile) {
        try {
            $j = Get-Content $ConfigFile -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($k in "equicordPath", "equicordMode", "equicordSha", "pluginSource", "discordVersion", "proxy", "devBadgeBuilt") {
                if ($j.$k) { $cfg[$k] = [string]$j.$k }
            }
            $cfg.injected = [bool]$j.injected
            $cfg.autoNew = [bool]$j.autoNew
            $cfg.cfgVersion = [int]$j.cfgVersion
            if ($j.hashes) {
                $j.hashes.PSObject.Properties | ForEach-Object { $cfg.hashes[$_.Name] = [string]$_.Value }
            }
        } catch { }
    }
    if ($cfg.cfgVersion -lt 2) {
        # раньше источником были вшитые плагины — теперь по умолчанию репозиторий
        if (-not $cfg.pluginSource -or $cfg.pluginSource -eq "embedded") { $cfg.pluginSource = $DefaultSource }
        $cfg.autoNew = $true
        $cfg.cfgVersion = 2
    }
    return $cfg
}
function Save-Config($cfg) { $cfg | ConvertTo-Json -Depth 4 | Set-Content $ConfigFile -Encoding UTF8 }

# ---------- Equicord ----------
# Запускает git clone отдельно, чтобы показать настоящее сообщение Git при коде 128.
function Invoke-EquicordGitClone([string]$destination) {
    $old = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    $output = @()
    $code = 1
    try {
        $rawOutput = & git clone --depth 1 $RepoUrl $destination 2>&1
        $code = $LASTEXITCODE
        $output = @($rawOutput | ForEach-Object { [string]$_ })
    } catch {
        $output += $_.Exception.Message
        $code = 1
    } finally {
        $ErrorActionPreference = $old
    }
    return @{ code = [int]$code; output = ($output -join [Environment]::NewLine) }
}

function Get-EquicordLatestSha {
    try {
        $commit = Get-Json "https://api.github.com/repos/Equicord/Equicord/commits/main"
        if ($commit.sha) { return [string]$commit.sha }
    } catch { }
    return ""
}

# Скачивает проверенный ZIP-снимок репозитория и возвращает SHA, соответствующий архиву.
function Expand-EquicordArchive([string]$destination, [string]$sha = "") {
    $tmp = New-TempDir
    $zip = Join-Path $tmp "equicord-main.zip"
    $extract = Join-Path $tmp "extract"

    if (-not $sha) { $sha = Get-EquicordLatestSha }
    if ($sha) {
        $urls = @(
            "https://codeload.github.com/Equicord/Equicord/zip/$sha",
            "https://github.com/Equicord/Equicord/archive/$sha.zip"
        )
    } else {
        $urls = @(
            "https://codeload.github.com/Equicord/Equicord/zip/refs/heads/main",
            "https://github.com/Equicord/Equicord/archive/refs/heads/main.zip"
        )
    }

    Info "Скачиваю исходники Equicord через ZIP-архив..."
    Download-Any $urls $zip
    New-Item -ItemType Directory -Path $extract -Force | Out-Null
    Expand-Zip $zip $extract

    $root = Get-ChildItem -LiteralPath $extract -Directory -ErrorAction Stop | Select-Object -First 1
    if (-not $root) { throw "GitHub вернул ZIP без папки с исходниками Equicord." }
    $packageFile = Join-Path $root.FullName "package.json"
    if (-not (Test-PathSafe $packageFile)) { throw "В ZIP-архиве не найден package.json; архив не похож на Equicord." }
    try {
        $package = Get-Content $packageFile -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($package.name -ne "equicord") { throw "Неверное имя пакета: $($package.name)" }
    } catch { throw "Проверка ZIP-архива Equicord не пройдена: $($_.Exception.Message)" }

    # Здесь разрешено очищать каталог: функция вызывается только для новой/пустой установки.
    if (Test-PathSafe $destination) { Remove-Item -LiteralPath $destination -Recurse -Force }
    New-Item -ItemType Directory -Path $destination -Force | Out-Null
    foreach ($item in Get-ChildItem -LiteralPath $root.FullName -Force) {
        Move-Item -LiteralPath $item.FullName -Destination $destination -Force
    }
    return $sha
}

# Обновление ZIP-установки: не трогаем node_modules, dist и пользовательские плагины.
# Новые исходники накладываются поверх текущих, поэтому локальные дополнительные файлы сохраняются.
function Copy-EquicordArchiveTree([string]$source, [string]$destination, [string]$relative = "") {
    if (-not (Test-PathSafe $destination)) { New-Item -ItemType Directory -Path $destination -Force | Out-Null }
    foreach ($item in Get-ChildItem -LiteralPath $source -Force) {
        $rel = if ($relative) { "$relative\$($item.Name)" } else { $item.Name }
        $normalized = $rel -replace '/', '\'
        if ($normalized -match '^(node_modules|dist|\.git)$' -or $normalized -match '^src\\userplugins$') { continue }
        $target = Join-Path $destination $item.Name
        if ($item.PSIsContainer) {
            if (-not (Test-PathSafe $target)) { New-Item -ItemType Directory -Path $target -Force | Out-Null }
            Copy-EquicordArchiveTree $item.FullName $target $rel
        } else {
            Copy-Item -LiteralPath $item.FullName -Destination $target -Force
        }
    }
}

# если Equicord ещё нет — скачивает его сам
function Get-EquicordDir($cfg) {
    $path = $EquicordPath
    if (-not $path) { $path = $cfg.equicordPath }

    # Если в параметре/конфиге остался путь на отключённый диск, выбираем доступное место.
    if ($path -and -not (Test-PathDriveAvailable $path)) {
        $missingDrive = $path.Substring(0, 2)
        if ($EquicordPath) {
            throw "Указанный диск $missingDrive недоступен. Подключите его или задайте EquicordPath на существующем диске."
        }
        Warn "В настройках сохранён путь '$path', но диск $missingDrive не подключён. Выберу папку в профиле пользователя."
        $path = ""
        $cfg.equicordPath = ""
    }

    if (-not $path) {
        $driveCandidates = @(Get-PSDrive -PSProvider FileSystem -ErrorAction SilentlyContinue |
            Where-Object { $_.Root -match '^[A-Za-z]:\\$' } |
            ForEach-Object { Join-Path $_.Root "Equicord" })
        $cands = @("$env:USERPROFILE\Equicord", "$env:USERPROFILE\Documents\Equicord", "$env:USERPROFILE\Desktop\Equicord",
                   "$env:USERPROFILE\Downloads\Equicord", "$env:USERPROFILE\source\repos\Equicord", "$env:USERPROFILE\Projects\Equicord",
                   "C:\Equicord") + $driveCandidates
        foreach ($c in ($cands | Select-Object -Unique)) {
            $pj = Join-Path $c "package.json"
            if (-not (Test-PathSafe $pj)) { continue }
            $isEq = $false
            try { $isEq = ((Get-Content $pj -Raw -Encoding UTF8 | ConvertFrom-Json).name -match 'equicord') } catch { }
            if ($isEq) {
                Info "Найден уже установленный Equicord: $c — использую его автоматически."
                $path = $c
                break
            }
        }
        if (-not $path) { $path = Join-Path $env:USERPROFILE "Equicord" }
    }

    if (-not (Test-PathSafe (Join-Path $path "package.json"))) {
        Info "Equicord не найден — скачиваю в $path ..."
        if ((Test-PathSafe $path) -and @(Get-ChildItem -LiteralPath $path -Force).Count -gt 0) {
            throw "Папка $path не пуста и в ней нет Equicord. Укажите другую папку через параметр -EquicordPath."
        }
        $parent = Split-Path -Parent $path
        if ($parent -and -not (Test-PathSafe $parent)) {
            New-Item -ItemType Directory -Path $parent -Force | Out-Null
        }

        $clone = Invoke-EquicordGitClone $path
        if ($clone.code -eq 0 -and (Test-PathSafe (Join-Path $path "package.json"))) {
            $cfg.equicordMode = "git"
            $cfg.equicordSha = ""
            Ok "Equicord скачан через Git."
        } else {
            $gitDetails = $clone.output
            if ($gitDetails) {
                Warn "Git clone завершился с кодом $($clone.code). Ответ Git:"
                Write-Host $gitDetails -ForegroundColor DarkYellow
            } else {
                Warn "Git clone завершился с кодом $($clone.code), подробности Git не вернул."
            }
            try {
                $cfg.equicordSha = Expand-EquicordArchive $path
                $cfg.equicordMode = "archive"
                Ok "Equicord скачан через ZIP. Git для первоначальной загрузки не потребовался."
            } catch {
                $zipError = $_.Exception.Message
                $log = Join-Path $DataDir "git-clone.log"
                try {
                    @("URL: $RepoUrl", "Код Git: $($clone.code)", $gitDetails, "ZIP: $zipError") |
                        Set-Content -LiteralPath $log -Encoding UTF8
                } catch { }
                throw "Не удалось скачать Equicord ни через Git, ни через ZIP. Git: $gitDetails ZIP: $zipError Проверьте DNS/прокси и доступ к github.com и codeload.github.com. Подробности: $log"
            }
        }
    } else {
        if (Test-PathSafe (Join-Path $path ".git")) { $cfg.equicordMode = "git" }
        elseif (-not $cfg.equicordMode -or $cfg.equicordMode -eq "git") { $cfg.equicordMode = "archive" }
    }

    $cfg.equicordPath = $path
    Save-Config $cfg
    return $path
}

# true, если подтянули новые коммиты или обновлён ZIP-снимок
function Update-EquicordRepo($eq, $cfg) {
    if (-not (Test-PathSafe (Join-Path $eq ".git"))) {
        $remoteSha = Get-EquicordLatestSha
        if (-not $remoteSha) {
            Warn "Не удалось проверить обновления Equicord через GitHub API; оставляю текущую версию."
            return $false
        }
        if ($cfg.equicordSha -and $cfg.equicordSha -eq $remoteSha) { return $false }

        Info "Доступна новая версия Equicord, обновляю ZIP-снимок..."
        $tmp = New-TempDir
        $zip = Join-Path $tmp "equicord-update.zip"
        $extract = Join-Path $tmp "extract"
        Download-Any @(
            "https://codeload.github.com/Equicord/Equicord/zip/$remoteSha",
            "https://github.com/Equicord/Equicord/archive/$remoteSha.zip"
        ) $zip
        New-Item -ItemType Directory -Path $extract -Force | Out-Null
        Expand-Zip $zip $extract
        $root = Get-ChildItem -LiteralPath $extract -Directory -ErrorAction Stop | Select-Object -First 1
        if (-not $root -or -not (Test-PathSafe (Join-Path $root.FullName "package.json"))) {
            throw "GitHub вернул архив обновления без package.json Equicord."
        }
        $package = Get-Content (Join-Path $root.FullName "package.json") -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($package.name -ne "equicord") { throw "Архив обновления не прошёл проверку имени пакета Equicord." }
        Copy-EquicordArchiveTree $root.FullName $eq
        $cfg.equicordSha = $remoteSha
        $cfg.equicordMode = "archive"
        Save-Config $cfg
        Ok "Исходники Equicord обновлены из ZIP; пользовательские плагины и node_modules сохранены."
        return $true
    }

    Run git @("fetch", "--quiet") $eq
    $local  = GitOut $eq @("rev-parse", "HEAD")
    $remote = GitOut $eq @("rev-parse", "@{u}")
    if (-not $remote -or $local -eq $remote) { return $false }
    Info "Вышло обновление Equicord, обновляю..."
    Run git @("pull", "--ff-only") $eq
    return $true
}

# проект просит конкретную версию pnpm (поле packageManager) — ставим именно её
function Match-PnpmVersion($eq) {
    $old = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $pkg = Get-Content (Join-Path $eq "package.json") -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($pkg.packageManager -match '^pnpm@(\d+\.\d+\.\d+)') {
            $want = $Matches[1]
            $have = ((& pnpm --version 2>$null) | Out-String).Trim()
            if ($have -and $have -ne $want) {
                Info "Проект требует pnpm $want (сейчас $have) — ставлю нужную версию..."
                & npm install -g "pnpm@$want" --prefix (Join-Path $ToolsDir "pnpm") 2>&1 | Out-Null
                Use-LocalTools
            }
        }
    } catch {
        Warn "Не удалось подобрать версию pnpm, продолжаю с текущей."
    } finally { $ErrorActionPreference = $old }
}

function Build-Equicord($eq, $cfg) {
    Info "Дальше сторонние программы (pnpm, Equicord) выводят текст на английском — так и должно быть."
    Info "Это займёт несколько минут, не закрывайте окно."
    Match-PnpmVersion $eq
    if (Install-DevBadge $eq) { Ok "Установлен обязательный плагин: devBadge" }

    # В ZIP нет .git. Сам Equicord поддерживает эти переменные для Git SHA и origin.
    $oldHash = $env:EQUICORD_HASH
    $oldRemote = $env:EQUICORD_REMOTE
    if (-not (Test-PathSafe (Join-Path $eq ".git"))) {
        $env:EQUICORD_HASH = if ($cfg.equicordSha) { [string]$cfg.equicordSha } else { "archive" }
        $env:EQUICORD_REMOTE = "Equicord/Equicord"
    } else {
        Remove-Item Env:EQUICORD_HASH, Env:EQUICORD_REMOTE -ErrorAction SilentlyContinue
    }

    try {
        Info "Устанавливаю зависимости (pnpm install)..."
        $ok = $false
        for ($try = 1; $try -le 3 -and -not $ok; $try++) {
            try {
                Run pnpm @("install", "--frozen-lockfile") $eq
                $ok = $true
            } catch {
                if ($try -lt 3) { Warn "Попытка $try из 3 не удалась, повторяю через 10 секунд..."; Start-Sleep -Seconds 10 }
            }
        }
        if (-not $ok) {
            Info "Проверяю доступность сайтов..."
            $bad = @("github.com", "codeload.github.com", "registry.npmjs.org") | Where-Object { -not (Test-Host $_) }
            if ($bad.Count -gt 0) {
                throw "Не удалось скачать зависимости: недоступны сайты $($bad -join ', '). Включите VPN или укажите прокси (вкладка «Настройки») и повторите установку."
            }
            throw "Не удалось установить зависимости (pnpm install). Подробности — в сообщениях выше."
        }
        Info "Собираю Equicord (pnpm build)..."
        Run pnpm @("build") $eq
        $cfg.devBadgeBuilt = Get-DirHash (Join-Path $eq "src\userplugins\devBadge")
        Save-Config $cfg
        Ok "Сборка завершена."
    } finally {
        if ($null -ne $oldHash) { $env:EQUICORD_HASH = $oldHash } else { Remove-Item Env:EQUICORD_HASH -ErrorAction SilentlyContinue }
        if ($null -ne $oldRemote) { $env:EQUICORD_REMOTE = $oldRemote } else { Remove-Item Env:EQUICORD_REMOTE -ErrorAction SilentlyContinue }
    }
}

function Get-DiscordVersion {
    $parts = foreach ($n in "Discord", "DiscordCanary", "DiscordPTB") {
        $root = Join-Path $env:LOCALAPPDATA $n
        $last = Get-ChildItem $root -Directory -Filter "app-*" -ErrorAction SilentlyContinue |
                Sort-Object { try { [version]($_.Name -replace '^app-', '') } catch { [version]"0.0" } } |
                Select-Object -Last 1
        if ($last) { "$n/$($last.Name)" }
    }
    return ($parts -join ",")
}

function Test-IsAdmin {
    return ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# ветки Discord, в которых Equicord реально внедрён (установщик подменяет app.asar, оригинал остаётся как _app.asar)
function Start-Discord {
    foreach ($n in "Discord", "DiscordCanary", "DiscordPTB") {
        $upd = Join-Path $env:LOCALAPPDATA "$n\Update.exe"
        if (Test-Path $upd) { Start-Process $upd -ArgumentList "--processStart", "$n.exe"; return $true }
    }
    return $false
}

# внедрение: меню установщика Equicord интерактивное, поэтому запускаем его в этом же окне, без конвейера
function Find-SevenZip {
    $c = @((Join-Path $ToolsDir "7zip\7z.exe"), "$env:ProgramFiles\7-Zip\7z.exe", "${env:ProgramFiles(x86)}\7-Zip\7z.exe")
    foreach ($p in $c) { if (Test-Path $p) { return $p } }
    $g = Get-Command 7z -ErrorAction SilentlyContinue
    if ($g) { return $g.Source }
    return $null
}

function Install-SevenZip {
    $dir = Join-Path $ToolsDir "7zip"
    if (Test-Path (Join-Path $dir "7z.exe")) { return }
    Info "Для распаковки .rar скачиваю 7-Zip..."
    try {
        $html = (Invoke-WebRequest -Uri "https://www.7-zip.org/download.html" -UseBasicParsing).Content
    } catch {
        throw "Не удалось открыть сайт 7-Zip. Установите 7-Zip или WinRAR вручную и запустите установщик снова."
    }
    $m = [regex]::Match($html, 'a/(7z\d+-x64\.msi)')
    if (-not $m.Success) { throw "Не нашёл установщик 7-Zip на сайте. Установите 7-Zip или WinRAR вручную." }
    $name = $m.Groups[1].Value

    $tmp = New-TempDir
    $msi = Join-Path $tmp $name
    Download-File "https://www.7-zip.org/a/$name" $msi
    $ex = Join-Path $tmp "x"
    Start-Process msiexec.exe -ArgumentList "/a `"$msi`" /qn TARGETDIR=`"$ex`"" -Wait | Out-Null
    $exe = Get-ChildItem $ex -Recurse -Filter "7z.exe" -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $exe) { throw "Не удалось распаковать 7-Zip. Установите 7-Zip или WinRAR вручную." }
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    Copy-Item (Join-Path $exe.DirectoryName "*") $dir -Recurse -Force
    Ok "7-Zip готов."
}

function Try-Extract([string]$file, [string]$tmp) {
    $old = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $sevenZ = Find-SevenZip
        if ($sevenZ) {
            & $sevenZ x "-o$tmp" -y $file | Out-Null
            if ($LASTEXITCODE -eq 0) { return $true }
        }
        if (Test-Cmd tar) {                         # tar.exe в Windows 10+
            & tar -xf $file -C $tmp 2>$null
            if ($LASTEXITCODE -eq 0) { return $true }
        }
        foreach ($u in @("$env:ProgramFiles\WinRAR\UnRAR.exe", "${env:ProgramFiles(x86)}\WinRAR\UnRAR.exe")) {
            if (Test-Path $u) {
                & $u x -y $file "$tmp\" | Out-Null
                if ($LASTEXITCODE -eq 0) { return $true }
            }
        }
        return $false
    } finally { $ErrorActionPreference = $old }
}

function Expand-Source([string]$file) {
    $tmp = New-TempDir
    if ([IO.Path]::GetExtension($file).ToLower() -eq ".zip") {
        Expand-Zip $file $tmp
        return $tmp
    }
    if (-not (Try-Extract $file $tmp)) {
        Install-SevenZip
        if (-not (Try-Extract $file $tmp)) {
            throw "Не удалось распаковать архив. Установите 7-Zip или WinRAR и запустите установщик снова."
        }
    }
    return $tmp
}

# ---------- источник плагинов ----------
# по умолчанию плагины берутся из репозитория автора
function Get-SourceSpec($cfg) {
    if ($Source) { return $Source }
    if ($cfg.pluginSource) { return $cfg.pluginSource }
    return $DefaultSource
}

# GitHub ZIP доступен даже в сетях, где Git smart HTTP заблокирован.
function Get-GitHubArchiveUrls([string]$src) {
    if ($src -match '^https?://github\.com/([^/]+)/([^/?#]+?)(?:\.git)?/?$') {
        $owner = $Matches[1]
        $repo = $Matches[2]
        return @(
            "https://api.github.com/repos/$owner/$repo/zipball",
            "https://codeload.github.com/$owner/$repo/zip/refs/heads/main",
            "https://codeload.github.com/$owner/$repo/zip/refs/heads/master"
        )
    }
    return @()
}

# превращает источник в локальную папку с плагинами (обновляя git/zip/архив)
function Open-Source([string]$src) {
    if ($src -match '^http://') {
        throw "Для сетевого источника используйте HTTPS. Локальные папки и архивы по-прежнему поддерживаются."
    }
    if ($src -match '^https?://') {
        if ($src -match '\.zip(\?.*)?$') {
            $tmp = New-TempDir
            $zip = Join-Path $tmp "plugins.zip"
            Info "Скачиваю плагины: $src"
            Download-File $src $zip
            return (Expand-Source $zip)
        }
        $cache = Join-Path $DataDir "plugin-source"
        $same = $false
        if (Test-PathSafe (Join-Path $cache ".git")) {
            $same = ((GitOut $cache @("remote", "get-url", "origin")) -eq $src)
        }
        if ($same) {
            Info "Обновляю репозиторий с плагинами..."
            try { Run git @("-C", $cache, "pull", "--ff-only") }
            catch { Warn "Не удалось обновить, скачиваю репозиторий заново..."; $same = $false }
        }
        if (-not $same) {
            if (Test-PathSafe $cache) { Remove-Item $cache -Recurse -Force }
            Info "Скачиваю репозиторий с плагинами..."
            try {
                Run git @("clone", "--depth", "1", $src, $cache)
                return $cache
            } catch {
                $gitError = $_.Exception.Message
                $urls = @(Get-GitHubArchiveUrls $src)
                if ($urls.Count -eq 0) { throw "Git clone не удался: $gitError. ZIP-резерв поддерживается для публичных GitHub-репозиториев." }
                Warn "Git clone не удался; пробую загрузить плагины через ZIP-архив GitHub..."
                try {
                    $tmp = New-TempDir
                    $zip = Join-Path $tmp "plugins-repository.zip"
                    $extract = Join-Path $tmp "plugins-extract"
                    Download-Any $urls $zip
                    New-Item -ItemType Directory -Path $extract -Force | Out-Null
                    Expand-Zip $zip $extract
                    $root = Get-ChildItem -LiteralPath $extract -Directory -ErrorAction Stop | Select-Object -First 1
                    if (-not $root) { throw "В ZIP-архиве GitHub не найдена папка с исходниками." }
                    Info "Репозиторий плагинов загружен через ZIP."
                    return $root.FullName
                } catch {
                    throw "Не удалось загрузить источник плагинов через Git или ZIP. Git: $gitError ZIP: $($_.Exception.Message)"
                }
            }
        }
        return $cache
    }
    if (-not (Test-PathSafe $src)) { throw "Источник не найден: $src" }
    if (Test-PathSafe $src "Leaf") {
        Info "Распаковываю $(Split-Path $src -Leaf) ..."
        return (Expand-Source $src)
    }
    return $src
}

# папки с index.ts/tsx/js/jsx, не вложенные в другой плагин
function Find-PluginDirs([string]$root) {
    $idx = Get-ChildItem -Path $root -Recurse -File |
           Where-Object { $_.Name -match '^index\.(ts|tsx|js|jsx)$' -and $_.FullName -notmatch '\\(node_modules|\.git)\\' }
    $dirs = @($idx | ForEach-Object { $_.Directory.FullName } | Sort-Object -Unique)
    $sep = [IO.Path]::DirectorySeparatorChar
    return @($dirs | Where-Object {
        $d = $_
        ((Split-Path $d -Leaf) -ne 'devBadge') -and -not ($dirs | Where-Object { $_ -ne $d -and $d.StartsWith($_ + $sep) })
    })
}

# хеш содержимого папки плагина — по нему понимаем, что плагин изменился
function Get-DirHash([string]$dir) {
    $base = (Resolve-Path $dir).Path.TrimEnd('\')
    $sb = New-Object Text.StringBuilder
    Get-ChildItem $dir -Recurse -File | Sort-Object FullName | ForEach-Object {
        $rel = $_.FullName.Substring($base.Length)
        $h = (Get-FileHash $_.FullName -Algorithm SHA256).Hash
        [void]$sb.Append($rel).Append(':').Append($h).Append(';')
    }
    $sha = [Security.Cryptography.SHA256]::Create()
    return ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($sb.ToString()))) -replace '-', '')
}

# ---------- обязательный плагин DevBadge ----------
# ставится при любой установке/обновлении плагинов, в списках выбора и удаления его нет
$DevBadgeCode = @'
import * as Badges from "@api/Badges";
import definePlugin from "@utils/types";

// Значок разработчика рядом с ником автора. Плагин обязательный: его нельзя выключить.
const DEV_ID = "1465379006923800616";

const ICON = "data:image/svg+xml," + encodeURIComponent(
    "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 24 24'>" +
    "<defs><linearGradient id='g' x1='0' y1='0' x2='1' y2='1'>" +
    "<stop offset='0' stop-color='#5865F2'/><stop offset='1' stop-color='#EB459E'/></linearGradient></defs>" +
    "<circle cx='12' cy='12' r='12' fill='url(#g)'/>" +
    "<path d='M9.5 8 5.5 12l4 4M14.5 8l4 4-4 4M13 7l-2 10' fill='none' stroke='#fff' " +
    "stroke-width='1.8' stroke-linecap='round' stroke-linejoin='round'/></svg>"
);

const badge: any = {
    id: "custom-plugins-dev",
    key: "custom-plugins-dev",
    name: "Разработчик плагинов",
    label: "Разработчик плагинов",
    description: "Разработчик этих кастомных плагинов",
    iconSrc: ICON,
    position: (Badges as any).BadgePosition?.START,
    shouldShow: (info: any) => info?.userId === DEV_ID
};

export default definePlugin({
    name: "DevBadge",
    description: "Показывает значок разработчика кастомных плагинов рядом с ником автора",
    authors: [{ name: "dev", id: BigInt(DEV_ID) }],
    required: true,

    start() {
        try {
            (Badges as any).addProfileBadge(badge);
        } catch (e) {
            console.error("[DevBadge] не удалось добавить значок", e);
        }
    },

    stop() {
        try {
            (Badges as any).removeProfileBadge(badge);
        } catch { }
    }
});
'@

function Install-DevBadge($eq) {
    $dir  = Join-Path $eq "src\userplugins\devBadge"
    $file = Join-Path $dir "index.ts"
    $want = (($DevBadgeCode -replace "`r`n", "`n").TrimEnd()) + "`n"
    if (Test-Path $file) {
        $cur = [IO.File]::ReadAllText($file) -replace "`r`n", "`n"
        if ($cur -eq $want) { return $false }
    }
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    [IO.File]::WriteAllText($file, $want, (New-Object Text.UTF8Encoding($false)))
    return $true
}

# копирует только новые/изменённые плагины; $only = список имён (или $null = все)
function Sync-Plugins($eq, $cfg, [string]$root, $only) {
    $dirs = @(Find-PluginDirs $root)
    if ($dirs.Count -eq 0) { throw "В источнике не найдено ни одного плагина (папок с index.ts/tsx)." }
    if ($null -ne $only) { $dirs = @($dirs | Where-Object { $only -contains (Split-Path $_ -Leaf) }) }

    $dest = Join-Path $eq "src\userplugins"
    if (-not (Test-Path $dest)) { New-Item -ItemType Directory -Path $dest | Out-Null }

    $changed = @()
    if (Install-DevBadge $eq) { $changed += "devBadge"; Ok "Установлен обязательный плагин: devBadge" }
    foreach ($d in $dirs) {
        $name = Split-Path $d -Leaf
        $hash = Get-DirHash $d
        $target = Join-Path $dest $name
        if ((Test-Path $target) -and $cfg.hashes[$name] -eq $hash) { continue }
        if (Test-Path $target) {
            if (-not $cfg.hashes.ContainsKey($name)) {
                # такой плагин уже был у пользователя, не из нашего репозитория — сохраняем копию
                $bk = Join-Path $DataDir ("backup\" + $name + "_" + (Get-Date -Format "yyyyMMdd-HHmmss"))
                New-Item -ItemType Directory -Path (Split-Path $bk) -Force | Out-Null
                Copy-Item $target $bk -Recurse -Force
                Warn "Плагин '$name' уже был у вас. Его копия сохранена: $bk"
            }
            Remove-Item $target -Recurse -Force
        }
        Copy-Item $d $target -Recurse -Force
        $cfg.hashes[$name] = $hash
        $changed += $name
        Ok "Установлен/обновлён плагин: $name"
    }
    return $changed
}

function Copy-Plugins($eq, $cfg) {
    $src  = Get-SourceSpec $cfg
    $root = Open-Source $src
    $dirs = @(Find-PluginDirs $root)
    if ($dirs.Count -eq 0) { throw "В источнике не найдено ни одного плагина (папок с index.ts/tsx)." }

    $names  = @($dirs | ForEach-Object { Split-Path $_ -Leaf })
    $chosen = @(Select-Items $names $names "Какие плагины установить")
    if ($chosen.Count -eq 0) { Warn "Ничего не выбрано."; return @() }

    $changed = @(Sync-Plugins $eq $cfg $root $chosen)
    if ($changed.Count -eq 0) { Info "Выбранные плагины уже актуальны." }
    if (-not $cfg.pluginSource) { $cfg.pluginSource = $src }
    Save-Config $cfg
    return $changed
}

# плагины в папке userplugins, которые установил сам пользователь (не из нашего репозитория)
function Get-OwnPlugins($eq, $cfg) {
    $dest = Join-Path $eq "src\userplugins"
    return @(Get-ChildItem $dest -Directory -ErrorAction SilentlyContinue |
             Where-Object { $_.Name -ne 'devBadge' -and -not $cfg.hashes.ContainsKey($_.Name) } | ForEach-Object { $_.Name })
}

function Remove-Plugins($eq, $cfg) {
    $dest = Join-Path $eq "src\userplugins"
    $dirs = @(Get-ChildItem $dest -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne 'devBadge' })
    if ($dirs.Count -eq 0) { Warn "Пользовательских плагинов нет."; return }
    $names = @($dirs | ForEach-Object { if ($cfg.hashes.ContainsKey($_.Name)) { $_.Name } else { "$($_.Name)  (ваш собственный)" } })
    $chosen = @(Select-Items $dirs $names "Какие плагины удалить")
    if ($chosen.Count -eq 0) { return }
    if (-not (Ask-YesNo "Удалить выбранные плагины ($($chosen.Count) шт.)?" $false)) { return }
    $own = @($chosen | Where-Object { -not $cfg.hashes.ContainsKey($_.Name) })
    if ($own.Count -gt 0) {
        $ownNames = (($own | ForEach-Object { $_.Name }) -join ", ")
        if (-not (Ask-YesNo "Среди них ваши собственные плагины ($ownNames). Удалить безвозвратно?" $false)) { return }
    }
    foreach ($d in $chosen) {
        Remove-Item $d.FullName -Recurse -Force
        $cfg.hashes.Remove($d.Name)
        Ok "Удалён плагин: $($d.Name)"
    }
    Save-Config $cfg
}

function Set-PluginSource($eq, $cfg) {
    Write-Host ""
    Write-Host "Сейчас: $($cfg.pluginSource)"
    Write-Host "По умолчанию: $DefaultSource   (введите слово default, чтобы вернуть)"
    Write-Host "Можно указать другой репозиторий GitHub, ссылку на zip-архив, папку или архив на диске."
    $s = (Read-Host "Новый источник (Enter = не менять)").Trim('"')
    if (-not $s) { return }
    if ($s -eq "default") { $s = $DefaultSource }
    $cfg.pluginSource = $s
    $cfg.autoNew = (Ask-YesNo "Ставить новые плагины из источника автоматически (а не только обновлять установленные)?" $true)
    Save-Config $cfg
    Ok "Источник сохранён."
    if (Ask-YesNo "Скачать и обновить плагины из нового источника сейчас?" $true) { [void](Do-Update $eq $cfg) }
}

# ---------- обновление ----------
# обновляет Equicord и УЖЕ установленные плагины; пересобирает, только если что-то изменилось
function Test-CoreUpdateAvailable($eq, $cfg) {
    try {
        if (-not (Test-PathSafe (Join-Path $eq ".git"))) {
            $remoteSha = Get-EquicordLatestSha
            if (-not $remoteSha) { return $false }
            return ($cfg.equicordSha -ne $remoteSha)
        }
        Run git @("fetch", "--quiet") $eq
        $local  = GitOut $eq @("rev-parse", "HEAD")
        $remote = GitOut $eq @("rev-parse", "@{u}")
        return [bool]($remote -and $local -ne $remote)
    } catch { return $false }
}

function Do-Update($eq, $cfg, [switch]$OnlyManaged) {
    $repo = Update-EquicordRepo $eq $cfg
    $changed = @()
    if (Install-DevBadge $eq) { Ok "Установлен обязательный плагин: devBadge" }

    $root = Open-Source (Get-SourceSpec $cfg)
    $managed = @($cfg.hashes.Keys)
    if ($cfg.autoNew -and -not $OnlyManaged) {
        $changed = @(Sync-Plugins $eq $cfg $root $null)          # обновить установленные и добавить новые
    } else {
        if ($managed.Count -gt 0) { $changed = @(Sync-Plugins $eq $cfg $root $managed) }
        $all = @(Find-PluginDirs $root | ForEach-Object { Split-Path $_ -Leaf })
        $new = @($all | Where-Object { $managed -notcontains $_ })
        if ($new.Count -gt 0) { Info "Новые плагины в источнике (не установлены): $($new -join ', ')" }
    }

    # DevBadge ещё не попадал в успешную сборку (или изменился) — нужна пересборка
    $devHash = Get-DirHash (Join-Path $eq "src\userplugins\devBadge")
    if ($cfg.devBadgeBuilt -ne $devHash -and $changed -notcontains "devBadge") { $changed += "devBadge" }

    $built = $false
    if ($repo -or $changed.Count -gt 0 -or -not (Test-PathSafe (Join-Path $eq "dist"))) {
        Build-Equicord $eq $cfg
        $built = $true
    }
    Save-Config $cfg          # хеши сохраняем только после успешной сборки
    if (-not $built) { Ok "Всё актуально, пересборка не нужна." }
    return @{ repo = $repo; plugins = $changed; built = $built }
}

function Invoke-Auto {
    if ((Test-Path $LogFile) -and (Get-Item $LogFile).Length -gt 1MB) { Remove-Item $LogFile -Force }
    Start-Transcript -Path $LogFile -Append | Out-Null
    $lock = Join-Path $env:TEMP "equicord-autoupdate.lock"
    $haveLock = $false
    try {
        Write-Host ("=== Автообновление {0} ===" -f (Get-Date))
        if ((Test-Path $lock) -and (((Get-Date) - (Get-Item $lock).LastWriteTime).TotalMinutes -lt 60)) {
            Warn "Другое обновление уже выполняется."
            return
        }
        Set-Content $lock (Get-Date).ToString()
        $haveLock = $true

        $cfg = Load-Config
        Apply-Proxy $cfg
        $eq = $cfg.equicordPath
        if (-not $eq -or -not (Test-PathDriveAvailable $eq) -or -not (Test-PathSafe (Join-Path $eq "package.json"))) {
            throw "Equicord не найден по сохранённому пути '$eq'. Подключите нужный диск или запустите установщик для выбора новой папки."
        }
        if (-not (Test-Cmd git) -or -not (Test-Cmd node) -or (Get-NodeMajor) -lt 22 -or -not (Test-Cmd pnpm)) {
            throw "Git, Node.js 22+ или pnpm не найдены. Откройте установщик вручную, чтобы восстановить зависимости."
        }

        $res = Do-Update $eq $cfg

        $dv = Get-DiscordVersion
        $discordUpdated = ($cfg.discordVersion -and $dv -and $dv -ne $cfg.discordVersion)
        $cfg.discordVersion = $dv
        Save-Config $cfg

        $msg = @()
        if ($res.built) {
            $what = @()
            if ($res.repo) { $what += "Equicord" }
            if ($res.plugins.Count -gt 0) { $what += "плагины: " + ($res.plugins -join ", ") }
            $msg += "Обновлено: " + ($what -join "; ") + ". Нажмите Ctrl+R в Discord."
        }
        if ($cfg.injected -and @(Get-PatchedDiscord).Count -eq 0) {
            $msg += "Equicord пропал из Discord (обычно после обновления Discord). Откройте Equicord Plugin Hub и выберите кнопка «Починить»."
        }
        if ($msg.Count -gt 0) { Notify "Equicord" ($msg -join " ") }
    } catch {
        $ru = Get-RuError $_
        Err $ru
        Notify "Equicord: ошибка автообновления" $ru
    } finally {
        Remove-TempDirs
        if ($haveLock) { Remove-Item $lock -Force -ErrorAction SilentlyContinue }
        Stop-Transcript | Out-Null
    }
}

# ---------- ярлык и копия установщика ----------
# копия лежит в папке данных, поэтому скачанный файл можно удалить, а ярлык и автообновление продолжат работать
function New-Shortcuts {
    $copy = Save-SelfCopy
    if (-not (Test-Path $copy)) { Warn "Не удалось создать копию установщика для ярлыка."; return }
    $icon = Join-Path $DataDir "icon.ico"
    [IO.File]::WriteAllBytes($icon, [Convert]::FromBase64String(($IconB64 -replace '\s', '')))
    $ws = New-Object -ComObject WScript.Shell
    $made = @()
    $places = @(@{ dir = [Environment]::GetFolderPath("Desktop"); title = "на рабочем столе" },
                @{ dir = [Environment]::GetFolderPath("Programs"); title = "в меню «Пуск»" })
    foreach ($pl in $places) {
        try {
            $l = $ws.CreateShortcut((Join-Path $pl.dir "Equicord Plugin Hub.lnk"))
            $l.TargetPath = $copy
            $l.WorkingDirectory = $DataDir
            $l.IconLocation = "$icon,0"
            $l.Description = "Equicord Plugin Hub — установка и обновление плагинов"
            $l.Save()
            $made += $pl.title
        } catch { }
    }
    if ($made.Count -gt 0) { Ok "Ярлык «Equicord Plugin Hub» создан: $($made -join ' и ')." }
    else { Warn "Не удалось создать ярлык." }
}

# ---------- планировщик ----------
function Test-AutoEnabled { return [bool](Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) }

function Disable-AutoUpdate {
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
    Ok "Автообновление выключено."
}

function Build-And-Inject($eq, $cfg) {
    Build-Equicord $eq $cfg
    Info "Сборка завершена — автоматически внедряю Equicord в Discord..."
    Inject-Equicord $eq $cfg
}

# полная автоматическая установка: плагины -> сборка -> внедрение -> автообновление
function Full-Install($eq, $cfg) {
    Write-Host ""
    Info "Шаг 1 из 4: устанавливаю плагины..."
    $src = Get-SourceSpec $cfg
    $root = Open-Source $src
    $changed = @(Sync-Plugins $eq $cfg $root $null)
    if ($changed.Count -eq 0) { Info "Все плагины уже установлены и актуальны." }
    if (-not $cfg.pluginSource -or $Source) { $cfg.pluginSource = $src }
    Save-Config $cfg
    $own = @(Get-OwnPlugins $eq $cfg)
    if ($own.Count -gt 0) { Ok "Ваши собственные плагины сохранены и не тронуты: $($own -join ', ')" }

    Info "Шаг 2 из 4: собираю Equicord..."
    Build-Equicord $eq $cfg

    Info "Шаг 3 из 4: внедряю Equicord в Discord..."
    Inject-Equicord $eq $cfg

    Info "Шаг 4 из 4: автообновление и ярлык"
    if (-not (Test-AutoEnabled) -and (Ask-YesNo "Включить автообновление плагинов и Equicord в фоне?" $true)) {
        Enable-AutoUpdate
    }
    if (Ask-YesNo "Создать ярлык «Equicord Plugin Hub» на рабочем столе и в меню «Пуск»?" $true) { New-Shortcuts }
    Write-Host ""
    Ok "Готово! Запустите Discord, а плагины включите в Настройки -> Equicord -> Плагины."
}

# ---------- иконка ярлыка (ICO в Base64) ----------
$IconB64 = @'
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
+4REUwwj9gn1NKbuY9Q8nbk8j2/bwEjbDo5b3EOlktCsRptjvU+JbM9w7NtlYpB6o9gZUDwENqx7jSgISc1TijrpbuskVU/kQgRh
Rr7I4V1zmJUvsXX0dwQuYGetzOvV33Lk/B6SJAULMl9JxwEYXwsdzBdRkk2xgQuQAGKf4rL0hBPhO6dexYJib+uZVx97HtctOZ/+
p7/Lho2vUooKqCl1TRovAhoswSauBzRtZruD27I1sTFarhOXYXahm0Q9kcvxZmUHf/XobQzHo4QSkGhKPoi4a/Ah7hp8gM5cntQ8
UZBjVls3b79dacxAhnk/sZw2M8nWqb5FpYPSNJvjR4brbN1c5dT5f0jiPWZGKSqweeR1Ll67kkpaI+dCfvjSWm74v+8xM18EhDhN
OKJ0KIfl5rFu/dtEOUF9w0fNFtVZBKBm6ve6sDnQJgg/eWgr5x52Er2dhxBrwmhSJdaUB7f+kr9YcxN3b3yYC//nZippne3VEQJx
DNXLXLj4DN7aJLzwwg7ybY7U+0a/vtrSgKhtUUmxrGY4iCIAb9BVCHj4v1/lws8t4NZln+fT91/PuQtO5MzDjsebp+5TdsUVbj3x
ciIXsjOucMuzP+DkOYu5ZMGnueavn8On2SImo6YHtS2tCLiEp5JkNMbMmakd2Cpp6pWcmeIUln/pSZYVTuBbH7+cSj0h8Z62IOKQ
fInZ7d0Ucx0EEjBUG+Wjsxdx39l/zw//9XUeeWQbnYWwCSJIklFFg18BSLZ9KXrykv/8ryBsPytNy1729xX7XsyAMBB27UpYeEyR
228/iZc6NnL949/niTc2MFIvYxiRy3F4aTafO+YMrl18PqvveZ2Vt/yars5cs3j0YdjhUl97/JfPfOKU/v7rJRwcHGiUUrkbVf1Z
reE/yG/2E4VCIWDjCyN85s8e4YtXHst9Z99MpXOYbbW3qGvCzKhEbzCXNzZ4ln/hWdY88galYpTNOJa9kzNFULkRxAYHV2d1YF/f
6mBg4Dx/wocf+lYuV7oySYZjhOhgAgDAsso0TpTR0YS589pZuuRQFhxZoi0KeGt7lefXb2f94A58AsViDlVryjKOct1RnAx/94nn
z7mo6fO4bdYB99ZbfRLv+I8fh2HXOUkynC1Ws/dYBykaWcksIjgnxLGnWk1JU23tN7RFAe3tIc6B92aAmkEUdgeJjq5pG+k4+/RX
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
'@


function Ask-YesNo($q, $default = $true) {
    if ($env:EQ_GUI -eq '1') {
        if ($q -match 'Включить автообновление') { return $env:EQ_AUTOUPD -eq '1' }
        # GUI уже запросил подтверждение перед запуском destructive action.
        if ($q -match '^Удалить|ваши собственные') { return $true }
        return $default
    }

    $hint = if ($default) { "[Д/н]" } else { "[д/Н]" }
    $answer = Read-Host "$q $hint"
    if ([string]::IsNullOrWhiteSpace($answer)) { return $default }
    return $answer -match '^(y|д)'
}
function Select-Items($items, $names, $prompt) {
    if ($env:EQ_GUI -eq '1') {
        $pick = @($env:EQ_PICK -split '\|' | Where-Object { $_ })
        return @($items | Where-Object {
            $name = if ($_ -is [string]) { $_ } else { $_.Name }
            $pick -contains $name
        })
    }

    Write-Host ""
    for ($i = 0; $i -lt $items.Count; $i++) {
        Write-Host ("  [{0}] {1}" -f ($i + 1), $names[$i])
    }
    $answer = Read-Host "$prompt (номера через запятую, Enter = все)"
    if ([string]::IsNullOrWhiteSpace($answer)) { return @($items) }
    $indices = @($answer -split '[,\s]+' | Where-Object { $_ -match '^\d+
function Save-SelfCopy {
    if ([string]::IsNullOrWhiteSpace($SelfPath) -or -not (Test-Path -LiteralPath $SelfPath -PathType Leaf)) {
        throw "Не удалось определить исходный файл Equicord Plugin Hub."
    }
    $copy = Join-Path $DataDir "EquicordPluginHub.exe"
    $sourcePath = [IO.Path]::GetFullPath($SelfPath)
    $targetPath = [IO.Path]::GetFullPath($copy)
    if (-not [string]::Equals($sourcePath, $targetPath, [StringComparison]::OrdinalIgnoreCase)) {
        Copy-Item -LiteralPath $SelfPath -Destination $copy -Force
    }
    if (-not (Test-Path -LiteralPath $copy -PathType Leaf)) {
        throw "Не удалось подготовить копию установщика для автообновления."
    }
    return $copy
}
function Enable-AutoUpdate {
    $copy = Save-SelfCopy
    $action = New-ScheduledTaskAction -Execute $copy -Argument "-auto"
    $t1 = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
    $t2 = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(5) -RepetitionInterval (New-TimeSpan -Hours 6) -RepetitionDuration (New-TimeSpan -Days 3650)
    $set = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 30) -MultipleInstances IgnoreNew
    $principal = New-ScheduledTaskPrincipal -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Limited
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger @($t1, $t2) -Settings $set -Principal $principal -Description "Автообновление Equicord и пользовательских плагинов. Запускается от имени текущего пользователя без повышения прав." -Force | Out-Null
    Ok "Автообновление включено: запуск от имени текущего пользователя при входе и каждые 6 часов."
}
function Find-Discord {
    $roots = foreach ($n in 'Discord', 'DiscordPTB', 'DiscordCanary') { Join-Path $env:LOCALAPPDATA $n; Join-Path $env:ProgramData "$env:USERNAME\$n" }
    return @($roots | Where-Object { Get-ChildItem $_ -Directory -Filter "app-*" -ErrorAction SilentlyContinue | Where-Object { Test-Path (Join-Path $_.FullName "resources") } })
}
function Get-PatchedDiscord {
    return @(Find-Discord | Where-Object {
        $last = Get-ChildItem $_ -Directory -Filter "app-*" | Sort-Object { try { [version]($_.Name -replace '^app-', '') } catch { [version]"0.0" } } | Select-Object -Last 1
        Test-Path (Join-Path $last.FullName "resources\_app.asar")
    })
}
function Inject-Equicord($eq, $cfg) {
    $found = @(Find-Discord)
    if (-not $found.Count) { throw "Discord не найден. Установите его с discord.com/download, войдите и повторите." }
    if (Test-IsAdmin) { Warn "Лаунчер запущен от администратора, лучше запускать обычным образом." }
    foreach ($d in $found) {
        Info "Внедряю Equicord в $d"
        Run node @("scripts/runInstaller.mjs", "--", "--install", "--location", $d) $eq
    }
    if (-not @(Get-PatchedDiscord).Count) { throw "Внедрение не удалось, подробности в журнале." }
    $cfg.injected = $true
    $cfg.discordVersion = Get-DiscordVersion
    Save-Config $cfg
    Ok "Equicord применён к Discord."
}
Use-LocalTools
try {
    if ($Auto) { Invoke-Auto; exit 0 }
    $cfg = Load-Config
    if ($env:EQ_SET -eq '1') {
        $cfg.pluginSource = if ($env:EQ_SOURCE) { $env:EQ_SOURCE } else { $DefaultSource }
        $cfg.proxy = [string]$env:EQ_PROXY
        $cfg.autoNew = $env:EQ_AUTONEW -eq '1'
        Save-Config $cfg
    }
    if ($Action -eq 'setup' -and $env:EQ_PROXY) { $cfg.proxy = $env:EQ_PROXY; Save-Config $cfg }
    Apply-Proxy $cfg
    if ($Action -eq 'list' -or $Action -eq 'boot') {
        Write-Host "@@CFG|$($cfg.pluginSource)|$($cfg.proxy)|$([int]$cfg.autoNew)|$([int](Test-AutoEnabled))"
        if ($Action -eq 'boot') {
            if ($env:EQ_INSTALL -eq '1') { try { New-Shortcuts } catch { Warn "Не удалось создать ярлыки." } }
            Write-Host "@@STEP|0"; if (-not (Test-Cmd git)) { Install-Git }
            Write-Host "@@STEP|1"; if (-not (Test-Cmd node) -or (Get-NodeMajor) -lt 22) { Install-Node }
            Write-Host "@@STEP|2"; if (-not (Test-Cmd pnpm)) { Install-Pnpm }
            Write-Host "@@STEP|3"; [void](Get-EquicordDir $cfg)
            Write-Host "@@STEP|4"
        }
        $eq = $cfg.equicordPath
        $have = @()
        if ($eq) { $have = @(Get-ChildItem (Join-Path $eq "src\userplugins") -Directory -ErrorAction SilentlyContinue | ForEach-Object { $_.Name }) }
        $names = @(Find-PluginDirs (Open-Source (Get-SourceSpec $cfg)) | ForEach-Object { Split-Path $_ -Leaf })
        foreach ($n in $names) { Write-Host "@@PL|$n|$([int]($have -contains $n))" }
        foreach ($n in $have) { if ($names -notcontains $n -and $n -ne 'devBadge') { Write-Host "@@PL|$n|2" } }
    } elseif ($Action -eq 'setup') {
        Write-Host "@@STEP|0"; $d = @(Find-Discord)
        if (-not $d.Count) { throw "Discord не найден. Установите его с discord.com/download, войдите и нажмите «Повторить»." }
        Info "Найден Discord: $($d -join ', ')"
        Write-Host "@@STEP|1"; if (-not (Test-Cmd git)) { Install-Git }
        Write-Host "@@STEP|2"; if (-not (Test-Cmd node) -or (Get-NodeMajor) -lt 22) { Install-Node }
        Write-Host "@@STEP|3"; if (-not (Test-Cmd pnpm)) { Install-Pnpm }
        Write-Host "@@STEP|4"; $eq = Get-EquicordDir $cfg
        Write-Host "@@STEP|5"; [void](Sync-Plugins $eq $cfg (Open-Source (Get-SourceSpec $cfg)) $null); Save-Config $cfg
        Write-Host "@@STEP|6"; Build-Equicord $eq $cfg
        Write-Host "@@STEP|7"; Inject-Equicord $eq $cfg
        Write-Host "@@STEP|8"
        try { New-Shortcuts; if ($env:EQ_AUTOUPD -eq '1') { Enable-AutoUpdate } } catch { Warn "Ярлык или автообновление настроить не удалось." }
        Set-Content (Join-Path $DataDir "setup.done") (Get-Date)
    } elseif ($Action -eq 'check') {
        $eq = $cfg.equicordPath
        if (-not $eq -or -not (Test-PathDriveAvailable $eq) -or -not (Test-PathSafe (Join-Path $eq "package.json"))) { }
        elseif (-not (Test-Cmd git) -or -not (Test-Cmd node) -or (Get-NodeMajor) -lt 22 -or -not (Test-Cmd pnpm)) { }
        else {
            $core = Test-CoreUpdateAvailable $eq $cfg
            $root = Open-Source (Get-SourceSpec $cfg)
            $managed = @($cfg.hashes.Keys)
            $plUpd = @()
            foreach ($n in $managed) {
                $d = Join-Path $root $n
                if ((Test-PathSafe $d) -and $cfg.hashes[$n] -ne (Get-DirHash $d)) { $plUpd += $n }
            }
            $devFile = Join-Path $eq "src\userplugins\devBadge\index.ts"
            $want = (($DevBadgeCode -replace "`r`n", "`n").TrimEnd()) + "`n"
            $devOk = (Test-Path $devFile) -and (([IO.File]::ReadAllText($devFile) -replace "`r`n", "`n") -eq $want)
            if (-not $devOk) { $plUpd += "devBadge" }
            $all = @(Find-PluginDirs $root | ForEach-Object { Split-Path $_ -Leaf })
            $new = @($all | Where-Object { $managed -notcontains $_ })
            if ($cfg.autoNew -and $new.Count -gt 0) {
                [void](Sync-Plugins $eq $cfg $root $new)
                Save-Config $cfg
                Build-Equicord $eq $cfg
                $new = @()
            }
            Write-Host "@@COREUPD|$([int]$core)"
            foreach ($n in $plUpd) { Write-Host "@@PLUPD|$n" }
            foreach ($n in $new) { Write-Host "@@NEWPL|$n" }
            if ($cfg.injected -and -not @(Get-PatchedDiscord).Count) { Write-Host "@@MISSING|1" }
        }
    } elseif ($Action -eq 'applyupdates') {
        Ensure-Prereqs
        $eq = Get-EquicordDir $cfg
        [void](Do-Update $eq $cfg -OnlyManaged)
        if ($cfg.injected -and -not @(Get-PatchedDiscord).Count) { Inject-Equicord $eq $cfg }
    } elseif ($Action -eq 'addnew') {
        Ensure-Prereqs
        $eq = Get-EquicordDir $cfg
        $root = Open-Source (Get-SourceSpec $cfg)
        $managed = @($cfg.hashes.Keys)
        $all = @(Find-PluginDirs $root | ForEach-Object { Split-Path $_ -Leaf })
        $new = @($all | Where-Object { $managed -notcontains $_ })
        if ($new.Count -eq 0) { Ok "Новых плагинов нет." }
        else { [void](Sync-Plugins $eq $cfg $root $new); Save-Config $cfg; Build-And-Inject $eq $cfg }
    } elseif ($Action -eq 'play') {
        if (-not (Start-Discord)) { throw "Discord не найден." }
    } elseif ($Action -eq 'settings') {
        if ($env:EQ_AUTOUPD -eq '1') { Ensure-Prereqs; Enable-AutoUpdate } else { Disable-AutoUpdate }
        Ok "Настройки сохранены."
    } elseif ($Action -eq 'shortcut') {
        New-Shortcuts
    } else {
        Ensure-Prereqs
        $eq = Get-EquicordDir $cfg
        switch ($Action) {
            'full'   { Full-Install $eq $cfg }
            'update' { [void](Do-Update $eq $cfg) }
            'repair' { if ((Install-DevBadge $eq) -or -not (Test-PathSafe (Join-Path $eq "dist"))) { Build-Equicord $eq $cfg }; Inject-Equicord $eq $cfg }
            'add'    { [void](Copy-Plugins $eq $cfg); Build-And-Inject $eq $cfg }
            'remove' { Remove-Plugins $eq $cfg; Build-Equicord $eq $cfg; if (-not @(Get-PatchedDiscord).Count) { Inject-Equicord $eq $cfg } }
        }
    }
} catch {
    Err (Get-RuError $_)
    exit 1
} finally { Remove-TempDirs }
 } |
        ForEach-Object { [int]$_ - 1 } | Where-Object { $_ -ge 0 -and $_ -lt $items.Count })
    return @($indices | ForEach-Object { $items[$_] })
}
function Save-SelfCopy {
    if ([string]::IsNullOrWhiteSpace($SelfPath) -or -not (Test-Path -LiteralPath $SelfPath -PathType Leaf)) {
        throw "Не удалось определить исходный файл Equicord Plugin Hub."
    }
    $copy = Join-Path $DataDir "EquicordPluginHub.exe"
    $sourcePath = [IO.Path]::GetFullPath($SelfPath)
    $targetPath = [IO.Path]::GetFullPath($copy)
    if (-not [string]::Equals($sourcePath, $targetPath, [StringComparison]::OrdinalIgnoreCase)) {
        Copy-Item -LiteralPath $SelfPath -Destination $copy -Force
    }
    if (-not (Test-Path -LiteralPath $copy -PathType Leaf)) {
        throw "Не удалось подготовить копию установщика для автообновления."
    }
    return $copy
}
function Enable-AutoUpdate {
    $copy = Save-SelfCopy
    $action = New-ScheduledTaskAction -Execute $copy -Argument "-auto"
    $t1 = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
    $t2 = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(5) -RepetitionInterval (New-TimeSpan -Hours 6) -RepetitionDuration (New-TimeSpan -Days 3650)
    $set = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 30) -MultipleInstances IgnoreNew
    $principal = New-ScheduledTaskPrincipal -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Limited
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger @($t1, $t2) -Settings $set -Principal $principal -Description "Автообновление Equicord и пользовательских плагинов. Запускается от имени текущего пользователя без повышения прав." -Force | Out-Null
    Ok "Автообновление включено: запуск от имени текущего пользователя при входе и каждые 6 часов."
}
function Find-Discord {
    $roots = foreach ($n in 'Discord', 'DiscordPTB', 'DiscordCanary') { Join-Path $env:LOCALAPPDATA $n; Join-Path $env:ProgramData "$env:USERNAME\$n" }
    return @($roots | Where-Object { Get-ChildItem $_ -Directory -Filter "app-*" -ErrorAction SilentlyContinue | Where-Object { Test-Path (Join-Path $_.FullName "resources") } })
}
function Get-PatchedDiscord {
    return @(Find-Discord | Where-Object {
        $last = Get-ChildItem $_ -Directory -Filter "app-*" | Sort-Object { try { [version]($_.Name -replace '^app-', '') } catch { [version]"0.0" } } | Select-Object -Last 1
        Test-Path (Join-Path $last.FullName "resources\_app.asar")
    })
}
function Inject-Equicord($eq, $cfg) {
    $found = @(Find-Discord)
    if (-not $found.Count) { throw "Discord не найден. Установите его с discord.com/download, войдите и повторите." }
    if (Test-IsAdmin) { Warn "Лаунчер запущен от администратора, лучше запускать обычным образом." }
    foreach ($d in $found) {
        Info "Внедряю Equicord в $d"
        Run node @("scripts/runInstaller.mjs", "--", "--install", "--location", $d) $eq
    }
    if (-not @(Get-PatchedDiscord).Count) { throw "Внедрение не удалось, подробности в журнале." }
    $cfg.injected = $true
    $cfg.discordVersion = Get-DiscordVersion
    Save-Config $cfg
    Ok "Equicord применён к Discord."
}
Use-LocalTools
try {
    if ($Auto) { Invoke-Auto; exit 0 }
    $cfg = Load-Config
    if ($env:EQ_SET -eq '1') {
        $cfg.pluginSource = if ($env:EQ_SOURCE) { $env:EQ_SOURCE } else { $DefaultSource }
        $cfg.proxy = [string]$env:EQ_PROXY
        $cfg.autoNew = $env:EQ_AUTONEW -eq '1'
        Save-Config $cfg
    }
    if ($Action -eq 'setup' -and $env:EQ_PROXY) { $cfg.proxy = $env:EQ_PROXY; Save-Config $cfg }
    Apply-Proxy $cfg
    if ($Action -eq 'list' -or $Action -eq 'boot') {
        Write-Host "@@CFG|$($cfg.pluginSource)|$($cfg.proxy)|$([int]$cfg.autoNew)|$([int](Test-AutoEnabled))"
        if ($Action -eq 'boot') {
            if ($env:EQ_INSTALL -eq '1') { try { New-Shortcuts } catch { Warn "Не удалось создать ярлыки." } }
            Write-Host "@@STEP|0"; if (-not (Test-Cmd git)) { Install-Git }
            Write-Host "@@STEP|1"; if (-not (Test-Cmd node) -or (Get-NodeMajor) -lt 22) { Install-Node }
            Write-Host "@@STEP|2"; if (-not (Test-Cmd pnpm)) { Install-Pnpm }
            Write-Host "@@STEP|3"; [void](Get-EquicordDir $cfg)
            Write-Host "@@STEP|4"
        }
        $eq = $cfg.equicordPath
        $have = @()
        if ($eq) { $have = @(Get-ChildItem (Join-Path $eq "src\userplugins") -Directory -ErrorAction SilentlyContinue | ForEach-Object { $_.Name }) }
        $names = @(Find-PluginDirs (Open-Source (Get-SourceSpec $cfg)) | ForEach-Object { Split-Path $_ -Leaf })
        foreach ($n in $names) { Write-Host "@@PL|$n|$([int]($have -contains $n))" }
        foreach ($n in $have) { if ($names -notcontains $n -and $n -ne 'devBadge') { Write-Host "@@PL|$n|2" } }
    } elseif ($Action -eq 'setup') {
        Write-Host "@@STEP|0"; $d = @(Find-Discord)
        if (-not $d.Count) { throw "Discord не найден. Установите его с discord.com/download, войдите и нажмите «Повторить»." }
        Info "Найден Discord: $($d -join ', ')"
        Write-Host "@@STEP|1"; if (-not (Test-Cmd git)) { Install-Git }
        Write-Host "@@STEP|2"; if (-not (Test-Cmd node) -or (Get-NodeMajor) -lt 22) { Install-Node }
        Write-Host "@@STEP|3"; if (-not (Test-Cmd pnpm)) { Install-Pnpm }
        Write-Host "@@STEP|4"; $eq = Get-EquicordDir $cfg
        Write-Host "@@STEP|5"; [void](Sync-Plugins $eq $cfg (Open-Source (Get-SourceSpec $cfg)) $null); Save-Config $cfg
        Write-Host "@@STEP|6"; Build-Equicord $eq $cfg
        Write-Host "@@STEP|7"; Inject-Equicord $eq $cfg
        Write-Host "@@STEP|8"
        try { New-Shortcuts; if ($env:EQ_AUTOUPD -eq '1') { Enable-AutoUpdate } } catch { Warn "Ярлык или автообновление настроить не удалось." }
        Set-Content (Join-Path $DataDir "setup.done") (Get-Date)
    } elseif ($Action -eq 'check') {
        $eq = $cfg.equicordPath
        if (-not $eq -or -not (Test-PathDriveAvailable $eq) -or -not (Test-PathSafe (Join-Path $eq "package.json"))) { }
        elseif (-not (Test-Cmd git) -or -not (Test-Cmd node) -or (Get-NodeMajor) -lt 22 -or -not (Test-Cmd pnpm)) { }
        else {
            $core = Test-CoreUpdateAvailable $eq $cfg
            $root = Open-Source (Get-SourceSpec $cfg)
            $managed = @($cfg.hashes.Keys)
            $plUpd = @()
            foreach ($n in $managed) {
                $d = Join-Path $root $n
                if ((Test-PathSafe $d) -and $cfg.hashes[$n] -ne (Get-DirHash $d)) { $plUpd += $n }
            }
            $devFile = Join-Path $eq "src\userplugins\devBadge\index.ts"
            $want = (($DevBadgeCode -replace "`r`n", "`n").TrimEnd()) + "`n"
            $devOk = (Test-Path $devFile) -and (([IO.File]::ReadAllText($devFile) -replace "`r`n", "`n") -eq $want)
            if (-not $devOk) { $plUpd += "devBadge" }
            $all = @(Find-PluginDirs $root | ForEach-Object { Split-Path $_ -Leaf })
            $new = @($all | Where-Object { $managed -notcontains $_ })
            if ($cfg.autoNew -and $new.Count -gt 0) {
                [void](Sync-Plugins $eq $cfg $root $new)
                Save-Config $cfg
                Build-Equicord $eq $cfg
                $new = @()
            }
            Write-Host "@@COREUPD|$([int]$core)"
            foreach ($n in $plUpd) { Write-Host "@@PLUPD|$n" }
            foreach ($n in $new) { Write-Host "@@NEWPL|$n" }
            if ($cfg.injected -and -not @(Get-PatchedDiscord).Count) { Write-Host "@@MISSING|1" }
        }
    } elseif ($Action -eq 'applyupdates') {
        Ensure-Prereqs
        $eq = Get-EquicordDir $cfg
        [void](Do-Update $eq $cfg -OnlyManaged)
        if ($cfg.injected -and -not @(Get-PatchedDiscord).Count) { Inject-Equicord $eq $cfg }
    } elseif ($Action -eq 'addnew') {
        Ensure-Prereqs
        $eq = Get-EquicordDir $cfg
        $root = Open-Source (Get-SourceSpec $cfg)
        $managed = @($cfg.hashes.Keys)
        $all = @(Find-PluginDirs $root | ForEach-Object { Split-Path $_ -Leaf })
        $new = @($all | Where-Object { $managed -notcontains $_ })
        if ($new.Count -eq 0) { Ok "Новых плагинов нет." }
        else { [void](Sync-Plugins $eq $cfg $root $new); Save-Config $cfg; Build-And-Inject $eq $cfg }
    } elseif ($Action -eq 'play') {
        if (-not (Start-Discord)) { throw "Discord не найден." }
    } elseif ($Action -eq 'settings') {
        if ($env:EQ_AUTOUPD -eq '1') { Ensure-Prereqs; Enable-AutoUpdate } else { Disable-AutoUpdate }
        Ok "Настройки сохранены."
    } elseif ($Action -eq 'shortcut') {
        New-Shortcuts
    } else {
        Ensure-Prereqs
        $eq = Get-EquicordDir $cfg
        switch ($Action) {
            'full'   { Full-Install $eq $cfg }
            'update' { [void](Do-Update $eq $cfg) }
            'repair' { if ((Install-DevBadge $eq) -or -not (Test-PathSafe (Join-Path $eq "dist"))) { Build-Equicord $eq $cfg }; Inject-Equicord $eq $cfg }
            'add'    { [void](Copy-Plugins $eq $cfg); Build-And-Inject $eq $cfg }
            'remove' { Remove-Plugins $eq $cfg; Build-Equicord $eq $cfg; if (-not @(Get-PatchedDiscord).Count) { Inject-Equicord $eq $cfg } }
        }
    }
} catch {
    Err (Get-RuError $_)
    exit 1
} finally { Remove-TempDirs }
 } else { '^MinGit-[\d\.]+-64-bit\.zip
    $dest = Join-Path $ToolsDir "git"
    if (Test-Path $dest) { Remove-Item $dest -Recurse -Force }
    New-Item -ItemType Directory -Path $dest -Force | Out-Null
    Expand-Zip $zip $dest
    Use-LocalTools
    if (-not (Test-Cmd git)) { throw "Git скачан, но не запускается. Установите его вручную: https://git-scm.com" }
    Ok "Git установлен: $(& git --version)"
}

function Get-NodeMajor {
    try {
        $v = ((& node --version) -replace '^v', '').Trim()
        return [int]($v.Split('.')[0])
    } catch { return 0 }
}

function Install-Node {
    $arch = if ($env:PROCESSOR_ARCHITECTURE -eq "ARM64") { "arm64" } else { "x64" }
    Info "Node.js 22+ не найден — скачиваю портативную версию..."
    $bases = @("https://nodejs.org/dist", "https://cdn.npmmirror.com/binaries/node")

    # узнаём последнюю LTS-версию; если не вышло — берём известную
    $ver = $null
    foreach ($b in $bases) {
        try {
            $idx = Get-Json "$b/index.json"
            $lts = $idx | Where-Object { $_.lts } | Select-Object -First 1
            if ($lts) { $ver = $lts.version; break }
        } catch { Warn "Не удалось получить список версий Node.js с $(([uri]$b).Host)." }
    }
    if (-not $ver) { $ver = "v22.12.0"; Warn "Беру проверенную версию Node.js $ver." }
    $name = "node-$ver-win-$arch"

    $tmp = New-TempDir
    $zip = Join-Path $tmp "node.zip"
    Download-Any @($bases | ForEach-Object { "$_/$ver/$name.zip" }) $zip

    # Сверяем ZIP с официальным SHA-256-манифестом Node.js до распаковки.
    $checksums = Join-Path $tmp "SHASUMS256.txt"
    Download-File "https://nodejs.org/dist/$ver/SHASUMS256.txt" $checksums
    $checksumLine = Select-String -Path $checksums -Pattern ("^([a-fA-F0-9]{64})\s+\*?" + [regex]::Escape($name + ".zip") + "$") |
                    Select-Object -First 1
    if (-not $checksumLine) {
        throw "В официальном манифесте Node.js нет SHA-256 для $name.zip."
    }
    $hashMatch = [regex]::Match($checksumLine.Line, '^([a-fA-F0-9]{64})\s+\*?')
    if (-not $hashMatch.Success) {
        throw "Не удалось разобрать SHA-256 для $name.zip из официального манифеста Node.js."
    }
    $expectedHash = $hashMatch.Groups[1].Value.ToLowerInvariant()
    $actualHash = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actualHash -ne $expectedHash) {
        throw "Контрольная сумма архива Node.js не совпала. Архив не будет распакован."
    }

    Info "Распаковываю Node.js $ver (это может занять минуту)..."
    $ex = Join-Path $tmp "x"
    Expand-Zip $zip $ex
    $dest = Join-Path $ToolsDir "node"
    if (Test-Path $dest) { Remove-Item $dest -Recurse -Force }
    New-Item -ItemType Directory -Path $ToolsDir -Force | Out-Null
    Move-Item (Join-Path $ex $name) $dest
    Use-LocalTools
    if (-not (Test-Cmd node) -or (Get-NodeMajor) -lt 22) { throw "Не удалось установить Node.js 22+. Установите его вручную: https://nodejs.org" }
    Ok "Node.js установлен: $(& node --version)"
}

function Install-Pnpm {
    Info "pnpm не найден — устанавливаю..."
    $dir = Join-Path $ToolsDir "pnpm"
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    try {
        Run npm @("install", "-g", "pnpm", "--prefix", $dir)
    } catch {
        Warn "Основной реестр npm недоступен, пробую зеркало..."
        Run npm @("install", "-g", "pnpm", "--prefix", $dir, "--registry", "https://registry.npmmirror.com")
    }
    Use-LocalTools
    if (-not (Test-Cmd pnpm)) { throw "pnpm установлен, но не найден. Перезапустите установщик." }
    Ok "pnpm установлен: $(& pnpm --version)"
}

function Ensure-Prereqs {
    Use-LocalTools
    if (-not (Test-Cmd git)) { Install-Git }
    if (-not (Test-Cmd node) -or (Get-NodeMajor) -lt 22) { Install-Node }
    if (-not (Test-Cmd pnpm)) { Install-Pnpm }
    Ok "Git, Node.js и pnpm готовы."
}

# ---------- конфиг ----------
function Load-Config {
    $cfg = @{ equicordPath = ""; equicordMode = "git"; equicordSha = ""; pluginSource = ""; discordVersion = ""; proxy = ""; devBadgeBuilt = ""; injected = $false; autoNew = $false; cfgVersion = 0; hashes = @{} }
    if (Test-Path $ConfigFile) {
        try {
            $j = Get-Content $ConfigFile -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($k in "equicordPath", "equicordMode", "equicordSha", "pluginSource", "discordVersion", "proxy", "devBadgeBuilt") {
                if ($j.$k) { $cfg[$k] = [string]$j.$k }
            }
            $cfg.injected = [bool]$j.injected
            $cfg.autoNew = [bool]$j.autoNew
            $cfg.cfgVersion = [int]$j.cfgVersion
            if ($j.hashes) {
                $j.hashes.PSObject.Properties | ForEach-Object { $cfg.hashes[$_.Name] = [string]$_.Value }
            }
        } catch { }
    }
    if ($cfg.cfgVersion -lt 2) {
        # раньше источником были вшитые плагины — теперь по умолчанию репозиторий
        if (-not $cfg.pluginSource -or $cfg.pluginSource -eq "embedded") { $cfg.pluginSource = $DefaultSource }
        $cfg.autoNew = $true
        $cfg.cfgVersion = 2
    }
    return $cfg
}
function Save-Config($cfg) { $cfg | ConvertTo-Json -Depth 4 | Set-Content $ConfigFile -Encoding UTF8 }

# ---------- Equicord ----------
# Запускает git clone отдельно, чтобы показать настоящее сообщение Git при коде 128.
function Invoke-EquicordGitClone([string]$destination) {
    $old = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    $output = @()
    $code = 1
    try {
        $rawOutput = & git clone --depth 1 $RepoUrl $destination 2>&1
        $code = $LASTEXITCODE
        $output = @($rawOutput | ForEach-Object { [string]$_ })
    } catch {
        $output += $_.Exception.Message
        $code = 1
    } finally {
        $ErrorActionPreference = $old
    }
    return @{ code = [int]$code; output = ($output -join [Environment]::NewLine) }
}

function Get-EquicordLatestSha {
    try {
        $commit = Get-Json "https://api.github.com/repos/Equicord/Equicord/commits/main"
        if ($commit.sha) { return [string]$commit.sha }
    } catch { }
    return ""
}

# Скачивает проверенный ZIP-снимок репозитория и возвращает SHA, соответствующий архиву.
function Expand-EquicordArchive([string]$destination, [string]$sha = "") {
    $tmp = New-TempDir
    $zip = Join-Path $tmp "equicord-main.zip"
    $extract = Join-Path $tmp "extract"

    if (-not $sha) { $sha = Get-EquicordLatestSha }
    if ($sha) {
        $urls = @(
            "https://codeload.github.com/Equicord/Equicord/zip/$sha",
            "https://github.com/Equicord/Equicord/archive/$sha.zip"
        )
    } else {
        $urls = @(
            "https://codeload.github.com/Equicord/Equicord/zip/refs/heads/main",
            "https://github.com/Equicord/Equicord/archive/refs/heads/main.zip"
        )
    }

    Info "Скачиваю исходники Equicord через ZIP-архив..."
    Download-Any $urls $zip
    New-Item -ItemType Directory -Path $extract -Force | Out-Null
    Expand-Zip $zip $extract

    $root = Get-ChildItem -LiteralPath $extract -Directory -ErrorAction Stop | Select-Object -First 1
    if (-not $root) { throw "GitHub вернул ZIP без папки с исходниками Equicord." }
    $packageFile = Join-Path $root.FullName "package.json"
    if (-not (Test-PathSafe $packageFile)) { throw "В ZIP-архиве не найден package.json; архив не похож на Equicord." }
    try {
        $package = Get-Content $packageFile -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($package.name -ne "equicord") { throw "Неверное имя пакета: $($package.name)" }
    } catch { throw "Проверка ZIP-архива Equicord не пройдена: $($_.Exception.Message)" }

    # Здесь разрешено очищать каталог: функция вызывается только для новой/пустой установки.
    if (Test-PathSafe $destination) { Remove-Item -LiteralPath $destination -Recurse -Force }
    New-Item -ItemType Directory -Path $destination -Force | Out-Null
    foreach ($item in Get-ChildItem -LiteralPath $root.FullName -Force) {
        Move-Item -LiteralPath $item.FullName -Destination $destination -Force
    }
    return $sha
}

# Обновление ZIP-установки: не трогаем node_modules, dist и пользовательские плагины.
# Новые исходники накладываются поверх текущих, поэтому локальные дополнительные файлы сохраняются.
function Copy-EquicordArchiveTree([string]$source, [string]$destination, [string]$relative = "") {
    if (-not (Test-PathSafe $destination)) { New-Item -ItemType Directory -Path $destination -Force | Out-Null }
    foreach ($item in Get-ChildItem -LiteralPath $source -Force) {
        $rel = if ($relative) { "$relative\$($item.Name)" } else { $item.Name }
        $normalized = $rel -replace '/', '\'
        if ($normalized -match '^(node_modules|dist|\.git)$' -or $normalized -match '^src\\userplugins$') { continue }
        $target = Join-Path $destination $item.Name
        if ($item.PSIsContainer) {
            if (-not (Test-PathSafe $target)) { New-Item -ItemType Directory -Path $target -Force | Out-Null }
            Copy-EquicordArchiveTree $item.FullName $target $rel
        } else {
            Copy-Item -LiteralPath $item.FullName -Destination $target -Force
        }
    }
}

# если Equicord ещё нет — скачивает его сам
function Get-EquicordDir($cfg) {
    $path = $EquicordPath
    if (-not $path) { $path = $cfg.equicordPath }

    # Если в параметре/конфиге остался путь на отключённый диск, выбираем доступное место.
    if ($path -and -not (Test-PathDriveAvailable $path)) {
        $missingDrive = $path.Substring(0, 2)
        if ($EquicordPath) {
            throw "Указанный диск $missingDrive недоступен. Подключите его или задайте EquicordPath на существующем диске."
        }
        Warn "В настройках сохранён путь '$path', но диск $missingDrive не подключён. Выберу папку в профиле пользователя."
        $path = ""
        $cfg.equicordPath = ""
    }

    if (-not $path) {
        $driveCandidates = @(Get-PSDrive -PSProvider FileSystem -ErrorAction SilentlyContinue |
            Where-Object { $_.Root -match '^[A-Za-z]:\\$' } |
            ForEach-Object { Join-Path $_.Root "Equicord" })
        $cands = @("$env:USERPROFILE\Equicord", "$env:USERPROFILE\Documents\Equicord", "$env:USERPROFILE\Desktop\Equicord",
                   "$env:USERPROFILE\Downloads\Equicord", "$env:USERPROFILE\source\repos\Equicord", "$env:USERPROFILE\Projects\Equicord",
                   "C:\Equicord") + $driveCandidates
        foreach ($c in ($cands | Select-Object -Unique)) {
            $pj = Join-Path $c "package.json"
            if (-not (Test-PathSafe $pj)) { continue }
            $isEq = $false
            try { $isEq = ((Get-Content $pj -Raw -Encoding UTF8 | ConvertFrom-Json).name -match 'equicord') } catch { }
            if ($isEq) {
                Info "Найден уже установленный Equicord: $c — использую его автоматически."
                $path = $c
                break
            }
        }
        if (-not $path) { $path = Join-Path $env:USERPROFILE "Equicord" }
    }

    if (-not (Test-PathSafe (Join-Path $path "package.json"))) {
        Info "Equicord не найден — скачиваю в $path ..."
        if ((Test-PathSafe $path) -and @(Get-ChildItem -LiteralPath $path -Force).Count -gt 0) {
            throw "Папка $path не пуста и в ней нет Equicord. Укажите другую папку через параметр -EquicordPath."
        }
        $parent = Split-Path -Parent $path
        if ($parent -and -not (Test-PathSafe $parent)) {
            New-Item -ItemType Directory -Path $parent -Force | Out-Null
        }

        $clone = Invoke-EquicordGitClone $path
        if ($clone.code -eq 0 -and (Test-PathSafe (Join-Path $path "package.json"))) {
            $cfg.equicordMode = "git"
            $cfg.equicordSha = ""
            Ok "Equicord скачан через Git."
        } else {
            $gitDetails = $clone.output
            if ($gitDetails) {
                Warn "Git clone завершился с кодом $($clone.code). Ответ Git:"
                Write-Host $gitDetails -ForegroundColor DarkYellow
            } else {
                Warn "Git clone завершился с кодом $($clone.code), подробности Git не вернул."
            }
            try {
                $cfg.equicordSha = Expand-EquicordArchive $path
                $cfg.equicordMode = "archive"
                Ok "Equicord скачан через ZIP. Git для первоначальной загрузки не потребовался."
            } catch {
                $zipError = $_.Exception.Message
                $log = Join-Path $DataDir "git-clone.log"
                try {
                    @("URL: $RepoUrl", "Код Git: $($clone.code)", $gitDetails, "ZIP: $zipError") |
                        Set-Content -LiteralPath $log -Encoding UTF8
                } catch { }
                throw "Не удалось скачать Equicord ни через Git, ни через ZIP. Git: $gitDetails ZIP: $zipError Проверьте DNS/прокси и доступ к github.com и codeload.github.com. Подробности: $log"
            }
        }
    } else {
        if (Test-PathSafe (Join-Path $path ".git")) { $cfg.equicordMode = "git" }
        elseif (-not $cfg.equicordMode -or $cfg.equicordMode -eq "git") { $cfg.equicordMode = "archive" }
    }

    $cfg.equicordPath = $path
    Save-Config $cfg
    return $path
}

# true, если подтянули новые коммиты или обновлён ZIP-снимок
function Update-EquicordRepo($eq, $cfg) {
    if (-not (Test-PathSafe (Join-Path $eq ".git"))) {
        $remoteSha = Get-EquicordLatestSha
        if (-not $remoteSha) {
            Warn "Не удалось проверить обновления Equicord через GitHub API; оставляю текущую версию."
            return $false
        }
        if ($cfg.equicordSha -and $cfg.equicordSha -eq $remoteSha) { return $false }

        Info "Доступна новая версия Equicord, обновляю ZIP-снимок..."
        $tmp = New-TempDir
        $zip = Join-Path $tmp "equicord-update.zip"
        $extract = Join-Path $tmp "extract"
        Download-Any @(
            "https://codeload.github.com/Equicord/Equicord/zip/$remoteSha",
            "https://github.com/Equicord/Equicord/archive/$remoteSha.zip"
        ) $zip
        New-Item -ItemType Directory -Path $extract -Force | Out-Null
        Expand-Zip $zip $extract
        $root = Get-ChildItem -LiteralPath $extract -Directory -ErrorAction Stop | Select-Object -First 1
        if (-not $root -or -not (Test-PathSafe (Join-Path $root.FullName "package.json"))) {
            throw "GitHub вернул архив обновления без package.json Equicord."
        }
        $package = Get-Content (Join-Path $root.FullName "package.json") -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($package.name -ne "equicord") { throw "Архив обновления не прошёл проверку имени пакета Equicord." }
        Copy-EquicordArchiveTree $root.FullName $eq
        $cfg.equicordSha = $remoteSha
        $cfg.equicordMode = "archive"
        Save-Config $cfg
        Ok "Исходники Equicord обновлены из ZIP; пользовательские плагины и node_modules сохранены."
        return $true
    }

    Run git @("fetch", "--quiet") $eq
    $local  = GitOut $eq @("rev-parse", "HEAD")
    $remote = GitOut $eq @("rev-parse", "@{u}")
    if (-not $remote -or $local -eq $remote) { return $false }
    Info "Вышло обновление Equicord, обновляю..."
    Run git @("pull", "--ff-only") $eq
    return $true
}

# проект просит конкретную версию pnpm (поле packageManager) — ставим именно её
function Match-PnpmVersion($eq) {
    $old = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $pkg = Get-Content (Join-Path $eq "package.json") -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($pkg.packageManager -match '^pnpm@(\d+\.\d+\.\d+)') {
            $want = $Matches[1]
            $have = ((& pnpm --version 2>$null) | Out-String).Trim()
            if ($have -and $have -ne $want) {
                Info "Проект требует pnpm $want (сейчас $have) — ставлю нужную версию..."
                & npm install -g "pnpm@$want" --prefix (Join-Path $ToolsDir "pnpm") 2>&1 | Out-Null
                Use-LocalTools
            }
        }
    } catch {
        Warn "Не удалось подобрать версию pnpm, продолжаю с текущей."
    } finally { $ErrorActionPreference = $old }
}

function Build-Equicord($eq, $cfg) {
    Info "Дальше сторонние программы (pnpm, Equicord) выводят текст на английском — так и должно быть."
    Info "Это займёт несколько минут, не закрывайте окно."
    Match-PnpmVersion $eq
    if (Install-DevBadge $eq) { Ok "Установлен обязательный плагин: devBadge" }

    # В ZIP нет .git. Сам Equicord поддерживает эти переменные для Git SHA и origin.
    $oldHash = $env:EQUICORD_HASH
    $oldRemote = $env:EQUICORD_REMOTE
    if (-not (Test-PathSafe (Join-Path $eq ".git"))) {
        $env:EQUICORD_HASH = if ($cfg.equicordSha) { [string]$cfg.equicordSha } else { "archive" }
        $env:EQUICORD_REMOTE = "Equicord/Equicord"
    } else {
        Remove-Item Env:EQUICORD_HASH, Env:EQUICORD_REMOTE -ErrorAction SilentlyContinue
    }

    try {
        Info "Устанавливаю зависимости (pnpm install)..."
        $ok = $false
        for ($try = 1; $try -le 3 -and -not $ok; $try++) {
            try {
                Run pnpm @("install", "--frozen-lockfile") $eq
                $ok = $true
            } catch {
                if ($try -lt 3) { Warn "Попытка $try из 3 не удалась, повторяю через 10 секунд..."; Start-Sleep -Seconds 10 }
            }
        }
        if (-not $ok) {
            Info "Проверяю доступность сайтов..."
            $bad = @("github.com", "codeload.github.com", "registry.npmjs.org") | Where-Object { -not (Test-Host $_) }
            if ($bad.Count -gt 0) {
                throw "Не удалось скачать зависимости: недоступны сайты $($bad -join ', '). Включите VPN или укажите прокси (вкладка «Настройки») и повторите установку."
            }
            throw "Не удалось установить зависимости (pnpm install). Подробности — в сообщениях выше."
        }
        Info "Собираю Equicord (pnpm build)..."
        Run pnpm @("build") $eq
        $cfg.devBadgeBuilt = Get-DirHash (Join-Path $eq "src\userplugins\devBadge")
        Save-Config $cfg
        Ok "Сборка завершена."
    } finally {
        if ($null -ne $oldHash) { $env:EQUICORD_HASH = $oldHash } else { Remove-Item Env:EQUICORD_HASH -ErrorAction SilentlyContinue }
        if ($null -ne $oldRemote) { $env:EQUICORD_REMOTE = $oldRemote } else { Remove-Item Env:EQUICORD_REMOTE -ErrorAction SilentlyContinue }
    }
}

function Get-DiscordVersion {
    $parts = foreach ($n in "Discord", "DiscordCanary", "DiscordPTB") {
        $root = Join-Path $env:LOCALAPPDATA $n
        $last = Get-ChildItem $root -Directory -Filter "app-*" -ErrorAction SilentlyContinue |
                Sort-Object { try { [version]($_.Name -replace '^app-', '') } catch { [version]"0.0" } } |
                Select-Object -Last 1
        if ($last) { "$n/$($last.Name)" }
    }
    return ($parts -join ",")
}

function Test-IsAdmin {
    return ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# ветки Discord, в которых Equicord реально внедрён (установщик подменяет app.asar, оригинал остаётся как _app.asar)
function Start-Discord {
    foreach ($n in "Discord", "DiscordCanary", "DiscordPTB") {
        $upd = Join-Path $env:LOCALAPPDATA "$n\Update.exe"
        if (Test-Path $upd) { Start-Process $upd -ArgumentList "--processStart", "$n.exe"; return $true }
    }
    return $false
}

# внедрение: меню установщика Equicord интерактивное, поэтому запускаем его в этом же окне, без конвейера
function Find-SevenZip {
    $c = @((Join-Path $ToolsDir "7zip\7z.exe"), "$env:ProgramFiles\7-Zip\7z.exe", "${env:ProgramFiles(x86)}\7-Zip\7z.exe")
    foreach ($p in $c) { if (Test-Path $p) { return $p } }
    $g = Get-Command 7z -ErrorAction SilentlyContinue
    if ($g) { return $g.Source }
    return $null
}

function Install-SevenZip {
    $dir = Join-Path $ToolsDir "7zip"
    if (Test-Path (Join-Path $dir "7z.exe")) { return }
    Info "Для распаковки .rar скачиваю 7-Zip..."
    try {
        $html = (Invoke-WebRequest -Uri "https://www.7-zip.org/download.html" -UseBasicParsing).Content
    } catch {
        throw "Не удалось открыть сайт 7-Zip. Установите 7-Zip или WinRAR вручную и запустите установщик снова."
    }
    $m = [regex]::Match($html, 'a/(7z\d+-x64\.msi)')
    if (-not $m.Success) { throw "Не нашёл установщик 7-Zip на сайте. Установите 7-Zip или WinRAR вручную." }
    $name = $m.Groups[1].Value

    $tmp = New-TempDir
    $msi = Join-Path $tmp $name
    Download-File "https://www.7-zip.org/a/$name" $msi
    $ex = Join-Path $tmp "x"
    Start-Process msiexec.exe -ArgumentList "/a `"$msi`" /qn TARGETDIR=`"$ex`"" -Wait | Out-Null
    $exe = Get-ChildItem $ex -Recurse -Filter "7z.exe" -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $exe) { throw "Не удалось распаковать 7-Zip. Установите 7-Zip или WinRAR вручную." }
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    Copy-Item (Join-Path $exe.DirectoryName "*") $dir -Recurse -Force
    Ok "7-Zip готов."
}

function Try-Extract([string]$file, [string]$tmp) {
    $old = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $sevenZ = Find-SevenZip
        if ($sevenZ) {
            & $sevenZ x "-o$tmp" -y $file | Out-Null
            if ($LASTEXITCODE -eq 0) { return $true }
        }
        if (Test-Cmd tar) {                         # tar.exe в Windows 10+
            & tar -xf $file -C $tmp 2>$null
            if ($LASTEXITCODE -eq 0) { return $true }
        }
        foreach ($u in @("$env:ProgramFiles\WinRAR\UnRAR.exe", "${env:ProgramFiles(x86)}\WinRAR\UnRAR.exe")) {
            if (Test-Path $u) {
                & $u x -y $file "$tmp\" | Out-Null
                if ($LASTEXITCODE -eq 0) { return $true }
            }
        }
        return $false
    } finally { $ErrorActionPreference = $old }
}

function Expand-Source([string]$file) {
    $tmp = New-TempDir
    if ([IO.Path]::GetExtension($file).ToLower() -eq ".zip") {
        Expand-Zip $file $tmp
        return $tmp
    }
    if (-not (Try-Extract $file $tmp)) {
        Install-SevenZip
        if (-not (Try-Extract $file $tmp)) {
            throw "Не удалось распаковать архив. Установите 7-Zip или WinRAR и запустите установщик снова."
        }
    }
    return $tmp
}

# ---------- источник плагинов ----------
# по умолчанию плагины берутся из репозитория автора
function Get-SourceSpec($cfg) {
    if ($Source) { return $Source }
    if ($cfg.pluginSource) { return $cfg.pluginSource }
    return $DefaultSource
}

# GitHub ZIP доступен даже в сетях, где Git smart HTTP заблокирован.
function Get-GitHubArchiveUrls([string]$src) {
    if ($src -match '^https?://github\.com/([^/]+)/([^/?#]+?)(?:\.git)?/?$') {
        $owner = $Matches[1]
        $repo = $Matches[2]
        return @(
            "https://api.github.com/repos/$owner/$repo/zipball",
            "https://codeload.github.com/$owner/$repo/zip/refs/heads/main",
            "https://codeload.github.com/$owner/$repo/zip/refs/heads/master"
        )
    }
    return @()
}

# превращает источник в локальную папку с плагинами (обновляя git/zip/архив)
function Open-Source([string]$src) {
    if ($src -match '^http://') {
        throw "Для сетевого источника используйте HTTPS. Локальные папки и архивы по-прежнему поддерживаются."
    }
    if ($src -match '^https?://') {
        if ($src -match '\.zip(\?.*)?$') {
            $tmp = New-TempDir
            $zip = Join-Path $tmp "plugins.zip"
            Info "Скачиваю плагины: $src"
            Download-File $src $zip
            return (Expand-Source $zip)
        }
        $cache = Join-Path $DataDir "plugin-source"
        $same = $false
        if (Test-PathSafe (Join-Path $cache ".git")) {
            $same = ((GitOut $cache @("remote", "get-url", "origin")) -eq $src)
        }
        if ($same) {
            Info "Обновляю репозиторий с плагинами..."
            try { Run git @("-C", $cache, "pull", "--ff-only") }
            catch { Warn "Не удалось обновить, скачиваю репозиторий заново..."; $same = $false }
        }
        if (-not $same) {
            if (Test-PathSafe $cache) { Remove-Item $cache -Recurse -Force }
            Info "Скачиваю репозиторий с плагинами..."
            try {
                Run git @("clone", "--depth", "1", $src, $cache)
                return $cache
            } catch {
                $gitError = $_.Exception.Message
                $urls = @(Get-GitHubArchiveUrls $src)
                if ($urls.Count -eq 0) { throw "Git clone не удался: $gitError. ZIP-резерв поддерживается для публичных GitHub-репозиториев." }
                Warn "Git clone не удался; пробую загрузить плагины через ZIP-архив GitHub..."
                try {
                    $tmp = New-TempDir
                    $zip = Join-Path $tmp "plugins-repository.zip"
                    $extract = Join-Path $tmp "plugins-extract"
                    Download-Any $urls $zip
                    New-Item -ItemType Directory -Path $extract -Force | Out-Null
                    Expand-Zip $zip $extract
                    $root = Get-ChildItem -LiteralPath $extract -Directory -ErrorAction Stop | Select-Object -First 1
                    if (-not $root) { throw "В ZIP-архиве GitHub не найдена папка с исходниками." }
                    Info "Репозиторий плагинов загружен через ZIP."
                    return $root.FullName
                } catch {
                    throw "Не удалось загрузить источник плагинов через Git или ZIP. Git: $gitError ZIP: $($_.Exception.Message)"
                }
            }
        }
        return $cache
    }
    if (-not (Test-PathSafe $src)) { throw "Источник не найден: $src" }
    if (Test-PathSafe $src "Leaf") {
        Info "Распаковываю $(Split-Path $src -Leaf) ..."
        return (Expand-Source $src)
    }
    return $src
}

# папки с index.ts/tsx/js/jsx, не вложенные в другой плагин
function Find-PluginDirs([string]$root) {
    $idx = Get-ChildItem -Path $root -Recurse -File |
           Where-Object { $_.Name -match '^index\.(ts|tsx|js|jsx)$' -and $_.FullName -notmatch '\\(node_modules|\.git)\\' }
    $dirs = @($idx | ForEach-Object { $_.Directory.FullName } | Sort-Object -Unique)
    $sep = [IO.Path]::DirectorySeparatorChar
    return @($dirs | Where-Object {
        $d = $_
        ((Split-Path $d -Leaf) -ne 'devBadge') -and -not ($dirs | Where-Object { $_ -ne $d -and $d.StartsWith($_ + $sep) })
    })
}

# хеш содержимого папки плагина — по нему понимаем, что плагин изменился
function Get-DirHash([string]$dir) {
    $base = (Resolve-Path $dir).Path.TrimEnd('\')
    $sb = New-Object Text.StringBuilder
    Get-ChildItem $dir -Recurse -File | Sort-Object FullName | ForEach-Object {
        $rel = $_.FullName.Substring($base.Length)
        $h = (Get-FileHash $_.FullName -Algorithm SHA256).Hash
        [void]$sb.Append($rel).Append(':').Append($h).Append(';')
    }
    $sha = [Security.Cryptography.SHA256]::Create()
    return ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($sb.ToString()))) -replace '-', '')
}

# ---------- обязательный плагин DevBadge ----------
# ставится при любой установке/обновлении плагинов, в списках выбора и удаления его нет
$DevBadgeCode = @'
import * as Badges from "@api/Badges";
import definePlugin from "@utils/types";

// Значок разработчика рядом с ником автора. Плагин обязательный: его нельзя выключить.
const DEV_ID = "1465379006923800616";

const ICON = "data:image/svg+xml," + encodeURIComponent(
    "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 24 24'>" +
    "<defs><linearGradient id='g' x1='0' y1='0' x2='1' y2='1'>" +
    "<stop offset='0' stop-color='#5865F2'/><stop offset='1' stop-color='#EB459E'/></linearGradient></defs>" +
    "<circle cx='12' cy='12' r='12' fill='url(#g)'/>" +
    "<path d='M9.5 8 5.5 12l4 4M14.5 8l4 4-4 4M13 7l-2 10' fill='none' stroke='#fff' " +
    "stroke-width='1.8' stroke-linecap='round' stroke-linejoin='round'/></svg>"
);

const badge: any = {
    id: "custom-plugins-dev",
    key: "custom-plugins-dev",
    name: "Разработчик плагинов",
    label: "Разработчик плагинов",
    description: "Разработчик этих кастомных плагинов",
    iconSrc: ICON,
    position: (Badges as any).BadgePosition?.START,
    shouldShow: (info: any) => info?.userId === DEV_ID
};

export default definePlugin({
    name: "DevBadge",
    description: "Показывает значок разработчика кастомных плагинов рядом с ником автора",
    authors: [{ name: "dev", id: BigInt(DEV_ID) }],
    required: true,

    start() {
        try {
            (Badges as any).addProfileBadge(badge);
        } catch (e) {
            console.error("[DevBadge] не удалось добавить значок", e);
        }
    },

    stop() {
        try {
            (Badges as any).removeProfileBadge(badge);
        } catch { }
    }
});
'@

function Install-DevBadge($eq) {
    $dir  = Join-Path $eq "src\userplugins\devBadge"
    $file = Join-Path $dir "index.ts"
    $want = (($DevBadgeCode -replace "`r`n", "`n").TrimEnd()) + "`n"
    if (Test-Path $file) {
        $cur = [IO.File]::ReadAllText($file) -replace "`r`n", "`n"
        if ($cur -eq $want) { return $false }
    }
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    [IO.File]::WriteAllText($file, $want, (New-Object Text.UTF8Encoding($false)))
    return $true
}

# копирует только новые/изменённые плагины; $only = список имён (или $null = все)
function Sync-Plugins($eq, $cfg, [string]$root, $only) {
    $dirs = @(Find-PluginDirs $root)
    if ($dirs.Count -eq 0) { throw "В источнике не найдено ни одного плагина (папок с index.ts/tsx)." }
    if ($null -ne $only) { $dirs = @($dirs | Where-Object { $only -contains (Split-Path $_ -Leaf) }) }

    $dest = Join-Path $eq "src\userplugins"
    if (-not (Test-Path $dest)) { New-Item -ItemType Directory -Path $dest | Out-Null }

    $changed = @()
    if (Install-DevBadge $eq) { $changed += "devBadge"; Ok "Установлен обязательный плагин: devBadge" }
    foreach ($d in $dirs) {
        $name = Split-Path $d -Leaf
        $hash = Get-DirHash $d
        $target = Join-Path $dest $name
        if ((Test-Path $target) -and $cfg.hashes[$name] -eq $hash) { continue }
        if (Test-Path $target) {
            if (-not $cfg.hashes.ContainsKey($name)) {
                # такой плагин уже был у пользователя, не из нашего репозитория — сохраняем копию
                $bk = Join-Path $DataDir ("backup\" + $name + "_" + (Get-Date -Format "yyyyMMdd-HHmmss"))
                New-Item -ItemType Directory -Path (Split-Path $bk) -Force | Out-Null
                Copy-Item $target $bk -Recurse -Force
                Warn "Плагин '$name' уже был у вас. Его копия сохранена: $bk"
            }
            Remove-Item $target -Recurse -Force
        }
        Copy-Item $d $target -Recurse -Force
        $cfg.hashes[$name] = $hash
        $changed += $name
        Ok "Установлен/обновлён плагин: $name"
    }
    return $changed
}

function Copy-Plugins($eq, $cfg) {
    $src  = Get-SourceSpec $cfg
    $root = Open-Source $src
    $dirs = @(Find-PluginDirs $root)
    if ($dirs.Count -eq 0) { throw "В источнике не найдено ни одного плагина (папок с index.ts/tsx)." }

    $names  = @($dirs | ForEach-Object { Split-Path $_ -Leaf })
    $chosen = @(Select-Items $names $names "Какие плагины установить")
    if ($chosen.Count -eq 0) { Warn "Ничего не выбрано."; return @() }

    $changed = @(Sync-Plugins $eq $cfg $root $chosen)
    if ($changed.Count -eq 0) { Info "Выбранные плагины уже актуальны." }
    if (-not $cfg.pluginSource) { $cfg.pluginSource = $src }
    Save-Config $cfg
    return $changed
}

# плагины в папке userplugins, которые установил сам пользователь (не из нашего репозитория)
function Get-OwnPlugins($eq, $cfg) {
    $dest = Join-Path $eq "src\userplugins"
    return @(Get-ChildItem $dest -Directory -ErrorAction SilentlyContinue |
             Where-Object { $_.Name -ne 'devBadge' -and -not $cfg.hashes.ContainsKey($_.Name) } | ForEach-Object { $_.Name })
}

function Remove-Plugins($eq, $cfg) {
    $dest = Join-Path $eq "src\userplugins"
    $dirs = @(Get-ChildItem $dest -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne 'devBadge' })
    if ($dirs.Count -eq 0) { Warn "Пользовательских плагинов нет."; return }
    $names = @($dirs | ForEach-Object { if ($cfg.hashes.ContainsKey($_.Name)) { $_.Name } else { "$($_.Name)  (ваш собственный)" } })
    $chosen = @(Select-Items $dirs $names "Какие плагины удалить")
    if ($chosen.Count -eq 0) { return }
    if (-not (Ask-YesNo "Удалить выбранные плагины ($($chosen.Count) шт.)?" $false)) { return }
    $own = @($chosen | Where-Object { -not $cfg.hashes.ContainsKey($_.Name) })
    if ($own.Count -gt 0) {
        $ownNames = (($own | ForEach-Object { $_.Name }) -join ", ")
        if (-not (Ask-YesNo "Среди них ваши собственные плагины ($ownNames). Удалить безвозвратно?" $false)) { return }
    }
    foreach ($d in $chosen) {
        Remove-Item $d.FullName -Recurse -Force
        $cfg.hashes.Remove($d.Name)
        Ok "Удалён плагин: $($d.Name)"
    }
    Save-Config $cfg
}

function Set-PluginSource($eq, $cfg) {
    Write-Host ""
    Write-Host "Сейчас: $($cfg.pluginSource)"
    Write-Host "По умолчанию: $DefaultSource   (введите слово default, чтобы вернуть)"
    Write-Host "Можно указать другой репозиторий GitHub, ссылку на zip-архив, папку или архив на диске."
    $s = (Read-Host "Новый источник (Enter = не менять)").Trim('"')
    if (-not $s) { return }
    if ($s -eq "default") { $s = $DefaultSource }
    $cfg.pluginSource = $s
    $cfg.autoNew = (Ask-YesNo "Ставить новые плагины из источника автоматически (а не только обновлять установленные)?" $true)
    Save-Config $cfg
    Ok "Источник сохранён."
    if (Ask-YesNo "Скачать и обновить плагины из нового источника сейчас?" $true) { [void](Do-Update $eq $cfg) }
}

# ---------- обновление ----------
# обновляет Equicord и УЖЕ установленные плагины; пересобирает, только если что-то изменилось
function Test-CoreUpdateAvailable($eq, $cfg) {
    try {
        if (-not (Test-PathSafe (Join-Path $eq ".git"))) {
            $remoteSha = Get-EquicordLatestSha
            if (-not $remoteSha) { return $false }
            return ($cfg.equicordSha -ne $remoteSha)
        }
        Run git @("fetch", "--quiet") $eq
        $local  = GitOut $eq @("rev-parse", "HEAD")
        $remote = GitOut $eq @("rev-parse", "@{u}")
        return [bool]($remote -and $local -ne $remote)
    } catch { return $false }
}

function Do-Update($eq, $cfg, [switch]$OnlyManaged) {
    $repo = Update-EquicordRepo $eq $cfg
    $changed = @()
    if (Install-DevBadge $eq) { Ok "Установлен обязательный плагин: devBadge" }

    $root = Open-Source (Get-SourceSpec $cfg)
    $managed = @($cfg.hashes.Keys)
    if ($cfg.autoNew -and -not $OnlyManaged) {
        $changed = @(Sync-Plugins $eq $cfg $root $null)          # обновить установленные и добавить новые
    } else {
        if ($managed.Count -gt 0) { $changed = @(Sync-Plugins $eq $cfg $root $managed) }
        $all = @(Find-PluginDirs $root | ForEach-Object { Split-Path $_ -Leaf })
        $new = @($all | Where-Object { $managed -notcontains $_ })
        if ($new.Count -gt 0) { Info "Новые плагины в источнике (не установлены): $($new -join ', ')" }
    }

    # DevBadge ещё не попадал в успешную сборку (или изменился) — нужна пересборка
    $devHash = Get-DirHash (Join-Path $eq "src\userplugins\devBadge")
    if ($cfg.devBadgeBuilt -ne $devHash -and $changed -notcontains "devBadge") { $changed += "devBadge" }

    $built = $false
    if ($repo -or $changed.Count -gt 0 -or -not (Test-PathSafe (Join-Path $eq "dist"))) {
        Build-Equicord $eq $cfg
        $built = $true
    }
    Save-Config $cfg          # хеши сохраняем только после успешной сборки
    if (-not $built) { Ok "Всё актуально, пересборка не нужна." }
    return @{ repo = $repo; plugins = $changed; built = $built }
}

function Invoke-Auto {
    if ((Test-Path $LogFile) -and (Get-Item $LogFile).Length -gt 1MB) { Remove-Item $LogFile -Force }
    Start-Transcript -Path $LogFile -Append | Out-Null
    $lock = Join-Path $env:TEMP "equicord-autoupdate.lock"
    $haveLock = $false
    try {
        Write-Host ("=== Автообновление {0} ===" -f (Get-Date))
        if ((Test-Path $lock) -and (((Get-Date) - (Get-Item $lock).LastWriteTime).TotalMinutes -lt 60)) {
            Warn "Другое обновление уже выполняется."
            return
        }
        Set-Content $lock (Get-Date).ToString()
        $haveLock = $true

        $cfg = Load-Config
        Apply-Proxy $cfg
        $eq = $cfg.equicordPath
        if (-not $eq -or -not (Test-PathDriveAvailable $eq) -or -not (Test-PathSafe (Join-Path $eq "package.json"))) {
            throw "Equicord не найден по сохранённому пути '$eq'. Подключите нужный диск или запустите установщик для выбора новой папки."
        }
        if (-not (Test-Cmd git) -or -not (Test-Cmd node) -or (Get-NodeMajor) -lt 22 -or -not (Test-Cmd pnpm)) {
            throw "Git, Node.js 22+ или pnpm не найдены. Откройте установщик вручную, чтобы восстановить зависимости."
        }

        $res = Do-Update $eq $cfg

        $dv = Get-DiscordVersion
        $discordUpdated = ($cfg.discordVersion -and $dv -and $dv -ne $cfg.discordVersion)
        $cfg.discordVersion = $dv
        Save-Config $cfg

        $msg = @()
        if ($res.built) {
            $what = @()
            if ($res.repo) { $what += "Equicord" }
            if ($res.plugins.Count -gt 0) { $what += "плагины: " + ($res.plugins -join ", ") }
            $msg += "Обновлено: " + ($what -join "; ") + ". Нажмите Ctrl+R в Discord."
        }
        if ($cfg.injected -and @(Get-PatchedDiscord).Count -eq 0) {
            $msg += "Equicord пропал из Discord (обычно после обновления Discord). Откройте Equicord Plugin Hub и выберите кнопка «Починить»."
        }
        if ($msg.Count -gt 0) { Notify "Equicord" ($msg -join " ") }
    } catch {
        $ru = Get-RuError $_
        Err $ru
        Notify "Equicord: ошибка автообновления" $ru
    } finally {
        Remove-TempDirs
        if ($haveLock) { Remove-Item $lock -Force -ErrorAction SilentlyContinue }
        Stop-Transcript | Out-Null
    }
}

# ---------- ярлык и копия установщика ----------
# копия лежит в папке данных, поэтому скачанный файл можно удалить, а ярлык и автообновление продолжат работать
function New-Shortcuts {
    $copy = Save-SelfCopy
    if (-not (Test-Path $copy)) { Warn "Не удалось создать копию установщика для ярлыка."; return }
    $icon = Join-Path $DataDir "icon.ico"
    [IO.File]::WriteAllBytes($icon, [Convert]::FromBase64String(($IconB64 -replace '\s', '')))
    $ws = New-Object -ComObject WScript.Shell
    $made = @()
    $places = @(@{ dir = [Environment]::GetFolderPath("Desktop"); title = "на рабочем столе" },
                @{ dir = [Environment]::GetFolderPath("Programs"); title = "в меню «Пуск»" })
    foreach ($pl in $places) {
        try {
            $l = $ws.CreateShortcut((Join-Path $pl.dir "Equicord Plugin Hub.lnk"))
            $l.TargetPath = $copy
            $l.WorkingDirectory = $DataDir
            $l.IconLocation = "$icon,0"
            $l.Description = "Equicord Plugin Hub — установка и обновление плагинов"
            $l.Save()
            $made += $pl.title
        } catch { }
    }
    if ($made.Count -gt 0) { Ok "Ярлык «Equicord Plugin Hub» создан: $($made -join ' и ')." }
    else { Warn "Не удалось создать ярлык." }
}

# ---------- планировщик ----------
function Test-AutoEnabled { return [bool](Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) }

function Disable-AutoUpdate {
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
    Ok "Автообновление выключено."
}

function Build-And-Inject($eq, $cfg) {
    Build-Equicord $eq $cfg
    Info "Сборка завершена — автоматически внедряю Equicord в Discord..."
    Inject-Equicord $eq $cfg
}

# полная автоматическая установка: плагины -> сборка -> внедрение -> автообновление
function Full-Install($eq, $cfg) {
    Write-Host ""
    Info "Шаг 1 из 4: устанавливаю плагины..."
    $src = Get-SourceSpec $cfg
    $root = Open-Source $src
    $changed = @(Sync-Plugins $eq $cfg $root $null)
    if ($changed.Count -eq 0) { Info "Все плагины уже установлены и актуальны." }
    if (-not $cfg.pluginSource -or $Source) { $cfg.pluginSource = $src }
    Save-Config $cfg
    $own = @(Get-OwnPlugins $eq $cfg)
    if ($own.Count -gt 0) { Ok "Ваши собственные плагины сохранены и не тронуты: $($own -join ', ')" }

    Info "Шаг 2 из 4: собираю Equicord..."
    Build-Equicord $eq $cfg

    Info "Шаг 3 из 4: внедряю Equicord в Discord..."
    Inject-Equicord $eq $cfg

    Info "Шаг 4 из 4: автообновление и ярлык"
    if (-not (Test-AutoEnabled) -and (Ask-YesNo "Включить автообновление плагинов и Equicord в фоне?" $true)) {
        Enable-AutoUpdate
    }
    if (Ask-YesNo "Создать ярлык «Equicord Plugin Hub» на рабочем столе и в меню «Пуск»?" $true) { New-Shortcuts }
    Write-Host ""
    Ok "Готово! Запустите Discord, а плагины включите в Настройки -> Equicord -> Плагины."
}

# ---------- иконка ярлыка (ICO в Base64) ----------
$IconB64 = @'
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
+4REUwwj9gn1NKbuY9Q8nbk8j2/bwEjbDo5b3EOlktCsRptjvU+JbM9w7NtlYpB6o9gZUDwENqx7jSgISc1TijrpbuskVU/kQgRh
Rr7I4V1zmJUvsXX0dwQuYGetzOvV33Lk/B6SJAULMl9JxwEYXwsdzBdRkk2xgQuQAGKf4rL0hBPhO6dexYJib+uZVx97HtctOZ/+
p7/Lho2vUooKqCl1TRovAhoswSauBzRtZruD27I1sTFarhOXYXahm0Q9kcvxZmUHf/XobQzHo4QSkGhKPoi4a/Ah7hp8gM5cntQ8
UZBjVls3b79dacxAhnk/sZw2M8nWqb5FpYPSNJvjR4brbN1c5dT5f0jiPWZGKSqweeR1Ll67kkpaI+dCfvjSWm74v+8xM18EhDhN
OKJ0KIfl5rFu/dtEOUF9w0fNFtVZBKBm6ve6sDnQJgg/eWgr5x52Er2dhxBrwmhSJdaUB7f+kr9YcxN3b3yYC//nZippne3VEQJx
DNXLXLj4DN7aJLzwwg7ybY7U+0a/vtrSgKhtUUmxrGY4iCIAb9BVCHj4v1/lws8t4NZln+fT91/PuQtO5MzDjsebp+5TdsUVbj3x
ciIXsjOucMuzP+DkOYu5ZMGnueavn8On2SImo6YHtS2tCLiEp5JkNMbMmakd2Cpp6pWcmeIUln/pSZYVTuBbH7+cSj0h8Z62IOKQ
fInZ7d0Ucx0EEjBUG+Wjsxdx39l/zw//9XUeeWQbnYWwCSJIklFFg18BSLZ9KXrykv/8ryBsPytNy1729xX7XsyAMBB27UpYeEyR
228/iZc6NnL949/niTc2MFIvYxiRy3F4aTafO+YMrl18PqvveZ2Vt/yars5cs3j0YdjhUl97/JfPfOKU/v7rJRwcHGiUUrkbVf1Z
reE/yG/2E4VCIWDjCyN85s8e4YtXHst9Z99MpXOYbbW3qGvCzKhEbzCXNzZ4ln/hWdY88galYpTNOJa9kzNFULkRxAYHV2d1YF/f
6mBg4Dx/wocf+lYuV7oySYZjhOhgAgDAsso0TpTR0YS589pZuuRQFhxZoi0KeGt7lefXb2f94A58AsViDlVryjKOct1RnAx/94nn
z7mo6fO4bdYB99ZbfRLv+I8fh2HXOUkynC1Ws/dYBykaWcksIjgnxLGnWk1JU23tN7RFAe3tIc6B92aAmkEUdgeJjq5pG+k4+/RX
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
'@


function Ask-YesNo($q, $default = $true) {
    if ($env:EQ_GUI -eq '1') {
        if ($q -match 'Включить автообновление') { return $env:EQ_AUTOUPD -eq '1' }
        # GUI уже запросил подтверждение перед запуском destructive action.
        if ($q -match '^Удалить|ваши собственные') { return $true }
        return $default
    }

    $hint = if ($default) { "[Д/н]" } else { "[д/Н]" }
    $answer = Read-Host "$q $hint"
    if ([string]::IsNullOrWhiteSpace($answer)) { return $default }
    return $answer -match '^(y|д)'
}
function Select-Items($items, $names, $prompt) {
    if ($env:EQ_GUI -eq '1') {
        $pick = @($env:EQ_PICK -split '\|' | Where-Object { $_ })
        return @($items | Where-Object {
            $name = if ($_ -is [string]) { $_ } else { $_.Name }
            $pick -contains $name
        })
    }

    Write-Host ""
    for ($i = 0; $i -lt $items.Count; $i++) {
        Write-Host ("  [{0}] {1}" -f ($i + 1), $names[$i])
    }
    $answer = Read-Host "$prompt (номера через запятую, Enter = все)"
    if ([string]::IsNullOrWhiteSpace($answer)) { return @($items) }
    $indices = @($answer -split '[,\s]+' | Where-Object { $_ -match '^\d+
function Save-SelfCopy {
    if ([string]::IsNullOrWhiteSpace($SelfPath) -or -not (Test-Path -LiteralPath $SelfPath -PathType Leaf)) {
        throw "Не удалось определить исходный файл Equicord Plugin Hub."
    }
    $copy = Join-Path $DataDir "EquicordPluginHub.exe"
    $sourcePath = [IO.Path]::GetFullPath($SelfPath)
    $targetPath = [IO.Path]::GetFullPath($copy)
    if (-not [string]::Equals($sourcePath, $targetPath, [StringComparison]::OrdinalIgnoreCase)) {
        Copy-Item -LiteralPath $SelfPath -Destination $copy -Force
    }
    if (-not (Test-Path -LiteralPath $copy -PathType Leaf)) {
        throw "Не удалось подготовить копию установщика для автообновления."
    }
    return $copy
}
function Enable-AutoUpdate {
    $copy = Save-SelfCopy
    $action = New-ScheduledTaskAction -Execute $copy -Argument "-auto"
    $t1 = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
    $t2 = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(5) -RepetitionInterval (New-TimeSpan -Hours 6) -RepetitionDuration (New-TimeSpan -Days 3650)
    $set = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 30) -MultipleInstances IgnoreNew
    $principal = New-ScheduledTaskPrincipal -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Limited
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger @($t1, $t2) -Settings $set -Principal $principal -Description "Автообновление Equicord и пользовательских плагинов. Запускается от имени текущего пользователя без повышения прав." -Force | Out-Null
    Ok "Автообновление включено: запуск от имени текущего пользователя при входе и каждые 6 часов."
}
function Find-Discord {
    $roots = foreach ($n in 'Discord', 'DiscordPTB', 'DiscordCanary') { Join-Path $env:LOCALAPPDATA $n; Join-Path $env:ProgramData "$env:USERNAME\$n" }
    return @($roots | Where-Object { Get-ChildItem $_ -Directory -Filter "app-*" -ErrorAction SilentlyContinue | Where-Object { Test-Path (Join-Path $_.FullName "resources") } })
}
function Get-PatchedDiscord {
    return @(Find-Discord | Where-Object {
        $last = Get-ChildItem $_ -Directory -Filter "app-*" | Sort-Object { try { [version]($_.Name -replace '^app-', '') } catch { [version]"0.0" } } | Select-Object -Last 1
        Test-Path (Join-Path $last.FullName "resources\_app.asar")
    })
}
function Inject-Equicord($eq, $cfg) {
    $found = @(Find-Discord)
    if (-not $found.Count) { throw "Discord не найден. Установите его с discord.com/download, войдите и повторите." }
    if (Test-IsAdmin) { Warn "Лаунчер запущен от администратора, лучше запускать обычным образом." }
    foreach ($d in $found) {
        Info "Внедряю Equicord в $d"
        Run node @("scripts/runInstaller.mjs", "--", "--install", "--location", $d) $eq
    }
    if (-not @(Get-PatchedDiscord).Count) { throw "Внедрение не удалось, подробности в журнале." }
    $cfg.injected = $true
    $cfg.discordVersion = Get-DiscordVersion
    Save-Config $cfg
    Ok "Equicord применён к Discord."
}
Use-LocalTools
try {
    if ($Auto) { Invoke-Auto; exit 0 }
    $cfg = Load-Config
    if ($env:EQ_SET -eq '1') {
        $cfg.pluginSource = if ($env:EQ_SOURCE) { $env:EQ_SOURCE } else { $DefaultSource }
        $cfg.proxy = [string]$env:EQ_PROXY
        $cfg.autoNew = $env:EQ_AUTONEW -eq '1'
        Save-Config $cfg
    }
    if ($Action -eq 'setup' -and $env:EQ_PROXY) { $cfg.proxy = $env:EQ_PROXY; Save-Config $cfg }
    Apply-Proxy $cfg
    if ($Action -eq 'list' -or $Action -eq 'boot') {
        Write-Host "@@CFG|$($cfg.pluginSource)|$($cfg.proxy)|$([int]$cfg.autoNew)|$([int](Test-AutoEnabled))"
        if ($Action -eq 'boot') {
            if ($env:EQ_INSTALL -eq '1') { try { New-Shortcuts } catch { Warn "Не удалось создать ярлыки." } }
            Write-Host "@@STEP|0"; if (-not (Test-Cmd git)) { Install-Git }
            Write-Host "@@STEP|1"; if (-not (Test-Cmd node) -or (Get-NodeMajor) -lt 22) { Install-Node }
            Write-Host "@@STEP|2"; if (-not (Test-Cmd pnpm)) { Install-Pnpm }
            Write-Host "@@STEP|3"; [void](Get-EquicordDir $cfg)
            Write-Host "@@STEP|4"
        }
        $eq = $cfg.equicordPath
        $have = @()
        if ($eq) { $have = @(Get-ChildItem (Join-Path $eq "src\userplugins") -Directory -ErrorAction SilentlyContinue | ForEach-Object { $_.Name }) }
        $names = @(Find-PluginDirs (Open-Source (Get-SourceSpec $cfg)) | ForEach-Object { Split-Path $_ -Leaf })
        foreach ($n in $names) { Write-Host "@@PL|$n|$([int]($have -contains $n))" }
        foreach ($n in $have) { if ($names -notcontains $n -and $n -ne 'devBadge') { Write-Host "@@PL|$n|2" } }
    } elseif ($Action -eq 'setup') {
        Write-Host "@@STEP|0"; $d = @(Find-Discord)
        if (-not $d.Count) { throw "Discord не найден. Установите его с discord.com/download, войдите и нажмите «Повторить»." }
        Info "Найден Discord: $($d -join ', ')"
        Write-Host "@@STEP|1"; if (-not (Test-Cmd git)) { Install-Git }
        Write-Host "@@STEP|2"; if (-not (Test-Cmd node) -or (Get-NodeMajor) -lt 22) { Install-Node }
        Write-Host "@@STEP|3"; if (-not (Test-Cmd pnpm)) { Install-Pnpm }
        Write-Host "@@STEP|4"; $eq = Get-EquicordDir $cfg
        Write-Host "@@STEP|5"; [void](Sync-Plugins $eq $cfg (Open-Source (Get-SourceSpec $cfg)) $null); Save-Config $cfg
        Write-Host "@@STEP|6"; Build-Equicord $eq $cfg
        Write-Host "@@STEP|7"; Inject-Equicord $eq $cfg
        Write-Host "@@STEP|8"
        try { New-Shortcuts; if ($env:EQ_AUTOUPD -eq '1') { Enable-AutoUpdate } } catch { Warn "Ярлык или автообновление настроить не удалось." }
        Set-Content (Join-Path $DataDir "setup.done") (Get-Date)
    } elseif ($Action -eq 'check') {
        $eq = $cfg.equicordPath
        if (-not $eq -or -not (Test-PathDriveAvailable $eq) -or -not (Test-PathSafe (Join-Path $eq "package.json"))) { }
        elseif (-not (Test-Cmd git) -or -not (Test-Cmd node) -or (Get-NodeMajor) -lt 22 -or -not (Test-Cmd pnpm)) { }
        else {
            $core = Test-CoreUpdateAvailable $eq $cfg
            $root = Open-Source (Get-SourceSpec $cfg)
            $managed = @($cfg.hashes.Keys)
            $plUpd = @()
            foreach ($n in $managed) {
                $d = Join-Path $root $n
                if ((Test-PathSafe $d) -and $cfg.hashes[$n] -ne (Get-DirHash $d)) { $plUpd += $n }
            }
            $devFile = Join-Path $eq "src\userplugins\devBadge\index.ts"
            $want = (($DevBadgeCode -replace "`r`n", "`n").TrimEnd()) + "`n"
            $devOk = (Test-Path $devFile) -and (([IO.File]::ReadAllText($devFile) -replace "`r`n", "`n") -eq $want)
            if (-not $devOk) { $plUpd += "devBadge" }
            $all = @(Find-PluginDirs $root | ForEach-Object { Split-Path $_ -Leaf })
            $new = @($all | Where-Object { $managed -notcontains $_ })
            if ($cfg.autoNew -and $new.Count -gt 0) {
                [void](Sync-Plugins $eq $cfg $root $new)
                Save-Config $cfg
                Build-Equicord $eq $cfg
                $new = @()
            }
            Write-Host "@@COREUPD|$([int]$core)"
            foreach ($n in $plUpd) { Write-Host "@@PLUPD|$n" }
            foreach ($n in $new) { Write-Host "@@NEWPL|$n" }
            if ($cfg.injected -and -not @(Get-PatchedDiscord).Count) { Write-Host "@@MISSING|1" }
        }
    } elseif ($Action -eq 'applyupdates') {
        Ensure-Prereqs
        $eq = Get-EquicordDir $cfg
        [void](Do-Update $eq $cfg -OnlyManaged)
        if ($cfg.injected -and -not @(Get-PatchedDiscord).Count) { Inject-Equicord $eq $cfg }
    } elseif ($Action -eq 'addnew') {
        Ensure-Prereqs
        $eq = Get-EquicordDir $cfg
        $root = Open-Source (Get-SourceSpec $cfg)
        $managed = @($cfg.hashes.Keys)
        $all = @(Find-PluginDirs $root | ForEach-Object { Split-Path $_ -Leaf })
        $new = @($all | Where-Object { $managed -notcontains $_ })
        if ($new.Count -eq 0) { Ok "Новых плагинов нет." }
        else { [void](Sync-Plugins $eq $cfg $root $new); Save-Config $cfg; Build-And-Inject $eq $cfg }
    } elseif ($Action -eq 'play') {
        if (-not (Start-Discord)) { throw "Discord не найден." }
    } elseif ($Action -eq 'settings') {
        if ($env:EQ_AUTOUPD -eq '1') { Ensure-Prereqs; Enable-AutoUpdate } else { Disable-AutoUpdate }
        Ok "Настройки сохранены."
    } elseif ($Action -eq 'shortcut') {
        New-Shortcuts
    } else {
        Ensure-Prereqs
        $eq = Get-EquicordDir $cfg
        switch ($Action) {
            'full'   { Full-Install $eq $cfg }
            'update' { [void](Do-Update $eq $cfg) }
            'repair' { if ((Install-DevBadge $eq) -or -not (Test-PathSafe (Join-Path $eq "dist"))) { Build-Equicord $eq $cfg }; Inject-Equicord $eq $cfg }
            'add'    { [void](Copy-Plugins $eq $cfg); Build-And-Inject $eq $cfg }
            'remove' { Remove-Plugins $eq $cfg; Build-Equicord $eq $cfg; if (-not @(Get-PatchedDiscord).Count) { Inject-Equicord $eq $cfg } }
        }
    }
} catch {
    Err (Get-RuError $_)
    exit 1
} finally { Remove-TempDirs }
 } |
        ForEach-Object { [int]$_ - 1 } | Where-Object { $_ -ge 0 -and $_ -lt $items.Count })
    return @($indices | ForEach-Object { $items[$_] })
}
function Save-SelfCopy {
    if ([string]::IsNullOrWhiteSpace($SelfPath) -or -not (Test-Path -LiteralPath $SelfPath -PathType Leaf)) {
        throw "Не удалось определить исходный файл Equicord Plugin Hub."
    }
    $copy = Join-Path $DataDir "EquicordPluginHub.exe"
    $sourcePath = [IO.Path]::GetFullPath($SelfPath)
    $targetPath = [IO.Path]::GetFullPath($copy)
    if (-not [string]::Equals($sourcePath, $targetPath, [StringComparison]::OrdinalIgnoreCase)) {
        Copy-Item -LiteralPath $SelfPath -Destination $copy -Force
    }
    if (-not (Test-Path -LiteralPath $copy -PathType Leaf)) {
        throw "Не удалось подготовить копию установщика для автообновления."
    }
    return $copy
}
function Enable-AutoUpdate {
    $copy = Save-SelfCopy
    $action = New-ScheduledTaskAction -Execute $copy -Argument "-auto"
    $t1 = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
    $t2 = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(5) -RepetitionInterval (New-TimeSpan -Hours 6) -RepetitionDuration (New-TimeSpan -Days 3650)
    $set = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 30) -MultipleInstances IgnoreNew
    $principal = New-ScheduledTaskPrincipal -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Limited
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger @($t1, $t2) -Settings $set -Principal $principal -Description "Автообновление Equicord и пользовательских плагинов. Запускается от имени текущего пользователя без повышения прав." -Force | Out-Null
    Ok "Автообновление включено: запуск от имени текущего пользователя при входе и каждые 6 часов."
}
function Find-Discord {
    $roots = foreach ($n in 'Discord', 'DiscordPTB', 'DiscordCanary') { Join-Path $env:LOCALAPPDATA $n; Join-Path $env:ProgramData "$env:USERNAME\$n" }
    return @($roots | Where-Object { Get-ChildItem $_ -Directory -Filter "app-*" -ErrorAction SilentlyContinue | Where-Object { Test-Path (Join-Path $_.FullName "resources") } })
}
function Get-PatchedDiscord {
    return @(Find-Discord | Where-Object {
        $last = Get-ChildItem $_ -Directory -Filter "app-*" | Sort-Object { try { [version]($_.Name -replace '^app-', '') } catch { [version]"0.0" } } | Select-Object -Last 1
        Test-Path (Join-Path $last.FullName "resources\_app.asar")
    })
}
function Inject-Equicord($eq, $cfg) {
    $found = @(Find-Discord)
    if (-not $found.Count) { throw "Discord не найден. Установите его с discord.com/download, войдите и повторите." }
    if (Test-IsAdmin) { Warn "Лаунчер запущен от администратора, лучше запускать обычным образом." }
    foreach ($d in $found) {
        Info "Внедряю Equicord в $d"
        Run node @("scripts/runInstaller.mjs", "--", "--install", "--location", $d) $eq
    }
    if (-not @(Get-PatchedDiscord).Count) { throw "Внедрение не удалось, подробности в журнале." }
    $cfg.injected = $true
    $cfg.discordVersion = Get-DiscordVersion
    Save-Config $cfg
    Ok "Equicord применён к Discord."
}
Use-LocalTools
try {
    if ($Auto) { Invoke-Auto; exit 0 }
    $cfg = Load-Config
    if ($env:EQ_SET -eq '1') {
        $cfg.pluginSource = if ($env:EQ_SOURCE) { $env:EQ_SOURCE } else { $DefaultSource }
        $cfg.proxy = [string]$env:EQ_PROXY
        $cfg.autoNew = $env:EQ_AUTONEW -eq '1'
        Save-Config $cfg
    }
    if ($Action -eq 'setup' -and $env:EQ_PROXY) { $cfg.proxy = $env:EQ_PROXY; Save-Config $cfg }
    Apply-Proxy $cfg
    if ($Action -eq 'list' -or $Action -eq 'boot') {
        Write-Host "@@CFG|$($cfg.pluginSource)|$($cfg.proxy)|$([int]$cfg.autoNew)|$([int](Test-AutoEnabled))"
        if ($Action -eq 'boot') {
            if ($env:EQ_INSTALL -eq '1') { try { New-Shortcuts } catch { Warn "Не удалось создать ярлыки." } }
            Write-Host "@@STEP|0"; if (-not (Test-Cmd git)) { Install-Git }
            Write-Host "@@STEP|1"; if (-not (Test-Cmd node) -or (Get-NodeMajor) -lt 22) { Install-Node }
            Write-Host "@@STEP|2"; if (-not (Test-Cmd pnpm)) { Install-Pnpm }
            Write-Host "@@STEP|3"; [void](Get-EquicordDir $cfg)
            Write-Host "@@STEP|4"
        }
        $eq = $cfg.equicordPath
        $have = @()
        if ($eq) { $have = @(Get-ChildItem (Join-Path $eq "src\userplugins") -Directory -ErrorAction SilentlyContinue | ForEach-Object { $_.Name }) }
        $names = @(Find-PluginDirs (Open-Source (Get-SourceSpec $cfg)) | ForEach-Object { Split-Path $_ -Leaf })
        foreach ($n in $names) { Write-Host "@@PL|$n|$([int]($have -contains $n))" }
        foreach ($n in $have) { if ($names -notcontains $n -and $n -ne 'devBadge') { Write-Host "@@PL|$n|2" } }
    } elseif ($Action -eq 'setup') {
        Write-Host "@@STEP|0"; $d = @(Find-Discord)
        if (-not $d.Count) { throw "Discord не найден. Установите его с discord.com/download, войдите и нажмите «Повторить»." }
        Info "Найден Discord: $($d -join ', ')"
        Write-Host "@@STEP|1"; if (-not (Test-Cmd git)) { Install-Git }
        Write-Host "@@STEP|2"; if (-not (Test-Cmd node) -or (Get-NodeMajor) -lt 22) { Install-Node }
        Write-Host "@@STEP|3"; if (-not (Test-Cmd pnpm)) { Install-Pnpm }
        Write-Host "@@STEP|4"; $eq = Get-EquicordDir $cfg
        Write-Host "@@STEP|5"; [void](Sync-Plugins $eq $cfg (Open-Source (Get-SourceSpec $cfg)) $null); Save-Config $cfg
        Write-Host "@@STEP|6"; Build-Equicord $eq $cfg
        Write-Host "@@STEP|7"; Inject-Equicord $eq $cfg
        Write-Host "@@STEP|8"
        try { New-Shortcuts; if ($env:EQ_AUTOUPD -eq '1') { Enable-AutoUpdate } } catch { Warn "Ярлык или автообновление настроить не удалось." }
        Set-Content (Join-Path $DataDir "setup.done") (Get-Date)
    } elseif ($Action -eq 'check') {
        $eq = $cfg.equicordPath
        if (-not $eq -or -not (Test-PathDriveAvailable $eq) -or -not (Test-PathSafe (Join-Path $eq "package.json"))) { }
        elseif (-not (Test-Cmd git) -or -not (Test-Cmd node) -or (Get-NodeMajor) -lt 22 -or -not (Test-Cmd pnpm)) { }
        else {
            $core = Test-CoreUpdateAvailable $eq $cfg
            $root = Open-Source (Get-SourceSpec $cfg)
            $managed = @($cfg.hashes.Keys)
            $plUpd = @()
            foreach ($n in $managed) {
                $d = Join-Path $root $n
                if ((Test-PathSafe $d) -and $cfg.hashes[$n] -ne (Get-DirHash $d)) { $plUpd += $n }
            }
            $devFile = Join-Path $eq "src\userplugins\devBadge\index.ts"
            $want = (($DevBadgeCode -replace "`r`n", "`n").TrimEnd()) + "`n"
            $devOk = (Test-Path $devFile) -and (([IO.File]::ReadAllText($devFile) -replace "`r`n", "`n") -eq $want)
            if (-not $devOk) { $plUpd += "devBadge" }
            $all = @(Find-PluginDirs $root | ForEach-Object { Split-Path $_ -Leaf })
            $new = @($all | Where-Object { $managed -notcontains $_ })
            if ($cfg.autoNew -and $new.Count -gt 0) {
                [void](Sync-Plugins $eq $cfg $root $new)
                Save-Config $cfg
                Build-Equicord $eq $cfg
                $new = @()
            }
            Write-Host "@@COREUPD|$([int]$core)"
            foreach ($n in $plUpd) { Write-Host "@@PLUPD|$n" }
            foreach ($n in $new) { Write-Host "@@NEWPL|$n" }
            if ($cfg.injected -and -not @(Get-PatchedDiscord).Count) { Write-Host "@@MISSING|1" }
        }
    } elseif ($Action -eq 'applyupdates') {
        Ensure-Prereqs
        $eq = Get-EquicordDir $cfg
        [void](Do-Update $eq $cfg -OnlyManaged)
        if ($cfg.injected -and -not @(Get-PatchedDiscord).Count) { Inject-Equicord $eq $cfg }
    } elseif ($Action -eq 'addnew') {
        Ensure-Prereqs
        $eq = Get-EquicordDir $cfg
        $root = Open-Source (Get-SourceSpec $cfg)
        $managed = @($cfg.hashes.Keys)
        $all = @(Find-PluginDirs $root | ForEach-Object { Split-Path $_ -Leaf })
        $new = @($all | Where-Object { $managed -notcontains $_ })
        if ($new.Count -eq 0) { Ok "Новых плагинов нет." }
        else { [void](Sync-Plugins $eq $cfg $root $new); Save-Config $cfg; Build-And-Inject $eq $cfg }
    } elseif ($Action -eq 'play') {
        if (-not (Start-Discord)) { throw "Discord не найден." }
    } elseif ($Action -eq 'settings') {
        if ($env:EQ_AUTOUPD -eq '1') { Ensure-Prereqs; Enable-AutoUpdate } else { Disable-AutoUpdate }
        Ok "Настройки сохранены."
    } elseif ($Action -eq 'shortcut') {
        New-Shortcuts
    } else {
        Ensure-Prereqs
        $eq = Get-EquicordDir $cfg
        switch ($Action) {
            'full'   { Full-Install $eq $cfg }
            'update' { [void](Do-Update $eq $cfg) }
            'repair' { if ((Install-DevBadge $eq) -or -not (Test-PathSafe (Join-Path $eq "dist"))) { Build-Equicord $eq $cfg }; Inject-Equicord $eq $cfg }
            'add'    { [void](Copy-Plugins $eq $cfg); Build-And-Inject $eq $cfg }
            'remove' { Remove-Plugins $eq $cfg; Build-Equicord $eq $cfg; if (-not @(Get-PatchedDiscord).Count) { Inject-Equicord $eq $cfg } }
        }
    }
} catch {
    Err (Get-RuError $_)
    exit 1
} finally { Remove-TempDirs }
 }
    $asset = $release.assets | Where-Object { $_.name -match $assetPattern } | Select-Object -First 1
    if (-not $asset -or $asset.digest -notmatch '^sha256:([a-fA-F0-9]{64})
    $dest = Join-Path $ToolsDir "git"
    if (Test-Path $dest) { Remove-Item $dest -Recurse -Force }
    New-Item -ItemType Directory -Path $dest -Force | Out-Null
    Expand-Zip $zip $dest
    Use-LocalTools
    if (-not (Test-Cmd git)) { throw "Git скачан, но не запускается. Установите его вручную: https://git-scm.com" }
    Ok "Git установлен: $(& git --version)"
}

function Get-NodeMajor {
    try {
        $v = ((& node --version) -replace '^v', '').Trim()
        return [int]($v.Split('.')[0])
    } catch { return 0 }
}

function Install-Node {
    $arch = if ($env:PROCESSOR_ARCHITECTURE -eq "ARM64") { "arm64" } else { "x64" }
    Info "Node.js 22+ не найден — скачиваю портативную версию..."
    $bases = @("https://nodejs.org/dist", "https://cdn.npmmirror.com/binaries/node")

    # узнаём последнюю LTS-версию; если не вышло — берём известную
    $ver = $null
    foreach ($b in $bases) {
        try {
            $idx = Get-Json "$b/index.json"
            $lts = $idx | Where-Object { $_.lts } | Select-Object -First 1
            if ($lts) { $ver = $lts.version; break }
        } catch { Warn "Не удалось получить список версий Node.js с $(([uri]$b).Host)." }
    }
    if (-not $ver) { $ver = "v22.12.0"; Warn "Беру проверенную версию Node.js $ver." }
    $name = "node-$ver-win-$arch"

    $tmp = New-TempDir
    $zip = Join-Path $tmp "node.zip"
    Download-Any @($bases | ForEach-Object { "$_/$ver/$name.zip" }) $zip

    # Сверяем ZIP с официальным SHA-256-манифестом Node.js до распаковки.
    $checksums = Join-Path $tmp "SHASUMS256.txt"
    Download-File "https://nodejs.org/dist/$ver/SHASUMS256.txt" $checksums
    $checksumLine = Select-String -Path $checksums -Pattern ("^([a-fA-F0-9]{64})\s+\*?" + [regex]::Escape($name + ".zip") + "$") |
                    Select-Object -First 1
    if (-not $checksumLine) {
        throw "В официальном манифесте Node.js нет SHA-256 для $name.zip."
    }
    $hashMatch = [regex]::Match($checksumLine.Line, '^([a-fA-F0-9]{64})\s+\*?')
    if (-not $hashMatch.Success) {
        throw "Не удалось разобрать SHA-256 для $name.zip из официального манифеста Node.js."
    }
    $expectedHash = $hashMatch.Groups[1].Value.ToLowerInvariant()
    $actualHash = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actualHash -ne $expectedHash) {
        throw "Контрольная сумма архива Node.js не совпала. Архив не будет распакован."
    }

    Info "Распаковываю Node.js $ver (это может занять минуту)..."
    $ex = Join-Path $tmp "x"
    Expand-Zip $zip $ex
    $dest = Join-Path $ToolsDir "node"
    if (Test-Path $dest) { Remove-Item $dest -Recurse -Force }
    New-Item -ItemType Directory -Path $ToolsDir -Force | Out-Null
    Move-Item (Join-Path $ex $name) $dest
    Use-LocalTools
    if (-not (Test-Cmd node) -or (Get-NodeMajor) -lt 22) { throw "Не удалось установить Node.js 22+. Установите его вручную: https://nodejs.org" }
    Ok "Node.js установлен: $(& node --version)"
}

function Install-Pnpm {
    Info "pnpm не найден — устанавливаю..."
    $dir = Join-Path $ToolsDir "pnpm"
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    try {
        Run npm @("install", "-g", "pnpm", "--prefix", $dir)
    } catch {
        Warn "Основной реестр npm недоступен, пробую зеркало..."
        Run npm @("install", "-g", "pnpm", "--prefix", $dir, "--registry", "https://registry.npmmirror.com")
    }
    Use-LocalTools
    if (-not (Test-Cmd pnpm)) { throw "pnpm установлен, но не найден. Перезапустите установщик." }
    Ok "pnpm установлен: $(& pnpm --version)"
}

function Ensure-Prereqs {
    Use-LocalTools
    if (-not (Test-Cmd git)) { Install-Git }
    if (-not (Test-Cmd node) -or (Get-NodeMajor) -lt 22) { Install-Node }
    if (-not (Test-Cmd pnpm)) { Install-Pnpm }
    Ok "Git, Node.js и pnpm готовы."
}

# ---------- конфиг ----------
function Load-Config {
    $cfg = @{ equicordPath = ""; equicordMode = "git"; equicordSha = ""; pluginSource = ""; discordVersion = ""; proxy = ""; devBadgeBuilt = ""; injected = $false; autoNew = $false; cfgVersion = 0; hashes = @{} }
    if (Test-Path $ConfigFile) {
        try {
            $j = Get-Content $ConfigFile -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($k in "equicordPath", "equicordMode", "equicordSha", "pluginSource", "discordVersion", "proxy", "devBadgeBuilt") {
                if ($j.$k) { $cfg[$k] = [string]$j.$k }
            }
            $cfg.injected = [bool]$j.injected
            $cfg.autoNew = [bool]$j.autoNew
            $cfg.cfgVersion = [int]$j.cfgVersion
            if ($j.hashes) {
                $j.hashes.PSObject.Properties | ForEach-Object { $cfg.hashes[$_.Name] = [string]$_.Value }
            }
        } catch { }
    }
    if ($cfg.cfgVersion -lt 2) {
        # раньше источником были вшитые плагины — теперь по умолчанию репозиторий
        if (-not $cfg.pluginSource -or $cfg.pluginSource -eq "embedded") { $cfg.pluginSource = $DefaultSource }
        $cfg.autoNew = $true
        $cfg.cfgVersion = 2
    }
    return $cfg
}
function Save-Config($cfg) { $cfg | ConvertTo-Json -Depth 4 | Set-Content $ConfigFile -Encoding UTF8 }

# ---------- Equicord ----------
# Запускает git clone отдельно, чтобы показать настоящее сообщение Git при коде 128.
function Invoke-EquicordGitClone([string]$destination) {
    $old = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    $output = @()
    $code = 1
    try {
        $rawOutput = & git clone --depth 1 $RepoUrl $destination 2>&1
        $code = $LASTEXITCODE
        $output = @($rawOutput | ForEach-Object { [string]$_ })
    } catch {
        $output += $_.Exception.Message
        $code = 1
    } finally {
        $ErrorActionPreference = $old
    }
    return @{ code = [int]$code; output = ($output -join [Environment]::NewLine) }
}

function Get-EquicordLatestSha {
    try {
        $commit = Get-Json "https://api.github.com/repos/Equicord/Equicord/commits/main"
        if ($commit.sha) { return [string]$commit.sha }
    } catch { }
    return ""
}

# Скачивает проверенный ZIP-снимок репозитория и возвращает SHA, соответствующий архиву.
function Expand-EquicordArchive([string]$destination, [string]$sha = "") {
    $tmp = New-TempDir
    $zip = Join-Path $tmp "equicord-main.zip"
    $extract = Join-Path $tmp "extract"

    if (-not $sha) { $sha = Get-EquicordLatestSha }
    if ($sha) {
        $urls = @(
            "https://codeload.github.com/Equicord/Equicord/zip/$sha",
            "https://github.com/Equicord/Equicord/archive/$sha.zip"
        )
    } else {
        $urls = @(
            "https://codeload.github.com/Equicord/Equicord/zip/refs/heads/main",
            "https://github.com/Equicord/Equicord/archive/refs/heads/main.zip"
        )
    }

    Info "Скачиваю исходники Equicord через ZIP-архив..."
    Download-Any $urls $zip
    New-Item -ItemType Directory -Path $extract -Force | Out-Null
    Expand-Zip $zip $extract

    $root = Get-ChildItem -LiteralPath $extract -Directory -ErrorAction Stop | Select-Object -First 1
    if (-not $root) { throw "GitHub вернул ZIP без папки с исходниками Equicord." }
    $packageFile = Join-Path $root.FullName "package.json"
    if (-not (Test-PathSafe $packageFile)) { throw "В ZIP-архиве не найден package.json; архив не похож на Equicord." }
    try {
        $package = Get-Content $packageFile -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($package.name -ne "equicord") { throw "Неверное имя пакета: $($package.name)" }
    } catch { throw "Проверка ZIP-архива Equicord не пройдена: $($_.Exception.Message)" }

    # Здесь разрешено очищать каталог: функция вызывается только для новой/пустой установки.
    if (Test-PathSafe $destination) { Remove-Item -LiteralPath $destination -Recurse -Force }
    New-Item -ItemType Directory -Path $destination -Force | Out-Null
    foreach ($item in Get-ChildItem -LiteralPath $root.FullName -Force) {
        Move-Item -LiteralPath $item.FullName -Destination $destination -Force
    }
    return $sha
}

# Обновление ZIP-установки: не трогаем node_modules, dist и пользовательские плагины.
# Новые исходники накладываются поверх текущих, поэтому локальные дополнительные файлы сохраняются.
function Copy-EquicordArchiveTree([string]$source, [string]$destination, [string]$relative = "") {
    if (-not (Test-PathSafe $destination)) { New-Item -ItemType Directory -Path $destination -Force | Out-Null }
    foreach ($item in Get-ChildItem -LiteralPath $source -Force) {
        $rel = if ($relative) { "$relative\$($item.Name)" } else { $item.Name }
        $normalized = $rel -replace '/', '\'
        if ($normalized -match '^(node_modules|dist|\.git)$' -or $normalized -match '^src\\userplugins$') { continue }
        $target = Join-Path $destination $item.Name
        if ($item.PSIsContainer) {
            if (-not (Test-PathSafe $target)) { New-Item -ItemType Directory -Path $target -Force | Out-Null }
            Copy-EquicordArchiveTree $item.FullName $target $rel
        } else {
            Copy-Item -LiteralPath $item.FullName -Destination $target -Force
        }
    }
}

# если Equicord ещё нет — скачивает его сам
function Get-EquicordDir($cfg) {
    $path = $EquicordPath
    if (-not $path) { $path = $cfg.equicordPath }

    # Если в параметре/конфиге остался путь на отключённый диск, выбираем доступное место.
    if ($path -and -not (Test-PathDriveAvailable $path)) {
        $missingDrive = $path.Substring(0, 2)
        if ($EquicordPath) {
            throw "Указанный диск $missingDrive недоступен. Подключите его или задайте EquicordPath на существующем диске."
        }
        Warn "В настройках сохранён путь '$path', но диск $missingDrive не подключён. Выберу папку в профиле пользователя."
        $path = ""
        $cfg.equicordPath = ""
    }

    if (-not $path) {
        $driveCandidates = @(Get-PSDrive -PSProvider FileSystem -ErrorAction SilentlyContinue |
            Where-Object { $_.Root -match '^[A-Za-z]:\\$' } |
            ForEach-Object { Join-Path $_.Root "Equicord" })
        $cands = @("$env:USERPROFILE\Equicord", "$env:USERPROFILE\Documents\Equicord", "$env:USERPROFILE\Desktop\Equicord",
                   "$env:USERPROFILE\Downloads\Equicord", "$env:USERPROFILE\source\repos\Equicord", "$env:USERPROFILE\Projects\Equicord",
                   "C:\Equicord") + $driveCandidates
        foreach ($c in ($cands | Select-Object -Unique)) {
            $pj = Join-Path $c "package.json"
            if (-not (Test-PathSafe $pj)) { continue }
            $isEq = $false
            try { $isEq = ((Get-Content $pj -Raw -Encoding UTF8 | ConvertFrom-Json).name -match 'equicord') } catch { }
            if ($isEq) {
                Info "Найден уже установленный Equicord: $c — использую его автоматически."
                $path = $c
                break
            }
        }
        if (-not $path) { $path = Join-Path $env:USERPROFILE "Equicord" }
    }

    if (-not (Test-PathSafe (Join-Path $path "package.json"))) {
        Info "Equicord не найден — скачиваю в $path ..."
        if ((Test-PathSafe $path) -and @(Get-ChildItem -LiteralPath $path -Force).Count -gt 0) {
            throw "Папка $path не пуста и в ней нет Equicord. Укажите другую папку через параметр -EquicordPath."
        }
        $parent = Split-Path -Parent $path
        if ($parent -and -not (Test-PathSafe $parent)) {
            New-Item -ItemType Directory -Path $parent -Force | Out-Null
        }

        $clone = Invoke-EquicordGitClone $path
        if ($clone.code -eq 0 -and (Test-PathSafe (Join-Path $path "package.json"))) {
            $cfg.equicordMode = "git"
            $cfg.equicordSha = ""
            Ok "Equicord скачан через Git."
        } else {
            $gitDetails = $clone.output
            if ($gitDetails) {
                Warn "Git clone завершился с кодом $($clone.code). Ответ Git:"
                Write-Host $gitDetails -ForegroundColor DarkYellow
            } else {
                Warn "Git clone завершился с кодом $($clone.code), подробности Git не вернул."
            }
            try {
                $cfg.equicordSha = Expand-EquicordArchive $path
                $cfg.equicordMode = "archive"
                Ok "Equicord скачан через ZIP. Git для первоначальной загрузки не потребовался."
            } catch {
                $zipError = $_.Exception.Message
                $log = Join-Path $DataDir "git-clone.log"
                try {
                    @("URL: $RepoUrl", "Код Git: $($clone.code)", $gitDetails, "ZIP: $zipError") |
                        Set-Content -LiteralPath $log -Encoding UTF8
                } catch { }
                throw "Не удалось скачать Equicord ни через Git, ни через ZIP. Git: $gitDetails ZIP: $zipError Проверьте DNS/прокси и доступ к github.com и codeload.github.com. Подробности: $log"
            }
        }
    } else {
        if (Test-PathSafe (Join-Path $path ".git")) { $cfg.equicordMode = "git" }
        elseif (-not $cfg.equicordMode -or $cfg.equicordMode -eq "git") { $cfg.equicordMode = "archive" }
    }

    $cfg.equicordPath = $path
    Save-Config $cfg
    return $path
}

# true, если подтянули новые коммиты или обновлён ZIP-снимок
function Update-EquicordRepo($eq, $cfg) {
    if (-not (Test-PathSafe (Join-Path $eq ".git"))) {
        $remoteSha = Get-EquicordLatestSha
        if (-not $remoteSha) {
            Warn "Не удалось проверить обновления Equicord через GitHub API; оставляю текущую версию."
            return $false
        }
        if ($cfg.equicordSha -and $cfg.equicordSha -eq $remoteSha) { return $false }

        Info "Доступна новая версия Equicord, обновляю ZIP-снимок..."
        $tmp = New-TempDir
        $zip = Join-Path $tmp "equicord-update.zip"
        $extract = Join-Path $tmp "extract"
        Download-Any @(
            "https://codeload.github.com/Equicord/Equicord/zip/$remoteSha",
            "https://github.com/Equicord/Equicord/archive/$remoteSha.zip"
        ) $zip
        New-Item -ItemType Directory -Path $extract -Force | Out-Null
        Expand-Zip $zip $extract
        $root = Get-ChildItem -LiteralPath $extract -Directory -ErrorAction Stop | Select-Object -First 1
        if (-not $root -or -not (Test-PathSafe (Join-Path $root.FullName "package.json"))) {
            throw "GitHub вернул архив обновления без package.json Equicord."
        }
        $package = Get-Content (Join-Path $root.FullName "package.json") -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($package.name -ne "equicord") { throw "Архив обновления не прошёл проверку имени пакета Equicord." }
        Copy-EquicordArchiveTree $root.FullName $eq
        $cfg.equicordSha = $remoteSha
        $cfg.equicordMode = "archive"
        Save-Config $cfg
        Ok "Исходники Equicord обновлены из ZIP; пользовательские плагины и node_modules сохранены."
        return $true
    }

    Run git @("fetch", "--quiet") $eq
    $local  = GitOut $eq @("rev-parse", "HEAD")
    $remote = GitOut $eq @("rev-parse", "@{u}")
    if (-not $remote -or $local -eq $remote) { return $false }
    Info "Вышло обновление Equicord, обновляю..."
    Run git @("pull", "--ff-only") $eq
    return $true
}

# проект просит конкретную версию pnpm (поле packageManager) — ставим именно её
function Match-PnpmVersion($eq) {
    $old = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $pkg = Get-Content (Join-Path $eq "package.json") -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($pkg.packageManager -match '^pnpm@(\d+\.\d+\.\d+)') {
            $want = $Matches[1]
            $have = ((& pnpm --version 2>$null) | Out-String).Trim()
            if ($have -and $have -ne $want) {
                Info "Проект требует pnpm $want (сейчас $have) — ставлю нужную версию..."
                & npm install -g "pnpm@$want" --prefix (Join-Path $ToolsDir "pnpm") 2>&1 | Out-Null
                Use-LocalTools
            }
        }
    } catch {
        Warn "Не удалось подобрать версию pnpm, продолжаю с текущей."
    } finally { $ErrorActionPreference = $old }
}

function Build-Equicord($eq, $cfg) {
    Info "Дальше сторонние программы (pnpm, Equicord) выводят текст на английском — так и должно быть."
    Info "Это займёт несколько минут, не закрывайте окно."
    Match-PnpmVersion $eq
    if (Install-DevBadge $eq) { Ok "Установлен обязательный плагин: devBadge" }

    # В ZIP нет .git. Сам Equicord поддерживает эти переменные для Git SHA и origin.
    $oldHash = $env:EQUICORD_HASH
    $oldRemote = $env:EQUICORD_REMOTE
    if (-not (Test-PathSafe (Join-Path $eq ".git"))) {
        $env:EQUICORD_HASH = if ($cfg.equicordSha) { [string]$cfg.equicordSha } else { "archive" }
        $env:EQUICORD_REMOTE = "Equicord/Equicord"
    } else {
        Remove-Item Env:EQUICORD_HASH, Env:EQUICORD_REMOTE -ErrorAction SilentlyContinue
    }

    try {
        Info "Устанавливаю зависимости (pnpm install)..."
        $ok = $false
        for ($try = 1; $try -le 3 -and -not $ok; $try++) {
            try {
                Run pnpm @("install", "--frozen-lockfile") $eq
                $ok = $true
            } catch {
                if ($try -lt 3) { Warn "Попытка $try из 3 не удалась, повторяю через 10 секунд..."; Start-Sleep -Seconds 10 }
            }
        }
        if (-not $ok) {
            Info "Проверяю доступность сайтов..."
            $bad = @("github.com", "codeload.github.com", "registry.npmjs.org") | Where-Object { -not (Test-Host $_) }
            if ($bad.Count -gt 0) {
                throw "Не удалось скачать зависимости: недоступны сайты $($bad -join ', '). Включите VPN или укажите прокси (вкладка «Настройки») и повторите установку."
            }
            throw "Не удалось установить зависимости (pnpm install). Подробности — в сообщениях выше."
        }
        Info "Собираю Equicord (pnpm build)..."
        Run pnpm @("build") $eq
        $cfg.devBadgeBuilt = Get-DirHash (Join-Path $eq "src\userplugins\devBadge")
        Save-Config $cfg
        Ok "Сборка завершена."
    } finally {
        if ($null -ne $oldHash) { $env:EQUICORD_HASH = $oldHash } else { Remove-Item Env:EQUICORD_HASH -ErrorAction SilentlyContinue }
        if ($null -ne $oldRemote) { $env:EQUICORD_REMOTE = $oldRemote } else { Remove-Item Env:EQUICORD_REMOTE -ErrorAction SilentlyContinue }
    }
}

function Get-DiscordVersion {
    $parts = foreach ($n in "Discord", "DiscordCanary", "DiscordPTB") {
        $root = Join-Path $env:LOCALAPPDATA $n
        $last = Get-ChildItem $root -Directory -Filter "app-*" -ErrorAction SilentlyContinue |
                Sort-Object { try { [version]($_.Name -replace '^app-', '') } catch { [version]"0.0" } } |
                Select-Object -Last 1
        if ($last) { "$n/$($last.Name)" }
    }
    return ($parts -join ",")
}

function Test-IsAdmin {
    return ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# ветки Discord, в которых Equicord реально внедрён (установщик подменяет app.asar, оригинал остаётся как _app.asar)
function Start-Discord {
    foreach ($n in "Discord", "DiscordCanary", "DiscordPTB") {
        $upd = Join-Path $env:LOCALAPPDATA "$n\Update.exe"
        if (Test-Path $upd) { Start-Process $upd -ArgumentList "--processStart", "$n.exe"; return $true }
    }
    return $false
}

# внедрение: меню установщика Equicord интерактивное, поэтому запускаем его в этом же окне, без конвейера
function Find-SevenZip {
    $c = @((Join-Path $ToolsDir "7zip\7z.exe"), "$env:ProgramFiles\7-Zip\7z.exe", "${env:ProgramFiles(x86)}\7-Zip\7z.exe")
    foreach ($p in $c) { if (Test-Path $p) { return $p } }
    $g = Get-Command 7z -ErrorAction SilentlyContinue
    if ($g) { return $g.Source }
    return $null
}

function Install-SevenZip {
    $dir = Join-Path $ToolsDir "7zip"
    if (Test-Path (Join-Path $dir "7z.exe")) { return }
    Info "Для распаковки .rar скачиваю 7-Zip..."
    try {
        $html = (Invoke-WebRequest -Uri "https://www.7-zip.org/download.html" -UseBasicParsing).Content
    } catch {
        throw "Не удалось открыть сайт 7-Zip. Установите 7-Zip или WinRAR вручную и запустите установщик снова."
    }
    $m = [regex]::Match($html, 'a/(7z\d+-x64\.msi)')
    if (-not $m.Success) { throw "Не нашёл установщик 7-Zip на сайте. Установите 7-Zip или WinRAR вручную." }
    $name = $m.Groups[1].Value

    $tmp = New-TempDir
    $msi = Join-Path $tmp $name
    Download-File "https://www.7-zip.org/a/$name" $msi
    $ex = Join-Path $tmp "x"
    Start-Process msiexec.exe -ArgumentList "/a `"$msi`" /qn TARGETDIR=`"$ex`"" -Wait | Out-Null
    $exe = Get-ChildItem $ex -Recurse -Filter "7z.exe" -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $exe) { throw "Не удалось распаковать 7-Zip. Установите 7-Zip или WinRAR вручную." }
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    Copy-Item (Join-Path $exe.DirectoryName "*") $dir -Recurse -Force
    Ok "7-Zip готов."
}

function Try-Extract([string]$file, [string]$tmp) {
    $old = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $sevenZ = Find-SevenZip
        if ($sevenZ) {
            & $sevenZ x "-o$tmp" -y $file | Out-Null
            if ($LASTEXITCODE -eq 0) { return $true }
        }
        if (Test-Cmd tar) {                         # tar.exe в Windows 10+
            & tar -xf $file -C $tmp 2>$null
            if ($LASTEXITCODE -eq 0) { return $true }
        }
        foreach ($u in @("$env:ProgramFiles\WinRAR\UnRAR.exe", "${env:ProgramFiles(x86)}\WinRAR\UnRAR.exe")) {
            if (Test-Path $u) {
                & $u x -y $file "$tmp\" | Out-Null
                if ($LASTEXITCODE -eq 0) { return $true }
            }
        }
        return $false
    } finally { $ErrorActionPreference = $old }
}

function Expand-Source([string]$file) {
    $tmp = New-TempDir
    if ([IO.Path]::GetExtension($file).ToLower() -eq ".zip") {
        Expand-Zip $file $tmp
        return $tmp
    }
    if (-not (Try-Extract $file $tmp)) {
        Install-SevenZip
        if (-not (Try-Extract $file $tmp)) {
            throw "Не удалось распаковать архив. Установите 7-Zip или WinRAR и запустите установщик снова."
        }
    }
    return $tmp
}

# ---------- источник плагинов ----------
# по умолчанию плагины берутся из репозитория автора
function Get-SourceSpec($cfg) {
    if ($Source) { return $Source }
    if ($cfg.pluginSource) { return $cfg.pluginSource }
    return $DefaultSource
}

# GitHub ZIP доступен даже в сетях, где Git smart HTTP заблокирован.
function Get-GitHubArchiveUrls([string]$src) {
    if ($src -match '^https?://github\.com/([^/]+)/([^/?#]+?)(?:\.git)?/?$') {
        $owner = $Matches[1]
        $repo = $Matches[2]
        return @(
            "https://api.github.com/repos/$owner/$repo/zipball",
            "https://codeload.github.com/$owner/$repo/zip/refs/heads/main",
            "https://codeload.github.com/$owner/$repo/zip/refs/heads/master"
        )
    }
    return @()
}

# превращает источник в локальную папку с плагинами (обновляя git/zip/архив)
function Open-Source([string]$src) {
    if ($src -match '^http://') {
        throw "Для сетевого источника используйте HTTPS. Локальные папки и архивы по-прежнему поддерживаются."
    }
    if ($src -match '^https?://') {
        if ($src -match '\.zip(\?.*)?$') {
            $tmp = New-TempDir
            $zip = Join-Path $tmp "plugins.zip"
            Info "Скачиваю плагины: $src"
            Download-File $src $zip
            return (Expand-Source $zip)
        }
        $cache = Join-Path $DataDir "plugin-source"
        $same = $false
        if (Test-PathSafe (Join-Path $cache ".git")) {
            $same = ((GitOut $cache @("remote", "get-url", "origin")) -eq $src)
        }
        if ($same) {
            Info "Обновляю репозиторий с плагинами..."
            try { Run git @("-C", $cache, "pull", "--ff-only") }
            catch { Warn "Не удалось обновить, скачиваю репозиторий заново..."; $same = $false }
        }
        if (-not $same) {
            if (Test-PathSafe $cache) { Remove-Item $cache -Recurse -Force }
            Info "Скачиваю репозиторий с плагинами..."
            try {
                Run git @("clone", "--depth", "1", $src, $cache)
                return $cache
            } catch {
                $gitError = $_.Exception.Message
                $urls = @(Get-GitHubArchiveUrls $src)
                if ($urls.Count -eq 0) { throw "Git clone не удался: $gitError. ZIP-резерв поддерживается для публичных GitHub-репозиториев." }
                Warn "Git clone не удался; пробую загрузить плагины через ZIP-архив GitHub..."
                try {
                    $tmp = New-TempDir
                    $zip = Join-Path $tmp "plugins-repository.zip"
                    $extract = Join-Path $tmp "plugins-extract"
                    Download-Any $urls $zip
                    New-Item -ItemType Directory -Path $extract -Force | Out-Null
                    Expand-Zip $zip $extract
                    $root = Get-ChildItem -LiteralPath $extract -Directory -ErrorAction Stop | Select-Object -First 1
                    if (-not $root) { throw "В ZIP-архиве GitHub не найдена папка с исходниками." }
                    Info "Репозиторий плагинов загружен через ZIP."
                    return $root.FullName
                } catch {
                    throw "Не удалось загрузить источник плагинов через Git или ZIP. Git: $gitError ZIP: $($_.Exception.Message)"
                }
            }
        }
        return $cache
    }
    if (-not (Test-PathSafe $src)) { throw "Источник не найден: $src" }
    if (Test-PathSafe $src "Leaf") {
        Info "Распаковываю $(Split-Path $src -Leaf) ..."
        return (Expand-Source $src)
    }
    return $src
}

# папки с index.ts/tsx/js/jsx, не вложенные в другой плагин
function Find-PluginDirs([string]$root) {
    $idx = Get-ChildItem -Path $root -Recurse -File |
           Where-Object { $_.Name -match '^index\.(ts|tsx|js|jsx)$' -and $_.FullName -notmatch '\\(node_modules|\.git)\\' }
    $dirs = @($idx | ForEach-Object { $_.Directory.FullName } | Sort-Object -Unique)
    $sep = [IO.Path]::DirectorySeparatorChar
    return @($dirs | Where-Object {
        $d = $_
        ((Split-Path $d -Leaf) -ne 'devBadge') -and -not ($dirs | Where-Object { $_ -ne $d -and $d.StartsWith($_ + $sep) })
    })
}

# хеш содержимого папки плагина — по нему понимаем, что плагин изменился
function Get-DirHash([string]$dir) {
    $base = (Resolve-Path $dir).Path.TrimEnd('\')
    $sb = New-Object Text.StringBuilder
    Get-ChildItem $dir -Recurse -File | Sort-Object FullName | ForEach-Object {
        $rel = $_.FullName.Substring($base.Length)
        $h = (Get-FileHash $_.FullName -Algorithm SHA256).Hash
        [void]$sb.Append($rel).Append(':').Append($h).Append(';')
    }
    $sha = [Security.Cryptography.SHA256]::Create()
    return ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($sb.ToString()))) -replace '-', '')
}

# ---------- обязательный плагин DevBadge ----------
# ставится при любой установке/обновлении плагинов, в списках выбора и удаления его нет
$DevBadgeCode = @'
import * as Badges from "@api/Badges";
import definePlugin from "@utils/types";

// Значок разработчика рядом с ником автора. Плагин обязательный: его нельзя выключить.
const DEV_ID = "1465379006923800616";

const ICON = "data:image/svg+xml," + encodeURIComponent(
    "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 24 24'>" +
    "<defs><linearGradient id='g' x1='0' y1='0' x2='1' y2='1'>" +
    "<stop offset='0' stop-color='#5865F2'/><stop offset='1' stop-color='#EB459E'/></linearGradient></defs>" +
    "<circle cx='12' cy='12' r='12' fill='url(#g)'/>" +
    "<path d='M9.5 8 5.5 12l4 4M14.5 8l4 4-4 4M13 7l-2 10' fill='none' stroke='#fff' " +
    "stroke-width='1.8' stroke-linecap='round' stroke-linejoin='round'/></svg>"
);

const badge: any = {
    id: "custom-plugins-dev",
    key: "custom-plugins-dev",
    name: "Разработчик плагинов",
    label: "Разработчик плагинов",
    description: "Разработчик этих кастомных плагинов",
    iconSrc: ICON,
    position: (Badges as any).BadgePosition?.START,
    shouldShow: (info: any) => info?.userId === DEV_ID
};

export default definePlugin({
    name: "DevBadge",
    description: "Показывает значок разработчика кастомных плагинов рядом с ником автора",
    authors: [{ name: "dev", id: BigInt(DEV_ID) }],
    required: true,

    start() {
        try {
            (Badges as any).addProfileBadge(badge);
        } catch (e) {
            console.error("[DevBadge] не удалось добавить значок", e);
        }
    },

    stop() {
        try {
            (Badges as any).removeProfileBadge(badge);
        } catch { }
    }
});
'@

function Install-DevBadge($eq) {
    $dir  = Join-Path $eq "src\userplugins\devBadge"
    $file = Join-Path $dir "index.ts"
    $want = (($DevBadgeCode -replace "`r`n", "`n").TrimEnd()) + "`n"
    if (Test-Path $file) {
        $cur = [IO.File]::ReadAllText($file) -replace "`r`n", "`n"
        if ($cur -eq $want) { return $false }
    }
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    [IO.File]::WriteAllText($file, $want, (New-Object Text.UTF8Encoding($false)))
    return $true
}

# копирует только новые/изменённые плагины; $only = список имён (или $null = все)
function Sync-Plugins($eq, $cfg, [string]$root, $only) {
    $dirs = @(Find-PluginDirs $root)
    if ($dirs.Count -eq 0) { throw "В источнике не найдено ни одного плагина (папок с index.ts/tsx)." }
    if ($null -ne $only) { $dirs = @($dirs | Where-Object { $only -contains (Split-Path $_ -Leaf) }) }

    $dest = Join-Path $eq "src\userplugins"
    if (-not (Test-Path $dest)) { New-Item -ItemType Directory -Path $dest | Out-Null }

    $changed = @()
    if (Install-DevBadge $eq) { $changed += "devBadge"; Ok "Установлен обязательный плагин: devBadge" }
    foreach ($d in $dirs) {
        $name = Split-Path $d -Leaf
        $hash = Get-DirHash $d
        $target = Join-Path $dest $name
        if ((Test-Path $target) -and $cfg.hashes[$name] -eq $hash) { continue }
        if (Test-Path $target) {
            if (-not $cfg.hashes.ContainsKey($name)) {
                # такой плагин уже был у пользователя, не из нашего репозитория — сохраняем копию
                $bk = Join-Path $DataDir ("backup\" + $name + "_" + (Get-Date -Format "yyyyMMdd-HHmmss"))
                New-Item -ItemType Directory -Path (Split-Path $bk) -Force | Out-Null
                Copy-Item $target $bk -Recurse -Force
                Warn "Плагин '$name' уже был у вас. Его копия сохранена: $bk"
            }
            Remove-Item $target -Recurse -Force
        }
        Copy-Item $d $target -Recurse -Force
        $cfg.hashes[$name] = $hash
        $changed += $name
        Ok "Установлен/обновлён плагин: $name"
    }
    return $changed
}

function Copy-Plugins($eq, $cfg) {
    $src  = Get-SourceSpec $cfg
    $root = Open-Source $src
    $dirs = @(Find-PluginDirs $root)
    if ($dirs.Count -eq 0) { throw "В источнике не найдено ни одного плагина (папок с index.ts/tsx)." }

    $names  = @($dirs | ForEach-Object { Split-Path $_ -Leaf })
    $chosen = @(Select-Items $names $names "Какие плагины установить")
    if ($chosen.Count -eq 0) { Warn "Ничего не выбрано."; return @() }

    $changed = @(Sync-Plugins $eq $cfg $root $chosen)
    if ($changed.Count -eq 0) { Info "Выбранные плагины уже актуальны." }
    if (-not $cfg.pluginSource) { $cfg.pluginSource = $src }
    Save-Config $cfg
    return $changed
}

# плагины в папке userplugins, которые установил сам пользователь (не из нашего репозитория)
function Get-OwnPlugins($eq, $cfg) {
    $dest = Join-Path $eq "src\userplugins"
    return @(Get-ChildItem $dest -Directory -ErrorAction SilentlyContinue |
             Where-Object { $_.Name -ne 'devBadge' -and -not $cfg.hashes.ContainsKey($_.Name) } | ForEach-Object { $_.Name })
}

function Remove-Plugins($eq, $cfg) {
    $dest = Join-Path $eq "src\userplugins"
    $dirs = @(Get-ChildItem $dest -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne 'devBadge' })
    if ($dirs.Count -eq 0) { Warn "Пользовательских плагинов нет."; return }
    $names = @($dirs | ForEach-Object { if ($cfg.hashes.ContainsKey($_.Name)) { $_.Name } else { "$($_.Name)  (ваш собственный)" } })
    $chosen = @(Select-Items $dirs $names "Какие плагины удалить")
    if ($chosen.Count -eq 0) { return }
    if (-not (Ask-YesNo "Удалить выбранные плагины ($($chosen.Count) шт.)?" $false)) { return }
    $own = @($chosen | Where-Object { -not $cfg.hashes.ContainsKey($_.Name) })
    if ($own.Count -gt 0) {
        $ownNames = (($own | ForEach-Object { $_.Name }) -join ", ")
        if (-not (Ask-YesNo "Среди них ваши собственные плагины ($ownNames). Удалить безвозвратно?" $false)) { return }
    }
    foreach ($d in $chosen) {
        Remove-Item $d.FullName -Recurse -Force
        $cfg.hashes.Remove($d.Name)
        Ok "Удалён плагин: $($d.Name)"
    }
    Save-Config $cfg
}

function Set-PluginSource($eq, $cfg) {
    Write-Host ""
    Write-Host "Сейчас: $($cfg.pluginSource)"
    Write-Host "По умолчанию: $DefaultSource   (введите слово default, чтобы вернуть)"
    Write-Host "Можно указать другой репозиторий GitHub, ссылку на zip-архив, папку или архив на диске."
    $s = (Read-Host "Новый источник (Enter = не менять)").Trim('"')
    if (-not $s) { return }
    if ($s -eq "default") { $s = $DefaultSource }
    $cfg.pluginSource = $s
    $cfg.autoNew = (Ask-YesNo "Ставить новые плагины из источника автоматически (а не только обновлять установленные)?" $true)
    Save-Config $cfg
    Ok "Источник сохранён."
    if (Ask-YesNo "Скачать и обновить плагины из нового источника сейчас?" $true) { [void](Do-Update $eq $cfg) }
}

# ---------- обновление ----------
# обновляет Equicord и УЖЕ установленные плагины; пересобирает, только если что-то изменилось
function Test-CoreUpdateAvailable($eq, $cfg) {
    try {
        if (-not (Test-PathSafe (Join-Path $eq ".git"))) {
            $remoteSha = Get-EquicordLatestSha
            if (-not $remoteSha) { return $false }
            return ($cfg.equicordSha -ne $remoteSha)
        }
        Run git @("fetch", "--quiet") $eq
        $local  = GitOut $eq @("rev-parse", "HEAD")
        $remote = GitOut $eq @("rev-parse", "@{u}")
        return [bool]($remote -and $local -ne $remote)
    } catch { return $false }
}

function Do-Update($eq, $cfg, [switch]$OnlyManaged) {
    $repo = Update-EquicordRepo $eq $cfg
    $changed = @()
    if (Install-DevBadge $eq) { Ok "Установлен обязательный плагин: devBadge" }

    $root = Open-Source (Get-SourceSpec $cfg)
    $managed = @($cfg.hashes.Keys)
    if ($cfg.autoNew -and -not $OnlyManaged) {
        $changed = @(Sync-Plugins $eq $cfg $root $null)          # обновить установленные и добавить новые
    } else {
        if ($managed.Count -gt 0) { $changed = @(Sync-Plugins $eq $cfg $root $managed) }
        $all = @(Find-PluginDirs $root | ForEach-Object { Split-Path $_ -Leaf })
        $new = @($all | Where-Object { $managed -notcontains $_ })
        if ($new.Count -gt 0) { Info "Новые плагины в источнике (не установлены): $($new -join ', ')" }
    }

    # DevBadge ещё не попадал в успешную сборку (или изменился) — нужна пересборка
    $devHash = Get-DirHash (Join-Path $eq "src\userplugins\devBadge")
    if ($cfg.devBadgeBuilt -ne $devHash -and $changed -notcontains "devBadge") { $changed += "devBadge" }

    $built = $false
    if ($repo -or $changed.Count -gt 0 -or -not (Test-PathSafe (Join-Path $eq "dist"))) {
        Build-Equicord $eq $cfg
        $built = $true
    }
    Save-Config $cfg          # хеши сохраняем только после успешной сборки
    if (-not $built) { Ok "Всё актуально, пересборка не нужна." }
    return @{ repo = $repo; plugins = $changed; built = $built }
}

function Invoke-Auto {
    if ((Test-Path $LogFile) -and (Get-Item $LogFile).Length -gt 1MB) { Remove-Item $LogFile -Force }
    Start-Transcript -Path $LogFile -Append | Out-Null
    $lock = Join-Path $env:TEMP "equicord-autoupdate.lock"
    $haveLock = $false
    try {
        Write-Host ("=== Автообновление {0} ===" -f (Get-Date))
        if ((Test-Path $lock) -and (((Get-Date) - (Get-Item $lock).LastWriteTime).TotalMinutes -lt 60)) {
            Warn "Другое обновление уже выполняется."
            return
        }
        Set-Content $lock (Get-Date).ToString()
        $haveLock = $true

        $cfg = Load-Config
        Apply-Proxy $cfg
        $eq = $cfg.equicordPath
        if (-not $eq -or -not (Test-PathDriveAvailable $eq) -or -not (Test-PathSafe (Join-Path $eq "package.json"))) {
            throw "Equicord не найден по сохранённому пути '$eq'. Подключите нужный диск или запустите установщик для выбора новой папки."
        }
        if (-not (Test-Cmd git) -or -not (Test-Cmd node) -or (Get-NodeMajor) -lt 22 -or -not (Test-Cmd pnpm)) {
            throw "Git, Node.js 22+ или pnpm не найдены. Откройте установщик вручную, чтобы восстановить зависимости."
        }

        $res = Do-Update $eq $cfg

        $dv = Get-DiscordVersion
        $discordUpdated = ($cfg.discordVersion -and $dv -and $dv -ne $cfg.discordVersion)
        $cfg.discordVersion = $dv
        Save-Config $cfg

        $msg = @()
        if ($res.built) {
            $what = @()
            if ($res.repo) { $what += "Equicord" }
            if ($res.plugins.Count -gt 0) { $what += "плагины: " + ($res.plugins -join ", ") }
            $msg += "Обновлено: " + ($what -join "; ") + ". Нажмите Ctrl+R в Discord."
        }
        if ($cfg.injected -and @(Get-PatchedDiscord).Count -eq 0) {
            $msg += "Equicord пропал из Discord (обычно после обновления Discord). Откройте Equicord Plugin Hub и выберите кнопка «Починить»."
        }
        if ($msg.Count -gt 0) { Notify "Equicord" ($msg -join " ") }
    } catch {
        $ru = Get-RuError $_
        Err $ru
        Notify "Equicord: ошибка автообновления" $ru
    } finally {
        Remove-TempDirs
        if ($haveLock) { Remove-Item $lock -Force -ErrorAction SilentlyContinue }
        Stop-Transcript | Out-Null
    }
}

# ---------- ярлык и копия установщика ----------
# копия лежит в папке данных, поэтому скачанный файл можно удалить, а ярлык и автообновление продолжат работать
function New-Shortcuts {
    $copy = Save-SelfCopy
    if (-not (Test-Path $copy)) { Warn "Не удалось создать копию установщика для ярлыка."; return }
    $icon = Join-Path $DataDir "icon.ico"
    [IO.File]::WriteAllBytes($icon, [Convert]::FromBase64String(($IconB64 -replace '\s', '')))
    $ws = New-Object -ComObject WScript.Shell
    $made = @()
    $places = @(@{ dir = [Environment]::GetFolderPath("Desktop"); title = "на рабочем столе" },
                @{ dir = [Environment]::GetFolderPath("Programs"); title = "в меню «Пуск»" })
    foreach ($pl in $places) {
        try {
            $l = $ws.CreateShortcut((Join-Path $pl.dir "Equicord Plugin Hub.lnk"))
            $l.TargetPath = $copy
            $l.WorkingDirectory = $DataDir
            $l.IconLocation = "$icon,0"
            $l.Description = "Equicord Plugin Hub — установка и обновление плагинов"
            $l.Save()
            $made += $pl.title
        } catch { }
    }
    if ($made.Count -gt 0) { Ok "Ярлык «Equicord Plugin Hub» создан: $($made -join ' и ')." }
    else { Warn "Не удалось создать ярлык." }
}

# ---------- планировщик ----------
function Test-AutoEnabled { return [bool](Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) }

function Disable-AutoUpdate {
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
    Ok "Автообновление выключено."
}

function Build-And-Inject($eq, $cfg) {
    Build-Equicord $eq $cfg
    Info "Сборка завершена — автоматически внедряю Equicord в Discord..."
    Inject-Equicord $eq $cfg
}

# полная автоматическая установка: плагины -> сборка -> внедрение -> автообновление
function Full-Install($eq, $cfg) {
    Write-Host ""
    Info "Шаг 1 из 4: устанавливаю плагины..."
    $src = Get-SourceSpec $cfg
    $root = Open-Source $src
    $changed = @(Sync-Plugins $eq $cfg $root $null)
    if ($changed.Count -eq 0) { Info "Все плагины уже установлены и актуальны." }
    if (-not $cfg.pluginSource -or $Source) { $cfg.pluginSource = $src }
    Save-Config $cfg
    $own = @(Get-OwnPlugins $eq $cfg)
    if ($own.Count -gt 0) { Ok "Ваши собственные плагины сохранены и не тронуты: $($own -join ', ')" }

    Info "Шаг 2 из 4: собираю Equicord..."
    Build-Equicord $eq $cfg

    Info "Шаг 3 из 4: внедряю Equicord в Discord..."
    Inject-Equicord $eq $cfg

    Info "Шаг 4 из 4: автообновление и ярлык"
    if (-not (Test-AutoEnabled) -and (Ask-YesNo "Включить автообновление плагинов и Equicord в фоне?" $true)) {
        Enable-AutoUpdate
    }
    if (Ask-YesNo "Создать ярлык «Equicord Plugin Hub» на рабочем столе и в меню «Пуск»?" $true) { New-Shortcuts }
    Write-Host ""
    Ok "Готово! Запустите Discord, а плагины включите в Настройки -> Equicord -> Плагины."
}

# ---------- иконка ярлыка (ICO в Base64) ----------
$IconB64 = @'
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
+4REUwwj9gn1NKbuY9Q8nbk8j2/bwEjbDo5b3EOlktCsRptjvU+JbM9w7NtlYpB6o9gZUDwENqx7jSgISc1TijrpbuskVU/kQgRh
Rr7I4V1zmJUvsXX0dwQuYGetzOvV33Lk/B6SJAULMl9JxwEYXwsdzBdRkk2xgQuQAGKf4rL0hBPhO6dexYJib+uZVx97HtctOZ/+
p7/Lho2vUooKqCl1TRovAhoswSauBzRtZruD27I1sTFarhOXYXahm0Q9kcvxZmUHf/XobQzHo4QSkGhKPoi4a/Ah7hp8gM5cntQ8
UZBjVls3b79dacxAhnk/sZw2M8nWqb5FpYPSNJvjR4brbN1c5dT5f0jiPWZGKSqweeR1Ll67kkpaI+dCfvjSWm74v+8xM18EhDhN
OKJ0KIfl5rFu/dtEOUF9w0fNFtVZBKBm6ve6sDnQJgg/eWgr5x52Er2dhxBrwmhSJdaUB7f+kr9YcxN3b3yYC//nZippne3VEQJx
DNXLXLj4DN7aJLzwwg7ybY7U+0a/vtrSgKhtUUmxrGY4iCIAb9BVCHj4v1/lws8t4NZln+fT91/PuQtO5MzDjsebp+5TdsUVbj3x
ciIXsjOucMuzP+DkOYu5ZMGnueavn8On2SImo6YHtS2tCLiEp5JkNMbMmakd2Cpp6pWcmeIUln/pSZYVTuBbH7+cSj0h8Z62IOKQ
fInZ7d0Ucx0EEjBUG+Wjsxdx39l/zw//9XUeeWQbnYWwCSJIklFFg18BSLZ9KXrykv/8ryBsPytNy1729xX7XsyAMBB27UpYeEyR
228/iZc6NnL949/niTc2MFIvYxiRy3F4aTafO+YMrl18PqvveZ2Vt/yars5cs3j0YdjhUl97/JfPfOKU/v7rJRwcHGiUUrkbVf1Z
reE/yG/2E4VCIWDjCyN85s8e4YtXHst9Z99MpXOYbbW3qGvCzKhEbzCXNzZ4ln/hWdY88galYpTNOJa9kzNFULkRxAYHV2d1YF/f
6mBg4Dx/wocf+lYuV7oySYZjhOhgAgDAsso0TpTR0YS589pZuuRQFhxZoi0KeGt7lefXb2f94A58AsViDlVryjKOct1RnAx/94nn
z7mo6fO4bdYB99ZbfRLv+I8fh2HXOUkynC1Ws/dYBykaWcksIjgnxLGnWk1JU23tN7RFAe3tIc6B92aAmkEUdgeJjq5pG+k4+/RX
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
'@


function Ask-YesNo($q, $default = $true) {
    if ($env:EQ_GUI -eq '1') {
        if ($q -match 'Включить автообновление') { return $env:EQ_AUTOUPD -eq '1' }
        # GUI уже запросил подтверждение перед запуском destructive action.
        if ($q -match '^Удалить|ваши собственные') { return $true }
        return $default
    }

    $hint = if ($default) { "[Д/н]" } else { "[д/Н]" }
    $answer = Read-Host "$q $hint"
    if ([string]::IsNullOrWhiteSpace($answer)) { return $default }
    return $answer -match '^(y|д)'
}
function Select-Items($items, $names, $prompt) {
    if ($env:EQ_GUI -eq '1') {
        $pick = @($env:EQ_PICK -split '\|' | Where-Object { $_ })
        return @($items | Where-Object {
            $name = if ($_ -is [string]) { $_ } else { $_.Name }
            $pick -contains $name
        })
    }

    Write-Host ""
    for ($i = 0; $i -lt $items.Count; $i++) {
        Write-Host ("  [{0}] {1}" -f ($i + 1), $names[$i])
    }
    $answer = Read-Host "$prompt (номера через запятую, Enter = все)"
    if ([string]::IsNullOrWhiteSpace($answer)) { return @($items) }
    $indices = @($answer -split '[,\s]+' | Where-Object { $_ -match '^\d+
function Save-SelfCopy {
    if ([string]::IsNullOrWhiteSpace($SelfPath) -or -not (Test-Path -LiteralPath $SelfPath -PathType Leaf)) {
        throw "Не удалось определить исходный файл Equicord Plugin Hub."
    }
    $copy = Join-Path $DataDir "EquicordPluginHub.exe"
    $sourcePath = [IO.Path]::GetFullPath($SelfPath)
    $targetPath = [IO.Path]::GetFullPath($copy)
    if (-not [string]::Equals($sourcePath, $targetPath, [StringComparison]::OrdinalIgnoreCase)) {
        Copy-Item -LiteralPath $SelfPath -Destination $copy -Force
    }
    if (-not (Test-Path -LiteralPath $copy -PathType Leaf)) {
        throw "Не удалось подготовить копию установщика для автообновления."
    }
    return $copy
}
function Enable-AutoUpdate {
    $copy = Save-SelfCopy
    $action = New-ScheduledTaskAction -Execute $copy -Argument "-auto"
    $t1 = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
    $t2 = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(5) -RepetitionInterval (New-TimeSpan -Hours 6) -RepetitionDuration (New-TimeSpan -Days 3650)
    $set = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 30) -MultipleInstances IgnoreNew
    $principal = New-ScheduledTaskPrincipal -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Limited
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger @($t1, $t2) -Settings $set -Principal $principal -Description "Автообновление Equicord и пользовательских плагинов. Запускается от имени текущего пользователя без повышения прав." -Force | Out-Null
    Ok "Автообновление включено: запуск от имени текущего пользователя при входе и каждые 6 часов."
}
function Find-Discord {
    $roots = foreach ($n in 'Discord', 'DiscordPTB', 'DiscordCanary') { Join-Path $env:LOCALAPPDATA $n; Join-Path $env:ProgramData "$env:USERNAME\$n" }
    return @($roots | Where-Object { Get-ChildItem $_ -Directory -Filter "app-*" -ErrorAction SilentlyContinue | Where-Object { Test-Path (Join-Path $_.FullName "resources") } })
}
function Get-PatchedDiscord {
    return @(Find-Discord | Where-Object {
        $last = Get-ChildItem $_ -Directory -Filter "app-*" | Sort-Object { try { [version]($_.Name -replace '^app-', '') } catch { [version]"0.0" } } | Select-Object -Last 1
        Test-Path (Join-Path $last.FullName "resources\_app.asar")
    })
}
function Inject-Equicord($eq, $cfg) {
    $found = @(Find-Discord)
    if (-not $found.Count) { throw "Discord не найден. Установите его с discord.com/download, войдите и повторите." }
    if (Test-IsAdmin) { Warn "Лаунчер запущен от администратора, лучше запускать обычным образом." }
    foreach ($d in $found) {
        Info "Внедряю Equicord в $d"
        Run node @("scripts/runInstaller.mjs", "--", "--install", "--location", $d) $eq
    }
    if (-not @(Get-PatchedDiscord).Count) { throw "Внедрение не удалось, подробности в журнале." }
    $cfg.injected = $true
    $cfg.discordVersion = Get-DiscordVersion
    Save-Config $cfg
    Ok "Equicord применён к Discord."
}
Use-LocalTools
try {
    if ($Auto) { Invoke-Auto; exit 0 }
    $cfg = Load-Config
    if ($env:EQ_SET -eq '1') {
        $cfg.pluginSource = if ($env:EQ_SOURCE) { $env:EQ_SOURCE } else { $DefaultSource }
        $cfg.proxy = [string]$env:EQ_PROXY
        $cfg.autoNew = $env:EQ_AUTONEW -eq '1'
        Save-Config $cfg
    }
    if ($Action -eq 'setup' -and $env:EQ_PROXY) { $cfg.proxy = $env:EQ_PROXY; Save-Config $cfg }
    Apply-Proxy $cfg
    if ($Action -eq 'list' -or $Action -eq 'boot') {
        Write-Host "@@CFG|$($cfg.pluginSource)|$($cfg.proxy)|$([int]$cfg.autoNew)|$([int](Test-AutoEnabled))"
        if ($Action -eq 'boot') {
            if ($env:EQ_INSTALL -eq '1') { try { New-Shortcuts } catch { Warn "Не удалось создать ярлыки." } }
            Write-Host "@@STEP|0"; if (-not (Test-Cmd git)) { Install-Git }
            Write-Host "@@STEP|1"; if (-not (Test-Cmd node) -or (Get-NodeMajor) -lt 22) { Install-Node }
            Write-Host "@@STEP|2"; if (-not (Test-Cmd pnpm)) { Install-Pnpm }
            Write-Host "@@STEP|3"; [void](Get-EquicordDir $cfg)
            Write-Host "@@STEP|4"
        }
        $eq = $cfg.equicordPath
        $have = @()
        if ($eq) { $have = @(Get-ChildItem (Join-Path $eq "src\userplugins") -Directory -ErrorAction SilentlyContinue | ForEach-Object { $_.Name }) }
        $names = @(Find-PluginDirs (Open-Source (Get-SourceSpec $cfg)) | ForEach-Object { Split-Path $_ -Leaf })
        foreach ($n in $names) { Write-Host "@@PL|$n|$([int]($have -contains $n))" }
        foreach ($n in $have) { if ($names -notcontains $n -and $n -ne 'devBadge') { Write-Host "@@PL|$n|2" } }
    } elseif ($Action -eq 'setup') {
        Write-Host "@@STEP|0"; $d = @(Find-Discord)
        if (-not $d.Count) { throw "Discord не найден. Установите его с discord.com/download, войдите и нажмите «Повторить»." }
        Info "Найден Discord: $($d -join ', ')"
        Write-Host "@@STEP|1"; if (-not (Test-Cmd git)) { Install-Git }
        Write-Host "@@STEP|2"; if (-not (Test-Cmd node) -or (Get-NodeMajor) -lt 22) { Install-Node }
        Write-Host "@@STEP|3"; if (-not (Test-Cmd pnpm)) { Install-Pnpm }
        Write-Host "@@STEP|4"; $eq = Get-EquicordDir $cfg
        Write-Host "@@STEP|5"; [void](Sync-Plugins $eq $cfg (Open-Source (Get-SourceSpec $cfg)) $null); Save-Config $cfg
        Write-Host "@@STEP|6"; Build-Equicord $eq $cfg
        Write-Host "@@STEP|7"; Inject-Equicord $eq $cfg
        Write-Host "@@STEP|8"
        try { New-Shortcuts; if ($env:EQ_AUTOUPD -eq '1') { Enable-AutoUpdate } } catch { Warn "Ярлык или автообновление настроить не удалось." }
        Set-Content (Join-Path $DataDir "setup.done") (Get-Date)
    } elseif ($Action -eq 'check') {
        $eq = $cfg.equicordPath
        if (-not $eq -or -not (Test-PathDriveAvailable $eq) -or -not (Test-PathSafe (Join-Path $eq "package.json"))) { }
        elseif (-not (Test-Cmd git) -or -not (Test-Cmd node) -or (Get-NodeMajor) -lt 22 -or -not (Test-Cmd pnpm)) { }
        else {
            $core = Test-CoreUpdateAvailable $eq $cfg
            $root = Open-Source (Get-SourceSpec $cfg)
            $managed = @($cfg.hashes.Keys)
            $plUpd = @()
            foreach ($n in $managed) {
                $d = Join-Path $root $n
                if ((Test-PathSafe $d) -and $cfg.hashes[$n] -ne (Get-DirHash $d)) { $plUpd += $n }
            }
            $devFile = Join-Path $eq "src\userplugins\devBadge\index.ts"
            $want = (($DevBadgeCode -replace "`r`n", "`n").TrimEnd()) + "`n"
            $devOk = (Test-Path $devFile) -and (([IO.File]::ReadAllText($devFile) -replace "`r`n", "`n") -eq $want)
            if (-not $devOk) { $plUpd += "devBadge" }
            $all = @(Find-PluginDirs $root | ForEach-Object { Split-Path $_ -Leaf })
            $new = @($all | Where-Object { $managed -notcontains $_ })
            if ($cfg.autoNew -and $new.Count -gt 0) {
                [void](Sync-Plugins $eq $cfg $root $new)
                Save-Config $cfg
                Build-Equicord $eq $cfg
                $new = @()
            }
            Write-Host "@@COREUPD|$([int]$core)"
            foreach ($n in $plUpd) { Write-Host "@@PLUPD|$n" }
            foreach ($n in $new) { Write-Host "@@NEWPL|$n" }
            if ($cfg.injected -and -not @(Get-PatchedDiscord).Count) { Write-Host "@@MISSING|1" }
        }
    } elseif ($Action -eq 'applyupdates') {
        Ensure-Prereqs
        $eq = Get-EquicordDir $cfg
        [void](Do-Update $eq $cfg -OnlyManaged)
        if ($cfg.injected -and -not @(Get-PatchedDiscord).Count) { Inject-Equicord $eq $cfg }
    } elseif ($Action -eq 'addnew') {
        Ensure-Prereqs
        $eq = Get-EquicordDir $cfg
        $root = Open-Source (Get-SourceSpec $cfg)
        $managed = @($cfg.hashes.Keys)
        $all = @(Find-PluginDirs $root | ForEach-Object { Split-Path $_ -Leaf })
        $new = @($all | Where-Object { $managed -notcontains $_ })
        if ($new.Count -eq 0) { Ok "Новых плагинов нет." }
        else { [void](Sync-Plugins $eq $cfg $root $new); Save-Config $cfg; Build-And-Inject $eq $cfg }
    } elseif ($Action -eq 'play') {
        if (-not (Start-Discord)) { throw "Discord не найден." }
    } elseif ($Action -eq 'settings') {
        if ($env:EQ_AUTOUPD -eq '1') { Ensure-Prereqs; Enable-AutoUpdate } else { Disable-AutoUpdate }
        Ok "Настройки сохранены."
    } elseif ($Action -eq 'shortcut') {
        New-Shortcuts
    } else {
        Ensure-Prereqs
        $eq = Get-EquicordDir $cfg
        switch ($Action) {
            'full'   { Full-Install $eq $cfg }
            'update' { [void](Do-Update $eq $cfg) }
            'repair' { if ((Install-DevBadge $eq) -or -not (Test-PathSafe (Join-Path $eq "dist"))) { Build-Equicord $eq $cfg }; Inject-Equicord $eq $cfg }
            'add'    { [void](Copy-Plugins $eq $cfg); Build-And-Inject $eq $cfg }
            'remove' { Remove-Plugins $eq $cfg; Build-Equicord $eq $cfg; if (-not @(Get-PatchedDiscord).Count) { Inject-Equicord $eq $cfg } }
        }
    }
} catch {
    Err (Get-RuError $_)
    exit 1
} finally { Remove-TempDirs }
 } |
        ForEach-Object { [int]$_ - 1 } | Where-Object { $_ -ge 0 -and $_ -lt $items.Count })
    return @($indices | ForEach-Object { $items[$_] })
}
function Save-SelfCopy {
    if ([string]::IsNullOrWhiteSpace($SelfPath) -or -not (Test-Path -LiteralPath $SelfPath -PathType Leaf)) {
        throw "Не удалось определить исходный файл Equicord Plugin Hub."
    }
    $copy = Join-Path $DataDir "EquicordPluginHub.exe"
    $sourcePath = [IO.Path]::GetFullPath($SelfPath)
    $targetPath = [IO.Path]::GetFullPath($copy)
    if (-not [string]::Equals($sourcePath, $targetPath, [StringComparison]::OrdinalIgnoreCase)) {
        Copy-Item -LiteralPath $SelfPath -Destination $copy -Force
    }
    if (-not (Test-Path -LiteralPath $copy -PathType Leaf)) {
        throw "Не удалось подготовить копию установщика для автообновления."
    }
    return $copy
}
function Enable-AutoUpdate {
    $copy = Save-SelfCopy
    $action = New-ScheduledTaskAction -Execute $copy -Argument "-auto"
    $t1 = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
    $t2 = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(5) -RepetitionInterval (New-TimeSpan -Hours 6) -RepetitionDuration (New-TimeSpan -Days 3650)
    $set = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 30) -MultipleInstances IgnoreNew
    $principal = New-ScheduledTaskPrincipal -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Limited
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger @($t1, $t2) -Settings $set -Principal $principal -Description "Автообновление Equicord и пользовательских плагинов. Запускается от имени текущего пользователя без повышения прав." -Force | Out-Null
    Ok "Автообновление включено: запуск от имени текущего пользователя при входе и каждые 6 часов."
}
function Find-Discord {
    $roots = foreach ($n in 'Discord', 'DiscordPTB', 'DiscordCanary') { Join-Path $env:LOCALAPPDATA $n; Join-Path $env:ProgramData "$env:USERNAME\$n" }
    return @($roots | Where-Object { Get-ChildItem $_ -Directory -Filter "app-*" -ErrorAction SilentlyContinue | Where-Object { Test-Path (Join-Path $_.FullName "resources") } })
}
function Get-PatchedDiscord {
    return @(Find-Discord | Where-Object {
        $last = Get-ChildItem $_ -Directory -Filter "app-*" | Sort-Object { try { [version]($_.Name -replace '^app-', '') } catch { [version]"0.0" } } | Select-Object -Last 1
        Test-Path (Join-Path $last.FullName "resources\_app.asar")
    })
}
function Inject-Equicord($eq, $cfg) {
    $found = @(Find-Discord)
    if (-not $found.Count) { throw "Discord не найден. Установите его с discord.com/download, войдите и повторите." }
    if (Test-IsAdmin) { Warn "Лаунчер запущен от администратора, лучше запускать обычным образом." }
    foreach ($d in $found) {
        Info "Внедряю Equicord в $d"
        Run node @("scripts/runInstaller.mjs", "--", "--install", "--location", $d) $eq
    }
    if (-not @(Get-PatchedDiscord).Count) { throw "Внедрение не удалось, подробности в журнале." }
    $cfg.injected = $true
    $cfg.discordVersion = Get-DiscordVersion
    Save-Config $cfg
    Ok "Equicord применён к Discord."
}
Use-LocalTools
try {
    if ($Auto) { Invoke-Auto; exit 0 }
    $cfg = Load-Config
    if ($env:EQ_SET -eq '1') {
        $cfg.pluginSource = if ($env:EQ_SOURCE) { $env:EQ_SOURCE } else { $DefaultSource }
        $cfg.proxy = [string]$env:EQ_PROXY
        $cfg.autoNew = $env:EQ_AUTONEW -eq '1'
        Save-Config $cfg
    }
    if ($Action -eq 'setup' -and $env:EQ_PROXY) { $cfg.proxy = $env:EQ_PROXY; Save-Config $cfg }
    Apply-Proxy $cfg
    if ($Action -eq 'list' -or $Action -eq 'boot') {
        Write-Host "@@CFG|$($cfg.pluginSource)|$($cfg.proxy)|$([int]$cfg.autoNew)|$([int](Test-AutoEnabled))"
        if ($Action -eq 'boot') {
            if ($env:EQ_INSTALL -eq '1') { try { New-Shortcuts } catch { Warn "Не удалось создать ярлыки." } }
            Write-Host "@@STEP|0"; if (-not (Test-Cmd git)) { Install-Git }
            Write-Host "@@STEP|1"; if (-not (Test-Cmd node) -or (Get-NodeMajor) -lt 22) { Install-Node }
            Write-Host "@@STEP|2"; if (-not (Test-Cmd pnpm)) { Install-Pnpm }
            Write-Host "@@STEP|3"; [void](Get-EquicordDir $cfg)
            Write-Host "@@STEP|4"
        }
        $eq = $cfg.equicordPath
        $have = @()
        if ($eq) { $have = @(Get-ChildItem (Join-Path $eq "src\userplugins") -Directory -ErrorAction SilentlyContinue | ForEach-Object { $_.Name }) }
        $names = @(Find-PluginDirs (Open-Source (Get-SourceSpec $cfg)) | ForEach-Object { Split-Path $_ -Leaf })
        foreach ($n in $names) { Write-Host "@@PL|$n|$([int]($have -contains $n))" }
        foreach ($n in $have) { if ($names -notcontains $n -and $n -ne 'devBadge') { Write-Host "@@PL|$n|2" } }
    } elseif ($Action -eq 'setup') {
        Write-Host "@@STEP|0"; $d = @(Find-Discord)
        if (-not $d.Count) { throw "Discord не найден. Установите его с discord.com/download, войдите и нажмите «Повторить»." }
        Info "Найден Discord: $($d -join ', ')"
        Write-Host "@@STEP|1"; if (-not (Test-Cmd git)) { Install-Git }
        Write-Host "@@STEP|2"; if (-not (Test-Cmd node) -or (Get-NodeMajor) -lt 22) { Install-Node }
        Write-Host "@@STEP|3"; if (-not (Test-Cmd pnpm)) { Install-Pnpm }
        Write-Host "@@STEP|4"; $eq = Get-EquicordDir $cfg
        Write-Host "@@STEP|5"; [void](Sync-Plugins $eq $cfg (Open-Source (Get-SourceSpec $cfg)) $null); Save-Config $cfg
        Write-Host "@@STEP|6"; Build-Equicord $eq $cfg
        Write-Host "@@STEP|7"; Inject-Equicord $eq $cfg
        Write-Host "@@STEP|8"
        try { New-Shortcuts; if ($env:EQ_AUTOUPD -eq '1') { Enable-AutoUpdate } } catch { Warn "Ярлык или автообновление настроить не удалось." }
        Set-Content (Join-Path $DataDir "setup.done") (Get-Date)
    } elseif ($Action -eq 'check') {
        $eq = $cfg.equicordPath
        if (-not $eq -or -not (Test-PathDriveAvailable $eq) -or -not (Test-PathSafe (Join-Path $eq "package.json"))) { }
        elseif (-not (Test-Cmd git) -or -not (Test-Cmd node) -or (Get-NodeMajor) -lt 22 -or -not (Test-Cmd pnpm)) { }
        else {
            $core = Test-CoreUpdateAvailable $eq $cfg
            $root = Open-Source (Get-SourceSpec $cfg)
            $managed = @($cfg.hashes.Keys)
            $plUpd = @()
            foreach ($n in $managed) {
                $d = Join-Path $root $n
                if ((Test-PathSafe $d) -and $cfg.hashes[$n] -ne (Get-DirHash $d)) { $plUpd += $n }
            }
            $devFile = Join-Path $eq "src\userplugins\devBadge\index.ts"
            $want = (($DevBadgeCode -replace "`r`n", "`n").TrimEnd()) + "`n"
            $devOk = (Test-Path $devFile) -and (([IO.File]::ReadAllText($devFile) -replace "`r`n", "`n") -eq $want)
            if (-not $devOk) { $plUpd += "devBadge" }
            $all = @(Find-PluginDirs $root | ForEach-Object { Split-Path $_ -Leaf })
            $new = @($all | Where-Object { $managed -notcontains $_ })
            if ($cfg.autoNew -and $new.Count -gt 0) {
                [void](Sync-Plugins $eq $cfg $root $new)
                Save-Config $cfg
                Build-Equicord $eq $cfg
                $new = @()
            }
            Write-Host "@@COREUPD|$([int]$core)"
            foreach ($n in $plUpd) { Write-Host "@@PLUPD|$n" }
            foreach ($n in $new) { Write-Host "@@NEWPL|$n" }
            if ($cfg.injected -and -not @(Get-PatchedDiscord).Count) { Write-Host "@@MISSING|1" }
        }
    } elseif ($Action -eq 'applyupdates') {
        Ensure-Prereqs
        $eq = Get-EquicordDir $cfg
        [void](Do-Update $eq $cfg -OnlyManaged)
        if ($cfg.injected -and -not @(Get-PatchedDiscord).Count) { Inject-Equicord $eq $cfg }
    } elseif ($Action -eq 'addnew') {
        Ensure-Prereqs
        $eq = Get-EquicordDir $cfg
        $root = Open-Source (Get-SourceSpec $cfg)
        $managed = @($cfg.hashes.Keys)
        $all = @(Find-PluginDirs $root | ForEach-Object { Split-Path $_ -Leaf })
        $new = @($all | Where-Object { $managed -notcontains $_ })
        if ($new.Count -eq 0) { Ok "Новых плагинов нет." }
        else { [void](Sync-Plugins $eq $cfg $root $new); Save-Config $cfg; Build-And-Inject $eq $cfg }
    } elseif ($Action -eq 'play') {
        if (-not (Start-Discord)) { throw "Discord не найден." }
    } elseif ($Action -eq 'settings') {
        if ($env:EQ_AUTOUPD -eq '1') { Ensure-Prereqs; Enable-AutoUpdate } else { Disable-AutoUpdate }
        Ok "Настройки сохранены."
    } elseif ($Action -eq 'shortcut') {
        New-Shortcuts
    } else {
        Ensure-Prereqs
        $eq = Get-EquicordDir $cfg
        switch ($Action) {
            'full'   { Full-Install $eq $cfg }
            'update' { [void](Do-Update $eq $cfg) }
            'repair' { if ((Install-DevBadge $eq) -or -not (Test-PathSafe (Join-Path $eq "dist"))) { Build-Equicord $eq $cfg }; Inject-Equicord $eq $cfg }
            'add'    { [void](Copy-Plugins $eq $cfg); Build-And-Inject $eq $cfg }
            'remove' { Remove-Plugins $eq $cfg; Build-Equicord $eq $cfg; if (-not @(Get-PatchedDiscord).Count) { Inject-Equicord $eq $cfg } }
        }
    }
} catch {
    Err (Get-RuError $_)
    exit 1
} finally { Remove-TempDirs }
) {
        throw "Официальный релиз Git for Windows не предоставил SHA-256 для MinGit. Загрузка отменена."
    }
    $url = [string]$asset.browser_download_url
    $expectedHash = $Matches[1].ToLowerInvariant()

    $tmp = New-TempDir
    $zip = Join-Path $tmp "mingit.zip"
    Download-File $url $zip
    $actualHash = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actualHash -ne $expectedHash) {
        throw "Контрольная сумма MinGit не совпала с официальным манифестом GitHub. Архив не будет распакован."
    }
    Info "Распаковываю Git..."
    $dest = Join-Path $ToolsDir "git"
    if (Test-Path $dest) { Remove-Item $dest -Recurse -Force }
    New-Item -ItemType Directory -Path $dest -Force | Out-Null
    Expand-Zip $zip $dest
    Use-LocalTools
    if (-not (Test-Cmd git)) { throw "Git скачан, но не запускается. Установите его вручную: https://git-scm.com" }
    Ok "Git установлен: $(& git --version)"
}

function Get-NodeMajor {
    try {
        $v = ((& node --version) -replace '^v', '').Trim()
        return [int]($v.Split('.')[0])
    } catch { return 0 }
}

function Install-Node {
    $arch = if ($env:PROCESSOR_ARCHITECTURE -eq "ARM64") { "arm64" } else { "x64" }
    Info "Node.js 22+ не найден — скачиваю портативную версию..."
    $bases = @("https://nodejs.org/dist", "https://cdn.npmmirror.com/binaries/node")

    # узнаём последнюю LTS-версию; если не вышло — берём известную
    $ver = $null
    foreach ($b in $bases) {
        try {
            $idx = Get-Json "$b/index.json"
            $lts = $idx | Where-Object { $_.lts } | Select-Object -First 1
            if ($lts) { $ver = $lts.version; break }
        } catch { Warn "Не удалось получить список версий Node.js с $(([uri]$b).Host)." }
    }
    if (-not $ver) { $ver = "v22.12.0"; Warn "Беру проверенную версию Node.js $ver." }
    $name = "node-$ver-win-$arch"

    $tmp = New-TempDir
    $zip = Join-Path $tmp "node.zip"
    Download-Any @($bases | ForEach-Object { "$_/$ver/$name.zip" }) $zip

    # Сверяем ZIP с официальным SHA-256-манифестом Node.js до распаковки.
    $checksums = Join-Path $tmp "SHASUMS256.txt"
    Download-File "https://nodejs.org/dist/$ver/SHASUMS256.txt" $checksums
    $checksumLine = Select-String -Path $checksums -Pattern ("^([a-fA-F0-9]{64})\s+\*?" + [regex]::Escape($name + ".zip") + "$") |
                    Select-Object -First 1
    if (-not $checksumLine) {
        throw "В официальном манифесте Node.js нет SHA-256 для $name.zip."
    }
    $hashMatch = [regex]::Match($checksumLine.Line, '^([a-fA-F0-9]{64})\s+\*?')
    if (-not $hashMatch.Success) {
        throw "Не удалось разобрать SHA-256 для $name.zip из официального манифеста Node.js."
    }
    $expectedHash = $hashMatch.Groups[1].Value.ToLowerInvariant()
    $actualHash = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actualHash -ne $expectedHash) {
        throw "Контрольная сумма архива Node.js не совпала. Архив не будет распакован."
    }

    Info "Распаковываю Node.js $ver (это может занять минуту)..."
    $ex = Join-Path $tmp "x"
    Expand-Zip $zip $ex
    $dest = Join-Path $ToolsDir "node"
    if (Test-Path $dest) { Remove-Item $dest -Recurse -Force }
    New-Item -ItemType Directory -Path $ToolsDir -Force | Out-Null
    Move-Item (Join-Path $ex $name) $dest
    Use-LocalTools
    if (-not (Test-Cmd node) -or (Get-NodeMajor) -lt 22) { throw "Не удалось установить Node.js 22+. Установите его вручную: https://nodejs.org" }
    Ok "Node.js установлен: $(& node --version)"
}

function Install-Pnpm {
    Info "pnpm не найден — устанавливаю..."
    $dir = Join-Path $ToolsDir "pnpm"
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    try {
        Run npm @("install", "-g", "pnpm", "--prefix", $dir)
    } catch {
        Warn "Основной реестр npm недоступен, пробую зеркало..."
        Run npm @("install", "-g", "pnpm", "--prefix", $dir, "--registry", "https://registry.npmmirror.com")
    }
    Use-LocalTools
    if (-not (Test-Cmd pnpm)) { throw "pnpm установлен, но не найден. Перезапустите установщик." }
    Ok "pnpm установлен: $(& pnpm --version)"
}

function Ensure-Prereqs {
    Use-LocalTools
    if (-not (Test-Cmd git)) { Install-Git }
    if (-not (Test-Cmd node) -or (Get-NodeMajor) -lt 22) { Install-Node }
    if (-not (Test-Cmd pnpm)) { Install-Pnpm }
    Ok "Git, Node.js и pnpm готовы."
}

# ---------- конфиг ----------
function Load-Config {
    $cfg = @{ equicordPath = ""; equicordMode = "git"; equicordSha = ""; pluginSource = ""; discordVersion = ""; proxy = ""; devBadgeBuilt = ""; injected = $false; autoNew = $false; cfgVersion = 0; hashes = @{} }
    if (Test-Path $ConfigFile) {
        try {
            $j = Get-Content $ConfigFile -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($k in "equicordPath", "equicordMode", "equicordSha", "pluginSource", "discordVersion", "proxy", "devBadgeBuilt") {
                if ($j.$k) { $cfg[$k] = [string]$j.$k }
            }
            $cfg.injected = [bool]$j.injected
            $cfg.autoNew = [bool]$j.autoNew
            $cfg.cfgVersion = [int]$j.cfgVersion
            if ($j.hashes) {
                $j.hashes.PSObject.Properties | ForEach-Object { $cfg.hashes[$_.Name] = [string]$_.Value }
            }
        } catch { }
    }
    if ($cfg.cfgVersion -lt 2) {
        # раньше источником были вшитые плагины — теперь по умолчанию репозиторий
        if (-not $cfg.pluginSource -or $cfg.pluginSource -eq "embedded") { $cfg.pluginSource = $DefaultSource }
        $cfg.autoNew = $true
        $cfg.cfgVersion = 2
    }
    return $cfg
}
function Save-Config($cfg) { $cfg | ConvertTo-Json -Depth 4 | Set-Content $ConfigFile -Encoding UTF8 }

# ---------- Equicord ----------
# Запускает git clone отдельно, чтобы показать настоящее сообщение Git при коде 128.
function Invoke-EquicordGitClone([string]$destination) {
    $old = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    $output = @()
    $code = 1
    try {
        $rawOutput = & git clone --depth 1 $RepoUrl $destination 2>&1
        $code = $LASTEXITCODE
        $output = @($rawOutput | ForEach-Object { [string]$_ })
    } catch {
        $output += $_.Exception.Message
        $code = 1
    } finally {
        $ErrorActionPreference = $old
    }
    return @{ code = [int]$code; output = ($output -join [Environment]::NewLine) }
}

function Get-EquicordLatestSha {
    try {
        $commit = Get-Json "https://api.github.com/repos/Equicord/Equicord/commits/main"
        if ($commit.sha) { return [string]$commit.sha }
    } catch { }
    return ""
}

# Скачивает проверенный ZIP-снимок репозитория и возвращает SHA, соответствующий архиву.
function Expand-EquicordArchive([string]$destination, [string]$sha = "") {
    $tmp = New-TempDir
    $zip = Join-Path $tmp "equicord-main.zip"
    $extract = Join-Path $tmp "extract"

    if (-not $sha) { $sha = Get-EquicordLatestSha }
    if ($sha) {
        $urls = @(
            "https://codeload.github.com/Equicord/Equicord/zip/$sha",
            "https://github.com/Equicord/Equicord/archive/$sha.zip"
        )
    } else {
        $urls = @(
            "https://codeload.github.com/Equicord/Equicord/zip/refs/heads/main",
            "https://github.com/Equicord/Equicord/archive/refs/heads/main.zip"
        )
    }

    Info "Скачиваю исходники Equicord через ZIP-архив..."
    Download-Any $urls $zip
    New-Item -ItemType Directory -Path $extract -Force | Out-Null
    Expand-Zip $zip $extract

    $root = Get-ChildItem -LiteralPath $extract -Directory -ErrorAction Stop | Select-Object -First 1
    if (-not $root) { throw "GitHub вернул ZIP без папки с исходниками Equicord." }
    $packageFile = Join-Path $root.FullName "package.json"
    if (-not (Test-PathSafe $packageFile)) { throw "В ZIP-архиве не найден package.json; архив не похож на Equicord." }
    try {
        $package = Get-Content $packageFile -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($package.name -ne "equicord") { throw "Неверное имя пакета: $($package.name)" }
    } catch { throw "Проверка ZIP-архива Equicord не пройдена: $($_.Exception.Message)" }

    # Здесь разрешено очищать каталог: функция вызывается только для новой/пустой установки.
    if (Test-PathSafe $destination) { Remove-Item -LiteralPath $destination -Recurse -Force }
    New-Item -ItemType Directory -Path $destination -Force | Out-Null
    foreach ($item in Get-ChildItem -LiteralPath $root.FullName -Force) {
        Move-Item -LiteralPath $item.FullName -Destination $destination -Force
    }
    return $sha
}

# Обновление ZIP-установки: не трогаем node_modules, dist и пользовательские плагины.
# Новые исходники накладываются поверх текущих, поэтому локальные дополнительные файлы сохраняются.
function Copy-EquicordArchiveTree([string]$source, [string]$destination, [string]$relative = "") {
    if (-not (Test-PathSafe $destination)) { New-Item -ItemType Directory -Path $destination -Force | Out-Null }
    foreach ($item in Get-ChildItem -LiteralPath $source -Force) {
        $rel = if ($relative) { "$relative\$($item.Name)" } else { $item.Name }
        $normalized = $rel -replace '/', '\'
        if ($normalized -match '^(node_modules|dist|\.git)$' -or $normalized -match '^src\\userplugins$') { continue }
        $target = Join-Path $destination $item.Name
        if ($item.PSIsContainer) {
            if (-not (Test-PathSafe $target)) { New-Item -ItemType Directory -Path $target -Force | Out-Null }
            Copy-EquicordArchiveTree $item.FullName $target $rel
        } else {
            Copy-Item -LiteralPath $item.FullName -Destination $target -Force
        }
    }
}

# если Equicord ещё нет — скачивает его сам
function Get-EquicordDir($cfg) {
    $path = $EquicordPath
    if (-not $path) { $path = $cfg.equicordPath }

    # Если в параметре/конфиге остался путь на отключённый диск, выбираем доступное место.
    if ($path -and -not (Test-PathDriveAvailable $path)) {
        $missingDrive = $path.Substring(0, 2)
        if ($EquicordPath) {
            throw "Указанный диск $missingDrive недоступен. Подключите его или задайте EquicordPath на существующем диске."
        }
        Warn "В настройках сохранён путь '$path', но диск $missingDrive не подключён. Выберу папку в профиле пользователя."
        $path = ""
        $cfg.equicordPath = ""
    }

    if (-not $path) {
        $driveCandidates = @(Get-PSDrive -PSProvider FileSystem -ErrorAction SilentlyContinue |
            Where-Object { $_.Root -match '^[A-Za-z]:\\$' } |
            ForEach-Object { Join-Path $_.Root "Equicord" })
        $cands = @("$env:USERPROFILE\Equicord", "$env:USERPROFILE\Documents\Equicord", "$env:USERPROFILE\Desktop\Equicord",
                   "$env:USERPROFILE\Downloads\Equicord", "$env:USERPROFILE\source\repos\Equicord", "$env:USERPROFILE\Projects\Equicord",
                   "C:\Equicord") + $driveCandidates
        foreach ($c in ($cands | Select-Object -Unique)) {
            $pj = Join-Path $c "package.json"
            if (-not (Test-PathSafe $pj)) { continue }
            $isEq = $false
            try { $isEq = ((Get-Content $pj -Raw -Encoding UTF8 | ConvertFrom-Json).name -match 'equicord') } catch { }
            if ($isEq) {
                Info "Найден уже установленный Equicord: $c — использую его автоматически."
                $path = $c
                break
            }
        }
        if (-not $path) { $path = Join-Path $env:USERPROFILE "Equicord" }
    }

    if (-not (Test-PathSafe (Join-Path $path "package.json"))) {
        Info "Equicord не найден — скачиваю в $path ..."
        if ((Test-PathSafe $path) -and @(Get-ChildItem -LiteralPath $path -Force).Count -gt 0) {
            throw "Папка $path не пуста и в ней нет Equicord. Укажите другую папку через параметр -EquicordPath."
        }
        $parent = Split-Path -Parent $path
        if ($parent -and -not (Test-PathSafe $parent)) {
            New-Item -ItemType Directory -Path $parent -Force | Out-Null
        }

        $clone = Invoke-EquicordGitClone $path
        if ($clone.code -eq 0 -and (Test-PathSafe (Join-Path $path "package.json"))) {
            $cfg.equicordMode = "git"
            $cfg.equicordSha = ""
            Ok "Equicord скачан через Git."
        } else {
            $gitDetails = $clone.output
            if ($gitDetails) {
                Warn "Git clone завершился с кодом $($clone.code). Ответ Git:"
                Write-Host $gitDetails -ForegroundColor DarkYellow
            } else {
                Warn "Git clone завершился с кодом $($clone.code), подробности Git не вернул."
            }
            try {
                $cfg.equicordSha = Expand-EquicordArchive $path
                $cfg.equicordMode = "archive"
                Ok "Equicord скачан через ZIP. Git для первоначальной загрузки не потребовался."
            } catch {
                $zipError = $_.Exception.Message
                $log = Join-Path $DataDir "git-clone.log"
                try {
                    @("URL: $RepoUrl", "Код Git: $($clone.code)", $gitDetails, "ZIP: $zipError") |
                        Set-Content -LiteralPath $log -Encoding UTF8
                } catch { }
                throw "Не удалось скачать Equicord ни через Git, ни через ZIP. Git: $gitDetails ZIP: $zipError Проверьте DNS/прокси и доступ к github.com и codeload.github.com. Подробности: $log"
            }
        }
    } else {
        if (Test-PathSafe (Join-Path $path ".git")) { $cfg.equicordMode = "git" }
        elseif (-not $cfg.equicordMode -or $cfg.equicordMode -eq "git") { $cfg.equicordMode = "archive" }
    }

    $cfg.equicordPath = $path
    Save-Config $cfg
    return $path
}

# true, если подтянули новые коммиты или обновлён ZIP-снимок
function Update-EquicordRepo($eq, $cfg) {
    if (-not (Test-PathSafe (Join-Path $eq ".git"))) {
        $remoteSha = Get-EquicordLatestSha
        if (-not $remoteSha) {
            Warn "Не удалось проверить обновления Equicord через GitHub API; оставляю текущую версию."
            return $false
        }
        if ($cfg.equicordSha -and $cfg.equicordSha -eq $remoteSha) { return $false }

        Info "Доступна новая версия Equicord, обновляю ZIP-снимок..."
        $tmp = New-TempDir
        $zip = Join-Path $tmp "equicord-update.zip"
        $extract = Join-Path $tmp "extract"
        Download-Any @(
            "https://codeload.github.com/Equicord/Equicord/zip/$remoteSha",
            "https://github.com/Equicord/Equicord/archive/$remoteSha.zip"
        ) $zip
        New-Item -ItemType Directory -Path $extract -Force | Out-Null
        Expand-Zip $zip $extract
        $root = Get-ChildItem -LiteralPath $extract -Directory -ErrorAction Stop | Select-Object -First 1
        if (-not $root -or -not (Test-PathSafe (Join-Path $root.FullName "package.json"))) {
            throw "GitHub вернул архив обновления без package.json Equicord."
        }
        $package = Get-Content (Join-Path $root.FullName "package.json") -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($package.name -ne "equicord") { throw "Архив обновления не прошёл проверку имени пакета Equicord." }
        Copy-EquicordArchiveTree $root.FullName $eq
        $cfg.equicordSha = $remoteSha
        $cfg.equicordMode = "archive"
        Save-Config $cfg
        Ok "Исходники Equicord обновлены из ZIP; пользовательские плагины и node_modules сохранены."
        return $true
    }

    Run git @("fetch", "--quiet") $eq
    $local  = GitOut $eq @("rev-parse", "HEAD")
    $remote = GitOut $eq @("rev-parse", "@{u}")
    if (-not $remote -or $local -eq $remote) { return $false }
    Info "Вышло обновление Equicord, обновляю..."
    Run git @("pull", "--ff-only") $eq
    return $true
}

# проект просит конкретную версию pnpm (поле packageManager) — ставим именно её
function Match-PnpmVersion($eq) {
    $old = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $pkg = Get-Content (Join-Path $eq "package.json") -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($pkg.packageManager -match '^pnpm@(\d+\.\d+\.\d+)') {
            $want = $Matches[1]
            $have = ((& pnpm --version 2>$null) | Out-String).Trim()
            if ($have -and $have -ne $want) {
                Info "Проект требует pnpm $want (сейчас $have) — ставлю нужную версию..."
                & npm install -g "pnpm@$want" --prefix (Join-Path $ToolsDir "pnpm") 2>&1 | Out-Null
                Use-LocalTools
            }
        }
    } catch {
        Warn "Не удалось подобрать версию pnpm, продолжаю с текущей."
    } finally { $ErrorActionPreference = $old }
}

function Build-Equicord($eq, $cfg) {
    Info "Дальше сторонние программы (pnpm, Equicord) выводят текст на английском — так и должно быть."
    Info "Это займёт несколько минут, не закрывайте окно."
    Match-PnpmVersion $eq
    if (Install-DevBadge $eq) { Ok "Установлен обязательный плагин: devBadge" }

    # В ZIP нет .git. Сам Equicord поддерживает эти переменные для Git SHA и origin.
    $oldHash = $env:EQUICORD_HASH
    $oldRemote = $env:EQUICORD_REMOTE
    if (-not (Test-PathSafe (Join-Path $eq ".git"))) {
        $env:EQUICORD_HASH = if ($cfg.equicordSha) { [string]$cfg.equicordSha } else { "archive" }
        $env:EQUICORD_REMOTE = "Equicord/Equicord"
    } else {
        Remove-Item Env:EQUICORD_HASH, Env:EQUICORD_REMOTE -ErrorAction SilentlyContinue
    }

    try {
        Info "Устанавливаю зависимости (pnpm install)..."
        $ok = $false
        for ($try = 1; $try -le 3 -and -not $ok; $try++) {
            try {
                Run pnpm @("install", "--frozen-lockfile") $eq
                $ok = $true
            } catch {
                if ($try -lt 3) { Warn "Попытка $try из 3 не удалась, повторяю через 10 секунд..."; Start-Sleep -Seconds 10 }
            }
        }
        if (-not $ok) {
            Info "Проверяю доступность сайтов..."
            $bad = @("github.com", "codeload.github.com", "registry.npmjs.org") | Where-Object { -not (Test-Host $_) }
            if ($bad.Count -gt 0) {
                throw "Не удалось скачать зависимости: недоступны сайты $($bad -join ', '). Включите VPN или укажите прокси (вкладка «Настройки») и повторите установку."
            }
            throw "Не удалось установить зависимости (pnpm install). Подробности — в сообщениях выше."
        }
        Info "Собираю Equicord (pnpm build)..."
        Run pnpm @("build") $eq
        $cfg.devBadgeBuilt = Get-DirHash (Join-Path $eq "src\userplugins\devBadge")
        Save-Config $cfg
        Ok "Сборка завершена."
    } finally {
        if ($null -ne $oldHash) { $env:EQUICORD_HASH = $oldHash } else { Remove-Item Env:EQUICORD_HASH -ErrorAction SilentlyContinue }
        if ($null -ne $oldRemote) { $env:EQUICORD_REMOTE = $oldRemote } else { Remove-Item Env:EQUICORD_REMOTE -ErrorAction SilentlyContinue }
    }
}

function Get-DiscordVersion {
    $parts = foreach ($n in "Discord", "DiscordCanary", "DiscordPTB") {
        $root = Join-Path $env:LOCALAPPDATA $n
        $last = Get-ChildItem $root -Directory -Filter "app-*" -ErrorAction SilentlyContinue |
                Sort-Object { try { [version]($_.Name -replace '^app-', '') } catch { [version]"0.0" } } |
                Select-Object -Last 1
        if ($last) { "$n/$($last.Name)" }
    }
    return ($parts -join ",")
}

function Test-IsAdmin {
    return ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# ветки Discord, в которых Equicord реально внедрён (установщик подменяет app.asar, оригинал остаётся как _app.asar)
function Start-Discord {
    foreach ($n in "Discord", "DiscordCanary", "DiscordPTB") {
        $upd = Join-Path $env:LOCALAPPDATA "$n\Update.exe"
        if (Test-Path $upd) { Start-Process $upd -ArgumentList "--processStart", "$n.exe"; return $true }
    }
    return $false
}

# внедрение: меню установщика Equicord интерактивное, поэтому запускаем его в этом же окне, без конвейера
function Find-SevenZip {
    $c = @((Join-Path $ToolsDir "7zip\7z.exe"), "$env:ProgramFiles\7-Zip\7z.exe", "${env:ProgramFiles(x86)}\7-Zip\7z.exe")
    foreach ($p in $c) { if (Test-Path $p) { return $p } }
    $g = Get-Command 7z -ErrorAction SilentlyContinue
    if ($g) { return $g.Source }
    return $null
}

function Install-SevenZip {
    $dir = Join-Path $ToolsDir "7zip"
    if (Test-Path (Join-Path $dir "7z.exe")) { return }
    Info "Для распаковки .rar скачиваю 7-Zip..."
    try {
        $html = (Invoke-WebRequest -Uri "https://www.7-zip.org/download.html" -UseBasicParsing).Content
    } catch {
        throw "Не удалось открыть сайт 7-Zip. Установите 7-Zip или WinRAR вручную и запустите установщик снова."
    }
    $m = [regex]::Match($html, 'a/(7z\d+-x64\.msi)')
    if (-not $m.Success) { throw "Не нашёл установщик 7-Zip на сайте. Установите 7-Zip или WinRAR вручную." }
    $name = $m.Groups[1].Value

    $tmp = New-TempDir
    $msi = Join-Path $tmp $name
    Download-File "https://www.7-zip.org/a/$name" $msi
    $ex = Join-Path $tmp "x"
    Start-Process msiexec.exe -ArgumentList "/a `"$msi`" /qn TARGETDIR=`"$ex`"" -Wait | Out-Null
    $exe = Get-ChildItem $ex -Recurse -Filter "7z.exe" -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $exe) { throw "Не удалось распаковать 7-Zip. Установите 7-Zip или WinRAR вручную." }
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    Copy-Item (Join-Path $exe.DirectoryName "*") $dir -Recurse -Force
    Ok "7-Zip готов."
}

function Try-Extract([string]$file, [string]$tmp) {
    $old = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        $sevenZ = Find-SevenZip
        if ($sevenZ) {
            & $sevenZ x "-o$tmp" -y $file | Out-Null
            if ($LASTEXITCODE -eq 0) { return $true }
        }
        if (Test-Cmd tar) {                         # tar.exe в Windows 10+
            & tar -xf $file -C $tmp 2>$null
            if ($LASTEXITCODE -eq 0) { return $true }
        }
        foreach ($u in @("$env:ProgramFiles\WinRAR\UnRAR.exe", "${env:ProgramFiles(x86)}\WinRAR\UnRAR.exe")) {
            if (Test-Path $u) {
                & $u x -y $file "$tmp\" | Out-Null
                if ($LASTEXITCODE -eq 0) { return $true }
            }
        }
        return $false
    } finally { $ErrorActionPreference = $old }
}

function Expand-Source([string]$file) {
    $tmp = New-TempDir
    if ([IO.Path]::GetExtension($file).ToLower() -eq ".zip") {
        Expand-Zip $file $tmp
        return $tmp
    }
    if (-not (Try-Extract $file $tmp)) {
        Install-SevenZip
        if (-not (Try-Extract $file $tmp)) {
            throw "Не удалось распаковать архив. Установите 7-Zip или WinRAR и запустите установщик снова."
        }
    }
    return $tmp
}

# ---------- источник плагинов ----------
# по умолчанию плагины берутся из репозитория автора
function Get-SourceSpec($cfg) {
    if ($Source) { return $Source }
    if ($cfg.pluginSource) { return $cfg.pluginSource }
    return $DefaultSource
}

# GitHub ZIP доступен даже в сетях, где Git smart HTTP заблокирован.
function Get-GitHubArchiveUrls([string]$src) {
    if ($src -match '^https?://github\.com/([^/]+)/([^/?#]+?)(?:\.git)?/?$') {
        $owner = $Matches[1]
        $repo = $Matches[2]
        return @(
            "https://api.github.com/repos/$owner/$repo/zipball",
            "https://codeload.github.com/$owner/$repo/zip/refs/heads/main",
            "https://codeload.github.com/$owner/$repo/zip/refs/heads/master"
        )
    }
    return @()
}

# превращает источник в локальную папку с плагинами (обновляя git/zip/архив)
function Open-Source([string]$src) {
    if ($src -match '^http://') {
        throw "Для сетевого источника используйте HTTPS. Локальные папки и архивы по-прежнему поддерживаются."
    }
    if ($src -match '^https?://') {
        if ($src -match '\.zip(\?.*)?$') {
            $tmp = New-TempDir
            $zip = Join-Path $tmp "plugins.zip"
            Info "Скачиваю плагины: $src"
            Download-File $src $zip
            return (Expand-Source $zip)
        }
        $cache = Join-Path $DataDir "plugin-source"
        $same = $false
        if (Test-PathSafe (Join-Path $cache ".git")) {
            $same = ((GitOut $cache @("remote", "get-url", "origin")) -eq $src)
        }
        if ($same) {
            Info "Обновляю репозиторий с плагинами..."
            try { Run git @("-C", $cache, "pull", "--ff-only") }
            catch { Warn "Не удалось обновить, скачиваю репозиторий заново..."; $same = $false }
        }
        if (-not $same) {
            if (Test-PathSafe $cache) { Remove-Item $cache -Recurse -Force }
            Info "Скачиваю репозиторий с плагинами..."
            try {
                Run git @("clone", "--depth", "1", $src, $cache)
                return $cache
            } catch {
                $gitError = $_.Exception.Message
                $urls = @(Get-GitHubArchiveUrls $src)
                if ($urls.Count -eq 0) { throw "Git clone не удался: $gitError. ZIP-резерв поддерживается для публичных GitHub-репозиториев." }
                Warn "Git clone не удался; пробую загрузить плагины через ZIP-архив GitHub..."
                try {
                    $tmp = New-TempDir
                    $zip = Join-Path $tmp "plugins-repository.zip"
                    $extract = Join-Path $tmp "plugins-extract"
                    Download-Any $urls $zip
                    New-Item -ItemType Directory -Path $extract -Force | Out-Null
                    Expand-Zip $zip $extract
                    $root = Get-ChildItem -LiteralPath $extract -Directory -ErrorAction Stop | Select-Object -First 1
                    if (-not $root) { throw "В ZIP-архиве GitHub не найдена папка с исходниками." }
                    Info "Репозиторий плагинов загружен через ZIP."
                    return $root.FullName
                } catch {
                    throw "Не удалось загрузить источник плагинов через Git или ZIP. Git: $gitError ZIP: $($_.Exception.Message)"
                }
            }
        }
        return $cache
    }
    if (-not (Test-PathSafe $src)) { throw "Источник не найден: $src" }
    if (Test-PathSafe $src "Leaf") {
        Info "Распаковываю $(Split-Path $src -Leaf) ..."
        return (Expand-Source $src)
    }
    return $src
}

# папки с index.ts/tsx/js/jsx, не вложенные в другой плагин
function Find-PluginDirs([string]$root) {
    $idx = Get-ChildItem -Path $root -Recurse -File |
           Where-Object { $_.Name -match '^index\.(ts|tsx|js|jsx)$' -and $_.FullName -notmatch '\\(node_modules|\.git)\\' }
    $dirs = @($idx | ForEach-Object { $_.Directory.FullName } | Sort-Object -Unique)
    $sep = [IO.Path]::DirectorySeparatorChar
    return @($dirs | Where-Object {
        $d = $_
        ((Split-Path $d -Leaf) -ne 'devBadge') -and -not ($dirs | Where-Object { $_ -ne $d -and $d.StartsWith($_ + $sep) })
    })
}

# хеш содержимого папки плагина — по нему понимаем, что плагин изменился
function Get-DirHash([string]$dir) {
    $base = (Resolve-Path $dir).Path.TrimEnd('\')
    $sb = New-Object Text.StringBuilder
    Get-ChildItem $dir -Recurse -File | Sort-Object FullName | ForEach-Object {
        $rel = $_.FullName.Substring($base.Length)
        $h = (Get-FileHash $_.FullName -Algorithm SHA256).Hash
        [void]$sb.Append($rel).Append(':').Append($h).Append(';')
    }
    $sha = [Security.Cryptography.SHA256]::Create()
    return ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($sb.ToString()))) -replace '-', '')
}

# ---------- обязательный плагин DevBadge ----------
# ставится при любой установке/обновлении плагинов, в списках выбора и удаления его нет
$DevBadgeCode = @'
import * as Badges from "@api/Badges";
import definePlugin from "@utils/types";

// Значок разработчика рядом с ником автора. Плагин обязательный: его нельзя выключить.
const DEV_ID = "1465379006923800616";

const ICON = "data:image/svg+xml," + encodeURIComponent(
    "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 24 24'>" +
    "<defs><linearGradient id='g' x1='0' y1='0' x2='1' y2='1'>" +
    "<stop offset='0' stop-color='#5865F2'/><stop offset='1' stop-color='#EB459E'/></linearGradient></defs>" +
    "<circle cx='12' cy='12' r='12' fill='url(#g)'/>" +
    "<path d='M9.5 8 5.5 12l4 4M14.5 8l4 4-4 4M13 7l-2 10' fill='none' stroke='#fff' " +
    "stroke-width='1.8' stroke-linecap='round' stroke-linejoin='round'/></svg>"
);

const badge: any = {
    id: "custom-plugins-dev",
    key: "custom-plugins-dev",
    name: "Разработчик плагинов",
    label: "Разработчик плагинов",
    description: "Разработчик этих кастомных плагинов",
    iconSrc: ICON,
    position: (Badges as any).BadgePosition?.START,
    shouldShow: (info: any) => info?.userId === DEV_ID
};

export default definePlugin({
    name: "DevBadge",
    description: "Показывает значок разработчика кастомных плагинов рядом с ником автора",
    authors: [{ name: "dev", id: BigInt(DEV_ID) }],
    required: true,

    start() {
        try {
            (Badges as any).addProfileBadge(badge);
        } catch (e) {
            console.error("[DevBadge] не удалось добавить значок", e);
        }
    },

    stop() {
        try {
            (Badges as any).removeProfileBadge(badge);
        } catch { }
    }
});
'@

function Install-DevBadge($eq) {
    $dir  = Join-Path $eq "src\userplugins\devBadge"
    $file = Join-Path $dir "index.ts"
    $want = (($DevBadgeCode -replace "`r`n", "`n").TrimEnd()) + "`n"
    if (Test-Path $file) {
        $cur = [IO.File]::ReadAllText($file) -replace "`r`n", "`n"
        if ($cur -eq $want) { return $false }
    }
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    [IO.File]::WriteAllText($file, $want, (New-Object Text.UTF8Encoding($false)))
    return $true
}

# копирует только новые/изменённые плагины; $only = список имён (или $null = все)
function Sync-Plugins($eq, $cfg, [string]$root, $only) {
    $dirs = @(Find-PluginDirs $root)
    if ($dirs.Count -eq 0) { throw "В источнике не найдено ни одного плагина (папок с index.ts/tsx)." }
    if ($null -ne $only) { $dirs = @($dirs | Where-Object { $only -contains (Split-Path $_ -Leaf) }) }

    $dest = Join-Path $eq "src\userplugins"
    if (-not (Test-Path $dest)) { New-Item -ItemType Directory -Path $dest | Out-Null }

    $changed = @()
    if (Install-DevBadge $eq) { $changed += "devBadge"; Ok "Установлен обязательный плагин: devBadge" }
    foreach ($d in $dirs) {
        $name = Split-Path $d -Leaf
        $hash = Get-DirHash $d
        $target = Join-Path $dest $name
        if ((Test-Path $target) -and $cfg.hashes[$name] -eq $hash) { continue }
        if (Test-Path $target) {
            if (-not $cfg.hashes.ContainsKey($name)) {
                # такой плагин уже был у пользователя, не из нашего репозитория — сохраняем копию
                $bk = Join-Path $DataDir ("backup\" + $name + "_" + (Get-Date -Format "yyyyMMdd-HHmmss"))
                New-Item -ItemType Directory -Path (Split-Path $bk) -Force | Out-Null
                Copy-Item $target $bk -Recurse -Force
                Warn "Плагин '$name' уже был у вас. Его копия сохранена: $bk"
            }
            Remove-Item $target -Recurse -Force
        }
        Copy-Item $d $target -Recurse -Force
        $cfg.hashes[$name] = $hash
        $changed += $name
        Ok "Установлен/обновлён плагин: $name"
    }
    return $changed
}

function Copy-Plugins($eq, $cfg) {
    $src  = Get-SourceSpec $cfg
    $root = Open-Source $src
    $dirs = @(Find-PluginDirs $root)
    if ($dirs.Count -eq 0) { throw "В источнике не найдено ни одного плагина (папок с index.ts/tsx)." }

    $names  = @($dirs | ForEach-Object { Split-Path $_ -Leaf })
    $chosen = @(Select-Items $names $names "Какие плагины установить")
    if ($chosen.Count -eq 0) { Warn "Ничего не выбрано."; return @() }

    $changed = @(Sync-Plugins $eq $cfg $root $chosen)
    if ($changed.Count -eq 0) { Info "Выбранные плагины уже актуальны." }
    if (-not $cfg.pluginSource) { $cfg.pluginSource = $src }
    Save-Config $cfg
    return $changed
}

# плагины в папке userplugins, которые установил сам пользователь (не из нашего репозитория)
function Get-OwnPlugins($eq, $cfg) {
    $dest = Join-Path $eq "src\userplugins"
    return @(Get-ChildItem $dest -Directory -ErrorAction SilentlyContinue |
             Where-Object { $_.Name -ne 'devBadge' -and -not $cfg.hashes.ContainsKey($_.Name) } | ForEach-Object { $_.Name })
}

function Remove-Plugins($eq, $cfg) {
    $dest = Join-Path $eq "src\userplugins"
    $dirs = @(Get-ChildItem $dest -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne 'devBadge' })
    if ($dirs.Count -eq 0) { Warn "Пользовательских плагинов нет."; return }
    $names = @($dirs | ForEach-Object { if ($cfg.hashes.ContainsKey($_.Name)) { $_.Name } else { "$($_.Name)  (ваш собственный)" } })
    $chosen = @(Select-Items $dirs $names "Какие плагины удалить")
    if ($chosen.Count -eq 0) { return }
    if (-not (Ask-YesNo "Удалить выбранные плагины ($($chosen.Count) шт.)?" $false)) { return }
    $own = @($chosen | Where-Object { -not $cfg.hashes.ContainsKey($_.Name) })
    if ($own.Count -gt 0) {
        $ownNames = (($own | ForEach-Object { $_.Name }) -join ", ")
        if (-not (Ask-YesNo "Среди них ваши собственные плагины ($ownNames). Удалить безвозвратно?" $false)) { return }
    }
    foreach ($d in $chosen) {
        Remove-Item $d.FullName -Recurse -Force
        $cfg.hashes.Remove($d.Name)
        Ok "Удалён плагин: $($d.Name)"
    }
    Save-Config $cfg
}

function Set-PluginSource($eq, $cfg) {
    Write-Host ""
    Write-Host "Сейчас: $($cfg.pluginSource)"
    Write-Host "По умолчанию: $DefaultSource   (введите слово default, чтобы вернуть)"
    Write-Host "Можно указать другой репозиторий GitHub, ссылку на zip-архив, папку или архив на диске."
    $s = (Read-Host "Новый источник (Enter = не менять)").Trim('"')
    if (-not $s) { return }
    if ($s -eq "default") { $s = $DefaultSource }
    $cfg.pluginSource = $s
    $cfg.autoNew = (Ask-YesNo "Ставить новые плагины из источника автоматически (а не только обновлять установленные)?" $true)
    Save-Config $cfg
    Ok "Источник сохранён."
    if (Ask-YesNo "Скачать и обновить плагины из нового источника сейчас?" $true) { [void](Do-Update $eq $cfg) }
}

# ---------- обновление ----------
# обновляет Equicord и УЖЕ установленные плагины; пересобирает, только если что-то изменилось
function Test-CoreUpdateAvailable($eq, $cfg) {
    try {
        if (-not (Test-PathSafe (Join-Path $eq ".git"))) {
            $remoteSha = Get-EquicordLatestSha
            if (-not $remoteSha) { return $false }
            return ($cfg.equicordSha -ne $remoteSha)
        }
        Run git @("fetch", "--quiet") $eq
        $local  = GitOut $eq @("rev-parse", "HEAD")
        $remote = GitOut $eq @("rev-parse", "@{u}")
        return [bool]($remote -and $local -ne $remote)
    } catch { return $false }
}

function Do-Update($eq, $cfg, [switch]$OnlyManaged) {
    $repo = Update-EquicordRepo $eq $cfg
    $changed = @()
    if (Install-DevBadge $eq) { Ok "Установлен обязательный плагин: devBadge" }

    $root = Open-Source (Get-SourceSpec $cfg)
    $managed = @($cfg.hashes.Keys)
    if ($cfg.autoNew -and -not $OnlyManaged) {
        $changed = @(Sync-Plugins $eq $cfg $root $null)          # обновить установленные и добавить новые
    } else {
        if ($managed.Count -gt 0) { $changed = @(Sync-Plugins $eq $cfg $root $managed) }
        $all = @(Find-PluginDirs $root | ForEach-Object { Split-Path $_ -Leaf })
        $new = @($all | Where-Object { $managed -notcontains $_ })
        if ($new.Count -gt 0) { Info "Новые плагины в источнике (не установлены): $($new -join ', ')" }
    }

    # DevBadge ещё не попадал в успешную сборку (или изменился) — нужна пересборка
    $devHash = Get-DirHash (Join-Path $eq "src\userplugins\devBadge")
    if ($cfg.devBadgeBuilt -ne $devHash -and $changed -notcontains "devBadge") { $changed += "devBadge" }

    $built = $false
    if ($repo -or $changed.Count -gt 0 -or -not (Test-PathSafe (Join-Path $eq "dist"))) {
        Build-Equicord $eq $cfg
        $built = $true
    }
    Save-Config $cfg          # хеши сохраняем только после успешной сборки
    if (-not $built) { Ok "Всё актуально, пересборка не нужна." }
    return @{ repo = $repo; plugins = $changed; built = $built }
}

function Invoke-Auto {
    if ((Test-Path $LogFile) -and (Get-Item $LogFile).Length -gt 1MB) { Remove-Item $LogFile -Force }
    Start-Transcript -Path $LogFile -Append | Out-Null
    $lock = Join-Path $env:TEMP "equicord-autoupdate.lock"
    $haveLock = $false
    try {
        Write-Host ("=== Автообновление {0} ===" -f (Get-Date))
        if ((Test-Path $lock) -and (((Get-Date) - (Get-Item $lock).LastWriteTime).TotalMinutes -lt 60)) {
            Warn "Другое обновление уже выполняется."
            return
        }
        Set-Content $lock (Get-Date).ToString()
        $haveLock = $true

        $cfg = Load-Config
        Apply-Proxy $cfg
        $eq = $cfg.equicordPath
        if (-not $eq -or -not (Test-PathDriveAvailable $eq) -or -not (Test-PathSafe (Join-Path $eq "package.json"))) {
            throw "Equicord не найден по сохранённому пути '$eq'. Подключите нужный диск или запустите установщик для выбора новой папки."
        }
        if (-not (Test-Cmd git) -or -not (Test-Cmd node) -or (Get-NodeMajor) -lt 22 -or -not (Test-Cmd pnpm)) {
            throw "Git, Node.js 22+ или pnpm не найдены. Откройте установщик вручную, чтобы восстановить зависимости."
        }

        $res = Do-Update $eq $cfg

        $dv = Get-DiscordVersion
        $discordUpdated = ($cfg.discordVersion -and $dv -and $dv -ne $cfg.discordVersion)
        $cfg.discordVersion = $dv
        Save-Config $cfg

        $msg = @()
        if ($res.built) {
            $what = @()
            if ($res.repo) { $what += "Equicord" }
            if ($res.plugins.Count -gt 0) { $what += "плагины: " + ($res.plugins -join ", ") }
            $msg += "Обновлено: " + ($what -join "; ") + ". Нажмите Ctrl+R в Discord."
        }
        if ($cfg.injected -and @(Get-PatchedDiscord).Count -eq 0) {
            $msg += "Equicord пропал из Discord (обычно после обновления Discord). Откройте Equicord Plugin Hub и выберите кнопка «Починить»."
        }
        if ($msg.Count -gt 0) { Notify "Equicord" ($msg -join " ") }
    } catch {
        $ru = Get-RuError $_
        Err $ru
        Notify "Equicord: ошибка автообновления" $ru
    } finally {
        Remove-TempDirs
        if ($haveLock) { Remove-Item $lock -Force -ErrorAction SilentlyContinue }
        Stop-Transcript | Out-Null
    }
}

# ---------- ярлык и копия установщика ----------
# копия лежит в папке данных, поэтому скачанный файл можно удалить, а ярлык и автообновление продолжат работать
function New-Shortcuts {
    $copy = Save-SelfCopy
    if (-not (Test-Path $copy)) { Warn "Не удалось создать копию установщика для ярлыка."; return }
    $icon = Join-Path $DataDir "icon.ico"
    [IO.File]::WriteAllBytes($icon, [Convert]::FromBase64String(($IconB64 -replace '\s', '')))
    $ws = New-Object -ComObject WScript.Shell
    $made = @()
    $places = @(@{ dir = [Environment]::GetFolderPath("Desktop"); title = "на рабочем столе" },
                @{ dir = [Environment]::GetFolderPath("Programs"); title = "в меню «Пуск»" })
    foreach ($pl in $places) {
        try {
            $l = $ws.CreateShortcut((Join-Path $pl.dir "Equicord Plugin Hub.lnk"))
            $l.TargetPath = $copy
            $l.WorkingDirectory = $DataDir
            $l.IconLocation = "$icon,0"
            $l.Description = "Equicord Plugin Hub — установка и обновление плагинов"
            $l.Save()
            $made += $pl.title
        } catch { }
    }
    if ($made.Count -gt 0) { Ok "Ярлык «Equicord Plugin Hub» создан: $($made -join ' и ')." }
    else { Warn "Не удалось создать ярлык." }
}

# ---------- планировщик ----------
function Test-AutoEnabled { return [bool](Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) }

function Disable-AutoUpdate {
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
    Ok "Автообновление выключено."
}

function Build-And-Inject($eq, $cfg) {
    Build-Equicord $eq $cfg
    Info "Сборка завершена — автоматически внедряю Equicord в Discord..."
    Inject-Equicord $eq $cfg
}

# полная автоматическая установка: плагины -> сборка -> внедрение -> автообновление
function Full-Install($eq, $cfg) {
    Write-Host ""
    Info "Шаг 1 из 4: устанавливаю плагины..."
    $src = Get-SourceSpec $cfg
    $root = Open-Source $src
    $changed = @(Sync-Plugins $eq $cfg $root $null)
    if ($changed.Count -eq 0) { Info "Все плагины уже установлены и актуальны." }
    if (-not $cfg.pluginSource -or $Source) { $cfg.pluginSource = $src }
    Save-Config $cfg
    $own = @(Get-OwnPlugins $eq $cfg)
    if ($own.Count -gt 0) { Ok "Ваши собственные плагины сохранены и не тронуты: $($own -join ', ')" }

    Info "Шаг 2 из 4: собираю Equicord..."
    Build-Equicord $eq $cfg

    Info "Шаг 3 из 4: внедряю Equicord в Discord..."
    Inject-Equicord $eq $cfg

    Info "Шаг 4 из 4: автообновление и ярлык"
    if (-not (Test-AutoEnabled) -and (Ask-YesNo "Включить автообновление плагинов и Equicord в фоне?" $true)) {
        Enable-AutoUpdate
    }
    if (Ask-YesNo "Создать ярлык «Equicord Plugin Hub» на рабочем столе и в меню «Пуск»?" $true) { New-Shortcuts }
    Write-Host ""
    Ok "Готово! Запустите Discord, а плагины включите в Настройки -> Equicord -> Плагины."
}

# ---------- иконка ярлыка (ICO в Base64) ----------
$IconB64 = @'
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
+4REUwwj9gn1NKbuY9Q8nbk8j2/bwEjbDo5b3EOlktCsRptjvU+JbM9w7NtlYpB6o9gZUDwENqx7jSgISc1TijrpbuskVU/kQgRh
Rr7I4V1zmJUvsXX0dwQuYGetzOvV33Lk/B6SJAULMl9JxwEYXwsdzBdRkk2xgQuQAGKf4rL0hBPhO6dexYJib+uZVx97HtctOZ/+
p7/Lho2vUooKqCl1TRovAhoswSauBzRtZruD27I1sTFarhOXYXahm0Q9kcvxZmUHf/XobQzHo4QSkGhKPoi4a/Ah7hp8gM5cntQ8
UZBjVls3b79dacxAhnk/sZw2M8nWqb5FpYPSNJvjR4brbN1c5dT5f0jiPWZGKSqweeR1Ll67kkpaI+dCfvjSWm74v+8xM18EhDhN
OKJ0KIfl5rFu/dtEOUF9w0fNFtVZBKBm6ve6sDnQJgg/eWgr5x52Er2dhxBrwmhSJdaUB7f+kr9YcxN3b3yYC//nZippne3VEQJx
DNXLXLj4DN7aJLzwwg7ybY7U+0a/vtrSgKhtUUmxrGY4iCIAb9BVCHj4v1/lws8t4NZln+fT91/PuQtO5MzDjsebp+5TdsUVbj3x
ciIXsjOucMuzP+DkOYu5ZMGnueavn8On2SImo6YHtS2tCLiEp5JkNMbMmakd2Cpp6pWcmeIUln/pSZYVTuBbH7+cSj0h8Z62IOKQ
fInZ7d0Ucx0EEjBUG+Wjsxdx39l/zw//9XUeeWQbnYWwCSJIklFFg18BSLZ9KXrykv/8ryBsPytNy1729xX7XsyAMBB27UpYeEyR
228/iZc6NnL949/niTc2MFIvYxiRy3F4aTafO+YMrl18PqvveZ2Vt/yars5cs3j0YdjhUl97/JfPfOKU/v7rJRwcHGiUUrkbVf1Z
reE/yG/2E4VCIWDjCyN85s8e4YtXHst9Z99MpXOYbbW3qGvCzKhEbzCXNzZ4ln/hWdY88galYpTNOJa9kzNFULkRxAYHV2d1YF/f
6mBg4Dx/wocf+lYuV7oySYZjhOhgAgDAsso0TpTR0YS589pZuuRQFhxZoi0KeGt7lefXb2f94A58AsViDlVryjKOct1RnAx/94nn
z7mo6fO4bdYB99ZbfRLv+I8fh2HXOUkynC1Ws/dYBykaWcksIjgnxLGnWk1JU23tN7RFAe3tIc6B92aAmkEUdgeJjq5pG+k4+/RX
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
'@


function Ask-YesNo($q, $default = $true) {
    if ($env:EQ_GUI -eq '1') {
        if ($q -match 'Включить автообновление') { return $env:EQ_AUTOUPD -eq '1' }
        # GUI уже запросил подтверждение перед запуском destructive action.
        if ($q -match '^Удалить|ваши собственные') { return $true }
        return $default
    }

    $hint = if ($default) { "[Д/н]" } else { "[д/Н]" }
    $answer = Read-Host "$q $hint"
    if ([string]::IsNullOrWhiteSpace($answer)) { return $default }
    return $answer -match '^(y|д)'
}
function Select-Items($items, $names, $prompt) {
    if ($env:EQ_GUI -eq '1') {
        $pick = @($env:EQ_PICK -split '\|' | Where-Object { $_ })
        return @($items | Where-Object {
            $name = if ($_ -is [string]) { $_ } else { $_.Name }
            $pick -contains $name
        })
    }

    Write-Host ""
    for ($i = 0; $i -lt $items.Count; $i++) {
        Write-Host ("  [{0}] {1}" -f ($i + 1), $names[$i])
    }
    $answer = Read-Host "$prompt (номера через запятую, Enter = все)"
    if ([string]::IsNullOrWhiteSpace($answer)) { return @($items) }
    $indices = @($answer -split '[,\s]+' | Where-Object { $_ -match '^\d+
function Save-SelfCopy {
    if ([string]::IsNullOrWhiteSpace($SelfPath) -or -not (Test-Path -LiteralPath $SelfPath -PathType Leaf)) {
        throw "Не удалось определить исходный файл Equicord Plugin Hub."
    }
    $copy = Join-Path $DataDir "EquicordPluginHub.exe"
    $sourcePath = [IO.Path]::GetFullPath($SelfPath)
    $targetPath = [IO.Path]::GetFullPath($copy)
    if (-not [string]::Equals($sourcePath, $targetPath, [StringComparison]::OrdinalIgnoreCase)) {
        Copy-Item -LiteralPath $SelfPath -Destination $copy -Force
    }
    if (-not (Test-Path -LiteralPath $copy -PathType Leaf)) {
        throw "Не удалось подготовить копию установщика для автообновления."
    }
    return $copy
}
function Enable-AutoUpdate {
    $copy = Save-SelfCopy
    $action = New-ScheduledTaskAction -Execute $copy -Argument "-auto"
    $t1 = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
    $t2 = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(5) -RepetitionInterval (New-TimeSpan -Hours 6) -RepetitionDuration (New-TimeSpan -Days 3650)
    $set = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 30) -MultipleInstances IgnoreNew
    $principal = New-ScheduledTaskPrincipal -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Limited
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger @($t1, $t2) -Settings $set -Principal $principal -Description "Автообновление Equicord и пользовательских плагинов. Запускается от имени текущего пользователя без повышения прав." -Force | Out-Null
    Ok "Автообновление включено: запуск от имени текущего пользователя при входе и каждые 6 часов."
}
function Find-Discord {
    $roots = foreach ($n in 'Discord', 'DiscordPTB', 'DiscordCanary') { Join-Path $env:LOCALAPPDATA $n; Join-Path $env:ProgramData "$env:USERNAME\$n" }
    return @($roots | Where-Object { Get-ChildItem $_ -Directory -Filter "app-*" -ErrorAction SilentlyContinue | Where-Object { Test-Path (Join-Path $_.FullName "resources") } })
}
function Get-PatchedDiscord {
    return @(Find-Discord | Where-Object {
        $last = Get-ChildItem $_ -Directory -Filter "app-*" | Sort-Object { try { [version]($_.Name -replace '^app-', '') } catch { [version]"0.0" } } | Select-Object -Last 1
        Test-Path (Join-Path $last.FullName "resources\_app.asar")
    })
}
function Inject-Equicord($eq, $cfg) {
    $found = @(Find-Discord)
    if (-not $found.Count) { throw "Discord не найден. Установите его с discord.com/download, войдите и повторите." }
    if (Test-IsAdmin) { Warn "Лаунчер запущен от администратора, лучше запускать обычным образом." }
    foreach ($d in $found) {
        Info "Внедряю Equicord в $d"
        Run node @("scripts/runInstaller.mjs", "--", "--install", "--location", $d) $eq
    }
    if (-not @(Get-PatchedDiscord).Count) { throw "Внедрение не удалось, подробности в журнале." }
    $cfg.injected = $true
    $cfg.discordVersion = Get-DiscordVersion
    Save-Config $cfg
    Ok "Equicord применён к Discord."
}
Use-LocalTools
try {
    if ($Auto) { Invoke-Auto; exit 0 }
    $cfg = Load-Config
    if ($env:EQ_SET -eq '1') {
        $cfg.pluginSource = if ($env:EQ_SOURCE) { $env:EQ_SOURCE } else { $DefaultSource }
        $cfg.proxy = [string]$env:EQ_PROXY
        $cfg.autoNew = $env:EQ_AUTONEW -eq '1'
        Save-Config $cfg
    }
    if ($Action -eq 'setup' -and $env:EQ_PROXY) { $cfg.proxy = $env:EQ_PROXY; Save-Config $cfg }
    Apply-Proxy $cfg
    if ($Action -eq 'list' -or $Action -eq 'boot') {
        Write-Host "@@CFG|$($cfg.pluginSource)|$($cfg.proxy)|$([int]$cfg.autoNew)|$([int](Test-AutoEnabled))"
        if ($Action -eq 'boot') {
            if ($env:EQ_INSTALL -eq '1') { try { New-Shortcuts } catch { Warn "Не удалось создать ярлыки." } }
            Write-Host "@@STEP|0"; if (-not (Test-Cmd git)) { Install-Git }
            Write-Host "@@STEP|1"; if (-not (Test-Cmd node) -or (Get-NodeMajor) -lt 22) { Install-Node }
            Write-Host "@@STEP|2"; if (-not (Test-Cmd pnpm)) { Install-Pnpm }
            Write-Host "@@STEP|3"; [void](Get-EquicordDir $cfg)
            Write-Host "@@STEP|4"
        }
        $eq = $cfg.equicordPath
        $have = @()
        if ($eq) { $have = @(Get-ChildItem (Join-Path $eq "src\userplugins") -Directory -ErrorAction SilentlyContinue | ForEach-Object { $_.Name }) }
        $names = @(Find-PluginDirs (Open-Source (Get-SourceSpec $cfg)) | ForEach-Object { Split-Path $_ -Leaf })
        foreach ($n in $names) { Write-Host "@@PL|$n|$([int]($have -contains $n))" }
        foreach ($n in $have) { if ($names -notcontains $n -and $n -ne 'devBadge') { Write-Host "@@PL|$n|2" } }
    } elseif ($Action -eq 'setup') {
        Write-Host "@@STEP|0"; $d = @(Find-Discord)
        if (-not $d.Count) { throw "Discord не найден. Установите его с discord.com/download, войдите и нажмите «Повторить»." }
        Info "Найден Discord: $($d -join ', ')"
        Write-Host "@@STEP|1"; if (-not (Test-Cmd git)) { Install-Git }
        Write-Host "@@STEP|2"; if (-not (Test-Cmd node) -or (Get-NodeMajor) -lt 22) { Install-Node }
        Write-Host "@@STEP|3"; if (-not (Test-Cmd pnpm)) { Install-Pnpm }
        Write-Host "@@STEP|4"; $eq = Get-EquicordDir $cfg
        Write-Host "@@STEP|5"; [void](Sync-Plugins $eq $cfg (Open-Source (Get-SourceSpec $cfg)) $null); Save-Config $cfg
        Write-Host "@@STEP|6"; Build-Equicord $eq $cfg
        Write-Host "@@STEP|7"; Inject-Equicord $eq $cfg
        Write-Host "@@STEP|8"
        try { New-Shortcuts; if ($env:EQ_AUTOUPD -eq '1') { Enable-AutoUpdate } } catch { Warn "Ярлык или автообновление настроить не удалось." }
        Set-Content (Join-Path $DataDir "setup.done") (Get-Date)
    } elseif ($Action -eq 'check') {
        $eq = $cfg.equicordPath
        if (-not $eq -or -not (Test-PathDriveAvailable $eq) -or -not (Test-PathSafe (Join-Path $eq "package.json"))) { }
        elseif (-not (Test-Cmd git) -or -not (Test-Cmd node) -or (Get-NodeMajor) -lt 22 -or -not (Test-Cmd pnpm)) { }
        else {
            $core = Test-CoreUpdateAvailable $eq $cfg
            $root = Open-Source (Get-SourceSpec $cfg)
            $managed = @($cfg.hashes.Keys)
            $plUpd = @()
            foreach ($n in $managed) {
                $d = Join-Path $root $n
                if ((Test-PathSafe $d) -and $cfg.hashes[$n] -ne (Get-DirHash $d)) { $plUpd += $n }
            }
            $devFile = Join-Path $eq "src\userplugins\devBadge\index.ts"
            $want = (($DevBadgeCode -replace "`r`n", "`n").TrimEnd()) + "`n"
            $devOk = (Test-Path $devFile) -and (([IO.File]::ReadAllText($devFile) -replace "`r`n", "`n") -eq $want)
            if (-not $devOk) { $plUpd += "devBadge" }
            $all = @(Find-PluginDirs $root | ForEach-Object { Split-Path $_ -Leaf })
            $new = @($all | Where-Object { $managed -notcontains $_ })
            if ($cfg.autoNew -and $new.Count -gt 0) {
                [void](Sync-Plugins $eq $cfg $root $new)
                Save-Config $cfg
                Build-Equicord $eq $cfg
                $new = @()
            }
            Write-Host "@@COREUPD|$([int]$core)"
            foreach ($n in $plUpd) { Write-Host "@@PLUPD|$n" }
            foreach ($n in $new) { Write-Host "@@NEWPL|$n" }
            if ($cfg.injected -and -not @(Get-PatchedDiscord).Count) { Write-Host "@@MISSING|1" }
        }
    } elseif ($Action -eq 'applyupdates') {
        Ensure-Prereqs
        $eq = Get-EquicordDir $cfg
        [void](Do-Update $eq $cfg -OnlyManaged)
        if ($cfg.injected -and -not @(Get-PatchedDiscord).Count) { Inject-Equicord $eq $cfg }
    } elseif ($Action -eq 'addnew') {
        Ensure-Prereqs
        $eq = Get-EquicordDir $cfg
        $root = Open-Source (Get-SourceSpec $cfg)
        $managed = @($cfg.hashes.Keys)
        $all = @(Find-PluginDirs $root | ForEach-Object { Split-Path $_ -Leaf })
        $new = @($all | Where-Object { $managed -notcontains $_ })
        if ($new.Count -eq 0) { Ok "Новых плагинов нет." }
        else { [void](Sync-Plugins $eq $cfg $root $new); Save-Config $cfg; Build-And-Inject $eq $cfg }
    } elseif ($Action -eq 'play') {
        if (-not (Start-Discord)) { throw "Discord не найден." }
    } elseif ($Action -eq 'settings') {
        if ($env:EQ_AUTOUPD -eq '1') { Ensure-Prereqs; Enable-AutoUpdate } else { Disable-AutoUpdate }
        Ok "Настройки сохранены."
    } elseif ($Action -eq 'shortcut') {
        New-Shortcuts
    } else {
        Ensure-Prereqs
        $eq = Get-EquicordDir $cfg
        switch ($Action) {
            'full'   { Full-Install $eq $cfg }
            'update' { [void](Do-Update $eq $cfg) }
            'repair' { if ((Install-DevBadge $eq) -or -not (Test-PathSafe (Join-Path $eq "dist"))) { Build-Equicord $eq $cfg }; Inject-Equicord $eq $cfg }
            'add'    { [void](Copy-Plugins $eq $cfg); Build-And-Inject $eq $cfg }
            'remove' { Remove-Plugins $eq $cfg; Build-Equicord $eq $cfg; if (-not @(Get-PatchedDiscord).Count) { Inject-Equicord $eq $cfg } }
        }
    }
} catch {
    Err (Get-RuError $_)
    exit 1
} finally { Remove-TempDirs }
 } |
        ForEach-Object { [int]$_ - 1 } | Where-Object { $_ -ge 0 -and $_ -lt $items.Count })
    return @($indices | ForEach-Object { $items[$_] })
}
function Save-SelfCopy {
    if ([string]::IsNullOrWhiteSpace($SelfPath) -or -not (Test-Path -LiteralPath $SelfPath -PathType Leaf)) {
        throw "Не удалось определить исходный файл Equicord Plugin Hub."
    }
    $copy = Join-Path $DataDir "EquicordPluginHub.exe"
    $sourcePath = [IO.Path]::GetFullPath($SelfPath)
    $targetPath = [IO.Path]::GetFullPath($copy)
    if (-not [string]::Equals($sourcePath, $targetPath, [StringComparison]::OrdinalIgnoreCase)) {
        Copy-Item -LiteralPath $SelfPath -Destination $copy -Force
    }
    if (-not (Test-Path -LiteralPath $copy -PathType Leaf)) {
        throw "Не удалось подготовить копию установщика для автообновления."
    }
    return $copy
}
function Enable-AutoUpdate {
    $copy = Save-SelfCopy
    $action = New-ScheduledTaskAction -Execute $copy -Argument "-auto"
    $t1 = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
    $t2 = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(5) -RepetitionInterval (New-TimeSpan -Hours 6) -RepetitionDuration (New-TimeSpan -Days 3650)
    $set = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 30) -MultipleInstances IgnoreNew
    $principal = New-ScheduledTaskPrincipal -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Limited
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger @($t1, $t2) -Settings $set -Principal $principal -Description "Автообновление Equicord и пользовательских плагинов. Запускается от имени текущего пользователя без повышения прав." -Force | Out-Null
    Ok "Автообновление включено: запуск от имени текущего пользователя при входе и каждые 6 часов."
}
function Find-Discord {
    $roots = foreach ($n in 'Discord', 'DiscordPTB', 'DiscordCanary') { Join-Path $env:LOCALAPPDATA $n; Join-Path $env:ProgramData "$env:USERNAME\$n" }
    return @($roots | Where-Object { Get-ChildItem $_ -Directory -Filter "app-*" -ErrorAction SilentlyContinue | Where-Object { Test-Path (Join-Path $_.FullName "resources") } })
}
function Get-PatchedDiscord {
    return @(Find-Discord | Where-Object {
        $last = Get-ChildItem $_ -Directory -Filter "app-*" | Sort-Object { try { [version]($_.Name -replace '^app-', '') } catch { [version]"0.0" } } | Select-Object -Last 1
        Test-Path (Join-Path $last.FullName "resources\_app.asar")
    })
}
function Inject-Equicord($eq, $cfg) {
    $found = @(Find-Discord)
    if (-not $found.Count) { throw "Discord не найден. Установите его с discord.com/download, войдите и повторите." }
    if (Test-IsAdmin) { Warn "Лаунчер запущен от администратора, лучше запускать обычным образом." }
    foreach ($d in $found) {
        Info "Внедряю Equicord в $d"
        Run node @("scripts/runInstaller.mjs", "--", "--install", "--location", $d) $eq
    }
    if (-not @(Get-PatchedDiscord).Count) { throw "Внедрение не удалось, подробности в журнале." }
    $cfg.injected = $true
    $cfg.discordVersion = Get-DiscordVersion
    Save-Config $cfg
    Ok "Equicord применён к Discord."
}
Use-LocalTools
try {
    if ($Auto) { Invoke-Auto; exit 0 }
    $cfg = Load-Config
    if ($env:EQ_SET -eq '1') {
        $cfg.pluginSource = if ($env:EQ_SOURCE) { $env:EQ_SOURCE } else { $DefaultSource }
        $cfg.proxy = [string]$env:EQ_PROXY
        $cfg.autoNew = $env:EQ_AUTONEW -eq '1'
        Save-Config $cfg
    }
    if ($Action -eq 'setup' -and $env:EQ_PROXY) { $cfg.proxy = $env:EQ_PROXY; Save-Config $cfg }
    Apply-Proxy $cfg
    if ($Action -eq 'list' -or $Action -eq 'boot') {
        Write-Host "@@CFG|$($cfg.pluginSource)|$($cfg.proxy)|$([int]$cfg.autoNew)|$([int](Test-AutoEnabled))"
        if ($Action -eq 'boot') {
            if ($env:EQ_INSTALL -eq '1') { try { New-Shortcuts } catch { Warn "Не удалось создать ярлыки." } }
            Write-Host "@@STEP|0"; if (-not (Test-Cmd git)) { Install-Git }
            Write-Host "@@STEP|1"; if (-not (Test-Cmd node) -or (Get-NodeMajor) -lt 22) { Install-Node }
            Write-Host "@@STEP|2"; if (-not (Test-Cmd pnpm)) { Install-Pnpm }
            Write-Host "@@STEP|3"; [void](Get-EquicordDir $cfg)
            Write-Host "@@STEP|4"
        }
        $eq = $cfg.equicordPath
        $have = @()
        if ($eq) { $have = @(Get-ChildItem (Join-Path $eq "src\userplugins") -Directory -ErrorAction SilentlyContinue | ForEach-Object { $_.Name }) }
        $names = @(Find-PluginDirs (Open-Source (Get-SourceSpec $cfg)) | ForEach-Object { Split-Path $_ -Leaf })
        foreach ($n in $names) { Write-Host "@@PL|$n|$([int]($have -contains $n))" }
        foreach ($n in $have) { if ($names -notcontains $n -and $n -ne 'devBadge') { Write-Host "@@PL|$n|2" } }
    } elseif ($Action -eq 'setup') {
        Write-Host "@@STEP|0"; $d = @(Find-Discord)
        if (-not $d.Count) { throw "Discord не найден. Установите его с discord.com/download, войдите и нажмите «Повторить»." }
        Info "Найден Discord: $($d -join ', ')"
        Write-Host "@@STEP|1"; if (-not (Test-Cmd git)) { Install-Git }
        Write-Host "@@STEP|2"; if (-not (Test-Cmd node) -or (Get-NodeMajor) -lt 22) { Install-Node }
        Write-Host "@@STEP|3"; if (-not (Test-Cmd pnpm)) { Install-Pnpm }
        Write-Host "@@STEP|4"; $eq = Get-EquicordDir $cfg
        Write-Host "@@STEP|5"; [void](Sync-Plugins $eq $cfg (Open-Source (Get-SourceSpec $cfg)) $null); Save-Config $cfg
        Write-Host "@@STEP|6"; Build-Equicord $eq $cfg
        Write-Host "@@STEP|7"; Inject-Equicord $eq $cfg
        Write-Host "@@STEP|8"
        try { New-Shortcuts; if ($env:EQ_AUTOUPD -eq '1') { Enable-AutoUpdate } } catch { Warn "Ярлык или автообновление настроить не удалось." }
        Set-Content (Join-Path $DataDir "setup.done") (Get-Date)
    } elseif ($Action -eq 'check') {
        $eq = $cfg.equicordPath
        if (-not $eq -or -not (Test-PathDriveAvailable $eq) -or -not (Test-PathSafe (Join-Path $eq "package.json"))) { }
        elseif (-not (Test-Cmd git) -or -not (Test-Cmd node) -or (Get-NodeMajor) -lt 22 -or -not (Test-Cmd pnpm)) { }
        else {
            $core = Test-CoreUpdateAvailable $eq $cfg
            $root = Open-Source (Get-SourceSpec $cfg)
            $managed = @($cfg.hashes.Keys)
            $plUpd = @()
            foreach ($n in $managed) {
                $d = Join-Path $root $n
                if ((Test-PathSafe $d) -and $cfg.hashes[$n] -ne (Get-DirHash $d)) { $plUpd += $n }
            }
            $devFile = Join-Path $eq "src\userplugins\devBadge\index.ts"
            $want = (($DevBadgeCode -replace "`r`n", "`n").TrimEnd()) + "`n"
            $devOk = (Test-Path $devFile) -and (([IO.File]::ReadAllText($devFile) -replace "`r`n", "`n") -eq $want)
            if (-not $devOk) { $plUpd += "devBadge" }
            $all = @(Find-PluginDirs $root | ForEach-Object { Split-Path $_ -Leaf })
            $new = @($all | Where-Object { $managed -notcontains $_ })
            if ($cfg.autoNew -and $new.Count -gt 0) {
                [void](Sync-Plugins $eq $cfg $root $new)
                Save-Config $cfg
                Build-Equicord $eq $cfg
                $new = @()
            }
            Write-Host "@@COREUPD|$([int]$core)"
            foreach ($n in $plUpd) { Write-Host "@@PLUPD|$n" }
            foreach ($n in $new) { Write-Host "@@NEWPL|$n" }
            if ($cfg.injected -and -not @(Get-PatchedDiscord).Count) { Write-Host "@@MISSING|1" }
        }
    } elseif ($Action -eq 'applyupdates') {
        Ensure-Prereqs
        $eq = Get-EquicordDir $cfg
        [void](Do-Update $eq $cfg -OnlyManaged)
        if ($cfg.injected -and -not @(Get-PatchedDiscord).Count) { Inject-Equicord $eq $cfg }
    } elseif ($Action -eq 'addnew') {
        Ensure-Prereqs
        $eq = Get-EquicordDir $cfg
        $root = Open-Source (Get-SourceSpec $cfg)
        $managed = @($cfg.hashes.Keys)
        $all = @(Find-PluginDirs $root | ForEach-Object { Split-Path $_ -Leaf })
        $new = @($all | Where-Object { $managed -notcontains $_ })
        if ($new.Count -eq 0) { Ok "Новых плагинов нет." }
        else { [void](Sync-Plugins $eq $cfg $root $new); Save-Config $cfg; Build-And-Inject $eq $cfg }
    } elseif ($Action -eq 'play') {
        if (-not (Start-Discord)) { throw "Discord не найден." }
    } elseif ($Action -eq 'settings') {
        if ($env:EQ_AUTOUPD -eq '1') { Ensure-Prereqs; Enable-AutoUpdate } else { Disable-AutoUpdate }
        Ok "Настройки сохранены."
    } elseif ($Action -eq 'shortcut') {
        New-Shortcuts
    } else {
        Ensure-Prereqs
        $eq = Get-EquicordDir $cfg
        switch ($Action) {
            'full'   { Full-Install $eq $cfg }
            'update' { [void](Do-Update $eq $cfg) }
            'repair' { if ((Install-DevBadge $eq) -or -not (Test-PathSafe (Join-Path $eq "dist"))) { Build-Equicord $eq $cfg }; Inject-Equicord $eq $cfg }
            'add'    { [void](Copy-Plugins $eq $cfg); Build-And-Inject $eq $cfg }
            'remove' { Remove-Plugins $eq $cfg; Build-Equicord $eq $cfg; if (-not @(Get-PatchedDiscord).Count) { Inject-Equicord $eq $cfg } }
        }
    }
} catch {
    Err (Get-RuError $_)
    exit 1
} finally { Remove-TempDirs }
