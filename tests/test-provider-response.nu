use std/assert
use std/testing *
const SECRET = 'PRIVATE_PROVIDER_BODY_SENTINEL'
const INPUT_SECRET = 'PRIVATE_DIFF_PROMPT_SENTINEL'
# [strategy]
def serial-provider []: nothing -> record { { threads: 1 } }
@before-all
def setup [] { let dir = $nu.temp-dir | path join $'provider-response-(random chars -l 8)'; mkdir $dir; { dir: $dir } }
@after-all
def teardown [] { rm -rf $in.dir }

def start [dir: string, mode: string] {
  let name = $'($mode)-(random chars -l 8)'
  let log = $dir | path join $'($name).log'
  let observation = $dir | path join $'($name).json'
  let job = job spawn { ^node tests/resources/provider-response-server.mjs $mode $observation out+err> $log }
  for _ in 1..100 {
    sleep 50ms
    let text = try { open -r $log } catch { '' }
    if ($text | str contains 'PORT=') { return {job: $job, port: ($text | parse -r 'PORT=(?<p>\d+)' | get 0.p), observation: $observation} }
  }
  job kill $job
  error make { msg: 'Synthetic provider did not start.' }
}
def cli [dir: string, port: string, action: bool, debug: bool] {
  let patch = $dir | path join 'synthetic.diff'
  $'diff --git a/example.js b/example.js(char nl)--- a/example.js(char nl)+++ b/example.js(char nl)@@ -1 +1 @@(char nl)-old(char nl)+($INPUT_SECRET)(char nl)' | save -f $patch
  let output = $dir | path join 'review.md'
  if ($output | path exists) { rm $output }
  let debug_arg = if $debug { '--debug' } else { '' }
  ^$nu.current-exe -n -c $"
    $env.GITHUB_ACTIONS = '($action)'; $env.GITHUB_TOKEN = null; $env.GH_TOKEN = null
    $env.GITHUB_OUTPUT = '($dir | path join "github-output")'
    use nu/review.nu [deepseek-review]
    deepseek-review sk-mock-token --patch-file '($patch)' --chat-url 'http://127.0.0.1:($port)/chat' --model deepseek-v4-pro --temperature 0 --request-timeout 500ms --sys-prompt '($INPUT_SECRET)' --user-prompt '($INPUT_SECRET)' --output '($output)' ($debug_arg)
  " | complete
}
def safe [result: record] {
  let text = $'($result.stdout)(char nl)($result.stderr)' | ansi strip
  for value in [$SECRET, 'sk-mock-token', 'sk-infistar-mock', 'safe_Ref-123', 'set-cookie'] { assert equal ($text | str contains $value) false }
  $text
}
def diagnostic [result: record] { safe $result | lines | where {|line| $line | str starts-with '{"stage":' } | last | from json }
def wire [mock: record] { assert equal (open $mock.observation | select count auth model stream temperature thinking) {count: 1, auth: true, model: true, stream: true, temperature: true, thinking: true} }

@test
def 'Machine action requests JSON output and rejects malformed content without parser context' [] {
  let ctx = $in
  for mode in ['invalid-inner-json', 'invalid-machine-schema', 'invalid-finding-type'] {
    for debug in [false, true] {
      let m = start $ctx.dir $mode; let r = cli $ctx.dir $m.port true $debug; job kill $m.job
      assert equal $r.exit_code 3
      let text = safe $r
      assert equal ($text | str contains $INPUT_SECRET) false
      assert equal ($text | str contains 'nu::') false
      assert equal $r.stderr ''
      assert equal (diagnostic $r) {stage: machine_review, http_status: 200, request_ref: ('safe_Ref-123' | hash sha256), envelope: chat_completion}
      assert equal (($ctx.dir | path join 'review.md') | path exists) false
      assert equal (($ctx.dir | path join 'github-output') | path exists) false
      let observed = open $m.observation
      assert equal $observed.jsonOutput true
      assert equal $observed.responseFormatAbsent false
      assert equal $observed.jsonPrompt true
      wire $m
    }
  }
}

@test
def 'HTTP errors and provider error envelopes reject before review parsing' [] {
  let ctx = $in
  for mode in ['http401', 'http429', 'http500', 'http503', 'http503-completion', 'provider-error'] {
    let m = start $ctx.dir $mode; let r = cli $ctx.dir $m.port false false; job kill $m.job
    assert equal $r.exit_code 3
    let d = diagnostic $r
    assert equal $d.stage (if $mode == 'provider-error' { 'provider_error' } else { 'http_status' })
    assert equal $d.http_status (if $mode == 'provider-error' { 200 } else if $mode == 'http503-completion' { 503 } else { $mode | str substring 4.. | into int })
    assert equal $d.request_ref ('safe_Ref-123' | hash sha256)
    assert equal $d.envelope (if $mode == 'http503-completion' { 'chat_completion' } else { 'error' })
    assert equal (($ctx.dir | path join 'review.md') | path exists) false
    wire $m
  }
}
@test
def 'Empty malformed nonJSON invalidUTF8 and truncated responses stay private' [] {
  let ctx = $in
  for mode in ['zero200', 'zero204', 'empty-choices', 'null-content', 'empty-content', 'malformed-choices', 'malformed-content', 'malformed-reasoning', 'text', 'malformed-json', 'invalid-utf8', 'truncated'] {
    let m = start $ctx.dir $mode; let r = cli $ctx.dir $m.port false true; job kill $m.job
    assert equal $r.exit_code 3
    let d = diagnostic $r
    assert ($d.stage in ['review_missing', 'response_shape', 'decode', 'transport'])
    if $mode in ['zero200', 'zero204'] {
      assert equal $d.stage 'response_shape'
      assert equal $d.envelope 'empty'
      assert equal $d.http_status (if $mode == 'zero204' { 204 } else { 200 })
    }
    assert equal (($ctx.dir | path join 'review.md') | path exists) false
    wire $m
  }
}
@test
def 'Noheader and midbody timeout and oversized streams are bounded in actual CLI' [] {
  let ctx = $in
  for mode in ['hang', 'midbody-hang', 'oversize', 'slow-oversize', 'charset-slow-oversize'] {
    let m = start $ctx.dir $mode; let began = date now; let r = cli $ctx.dir $m.port false false; let elapsed = (date now) - $began
    if $mode in ['slow-oversize', 'charset-slow-oversize'] {
      # Wait for server close metadata BEFORE killing it. Reading the complete
      # advertised body and rejecting afterward must fail this regression.
      for _ in 1..100 {
        let observed = open $m.observation
        if $observed.responseClosed { break }
        sleep 20ms
      }
      let observed = open $m.observation
      assert equal $observed.responseClosed true
      assert ($observed.responseBytesWritten > 0)
      assert ($observed.responseBytesWritten < $observed.advertisedResponseBytes)
      assert equal $observed.advertisedResponseBytes 12582912
    }
    job kill $m.job
    assert equal $r.exit_code 3
    assert equal (diagnostic $r).stage (if $mode in ['hang', 'midbody-hang'] { 'transport' } else { 'body_limit' })
    assert ($elapsed < 5sec)
    wire $m
  }
}
@test
def 'Action debug never prints diff prompt body or exception before strict rejection' [] {
  let ctx = $in
  for mode in ['http401', 'text', 'malformed-review', 'hang'] {
    let m = start $ctx.dir $mode; let r = cli $ctx.dir $m.port true true; job kill $m.job
    assert ($r.exit_code != 0)
    let text = safe $r
    for forbidden in [$INPUT_SECRET, 'Code Changes:', 'DeepSeek Model Response:'] { assert equal ($text | str contains $forbidden) false }
    assert ($text | str contains 'Action debug: request and response content are redacted.')
    wire $m
  }
}
@test
def 'Valid completion fallback and keepalive preserve file output and wire payload' [] {
  let ctx = $in
  for mode in ['success', 'fallback', 'keepalive', 'unsafe-ref', 'duplicate-ref', 'dual-ref', 'oversize-ref', 'no-ref'] {
    let m = start $ctx.dir $mode; let r = cli $ctx.dir $m.port false false; job kill $m.job
    assert equal $r.exit_code 0
    safe $r | ignore
    let content = open -r ($ctx.dir | path join 'review.md')
    assert ($content | str contains '{"findings":[]}')
    if $mode != 'fallback' { assert ($content | str contains 'SYNTHETIC_REASONING') }
    assert equal (open $m.observation).responseFormatAbsent true
    wire $m
  }
}
@test
def 'Request references are hashes or absent and unchanged strict parser accepts valid review' [] {
  let ctx = $in
  for mode in ['success', 'unsafe-ref', 'duplicate-ref', 'dual-ref', 'oversize-ref', 'no-ref'] {
    let m = start $ctx.dir $mode
    let r = ^$nu.current-exe -n -c $"
      use nu/provider-response.nu [request-provider-review]; use nu/review-threads.nu [parse-machine-findings]
      let r = request-provider-review 'http://127.0.0.1:($m.port)/chat' {Authorization: 'Bearer sk-mock-token'} {model: deepseek-v4-pro, stream: false, temperature: 0, thinking: {type: disabled}} 500ms
      if not $r.ok { exit 3 }
      {diagnostic: $r.diagnostic, findings: \(parse-machine-findings $r.review\)} | to json --raw
    " | complete
    job kill $m.job
    assert equal $r.exit_code 0
    let parsed = $r.stdout | from json
    assert equal $parsed.findings []
    assert equal $parsed.diagnostic.request_ref (if $mode == 'success' { 'safe_Ref-123' | hash sha256 } else { null })
    safe $r | ignore
    wire $m
  }
}

@test
def 'Routes select their own model and credential and reject unapproved configuration' [] {
  use ../nu/provider-route.nu [select-review-route]
  let direct = { url: 'https://api.deepseek.com/chat/completions', model: 'deepseek-v4-flash', token: 'direct-fixture' }
  let infistar = { base_url: 'https://infistar.ai/v1', model: 'gpt-6.3-astra', token: 'infistar-fixture' }
  assert equal (select-review-route deepseek $direct $infistar) $direct
  for base in ['https://infistar.ai/v1', 'https://infistar.cc/v1'] {
    assert equal (select-review-route infistar $direct ($infistar | update base_url $base)) {
      url: $'($base)/chat/completions', model: 'gpt-6.3-astra', token: 'infistar-fixture'
    }
  }
  for bad in ['http://infistar.ai/v1', 'https://infistar.ai.evil.invalid/v1', 'https://infistar.ai@evil.invalid/v1', 'https://infistar.ai/v1?redirect=evil', 'https://infistar.ai:444/v1'] {
    let result = try { select-review-route infistar $direct ($infistar | update base_url $bad) } catch { null }
    assert equal $result null
  }
  for field in [model token] {
    let result = try { select-review-route infistar $direct ($infistar | update $field '') } catch { null }
    assert equal $result null
  }
  let direct_to_infistar = try {
    select-review-route deepseek ($direct | update url 'https://INFISTAR.AI./v1/chat/completions') $infistar
  } catch { null }
  assert equal $direct_to_infistar null
  let unknown = try { select-review-route unrecognized $direct $infistar } catch { null }
  assert equal $unknown null
}

@test
def 'Direct DeepSeek rejects a cross-origin redirect without following it' [] {
  let ctx = $in
  let m = start $ctx.dir cross-origin-redirect
  let r = cli $ctx.dir $m.port true true
  job kill $m.job
  assert equal $r.exit_code 3
  assert equal (diagnostic $r).http_status 307
  assert equal (diagnostic $r).stage 'http_status'
  assert equal ($'($m.observation).redirected' | path exists) false
  wire $m
}

@test
def 'InfiStar routes use the common non-streaming request and strict findings parser' [] {
  let ctx = $in
  for case in [
    { mode: normal-stop, stage: complete },
    { mode: charset-normal-stop, stage: complete },
    { mode: charset-http429, stage: http_status },
    { mode: charset-invalid-utf8, stage: decode },
    { mode: charset-malformed-review-stop, stage: machine_review },
    { mode: success, stage: incomplete_completion },
    { mode: length-stop, stage: incomplete_completion },
    { mode: unsafe-stop, stage: incomplete_completion },
    { mode: malformed-review-stop, stage: machine_review },
    { mode: http429, stage: http_status },
    { mode: provider-error, stage: provider_error },
    { mode: cross-origin-redirect, stage: http_status },
    { mode: hang, stage: transport },
  ] {
    let m = start $ctx.dir $case.mode
    # Exercise the production route and wire payload against loopback only.
    let r = ^$nu.current-exe -n -c $"
      use nu/provider-route.nu [select-review-route, review-provider-payload]
      use nu/provider-response.nu [request-provider-review]
      use nu/review-threads.nu [parse-machine-findings]
      let route = select-review-route infistar {token: sk-mock-token} {
        base_url: 'https://infistar.ai/v1', model: 'gpt-6.3-astra', token: sk-infistar-mock
      }
      let payload = review-provider-payload infistar $route.model false 'Return JSON {\"findings\":[]}' '+($INPUT_SECRET)' null --machine
      let headers = {Authorization: \([$route.token] | prepend Bearer | str join ' '\)}
      let response = request-provider-review 'http://127.0.0.1:($m.port)/chat' $headers $payload 500ms --require-stop
      if not $response.ok { $response.diagnostic | to json --raw | print; exit 3 }
      let machine = try { {findings: \(parse-machine-findings $response.review\)} } catch { null }
      if $machine == null { $response.diagnostic | update stage machine_review | to json --raw | print; exit 3 }
      $response.diagnostic | to json --raw
    " | complete
    job kill $m.job
    assert equal $r.exit_code (if $case.stage == 'complete' { 0 } else { 3 })
    let d = diagnostic $r
    assert equal $d.stage $case.stage
    if ($case.mode | str starts-with 'charset-') {
      assert equal $d.http_status (if $case.mode == 'charset-http429' { 429 } else { 200 })
      assert equal $d.request_ref ('safe_Ref-123' | hash sha256)
    }
    assert equal (safe $r | str contains $INPUT_SECRET) false
    assert equal ($'($m.observation).redirected' | path exists) false
    assert equal (open $m.observation | select count auth infistarAuth infistarModel stream completeDiff thinkingAbsent responseFormatAbsent jsonPrompt) {
      count: 1, auth: false, infistarAuth: true, infistarModel: true, stream: true, completeDiff: true,
      thinkingAbsent: true, responseFormatAbsent: true, jsonPrompt: true
    }
  }
}

def outcome-failure [stage: string, status: any, retryable_transport: bool = false] {
  { ok: false, retryable_transport: $retryable_transport, diagnostic: {stage: $stage, http_status: $status} }
}

def simulate-recovery [dir: string, outcomes: list] {
  use ../nu/provider-response.nu [request-infistar-with-recovery]
  let calls = $dir | path join 'recovery-calls'
  '[]' | save --force $calls
  let outcome = request-infistar-with-recovery {|provider|
    let seen = open --raw $calls | from json
    let attempt = $seen | where {|call| $call in ['infistar', 'deepseek'] } | length
    $seen | append $provider | to json --raw | save --force $calls
    $outcomes | get $attempt
  } {|delay|
    open --raw $calls | from json | append ($delay | into string) | to json --raw | save --force $calls
  }
  { result: $outcome, calls: (open --raw $calls | from json) }
}

@test
def 'Transient recovery waits exactly once and selects exactly one response' [] {
  let ctx = $in
  let valid = {ok: true, review: '{"findings":[]}'}
  let unavailable = outcome-failure 'http_status' 503
  for code in [408 429 500 502 503 504] {
    let first = outcome-failure 'http_status' $code
    let recovered = simulate-recovery $ctx.dir [$first $unavailable $valid]
    assert equal $recovered.calls [infistar '30sec' infistar deepseek]
    assert equal $recovered.result {provider: deepseek, outcome: $valid}
  }
  let network = outcome-failure transport null true
  let retried = simulate-recovery $ctx.dir [$network $valid]
  assert equal $retried.calls [infistar '30sec' infistar]
  assert equal $retried.result {provider: infistar, outcome: $valid}

  let exhausted = simulate-recovery $ctx.dir [$network $unavailable $unavailable]
  assert equal $exhausted.calls [infistar '30sec' infistar deepseek]
  assert equal $exhausted.result {provider: deepseek, outcome: $unavailable}
}

@test
def 'Permanent errors and successful provider responses never trigger fallback' [] {
  let ctx = $in
  let unavailable = outcome-failure 'http_status' 503
  let terminal_outcomes = [
    (outcome-failure http_status 307)
    (outcome-failure http_status 400)
    (outcome-failure http_status 401)
    (outcome-failure http_status 403)
    (outcome-failure http_status 501)
    (outcome-failure transport null)
    (outcome-failure provider_error 200)
    (outcome-failure incomplete_completion 200)
    (outcome-failure response_shape 200)
    (outcome-failure body_limit 503)
    {ok: true, review: 'invalid machine JSON'}
    {ok: true, review: '{"findings":[{"severity":"warning","path":"example.js","line":1,"rule":"missing-check","message":"Add validation."}]}'}
  ]
  for terminal in $terminal_outcomes {
    let first = simulate-recovery $ctx.dir [$terminal]
    assert equal $first.calls [infistar]
    assert equal $first.result {provider: infistar, outcome: $terminal}
    let second = simulate-recovery $ctx.dir [$unavailable $terminal]
    assert equal $second.calls [infistar '30sec' infistar]
    assert equal $second.result {provider: infistar, outcome: $terminal}
  }
}

@test
def 'The direct recovery route uses the fixed model and endpoint with a distinct token' [] {
  use ../nu/provider-route.nu [direct-recovery-route]
  assert equal (direct-recovery-route 'direct-secret' 'primary-secret') {
    url: 'https://api.deepseek.com/chat/completions', model: 'deepseek-v4-pro', token: 'direct-secret'
  }
  for invalid in [null '' '  ' primary-secret ' primary-secret '] {
    let error = try { direct-recovery-route $invalid 'primary-secret' | ignore; null } catch {|err| $err.msg }
    assert equal $error 'InfiStar recovery requires a distinct direct DeepSeek token.'
  }
}

@test
def 'Real transport outcomes classify typed timeouts and leave bad URLs terminal' [] {
  use ../nu/provider-response.nu [request-provider-review]
  let ctx = $in
  for mode in [hang midbody-hang] {
    let mock = start $ctx.dir $mode
    let outcome = request-provider-review $'http://127.0.0.1:($mock.port)/chat' {} {} 500ms
    job kill $mock.job
    assert equal $outcome.ok false
    assert equal $outcome.diagnostic.stage 'transport'
    assert equal $outcome.retryable_transport true
  }
  let invalid = request-provider-review 'not-a-url' {} {} 500ms
  assert equal $invalid.ok false
  assert equal $invalid.diagnostic.stage 'transport'
  assert equal $invalid.retryable_transport false
}
