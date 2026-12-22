# frozen_string_literal: true

module Quickdraw
	module NoBox
		def self.require(...)
			Kernel.require(...)
		end

		def self.const_missing(name)
			Kernel.const_get(name).tap { |it| const_set(name, it) }
		end
	end

	Box = (defined?(Ruby::Box) && ENV["RUBY_BOX"]) ? Ruby::Box.new : NoBox

	LIB = __dir__.freeze
	# Where Quickdraw runs, before a test can change directory.
	ROOT = Dir.pwd.freeze

	autoload :CodeCache, "quickdraw/code_cache"
	autoload :CLI, "quickdraw/cli"
	autoload :Commands, "quickdraw/commands"
	autoload :Watch, "quickdraw/watch"
	autoload :WarmLoaders, "quickdraw/warm_loaders"
	autoload :Replay, "quickdraw/replay"
	autoload :Sampler, "quickdraw/sampler"
	autoload :Profile, "quickdraw/profile"
	autoload :CoverageCollector, "quickdraw/coverage_collector"
	autoload :Changes, "quickdraw/changes"
	autoload :CoverageReport, "quickdraw/coverage_report"
	autoload :CoverageHTML, "quickdraw/coverage_html"
	autoload :Diff, "quickdraw/diff"
	autoload :Inspector, "quickdraw/inspector"
	autoload :Test, "quickdraw/test"
	autoload :Timer, "quickdraw/timer"
	autoload :Loader, "quickdraw/loader"
	autoload :Worker, "quickdraw/worker"
	autoload :Watchdog, "quickdraw/watchdog"
	autoload :Debugger, "quickdraw/debugger"
	autoload :Capture, "quickdraw/capture"
	autoload :Leaks, "quickdraw/leaks"
	autoload :Channel, "quickdraw/channel"
	autoload :Platform, "quickdraw/platform"
	autoload :Reporters, "quickdraw/reporters"
	autoload :Outcome, "quickdraw/outcome"
	autoload :Flake, "quickdraw/flake"
	autoload :Timings, "quickdraw/timings"
	autoload :Timeline, "quickdraw/timeline"
	autoload :Counters, "quickdraw/counters"
	autoload :Rails, "quickdraw/rails"
	autoload :Browser, "quickdraw/browser"
	autoload :History, "quickdraw/history"
	autoload :HistoryProcess, "quickdraw/history_process"
	autoload :Footprint, "quickdraw/footprint"
	autoload :Reuse, "quickdraw/reuse"
	autoload :Filter, "quickdraw/filter"
	autoload :WorkerTuner, "quickdraw/worker_tuner"
	autoload :Elastic, "quickdraw/elastic"
	autoload :IdleCPU, "quickdraw/idle_cpu"
	autoload :Assertions, "quickdraw/assertions"
	autoload :Stubs, "quickdraw/stubs"
	autoload :Spy, "quickdraw/spy"
	autoload :Choices, "quickdraw/choices"
	autoload :Generator, "quickdraw/generator"
	autoload :Generators, "quickdraw/generators"
	autoload :Property, "quickdraw/property"
	autoload :Mutation, "quickdraw/mutation"
	autoload :Fuzz, "quickdraw/fuzz"
	autoload :WorkerPool, "quickdraw/worker_pool"
	autoload :Coordinator, "quickdraw/coordinator"
	autoload :Configuration, "quickdraw/configuration"
	autoload :HTMLPrettifier, "quickdraw/html_prettifier"
	autoload :BasicTest, "quickdraw/basic_test"

	# Each test's stats are sent as one array of integers: wall time for each of
	# PHASES, then CPU time, GC time and allocations for the whole test. Times are
	# in nanoseconds; the coordinator converts them to seconds when they arrive.
	# Marshal writes floats as decimal text, so sending float seconds made every
	# result four times slower to send.
	PHASES = ["setup", "test", "teardown"].freeze
	STATS = [*PHASES, "cpu", "gc", "allocations"].freeze

	# A test as a file defines it. `block` is nil for a pending test, which is
	# why the line is kept separately. `after_tests` is whether
	# BasicTest.after_tests defined it.
	Definition = Data.define(:test_class, :description, :block, :timeout, :line, :mutation, :after_tests)

	# Raised in a worker on Ctrl-C. Not an Interrupt or StandardError, so tests
	# can't rescue it by accident; their teardown and deferred blocks still run.
	class Interrupted < Exception; end

	Null = Object.new.freeze

	def self.configure(&)
		yield Config
		Config.freeze
	end

	# Collects the tests defined while loading the test file at `path`.
	# `test_files` is a Hash keyed by the paths of every selected test file.
	def self.collect_tests(path, test_files)
		@loading = path
		@test_files = test_files
		@tests = []
		yield
		@tests
	ensure
		@loading = @test_files = @tests = nil
	end

	# Frames looked through first for the file being required (see .register).
	NEAR_FRAMES = 16

	def self.register(test)
		raise "Tests can only be defined while Quickdraw loads a test file." unless @tests

		# Nearly every test is defined in the body of a class in the file being
		# loaded. Nothing that file requires can be running beneath that body,
		# so the test belongs to the file. Taking the one frame that called
		# `test` is several times quicker than taking a backtrace.
		return @tests << test if body?(caller_locations(2, 1)&.first)

		# Tests defined by another selected test file that this one requires
		# belong to that file. Quickdraw loads it separately. The file being
		# required is usually a few frames up, so the whole backtrace, which is
		# slow to take, is only taken if it isn't.
		if @test_files.size > 1
			file = (top_required(caller_locations(1, NEAR_FRAMES)) || top_required(caller_locations))&.path
			return if file && file != @loading && @test_files.key?(file)
		end

		@tests << test
	end

	# The line of the file being loaded that defines a test with `block`: the
	# block's, or for a block from a helper elsewhere, the line calling it.
	def self.defining_line(block)
		path, line = block.source_location
		return line if path == @loading

		caller_locations.find { |location| location.path == @loading }&.lineno || line
	end

	# Whether the frame is the top level of the file being loaded or the body of
	# a class or module in it. A method or block isn't, since a file that one
	# requires could be calling it.
	private_class_method def self.body?(location)
		location&.path == @loading && location.label.start_with?("<class:", "<module:", "<top (required)>", "<main>")
	end

	# JRuby labels a required file's top level <main>.
	private_class_method def self.top_required(locations)
		locations&.find { |location| location.label in "<top (required)>" | "<main>" }
	end

	# Deletes a file, or a directory and everything in it, without following
	# symlinks. Core Ruby only, since it runs alongside user code (fileutils
	# would leak into tests).
	def self.remove_tree(path)
		# A trailing slash would make File.symlink? see the link's target.
		remove_entry(path.sub(%r{(?<=.)/+\z}, ""))
	end

	# Without matching the path, since a name in the tree may not be valid UTF-8.
	private_class_method def self.remove_entry(path)
		if File.directory?(path) && !File.symlink?(path)
			# A read-only directory's entries can't be deleted until it's writable.
			File.chmod(File.stat(path).mode | 0o700, path)
			Dir.each_child(path) { |child| remove_entry(File.join(path, child)) }
			Dir.rmdir(path)
		else
			File.delete(path)
		end
	rescue Errno::ENOENT
		nil
	end

	# TMPDIR, if it's a writable directory, or /tmp. Not Dir.tmpdir, whose
	# library loaders and tests would inherit.
	def self.temporary_directory
		directory = ENV.fetch("TMPDIR", "")
		(File.directory?(directory) && File.writable?(directory)) ? File.expand_path(directory) : "/tmp"
	end

	# 64-bit FNV-1a. Unlike String#hash, it's the same in every process and run.
	def self.stable_hash(string)
		string.each_byte.reduce(0xcbf29ce484222325) do |hash, byte|
			((hash ^ byte) * 0x100000001b3) & 0xffffffffffffffff
		end
	end

	# Freezes `value` and the strings, arrays and hashes in it, so a Ractor can
	# share it, as Ractor.make_shareable would, without needing Ractor, which
	# not every Ruby has.
	def self.deep_freeze(value)
		case value
		in Array then value.each { |item| deep_freeze(item) }
		in Hash then value.each { |pair| pair.each { |part| deep_freeze(part) } }
		else nil
		end

		value.freeze
	end

	# The string as valid UTF-8, with anything invalid or unmappable replaced.
	# Binary strings, such as ARGV without a UTF-8 locale, are taken to be UTF-8.
	def self.utf8(string)
		case string.encoding
		in Encoding::UTF_8
			string.scrub
		in Encoding::BINARY | Encoding::US_ASCII
			String.new(string, encoding: Encoding::UTF_8).scrub
		else
			string.encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
		end
	end

	# A copy without subclass or instance variables, which may not survive Marshal.
	def self.plain_string(value)
		String.new(value.to_s)
	end

	# A copy of `value` made of nil, booleans, numbers, strings, symbols, arrays
	# and hashes, which a worker can send to the coordinator, since it doesn't
	# load user code. Raises for anything else.
	def self.plain_copy(value)
		case value
		in nil | true | false | Integer | Float | Symbol then value
		in String then String.new(value)
		in Array then value.map { |item| plain_copy(item) }
		in Hash then value.to_h { |key, item| [plain_copy(key), plain_copy(item)] }
		else raise ::ArgumentError, "Expected plain data (nil, true, false, numbers, strings, symbols, and arrays and hashes of them), not #{value.class}."
		end
	end

	def self.serialize_error(error)
		{
			"name" => plain_string(error.class.name),
			"message" => plain_string(error.message),
			"backtrace" => (error.backtrace || []).map { |frame| plain_string(frame) },
		}
	end

	# Runs the block in a forked process and returns its Marshal-able result, so
	# anything it requires stays out of the processes that run tests. If the child
	# exits without a result (e.g. after printing --help), the parent exits with
	# the child's status.
	def self.isolate
		return yield unless Process.respond_to?(:fork)

		reader, writer = IO.pipe

		pid = Process.fork do
			reader.close
			writer.write(Marshal.dump(yield))
			$stdout.flush
			$stderr.flush
			exit!(0)
		end

		writer.close
		data = reader.read
		reader.close
		_, status = Process.wait2(pid)

		exit(status.exitstatus || 1) if data.empty?

		Marshal.load(data)
	end

	# Before anything else loads one of Quickdraw's files.
	CodeCache.install

	Config = Configuration.new
end
