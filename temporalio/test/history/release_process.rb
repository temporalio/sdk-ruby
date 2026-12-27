# frozen_string_literal: true

require 'optparse'
require 'rubygems/package'
require_relative 'release'

module HistoryRelease
  ROOT = HistoryCorpus::ROOT

  def self.comparator_ref(path)
    value = JSON.parse(File.binread(path))
    unless value.fetch('repository') == 'temporalio/sdk-rust' &&
           /\A[0-9a-f]{40}\z/.match?(value.fetch('revision').to_s)
      raise 'Publish the shared Core comparator first, then pin its real immutable commit; no stand-ins'
    end

    value.fetch('revision')
  end

  def self.install(dist:, version:, revision:, gem_home:, output:)
    unless /\A[0-9a-f]{40}\z/.match?(revision) && HistoryCorpus.git('rev-parse', 'HEAD', repository: ROOT) == revision
      raise 'Install only the verified artifact from this release workflow SHA'
    end

    require 'bundler'
    lock = File.join(ROOT, 'temporalio/Gemfile.lock')
    parsed = Dir.chdir(File.dirname(lock)) { Bundler::LockfileParser.new(File.binread(lock)) }
    specs = parsed.specs.reject { |spec| spec.name == 'temporalio' }
    raise 'Only locked public RubyGems dependencies are supported' unless specs.all? do |spec|
      spec.source.is_a?(Bundler::Source::Rubygems) && spec.source.remotes.map(&:to_s) == ['https://rubygems.org/']
    end

    versions = specs.group_by(&:name).transform_values do |variants|
      values = variants.map { |spec| spec.version.to_s }.uniq
      raise 'Ambiguous locked dependency version' unless values.size == 1

      values.first
    end
    versions['bundler'] = parsed.bundler_version.to_s
    raise 'A pinned Bundler version is required' if versions.fetch('bundler').empty?

    packages = Dir.glob(File.join(dist, '*.gem')).select do |path|
      spec = Gem::Package.new(path).spec
      spec.name == 'temporalio' && spec.version.to_s == version && spec.platform != Gem::Platform::RUBY &&
        Gem::Platform.match_spec?(spec)
    end
    raise 'Expected exactly one compatible native release gem' unless packages.size == 1
    raise 'Use new isolated installation directories' if File.exist?(gem_home) || File.exist?(output)

    FileUtils.mkdir_p(gem_home)
    environment = { 'GEM_HOME' => gem_home, 'GEM_PATH' => gem_home, 'RUBYOPT' => nil, 'RUBYLIB' => nil }
    versions.each do |name, locked_version|
      system(environment, RbConfig.ruby, '-S', 'gem', 'install', name, '--version', locked_version,
             '--ignore-dependencies', '--no-document', '--install-dir', gem_home) ||
        raise("Cannot install locked dependency #{name} #{locked_version}")
    end
    package = packages.fetch(0)
    system(environment, RbConfig.ruby, '-S', 'gem', 'install', package, '--local', '--ignore-dependencies',
           '--no-document', '--install-dir', gem_home) || raise('Cannot install verified release artifact')
    FileUtils.mkdir_p(output)
    gemfile = File.join(output, 'Gemfile')
    declarations = versions.merge('temporalio' => version).sort.map do |name, v|
      "gem #{name.dump}, #{v.dump}\n"
    end.join
    File.write(gemfile, "source 'https://rubygems.org'\n#{declarations}")
    environment['BUNDLE_GEMFILE'] = gemfile
    # Resolve locally with every version fixed; never let Bundler add checkout lib/ or rebuild its path gem.
    system(environment, RbConfig.ruby, '-S', 'bundle', "_#{versions.fetch('bundler')}_", 'lock', '--local') ||
      raise('Locked artifact dependency resolution failed')
    activation = File.join(output, 'history_release_activation.rb')
    File.write(activation, "gem 'bundler', #{versions.fetch('bundler').dump}\nrequire 'bundler/setup'\n")
    HistoryCorpus::Release.write(File.join(output, 'installation.json'), {
                                   'version' => version, 'release_revision' => revision, 'gem_home' => gem_home,
                                   'sdk_package_sha256' => Digest::SHA256.file(package).hexdigest,
                                   'sdk_package_filename' => File.basename(package),
                                   'lock_sha256' => Digest::SHA256.file(lock).hexdigest,
                                   'activation_sha256' => Digest::SHA256.file(activation).hexdigest,
                                   'artifact_gemfile_sha256' => Digest::SHA256.file(gemfile).hexdigest,
                                   'artifact_lock_sha256' => Digest::SHA256.file("#{gemfile}.lock").hexdigest,
                                   'dependencies' => versions
                                 })
  end

  def self.run(baseline:, work:, version:, revision:, core_history:, installation:)
    raise 'Release work directory must not exist' if File.exist?(work)
    raise 'Release SHA must be the clean checkout HEAD' unless
      HistoryCorpus.git('rev-parse', 'HEAD', repository: ROOT) == revision &&
      HistoryCorpus.git('status', '--porcelain', '--untracked-files=no', repository: ROOT).empty?

    FileUtils.mkdir_p(work)
    created = true
    installed = JSON.parse(File.binread(File.join(installation, 'installation.json')))
    activation = File.join(installation, 'history_release_activation.rb')
    gemfile = File.join(installation, 'Gemfile')
    unless installed.fetch('version') == version && installed.fetch('release_revision') == revision &&
           installed.fetch('activation_sha256') == Digest::SHA256.file(activation).hexdigest &&
           installed.fetch('artifact_gemfile_sha256') == Digest::SHA256.file(gemfile).hexdigest &&
           installed.fetch('artifact_lock_sha256') == Digest::SHA256.file("#{gemfile}.lock").hexdigest &&
           installed.fetch('lock_sha256') == Digest::SHA256.file(File.join(ROOT, 'temporalio/Gemfile.lock')).hexdigest
      raise 'Release installation does not match the version and locked dependencies'
    end

    environment = ENV.keys.grep(/\A(?:BUNDLE_|TEMPORAL_|RUBY)/).to_h { |key| [key, nil] }.merge(
      'GEM_HOME' => installed.fetch('gem_home'), 'GEM_PATH' => installed.fetch('gem_home'),
      'BUNDLE_GEMFILE' => gemfile, 'BUNDLE_FROZEN' => 'true',
      'RUBYOPT' => '-rhistory_release_activation', 'RUBYLIB' => installation
    )
    HistoryCorpus::Approved.fetch_sources(baseline)
    metadata = {
      'release' => "v#{version}", 'source_revision' => revision, 'sdk_release_revision' => revision,
      'source_ref' => "refs/tags/v#{version}"
    }
    HistoryCorpus::Release.write(File.join(work, 'source.json'), metadata)
    FileUtils.cp(File.join(installation, 'installation.json'), work)
    HistoryCorpus::Release.replay(baseline, output: File.join(work, 'baseline-replay'), version:, environment:)
    go_source = File.join(ROOT, 'temporalio/test/golangworker')
    binary = File.join(work, 'golangworker')
    go_env = {
      'GOTOOLCHAIN' => 'local', 'GOCACHE' => File.join(work, 'go-cache'),
      'GOMODCACHE' => File.join(work, 'go-modcache')
    }
    system(go_env, 'go', 'build', '-mod=readonly', '-trimpath', '-o', binary, '.', chdir: go_source) ||
      raise('Original Go fixture build failed')
    toolchain, error, status = Open3.capture3('go', 'version')
    raise error unless status.success?

    fixture = {
      'binary_sha256' => Digest::SHA256.file(binary).hexdigest,
      'source_sha256' => %w[main.go go.mod go.sum].to_h do |name|
        [name, Digest::SHA256.file(File.join(go_source, name)).hexdigest]
      end,
      'toolchain' => toolchain.strip
    }
    HistoryCorpus::Release.write(File.join(work, 'go-provenance.json'), fixture)
    fresh = File.join(work, 'fresh')
    FileUtils.mkdir_p(fresh)
    capture_env = environment.merge(
      'TEMPORAL_TEST_HISTORY_DIR' => fresh, 'TEMPORAL_HISTORY_REPOSITORY' => ROOT,
      'TEMPORAL_HISTORY_SOURCE_METADATA' => File.join(work, 'source.json'),
      'TEMPORAL_HISTORY_INVENTORY' => File.join(work, 'inventory.json'),
      'TEMPORAL_TEST_KITCHEN_SINK_PATH' => binary,
      'TEMPORAL_TEST_KITCHEN_SINK_PROVENANCE' => File.join(work, 'go-provenance.json')
    )
    command = [RbConfig.ruby, File.join(ROOT, 'temporalio/test/history/release_test.rb'),
               version, ROOT, '--history-only', '--verbose']
    File.open(File.join(work, 'capture.log'), 'w') do |log|
      system(capture_env, *command, out: log, err: log, chdir: File.join(ROOT, 'temporalio')) ||
        raise('Full eligible capture failed; inspect capture.log; no narrowed selection or exceptions')
    end
    inventory = JSON.parse(File.binread(File.join(work, 'inventory.json')))
    result = File.read(File.join(work, 'capture.log')).scan(
      /^(\d+) runs, (\d+) assertions, 0 failures, 0 errors, 0 skips$/
    ).last
    unless result && result.first.to_i == inventory.fetch('selected_test_instances').size && result.first.to_i.positive?
      raise 'Full eligible test selection did not complete cleanly'
    end

    paths = HistoryCorpus::Release.validate_fresh(fresh, version:, revision:, release_revision: revision)
    paths.each do |path|
      manifest = JSON.parse(File.binread(path))
      unless manifest.fetch('runtime').fetch('sdk_package_sha256') == installed.fetch('sdk_package_sha256')
        raise 'Capture did not use the verified release artifact'
      end
    end
    unless paths.empty?
      HistoryCorpus::Release.replay(fresh, output: File.join(work, 'fresh-replay'), version:, environment:)
    end
    staged = File.join(work, 'candidate')
    HistoryCorpus::Release.stage(
      baseline:, fresh:, output: staged, version:, revision:, release_revision: revision,
      source_ref: "refs/tags/v#{version}", core_history:,
      fresh_report: File.join(work, 'fresh-replay.json'), baseline_report: File.join(work, 'baseline-replay.json')
    )
    HistoryCorpus::Release.replay(File.join(staged, 'ruby'), output: File.join(work, 'staged-replay'),
                                                             version:, environment:)
    HistoryCorpus::Approved.check(File.join(staged, 'ruby'))
    summary_path = File.join(staged, 'summary.json')
    summary = JSON.parse(File.binread(summary_path)).merge(
      'exact_staged_replay' => 'passed', 'release_artifact' => installed,
      'test_instances' => result.first.to_i, 'assertions' => result.last.to_i
    )
    HistoryCorpus::Release.write(summary_path, summary)
    HistoryCorpus::Release.seal(work)
    if (output = ENV.fetch('GITHUB_OUTPUT', nil))
      File.open(output, 'a') { |file| file.puts("new_cases=#{summary.fetch('new_cases')}") }
    end
    puts JSON.pretty_generate(summary)
  rescue StandardError => e
    if created
      HistoryCorpus::Release.write(File.join(work, 'failure.json'),
                                   { 'state' => 'failed_no_publishable_candidate',
                                     'error' => "#{e.class}: #{e.message}" })
    end
    raise
  end

  def self.main
    command = ARGV.shift
    options = {}
    OptionParser.new do |parser|
      %w[dist version gem-home output baseline work revision core-history installation].each do |name|
        parser.on("--#{name} VALUE") { |value| options[name.tr('-', '_').to_sym] = value }
      end
    end.parse!
    options.each do |key, value|
      options[key] = File.expand_path(value) unless %i[version revision].include?(key)
    end
    case command
    when 'comparator-ref'
      puts comparator_ref(File.join(ROOT, '.github/history-comparator.json'))
    when 'install'
      install(**options)
    when 'run'
      run(**options)
    else
      abort 'Usage: history_release.rb comparator-ref | ' \
            'install --dist DIR --version VERSION --revision SHA --gem-home DIR --output DIR | ' \
            'run --baseline DIR --work DIR --version VERSION --revision SHA --core-history BINARY --installation DIR'
    end
  end
end
