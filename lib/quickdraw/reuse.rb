# frozen_string_literal: true

# Works out which tests' last results still stand, so a plain run can leave
# them out: those that passed, where nothing they used has changed since. A
# worker's Footprint says what each test used, and this keeps it, as a
# fingerprint of each thing used, in .quickdraw/reuse.
#
# A Ruby file is fingerprinted in parts (see Source): each method and block,
# which only the tests that ran it depend on, and what's left, such as
# constants, `include`s and the names of its methods, which every test that ran
# once it had loaded does. Any other file is fingerprinted whole. Where it
# can't tell what a change affects, it runs everything.
#
# It loads digest, prism and git's list of files, so only ever runs in a
# throwaway process, or the history's (see HistoryProcess).
module Quickdraw::Reuse
	extend self

	autoload :Source, "quickdraw/reuse/source"
	autoload :Snapshot, "quickdraw/reuse/snapshot"
	autoload :Fingerprints, "quickdraw/reuse/fingerprints"
	autoload :Recorder, "quickdraw/reuse/recorder"
	autoload :Selection, "quickdraw/reuse/selection"

	# Changed when what's kept is, so what another version kept isn't read.
	FORMAT = 1

	# What's kept.
	#
	# `fingerprints` are of everything tests used, which the rest refer to by
	# index. `shared` are what tests that ran at some point in a worker share, as
	# [index of the one before it, packed fingerprints]. `files` are by path, as
	# { keys:, together:, tests: { key => [shared index, packed fingerprints of
	# what loading the file used, and of what the test did] } }, where `together`
	# files' tests run all or none (see BasicTest.after_tests). `snapshot` is
	# the project's files (see Snapshot) and `sources` their parsed Sources, by
	# digest, so unchanged ones needn't be read again. `left_out` are the
	# browser test files the run left out.
	State = Struct.new(:format, :fingerprints, :shared, :files, :snapshot, :sources, :left_out) do
		def self.empty = new(FORMAT, [], [], {}, {}, {}, [])
	end

	def path(history_path) = File.join(File.dirname(history_path), "reuse")

	def read(history_path)
		state = Marshal.load(File.binread(path(history_path)))
		(State === state && state.format == FORMAT) ? state : State.empty
	rescue SystemCallError, ArgumentError, TypeError, NameError
		# Missing, cut short, or from another version of Quickdraw.
		State.empty
	end

	def write(history_path, state)
		temporary = "#{path(history_path)}.#{Process.pid}"
		File.binwrite(temporary, Marshal.dump(state))
		File.rename(temporary, path(history_path))
	end

	def forget(history_path)
		File.delete(path(history_path))
	rescue Errno::ENOENT
		nil
	end

	# Forgets the results of tests with `keys`, which didn't pass in a run that
	# didn't record what tests used.
	def drop(history_path, keys)
		return unless keys.any? && File.exist?(path(history_path))

		state = read(history_path)
		dropped = state.files.each_value.sum { |file| keys.count { |key| file[:tests].delete(key) } }
		write(history_path, state) if dropped > 0
	end

	# What a run of `files` can leave out (see Selection#call), or nil outside
	# git, which says what the project's files are.
	def select(history_path, files)
		Quickdraw::History.wait_for_writer(history_path)
		state = nil
		snapshot = Snapshot.take { (state = read(history_path)).snapshot } or return
		Selection.new(state, snapshot).call(files)
	end
end
