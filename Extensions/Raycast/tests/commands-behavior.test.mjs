import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { createRequire } from "node:module";
import { dirname, join } from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";

import * as pureptCli from "../src/purept-cli.js";
import * as pureptUrl from "../src/purept-url.js";
import * as redactor from "../src/redactor.js";

const require = createRequire(import.meta.url);
let ts = null;
try {
  ts = require("typescript");
} catch {
  if (process.env.PUREPT_REQUIRE_TYPESCRIPT === "1") {
    throw new Error(
      "typescript is required when PUREPT_REQUIRE_TYPESCRIPT=1; " +
        "run 'npm ci --prefix Extensions/Raycast'",
    );
  }
}
const tsSkipOption = ts
  ? {}
  : {
      skip: "typescript not installed; run 'npm ci --prefix Extensions/Raycast'",
    };

const __dirname = dirname(fileURLToPath(import.meta.url));
const RAYCAST_ROOT = join(__dirname, "..");

function createReactHarness() {
  const states = [];
  const refs = [];
  const effects = [];
  let stateCursor = 0;
  let refCursor = 0;
  let effectCursor = 0;

  const React = {
    Fragment: Symbol.for("react.fragment"),
    createElement(type, props, ...children) {
      return {
        type,
        props: props ?? {},
        children: children
          .flat(Infinity)
          .filter((c) => c != null && c !== false),
      };
    },
    useState(initial) {
      const idx = stateCursor;
      stateCursor += 1;
      if (!(idx in states)) {
        states[idx] = typeof initial === "function" ? initial() : initial;
      }
      const setState = (next) => {
        states[idx] = typeof next === "function" ? next(states[idx]) : next;
      };
      return [states[idx], setState];
    },
    useRef(initial) {
      const idx = refCursor;
      refCursor += 1;
      if (!(idx in refs)) {
        refs[idx] = { current: initial };
      }
      return refs[idx];
    },
    useEffect(fn) {
      const idx = effectCursor;
      effectCursor += 1;
      if (!(idx in effects)) {
        effects[idx] = fn;
      }
    },
  };

  function render(Component) {
    stateCursor = 0;
    refCursor = 0;
    effectCursor = 0;
    return Component();
  }

  async function flushEffectsAndMicrotasks() {
    for (const fn of effects.splice(0, effects.length)) {
      fn?.();
    }
    for (let i = 0; i < 8; i += 1) {
      await new Promise((resolve) => setImmediate(resolve));
    }
  }

  return { React, render, flushEffectsAndMicrotasks };
}

function createRaycastMock({ prefs = {}, onOpen, onToast, onHUD } = {}) {
  const makeTag = (name) => {
    const fn = Object.assign(
      (props, ...children) => ({ type: name, props: props ?? {}, children }),
      { __name: name },
    );
    return fn;
  };
  const List = Object.assign(makeTag("List"), {
    EmptyView: makeTag("List.EmptyView"),
    Section: makeTag("List.Section"),
    Item: Object.assign(makeTag("List.Item"), {
      Detail: Object.assign(makeTag("List.Item.Detail"), {
        Metadata: Object.assign(makeTag("List.Item.Detail.Metadata"), {
          Label: makeTag("List.Item.Detail.Metadata.Label"),
        }),
      }),
    }),
  });
  const Action = Object.assign(makeTag("Action"), {
    SubmitForm: makeTag("Action.SubmitForm"),
    CopyToClipboard: makeTag("Action.CopyToClipboard"),
  });
  const Form = Object.assign(makeTag("Form"), {
    TextField: makeTag("Form.TextField"),
    Checkbox: makeTag("Form.Checkbox"),
  });

  return {
    Action,
    ActionPanel: makeTag("ActionPanel"),
    Color: {
      Green: "green",
      Red: "red",
      Orange: "orange",
      SecondaryText: "secondary",
    },
    Form,
    Icon: {
      AppWindow: "app-window",
      ArrowClockwise: "arrow-clockwise",
      ArrowUpCircle: "arrow-up-circle",
      CheckCircle: "check-circle",
      Clock: "clock",
      ExclamationMark: "exclamation",
      Gear: "gear",
      Plus: "plus",
      Tray: "tray",
      Warning: "warning",
    },
    List,
    Toast: { Style: { Animated: "animated", Failure: "failure" } },
    getPreferenceValues: () => prefs,
    open: async (url) => onOpen?.(url),
    openExtensionPreferences: async () => onOpen?.("raycast://preferences"),
    showToast: async (toast) => onToast?.(toast),
    showHUD: async (msg) => onHUD?.(msg),
  };
}

function loadTSXCommand(relPath, { react, raycast, cliOverride = {} }) {
  const source = readFileSync(join(RAYCAST_ROOT, relPath), "utf8");
  const { outputText } = ts.transpileModule(source, {
    fileName: relPath,
    compilerOptions: {
      module: ts.ModuleKind.CommonJS,
      target: ts.ScriptTarget.ES2022,
      jsx: ts.JsxEmit.React,
      esModuleInterop: true,
    },
  });
  const mod = { exports: {} };
  const fakeRequire = (specifier) => {
    if (specifier === "react") {
      return react;
    }
    if (specifier === "@raycast/api") {
      return raycast;
    }
    if (specifier === "@raycast/utils") {
      return {
        showFailureToast: async (error, options = {}) =>
          raycast.showToast({
            style: raycast.Toast.Style.Failure,
            title: options.title ?? "Error",
            message: error instanceof Error ? error.message : String(error),
          }),
        usePromise(fn, args = []) {
          const [data, setData] = react.useState(undefined);
          const [error, setError] = react.useState(undefined);
          const [isLoading, setIsLoading] = react.useState(true);
          const run = () => {
            setIsLoading(true);
            setError(undefined);
            Promise.resolve()
              .then(() => fn(...args))
              .then(
                (result) => {
                  setData(result);
                  setIsLoading(false);
                },
                (err) => {
                  setError(err instanceof Error ? err : new Error(String(err)));
                  setIsLoading(false);
                },
              );
          };
          react.useEffect(() => {
            run();
          }, args);
          return { data, error, isLoading, revalidate: run };
        },
      };
    }
    if (specifier === "./purept-cli.js") {
      return { ...pureptCli, ...cliOverride };
    }
    if (specifier === "./purept-url.js") {
      return pureptUrl;
    }
    if (specifier === "./redactor.js") {
      return redactor;
    }
    throw new Error(`Unexpected import in ${relPath}: ${specifier}`);
  };
  const fn = new Function("React", "require", "module", "exports", outputText);
  fn(react, fakeRequire, mod, mod.exports);
  return mod.exports.default;
}

function findNodes(node, predicate, results = []) {
  if (!node || typeof node !== "object") {
    return results;
  }
  if (Array.isArray(node)) {
    for (const item of node) {
      findNodes(item, predicate, results);
    }
    return results;
  }
  if (predicate(node)) {
    results.push(node);
  }
  if (node.children) {
    findNodes(node.children, predicate, results);
  }
  if (node.props?.actions) {
    findNodes(node.props.actions, predicate, results);
  }
  if (node.props?.detail) {
    findNodes(node.props.detail, predicate, results);
  }
  return results;
}

test(
  "ToggleTurtleCommand and ReannounceErrorsCommand handle success HUD and redacted failure toasts",
  tsSkipOption,
  async () => {
    const toasts = [];
    const huds = [];
    const harness = createReactHarness();
    const raycast = createRaycastMock({
      prefs: { cliPath: "/custom/purept", defaultServer: "Alpha" },
      onToast: (t) => toasts.push(t),
      onHUD: (m) => huds.push(m),
    });

    const ToggleTurtle = loadTSXCommand("src/toggle-turtle.tsx", {
      react: harness.React,
      raycast,
      cliOverride: {
        runPurePTCLI: async (cmd, args, opts) => {
          assert.equal(cmd, "turtle");
          assert.deepEqual(args, ["toggle"]);
          assert.equal(opts.server, "Alpha");
          return {
            serverName: "Alpha",
            isEnabled: true,
            altSpeedDownKBps: 100,
            altSpeedUpKBps: 50,
          };
        },
      },
    });
    await ToggleTurtle();
    assert.equal(toasts[0].style, "animated");
    assert.match(huds[0], /Turtle Mode Enabled/);

    const ToggleTurtleFail = loadTSXCommand("src/toggle-turtle.tsx", {
      react: harness.React,
      raycast,
      cliOverride: {
        runPurePTCLI: async () => {
          throw new Error("RPC failed passkey=turtleleak1");
        },
      },
    });
    await ToggleTurtleFail();
    assert.equal(toasts.at(-1).style, "failure");
    assert.ok(!toasts.at(-1).message.includes("turtleleak1"));

    const Reannounce = loadTSXCommand("src/reannounce-errors.tsx", {
      react: harness.React,
      raycast,
      cliOverride: {
        runPurePTCLI: async (cmd, args) => {
          assert.equal(cmd, "reannounce");
          assert.deepEqual(args, ["--errors"]);
          return {
            serverName: "Alpha",
            reannouncedIDs: ["id1"],
            skippedCooldown: [],
            truncatedCount: 2,
          };
        },
      },
    });
    await Reannounce();
    assert.match(huds.at(-1), /2 truncated/);

    const ReannounceFail = loadTSXCommand("src/reannounce-errors.tsx", {
      react: harness.React,
      raycast,
      cliOverride: {
        runPurePTCLI: async () => {
          throw new Error("Timeout sid=reannleak2");
        },
      },
    });
    await ReannounceFail();
    assert.equal(toasts.at(-1).style, "failure");
    assert.ok(!toasts.at(-1).message.includes("reannleak2"));
  },
);

test(
  "StatusCommand renders unsafe warning, H&R timers, and redacted error EmptyView",
  tsSkipOption,
  async () => {
    const opened = [];
    const harness = createReactHarness();
    const raycast = createRaycastMock({
      onOpen: (u) => opened.push(u),
    });
    const Status = loadTSXCommand("src/status.tsx", {
      react: harness.React,
      raycast,
      cliOverride: {
        runPurePTCLI: async () => ({
          serverName: "Seedbox",
          engine: "transmission",
          uploadSpeedBytesPerSecond: 2048,
          downloadSpeedBytesPerSecond: 4096,
          isPTSafe: false,
          unsafeProtocols: ["DHT", "PEX"],
          isTurtleModeEnabled: true,
          activeTorrentCount: 2,
          seedingTorrentCount: 1,
          pausedTorrentCount: 0,
          errorTorrentCount: 1,
          protectedHitAndRunCount: 1,
          topHitAndRunTimers: [
            {
              id: "h1",
              torrentName: "Linux.ISO",
              trackerHost: "tracker.example.org",
              remainingSummary: "2h left",
            },
          ],
        }),
      },
    });

    harness.render(Status);
    await harness.flushEffectsAndMicrotasks();
    const tree = harness.render(Status);
    assert.equal(tree.props.navigationTitle, undefined);
    assert.ok(typeof tree.props.searchBarPlaceholder === "string");
    const items = findNodes(tree, (n) => n.type === raycast.List.Item);
    assert.ok(items.some((i) => i.props.title === "PT Safe Mode Warning"));
    assert.ok(items.some((i) => i.props.title === "Linux.ISO"));
    const allActions = findNodes(tree, (n) => n.type === raycast.Action);
    for (const action of allActions) {
      assert.ok(
        action.props.icon,
        `Missing icon on action ${action.props.title}`,
      );
    }
    const errorsAction = findNodes(
      tree,
      (n) =>
        n.type === raycast.Action && n.props.title === "Open Errors in PurePT",
    )[0];
    await errorsAction.props.onAction();
    assert.equal(opened[0], "purept://errors");

    // Error branch redacts secret
    const errHarness = createReactHarness();
    const StatusErr = loadTSXCommand("src/status.tsx", {
      react: errHarness.React,
      raycast,
      cliOverride: {
        runPurePTCLI: async () => {
          throw new Error("Bad host passkey=statusleak9");
        },
      },
    });
    errHarness.render(StatusErr);
    await errHarness.flushEffectsAndMicrotasks();
    const errTree = errHarness.render(StatusErr);
    const emptyViews = findNodes(
      errTree,
      (n) => n.type === raycast.List.EmptyView,
    );
    assert.equal(emptyViews.length, 1);
    assert.ok(!emptyViews[0].props.description.includes("statusleak9"));
    assert.ok(
      findNodes(
        errTree,
        (n) =>
          n.type === raycast.Action &&
          n.props.title === "Open Extension Preferences",
      ).length === 1,
    );
  },
);

test(
  "ErrorsCommand renders healthy EmptyView, diagnosis detail, and redacted failure",
  tsSkipOption,
  async () => {
    const raycast = createRaycastMock();
    const okHarness = createReactHarness();
    const ErrorsHealthy = loadTSXCommand("src/errors.tsx", {
      react: okHarness.React,
      raycast,
      cliOverride: {
        runPurePTCLI: async () => ({ serverName: "Seedbox", diagnoses: [] }),
      },
    });
    okHarness.render(ErrorsHealthy);
    await okHarness.flushEffectsAndMicrotasks();
    const okTree = okHarness.render(ErrorsHealthy);
    assert.equal(okTree.props.isShowingDetail, false);
    const healthyEmpty = findNodes(
      okTree,
      (n) => n.type === raycast.List.EmptyView,
    );
    assert.equal(healthyEmpty[0].props.title, "No Errored Torrents");

    const listHarness = createReactHarness();
    const ErrorsList = loadTSXCommand("src/errors.tsx", {
      react: listHarness.React,
      raycast,
      cliOverride: {
        runPurePTCLI: async () => ({
          serverName: "Seedbox",
          diagnoses: [
            {
              torrentID: "t1",
              torrentName: "Broken.ISO",
              category: "tracker",
              trackerHosts: ["tracker.example.org"],
              title: "Unregistered",
              redactedErrorMessage: "unregistered torrent",
            },
          ],
        }),
      },
    });
    listHarness.render(ErrorsList);
    await listHarness.flushEffectsAndMicrotasks();
    const listTree = listHarness.render(ErrorsList);
    assert.equal(listTree.props.navigationTitle, undefined);
    assert.ok(typeof listTree.props.searchBarPlaceholder === "string");
    assert.equal(listTree.props.isShowingDetail, true);
    const errorActions = findNodes(listTree, (n) => n.type === raycast.Action);
    for (const action of errorActions) {
      assert.ok(
        action.props.icon,
        `Missing icon on action ${action.props.title}`,
      );
    }
    const detail = findNodes(
      listTree,
      (n) => n.type === raycast.List.Item.Detail,
    );
    assert.equal(detail.length, 1);
    assert.match(detail[0].props.markdown, /Broken\.ISO/);

    // Error branch renders EmptyView and redacts sensitive tokens
    const errHarness = createReactHarness();
    const ErrorsFail = loadTSXCommand("src/errors.tsx", {
      react: errHarness.React,
      raycast,
      cliOverride: {
        runPurePTCLI: async () => {
          throw new Error("RPC error passkey=errleak7");
        },
      },
    });
    errHarness.render(ErrorsFail);
    await errHarness.flushEffectsAndMicrotasks();
    const errTree = errHarness.render(ErrorsFail);
    const errEmpty = findNodes(
      errTree,
      (n) => n.type === raycast.List.EmptyView,
    );
    assert.equal(errEmpty.length, 1);
    assert.equal(errEmpty[0].props.title, "Could Not Load Errors");
    assert.ok(!errEmpty[0].props.description.includes("errleak7"));
    assert.ok(
      findNodes(
        errTree,
        (n) =>
          n.type === raycast.Action &&
          n.props.title === "Open Extension Preferences",
      ).length === 1,
    );
  },
);

test(
  "AddTorrentCommand validates source, submits via CLI, handles local path deep link, and redacts errors",
  tsSkipOption,
  async () => {
    const toasts = [];
    const huds = [];
    const opened = [];
    const cliCalls = [];
    const harness = createReactHarness();
    const raycast = createRaycastMock({
      prefs: { defaultServer: "Seedbox" },
      onToast: (t) => toasts.push(t),
      onHUD: (m) => huds.push(m),
      onOpen: (u) => opened.push(u),
    });

    const AddTorrent = loadTSXCommand("src/add-torrent.tsx", {
      react: harness.React,
      raycast,
      cliOverride: {
        runPurePTCLI: async (cmd, args, opts) => {
          cliCalls.push({ cmd, args, opts });
          return {
            serverName: "Seedbox",
            torrentName: "Debian.ISO",
            isDuplicate: true,
            paused: true,
          };
        },
      },
    });

    // Empty submit shows failure toast without calling CLI
    let tree = harness.render(AddTorrent);
    assert.equal(tree.props.navigationTitle, undefined);
    const getSubmit = (t) =>
      findNodes(t, (n) => n.type === raycast.Action.SubmitForm)[0];
    await getSubmit(tree).props.onSubmit();
    assert.equal(toasts.at(-1).title, "Torrent source is required");
    assert.equal(cliCalls.length, 0);

    // Set local path -> deep-link action hidden
    const fields = findNodes(tree, (n) => n.type === raycast.Form.TextField);
    fields
      .find((f) => f.props.id === "source")
      .props.onChange("/tmp/local.torrent");
    fields.find((f) => f.props.id === "dir").props.onChange("/data/linux");
    fields.find((f) => f.props.id === "labels").props.onChange("Linux,ISO");
    const checkbox = findNodes(
      tree,
      (n) => n.type === raycast.Form.Checkbox,
    )[0];
    checkbox.props.onChange(true);

    tree = harness.render(AddTorrent);
    assert.equal(
      findNodes(
        tree,
        (n) =>
          n.type === raycast.Action && n.props.title === "Open in PurePT App",
      ).length,
      0,
    );
    await getSubmit(tree).props.onSubmit();
    await harness.flushEffectsAndMicrotasks();
    assert.equal(cliCalls.length, 1);
    assert.equal(cliCalls[0].cmd, "add");
    assert.ok(cliCalls[0].args.includes("--paused"));
    assert.match(huds.at(-1), /duplicate/);

    // Magnet source -> deep-link action visible and opens purept://add
    const magnet =
      "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567";
    findNodes(tree, (n) => n.type === raycast.Form.TextField)
      .find((f) => f.props.id === "source")
      .props.onChange(magnet);
    tree = harness.render(AddTorrent);
    const openAction = findNodes(
      tree,
      (n) =>
        n.type === raycast.Action && n.props.title === "Open in PurePT App",
    )[0];
    await openAction.props.onAction();
    await harness.flushEffectsAndMicrotasks();
    assert.ok(opened[0].startsWith("purept://add?"));

    // Invalid download dir surfaces redacted error toast on deep link
    findNodes(tree, (n) => n.type === raycast.Form.TextField)
      .find((f) => f.props.id === "dir")
      .props.onChange("relative/../passkey=dirleak5");
    tree = harness.render(AddTorrent);
    const badOpen = findNodes(
      tree,
      (n) =>
        n.type === raycast.Action && n.props.title === "Open in PurePT App",
    )[0];
    await badOpen.props.onAction();
    await harness.flushEffectsAndMicrotasks();
    assert.equal(toasts.at(-1).title, "Invalid deep-link parameters");
    assert.ok(!toasts.at(-1).message.includes("dirleak5"));

    // Submit failure shows failure toast with redacted message
    const failHarness = createReactHarness();
    const AddTorrentFail = loadTSXCommand("src/add-torrent.tsx", {
      react: failHarness.React,
      raycast,
      cliOverride: {
        runPurePTCLI: async () => {
          throw new Error("Daemon rejected passkey=addleak6");
        },
      },
    });
    let failTree = failHarness.render(AddTorrentFail);
    findNodes(failTree, (n) => n.type === raycast.Form.TextField)
      .find((f) => f.props.id === "source")
      .props.onChange(magnet);
    failTree = failHarness.render(AddTorrentFail);
    await getSubmit(failTree).props.onSubmit();
    await failHarness.flushEffectsAndMicrotasks();
    assert.equal(toasts.at(-1).style, "failure");
    assert.equal(toasts.at(-1).title, "Could not add torrent");
    assert.ok(!toasts.at(-1).message.includes("addleak6"));

    // Concurrent double-submit while first add is pending only invokes CLI once
    let resolvePending;
    let pendingCalls = 0;
    const pendingHarness = createReactHarness();
    const AddTorrentPending = loadTSXCommand("src/add-torrent.tsx", {
      react: pendingHarness.React,
      raycast,
      cliOverride: {
        runPurePTCLI: async () => {
          pendingCalls += 1;
          return new Promise((resolve) => {
            resolvePending = resolve;
          });
        },
      },
    });
    let pendingTree = pendingHarness.render(AddTorrentPending);
    findNodes(pendingTree, (n) => n.type === raycast.Form.TextField)
      .find((f) => f.props.id === "source")
      .props.onChange(magnet);
    pendingTree = pendingHarness.render(AddTorrentPending);
    const submitAction = getSubmit(pendingTree);
    submitAction.props.onSubmit();
    submitAction.props.onSubmit();
    await pendingHarness.flushEffectsAndMicrotasks();
    assert.equal(pendingCalls, 1);
    resolvePending({
      serverName: "Seedbox",
      torrentName: "Ubuntu.ISO",
      isDuplicate: false,
      paused: false,
    });
    await pendingHarness.flushEffectsAndMicrotasks();
    // Subsequent submission after completion is allowed again
    submitAction.props.onSubmit();
    await pendingHarness.flushEffectsAndMicrotasks();
    assert.equal(pendingCalls, 2);
    resolvePending({
      serverName: "Seedbox",
      torrentName: "Ubuntu.ISO",
      isDuplicate: true,
      paused: false,
    });
    await pendingHarness.flushEffectsAndMicrotasks();

    // open() failure on valid deep link shows "Could not open PurePT" toast
    const openFailToasts = [];
    const openFailHarness = createReactHarness();
    const openFailRaycast = createRaycastMock({
      onToast: (t) => openFailToasts.push(t),
      onOpen: async () => {
        throw new Error("No application found passkey=openleak1");
      },
    });
    const AddTorrentOpenFail = loadTSXCommand("src/add-torrent.tsx", {
      react: openFailHarness.React,
      raycast: openFailRaycast,
    });
    let openFailTree = openFailHarness.render(AddTorrentOpenFail);
    findNodes(openFailTree, (n) => n.type === openFailRaycast.Form.TextField)
      .find((f) => f.props.id === "source")
      .props.onChange(magnet);
    openFailTree = openFailHarness.render(AddTorrentOpenFail);
    const openFailAction = findNodes(
      openFailTree,
      (n) =>
        n.type === openFailRaycast.Action &&
        n.props.title === "Open in PurePT App",
    )[0];
    await openFailAction.props.onAction();
    await openFailHarness.flushEffectsAndMicrotasks();
    assert.equal(openFailToasts.at(-1).title, "Could not open PurePT");
    assert.ok(!openFailToasts.at(-1).message.includes("openleak1"));
  },
);

test(
  "StatusCommand and ErrorsCommand handle open() failures with redacted failure toasts",
  tsSkipOption,
  async () => {
    const statusToasts = [];
    const statusRaycast = createRaycastMock({
      onToast: (t) => statusToasts.push(t),
      onOpen: async () => {
        throw new Error("Scheme not registered PHPSESSID=statopen1");
      },
    });
    const statusHarness = createReactHarness();
    const Status = loadTSXCommand("src/status.tsx", {
      react: statusHarness.React,
      raycast: statusRaycast,
      cliOverride: {
        runPurePTCLI: async () => {
          throw new Error("Empty output from purept CLI 'status'");
        },
      },
    });
    statusHarness.render(Status);
    await statusHarness.flushEffectsAndMicrotasks();
    const statusTree = statusHarness.render(Status);
    const statusEmpty = findNodes(
      statusTree,
      (n) => n.type === statusRaycast.List.EmptyView,
    );
    assert.equal(statusEmpty.length, 1);
    assert.equal(statusEmpty[0].props.title, "Could Not Load PurePT Status");
    const statusOpenAction = findNodes(
      statusTree,
      (n) => n.type === statusRaycast.Action && n.props.title === "Open PurePT",
    )[0];
    await statusOpenAction.props.onAction();
    assert.equal(statusToasts.at(-1).style, "failure");
    assert.equal(statusToasts.at(-1).title, "Could not open PurePT");
    assert.ok(!statusToasts.at(-1).message.includes("statopen1"));

    const errorsToasts = [];
    const errorsRaycast = createRaycastMock({
      onToast: (t) => errorsToasts.push(t),
      onOpen: async () => {
        throw new Error("App missing connect.sid=erropen2");
      },
    });
    const errorsHarness = createReactHarness();
    const Errors = loadTSXCommand("src/errors.tsx", {
      react: errorsHarness.React,
      raycast: errorsRaycast,
      cliOverride: {
        runPurePTCLI: async () => {
          throw new Error("Unexpected output from purept CLI 'errors'");
        },
      },
    });
    errorsHarness.render(Errors);
    await errorsHarness.flushEffectsAndMicrotasks();
    const errorsTree = errorsHarness.render(Errors);
    const errorsEmpty = findNodes(
      errorsTree,
      (n) => n.type === errorsRaycast.List.EmptyView,
    );
    assert.equal(errorsEmpty.length, 1);
    assert.equal(errorsEmpty[0].props.title, "Could Not Load Errors");
    const errorsOpenAction = findNodes(
      errorsTree,
      (n) => n.type === errorsRaycast.Action && n.props.title === "Open PurePT",
    )[0];
    await errorsOpenAction.props.onAction();
    assert.equal(errorsToasts.at(-1).style, "failure");
    assert.equal(errorsToasts.at(-1).title, "Could not open PurePT");
    assert.ok(!errorsToasts.at(-1).message.includes("erropen2"));
  },
);
