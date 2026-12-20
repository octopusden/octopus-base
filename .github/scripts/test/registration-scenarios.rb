# frozen_string_literal: true

require 'yaml'
require 'json'
require 'tmpdir'
require 'fileutils'

def workflow(path)
  YAML.safe_load(File.read(path), aliases: true)
end

base = File.expand_path('../../..', __dir__)
jobs = workflow("#{base}/.github/workflows/common-java-gradle-release.yml").fetch('jobs')
build = 'prepare-build-publish-release'
tag = jobs.fetch('tag-and-release')
register = jobs.fetch('register-release-in-log')
abort 'Tag must follow a successful publication' unless jobs.key?(build) &&
  Array(tag['needs']).include?(build) && tag['if'] == '${{ !inputs.dry-run }}'
abort 'Registration must follow publication and tag creation' unless
  register.fetch('needs').sort == [build, 'tag-and-release'] &&
  register['if'] == 'inputs.register-release-immediately && !inputs.dry-run'
target = './.github/workflows/common-register-release.yml'
abort 'Expected one registration path' unless register['uses'] == target &&
  jobs.values.count { |job| job['uses'] == target } == 1
abort 'Unexpected registration inputs' unless register['secrets'] == 'inherit' && register['with'] == {
  'octopus-repository' => '${{ github.repository }}',
  'release-version' => '${{ needs.prepare-build-publish-release.outputs.build-version }}'
}

log = workflow("#{base}/.github/workflows/common-register-release.yml")
defaults = (log['on'] || log.fetch(true)).fetch('workflow_call').fetch('inputs')
steps = log.fetch('jobs').fetch('build').fetch('steps')
module_step = steps.find { |step| step['id'] == 'set-module-name' }
helper_ref = steps.find { |step| step['id'] == 'helper-ref' }
fetch = steps.find { |step| step['uses'].to_s.start_with?('actions/checkout@') }
checkout = fetch.fetch('with')
abort 'Expected the release-log helper from this workflow revision' unless
  checkout['repository'] == 'octopusden/octopus-base' && checkout['ref'] == '${{ steps.helper-ref.outputs.sha }}' &&
  checkout['path'] == '.octopus-base-helper' && checkout['sparse-checkout'] == '.github/scripts'
guard = steps.find { |step| step['id'] == 'already-registered' }
# The scenarios below install the helper themselves, so only these checks keep the
# workflow fetching it whenever its ref is pinned, and before the lookup uses it.
abort 'Helper must be fetched whenever its ref is pinned' unless
  fetch['if'] == "${{ steps.helper-ref.outputs.sha != '' }}"
abort 'Helper must be fetched after its ref is resolved and before lookup' unless
  steps.index(helper_ref) < steps.index(fetch) && steps.index(fetch) < steps.index(guard)
dispatches = steps.select { |step| step['run'].to_s.include?('/dispatches') }
abort 'Expected one dispatch step' unless dispatches.size == 1
dispatch = dispatches.first
abort 'Module name must be set before lookup' unless steps.index(module_step) < steps.index(guard)
abort 'Dispatch must respect the duplicate check' unless steps.index(guard) < steps.index(dispatch) &&
  dispatch['if'] == "${{ success() && steps.already-registered.outputs.registered != 'true' }}"

# Only expose local utilities and test doubles to the shell snippets. No runner
# credentials, real GitHub CLI or real curl are passed to these processes.
Dir.mktmpdir do |dir|
  File.symlink(base, "#{dir}/.octopus-base-helper")
  %w[bash jq grep base64 tr].each do |tool|
    paths = ENV.fetch('PATH').split(':').map { |p| File.join(p, tool) }
    File.symlink(paths.find { |p| File.executable?(p) } || abort("Missing #{tool}"), "#{dir}/#{tool}")
  end
  File.write("#{dir}/gh", <<~'SH')
    #!/bin/bash
    [[ "$GH_TOKEN" == dummy ]] || exit 1
    [[ "$*" == "api repos/octopusden/octopus-release-log/contents/octopus-test.txt --jq .content" ]] || exit 1
    printf '%s\n' "$LOG_VERSION" | base64
  SH
  File.write("#{dir}/curl", <<~'SH')
    #!/bin/bash
    set -eu
    [[ " $* " == *" -X POST "* && " $* " == *" https://api.github.com/repos/octopusden/octopus-release-log/dispatches "* ]] || exit 1
    [[ " $* " == *" -H Authorization: Bearer dummy "* && " $* " == *" --fail "* ]] || exit 1
    while [[ "$1" != -d ]]; do shift; done
    jq -ce . <<< "$2" >> requests
  SH
  FileUtils.chmod(0o755, ["#{dir}/gh", "#{dir}/curl"])
  env = {
    'PATH' => dir, 'GITHUB_OUTPUT' => "#{dir}/output",
    'GITHUB_ENV' => "#{dir}/env"
  }
  # Bind only the inputs used by the real steps, with test credentials.
  bindings = {
    '${{ inputs.octopus-repository }}' => 'octopusden/octopus-test',
    '${{ inputs.release-version }}' => '1.2.3',
    '${{ inputs.release-log-repository }}' => defaults.fetch('release-log-repository').fetch('default'),
    '${{ inputs.github-api-version }}' => defaults.fetch('github-api-version').fetch('default'),
    '${{ secrets.OCTOPUS_GITHUB_TOKEN }}' => 'dummy'
  }
  run = lambda do |step|
    vars = step.fetch('env').transform_values { |value| bindings.fetch(value) }
    ok = system(env.merge(vars), "#{dir}/bash", '-e', '-c', step.fetch('run'),
                chdir: dir, unsetenv_others: true)
    abort step.fetch('name') unless ok
  end
  run.call(module_step)
  key, value = File.read(env['GITHUB_ENV']).strip.split('=', 2)
  abort 'Wrong release module' unless key == 'OCTOPUS_MODULE_NAME' && value == 'octopus-test'
  env[key] = value

  # First register a missing version, then simulate the log reflecting it.
  { '11.2.3' => 'false', '1.2.3' => 'true' }.each do |version, expected|
    env['LOG_VERSION'] = version
    File.write(env['GITHUB_OUTPUT'], '')
    run.call(guard)
    result = File.read(env['GITHUB_OUTPUT']).strip
    abort "Unexpected lookup: #{result}" unless result == "registered=#{expected}"
    run.call(dispatch) if result == 'registered=false'
  end
  requests = File.readlines("#{dir}/requests").map { |line| JSON.parse(line) }
  abort 'Expected one registration for the published version' unless requests == [{
    'event_type' => 'register-release',
    'client_payload' => { 'octopus-module-name' => 'octopus-test', 'release-version' => '1.2.3' }
  }]
end
puts 'Registration dependencies, dispatch and duplicate guard passed.'
