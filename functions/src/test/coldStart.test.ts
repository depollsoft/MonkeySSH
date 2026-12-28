import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import path from "node:path";
import { test } from "node:test";

// Runs in its own process, so that what the other tests import cannot hide or
// cause a module load.
const probe = `
  const index = require(process.argv[1]);
  console.log(JSON.stringify({
    firestoreModules: Object.keys(require.cache).filter((file) =>
      /[\\\\/]@google-cloud[\\\\/]firestore[\\\\/]/.test(file)).length,
    registerPushDevice: index.registerPushDevice.__endpoint,
    pushNotify: index.pushNotify.__endpoint,
  }));
`;

interface Endpoint {
  maxInstances?: number;
  region?: string[];
  serviceAccountEmail?: string;
}

interface ProbeResult {
  firestoreModules: number;
  registerPushDevice: Endpoint;
  pushNotify: Endpoint;
}

test("the entry point loads no Firestore and keeps its global options", () => {
  const loaded = JSON.parse(
    execFileSync(
      process.execPath,
      ["-e", probe, path.join(__dirname, "..", "index.js")],
      {
        encoding: "utf8",
        env: { ...process.env, GCLOUD_PROJECT: "monkeyssh" },
      },
    ),
  ) as ProbeResult;

  // The "firebase-functions" root loads every trigger provider, Firestore and
  // gRPC included, which more than doubles the import part of a cold start.
  assert.equal(loaded.firestoreModules, 0);

  // maxInstances is the ceiling on cost and abuse, so check that
  // setGlobalOptions still reaches both functions.
  const limits = ({ maxInstances, region, serviceAccountEmail }: Endpoint) => ({
    maxInstances,
    region,
    serviceAccountEmail,
  });
  const shared = {
    region: ["us-central1"],
    serviceAccountEmail: "push-functions@monkeyssh.iam.gserviceaccount.com",
  };
  assert.deepEqual(limits(loaded.pushNotify), { maxInstances: 10, ...shared });
  assert.deepEqual(limits(loaded.registerPushDevice), {
    maxInstances: 5,
    ...shared,
  });
});
