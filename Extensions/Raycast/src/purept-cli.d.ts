export interface PurePTPreferences {
  cliPath?: string;
  defaultServer?: string;
}

export interface WidgetHitAndRunTimer {
  id: string;
  torrentName: string;
  trackerHost?: string;
  remainingSeconds: number;
  progress: number;
  remainingSummary: string;
}

export interface RedactedStatusReport {
  serverID: string;
  serverName: string;
  engine: string;
  isPTSafe: boolean;
  unsafeProtocols: string[];
  isTurtleModeEnabled: boolean;
  altSpeedDownKBps: number;
  altSpeedUpKBps: number;
  uploadSpeedBytesPerSecond: number;
  downloadSpeedBytesPerSecond: number;
  activeTorrentCount: number;
  seedingTorrentCount: number;
  pausedTorrentCount: number;
  totalTorrentCount: number;
  errorTorrentCount: number;
  protectedHitAndRunCount: number;
  topHitAndRunTimers: WidgetHitAndRunTimer[];
}

export interface RedactedTorrentErrorDiagnosis {
  torrentID: string;
  torrentName: string;
  trackerHosts: string[];
  redactedErrorMessage: string;
  matchedEntryID?: string;
  category?: string;
  title?: string;
  explanation?: string;
  recommendedAction?: string;
}

export interface RedactedErrorDiagnosisReport {
  serverID: string;
  serverName: string;
  errorCount: number;
  diagnoses: RedactedTorrentErrorDiagnosis[];
}

export interface RedactedTurtleModeResult {
  serverID: string;
  serverName: string;
  isEnabled: boolean;
  altSpeedDownKBps: number;
  altSpeedUpKBps: number;
}

export interface RedactedReannounceResult {
  serverID: string;
  serverName: string;
  reannouncedIDs: string[];
  skippedCooldown: Array<{ torrentID: string; retryAfterSeconds: number }>;
  missingIDs: string[];
  truncatedCount: number;
}

export interface RedactedAddTorrentResult {
  serverID: string;
  serverName: string;
  torrentID?: string;
  torrentName: string;
  isDuplicate: boolean;
  paused: boolean;
  ptSafeModeVerified: boolean;
}

export function resolvePurePTCLIPath(configuredPath?: string): string;
export function buildCLIArgs(
  subcommand: string,
  subArgs?: string[],
  options?: { server?: string; json?: boolean }
): string[];
export function runPurePTCLI<T = unknown>(
  subcommand: string,
  subArgs?: string[],
  options?: { cliPath?: string; server?: string }
): Promise<T>;
export function formatSpeed(bytesPerSecond: number): string;
