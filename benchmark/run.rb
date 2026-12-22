# frozen_string_literal: true

# Times Quickdraw against Minitest, RSpec and Megatest on the same generated
# suites, and against another copy of Quickdraw, such as a pull request's base:
#
#   BUNDLE_GEMFILE=benchmark/Gemfile bundle install
#   BUNDLE_GEMFILE=benchmark/Gemfile bundle exec ruby benchmark/run.rb
#   … ruby benchmark/run.rb --base ../quickdraw-main --limit 1.25
#
# Every command runs once a round, in turn, so whatever else the machine is
# doing slows them all, and the median round counts. With --limit, it fails if
# Quickdraw takes more than that many times as long as --base.

require "fileutils"
require "optparse"
require "tmpdir"

ROOT = File.expand_path("..", __dir__)

# Files, tests in each, and what each test does before it asserts.
Suite = Data.define(:name, :files, :tests, :work)

SUITES = [
	Suite.new(name: "20,000 trivial tests", files: 200, tests: 100, work: nil),
	Suite.new(name: "400 CPU-bound tests", files: 40, tests: 10, work: "sum = 0; 60_000.times { |n| sum += n * n }"),
	Suite.new(name: "50 trivial tests", files: 5, tests: 10, work: nil),
].freeze

# How each framework's files are named, opened and define a test.
FRAMEWORKS = {
	"quickdraw" => [".test.rb", "class Suite%dTest < Quickdraw::Test", "test('adds %<n>d') { %<work>sassert_equal 1 + %<n>d, %<sum>d }"],
	"minitest" => ["_test.rb", "class Suite%dTest < Minitest::Test", "def test_adds_%<n>d; %<work>sassert_equal %<sum>d, 1 + %<n>d; end"],
	"rspec" => ["_spec.rb", "RSpec.describe 'Suite%d' do", "it('adds %<n>d') { %<work>sexpect(1 + %<n>d).to eq %<sum>d }"],
	"megatest" => ["_test.rb", "class Suite%dTest < Megatest::Test", "test('adds %<n>d') { %<work>sassert_equal %<sum>d, 1 + %<n>d }"],
}.freeze

def write_suite(directory, suite)
	work = "#{suite.work}; " if suite.work

	FRAMEWORKS.each do |name, (suffix, opening, test)|
		FileUtils.mkdir_p(File.join(directory, name))
		tests = Array.new(suite.tests) { |n| "\t#{format(test, n:, sum: n + 1, work:)}\n" }.join

		suite.files.times do |file|
			File.write(File.join(directory, name, "suite_#{file}#{suffix}"), "#{format(opening, file)}\n#{tests}end\n")
		end
	end
end

def quickdraw(root) = ["ruby", "-I#{root}/lib", "#{root}/exe/qd", "--no-history", "--format", "agent", "quickdraw"]

# Seconds the command took. Raises unless it passed, since a suite that fails to run is quick.
def time(command, directory)
	started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
	output = IO.popen(command, chdir: directory, err: [:child, :out], &:read)
	seconds = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at
	raise "#{command.join(' ')} failed:\n#{output}" unless $?.success?

	seconds
end

def median(values) = values.sort[values.size / 2]

options = { rounds: 7 }
OptionParser.new do |parser|
	parser.on("--base PATH", "Another copy of Quickdraw to compare with") { |path| options[:base] = File.expand_path(path) }
	parser.on("--limit RATIO", Float, "Fail if Quickdraw takes this many times as long as --base") { |ratio| options[:limit] = ratio }
	parser.on("--rounds N", Integer, "How many times to run each (7)") { |rounds| options[:rounds] = rounds }
end.parse!
abort "--limit needs --base." if options[:limit] && !options[:base]

commands = {
	"Quickdraw" => quickdraw(ROOT),
	**(options[:base] ? { "Quickdraw (base)" => quickdraw(options[:base]) } : {}),
	"Minitest (one process)" => ["ruby", "-e", "require 'minitest/autorun'; Dir['minitest/*_test.rb'].each { |path| require File.expand_path(path) }"],
	"RSpec" => ["rspec", "rspec"],
	"Megatest" => ["megatest", "megatest"],
}

slower = []
puts "Median seconds of #{options[:rounds]} runs · #{RUBY_DESCRIPTION}", ""
puts "| Suite | #{commands.keys.join(' | ')} |", "| --- |#{' --- |' * commands.size}"

Dir.mktmpdir do |directory|
	SUITES.each_with_index do |suite, index|
		suite_directory = File.join(directory, index.to_s)
		write_suite(suite_directory, suite)
		times = Hash.new { |hash, name| hash[name] = [] }

		options[:rounds].times do |round|
			# Reversed every other round, so none always follows the same one.
			(round.even? ? commands.to_a : commands.to_a.reverse).each { |name, command| times[name] << time(command, suite_directory) }
		end

		medians = commands.keys.to_h { |name| [name, median(times[name])] }
		puts "| #{suite.name} | #{medians.values.map { |seconds| format('%.2f', seconds) }.join(' | ')} |"

		next unless options[:limit]

		ratio = medians.fetch("Quickdraw") / medians.fetch("Quickdraw (base)")
		slower << format("%s: %.2f times as long as the base", suite.name, ratio) if ratio > options[:limit]
	end
end

abort "\nQuickdraw got slower. #{slower.join('. ')}." if slower.any?
