#!/usr/bin/env nu
# Author: hustcer
# Created: 2025/01/29 13:02:15
# TODO:
#  [√] DeepSeek code review for GitHub PRs
#  [√] DeepSeek code review for local commit changes
#  [√] Debug mode
#  [√] Output token usage info
#  [√] Perform CR for changes that either include or exclude specific files
#  [√] Support streaming output for local code review
#  [√] Support using custom patch command to get diff content
#  [ ] Add more action outputs
# Description: A script to do code review by DeepSeek
# REF:
#   - https://docs.github.com/en/rest/issues/comments
#   - https://docs.github.com/en/rest/pulls/pulls
# Env vars:
#  GITHUB_TOKEN: Your GitHub API token
#  CHAT_TOKEN: Your DeepSeek API token
#  BASE_URL: DeepSeek API base URL
#  SYSTEM_PROMPT: System prompt message
#  USER_PROMPT: User prompt message
# Usage:
#  - Local Repo Review: just cr
#  - Local Repo Review: just cr -f HEAD~1 --debug
#  - Local PR Review: just cr -r hustcer/deepseek-review -n 32

use std-rfc/kv *
use diff.nu [get-diff, apply-file-filters]
use review-proof.nu [expected-review-binding, fetch-immutable-review-source, read-review-binding, immutable-review-evidence]
use provider-response.nu [request-provider-review, request-infistar-with-recovery]
use provider-route.nu [direct-recovery-route, select-review-route, review-provider-payload]
use review-threads.nu [parse-machine-findings, reconcile-machine-review-threads, serialize-active-fingerprints]
use common.nu [
  ECODE, NO_TOKEN_TIP, hr-line, is-installed, windows?, mac?,
  compare-ver, compact-record, git-check, has-ref, GITHUB_API_BASE
]

const IGNORED_MESSAGES = {
  '-alive': true,                   # The server is alive
  'data: [DONE]': true,             # The end of the response
  ': OPENROUTER PROCESSING': true,  # OPENROUTER in PROCESSING message
}

# It takes longer to respond to requests made with unknown/rare user agents.
# When make http post pretend to be curl, it gets a response just as quickly as curl.
const HTTP_HEADERS = [User-Agent curl/8.9]

def submit-review-to-pr [
  repo: string,
  pr_number: string,
  review_body: string,
] {
  if ($repo | is-empty) or ($pr_number | is-empty) {
    print $'(ansi r)Repo or PR number is empty, cannot submit review.(ansi reset)'
    exit $ECODE.INVALID_PARAMETER
  }

  let review_url = $'($GITHUB_API_BASE)/repos/($repo)/pulls/($pr_number)/reviews'
  let headers = [
    Authorization $'Bearer ($env.GH_TOKEN)'
    Accept application/vnd.github+json
    X-GitHub-Api-Version '2022-11-28'
    ...$HTTP_HEADERS
  ]

  print $'Posting review to: (ansi g)($review_url)(ansi reset)'

  try {
    let response = http post -e -f -t application/json -H $headers $review_url {
      event: 'COMMENT'
      body: $review_body
    }

    let status = $response | get -o status | default 0

    if $status >= 200 and $status < 300 {
      print $'Review submitted successfully! HTTP (ansi g)($status)(ansi reset)'
    } else {
      print $'(ansi r)Failed to submit review. HTTP Status: ($status)(ansi reset)'
      let err_body = $response | get -o body | default ''
      if ($err_body | is-not-empty) {
        print $'(ansi r)Response body:(ansi reset)'
        print $err_body
      }
      exit $ECODE.SERVER_ERROR
    }
  } catch {|err|
    print $'(ansi r)Failed to submit review to PR — network or connection error:(ansi reset)'
    $err | table -e | print
    exit $ECODE.SERVER_ERROR
  }
}

def is-pr-locked [
  repo: string,
  pr_number: string,
] {
  let url = $'($GITHUB_API_BASE)/repos/($repo)/pulls/($pr_number)'
  let headers = [
    Authorization $'Bearer ($env.GH_TOKEN)'
    Accept application/vnd.github+json
    X-GitHub-Api-Version '2022-11-28'
    ...$HTTP_HEADERS
  ]

  try {
    let response = http get -H $headers $url
    ($response | get -o locked | default false)
  } catch {
    false
  }
}

const DEFAULT_OPTIONS = {
  MODEL: 'deepseek-v4-flash',
  BASE_URL: 'https://api.deepseek.com',
  USER_PROMPT: 'Please review the following code changes:',
  SYS_PROMPT: 'You are a professional code review assistant responsible for analyzing code changes in GitHub Pull Requests. Identify potential issues such as code style violations, logical errors, security vulnerabilities, and provide improvement suggestions. Clearly list the problems and recommendations in a concise manner.',
  # `http post` has no timeout of its own — an unresponsive or slow provider
  # hangs until the CI job's own timeout kills it with zero diagnostics. This
  # bounds the wait and turns that silent hang into a clear, timed failure.
  REQUEST_TIMEOUT: 15min,
}

# Discard parser errors as data so Nushell never prints private review excerpts.
def validate-machine-review [outcome: record] {
  if not $outcome.ok { return $outcome }
  let machine = try { { findings: (parse-machine-findings $outcome.review) } } catch { null }
  if $machine == null {
    return { ok: false, diagnostic: ($outcome.diagnostic | update stage 'machine_review') }
  }
  $outcome | insert findings $machine.findings
}

# Use DeepSeek AI to review code changes locally or in GitHub Actions
export def --env deepseek-review [
  token?: string,           # Your DeepSeek API token, fallback to CHAT_TOKEN env var
  --debug(-d),              # Debug mode
  --repo(-r): string,       # GitHub repo name, e.g. hustcer/deepseek-review, or local repo path / alias
  --output(-o): string,     # Output file path
  --pr-number(-n): string,  # GitHub PR number
  --gh-token(-k): string,   # Your GitHub token, fallback to GITHUB_TOKEN env var
  --diff-to(-t): string,    # Git diff ending commit SHA
  --diff-from(-f): string,  # Git diff starting commit SHA
  --patch-cmd(-c): string,  # The `git show` or `git diff` command to get the diff content, for local CR only
  --patch-file(-F): string,  # Location of the patch file to review, for local CR only
  --max-length(-l): int,    # Maximum length of the content for review, 0 means no limit.
  --model(-m): string,      # Model name, or read from CHAT_MODEL env var, `deepseek-v4-flash` by default
  --base-url(-b): string,   # DeepSeek API base URL, fallback to BASE_URL env var
  --chat-url(-U): string,   # DeepSeek Model chat full API URL, e.g. http://localhost:11535/api/chat
  --sys-prompt(-s): string  # Default to $DEFAULT_OPTIONS.SYS_PROMPT,
  --user-prompt(-u): string # Default to $DEFAULT_OPTIONS.USER_PROMPT,
  --include(-i): string,    # Comma separated file patterns to include in the code review
  --exclude(-x): string,    # Comma separated file patterns to exclude in the code review
  --temperature(-T): float, # Temperature for the model, between `0` and `2`, omitted and provider default is used when not set
  --comment: string,       # Additional comment text from a PR comment mention trigger
  --request-timeout(-R): duration, # Max time to wait for a single DeepSeek API response before failing; default 15min
  --provider: string = 'deepseek', # Provider selected by the trusted action configuration
  --infistar-recovery,
  --infistar-token: string = '',
  --infistar-model: string = '',
  --infistar-base-url: string = 'https://infistar.cc/v1',
  --expected-head-sha: string = '', # Opt-in immutable action review; both refs required
  --expected-base-sha: string = '',
]: nothing -> nothing {

  $env.config.table.mode = 'psql'
  let local_repo = $env.PWD
  let write_file = ($output | is-not-empty)
  let is_action = ($env.GITHUB_ACTIONS? == 'true')
  let fallback = if $infistar_recovery {
    if not $is_action or $provider != 'infistar' {
      error make { msg: 'InfiStar recovery requires an InfiStar machine review.' }
    }
    direct-recovery-route $token $infistar_token
  } else { null }
  let token = $token | default $env.CHAT_TOKEN?
  let repo = $repo | default $env.DEFAULT_GITHUB_REPO?
  let stream = if $is_action or $write_file { false } else { true }
  let model = $model | default $env.CHAT_MODEL? | default $DEFAULT_OPTIONS.MODEL
  let base_url = $base_url | default $env.BASE_URL? | default $DEFAULT_OPTIONS.BASE_URL
  let url = $chat_url | default $env.CHAT_URL? | default $'($base_url)/chat/completions'
  let route = select-review-route $provider { url: $url, model: $model, token: $token } {
    base_url: $infistar_base_url, model: $infistar_model, token: $infistar_token
  }
  let url = $route.url
  let model = $route.model
  let token = $route.token
  let CHAT_HEADER = { Authorization: $'Bearer ($token)' }
  let max_length = try { $max_length | default ($env.MAX_LENGTH? | default 0 | into int) } catch { 0 }
  # temperature is only set when explicitly specified via flag / TEMPERATURE env / config.yml,
  # otherwise the payload omits the field and the provider's default applies
  let temperature = try { $temperature | default $env.TEMPERATURE? | into float } catch { null }
  let configured_timeout = $request_timeout | default $DEFAULT_OPTIONS.REQUEST_TIMEOUT
  # Three requests and one pause must fit inside the consumer review job.
  let request_timeout = if $infistar_recovery and $configured_timeout > 5min { 5min } else { $configured_timeout }
  if $infistar_recovery and $request_timeout <= 0sec {
    error make { msg: 'InfiStar recovery requires a positive request timeout.' }
  }
  # Determine output mode
  let output_mode = if $is_action { 'action' } else if ($output | is-not-empty) { 'file' } else { 'console' }

  validate-temperature $temperature
  let setting = {
    repo: $repo,
    model: $model,
    chat_url: $url,
    include: $include,
    exclude: $exclude,
    diff_to: $diff_to,
    diff_from: $diff_from,
    patch_cmd: $patch_cmd,
    patch_file: $patch_file,
    pr_number: $pr_number,
    max_length: $max_length,
    local_repo: $local_repo,
    temperature: $temperature,
  }
  $env.GH_TOKEN = $gh_token | default $env.GITHUB_TOKEN?
  let binding = expected-review-binding ($repo | default '') ($pr_number | default '') $expected_head_sha $expected_base_sha
  if $binding != null and (not $is_action or $max_length != 0) {
    error make { msg: 'Immutable review requires action mode and max-length: 0.' }
  }
  if $provider == 'infistar' and not $is_action {
    error make { msg: 'InfiStar requires the GitHub Action review path.' }
  }
  if $binding != null and ($token | is-empty) {
    error make { msg: 'Immutable review requires a provider token.' }
  }

  if $binding == null and $is_action and ($pr_number | is-not-empty) and ($repo | is-not-empty) and (is-pr-locked $repo $pr_number) {
    print $'(ansi y)PR #($pr_number) is locked, skipping review.(ansi reset)'
    exit $ECODE.SUCCESS
  }

  validate-token $token --pr-number $pr_number --repo $repo
  let hint = if not $is_action and ($pr_number | is-empty) {
    $'🚀 Initiate the code review using ($provider) for local changes ...'
  } else {
    $'🚀 Initiate the code review using ($provider) for PR (ansi g)#($pr_number)(ansi reset) in (ansi g)($repo)(ansi reset) ...'
  }
  print $hint; print -n (char nl)
  if ($pr_number | is-empty) {
    print 'Current Settings:'; hr-line
    $setting | compact-record | reject -o repo | print; print -n (char nl)
  }

  let immutable_source = if $binding == null { null } else { fetch-immutable-review-source $binding }
  let content = if $immutable_source != null {
    apply-file-filters $immutable_source.content --include ($include | default '') --exclude ($exclude | default '')
  } else { (
    get-diff --pr-number $pr_number --repo $repo --diff-to $diff_to
             --diff-from $diff_from --include $include --exclude $exclude --patch-cmd $patch_cmd
             --patch-file $patch_file) }
  if $immutable_source != null and ($content | is-empty) {
    let reconcile = ($env.RECONCILE_THREADS_INPUT? | default 'true') == 'true'
    reconcile-machine-review-threads $repo ($pr_number | into int) [] [] --resolve-stale=$reconcile --expected-binding $binding
    let evidence = immutable-review-evidence $immutable_source.binding $immutable_source.content $content ($include | default '') ($exclude | default '') 'empty-selection'
    $'finding-fingerprints=[](char nl)review-evidence=($evidence | to json --raw)(char nl)' | save --append $env.GITHUB_OUTPUT
    return
  }
  let length = $content | str stats | get unicode-width
  if ($max_length != 0) and ($length > $max_length) {
    if $provider == 'infistar' {
      error make { msg: 'The selected diff exceeds max-length. InfiStar review requires the complete selected diff.' }
    }
    print $'(char nl)(ansi r)The content length ($length) exceeds the maximum limit ($max_length), review skipped.(ansi reset)'
    exit $ECODE.SUCCESS
  }
  print $'Review content length: (ansi g)($length)(ansi reset), current max length: (ansi g)($max_length)(ansi reset)'
  let sys_prompt = $sys_prompt | default $env.SYSTEM_PROMPT? | default $DEFAULT_OPTIONS.SYS_PROMPT
  let sys_prompt = if $is_action {
    [
      $sys_prompt
      ''
      'Return exactly one JSON object and nothing else: {"findings":[{"severity":"critical|warning|suggestion","path":"changed/file","line":positive_changed_line,"rule":"non-empty stable rule identifier","message":"actionable explanation"}]}. Every finding must include a non-empty rule naming the defect class. Return {"findings":[]} when there are no actionable findings. Never emit Markdown, prose outside JSON, or findings without an exact changed-file path and changed-file line.'
    ] | str join "\n"
  } else { $sys_prompt }
  let user_prompt = $user_prompt | default $env.USER_PROMPT? | default $DEFAULT_OPTIONS.USER_PROMPT
  let user_content = if ($comment | is-not-empty) {
    $"($user_prompt):\n($content)\n\nAdditional context from PR comment \(enclosed in <comment> tags\):\n<comment>\n($comment)\n</comment>"
  } else {
    $"($user_prompt):\n($content)"
  }
  let payload = review-provider-payload $provider $model $stream $sys_prompt $user_content $temperature --machine=$is_action
  if $debug and not $is_action { print $'(char nl)Code Changes:'; hr-line; print $content }
  if $debug and $is_action { print 'Action debug: request and response content are redacted.' }
  print $'(char nl)Waiting for response from (ansi g)($url)(ansi reset), request-timeout: (ansi g)($request_timeout)(ansi reset) ...'
  if $stream {
    streaming-output $url $payload --headers $CHAT_HEADER --debug=$debug --request-timeout $request_timeout
    return
  }

  let request_start = date now
  let selected = if $infistar_recovery {
    request-infistar-with-recovery {|target|
      let outcome = if $target == 'infistar' {
        request-provider-review $url $CHAT_HEADER $payload $request_timeout --require-stop
      } else {
        let direct_payload = review-provider-payload deepseek $fallback.model false $sys_prompt $user_content $temperature --machine
        let direct_headers = { Authorization: $'Bearer ($fallback.token)' }
        request-provider-review $fallback.url $direct_headers $direct_payload $request_timeout --require-stop
      }
      validate-machine-review $outcome
    } {|delay| sleep $delay }
  } else {
    let response = request-provider-review $url $CHAT_HEADER $payload $request_timeout --require-stop=($provider == 'infistar')
    { provider: $provider, outcome: (if $is_action { validate-machine-review $response } else { $response }) }
  }
  let provider = $selected.provider
  let outcome = $selected.outcome
  if not $outcome.ok {
    let problem = match $outcome.diagnostic.stage {
      'transport' => 'Review API request failed or timed out'
      'machine_review' => 'Machine review rejected'
      _ => 'Review response rejected'
    }
    print $'($problem) via ($provider); safe diagnostics:'
    $outcome.diagnostic | to json --raw | print
    exit $ECODE.SERVER_ERROR
  }
  let elapsed = (date now) - $request_start
  print $'Received valid review response via ($provider) after (ansi g)($elapsed)(ansi reset).'
  let response = $outcome.response
  if $debug and not $is_action { print $'(char nl)DeepSeek Model Response:'; hr-line; $response | table -e | print }
  if $debug and $is_action { $outcome.diagnostic | to json --raw | print }
  let message = $outcome.message
  let reason = $message | coalesce-reasoning
  let review = $outcome.review
  let result = ['<details>' '<summary> Reasoning Details</summary>' $reason "</details>\n" $review] | str join "\n"
  let result = if ($reason | is-empty) { $review } else { $result }

  match $output_mode {
    'action' => {
      let findings = $outcome.findings
      let fingerprints = $findings | get fingerprint
      let reconcile = ($env.RECONCILE_THREADS_INPUT? | default 'true') == 'true'
      if $reconcile {
        reconcile-machine-review-threads $repo ($pr_number | into int) $fingerprints $findings --resolve-stale --expected-binding $binding
      } else {
        reconcile-machine-review-threads $repo ($pr_number | into int) $fingerprints $findings --expected-binding $binding
      }
      if ($env.GITHUB_OUTPUT? | is-not-empty) {
        let outputs = [$'finding-fingerprints=(serialize-active-fingerprints $fingerprints)']
        let outputs = if $immutable_source != null {
          read-review-binding $binding | ignore
          let evidence = immutable-review-evidence $immutable_source.binding $immutable_source.content $content ($include | default '') ($exclude | default '') 'reviewed'
          $outputs | append $'review-evidence=($evidence | to json --raw)'
        } else { $outputs }
        let serialized = $outputs | str join (char nl)
        $'($serialized)(char nl)' | save --append $env.GITHUB_OUTPUT
      }
      print $'✅ Code review finished！PR (ansi g)#($pr_number)(ansi reset) findings were reconciled as machine review threads.'
    }
    'file' => { write-review-to-file $output $setting $result $response }
    _ => { print $'Code Review Result:'; hr-line; print $result }
  }

  if not $is_action and ($response.usage? | is-not-empty) {
    print $'(char nl)Token Usage:'; hr-line
    $response.usage? | table -e | print
  }
}

# Write the code review result to a file
def write-review-to-file [
  file: string,           # Output file path
  setting: record,        # Review settings
  result: string,         # Review result
  response: record,       # DeepSeek API response
] {
  let file = (if not ($file | str ends-with '.md') { $'($file).md' } else { $file })
  let token_usage = if ($response.usage? | is-empty) { [] } else {
    ['## Token Usage', '', ($response.usage? | transpose key val | to md --pretty)]
  }
  # Generate content sections
  let content_sections = [
    '# DeepSeek Code Review Result', ''
    $"Generated at: (date now | format date '%Y/%m/%d %H:%M:%S')", ''
    '## Code Review Settings', ''
    ($setting | compact-record | reject -o repo | transpose key val | to md --pretty)
    '', '## Review Detail', '', $result, '', ...$token_usage
  ]
  try {
    $content_sections | str join (char nl) | save --force $file
    print $'Code Review Result saved to (ansi g)($file)(ansi reset)'
  } catch {|err|
    print $'(ansi r)Failed to save review result: (ansi reset)'
    $err | table -e | print
  }
}

# Validate the DeepSeek API token
def validate-token [token?: string, --pr-number: string, --repo: string] {
  if ($token | is-empty) {
    print $'(ansi r)Please provide your DeepSeek API token by setting `CHAT_TOKEN` or passing it as an argument.(ansi reset)'
    if ($pr_number | is-not-empty) { submit-review-to-pr $repo $pr_number $NO_TOKEN_TIP }
    exit $ECODE.INVALID_PARAMETER
  }
  $token
}

# Validate the temperature value
def validate-temperature [temp?: float] {
  if $temp == null { return }
  if ($temp < 0) or ($temp > 2) {
    print $'(ansi r)Invalid temperature value, should be in the range of 0 to 2.(ansi reset)'
    exit $ECODE.INVALID_PARAMETER
  }
  $temp
}

# Output the streaming response of review result from DeepSeek API
def streaming-output [
  url: string,        # The Full DeepSeek API URL
  payload: record,    # The payload to send to DeepSeek API
  --debug,            # Debug mode
  --headers: record,  # The headers to send to DeepSeek API
  --request-timeout: duration, # Max time to wait before the request is considered hung
] {
  print -n (char nl)
  kv set content 0
  kv set reasoning 0
  # `for`, not `| each` — `parse-line` aborts the review with `exit` on a
  # malformed chunk, and Nushell does not propagate `exit` out of a closure
  # ("Exit doesn't catch internally"): the process ended up with a bare exit
  # code 1 plus an internal error dump instead of SERVER_ERROR. `for` iterates
  # the response stream just as lazily, so output still appears as it arrives.
  #
  # The whole `for` — not just the initial `http post` call — is wrapped in
  # `try`/`catch` below: `http post` is lazy, so a provider that sends headers
  # or a few SSE chunks and then stalls only raises the `-m` timeout later,
  # while `for` is still pulling from the stream. A `try` around just the
  # `http post` call misses that case entirely.
  try {
    for line in (
      http post -e --redirect-mode error -m $request_timeout -H $headers -t application/json $url $payload
        | tee {
            let res = $in
            let type = $res | describe
            let record_error = $type =~ '^record'
            let other_error  = $type =~ '^string' and $res !~ 'data: ' and $res !~ 'done'
            if $record_error or $other_error {
              $res | table -e | print
              exit $ECODE.SERVER_ERROR
            }
          }
        | lines
    ) {
      if ($line | is-empty) { continue }
      # An SSE line starting with `:` is a comment — heartbeats such as
      # `: keep-alive` or `: OPENROUTER PROCESSING`. They carry no payload and
      # must be dropped before `parse-line`, which would otherwise abort the whole
      # review with SERVER_ERROR. The `$IGNORED_MESSAGES` lookup below is an exact
      # whole line match, so it never caught the ones whose text varies.
      if ($line | str starts-with ':') { continue }
      if ($IGNORED_MESSAGES | get -o $line | default false) { continue }
      let last = $line | parse-line
      if $debug { $last | to json | kv set last-reply }
      let delta = $last | get -o choices.0.delta | default ($last | get -o message)
      if ($delta | is-not-empty) {
        let reason = $delta | coalesce-reasoning
        let text = $delta.content? | default ''
        # Print each banner once, when its counter first reaches 1. Testing the
        # counter outside the increment re-printed the banner on every later
        # chunk whenever the count stayed at exactly 1 — which is what happens
        # when a provider sends its reasoning as a single chunk.
        if ($reason | is-not-empty) {
          kv set reasoning ((kv get reasoning) + 1)
          if (kv get reasoning) == 1 { print $'(char nl)Reasoning Details:'; hr-line }
        }
        if ($text | is-not-empty) {
          kv set content ((kv get content) + 1)
          if (kv get content) == 1 { print $'(char nl)Review Details:'; hr-line }
        }
        print -n ($reason | default $text)
      }
    }
  } catch {|err|
    print $"(char nl)(ansi r)DeepSeek API request failed or timed out \(request-timeout: ($request_timeout)\):(ansi reset)"
    $err | table -e | print
    exit $ECODE.SERVER_ERROR
  }

  if $debug and (kv get last-reply | is-not-empty) {
    print $'(char nl)(char nl)Model & Token Usage:'; hr-line
    kv get last-reply | from json | select -o model usage | table -e | print
  }
}

# Parse the line from the streaming response
def parse-line [] {
  let $line = $in
  # DeepSeek Response vs Local Ollama Response
  try {
    if $line =~ '^data: ' {
      $line | str substring 6.. | from json
    } else {
      $line | from json
    }
  } catch {
    print -e $'(ansi r)Unrecognized content:(ansi reset) ($line)'
    exit $ECODE.SERVER_ERROR
  }
}

# Coalesce the reasoning content
def coalesce-reasoning [] {
  let msg = $in
  $msg.reasoning_content? | default $msg.reasoning?
}

alias main = deepseek-review
