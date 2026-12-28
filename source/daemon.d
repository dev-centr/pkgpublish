/**
 * Singleton background monitor daemon for WinGet PR slot probing, live-status
 * publishing (DevHome + PkgPublish GUI), `.ics` calendar export, and Antigravity
 * auto-triggering when a submission slot opens.
 */
module daemon;

import agy_trigger;
import calendar_sync;
import core.thread : Thread;
import core.time : msecs;
import github_interface;
import std.datetime : Clock;
import std.file : append, exists, mkdirRecurse, readText, remove, thisExePath, write;
import std.format : format;
import std.json;
import std.path : buildPath;
import std.process : Config, execute, spawnProcess, thisProcessID;
import std.stdio : File;
import std.string : strip;
import winget_queue;

version (Windows)
{
    import core.sys.windows.windows : CloseHandle, DWORD, GetExitCodeProcess,
        HANDLE, OpenProcess, STILL_ACTIVE, TerminateProcess;
    private enum DWORD PROCESS_QUERY_LIMITED_INFORMATION_ = 0x1000;
    private enum DWORD PROCESS_TERMINATE_ = 0x0001;
}
else
{
    import core.sys.posix.signal : kill, SIGTERM;
}

string daemonPidPath() @trusted
{
    return buildPath(pkgPublishStateDir(), "daemon.pid");
}

string daemonStopPath() @trusted
{
    return buildPath(pkgPublishStateDir(), "daemon.stop");
}

string daemonLogPath() @trusted
{
    return buildPath(defaultLogsDir(), "daemon.log");
}

private void logDaemon(string msg) @trusted
{
    try
    {
        auto dir = defaultLogsDir();
        if (!exists(dir))
            mkdirRecurse(dir);
        append(daemonLogPath(), Clock.currTime().toISOExtString() ~ " " ~ msg ~ "\n");
    }
    catch (Exception)
    {
    }
}

bool isProcessAlive(uint pid) @trusted
{
    if (pid == 0)
        return false;
    version (Windows)
    {
        HANDLE h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION_, 0, cast(DWORD) pid);
        if (h is null)
            return false;
        scope (exit) CloseHandle(h);
        DWORD code = 0;
        if (!GetExitCodeProcess(h, &code))
            return false;
        return code == STILL_ACTIVE;
    }
    else
    {
        return kill(cast(int) pid, 0) == 0;
    }
}

bool isDaemonRunning(out uint pid) @trusted
{
    pid = 0;
    const p = daemonPidPath();
    if (!exists(p))
        return false;
    try
    {
        auto root = parseJSON(readText(p));
        if (root.type == JSONType.object)
        {
            if (auto idP = "pid" in root)
            {
                if (idP.type == JSONType.integer && idP.integer > 0)
                    pid = cast(uint) idP.integer;
                else if (idP.type == JSONType.uinteger)
                    pid = cast(uint) idP.uinteger;
            }
        }
    }
    catch (Exception)
    {
        return false;
    }
    return isProcessAlive(pid);
}

private void writePidFile(uint pid, uint intervalSeconds, uint maxConcurrent, bool paused) @trusted
{
    JSONValue o = JSONValue.emptyObject;
    o["pid"] = pid;
    o["startedAt"] = Clock.currTime().toISOExtString();
    o["intervalSeconds"] = intervalSeconds;
    o["maxConcurrent"] = maxConcurrent;
    o["paused"] = paused;
    writeFileAtomic(daemonPidPath(), o.toPrettyString() ~ "\n");
}

/// Start the daemon detached (singleton: reports existing PID if already running).
int startDaemonDetached(uint intervalSeconds = 900, uint maxConcurrent = 15, bool autoTrigger = true) @trusted
{
    uint existingPid = 0;
    if (isDaemonRunning(existingPid))
    {
        logDaemon(format("start requested; already running pid=%u", existingPid));
        return 0;
    }
    if (exists(daemonStopPath()))
    {
        try remove(daemonStopPath());
        catch (Exception) {}
    }
    auto logsDir = defaultLogsDir();
    if (!exists(logsDir))
        mkdirRecurse(logsDir);

    try
    {
        auto exe = thisExePath();
        string[] args = [
            exe, "daemon", "run",
            "--interval", format("%u", intervalSeconds),
            "--max-concurrent", format("%u", maxConcurrent)
        ];
        if (!autoTrigger)
            args ~= "--no-auto-trigger";
        auto inFile = File("NUL", "rb");
        version (Posix)
            inFile = File("/dev/null", "rb");
        auto outFile = File(daemonLogPath(), "ab");
        auto pidObj = spawnProcess(args, inFile, outFile, outFile, null, Config.suppressConsole | Config.detached);
        logDaemon(format("spawned detached daemon pid=%d interval=%us max=%u", pidObj.processID, intervalSeconds, maxConcurrent));
        // Brief pause so PID file appears immediately for callers checking status
        foreach (_; 0 .. 10)
        {
            uint check = 0;
            if (isDaemonRunning(check))
                break;
            Thread.sleep(50.msecs);
        }
        return 0;
    }
    catch (Exception e)
    {
        logDaemon("failed to start daemon: " ~ e.msg);
        return 1;
    }
}

/// Gracefully stop the running daemon (writes sentinel file, then waits up to 3s).
int stopDaemon() @trusted
{
    uint pid = 0;
    if (!isDaemonRunning(pid))
    {
        if (exists(daemonPidPath()))
            try remove(daemonPidPath()); catch (Exception) {}
        auto st = loadQueueStore();
        writeLiveStatusSnapshot(st, false, 0, false);
        return 0;
    }
    try
        writeFileAtomic(daemonStopPath(), Clock.currTime().toISOExtString() ~ "\n");
    catch (Exception) {}

    foreach (_; 0 .. 30)
    {
        if (!isProcessAlive(pid))
            break;
        Thread.sleep(100.msecs);
    }
    if (isProcessAlive(pid))
    {
        version (Windows)
        {
            HANDLE h = OpenProcess(PROCESS_TERMINATE_, 0, cast(DWORD) pid);
            if (h !is null)
            {
                TerminateProcess(h, 0);
                CloseHandle(h);
            }
        }
        else
        {
            kill(cast(int) pid, SIGTERM);
        }
    }
    if (exists(daemonPidPath()))
        try remove(daemonPidPath()); catch (Exception) {}
    if (exists(daemonStopPath()))
        try remove(daemonStopPath()); catch (Exception) {}
    auto st = loadQueueStore();
    writeLiveStatusSnapshot(st, false, 0, false);
    logDaemon(format("stopped daemon pid=%u", pid));
    return 0;
}

/// Execute one monitor tick: probe GitHub, recompute schedule, auto-trigger if slot open,
/// export `.ics`, and write `winget-live-status.json`.
void runDaemonTick(ref WingetQueueStore store, uint maxConcurrent, bool autoTrigger, bool daemonRunning, uint pid) @trusted
{
    if (maxConcurrent > 0)
        store.config.maxConcurrent = maxConcurrent;
    store.lastProbe = probeOpenPullRequests(
        store.config.targetRepo,
        store.config.author,
        store.config.maxConcurrent
    );
    recomputeScheduleDates(store);

    if (autoTrigger && store.config.autoTriggerEnabled)
    {
        auto cand = pickNextTriggerCandidate(store);
        if (cand !is null)
        {
            auto tr = triggerAntigravitySubmission(*cand, store.config, false);
            store.lastTrigger = tr;
            if (tr.ok)
            {
                cand.status = "triggered";
                cand.lastTriggeredAt = tr.triggeredAt;
                cand.lastConversationId = tr.conversationId;
                cand.notes = tr.message;
                logDaemon(format("triggered %s v%s via %s (%s)", cand.wingetId, cand.version_, tr.transport, tr.conversationId));
            }
            else
            {
                logDaemon(format("trigger failed for %s: %s", cand.wingetId, tr.message));
            }
        }
    }

    saveQueueStore(store);
    if (store.config.calendarAutoExport)
        exportIcsFile(store);
    writeLiveStatusSnapshot(store, daemonRunning, pid, false);
    logDaemon(format("tick open=%u/%u slots=%u error=%s",
        store.lastProbe.openCount, store.lastProbe.maxConcurrent,
        store.lastProbe.availableSlots, store.lastProbe.error.length ? store.lastProbe.error : "none"));
}

private void removeQuiet(string p) @trusted nothrow
{
    try
    {
        if (exists(p))
            remove(p);
    }
    catch (Exception)
    {
    }
}

/// Run the background monitor loop (or a single tick if `once == true`).
int runDaemonLoop(uint intervalSeconds = 900, uint maxConcurrent = 15, bool autoTrigger = true, bool once = false) @trusted
{
    const myPid = cast(uint) thisProcessID;
    if (!once)
    {
        removeQuiet(daemonStopPath());
        writePidFile(myPid, intervalSeconds, maxConcurrent, false);
        logDaemon(format("daemon loop started pid=%u interval=%us max=%u autoTrigger=%s",
            myPid, intervalSeconds, maxConcurrent, autoTrigger));
    }

    scope (exit)
    {
        if (!once)
        {
            auto st = loadQueueStore();
            writeLiveStatusSnapshot(st, false, 0, false);
            removeQuiet(daemonPidPath());
            removeQuiet(daemonStopPath());
            logDaemon(format("daemon loop exited pid=%u", myPid));
        }
    }

    while (true)
    {
        auto store = loadQueueStore();
        runDaemonTick(store, maxConcurrent, autoTrigger, !once, once ? 0 : myPid);
        if (once)
            break;

        const waitSec = intervalSeconds > 0 ? intervalSeconds : 900;
        foreach (_; 0 .. waitSec)
        {
            if (exists(daemonStopPath()))
                return 0;
            Thread.sleep(1000.msecs);
        }
    }
    return 0;
}

bool installWindowsStartupTask(out string msg) @trusted
{
    version (Windows)
    {
        const exe = thisExePath();
        const tr = "\"" ~ exe ~ "\" daemon start";
        try
        {
            auto res = execute(
                [
                    "schtasks.exe", "/Create",
                    "/TN", "DevCentr-PkgPublish-Daemon",
                    "/SC", "ONLOGON",
                    "/RL", "LIMITED",
                    "/F",
                    "/TR", tr
                ],
                null,
                Config.suppressConsole
            );
            msg = res.output.strip;
            return res.status == 0;
        }
        catch (Exception e)
        {
            msg = e.msg;
            return false;
        }
    }
    else
    {
        msg = "Startup task installation is Windows-only.";
        return false;
    }
}

bool uninstallWindowsStartupTask(out string msg) @trusted
{
    version (Windows)
    {
        try
        {
            auto res = execute(
                ["schtasks.exe", "/Delete", "/TN", "DevCentr-PkgPublish-Daemon", "/F"],
                null,
                Config.suppressConsole
            );
            msg = res.output.strip;
            return res.status == 0;
        }
        catch (Exception e)
        {
            msg = e.msg;
            return false;
        }
    }
    else
    {
        msg = "Startup task removal is Windows-only.";
        return false;
    }
}
