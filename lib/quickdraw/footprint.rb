# frozen_string_literal: true

# Records what each test uses of the project, so a later run can tell which
# tests an edit could affect (see Reuse): the methods and blocks it runs, the
# files it reads and the environment variables it looks up. What config and
# loading files use is shared by every test that runs after it in that worker,
# since they could all depend on what it left behind.
#
# A test can also use what a method kept from another test, such as settings read
# with `@settings ||= load`. So each method that looks as if it keeps something
# is followed (see #follow), and a test that calls it on the same object uses
# whatever it ran, read and looked up when it worked out what it kept.
#
# Gems keep things too, such as translations, or the query an association's
# scope made, and aren't followed. So a file or variable a gem reads, or a block
# outside a method that it calls, is shared by every test after it.
#
# Only the project's own code is traced, by a TracePoint for each of its files,
# so gems and Ruby's own library run at full speed. A call of a traced method
# or block costs about 80ns.
#
# It starts before config loads and runs alongside user code, so it must only
# use core Ruby.
class Quickdraw::Footprint
	# What a test used: its traced calls, packed (see #trace), the paths it
	# read, the names of the environment variables it looked up, and whether it
	# did something this can't follow, so could have used anything.
	Use = Struct.new(:calls, :reads, :variables, :anything)
	NOTHING = Use.new("".b.freeze, [].freeze, [].freeze, false).freeze

	# A call is an integer: its file's number, then this many bits for its line.
	LINE_BITS = 32

	# Lines that may keep what they work out. An object that has any of these is
	# followed, but a class or module, which outlives tests, with any of the
	# second too. Not every object, since most assign variables as they start.
	KEEPING = /\|\|=|defined\?[( ]\s*@|instance_variable_defined\?/
	ASSIGNING = /(?:@\w+|\$\w+|\])\s*=(?![=~>])|\.fetch\b/

	# Objects followed before forgetting those that have gone.
	MOST_KEEPERS = 10_000

	TEST_FILE = /\.test\.rb\z/

	# Gems that only return what they read, and may be newer than Ruby's own.
	READERS = %r{/gems/(?:csv|erb|fileutils|json|pathname|psych|tempfile|yaml)-[^/]+/}

	# Directories, relative to the project, that programs write to as they run,
	# so what tests read there isn't the project's source.
	WRITTEN = %r{\A(?:\.quickdraw|\.git|tmp|log|coverage)/}

	# Environment variables that say how the run or terminal is set up, which
	# differ between runs of the same code.
	RUN_VARIABLES = /\A(?:QUICKDRAW_(?:WORKER|SCAN|DEBUGGING)|BUNDLER?_.*|RUBYOPT|RUBYLIB|TEST_ENV_NUMBER|SEED|TERM|COLORTERM|TERM_.*|NO_COLOR|FORCE_COLOR|COLUMNS|LINES|PWD|OLDPWD|SHLVL|TMPDIR|_)\z/

	class << self
		# The one that's recording in this process, which the hooks below tell.
		attr_reader :current

		def supported? = RUBY_ENGINE == "ruby" && Process.respond_to?(:fork) && !ENV["RUBY_BOX"]

		def start
			@current = new.tap(&:start)
		end

		def stop
			@current&.stop
			@current = nil
		end

		# Other Ractors can't reach it, but starting one counts as using anything.
		def notice
			yield @current if (!defined?(Ractor) || Ractor.current.equal?(Ractor.main)) && @current
		end
	end

	module FileReads
		[:read, :binread, :readlines, :foreach, :sysopen].each do |name|
			define_method(name) do |path, *arguments, **options, &block|
				Quickdraw::Footprint.notice { |footprint| footprint.opened(path, (name == :sysopen) ? arguments.first : "r") }
				super(path, *arguments, **options, &block)
			end
		end
	end

	module FileOpens
		def initialize(path, *arguments, **options, &block)
			Quickdraw::Footprint.notice { |footprint| footprint.opened(path, arguments.first || options[:mode]) }
			super
		end
	end

	module KernelOpens
		private def open(path, *arguments, **options, &block)
			Quickdraw::Footprint.notice { |footprint| footprint.opened(path, arguments.first || options[:mode]) }
			super
		end
	end

	module VariableReads
		[:[], :fetch, :key?, :include?, :has_key?, :member?, :values_at, :slice].each do |name|
			define_method(name) do |*names, &block|
				Quickdraw::Footprint.notice do |footprint|
					# Only fetch takes anything but names, and its default comes second.
					((name == :fetch) ? names.first(1) : names).each { |it| footprint.looked_up(it) }
				end

				super(*names, &block)
			end
		end
	end

	# Leaks::ProcessStarts notices the others. These wait for their process, so
	# can't leak it.
	module Commands
		private def system(...)
			Quickdraw::Footprint.notice(&:used_anything)
			super
		end

		private def `(command)
			Quickdraw::Footprint.notice(&:used_anything)
			super
		end
	end

	# For methods of an object that start something this can't follow.
	def self.noticing(*names)
		Module.new do
			names.each do |name|
				define_method(name) do |*arguments, **options, &block|
					Quickdraw::Footprint.notice(&:used_anything)
					super(*arguments, **options, &block)
				end
			end
		end
	end

	def initialize
		@calls = {}
		@reads = {}
		@variables = {}
		@anything = false

		# What's shared since it was last reported.
		@shared_calls = {}
		@shared_reads = {}
		@shared_variables = {}
		@shared_files = {}
		@shared_anything = false

		# What gems have used that's already shared, and the files they've read in
		# this test, and those compiled from something else, such as templates.
		@gem_calls = {}
		@gem_variables = {}
		@gem_reads = {}
		@evaluated = {}

		# Every file traced, by number, and how many have been reported.
		@files = []
		@numbers = {}
		@reported_files = 0

		@trace_points = []
		@tracked = {}
		@entries = []
		@uses = nil

		# Files compiled after booting, and the fiber loading one, if one could be.
		@loadable = {}
		@loading = nil
		@booted = false

		# What each followed method of each object has used, by its call. The map
		# holds neither, so @kept keeps them while it does.
		@keepers = ObjectSpace::WeakMap.new
		@kept = []
		@most_kept = MOST_KEEPERS
		# Those running now, innermost last, and those this test has called.
		@keeping = []
		@kept_uses = {}.compare_by_identity
	end

	def start
		@roots = [Quickdraw::ROOT, File.realpath(Quickdraw::ROOT)].uniq.map { |root| "#{root}/" }
		@outside = libraries
		@ruby_and_quickdraw = ["#{RbConfig::CONFIG['rubylibdir']}/", "#{Quickdraw::LIB}/"]

		# Loaded too soon to be traced, as Quickdraw's own files are when it tests itself.
		$LOADED_FEATURES.each do |path|
			(name = track(path)) && @shared_reads[name] = true
		end

		install_hooks
		@compiled = TracePoint.new(:script_compiled) { |point| compiled(point.instruction_sequence) }
		@compiled.enable
	end

	def stop
		@compiled.disable
		@trace_points.each(&:disable)
		@trace_points.clear
	end

	# In a worker, before its after_forking callbacks: starting it was noticed as
	# starting a process.
	def forked
		@anything = false
	end

	# Everything used so far is shared. Called once a worker is ready to load
	# its first test file.
	def booted
		share_all
		@booted = true
	end

	# What's been used since the last call was by the test at `index` in the file
	# being run, or by loading that file, if nil.
	def finish(index)
		@loading = nil
		share_gem_reads unless @gem_reads.empty?
		use = take
		report_shared
		@anything = false

		unless index
			@entries << [:load, use.to_a]
			return
		end

		@uses ||= {}.tap { |uses| @entries << [:tests, uses] }
		(@uses[use] ||= []) << index
	end

	# What's been recorded since last taken, to send to Reuse::Recorder, as
	# [files' names, entries], in the order it happened.
	def take_entries
		files = @files.drop(@reported_files)
		@reported_files = @files.size
		entries = @entries.map { |kind, value| (kind == :tests) ? [kind, value.map { |use, indices| [use.to_a, indices] }] : [kind, value] }
		@entries = []
		@uses = nil
		[files, entries]
	end

	# From the hooks above.
	def opened(path, mode)
		path = path.to_path if path.respond_to?(:to_path)
		return unless String === path
		return if @reading
		return used_anything if path.start_with?("|")
		return if writing?(mode)

		name = track(File.expand_path(path)) or return
		return if name.start_with?("/") || WRITTEN.match?(name)

		@gem_reads[name] = true if @booted && by_gem?
		@reads[name] = true
		@keeping.each { |kept| kept[1][name] = true } unless @keeping.empty?
		@shared_reads[name] = true if @loading && loading?
	end

	def looked_up(name)
		return if !(String === name) || RUN_VARIABLES.match?(name)

		@shared_variables[name] = @gem_variables[name] = true if @booted && !@gem_variables.key?(name) && by_gem?
		@variables[name] = true
		@keeping.each { |kept| kept[2][name] = true } unless @keeping.empty?
		@shared_variables[name] = true if @loading && loading?
	end

	# While booting, only by the project's own code, since gems often run a
	# program to see what the machine has.
	def used_anything
		return unless @booted || started_by_project?

		@anything = true
		@keeping.each { |kept| kept[3] = true }
		@shared_anything = true if @loading && loading?
	end

	private def install_hooks
		IO.singleton_class.prepend(FileReads)
		File.prepend(FileOpens)
		Kernel.prepend(KernelOpens, Commands)
		Kernel.singleton_class.prepend(self.class.noticing(:system, :`))
		ENV.singleton_class.prepend(VariableReads)
		Ractor.singleton_class.prepend(self.class.noticing(:new)) if defined?(Ractor)
		Quickdraw::Leaks::ProcessStarts.watch unless Quickdraw::Leaks::ProcessStarts.watching?
		Quickdraw::Leaks::ProcessStarts.on_start = -> { self.class.notice(&:used_anything) }
	end

	# Where gems and Ruby's library are. A path gem is the project's own code,
	# even outside its directory.
	private def libraries
		config = RbConfig::CONFIG
		directories = config.values_at("rubylibprefix", "rubylibdir", "sitedir", "vendordir", "archdir").compact
		directories.concat(Gem.path) if defined?(Gem)
		# Unless this is Quickdraw's own suite.
		directories << Quickdraw::LIB unless Quickdraw::LIB == "#{Quickdraw::ROOT}/lib"

		directories.flat_map { |directory| [directory, (File.realpath(directory) if File.exist?(directory))] }.compact.uniq.map { |directory| "#{directory}/" }
	end

	# The name of a file of the project's own, which is its path relative to
	# the project if it's in it, or nil for any other.
	private def track(path)
		@tracked.fetch(path) do
			root = @roots.find { |it| path.start_with?(it) }
			tracked = path.start_with?("/") && !path.start_with?(*@outside)
			@tracked[path] = (root ? path.delete_prefix(root) : path if tracked)
		end
	end

	# Called with each file as it's compiled, before it runs, and each string
	# evaluated, which has no absolute path but can be given a file's.
	private def compiled(iseq)
		file = iseq.absolute_path
		path = file || iseq.path
		return if path.start_with?("(", "<")

		name = track(File.expand_path(path)) or return

		# Only its own tests can use a test file, all of it, and it's run as a
		# whole. One another loads is shared, like any other file.
		if TEST_FILE.match?(name)
			@reads[name] = true
			@shared_reads[name] = true if @loading && loading?
			return
		end

		if file
			@shared_files[name] = true

			if @booted
				@loadable[file] = true
				@loading ||= Fiber.current
			end
		else
			@evaluated[name] = true
		end

		trace(iseq, name)
	end

	private def trace(iseq, name)
		number = @numbers[name] ||= @files.push(name).size - 1
		base = number << LINE_BITS
		calls = @calls
		keeping = @keeping

		trace_point = TracePoint.new(:call, :b_call) do |point|
			call = base | point.lineno
			# Outside a method, so nothing has called it by name.
			@shared_calls[call] = @gem_calls[call] = true if @booted && !calls.key?(call) && point.method_id.nil? && !@gem_calls.key?(call) && by_gem?
			calls[call] = true
			keeping.each { |kept| kept[0][call] = true } unless keeping.empty?
			@shared_calls[call] = true if @loading && !@shared_calls.key?(call) && loading?
		end

		trace_point.enable(target: iseq)
		@trace_points << trace_point
		follow_keepers(iseq, base)
	rescue ArgumentError
		# There's nothing in it to call.
		nil
	end

	# Follows the methods in `iseq` with lines that may keep something.
	private def follow_keepers(iseq, base)
		return unless iseq.absolute_path

		keeping = {}
		assigning = {}

		# Reading it here isn't the test's use of it.
		@reading = true

		File.foreach(iseq.absolute_path, mode: "rb").with_index(1) do |line, number|
			if KEEPING.match?(line) then keeping[number] = true
			elsif ASSIGNING.match?(line) then assigning[number] = true
			end
		end

		@reading = false

		follow_methods(iseq, base, keeping, assigning) if keeping.any? || assigning.any?
	rescue SystemCallError
		@reading = false
	end

	# Returns the lines of `iseq`, with those of what's in it.
	private def follow_methods(iseq, base, keeping, assigning)
		events = iseq.trace_points
		lines = events.map(&:first)
		iseq.each_child { |child| lines.concat(follow_methods(child, base, keeping, assigning)) }

		if events.any? { |_line, event| event == :call }
			if lines.any? { |line| keeping.key?(line) } then follow(iseq, base, false)
			elsif lines.any? { |line| assigning.key?(line) } then follow(iseq, base, true)
			end
		end

		lines
	end

	private def follow(iseq, base, only_modules)
		keeping = @keeping

		trace_point = TracePoint.new(:call, :return) do |point|
			next if only_modules && !(Module === point.self)

			if point.event == :call
				kept = kept_by(point.self, base | point.lineno)
				@kept_uses[kept] = true
				keeping << kept
			else
				keeping.pop
			end
		end

		trace_point.enable(target: iseq)
		@trace_points << trace_point
	end

	# What `object` used to work out what it keeps in the method called by
	# `call`, so far: [calls, paths, variables, anything].
	private def kept_by(object, call)
		methods = @keepers[object]

		unless methods
			if @kept.size >= @most_kept
				@kept = @keepers.values
				@most_kept = [@kept.size * 2, MOST_KEEPERS].max
			end

			@keepers[object] = methods = {}
			@kept << methods
		end

		methods[call] ||= [{}, {}, {}, false]
	end

	# Whether the project is loading a file, other than a test file, now. Taking
	# the stack is slow, but it's only taken between a file being compiled and
	# the first call after it has loaded. A file's calls from another thread or
	# fiber can't be told from the test's, so count.
	private def loading?
		return true unless Fiber.current.equal?(@loading)
		return true if caller_locations.any? { |location| location.label in "<top (required)>" | "<main>" and @loadable.key?(location.absolute_path) }

		@loading = nil
		false
	end

	# Whether a gem is what called the hook or trace point this is called from.
	private def by_gem?
		Thread.each_caller_location do |location|
			path = location.absolute_path or next
			next if path.start_with?(*@ruby_and_quickdraw) || READERS.match?(path)

			return track(path).nil?
		end

		false
	end

	# A template a gem reads and then compiles is traced, so each test that
	# renders it is seen to.
	private def share_gem_reads
		@gem_reads.each_key { |name| @shared_reads[name] = true unless @evaluated.key?(name) }
		@gem_reads.clear
	end

	private def started_by_project?
		caller = caller_locations.find { |location| (path = location.absolute_path) && !path.start_with?("#{Quickdraw::LIB}/quickdraw/") }
		!!(caller && track(caller.absolute_path))
	end

	private def writing?(mode)
		case mode
		in String then mode.start_with?("w", "a") && !mode.include?("+")
		in Integer then mode.anybits?(File::WRONLY)
		else false
		end
	end

	private def take
		@keeping.clear
		use_kept unless @kept_uses.empty?
		watch_terminals if !@watching_terminals && defined?(::PTY)
		return NOTHING if @calls.empty? && @reads.empty? && @variables.empty? && !@anything

		use = Use.new(@calls.keys.pack("w*"), @reads.keys, @variables.keys, @anything)
		@calls.clear
		@reads.clear
		@variables.clear
		use
	end

	# Adds what the methods this test called had used, in whichever test.
	private def use_kept
		@kept_uses.each_key do |calls, reads, variables, anything|
			@calls.merge!(calls)
			@reads.merge!(reads)
			@variables.merge!(variables)
			@anything ||= anything
		end

		@kept_uses.clear
	end

	# PTY starts processes in C, and isn't there to hook until it's required, by
	# when this test may have used it.
	private def watch_terminals
		::PTY.singleton_class.prepend(self.class.noticing(:spawn, :getpty))
		@watching_terminals = true
		@anything = true
	end

	private def share_all
		@shared_calls.merge!(@calls)
		@shared_reads.merge!(@reads)
		@shared_variables.merge!(@variables)
		@shared_anything ||= @anything
		@calls.clear
		@reads.clear
		@variables.clear
		@anything = false
		@gem_reads.clear
		@keeping.clear
		@kept_uses.clear
	end

	private def report_shared
		return if @shared_calls.empty? && @shared_reads.empty? && @shared_variables.empty? && @shared_files.empty? && !@shared_anything

		@entries << [:shared, [@shared_calls.keys.pack("w*"), @shared_reads.keys, @shared_variables.keys, @shared_anything, @shared_files.keys]]
		@uses = nil
		[@shared_calls, @shared_reads, @shared_variables, @shared_files].each(&:clear)
		@shared_anything = false
	end
end
