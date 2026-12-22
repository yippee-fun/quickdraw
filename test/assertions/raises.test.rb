# frozen_string_literal: true

class RaisesTest < Quickdraw::Test
	test "#assert_raises when raising the wrong argument error" do
		assert_test(failures: 1) do
			assert_raises(ArgumentError) do
				raise "Test"
			end
		end
	end

	test "#assert_raises when nothing is raised" do
		assert_test(failures: 1) do
			assert_raises(ArgumentError) do
				"no-op"
			end
		end
	end

	test "#assert_raises when the correct error is raised" do
		assert_test(passes: 1) do
			assert_raises(ArgumentError) do
				raise ArgumentError
			end
		end
	end

	test "#refute_raises when nothing is raised" do
		assert_test(passes: 1) do
			refute_raises do
				"no-op"
			end
		end
	end

	test "#refute_raises when an error is raised" do
		assert_test(failures: 1) do
			refute_raises do
				raise "Test"
			end
		end
	end

	test "#assert_raises shows the message and backtrace of an unexpected error" do
		runner = assert_test(failures: 1) do
			assert_raises(ArgumentError) { raise KeyError, "the real reason" }
		end

		message = runner.failures.first["message"]
		assert_equal message.lines.first, "expected block to raise ArgumentError, but it raised KeyError: the real reason\n"
		assert_includes message, "\n  test/assertions/raises.test.rb:#{__LINE__ - 5}:in "
		refute_includes message, "lib/quickdraw/"
		refute_includes message, "exe/"
	end

	test "#refute_raises shows the message and backtrace of the error" do
		runner = assert_test(failures: 1) do
			refute_raises { raise KeyError, "the real reason" }
		end

		message = runner.failures.first["message"]
		assert_equal message.lines.first, "expected block not to raise, but it raised KeyError: the real reason\n"
		assert_includes message, "\n  test/assertions/raises.test.rb:#{__LINE__ - 5}:in "
	end

	test "an unexpected error's long backtrace is cut short" do
		error = KeyError.new("deep")
		error.set_backtrace((1..13).map { |line| "/gems/deep.rb:#{line}:in 'dig'" })
		runner = assert_test(failures: 1) { refute_raises { raise error } }

		message = runner.failures.first["message"]
		assert_includes message, "deep.rb:10:"
		refute_includes message, "deep.rb:11:"
		assert_includes message, "… and 3 more"
	end

	test "an unexpected error's binary message can be shown" do
		runner = assert_test(failures: 1) { refute_raises { raise "caf\xC3\xA9 \xFF".b } }
		assert_includes runner.failures.first["message"], "RuntimeError: café \uFFFD"
	end

	test "#assert_raises and #refute_raises let Skip and Interrupted through" do
		runner = assert_test do
			assert_raises(StandardError) { skip "later" }
		end
		assert_equal runner.skipped, { "pending" => false, "reason" => "later" }

		runner = assert_test do
			refute_raises { skip "later" }
		end
		assert_equal runner.skipped, { "pending" => false, "reason" => "later" }
	end
end
