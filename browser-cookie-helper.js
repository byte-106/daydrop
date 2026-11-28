#!/usr/bin/env node
// Refresh a curl cookie jar by letting a real headless Firefox solve a
// JavaScript cookie challenge, then exporting the resulting cookies.
//
// Env (all optional):
//   WORK_DIR, PROFILE_DIR, COOKIE_JAR, UA_FILE
//   COOKIE_NAME          cookie to wait for (default: cf_clearance)
//   COOKIE_HOST_PATTERN  SQL LIKE pattern for moz_cookies.host
//
// Usage: browser-cookie-helper.js <target-url>
const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawn, execFileSync } = require('child_process');

const TARGET = process.argv[2];
if (!TARGET) {
  console.error('usage: browser-cookie-helper.js <target-url>');
  process.exit(2);
}

const DIR = process.env.WORK_DIR || path.resolve(__dirname);
const PROFILE = process.env.PROFILE_DIR || path.join(DIR, '.firefox-profile');
const JAR = process.env.COOKIE_JAR || path.join(DIR, 'cookies.txt');
const UA_FILE = process.env.UA_FILE || path.join(DIR, 'ua.txt');
const COOKIE_NAME = process.env.COOKIE_NAME || 'cf_clearance';

let hostPattern = process.env.COOKIE_HOST_PATTERN;
if (!hostPattern) {
  try {
    hostPattern = '%' + new URL(TARGET).hostname.replace(/^www\./, '') + '%';
  } catch (_) {
    hostPattern = '%';
  }
}

const FIREFOX = fs.existsSync('/usr/bin/firefox') ? '/usr/bin/firefox' : 'firefox';
const SQLITE = fs.existsSync('/usr/bin/sqlite3') ? '/usr/bin/sqlite3' : 'sqlite3';
const SLEEP = fs.existsSync('/usr/bin/sleep') ? '/usr/bin/sleep' : 'sleep';
const PKILL = fs.existsSync('/usr/bin/pkill') ? '/usr/bin/pkill' : 'pkill';
const sqlQuote = (s) => String(s).replace(/'/g, "''");

fs.mkdirSync(PROFILE, { recursive: true });

function userAgent() {
  const out = execFileSync(FIREFOX, ['--version'], { encoding: 'utf8' });
  const major = (out.match(/(\d+)\./) || [])[1] || '161';
  return `Mozilla/5.0 (X11; Linux x86_64; rv:${major}.0) Gecko/20100101 Firefox/${major}.0`;
}

function queryCookies(db) {
  try {
    const out = execFileSync(SQLITE, [
      db,
      `select host,path,expiry/1000,isSecure,name,value from moz_cookies where host like '${sqlQuote(hostPattern)}';`,
    ], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] });
    return out.trim().split('\n').filter(Boolean).map((line) => line.split('|'));
  } catch (_) {
    return [];
  }
}

function snapshot(tempDir, tag) {
  const target = path.join(tempDir, `cookies-${tag}.sqlite`);
  for (const suffix of ['', '-wal', '-shm']) {
    const src = PROFILE + '/cookies.sqlite' + suffix;
    const dst = target + suffix;
    try { fs.copyFileSync(src, dst); } catch (_) {}
  }
  return target;
}

function writeJar(rows) {
  const lines = ['# Netscape HTTP Cookie File'];
  for (const [host, cookiePath, expiry, secure, name, value] of rows) {
    lines.push([host, 'TRUE', cookiePath, secure === '1' ? 'TRUE' : 'FALSE', expiry, name, value].join('\t'));
  }
  fs.writeFileSync(JAR, lines.join('\n') + '\n', { mode: 0o600 });
}

const tempDir = fs.mkdtempSync(path.join(os.tmpdir(), 'bcd-ff-'));
let firefox = null;

function stopFirefox() {
  if (!firefox || firefox.exitCode !== null) return;
  try { firefox.kill('SIGTERM'); } catch (_) {}
  const deadline = Date.now() + 5000;
  while (firefox.exitCode === null && Date.now() < deadline) {
    execFileSync(SLEEP, ['0.2']);
  }
  if (firefox.exitCode === null) {
    try { firefox.kill('SIGKILL'); } catch (_) {}
  }
}

(async () => {
  try { execFileSync(PKILL, ['-f', `firefox.*${PROFILE}`], { stdio: 'ignore' }); } catch (_) {}

  firefox = spawn(FIREFOX, [
    '--headless',
    '--profile', PROFILE,
    '--new-window', TARGET,
  ], {
    env: { ...process.env, MOZ_HEADLESS: '1' },
    stdio: 'ignore',
    detached: false,
  });

  const deadline = Date.now() + 90000;
  let found = false;
  while (Date.now() < deadline) {
    const rows = queryCookies(snapshot(tempDir, 'poll'));
    if (rows.some((r) => r[4] === COOKIE_NAME)) { found = true; break; }
    execFileSync(SLEEP, ['2']);
  }

  stopFirefox();
  if (!found) {
    console.error(`Firefox did not obtain a ${COOKIE_NAME} cookie`);
    process.exit(1);
  }

  const rows = queryCookies(PROFILE + '/cookies.sqlite');
  if (!rows.some((r) => r[4] === COOKIE_NAME)) {
    console.error(`${COOKIE_NAME} missing after Firefox exit`);
    process.exit(1);
  }

  writeJar(rows);
  fs.writeFileSync(UA_FILE, userAgent() + '\n');
  console.log('cookie jar refreshed');
})().catch((e) => {
  console.error(e.message || e);
  stopFirefox();
  process.exit(1);
}).finally(() => {
  try { fs.rmSync(tempDir, { recursive: true, force: true }); } catch (_) {}
});
