/**
 * Reusable DevCentr GitHub interface (starting point for ecosystem-wide GitHub integration).
 *
 * Uses the authenticated `gh` CLI silently (`Config.suppressConsole`) so zero extra
 * tokens or console windows are needed on developer workstations.
 */
module github_interface;

import std.algorithm : canFind, sort;
import std.conv : to;
import std.datetime : Clock;
import std.format : format;
import std.json;
import std.process : Config, execute;
import std.string : split, splitLines, strip, toLower;

struct GitHubPrInfo
{
    ulong number;
    string title;
    string state = "OPEN";
    string headRefName;
    string createdAt;
    string updatedAt;
    string url;
    string[] labels;
    bool validationPassed;
    bool isNewPackage;
}

struct GitHubQuotaSnapshot
{
    string targetRepo = "microsoft/winget-pkgs";
    string author = "AMDphreak";
    uint openCount;
    uint maxConcurrent = 15;
    uint availableSlots;
    string probedAt;
    string error;
    GitHubPrInfo[] openPrs;
}

private string jsonStr(const ref JSONValue obj, string key, string fallback = "") @trusted
{
    if (obj.type != JSONType.object)
        return fallback;
    if (auto p = key in obj)
    {
        if (p.type == JSONType.string)
            return p.str;
    }
    return fallback;
}

private ulong jsonUlong(const ref JSONValue obj, string key, ulong fallback = 0) @trusted
{
    if (obj.type != JSONType.object)
        return fallback;
    if (auto p = key in obj)
    {
        if (p.type == JSONType.integer && p.integer >= 0)
            return cast(ulong) p.integer;
        if (p.type == JSONType.uinteger)
            return p.uinteger;
    }
    return fallback;
}

/// Parse `gh pr list --json number,title,state,headRefName,createdAt,updatedAt,url,labels` output.
GitHubPrInfo[] parseOpenPrsJson(string jsonText) @trusted
{
    GitHubPrInfo[] prs;
    const trimmed = jsonText.strip;
    if (!trimmed.length)
        return prs;
    auto root = parseJSON(trimmed);
    if (root.type != JSONType.array)
        return prs;
    foreach (item; root.array)
    {
        if (item.type != JSONType.object)
            continue;
        GitHubPrInfo pr;
        pr.number = jsonUlong(item, "number");
        pr.title = jsonStr(item, "title");
        pr.state = jsonStr(item, "state", "OPEN");
        pr.headRefName = jsonStr(item, "headRefName");
        pr.createdAt = jsonStr(item, "createdAt");
        pr.updatedAt = jsonStr(item, "updatedAt");
        pr.url = jsonStr(item, "url");
        if (auto lbls = "labels" in item)
        {
            if (lbls.type == JSONType.array)
            {
                foreach (l; lbls.array)
                {
                    string lname;
                    if (l.type == JSONType.string)
                        lname = l.str;
                    else if (l.type == JSONType.object)
                        lname = jsonStr(l, "name");
                    if (!lname.length)
                        continue;
                    pr.labels ~= lname;
                    if (lname == "Azure-Pipeline-Passed" || lname == "Validation-Completed")
                        pr.validationPassed = true;
                    if (lname == "New-Package")
                        pr.isNewPackage = true;
                }
            }
        }
        prs ~= pr;
    }
    return prs;
}

/// Compute PR quota snapshot from a parsed PR list.
GitHubQuotaSnapshot computeQuota(
    string targetRepo,
    string author,
    uint maxConcurrent,
    GitHubPrInfo[] prs,
    string probedAt,
    string error = ""
) @safe
{
    GitHubQuotaSnapshot snap;
    snap.targetRepo = targetRepo.length ? targetRepo : "microsoft/winget-pkgs";
    snap.author = author.length ? author : "AMDphreak";
    snap.maxConcurrent = maxConcurrent > 0 ? maxConcurrent : 15;
    snap.probedAt = probedAt;
    snap.error = error;
    snap.openPrs = prs;
    snap.openCount = cast(uint) prs.length;
    snap.availableSlots = (error.length == 0 && snap.openCount < snap.maxConcurrent)
        ? (snap.maxConcurrent - snap.openCount)
        : 0;
    return snap;
}

/// Probe open pull requests for `author` against `targetRepo` via `gh pr list`.
GitHubQuotaSnapshot probeOpenPullRequests(
    string targetRepo = "microsoft/winget-pkgs",
    string author = "AMDphreak",
    uint maxConcurrent = 15
) @trusted
{
    const nowIso = Clock.currTime().toISOExtString();
    try
    {
        auto res = execute(
            [
                "gh", "pr", "list",
                "--repo", targetRepo,
                "--author", author,
                "--state", "open",
                "--limit", "50",
                "--json", "number,title,state,headRefName,createdAt,updatedAt,url,labels"
            ],
            null,
            Config.suppressConsole
        );
        if (res.status != 0)
        {
            const msg = res.output.strip.length ? res.output.strip : format("gh pr list exited %d", res.status);
            return computeQuota(targetRepo, author, maxConcurrent, null, nowIso, msg);
        }
        auto prs = parseOpenPrsJson(res.output);
        return computeQuota(targetRepo, author, maxConcurrent, prs, nowIso, "");
    }
    catch (Exception e)
    {
        return computeQuota(targetRepo, author, maxConcurrent, null, nowIso, e.msg);
    }
}

/// List branch names on a GitHub fork repository (e.g. `AMDphreak/winget-pkgs`).
string[] listForkBranches(string forkOwner, string repoName = "winget-pkgs") @trusted
{
    string[] outBranches;
    try
    {
        auto res = execute(
            ["gh", "api", "repos/" ~ forkOwner ~ "/" ~ repoName ~ "/branches", "--paginate", "--jq", ".[].name"],
            null,
            Config.suppressConsole
        );
        if (res.status != 0)
            return outBranches;
        foreach (line; res.output.splitLines)
        {
            const s = line.strip;
            if (s.length)
                outBranches ~= s;
        }
    }
    catch (Exception)
    {
    }
    return outBranches;
}

/// Fetch closed/merged/open PR branch names authored by `author` on `targetRepo`.
/// Returns map of headRefName -> state ("OPEN"|"MERGED"|"CLOSED") + optional PR number.
struct KnownPrSummary
{
    ulong number;
    string state;
    string title;
    string url;
    string headRefName;
}

KnownPrSummary[] listAuthorPrs(
    string targetRepo = "microsoft/winget-pkgs",
    string author = "AMDphreak",
    uint limit = 100
) @trusted
{
    KnownPrSummary[] result;
    try
    {
        auto res = execute(
            [
                "gh", "pr", "list",
                "--repo", targetRepo,
                "--author", author,
                "--state", "all",
                "--limit", limit.to!string,
                "--json", "number,state,title,url,headRefName"
            ],
            null,
            Config.suppressConsole
        );
        if (res.status != 0)
            return result;
        auto root = parseJSON(res.output.strip);
        if (root.type != JSONType.array)
            return result;
        foreach (item; root.array)
        {
            if (item.type != JSONType.object)
                continue;
            KnownPrSummary s;
            s.number = jsonUlong(item, "number");
            s.state = jsonStr(item, "state");
            s.title = jsonStr(item, "title");
            s.url = jsonStr(item, "url");
            s.headRefName = jsonStr(item, "headRefName");
            result ~= s;
        }
    }
    catch (Exception)
    {
    }
    return result;
}

/// Fetch latest published release tag (e.g. "v0.3.0") for `owner/repo`, or "" if none.
string fetchLatestReleaseTag(string ownerRepo) @trusted
{
    if (!ownerRepo.length)
        return "";
    try
    {
        auto res = execute(
            ["gh", "api", "repos/" ~ ownerRepo ~ "/releases/latest", "--jq", ".tag_name"],
            null,
            Config.suppressConsole
        );
        if (res.status != 0)
            return "";
        auto tag = res.output.strip;
        if (tag.canFind("Not Found") || tag.canFind("\"message\""))
            return "";
        return tag;
    }
    catch (Exception)
    {
        return "";
    }
}

/// Check if a WinGet package identifier (e.g. `DevCentr.Ibex`) already exists in `microsoft/winget-pkgs`.
bool wingetPackageExistsUpstream(string wingetId) @trusted
{
    auto parts = wingetId.strip.split(".");
    if (parts.length < 2 || !parts[0].length)
        return false;
    const firstLetter = parts[0][0 .. 1].toLower;
    string path = "repos/microsoft/winget-pkgs/contents/manifests/" ~ firstLetter;
    foreach (seg; parts)
        path ~= "/" ~ seg;
    try
    {
        auto res = execute(["gh", "api", path, "--jq", "type"], null, Config.suppressConsole);
        return res.status == 0 && res.output.strip.length > 0 && !res.output.canFind("Not Found");
    }
    catch (Exception)
    {
        return false;
    }
}

JSONValue prToJson(const ref GitHubPrInfo pr) @trusted
{
    JSONValue o = JSONValue.emptyObject;
    o["number"] = pr.number;
    o["title"] = pr.title;
    o["state"] = pr.state;
    o["headRefName"] = pr.headRefName;
    o["createdAt"] = pr.createdAt;
    o["updatedAt"] = pr.updatedAt;
    o["url"] = pr.url;
    o["validationPassed"] = pr.validationPassed;
    o["isNewPackage"] = pr.isNewPackage;
    JSONValue lbls = JSONValue(cast(JSONValue[])[]);
    foreach (l; pr.labels)
        lbls.array ~= JSONValue(l);
    o["labels"] = lbls;
    return o;
}

JSONValue quotaToJson(const ref GitHubQuotaSnapshot snap) @trusted
{
    JSONValue o = JSONValue.emptyObject;
    o["targetRepo"] = snap.targetRepo;
    o["author"] = snap.author;
    o["openCount"] = snap.openCount;
    o["maxConcurrent"] = snap.maxConcurrent;
    o["availableSlots"] = snap.availableSlots;
    o["probedAt"] = snap.probedAt;
    o["error"] = snap.error;
    JSONValue arr = JSONValue(cast(JSONValue[])[]);
    foreach (ref pr; snap.openPrs)
        arr.array ~= prToJson(pr);
    o["openPrs"] = arr;
    return o;
}

GitHubQuotaSnapshot quotaFromJson(JSONValue root) @trusted
{
    GitHubQuotaSnapshot snap;
    if (root.type != JSONType.object)
        return snap;
    snap.targetRepo = jsonStr(root, "targetRepo", "microsoft/winget-pkgs");
    snap.author = jsonStr(root, "author", "AMDphreak");
    snap.openCount = cast(uint) jsonUlong(root, "openCount", 0);
    snap.maxConcurrent = cast(uint) jsonUlong(root, "maxConcurrent", 15);
    snap.availableSlots = cast(uint) jsonUlong(root, "availableSlots", 0);
    snap.probedAt = jsonStr(root, "probedAt");
    snap.error = jsonStr(root, "error");
    if (auto arr = "openPrs" in root)
    {
        if (arr.type == JSONType.array)
        {
            foreach (item; arr.array)
            {
                if (item.type != JSONType.object)
                    continue;
                GitHubPrInfo pr;
                pr.number = jsonUlong(item, "number");
                pr.title = jsonStr(item, "title");
                pr.state = jsonStr(item, "state", "OPEN");
                pr.headRefName = jsonStr(item, "headRefName");
                pr.createdAt = jsonStr(item, "createdAt");
                pr.updatedAt = jsonStr(item, "updatedAt");
                pr.url = jsonStr(item, "url");
                if (auto vp = "validationPassed" in item)
                    if (vp.type == JSONType.true_)
                        pr.validationPassed = true;
                if (auto np = "isNewPackage" in item)
                    if (np.type == JSONType.true_)
                        pr.isNewPackage = true;
                if (auto lbls = "labels" in item)
                    if (lbls.type == JSONType.array)
                        foreach (l; lbls.array)
                            if (l.type == JSONType.string)
                                pr.labels ~= l.str;
                snap.openPrs ~= pr;
            }
        }
    }
    return snap;
}

unittest
{
    const sample = `[
        {
            "number": 515138,
            "title": "New package: DevCentr.VisualAppEditor version 0.1.1",
            "state": "OPEN",
            "headRefName": "DevCentr.VisualAppEditor-0.1.1",
            "createdAt": "2026-12-23T09:34:37Z",
            "updatedAt": "2026-12-25T15:52:59Z",
            "url": "https://github.com/microsoft/winget-pkgs/pull/515138",
            "labels": [{"name":"Azure-Pipeline-Passed"},{"name":"New-Package"}]
        },
        {
            "number": 504274,
            "title": "New package: FreeCLI.Plush version 0.4.0",
            "state": "OPEN",
            "headRefName": "FreeCLI.Plush-0.4.0",
            "createdAt": "2026-12-12T06:54:50Z",
            "updatedAt": "2026-12-12T08:13:53Z",
            "url": "https://github.com/microsoft/winget-pkgs/pull/504274",
            "labels": [{"name":"Validation-Completed"}]
        }
    ]`;
    auto prs = parseOpenPrsJson(sample);
    assert(prs.length == 2);
    assert(prs[0].number == 515138);
    assert(prs[0].validationPassed);
    assert(prs[0].isNewPackage);
    assert(prs[1].validationPassed);
    assert(!prs[1].isNewPackage);

    // Slot open
    auto qOpen = computeQuota("microsoft/winget-pkgs", "AMDphreak", 15, prs, "2026-12-28T12:00:00Z");
    assert(qOpen.openCount == 2);
    assert(qOpen.availableSlots == 13);

    // At limit
    auto qFull = computeQuota("microsoft/winget-pkgs", "AMDphreak", 2, prs, "2026-12-28T12:00:00Z");
    assert(qFull.availableSlots == 0);

    // Over limit
    auto qOver = computeQuota("microsoft/winget-pkgs", "AMDphreak", 1, prs, "2026-12-28T12:00:00Z");
    assert(qOver.availableSlots == 0);

    // Error forces 0 slots
    auto qErr = computeQuota("microsoft/winget-pkgs", "AMDphreak", 15, prs, "2026-12-28T12:00:00Z", "offline");
    assert(qErr.availableSlots == 0);

    // JSON round-trip
    auto j = quotaToJson(qOpen);
    auto rt = quotaFromJson(j);
    assert(rt.targetRepo == "microsoft/winget-pkgs");
    assert(rt.openCount == 2);
    assert(rt.availableSlots == 13);
    assert(rt.openPrs.length == 2);
    assert(rt.openPrs[0].validationPassed);
}
