/**
 * FreeCLI-aligned `--json` CLI dispatcher for PkgPublish.
 */
module cli;

import console_attach : attachParentConsoleIfAny;
import model;
import std.algorithm : canFind;
import std.json;
import std.stdio : writeln;
import std.string : startsWith;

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

/// Handle CLI invocations. Returns -1 when GUI should launch.
int runCliIfRequested(string[] args) @trusted
{
    if (args.length <= 1)
        return -1;
    const cmd = args[1];
    if (cmd == "--self-test")
        return -2; // handled by app.d so headless GUI audit runs too

    attachParentConsoleIfAny();

    if (cmd == "--version" || cmd == "-V" || cmd == "version")
    {
        writeln(pkgPublishVersion);
        return 0;
    }
    if (cmd == "--help" || cmd == "-h" || cmd == "help")
    {
        writeln("pkgpublish " ~ pkgPublishVersion ~ " — Guided WinGet & Homebrew publication tracker");
        writeln("");
        writeln("Usage:");
        writeln("  pkgpublish                         Launch the desktop dashboard");
        writeln("  pkgpublish --version               Print version");
        writeln("  pkgpublish --self-test             Run headless UI + CLI verification");
        writeln("  pkgpublish status [--json]         Print org/app publishing matrix");
        writeln("  pkgpublish scan [--json]           Scan CODE_ROOT for releasable repos");
        writeln("  pkgpublish step --app <id> --step <step-id> --state <pending|done|blocked> [--note <text>]");
        writeln("  pkgpublish winget-manifest --app <id> --version <v> --url <url> --sha256 <hex>");
        writeln("  pkgpublish brew-formula --app <id> --version <v> --url <url> --sha256 <hex>");
        return 0;
    }

    const wantJson = args.canFind("--json");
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
