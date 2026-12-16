import { execFile } from "node:child_process";
import { accessSync, constants } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { redactSensitiveText } from "./redactor.js";

const DEFAULT_CLI_CANDIDATES = [
  "/Applications/PurePT.app/Contents/Helpers/purept",
  join(homedir(), "Applications/PurePT.app/Contents/Helpers/purept"),
  "/opt/homebrew/bin/purept",
  "/usr/local/bin/purept",
];

function defaultIsExecutable(path) {
  try {
    accessSync(path, constants.X_OK);
    return true;
  } catch {
    return false;
  }
}

/**
 * Resolves the `purept` CLI binary path without invoking a shell.
 * @param {string | undefined} configuredPath
 * @param {{ isExecutable?: (p: string) => boolean, candidates?: string[] }} [deps]
 * @returns {string}
 */
export function resolvePurePTCLIPath(configuredPath, deps = {}) {
  const isExecutable = deps.isExecutable ?? defaultIsExecutable;
  const trimmed = String(configuredPath ?? "").trim();
  if (trimmed) {
    return trimmed;
  }
  const candidates = deps.candidates ?? DEFAULT_CLI_CANDIDATES;
  for (const candidate of candidates) {
    if (isExecutable(candidate)) {
      return candidate;
    }
  }
  return "purept";
}

/**
 * Builds an argv array for `purept` subcommands (never shell-interpolated).
 * @param {string} subcommand
 * @param {string[]} [subArgs]
 * @param {{ server?: string, json?: boolean }} [options]
 * @returns {string[]}
 */
export function buildCLIArgs(subcommand, subArgs = [], options = {}) {
  const args = [subcommand, ...subArgs];
  const server = String(options.server ?? "").trim();
  if (server) {
    args.push("--server", server);
  }
  if (options.json !== false) {
    args.push("--json");
  }
  return args;
}

function redactParsedJSON(value) {
  if (typeof value === "string") {
    return redactSensitiveText(value);
  }
  if (Array.isArray(value)) {
    return value.map(redactParsedJSON);
  }
  if (value !== null && typeof value === "object") {
    const out = {};
    for (const [k, v] of Object.entries(value)) {
      out[redactSensitiveText(k)] = redactParsedJSON(v);
    }
    return out;
  }
  return value;
}

/**
 * Executes the `purept` CLI via `execFile` (no shell) and parses redacted JSON output.
 * @param {string} subcommand
 * @param {string[]} [subArgs]
 * @param {{ cliPath?: string, server?: string, execFileImpl?: typeof execFile }} [options]
 * @returns {Promise<any>}
 */
export function runPurePTCLI(subcommand, subArgs = [], options = {}) {
  const binPath = resolvePurePTCLIPath(options.cliPath);
  const args = buildCLIArgs(subcommand, subArgs, { server: options.server, json: true });
  const execFn = options.execFileImpl ?? execFile;

  return new Promise((resolve, reject) => {
    execFn(binPath, args, { timeout: 15000, maxBuffer: 4 * 1024 * 1024 }, (err, stdout, stderr) => {
      if (err) {
        const rawErr = String(stderr || err.message || "PurePT CLI command failed").trim();
        let message = rawErr;
        try {
          const parsedErr = JSON.parse(rawErr);
          if (parsedErr && typeof parsedErr.error === "string") {
            message = parsedErr.error;
          }
        } catch {
          // Keep raw stderr when non-JSON
        }
        reject(new Error(redactSensitiveText(message)));
        return;
      }

      const rawOut = String(stdout ?? "").trim();
      if (!rawOut) {
        resolve({});
        return;
      }
      try {
        resolve(redactParsedJSON(JSON.parse(rawOut)));
      } catch {
        reject(new Error(`Invalid JSON from purept CLI: ${redactSensitiveText(rawOut)}`));
      }
    });
  });
}

/**
 * Formats byte/s throughput cleanly for Raycast list items.
 * @param {number} bytesPerSecond
 * @returns {string}
 */
export function formatSpeed(bytesPerSecond) {
  const value = Math.max(0, Number(bytesPerSecond) || 0);
  if (value < 1024) return `${Math.round(value)} B/s`;
  if (value < 1024 * 1024) return `${(value / 1024).toFixed(1)} KB/s`;
  if (value < 1024 * 1024 * 1024) return `${(value / (1024 * 1024)).toFixed(1)} MB/s`;
  return `${(value / (1024 * 1024 * 1024)).toFixed(2)} GB/s`;
}
