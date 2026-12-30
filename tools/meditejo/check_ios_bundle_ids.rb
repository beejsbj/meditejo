# Offline diagnostic for #24. Run from a trusted checkout with
#   ruby --disable-gems tools/meditejo/check_ios_bundle_ids.rb [--strict]
# Default mode requires the unset and explicit project IDs to match. Other
# inputs are probes. --strict fails for any discrepancy with the Release targets.
# This runs local Ruby source with test doubles. No Fastlane gem, lanes, Xcode,
# credentials, provisioning, or network access are needed.

IOS = File.expand_path('../../ios', __dir__)

# Follow each native target's Release reference. Runner copy, RunnerTests and
# the dev/prod configurations also have bundle IDs in the same project.
def release_id(project, target)
  configs = project[%r{Build configuration list for PBXNativeTarget "#{target}" \*/ = \{(.*?)^\s*\);$}m, 1]
  ref = configs && configs[%r{^\s*([A-F0-9]+) /\* Release \*/,}, 1]
  block = ref && project[%r{^\s*#{ref} /\* Release \*/ = \{(.*?)^\s*name = Release;}m, 1]
  id = block && block[/^\s*PRODUCT_BUNDLE_IDENTIFIER = ([\w.-]+);$/, 1]
  id || abort("Cannot locate #{target} Release bundle identifier")
end

# BasicObject has no implicit Kernel commands. ENV and Dir are local doubles,
# and platform never yields, so the lane and before_all blocks never run.
class OfflineFastlane < BasicObject
  ENV = {}

  class Dir
    def self.chdir(_path)
      yield
    end
  end

  def probe(input, appfile, fastfile)
    ENV.clear
    ENV['DEVELOPER_APP_IDENTIFIER'] = input unless input.nil?
    # Read Appfile independently, before Fastfile supplies its own fallback.
    instance_eval(appfile, 'Appfile')
    instance_eval(fastfile, 'Fastfile')
    build_release
    { appfile: @appfile, match: @match, export: @export }
  end

  def app_identifier(id)
    @appfile = id
  end

  def match(app_identifier:, **_)
    @match = app_identifier
  end

  def build_app(configuration:, export_options:, **_)
    ::Kernel.raise 'Expected Release configuration' unless configuration == 'Release'
    @export = export_options.fetch(:provisioningProfiles).keys
  end

  def apple_id(_id); end
  def itc_team_id(_id); end
  def team_id(_id); end
  def default_platform(_platform); end
  def platform(_platform); end
  def sh(_command); end
  def update_code_signing_settings(**_settings); end
end

abort('Usage: check_ios_bundle_ids.rb [--strict]') unless [[], ['--strict']].include?(ARGV)
project = File.read(File.join(IOS, 'Runner.xcodeproj/project.pbxproj'))
appfile = File.read(File.join(IOS, 'fastlane/Appfile'))
fastfile = File.read(File.join(IOS, 'fastlane/Fastfile'))
ids = %w[Runner MeditoWidgetExtension].map { |target| release_id(project, target) }
puts "Release app and widget #{ids.inspect}"

inputs = {
  unset: nil,
  explicit: ids.first,
  empty: '',
  whitespace: "  \t ",
  legacy: 'org.meditofoundation',
  custom: 'org.example.alternate'
}

mismatches = []
inputs.each do |label, input|
  actual = OfflineFastlane.new.probe(input, appfile, fastfile)
  failed = []
  failed << :appfile unless actual[:appfile] == ids.first
  %i[match export].each do |key|
    failed << key unless actual.fetch(key).sort == ids.sort
  end
  mismatches << label unless failed.empty?
  status = failed.empty? ? 'OK' : "MISMATCH(#{failed.join(',')})"
  puts "#{label} #{status} #{actual.inspect}"
end
puts "#{mismatches.size} of #{inputs.size} inputs differ from the Release targets"
exit 1 if (mismatches & %i[unset explicit]).any? || (ARGV.include?('--strict') && mismatches.any?)
