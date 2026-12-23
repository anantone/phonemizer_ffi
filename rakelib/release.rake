# frozen_string_literal: true

# rake release (bundler/gem_tasks): builds the package into pkg/, tags vX.Y.Z,
# pushes the branch and the tag, publishes on rubygems.org. Two additions,
# before anything is pushed:
# - the pre-release checks (CHECKS below); a failure stops everything,
#   nothing is pushed or published;
# - after the remote that Bundler pushes (the branch's, or origin), the other
#   remotes get the branch and the tag.
# The same file in phonemizer and phonemizer_ffi; a translation of
# publication.rake in claudel and scansion: a change goes into all four.
module Release
  module_function

  # The remotes other than the one Bundler pushed.
  def other_remotes(remote)
    remote ||= Bundler::GemHelper.instance.send(:default_remote)
    `git remote`.split - [remote]
  end

  def push(remote, branch, tag)
    system('git', 'push', remote, "refs/heads/#{branch}", exception: true)
    system('git', 'push', remote, "refs/tags/#{tag}", exception: true)
  end
end

CHECKS = %i[default other_rubies].freeze

Rake::Task['release:guard_clean'].enhance(CHECKS)

Rake::Task['release:source_control_push'].enhance do |_, args|
  helper = Bundler::GemHelper.instance
  branch = helper.send(:current_branch)
  Release.other_remotes(args[:remote]).each { |remote| Release.push(remote, branch, helper.send(:version_tag)) }
end
