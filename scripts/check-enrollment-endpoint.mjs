import { readFileSync } from 'node:fs';
import assert from 'node:assert/strict';
import { initializeApp, deleteApp } from 'firebase/app';
import { connectAuthEmulator, getAuth, GoogleAuthProvider, signInWithCredential } from 'firebase/auth';

// Infrastructure preflight, before timed stories. Like the existing missing-
// document Firestore read, this pays emulator SDK cold-start cost without
// creating any plan, relationship, patient profile, or medication event.
// It also exercises the real callable's unauthenticated/unlinked rejection.
const state = JSON.parse(readFileSync(process.env.MEDINAG_E2E_STATE_FILE, 'utf8'));
const endpoint = `http://127.0.0.1:5001/${state.firebase.projectId}/us-central1/prepareFollowedSchedule`;
const invoke = async token => {
  const response = await fetch(endpoint, {
    method: 'POST', headers: { 'Content-Type': 'application/json', ...(token ? { Authorization: `Bearer ${token}` } : {}) },
    body: JSON.stringify({ data: {} }), signal: AbortSignal.timeout(30_000)
  });
  if (!response.headers.get('content-type')?.includes('application/json')) {
    throw new Error(`Enrollment endpoint infrastructure failed (HTTP ${response.status}); inspect Functions emulator startup logs.`);
  }
  return response.json();
};
assert.equal((await invoke()).error?.status, 'UNAUTHENTICATED');
const app = initializeApp(state.firebase, 'enrollment-endpoint-preflight');
try {
  const auth = getAuth(app);
  connectAuthEmulator(auth, `http://${state.emulators.authHost}`, { disableWarnings: true });
  const { user } = await signInWithCredential(auth, GoogleAuthProvider.credential(state.patient.googleIdToken));
  assert.equal((await invoke(await user.getIdToken())).error?.status, 'FAILED_PRECONDITION');
  console.log('Real enrollment endpoint rejected unauthenticated and unlinked requests; no story data created.');
} finally { await deleteApp(app); }
