# frozen_string_literal: true

require "digest"

# Fingerprints of what tests use, as the project was at a Snapshot. Each is an
# array of its kind, what it's of, and a digest:
#
#   [:part, path, index, digest]    a method or block of a Ruby file (see Source)
#   [:outline, path, digest]        the rest of it
#   [:file, path, digest]           a whole file, or nil if there wasn't one
#   [:variable, name, digest]       an environment variable, or nil if it wasn't set
#   [:other, path, digest]          a file that isn't Ruby, which nothing was seen to use
#   [:names, digest]                the names of the project's files
#   [:project, digest]              every file, for a test that could have used any of them
#   [:runtime, digest]              Ruby and Quickdraw
class Quickdraw::Reuse::Fingerprints
	RUBY = /\.(?:rb|rake|ru)\z/

	# What people read, rather than code. A test that reads one still depends on it.
	DOCUMENTS = %r{\.(?:md|markdown|rdoc|adoc)\z|\A(?:LICENSE|COPYING|AUTHORS|\.gitignore|\.gitattributes|\.editorconfig|\.rubocop\.yml)|\A\.(?:github|vscode|idea|zed|claude)/}i

	# Say which gems and Ruby run the tests, which can affect any of them.
	EVERYTHING = %r{(?:\A|/)(?:Gemfile|gems\.rb)(?:\.lock|\.locked)?\z|\.gemfile(?:\.lock)?\z|\A(?:[^/]+\.gemspec|\.ruby-version|\.tool-versions)\z}

	# `sources` are those already parsed, by digest.
	def initialize(snapshot, sources = {})
		@snapshot = snapshot
		@known_sources = sources
		@sources = {}
		@unreadable = {}
	end

	# Those used so far, by digest.
	attr_reader :sources

	def self.ruby?(path) = RUBY.match?(path)

	# What every test depends on, whatever it was seen to use.
	def everything
		kept = @snapshot.files.keys.reject { |path| DOCUMENTS.match?(path) || Quickdraw::Footprint::TEST_FILE.match?(path) }
		needed, rest = kept.partition { |path| EVERYTHING.match?(path) }

		[
			runtime,
			names,
			*needed.map { |path| file(path) },
			*rest.reject { |path| self.class.ruby?(path) }.map { |path| [:other, path, @snapshot.digest(path)] },
		]
	end

	def file(path) = [:file, path, @snapshot.digest(path)]

	def outline(path)
		self.class.ruby?(path) ? [:outline, path, source(path)&.outline] : file(path)
	end

	# Of what a call on `line` of a file ran.
	def calls(path, line)
		return [file(path)] unless self.class.ruby?(path)

		parsed = source(path)
		parts = parsed&.at(line) or return [file(path)]
		parts.map { |index| [:part, path, index, parsed.parts[index]] }
	end

	# Too short a digest to confirm a guess at a secret.
	def variable(name)
		value = @snapshot.environment[name]
		[:variable, name, (Digest::SHA256.digest("#{name}\0#{value}").byteslice(0, 4) if value)]
	end

	def project
		@project ||= begin
			digest = Digest::SHA256.new

			@snapshot.files.sort_by(&:first).each do |path, entry|
				next if DOCUMENTS.match?(path) || Quickdraw::Footprint::TEST_FILE.match?(path)

				digest << path << "\0" << entry.digest
			end

			[:project, digest.digest]
		end
	end

	# The fingerprint now of what `fingerprint` is of.
	def current(fingerprint)
		case fingerprint
		in [:part, path, index, _] then [:part, path, index, source(path)&.parts&.[](index)]
		in [:outline, path, _] then outline(path)
		in [:file, path, _] then file(path)
		in [:variable, name, _] then variable(name)
		in [:other, path, _] then [:other, path, @snapshot.digest(path)]
		in [:names, _] then names
		in [:project, _] then project
		in [:runtime, _] then runtime
		end
	end

	private def names
		@names ||= begin
			paths = @snapshot.files.keys.reject { |path| DOCUMENTS.match?(path) || Quickdraw::Footprint::TEST_FILE.match?(path) }
			[:names, Digest::SHA256.digest(paths.sort.join("\0"))]
		end
	end

	private def runtime
		require_relative "../version"
		[:runtime, "#{RUBY_DESCRIPTION} #{Quickdraw::VERSION} #{Quickdraw::LIB}"]
	end

	# Nil if the file isn't as it was at the snapshot any more.
	private def source(path)
		digest = @snapshot.digest(path) or return
		return @sources[digest] if @sources.key?(digest)

		@sources[digest] = @known_sources.fetch(digest) do
			content = File.binread(path)
			return unless @snapshot.class.digest(content) == digest

			Quickdraw::Reuse::Source.parse(content)
		end
	rescue SystemCallError
		nil
	end
end
