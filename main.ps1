$config = Get-Content ".\config.json" | ConvertFrom-Json

$start = Get-Date $config.startDate
$end = if ($config.endDate -eq "today") { Get-Date } else { Get-Date $config.endDate }

$base = $config.outputDirectory
New-Item -ItemType Directory -Force -Path $base | Out-Null

$logDir = Join-Path $base "logs"
New-Item -ItemType Directory -Force -Path $logDir | Out-Null

$runId = Get-Date -Format "yyyy-MM-dd_HH-mm-ss"
$log = Join-Path $logDir "log_$runId.txt"

$edge = $config.edgePaths | Where-Object { Test-Path $_ } | Select-Object -First 1
if (-not $edge) { Write-Host "Microsoft Edge not found."; exit }

function Log($msg) {
    Add-Content $log "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $msg"
}

function CleanupTmp($path) {
    if ($path -and (Test-Path $path)) {
        Remove-Item $path -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function CleanupAllTmp {
    Get-ChildItem $env:TEMP -Directory -Filter "metro_kv_*" -ErrorAction SilentlyContinue |
        Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
}

function CleanupEdgeProcesses {
    Get-Process msedge -ErrorAction SilentlyContinue |
        Where-Object { $_.MainWindowTitle -eq "" } |
        Stop-Process -Force -ErrorAction SilentlyContinue
}

function RefreshExistingDates {
    $set = [System.Collections.Generic.HashSet[string]]::new()
    Get-ChildItem $base -Recurse -File -Filter "*.pdf" -ErrorAction SilentlyContinue | ForEach-Object {
        if ($_.Name -match '\d{4}-\d{2}-\d{2}') {
            [void]$set.Add($matches[0])
        }
    }
    return $set
}

Log "RUN_STARTED"
$existingDates = RefreshExistingDates

try {
    for ($d = $start; $d -le $end; $d = $d.AddDays(1)) {
        if ($config.skipWeekends -and $d.DayOfWeek -in "Saturday","Sunday") { continue }

        $du = $d.ToString("dd.MM.yyyy")
        $df = $d.ToString("yyyy-MM-dd")

        if ($existingDates.Contains($df)) { continue }

        $tmp = Join-Path $env:TEMP "metro_kv_$df"
        CleanupTmp $tmp
        New-Item -ItemType Directory -Force -Path $tmp | Out-Null

        try {
            $pageUrl = "$($config.baseUrl)/default.aspx?d=$du`&e=$($config.edition)"
            $html = (Invoke-WebRequest $pageUrl -UseBasicParsing -ErrorAction Stop).Content

            $titleDate = $null
            if ($html -match '(\d{1,2})\.\s*(\d{1,2})\.\s*(\d{4})') {
                $titleDate = Get-Date ("{0}-{1}-{2}" -f $matches[3], $matches[2], $matches[1])
            }

            if (-not $titleDate) {
                CleanupTmp $tmp
                continue
            }

            $realDu = $titleDate.ToString("dd.MM.yyyy")
            $realDf = $titleDate.ToString("yyyy-MM-dd")

            if ($existingDates.Contains($realDf)) {
                CleanupTmp $tmp
                continue
            }

            $yearDir = Join-Path $base $titleDate.ToString("yyyy")
            New-Item -ItemType Directory -Force -Path $yearDir | Out-Null

            $pdfName = $config.fileNamePattern.Replace("{date}", $realDf)
            $pdf = Join-Path $yearDir $pdfName

            try {
                $jsUrl = "$($config.baseUrl)/file.aspx?n=$($config.publication)`&d=$realDu`&e=$($config.edition)`&t=js"
                $js = (Invoke-WebRequest $jsUrl -UseBasicParsing -ErrorAction Stop).Content
            }
            catch { $js = "" }

            $source = $html + "`n" + $js

            $urls = [regex]::Matches($source, 'urlHigh":"([^"]+)"') |
                ForEach-Object { $_.Groups[1].Value -replace '\\u0026','&' } |
                Where-Object { $_ -like "*file.aspx*" -and $_ -like "*p=*" } |
                Select-Object -Unique

            if ($urls.Count -eq 0) {
                $urls = [regex]::Matches($source, 'url":"([^"]+)"') |
                    ForEach-Object { $_.Groups[1].Value -replace '\\u0026','&' } |
                    Where-Object { $_ -like "*file.aspx*" -and $_ -like "*p=*" } |
                    Select-Object -Unique
            }

            if ($urls.Count -eq 0) {
                CleanupTmp $tmp
                continue
            }

            $imgs = @()
            $i = 1

            foreach ($u in $urls) {
                $pCode = if ($u -match 'p=([^&]+)') { $matches[1] } else { "page_$i" }
                $img = Join-Path $tmp ("{0:D2}_$pCode.jpg" -f $i)
                $url = if ($u.StartsWith("http")) { $u } else { "$($config.baseUrl)/$u" }

                try {
                    Invoke-WebRequest $url -OutFile $img -UseBasicParsing -ErrorAction Stop

                    if ((Get-Item $img).Length -lt $config.minimumImageSize) {
                        Remove-Item $img -Force
                        continue
                    }

                    $imgs += "<img src='$(([System.Uri]$img).AbsoluteUri)'>"
                    $i++
                }
                catch {}
            }

            if ($imgs.Count -eq 0) {
                CleanupTmp $tmp
                continue
            }

            $htmlFile = Join-Path $tmp "issue.html"
            $tmpPdf = Join-Path $tmp "issue.pdf"

            Set-Content $htmlFile @"
<!doctype html>
<html>
<head>
<meta charset="utf-8">
<style>
@page{size:A4;margin:0}
body{margin:0}
img{display:block;width:100%;height:auto;page-break-after:always}
</style>
</head>
<body>
$($imgs -join "`n")
</body>
</html>
"@ -Encoding UTF8

            $args = @(
                "--headless",
                "--disable-gpu",
                "--no-pdf-header-footer",
                "--print-to-pdf=$tmpPdf",
                ([System.Uri]$htmlFile).AbsoluteUri
            )

            $proc = Start-Process $edge -ArgumentList $args -WindowStyle Hidden -PassThru
            $proc.PriorityClass = "BelowNormal"
            $proc.WaitForExit()

            Start-Sleep -Seconds $config.delaySeconds

            if (!(Test-Path $tmpPdf)) {
                Log "PDF_ERROR $realDu"
                CleanupTmp $tmp
                continue
            }

            $h = Get-Content $tmpPdf -Encoding Byte -TotalCount 4

            if ($h[0] -eq 37 -and $h[1] -eq 80 -and $h[2] -eq 68 -and $h[3] -eq 70) {
                Move-Item $tmpPdf $pdf -Force
                [void]$existingDates.Add($realDf)

                Write-Host "OK $realDf ($($imgs.Count) pages)"
                Log "OK requested=$du real=$realDu $($imgs.Count) pages"
            }
            else {
                Log "INVALID_PDF $realDu"
            }

            CleanupTmp $tmp
        }
        catch {
            Log "DAY_ERROR requested=$du $($_.Exception.Message)"
            CleanupTmp $tmp
        }
    }
}
finally {
    CleanupAllTmp
    CleanupEdgeProcesses
    Log "RUN_FINISHED"
    Write-Host "Done. Log: $log"
}
