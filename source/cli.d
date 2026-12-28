/**
 * FreeCLI-aligned `--json` CLI dispatcher for PkgPublish.
 * Includes the WinGet PR overflow queue, reusable GitHub PR quota probe,
 * Antigravity auto-trigger, non-intrusive calendar sync, and background daemon.
 */
module cli;

import agy_trigger;
import calendar_sync;
import console_attach : attachParentConsoleIfAny;
import daemon;
import github_interface;
import model;
import std.algorithm : canFind;
import std.conv : to;
import std.datetime : Clock;
import std.json;
import std.stdio : writeln;
import std.string : startsWith, toLower;
import winget_queue;

private string getFlagValue(string[] args, string flag, string fallback = "") @safe pure
{
    const eqPrefix = flag ~ "=";
    for (size_t i = 0; i < args.length; i++)
    {
        if (args[i].startsWith(eqPrefix))
            return args[i][eqPrefix.length .. $];
        if (args[i] == flag && i + 1 < args.length)
            return args[i + 1];
    }
    return fallback;
}

private uint getFlagUint(string[] args, string flag, uint fallback) @safe
{
    const v = getFlagValue(args, flag, "");
    if (!v.length)
        return fallback;
    try
        return to!uint(v);
    catch (Exception)
        return fallback;
}

private int getFlagInt(string[] args, string flag, int fallback) @safe
{
    const v = getFlagValue(args, flag, "");
    if (!v.length)
        return fallback;
    try
        return to!int(v);
    catch (Exception)
        return fallback;
}

/// Handle CLI invocations. Returns -1 when GUI should launch, -2 for --self-test, -3 for --dump-shots.
int runCliIfRequested(string[] args) @trusted
{
    if (args.length <= 1)
        return -1;
    const cmd = args[1];
    if (cmd == "--self-test")
        return -2;
    if (cmd == "--dump-shots")
        return -3;

    // Daemon loop runs completely headless — do not attach a parent console for detached workers
    if (cmd == "daemon" && args.length >= 3 && args[2] == "run")
    {
        const interval = getFlagUint(args, "--interval", 900);
        const maxConc = getFlagUint(args, "--max-concurrent", 15);
        const autoTrig = !args.canFind("--no-auto-trigger");
        const once = args.canFind("--once");
        return runDaemonLoop(interval, maxConc, autoTrig, once);
    }

    attachParentConsoleIfAny();

    if (cmd == "--version" || cmd == "-V" || cmd == "version")
    {
        writeln(pkgPublishVersion);
        return 0;
    }
    if (cmd == "--help" || cmd == "-h" || cmd == "help")
    {
        writeln("pkgpublish " ~ pkgPublishVersion ~ " — Guided WinGet & Homebrew publication tracker + PR overflow daemon");
        writeln("");
        writeln("Usage:");
        writeln("  pkgpublish                         Launch the desktop dashboard");
        writeln("  pkgpublish --version               Print version");
        writeln("  pkgpublish --self-test             Run headless UI + CLI verification");
        writeln("  pkgpublish --dump-shots <dir>      Render offscreen GUI verification PNGs");
        writeln("  pkgpublish status [--json]         Print org/app publishing matrix");
        writeln("  pkgpublish scan [--json]           Scan CODE_ROOT for releasable repos");
        writeln("  pkgpublish step --app <id> --step <step-id> --state <pending|done|blocked> [--note <text>]");
        writeln("  pkgpublish winget-manifest --app <id> --version <v> --url <url> --sha256 <hex>");
        writeln("  pkgpublish brew-formula --app <id> --version <v> --url <url> --sha256 <hex>");
        writeln("");
        writeln("GitHub PR quota, overflow queue, calendar & daemon:");
        writeln("  pkgpublish github probe [--author <u>] [--repo <o/r>] [--max-concurrent <n>] [--json]");
        writeln("  pkgpublish queue list [--json]");
        writeln("  pkgpublish queue add --winget-id <id> --org <o> --repo <r> --version <v> [--branch <b>] [--reason <t>] [--priority <n>] [--source <s>] [--json]");
        writeln("  pkgpublish queue remove --id <id> [--json]");
        writeln("  pkgpublish queue mark --id <id> --status <queued|triggered|submitted|skipped|blocked> [--pr-url <url>] [--note <t>] [--json]");
        writeln("  pkgpublish queue trigger [--id <id>] [--dry-run] [--json]");
        writeln("  pkgpublish queue discover [--code-root <p>] [--apply] [--no-chats] [--json]");
        writeln("  pkgpublish daemon start|stop|status|run|install-startup|uninstall-startup [--interval <s>] [--max-concurrent <n>] [--once] [--no-auto-trigger] [--json]");
        writeln("  pkgpublish calendar export|open|google-url [--id <id>] [--out <p>] [--json]");
        return 0;
    }

    const wantJson = args.canFind("--json");

    if (cmd == "github")
    {
        const sub = args.length >= 3 ? args[2] : "probe";
        if (sub == "probe")
        {
            auto store = loadQueueStore();
            const author = getFlagValue(args, "--author", store.config.author);
            const repo = getFlagValue(args, "--repo", store.config.targetRepo);
            const maxC = getFlagUint(args, "--max-concurrent", store.config.maxConcurrent);
            auto snap = probeOpenPullRequests(repo, author, maxC);
            store.config.author = author;
            store.config.targetRepo = repo;
            store.config.maxConcurrent = maxC;
            store.lastProbe = snap;
            recomputeScheduleDates(store);
            saveQueueStore(store);
            uint dPid = 0;
            const dRun = isDaemonRunning(dPid);
            writeLiveStatusSnapshot(store, dRun, dPid, false);
            if (store.config.calendarAutoExport)
                exportIcsFile(store);
            if (wantJson)
            {
                writeln(quotaToJson(snap).toPrettyString());
            }
            else
            {
                writeln("GitHub probe ", repo, " author=", author,
                    ": open=", snap.openCount, "/", snap.maxConcurrent,
                    " slots=", snap.availableSlots,
                    snap.error.length ? (" ERROR=" ~ snap.error) : "");
                foreach (ref pr; snap.openPrs)
                    writeln("  #", pr.number, " ", pr.title, " [", pr.validationPassed ? "passed" : "pending", "]");
            }
            return snap.error.length ? 1 : 0;
        }
        writeln("Error: unknown github subcommand: ", sub);
        return 2;
    }

    if (cmd == "queue")
    {
        const sub = args.length >= 3 ? args[2] : "list";
        auto store = loadQueueStore();

        if (sub == "list")
        {
            if (wantJson)
            {
                writeln(queueStoreToJson(store).toPrettyString());
            }
            else
            {
                writeln("WinGet PR Queue: ", store.items.length, " item(s) | Open PRs: ",
                    store.lastProbe.openCount, "/", store.lastProbe.maxConcurrent,
                    " | Slots open: ", store.lastProbe.availableSlots);
                foreach (ref it; store.items)
                    writeln("  [", it.status, "] p=", it.priority, " ", it.wingetId, " v", it.version_,
                        it.scheduledFor.length ? (" sched=" ~ it.scheduledFor) : "",
                        it.forkBranch.length ? (" branch=" ~ it.forkBranch) : "");
            }
            return 0;
        }
        if (sub == "add")
        {
            const wid = getFlagValue(args, "--winget-id");
            if (!wid.length)
            {
                writeln("Error: --winget-id is required.");
                return 2;
            }
            string infOrg, infRepo;
            inferOrgRepoFromWingetId(wid, infOrg, infRepo);
            WingetQueueItem it;
            it.id = normalizeItemId(wid);
            it.wingetId = wid;
            it.org = getFlagValue(args, "--org", infOrg);
            it.repo = getFlagValue(args, "--repo", infRepo);
            it.version_ = getFlagValue(args, "--version", "0.1.0");
            it.forkBranch = getFlagValue(args, "--branch");
            it.status = getFlagValue(args, "--status", "queued");
            it.priority = getFlagInt(args, "--priority", 50);
            it.source = getFlagValue(args, "--source", "manual");
            it.reason = getFlagValue(args, "--reason", "Queued manually via pkgpublish CLI");
            it.addedAt = Clock.currTime().toISOExtString();
            const added = upsertQueueItem(store, it);
            recomputeScheduleDates(store);
            saveQueueStore(store);
            uint dPid = 0;
            writeLiveStatusSnapshot(store, isDaemonRunning(dPid), dPid, false);
            if (store.config.calendarAutoExport)
                exportIcsFile(store);
            if (wantJson)
            {
                JSONValue o = JSONValue.emptyObject;
                o["ok"] = true;
                o["added"] = added;
                o["id"] = it.id;
                o["wingetId"] = it.wingetId;
                writeln(o.toPrettyString());
            }
            else
            {
                writeln(added ? "Added " : "Updated ", it.wingetId, " v", it.version_, " (id=", it.id, ")");
            }
            return 0;
        }
        if (sub == "remove")
        {
            const id = getFlagValue(args, "--id");
            if (!id.length)
            {
                writeln("Error: --id is required.");
                return 2;
            }
            const ok = removeQueueItem(store, id);
            recomputeScheduleDates(store);
            saveQueueStore(store);
            uint dPid = 0;
            writeLiveStatusSnapshot(store, isDaemonRunning(dPid), dPid, false);
            if (store.config.calendarAutoExport)
                exportIcsFile(store);
            if (wantJson)
            {
                JSONValue o = JSONValue.emptyObject;
                o["ok"] = ok;
                o["id"] = id;
                writeln(o.toPrettyString());
            }
            else
            {
                writeln(ok ? "Removed " : "Not found: ", id);
            }
            return ok ? 0 : 1;
        }
        if (sub == "mark")
        {
            const id = getFlagValue(args, "--id");
            const status = getFlagValue(args, "--status");
            const prUrl = getFlagValue(args, "--pr-url");
            const note = getFlagValue(args, "--note");
            if (!id.length || !status.length)
            {
                writeln("Error: --id and --status are required.");
                return 2;
            }
            if (status != "queued" && status != "triggered" && status != "submitted" &&
                status != "skipped" && status != "blocked")
            {
                writeln("Error: --status must be queued, triggered, submitted, skipped, or blocked.");
                return 2;
            }
            const ok = markQueueItem(store, id, status, prUrl, note);
            if (!ok)
            {
                writeln("Error: unknown queue item: ", id);
                return 1;
            }
            recomputeScheduleDates(store);
            saveQueueStore(store);
            uint dPid = 0;
            writeLiveStatusSnapshot(store, isDaemonRunning(dPid), dPid, false);
            if (store.config.calendarAutoExport)
                exportIcsFile(store);
            if (wantJson)
            {
                JSONValue o = JSONValue.emptyObject;
                o["ok"] = true;
                o["id"] = id;
                o["status"] = status;
                o["prUrl"] = prUrl;
                writeln(o.toPrettyString());
            }
            else
            {
                writeln("Marked ", id, " -> ", status);
            }
            return 0;
        }
        if (sub == "trigger")
        {
            const id = getFlagValue(args, "--id");
            const dryRun = args.canFind("--dry-run");
            WingetQueueItem* target = null;
            if (id.length)
            {
                const needle = id.toLower;
                foreach (ref it; store.items)
                {
                    if (it.id.toLower == needle || it.wingetId.toLower == needle)
                    {
                        target = &it;
                        break;
                    }
                }
            }
            else
            {
                target = pickNextTriggerCandidate(store);
                if (target is null && dryRun)
                {
                    foreach (ref it; store.items)
                    {
                        if (it.status == "queued")
                        {
                            target = &it;
                            break;
                        }
                    }
                }
            }
            if (target is null)
            {
                if (wantJson)
                {
                    JSONValue o = JSONValue.emptyObject;
                    o["ok"] = false;
                    o["message"] = "No eligible queued item (or no open PR slots / cooldown active).";
                    writeln(o.toPrettyString());
                }
                else
                {
                    writeln("No eligible queued item (open=", store.lastProbe.openCount, "/",
                        store.lastProbe.maxConcurrent, " slots=", store.lastProbe.availableSlots, ").");
                }
                return 1;
            }
            auto tr = triggerAntigravitySubmission(*target, store.config, dryRun);
            if (!dryRun)
            {
                store.lastTrigger = tr;
                if (tr.ok)
                {
                    target.status = "triggered";
                    target.lastTriggeredAt = tr.triggeredAt;
                    target.lastConversationId = tr.conversationId;
                    target.notes = tr.message;
                }
                saveQueueStore(store);
                uint dPid = 0;
                writeLiveStatusSnapshot(store, isDaemonRunning(dPid), dPid, false);
                if (store.config.calendarAutoExport)
                    exportIcsFile(store);
            }
            if (wantJson)
            {
                writeln(triggerToJson(tr).toPrettyString());
            }
            else
            {
                writeln("[", tr.transport, "] ok=", tr.ok, " ", tr.wingetId, " v", tr.version_);
                writeln(tr.message);
            }
            return tr.ok ? 0 : 1;
        }
        if (sub == "discover")
        {
            const root = getFlagValue(args, "--code-root", defaultCodeRoot());
            const apply = args.canFind("--apply");
            const includeChats = !args.canFind("--no-chats");
            auto rep = discoverBlockedPackages(root, store, includeChats, apply);
            if (apply)
            {
                saveQueueStore(store);
                uint dPid = 0;
                writeLiveStatusSnapshot(store, isDaemonRunning(dPid), dPid, false);
                if (store.config.calendarAutoExport)
                    exportIcsFile(store);
            }
            if (wantJson)
            {
                JSONValue o = JSONValue.emptyObject;
                o["applied"] = apply;
                o["openPrCount"] = rep.openPrCount;
                o["forkBranchCount"] = rep.forkBranchCount;
                o["repoScanCount"] = rep.repoScanCount;
                JSONValue cArr = JSONValue(cast(JSONValue[])[]);
                foreach (ref c; rep.candidates)
                    cArr.array ~= itemToJson(c);
                o["candidates"] = cArr;
                JSONValue opArr = JSONValue(cast(JSONValue[])[]);
                foreach (s; rep.skippedAlreadyOpen)
                    opArr.array ~= JSONValue(s);
                o["skippedAlreadyOpen"] = opArr;
                JSONValue mgArr = JSONValue(cast(JSONValue[])[]);
                foreach (s; rep.skippedAlreadyMerged)
                    mgArr.array ~= JSONValue(s);
                o["skippedAlreadyMerged"] = mgArr;
                JSONValue cmArr = JSONValue(cast(JSONValue[])[]);
                foreach (s; rep.chatMentions)
                    cmArr.array ~= JSONValue(s);
                o["chatMentions"] = cmArr;
                writeln(o.toPrettyString());
            }
            else
            {
                writeln("Discovered ", rep.candidates.length, " blocked/unsubmitted candidate(s) (open PRs=",
                    rep.openPrCount, ", fork branches=", rep.forkBranchCount, ", repos=", rep.repoScanCount, ")");
                foreach (ref c; rep.candidates)
                    writeln("  [", c.source, "] ", c.wingetId, " v", c.version_,
                        c.forkBranch.length ? (" (" ~ c.forkBranch ~ ")") : "");
                if (apply)
                    writeln("Applied to queue: ", defaultQueuePath());
            }
            return 0;
        }
        writeln("Error: unknown queue subcommand: ", sub);
        return 2;
    }

    if (cmd == "daemon")
    {
        const sub = args.length >= 3 ? args[2] : "status";
        const interval = getFlagUint(args, "--interval", 900);
        const maxConc = getFlagUint(args, "--max-concurrent", 15);
        const autoTrig = !args.canFind("--no-auto-trigger");

        if (sub == "start")
        {
            const rc = startDaemonDetached(interval, maxConc, autoTrig);
            uint pid = 0;
            const running = isDaemonRunning(pid);
            if (wantJson)
            {
                JSONValue o = JSONValue.emptyObject;
                o["ok"] = (rc == 0);
                o["running"] = running;
                o["pid"] = pid;
                o["logPath"] = daemonLogPath();
                writeln(o.toPrettyString());
            }
            else
            {
                writeln(running ? "PkgPublish daemon running" : "PkgPublish daemon start issued",
                    " pid=", pid, " log=", daemonLogPath());
            }
            return rc;
        }
        if (sub == "stop")
        {
            const rc = stopDaemon();
            if (wantJson)
            {
                JSONValue o = JSONValue.emptyObject;
                o["ok"] = (rc == 0);
                o["running"] = false;
                writeln(o.toPrettyString());
            }
            else
            {
                writeln("PkgPublish daemon stopped.");
            }
            return rc;
        }
        if (sub == "status")
        {
            uint pid = 0;
            const running = isDaemonRunning(pid);
            auto store = loadQueueStore();
            if (wantJson)
            {
                writeln(buildLiveStatusJson(store, running, pid, false).toPrettyString());
            }
            else
            {
                writeln("Daemon: ", running ? "running" : "stopped",
                    running ? (" (pid=" ~ to!string(pid) ~ ")") : "");
                writeln("Open PRs: ", store.lastProbe.openCount, "/", store.lastProbe.maxConcurrent,
                    " | Slots open: ", store.lastProbe.availableSlots);
                writeln("Queue: ", store.items.length, " item(s) | Live status: ", defaultLiveStatusPath());
                writeln("Calendar: ", defaultCalendarPath());
                writeln("Log: ", daemonLogPath());
            }
            return 0;
        }
        if (sub == "install-startup")
        {
            string msg;
            const ok = installWindowsStartupTask(msg);
            if (wantJson)
            {
                JSONValue o = JSONValue.emptyObject;
                o["ok"] = ok;
                o["message"] = msg;
                writeln(o.toPrettyString());
            }
            else
            {
                writeln(ok ? "Installed startup task: " : "Failed: ", msg);
            }
            return ok ? 0 : 1;
        }
        if (sub == "uninstall-startup")
        {
            string msg;
            const ok = uninstallWindowsStartupTask(msg);
            if (wantJson)
            {
                JSONValue o = JSONValue.emptyObject;
                o["ok"] = ok;
                o["message"] = msg;
                writeln(o.toPrettyString());
            }
            else
            {
                writeln(ok ? "Removed startup task: " : "Failed: ", msg);
            }
            return ok ? 0 : 1;
        }
        writeln("Error: unknown daemon subcommand: ", sub);
        return 2;
    }

    if (cmd == "calendar")
    {
        const sub = args.length >= 3 ? args[2] : "export";
        auto store = loadQueueStore();
        if (sub == "export")
        {
            const outPath = getFlagValue(args, "--out", defaultCalendarPath());
            recomputeScheduleDates(store);
            const written = exportIcsFile(store, outPath);
            if (wantJson)
            {
                JSONValue o = JSONValue.emptyObject;
                o["ok"] = true;
                o["path"] = written;
                o["events"] = store.items.length;
                writeln(o.toPrettyString());
            }
            else
            {
                writeln("Exported ", store.items.length, " calendar item(s) to ", written);
            }
            return 0;
        }
        if (sub == "open")
        {
            const outPath = exportIcsFile(store, getFlagValue(args, "--out", defaultCalendarPath()));
            const ok = openSystemCalendarFile(outPath);
            if (wantJson)
            {
                JSONValue o = JSONValue.emptyObject;
                o["ok"] = ok;
                o["path"] = outPath;
                writeln(o.toPrettyString());
            }
            else
            {
                writeln(ok ? "Opened calendar file: " : "Failed to open: ", outPath);
            }
            return ok ? 0 : 1;
        }
        if (sub == "google-url")
        {
            const id = getFlagValue(args, "--id");
            foreach (ref it; store.items)
            {
                if (!id.length ? (it.status == "queued" || it.status == "blocked")
                    : (it.id.toLower == id.toLower || it.wingetId.toLower == id.toLower))
                {
                    const url = googleCalendarTemplateUrl(it);
                    if (wantJson)
                    {
                        JSONValue o = JSONValue.emptyObject;
                        o["wingetId"] = it.wingetId;
                        o["scheduledFor"] = it.scheduledFor;
                        o["url"] = url;
                        writeln(o.toPrettyString());
                    }
                    else
                    {
                        writeln(url);
                    }
                    return 0;
                }
            }
            writeln("Error: no matching queued calendar item.");
            return 1;
        }
        writeln("Error: unknown calendar subcommand: ", sub);
        return 2;
    }

    auto entries = loadState();

    if (cmd == "status")
    {
        if (wantJson)
        {
            writeln(catalogToJson(entries).toPrettyString());
        }
        else
        {
            foreach (ref e; entries)
            {
                size_t done = 0;
                foreach (ref sd; publishSteps)
                    if (auto sp = sd.id in e.steps)
                        if (sp.state == "done")
                            done++;
                writeln(e.org, "/", e.repo, " v", e.latestVersion, " [", done, "/", publishSteps.length, "] ", e.wingetId);
            }
        }
        return 0;
    }
    if (cmd == "scan")
    {
        auto root = getFlagValue(args, "--code-root", defaultCodeRoot());
        auto found = scanCodeRoot(root);
        if (wantJson)
        {
            JSONValue arr = JSONValue(cast(JSONValue[])[]);
            foreach (ref r; found)
            {
                JSONValue o = parseJSON("{}");
                o["org"] = r.org;
                o["repo"] = r.repo;
                o["path"] = r.path;
                o["hasReleaseYml"] = r.hasReleaseYml;
                o["hasInstallerKdl"] = r.hasInstallerKdl;
                o["version"] = r.versionText;
                arr.array ~= o;
            }
            JSONValue res = parseJSON("{}");
            res["codeRoot"] = root;
            res["count"] = found.length;
            res["repos"] = arr;
            writeln(res.toPrettyString());
        }
        else
        {
            writeln("Scanned ", root, ": ", found.length, " releasable repos");
            foreach (ref r; found)
                writeln("  ", r.org, "/", r.repo, " ", r.versionText,
                    r.hasReleaseYml ? " [release.yml]" : "",
                    r.hasInstallerKdl ? " [installer.kdl]" : "");
        }
        return 0;
    }
    if (cmd == "step")
    {
        const appId = getFlagValue(args, "--app");
        const stepId = getFlagValue(args, "--step");
        const state = getFlagValue(args, "--state", "done");
        const note = getFlagValue(args, "--note");
        if (!appId.length || !stepId.length)
        {
            writeln("Error: --app and --step are required.");
            return 2;
        }
        if (state != "pending" && state != "done" && state != "blocked")
        {
            writeln("Error: --state must be pending, done, or blocked.");
            return 2;
        }
        if (!setStepState(entries, appId, stepId, state, note))
        {
            writeln("Error: unknown app id: ", appId);
            return 1;
        }
        saveState(entries);
        if (wantJson)
        {
            JSONValue o = parseJSON("{}");
            o["ok"] = true;
            o["app"] = appId;
            o["step"] = stepId;
            o["state"] = state;
            o["note"] = note;
            writeln(o.toPrettyString());
        }
        else
        {
            writeln("Updated ", appId, " ", stepId, " -> ", state);
        }
        return 0;
    }
    if (cmd == "winget-manifest")
    {
        const appId = getFlagValue(args, "--app");
        const ver = getFlagValue(args, "--version");
        const url = getFlagValue(args, "--url");
        const sha = getFlagValue(args, "--sha256");
        foreach (ref e; entries)
        {
            if (e.id == appId || e.wingetId == appId || e.repo == appId)
            {
                writeln(emitWingetManifestBundle(e, ver.length ? ver : e.latestVersion, url, sha));
                return 0;
            }
        }
        writeln("Error: unknown app id: ", appId);
        return 1;
    }
    if (cmd == "brew-formula")
    {
        const appId = getFlagValue(args, "--app");
        const ver = getFlagValue(args, "--version");
        const url = getFlagValue(args, "--url");
        const sha = getFlagValue(args, "--sha256");
        foreach (ref e; entries)
        {
            if (e.id == appId || e.wingetId == appId || e.repo == appId)
            {
                writeln(emitHomebrewFormula(e, ver.length ? ver : e.latestVersion, url, sha));
                return 0;
            }
        }
        writeln("Error: unknown app id: ", appId);
        return 1;
    }
    return -1;
}
