# VideoCompressor - пакетное сжатие видео с GUI. GPU (NVENC) + CPU (x264) работают параллельно.
# Оригинальное имя файла сохраняется, результат кладётся в папку "compressed" (или в выбранную).
# В консоли и в окне лога пишется, что файл ужат.

Add-Type -AssemblyName System.Windows.Forms, System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch {}

$here = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
function Find-Tool($n) {
    $p = Join-Path $here "$n.exe"
    if (Test-Path $p) { return $p }
    $c = Get-Command $n -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    return $null
}
$ffmpeg  = Find-Tool 'ffmpeg'
$ffprobe = Find-Tool 'ffprobe'
if (-not $ffmpeg) {
    [void][System.Windows.Forms.MessageBox]::Show("ffmpeg не найден. Положи ffmpeg.exe рядом со скриптом или добавь в PATH.", "Ошибка")
    exit 1
}
Write-Host "ffmpeg: $ffmpeg"

# ---------- Воркер (выполняется в отдельных потоках) ----------
$workerText = {
    param($q, $logq, $state, $mode, $ffmpeg, $ffprobe, $outRoot, $gpuCq, $cpuCrf, $threads, $preset, $scaleH, $fpsT, $replace)
    $item = $null
    while (-not $state.Cancel -and $q.TryDequeue([ref]$item)) {
        $p = $item.Path; $idx = $p   # ключ строки в списке = путь к файлу
        # файл убрали из очереди до старта - пропускаем; иначе помечаем как взятый в работу
        $skip = $false
        [System.Threading.Monitor]::Enter($state.Sync)
        try {
            if ($state.Skip.ContainsKey($p)) { $skip = $true } else { $state.Started[$p] = $true }
        } finally { [System.Threading.Monitor]::Exit($state.Sync) }
        if ($skip) { continue }
        $name   = [IO.Path]::GetFileNameWithoutExtension($p)
        $srcDir = [IO.Path]::GetDirectoryName($p)
        if ($replace) {
            # замена оригинала: кодируем во временный файл рядом, после успеха подменяем
            $final = Join-Path $srcDir ($name + '.mp4')
            $dst   = Join-Path $srcDir ($name + '.vc_tmp.mp4')
            if ($p -ine $final -and (Test-Path -LiteralPath $final)) {
                $logq.Enqueue("S|$idx|Пропущен (есть $name.mp4)"); $logq.Enqueue("L|Пропущен: рядом уже есть $name.mp4"); $logq.Enqueue("F|$idx"); continue
            }
            if ($ffprobe) {
                $mark = ''
                try { $mark = [string](& $ffprobe -v error -show_entries format_tags=comment -of csv=p=0 $p 2>$null | Select-Object -First 1) } catch {}
                if ($mark -like '*VideoCompressor*') {
                    $logq.Enqueue("S|$idx|Пропущен (уже ужат)"); $logq.Enqueue("L|Пропущен: уже ужат ранее: $name"); $logq.Enqueue("F|$idx"); continue
                }
            }
        } else {
            $dir = if ($outRoot) { $outRoot } else { Join-Path $srcDir 'compressed' }
            if ([IO.Path]::GetFullPath($dir).TrimEnd('\') -ieq $srcDir.TrimEnd('\')) { $dir = Join-Path $srcDir 'compressed' }
            New-Item -ItemType Directory -Force -Path $dir | Out-Null
            $dst = Join-Path $dir ($name + '.mp4')
            if (Test-Path $dst) { $logq.Enqueue("S|$idx|Пропущен (уже есть)"); $logq.Enqueue("L|Пропущен (уже есть): $name.mp4"); $logq.Enqueue("F|$idx"); continue }
        }

        $dur = 0.0
        if ($ffprobe) {
            try {
                $o = & $ffprobe -v error -show_entries format=duration -of csv=p=0 $p 2>$null | Select-Object -First 1
                [void][double]::TryParse([string]$o, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$dur)
            } catch {}
        }
        $vf = @()
        if ($scaleH -gt 0) {
            $h = 0
            if ($ffprobe) { try { $h = [int](& $ffprobe -v error -select_streams v:0 -show_entries stream=height -of csv=p=0 $p 2>$null | Select-Object -First 1) } catch {} }
            if ($h -eq 0 -or $h -gt $scaleH) { $vf += "scale=-2:${scaleH}:flags=fast_bilinear" }
        }
        if ($fpsT -gt 0 -and $ffprobe) {
            try {
                $r = [string](& $ffprobe -v error -select_streams v:0 -show_entries stream=r_frame_rate -of csv=p=0 $p 2>$null | Select-Object -First 1)
                $pr = $r.Trim().Split('/')
                $src = [double]$pr[0] / [double]$pr[1]
                if ($src -gt ($fpsT + 1)) { $vf += "fps=$fpsT" }
            } catch {}
        }
        $vfArg = ''
        if ($vf.Count -gt 0) { $vfArg = '-vf "' + ($vf -join ',') + '"' }
        $tag = if ($mode -eq 'gpu') { 'GPU' } else { 'CPU' }
        $logq.Enqueue("L|[$tag] Старт: $name")
        $ok = $false
        if ($ffprobe) {
            try {
                $inf = & $ffprobe -v error -select_streams v:0 -show_entries stream=codec_name,pix_fmt,width,height -of csv=p=0 $p 2>$null | Select-Object -First 1
                $logq.Enqueue("L|  инфо о видео: $inf")
            } catch {}
        }
        if ($mode -eq 'gpu') {
            # небольшая случайная пауза: одновременное открытие NVENC-сессий иногда падает с "Could not open encoder"
            Start-Sleep -Milliseconds (Get-Random -Minimum 300 -Maximum 2500)
            $attempts = @(
                @{ Enc = 'nvfull';   Hw = $true;  Audio = '-c:a copy' },
                @{ Enc = 'nvfull';   Hw = $false; Audio = '-c:a copy'; Delay = 3 },
                @{ Enc = 'nvsimple'; Hw = $false; Audio = '-c:a copy'; Delay = 3 },
                @{ Enc = 'x264';     Hw = $false; Audio = '-c:a copy' },
                @{ Enc = 'x264';     Hw = $false; Audio = '-c:a aac -b:a 192k' }
            )
        } else {
            $attempts = @(
                @{ Enc = 'x264'; Hw = $false; Audio = '-c:a copy' },
                @{ Enc = 'x264'; Hw = $false; Audio = '-c:a aac -b:a 192k' }
            )
        }
        $errText = ''
        foreach ($at in $attempts) {
            $audio = $at.Audio
            if ($state.Cancel) { break }
            if ($at.Delay) { Start-Sleep -Seconds $at.Delay }
            $hwArg = if ($at.Hw) { '-hwaccel cuda ' } else { '' }
            $head = "${hwArg}-i `"$p`" -map 0:v:0 -map 0:a? $vfArg"
            switch ($at.Enc) {
                'nvfull'   { $v = "$head -c:v h264_nvenc -preset $preset -rc vbr -cq $gpuCq -b:v 0" }
                'nvsimple' { $v = "$head -c:v h264_nvenc -preset p4 -cq $gpuCq" }
                default    { $v = "$head -c:v libx264 -preset veryfast -crf $cpuCrf -threads $threads" }
            }
            $argLine = "-y -hide_banner -loglevel error -nostats -progress pipe:1 $v $audio -metadata comment=VideoCompressor -movflags +faststart `"$dst`""
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = $ffmpeg
            $psi.Arguments = $argLine
            $psi.UseShellExecute = $false
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.CreateNoWindow = $true
            $proc = [System.Diagnostics.Process]::Start($psi)
            $errTask = $proc.StandardError.ReadToEndAsync()
            if ($mode -eq 'cpu') { try { $proc.PriorityClass = 'BelowNormal' } catch {} }
            [void]$state.Procs.Add($proc)
            $last = -1
            while (-not $proc.StandardOutput.EndOfStream) {
                $line = $proc.StandardOutput.ReadLine()
                if ($line -like 'out_time_us=*' -and $dur -gt 0) {
                    $us = 0L
                    if ([long]::TryParse($line.Substring(12), [ref]$us)) {
                        $pct = [int][math]::Min(99, ($us / 1000000.0) / $dur * 100)
                        if ($pct -ne $last) { $last = $pct; $logq.Enqueue("S|$idx|[$tag] $pct%") }
                    }
                }
            }
            $proc.WaitForExit()
            $code = $proc.ExitCode
            if ($code -eq 0) { $ok = $true; break }
            try { $errText = [string]$errTask.Result } catch {}
            # причина обычно в первых строках ошибки, а не в последних
            $tail = (($errText -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -First 4) -join ' | ')
            $logq.Enqueue("L|  ! ffmpeg код $code, пробую другой способ. $tail")
            $logq.Enqueue("L|    команда: ffmpeg " + ($argLine -replace '-progress pipe:1 ', '' -replace [regex]::Escape($p), '<вход>' -replace [regex]::Escape($dst), '<выход>'))
            if (Test-Path $dst) { Remove-Item $dst -Force -ErrorAction SilentlyContinue }
        }
        if ($state.Cancel) {
            if (Test-Path $dst) { Remove-Item $dst -Force -ErrorAction SilentlyContinue }
            $logq.Enqueue("S|$idx|Отменено")
        } elseif ($ok) {
            $a = [math]::Round((Get-Item -LiteralPath $p).Length / 1MB)
            $b = [math]::Round((Get-Item -LiteralPath $dst).Length / 1MB)
            $d = if ($a -gt 0) { [math]::Round(100 - $b * 100 / $a) } else { 0 }
            $keep = $false
            if ($replace) {
                $lenA = (Get-Item -LiteralPath $p).Length; $lenB = (Get-Item -LiteralPath $dst).Length
                try {
                    if ($lenB -ge $lenA) {
                        Remove-Item -LiteralPath $dst -Force -ErrorAction SilentlyContinue
                        $keep = $true
                    } else {
                        Move-Item -LiteralPath $dst -Destination $final -Force -ErrorAction Stop
                        if ($p -ine $final) { Remove-Item -LiteralPath $p -Force -ErrorAction Stop }
                    }
                } catch {
                    $logq.Enqueue("L|✘ Не удалось заменить оригинал ($name): $($_.Exception.Message)")
                    $logq.Enqueue("S|$idx|Ошибка замены"); $logq.Enqueue("F|$idx"); continue
                }
            }
            if ($keep) {
                $logq.Enqueue("S|$idx|Оставлен оригинал (ужатый не меньше)")
                $logq.Enqueue("L|= Оставлен оригинал: $name (после сжатия не стало меньше)")
            } else {
                $what = if ($replace) { 'ЗАМЕНЁН' } else { 'УЖАТ' }
                $logq.Enqueue("S|$idx|Ужат ✔  $a → $b МБ (-$d%)")
                $logq.Enqueue("L|✔ ${what}: $name.mp4   $a МБ → $b МБ (-$d%)  [$tag]")
            }
        } else {
            $logq.Enqueue("S|$idx|Ошибка")
            $logq.Enqueue("L|✘ Ошибка при сжатии: $name")
        }
        $logq.Enqueue("F|$idx")
    }
}

# ---------- Интерфейс ----------
$form = New-Object System.Windows.Forms.Form
$version = '1.0.2'
$form.Text = "Video Compressor $version — GPU + CPU"
$form.Size = New-Object System.Drawing.Size(940, 800)
$form.StartPosition = 'CenterScreen'
$form.Font = New-Object System.Drawing.Font('Segoe UI', 9)
$form.MinimumSize = New-Object System.Drawing.Size(760, 560)

function New-Btn($text, $x, $y, $w) {
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $text; $b.Location = New-Object System.Drawing.Point($x, $y); $b.Size = New-Object System.Drawing.Size($w, 30)
    $form.Controls.Add($b); return $b
}
$btnAdd    = New-Btn 'Добавить видео…' 12 10 140
$btnRemove = New-Btn 'Убрать выбранные' 160 10 140
$btnClear  = New-Btn 'Очистить' 308 10 100

$lv = New-Object System.Windows.Forms.ListView
$lv.View = 'Details'; $lv.FullRowSelect = $true; $lv.GridLines = $true; $lv.AllowDrop = $true
$lv.Location = New-Object System.Drawing.Point(12, 48)
$lv.Size = New-Object System.Drawing.Size(900, 270)
$lv.Anchor = 'Top,Left,Right'
[void]$lv.Columns.Add('Файл', 400)
[void]$lv.Columns.Add('Размер', 90)
[void]$lv.Columns.Add('Статус', 380)
$form.Controls.Add($lv)

$gb = New-Object System.Windows.Forms.GroupBox
$gb.Text = 'Настройки'; $gb.Location = New-Object System.Drawing.Point(12, 326); $gb.Size = New-Object System.Drawing.Size(900, 180); $gb.Anchor = 'Top,Left,Right'
$form.Controls.Add($gb)

function New-Lbl($text, $x, $y, $parent) {
    $l = New-Object System.Windows.Forms.Label; $l.Text = $text; $l.AutoSize = $true
    $l.Location = New-Object System.Drawing.Point($x, $y); $parent.Controls.Add($l); return $l
}
[void](New-Lbl 'Папка результата (пусто = "compressed"):' 12 22 $gb)
$txtOut = New-Object System.Windows.Forms.TextBox
$txtOut.Location = New-Object System.Drawing.Point(12, 42); $txtOut.Size = New-Object System.Drawing.Size(740, 24); $txtOut.Anchor = 'Top,Left,Right'
$gb.Controls.Add($txtOut)
$btnBrowse = New-Object System.Windows.Forms.Button
$btnBrowse.Text = 'Обзор…'; $btnBrowse.Location = New-Object System.Drawing.Point(762, 40); $btnBrowse.Size = New-Object System.Drawing.Size(120, 28); $btnBrowse.Anchor = 'Top,Right'
$gb.Controls.Add($btnBrowse)
$chkReplace = New-Object System.Windows.Forms.CheckBox
$chkReplace.Text = 'Заменять оригиналы (без папки compressed)'; $chkReplace.AutoSize = $true
$chkReplace.ForeColor = [System.Drawing.Color]::Firebrick
$chkReplace.Location = New-Object System.Drawing.Point(440, 20)
$gb.Controls.Add($chkReplace)
$chkReplace.Add_CheckedChanged({ $txtOut.Enabled = -not $chkReplace.Checked; $btnBrowse.Enabled = -not $chkReplace.Checked })

function Row-Add($ctrl, [ref]$x, $y, $gap) {
    $ctrl.Location = New-Object System.Drawing.Point($x.Value, $y)
    $gb.Controls.Add($ctrl)
    $x.Value = $ctrl.Right + $gap
}
function Mk-Lbl($t) { $l = New-Object System.Windows.Forms.Label; $l.Text = $t; $l.AutoSize = $true; return $l }
function Mk-Num($min, $max, $val) {
    $n = New-Object System.Windows.Forms.NumericUpDown
    $n.Minimum = $min; $n.Maximum = $max; $n.Value = $val; $n.Size = New-Object System.Drawing.Size(52, 24); return $n
}

# строка 1: GPU
$x = 12; $y1 = 78
$l = Mk-Lbl 'GPU CQ (больше = меньше файл):'; $l.Top = $y1 + 4; Row-Add $l ([ref]$x) $($y1 + 4) 8
$numGpu = Mk-Num 15 40 28; Row-Add $numGpu ([ref]$x) $y1 24
$l = Mk-Lbl 'Потоков на GPU:'; Row-Add $l ([ref]$x) $($y1 + 4) 8
$numGpuJobs = Mk-Num 1 4 2; Row-Add $numGpuJobs ([ref]$x) $y1 24
$chkTurbo = New-Object System.Windows.Forms.CheckBox
$chkTurbo.Text = 'ТУРБО (быстрейший пресет NVENC, файл чуть больше)'; $chkTurbo.AutoSize = $true
Row-Add $chkTurbo ([ref]$x) $($y1 + 3) 0

# строка 2: CPU
$x = 12; $y2 = 110
$chkCpu = New-Object System.Windows.Forms.CheckBox
$chkCpu.Text = 'Использовать и CPU'; $chkCpu.Checked = $true; $chkCpu.AutoSize = $true
Row-Add $chkCpu ([ref]$x) $($y2 + 2) 24
$l = Mk-Lbl 'Потоков CPU:'; Row-Add $l ([ref]$x) $($y2 + 4) 8
$numThr = Mk-Num 1 ([Environment]::ProcessorCount) ([math]::Max(1, [math]::Min(6, [Environment]::ProcessorCount - 2))); Row-Add $numThr ([ref]$x) $y2 24
$l = Mk-Lbl 'CRF CPU:'; Row-Add $l ([ref]$x) $($y2 + 4) 8
$numCrf = Mk-Num 18 35 26; Row-Add $numCrf ([ref]$x) $y2 0

# строка 3: супер-ужатие
$x = 12; $y3 = 142
$chkSuper = New-Object System.Windows.Forms.CheckBox
$chkSuper.Text = 'СУПЕР-УЖАТИЕ'; $chkSuper.AutoSize = $true; $chkSuper.Font = New-Object System.Drawing.Font('Segoe UI', 9, [System.Drawing.FontStyle]::Bold)
Row-Add $chkSuper ([ref]$x) $($y3 + 2) 24
$chk720 = New-Object System.Windows.Forms.CheckBox
$chk720.Text = 'Снизить до 720p'; $chk720.Checked = $true; $chk720.Enabled = $false; $chk720.AutoSize = $true
Row-Add $chk720 ([ref]$x) $($y3 + 2) 24
$chk30 = New-Object System.Windows.Forms.CheckBox
$chk30.Text = 'Макс. 30 fps'; $chk30.Checked = $true; $chk30.Enabled = $false; $chk30.AutoSize = $true
Row-Add $chk30 ([ref]$x) $($y3 + 2) 24
$lblSuper = Mk-Lbl '(в этом режиме качество ещё чуть ниже: CQ/CRF +2)'; $lblSuper.ForeColor = [System.Drawing.Color]::Gray
Row-Add $lblSuper ([ref]$x) $($y3 + 5) 0
$chkSuper.Add_CheckedChanged({ $chk720.Enabled = $chkSuper.Checked; $chk30.Enabled = $chkSuper.Checked })

$btnStart = New-Btn 'Сжать всё' 12 516 140
$btnStart.BackColor = [System.Drawing.Color]::FromArgb(40, 160, 90); $btnStart.ForeColor = [System.Drawing.Color]::White
$btnStop  = New-Btn 'Стоп' 160 516 100
$btnStop.Enabled = $false

$bar = New-Object System.Windows.Forms.ProgressBar
$bar.Location = New-Object System.Drawing.Point(272, 520); $bar.Size = New-Object System.Drawing.Size(640, 22); $bar.Anchor = 'Top,Left,Right'
$form.Controls.Add($bar)

$txtLog = New-Object System.Windows.Forms.TextBox
$txtLog.Multiline = $true; $txtLog.ReadOnly = $true; $txtLog.ScrollBars = 'Vertical'
$txtLog.BackColor = [System.Drawing.Color]::Black; $txtLog.ForeColor = [System.Drawing.Color]::LightGreen
$txtLog.Font = New-Object System.Drawing.Font('Consolas', 9.5)
$txtLog.Location = New-Object System.Drawing.Point(12, 554); $txtLog.Size = New-Object System.Drawing.Size(900, 150)
$txtLog.Anchor = 'Top,Bottom,Left,Right'
$form.Controls.Add($txtLog)

# ---------- Логика ----------
$exts = '.mp4', '.mkv', '.mov', '.avi', '.webm', '.m4v', '.flv', '.ts'
$script:running = $false
$script:logq = New-Object 'System.Collections.Concurrent.ConcurrentQueue[string]'
$script:state = [hashtable]::Synchronized(@{
    Cancel = $false
    Procs  = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
    Sync   = New-Object object
    Skip   = [hashtable]::Synchronized(@{})      # убранные из очереди до старта
    Started = [hashtable]::Synchronized(@{})     # файлы, взятые в обработку
})
$script:rows = @{}                                # путь -> строка списка
$script:jobs = @()
$script:total = 0; $script:done = 0

function Log($t) {
    $txtLog.AppendText($t + "`r`n")
    Write-Host $t
}
function Add-Files($paths) {
    foreach ($p in $paths) {
        if (Test-Path -LiteralPath $p -PathType Container) { Add-Files (Get-ChildItem -LiteralPath $p -File | ForEach-Object FullName); continue }
        if ($exts -notcontains [IO.Path]::GetExtension($p).ToLower()) { continue }
        $dup = $false
        foreach ($it in $lv.Items) { if ($it.Tag -eq $p) { $dup = $true; break } }
        if ($dup) { continue }
        $mb = [math]::Round((Get-Item -LiteralPath $p).Length / 1MB)
        $li = New-Object System.Windows.Forms.ListViewItem([IO.Path]::GetFileName($p))
        [void]$li.SubItems.Add("$mb МБ"); [void]$li.SubItems.Add('В очереди')
        $li.Tag = $p
        [void]$lv.Items.Add($li)
        $script:rows[[string]$p] = $li
    }
}

# Убрать выбранные: из очереди можно и во время работы, пока файл ещё не взят в обработку
function Remove-Selected {
    foreach ($i in @($lv.SelectedItems)) {
        $p = [string]$i.Tag
        $st = $i.SubItems[2].Text
        if ($script:running -and $st -like 'В очереди*') {
            $ok = $false
            [System.Threading.Monitor]::Enter($script:state.Sync)
            try {
                if (-not $script:state.Started.ContainsKey($p)) { $script:state.Skip[$p] = $true; $ok = $true }
            } finally { [System.Threading.Monitor]::Exit($script:state.Sync) }
            if (-not $ok) { Log "Уже обрабатывается, не убрать: $($i.Text) (остановить - кнопка Стоп)"; continue }
            $script:total--
            $bar.Maximum = [math]::Max(1, $script:total)
        } elseif ($script:running -and $script:state.Started.ContainsKey($p) -and $st -match '^\[(GPU|CPU)\]|^Обработка') {
            Log "Уже обрабатывается, не убрать: $($i.Text) (остановить - кнопка Стоп)"
            continue
        }
        $script:rows.Remove($p)
        $lv.Items.Remove($i)
    }
}

$btnAdd.Add_Click({
    $dlg = New-Object System.Windows.Forms.OpenFileDialog
    $dlg.Multiselect = $true
    $dlg.Filter = 'Видео|*.mp4;*.mkv;*.mov;*.avi;*.webm;*.m4v;*.flv;*.ts|Все файлы|*.*'
    if ($dlg.ShowDialog() -eq 'OK') { Add-Files $dlg.FileNames }
})
$btnRemove.Add_Click({ Remove-Selected })
$lv.Add_KeyDown({ if ($_.KeyCode -eq 'Delete') { Remove-Selected } })
$btnClear.Add_Click({ if (-not $script:running) { $lv.Items.Clear(); $script:rows.Clear() } })
$btnBrowse.Add_Click({
    $fb = New-Object System.Windows.Forms.FolderBrowserDialog
    if ($fb.ShowDialog() -eq 'OK') { $txtOut.Text = $fb.SelectedPath }
})
$lv.Add_DragEnter({ if ($_.Data.GetDataPresent([Windows.Forms.DataFormats]::FileDrop)) { $_.Effect = 'Copy' } })
$lv.Add_DragDrop({ Add-Files ($_.Data.GetData([Windows.Forms.DataFormats]::FileDrop)) })

function Set-Running($r) {
    $script:running = $r
    $btnStart.Enabled = -not $r; $btnStop.Enabled = $r
    $btnAdd.Enabled = -not $r; $btnClear.Enabled = -not $r   # "Убрать выбранные" работает и во время сжатия
}

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 250
$timer.Add_Tick({
    $m = $null
    while ($script:logq.TryDequeue([ref]$m)) {
        $parts = $m.Split('|', 3)
        switch ($parts[0]) {
            'L' { Log $m.Substring(2) }
            'S' { $row = $script:rows[$parts[1]]; if ($row) { $row.SubItems[2].Text = $parts[2] } }
            'F' { $script:done++; $bar.Value = [math]::Min($bar.Maximum, $script:done) }
        }
    }
    if ($script:running -and $script:jobs.Count -gt 0 -and -not ($script:jobs | Where-Object { -not $_.Handle.IsCompleted })) {
        foreach ($j in $script:jobs) { try { $j.PS.EndInvoke($j.Handle) } catch {}; $j.PS.Dispose(); $j.RS.Close() }
        $script:jobs = @()
        Set-Running $false
        if ($script:state.Cancel) { Log '--- Остановлено ---' } else { Log '=== Всё готово: все видео ужаты ===' }
    }
})
$timer.Start()

$btnStart.Add_Click({
    if ($lv.Items.Count -eq 0) { [void][System.Windows.Forms.MessageBox]::Show('Добавь видео (кнопка или перетащи файлы в список).'); return }
    if ($chkReplace.Checked) {
        $ans = [System.Windows.Forms.MessageBox]::Show("Оригиналы будут ЗАМЕНЕНЫ ужатыми файлами. Вернуть их потом нельзя.`n`nПродолжить?", 'Замена оригиналов', 'YesNo', 'Warning', 'Button2')
        if ($ans -ne 'Yes') { return }
    }
    Save-Settings
    $script:state.Cancel = $false; $script:state.Procs.Clear()
    $script:state.Skip.Clear(); $script:state.Started.Clear()
    $q = New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]'
    $n = 0
    for ($i = 0; $i -lt $lv.Items.Count; $i++) {
        $st = $lv.Items[$i].SubItems[2].Text
        if ($st -like 'Ужат*' -or $st -like 'Оставлен*') { continue }
        $lv.Items[$i].SubItems[2].Text = 'В очереди'
        $q.Enqueue([pscustomobject]@{ Path = [string]$lv.Items[$i].Tag }); $n++
    }
    if ($n -eq 0) { Log 'Нечего сжимать - все файлы уже ужаты.'; return }
    $script:total = $n; $script:done = 0
    $bar.Minimum = 0; $bar.Maximum = $n; $bar.Value = 0
    $outRoot = $txtOut.Text.Trim()
    Set-Running $true
    Log "=== Старт: файлов $n ==="
    $modes = @(); for ($g = 0; $g -lt [int]$numGpuJobs.Value; $g++) { $modes += 'gpu' }; if ($chkCpu.Checked) { $modes += 'cpu' }
    $sup = $chkSuper.Checked
    $scaleH = if ($sup -and $chk720.Checked) { 720 } else { 0 }
    $fpsT = if ($sup -and $chk30.Checked) { 30 } else { 0 }
    $bump = if ($sup) { 2 } else { 0 }
    $preset = if ($chkTurbo.Checked) { 'p1' } else { 'p4' }
    $script:jobs = @()
    foreach ($mode in $modes) {
        $rs = [runspacefactory]::CreateRunspace(); $rs.Open()
        $ps = [powershell]::Create(); $ps.Runspace = $rs
        [void]$ps.AddScript($workerText.ToString())
        foreach ($a in @($q, $script:logq, $script:state, $mode, $ffmpeg, $ffprobe, $outRoot, ([int]$numGpu.Value + $bump), ([int]$numCrf.Value + $bump), [int]$numThr.Value, $preset, $scaleH, $fpsT, [bool]$chkReplace.Checked)) { [void]$ps.AddArgument($a) }
        $script:jobs += [pscustomobject]@{ PS = $ps; RS = $rs; Handle = $ps.BeginInvoke() }
    }
})
$btnStop.Add_Click({
    $script:state.Cancel = $true
    foreach ($p in @($script:state.Procs)) { try { if (-not $p.HasExited) { $p.Kill() } } catch {} }
    Log 'Останавливаю…'
})
# ---------- Сохранение настроек ----------
$settingsFile = Join-Path $here 'VideoCompressor.settings.json'
function Save-Settings {
    try {
        [pscustomobject]@{
            OutDir = $txtOut.Text; GpuCq = [int]$numGpu.Value; GpuJobs = [int]$numGpuJobs.Value; Turbo = $chkTurbo.Checked
            UseCpu = $chkCpu.Checked; CpuThreads = [int]$numThr.Value; CpuCrf = [int]$numCrf.Value
            Super = $chkSuper.Checked; P720 = $chk720.Checked; Fps30 = $chk30.Checked; Replace = $chkReplace.Checked
        } | ConvertTo-Json | Set-Content -LiteralPath $settingsFile -Encoding UTF8
    } catch {}
}
function Set-Num($ctl, $v) { try { $ctl.Value = [math]::Max($ctl.Minimum, [math]::Min($ctl.Maximum, [decimal]$v)) } catch {} }
function Load-Settings {
    if (-not (Test-Path -LiteralPath $settingsFile)) { return }
    try {
        $c = Get-Content -LiteralPath $settingsFile -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($null -ne $c.OutDir) { $txtOut.Text = [string]$c.OutDir }
        if ($null -ne $c.GpuCq) { Set-Num $numGpu $c.GpuCq }
        if ($null -ne $c.GpuJobs) { Set-Num $numGpuJobs $c.GpuJobs }
        if ($null -ne $c.Turbo) { $chkTurbo.Checked = [bool]$c.Turbo }
        if ($null -ne $c.UseCpu) { $chkCpu.Checked = [bool]$c.UseCpu }
        if ($null -ne $c.CpuThreads) { Set-Num $numThr $c.CpuThreads }
        if ($null -ne $c.CpuCrf) { Set-Num $numCrf $c.CpuCrf }
        if ($null -ne $c.P720) { $chk720.Checked = [bool]$c.P720 }
        if ($null -ne $c.Fps30) { $chk30.Checked = [bool]$c.Fps30 }
        if ($null -ne $c.Super) { $chkSuper.Checked = [bool]$c.Super }
        if ($null -ne $c.Replace) { $chkReplace.Checked = [bool]$c.Replace }
        $chk720.Enabled = $chkSuper.Checked; $chk30.Enabled = $chkSuper.Checked
    } catch {}
}
Load-Settings

$form.Add_FormClosing({
    Save-Settings
    $script:state.Cancel = $true
    foreach ($p in @($script:state.Procs)) { try { if (-not $p.HasExited) { $p.Kill() } } catch {} }
})

Log 'Перетащи видео в список или нажми "Добавить видео…". Имена файлов сохраняются, результат - в папке compressed.'
[void]$form.ShowDialog()
