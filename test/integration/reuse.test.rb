# frozen_string_literal: true

require_relative "../support/integration"

class ReuseTest < Quickdraw::Test
	include Integration

	CART = <<~RUBY
		class Cart
			TAX = 2

			def total(price)
				price + TAX
			end

			def discount(price)
				price / 2
			end
		end
	RUBY

	CART_TEST = <<~RUBY
		require_relative "../lib/cart"

		class CartTest < Quickdraw::Test
			test("total") { assert_equal Cart.new.total(1), 3 }
			test("discount") { assert_equal Cart.new.discount(4), 2 }
		end
	RUBY

	OTHER_TEST = "class OtherTest < Quickdraw::Test\n\ttest('other') { assert true }\nend\n"

	def setup
		super
		skip "Reusing results needs CRuby" unless Quickdraw::Footprint.supported?
		skip "Run history needs sqlite3" unless bundled?("sqlite3")
	end

	# Has run once, passing.
	def passing(files = {})
		project = project("lib/cart.rb" => CART, "test/cart.test.rb" => CART_TEST, "test/other.test.rb" => OTHER_TEST, ".gitignore" => ".quickdraw/\n", **files)
		project.commit
		result = quickdraw(project)
		assert(result.success?) { result.output }
		project
	end

	def quickdraw(project, *, **) = project.run("-p", "1", "--format", "json", *, **)

	# The descriptions of the tests that ran.
	def ran(result)
		result.events.filter_map { |event| event["name"].split(" › ").last if event["event"] == "test" }.sort
	end

	def reused(result) = result.events.last.fetch("reused")

	test "runs nothing, not even config, when nothing has changed" do
		project = passing("config/quickdraw.rb" => "require 'fileutils'\nFileUtils.mkdir_p('.quickdraw')\nFile.write('.quickdraw/booted', 'x', mode: 'a')\n")
		result = quickdraw(project)

		assert result.success?
		assert_equal ran(result), []
		assert_equal reused(result), 3
		assert_equal File.read(File.join(project.directory, ".quickdraw/booted")), "x"
	end

	test "runs only the tests that ran a changed method" do
		project = passing
		project.write("lib/cart.rb" => CART.sub("price / 2", "price / 4"))
		result = quickdraw(project)

		refute result.success?
		assert_equal ran(result), ["discount"]
		assert_equal reused(result), 2
	end

	test "says how many results it reused, and how to run every test" do
		project = passing

		assert_includes project.run.stdout, "Reused  3 passing tests that nothing changed for · quickdraw --no-reuse runs them too"
		assert_includes project.run("--format", "agent").stdout, "Reused 3 passing tests that nothing changed for · quickdraw --no-reuse runs them too."
		assert_equal ran(quickdraw(project, "--no-reuse")), ["discount", "other", "total"]
	end

	test "a change outside a file's methods runs every test that ran once it had loaded" do
		project = passing("config/quickdraw.rb" => "require_relative '../lib/cart'\n")
		project.write("lib/cart.rb" => CART.sub("TAX = 2", "TAX = 3"))
		result = quickdraw(project)

		refute result.success?
		assert_equal ran(result), ["discount", "other", "total"]
		assert_includes result.stderr, "Running every test, since lib/cart.rb changed outside its methods."
	end

	test "changing comments, blank lines or documents runs nothing" do
		project = passing("README.md" => "# Cart\n")
		project.write("lib/cart.rb" => CART.gsub("\tdef", "\n\t# A method.\n\tdef"), "README.md" => "# Carts\n", "CHANGELOG.md" => "New\n")

		assert_equal ran(quickdraw(project)), []
	end

	test "runs a failing test again until it passes, and undoing the change that broke it runs only it" do
		project = passing
		project.write("lib/cart.rb" => CART.sub("price / 2", "price / 4"))

		2.times { assert_equal ran(quickdraw(project)), ["discount"] }

		project.write("lib/cart.rb" => CART)
		result = quickdraw(project)
		assert result.success?
		assert_equal ran(result), ["discount"]
		assert_equal ran(quickdraw(project)), []
	end

	test "a test that failed in a run that recorded nothing isn't reused" do
		project = passing("test/flag.test.rb" => "class FlagTest < Quickdraw::Test\n\ttest('flag') { refute File.exist?('.quickdraw/flag') }\nend\n")
		project.write(".quickdraw/flag" => "")
		refute quickdraw(project, "--coverage").success?

		assert_equal ran(quickdraw(project)), ["flag"]
	end

	test "a changed or new test file runs, and no other" do
		project = passing
		project.write("test/other.test.rb" => OTHER_TEST.sub("assert true", "assert 1"), "test/new.test.rb" => OTHER_TEST.sub("'other'", "'new'"))

		assert_equal ran(quickdraw(project)), ["new", "other"]
	end

	test "adding or deleting any other file runs every test" do
		project = passing("lib/spare.rb" => "")
		project.write("lib/new.rb" => "")
		result = quickdraw(project)
		assert_equal ran(result).size, 3
		assert_includes result.stderr, "Running every test, since files were added or deleted."

		File.delete(File.join(project.directory, "lib/spare.rb"))
		assert_equal ran(quickdraw(project)).size, 3
		assert_equal ran(quickdraw(project)), []
	end

	test "a file that isn't Ruby runs the tests that read it, or every test if nothing was seen to" do
		reads = "class ReadsTest < Quickdraw::Test\n\ttest('reads') { assert File.read('data.txt') }\nend\n"
		project = passing("data.txt" => "1", "unknown.dat" => "1", "test/reads.test.rb" => reads)

		project.write("data.txt" => "2")
		assert_equal ran(quickdraw(project)), ["reads"]

		project.write("unknown.dat" => "2")
		assert_equal ran(quickdraw(project)).size, 4
	end

	test "runs the tests that look up a changed environment variable" do
		project = passing("test/env.test.rb" => "class EnvTest < Quickdraw::Test\n\ttest('env') { refute_equal ENV['FIXTURE'], 'b' }\nend\n")

		result = quickdraw(project, env: { "FIXTURE" => "b" })
		refute result.success?
		assert_equal ran(result), ["env"]
		refute_includes File.binread(File.join(project.directory, ".quickdraw/reuse")), "FIXTURE=b"
	end

	test "a test that runs another program runs whenever anything changes" do
		project = passing("test/shell.test.rb" => "class ShellTest < Quickdraw::Test\n\ttest('shell') { assert system('true') }\n\ttest('backtick') { assert_equal `echo a`, \"a\\n\" }\nend\n")
		project.write("lib/cart.rb" => CART.sub("price / 2", "price.div(2)"))

		assert_equal ran(quickdraw(project)), ["backtick", "discount", "shell"]
	end

	test "a test that uses what another worked out depends on how it was" do
		project = passing(
			"lib/settings.rb" => <<~RUBY,
				module Settings
					def self.all = @all ||= load_all
					def self.load_all = { rate: rate, name: File.read("name.txt") }

					def self.rate
						1
					end
				end
			RUBY
			"name.txt" => "a",
			"test/settings.test.rb" => <<~RUBY,
				require_relative "../lib/settings"

				class SettingsTest < Quickdraw::Test
					3.times { |i| test("rate \#{i}") { assert Settings.all[:rate] } }
				end
			RUBY
		)

		project.write("lib/settings.rb" => File.read(File.join(project.directory, "lib/settings.rb")).sub("\t1\n", "\t2\n"))
		assert_equal ran(quickdraw(project)), ["rate 0", "rate 1", "rate 2"]

		project.write("name.txt" => "b")
		assert_equal ran(quickdraw(project)), ["rate 0", "rate 1", "rate 2"]
	end

	test "every later test depends on what a gem read, since it may have kept it" do
		skip "I18n isn’t in the bundle" unless bundled?("i18n")

		project = passing(
			"config/en.yml" => "en:\n  hello: Hi\n",
			"test/hello.test.rb" => <<~RUBY,
				require "i18n"
				I18n.load_path = [File.expand_path("../config/en.yml", __dir__)]

				class HelloTest < Quickdraw::Test
					3.times { |i| test("hello \#{i}") { assert I18n.t(:hello) } }
				end
			RUBY
		)

		project.write("config/en.yml" => "en:\n  hello: Hello\n")
		assert_equal ["hello 0", "hello 1", "hello 2"] - ran(quickdraw(project)), []
	end

	test "every test depends on what a file ran as it loaded, whichever test loaded it" do
		project = passing(
			"config/quickdraw.rb" => "autoload :Lazy, File.expand_path('../lib/lazy.rb', __dir__)\nautoload :Macro, File.expand_path('../lib/macro.rb', __dir__)\n",
			"lib/macro.rb" => "module Macro\n\tdef makes(name)\n\t\tdefine_method(name) { 1 }\n\tend\nend\n",
			"lib/lazy.rb" => "class Lazy\n\textend Macro\n\tmakes :one\n\n\tdef two = 2\nend\n",
			"test/lazy.test.rb" => <<~RUBY,
				class LazyTest < Quickdraw::Test
					test("a") { assert Lazy.new.two }
					test("b") { assert Lazy.new.two }
				end
			RUBY
		)

		project.write("lib/macro.rb" => "module Macro\n\tdef makes(name)\n\t\tdefine_method(name) { 2 }\n\tend\nend\n")
		assert_equal ["a", "b"] - ran(quickdraw(project)), []

		project.write("lib/lazy.rb" => "class Lazy\n\textend Macro\n\tmakes :one\n\n\tdef two = 3\nend\n")
		assert_equal ran(quickdraw(project)), ["a", "b"]
	end

	test "a file changed while its tests run counts as changed" do
		project = passing
		project.write("test/edits.test.rb" => "class EditsTest < Quickdraw::Test\n\ttest('edits') do\n\t\tFile.write('lib/cart.rb', File.read('lib/cart.rb').sub('price / 2', 'price.fdiv(2)')) unless File.exist?('.quickdraw/edited')\n\t\tFile.write('.quickdraw/edited', '')\n\t\tassert true\n\tend\nend\n")
		quickdraw(project, "--no-reuse")

		assert_includes ran(quickdraw(project)), "discount"
		assert_equal ran(quickdraw(project)), []
	end

	test "a test named by path, line or name always runs, and what it used is recorded" do
		project = passing
		assert_equal ran(quickdraw(project, "test/cart.test.rb")), ["discount", "total"]
		assert_equal ran(quickdraw(project, "--name", "other")), ["other"]
		assert_equal ran(quickdraw(project, "--seed", "1")).size, 3

		project.write("lib/cart.rb" => CART.sub("price / 2", "price.div(2)"))
		assert_equal ran(quickdraw(project, "test/cart.test.rb:5")), ["discount"]
		assert_equal ran(quickdraw(project)), []
	end

	test "after_tests runs with every test it follows" do
		project = passing("test/after.test.rb" => <<~RUBY)
			require_relative "../lib/cart"

			class AfterTest < Quickdraw::Test
				test("a") { gather Cart.new.discount(2); assert true }
				test("b") { gather 2; assert true }
				after_tests("both") { |gathered| assert_equal gathered.size, 2 }
			end
		RUBY

		project.write("lib/cart.rb" => CART.sub("price / 2", "price.div(2)"))
		result = quickdraw(project)
		assert(result.success?) { result.output }
		assert_equal ran(result), ["a", "b", "both", "discount"]
	end

	test "skipped and pending tests run each time" do
		project = passing("test/skip.test.rb" => "class SkipTest < Quickdraw::Test\n\ttest('skips') { skip }\n\ttest('pending')\n\ttest('passes') { assert true }\nend\n")

		assert_equal ran(quickdraw(project)), ["pending", "skips"]
	end

	test "runs every test on CI, with config.reuse = false, without history or outside git" do
		project = passing
		assert_equal ran(quickdraw(project, env: { "CI" => "true" })).size, 3
		assert_equal ran(quickdraw(project, "--no-history")).size, 3
		assert_equal ran(quickdraw(project, "--reuse", env: { "CI" => "true" })), []

		project.write("config/quickdraw.rb" => "Quickdraw.configure { |config| config.reuse = false }\n")
		2.times { assert_equal ran(quickdraw(project)).size, 3 }

		outside = project("test/other.test.rb" => OTHER_TEST)
		2.times { assert_equal ran(quickdraw(outside)), ["other"] }
	end

	test "a group's tests are reused, but those of a browser group aren't recorded" do
		project = passing(
			"config/quickdraw.rb" => "Quickdraw.configure do |config|\n\tconfig.group(:slow, 'test/slow/**/*.test.rb') { nil }\n\tconfig.group(:pages, 'test/pages/**/*.test.rb', browser: true)\nend\n",
			"test/slow/slow.test.rb" => "class SlowTest < Quickdraw::Test\n\ttest('slow') { assert true }\nend\n",
			"test/pages/page.test.rb" => "class PageTest < Quickdraw::Test\n\ttest('page') { assert true }\nend\n",
		)

		result = quickdraw(project)
		assert_equal ran(result), []
		assert_equal result.events.last.fetch("browser_files_left_out"), 1
		assert_equal ran(quickdraw(project, "test/pages/page.test.rb")), ["page"]
		assert_includes ran(project.run("all", "-p", "1", "--format", "json")), "page"
	end

	test "gems and quickdraw's own files aren't loaded where tests run" do
		project = passing("test/leak.test.rb" => "class LeakTest < Quickdraw::Test\n\ttest('leak') { assert_equal $LOADED_FEATURES.grep(%r{/digest|/prism|quickdraw/reuse/}), [] }\nend\n")
		project.write("test/leak.test.rb" => File.read(File.join(project.directory, "test/leak.test.rb")).sub("'leak'", "'leaks'"))

		result = quickdraw(project)
		assert(result.success?) { result.output }
		assert_equal ran(result), ["leaks"]
	end
end
