/**
 * DevCentr PkgPublish — Guided package publication dashboard (GUI + `--json` CLI).
 *
 * Uses the HCI-Nerdz flat Decision Flow pattern (zero indentation/nesting) with
 * clickable human action buttons for WinGet CLA, PRs, Homebrew taps, and local
 * verification, plus `app-essentials` Updates & Diagnostics and UniConfig link.
 */
module app;

import app_essentials : AppEssentials, BuildInfo;
import cli : runCliIfRequested;
import dew;
import dew.backend.software : SoftwareBackend;
import dew.inspect : auditLayout, LayoutIssueKind;
import dui;
import dui.display.text : Label;
import dui.icons_lucide;
import dui.theme : ButtonVariant, LabelStyle;
import dui.updates_diagnostics;
import dui.whats_new : WhatsNewActions, WhatsNewCards, WhatsNewHighlight, WhatsNewRelease;
import dui.window.whats_new_window : showWhatsNewWindow;
import model;
import std.algorithm : canFind;
import std.conv : to;
import std.format : format;
import std.process : Config, spawnProcess;
import std.stdio : writeln;

version (Windows)
    import win32_host : Win32AppHost;

private enum AppView : ubyte
{
    matrix,
    updates,
    whatsNew,
}

private void openUrl(string url) @trusted
{
    if (!url.length)
        return;
    version (Windows)
    {
        try
            spawnProcess(["cmd", "/c", "start", "", url], null, Config.suppressConsole | Config.detached);
        catch (Exception)
        {
        }
    }
    else
    {
        try
            spawnProcess(["xdg-open", url], null, Config.detached);
        catch (Exception)
        {
        }
    }
}

private WhatsNewRelease[] pkgPublishChangelogReleases() @safe
{
    WhatsNewRelease rel;
    rel.version_ = pkgPublishVersion;
    rel.summary = "Guided package publication dashboard for WinGet, Homebrew, and DevCentr org release pipelines.";
    rel.fullNotesHost = "GitHub";
    rel.fullNotesUrl = "https://github.com/dev-centr/pkgpublish/releases";
    rel.items = [
        WhatsNewHighlight("sparkles", "Initial release — PkgPublish GUI + --json CLI",
            "Tracks WinGet, Homebrew, Microsoft CLA acceptance, and local install verification across all DevCentr orgs using the flat HCI-Nerdz Decision Flow.",
            "", ""),
        WhatsNewHighlight("terminal", "CLI commands",
            "Use status --json, scan --json, step, winget-manifest, and brew-formula from the same tool.",
            "", ""),
    ];
    return [rel];
}

final class PkgPublishApp
{
    DuiApp dui;
    AppEntry[] entries;
    string selectedOrg = "all";
    size_t selectedIdx = 0;
    AppView activeView = AppView.matrix;
    string statusBanner;
    string statePath;
    void* hostHwnd;

    this(string statePath = "") @trusted
    {
        this.statePath = statePath;
        this.entries = loadState(statePath);
    }

    private AppEntry[] filteredEntries() @safe
    {
        if (selectedOrg == "all")
            return entries;
        AppEntry[] list;
        foreach (ref e; entries)
            if (e.org == selectedOrg)
                list ~= e;
        return list;
    }

    private void persist() @trusted
    {
        saveState(entries, statePath);
    }

    private Widget buildSidebar() @trusted
    {
        string[] orgs = ["all"];
        foreach (o; distinctOrgs(entries))
            orgs ~= o;

        Widget[] navKids = [
            Label("PkgPublish", LabelStyle.title3),
            Badge("v" ~ pkgPublishVersion, BadgeVariant.accent),
            Separator(),
            Label("Organizations", LabelStyle.caption),
        ];
        foreach (o; orgs)
        {
            const orgCopy = o;
            const label = o == "all" ? "All orgs" : o;
            navKids ~= StyledButton(
                label,
                (activeView == AppView.matrix && selectedOrg == o) ? ButtonVariant.accent : ButtonVariant.plain,
                () @trusted {
                    activeView = AppView.matrix;
                    selectedOrg = orgCopy;
                    selectedIdx = 0;
                    dui.requestRebuild();
                }
            ).width(Length.percent(100));
        }

        navKids ~= Spacer();
        navKids ~= Separator();
        navKids ~= StyledButton("Updates & Diagnostics",
            activeView == AppView.updates ? ButtonVariant.accent : ButtonVariant.plain,
            () @trusted { activeView = AppView.updates; dui.requestRebuild(); }).width(Length.percent(100));
        navKids ~= StyledButton("What's new",
            ButtonVariant.plain,
            () @trusted { presentWhatsNewWindow(); }).width(Length.percent(100));
        navKids ~= StyledButton("Open UniConfig ↗", ButtonVariant.bordered, () @trusted {
            openUrl("https://github.com/dev-centr/uniconfig");
        }).width(Length.percent(100));

        return hintSurface(
            VStack(navKids).spacing(6).padding(12).width(220).height(Length.percent(100)).alignItems(AlignItems.Stretch),
            SurfaceRole.sidebar, false, 0
        );
    }

    private Widget buildDecisionFlow(ref AppEntry entry) @trusted
    {
        // HCI-Nerdz Flat Decision Flow: zero indentation/nesting, sequential stacked step cards.
        Widget[] flowKids;
        const appIdCopy = entry.id;
        foreach (i, ref sd; publishSteps)
        {
            auto sp = sd.id in entry.steps;
            const st = sp !is null ? *sp : StepState("pending", "", "");
            const stepIdCopy = sd.id;
            const badgeText = st.state == "done" ? "Done" : (st.state == "blocked" ? "Blocked" : "Pending");
            const badgeVar = st.state == "done" ? BadgeVariant.accent
                : (st.state == "blocked" ? BadgeVariant.destructive : BadgeVariant.outline);

            string targetUrl = sd.actionUrl;
            if (sd.id == "release-tag")
                targetUrl = entry.homepage ~ "/releases";
            else if (sd.id == "homebrew-tap")
                targetUrl = "https://github.com/" ~ entry.tapRepo;
            else if (sd.id == "winget-pr" && entry.prUrl.length)
                targetUrl = entry.prUrl;

            Widget[] actBtns;
            if (targetUrl.length)
            {
                const u = targetUrl;
                actBtns ~= StyledButton(sd.actionLabel, ButtonVariant.bordered, () @trusted {
                    openUrl(u);
                });
            }
            actBtns ~= StyledButton(
                st.state == "done" ? "Reopen" : "Mark Done",
                st.state == "done" ? ButtonVariant.secondary : ButtonVariant.accent,
                () @trusted {
                    const nextState = st.state == "done" ? "pending" : "done";
                    setStepState(entries, appIdCopy, stepIdCopy, nextState, "Updated in PkgPublish GUI");
                    persist();
                    statusBanner = "Updated " ~ appIdCopy ~ " · " ~ stepIdCopy ~ " -> " ~ nextState;
                    dui.requestRebuild();
                }
            );
            actBtns ~= StyledButton("Blocked", ButtonVariant.plain, () @trusted {
                setStepState(entries, appIdCopy, stepIdCopy, "blocked", "Needs follow-up");
                persist();
                statusBanner = "Flagged " ~ appIdCopy ~ " · " ~ stepIdCopy ~ " as blocked";
                dui.requestRebuild();
            });

            Widget[] cardKids = [
                HStack(
                    Label(sd.title, LabelStyle.headline).flexGrow(1),
                    sd.humanRequired ? Badge("Human step", BadgeVariant.secondary) : Badge("Automated", BadgeVariant.outline),
                    Badge(badgeText, badgeVar)
                ).spacing(8).width(Length.percent(100)).alignItems(AlignItems.Center),
                Label(sd.description, LabelStyle.secondary).wrap(true).width(Length.percent(100)),
            ];
            if (st.note.length)
                cardKids ~= Label("Note: " ~ st.note, LabelStyle.caption).wrap(true).width(Length.percent(100));
            cardKids ~= ButtonWrap(actBtns, null, 0f, 8f);

            flowKids ~= hintSurface(
                VStack(cardKids).spacing(6).padding(14).width(Length.percent(100)).alignItems(AlignItems.Stretch),
                st.state == "done" ? SurfaceRole.muted : SurfaceRole.card, true, 10
            );
            if (i + 1 < publishSteps.length)
            {
                flowKids ~= HStack(
                    Label("↓", LabelStyle.caption)
                ).paddingXY(18, 0).alignItems(AlignItems.Center);
            }
        }
        return VStack(flowKids).spacing(4).width(Length.percent(100)).alignItems(AlignItems.Stretch);
    }

    private Widget buildMatrixView() @trusted
    {
        auto list = filteredEntries();
        if (selectedIdx >= list.length)
            selectedIdx = 0;

        Widget[] appButtons;
        foreach (i, ref e; list)
        {
            const idxCopy = i;
            size_t done = 0;
            foreach (ref sd; publishSteps)
                if (auto sp = sd.id in e.steps)
                    if (sp.state == "done")
                        done++;
            appButtons ~= StyledButton(
                format("%s v%s (%d/%d)", e.name, e.latestVersion, done, publishSteps.length),
                i == selectedIdx ? ButtonVariant.accent : ButtonVariant.bordered,
                () @trusted { selectedIdx = idxCopy; dui.requestRebuild(); }
            );
        }

        Widget[] kids = [
            Label("Package Publication Flow", LabelStyle.title1),
            Label("Flat HCI-Nerdz Decision Flow across WinGet (schema " ~ wingetSchemaVersion ~ ") and org Homebrew taps.", LabelStyle.secondary).wrap(true),
            ButtonWrap(appButtons, null, 0f, 6f),
        ];
        if (statusBanner.length)
            kids ~= Badge(statusBanner, BadgeVariant.accent);
        if (list.length)
        {
            auto cur = list[selectedIdx];
            kids ~= hintSurface(
                VStack(
                    HStack(
                        Label(cur.org ~ "/" ~ cur.repo, LabelStyle.title2).flexGrow(1),
                        Badge(cur.wingetId, BadgeVariant.outline)
                    ).spacing(8).width(Length.percent(100)).alignItems(AlignItems.Center),
                    Label(cur.description, LabelStyle.secondary).wrap(true).width(Length.percent(100)),
                    ButtonWrap([
                        StyledButton("Repo ↗", ButtonVariant.bordered, () @trusted { openUrl(cur.homepage); }),
                        StyledButton("Tap: " ~ cur.tapRepo ~ " ↗", ButtonVariant.bordered, () @trusted { openUrl("https://github.com/" ~ cur.tapRepo); }),
                        StyledButton("Microsoft CLA ↗", ButtonVariant.bordered, () @trusted { openUrl("https://cla.opensource.microsoft.com/"); }),
                    ], null, 0f, 8f)
                ).spacing(6).padding(14).width(Length.percent(100)).alignItems(AlignItems.Stretch),
                SurfaceRole.alertInfo, true, 10
            );
            kids ~= buildDecisionFlow(cur);
        }
        return ScrollView(
            VStack(kids).spacing(12).padding(18).width(Length.percent(100)).alignItems(AlignItems.Stretch)
        ).flexGrow(1).height(Length.percent(100));
    }

    private Widget buildUpdatesView() @trusted
    {
        return ScrollView(
            VStack(
                Label("Updates & Diagnostics", LabelStyle.title1),
                hintSurface(
                    VStack(
                        Label("DevCentr PkgPublish v" ~ pkgPublishVersion, LabelStyle.headline),
                        Label("State file: " ~ (statePath.length ? statePath : defaultStatePath()), LabelStyle.secondary).wrap(true),
                        Label("WinGet schema target: " ~ wingetSchemaVersion, LabelStyle.secondary),
                        Label("Backed by dev-centr/app-essentials and dui.updates_diagnostics.", LabelStyle.caption),
                        ButtonWrap([
                            StyledButton("Releases ↗", ButtonVariant.accent, () @trusted {
                                openUrl("https://github.com/dev-centr/pkgpublish/releases");
                            }),
                            StyledButton("PackageHub ↗", ButtonVariant.bordered, () @trusted {
                                openUrl("https://packagehub.dev");
                            }),
                        ], null, 0f, 8f)
                    ).spacing(8).padding(14).width(Length.percent(100)).alignItems(AlignItems.Stretch),
                    SurfaceRole.card, true, 10
                )
            ).spacing(12).padding(18).width(Length.percent(100)).alignItems(AlignItems.Stretch)
        ).flexGrow(1).height(Length.percent(100));
    }

    void presentWhatsNewWindow() @trusted
    {
        WhatsNewActions acts;
        acts.onOpenUrl = (string url) @safe { openUrl(url); };
        version (Windows)
            showWhatsNewWindow(hostHwnd, "PkgPublish", pkgPublishVersion, pkgPublishChangelogReleases(), acts, true);
    }

    private Widget buildWhatsNewView() @trusted
    {
        WhatsNewActions acts;
        acts.onOpenUrl = (string url) @safe { openUrl(url); };
        return ScrollView(
            VStack(
                StyledButton("Open What's new window", ButtonVariant.bordered, () @trusted { presentWhatsNewWindow(); }),
                WhatsNewCards("PkgPublish", pkgPublishChangelogReleases(), acts)
            ).spacing(12).padding(18).width(Length.percent(100)).alignItems(AlignItems.Stretch)
        ).flexGrow(1).height(Length.percent(100));
    }

    Widget buildRoot(ref UiBuilder ui) @trusted
    {
        Widget content = activeView == AppView.updates ? buildUpdatesView()
            : activeView == AppView.whatsNew ? buildWhatsNewView()
            : buildMatrixView();

        return HStack(buildSidebar(), Separator(true), content)
            .spacing(0).width(Length.percent(100)).height(Length.percent(100)).alignItems(AlignItems.Stretch);
    }
}

int runSelfTest() @trusted
{
    auto appCtrl = new PkgPublishApp();
    appCtrl.dui.init((ref UiBuilder ui) @trusted => appCtrl.buildRoot(ui), new SoftwareBackend(1024, 680));
    foreach (vp; [[1024, 680], [760, 520]])
    {
        appCtrl.dui.dew.resize(vp[0], vp[1]);
        appCtrl.dui.rebuild();
        appCtrl.dui.frame(0);
        assert(appCtrl.dui.dew.list.cmds.length > 0);
        auto issues = auditLayout(appCtrl.dui.dew.ui.store, appCtrl.dui.dew.root, appCtrl.dui.dew.list);
        foreach (ref iss; issues)
        {
            assert(iss.kind != LayoutIssueKind.childOverflowParent,
                format("pkgpublish @ %dx%d childOverflowParent: %s (%s)", vp[0], vp[1], iss.text, iss.detail));
            assert(iss.kind != LayoutIssueKind.textOverflowBottom,
                format("pkgpublish @ %dx%d textOverflowBottom: %s (%s)", vp[0], vp[1], iss.text, iss.detail));
        }
    }
    auto j = catalogToJson(appCtrl.entries);
    assert(j["wingetSchema"].str == "1.28.0");
    assert(j["apps"].array.length >= 12);
    writeln("PKGPUBLISH_SELF_TEST_PASSED apps=", j["apps"].array.length, " version=", pkgPublishVersion);
    return 0;
}

unittest
{
    assert(runSelfTest() == 0);
}

version (unittest)
{
    void main()
    {
    }
}
else
{
    int main(string[] args)
    {
        const cliRc = runCliIfRequested(args);
        if (cliRc == -2)
            return runSelfTest();
        if (cliRc >= 0)
            return cliRc;

        version (Windows)
        {
            import core.sys.windows.windows : DispatchMessageW, GetMessageW, MSG, TranslateMessage;

            auto ctrl = new PkgPublishApp();
            ctrl.dui.init((ref UiBuilder ui) @trusted => ctrl.buildRoot(ui));
            auto host = new Win32AppHost(&ctrl.dui);
            if (!host.create("DevCentr PkgPublish", 1120, 740, false))
                return 1;
            ctrl.hostHwnd = cast(void*) host.hwnd;
            MSG msg;
            while (GetMessageW(&msg, null, 0, 0) > 0)
            {
                TranslateMessage(&msg);
                DispatchMessageW(&msg);
            }
            return cast(int) msg.wParam;
        }
        else
        {
            return runSelfTest();
        }
    }
}
