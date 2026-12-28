/**
 * Non-intrusive calendar integration for the WinGet PR overflow queue:
 * - RFC 5545 `.ics` feed export (`TRANSP:TRANSPARENT`, so events never block free/busy time)
 * - Zero-auth Google Calendar quick-add template URLs
 * - OS default calendar launcher
 */
module calendar_sync;

import std.algorithm : canFind;
import std.array : replace;
import std.datetime : Clock, Date, days;
import std.format : format;
import std.process : Config, spawnProcess;
import winget_queue;

private string escapeIcsText(string s) @safe
{
    return s.replace("\\", "\\\\")
            .replace(";", "\\;")
            .replace(",", "\\,")
            .replace("\r\n", "\\n")
            .replace("\n", "\\n");
}

private string formatIcsDate(string isoDate) @safe
{
    if (isoDate.length < 10)
        return "";
    return isoDate[0 .. 4] ~ isoDate[5 .. 7] ~ isoDate[8 .. 10];
}

private string nextDayIcsDate(string isoDate) @trusted
{
    if (isoDate.length < 10)
        return "";
    try
    {
        auto d = Date.fromISOExtString(isoDate[0 .. 10]) + days(1);
        return format("%04d%02d%02d", d.year, cast(int) d.month, d.day);
    }
    catch (Exception)
    {
        return formatIcsDate(isoDate);
    }
}

private string urlEncode(string s) @safe
{
    string outStr;
    static immutable hex = "0123456789ABCDEF";
    foreach (ubyte b; cast(const(ubyte)[]) s)
    {
        if ((b >= 'A' && b <= 'Z') || (b >= 'a' && b <= 'z') ||
            (b >= '0' && b <= '9') || b == '-' || b == '_' || b == '.' || b == '~')
            outStr ~= cast(char) b;
        else if (b == ' ')
            outStr ~= '+';
        else
        {
            outStr ~= '%';
            outStr ~= hex[(b >> 4) & 0xF];
            outStr ~= hex[b & 0xF];
        }
    }
    return outStr;
}

/// Build an RFC 5545 `VCALENDAR` containing transparent (free/non-blocking) events
/// for all queued, blocked, triggered, and submitted WinGet packages.
string buildIcsCalendar(const ref WingetQueueStore store) @trusted
{
    const nowStamp = Clock.currTime().toISOString();
    const dtStamp = nowStamp.length >= 16 ? nowStamp[0 .. 15] ~ "Z" : "20261228T120000Z";

    string buf = "BEGIN:VCALENDAR\r\n"
        ~ "VERSION:2.0\r\n"
        ~ "PRODID:-//DevCentr//PkgPublish WinGet Queue//EN\r\n"
        ~ "CALSCALE:GREGORIAN\r\n"
        ~ "METHOD:PUBLISH\r\n"
        ~ "X-WR-CALNAME:DevCentr WinGet Queue\r\n"
        ~ "X-WR-CALDESC:Non-intrusive schedule for overflowed microsoft/winget-pkgs submissions\r\n";

    foreach (ref it; store.items)
    {
        string dateIso;
        string summaryPrefix;
        string statusStr;
        if (it.status == "queued" || it.status == "blocked")
        {
            dateIso = it.scheduledFor.length >= 10 ? it.scheduledFor[0 .. 10] : "";
            summaryPrefix = it.status == "blocked" ? "[WinGet Blocked] " : "[WinGet Queue] ";
            statusStr = "TENTATIVE";
        }
        else if (it.status == "triggered" || it.status == "submitted")
        {
            dateIso = it.lastTriggeredAt.length >= 10 ? it.lastTriggeredAt[0 .. 10]
                : (it.scheduledFor.length >= 10 ? it.scheduledFor[0 .. 10] : "");
            summaryPrefix = it.status == "submitted" ? "[WinGet Submitted] " : "[WinGet Triggered] ";
            statusStr = "CONFIRMED";
        }
        else
        {
            continue;
        }
        if (dateIso.length < 10)
            continue;

        const dtStart = formatIcsDate(dateIso);
        const dtEnd = nextDayIcsDate(dateIso);
        string desc = format("Package: %s v%s\nRepo: https://github.com/%s/%s\nStatus: %s\nOpen PRs at export: %u/%u",
            it.wingetId, it.version_, it.org, it.repo, it.status,
            store.lastProbe.openCount, store.lastProbe.maxConcurrent);
        if (it.forkBranch.length)
            desc ~= "\nFork branch: " ~ it.forkBranch;
        if (it.prUrl.length)
            desc ~= "\nPR: " ~ it.prUrl;
        if (it.reason.length)
            desc ~= "\nReason: " ~ it.reason;
        desc ~= "\nTrigger manually: pkgpublish queue trigger --id " ~ it.id;

        buf ~= "BEGIN:VEVENT\r\n"
            ~ "UID:pkgpublish-winget-" ~ escapeIcsText(it.id) ~ "@devcentr.org\r\n"
            ~ "DTSTAMP:" ~ dtStamp ~ "\r\n"
            ~ "DTSTART;VALUE=DATE:" ~ dtStart ~ "\r\n"
            ~ "DTEND;VALUE=DATE:" ~ dtEnd ~ "\r\n"
            ~ "TRANSP:TRANSPARENT\r\n"
            ~ "STATUS:" ~ statusStr ~ "\r\n"
            ~ "SUMMARY:" ~ escapeIcsText(summaryPrefix ~ it.wingetId ~ " " ~ it.version_) ~ "\r\n"
            ~ "DESCRIPTION:" ~ escapeIcsText(desc) ~ "\r\n"
            ~ "END:VEVENT\r\n";
    }

    buf ~= "END:VCALENDAR\r\n";
    return buf;
}

/// Write `winget-schedule.ics` atomically and return its path.
string exportIcsFile(const ref WingetQueueStore store, string outPath = "") @trusted
{
    if (!outPath.length)
        outPath = defaultCalendarPath();
    writeFileAtomic(outPath, buildIcsCalendar(store));
    return outPath;
}

/// Build a zero-auth Google Calendar quick-add URL (non-blocking Free event).
string googleCalendarTemplateUrl(const ref WingetQueueItem item) @trusted
{
    const dateIso = item.scheduledFor.length >= 10 ? item.scheduledFor[0 .. 10] : todayIsoDate();
    const dtStart = formatIcsDate(dateIso);
    const dtEnd = nextDayIcsDate(dateIso);
    const text = format("[WinGet Queue] %s %s", item.wingetId, item.version_);
    string details = format("Repo: https://github.com/%s/%s\nStatus: %s\nTrigger: pkgpublish queue trigger --id %s",
        item.org, item.repo, item.status, item.id);
    if (item.forkBranch.length)
        details ~= "\nFork branch: " ~ item.forkBranch;
    if (item.reason.length)
        details ~= "\nReason: " ~ item.reason;
    return "https://calendar.google.com/calendar/render?action=TEMPLATE"
        ~ "&text=" ~ urlEncode(text)
        ~ "&dates=" ~ dtStart ~ "/" ~ dtEnd
        ~ "&details=" ~ urlEncode(details)
        ~ "&trp=false";
}

/// Open an `.ics` file in the OS default calendar app (non-blocking).
bool openSystemCalendarFile(string icsPath) @trusted
{
    if (!icsPath.length)
        return false;
    try
    {
        version (Windows)
            spawnProcess(["cmd", "/c", "start", "", icsPath], null, Config.suppressConsole | Config.detached);
        else
            spawnProcess(["xdg-open", icsPath], null, Config.detached);
        return true;
    }
    catch (Exception)
    {
        return false;
    }
}

unittest
{
    WingetQueueStore st;
    st.lastProbe.openCount = 16;
    st.lastProbe.maxConcurrent = 15;
    WingetQueueItem it;
    it.id = "devcentr-repodrive";
    it.wingetId = "DevCentr.RepoDrive";
    it.org = "dev-centr";
    it.repo = "repo-drive";
    it.version_ = "0.3.0";
    it.forkBranch = "devcentr-repodrive-0.3.0";
    it.status = "queued";
    it.scheduledFor = "2026-12-31";
    it.reason = "Pending PR cap reached, waiting for slot";
    st.items ~= it;

    auto ics = buildIcsCalendar(st);
    assert(ics.canFind("BEGIN:VCALENDAR\r\n"));
    assert(ics.canFind("TRANSP:TRANSPARENT\r\n"));
    assert(ics.canFind("UID:pkgpublish-winget-devcentr-repodrive@devcentr.org\r\n"));
    assert(ics.canFind("DTSTART;VALUE=DATE:20261231\r\n"));
    assert(ics.canFind("DTEND;VALUE=DATE:20270101\r\n"));
    assert(ics.canFind("END:VCALENDAR\r\n"));

    auto url = googleCalendarTemplateUrl(it);
    assert(url.canFind("https://calendar.google.com/calendar/render?action=TEMPLATE"));
    assert(url.canFind("dates=20261231/20270101"));
    assert(url.canFind("trp=false"));
    assert(url.canFind("DevCentr.RepoDrive"));
}
