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
