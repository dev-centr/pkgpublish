/**
 * PkgPublish domain model: org/app catalog, flat Decision Flow step ledger,
 * JSON state persistence, CODE_ROOT scanner, and WinGet/Homebrew manifest emitters.
 */
module model;

import std.algorithm : canFind, sort;
import std.array : join, replace;
import std.datetime : Clock;
import std.file : dirEntries, exists, isDir, mkdirRecurse, readText, SpanMode, write;
import std.format : format;
import std.json;
import std.path : baseName, buildPath, dirName;
import std.process : environment;
import std.string : strip, toLower, toUpper;

enum string pkgPublishVersion = import("VERSION").strip;
enum string wingetSchemaVersion = "1.28.0";

struct StepDef
{
    string id;
    string title;
    string description;
    string actionLabel;
    string actionUrl;
    bool humanRequired;
}

static immutable StepDef[] publishSteps = [
    StepDef(
        "release-tag",
        "1. Cut GitHub Release & SHA256SUMS",
        "Push SemVer tag vX.Y.Z, verify CI produces Windows installer, cross-platform archives, and SHA256SUMS.",
        "Open Releases",
        "",
        false
    ),
    StepDef(
        "winget-token",
        "2. Configure WINGET_TOKEN & release.yml",
        "Wire winget-releaser@v2 in release.yml. On GitHub Free, private repos need a repo-level WINGET_TOKEN secret.",
        "GitHub Secrets Docs",
        "https://docs.github.com/en/actions/security-for-github-actions/security-guides/using-secrets-in-github-actions",
        true
    ),
    StepDef(
        "winget-cla",
        "3. Accept Microsoft CLA / WinGet agreement",
        "Sign the Microsoft Contributor License Agreement and review microsoft/winget-pkgs submission checks.",
        "Accept Microsoft CLA",
        "https://cla.opensource.microsoft.com/",
        true
    ),
    StepDef(
        "winget-pr",
        "4. Validate & open microsoft/winget-pkgs PR",
        "Generate schema 1.28.0 manifests, run winget validate --manifest, and open a ready (non-draft) PR.",
        "Open WinGet PRs",
        "https://github.com/microsoft/winget-pkgs/pulls?q=is%3Apr+author%3AAMDphreak",
        true
    ),
    StepDef(
        "homebrew-tap",
        "5. Update {org}/homebrew-tap Formula",
        "Generate Formula/<app>.rb from real published SHA256SUMS and push to the org Homebrew tap.",
        "Open Homebrew Taps",
        "",
        false
    ),
    StepDef(
        "local-verify",
        "6. Verify local install & Start Menu icon",
        "Install the new release locally, confirm --version matches, and verify Start Menu shortcut icon resolution.",
        "Mark Verified",
        "",
        false
    ),
];

struct StepState
{
    string state = "pending"; /// "pending" | "done" | "blocked"
    string note;
    string updatedAt;
}

struct AppEntry
{
    string id;
    string org;
    string repo;
    string name;
    string wingetId;
    string latestVersion;
    string kind; /// "gui" | "cli" | "both"
    string license = "MIT";
    string description;
    string homepage;
    string tapRepo;
    string prUrl;
    StepState[string] steps;
}

string defaultStatePath() @trusted
{
    version (Windows)
    {
        auto la = environment.get("LOCALAPPDATA", "");
        if (!la.length)
            la = buildPath(environment.get("USERPROFILE", "."), "AppData", "Local");
        return buildPath(la, "DevCentr", "PkgPublish", "state.json");
    }
    else
    {
        auto home = environment.get("HOME", ".");
        return buildPath(home, ".local", "state", "devcentr", "pkgpublish", "state.json");
    }
}

string defaultCodeRoot() @trusted
{
    auto env = environment.get("CODE_ROOT", "");
    if (env.length)
        return env;
    version (Windows)
        return `Z:\code`;
    else
        return buildPath(environment.get("HOME", "."), "code");
}

AppEntry[] seedCatalog() @safe
{
    AppEntry mk(string id, string org, string repo, string name, string wingetId,
        string ver, string kind, string desc, string prUrl = "")
    {
        AppEntry e;
        e.id = id;
        e.org = org;
        e.repo = repo;
        e.name = name;
        e.wingetId = wingetId;
        e.latestVersion = ver;
        e.kind = kind;
        e.description = desc;
        e.homepage = "https://github.com/" ~ org ~ "/" ~ repo;
        e.tapRepo = org ~ "/homebrew-tap";
        e.prUrl = prUrl;
        foreach (ref st; publishSteps)
            e.steps[st.id] = StepState("pending", "", "");
        return e;
    }

    return [
        mk("devcentr-devhome", "dev-centr", "devhome", "DevHome", "DevCentr.DevHome", "0.9.2", "gui", "Development orchestration suite and ecosystem launcher."),
        mk("devcentr-vibrato", "dev-centr", "vibrato", "Vibrato", "DevCentr.Vibrato", "0.5.0", "gui", "AI workspace for rules, chat search, AI config, and tasks."),
        mk("devcentr-uniconfig", "dev-centr", "uniconfig", "UniConfig Config Panel", "DevCentr.UniConfig", "0.2.1", "gui", "Schema-driven Control Panel for config files."),
        mk("devcentr-meditation", "dev-centr", "meditation", "Meditation", "DevCentr.Meditation", "0.2.0", "gui", "Fast native Windows code and text editor."),
        mk("devcentr-pkgpublish", "dev-centr", "pkgpublish", "PkgPublish", "DevCentr.PkgPublish", pkgPublishVersion, "both", "Guided WinGet & Homebrew publication dashboard, overflow queue, and CLI."),
        mk("devcentr-repodrive", "dev-centr", "repo-drive", "RepoDrive", "DevCentr.RepoDrive", "0.3.0", "both", "Virtual repo filesystem drive, CLI, and desktop companion."),
        mk("devcentr-keyward", "dev-centr", "keyward", "Keyward", "DevCentr.Keyward", "0.1.0", "both", "Zero-delay SSH agent monitor daemon, expiring notifications, and key/host suite."),
        mk("devcentr-visual-app-editor", "dev-centr", "visual-app-editor", "Visual App Editor", "DevCentr.VisualAppEditor", "0.1.1", "gui", "Visual interface builder for DevCentr apps.", "https://github.com/microsoft/winget-pkgs/pull/515138"),
        mk("devcentr-harness-mcp", "dev-centr", "harness-mcp", "Harness MCP", "DevCentr.HarnessMcp", "0.2.0", "cli", "MCP gateway for remote agent harnesses.", "https://github.com/microsoft/winget-pkgs/pull/515137"),
        mk("devcentr-dropin", "dev-centr", "dropin", "Dropin", "DevCentr.Dropin", "0.2.0", "both", "Drop-in launcher and workflow companion.", "https://github.com/microsoft/winget-pkgs/pull/515136"),
        mk("devcentr-gent-mail", "dev-centr", "gent-mail", "Gent Mail", "DevCentr.GentMail", "0.4.0", "both", "Agent follow-up inbox and HTML report sender."),
        mk("devcentr-agent-rules-manager", "dev-centr", "agent-rules-manager", "Rules Manager", "DevCentr.AgentRulesManager", "0.1.0", "both", "Compose and watch DevCentr agent rules across harnesses."),
        mk("devcentr-ibex", "dev-centr", "ibex-install-builder", "Ibex Install Builder", "DevCentr.Ibex", "0.4.0", "cli", "Cross-platform installer builder and updater config generator."),
        mk("devcentr-pathman", "dev-centr", "pathman", "Pathman", "DevCentr.Pathman", "0.6.0", "both", "Inspect and safely edit Windows PATH with overflow shims.", "https://github.com/microsoft/winget-pkgs/pull/512079"),
        mk("devcentr-rundock", "dev-centr", "rundock", "Rundock", "DevCentr.Rundock", "0.1.29", "both", "Machine-wide dock for dev servers and transient CLI runs.", "https://github.com/microsoft/winget-pkgs/pull/508485"),
        mk("devcentr-chat-atlas", "dev-centr", "chat-atlas", "Chat Atlas", "DevCentr.ChatAtlas", "0.1.3", "both", "Hybrid FTS5 + vector search across AI chat histories.", "https://github.com/microsoft/winget-pkgs/pull/507905"),
        mk("devcentr-library-toolbox", "dev-centr", "library-toolbox", "Library Toolbox", "DevCentr.LibraryToolbox", "0.2.2", "gui", "Browse developer libraries by ecosystem and PackageHub shelf.", "https://github.com/microsoft/winget-pkgs/pull/506915"),
        mk("devcentr-notorious", "Desktop-Tooling", "notorious", "Notorious", "DesktopTooling.Notorious", "0.6.1", "both", "Fast local notes, scratchpads, and checklists.", "https://github.com/microsoft/winget-pkgs/pull/507906"),
        mk("desktop-tooling-folio", "Desktop-Tooling", "folio", "Folio", "DesktopTooling.Folio", "0.1.0", "gui", "Desktop document and workspace organizer."),
        mk("desktop-tooling-multimux", "Desktop-Tooling", "multimux", "Multimux", "DesktopTooling.Multimux", "0.2.2", "cli", "Terminal multiplexer and session tool."),
        mk("desktop-tooling-perfalyzer", "Desktop-Tooling", "perfalyzer", "Perfalyzer", "DesktopTooling.Perfalyzer", "0.2.1", "both", "Screen recording and desktop performance analyzer."),
        mk("desktop-tooling-refresh-thumbcache", "Desktop-Tooling", "explorer-refresh-thumbcache", "Refresh Thumbcache", "DesktopTooling.RefreshThumbcache", "0.1.0", "cli", "Refresh Windows Explorer thumbnail cache."),
        mk("devcentr-themed-svg-studio", "dev-centr", "themed-svg-studio", "Themed SVG Studio", "DevCentr.ThemedSvgStudio", "0.1.1", "both", "Editor for semantic light/dark SVG themes and exports.", "https://github.com/microsoft/winget-pkgs/pull/515135"),
        mk("devcentr-switchyard", "dev-centr", "switchyard", "Switchyard", "DevCentr.Switchyard", "0.1.0", "cli", "Cross-tool switcher and CLI router.", "https://github.com/microsoft/winget-pkgs/pull/494483"),
        mk("freecli-plush", "FreeCLI", "plush", "Plus Shell", "FreeCLI.Plush", "0.5.1", "cli", "Structured interactive shell from FreeCLI.", "https://github.com/microsoft/winget-pkgs/pull/504274"),
        mk("dlang-dui-designer", "dlang-supplemental", "dui-designer", "DUI Designer", "DlangSupplemental.DuiDesigner", "0.1.0", "gui", "Visual layout editor for D DUI apps."),
        mk("dlang-pluralize", "dlang-supplemental", "pluralize", "pluralize", "DlangSupplemental.Pluralize", "0.1.0", "cli", "English pluralization library (DUB primary registry)."),
        mk("antora-docs-tools", "antora-supplemental", "antora-supplemental", "Antora Supplemental", "AntoraSupplemental.Tools", "0.1.0", "cli", "Antora docs hub extensions and supplemental tooling."),
        mk("desktop-tooling-tap", "Desktop-Tooling", "homebrew-tap", "Desktop Tooling Tap", "DesktopTooling.Suite", "0.1.0", "cli", "Desktop-Tooling packages and cross-platform CLI utilities."),
        mk("amdphreak-league-recorder", "AMDphreak", "league-recorder", "League Recorder", "AMDphreak.LeagueRecorder", "0.2.4", "gui", "League replay and match recorder."),
        mk("amdphreak-personal", "AMDphreak", "homebrew-tap", "AMDphreak Personal Tap", "AMDphreak.Tools", "0.1.0", "cli", "Personal published utilities and tap formulas."),
    ];
}

AppEntry[] loadState(string path = "") @trusted
{
    auto catalog = seedCatalog();
    if (!path.length)
        path = defaultStatePath();
    if (!exists(path))
        return catalog;
    try
    {
        auto root = parseJSON(readText(path));
        if (root.type != JSONType.object)
            return catalog;
        if (auto appsP = "apps" in root)
        {
            if (appsP.type == JSONType.object)
            {
                foreach (ref entry; catalog)
                {
                    if (auto appObj = entry.id in *appsP)
                    {
                        if (appObj.type != JSONType.object)
                            continue;
                        if (auto prP = "prUrl" in *appObj)
                            if (prP.type == JSONType.string && prP.str.length)
                                entry.prUrl = prP.str;
                        if (auto verP = "latestVersion" in *appObj)
                            if (verP.type == JSONType.string && verP.str.length)
                                entry.latestVersion = verP.str;
                        if (auto stObj = "steps" in *appObj)
                        {
                            if (stObj.type == JSONType.object)
                            {
                                foreach (k, v; stObj.object)
                                {
                                    if (v.type != JSONType.object)
                                        continue;
                                    StepState ss;
                                    if (auto p = "state" in v)
                                        if (p.type == JSONType.string)
                                            ss.state = p.str;
                                    if (auto p = "note" in v)
                                        if (p.type == JSONType.string)
                                            ss.note = p.str;
                                    if (auto p = "updatedAt" in v)
                                        if (p.type == JSONType.string)
                                            ss.updatedAt = p.str;
                                    entry.steps[k] = ss;
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    catch (Exception)
    {
    }
    return catalog;
}

void saveState(const AppEntry[] entries, string path = "") @trusted
{
    if (!path.length)
        path = defaultStatePath();
    auto dir = dirName(path);
    if (!exists(dir))
        mkdirRecurse(dir);

    JSONValue appsObj = parseJSON("{}");
    foreach (ref e; entries)
    {
        JSONValue stepsObj = parseJSON("{}");
        foreach (k, v; e.steps)
        {
            JSONValue s = parseJSON("{}");
            s["state"] = v.state;
            s["note"] = v.note;
            s["updatedAt"] = v.updatedAt;
            stepsObj[k] = s;
        }
        JSONValue a = parseJSON("{}");
        a["latestVersion"] = e.latestVersion;
        a["prUrl"] = e.prUrl;
        a["steps"] = stepsObj;
        appsObj[e.id] = a;
    }
    JSONValue root = parseJSON("{}");
    root["schema"] = "devcentr.pkgpublish-state/v1";
    root["updatedAt"] = Clock.currTime().toISOExtString();
    root["apps"] = appsObj;
    write(path, root.toPrettyString() ~ "\n");
}

bool setStepState(ref AppEntry[] entries, string appId, string stepId, string state, string note = "") @trusted
{
    const today = Clock.currTime().toISOExtString()[0 .. 10];
    foreach (ref e; entries)
    {
        if (e.id == appId || e.wingetId.toLower == appId.toLower || e.repo.toLower == appId.toLower)
        {
            e.steps[stepId] = StepState(state, note, today);
            return true;
        }
    }
    return false;
}

string[] distinctOrgs(const AppEntry[] entries) @safe
{
    string[] orgs;
    foreach (ref e; entries)
    {
        if (!orgs.canFind(e.org))
            orgs ~= e.org;
    }
    return orgs;
}

JSONValue catalogToJson(const AppEntry[] entries) @trusted
{
    JSONValue arr = JSONValue(cast(JSONValue[])[]);
    foreach (ref e; entries)
    {
        size_t doneCount = 0;
        JSONValue stepsObj = parseJSON("{}");
        foreach (ref sd; publishSteps)
        {
            auto sp = sd.id in e.steps;
            auto st = sp !is null ? *sp : StepState("pending", "", "");
            if (st.state == "done")
                doneCount++;
            JSONValue s = parseJSON("{}");
            s["state"] = st.state;
            s["note"] = st.note;
            s["updatedAt"] = st.updatedAt;
            stepsObj[sd.id] = s;
        }
        JSONValue o = parseJSON("{}");
        o["id"] = e.id;
        o["org"] = e.org;
        o["repo"] = e.repo;
        o["name"] = e.name;
        o["wingetId"] = e.wingetId;
        o["latestVersion"] = e.latestVersion;
        o["kind"] = e.kind;
        o["tapRepo"] = e.tapRepo;
        o["prUrl"] = e.prUrl;
        o["doneSteps"] = doneCount;
        o["totalSteps"] = publishSteps.length;
        o["steps"] = stepsObj;
        arr.array ~= o;
    }
    JSONValue root = parseJSON("{}");
    root["schema"] = "devcentr.pkgpublish-status/v1";
    root["version"] = pkgPublishVersion;
    root["wingetSchema"] = wingetSchemaVersion;
    root["apps"] = arr;
    return root;
}

struct ScannedRepo
{
    string org;
    string repo;
    string path;
    bool hasReleaseYml;
    bool hasInstallerKdl;
    string versionText;
}

ScannedRepo[] scanCodeRoot(string codeRoot) @trusted
{
    ScannedRepo[] results;
    auto ghDir = buildPath(codeRoot, "github.com");
    if (!exists(ghDir) || !isDir(ghDir))
        return results;
    foreach (org; ["dev-centr", "dlang-supplemental", "antora-supplemental", "Desktop-Tooling", "FreeCLI", "AMDphreak"])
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
                if (rname.length == 0 || rname[0] == '.')
                    continue;
                const relYml = buildPath(de.name, ".github", "workflows", "release.yml");
                const instKdl = buildPath(de.name, "installer.kdl");
                const verFile = buildPath(de.name, "VERSION");
                if (!exists(relYml) && !exists(instKdl))
                    continue;
                ScannedRepo sr;
                sr.org = org;
                sr.repo = rname;
                sr.path = de.name;
                sr.hasReleaseYml = exists(relYml);
                sr.hasInstallerKdl = exists(instKdl);
                if (exists(verFile))
                {
                    try
                        sr.versionText = readText(verFile).strip;
                    catch (Exception)
                    {
                    }
                }
                results ~= sr;
            }
        }
        catch (Exception)
        {
        }
    }
    return results;
}

string emitWingetManifestBundle(const ref AppEntry app, string ver, string installerUrl, string sha256Hex) @safe
{
    const id = app.wingetId;
    const sha = sha256Hex.toUpper;
    const shortDesc = app.description.length ? app.description : app.name;
    return "# " ~ id ~ ".yaml\n"
        ~ "PackageIdentifier: " ~ id ~ "\n"
        ~ "PackageVersion: " ~ ver ~ "\n"
        ~ "DefaultLocale: en-US\n"
        ~ "ManifestType: version\n"
        ~ "ManifestVersion: " ~ wingetSchemaVersion ~ "\n\n"
        ~ "# " ~ id ~ ".installer.yaml\n"
        ~ "PackageIdentifier: " ~ id ~ "\n"
        ~ "PackageVersion: " ~ ver ~ "\n"
        ~ "InstallerType: nullsoft\n"
        ~ "Scope: user\n"
        ~ "Installers:\n"
        ~ "  - Architecture: x64\n"
        ~ "    InstallerUrl: " ~ installerUrl ~ "\n"
        ~ "    InstallerSha256: " ~ sha ~ "\n"
        ~ "ManifestType: installer\n"
        ~ "ManifestVersion: " ~ wingetSchemaVersion ~ "\n\n"
        ~ "# " ~ id ~ ".locale.en-US.yaml\n"
        ~ "PackageIdentifier: " ~ id ~ "\n"
        ~ "PackageVersion: " ~ ver ~ "\n"
        ~ "PackageLocale: en-US\n"
        ~ "Publisher: " ~ app.org ~ "\n"
        ~ "PackageName: " ~ app.name ~ "\n"
        ~ "License: " ~ app.license ~ "\n"
        ~ "ShortDescription: " ~ shortDesc ~ "\n"
        ~ "PackageUrl: " ~ app.homepage ~ "\n"
        ~ "ManifestType: defaultLocale\n"
        ~ "ManifestVersion: " ~ wingetSchemaVersion ~ "\n";
}

string emitHomebrewFormula(const ref AppEntry app, string ver, string archiveUrl, string sha256Hex) @safe
{
    string cls;
    bool capNext = true;
    foreach (c; app.repo)
    {
        if (c == '-' || c == '_' || c == '.')
        {
            capNext = true;
            continue;
        }
        cls ~= capNext ? cast(char) (c >= 'a' && c <= 'z' ? c - 32 : c) : c;
        capNext = false;
    }
    return "class " ~ cls ~ " < Formula\n"
        ~ "  desc \"" ~ app.description.replace("\"", "'") ~ "\"\n"
        ~ "  homepage \"" ~ app.homepage ~ "\"\n"
        ~ "  url \"" ~ archiveUrl ~ "\"\n"
        ~ "  version \"" ~ ver ~ "\"\n"
        ~ "  sha256 \"" ~ sha256Hex.toLower ~ "\"\n"
        ~ "  license \"" ~ app.license ~ "\"\n\n"
        ~ "  def install\n"
        ~ "    bin.install \"" ~ app.repo ~ "\"\n"
        ~ "  end\n"
        ~ "end\n";
}

unittest
{
    auto cat = seedCatalog();
    assert(cat.length >= 12);
    assert(setStepState(cat, "devcentr-vibrato", "winget-pr", "done", "https://example.com"));
    assert(cat[1].steps["winget-pr"].state == "done");
    auto j = catalogToJson(cat);
    assert(j["wingetSchema"].str == "1.28.0");
    auto m = emitWingetManifestBundle(cat[1], "0.4.0", "https://example.com/a.exe", "abcd");
    assert(m.canFind("ManifestVersion: 1.28.0"));
    assert(m.canFind("InstallerSha256: ABCD"));
    auto f = emitHomebrewFormula(cat[1], "0.4.0", "https://example.com/a.tar.gz", "ABCD");
    assert(f.canFind("class Vibrato < Formula"));
    assert(f.canFind("sha256 \"abcd\""));
}
