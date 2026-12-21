import assert from 'node:assert/strict';
import { execFile, execFileSync } from 'node:child_process';
import { cpSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { createHash } from 'node:crypto';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { delimiter, dirname, join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { promisify } from 'node:util';

const [nu, script] = process.argv.slice(2);
const directory = mkdtempSync(join(tmpdir(), 'action-recovery-'));
const actionPath = join(directory, 'action');
const repo = join(directory, 'source');
const eventPath = join(directory, 'event.json');
const outputPath = join(directory, 'output');
const repository = 'example/review';
const pr = 42;
const privateBody = 'SYNTHETIC_PRIVATE_PROVIDER_BODY';
const privateDiff = 'SYNTHETIC_PRIVATE_DIFF';
const infistarToken = 'synthetic-infistar-token';
const directToken = 'synthetic-direct-token';
const githubToken = 'synthetic-github-token';
const finding = { severity: 'warning', path: 'example.js', line: 1, rule: 'fixture-finding', message: 'Check fixture input.' };

function git(...args) {
  return execFileSync('git', ['-C', repo, ...args], { encoding: 'utf8' });
}

function replaceFixtureEndpoint(file, source, destination) {
  const path = join(actionPath, 'nu', file);
  const text = readFileSync(path, 'utf8');
  assert.ok(text.includes(source), source);
  writeFileSync(path, text.replaceAll(source, destination));
}

function completion(content) {
  return { choices: [{ finish_reason: 'stop', message: { content } }] };
}

let scenario;
let observed;
let head;
let base;
const server = createServer(async (request, response) => {
  const reply = (status, body) => {
    response.writeHead(status, { 'content-type': 'application/json; charset=utf-8' });
    response.end(JSON.stringify(body));
  };
  const path = new URL(request.url, 'http://localhost').pathname;
  const chunks = [];
  for await (const chunk of request) chunks.push(chunk);
  const body = chunks.length ? JSON.parse(Buffer.concat(chunks)) : null;
  const auth = request.headers.authorization;
  if (path === '/infistar/chat/completions' || path === '/deepseek/chat/completions') {
    assert.equal(request.method, 'POST');
    const primary = path.startsWith('/infistar/');
    const provider = primary ? 'infistar' : 'deepseek';
    observed.providers.push(provider);
    assert.equal(auth, 'Bearer ' + (primary ? infistarToken : directToken));
    assert.equal(body.model, primary ? 'synthetic-model' : 'deepseek-v4-pro');
    assert.equal(body.stream, false);
    assert.ok(body.messages.some(message => message.content.includes('+' + privateDiff)));
    if (primary) {
      observed.messages = body.messages;
      if (scenario.primary === 'credit') return reply(402, { error: { message: privateBody } });
      if (scenario.primary === 'invalid') return reply(200, completion(privateBody));
    } else {
      assert.deepEqual(body.messages, observed.messages);
      if (scenario.invalidDirect) return reply(200, completion(privateBody));
    }
    return reply(200, completion(JSON.stringify({ findings: [finding] })));
  }
  assert.equal(auth, 'Bearer ' + githubToken);
  if (path === '/github/graphql') {
    const data = { repository: { pullRequest: { reviewThreads: { nodes: [], pageInfo: { hasNextPage: false } } } } };
    return reply(scenario.graphqlError ? 503 : 200, { data });
  }
  if (path.startsWith('/github/repos/' + repository + '/compare/')) {
    assert.equal(path, '/github/repos/' + repository + '/compare/' + base + '...' + head);
    return reply(200, { merge_base_commit: { sha: base }, base_commit: { sha: base } });
  }
  if (path === '/github/repos/' + repository + '/pulls/' + pr + '/comments') {
    assert.equal(request.method, 'POST');
    observed.publications.push(body);
    return reply(scenario.publicationError ? 422 : 201, {});
  }
  if (path === '/github/repos/' + repository + '/pulls/' + pr) {
    observed.bindingReads++;
    const drifted = scenario.proofError && observed.bindingReads === 6;
    return reply(200, {
      number: pr, state: 'open', locked: false,
      head: { sha: drifted ? base : head, repo: { full_name: repository } },
      base: { sha: base, repo: { full_name: repository } },
    });
  }
  reply(404, {});
});

try {
  mkdirSync(actionPath);
  mkdirSync(repo);
  cpSync('nu', join(actionPath, 'nu'), { recursive: true });
  git('init', '-q');
  git('config', 'user.name', 'Fixture');
  git('config', 'user.email', 'fixture@example.invalid');
  writeFileSync(join(repo, 'example.js'), 'old fixture\n');
  git('add', 'example.js');
  git('-c', 'commit.gpgsign=false', 'commit', '-qm', 'base');
  base = git('rev-parse', 'HEAD').trim();
  writeFileSync(join(repo, 'example.js'), privateDiff + '\n');
  git('-c', 'commit.gpgsign=false', 'commit', '-qam', 'head');
  head = git('rev-parse', 'HEAD').trim();
  const diff = git('diff', '--no-ext-diff', '--no-textconv', '--find-renames=50%', '--full-index',
    '--submodule=short', '--ignore-submodules=none', '--src-prefix=a/', '--dst-prefix=b/', base, head, '--');
  const diffHash = createHash('sha256').update(diff).digest('hex');
  writeFileSync(eventPath, JSON.stringify({ pull_request: { number: pr } }));

  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  const origin = 'http://127.0.0.1:' + server.address().port;
  // Route the copied modules to local fixtures. The YAML step, child review
  // command, provider request, diff extraction and proof run as shipped.
  replaceFixtureEndpoint('provider-route.nu', 'https://infistar.cc/v1', origin + '/infistar');
  replaceFixtureEndpoint('provider-route.nu', 'https://api.deepseek.com/chat/completions', origin + '/deepseek/chat/completions');
  replaceFixtureEndpoint('review-proof.nu', 'https://api.github.com', origin + '/github');
  replaceFixtureEndpoint('review-proof.nu', 'https://github.com/($binding.repository).git', pathToFileURL(repo).href);
  replaceFixtureEndpoint('review-threads.nu', 'https://api.github.com', origin + '/github');

  const env = {
    PATH: dirname(nu) + delimiter + process.env.PATH,
    NO_PROXY: '127.0.0.1',
    GITHUB_ACTIONS: 'true',
    GITHUB_ACTION_PATH: actionPath,
    GITHUB_EVENT_NAME: 'pull_request',
    GITHUB_EVENT_PATH: eventPath,
    GITHUB_OUTPUT: outputPath,
    REPO_INPUT: repository,
    EXPECTED_HEAD_SHA_INPUT: head,
    EXPECTED_BASE_SHA_INPUT: base,
    PROVIDER_INPUT: 'infistar',
    INFISTAR_TOKEN_INPUT: infistarToken,
    INFISTAR_MODEL_INPUT: 'synthetic-model',
    INFISTAR_BASE_URL_INPUT: origin + '/infistar',
    GH_TOKEN_INPUT: githubToken,
    BASE_URL_INPUT: origin + '/unused-direct-override',
    MODEL_INPUT: 'unused-model-override',
    REQUEST_TIMEOUT_INPUT: '1sec',
    MAX_LENGTH_INPUT: '0',
    RECONCILE_ONLY_INPUT: 'false',
    RECONCILE_THREADS_INPUT: 'true',
    INCLUDE_PATTERNS_INPUT: '',
    EXCLUDE_PATTERNS_INPUT: '',
    SYS_PROMPT_INPUT: '',
    USER_PROMPT_INPUT: '',
    TEMPERATURE_INPUT: '',
    WATCH_MENTION: '',
  };
  for (scenario of [
    { primary: 'credit', providers: ['infistar', 'deepseek'], selected: 'deepseek', writes: 1, success: true },
    { primary: 'invalid', providers: ['infistar', 'deepseek'], selected: 'deepseek', writes: 1, success: true },
    { primary: 'credit', providers: ['infistar', 'deepseek'], invalidDirect: true, writes: 0, error: 'Machine review rejected via deepseek' },
    { primary: 'valid', providers: ['infistar'], selected: 'infistar', writes: 1, success: true },
    { primary: 'valid', providers: ['infistar'], publicationError: true, writes: 1, error: 'Creating machine review thread failed with HTTP status 422' },
    { primary: 'valid', providers: ['infistar'], graphqlError: true, writes: 0, error: 'GitHub GraphQL request failed with HTTP status 503' },
    { primary: 'credit', providers: ['infistar', 'deepseek'], proofError: true, writes: 1, error: 'Immutable review pull request identity changed' },
    { primary: 'credit', providers: ['infistar'], optOut: true, writes: 0, error: 'Review response rejected via infistar' },
  ]) {
    observed = { providers: [], publications: [], bindingReads: 0 };
    writeFileSync(outputPath, '');
    const result = await promisify(execFile)(nu, ['-n', script], {
      env: {
        ...process.env, ...env,
        INFISTAR_RECOVERY_INPUT: scenario.optOut ? 'false' : 'true',
        CHAT_TOKEN_INPUT: scenario.optOut ? '' : directToken,
      },
      timeout: 10000,
    }).then(output => ({ code: 0, ...output }), error => error);
    const logs = result.stdout + result.stderr;
    assert.deepEqual(observed.providers, scenario.providers, logs);
    assert.equal(observed.publications.length, scenario.writes, logs);
    for (const privateValue of [infistarToken, directToken, githubToken, privateBody, privateDiff]) {
      assert.ok(!logs.includes(privateValue), 'Private fixture value appeared in action logs.');
    }
    if (scenario.primary === 'credit') assert.match(logs, /"http_status":402/);
    const output = readFileSync(outputPath, 'utf8');
    if (scenario.success) {
      assert.equal(result.code, 0, logs);
      assert.ok(logs.includes('Received valid review response via ' + scenario.selected), logs);
      const lines = output.trimEnd().split('\n');
      assert.equal(lines.length, 2, output);
      const fingerprints = JSON.parse(lines[0].replace(/^finding-fingerprints=/, ''));
      const evidence = JSON.parse(lines[1].replace(/^review-evidence=/, ''));
      assert.equal(fingerprints.length, 1);
      assert.match(fingerprints[0], /^[a-f0-9]{64}$/);
      assert.deepEqual(evidence, {
        repository, pr, head, base, mergeBase: base, version: 1,
        sourceDiffSha256: diffHash, diffSha256: diffHash, includePatterns: '', excludePatterns: '',
        outcome: 'reviewed', complete: true,
      });
      const publication = observed.publications[0];
      assert.equal(publication.commit_id, head);
      assert.equal(publication.path, finding.path);
      assert.equal(publication.line, finding.line);
      assert.ok(publication.body.includes('fingerprint=' + fingerprints[0]));
    } else {
      assert.ok(Number.isInteger(result.code) && result.code !== 0, logs);
      assert.ok(logs.includes(scenario.error), logs);
      assert.equal(output, '');
    }
  }
} finally {
  server.closeAllConnections();
  server.close();
  rmSync(directory, { recursive: true, force: true });
}
