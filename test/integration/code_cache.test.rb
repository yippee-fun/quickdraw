# frozen_string_literal: true

require_relative "../support/integration"

class CodeCacheTest < Quickdraw::Test
	include Integration

	FILES = { "a.test.rb" => %(class A < Quickdraw::Test\n\ttest("a") { assert true }\nend\n) }.freeze
	# Prints whether Quickdraw has its coordinator's compiled code.
	FETCH = 'require "quickdraw"; print Quickdraw::CodeCache.fetch(File.join(Quickdraw::LIB, "quickdraw/coordinator.rb")).class'

	def setup
		skip "Only CRuby can keep compiled code" unless RUBY_ENGINE == "ruby"
		@home = tmpdir
		@env = { "XDG_CACHE_HOME" => @home, "CI" => nil }
	end

	test "keeps Quickdraw's compiled code for later runs", timeout: 20 do
		files = project(FILES)
		assert_equal fetched, "NilClass"

		2.times do
			result = files.run(env: @env)
			assert(result.success?) { result.output }
			assert_equal fetched, "RubyVM::InstructionSequence"
		end

		assert_equal cached.size, 1
	end

	test "doesn't keep it on CI", timeout: 20 do
		result = project(FILES).run(env: { **@env, "CI" => "true" })

		assert(result.success?) { result.output }
		assert_equal cached, []
	end

	test "runs without a cache directory it can write to", timeout: 20 do
		File.write(File.join(@home, "file"), "")
		result = project(FILES).run(env: { **@env, "XDG_CACHE_HOME" => File.join(@home, "file") })

		assert(result.success?) { result.output }
		assert_equal result.stderr, ""
	end

	test "ignores a file cut short, and writes it again", timeout: 20 do
		files = project(FILES)
		files.run(env: @env)
		File.truncate(cached.first, File.size(cached.first) / 2)
		assert_equal fetched, "NilClass"

		result = files.run(env: @env)
		assert(result.success?) { result.output }
		assert_equal fetched, "RubyVM::InstructionSequence"
	end

	test "compiles a file that has changed", timeout: 20 do
		copy = File.join(tmpdir, "lib")
		system("cp", "-R", Quickdraw::LIB, copy)
		save = 'require "quickdraw"; Quickdraw::Platform; Quickdraw::CodeCache.save'
		ruby(save, copy)
		assert_equal ruby(FETCH, copy), "RubyVM::InstructionSequence"

		File.write(File.join(copy, "quickdraw/coordinator.rb"), "\n# Changed\n", mode: "a")
		assert_equal ruby(FETCH, copy), "NilClass"
		ruby(save.sub("Platform", "Coordinator"), copy)
		assert_equal ruby(FETCH, copy), "RubyVM::InstructionSequence"
	end

	private def cached = Dir[File.join(@home, "quickdraw", "*")]
	private def fetched = ruby(FETCH, Quickdraw::LIB)
	private def ruby(code, lib) = IO.popen([@env, RbConfig.ruby, "-I", lib, "-e", code], &:read)
end
