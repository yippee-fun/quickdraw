# frozen_string_literal: true

# Quickdraw's own files compiled, kept between runs, since compiling them takes
# longer than anything else a small run does. Never the project's files: those
# change, and compiling them is what bootsnap is for.
#
# It's one file per Ruby and copy of Quickdraw, in the user's cache directory
# rather than the project's, so every project shares it. A file whose size or
# modification time has changed is compiled as usual, until the next run that
# finishes writes them all again.
#
# Loaded first, in processes that run user code, so it must only use core Ruby.
module Quickdraw::CodeCache
	# Changes when the format of the file does.
	FORMAT = 1

	# What Ruby calls with each path it's about to load, for code compiled
	# earlier, or nil to compile it. Bootsnap's, once set up, comes before it.
	module LoadISeq
		def load_iseq(path) = Quickdraw::CodeCache.fetch(path)
	end

	class << self
		# Reads the file, if there is one, and has Ruby load from it.
		def install
			return unless available?

			@files = read
			# Ruby undefines load_iseq there, so extending it would do nothing.
			RubyVM::InstructionSequence.singleton_class.prepend(LoadISeq)
			@installed = true
		end

		# The file's compiled code, or nil if it isn't one of Quickdraw's, or has changed.
		def fetch(path)
			return unless path.start_with?(Quickdraw::LIB)

			size, modified_at, code = @files[path]

			unless code && current?(path, size, modified_at)
				@stale = true
				return
			end

			# Code loaded this way has no coverage.
			return if defined?(::Coverage) && ::Coverage.running?

			RubyVM::InstructionSequence.load_from_binary(code)
		rescue RuntimeError
			# Another build of the same Ruby compiled it.
			@stale = true
			nil
		end

		# Compiles every file for later runs, if this one compiled any. Not on
		# CI, where there's rarely a later run to use them.
		def save
			return unless @installed && @stale && !ENV.key?("CI")

			# Before compiling, which takes far longer than finding it can't be written.
			create_directory
			temporary = "#{path}.#{Process.pid}"

			File.open(temporary, "wb") do |io|
				data = Marshal.dump(compile)
				io << [data.bytesize].pack("Q>") << data
			end

			# Renamed into place, since other runs may be reading it.
			File.rename(temporary, path)
			@stale = false
		rescue SystemCallError
			# Such as a read-only home directory. It's only slower without it.
			nil
		end

		# Where the file is, or nil without a home directory.
		def path
			directory = ENV["XDG_CACHE_HOME"]
			directory = File.join(Dir.home, ".cache") unless directory&.start_with?("/")
			copy = Quickdraw.stable_hash(Quickdraw::LIB).to_s(16)

			File.join(directory, "quickdraw", "code-#{FORMAT}-#{RUBY_VERSION}-#{RUBY_REVISION[0, 10]}-#{RUBY_PLATFORM}-#{copy}")
		rescue ArgumentError
			nil
		end

		private def available?
			RUBY_ENGINE == "ruby" && !ENV["RUBY_BOX"] && !RubyVM::InstructionSequence.respond_to?(:load_iseq) && !!path
		end

		# The data's length comes first, in case a write was cut short, since
		# Ruby can crash loading damaged code.
		private def read
			data = File.binread(path)
			return {} unless data.unpack1("Q>") == data.bytesize - 8

			Marshal.load(data.byteslice(8..))
		rescue SystemCallError
			{}
		end

		private def compile
			Dir[File.join(Quickdraw::LIB, "**", "*.rb")].to_h do |file|
				stat = File.stat(file)
				[file, [stat.size, nanoseconds(stat), RubyVM::InstructionSequence.compile_file(file).to_binary]]
			end
		end

		private def create_directory
			missing = []
			directory = File.dirname(path)

			until File.directory?(directory)
				missing.unshift(directory)
				directory = File.dirname(directory)
			end

			missing.each do |parent|
				Dir.mkdir(parent, 0o700)
			rescue Errno::EEXIST
				nil
			end
		end

		private def current?(path, size, modified_at)
			stat = File.stat(path)
			stat.size == size && nanoseconds(stat) == modified_at
		end

		private def nanoseconds(stat) = (stat.mtime.to_i * 1_000_000_000) + stat.mtime.nsec
	end
end
