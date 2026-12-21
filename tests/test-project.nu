use std/assert
use std/testing *

# Project level consistency checks: things that are not any single command's
# behavior but silently rot when one file is updated and its twin is not.

# Parse a file in a fresh subprocess and report the result
def parse-check [snippet: string] {
  ^$nu.current-exe -n -c $"($snippet); print PARSE-OK" | complete
}

@test
def 'modules：every nu module parses on its own' [] {
  # `nu/release.nu` is imported by the Justfile only, so nothing else in the
  # suite would notice a parse error in it until someone tried to cut a release.
  let modules = ls nu/*.nu | get name | sort
  assert (($modules | length) >= 6)
  for module in $modules {
    # Quote the path: on Windows `ls` yields backslash separated paths.
    let result = parse-check $"use '($module)' *"
    assert equal $result.exit_code 0 $"($module) failed to parse: ($result.stderr)"
  }
}

@test
def 'flags：every cr flag is documented in both READMEs' [] {
  # Read the signature out of a subprocess so `main` is not defined into this
  # suite's scope; cwd is the repo root, same as the other entry point checks.
  let flags = (
    ^$nu.current-exe -n -c 'source cr
      scope commands | where name == main | get 0.signatures.any
        | where parameter_type == named | get parameter_name | to json'
    | from json
    | where $it != help
  )

  assert (($flags | length) > 10)
  for readme in ['README.md', 'README.zh-CN.md'] {
    let content = open -r $readme
    let undocumented = $flags | where {|f| not ($content | str contains $'--($f)') }
    assert equal $undocumented [] $'($readme) is missing flags: ($undocumented | str join ", ")'
  }
}

@test
def 'action：every declared input is consumed by the composite step' [] {
  # An input that nothing reads is a silently ignored option for every user of
  # the action.
  let action = open action.yaml
  let steps = $action.runs.steps | to json
  let unused = $action.inputs | columns | where {|i| not ($steps | str contains $'inputs.($i)') }
  assert equal $unused [] $'unused action inputs: ($unused | str join ", ")'
}

@test
def 'action：required inputs and branding stay declared' [] {
  let action = open action.yaml
  # Credentials are required at runtime for the selected provider.
  assert equal $action.inputs.provider.default 'deepseek'
  assert equal $action.inputs.chat-token.required false
  assert equal $action.inputs.infistar-token.required false
  let step_env = $action.runs.steps.1.env
  assert equal $action.inputs.infistar-recovery.default 'false'
  assert ($step_env.CHAT_TOKEN_INPUT | str contains "inputs.provider == 'deepseek' || (inputs.provider == 'infistar' && inputs.infistar-recovery == 'true')")
  assert ($step_env.CHAT_TOKEN_INPUT | str contains "&& inputs.chat-token")
  assert ($step_env.INFISTAR_TOKEN_INPUT | str contains "inputs.provider == 'infistar' && inputs.infistar-token")
  # `runs.using` must stay composite: the shell steps below assume it.
  assert equal $action.runs.using 'composite'
  # Every step that runs Nu code needs the shell to be nu.
  let nu_steps = $action.runs.steps | where {|s| $s.run? | is-not-empty }
  assert (($nu_steps | length) > 0)
  for step in $nu_steps { assert equal $step.shell 'nu {0}' }
}

@test
def 'action：the child Nu review invocation remains grouped across lines' [] {
  let action = open -r action.yaml
  assert ($action | str contains "          (\n            deepseek-review $env.CHAT_TOKEN_INPUT")
    'The multiline DeepSeek invocation must be grouped for Nushell parsing.'
  assert ($action | str contains "              --comment $env.COMMENT_BODY_INPUT\n          )")
    'The grouped invocation must close after its final argument.'
}

@test
def 'action passes recovery opt-in through its real child review invocation' [] {
  let event = mktemp -d | path join 'event.json'
  {pull_request: {number: 1}} | to json --raw | save $event
  let script = open action.yaml | get runs.steps.1.run
  let fixture_env = {
    PATH: ($env.PATH | prepend ($nu.current-exe | path dirname))
    GITHUB_ACTION_PATH: $env.PWD
    GITHUB_ACTIONS: 'true'
    GITHUB_EVENT_NAME: 'pull_request'
    GITHUB_EVENT_PATH: $event
    ACTIVE_FINGERPRINTS_INPUT: '[]'
    ALLOWED_ASSOCIATIONS_INPUT: ''
    BASE_URL_INPUT: 'https://api.deepseek.com'
    CHAT_TOKEN_INPUT: 'synthetic-direct-token'
    EXCLUDE_PATTERNS_INPUT: ''
    EXPECTED_BASE_SHA_INPUT: 'invalid'
    EXPECTED_HEAD_SHA_INPUT: 'invalid'
    GH_TOKEN_INPUT: ''
    INCLUDE_PATTERNS_INPUT: ''
    INFISTAR_BASE_URL_INPUT: 'https://infistar.cc/v1'
    INFISTAR_MODEL_INPUT: 'synthetic-model'
    INFISTAR_TOKEN_INPUT: 'synthetic-infistar-token'
    MAX_LENGTH_INPUT: '0'
    MODEL_INPUT: 'deepseek-v4-flash'
    PROVIDER_INPUT: 'infistar'
    RECONCILE_ONLY_INPUT: 'false'
    REPO_INPUT: 'example/review'
    REQUEST_TIMEOUT_INPUT: '0sec'
    SYS_PROMPT_INPUT: ''
    TEMPERATURE_INPUT: ''
    USER_PROMPT_INPUT: ''
    WATCH_MENTION: ''
  }
  # Invalid timeout and refs halt before any provider or GitHub requests.
  let enabled = with-env ($fixture_env | insert INFISTAR_RECOVERY_INPUT 'true') {
    ^$nu.current-exe -n -c $script | complete
  }
  let disabled = with-env ($fixture_env | insert INFISTAR_RECOVERY_INPUT 'false' | update CHAT_TOKEN_INPUT '') {
    ^$nu.current-exe -n -c $script | complete
  }
  rm -rf ($event | path dirname)
  assert ($enabled.exit_code != 0)
  assert ($enabled.stderr | str contains 'InfiStar recovery requires a positive request timeout.')
  assert ($disabled.exit_code != 0)
  assert ($disabled.stderr | str contains 'Immutable review requires both full lowercase expected commit SHAs.')
}

@test
def 'composite action recovers InfiStar HTTP 402 and publishes immutable proof once' [] {
  let script = mktemp
  open action.yaml | get runs.steps.1.run | save --force $script
  let result = ^node tests/resources/action-recovery-fixture.mjs $nu.current-exe $script | complete
  rm $script
  assert equal $result.exit_code 0 ($result.stderr | default '')
}

@test
def 'meta：the action tag matches the package version' [] {
  # `make-release` tags with `actionVer` and derives the floating major tag from
  # it, so a mismatch here ships a release under the wrong tag.
  let meta = open meta.json
  let parts = $meta.version | split row '.'
  assert equal $meta.actionVer $'v($parts.0).($parts.1)'
  assert equal $meta.name 'deepseek-review-gate'
}

@test
def 'meta：the READMEs pin the independently verified release commit' [] {
  for readme in ['README.md', 'README.zh-CN.md'] {
    let content = open -r $readme
    assert ($content | str contains 'danielcg-net/deepseek-review-gate@2ebad6fd0146171a495fe45e30a813d3a08b87c4') $'($readme) does not pin the independent fork to the documented immutable release commit'
  }
}
