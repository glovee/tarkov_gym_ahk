#Requires AutoHotkey v2.0
#SingleInstance Force
; =====================================================================
;  Escape from Tarkov — мини-игра тренажёра в Убежище (жим гантелей)
;  Тонкая внешняя рамка сжимается к толстому шестиугольнику (зоне).
;  После каждой попытки зона сужается, а рамка летит быстрее.
;
;  Как работает:
;   • в начале раунда находит толстую рамку от центра и меряет её
;     толщину с долями пикселя (видно каждое сужение);
;   • снимает с экрана одну строку пикселей много раз за кадр, находит
;     центр тонкой рамки с долями пикселя и строит по всем замерам
;     прямую "положение(время)" — метод наименьших квадратов;
;   • заранее вычисляет точный момент клика и ждёт его по
;     высокоточному таймеру (а не "когда очередной замер покажет");
;   • после клика меряет, через сколько мс игра покрасила рамку —
;     это и есть задержка "клик → экран", из неё берётся упреждение;
;   • если видна застывшая красная рамка — дополнительно поправляет.
;
;  F8  — вкл/выкл     F9 — уточнить центр шестиугольника
;  F6 / F7 — поправка: клик раньше / позже на 2 мс
;  F11 — показать/скрыть панель     F10 — выход
;
;  Игра должна быть в режиме "Оконный без рамки" (Borderless).
; =====================================================================

CoordMode "Pixel", "Screen"
SendMode "Input"
ProcessSetPriority "High"
DllCall("winmm\timeBeginPeriod", "UInt", 1)

; ---------- Настройки ----------
LEAD_START   := 25     ; упреждение до первого замера задержки, мс
OFFSET_MS    := 0      ; ручная/автоматическая поправка к упреждению, мс (+ = раньше)
WHITE_MIN    := 140    ; порог "белого" (0-255); даже рамка в 1 px даёт ~180
AUTO_TUNE    := true   ; автоподбор упреждения
TUNE_K       := 0.6    ; доля исправления по застывшей рамке
LAT_KEEP     := 7      ; по скольким последним кликам считать задержку (медиана)
ZONE_SAMPLES := 3      ; сколько замеров зоны усреднять в начале раунда
COMMIT_MS    := 45     ; за сколько мс до клика перестать мерить и ждать по таймеру
CX_RATIO     := 0.4996 ; центр шестиугольника по X (доля ширины)  — снято с видео
CY_RATIO     := 0.7493 ; центр шестиугольника по Y (доля высоты)
SCALE        := A_ScreenHeight / 720
SCAN_FROM    := 0.030  ; откуда искать рамку от центра (за значком мыши), доля высоты
SCAN_TO      := 0.180  ; докуда искать
MAX_THICK    := 0.025  ; толще — это не рамка
NARROW_EPS   := 0.35 * SCALE
SHRINK_EPS   := 1.5 * SCALE

; ---------- Состояние ----------
global enabled := false, calibrated := false
global hexCX := 0, rowY := 0, stripX := 0, stripW := 0
global ringIn := 0, ringOut := 0, peakX := 0
global zoneW := 0, zoneC := 0, zoneR := 0
global roundActive := false, zsamples := []
global prevW := "", prevR := "", startW := "", narrowCount := 0, zoneEvent := "—", zoneEventTick := 0
global state := "Ожидание", lastSpeed := 0, cntOk := 0, cntFail := 0, lastResult := "—", lastErr := ""
global latHist := [], latency := "", leadNow := LEAD_START, fitRms := ""
global refreshMs := GetRefreshMs()

DefaultGeometry()
CapInit()
BuildGui()
SetTimer UpdateGui, 100
OnExit (*) => (CapFree(), DllCall("winmm\timeEndPeriod", "UInt", 1))

F8:: Toggle()
F9:: Calibrate()
F6:: ChangeOffset(+2)
F7:: ChangeOffset(-2)
F10:: ExitApp
F11:: {
    global ui
    if DllCall("IsWindowVisible", "Ptr", ui.Hwnd)
        ui.Hide()
    else
        ui.Show("NoActivate")
}

; ============================ GUI ====================================
BuildGui() {
    global
    ui := Gui("+AlwaysOnTop +ToolWindow -MaximizeBox", "Gym bot")
    ui.BackColor := "1E1E1E"
    ui.MarginX := 10, ui.MarginY := 8
    ui.SetFont("s14 bold cDDDDDD", "Segoe UI")
    gOnOff := ui.Add("Text", "w260 Center", "● ВЫКЛ")
    ui.SetFont("s10 norm cDDDDDD")
    gState := ui.Add("Text", "w260", "")
    gZone  := ui.Add("Text", "w260", "")
    gHex   := ui.Add("Text", "w260", "")
    gNarr  := ui.Add("Text", "w260", "")
    gEvent := ui.Add("Text", "w260", "")
    gSpeed := ui.Add("Text", "w260", "")
    gLat   := ui.Add("Text", "w260", "")
    gLead  := ui.Add("Text", "w260", "")
    gErr   := ui.Add("Text", "w260", "")
    gStats := ui.Add("Text", "w260", "")
    gLast  := ui.Add("Text", "w260", "")
    gAuto  := ui.Add("CheckBox", "w260" (AUTO_TUNE ? " Checked" : ""), "Автоподбор упреждения")
    gAuto.OnEvent("Click", SetAuto)
    ui.SetFont("s9 c000000")
    ui.Add("Button", "w125 xm y+10", "Вкл/Выкл (F8)").OnEvent("Click", (*) => Toggle())
    ui.Add("Button", "w125 x+10", "Центр (F9)").OnEvent("Click", (*) => Calibrate())
    ui.Add("Button", "w125 xm", "Раньше (F6)").OnEvent("Click", (*) => ChangeOffset(+2))
    ui.Add("Button", "w125 x+10", "Позже (F7)").OnEvent("Click", (*) => ChangeOffset(-2))
    ui.Add("Button", "w260 xm", "Сбросить счёт, зону и задержку").OnEvent("Click", (*) => ResetStats())
    ui.OnEvent("Close", (*) => ExitApp())
    ui.Show("x20 y20 NoActivate")
    UpdateGui()
}

UpdateGui() {
    global
    local total, win
    gOnOff.Text := enabled ? "● ВКЛ" : "● ВЫКЛ"
    gOnOff.SetFont(enabled ? "c4CD964" : "cFF5A5A")
    gState.Text := "Состояние: " (enabled ? state : "остановлен")
    win := (zoneW && lastSpeed) ? "   окно ≈ " Round(zoneW / lastSpeed) " мс" : ""
    gZone.Text  := "Зона: " (zoneW ? Format("{:.1f}", zoneW) " px" win : "—")
    gHex.Text   := "Шестиугольник: " (zoneR ? "R = " Format("{:.1f}", zoneR) " px" : "—") "   центр " hexCX "," rowY
    gNarr.Text  := "Сужений: " narrowCount (startW != "" ? "   (зона была " Format("{:.1f}", startW) " px)" : "")
    gEvent.Text := "Событие: " zoneEvent
    gEvent.SetFont(A_TickCount - zoneEventTick < 2000 ? "cFFB020" : "cDDDDDD")
    gSpeed.Text := "Скорость рамки: " (lastSpeed ? Round(lastSpeed * 1000) " px/с" : "—")
                 . (fitRms != "" ? "   разброс " Format("{:.1f}", fitRms) " px" : "")
    gLat.Text   := "Задержка клик→экран: " (latency != "" ? Round(latency) " мс" : "ещё не мерили")
                 . "   (кадр " Round(refreshMs, 1) ")"
    gLead.Text  := "Упреждение: " Round(leadNow) " мс   поправка " (OFFSET_MS >= 0 ? "+" : "") Round(OFFSET_MS, 1)
    gErr.Text   := "Ошибка клика: " (lastErr = "" ? "—" : lastErr = 0 ? "в зоне"
                 : (lastErr > 0 ? "рано на " : "поздно на ") Round(Abs(lastErr)) " мс")
    total := cntOk + cntFail
    gStats.Text := "Попаданий: " cntOk "   Промахов: " cntFail (total ? "   (" Round(cntOk * 100 / total) "%)" : "")
    gLast.Text  := "Последний: " lastResult
    gLast.SetFont(lastResult = "попал" ? "c4CD964" : lastResult = "промах" ? "cFF5A5A" : "cDDDDDD")
}

; ========================== Управление ===============================
Toggle() {
    global enabled
    enabled := !enabled
    if enabled
        SetTimer MainLoop, -1
    UpdateGui()
}
SetAuto(ctl, *) {
    global AUTO_TUNE
    AUTO_TUNE := ctl.Value
    UpdateGui()
}
ChangeOffset(d) {
    global OFFSET_MS
    OFFSET_MS += d
    UpdateGui()
}
ResetStats() {
    global
    cntOk := 0, cntFail := 0, lastResult := "—", lastErr := ""
    prevW := "", prevR := "", startW := "", narrowCount := 0, zoneEvent := "—"
    latHist := [], latency := "", OFFSET_MS := 0
    UpdateGui()
}

DefaultGeometry() {
    global
    hexCX := Round(A_ScreenWidth * CX_RATIO)
    rowY  := Round(A_ScreenHeight * CY_RATIO)
    stripX := hexCX + Round(A_ScreenHeight * SCAN_FROM)
    stripW := Round(A_ScreenHeight * (SCAN_TO - SCAN_FROM))
}

; F9: находит центр по левой/правой и верхней/нижней сторонам рамки
Calibrate() {
    global
    local h := A_ScreenHeight, r, l, t, b
    r := FirstWhite(hexCX + Round(h * SCAN_FROM), rowY, +1, 0)
    l := FirstWhite(hexCX - Round(h * SCAN_FROM), rowY, -1, 0)
    if (r && l) {
        hexCX := Round((r + l) / 2)
        t := FirstWhite(rowY - Round(h * SCAN_FROM), hexCX, -1, 1)
        b := FirstWhite(rowY + Round(h * SCAN_FROM), hexCX, +1, 1)
        if (t && b)
            rowY := Round((t + b) / 2)
        stripX := hexCX + Round(h * SCAN_FROM)
        calibrated := true
        state := "центр найден: " hexCX "," rowY
    } else {
        state := "шестиугольник не найден"
    }
    UpdateGui()
}

FirstWhite(start, fixed, dir, vert) {
    global
    local i := 0, n := Round(A_ScreenHeight * (SCAN_TO - SCAN_FROM)), x, y
    while (i < n) {
        x := vert ? fixed : start + dir * i
        y := vert ? start + dir * i : fixed
        if (Wh(Integer(PixelGetColor(x, y))) >= WHITE_MIN)
            return vert ? y : x
        i++
    }
    return 0
}

; ======================= Захват экрана (GDI) ==========================
; Один BitBlt полоски в заранее созданный буфер — быстрее, чем
; PixelGetColor + PixelSearch (каждый из них — отдельное чтение экрана).
CapInit() {
    global
    capW := 1024, capH := 3
    capScr := DllCall("GetDC", "Ptr", 0, "Ptr")
    capDC  := DllCall("CreateCompatibleDC", "Ptr", capScr, "Ptr")
    local bi := Buffer(40, 0)
    NumPut("UInt", 40, bi, 0), NumPut("Int", capW, bi, 4), NumPut("Int", -capH, bi, 8)
    NumPut("UShort", 1, bi, 12), NumPut("UShort", 32, bi, 14)
    capBmp := DllCall("CreateDIBSection", "Ptr", capDC, "Ptr", bi, "UInt", 0, "Ptr*", &capBits := 0, "Ptr", 0, "UInt", 0, "Ptr")
    capOld := DllCall("SelectObject", "Ptr", capDC, "Ptr", capBmp, "Ptr")
}
CapFree() {
    global
    DllCall("SelectObject", "Ptr", capDC, "Ptr", capOld)
    DllCall("DeleteObject", "Ptr", capBmp)
    DllCall("DeleteDC", "Ptr", capDC)
    DllCall("ReleaseDC", "Ptr", 0, "Ptr", capScr)
}
Grab(x, y, w, h) {
    global
    DllCall("BitBlt", "Ptr", capDC, "Int", 0, "Int", 0, "Int", Min(w, capW), "Int", Min(h, capH)
          , "Ptr", capScr, "Int", x, "Int", y, "UInt", 0x00CC0020)
}
Px(col, row := 0) {     ; 0xRRGGBB из буфера
    global
    return NumGet(capBits, (row * capW + col) * 4, "UInt") & 0xFFFFFF
}
Wh(p) => Min(p & 0xFF, (p >> 8) & 0xFF, (p >> 16) & 0xFF)     ; "белизна"
Greenness(p) => ((p >> 8) & 0xFF) - Max(p & 0xFF, (p >> 16) & 0xFF)
Redness(p) => ((p >> 16) & 0xFF) - Max(p & 0xFF, (p >> 8) & 0xFF)

; ======================= Измерение зоны ==============================
; Первая белая полоса от значка мыши наружу = толстая рамка.
; Толщина и центр — по яркости с долями пикселя.
MeasureZone() {
    global
    local h := A_ScreenHeight, w := stripW, a := [], i, s, bs, be, peak := 0, pk := 0
    local bgIn, bgOut, k, wsum := 0, csum := 0, wt, bg
    Grab(stripX, rowY - 1, w, 3)
    loop w {
        i := A_Index - 1
        a.Push((Wh(Px(i, 0)) + Wh(Px(i, 1)) + Wh(Px(i, 2))) / 3)
    }
    i := 1
    while (i <= w && a[i] < WHITE_MIN)
        i++
    if (i > w)
        return 0
    bs := i
    while (i < w && a[i + 1] >= WHITE_MIN)
        i++
    be := i
    if (be - bs + 1 > h * MAX_THICK)
        return 0
    loop be - bs + 1 {
        k := bs + A_Index - 1
        if (a[k] > peak)
            peak := a[k], pk := k
    }
    bgIn := a[Max(1, bs - 3)], bgOut := a[Min(w, be + 3)]
    k := Max(1, bs - 2)
    while (k <= Min(w, be + 2)) {
        bg := k <= pk ? bgIn : bgOut
        wt := (peak - bg > 30) ? Max(0, Min(1, (a[k] - bg) / (peak - bg))) : 0
        wsum += wt, csum += wt * k
        k++
    }
    if (wsum <= 0)
        return 0
    return { in: stripX + bs - 1, out: stripX + be - 1, peak: stripX + pk - 1
           , width: wsum, center: stripX + csum / wsum - 1 }
}

StartRound(m) {
    global
    local sw := 0, sc := 0, w, c, r, n, s, msg := ""
    zsamples.Push(m)
    if (zsamples.Length < ZONE_SAMPLES)
        return
    for s in zsamples
        sw += s.width, sc += s.center
    n := zsamples.Length
    w := sw / n, c := sc / n, r := c - hexCX
    zoneW := w, zoneC := c, zoneR := r
    ringIn := m.in, ringOut := m.out, peakX := m.peak
    zsamples := []
    roundActive := true
    if (startW = "")
        startW := w
    if (prevW != "") {
        if (r > prevR + SHRINK_EPS * 3 || w > prevW + NARROW_EPS * 3) {
            narrowCount := 0, startW := w
            msg := "зона снова большая — новый подход"
        } else if (w < prevW - NARROW_EPS || r < prevR - SHRINK_EPS) {
            narrowCount++
            msg := "сузилась: " Format("{:.1f}", prevW) " → " Format("{:.1f}", w) " px"
                 . ", R " Format("{:.0f}", prevR) " → " Format("{:.0f}", r)
        }
        if (msg != "")
            zoneEvent := msg, zoneEventTick := A_TickCount
    }
    prevW := w, prevR := r
}

; ======================= Поиск тонкой рамки ===========================
; В уже снятой строке ищет первую белую точку снаружи зоны и
; возвращает центр линии с долями пикселя (экранная X), или "".
FindLine() {
    global
    local k0 := ringOut - stripX + 2, k := k0, p, bg, wsum := 0, csum := 0, j, v
    while (k < stripW && Wh(Px(k)) < WHITE_MIN)
        k++
    if (k >= stripW - 3)
        return ""
    bg := Wh(Px(Max(k0, k - 2)))
    j := k - 1
    while (j <= k + 3) {
        v := Max(0, Wh(Px(j)) - bg)
        wsum += v, csum += v * j
        j++
    }
    return wsum > 0 ? stripX + csum / wsum : ""
}

; Результат по цвету зоны: "ok", "fail" или ""
RingResult() {
    global
    local i, p, g := -999, r := -999
    Grab(ringIn - 1, rowY, ringOut - ringIn + 3, 1)
    loop ringOut - ringIn + 3 {
        p := Px(A_Index - 1)
        g := Max(g, Greenness(p)), r := Max(r, Redness(p))
    }
    if (r >= 40)
        return "fail"
    if (g >= 18)
        return "ok"
    return ""
}

; ========================== Основной цикл =============================
MainLoop() {
    global
    local m, t1, t2, t, x, n, st, sx, stt, stx, b, a, tHit, tClick, lastSeen, rms, e, tb, u
    roundActive := false
    while enabled {
        if !roundActive {
            m := MeasureZone()
            if !m {
                state := "жду шестиугольник"
                zsamples := []
                Sleep 1
                continue
            }
            state := "меряю зону"
            StartRound(m)
            ; новый раунд: сбрасываем замеры линии
            n := 0, st := 0, sx := 0, stt := 0, stx := 0, lastSeen := 0, tClick := "", tb := ""
            pts := []
            continue
        }

        t1 := QPC()
        Grab(stripX, rowY, stripW, 1)
        t2 := QPC()
        t := (t1 + t2) / 2

        if (Wh(Px(peakX - stripX)) < WHITE_MIN) {      ; зона уже не белая
            if (RingResult() != "")
                state := "раунд закончился без клика"
            roundActive := false
            continue
        }

        x := FindLine()
        if (x != "") {
            state := "слежу за рамкой"
            ; копим точки (t, x) и ведём линейную регрессию x = a + b·t
            if (tb = "")
                tb := t                                   ; время от первой точки — без потери точности
            u := t - tb
            pts.Push([u, x])
            n++, st += u, sx += x, stt += u * u, stx += u * x
            lastSeen := t
            if (n >= 3 && pts[n][1] - pts[1][1] > 20) {
                b := (n * stx - st * sx) / (n * stt - st * st)
                a := (sx - b * st) / n
                if (b < 0) {
                    lastSpeed := -b
                    tHit := tb + (zoneC - a) / b                  ; когда центр линии будет в центре зоны
                    tClick := tHit - CurrentLead()
                    if (tClick - t <= COMMIT_MS) {
                        rms := 0
                        for e in pts
                            rms += (e[2] - (a + b * e[1])) ** 2
                        fitRms := Sqrt(rms / n)
                        FireAt(tClick)
                        continue
                    }
                }
            }
        } else if (tClick != "" && t - lastSeen > 5) {
            ; линия слилась с зоной раньше, чем ждали — жмём немедленно
            FireAt(QPC())
            continue
        }
    }
}

CurrentLead() {
    global
    leadNow := (latency != "" ? latency - refreshMs / 2 : LEAD_START) + OFFSET_MS
    return Max(0, leadNow)
}

; Ждёт момент клика по высокоточному таймеру, кликает и разбирает результат
FireAt(tClick) {
    global
    local res := "", tRes, t0, c, dt
    Critical "On"
    while (QPC() < tClick - 2)
        Sleep 0
    while (QPC() < tClick)
        continue
    t0 := QPC()
    Click
    Critical "Off"
    state := "клик"

    ; ждём, пока игра покрасит зону; время от клика = задержка
    while (QPC() - t0 < 400) {
        res := RingResult()
        if (res != "")
            break
    }
    tRes := QPC()
    if (res != "") {
        dt := tRes - t0
        if (dt > 3 && dt < 300) {
            latHist.Push(dt)
            if (latHist.Length > LAT_KEEP)
                latHist.RemoveAt(1)
            latency := Median(latHist)
        }
    }
    if (res = "ok") {
        cntOk++, lastResult := "попал", lastErr := 0
    } else if (res = "fail") {
        cntFail++, lastResult := "промах"
        MeasureMiss()
    }
    Sleep 300
    roundActive := false
}

; При промахе тонкая рамка застывает красной там, где была.
; Если она видна отдельно от свечения зоны — знаем знак и размер ошибки.
MeasureMiss() {
    global
    local h := A_ScreenHeight, x0 := ringIn - Round(h * 0.03), w := ringOut - x0 + Round(h * 0.15)
    local k, p, rd, best := 0, bx := "", glow := Round(3 * SCALE), errPx, errMs
    Sleep 15
    Grab(x0, rowY, w, 1)
    ; ищем самый красный пиксель вне зоны и вне её свечения
    loop w {
        k := A_Index - 1
        if (x0 + k >= ringIn - glow && x0 + k <= ringOut + glow)
            continue
        rd := Redness(Px(k))
        if (rd > best)
            best := rd, bx := x0 + k
    }
    if (best < 60 || !lastSpeed) {
        lastErr := ""            ; линия в свечении — знак ошибки не виден
        return
    }
    errPx := bx - zoneC          ; > 0: снаружи (рано), < 0: внутри (поздно)
    errMs := errPx / lastSpeed
    lastErr := errMs
    if AUTO_TUNE
        OFFSET_MS := Max(-60, Min(60, OFFSET_MS - TUNE_K * errMs))
}

; ======================== Вспомогательное ============================
GetRefreshMs() {
    hdc := DllCall("GetDC", "Ptr", 0, "Ptr")
    hz := DllCall("GetDeviceCaps", "Ptr", hdc, "Int", 116)   ; VREFRESH
    DllCall("ReleaseDC", "Ptr", 0, "Ptr", hdc)
    return 1000 / (hz > 1 ? hz : 60)
}

Median(arr) {
    local s := [], v, i, j, tmp
    for v in arr
        s.Push(v)
    loop s.Length - 1 {
        i := A_Index
        loop s.Length - i {
            j := A_Index
            if (s[j] > s[j + 1])
                tmp := s[j], s[j] := s[j + 1], s[j + 1] := tmp
        }
    }
    return Mod(s.Length, 2) ? s[(s.Length + 1) // 2] : (s[s.Length // 2] + s[s.Length // 2 + 1]) / 2
}

QPC() {
    static freq := 0
    if !freq
        DllCall("QueryPerformanceFrequency", "Int64*", &freq)
    DllCall("QueryPerformanceCounter", "Int64*", &t := 0)
    return t * 1000 / freq
}
