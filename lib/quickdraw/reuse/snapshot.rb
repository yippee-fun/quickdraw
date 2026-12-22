# frozen_string_literal: true

require "digest"

# The project's files, as git lists them (tracked, or untracked but not
# ignored), and the environment, as they were at one moment.
#
# Taken before a run loads anything, so a file edited while the run starts is
# recorded as it was before, and so counts as changed next time, not as
# something the tests have passed with.
class Quickdraw::Reuse::Snapshot
	# Its signature is what stat says of it, which changes whenever it's written.
	# `settled` is whether it had been left alone long enough for the next write
	# to give it another signature, since clocks tick a few milliseconds apart.
	Entry = Struct.new(:signature, :digest, :settled)

	SETTLING_TIME = 100_000_000

	# How far a file's times can be behind the clock.
	TICK = 10_000_000

	# Lockfiles count even where git ignores them, as many gems do.
	LOCKFILES = ["Gemfile.lock", "gems.locked"].freeze

	# Yields for an earlier snapshot's files, while git lists the files now.
	# Those that haven't changed since aren't read again. Nil outside git.
	# `taken_at` is when the run started, if it may already be loading files.
	def self.take(taken_at = now)
		git = IO.popen(["git", "-c", "core.quotePath=false", "ls-files", "--cached", "--others", "--exclude-standard", "-z"], err: File::NULL)
		known = yield
		listed = git.read
		git.close
		return unless $?.success?

		files = {}

		[*Quickdraw.utf8(listed).split("\0"), *LOCKFILES].each do |path|
			next if files.key?(path) || path.start_with?(".quickdraw/")

			entry = entry(path, known[path], taken_at)
			files[path] = entry if entry
		end

		new(files, taken_at)
	rescue Errno::ENOENT
		nil
	end

	def self.now = Process.clock_gettime(Process::CLOCK_REALTIME, :nanosecond)

	def self.entry(path, known, now)
		stat = File.stat(path)
		return unless stat.file?

		signature = signature(stat)
		return known if known&.settled && known.signature == signature

		Entry.new(signature, digest(File.binread(path)), now - signature.drop(1).max > SETTLING_TIME)
	rescue SystemCallError
		# Deleted, or a dangling symlink.
		nil
	end

	def self.signature(stat)
		[stat.size, nanoseconds(stat.mtime), nanoseconds(stat.ctime)]
	end

	def self.digest(content) = Digest::SHA256.digest(content).byteslice(0, 16)

	private_class_method def self.nanoseconds(time) = (time.to_i * 1_000_000_000) + time.nsec

	def initialize(files, taken_at)
		@files = files
		@taken_at = taken_at
		@environment = ENV.to_h
		@others = {}
	end

	attr_reader :files, :environment

	# The digest of any file, in the project's list or not, or nil if there's none.
	def digest(path)
		if (entry = @files[path])
			entry.digest
		else
			@others.fetch(path) { @others[path] = self.class.entry(path, nil, @taken_at)&.digest }
		end
	end

	# Whether a file has been written since this was taken.
	def changed_since?(path)
		stat = File.stat(path)
		signature = self.class.signature(stat)
		entry = @files[path]
		(!entry.nil? && entry.signature != signature) || signature.drop(1).max >= @taken_at - TICK
	rescue SystemCallError
		@files.key?(path)
	end
end
