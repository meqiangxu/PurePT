/// <reference types="@raycast/api">

/* 🚧 🚧 🚧
 * This file is auto-generated from the extension's manifest.
 * Do not modify manually. Instead, update the `package.json` file.
 * 🚧 🚧 🚧 */

/* eslint-disable @typescript-eslint/ban-types */

type ExtensionPreferences = {
  /** purept CLI Path - Optional path to the purept CLI binary (defaults to PurePT.app/Contents/Helpers/purept or PATH). */
  "cliPath"?: string,
  /** Default Server - Optional server profile name or UUID to target by default. */
  "defaultServer"?: string
}

/** Preferences accessible in all the extension's commands */
declare type Preferences = ExtensionPreferences

declare namespace Preferences {
  /** Preferences accessible in the `status` command */
  export type Status = ExtensionPreferences & {}
  /** Preferences accessible in the `errors` command */
  export type Errors = ExtensionPreferences & {}
  /** Preferences accessible in the `toggle-turtle` command */
  export type ToggleTurtle = ExtensionPreferences & {}
  /** Preferences accessible in the `reannounce-errors` command */
  export type ReannounceErrors = ExtensionPreferences & {}
  /** Preferences accessible in the `add-torrent` command */
  export type AddTorrent = ExtensionPreferences & {}
}

declare namespace Arguments {
  /** Arguments passed to the `status` command */
  export type Status = {}
  /** Arguments passed to the `errors` command */
  export type Errors = {}
  /** Arguments passed to the `toggle-turtle` command */
  export type ToggleTurtle = {}
  /** Arguments passed to the `reannounce-errors` command */
  export type ReannounceErrors = {}
  /** Arguments passed to the `add-torrent` command */
  export type AddTorrent = {}
}

