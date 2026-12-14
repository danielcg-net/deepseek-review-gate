const INFISTAR_BASE_URLS = ['https://infistar.ai/v1', 'https://infistar.cc/v1']

export def select-review-route [provider: string, deepseek: record, infistar: record] {
  match $provider {
    'deepseek' => {
      # Keep the legacy direct URL override, while reserving InfiStar hosts for
      # the separately authenticated route.
      let host = try { $deepseek.url | url parse | get host | str lowercase | str trim -r -c '.' } catch { '' }
      if $host in ['infistar.ai', 'infistar.cc'] {
        error make { msg: 'InfiStar endpoints require the infistar review provider.' }
      }
      $deepseek
    }
    'infistar' => {
      if $infistar.base_url not-in $INFISTAR_BASE_URLS {
        error make { msg: 'InfiStar requires an approved HTTPS base URL.' }
      }
      if ($infistar.model | str trim | is-empty) {
        error make { msg: 'InfiStar requires an explicit model.' }
      }
      if ($infistar.token | str trim | is-empty) {
        error make { msg: 'InfiStar requires its separate provider token.' }
      }
      { url: $'($infistar.base_url)/chat/completions', model: $infistar.model, token: $infistar.token }
    }
    _ => { error make { msg: 'Unknown review provider. Use deepseek or infistar.' } }
  }
}

export def review-provider-payload [
  provider: string, model: string, stream: bool, system: string, user: string, temperature: any, --machine
] {
  let payload = {
    model: $model,
    stream: $stream,
    messages: [{ role: 'system', content: $system }, { role: 'user', content: $user }],
  }
  let payload = if $temperature == null { $payload } else { $payload | insert temperature $temperature }
  # The machine prompt and strict parser enforce JSON on both routes.
  # Optional features such as JSON mode and thinking vary by routed model.
  if $provider == 'infistar' { return $payload }
  let payload = $payload | insert thinking { type: 'disabled' }
  if $machine { $payload | insert response_format { type: 'json_object' } } else { $payload }
}
