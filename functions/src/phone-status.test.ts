import { test } from 'node:test';
import assert from 'node:assert/strict';
import { pingAllowed, pingOverdue, PING_COOLDOWN_MS, PING_DEADLINE_MS } from './phone-status.js';
test('provider acceptance is not completion; exact deadline and late completion', () => {
  assert.equal(pingOverdue(PING_DEADLINE_MS, PING_DEADLINE_MS - 1, false), false);
  assert.equal(pingOverdue(PING_DEADLINE_MS, PING_DEADLINE_MS, false), true);
  assert.equal(pingOverdue(PING_DEADLINE_MS, PING_DEADLINE_MS + 1, true), false);
});
test('at most two dispatch attempts per hour per phone including manual requests', () => {
  assert.equal(pingAllowed(1, PING_COOLDOWN_MS), false);
  assert.equal(pingAllowed(1, PING_COOLDOWN_MS + 1), true);
});
