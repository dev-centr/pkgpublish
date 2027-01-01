/**
 * Native Win32 host for UniConfig: DX12 GPU Vello (zero-stretch `DXGI_SCALING_NONE`
 * + synced background color) with anti-aliased GDI DIB fallback, bundled Google Sans
 * typography, `pkgpublish.ico` icon, `DuiEngineDefaults`, smooth wheel scroll & bounce,
 * full keyboard/clipboard support, and PNG screenshot capture.
 */
module win32_host;

version (Windows):
// Always enabled on Windows.

import core.sys.windows.windows;
import dew;
import dew.backend.font : registerUiFontFamily, setUiFont;
import dew.backend.vello_backend : VelloRenderBackend;
import dew.raster;
import dew.resample : ImageFit, ResampleContext;
import dew.screenshot : encodeRgbaToPng;
import dui;
import dui.window.frame_chrome : syncNativeWindowFrame;
import dui.window.icon_apply : applyWindowIconFromResource;
import std.algorithm : max, min;
import std.file : exists, getcwd, read, thisExePath;
import std.math : ceil;
import std.path : buildPath, dirName;
import std.utf : toUTF16, toUTF16z, toUTF8;

private enum UINT IMAGE_ICON_ = 1;
private enum UINT LR_LOADFROMFILE_ = 0x0010;
private enum UINT LR_DEFAULTSIZE_ = 0x0040;
private enum UINT WM_SETICON_ = 0x0080;
private enum WPARAM ICON_SMALL_ = 0;
private enum WPARAM ICON_BIG_ = 1;
private enum UINT WM_EXITSIZEMOVE_ = 0x0232;
private enum UINT WM_DPICHANGED_ = 0x02E0;
private enum UINT WM_APP_POST = WM_APP + 7;
private enum UINT_PTR TIMER_ANIM = 1;
private enum int CLEARTYPE_NATURAL_QUALITY_ = 6;
private enum int ANTIALIASED_QUALITY_ = 4;
private enum DWORD FR_PRIVATE_ = 0x10;
private enum UINT RDW_INVALIDATE_ = 0x0001;
private enum UINT RDW_NOERASE_ = 0x0020;
private enum UINT RDW_UPDATENOW_ = 0x0100;

private extern (Windows) int AddFontResourceExW(LPCWSTR, DWORD, PVOID) nothrow @nogc;
private extern (Windows) HRESULT DwmSetWindowAttribute(HWND, DWORD, LPCVOID, DWORD) nothrow @nogc;
private extern (Windows) UINT GetDpiForWindow(HWND) nothrow @nogc;
private extern (Windows) BOOL SetProcessDpiAwarenessContext(void*) nothrow @nogc;
private extern (Windows) BOOL RedrawWindow(HWND, const(RECT)*, HRGN, UINT) nothrow @nogc;

private __gshared bool gFontsLoaded;
private __gshared HDC gMeasureDc;
private __gshared float gMeasureScale = 1.0f;
private enum size_t FONT_CACHE_CAP = 512;
private struct FontCacheEntry
{
    int px;
    bool bold;
    ubyte faceLen;
    char[64] face;
    HFONT handle;
}
private __gshared FontCacheEntry[FONT_CACHE_CAP] gFontCache;
private __gshared size_t gFontCacheCount;
private __gshared size_t gFontCacheEvict;
private __gshared Win32AppHost[HWND] gHosts;

private void cleanupFontCache() @trusted @nogc nothrow
{
    if (gMeasureDc !is null)
        SelectObject(gMeasureDc, GetStockObject(SYSTEM_FONT));
    foreach (i; 0 .. gFontCacheCount)
    {
        if (gFontCache[i].handle !is null)
        {
            DeleteObject(gFontCache[i].handle);
            gFontCache[i].handle = null;
        }
    }
    gFontCacheCount = 0;
    gFontCacheEvict = 0;
}

private void loadBundledGoogleSans() @trusted nothrow
{
    if (gFontsLoaded)
        return;
    gFontsLoaded = true;
    try
    {
        const exeDir = dirName(thisExePath());
        const cwd = getcwd();
        bool regularLoaded = false;
        foreach (base; [
            exeDir,
            buildPath(exeDir, "fonts"),
            buildPath(exeDir, "assets", "fonts"),
            cwd,
            buildPath(cwd, "assets", "fonts"),
        ])
        {
            const regPath = buildPath(base, "GoogleSans.ttf");
            if (!exists(regPath))
                continue;
            AddFontResourceExW(regPath.toUTF16z, FR_PRIVATE_, null);
            auto raw = cast(const(ubyte)[]) read(regPath);
            if (raw.length)
            {
                registerUiFontFamily("Google Sans", raw);
                setUiFont(raw);
                regularLoaded = true;
            }
            const itPath = buildPath(base, "GoogleSans-Italic.ttf");
            if (exists(itPath))
                AddFontResourceExW(itPath.toUTF16z, FR_PRIVATE_, null);
            if (regularLoaded)
                break;
        }
    }
    catch (Exception)
    {
    }
}

private size_t utf8ToUtf16(const(char)[] s, wchar[] outBuf) @trusted @nogc nothrow
{
    size_t o = 0;
    size_t i = 0;
    while (i < s.length && o < outBuf.length)
    {
        const ubyte b0 = s[i++];
        if (b0 < 0x80)
        {
            outBuf[o++] = b0;
        }
        else if ((b0 & 0xE0) == 0xC0 && i < s.length)
        {
            const ubyte b1 = s[i++];
            outBuf[o++] = cast(wchar)(((b0 & 0x1F) << 6) | (b1 & 0x3F));
        }
        else if ((b0 & 0xF0) == 0xE0 && i + 1 < s.length)
        {
            const ubyte b1 = s[i++];
            const ubyte b2 = s[i++];
            outBuf[o++] = cast(wchar)(((b0 & 0x0F) << 12) | ((b1 & 0x3F) << 6) | (b2 & 0x3F));
        }
        else if ((b0 & 0xF8) == 0xF0 && i + 2 < s.length && o + 1 < outBuf.length)
        {
            const ubyte b1 = s[i++];
            const ubyte b2 = s[i++];
            const ubyte b3 = s[i++];
            uint cp = ((b0 & 0x07) << 18) | ((b1 & 0x3F) << 12) | ((b2 & 0x3F) << 6) | (b3 & 0x3F);
            cp -= 0x10000;
            outBuf[o++] = cast(wchar)(0xD800 + (cp >> 10));
            outBuf[o++] = cast(wchar)(0xDC00 + (cp & 0x3FF));
        }
    }
    return o;
}

private HFONT fontFor(int px, bool bold, const(char)[] fam = null) @trusted @nogc nothrow
{
    px = max(1, min(256, px));
    const face = fam.length ? fam : "Google Sans";
    const size_t flen = min(face.length, cast(size_t) 63);
    foreach (i; 0 .. gFontCacheCount)
    {
        if (gFontCache[i].px == px && gFontCache[i].bold == bold && gFontCache[i].faceLen == flen)
        {
            bool match = true;
            foreach (j; 0 .. flen)
            {
                if (gFontCache[i].face[j] != face[j])
                {
                    match = false;
                    break;
                }
            }
            if (match && gFontCache[i].handle !is null)
                return gFontCache[i].handle;
        }
    }
    const int qual = px >= 18 ? ANTIALIASED_QUALITY_ : CLEARTYPE_NATURAL_QUALITY_;
    wchar[64] wbuf = 0;
    const n = utf8ToUtf16(face[0 .. flen], wbuf[0 .. $ - 1]);
    wbuf[n] = 0;
    auto f = CreateFontW(-px, 0, 0, 0, bold ? FW_SEMIBOLD : FW_NORMAL, 0, 0, 0,
        DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS, qual,
        DEFAULT_PITCH | FF_SWISS, wbuf.ptr);
    if (f !is null)
    {
        size_t slot;
        if (gFontCacheCount < FONT_CACHE_CAP)
        {
            slot = gFontCacheCount++;
        }
        else
        {
            slot = gFontCacheEvict;
            gFontCacheEvict = (gFontCacheEvict + 1) % FONT_CACHE_CAP;
            if (gFontCache[slot].handle !is null)
            {
                if (gMeasureDc !is null)
                    SelectObject(gMeasureDc, GetStockObject(SYSTEM_FONT));
                DeleteObject(gFontCache[slot].handle);
            }
        }
        gFontCache[slot].px = px;
        gFontCache[slot].bold = bold;
        gFontCache[slot].faceLen = cast(ubyte) flen;
        foreach (j; 0 .. flen)
            gFontCache[slot].face[j] = face[j];
        gFontCache[slot].handle = f;
    }
    return f;
}

private float measureGdi(const(char)[] text, float fontSize, bool bold, const(char)[] fam) @trusted @nogc nothrow
{
    if (!text.length || gMeasureDc is null)
        return defaultTextMeasure(text, fontSize, bold);
    const s = gMeasureScale > 0 ? gMeasureScale : 1.0f;
    const physPx = max(1, cast(int)(fontSize * s + 0.5f));
    wchar[2048] buf = void;
    const n = utf8ToUtf16(text, buf[]);
    auto f = fontFor(physPx, bold, fam);
    if (f !is null)
        SelectObject(gMeasureDc, f);
    SIZE sz;
    if (!GetTextExtentPoint32W(gMeasureDc, buf.ptr, cast(int) n, &sz))
        return defaultTextMeasure(text, fontSize, bold);
    return ceil(cast(float) sz.cx / s) + 1.0f;
}

private float measureGdi3(const(char)[] text, float fontSize, bool bold) @trusted @nogc nothrow
{
    return measureGdi(text, fontSize, bold, null);
}

private void initGdiMeasure() @trusted
{
    if (gMeasureDc is null)
        gMeasureDc = CreateCompatibleDC(null);
    setTextMeasure(&measureGdi3);
    setTextMeasureWithFont(&measureGdi);
}

/// Simple anti-aliased GDI DIB fallback + screenshot backend.
final class GdiDibBackend : RenderBackend
{
    HDC memDc;
    HBITMAP dib;
    HGDIOBJ oldBmp;
    uint* bits;
    uint width, height;
    HDC target;
    ColorRgba clearColor = ColorRgba(24, 24, 27, 255);
    private int clipDepth;

    this() @trusted
    {
        memDc = CreateCompatibleDC(null);
    }

    override void resize(uint w, uint h) @trusted
    {
        w = max(1u, w);
        h = max(1u, h);
        if (w == width && h == height && dib !is null)
            return;
        if (dib !is null)
        {
            SelectObject(memDc, oldBmp);
            DeleteObject(dib);
        }
        BITMAPINFO bi;
        bi.bmiHeader.biSize = BITMAPINFOHEADER.sizeof;
        bi.bmiHeader.biWidth = cast(int) w;
        bi.bmiHeader.biHeight = -cast(int) h;
        bi.bmiHeader.biPlanes = 1;
        bi.bmiHeader.biBitCount = 32;
        bi.bmiHeader.biCompression = BI_RGB;
        void* p;
        dib = CreateDIBSection(memDc, &bi, DIB_RGB_COLORS, &p, null, 0);
        bits = cast(uint*) p;
        oldBmp = SelectObject(memDc, dib);
        width = w;
        height = h;
    }

    override void shutdown() @trusted
    {
        if (dib !is null)
        {
            SelectObject(memDc, oldBmp);
            DeleteObject(dib);
            dib = null;
        }
        if (memDc !is null)
        {
            DeleteDC(memDc);
            memDc = null;
        }
    }

    bool writePng(string path) @trusted
    {
        import std.file : write;
        if (bits is null || width == 0 || height == 0)
            return false;
        const n = cast(size_t) width * height;
        auto rgba = new ubyte[n * 4];
        foreach (i; 0 .. n)
        {
            const px = bits[i];
            rgba[i * 4 + 0] = cast(ubyte)((px >> 16) & 0xFF);
            rgba[i * 4 + 1] = cast(ubyte)((px >> 8) & 0xFF);
            rgba[i * 4 + 2] = cast(ubyte)(px & 0xFF);
            rgba[i * 4 + 3] = 255;
        }
        auto png = encodeRgbaToPng(rgba, width, height);
        if (!png.length)
            return false;
        write(path, png);
        return true;
    }

    override void present(ref DisplayList list, uint w, uint h) @trusted
    {
        resize(w, h);
        if (bits is null)
            return;
        applyDuiRasterPolicy(list.renderPolicy);
        if (list.hasClearColor)
            clearColor = list.clearColor;
        const uint bg = (cast(uint) clearColor.r << 16) | (cast(uint) clearColor.g << 8) | clearColor.b;
        const n = cast(size_t) width * height;
        bits[0 .. n] = bg;

        PixelSurface surf = PixelSurface(cast(ubyte*) bits, width, height, width * 4, true,
            RasterClip(0, 0, cast(int) width, cast(int) height));
        RasterClip[32] clips;
        clipDepth = 0;
        RasterPath rpath;
        SetBkMode(memDc, TRANSPARENT);
        SetTextAlign(memDc, TA_BASELINE | TA_LEFT | TA_NOUPDATECP);
        foreach (ref cmd; list.cmds)
        {
            final switch (cmd.op)
            {
            case DrawOp.FillRect:
                fillRectRaster(surf, cmd.x, cmd.y, cmd.w, cmd.h,
                    cmd.color.r, cmd.color.g, cmd.color.b, cmd.color.a);
                break;
            case DrawOp.StrokeRect:
                strokeRoundedRectRaster(surf, cmd.x, cmd.y, cmd.w, cmd.h, cmd.cornerRadius,
                    max(1.0f, cmd.param), cmd.color.r, cmd.color.g, cmd.color.b, cmd.color.a);
                break;
            case DrawOp.FillRoundedRect:
                fillRoundedRectRaster(surf, cmd.x, cmd.y, cmd.w, cmd.h, cmd.param,
                    cmd.color.r, cmd.color.g, cmd.color.b, cmd.color.a);
                break;
            case DrawOp.FillCircle:
                fillCircleRaster(surf, cmd.x, cmd.y, cmd.param,
                    cmd.color.r, cmd.color.g, cmd.color.b, cmd.color.a);
                break;
            case DrawOp.StrokeCircle:
                strokeCircleRaster(surf, cmd.x, cmd.y, cmd.w, max(1.0f, cmd.param),
                    cmd.color.r, cmd.color.g, cmd.color.b, cmd.color.a);
                break;
            case DrawOp.Line:
                strokeLineRaster(surf, cmd.x, cmd.y, cmd.w, cmd.h, max(1.0f, cmd.param),
                    cmd.color.r, cmd.color.g, cmd.color.b, cmd.color.a);
                break;
            case DrawOp.TextRun:
                if (cmd.text.length)
                {
                    GdiFlush();
                    const px = max(1, cast(int)(cmd.fontSize + 0.5f));
                    SelectObject(memDc, fontFor(px, cmd.bold, cmd.fontFamily));
                    SetTextColor(memDc, RGB(cmd.color.r, cmd.color.g, cmd.color.b));
                    auto wt = toUTF16(cmd.text);
                    RECT cr = RECT(surf.clip.x0, surf.clip.y0, surf.clip.x1, surf.clip.y1);
                    ExtTextOutW(memDc, cast(int)(cmd.x + 0.5f), cast(int)(cmd.y + 0.5f), ETO_CLIPPED, &cr,
                        wt.ptr, cast(UINT) wt.length, null);
                }
                break;
            case DrawOp.ClipPush:
                if (clipDepth < clips.length)
                {
                    clips[clipDepth++] = surf.clip;
                    surf.clip.x0 = max(surf.clip.x0, cast(int) cmd.x);
                    surf.clip.y0 = max(surf.clip.y0, cast(int) cmd.y);
                    surf.clip.x1 = min(surf.clip.x1, cast(int)(cmd.x + cmd.w));
                    surf.clip.y1 = min(surf.clip.y1, cast(int)(cmd.y + cmd.h));
                }
                break;
            case DrawOp.ClipPop:
                if (clipDepth > 0)
                    surf.clip = clips[--clipDepth];
                break;
            case DrawOp.PathBegin:
                rpath.begin();
                break;
            case DrawOp.PathMoveTo:
                rpath.moveTo(cmd.x, cmd.y);
                break;
            case DrawOp.PathLineTo:
                rpath.lineTo(cmd.x, cmd.y);
                break;
            case DrawOp.PathQuadTo:
                rpath.quadTo(cmd.c1x, cmd.c1y, cmd.x, cmd.y);
                break;
            case DrawOp.PathCubicTo:
                rpath.cubicTo(cmd.c1x, cmd.c1y, cmd.c2x, cmd.c2y, cmd.x, cmd.y);
                break;
            case DrawOp.PathClose:
                rpath.close();
                break;
            case DrawOp.PathFill:
                rpath.fill(surf, cmd.color.r, cmd.color.g, cmd.color.b, cmd.color.a);
                break;
            case DrawOp.PathStroke:
                rpath.stroke(surf, max(1.0f, cmd.param),
                    cmd.color.r, cmd.color.g, cmd.color.b, cmd.color.a);
                break;
            case DrawOp.ImageBlit:
                break;
            case DrawOp.GlassRegion:
                fillRoundedRectRaster(surf, cmd.x, cmd.y, cmd.w, cmd.h, cmd.cornerRadius,
                    cmd.color.r, cmd.color.g, cmd.color.b, cmd.color.a);
                if (cmd.color2.a > 0)
                    strokeRoundedRectRaster(surf, cmd.x, cmd.y, cmd.w, cmd.h, cmd.cornerRadius, 1.0f,
                        cmd.color2.r, cmd.color2.g, cmd.color2.b, cmd.color2.a);
                break;
            }
        }
        GdiFlush();
        if (target !is null)
            BitBlt(target, 0, 0, cast(int) width, cast(int) height, memDc, 0, 0, SRCCOPY);
    }
}

/// Native Win32 host with DX12 Vello GPU backend (zero-stretch) + GDI fallback.
final class Win32AppHost
{
    DuiApp* app;
    HWND hwnd;
    VelloRenderBackend vello;
    GdiDibBackend gdi;
    bool usingGpu;
    float scale = 1.0f;
    bool animActive;
    bool buttonHeld;
    HBRUSH bgBrush;
    ColorRgba syncedBg;
    ColorRgba syncedToolbarBg;
    ColorRgba syncedBorder;
    bool frameSynced;
    ThemeMode syncedMode;
    void delegate() @trusted[] postQueue;

    this(DuiApp* app) @trusted
    {
        this.app = app;
        loadBundledGoogleSans();
        initGdiMeasure();
        gdi = new GdiDibBackend();
    }

    bool create(string title, int logicalW, int logicalH, bool allowGpu = true) @trusted
    {
        SetProcessDpiAwarenessContext(cast(void*) -4); // PER_MONITOR_AWARE_V2
        auto hInst = GetModuleHandleW(null);
        const clsName = "DevCentrPkgPublishMainWindow"w;
        WNDCLASSW wc;
        wc.lpfnWndProc = &ucWndProc;
        wc.hInstance = hInst;
        wc.lpszClassName = clsName.ptr;
        wc.hCursor = LoadCursorW(null, IDC_ARROW);
        wc.hIcon = loadAppIcon(hInst);
        RegisterClassW(&wc);

        hwnd = CreateWindowExW(0, clsName.ptr, title.toUTF16z,
            WS_OVERLAPPEDWINDOW, CW_USEDEFAULT, CW_USEDEFAULT, logicalW, logicalH,
            null, null, hInst, null);
        if (hwnd is null)
            return false;
        gHosts[hwnd] = this;
        applyWindowIconFromResource(cast(void*) hwnd, 1, findAppIconPath());
        const dpi = GetDpiForWindow(hwnd);
        scale = dpi > 0 ? cast(float) dpi / 96.0f : 1.0f;
        gMeasureScale = scale;

        RECT rc;
        GetClientRect(hwnd, &rc);
        const pw = max(1, rc.right - rc.left);
        const ph = max(1, rc.bottom - rc.top);

        loadAndApplyDuiEngineDefaults(*app);
        app.dew.syncFromFramebuffer(pw, ph, ScaleFactor.uniform(scale));

        if (allowGpu)
        {
            vello = new VelloRenderBackend();
            try
            {
                vello.attach(cast(void*) hwnd, cast(void*) hInst, cast(uint) pw, cast(uint) ph);
                if (vello.attached)
                {
                    usingGpu = true;
                    app.dew.backend = vello;
                }
            }
            catch (Throwable)
            {
                vello = null;
            }
        }
        if (!usingGpu)
            app.dew.backend = gdi;

        syncBg(app.theme.current.colors.windowBackground);
        ShowWindow(hwnd, SW_SHOWNORMAL);
        UpdateWindow(hwnd);
        return true;
    }

    void syncBg(ColorRgba col) @trusted nothrow
    {
        gdi.clearColor = col;
        if (vello !is null)
        {
            try vello.setBackgroundColor(col);
            catch (Exception) {}
        }
        const curMode = app.theme.mode;
        const tbCol = app.theme.current.colors.toolbarBackground;
        const bdCol = app.theme.current.colors.controlBorder;
        if (!frameSynced || syncedMode != curMode
            || syncedToolbarBg.r != tbCol.r || syncedToolbarBg.g != tbCol.g || syncedToolbarBg.b != tbCol.b
            || syncedBorder.r != bdCol.r || syncedBorder.g != bdCol.g || syncedBorder.b != bdCol.b)
        {
            frameSynced = true;
            syncedMode = curMode;
            syncedToolbarBg = tbCol;
            syncedBorder = bdCol;
            syncNativeWindowFrame(cast(void*) hwnd, curMode, app.theme.current.colors);
        }
        if (bgBrush !is null && syncedBg.r == col.r && syncedBg.g == col.g && syncedBg.b == col.b)
            return;
        syncedBg = col;
        if (bgBrush !is null)
            DeleteObject(bgBrush);
        bgBrush = CreateSolidBrush(RGB(col.r, col.g, col.b));
    }

    void post(void delegate() @trusted fn) @trusted nothrow
    {
        try
        {
            synchronized (this)
                postQueue ~= fn;
            if (hwnd !is null)
                PostMessageW(hwnd, WM_APP_POST, 0, 0);
        }
        catch (Exception)
        {
        }
    }

    void invalidate() @trusted nothrow
    {
        if (hwnd !is null)
            InvalidateRect(hwnd, null, FALSE);
    }

    void syncAnimTimer() @trusted nothrow
    {
        if (hwnd is null || app is null)
            return;
        bool need = false;
        try
            need = app.hasActiveAnimations();
        catch (Exception)
        {
        }
        if (need && !animActive)
        {
            SetTimer(hwnd, TIMER_ANIM, 8, null);
            animActive = true;
        }
        else if (!need && animActive)
        {
            KillTimer(hwnd, TIMER_ANIM);
            animActive = false;
        }
    }

    int runMessageLoop() @trusted
    {
        MSG msg;
        while (GetMessageW(&msg, null, 0, 0) > 0)
        {
            TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
        return cast(int) msg.wParam;
    }

    private static string findAppIconPath() @trusted nothrow
    {
        try
        {
            const exeDir = dirName(thisExePath());
            foreach (cand; [
                buildPath(exeDir, "pkgpublish.ico"),
                buildPath(exeDir, "assets", "icons", "pkgpublish.ico"),
                buildPath(getcwd(), "assets", "icons", "pkgpublish.ico"),
            ])
            {
                if (exists(cand))
                    return cand;
            }
        }
        catch (Exception)
        {
        }
        return null;
    }

    private static HICON loadAppIcon(HINSTANCE hInst) @trusted nothrow
    {
        auto embedded = cast(HICON) LoadImageW(hInst, cast(LPCWSTR) cast(size_t) 1, IMAGE_ICON_, 0, 0,
            LR_DEFAULTSIZE_);
        if (embedded !is null)
            return embedded;
        try
        {
            const cand = findAppIconPath();
            if (cand.length)
            {
                auto h = cast(HICON) LoadImageW(null, cand.toUTF16z, IMAGE_ICON_, 0, 0,
                    LR_LOADFROMFILE_ | LR_DEFAULTSIZE_);
                if (h !is null)
                    return h;
            }
        }
        catch (Exception)
        {
        }
        return LoadIconW(null, IDI_APPLICATION);
    }

    LRESULT handle(UINT msg, WPARAM wp, LPARAM lp) @trusted
    {
        switch (msg)
        {
        case WM_ERASEBKGND:
            return 1;
        case WM_PAINT:
            {
                PAINTSTRUCT ps;
                auto dc = BeginPaint(hwnd, &ps);
                scope (exit) EndPaint(hwnd, &ps);
                syncBg(app.theme.current.colors.windowBackground);
                if (!usingGpu)
                    gdi.target = dc;
                app.frame(0);
                if (!usingGpu)
                    gdi.target = null;
                syncAnimTimer();
            }
            return 0;
        case WM_SIZE:
            if (wp != SIZE_MINIMIZED)
            {
                RECT rc;
                GetClientRect(hwnd, &rc);
                const pw = max(1, rc.right - rc.left);
                const ph = max(1, rc.bottom - rc.top);
                gMeasureScale = scale;
                app.dew.syncFromFramebuffer(pw, ph, ScaleFactor.uniform(scale));
                app.requestRebuild();
                RedrawWindow(hwnd, null, null, RDW_INVALIDATE_ | RDW_UPDATENOW_ | RDW_NOERASE_);
            }
            return 0;
        case WM_EXITSIZEMOVE_:
            if (usingGpu && vello !is null)
                vello.trimResizeBuffers();
            return 0;
        case WM_DPICHANGED_:
            scale = HIWORD(wp) / 96.0f;
            gMeasureScale = scale;
            invalidate();
            return 0;
        case WM_SETCURSOR:
            if (LOWORD(lp) == HTCLIENT && app !is null)
            {
                POINT pt;
                GetCursorPos(&pt);
                ScreenToClient(hwnd, &pt);
                LPCWSTR cur = IDC_ARROW;
                final switch (app.hoveredCursor(pt.x / scale, pt.y / scale))
                {
                case CursorShape.Default: cur = IDC_ARROW; break;
                case CursorShape.IBeam: cur = IDC_IBEAM; break;
                case CursorShape.Pointer:
                case CursorShape.Grab:
                case CursorShape.Grabbing: cur = IDC_HAND; break;
                case CursorShape.ResizeEW: cur = IDC_SIZEWE; break;
                case CursorShape.ResizeNS:
                case CursorShape.ScrollNS:
                case CursorShape.ScrollN:
                case CursorShape.ScrollS: cur = IDC_SIZENS; break;
                case CursorShape.ScrollAll: cur = cast(LPCWSTR) 32646; break;
                }
                SetCursor(LoadCursorW(null, cur));
                return 1;
            }
            break;
        case WM_MOUSEMOVE:
            if (app.pointer(mouseMove(cast(short) LOWORD(lp) / scale, cast(short) HIWORD(lp) / scale, buttonHeld))
                || buttonHeld || app.hasActiveAnimations())
            {
                invalidate();
                syncAnimTimer();
            }
            return 0;
        case WM_LBUTTONDOWN:
            SetCapture(hwnd);
            buttonHeld = true;
            app.pointer(mouseDown(cast(short) LOWORD(lp) / scale, cast(short) HIWORD(lp) / scale));
            invalidate();
            syncAnimTimer();
            return 0;
        case WM_LBUTTONUP:
            ReleaseCapture();
            buttonHeld = false;
            app.pointer(mouseUp(cast(short) LOWORD(lp) / scale, cast(short) HIWORD(lp) / scale));
            invalidate();
            syncAnimTimer();
            return 0;
        case WM_MOUSEWHEEL:
            {
                const delta = cast(short) HIWORD(wp);
                POINT pt = POINT(cast(short) LOWORD(lp), cast(short) HIWORD(lp));
                ScreenToClient(hwnd, &pt);
                if (app.wheel(wheelEvent(pt.x / scale, pt.y / scale, 0, delta / 120.0f)))
                {
                    invalidate();
                    syncAnimTimer();
                }
            }
            return 0;
        case WM_KEYDOWN:
            {
                const ctrl = (GetKeyState(VK_CONTROL) & 0x8000) != 0;
                const shift = (GetKeyState(VK_SHIFT) & 0x8000) != 0;
                const alt = (GetKeyState(VK_MENU) & 0x8000) != 0;
                string name;
                switch (wp)
                {
                case VK_BACK: name = "Backspace"; break;
                case VK_DELETE: name = "Delete"; break;
                case VK_RETURN: name = "Enter"; break;
                case VK_TAB: name = "Tab"; break;
                case VK_ESCAPE: name = "Escape"; break;
                case VK_LEFT: name = "Left"; break;
                case VK_RIGHT: name = "Right"; break;
                case VK_UP: name = "Up"; break;
                case VK_DOWN: name = "Down"; break;
                case VK_HOME: name = "Home"; break;
                case VK_END: name = "End"; break;
                default: break;
                }
                if (name.length)
                {
                    KeyEvent ev;
                    ev.key = name;
                    ev.phase = KeyPhase.Down;
                    ev.ctrl = ctrl;
                    ev.shift = shift;
                    ev.alt = alt;
                    app.key(ev);
                    invalidate();
                    return 0;
                }
            }
            break;
        case WM_CHAR:
            {
                if ((GetKeyState(VK_CONTROL) & 0x8000) != 0)
                    return 0;
                const wc = cast(wchar) wp;
                if (wc < 32 || wc == 127)
                    return 0;
                import std.conv : to;
                app.textInput(textInput(to!string(cast(dchar) wc)));
                invalidate();
            }
            return 0;
        case WM_TIMER:
            if (wp == TIMER_ANIM)
            {
                if (app.tickAnimations() || app.hasActiveAnimations())
                    invalidate();
                else
                {
                    KillTimer(hwnd, TIMER_ANIM);
                    animActive = false;
                }
            }
            return 0;
        case WM_APP_POST:
            void delegate() @trusted[] batch;
            synchronized (this)
            {
                batch = postQueue;
                postQueue = null;
            }
            foreach (fn; batch)
            {
                try fn();
                catch (Exception) {}
            }
            invalidate();
            return 0;
        case WM_DESTROY:
            if (animActive) KillTimer(hwnd, TIMER_ANIM);
            if (vello !is null) { vello.shutdown(); vello = null; }
            if (gdi !is null) { gdi.shutdown(); gdi = null; }
            if (bgBrush !is null) { DeleteObject(bgBrush); bgBrush = null; }
            gHosts.remove(hwnd);
            if (gHosts.length == 0)
                cleanupFontCache();
            PostQuitMessage(0);
            return 0;
        default:
            break;
        }
        return DefWindowProcW(hwnd, msg, wp, lp);
    }
}

/// Native Win32 open-file dialog helper (COM Common Item Dialog via `dui.window.file_dialog`).
string browseOpenConfigFile(string initialPath, string title) @trusted
{
    import dui.window.file_dialog : FileDialogFilter, openFileDialog;
    import std.path : dirName;
    import std.file : exists, isDir;
    static immutable FileDialogFilter[] filters = [
        FileDialogFilter("Config Files", "*.json;*.json5;*.kdl;*.sdl;*.toml;*.yaml;*.yml;*.ini;*.cfg;*.tfvars"),
        FileDialogFilter("All Files", "*.*"),
    ];
    string initDir;
    if (initialPath.length)
    {
        try
            initDir = (exists(initialPath) && isDir(initialPath)) ? initialPath : dirName(initialPath);
        catch (Exception)
            initDir = null;
    }
    return openFileDialog(null, title, filters, initDir);
}

/// Render an offscreen PNG screenshot via the GDI DIB backend (for `--dump-shots`).
bool renderOffscreenPng(ref DuiApp app, uint w, uint h, string outPath) @trusted
{
    loadBundledGoogleSans();
    initGdiMeasure();
    gMeasureScale = 1.0f;
    auto dib = new GdiDibBackend();
    scope (exit) dib.shutdown();
    auto prev = app.dew.backend;
    app.dew.backend = dib;
    scope (exit) app.dew.backend = prev;
    app.dew.setContentScale(ScaleFactor.uniform(1.0f));
    app.dew.resize(w, h);
    app.requestRebuild();
    app.frame(0);
    return dib.writePng(outPath);
}

private extern (Windows) LRESULT ucWndProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) nothrow
{
    try
    {
        if (auto p = hwnd in gHosts)
            return (*p).handle(msg, wp, lp);
    }
    catch (Throwable)
    {
    }
    return DefWindowProcW(hwnd, msg, wp, lp);
}

unittest
{
    cleanupFontCache();
    HFONT first = fontFor(14, false, "Google Sans");
    assert(first !is null);
    foreach (_; 0 .. 2000)
    {
        assert(fontFor(14, false, "Google Sans") is first);
    }
    assert(gFontCacheCount == 1);
    HFONT bold = fontFor(14, true, "Google Sans");
    assert(bold !is null && bold !is first);
    assert(gFontCacheCount == 2);
    cleanupFontCache();
    assert(gFontCacheCount == 0);
}
