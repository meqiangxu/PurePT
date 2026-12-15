import { Action, ActionPanel, Color, Icon, List, getPreferenceValues, open } from "@raycast/api";
import { useEffect, useState } from "react";
import {
  PurePTPreferences,
  RedactedErrorDiagnosisReport,
  runPurePTCLI,
} from "./purept-cli.js";
import { buildErrorsURL } from "./purept-url.js";

export default function ErrorsCommand() {
  const prefs = getPreferenceValues<PurePTPreferences>();
  const [report, setReport] = useState<RedactedErrorDiagnosisReport | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [isLoading, setIsLoading] = useState(true);

  async function refresh() {
    setIsLoading(true);
    setError(null);
    try {
      const data = await runPurePTCLI<RedactedErrorDiagnosisReport>("errors", [], {
        cliPath: prefs.cliPath,
        server: prefs.defaultServer,
      });
      setReport(data);
    } catch (err) {
      setError(err instanceof Error ? err.message : String(err));
    } finally {
      setIsLoading(false);
    }
  }

  useEffect(() => {
    void refresh();
  }, []);

  return (
    <List isLoading={isLoading} navigationTitle="PurePT Tracker Errors">
      {error ? (
        <List.EmptyView
          icon={{ source: Icon.ExclamationMark, tintColor: Color.Red }}
          title="Could Not Load Errors"
          description={error}
        />
      ) : report && report.diagnoses.length === 0 ? (
        <List.EmptyView
          icon={{ source: Icon.CheckCircle, tintColor: Color.Green }}
          title="No Errored Torrents"
          description={`All torrents on ${report.serverName} are healthy.`}
        />
      ) : (
        report?.diagnoses.map((item) => (
          <List.Item
            key={item.torrentID}
            icon={{ source: Icon.Warning, tintColor: Color.Red }}
            title={item.torrentName}
            subtitle={item.title ?? item.redactedErrorMessage}
            accessories={[{ text: item.trackerHosts[0] ?? "" }]}
            actions={
              <ActionPanel>
                <Action
                  title="Open Errors in PurePT"
                  onAction={() => void open(buildErrorsURL())}
                />
                <Action title="Refresh" icon={Icon.ArrowClockwise} onAction={() => void refresh()} />
              </ActionPanel>
            }
          />
        ))
      )}
    </List>
  );
}
