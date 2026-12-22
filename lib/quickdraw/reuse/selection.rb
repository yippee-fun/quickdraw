# frozen_string_literal: true

# Chooses the tests whose last results still stand, from what's kept (see
# Reuse::State) and the project as it is now.
class Quickdraw::Reuse::Selection
	def initialize(state, snapshot)
		@state = state
		@snapshot = snapshot
		@fingerprints = Quickdraw::Reuse::Fingerprints.new(snapshot, state.sources)
	end

	# { files: those of `files` with a test to run, keys: { key => true } for
	# the tests to leave out of them, tests: how many are left out in all,
	# reason: why every test has to run, if one change affects them all, and
	# snapshot:, for the run to record against, dumped, since loading it loads
	# digest, which mustn't reach the processes that run tests }.
	def call(files)
		@stale = stale
		@stale_shared = stale_shared
		keys = {}
		count = 0

		remaining = files.reject do |path|
			file = @state.files[File.expand_path(path).delete_prefix("#{Dir.pwd}/")] or next
			reusable = file[:tests].filter_map { |key, (shared, used)| key unless @stale_shared[shared] || stale?(used) }
			next if reusable.empty? || (file[:together] && reusable.size < file[:keys].size)

			count += reusable.size
			next true if reusable.size == file[:keys].size

			reusable.each { |key| keys[key] = true }
			false
		end

		# Browser tests a plain run leaves out, which config says, and it hasn't changed.
		left_out = remaining & @state.left_out if count > 0

		{ files: remaining, keys:, tests: count, left_out: left_out || [], reason: (reason if count.zero?), snapshot: Marshal.dump(@snapshot) }
	end

	# { index => true } for the fingerprints that no longer match.
	private def stale
		# Files something was seen to use, so whatever wasn't doesn't depend on them.
		used = @state.fingerprints.filter_map { |kind, path| [path, true] if kind in :part | :outline | :file }.to_h
		stale = {}

		@state.fingerprints.each_with_index do |fingerprint, index|
			next if fingerprint in [:other, path, _] and used.key?(path)

			stale[index] = true unless @fingerprints.current(fingerprint) == fingerprint
		end

		stale
	end

	# By index: whether anything tests at that point share no longer matches.
	private def stale_shared
		@state.shared.each_with_object([]) do |(before, used), stale|
			stale << ((before ? stale[before] : false) || stale?(used))
		end
	end

	private def stale?(packed)
		return false if @stale.empty?

		(@checked ||= {}).fetch(packed) do
			@checked[packed] = packed.unpack("w*").any? { |index| @stale.key?(index) }
		end
	end

	# Of the first of what every test shares that no longer matches.
	private def reason
		return if @state.files.each_value.none? { |file| file[:tests].any? }

		@state.shared.each do |_before, used|
			index = used.unpack("w*").find { |it| @stale.key?(it) } or next

			case @state.fingerprints[index]
			in [:part | :file | :other, path, *] then return "#{path} changed"
			in [:outline, path, _] then return "#{path} changed outside its methods"
			in [:variable, name, _] then return "#{name} changed in the environment"
			in [:names, _] then return "files were added or deleted"
			in [:project, _] then return "something changed, and config runs other programs"
			in [:runtime, _] then return "Ruby or Quickdraw changed"
			end
		end

		nil
	end
end
