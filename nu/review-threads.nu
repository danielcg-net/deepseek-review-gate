# Deterministic lifecycle for actionable machine-review threads.

const MARKER_PREFIX = '<!-- deepseek-review-gate:fingerprint='
const MARKER_SUFFIX = ' -->'
const GRAPHQL_URL = 'https://api.github.com/graphql'
const UNSPECIFIED_RULE = 'unspecified-review-rule'

use review-proof.nu [read-review-binding, apply-guarded-thread-plan]

def github-headers [] {
  [
    Authorization $'Bearer ($env.GH_TOKEN)'
    Accept application/vnd.github+json
    X-GitHub-Api-Version '2022-11-28'
    User-Agent curl/8.9
  ]
}

def fail [message: string] {
  error make { msg: $message }
}

def finding-fingerprint [finding: record] {
  {
    severity: $finding.severity
    path: $finding.path
    line: $finding.line
    rule: $finding.rule
    message: $finding.message
  } | to json | hash sha256
}

# Parses the strict provider response. Invalid output is an error, never a
# harmless empty review: a required machine gate must fail closed.
def normalize-machine-review-json [review: string] {
  let trimmed = $review | str trim
  if (($trimmed =~ '(?is)^```json\s') and ($trimmed =~ '(?is)\s```$')) {
    $trimmed | str replace -r '(?is)^```json\s*' '' | str replace -r '\s*```$' ''
  } else {
    $trimmed
  }
}

export def parse-machine-findings [review: string] {
  let normalized_review = normalize-machine-review-json $review
  # A new error inside catch would retain Nu's raw JSON parser context.
  let decoded = try { { value: ($normalized_review | from json --strict) } } catch { null }
  if $decoded == null { fail 'Machine review must be a JSON object with a findings array.' }
  let parsed = $decoded.value
  if not (($parsed | describe) | str starts-with 'record') { fail 'Machine review must be a JSON object with a findings array.' }
  let findings = $parsed.findings?
  if $findings == null { fail 'Machine review JSON is missing findings.' }
  let findings_type = $findings | describe
  if not (($findings_type | str starts-with 'list') or ($findings_type | str starts-with 'table')) { fail 'Machine review findings must be an array.' }

  let normalized = $findings | each {|finding|
    let severity = $finding.severity? | default '' | into string | str lowercase
    let path = $finding.path? | default '' | into string | str trim
    let line = try { $finding.line? | into int } catch { 0 }
    # A missing label must not discard an otherwise actionable finding.
    let raw_rule = $finding.rule? | default '' | into string | str trim
    let rule = if ($raw_rule | is-empty) { $UNSPECIFIED_RULE } else { $raw_rule }
    let message = $finding.message? | default '' | into string | str trim
    if $severity not-in ['critical', 'warning', 'suggestion'] { fail 'Machine finding severity must be critical, warning, or suggestion.' }
    if ($path | is-empty) { fail 'Machine finding path must not be empty.' }
    if $line < 1 { fail 'Machine finding line must be a positive changed-file line.' }
    if ($message | is-empty) { fail 'Machine finding message must not be empty.' }
    let base = { severity: $severity, path: $path, line: $line, rule: $rule, message: $message }
    $base | insert fingerprint (finding-fingerprint $base)
  }
  let fingerprints = $normalized | get fingerprint
  if (($fingerprints | uniq | length) != ($fingerprints | length)) { fail 'Machine review emitted duplicate findings.' }
  $normalized
}

export def parse-active-fingerprints [serialized: string] {
  let parsed = try { $serialized | from json } catch { fail 'active-fingerprints must be a JSON array.' }
  if not (($parsed | describe) | str starts-with 'list') { fail 'active-fingerprints must be a JSON array.' }
  $parsed | each {|fingerprint|
    let fingerprint = $fingerprint | into string
    if not ($fingerprint =~ '^[a-f0-9]{64}$') { fail 'active-fingerprints contains an invalid fingerprint.' }
    $fingerprint
  }
}

# Serialize fingerprints as a single JSON line suitable for GitHub's GITHUB_OUTPUT file.
export def serialize-active-fingerprints [fingerprints: list<string>] {
  $fingerprints | to json --raw
}

def split-repo [repo: string] {
  let parts = $repo | split row '/'
  if (($parts | length) != 2) { fail 'repo must be owner/name.' }
  { owner: ($parts | get 0), name: ($parts | get 1) }
}

export def parse-graphql-response [response: any] {
  # `http post --full` returns `{ status, headers, body }`; allow direct payloads
  # as well so the boundary is testable without a network call.
  let status = $response.status?
  if $status != null and ($status < 200 or $status >= 300) {
    fail $'GitHub GraphQL request failed with HTTP status ($status).'
  }
  let body = $response.body? | default $response
  let payload = if (($body | describe) | str starts-with 'string') {
    try { $body | from json } catch { fail 'GitHub GraphQL returned a non-JSON response body.' }
  } else { $body }
  if ($payload.errors? | is-not-empty) { fail $'GitHub GraphQL returned errors: ($payload.errors | to json)' }
  let data = $payload.data?
  if $data == null { fail $'GitHub GraphQL response has no data: ($payload | to json)' }
  $data
}

def graphql [query: string, variables: record] {
  let response = try {
    http post -e -f -t application/json -H (github-headers) $GRAPHQL_URL { query: $query, variables: $variables }
  } catch {|err| fail $'GitHub GraphQL request failed: ($err.msg? | default $err)' }
  parse-graphql-response $response
}

export def machine-reviewer-matches [actual: string, configured: string] {
  if $configured in ['github-actions', 'github-actions[bot]'] {
    $actual in ['github-actions', 'github-actions[bot]']
  } else {
    $actual == $configured
  }
}

def thread-fingerprint [thread: record, reviewer_login: string] {
  let root = $thread.comments.nodes? | default [] | first | default {}
  if not (machine-reviewer-matches ($root.author.login? | default '') $reviewer_login) { return null }
  let body = $root.body? | default ''
  if not ($body | str contains $MARKER_PREFIX) { return null }
  let fingerprint = ($body | split row $MARKER_PREFIX | last | split row $MARKER_SUFFIX | first | str trim)
  if not ($fingerprint =~ '^[a-f0-9]{64}$') { return null }
  $fingerprint
}

# Materialize every page before callers can perform any reconciliation writes.
# The injected fetcher keeps pagination/error handling testable without GitHub.
export def collect-review-threads [fetch_page: closure] {
  mut cursor: any = null
  mut seen_cursors = []
  mut threads = []
  loop {
    let page = do $fetch_page $cursor
    let nodes = $page.nodes?
    let nodes_type = $nodes | describe
    if not (($nodes_type | str starts-with 'list') or ($nodes_type | str starts-with 'table')) {
      fail 'GitHub review-thread page must contain a nodes array.'
    }
    if (($page.pageInfo.hasNextPage? | describe) != 'bool') {
      fail 'GitHub review-thread page is missing valid pageInfo.'
    }
    for thread in $nodes {
      if (($thread.id? | describe) != 'string') or ($thread.id | is-empty) or (($thread.isResolved? | describe) != 'bool') {
        fail 'GitHub review-thread page contains an invalid thread.'
      }
      if $thread.id in ($threads | get id) { fail 'GitHub returned a duplicate review thread; retry reconciliation.' }
      $threads = $threads | append $thread
    }
    if not $page.pageInfo.hasNextPage { break }
    let next_cursor = $page.pageInfo.endCursor?
    if (($next_cursor | describe) != 'string') or ($next_cursor | str trim | is-empty) {
      fail 'GitHub review-thread pagination is missing an advancing cursor.'
    }
    if ($next_cursor in $seen_cursors) or ($nodes | is-empty) {
      fail 'GitHub review-thread pagination did not advance.'
    }
    $seen_cursors = $seen_cursors | append $next_cursor
    $cursor = $next_cursor
  }
  $threads
}

export def annotate-review-threads [threads: list<record>, reviewer_login: string] {
  $threads | each {|thread| $thread | insert fingerprint (thread-fingerprint $thread $reviewer_login) }
}

export def plan-thread-reconciliation [threads: list<record>, active: list<string>, findings: list<record>] {
  let owned_open = $threads | where { (not $in.isResolved) and ($in.fingerprint != null) }
  let existing = $owned_open | get fingerprint
  {
    create: ($findings | where { $in.fingerprint not-in $existing })
    resolve: ($owned_open | where { $in.fingerprint not-in $active } | get id)
  }
}

def owned-review-threads [repo: string, pr_number: int, reviewer_login: string] {
  let parts = split-repo $repo
  # Only the root comment determines ownership; replies never confer ownership.
  let query = 'query($owner: String!, $name: String!, $number: Int!, $after: String) { repository(owner: $owner, name: $name) { pullRequest(number: $number) { reviewThreads(first: 100, after: $after) { nodes { id isResolved comments(first: 1) { nodes { author { login } body } } } pageInfo { hasNextPage endCursor } } } } }'
  let threads = collect-review-threads {|cursor|
    graphql $query { owner: $parts.owner, name: $parts.name, number: $pr_number, after: $cursor } | get repository.pullRequest.reviewThreads
  }
  annotate-review-threads $threads $reviewer_login
}

def finding-body [finding: record] {
  [
    $'### DeepSeek review — ($finding.severity)'
    ''
    $'**Rule:** ($finding.rule)'
    ''
    $finding.message
    ''
    $'($MARKER_PREFIX)($finding.fingerprint)($MARKER_SUFFIX)'
  ] | str join "\n"
}

def create-review-thread [repo: string, pr_number: int, head_sha: string, finding: record] {
  let url = $'https://api.github.com/repos/($repo)/pulls/($pr_number)/comments'
  let status = try {
    http post -e -f --redirect-mode manual -t application/json -H (github-headers) $url {
      body: (finding-body $finding)
      commit_id: $head_sha
      path: $finding.path
      line: $finding.line
      side: 'RIGHT'
    } | get status
  } catch { null }
  if $status == null or $status < 200 or $status >= 300 {
    fail $'Creating machine review thread failed with HTTP status ($status | default "unavailable").'
  }
}

def resolve-thread [thread_id: string] {
  let mutation = 'mutation($threadId: ID!) { resolveReviewThread(input: {threadId: $threadId}) { thread { id isResolved } } }'
  let result = graphql $mutation { threadId: $thread_id }
  if not ($result.resolveReviewThread.thread.isResolved) { fail $'GitHub did not resolve machine review thread ($thread_id).' }
}

# Creates a real inline GitHub review thread for each new actionable finding,
# then resolves only this action's stale unresolved threads. Human threads and
# threads created by a different bot are never touched.
export def reconcile-machine-review-threads [
  repo: string,
  pr_number: int,
  active_fingerprints: list<string>,
  findings?: list<record>,
  --reviewer-login: string = 'github-actions[bot]'
  --resolve-stale
  --expected-binding: any
] {
  let threads = owned-review-threads $repo $pr_number $reviewer_login
  let plan = plan-thread-reconciliation $threads $active_fingerprints ($findings | default [])
  let head = try { http get -H (github-headers) $'https://api.github.com/repos/($repo)/pulls/($pr_number)' } catch {|err| fail $'Reading pull request head failed: ($err.msg? | default $err)' }
  let head_sha = $head.head.sha? | default ''
  if ($head_sha | is-empty) { fail 'GitHub pull request response has no head SHA.' }
  let guard = {|| if $expected_binding != null { read-review-binding $expected_binding | ignore } }
  let expected_head = if $expected_binding == null { $head_sha } else { $expected_binding.head }
  apply-guarded-thread-plan $plan $guard {|finding| create-review-thread $repo $pr_number $expected_head $finding } {|id| resolve-thread $id } --resolve-stale=$resolve_stale
}
