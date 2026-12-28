/**
 * Trigger a new Antigravity conversation prompt when a WinGet PR slot opens.
 *
 * Transport 1 (preferred): `agent-bus` Antigravity sidecar IPC bridge
 * (`agent-bus submit --app antigravity --version 2.43.1 --operation new-conversation --door ipc --no-fallback`)
 * so the conversation appears directly inside the Antigravity App UI via `agentapi`.
 * Transport 2 (in-session): Antigravity `ConversationService/CreateConversation` HTTP+JSON
 * when `ANTIGRAVITY_LS_ADDRESS` and `ANTIGRAVITY_CSRF_TOKEN` are present in environment.
 * Transport 3 (background daemon fallback): Detached `agy.exe -p <prompt>` CLI fallback.
 */
module agy_trigger;

import std.algorithm : canFind;
import std.datetime : Clock;
import std.file : exists, mkdirRecurse;
import std.format : format;
import std.json;
import std.path : buildPath;
import std.process : Config, environment, execute, spawnProcess;
import std.stdio : File;
import std.string : splitLines, startsWith, strip;
import winget_queue;

string buildWingetSubmissionPrompt(const ref WingetQueueItem item, const ref WingetQueueConfig cfg) @safe
{
    const branchHint = item.forkBranch.length
        ? ("Existing fork branch `" ~ cfg.author ~ "/winget-pkgs:" ~ item.forkBranch ~ "`.")
        : ("No fork branch recorded yet; create a clean branch from upstream `master`.");
    const repoSlug = item.org.length && item.repo.length
        ? (item.org ~ "/" ~ item.repo)
        : item.wingetId;
    return format(
        "Submit queued WinGet package `%s` version `%s` (repo `%s`) to `%s`.\n\n"
        ~ "Steps:\n"
        ~ "1. Confirm open PR count for author `%s` on `%s` is below %u:\n"
        ~ "   `gh pr list --repo %s --author %s --state open --limit 50 --json number,title`\n"
        ~ "2. Check the latest public release of `%s` and update the schema 1.28.0 manifests if a newer release exists. %s\n"
        ~ "3. Validate with `winget validate --manifest <dir>`, push cleanly to `%s/winget-pkgs` (never push `refs/notes/ai`), and open a ready (non-draft) PR on `%s`.\n"
        ~ "4. Record the outcome with:\n"
        ~ "   `pkgpublish queue mark --id %s --status submitted --pr-url <PR_URL>`\n"
        ~ "   `pkgpublish step --app %s --step winget-pr --state done --note <PR_URL>`\n"
        ~ "   If GitHub rejects `CreatePullRequest` again, run `pkgpublish queue mark --id %s --status blocked --note \"<error>\"`.",
        item.wingetId,
        item.version_.length ? item.version_ : "latest",
        repoSlug,
        cfg.targetRepo,
        cfg.author,
        cfg.targetRepo,
        cfg.maxConcurrent,
        cfg.targetRepo,
        cfg.author,
        repoSlug,
        branchHint,
        cfg.author,
        cfg.targetRepo,
        item.id,
        item.id,
        item.id
    );
}

private string findAgentBusExe() @trusted
{
    version (Windows)
    {
        auto up = environment.get("USERPROFILE", "");
        if (up.length)
        {
            const cand = buildPath(up, ".local", "bin", "agent-bus.exe");
            if (exists(cand))
                return cand;
        }
        try
        {
            auto r = execute(["where", "agent-bus"], null, Config.suppressConsole);
            if (r.status == 0)
            {
                foreach (line; r.output.splitLines)
                {
                    const s = line.strip;
                    if (s.length && exists(s))
                        return s;
                }
            }
        }
        catch (Exception)
        {
        }
        const devPath = `Z:\code\github.com\dev-centr\agent-bus\agent-bus.exe`;
        if (exists(devPath))
            return devPath;
    }
    else
    {
        try
        {
            auto r = execute(["which", "agent-bus"], null, Config.suppressConsole);
            if (r.status == 0 && r.output.strip.length)
                return r.output.strip;
        }
        catch (Exception)
        {
        }
    }
    return "";
}

/// Parses `outcome=` and `session=` lines from `agent-bus submit` stdout.
bool parseAgentBusSubmitOutput(string output, out string outcome, out string sessionId) @safe pure
{
    outcome = "";
    sessionId = "";
    foreach (rawLine; output.splitLines)
    {
        const line = rawLine.strip;
        if (line.startsWith("outcome="))
            outcome = line["outcome=".length .. $].strip;
        else if (line.startsWith("session="))
            sessionId = line["session=".length .. $].strip;
    }
    return outcome == "ok";
}

private TriggerRecord tryAgentBusAntigravity(
    const ref WingetQueueItem item,
    const ref WingetQueueConfig cfg,
    string promptText
) @trusted
{
    TriggerRecord tr;
    tr.itemId = item.id;
    tr.wingetId = item.wingetId;
    tr.version_ = item.version_;
    tr.triggeredAt = Clock.currTime().toISOExtString();
    tr.transport = "agent-bus-antigravity";

    const busExe = findAgentBusExe();
    if (!busExe.length)
    {
        tr.ok = false;
        tr.message = "agent-bus executable not found";
        return tr;
    }

    const model = cfg.antigravityModel.length ? cfg.antigravityModel : "flash";
    const title = format("WinGet submit: %s v%s", item.wingetId, item.version_);
    try
    {
        auto res = execute(
            [
                busExe,
                "submit",
                "--app", "antigravity",
                "--version", "2.43.1",
                "--operation", "new-conversation",
                "--door", "ipc",
                "--no-fallback",
                "--title", title,
                "--model", model,
                "--style", "none",
                "--text", promptText
            ],
            null,
            Config.suppressConsole
        );
        string outcome, convId;
        if (res.status == 0 && parseAgentBusSubmitOutput(res.output, outcome, convId))
        {
            tr.ok = true;
            tr.conversationId = convId;
            tr.message = convId.length
                ? ("Created Antigravity conversation via agent-bus: " ~ convId)
                : "Created Antigravity conversation via agent-bus";
            return tr;
        }
        tr.ok = false;
        tr.message = format("agent-bus antigravity bridge failed (%d): %s", res.status, res.output.strip);
    }
    catch (Exception e)
    {
        tr.ok = false;
        tr.message = "agent-bus antigravity error: " ~ e.msg;
    }
    return tr;
}

private string findAgyExe() @trusted
{
    version (Windows)
    {
        auto up = environment.get("USERPROFILE", "");
        if (up.length)
        {
            const cand = buildPath(up, ".local", "bin", "auto", "agy.exe");
            if (exists(cand))
                return cand;
        }
        try
        {
            auto r = execute(["where", "agy"], null, Config.suppressConsole);
            if (r.status == 0)
            {
                foreach (line; r.output.splitLines)
                {
                    const s = line.strip;
                    if (s.length && exists(s))
                        return s;
                }
            }
        }
        catch (Exception)
        {
        }
    }
    else
    {
        try
        {
            auto r = execute(["which", "agy"], null, Config.suppressConsole);
            if (r.status == 0 && r.output.strip.length)
                return r.output.strip;
        }
        catch (Exception)
        {
        }
    }
    return "";
}

private TriggerRecord tryConversationService(
    const ref WingetQueueItem item,
    const ref WingetQueueConfig cfg,
    string promptText
) @trusted
{
    TriggerRecord tr;
    tr.itemId = item.id;
    tr.wingetId = item.wingetId;
    tr.version_ = item.version_;
    tr.triggeredAt = Clock.currTime().toISOExtString();
    tr.transport = "conversation-service";

    const addr = environment.get("ANTIGRAVITY_LS_ADDRESS", "");
    const csrf = environment.get("ANTIGRAVITY_CSRF_TOKEN", "");
    if (!addr.length || !csrf.length)
    {
        tr.ok = false;
        tr.message = "ANTIGRAVITY_LS_ADDRESS / ANTIGRAVITY_CSRF_TOKEN not set";
        return tr;
    }

    JSONValue promptArr = JSONValue(cast(JSONValue[])[]);
    JSONValue pItem = JSONValue.emptyObject;
    pItem["text"] = promptText;
    promptArr.array ~= pItem;

    JSONValue tagsArr = JSONValue(cast(JSONValue[])[JSONValue("pkgpublish"), JSONValue("winget-overflow")]);

    JSONValue bodyObj = JSONValue.emptyObject;
    bodyObj["title"] = format("WinGet submit: %s v%s", item.wingetId, item.version_);
    bodyObj["model"] = cfg.antigravityModel.length ? cfg.antigravityModel : "flash";
    bodyObj["tags"] = tagsArr;
    bodyObj["prompt"] = promptArr;
    const projId = cfg.antigravityProjectId.length
        ? cfg.antigravityProjectId
        : environment.get("ANTIGRAVITY_PROJECT_ID", "");
    if (projId.length)
        bodyObj["projectId"] = projId;

    const curlExe = "curl";
    const url = "http://" ~ addr ~ "/product.v1.ConversationService/CreateConversation";
    try
    {
        auto res = execute(
            [
                curlExe, "-sS", "-X", "POST", url,
                "-H", "Content-Type: application/json",
                "-H", "Connect-Protocol-Version: 1",
                "-H", "x-antigravity-csrf-token: " ~ csrf,
                "-d", bodyObj.toString()
            ],
            null,
            Config.suppressConsole
        );
        if (res.status != 0)
        {
            tr.ok = false;
            tr.message = format("ConversationService curl failed (%d): %s", res.status, res.output.strip);
            return tr;
        }
        auto root = parseJSON(res.output.strip);
        if (auto conv = "conversation" in root)
        {
            if (auto idP = "id" in *conv)
                if (idP.type == JSONType.string)
                    tr.conversationId = idP.str;
        }
        tr.ok = true;
        tr.message = tr.conversationId.length
            ? ("Created Antigravity conversation " ~ tr.conversationId)
            : "Created Antigravity conversation";
    }
    catch (Exception e)
    {
        tr.ok = false;
        tr.message = "ConversationService error: " ~ e.msg;
    }
    return tr;
}

TriggerRecord triggerAntigravitySubmission(
    const ref WingetQueueItem item,
    const ref WingetQueueConfig cfg,
    bool dryRun = false
) @trusted
{
    const promptText = buildWingetSubmissionPrompt(item, cfg);
    if (dryRun)
    {
        TriggerRecord tr;
        tr.itemId = item.id;
        tr.wingetId = item.wingetId;
        tr.version_ = item.version_;
        tr.triggeredAt = Clock.currTime().toISOExtString();
        tr.transport = "dry-run";
        tr.ok = true;
        tr.message = promptText;
        return tr;
    }

    // Transport 1: agent-bus Antigravity App sidecar bridge (`agentapi`)
    auto bus = tryAgentBusAntigravity(item, cfg, promptText);
    if (bus.ok)
        return bus;

    // Transport 2: local Antigravity ConversationService HTTP+JSON API
    auto svc = tryConversationService(item, cfg, promptText);
    if (svc.ok)
        return svc;

    // Transport 3: detached `agy.exe -p` fallback for background daemon
    TriggerRecord tr;
    tr.itemId = item.id;
    tr.wingetId = item.wingetId;
    tr.version_ = item.version_;
    tr.triggeredAt = Clock.currTime().toISOExtString();
    tr.transport = "agy-cli";

    const agyExe = findAgyExe();
    if (!agyExe.length)
    {
        tr.ok = false;
        tr.message = "Could not trigger: " ~ bus.message ~ "; " ~ svc.message ~ "; agy CLI not found on PATH";
        return tr;
    }

    try
    {
        auto logsDir = defaultLogsDir();
        if (!exists(logsDir))
            mkdirRecurse(logsDir);
        const safeTs = Clock.currTime().toISOString();
        const logPath = buildPath(logsDir, "trigger-" ~ item.id ~ "-" ~ safeTs ~ ".log");
        auto outFile = File(logPath, "wb");
        auto inFile = File("NUL", "rb");
        version (Posix)
            inFile = File("/dev/null", "rb");
        auto pid = spawnProcess(
            [
                agyExe,
                "-p", promptText,
                "--model", cfg.antigravityModel.length ? cfg.antigravityModel : "flash",
                "--mode", "accept-edits",
                "--output-format", "json"
            ],
            inFile,
            outFile,
            outFile,
            null,
            Config.suppressConsole | Config.detached
        );
        tr.ok = true;
        tr.conversationId = format("agy-pid-%d", pid.processID);
        tr.message = format("Spawned agy CLI (PID %d), log: %s", pid.processID, logPath);
    }
    catch (Exception e)
    {
        tr.ok = false;
        tr.message = "Failed to spawn agy CLI: " ~ e.msg;
    }
    return tr;
}

unittest
{
    WingetQueueItem it;
    it.id = "devcentr-repodrive";
    it.wingetId = "DevCentr.RepoDrive";
    it.org = "dev-centr";
    it.repo = "repo-drive";
    it.version_ = "0.3.0";
    it.forkBranch = "devcentr-repodrive-0.3.0";

    WingetQueueConfig cfg;
    auto prompt = buildWingetSubmissionPrompt(it, cfg);
    assert(prompt.canFind("DevCentr.RepoDrive"));
    assert(prompt.canFind("devcentr-repodrive-0.3.0"));
    assert(prompt.canFind("pkgpublish queue mark --id devcentr-repodrive"));

    auto dry = triggerAntigravitySubmission(it, cfg, true);
    assert(dry.ok);
    assert(dry.transport == "dry-run");
    assert(dry.message.canFind("winget validate"));

    string outcome, convId;
    assert(parseAgentBusSubmitOutput(
        "layer=harness-commander\noutcome=ok\ndoor=ipc\ndelivery=accepted\nsession=abc-123\n",
        outcome, convId));
    assert(outcome == "ok" && convId == "abc-123");
    assert(!parseAgentBusSubmitOutput("outcome=unavailable\ndoor=ipc\n", outcome, convId));
    assert(outcome == "unavailable" && convId.length == 0);
}
