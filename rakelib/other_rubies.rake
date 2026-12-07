# frozen_string_literal: true

require 'open3'

# Runs the specs under the other Rubies installed with rbenv
# (rake other_rubies): from the gemspec's minimum up, the newest of each minor
# version, except the current Ruby's. Run it before a release, after the specs
# under the current Ruby: the minimum Ruby the gemspec declares must have been
# tested.
#
# Bundler is left out, since its lockfiles do not suit every Ruby: the gems of
# the current bundle are passed through RUBYLIB, which the specs' child
# processes inherit. They are pure Ruby, except ffi, whose precompiled gem
# carries one binary per Ruby version.
module OtherRubies
  ROOT = File.expand_path('..', __dir__)
  RBENV = ENV.fetch('RBENV_ROOT', File.join(Dir.home, '.rbenv'))

  # The gemspec's minimum Ruby is not installed, or the specs fail under a version.
  class Failure < StandardError; end

  module_function

  # @return [String] the specs' summary under each version
  # @raise [Failure]
  def check
    versions = to_try
    check_minimum(versions)
    results = versions.map { |version| [version, *summary(version)] }
    text = results.map { |version, _, detail| "#{version}: #{detail}" }.join('; ')
    raise Failure, text unless results.all? { |_, passed, _| passed }

    text.empty? ? 'no other Ruby accepted by the gemspec is installed' : text
  end

  def gemspec
    @gemspec ||= Gem::Specification.load(Dir[File.join(ROOT, '*.gemspec')].fetch(0))
  end

  # The minimum must be tested: here, or by the specs under the current Ruby when it is the minimum.
  def check_minimum(versions)
    minimum = minor(gemspec.required_ruby_version.requirements.map(&:last).min)
    return if [RUBY_VERSION, *versions].any? { |version| minor(version) == minimum }

    raise Failure, "no Ruby #{minimum} installed with rbenv: the gemspec's minimum Ruby is untested"
  end

  # The newest installed Ruby of each minor version the gemspec accepts,
  # except the current Ruby's.
  # @return [Array<String>]
  def to_try
    accepted = gemspec.required_ruby_version
    installed.select { |name| accepted.satisfied_by?(Gem::Version.new(name)) }
             .group_by { |name| minor(name) }.except(minor(RUBY_VERSION))
             .map { |_, names| names.max_by { |name| Gem::Version.new(name) } }
             .sort_by { |name| Gem::Version.new(name) }
  end

  # @return [Array<String>] versions installed with rbenv ("3.3.14")
  def installed
    Dir.children(File.join(RBENV, 'versions')).select { |name| Gem::Version.correct?(name) }
  rescue SystemCallError
    []
  end

  # "3.3" for "3.3.14".
  def minor(version) = Gem::Version.create(version).segments.first(2).join('.')

  # @return [Array(Boolean, String)] success, and the specs' summary line under this version
  def summary(version)
    ruby = File.join(RBENV, 'versions', version, 'bin', 'ruby')
    rspec = Gem::Specification.find_by_name('rspec-core').bin_file('rspec')
    env = { 'RUBYLIB' => load_paths.join(File::PATH_SEPARATOR) }
    output, status = unbundled { Open3.capture2e(env, ruby, rspec, chdir: ROOT) }
    line = output.lines.grep(/examples?, /).last || output.lines.last
    [status.success?, line.to_s.strip]
  end

  # The gem's lib/, then those of rspec and of the gemspec's dependencies, taken from the current bundle.
  # @return [Array<String>]
  def load_paths
    seen = {}
    queue = [*gemspec.runtime_dependencies, Gem::Dependency.new('rspec')].map(&:to_spec)
    while (spec = queue.shift)
      next if seen.key?(spec.name)

      seen[spec.name] = spec.full_require_paths
      queue.concat(spec.runtime_dependencies.map(&:to_spec))
    end
    [File.join(ROOT, 'lib'), *seen.values.flatten]
  end

  def unbundled(&)
    defined?(Bundler) ? Bundler.with_unbundled_env(&) : yield
  end
end

desc 'Run the specs under the other Rubies installed with rbenv that the gemspec accepts'
task :other_rubies do
  puts OtherRubies.check
rescue OtherRubies::Failure => e
  abort e.message
end
