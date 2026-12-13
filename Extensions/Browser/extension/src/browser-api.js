/**
 * Cross-browser WebExtension API shim (Chrome `chrome.*` & Safari/Firefox `browser.*`).
 * Supports dependency injection in unit tests.
 */

export function getBrowserApi(overrideApi = null) {
  if (overrideApi) {
    return overrideApi;
  }
  if (typeof globalThis.browser !== "undefined" && globalThis.browser?.runtime) {
    return globalThis.browser;
  }
  if (typeof globalThis.chrome !== "undefined" && globalThis.chrome?.runtime) {
    return globalThis.chrome;
  }
  return null;
}

export function isPromiseNamespace(api) {
  return Boolean(api && typeof globalThis.browser !== "undefined" && api === globalThis.browser);
}

export async function sendRuntimeMessage(payload, apiOverride = null) {
  const api = getBrowserApi(apiOverride);
  if (!api?.runtime?.sendMessage) {
    return { ok: false, message: "Extension runtime unavailable" };
  }

  if (isPromiseNamespace(api)) {
    try {
      const response = await api.runtime.sendMessage(payload);
      return response || { ok: false, message: "No response" };
    } catch (error) {
      return { ok: false, message: error?.message || String(error) };
    }
  }

  return new Promise((resolve) => {
    let settled = false;
    const finish = (value) => {
      if (settled) {
        return;
      }
      settled = true;
      resolve(value);
    };

    try {
      const maybePromise = api.runtime.sendMessage(payload, (response) => {
        if (api.runtime?.lastError) {
          finish({
            ok: false,
            message: api.runtime.lastError.message || "WebExtension API error",
          });
          return;
        }
        finish(response || { ok: false, message: "No response" });
      });
      if (maybePromise && typeof maybePromise.then === "function") {
        maybePromise.then(
          (response) => finish(response || { ok: false, message: "No response" }),
          (error) => finish({ ok: false, message: error?.message || String(error) })
        );
      }
    } catch (error) {
      finish({ ok: false, message: error?.message || String(error) });
    }
  });
}

async function callContextMenuMethod(api, methodName, ...args) {
  if (!api?.contextMenus?.[methodName]) {
    return;
  }

  if (isPromiseNamespace(api)) {
    try {
      await api.contextMenus[methodName](...args);
    } catch {
      // Ignore contextMenus errors
    }
    return;
  }

  await new Promise((resolve) => {
    let settled = false;
    const finish = () => {
      if (settled) {
        return;
      }
      settled = true;
      resolve();
    };

    try {
      const maybePromise = api.contextMenus[methodName](...args, () => {
        void api.runtime?.lastError;
        finish();
      });
      if (maybePromise && typeof maybePromise.then === "function") {
        maybePromise.then(finish, finish);
      }
    } catch {
      finish();
    }
  });
}

export async function createContextMenu(props, apiOverride = null) {
  const api = getBrowserApi(apiOverride);
  await callContextMenuMethod(api, "create", props);
}

export async function removeAllContextMenus(apiOverride = null) {
  const api = getBrowserApi(apiOverride);
  await callContextMenuMethod(api, "removeAll");
}

export function promisifyChromeCall(fn, ...args) {
  return new Promise((resolve, reject) => {
    const api = getBrowserApi();
    try {
      const maybePromise = fn(...args, (result) => {
        const lastError = api?.runtime?.lastError;
        if (lastError) {
          reject(new Error(lastError.message || "WebExtension API error"));
          return;
        }
        resolve(result);
      });
      if (maybePromise && typeof maybePromise.then === "function") {
        maybePromise.then(resolve, reject);
      }
    } catch (error) {
      reject(error);
    }
  });
}
