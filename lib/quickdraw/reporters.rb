# frozen_string_literal: true

# Reporters render a run. Each receives every event:
#
#   start(processes:, worker_choice:, seed:, paths:, estimate:)
#   result(path, test, result)
#   finished_file(path, variant)        once each of its tests has its final result
#   nothing_to_run(path, variant)       a file none of whose tests were selected
#   load_failed(path, error, variant)
#   pause / resume                      around a debugger having the terminal
#   finish(outcome)
#
# and answers `shows_loading_output?`: whether it shows what loading test
# files printed, in order with its own output. If so, it gets it from:
#
#   printed(output)
#
# A file runs once in each group it's in with a variant, such as each of
# config.browser's browsers (see Configuration::Group). `variant` is the
# one it ran in, or nil, as is a test's "variant".
#
# `paths` are the test files the run will load, each once for every group it
# runs in, as "path [variant]" in one with a variant. `estimate` is how many
# tests the run is expected to have and how long it's expected to take, from
# the last run of the same tests, or nil.
#
# They run in the coordinator, after the loader has forked, so they may load
# libraries (such as json) as long as they do it lazily, not at construction.
module Quickdraw::Reporters
	autoload :Human, "quickdraw/reporters/human"
	autoload :StatusLine, "quickdraw/reporters/status_line"
	autoload :Agent, "quickdraw/reporters/agent"
	autoload :JSON, "quickdraw/reporters/json"
	autoload :GitHubActions, "quickdraw/reporters/github_actions"
	autoload :JUnit, "quickdraw/reporters/junit"
	autoload :Multiple, "quickdraw/reporters/multiple"
	autoload :LastRun, "quickdraw/reporters/last_run"

	# Environment variables set by AI coding agents, which get the agent format
	# unless another is asked for.
	AGENT_VARIABLES = ["CLAUDECODE", "CODEX_SANDBOX", "CURSOR_AGENT", "GEMINI_CLI", "AI_AGENT"].freeze

	# From the last run of the same tests: how many there were, how long the run
	# took, and the total of their durations.
	Estimate = Data.define(:tests, :duration, :test_time)

	def self.agent?
		AGENT_VARIABLES.any? { |name| ENV[name] && !ENV[name].empty? }
	end

	def self.ci?
		!(ENV.fetch("CI", "") in "" | "0" | "false") || ENV["GITHUB_ACTIONS"] == "true"
	end

	# Whether `io` is read as it's written, by someone who can look again,
	# rather than afterwards, as a CI log or a file is.
	def self.terminal?(io) = io.tty? && !ci?

	# How to run Quickdraw again, for rerun commands.
	def self.command
		program = File.basename($PROGRAM_NAME)
		program = "quickdraw" unless program in "qd" | "quickdraw"
		ENV.key?("BUNDLE_GEMFILE") ? "bundle exec #{program}" : program
	end

	# Quoted for a POSIX shell when it contains anything but safe characters.
	def self.shell_quote(argument)
		%r{\A[\w./:@%+=-]+\z}.match?(argument) ? argument : "'#{argument.gsub("'", %q('\\\''))}'"
	end

	module Formatting
		ANSI = /\e\[[\d;]*m/

		# With trailing slashes, so they can't match paths like "exercises".
		LIBRARY = "#{Quickdraw::LIB}/".freeze
		EXECUTABLES = "#{File.expand_path('../exe', Quickdraw::LIB)}/".freeze

		# Frames in Ruby's own core: CRuby's and TruffleRuby's, then JRuby's Java.
		RUBY_CORE = Quickdraw.deep_freeze(["<internal:", "org/jruby/"])

		private def name_of(test)
			Quickdraw::Filter.name_of(test)
		end

		# The one rule for how much of a value, such as an assertion's actual
		# value, a test's context or what it printed, is shown: each line is cut
		# to TERMINAL_LINE_LIMIT characters in a terminal, where a long line
		# wraps into screenfuls, and to LOG_LINE_LIMIT anywhere else, such as a
		# CI log, which is read after the run, so shows practically everything.
		TERMINAL_LINE_LIMIT = 500
		LOG_LINE_LIMIT = 100_000

		# Frames of an error Quickdraw raised itself that are shown, as the rest
		# are the runner's.
		QUICKDRAW_FRAMES = 10

		# Quickdraw's own frames are dropped wherever they are, since an error can
		# be raised inside an assertion. Everything from Quickdraw's executable on
		# is the runner starting up. When every frame is Quickdraw's, as when it
		# raised the error itself, the first of them, since none would say nothing.
		private def user_backtrace(frames)
			if raised_in_quickdraw?(frames)
				frames.first(QUICKDRAW_FRAMES)
			else
				frames.take_while { |frame| !frame.start_with?(EXECUTABLES) }.reject { |frame| frame.start_with?(LIBRARY) }
			end
		end

		# Whether the error has frames, and none but Quickdraw's and Ruby's own.
		private def raised_in_quickdraw?(frames)
			frames.any? && frames.take_while { |frame| !frame.start_with?(EXECUTABLES) }.all? { |frame| frame.start_with?(LIBRARY, *RUBY_CORE) }
		end

		private def terminal? = Quickdraw::Reporters.terminal?(@io)

		# `text` with each line cut to the line limit, saying how much was left
		# out. A lone carriage return ends a line, as a CI log shows it.
		private def fit(text)
			limit = terminal? ? TERMINAL_LINE_LIMIT : LOG_LINE_LIMIT

			text.gsub(/\r\n?/, "\n").each_line.map do |line|
				next line if line.size <= limit

				content = line.chomp
				length = content.gsub(ANSI, "").size
				next line if length <= limit

				shown = +""
				visible = 0

				content.scan(/#{ANSI}|[^\e]+|\e/o) do |token|
					break if visible >= limit

					if token.match?(ANSI)
						shown << token
					else
						shown << token[0, limit - visible]
						visible += token.size
					end
				end

				shown << "\e[0m" if content.match?(ANSI)
				where = " (shown when the output isn’t a terminal)" if limit == TERMINAL_LINE_LIMIT
				"#{shown}… #{delimit(length - limit)} more characters#{where}#{line.delete_prefix(content)}"
			end.join
		end

		private def delimit(number)
			number.to_s.reverse.scan(/\d{1,3}/).join(",").reverse
		end

		private def relative(path)
			path.delete_prefix("#{Dir.pwd}/")
		end

		private def relative_paths(text)
			text.gsub("#{Dir.pwd}/", "")
		end

		private def plain(text)
			Quickdraw.utf8(text).gsub(ANSI, "")
		end

		# The path and line of a backtrace frame ("path:line:in 'method'"), or nil.
		# Greedy, since paths can contain colons.
		private def frame_location(frame)
			match = /\A(?<path>.+):(?<line>\d+)(?::in |\z)/.match(frame)
			[match[:path], Integer(match[:line], 10)] if match
		end

		private def shell_quote(argument) = Quickdraw::Reporters.shell_quote(argument)

		private def pluralize(count, noun)
			"#{count} #{noun}#{'s' unless count == 1}"
		end

		# What a plain run left out (see Coordinator#selected?), after "Left out".
		private def left_out(outcome)
			"#{pluralize(outcome.browser_files_left_out, 'browser test file')} · #{Quickdraw::Reporters.command} all runs them too"
		end

		# The tests a plain run didn't run again (see Reuse), after "Reused".
		private def reused(outcome)
			"#{delimit(outcome.reused)} passing #{(outcome.reused == 1) ? 'test' : 'tests'} that nothing changed for · #{Quickdraw::Reporters.command} --no-reuse runs #{(outcome.reused == 1) ? 'it' : 'them'} too"
		end

		# Every line, including those after a lone carriage return, which a CI log
		# shows as a new line, so nested output can't pass for the run's own.
		private def indent(text, spaces)
			text.gsub(/\r\n?/, "\n").gsub(/^(?=.)/, " " * spaces)
		end

		# The stripped source at `line` of `path`, or nil if it can't be read or
		# is blank. Read as UTF-8 whatever the locale, as Ruby reads source files.
		private def source_line(path, line)
			code = source_lines(path)&.[](line - 1)&.strip
			code unless code.nil? || code.empty?
		end

		# The lines of `path`, or nil if it can't be read.
		private def source_lines(path)
			@source_lines ||= {}

			@source_lines.fetch(path) do
				@source_lines[path] = File.readlines(path, chomp: true, encoding: Encoding::UTF_8).map(&:scrub)
			rescue SystemCallError
				@source_lines[path] = nil
			end
		end

		# In just the browser it ran in, if config.browser has several. The option
		# comes first, since with POSIXLY_CORRECT, options end at the first path.
		private def rerun_command(path, test, variant)
			"#{Quickdraw::Reporters.command} #{"--browser #{shell_quote(variant)} " if variant}#{shell_quote(test ? "#{path}:#{test['line']}" : path)}"
		end

		# `text`, such as a file's path, followed by the variant it ran in, if any.
		private def with_variant(text, variant)
			variant ? "#{text} [#{variant}]" : text
		end

		# The variant a problem's test, or file that couldn't load, ran in. A load
		# failure has no test, so its result has it.
		private def problem_variant(test, result)
			test ? test["variant"] : result["variant"]
		end

		# For a test that failed, then passed when retried.
		private def flaky_explanation(result)
			# A run kept by an older Quickdraw has no attempts.
			attempts = result["attempts"] || []
			passed_in = attempts.last&.fetch("in") || "fresh worker"
			fresh = attempts.count { |attempt| attempt["in"] == "fresh worker" }
			retry_number = " (fresh worker #{fresh})" if fresh > 1

			case [result["flake"], passed_in]
			in ["nondeterministic", "same worker"]
				"Passed when run again in the same worker, so it fails some of the time on its own, and the same --seed may not make it fail again."
			in ["nondeterministic", _]
				"Failed again in a fresh worker, then passed in another#{retry_number}, so it fails some of the time on its own, and the same --seed may not make it fail again."
			in ["order_dependent", _]
				"Failed again in the same worker, then passed in a fresh one#{retry_number}, so it likely depends on tests that ran before it."
			else
				"Passed when retried in a fresh worker#{retry_number}, so it’s flaky or depends on tests that ran before it."
			end
		end

		QUARANTINED = "Quarantined (--quarantine), as it was flaky in recent runs, so it doesn’t fail the run."

		# Whether bisecting could find what a flaky test depends on.
		private def bisect?(result)
			result["in_history"] && result["flake"] != "nondeterministic"
		end

		private def bisect_command(path, test)
			"#{Quickdraw::Reporters.command} bisect #{shell_quote("#{path}:#{test['line']}")}"
		end
	end
end
