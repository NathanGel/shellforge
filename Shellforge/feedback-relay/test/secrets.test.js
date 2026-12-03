import { test } from "node:test";
import assert from "node:assert/strict";
import { SECRET_PATTERNS, looksLikeSecret } from "../src/secrets.js";

test("has the eleven regex patterns (JWTs are a separate linear pass)", () => {
  assert.equal(SECRET_PATTERNS.length, 11);
});

test("GitHub tokens", () => {
  assert.equal(looksLikeSecret("ghp_" + "a1B2".repeat(9)), true);
  assert.equal(looksLikeSecret("ghp_short"), false);
});

test("fine-grained GitHub tokens", () => {
  assert.equal(looksLikeSecret("github_pat_" + "A".repeat(22)), true);
  assert.equal(looksLikeSecret("github_pat_short"), false);
});

test("GitHub refresh tokens", () => {
  assert.equal(looksLikeSecret("ghr_" + "a1B2".repeat(9)), true);
});

test("AWS access key ids, long-lived and temporary", () => {
  assert.equal(looksLikeSecret("key AKIA" + "0123456789ABCDEF"), true);
  assert.equal(looksLikeSecret("key ASIA" + "0123456789ABCDEF"), true);
  assert.equal(looksLikeSecret("AKIA0123"), false);
});

test("private keys", () => {
  assert.equal(looksLikeSecret("-----BEGIN RSA PRIVATE KEY-----"), true);
  assert.equal(looksLikeSecret("-----BEGIN PUBLIC KEY-----"), false);
});

test("Slack tokens", () => {
  assert.equal(looksLikeSecret("xoxb-1234567890-abc"), true);
  assert.equal(looksLikeSecret("xoxb-123"), false);
});

test("sk- keys, but not task- words", () => {
  assert.equal(looksLikeSecret("sk-" + "a".repeat(20)), true);
  assert.equal(looksLikeSecret("task-" + "a".repeat(20)), false);
});

test("xAI (Grok) keys", () => {
  assert.equal(looksLikeSecret("xai-" + "Ab1".repeat(10)), true);
  assert.equal(looksLikeSecret("xai-short"), false);
});

test("GitLab personal access tokens", () => {
  assert.equal(looksLikeSecret("glpat-" + "aB3_".repeat(5)), true);
  assert.equal(looksLikeSecret("glpat-short"), false);
});

test("Google (Gemini) API keys", () => {
  assert.equal(looksLikeSecret("AIza" + "Sy0123456789abcdefghijklmnopqrstuv"[0] + "x".repeat(34)), true);
  assert.equal(looksLikeSecret("AIza" + "x".repeat(10)), false);
});

test("Atlassian (Jira) API tokens", () => {
  assert.equal(looksLikeSecret("ATATT3xFfGF0" + "a1B2".repeat(6)), true);
  assert.equal(looksLikeSecret("ATATT"), false);
});

test("passwords in URLs, but not plain URLs", () => {
  assert.equal(looksLikeSecret("git clone https://someone:hunter2token@git.example.com/x.git"), true);
  assert.equal(looksLikeSecret("https://someone@git.example.com/x.git"), false);
  assert.equal(looksLikeSecret("https://example.com:8443/path@x"), false);
  assert.equal(looksLikeSecret("see https://example.com/a:b@c"), false);
});

test("JWTs", () => {
  const part = "abcdefgh12";
  assert.equal(looksLikeSecret(`eyJ${part}.${part}.${part}`), true);
  assert.equal(looksLikeSecret(`eyJ${part}.${part}`), false);
});

test("plain text is fine", () => {
  assert.equal(looksLikeSecret("ok"), false);
});

test("JWT boundaries", () => {
  const part = "abcdefgh12";
  assert.equal(looksLikeSecret(`x-eyJ${part}.${part}.${part}`), true);
  assert.equal(looksLikeSecret(`xeyJ${part}.${part}.${part}`), false);
  assert.equal(looksLikeSecret(`_eyJ${part}.${part}.${part}`), false);
  assert.equal(looksLikeSecret(`eyJ${part}.abc.${part}`), false);
});

// A regression here shows up as a test-runner timeout, not a timing assertion.
test("adversarial input stays linear", () => {
  assert.equal(looksLikeSecret("eyJ-".repeat(1000)), false);
  assert.equal(looksLikeSecret("eyJ" + "a".repeat(3990)), false);
  assert.equal(looksLikeSecret("://" + "a".repeat(3990)), false);
  assert.equal(looksLikeSecret("://a:".repeat(1000)), false);
  assert.equal(looksLikeSecret("a-".repeat(2000)), false);
  assert.equal(looksLikeSecret("sk-" + "a-".repeat(1998)), true);
  const long = "a".repeat(1300);
  assert.equal(looksLikeSecret(`eyJ${long}.${long}.${long}`), true);
});
