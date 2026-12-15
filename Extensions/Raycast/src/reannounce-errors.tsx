import { Toast, getPreferenceValues, showHUD, showToast } from "@raycast/api";
import {
  PurePTPreferences,
  RedactedReannounceResult,
  runPurePTCLI,
} from "./purept-cli.js";

export default async function ReannounceErrorsCommand() {
  const prefs = getPreferenceValues<PurePTPreferences>();
  await showToast({ style: Toast.Style.Animated, title: "Re-announcing errored torrents..." });
  try {
    const result = await runPurePTCLI<RedactedReannounceResult>("reannounce", ["--errors"], {
      cliPath: prefs.cliPath,
      server: prefs.defaultServer,
    });
    await showHUD(
      `PurePT (${result.serverName}): Re-announced ${result.reannouncedIDs.length}, skipped ${result.skippedCooldown.length} on cooldown`
    );
  } catch (err) {
    await showToast({
      style: Toast.Style.Failure,
      title: "Re-announce failed",
      message: err instanceof Error ? err.message : String(err),
    });
  }
}
