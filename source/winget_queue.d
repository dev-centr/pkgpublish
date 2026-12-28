/**
 * Persistent WinGet PR overflow queue, multi-source discovery engine,
 * scheduling projection, and DevHome live-status snapshot emitter.
 */
module winget_queue;

import github_interface;
import std.algorithm : canFind, sort;
import std.array : replace;
import std.conv : to;
import std.datetime : Clock, Date, days, SysTime;
import std.file : dirEntries, exists, isDir, mkdirRecurse, readText, rename, SpanMode, write;
import std.format : format;
import std.json;
import std.path : baseName, buildPath, dirName;
import std.process : Config, environment, execute;
import std.regex : matchFirst, regex;
import std.string : indexOf, lastIndexOf, startsWith, strip, toLower;

struct WingetQueueItem
{
    string id;
    string wingetId;
    string org;
    string repo;
    string version_;
    string forkBranch;
    string status = "queued"; /// "queued" | "triggered" | "submitted" | "skipped" | "blocked"
    int priority = 50;        /// lower = earlier
    string source = "manual"; /// "fork-branch" | "repo-scan" | "chat-scan" | "manual"
    string reason;
    string addedAt;
    string scheduledFor;      /// projected YYYY-MM-DD
    string lastTriggeredAt;
    string lastConversationId;
    string prUrl;
    string notes;
}

struct WingetQueueConfig
{
    string author = "AMDphreak";
    string targetRepo = "microsoft/winget-pkgs";
    uint maxConcurrent = 15;
    uint pollIntervalSeconds = 900;
    uint triggerCooldownMinutes = 120;
    uint estimatedDaysPerSlot = 3;
    bool autoTriggerEnabled = true;
    string antigravityModel = "flash";
    string antigravityProjectId = "";
    bool calendarAutoExport = true;
}

struct TriggerRecord
{
    string itemId;
    string wingetId;
    string version_;
    string triggeredAt;
    string transport; /// "conversation-service" | "agy-cli" | "dry-run"
    string conversationId;
    bool ok;
    string message;
}

struct WingetQueueStore
{
    WingetQueueConfig config;
    GitHubQuotaSnapshot lastProbe;
    WingetQueueItem[] items;
    TriggerRecord lastTrigger;
    string updatedAt;
}

string pkgPublishStateDir() @trusted
{
    version (Windows)
    {
        auto la = environment.get("LOCALAPPDATA", "");
        if (!la.length)
            la = buildPath(environment.get("USERPROFILE", "."), "AppData", "Local");
        return buildPath(la, "DevCentr", "PkgPublish");
    }
    else
    {
        auto home = environment.get("HOME", ".");
        return buildPath(home, ".local", "state", "devcentr", "pkgpublish");
    }
}

string defaultQueuePath() @trusted
{
    return buildPath(pkgPublishStateDir(), "winget-queue.json");
}

string defaultLiveStatusPath() @trusted
{
    return buildPath(pkgPublishStateDir(), "winget-live-status.json");
}

string defaultCalendarPath() @trusted
{
    return buildPath(pkgPublishStateDir(), "winget-schedule.ics");
}

string defaultLogsDir() @trusted
{
    return buildPath(pkgPublishStateDir(), "logs");
}

private string jStr(const ref JSONValue obj, string key, string fallback = "") @trusted
{
    if (obj.type != JSONType.object)
        return fallback;
    if (auto p = key in obj)
        if (p.type == JSONType.string)
            return p.str;
    return fallback;
}

private long jInt(const ref JSONValue obj, string key, long fallback = 0) @trusted
{
    if (obj.type != JSONType.object)
        return fallback;
    if (auto p = key in obj)
    {
        if (p.type == JSONType.integer)
            return p.integer;
        if (p.type == JSONType.uinteger)
            return cast(long) p.uinteger;
    }
    return fallback;
}

private bool jBool(const ref JSONValue obj, string key, bool fallback = false) @trusted
{
    if (obj.type != JSONType.object)
        return fallback;
    if (auto p = key in obj)
    {
        if (p.type == JSONType.true_)
            return true;
        if (p.type == JSONType.false_)
            return false;
    }
    return fallback;
}

string normalizeItemId(string wingetId) @safe
{
    string res;
    foreach (c; wingetId.toLower)
    {
        if ((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-')
            res ~= c;
        else if (c == '.' || c == '_' || c == '/' || c == ' ')
            res ~= '-';
    }
    return res.length ? res : "pkg";
}

string todayIsoDate() @trusted
{
    const d = cast(Date) Clock.currTime();
    return format("%04d-%02d-%02d", d.year, cast(int) d.month, d.day);
}

/// Compare simple dot-separated SemVer strings (returns >0 if a > b).
int compareVersions(string a, string b) @safe
{
    string sa = a.strip;
    string sb = b.strip;
    if (sa.startsWith("v") || sa.startsWith("V"))
        sa = sa[1 .. $];
    if (sb.startsWith("v") || sb.startsWith("V"))
        sb = sb[1 .. $];
    if (sa == sb)
        return 0;

    static uint[] parseNums(string v) @safe
    {
        uint[] outNums;
        uint cur = 0;
        bool inNum = false;
        foreach (c; v)
        {
            if (c >= '0' && c <= '9')
            {
                cur = cur * 10 + (c - '0');
                inNum = true;
            }
            else if (c == '.')
            {
                outNums ~= cur;
                cur = 0;
                inNum = false;
            }
            else
            {
                break; // stop at prerelease / hash suffix
            }
        }
        if (inNum)
            outNums ~= cur;
        return outNums;
    }

    auto pa = parseNums(sa);
    auto pb = parseNums(sb);
    const maxLen = pa.length > pb.length ? pa.length : pb.length;
    foreach (i; 0 .. maxLen)
    {
        const va = i < pa.length ? pa[i] : 0;
        const vb = i < pb.length ? pb[i] : 0;
        if (va != vb)
            return va > vb ? 1 : -1;
    }
    return 0;
}

JSONValue itemToJson(const ref WingetQueueItem it) @trusted
{
    JSONValue o = JSONValue.emptyObject;
    o["id"] = it.id;
    o["wingetId"] = it.wingetId;
    o["org"] = it.org;
    o["repo"] = it.repo;
    o["version"] = it.version_;
    o["forkBranch"] = it.forkBranch;
    o["status"] = it.status;
    o["priority"] = it.priority;
    o["source"] = it.source;
    o["reason"] = it.reason;
    o["addedAt"] = it.addedAt;
    o["scheduledFor"] = it.scheduledFor;
    o["lastTriggeredAt"] = it.lastTriggeredAt;
    o["lastConversationId"] = it.lastConversationId;
    o["prUrl"] = it.prUrl;
    o["notes"] = it.notes;
    return o;
}

WingetQueueItem itemFromJson(const ref JSONValue o) @trusted
{
    WingetQueueItem it;
    it.id = jStr(o, "id");
    it.wingetId = jStr(o, "wingetId");
    it.org = jStr(o, "org");
    it.repo = jStr(o, "repo");
    it.version_ = jStr(o, "version");
    it.forkBranch = jStr(o, "forkBranch");
    it.status = jStr(o, "status", "queued");
    it.priority = cast(int) jInt(o, "priority", 50);
    it.source = jStr(o, "source", "manual");
    it.reason = jStr(o, "reason");
    it.addedAt = jStr(o, "addedAt");
    it.scheduledFor = jStr(o, "scheduledFor");
    it.lastTriggeredAt = jStr(o, "lastTriggeredAt");
    it.lastConversationId = jStr(o, "lastConversationId");
    it.prUrl = jStr(o, "prUrl");
    it.notes = jStr(o, "notes");
    if (!it.id.length && it.wingetId.length)
        it.id = normalizeItemId(it.wingetId);
    return it;
}

JSONValue triggerToJson(const ref TriggerRecord tr) @trusted
{
    JSONValue o = JSONValue.emptyObject;
    o["itemId"] = tr.itemId;
    o["wingetId"] = tr.wingetId;
    o["version"] = tr.version_;
    o["triggeredAt"] = tr.triggeredAt;
    o["transport"] = tr.transport;
    o["conversationId"] = tr.conversationId;
    o["ok"] = tr.ok;
    o["message"] = tr.message;
    return o;
}

TriggerRecord triggerFromJson(const ref JSONValue o) @trusted
{
    TriggerRecord tr;
    if (o.type != JSONType.object)
        return tr;
    tr.itemId = jStr(o, "itemId");
    tr.wingetId = jStr(o, "wingetId");
    tr.version_ = jStr(o, "version");
    tr.triggeredAt = jStr(o, "triggeredAt");
    tr.transport = jStr(o, "transport");
    tr.conversationId = jStr(o, "conversationId");
    tr.ok = jBool(o, "ok", false);
    tr.message = jStr(o, "message");
    return tr;
}

JSONValue queueStoreToJson(const ref WingetQueueStore store) @trusted
{
    JSONValue cfg = JSONValue.emptyObject;
    cfg["author"] = store.config.author;
    cfg["targetRepo"] = store.config.targetRepo;
    cfg["maxConcurrent"] = store.config.maxConcurrent;
    cfg["pollIntervalSeconds"] = store.config.pollIntervalSeconds;
    cfg["triggerCooldownMinutes"] = store.config.triggerCooldownMinutes;
    cfg["estimatedDaysPerSlot"] = store.config.estimatedDaysPerSlot;
    cfg["autoTriggerEnabled"] = store.config.autoTriggerEnabled;
    cfg["antigravityModel"] = store.config.antigravityModel;
    cfg["antigravityProjectId"] = store.config.antigravityProjectId;
    cfg["calendarAutoExport"] = store.config.calendarAutoExport;

    JSONValue itemsArr = JSONValue(cast(JSONValue[])[]);
    foreach (ref it; store.items)
        itemsArr.array ~= itemToJson(it);

    JSONValue root = JSONValue.emptyObject;
    root["schema"] = "devcentr.pkgpublish-winget-queue/v1";
    root["updatedAt"] = store.updatedAt.length ? store.updatedAt : Clock.currTime().toISOExtString();
    root["config"] = cfg;
    root["lastProbe"] = quotaToJson(store.lastProbe);
    root["lastTrigger"] = triggerToJson(store.lastTrigger);
    root["items"] = itemsArr;
    return root;
}

WingetQueueStore loadQueueStore(string path = "") @trusted
{
    WingetQueueStore store;
    if (!path.length)
        path = defaultQueuePath();
    if (!exists(path))
        return store;
    try
    {
        auto root = parseJSON(readText(path));
        if (root.type != JSONType.object)
            return store;
        store.updatedAt = jStr(root, "updatedAt");
        if (auto cp = "config" in root)
        {
            if (cp.type == JSONType.object)
            {
                store.config.author = jStr(*cp, "author", store.config.author);
                store.config.targetRepo = jStr(*cp, "targetRepo", store.config.targetRepo);
                store.config.maxConcurrent = cast(uint) jInt(*cp, "maxConcurrent", store.config.maxConcurrent);
                store.config.pollIntervalSeconds = cast(uint) jInt(*cp, "pollIntervalSeconds", store.config.pollIntervalSeconds);
                store.config.triggerCooldownMinutes = cast(uint) jInt(*cp, "triggerCooldownMinutes", store.config.triggerCooldownMinutes);
                store.config.estimatedDaysPerSlot = cast(uint) jInt(*cp, "estimatedDaysPerSlot", store.config.estimatedDaysPerSlot);
                store.config.autoTriggerEnabled = jBool(*cp, "autoTriggerEnabled", store.config.autoTriggerEnabled);
                store.config.antigravityModel = jStr(*cp, "antigravityModel", store.config.antigravityModel);
                store.config.antigravityProjectId = jStr(*cp, "antigravityProjectId", "");
                store.config.calendarAutoExport = jBool(*cp, "calendarAutoExport", true);
            }
        }
        if (auto lp = "lastProbe" in root)
            store.lastProbe = quotaFromJson(*lp);
        if (auto lt = "lastTrigger" in root)
            store.lastTrigger = triggerFromJson(*lt);
        if (auto arr = "items" in root)
        {
            if (arr.type == JSONType.array)
            {
                foreach (item; arr.array)
                    if (item.type == JSONType.object)
                        store.items ~= itemFromJson(item);
            }
        }
    }
    catch (Exception)
    {
    }
    return store;
}

void writeFileAtomic(string path, string content) @trusted
{
    auto dir = dirName(path);
    if (!exists(dir))
        mkdirRecurse(dir);
    auto tmp = path ~ ".tmp";
    write(tmp, content);
    rename(tmp, path);
}

void saveQueueStore(ref WingetQueueStore store, string path = "") @trusted
{
    if (!path.length)
        path = defaultQueuePath();
    store.updatedAt = Clock.currTime().toISOExtString();
    writeFileAtomic(path, queueStoreToJson(store).toPrettyString() ~ "\n");
}

/// Insert or update an item deduplicated by case-insensitive `wingetId` or `id`.
/// Preserves existing `submitted`/`triggered` status unless a strictly newer version is supplied.
/// Returns true if a new item was added, false if an existing item was updated/skipped.
bool upsertQueueItem(ref WingetQueueStore store, WingetQueueItem item) @trusted
{
    if (!item.id.length)
        item.id = normalizeItemId(item.wingetId);
    if (!item.addedAt.length)
        item.addedAt = Clock.currTime().toISOExtString();
    if (item.version_.startsWith("v") || item.version_.startsWith("V"))
        item.version_ = item.version_[1 .. $];

    foreach (ref existing; store.items)
    {
        if (existing.id.toLower == item.id.toLower ||
            (existing.wingetId.length && item.wingetId.length && existing.wingetId.toLower == item.wingetId.toLower))
        {
            const cmpVer = compareVersions(item.version_, existing.version_);
            if (cmpVer > 0)
            {
                existing.version_ = item.version_;
                if (item.forkBranch.length)
                    existing.forkBranch = item.forkBranch;
                // Newer version resets skipped/submitted only if not currently triggered
                if (existing.status == "skipped")
                    existing.status = "queued";
            }
            if (!existing.forkBranch.length && item.forkBranch.length)
                existing.forkBranch = item.forkBranch;
            if (!existing.org.length && item.org.length)
                existing.org = item.org;
            if (!existing.repo.length && item.repo.length)
                existing.repo = item.repo;
            if (!existing.reason.length && item.reason.length)
                existing.reason = item.reason;
            if (item.priority < existing.priority)
                existing.priority = item.priority;
            return false;
        }
    }
    store.items ~= item;
    return true;
}

bool markQueueItem(ref WingetQueueStore store, string idOrWingetId, string status, string prUrl = "", string note = "") @trusted
{
    const needle = idOrWingetId.toLower;
    foreach (ref it; store.items)
    {
        if (it.id.toLower == needle || it.wingetId.toLower == needle || it.repo.toLower == needle)
        {
            it.status = status;
            if (prUrl.length)
                it.prUrl = prUrl;
            if (note.length)
                it.notes = note;
            if (status == "triggered")
                it.lastTriggeredAt = Clock.currTime().toISOExtString();
            return true;
        }
    }
    return false;
}

bool removeQueueItem(ref WingetQueueStore store, string idOrWingetId) @safe
{
    const needle = idOrWingetId.toLower;
    WingetQueueItem[] kept;
    bool removed = false;
    foreach (ref it; store.items)
    {
        if (!removed && (it.id.toLower == needle || it.wingetId.toLower == needle))
        {
            removed = true;
            continue;
        }
        kept ~= it;
    }
    store.items = kept;
    return removed;
}

/// Assign projected `scheduledFor` dates (YYYY-MM-DD) for all `queued`/`blocked` items,
/// sorted by `(priority asc, addedAt asc)` spaced by `estimatedDaysPerSlot`.
void recomputeScheduleDates(ref WingetQueueStore store, string baseIsoDate = "") @trusted
{
    Date baseDate;
    if (baseIsoDate.length >= 10)
    {
        try
            baseDate = Date.fromISOExtString(baseIsoDate[0 .. 10]);
        catch (Exception)
            baseDate = cast(Date) Clock.currTime();
    }
    else
    {
        baseDate = cast(Date) Clock.currTime();
    }

    size_t[] indices;
    foreach (i, ref it; store.items)
    {
        if (it.status == "queued" || it.status == "blocked")
            indices ~= i;
    }
    indices.sort!((a, b) {
        if (store.items[a].priority != store.items[b].priority)
            return store.items[a].priority < store.items[b].priority;
        if (store.items[a].addedAt != store.items[b].addedAt)
            return store.items[a].addedAt < store.items[b].addedAt;
        return store.items[a].wingetId < store.items[b].wingetId;
    });

    const stepDays = store.config.estimatedDaysPerSlot > 0 ? store.config.estimatedDaysPerSlot : 3;
    const offsetStart = store.lastProbe.availableSlots > 0 ? 0 : 1;
    foreach (rank, idx; indices)
    {
        auto dt = baseDate + days(cast(long)((rank + offsetStart) * stepDays));
        store.items[idx].scheduledFor = format("%04d-%02d-%02d", dt.year, cast(int) dt.month, dt.day);
    }
}

private bool isCooldownElapsed(string lastIso, uint cooldownMinutes, string nowIso) @trusted
{
    if (!lastIso.length || cooldownMinutes == 0)
        return true;
    try
    {
        auto lastT = SysTime.fromISOExtString(lastIso);
        auto nowT = nowIso.length ? SysTime.fromISOExtString(nowIso) : Clock.currTime();
        const diffSec = (nowT - lastT).total!"seconds";
        return diffSec >= cast(long) cooldownMinutes * 60;
    }
    catch (Exception)
    {
        return true;
    }
}

/// Return the highest-priority `"queued"` item eligible to trigger right now, or `null`.
/// Only returns non-null when the last probe succeeded AND `availableSlots > 0`.
WingetQueueItem* pickNextTriggerCandidate(ref WingetQueueStore store, string nowIso = "") @trusted
{
    if (store.lastProbe.error.length > 0 || store.lastProbe.availableSlots == 0)
        return null;
    if (!nowIso.length)
        nowIso = Clock.currTime().toISOExtString();
    if (!isCooldownElapsed(store.lastTrigger.triggeredAt, store.config.triggerCooldownMinutes, nowIso))
        return null;

    WingetQueueItem* best = null;
    foreach (ref it; store.items)
    {
        if (it.status != "queued")
            continue;
        if (!isCooldownElapsed(it.lastTriggeredAt, store.config.triggerCooldownMinutes, nowIso))
            continue;
        if (best is null || it.priority < best.priority ||
            (it.priority == best.priority && it.addedAt < best.addedAt))
        {
            best = &it;
        }
    }
    return best;
}

/// Build the live status JSON consumed by both PkgPublish GUI and DevHome main UI.
JSONValue buildLiveStatusJson(
    const ref WingetQueueStore store,
    bool daemonRunning,
    uint daemonPid,
    bool daemonPaused
) @trusted
{
    uint queuedCount = 0;
    uint blockedCount = 0;
    uint triggeredCount = 0;
    uint submittedCount = 0;
    const(WingetQueueItem)* nextItem = null;

    foreach (ref it; store.items)
    {
        if (it.status == "queued")
        {
            queuedCount++;
            if (nextItem is null || it.priority < nextItem.priority)
                nextItem = &it;
        }
        else if (it.status == "blocked")
            blockedCount++;
        else if (it.status == "triggered")
            triggeredCount++;
        else if (it.status == "submitted")
            submittedCount++;
    }

    JSONValue notifications = JSONValue(cast(JSONValue[])[]);
    if (store.lastProbe.error.length == 0 && store.lastProbe.availableSlots > 0 && queuedCount > 0 && nextItem !is null)
    {
        JSONValue n = JSONValue.emptyObject;
        n["kind"] = "slot-open";
        n["severity"] = "action";
        n["title"] = format("%u WinGet PR slot(s) open", store.lastProbe.availableSlots);
        n["message"] = format("Next queued: %s v%s (%u/%u open)", nextItem.wingetId, nextItem.version_,
            store.lastProbe.openCount, store.lastProbe.maxConcurrent);
        notifications.array ~= n;
    }
    else if (queuedCount > 0 || blockedCount > 0)
    {
        JSONValue n = JSONValue.emptyObject;
        n["kind"] = "queue-waiting";
        n["severity"] = "info";
        n["title"] = format("%u WinGet package(s) queued", queuedCount + blockedCount);
        n["message"] = format("%u/%u PRs open on %s", store.lastProbe.openCount,
            store.lastProbe.maxConcurrent, store.lastProbe.targetRepo);
        notifications.array ~= n;
    }
    if (store.lastTrigger.triggeredAt.length && store.lastTrigger.wingetId.length)
    {
        JSONValue n = JSONValue.emptyObject;
        n["kind"] = store.lastTrigger.ok ? "triggered" : "trigger-failed";
        n["severity"] = store.lastTrigger.ok ? "info" : "warning";
        n["title"] = format("Last trigger: %s", store.lastTrigger.wingetId);
        n["message"] = store.lastTrigger.message;
        notifications.array ~= n;
    }

    JSONValue root = JSONValue.emptyObject;
    root["schema"] = "devcentr.pkgpublish-winget-live/v1";
    root["updatedAt"] = Clock.currTime().toISOExtString();
    root["targetRepo"] = store.lastProbe.targetRepo;
    root["author"] = store.lastProbe.author;
    root["openPrCount"] = store.lastProbe.openCount;
    root["maxConcurrent"] = store.lastProbe.maxConcurrent;
    root["availableSlots"] = store.lastProbe.availableSlots;
    root["probeError"] = store.lastProbe.error;
    root["probedAt"] = store.lastProbe.probedAt;
    root["queuedCount"] = queuedCount;
    root["blockedCount"] = blockedCount;
    root["triggeredCount"] = triggeredCount;
    root["submittedCount"] = submittedCount;
    root["totalCount"] = store.items.length;
    root["daemonRunning"] = daemonRunning;
    root["daemonPid"] = daemonPid;
    root["daemonPaused"] = daemonPaused;
    root["autoTriggerEnabled"] = store.config.autoTriggerEnabled;
    root["calendarPath"] = defaultCalendarPath();
    if (nextItem !is null)
    {
        JSONValue nx = JSONValue.emptyObject;
        nx["id"] = nextItem.id;
        nx["wingetId"] = nextItem.wingetId;
        nx["version"] = nextItem.version_;
        nx["scheduledFor"] = nextItem.scheduledFor;
        root["nextCandidate"] = nx;
    }
    else
    {
        root["nextCandidate"] = JSONValue(null);
    }
    root["lastTrigger"] = triggerToJson(store.lastTrigger);
    root["notifications"] = notifications;
    return root;
}

void writeLiveStatusSnapshot(
    const ref WingetQueueStore store,
    bool daemonRunning,
    uint daemonPid,
    bool daemonPaused,
    string path = ""
) @trusted
{
    if (!path.length)
        path = defaultLiveStatusPath();
    auto j = buildLiveStatusJson(store, daemonRunning, daemonPid, daemonPaused);
    writeFileAtomic(path, j.toPrettyString() ~ "\n");
}

/// Infer publisher org & repo name from a WinGet identifier like `DevCentr.RepoDrive`.
void inferOrgRepoFromWingetId(string wingetId, out string org, out string repo) @safe
{
    org = "dev-centr";
    repo = "";
    const dot = wingetId.indexOf('.');
    if (dot <= 0 || dot + 1 >= wingetId.length)
        return;
    const pub = wingetId[0 .. dot];
    const pkg = wingetId[dot + 1 .. $];
    switch (pub.toLower)
    {
    case "devcentr": org = "dev-centr"; break;
    case "desktoptooling": org = "Desktop-Tooling"; break;
    case "freecli": org = "FreeCLI"; break;
    case "dlangsupplemental": org = "dlang-supplemental"; break;
    case "antorasupplemental": org = "antora-supplemental"; break;
    case "amdphreak": org = "AMDphreak"; break;
    default: org = pub; break;
    }
    // Convert PascalCase package name to kebab-case guess
    string kebab;
    foreach (i, c; pkg)
    {
        if (c >= 'A' && c <= 'Z')
        {
            if (i > 0 && pkg[i - 1] >= 'a' && pkg[i - 1] <= 'z')
                kebab ~= '-';
            kebab ~= cast(char)(c + 32);
        }
        else
            kebab ~= c;
    }
    // Known special repo mappings
    switch (wingetId.toLower)
    {
    case "devcentr.ibex": repo = "ibex-install-builder"; break;
    case "devcentr.repodrive": repo = "repo-drive"; break;
    case "desktoptooling.refreshthumbcache": repo = "explorer-refresh-thumbcache"; break;
    case "devcentr.pathmangui": repo = "pathman"; break;
    default: repo = kebab; break;
    }
}

/// Parse a fork branch name like `DevCentr.RepoDrive-0.2.0`, `devcentr-repodrive-0.3.0`,
/// or `DevCentr.Ibex-0.4.0-DA12F301...` into `(wingetId, version)`. Returns false if skipped.
bool parseForkBranchName(string branch, out string wingetId, out string ver) @trusted
{
    wingetId = "";
    ver = "";
    if (!branch.length || branch == "master" || branch == "main" ||
        branch.startsWith("copilot/") || branch.startsWith("users/"))
        return false;

    auto re = regex(`^([A-Za-z][A-Za-z0-9._-]+)-(\d+\.\d+\.\d+)(?:-[A-Za-z0-9]+)*$`);
    auto m = matchFirst(branch, re);
    if (m.empty)
        return false;
    auto rawName = m[1];
    ver = m[2];
    // Normalize lowercase dash prefixes like `devcentr-repodrive`
    if (rawName.indexOf('.') < 0)
    {
        const low = rawName.toLower;
        if (low.startsWith("devcentr-"))
        {
            auto rest = rawName[9 .. $];
            string pascal;
            bool cap = true;
            foreach (c; rest)
            {
                if (c == '-' || c == '_') { cap = true; continue; }
                pascal ~= cap && c >= 'a' && c <= 'z' ? cast(char)(c - 32) : c;
                cap = false;
            }
            wingetId = "DevCentr." ~ pascal;
        }
        else if (low == "ibex")
        {
            wingetId = "DevCentr.Ibex";
        }
        else
        {
            return false;
        }
    }
    else
    {
        wingetId = rawName;
    }
    return true;
}

struct DiscoveryReport
{
    WingetQueueItem[] candidates;
    string[] skippedAlreadyOpen;
    string[] skippedAlreadyMerged;
    string[] chatMentions;
    uint openPrCount;
    uint forkBranchCount;
    uint repoScanCount;
}

/// Discover blocked/overflowed WinGet packages across GitHub fork branches, CODE_ROOT repos,
/// and optionally Chat Atlas transcripts.
DiscoveryReport discoverBlockedPackages(
    string codeRoot,
    ref WingetQueueStore store,
    bool includeChats = true,
    bool applyToStore = false
) @trusted
{
    DiscoveryReport report;
    const author = store.config.author;
    const targetRepo = store.config.targetRepo;

    auto probe = probeOpenPullRequests(targetRepo, author, store.config.maxConcurrent);
    store.lastProbe = probe;
    report.openPrCount = probe.openCount;

    // Track open/merged PRs by branch & lowercase wingetId substring
    bool[string] openBranches;
    string[] openTitles;
    foreach (ref pr; probe.openPrs)
    {
        if (pr.headRefName.length)
            openBranches[pr.headRefName.toLower] = true;
        openTitles ~= pr.title.toLower;
    }

    auto allAuthorPrs = listAuthorPrs(targetRepo, author, 150);
    bool[string] mergedIds;
    bool[string] closedBranches;
    foreach (ref pr; allAuthorPrs)
    {
        if (pr.state == "MERGED")
        {
            string wid, v;
            if (parseForkBranchName(pr.headRefName, wid, v))
                mergedIds[wid.toLower] = true;
        }
        else if (pr.state == "CLOSED" && pr.headRefName.length)
        {
            closedBranches[pr.headRefName.toLower] = true;
        }
    }

    // Deduplicate candidate map by lowercase wingetId
    WingetQueueItem[string] byId;

    void considerCandidate(WingetQueueItem cand)
    {
        const key = cand.wingetId.toLower;
        // Skip if an open PR already targets this exact package ID (unless blocked update? keep separate note)
        foreach (ot; openTitles)
        {
            if (ot.canFind(key ~ " ") || ot.canFind(key ~ ":"))
            {
                if (!report.skippedAlreadyOpen.canFind(cand.wingetId))
                    report.skippedAlreadyOpen ~= cand.wingetId;
                return;
            }
        }
        if (auto ex = key in byId)
        {
            if (compareVersions(cand.version_, ex.version_) > 0)
            {
                ex.version_ = cand.version_;
                if (cand.forkBranch.length)
                    ex.forkBranch = cand.forkBranch;
            }
            if (!ex.org.length && cand.org.length) ex.org = cand.org;
            if (!ex.repo.length && cand.repo.length) ex.repo = cand.repo;
            if (cand.priority < ex.priority) ex.priority = cand.priority;
            if (ex.forkBranch.length == 0 && cand.forkBranch.length)
                ex.forkBranch = cand.forkBranch;
        }
        else
        {
            byId[key] = cand;
        }
    }

    // 1. Orphan fork branches
    auto branches = listForkBranches(author, "winget-pkgs");
    report.forkBranchCount = cast(uint) branches.length;
    foreach (br; branches)
    {
        if (br.toLower in openBranches)
            continue;
        string wid, ver;
        if (!parseForkBranchName(br, wid, ver))
            continue;
        if (br.toLower in closedBranches)
            continue;
        string org, repo;
        inferOrgRepoFromWingetId(wid, org, repo);
        WingetQueueItem it;
        it.id = normalizeItemId(wid);
        it.wingetId = wid;
        it.org = org;
        it.repo = repo;
        it.version_ = ver;
        it.forkBranch = br;
        it.status = "queued";
        it.priority = (wid.toLower == "devcentr.repodrive") ? 10 : 30;
        it.source = "fork-branch";
        it.reason = "Orphan fork branch pushed to " ~ author ~ "/winget-pkgs without an open PR";
        it.addedAt = Clock.currTime().toISOExtString();
        considerCandidate(it);
    }

    // 2. Local repo scan across CODE_ROOT
    auto ghDir = buildPath(codeRoot, "github.com");
    if (exists(ghDir) && isDir(ghDir))
    {
        auto idRe1 = regex(`identifier:\s*([A-Za-z0-9._-]+)`);
        auto idRe2 = regex(`winget-id\s+"([^"]+)"`);
        foreach (org; ["dev-centr", "Desktop-Tooling", "FreeCLI", "dlang-supplemental", "antora-supplemental", "AMDphreak"])
        {
            auto orgPath = buildPath(ghDir, org);
            if (!exists(orgPath) || !isDir(orgPath))
                continue;
            try
            {
                foreach (de; dirEntries(orgPath, SpanMode.shallow))
                {
                    if (!de.isDir)
                        continue;
                    auto rname = baseName(de.name);
                    if (!rname.length || rname[0] == '.')
                        continue;
                    const relYml = buildPath(de.name, ".github", "workflows", "release.yml");
                    const instKdl = buildPath(de.name, "installer.kdl");
                    string wid;
                    if (exists(relYml))
                    {
                        auto m = matchFirst(readText(relYml), idRe1);
                        if (!m.empty) wid = m[1].strip;
                    }
                    if (!wid.length && exists(instKdl))
                    {
                        auto m = matchFirst(readText(instKdl), idRe2);
                        if (!m.empty) wid = m[1].strip;
                    }
                    if (!wid.length)
                        continue;
                    report.repoScanCount++;
                    // Skip if already open or already in upstream winget-pkgs (only queue missing initial submissions)
                    const lowWid = wid.toLower;
                    bool isOpen = false;
                    foreach (ot; openTitles)
                    {
                        if (ot.canFind(lowWid ~ " ") || ot.canFind(lowWid ~ ":"))
                        {
                            isOpen = true;
                            break;
                        }
                    }
                    if (isOpen)
                    {
                        if (!report.skippedAlreadyOpen.canFind(wid))
                            report.skippedAlreadyOpen ~= wid;
                        continue;
                    }
                    if ((lowWid in mergedIds) !is null || wingetPackageExistsUpstream(wid))
                    {
                        if (!report.skippedAlreadyMerged.canFind(wid))
                            report.skippedAlreadyMerged ~= wid;
                        continue;
                    }
                    string ver = "0.1.0";
                    const vf = buildPath(de.name, "VERSION");
                    if (exists(vf))
                    {
                        auto vt = readText(vf).strip;
                        if (vt.length) ver = vt;
                    }
                    const latestTag = fetchLatestReleaseTag(org ~ "/" ~ rname);
                    if (latestTag.length)
                        ver = latestTag.startsWith("v") ? latestTag[1 .. $] : latestTag;
                    else if (!exists(vf))
                        continue; // skip unreleased repos with no VERSION and no GitHub release

                    WingetQueueItem it;
                    it.id = normalizeItemId(wid);
                    it.wingetId = wid;
                    it.org = org;
                    it.repo = rname;
                    it.version_ = ver;
                    it.status = "queued";
                    it.priority = latestTag.length ? 40 : 70;
                    it.source = "repo-scan";
                    it.reason = latestTag.length
                        ? "Public release " ~ latestTag ~ " missing from microsoft/winget-pkgs"
                        : "Configured WinGet ID not yet submitted to microsoft/winget-pkgs";
                    it.addedAt = Clock.currTime().toISOExtString();
                    considerCandidate(it);
                }
            }
            catch (Exception)
            {
            }
        }
    }

    // 3. Cross-harness Chat Atlas mention check
    if (includeChats)
    {
        auto idMentionRe = regex(`\b((?:DevCentr|DesktopTooling|FreeCLI|DlangSupplemental|AntoraSupplemental|AMDphreak)\.[A-Z][A-Za-z0-9]+)\b`);
        try
        {
            auto res = execute(
                ["chat-atlas", "search", "CreatePullRequest winget-pkgs", "--limit", "30", "--json"],
                null,
                Config.suppressConsole
            );
            if (res.status == 0 && res.output.strip.length)
            {
                auto arr = parseJSON(res.output.strip);
                if (arr.type == JSONType.array)
                {
                    foreach (hit; arr.array)
                    {
                        const snippet = jStr(hit, "snippet");
                        auto m = matchFirst(snippet, idMentionRe);
                        if (!m.empty)
                        {
                            const wid = m[1];
                            if (!report.chatMentions.canFind(wid))
                                report.chatMentions ~= wid;
                            const lowWid = wid.toLower;
                            if ((lowWid in mergedIds) !is null)
                                continue;
                            string org, repo;
                            inferOrgRepoFromWingetId(wid, org, repo);
                            WingetQueueItem it;
                            it.id = normalizeItemId(wid);
                            it.wingetId = wid;
                            it.org = org;
                            it.repo = repo;
                            it.version_ = "0.1.0";
                            it.status = "queued";
                            it.priority = 35;
                            it.source = "chat-scan";
                            it.reason = "Blocked WinGet submission referenced in harness transcript (" ~ jStr(hit, "harness") ~ ")";
                            it.addedAt = Clock.currTime().toISOExtString();
                            considerCandidate(it);
                        }
                    }
                }
            }
        }
        catch (Exception)
        {
        }
    }

    foreach (k, v; byId)
        report.candidates ~= v;
    report.candidates.sort!((a, b) => a.priority != b.priority ? a.priority < b.priority : a.wingetId < b.wingetId);

    if (applyToStore)
    {
        foreach (ref c; report.candidates)
            upsertQueueItem(store, c);
        recomputeScheduleDates(store);
    }
    return report;
}

unittest
{
    assert(compareVersions("0.3.0", "0.2.0") > 0);
    assert(compareVersions("v0.6.2", "0.6.1") > 0);
    assert(compareVersions("0.2.0", "0.2.0") == 0);
    assert(compareVersions("0.1.9", "0.2.0") < 0);

    string wid, ver;
    assert(parseForkBranchName("DevCentr.RepoDrive-0.2.0", wid, ver));
    assert(wid == "DevCentr.RepoDrive" && ver == "0.2.0");
    assert(parseForkBranchName("devcentr-repodrive-0.3.0", wid, ver));
    assert(wid == "DevCentr.Repodrive" && ver == "0.3.0");
    assert(parseForkBranchName("DevCentr.Ibex-0.4.0-DA12F301FEEE429599F6CAF310A4772D", wid, ver));
    assert(wid == "DevCentr.Ibex" && ver == "0.4.0");
    assert(!parseForkBranchName("master", wid, ver));
    assert(!parseForkBranchName("copilot/foo", wid, ver));

    WingetQueueStore st;
    st.config.maxConcurrent = 15;
    st.config.estimatedDaysPerSlot = 3;
    WingetQueueItem a;
    a.wingetId = "DevCentr.RepoDrive";
    a.org = "dev-centr";
    a.repo = "repo-drive";
    a.version_ = "0.2.0";
    a.priority = 10;
    assert(upsertQueueItem(st, a));
    // Duplicate with newer version updates version
    a.version_ = "0.3.0";
    assert(!upsertQueueItem(st, a));
    assert(st.items.length == 1);
    assert(st.items[0].version_ == "0.3.0");

    // Candidate gated on availableSlots > 0
    st.lastProbe = computeQuota("microsoft/winget-pkgs", "AMDphreak", 15, new GitHubPrInfo[15], "2026-12-28T12:00:00Z");
    assert(pickNextTriggerCandidate(st, "2026-12-28T12:00:00Z") is null);

    recomputeScheduleDates(st, "2026-12-28");
    assert(st.items[0].scheduledFor == "2026-12-31");

    // Open a slot
    st.lastProbe = computeQuota("microsoft/winget-pkgs", "AMDphreak", 15, new GitHubPrInfo[14], "2026-12-28T12:00:00Z");
    auto next = pickNextTriggerCandidate(st, "2026-12-28T12:00:00Z");
    assert(next !is null && next.wingetId == "DevCentr.RepoDrive");

    // Live status JSON includes slot-open notification
    auto live = buildLiveStatusJson(st, true, 4242, false);
    assert(live["availableSlots"].uinteger == 1);
    assert(live["queuedCount"].uinteger == 1);
    assert(live["notifications"].array.length >= 1);
    assert(live["notifications"].array[0]["kind"].str == "slot-open");
}
