# frozen_string_literal: true

# Keeps what the tests of a run used, for the runs after it. Runs in the
# history's process, once the run is over, so nothing waits for it.
class Quickdraw::Reuse::Recorder
	# What each worker has reported: its files' names by number, the index of
	# what its tests share so far, and what loading each test file used.
	Worker = Struct.new(:files, :shared, :loads)

	# `snapshot` is the project before the run, dumped, from Reuse.select if it
	# had one, or else taken now, of a run that started at `started_at`.
	def initialize(history_path, snapshot, started_at)
		@history_path = history_path
		@snapshot = snapshot ? Marshal.load(snapshot) : Quickdraw::Reuse::Snapshot.take(started_at) { Quickdraw::Reuse.read(history_path).snapshot }
		@footprints = []
	end

	# From a worker (see Footprint#take_entries), for the test file at `path`.
	def add(worker, path, files, entries)
		@footprints << [worker, path, files, entries]
	end

	# `files` are those the run loaded, as { path => { keys:, together: } }, and
	# `passed` has the key of each test that passed, of `ran`, those that ran.
	def save(files:, ran:, passed:, left_out:)
		return unless @snapshot

		old = Quickdraw::Reuse.read(@history_path)
		@fingerprints = Quickdraw::Reuse::Fingerprints.new(@snapshot, old.sources)
		@list = []
		@indices = {}
		@shared = []
		@shared_indices = {}
		@changed = {}
		@calls = {}

		root = share(nil, @fingerprints.everything)
		workers = Hash.new { |hash, worker| hash[worker] = Worker.new([], root, {}) }
		tests = {}

		@footprints.each do |id, path, names, entries|
			worker = workers[id]
			worker.files.concat(names)
			keys = files[path]&.fetch(:keys)

			entries.each do |entry|
				case entry
				in [:shared, [calls, reads, variables, anything, loaded]]
					used = [*loaded.map { |name| @fingerprints.outline(name) }, *used(worker, [calls, reads, variables, anything])]
					worker.shared = share(worker.shared, used)
				in [:load, use]
					worker.loads[path] = [@fingerprints.file(path), *used(worker, use)]
				in [:tests, uses]
					next unless keys

					uses.each do |use, indices|
						packed = pack([*worker.loads.fetch(path), *used(worker, use)])

						indices.each do |index|
							key = keys.fetch(index)
							tests[key] = [worker.shared, packed] if passed.key?(key)
						end
					end
				end
			end
		end

		kept = keep(old, files, ran, tests)
		Quickdraw::Reuse.write(@history_path, Quickdraw::Reuse::State.new(
			Quickdraw::Reuse::FORMAT, @list, @shared, kept, @snapshot.files, sources(old), left_out,
		))
	end

	# This run's files, with what's known of their tests that didn't run, and
	# every other file there still is.
	private def keep(old, files, ran, tests)
		@old = old
		# Its indices, for the old state's, of what's been carried over.
		@old_shared = {}
		@old_packed = {}
		kept = {}

		files.each do |path, file|
			known = old.files.dig(path, :tests) || {}

			kept[path] = file.merge(tests: file[:keys].filter_map do |key|
				value = tests[key] || (carry(known[key]) if known[key] && !ran.key?(key))
				[key, value] if value
			end.to_h)
		end

		old.files.each do |path, file|
			next if kept.key?(path) || !@snapshot.files.key?(path)

			kept[path] = file.merge(tests: file[:tests].transform_values { |test| carry(test) })
		end

		kept
	end

	# A test's entry in the old state, for the new one.
	private def carry(test)
		shared, packed = test
		[carry_shared(shared), @old_packed[packed] ||= pack(unpack_old(packed), settled: true)]
	end

	private def carry_shared(index)
		chain = []

		while index && !@old_shared.key?(index)
			chain << index
			index = @old.shared[index].first
		end

		chain.reverse_each do |link|
			before, packed = @old.shared[link]
			@old_shared[link] = share(before && @old_shared.fetch(before), unpack_old(packed), settled: true)
		end

		@old_shared.fetch(chain.first || index)
	end

	private def unpack_old(packed) = packed.unpack("w*").map { |index| @old.fingerprints.fetch(index) }

	private def used(worker, use)
		calls, reads, variables, anything = use

		used = [
			*calls.unpack("w*").flat_map { |call| calls_of(worker.files.fetch(call >> Quickdraw::Footprint::LINE_BITS), call & ((1 << Quickdraw::Footprint::LINE_BITS) - 1)) },
			*reads.map { |path| @fingerprints.file(path) },
			*variables.map { |name| @fingerprints.variable(name) },
		]
		used << @fingerprints.project if anything
		used
	end

	private def calls_of(path, line)
		@calls[[path, line]] ||= @fingerprints.calls(path, line)
	end

	private def share(before, fingerprints, settled: false)
		link = [before, pack(fingerprints, settled:)]
		@shared_indices[link] ||= @shared.push(link).size - 1
	end

	# Each run's own are checked against the files as they are now, since tests
	# may have loaded what was written after the snapshot. Such a file's
	# fingerprint never matches again.
	private def pack(fingerprints, settled: false)
		fingerprints.uniq.map do |fingerprint|
			fingerprint = [*fingerprint[...-1], :changed] if !settled && changed?(fingerprint)
			@indices[fingerprint] ||= @list.push(fingerprint).size - 1
		end.sort.pack("w*")
	end

	private def changed?(fingerprint)
		return false unless fingerprint in [:part | :outline | :file | :other, path, *]

		@changed.fetch(path) { @changed[path] = @snapshot.changed_since?(path) }
	end

	# Those of files as they are now.
	private def sources(old)
		current = @snapshot.files.each_value.to_h { |entry| [entry.digest, true] }
		old.sources.merge(@fingerprints.sources).select { |digest, _source| current.key?(digest) }
	end
end
