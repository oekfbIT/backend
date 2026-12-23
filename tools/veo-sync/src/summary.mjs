import fs from "node:fs/promises";
import { createWriteStream } from "node:fs";
import os from "node:os";
import path from "node:path";
import { Readable } from "node:stream";
import { pipeline } from "node:stream/promises";
import { config } from "./config.mjs";
import { backend } from "./backend.mjs";
import { upload } from "./media.mjs";

const sleep = (ms) => new Promise(resolve => setTimeout(resolve, ms));
const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export async function createSummary(jobId, matchId) {
  if (!uuid.test(jobId ?? "") || !uuid.test(matchId ?? "")) throw new Error("Ungültiger Highlight-Auftrag");
  const directory = await fs.mkdtemp(path.join(os.tmpdir(), "oekfb-summary-"));
  const file = path.join(directory, "summary.mp4");
  try {
    console.log("Tor-Highlights werden zusammengestellt …");
    const deadline = Date.now() + 50 * 60 * 1000;
    while (Date.now() < deadline) {
      const response = await fetch(`${config.backendUrl}/veo-sync/jobs/${jobId}/summary-render`, {
        headers: { "X-Veo-Sync-Key": config.serviceKey() }, signal: AbortSignal.timeout(90_000),
      });
      if (response.status === 202) {
        await response.body?.cancel();
        console.log("Highlight-Video wird gerendert …");
        await sleep(15_000);
        continue;
      }
      if (!response.ok || !response.headers.get("content-type")?.includes("video/mp4") || !response.body) {
        await response.body?.cancel();
        throw new Error(`Highlight-Render fehlgeschlagen (HTTP ${response.status})`);
      }
      await pipeline(Readable.fromWeb(response.body), createWriteStream(file));
      console.log("Fertiges Highlight-Video wird auf das CDN hochgeladen …");
      const url = await upload(file, `matches/${matchId.toLowerCase()}/summary/${jobId.toLowerCase()}.mp4`, "video/mp4");
      // Publish only after the upload is complete, retrying a transient DB/API error.
      for (let attempt = 0; ; attempt++) {
        try { await backend.setSummary(jobId, url); break; }
        catch (error) { if (attempt === 2) throw error; await sleep(3000); }
      }
      console.log("✓ Highlight-Video auf dem CDN gespeichert und mit dem Spiel verknüpft");
      return;
    }
    throw new Error("Zeitlimit für das Highlight-Video erreicht");
  } finally {
    await fs.rm(directory, { recursive: true, force: true });
  }
}
